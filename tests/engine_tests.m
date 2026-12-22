// Engine unit tests: pure logic and state handling, no audio hardware / taps are created.
// Build & run with tests/run.sh.
#import <Foundation/Foundation.h>
#include "../VolumeMixerSwift/Sources/engine.m"

static int gChecks = 0, gFail = 0;
#define CHECK(cond) do { gChecks++; if (!(cond)) { fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); gFail++; } } while (0)

int main(void) {
    @autoreleasepool {
        // --- appKey
        char keybuf[64];
        appKey("com.x.y", 42, keybuf, sizeof keybuf);
        CHECK(strcmp(keybuf, "com.x.y") == 0);
        appKey("", 42, keybuf, sizeof keybuf);
        CHECK(strcmp(keybuf, "pid:42") == 0);
        appKey(NULL, 7, keybuf, sizeof keybuf);
        CHECK(strcmp(keybuf, "pid:7") == 0);

        // --- jsonEscape
        char out[64];
        jsonEscape("a\"b\\c\nd\te", out, sizeof out);
        CHECK(strcmp(out, "a\\\"b\\\\c\\nd\\te") == 0);
        jsonEscape("\x01", out, sizeof out);
        CHECK(strcmp(out, "\\u0001") == 0);
        char big[600];
        memset(big, 'x', 599); big[599] = 0;
        char small[12];
        jsonEscape(big, small, sizeof small);
        CHECK(strlen(small) <= 11 && small[strlen(small)] == 0);
        jsonEscape(NULL, out, sizeof out);
        CHECK(out[0] == 0);

        // --- state file: 3-column legacy lines + 4-column device lines
        char statePath[] = "/tmp/decibel-engine-test-state.tsv";
        unlink(statePath);
        snprintf(gStatePath, sizeof gStatePath, "%s", statePath);
        FILE *f = fopen(statePath, "w");
        fprintf(f, "com.a\t0.500\t1\tBuiltInSpeakerDevice\n");
        fprintf(f, "com.b\t0.250\t0\n");
        fprintf(f, "pid:77\t0.750\t0\t\n");
        fprintf(f, "com.bad\t2.5\t9\n"); // clamped volume, muted normalised
        fclose(f);
        gSavedCount = 0;
        loadStateFile();
        CHECK(gSavedCount == 4);
        VMSavedState *sa = savedFindLocked("com.a");
        CHECK(sa && sa->volume == 0.5 && sa->muted == 1 && strcmp(sa->device, "BuiltInSpeakerDevice") == 0);
        VMSavedState *sb = savedFindLocked("com.b");
        CHECK(sb && sb->volume == 0.25 && sb->muted == 0 && sb->device[0] == 0);
        VMSavedState *sp = savedFindLocked("pid:77");
        CHECK(sp && sp->volume == 0.75 && sp->device[0] == 0);
        VMSavedState *sbad = savedFindLocked("com.bad");
        CHECK(sbad && sbad->volume == 1.0 && sbad->muted == 1);

        // --- gApps groups + save dedupe
        memset(gApps, 0, sizeof gApps);
        gBlockedCount = 0;
        gApps[0].used = 1; gApps[0].pid = 100; strcpy(gApps[0].bundle, "com.g"); strcpy(gApps[0].name, "App G"); gApps[0].volume = 0.5; gApps[0].muted = 0; strcpy(gApps[0].device, "DevX");
        gApps[1].used = 1; gApps[1].pid = 101; strcpy(gApps[1].bundle, "com.g"); strcpy(gApps[1].name, "App G Helper"); gApps[1].volume = 0.5; gApps[1].muted = 0; strcpy(gApps[1].device, "DevX");
        gApps[2].used = 1; gApps[2].pid = 102; strcpy(gApps[2].bundle, "com.other"); strcpy(gApps[2].name, "Other"); gApps[2].volume = 1.0; gApps[2].muted = 0;
        saveStateLocked();
        gSavedCount = 0;
        loadStateFile();
        CHECK(gSavedCount == 2); // dedupe by key
        VMSavedState *sg = savedFindLocked("com.g");
        CHECK(sg && sg->volume == 0.5 && strcmp(sg->device, "DevX") == 0);
        CHECK(savedFindLocked("com.other") != NULL);

        // --- vm_set_volume / vm_set_muted apply to the whole bundle group, clamped
        vm_set_volume(100, 0.4);
        CHECK(gApps[0].volume == 0.4 && gApps[1].volume == 0.4 && gApps[2].volume == 1.0);
        vm_set_volume(101, 2.0);
        CHECK(gApps[0].volume == 1.0 && gApps[1].volume == 1.0 && gApps[2].volume == 1.0);
        vm_set_volume(100, -3.0);
        CHECK(gApps[0].volume == 0.0 && gApps[1].volume == 0.0);
        vm_set_volume(999, 0.3); // unknown pid: no crash, no change
        CHECK(gApps[2].volume == 1.0);
        vm_set_muted(101, 1);
        CHECK(gApps[0].muted == 1 && gApps[1].muted == 1 && gApps[2].muted == 0);
        vm_set_muted(100, 0);
        CHECK(gApps[0].muted == 0 && gApps[1].muted == 0);

        // --- vm_set_app_device updates group and persists; NULL clears
        vm_set_app_device(100, "BuiltInSpeakerDevice");
        CHECK(strcmp(gApps[0].device, "BuiltInSpeakerDevice") == 0 && strcmp(gApps[1].device, "BuiltInSpeakerDevice") == 0 && gApps[2].device[0] == 0);
        gSavedCount = 0;
        loadStateFile();
        CHECK(savedFindLocked("com.g") && strcmp(savedFindLocked("com.g")->device, "BuiltInSpeakerDevice") == 0);
        vm_set_app_device(101, NULL);
        CHECK(gApps[0].device[0] == 0 && gApps[1].device[0] == 0);
        vm_set_app_device(999, "Whatever"); // unknown pid: no crash
        CHECK(gApps[2].device[0] == 0);

        // --- block helper
        gBlockedCount = 0;
        char name[VM_NAME_LEN] = "";
        blockAppForPidLocked(100, name, sizeof name);
        CHECK(strcmp(name, "App G") == 0);
        CHECK(isBlockedLocked("com.g") == 1 && isBlockedLocked("com.other") == 0);
        blockAppForPidLocked(999, name, sizeof name);
        CHECK(name[0] == 0 && isBlockedLocked("pid:999") == 1);

        // --- inputPeak (interleaved and planar)
        {
            VMPipe p;
            memset(&p, 0, sizeof p);
            float inter[4] = { -0.5f, 0.2f, 0.9f, 0.1f };
            struct { AudioBufferList bl; AudioBuffer extra; } buf;
            memset(&buf, 0, sizeof buf);
            buf.bl.mNumberBuffers = 1;
            buf.bl.mBuffers[0].mNumberChannels = 2;
            buf.bl.mBuffers[0].mDataByteSize = sizeof inter;
            buf.bl.mBuffers[0].mData = inter;
            p.channels = 2; p.interleaved = 1;
            CHECK(inputPeak(&p, &buf.bl) > 0.899f && inputPeak(&p, &buf.bl) < 0.901f);

            float l[2] = { -0.3f, 0.7f };
            float r[2] = { 0.2f, 0.1f };
            struct { AudioBufferList bl; AudioBuffer b[2]; } pl;
            memset(&pl, 0, sizeof pl);
            pl.bl.mNumberBuffers = 2;
            pl.bl.mBuffers[0].mNumberChannels = 1; pl.bl.mBuffers[0].mDataByteSize = sizeof l; pl.bl.mBuffers[0].mData = l;
            pl.bl.mBuffers[1].mNumberChannels = 1; pl.bl.mBuffers[1].mDataByteSize = sizeof r; pl.bl.mBuffers[1].mData = r;
            p.interleaved = 0;
            CHECK(inputPeak(&p, &pl.bl) > 0.699f && inputPeak(&p, &pl.bl) < 0.701f);
        }

        // --- snapshot JSON: escaping, grouping/representative, audible logic, device field
        memset(gApps, 0, sizeof gApps);
        memset(gPipes, 0, sizeof gPipes);
        gBlockedCount = 0;
        gApps[0].used = 1; gApps[0].pid = 110; strcpy(gApps[0].bundle, "com.chrome"); strcpy(gApps[0].name, "Google Chrome"); gApps[0].volume = 0.8; gApps[0].isApp = 1; strcpy(gApps[0].device, "BuiltInSpeakerDevice");
        gApps[1].used = 1; gApps[1].pid = 111; strcpy(gApps[1].bundle, "com.chrome"); strcpy(gApps[1].name, "Chrome Helper"); gApps[1].volume = 0.8; gApps[1].playing = 1;
        gApps[2].used = 1; gApps[2].pid = 120; strcpy(gApps[2].bundle, "com.music"); strcpy(gApps[2].name, "QQ \"引号\""); gApps[2].volume = 0.3; gApps[2].muted = 1; gApps[2].isApp = 1; gApps[2].playing = 1;
        gApps[3].used = 1; gApps[3].pid = 130; strcpy(gApps[3].name, "Orphan"); gApps[3].volume = 1.0; gApps[3].playing = 1;
        snprintf(gLastError, sizeof gLastError, "无法捕获「A\"B\\C」的音频");
        strcpy(gOutputName, "MacBook \"Air\"");
        gPipes[0].used = 1; gPipes[0].pid = 120; gPipes[0].callbacks = 10; gPipes[0].lastSignal = CFAbsoluteTimeGetCurrent();
        char *json = vm_snapshot_json();
        CHECK(json != NULL);
        NSError *err = nil;
        NSDictionary *root = json ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json length:strlen(json)] options:0 error:&err] : nil;
        CHECK(root != nil);
        CHECK([(NSString *)root[@"error"] isEqualToString:[NSString stringWithUTF8String:gLastError]]);
        CHECK([root[@"output"] isEqualToString:@"MacBook \"Air\""]);
        NSArray *apps = root[@"apps"];
        CHECK(apps.count == 3); // chrome group merged, orphan kept
        NSDictionary *chrome = apps[0], *music = apps[1], *orphan = apps[2];
        CHECK([chrome[@"pid"] intValue] == 110); // prefers the regular app as representative
        CHECK([chrome[@"name"] isEqualToString:@"Google Chrome"]);
        CHECK([chrome[@"device"] isEqualToString:@"BuiltInSpeakerDevice"]);
        CHECK([chrome[@"playing"] boolValue] == YES); // no pipe: falls back to CoreAudio running-output flag
        CHECK([music[@"name"] isEqualToString:@"QQ \"引号\""]);
        CHECK([music[@"playing"] boolValue] == YES); // pipe with recent signal
        CHECK([orphan[@"name"] isEqualToString:@"Orphan"] && [orphan[@"device"] isEqualToString:@""]);
        vm_free(json);

        // representative prefers isApp even if the helper comes first
        gApps[0].isApp = 0; gApps[1].isApp = 1;
        json = vm_snapshot_json();
        root = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json length:strlen(json)] options:0 error:&err];
        CHECK(root != nil && [root[@"apps"][0][@"pid"] intValue] == 111);
        vm_free(json);

        // silent pipe: audible stays false even if CoreAudio reports playing
        gPipes[0].lastSignal = CFAbsoluteTimeGetCurrent() - 5.0;
        json = vm_snapshot_json();
        root = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json length:strlen(json)] options:0 error:&err];
        CHECK(root != nil);
        BOOL musicPlaying = YES;
        for (NSDictionary *a in root[@"apps"]) if ([a[@"pid"] intValue] == 120) musicPlaying = [a[@"playing"] boolValue];
        CHECK(musicPlaying == NO);
        vm_free(json);

        // --- output devices (real CoreAudio queries, no switching)
        char *outs = vm_outputs_json();
        CHECK(outs != NULL);
        id arr = outs ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:outs length:strlen(outs)] options:0 error:&err] : nil;
        CHECK([arr isKindOfClass:[NSArray class]]);
        vm_free(outs);
        CHECK(vm_set_output(NULL) != 0);
        CHECK(vm_set_output("") != 0);
        CHECK(vm_set_output("___no_such_device___") != 0);

        // --- Bluetooth battery selection (pure logic)
        CHECK(vm_pick_battery(30, 0, 0, 0) == 30);
        CHECK(vm_pick_battery(0, 80, 61, 40) == 70);
        CHECK(vm_pick_battery(0, 55, 0, 0) == 55);
        CHECK(vm_pick_battery(0, 0, 42, 0) == 42);
        CHECK(vm_pick_battery(0, 0, 0, 0) == -1);
        CHECK(vm_bt_battery(NULL) == -1);
        CHECK(vm_bt_battery("") == -1);
        CHECK(vm_bt_battery("___no_such_bluetooth_device___") == -1);
        CHECK(strcmp(vm_bt_type_label(kBluetoothDeviceClassMajorAudio, kBluetoothDeviceClassMinorAudioHeadset), "蓝牙耳机") == 0);
        CHECK(strcmp(vm_bt_type_label(kBluetoothDeviceClassMajorAudio, kBluetoothDeviceClassMinorAudioHeadphones), "蓝牙耳机") == 0);
        CHECK(strcmp(vm_bt_type_label(kBluetoothDeviceClassMajorAudio, kBluetoothDeviceClassMinorAudioLoudspeaker), "蓝牙音箱") == 0);
        CHECK(strcmp(vm_bt_type_label(kBluetoothDeviceClassMajorAudio, kBluetoothDeviceClassMinorAudioUnclassified), "蓝牙音频设备") == 0);
        CHECK(strcmp(vm_bt_type_label(kBluetoothDeviceClassMajorPeripheral, kBluetoothDeviceClassMinorPeripheral1Keyboard), "蓝牙设备") == 0);

        // --- 输出设备图标分类（纯逻辑）
        CHECK(strcmp(vm_output_kind(kAudioDeviceTransportTypeBluetooth, "", "YUANDAO OriG in"), "headphones") == 0);
        CHECK(strcmp(vm_output_kind(kAudioDeviceTransportTypeBluetooth, "", "EDIFIER W820NB"), "headphones") == 0);
        CHECK(strcmp(vm_output_kind(kAudioDeviceTransportTypeBluetooth, "", "JBL 音箱"), "speaker") == 0);
        CHECK(strcmp(vm_output_kind(kAudioDeviceTransportTypeBuiltIn, "Headphones", "MacBook Air 扬声器"), "headphones") == 0);
        CHECK(strcmp(vm_output_kind(kAudioDeviceTransportTypeBuiltIn, "Internal Speakers", "MacBook Air Speakers"), "speaker") == 0);
        CHECK(strcmp(vm_output_kind(kAudioDeviceTransportTypeUSB, "", "Jabra Headset"), "headphones") == 0);
        CHECK(strcmp(vm_output_kind(kAudioDeviceTransportTypeUSB, "", "USB Audio"), "speaker") == 0);
        CHECK(strcmp(vm_output_kind(kAudioDeviceTransportTypeHDMI, "", "DELL U2720Q"), "speaker") == 0);
        CHECK(strcmp(vm_output_kind(kAudioDeviceTransportTypeDisplayPort, "", "Studio Display 扬声器"), "speaker") == 0);
        char *bts = vm_bt_devices_json();
        CHECK(bts != NULL);
        id btarr = bts ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bts length:strlen(bts)] options:0 error:&err] : nil;
        CHECK([btarr isKindOfClass:[NSArray class]]);
        vm_free(bts);

        // --- permission API must return a known value and never crash
        int perm = vm_permission_status();
        CHECK(perm == -1 || perm == 0 || perm == 1 || perm == 2);

        if (gFail) { fprintf(stderr, "%d/%d checks FAILED\n", gFail, gChecks); return 1; }
        printf("OK: %d checks passed\n", gChecks);
    }
    return 0;
}
