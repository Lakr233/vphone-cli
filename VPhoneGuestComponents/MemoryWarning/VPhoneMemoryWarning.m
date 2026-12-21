// Ask UIKit to run its own memory-warning path on the main queue. A
// notification alone would skip the application's other warning handlers.
#ifndef VP_MEMORY_WARNING_TEST
#import <UIKit/UIKit.h>
#endif
#import <notify.h>
#import <objc/runtime.h>
#import <time.h>
#import <unistd.h>

#ifndef VP_MEMORY_WARNING_TEST
__attribute__((constructor))
#endif
static void installMemoryWarning(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *name = [NSString stringWithFormat:@"com.vphone.memory.warning.%d", getpid()];
        NSString *reply = [name stringByAppendingString:@".reply"];
        int response, request;
        if (notify_register_check(reply.UTF8String, &response) != NOTIFY_STATUS_OK) return;
        if (notify_register_dispatch(name.UTF8String, &request, dispatch_get_main_queue(), ^(int token) {
            uint64_t stamp = 0;
            if (notify_get_state(token, &stamp) != NOTIFY_STATUS_OK || !stamp) return;
            // Do not deliver a stale warning after a blocked main thread resumes.
            static uint64_t last;
            if (stamp <= last || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - stamp > NSEC_PER_SEC) return;
            last = stamp;
            UIApplication *app = UIApplication.sharedApplication;
            if (!app || app.applicationState != UIApplicationStateActive) return;
            SEL warning = NSSelectorFromString(@"_performMemoryWarning");
            Method method = class_getInstanceMethod(app.class, warning);
            if (!method || strcmp(method_getTypeEncoding(method), "v16@0:8") != 0) return;
            void (*perform)(id, SEL) = (void *)[app methodForSelector:warning];
            perform(app, warning);
            if (notify_set_state(response, stamp) == NOTIFY_STATUS_OK) notify_post(reply.UTF8String);
        }) != NOTIFY_STATUS_OK) notify_cancel(response);
    });
}
