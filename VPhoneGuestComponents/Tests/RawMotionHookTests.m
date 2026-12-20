#import "VPhoneAttitudeSample.h"
#import "VPhoneAttitudeMotionManager.h"
#import "VPhoneRawMotionSample.h"
#include <assert.h>
#include <math.h>
#include <notify.h>
#include <stdatomic.h>
#include <stdio.h>
#include <unistd.h>

static int attitudeToken;
static int gyroToken, linearToken, fieldToken;

static void publishAttitude(VPhoneAttitudeState state) {
    assert(notify_set_state(attitudeToken, VPhoneAttitudePack(state)) == NOTIFY_STATUS_OK);
    assert(notify_post(VP_ATTITUDE_NOTIFICATION) == NOTIFY_STATUS_OK);
}

static void publishVector(int token, const char *name, VPhoneGyroscopeState state) {
    assert(notify_set_state(token, VPhoneGyroscopePack(state)) == NOTIFY_STATUS_OK);
    assert(notify_post(name) == NOTIFY_STATUS_OK);
}

static void publishGyro(VPhoneGyroscopeState state) {
    publishVector(gyroToken, VP_GYRO_NOTIFICATION, state);
}

static void waitFor(BOOL (^condition)(void)) {
    for (int i = 0; i < 250; i++) {
        if (condition()) return;
        usleep(5000);
    }
    assert(!"Timed out waiting for raw motion hook");
}

static void closeTo(double actual, double expected, double tol) {
    assert(fabs(actual - expected) <= tol);
}

