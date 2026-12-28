// AVCaptureMovieFileOutput recording for vcam sessions.
//
// Camera.app's VIDEO mode records with
// -[AVCaptureMovieFileOutput startRecordingToOutputFileURL:recordingDelegate:]
// and -stopRecording. A vcam session's capture graph never runs, so the
// output never starts: the recording timer stays at 00:00:00, no file is
// written, and CAMCaptureEngine, still waiting for its request to finish,
// refuses photos until the app is relaunched.
//
// For an output bound to the virtual camera the original is never called.
// A recorder writes the shm frame at 30 Hz into the requested file with
// AVAssetWriter (H.264 in a QuickTime movie, the frame as photos get it),
// and sends the delegate the two callbacks a real recording sends:
// -captureOutput:didStartRecordingToOutputFileAtURL:fromConnections: once
// the first frame is written, and
// -captureOutput:didFinishRecordingToOutputFileAtURL:fromConnections:error:
// once the file is finished. The output's recording getters answer for the
// recorder meanwhile.
//
// Dual Capture recording is client compositing: the movie output pairs the
// back and front frames and asks Camera to draw the PiP with
// -captureOutput:readyForClientCompositingForOutputFileAtURL:compositingData:.
// The graph never runs, so the recorder builds that compositing data and
// calls the same delegate method. Guest frames are already upright, so the
// written track keeps an identity transform.
//
// When the session has an audio input (Camera.app's VIDEO mode adds the
// microphone), the daemon records no audio either, so an AVAudioEngine input
// tap in the client records the microphone into an AAC track, timed on the
// same uptime clock as the frames. Without a usable input format the movie
// is video only.

#import "CamFixPrivate.h"
#include <math.h>
#include <Accelerate/Accelerate.h>

// MARK: - recorder

@interface CfxMovieRecorder : NSObject
@property(nonatomic, weak) id output;
// The virtual camera the output was bound to when recording started.
@property(nonatomic) int cam;
@property(nonatomic) int secondaryCam;
@property(nonatomic) int angle;
@property(nonatomic) BOOL dualCapture;
@property(nonatomic, strong) id delegate;
@property(nonatomic, copy) NSURL *url;
@property(nonatomic, copy) NSArray *connections;
@property(nonatomic, strong) id primaryConnection;
@property(nonatomic, strong) id secondaryConnection;
@property(nonatomic, strong) AVAssetWriter *writer;
@property(nonatomic, strong) AVAssetWriterInput *input;
@property(nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *adaptor;
@property(nonatomic, strong) AVAudioEngine *engine;
@property(nonatomic, strong) AVAudioFormat *audioFormat;
@property(nonatomic, strong) AVAssetWriterInput *audioInput;
@property(nonatomic) NSUInteger audioBuffers;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic) uint64_t startNs;
@property(nonatomic) CMTime lastTime;
@property(nonatomic) NSUInteger frames;
@property(nonatomic) BOOL started;
@property(nonatomic) BOOL stopping;
@end

@implementation CfxMovieRecorder
@end

static const void *CFX_ASSOC_RECORDER_KEY = &CFX_ASSOC_RECORDER_KEY;

static CfxMovieRecorder *cfx_recorder_for(id output) {
  return objc_getAssociatedObject(output, CFX_ASSOC_RECORDER_KEY);
}

static void cfx_recorder_set(id output, CfxMovieRecorder *recorder) {
  objc_setAssociatedObject(output, CFX_ASSOC_RECORDER_KEY, recorder,
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static uint64_t cfx_now_ns(void) {
  return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static int cfx_movie_connection_angle(id conn) {
  double a = 0;
  @try { a = [[conn valueForKey:@"videoRotationAngle"] doubleValue]; } @catch (NSException *e) {}
  return ((int)lround(a / 90.0) & 3) * 90;
}

static BOOL cfx_movie_connection_mirrored(id conn) {
  BOOL mirror = NO;
  @try { mirror = [[conn valueForKey:@"videoMirrored"] boolValue]; } @catch (NSException *e) {}
  return mirror;
}

static id cfx_movie_connection_for_cam(id output, int cam) {
  NSArray *conns = nil;
  @try { conns = [output valueForKey:@"connections"]; } @catch (NSException *e) {}
  for (id conn in conns) {
    if (cfx_connection_vcam_index(conn) == cam) return conn;
  }
  return nil;
}

static CMSampleBufferRef cfx_movie_sample_with_buffer(CMSampleBufferRef src,
                                                      CVPixelBufferRef pb) CF_RETURNS_RETAINED {
  CMSampleTimingInfo timing = {};
  if (CMSampleBufferGetSampleTimingInfo(src, 0, &timing) != noErr) {
    timing.duration = CMSampleBufferGetDuration(src);
    timing.presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(src);
    timing.decodeTimeStamp = kCMTimeInvalid;
  }
  CMVideoFormatDescriptionRef desc = NULL;
  if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &desc) != noErr ||
      !desc) {
    return NULL;
  }
  CMSampleBufferRef out = NULL;
  OSStatus err = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, pb, true, NULL, NULL,
                                                   desc, &timing, &out);
  CFRelease(desc);
  return err == noErr ? out : NULL;
}

