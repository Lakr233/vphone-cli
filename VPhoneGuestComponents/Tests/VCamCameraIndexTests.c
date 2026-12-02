/*
 * Host proof harness for the camera identity table vphoned, libvcamcaptured
 * and libcamfix share (VCamCaptured/VCamFrameProtocol.h and
 * VCamCaptured/VCamCameraIndex.h). Built as Objective-C so the JSON header
 * parser is covered too.
 *
 * Build/run:  make -C VPhoneGuestComponents test-vcam-cameras
 */

#include "VCamCameraIndex.h"

#include <stdio.h>

static int g_checks = 0;
static int g_fails = 0;

#define CHECK(cond, ...)                          \
  do {                                            \
    g_checks++;                                   \
    if (!(cond)) {                                \
      g_fails++;                                  \
      printf("FAIL %s:%d: ", __FILE__, __LINE__); \
      printf(__VA_ARGS__);                        \
      printf("\n");                               \
    }                                             \
  } while (0)

static int str_eq(const char *a, const char *b) {
  return a && b && strcmp(a, b) == 0;
}

static void test_shm_path(void) {
  CHECK(str_eq(vphone_vcam_shm_path(0),
               "/var/mobile/Media/SimulatedCamera/vphone-vcam-frame.shm"),
        "camera 0 must use the Back frame file");
  CHECK(str_eq(vphone_vcam_shm_path(1),
               "/var/mobile/Media/SimulatedCamera/vphone-vcam-frame-front.shm"),
        "camera 1 must use the Front frame file");
  CHECK(vphone_vcam_shm_path(-1) == NULL, "camera -1 has no frame file");
  CHECK(vphone_vcam_shm_path(2) == NULL, "camera 2 has no frame file");
}

static void test_index_lookups(void) {
  CHECK(vphone_vcam_index_for_uid("vphone:vcam:0") == 0, "vphone:vcam:0 is camera 0");
  CHECK(vphone_vcam_index_for_uid("vphone:vcam:1") == 1, "vphone:vcam:1 is camera 1");
  CHECK(vphone_vcam_index_for_uid("vphone:vcam:2") == -1, "vphone:vcam:2 is unknown");
  CHECK(vphone_vcam_index_for_uid("com.apple.avfoundation.avcapturedevice.built-in_video:0") == -1,
        "a hardware uniqueID is unknown");
  CHECK(vphone_vcam_index_for_uid("vphone:vcam:device:0") == -1,
        "a capture device ID is not a uniqueID");
  CHECK(vphone_vcam_index_for_uid(NULL) == -1, "NULL uniqueID is unknown");

  CHECK(vphone_vcam_index_for_capture_device_id("vphone:vcam:device:0") == 0,
        "vphone:vcam:device:0 is camera 0");
  CHECK(vphone_vcam_index_for_capture_device_id("vphone:vcam:device:1") == 1,
        "vphone:vcam:device:1 is camera 1");
  CHECK(vphone_vcam_index_for_capture_device_id("vphone:vcam:device:2") == -1,
        "vphone:vcam:device:2 is unknown");
  CHECK(vphone_vcam_index_for_capture_device_id("vphone:vcam:0") == -1,
        "a uniqueID is not a capture device ID");
  CHECK(vphone_vcam_index_for_capture_device_id(NULL) == -1, "NULL device ID is unknown");
}

static void expect_cams(const int *values, int n, bool present, int want_rc,
                        uint32_t want_mask, const char *what) {
  uint32_t mask = 0xdeadu;
  int rc = vphone_vcam_parse_cams(values, n, present, &mask);
  CHECK(rc == want_rc, "%s: rc %d, want %d", what, rc, want_rc);
  if (want_rc == 0) CHECK(mask == want_mask, "%s: mask 0x%x, want 0x%x", what, mask, want_mask);
}

