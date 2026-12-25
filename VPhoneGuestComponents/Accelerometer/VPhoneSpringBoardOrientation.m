#import "VPhoneOrientationSink.h"
#include <objc/message.h>
#include <objc/runtime.h>

// SpringBoard asks for the device orientation in one of two ways, by release.
//
// Backlight gate: SBTraitsEmbeddedDisplayPipelineManager owns the accelerometer
// and listens only while its `_backlightIsOn` says so. It seeds that flag after
// the check that uses it, and does not ask for the orientation when it starts
// to listen again.
//
// Pose provider: the manager reads the pose of its `_devicePoseProvider`, which
// listens from its creation on, whatever the backlight does, and the manager
// reads the pose again when the backlight comes on. Only the pose it starts
// with is unknown, until the device first turns.
//
// On a real device the next gravity sample hides both gaps. A virtual one holds
// still.

static NSString *const vpManagerName = @"SBTraitsEmbeddedDisplayPipelineManager";

static void (*vpOriginalSetupGate)(id, SEL, id);
static void (*vpOriginalSetupPose)(id, SEL, id);
static void (*vpOriginalAccelerometerChanged)(id, SEL, id, NSInteger);
static void (*vpOriginalBacklightWillAnimateFloat)(id, SEL, id, float, NSInteger);
static void (*vpOriginalBacklightWillAnimateDouble)(id, SEL, id, double, NSInteger);

// MARK: - What a class has

// `shape` is the first letter of each type: the result, then every argument
// after the receiver and the selector.
static BOOL vpHasMethod(Class cls, const char *name, const char *shape) {
    Method method = class_getInstanceMethod(cls, sel_registerName(name));
    if (!method || method_getNumberOfArguments(method) != strlen(shape) + 1)
        return NO;
    char type[64] = {0};
    method_getReturnType(method, type, sizeof(type));
    if (type[0] != shape[0])
        return NO;
    for (unsigned index = 1; shape[index]; index++) {
        type[0] = 0;
        method_getArgumentType(method, index + 1, type, sizeof(type));
        if (type[0] != shape[index])
            return NO;
    }
    return YES;
}

static Ivar vpIvar(Class cls, const char *name, char type) {
    Ivar ivar = class_getInstanceVariable(cls, name);
    const char *encoding = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    return encoding && encoding[0] == type ? ivar : NULL;
}

// The class an object ivar is declared with.
static Class vpIvarClass(Ivar ivar) {
    NSString *encoding = ivar ? @(ivar_getTypeEncoding(ivar) ?: "") : @"";
    if (![encoding hasPrefix:@"@\""] || encoding.length < 4)
        return Nil;
    NSString *name = [encoding substringWithRange:NSMakeRange(2, encoding.length - 3)];
    return NSClassFromString([name componentsSeparatedByString:@"<"].firstObject);
}

// Replaces a method of `cls` once. A second call finds `original` set and does
// nothing: storing the replacement as its own original would never return.
static BOOL vpReplace(Class cls, const char *name, IMP replacement, IMP *original) {
    if (*original)
        return YES;
    SEL selector = sel_registerName(name);
    Method method = class_getInstanceMethod(cls, selector);
    IMP current = method ? method_getImplementation(method) : NULL;
    if (!current || current == replacement)
        return NO;
    *original = current;
    // An inherited method is overridden here, not changed for its other heirs.
    if (!class_addMethod(cls, selector, replacement, method_getTypeEncoding(method)))
        method_setImplementation(method, replacement);
    return YES;
}

// MARK: - What the objects answer

// NO as well when nobody can say; `*known` tells.
static BOOL vpScreenIsOn(BOOL *known) {
    *known = NO;
    Class cls = NSClassFromString(@"SBBacklightController");
    for (NSString *name in @[@"sharedInstanceIfExists", @"sharedInstanceForMainDisplayIfExists"]) {
        if (!vpHasMethod(object_getClass(cls), name.UTF8String, "@"))
            continue;
        id controller = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName(name.UTF8String));
        if (!controller || !vpHasMethod(object_getClass(controller), "screenIsOn", "B"))
            continue;
        *known = YES;
        return ((BOOL (*)(id, SEL))objc_msgSend)(controller, sel_registerName("screenIsOn"));
    }
    return NO;
}

