[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Fold posture and virtual hinge

## Fold posture (2026-10-23)

Static analysis of the 24A94425 cache, then a live run on `duotest-m5`
(M5 Pro) with `preboot-cfw-devicetree_foldable_vm_subtype` and
`display.posture` installed:

- The repair logged `target-sub-type: 'V68AP' -> 'V68VM2025'`, and after boot
  SpringBoard had created `SBFDevicePoseLastKnownCMAngle` and
  `SBFDevicePoseLastKnownCMMagicPose` in `com.apple.springboard` (still all
  zero: it persists after display-mode transitions, which a single display
  never makes).
- `display.posture {hinge: "partially-open"}` was accepted: SpringBoard
  logged `[SBTestAutomationService] Received client request to set device pose
  override`, `Ambient magic pose event detected [ … hingeState : PO ;
  deviceOrientation : Po … ]`, and `hinge MOTION STARTED` … `hinge SETTLED
  after 1.03s`, with the home and lock screens deferring and resuming
  snapshots around it. Closed, partially open and open flat produced the same
  home screen: with only the outer panel there is no inner surface to move
  content to. StandBy reported `isMagicPoseSupported : NO`.

**Where the pose comes from.** `SBFDevicePoseProvider` (SpringBoardFoundation)
reads `BKSAccelerometer`, `CMAngleManager` and `CMMagicPoseManager`.
SpringBoard's own CoreMotion hosts `CLAngleNotifier` (HID event type 0x2C,
`IOHIDEventCreateHingeAngleEvent`, virtual service 0xFF0C/0x21) and
`CLDeviceStateNotifier` (8-byte vendor event `{2, orientation ×3, hinge
state, tabletop pose, stable state, simulated}`, virtual service 0xFF0C/0x22).
CoreMotion skips physical sensors when MobileGestalt reports a virtual device.

**Why a virtual hinge HID service is not enough today.** SpringBoard starts
CoreMotion pose updates only when the angle and magic-pose managers are
available *and* `FBDisplayManager.alwaysConnectedIdentities.count >= 2`.
Availability comes from CoreMotion's motion-capability bits, selected by the
device tree's `/product/product-id`; the guest keeps vphone600's id, which
CoreMotion does not know, so both are false. One display fails the second
gate. The HID route belongs with dual-display work, together with V68's
`product-id` (which also turns on the Duo checks in UIKit, Photos,
Accessibility and other frameworks).

**What works now.** `-[SBSTestAutomationService setDevicePoseOverride:]`
bypasses both gates: SpringBoard (`SBTestAutomationService`, client
entitlement `com.apple.springboard.testautomation`) builds an
`SBFSyntheticMagicPoseEvent` from the device orientation, hinge state and
tabletop pose and derives the angle from the hinge state. vphoned exposes it
as `display.posture` (see `Research/vphoned_http_api.md`).

