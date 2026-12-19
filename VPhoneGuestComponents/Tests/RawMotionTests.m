#import "VPhoneAttitudeSample.h"
#import "VPhoneRawMotionSample.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>

// Independent 3x3 matrix reference: builds Rz(yaw), Rx(pitch), Ry(roll) from
// first principles, multiplies R = Rz * Rx * Ry, and computes g = R^T * (0,0,-1)^T.
typedef struct { double m[3][3]; } Mat3;

static Mat3 matMul(Mat3 a, Mat3 b) {
    Mat3 c = {{{0}}};
    for (int i = 0; i < 3; i++)
        for (int j = 0; j < 3; j++)
            for (int k = 0; k < 3; k++)
                c.m[i][j] += a.m[i][k] * b.m[k][j];
    return c;
}

static CMAcceleration independentGravity(double rollDeg, double pitchDeg, double yawDeg) {
    double r = rollDeg * M_PI / 180.0;
    double p = pitchDeg * M_PI / 180.0;
    double y = yawDeg * M_PI / 180.0;
    Mat3 rz = {{{cos(y), -sin(y), 0}, {sin(y), cos(y), 0}, {0, 0, 1}}};
    Mat3 rx = {{{1, 0, 0}, {0, cos(p), -sin(p)}, {0, sin(p), cos(p)}}};
    Mat3 ry = {{{cos(r), 0, sin(r)}, {0, 1, 0}, {-sin(r), 0, cos(r)}}};
    Mat3 rot = matMul(matMul(rz, rx), ry);
    // g_device = R^T * (0, 0, -1)^T
    double gw[3] = {0.0, 0.0, -1.0};
    double gd[3] = {0.0, 0.0, 0.0};
    for (int i = 0; i < 3; i++)
        for (int j = 0; j < 3; j++)
            gd[i] += rot.m[j][i] * gw[j];
    return (CMAcceleration){gd[0], gd[1], gd[2]};
}

static void closeTo(double actual, double expected, double tol) {
    assert(fabs(actual - expected) <= tol);
}

static void checkAccelPose(double roll, double pitch, double yaw,
                           double ex, double ey, double ez, double tol) {
    VPhoneAttitudeState st = {YES, roll, pitch, yaw};
    VPhoneAccelerometerSample *accel = [[VPhoneAccelerometerSample alloc] initWithState:st timestamp:12.5];
    VPhoneAttitudeSample *dm = [[VPhoneAttitudeSample alloc] initWithState:st timestamp:12.5];
    CMAcceleration a = accel.acceleration;
    CMAcceleration g = dm.gravity;
    CMAcceleration ref = independentGravity(roll, pitch, yaw);
    closeTo(a.x, ex, tol); closeTo(a.y, ey, tol); closeTo(a.z, ez, tol);
    closeTo(a.x, ref.x, 1e-12); closeTo(a.y, ref.y, 1e-12); closeTo(a.z, ref.z, 1e-12);
    closeTo(a.x, g.x, 1e-12); closeTo(a.y, g.y, 1e-12); closeTo(a.z, g.z, 1e-12);
    double norm = sqrt(a.x * a.x + a.y * a.y + a.z * a.z);
    closeTo(norm, 1.0, 1e-12);
    assert(accel.timestamp == 12.5);
    assert([accel isKindOfClass:CMAccelerometerData.class]);
    assert(accel.description.length > 0);
}

static void checkMagneticField(void) {
    for (int yaw = -180; yaw <= 180; yaw += 10)
        for (int pitch = -90; pitch <= 90; pitch += 10)
            for (int roll = -180; roll <= 180; roll += 10) @autoreleasepool {
                VPhoneAttitudeState state = {YES, roll, pitch, yaw};
                VPhoneAttitudeSample *sample = [[VPhoneAttitudeSample alloc] initWithPose:state
                    rates:(CMRotationRate){0} acceleration:(CMAcceleration){0}
                    field:&(CMMagneticField){20, 0, -40} timestamp:0];
                CMMagneticField field = sample.magneticField.field;
                simd_double3 vector = {field.x, field.y, field.z};
                double rad = M_PI / 180;
                // Undo the device rotation directly from the three dial angles.
                vector = simd_act(simd_quaternion(roll * rad, (simd_double3){0,1,0}), vector);
                vector = simd_act(simd_quaternion(pitch * rad, (simd_double3){1,0,0}), vector);
                vector = simd_act(simd_quaternion(yaw * rad, (simd_double3){0,0,1}), vector);
                closeTo(vector.x, 20, 1e-9); closeTo(vector.y, 0, 1e-9); closeTo(vector.z, -40, 1e-9);
            }
}

