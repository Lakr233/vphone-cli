#ifndef VPHONE_VCAM_CAMERA_INDEX_H
#define VPHONE_VCAM_CAMERA_INDEX_H

// Camera identity shared by vphoned, libvcamcaptured and libcamfix.
// Index 0 is the Back camera, index 1 the Front camera (VCamFrameProtocol.h).
//
//   index  AVF uniqueID    CaptureDeviceID        stream ID
//   0      vphone:vcam:0   vphone:vcam:device:0   vphone:vcam:stream:video:0
//   1      vphone:vcam:1   vphone:vcam:device:1   vphone:vcam:stream:video:1

#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "VCamFrameProtocol.h"

static inline bool vphone_vcam_index_valid(int cam) {
  return cam >= 0 && cam < VPHONE_VCAM_CAMERA_COUNT;
}

// Why vphone_vcam_map_frame_file failed.
typedef enum {
  VPHONE_VCAM_MAP_OPEN,
  VPHONE_VCAM_MAP_REFUSED,
  VPHONE_VCAM_MAP_MMAP,
} vphone_vcam_map_failure_t;

// Maps a frame file read-only. vphoned creates each file root-owned with a
// single name in the mobile-owned camera directory, so anything else (a
// link, a file mobile made, a short file) is refused. Returns the mapping
// and its size in *size_out, or NULL with *reason_out set to a
// vphone_vcam_map_failure_t and errno set for open and mmap failures.
static inline const uint8_t *vphone_vcam_map_frame_file(const char *path,
                                                        size_t *size_out,
                                                        vphone_vcam_map_failure_t *reason_out) {
  int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
  if (fd < 0) {
    *reason_out = VPHONE_VCAM_MAP_OPEN;
    return NULL;
  }
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0 ||
      st.st_nlink != 1 || st.st_size < (off_t)VPHONE_VCAM_SHM_TOTAL_SIZE) {
    close(fd);
    *reason_out = VPHONE_VCAM_MAP_REFUSED;
    return NULL;
  }
  void *p = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_SHARED, fd, 0);
  int saved = errno;
  close(fd);
  if (p == MAP_FAILED) {
    errno = saved;
    *reason_out = VPHONE_VCAM_MAP_MMAP;
    return NULL;
  }
  *size_out = (size_t)st.st_size;
  return (const uint8_t *)p;
}

// The camera index of an AVCaptureDevice uniqueID: 0, 1, or -1 when the
// ID is not a virtual camera.
static inline int vphone_vcam_index_for_uid(const char *uid) {
  if (!uid) return -1;
  if (strcmp(uid, "vphone:vcam:0") == 0) return VPHONE_VCAM_CAMERA_BACK;
  if (strcmp(uid, "vphone:vcam:1") == 0) return VPHONE_VCAM_CAMERA_FRONT;
  return -1;
}

// The camera index of a FigCaptureSource CaptureDeviceID: 0, 1, or -1.
static inline int vphone_vcam_index_for_capture_device_id(const char *device_id) {
  if (!device_id) return -1;
  if (strcmp(device_id, "vphone:vcam:device:0") == 0) return VPHONE_VCAM_CAMERA_BACK;
  if (strcmp(device_id, "vphone:vcam:device:1") == 0) return VPHONE_VCAM_CAMERA_FRONT;
  return -1;
}

// The camera mask a frame feeds. Without the header key every camera gets
// the frame. With it, each value must be a camera index and there must be
// between one and VPHONE_VCAM_CAMERA_COUNT of them; otherwise -1.
static inline int vphone_vcam_parse_cams(const int *values, int n, bool present,
                                         uint32_t *mask_out) {
  if (!present) {
    *mask_out = (1u << VPHONE_VCAM_CAMERA_COUNT) - 1u;
    return 0;
  }
  if (n <= 0 || n > VPHONE_VCAM_CAMERA_COUNT || !values) return -1;
  uint32_t mask = 0;
  for (int i = 0; i < n; i++) {
    if (!vphone_vcam_index_valid(values[i])) return -1;
    mask |= 1u << values[i];
  }
  *mask_out = mask;
  return 0;
}

// Records the camera a frame drive serves; anything but a camera index is
// ignored.
static inline void vphone_vcam_update_drive(_Atomic int *cur, int idx) {
  if (vphone_vcam_index_valid(idx)) atomic_store(cur, idx);
}

#ifdef __OBJC__
#import <Foundation/Foundation.h>

// The camera mask of a decoded "cams" header value. nil feeds every camera.
// Otherwise it must be an array of integer numbers, each 0 or 1; booleans,
// floating-point numbers and other types give -1.
static inline int vphone_vcam_cams_from_json(id obj, uint32_t *mask_out) {
  if (!obj) return vphone_vcam_parse_cams(NULL, 0, false, mask_out);
  if (![obj isKindOfClass:[NSArray class]]) return -1;
  NSArray *array = (NSArray *)obj;
  NSUInteger count = array.count;
  if (count == 0 || count > VPHONE_VCAM_CAMERA_COUNT) return -1;
  int values[VPHONE_VCAM_CAMERA_COUNT];
  for (NSUInteger i = 0; i < count; i++) {
    id element = array[i];
    if (![element isKindOfClass:[NSNumber class]]) return -1;
    CFNumberRef number = (__bridge CFNumberRef)element;
    if (CFGetTypeID(number) == CFBooleanGetTypeID()) return -1;
    if (CFNumberIsFloatType(number)) return -1;
    long long value = [(NSNumber *)element longLongValue];
    if (value != 0 && value != 1) return -1;
    values[i] = (int)value;
  }
  return vphone_vcam_parse_cams(values, (int)count, true, mask_out);
}
#endif

#endif
