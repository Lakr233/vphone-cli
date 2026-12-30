// Frames delivered straight to AVCaptureVideoDataOutput delegates of vcam
// sessions whose capture graph never runs.

#import "CamFixPrivate.h"
#include <stdatomic.h>
#include "CamFixFrameGeometry.h"
#include "CamFixSessionReference.h"

// MARK: - client-side video delivery for vcam sessions
//
// When a session's capture graph never runs, its AVCaptureVideoDataOutput
// delegates starve. Deliver the shared-layer sample directly to the
// delegate on the output's own callback queue — the same pattern as the
// photo delivery path. In this VM the synthetic source is the only camera,
// so any vcam session's data output is ours. Stops while the graph
// delivers (see cfx_graph_is_delivering).

static NSHashTable *cfx_vcam_sessions = nil;  // weak, guarded
static pthread_mutex_t cfx_vcam_sessions_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t cfx_video_deliver_count = 0;
static _Atomic uint64_t cfx_video_deliver_ok = 0;
static _Atomic int cfx_video_deliver_logged = 0;

// Also arms the 30 Hz pump: a session with a data output and no preview
// layer would otherwise never start it.
void cfx_track_vcam_session(id __unsafe_unretained candidate) {
  id session = cfx_load_live_session(candidate);
  if (!session) return;
  BOOL added = NO;
  pthread_mutex_lock(&cfx_vcam_sessions_lock);
  if (!cfx_vcam_sessions) cfx_vcam_sessions = [NSHashTable weakObjectsHashTable];
  if (![cfx_vcam_sessions containsObject:session]) {
    [cfx_vcam_sessions addObject:session];
    added = YES;
  }
  pthread_mutex_unlock(&cfx_vcam_sessions_lock);
  if (!added) return;
  cfxlog(@"[video delivery] tracking session %p", session);
  dispatch_async(dispatch_get_main_queue(), ^{ cfx_preview_start_timer(); });
}

void cfx_untrack_vcam_session(id __unsafe_unretained candidate) {
  id session = cfx_load_live_session(candidate);
  if (!session) return;
  pthread_mutex_lock(&cfx_vcam_sessions_lock);
  [cfx_vcam_sessions removeObject:session];
  pthread_mutex_unlock(&cfx_vcam_sessions_lock);
}

BOOL cfx_has_vcam_sessions(void) {
  pthread_mutex_lock(&cfx_vcam_sessions_lock);
  NSArray *sessions = cfx_vcam_sessions.allObjects;
  pthread_mutex_unlock(&cfx_vcam_sessions_lock);
  for (AVCaptureSession *sess in sessions) {
    if (cfx_session_is_vcam_running(sess) && cfx_session_vcam_index(sess) >= 0) {
      return YES;
    }
  }
  return NO;
}

// MARK: - per-connection frame shape

// The pixel format the client asked for; the data plane produces BGRA or
// 420v, so a 420f request gets 420v (logged once).
static uint32_t cfx_output_pixel_format(id out) {
  NSDictionary *settings = nil;
  @try { settings = [out valueForKey:@"videoSettings"]; } @catch (NSException *e) {}
  uint32_t want = [settings[(NSString *)kCVPixelBufferPixelFormatTypeKey] unsignedIntValue];
  if (want == VCC_FMT_BGRA) return VCC_FMT_BGRA;
  if (want == VCC_FMT_420V || want == VCC_FMT_420F) {
    static int logged = 0;
    if (want == VCC_FMT_420F && logged++ == 0) {
      cfxlog(@"[video delivery] client asked for 420f; delivering 420v");
    }
    return VCC_FMT_420V;
  }
  return VCC_FMT_BGRA;
}

// Clockwise angle the connection wants, 0 being the landscape frame.
static int cfx_connection_angle(id conn) {
  double a = 0;
  @try { a = [[conn valueForKey:@"videoRotationAngle"] doubleValue]; } @catch (NSException *e) {}
  return ((int)lround(a / 90.0) & 3) * 90;
}

