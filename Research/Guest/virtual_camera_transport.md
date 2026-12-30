# Virtual camera transport and capture hooks

## Host camera sources

The Camera menu holds a per-VM list of sources. A source is a system camera
(a device unique ID, or System Default, plus a rotation), a video file or a
test pattern. Add Source appends one; Remove Source deletes one. Each source
carries a Front Camera and a Back Camera checkmark, and each side is held by
exactly one source. The first source added holds both sides; Front Camera or
Back Camera on another source moves that side to it. Removing a source hands
its sides to the first remaining source. A side is never left unassigned
while any source exists.

The list is saved in the VM's `config.plist` (`cameraSources`) after every
change and restored at launch. An entry that cannot be decoded is dropped, a
side no entry holds goes to the first source, and a source whose file is
missing or whose camera cannot be opened is shown as Unavailable with the
error as its tooltip. With no sources, Start Streaming is disabled.

Each source has its own producer. Start Streaming opens system-camera
sessions on their own serial queues; Stop Streaming, removing a source,
replacing it and VM shutdown stop them. Selecting sources without streaming
starts nothing. Reconnecting the guest transport resumes an active stream but
never restarts a stopped one. System-camera selection uses unique IDs, never
names, and enumerates built-in, external, Continuity and Desk View devices
afresh each time the picker opens. Cancel keeps the list; an explicitly
selected disconnected camera is reported, never replaced by another.

Every 30 Hz tick the server takes one frame per producer, aspect-fits it onto
a black 1280x720 BGRA frame, and sends it once with that source's `cams`
list (see the wire format below). Camera permission is requested for video
only, never for the microphone. Launchpad declares `NSCameraUsageDescription`
and the hardened-runtime camera entitlement; the core bundle carries the
usage description for standalone launches.

## Runtime boundary

The host camera server sends BGRA frames over VSOCK port 1338. `vphoned`
receives them, writes a sequence guarded shared memory frame for each
camera named in the header's `cams`, and posts `com.vphone.vcam.frame`. The optional `libvcamcaptured` hook reads that frame
and supplies it to camera clients. The host's **Camera server: connected**
status confirms the VSOCK connection only. It does not confirm that a camera
app or the capture hook is installed, loaded, or showing a preview.

The shared protocol and runtime paths are in
`VPhoneGuestComponents/VCamCaptured/VCamFrameProtocol.h`. All camera runtime
files live in `/var/mobile/Media/SimulatedCamera`: the shared frames
`vphone-vcam-frame.shm` (Back) and `vphone-vcam-frame-front.shm` (Front), daemon log `vphone-vcam.log`, hook logs
`vcamcaptured.log` and `camfix.log`, and synthetic photo diagnostic
`vphone-synth-photo.bgra`. `vphoned` waits for the mobile home to be ready,
creates the directory with the mobile account as owner, and then opens the
shared file and binds port 1338. If setup fails during early boot, the
listener retries.

## Failure observed before the media path change

On 2026-09-24, the old daemon required a shared file and log under a directory
that this VM did not have. Shared memory initialization failed before the
VSOCK listener started. Its diagnostic went to the same nonexistent directory.
The host repeatedly logged POSIX error 54, `Connection reset by peer`. The
camera transport now uses the mobile media directory directly, without
installation-layout detection. A system log fallback retains diagnostics when
file logging fails.

At the 2026-09-24 transport test, the camera hook dylibs were not installed or
loaded. Since 2026-09-25, `cfw install` and the vphoned environment update
place both hooks in `/usr/lib`, and SystemHook loads them without a bootstrap;
see the camera hook note in `Research/0_binary_patch_comparison.md`. The
remainder of this section describes the earlier state. An initial check of fixed application directories also missed
Camera.app, but a later app registration query found
`com.apple.camera` in an application container under
`/private/var/containers/Bundle/Application`. The guest component archive
builds the camera hooks but does not install them; see
`VPhoneGuestComponents/README.md`. Camera.app preview and still/video capture
were therefore unverified.

## Transport acceptance on the media directory

On 2026-09-24, the integrated VM exposed `127.0.0.1:8765` for its guest API.
`/var/mobile/Media/SimulatedCamera/vphone-vcam.log` showed
`listening on vsock 1338`, `client connected`, and published frame counts.
The host Camera menu showed **Camera server: connected**. Shared memory was
read back through `GET /v1/files/content` with its `path` query set to
`/var/mobile/Media/SimulatedCamera/vphone-vcam-frame.shm`.

| Source and action | Shared memory observation |
| --- | --- |
| Test Pattern, streaming | Two samples were 8,388,672 bytes each. Frame index increased from 305 to 469 and the file hash changed. The header described 1280×720 BGRA, 5,120 bytes per row, and 3,686,400 pixel bytes. |
| Stop Streaming | Frame index remained 622 and the complete shared file hash stayed identical across two samples. |
| Video File, streaming | A generated 320×180 MOV was selected in the host menu. Frame index increased from 750 to 888 and the pixel payload hash changed. |
| Source: Off | Frame index remained 1,628 and the complete file hash stayed identical across two samples. The host menu returned to **Start Streaming**. |

This verifies the host-to-guest transport and shared frame publication,
including source selection and stopping. A full camera acceptance test still
needs a supported hook loading path: verify the hook is loaded, open
Camera.app's preview, compare visible frames against Test Pattern and Video
File, then test still and video capture separately. After the relocated path
passed its guest test, the stale
`/var/mobile/Library/vphone-vcam-frame.shm` and
`/var/mobile/Library/vphone-vcam.log` files from the earlier build were
removed through the guest API. A subsequent directory listing contained
neither file.

## The patch race that froze the whole VM (2026-10-05)

