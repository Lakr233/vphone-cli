#pragma once
#import <Foundation/Foundation.h>
#include <mach-o/dyld.h>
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
/// arguments are of the types in `shape` ("v@" returns nothing, takes an object;
/// NULL is any). Reads the method list only, so the class is not asked anything.
static Method VPhoneHingeOwnMethod(Class cls, SEL selector, const char *shape) {
    unsigned count = 0;
    Method found = NULL;
    Method *methods = cls ? class_copyMethodList(cls, &count) : NULL;
    for (unsigned index = 0; index < count && !found; index++)
        if (method_getName(methods[index]) == selector)
            found = methods[index];
    free(methods);
    if (!found || !shape)
        return found;
    if (method_getNumberOfArguments(found) != strlen(shape) + 1)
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

/// What a class says it is to the hinge.
typedef NS_ENUM(NSInteger, VPhoneHingeRelayKind) {
    VPhoneHingeRelayNone,
    /// Takes angles and holds none, so it sends every value on, as 27.1's does.
    VPhoneHingeRelaySendsAll,
    /// Takes angles, holds the last one and has an interpolator.
    VPhoneHingeRelaySkipsEqual,
};

static VPhoneHingeRelayKind VPhoneHingeKindOfRelay(Class cls) {
    if (!VPhoneHingeOwnMethod(cls, @selector(_feedAngleUpdate:), "v@"))
        return VPhoneHingeRelayNone;
    if (!VPhoneHingeOwnMethod(cls, @selector(effectiveAngle), NULL))
        return VPhoneHingeRelaySendsAll;
    return VPhoneHingeOwnMethod(cls, @selector(effectiveAngle), "@") &&
            VPhoneHingeOwnMethod(cls, @selector(interpolator), "@")
        ? VPhoneHingeRelaySkipsEqual
        : VPhoneHingeRelayNone;
}

/// The classes among `names` of one kind. Looking at a class realizes it, and
/// locationd has thousands, so only those called a relay are looked at, whatever
/// the rest of the name.
static NSArray<Class> *VPhoneHingeRelays(const char **names, unsigned count, VPhoneHingeRelayKind kind) {
    NSMutableArray<Class> *relays = [NSMutableArray array];
    for (unsigned index = 0; index < count; index++) {
        Class cls = strstr(names[index], "Relay") ? objc_lookUpClass(names[index]) : Nil;
        if (cls && VPhoneHingeKindOfRelay(cls) == kind)
            [relays addObject:cls];
    }
    return relays;
}

/// The class the relay declares its interpolator to be, if it takes an angle and
/// a duration.
static Class VPhoneHingeInterpolatorOfRelay(Class relay) {
    objc_property_t property = class_getProperty(relay, "interpolator");
    char *type = property ? property_copyAttributeValue(property, "T") : NULL;
    NSString *name = type ? @(type) : nil;
    free(type);
    if (![name hasPrefix:@"@\""] || ![name hasSuffix:@"\""] || name.length < 4)
        return Nil;
    Class cls = objc_lookUpClass([name substringWithRange:NSMakeRange(2, name.length - 3)].UTF8String);
    return VPhoneHingeOwnMethod(cls, @selector(interpolateToAngle:duration:), "vfd") ? cls : Nil;
}

/// Makes the only relay among `names` resend an unchanged angle, once. Returns
/// what it did, for the log; the classes stay as they are in every other case.
/// Only a relay that was found and holds no angle needs nothing. One that was
/// not found is a miss.
static NSString *VPhoneHingeInstallRelayResend(const char **names, unsigned count) {
    if (VPhoneHingeRelayFeed)
        return @"already installed";
    NSArray<Class> *relays = VPhoneHingeRelays(names, count, VPhoneHingeRelaySkipsEqual);
    NSArray<Class> *older = VPhoneHingeRelays(names, count, VPhoneHingeRelaySendsAll);
    if (relays.count == 0 && older.count == 1)
        return [NSString stringWithFormat:@"not needed, %s sends every angle", class_getName(older.firstObject)];
    if (relays.count != 1)
        return [NSString stringWithFormat:@"MISSING, %lu classes fit the relay", (unsigned long)relays.count];
    if (!VPhoneHingeInterpolatorOfRelay(relays.firstObject))
        return [NSString stringWithFormat:@"MISSING, the angle interpolator of %s has another interface",
                                          class_getName(relays.firstObject)];
    Method feed = VPhoneHingeOwnMethod(relays.firstObject, @selector(_feedAngleUpdate:), "v@");
    VPhoneHingeRelayFeed = method_getImplementation(feed);
    method_setImplementation(feed, (IMP)VPhoneHingeRelayFeedResending);
    return [NSString stringWithFormat:@"installed in %s", class_getName(relays.firstObject)];
}

/// Looks for the relay in the program itself: it is locationd's own class.
static NSString *VPhoneHingeFindAndInstallRelayResend(void) {
    unsigned count = 0;
    const char *image = _dyld_get_image_name(0);
    const char **names = image ? objc_copyClassNamesForImage(image, &count) : NULL;
    NSString *result = VPhoneHingeInstallRelayResend(names, count);
    free(names);
    return result;
}
