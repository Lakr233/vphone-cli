#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <spawn.h>
#include <sys/types.h>
#ifdef __OBJC__
#import <Foundation/Foundation.h>
#endif

// MARK: - Spawning

// tvOS has posix_spawn and execv, and libSystem exports them there as on iOS,
// but the AppleTVOS SDK declares them unavailable. vphoned is built for both
// from one source, so it calls the same libSystem symbols under these names.
int vp_posix_spawn(pid_t * _Nullable pid, const char * _Nonnull path,
    const posix_spawn_file_actions_t _Nullable * _Nullable actions,
    const posix_spawnattr_t _Nullable * _Nullable attributes,
    char * _Nullable const argv[_Nonnull], char * _Nullable const envp[_Nullable]) __asm__("_posix_spawn");
int vp_spawn_file_actions_init(posix_spawn_file_actions_t _Nullable * _Nonnull actions)
    __asm__("_posix_spawn_file_actions_init");
int vp_spawn_file_actions_destroy(posix_spawn_file_actions_t _Nullable * _Nonnull actions)
    __asm__("_posix_spawn_file_actions_destroy");
int vp_spawn_file_actions_addclose(posix_spawn_file_actions_t _Nullable * _Nonnull actions, int descriptor)
    __asm__("_posix_spawn_file_actions_addclose");
int vp_spawn_file_actions_adddup2(posix_spawn_file_actions_t _Nullable * _Nonnull actions, int descriptor, int target)
    __asm__("_posix_spawn_file_actions_adddup2");
int vp_spawn_file_actions_addopen(posix_spawn_file_actions_t _Nullable * _Nonnull actions, int descriptor,
    const char * _Nonnull path, int flags, mode_t mode) __asm__("_posix_spawn_file_actions_addopen");
int vp_spawnattr_init(posix_spawnattr_t _Nullable * _Nonnull attributes) __asm__("_posix_spawnattr_init");
int vp_spawnattr_destroy(posix_spawnattr_t _Nullable * _Nonnull attributes) __asm__("_posix_spawnattr_destroy");
int vp_spawnattr_setflags(posix_spawnattr_t _Nullable * _Nonnull attributes, short flags)
    __asm__("_posix_spawnattr_setflags");
int vp_execv(const char * _Nonnull path, char * _Nullable const argv[_Nonnull]) __asm__("_execv");

// Private in libsystem_kernel's spawn_private.h.
int posix_spawnattr_setprocesstype_np(posix_spawnattr_t _Nullable * _Nonnull attributes, const int type);
enum {
    VPSpawnProcessTypeApp = 0x100,
    VPSpawnProcessTypeInteractiveDaemon = 0x400,
};

/// Starts @path as a process of @type. A type that is refused is not an error:
/// the program then starts as this one did.
static inline int vp_spawn_as(int type, pid_t * _Nullable pid, const char * _Nonnull path,
    const posix_spawn_file_actions_t _Nullable * _Nullable actions,
    const posix_spawnattr_t _Nullable * _Nullable attributes,
    char * _Nullable const argv[_Nonnull], char * _Nullable const envp[_Nullable]) {
    posix_spawnattr_t own = NULL;
    if (attributes == NULL) {
        int error = vp_spawnattr_init(&own);
        if (error != 0) return error;
    }
    (void)posix_spawnattr_setprocesstype_np(attributes != NULL ? (posix_spawnattr_t *)attributes : &own, type);
    int error = vp_posix_spawn(pid, path, actions, attributes != NULL ? attributes : &own, argv, envp);
    if (attributes == NULL) vp_spawnattr_destroy(&own);
    return error;
}

/// For every program that vphoned runs. A child inherits the process type, and
/// vphoned's own, an app's, would keep the main thread of a shell command ahead
/// of all others for as long as it runs.
static inline int vp_spawn(pid_t * _Nullable pid, const char * _Nonnull path,
    const posix_spawn_file_actions_t _Nullable * _Nullable actions,
    const posix_spawnattr_t _Nullable * _Nullable attributes,
    char * _Nullable const argv[_Nonnull], char * _Nullable const envp[_Nullable]) {
    return vp_spawn_as(VPSpawnProcessTypeInteractiveDaemon, pid, path, actions, attributes, argv, envp);
}

