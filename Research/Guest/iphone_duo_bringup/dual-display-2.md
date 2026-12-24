[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Two-display path (2026-10-29)

## 2026-10-29: the single-display path removed

The two-display path above is now the only Duo display path. The
single-display approach, one portrait Main made to stand in for whichever
panel was active, is gone from FoldDisplay, vphoned and the guest
components. Once the inner display was published, SpringBoard resolved
`FoldingDual`/`FullyClosed`, the surface types and each screen's status bar
for both displays itself, and every single-display shim either stepped aside
when the inner display was requested or patched a consequence of the
one-display model (PosterKit `DISPLAY_TYPE_EMBEDDED`, Main carrying the inner
panel's metrics, one scene arbitrating both panels' orientations).

On iPhone19,4 the inner display is always published: there is no marker file,
and the constructor checks `hw.machine` in backboardd and SpringBoard alike.
The other `.once` markers and every `com.vphone.display.*` notification are
gone too, so the instructions in the sections above that post them or create
those files no longer apply.

Removed:

| What | Was for |
|---|---|
| `FoldDisplayViewport.m`, `FoldDisplayPipeline.m` | the cover/inner logical viewport on Main (the 466×678 mode override in `SBMainDisplayConfigurationTransformer`, root scene frame adoption, workspace refresh) and the display pipeline observation |
| `FoldDisplayOrientation.m`, `FoldDisplayOrientationMap.m` | root scene orientation arbitration and actuation, backboardd orientation-event probes, `vphone-display-orientation-map.json` |
| `FoldDisplayScreenFamily.m`, `FoldDisplayUIConfiguration.m` | home-screen family and UIKit configuration overrides for one Main |
| `FoldDisplayWallpaper.m` | the `TraitsArbiterWallpaperTokyoDrift` feature answer, the caller-scoped `PF_IS_PAD_DEVICE` landscape gate, wallpaper scene host sync |
| `FoldDisplayQuickActions.m` | the 0.70 lock-screen glyph scale, which compensated for Main carrying the inner panel's metrics |
| single-display parts of `FoldDisplayStatusBar.m` | the Main status lookup and its pulse, the scene status policy, the profile factory lease, the clock reference adapter, status re-registration |
| `FoldDisplayDiagnostics.m`, `FoldDisplayVirtualDisplay.m`, `FoldDisplayInnerTouch.m` | inspection dumps, virtual display experiments (the unknown-tag helper moved next to its caller), a fallback hit test that never fired |
| the Stage 1 test pattern and inspection report | `com.vphone.display.inner.pattern`/`.inspect`; `.show`/`.hide`/`.resolve`/`.server-state` went with them, the panel power and resolution watch drive the same code |
| `PosterProbe` (`libvphoneposterprobe.dylib`) | poster extensions following the orientation map and vphoned's interface broadcast |
| vphoned's Duo branches | `display.posture`'s viewport requests, pose/arbitration/actuation pokes, map polling and portrait confirmation; `display.rotation`'s mapped path; `display.orientation_mapping` and `display.geometry`; `GuestDisplayRotation` |
| host `display.geometry` reads | the VM window's viewport crop and the automation socket's active viewport; both now use the full panel |

What remains in `VPhoneGuestComponents/FoldDisplay`:

| File | Owns |
|---|---|
| `libvphonefolddisplay.m` | the constructor: iPhone19,4 only, backboardd or SpringBoard |
| `FoldDisplayBackboard.m` | the render display (from `_detectDisplays`, with the server-ready fallback), its `unknown` tag, the device tree's surface types, digitizer routing and the 270° touch turn |
| `FoldDisplayAdapter.m` | CADisplay type, point scale and external answers, the FrontBoard classification scope, the main-like identity for applications, the screen idiom, content mode resolution |
| `FoldDisplayPanel.m` | shared scanout power (the cover wins the panel) and the compositor with its per-frame damage layer |
| `FoldDisplayStatusBar.m` | each screen's status bar provider |
| `FoldDisplaySupport.m` | the log, the inner display's name, the object readers |

`display.posture` now sets SpringBoard's test-automation pose override,
publishes the hinge angle (a sweep for `position`, at once otherwise) and
replies with the request's values and the hinge service state, as before.
`GuestFoldPose` replays a configured hinge after boot (portrait, the saved
angle's hinge state) until SpringBoard reports it, and the latest pose after
each SpringBoard startup. `display.rotation` went back to the generic iPhone
path here, which turns neither panel; see the rotation section below.

To check on the device after this change:

- Closed on a machine booted on the inner-size panel: the cover is Main at
  the panel's full 669×951 (the 466×678 viewport is gone) and the window
  shows the whole panel.
- The cover lock screen's quick-action glyphs at their native size.
- The inner lock screen's landscape poster without the `PF_IS_PAD_DEVICE`
  gate and the wallpaper traits answer.
- The lock-screen and status-bar clock still advancing each minute without
  the clock reference adapter (it worked around a detached reference view
  with a nil screen; see f7d145ca above).
- `display.rotation` while open.

## 2026-10-29: flicker, screenshots and rotation on the two-display path

Verified on duospike-inner (iPhone19,4, iOS 27.1) with a bundle built from
this branch, running the cleaned-up code above.

**Flicker.** Measured with a ScreenCaptureKit capture of the VM window at
120 Hz and per-frame luma. Three causes, each confirmed by its frames:

- The compositor re-set every host's frame and zPosition on each sync pass,
  changed or not; each set made the render server drop every hosted window
  for one frame (a fully black frame, several a second at idle). Hosts are
  now updated only when a value changes.
- Hosts followed SpringBoard's windows on a 250 ms timer, so a window
  SpringBoard showed (the app-launch transition, the app's scene host) had no
  host for up to a quarter second. The sync now runs in a main run loop
  observer just before Core Animation's commit (order 1999999), in the same
  transaction as SpringBoard's own window changes.
- The per-frame damage layer: an opacity flip rendered the container
  offscreen (grey blocks over secure windows); a 1/255 tint alternated the
  panel's brightness at 30 Hz. It alternates between two clear colors.

Rejected while measuring: `setDisablesUpdates:YES` on the inner render
display (inner touch stops: backboardd hit-tests the rendered display) and
`CALayerHost.rendersAsynchronously` (hosts render nothing). Result: 0 black
frames in about 2700 captured frames across idle, taps, scrolling and
home/app transitions.

**Screenshots.** UIKit's screen capture (vphoned's `screen.screenshot`, and the
host's saved screenshot that goes through it) renders display-level contexts
in points, as it renders windows; a context of its own on the display works
in pixels. The compositor was such a context, so a capture with the device
open came out magnified by the screen scale (the top-right third of the inner
display), the way icli already notes for the boot logo. It is now a layer at
the top of Main's `UIRootSceneWindow`, the window Main's scenes are hosted in,
in points like every window (every SpringBoard window measured 669×951 points
with an identity transform). Closed, the capture is the full cover; the old
466×678 cut is gone.

**Rotation.** Neither panel turned: `display.rotation` reported "did not
apply" for the cover and the inner panel alike, in Safari too. The chain:

1. Each panel's traits pipeline (`SBTraitsEmbeddedDisplayPipelineManager`,
   `_surfaceType` 1 for the cover, 2 for the inner panel) takes its device
   orientation from the device pose, per panel:
   `BSDeviceOrientationForSurfaceFromPose(surface, pose)` reads the pose's
   cover or inner orientation, and `poseProvider:didUpdateFromPose:toPose:`
   updates the pipeline only when that per-panel value changes. The
   accelerometer orientation and AssistiveTouch's `setOrientation:` (icli's
   rotation) never reach it.
2. The test-automation pose override (`SBSTestAutomationService
   setDevicePoseOverride:`, which `display.posture` uses) carries one device
   orientation. SpringBoard derives each panel's from it with
   `+[CMMagicPoseManager orientationForMagicPose:deviceSurface:]`.
3. That method asks `+[CMMagicPoseManager sharedManager]` to rebuild a
   `CMDeviceStateEvent` first. The guest has no motion coprocessor, so there
   is no shared manager: the message goes to nil and both panels read
   ambiguous, whatever the pose.
4. The mapping itself is `+[CMDeviceStateEvent
   propertyAForConfigType:propertyA:propertyB:propertyC:]` (configuration =
   surface, A = orientation, B = hinge state, C = tabletop pose). Closed (B 1)
   the cover takes A and the inner panel is ambiguous; partially open or open
   flat (B 2, 3) the inner panel takes A and the cover takes A with landscape
   left/right and face up/down swapped; any other hinge state, including
   `open` 4, is ambiguous. `position: open` sets open flat (3).

FoldDisplay answers `orientationForMagicPose:deviceSurface:` with that
mapping directly, and vphoned's `display.rotation` on a foldable sets the pose
orientation for the lit panel (table in `Research/vphoned_http_api.md`).
Checked: cover 90/270/0 and inner 0/180/270/90 in Safari, each settled with
the interface and the host window upright; the cover home screen stays
portrait, as on any iPhone.

Open: in landscape on the cover, the `AxisAlignableSplitV68Cover` status bar
draws its time and battery over Safari's address field.

## 2026-10-29: the fold owns the panel; hidden windows hosted

Reported after manual testing on duospike-inner: the fold control sometimes
left the screen on the inner display or black instead of the cover, the inner
Dock did not respond, and the screen still flickered.

**Fold control.** The shared panel used to follow SpringBoard's power
requests alone (lit while either panel wanted it, the cover winning). Those
requests do not follow the fold:

- With the inner display asleep (the 60 s auto-lock), closing made SpringBoard
  light the inner display for about three seconds and then turn it off; the
  cover was never asked on. The panel showed the folded-away inner display,
  then went black.
- In a long-running SpringBoard, a close resolved FullyClosed (SpringBoard's
  log said so at the next open) without any power request: the panel kept
  showing the inner display.

The panel now belongs to whichever display holds the primary content,
`-[SBDisplayContentModeCoordinator primaryWindowScene]`, and is lit while
that display wants to be; the other panel's requests are applied but not
shown. Ownership is re-read on every power request and after each
`performDisplayContentModeTransitionWithCoordinator:`, so a fold without a
power request still hands the panel over. With that, SpringBoard's own
requests land on the right panel: closing awake, closing after the auto-lock,
closing after the sleep button, and opening asleep each light the arriving
panel (the cover's lock screen or home screen, the inner lock screen). An
extra wake on a fold, tried first, was not needed.
(`_displayContentModeChangedWithContext:continuationLockProvider:` appears in
the symbols only through its blocks; the runtime has no such method.)

**Flicker.** A 120 Hz capture with a per-tile transient detector (a 24×24
grid, a tile that jumps and comes back within two frames) found one frame left:
going home from an app, the first frame of the shrinking app sat on black.
The compositor hosted only visible windows; the home screen's windows came
back with new `CALayerHost`s, and a host draws nothing for its first frame.
Hidden windows are now hosted too (they draw nothing); the frame shows the
dimmed home screen blur instead (backdrop 0.22 instead of 0.12, brightening
over the next frames).

**Touch.** Automation taps and guest-injected touches with and without edge
flags land at the expected points on all four edges and corners, in every
orientation (`locationInView:` equals the screenshot point divided by 3),
and the Dock launches its apps after folds, rotations, sleep/wake and app
switching. The user's dead Dock was in a SpringBoard that had been running
for hours and was not reproduced; once, right after a SpringBoard restart and
a fold, the Dock ignored taps until the next restart while the home screen's
own icons kept working. Not yet explained; the next occurrence should be
caught with `logs.syslog` for SpringBoard during a Dock tap ("Sending UIEvent
... to window" and "Allowing tap for icon view").

## 2026-10-29: host zombification against app-launch black frames

**Symptom.** After the fixes above the user still saw an occasional flicker.
A 120 Hz ScreenCaptureKit capture of the VM window, with per-frame luma,
found it: one or two frames in which the whole panel is black (luma 0, the
compositor root's own black), sometimes alternating with a frame in which an
app is only partly drawn, about 0.4 to 0.6 s after an app launch or on the
way home. Same rate in portrait and landscape; never on the cover (no
compositing there). Sequence used: launch Safari, home, Settings, home,
Safari by `apps.launch`, 2.5 s apart; it flashed in about 18 of 26 runs.

**Ruled out, each by the same measurement:**
- Host layer changes: a trace of every `CALayerHost` add, remove, frame and
  zPosition change logged nothing during a flash.
- SpringBoard fences: `CAFenceHandle` / `-[CAContext addFence:]` bursts
  (logged with a calibration mark, a one-frame white layer, to align the
  guest clock with the capture) do not coincide with the flashes.
- GPU load of the inner virtual display: with SpringBoard keeping the inner
  display powered off while it owned the panel, content kept updating and the
  flashes stayed (3 of 5 runs). The inner display's update rate does move the
  rate (30 Hz 1/5, 60 Hz ~5/7, 120 Hz 5/5), which follows how often apps
  commit, not load.
- `copyDisplayTimingsFromDisplay:` (inner timed by Main): no change.
- `rendersAsynchronously` with an `asynchronousRenderPeriod` of 1/120: the
  hosts draw nothing at all, as before.
- A render-server probe in SpringBoard (`CARenderServerRenderDisplay` of
  both displays) sees Main and the inner display change together, but costs
  15 to 80 ms a sample and misses one- and two-frame events.

**Fix.** `CALayerHost.zombificationMode = kCALayerHostZombificationModeAlways`
on the compositor's hosts: a host whose context the render server briefly
finds nothing to draw for keeps that context's last frame. The same
sequence then flashed in 3 of 19 runs (one event each). Setting it on every
`CALayerHost` SpringBoard makes (its scene hosts too) was no better (4 of
10), so only the compositor's hosts get it. Going home, the app switcher,
rotation and folding show no stale content (the switcher's blank snapshot
cards are the same without it).

**Left.** The remaining flash is still a fully black frame at an app launch.
Likely, but not shown, it is SpringBoard's new scene host for the launching
app drawing nothing for its first frame when the primary display renders
it, the same first-frame blank the compositor's own hosts have; there is
nothing to keep for a new host.

## 2026-10-29 afternoon: the panel shows the inner display's own frames

Zombification (above) hid most black frames; the user wanted the cause gone,
and then also saw small red blocks beside a launching app's icon and ghosting
Liquid Glass behind Notification Center (both with an intermediate portal
build). The cause, found from data rather than screenshots:

**A context has one host.** `CA::Render::LayerHost::retain_hosted_context`
looks the hosted context up and, when it already has a host (its `+0x1d8`),
detaches that host (clears its `+0x58`/`+0x60`, flags the old hosting
context `0x2000` for re-resolution), takes the context, and rebinds it to the
new host's display (`Context::set_display_mask`/`set_display_id` from the
hosting context's `+0x2a8`/`+0x2ac`; `set_display_mask` also sends the owning
client a Mach message). Every window of an inner scene is already hosted in
the inner display's root scene window, so one `CALayerHost` per window on the
primary display meant two hosts per context taking it from each other: on
SpringBoard's commits during transitions the inner root took the windows
back, and the panel showed those windows empty for a frame or two. A
diagnostic build with a red compositor root showed exactly that: the holes
were red and per window (only the Dock left, or icons without the wallpaper
and widget contents), never SpringBoard's own layers of a window still held.
It also explains why re-setting a host's frame or zPosition blanked hosted
windows for a frame (the host commit re-ran the takeover).

**Ruled out on the way:** host layer changes (traced: none at the flashes);
SpringBoard fences (bursts do not align with flashes once both clocks are
aligned by a white calibration frame); GPU load of the inner display (powered
off, flashes stayed); `copyDisplayTimingsFromDisplay:`; asynchronous hosts.
The inner display's update rate did move the rate (30 Hz 1/5 runs, 60 Hz ~5/7,
120 Hz 5/5) because it paces the commits that trigger the takeovers. A
cross-display `CAPortalLayer` of the inner root scene window takes nothing
over and removed the window holes, but everything that depends on the display
it is drawn for broke instead: SpringBoard's own portals (app zoom, switcher)
left holes and a black first frame going home (setting `crossDisplay` on them
helped only from `init`, which aborts SpringBoard when a portal is made off
the main thread: `CA_ABORT_ON_NON_MAIN_THREAD_TRANSACTION_PUSH`; five aborts
sent the next boot into Device Recovery), and backdrops sampled the primary
display (ghosting glass). The render server's clone (`addClone:options:`, every
option combination, with the LCD forced on) puts only black frames on this
paravirtual panel; `CARenderServerCaptureDisplay` of the virtual display
returns nothing.

**The fix:** on each primary frame SpringBoard has the render server draw the
inner display into a surface (`CARenderServerRenderDisplay(0, "VPhone Duo
Inner", surface, 0, 0)` on a serial queue, about 3.5 ms) and shows it in a
layer at the top of Main's root scene window, turned -90 degrees; three
surfaces rotate so the render server never draws into the one shown or the
one shown before. The panel shows the inner display's own frame, one primary
frame late, with its backdrops, portals and hosts as the inner display draws
them; nothing is hosted twice, so nothing is rebound. Measured over 12 launch
sequences and 3 home/Dock runs: no black or partial frames, 0-6 transient
tiles per run against 12-23 with the portal; scrolling updates at the same
rate; taps on the inner display and the guest screenshot are unchanged.

**Test trap, not a display bug:** after a SpringBoard or backboardd restart,
touches vphoned injects (`input.touch`/`input.tap`, and so the host's clicks
within 32 points of an edge: swipe home, Control Center, Notification Center,
and the Dock at the usual window size) no longer reach SpringBoard until the
guest reboots; the host's VZ taps keep working. Seen with the bundle's own
build as well. Not yet explained.

## 2026-10-29 evening: the panel is the cover's

Main (the paravirtual panel) had been sized for the inner display,
2007×2853 (669×951 points), since the single-display design, where SpringBoard
laid the inner content out on Main itself (`VPhoneBootCommand` replaced the
machine's 1398×2034 screen with `iPhone19_4InnerScreen` on every boot). With
the two-display path that reason is gone: the inner display is its own
2853×2007 virtual display, and Main is the cover. A cover laid out on
669×951 points looked like a second inner display, not the Duo's outer one.

vphone-vm now boots the machine's own screen, 1398×2034 at 3x: the cover is
466×678 points with its native layout (the right-side Dock and status column
are the Duo's outer-display design). Open, the compositor turns the inner
display upright and fills the panel with it: 0.697 across and 0.713 along,
about 2% tighter across than along. A first version kept the proportions and
left 23 px black bars along the long sides, which the user did not want; with
the fill, the digitizer (which spans the panel) maps onto the whole inner
display, so backboardd's touch turn needs no rectangle of its own.

Measured on the test VM (bundle built from this change):

- Taps logged in SpringBoard land at the expected points: inner, panel pixel
  (X, Y) of the landscape screenshot at (X × 951 / 2034, Y × 669 / 1398) points
  for the centre and four corners (no bars); cover, at (X / 3, Y / 3).
- Guest screenshots match the VM window at offset (0, 0) in all four inner and
  three cover orientations (cover tested with Safari, which rotates on iPhone).
- Three launch-sequence captures: no black frames, 2-5 transient tiles.