static void test_parse_cams(void) {
  expect_cams((int[]){0}, 1, true, 0, 0x1, "[0]");
  expect_cams((int[]){1}, 1, true, 0, 0x2, "[1]");
  expect_cams((int[]){0, 1}, 2, true, 0, 0x3, "[0,1]");
  expect_cams((int[]){1, 0}, 2, true, 0, 0x3, "[1,0]");
  expect_cams((int[]){0}, 0, true, -1, 0, "[]");
  expect_cams((int[]){2}, 1, true, -1, 0, "[2]");
  expect_cams((int[]){0, 5}, 2, true, -1, 0, "[0,5]");
  expect_cams((int[]){0, 1, 0}, 3, true, -1, 0, "[0,1,0]");
  expect_cams(NULL, 0, false, 0, 0x3, "absent");
}

static void expect_json(id obj, int want_rc, uint32_t want_mask, const char *what) {
  uint32_t mask = 0xdeadu;
  int rc = vphone_vcam_cams_from_json(obj, &mask);
  CHECK(rc == want_rc, "%s: rc %d, want %d", what, rc, want_rc);
  if (want_rc == 0) CHECK(mask == want_mask, "%s: mask 0x%x, want 0x%x", what, mask, want_mask);
}

static void test_cams_from_json(void) {
  @autoreleasepool {
    expect_json(@[ @0 ], 0, 0x1, "@[@0]");
    expect_json(@[ @1 ], 0, 0x2, "@[@1]");
    expect_json(@[ @0, @1 ], 0, 0x3, "@[@0,@1]");
    expect_json(@[ @YES ], -1, 0, "@[@YES]");
    expect_json(@[ @1.7 ], -1, 0, "@[@1.7]");
    expect_json(@[ @"1" ], -1, 0, "@[@\"1\"]");
    expect_json(@[ @4294967297LL ], -1, 0, "@[@4294967297LL]");
    expect_json(@[ @-4294967295LL ], -1, 0, "@[@-4294967295LL]");
    expect_json(@[ @-1 ], -1, 0, "@[@-1]");
    expect_json(@[], -1, 0, "@[]");
    expect_json(@{@"cams" : @0}, -1, 0, "a non-array");
    expect_json(@0, -1, 0, "a bare number");
    expect_json(nil, 0, 0x3, "nil");

    // The parser sees what NSJSONSerialization produces from a header.
    NSData *json = [@"{\"cams\":[1],\"bad\":[true],\"float\":[1.0]}"
        dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *hdr = [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL];
    expect_json(hdr[@"cams"], 0, 0x2, "JSON [1]");
    expect_json(hdr[@"bad"], -1, 0, "JSON [true]");
    expect_json(hdr[@"float"], -1, 0, "JSON [1.0]");
    expect_json(hdr[@"missing"], 0, 0x3, "JSON without cams");
  }
}

static void test_update_drive(void) {
  _Atomic int drive = 0;
  vphone_vcam_update_drive(&drive, -1);
  CHECK(atomic_load(&drive) == 0, "-1 must leave the drive camera unchanged");
  vphone_vcam_update_drive(&drive, 2);
  CHECK(atomic_load(&drive) == 0, "2 must leave the drive camera unchanged");
  vphone_vcam_update_drive(&drive, 1);
  CHECK(atomic_load(&drive) == 1, "1 must be stored");
  vphone_vcam_update_drive(&drive, 2);
  CHECK(atomic_load(&drive) == 1, "2 must leave camera 1 unchanged");
  vphone_vcam_update_drive(&drive, 0);
  CHECK(atomic_load(&drive) == 0, "0 must be stored");
}

static void test_index_valid(void) {
  CHECK(!vphone_vcam_index_valid(-1), "-1 is not a camera");
  CHECK(vphone_vcam_index_valid(0), "0 is a camera");
  CHECK(vphone_vcam_index_valid(1), "1 is a camera");
  CHECK(!vphone_vcam_index_valid(2), "2 is not a camera");
}

int main(void) {
  test_shm_path();
  test_index_lookups();
  test_parse_cams();
  test_cams_from_json();
  test_update_drive();
  test_index_valid();
  printf("VCamCameraIndexTests: %d checks, %d failures\n", g_checks, g_fails);
  return g_fails == 0 ? 0 : 1;
}
