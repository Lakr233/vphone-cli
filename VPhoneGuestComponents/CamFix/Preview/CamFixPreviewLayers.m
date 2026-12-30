// AVCaptureVideoPreviewLayer.contents pump and the layer discovery that
// feeds it.

#import "CamFixPrivate.h"
#import <QuartzCore/QuartzCore.h>

// MARK: - AVCaptureVideoPreviewLayer.contents pump
//
// AVCaptureVideoPreviewLayer is a CALayer subclass that normally displays
// the camera's preview via internal IOSurface plumbing fed by the daemon.
// For our virtual camera, no daemon-side preview pipeline is built, so the
// layer stays black.
//
// Workaround: capture each AVCaptureVideoPreviewLayer instance bound to
// our virtual camera, and pump CGImage frames into its `contents` property
// at 30 Hz from a background timer. CALayer rendering picks the image up
// without needing the underlying AVF preview infrastructure.

// Weak. Written from the layer hooks (any thread) and the main-queue scan,
// read from the preview queue and the graph's render thread, so every
// access holds the lock.
static NSHashTable *cfx_preview_layers = nil;
static pthread_mutex_t cfx_preview_layers_lock = PTHREAD_MUTEX_INITIALIZER;
// Camera shows Dual Capture PiP only after the front preview layer posts
// AVCaptureVideoPreviewLayerDidStartRunningNotification. The native preview
// pipeline never starts for the virtual camera, so the pump posts it.
static NSHashTable *cfx_preview_started_layers = nil;
static BOOL cfx_preview_posted_multicam = NO;
static pthread_mutex_t cfx_timer_state_lock = PTHREAD_MUTEX_INITIALIZER;
static dispatch_source_t cfx_preview_timer = NULL;
static dispatch_source_t cfx_scan_timer = NULL;
static BOOL cfx_preview_timer_armed = NO;
static BOOL cfx_scan_timer_armed = NO;
static BOOL cfx_app_in_background = NO;
static uint64_t cfx_timer_arm_gen = 0;
static IMP cfx_orig_pv_initWithSession = NULL;
static IMP cfx_orig_pv_initWithSessionMakeConnection = NULL;
static IMP cfx_orig_pv_setSession = NULL;
static IMP cfx_orig_pv_setSessionNoConn = NULL;
static IMP cfx_orig_pv_isPreviewing = NULL;
static const char kCFXLayerPreviewingKey = 0;

static void cfx_park_timers_if_backgrounded(void);
static void cfx_observe_app_lifecycle_once(void);

BOOL cfx_preview_layer_is_previewing(id layer) {
  if (!layer) return NO;
  if (![objc_getAssociatedObject(layer, &kCFXLayerPreviewingKey) boolValue]) return NO;
  AVCaptureSession *session = nil;
  @try { session = [layer valueForKey:@"session"]; } @catch (NSException *e) {}
  return session && cfx_session_is_vcam_running(session);
}

static void cfx_set_layer_previewing_on_main(id layer, BOOL previewing) {
  if (!layer) return;
  BOOL current = [objc_getAssociatedObject(layer, &kCFXLayerPreviewingKey) boolValue];
  if (current == previewing) return;
  [layer willChangeValueForKey:@"previewing"];
  objc_setAssociatedObject(layer, &kCFXLayerPreviewingKey,
                           previewing ? @YES : nil,
                           OBJC_ASSOCIATION_RETAIN);
  [layer didChangeValueForKey:@"previewing"];
}

static void cfx_reset_layer_previewing(id layer) {
  if (!layer) return;
  void (^reset)(void) = ^{
    [cfx_preview_started_layers removeObject:layer];
    cfx_set_layer_previewing_on_main(layer, NO);
  };
  if ([NSThread isMainThread]) {
    reset();
  } else {
    dispatch_async(dispatch_get_main_queue(), reset);
  }
}

void cfx_preview_note_session_stopped(AVCaptureSession *session) {
  if (!session) return;
  void (^stopOnMain)(BOOL checkStopped) = ^(BOOL checkStopped) {
    if (checkStopped && cfx_session_is_vcam_running(session)) return;
    pthread_mutex_lock(&cfx_preview_layers_lock);
    NSArray *all = cfx_preview_layers.allObjects ?: @[];
    pthread_mutex_unlock(&cfx_preview_layers_lock);
    for (AVCaptureVideoPreviewLayer *layer in all) {
      AVCaptureSession *layerSession = nil;
      @try { layerSession = layer.session; } @catch (NSException *e) {}
      if (layerSession == session) {
        [cfx_preview_started_layers removeObject:layer];
        cfx_set_layer_previewing_on_main(layer, NO);
      }
    }
  };
  if ([NSThread isMainThread]) {
    stopOnMain(NO);
  } else {
    dispatch_async(dispatch_get_main_queue(), ^{
      stopOnMain(YES);
    });
  }
}