// Where backboardd has the device: 1 to 4, or 0. SpringBoard's own
// accelerometer answered 0 after a SpringBoard restart until its first
// delivery. An instance of our own, which never takes delivery, reads the
// current value; SpringBoard's answer stands in only when it cannot.
static NSInteger vpCurrentOrientation(id accelerometer) {
    Class cls = object_getClass(accelerometer);
    if (!vpHasMethod(cls, "currentDeviceOrientation", "q"))
        return 0;
    static id fresh;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fresh = [[cls alloc] init]; });
    SEL current = sel_registerName("currentDeviceOrientation");
    NSInteger orientation = fresh ? ((NSInteger (*)(id, SEL))objc_msgSend)(fresh, current) : 0;
    if (orientation < 1 || orientation > 4)
        orientation = ((NSInteger (*)(id, SEL))objc_msgSend)(accelerometer, current);
    return orientation >= 1 && orientation <= 4 ? orientation : 0;
}

// Tells the accelerometer's delegate the current orientation, as the next
// gravity sample would. An unchanged orientation changes nothing.
static void vpDeliverOrientation(id owner) {
    Ivar ivar = vpIvar(object_getClass(owner), "_accelerometer", '@');
    id accelerometer = ivar ? object_getIvar(owner, ivar) : nil;
    const NSInteger orientation = vpCurrentOrientation(accelerometer);
    if (!orientation || !vpHasMethod(object_getClass(owner), "accelerometer:didChangeDeviceOrientation:", "v@q"))
        return;
    ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(
        owner, sel_registerName("accelerometer:didChangeDeviceOrientation:"), accelerometer, orientation);
}

// MARK: - Backlight gate

static void vpSeedBacklight(id manager, BOOL on) {
    Ivar backlight = vpIvar(object_getClass(manager), "_backlightIsOn", 'B');
    if (backlight)
        *(BOOL *)((uint8_t *)(__bridge void *)manager + ivar_getOffset(backlight)) = on;
}

static void vpUpdateDeferral(id manager) {
    ((void (*)(id, SEL, BOOL))objc_msgSend)(manager, sel_registerName("_updateOrientationInputsDeferralAnimated:"), NO);
}

static void vpSetupGate(id manager, SEL selector, id arbiter) {
    vpOriginalSetupGate(manager, selector, arbiter);
    BOOL known;
    const BOOL on = vpScreenIsOn(&known);
    if (!known)
        return;
    vpSeedBacklight(manager, on);
    ((void (*)(id, SEL))objc_msgSend)(manager, sel_registerName("_updateOrientationEventsEnabledState"));
    vpUpdateDeferral(manager);
    NSLog(@"[vphone-accelerometer] Recomputed orientation gates after backlight seed: %d", on);
}

static void vpRefreshGate(id manager) {
    BOOL known;
    const BOOL on = vpScreenIsOn(&known);
    vpSeedBacklight(manager, on || !known);
    vpUpdateDeferral(manager);
    if (vpHasMethod(object_getClass(manager), "_updateInputs", "v"))
        ((void (*)(id, SEL))objc_msgSend)(manager, sel_registerName("_updateInputs"));
}

static void vpAccelerometerChanged(id manager, SEL selector, id accelerometer, NSInteger orientation) {
    vpRefreshGate(manager);
    vpOriginalAccelerometerChanged(manager, selector, accelerometer, orientation);
    vpRefreshGate(manager);
}

static void vpBacklightAnimated(id manager, double factor) {
    if (factor <= 0)
        return;
    // After the original has turned orientation events back on.
    dispatch_async(dispatch_get_main_queue(), ^{ vpDeliverOrientation(manager); });
}

static void vpBacklightWillAnimateFloat(id manager, SEL selector, id controller, float factor, NSInteger source) {
    vpOriginalBacklightWillAnimateFloat(manager, selector, controller, factor, source);
    vpBacklightAnimated(manager, factor);
}

static void vpBacklightWillAnimateDouble(id manager, SEL selector, id controller, double factor, NSInteger source) {
    vpOriginalBacklightWillAnimateDouble(manager, selector, controller, factor, source);
    vpBacklightAnimated(manager, factor);
}