// Camera throws "Missing PIP location information" if the compositor has no
// PiP metrics. Preview sends those metrics while Dual Capture is on, but the
// compositor may not exist yet, so the update is dropped. Keep the last
// metrics and put them back before asking Camera to composite.
// Movie hooks install when AVFCapture loads, which can be before CameraUI
// registers CAMCaptureEngine, so the metrics hook is installed lazily.
pthread_mutex_t cfx_pip_lock = PTHREAD_MUTEX_INITIALIZER;
static __weak id cfx_pip_engine = nil;
static id cfx_pip_metrics = nil;
static IMP cfx_orig_engine_metrics = NULL;
static IMP cfx_orig_controller_metrics = NULL;
static BOOL cfx_pip_metrics_hooked = NO;

static BOOL cfx_objc_types_ok(Method method, const char *ret, const char **arguments,
                              NSUInteger count) {
  const char *encoding = method ? method_getTypeEncoding(method) : NULL;
  if (!encoding) return NO;
  @try {
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:encoding];
    if (!signature || signature.numberOfArguments != count ||
        strcmp(signature.methodReturnType, ret) != 0) {
      return NO;
    }
    for (NSUInteger i = 0; i < count; i++) {
      const char *type = [signature getArgumentTypeAtIndex:i];
      if (!type || strcmp(type, arguments[i]) != 0) return NO;
    }
    return YES;
  } @catch (NSException *e) {
    return NO;
  }
}

static id cfx_pip_engine_from(id target) {
  if (!target) return nil;
  SEL ensure = NSSelectorFromString(@"ensureMultiCamPictureInPictureCompositingResources");
  if ([target respondsToSelector:ensure]) return target;
  for (NSString *key in @[ @"captureEngine", @"engine" ]) {
    @try {
      id engine = [target valueForKey:key];
      if (engine) return engine;
    } @catch (NSException *e) {
    }
  }
  return nil;
}

static void cfx_note_pip_metrics(id engine, id metrics) {
  pthread_mutex_lock(&cfx_pip_lock);
  if (engine) cfx_pip_engine = engine;
  BOOL first = NO;
  if (metrics) {
    first = cfx_pip_metrics == nil;
    cfx_pip_metrics = metrics;
  }
  pthread_mutex_unlock(&cfx_pip_lock);
  if (first) cfxlog(@"[movie] captured Dual Capture PiP metrics");
}

static void cfx_pip_snapshot(id *engineOut, id *metricsOut) {
  pthread_mutex_lock(&cfx_pip_lock);
  id engine = cfx_pip_engine;
  id metrics = cfx_pip_metrics;
  pthread_mutex_unlock(&cfx_pip_lock);
  if (engineOut) *engineOut = engine;
  if (metricsOut) *metricsOut = metrics;
}

static void cfx_engine_metrics_hook(id self, SEL _cmd, id metrics) {
  cfx_note_pip_metrics(self, metrics);
  ((void (*)(id, SEL, id))cfx_orig_engine_metrics)(self, _cmd, metrics);
}

static void cfx_controller_metrics_hook(id self, SEL _cmd, id metrics) {
  cfx_note_pip_metrics(cfx_pip_engine_from(self), metrics);
  ((void (*)(id, SEL, id))cfx_orig_controller_metrics)(self, _cmd, metrics);
}

void cfx_install_pip_metrics_hook(void) {
  pthread_mutex_lock(&cfx_pip_lock);
  if (cfx_pip_metrics_hooked) {
    pthread_mutex_unlock(&cfx_pip_lock);
    return;
  }
  SEL sel = NSSelectorFromString(@"setMultiCamPictureInPictureMetrics:");
  Class engine = NSClassFromString(@"CAMCaptureEngine");
  Class controller = NSClassFromString(@"CUCaptureController");
  Method engineMethod = engine ? class_getInstanceMethod(engine, sel) : NULL;
  if (!engineMethod) {
    pthread_mutex_unlock(&cfx_pip_lock);
    return;
  }
  static const char *metricsArgs[] = {"@", ":", "@"};
  if (!cfx_objc_types_ok(engineMethod, "v", metricsArgs, 3)) {
    pthread_mutex_unlock(&cfx_pip_lock);
    cfxlog(@"[movie] setMultiCamPictureInPictureMetrics: has unexpected types (%s)",
           method_getTypeEncoding(engineMethod) ?: "(null)");
    return;
  }
  cfx_pip_metrics_hooked = YES;
  cfx_orig_engine_metrics = method_setImplementation(engineMethod, (IMP)cfx_engine_metrics_hook);
  Method controllerMethod = controller ? class_getInstanceMethod(controller, sel) : NULL;
  if (controllerMethod && cfx_objc_types_ok(controllerMethod, "v", metricsArgs, 3)) {
    cfx_orig_controller_metrics =
        method_setImplementation(controllerMethod, (IMP)cfx_controller_metrics_hook);
  }
  pthread_mutex_unlock(&cfx_pip_lock);
  cfxlog(@"installed Dual Capture PiP metrics hook");
}

static BOOL cfx_movie_has_pip_metrics(void) {
  id metrics = nil;
  cfx_pip_snapshot(NULL, &metrics);
  return metrics != nil;
}