static CALayerContentsGravity cfx_ca_gravity_for_preview_layer(AVCaptureVideoPreviewLayer *layer) {
  NSString *vg = nil;
  @try { vg = layer.videoGravity; } @catch (NSException *e) {}
  if ([vg isEqualToString:AVLayerVideoGravityResizeAspect]) return kCAGravityResizeAspect;
  if ([vg isEqualToString:AVLayerVideoGravityResize]) return kCAGravityResize;
  return kCAGravityResizeAspectFill;
}

// Adds the layers and returns how many were new.
static NSUInteger cfx_preview_add_layers(NSArray *layers) {
  pthread_mutex_lock(&cfx_preview_layers_lock);
  if (!cfx_preview_layers) cfx_preview_layers = [NSHashTable weakObjectsHashTable];
  NSUInteger before = cfx_preview_layers.allObjects.count;
  for (id layer in layers) [cfx_preview_layers addObject:layer];
  NSUInteger added = cfx_preview_layers.allObjects.count - before;
  pthread_mutex_unlock(&cfx_preview_layers_lock);
  return added;
}

static void cfx_preview_remove_layer(id layer) {
  if (!layer) return;
  pthread_mutex_lock(&cfx_preview_layers_lock);
  [cfx_preview_layers removeObject:layer];
  pthread_mutex_unlock(&cfx_preview_layers_lock);
}

static NSArray *cfx_preview_layers_snapshot(void) {
  pthread_mutex_lock(&cfx_preview_layers_lock);
  NSArray *all = cfx_preview_layers.allObjects ?: @[];
  pthread_mutex_unlock(&cfx_preview_layers_lock);
  if (all.count == 0) return all;
  NSMutableArray *active = [NSMutableArray arrayWithCapacity:all.count];
  for (AVCaptureVideoPreviewLayer *layer in all) {
    AVCaptureSession *session = nil;
    @try { session = layer.session; } @catch (NSException *e) {}
    if (!session || !cfx_session_is_for_vcam(session)) continue;
    if (!cfx_session_is_vcam_running(session)) continue;
    [active addObject:layer];
  }
  return active;
}

BOOL cfx_preview_has_layers(void) {
  return cfx_preview_layers_snapshot().count > 0;
}

