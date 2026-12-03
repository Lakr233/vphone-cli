#include <notify.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/stat.h>

#include "VCamFrames.h"
#include "vcam_dataplane.h"

// MARK: - shared-frame reader
//
// cameracaptured's sandbox blocks AF_VSOCK socket creation, so the frame
// receiver lives in vphoned (root, has vsock perms). vphoned writes
// frames into one shared mmap per camera and posts a Darwin notification;
// we map each file read-only, subscribe to the notification, and copy out
// each camera's latest frame on each fire. The layout is
// VCamFrameProtocol.h, shared with vphoned_vcam.h.

vcc_latest_frame_t vcc_latest_frame[VPHONE_VCAM_CAMERA_COUNT] = {
    {.lock = PTHREAD_MUTEX_INITIALIZER},
    {.lock = PTHREAD_MUTEX_INITIALIZER},
};

_Atomic int vcc_drive_camera = VPHONE_VCAM_CAMERA_BACK;

// Per-camera receiver state, touched only on the receiver queue.
typedef struct {
  const uint8_t *shm_base;
  uint64_t last_seq_seen;
  uint64_t frames_received;
  uint8_t *staging_pixels;
  size_t staging_capacity;
} vcc_camera_receiver_t;

static vcc_camera_receiver_t vcc_receivers[VPHONE_VCAM_CAMERA_COUNT];

// Maps a frame file read-only (vphone_vcam_map_frame_file), logging the
// outcome. Returns the mapping, or NULL.
static const uint8_t *vcc_shm_map(const char *path) {
  size_t size = 0;
  vphone_vcam_map_failure_t reason = VPHONE_VCAM_MAP_MMAP;
  const uint8_t *base = vphone_vcam_map_frame_file(path, &size, &reason);
  if (base) {
    vcc_log(@"  shm mapped %s -> %p", path, base);
  } else if (reason == VPHONE_VCAM_MAP_REFUSED) {
    vcc_log(@"  shm %s refused: not a root-owned single-link file of full size", path);
  } else if (reason == VPHONE_VCAM_MAP_OPEN) {
    vcc_log(@"  shm open(%s) failed: %s", path, strerror(errno));
  } else {
    vcc_log(@"  shm mmap(%s) failed: %s", path, strerror(errno));
  }
  return base;
}

// Read camera cam's latest frame with seq-stability discipline. Returns 1
// on a fresh frame, 0 if seq hasn't advanced since last call or a read tore.
static int vcc_shm_read_latest(int cam) {
  if (!vphone_vcam_index_valid(cam)) return 0;
  vcc_camera_receiver_t *rx = &vcc_receivers[cam];
  if (!rx->shm_base) {
    rx->shm_base = vcc_shm_map(vphone_vcam_shm_path(cam));
    if (!rx->shm_base) return 0;
  }
  const vphone_vcam_shm_header_t *hdr = (const vphone_vcam_shm_header_t *)rx->shm_base;

  uint64_t seq_a = atomic_load_explicit(
      (const _Atomic uint64_t *)&hdr->seq, memory_order_acquire);
  if (seq_a == rx->last_seq_seen) return 0;
  if (seq_a & 1ull) return 0;  // writer in progress

  uint32_t w   = hdr->width;
  uint32_t h   = hdr->height;
  uint32_t bpr = hdr->bytes_per_row;
  uint32_t fmt = hdr->pixel_format;
  uint64_t ts  = hdr->timestamp_ns;
  uint64_t idx = hdr->frame_index;
  uint32_t pix_len = hdr->pixels_length;

  if (pix_len == 0 || pix_len > VPHONE_VCAM_SHM_MAX_PIXELS) return 0;
  if (w == 0 || h == 0 || bpr == 0 || pix_len < (size_t)bpr * h) return 0;
  // Planar 4:2:0 wire data also carries the chroma plane after luma; refuse
  // truncated frames instead of reading garbage chroma.
  if (vcc_is_planar_yuv(fmt)) {
    size_t luma = (size_t)bpr * h;
    size_t chroma = (size_t)(2u * (w / 2)) * (h / 2);
    if (pix_len < luma + chroma) return 0;
  }

  if (rx->staging_capacity < pix_len) {
    uint8_t *larger = (uint8_t *)realloc(rx->staging_pixels, pix_len);
    if (!larger) return 0;
    rx->staging_pixels = larger;
    rx->staging_capacity = pix_len;
  }
  memcpy(rx->staging_pixels, rx->shm_base + VPHONE_VCAM_SHM_HEADER_SIZE, pix_len);

  // Re-check seq after copy. If it advanced past our snapshot+1 we may
  // have torn — but the writer always sets even seq AFTER pixel write,
  // so seeing the same even seq means our copy was clean.
  uint64_t seq_b = atomic_load_explicit(
      (const _Atomic uint64_t *)&hdr->seq, memory_order_acquire);
  if (seq_b != seq_a) return 0;

  vcc_latest_frame_t *latest = &vcc_latest_frame[cam];
  pthread_mutex_lock(&latest->lock);
  uint8_t *old_pixels = latest->pixels;
  size_t old_capacity = latest->pixels_capacity;
  latest->pixels = rx->staging_pixels;
  latest->pixels_capacity = rx->staging_capacity;
  latest->pixels_length = pix_len;
  latest->width = w;
  latest->height = h;
  latest->bytes_per_row = bpr;
  latest->pixel_format = fmt;
  latest->timestamp_ns = ts;
  latest->frame_index = idx;
  rx->staging_pixels = old_pixels;
  rx->staging_capacity = old_capacity;
  pthread_mutex_unlock(&latest->lock);

  rx->last_seq_seen = seq_a;
  rx->frames_received++;
  if ((rx->frames_received & 29) == 1) {
    vcc_log(@"  shm cam%d frame #%llu (idx=%llu) w=%u h=%u bpr=%u fmt=0x%08x",
            cam, (unsigned long long)rx->frames_received,
            (unsigned long long)idx, w, h, bpr, fmt);
  }
  return 1;
}

// One notify name covers both files; each check is one seq compare.
static void vcc_shm_read_all(void) {
  for (int cam = 0; cam < VPHONE_VCAM_CAMERA_COUNT; cam++) {
    (void)vcc_shm_read_latest(cam);
  }
}

void vcc_start_frame_receiver(void) {
  // Subscribe before mapping: cameracaptured may start before vphoned has
  // created the files. The first frame notification retries the maps.
  int token = -1;
  dispatch_queue_t q = dispatch_queue_create("com.vphone.vcam.frames", DISPATCH_QUEUE_SERIAL);
  uint32_t status = notify_register_dispatch(
      VPHONE_VCAM_NOTIFY_NAME, &token, q,
      ^(__unused int t) {
        @autoreleasepool {
          vcc_shm_read_all();
        }
      });
  if (status != NOTIFY_STATUS_OK) {
    vcc_log(@"  notify_register_dispatch(%s) failed: %u",
            VPHONE_VCAM_NOTIFY_NAME, status);
    return;
  }
  vcc_log(@"  subscribed to %s (token=%d)", VPHONE_VCAM_NOTIFY_NAME, token);
  dispatch_async(q, ^{ @autoreleasepool { vcc_shm_read_all(); } });
}
