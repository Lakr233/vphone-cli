// Device zoom state for the virtual cameras.
//
// The synthetic AVCaptureFigVideoDevice advertises a zoom range and lets a
// client change -videoZoomFactor / ramp it, but its frames come from the
// shared host frame and Apple's capture graph never runs. These hooks keep a
// per-camera zoom value in libcamfix and drive a local ramp so preview,
// photos, movies and AVCaptureVideoDataOutput frames can crop accordingly.
// The advertised range matches an iPhone (0.5x...25x); real cameras are
// passed straight through to AVFoundation.

#import "CamFixPrivate.h"

#include <math.h>
#include <stdatomic.h>

#define CFX_ZOOM_DEFAULT 1.0
#define CFX_ZOOM_MIN 0.5
#define CFX_ZOOM_MAX 25.0
#define CFX_ZOOM_INTERNAL_MIN 1.0
#define CFX_ZOOM_INTERNAL_MAX 24.0
#define CFX_ZOOM_EPSILON 0.0001
#define CFX_RAMP_TICK_NS (NSEC_PER_SEC / 60)
// Bound a single ramp so a tiny rate (or bad private-ramp duration) cannot
// keep a 60 Hz main-queue timer and its retained device alive indefinitely.
#define CFX_RAMP_MAX_DURATION 60.0

static _Atomic double cfx_zoom_state[VPHONE_VCAM_CAMERA_COUNT] = {
    CFX_ZOOM_DEFAULT, CFX_ZOOM_DEFAULT};
static _Atomic int cfx_ramp_active[VPHONE_VCAM_CAMERA_COUNT] = {0, 0};
static _Atomic uint64_t cfx_ramp_generation[VPHONE_VCAM_CAMERA_COUNT] = {0, 0};

// Main queue only while a ramp is running.
static double cfx_ramp_from[VPHONE_VCAM_CAMERA_COUNT] = {1.0, 1.0};
static double cfx_ramp_to[VPHONE_VCAM_CAMERA_COUNT] = {1.0, 1.0};
static CFAbsoluteTime cfx_ramp_started[VPHONE_VCAM_CAMERA_COUNT] = {0, 0};
static double cfx_ramp_duration[VPHONE_VCAM_CAMERA_COUNT] = {0, 0};

static IMP cfx_orig_set_zoom = NULL;
static IMP cfx_orig_set_zoom_private = NULL;
static IMP cfx_orig_private_ramp = NULL;
static IMP cfx_orig_get_zoom = NULL;
static IMP cfx_orig_min_zoom = NULL;
static IMP cfx_orig_max_zoom = NULL;
static IMP cfx_orig_ramp_zoom = NULL;
static IMP cfx_orig_cancel_ramp = NULL;
static IMP cfx_orig_ramping_zoom = NULL;

static double cfx_zoom_clamp_logical(double z) {
  if (!isfinite(z)) return CFX_ZOOM_DEFAULT;
  if (z < CFX_ZOOM_MIN) return CFX_ZOOM_MIN;
  if (z > CFX_ZOOM_MAX) return CFX_ZOOM_MAX;
  return z;
}

// The original AVFoundation object keeps its old 1x...24x physical state;
// the private setter does not require lockForConfiguration and updates the
// getter/KVO state without throwing for our virtual range.
static double cfx_zoom_clamp_internal(double z) {
  if (!isfinite(z)) return CFX_ZOOM_INTERNAL_MIN;
  if (z < CFX_ZOOM_INTERNAL_MIN) return CFX_ZOOM_INTERNAL_MIN;
  if (z > CFX_ZOOM_INTERNAL_MAX) return CFX_ZOOM_INTERNAL_MAX;
  return z;
}

double cfx_device_zoom_for_camera(int cam) {
  if (!vphone_vcam_index_valid(cam)) return CFX_ZOOM_DEFAULT;
  double z = atomic_load_explicit(&cfx_zoom_state[cam], memory_order_relaxed);
  return cfx_zoom_clamp_logical(z);
}

