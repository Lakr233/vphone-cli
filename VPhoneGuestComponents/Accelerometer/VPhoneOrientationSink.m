#import "VPhoneOrientationSink.h"
#include <math.h>
#include <objc/message.h>
#include <objc/runtime.h>

@interface VPhoneDeviceOrientationSink : NSObject
@property (nonatomic, weak) id manager;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) dispatch_queue_t statusQueue;
@property (nonatomic, copy) dispatch_block_t statusChanged;
@property (nonatomic) NSInteger orientation;
@property (nonatomic) NSInteger deliveredOrientation;
@property (nonatomic) uint64_t deliveries;
@property (nonatomic, copy) NSString *error;
@property (nonatomic, copy) NSString *postSelector;
@property (nonatomic, copy) NSString *queueIvar;
@end
@implementation VPhoneDeviceOrientationSink
@end

static VPhoneDeviceOrientationSink *vpOrientationSink;
static void (*vpOriginalServicesMatched)(id, SEL, id, id);
static BOOL vpOrientationInstalled;

static NSString *vpIvarContaining(Class cls, NSString *needle) {
    for (Class current = cls; current; current = class_getSuperclass(current)) {
        unsigned count = 0;
        Ivar *ivars = class_copyIvarList(current, &count);
        for (unsigned index = 0; index < count; index++) {
            NSString *name = [NSString stringWithUTF8String:ivar_getName(ivars[index]) ?: ""];
            if ([name containsString:needle]) {
                NSString *found = name;
                free(ivars);
                return found;
            }
        }
        free(ivars);
    }
    return nil;
}

static void vpOrientationDeliver(void) {
    VPhoneDeviceOrientationSink *sink = vpOrientationSink;
    id manager;
    dispatch_queue_t queue;
    @synchronized (sink) { manager = sink.manager; queue = sink.queue; }
    if (!manager || !queue)
        return;
    void (^deliver)(void) = ^{
        NSInteger orientation;
        @synchronized (sink) {
            orientation = sink.orientation;
            if (manager != sink.manager || orientation == sink.deliveredOrientation)
                return;
        }
        NSString *postSelector;
        @synchronized (sink) { postSelector = sink.postSelector; }
        SEL selector = sel_registerName(postSelector.UTF8String);
        if ([postSelector isEqualToString:@"orientationProvider:deviceOrientationMayHaveChanged:changeSource:isDeviceOrientationLocked:"]) {
            Class managerClass = NSClassFromString(@"BKOrientationManager");
            SEL shared = sel_registerName("sharedInstance");
            id provider = [managerClass respondsToSelector:shared]
                ? ((id (*)(id, SEL))objc_msgSend)(managerClass, shared) : nil;
            ((void (*)(id, SEL, id, NSInteger, NSInteger, BOOL))objc_msgSend)(
                manager, selector, provider, orientation, 1, NO);
        } else if ([postSelector isEqualToString:@"updateDeviceOrientation:changeSource:"]) {
            // 24A446's implementation tests bit 0 of changeSource before
            // accepting a raw device orientation. Source 1 is the accelerometer
            // path; source 0 is treated as a non-raw interface update.
            ((void (*)(id, SEL, NSInteger, NSInteger))objc_msgSend)(manager, selector, orientation, 1);
            // The high-level update already recomputes effective orientation.
            // On 24A94425, refreshEffectiveDeviceOrientation instead starts a
            // CMDeviceOrientationManager, performs deviceOrientationBlocking,
            // and posts that hardware sample back. A virtual guest has no
            // physical sample: that poll erased our injected direction with
            // Unknown (0). Do not replace virtual input with a hardware poll.
        } else
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(manager, selector, orientation);
        dispatch_queue_t statusQueue;
        dispatch_block_t changedHandler;
        @synchronized (sink) {
            sink.deliveredOrientation = orientation;
            sink.deliveries++;
            statusQueue = sink.statusQueue;
            changedHandler = sink.statusChanged;
        }
        if (statusQueue && changedHandler)
            dispatch_async(statusQueue, changedHandler);
    };
    // 24A446's updateDeviceOrientation:changeSource: synchronously dispatches
    // onto BKOrientationManager's own queue. Calling it from that queue causes
    // a self-dispatch deadlock and backboardd restart; the older raw-post
    // selector requires the manager queue instead.
    NSString *selector;
    @synchronized (sink) { selector = sink.postSelector; }
    if ([selector isEqualToString:@"updateDeviceOrientation:changeSource:"])
        deliver();
    else
        dispatch_async(queue, deliver);
}

