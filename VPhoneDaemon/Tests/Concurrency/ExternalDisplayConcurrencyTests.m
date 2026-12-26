#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <notify.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

extern NSDictionary<NSString *, id> *vp_external_display_configure(BOOL enabled, NSInteger width, NSInteger height);

static NSString *gTempDir = nil;
static NSString *const kPrefix = @"/var/mobile/Library/Caches/";

static NSString *remapPath(NSString *path) {
    if ([path hasPrefix:kPrefix] && gTempDir) {
        return [gTempDir stringByAppendingPathComponent:[path substringFromIndex:kPrefix.length]];
    }
    return path;
}

@interface NSDictionary (ExternalDisplayTestRemap)
@end

@implementation NSDictionary (ExternalDisplayTestRemap)
+ (NSDictionary *)test_dictionaryWithContentsOfFile:(NSString *)path {
    return [self test_dictionaryWithContentsOfFile:remapPath(path)];
}
- (BOOL)test_writeToFile:(NSString *)path atomically:(BOOL)useAuxiliaryFile {
    return [self test_writeToFile:remapPath(path) atomically:useAuxiliaryFile];
}
@end

int main(void) {
    @autoreleasepool {
        gTempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"vphone-extdisp-test-%@", NSUUID.UUID.UUIDString]];
        [NSFileManager.defaultManager createDirectoryAtPath:gTempDir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];

        method_exchangeImplementations(
            class_getClassMethod([NSDictionary class], @selector(dictionaryWithContentsOfFile:)),
            class_getClassMethod([NSDictionary class], @selector(test_dictionaryWithContentsOfFile:))
        );
        method_exchangeImplementations(
            class_getInstanceMethod([NSDictionary class], @selector(writeToFile:atomically:)),
            class_getInstanceMethod([NSDictionary class], @selector(test_writeToFile:atomically:))
        );

        dispatch_queue_t listenerQueue = dispatch_queue_create("vphone.tests.extdisp.listener", DISPATCH_QUEUE_SERIAL);
        int token = -1;
        notify_register_dispatch("com.vphone.external-display.configure", &token, listenerQueue, ^(int t) {
            (void)t;
            usleep(120000);
            NSDictionary *req = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Caches/vphone-external-display.request.plist"];
            if (!req) return;
            NSDictionary *status = @{
                @"ok": @YES,
                @"enabled": req[@"enabled"] ?: @NO,
                @"width": req[@"width"] ?: @0,
                @"height": req[@"height"] ?: @0,
                @"nonce": req[@"nonce"] ?: @"",
            };
            [status writeToFile:@"/var/mobile/Library/Caches/vphone-external-display.status.plist" atomically:YES];
            notify_post("com.vphone.external-display.changed");
        });

        __block NSDictionary *first = nil;
        __block NSDictionary *second = nil;
        dispatch_group_t group = dispatch_group_create();
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            first = vp_external_display_configure(YES, 1920, 1080);
        });
        usleep(30000);
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            second = vp_external_display_configure(YES, 3840, 2160);
        });
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);

        notify_cancel(token);
        [NSFileManager.defaultManager removeItemAtPath:gTempDir error:nil];

        if (![first[@"ok"] boolValue] || [first[@"width"] integerValue] != 1920 ||
            ![second[@"ok"] boolValue] || [second[@"width"] integerValue] != 3840) {
            fprintf(stderr, "FAIL: concurrent vp_external_display_configure raced: first=%s second=%s\n",
                    [[first description] UTF8String], [[second description] UTF8String]);
            return 1;
        }
        printf("external display concurrent configure serialization tests passed\n");
    }
    return 0;
}