int main(void) {
    @autoreleasepool {
        assert(notify_register_check(VP_ATTITUDE_NOTIFICATION, &attitudeToken) == NOTIFY_STATUS_OK);
        assert(notify_register_check(VP_GYRO_NOTIFICATION, &gyroToken) == NOTIFY_STATUS_OK);

        assert(notify_register_check(VP_LINEAR_NOTIFICATION, &linearToken) == NOTIFY_STATUS_OK);
        assert(notify_register_check(VP_FIELD_NOTIFICATION, &fieldToken) == NOTIFY_STATUS_OK);
        Class cls = NSClassFromString(@"CMMotionManager");
        assert(cls);
        id<VPhoneRawMotionManager, VPhoneAttitudeMotionManager, VPhoneMagnetometerManager> m1 = [cls new];
        id<VPhoneRawMotionManager, VPhoneAttitudeMotionManager> m2 = [cls new];

        BOOL nativeAccelAvail = m1.accelerometerAvailable;
        BOOL nativeGyroAvail = m1.gyroAvailable;
        BOOL nativeFieldAvail = m1.magnetometerAvailable;
        BOOL nativeMotionAvail = m1.deviceMotionAvailable;

        // 1. Accelerometer polling + simultaneous DeviceMotion consistency.
        publishAttitude((VPhoneAttitudeState){YES, 0, 0, 0});
        waitFor(^BOOL { return m1.deviceMotionAvailable; });
        assert(m1.accelerometerAvailable == nativeAccelAvail && m1.magnetometerAvailable == nativeFieldAvail);
        publishVector(linearToken, VP_LINEAR_NOTIFICATION, (VPhoneGyroscopeState){YES, 0, 0, 0});
        waitFor(^BOOL { return m1.accelerometerAvailable; });
        [m1 startAccelerometerUpdates];
        [m1 startDeviceMotionUpdates];
        assert(m1.accelerometerActive && m1.deviceMotionActive);
        waitFor(^BOOL { return m1.accelerometerData != nil && m1.deviceMotion != nil; });

        CMAccelerometerData *flatSample = m1.accelerometerData;
        closeTo(flatSample.acceleration.x, 0, 1e-8);
        closeTo(flatSample.acceleration.y, 0, 1e-8);
        closeTo(flatSample.acceleration.z, -1, 1e-8);
        closeTo(m1.deviceMotion.gravity.z, -1, 1e-8);
        // Raw accelerometer is not confused with userAcceleration (which is 0).
        closeTo(m1.deviceMotion.userAcceleration.x, 0, 1e-12);
        closeTo(m1.deviceMotion.userAcceleration.y, 0, 1e-12);
        closeTo(m1.deviceMotion.userAcceleration.z, 0, 1e-12);

        [m1 startMagnetometerUpdates];
        notify_set_state(linearToken, VPhoneGyroscopePack((VPhoneGyroscopeState){YES, 0.25, 0, 1}));
        notify_set_state(fieldToken, VPhoneGyroscopePack((VPhoneGyroscopeState){YES, -11, 12, 45}));
        notify_post(VP_LINEAR_NOTIFICATION);
        notify_post(VP_FIELD_NOTIFICATION);
        waitFor(^BOOL {
            return fabs(m1.accelerometerData.acceleration.x - 0.25) < 1e-8 &&
                   fabs(m1.deviceMotion.userAcceleration.z - 1) < 1e-8 &&
                   fabs(m1.magnetometerData.magneticField.y - 12) < 1e-8 &&
                   fabs(m1.deviceMotion.magneticField.field.z - 45) < 1e-8;
        });
        closeTo(m1.accelerometerData.acceleration.z, 0, 1e-8);
        publishVector(linearToken, VP_LINEAR_NOTIFICATION, (VPhoneGyroscopeState){YES, 0, 0, 0});
        publishVector(fieldToken, VP_FIELD_NOTIFICATION, (VPhoneGyroscopeState){NO, -11, 12, 45});
        waitFor(^BOOL { return fabs(m1.accelerometerData.acceleration.z + 1) < 1e-8 &&
            m1.deviceMotion.magneticField.accuracy == CMMagneticFieldCalibrationAccuracyUncalibrated; });
        assert(m1.magnetometerAvailable == nativeFieldAvail);
        closeTo(m1.deviceMotion.magneticField.field.z, 0, 1e-8);
        publishVector(fieldToken, VP_FIELD_NOTIFICATION, (VPhoneGyroscopeState){YES, 0, 0, 0});
        waitFor(^BOOL { return m1.deviceMotion.magneticField.accuracy == CMMagneticFieldCalibrationAccuracyHigh; });
        closeTo(m1.deviceMotion.magneticField.field.z, 0, 1e-8);
        publishVector(fieldToken, VP_FIELD_NOTIFICATION, (VPhoneGyroscopeState){0});
        waitFor(^BOOL { return m1.deviceMotion.magneticField.accuracy == CMMagneticFieldCalibrationAccuracyUncalibrated; });
        [m1 stopMagnetometerUpdates];

        // Tilt to upright portrait (pitch=+90 -> gravity (0, -1, 0)) and check snapshot immutability.
        publishAttitude((VPhoneAttitudeState){YES, 0, 90, 0});
        waitFor(^BOOL { return fabs(m1.accelerometerData.acceleration.y + 1.0) < 1e-6 &&
                               fabs(m1.deviceMotion.gravity.y + 1.0) < 1e-6; });
        closeTo(flatSample.acceleration.z, -1, 1e-8);
        closeTo(m1.accelerometerData.acceleration.x, m1.deviceMotion.gravity.x, 1e-8);
        closeTo(m1.accelerometerData.acceleration.y, m1.deviceMotion.gravity.y, 1e-8);
        closeTo(m1.accelerometerData.acceleration.z, m1.deviceMotion.gravity.z, 1e-8);

        // Landscape right edge down (roll=+90 -> (+1, 0, 0)).
        publishAttitude((VPhoneAttitudeState){YES, 90, 0, 0});
        waitFor(^BOOL { return fabs(m1.accelerometerData.acceleration.x - 1.0) < 1e-6; });
        closeTo(m1.accelerometerData.acceleration.y, 0, 1e-6);
        closeTo(m1.accelerometerData.acceleration.z, 0, 1e-6);

        // 2. Simultaneous Gyroscope on same manager + independent second manager.
        publishGyro((VPhoneGyroscopeState){YES, 0, 0, 0});
        waitFor(^BOOL { return m1.gyroAvailable && m2.gyroAvailable; });
        m1.gyroUpdateInterval = 0.02;
        m2.gyroUpdateInterval = 0.02;
        [m1 startGyroUpdates];
        [m2 startGyroUpdates];
        assert(m1.gyroActive && m2.gyroActive);
        waitFor(^BOOL { return m1.gyroData != nil && m2.gyroData != nil; });
        // Rest state -> (0, 0, 0).
        closeTo(m1.gyroData.rotationRate.x, 0, 1e-8);
        closeTo(m1.gyroData.rotationRate.y, 0, 1e-8);
        closeTo(m1.gyroData.rotationRate.z, 0, 1e-8);

        // Raw and fused samples share the configured angular velocity.
        publishGyro((VPhoneGyroscopeState){YES, 1.25, -2.5, 0.5});
        waitFor(^BOOL { return fabs(m1.gyroData.rotationRate.x - 1.25) < 1e-3 &&
                               fabs(m2.gyroData.rotationRate.y + 2.5) < 1e-3; });
        closeTo(m1.gyroData.rotationRate.z, 0.5, 1e-3);
        waitFor(^BOOL { return fabs(m1.deviceMotion.rotationRate.x - 1.25) < 1e-8; });
        closeTo(m1.deviceMotion.rotationRate.y, -2.5, 1e-8);
        closeTo(m1.deviceMotion.rotationRate.z, 0.5, 1e-8);
        NSTimeInterval firstRateTime = m1.deviceMotion.timestamp;
        waitFor(^BOOL { return m1.deviceMotion.timestamp > firstRateTime + 0.05; });
        closeTo(m1.deviceMotion.gravity.x, 1, 1e-8);
        closeTo(m1.accelerometerData.acceleration.x, 1, 1e-8);

        // Stopping gyro on m1 does NOT affect m1 accelerometer/deviceMotion or m2 gyro.
        [m1 stopGyroUpdates];
        assert(!m1.gyroActive && m1.gyroData == nil);
        assert(m1.accelerometerActive && m1.deviceMotionActive && m2.gyroActive);
        assert(m2.gyroData != nil);

        // 3. Callbacks, monotonic timestamps, and update interval adherence.
        NSOperationQueue *queue = [NSOperationQueue new];
        queue.maxConcurrentOperationCount = 1;

        m2.accelerometerUpdateInterval = 0.02;
        __block atomic_int fastAccelCount = 0;
        __block NSTimeInterval lastAccelTs = 0;
        [m2 startAccelerometerUpdatesToQueue:queue withHandler:^(CMAccelerometerData *data, NSError *error) {
            assert(!error && data != nil);
            assert(data.timestamp >= lastAccelTs);
            lastAccelTs = data.timestamp;
            atomic_fetch_add(&fastAccelCount, 1);
        }];
        usleep(120000);
        int fastAccel = atomic_load(&fastAccelCount);
        assert(fastAccel >= 3);
        [m2 stopAccelerometerUpdates];
        [queue waitUntilAllOperationsAreFinished];
        assert(!m2.accelerometerActive && m2.accelerometerData == nil);

        m2.gyroUpdateInterval = 0.02;
        __block atomic_int fastGyroCount = 0;
        __block NSTimeInterval lastGyroTs = 0;
        [m2 startGyroUpdatesToQueue:queue withHandler:^(CMGyroData *data, NSError *error) {
            assert(!error && data != nil);
            assert(data.timestamp >= lastGyroTs);
            lastGyroTs = data.timestamp;
            atomic_fetch_add(&fastGyroCount, 1);
        }];
        usleep(120000);
        int fastGyro = atomic_load(&fastGyroCount);
        assert(fastGyro >= 3);

        // Slow down gyro interval and verify fewer callbacks arrive.
        m2.gyroUpdateInterval = 0.12;
        atomic_store(&fastGyroCount, 0);
        usleep(160000);
        int slowGyro = atomic_load(&fastGyroCount);
        assert(slowGyro >= 1 && slowGyro < fastGyro);
        [m2 stopGyroUpdates];
        [queue waitUntilAllOperationsAreFinished];
        assert(!m2.gyroActive && m2.gyroData == nil);

        // 4. Bounded queue on slow/suspended consumer and zero stale callbacks after stop.
        queue.suspended = YES;
        __block int staleAccelCalls = 0;
        __block int staleGyroCalls = 0;
        m2.accelerometerUpdateInterval = 0.01;
        m2.gyroUpdateInterval = 0.01;
        [m2 startAccelerometerUpdatesToQueue:queue withHandler:^(CMAccelerometerData *data, NSError *error) {
            staleAccelCalls++;
        }];
        [m2 startGyroUpdatesToQueue:queue withHandler:^(CMGyroData *data, NSError *error) {
            staleGyroCalls++;
        }];
        usleep(80000);
        assert(queue.operationCount == 2); // At most 1 queued per sensor.
        [m2 stopAccelerometerUpdates];
        [m2 stopGyroUpdates];
        queue.suspended = NO;
        [queue waitUntilAllOperationsAreFinished];
        assert(staleAccelCalls == 0 && staleGyroCalls == 0);

        // 5. Live disable -> revert to native -> re-enable while subscribed.
        [m1 startGyroUpdates];
        waitFor(^BOOL { return [m1.gyroData isKindOfClass:VPhoneGyroscopeSample.class]; });
        publishAttitude((VPhoneAttitudeState){NO, 90, 0, 0});
        publishVector(linearToken, VP_LINEAR_NOTIFICATION, (VPhoneGyroscopeState){0});
        publishGyro((VPhoneGyroscopeState){NO, 1.25, -2.5, 0.5});
        waitFor(^BOOL {
            return m1.accelerometerAvailable == nativeAccelAvail &&
                   m1.gyroAvailable == nativeGyroAvail &&
                   ![m1.accelerometerData isKindOfClass:VPhoneAccelerometerSample.class] &&
                   ![m1.gyroData isKindOfClass:VPhoneGyroscopeSample.class];
        });
        assert(m1.deviceMotionAvailable == nativeMotionAvail);

        publishVector(linearToken, VP_LINEAR_NOTIFICATION, (VPhoneGyroscopeState){YES, 0.5, -0.25, 0.75});
        waitFor(^BOOL { return [m1.accelerometerData isKindOfClass:VPhoneAccelerometerSample.class]; });
        assert(m1.deviceMotionAvailable && m1.magnetometerAvailable == nativeFieldAvail);
        assert(m1.gyroAvailable == nativeGyroAvail);
        waitFor(^BOOL { return [m1.deviceMotion isKindOfClass:VPhoneAttitudeSample.class]; });
        closeTo(m1.deviceMotion.userAcceleration.x, 0.5, 1e-3);
        closeTo(m1.deviceMotion.userAcceleration.y, -0.25, 1e-3);
        closeTo(m1.deviceMotion.userAcceleration.z, 0.75, 1e-3);
        closeTo(m1.accelerometerData.acceleration.z, -0.25, 1e-3);
        publishVector(linearToken, VP_LINEAR_NOTIFICATION, (VPhoneGyroscopeState){0});
        waitFor(^BOOL { return ![m1.deviceMotion isKindOfClass:VPhoneAttitudeSample.class]; });

        publishVector(fieldToken, VP_FIELD_NOTIFICATION, (VPhoneGyroscopeState){YES, 30, -15, 10});
        waitFor(^BOOL { return m1.magnetometerAvailable && m1.deviceMotionAvailable; });
        assert(m1.accelerometerAvailable == nativeAccelAvail && m1.gyroAvailable == nativeGyroAvail);
        waitFor(^BOOL { return [m1.deviceMotion isKindOfClass:VPhoneAttitudeSample.class]; });
        CMMagneticField field = m1.deviceMotion.magneticField.field;
        closeTo(field.x, 30, 1e-3);
        closeTo(field.y, -15, 1e-3);
        closeTo(field.z, 10, 1e-3);
        publishVector(fieldToken, VP_FIELD_NOTIFICATION, (VPhoneGyroscopeState){0});
        waitFor(^BOOL { return ![m1.deviceMotion isKindOfClass:VPhoneAttitudeSample.class]; });
        assert(m1.deviceMotionAvailable == nativeMotionAvail);

        publishGyro((VPhoneGyroscopeState){YES, -0.5, 0.25, 1.0});
        waitFor(^BOOL { return [m1.gyroData isKindOfClass:VPhoneGyroscopeSample.class]; });
        assert(m1.deviceMotionAvailable);
        waitFor(^BOOL { return [m1.deviceMotion isKindOfClass:VPhoneAttitudeSample.class]; });
        closeTo(m1.deviceMotion.rotationRate.x, -0.5, 1e-3);
        closeTo(m1.deviceMotion.rotationRate.y, 0.25, 1e-3);
        closeTo(m1.deviceMotion.rotationRate.z, 1.0, 1e-3);
        assert(m1.accelerometerAvailable == nativeAccelAvail);
        publishVector(linearToken, VP_LINEAR_NOTIFICATION, (VPhoneGyroscopeState){YES, 0, 0, 0});
        publishAttitude((VPhoneAttitudeState){YES, 0, 0, 0});
        waitFor(^BOOL {
            return [m1.accelerometerData isKindOfClass:VPhoneAccelerometerSample.class] &&
                   [m1.gyroData isKindOfClass:VPhoneGyroscopeSample.class];
        });
        closeTo(m1.accelerometerData.acceleration.z, -1, 1e-8);
        closeTo(m1.gyroData.rotationRate.x, -0.5, 1e-3);
        closeTo(m1.gyroData.rotationRate.y, 0.25, 1e-3);
        closeTo(m1.gyroData.rotationRate.z, 1.0, 1e-3);
        [m1 stopAccelerometerUpdates];
        [m1 stopGyroUpdates];
        [m1 stopDeviceMotionUpdates];

        // A fast producer must not bypass the requested sampling interval.
        publishAttitude((VPhoneAttitudeState){YES, 0, 0, 0});
        publishVector(fieldToken, VP_FIELD_NOTIFICATION, (VPhoneGyroscopeState){YES, 20, 0, -40});
        waitFor(^BOOL { return m1.magnetometerAvailable; });
        m1.accelerometerUpdateInterval = m1.gyroUpdateInterval = m1.magnetometerUpdateInterval = 1;
        closeTo(m1.magnetometerUpdateInterval, 1, 1e-8);
        __block atomic_int deliveries = 0;
        [m1 startDeviceMotionUpdates];
        [m1 startAccelerometerUpdatesToQueue:queue withHandler:^(CMAccelerometerData *data, NSError *error) {
            assert(data && !error);
            deliveries++;
        }];
        [m1 startGyroUpdatesToQueue:queue withHandler:^(CMGyroData *data, NSError *error) {
            assert(data && !error);
            deliveries++;
        }];
        [m1 startMagnetometerUpdatesToQueue:queue withHandler:^(CMMagnetometerData *data, NSError *error) {
            assert(data && !error && NSOperationQueue.currentQueue == queue);
            deliveries++;
        }];
        waitFor(^BOOL { return deliveries >= 3; });
        for (int i = 1; i <= 20; i++) {
            publishAttitude((VPhoneAttitudeState){YES, 0, 0, i});
            publishGyro((VPhoneGyroscopeState){YES, i, 0, 0});
            usleep(5000);
        }
        assert(deliveries == 3);
        [m1 stopAccelerometerUpdates];
        [m1 stopGyroUpdates];
        assert(m1.magnetometerActive && m1.deviceMotionActive);
        CMMagnetometerData *firstField = m1.magnetometerData;
        closeTo(firstField.magneticField.x, 20, 1e-8);
        m1.magnetometerUpdateInterval = 0.02;
        publishAttitude((VPhoneAttitudeState){YES, 0, 0, 90});
        waitFor(^BOOL { return fabs(m1.magnetometerData.magneticField.y + 20) < 1e-8 &&
            fabs(m1.deviceMotion.magneticField.field.y + 20) < 1e-8; });
        assert(m1.magnetometerData.timestamp > firstField.timestamp);
        closeTo(firstField.magneticField.x, 20, 1e-8);
        [m1 stopMagnetometerUpdates];
        [m1 stopDeviceMotionUpdates];
        [queue waitUntilAllOperationsAreFinished];

        queue.suspended = YES;
        for (int i = 0; i < 100; i++) {
            [m1 startMagnetometerUpdatesToQueue:queue withHandler:^(CMMagnetometerData *data, NSError *error) {
                assert(!"stopped subscription delivered a sample");
            }];
            [m1 stopMagnetometerUpdates];
        }
        assert(queue.operationCount <= 1);
        queue.suspended = NO;
        [queue waitUntilAllOperationsAreFinished];

        // A slow handler on a concurrent queue must finish before the next delivery.
        queue.maxConcurrentOperationCount = 4;
        __block atomic_int running = 0, completed = 0;
        m1.gyroUpdateInterval = 0.005;
        [m1 startGyroUpdatesToQueue:queue withHandler:^(CMGyroData *data, NSError *error) {
            assert(data && !error);
            int previous = atomic_fetch_add(&running, 1);
            assert(previous == 0);
            usleep(40000);
            running--;
            completed++;
        }];
        waitFor(^BOOL { return completed >= 2; });
        [m1 stopGyroUpdates];
        [queue waitUntilAllOperationsAreFinished];
        assert(running == 0);

        // 6. No retain cycle: active manager deallocates cleanly.
        __weak id weakManager = nil;
        @autoreleasepool {
            id<VPhoneRawMotionManager> transient = [cls new];
            weakManager = transient;
            transient.accelerometerUpdateInterval = 0.01;
            transient.gyroUpdateInterval = 0.01;
            [transient startAccelerometerUpdates];
            [transient startGyroUpdates];
            usleep(20000);
        }
        assert(weakManager == nil);

        publishAttitude((VPhoneAttitudeState){0});
        publishGyro((VPhoneGyroscopeState){0});
        publishVector(linearToken, VP_LINEAR_NOTIFICATION, (VPhoneGyroscopeState){0});
        publishVector(fieldToken, VP_FIELD_NOTIFICATION, (VPhoneGyroscopeState){0});
        notify_cancel(attitudeToken);
        notify_cancel(gyroToken);
        notify_cancel(linearToken);
        notify_cancel(fieldToken);
        puts("Raw accelerometer, gyroscope and magnetometer Core Motion hook tests passed");
    }
    return 0;
}