static void vpOrientationServicesMatched(id manager, SEL selector, id matcher, id services) {
    vpOriginalServicesMatched(manager, selector, matcher, services);
    NSString *queueName;
    @synchronized (vpOrientationSink) { queueName = vpOrientationSink.queueIvar; }
    Ivar queueIvar = queueName.length ? class_getInstanceVariable(object_getClass(manager), queueName.UTF8String) : nil;
    dispatch_queue_t queue = queueIvar ? object_getIvar(manager, queueIvar) : dispatch_get_main_queue();
    if (!queue)
        return;
    @synchronized (vpOrientationSink) {
        if (manager != vpOrientationSink.manager)
            vpOrientationSink.deliveredOrientation = 0;
        vpOrientationSink.manager = manager;
        vpOrientationSink.queue = queue;
        vpOrientationSink.error = nil;
    }
    vpOrientationDeliver();
}

// MARK: - After a CoreMotion sample

// BKOrientationManager asks CoreMotion for a sample when it turns its
// orientation events on, which every start of SpringBoard does, and when it
// refreshes the effective orientation. CoreMotion waits a second for a motion
// coprocessor this board does not have and answers Unknown (0), which replaces
// the direction the guest is held in. Both methods queue that work, so a
// delivery made after them comes last.

static void (*vpOriginalSetEventsEnabled)(id, SEL, BOOL);
static void (*vpOriginalRefresh)(id, SEL);

static void vpOrientationDeliverAgain(void) {
    VPhoneDeviceOrientationSink *sink = vpOrientationSink;
    dispatch_queue_t statusQueue;
    @synchronized (sink) { statusQueue = sink.statusQueue; }
    // Never on the caller's thread: the delivery waits for the manager's queue.
    dispatch_async(statusQueue ?: dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @synchronized (sink) { sink.deliveredOrientation = 0; }
        vpOrientationDeliver();
    });
}

static void vpOrientationSetEventsEnabled(id manager, SEL selector, BOOL enabled) {
    vpOriginalSetEventsEnabled(manager, selector, enabled);
    if (enabled)
        vpOrientationDeliverAgain();
}

static void vpOrientationRefresh(id manager, SEL selector) {
    vpOriginalRefresh(manager, selector);
    vpOrientationDeliverAgain();
}

static BOOL vpMethodTakes(Method method, const char *argument) {
    char type[8] = "";
    if (!method || method_getNumberOfArguments(method) != (argument ? 3 : 2))
        return NO;
    method_getReturnType(method, type, sizeof(type));
    if (strcmp(type, "v") != 0)
        return NO;
    if (!argument)
        return YES;
    method_getArgumentType(method, 2, type, sizeof(type));
    return strcmp(type, argument) == 0;
}

static void vpOrientationFollowSamples(Class cls) {
    Method enable = class_getInstanceMethod(cls, sel_registerName("setOrientationEventsEnabled:"));
    Method refresh = class_getInstanceMethod(cls, sel_registerName("refreshEffectiveDeviceOrientation"));
    BOOL enables = vpMethodTakes(enable, @encode(BOOL)), refreshes = vpMethodTakes(refresh, NULL);
    if (enables && !vpOriginalSetEventsEnabled) {
        vpOriginalSetEventsEnabled = (void (*)(id, SEL, BOOL))method_getImplementation(enable);
        method_setImplementation(enable, (IMP)vpOrientationSetEventsEnabled);
    }
    if (refreshes && !vpOriginalRefresh) {
        vpOriginalRefresh = (void (*)(id, SEL))method_getImplementation(refresh);
        method_setImplementation(refresh, (IMP)vpOrientationRefresh);
    }
    NSLog(@"[vphone-accelerometer] orientation kept after CoreMotion samples: events on %s, refresh %s",
          enables ? "yes" : "method absent", refreshes ? "yes" : "method absent");
}

