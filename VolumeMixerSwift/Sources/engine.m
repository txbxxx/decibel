// VolumeMixer audio engine: per-app volume via Core Audio process taps (macOS 14.2+).
// Design: once system-audio permission is granted, every app that is playing audio gets
// its own tap + private aggregate device (multiple taps in one aggregate gave no IOProc
// callbacks). Gain changes are just a smoothed multiplier in the IOProc, so moving a
// slider never rebuilds audio routing (no gap at 100% -> 99%).  Pipes are reconciled
// incrementally, so a new app starting playback does not interrupt the others.
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <AudioToolbox/AudioToolbox.h>
#import <IOBluetooth/IOBluetooth.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "engine.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/stat.h>
#include <libproc.h>
#include <limits.h>
#include <dlfcn.h>

#define VM_MAX_APPS 64
#define VM_MAX_TAPS 32
#define VM_NAME_LEN 128
#define VM_BUNDLE_LEN 256
#define VM_MAX_SAVED 128
#define VM_MAX_LANES 8
#define VM_MAX_BLOCKED 8

typedef struct {
    int used;
    pid_t pid;
    AudioObjectID procID;
    char name[VM_NAME_LEN];
    char bundle[VM_BUNDLE_LEN];
    double volume;
    int muted;
    int isApp;    // this pid is the regular app itself (preferred row representative)
    int playing;  // IsRunningOutput right now (only these get a tap)
    int input;    // IsRunningInput right now (voice call / mic use: leave untouched, a tap there doubles the call audio)
    char device[256]; // output device UID chosen for this app ("" = system default)
} VMAppState;

typedef struct {
    char key[VM_BUNDLE_LEN];
    double volume;
    int muted;
    char device[256];
} VMSavedState;

typedef struct {
    int used;
    pid_t pid;
    AudioObjectID procID;
    AudioObjectID tapID;
    AudioObjectID aggID;
    AudioDeviceIOProcID ioProc;
    float gain;        // target gain, written under gLock by updateGainsLocked
    float smoothGain;  // only touched by this pipe's IOProc
    UInt32 channels;
    int interleaved;
    double sampleRate;
    int callbacks;
    double startedAt;
    double lastSignal;  // last time input peak was above the silence floor
    int dbgLeft;
} VMPipe;

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static VMAppState gApps[VM_MAX_APPS];
static VMSavedState gSaved[VM_MAX_SAVED];
static int gSavedCount = 0;
static VMPipe gPipes[VM_MAX_TAPS];
static char gBlocked[VM_MAX_BLOCKED][VM_BUNDLE_LEN];
static int gBlockedCount = 0;
static char gOutputName[VM_NAME_LEN] = "输出设备";
static char gOutputUID[256] = "";
static char gStatePath[512] = "";
static dispatch_queue_t gQueue = NULL;
static dispatch_source_t gTimer = NULL;
static int gStarted = 0;
static int gPerm = 0;
static char gLastError[256] = "";
static void teardownPipeline(void);
static void scanAndSync(void);
static int deviceHasOutput(AudioDeviceID dev);

#pragma mark - Small helpers

static OSStatus getU32(AudioObjectID obj, AudioObjectPropertySelector sel, UInt32 *out) {
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 size = sizeof(*out);
    *out = 0;
    return AudioObjectGetPropertyData(obj, &addr, 0, NULL, &size, out);
}

static int copyStringProp(AudioObjectID obj, AudioObjectPropertySelector sel, char *out, int outLen) {
    if (!out || outLen <= 0) return 0;
    out[0] = 0;
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef s = NULL;
    UInt32 size = sizeof(s);
    if (AudioObjectGetPropertyData(obj, &addr, 0, NULL, &size, &s) != noErr || !s) return 0;
    int ok = CFStringGetCString(s, out, outLen, kCFStringEncodingUTF8);
    CFRelease(s);
    return ok;
}

static AudioDeviceID defaultOutputDevice(void) {
    AudioObjectID dev = kAudioObjectUnknown;
    getU32(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, &dev);
    return dev;
}

static void outputDeviceInfo(AudioDeviceID dev, char *name, int nlen, char *uid, int ulen) {
    if (name && nlen) name[0] = 0;
    if (uid && ulen) uid[0] = 0;
    if (dev == kAudioObjectUnknown) return;
    if (name && !copyStringProp(dev, kAudioObjectPropertyName, name, nlen)) strlcpy(name, "输出设备", (size_t)nlen);
    if (uid) copyStringProp(dev, kAudioDevicePropertyDeviceUID, uid, ulen);
}

static void appKey(const char *bundle, pid_t pid, char *out, size_t outLen) {
    if (bundle && bundle[0]) snprintf(out, outLen, "%s", bundle);
    else snprintf(out, outLen, "pid:%d", (int)pid);
}

static int isBlockedLocked(const char *key) {
    for (int i = 0; i < gBlockedCount; i++) if (strcmp(gBlocked[i], key) == 0) return 1;
    return 0;
}

static void addBlockedLocked(const char *key) {
    if (!key[0] || isBlockedLocked(key) || gBlockedCount >= VM_MAX_BLOCKED) return;
    snprintf(gBlocked[gBlockedCount++], VM_BUNDLE_LEN, "%s", key);
}

#pragma mark - Persistence (bundle id -> volume, muted)

static VMSavedState *savedFindLocked(const char *key) {
    for (int i = 0; i < gSavedCount; i++) if (strcmp(gSaved[i].key, key) == 0) return &gSaved[i];
    return NULL;
}

static void loadStateFile(void) {
    FILE *f = fopen(gStatePath, "r");
    if (!f) return;
    char line[1024];
    while (fgets(line, sizeof line, f)) {
        size_t n = strlen(line);
        while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
        char *t1 = strchr(line, '\t'); if (!t1) continue; *t1 = 0;
        char *t2 = strchr(t1 + 1, '\t'); if (!t2) continue; *t2 = 0;
        char *t3 = strchr(t2 + 1, '\t');
        if (t3) *t3 = 0;
        if (gSavedCount >= VM_MAX_SAVED) break;
        VMSavedState *s = &gSaved[gSavedCount++];
        memset(s, 0, sizeof *s);
        snprintf(s->key, sizeof s->key, "%s", line);
        s->volume = atof(t1 + 1);
        if (s->volume < 0) s->volume = 0;
        if (s->volume > 1) s->volume = 1;
        s->muted = atoi(t2 + 1) ? 1 : 0;
        if (t3) snprintf(s->device, sizeof s->device, "%s", t3 + 1);
    }
    fclose(f);
}

