#import "VPhoneOrientationSink.h"
#include <math.h>
#include <notify.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/log.h>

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

// MARK: - CoreMotion's answer

// backboardd asks CoreMotion for the direction when it turns its orientation
// events on, which every start of SpringBoard does, and when it refreshes the
// effective orientation. CoreMotion waits a second for a motion coprocessor this
// board does not have and returns nil. backboardd reads that as Unknown (0) and
// loses the direction the guest is held in. The answer is the place to correct
// that: every release asks for it, while the manager's own methods are direct
// calls on iOS 26.

@interface VPhoneHeldOrientation : NSObject
@property (nonatomic) NSInteger orientation;
@property (nonatomic, strong) id answer;
@end
@implementation VPhoneHeldOrientation
// Any other question goes to CoreMotion's answer, or to nil as before.
- (id)forwardingTargetForSelector:(SEL)selector {
    return self.answer;
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    return [super methodSignatureForSelector:selector]
        ?: [NSClassFromString(@"CMDeviceOrientation") instanceMethodSignatureForSelector:selector];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
    invocation.target = nil;
    [invocation invoke];
}
@end

static id (*vpOriginalAnswer)(id, SEL);

// Every orientation fits the low 32 bits of the result.
static int vpOrientationOf(id answer) {
    SEL selector = sel_registerName("orientation");
    return [answer respondsToSelector:selector] ? ((int (*)(id, SEL))objc_msgSend)(answer, selector) : 0;
}

// backboardd announces only a direction that changed. A SpringBoard that starts
// asks for events after an earlier answer has set the held one, so it would never
// hear of it. The manager's queue comes to this after it has taken the answer.
static void vpOrientationAnnounce(dispatch_queue_t queue) {
    dispatch_async(queue ?: dispatch_get_main_queue(), ^{ notify_post("com.apple.backboardd.rawOrientation"); });
}

static id vpOrientationAnswer(id motion, SEL selector) {
    id answer = vpOriginalAnswer(motion, selector);
    if (vpOrientationOf(answer))
        return answer;
    VPhoneHeldOrientation *held = [VPhoneHeldOrientation new];
    held.answer = answer;
    VPhoneDeviceOrientationSink *sink = vpOrientationSink;
    dispatch_queue_t queue;
    @synchronized (sink) {
        held.orientation = sink.orientation;
        queue = sink.queue;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        os_log(OS_LOG_DEFAULT, "[vphone-accelerometer] CoreMotion has no orientation: answered with the held one, %ld",
               (long)held.orientation);
    });
    vpOrientationAnnounce(queue);
    return held;
}

static void vpOrientationAnswerInstall(void) {
    Class cls = NSClassFromString(@"CMDeviceOrientationManager");
    SEL selector = sel_registerName("deviceOrientationBlocking");
    Method method = class_getInstanceMethod(cls, selector);
    if (vpOriginalAnswer || !method || method_getNumberOfArguments(method) != 2)
        return;
    char type[8] = "";
    method_getReturnType(method, type, sizeof(type));
    if (type[0] != '@')
        return;
    vpOriginalAnswer = (id (*)(id, SEL))method_getImplementation(method);
    class_replaceMethod(cls, selector, (IMP)vpOrientationAnswer, method_getTypeEncoding(method));
}

static void vpOrientationInstalledWith(NSString *selector) {
    vpOrientationInstalled = YES;
    os_log(OS_LOG_DEFAULT, "[vphone-accelerometer] orientation delivered with %{public}@", selector);
}

// Says once what a later try still did not find. What it finds after that has a
// line of its own.
static void vpOrientationReportMissing(void) {
    static BOOL reported;
    @synchronized (VPhoneDeviceOrientationSink.class) {
        if (reported || (vpOrientationInstalled && vpOriginalAnswer))
            return;
        reported = YES;
        if (!vpOrientationInstalled)
            os_log(OS_LOG_DEFAULT, "[vphone-accelerometer] no known method takes an orientation in this backboardd: "
                                   "a turn is not delivered");
        if (!vpOriginalAnswer)
            os_log(OS_LOG_DEFAULT, "[vphone-accelerometer] no -[CMDeviceOrientationManager deviceOrientationBlocking] "
                                   "to answer: a restart of SpringBoard loses the direction");
    }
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
        vpOrientationAnswerInstall();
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
                vpOrientationInstalledWith(vpOrientationSink.postSelector);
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
                vpOrientationInstalledWith(vpOrientationSink.postSelector);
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
        vpOrientationInstalledWith(vpOrientationSink.postSelector);
    }
}

void VPhoneOrientationSinkRetry(void) {
    if (!vpOrientationSink)
        return;
    VPhoneOrientationSinkInstall(vpOrientationSink.statusQueue, vpOrientationSink.statusChanged);
    vpOrientationReportMissing();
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