static void checkMotionSnapshot(void) {
    VPhoneAttitudeSample *turn = [[VPhoneAttitudeSample alloc]
        initWithPose:(VPhoneAttitudeState){YES, 0, 0, 90} rates:(CMRotationRate){0, 0, M_PI_2}
        acceleration:(CMAcceleration){0.25, -0.5, 1} field:&(CMMagneticField){30, 12, -9}
        timestamp:12];
    closeTo(turn.attitude.yaw, M_PI_2, 1e-9);
    closeTo(turn.magneticField.field.x, 12, 1e-9);
    closeTo(turn.magneticField.field.y, -30, 1e-9);
    closeTo(turn.rotationRate.z, M_PI_2, 1e-9);
    closeTo(turn.userAcceleration.z + turn.gravity.z, 0, 1e-9);
    NSData *bytes = [NSKeyedArchiver archivedDataWithRootObject:[turn copy] requiringSecureCoding:YES error:NULL];
    VPhoneAttitudeSample *decodedTurn = [NSKeyedUnarchiver unarchivedObjectOfClass:VPhoneAttitudeSample.class fromData:bytes error:NULL];
    closeTo(decodedTurn.rotationRate.z, M_PI_2, 1e-9);
    closeTo(decodedTurn.userAcceleration.y, -0.5, 1e-9);
    closeTo(decodedTurn.magneticField.field.x, 12, 1e-9);
    assert(decodedTurn.magneticField.accuracy == CMMagneticFieldCalibrationAccuracyHigh);
    CMMagneticField field = turn.magneticField.field;
    NSError *error = nil;
    VPhoneMagnetometerSample *raw = [[VPhoneMagnetometerSample alloc] initWithField:field timestamp:123];
    assert(raw.description.length > 0);
    assert(turn.description.length > 0);
    assert(([[NSString stringWithFormat:@"%@", raw] isEqualToString:raw.description]));
    assert(([[NSString stringWithFormat:@"%@", turn] isEqualToString:turn.description]));
    NSData *archive = [NSKeyedArchiver archivedDataWithRootObject:[raw copy] requiringSecureCoding:YES error:&error];
    assert(archive && !error);
    CMMagnetometerData *decodedField = [NSKeyedUnarchiver unarchivedObjectOfClass:VPhoneMagnetometerSample.class fromData:archive error:&error];
    assert(decodedField && !error);
    closeTo(decodedField.timestamp, 123, 1e-9); closeTo(decodedField.magneticField.x, field.x, 1e-9);
    closeTo(decodedField.magneticField.y, field.y, 1e-9); closeTo(decodedField.magneticField.z, field.z, 1e-9);
}