// shortcut: rewrites the whole file on every slider tick; fine for <=64 apps, batch if it ever matters.
static void saveStateLocked(void) {
    if (!gStatePath[0]) return;
    char tmp[600];
    snprintf(tmp, sizeof tmp, "%s.tmp", gStatePath);
    FILE *f = fopen(tmp, "w");
    if (!f) return;
    for (int i = 0; i < VM_MAX_APPS; i++) {
        if (!gApps[i].used) continue;
        char key[VM_BUNDLE_LEN];
        appKey(gApps[i].bundle, gApps[i].pid, key, sizeof key);
        int dup = 0;
        for (int j = 0; j < i && !dup; j++) {
            if (!gApps[j].used) continue;
            char k2[VM_BUNDLE_LEN];
            appKey(gApps[j].bundle, gApps[j].pid, k2, sizeof k2);
            if (strcmp(k2, key) == 0) dup = 1;
        }
        if (!dup) fprintf(f, "%s\t%.3f\t%d\t%s\n", key, gApps[i].volume, gApps[i].muted, gApps[i].device);
    }
    fclose(f);
    rename(tmp, gStatePath);
}

// Marks the app owning pid as un-tappable (called with gLock held) and returns its display name.
static void blockAppForPidLocked(pid_t pid, char *nameOut, size_t nameLen) {
    char key[VM_BUNDLE_LEN] = "";
    if (nameOut && nameLen) nameOut[0] = 0;
    for (int a = 0; a < VM_MAX_APPS; a++) {
        if (!gApps[a].used || gApps[a].pid != pid) continue;
        if (nameOut && nameLen) snprintf(nameOut, nameLen, "%s", gApps[a].name);
        appKey(gApps[a].bundle, pid, key, sizeof key);
        break;
    }
    if (!key[0]) appKey("", pid, key, sizeof key);
    addBlockedLocked(key);
}

static VMAppState *findAppByPidLocked(pid_t pid) {
    for (int i = 0; i < VM_MAX_APPS; i++) if (gApps[i].used && gApps[i].pid == pid) return &gApps[i];
    return NULL;
}

static VMAppState *findAppPrevLocked(const char *bundle, pid_t pid) {
    for (int i = 0; i < VM_MAX_APPS; i++) {
        if (!gApps[i].used) continue;
        if (bundle[0] && gApps[i].bundle[0]) {
            if (strcmp(gApps[i].bundle, bundle) == 0) return &gApps[i];
        } else if (gApps[i].pid == pid) {
            return &gApps[i];
        }
    }
    return NULL;
}

static void updateGainsLocked(void) {
    for (int i = 0; i < VM_MAX_TAPS; i++) {
        if (!gPipes[i].used) continue;
        float g = 0.0f;
        for (int a = 0; a < VM_MAX_APPS; a++) {
            if (gApps[a].used && gApps[a].pid == gPipes[i].pid) {
                g = gApps[a].muted ? 0.0f : (float)gApps[a].volume;
                break;
            }
        }
        gPipes[i].gain = g;
    }
}

#pragma mark - IOProc (one pipe = one app's tap + aggregate)

typedef struct { float *data; UInt32 frames; UInt32 stride; } OutLane;

static int collectOutLanes(AudioBufferList *bl, OutLane lanes[]) {
    int n = 0;
    if (!bl) return 0;
    for (UInt32 b = 0; b < bl->mNumberBuffers && n < VM_MAX_LANES; b++) {
        AudioBuffer *ab = &bl->mBuffers[b];
        UInt32 ch = ab->mNumberChannels ? ab->mNumberChannels : 1;
        if (!ab->mData) continue;
        UInt32 frames = ab->mDataByteSize / (sizeof(float) * ch);
        float *base = (float *)ab->mData;
        for (UInt32 c = 0; c < ch && n < VM_MAX_LANES; c++) {
            lanes[n].data = base + c;
            lanes[n].frames = frames;
            lanes[n].stride = ch;
            n++;
        }
    }
    return n;
}

// Peak of the tap's input, used for the "is this app actually audible" flag (must also work while muted).
static float inputPeak(VMPipe *p, const AudioBufferList *inData) {
    UInt32 tch = p->channels ? p->channels : 2;
    if (tch > 8) tch = 8;
    const AudioBuffer *ab = NULL;
    UInt32 maxFrames = 4096;
    if (p->interleaved) {
        if (inData->mNumberBuffers < 1) return 0.0f;
        ab = &inData->mBuffers[inData->mNumberBuffers - 1];
        maxFrames = 8192;
    } else {
        if (inData->mNumberBuffers < tch) return 0.0f;
        ab = &inData->mBuffers[inData->mNumberBuffers - tch];
    }
    const float *s = (const float *)ab->mData;
    if (!s) return 0.0f;
    UInt32 n = ab->mDataByteSize / sizeof(float);
    float peak = 0.0f;
    for (UInt32 f = 0; f < n && f < maxFrames; f++) { float a = s[f]; if (a < 0) a = -a; if (a > peak) peak = a; }
    return peak;
}

