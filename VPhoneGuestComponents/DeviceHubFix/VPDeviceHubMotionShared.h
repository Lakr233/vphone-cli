#ifndef VP_DEVICEHUB_MOTION_SHARED_H
#define VP_DEVICEHUB_MOTION_SHARED_H

#import <Foundation/Foundation.h>

void vpMotionLog(NSString *format, ...);
NSDictionary *vpLatestSample(void);
BOOL vpProviderIsRunning(void);
dispatch_queue_t vpTimerQueue(void);
void vpInstallDeviceStateManagerStandIn(void);
void vpInstallInnerDisplayPresentation(void);

#endif