**Apple's VM sub-type.** SpringBoard treats a device whose `TargetSubType` is
`V68VM2025` as a VM: at launch it restores the angle and magic pose from
`com.apple.springboard` defaults `SBFDevicePoseLastKnownCMAngle` and
`SBFDevicePoseLastKnownCMMagicPose`, and `_persistDevicePoseIfNeeded` writes
them back after display-mode transitions. `preboot-cfw-devicetree_foldable_vm_subtype`
rewrites the installed Preboot tree's `target-sub-type` from `V68AP` to
`V68VM2025` after restore (restore keeps the board's value). The only other
reader of `V68AP` in the cache is Sharing's `SFDeviceHasFaceIDProxy`; the
framework `isV68` checks key on `product-id` and are unaffected.

## Virtual hinge (2026-10-24)

The pose override above reaches SpringBoard only. CoreMotion's `CMAngleManager`
never sees a hinge: no sensor publishes virtual service `0xFF0C/0x21`, and no
capability asks it to look, because CoreMotion selects its motion-capability
bits from the device tree's `/product/product-id`, which the guest keeps at
the VM platform's token. CoreDevice (DeviceHub) does not go through
SpringBoard at all: it asks the guest for a `hingeAngle` capability and
subscribes to the angle stream, which is CoreMotion's to answer.

Two patches close that path; both are on in `standard`, foldable guests only:

- `preboot-exp-devicetree_foldable_product_id` replaces the installed
  Preboot tree's `/product/product-id` with the foldable board's own 20-byte
  token, taken from the donor `DeviceTree.v68ap.im4p` in the VM's
  FirmwareOriginals during `cfw install` / `cfw update-environment` (verb
  `cfw patch-dt-foldable-product-id`; the repair runs after the VM sub-type
  one and accepts either sub-type). CoreMotion then reports the hinge-angle
  capability. The side effect is accepted by design: the frameworks' `isV68`
  checks key on the same token, so UIKit, Photos, Accessibility and others
  open their Duo branches on the one display the guest has.
- `system-backboardd-cfw-hinge` installs `libvphonehinge.dylib`, which
  SystemHook loads into backboardd. It publishes a `HIDVirtualEventService`
  with usage page `0xFF0C`, usage `0x21` (Product "VPhone Hinge Angle
  Sensor") and reports hinge-angle events built with HID.framework's C
  factory

      IOHIDEventCreateHingeAngleEvent(allocator, timeStamp, angleDegrees,
                                      mechanicalAngleDegrees,
                                      velocityDegreesPerSecond, options)

  whose signature was verified on macOS 27.0.1's HID.framework by calling it
  and reading the created event's own field description back (third argument
  = AngleDegrees, fourth = MechanicalAngleDegrees, fifth = the velocity);
  `make test-hinge` re-checks both the transport and that call. HIDEvent has
  no ObjC hinge factory selector — only `-hingeAngle*` accessors — so the C
  factory is `dlsym`'d from the framework the provider already opens. The
  service's life cycle, delegate selectors, `ReportInterval` aggregation and
  status preference mirror the accelerometer provider; a subscriber's
  interval drives a report timer, so a stream subscription keeps receiving
  the current angle. The event's state field stays unset (the factory takes
  none): SpringBoard's pose keeps coming from the override, which also means
  the two can be driven apart by an explicit `angle` when a test wants that.

`display.posture` now drives both halves from one request: it sets the pose
override as before, then publishes the angle to the virtual hinge — the
state's own angle from SpringBoard's table (0, 0, 90, 180, 180 for states
0–4), or an explicit `angle` (0–180). The reply carries the angle and the
provider's state under `hinge_hid` (`applied`, `provider_running`,
`provider`), so a host can tell a live stream from an absent service. The
pose override failing still fails the request; the hinge provider missing
does not — the pose is the primary and the service may legitimately be
absent (guest without the patch, or backboardd not restarted yet).

Still open, for live validation on a foldable guest:

- whether CoreDevice's capability question is answered by the product-id
  alone or needs another DDI daemon's answer patched (DeviceHubFix territory);
- whether the angle *stream* subscribes through the virtual service's
  `ReportInterval` as expected, and what interval DeviceHub asks for;
