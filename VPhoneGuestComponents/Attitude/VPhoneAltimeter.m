#import "VPhoneAltimeterState.h"
#import <CoreMotion/CoreMotion.h>
#import <objc/runtime.h>
#include <notify.h>
#include <os/lock.h>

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
static int pressureNotifyToken;
static char sessionKey;
static os_unfair_lock activeManagersLock = OS_UNFAIR_LOCK_INIT;
static NSHashTable *activeManagers;

static void trackActiveManager(id manager, BOOL active) {
    if (!manager) return;
    os_unfair_lock_lock(&activeManagersLock);
    if (!activeManagers) activeManagers = [NSHashTable weakObjectsHashTable];
    if (active) [activeManagers addObject:manager];
    else [activeManagers removeObject:manager];
    os_unfair_lock_unlock(&activeManagersLock);
}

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
@property(nonatomic) BOOL nativeActive;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) BOOL syntheticOnly;
@property(nonatomic) NSNumber *reference;
@end

@implementation VPhoneAltitudeSession
- (void)dealloc {
    if (_timer) dispatch_source_cancel(_timer);
    [_pending cancel];
}
- (void)tick:(id)manager generation:(NSUInteger)generation {
    if (!manager || !currentPressure().enabled) return;
    __weak id weakManager = manager;
    __weak typeof(self) weakSession = self;
    NSBlockOperation *delivery = [NSBlockOperation blockOperationWithBlock:^{
        VPhoneAltitudeSession *session = weakSession;
        id owner = weakManager;
        if (!session || !owner) return;
        CMAuthorizationStatus status = [[owner class] authorizationStatus];
        AltitudeHandler handler;
        VPhoneAltitudeSample *sample;
        @synchronized (session) {
            if (session.generation != generation) return;
            if (status != CMAuthorizationStatusAuthorized &&
                !(session.syntheticOnly && status == CMAuthorizationStatusNotDetermined)) return;
            VPhonePressure pressure = currentPressure();
            if (!pressure.enabled) return;
            double altitude = VPhonePressureAltitude(pressure.hpa);
            if (!session.reference) session.reference = @(altitude);
            sample = [VPhoneAltitudeSample new];
            sample.hpa = pressure.hpa;
            sample.metres = altitude - session.reference.doubleValue;
            sample.sampleTime = NSProcessInfo.processInfo.systemUptime;
            handler = session.handler;
        }
        handler(sample, nil);
    }];
    NSOperationQueue *queue;
    @synchronized (self) {
        if (self.generation != generation) return;
        NSOperation *pending = self.pending;
        if (pending && !pending.finished) return;
        self.pending = delivery;
        queue = self.queue;
    }
    [queue addOperation:delivery];
}
@end

static BOOL available(id cls, SEL cmd) {
    return currentPressure().enabled || nativeAvailable(cls, cmd);
}

// Only protect creation here. Never use the Core Motion manager as a monitor.
static VPhoneAltitudeSession *sessionForManager(id manager) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    VPhoneAltitudeSession *session = objc_getAssociatedObject(manager, &sessionKey);
    if (session) return session;
    VPhoneAltitudeSession *created = [VPhoneAltitudeSession new];
    os_unfair_lock_lock(&lock);
    session = objc_getAssociatedObject(manager, &sessionKey);
    if (!session) {
        session = created;
        objc_setAssociatedObject(manager, &sessionKey, session, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    os_unfair_lock_unlock(&lock);
    return session;
}

static void stopLocked(VPhoneAltitudeSession *session, id manager, SEL cmd) {
    trackActiveManager(manager, NO);
    session.generation++;
    if (session.timer) dispatch_source_cancel(session.timer);
    session.timer = nil;
    [session.pending cancel];
    session.pending = nil;
    session.handler = nil;
    session.queue = nil;
    session.reference = nil;
    if (session.nativeActive) {
        session.nativeActive = NO;
        nativeStop(manager, cmd);
    }
}

static void stop(id manager, SEL cmd) {
    VPhoneAltitudeSession *session = sessionForManager(manager);
    @synchronized (session) {
        stopLocked(session, manager, cmd);
    }
}

static void armSyntheticTimerLocked(VPhoneAltitudeSession *session, id manager) {
    session.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
        dispatch_queue_create("com.vphone.altimeter", DISPATCH_QUEUE_SERIAL));
    __weak VPhoneAltitudeSession *weakSession = session;
    __weak id weakManager = manager;
    NSUInteger generation = session.generation;
    dispatch_source_set_event_handler(session.timer, ^{
        @autoreleasepool { [weakSession tick:weakManager generation:generation]; }
    });
    dispatch_source_set_timer(session.timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_MSEC * 20);
    dispatch_activate(session.timer);
}