// Keep legacy bridge pointers explicitly unspecified: their Swift import stays
// unchanged while sharing this header with APIs that declare nonnull pointers.
// Do not assume nonnull for error strings or optional output parameters.

/// Sign all executable code in an extracted app. Returns a malloc-owned error or NULL.
char * _Null_unspecified vp_sign_app_for_install(const char * _Null_unspecified appPath, const char * _Null_unspecified certificatePath);
void vp_native_bootstrap_cached_binary(void);
void vp_native_confirm_cached_binary(void);
/// 0 = launchd proxy, 1 = --io worker, 2 = --session, -1 = invalid arguments.
int vp_native_process_mode(void);
int vp_native_run_proxy(void);
int vp_native_watch_proxy(void);

/// Listen for connections from the host on a vsock port. Returns the socket, or
/// -1 with errno set. Unlike a plain bind() and listen(), it notices when the
/// kernel has dropped the socket in between, and opens another.
int vp_vsock_listen(uint32_t port, int backlog);

// MARK: - Scripting Sessions

/// Lead a process group of the session's own, and take its terminal, when it
/// has one, as the controlling terminal. A `--session` process calls this
/// before anything else runs: the worker ends a session by its group.
void vp_session_detach(void);

/// Replace this `--session exec <program>` process with the program, on the
/// session's terminal. Returns only when that fails, with the exit status.
int vp_session_exec(void);

/// Run one program and collect what it writes, for a script's `proc.run`.
/// `input` may be NULL. Both outputs are malloc-owned and always set on
/// success. Returns 0, or an errno value; `*status` is the wait status.
int vp_spawn_collect(const char * _Nonnull path, const char * _Nullable const * _Nonnull argv,
                     const char * _Nullable input, int * _Nonnull status,
                     char * _Nullable * _Nonnull output, char * _Nullable * _Nonnull errors);

/// Start a session process on a pseudo-terminal, as a session leader with the
/// terminal as its controlling one, so job control and ^C work. `program` is
/// NULL for the built-in REPL or an absolute path to run instead. Returns the
/// master descriptor and sets `*pid`, or -1 with errno set.
int vp_session_open(const char * _Nullable program, int columns, int rows, pid_t * _Nonnull pid);

/// Tell a session's terminal its new size and signal the foreground group.
void vp_session_resize(int master, int columns, int rows);

/// Close a session: hang the terminal up, SIGKILL what is left after `grace`
/// seconds, and reap it. Returns the wait status, or -1.
int vp_session_close(int master, pid_t pid, double grace);

/// Evaluate `source` in a one-shot session process, which ends with it.
/// Returns the malloc-owned JSON object the session printed, or NULL with
/// `*status` holding the wait status; `timeout` seconds kills it first.
char * _Nullable vp_session_evaluate(const char * _Nonnull source, double timeout, int * _Nonnull status);
void vp_vcam_start(void);
/// Publish the HomePod MiniDisplay HID device when firmware has its geometry.
/// The device and its callback queue live for the worker process lifetime.
void vp_homepod_display_start(void);
bool vp_homepod_display_is_configured(void);
/// Latest guest-written MiniDisplay frame and geometry, malloc-owned JSON.
char * _Null_unspecified vp_homepod_display_copy_json(void);
/// SoundBoardServices debug controls, available only on HomePod firmware.
bool vp_homepod_debug_available(void);
/// Validated operation result or error, returned as malloc-owned JSON.
char * _Null_unspecified vp_homepod_debug_copy_json(const char * _Null_unspecified operation, const char * _Null_unspecified arguments_json);

/// HomeView's native distance-derived level-of-detail override. A NULL mode
/// reads the current environment; otherwise automatic, near, standard or far.
/// Automatic clears all native environment simulation overrides. Its RPC caller
/// must require explicit reset_environment acknowledgement before invoking it.
/// Availability here is an artifact/ABI capability, not a live service verdict.
bool vp_homeview_distance_available(void);
char * _Null_unspecified vp_homeview_distance_copy_json(const char * _Null_unspecified mode);