- whether the magic-pose vendor event (`0xFF0C/0x22`, `CLDeviceStateNotifier`)
  is wanted as well — HIDEvent's `+vendorDefinedEvent:usagePage:usage:
  version:data:length:options:` can carry it if a client proves to read it.

## Apple's own Duo simulator, reversed (2026-10-24)

The shipped iOS 27.1 simulator runtime (24A94425 — the same userland this
guest restores) and Xcode's DeviceHub answer how Apple itself models the
fold, with no guessing:

- **The device type registers two displays.** `iPhone Duo.simdevicetype`'s
  capabilities.plist carries a `displays` array: the outer 1398×2034 panel
  (`screenID` 1, phone15 chrome) and the inner 2853-pixel panel at native
  rotation 270 (phone14 chrome). SpringBoard's two-always-connected-displays
  gate is satisfied structurally, not by the product token.
- **The hinge is a recorded sweep, not a state.** SpringBoardFoundation ships
  `hinge-samples.csv` — 2,741 real samples captured by hand on an iPhone19,4
  ("SBFHingeAngleRecorder", CoreMotion's 10.03 ms grid) with columns
  timestamp, angle, mechanicalAngle, progress, angleValid, velocity,
  velocityValid, state, eventPhase. `SBFHingeSamples` loads loops from it
  (overridable at `/var/mobile/Library/SpringBoard/hinge-samples.csv`, env
  `SBF_HINGE_SAMPLES`), and `SBFHingeSamplePlayback` /
  `SBFHingeSweep` / `SBFHingeReplaySettings` /
  `replayHingeSamplesWithSettings:samplesPath:completionHandler:` replay a
  loop. `SBFHingeAngleHUDView` is the internal HUD.
- **The three screen states are positions of one command.** The help text of
  Apple's internal `suiatool` (embedded in SpringBoardFoundation) documents
  the sweep command:
  `[-duration=<seconds>] [-orientation=…] [-position=<closed|book|open|0.0-1.0>] [-fade | -continuous] [-wait]`
  — `closed`=0°, `book`≈100°, `open`=1.0 (180°); the device sweeps from its
  current angle to the target, a display swap happens only if the sweep
  crosses the boundary, `duration=0` is the instant "yoinking path", opening
  is faster than closing by default, and every sweep takes a 10-second
  testing lock (`lockForTesting`) so real hinge motion is ignored.
- **CoreDevice's read side** (`DeviceMotionManager.monitorHingeAngle`,
  `supportsHingeAngle`; `DeviceHingeAngleSnapshot` with angle, mechanical,
  velocity, validity, min/max, timestamp) mirrors those same fields — the
  CSV's schema is the protocol's schema.

`display.posture` now follows this model: `position` names `closed`, `book`
or `open` (or a 0–1 fraction), `duration` (seconds, default per-direction,
0 instant) and `profile` (`continuous` | `fade`) request a sweep; the
virtual hinge provider interpolates from the current angle at 10.03 ms
cadence, reporting angle, velocity and hinge state on every sample
(synthetic ease — no Apple-recorded data is shipped), and the SpringBoard
pose override lands the settled state. The legacy `hinge` names still set
the pose instantly.

Sweep progress uses monotonic elapsed time. Dispatch timers can coalesce
callbacks when the guest is busy, so counting each callback as one 10.03 ms
tick stretches the requested duration. The provider samples the current curve
once per callback, reaches the exact target on the first callback at or after
the deadline, and derives velocity from the actual interval between samples.
Cancelled and replaced sweeps reject queued callbacks from the old generation.
The timing helper is covered by `make -C VPhoneGuestComponents test-hinge-sweep`;
these deterministic checks do not establish application watchdog behavior.

Installing a new `libvphonehinge.dylib` or `libvphonefolddisplay.dylib` with
`environment.install` reports `reboot_required: true`, even when the installer
restores the root filesystem to read-only. The installer verifies and atomically
replaces the file, but the running backboardd keeps its original mapping.
Cleanly restart the guest to activate the replacement; the installer does not restart
backboardd or disrupt its HID connection. FoldDisplay clients also keep their
initial display type and scale, so a clean restart refreshes those values.

Live evidence from duotest-m5 (2026-10-24): the virtual hinge service
enumerated in backboardd (service_id reported, `dispatched` counting), and
`display.posture {hinge: "partially-open"}` published 90° with
`provider_running: true`. The foldable product-id patch
(`preboot-exp-devicetree_foldable_product_id`, off in every preset after
this) crash-looped SpringBoard into device-recovery — root-caused the next
day to the secure camera indicator's `CASecureIndicatorLayer` exception
and made survivable by the fold-guard (see the next sections). Escape:
block the patch, re-run `cfw update-environment` (the DT repair reverts
from its clean backup), and reboot; the forced boot-mode is one-shot and
the next healthy boot clears it. CoreMotion's hinge capability on a
single-display guest still needed a narrower route than the device-tree
token — matching Apple, which wires the capability to the second display,
not to the token alone — and that route is the stand-in below.