"Opening the camera freezes the VM" had two crashes behind it, both in
`cameracaptured`, and the freeze itself was never a camera-graph problem:
when the daemon crash-loops and launchd throttles it, every process that
first touches AVCapture — SpringBoard included — blocks in a synchronous
XPC to it, and the whole UI stops answering. The prewarm crash (row 23 of
the CFW table) was the first trigger; the second, still present after that
fix, was ours.

`vcc_patch_word` rewrites CMCapture shared-cache `__text` through
`vm_protect(RW|COPY)` → write → `vm_protect(RX)`. During that window the
whole 16K page has no execute permission, and the pages it touches are live
XPC server code the daemon runs constantly. Two crash reports caught the
race red-handed, both with the patching thread (`vcc_install_csp_requires_
master_clock_hook` → `vcc_scan_and_patch` → `vcc_patch_word`) in the same
process when another thread died fetching an instruction in a page mid-flip
(region snapshot: `r-x/rwx`, `SM=COW`):

| Report | Faulting queue | Dying frame |
| --- | --- | --- |
| `ipad-mini-01` `cameracaptured-2026-10-03-045638.ips` | `com.apple.coremedia.flashlight(34)-messages` | `__FigFlashlightGetClassID_block_invoke`, SIGBUS `KERN_PROTECTION_FAILURE` |
| `ipad-pro-13` `cameracaptured-2026-10-04-225558.ips` | `com.apple.coremedia.capturesource(523)-messages` | `captureSourceServer_handleRegisterNotificationForProprietaryDefaultChangesMessage`, same exception |

The capturesource queue is exactly what fires when a client opens the
camera: registering for source-change notifications is part of enumeration.
So "open camera" both restarts the daemon's traffic (after any crash or
restart, the hook reinstall at +3 s re-opens the window) and supplies the
thread that dies in it.

The fix (row 25 of the CFW table) stops the world around the flip:
`task_threads` + `thread_suspend` of every other thread, the two
`vm_protect` calls, the word write and the icache invalidation, then
`thread_resume`. The stopped section takes no locks, allocates nothing and
logs nothing — a frozen thread holding the malloc lock must not deadlock
the patcher — and all `vcc_log` calls moved after the resume. A mutex
serialises patchers. Kill-and-relaunch stress (killing `cameracaptured`
with Camera.app auto-reconnecting, the same collision the crashes came
from) is the validation.


## Idle cost (2026-10-09)

With no camera client, both camera hooks used to keep timers running for
the life of their process:

- `libvcamcaptured` armed its 30 Hz viewfinder and sink drive when it
  installed its hooks, three seconds after `cameracaptured` started. Each tick
  copied an empty stream list and an empty sink table and returned, which woke
  the daemon 27,000–28,000 times in 15 idle minutes (30.2/s, 2–3 s of CPU) on
  an iPhone 27.0 guest. The drive now runs only while it has a consumer
  (`VCamCaptured/Frames/VCamDriveGate.{h,c}`): `-[FigCameraViewfinderStream
  openWithDestination:]` and every new `BWImageQueueSinkNode` or
  `BWRemoteQueueSinkNode` start it, and the first tick that finds no open
  stream and no live sink stops it. A consumer that appears during a tick
  keeps it running; start and stop run under the gate's lock. The log shows
  `viewfinder drive started (30 Hz, start #N)` and `viewfinder drive stopped`.
  `make -C VPhoneGuestComponents test-vcam-drive-gate` covers the gate.
- `libcamfix` loads into every app-path process that has AVFoundation, which
  on a fresh guest includes SpringBoard, PosterBoard, AccessibilityUIServer,
  InputUI and most widget extensions. Each armed the 1 Hz preview-layer scan
  on its main queue as soon as AVFCapture loaded, walking the whole layer tree
  every second. The scan now starts with the first vcam-bound session that
  reaches `-[AVCaptureSession _setRunning:YES]`; the preview-layer
  initializer hooks still adopt layers directly. If `_setRunning:` cannot be
  hooked, the scan starts at install as before.

