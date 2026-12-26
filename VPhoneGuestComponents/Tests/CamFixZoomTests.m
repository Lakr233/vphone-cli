// Host proof harness for the virtual-camera zoom hooks in CamFixZoom.m.
// Build/run:  make -C VPhoneGuestComponents test-camfix-zoom
//
// The executable links only Foundation, so the AVCaptureFigVideoDevice class
// below stands in for AVFoundation's synthetic device on the host.

#import "CamFixPrivate.h"

#include <math.h>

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

void cfxlog(NSString *fmt, ...) {
  (void)fmt;
}

CFX_HIDDEN int cfx_vcam_index_for_uid(NSString *uid) {
  if ([uid isEqualToString:@"vphone:vcam:0"]) return VPHONE_VCAM_CAMERA_BACK;
  if ([uid isEqualToString:@"vphone:vcam:1"]) return VPHONE_VCAM_CAMERA_FRONT;
  return -1;
}

@interface AVCaptureFigVideoDevice : NSObject
@property (nonatomic, copy) NSString *uniqueID;
@property (nonatomic) double minZoom;
@property (nonatomic) double maxZoom;
@property (nonatomic) int setCalls;
@property (nonatomic) int privateSetCalls;
@property (nonatomic) int rampCalls;
@property (nonatomic) int privateRampCalls;
@property (nonatomic) int cancelCalls;
@property (nonatomic) double lastRampFactor;
@property (nonatomic) float lastRampRate;
@end

@implementation AVCaptureFigVideoDevice {
  double _originalZoom;
  BOOL _originalRamping;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _uniqueID = @"host:real-camera";
    _minZoom = 1.0;
    _maxZoom = 24.0;
    _originalZoom = 1.0;
  }
  return self;
}

- (void)testSetOriginalZoom:(double)zoom {
  _originalZoom = zoom;
}

- (double)testOriginalZoom {
  return _originalZoom;
}

- (double)videoZoomFactor {
  return _originalZoom;
}

- (void)setVideoZoomFactor:(double)factor {
  self.setCalls++;
  _originalZoom = factor;
}

- (void)_setVideoZoomFactor:(double)factor {
  self.privateSetCalls++;
  _originalZoom = factor;
}

- (double)minAvailableVideoZoomFactor {
  return self.minZoom;
}

- (double)maxAvailableVideoZoomFactor {
  return self.maxZoom;
}

- (void)rampToVideoZoomFactor:(double)factor withRate:(float)rate {
  self.rampCalls++;
  self.lastRampFactor = factor;
  self.lastRampRate = rate;
  if (!isfinite(factor) || !isfinite(rate) || rate <= 0.0f) {
    @throw [NSException exceptionWithName:NSInvalidArgumentException
                                   reason:@"rate must be positive and finite"
                                 userInfo:nil];
  }
  _originalZoom = factor;
  _originalRamping = YES;
}

- (void)_rampToVideoZoomFactor:(double)factor
                      withRate:(float)rate
                      duration:(double)duration
                      rampType:(int)rampType
                     rampTuning:(int)rampTuning {
  (void)factor;
  (void)rate;
  (void)duration;
  (void)rampType;
  (void)rampTuning;
  self.privateRampCalls++;
}

- (void)cancelVideoZoomRamp {
  self.cancelCalls++;
  _originalRamping = NO;
}

- (BOOL)isRampingVideoZoom {
  return _originalRamping;
}

@end

static void run_loop_for(double seconds) {
  NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
  [[NSRunLoop currentRunLoop] runUntilDate:until];
}

static double current_zoom(int cam) {
  return cfx_device_zoom_for_camera(cam);
}

