// The vphoned shared frame, read in this process and turned into the
// CoreMedia, CoreGraphics and IOSurface objects the hooks hand to clients.
// Every conversion goes through the shared data plane.

#import "CamFixPrivate.h"
#include <fcntl.h>
#include <math.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <Accelerate/Accelerate.h>
#include "CamFixFrameGeometry.h"

// MARK: - shm reader

// One mapping per camera, each mapped once, lazily, by whichever of the
// preview queue and the photo queues gets here first; the lock keeps a
// second caller from mapping a file again. A mapping outlives its
// descriptor.
static const uint8_t *cfx_shm_base[VPHONE_VCAM_CAMERA_COUNT];
static size_t cfx_shm_size[VPHONE_VCAM_CAMERA_COUNT];
static pthread_mutex_t cfx_shm_lock = PTHREAD_MUTEX_INITIALIZER;

// Maps a frame file read-only (vphone_vcam_map_frame_file), logging the
// outcome. Returns the mapping, or NULL.
static const uint8_t *cfx_shm_map(const char *path, size_t *size_out) {
  vphone_vcam_map_failure_t reason = VPHONE_VCAM_MAP_MMAP;
  const uint8_t *base = vphone_vcam_map_frame_file(path, size_out, &reason);
  if (base) {
    cfxlog(@"shm mapped %s size=%zu", path, *size_out);
  } else if (reason == VPHONE_VCAM_MAP_REFUSED) {
    cfxlog(@"shm %s refused: not a root-owned single-link file of full size", path);
  } else if (reason == VPHONE_VCAM_MAP_OPEN) {
    cfxlog(@"shm open failed: %s (errno=%d)", path, errno);
  }
  return base;
}

static BOOL cfx_shm_open(int cam) {
  if (!vphone_vcam_index_valid(cam)) return NO;
  pthread_mutex_lock(&cfx_shm_lock);
  if (!cfx_shm_base[cam]) {
    cfx_shm_base[cam] = cfx_shm_map(vphone_vcam_shm_path(cam), &cfx_shm_size[cam]);
  }
  BOOL mapped = cfx_shm_base[cam] != NULL;
  pthread_mutex_unlock(&cfx_shm_lock);
  return mapped;
}

// Seqlock-protected snapshot of camera cam's shared frame. When copy_pixels is
// YES, allocates and returns a tear-free pixel copy in frame->pixels (caller
// must free). When NO, only validates and populates header metadata.
static BOOL cfx_shm_snapshot(int cam, vcc_frame_desc_t *frame, BOOL copy_pixels) {
  if (!vphone_vcam_index_valid(cam)) return NO;
  if (!cfx_shm_open(cam)) return NO;
  const uint8_t *base = cfx_shm_base[cam];
  const vphone_vcam_shm_header_t *hdr = (const vphone_vcam_shm_header_t *)base;
  const _Atomic uint64_t *seq_ptr = (const _Atomic uint64_t *)&hdr->seq;
  uint8_t *pixels = NULL;
  size_t pixels_cap = 0;

  for (int attempt = 0; attempt < 4; attempt++) {
    uint64_t seq0 = atomic_load_explicit(seq_ptr, memory_order_acquire);
    if (seq0 & 1ull) {
      usleep(500);
      continue;
    }
    uint32_t w = hdr->width, h = hdr->height, bpr = hdr->bytes_per_row;
    uint32_t fmt = hdr->pixel_format;
    uint64_t ts = hdr->timestamp_ns;
    uint64_t idx = hdr->frame_index;
    if (!w || !h || !bpr) {
      free(pixels);
      cfxlog(@"shm header zeros");
      return NO;
    }
    size_t len = (size_t)bpr * h;
    if (vcc_is_planar_yuv(fmt)) len += (size_t)(2u * (w / 2)) * (h / 2);
    if ((size_t)VPHONE_VCAM_SHM_HEADER_SIZE + len > cfx_shm_size[cam]) {
      free(pixels);
      cfxlog(@"shm: pixel range exceeds mapping");
      return NO;
    }
    if (copy_pixels) {
      if (len > pixels_cap) {
        uint8_t *nb = realloc(pixels, len);
        if (!nb) {
          free(pixels);
          return NO;
        }
        pixels = nb;
        pixels_cap = len;
      }
      memcpy(pixels, base + VPHONE_VCAM_SHM_HEADER_SIZE, len);
    }
    atomic_thread_fence(memory_order_acquire);
    uint64_t seq1 = atomic_load_explicit(seq_ptr, memory_order_acquire);
    if (seq1 == seq0 && !(seq1 & 1ull)) {
      memset(frame, 0, sizeof(*frame));
      frame->width = w;
      frame->height = h;
      frame->bytes_per_row = bpr;
      frame->pixel_format = fmt;
      frame->timestamp_ns = ts;
      frame->frame_index = idx;
      frame->pixels = copy_pixels ? pixels : (base + VPHONE_VCAM_SHM_HEADER_SIZE);
      frame->pixels_length = len;
      return YES;
    }
  }
  free(pixels);
  return NO;
}