static int cfx_zoom_camera_index(id device) {
  NSString *uid = nil;
  @try { uid = [device valueForKey:@"uniqueID"]; } @catch (NSException *e) {}
  int cam = cfx_vcam_index_for_uid(uid);
  return vphone_vcam_index_valid(cam) ? cam : -1;
}

static double cfx_zoom_read_original(id device) {
  if (!device || !cfx_orig_get_zoom) return CFX_ZOOM_DEFAULT;
  typedef double (*GetFn)(id, SEL);
  double z = ((GetFn)cfx_orig_get_zoom)(device, @selector(videoZoomFactor));
  if (!isfinite(z)) z = CFX_ZOOM_DEFAULT;
  return z;
}

static void cfx_zoom_store(int cam, double z, const char *why) {
  if (!vphone_vcam_index_valid(cam)) return;
  z = cfx_zoom_clamp_logical(z);
  double old = atomic_exchange_explicit(&cfx_zoom_state[cam], z, memory_order_relaxed);
  if (strcmp(why, "ramp") != 0 && fabs(old - z) >= CFX_ZOOM_EPSILON) {
    cfxlog(@"[zoom] cam=%d %s %.3f -> %.3f", cam, why, old, z);
  }
}

static void cfx_zoom_apply_original(id device, double logical) {
  if (!device || !cfx_orig_set_zoom_private) return;
  typedef void (*SetFn)(id, SEL, double);
  ((SetFn)cfx_orig_set_zoom_private)(
      device, NSSelectorFromString(@"_setVideoZoomFactor:"), cfx_zoom_clamp_internal(logical));
}

// Runs on the main queue. Schedules its own next tick until duration ends or
// a newer set/ramp/cancel bumps the per-camera generation.
static void cfx_zoom_ramp_step(id device, int cam, uint64_t generation) {
  if (!vphone_vcam_index_valid(cam)) return;
  if (atomic_load_explicit(&cfx_ramp_generation[cam], memory_order_acquire) != generation) return;

  CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - cfx_ramp_started[cam];
  double progress = cfx_ramp_duration[cam] > 0.0 ? elapsed / cfx_ramp_duration[cam] : 1.0;
  if (progress < 0.0) progress = 0.0;
  if (progress >= 1.0) progress = 1.0;

  // Smooth acceleration/deceleration like a camera's ramp-to-zoom.
  double eased = progress * progress * (3.0 - 2.0 * progress);
  double value = cfx_ramp_from[cam] + (cfx_ramp_to[cam] - cfx_ramp_from[cam]) * eased;
  if (progress >= 1.0) value = cfx_ramp_to[cam];

  value = cfx_zoom_clamp_logical(value);
  cfx_zoom_apply_original(device, value);
  cfx_zoom_store(cam, value, progress >= 1.0 ? "ramp-end" : "ramp");

  if (progress >= 1.0) {
    if (atomic_exchange_explicit(&cfx_ramp_active[cam], 0, memory_order_relaxed)) {
      cfxlog(@"[zoom] cam=%d ramp finished at %.3f", cam, value);
    }
    return;
  }
  uint64_t gen = generation;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, CFX_RAMP_TICK_NS),
                 dispatch_get_main_queue(), ^{
                   cfx_zoom_ramp_step(device, cam, gen);
                 });
}