void VPhoneOrientationSinkInstall(dispatch_queue_t statusQueue, dispatch_block_t statusChanged) {
    @synchronized (VPhoneDeviceOrientationSink.class) {
        if (!vpOrientationSink) {
        vpOrientationSink = [VPhoneDeviceOrientationSink new];
        vpOrientationSink.orientation = 1;
        vpOrientationSink.statusQueue = statusQueue;
        vpOrientationSink.statusChanged = statusChanged;
        vpOrientationSink.error = @"Waiting for the built-in accelerometer match";
        }
        if (vpOrientationInstalled)
            return;
        Class cls = NSClassFromString(@"BKOrientationManager");
        SEL sharedSelector = sel_registerName("sharedInstance");
        SEL updateSelector = sel_registerName("updateDeviceOrientation:changeSource:");
        if (cls && [cls respondsToSelector:sharedSelector]) {
            id manager = ((id (*)(id, SEL))objc_msgSend)(cls, sharedSelector);
            if (manager && [manager respondsToSelector:updateSelector]) {
                NSString *queueName = vpIvarContaining(cls, @"queue");
                Ivar queueIvar = queueName.length ? class_getInstanceVariable(object_getClass(manager), queueName.UTF8String) : nil;
                dispatch_queue_t queue = queueIvar ? object_getIvar(manager, queueIvar) : dispatch_get_main_queue();
                @synchronized (vpOrientationSink) {
                    vpOrientationSink.manager = manager;
                    vpOrientationSink.queue = queue;
                    vpOrientationSink.postSelector = NSStringFromSelector(updateSelector);
                    vpOrientationSink.queueIvar = queueName;
                    vpOrientationSink.error = nil;
                }
                vpOrientationFollowSamples(object_getClass(manager));
                vpOrientationInstalled = YES;
                return;
            }
        }
        Class accelerometerClass = NSClassFromString(@"BKAccelerometerInterface");
        SEL accelerometerShared = sel_registerName("sharedInstance");
        SEL providerChanged = sel_registerName("orientationProvider:deviceOrientationMayHaveChanged:changeSource:isDeviceOrientationLocked:");
        if (accelerometerClass && [accelerometerClass respondsToSelector:accelerometerShared]) {
            id interface = ((id (*)(id, SEL))objc_msgSend)(accelerometerClass, accelerometerShared);
            if (interface && [interface respondsToSelector:providerChanged]) {
                @synchronized (vpOrientationSink) {
                    vpOrientationSink.manager = interface;
                    vpOrientationSink.queue = dispatch_get_main_queue();
                    vpOrientationSink.postSelector = NSStringFromSelector(providerChanged);
                    vpOrientationSink.queueIvar = nil;
                    vpOrientationSink.error = nil;
                }
                vpOrientationInstalled = YES;
                return;
            }
        }
        Method match = class_getInstanceMethod(cls, sel_registerName("matcher:servicesDidMatch:"));
        Method post = class_getInstanceMethod(cls, sel_registerName("_queue_postUpdatedRawAccelerometerDeviceOrientation:"));
        NSString *queueName = vpIvarContaining(cls, @"queue");
        if (!match || !post || method_getNumberOfArguments(match) != 4 || method_getNumberOfArguments(post) != 3) {
            vpOrientationSink.error = @"Native backboardd device-orientation sink unavailable";
            return;
        }
        vpOrientationSink.postSelector = @"_queue_postUpdatedRawAccelerometerDeviceOrientation:";
        vpOrientationSink.queueIvar = queueName;
        vpOriginalServicesMatched = (void (*)(id, SEL, id, id))method_setImplementation(
            match, (IMP)vpOrientationServicesMatched);
        vpOrientationInstalled = YES;
    }
}

void VPhoneOrientationSinkRetry(void) {
    if (!vpOrientationInstalled && vpOrientationSink)
        VPhoneOrientationSinkInstall(vpOrientationSink.statusQueue, vpOrientationSink.statusChanged);
}

void VPhoneOrientationSinkPublish(id<VPhoneAccelerometerHIDEvent> event) {
    // A dead band excludes flat/ambiguous samples. This BKS sink uses 4 for
    // the 90-degree interface and 3 for 270, unlike UIDevice's landscape
    // numbering. Confirmed with gravity-only guest readback (without AX).
    double x = event.accelerometerX, y = event.accelerometerY, z = event.accelerometerZ;
    NSInteger orientation = 0;
    if (fabs(z) < 0.5) {
        if (fabs(x) > 0.75 && fabs(y) < 0.5)
            orientation = x < 0 ? 4 : 3;
        else if (fabs(y) > 0.75 && fabs(x) < 0.5)
            orientation = y < 0 ? 1 : 2;
    }
    if (!orientation || !vpOrientationSink)
        return;
    @synchronized (vpOrientationSink) { vpOrientationSink.orientation = orientation; }
    vpOrientationDeliver();
}

NSDictionary *VPhoneOrientationSinkStatus(void) {
    VPhoneDeviceOrientationSink *sink = vpOrientationSink;
    if (!sink)
        return @{@"ready": @NO, @"error": @"Orientation bridge not installed"};
    @synchronized (sink) {
        return @{@"ready": @(sink.manager != nil && sink.queue != nil),
            @"device_orientation": @(sink.deliveredOrientation), @"deliveries": @(sink.deliveries),
            @"error": sink.error ?: @""};
    }
}