// Dimensions reported in AVCaptureVideoDataOutput.videoSettings (already
// oriented for the output's connection by AVFoundation); 0 x 0 when absent.
static void cfx_output_settings_size(id out, uint32_t *w, uint32_t *h) {
  *w = 0;
  *h = 0;
  NSDictionary *settings = nil;
  @try { settings = [out valueForKey:@"videoSettings"]; } @catch (NSException *e) {}
  if (![settings isKindOfClass:[NSDictionary class]]) return;
  id wObj = settings[(NSString *)kCVPixelBufferWidthKey];
  id hObj = settings[(NSString *)kCVPixelBufferHeightKey];
  if ([wObj respondsToSelector:@selector(unsignedIntValue)] &&
      [hObj respondsToSelector:@selector(unsignedIntValue)]) {
    *w = [wObj unsignedIntValue];
    *h = [hObj unsignedIntValue];
  }
}

// Landscape size a session preset delivers on a real camera; 0 x 0 when the
// preset does not pin one (Photo, High, InputPriority).
static void cfx_preset_size(id out, uint32_t *w, uint32_t *h) {
  NSString *preset = nil;
  @try { preset = [[out valueForKey:@"session"] valueForKey:@"sessionPreset"]; }
  @catch (NSException *e) {}
  static NSDictionary *sizes = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    sizes = @{
      AVCaptureSessionPresetLow: @[@192, @144],
      AVCaptureSessionPreset352x288: @[@352, @288],
      AVCaptureSessionPresetMedium: @[@480, @360],
      AVCaptureSessionPreset640x480: @[@640, @480],
      AVCaptureSessionPreset1280x720: @[@1280, @720],
      AVCaptureSessionPreset1920x1080: @[@1920, @1080],
      AVCaptureSessionPresetiFrame960x540: @[@960, @540],
      AVCaptureSessionPresetiFrame1280x720: @[@1280, @720],
    };
  });
  NSArray *wh = preset ? sizes[preset] : nil;
  *w = [wh[0] unsignedIntValue];
  *h = [wh[1] unsignedIntValue];
}

// Active device format dimensions for the connection's (or session's) vcam
// device, in unrotated sensor orientation; 0 x 0 when unavailable.
static void cfx_active_format_size(id out, id conn, uint32_t *w, uint32_t *h) {
  *w = 0;
  *h = 0;
  Class devInputCls = NSClassFromString(@"AVCaptureDeviceInput");
  if (!devInputCls) return;
  id dev = nil;
  @try {
    for (id port in [conn valueForKey:@"inputPorts"]) {
      id inp = [port valueForKey:@"input"];
      if (![inp isKindOfClass:devInputCls]) continue;
      id candidate = [inp valueForKey:@"device"];
      if (cfx_vcam_index_for_uid([candidate valueForKey:@"uniqueID"]) >= 0) {
        dev = candidate;
        break;
      }
    }
    if (!dev) {
      id sess = [out valueForKey:@"session"];
      for (id inp in [sess valueForKey:@"inputs"]) {
        if (![inp isKindOfClass:devInputCls]) continue;
        id candidate = [inp valueForKey:@"device"];
        if (cfx_vcam_index_for_uid([candidate valueForKey:@"uniqueID"]) >= 0) {
          dev = candidate;
          break;
        }
      }
    }
    id fmt = [dev valueForKey:@"activeFormat"];
    if (fmt && [fmt respondsToSelector:@selector(formatDescription)]) {
      CMFormatDescriptionRef desc =
          ((CMFormatDescriptionRef (*)(id, SEL))objc_msgSend)(fmt, @selector(formatDescription));
      if (desc) {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(desc);
        if (dims.width > 0 && dims.height > 0) {
          *w = (uint32_t)dims.width;
          *h = (uint32_t)dims.height;
        }
      }
    }
  } @catch (NSException *e) {}
}

static void cfx_target_size_for(id out, id conn, int angle, uint32_t *tw, uint32_t *th,
                                uint32_t *swOut, uint32_t *shOut,
                                uint32_t *pwOut, uint32_t *phOut) {
  uint32_t sw = 0, sh = 0, pw = 0, ph = 0, aw = 0, ah = 0;
  cfx_output_settings_size(out, &sw, &sh);
  cfx_preset_size(out, &pw, &ph);
  cfx_active_format_size(out, conn, &aw, &ah);
  cfx_resolve_target_size(sw, sh, pw, ph, aw, ah, angle, tw, th);
  if (swOut) *swOut = sw;
  if (shOut) *shOut = sh;
  if (pwOut) *pwOut = pw;
  if (phOut) *phOut = ph;
}