/// Native visionOS system-environment immersion. Availability checks artifact
/// identity and method ABI; each call independently reads back the native level.
bool vp_visionos_immersion_available(void);
char * _Null_unspecified vp_visionos_immersion_copy_json(double level, bool apply);

/// Native in-guest CPU (Geekbench-class), Metal GPU (3DMark-class), and storage benchmark.
char * _Null_unspecified vp_benchmark_copy_json(const char * _Null_unspecified profile);

/// Load the IOKit digitizer symbols used for multi-finger injection. Idempotent,
/// safe to call more than once; returns false (injection then stays a no-op)
/// on bases that do not expose the private symbols.
bool vp_hid_load(void);
/// Register a HID touchscreen on a guest that has none, the route backboardd
/// needs for injected touches (vphoned_touchscreen.m). The caller decides which
/// guests get one: `GuestRuntimePlatform.registersTouchscreen`.
void vp_touchscreen_start(void);
/// Give the guest a HID keyboard fed by the VirtIO keyboard, which iOS runs no
/// event driver on, from the first key typed (vphoned_keyboard.m). Logs one
/// line, whatever the outcome.
void vp_keyboard_start(void);
/// Register the opt-in iOS 16 lab's missing main touchscreen service.
void vp_ios16_touchscreen_start(void);
/// Maintain the explicitly selected fresh ephemeral lab's UI-only lease.
void vp_ios16_keybagless_ui_start(void);
/// A keyboard/consumer hold transition, including KeyboardLongPress on release.
bool vp_hid_keyboard_hold(uint16_t page, uint16_t usage, bool down);

/// Inject one two-finger digitizer event, the shape a trackpad pinch needs.
/// Phase is 0 = down, 1 = move, 3 = up; coordinates are normalized 0..1 with
/// the origin at the top-left. Neither icli's `input.touch` nor its
/// `touchSequence` can carry two fingers at once, which is why this exists.
void vp_hid_touch2(int phase, double x1, double y1, double x2, double y2);

/// Inject one finger that started at a screen edge, with the digitizer edge
/// flags UIKit's screen-edge gestures (home, Control Center) require. `edge` is
/// the host's `_VZTouch` swipeAim code: 1 top, 2 bottom, 4 right, 8 left.
/// Phase and coordinates as for vp_hid_touch2.
void vp_hid_touch_edge(int phase, double x, double y, int edge);

/// Turn the display on without pressing a button. False when
/// SpringBoardServices has no SBSUndimScreen.
bool vp_screen_undim(void);
/// Call `touched` on a private queue when a finger lands on the screen while
/// SpringBoard has it blanked, at most every half second: the tap a phone's
/// touch controller reports as a wake gesture.
void vp_tap_to_wake_start(void (* _Nonnull touched)(void));
bool vp_device_pose_set(int deviceOrientation, int hingeState, int tabletopPose);
/// Fold a foldable guest through SpringBoard's display tool service: sweep
/// its hinge pose to `position` (0 closed, 1 open flat) and swap displays on
/// the way. `durationSeconds` < 0 is the per-direction default, 0 an instant
/// swap; `deviceOrientation` 0 keeps the current one; `profileOverride` 0
/// keeps SpringBoard's profile, 1 fade, 2 continuous. Returns 1 once
/// SpringBoard reports the swap finished, 0 when no reply came within
/// `timeoutSeconds` (an unentitled client is never answered), -1 when this
/// guest has no such service.
int vp_display_swap(double position, double durationSeconds, int deviceOrientation, int profileOverride,
                    double timeoutSeconds);
/// Publish the device orientation (1 portrait … 4 landscape-right) for the
/// device state DeviceHub reads (libdevicehubfix in dtdeviceinfod).
void vp_device_orientation_publish(int deviceOrientation);
/// Whether this guest is a foldable product (iPhone Duo).
bool vp_devicehub_is_foldable(void);
/// Whether this guest's CoreMotion has a foldable's angle and device-state
/// capabilities (the foldable product-id). Then locationd relays the virtual
/// hinge's host controls into CoreMotion and SpringBoard reads its pose from
/// there; otherwise only the test-automation pose override reaches it.
bool vp_core_motion_hinge(void);

