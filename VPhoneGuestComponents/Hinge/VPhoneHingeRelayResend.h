#pragma once
#import <Foundation/Foundation.h>
#include <objc/runtime.h>

// MARK: - The relay's resend, in locationd
//
// Since iOS 27.2 locationd's relay skips a slider value equal to the angle it
// last produced: its `_feedAngleUpdate:` compares it with `effectiveAngle` and
// logs "Already at angle; skipping interpolation". On a VM, CoreMotion's angle
// notifier has no hinge device to copy an angle from (it skips the physical
// one), so a CMAngleManager started while the hinge rests (WebDriverAgent's GET
// /wda/device/hingeAngle starts one per request) waits for an event that never
// comes. 27.1's relay sent every value on, so the hinge's resend reached such a
// client within VP_HINGE_REPUSH_SECONDS. In locationd the hinge restores that:
// a value equal to the relay's angle goes to its interpolator with no duration,
// as the relay's own start snaps to its first angle, which produces one event
// at that angle. Any other value takes the relay's own path.
//
// The relay is found by those methods, not by its name, which Apple changed:
// CMDeviceStateRelayManager in 27.2, CMMagicPoseRelayManager in 27.3.1.

@protocol VPhoneHingeRelay
- (void)_feedAngleUpdate:(NSNumber *)angle;
- (NSNumber *)effectiveAngle;
- (id)interpolator;
@end

@protocol VPhoneHingeInterpolator
- (void)interpolateToAngle:(float)angle duration:(double)duration;
@end

static IMP VPhoneHingeRelayFeed;

static void VPhoneHingeRelayFeedResending(id<VPhoneHingeRelay> relay, SEL selector, NSNumber *angle) {
    if ([angle isKindOfClass:NSNumber.class] && [angle isEqual:relay.effectiveAngle]) {
        [(id<VPhoneHingeInterpolator>)relay.interpolator interpolateToAngle:angle.floatValue duration:0];
        return;
    }
    ((void (*)(id, SEL, NSNumber *))VPhoneHingeRelayFeed)(relay, selector, angle);
}

/// The method `cls` itself implements for `selector`, if its return value and
/// arguments are of the types in `shape` ("v@" returns nothing, takes an object).
/// Reads the method list only, so the class is not initialized.
static Method VPhoneHingeOwnMethod(Class cls, SEL selector, const char *shape) {
    unsigned count = 0;
    Method found = NULL;
    Method *methods = cls ? class_copyMethodList(cls, &count) : NULL;
    for (unsigned index = 0; index < count && !found; index++)
        if (method_getName(methods[index]) == selector)
            found = methods[index];
    free(methods);
    if (!found || method_getNumberOfArguments(found) != strlen(shape) + 1)
        return NULL;
    char type[64];
    method_getReturnType(found, type, sizeof(type));
    BOOL fits = type[0] == shape[0];
    for (unsigned index = 1; fits && shape[index]; index++) {
        method_getArgumentType(found, index + 1, type, sizeof(type));
        fits = type[0] == shape[index];
    }
    return fits ? found : NULL;
}

/// The classes among `names` that take angles and hold the last one and an
/// interpolator. A release has one, or none before 27.2. Looking at a class
/// realizes it, and locationd has thousands, so only those called a relay are
/// looked at, whatever the rest of the name.
static NSArray<Class> *VPhoneHingeRelays(const char **names, unsigned count) {
    NSMutableArray<Class> *relays = [NSMutableArray array];
    for (unsigned index = 0; index < count; index++) {
        if (!strstr(names[index], "Relay"))
            continue;
        Class cls = objc_lookUpClass(names[index]);
        if (VPhoneHingeOwnMethod(cls, @selector(_feedAngleUpdate:), "v@") &&
            VPhoneHingeOwnMethod(cls, @selector(effectiveAngle), "@") &&
            VPhoneHingeOwnMethod(cls, @selector(interpolator), "@"))
            [relays addObject:cls];
    }
    return relays;
}

/// Makes the only one of `relays` resend an unchanged angle, once. Returns what
/// it did, for the log; the classes stay as they are in every other case.
static NSString *VPhoneHingeInstallRelayResend(NSArray<Class> *relays, Class interpolator) {
    if (VPhoneHingeRelayFeed)
        return @"already installed";
    if (!interpolator)
        return @"not needed, the relay of this release sends every angle";
    if (!VPhoneHingeOwnMethod(interpolator, @selector(interpolateToAngle:duration:), "vfd"))
        return @"MISSING, the angle interpolator has another interface";
    if (relays.count != 1)
        return [NSString stringWithFormat:@"MISSING, %lu classes fit the relay", (unsigned long)relays.count];
    Method feed = VPhoneHingeOwnMethod(relays.firstObject, @selector(_feedAngleUpdate:), "v@");
    VPhoneHingeRelayFeed = method_getImplementation(feed);
    method_setImplementation(feed, (IMP)VPhoneHingeRelayFeedResending);
    return [NSString stringWithFormat:@"installed in %s", class_getName(relays.firstObject)];
}

/// Looks for the relay in the image that has the interpolator.
static NSString *VPhoneHingeFindAndInstallRelayResend(void) {
    Class interpolator = objc_lookUpClass("CMAngleInterpolator");
    const char *image = interpolator ? class_getImageName(interpolator) : NULL;
    unsigned count = 0;
    const char **names = image ? objc_copyClassNamesForImage(image, &count) : NULL;
    NSString *result = VPhoneHingeInstallRelayResend(VPhoneHingeRelays(names, count), interpolator);
    free(names);
    return result;
}
