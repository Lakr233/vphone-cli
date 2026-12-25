// backboardd's half of the accelerometer library, against managers shaped like
// Apple's BKOrientationManager: turning events on and refreshing post what
// CoreMotion answers, and it knows no orientation. Every case runs in a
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

// MARK: - CoreMotion's answers

@interface TestAnswer : NSObject
@property (nonatomic) int orientation;
@end
@implementation TestAnswer
@end

@interface TestLongAnswer : NSObject
@end
@implementation TestLongAnswer
- (NSInteger)orientation { return 0; }
@end

@interface TestInheritedAnswer : TestAnswer
@end
@implementation TestInheritedAnswer
@end

// The same selector with another meaning.
@interface TestObjectAnswer : NSObject
@end
@implementation TestObjectAnswer
- (id)orientation { return nil; }
@end

// MARK: - Managers

@interface TestManager : NSObject {
  @public
    dispatch_queue_t _queue;
    BOOL enabled;
    NSInteger raw;
    int known;
    NSUInteger samples, updates;
}
@end
@implementation TestManager
- (instancetype)init {
    if ((self = [super init]))
        _queue = dispatch_queue_create("test.orientation", DISPATCH_QUEUE_SERIAL);
    return self;
}
- (void)takeCoreMotionSample {
    [NSThread sleepForTimeInterval:0.05]; // The wait for a coprocessor that never answers.
    id answer = [NSClassFromString(@"CMDeviceOrientation") new];
    if (known)
        [(TestAnswer *)answer setOrientation:known];
    raw = [answer respondsToSelector:@selector(orientation)] ? [(TestAnswer *)answer orientation] : 0;
    samples++;
}
@end

// Apple's methods for this are direct calls on iOS 26, so a hook finds no
// selector for them.
static void setEventsEnabled(TestManager *manager, BOOL on) {
    dispatch_async(manager->_queue, ^{
        if (manager->enabled == on)
            return;
        manager->enabled = on;
        if (on)
            [manager takeCoreMotionSample];
        else
            manager->raw = 0;
    });
}
static void refresh(TestManager *manager) {
    dispatch_async(manager->_queue, ^{ [manager takeCoreMotionSample]; });
}

// iOS 27: a shared manager that takes an orientation.
@interface TestSharedManager : TestManager
+ (instancetype)sharedInstance;
@end
@implementation TestSharedManager
+ (instancetype)sharedInstance {
    static TestManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [[self alloc] init]; });
    return (id)manager;
}
- (void)updateDeviceOrientation:(NSInteger)orientation changeSource:(NSInteger)source {
    assert(source == 1);
    dispatch_sync(_queue, ^{
        self->raw = orientation;
        self->updates++;
    });
}
@end

// iOS 26: found when its accelerometer matches.
@interface TestMatchedManager : TestManager
@end
@implementation TestMatchedManager
- (void)matcher:(id)matcher servicesDidMatch:(id)services {
}
- (void)_queue_postUpdatedRawAccelerometerDeviceOrientation:(NSInteger)orientation {
    dispatch_assert_queue(_queue);
    raw = orientation;
    updates++;
}
@end

// MARK: - Cases

static dispatch_queue_t statusQueue;

static id named(Class shape, const char *name) {
    // Subclassed under Apple's name: the shapes keep their inherited methods.
    Class cls = objc_allocateClassPair(shape, name, 0);
    objc_registerClassPair(cls);
    return cls;
}