/// Ask launchd to shut the guest down and halt. Returns 0 once the request is
/// accepted, otherwise an errno value. Needs root.
int vp_system_halt(void);

/// Whether timed sets the clock itself (Settings' Set Automatically): 1 on,
/// 0 off, -1 when CoreTime does not offer it, -2 when timed did not answer.
int vp_clock_automatic(void);

/// Turn timed's automatic time on or off, as Set Automatically does for the
/// clock. timed sends no reply, so the caller reads it back. 0 once sent, -1
/// when CoreTime does not offer it, -2 when timed did not take it within 3
/// seconds. Needs com.apple.timed.
int vp_clock_set_automatic(bool enabled);

/// Offer timed `unixTime`, good to `uncertainty` seconds, as an NTP result.
/// timed weighs it against what it has and sets the clock itself; nothing is
/// returned, so the caller reads the clock. 0 once sent, -1 when CoreTime has
/// no TMSetSourceTime, -2 when timed did not take it within 3 seconds. Needs
/// com.apple.timed and NTP in com.apple.timed.sources.
int vp_clock_offer(double unixTime, double uncertainty);

typedef struct {
    int32_t pid;
    int32_t ppid;
    uint32_t uid;
    double start_time;
    double cpu_seconds;
    uint64_t footprint_bytes;
    uint64_t resident_bytes;
    bool has_task_info;
    uint8_t comm[17]; // kinfo_proc.p_comm, including the NUL terminator
} VPProcessUsage;

/// Identity and resource usage for one process. Returns false when the process is gone.
bool vp_process_usage(int pid, VPProcessUsage * _Null_unspecified usage);

/// Make `serial` the USB serial string the host sees, re-enumerating only when
/// it changes or `force` is set (`*changed`). Returns a malloc-owned error or NULL.
char * _Null_unspecified vp_usb_set_serial(const char * _Null_unspecified serial, bool force, bool * _Null_unspecified changed);

/// The guest's own USB serial, built from `/chosen` `chip-id` and
/// `unique-chip-id`. malloc-owned, or NULL when the device tree lacks either.
char * _Null_unspecified vp_usb_own_serial(void);

/// Register the Apple app bundle at `app_path`, inside the bundle container
/// `container_path`, with LaunchServices as a deletable system app. Returns a
/// malloc-owned error or NULL, with the registration call that worked in
/// `*method` (malloc-owned).
char * _Null_unspecified vp_ls_register_system_app(const char * _Null_unspecified app_path, const char * _Null_unspecified container_path, char * _Null_unspecified * _Null_unspecified method);
char * _Null_unspecified vp_ls_system_app_state(const char * _Null_unspecified bundle_id);
char * _Null_unspecified vp_ls_unregister_system_app(const char * _Null_unspecified bundle_id, const char * _Null_unspecified app_path);

#ifdef __OBJC__
/// Read-only HID service geometry and report descriptors; no event is sent.
NSDictionary<NSString *, id> * _Nonnull vp_hid_input_devices(void);

/// `bundle_path` and `name` of one installed app, or nil when LaunchServices
/// does not list it or is still installing it, and for a part of the system
/// such as SpringBoard.
NSDictionary<NSString *, NSString *> * _Nullable vp_app_record(NSString * _Nonnull bundleID);
/// The complete icli row of a registered container app, or nil for a full lookup.
NSDictionary<NSString *, id> * _Nullable vp_app_details(NSString * _Nonnull bundleID);
/// `bundle_id` and `pid` of every app RunningBoard reports as running. With an
/// executable also each process that runs it, marked with `runs_executable`.
/// nil when RunningBoard or the process list cannot be read.
NSArray<NSDictionary<NSString *, id> *> * _Nullable vp_app_processes(NSString * _Nullable executable);
/// icli's launch without a wait: 0 accepted, 1 refused by the lock, 2 refused.
int vp_launch_app(NSString * _Nonnull bundleID, NSString * _Nullable * _Nonnull reason);