int main(void) {
  @autoreleasepool {
    AVCaptureFigVideoDevice *back = [[AVCaptureFigVideoDevice alloc] init];
    back.uniqueID = @"vphone:vcam:0";
    AVCaptureFigVideoDevice *front = [[AVCaptureFigVideoDevice alloc] init];
    front.uniqueID = @"vphone:vcam:1";
    AVCaptureFigVideoDevice *real = [[AVCaptureFigVideoDevice alloc] init];
    real.uniqueID = @"host:real-camera";

    cfx_install_zoom_hooks();

    // Invalid camera indices keep the documented default.
    CHECK(current_zoom(-1) == 1.0, "invalid camera index -1 returned %f", current_zoom(-1));
    CHECK(current_zoom(VPHONE_VCAM_CAMERA_COUNT) == 1.0, "invalid camera index 2 returned %f",
          current_zoom(VPHONE_VCAM_CAMERA_COUNT));

    // The synthetic device advertises and clamps the logical 0.5x...25x range.
    CHECK([back minAvailableVideoZoomFactor] == 0.5, "min zoom %f",
          [back minAvailableVideoZoomFactor]);
    CHECK([back maxAvailableVideoZoomFactor] == 25.0, "max zoom %f",
          [back maxAvailableVideoZoomFactor]);
    [back setVideoZoomFactor:0.1];
    CHECK([back videoZoomFactor] == 0.5, "low clamp returned %f", [back videoZoomFactor]);
    CHECK(current_zoom(0) == 0.5, "low clamp state %f", current_zoom(0));
    CHECK([back testOriginalZoom] == 1.0, "internal low clamp %f", [back testOriginalZoom]);
    [back setVideoZoomFactor:100.0];
    CHECK([back videoZoomFactor] == 25.0, "high clamp returned %f", [back videoZoomFactor]);
    CHECK(current_zoom(0) == 25.0, "high clamp state %f", current_zoom(0));
    CHECK([back testOriginalZoom] == 24.0, "internal high clamp %f", [back testOriginalZoom]);
    [back setVideoZoomFactor:NAN];
    CHECK([back videoZoomFactor] == 1.0, "NaN clamp returned %f", [back videoZoomFactor]);

    // The private setter updates the same state and keeps AVFoundation's
    // internal 1...24 bounds.
    SEL privateSet = NSSelectorFromString(@"_setVideoZoomFactor:");
    ((void (*)(id, SEL, double))objc_msgSend)(back, privateSet, 0.5);
    CHECK([back videoZoomFactor] == 0.5, "private low clamp %f", [back videoZoomFactor]);
    CHECK([back testOriginalZoom] == 1.0, "private internal low %f", [back testOriginalZoom]);
    ((void (*)(id, SEL, double))objc_msgSend)(back, privateSet, 25.0);
    CHECK([back videoZoomFactor] == 25.0, "private high clamp %f", [back videoZoomFactor]);
    CHECK([back testOriginalZoom] == 24.0, "private internal high %f", [back testOriginalZoom]);

    // Per-camera state is independent.
    [back setVideoZoomFactor:0.5];
    [front setVideoZoomFactor:2.0];
    CHECK(current_zoom(0) == 0.5 && current_zoom(1) == 2.0, "per-camera state %f %f",
          current_zoom(0), current_zoom(1));

    // Public ramp progresses on the main queue, then finishes at the target.
    [back setVideoZoomFactor:2.0];
    [back rampToVideoZoomFactor:4.0 withRate:4.0];  // 2x in 0.5 s
    run_loop_for(0.12);
    double mid = current_zoom(0);
    CHECK(mid > 2.05 && mid < 3.95, "ramp midpoint %f", mid);
    CHECK([back isRampingVideoZoom], "ramp should be active at midpoint");
    run_loop_for(0.50);
    CHECK(fabs(current_zoom(0) - 4.0) < 1e-6, "ramp final %f", current_zoom(0));
    CHECK(![back isRampingVideoZoom], "ramp should have finished");

    // cancelVideoZoomRamp stops the ramp and keeps the zoom where it was.
    [back setVideoZoomFactor:1.0];
    [back rampToVideoZoomFactor:10.0 withRate:2.0];  // 4.5 s
    run_loop_for(0.12);
    double beforeCancel = current_zoom(0);
    CHECK(beforeCancel > 1.0 && beforeCancel < 10.0, "pre-cancel zoom %f", beforeCancel);
    CHECK([back isRampingVideoZoom], "ramp should be active before cancel");
    int cancelsBefore = back.cancelCalls;
    [back cancelVideoZoomRamp];
    CHECK(![back isRampingVideoZoom], "cancel did not clear ramping");
    CHECK(back.cancelCalls == cancelsBefore + 1, "original cancel was not called");
    run_loop_for(0.20);
    CHECK(fabs(current_zoom(0) - beforeCancel) < 1e-6, "cancelled ramp moved %f -> %f",
          beforeCancel, current_zoom(0));

    // A device zoom reset (setActiveFormat:resetZoomAndFrameRates:YES) cancels
    // an active ramp instead of letting its next tick overwrite the reset.
    [back setVideoZoomFactor:1.0];
    [back rampToVideoZoomFactor:10.0 withRate:2.0];
    run_loop_for(0.12);
    CHECK([back isRampingVideoZoom], "ramp should be active before device reset");
    [back testSetOriginalZoom:1.25];
    cfx_zoom_note_device(back);
    CHECK(fabs(current_zoom(0) - 1.25) < 1e-6, "device reset zoom %f", current_zoom(0));
    CHECK(![back isRampingVideoZoom], "device reset did not clear ramping");
    run_loop_for(0.25);
    CHECK(fabs(current_zoom(0) - 1.25) < 1e-6, "old ramp tick overwrote reset: %f",
          current_zoom(0));

    // Private ramp entry point (Camera.app) also animates and finishes.
    [back setVideoZoomFactor:1.0];
    SEL privateRamp =
        NSSelectorFromString(@"_rampToVideoZoomFactor:withRate:duration:rampType:rampTuning:");
    int privateBefore = back.privateRampCalls;
    ((void (*)(id, SEL, double, float, double, int, int))objc_msgSend)(
        back, privateRamp, 3.0, 1.0f, 0.25, 1, 0);
    run_loop_for(0.08);
    mid = current_zoom(0);
    CHECK(mid > 1.05 && mid < 2.95, "private ramp midpoint %f", mid);
    CHECK([back isRampingVideoZoom], "private ramp should be active");
    CHECK(back.privateRampCalls == privateBefore, "valid private ramp called original");
    run_loop_for(0.50);
    CHECK(fabs(current_zoom(0) - 3.0) < 1e-6, "private ramp final %f", current_zoom(0));
    CHECK(![back isRampingVideoZoom], "private ramp should have finished");

    // Invalid public ramp arguments take the original path and its exception.
    [back setVideoZoomFactor:1.0];
    const float badRates[] = {0.0f, -1.0f, NAN, INFINITY};
    for (size_t i = 0; i < sizeof(badRates) / sizeof(badRates[0]); i++) {
      int callsBefore = back.rampCalls;
      BOOL threw = NO;
      @try {
        [back rampToVideoZoomFactor:2.0 withRate:badRates[i]];
      } @catch (NSException *e) {
        threw = [e.name isEqualToString:NSInvalidArgumentException];
      }
      CHECK(threw, "invalid rate %f did not raise NSInvalidArgumentException", badRates[i]);
      CHECK(back.rampCalls == callsBefore + 1, "invalid rate %f did not reach original",
            badRates[i]);
    }
    CHECK(current_zoom(0) == 1.0, "invalid ramp changed zoom %f", current_zoom(0));
    CHECK(![back isRampingVideoZoom], "invalid ramp started animation");

    // Invalid private-ramp values also fall back to AVFoundation.
    int badPrivateBefore = back.privateRampCalls;
    ((void (*)(id, SEL, double, float, double, int, int))objc_msgSend)(
        back, privateRamp, 3.0, 1.0f, INFINITY, 1, 0);
    ((void (*)(id, SEL, double, float, double, int, int))objc_msgSend)(
        back, privateRamp, 3.0, 1.0f, NAN, 1, 0);
    ((void (*)(id, SEL, double, float, double, int, int))objc_msgSend)(
        back, privateRamp, 3.0, 0.0f, 0.0, 1, 0);
    CHECK(back.privateRampCalls == badPrivateBefore + 3,
          "invalid private ramps did not reach original (%d vs %d)", back.privateRampCalls,
          badPrivateBefore + 3);
    CHECK(current_zoom(0) == 1.0 && ![back isRampingVideoZoom],
          "invalid private ramp changed state");

    // A tiny rate is still bounded and can be cancelled normally.
    [back setVideoZoomFactor:1.0];
    [back rampToVideoZoomFactor:3.0 withRate:1e-9f];
    run_loop_for(0.05);
    CHECK([back isRampingVideoZoom], "tiny-rate ramp did not start");
    [back cancelVideoZoomRamp];

    // Non-vcam devices pass through every hooked entry point unchanged.
    [real testSetOriginalZoom:1.5];
    CHECK([real videoZoomFactor] == 1.5, "real getter %f", [real videoZoomFactor]);
    CHECK([real minAvailableVideoZoomFactor] == 1.0, "real min %f",
          [real minAvailableVideoZoomFactor]);
    CHECK([real maxAvailableVideoZoomFactor] == 24.0, "real max %f",
          [real maxAvailableVideoZoomFactor]);
    [real setVideoZoomFactor:3.25];
    CHECK([real videoZoomFactor] == 3.25, "real setter %f", [real videoZoomFactor]);
    CHECK(real.setCalls == 1, "real original setter calls %d", real.setCalls);
    [real rampToVideoZoomFactor:2.5 withRate:2.0f];
    CHECK(real.rampCalls == 1, "real original ramp calls %d", real.rampCalls);
    CHECK([real isRampingVideoZoom], "real ramping did not pass through");
    [real cancelVideoZoomRamp];
    CHECK(![real isRampingVideoZoom] && real.cancelCalls == 1,
          "real cancel did not pass through");
    ((void (*)(id, SEL, double, float, double, int, int))objc_msgSend)(
        real, privateRamp, 2.6, 1.0f, 0.2, 1, 0);
    CHECK(real.privateRampCalls == 1, "real private ramp calls %d", real.privateRampCalls);

    printf("CamFixZoomTests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures ? 1 : 0;
  }
}