static void cfx_zoom_start_ramp_on_main(id device, int cam, double target, double rate,
                                         double requested_duration) {
  if (!vphone_vcam_index_valid(cam)) return;
  target = cfx_zoom_clamp_logical(target);

  uint64_t generation =
      atomic_fetch_add_explicit(&cfx_ramp_generation[cam], 1, memory_order_acq_rel) + 1;
  double from = cfx_device_zoom_for_camera(cam);
  double distance = fabs(target - from);
  double duration = 0.0;
  if (isfinite(requested_duration) && requested_duration > 0.0) {
    duration = requested_duration;
  } else if (isfinite(rate) && rate > 0.0) {
    duration = distance / rate;
  }
  if (!isfinite(duration) || duration < 0.0) duration = 0.0;
  if (duration > CFX_RAMP_MAX_DURATION) duration = CFX_RAMP_MAX_DURATION;
  if (duration <= 0.001 || distance < CFX_ZOOM_EPSILON) {
    cfx_zoom_apply_original(device, target);
    atomic_store_explicit(&cfx_ramp_active[cam], 0, memory_order_relaxed);
    cfx_zoom_store(cam, target, "ramp-immediate");
    return;
  }

  cfx_ramp_from[cam] = from;
  cfx_ramp_to[cam] = target;
  cfx_ramp_started[cam] = CFAbsoluteTimeGetCurrent();
  cfx_ramp_duration[cam] = duration;
  atomic_store_explicit(&cfx_ramp_active[cam], 1, memory_order_relaxed);
  cfxlog(@"[zoom] cam=%d ramp %.3f -> %.3f rate=%.3f duration=%.3f gen=%llu",
         cam, from, target, rate, cfx_ramp_duration[cam],
         (unsigned long long)generation);
  cfx_zoom_ramp_step(device, cam, generation);
}

// Camera.app and ordinary clients use public/private setters plus a private
// ramp entry point (observed on iOS 27.3); all three update the same state.
static void cfx_set_zoom_hook(id self, SEL _cmd, double factor) {
  typedef void (*SetFn)(id, SEL, double);
  if (!cfx_orig_set_zoom) return;
  int cam = cfx_zoom_camera_index(self);
  if (cam < 0) {
    ((SetFn)cfx_orig_set_zoom)(self, _cmd, factor);
    return;
  }
  // Keep the lockForConfiguration check of the public entry point.
  ((SetFn)cfx_orig_set_zoom)(self, _cmd, cfx_zoom_clamp_internal(factor));
  atomic_fetch_add_explicit(&cfx_ramp_generation[cam], 1, memory_order_acq_rel);
  atomic_store_explicit(&cfx_ramp_active[cam], 0, memory_order_relaxed);
  cfx_zoom_store(cam, factor, "set");
}

static void cfx_set_zoom_private_hook(id self, SEL _cmd, double factor) {
  typedef void (*SetFn)(id, SEL, double);
  if (!cfx_orig_set_zoom_private) return;
  int cam = cfx_zoom_camera_index(self);
  if (cam < 0) {
    ((SetFn)cfx_orig_set_zoom_private)(self, _cmd, factor);
    return;
  }
  ((SetFn)cfx_orig_set_zoom_private)(self, _cmd, cfx_zoom_clamp_internal(factor));
  atomic_fetch_add_explicit(&cfx_ramp_generation[cam], 1, memory_order_acq_rel);
  atomic_store_explicit(&cfx_ramp_active[cam], 0, memory_order_relaxed);
  cfx_zoom_store(cam, factor, "set-private");
}

static void cfx_ramp_zoom_hook(id self, SEL _cmd, double factor, float rate) {
  typedef void (*RampFn)(id, SEL, double, float);
  int cam = cfx_zoom_camera_index(self);
  if (cam < 0 || !isfinite(factor) || !isfinite(rate) || rate <= 0.0f) {
    // Let AVFoundation reject invalid arguments and unlocked devices as it
    // does for a real camera.
    if (cfx_orig_ramp_zoom) ((RampFn)cfx_orig_ramp_zoom)(self, _cmd, factor, rate);
    return;
  }
  // The public setter enforces lockForConfiguration:; keep that precondition
  // without starting a second, AVFoundation-owned ramp.
  if (!cfx_orig_set_zoom) return;
  typedef void (*SetFn)(id, SEL, double);
  ((SetFn)cfx_orig_set_zoom)(self, @selector(setVideoZoomFactor:),
                             cfx_zoom_clamp_internal(cfx_device_zoom_for_camera(cam)));
  __strong id device = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    cfx_zoom_start_ramp_on_main(device, cam, factor, (double)rate, 0.0);
  });
}

