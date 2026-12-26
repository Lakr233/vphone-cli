#import "Include/VphonedNative.h"
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <dlfcn.h>
#include <notify.h>
#include <unistd.h>

static NSString *const requestPath = @"/var/mobile/Library/Caches/vphone-external-display.request.plist";
static NSString *const statusPath = @"/var/mobile/Library/Caches/vphone-external-display.status.plist";

NSDictionary<NSString *, id> *vp_external_display_status(void) {
    return [NSDictionary dictionaryWithContentsOfFile:statusPath] ?: @{@"enabled": @NO, @"ok": @NO, @"error": @"External display component not connected"};
}

static NSDictionary<NSString *, id> *waitForExternalDisplayNotification(
    const char *notifyName,
    NSTimeInterval timeoutSeconds,
    dispatch_block_t triggerBlock,
    NSDictionary<NSString *, id> *(^checkBlock)(void)
) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    int token = -1;
    uint32_t status = notify_register_dispatch(
        notifyName, &token,
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
        ^(int t) {
            (void)t;
            dispatch_semaphore_signal(sem);
        }
    );
    if (triggerBlock) triggerBlock();
    NSDictionary<NSString *, id> *result = checkBlock();
    if (result) {
        if (status == NOTIFY_STATUS_OK && token >= 0) notify_cancel(token);
        return result;
    }
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeoutSeconds];
    while (!result) {
        NSTimeInterval remaining = [deadline timeIntervalSinceNow];
        if (remaining <= 0) break;
        if (status == NOTIFY_STATUS_OK) {
            dispatch_time_t waitTime = dispatch_time(
                DISPATCH_TIME_NOW,
                (int64_t)(MIN(remaining, 0.25) * (double)NSEC_PER_SEC)
            );
            dispatch_semaphore_wait(sem, waitTime);
        } else {
            usleep(50000);
        }
        result = checkBlock();
    }
    if (status == NOTIFY_STATUS_OK && token >= 0) notify_cancel(token);
    return result;
}

NSDictionary<NSString *, id> *vp_external_display_diagnostics(void) {
    NSTimeInterval start = NSDate.date.timeIntervalSince1970;
    NSDictionary<NSString *, id> *report = waitForExternalDisplayNotification(
        "com.vphone.external-display.inspected",
        5.0,
        ^{ notify_post("com.vphone.external-display.inspect"); },
        ^NSDictionary<NSString *, id> * {
            NSDictionary *r = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Caches/vphone-external-display.springboard.plist"];
            return [r[@"updated"] doubleValue] >= start ? r : nil;
        }
    );
    return report ?: @{@"available": @NO, @"error": @"SpringBoard inspection did not respond"};
}

NSDictionary<NSString *, id> *vp_external_display_configure(BOOL enabled, NSInteger width, NSInteger height) {
    if (enabled && !((width == 1920 && height == 1080) || (width == 3840 && height == 2160)))
        return @{@"ok": @NO, @"error": @"Only 1920x1080 and 3840x2160 are supported"};
    static dispatch_queue_t configureQueue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        configureQueue = dispatch_queue_create("com.vphone.vphoned.external-display-configure", DISPATCH_QUEUE_SERIAL);
    });
    __block NSDictionary<NSString *, id> *result = nil;
    dispatch_sync(configureQueue, ^{
        NSString *nonce = NSUUID.UUID.UUIDString;
        NSDictionary *request = @{@"enabled": @(enabled), @"width": @(width), @"height": @(height), @"nonce": nonce};
        if (![request writeToFile:requestPath atomically:YES]) {
            result = @{@"ok": @NO, @"error": @"Cannot write display request"};
            return;
        }
        NSDictionary<NSString *, id> *status = waitForExternalDisplayNotification(
            "com.vphone.external-display.changed",
            5.0,
            ^{ notify_post("com.vphone.external-display.configure"); },
            ^NSDictionary<NSString *, id> * {
                NSDictionary *s = vp_external_display_status();
                return [s[@"nonce"] isEqual:nonce] ? s : nil;
            }
        );
        result = status ?: @{@"ok": @NO, @"error": @"External display component did not acknowledge request"};
    });
    return result;
}

static uint64_t notificationState(NSString *name) {
    int token;
    uint64_t state = 0;
    if (notify_register_check(name.UTF8String, &token) != NOTIFY_STATUS_OK) return 0;
    notify_get_state(token, &state);
    notify_cancel(token);
    return state;
}

