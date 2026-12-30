// Host proof harness for AVCaptureSession, AVCaptureInputPort, and
// AVCaptureVideoPreviewLayer lifecycle hooks in CamFixSessionGuards.m and
// CamFixPreviewLayers.m.
// Build/run:  make -C VPhoneGuestComponents test-camfix-session-lifecycle
//
// Links Foundation, CoreMedia, CoreGraphics, and QuartzCore without macOS
// AVFoundation so the stand-in AVFoundation classes below exercise the real
// hook implementations directly under ASan/UBSan.

#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdatomic.h>
#include "VCamCameraIndex.h"

#define CFX_HIDDEN __attribute__((visibility("hidden")))

@class AVCaptureSession;

CFX_HIDDEN void cfx_install_session_guards(void);
CFX_HIDDEN void cfx_install_input_diagnostics(void);
CFX_HIDDEN void cfx_install_session_state_lies(void);
CFX_HIDDEN void cfx_install_preview_layer_hooks(void);
CFX_HIDDEN BOOL cfx_session_is_vcam_running(AVCaptureSession *session);
CFX_HIDDEN BOOL cfx_has_vcam_sessions(void);
CFX_HIDDEN void cfxlog(NSString *fmt, ...);
CFX_HIDDEN int cfx_vcam_index_for_uid(NSString *uid);
CFX_HIDDEN int cfx_session_vcam_index(AVCaptureSession *session);
CFX_HIDDEN int cfx_session_vcam_count(AVCaptureSession *session);
CFX_HIDDEN BOOL cfx_session_is_for_vcam(AVCaptureSession *session);
CFX_HIDDEN int cfx_preview_layer_vcam_index(id layer);
CFX_HIDDEN void cfx_track_vcam_session(id __unsafe_unretained session);
CFX_HIDDEN void cfx_untrack_vcam_session(id __unsafe_unretained session);
CFX_HIDDEN void cfx_deliver_video_frames_once(void);
CFX_HIDDEN CMSampleBufferRef cfx_tap_fetch_fresh(void);
CFX_HIDDEN void cfx_tap_clear(void);
CFX_HIDDEN CGImageRef vcc_cgimage_from_pixel_buffer(CVPixelBufferRef pb);
CFX_HIDDEN double cfx_device_zoom_for_camera(int cam);
CFX_HIDDEN CGImageRef cfx_build_cgimage_from_shm(int cam);
CFX_HIDDEN BOOL cfx_shm_frame_size(int cam, uint32_t *w, uint32_t *h);
CFX_HIDDEN void cfx_install_pip_metrics_hook(void);
CFX_HIDDEN extern pthread_mutex_t cfx_pip_lock;

static int g_checks;
static int g_failures;

#define CHECK(cond, ...)                                                                       \
  do {                                                                                         \
    g_checks++;                                                                                \
    if (!(cond)) {                                                                             \
      g_failures++;                                                                            \
      fprintf(stderr, "FAIL line %d: ", __LINE__);                                             \
      fprintf(stderr, __VA_ARGS__);                                                            \
      fprintf(stderr, "\n");                                                                   \
    }                                                                                          \
  } while (0)

// MARK: - AVFoundation constant definitions (host test without AVFoundation.framework)

NSString *const AVMediaTypeVideo = @"vide";
NSNotificationName const AVCaptureSessionDidStartRunningNotification =
    @"AVCaptureSessionDidStartRunningNotification";
NSNotificationName const AVCaptureSessionDidStopRunningNotification =
    @"AVCaptureSessionDidStopRunningNotification";
NSNotificationName const AVCaptureInputPortFormatDescriptionDidChangeNotification =
    @"AVCaptureInputPortFormatDescriptionDidChangeNotification";
NSString *const AVLayerVideoGravityResizeAspect =
    @"AVLayerVideoGravityResizeAspect";
NSString *const AVLayerVideoGravityResizeAspectFill =
    @"AVLayerVideoGravityResizeAspectFill";
NSString *const AVLayerVideoGravityResize =
    @"AVLayerVideoGravityResize";

// MARK: - minimal CamFix stubs for units not under test

pthread_mutex_t cfx_pip_lock = PTHREAD_MUTEX_INITIALIZER;
static NSHashTable *g_tracked_sessions = nil;
static pthread_mutex_t g_tracked_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_deliver_ticks = 0;

void cfxlog(NSString *fmt, ...) {
  (void)fmt;
}