After both changes `cameracaptured` took about one wakeup a second in the same
window, and AccessibilityUIServer and InputUI dropped from about 900 each to
under 10. The numbers are in [`service_trimming.md`](service_trimming.md#idle-cost-of-vphones-own-components).
Camera frames were not checked live after the change: an iPhone 27.0 guest
publishes no synthetic camera at all (`libvcamcaptured` logs `_sSourceList not
located` on every boot), so nothing can start the drive there. That is a
separate open item ([iOS 27 capture sources](ios27_capture_microphone_source.md#4-the-virtual-camera-does-not-change-this)),
since closed ([below](#ios-27-the-camera-through-the-backings-provider-2026-10-22)).
On 26.6.2 the synthetic source is published and the Camera app starts.

## The two virtual cameras

The guest publishes two synthetic cameras, from `VPhoneGuestComponents/VCamCaptured/VCamFrameProtocol.h`
and `VCamCameraIndex.h`:

| Index | AVF uniqueID | Position | Name | CaptureDeviceID | Stream ID |
| --- | --- | --- | --- | --- | --- |
| 0 | `vphone:vcam:0` | Back | vphone Virtual Camera | `vphone:vcam:device:0` | `vphone:vcam:stream:video:0` |
| 1 | `vphone:vcam:1` | Front | vphone Virtual Camera (Front) | `vphone:vcam:device:1` | `vphone:vcam:stream:video:1` |

Camera 0 is backed by `vphone-vcam-frame.shm`, camera 1 by
`vphone-vcam-frame-front.shm`. Both files use the same 64-byte header and
seqlock and the same notify name. vphoned posts it once per published tick,
and readers re-check both files.

The frame header on port 1338 carries `"cams": [0]`, `[1]` or `[0,1]`: the
cameras the frame is for. A header without `cams` means `[0,1]`. A `cams`
value that is not an array of 0 or 1 values (empty, longer than two, or
non-integer) makes vphoned log, skip that frame's pixels and keep the
connection. The framing (`u32 total`, `u32 headerLen`, JSON, pixels) is
unchanged.

Checked on a 26.6.2 guest with an app that records its
`AVCaptureVideoDataOutput` frames with `AVAssetWriter` and serializes the
device's exposure numbers to JSON, the first version of the single back
camera failed a front-camera client this way:

| Symptom | Cause |
| --- | --- |
| Preview shows frames, the sample buffer delegate gets none | The front lookup returned no device, so the session had no input; `cfx_session_is_for_vcam()` never matched and delivery skipped it. The preview layer pump draws every adopted layer regardless of its session, which hides this. `camfix.log` shows `forVcam=0` and no `[video delivery] tracking session`. |
| Delivered frames are 1280x720 landscape BGRA whatever the client asked for | Delivery ignored the connection's rotation and mirroring, the output's pixel format and the session preset. |
| `AVAssetWriter` fails with `-11800` (`-19642`) on the first frame | `-recommendedVideoSettingsForAssetWriterWithOutputFileType:` answers width, height and bit rate 0 because the graph never negotiated a format, and the delivered buffers were not IOSurface-backed. |
| `Invalid number value (infinite) in JSON write` | `lensAperture`, `ISO` and `exposureDuration` are 0 on the vcam device, so EV = log2(N²/t) − log2(ISO/100) is −inf. |

`libcamfix` now:

- does not hook any camera lookup. VCamCaptured publishes the Back and Front
  cameras with their own positions, so `+defaultDeviceWithDeviceType:mediaType:position:`
  and `AVCaptureDeviceDiscoverySession.devices` answer with the camera of that
  side natively. libcamfix serves each client's frames from the camera its
  session uses. There is no
  `position` setting any more: the old `position` key of
  `SimulatedCamera/camfix-video.plist` is not read. A client that enumerates
  `+devicesWithMediaType:` sees both cameras and picks by position itself.
- delivers data-output frames the way a real camera would for that session:
  the preset's size (`AVCaptureSessionPreset640x480` → 640x480, 480x640 for a
  portrait connection), a centre crop of the upright shm frame, turned for
  180 / 270 and mirrored when the connection is, in the output's pixel format
  (BGRA, or 420v for 420v / 420f), in IOSurface-backed buffers carrying an
  `{Exif}` attachment. The crop and size plan is
  `CamFix/Frame/CamFixFrameGeometry.c`, covered by
  `make -C VPhoneGuestComponents test-camfix-geometry`.
- answers the recommended writer settings with H.264 at that size.
- reports aperture 2.2, ISO 100, exposure 1/30 s and 1/30 s frame durations,
  and stamps the same numbers, with a brightness value that follows the
  frame's mean luma, into each delivered frame's `{Exif}`.

With these, the app's front-camera session received frames, recorded and
uploaded its clip, and its back-camera photo capture still worked in the same
process. Limits: a 420f request gets 420v; delivery does not consult camera
authorization (the fallback calls the delegate directly, as before), so a
denied-permission path cannot be exercised; an iPhone 27.0 guest still
publishes no synthetic source (until the change below).

## iOS 27: the camera through the backings provider (2026-10-22)

[Issue #707](https://github.com/Lakr233/vphone-cli/issues/707) reported that
on an iOS 27.0.1 guest the Camera shutter and Safari's "Save Image" did
nothing, and blamed missing `photolibraryd`, `camerawriterd` and
`mediaassetd`. None of the three exists on stock iOS 27 (checked on the
mounted 24A435 System volume; `assetsd` is the Photos writer and is
present). On `photo707` (iPhone17,3, 27.0 24A435, default slimmed template,
bundle 2.10.1 from main) PhotoKit `performChanges` with an image, with
`addResourceWithType:fileURL:` and `UIImageWriteToSavedPhotosAlbum` all
saved, and so did Safari's "Save to Photos". The one real failure was the
Camera shutter: iOS 27 published no virtual camera at all, the open item
above.

### Where iOS 27 publishes sources

`_sSourceList` is gone. `-[FigCaptureSourceManager copySourcesWithType:
clientAuditToken:clientIsBincompat:]` makes each client's sources on
request: for every `FigCaptureSourceBacking` in
`+[FigCaptureSourceBackingsProvider sharedCaptureSourceBackingsProvider]
.sourceBackings` it calls `FigVideoCaptureSourceCreateFromBacking` (video)
or `FigAudioCaptureSourceCreateFromBacking` (audio), after filtering on the
backing's `attributes.deviceType` and `position`. The shared manager itself
is made from the same array (`+sharedCaptureSourceManager`'s once block ->
`-initWithBackings:fineGrainThermalMonitoringEnabled:…`). The provider keeps
the backings in an `NSMutableArray *_sourceBackings`, which
`-_addBackingsForSourceInfoDictionaries:` fills with
`-initWithMediaType:attributes:cachedProperties:formats:missingFormatNames:
synchronizedStreamUniqueIDs:unsynchronizedStreamUniqueIDs:` — the same
initializer `vcc_build_backing()` already used for 26.x, which wraps the
attributes dictionary in `FigCaptureSourceAttributes`. iOS 26.6.2 (23G90)
has the provider class but no `FigCaptureSourceManager`, and still serves
`_sSourceList`.

### The change

- `VCamCaptured/Synthetic/VCamProviderSource.m`: where
  `FigCaptureSourceManager` exists, the synthetic backing is appended to the
  provider's `_sourceBackings` once, when the microphone hook
  (`VCamMicrophoneSource.m`) builds the provider the daemon could not. That
  happens at the daemon's first source query, before the source manager is
  made. `vcc_install_synthetic` (the `_sSourceList` path) returns early there.
- `CamFix/Photo/CamFixCapturePhoto.m`: Camera.app on 27 takes photos with
  `-capturePhotoWithSettings:delegate:`, not the moment-capture trio. When the
  delegate is its `CAMCaptureEngine` (it answers
  `_resultsQueueRegisteredStillImageRequests`; the ivar is
  `__resultsQueueRegisteredStillImageRequests`), the hook now runs the
  moment-capture driver: the engine's request for the settings' uniqueID,
  then will/did/finish for it. With only `didFinishProcessingPhoto:` the
  engine filed the photo under captureID 0, logged "Have not received final
  callback", and saved nothing. Other delegates keep the single callback.
- `CamFix/Session/CamFixSessionGuards.m`: the `isRunning` lie made Camera.app
  log "Session is already running. Skipping call to startRunning", so
  `_setRunning:YES`, which started the preview-layer scan, never came and the
  viewfinder stayed black. The lie now starts the scan too. (Superseded on
  2026-12-30: `-isRunning` is now a pure read-only getter that stays `NO` until
  `-startRunning`, and `-startRunning` / `-addInput:` arm the timers; see
  [below](#videosettings-dimensions-and-sessionpreview-lifecycle-2026-12-30).)

The daemon only parses the session configuration (`cameraCfgs.count=1`,
"Wide back BGRA/1280x720"); it never builds a graph or asks the vendor for
the device, so preview and photos come from `libcamfix` in the client, as
the hook was designed.

### Validation

On `photo707` (iPhone17,3, 27.0 24A435):

- With a 1280x720 BGRA test frame written into the shared frame file,
  Camera.app showed the frame in its viewfinder, and each shutter press saved
  a 1280x720 JPEG of it to `DCIM/100APPLE` with the library thumbnail
  updated (three in a row).
- With the host streaming its test pattern (Features -> Source: Test
  Pattern -> Start Streaming), the viewfinder moved with the stream and the
  shutter saved the streamed frame.
- A third-party app got `vphone:vcam:0` from `+defaultDeviceWithMediaType:`,
  ran an `AVCaptureSession` and received a 24,635-byte photo from
  `AVCapturePhotoOutput`.
- Voice Memos recorded and saved a 14 s memo with the camera backing in the
  provider.
- No crash reports from Camera, cameracaptured or Voice Memos.

On `cam26` (iPhone17,3, 26.6.2 23G90), the source still goes into
`_sSourceList` (`appended source — list 0 -> 1`; no provider line). Camera.app
there also shoots with `-capturePhotoWithSettings:delegate:`: with the
previous `libcamfix` the shutter saved nothing, with this one it saved the
streamed frame, through the same callback sequence.

Camera.app video recording did not work on either at this point; see
[the next section](#cameraapp-video-recording-2026-10-22).

Restarting vphoned (or replacing the shared frame file) leaves the host
streaming into the old mapping: the host notices a dead connection only when
a send fails. Restart the VM, then start streaming again.

## Camera.app video recording (2026-10-22)

Camera.app's VIDEO mode records with `-[AVCaptureMovieFileOutput
startRecordingToOutputFileURL:recordingDelegate:]` into
`DCIM/.MISC/Incoming/<id>.MOV` and stops with `-stopRecording`; its
`CAMCaptureEngine` saves the file once the delegate gets
`-captureOutput:didFinishRecordingToOutputFileAtURL:fromConnections:error:`.
A vcam session's graph never runs, so the output never started: the timer
stayed at 00:00:00, no file was written, and with the request still open the
engine refused photos until Camera.app was relaunched.

`CamFix/Movie/CamFixMovieRecording.m` takes both calls for a vcam-bound
movie output and never calls the original:

- A recorder on its own queue writes the shm frame at 30 Hz with
  AVAssetWriter: H.264, 1280x720 (the frame as photos get it), in a
  QuickTime movie at the requested URL, timed from the first frame.
- After the first frame the delegate gets
  `-captureOutput:didStartRecordingToOutputFileAtURL:fromConnections:`; after
  `-stopRecording`, once the writer has finished, the didFinish callback
  with no error (or with one if the writer failed or no frame arrived).
- `-isRecording`, `-recordedDuration` and `-outputFileURL` answer for the
  recorder while it runs.
- When the session has an audio input the daemon records no sound either,
  so an AVAudioEngine input tap records the microphone into an AAC track,
  timed on the same uptime clock as the frames. The tap's buffer is copied
  into a CMSampleBuffer on the tap's thread, since the engine reuses it.

iOS 26.6.2's Camera.app lists VIDEO only when `-[CAMCaptureCapabilities
isVideoSupported]` is set. `-initWithHostProcess:` fills the `_videoSupported`
ivar behind it from `AVGestaltGetBoolAnswer(AVGQVideoCameraCapability)`,
which is NO on a guest, and other CameraUI code reads the ivar directly. The
hook sets the ivar after the initializer when the vcam device exists. iOS 27
dropped the ivar: `-[CAMUserPreferences supportedCaptureModesForCapabilities:
emulatingImagePicker:]` always adds photo and video, and
`-isSupportedMode:withDevice:` answers both with the camera. The hook does not
install there.

Validation, with the host streaming its test pattern:

| Guest | Result |
| --- | --- |
| `photo707`, iPhone17,3 27.0 | Timer counts; IMG_0013.MOV: H.264 1280x720 126 frames 4.13 s, AAC 44.1 kHz mono 4.12 s (mean -42 dB, the Mac's microphone); first and last frames differ; a photo right after the recording saves |
| `cam26`, iPhone17,3 26.6.2 | VIDEO tab appears; timer counts; IMG_0003.MOV: H.264 1280x720 130 frames 4.29 s, no audio track (the iPhone 26.x guest's Camera session has no microphone input); a photo right after saves |

No Camera, cameracaptured or assetsd crash reports on either. Not done: the
movie is landscape with no rotation metadata, like the photos; pause/resume,
slo-mo, time-lapse and cinematic modes; `-startRecordingMovieWithSettings:`
(the moment-capture movie path), which Camera.app did not call here.

## Session registration during teardown (2026-10-29)

AVFoundation calls the virtual-camera `isRunning` getter while removing inputs
in `AVCaptureSession dealloc`. Registering that dying session in the weak table
aborts in `objc_storeWeak` → `weak_register_no_lock`.

Keep tracking in the getter: some clients skip `startRunning` when it returns
`YES`. (Superseded on 2026-12-30: session tracking and timer arming moved to
`-startRunning` / `-addInput:` while keeping `-isRunning` read-only and safe
during `-dealloc`; see
[below](#videosettings-dimensions-and-sessionpreview-lifecycle-2026-12-30).)
`cfx_load_live_session` uses `objc_storeWeakOrNil` and an ARC weak load to
skip dying sessions and hold live ones through insertion. Its argument remains
`__unsafe_unretained` so entry does not retain an object already in deallocation.

Reproduce with `make -C VPhoneGuestComponents build-camfix-session-reproducer`.
Install `.build/siblings/camera-session-reproducer/SessionProbe.ipa` and run
`org.example.vphone.SessionProbe`. It creates and releases 100 camera sessions,
observing `running` on alternate cycles, without starting capture.

On iOS 27.0.1 (24A446), the stock 2.13.4 camera libraries abort; changing only
libcamfix completes all 100 cycles. Camera.app also saved photos and an 8.32 s
1280×720 H.264 movie with 251 distinct decoded frames, then reopened and saved
another photo without a crash report. These checks cover one firmware pairing.
The VPhone Debug build and bundle admission passed with Xcode 27.2.

`make -C VPhoneGuestComponents test-camfix-session-reference` checks nil, live
and deallocating sessions, plus release after weak-table insertion. CI runs it
with the other guest-component tests.

## Data-output timestamps on the host clock (2026-12-25)

An app that writes its own movie takes video from `AVCaptureVideoDataOutput`
and sound from `AVCaptureAudioDataOutput`, and compares the timestamps of the
two. The microphone's samples carry the host time clock, as on a device.
`libcamfix` stamped the video frames on a timeline that began at zero, so they
were behind the sound by the guest's uptime at the first frame. A recorder that
finishes only when the video has reached the last audio sample never finished:
at the stop, the last video frame was at 57.21 s and the last audio sample at
4197.86 s, and no finish callback came.

`vcc_timing_init_host_clock` keeps the timestamps given to
`vcc_timing_advance` instead of subtracting the first one. The frames
`cfx_build_oriented_cmsb` hands to data-output delegates use it with a timing
state of their own per camera. `cfx_build_cmsb` keeps the zero-based timeline:
its timestamps are the Mac's epoch, not the guest's uptime.

Validation on an iPhone Duo guest with iOS 27.2 and bundle 3.3.2, the host
streaming a source: in a third-party recorder of this kind the finish callback
came 21 ms and 51 ms after the stop in two recordings, without an error; a
saved movie has 6.80 s of video and 6.65 s of sound and decodes completely.
Camera.app's preview, photo and movie (72.69 s of video, 72.64 s of sound) still
work. Not covered: Live Photo and iOS 26.

`make -C VPhoneGuestComponents test-vcam-dataplane` checks that the first
timestamp is the host clock's and that later ones follow it and only increase.

## The clock check and the property overrides (2026-12-25)

### The clock check

`captureSession_buildGraphWithConfiguration` asks each camera pipeline whether it
`requiresMasterClock`, collects the answers, and ends with `-12783` when one says
yes while the session has no master clock. A virtual camera has no clock
hardware. `libvcamcaptured.dylib` took the check out in two ways, and neither did
what it was meant to:

- it looked for `-[FigCaptureCameraSourcePipeline requiresMasterClock]` in
  CMCapture's symbol table. The method is direct and the shared cache in the
  guest has no name for it, so this step was skipped;
- it rewrote every `mov w20, #-12783` and `mov w8, #-12783` in CMCapture to zero.
  `-12783` is CMCapture's common "bad parameter". On each image below that is 15
  words in 14 functions and 20 words in 17 functions, and one of the 35 is in the
  graph function. Two functions the comment named,
  `_cs_addObjectToStreamsAttributes` and `initWithCaptureStream:…`, have none of
  them. The others lost the error they report to their callers.

The hook now decodes CMCapture's `__text` for the check itself
(`VPhoneGuestComponents/VCamCaptured/Graph/VCamGraphScan.c`): a loop that ORs the
answer of a call into a register, then `tbz` on bit 0 of that register over a
`mov w<n>, #-12783`, where the called function returns whether something it
counted is not zero. The branch becomes an unconditional one to the same target.
Exactly one site may fit; none or several leave CMCapture as it is, and
`vcamcaptured.log` says `clock check: MISSING` with the reason. On success it has
the unslid addresses of the branch and of the method.

| CMCapture of | Branch | Before | After | `requiresMasterClock`, by the cache's symbols |
| --- | --- | --- | --- | --- |
| iPhone17,3 26.6.2 | `0x1ae978dac` | `tbz w21, #0` | `b` | yes |
| iPhone17,3 27.2 | `0x1b05f9f18` | `tbz w21, #0` | `b` | yes |
| iPhone Duo 27.2 | `0x1b0427168` | `tbz w21, #0` | `b` | yes |
| iPhone Duo 27.3.1 | `0x1b0427144` | `tbz w21, #0` | `b` | yes |
| iPad 27.3.1 | `0x1b0dcbee8` | `tbz w21, #0` | `b` | yes |

`make -C VPhoneGuestComponents test-vcam-graph` runs the scan over synthetic code
in that shape, over functions that return the same error elsewhere, and over
truncated and ambiguous code. With files as arguments it reads a real `__text`.

### The property overrides

The synthetic device and stream have no hardware object, so CMCapture's own
property methods would follow a null pointer. The hook overrides them.
`-[BWFigCaptureStream _copyProperty:requireSupported:error:]` is a direct method
on 26.6.2, 27.2 and 27.3.1: callers branch to it, a subclass cannot replace it,
and the override had no effect. It is not needed there. Its only callers are the
four public property methods (`copyProperty:error:`, `getProperty:error:` and
their `IfSupported` forms), and each of those is overridden, so the direct method
is not reached with a synthetic stream. On a release where it is an ordinary
method the override stays.

An override is now added only where the superclass has the method, with the types
it has there. A name that is absent is logged as nothing to override. A method
with other types is logged as MISSING, and the synthetic class is not made,
because CMCapture would misread its answers. `getProperty:error:` and
`getPropertyIfSupported:error:` return objects in CMCapture; the overrides
returned an `int` and now return `nil`. The device also overrides
`getPropertyIfSupported:error:`, which it had not. `make test-vcam-overrides`
covers each case.

### In a running guest

iPhone17,3 with iOS 27.3.1 on cloudOS 27.2, the host streaming a test pattern to
both sides:

- `vcamcaptured.log`: `clock check: branch 0x1b0dcbee8 after requiresMasterClock
  0x1b134fc00: always taken`;
- Camera.app: preview, a photo with each side, the switch between the sides, and
  a movie of 8.29 s (H.264, 30 fps) with 8.25 s of sound;
- an app with `AVCaptureVideoDataOutput`: back, front and back again for 6 s
  each, 180 or 181 frames at 30.0 fps, timestamps only increasing;
- `cameracaptured` kept its process and left no crash report.

These sessions never made the synthetic device or stream, so the overrides above
are covered by their test alone. Not run in a guest: 26.6.2 and 27.2.

## Video zoom across capture paths (2026-12-26)

The synthetic camera exposed `videoZoomFactor`, min/max and ramp APIs, but
`libcamfix` ignored them when serving frames: changing zoom moved the
Camera.app indicator while preview, photos, movie recordings and
`AVCaptureVideoDataOutput` stayed unzoomed.

`CamFix/Device/CamFixZoom.m` keeps a logical zoom per virtual camera in the
advertised 0.5x...25x range. It hooks `AVCaptureFigVideoDevice`'s
`videoZoomFactor`, `minAvailableVideoZoomFactor`, `maxAvailableVideoZoomFactor`,
`setVideoZoomFactor:`, `_setVideoZoomFactor:`,
`rampToVideoZoomFactor:withRate:`, the private
`_rampToVideoZoomFactor:withRate:duration:rampType:rampTuning:`,
`cancelVideoZoomRamp` and `isRampingVideoZoom`. The original object keeps its
1x...24x internal zoom. A public or private ramp runs on the main queue at
60 Hz with an ease-in-out curve and is bounded to 60 seconds; a newer set,
ramp, cancel or reset bumps the per-camera generation so queued ticks do
nothing. The private ramp hook is installed only when its method signature
matches `v @ : d f d i i`; invalid public ramp arguments take the original
AVFoundation path so its exceptions are preserved. Non-virtual devices pass
through every hook unchanged. `cfx_zoom_note_device`, called from the
`_setActiveFormat:resetZoomAndFrameRates:` hook, cancels an active ramp and
reads the reset zoom back from the device.

`cfx_frame_plan` adds the zoom to the crop plan: above 1x it takes a centre
crop scaled back to the output size; below 1x it renders the whole frame
scaled down inside a black canvas of the normal output size. Rotated or
mirrored connections are handled by the same shape. Preview, photo CGImage
and IOSurface builders take the device zoom through `cfx_build_cgimage_from_shm`
and `cfx_build_iosurface_from_shm`; `AVCaptureVideoDataOutput` frames use the
connection's zoom override times the device zoom. Movie recording keeps the
SHM frame's even dimensions, converts the zoomed frame to `VCC_FMT_420V` and
writes H.264 through `AVAssetWriter`, including zoom-out below 1x. The shape
log no longer includes the continuously changing zoom value, so it is written
once per output shape rather than every tick of a ramp.

Validation on iPhone17,3 with iOS 27.3 (24C69), bundle 3.4.0-local:

- host tests: `make -C VPhoneGuestComponents test-camfix-zoom` covers 0.5x...25x
  clamping, independent cameras, public/private ramp progression, cancellation,
  `cfx_zoom_note_device` cancelling a ramped reset, invalid-rate fallback and
  non-vcam passthrough (56 checks); `test-camfix-geometry` passes 1191 checks
  and `test-vcam-graph` passes 548.
- CameraProbe (sandboxed third-party AVFoundation app): two virtual cameras,
  1280x720 BGRA at 30 fps, photo, zoomed movie at 0.5x (letterboxed) and 2x
  (centre crop, H.264 1280x720 + AAC) both finish without error, and the
  public 2x-to-4x ramp reaches 4x in two seconds.
- Camera.app: zoom indicator, preview, photo and movie followed the requested
  zoom in the earlier guest runs; with the signature guard added, the iOS 27.3
  private ramp selector is accepted and its hook installs (no `unexpected
  types` log).

Tests: `make -C VPhoneGuestComponents test-camfix-zoom`. CI runs it with the
other guest-component host tests.

## Dual Capture PiP and movies (2026-12-28)

Camera Dual Capture needs two cameras in one session, a visible front PiP,
and a saved movie that contains that PiP. The virtual cameras already
publish Back and Front, but every format answered
`isMultiCamSupported=false`, so `AVCaptureMultiCamSession` refused them.
`VCamSourceBacking.m` now publishes
`kFigCaptureSourceFormatKey_MultiCamSupported`. Data-output delivery and
the preview pump take the camera of each connection instead of the
session's first camera.

The capture graph still never runs, so Camera never sees
`AVCaptureSessionDidStartRunningNotification` or
`AVCaptureVideoPreviewLayerDidStartRunningNotification`. libcamfix posts
those after a vcam session starts and after a preview layer first paints.
Dual Capture then leaves the PiP at alpha 0 until the front PiP layer
posts start again after the graph change; the graph-config hook posts
that.

Camera skips sending PiP metrics when the computed size equals its
default. libcamfix builds `CAMMultiCamPIPMetrics` from the live PiP view
on the main thread, using a portrait canvas of the virtual camera's short
and long sides and CameraUI's `ChromeVideoResolution` (0 HD, 1 720p, 2
4K, 3 2.8K). The initializer is called only when
`method_getTypeEncoding` still matches a `CMTime`, `CGRect`, two
`CGFloat`s, a `CGColorRef` and an `NSInteger`. Cached metrics, the
preview controller and the capture engine sit behind one lock; the
controller and engine are weak. The movie recorder reads the cached
metrics, puts them back on the engine, and does not hop to the main
thread. The compositing-data initializer is called only when its
arguments are objects or `CMSampleBuffer` pointers.

Dual Capture recording uses Camera's client compositing delegate. A
portrait frame is rotated into a landscape buffer with
`vImageRotate90_Planar8` and `vImageRotate90_Planar16U`, composited, then
rotated back only when the input was portrait. A landscape connection
keeps its 1280x720 movie.

Private CameraUI names this path uses:
`CAMPreviewViewController`, `CAMMultiCamPIPMetrics`,
`CAMPIPVideoPreviewView`, `CAMCaptureEngine`, `CUCaptureController`,
`frontPIPVideoPreviewView`, `frontPIPVideoPreviewLayer`,
`setMultiCamPictureInPictureMetrics:`,
`ensureMultiCamPictureInPictureCompositingResources`,
`didChangeToGraphConfiguration:animated:`.

## `videoSettings` dimensions and session/preview lifecycle (2026-12-30)

[Issue #1191](https://github.com/Lakr233/vphone-cli/issues/1191) reported that a
third-party portrait verification flow (`BDTuringPortraitLiveViewController`)
stayed on "Preparing camera" with a black preview while its
`AVCaptureVideoDataOutput` delegate received continuous `404×720` BGRA buffers
even though `output.videoSettings` requested `720×1280` BGRA.

Inspection of `AVFCapture` and `libcamfix` identified four gaps:

1. **Delivered frame size (`CamFix/Session/CamFixVideoDelivery.m`, `CamFix/Frame/CamFixFrameGeometry.{h,c}`)**:
   On iOS 16+, `-[AVCaptureVideoDataOutput _updateVideoSettingsForConnection:connectionBeingAdded:]`
   populates `output.videoSettings` with `kCVPixelBufferWidthKey` and
   `kCVPixelBufferHeightKey` already oriented for the output's connection
   (`720×1280` for a portrait `90°` connection on the `1280×720` virtual camera).
   `CamFixVideoDelivery.m` previously ignored `videoSettings` dimensions and only
   mapped six dimension-named presets, passing `0×0` to `cfx_frame_plan` for
   `AVCaptureSessionPresetHigh`, `Medium`, `Low`, `Photo` and `InputPriority`.
   At `angle=90`, `cfx_frame_plan(1280, 720, 0, 0, 90, 1.0)` cropped the upright
   `1280×720` SHM frame to `404×720` and delivered it unscaled.
   `cfx_resolve_target_size` now resolves the unrotated target dimensions in
   order: `output.videoSettings` (unrotated when `angle` is `90`/`270`),
   `sessionPreset` (including `Medium` `480×360` and `Low` `192×144`), then the
   connected device's `activeFormat.formatDescription` dimensions, so both
   delivered sample buffers and `recommendedVideoSettingsForAssetWriterWithOutputFileType:`
   produce `720×1280`. `cfx_deliver_video_frames_once` now also checks
   `connection.active`, gates delivery on a started session, and honors
   `alwaysDiscardsLateVideoFrames` per connection so slow ML delegates do not
   accumulate unbounded IOSurfaces. `cfx_iosurface_copy` adds
   `kCVPixelBufferMetalCompatibilityKey`, `kCVPixelBufferCGImageCompatibilityKey`,
   and `kCVPixelBufferCGBitmapContextCompatibilityKey`.
2. **Client-driven `AVCaptureSession` running state, KVO, and notifications (`CamFix/Session/CamFixSessionGuards.m`)**:
   `cfx_session_isRunning_hook` previously returned `YES` as soon as a vcam input
   was added, before `-startRunning` was called. Apple's
   `-[AVCaptureSession startRunning]` checks `[self isRunning]` before calling
   `-_setRunning:YES`, so clients checking `if (!session.isRunning)` skipped
   `-startRunning`, KVO for `@"running"` never fired, and
   `AVCaptureSessionDidStartRunningNotification` was either never posted or
   posted prematurely during `addInput:` before observers were registered.
   `isRunning` is now a pure read-only getter that returns `NO` until
   `-startRunning` (or `-_setRunning:YES`) runs, and `-startRunning` /
   `-stopRunning` (plus `-addInput:` / `-addInputWithNoConnections:` on a session
   started while empty) drive KVO `@"running"` and
   `AVCaptureSessionDidStartRunningNotification` /
   `AVCaptureSessionDidStopRunningNotification` while still bypassing the 9 s
   `_buildAndRunGraph:skipWait:` wait and preserving
   `beginConfiguration`/`commitConfiguration` exception checks.
3. **`AVCaptureSession` clocks and `AVCaptureInputPort` metadata (`CamFix/Session/CamFixSessionGuards.m`)**:
   When the real getters return `NULL` on a running vcam session/port,
   `synchronizationClock`, `masterClock`, and `AVCaptureInputPort.clock` return
   `CMClockGetHostTimeClock()`, `AVCaptureInputPort.formatDescription` falls back
   to the vcam device's `activeFormat.formatDescription`, and
   `AVCaptureInputPortFormatDescriptionDidChangeNotification` is posted on start.
4. **`AVCaptureVideoPreviewLayer` pre-input adoption, `-isPreviewing`, and `videoGravity` (`CamFix/Preview/CamFixPreviewLayers.m`)**:
   Preview layers attached before `addInput:` or via `setSessionWithNoConnection:`
   are now tracked immediately instead of waiting for the window scan (whose
   initial delay also dropped from 2 s to 100 ms). `isPreviewing` is hooked and
   transitions `NO -> YES` with KVO `@"previewing"` on the first painted frame
   (and back to `NO` on `stopRunning` or session change), and `contentsGravity`
   now follows `layer.videoGravity`.

Tests: `make -C VPhoneGuestComponents test-camfix-geometry test-camfix-session-lifecycle`
(plus `test-camfix-session-reference`, `test-camfix-zoom`, and the `test-vcam-*`
host suites). CI runs all of them.

### Live guest verification (2026-12-30)

Verified on an Apple Silicon Mac (`Apple M5 Pro`, macOS `27.3.1`, Build `26C91`)
using an isolated APFS copy-on-write clone of an `iPad16,1` guest running
iPadOS `27.0.1 (24A446)` on cloudOS `26.4 (23E5207q)`, fed with a `1280×720`
BGRA test pattern in `/var/mobile/Media/SimulatedCamera/vphone-vcam-frame*.shm`.
A sandboxed third-party probe app attached `AVCaptureVideoPreviewLayer`
(`AVLayerVideoGravityResizeAspect`) before `[session addInput:]` on the front
virtual camera (`vphone:vcam:1`), requested portrait `720×1280` BGRA via
`AVCaptureVideoDataOutput.videoSettings` with `videoRotationAngle = 90`, and
observed KVO/notifications before and after hot-updating `/usr/lib/libcamfix.dylib`
via `environment.install`:

| Observation | Before (stock `libcamfix.dylib`) | After (this fix) |
| --- | --- | --- |
| `session.isRunning` after `addInput:`, before `startRunning` | `1` (premature) | `0` |
| `[session startRunning]` elapsed time | `0.03 ms` | `2.98 ms` (no 9 s `_buildAndRunGraph:` stall) |
| `kvoRunningTrueCount` / `didStartNotifCount` | `0` / `1` | `1` / `1` |
| `port.formatDescription != NULL` / `formatDescNotifCount` | `0` / `0` | `1` / `1` |
| `session.synchronizationClock != NULL` / `port.clock != NULL` | `1` / `1` | `1` / `1` |
| Delivered `CVPixelBuffer` (`videoSettings` `720×1280`, `angle=90`) | `404×720` BGRA | `720×1280` BGRA (`IOSurface` backed, host-clock PTS) |
| Delivered `CVPixelBuffer` (`AVCaptureSessionPresetHigh` only, `angle=90`) | `404×720` BGRA | `720×1280` BGRA |
| `previewLayer.isPreviewing` / `kvoPreviewingTrueCount` | `0` / `0` | `1` / `1` |
| `previewLayer.contentsGravity` (for `ResizeAspect`) | `resizeAspectFill` | `resizeAspect` |
| `stopRunning` -> `isRunning` / `didStopNotifCount` / `isPreviewing` / `framesAfterStop` | `0` / `0` / `0` / `0` | `0` / `1` / `0` / `0` |

Regression checks on the same guest after installing the updated `libcamfix.dylib`:
- `SessionProbe.ipa`: `Completed 100 configured-session release cycles.` with 0 crashes.
- Live camera switch on a running session (`removeInput:front` → 150 ms pause while
  the 30 Hz pump logs `preview pump suspended (idle)` → `addInput:back`):
  `isRunning` stayed `1` with 0 spurious start/stop notifications, the pump
  re-armed (`preview pump armed (30 Hz)`), and both `AVCaptureVideoDataOutput`
  (`720×1280` BGRA) and `AVCaptureVideoPreviewLayer` switched from Front (blue
  `20,80,245`) to Back (red `240,20,20`).
- `removeInput:` before `stopRunning` followed by session reuse: `stopRunning`
  cleared `isRunning` to `0`, posted 1 `AVCaptureSessionDidStopRunningNotification`,
  reset `isPreviewing` to `0`, kept `isRunning == 0` when re-adding an input, and
  cleanly restarted on the subsequent `startRunning`.
- Dual Capture (`AVCaptureMultiCamSession` with Back + Front inputs, two
  `AVCaptureVideoPreviewLayer`s, and two `AVCaptureVideoDataOutput`s):
  `isMultiCamSupported == 1`, `startRunning` posted 1 session start notification
  and `posted preview start ... multi=1` for both layers, both preview layers
  reached `isPreviewing == 1`, and both outputs streamed concurrently (Back red
  `240,20,20`, Front blue `20,80,245`).
- `com.apple.camera` (`Camera.app`): rendered the live Back (red) preview, saved
  a Back photo (`DCIM/100APPLE/IMG_0002.JPG`, `59,010` bytes), flipped Back→Front
  live (`FlipButton` `后置`→`前置`, viewfinder switched to blue), saved a Front
  photo (`IMG_0003.JPG`, `49,001` bytes), switched to Video mode and recorded a
  ~3.5 s clip (`IMG_0004.MOV`, `18,415` bytes), with 0 new crash reports.