static void cfx_pump_preview_once(void) {
  NSArray *layers = cfx_preview_layers_snapshot();
  if (layers.count == 0) {
    // Nothing to show: drop the graph sample the tap may still hold.
    cfx_tap_clear();
    return;
  }
  // Preferred: the sample the capture graph just delivered. One tap holds
  // the latest sample only, so it can serve a single-camera session. A
  // Dual Capture session has two cameras and two preview layers; each
  // layer takes that camera's shm frame instead.
  CGImageRef tapImg = NULL;
  CMSampleBufferRef sb = cfx_tap_fetch_fresh();
  if (sb) {
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    if (pb) tapImg = vcc_cgimage_from_pixel_buffer(pb);
    CFRelease(sb);
  }
  // Bootstrap fallback: no graph yet, straight from the shm frame of the
  // layer's camera, built at most once per camera this tick.
  CGImageRef camImg[VPHONE_VCAM_CAMERA_COUNT] = {NULL};
  BOOL built[VPHONE_VCAM_CAMERA_COUNT] = {NO};
  NSMutableArray *targets = [NSMutableArray arrayWithCapacity:layers.count];
  NSMutableArray *images = [NSMutableArray arrayWithCapacity:layers.count];
  for (AVCaptureVideoPreviewLayer *layer in layers) {
    AVCaptureSession *session = nil;
    @try { session = layer.session; } @catch (NSException *e) {}
    int cam = cfx_preview_layer_vcam_index(layer);
    if (cam < 0) cam = 0;
    // The graph tap is a full, unzoomed frame. Whenever the camera has a
    // digital zoom (in above 1x or out below 1x), take the per-layer shm
    // path so preview reflects the device zoom like real hardware.
    double zoom = cfx_device_zoom_for_camera(cam);
    BOOL zoomed = zoom < 1.0 - 1e-4 || zoom > 1.0 + 1e-4;
    BOOL multi = session && cfx_session_vcam_count(session) > 1;
    CGImageRef img = (zoomed || multi) ? NULL : tapImg;
    if (!img) {
      if (!built[cam]) {
        camImg[cam] = cfx_build_cgimage_from_shm(cam);
        built[cam] = YES;
      }
      img = camImg[cam];
    }
    if (!img) continue;
    [targets addObject:layer];
    [images addObject:(__bridge id)img];
  }
  if (tapImg) CGImageRelease(tapImg);
  for (int i = 0; i < VPHONE_VCAM_CAMERA_COUNT; i++) {
    if (camImg[i]) CGImageRelease(camImg[i]);
  }
  if (targets.count == 0) return;
  BOOL multi = NO;
  int camsSeen = 0;
  for (AVCaptureVideoPreviewLayer *layer in targets) {
    AVCaptureSession *session = nil;
    @try { session = layer.session; } @catch (NSException *e) {}
    if (session && cfx_session_vcam_count(session) > 1) multi = YES;
    int cam = cfx_preview_layer_vcam_index(layer);
    if (cam >= 0 && !(camsSeen & (1 << cam))) {
      camsSeen |= 1 << cam;
      if ((camsSeen & (camsSeen - 1)) != 0) multi = YES;
    }
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!cfx_preview_started_layers) {
      cfx_preview_started_layers = [NSHashTable weakObjectsHashTable];
    }
    if (!multi) cfx_preview_posted_multicam = NO;
    BOOL postMulti = multi && !cfx_preview_posted_multicam;
    for (NSUInteger i = 0; i < targets.count; i++) {
      AVCaptureVideoPreviewLayer *layer = targets[i];
      AVCaptureSession *session = nil;
      @try { session = layer.session; } @catch (NSException *e) {}
      if (!session || !cfx_session_is_vcam_running(session)) continue;
      layer.contents = images[i];
      layer.contentsGravity = cfx_ca_gravity_for_preview_layer(layer);
      BOOL first = ![cfx_preview_started_layers containsObject:layer];
      if (first) {
        cfx_set_layer_previewing_on_main(layer, YES);
        [cfx_preview_started_layers addObject:layer];
      }
      if (first || postMulti) {
        [[NSNotificationCenter defaultCenter]
            postNotificationName:@"AVCaptureVideoPreviewLayerDidStartRunningNotification"
                          object:layer];
        cfxlog(@"posted preview start for %p multi=%d", layer, multi);
      }
    }
    if (postMulti) cfx_preview_posted_multicam = YES;
    if (multi) cfx_ensure_pip_metrics();
  });
}

static void cfx_park_preview_timer_if_idle(void) {
  pthread_mutex_lock(&cfx_timer_state_lock);
  BOOL backgrounded = cfx_app_in_background;
  uint64_t armGen = cfx_timer_arm_gen;
  pthread_mutex_unlock(&cfx_timer_state_lock);
  if (!backgrounded && (cfx_preview_has_layers() || cfx_has_vcam_sessions())) {
    return;
  }
  BOOL parked = NO;
  pthread_mutex_lock(&cfx_timer_state_lock);
  if (cfx_timer_arm_gen == armGen && cfx_preview_timer && cfx_preview_timer_armed) {
    cfx_preview_timer_armed = NO;
    dispatch_source_set_timer(cfx_preview_timer, DISPATCH_TIME_FOREVER,
                              DISPATCH_TIME_FOREVER, 0);
    cfxlog(@"preview pump suspended (idle)");
    parked = YES;
  }
  pthread_mutex_unlock(&cfx_timer_state_lock);
  if (parked) {
    cfx_tap_clear();
  }
}

// Callers run on any thread; the timer is created once and parked when no
// active preview layers or running vcam sessions remain.
void cfx_preview_start_timer(void) {
  cfx_observe_app_lifecycle_once();
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    dispatch_queue_t q = dispatch_queue_create("com.vphone.camfix.preview", DISPATCH_QUEUE_SERIAL);
    cfx_preview_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(cfx_preview_timer, DISPATCH_TIME_FOREVER,
                              DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(cfx_preview_timer, ^{
      @autoreleasepool {
        cfx_pump_preview_once();
        cfx_deliver_video_frames_once();
        cfx_park_preview_timer_if_idle();
      }
    });
    dispatch_resume(cfx_preview_timer);
  });
  pthread_mutex_lock(&cfx_timer_state_lock);
  ++cfx_timer_arm_gen;
  if (!cfx_app_in_background && cfx_preview_timer && !cfx_preview_timer_armed) {
    cfx_preview_timer_armed = YES;
    dispatch_source_set_timer(
        cfx_preview_timer,
        dispatch_time(DISPATCH_TIME_NOW, 0),
        33333333ull,
        2000000ull);
    cfxlog(@"preview pump armed (30 Hz)");
  }
  pthread_mutex_unlock(&cfx_timer_state_lock);
}

