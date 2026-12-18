#import "VPhoneRawMotionSample.h"
#import "VPhoneAttitudeSample.h"
#include "../Shared/AttitudeProcess.h"
#import <objc/runtime.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <notify.h>
#include <os/lock.h>

#ifndef VP_RAW_MOTION_MANAGER_CLASS
#define VP_RAW_MOTION_MANAGER_CLASS "CMMotionManager"
#endif

typedef void (^RawHandler)(id, NSError *);

// Each API has the same subscription contract but independent state per manager.
typedef struct {
    SEL start, callback, stop, interval, setInterval, available, active, data;
    void (*startPolling)(id, SEL);
    void (*startCallback)(id, SEL, NSOperationQueue *, RawHandler);
    void (*stopUpdates)(id, SEL);
    NSTimeInterval (*readInterval)(id, SEL);
} RawSensor;

static RawSensor accelerometer, gyroscope, magnetometer;
static int poseToken, gyroToken, linearToken, fieldToken;
static os_unfair_lock stateLock = OS_UNFAIR_LOCK_INIT;
static NSHashTable *subscriptions;
static VPhoneAttitudeState pose;
static VPhoneGyroscopeState rates, linear, field;

static BOOL enabled(RawSensor *sensor) {
    os_unfair_lock_lock(&stateLock);
    BOOL result = sensor == &gyroscope ? rates.enabled :
        sensor == &accelerometer ? linear.enabled : field.enabled;
    os_unfair_lock_unlock(&stateLock);
    return result;
}

static BOOL deviceMotionEnabledLocked(void) {
    return pose.enabled || rates.enabled || linear.enabled || field.enabled;
}

BOOL VPhoneDeviceMotionEnabled(void) {
    os_unfair_lock_lock(&stateLock);
    BOOL result = deviceMotionEnabledLocked();
    os_unfair_lock_unlock(&stateLock);
    return result;
}

CMDeviceMotion *VPhoneLiveMotion(void) {
    os_unfair_lock_lock(&stateLock);
    VPhoneAttitudeState p = pose.enabled ? pose : (VPhoneAttitudeState){0};
    VPhoneGyroscopeState g = rates.enabled ? rates : (VPhoneGyroscopeState){0};
    VPhoneGyroscopeState a = linear.enabled ? linear : (VPhoneGyroscopeState){0};
    VPhoneGyroscopeState b = field;
    os_unfair_lock_unlock(&stateLock);
    double now = NSProcessInfo.processInfo.systemUptime;
    return [[VPhoneAttitudeSample alloc] initWithPose:p rates:(CMRotationRate){g.x, g.y, g.z}
        acceleration:(CMAcceleration){a.x, a.y, a.z}
        field:b.enabled ? &(CMMagneticField){b.x, b.y, b.z} : NULL timestamp:now];
}

static CMLogItem *sampleFor(RawSensor *sensor) {
    if (sensor == &gyroscope) {
        os_unfair_lock_lock(&stateLock);
        VPhoneGyroscopeState g = rates;
        os_unfair_lock_unlock(&stateLock);
        return [[VPhoneGyroscopeSample alloc] initWithState:g timestamp:NSProcessInfo.processInfo.systemUptime];
    }
    CMDeviceMotion *motion = VPhoneLiveMotion();
    if (sensor == &accelerometer)
        return [[VPhoneAccelerometerSample alloc] initWithMotion:motion];
    return [[VPhoneMagnetometerSample alloc] initWithField:motion.magneticField.field timestamp:motion.timestamp];
}

@interface VPhoneRawSubscription : NSObject
@property (nonatomic, weak) id manager;
@property (nonatomic) RawSensor *sensor;
@property (nonatomic, strong) NSOperationQueue *queue;
@property (nonatomic, copy) RawHandler handler;
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic, weak) NSOperation *pending;
@property (nonatomic, weak) NSOperationQueue *pendingQueue;
@property (nonatomic) NSUInteger generation;
@property (atomic, strong) NSNumber *requestedInterval;
@property (nonatomic) BOOL active;
@property (nonatomic) BOOL nativeActive;
@property (nonatomic) BOOL invokingNative;
// Native Core Motion may wait for a thread that calls the hooked getters.
@property (atomic, strong) CMLogItem *latest;
@end

