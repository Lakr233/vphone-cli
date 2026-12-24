[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Inner display at 120 Hz and native folds (2026-10-29)

## 2026-10-29 night: the inner display at 120 Hz

Open, the VM window counted 60 fps while the cover (the paravirtual panel,
with the ProMotion patch) runs at 120. Two caps, one in each process:

- **backboardd.** A `CAWindowServerVirtualDisplay` gets one 60 Hz mode whatever
  `kCAVirtualDisplayUpdateRate` says. `VirtualDisplay::refresh_rate()` uses the
  update rate only while the display has no current mode; with one, it takes
  the mode's 16.16 rate. `heartbeat_rate()` is that mode's period divided by
  the integer `kCAVirtualDisplayMinimumFrameDuration` (default 1). Clients read
  `CADisplay.refreshRate` (the mode), and `UIScreen.maximumFramesPerSecond`
  is its inverse, so every app on the inner display was capped at 60
  (UpdateRate 120: the display ticked faster, apps still saw 60; UpdateRate
  60 + MinimumFrameDuration 2: heartbeat 1/120, refresh still 1/60).
  The display's modes can be replaced with `-[CAWindowServerDisplay
  setDigitalModes:withTimings:]` (`VirtualDisplay::set_digital_modes`), which
  takes the framebuffer timing format: timings with `HorizontalAttributes` /
  `VerticalAttributes` `{Active}` and `VerticalAttributes.PreciseSyncRate`
  (16.16, default `0x3c0000` = 60), optional `Score`, and color modes
  (`PixelEncoding` 0, `Depth` ≤ 8, `Colorimetry` 1/10/16, `EOTF` 0,
  `DynamicRange` 0). A mode is preferred only when its score is above 0
  (Colorimetry 16 adds 2, plain RGB nothing); with no preferred mode the
  display comes up 0×0 and SpringBoard aborts in
  `-[SBMainDisplayConfigurationTransformer transformDisplayConfiguration:]`.
  FoldDisplay now sets one timing at 120 (2853×2007 when this was measured,
  2007×2853 since the inner display took the hardware's shape, below), with
  Colorimetry 1 and Score 1: the inner mode reads `RGB_8bit` like the
  panel's.
- **SpringBoard.** The compositor's display link asks for the panel's
  `maximumFramesPerSecond` (120 with the ProMotion patch, else 60).

backboardd cannot read the panel's rate while it adds the inner display: the
primary's rate is not set yet during display detection, and asking
`CADisplay` there blocks backboardd (the inner display never appeared).

Measured on duospike-inner (iOS 27.1, Settings open, 3 s windows):

| | panel (LCD) | inner |
|---|---|---|
| `UIScreen.maximumFramesPerSecond` | 120 | 120 (was 60) |
| `CADisplay.refreshRate` / heartbeat | 1/120 / 1/120 | 1/120 / 1/120 (was 1/60) |
| default `CADisplayLink`, ticks in 3 s | 377 | 377 |
| compositor renders in 3 s | | 375-378 |

Idle CPU on the home screen, three 10 s samples each: 60 Hz build SpringBoard
6.9-7.9%, backboardd 37.8-45.6%; 120 Hz build 9.3-10.4% and 50.3-51.3%.

Window captures (ScreenCaptureKit) cannot judge 120 Hz here: the cover, which
is natively 120, measures the same 40-55 changes per second as the inner
display, because the host composites the window at its own rate. Use guest
display links, or the host's `lastSubmittedTime` poller from the vGPU notes.
### Expanded Now Playing corners (local diagnostic, 2026-10-29)

On iPhone-Duo (27.1 24A94425), the unfolded expanded Now Playing panel
provided by Broadcasts has a rectangular outer black background while its
artwork remains rounded. A read-only UIKit probe reports 59 points for the
cover's `_displayCornerRadius` and `_displayCornerRadiusIgnoringZoom`.
Constructing a private, unregistered UIScreen from the inner CADisplay's
FBSDisplayConfiguration reports zero for both getters and `_isEmbeddedScreen`
false. This daemon-side object does not include SpringBoard's display adapter,
so it establishes the native virtual-display default, not the exact live
SpringBoard screen state.

A local FoldDisplayAdapter experiment intercepts those two getter selectors
(ABI checked as d16@0:8), matches only the recorded inner display identity,
and substitutes the main screen's original native value only when the inner
value is zero. A nonzero native inner value and every other display pass
through. Limited logging records native/main/effective values in SpringBoard.
No device-tree, MobileGestalt, firmware or host security setting is changed.
The original source is saved outside the source tree as
`.vphone-setup/FoldDisplayAdapter.before-corners.m`; previous environment
bundle 2.14.0-local.e1ece920 remains available for rollback.
Validation and visual outcome are recorded below after deployment.

**Validated:** Release VPhone build passed without warnings/errors. Installed
local bundle `2.14.0-local.232df3b7`, updated the existing guest environment,
and cleanly restarted (vphoned connected in four seconds). Actual SpringBoard
logs now confirm `_displayCornerRadius native=0.00 main=59.00 effective=59.00`
for the inner screen, so the earlier daemon probe matches the live symptom.
The user reproduced the Broadcasts panel and confirmed “that's fixed now.”
Previous bundle retained for rollback; no additional change is pending.

## 2026-10-29 night: folds go through SpringBoard's display tool service

Xcode 27's iPhone Duo simulator has no hinge: CoreSimulator gives it two real
displays (screenID 1 cover, 3 inner), and SpringBoard folds itself through
its display tool service, the one Apple's internal `sbdisplaytool` / `suiatool
swap` drives. The device SpringBoard has the same service
(`com.apple.springboard.sbdisplay` in `BSServiceDomains` under
`com.apple.frontboard`), so `display.posture`'s `position` now uses it instead
of the test-automation override plus a virtual hinge sweep. Measured on a
test VM (iPhone19,4 27.1, 24A94425) with the two-display path:

- `-[SBSDisplayToolService swapDisplayWithSettings:completion:]` takes
  `{q; d duration; q deviceOrientation; q profileOverride; B wait; q
  targetMode; d targetHingePosition; d}` (`v88@0:8{?=qdqqBqdd}16@?80`).
  Target mode 1 sweeps to an absolute position (0 closed, 1 open flat);
  duration < 0 is the per-direction default (0.391 s open, 0.420 s close);
  profile 1 fade, 2 continuous (`.continuousLive`), 0 SpringBoard's own.
  The server checks `com.apple.springboard.sbdisplay.service` (read from
  the simulator SpringBoard's swap handler); without it SpringBoard logs
  "Insufficient authorization" and never answers. The completion block's
  arguments are not objects: the client forwards a raw register, and
  retaining it as an `NSError` PAC-faults.
- SpringBoard takes a 10 s test lock, sweeps its own pose (`absoluteSweeping
  0.0 -> 180.0 over 0.39s`), resolves `FullyClosed→FoldingDual` (or back) as
  the sweep crosses the boundary, and answers after `completed` / `idle`,
  about 1.2–1.6 s after the request. Book (100°) from closed swaps to the
  inner panel; book from open does not.
- After the lock SpringBoard does not return to the override; it applies the
  next override against its current pose, so a later `hinge` request equal
  to the old override still lands. The override does reach SpringBoard under
  the lock, and it only means 0, 90 or 180°: setting it after a book sweep
  slid the pose from 100° to 90° and started a transition toward the cover,
  so vphoned leaves it alone after a SpringBoard sweep.
- `-[SBSTestAutomationService getDevicePose]` does not follow these sweeps
  (it kept reading open-flat after a sweep to closed); the replayed posture
  takes the hinge state from the completed request.
- Closing with the continuous profile is an interactive transition: it is
  performed while the inner display still holds the primary content and
  swaps it as it finishes. FoldDisplay re-read the panel's owner only when a
  transition was performed, so the panel kept showing the inner display,
  which SpringBoard keeps lit (and black) for 3 s after a swap. Ownership is
  now re-read on `-[SpringBoard displayContentModeCoordinator:
  handleSwapTransitionFromPrimaryWindowScene:toPrimaryWindowScene:
  withContinuationLockProvider:]` too.
- Folding from the lock screen or sleep lights the arriving panel's lock
  screen, which sleeps again after the lock screen's short idle time (about
  7 s), as on hardware.
- DeviceHub (Xcode 27.1) draws a Duo guest as a 3D V68 model from CoreDevice's
  device motion state, which needed a `CMDeviceStateManager` stand-in in
  `dtdeviceinfod`. Details: `Research/Guest/devicehub_screen_viewing.md`,
  "iPhone Duo: the fold".
- One posture request runs at a time. SpringBoard answers a swap it refuses
  ("rejecting swap request — system is not idle") at once and the same way
  as a finished one, so a reply under 0.3 s for a sweep that had to move
  counts as a refusal and is retried every 0.25 s for 10 s plus the
  duration.

## 2026-10-29 late: the inner display takes the hardware's shape

DeviceHub shows its pose controls only for an integrated inner display with
its own stream, and draws that stream on the inner panel as the panel's
native framebuffer. The landscape 2853×2007 inner render display therefore
came out pillarboxed through the mirror and sideways through a per-display
stream. FoldDisplay now publishes it the way the simulator's inner
`CADisplay` is: a portrait 2007×2853 framebuffer at 3×, with
`DisplayRotation` 270, `DeviceSurfaceType` 2, chrome `phone14` and corner
radius 55 in its extended properties. SpringBoard lays the inner UI out at
interface orientation 90 and rotates it into the framebuffer, the
compositor draws the inner display's frames onto the panel without a turn,
and the 120 Hz timing is 2007×2853. The digitizer needs no turn either. The
clone redirect from the first DeviceHub fix is gone.

`display.rotation`'s inner map (0 landscape-left, 90 portrait, 180
landscape-right, from pose orientations 3, 1, 4) still holds on the portrait
framebuffer: measured on sbdisplay-duo, pose orientation 1 gives interface
90, 3 gives 0 and 4 gives 180.

The host window follows folds it did not ask for (DeviceHub's, another
client's): `display.orientation` carries `fold_angle`, the virtual hinge's
settled angle, and the window's once-a-second orientation poll moves its
fold chrome to closed, book or open, by the guest's own limits (5° and 170°,
`VPhoneHingeStateForAngle`), while none of its own fold requests is in flight.
