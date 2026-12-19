#pragma once
#import "VPhoneAttitudeState.h"

#define VP_PRESSURE_NOTIFICATION VP_ATTITUDE_NOTIFICATION ".pressure"

typedef struct {
    BOOL enabled;
    double hpa;
} VPhonePressure;

static inline BOOL VPhonePressureValid(double hpa) {
    return hpa >= 300 && hpa <= 1100;
}

static inline VPhonePressure VPhonePressureDecode(id value) {
    VPhonePressure fallback = {NO, 1013.25};
    if (![value isKindOfClass:NSDictionary.class]) return fallback;
    id flag = value[@"enabled"], pressure = value[@"pressure_hpa"];
    if (![flag isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)flag) != CFBooleanGetTypeID() ||
        ![pressure isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)pressure) == CFBooleanGetTypeID() ||
        !VPhonePressureValid([pressure doubleValue])) return fallback;
    return (VPhonePressure){[flag boolValue], [pressure doubleValue]};
}

static inline uint64_t VPhonePressurePack(VPhonePressure state) {
    return ((uint64_t)state.enabled << 63) | (uint64_t)llround(state.hpa * 1e6);
}

static inline VPhonePressure VPhonePressureUnpack(uint64_t bits) {
    double hpa = (bits & INT64_MAX) / 1e6;
    if (!VPhonePressureValid(hpa)) return (VPhonePressure){NO, 1013.25};
    return (VPhonePressure){bits >> 63, hpa};
}

// ISA troposphere, metres above the 1013.25 hPa pressure surface.
static inline double VPhonePressureAltitude(double hpa) {
    return 44330.77 * (1 - pow(hpa / 1013.25, 0.190263));
}

void VPhoneAltimeterInstall(void);
