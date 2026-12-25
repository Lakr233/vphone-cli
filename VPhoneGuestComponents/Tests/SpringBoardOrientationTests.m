// SpringBoard's half of the accelerometer library, against classes shaped like
// those of each generation. Every case runs in a process of its own: a hook is
// installed once in a process, and the classes of the generations share names.
#import "../Accelerometer/VPhoneOrientationSink.h"
#include <assert.h>
#include <mach-o/dyld.h>
#include <objc/runtime.h>
#include <spawn.h>
#include <stdio.h>
#include <sys/wait.h>

extern char **environ;

// What backboardd has, read by an instance that takes no delivery. The one
// SpringBoard uses answers 0 until its first delivery.
static NSInteger heldOrientation;

@interface TestAccelerometer : NSObject
@property (nonatomic) BOOL orientationEventsEnabled;
@property (nonatomic) BOOL isSpringBoards;
- (NSInteger)currentDeviceOrientation;
@end
@implementation TestAccelerometer
- (NSInteger)currentDeviceOrientation { return self.isSpringBoards ? 0 : heldOrientation; }
@end

@interface TestBacklightController : NSObject
@property (nonatomic) BOOL screenIsOn;
+ (instancetype)sharedInstanceIfExists;
@end
@implementation TestBacklightController
+ (instancetype)sharedInstanceIfExists {
    static TestBacklightController *controller;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ controller = [[self alloc] init]; });
    return controller;
}
@end

@protocol TestManager <NSObject>
- (void)setupDefaultPipelineForArbiter:(id)arbiter;
@end

// MARK: - The backlight gate generation

@interface TestGateManager : NSObject <TestManager> {
  @public
    BOOL _backlightIsOn;
    TestAccelerometer *_accelerometer;
    BOOL deferring;
    NSUInteger setups;
    NSInteger orientation;
    NSUInteger deliveries;
}
@end
@implementation TestGateManager
- (instancetype)init {
    if ((self = [super init])) {
        _accelerometer = [TestAccelerometer new];
        _accelerometer.isSpringBoards = YES;
        deferring = YES;
    }
    return self;
}
- (void)setupDefaultPipelineForArbiter:(id)arbiter {
    setups++;
    _backlightIsOn = NO;
    [self _updateOrientationEventsEnabledState];
    _backlightIsOn = [TestBacklightController sharedInstanceIfExists].screenIsOn;
}
- (void)_updateOrientationEventsEnabledState { _accelerometer.orientationEventsEnabled = _backlightIsOn; }
- (void)_updateOrientationInputsDeferralAnimated:(BOOL)animated { deferring = !_backlightIsOn; }
- (void)accelerometer:(id)accelerometer didChangeDeviceOrientation:(NSInteger)changed {
    assert(accelerometer == _accelerometer);
    orientation = changed;
    deliveries++;
}
- (void)backlightController:(id)controller willAnimateBacklightToFactor:(float)factor source:(NSInteger)source {
    _backlightIsOn = factor != 0;
    [self _updateOrientationEventsEnabledState];
}
@end

// The same class without one of the methods the hook calls.
@interface TestGateManagerWithoutUpdate : NSObject <TestManager> {
  @public
    BOOL _backlightIsOn;
    TestAccelerometer *_accelerometer;
    NSUInteger setups;
}
@end
@implementation TestGateManagerWithoutUpdate
- (void)setupDefaultPipelineForArbiter:(id)arbiter { setups++; }
- (void)_updateOrientationInputsDeferralAnimated:(BOOL)animated {}
@end

// MARK: - The pose provider generation

@interface SBFDevicePoseProvider : NSObject {
  @public
    TestAccelerometer *_accelerometer;
    NSInteger orientation;
    NSUInteger deliveries;
}
@end
@implementation SBFDevicePoseProvider
- (instancetype)init {
    if ((self = [super init])) {
        _accelerometer = [TestAccelerometer new];
        _accelerometer.isSpringBoards = YES;
        _accelerometer.orientationEventsEnabled = YES;
    }
    return self;
}
- (void)accelerometer:(id)accelerometer didChangeDeviceOrientation:(NSInteger)changed {
    assert(accelerometer == _accelerometer && NSThread.isMainThread);
    orientation = changed;
    deliveries++;
}
@end