static id cfx_first_video_connection(id out) {
  NSArray *conns = nil;
  @try { conns = [out valueForKey:@"connections"]; } @catch (NSException *e) {}
  return conns.firstObject;
}

// The size this output's frames will have: videoSettings / preset / active
// format turned for the connection, or the portrait / landscape crop of the
// frame of the camera the output is bound to.
BOOL cfx_output_frame_size(id out, uint32_t *w, uint32_t *h) {
  uint32_t tw = 0, th = 0, fw = 0, fh = 0;
  id conn = cfx_first_video_connection(out);
  int angle = cfx_connection_angle(conn);
  cfx_target_size_for(out, conn, angle, &tw, &th, NULL, NULL, NULL, NULL);
  int cam = cfx_output_vcam_index(out);
  if (cam < 0 || !cfx_shm_frame_size(cam, &fw, &fh)) return NO;
  cfx_frame_plan_t plan;
  double extra = [cfx_overrides()[@"zoom"] doubleValue];
  if (!(extra >= 1.0)) extra = 1.0;
  double zoom = cfx_device_zoom_for_camera(cam) * extra;
  if (cfx_frame_plan(fw, fh, tw, th, angle, zoom, &plan) != 0) {
    return NO;
  }
  *w = plan.out_w;
  *h = plan.out_h;
  return YES;
}

// Per-connection in-flight token used to honor alwaysDiscardsLateVideoFrames:
// while the client's callback queue is busy processing a frame, late ticks are
// dropped before allocating/scaling another IOSurface.
@interface CfxVideoConnectionGate : NSObject {
 @public
  _Atomic int inFlight;
}
@end

@implementation CfxVideoConnectionGate
@end

static const char kCFXConnectionGateKey = 0;
static pthread_mutex_t cfx_conn_gate_lock = PTHREAD_MUTEX_INITIALIZER;