int main(void) {
    @autoreleasepool {
        checkMagneticField();
        checkMotionSnapshot();
        VPhoneGyroscopeState decoded;
        NSDictionary *edge = VPhoneGyroscopeEncode((VPhoneGyroscopeState){YES, -16, 0, 16});
        assert(VPhoneMotionVectorDecode(edge, 16, &decoded) && decoded.enabled);
        NSDictionary *invalid = VPhoneGyroscopeEncode((VPhoneGyroscopeState){YES, 1, -16.01, 2});
        assert(!VPhoneMotionVectorDecode(invalid, 16, &decoded));
        assert(!decoded.enabled && decoded.x == 0 && decoded.y == 0 && decoded.z == 0);
        assert(VPhoneMotionVectorDecode(invalid, 1000, &decoded) && decoded.enabled);

        // Packed notify state round-trip, boundaries and malformed payloads.
        VPhoneGyroscopeState zeroUnpacked = VPhoneGyroscopeUnpack(0);
        assert(!zeroUnpacked.enabled && zeroUnpacked.x == 0 && zeroUnpacked.y == 0 && zeroUnpacked.z == 0);
        VPhoneGyroscopeState packedCases[] = {
            {NO, 0, 0, 0},
            {YES, 0, 0, 0},
            {YES, 1.25, -2.5, 0.1},
            {NO, -0.3, 3.14, -12.75},
            {YES, -1000, 1000, -1000},
            {YES, 1000, -1000, 1000},
        };
        for (size_t i = 0; i < sizeof(packedCases) / sizeof(*packedCases); i++) {
            VPhoneGyroscopeState out = VPhoneGyroscopeUnpack(VPhoneGyroscopePack(packedCases[i]));
            assert(out.enabled == packedCases[i].enabled);
            assert(fabs(out.x - packedCases[i].x) <= 0.001 + 1e-12);
            assert(fabs(out.y - packedCases[i].y) <= 0.001 + 1e-12);
            assert(fabs(out.z - packedCases[i].z) <= 0.001 + 1e-12);
        }
        VPhoneGyroscopeState badPacked = VPhoneGyroscopeUnpack((UINT64_C(1) << 63) | (UINT64_C(1) << 62) | 1000001);
        assert(!badPacked.enabled && badPacked.x == 0 && badPacked.y == 0 && badPacked.z == 0);

        // 1. Canonical device orientations.
        checkAccelPose(0, 0, 0, 0, 0, -1, 1e-12);       // Face up
        checkAccelPose(0, 0, 90, 0, 0, -1, 1e-12);      // Face up rotated in yaw
        checkAccelPose(0, 0, -135, 0, 0, -1, 1e-12);    // Face up arbitrary yaw
        checkAccelPose(180, 0, 0, 0, 0, 1, 1e-12);      // Face down (+180)
        checkAccelPose(-180, 0, 0, 0, 0, 1, 1e-12);     // Face down (-180)
        checkAccelPose(0, 90, 0, 0, -1, 0, 1e-12);      // Upright portrait
        checkAccelPose(0, -90, 0, 0, 1, 0, 1e-12);      // Upside-down portrait
        checkAccelPose(90, 0, 0, 1, 0, 0, 1e-12);       // Landscape right edge down
        checkAccelPose(-90, 0, 0, -1, 0, 0, 1e-12);     // Landscape left edge down

        // Check no -0.0 sign bit on face-up zero axes.
        VPhoneAccelerometerSample *flat = [[VPhoneAccelerometerSample alloc]
            initWithState:(VPhoneAttitudeState){YES, 0, 0, 0} timestamp:1.0];
        assert(!signbit(flat.acceleration.x) && !signbit(flat.acceleration.y));

        // 2. Gimbal-lock poses: at pitch = +/-90 deg, gravity must be (0, -/+1, 0)
        // regardless of roll and yaw.
        for (int roll = -180; roll <= 180; roll += 45) {
            for (int yaw = -180; yaw <= 180; yaw += 90) {
                checkAccelPose(roll, 90, yaw, 0, -1, 0, 1e-12);
                checkAccelPose(roll, -90, yaw, 0, 1, 0, 1e-12);
            }
        }

        // 3. Dense 3D orientation sweep against independent 3x3 matrix product
        // and against CMDeviceMotion.gravity.
        int poseCount = 0;
        for (int roll = -180; roll <= 180; roll += 15) {
            for (int pitch = -90; pitch <= 90; pitch += 15) {
                for (int yaw = -180; yaw <= 180; yaw += 45) {
                    VPhoneAttitudeState st = {YES, roll, pitch, yaw};
                    CMAcceleration a = VPhoneAttitudeGravity(st);
                    CMAcceleration ref = independentGravity(roll, pitch, yaw);
                    VPhoneAttitudeSample *dm = [[VPhoneAttitudeSample alloc] initWithState:st timestamp:1.0];
                    CMAcceleration g = dm.gravity;
                    closeTo(a.x, ref.x, 1e-12); closeTo(a.y, ref.y, 1e-12); closeTo(a.z, ref.z, 1e-12);
                    closeTo(a.x, g.x, 1e-12); closeTo(a.y, g.y, 1e-12); closeTo(a.z, g.z, 1e-12);
                    closeTo(sqrt(a.x * a.x + a.y * a.y + a.z * a.z), 1.0, 1e-12);
                    poseCount++;
                }
            }
        }
        assert(poseCount == 25 * 13 * 9);

        // 4. Accelerometer sample copy and NSSecureCoding.
        VPhoneAccelerometerSample *origAccel = [[VPhoneAccelerometerSample alloc]
            initWithState:(VPhoneAttitudeState){YES, 45, 30, -60} timestamp:42.25];
        VPhoneAccelerometerSample *copyAccel = [origAccel copy];
        closeTo(copyAccel.acceleration.x, origAccel.acceleration.x, 1e-12);
        closeTo(copyAccel.acceleration.y, origAccel.acceleration.y, 1e-12);
        closeTo(copyAccel.acceleration.z, origAccel.acceleration.z, 1e-12);
        assert(copyAccel.timestamp == 42.25);
        NSData *accelData = [NSKeyedArchiver archivedDataWithRootObject:origAccel
            requiringSecureCoding:YES error:nil];
        VPhoneAccelerometerSample *decodedAccel = [NSKeyedUnarchiver
            unarchivedObjectOfClass:VPhoneAccelerometerSample.class fromData:accelData error:nil];
        assert(decodedAccel && decodedAccel.timestamp == 42.25);
        closeTo(decodedAccel.acceleration.x, sqrt(6.0) / 4.0, 1e-12);
        closeTo(decodedAccel.acceleration.y, -0.5, 1e-12);
        closeTo(decodedAccel.acceleration.z, -sqrt(6.0) / 4.0, 1e-12);

        // 5. Independent gyroscope validation: positive/negative single-axis,
        // combined 3-axis, stationary zero, boundaries, and notify-state quantization.
        struct { double x, y, z; } gyroCases[] = {
            {0, 0, 0},
            {1.5, 0, 0}, {-1.5, 0, 0},
            {0, 2.25, 0}, {0, -2.25, 0},
            {0, 0, 3.14}, {0, 0, -3.14},
            {0.1, -0.2, 0.3},
            {1.25, -2.5, 0.125},
            {1000, -1000, 500},
            {-1000, 1000, -500},
        };
        for (size_t i = 0; i < sizeof(gyroCases) / sizeof(*gyroCases); i++) {
            VPhoneGyroscopeState st = {YES, gyroCases[i].x, gyroCases[i].y, gyroCases[i].z};
            VPhoneGyroscopeSample *sample = [[VPhoneGyroscopeSample alloc] initWithState:st timestamp:7.5];
            assert([sample isKindOfClass:CMGyroData.class]);
            assert(sample.timestamp == 7.5);
            assert(sample.description.length > 0);
            closeTo(sample.rotationRate.x, gyroCases[i].x, 1e-12);
            closeTo(sample.rotationRate.y, gyroCases[i].y, 1e-12);
            closeTo(sample.rotationRate.z, gyroCases[i].z, 1e-12);
            // Through packed notify transport (0.002 rad/s resolution -> <= 0.001 error).
            VPhoneGyroscopeState wire = VPhoneGyroscopeUnpack(VPhoneGyroscopePack(st));
            assert(wire.enabled);
            closeTo(wire.x, gyroCases[i].x, 0.001 + 1e-12);
            closeTo(wire.y, gyroCases[i].y, 0.001 + 1e-12);
            closeTo(wire.z, gyroCases[i].z, 0.001 + 1e-12);
        }

        // 6. Gyroscope sample copy and NSSecureCoding.
        VPhoneGyroscopeSample *origGyro = [[VPhoneGyroscopeSample alloc]
            initWithState:(VPhoneGyroscopeState){YES, 1.25, -2.5, 0.5} timestamp:99.5];
        VPhoneGyroscopeSample *copyGyro = [origGyro copy];
        closeTo(copyGyro.rotationRate.x, 1.25, 1e-12);
        closeTo(copyGyro.rotationRate.y, -2.5, 1e-12);
        closeTo(copyGyro.rotationRate.z, 0.5, 1e-12);
        assert(copyGyro.timestamp == 99.5);
        NSData *gyroData = [NSKeyedArchiver archivedDataWithRootObject:origGyro
            requiringSecureCoding:YES error:nil];
        VPhoneGyroscopeSample *decodedGyro = [NSKeyedUnarchiver
            unarchivedObjectOfClass:VPhoneGyroscopeSample.class fromData:gyroData error:nil];
        assert(decodedGyro && decodedGyro.timestamp == 99.5);
        closeTo(decodedGyro.rotationRate.x, 1.25, 1e-12);
        closeTo(decodedGyro.rotationRate.y, -2.5, 1e-12);
        closeTo(decodedGyro.rotationRate.z, 0.5, 1e-12);

        printf("Raw motion math, %d-pose gravity matrix validation, copy and coding tests passed\n", poseCount);
    }
    return 0;
}