@implementation VPhoneRawSubscription
- (void)reschedule {
    @synchronized (self) {
        id manager = self.manager;
        if (!self.timer || !manager) return;
        NSNumber *requested = self.requestedInterval;
        double interval = requested ? requested.doubleValue : _sensor->readInterval(manager, _sensor->interval);
        if (!isfinite(interval) || interval <= 0) interval = 1.0 / 60;
        uint64_t period = fmax(0.005, fmin(1.0, interval)) * NSEC_PER_SEC;
        dispatch_source_set_timer(self.timer, dispatch_time(DISPATCH_TIME_NOW, period), period, NSEC_PER_MSEC);
    }
}
- (void)tick:(NSUInteger)generation {
    @synchronized (self) {
        if (generation != self.generation || !self.timer) return;
        self.latest = sampleFor(_sensor);
        if (!self.handler) return;
        // Keep one outstanding delivery even across restarts on a suspended queue.
        NSOperation *pending = self.pending;
        if (pending && !pending.finished && self.pendingQueue == self.queue) return;
        __weak VPhoneRawSubscription *weakSelf = self;
        NSBlockOperation *delivery = [NSBlockOperation blockOperationWithBlock:^{
            VPhoneRawSubscription *session = weakSelf;
            RawHandler handler;
            CMLogItem *sample;
            @synchronized (session) {
                if (!session || session.generation != generation || !session.timer) return;
                handler = session.handler;
                sample = session.latest;
            }
            handler(sample, nil);
        }];
        self.pendingQueue = self.queue;
        self.pending = delivery;
        [self.queue addOperation:delivery];
    }
}
- (void)endStream {
    self.generation++;
    if (self.timer) dispatch_source_cancel(self.timer);
    self.timer = nil;
    self.latest = nil;
    if (self.nativeActive) {
        self.invokingNative = YES;
        _sensor->stopUpdates(self.manager, _sensor->stop);
        self.invokingNative = NO;
        self.nativeActive = NO;
    }
}
- (void)refresh {
    @synchronized (self) {
        id manager = self.manager;
        if (!self.active || !manager) return;
        BOOL simulate = enabled(_sensor);
        if (simulate ? self.timer != nil : self.nativeActive) return;
        [self endStream];
        NSUInteger generation = self.generation;
        __weak VPhoneRawSubscription *weakSelf = self;
        if (simulate) {
            self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
            dispatch_source_set_event_handler(self.timer, ^{ @autoreleasepool { [weakSelf tick:generation]; } });
            [self reschedule];
            dispatch_resume(self.timer);
            [self tick:generation];
            return;
        }
        self.invokingNative = YES;
        self.nativeActive = YES;
        if (self.handler) {
            _sensor->startCallback(manager, _sensor->callback, self.queue, ^(id sample, NSError *error) {
                VPhoneRawSubscription *session = weakSelf;
                RawHandler handler;
                @synchronized (session) {
                    if (!session || generation != session.generation || !session.nativeActive) return;
                    handler = session.handler;
                }
                handler(sample, error);
            });
        } else {
            _sensor->startPolling(manager, _sensor->start);
        }
        self.invokingNative = NO;
    }
}
- (void)start:(NSOperationQueue *)queue handler:(RawHandler)handler {
    @synchronized (self) {
        if (self.invokingNative) {
            if (handler) _sensor->startCallback(self.manager, _sensor->callback, queue, handler);
            else _sensor->startPolling(self.manager, _sensor->start);
            return;
        }
        if (self.active) [self endStream];
        self.queue = queue;
        self.handler = handler;
        self.active = YES;
        [self refresh];
    }
}
- (void)stop {
    @synchronized (self) {
        if (self.invokingNative) { _sensor->stopUpdates(self.manager, _sensor->stop); return; }
        self.active = NO;
        [self endStream];
        self.queue = nil;
        self.handler = nil;
    }
}
- (void)dealloc { if (_timer) dispatch_source_cancel(_timer); }
@end