// Per-sample gain smoothing (one-pole, ~7ms at 48k): slider drags and mute fade instead of clicking.
static OSStatus vmIOProc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *inData,
                         const AudioTimeStamp *inTime, AudioBufferList *outData, const AudioTimeStamp *outTime,
                         void *client) {
    (void)dev; (void)now; (void)inTime; (void)outTime;
    if (!outData) return noErr;
    for (UInt32 ob = 0; ob < outData->mNumberBuffers; ob++) {
        AudioBuffer *b = &outData->mBuffers[ob];
        if (b->mData) memset(b->mData, 0, b->mDataByteSize);
    }
    VMPipe *p = (VMPipe *)client;
    if (!p) return noErr;
    p->callbacks++;
    if (!inData) return noErr;

    float target = p->gain;
    float cur = p->smoothGain;
    if (cur < 0.0002f && target < 0.0002f) {
        p->smoothGain = 0.0f;
        if (inputPeak(p, inData) > 0.002f) p->lastSignal = CFAbsoluteTimeGetCurrent();
        return noErr;
    }

    OutLane lanes[VM_MAX_LANES];
    int ln = collectOutLanes(outData, lanes);
    if (ln == 0) return noErr;
    UInt32 minFrames = lanes[0].frames;
    for (int i = 1; i < ln; i++) if (lanes[i].frames < minFrames) minFrames = lanes[i].frames;

    UInt32 tch = p->channels ? p->channels : 2;
    if (tch > 8) tch = 8;
    float peak = 0.0f;
    if (p->interleaved) {
        if (inData->mNumberBuffers < 1) return noErr;
        const AudioBuffer *ab = &inData->mBuffers[inData->mNumberBuffers - 1];
        const float *src = (const float *)ab->mData;
        if (!src) return noErr;
        UInt32 frames = ab->mDataByteSize / (sizeof(float) * tch);
        if (frames > minFrames) frames = minFrames;
        for (UInt32 f = 0; f < frames; f++) {
            cur += (target - cur) * 0.003f;
            const float *fr = src + f * tch;
            for (int l = 0; l < ln; l++) {
                UInt32 sc = (UInt32)l < tch ? (UInt32)l : 0;
                lanes[l].data[f * lanes[l].stride] += cur * fr[sc];
            }
        }
        for (UInt32 f = 0; f < frames * tch; f++) { float a = src[f]; if (a < 0) a = -a; if (a > peak) peak = a; }
    } else {
        if (inData->mNumberBuffers < tch) return noErr;
        UInt32 baseIdx = inData->mNumberBuffers - tch;
        for (UInt32 f = 0; f < minFrames; f++) {
            cur += (target - cur) * 0.003f;
            for (int l = 0; l < ln; l++) {
                UInt32 sc = (UInt32)l < tch ? (UInt32)l : 0;
                const float *src = (const float *)inData->mBuffers[baseIdx + sc].mData;
                if (!src) continue;
                lanes[l].data[f * lanes[l].stride] += cur * src[f];
            }
        }
        const AudioBuffer *ab0 = &inData->mBuffers[baseIdx];
        const float *s0 = (const float *)ab0->mData;
        if (s0) { UInt32 n0 = ab0->mDataByteSize / sizeof(float); for (UInt32 f = 0; f < n0 && f < 4096; f++) { float a = s0[f]; if (a < 0) a = -a; if (a > peak) peak = a; } }
    }
    p->smoothGain = cur;
    if (peak > 0.002f) p->lastSignal = CFAbsoluteTimeGetCurrent();
    if (p->dbgLeft > 0) {
        p->dbgLeft--;
        fprintf(stderr, "[vm-dbg] pid=%d sr=%.0f target=%.3f cur=%.3f peak=%.4f out0=%.4f\n",
                (int)p->pid, p->sampleRate, target, cur, peak, lanes[0].data[0]);
    }
    return noErr;
}

#pragma mark - Pipeline lifecycle (runs on gQueue)

static void destroyPipe(VMPipe p) {
    if (p.ioProc && p.aggID != kAudioObjectUnknown) {
        AudioDeviceStop(p.aggID, p.ioProc);
        AudioDeviceDestroyIOProcID(p.aggID, p.ioProc);
    }
    if (p.aggID != kAudioObjectUnknown) AudioHardwareDestroyAggregateDevice(p.aggID);
    if (p.tapID != kAudioObjectUnknown) AudioHardwareDestroyProcessTap(p.tapID);
}

static void teardownPipeline(void) {
    VMPipe old[VM_MAX_TAPS];
    pthread_mutex_lock(&gLock);
    memcpy(old, gPipes, sizeof old);
    memset(gPipes, 0, sizeof gPipes);
    pthread_mutex_unlock(&gLock);
    for (int i = 0; i < VM_MAX_TAPS; i++) if (old[i].used) destroyPipe(old[i]);
}

static void stopPipeSlot(int slot) {
    VMPipe old;
    pthread_mutex_lock(&gLock);
    old = gPipes[slot];
    memset(&gPipes[slot], 0, sizeof(VMPipe));
    pthread_mutex_unlock(&gLock);
    if (old.used) destroyPipe(old);
}

// Does an output-capable device with this UID exist right now? (falls back to the default device if unplugged)
static int deviceUIDExists(const char *uid) {
    if (!uid || !uid[0]) return 0;
    AudioObjectPropertyAddress addr = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) != noErr || size == 0) return 0;
    int n = (int)(size / sizeof(AudioDeviceID));
    AudioDeviceID *devs = (AudioDeviceID *)calloc((size_t)n, sizeof(AudioDeviceID));
    if (!devs) return 0;
    int ok = 0;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, devs) == noErr) {
        for (int i = 0; i < n && !ok; i++) {
            char duid[256] = "";
            if (!copyStringProp(devs[i], kAudioDevicePropertyDeviceUID, duid, sizeof duid)) continue;
            if (strcmp(duid, uid) == 0 && deviceHasOutput(devs[i])) ok = 1;
        }
    }
    free(devs);
    return ok;
}