static void cfx_cg_release_data(void *info, const void *data, size_t size) {
  (void)info; (void)size;
  free((void *)data);
}

// Snapshot the shm frame and decode it to tightly packed BGRA. Every RGB
// consumer (CGImage, JPEG, IOSurface) goes through here, so the wire pixel
// format is honored instead of assumed. Returns a malloc'd buffer of
// w * 4 * h bytes; the caller frees it.
static uint8_t *cfx_bgra_from_shm(int cam, uint32_t *outW, uint32_t *outH) {
  if (!vphone_vcam_index_valid(cam)) return NULL;
  vcc_frame_desc_t frame;
  if (!cfx_shm_snapshot(cam, &frame, YES)) return NULL;
  uint8_t *bgra = NULL;
  uint32_t bpr = 0;
  int rc = vcc_bgra_bytes_from_frame(&frame, &bgra, &bpr);
  free((void *)frame.pixels);
  if (rc != 0) return NULL;
  *outW = frame.width;
  *outH = frame.height;
  return bgra;
}

// MARK: - sample buffers

// Photo and video delivery are BGRA. The shared data plane builds the
// CVPixelBuffer, format description and camera attachments and converts
// the wire format when needed. Timing is stream-local (host epoch-ns PTS
// values lose precision past 2^53 in downstream float conversions) and
// advances per buffer, so builds from the preview queue and the photo
// paths serialize on one lock. Each camera has its own timing state, since
// each has its own host feed.
static pthread_mutex_t cfx_cmsb_lock = PTHREAD_MUTEX_INITIALIZER;
static vcc_timing_state_t cfx_cmsb_timing[VPHONE_VCAM_CAMERA_COUNT];
static BOOL cfx_cmsb_timing_ready[VPHONE_VCAM_CAMERA_COUNT];

// Camera cam's timing state, initialized on first use. Call with
// cfx_cmsb_lock held.
static vcc_timing_state_t *cfx_cmsb_timing_locked(int cam) {
  if (!cfx_cmsb_timing_ready[cam]) {
    vcc_timing_init(&cfx_cmsb_timing[cam]);
    cfx_cmsb_timing_ready[cam] = YES;
  }
  return &cfx_cmsb_timing[cam];
}

// Data-output frames keep the host time clock instead: a client compares
// them with the microphone's samples, and a recorder that waits for the
// video to catch up with the audio never finishes on a 0-based timeline.
// Kept apart from cfx_cmsb_timing, whose timestamps are the Mac's epoch.
// Call with cfx_cmsb_lock held.
static vcc_timing_state_t *cfx_delivery_timing_locked(int cam) {
  static vcc_timing_state_t timing[VPHONE_VCAM_CAMERA_COUNT];
  static BOOL ready[VPHONE_VCAM_CAMERA_COUNT];
  if (!ready[cam]) {
    vcc_timing_init_host_clock(&timing[cam]);
    ready[cam] = YES;
  }
  return &timing[cam];
}

CMSampleBufferRef cfx_build_cmsb(int cam) {
  if (!vphone_vcam_index_valid(cam)) return NULL;
  // Keep the legacy single-camera photo path consistent with device zoom.
  double zoom = cfx_device_zoom_for_camera(cam);
  if (zoom < 1.0 - 1e-4 || zoom > 1.0 + 1e-4) {
    return cfx_build_oriented_cmsb(cam, VCC_FMT_BGRA, 0, 0, 0, zoom, 0, NO, NULL, NULL);
  }
  vcc_frame_desc_t frame;
  if (!cfx_shm_snapshot(cam, &frame, YES)) return NULL;

  pthread_mutex_lock(&cfx_cmsb_lock);
  CMSampleBufferRef sb =
      vcc_cmsb_from_frame(&frame, VCC_FMT_BGRA, cfx_cmsb_timing_locked(cam));
  pthread_mutex_unlock(&cfx_cmsb_lock);
  free((void *)frame.pixels);
  if (!sb) cfxlog(@"build_cmsb: shared data plane returned NULL");
  return sb;
}

