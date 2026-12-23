/*
 * vphoned_pose — set a foldable guest's device pose, and the virtual hinge
 * angle behind it.
 *
 * A VM has no hinge, and SpringBoard only consumes CoreMotion's hinge angle
 * and magic pose on a board CoreMotion recognizes with two always-connected
 * displays. SpringBoardServices' test-automation client sets the pose
 * directly: SpringBoard builds a synthetic magic pose from the device
 * orientation, hinge state and tabletop pose, and derives the hinge angle
 * from the hinge state. The server checks the client for
 * com.apple.springboard.testautomation, which vphoned carries.
 *
 * A fold to a position goes through SpringBoardServices' display tool
 * client instead, the service behind Apple's suiatool swap: SpringBoard
 * sweeps its pose itself and swaps displays on the way, as on hardware. The
 * server checks for com.apple.springboard.sbdisplay.service.
 *
 * The classes are resolved at run time, so a base without them reports
 * false (or -1).
 */

#import "Include/VphonedNative.h"
#import "../../VPhoneGuestComponents/Hinge/VPhoneHingeState.h"

#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include <notify.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>

/// The override `-[SBSTestAutomationService setDevicePoseOverride:]` takes, as
/// SpringBoard's handler reads it: a 64-bit orientation, then the device
/// orientation, hinge state and tabletop pose as 32-bit values.
typedef struct {
    int64_t orientation;
    int32_t deviceOrientation;
    int32_t hingeState;
    int32_t tabletopPose;
} VPDevicePoseOverride;

bool vp_device_pose_set(int deviceOrientation, int hingeState, int tabletopPose) {
    static Class service;
    static SEL selector;
    static bool abiValid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
        service = NSClassFromString(@"SBSTestAutomationService");
        selector = NSSelectorFromString(@"setDevicePoseOverride:");
        Method method = service ? class_getInstanceMethod(service, selector) : NULL;
        const char *encoding = method ? method_getTypeEncoding(method) : NULL;
        abiValid = encoding && (strcmp(encoding, "v40@0:8{?=qiii}16") == 0 || strstr(encoding, "{?=qiii}") != NULL);
    });
    if (!service || !abiValid) return false;
    id client = [service new];
    VPDevicePoseOverride pose = {deviceOrientation, deviceOrientation, hingeState, tabletopPose};
    ((void (*)(id, SEL, VPDevicePoseOverride))objc_msgSend)(client, selector, pose);
    return true;
}

/// The settings `-[SBSDisplayToolService swapDisplayWithSettings:completion:]`
/// takes (iOS 27.1), the swap Apple's Duo tooling runs. The client sends the
/// duration (seconds, < 0 the per-direction default, 0 an instant swap),
/// device orientation (0 the current one), profile override (0 none, 1 fade,
/// 2 continuous), whether to reply only once the swap has finished, the
/// target mode (1 an absolute hinge position) and that position (0 closed, 1
/// open flat); the first and last fields stay on the client.
typedef struct {
    int64_t state;
    double duration;
    int64_t deviceOrientation;
    int64_t profileOverride;
    bool waitForCompletion;
    int64_t targetMode;
    double targetHingePosition;
    double reserved;
} VPDisplaySwapSettings;

int vp_display_swap(double position, double durationSeconds, int deviceOrientation, int profileOverride,
                    double timeoutSeconds) {
    static Class service;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
        service = NSClassFromString(@"SBSDisplayToolService");
    });
    SEL selector = NSSelectorFromString(@"swapDisplayWithSettings:completion:");
    Method method = class_getInstanceMethod(service, selector);
    if (!method || strcmp(method_getTypeEncoding(method), "v88@0:8{?=qdqqBqdd}16@?80") != 0) return -1;
    // SpringBoard sweeps its own hinge pose to the position, with the display
    // swap, transition style and lock screen handling of a real fold, and
    // ignores the hinge for 10 s so the sweep is not undone. The reply comes
    // on a BoardServices queue; its block arguments are not objects (reading
    // them as an NSError faults), so the block takes none.
    VPDisplaySwapSettings settings = {
        .duration = durationSeconds,
        .deviceOrientation = deviceOrientation,
        .profileOverride = profileOverride,
        .waitForCompletion = true,
        .targetMode = 1,
        .targetHingePosition = position,
    };
    dispatch_semaphore_t replied = dispatch_semaphore_create(0);
    id client = [service new];
    ((void (*)(id, SEL, VPDisplaySwapSettings, void (^)(void)))objc_msgSend)(client, selector, settings, ^{
        dispatch_semaphore_signal(replied);
    });
    long waited = dispatch_semaphore_wait(
        replied, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSeconds * NSEC_PER_SEC))
    );
    ((void (*)(id, SEL))objc_msgSend)(client, NSSelectorFromString(@"invalidate"));
    return waited == 0 ? 1 : 0;
}

