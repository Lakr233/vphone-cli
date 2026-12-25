// backboardd's half of the accelerometer library, against managers shaped like
// Apple's BKOrientationManager: turning events on and refreshing post what
// CoreMotion answers, and it knows no orientation. Every case runs in a
// process of its own, because a hook is installed once in a process.
#import "../Accelerometer/VPhoneOrientationSink.h"
#include <assert.h>
#include <mach-o/dyld.h>
#include <notify.h>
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

// MARK: - CoreMotion

static int answers;

@interface TestAnswer : NSObject
@property (nonatomic) int orientation;
@property (nonatomic) double timestamp;
@end
@implementation TestAnswer
@end

// Waits for a coprocessor that never answers, and then has no answer at all.
@interface TestCoreMotion : NSObject
@end
@implementation TestCoreMotion
- (id)deviceOrientationBlocking {
    [NSThread sleepForTimeInterval:0.05];
    answers++;
    return nil;
}
@end

@interface TestInheritedCoreMotion : TestCoreMotion
@end
@implementation TestInheritedCoreMotion
@end

@interface TestUnknownCoreMotion : NSObject
@end
@implementation TestUnknownCoreMotion
- (id)deviceOrientationBlocking {
    TestAnswer *answer = [TestAnswer new];
    answer.timestamp = 7;
    answers++;
    return answer;
}
@end

@interface TestKnownCoreMotion : NSObject
@end
@implementation TestKnownCoreMotion
- (id)deviceOrientationBlocking {
    TestAnswer *answer = [TestAnswer new];
    answer.orientation = 5;
    answers++;
    return answer;
}
@end

// The same selector with another meaning.
@interface TestOtherCoreMotion : NSObject
@end
@implementation TestOtherCoreMotion
- (double)deviceOrientationBlocking { return 0.5; }
@end

// MARK: - Managers

