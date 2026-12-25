#ifndef VCAM_SYNTHETIC_H
#define VCAM_SYNTHETIC_H

// The synthetic camera: its FigCaptureSourceBacking, the source appended
// to the daemon's source list, and the BWFigCaptureDevice /
// BWFigCaptureStream subclasses the device vendor hands out for it.

#include "VCamCapturedPrivate.h"

#pragma GCC visibility push(hidden)

// Camera cam's CaptureDeviceID attribute (vphone:vcam:device:<cam>), or nil
// out of range. The -[BWFigCaptureDeviceVendor copyDeviceWithID:…] hook
// matches it through vphone_vcam_index_for_capture_device_id; both follow the
// table in VCamCameraIndex.h.
NSString *vcc_synth_device_id(int cam);

// Opaque unique ID of the one realtime video stream camera cam publishes
// (vphone:vcam:stream:video:<cam>), or nil out of range.
NSString *vcc_synth_stream_id(int cam);

// The FigCaptureSourceBacking describing camera cam (attributes and
// formats), or nil when cam is out of range or a required class or key is
// missing. Camera 0 is the Back camera, camera 1 the Front camera.
id vcc_build_backing(int cam);

// YES where the daemon publishes its sources from the backings provider
// (iOS 27) rather than from `_sSourceList` (iOS 26.x).
BOOL vcc_provider_publishes_sources(void);

// Adds both cameras' backings to a FigCaptureSourceBackingsProvider's
// backings, so the source manager made from it publishes the cameras. Does
// nothing where the daemon still publishes from `_sSourceList`.
void vcc_provider_add_synthetic_camera(id provider);

// VccSynthDevice, registered on first use; Nil until then or on failure.
extern Class vcc_synth_device_class;

// Offset of BWFigCaptureDevice's deviceID ivar; -1 until resolved.
extern ptrdiff_t kBWFigCaptureDevice_deviceID_Offset;

// A method of a synthetic class: `shape` is its return value and arguments,
// each 'p' (an object or another pointer), 'i' (a 32-bit integer) or 'B'.
typedef struct {
  const char *name;
  IMP imp;
  const char *shape;
} vcc_override_t;

// Overrides in `cls` the methods its superclass has. A release may lack one: a
// direct method is not in its class, and a call to it never reaches a subclass.
// Such a name is logged and left out. Returns NO, and logs it, when a method has
// other types than its override.
BOOL vcc_add_overrides(Class cls, const vcc_override_t *overrides, unsigned count);

// Offset of the first ivar in `names` (NULL-terminated) found on cls, or -1.
ptrdiff_t vcc_resolve_ivar(Class cls, const char *what, const char *const *names);

#pragma GCC visibility pop

#endif
