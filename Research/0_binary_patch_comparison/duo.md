[Patch comparison](../0_binary_patch_comparison.md)

# iPhone Duo

## Foldable VM sub-type (2026-10-23)

`preboot-cfw-devicetree_foldable_vm_subtype`
(guest system set, Preboot device-tree repair, on in `standard`, blocked in
`tvos` and `tvos-4k`, not applicable to boards without an entry; verb
`cfw patch-dt-foldable-vm-subtype`) rewrites the installed tree's root
`target-sub-type` from `V68AP` to Apple's `V68VM2025` during `cfw install`
and `cfw update-environment`, never during restore. SpringBoardFoundation
then takes its VM path for the fold pose (restore at launch, persist after
transitions). vphoned's new `display.posture` drives the pose through the
test-automation override (`com.apple.springboard.testautomation` added to
`VPhoneDaemon.entitlements`). See [Duo bring-up](../Guest/iphone_duo_bringup/hinge.md#fold-posture-2026-10-23).

## Foldable product identity and virtual hinge (2026-10-24)

the pose
override above reaches SpringBoard only; CoreMotion's angle manager — and
through it CoreDevice's `hingeAngle` capability and stream — reads a virtual
hinge HID service instead, which a single-display guest never had.
`preboot-exp-devicetree_foldable_product_id` (guest system set, Preboot
device-tree repair, off in every preset after live measurement, foldable
boards only; verb `cfw patch-dt-foldable-product-id`) replaces the installed
tree's `/product/product-id` with the foldable board's own 20-byte token,
taken from the donor `DeviceTree.v68ap.im4p` in the VM's FirmwareOriginals
(never a synthesized value). Measured on duotest-m5: with the Duo token and
one display SpringBoard crashed on its first CA commit — root-caused to a
`CASecureIndicatorLayerInvalidName` exception ("Invalid indicator name
Camera", the Duo camera-indicator lookup that one panel cannot satisfy) —
which `system-springboard-cfw-fold_guard` below now swallows; the token
stays off in every preset because the visual fold still needs the second
panel (Apple's Duo simulator registers two displays in its device type):
with the guard the guest boots under the Duo identity, the hinge chain
runs end to end, but a measured book sweep (100°) leaves the screen
pixels unchanged — no letterbox, split, or seam — so the patch remains
research-only until a dual-display guest exists.
`system-backboardd-cfw-hinge` (guest
system set, on in `standard`, foldable guests only) installs
`libvphonehinge.dylib`, which SystemHook loads into backboardd: it
publishes a `HIDVirtualEventService` with usage page `0xFF0C`, usage `0x21`
and reports angles built with HID.framework's
`IOHIDEventCreateHingeAngleEvent(allocator, timeStamp, angleDegrees,
mechanicalAngleDegrees, velocityDegreesPerSecond, options)` — the signature
verified against macOS 27.0.1's HID.framework by reading the created
event's own field description back, and checked in
`make test-hinge`. vphoned's `display.posture` follows Apple's sweep model
(suiatool's positions closed / book ~100° / open, per-direction duration,
continuous and fade profiles, instant swap), publishing the sweep beside the
pose override through the same preference-and-notification transport the
accelerometer uses; every dispatch also publishes the newest sample
(`VPhoneHingeLatest`) for the CMAngleManager stand-in in
`libdevicehubfix` (v6) that answers DeviceHub's hinge stream in
dtdeviceinfod — CoreMotion's own machinery is never started there, which
the gate-only v4 (MotionThread assert), v5's first build (`dispatch_async`
on the bridge's NSOperationQueue, `EXC_ARM_PAC_FAIL`) and v5's liveness
test (kill EPERM on root's backboardd read as dead, `hingeAngle: false`)
each crashed or closed the chain on. See
[Duo bring-up](../Guest/iphone_duo_bringup/hinge.md#virtual-hinge-2026-10-24).

## Duo panel nodes, product identity on, and CoreMotion's VM relay (2026-10-30)

measured against Apple's iPhone Duo simulator
(`Research/Guest/Evidence/duo-sim-baseline/BASELINE.md`), the dual-display
guest still reported one display to MobileGestalt, no CoreMotion pose
managers, and a 90° book angle from the test-automation override.
- `preboot-cfw-devicetree_foldable_displays` (new; guest system set,
  Preboot device-tree repair, on in `standard`, blocked in `tvos`, `tvos-4k`
  and `homepod-mini`, foldable guests only; verb
  `cfw patch-dt-foldable-displays`) copies the board tree's `/product`
  children that carry `surface-type` — `display0` (cover) and `display1`
  (inner) on V68AP — into the guest's `/product`, first and in board order,
  with `AAPL,phandle` renumbered above the tree's highest. libMobileGestalt
  reads them live from `IODeviceTree:/product`: `MGGetLogicalDeviceDisplayCount`
  counts the children with `surface-type` (1 → 2) and
  `DisplayExtendedProperties` takes each one's `surface-type`,
  `display-scale`, `display-rotation`, `display-corner-radius`,
  `chrome-identifier` and `framebuffer-identifier` (nil → two entries).
  QuartzCore gives the cover's hardware display its entry at construction;
  `libvphonefolddisplay` now gives the inner virtual display the entry with
  surface type 2 and a 460 ppi physical size (`kCAVirtualDisplayPhysical*`).
  The cover's radii stay Apple's tree value [5, 5, 59, 59]; the simulator's
  device type says [8, 8, 59, 59].
- `preboot-exp-devicetree_foldable_product_id` is renamed
  `preboot-cfw-devicetree_foldable_product_id` and is on in `standard`
  (`renamedPatches` migrates VM records). CoreMotion's
  `CLPlatformInfo::queryEmbeddedSystemHardware` matches the V68 token through
  `MGIsDeviceOfType`; without it the guest is a generic virtual device with
  zero motion capability bits, so `+[CMAngleManager isAvailable]`,
  `CMDeviceStateManager` and `CMMagicPoseManager` were NO and locationd
  started no `CLDeviceStateRelay`. The single-display crash loop that kept it
  off does not apply to the dual-display guest (measured on duobase-01:
  SpringBoard stable across boots, posture cycles and rotations).
- `system-backboardd-cfw-hinge`'s `libvphonehinge.dylib` no longer
  publishes its own `0xFF0C/0x21` angle service (CoreMotion drops its
  phase-0 events). It publishes the VM host controls locationd's relay
  subscribes to — primary usage `0xFF61/0x5B` — and dispatches
  vendor-defined events whose data is an `IOCFSerialize`d dictionary of at
  most 256 bytes: `{source: hinge-slider-control, type: range, value:
  <integer degrees>}` and `{source: orientation-picker-control, type: enum,
  value: portrait|landscape-left|landscape-right|faceup|facedown}`. The
  relay publishes `CoreMotion_DeviceStateRelay_Crane` (`0xFF0C/0x21`) and
  `_DeviceState` (`0xFF0C/0x22`), the services the simulator shows, and
  SpringBoard's `SBFDevicePoseProvider` reads the angle and magic pose
  through CoreMotion: book is 99.4° (simulator 100°), not the override's
  90°. Stationary values are re-sent every 5 s because the relay reseeds
  0°/portrait when locationd restarts. Checked in `make test-hinge`
  (serialization round trip, size, vendor event).
- vphoned's `display.posture` and `display.rotation` drive the host controls
  and skip the test-automation override when CoreMotion has the capability
  (`vp_core_motion_hinge`); opening from closed wakes the screen first,
  because the pose provider publishes a moving pose only on display frames.
  `libdevicehubfix`'s CMAngleManager stand-in steps aside when CoreMotion's
  own manager is available.

## Inner display point scale (2026-10-31, issue #784)

`system-springboard-cfw-fold_display`'s `libvphonefolddisplay` now has
backboardd send `-[CADisplay setDisplayProperties:]` with `pointScale` 3
for the inner virtual display as soon as the render server answers. A
virtual display is created at point scale 1 and only SpringBoard's adapter
answered 3, so a process outside SpringBoard (XCTest under WebDriverAgent,
vphoned) saw the inner panel at 1x or 2x. The server takes the scale only
from a caller with `com.apple.QuartzCore.displayable-context`: backboardd's
request took, SpringBoard's changed nothing. No patch was added or
changed; see `Research/Guest/iphone_duo_bringup.md`, "the inner display's
point scale, for every process".

## Inner display type (2026-11-02, PR #788 follow-up)

the same library
has backboardd clear the inner virtual display's type field (bits 10–12 of
the server display's flags, read from `-[CAWindowServerDisplay
displayType]`'s instructions) just before that point-scale publish, so
every process started later reads `CADisplay.displayType` 0, as the real
Duo's and the simulator's inner panel do. With type 3 (virtual),
FrontBoardServices built a not-always-connected identity in testmanagerd
and turned the mode by `nativeOrientation − currentOrientation`, so XCTest
(WebDriverAgent) captured the landscape inner display into a cut-off
landscape buffer. The render server's own Server keeps its type-3 setup.
No patch was added or changed; see `Research/Guest/iphone_duo_bringup.md`,
"the inner display's type, and XCTest's screenshot of it".

## Client-dispatched hinge values (2026-11-02, issue #784)

`system-backboardd-cfw-hinge`'s `libvphonehinge.dylib` now, on iPhone19,4
only, detours IOKit's exported `_io_hideventsystem_dispatch_event` in
backboardd from its constructor, with libmisfix's detour
(`MISFix/MISFixDetour.c`, built into the hinge). An event that is
DeviceHub's hinge slider (host-control vendor event `0xFF61/0x5B`, its
IOKit dictionary naming provider `com.apple.Virtualization.VirtualMachines`,
`hinge-slider-control`, `range`, value 0–180) never reaches the server,
which would refuse a client without
`com.apple.private.hid.client.event-dispatch`: the detour frees its buffer,
answers success, and the hinge dispatches the event unchanged on
the hinge's own host-control service, where locationd's relay and vphoned
follow it as they follow DeviceHub's. This is what WebDriverAgent's
`POST /wda/device/hingeAngle` sends, from a runner without the
entitlement. `MISFixDetour` also now refuses to relocate the PAuth_LR
prologues (`PACIASPPC`, `PACIBSPPC`, `PACNBIASPPC`, `PACNBIBSPPC`), which
sign with their own address; the X1-lowered cache a guest runs on a host
without PAuth_LR has the SP-only forms there. Checked in
`make test-hinge`; measured on sbdisplay-duo (27.1): WDA POST 120, 0 and
180 move `fold_angle` and WDA's CoreMotion reading to each, and DeviceHub's
own buttons still fold the guest. No firmware patch was added or changed;
see `Research/Guest/iphone_duo_bringup.md`, "WebDriverAgent's hinge POST".

## The hinge in locationd, and VirtualAudio on 27.2 (2026-11-05, issue #821)

`system-backboardd-cfw-hinge`'s `libvphonehinge.dylib` is now
also loaded by SystemHook into locationd, where, on iPhone19,4 and only
when the relay has 27.2's interpolator (`CMDeviceStateRelayManager`
answering `effectiveAngle` and `interpolator`, `CMAngleInterpolator`
answering `interpolateToAngle:duration:`), it replaces
`-[CMDeviceStateRelayManager _feedAngleUpdate:]`: a value equal to
`effectiveAngle`, which 27.2 skips ("Already at angle; skipping
interpolation"), goes to `interpolateToAngle:duration:0`, one event at
that angle; any other value takes the original. backboardd's stationary
resend drops from 5 s to 2 s. Together they hand a CoreMotion client
started while the hinge rests (WebDriverAgent's hinge GET) the angle within
2 s, as 27.1's relay did within 5 s. 27.1's relay has neither selector and
is left alone. vphoned's one-time restart of the boot-time locationd (PR
Lakr233/vphone-cli#826) is removed. In
`system-virtualaudio-cfw-mute_set_throw`, the throw block may now be an
exception built by a constructor call on the allocated object (27.2's
`std::system_error`) as well as a CAException stored into in place; on
24B91020 the site is 0x10462c → epilogue 0x104314, and the five
VirtualAudio patches, which share one staged copy and had all been left
off, apply again. See `Research/Guest/iphone_duo_bringup.md`, "a hinge
client started later", and
`Research/Guest/virtualaudio_speaker_route_throws.md`.

## The resend finds the relay by its methods (2026-12-25)

On 27.3.1 (iPhone19,4) locationd has no `CMDeviceStateRelayManager`, so
`system-backboardd-cfw-hinge`'s resend above was not installed, and a client
started while the hinge rests got no angle again. The relay is now
`CMMagicPoseRelayManager`. Its `_feedAngleUpdate:` has the same comparison
(`isEqual:` with `effectiveAngle`, then "Already at angle; skipping
interpolation"), and `CMAngleInterpolator` still answers
`interpolateToAngle:duration:` with a float and a double.

`libvphonehinge.dylib` therefore looks in locationd for the one class named a
relay that itself implements `_feedAngleUpdate:`, `effectiveAngle` and
`interpolator` with those types. The interpolator is the class that the relay's
`interpolator` property declares, not a name the hook knows. No such relay, two
of them, or an interpolator with another interface leaves locationd as it is and
logs `[vphone-hinge] resend of an unchanged angle: MISSING, …`. Only when the
one relay there takes angles and has no `effectiveAngle` (27.1) does the log say
the resend is not needed, and it names that class. A second call never takes the
hook for the original. `make test-hinge` covers each case. The angle a new
client reads is to be measured in a running 27.3.1 guest.

## SpringBoard fold-guard (2026-10-25)

`system-springboard-cfw-fold_guard`
(guest system set, on in `standard`, blocked in `tvos`, `tvos-4k` and
`homepod-mini`, foldable guests only, iOS 27+; installs
`/usr/lib/libvphonefoldguard.dylib`) is the companion that makes the Duo
product token bootable at all. With the token active and one panel,
SpringBoard dies during its first CA transaction commit: the Duo
branches build a secure status indicator for the camera, and
`-[CASecureIndicatorLayer _copyRenderLayer:layerFlags:commitFlags:]`
raises `CASecureIndicatorLayerInvalidName` ("Invalid indicator name
Camera") — an NSException on the main thread, SIGABRT, twice per boot
(measured on duotest-m5, iOS 27.1 24A94425; crash reports in the guest's
osanalytics DiagnosticReports). The guard — SystemHook loads it into
SpringBoard only — method-swizzles that one QuartzCore method with an
`@try`/`@catch` that logs (first five exceptions to
`/var/mobile/Library/Caches/vphone-foldguard.log`) and returns nil, so
the commit proceeds without the camera indicator. Measured: with the
guard, a boot that crash-looped twice before reaches the home screen and
stays up; the guard log shows the install line and exactly the two
swallowed exceptions. The camera status dot is the casualty, and the
casualty is now fully explained: the guest's QuartzCore statically
accepts the name ("Camera" sits beside "Microphone" and
"MicrophoneAccessibility" in the static table), but the validator first
consults a runtime registry the window server fills per display, the
virtual panel registers no indicator slots, and the registry rejects
every name — measured by aliasing Camera→Microphone, which still raised.
Filling that registry is backboardd's job (the
`CAWindowServerDisplay` registration surface), the same missing
display-topology family as the fold layout; no client-side repair
exists, so the lean catch stands. See
[Duo bring-up](../Guest/iphone_duo_bringup/fold-guard.md#springboard-fold-guard-2026-10-25).

## iPhone Duo bring-up (2026-10-23, first boot fails)

`iPhone19,4` / V68AP, iOS 27.1 (24A94425), is registered with one outer
display and paired with cloudOS 26.4 (23E5207q). Its device tree reports
`arm64e.x1`. This exercises the existing standard iOS 27 / ARM64E_X1 patch
selection on a new userland; it introduces no new instruction patch or
preset. Restore and CFW install completed, but setup and a windowed boot
panic with PID 1 SIGILL. Installed dyld still uses CSSC instructions that
this Mac lacks and current X1 lowering does not cover; exact fault-site
attribution remains unverified. Four optional VirtualAudio patches also
failed. Neither successful boot nor dual-display/hinge support is established. See
[inputs, evidence and boot results](../Guest/iphone_duo_bringup.md).

## Duo scanout handoff when closing (2026-12-07)

On iOS 27.2, SpringBoard can report the cover as primary and complete the
fold while keeping the outgoing inner display lit for three seconds. The
`primaryWindowScene` getter can still name the outgoing scene during that
overlap, leaving the shared scanout on a black inner display. FoldDisplay
uses the built-in scene in the primary-swap callback as the scanout owner
while both panels request power. Once one panel stops requesting power,
FoldDisplay reads the coordinator again.

Measured on an iPhone19,4 guest (24B91020) with a foreground UIKit app and
Settings. Closing from full or partial open through Device Hub and closing
directly with `display.posture` reproduced the sustained black interval on
stock 2.19.0. The updated component eliminated that interval in four
matched checks. Two checks sampled a single black frame. The inner
backlight still stayed on for SpringBoard's three-second prewarm.

On a longer-running guest the power hooks continued to run, but neither
direction logged the primary-swap callback. Closing again left the shared
scanout on the inner display until its prewarm expired. To reproduce this
independently of the trigger, a diagnostic build ran SpringBoard's original
callback and skipped only FoldDisplay's handling of a cover destination.
The cover was already primary in both the coordinator and the resolver's
applied modes while FoldDisplay retained the previous inner destination.

The callback destination now expires when the coordinator agrees or a new
transition begins. A short, coalesced check of the coordinator after a
content-mode transition or a power request that lights both panels also
handles interactive swaps that finish later or bypass the observer. The
check follows the committed primary scene. During the injected failure, a
cover handoff took place before inner-display prewarm expired in four checks
(open, book, just unlocked, and locked). No sampled frame was fully black.
The build without fault injection also completed 12 consecutive open/close
cycles through Device Hub and direct posture requests, including book and
after wake. The longest sampled black interval in that run was 0.41 s.
The cause of the natural callback omission has not been isolated.
