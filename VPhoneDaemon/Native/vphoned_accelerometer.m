#import "Include/VphonedNative.h"
#import "../../VPhoneGuestComponents/Accelerometer/VPhoneAccelerometerState.h"
#include <errno.h>
#include <notify.h>
#include <pthread.h>
#include <signal.h>
#include <time.h>

static pthread_mutex_t s_accel_lock = PTHREAD_MUTEX_INITIALIZER;
static bool s_accel_token_registered;
static int s_accel_token = -1;
static bool s_accel_dirty = true;
static uint64_t s_accel_last_sync_ns;
static pid_t s_accel_pid;
static bool s_accel_running;
static bool s_accel_flowing;
static NSDictionary *s_accel_cached;

NSDictionary *vp_accelerometer_get(void) {
    pthread_mutex_lock(&s_accel_lock);
    if (!s_accel_token_registered) {
        s_accel_token_registered = true;
        if (notify_register_check(VP_ACCEL_NOTIFICATION, &s_accel_token) != NOTIFY_STATUS_OK) {
            s_accel_token = -1;
        }
    }
    int changed = 0;
    if (s_accel_token >= 0) {
        notify_check(s_accel_token, &changed);
    }
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    bool pid_alive = s_accel_pid > 1 && (kill(s_accel_pid, 0) == 0 || errno == EPERM);
    bool need_sync = !s_accel_cached || s_accel_dirty || changed != 0 ||
        (s_accel_running && !pid_alive) ||
        (!s_accel_running && (now_ns - s_accel_last_sync_ns >= 5ULL * NSEC_PER_SEC)) ||
        (s_accel_running && s_accel_flowing && (now_ns - s_accel_last_sync_ns >= 5ULL * NSEC_PER_SEC));
    if (!need_sync) {
        NSDictionary *cached = s_accel_cached;
        pthread_mutex_unlock(&s_accel_lock);
        return cached;
    }

    CFPreferencesSynchronize(CFSTR(VP_ACCEL_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    id value = CFBridgingRelease(CFPreferencesCopyValue(CFSTR(VP_ACCEL_CONFIGURATION),
        CFSTR(VP_ACCEL_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    int degrees;
    VPhoneAccelerometerDecode(value, &degrees);
    id status = CFBridgingRelease(CFPreferencesCopyValue(CFSTR(VP_ACCEL_STATUS),
        CFSTR(VP_ACCEL_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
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
        running = [status[@"enumerated"] boolValue] && alive && age >= 0 && (age < 10 || !flowing);
    } else {
        status = NSNull.null;
    }
    NSDictionary *result = @{@"degrees": @(degrees), @"provider_running": @(running), @"provider": status};
    s_accel_cached = result;
    s_accel_pid = pid;
    s_accel_running = running;
    s_accel_flowing = flowing;
    s_accel_dirty = false;
    s_accel_last_sync_ns = now_ns;
    pthread_mutex_unlock(&s_accel_lock);
    return result;
}

BOOL vp_accelerometer_set_orientation(NSString *spec) {
    int degrees = VPhoneAccelerometerDegrees(spec);
    if (degrees < 0)
        return NO;
    CFPreferencesSetValue(CFSTR(VP_ACCEL_CONFIGURATION), (__bridge CFNumberRef)@(degrees),
                          CFSTR(VP_ACCEL_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    if (!CFPreferencesSynchronize(CFSTR(VP_ACCEL_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost))
        return NO;
    pthread_mutex_lock(&s_accel_lock);
    s_accel_dirty = true;
    pthread_mutex_unlock(&s_accel_lock);
    return notify_post(VP_ACCEL_NOTIFICATION) == NOTIFY_STATUS_OK;
}