static VPhoneRawSubscription *subscription(id manager, RawSensor *sensor) {
    VPhoneRawSubscription *session = objc_getAssociatedObject(manager, sensor);
    if (session) return session;
    @synchronized (subscriptions) {
        session = objc_getAssociatedObject(manager, sensor);
        if (!session) {
            session = [VPhoneRawSubscription new];
            session.manager = manager;
            session.sensor = sensor;
            objc_setAssociatedObject(manager, sensor, session, OBJC_ASSOCIATION_RETAIN);
            [subscriptions addObject:session];
        }
    }
    return session;
}

static void readConfiguration(int token) {
    uint64_t state;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return;
    os_unfair_lock_lock(&stateLock);
    BOOL wasEnabled = deviceMotionEnabledLocked();
    if (token == gyroToken) rates = VPhoneGyroscopeUnpack(state);
    else if (token == linearToken) linear = VPhoneGyroscopeUnpack(state);
    else if (token == fieldToken) field = VPhoneGyroscopeUnpack(state);
    else pose = VPhoneAttitudeUnpack(state);
    BOOL availabilityChanged = wasEnabled != deviceMotionEnabledLocked();
    os_unfair_lock_unlock(&stateLock);
    if (token == poseToken || availabilityChanged) VPhoneRefreshAttitude();
    NSArray *live;
    @synchronized (subscriptions) { live = subscriptions.allObjects; }
    // Configuration changes must not generate extra samples between timer ticks.
    for (VPhoneRawSubscription *session in live)
        [session refresh];
}

static void installSensor(Class cls, RawSensor *s) {
    SEL selectors[] = {s->start, s->callback, s->stop, s->interval, s->setInterval, s->available, s->active, s->data};
    for (NSUInteger i = 0; i < sizeof(selectors)/sizeof(*selectors); i++)
        if (!class_getInstanceMethod(cls, selectors[i])) return;

    s->readInterval = (__typeof__(s->readInterval))class_getMethodImplementation(cls, s->interval);
    s->startPolling = (__typeof__(s->startPolling))class_getMethodImplementation(cls, s->start);
    s->startCallback = (__typeof__(s->startCallback))class_getMethodImplementation(cls, s->callback);
    s->stopUpdates = (__typeof__(s->stopUpdates))class_getMethodImplementation(cls, s->stop);
    void (*setInterval)(id, SEL, NSTimeInterval) = (void *)class_getMethodImplementation(cls, s->setInterval);
    BOOL (*available)(id, SEL) = (void *)class_getMethodImplementation(cls, s->available);
    BOOL (*active)(id, SEL) = (void *)class_getMethodImplementation(cls, s->active);
    id (*data)(id, SEL) = (void *)class_getMethodImplementation(cls, s->data);

#define VP_RAW_HOOK(sel, block) method_setImplementation(class_getInstanceMethod(cls, sel), imp_implementationWithBlock(block))
    VP_RAW_HOOK(s->start, ^(id manager) { [subscription(manager, s) start:nil handler:nil]; });
    VP_RAW_HOOK(s->callback, ^(id manager, NSOperationQueue *queue, RawHandler handler) {
        [subscription(manager, s) start:queue handler:handler];
    });
    VP_RAW_HOOK(s->stop, ^(id manager) { [subscription(manager, s) stop]; });
    VP_RAW_HOOK(s->setInterval, ^(id manager, NSTimeInterval value) {
        setInterval(manager, s->setInterval, value);
        // A sensorless runtime may ignore the setter (e.g. a fixed 40 ms magnetometer interval).
        VPhoneRawSubscription *session = subscription(manager, s);
        session.requestedInterval = @(value);
        [session reschedule];
    });
    VP_RAW_HOOK(s->interval, ^NSTimeInterval(id manager) {
        VPhoneRawSubscription *session = objc_getAssociatedObject(manager, s);
        NSNumber *requested = session.requestedInterval;
        return requested && enabled(s) ? requested.doubleValue : s->readInterval(manager, s->interval);
    });
    VP_RAW_HOOK(s->available, ^BOOL(id manager) { return enabled(s) || available(manager, s->available); });
    VP_RAW_HOOK(s->active, ^BOOL(id manager) {
        VPhoneRawSubscription *session = objc_getAssociatedObject(manager, s);
        return session.latest != nil || active(manager, s->active);
    });
    VP_RAW_HOOK(s->data, ^id(id manager) {
        VPhoneRawSubscription *session = objc_getAssociatedObject(manager, s);
        return session.latest ?: data(manager, s->data);
    });
#undef VP_RAW_HOOK
}

