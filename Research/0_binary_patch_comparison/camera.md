[Patch comparison](../0_binary_patch_comparison.md)

# Camera

## Camera hook: `videoSettings` dimensions and session/preview lifecycle (2026-12-30)

no new patch and no new library; `libcamfix.dylib` changes behaviour only.
`AVCaptureVideoDataOutput` delivery now resolves frame dimensions from
`output.videoSettings` (unrotated for portrait connections), `sessionPreset`,
and `device.activeFormat` so a portrait `720×1280` request no longer receives
`404×720`, enforces `alwaysDiscardsLateVideoFrames`, and marks IOSurface copies
Metal/CoreGraphics-compatible. `AVCaptureSession` `isRunning` stays `NO` until
`startRunning`, fires KVO `@"running"`, `AVCaptureSessionDidStartRunningNotification` /
`DidStopRunningNotification`, and `AVCaptureInputPortFormatDescriptionDidChangeNotification`,
and fills `synchronizationClock` / `masterClock` / port `clock` and
`formatDescription` fallbacks. `AVCaptureVideoPreviewLayer` adopts layers
created before `addInput:` or via `setSessionWithNoConnection:`, maps
`videoGravity`, and drives `isPreviewing` with KVO `@"previewing"`. Details:
[`Guest/virtual_camera_transport.md`](../Guest/virtual_camera_transport.md#videosettings-dimensions-and-sessionpreview-lifecycle-2026-12-30).

## Camera hook: Dual Capture PiP and movies (2026-12-28)

no new patch and no new library; `libvcamcaptured.dylib` and
`libcamfix.dylib` change behaviour only. Virtual camera formats now publish
`kFigCaptureSourceFormatKey_MultiCamSupported`, so
`AVCaptureMultiCamSession` accepts them. libcamfix delivers each data-output
connection and preview layer from that connection's camera, posts the
session-start and preview-start notifications the idle graph never sends,
and records Dual Capture movies through Camera's client compositing path.
PiP metrics, the preview controller and the capture engine are cached under
one lock; the preview controller and engine are weak. Details and
validation:
[`Guest/virtual_camera_transport.md`](../Guest/virtual_camera_transport.md#dual-capture-pip-and-movies-2026-12-28).

## Camera session teardown (2026-10-29)

Source-only change in libcamfix.
Session tracking uses `objc_storeWeakOrNil` and a strong weak-load before
weak-table insertion. It skips sessions already in deallocation.
No firmware patch or preset changes. A small camera app reproduces the
original abort on iOS 27.0.1 (24A446). See
[reproduction and crash stack](../Guest/virtual_camera_transport.md#session-registration-during-teardown-2026-10-29).

## Integration check (2026-09-25)

A clean `/tmp` restore tree assembled
from cloudOS 26.4 (23E5207q) and iPhone17,3 iOS 27.0 (24A435) completed
the public `fw patch` command with 191 records: 7 former EXP kernel records
and 23 DeviceTree records. The unchanged BuildManifest retained its input
SHA-256. Against the existing iOS 27 VM's read-only system image,
`patch-hv-vmm-dsc --dry-run` found 29 writable cstrings and 15 blacklist
entries; `patch-camera-dsc --dry-run` found six methods. A copy of that
VM's watchdogd was patched, passed `codesign -v`, and was unchanged on a
second run. The Preboot DT rewrite succeeded on a copy and was likewise
unchanged on a second run. The original VM disk was not modified or booted.

## Camera hooks and environment update (2026-09-25; not yet verified in a guest)

`cfw install` also places `libvcamcaptured.dylib` and
`libcamfix.dylib` in `/usr/lib`. SystemHook treats
`/usr/libexec/cameracaptured` as an injection target and loads
`/usr/lib/libvcamcaptured.dylib` there, and loads `/usr/lib/libcamfix.dylib`
into app processes that already have AVFoundation loaded. Neither needs
ElleKit or a bootstrap: both hooks install their own Objective-C method
replacements. A missing library is skipped silently; other load failures are
logged to `vphone-systemhook.log`. A running guest receives changed copies of
all four `/usr/lib` libraries through the vphoned environment update
(`Research/vphoned_http_api.md`). Validation: `processes.list` shows
`cameracaptured`, `vphone-systemhook.log` records `camera-hook=... result=loaded`
for its PID, and `vcamcaptured.log` shows the hook installing its source.

## Camera hook: front lookups and data-output frames (2026-10-10)

no new
patch and no new library; `libcamfix.dylib` changes behaviour only. It
answers front-camera lookups with the single vcam device and delivers
data-output frames at the session preset's size, orientation and pixel
format with device exposure values. Details and validation:
[`Guest/virtual_camera_transport.md`](../Guest/virtual_camera_transport.md).

## Camera hook: the virtual camera on iOS 27 (2026-10-22)

no new patch
and no new library; `libvcamcaptured.dylib` and `libcamfix.dylib` change
behaviour only. iOS 27 has no `_sSourceList`, so `libvcamcaptured` adds
the synthetic backing to the `FigCaptureSourceBackingsProvider` its
microphone hook builds, which `FigCaptureSourceManager` publishes from.
`libcamfix` gives Camera.app's `-capturePhotoWithSettings:delegate:` the
full callback sequence it waits for before saving, and starts the preview
scan for a client that skips `-startRunning`. Camera.app's shutter saves
photos again on 27 (issue #707) and on 26.6.2, which shoots the same way.
Camera.app video recording followed (see the next note). Details and validation:
[`Guest/virtual_camera_transport.md`](../Guest/virtual_camera_transport.md#ios-27-the-camera-through-the-backings-provider-2026-10-22).

## Camera hook: Camera.app video recording (2026-10-22)

no new patch and
no new library; `libcamfix.dylib` changes behaviour only. For a vcam-bound
`AVCaptureMovieFileOutput` it writes the shm frames (and, when the session
has a microphone input, an AVAudioEngine microphone track) to the
requested movie with AVAssetWriter and sends the recording delegate its
start and finish callbacks, so Camera.app's VIDEO mode saves movies on 27.0
and 26.6.2. On 26.x it also sets `CAMCaptureCapabilities._videoSupported`,
which comes from `AVGQVideoCameraCapability` and is NO on a guest, so the
VIDEO tab appears. Details and validation:
[`Guest/virtual_camera_transport.md`](../Guest/virtual_camera_transport.md#cameraapp-video-recording-2026-10-22).

## Camera hook: data-output timestamps (2026-12-25)

no new patch and no
new library; `libcamfix.dylib` changes behaviour only. Frames for
`AVCaptureVideoDataOutput` delegates carry the host time clock, like the
microphone's samples, instead of a timeline that begins at zero. An app that
writes its own movie can finish it again. Details and validation:
[`Guest/virtual_camera_transport.md`](../Guest/virtual_camera_transport.md#data-output-timestamps-on-the-host-clock-2026-12-25).

## Camera hook: one proven site in CMCapture (2026-12-25)

no new patch and no
new library; `libvcamcaptured.dylib` changes behaviour only. It used to rewrite
every `mov w20, #-12783` and `mov w8, #-12783` in CMCapture, 35 words on
27.3.1, to get past one of them. It now changes one branch: the one that ends
the session graph when a camera pipeline wants a master clock and the session has
none. The branch is found by its code; none or two that fit is logged as MISSING
and nothing is written. The synthetic device and stream override only methods
that CMCapture's classes have, with the types they have there. Sites, reasons
and tests:
[`Guest/virtual_camera_transport.md`](../Guest/virtual_camera_transport.md#the-clock-check-and-the-property-overrides-2026-12-25).

## Camera hook: video zoom across capture paths (2026-12-26)

no new patch and no
new library; `libcamfix.dylib` changes behaviour only. The synthetic device
now keeps a per-camera logical video zoom in the advertised 0.5x...25x
range and applies it to preview, photos, movie recording and
`AVCaptureVideoDataOutput`. Public and private zoom setters and ramps are
hooked on `AVCaptureFigVideoDevice`; a ramp runs on the main queue and is
cancelled by a newer set/ramp, `cancelVideoZoomRamp`, or
`setActiveFormat:resetZoomAndFrameRates:`. Non-virtual cameras pass through
to AVFoundation. Details and validation:
[`Guest/virtual_camera_transport.md`](../Guest/virtual_camera_transport.md#video-zoom-across-capture-paths-2026-12-26).