@interface TestPoseManager : NSObject <TestManager> {
  @public
    SBFDevicePoseProvider *_devicePoseProvider;
    NSUInteger setups;
}
@end
@implementation TestPoseManager
- (instancetype)init {
    if ((self = [super init]))
        _devicePoseProvider = [SBFDevicePoseProvider new];
    return self;
}
- (void)setupDefaultPipelineForArbiter:(id)arbiter { setups++; }
@end

// A provider this library does not know.
@interface TestUnknownManager : NSObject <TestManager> {
  @public
    NSObject *_devicePoseProvider;
    NSUInteger setups;
}
@end
@implementation TestUnknownManager
- (void)setupDefaultPipelineForArbiter:(id)arbiter { setups++; }
@end

// Setup takes a number here, not an object.
@interface TestOtherSignatureManager : NSObject {
  @public
    SBFDevicePoseProvider *_devicePoseProvider;
    NSUInteger setups;
}
@end
@implementation TestOtherSignatureManager
- (void)setupDefaultPipelineForArbiter:(NSInteger)arbiter { setups += (NSUInteger)arbiter; }
@end

// MARK: - Cases

static id manager(Class shape) {
    if (!NSClassFromString(@"SBBacklightController"))
        objc_duplicateClass(TestBacklightController.class, "SBBacklightController", 0);
    Class cls = objc_duplicateClass(shape, "SBTraitsEmbeddedDisplayPipelineManager", 0);
    return [cls new];
}

static TestBacklightController *backlight(void) {
    return [NSClassFromString(@"SBBacklightController") sharedInstanceIfExists];
}

static void runMainQueue(void) {
    __block BOOL done = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ done = YES; });
    while (!done)
        [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}

static void testBacklightSeed(void) {
    TestGateManager *pipeline = manager(TestGateManager.class);
    backlight().screenIsOn = YES;
    [pipeline setupDefaultPipelineForArbiter:nil];
    assert(!pipeline->_accelerometer.orientationEventsEnabled); // Apple's order reproduces the fault.
    assert(VPhoneSpringBoardOrientationInstall());
    [pipeline setupDefaultPipelineForArbiter:nil];
    assert(pipeline->_accelerometer.orientationEventsEnabled && !pipeline->deferring && pipeline->setups == 2);
    backlight().screenIsOn = NO;
    [pipeline setupDefaultPipelineForArbiter:nil];
    assert(!pipeline->_accelerometer.orientationEventsEnabled && pipeline->deferring && pipeline->setups == 3);
}

static void testWakeDeliversTheHeldOrientation(void) {
    TestGateManager *pipeline = manager(TestGateManager.class);
    assert(VPhoneSpringBoardOrientationInstall());
    heldOrientation = 3;
    [pipeline backlightController:nil willAnimateBacklightToFactor:0 source:1];
    runMainQueue();
    assert(pipeline->deliveries == 0);
    [pipeline backlightController:nil willAnimateBacklightToFactor:1 source:1];
    runMainQueue();
    assert(pipeline->orientation == 3 && pipeline->deliveries == 1);
    heldOrientation = 0;
    [pipeline backlightController:nil willAnimateBacklightToFactor:1 source:1];
    runMainQueue();
    assert(pipeline->deliveries == 1);
}

// The library's constructor installs twice when the first time finds less than
// it needs.
static void testGateInstalledTwice(void) {
    TestGateManager *pipeline = manager(TestGateManager.class);
    backlight().screenIsOn = YES;
    assert(VPhoneSpringBoardOrientationInstall() && VPhoneSpringBoardOrientationInstall());
    [pipeline setupDefaultPipelineForArbiter:nil];
    assert(pipeline->setups == 1 && pipeline->_accelerometer.orientationEventsEnabled);
}

static void testMissingMethodIsNotCalled(void) {
    TestGateManagerWithoutUpdate *pipeline = manager(TestGateManagerWithoutUpdate.class);
    backlight().screenIsOn = YES;
    assert(!VPhoneSpringBoardOrientationInstall());
    VPhoneSpringBoardOrientationReport();
    [pipeline setupDefaultPipelineForArbiter:nil];
    assert(pipeline->setups == 1);
}