NSDictionary<NSString *, id> *vp_device_pose_get(void) {
    dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
    Class service = NSClassFromString(@"SBSTestAutomationService");
    SEL selector = NSSelectorFromString(@"getDevicePose");
    Method method = class_getInstanceMethod(service, selector);
    if (!method || strcmp(method_getTypeEncoding(method), "{?=qiii}16@0:8") != 0)
        return @{@"available": @NO, @"reason": @"device pose readback ABI unavailable"};
    // The client synchronously returns the 24-byte structure reconstructed
    // from SpringBoard's current pose snapshot. The completion selector is
    // on the server protocol, not this client class.
    id client = [service new];
    VPDevicePoseOverride pose = ((VPDevicePoseOverride (*)(id, SEL))objc_msgSend)(client, selector);
    return @{@"available": @YES, @"orientation": @(pose.orientation),
        @"device_orientation": @(pose.deviceOrientation), @"hinge": @(pose.hingeState),
        @"tabletop": @(pose.tabletopPose)};
}

static pthread_mutex_t s_hinge_lock = PTHREAD_MUTEX_INITIALIZER;
static bool s_hinge_token_registered;
static int s_hinge_token = -1;
static int s_hinge_sample_token = -1;
static int s_hinge_ack_token = -1;
static bool s_hinge_dirty = true;
static bool s_hinge_ever_written;
static uint64_t s_hinge_last_sync_ns;
static pid_t s_hinge_pid;
static bool s_hinge_running;
static bool s_hinge_flowing;
static int s_hinge_orientation_cached;
static bool s_hinge_orientation_loaded;
static NSDictionary *s_hinge_cached;
static dispatch_queue_t s_hinge_note_queue;
static dispatch_source_t s_hinge_note_timer;
static bool s_hinge_note_pending;
static double s_hinge_note_angle;
static int s_hinge_note_orientation;

static void vp_hinge_tokens_init_locked(void) {
    if (s_hinge_token_registered)
        return;
    s_hinge_token_registered = true;
    if (notify_register_check(VP_HINGE_NOTIFICATION, &s_hinge_token) != NOTIFY_STATUS_OK)
        s_hinge_token = -1;
    if (notify_register_check(VP_HINGE_SAMPLE_NOTIFICATION, &s_hinge_sample_token) != NOTIFY_STATUS_OK)
        s_hinge_sample_token = -1;
    if (notify_register_check(VP_HINGE_ACK_NOTIFICATION, &s_hinge_ack_token) != NOTIFY_STATUS_OK)
        s_hinge_ack_token = -1;
}