// Preview caches PiP metrics on the main thread. The compositor may not
// exist yet when those metrics are first sent, so put the cached object
// back on the engine before asking Camera to composite.
static void cfx_movie_prepare_pip_metrics(void) {
  cfx_install_pip_metrics_hook();
  id engine = nil;
  id metrics = nil;
  cfx_pip_snapshot(&engine, &metrics);
  if (!engine) return;
  SEL ensure = NSSelectorFromString(@"ensureMultiCamPictureInPictureCompositingResources");
  if ([engine respondsToSelector:ensure]) {
    [(CAMCaptureEngine *)engine ensureMultiCamPictureInPictureCompositingResources];
  }
  if (metrics) {
    [(CAMCaptureEngine *)engine setMultiCamPictureInPictureMetrics:metrics];
  }
}

// Guest frames are already upright. Camera's Dual Capture compositor draws
// the PiP in a landscape buffer, so a portrait crop is turned into that
// buffer, composited, then turned back for the saved movie.
static CVPixelBufferPoolRef cfx_rotate_pool = NULL;
static size_t cfx_rotate_pool_w = 0;
static size_t cfx_rotate_pool_h = 0;

static CVPixelBufferRef cfx_movie_rotate_buffer(size_t dw, size_t dh) CF_RETURNS_RETAINED {
  if (!cfx_rotate_pool || cfx_rotate_pool_w != dw || cfx_rotate_pool_h != dh) {
    if (cfx_rotate_pool) CVPixelBufferPoolRelease(cfx_rotate_pool);
    cfx_rotate_pool = NULL;
    NSDictionary *attrs = @{
      (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
      (NSString *)kCVPixelBufferPixelFormatTypeKey:
          @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
      (NSString *)kCVPixelBufferWidthKey: @(dw),
      (NSString *)kCVPixelBufferHeightKey: @(dh),
    };
    if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs,
                                &cfx_rotate_pool) != kCVReturnSuccess) {
      cfx_rotate_pool = NULL;
      return NULL;
    }
    cfx_rotate_pool_w = dw;
    cfx_rotate_pool_h = dh;
  }
  CVPixelBufferRef dst = NULL;
  if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, cfx_rotate_pool, &dst) !=
          kCVReturnSuccess ||
      !dst) {
    return NULL;
  }
  return dst;
}

static CVPixelBufferRef cfx_movie_rotate_420v(CVPixelBufferRef src, BOOL clockwise)
    CF_RETURNS_RETAINED {
  if (!src || CVPixelBufferGetPixelFormatType(src) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
    return NULL;
  }
  size_t sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src);
  size_t dw = sh, dh = sw;
  CVPixelBufferRef dst = cfx_movie_rotate_buffer(dw, dh);
  if (!dst) return NULL;
  CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
  CVPixelBufferLockBaseAddress(dst, 0);
  vImage_Buffer ysrc = {CVPixelBufferGetBaseAddressOfPlane(src, 0), sh, sw,
                        CVPixelBufferGetBytesPerRowOfPlane(src, 0)};
  vImage_Buffer ydst = {CVPixelBufferGetBaseAddressOfPlane(dst, 0), dh, dw,
                        CVPixelBufferGetBytesPerRowOfPlane(dst, 0)};
  vImage_Buffer uvsrc = {CVPixelBufferGetBaseAddressOfPlane(src, 1), sh / 2, sw / 2,
                         CVPixelBufferGetBytesPerRowOfPlane(src, 1)};
  vImage_Buffer uvdst = {CVPixelBufferGetBaseAddressOfPlane(dst, 1), dh / 2, dw / 2,
                         CVPixelBufferGetBytesPerRowOfPlane(dst, 1)};
  uint8_t rotation = clockwise ? kRotate90DegreesClockwise : kRotate90DegreesCounterClockwise;
  vImage_Error yerr = vImageRotate90_Planar8(&ysrc, &ydst, rotation, 0, kvImageNoFlags);
  vImage_Error uverr = vImageRotate90_Planar16U(&uvsrc, &uvdst, rotation, 0, kvImageNoFlags);
  CVPixelBufferUnlockBaseAddress(dst, 0);
  CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
  if (yerr != kvImageNoError || uverr != kvImageNoError) {
    CVPixelBufferRelease(dst);
    return NULL;
  }
  CVBufferPropagateAttachments(src, dst);
  return dst;
}

static CMSampleBufferRef cfx_movie_rotate_sample(CMSampleBufferRef src, BOOL clockwise)
    CF_RETURNS_RETAINED {
  CVPixelBufferRef pb = src ? CMSampleBufferGetImageBuffer(src) : NULL;
  if (!pb) return NULL;
  CVPixelBufferRef rotated = cfx_movie_rotate_420v(pb, clockwise);
  if (!rotated) return NULL;
  CMSampleBufferRef out = cfx_movie_sample_with_buffer(src, rotated);
  CVPixelBufferRelease(rotated);
  return out;
}

static CMSampleBufferRef cfx_movie_landscape_for_compositor(CMSampleBufferRef src)
    CF_RETURNS_RETAINED {
  CVPixelBufferRef pb = src ? CMSampleBufferGetImageBuffer(src) : NULL;
  if (!pb) return NULL;
  if (CVPixelBufferGetWidth(pb) >= CVPixelBufferGetHeight(pb)) {
    CFRetain(src);
    return src;
  }
  return cfx_movie_rotate_sample(src, NO);
}

