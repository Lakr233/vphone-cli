#import <Foundation/Foundation.h>
#import <assert.h>
#import <notify.h>
#import <time.h>

enum { UIApplicationStateActive, UIApplicationStateBackground };
@interface UIApplication : NSObject
@property(class, readonly) UIApplication *sharedApplication;
@property NSInteger applicationState;
@property NSInteger warnings;
@end
static UIApplication *app;
@implementation UIApplication
+ (UIApplication *)sharedApplication {
    return app;
}
@end

@interface IncompatibleApp : UIApplication
@end
@implementation IncompatibleApp
- (int)_performMemoryWarning {
    abort();
}
@end

@interface SupportedApp : UIApplication
@end
@implementation SupportedApp
- (void)_performMemoryWarning {
    assert(NSThread.isMainThread);
    self.warnings++;
}
@end

// Exercise the actual delivery callback without posting to system notifyd.
static uint64_t inputStamp, replyStamp;
static int posts;
static void (^deliver)(int);
static int registerRequest(const char *name, int *token, dispatch_queue_t queue, void (^callback)(int)) {
    assert(queue == dispatch_get_main_queue());
    *token = 1;
    deliver = callback;
    return 0;
}
#define VP_MEMORY_WARNING_TEST
#define notify_register_dispatch registerRequest
#define notify_register_check(name, token) (*(token) = 2, 0)
#define notify_cancel(token) ((void)(token))
#define notify_get_state(token, value) (*(value) = inputStamp, 0)
#define notify_set_state(token, value) (replyStamp = (value), 0)
#define notify_post(name) ((void)(name), posts++, 0)
#import "../MemoryWarning/VPhoneMemoryWarning.m"

int main(void) {
    @autoreleasepool {
        installMemoryWarning();
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
        while (!deliver && deadline.timeIntervalSinceNow > 0) {
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        assert(deliver);
        app = [SupportedApp new];
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        inputStamp = now - 2 * NSEC_PER_SEC;
        deliver(1);
        assert(!posts && !app.warnings);
        // Neither a missing selector nor an incompatible ABI may be called or acknowledged.
        inputStamp = now - 4;
        for (Class type in @[UIApplication.class, IncompatibleApp.class]) {
            app = [type new];
            inputStamp++;
            deliver(1);
            assert(!posts && !app.warnings);
        }
        app = [SupportedApp new];
        app.applicationState = UIApplicationStateBackground;
        inputStamp++;
        deliver(1);
        app.applicationState = UIApplicationStateActive;
        deliver(1);
        assert(!posts && !app.warnings);
        inputStamp++;
        deliver(1);
        deliver(1);
        assert(app.warnings == 1 && posts == 1 && replyStamp == inputStamp);
        puts("Memory warning delivery tests passed");
    }
}