static BOOL vpInstallGate(Class cls) {
    if (!vpIvar(cls, "_backlightIsOn", 'B') || !vpHasMethod(cls, "_updateOrientationInputsDeferralAnimated:", "vB"))
        return NO;
    if (vpHasMethod(cls, "setupDefaultPipelineForArbiter:", "v@") &&
        vpHasMethod(cls, "_updateOrientationEventsEnabledState", "v"))
        return vpReplace(cls, "setupDefaultPipelineForArbiter:", (IMP)vpSetupGate, (IMP *)&vpOriginalSetupGate);
    return vpHasMethod(cls, "accelerometer:didChangeDeviceOrientation:", "v@q") &&
           vpReplace(cls, "accelerometer:didChangeDeviceOrientation:", (IMP)vpAccelerometerChanged,
                     (IMP *)&vpOriginalAccelerometerChanged);
}

static BOOL vpInstallWake(Class cls) {
    const char *name = "backlightController:willAnimateBacklightToFactor:source:";
    if (!vpIvar(cls, "_accelerometer", '@'))
        return NO;
    if (vpHasMethod(cls, name, "v@fq"))
        return vpReplace(cls, name, (IMP)vpBacklightWillAnimateFloat, (IMP *)&vpOriginalBacklightWillAnimateFloat);
    return vpHasMethod(cls, name, "v@dq") &&
           vpReplace(cls, name, (IMP)vpBacklightWillAnimateDouble, (IMP *)&vpOriginalBacklightWillAnimateDouble);
}

// MARK: - Pose provider

static void vpSetupPose(id manager, SEL selector, id arbiter) {
    vpOriginalSetupPose(manager, selector, arbiter);
    Ivar ivar = vpIvar(object_getClass(manager), "_devicePoseProvider", '@');
    id provider = ivar ? object_getIvar(manager, ivar) : nil;
    if (!provider)
        return;
    // After SpringBoard has finished with the pipeline it is setting up.
    dispatch_async(dispatch_get_main_queue(), ^{
        // A foldable's provider that has the hinge and the pose from CoreMotion
        // leaves the accelerometer's orientation events off: not ours to add.
        Ivar own = vpIvar(object_getClass(provider), "_accelerometer", '@');
        id accelerometer = own ? object_getIvar(provider, own) : nil;
        if (vpHasMethod(object_getClass(accelerometer), "orientationEventsEnabled", "B") &&
            ((BOOL (*)(id, SEL))objc_msgSend)(accelerometer, sel_registerName("orientationEventsEnabled")))
            vpDeliverOrientation(provider);
    });
}

static BOOL vpInstallPose(Class cls) {
    Class provider = vpIvarClass(vpIvar(cls, "_devicePoseProvider", '@'));
    return vpIvar(provider, "_accelerometer", '@') &&
           vpHasMethod(provider, "accelerometer:didChangeDeviceOrientation:", "v@q") &&
           vpHasMethod(cls, "setupDefaultPipelineForArbiter:", "v@") &&
           vpReplace(cls, "setupDefaultPipelineForArbiter:", (IMP)vpSetupPose, (IMP *)&vpOriginalSetupPose);
}

// MARK: - Installation

static BOOL vpHasGate(void) {
    return vpOriginalSetupGate || vpOriginalAccelerometerChanged;
}

static BOOL vpHasWake(void) {
    return vpOriginalBacklightWillAnimateFloat || vpOriginalBacklightWillAnimateDouble;
}

BOOL VPhoneSpringBoardOrientationInstall(void) {
    Class cls = NSClassFromString(vpManagerName);
    if (vpOriginalSetupPose || (!vpHasGate() && !vpHasWake() && !vpIvar(cls, "_backlightIsOn", 'B') && vpInstallPose(cls)))
        return YES;
    const BOOL gate = vpHasGate() || vpInstallGate(cls);
    const BOOL wake = vpHasWake() || vpInstallWake(cls);
    return gate && wake;
}

void VPhoneSpringBoardOrientationReport(void) {
    if (vpOriginalSetupPose || (vpHasGate() && vpHasWake()))
        return;
    Class cls = NSClassFromString(vpManagerName);
    NSString *missing = !cls ? @"the class is missing"
        : vpHasGate() ? @"its backlight callback is not the known one"
        : vpHasWake() ? @"its backlight state is not the known one"
                      : @"it has neither the known backlight state nor a known pose provider";
    NSLog(@"[vphone-accelerometer] SpringBoard orientation hooks incomplete, a turn may not be applied after a "
          @"SpringBoard restart or with the screen off: %@: %@", vpManagerName, missing);
}