__attribute__((constructor)) static void VPhoneRawMotionInstall(void) {
    @autoreleasepool {
        char path[PATH_MAX];
        uint32_t length = sizeof(path);
        if (_NSGetExecutablePath(path, &length) != 0 || !vpAttitudeAllowsProcess(path)) return;
        Class cls = NSClassFromString(@VP_RAW_MOTION_MANAGER_CLASS);
        if (!cls) return;
        subscriptions = [NSHashTable weakObjectsHashTable];
        dispatch_queue_t queue = dispatch_queue_create("com.vphone.motion.raw", DISPATCH_QUEUE_SERIAL);
        if (notify_register_dispatch(VP_LINEAR_NOTIFICATION, &linearToken, queue,
            ^(int token) { readConfiguration(token); }) == NOTIFY_STATUS_OK) readConfiguration(linearToken);
        if (notify_register_dispatch(VP_FIELD_NOTIFICATION, &fieldToken, queue,
            ^(int token) { readConfiguration(token); }) == NOTIFY_STATUS_OK) readConfiguration(fieldToken);
        if (notify_register_dispatch(VP_ATTITUDE_NOTIFICATION, &poseToken, queue,
            ^(int token) { readConfiguration(token); }) == NOTIFY_STATUS_OK) {
            readConfiguration(poseToken);
            accelerometer = (RawSensor){
                .start = @selector(startAccelerometerUpdates), @selector(startAccelerometerUpdatesToQueue:withHandler:),
                @selector(stopAccelerometerUpdates), @selector(accelerometerUpdateInterval), @selector(setAccelerometerUpdateInterval:),
                @selector(isAccelerometerAvailable), @selector(isAccelerometerActive), @selector(accelerometerData)};
            magnetometer = (RawSensor){
                .start = @selector(startMagnetometerUpdates), @selector(startMagnetometerUpdatesToQueue:withHandler:),
                @selector(stopMagnetometerUpdates), @selector(magnetometerUpdateInterval), @selector(setMagnetometerUpdateInterval:),
                @selector(isMagnetometerAvailable), @selector(isMagnetometerActive), @selector(magnetometerData)};
            installSensor(cls, &accelerometer);
            installSensor(cls, &magnetometer);
        }
        if (notify_register_dispatch(VP_GYRO_NOTIFICATION, &gyroToken, queue,
            ^(int token) { readConfiguration(token); }) == NOTIFY_STATUS_OK) {
            readConfiguration(gyroToken);
            gyroscope = (RawSensor){
                .start = @selector(startGyroUpdates), @selector(startGyroUpdatesToQueue:withHandler:),
                @selector(stopGyroUpdates), @selector(gyroUpdateInterval), @selector(setGyroUpdateInterval:),
                @selector(isGyroAvailable), @selector(isGyroActive), @selector(gyroData)};
            installSensor(cls, &gyroscope);
        }
    }
}