/// The configured radians/second and the injected HID provider's heartbeat.
NSDictionary * _Null_unspecified vp_gyro_get(void);
BOOL vp_gyro_set(double x, double y, double z, bool enabled);
/// The backboardd HID gravity provider used by display.rotation.
NSDictionary * _Nonnull vp_accelerometer_get(void);
BOOL vp_accelerometer_set_orientation(NSString * _Nonnull spec);
/// The virtual hinge HID provider behind display.posture: the fold angle
/// (degrees, closed 0) and the device orientation it stores (1 portrait … 6
/// face down, 0 before any), whether they were ever stored, and whether the
/// provider in backboardd is enumerated and current.
NSDictionary<NSString *, id> * _Nonnull vp_hinge_get(void);
/// On an iPhone Duo, hand every control Xcode's DeviceHub sends (a decoded
/// dictionary with `source`, `type` and `value`) to `handler`, on a serial
/// queue of its own. False on any other device or without the HID API.
bool vp_devicehub_controls_start(void (^_Nonnull handler)(NSDictionary * _Nonnull control));
/// Publish a hinge reading (degrees, and the hinge state it names) where the
/// hinge stand-ins in dtdeviceinfod read the virtual hinge's newest sample,
/// without moving the hinge.
void vp_hinge_reading_publish(double angleDegrees, int hingeState);
/// Whether the device tree node at `path` (an `IODeviceTree:` path) has the
/// property `name`, whatever its value.
bool vp_device_tree_has_property(const char * _Nonnull path, const char * _Nonnull name);
/// Whether the device tree node at `path` has a `CFData` or `CFString` property
/// `name` whose bytes begin with `prefix`.
bool vp_device_tree_property_has_prefix(
    const char * _Nonnull path,
    const char * _Nonnull name,
    const char * _Nonnull prefix);

/// Every display-ish IOService object the guest published, with its small
/// properties: what the display stack bound, for the foldable display work.
NSArray * _Nonnull vp_display_probe(void);
/// Read-only CoreAnimation display modes and capability surface.
NSDictionary<NSString *, id> * _Nonnull vp_display_modes(void);
/// Main display dot pitch in PPI from IOMobileFramebufferGetDotPitch, or 0
/// when unavailable.
uint32_t vp_main_display_dot_pitch(void);
/// Read-only active FrontBoard bounds/reference bounds in points, point scale
/// and raw interface orientation (1…4), plus an independent CoreAnimation
/// inventory with native bounds and rotations. No display-type enum mapping
/// is inferred. Requires a background caller and the worker's main run loop.
/// The 1.5 s admission/completion deadline cannot interrupt a private call
/// already running; its monitor remains owned until main-thread cleanup.
/// No foreground app, scene or atomic epoch is inferred.
NSDictionary<NSString *, id> * _Nonnull vp_display_layout(void);
/// The same bounded observation, including all layout scenes matching the
/// supplied bundle. The caller must verify foreground process ownership.
/// An unreadable or capped scene inventory cannot establish uniqueness.
NSDictionary<NSString *, id> * _Nonnull vp_display_layout_for_application(NSString * _Nonnull bundle);
/// Each AX query owns its monitor for both live layout and CADisplay reads.
/// Only a successful read-only query may return it for the same foreground PID.
@interface VPLayoutQuery : NSObject
@property(nonatomic) int32_t readerPID;
- (void)finishReading:(NSString * _Nonnull)bundle NS_SWIFT_NAME(finishReading(_:));
- (NSDictionary<NSString *, id> * _Nonnull)readBundle:(NSString * _Nonnull)bundle
                                          confirming:(BOOL)confirming NS_SWIFT_NAME(read(_:confirming:));
