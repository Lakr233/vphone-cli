// backboardd's half of the accelerometer library, against managers shaped like
// Apple's BKOrientationManager: turning events on and refreshing post the
// sample of a CoreMotion that knows no orientation. Every case runs in a
// process of its own, because a hook is installed once in a process.
#import "../Accelerometer/VPhoneOrientationSink.h"
#include <assert.h>
#include <mach-o/dyld.h>
#include <objc/runtime.h>
#include <spawn.h>
#include <stdio.h>
#include <sys/wait.h>

extern char **environ;

@interface TestSample : NSObject
@property (nonatomic) double accelerometerX, accelerometerY, accelerometerZ;
@end
@implementation TestSample
@end

@interface TestManager : NSObject {
  @public
    dispatch_queue_t _queue;
    BOOL enabled;
    NSInteger raw;
    NSUInteger samples, updates;
}
+ (instancetype)sharedInstance;
@end
@implementation TestManager
+ (instancetype)sharedInstance {
    static TestManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [[self alloc] init]; });
    return manager;
}
- (instancetype)init {
    if ((self = [super init]))
        _queue = dispatch_queue_create("test.orientation", DISPATCH_QUEUE_SERIAL);
    return self;
}
- (void)updateDeviceOrientation:(NSInteger)orientation changeSource:(NSInteger)source {
    assert(source == 1);
    dispatch_sync(_queue, ^{
        self->raw = orientation;
        self->updates++;
    });
}
- (void)takeCoreMotionSample {
    [NSThread sleepForTimeInterval:0.05]; // The wait for a coprocessor that never answers.
    raw = 0;
    samples++;
}
@end

@interface TestEventsManager : TestManager
@end
@implementation TestEventsManager
- (void)setOrientationEventsEnabled:(BOOL)on {
    dispatch_async(_queue, ^{
        if (self->enabled == on)
            return;
        self->enabled = on;
        if (on)
            [self takeCoreMotionSample];
        else
            self->raw = 0;
    });
}
- (void)refreshEffectiveDeviceOrientation {
    dispatch_async(_queue, ^{ [self takeCoreMotionSample]; });
}
@end

// The same selectors with other arguments.
@interface TestOtherSignatureManager : TestManager {
  @public
    NSInteger level, refreshed;
}
@end
@implementation TestOtherSignatureManager
- (void)setOrientationEventsEnabled:(NSInteger)value { level = value; }
- (NSInteger)refreshEffectiveDeviceOrientation { return ++refreshed; }
@end

// MARK: - Cases

static dispatch_queue_t statusQueue;

static id install(Class shape) {
    // Subclassed under Apple's name: the shapes keep their inherited methods.
    Class cls = objc_allocateClassPair(shape, "BKOrientationManager", 0);
    objc_registerClassPair(cls);
    statusQueue = dispatch_queue_create("test.status", DISPATCH_QUEUE_SERIAL);
    VPhoneOrientationSinkInstall(statusQueue, ^{});
    return [cls sharedInstance];
}

static void hold(double x, double y) {
    TestSample *sample = [TestSample new];
    sample.accelerometerX = x;
    sample.accelerometerY = y;
    dispatch_sync(statusQueue, ^{ VPhoneOrientationSinkPublish((id)sample); });
}

static NSInteger settled(TestManager *manager) {
    __block NSInteger raw;
    for (int pass = 0; pass < 3; pass++) {
        dispatch_sync(manager->_queue, ^{ raw = manager->raw; });
        dispatch_sync(statusQueue, ^{});
    }
    return raw;
}

static void testRestartKeepsTheHeldOrientation(void) {
    TestEventsManager *manager = install(TestEventsManager.class);
    [manager setOrientationEventsEnabled:YES];
    hold(-1, 0);
    assert(settled(manager) == 4);
    // SpringBoard ends and starts again.
    [manager setOrientationEventsEnabled:NO];
    assert(settled(manager) == 0);
    [manager setOrientationEventsEnabled:YES];
    assert(settled(manager) == 4 && manager->samples == 2);
}

static void testTurnedWhileEventsAreOff(void) {
    TestEventsManager *manager = install(TestEventsManager.class);
    [manager setOrientationEventsEnabled:YES];
    hold(-1, 0);
    [manager setOrientationEventsEnabled:NO];
    hold(1, 0);
    [manager setOrientationEventsEnabled:YES];
    assert(settled(manager) == 3);
}

static void testRefreshKeepsTheHeldOrientation(void) {
    TestEventsManager *manager = install(TestEventsManager.class);
    hold(-1, 0);
    [manager refreshEffectiveDeviceOrientation];
    assert(settled(manager) == 4 && manager->samples == 1);
}

static void testInstalledTwice(void) {
    TestEventsManager *manager = install(TestEventsManager.class);
    VPhoneOrientationSinkInstall(statusQueue, ^{});
    VPhoneOrientationSinkRetry();
    hold(-1, 0);
    [manager setOrientationEventsEnabled:YES];
    assert(settled(manager) == 4 && manager->samples == 1);
}

// The delivery waits for the manager's queue; its caller does not.
static void testCalledOnTheManagersQueue(void) {
    TestEventsManager *manager = install(TestEventsManager.class);
    hold(-1, 0);
    dispatch_sync(manager->_queue, ^{ [manager setOrientationEventsEnabled:YES]; });
    assert(settled(manager) == 4);
}

static void testAbsentMethods(void) {
    TestManager *manager = install(TestManager.class);
    hold(-1, 0);
    assert(settled(manager) == 4 && manager->updates == 1);
}

static void testOtherSignaturesAreLeftAlone(void) {
    TestOtherSignatureManager *manager = install(TestOtherSignatureManager.class);
    hold(-1, 0);
    [manager setOrientationEventsEnabled:1 << 20];
    assert(manager->level == 1 << 20 && [manager refreshEffectiveDeviceOrientation] == 1);
    assert(settled(manager) == 4 && manager->updates == 1);
}

static const struct {
    const char *name;
    void (*run)(void);
} cases[] = {
    {"restart keeps the held orientation", testRestartKeepsTheHeldOrientation},
    {"turned while events are off", testTurnedWhileEventsAreOff},
    {"refresh keeps the held orientation", testRefreshKeepsTheHeldOrientation},
    {"installed twice", testInstalledTwice},
    {"called on the manager's queue", testCalledOnTheManagersQueue},
    {"absent methods", testAbsentMethods},
    {"other signatures are left alone", testOtherSignaturesAreLeftAlone},
};

int main(int argc, char *argv[]) {
    if (argc == 2) {
        @autoreleasepool { cases[atoi(argv[1])].run(); }
        return 0;
    }
    int failures = 0;
    for (size_t index = 0; index < sizeof(cases) / sizeof(cases[0]); index++) {
        char number[8];
        snprintf(number, sizeof(number), "%zu", index);
        char *const arguments[] = {argv[0], number, NULL};
        pid_t child;
        int status = 0;
        assert(posix_spawn(&child, argv[0], NULL, NULL, arguments, environ) == 0);
        assert(waitpid(child, &status, 0) == child);
        const BOOL passed = WIFEXITED(status) && WEXITSTATUS(status) == 0;
        printf("%s %s\n", passed ? "PASS" : "FAIL", cases[index].name);
        fflush(stdout);
        failures += !passed;
    }
    return failures != 0;
}