static void cfx_track_preview_layer_for_session(id layer, AVCaptureSession *session) {
  if (!layer) return;
  if (session) {
    cfx_preview_add_layers(@[ layer ]);
    if (cfx_session_is_for_vcam(session) && cfx_session_is_vcam_running(session)) {
      cfx_preview_start_timer();
    }
  } else {
    cfx_preview_remove_layer(layer);
  }
}

// MARK: - preview layer hooks

static BOOL cfx_pv_isPreviewing_hook(id self, SEL _cmd) {
  if (cfx_preview_layer_is_previewing(self)) return YES;
  if (!cfx_orig_pv_isPreviewing) return NO;
  typedef BOOL (*Fn)(id, SEL);
  return ((Fn)cfx_orig_pv_isPreviewing)(self, _cmd);
}

__attribute__((ns_returns_retained))
static id cfx_pv_initWithSession_hook(id self, SEL _cmd, AVCaptureSession *session) {
  typedef id (*Fn)(id, SEL, AVCaptureSession *);
  id ret = ((Fn)cfx_orig_pv_initWithSession)(self, _cmd, session);
  BOOL forVcam = (session != nil) && cfx_session_is_for_vcam(session);
  cfxlog(@"[PVLayer initWithSession:%p] ret=%p forVcam=%d cls=%@",
         session,
         ret,
         forVcam,
         NSStringFromClass([ret class]));
  if (ret && session) cfx_track_preview_layer_for_session(ret, session);
  return ret;
}

__attribute__((ns_returns_retained))
static id cfx_pv_initWithSessionMakeConnection_hook(
    id self,
    SEL _cmd,
    AVCaptureSession *session,
    BOOL makeConnection) {
  typedef id (*Fn)(id, SEL, AVCaptureSession *, BOOL);
  id ret = ((Fn)cfx_orig_pv_initWithSessionMakeConnection)(
      self,
      _cmd,
      session,
      makeConnection);
  BOOL forVcam = (session != nil) && cfx_session_is_for_vcam(session);
  cfxlog(@"[PVLayer _initWithSession:%p makeConnection:%d] ret=%p forVcam=%d cls=%@",
         session,
         makeConnection,
         ret,
         forVcam,
         NSStringFromClass([ret class]));
  if (ret && session) cfx_track_preview_layer_for_session(ret, session);
  return ret;
}

static void cfx_pv_setSession_common(id self, SEL _cmd, AVCaptureSession *session, IMP orig,
                                     const char *label) {
  AVCaptureSession *oldSession = nil;
  @try { oldSession = [self valueForKey:@"session"]; } @catch (NSException *e) {}
  typedef void (*Fn)(id, SEL, AVCaptureSession *);
  ((Fn)orig)(self, _cmd, session);
  if (oldSession != session) cfx_reset_layer_previewing(self);
  BOOL forVcam = (session != nil) && cfx_session_is_for_vcam(session);
  cfxlog(@"[PVLayer %s:%p] self=%p forVcam=%d cls=%@",
         label,
         session,
         self,
         forVcam,
         NSStringFromClass([self class]));
  cfx_track_preview_layer_for_session(self, session);
}

static void cfx_pv_setSession_hook(id self, SEL _cmd, AVCaptureSession *session) {
  cfx_pv_setSession_common(self, _cmd, session, cfx_orig_pv_setSession, "setSession");
}

static void cfx_pv_setSessionNoConn_hook(id self, SEL _cmd, AVCaptureSession *session) {
  cfx_pv_setSession_common(self, _cmd, session, cfx_orig_pv_setSessionNoConn,
                           "setSessionWithNoConnection");
}