// Builds Dual Capture compositing data and asks Camera to draw the PiP.
// Returns a retained composited sample buffer, or NULL to keep the primary.
static CMSampleBufferRef cfx_movie_composite(CfxMovieRecorder *r, CMSampleBufferRef primary,
                                             CMSampleBufferRef secondary) CF_RETURNS_RETAINED {
  SEL sel = @selector(captureOutput:readyForClientCompositingForOutputFileAtURL:compositingData:);
  if (!r.delegate || ![r.delegate respondsToSelector:sel]) {
    static int logged = 0;
    if (logged++ == 0) {
      cfxlog(@"[movie] Dual Capture delegate missing compositing callback (%@)", r.delegate);
    }
    return NULL;
  }
  cfx_movie_prepare_pip_metrics();
  if (!cfx_movie_has_pip_metrics()) {
    static int logged = 0;
    if (logged++ == 0) cfxlog(@"[movie] Dual Capture has no PiP metrics yet");
    return NULL;
  }
  Class cls = NSClassFromString(@"AVCaptureMultiCamClientCompositingData");
  SEL initSel = NSSelectorFromString(
      @"_initWithPrimarySampleBuffer:primaryGainMapSampleBuffer:secondarySampleBuffer:"
      @"secondaryGainMapSampleBuffer:outputSampleBuffer:outputGainMapSampleBuffer:");
  Method initMethod = cls ? class_getInstanceMethod(cls, initSel) : NULL;
  // iOS 27.3 encodes the sample-buffer arguments as ^{opaqueCMSampleBuffer=}.
  BOOL typesOk = NO;
  const char *encoding = initMethod ? method_getTypeEncoding(initMethod) : NULL;
  if (encoding) {
    @try {
      NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:encoding];
      typesOk = signature && signature.numberOfArguments == 8 &&
                strcmp(signature.methodReturnType, "@") == 0 &&
                strcmp([signature getArgumentTypeAtIndex:0], "@") == 0 &&
                strcmp([signature getArgumentTypeAtIndex:1], ":") == 0;
      for (NSUInteger i = 2; typesOk && i < 8; i++) {
        const char *type = [signature getArgumentTypeAtIndex:i];
        typesOk = type && (type[0] == '@' ||
                           (type[0] == '^' && strstr(type, "CMSampleBuffer") != NULL));
      }
    } @catch (NSException *e) {
      typesOk = NO;
    }
  }
  if (!typesOk) {
    static int logged = 0;
    if (logged++ == 0) {
      cfxlog(@"[movie] compositing data initializer has unexpected types (%s)",
             encoding ?: "missing");
    }
    return NULL;
  }

  CVPixelBufferRef primaryPb = CMSampleBufferGetImageBuffer(primary);
  if (!primaryPb) return NULL;
  CVPixelBufferRef outPb = cfx_iosurface_copy(primaryPb);
  if (!outPb) return NULL;
  CMSampleBufferRef output = cfx_movie_sample_with_buffer(primary, outPb);
  CVPixelBufferRelease(outPb);
  if (!output) return NULL;

  id data = [(AVCaptureMultiCamClientCompositingData *)[cls alloc]
      _initWithPrimarySampleBuffer:primary
        primaryGainMapSampleBuffer:NULL
             secondarySampleBuffer:secondary
      secondaryGainMapSampleBuffer:NULL
                outputSampleBuffer:output
         outputGainMapSampleBuffer:NULL];
  if (!data) {
    static int logged = 0;
    if (logged++ == 0) cfxlog(@"[movie] compositing data initializer returned nil");
    CFRelease(output);
    return NULL;
  }
  [(id<CfxMovieRecordingDelegate>)r.delegate captureOutput:r.output
      readyForClientCompositingForOutputFileAtURL:r.url
                                 compositingData:data];
  CMSampleBufferRef composed =
      [(AVCaptureMultiCamClientCompositingData *)data outputSampleBuffer];
  if (!composed) {
    static int logged = 0;
    if (logged++ == 0) cfxlog(@"[movie] compositing callback left outputSampleBuffer empty");
  }
  if (composed) CFRetain(composed);
  CFRelease(output);
  return composed;
}

// The recorded length so far, zero before the first frame.
static CMTime cfx_recorder_duration(CfxMovieRecorder *r) {
  if (!r.started) return kCMTimeZero;
  return CMTimeMake((int64_t)((cfx_now_ns() - r.startNs) / 1000000ull), 1000);
}

static void cfx_send_did_start(CfxMovieRecorder *r) {
  SEL sel = @selector(captureOutput:didStartRecordingToOutputFileAtURL:fromConnections:);
  id output = r.output;
  if (!output || ![r.delegate respondsToSelector:sel]) return;
  cfxlog(@"[movie] -> didStartRecordingToOutputFileAtURL: %@", r.url.lastPathComponent);
  [(id<AVCaptureFileOutputRecordingDelegate>)r.delegate captureOutput:output
                                 didStartRecordingToOutputFileAtURL:r.url
                                                    fromConnections:r.connections];
}

static void cfx_send_did_finish(CfxMovieRecorder *r, NSError *error) {
  SEL sel = @selector(captureOutput:didFinishRecordingToOutputFileAtURL:fromConnections:error:);
  id output = r.output;
  if (output) cfx_recorder_set(output, nil);
  if (!output || ![r.delegate respondsToSelector:sel]) return;
  cfxlog(@"[movie] -> didFinishRecordingToOutputFileAtURL: %@ frames=%lu audio=%lu error=%@",
         r.url.lastPathComponent, (unsigned long)r.frames, (unsigned long)r.audioBuffers, error);
  [(id<AVCaptureFileOutputRecordingDelegate>)r.delegate captureOutput:output
                                didFinishRecordingToOutputFileAtURL:r.url
                                                    fromConnections:r.connections
                                                              error:error];
}