// Type encoding: v44@0:8d16f24d28i36i40.
static void cfx_private_ramp_zoom_hook(id self, SEL _cmd, double factor, float rate,
                                       double duration, int rampType, int rampTuning) {
  int cam = cfx_zoom_camera_index(self);
  BOOL valid = isfinite(factor) && isfinite(rate) && isfinite(duration) &&
               (duration > 0.0 || rate > 0.0f);
  if (cam < 0 || !valid) {
    if (cfx_orig_private_ramp) {
      typedef void (*Fn)(id, SEL, double, float, double, int, int);
      ((Fn)cfx_orig_private_ramp)(self, _cmd, factor, rate, duration, rampType, rampTuning);
    }
    return;
  }
  cfxlog(@"[zoom] cam=%d private-ramp target=%.3f rate=%.3f duration=%.3f type=%d tuning=%d",
         cam, factor, (double)rate, duration, rampType, rampTuning);
  __strong id device = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    cfx_zoom_start_ramp_on_main(device, cam, factor, rate, duration);
  });
}

static void cfx_cancel_zoom_ramp_hook(id self, SEL _cmd) {
  int cam = cfx_zoom_camera_index(self);
  if (cam >= 0) {
    atomic_fetch_add_explicit(&cfx_ramp_generation[cam], 1, memory_order_acq_rel);
    if (atomic_exchange_explicit(&cfx_ramp_active[cam], 0, memory_order_relaxed)) {
      cfxlog(@"[zoom] cam=%d ramp cancelled at %.3f", cam, cfx_device_zoom_for_camera(cam));
    }
  }
  if (cfx_orig_cancel_ramp) {
    typedef void (*CancelFn)(id, SEL);
    ((CancelFn)cfx_orig_cancel_ramp)(self, _cmd);
  }
}

static BOOL cfx_is_ramping_zoom_hook(id self, SEL _cmd) {
  int cam = cfx_zoom_camera_index(self);
  if (cam >= 0) return atomic_load_explicit(&cfx_ramp_active[cam], memory_order_relaxed) != 0;
  if (cfx_orig_ramping_zoom) {
    typedef BOOL (*GetFn)(id, SEL);
    return ((GetFn)cfx_orig_ramping_zoom)(self, _cmd);
  }
  return NO;
}

static double cfx_get_zoom_hook(id self, SEL _cmd) {
  int cam = cfx_zoom_camera_index(self);
  if (cam >= 0) return cfx_device_zoom_for_camera(cam);
  if (!cfx_orig_get_zoom) return CFX_ZOOM_DEFAULT;
  typedef double (*GetFn)(id, SEL);
  return ((GetFn)cfx_orig_get_zoom)(self, _cmd);
}

static double cfx_min_zoom_hook(id self, SEL _cmd) {
  if (cfx_zoom_camera_index(self) >= 0) return CFX_ZOOM_MIN;
  if (!cfx_orig_min_zoom) return CFX_ZOOM_INTERNAL_MIN;
  typedef double (*GetFn)(id, SEL);
  return ((GetFn)cfx_orig_min_zoom)(self, _cmd);
}

static double cfx_max_zoom_hook(id self, SEL _cmd) {
  if (cfx_zoom_camera_index(self) >= 0) return CFX_ZOOM_MAX;
  if (!cfx_orig_max_zoom) return CFX_ZOOM_INTERNAL_MAX;
  typedef double (*GetFn)(id, SEL);
  return ((GetFn)cfx_orig_max_zoom)(self, _cmd);
}

void cfx_zoom_note_device(id device) {
  int cam = cfx_zoom_camera_index(device);
  if (cam < 0) return;
  // setActiveFormat: with resetZoomAndFrameRates:YES replaces the zoom state;
  // stop any ramp queued against the old state so its next tick cannot
  // overwrite the reset value.
  atomic_fetch_add_explicit(&cfx_ramp_generation[cam], 1, memory_order_acq_rel);
  atomic_store_explicit(&cfx_ramp_active[cam], 0, memory_order_relaxed);
  cfx_zoom_store(cam, cfx_zoom_read_original(device), "device-reset");
}

