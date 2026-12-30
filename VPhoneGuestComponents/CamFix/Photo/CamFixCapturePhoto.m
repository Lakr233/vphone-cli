// -[AVCapturePhotoOutput capturePhotoWithSettings:delegate:]: when the
// photo output is bound to our virtual camera, deliver a photo built from
// the shm frame instead of calling into the daemon's still pipeline.

#import "CamFixPrivate.h"

// MARK: - capturePhoto swizzle (modern + deprecated delegate paths)

static IMP cfx_orig_capturePhoto = NULL;

// AVCapturePhotoRequest hands every client delegate to its delegate storage
// with the main queue, so apps touch UIKit straight from these callbacks.
// The photo is still built on the calling background queue.
static void cfx_deliver_capturePhoto(id output, id delegate, int cam) {
  // Modern path used by any AVF client: build a real AVCapturePhoto from
  // the shm frame, tag it with our JPEG + CGImage so fileDataRepresentation
  // / CGImageRepresentation return our bytes, fire the modern delegate
  // didFinishProcessingPhoto:error:.
  // Falls back to the deprecated CMSampleBuffer delegate if the client
  // opts into it (only test harnesses do; production AVF clients implement
  // the modern method).
  SEL oldSel = NSSelectorFromString(
      @"captureOutput:didFinishProcessingPhotoSampleBuffer:previewPhotoSampleBuffer:resolvedSettings:bracketSettings:error:");
  if ([delegate respondsToSelector:oldSel]) {
    CMSampleBufferRef sbuf = cfx_build_cmsb(cam);
    if (!sbuf) { cfxlog(@"[capturePhoto] build_cmsb returned NULL"); return; }
    cfxlog(@"[capturePhoto] dispatching deprecated didFinishProcessingPhotoSampleBuffer:");
    dispatch_async(dispatch_get_main_queue(), ^{
      ((void (*)(id, SEL, id, CMSampleBufferRef, CMSampleBufferRef, id, id, id))objc_msgSend)(
          delegate,
          oldSel,
          output,
          sbuf,
          NULL,
          (id)nil,
          (id)nil,
          (id)nil);
      CFRelease(sbuf);
    });
    return;
  }

  SEL S5 = @selector(captureOutput:didFinishProcessingPhoto:error:);
  if (![delegate respondsToSelector:S5]) {
    cfxlog(@"[capturePhoto] delegate implements neither modern nor deprecated method");
    return;
  }

  uint32_t w = 0, h = 0;
  IOSurfaceRef surf = cfx_build_iosurface_from_shm(cam, &w, &h);
  if (!surf) { cfxlog(@"[capturePhoto] no IOSurface"); return; }

  // captureRequest = nil (no CAMCaptureEngine outside Camera.app). The
  // AVCapturePhoto init handles nil safely — objc_msgSend on nil returns 0
  // for the resolvedSettings / unresolvedSettings calls it makes during init.
  id photo = cfx_build_avcapturephoto_with_request(surf, w, h, nil);
  CFRelease(surf);
  if (!photo) { cfxlog(@"[capturePhoto] no AVCapturePhoto"); return; }

  NSData *jpeg = cfx_stamp_photo(photo, cam);
  cfxlog(@"[capturePhoto] firing didFinishProcessingPhoto: with vcam photo (%lu bytes jpeg)",
         (unsigned long)jpeg.length);
  dispatch_async(dispatch_get_main_queue(), ^{
    ((void (*)(id, SEL, id, id, id))objc_msgSend)(delegate, S5, output, photo, nil);
  });
}

static void cfx_capturePhoto_hook(id self, SEL _cmd, id settings, id delegate) {
  cfxlog(@"[capturePhoto] self=%p settings=%@ delegate=%@",
         self, settings, delegate);
  int cam = cfx_output_vcam_index(self);
  cfxlog(@"forVcam=%d camera=%d", cam >= 0, cam);

  if (cam < 0) {
    typedef void (*OrigFn)(id, SEL, id, id);
    ((OrigFn)cfx_orig_capturePhoto)(self, _cmd, settings, delegate);
    return;
  }
  __strong id retainedSelf = self;
  __strong id retainedDelegate = delegate;
  // Camera.app on iOS 27 takes its photos here rather than through the
  // moment-capture trio. Its CAMCaptureEngine matches the photo to the
  // request it registered for the settings' uniqueID and saves it only once
  // every callback for that request has arrived, so it gets the same full
  // sequence the moment-capture commit drives.
  if (cfx_delegate_registers_still_requests(delegate)) {
    __strong id retainedSettings = settings;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      @autoreleasepool {
        cfx_drive_capture(retainedSelf, retainedDelegate, retainedSettings);
      }
    });
    return;
  }
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    @autoreleasepool {
      cfx_deliver_capturePhoto(retainedSelf, retainedDelegate, cam);
    }
  });
}

void cfx_install_capturePhoto_hook(void) {
  Class cls = NSClassFromString(@"AVCapturePhotoOutput");
  if (!cls) { cfxlog(@"AVCapturePhotoOutput missing"); return; }
  SEL sel = @selector(capturePhotoWithSettings:delegate:);
  Method m = class_getInstanceMethod(cls, sel);
  if (!m) { cfxlog(@"capturePhotoWithSettings:delegate: not found"); return; }
  cfx_orig_capturePhoto = method_setImplementation(m, (IMP)cfx_capturePhoto_hook);
  cfxlog(@"installed capturePhoto hook (orig=%p)", cfx_orig_capturePhoto);
}