static void startPipe(int slot, NSString *outUID) {
    VMPipe *p = &gPipes[slot];
    @autoreleasepool {
        // Per-app output device: this app's own choice if it exists, else the system default.
        char devUID[256] = "";
        pthread_mutex_lock(&gLock);
        for (int a = 0; a < VM_MAX_APPS; a++) {
            if (gApps[a].used && gApps[a].pid == p->pid) { snprintf(devUID, sizeof devUID, "%s", gApps[a].device); break; }
        }
        pthread_mutex_unlock(&gLock);
        NSString *targetUID = (devUID[0] && deviceUIDExists(devUID)) ? [NSString stringWithUTF8String:devUID] : outUID;
        CATapDescription *desc = [[CATapDescription alloc] initStereoMixdownOfProcesses:@[@(p->procID)]];
        desc.UUID = [NSUUID UUID];
        desc.muteBehavior = CATapMutedWhenTapped;
        desc.privateTap = YES;
        AudioObjectID tapID = kAudioObjectUnknown;
        OSStatus st = AudioHardwareCreateProcessTap(desc, &tapID);
        if (st != noErr) {
            fprintf(stderr, "[vm] createProcessTap pid=%d failed: %d\n", (int)p->pid, (int)st);
            snprintf(gLastError, sizeof gLastError, "无法捕获应用音频（错误 %d）", (int)st);
            pthread_mutex_lock(&gLock);
            blockAppForPidLocked(p->pid, NULL, 0);
            memset(p, 0, sizeof(VMPipe));
            pthread_mutex_unlock(&gLock);
            return;
        }
        AudioStreamBasicDescription asbd;
        memset(&asbd, 0, sizeof asbd);
        AudioObjectPropertyAddress fa = { kAudioTapPropertyFormat, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        UInt32 fsz = sizeof asbd;
        if (AudioObjectGetPropertyData(tapID, &fa, 0, NULL, &fsz, &asbd) != noErr) memset(&asbd, 0, sizeof asbd);
        char uuidStr[64];
        strlcpy(uuidStr, desc.UUID.UUIDString.UTF8String, sizeof uuidStr);

        // shortcut: no Bluetooth detection; drift compensation stays on for every output device.
        NSDictionary *aggDesc = @{
            @kAudioAggregateDeviceNameKey: [NSString stringWithFormat:@"VolumeMixer-%d", (int)p->pid],
            @kAudioAggregateDeviceUIDKey: [[NSUUID UUID] UUIDString],
            @kAudioAggregateDeviceMainSubDeviceKey: targetUID,
            @kAudioAggregateDeviceClockDeviceKey: targetUID,
            @kAudioAggregateDeviceIsPrivateKey: @YES,
            @kAudioAggregateDeviceIsStackedKey: @NO,
            @kAudioAggregateDeviceSubDeviceListKey: @[ @{ @kAudioSubDeviceUIDKey: targetUID } ],
            @kAudioAggregateDeviceTapListKey: @[ @{
                @kAudioSubTapUIDKey: [NSString stringWithUTF8String:uuidStr],
                @kAudioSubTapDriftCompensationKey: @YES
            } ],
            @kAudioAggregateDeviceTapAutoStartKey: @YES,
        };
        AudioObjectID agg = kAudioObjectUnknown;
        st = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggDesc, &agg);
        if (st != noErr) {
            fprintf(stderr, "[vm] aggregate failed pid=%d: %d\n", (int)p->pid, (int)st);
            snprintf(gLastError, sizeof gLastError, "无法创建混音输出（错误 %d）", (int)st);
            AudioHardwareDestroyProcessTap(tapID);
            pthread_mutex_lock(&gLock);
            blockAppForPidLocked(p->pid, NULL, 0);
            memset(p, 0, sizeof(VMPipe));
            pthread_mutex_unlock(&gLock);
            return;
        }
        AudioDeviceIOProcID io = NULL;
        st = AudioDeviceCreateIOProcID(agg, vmIOProc, p, &io);
        if (st == noErr) st = AudioDeviceStart(agg, io);
        if (st != noErr) {
            fprintf(stderr, "[vm] start pipe pid=%d failed: %d\n", (int)p->pid, (int)st);
            snprintf(gLastError, sizeof gLastError, "无法启动混音（错误 %d）", (int)st);
            if (io) AudioDeviceDestroyIOProcID(agg, io);
            AudioHardwareDestroyAggregateDevice(agg);
            AudioHardwareDestroyProcessTap(tapID);
            pthread_mutex_lock(&gLock);
            blockAppForPidLocked(p->pid, NULL, 0);
            memset(p, 0, sizeof(VMPipe));
            pthread_mutex_unlock(&gLock);
            return;
        }
        pthread_mutex_lock(&gLock);
        p->tapID = tapID;
        p->aggID = agg;
        p->ioProc = io;
        p->channels = asbd.mChannelsPerFrame ? asbd.mChannelsPerFrame : 2;
        p->interleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 0 : 1;
        p->sampleRate = asbd.mSampleRate;
        p->smoothGain = 0.0f;
        p->callbacks = 0;
        p->startedAt = CFAbsoluteTimeGetCurrent();
        const char *dbgEnv = getenv("VM_DEBUG_IOPROC");
        p->dbgLeft = dbgEnv ? (atoi(dbgEnv) > 0 ? atoi(dbgEnv) : 10) : 0;
        pthread_mutex_unlock(&gLock);
        gLastError[0] = 0;
        fprintf(stderr, "[vm] pipe started pid=%d tap=%u agg=%u ch=%u inter=%d sr=%.0f gain=%.2f\n",
                (int)p->pid, (unsigned)tapID, (unsigned)agg, (unsigned)p->channels, p->interleaved, p->sampleRate, p->gain);
    }
}

// Adds/removes pipes so the set matches pids[]; existing pipes keep running untouched.
static void reconcilePipes(int pids[], AudioObjectID procs[], int count, NSString *outUID) {
    for (int s = 0; s < VM_MAX_TAPS; s++) {
        int used = 0, wanted = 0;
        pid_t pid = 0;
        pthread_mutex_lock(&gLock);
        used = gPipes[s].used;
        pid = gPipes[s].pid;
        if (used) for (int i = 0; i < count; i++) if (pid == (pid_t)pids[i]) { wanted = 1; break; }
        pthread_mutex_unlock(&gLock);
        if (used && !wanted) stopPipeSlot(s);
    }
    if (outUID.length == 0) return;
    for (int i = 0; i < count; i++) {
        int exists = 0;
        pthread_mutex_lock(&gLock);
        for (int s = 0; s < VM_MAX_TAPS; s++) if (gPipes[s].used && gPipes[s].pid == (pid_t)pids[i]) { exists = 1; break; }
        pthread_mutex_unlock(&gLock);
        if (exists) continue;
        int slot = -1;
        pthread_mutex_lock(&gLock);
        for (int s = 0; s < VM_MAX_TAPS; s++) if (!gPipes[s].used) { slot = s; break; }
        if (slot >= 0) {
            memset(&gPipes[slot], 0, sizeof(VMPipe));
            gPipes[slot].used = 1;
            gPipes[slot].pid = (pid_t)pids[i];
            gPipes[slot].procID = procs[i];
            gPipes[slot].tapID = kAudioObjectUnknown;
            gPipes[slot].aggID = kAudioObjectUnknown;
            for (int a = 0; a < VM_MAX_APPS; a++) {
                if (gApps[a].used && gApps[a].pid == (pid_t)pids[i]) {
                    gPipes[slot].gain = gApps[a].muted ? 0.0f : (float)gApps[a].volume;
                    break;
                }
            }
        }
        pthread_mutex_unlock(&gLock);
        if (slot < 0) break;
        startPipe(slot, outUID);
    }
}

#pragma mark - Scan & sync

