#import "VPDeviceHubMotionShared.h"
#import "../Hinge/VPhoneHingeState.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <notify.h>

// MARK: - The device state stand-in
//
// DeviceHub (Xcode 27.1's CoreDevicePop plugin) draws a foldable from its
// device pose: which panel is active, the hinge state, the orientation and
// the tabletop pose. Without it the model stays closed on the cover whatever
// the hinge angle says. The pose is CoreDevice's device motion state stream,
// which dtdeviceinfod's DeviceMotionStateManager answers from CoreMotion's
// CMDeviceStateManager (isAvailable, startUpdatesToQueue:withHandler:,
// stopUpdates), reading each CMDeviceStateEvent's propertyA, propertyB and
// propertyC. Those are SpringBoard's magic pose: A the device orientation, B
// the hinge state (1 closed, 2 partially open, 3 open flat, as
// +propertyAForConfigType:… partitions them), C the tabletop pose. A guest's
// CoreMotion reads them from a hardware HID device it skips on a VM, so the
// manager answers unavailable. Here it answers from the provider's newest
// sample instead, like the angle stand-in, with real CMDeviceStateEvents,
// delivered once at start and then on every change.

static IMP vpOriginalStateIsAvailableIMP;

typedef struct {
    long long orientation, hinge, tabletop;
} VPDeviceState;

