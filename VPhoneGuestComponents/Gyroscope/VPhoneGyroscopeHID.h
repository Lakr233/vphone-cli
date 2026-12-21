#pragma once
#import "../Shared/VPhoneHIDVirtualService.h"

// Small ABI surface from Apple's IOHIDFamily HIDVirtualEventService.h and
// HIDEventAccessors.h. Classes are resolved at runtime, as with the camera
// hook; no private framework stub or third-party loader is needed.
@protocol VPhoneGyroscopeHIDEvent <NSObject>
+ (id)gyroEvent:(uint64_t)timestamp x:(double)x y:(double)y z:(double)z options:(uint32_t)options;
- (void)setGyroSequence:(uint32_t)sequence;
@property (readonly) uint32_t gyroSequence;
@property (readonly) double gyroX;
@property (readonly) double gyroY;
@property (readonly) double gyroZ;
@property (readonly) uint64_t timestamp;
@end

@protocol VPhoneGyroscopeHIDService <VPhoneHIDVirtualEventService>
@end