static void scanAndSync(void) {
    @autoreleasepool {
        static double lastPermCheck = 0;
        double nowPerm = CFAbsoluteTimeGetCurrent();
        if (nowPerm - lastPermCheck > 2.0) {
            lastPermCheck = nowPerm;
            gPerm = vm_permission_status();
        }

        AudioObjectPropertyAddress addr = { kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        UInt32 size = 0;
        int n = 0;
        AudioObjectID *list = NULL;
        if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) == noErr && size > 0) {
            n = (int)(size / sizeof(AudioObjectID));
            list = (AudioObjectID *)calloc((size_t)n, sizeof(AudioObjectID));
            if (list && AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, list) != noErr) n = 0;
        }

        AudioDeviceID outDev = defaultOutputDevice();
        char outName[VM_NAME_LEN], outUID[256];
        outputDeviceInfo(outDev, outName, sizeof outName, outUID, sizeof outUID);

        int desiredPids[VM_MAX_TAPS];
        AudioObjectID desiredProcs[VM_MAX_TAPS];
        int dCount = 0;
        int outputChanged = 0;

        pthread_mutex_lock(&gLock);
        VMAppState fresh[VM_MAX_APPS];
        memset(fresh, 0, sizeof fresh);
        int fn = 0;
        for (int i = 0; i < n && fn < VM_MAX_APPS; i++) {
            AudioObjectID proc = list[i];
            UInt32 pidU = 0, runningOut = 0, runningIn = 0;
            if (getU32(proc, kAudioProcessPropertyPID, &pidU) != noErr) continue;
            if ((pid_t)pidU == getpid()) continue; // never list our own aggregate output as an app
            if (getU32(proc, kAudioProcessPropertyIsRunningOutput, &runningOut) != noErr) runningOut = 0;
            if (getU32(proc, kAudioProcessPropertyIsRunningInput, &runningIn) != noErr) runningIn = 0;
            char bundle[VM_BUNDLE_LEN] = "";
            copyStringProp(proc, kAudioProcessPropertyBundleID, bundle, sizeof bundle);
            pid_t pid = (pid_t)pidU;
            NSRunningApplication *ra = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            BOOL regular = (ra != nil && ra.activationPolicy == NSApplicationActivationPolicyRegular);
            NSString *ownerName = nil;
            if (regular) {
                if (ra.bundleIdentifier.length) snprintf(bundle, sizeof bundle, "%s", ra.bundleIdentifier.UTF8String);
                ownerName = ra.localizedName;
            } else {
                // helper process: tie it to the .app bundle that owns its executable, if that app is open
                char epath[PATH_MAX] = "";
                if (proc_pidpath(pid, epath, sizeof epath) > 0) {
                    NSString *path = [NSString stringWithUTF8String:epath];
                    NSRange r = [path rangeOfString:@".app/"];
                    if (r.location != NSNotFound) {
                        NSString *appPath = [[path substringToIndex:r.location] stringByAppendingString:@".app"];
                        NSString *obid = [NSBundle bundleWithPath:appPath].bundleIdentifier;
                        for (NSRunningApplication *cand in obid.length ? [NSRunningApplication runningApplicationsWithBundleIdentifier:obid] : @[]) {
                            if (cand.activationPolicy == NSApplicationActivationPolicyRegular) {
                                snprintf(bundle, sizeof bundle, "%s", obid.UTF8String);
                                ownerName = cand.localizedName;
                                break;
                            }
                        }
                    }
                }
                // idle daemons/helpers we cannot tie to a user app stay hidden; playing ones keep the old path
                if (!ownerName && !runningOut) continue;
            }
            VMAppState *prev = findAppPrevLocked(bundle, pid);
            VMAppState *e = &fresh[fn++];
            e->used = 1;
            e->pid = pid;
            e->procID = proc;
            e->isApp = regular ? 1 : 0;
            e->playing = runningOut ? 1 : 0;
            e->input = runningIn ? 1 : 0;
            snprintf(e->bundle, sizeof e->bundle, "%s", bundle);
            if (prev) {
                e->volume = prev->volume;
                e->muted = prev->muted;
                snprintf(e->device, sizeof e->device, "%s", prev->device);
            } else {
                char key[VM_BUNDLE_LEN];
                appKey(bundle, pid, key, sizeof key);
                VMSavedState *sv = savedFindLocked(key);
                e->volume = sv ? sv->volume : 1.0;
                e->muted = sv ? sv->muted : 0;
                if (sv) snprintf(e->device, sizeof e->device, "%s", sv->device);
            }
            NSString *nm = ownerName ?: ra.localizedName;
            if (nm.length == 0 || [nm isEqualToString:@"helper"]) {
                // Chrome's audio helper is not a regular NSRunningApplication: derive its name from the executable path
                char epath[PATH_MAX] = "";
                if (proc_pidpath(pid, epath, sizeof epath) > 0) {
                    NSString *path = [NSString stringWithUTF8String:epath];
                    NSRange r = [path rangeOfString:@".app" options:NSBackwardsSearch];
                    if (r.location != NSNotFound) {
                        NSString *prefix = [path substringToIndex:r.location];
                        NSRange slash = [prefix rangeOfString:@"/" options:NSBackwardsSearch];
                        if (slash.location != NSNotFound) nm = [prefix substringFromIndex:slash.location + 1];
                    }
                }
            }
            if (nm.length > 0) {
                // "Google Chrome Helper (Aperitif)" → "Google Chrome"
                NSRange helperRange = [nm rangeOfString:@" Helper"];
                if (helperRange.location != NSNotFound && helperRange.location > 0) nm = [nm substringToIndex:helperRange.location];
            }
            if (nm.length > 0) {
                snprintf(e->name, sizeof e->name, "%s", nm.UTF8String);
            } else if (bundle[0]) {
                const char *dot = strrchr(bundle, '.');
                snprintf(e->name, sizeof e->name, "%s", dot ? dot + 1 : bundle);
            } else {
                snprintf(e->name, sizeof e->name, "PID %d", (int)pid);
            }
        }
        memcpy(gApps, fresh, sizeof gApps);
        outputChanged = (strcmp(outUID, gOutputUID) != 0);
        snprintf(gOutputName, sizeof gOutputName, "%s", outName[0] ? outName : "输出设备");
        snprintf(gOutputUID, sizeof gOutputUID, "%s", outUID);

        // Watchdog: a pipe that never ran its IOProc would leave the app muted and silent; drop it and leave that app untouched.
        double nowT = CFAbsoluteTimeGetCurrent();
        int deadSlots[VM_MAX_TAPS];
        int deadCount = 0;
        for (int s = 0; s < VM_MAX_TAPS; s++) {
            if (!gPipes[s].used || gPipes[s].callbacks > 0 || gPipes[s].startedAt <= 0) continue;
            if (nowT - gPipes[s].startedAt < 1.5) continue;
            char name[VM_NAME_LEN] = "";
            pid_t pid = gPipes[s].pid;
            blockAppForPidLocked(pid, name, sizeof name);
            if (name[0]) snprintf(gLastError, sizeof gLastError, "无法捕获「%s」的音频，已跳过该应用（原声不受影响）", name);
            fprintf(stderr, "[vm] watchdog: pipe pid=%d never ran, blocking it\n", (int)pid);
            deadSlots[deadCount++] = s;
        }

        if (gPerm != 0) dCount = 0; // no permission: never tap (a silent tap would mute the app)
        else {
            for (int i = 0; i < fn && dCount < VM_MAX_TAPS; i++) {
                if (!gApps[i].playing || gApps[i].input) continue; // mic-active (voice call) apps stay native: tapping them doubled the call audio
                char key[VM_BUNDLE_LEN];
                appKey(gApps[i].bundle, gApps[i].pid, key, sizeof key);
                if (isBlockedLocked(key)) continue;
                desiredPids[dCount] = (int)gApps[i].pid;
                desiredProcs[dCount] = gApps[i].procID;
                dCount++;
            }
        }
        pthread_mutex_unlock(&gLock);

        if (list) free(list);
        for (int i = 0; i < deadCount; i++) stopPipeSlot(deadSlots[i]);
        if (outputChanged) teardownPipeline();
        reconcilePipes(desiredPids, desiredProcs, dCount, [NSString stringWithUTF8String:outUID]);
        pthread_mutex_lock(&gLock);
        updateGainsLocked();
        pthread_mutex_unlock(&gLock);
    }
}