static VPDeviceState vpDeviceStateFromSample(NSDictionary *latest) {
    long long hinge = [latest[@"state"] longLongValue];
    long long orientation = [latest[@"orientation"] longLongValue];
    if (orientation < 1 || orientation > 6) {
        // vphoned publishes the device orientation beside the sample (portrait
        // until a rotation or DeviceHub's orientation picker sets one).
        id published = CFBridgingRelease(CFPreferencesCopyValue(CFSTR("VPhoneDeviceOrientation"),
            CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
        orientation = [published isKindOfClass:NSNumber.class] ? [published longLongValue] : 1;
    }
    // The provider's state follows SpringBoard's table; open (4) is open
    // flat to CoreMotion, which has no wider state.
    return (VPDeviceState){MIN(MAX(orientation, 1), 6), MIN(MAX(hinge, 0), 3), 0};
}

static id vpDeviceStateEvent(VPDeviceState state) {
    Class event = objc_getClass("CMDeviceStateEvent");
    SEL init = sel_registerName(
        "initWithDeviceStatePropertyAType:deviceStatePropertyBType:deviceStatePropertyCType:timestamp:continuousTimestamp:");
    if (![event instancesRespondToSelector:init])
        return nil;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    return ((id (*)(id, SEL, long long, long long, long long, double, double))objc_msgSend)(
        [event alloc], init, state.orientation, state.hinge, state.tabletop, now, now);
}

@interface VPDeviceStateSession : NSObject
@property (nonatomic, strong) id deliveryQueue;
@property (nonatomic, copy) void (^handler)(id event, NSError *error);
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic) int notifyToken;
@property (nonatomic) VPDeviceState delivered;
@property (nonatomic) BOOL hasDelivered;
@end

@implementation VPDeviceStateSession
- (instancetype)init {
    self = [super init];
    _notifyToken = -1;
    return self;
}
- (void)dealloc {
    if (_notifyToken >= 0)
        notify_cancel(_notifyToken);
    if (_timer)
        dispatch_source_cancel(_timer);
}
@end

static char vpStateSessionKey;

static void vpDeliverDeviceState(VPDeviceStateSession *session) {
    NSDictionary *latest = vpLatestSample();
    if (!session.handler || !latest)
        return;
    VPDeviceState state = vpDeviceStateFromSample(latest);
    VPDeviceState last = session.delivered;
    if (session.hasDelivered && state.orientation == last.orientation && state.hinge == last.hinge &&
        state.tabletop == last.tabletop)
        return;
    id event = vpDeviceStateEvent(state);
    if (!event)
        return;
    session.delivered = state;
    session.hasDelivered = YES;
    vpMotionLog(@"device state: hinge %lld orientation %lld tabletop %lld", state.hinge, state.orientation,
                state.tabletop);
    void (^handler)(id, NSError *) = session.handler;
    id queue = session.deliveryQueue;
    if ([queue isKindOfClass:[NSOperationQueue class]])
        [(NSOperationQueue *)queue addOperationWithBlock:^{ handler(event, nil); }];
    else if (queue)
        dispatch_async((dispatch_queue_t)queue, ^{ handler(event, nil); });
    else
        handler(event, nil);
}

static BOOL vpSwizzledStateIsAvailable(id self, SEL selector) {
    if (vpProviderIsRunning())
        return YES;
    return ((BOOL (*)(id, SEL))vpOriginalStateIsAvailableIMP)(self, selector);
}

static void vpSwizzledStartStateUpdates(id self, SEL selector, id queue, id handler) {
    VPDeviceStateSession *session = objc_getAssociatedObject(self, &vpStateSessionKey);
    if (!session) {
        session = [VPDeviceStateSession new];
        objc_setAssociatedObject(self, &vpStateSessionKey, session, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (session.notifyToken >= 0) {
        notify_cancel(session.notifyToken);
        session.notifyToken = -1;
    }
    if (session.timer) {
        dispatch_source_cancel(session.timer);
        session.timer = nil;
    }
    session.deliveryQueue = queue;
    session.handler = handler;
    session.hasDelivered = NO;
    __weak VPDeviceStateSession *weakSession = session;
    int token = -1;
    if (notify_register_dispatch(VP_HINGE_SAMPLE_NOTIFICATION, &token, vpTimerQueue(), ^(int unused) {
        (void)unused;
        @autoreleasepool {
            VPDeviceStateSession *alive = weakSession;
            if (alive)
                vpDeliverDeviceState(alive);
        }
    }) == NOTIFY_STATUS_OK) {
        session.notifyToken = token;
        dispatch_async(vpTimerQueue(), ^{
            @autoreleasepool {
                VPDeviceStateSession *alive = weakSession;
                if (alive)
                    vpDeliverDeviceState(alive);
            }
        });
    } else {
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, vpTimerQueue());
        dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(timer, ^{
            @autoreleasepool {
                VPDeviceStateSession *alive = weakSession;
                if (alive)
                    vpDeliverDeviceState(alive);
            }
        });
        dispatch_resume(timer);
        session.timer = timer;
    }
}

static void vpSwizzledStopStateUpdates(id self, SEL selector) {
    VPDeviceStateSession *session = objc_getAssociatedObject(self, &vpStateSessionKey);
    session.handler = nil;
    if (session.notifyToken >= 0) {
        notify_cancel(session.notifyToken);
        session.notifyToken = -1;
    }
    if (session.timer) {
        dispatch_source_cancel(session.timer);
        session.timer = nil;
    }
}

void vpInstallDeviceStateManagerStandIn(void) {
    Class manager = objc_getClass("CMDeviceStateManager");
    Method available = class_getClassMethod(manager, sel_registerName("isAvailable"));
    Method start = class_getInstanceMethod(manager, sel_registerName("startUpdatesToQueue:withHandler:"));
    Method stop = class_getInstanceMethod(manager, sel_registerName("stopUpdates"));
    if (!available || !start || !stop || !vpDeviceStateEvent((VPDeviceState){1, 1, 0})) {
        vpMotionLog(@"device state: CMDeviceStateManager surface not found, CoreDevice deviceMotionState stays off");
        return;
    }
    // As for the angle manager: with the foldable's product-id locationd
    // relays the virtual hinge into the real one.
    if (((BOOL (*)(id, SEL))objc_msgSend)(manager, sel_registerName("isAvailable"))) {
        vpMotionLog(@"device state: CoreMotion's own CMDeviceStateManager is available, no stand-in");
        return;
    }
    vpOriginalStateIsAvailableIMP = method_setImplementation(available, (IMP)vpSwizzledStateIsAvailable);
    method_setImplementation(start, (IMP)vpSwizzledStartStateUpdates);
    method_setImplementation(stop, (IMP)vpSwizzledStopStateUpdates);
    vpMotionLog(@"device state: stand-in installed");
}

// MARK: - The inner display, as DeviceHub sees it
//
// DeviceHub draws a Duo's inner panel, and offers its pose controls, only for
// an integrated display in DisplayInfo, which dtdeviceinfod builds from
// CADisplay. The Duo's inner render display (libvphonefolddisplay) is a
// virtual display at point scale 1 to every process but backboardd and
// SpringBoard, where FoldDisplay presents it as the built-in 3x panel it
// stands for; here it is presented the same way. DeviceHub then streams it
// by display ID (libdevicehubfix.c answers that feature).
static IMP vpOriginalDisplayType, vpOriginalPointScale;

static BOOL vpIsInnerDisplay(id display) {
    return [[display valueForKey:@"name"] isEqual:@"VPhone Duo Inner"];
}

static long long vpInnerDisplayType(id self, SEL selector) {
    return vpIsInnerDisplay(self) ? 0 : ((long long (*)(id, SEL))vpOriginalDisplayType)(self, selector);
}

static unsigned long vpInnerPointScale(id self, SEL selector) {
    return vpIsInnerDisplay(self) ? 3 : ((unsigned long (*)(id, SEL))vpOriginalPointScale)(self, selector);
}

void vpInstallInnerDisplayPresentation(void) {
    dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY | RTLD_LOCAL);
    Class display = objc_getClass("CADisplay");
    Method type = class_getInstanceMethod(display, sel_registerName("displayType"));
    Method scale = class_getInstanceMethod(display, sel_registerName("pointScale"));
    if (!type || !scale || strcmp(method_getTypeEncoding(type), "q16@0:8") != 0 ||
        strcmp(method_getTypeEncoding(scale), "Q16@0:8") != 0) {
        vpMotionLog(@"inner display: CADisplay ABI unavailable, DeviceHub sees it as virtual");
        return;
    }
    vpOriginalDisplayType = method_setImplementation(type, (IMP)vpInnerDisplayType);
    vpOriginalPointScale = method_setImplementation(scale, (IMP)vpInnerPointScale);
}