// MARK: - data-output sample buffers

// The size of camera cam's current shm frame, from its header alone.
BOOL cfx_shm_frame_size(int cam, uint32_t *w, uint32_t *h) {
  if (!vphone_vcam_index_valid(cam)) return NO;
  vcc_frame_desc_t frame;
  if (!cfx_shm_snapshot(cam, &frame, NO)) return NO;
  *w = frame.width;
  *h = frame.height;
  return YES;
}

// Same format, size and attachments, in an IOSurface-backed buffer: camera
// buffers are IOSurfaces, and video encoders expect that, while the data
// plane's buffers are plain memory.
CVPixelBufferRef cfx_iosurface_copy(CVPixelBufferRef src) CF_RETURNS_RETAINED {
  size_t w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src);
  OSType fmt = CVPixelBufferGetPixelFormatType(src);
  NSDictionary *attrs = @{
    (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    (NSString *)kCVPixelBufferCGImageCompatibilityKey: @YES,
    (NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
  };
  CVPixelBufferRef dst = NULL;
  if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, (__bridge CFDictionaryRef)attrs,
                          &dst) != kCVReturnSuccess || !dst) {
    return NULL;
  }
  CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
  CVPixelBufferLockBaseAddress(dst, 0);
  BOOL planar = CVPixelBufferIsPlanar(src);
  size_t planes = planar ? CVPixelBufferGetPlaneCount(src) : 1;
  for (size_t p = 0; p < planes; p++) {
    const uint8_t *s = planar ? CVPixelBufferGetBaseAddressOfPlane(src, p)
                              : CVPixelBufferGetBaseAddress(src);
    uint8_t *d = planar ? CVPixelBufferGetBaseAddressOfPlane(dst, p)
                        : CVPixelBufferGetBaseAddress(dst);
    size_t sbpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(src, p)
                         : CVPixelBufferGetBytesPerRow(src);
    size_t dbpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(dst, p)
                         : CVPixelBufferGetBytesPerRow(dst);
    size_t rows = planar ? CVPixelBufferGetHeightOfPlane(src, p) : h;
    size_t n = MIN(sbpr, dbpr);
    for (size_t y = 0; y < rows; y++) memcpy(d + y * dbpr, s + y * sbpr, n);
  }
  CVPixelBufferUnlockBaseAddress(dst, 0);
  CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
  CVBufferPropagateAttachments(src, dst);
  return dst;
}

// Crop, scale, turn and mirror packed BGRA with vImage; returns a malloc'd
// buffer of *w x *h, or NULL. extra_turns adds clockwise quarter turns.
static uint8_t *cfx_bgra_shape(const uint8_t *src, uint32_t sw, const cfx_frame_plan_t *p,
                               int extra_turns, BOOL mirror, uint32_t *w, uint32_t *h) {
  uint32_t ow = p->out_w, oh = p->out_h;
  uint8_t *scaled = malloc((size_t)ow * 4 * oh);
  if (!scaled) return NULL;
  vImage_Buffer in = {(void *)(src + ((size_t)p->crop_y * sw + p->crop_x) * 4), p->crop_h,
                      p->crop_w, (size_t)sw * 4};
  vImage_Buffer out = {scaled, oh, ow, (size_t)ow * 4};
  if (p->zoom < 1.0 - 1e-6) {
    // Digital zoom-out below 1x: the whole frame is scaled down inside a
    // black canvas of the normal output size (no wider sensor exists).
    for (size_t i = 0; i < (size_t)ow * oh; i++) {
      scaled[i * 4 + 0] = 0;
      scaled[i * 4 + 1] = 0;
      scaled[i * 4 + 2] = 0;
      scaled[i * 4 + 3] = 255;
    }
    uint32_t cw = (uint32_t)lround(ow * p->zoom) & ~1u;
    uint32_t ch = (uint32_t)lround(oh * p->zoom) & ~1u;
    if (cw < 2) cw = 2;
    if (ch < 2) ch = 2;
    if (cw > (ow & ~1u)) cw = ow & ~1u;
    if (ch > (oh & ~1u)) ch = oh & ~1u;
    uint32_t ox = ((ow - cw) / 2) & ~1u;
    uint32_t oy = ((oh - ch) / 2) & ~1u;
    vImage_Buffer inner = {scaled + ((size_t)oy * ow + ox) * 4, ch, cw, (size_t)ow * 4};
    if (vImageScale_ARGB8888(&in, &inner, NULL, kvImageHighQualityResampling) !=
        kvImageNoError) {
      free(scaled);
      return NULL;
    }
  } else if (vImageScale_ARGB8888(&in, &out, NULL, kvImageHighQualityResampling) !=
             kvImageNoError) {
    free(scaled);
    return NULL;
  }
  int turns = ((p->turns + extra_turns) % 4 + 4) % 4;
  if (turns) {
    BOOL swap = turns & 1;
    uint32_t rw = swap ? oh : ow, rh = swap ? ow : oh;
    uint8_t *rotated = malloc((size_t)rw * 4 * rh);
    static const uint8_t clockwise[4] = {kRotate0DegreesClockwise, kRotate90DegreesClockwise,
                                         kRotate180DegreesClockwise,
                                         kRotate270DegreesClockwise};
    vImage_Buffer r = {rotated, rh, rw, (size_t)rw * 4};
    const Pixel_8888 black = {0, 0, 0, 0xff};
    if (!rotated ||
        vImageRotate90_ARGB8888(&out, &r, clockwise[turns], black, kvImageNoFlags) !=
            kvImageNoError) {
      free(rotated);
      free(scaled);
      return NULL;
    }
    free(scaled);
    scaled = rotated;
    out = r;
    ow = rw;
    oh = rh;
  }
  if (mirror) vImageHorizontalReflect_ARGB8888(&out, &out, kvImageNoFlags);
  *w = ow;
  *h = oh;
  return scaled;
}

