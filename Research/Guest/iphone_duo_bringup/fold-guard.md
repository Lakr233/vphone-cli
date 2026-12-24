[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Fold guard and CoreDevice capabilities

## SpringBoard fold-guard (2026-10-25)

The crash the product token caused is root-caused and now guarded. With
the Duo token and one panel, SpringBoard aborts during its **first Core
Animation transaction commit**: the Duo branches build a secure status
indicator for the camera, and
`-[CASecureIndicatorLayer _copyRenderLayer:layerFlags:commitFlags:]`
raises `CASecureIndicatorLayerInvalidName` — reason "Invalid indicator
name Camera" — twice per boot (main-thread NSException → SIGABRT →
launchd's "critical process crashes" device-recovery; measured twice on
duotest-m5, iOS 27.1 24A94425; the reports live in the guest's osanalytics
`DiagnosticReports`, which `logs.crashes` does not scan). The guard is
`libvphonefoldguard.dylib` (`system-springboard-cfw-fold_guard`, foldable
guests only, iOS 27+): SystemHook loads it into SpringBoard only, and it
method-swizzles that one QuartzCore method with an `@try`/`@catch` that
logs (first five exceptions, to
`/var/mobile/Library/Caches/vphone-foldguard.log`) and returns nil so the
commit proceeds without the camera indicator. Measured: a boot that
crash-looped twice before reaches the home screen and stays up — the guard
log shows the install line and exactly the two swallowed exceptions. The
camera status dot is the casualty; a finer fix would register whatever
indicator the Duo branches look up.

With the token now survivable, the screen question was measured directly
(2026-10-25): under the full Duo identity (product token + guard), a
`display.posture {"position":"book","duration":3}` sweep publishes 100°
with the provider running — and the screen does not change. Screenshots
before and after the sweep are the same full-bleed layout: no letterbox,
no band, no split, no seam; the files differ only by JPEG noise
(clock/battery pixels). This matches Apple's own model — the simulator's
device type satisfies SpringBoard's fold gates with **two registered
displays**, and the guest's fold layout belongs to display topology, not
to the product token. So on a single-display vphone guest the token gives
identity and sensor data but never pixels; the visual fold waits on a
second display region in the device tree. The equivalent of Apple's
three-state simulator chrome for our guest is the fold control in our own
viewer, in two halves that landed 2026-10-25:

- The **Motion Sensors › Fold Posture** panel
  (`UI/UserInterface/Panels/Fold/`, capability `device_pose`) — a segmented
  Closed / Book / Open picker with a sweep duration, sending
  `display.posture`'s `position` and showing the reply's angle, hinge state
  and provider status, with the single-display limitation stated in the
  panel itself.
- The **window's own fold chrome** (`VPhoneDisplayContainerView`): a
  successful posture publishes the settled angle on
  `VPhoneGuestControl.foldAngle`, and the display container renders the
  spine swallowing the screen. The guest's pixels are never scaled (a
  host-side squeeze read as a squashed wallpaper, not a fold — measured,
  then dropped); instead an opaque spine band grows from the center by
  exactly the fraction a hinge at θ hides from the viewer,
  1 − cos((180−θ)/2), animated over the guest's own sweep duration. 180°
  leaves the panel untouched, ~100° covers the middle ~23% with the two
  halves at native scale, 0° closes the band over everything. This is the
  host-side visualization Apple's simulator window gives; the guest's
  pixels are unchanged, and touches keep mapping through the band to the
  untouched panel underneath.
- **The real panel follows at the next start** (2026-10-25, measured): the
  host refuses runtime display resizing on this stack —
  `VZGraphicsDisplay.reconfigure` answers VZErrorDomain 2
  ("显示器此时不支持重新配置") windowed and headless, and the view-driven
  path (`automaticallyReconfiguresDisplay` + panel/view resize) is inert;
  NSWindow has no public live-resize trigger to drive it either. But the
  boot-time size is fully real: the window process persists the fold's
  position beside config.plist (`display-posture.plist`, written on a
  successful posture), and `VPhoneBootCommand.resolveOptions()` sizes the
  display from it on a Duo — closed keeps the outer panel (1398×2034, the
  machine's own), open and book relaunch on the inner one (2034×2853,
  `VPhoneGuestDevice.iPhone19_4InnerScreen`). Measured both ways: with the
  file saying `open` the guest screenshot is 2034×2853 (SpringBoard laid
  out for the inner panel); without it, 1398×2034. One posture change
  costs a restart — that is the price of a real screen-size change on
  this host, until a dual-display topology lands.

### The validation, reversed (2026-10-25, foldguard v2)

