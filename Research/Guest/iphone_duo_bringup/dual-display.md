[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Two-display path (2026-10-28)

## 2026-10-28 evening: FoldDisplay split into modules

`libvphonefolddisplay.m` (4,344 lines plus `StatusProfile.inc`, which ended
inside an unclosed function body, and `WallpaperTraitsExperiment.inc`) is now
one file per section:

| File | Owns |
|---|---|
| `libvphonefolddisplay.m` | constructor: backboardd probes, SpringBoard hooks, notification registry, pipeline observation |
| `FoldDisplayPrivate.h` | cross-file state and functions, hidden visibility |
| `FoldDisplaySupport.m` | log, `.once` flags, KVC/ivar readers |
| `FoldDisplayPipeline.m` | Main configuration transformer, monitors, pipeline observation install |
| `FoldDisplayViewport.m` | cover/inner viewport, adoption, persistent viewport |
| `FoldDisplayOrientationMap.m` | the map vphoned polls |
| `FoldDisplayOrientation.m` | root scene orientation, arbitration/actuation, geometry requests, backboardd events |
| `FoldDisplayStatusBar.m` | status registration, clock, scene status policy, profile lookup |
| `FoldDisplayUIConfiguration.m` | UIKit configuration and screen traits |
| `FoldDisplayWallpaper.m` | wallpaper pulse, scene hosts, bridge, traits, landscape gate |
| `FoldDisplayQuickActions.m` | quick action inspection and glyph scale |
| `FoldDisplayScreenFamily.m`, `FoldDisplaySurfaceProbe.m`, `FoldDisplayVirtualDisplay.m`, `FoldDisplayDiagnostics.m` | family lookups, backboardd surface probe, virtual display, inspection dumps |

Symbols used by one file stay `static`; only cross-file ones lost it. The
export table is unchanged. On duotest-m5 the split and the pre-split build
gave the same install log and the same rotation and fold results: 90°
settles, then 0° and 270° are refused ("did not settle"), and closed/open
land 466×678 and 669×951. That refusal on this machine predates the split.

### QuickAction glyphs: why the scale came and went (2026-10-28 evening)

`quickaction.inspect` now logs each glyph's bounds, transform, symbol image
size and on-screen size. After a respring the flashlight showed bounds 20x37,
transform 0.436, on screen 8.9x16, while the camera showed bounds 35x26,
transform 0.82, on screen 28.4x21.6 (its native size). `CSQuickActionsButton`
lays the glyph out with `setFrame:`, and on a transformed view UIKit answers
by growing the bounds until the visual frame is the requested one. A glyph
looked scaled only if no layout pass followed the walk, and the walk skipped
it afterwards because its transform already matched. That is the reported
"not idempotent / not uniform".

Fix (`FoldDisplayQuickActions.m`): each glyph moves to a runtime subclass,
`VPhoneQuickActionGlyphView`, as KVO does, whose `setFrame:` sets center and
bounds from the layout rect when a transform is present, and whose `-class`
reports the original class. `CSQuickActionImageGlyphView`'s own method list
is still never written. The glyph's container (48x48 `UIView`) holds two
subviews, so a `sublayerTransform` there was ruled out.

Target: one factor, `vpQuickActionGlyphScale` = 0.70, on the native layout
sizes (flashlight 20x37, camera 35x26; the camera's 28x22 seen earlier was
already an effective 0.82). A real iPhone Duo landscape lock screen
(1535px for 951pt, 77px buttons) draws the flashlight at about 15x27pt and
the camera at 23x17pt: 0.75 and 0.66 of the layout sizes, one factor within
the measurement. Drawing both at their symbol image size (12x22, 25x19) was
tried first and made the flashlight shorter than the camera, which the real
device does not do. The tall/wide split (16pt long side, camera 0.82) is gone.

Verified on duotest-m5: 14.2x25.7 and 24.3x18.4 on screen after two lock
cycles, a rotation to 90°, folding closed, opening, and another lock cycle.

## 2026-10-28 night: dual-display spike, Stage 0

The landscape-wallpaper hooks kept patching consequences of one fact: this
guest has one portrait main display, so PosterKit classifies every scene as
`DISPLAY_TYPE_EMBEDDED` and `PFContextSupportsDynamicRotation` says NO. A
real iPhone Duo has a second, always-connected, non-main, landscape-native
inner panel that PosterKit classifies as `DISPLAY_TYPE_AUX`. The spike
publishes such a display inside the guest instead
(`FoldDisplay/FoldDisplayInnerDisplay.m`, opt-in through
`/var/mobile/Library/Caches/vphone-duo-inner-display` until 2026-10-29, when
the marker was dropped and the path became the only one).

Stage 0 asked for: two always-connected displays, a stable SpringBoard
without suppressing any assertion, an inner window scene, and
`PFContextSupportsDynamicRotation` YES with no detour. On duospike-inner
(iPhone19,4, 27.1 24A94425) it reads:

| Check | Result |
|---|---|
| always-connected identities | `{Main, Unknown[7]}` |
| SpringBoard | same pid across 80 s of polling, no new crash report |
| inner scenes | `com.apple.springboard.bringup`, `SB-systemAperture`, `SB-systemApertureCurtain` on `Unknown[7]` |
| PosterKit | `Unknown[7]`: `DISPLAY_TYPE_AUX`, dynamic rotation 1; Main: EMBEDDED, 0 |

What the display needs, each found by the failure it caused:

1. **backboardd**: a `CAWindowServerVirtualDisplay` (2853×2007, 60 Hz,
   named `VPhone Duo Inner`), enabled and tagged with the bit
   `NSStringFromBKSDisplayTags` calls `unknown` (65536). FrontBoard drops a
   source that is neither always-connected nor tagged.
2. **SpringBoard, CADisplay type**: every reader except one sees type 0,
   built-in. `-[FBSDisplayConfiguration _initWithImmutableDisplay:
   originalDisplay:isMainDisplay:assertIfInvalid:]` sees type 4, scoped by a
   thread-local flag around the original. In `_FBSCADisplayToDisplayTypes`
   type 4 is always-connected but UIKit-main-like only when it is the main
   display, so only Main claims the cloning source (two claimants is
   `ManagedDisplaysController` "Cloning source already exists",
   `SpringBoard-2026-10-26-005058.ips`). `_FBSCADisplayAlwaysConnected`, the
   classifier's other caller, gives always-connected for 0 and 4 alike.
3. **Why not type 4 everywhere**:
   - `BLSHBacklightOSInterfaceProvider initWithPlatformProvider:` builds the
     backlight hosts once from `[CADisplay displays]` filtered to
     `displayType == 0`. Without a host, `SBBacklightController
     initWithWindowScene:` passes a nil backlight and
     `-[SBDisplayLinkController initWithCADisplay:backlight:]` traps
     (`.cold.2`, SIGTRAP).
   - `-[SBEmbeddedScenesConnectionManager _reevaluateSceneConnection]` waits
     for a scene on the `uniqueId` of every type-0 display and runs on every
     arrival. With the inner display at type 4 the expected set is {Main},
     so the inner scene's arrival completed startup a second time and
     `-[SBMainWorkspace setPipCoordinator:]` asserted.
4. **Getter ABI on 27.1**: `-[CADisplay pointScale]` is `Q16@0:8`;
   CADisplay has no `isAlwaysConnected`. The adapter reports pointScale 3 and
   `isExternal` NO for the inner display only.

Open for Stage 1 and beyond:

- The display only reaches SpringBoard after a SpringBoard-only restart:
  backboardd adds it about a second after SpringBoard's first display
  enumeration, and BacklightServices reads the list once.
- The inner configuration reports 669×951 bounds, not the panel's 951×669.
- Nothing composites the inner display onto the framebuffer and no touch is
  routed to it.

Test trap: a VM restart's environment sync rewrote
`/usr/lib/libvphonefolddisplay.dylib` with the bundle's copy about a second
into boot, after the first SpringBoard and backboardd had loaded the pushed
build. Later SpringBoards ran stock code without any error. Re-push and
check the on-disk hash after every VM restart.

## 2026-10-28 night: dual-display spike, Stage 1 (compositing and touch)

**Render-server cloning does not reach this panel.** The first attempt
made the inner display the clone master and the LCD its clone
(`-[CAWindowServerDisplay addClone:options:]`; the options are
`disableOverscan`, `disableRotation`, `disableScaling`, `disableYUV`,
`noReplayScaling`, `replayContexts`). The clone registered (`LCD.cloneMaster`
= the inner display). The inner display was disabled and blanked by then,
and `VirtualDisplay::can_update` gates on a state bit; unblanking it gave
`enabled=1 isBlanked=0`, after which the LCD as its clone read
`enabled=0 isBlanked=1` and the paravirtual panel showed either black or
its last frame. Removing the clone restored the LCD. Not pursued further.

**SpringBoard compositing works.** `com.vphone.display.inner.show` puts a
window on Main above everything and, every 250 ms, keeps one `CALayerHost`
per visible window of every scene on the inner display, by
`-[UIWindow _contextId]`, ordered by window level (the way scene hosting
shows app contexts). `.hide` removes it and Main shows again. A test window
on the inner scene (`com.vphone.display.inner.pattern`: teal, a clock
ticking every second, a tap count) appeared live on the physical panel,
checked from the VM window's own framebuffer (`screencapture -l`), not the
guest screenshot, which renders Main's layer tree.

**Touch follows.** backboardd hit-tests the render tree, so a touch on a
hosted context goes to the process that owns it. Host taps at panel
pixels (500, 700) and (1500, 2400) reached the inner window's tap
recognizer at (166.7, 233.3) and (500.0, 800.0) points: exact, with no
forwarding code.

**Geometry.** SpringBoard's own display transformer gives the inner panel a
portrait interface mode (669×951, pixels 2007×2853; the 951×669 landscape
mode stays in `otherModes`), so the inner scene is 669×951 and on this
portrait-mounted panel it composites upright at scale 1. FoldDisplay's
transformer hook only changes Main.

Still open: the inner display carries only SpringBoard's bringup and
aperture scenes, so it has no home screen or apps of its own yet; showing
it is manual (no fold/posture wiring); it is only seen after a
SpringBoard-only restart. The guest screen also sleeps within seconds after
these restarts, so captures need a wake first.

### Which panel is Main on a real Duo (2026-10-28 night)

The iPhone19,4 device tree (`DeviceTree.v68ap.im4p` in the 27.1 restore)
answers it directly. Under `product`:

| Node | display-index | surface-type | display-rotation | Other |
|---|---|---|---|---|
| `display0` | 0 | 1 (`.cover`) | 0 | `Jindo` special region (the island), `has-prox` 1 |
| `display1` | 1 | 2 (`.inner`) | 270 | `BlankableRR` region and a `Fold` region |

The SoC has two internal display pipes, `dcp`/`disp0` and
`dcpsec`/`dispsec`; `display-crossbar0` routes only the external ports
(`dispext0`, `dispext1`). So the primary display (index 0, Main) is the
cover, and the inner panel is a second, simultaneously driven display
mounted at 270°: the topology this spike publishes.

PosterKit agrees. `PFCurrentDeviceClass` maps MG `DeviceClassNumber` through
a PosterFoundation table: 1 (iPhone) and 2 (iPod) → 0, 3 (iPad) → 1,
4 → 3, 9 → 2, 11 → 4, others → -1. The guest answers 0, the iPhone value,
and `PFContextSupportsDynamicRotation`'s `deviceClass == 1` is iPad. On an
iPhone only an auxiliary (non-main) display rotates its poster, so the
real Duo's landscape inner lock screen needs the inner panel to be the
non-main display.

`SBFStringForSurfaceType` gives 0 `.default`, 1 `.cover`, 2 `.inner`;
`SBFSurfaceTypeFromSSKSurfaceType` is the identity for 1–3. backboardd's
`BKSDisplayTraits.surfaceType` comes from `DeviceSurfaceType` in the
display's `extendedProperties`, which on this guest is supplied by
`FoldDisplaySurfaceProbe.m` (2 for the primary panel, 1 for the others), so
traits read back from the guest are not evidence of native roles. Nor is
`legacyMain (.inner)` in the resolver log, which is FoldDisplay's own
`vpSyncLogicalRoleResolver`.

For later: the inner panel's `Fold` region is `{0, 1335, 1878, 0}` in its
own pixels, which suggests a 1878-pixel-wide panel folding at row 1335;
this guest's 2007×2853 Main and the spike's 2853×2007 inner display were
not taken from the device tree.

### SpringBoard's own posture logic drives both displays (2026-10-28 night)

With the inner display published, backboardd now answers the device tree's
roles through `extendedProperties` `DeviceSurfaceType`: the primary panel 1
(`.cover`), the inner display 2 (`.inner`). FoldDisplay's SB-side
`vpLogicalSurfaceType` and `vpSyncLogicalRoleResolver`, which forced Main
to `.inner` for the single-display model, step aside while the inner display
is requested. SB-main then reads surfaceType 1 and the inner scene 2.

`-[SBDisplayContentModeCoordinator windowSceneDidConnect:]` is what calls
`-[SBFDisplayContentModeResolver startResolvingContentModeOfDisplayForWindowScene:]`,
and the inner display's bringup scene is never handed to it.
`com.vphone.display.inner.resolve` hands it over (once; the resolver's
`_displayProxies` is keyed by hardware identifier). The resolver then holds
`legacyMain` (`.cover`) and the inner display (`.inner`), and the hinge
picks the policy natively:

| `display.posture` | Prevailing policy | Cover (Main) | Inner |
|---|---|---|---|
| `open` (hinge 3, 180°, `.openFlat`) | `FoldingDual`, primary on `.inner` | `.auxiliaryContent` | `.primaryContent` |
| `closed` (hinge 1) | `FullyClosed` | `.primaryContent` | `.disabled` |

Closed, the panel shows SpringBoard's real cover lock screen and the VM
window is cover-sized. Open, the panel goes black at 0 fps: SpringBoard
turns the cover display off, as on a real Duo, and on this guest the cover
is Main, the only physical scanout, so the composited inner display has
nowhere to appear. SpringBoard stayed up throughout.

### Open: the cover is powered off below CAWindowServerDisplay (2026-10-28 night)

`com.vphone.display.inner.server-state` logs each render display as
backboardd holds it. Closed: primary `enabled=1 isBlanked=0`, inner
`enabled=0 isBlanked=1`. Open: the reverse. backboardd powers the panels
as a real Duo does, which on this guest leaves the only scanout (the
primary) off.

Swizzling `-[CAWindowServerDisplay setEnabled:]`/`setBlanked:` showed
neither is called for the primary when the device opens; the change comes
from below (QuartzCore has `CA::WindowServer::Display::set_power_state`
and `IOMFBDisplay::set_power_state_locked`). Re-enabling and unblanking the
primary through the original setters whenever the inner display was lit
did make the flags read `enabled=1 isBlanked=0` while open, but the VM
display still showed no frames (0 fps), so the power state underneath
stayed off. The experiment was removed. The next lever is either the C++
power path for the primary, or keeping SpringBoard's backlight host for
the cover on while the inner display holds primary content.

Separately, SpringBoard crashed three times while the posture changed with
both panels resolved: a Swift fatal error in UIKitCore
`ScrollEdgeEffectView.swift`, reached from `-[UIWindow
_sceneSettingsSceneRegionsDidChange:]` → layout. It restarts on its own;
the cause is not yet known.

### Open shows the inner display; touch reaches it but not its windows (2026-10-28 late)

- **Compositor:** a remote `CAContext` on the primary display (level 1e9),
  not a window of SB-main: open, SpringBoard gives the cover auxiliary
  content and takes SB-main's windows off screen. The context works in the
  panel's pixels, so hosted inner points are scaled by the point scale, and
  the fit is redone whenever the panel's size changes.
- **Panel power:** SpringBoard drives each panel through
  `-[CADisplayStateControl transitionToDisplayState:withCompletion:]`
  (state 1 on, 0 off; `_display_id` 1 cover, 7 inner); backboardd does not.
  The cover's state is the union of both wants, and the inner display's
  own state shows and hides the compositor.
- **Screen idiom:** `-[UIScreen _updateUserInterfaceIdiom]` gives the
  device idiom only to UIKit-main-like screens; the inner screen was -1,
  which UIKit's Swift idiom switch in `ScrollEdgeEffectView.swift` traps
  on during posture changes. The inner screen now takes the device idiom;
  no SpringBoard crash since.
- **Resolution:** a watch from SpringBoard's start hands the inner scene to
  `SBDisplayContentModeCoordinator`, so the fold button works without
  manual steps.
- **Touch:** `-[BKHIDDirectTouchEventProcessor
  _queue_displayUUIDForDigitizerService:]` (asked per event) reports the
  inner display while it is lit, and `_queue_addDigitizerStateForService:`
  (returns an object) creates the touch state under it. backboardd's hit
  test then finds inner windows (`windowServerHitTestWindow` names them),
  but SpringBoard's UIKit sends the events only to `_UISystemGestureWindow`
  and then "to windows: 0": touches do not reach the inner windows yet.

With the device open, the panel shows SpringBoard's own landscape lock
screen and home screen for the inner display, with the landscape poster.