void cfx_install_preview_layer_hooks(void) {
  Class cls = NSClassFromString(@"AVCaptureVideoPreviewLayer");
  if (!cls) { cfxlog(@"AVCaptureVideoPreviewLayer missing"); return; }
  SEL s1 = @selector(initWithSession:);
  SEL s2 = NSSelectorFromString(@"_initWithSession:makeConnection:");
  SEL s3 = @selector(setSession:);
  SEL s4 = @selector(setSessionWithNoConnection:);
  SEL s5 = @selector(isPreviewing);
  Method m1 = class_getInstanceMethod(cls, s1);
  Method m2 = class_getInstanceMethod(cls, s2);
  Method m3 = class_getInstanceMethod(cls, s3);
  Method m4 = class_getInstanceMethod(cls, s4);
  Method m5 = class_getInstanceMethod(cls, s5);
  if (m1) {
    cfx_orig_pv_initWithSession =
        method_setImplementation(m1, (IMP)cfx_pv_initWithSession_hook);
  }
  if (m2) {
    cfx_orig_pv_initWithSessionMakeConnection =
        method_setImplementation(m2, (IMP)cfx_pv_initWithSessionMakeConnection_hook);
  }
  if (m3) {
    cfx_orig_pv_setSession =
        method_setImplementation(m3, (IMP)cfx_pv_setSession_hook);
  }
  if (m4) {
    cfx_orig_pv_setSessionNoConn =
        method_setImplementation(m4, (IMP)cfx_pv_setSessionNoConn_hook);
  }
  if (m5) {
    cfx_orig_pv_isPreviewing =
        method_setImplementation(m5, (IMP)cfx_pv_isPreviewing_hook);
  }
  cfxlog(@"installed PVLayer hooks (init=%p initMC=%p setSession=%p setSessionNC=%p isPreviewing=%p)",
         cfx_orig_pv_initWithSession,
         cfx_orig_pv_initWithSessionMakeConnection,
         cfx_orig_pv_setSession,
         cfx_orig_pv_setSessionNoConn,
         cfx_orig_pv_isPreviewing);
}

// MARK: - preview layer scan
//
// Fallback: scan UIApplication's windows for any AVCaptureVideoPreviewLayer
// (or subclass) and adopt them. Covers a private layer class that never
// goes through the hooks above. Runs once a second while a vcam session runs
// or preview layers are active, suspending when idle.

static void cfx_walk_layers(CALayer *layer, NSMutableArray *out) {
  if (!layer) return;
  Class avcvpl = NSClassFromString(@"AVCaptureVideoPreviewLayer");
  if (avcvpl && [layer isKindOfClass:avcvpl]) {
    [out addObject:layer];
  }
  for (CALayer *sub in layer.sublayers) {
    cfx_walk_layers(sub, out);
  }
}

static void cfx_park_scan_timer_if_idle(void) {
  pthread_mutex_lock(&cfx_timer_state_lock);
  BOOL backgrounded = cfx_app_in_background;
  uint64_t armGen = cfx_timer_arm_gen;
  pthread_mutex_unlock(&cfx_timer_state_lock);
  if (!backgrounded &&
      (!cfx_has_session_running_hook() || cfx_has_vcam_sessions() || cfx_preview_has_layers())) {
    return;
  }
  pthread_mutex_lock(&cfx_timer_state_lock);
  if (cfx_timer_arm_gen == armGen && cfx_scan_timer && cfx_scan_timer_armed) {
    cfx_scan_timer_armed = NO;
    dispatch_source_set_timer(cfx_scan_timer, DISPATCH_TIME_FOREVER,
                              DISPATCH_TIME_FOREVER, 0);
    cfxlog(@"scan timer suspended (idle)");
  }
  pthread_mutex_unlock(&cfx_timer_state_lock);
}

// Dual Capture shows the PiP view after the graph changes, then leaves it
// at alpha 0 until the front PIP preview layer posts
// AVCaptureVideoPreviewLayerDidStartRunningNotification. The pump posts
// that start when the layer first paints, which is before this graph
// change, so Camera then resets alpha to 0. Post again after the change.
static IMP cfx_orig_graph_config = NULL;
static __weak id cfx_pip_preview_vc = nil;

static BOOL cfx_pip_metrics_init_types_ok(Method method) {
  const char *encoding = method ? method_getTypeEncoding(method) : NULL;
  if (!encoding) return NO;
  @try {
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:encoding];
    if (!signature || signature.numberOfArguments != 8 ||
        strcmp(signature.methodReturnType, "@") != 0) {
      return NO;
    }
    const char *selfType = [signature getArgumentTypeAtIndex:0];
    const char *cmdType = [signature getArgumentTypeAtIndex:1];
    const char *timeType = [signature getArgumentTypeAtIndex:2];
    const char *frameType = [signature getArgumentTypeAtIndex:3];
    const char *cornerType = [signature getArgumentTypeAtIndex:4];
    const char *borderType = [signature getArgumentTypeAtIndex:5];
    const char *colorType = [signature getArgumentTypeAtIndex:6];
    const char *resolutionType = [signature getArgumentTypeAtIndex:7];
    if (!selfType || strcmp(selfType, "@") != 0) return NO;
    if (!cmdType || strcmp(cmdType, ":") != 0) return NO;
    if (!timeType || timeType[0] != '{') return NO;
    if (!frameType || (frameType[0] != '{' && strcmp(frameType, "{CGRect}") != 0)) return NO;
    if (!cornerType || strcmp(cornerType, "d") != 0) return NO;
    if (!borderType || strcmp(borderType, "d") != 0) return NO;
    if (!colorType || colorType[0] != '^') return NO;
    if (!resolutionType || strcmp(resolutionType, "q") != 0) return NO;
    return YES;
  } @catch (NSException *e) {
    return NO;
  }
}

