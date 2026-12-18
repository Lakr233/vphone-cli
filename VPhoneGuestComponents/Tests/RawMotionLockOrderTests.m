// Verifies that raw accelerometer and gyroscope Core Motion hooks obey the
// MotionThread lock-order rule: public getters never wait for a lock held
// across a call into native Core Motion methods.
#import "VPhoneRawMotionSample.h"
#import <objc/runtime.h>
#include <assert.h>
#include <notify.h>
#include <stdio.h>
#include <unistd.h>

static dispatch_queue_t motionThread;
static int nativeCalls;
static void (*realAccelInterval)(id, SEL, NSTimeInterval);
static void (*realAccelStart)(id, SEL);
static void (*realAccelStop)(id, SEL);
static void (*realGyroInterval)(id, SEL, NSTimeInterval);
static void (*realGyroStart)(id, SEL);
static void (*realGyroStop)(id, SEL);

static void waitForMotionThread(id<VPhoneRawMotionManager> manager) {
    nativeCalls++;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(motionThread, ^{
        (void)manager.accelerometerActive;
        (void)manager.accelerometerData;
        (void)manager.accelerometerAvailable;
        (void)manager.gyroActive;
        (void)manager.gyroData;
        (void)manager.gyroAvailable;
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
}

static void nativeAccelInterval(id m, SEL s, NSTimeInterval v) { waitForMotionThread(m); realAccelInterval(m, s, v); }
static void nativeAccelStart(id m, SEL s) { waitForMotionThread(m); realAccelStart(m, s); }
static void nativeAccelStop(id m, SEL s) { waitForMotionThread(m); realAccelStop(m, s); }
static void nativeGyroInterval(id m, SEL s, NSTimeInterval v) { waitForMotionThread(m); realGyroInterval(m, s, v); }
static void nativeGyroStart(id m, SEL s) { waitForMotionThread(m); realGyroStart(m, s); }
static void nativeGyroStop(id m, SEL s) { waitForMotionThread(m); realGyroStop(m, s); }

__attribute__((constructor)) static void installRawNativeStandIns(void) {
    motionThread = dispatch_queue_create("test.CoreMotion.RawMotionThread", DISPATCH_QUEUE_SERIAL);
    Class cls = NSClassFromString(@"CMMotionManager");
    assert(cls);
    realAccelInterval = (__typeof__(realAccelInterval))method_setImplementation(
        class_getInstanceMethod(cls, @selector(setAccelerometerUpdateInterval:)), (IMP)nativeAccelInterval);
    realAccelStart = (__typeof__(realAccelStart))method_setImplementation(
        class_getInstanceMethod(cls, @selector(startAccelerometerUpdates)), (IMP)nativeAccelStart);
    realAccelStop = (__typeof__(realAccelStop))method_setImplementation(
        class_getInstanceMethod(cls, @selector(stopAccelerometerUpdates)), (IMP)nativeAccelStop);
    realGyroInterval = (__typeof__(realGyroInterval))method_setImplementation(
        class_getInstanceMethod(cls, @selector(setGyroUpdateInterval:)), (IMP)nativeGyroInterval);
    realGyroStart = (__typeof__(realGyroStart))method_setImplementation(
        class_getInstanceMethod(cls, @selector(startGyroUpdates)), (IMP)nativeGyroStart);
    realGyroStop = (__typeof__(realGyroStop))method_setImplementation(
        class_getInstanceMethod(cls, @selector(stopGyroUpdates)), (IMP)nativeGyroStop);
}

static int accelToken, gyroToken;
static void publishAccel(VPhoneGyroscopeState st) {
    assert(notify_set_state(accelToken, VPhoneGyroscopePack(st)) == NOTIFY_STATUS_OK);
    assert(notify_post(VP_LINEAR_NOTIFICATION) == NOTIFY_STATUS_OK);
}
static void publishGyro(VPhoneGyroscopeState st) {
    assert(notify_set_state(gyroToken, VPhoneGyroscopePack(st)) == NOTIFY_STATUS_OK);
    assert(notify_post(VP_GYRO_NOTIFICATION) == NOTIFY_STATUS_OK);
}

static void finishes(const char *what, void (^body)(void)) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        body();
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0) {
        fprintf(stderr, "deadlock: %s did not return while Core Motion waited for its MotionThread\n", what);
        _exit(1);
    }
}

int main(void) {
    @autoreleasepool {
        assert(notify_register_check(VP_LINEAR_NOTIFICATION, &accelToken) == NOTIFY_STATUS_OK);
        assert(notify_register_check(VP_GYRO_NOTIFICATION, &gyroToken) == NOTIFY_STATUS_OK);
        id<VPhoneRawMotionManager> manager = [NSClassFromString(@"CMMotionManager") new];

        publishAccel((VPhoneGyroscopeState){0});
        publishGyro((VPhoneGyroscopeState){0});
        finishes("setAccelerometerUpdateInterval:", ^{ manager.accelerometerUpdateInterval = 0.02; });
        finishes("setGyroUpdateInterval:", ^{ manager.gyroUpdateInterval = 0.02; });
        finishes("startAccelerometerUpdates", ^{ [manager startAccelerometerUpdates]; });
        finishes("startGyroUpdates", ^{ [manager startGyroUpdates]; });
        finishes("setAccelerometerUpdateInterval: while running", ^{ manager.accelerometerUpdateInterval = 0.05; });
        finishes("setGyroUpdateInterval: while running", ^{ manager.gyroUpdateInterval = 0.05; });

        publishAccel((VPhoneGyroscopeState){YES, 10, 20, 30});
        publishGyro((VPhoneGyroscopeState){YES, 1, -2, 3});
        for (int i = 0; i < 200 && ![manager.accelerometerData isKindOfClass:VPhoneAccelerometerSample.class]; i++) usleep(5000);
        for (int i = 0; i < 200 && ![manager.gyroData isKindOfClass:VPhoneGyroscopeSample.class]; i++) usleep(5000);
        assert([manager.accelerometerData isKindOfClass:VPhoneAccelerometerSample.class]);
        assert([manager.gyroData isKindOfClass:VPhoneGyroscopeSample.class]);

        finishes("setAccelerometerUpdateInterval: while simulating", ^{ manager.accelerometerUpdateInterval = 0.01; });
        finishes("setGyroUpdateInterval: while simulating", ^{ manager.gyroUpdateInterval = 0.01; });

        publishAccel((VPhoneGyroscopeState){0});
        publishGyro((VPhoneGyroscopeState){0});
        for (int i = 0; i < 200 && [manager.accelerometerData isKindOfClass:VPhoneAccelerometerSample.class]; i++) usleep(5000);
        for (int i = 0; i < 200 && [manager.gyroData isKindOfClass:VPhoneGyroscopeSample.class]; i++) usleep(5000);

        finishes("stopAccelerometerUpdates", ^{ [manager stopAccelerometerUpdates]; });
        finishes("stopGyroUpdates", ^{ [manager stopGyroUpdates]; });

        assert(nativeCalls >= 8);
        notify_cancel(accelToken);
        notify_cancel(gyroToken);
        puts("Raw motion Core Motion calls do not deadlock with the MotionThread");
    }
    return 0;
}