static NSError *cfx_movie_error(NSString *reason) {
  return [NSError errorWithDomain:AVFoundationErrorDomain
                             code:AVErrorUnknown
                         userInfo:@{NSLocalizedDescriptionKey: reason}];
}

static void cfx_recorder_stop_audio(CfxMovieRecorder *r);

// Runs on the recorder's queue. Creates the writer on the first frame, when
// the frame size is known.
static void cfx_recorder_tick(CfxMovieRecorder *r) {
  if (r.stopping) return;
  uint32_t w = 0, h = 0;
  // Render at the SHM frame's even dimensions and use the 420v pixel-buffer
  // path: AVAssetWriter encodes 420v H.264 directly and avoids carrying
  // 32-bit BGRA frames through the adaptor (including at 1.0x).
  uint32_t pw = 0, ph = 0;
  double zoom = 1.0;
  if (cfx_shm_frame_size(r.cam, &pw, &ph)) {
    pw &= ~1u;
    ph &= ~1u;
    zoom = cfx_device_zoom_for_camera(r.cam);
  }
  BOOL mirror = cfx_movie_connection_mirrored(r.primaryConnection);
  // Guest frames are already upright. A portrait connection therefore gets a
  // portrait crop, which matches the live Camera preview.
  int angle = r.dualCapture ? r.angle : 0;
  CMSampleBufferRef sb =
      cfx_build_oriented_cmsb(r.cam, VCC_FMT_420V, pw, ph, angle, zoom, 0, mirror, &w, &h);
  if (!sb) return;
  CMSampleBufferRef composed = NULL;
  if (r.dualCapture && r.secondaryCam >= 0) {
    uint32_t sw = 0, sh = 0, spw = 0, sph = 0;
    double szoom = 1.0;
    if (cfx_shm_frame_size(r.secondaryCam, &spw, &sph)) {
      spw &= ~1u;
      sph &= ~1u;
      szoom = cfx_device_zoom_for_camera(r.secondaryCam);
    }
    BOOL smirror = cfx_movie_connection_mirrored(r.secondaryConnection);
    CMSampleBufferRef secondary =
        cfx_build_oriented_cmsb(r.secondaryCam, VCC_FMT_420V, spw, sph, angle, szoom, 0, smirror,
                                &sw, &sh);
    if (secondary) {
      CVPixelBufferRef primaryPb = CMSampleBufferGetImageBuffer(sb);
      BOOL turned = primaryPb && CVPixelBufferGetWidth(primaryPb) < CVPixelBufferGetHeight(primaryPb);
      CMSampleBufferRef primaryLand = cfx_movie_landscape_for_compositor(sb);
      CMSampleBufferRef secondaryLand = cfx_movie_landscape_for_compositor(secondary);
      CMSampleBufferRef composedLand = NULL;
      if (primaryLand && secondaryLand) {
        composedLand = cfx_movie_composite(r, primaryLand, secondaryLand);
      }
      if (composedLand) {
        composed = turned ? cfx_movie_rotate_sample(composedLand, YES)
                          : (CMSampleBufferRef)CFRetain(composedLand);
        CFRelease(composedLand);
      }
      if (primaryLand) CFRelease(primaryLand);
      if (secondaryLand) CFRelease(secondaryLand);
      if (!composed) {
        static int logged = 0;
        if (logged++ == 0) cfxlog(@"[movie] Dual Capture compositing did not return a frame");
      }
      CFRelease(secondary);
    }
  }
  CMSampleBufferRef frame = composed ?: sb;
  CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(frame);
  if (!pb) {
    if (composed) CFRelease(composed);
    CFRelease(sb);
    return;
  }
  w = (uint32_t)CVPixelBufferGetWidth(pb);
  h = (uint32_t)CVPixelBufferGetHeight(pb);
  if (!r.writer) {
    NSError *err = nil;
    [NSFileManager.defaultManager removeItemAtURL:r.url error:NULL];
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:r.url
                                                     fileType:AVFileTypeQuickTimeMovie
                                                        error:&err];
    AVAssetWriterInput *input = [AVAssetWriterInput
        assetWriterInputWithMediaType:AVMediaTypeVideo
                       outputSettings:@{
                         AVVideoCodecKey: AVVideoCodecTypeH264,
                         AVVideoWidthKey: @(w),
                         AVVideoHeightKey: @(h),
                         AVVideoCompressionPropertiesKey: @{
                           AVVideoAverageBitRateKey: @(6000000),
                           AVVideoExpectedSourceFrameRateKey: @(30),
                           AVVideoMaxKeyFrameIntervalKey: @(30),
                         },
                       }];
    input.expectsMediaDataInRealTime = YES;
    // Guest frames are already upright, so a rotation transform would turn
    // the picture sideways. Leave the track transform at identity.
    if (!writer || ![writer canAddInput:input]) {
      if (composed) CFRelease(composed);
      CFRelease(sb);
      cfxlog(@"[movie] cannot create writer for %@: %@", r.url.path, err);
      r.stopping = YES;
      dispatch_source_cancel(r.timer);
      cfx_recorder_stop_audio(r);
      cfx_send_did_finish(r, cfx_movie_error(@"The recording could not be started."));
      return;
    }
    [writer addInput:input];
    if (r.audioFormat) {
      AVAssetWriterInput *audio = [AVAssetWriterInput
          assetWriterInputWithMediaType:AVMediaTypeAudio
                         outputSettings:@{
                           AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                           AVSampleRateKey: @(r.audioFormat.sampleRate),
                           AVNumberOfChannelsKey: @(MIN(r.audioFormat.channelCount, 2u)),
                           AVEncoderBitRateKey: @(128000),
                         }
                       sourceFormatHint:r.audioFormat.formatDescription];
      audio.expectsMediaDataInRealTime = YES;
      if ([writer canAddInput:audio]) {
        [writer addInput:audio];
        r.audioInput = audio;
      } else {
        cfxlog(@"[movie] audio input refused for %@; recording video only", r.audioFormat);
      }
    }
    r.adaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                   sourcePixelBufferAttributes:@{
                                     (NSString *)kCVPixelBufferPixelFormatTypeKey:
                                         @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                                     (NSString *)kCVPixelBufferWidthKey: @(w),
                                     (NSString *)kCVPixelBufferHeightKey: @(h),
                                   }];
    if (![writer startWriting]) {
      if (composed) CFRelease(composed);
      CFRelease(sb);
      cfxlog(@"[movie] startWriting failed: %@", writer.error);
      r.stopping = YES;
      dispatch_source_cancel(r.timer);
      cfx_recorder_stop_audio(r);
      cfx_send_did_finish(r, writer.error ?: cfx_movie_error(@"The recording could not be started."));
      return;
    }
    [writer startSessionAtSourceTime:kCMTimeZero];
    r.writer = writer;
    r.input = input;
    r.startNs = cfx_now_ns();
    cfxlog(@"[movie] writing %ux%u H.264 (420v source, zoom=%.2f, angle=%d, dual=%d)%@ to %@",
           w, h, zoom, r.angle, r.dualCapture, r.audioInput ? @" + AAC" : @"", r.url.path);
  }
  CMTime t = CMTimeMake((int64_t)((cfx_now_ns() - r.startNs) / 1000000ull), 1000);
  if (r.frames == 0 || CMTimeCompare(t, r.lastTime) > 0) {
    if (r.input.readyForMoreMediaData && [r.adaptor appendPixelBuffer:pb withPresentationTime:t]) {
      r.lastTime = t;
      r.frames++;
      if (!r.started) {
        r.started = YES;
        cfx_send_did_start(r);
      }
    }
  }
  if (composed) CFRelease(composed);
  CFRelease(sb);
}

