// Private interface shared by libcamfix's compilation units. Nothing here
// is dylib API: every declaration is hidden, so the export table stays the
// same as when libcamfix was one file.

#ifndef CAMFIX_PRIVATE_H
#define CAMFIX_PRIVATE_H

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <IOSurface/IOSurfaceRef.h>
#import <QuartzCore/QuartzCore.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include "VCamCameraIndex.h"
#include "VCamFrameProtocol.h"
#include "vcam_dataplane.h"

#define CFX_HIDDEN __attribute__((visibility("hidden")))

// MARK: - support (CamFixSupport.m)

CFX_HIDDEN void cfxlog(NSString *fmt, ...);
CFX_HIDDEN NSDictionary *cfx_overrides(void);
// The virtual camera index (VCamCameraIndex.h) of a device uniqueID, or -1.
CFX_HIDDEN int cfx_vcam_index_for_uid(NSString *uid);
// The index of the first virtual camera a session's inputs, or an output's
// connections, are bound to; -1 when none.
CFX_HIDDEN int cfx_session_vcam_index(AVCaptureSession *session);
// How many distinct virtual cameras a session's inputs are bound to.
CFX_HIDDEN int cfx_session_vcam_count(AVCaptureSession *session);
CFX_HIDDEN int cfx_connection_vcam_index(id connection);
CFX_HIDDEN int cfx_output_vcam_index(id output);
// The virtual camera a preview layer's connection is bound to, or the
// session's first virtual camera when the connection is not ready yet.
CFX_HIDDEN int cfx_preview_layer_vcam_index(id layer);
CFX_HIDDEN BOOL cfx_session_is_for_vcam(AVCaptureSession *session);
CFX_HIDDEN BOOL cfx_output_is_for_vcam(id self);

// MARK: - frame source (Frame/CamFixFrameSource.m)
//
// Every reader takes the camera index first and returns its empty result
// (NULL, NO, nil) for an index that is not a virtual camera.

CFX_HIDDEN CMSampleBufferRef cfx_build_cmsb(int cam);
CFX_HIDDEN CMSampleBufferRef cfx_build_oriented_cmsb(int cam, uint32_t fmt_out, uint32_t preset_w,
                                                     uint32_t preset_h, int angle, double zoom,
                                                     int extra_turns, BOOL mirror,
                                                     uint32_t *outW, uint32_t *outH);
CFX_HIDDEN BOOL cfx_shm_frame_size(int cam, uint32_t *w, uint32_t *h);
CFX_HIDDEN CVPixelBufferRef cfx_iosurface_copy(CVPixelBufferRef src) CF_RETURNS_RETAINED;
CFX_HIDDEN CGImageRef cfx_build_cgimage_from_shm(int cam) CF_RETURNS_RETAINED;
CFX_HIDDEN NSData *cfx_jpeg_from_cgimage(CGImageRef img);
CFX_HIDDEN IOSurfaceRef cfx_build_iosurface_from_shm(int cam, uint32_t *outW, uint32_t *outH) CF_RETURNS_RETAINED;

// MARK: - device (Device/)

CFX_HIDDEN void cfx_install_setActiveFormat_hook(void);
CFX_HIDDEN void cfx_install_exposure_hooks(void);
CFX_HIDDEN void cfx_stamp_exif(CMSampleBufferRef sb, double meanLuma);

// MARK: - device zoom (Device/CamFixZoom.m)

// Current virtual-camera zoom (0.5...25.0) for a camera index; 1 for an
// invalid one.
CFX_HIDDEN double cfx_device_zoom_for_camera(int cam);
// Re-read the device's zoom after AVFoundation changed it internally.
CFX_HIDDEN void cfx_zoom_note_device(id device);
CFX_HIDDEN void cfx_install_zoom_hooks(void);

// MARK: - photos (Photo/)

CFX_HIDDEN id cfx_build_avcapturephoto_with_request(
    IOSurfaceRef surf,
    uint32_t w,
    uint32_t h,
    id captureRequest);
CFX_HIDDEN NSData *cfx_stamp_photo(id photo, int cam);
CFX_HIDDEN void cfx_install_photo_representation_hooks(void);
CFX_HIDDEN void cfx_install_capturePhoto_hook(void);
CFX_HIDDEN void cfx_install_moment_capture_hooks(void);
CFX_HIDDEN void cfx_install_capturerequest_stubs(void);
// YES for Camera.app's CAMCaptureEngine, which registers each still request
// by uniqueID and waits for the whole callback sequence before saving.
CFX_HIDDEN BOOL cfx_delegate_registers_still_requests(id delegate);
// Delivers a photo built from the shm frame to such a delegate, with the
// full will/did/finish callback sequence for the settings' uniqueID.
CFX_HIDDEN void cfx_drive_capture(id output, id delegate, id settings);