static void handlePressureChange(void) {
    os_unfair_lock_lock(&activeManagersLock);
    NSArray *managers = activeManagers.allObjects ?: @[];
    os_unfair_lock_unlock(&activeManagersLock);
    BOOL enabled = currentPressure().enabled;
    for (id manager in managers) {
        VPhoneAltitudeSession *session = objc_getAssociatedObject(manager, &sessionKey);
        if (!session) continue;
        NSUInteger generation = 0;
        BOOL triggerTick = NO;
        @synchronized (session) {
            if (session.timer) {
                if (enabled) {
                    generation = session.generation;
                    triggerTick = YES;
                }
            } else if (enabled && session.nativeActive && session.queue && session.handler) {
                CMAuthorizationStatus status = [[manager class] authorizationStatus];
                BOOL syntheticOnly = status == CMAuthorizationStatusNotDetermined &&
                    !nativeAvailable([manager class], @selector(isRelativeAltitudeAvailable));
#if !TARGET_OS_OSX
                syntheticOnly = syntheticOnly && [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMotionUsageDescription"] != nil;
#endif
                if (status == CMAuthorizationStatusAuthorized || syntheticOnly) {
                    session.nativeActive = NO;
                    nativeStop(manager, @selector(stopRelativeAltitudeUpdates));
                    session.syntheticOnly = syntheticOnly;
                    armSyntheticTimerLocked(session, manager);
                }
            }
        }
        if (triggerTick) {
            [session tick:manager generation:generation];
        }
    }
}

static void start(id manager, SEL cmd, NSOperationQueue *queue, AltitudeHandler handler) {
    VPhoneAltitudeSession *session = sessionForManager(manager);
    @synchronized (session) {
        stopLocked(session, manager, @selector(stopRelativeAltitudeUpdates));
        if (!currentPressure().enabled || !queue || !handler) {
            session.nativeActive = YES;
            if (queue && handler) {
                session.queue = queue;
                session.handler = handler;
                trackActiveManager(manager, YES);
            }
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
            session.nativeActive = YES;
            nativeStart(manager, cmd, queue, handler);
            return;
        }
        session.handler = handler;
        session.queue = queue;
        session.syntheticOnly = syntheticOnly;
        trackActiveManager(manager, YES);
        armSyntheticTimerLocked(session, manager);
    }
}

void VPhoneAltimeterInstall(void) {
    Class cls = objc_getClass(VPAltimeterClass);
    Method query = class_getClassMethod(cls, @selector(isRelativeAltitudeAvailable));
    Method begin = class_getInstanceMethod(cls, @selector(startRelativeAltitudeUpdatesToQueue:withHandler:));
    Method end = class_getInstanceMethod(cls, @selector(stopRelativeAltitudeUpdates));
    if (!query || !begin || !end || !class_getClassMethod(cls, @selector(authorizationStatus)) ||
        notify_register_check(VP_PRESSURE_NOTIFICATION, &pressureToken) != NOTIFY_STATUS_OK) return;
    notify_register_dispatch(VP_PRESSURE_NOTIFICATION, &pressureNotifyToken,
        dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(int token) {
            (void)token;
            @autoreleasepool { handlePressureChange(); }
        });
    nativeAvailable = (void *)method_getImplementation(query);
    nativeStart = (void *)method_getImplementation(begin);
    nativeStop = (void *)method_getImplementation(end);
    method_setImplementation(query, (IMP)available);
    method_setImplementation(end, (IMP)stop);
    method_setImplementation(begin, (IMP)start);
}
