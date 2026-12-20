#ifndef VM_ENGINE_H
#define VM_ENGINE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Starts the audio engine: scans running audio processes and manages taps.
void vm_start(void);
void vm_shutdown(void);

// Returns a malloc'd JSON snapshot: {"output","error","perm","apps":[{pid,name,volume,muted,playing}]}
// Free the returned pointer with vm_free().
char *vm_snapshot_json(void);
void vm_free(char *p);

void vm_output_name(char *buf, int len);
void vm_set_volume(int32_t pid, double volume);   // volume 0..1
void vm_set_muted(int32_t pid, int muted);
const char *vm_last_error(void);

char *vm_outputs_json(void);   // malloc'd JSON array of output devices
int vm_set_output(const char *uid); // switch default output device, 0 on success
int vm_media_command(int cmd); // 0 play/pause, 1 next, 2 previous
void vm_set_app_device(int32_t pid, const char *uid); // route this app's audio to an output device UID ("" = system default)
int vm_bt_battery(const char *name); // Bluetooth device battery 0..100, -1 if unknown/not connected
char *vm_bt_devices_json(void); // malloc'd JSON array of connected paired Bluetooth devices: [{"name","type","battery"}]


// System audio capture permission (TCC "kTCCServiceAudioCapture"): 0 granted, 1 denied, -1 unknown.
int vm_permission_status(void);
// Shows the system prompt asking for audio capture permission (no-op when already granted).
void vm_request_permission(void);

#ifdef __cplusplus
}
#endif

#endif