The raise was taken apart in the guest's own lowered cache (duotest-m5
stopped, Disk.img attached read-only, the X1 cache at
`System/Cryptexes/OS/System/Library/Caches/com.apple.dyld`). Reveal
procedure: the ips's `imageOffset` for the raising frame is an offset from
the image's TEXT base, and the base comes from the cache header's
image-text table (this cache: entries at header+0x2cb68, stride 32 —
uuid[16], textAddress, textSize, pathOffset — a layout the 40-byte
`dyld_cache_image_text_info` guess does not match; QuartzCore's TEXT is at
0x18434a000, so the raise sits at 0x1844ce3e0 = `_copyRenderLayer` at
0x1844ce298 + the reported +328). Read from there:

- `_copyRenderLayer` reads the layer's `privacyIndicatorType`, passes it to
  a validator at QuartzCore+0x185168, and raises
  `CASecureIndicatorLayerInvalidName` only when the validator answers −1.
  The exception name and format live in a CFSTR block reached through the
  0x1e9212000 data region, which is why no ADRP in the text subcaches
  references the raw cstrings.
- The validator first consults a runtime-registered collection (a global at
  0x1e8f2a000+0x1c8) and only falls back to a static known-list when that
  is nil — iOS 27's msgSend goes through per-selector trampolines in
  `libobjcMsgSend.dylib`, so the two calls in the fast path are selectors,
  not C functions.
- The class's own surface names the real check: `validPositions` and
  `validPositionsForDisplay:` (plus the `validDynamicPositions` variants).
  Verified live on macOS 27.0.1 against the same class: the
  `privacyIndicatorType` setter accepts any string, and the positions
  methods answer **rect arrays the window server registered per display** —
  on this Mac `Camera` and `Microphone` answer two slots (~21.35 × 31.3 pt)
  and `FaceID`, `ScreenRecording` and everything else answer none. A type
  with zero registered slots is exactly an "invalid indicator name".
- The static name table sits in the same cstring block as the raise
  strings: `Microphone`, `MicrophoneAccessibility`, `Camera` — **"Camera"
  is statically valid**. The rejection can only come from the runtime
  registry path. The server-side counterpart (`CAWindowServerDisplay`, 297
  methods in backboardd) carries `supportsSecureIndicators`,
  `setSecureIndicatorsEnabled:`, `setPrivacyIndicatorSurface:atPosition:`
  and `flushSecureIndicators:` — the registration surface a real Duo panel
  exercises; the registry pointer the validator reads has no writer in
  QuartzCore's text (it is initialized at load), so it is populated from
  the window server, not by client code.

Two live experiments on the guest (foldguard v2/v2.1, then reverted)
closed the case:

- **The position selectors are never consulted.** Hooking
  `validPositions`/`validPositionsForDisplay:` with a synthesized-slot
  fallback logged nothing — the validator does not ask the layer.
- **The runtime registry is empty, not name-specific.** Swizzling
  `privacyIndicatorType` showed SpringBoard asks with real names, and
  aliasing `Camera` → `Microphone` (both statically valid) still raised —
  as "Invalid indicator name Microphone". Every name is invalid because
  the virtual display registered no secure-indicator slots at all; the
  class dump (iOS adds only `remainingTimeAsSteadyForDisplay:` /
  `remainingTimeToSteadyForDisplay:` to the macOS surface) confirms there
  is no client-side registration API to call.

So the finer fix is server-side — backboardd must register indicator
slots for the virtual display, the same missing display-topology family
as the fold layout — and foldguard stays at the lean catch: install, log
the two swallowed exceptions, answer nil. The camera indicator is the
known casualty, now with the complete explanation of why no client-side
repair can bring it back.

## The CoreDevice capability chain, answered by a stand-in (2026-10-25)

Reversing the shipped pieces named the whole route DeviceHub's hinge angle
takes, and where a single-display guest can enter it:

- The host asks through CoreDevice's `DeviceMotionManager`
  (`supportsHingeAngle`, `monitorHingeAngle(config:)` →
  `AsyncThrowingStream<[DeviceHingeAngleSnapshot]>`), the capability family
  `MonitorMotion` (queues `com.apple.dt.coredevice.HingeAngleQueue` etc.).
- The device side is the DDI's `dtdeviceinfod`: its `HingeAngleManager` /
  `DeviceMotionStateManager` / `SpatialOrientationManager` wrap CoreMotion's
  `CMAngleManager` through a bridge class defined in the daemon
  (`CMAngleManager_Bridge`: `+isAvailable`, `+minAngleDegrees`,
  `+maxAngleDegrees`, `-angleUpdateInterval`, `-isAngleActive`,
  `startAngleUpdatesToQueue:handler:`, `stopAngleUpdates`), resolving the
  class with `NSClassFromString`. `+isAvailable` is the gate, and CoreMotion
  answers it from the product-id capability bits — the same bits the
  foldable token would set, and the token cannot be written on a
  single-display guest (see above).