@end
/// Raw pixels for a uniquely bound active display, without resizing or rotation.
/// The response deadline does not release admission while a private call runs.
/// Matching metadata is not an atomic epoch or proof of content/color fidelity.
NSDictionary<NSString *, id> * _Nonnull vp_display_capture_active(void);
NSDictionary<NSString *, id> * _Nonnull vp_external_display_status(void);
NSDictionary<NSString *, id> * _Nonnull vp_external_display_diagnostics(void);
NSDictionary<NSString *, id> * _Nonnull vp_external_display_configure(BOOL enabled, NSInteger width, NSInteger height);
NSData * _Nullable vp_external_display_frame(NSString * _Nullable * _Nullable error);
NSDictionary<NSString *, id> * _Nonnull vp_device_pose_get(void);
/// Set the hinge to `angleDegrees` at once. `orientation` is CoreMotion's
/// device orientation for the host controls (1 portrait … 6 face down), or 0
/// to keep the stored one.
BOOL vp_hinge_set(double angleDegrees, int orientation);
/// Store `angleDegrees` as the hinge's angle, keeping its orientation, without
/// a host-control event or waiting for the provider: the relay already has the
/// angle, and the hinge keeps it for its periodic resend.
bool vp_hinge_note(double angleDegrees);
/// Sweep the hinge to `targetDegrees` the way Apple's Duo tooling does: over
/// a profiled transition (0 continuous fold, 1 fade-in-out), `durationMs` < 0
/// the per-direction default (opening faster than closing), 0 an instant
/// swap. `orientation` as for `vp_hinge_set`. Returns false on an
/// out-of-range request.
BOOL vp_hinge_sweep(double targetDegrees, double durationMs, int profile, int orientation);
NSDictionary * _Null_unspecified vp_attitude_get(void);
NSDictionary * _Null_unspecified vp_cellular_get(void);
int vp_cellular_set(int expected, bool enabled, NSString * _Nonnull line1, NSString * _Nonnull line2, int dataLine, int voiceLine, bool firstOn, bool secondOn, NSString * _Nonnull carrier1, NSString * _Nonnull carrier2);
NSDictionary * _Null_unspecified vp_altimeter_get(void);
BOOL vp_altimeter_set(double pressure, bool enabled);
NSDictionary * _Null_unspecified vp_vector_get(bool magnetic);
BOOL vp_vector_set(bool magnetic, double x, double y, double z, bool enabled);
BOOL vp_attitude_set(double roll, double pitch, double yaw, bool enabled);

/// Snapshot-local nested accessibility tree, using actual private iOS child links.
NSDictionary * _Null_unspecified vp_ax_hierarchy(int pid, int maxElements, int maxDepth, int timeoutMS);

/// IcliKit's accessibility queries against `pid` alone. IcliKit's own helpers need a verified frontmost
/// app, which the Home Screen is not on every guest, and add what SpringBoard draws over the app.
/// Each returns the JSON text, or nil on a NULL result.
NSString * _Nullable vp_icli_ax_elements(int pid, int maxElements);
NSString * _Nullable vp_icli_ax_element_at(int pid, double x, double y);

/// Resolves one element of `pid`'s accessibility tree by `selector` (text, identifier, role,
/// match, index, path) and performs `operation` (op: attributes, action, focus, set_value).
/// Returns the result, or `{error, message, count?}` with error one of not_found, ambiguous,
/// stale, ax_failure, unavailable, invalid_request.
NSDictionary * _Null_unspecified vp_ax_element(int pid, NSDictionary * _Null_unspecified selector, NSDictionary * _Null_unspecified operation);

/// Accessibility features through libAccessibility: `{features, unavailable}` for `feature` (all when
/// nil), and `{feature, value}` read back after a set. Failures are `{error, message}` with error one
/// of invalid_request, unavailable, ax_failure.
NSDictionary * _Null_unspecified vp_ax_settings_get(NSString * _Null_unspecified feature);
NSDictionary * _Null_unspecified vp_ax_settings_set(NSString * _Null_unspecified feature, id _Null_unspecified value);

/// Apply configd's network preferences as they are, changing nothing: every process
/// watching them, configd's preferences monitor first, reads them again and
/// publishes what it derives from them.
BOOL vp_preferences_apply(NSString * _Null_unspecified * _Null_unspecified error);
#endif
