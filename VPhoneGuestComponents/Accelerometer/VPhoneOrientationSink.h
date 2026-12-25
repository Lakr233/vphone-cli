#pragma once
#import <Foundation/Foundation.h>
#import "VPhoneAccelerometerHID.h"

// The virtual board has no motion coprocessor to classify gravity for
// CMDeviceOrientationManager. Deliver the HID sample to backboardd's own sink.
void VPhoneOrientationSinkInstall(dispatch_queue_t statusQueue, dispatch_block_t statusChanged);
void VPhoneOrientationSinkRetry(void);
void VPhoneOrientationSinkPublish(id<VPhoneAccelerometerHIDEvent> event);
NSDictionary *VPhoneOrientationSinkStatus(void);

// SpringBoard's half: it takes up the orientation backboardd holds although a
// virtual device sends no next sample. Returns NO while a part of it is not
// installed; calling it again adds only what is missing.
BOOL VPhoneSpringBoardOrientationInstall(void);
// Logs what this SpringBoard lacks, when anything is missing.
void VPhoneSpringBoardOrientationReport(void);