#pragma mark - Public API

void vm_start(void) {
    if (gStarted) return;
    gStarted = 1;
    @autoreleasepool {
        const char *home = getenv("HOME");
        if (home) {
            char dir[512];
            snprintf(dir, sizeof dir, "%s/Library/Application Support/VolumeMixer", home);
            mkdir(dir, 0755);
            snprintf(gStatePath, sizeof gStatePath, "%s/state.tsv", dir);
            loadStateFile();
        }
    }
    gPerm = vm_permission_status();
    vm_request_permission();
    gQueue = dispatch_queue_create("local.volumemixer.engine", DISPATCH_QUEUE_SERIAL);
    dispatch_async(gQueue, ^{ scanAndSync(); });
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), 450 * NSEC_PER_MSEC, 80 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gTimer, ^{ scanAndSync(); });
    dispatch_resume(gTimer);
}

void vm_shutdown(void) {
    if (!gStarted) return;
    if (gTimer) { dispatch_source_cancel(gTimer); gTimer = NULL; }
    dispatch_sync(gQueue, ^{ teardownPipeline(); });
    gStarted = 0;
}

void vm_set_volume(int32_t pid, double volume) {
    if (volume < 0) volume = 0;
    if (volume > 1) volume = 1;
    pthread_mutex_lock(&gLock);
    VMAppState *a = findAppByPidLocked((pid_t)pid);
    if (a) {
        for (int i = 0; i < VM_MAX_APPS; i++) {
            if (!gApps[i].used) continue;
            if (&gApps[i] == a || (a->bundle[0] && strcmp(gApps[i].bundle, a->bundle) == 0)) gApps[i].volume = volume;
        }
        saveStateLocked();
    }
    updateGainsLocked();
    pthread_mutex_unlock(&gLock);
}

void vm_set_muted(int32_t pid, int muted) {
    muted = muted ? 1 : 0;
    pthread_mutex_lock(&gLock);
    VMAppState *a = findAppByPidLocked((pid_t)pid);
    if (a) {
        for (int i = 0; i < VM_MAX_APPS; i++) {
            if (!gApps[i].used) continue;
            if (&gApps[i] == a || (a->bundle[0] && strcmp(gApps[i].bundle, a->bundle) == 0)) gApps[i].muted = muted;
        }
        saveStateLocked();
    }
    updateGainsLocked();
    pthread_mutex_unlock(&gLock);
}

void vm_set_app_device(int32_t pid, const char *uid) {
    if (!uid) uid = "";
    int found = 0;
    char bundle[VM_BUNDLE_LEN] = "";
    pthread_mutex_lock(&gLock);
    VMAppState *a = findAppByPidLocked((pid_t)pid);
    if (a) {
        found = 1;
        snprintf(bundle, sizeof bundle, "%s", a->bundle);
        for (int i = 0; i < VM_MAX_APPS; i++) {
            if (!gApps[i].used) continue;
            if (&gApps[i] == a || (bundle[0] && strcmp(gApps[i].bundle, bundle) == 0)) snprintf(gApps[i].device, sizeof gApps[i].device, "%s", uid);
        }
        saveStateLocked();
    }
    pthread_mutex_unlock(&gLock);
    if (!found || !gQueue) return;
    // Rebuild only this app's pipes so they move to the newly chosen output device.
    NSString *bundleCopy = [NSString stringWithUTF8String:bundle];
    dispatch_async(gQueue, ^{
        const char *b = bundleCopy.UTF8String;
        int slots[VM_MAX_TAPS], sc = 0;
        pthread_mutex_lock(&gLock);
        for (int s = 0; s < VM_MAX_TAPS; s++) {
            if (!gPipes[s].used) continue;
            for (int a = 0; a < VM_MAX_APPS; a++) {
                if (!gApps[a].used || gApps[a].pid != gPipes[s].pid) continue;
                if (b && b[0] && strcmp(gApps[a].bundle, b) == 0) slots[sc++] = s;
                break;
            }
        }
        pthread_mutex_unlock(&gLock);
        for (int i = 0; i < sc; i++) stopPipeSlot(slots[i]);
        scanAndSync();
    });
}

void vm_output_name(char *buf, int len) {
    if (!buf || len <= 0) return;
    pthread_mutex_lock(&gLock);
    snprintf(buf, (size_t)len, "%s", gOutputName);
    pthread_mutex_unlock(&gLock);
}

const char *vm_last_error(void) {
    return gLastError;
}

typedef int (*VMTccPreflightFn)(CFStringRef, CFDictionaryRef);
typedef void (*VMTccRequestFn)(CFStringRef, CFDictionaryRef, void (^)(bool));
static void *gTccHandle = NULL;
static CFStringRef vmAudioCaptureService(void) { return CFSTR("kTCCServiceAudioCapture"); }

int vm_permission_status(void) {
    if (!gTccHandle) gTccHandle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW);
    if (!gTccHandle) return -1;
    VMTccPreflightFn fn = (VMTccPreflightFn)dlsym(gTccHandle, "TCCAccessPreflight");
    if (!fn) return -1;
    return fn(vmAudioCaptureService(), NULL);
}

void vm_request_permission(void) {
    // shortcut: private TCC SPI (as FineTune does); App Store review would reject it.
    dispatch_async(dispatch_get_main_queue(), ^{
        gPerm = vm_permission_status();
        if (gPerm == 0) return;
        if (!gTccHandle) return;
        VMTccRequestFn fn = (VMTccRequestFn)dlsym(gTccHandle, "TCCAccessRequest");
        if (!fn) return;
        fn(vmAudioCaptureService(), NULL, ^(bool granted) {
            fprintf(stderr, "[vm] audio capture permission granted=%d\n", granted ? 1 : 0);
            gPerm = granted ? 0 : 1;
            if (gQueue) dispatch_async(gQueue, ^{ teardownPipeline(); scanAndSync(); });
        });
    });
}

static void jsonEscape(const char *in, char *out, size_t outLen) {
    size_t o = 0;
    for (size_t i = 0; in && in[i] && o + 8 < outLen; i++) {
        unsigned char c = (unsigned char)in[i];
        if (c == '"' || c == '\\') { out[o++] = '\\'; out[o++] = (char)c; }
        else if (c == '\n') { out[o++] = '\\'; out[o++] = 'n'; }
        else if (c == '\r') { out[o++] = '\\'; out[o++] = 'r'; }
        else if (c == '\t') { out[o++] = '\\'; out[o++] = 't'; }
        else if (c < 0x20) { o += (size_t)snprintf(out + o, outLen - o, "\\u%04x", c); }
        else out[o++] = (char)c;
    }
    out[o] = 0;
}