int cfx_vcam_index_for_uid(NSString *uid) {
  if ([uid isEqualToString:@"vphone:vcam:0"]) return VPHONE_VCAM_CAMERA_BACK;
  if ([uid isEqualToString:@"vphone:vcam:1"]) return VPHONE_VCAM_CAMERA_FRONT;
  return -1;
}

int cfx_session_vcam_index(AVCaptureSession *session) {
  Class devInputCls = NSClassFromString(@"AVCaptureDeviceInput");
  for (id inp in [(id)session valueForKey:@"inputs"]) {
    if (devInputCls && [inp isKindOfClass:devInputCls]) {
      int cam = cfx_vcam_index_for_uid([[inp valueForKey:@"device"] valueForKey:@"uniqueID"]);
      if (cam >= 0) return cam;
    }
  }
  return -1;
}

int cfx_session_vcam_count(AVCaptureSession *session) {
  int seen = 0, count = 0;
  Class devInputCls = NSClassFromString(@"AVCaptureDeviceInput");
  for (id inp in [(id)session valueForKey:@"inputs"]) {
    if (!devInputCls || ![inp isKindOfClass:devInputCls]) continue;
    int cam = cfx_vcam_index_for_uid([[inp valueForKey:@"device"] valueForKey:@"uniqueID"]);
    if (cam < 0 || (seen & (1 << cam))) continue;
    seen |= 1 << cam;
    count++;
  }
  return count;
}

BOOL cfx_session_is_for_vcam(AVCaptureSession *session) {
  return cfx_session_vcam_index(session) >= 0;
}

int cfx_preview_layer_vcam_index(id layer) {
  AVCaptureSession *session = [layer valueForKey:@"session"];
  return session ? cfx_session_vcam_index(session) : -1;
}

void cfx_track_vcam_session(id __unsafe_unretained session) {
  if (!session) return;
  pthread_mutex_lock(&g_tracked_lock);
  if (!g_tracked_sessions) g_tracked_sessions = [NSHashTable weakObjectsHashTable];
  [g_tracked_sessions addObject:session];
  pthread_mutex_unlock(&g_tracked_lock);
}

void cfx_untrack_vcam_session(id __unsafe_unretained session) {
  if (!session) return;
  pthread_mutex_lock(&g_tracked_lock);
  [g_tracked_sessions removeObject:session];
  pthread_mutex_unlock(&g_tracked_lock);
}

BOOL cfx_has_vcam_sessions(void) {
  pthread_mutex_lock(&g_tracked_lock);
  NSArray *all = g_tracked_sessions.allObjects ?: @[];
  pthread_mutex_unlock(&g_tracked_lock);
  for (AVCaptureSession *s in all) {
    if (cfx_session_is_vcam_running(s)) return YES;
  }
  return NO;
}

void cfx_deliver_video_frames_once(void) {
  atomic_fetch_add(&g_deliver_ticks, 1);
}

CMSampleBufferRef cfx_tap_fetch_fresh(void) {
  return NULL;
}

void cfx_tap_clear(void) {}

CGImageRef vcc_cgimage_from_pixel_buffer(CVPixelBufferRef pb) {
  (void)pb;
  return NULL;
}

double cfx_device_zoom_for_camera(int cam) {
  (void)cam;
  return 1.0;
}

CGImageRef cfx_build_cgimage_from_shm(int cam) {
  if (!vphone_vcam_index_valid(cam)) return NULL;
  uint32_t w = (cam == VPHONE_VCAM_CAMERA_FRONT) ? 24 : 16;
  uint32_t h = w;
  uint8_t *buf = calloc(w * h * 4, 1);
  if (!buf) return NULL;
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = CGBitmapContextCreate(
      buf, w, h, 8, w * 4, cs,
      (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst));
  CGImageRef img = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
  if (ctx) CGContextRelease(ctx);
  CGColorSpaceRelease(cs);
  free(buf);
  return img;
}

BOOL cfx_shm_frame_size(int cam, uint32_t *w, uint32_t *h) {
  if (!vphone_vcam_index_valid(cam)) return NO;
  *w = 1280;
  *h = 720;
  return YES;
}

void cfx_install_pip_metrics_hook(void) {}

// MARK: - stand-in AVFoundation classes

@interface HostDeviceFormat : NSObject
@property(nonatomic) CMVideoFormatDescriptionRef desc;
@end