static id install(Class shape, Class answer) {
    if (answer)
        named(answer, "CMDeviceOrientation");
    Class cls = named(shape, "BKOrientationManager");
    statusQueue = dispatch_queue_create("test.status", DISPATCH_QUEUE_SERIAL);
    VPhoneOrientationSinkInstall(statusQueue, ^{});
    if ([cls respondsToSelector:@selector(sharedInstance)])
        return [cls sharedInstance];
    static TestMatchedManager *manager;
    manager = [cls new];
    [manager matcher:nil servicesDidMatch:nil];
    dispatch_sync(manager->_queue, ^{}); // The delivery at the match.
    return manager;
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

static void restartKeepsTheHeldOrientation(Class shape, Class answer) {
    TestManager *manager = install(shape, answer);
    setEventsEnabled(manager, YES);
    hold(-1, 0);
    assert(settled(manager) == 4);
    // SpringBoard ends and starts again.
    setEventsEnabled(manager, NO);
    assert(settled(manager) == 0);
    setEventsEnabled(manager, YES);
    assert(settled(manager) == 4 && manager->samples == 2);
    // The next turn arrives as before.
    hold(0, -1);
    assert(settled(manager) == 1);
}

static void testRestartOniOS26(void) { restartKeepsTheHeldOrientation(TestMatchedManager.class, TestAnswer.class); }
static void testRestartOniOS27(void) { restartKeepsTheHeldOrientation(TestSharedManager.class, TestAnswer.class); }
static void testLongAnswer(void) { restartKeepsTheHeldOrientation(TestMatchedManager.class, TestLongAnswer.class); }

static void testTurnedWhileEventsAreOff(void) {
    TestManager *manager = install(TestMatchedManager.class, TestAnswer.class);
    setEventsEnabled(manager, YES);
    hold(-1, 0);
    setEventsEnabled(manager, NO);
    hold(1, 0);
    setEventsEnabled(manager, YES);
    assert(settled(manager) == 3);
}

static void testRefreshKeepsTheHeldOrientation(void) {
    TestManager *manager = install(TestSharedManager.class, TestAnswer.class);
    hold(-1, 0);
    refresh(manager);
    assert(settled(manager) == 4 && manager->samples == 1);
}

static void testKnownAnswerStays(void) {
    TestManager *manager = install(TestMatchedManager.class, TestAnswer.class);
    hold(-1, 0);
    manager->known = 5;
    refresh(manager);
    assert(settled(manager) == 5);
}

static void testInstalledTwice(void) {
    TestManager *manager = install(TestMatchedManager.class, TestAnswer.class);
    VPhoneOrientationSinkInstall(statusQueue, ^{});
    VPhoneOrientationSinkRetry();
    hold(-1, 0);
    refresh(manager);
    assert(settled(manager) == 4 && manager->samples == 1);
}

static void testCoreMotionLoadedLater(void) {
    TestManager *manager = install(TestMatchedManager.class, Nil);
    named(TestAnswer.class, "CMDeviceOrientation");
    VPhoneOrientationSinkRetry();
    hold(-1, 0);
    refresh(manager);
    assert(settled(manager) == 4);
}

// Only the class with Apple's name changes, not the one it inherits from.
static void testSuperclassIsLeftAlone(void) {
    TestManager *manager = install(TestMatchedManager.class, TestInheritedAnswer.class);
    hold(-1, 0);
    refresh(manager);
    assert(settled(manager) == 4 && [TestAnswer new].orientation == 0);
}

static void testAbsentCoreMotion(void) {
    TestManager *manager = install(TestMatchedManager.class, Nil);
    VPhoneOrientationSinkRetry();
    hold(-1, 0);
    assert(settled(manager) == 4 && manager->updates == 2);
}

static void testOtherSignatureIsLeftAlone(void) {
    install(TestMatchedManager.class, TestObjectAnswer.class);
    VPhoneOrientationSinkRetry();
    hold(-1, 0);
    Class answer = NSClassFromString(@"CMDeviceOrientation");
    assert([(TestObjectAnswer *)[answer new] orientation] == nil);
}

static void testNoManager(void) {
    statusQueue = dispatch_queue_create("test.status", DISPATCH_QUEUE_SERIAL);
    VPhoneOrientationSinkInstall(statusQueue, ^{});
    VPhoneOrientationSinkRetry();
    hold(-1, 0);
    assert([VPhoneOrientationSinkStatus()[@"error"] length] > 0);
}

static const struct {
    const char *name;
    void (*run)(void);
} cases[] = {
    {"iOS 26: restart keeps the held orientation", testRestartOniOS26},
    {"iOS 27: restart keeps the held orientation", testRestartOniOS27},
    {"an answer of 64 bits", testLongAnswer},
    {"turned while events are off", testTurnedWhileEventsAreOff},
    {"refresh keeps the held orientation", testRefreshKeepsTheHeldOrientation},
    {"a known answer stays", testKnownAnswerStays},
    {"installed twice", testInstalledTwice},
    {"CoreMotion loaded later", testCoreMotionLoadedLater},
    {"the superclass is left alone", testSuperclassIsLeftAlone},
    {"absent CoreMotion", testAbsentCoreMotion},
    {"another signature is left alone", testOtherSignatureIsLeftAlone},
    {"no manager", testNoManager},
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