static BOOL cfx_pip_canvas(CGFloat *videoWidth, CGFloat *videoHeight, NSInteger *videoResolution) {
  uint32_t fw = 0, fh = 0;
  if (!cfx_shm_frame_size(0, &fw, &fh) && !cfx_shm_frame_size(1, &fw, &fh)) return NO;
  if (fw < 2 || fh < 2) return NO;
  CGFloat shortSide = (CGFloat)MIN(fw, fh);
  CGFloat longSide = (CGFloat)MAX(fw, fh);
  *videoWidth = shortSide;
  *videoHeight = longSide;
  // CameraUI ChromeVideoResolution on iOS 27.3: 0 HD, 1 720p, 2 4K, 3 2.8K.
  if (shortSide >= 2160) *videoResolution = 2;
  else if (shortSide >= 1440) *videoResolution = 3;
  else if (shortSide >= 1080) *videoResolution = 0;
  else *videoResolution = 1;
  return YES;
}

// Camera skips sending PiP metrics when the computed PiP size equals its
// default size. On this guest that comparison succeeds, so the compositor
// never receives a location. Build the same metrics from the live PiP view.
// The initializer takes a CMTime, a frame in portrait video pixels, and an
// integer ChromeVideoResolution. The canvas follows the virtual camera frame.
void cfx_ensure_pip_metrics(void) {
  cfx_ensure_pip_metrics_at(CMClockGetTime(CMClockGetHostTimeClock()));
}