@implementation HostDeviceFormat
- (instancetype)initWithWidth:(int32_t)w height:(int32_t)h {
  self = [super init];
  if (self) {
    CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kCVPixelFormatType_32BGRA, w, h,
                                   NULL, &_desc);
  }
  return self;
}
- (CMFormatDescriptionRef)formatDescription {
  return _desc;
}
- (void)dealloc {
  if (_desc) CFRelease(_desc);
}
@end

@interface HostCaptureDevice : NSObject
@property(nonatomic, copy) NSString *uniqueID;
@property(nonatomic, strong) HostDeviceFormat *activeFormat;
@end

@implementation HostCaptureDevice
@end

@interface AVCaptureInputPort : NSObject
@property(nonatomic, weak) id input;
@property(nonatomic, copy) NSString *mediaType;
@property(nonatomic) CMFormatDescriptionRef realFormatDescription;
@property(nonatomic) CMClockRef realClock;
@end

@implementation AVCaptureInputPort
- (CMFormatDescriptionRef)formatDescription {
  return _realFormatDescription;
}
- (CMClockRef)clock {
  return _realClock;
}
@end

@interface AVCaptureDeviceInput : NSObject
@property(nonatomic, strong) HostCaptureDevice *device;
@property(nonatomic, copy) NSArray<AVCaptureInputPort *> *ports;
- (instancetype)initWithDevice:(HostCaptureDevice *)device error:(NSError **)err;
@end

@implementation AVCaptureDeviceInput
- (instancetype)initWithDevice:(HostCaptureDevice *)device error:(NSError **)err {
  (void)err;
  self = [super init];
  if (self) {
    _device = device;
    AVCaptureInputPort *port = [[AVCaptureInputPort alloc] init];
    port.input = self;
    port.mediaType = AVMediaTypeVideo;
    _ports = @[ port ];
  }
  return self;
}
@end

@interface AVCaptureSession : NSObject {
  NSMutableArray *_inputs;
  NSMutableArray *_outputs;
  BOOL _realRunning;
  BOOL _realInterrupted;
  BOOL _beingConfigured;
}
@property(nonatomic) int origStartCalls;
@property(nonatomic) int origStopCalls;
@property(nonatomic) int origSetRunningCalls;
@property(nonatomic) BOOL origSetRunningShouldFail;
@property(nonatomic) CMClockRef realSyncClock;
- (NSArray *)inputs;
- (NSArray *)outputs;
- (BOOL)isBeingConfigured;
- (void)setBeingConfigured:(BOOL)flag;
- (BOOL)canAddInput:(id)input;
- (void)addInput:(id)input;
- (void)addInputWithNoConnections:(id)input;
- (void)removeInput:(id)input;
- (BOOL)isRunning;
- (BOOL)isInterrupted;
- (void)_setRunning:(BOOL)running;
- (void)_setInterrupted:(BOOL)interrupted withReason:(long)reason interruptor:(id)interruptor;
- (void)startRunning;
- (void)stopRunning;
- (CMClockRef)synchronizationClock;
- (CMClockRef)masterClock;
@end

@implementation AVCaptureSession
+ (BOOL)automaticallyNotifiesObserversOfRunning {
  return NO;
}
- (instancetype)init {
  self = [super init];
  if (self) {
    _inputs = [NSMutableArray array];
    _outputs = [NSMutableArray array];
  }
  return self;
}
- (void)dealloc {
  // Mirrors real AVCaptureSession -dealloc querying -isRunning during teardown.
  (void)[self isRunning];
}
- (NSArray *)inputs { return [_inputs copy]; }
- (NSArray *)outputs { return [_outputs copy]; }
- (BOOL)isBeingConfigured { return _beingConfigured; }
- (void)setBeingConfigured:(BOOL)flag { _beingConfigured = flag; }
- (BOOL)canAddInput:(id)input { return input != nil; }
- (void)addInput:(id)input {
  if (input) [_inputs addObject:input];
  (void)[self isRunning];
}
- (void)addInputWithNoConnections:(id)input {
  if (input) [_inputs addObject:input];
  (void)[self isRunning];
}
- (void)removeInput:(id)input {
  if (input) [_inputs removeObject:input];
  (void)[self isRunning];
}
- (BOOL)isRunning { return _realRunning; }
- (BOOL)isInterrupted { return _realInterrupted; }
- (void)_setRunning:(BOOL)running {
  _origSetRunningCalls++;
  if (_realRunning == running) return;
  [self willChangeValueForKey:@"running"];
  _realRunning = running;
  if (running && _origSetRunningShouldFail) {
    _realRunning = NO;
    [self didChangeValueForKey:@"running"];
    return;
  }
  [[NSNotificationCenter defaultCenter]
      postNotificationName:running ? AVCaptureSessionDidStartRunningNotification
                                   : AVCaptureSessionDidStopRunningNotification
                    object:self];
  [self didChangeValueForKey:@"running"];
}
- (void)_setInterrupted:(BOOL)interrupted withReason:(long)reason interruptor:(id)interruptor {
  (void)reason;
  (void)interruptor;
  _realInterrupted = interrupted;
}
- (void)startRunning {
  _origStartCalls++;
  if (_beingConfigured) {
    @throw [NSException exceptionWithName:NSGenericException
                                   reason:@"startRunning between begin/commitConfiguration"
                                 userInfo:nil];
  }
  // Mirrors Apple's -[AVCaptureSession startRunning] calling [self isRunning]
  // and returning immediately when already YES.
  if ([self isRunning]) return;
  [self _setRunning:YES];
}
- (void)stopRunning {
  _origStopCalls++;
  if (_beingConfigured) {
    @throw [NSException exceptionWithName:NSGenericException
                                   reason:@"stopRunning between begin/commitConfiguration"
                                 userInfo:nil];
  }
  if (![self isRunning]) return;
  [self _setRunning:NO];
}
- (CMClockRef)synchronizationClock { return _realSyncClock; }
- (CMClockRef)masterClock { return _realSyncClock; }
@end

