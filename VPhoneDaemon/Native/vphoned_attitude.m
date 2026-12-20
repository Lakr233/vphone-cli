#import "Include/VphonedNative.h"
#import "../../VPhoneGuestComponents/Attitude/VPhoneAltimeterState.h"
#import "../../VPhoneGuestComponents/Attitude/VPhoneAttitudeState.h"
#import "../../VPhoneGuestComponents/Gyroscope/VPhoneGyroscopeState.h"
#include <simd/simd.h>
#include <notify.h>
#include <unistd.h>

static BOOL publishPressure(VPhonePressure state, BOOL post) {
    static int token, status;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ status = notify_register_check(VP_PRESSURE_NOTIFICATION, &token); });
    return status == NOTIFY_STATUS_OK &&
        notify_set_state(token, VPhonePressurePack(state)) == NOTIFY_STATUS_OK &&
        (!post || notify_post(VP_PRESSURE_NOTIFICATION) == NOTIFY_STATUS_OK);
}

static VPhonePressure readPressure(void) {
    id stored = CFBridgingRelease(CFPreferencesCopyValue(CFSTR("VPhoneBarometer"),
        CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    return VPhonePressureDecode(stored);
}

NSDictionary *vp_altimeter_get(void) {
    CFPreferencesSynchronize(CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    VPhonePressure state = readPressure();
    BOOL ready = publishPressure(state, NO) && access("/usr/lib/libvphoneattitude.dylib", R_OK) == 0;
    return @{@"enabled": @(state.enabled), @"pressure_hpa": @(state.hpa), @"provider_running": @(ready)};
}

BOOL vp_altimeter_set(double pressure, bool enabled) {
    if (!VPhonePressureValid(pressure)) return NO;
    NSDictionary *value = @{@"enabled": @(enabled), @"pressure_hpa": @(pressure)};
    CFPreferencesSetValue(CFSTR("VPhoneBarometer"), (__bridge CFDictionaryRef)value,
        CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    return CFPreferencesSynchronize(CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost) &&
        publishPressure((VPhonePressure){enabled, pressure}, YES);
}

static CFStringRef vectorKey(bool magnetic) {
    return magnetic ? CFSTR("VPhoneMagneticField") : CFSTR("VPhoneLinearAcceleration");
}

static BOOL publishVector(bool magnetic, VPhoneGyroscopeState value, BOOL post) {
    static int tokens[2], status[2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        status[0] = notify_register_check(VP_LINEAR_NOTIFICATION, &tokens[0]);
        status[1] = notify_register_check(VP_FIELD_NOTIFICATION, &tokens[1]);
    });
    return status[magnetic] == NOTIFY_STATUS_OK &&
        notify_set_state(tokens[magnetic], VPhoneGyroscopePack(value)) == NOTIFY_STATUS_OK &&
        (!post || notify_post(magnetic ? VP_FIELD_NOTIFICATION : VP_LINEAR_NOTIFICATION) == NOTIFY_STATUS_OK);
}

static VPhoneGyroscopeState readVector(bool magnetic) {
    id stored = CFBridgingRelease(CFPreferencesCopyValue(vectorKey(magnetic),
        CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    VPhoneGyroscopeState value;
    if (!VPhoneMotionVectorDecode(stored, magnetic ? 1000 : 16, &value) && magnetic)
        return (VPhoneGyroscopeState){NO, 20, 0, -40};
    return value;
}

NSDictionary *vp_vector_get(bool magnetic) {
    CFPreferencesSynchronize(CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    VPhoneGyroscopeState value = readVector(magnetic);
    NSMutableDictionary *reply = [VPhoneGyroscopeEncode(value) mutableCopy];
    reply[@"units"] = magnetic ? @"µT" : @"g";
    reply[@"provider_running"] = publishVector(magnetic, value, NO) && access("/usr/lib/libvphoneattitude.dylib", R_OK) == 0 ? @YES : @NO;
    return reply;
}

BOOL vp_vector_set(bool magnetic, double x, double y, double z, bool enabled) {
    VPhoneGyroscopeState value = {enabled, x, y, z};
    NSDictionary *encoded = VPhoneGyroscopeEncode(value);
    CFPreferencesSetValue(vectorKey(magnetic), (__bridge CFDictionaryRef)encoded,
        CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    return CFPreferencesSynchronize(CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost) &&
        publishVector(magnetic, value, YES);
}

static VPhoneAttitudeState VPhoneAttitudeRead(void) {
    CFPreferencesSynchronize(CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    id value = CFBridgingRelease(CFPreferencesCopyValue(CFSTR(VP_ATTITUDE_CONFIGURATION),
        CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    VPhoneAttitudeState state;
    VPhoneAttitudeDecode(value, &state);
    return state;
}

static BOOL VPhoneAttitudePublish(VPhoneAttitudeState state) {
    static int token, registration = NOTIFY_STATUS_FAILED;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ registration = notify_register_check(VP_ATTITUDE_NOTIFICATION, &token); });
    return registration == NOTIFY_STATUS_OK &&
           notify_set_state(token, VPhoneAttitudePack(state)) == NOTIFY_STATUS_OK &&
           notify_post(VP_ATTITUDE_NOTIFICATION) == NOTIFY_STATUS_OK;
}

NSDictionary *vp_attitude_get(void) {
    VPhoneAttitudeState state = VPhoneAttitudeRead();
    VPhoneAttitudePublish(state);
    NSMutableDictionary *result = [VPhoneAttitudeEncode(state) mutableCopy];
    result[@"units"] = @"degrees";
    result[@"reference_frame"] = @"xArbitraryZVertical";
    result[@"provider_installed"] = @(access("/usr/lib/libvphoneattitude.dylib", R_OK) == 0);
    return result;
}

BOOL vp_attitude_set(double roll, double pitch, double yaw, bool enabled) {
    VPhoneAttitudeState state = {enabled, roll, pitch, yaw}, checked;
    NSDictionary *value = VPhoneAttitudeEncode(state);
    if (!VPhoneAttitudeDecode(value, &checked)) return NO;
    CFPreferencesSetValue(CFSTR(VP_ATTITUDE_CONFIGURATION), (__bridge CFDictionaryRef)value,
                          CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    return CFPreferencesSynchronize(CFSTR(VP_ATTITUDE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost) &&
           VPhoneAttitudePublish(state);
}

// Re-seed notifyd after boot/daemon restart before any host editor is opened.
__attribute__((constructor)) static void VPhoneAttitudeInitialize(void) {
    @autoreleasepool {
        VPhoneAttitudeState state = VPhoneAttitudeRead();
        VPhoneAttitudePublish(state);
        publishVector(false, readVector(false), NO);
        publishVector(true, readVector(true), NO);
        publishPressure(readPressure(), NO);
    }
}