void cfx_ensure_pip_metrics_at(CMTime timestamp) {
  if (![NSThread isMainThread]) {
    dispatch_async(dispatch_get_main_queue(), ^{
      cfx_ensure_pip_metrics_at(timestamp);
    });
    return;
  }
  pthread_mutex_lock(&cfx_pip_lock);
  id previewVC = cfx_pip_preview_vc;
  pthread_mutex_unlock(&cfx_pip_lock);
  if (!previewVC) return;
  id previewView = nil;
  id pipView = nil;
  id controller = nil;
  @try {
    previewView = [previewVC valueForKey:@"previewView"];
    pipView = [previewView valueForKey:@"frontPIPVideoPreviewView"];
    controller = [previewVC valueForKey:@"_captureController"];
  } @catch (NSException *e) {
    return;
  }
  if (!pipView || !controller) return;
  if ([[pipView valueForKey:@"hidden"] boolValue]) return;

  CGRect pipFrame = [(CAMPIPVideoPreviewView *)pipView frame];
  CGRect viewport = pipFrame;
  SEL viewportSel = NSSelectorFromString(@"viewportFrame");
  if ([previewView respondsToSelector:viewportSel]) {
    viewport = [(CAMPreviewView *)previewView viewportFrame];
  }
  if (viewport.size.width <= 1 || viewport.size.height <= 1) {
    viewport = [(CAMPreviewView *)previewView bounds];
  }
  if (viewport.size.width <= 1) return;

  CGFloat videoWidth = 0, videoHeight = 0;
  NSInteger videoResolution = 1;
  if (!cfx_pip_canvas(&videoWidth, &videoHeight, &videoResolution)) return;
  CGFloat scale = videoWidth / viewport.size.width;
  CGFloat x = (pipFrame.origin.x - viewport.origin.x) * scale;
  CGFloat y = (pipFrame.origin.y - viewport.origin.y) * scale;
  CGSize pipSize = CGSizeMake(pipFrame.size.width * scale, pipFrame.size.height * scale);
  Class pipClass = NSClassFromString(@"CAMPIPVideoPreviewView");
  SEL sizeSel = NSSelectorFromString(@"sizeForViewportSize:");
  if (pipClass && [pipClass respondsToSelector:sizeSel]) {
    pipSize = [(id)pipClass sizeForViewportSize:CGSizeMake(videoWidth, videoHeight)];
  }
  CGRect frame = CGRectMake(x, y, pipSize.width, pipSize.height);
  CALayer *layer = [(CAMPIPVideoPreviewView *)pipView layer];
  double layerCorner = layer ? layer.cornerRadius : 0;
  double corner = layerCorner * scale;
  double border = layerCorner * 0.75 * scale;
  CGColorRef borderColor = layer ? layer.borderColor : NULL;
  if (!CMTIME_IS_NUMERIC(timestamp)) {
    timestamp = CMClockGetTime(CMClockGetHostTimeClock());
  }

  Class cls = NSClassFromString(@"CAMMultiCamPIPMetrics");
  SEL initSel = NSSelectorFromString(
      @"initWithTimestamp:frame:cornerRadius:borderWidth:borderColor:videoResolution:");
  Method initMethod = cls ? class_getInstanceMethod(cls, initSel) : NULL;
  if (!cfx_pip_metrics_init_types_ok(initMethod)) {
    static int logged = 0;
    if (logged++ == 0) {
      cfxlog(@"[movie] CAMMultiCamPIPMetrics initializer has unexpected types (%s)",
             initMethod ? (method_getTypeEncoding(initMethod) ?: "(null)") : "missing");
    }
    return;
  }
  id metrics = [(CAMMultiCamPIPMetrics *)[cls alloc] initWithTimestamp:timestamp
                                                               frame:frame
                                                        cornerRadius:corner
                                                         borderWidth:border
                                                         borderColor:borderColor
                                                     videoResolution:videoResolution];
  if (!metrics) return;
  SEL ensureSel = NSSelectorFromString(@"ensureMultiCamPictureInPictureCompositingResources");
  id engine = nil;
  @try { engine = [controller valueForKey:@"captureEngine"]; } @catch (NSException *e) {}
  if (!engine) {
    @try { engine = [controller valueForKey:@"engine"]; } @catch (NSException *e) {}
  }
  if (engine && [engine respondsToSelector:ensureSel]) {
    [(CAMCaptureEngine *)engine ensureMultiCamPictureInPictureCompositingResources];
  }
  SEL setSel = NSSelectorFromString(@"setMultiCamPictureInPictureMetrics:");
  if ([controller respondsToSelector:setSel]) {
    [(CUCaptureController *)controller setMultiCamPictureInPictureMetrics:metrics];
    static CGRect lastFrame = {{0, 0}, {0, 0}};
    if (!CGRectEqualToRect(frame, lastFrame)) {
      lastFrame = frame;
      cfxlog(@"[movie] sent Dual Capture PiP metrics frame=%.1f,%.1f %.1fx%.1f resolution=%ld",
             frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
             (long)videoResolution);
    }
  }
}

static void cfx_graph_config_hook(id self, SEL _cmd, id config, BOOL animated) {
  ((void (*)(id, SEL, id, BOOL))cfx_orig_graph_config)(self, _cmd, config, animated);
  pthread_mutex_lock(&cfx_pip_lock);
  cfx_pip_preview_vc = self;
  pthread_mutex_unlock(&cfx_pip_lock);
  cfx_ensure_pip_metrics();
  id pipView = nil;
  id pipLayer = nil;
  @try {
    id previewView = [self valueForKey:@"previewView"];
    pipView = [previewView valueForKey:@"frontPIPVideoPreviewView"];
    pipLayer = [previewView valueForKey:@"frontPIPVideoPreviewLayer"];
  } @catch (NSException *e) {}
  if (!pipView || !pipLayer) return;
  BOOL hidden = [[pipView valueForKey:@"hidden"] boolValue];
  double alpha = [[pipView valueForKey:@"alpha"] doubleValue];
  if (hidden || alpha >= 0.99) return;
  [[NSNotificationCenter defaultCenter]
      postNotificationName:@"AVCaptureVideoPreviewLayerDidStartRunningNotification"
                    object:pipLayer];
  cfxlog(@"posted PiP preview start after graph change layer=%p", pipLayer);
}

static void cfx_install_pip_graph_hook(void) {
  static BOOL installed = NO;
  if (installed) return;
  Class cls = NSClassFromString(@"CAMPreviewViewController");
  SEL sel = NSSelectorFromString(@"didChangeToGraphConfiguration:animated:");
  Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
  if (!m) return;
  installed = YES;
  cfx_orig_graph_config = method_setImplementation(m, (IMP)cfx_graph_config_hook);
  cfxlog(@"installed PiP graph-config hook");
}

