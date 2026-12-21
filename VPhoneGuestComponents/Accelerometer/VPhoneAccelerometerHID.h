#pragma once
#import "../Shared/VPhoneHIDVirtualService.h"

// Apple's HIDEventAccessors.h and HIDEventAccessors_Internal.h. Runtime lookup
// keeps the guest library independent of private SDK stubs.
@protocol VPhoneAccelerometerHIDEvent <NSObject>
+ (id)accelerometerEvent:(uint64_t)timestamp x:(double)x y:(double)y z:(double)z options:(uint32_t)options;
- (void)setAccelerometerSequence:(uint32_t)sequence;
@property (readonly) uint32_t accelerometerSequence;
@property (readonly) double accelerometerX;
@property (readonly) double accelerometerY;
@property (readonly) double accelerometerZ;
@property (readonly) uint64_t timestamp;
@end

@protocol VPhoneAccelerometerHIDService <VPhoneHIDVirtualEventService>
@end