// MARK: - microphone

// YES when the output's session records sound: it has a device input whose
// device delivers audio.
static BOOL cfx_session_has_audio_input(id output) {
  @try {
    AVCaptureSession *session = [output valueForKey:@"session"];
    for (AVCaptureInput *input in session.inputs) {
      if ([input isKindOfClass:[AVCaptureDeviceInput class]] &&
          [((AVCaptureDeviceInput *)input).device hasMediaType:AVMediaTypeAudio]) {
        return YES;
      }
    }
  } @catch (NSException *e) {}
  return NO;
}

// A copy of the tap's buffer, timed from startNs, or NULL. The engine reuses
// its buffer once the tap returns, so the samples are copied here, on the
// tap's thread.
static CMSampleBufferRef cfx_audio_sample_buffer(AVAudioPCMBuffer *buffer, AVAudioTime *when,
                                                 uint64_t startNs) CF_RETURNS_RETAINED {
  if (!buffer.frameLength) return NULL;
  uint64_t hostNs = when.hostTimeValid
      ? (uint64_t)([AVAudioTime secondsForHostTime:when.hostTime] * 1e9)
      : cfx_now_ns();
  if (hostNs < startNs) return NULL;
  CMSampleTimingInfo timing = {
      .duration = CMTimeMake(1, (int32_t)buffer.format.sampleRate),
      .presentationTimeStamp = CMTimeMake((int64_t)((hostNs - startNs) / 1000ull), 1000000),
      .decodeTimeStamp = kCMTimeInvalid,
  };
  CMSampleBufferRef sb = NULL;
  OSStatus err = CMSampleBufferCreate(kCFAllocatorDefault, NULL, false, NULL, NULL,
                                      buffer.format.formatDescription, buffer.frameLength, 1,
                                      &timing, 0, NULL, &sb);
  if (err == noErr) {
    err = CMSampleBufferSetDataBufferFromAudioBufferList(sb, kCFAllocatorDefault,
                                                         kCFAllocatorDefault, 0,
                                                         buffer.audioBufferList);
  }
  if (err != noErr) {
    static int logged = 0;
    if (logged++ == 0) cfxlog(@"[movie] audio sample buffer failed: %d", (int)err);
    if (sb) CFRelease(sb);
    return NULL;
  }
  return sb;
}

// Runs on the recorder's queue. Consumes sb.
static void cfx_recorder_append_audio(CfxMovieRecorder *r, CMSampleBufferRef sb) {
  if (!r.stopping && r.audioInput.readyForMoreMediaData && [r.audioInput appendSampleBuffer:sb]) {
    r.audioBuffers++;
  }
  CFRelease(sb);
}