// backboardd shows what the monitor shows, an app's scene or a mirror, in a
// layer of its own and publishes it (FoldDisplayPages.m). Without it the render
// server draws the display's own contexts: an app's scene, but no mirror.
static void drawExternalDisplay(void *quartzCore, NSString *name, void *surface) {
    bool (*renderLayer)(mach_port_t, CFStringRef, uint32_t, uint64_t, void *, int32_t, int32_t,
                        const double *, double, uint32_t) =
        dlsym(quartzCore, "CARenderServerRenderDisplayLayerWithTransformTimeOffsetAndFlags");
    NSString *size = [name componentsSeparatedByString:@" "].lastObject;
    NSString *shared = [@"com.vphone.external-display." stringByAppendingString:size];
    uint32_t context = (uint32_t)notificationState([shared stringByAppendingString:@".context"]);
    uint64_t layer = notificationState([shared stringByAppendingString:@".layer"]);
    // CARenderServerRenderLayer takes a layer of the calling process, no render id.
    const uint32_t layerIsRenderId = 1 << 4;
    static const double identity[16] = {[0] = 1, [5] = 1, [10] = 1, [15] = 1};
    if (renderLayer && context && layer && renderLayer(
        0, (__bridge CFStringRef)name, context, layer, surface, 0, 0, identity, 0, layerIsRenderId
    )) return;
    bool (*renderDisplay)(mach_port_t, CFStringRef, void *, int32_t, int32_t) =
        dlsym(quartzCore, "CARenderServerRenderDisplay");
    if (renderDisplay) renderDisplay(0, (__bridge CFStringRef)name, surface, 0, 0);
}

NSData *vp_external_display_frame(NSString **error) {
    @autoreleasepool {
        NSDictionary *status = vp_external_display_status();
        NSInteger width = [status[@"width"] integerValue], height = [status[@"height"] integerValue];
        if (![status[@"enabled"] boolValue] || ![status[@"ok"] boolValue] ||
            !((width == 1920 && height == 1080) || (width == 3840 && height == 2160))) {
            if (error) *error = @"External display is disconnected";
            return nil;
        }
        void *io = dlopen("/System/Library/Frameworks/IOSurface.framework/IOSurface", RTLD_NOW);
        void *ca = dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_NOW);
        void *(*create)(CFDictionaryRef) = dlsym(io, "IOSurfaceCreate");
        void *(*base)(void *) = dlsym(io, "IOSurfaceGetBaseAddress");
        size_t (*stride)(void *) = dlsym(io, "IOSurfaceGetBytesPerRow");
        kern_return_t (*lock)(void *, uint32_t, uint32_t *) = dlsym(io, "IOSurfaceLock");
        kern_return_t (*unlock)(void *, uint32_t, uint32_t *) = dlsym(io, "IOSurfaceUnlock");
        if (!create || !base || !stride || !lock || !unlock || !ca) {
            if (error) *error = @"Display capture API unavailable";
            return nil;
        }
        void *surface = create((__bridge CFDictionaryRef)@{@"IOSurfaceWidth": @(width), @"IOSurfaceHeight": @(height),
            @"IOSurfaceBytesPerElement": @4, @"IOSurfacePixelFormat": @((uint32_t)'BGRA')});
        if (!surface) { if (error) *error = @"Cannot allocate display surface"; return nil; }
        NSString *name = status[@"name"];
        if (![name isEqual:@"VPhone External 1080p"] && ![name isEqual:@"VPhone External 4K"]) {
            CFRelease(surface); if (error) *error = @"Unexpected external display name"; return nil;
        }
        drawExternalDisplay(ca, name, surface);
        if (lock(surface, 1, NULL) != KERN_SUCCESS) {
            CFRelease(surface); if (error) *error = @"Cannot read display surface"; return nil;
        }
        size_t bytesPerRow = stride(surface);
        NSData *pixels = base(surface) ? [NSData dataWithBytes:base(surface) length:bytesPerRow * height] : nil;
        unlock(surface, 1, NULL);
        CFRelease(surface);
        if (!pixels) { if (error) *error = @"Display surface has no pixels"; return nil; }
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
        CGImageRef image = CGImageCreate(width, height, 8, 32, bytesPerRow, space,
            kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, provider, NULL, NO, kCGRenderingIntentDefault);
        NSMutableData *jpeg = [NSMutableData data];
        CGImageDestinationRef destination = image ? CGImageDestinationCreateWithData((__bridge CFMutableDataRef)jpeg, CFSTR("public.jpeg"), 1, NULL) : NULL;
        BOOL success = NO;
        if (destination) {
            CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @0.8});
            success = CGImageDestinationFinalize(destination);
            CFRelease(destination);
        }
        if (image) CGImageRelease(image);
        CGDataProviderRelease(provider);
        CGColorSpaceRelease(space);
        if (!success) { if (error) *error = @"Cannot encode display frame"; return nil; }
        return jpeg;
    }
}
