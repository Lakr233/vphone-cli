#pragma once
#import <Foundation/Foundation.h>

// Shared ABI surface from Apple's IOHIDFamily HIDVirtualEventService.h.
// Resolved at runtime so guest motion providers stay free of private SDK stubs.
@protocol VPhoneHIDVirtualEventService <NSObject>
@property (weak) id delegate;
@property (readonly) uint64_t serviceID;
- (void)setDispatchQueue:(dispatch_queue_t)queue;
- (void)setCancelHandler:(dispatch_block_t)handler;
- (void)activate;
- (void)cancel;
- (BOOL)dispatchEvent:(id)event;
@end