// Starts the microphone tap. Leaves audioFormat nil, so the movie is video
// only, when the input has no usable format or the engine will not start.
static void cfx_recorder_start_audio(CfxMovieRecorder *r) {
  AVAudioEngine *engine = [AVAudioEngine new];
  AVAudioInputNode *mic = engine.inputNode;
  AVAudioFormat *format = [mic outputFormatForBus:0];
  if (format.sampleRate <= 0 || format.channelCount == 0) {
    cfxlog(@"[movie] microphone has no input format (%@); recording video only", format);
    return;
  }
  __weak CfxMovieRecorder *weak = r;
  [mic installTapOnBus:0
            bufferSize:1024
                format:format
                 block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
                   CfxMovieRecorder *strong = weak;
                   // Nothing before the first frame starts the writer's
                   // session at time zero.
                   if (!strong.started) return;
                   CMSampleBufferRef sb = cfx_audio_sample_buffer(buffer, when, strong.startNs);
                   if (!sb) return;
                   dispatch_async(strong.queue, ^{ cfx_recorder_append_audio(strong, sb); });
                 }];
  NSError *error = nil;
  if (![engine startAndReturnError:&error]) {
    [mic removeTapOnBus:0];
    cfxlog(@"[movie] microphone did not start (%@); recording video only", error);
    return;
  }
  r.engine = engine;
  r.audioFormat = format;
  cfxlog(@"[movie] microphone %@", format);
}

static void cfx_recorder_stop_audio(CfxMovieRecorder *r) {
  if (!r.engine) return;
  [r.engine.inputNode removeTapOnBus:0];
  [r.engine stop];
  r.engine = nil;
}

// Runs on the recorder's queue.
static void cfx_recorder_finish(CfxMovieRecorder *r) {
  if (r.stopping) return;
  r.stopping = YES;
  dispatch_source_cancel(r.timer);
  cfx_recorder_stop_audio(r);
  if (!r.writer || r.frames == 0) {
    cfxlog(@"[movie] stopped before any frame was written");
    [r.writer cancelWriting];
    cfx_send_did_finish(r, cfx_movie_error(@"No camera frames were recorded."));
    return;
  }
  [r.input markAsFinished];
  [r.audioInput markAsFinished];
  [r.writer endSessionAtSourceTime:r.lastTime];
  [r.writer finishWritingWithCompletionHandler:^{
    dispatch_async(r.queue, ^{
      NSError *error = r.writer.status == AVAssetWriterStatusCompleted ? nil : r.writer.error;
      cfx_send_did_finish(r, error);
    });
  }];
}

// MARK: - AVCaptureMovieFileOutput hooks

static IMP cfx_orig_movie_start = NULL;
static IMP cfx_orig_movie_stop = NULL;
static IMP cfx_orig_movie_isRecording = NULL;
static IMP cfx_orig_movie_recordedDuration = NULL;
static IMP cfx_orig_movie_outputFileURL = NULL;

static void cfx_movie_start_hook(id self, SEL _cmd, NSURL *url, id delegate) {
  int cam = cfx_output_vcam_index(self);
  if (cam < 0) {
    ((void (*)(id, SEL, NSURL *, id))cfx_orig_movie_start)(self, _cmd, url, delegate);
    return;
  }
  id primaryConn = nil;
  id secondaryConn = nil;
  BOOL compositing = NO;
  @try {
    compositing = [[self valueForKey:@"multiCamClientCompositingEnabled"] boolValue];
    if (compositing) {
      primaryConn = [self valueForKey:@"multiCamClientCompositingPrimaryConnection"];
    }
  } @catch (NSException *e) {}
  if (primaryConn) {
    int primaryCam = cfx_connection_vcam_index(primaryConn);
    if (primaryCam >= 0) cam = primaryCam;
  }
  if (!primaryConn) primaryConn = cfx_movie_connection_for_cam(self, cam);
  NSArray *conns = nil;
  @try { conns = [self valueForKey:@"connections"]; } @catch (NSException *e) {}
  int secondaryCam = -1;
  for (id conn in conns) {
    int other = cfx_connection_vcam_index(conn);
    if (other < 0 || other == cam) continue;
    secondaryConn = conn;
    secondaryCam = other;
    break;
  }
  BOOL dual = compositing && secondaryCam >= 0;
  int angle = cfx_movie_connection_angle(primaryConn);
  cfxlog(@"[movie] startRecordingToOutputFileURL: %@ delegate=%@ camera=%d secondary=%d "
         @"angle=%d compositing=%d dual=%d",
         url.path, delegate, cam, secondaryCam, angle, compositing, dual);
  CfxMovieRecorder *previous = cfx_recorder_for(self);
  if (previous) {
    dispatch_async(previous.queue, ^{ cfx_recorder_finish(previous); });
  }
  CfxMovieRecorder *r = [CfxMovieRecorder new];
  r.output = self;
  r.cam = cam;
  r.secondaryCam = secondaryCam;
  r.angle = angle;
  r.dualCapture = dual;
  r.primaryConnection = primaryConn;
  r.secondaryConnection = secondaryConn;
  r.delegate = delegate;
  r.url = url;
  r.connections = conns;
  r.queue = dispatch_queue_create("com.vphone.camfix.movie", DISPATCH_QUEUE_SERIAL);
  r.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, r.queue);
  dispatch_source_set_timer(r.timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                            NSEC_PER_SEC / 30, NSEC_PER_MSEC);
  __weak CfxMovieRecorder *weak = r;
  dispatch_source_set_event_handler(r.timer, ^{
    @autoreleasepool {
      CfxMovieRecorder *strong = weak;
      if (strong) cfx_recorder_tick(strong);
    }
  });
  if (cfx_session_has_audio_input(self)) cfx_recorder_start_audio(r);
  cfx_recorder_set(self, r);
  dispatch_resume(r.timer);
}