static CfxVideoConnectionGate *cfx_gate_for_connection(id conn) {
  pthread_mutex_lock(&cfx_conn_gate_lock);
  CfxVideoConnectionGate *gate = objc_getAssociatedObject(conn, &kCFXConnectionGateKey);
  if (!gate) {
    gate = [[CfxVideoConnectionGate alloc] init];
    objc_setAssociatedObject(conn, &kCFXConnectionGateKey, gate,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  pthread_mutex_unlock(&cfx_conn_gate_lock);
  return gate;
}

static CMSampleBufferRef cfx_build_cmsb_for(int cam, id out, id conn) {
  NSDictionary *ov = cfx_overrides();
  uint32_t fmt = cfx_output_pixel_format(out);
  int angle = cfx_connection_angle(conn);
  BOOL mirror = NO;
  @try { mirror = [[conn valueForKey:@"videoMirrored"] boolValue]; } @catch (NSException *e) {}
  if (ov[@"mirror"]) mirror = [ov[@"mirror"] boolValue];
  int turns = [ov[@"turns"] intValue];
  double extra = [ov[@"zoom"] doubleValue];
  if (!(extra >= 1.0)) extra = 1.0;
  double zoom = cfx_device_zoom_for_camera(cam) * extra;
  uint32_t tw = 0, th = 0, sw = 0, sh = 0, pw = 0, ph = 0;
  cfx_target_size_for(out, conn, angle, &tw, &th, &sw, &sh, &pw, &ph);

  uint32_t w = 0, h = 0;
  CMSampleBufferRef sb =
      cfx_build_oriented_cmsb(cam, fmt, tw, th, angle, zoom, turns, mirror, &w, &h);
  // Override `dumpFrame`: every 3 s, save what the client receives.
  static CFAbsoluteTime dumpedAt = 0;
  if (sb && [ov[@"dumpFrame"] boolValue] && CFAbsoluteTimeGetCurrent() - dumpedAt > 3) {
    dumpedAt = CFAbsoluteTimeGetCurrent();
    CGImageRef img = vcc_cgimage_from_pixel_buffer(CMSampleBufferGetImageBuffer(sb));
    NSData *jpg = cfx_jpeg_from_cgimage(img);
    if (img) CGImageRelease(img);
    [jpg writeToFile:@VPHONE_VCAM_DIRECTORY "/delivered.jpg" atomically:YES];
  }
  static uint64_t shapeKey = 0;
  uint64_t key = ((uint64_t)fmt << 32) ^ ((uint64_t)(angle & 0x3ff) << 20) ^
                 ((uint64_t)(turns & 3) << 16) ^ ((uint64_t)mirror << 15) ^
                 ((uint64_t)w << 40) ^ (uint64_t)h;
  if (sb && key != shapeKey) {
    shapeKey = key;
    cfxlog(@"[video delivery] shape fmt=%.4s settings=%ux%u preset=%ux%u angle=%d turns=%d mirror=%d zoom=%.2f -> %ux%u",
           (char *)&(uint32_t){CFSwapInt32HostToBig(fmt)}, sw, sh, pw, ph, angle, turns & 3,
           mirror, zoom, w, h);
  }
  return sb;
}

void cfx_deliver_video_frames_once(void) {
  pthread_mutex_lock(&cfx_vcam_sessions_lock);
  NSArray *sessions = cfx_vcam_sessions.allObjects;
  pthread_mutex_unlock(&cfx_vcam_sessions_lock);
  if (sessions.count == 0 || cfx_graph_is_delivering()) return;
  Class dataOutCls = NSClassFromString(@"AVCaptureVideoDataOutput");
  if (!dataOutCls) return;

  for (id sess in sessions) {
    if (!cfx_session_is_vcam_running(sess)) continue;
    if (cfx_session_vcam_index(sess) < 0) continue;
    NSArray *outputs = nil;
    @try { outputs = [sess valueForKey:@"outputs"]; } @catch (NSException *e) { continue; }
    for (id out in outputs) {
      if (![out isKindOfClass:dataOutCls]) continue;
      id delegate = nil;
      dispatch_queue_t q = nil;
      @try { delegate = [out valueForKey:@"sampleBufferDelegate"]; } @catch (NSException *e) {}
      @try { q = [out valueForKey:@"sampleBufferCallbackQueue"]; } @catch (NSException *e) {}
      if (!delegate) continue;
      BOOL discardLate = YES;
      @try {
        id flag = [out valueForKey:@"alwaysDiscardsLateVideoFrames"];
        if (flag) discardLate = [flag boolValue];
      } @catch (NSException *e) {}
      NSArray *conns = nil;
      @try { conns = [out valueForKey:@"connections"]; } @catch (NSException *e) {}
      for (id conn in conns) {
        BOOL enabled = NO;
        @try { enabled = [[conn valueForKey:@"enabled"] boolValue]; } @catch (NSException *e) {}
        if (!enabled) continue;
        BOOL active = YES;
        @try {
          id flag = [conn valueForKey:@"active"];
          if (flag) active = [flag boolValue];
        } @catch (NSException *e) {}
        if (!active) continue;
        int cam = cfx_connection_vcam_index(conn);
        if (cam < 0) cam = cfx_session_vcam_index(sess);
        if (cam < 0) continue;
        CfxVideoConnectionGate *gate = discardLate ? cfx_gate_for_connection(conn) : nil;
        if (gate) {
          int expected = 0;
          if (!atomic_compare_exchange_strong_explicit(&gate->inFlight, &expected, 1,
                                                       memory_order_acq_rel,
                                                       memory_order_relaxed)) {
            continue;
          }
        }
        CMSampleBufferRef sb = cfx_build_cmsb_for(cam, out, conn);
        if (!sb) {
          if (gate) atomic_store_explicit(&gate->inFlight, 0, memory_order_release);
          continue;
        }
        cfx_video_deliver_count++;
        dispatch_async(q ?: dispatch_get_main_queue(), ^{
          @autoreleasepool {
            @try {
              ((void (*)(id, SEL, id, CMSampleBufferRef, id))objc_msgSend)(
                  delegate,
                  @selector(captureOutput:didOutputSampleBuffer:fromConnection:),
                  out,
                  sb,
                  conn);
              cfx_video_deliver_ok++;
            } @catch (NSException *e) {
              if (cfx_video_deliver_logged++ < 8) {
                cfxlog(@"[video delivery] delegate exception: %@", e);
              }
            }
            CFRelease(sb);
            if (gate) atomic_store_explicit(&gate->inFlight, 0, memory_order_release);
          }
        });
      }
    }
  }
  if (cfx_video_deliver_count && (cfx_video_deliver_count % 90) == 1) {
    cfxlog(@"[video delivery] attempted=%llu ok=%llu",
           (unsigned long long)cfx_video_deliver_count,
           (unsigned long long)cfx_video_deliver_ok);
  }
}
