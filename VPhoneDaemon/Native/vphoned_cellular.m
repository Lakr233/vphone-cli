#import "Include/VphonedNative.h"
#import "../../VPhoneGuestComponents/Cellular/VPhoneCellularState.h"
#include <notify.h>
#include <unistd.h>

#define VP_KEY CFSTR("VPhoneCellularServices")

static NSObject *cellularLock;

static NSArray<NSString *> *radios(void) {
    return @[@"off", @"wcdma", @"lte", @"nrnsa", @"nr"];
}

static BOOL publish(VPCellularState state, BOOL post) {
    static int token, status;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ status = notify_register_check(VP_CELLULAR_NOTIFICATION, &token); });
    return status == NOTIFY_STATUS_OK && notify_set_state(token, VPCellularPack(state)) == NOTIFY_STATUS_OK &&
        (!post || notify_post(VP_CELLULAR_NOTIFICATION) == NOTIFY_STATUS_OK);
}

static VPCellularState readState(void) {
    CFPreferencesSynchronize(VP_CELLULAR_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyValue(VP_KEY, VP_CELLULAR_DOMAIN));
    if (![stored isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)stored) == CFBooleanGetTypeID()
        || CFNumberIsFloatType((__bridge CFNumberRef)stored)) return (VPCellularState){0};
    uint64_t bits = [stored unsignedLongLongValue];
    // Older local builds stored just the radios and the data selection.
    if (bits < 512) bits |= (uint64_t)((bits & 14) ? 1 : (bits & 112) ? 2 : 0) << 11;
    return VPCellularUnpack(bits);
}

static BOOL storeState(VPCellularState state) {
    CFPreferencesSetValue(VP_KEY, (__bridge CFNumberRef)@(VPCellularPack(state)), VP_CELLULAR_DOMAIN);
    return CFPreferencesSynchronize(VP_CELLULAR_DOMAIN) && publish(state, YES);
}

__attribute__((constructor)) static void seedCellular(void) {
    @autoreleasepool {
        cellularLock = [NSObject new];
        publish(readState(), YES);
        int token;
        notify_register_dispatch(VP_CELLULAR_REQUEST, &token, dispatch_get_main_queue(), ^(int t) {
            @synchronized (cellularLock) {
                uint64_t request;
                VPCellularState current = readState(), next;
                if (notify_get_state(t, &request) == NOTIFY_STATUS_OK &&
                    VPCellularAcceptEdit(current, request, &next) && storeState(next)) return;
                publish(current, YES);
            }
        });
    }
}

NSDictionary *vp_cellular_get(void) {
    @synchronized (cellularLock) {
        VPCellularState state = readState();
        NSArray *names = radios();
        BOOL ready = publish(state, NO) && access("/usr/lib/libvphonecellular.dylib", R_OK) == 0;
        NSArray *carriers = CFBridgingRelease(CFPreferencesCopyValue(VP_CELLULAR_NAMES, VP_CELLULAR_DOMAIN));
        if (![carriers isKindOfClass:NSArray.class] || carriers.count != 2)
            carriers = @[@"Test Carrier 1", @"Test Carrier 2"];
        return @{@"state": @(VPCellularPack(state)), @"carrier1": carriers[0], @"carrier2": carriers[1], @"voice_line": @(state.voice),
                 @"line1_enabled": @(VPCellularRadio(state, 0) != 0), @"line2_enabled": @(VPCellularRadio(state, 1) != 0),
                 @"enabled": @(state.enabled), @"line1": names[state.radio[0]], @"line2": names[state.radio[1]],
                 @"data_line": @(state.data), @"provider_running": @(ready)};
    }
}

int vp_cellular_set(int expected, bool enabled, NSString *line1, NSString *line2, int dataLine, int voiceLine,
                     bool firstOn, bool secondOn, NSString *carrier1, NSString *carrier2) {
    NSArray *names = radios();
    NSUInteger a = [names indexOfObject:line1], b = [names indexOfObject:line2];
    if (a == NSNotFound || b == NSNotFound || dataLine < 0 || dataLine > 2 || voiceLine < 0 || voiceLine > 2) return NO;
    VPCellularState state = {enabled, {(uint8_t)a, (uint8_t)b}, (uint8_t)dataLine,
                             (a && !firstOn) | ((b && !secondOn) << 1), (uint8_t)voiceLine};
    if (!VPCellularValid(state)) return NO;
    @synchronized (cellularLock) {
        if (expected >= 0 && !VPCellularMerge(readState(), expected, &state)) return -1;
        CFPreferencesSetValue(VP_CELLULAR_NAMES, (__bridge CFArrayRef)@[carrier1, carrier2], VP_CELLULAR_DOMAIN);
        return storeState(state);
    }
}
