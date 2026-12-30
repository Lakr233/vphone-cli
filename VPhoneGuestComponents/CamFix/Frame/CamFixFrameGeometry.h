// Where a data-output frame comes from in the shm frame, and what size it
// is delivered at. Pure arithmetic, so the host test can check it.

#ifndef CAMFIX_FRAME_GEOMETRY_H
#define CAMFIX_FRAME_GEOMETRY_H

#include <stdint.h>

typedef struct {
  uint32_t crop_x, crop_y, crop_w, crop_h;  // region of the shm frame
  uint32_t out_w, out_h;                    // delivered size, before rotation
  int turns;                                // clockwise quarter turns, 0...3
  double zoom;                              // logical device zoom, 0.5...25
} cfx_frame_plan_t;

// frame_w x frame_h: the shm frame, upright as a viewer sees it.
// preset_w x preset_h: the landscape size the session preset delivers on a
//   real camera, 0 x 0 when the preset pins none (the crop is delivered as is).
// angle: the connection's clockwise rotation angle in degrees.
// zoom: >= 1 crops further into the centre; 0.5...1 scales the whole frame
//   down inside a black canvas of the normal output size (digital zoom-out,
//   since the host frame has no wider lens to draw from).
// Returns 0 on success, -1 when the frame is empty.
int cfx_frame_plan(uint32_t frame_w, uint32_t frame_h, uint32_t preset_w,
                   uint32_t preset_h, int angle, double zoom,
                   cfx_frame_plan_t *plan);

// Resolves the unrotated (landscape) target dimensions to pass as
// preset_w x preset_h into cfx_frame_plan:
//   1. settings_w x settings_h from AVCaptureVideoDataOutput.videoSettings
//      (already oriented for `angle` by AVFoundation: e.g. 720x1280 at 90/270,
//      so unrotated is 1280x720 -> cfx_frame_plan outputs 720x1280);
//   2. preset_w x preset_h from the session preset when non-zero;
//   3. format_w x format_h from the active device format when non-zero;
//   4. 0 x 0 otherwise (deliver crop at its own size).
void cfx_resolve_target_size(uint32_t settings_w, uint32_t settings_h,
                             uint32_t preset_w, uint32_t preset_h,
                             uint32_t format_w, uint32_t format_h,
                             int angle, uint32_t *out_w, uint32_t *out_h);

#endif