/* The virtual hinge publishes one coherent preference dictionary per update. */
NSDictionary<NSString *, id> *vp_hinge_get(void) {
    pthread_mutex_lock(&s_hinge_lock);
    if (!vp_devicehub_is_foldable() && !s_hinge_ever_written) {
        pthread_mutex_unlock(&s_hinge_lock);
        return @{@"angle": @0.0, @"orientation": @0, @"enabled": @NO, @"provider_running": @NO, @"provider": NSNull.null};
    }
    vp_hinge_tokens_init_locked();
    int changed = 0;
    if (s_hinge_token >= 0) {
        notify_check(s_hinge_token, &changed);
    }
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    bool pid_alive = s_hinge_pid > 1 && (kill(s_hinge_pid, 0) == 0 || errno == EPERM);
    bool need_sync = !s_hinge_cached || s_hinge_dirty || changed != 0 ||
        (s_hinge_running && !pid_alive) ||
        (!s_hinge_running && (now_ns - s_hinge_last_sync_ns >= 5ULL * NSEC_PER_SEC)) ||
        (s_hinge_running && s_hinge_flowing && (now_ns - s_hinge_last_sync_ns >= 5ULL * NSEC_PER_SEC));
    if (!need_sync) {
        NSDictionary *cached = s_hinge_cached;
        pthread_mutex_unlock(&s_hinge_lock);
        return cached;
    }

    CFPreferencesSynchronize(CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    id configuration = CFBridgingRelease(CFPreferencesCopyValue(CFSTR(VP_HINGE_CONFIGURATION),
        CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    VPhoneHingeState state;
    BOOL valid = VPhoneHingeDecode(configuration, &state);
    id status = CFBridgingRelease(CFPreferencesCopyValue(CFSTR(VP_HINGE_STATUS),
        CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    BOOL running = NO;
    BOOL flowing = NO;
    pid_t pid = 0;
    if ([status isKindOfClass:NSDictionary.class] &&
        [status[@"pid"] isKindOfClass:NSNumber.class] &&
        [status[@"updated_at"] isKindOfClass:NSNumber.class] &&
        [status[@"enumerated"] isKindOfClass:NSNumber.class] &&
        [status[@"report_interval_us"] isKindOfClass:NSNumber.class]) {
        pid = [status[@"pid"] intValue];
        BOOL alive = pid > 1 && (kill(pid, 0) == 0 || errno == EPERM);
        double age = NSDate.date.timeIntervalSince1970 - [status[@"updated_at"] doubleValue];
        flowing = [status[@"report_interval_us"] unsignedLongLongValue] > 0;
        BOOL fresh = age >= 0 && age < 10;
        running = [status[@"enumerated"] boolValue] && alive && (fresh || !flowing);
    } else {
        status = NSNull.null;
    }
    NSDictionary *result = @{@"angle": @(valid && state.enabled ? state.angle : 0.0),
             @"orientation": @(valid && state.enabled ? state.orientation : 0),
             @"enabled": @(valid && state.enabled),
             @"provider_running": @(running), @"provider": status};
    s_hinge_cached = result;
    s_hinge_pid = pid;
    s_hinge_running = running;
    s_hinge_flowing = flowing;
    s_hinge_dirty = false;
    s_hinge_last_sync_ns = now_ns;
    pthread_mutex_unlock(&s_hinge_lock);
    return result;
}

static bool vp_hinge_publish(NSDictionary *configuration, double expectedAngle) {
    uint16_t beforeGen = 0;
    bool haveBeforeAck = false;
    pthread_mutex_lock(&s_hinge_lock);
    vp_hinge_tokens_init_locked();
    int ackToken = s_hinge_ack_token;
    pthread_mutex_unlock(&s_hinge_lock);
    if (ackToken >= 0) {
        uint64_t packed = 0;
        if (notify_get_state(ackToken, &packed) == NOTIFY_STATUS_OK)
            haveBeforeAck = VPhoneHingeAckUnpack(packed, NULL, NULL, &beforeGen);
    }

    CFPreferencesSetValue(CFSTR(VP_HINGE_CONFIGURATION), (__bridge CFDictionaryRef)configuration,
                          CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    if (!CFPreferencesSynchronize(CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost))
        return false;
    pthread_mutex_lock(&s_hinge_lock);
    s_hinge_ever_written = true;
    s_hinge_dirty = true;
    pthread_mutex_unlock(&s_hinge_lock);

    dispatch_semaphore_t acked = dispatch_semaphore_create(0);
    int waitToken = -1;
    dispatch_queue_t waitQueue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    bool registeredWait = notify_register_dispatch(VP_HINGE_ACK_NOTIFICATION, &waitToken, waitQueue, ^(int token) {
        uint64_t packed = 0;
        double ackAngle = 0;
        uint16_t ackGen = 0;
        if (notify_get_state(token, &packed) == NOTIFY_STATUS_OK &&
            VPhoneHingeAckUnpack(packed, NULL, &ackAngle, &ackGen) &&
            (!haveBeforeAck || ackGen != beforeGen) &&
            fabs(ackAngle - expectedAngle) < 0.5) {
            dispatch_semaphore_signal(acked);
        }
    }) == NOTIFY_STATUS_OK;

    if (notify_post(VP_HINGE_NOTIFICATION) != NOTIFY_STATUS_OK) {
        if (registeredWait && waitToken >= 0)
            notify_cancel(waitToken);
        return false;
    }

    if (registeredWait) {
        // Re-check once in case the provider already acked before registration.
        uint64_t packed = 0;
        double ackAngle = 0;
        uint16_t ackGen = 0;
        bool matched = ackToken >= 0 && notify_get_state(ackToken, &packed) == NOTIFY_STATUS_OK &&
            VPhoneHingeAckUnpack(packed, NULL, &ackAngle, &ackGen) &&
            (!haveBeforeAck || ackGen != beforeGen) &&
            fabs(ackAngle - expectedAngle) < 0.5;
        if (!matched)
            dispatch_semaphore_wait(acked, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC));
        if (waitToken >= 0)
            notify_cancel(waitToken);
    } else {
        for (int attempt = 0; attempt < 15; attempt++) {
            usleep(20000);
            CFPreferencesSynchronize(CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
            id status = CFBridgingRelease(CFPreferencesCopyValue(CFSTR(VP_HINGE_STATUS),
                CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
            id reported = [status isKindOfClass:NSDictionary.class] ? status[@"configuration"] : nil;
            if ([reported isKindOfClass:NSDictionary.class] &&
                [reported[@"angle"] isKindOfClass:NSNumber.class] &&
                fabs([reported[@"angle"] doubleValue] - expectedAngle) < 0.5)
                break;
        }
    }
    pthread_mutex_lock(&s_hinge_lock);
    s_hinge_dirty = true;
    pthread_mutex_unlock(&s_hinge_lock);
    return true;
}

/// The orientation to store: the requested one, or the stored one for 0, so
/// a later angle-only request does not drop it. Cached in memory to avoid
/// repeated CFPreferencesSynchronize calls on high-rate slider updates.
static int vp_hinge_orientation(int requested) {
    pthread_mutex_lock(&s_hinge_lock);
    if (requested) {
        s_hinge_orientation_cached = requested;
        s_hinge_orientation_loaded = true;
        pthread_mutex_unlock(&s_hinge_lock);
        return requested;
    }
    if (s_hinge_orientation_loaded) {
        int cached = s_hinge_orientation_cached;
        pthread_mutex_unlock(&s_hinge_lock);
        return cached;
    }
    pthread_mutex_unlock(&s_hinge_lock);
    if (vp_devicehub_is_foldable()) {
        CFPreferencesSynchronize(CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    }
    id stored = CFBridgingRelease(CFPreferencesCopyValue(CFSTR(VP_HINGE_CONFIGURATION),
        CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    VPhoneHingeState state;
    int resolved = VPhoneHingeDecode(stored, &state) ? state.orientation : 0;
    pthread_mutex_lock(&s_hinge_lock);
    if (!s_hinge_orientation_loaded) {
        s_hinge_orientation_cached = resolved;
        s_hinge_orientation_loaded = true;
    }
    int result = s_hinge_orientation_cached;
    pthread_mutex_unlock(&s_hinge_lock);
    return result;
}

static void vp_hinge_flush_note_locked(void) {
    if (!s_hinge_note_pending)
        return;
    double angle = s_hinge_note_angle;
    int orientation = s_hinge_note_orientation;
    s_hinge_note_pending = false;
    s_hinge_ever_written = true;
    s_hinge_dirty = true;
    pthread_mutex_unlock(&s_hinge_lock);
    VPhoneHingeState state = {true, false, angle, 0, 0, orientation, true};
    CFPreferencesSetValue(CFSTR(VP_HINGE_CONFIGURATION), (__bridge CFDictionaryRef)VPhoneHingeEncode(state),
                          CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    if (CFPreferencesSynchronize(CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost))
        notify_post(VP_HINGE_NOTIFICATION);
    pthread_mutex_lock(&s_hinge_lock);
}

bool vp_hinge_set(double angleDegrees, int orientation) {
    if (!isfinite(angleDegrees) || angleDegrees < 0 || angleDegrees > 180 || orientation < 0 || orientation > 6)
        return false;
    pthread_mutex_lock(&s_hinge_lock);
    s_hinge_note_pending = false;
    pthread_mutex_unlock(&s_hinge_lock);
    VPhoneHingeState state = {true, false, angleDegrees, 0, 0, vp_hinge_orientation(orientation)};
    return vp_hinge_publish(VPhoneHingeEncode(state), angleDegrees);
}

bool vp_hinge_note(double angleDegrees) {
    if (!isfinite(angleDegrees) || angleDegrees < 0 || angleDegrees > 180)
        return false;
    int orientation = vp_hinge_orientation(0);
    pthread_mutex_lock(&s_hinge_lock);
    vp_hinge_tokens_init_locked();
    if (s_hinge_sample_token >= 0) {
        VPhoneHingeLiveSample live = {
            .enabled = YES,
            .enumerated = s_hinge_running,
            .phase = 2,
            .state = VPhoneHingeStateForAngle(angleDegrees),
            .orientation = orientation,
            .angle = angleDegrees,
            .velocity = 0,
        };
        notify_set_state(s_hinge_sample_token, VPhoneHingeSamplePack(live));
    }
    s_hinge_ever_written = true;
    s_hinge_dirty = true;
    s_hinge_note_angle = angleDegrees;
    s_hinge_note_orientation = orientation;
    s_hinge_note_pending = true;
    if (!s_hinge_note_queue) {
        s_hinge_note_queue = dispatch_queue_create("vphoned.hinge-note-flush", DISPATCH_QUEUE_SERIAL);
        s_hinge_note_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s_hinge_note_queue);
        dispatch_source_set_event_handler(s_hinge_note_timer, ^{
            @autoreleasepool {
                pthread_mutex_lock(&s_hinge_lock);
                vp_hinge_flush_note_locked();
                pthread_mutex_unlock(&s_hinge_lock);
            }
        });
        dispatch_source_set_timer(s_hinge_note_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        dispatch_resume(s_hinge_note_timer);
    }
    // Debounce preference persistence to 120 ms so 60 Hz DeviceHub slider
    // frames do not trigger 240 cfprefsd disk barriers per second.
    dispatch_source_set_timer(s_hinge_note_timer, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC),
                              DISPATCH_TIME_FOREVER, 20 * NSEC_PER_MSEC);
    pthread_mutex_unlock(&s_hinge_lock);
    return true;
}

bool vp_hinge_sweep(double targetDegrees, double durationMs, int profile, int orientation) {
    if (!isfinite(targetDegrees) || targetDegrees < 0 || targetDegrees > 180 ||
        !isfinite(durationMs) || durationMs < -1 || durationMs > 10000 ||
        (profile != VPhoneHingeProfileContinuous && profile != VPhoneHingeProfileFade) ||
        orientation < 0 || orientation > 6)
        return false;
    pthread_mutex_lock(&s_hinge_lock);
    s_hinge_note_pending = false;
    pthread_mutex_unlock(&s_hinge_lock);
    VPhoneHingeState state = {true, true, targetDegrees, durationMs, profile, vp_hinge_orientation(orientation)};
    return vp_hinge_publish(VPhoneHingeEncode(state), targetDegrees);
}

bool vp_core_motion_hinge(void) {
    static bool available;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion", RTLD_NOW);
        SEL selector = sel_registerName("isAvailable");
        Class angle = NSClassFromString(@"CMAngleManager"), deviceState = NSClassFromString(@"CMDeviceStateManager");
        available = angle && deviceState &&
            [angle respondsToSelector:selector] &&
            [deviceState respondsToSelector:selector] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(angle, selector) &&
            ((BOOL (*)(id, SEL))objc_msgSend)(deviceState, selector);
    });
    return available;
}
