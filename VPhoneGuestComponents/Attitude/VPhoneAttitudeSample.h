#pragma once
#import <CoreMotion/CoreMotion.h>
#import "VPhoneAttitudeState.h"

// A stationary pose. Yaw counts from the reference frame's X axis (north in the
// north frames); heading and magnetic field stay invalid.
@interface VPhoneAttitude : CMAttitude
- (instancetype)initWithState:(VPhoneAttitudeState)state;
@end

@interface VPhoneAttitudeSample : CMDeviceMotion
- (instancetype)initWithState:(VPhoneAttitudeState)state timestamp:(NSTimeInterval)timestamp;
@end