static void cfx_movie_stop_hook(id self, SEL _cmd) {
  CfxMovieRecorder *r = cfx_recorder_for(self);
  if (!r) {
    ((void (*)(id, SEL))cfx_orig_movie_stop)(self, _cmd);
    return;
  }
  cfxlog(@"[movie] stopRecording after %lu frame(s)", (unsigned long)r.frames);
  dispatch_async(r.queue, ^{ cfx_recorder_finish(r); });
}

static BOOL cfx_movie_isRecording_hook(id self, SEL _cmd) {
  CfxMovieRecorder *r = cfx_recorder_for(self);
  if (r) return r.started && !r.stopping;
  return ((BOOL (*)(id, SEL))cfx_orig_movie_isRecording)(self, _cmd);
}

static CMTime cfx_movie_recordedDuration_hook(id self, SEL _cmd) {
  CfxMovieRecorder *r = cfx_recorder_for(self);
  if (r) return cfx_recorder_duration(r);
  return ((CMTime (*)(id, SEL))cfx_orig_movie_recordedDuration)(self, _cmd);
}

static NSURL *cfx_movie_outputFileURL_hook(id self, SEL _cmd) {
  CfxMovieRecorder *r = cfx_recorder_for(self);
  if (r) return r.url;
  return ((NSURL * (*)(id, SEL)) cfx_orig_movie_outputFileURL)(self, _cmd);
}

static void cfx_swizzle(Class cls, SEL sel, IMP imp, IMP *orig) {
  Method m = class_getInstanceMethod(cls, sel);
  if (!m) {
    cfxlog(@"[movie] -[%s %@] missing", class_getName(cls), NSStringFromSelector(sel));
    return;
  }
  *orig = method_setImplementation(m, imp);
}

void cfx_install_movie_recording_hooks(void) {
  Class cls = NSClassFromString(@"AVCaptureMovieFileOutput");
  if (!cls) {
    cfxlog(@"AVCaptureMovieFileOutput missing");
    return;
  }
  cfx_swizzle(cls, @selector(startRecordingToOutputFileURL:recordingDelegate:),
              (IMP)cfx_movie_start_hook, &cfx_orig_movie_start);
  cfx_swizzle(cls, @selector(stopRecording), (IMP)cfx_movie_stop_hook, &cfx_orig_movie_stop);
  cfx_swizzle(cls, @selector(isRecording), (IMP)cfx_movie_isRecording_hook,
              &cfx_orig_movie_isRecording);
  cfx_swizzle(cls, @selector(recordedDuration), (IMP)cfx_movie_recordedDuration_hook,
              &cfx_orig_movie_recordedDuration);
  cfx_swizzle(cls, @selector(outputFileURL), (IMP)cfx_movie_outputFileURL_hook,
              &cfx_orig_movie_outputFileURL);
  cfx_install_pip_metrics_hook();
  cfxlog(@"installed movie recording hooks");
}

// MARK: - Camera.app's VIDEO mode (iOS 26)
//
// Camera.app on 26.x lists VIDEO only when -[CAMCaptureCapabilities
// isVideoSupported] is set, and -initWithHostProcess: sets the
// _videoSupported ivar it reads from AVGestaltGetBoolAnswer(
// AVGQVideoCameraCapability), which is NO on a guest. Other CameraUI code
// reads the ivar directly, so it is the ivar that is set, once the
// initializer returns and only when the vcam device is there. iOS 27 dropped
// the ivar and lists VIDEO with the camera; this does nothing there.

static IMP cfx_orig_capabilities_init = NULL;

__attribute__((ns_returns_retained))
static id cfx_capabilities_init_hook(id self, SEL _cmd, id hostProcess) {
  typedef id (*Fn)(id, SEL, id);
  id caps = ((Fn)cfx_orig_capabilities_init)(self, _cmd, hostProcess);
  Ivar iv = caps ? class_getInstanceVariable(object_getClass(caps), "_videoSupported") : NULL;
  if (!iv) return caps;
  BOOL *flag = (BOOL *)((char *)(__bridge void *)caps + ivar_getOffset(iv));
  if (!*flag &&
      cfx_vcam_index_for_uid(
          [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo].uniqueID) >= 0) {
    *flag = YES;
    cfxlog(@"[movie] CAMCaptureCapabilities: video supported (vcam device present)");
  }
  return caps;
}

void cfx_install_video_mode_capability(void) {
  Class cls = NSClassFromString(@"CAMCaptureCapabilities");
  if (!cls || !class_getInstanceVariable(cls, "_videoSupported")) return;
  cfx_swizzle(cls, NSSelectorFromString(@"initWithHostProcess:"),
              (IMP)cfx_capabilities_init_hook, &cfx_orig_capabilities_init);
  cfxlog(@"installed CAMCaptureCapabilities video mode hook");
}