// Mean luma over a sparse grid, for the {Exif} brightness value.
static double cfx_bgra_mean_luma(const uint8_t *px, uint32_t w, uint32_t h) {
  double sum = 0;
  uint32_t n = 0;
  for (uint32_t y = 0; y < h; y += 8) {
    for (uint32_t x = 0; x < w; x += 8) {
      const uint8_t *p = px + ((size_t)y * w + x) * 4;  // B, G, R, A
      sum += 0.0722 * p[0] + 0.7152 * p[1] + 0.2126 * p[2];
      n++;
    }
  }
  return n ? sum / n : 118;
}

CMSampleBufferRef cfx_build_oriented_cmsb(int cam, uint32_t fmt_out, uint32_t preset_w,
                                          uint32_t preset_h, int angle, double zoom,
                                          int extra_turns, BOOL mirror, uint32_t *outW,
                                          uint32_t *outH) {
  if (!vphone_vcam_index_valid(cam)) return NULL;
  uint32_t fw = 0, fh = 0;
  uint8_t *frame_px = cfx_bgra_from_shm(cam, &fw, &fh);
  if (!frame_px) return NULL;
  cfx_frame_plan_t plan;
  uint32_t w = 0, h = 0;
  uint8_t *px = NULL;
  if (cfx_frame_plan(fw, fh, preset_w, preset_h, angle, zoom, &plan) == 0) {
    px = cfx_bgra_shape(frame_px, fw, &plan, extra_turns, mirror, &w, &h);
  }
  free(frame_px);
  if (!px) return NULL;
  double luma = cfx_bgra_mean_luma(px, w, h);

  vcc_frame_desc_t frame;
  memset(&frame, 0, sizeof(frame));
  frame.width = w;
  frame.height = h;
  frame.bytes_per_row = w * 4;
  frame.pixel_format = VCC_FMT_BGRA;
  frame.timestamp_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  frame.pixels = px;
  frame.pixels_length = (size_t)w * 4 * h;
  CVPixelBufferRef plain = vcc_pixel_buffer_from_frame(&frame, fmt_out);
  free(px);
  if (!plain) return NULL;
  CVPixelBufferRef pb = cfx_iosurface_copy(plain);
  CVPixelBufferRelease(plain);
  if (!pb) return NULL;
  CMVideoFormatDescriptionRef desc = NULL;
  if (vcc_format_description_create_for_pb(pb, &desc) != noErr || !desc) {
    CVPixelBufferRelease(pb);
    return NULL;
  }
  pthread_mutex_lock(&cfx_cmsb_lock);
  CMTime pts, dur;
  vcc_timing_advance(cfx_delivery_timing_locked(cam), frame.timestamp_ns, &pts, &dur);
  pthread_mutex_unlock(&cfx_cmsb_lock);
  CMSampleBufferRef sb = vcc_cmsb_create(pb, desc, pts, dur, w, h);
  if (sb) cfx_stamp_exif(sb, luma);
  CFRelease(desc);
  CVPixelBufferRelease(pb);
  if (outW) *outW = w;
  if (outH) *outH = h;
  return sb;
}