@interface AVCaptureVideoPreviewLayer : CALayer {
  AVCaptureSession *_session;
  BOOL _realPreviewing;
}
@property(nonatomic, strong) AVCaptureSession *session;
@property(nonatomic, copy) NSString *videoGravity;
- (instancetype)initWithSession:(AVCaptureSession *)session;
- (instancetype)_initWithSession:(AVCaptureSession *)session makeConnection:(BOOL)makeConnection;
- (void)setSessionWithNoConnection:(AVCaptureSession *)session;
- (BOOL)isPreviewing;
@end

@implementation AVCaptureVideoPreviewLayer
+ (BOOL)automaticallyNotifiesObserversOfPreviewing {
  return NO;
}
- (instancetype)init {
  self = [super init];
  if (self) {
    _videoGravity = AVLayerVideoGravityResizeAspect;
  }
  return self;
}
- (instancetype)initWithSession:(AVCaptureSession *)session {
  return [self _initWithSession:session makeConnection:YES];
}
- (instancetype)_initWithSession:(AVCaptureSession *)session makeConnection:(BOOL)makeConnection {
  self = [self init];
  if (self) {
    if (makeConnection) [self setSession:session];
    else [self setSessionWithNoConnection:session];
  }
  return self;
}
- (AVCaptureSession *)session { return _session; }
- (void)setSession:(AVCaptureSession *)session { _session = session; }
- (void)setSessionWithNoConnection:(AVCaptureSession *)session { _session = session; }
- (BOOL)isPreviewing { return _realPreviewing; }
@end

// MARK: - KVO recorder

@interface HostKVORecorder : NSObject
@property(nonatomic, strong) NSMutableArray<NSNumber *> *values;
@end

@implementation HostKVORecorder
- (instancetype)init {
  self = [super init];
  if (self) _values = [NSMutableArray array];
  return self;
}
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
  (void)keyPath;
  (void)object;
  (void)context;
  NSNumber *val = change[NSKeyValueChangeNewKey];
  if ([val isKindOfClass:[NSNumber class]]) [_values addObject:val];
}
@end