char *vm_snapshot_json(void) {
    size_t cap = 8192 + VM_MAX_APPS * 900;
    char *buf = (char *)malloc(cap);
    if (!buf) return NULL;
    size_t len = 0;
    char esc[VM_NAME_LEN * 2], errEsc[sizeof gLastError * 2];
    pthread_mutex_lock(&gLock);
    jsonEscape(gOutputName, esc, sizeof esc);
    jsonEscape(gLastError, errEsc, sizeof errEsc);
    len += (size_t)snprintf(buf + len, cap - len, "{\"output\":\"%s\",\"error\":\"%s\",\"perm\":%d,\"apps\":[", esc, errEsc, gPerm);
    int first = 1;
    int done[VM_MAX_APPS] = {0};
    for (int i = 0; i < VM_MAX_APPS; i++) {
        if (!gApps[i].used || done[i]) continue;
        int rep = i;
        done[i] = 1;
        if (gApps[i].bundle[0]) {
            for (int j = i + 1; j < VM_MAX_APPS; j++) {
                if (!gApps[j].used || done[j] || strcmp(gApps[j].bundle, gApps[i].bundle) != 0) continue;
                done[j] = 1;
                if (gApps[j].isApp && !gApps[rep].isApp) rep = j;
                else if (gApps[j].isApp == gApps[rep].isApp && gApps[j].playing && !gApps[rep].playing) rep = j;
            }
        }
        // audible: the group has a running pipe whose input was non-silent recently;
        // without pipes (no permission) fall back to CoreAudio's running-output flag.
        int audible = 0, hasPipe = 0;
        double nowS = CFAbsoluteTimeGetCurrent();
        for (int j = 0; j < VM_MAX_APPS; j++) {
            if (!gApps[j].used) continue;
            if (j != rep && (!gApps[rep].bundle[0] || strcmp(gApps[j].bundle, gApps[rep].bundle) != 0)) continue;
            for (int s = 0; s < VM_MAX_TAPS; s++) {
                if (!gPipes[s].used || gPipes[s].pid != gApps[j].pid) continue;
                hasPipe = 1;
                if (gPipes[s].callbacks > 0 && nowS - gPipes[s].lastSignal < 0.8) audible = 1;
            }
        }
        if (!hasPipe) for (int j = 0; j < VM_MAX_APPS; j++) if (gApps[j].used && (j == rep || (gApps[rep].bundle[0] && strcmp(gApps[j].bundle, gApps[rep].bundle) == 0)) && gApps[j].playing) audible = 1;
        char nameEsc[VM_NAME_LEN * 2], devEsc[1024];
        jsonEscape(gApps[rep].name, nameEsc, sizeof nameEsc);
        jsonEscape(gApps[rep].device, devEsc, sizeof devEsc);
        len += (size_t)snprintf(buf + len, cap - len,
            "%s{\"pid\":%d,\"name\":\"%s\",\"volume\":%.3f,\"muted\":%s,\"playing\":%s,\"device\":\"%s\"}",
            first ? "" : ",", (int)gApps[rep].pid, nameEsc, gApps[rep].volume, gApps[rep].muted ? "true" : "false", audible ? "true" : "false", devEsc);
        first = 0;
    }
    len += (size_t)snprintf(buf + len, cap - len, "]}");
    pthread_mutex_unlock(&gLock);
    return buf;
}

#pragma mark - Output devices

static int deviceHasOutput(AudioDeviceID dev) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &size) != noErr || size == 0) return 0;
    AudioBufferList *bl = (AudioBufferList *)malloc(size);
    if (!bl) return 0;
    int ok = 0;
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, bl) == noErr) {
        for (UInt32 i = 0; i < bl->mNumberBuffers; i++) if (bl->mBuffers[i].mNumberChannels > 0) { ok = 1; break; }
    }
    free(bl);
    return ok;
}

// IOBluetoothDevice exposes battery through private accessors; missing accessor or 0 means unknown.
static int vm_pick_battery(int single, int left, int right, int combined) {
    if (single > 0) return single;
    if (left > 0 && right > 0) return (left + right) / 2;
    if (left > 0) return left;
    if (right > 0) return right;
    return combined > 0 ? combined : -1;
}

static int vm_bt_byte(id dev, const char *selName) {
    SEL s = NSSelectorFromString([NSString stringWithUTF8String:selName]);
    if (![dev respondsToSelector:s]) return -1;
    Method m = class_getInstanceMethod(object_getClass(dev), s);
    if (!m || method_getTypeEncoding(m)[0] != 'C') return -1;
    return ((unsigned char (*)(id, SEL))objc_msgSend)(dev, s);
}

int vm_bt_battery(const char *name) {
    if (!name || !*name) return -1;
    NSString *want = [NSString stringWithUTF8String:name];
    for (IOBluetoothDevice *d in [IOBluetoothDevice pairedDevices]) {
        if (![d isConnected] || ![[d name] isEqualToString:want]) continue;
        return vm_pick_battery(vm_bt_byte(d, "batteryPercentSingle"), vm_bt_byte(d, "batteryPercentLeft"),
                               vm_bt_byte(d, "batteryPercentRight"), vm_bt_byte(d, "batteryPercentCombined"));
    }
    return -1;
}

static const char *vm_bt_type_label(BluetoothDeviceClassMajor major, BluetoothDeviceClassMinor minor) {
    if (major == kBluetoothDeviceClassMajorAudio) {
        switch (minor) {
            case kBluetoothDeviceClassMinorAudioHeadset:
            case kBluetoothDeviceClassMinorAudioHandsFree:
            case kBluetoothDeviceClassMinorAudioHeadphones: return "蓝牙耳机";
            case kBluetoothDeviceClassMinorAudioLoudspeaker:
            case kBluetoothDeviceClassMinorAudioHiFi:
            case kBluetoothDeviceClassMinorAudioPortable: return "蓝牙音箱";
            default: return "蓝牙音频设备";
        }
    }
    return "蓝牙设备";
}

char *vm_bt_devices_json(void) {
    NSMutableArray *arr = [NSMutableArray array];
    for (IOBluetoothDevice *d in [IOBluetoothDevice pairedDevices]) {
        if (![d isConnected]) continue;
        NSString *name = [d name];
        if (name.length == 0) continue;
        int batt = vm_pick_battery(vm_bt_byte(d, "batteryPercentSingle"), vm_bt_byte(d, "batteryPercentLeft"),
                                   vm_bt_byte(d, "batteryPercentRight"), vm_bt_byte(d, "batteryPercentCombined"));
        [arr addObject:@{ @"name": name,
                          @"type": [NSString stringWithUTF8String:vm_bt_type_label([d deviceClassMajor], [d deviceClassMinor])],
                          @"battery": @(batt) }];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:arr options:0 error:nil];
    if (!data) return strdup("[]");
    return strndup((const char *)data.bytes, data.length);
}