- Verified against macOS 27.0.1's CoreMotion: `CMAngleManager`'s full
  interface is `+isAvailable`, `+minAngleDegrees`, `+maxAngleDegrees`,
  `-angleUpdateInterval`, `-isAngleActive`, `-setAngleUpdateInterval:`,
  `-setAngleHandler:interval:`, `-startAngleUpdatesToQueue:handler:`,
  `-stopAngleUpdates`.

Opening the gate alone (v4) crash-looped dtdeviceinfod eight times over one
DeviceHub connect: with `+isAvailable` answering YES, the bridge started the
REAL manager, whose MotionThread asserts when its own product-id capability
bits contradict the answer (`dtdeviceinfod` SIGABRT on
`com.apple.CoreMotion.MotionThread`, 2026-10-25-000506…000600). So
`libdevicehubfix` (v5, `VPCMAngleManager.m` in `DeviceHubFix/`) now takes over
the manager's whole ObjC surface in dtdeviceinfod: `isAvailable` follows the
provider's liveness (the same test vphoned's readback uses, re-checked every
call, falling back to Apple's answer when the provider is down), the angle
range answers the virtual hinge's 0–180, and the update methods never touch
CoreMotion — they deliver samples read from the provider's newest published
sample (`VPhoneHingeLatest`, written beside every HID dispatch in
`com.apple.backboardd/mobile` without a per-tick disk sync), wrapped in a
runtime-registered object exposing the fields the bridge maps into
`DeviceHingeAngleSnapshot` (`angleDegrees`, `mechanicalAngleDegrees`,
`velocityDegreesPerSeconds`, both spellings of the validity flags, `state`,
`eventPhase`, `timestamp`). `CMAngleData` does not register as an ObjC class
on iOS 27.1 (measured; the sample object subclasses NSObject), and the
bridge's queue argument is an **NSOperationQueue**, not a dispatch queue —
v5's first build called `dispatch_async` on it and died inside libdispatch's
vtable dispatch with `EXC_ARM_PAC_FAIL` (dtdeviceinfod-2026-10-25-002844…,
nine crashes); the delivery now branches on the queue's kind. The provider
liveness test behind `isAvailable` has two traps, both measured: the status
heartbeat only runs while samples flow, so freshness cannot be part of the
test, and dtdeviceinfod (mobile) cannot signal backboardd (root), so
`kill(pid, 0)` answers EPERM for a live process — EPERM counts as alive
(v6; with the plain `== 0` test the capability answered
`hingeAngle: false` on every DeviceHub poll). After v6, a full DeviceHub
connect left no new crash reports and `QueryMotionCapabilities` answered
`hingeAngle: true` on every poll (59/59 over a minute), with
`xcrun devicectl device info details` also clean.

Two things this chain deliberately does not do:

- **No fold picker, and no device hinge UI at all.** The three-state fold
  control in the DeviceHub window is the *simulator* viewer's chrome (the
  device in the user's screenshot was "iPhone Duo — Simulator"), driven
  host-side through CoreSimulator. Checked directly in Xcode 27's shipped
  binaries: **DeviceKit — the UI framework DeviceHub renders from — contains
  zero hinge/fold strings**; CoreDevice carries only the API and one error
  message ("Hinge angle monitoring is not available on this device.");
  CoreDeviceUtilities carries the wire types
  (`StreamHingeAngleActionDeclaration`, `DeviceHingeAngleSnapshot`,
  `com.apple.coredevice.action.streamhingeangle`). So no connected device —
  real or virtual — gets a hinge readout or fold control in that window; the
  stream is for API clients (`DeviceMotionManager.monitorHingeAngle`, whose
  symbols live in CoreDevice). Note that on Apple's own Duo simulator the
  three states change the *simulator window's* fold chrome, not the guest
  screen's content — the equivalent for a vphone guest is fold chrome in our
  own viewer driven by `display.posture`.
- **No on-screen fold layout.** `display.posture`'s SpringBoardServices pose
  override lands, and since the fold-guard the foldable product-id boots —
  but a measured book sweep under the full Duo identity leaves the pixels
  unchanged (same full-bleed layout, no letterbox or split; see the
  fold-guard section): the fold layout belongs to display topology — the
  second panel Apple's simulator registers — not to the token. The hinge
  data (CoreMotion, CoreDevice, any app using CMAngleManager) is what
  works today.