static BOOL cfx_zoom_private_ramp_types_ok(Method method) {
  const char *encoding = method ? method_getTypeEncoding(method) : NULL;
  if (!encoding) return NO;
  @try {
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:encoding];
    static const char *arguments[] = {"@", ":", "d", "f", "d", "i", "i"};
    if (!signature || signature.numberOfArguments != 7 ||
        strcmp(signature.methodReturnType, "v") != 0) {
      return NO;
    }
    for (NSUInteger i = 0; i < 7; i++) {
      const char *type = [signature getArgumentTypeAtIndex:i];
      if (!type || strcmp(type, arguments[i]) != 0) return NO;
    }
    return YES;
  } @catch (NSException *e) {
    return NO;
  }
}

void cfx_install_zoom_hooks(void) {
  Class cls = NSClassFromString(@"AVCaptureFigVideoDevice");
  if (!cls) {
    cfxlog(@"[zoom] AVCaptureFigVideoDevice missing");
    return;
  }
  Method mGet = class_getInstanceMethod(cls, @selector(videoZoomFactor));
  if (mGet) {
    cfx_orig_get_zoom = method_getImplementation(mGet);
    method_setImplementation(mGet, (IMP)cfx_get_zoom_hook);
  }
  Method mMin = class_getInstanceMethod(cls, @selector(minAvailableVideoZoomFactor));
  if (mMin) {
    cfx_orig_min_zoom = method_getImplementation(mMin);
    method_setImplementation(mMin, (IMP)cfx_min_zoom_hook);
  }
  Method mMax = class_getInstanceMethod(cls, @selector(maxAvailableVideoZoomFactor));
  if (mMax) {
    cfx_orig_max_zoom = method_getImplementation(mMax);
    method_setImplementation(mMax, (IMP)cfx_max_zoom_hook);
  }

  Method mSet = class_getInstanceMethod(cls, @selector(setVideoZoomFactor:));
  if (mSet) {
    cfx_orig_set_zoom = method_setImplementation(mSet, (IMP)cfx_set_zoom_hook);
  }
  SEL privateSel = NSSelectorFromString(@"_setVideoZoomFactor:");
  Method mSetPrivate = class_getInstanceMethod(cls, privateSel);
  if (mSetPrivate) {
    cfx_orig_set_zoom_private =
        method_setImplementation(mSetPrivate, (IMP)cfx_set_zoom_private_hook);
  }
  SEL privateRampSel =
      NSSelectorFromString(@"_rampToVideoZoomFactor:withRate:duration:rampType:rampTuning:");
  Method mRampPrivate = class_getInstanceMethod(cls, privateRampSel);
  if (mRampPrivate && cfx_zoom_private_ramp_types_ok(mRampPrivate)) {
    cfx_orig_private_ramp =
        method_setImplementation(mRampPrivate, (IMP)cfx_private_ramp_zoom_hook);
  } else if (mRampPrivate) {
    cfxlog(@"[zoom] private ramp method has unexpected types (%s); not hooking",
           method_getTypeEncoding(mRampPrivate) ?: "(null)");
  }
  Method mRamp = class_getInstanceMethod(cls, @selector(rampToVideoZoomFactor:withRate:));
  if (mRamp) {
    cfx_orig_ramp_zoom = method_setImplementation(mRamp, (IMP)cfx_ramp_zoom_hook);
  }
  Method mCancel = class_getInstanceMethod(cls, @selector(cancelVideoZoomRamp));
  if (mCancel) {
    cfx_orig_cancel_ramp = method_setImplementation(mCancel, (IMP)cfx_cancel_zoom_ramp_hook);
  }
  Method mRamping = class_getInstanceMethod(cls, @selector(isRampingVideoZoom));
  if (mRamping) {
    cfx_orig_ramping_zoom =
        method_setImplementation(mRamping, (IMP)cfx_is_ramping_zoom_hook);
  }
  cfxlog(@"[zoom] installed range %.1f..%.1f get=%p set=%p privateSet=%p privateRamp=%p ramp=%p cancel=%p ramping=%p",
         CFX_ZOOM_MIN, CFX_ZOOM_MAX, mGet, mSet, mSetPrivate, mRampPrivate, mRamp, mCancel,
         mRamping);
}