static int vm_contains_ci(const char *s, const char *needle) {
    if (!s || !needle || !*needle) return 0;
    size_t n = strlen(needle);
    for (; *s; s++) if (strncasecmp(s, needle, n) == 0) return 1;
    return 0;
}

// 输出设备在界面上只分两类图标：耳机（headphones）/ 喇叭（speaker）。
// 先看名字里的关键词，再看传输方式；内建口靠数据源名区分耳机孔还是内置扬声器。
static const char *vm_output_kind(UInt32 transport, const char *dataSource, const char *name) {
    static const char *speakerWords[] = { "speaker", "soundbar", "sound bar", "monitor", "音箱", "音响", "扬声器", "显示器", "电视", NULL };
    static const char *headWords[] = { "headphone", "headset", "earphone", "earbud", "earpods", "airpods", "耳机", "耳麦", NULL };
    // 数据源名比设备名更准：内建设备名一直叫 "… Speakers"，插耳机时只有数据源变成 Headphones。
    for (int i = 0; speakerWords[i]; i++) if (vm_contains_ci(dataSource, speakerWords[i])) return "speaker";
    for (int i = 0; headWords[i]; i++) if (vm_contains_ci(dataSource, headWords[i])) return "headphones";
    for (int i = 0; speakerWords[i]; i++) if (vm_contains_ci(name, speakerWords[i])) return "speaker";
    for (int i = 0; headWords[i]; i++) if (vm_contains_ci(name, headWords[i])) return "headphones";
    if (transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE) return "headphones";
    return "speaker";
}

static void copyDataSourceName(AudioDeviceID dev, char *out, size_t outLen) {
    if (outLen) out[0] = 0;
    UInt32 src = 0, size = sizeof(src);
    AudioObjectPropertyAddress addr = { kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &src) != noErr) return;
    CFStringRef name = NULL;
    AudioValueTranslation tr = { &src, sizeof(src), &name, sizeof(name) };
    size = sizeof(tr);
    AudioObjectPropertyAddress naddr = { kAudioDevicePropertyDataSourceNameForIDCFString, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    if (AudioObjectGetPropertyData(dev, &naddr, 0, NULL, &size, &tr) != noErr || !name) return;
    CFStringGetCString(name, out, (CFIndex)outLen, kCFStringEncodingUTF8);
    CFRelease(name);
}

char *vm_outputs_json(void) {
    size_t cap = 8192;
    char *buf = (char *)malloc(cap);
    if (!buf) return NULL;
    size_t len = 0;
    len += (size_t)snprintf(buf + len, cap - len, "[");
    AudioObjectPropertyAddress addr = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    AudioDeviceID *devs = NULL;
    int n = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) == noErr && size > 0) {
        n = (int)(size / sizeof(AudioDeviceID));
        devs = (AudioDeviceID *)calloc((size_t)n, sizeof(AudioDeviceID));
        if (devs && AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, devs) != noErr) n = 0;
    }
    AudioDeviceID cur = defaultOutputDevice();
    int first = 1;
    for (int i = 0; i < n && len + 700 < cap; i++) {
        UInt32 transport = 0, alive = 0;
        if (getU32(devs[i], kAudioDevicePropertyTransportType, &transport) != noErr) continue;
        if (transport == kAudioDeviceTransportTypeAggregate) continue; // hides our private tap aggregates and user aggregates
        if (getU32(devs[i], kAudioDevicePropertyDeviceIsAlive, &alive) == noErr && !alive) continue;
        if (!deviceHasOutput(devs[i])) continue;
        char name[VM_NAME_LEN] = "", uid[256] = "";
        if (!copyStringProp(devs[i], kAudioObjectPropertyName, name, sizeof name)) continue;
        if (!copyStringProp(devs[i], kAudioDevicePropertyDeviceUID, uid, sizeof uid) || !uid[0]) continue;
        char nameEsc[VM_NAME_LEN * 2], uidEsc[512];
        jsonEscape(name, nameEsc, sizeof nameEsc);
        jsonEscape(uid, uidEsc, sizeof uidEsc);
        char dataSource[VM_NAME_LEN] = "";
        copyDataSourceName(devs[i], dataSource, sizeof dataSource);
        const char *kind = vm_output_kind(transport, dataSource, name);
        len += (size_t)snprintf(buf + len, cap - len, "%s{\"uid\":\"%s\",\"name\":\"%s\",\"current\":%s,\"kind\":\"%s\"}",
                                first ? "" : ",", uidEsc, nameEsc, devs[i] == cur ? "true" : "false", kind);
        first = 0;
    }
    if (devs) free(devs);
    len += (size_t)snprintf(buf + len, cap - len, "]");
    return buf;
}

int vm_set_output(const char *uid) {
    if (!uid || !uid[0]) return -1;
    AudioObjectPropertyAddress addr = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) != noErr || size == 0) return -1;
    int n = (int)(size / sizeof(AudioDeviceID));
    AudioDeviceID *devs = (AudioDeviceID *)calloc((size_t)n, sizeof(AudioDeviceID));
    if (!devs) return -1;
    int ret = -1;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, devs) == noErr) {
        for (int i = 0; i < n; i++) {
            char duid[256] = "";
            if (!copyStringProp(devs[i], kAudioDevicePropertyDeviceUID, duid, sizeof duid)) continue;
            if (strcmp(duid, uid) != 0 || !deviceHasOutput(devs[i])) continue;
            AudioObjectPropertyAddress sa = { kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            AudioDeviceID d = devs[i];
            ret = (int)AudioObjectSetPropertyData(kAudioObjectSystemObject, &sa, 0, NULL, sizeof d, &d);
            break;
        }
    }
    free(devs);
    return ret;
}

#pragma mark - System media keys

// cmd: 0 play/pause toggle, 1 next, 2 previous. Posts the hardware media key (NX_SYSDEFINED) that
// every player / the system Now Playing routes (MediaRemote's send-command was a no-op on macOS 15).
int vm_media_command(int cmd) {
    int key = cmd == 0 ? 16 : (cmd == 1 ? 17 : 18); // NX_KEYTYPE_PLAY / NEXT / PREVIOUS
    for (int i = 0; i < 2; i++) {
        int flags = i == 0 ? 0xa00 : 0xb00;
        NSEvent *e = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:8 data1:((key << 16) | flags) data2:-1];
        CGEventPost(kCGHIDEventTap, e.CGEvent);
        usleep(30000);
    }
    return 0;
}

void vm_free(char *p) { free(p); }
