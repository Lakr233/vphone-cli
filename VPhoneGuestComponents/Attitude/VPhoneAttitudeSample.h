#pragma once
#import <CoreMotion/CoreMotion.h>
#import "VPhoneAttitudeState.h"

// A stationary pose. Yaw counts from the reference frame's X axis (north in the
// north frames); heading stays invalid.
@interface VPhoneAttitude : CMAttitude
- (instancetype)initWithState:(VPhoneAttitudeState)state;
@end

@interface VPhoneMagnetometerSample : CMMagnetometerData
- (instancetype)initWithField:(CMMagneticField)field timestamp:(NSTimeInterval)timestamp;
@end

BOOL VPhoneDeviceMotionEnabled(void);
void VPhoneRawMotionInstall(void);
void VPhoneRefreshAttitude(void);
CMDeviceMotion *VPhoneLiveMotion(void);

@interface VPhoneAttitudeSample : CMDeviceMotion
- (instancetype)initWithPose:(VPhoneAttitudeState)pose rates:(CMRotationRate)rates
                acceleration:(CMAcceleration)acceleration field:(const CMMagneticField *)field
                   timestamp:(NSTimeInterval)timestamp;
- (instancetype)initWithState:(VPhoneAttitudeState)state timestamp:(NSTimeInterval)timestamp;
@end