static void testPoseSeed(void) {
    TestPoseManager *pipeline = manager(TestPoseManager.class);
    heldOrientation = 4;
    assert(VPhoneSpringBoardOrientationInstall());
    [pipeline setupDefaultPipelineForArbiter:nil];
    assert(pipeline->setups == 1 && pipeline->_devicePoseProvider->deliveries == 0);
    runMainQueue();
    assert(pipeline->_devicePoseProvider->orientation == 4 && pipeline->_devicePoseProvider->deliveries == 1);
}

static void testPoseInstalledTwice(void) {
    TestPoseManager *pipeline = manager(TestPoseManager.class);
    heldOrientation = 2;
    assert(VPhoneSpringBoardOrientationInstall() && VPhoneSpringBoardOrientationInstall());
    [pipeline setupDefaultPipelineForArbiter:nil];
    runMainQueue();
    assert(pipeline->setups == 1 && pipeline->_devicePoseProvider->deliveries == 1);
}

static void testPoseWithoutAnswer(void) {
    TestPoseManager *pipeline = manager(TestPoseManager.class);
    assert(VPhoneSpringBoardOrientationInstall());
    for (NSNumber *held in @[@0, @5, @-1]) {
        heldOrientation = held.integerValue;
        [pipeline setupDefaultPipelineForArbiter:nil];
        runMainQueue();
        assert(pipeline->_devicePoseProvider->deliveries == 0);
    }
}

// A foldable takes its orientation from CoreMotion's pose and leaves the
// accelerometer's events off.
static void testFoldablePoseIsLeftAlone(void) {
    TestPoseManager *pipeline = manager(TestPoseManager.class);
    pipeline->_devicePoseProvider->_accelerometer.orientationEventsEnabled = NO;
    heldOrientation = 4;
    assert(VPhoneSpringBoardOrientationInstall());
    [pipeline setupDefaultPipelineForArbiter:nil];
    runMainQueue();
    assert(pipeline->_devicePoseProvider->deliveries == 0);
}

static void testPoseManagerWithoutProvider(void) {
    TestPoseManager *pipeline = manager(TestPoseManager.class);
    pipeline->_devicePoseProvider = nil;
    assert(VPhoneSpringBoardOrientationInstall());
    [pipeline setupDefaultPipelineForArbiter:nil];
    runMainQueue();
    assert(pipeline->setups == 1);
}

static void testUnknownGenerationIsLeftAlone(void) {
    TestUnknownManager *pipeline = manager(TestUnknownManager.class);
    Method setup = class_getInstanceMethod(object_getClass(pipeline), @selector(setupDefaultPipelineForArbiter:));
    const IMP before = method_getImplementation(setup);
    assert(!VPhoneSpringBoardOrientationInstall() && !VPhoneSpringBoardOrientationInstall());
    VPhoneSpringBoardOrientationReport();
    assert(method_getImplementation(setup) == before);
    [pipeline setupDefaultPipelineForArbiter:nil];
    assert(pipeline->setups == 1);
}

static void testOtherSignatureIsLeftAlone(void) {
    TestOtherSignatureManager *pipeline = manager(TestOtherSignatureManager.class);
    assert(!VPhoneSpringBoardOrientationInstall());
    [pipeline setupDefaultPipelineForArbiter:7];
    assert(pipeline->setups == 7);
}

static void testNoSpringBoard(void) {
    assert(!VPhoneSpringBoardOrientationInstall());
    VPhoneSpringBoardOrientationReport();
}

static const struct {
    const char *name;
    void (*run)(void);
} cases[] = {
    {"backlight seed", testBacklightSeed},
    {"wake delivers the held orientation", testWakeDeliversTheHeldOrientation},
    {"gate installed twice", testGateInstalledTwice},
    {"missing method is not called", testMissingMethodIsNotCalled},
    {"pose seed", testPoseSeed},
    {"pose installed twice", testPoseInstalledTwice},
    {"pose without an answer", testPoseWithoutAnswer},
    {"foldable's pose is left alone", testFoldablePoseIsLeftAlone},
    {"pose manager without a provider", testPoseManagerWithoutProvider},
    {"unknown generation is left alone", testUnknownGenerationIsLeftAlone},
    {"other signature is left alone", testOtherSignatureIsLeftAlone},
    {"no SpringBoard", testNoSpringBoard},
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
