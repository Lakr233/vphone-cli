#import "VPhoneAltimeterState.h"
#import <CoreMotion/CoreMotion.h>
#import <objc/runtime.h>
#include <notify.h>

// Core Motion marks CMAltitudeData unavailable on macOS. Exercise the same
// subscription code against a stand-in manager in the host tests.
#if TARGET_OS_OSX
#define VPAltitudeBase NSObject
#define VPAltimeterClass "VPhoneTestAltimeter"
#else
#define VPAltitudeBase CMAltitudeData
#define VPAltimeterClass "CMAltimeter"
#endif

@interface VPhoneAltitudeSample : VPAltitudeBase <NSCopying, NSSecureCoding>
@property(nonatomic) double hpa, metres, sampleTime;
@end

@implementation VPhoneAltitudeSample
- (NSNumber *)pressure { return @(self.hpa / 10); } // Core Motion reports kPa.
- (NSNumber *)relativeAltitude { return @(self.metres); }
- (NSTimeInterval)timestamp { return self.sampleTime; }
- (NSString *)description {
    return [NSString stringWithFormat:@"%@ kPa, %@ m @ %f", self.pressure, self.relativeAltitude, self.timestamp];
}
- (id)copyWithZone:(NSZone *)zone {
    VPhoneAltitudeSample *sample = [[VPhoneAltitudeSample allocWithZone:zone] init];
    sample.hpa = self.hpa;
    sample.metres = self.metres;
    sample.sampleTime = self.sampleTime;
    return sample;
}
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:self.hpa forKey:@"hpa"];
    [coder encodeDouble:self.metres forKey:@"metres"];
    [coder encodeDouble:self.sampleTime forKey:@"timestamp"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        _hpa = [coder decodeDoubleForKey:@"hpa"];
        _metres = [coder decodeDoubleForKey:@"metres"];
        _sampleTime = [coder decodeDoubleForKey:@"timestamp"];
        if (!VPhonePressureValid(_hpa) || !isfinite(_metres) || !isfinite(_sampleTime)) return nil;
    }
    return self;
}
@end

typedef void (^AltitudeHandler)(id, NSError *);
static BOOL (*nativeAvailable)(id, SEL);
static void (*nativeStart)(id, SEL, NSOperationQueue *, AltitudeHandler);
static void (*nativeStop)(id, SEL);
static int pressureToken;
static char sessionKey;

static VPhonePressure currentPressure(void) {
    uint64_t bits = 0;
    notify_get_state(pressureToken, &bits);
    return VPhonePressureUnpack(bits);
}

@interface VPhoneAltitudeSession : NSObject
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic, weak) NSOperation *pending;
@property(nonatomic, strong) NSOperationQueue *queue;
@property(nonatomic, copy) AltitudeHandler handler;
@property(nonatomic) BOOL syntheticOnly;
@property(nonatomic) NSNumber *reference;
@end

@implementation VPhoneAltitudeSession
- (void)dealloc {
    dispatch_source_cancel(_timer);
    [_pending cancel];
}
- (void)tick:(id)manager {
    if (!manager || !currentPressure().enabled) return;
    NSOperation *pending = self.pending;
    if (pending && !pending.finished) return;
    __weak id weakManager = manager;
    __weak typeof(self) weakSession = self;
    NSBlockOperation *delivery = [NSBlockOperation blockOperationWithBlock:^{
        VPhoneAltitudeSession *session = weakSession;
        id owner = weakManager;
        if (!session || !owner || objc_getAssociatedObject(owner, &sessionKey) != session) return;
        CMAuthorizationStatus status = [[owner class] authorizationStatus];
        if (status != CMAuthorizationStatusAuthorized &&
            !(session.syntheticOnly && status == CMAuthorizationStatusNotDetermined)) return;
        VPhonePressure pressure = currentPressure();
        if (!pressure.enabled) return;
        double altitude = VPhonePressureAltitude(pressure.hpa);
        if (!session.reference) session.reference = @(altitude);
        VPhoneAltitudeSample *sample = [VPhoneAltitudeSample new];
        sample.hpa = pressure.hpa;
        sample.metres = altitude - session.reference.doubleValue;
        sample.sampleTime = NSProcessInfo.processInfo.systemUptime;
        session.handler(sample, nil);
    }];
    self.pending = delivery;
    [self.queue addOperation:delivery];
}
@end

static BOOL available(id cls, SEL cmd) {
    return currentPressure().enabled || nativeAvailable(cls, cmd);
}

static void stop(id manager, SEL cmd) {
    VPhoneAltitudeSession *session = objc_getAssociatedObject(manager, &sessionKey);
    objc_setAssociatedObject(manager, &sessionKey, nil, OBJC_ASSOCIATION_RETAIN);
    if (!session) nativeStop(manager, cmd);
}

static void start(id manager, SEL cmd, NSOperationQueue *queue, AltitudeHandler handler) {
    if (objc_getAssociatedObject(manager, &sessionKey))
        stop(manager, @selector(stopRelativeAltitudeUpdates));
    if (!currentPressure().enabled || !queue || !handler) {
        nativeStart(manager, cmd, queue, handler);
        return;
    }
    CMAuthorizationStatus status = [[manager class] authorizationStatus];
    // A sensorless VM can stay notDetermined indefinitely. In that case
    // deliver only the panel's synthetic values. Do not query real motion
    // data, change authorization, or override a denial or restriction.
    BOOL syntheticOnly = status == CMAuthorizationStatusNotDetermined &&
        !nativeAvailable([manager class], @selector(isRelativeAltitudeAvailable));
#if !TARGET_OS_OSX
    syntheticOnly = syntheticOnly && [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMotionUsageDescription"] != nil;
#endif
    if (status != CMAuthorizationStatusAuthorized && !syntheticOnly) {
        nativeStart(manager, cmd, queue, handler);
        return;
    }
    VPhoneAltitudeSession *session = [VPhoneAltitudeSession new];
    session.handler = handler;
    session.queue = queue;
    session.syntheticOnly = syntheticOnly;
    session.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        dispatch_queue_create("com.vphone.altimeter", DISPATCH_QUEUE_SERIAL));
    __weak VPhoneAltitudeSession *weakSession = session;
    __weak id weakManager = manager;
    dispatch_source_set_event_handler(session.timer, ^{ [weakSession tick:weakManager]; });
    dispatch_source_set_timer(session.timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_MSEC * 20);
    objc_setAssociatedObject(manager, &sessionKey, session, OBJC_ASSOCIATION_RETAIN);
    dispatch_activate(session.timer);
}

void VPhoneAltimeterInstall(void) {
    Class cls = objc_getClass(VPAltimeterClass);
    Method query = class_getClassMethod(cls, @selector(isRelativeAltitudeAvailable));
    Method begin = class_getInstanceMethod(cls, @selector(startRelativeAltitudeUpdatesToQueue:withHandler:));
    Method end = class_getInstanceMethod(cls, @selector(stopRelativeAltitudeUpdates));
    if (!query || !begin || !end || !class_getClassMethod(cls, @selector(authorizationStatus)) ||
        notify_register_check(VP_PRESSURE_NOTIFICATION, &pressureToken) != NOTIFY_STATUS_OK) return;
    nativeAvailable = (void *)method_getImplementation(query);
    nativeStart = (void *)method_getImplementation(begin);
    nativeStop = (void *)method_getImplementation(end);
    method_setImplementation(query, (IMP)available);
    method_setImplementation(end, (IMP)stop);
    method_setImplementation(begin, (IMP)start);
}