static void cfx_scan_preview_layers(void) {
  cfx_install_pip_graph_hook();
  cfx_install_pip_metrics_hook();
  Class UIApp = NSClassFromString(@"UIApplication");
  if (!UIApp) return;
  id app = [UIApp performSelector:@selector(sharedApplication)];
  if (!app) return;
  NSArray *windows = nil;
  @try {
    // iOS 13+: connectedScenes → UIWindowScene → windows
    NSSet *scenes = [app valueForKey:@"connectedScenes"];
    NSMutableArray *all = [NSMutableArray array];
    for (id scene in scenes) {
      @try {
        NSArray *w = [scene valueForKey:@"windows"];
        if (w) [all addObjectsFromArray:w];
      } @catch (NSException *e) {}
    }
    if (all.count > 0) windows = all;
  } @catch (NSException *e) {}
  if (!windows.count) {
    @try { windows = [app valueForKey:@"windows"]; } @catch (NSException *e) {}
  }
  if (!windows.count) {
    cfx_park_scan_timer_if_idle();
    return;
  }

  NSMutableArray *found = [NSMutableArray array];
  for (id w in windows) {
    @try {
      CALayer *root = [w valueForKey:@"layer"];
      cfx_walk_layers(root, found);
    } @catch (NSException *e) {}
  }
  if (found.count > 0) {
    NSUInteger added = cfx_preview_add_layers(found);
    if (added > 0) {
      cfxlog(@"[scan] adopted %lu preview layer(s)", (unsigned long)added);
      cfx_preview_start_timer();
    }
  }
  cfx_park_scan_timer_if_idle();
}

static void cfx_park_timers_if_backgrounded(void) {
  pthread_mutex_lock(&cfx_timer_state_lock);
  if (!cfx_app_in_background) {
    pthread_mutex_unlock(&cfx_timer_state_lock);
    return;
  }
  if (cfx_preview_timer && cfx_preview_timer_armed) {
    cfx_preview_timer_armed = NO;
    dispatch_source_set_timer(cfx_preview_timer, DISPATCH_TIME_FOREVER,
                              DISPATCH_TIME_FOREVER, 0);
  }
  if (cfx_scan_timer && cfx_scan_timer_armed) {
    cfx_scan_timer_armed = NO;
    dispatch_source_set_timer(cfx_scan_timer, DISPATCH_TIME_FOREVER,
                              DISPATCH_TIME_FOREVER, 0);
  }
  pthread_mutex_unlock(&cfx_timer_state_lock);
  cfx_tap_clear();
}

static void cfx_observe_app_lifecycle_once(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:@"UIApplicationDidEnterBackgroundNotification"
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                  pthread_mutex_lock(&cfx_timer_state_lock);
                  cfx_app_in_background = YES;
                  pthread_mutex_unlock(&cfx_timer_state_lock);
                  cfx_park_timers_if_backgrounded();
                }];
    [nc addObserverForName:@"UIApplicationWillEnterForegroundNotification"
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                  pthread_mutex_lock(&cfx_timer_state_lock);
                  cfx_app_in_background = NO;
                  ++cfx_timer_arm_gen;
                  pthread_mutex_unlock(&cfx_timer_state_lock);
                  if (cfx_preview_has_layers() || cfx_has_vcam_sessions()) {
                    cfx_preview_start_timer();
                  }
                  if (cfx_has_vcam_sessions()) {
                    cfx_start_scan_timer();
                  }
                }];
  });
}

// Started by the first running vcam session (Session/CamFixSessionGuards.m).
// Callers run on any thread; the timer is created once and parked when idle.
void cfx_start_scan_timer(void) {
  cfx_observe_app_lifecycle_once();
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    cfx_scan_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                            dispatch_get_main_queue());
    dispatch_source_set_timer(cfx_scan_timer, DISPATCH_TIME_FOREVER,
                              DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(cfx_scan_timer, ^{
      @autoreleasepool { cfx_scan_preview_layers(); }
    });
    dispatch_resume(cfx_scan_timer);
  });
  pthread_mutex_lock(&cfx_timer_state_lock);
  ++cfx_timer_arm_gen;
  if (!cfx_app_in_background && cfx_scan_timer && !cfx_scan_timer_armed) {
    cfx_scan_timer_armed = YES;
    dispatch_source_set_timer(cfx_scan_timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)),
                              1000000000ull,
                              100000000ull);
    cfxlog(@"scan timer armed (1 Hz)");
  }
  pthread_mutex_unlock(&cfx_timer_state_lock);
}