@interface TestManager : NSObject {
  @public
    dispatch_queue_t _queue;
    BOOL enabled;
    NSInteger raw;
    NSUInteger updates;
}
@end
@implementation TestManager
- (instancetype)init {
    if ((self = [super init]))
        _queue = dispatch_queue_create("test.orientation", DISPATCH_QUEUE_SERIAL);
    return self;
}
- (void)takeCoreMotionSample {
    raw = [(TestAnswer *)[(TestCoreMotion *)[NSClassFromString(@"CMDeviceOrientationManager") new] deviceOrientationBlocking] orientation];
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

static id install(Class shape, Class motion) {
    if (motion)
        named(motion, "CMDeviceOrientationManager");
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

static void restartKeepsTheHeldOrientation(Class shape, Class motion) {
    TestManager *manager = install(shape, motion);
    setEventsEnabled(manager, YES);
    hold(-1, 0);
    assert(settled(manager) == 4);
    // SpringBoard ends and starts again.
    setEventsEnabled(manager, NO);
    assert(settled(manager) == 0);
    setEventsEnabled(manager, YES);
    assert(settled(manager) == 4 && answers == 2);
    // The next turn arrives as before.
    hold(0, -1);
    assert(settled(manager) == 1);
}

static void testRestartOniOS26(void) { restartKeepsTheHeldOrientation(TestMatchedManager.class, TestCoreMotion.class); }
static void testRestartOniOS27(void) { restartKeepsTheHeldOrientation(TestSharedManager.class, TestCoreMotion.class); }
static void testUnknownAnswer(void) { restartKeepsTheHeldOrientation(TestMatchedManager.class, TestUnknownCoreMotion.class); }

static void testTurnedWhileEventsAreOff(void) {
    TestManager *manager = install(TestMatchedManager.class, TestCoreMotion.class);
    setEventsEnabled(manager, YES);
    hold(-1, 0);
    setEventsEnabled(manager, NO);
    hold(1, 0);
    setEventsEnabled(manager, YES);
    assert(settled(manager) == 3);
}

static void testRefreshKeepsTheHeldOrientation(void) {
    TestManager *manager = install(TestSharedManager.class, TestCoreMotion.class);
    hold(-1, 0);
    refresh(manager);
    assert(settled(manager) == 4 && answers == 1);
}

// SpringBoard starts to listen after an answer that already holds the direction.
// The next one changes nothing, and still has to reach it.
static void testLaterListenerIsTold(void) {
    TestManager *manager = install(TestSharedManager.class, TestCoreMotion.class);
    hold(-1, 0);
    refresh(manager);
    assert(settled(manager) == 4);
    int token;
    dispatch_semaphore_t told = dispatch_semaphore_create(0);
    __block NSInteger heard = -1;
    assert(notify_register_dispatch("com.apple.backboardd.rawOrientation", &token,
                                    dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(int unused) {
        dispatch_sync(manager->_queue, ^{ heard = manager->raw; });
        dispatch_semaphore_signal(told);
    }) == NOTIFY_STATUS_OK);
    setEventsEnabled(manager, YES);
    assert(dispatch_semaphore_wait(told, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
    assert(heard == 4);
}

static void testKnownAnswerStays(void) {
    TestManager *manager = install(TestMatchedManager.class, TestKnownCoreMotion.class);
    hold(-1, 0);
    refresh(manager);
    assert(settled(manager) == 5);
}

// A release may ask the answer for more than its orientation.
static void testOtherQuestions(void) {
    named(TestAnswer.class, "CMDeviceOrientation");
    install(TestMatchedManager.class, TestCoreMotion.class);
    hold(-1, 0);
    TestAnswer *answer = [(TestCoreMotion *)[NSClassFromString(@"CMDeviceOrientationManager") new] deviceOrientationBlocking];
    assert(answer.orientation == 4 && answer.timestamp == 0);
}

static void testOtherQuestionsToAnUnknownAnswer(void) {
    install(TestMatchedManager.class, TestUnknownCoreMotion.class);
    hold(-1, 0);
    TestAnswer *answer = [(TestCoreMotion *)[NSClassFromString(@"CMDeviceOrientationManager") new] deviceOrientationBlocking];
    assert(answer.orientation == 4 && answer.timestamp == 7);
}

static void testInstalledTwice(void) {
    TestManager *manager = install(TestMatchedManager.class, TestCoreMotion.class);
    VPhoneOrientationSinkInstall(statusQueue, ^{});
    VPhoneOrientationSinkRetry();
    hold(-1, 0);
    refresh(manager);
    assert(settled(manager) == 4 && answers == 1);
}

static void testCoreMotionLoadedLater(void) {
    TestManager *manager = install(TestMatchedManager.class, Nil);
    named(TestCoreMotion.class, "CMDeviceOrientationManager");
    VPhoneOrientationSinkRetry();
    hold(-1, 0);
    refresh(manager);
    assert(settled(manager) == 4);
}

// Only the class with Apple's name changes, not the one it inherits from.
static void testSuperclassIsLeftAlone(void) {
    TestManager *manager = install(TestMatchedManager.class, TestInheritedCoreMotion.class);
    hold(-1, 0);
    refresh(manager);
    assert(settled(manager) == 4 && [[TestCoreMotion new] deviceOrientationBlocking] == nil);
}

static void testAbsentCoreMotion(void) {
    TestManager *manager = install(TestMatchedManager.class, Nil);
    VPhoneOrientationSinkRetry();
    hold(-1, 0);
    assert(settled(manager) == 4 && manager->updates == 2);
}

static void testOtherSignatureIsLeftAlone(void) {
    install(TestMatchedManager.class, TestOtherCoreMotion.class);
    VPhoneOrientationSinkRetry();
    hold(-1, 0);
    assert([(TestOtherCoreMotion *)[NSClassFromString(@"CMDeviceOrientationManager") new] deviceOrientationBlocking] == 0.5);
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
    {"an answer without an orientation", testUnknownAnswer},
    {"turned while events are off", testTurnedWhileEventsAreOff},
    {"refresh keeps the held orientation", testRefreshKeepsTheHeldOrientation},
    {"a later listener is told", testLaterListenerIsTold},
    {"a known answer stays", testKnownAnswerStays},
    {"other questions", testOtherQuestions},
    {"other questions to an unknown answer", testOtherQuestionsToAnUnknownAnswer},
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