static void run_loop_until(double maxSeconds, BOOL (^condition)(void)) {
  CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + maxSeconds;
  while (CFAbsoluteTimeGetCurrent() < deadline) {
    if (condition && condition()) return;
    [[NSRunLoop currentRunLoop]
        runMode:NSDefaultRunLoopMode
     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
}

static HostCaptureDevice *make_device(NSString *uid) {
  HostCaptureDevice *dev = [[HostCaptureDevice alloc] init];
  dev.uniqueID = uid;
  dev.activeFormat = [[HostDeviceFormat alloc] initWithWidth:1280 height:720];
  return dev;
}

int main(void) {
  @autoreleasepool {
    cfx_install_session_guards();
    cfx_install_input_diagnostics();
    cfx_install_session_state_lies();
    cfx_install_preview_layer_hooks();

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    // 1. Unstarted vcam session reports isRunning == NO, fires no premature
    // notifications, and cleanly deallocates after reading isRunning.
    __block int startNotes = 0;
    __block int stopNotes = 0;
    __block int formatNotes = 0;
    __block BOOL runningDuringStartNote = NO;
    __block BOOL runningDuringStopNote = YES;

    id startObs = [nc addObserverForName:AVCaptureSessionDidStartRunningNotification
                                  object:nil
                                   queue:nil
                              usingBlock:^(NSNotification *note) {
                                startNotes++;
                                runningDuringStartNote = [(AVCaptureSession *)note.object isRunning];
                              }];
    id stopObs = [nc addObserverForName:AVCaptureSessionDidStopRunningNotification
                                 object:nil
                                  queue:nil
                             usingBlock:^(NSNotification *note) {
                               stopNotes++;
                               runningDuringStopNote = [(AVCaptureSession *)note.object isRunning];
                             }];
    id fmtObs = [nc addObserverForName:AVCaptureInputPortFormatDescriptionDidChangeNotification
                                object:nil
                                 queue:nil
                            usingBlock:^(__unused NSNotification *note) {
                              formatNotes++;
                            }];

    @autoreleasepool {
      AVCaptureSession *ephemeral = [[AVCaptureSession alloc] init];
      AVCaptureDeviceInput *inp = [[AVCaptureDeviceInput alloc]
          initWithDevice:make_device(@"vphone:vcam:1") error:NULL];
      [ephemeral addInput:inp];
      CHECK(![ephemeral isRunning], "unstarted vcam session reported isRunning=YES");
      CHECK(startNotes == 0, "unstarted vcam session posted start notification");
      CHECK(!cfx_has_vcam_sessions(), "unstarted vcam session was tracked as active");
    }

    // 2. Full lifecycle: preview layer attached BEFORE addInput:, then addInput:,
    // startRunning, daemon guards, stopRunning, and restart.
    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    session.origSetRunningShouldFail = YES;  // simulate missing daemon graph

    AVCaptureVideoPreviewLayer *previewLayer =
        [[AVCaptureVideoPreviewLayer alloc] initWithSession:session];
    previewLayer.videoGravity = AVLayerVideoGravityResizeAspect;

    AVCaptureVideoPreviewLayer *noConnLayer = [[AVCaptureVideoPreviewLayer alloc] init];
    noConnLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    [noConnLayer setSessionWithNoConnection:session];

    HostCaptureDevice *frontDev = make_device(@"vphone:vcam:1");
    AVCaptureDeviceInput *frontInput =
        [[AVCaptureDeviceInput alloc] initWithDevice:frontDev error:NULL];
    AVCaptureInputPort *videoPort = frontInput.ports.firstObject;
    [session addInput:frontInput];

    CHECK(![session isRunning], "session running before startRunning");
    CHECK(![previewLayer isPreviewing], "previewLayer previewing before startRunning");
    CHECK(![noConnLayer isPreviewing], "noConnLayer previewing before startRunning");
    CHECK(startNotes == 0, "premature start notification during addInput");

    // 3. startRunning/stopRunning while isBeingConfigured raises NSGenericException
    // without mutating running state.
    [session setBeingConfigured:YES];
    BOOL threwStart = NO;
    @try {
      [session startRunning];
    } @catch (NSException *e) {
      threwStart = [e.name isEqualToString:NSGenericException];
    }
    CHECK(threwStart, "startRunning while configuring did not throw");
    CHECK(![session isRunning], "failed startRunning mutated running state");
    [session setBeingConfigured:NO];

    HostKVORecorder *runKVO = [[HostKVORecorder alloc] init];
    [session addObserver:runKVO
              forKeyPath:@"running"
                 options:NSKeyValueObservingOptionNew
                 context:NULL];

    HostKVORecorder *pvKVO = [[HostKVORecorder alloc] init];
    [previewLayer addObserver:pvKVO
                   forKeyPath:@"previewing"
                      options:NSKeyValueObservingOptionNew
                      context:NULL];

    __block int pvStartNotes = 0;
    id pvObs = [nc addObserverForName:@"AVCaptureVideoPreviewLayerDidStartRunningNotification"
                               object:previewLayer
                                queue:nil
                           usingBlock:^(__unused NSNotification *note) {
                             pvStartNotes++;
                           }];

    // Start running: must fire KVO, notifications, clocks, and port formatDescription.
    [session startRunning];
    CHECK([session isRunning], "session not running after startRunning");
    CHECK(session.origSetRunningCalls == 0,
          "startRunning entered daemon _setRunning:YES (%d)", session.origSetRunningCalls);
    CHECK(startNotes == 1 && runningDuringStartNote,
          "start notification count=%d running=%d", startNotes, runningDuringStartNote);
    CHECK(formatNotes == 1, "port format notification count=%d", formatNotes);
    CHECK(runKVO.values.count == 1 && runKVO.values.firstObject.boolValue,
          "running KVO on start: %s", runKVO.values.description.UTF8String);
    CHECK([session synchronizationClock] == CMClockGetHostTimeClock(),
          "synchronizationClock not host clock");
    CHECK([session masterClock] == CMClockGetHostTimeClock(),
          "masterClock not host clock");
    CHECK([videoPort clock] == CMClockGetHostTimeClock(),
          "port.clock not host clock");
    CHECK([videoPort formatDescription] == [frontDev.activeFormat formatDescription],
          "port.formatDescription did not fall back to activeFormat");

    // 4. Daemon _setRunning:NO and _setInterrupted:YES are suppressed while running.
    [session _setRunning:NO];
    [session _setInterrupted:YES withReason:3 interruptor:nil];
    CHECK([session isRunning], "daemon _setRunning:NO stopped vcam session");
    CHECK(![session isInterrupted], "daemon _setInterrupted:YES interrupted vcam session");

    // 5. Preview pump paints both layers (including pre-input & setSessionWithNoConnection),
    // maps videoGravity, sets isPreviewing=YES with KVO, and posts preview-start notification.
    run_loop_until(1.0, ^BOOL {
      return [previewLayer isPreviewing] && [noConnLayer isPreviewing] && pvStartNotes >= 1;
    });
    CHECK([previewLayer isPreviewing], "previewLayer never became previewing");
    CHECK([noConnLayer isPreviewing], "noConnLayer never became previewing");
    CHECK(previewLayer.contents != nil, "previewLayer.contents remained nil");
    CHECK(noConnLayer.contents != nil, "noConnLayer.contents remained nil");
    CHECK([previewLayer.contentsGravity isEqualToString:kCAGravityResizeAspect],
          "previewLayer gravity=%s", previewLayer.contentsGravity.UTF8String);
    CHECK([noConnLayer.contentsGravity isEqualToString:kCAGravityResizeAspectFill],
          "noConnLayer gravity=%s", noConnLayer.contentsGravity.UTF8String);
    CHECK(pvStartNotes == 1, "preview start notification count=%d", pvStartNotes);
    CHECK(pvKVO.values.count == 1 && pvKVO.values.firstObject.boolValue,
          "previewing KVO on start: %s", pvKVO.values.description.UTF8String);

    // 6. stopRunning while configuring throws without mutating running state.
    [session setBeingConfigured:YES];
    BOOL threwStop = NO;
    @try {
      [session stopRunning];
    } @catch (NSException *e) {
      threwStop = [e.name isEqualToString:NSGenericException];
    }
    CHECK(threwStop, "stopRunning while configuring did not throw");
    CHECK([session isRunning], "failed stopRunning cleared running state");
    [session setBeingConfigured:NO];

    // 7. stopRunning transitions running YES->NO, previewing YES->NO, posts stop notification,
    // and restarting fires both KVO and notifications again.
    [session stopRunning];
    CHECK(![session isRunning], "session still running after stopRunning");
    CHECK(stopNotes == 1 && !runningDuringStopNote,
          "stop notification count=%d running=%d", stopNotes, runningDuringStopNote);
    CHECK(runKVO.values.count == 2 && !runKVO.values.lastObject.boolValue,
          "running KVO on stop: %s", runKVO.values.description.UTF8String);
    CHECK(![previewLayer isPreviewing], "previewLayer still previewing after stopRunning");
    CHECK(![noConnLayer isPreviewing], "noConnLayer still previewing after stopRunning");
    CHECK(pvKVO.values.count == 2 && !pvKVO.values.lastObject.boolValue,
          "previewing KVO on stop: %s", pvKVO.values.description.UTF8String);

    [session startRunning];
    CHECK([session isRunning], "session not running after restart");
    CHECK(startNotes == 2, "restart did not post start notification (%d)", startNotes);
    CHECK(runKVO.values.count == 3 && runKVO.values.lastObject.boolValue,
          "running KVO on restart: %s", runKVO.values.description.UTF8String);
    run_loop_until(1.0, ^BOOL {
      return [previewLayer isPreviewing] && pvStartNotes >= 2;
    });
    CHECK([previewLayer isPreviewing], "previewLayer did not resume previewing on restart");
    CHECK(pvStartNotes == 2, "restart preview start notification count=%d", pvStartNotes);
    CHECK(pvKVO.values.count == 3 && pvKVO.values.lastObject.boolValue,
          "previewing KVO on restart: %s", pvKVO.values.description.UTF8String);

    [session stopRunning];
    [session removeObserver:runKVO forKeyPath:@"running"];
    [previewLayer removeObserver:pvKVO forKeyPath:@"previewing"];
    [nc removeObserver:pvObs];

    // 8. Empty session started first, vcam input added afterwards.
    AVCaptureSession *lateInputSession = [[AVCaptureSession alloc] init];
    HostKVORecorder *lateKVO = [[HostKVORecorder alloc] init];
    [lateInputSession addObserver:lateKVO
                       forKeyPath:@"running"
                          options:NSKeyValueObservingOptionNew
                          context:NULL];
    int startNotesBeforeLate = startNotes;
    int stopNotesBeforeLate = stopNotes;
    [lateInputSession startRunning];
    CHECK([lateInputSession isRunning], "empty session did not start");
    CHECK(startNotes == startNotesBeforeLate + 1,
          "empty session start notifications=%d", startNotes - startNotesBeforeLate);
    AVCaptureDeviceInput *backInput = [[AVCaptureDeviceInput alloc]
        initWithDevice:make_device(@"vphone:vcam:0") error:NULL];
    [lateInputSession addInput:backInput];
    [lateInputSession _setRunning:NO];
    CHECK([lateInputSession isRunning],
          "session started before addInput did not suppress daemon _setRunning:NO");
    [lateInputSession stopRunning];
    CHECK(![lateInputSession isRunning], "late-input session did not stop");
    CHECK(stopNotes == stopNotesBeforeLate + 1 && !runningDuringStopNote,
          "late-input stop posted %d notifications (expected 1), running=%d",
          stopNotes - stopNotesBeforeLate, runningDuringStopNote);
    CHECK(lateKVO.values.count == 2 && lateKVO.values.firstObject.boolValue &&
              !lateKVO.values.lastObject.boolValue,
          "late-input running KVO imbalance: %s", lateKVO.values.description.UTF8String);
    [lateInputSession removeObserver:lateKVO forKeyPath:@"running"];

    // 9. Non-vcam session and layer pass through untouched.
    AVCaptureSession *realSession = [[AVCaptureSession alloc] init];
    AVCaptureDeviceInput *realInput = [[AVCaptureDeviceInput alloc]
        initWithDevice:make_device(@"host:real-camera") error:NULL];
    [realSession addInput:realInput];
    CHECK([realSession synchronizationClock] == NULL, "real session got synthetic clock");
    CHECK([realInput.ports.firstObject formatDescription] == NULL,
          "real port got synthetic formatDescription");
    [realSession startRunning];
    CHECK([realSession isRunning], "real session did not start via original");
    [realSession _setRunning:NO];
    CHECK(![realSession isRunning], "real session _setRunning:NO was suppressed");

    // 10. Switching cameras on a running session after the preview pump parks
    // must re-arm the pump and resume painting the new camera without duplicate
    // start/stop notifications or KVO transitions.
    AVCaptureSession *switchSession = [[AVCaptureSession alloc] init];
    switchSession.origSetRunningShouldFail = YES;
    AVCaptureVideoPreviewLayer *switchLayer =
        [[AVCaptureVideoPreviewLayer alloc] initWithSession:switchSession];
    AVCaptureDeviceInput *switchBack = [[AVCaptureDeviceInput alloc]
        initWithDevice:make_device(@"vphone:vcam:0") error:NULL];
    AVCaptureDeviceInput *switchFront = [[AVCaptureDeviceInput alloc]
        initWithDevice:make_device(@"vphone:vcam:1") error:NULL];
    HostKVORecorder *switchKVO = [[HostKVORecorder alloc] init];
    [switchSession addObserver:switchKVO
                    forKeyPath:@"running"
                       options:NSKeyValueObservingOptionNew
                       context:NULL];
    [switchSession addInput:switchBack];
    [switchSession startRunning];
    run_loop_until(1.0, ^BOOL {
      return [switchLayer isPreviewing] && switchLayer.contents != nil &&
             CGImageGetWidth((__bridge CGImageRef)switchLayer.contents) == 16;
    });
    CHECK(switchLayer.contents != nil &&
              CGImageGetWidth((__bridge CGImageRef)switchLayer.contents) == 16,
          "switchLayer did not paint back camera (16px)");

    int startBeforeSwitch = startNotes;
    int stopBeforeSwitch = stopNotes;
    int fmtBeforeSwitch = formatNotes;
    NSUInteger kvoBeforeSwitch = switchKVO.values.count;

    [switchSession removeInput:switchBack];
    CHECK([switchSession isRunning], "isRunning dropped to NO during removeInput");
    // Wait >3 ticks of the 30 Hz preview timer so it parks idle while no vcam
    // input is attached.
    run_loop_until(0.15, ^BOOL { return NO; });

    [switchSession addInput:switchFront];
    run_loop_until(1.0, ^BOOL {
      return switchLayer.contents != nil &&
             CGImageGetWidth((__bridge CGImageRef)switchLayer.contents) == 24;
    });
    CHECK(switchLayer.contents != nil &&
              CGImageGetWidth((__bridge CGImageRef)switchLayer.contents) == 24,
          "switchLayer did not resume painting front camera (24px) after pump parked");
    CHECK([switchLayer isPreviewing], "switchLayer lost previewing after camera switch");
    CHECK(startNotes == startBeforeSwitch && stopNotes == stopBeforeSwitch &&
              switchKVO.values.count == kvoBeforeSwitch,
          "camera switch emitted unexpected start/stop/KVO (%d/%d/%lu)",
          startNotes - startBeforeSwitch, stopNotes - stopBeforeSwitch,
          (unsigned long)(switchKVO.values.count - kvoBeforeSwitch));
    CHECK(formatNotes == fmtBeforeSwitch + 1,
          "camera switch format notification count=%d", formatNotes - fmtBeforeSwitch);

    // 11. Removing the input before stopRunning must still clear the running
    // flag, post stop KVO/notification, reset previewing, and allow clean reuse.
    int stopBeforeRemStop = stopNotes;
    NSUInteger kvoBeforeRemStop = switchKVO.values.count;
    [switchSession removeInput:switchFront];
    CHECK([switchSession isRunning], "isRunning dropped before stopRunning");
    [switchSession stopRunning];
    CHECK(![switchSession isRunning], "removeInput+stopRunning left session running");
    CHECK(![switchLayer isPreviewing], "removeInput+stopRunning left previewLayer previewing");
    CHECK(stopNotes == stopBeforeRemStop + 1 && !runningDuringStopNote,
          "removeInput+stopRunning stop notifications=%d running=%d",
          stopNotes - stopBeforeRemStop, runningDuringStopNote);
    CHECK(switchKVO.values.count == kvoBeforeRemStop + 1 &&
              !switchKVO.values.lastObject.boolValue,
          "removeInput+stopRunning missing running KVO NO: %s",
          switchKVO.values.description.UTF8String);

    // Reuse the stopped session: addInput must not report isRunning=YES early,
    // and a subsequent startRunning must fire KVO/notification and resume paint.
    int startBeforeReuse = startNotes;
    NSUInteger kvoBeforeReuse = switchKVO.values.count;
    [switchSession addInput:switchBack];
    CHECK(![switchSession isRunning], "reused session reported isRunning=YES before startRunning");
    CHECK(startNotes == startBeforeReuse, "reused session posted start during addInput");
    [switchSession startRunning];
    CHECK([switchSession isRunning], "reused session did not start");
    CHECK(startNotes == startBeforeReuse + 1,
          "reused session start notifications=%d", startNotes - startBeforeReuse);
    CHECK(switchKVO.values.count == kvoBeforeReuse + 1 &&
              switchKVO.values.lastObject.boolValue,
          "reused session missing running KVO YES: %s",
          switchKVO.values.description.UTF8String);
    run_loop_until(1.0, ^BOOL {
      return [switchLayer isPreviewing] && switchLayer.contents != nil &&
             CGImageGetWidth((__bridge CGImageRef)switchLayer.contents) == 16;
    });
    CHECK([switchLayer isPreviewing] &&
              CGImageGetWidth((__bridge CGImageRef)switchLayer.contents) == 16,
          "reused session did not resume painting back camera (16px)");
    [switchSession stopRunning];
    [switchSession removeObserver:switchKVO forKeyPath:@"running"];

    [nc removeObserver:startObs];
    [nc removeObserver:stopObs];
    [nc removeObserver:fmtObs];

    printf("CamFixSessionLifecycleTests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures ? 1 : 0;
  }
}