// MARK: - JPEG + CGImage + IOSurface builders

NSData *cfx_jpeg_from_cgimage(CGImageRef img) {
  if (!img) return nil;
  NSMutableData *data = [NSMutableData data];
  CGImageDestinationRef dest = CGImageDestinationCreateWithData(
      (CFMutableDataRef)data,
      (CFStringRef)@"public.jpeg",
      1,
      NULL);
  if (!dest) return nil;
  CGImageDestinationAddImage(dest, img, NULL);
  BOOL ok = CGImageDestinationFinalize(dest);
  CFRelease(dest);
  return ok ? data : nil;
}

// Snapshot a frame as packed BGRA and apply the virtual camera's current
// digital zoom, keeping the frame's original dimensions (a centre crop
// scaled back to the full output size). Photos and the preview fallback use
// this, so AVCaptureDevice.videoZoomFactor changes what the user sees.
static uint8_t *cfx_bgra_zoomed_from_shm(int cam, uint32_t *outW, uint32_t *outH) {
  if (!vphone_vcam_index_valid(cam)) return NULL;
  uint32_t fw = 0, fh = 0;
  uint8_t *frame_px = cfx_bgra_from_shm(cam, &fw, &fh);
  if (!frame_px) return NULL;
  double zoom = cfx_device_zoom_for_camera(cam);
  if (zoom >= 1.0 - 1e-4 && zoom <= 1.0 + 1e-4) {
    if (outW) *outW = fw;
    if (outH) *outH = fh;
    return frame_px;
  }
  cfx_frame_plan_t plan;
  uint32_t w = 0, h = 0;
  uint8_t *px = NULL;
  if (cfx_frame_plan(fw, fh, fw, fh, 0, zoom, &plan) == 0) {
    px = cfx_bgra_shape(frame_px, fw, &plan, 0, NO, &w, &h);
  }
  free(frame_px);
  if (!px) return NULL;
  if (outW) *outW = w;
  if (outH) *outH = h;
  return px;
}

CGImageRef cfx_build_cgimage_from_shm(int cam) {
  if (!vphone_vcam_index_valid(cam)) return NULL;
  uint32_t w = 0, h = 0;
  uint8_t *bgra = cfx_bgra_zoomed_from_shm(cam, &w, &h);
  if (!bgra) return NULL;
  size_t len = (size_t)w * 4 * h;
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGDataProviderRef dp = CGDataProviderCreateWithData(
      NULL,
      bgra,
      len,
      cfx_cg_release_data);
  CGImageRef img = CGImageCreate(
      w,
      h,
      8,
      32,
      w * 4,
      cs,
      (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst),
      dp,
      NULL,
      false,
      kCGRenderingIntentDefault);
  CGDataProviderRelease(dp);
  CGColorSpaceRelease(cs);
  return img;
}

IOSurfaceRef cfx_build_iosurface_from_shm(int cam, uint32_t *outW, uint32_t *outH) {
  if (!vphone_vcam_index_valid(cam)) return NULL;
  uint32_t w = 0, h = 0;
  uint8_t *bgra = cfx_bgra_zoomed_from_shm(cam, &w, &h);
  if (!bgra) return NULL;
  size_t len = (size_t)w * 4 * h;
  NSDictionary *props = @{
    (NSString *)kIOSurfaceWidth: @(w),
    (NSString *)kIOSurfaceHeight: @(h),
    (NSString *)kIOSurfacePixelFormat: @(kCVPixelFormatType_32BGRA),
    (NSString *)kIOSurfaceBytesPerElement: @(4),
    (NSString *)kIOSurfaceBytesPerRow: @(w * 4),
    (NSString *)kIOSurfaceAllocSize: @(len),
  };
  IOSurfaceRef surf = IOSurfaceCreate((CFDictionaryRef)props);
  if (!surf) { free(bgra); return NULL; }
  IOSurfaceLock(surf, 0, NULL);
  void *base = IOSurfaceGetBaseAddress(surf);
  if (base) memcpy(base, bgra, len);
  IOSurfaceUnlock(surf, 0, NULL);
  free(bgra);
  if (outW) *outW = w;
  if (outH) *outH = h;
  return surf;
}
