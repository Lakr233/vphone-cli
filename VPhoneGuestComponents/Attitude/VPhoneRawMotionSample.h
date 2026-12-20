#pragma once
#import <CoreMotion/CoreMotion.h>
#import "VPhoneAttitudeState.h"
#import "../Gyroscope/VPhoneGyroscopeState.h"

// Gravity in the device frame (units of g) for a stationary attitude pose:
// R = Rz(yaw) Rx(pitch) Ry(roll), g_device = R^T * (0, 0, -1)^T.
static inline CMAcceleration VPhoneAttitudeGravity(VPhoneAttitudeState state) {
    double r = state.roll * M_PI / 180.0, p = state.pitch * M_PI / 180.0;
    double cp = cos(p);
    return (CMAcceleration){cp * sin(r) + 0.0, -sin(p) + 0.0, -cp * cos(r) + 0.0};
}

@interface VPhoneAccelerometerSample : CMAccelerometerData
- (instancetype)initWithMotion:(CMDeviceMotion *)motion;
- (instancetype)initWithState:(VPhoneAttitudeState)state timestamp:(NSTimeInterval)timestamp;
@end

@interface VPhoneGyroscopeSample : CMGyroData
- (instancetype)initWithState:(VPhoneGyroscopeState)state timestamp:(NSTimeInterval)timestamp;
@end

// Public CMMotionManager selectors for raw accelerometer and gyroscope, sent
// through the runtime so host tests can exercise the hook on macOS.
@protocol VPhoneRawMotionManager <NSObject>
@property (nonatomic) NSTimeInterval accelerometerUpdateInterval;
@property (readonly, getter=isAccelerometerAvailable) BOOL accelerometerAvailable;
@property (readonly, getter=isAccelerometerActive) BOOL accelerometerActive;
@property (readonly) CMAccelerometerData *accelerometerData;
- (void)startAccelerometerUpdates;
- (void)startAccelerometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMAccelerometerHandler)handler;
- (void)stopAccelerometerUpdates;

@property (nonatomic) NSTimeInterval gyroUpdateInterval;
@property (readonly, getter=isGyroAvailable) BOOL gyroAvailable;
@property (readonly, getter=isGyroActive) BOOL gyroActive;
@property (readonly) CMGyroData *gyroData;
- (void)startGyroUpdates;
- (void)startGyroUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMGyroHandler)handler;
- (void)stopGyroUpdates;
@end

@protocol VPhoneMagnetometerManager <NSObject>
@property (nonatomic) NSTimeInterval magnetometerUpdateInterval;
@property (readonly, getter=isMagnetometerAvailable) BOOL magnetometerAvailable;
@property (readonly, getter=isMagnetometerActive) BOOL magnetometerActive;
@property (readonly) CMMagnetometerData *magnetometerData;
- (void)startMagnetometerUpdates;
- (void)startMagnetometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMMagnetometerHandler)handler;
- (void)stopMagnetometerUpdates;
@end
