// Host proof harness for how cfx_drive_capture ends a capture.
// Build/run:  make -C VPhoneGuestComponents test-camfix-moment-capture
//
// The executable links only Foundation. The resolved-settings classes are made
// at run time, and the frame and photo builders below stand in for the frame
// file and for AVCapturePhoto, so each can be made to fail.

#import "CamFixPrivate.h"

NSErrorDomain const AVFoundationErrorDomain = @"AVFoundationErrorDomain";

static int g_failures;
static BOOL g_hasSurface;
static BOOL g_hasPhoto;

#define CHECK(cond, what)                                              \
  do {                                                                 \
    if (!(cond)) {                                                     \
      g_failures++;                                                    \
      fprintf(stderr, "FAIL line %d: %s\n", __LINE__, what);           \
    }                                                                  \
  } while (0)

void cfxlog(NSString *fmt, ...) { (void)fmt; }
int cfx_output_vcam_index(id output) { (void)output; return 0; }
BOOL cfx_output_is_for_vcam(id output) { (void)output; return YES; }

IOSurfaceRef cfx_build_iosurface_from_shm(int cam, uint32_t *w, uint32_t *h) {
  (void)cam;
  if (!g_hasSurface) return NULL;
  *w = 1280;
  *h = 720;
  // Only released by the code under test, so any CF object will do.
  return (IOSurfaceRef)CFBridgingRetain([NSObject new]);
}

@interface FakePhoto : NSObject
@property (nonatomic, strong) id resolvedSettings;
@end
@implementation FakePhoto
@end

id cfx_build_avcapturephoto_with_request(IOSurfaceRef surf, uint32_t w, uint32_t h, id request) {
  (void)surf; (void)w; (void)h; (void)request;
  if (!g_hasPhoto) return nil;
  FakePhoto *photo = [FakePhoto new];
  photo.resolvedSettings = @"resolved";
  return photo;
}

NSData *cfx_stamp_photo(id photo, int cam) { (void)photo; (void)cam; return [NSData data]; }

@interface FakeSettings : NSObject
@property (nonatomic) int64_t uniqueID;
@end
@implementation FakeSettings
@end

// Camera.app's capture engine, as far as the end of a capture goes.
@interface FakeEngine : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *calls;
@property (nonatomic, strong) NSError *finishError;
@property (nonatomic, strong) NSError *stillError;
@property (nonatomic) int64_t stillUID;
@property (nonatomic, strong) id readySettings;
@end
@implementation FakeEngine
- (instancetype)init {
  if ((self = [super init])) _calls = [NSMutableArray array];
  return self;
}
- (void)captureOutput:(id)output didFinishProcessingPhoto:(id)photo error:(NSError *)error {
  (void)output; (void)photo; (void)error;
  [self.calls addObject:@"photo"];
}
- (void)captureOutput:(id)output didFinishCaptureForResolvedSettings:(id)settings error:(NSError *)error {
  (void)output; (void)settings;
  self.finishError = error;
  [self.calls addObject:@"finish"];
}
- (void)_didFinishStillImageCaptureForUniqueID:(int64_t)uid error:(NSError *)error {
  self.stillUID = uid;
  self.stillError = error;
  [self.calls addObject:@"still"];
}
- (void)captureOutput:(id)output readyForResponsiveRequestAfterResolvedSettings:(id)settings {
  (void)output;
  self.readySettings = settings;
  [self.calls addObject:@"ready"];
}
@end

static FakeEngine *drive(BOOL surface, BOOL photo) {
  g_hasSurface = surface;
  g_hasPhoto = photo;
  FakeEngine *engine = [FakeEngine new];
  FakeSettings *settings = [FakeSettings new];
  settings.uniqueID = 42;
  cfx_drive_capture([NSObject new], engine, settings);
  return engine;
}

static void checkFailure(FakeEngine *engine) {
  NSArray *expected = @[ @"finish", @"still", @"ready" ];
  CHECK([engine.calls isEqualToArray:expected], "a failed capture finishes and frees the shutter, in order");
  CHECK(engine.finishError.code == -11800, "the finish callback carries the error");
  CHECK(engine.stillError.code == -11800 && engine.stillUID == 42, "the engine's callback carries the error and the uid");
  CHECK(engine.readySettings != nil, "the ready callback names the capture");
}

int main(void) {
  @autoreleasepool {
    for (NSString *name in @[ @"AVCaptureResolvedPhotoSettings", @"AVCaptureResolvedPhotoSettingsInternal" ]) {
      objc_registerClassPair(objc_allocateClassPair(NSObject.class, name.UTF8String, 0));
    }
    checkFailure(drive(NO, YES));
    checkFailure(drive(YES, NO));

    FakeEngine *engine = drive(YES, YES);
    NSArray *expected = @[ @"photo", @"finish", @"still", @"ready" ];
    CHECK([engine.calls isEqualToArray:expected], "a photo is delivered before the capture ends");
    CHECK(!engine.finishError && !engine.stillError, "a photo reports no error");
    CHECK([engine.readySettings isEqual:@"resolved"], "the ready callback has the photo's settings");
  }
  if (g_failures) return 1;
  puts("CamFixMomentCaptureTests: ok");
  return 0;
}
