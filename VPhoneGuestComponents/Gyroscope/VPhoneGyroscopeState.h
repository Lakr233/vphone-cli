#pragma once
#import <Foundation/Foundation.h>
#include <math.h>

// One dictionary per update: readers never combine axes from different RPCs.
#define VP_GYRO_DOMAIN "com.apple.backboardd"
#define VP_GYRO_CONFIGURATION "VPhoneGyroscopeConfiguration"
#define VP_GYRO_STATUS "VPhoneGyroscopeStatus"
#ifndef VP_GYRO_NOTIFICATION
#define VP_GYRO_NOTIFICATION "com.vphone.motion.gyroscope.changed"
#endif

typedef struct {
    BOOL enabled;
    double x, y, z; // CoreMotion rotation rate, radians per second.
} VPhoneGyroscopeState;

// Reject malformed persisted state, booleans masquerading as axes, and rates
// outside the HID event's signed 16.16 range. No partial-axis updates.
static inline BOOL VPhoneGyroscopeNumber(id value) {
    return [value isKindOfClass:NSNumber.class] &&
           CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID();
}

static inline BOOL VPhoneMotionVectorDecode(id value, double limit, VPhoneGyroscopeState *state) {
    *state = (VPhoneGyroscopeState){0};
    if (![value isKindOfClass:NSDictionary.class])
        return NO;
    id enabled = value[@"enabled"];
    if (![enabled isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)enabled) != CFBooleanGetTypeID())
        return NO;
    double axes[3];
    NSArray *keys = @[@"x", @"y", @"z"];
    for (NSUInteger index = 0; index < 3; index++) {
        id axis = value[keys[index]];
        if (!VPhoneGyroscopeNumber(axis))
            return NO;
        axes[index] = [axis doubleValue];
        if (!isfinite(axes[index]) || fabs(axes[index]) > limit)
            return NO;
    }
    *state = (VPhoneGyroscopeState){[enabled boolValue], axes[0], axes[1], axes[2]};
    return YES;
}

static inline BOOL VPhoneGyroscopeDecode(id value, VPhoneGyroscopeState *state) {
    return VPhoneMotionVectorDecode(value, 1000, state);
}

static inline NSDictionary *VPhoneGyroscopeEncode(VPhoneGyroscopeState state) {
    return @{@"enabled": @(state.enabled), @"x": @(state.x), @"y": @(state.y), @"z": @(state.z)};
}

// HID report interval, microseconds. Zero means there are no subscribers.
static inline uint64_t VPhoneGyroscopeInterval(id value) {
    if (!VPhoneGyroscopeNumber(value))
        return 0;
    double interval = [value doubleValue];
    if (!isfinite(interval) || interval <= 0)
        return 0;
    return (uint64_t)fmin(1000000, fmax(5000, interval));
}

// One notify state holds the complete rotation rate and enabled flag at 0.002 rad/s
// resolution (20 bits per axis in [-1000, 1000]), avoiding cross-domain prefs reads.
static inline uint64_t VPhoneGyroscopePack(VPhoneGyroscopeState state) {
    uint64_t x = (uint64_t)llround((fmax(-1000, fmin(1000, state.x)) + 1000) * 500);
    uint64_t y = (uint64_t)llround((fmax(-1000, fmin(1000, state.y)) + 1000) * 500);
    uint64_t z = (uint64_t)llround((fmax(-1000, fmin(1000, state.z)) + 1000) * 500);
    return (UINT64_C(1) << 63) | ((uint64_t)state.enabled << 62) | (z << 40) | (y << 20) | x;
}

static inline VPhoneGyroscopeState VPhoneGyroscopeUnpack(uint64_t value) {
    if (!(value & (UINT64_C(1) << 63)))
        return (VPhoneGyroscopeState){0};
    uint64_t x = value & 0xfffff, y = (value >> 20) & 0xfffff, z = (value >> 40) & 0xfffff;
    if (x > 1000000 || y > 1000000 || z > 1000000)
        return (VPhoneGyroscopeState){0};
    return (VPhoneGyroscopeState){(value >> 62) & 1, x / 500.0 - 1000.0,
                                  y / 500.0 - 1000.0, z / 500.0 - 1000.0};
}
