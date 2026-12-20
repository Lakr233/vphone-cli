#import "VPhoneRawMotionSample.h"
#include "../Shared/AttitudeProcess.h"
#include <assert.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <notify.h>
#include <stdatomic.h>
#include <stdio.h>
#include <unistd.h>

static atomic_uint accelStarts, accelStops, gyroStarts, gyroStops;

@interface VPhoneTestRawMotionManager : NSObject <VPhoneRawMotionManager>
@property (nonatomic) NSTimeInterval accelerometerUpdateInterval;
@property (nonatomic) NSTimeInterval gyroUpdateInterval;
@end

@implementation VPhoneTestRawMotionManager
- (BOOL)isAccelerometerAvailable { return NO; }
- (BOOL)isAccelerometerActive { return NO; }
- (CMAccelerometerData *)accelerometerData { return nil; }
- (void)startAccelerometerUpdates { accelStarts++; }
- (void)startAccelerometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMAccelerometerHandler)handler { [self startAccelerometerUpdates]; }
- (void)stopAccelerometerUpdates { accelStops++; }

- (BOOL)isGyroAvailable { return NO; }
- (BOOL)isGyroActive { return NO; }
- (CMGyroData *)gyroData { return nil; }
- (void)startGyroUpdates { gyroStarts++; }
- (void)startGyroUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMGyroHandler)handler { [self startGyroUpdates]; }
- (void)stopGyroUpdates { gyroStops++; }
@end

static void publishAccel(int token, BOOL enabled, VPhoneTestRawMotionManager *manager) {
    assert(notify_set_state(token, VPhoneGyroscopePack((VPhoneGyroscopeState){enabled, 0, 0, 0})) == NOTIFY_STATUS_OK);
    assert(notify_post(VP_LINEAR_NOTIFICATION) == NOTIFY_STATUS_OK);
    for (int i = 0; i < 200; i++) {
        if (manager.accelerometerAvailable == enabled) return;
        usleep(5000);
    }
    assert(!"Timed out waiting for accelerometer configuration");
}

static void publishGyro(int token, BOOL enabled, VPhoneTestRawMotionManager *manager) {
    assert(notify_set_state(token, VPhoneGyroscopePack((VPhoneGyroscopeState){enabled, 0, 0, 0})) == NOTIFY_STATUS_OK);
    assert(notify_post(VP_GYRO_NOTIFICATION) == NOTIFY_STATUS_OK);
    for (int i = 0; i < 200; i++) {
        if (manager.gyroAvailable == enabled) return;
        usleep(5000);
    }
    assert(!"Timed out waiting for gyroscope configuration");
}

int main(void) {
    @autoreleasepool {
        VPhoneTestRawMotionManager *manager = [VPhoneTestRawMotionManager new];
        char path[PATH_MAX];
        uint32_t length = sizeof(path);
        assert(_NSGetExecutablePath(path, &length) == 0);
        if (!vpAttitudeAllowsProcess(path)) {
            [manager stopAccelerometerUpdates];
            [manager stopGyroUpdates];
            assert(accelStops == 1 && gyroStops == 1);
            assert(!manager.accelerometerAvailable && !manager.gyroAvailable);
            puts("System UI process leaves raw motion hooks uninstalled");
            return 0;
        }
        int accelToken, gyroToken;
        assert(notify_register_check(VP_LINEAR_NOTIFICATION, &accelToken) == NOTIFY_STATUS_OK);
        assert(notify_register_check(VP_GYRO_NOTIFICATION, &gyroToken) == NOTIFY_STATUS_OK);

        // Simulated start/restart/stop never calls native stop before native start.
        publishAccel(accelToken, YES, manager);
        publishGyro(gyroToken, YES, manager);
        [manager stopAccelerometerUpdates];
        [manager stopGyroUpdates];
        assert(accelStops == 0 && gyroStops == 0);
        [manager startAccelerometerUpdates];
        [manager startGyroUpdates];
        [manager stopAccelerometerUpdates];
        [manager stopAccelerometerUpdates];
        [manager stopGyroUpdates];
        [manager stopGyroUpdates];
        assert(accelStarts == 0 && accelStops == 0 && gyroStarts == 0 && gyroStops == 0);

        // Native start while disabled -> live enable stops native once -> user stop stays local.
        publishAccel(accelToken, NO, manager);
        publishGyro(gyroToken, NO, manager);
        [manager startAccelerometerUpdates];
        [manager startGyroUpdates];
        assert(accelStarts == 1 && accelStops == 0 && gyroStarts == 1 && gyroStops == 0);

        publishAccel(accelToken, YES, manager);
        publishGyro(gyroToken, YES, manager);
        for (int i = 0; i < 200 && !manager.accelerometerData; i++) usleep(5000);
        for (int i = 0; i < 200 && !manager.gyroData; i++) usleep(5000);
        assert(manager.accelerometerData && accelStops == 1);
        assert(manager.gyroData && gyroStops == 1);
        [manager stopAccelerometerUpdates];
        [manager stopGyroUpdates];
        assert(accelStops == 1 && gyroStops == 1);

        publishAccel(accelToken, NO, manager);
        publishGyro(gyroToken, NO, manager);
        notify_cancel(accelToken);
        notify_cancel(gyroToken);
        puts("Raw motion sensorless native start/stop lifecycle tests passed");
    }
    return 0;
}