// MARK: - Dual Capture private CameraUI / AVFCapture

@interface CAMCaptureEngine : NSObject
- (void)ensureMultiCamPictureInPictureCompositingResources;
- (void)setMultiCamPictureInPictureMetrics:(id)metrics;
@end

@interface CUCaptureController : NSObject
- (void)setMultiCamPictureInPictureMetrics:(id)metrics;
@end

@interface CAMMultiCamPIPMetrics : NSObject
- (instancetype)initWithTimestamp:(CMTime)timestamp
                            frame:(CGRect)frame
                     cornerRadius:(CGFloat)cornerRadius
                      borderWidth:(CGFloat)borderWidth
                      borderColor:(CGColorRef)borderColor
                  videoResolution:(NSInteger)videoResolution;
@end

@interface CAMPIPVideoPreviewView : NSObject
+ (CGSize)sizeForViewportSize:(CGSize)viewportSize;
- (CGRect)frame;
- (CALayer *)layer;
@end

@interface CAMPreviewView : NSObject
- (CGRect)viewportFrame;
- (CGRect)bounds;
@end

@interface AVCaptureMultiCamClientCompositingData : NSObject
- (instancetype)_initWithPrimarySampleBuffer:(CMSampleBufferRef)primarySampleBuffer
                  primaryGainMapSampleBuffer:(CMSampleBufferRef)primaryGainMapSampleBuffer
                       secondarySampleBuffer:(CMSampleBufferRef)secondarySampleBuffer
                secondaryGainMapSampleBuffer:(CMSampleBufferRef)secondaryGainMapSampleBuffer
                          outputSampleBuffer:(CMSampleBufferRef)outputSampleBuffer
                   outputGainMapSampleBuffer:(CMSampleBufferRef)outputGainMapSampleBuffer;
- (CMSampleBufferRef)outputSampleBuffer;
@end

@protocol CfxMovieRecordingDelegate <AVCaptureFileOutputRecordingDelegate>
- (void)captureOutput:(id)output
    readyForClientCompositingForOutputFileAtURL:(NSURL *)fileURL
                               compositingData:(id)compositingData;
@end

// MARK: - movies (Movie/)

CFX_HIDDEN void cfx_install_movie_recording_hooks(void);
CFX_HIDDEN void cfx_install_pip_metrics_hook(void);
CFX_HIDDEN void cfx_ensure_pip_metrics(void);
CFX_HIDDEN void cfx_ensure_pip_metrics_at(CMTime timestamp);
CFX_HIDDEN void cfx_install_video_mode_capability(void);
// Shared Dual Capture PiP state: preview VC, engine, metrics and hook install.
CFX_HIDDEN extern pthread_mutex_t cfx_pip_lock;

// MARK: - preview (Preview/)

CFX_HIDDEN BOOL cfx_preview_has_layers(void);
CFX_HIDDEN BOOL cfx_preview_layer_is_previewing(id layer);
CFX_HIDDEN void cfx_preview_note_session_stopped(AVCaptureSession *session);
CFX_HIDDEN void cfx_preview_start_timer(void);
CFX_HIDDEN void cfx_install_preview_layer_hooks(void);
CFX_HIDDEN void cfx_start_scan_timer(void);
CFX_HIDDEN CMSampleBufferRef cfx_tap_fetch_fresh(void) CF_RETURNS_RETAINED;
CFX_HIDDEN void cfx_tap_clear(void);
CFX_HIDDEN BOOL cfx_graph_is_delivering(void);
CFX_HIDDEN void cfx_install_remote_queue_tap(void);

// MARK: - sessions (Session/)

CFX_HIDDEN void cfx_track_vcam_session(id __unsafe_unretained session);
CFX_HIDDEN void cfx_untrack_vcam_session(id __unsafe_unretained session);
CFX_HIDDEN BOOL cfx_has_vcam_sessions(void);
CFX_HIDDEN BOOL cfx_session_is_vcam_running(AVCaptureSession *session);
CFX_HIDDEN BOOL cfx_session_is_client_stopped(AVCaptureSession *session);
CFX_HIDDEN BOOL cfx_has_session_running_hook(void);
CFX_HIDDEN void cfx_deliver_video_frames_once(void);
CFX_HIDDEN void cfx_install_session_guards(void);
CFX_HIDDEN void cfx_install_input_diagnostics(void);
CFX_HIDDEN void cfx_install_session_state_lies(void);
CFX_HIDDEN void cfx_install_asset_writer_settings(void);
CFX_HIDDEN BOOL cfx_output_frame_size(id out, uint32_t *w, uint32_t *h);

#endif
