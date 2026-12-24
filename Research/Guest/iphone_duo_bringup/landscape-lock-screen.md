[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Landscape Lock Screen (2026-10-27)

## Active viewport touch mapping (2026-10-27)

The host display view keeps the physical Main framebuffer fixed while clipping the current Duo viewport. Input previously normalized against the full backing panel, so outer-screen taps could target hidden framebuffer coordinates. The VM view now derives a bottom-aligned active viewport from `activePanelPixels / screenScale`; mouse, trackpad, synthetic touch, and edge detection share that rectangle. Bundle `2.12.1-local.3803cc4d` was deployed to `duotest-m5`; real GUI clicks on the outer Settings screen and inner screen were accepted after switching without a restart. Focused `DisplayViewportTests` passed (2/2). Landscape rotation still requires broader edge and wallpaper regression before this issue is considered closed.

## No-restart native viewport roundtrip (2026-10-27)

On bundle `2.12.1-local.3803cc4d`, `display.posture` switched `open → closed → open` while SpringBoard PID stayed 37. Fresh `display.geometry` readback reported 669×951pt inner, 466×678pt outer, then 669×951pt inner, all at scale 3 with the same `SB-main` scene and no restart. Evidence: `Evidence/iphone_duo_no_restart_viewport_roundtrip_20261027.json`.

## Default landscape scene policy integration (2026-10-27)

The exact Duo path now enables the previously validated logical-role and per-scene status policies without once flags. These adapters preserve the single physical Main and only alter SpringBoard's native role/scene arbitration. Runtime validation is required for landscape orientation, status bar, wallpaper, and touch before treating the integration as accepted.

## Rotation arbitration refresh (2026-10-27)

The Duo inverse orientation map correctly resolves landscape-left to the inner panel's physical mounting, but publishing pose alone left SpringBoard at portrait. The existing native mapping/input/arbitration/actuation refresh notifications were therefore added to `display.rotation` after pose publication. A live notification sequence produced `display.geometry.bounds = 951×669` and `display.orientation = 90` with SpringBoard still running; formal daemon build/deploy and full touch/wallpaper/status regression remain required.

## Landscape wallpaper lease (2026-10-27)

Live diagnostics showed the wallpaper orientation pulse succeeded and then restored portrait after eight seconds, which recreated the black landscape band. The delayed restore is removed from the normal Duo path so the wallpaper remains on SpringBoard's current native orientation. Final screenshot and touch regression are required after deployment.

## Cover portrait, inner landscape posture (2026-10-27)

The Duo posture rule now matches the physical product: closed uses the 466×678pt cover in portrait; opening uses the 669×951pt inner configuration rendered as 951×669pt landscape (`interfaceOrientation=4`, `display.orientation=90`). The transition is runtime-only and keeps SpringBoard running. Evidence: `Evidence/iphone_duo_cover_portrait_inner_landscape_20261027.json`.

## Duo titlebar Fold Posture control (2026-10-27)

A Duo-only circular titlebar button now sits beside Home and cycles Closed, Book, and Open through the same `display.posture` RPC as the Motion Sensors › Fold Posture panel. Live CUA verification showed the button's accessibility value changing to Book and Open; fresh guest geometry remained the inner landscape viewport (`951×669` bounds, `669×951` configuration) and the real posture reply/hinge state changed accordingly.

## Lock-screen action glyph sizing (2026-10-27)

The oversized flashlight/camera glyphs share `UICoverSheetButton`. A system-level `layoutSubviews` adapter now scales only its child `UIImageView` glyphs to 0.82, leaving the lock-screen button circles and actions intact. Runtime installation was confirmed in `vphone-folddisplay.log`; a native screenshot request was made while the Mac host was locked, so visual pixel comparison still needs one unlocked-host capture.

## Host rotation state correction (2026-10-27)

The abnormal screenshot was caused by the host trusting stale `display.geometry.interfaceOrientation=1` while SpringBoard reported `display.orientation=90`. The host now reads the orientation endpoint first and uses fresh geometry only for viewport size, so window rotation, touch mapping, and notification/status presentation share the same landscape direction.

## Host landscape rotation verification (2026-10-27)

After a clean signed rebuild (`2.12.1-local.dc6752cc`) and reopening `duotest-m5`, live landscape readback was 90° with active bounds 951×669pt. The host window rotated horizontally, notifications became horizontal cards, the status battery/cellular region moved to the landscape right side, and real GUI taps hit flashlight and camera. Evidence: `Evidence/iphone_duo_host_landscape_rotation_20261027.json`. Wallpaper crop/black band remains separate.

## Glyph sizing follow-up (2026-10-27)

The first CoverSheet glyph transform was not accepted as evidence because the actual `UICoverSheetButton` layout callback did not yield a reliable glyph tree. Its guessed scale is removed from source; the next correction must use native Duo layout metrics rather than a hand-selected factor.

## FoldDisplay source maintenance split (2026-10-27)

The large guest hook source is now organized into include-only fragments: `StatusProfile.inc` owns status-bar provider/profile code and `WallpaperTraitsExperiment.inc` owns wallpaper traits code. The main file retains shared runtime state and constructor wiring. This is a source-only maintenance change; bundle admission and full build passed.

## CoverSheet native layout metrics (2026-10-27)

Static UIKit metadata shows `UICoverSheetButton` stores the glyph in `_contentView`, with `_image`, `_selectedImage`, `imageContentMode`, and `edgeInsets` controlling layout. A runtime hierarchy inventory while the guest was locked found zero visible instances through `UIApplication.windows`, so no arbitrary scale was deployed. Further work must capture the actual CoverSheet window/subtree or construction path before changing icon size.

## Real lock-screen quick-action layout (2026-10-27)

Runtime capture identified the actual Duo lock-screen path: `CSQuickActionImageGlyphView` inside `CSQuickActionsButton`. Native values were recorded from the initializer and final layout: button diameter 58pt, camera symbol scale 0.31648, flashlight symbol scale 0.368, 84pt button frame and 48pt icon image frame. Temporary diagnostics were removed after evidence collection; no arbitrary icon scaling is deployed.

## Wallpaper presenter frame correction (2026-10-27)

The landscape black band was caused by the poster presenter view retaining portrait dimensions. The wallpaper pulse now synchronizes the presenter view, container, secure window, and root view to 951×669pt and requests layout. Live presentation readback shows all four frames at 951×669 with identity transforms; the reasserted landscape screenshot fills the viewport. Evidence: `Evidence/iphone_duo_wallpaper_presenter_landscape_20261027.json`.

## QuickAction profile resolution (2026-10-27)

Runtime tracing reached the real SpringBoard QuickAction path. `CSQuickActionsButton` resolves `buttonDiameter=58`, `iconContentScale=1`, `iconImageSize=48`; `CSQuickActionImageGlyphView` receives camera `symbolScaleValue=0.31648` and flashlight `0.368`. These are native profile outputs. Temporary probes were removed after capture; the remaining icon discrepancy is now narrowed to the profile/trait selection path.

## QuickAction profile investigation continued (2026-10-27)

The actual lock-screen path is fully identified, but no standalone QuickActions profile resource was found in the simulator runtime. Native values remain `buttonDiameter=58`, camera scale `0.31648`, flashlight scale `0.368`, and button icon frame 48pt. Further work must identify the profile/trait selector before changing these values; arbitrary transforms remain disabled.

## Profile selection decoded; button metrics are size-driven (2026-10-27, rounds 4–9)

Nine probe rounds over `libvphonefolddisplay.dylib` (bundle builds
`2.12.1-local.fb48d760`…`98adc757`) decoded the whole selection chain. The
round-5 blind ivar crawl **crashed SpringBoard** on an unsafe-unretained
ivar; it was replaced by constructor-argument swizzling, which is safe and
reusable.

**Selection chain, from evidence.** `SBSDeviceDeterminedConfiguration` is
constructed by `SpringBoardUIServices+0x8D444` (runtime `0x1a7b67444`,
fbase `0x1a7ada000` = the unlinked base, slide 0). Disassembly of that
callsite shows the distinguishers are assembled there: base bits from three
boolean helpers (`0x4`, `0x40`), `enum==1 → |0x80`, `enum==2 → |0x100`.
Live constructions log `base=0 size={669,951} idiom=0 home=2
subtype=2034 distinguishers=0x104` (first, nativeBounds {2007,2853}) then a
family of `0x4` variants with nativeBounds {669,951}. Every instance
resolves `effectiveDeviceClass = 25`, pushed into
`CSProminentLayoutController setEffectiveDeviceClass:` from
`CoverSheetKit+0x23F08` (`0x1affb0f08`). The pure size classifier on the
live instance: `{669,951}→25, {951,669}→25, {466,678}→25, {428,926}→19`;
`_classForBase:zoom:` is the identity at zoom 0. So the effective class is
**screen-size-driven, not identity-driven**.

**Forcing class 19 does not move the buttons.** A file override
(`/var/mobile/Library/Caches/vphone-duo-layoutclass.override`, numeric)
rewrites the value in `setEffectiveDeviceClass:`. With 19 forced, buttons
stay 84×84pt with `iconImageSize {48,48}` at `{18,18}`: the button metrics
come from `CSProminentButtonsView._deviceSize {669,951}` →
`_buttonLayoutToUse`, not from the layout controller's class. The
controller class feeds the clock/date layout instead.

**Ground truth from the Apple Duo simulator** (B738069B, iOS 27.1): its
framebuffer is 2007×2853 = **669×951pt @3 — the same logical size as the
vphone guest panel**. At the same size the native Duo resolves the same
size-class row, and the consistent-state landscape lock renders the
flashlight glyph at ≈12×31pt inside the 84pt circle (37% fill) — visually
proportionate. The earlier "icons too big" reports came from inconsistent
orientation states (cover sheet composed for the other orientation,
`_actionsVisible = NO`, buttons placed at x=861 in a 669pt-wide portrait
scene — off-screen). In the pose-native landscape lock the buttons render
at (861,86)/(861,154) and are visible in pixel profiles (max 255 inside
the button boxes). The simulator cannot render headless: without
Simulator.app installed (this Mac has only Xcode CLI), `simctl io
screenshot` captures a black framebuffer; sim ground-truth needs the GUI
app or a different reference.

**Wallpaper state.** The lit landscape lock screenshot has zero
pure-black columns (wallpaper fills; the earlier right-side darkness is
the image itself). The portrait retainers are the live poster scene hosts
(`_UIScenePresentationView` ×2, `_UISceneLayerHostContainerView`,
`_UITouchPassthroughView`, all {669,951}) under
`PBUIPosterSceneLayerHostView`/`PBUIPosterFloatingView`; resizing them
(scenehost.sync, 8 nodes) changed no pixels — the visible layer is the
`PBUISnapshotReplicaView` path. `contentsRect`/`contentsCenter` are now
dumped for every node and are full-rect everywhere. The home-screen black
band (cols 0–243pt) is still unowned; the wallpaper-window deep dump
(`windows.inspect` now walks `_SBWallpaperSecureWindow` too) is captured
in `/tmp/duo-wallpaper/round5_windows.log` for the next correlation. A
portrait `SBSearchBackdropView {669,951}` sits inside the home window
tree at depth 8.

**Probe inventory now in the dylib** (all passive unless a notification or
override file is used): constructor-arg swizzle with raw-pointer callsite
logging; `setEffectiveDeviceClass:` logging + numeric override;
`contentsRect`/`contentsCenter` in tree dumps; wallpaper-window deep dump;
class-surface/ivar/mapping probes on a stashed config instance
(`effectiveDeviceClassForScreenSize`, `_classForBase:zoom:` 0–20).
Local artifacts: `/tmp/duo-wallpaper/round{4..9}_*.log`,
`r6_lock2.bmp`, `r9.bmp`.

**Open decisions.** (1) QuickAction: consistent-state metrics are the same
row a real Duo resolves at this panel size; accept them or supply a native
reference screenshot to compare against. (2) The home black band owner.
(3) Live-instance forensics beyond this needs frida in the guest, which
needs a `processes.spawn`-style vphoned RPC or bootstrap ssh first — no
arbitrary process launch exists today (`exec` runs the host-side CLI).

## Round-12 destabilization and rollback (2026-10-27 evening)

The visual-scale experiment (swizzling the glyph constructor arguments and
`CSQuickActionsButton iconImageSize`, factor from
`/var/mobile/Library/Caches/vphone-duo-buttonscale.override`) **crashed
SpringBoard into a launchd-throttled loop and drove the whole userspace
into jetsam memory pressure** (every daemon past its limit, `stacks+`
reports every 10 s, no SpringBoard in the process list — the user saw a
recovery-looking screen). Recovery, verified working: delete the override
files, roll the machine back to the last stable probe bundle
(`2.12.1-local.98adc757`) with `vm set-bundle --update-environment`, then
a **VM-level** restart (guest `system.reboot` is not enough: launchd keeps
the old SystemHook mapped when the deployed copy changed). After restart
SpringBoard runs (283 MB), the lock screen lights, and SB-side logging
resumes (delete the stale log first if another process recreated it
root-owned). Lessons: never hook `iconImageSize`-style hot getters with
per-call file reads; a SpringBoard crash loop starves the entire guest,
not just the shell; the rollback recipe above recovers in about five
minutes. Button-size conclusion unchanged: the metric row ignores the
determined device class entirely; before any further size work, decode the
native row statically (CoverSheetKit `_layoutButtons`) or take a native
reference screenshot instead of guessing factors.

## Glyph hook root-caused; zero-swizzle scaling live (2026-10-27 night, rounds 14–15)

The second boot failure (round 13, factor file absent, hooks passthrough)
disproved the "scaled metrics crash" theory. The discriminating round 14
(the same build with the glyph hook installation commented out) boots
SpringBoard normally — **installing the hook on
`CSQuickActionImageGlyphView` is itself the boot killer**: that class's
method list sits on a read-only page in its image (PKUI family), so
`method_setImplementation` faults at SpringBoard load and the process dies
before the UI exists; the guest then presents as the recovery userspace
(no SpringBoard process, "Device Recovery" running, per-daemon
jetsam-limit telemetry — that signature, identical across both failures,
is the recovery environment's normal shape, not a leak). Hooks on
SpringBoardUIServices / CoverSheetKit classes remain safe; per-image
writability decides. Rule going forward: **never swizzle classes outside
the proven-writable images**.

Round 15 replaces the hook with a **zero-swizzle live transform**:
notification `com.vphone.display.quickaction.glyphscale` reads the factor
from `/var/mobile/Library/Caches/vphone-duo-buttonscale.override`
(clamped 0.5–1.0) and sets `transform` on every live
`CSQuickActionImageGlyphView` (bundle `2.12.1-local.1e3bf1d8`, boots
clean). At 0.68 the flashlight glyph view renders ≈13.8×24.9pt (was
20.33×36.67). Iteration protocol with no reboot: write the factor file,
post the notification; a respring/relock rebuilds glyphs at 1.0 until the
notification fires again. The user's native-reference screenshot
(2853×2007 — same logical panel) defeated both vision and geometric
measurement (textured wallpaper); its single usable vision read put the
native circle in the 91–120px bucket, directionally confirming 84pt/252px
is oversized.

## Landscape wallpaper gate detour: second band eliminated (2026-10-27 night, round 16)

The pending dc7604a1 experiment ran first (wallpaper role hint on
`_SBWallpaperSecureWindow` via the traits once flag): installed cleanly and
the role was assigned, but the home black bands were unchanged — role alone
remains insufficient, consistent with the earlier flag-only result. The
portrait home screen was then measured **full-bleed (zero black)**,
proving the wallpaper content itself is fine and the defect is purely the
landscape composition.

New lever: a **caller-scoped `PF_IS_PAD_DEVICE` detour** (MISFixDetour on
the soft-linked C symbol). The replacement answers YES only when
`__builtin_return_address(0)` falls inside the implementations of
`supportsLandscapeWallpaperContents` /
`supportsLandscapeWallpaperContentsForDisplayConfiguration:` (IMP ranges
captured at install, +0x1000 window); every other caller gets the original
answer, so no pad behavior leaks system-wide. Installed beside the traits
experiment under the same `vphone-duo-wallpaper-traits.once` flag
(`vpInstallLandscapeWallpaperGateDetour` in WallpaperTraitsExperiment.inc,
bundle `2.12.1-local.6648b598`, ranges=2 detour=0).

Measured effect on the landscape home screen: the 226–242pt pure-black
band is **gone** and wallpaper coverage moved from x≈244pt to **x=72pt**
(content now spans 72–950pt, 879pt wide); the boundary at 216px is a
razor-sharp 0→255 step (a clip edge, not image content). Lock-screen
landscape re-verified full-bleed (0 black columns) — no regression. The
manual wallpaper pulse does not remove the remaining 72pt band, and no
view in any `UIApplication.windows` tree carries a 72/879 geometry — the
clip lives inside the wallpaper engine's remote CAContext content. The
root server scenes still report a **portrait FBScene** (frame 669×951,
`interfaceOrientation=1`, display mode "669x951@3x") while UIKit renders
951×669, so the engine still composes against a portrait surface; the
72pt inset is the residual of that mismatch. Home-screen style is
`_styleType: color` (gradient accent) with the image wallpaper visible —
variant metadata and the engine-side bounds are the next evidence targets.

## Remaining band deep-dive: painter is path-dependent and off-tree (2026-10-27 night, rounds 17–22)

Forensics past the 72pt band (bundles `f6c61f57`…`ad926933`):

- The presenter's full description names the inner chain:
  `PBUIPosterWallpaperRemoteViewController` (scaleAssertions home@1.0)
  → `PBUIPosterWallpaperViewController` → `PBUIPosterViewController`
  (`activeOrientation = Portrait`, `landscapeBlurEnabled = YES`,
  MercuryPoster `v68.colorB` home configuration). The inner poster
  controller composes portrait while SBWallpaperController holds
  `_orientation = 4`. The poster orientation surface was enumerated:
  `rotateToInterfaceOrientation:duration:` on the wallpaper VC,
  `setActiveOrientation:` / `willRotate` / `didRotate` on the poster
  controller. Driving them flips `activeOrientation` to 4 **with no pixel
  change** — the true compositor is the poster extension's own FBScene
  (settings portrait 669×951, mode "669x951@3x"), unreachable from the
  host side.
- Hiding the live scene hosts (9 nodes) changes nothing; hiding ALL
  presenter content nodes (hosts + replicas) returns the screen to the
  pre-gate two-band pattern — so the visible wallpaper alternates between
  the live remote render and the snapshot replicas depending on
  transition history, and **the snapshot images carry the gap baked in**
  (they snapshot the gapped live render). A horizontal affine on the
  wallpaper container and a `contentsRect` patch on the replica
  image views both produced zero pixel change in the states tried —
  the painting layer for the observed state was not the one patched, and
  which layer paints is path-dependent.
- The same gate+rotate sequence that reliably produced the single-72pt
  state in round 16 produced the two-band state on a fresh boot in round
  22 with the gate verifiably installed — confirming path dependence
  rather than a broken detour.
- Conclusion: the residual band is composited from the wallpaper render
  path outside SpringBoard's view trees (extension scene, portrait-anchored,
  feeding snapshot replicas). Productive next steps, in order:
  (1) productionize the round-16 ordering (gate detour armed at boot +
  rotation RPC's pulse sequence) and characterize which transition path
  lands on the 72pt state; (2) the root fix remains making the extension
  scene/​display mode rotate — the display-identity workstream;
  (3) live compositor introspection needs frida in the guest (extension
  process), which needs the `processes.spawn` vphoned RPC or bootstrap ssh.

## Cover-viewport switch regression on the latest build (2026-10-27 late)

While capturing the four inner/outer screenshot states on the freshly
installed **Release Launchpad** (built from source, signed with the
Developer ID team, helper self-healed to ready), the cover viewport
switch regressed: on `2.12.1-local.ad926933` (latest source), every
`display.posture closed/open` fails with "Duo logical viewport did not
reach the requested size" — from settled portrait, from landscape, and
after a clean respring (cover generations are requested and workspace
transitions run, but bounds never reach 466×678), and the failure is
bidirectional (open fails from cover too; after a reboot with a closed
hinge preference the machine stays stuck on the cover until an older
bundle opens it). Binding `2.12.1-local.3803cc4d` restores both
transitions immediately (closed 466×678 and back to 669×951 verified),
so the regression entered between 3803cc4d and ad926933 — the probe-round
folddisplay changes are the delta; bisect before productionizing any
cover-path change. Rotation while closed is refused by the current
posture policy (cover stays portrait, per the documented product rule).
`device.screen` width is stale across viewport switches — trust
`display.geometry`. Four-state captures and per-state poster probes are
archived in /tmp/duo-quads (inner portrait/landscape on ad926933; outer
portrait + refused-landscape on 3803cc4d).

## Orientation-map writer restored; cover application second layer open (2026-10-27 midnight)

The cover-viewport regression has **two independent layers**, both now
characterized:

1. **SB-main orientation map writer was gutted** —
   `vpExportNativeOrientationMapping` had been reduced to a log-only stub
   (the folddisplay source is untracked, so no git history marks when; the
   3803cc4d dylib still references the map path, ad926933 does not at
   all). vphoned's `vp_display_orientation_mapping` posts
   `com.vphone.display.orientation.mapping.request` and waits 150 ms for a
   fresh `vphone-display-orientation-map.json`; with no writer every
   posture/rotation settle that needs the map fails with "map
   unavailable"/"viewport did not reach the requested size". Reimplemented
   the writer in bundle `2.12.1-local.fdcb1d99`: publishes the validated
   schema (version/scene/pid/generatedUptime/available/persistentViewport/
   deviceOrientations/scale/surfaceType/viewportGeneration/
   interfaceOrientation/configurationBounds/coordinateBounds/bounds) on
   demand, at SB startup (2..12 s retries), and 0.15/0.6 s after every
   viewport generation change. Verified: `display.geometry` available with
   live bounds and persistentViewport=1.

2. **The viewport application itself still doesn't land on this source
   state.** With the map healthy, `display.posture closed` still leaves
   configurationBounds at 669×951: the resolver reaches
   `FullyClosed prevailing, primary on .cover`, workspace transitions run,
   `single viewport: requested cover generation=N` fires, but bounds never
   change. `vpRefreshMainTransform` iterates `vpObservedDisplayMonitors` —
   **empty in every recent boot** (zero "monitor init:" lines in the whole
   retained log), so the refresh is a no-op; the observation hooks install
   but never see an `FBSDisplayMonitor` init (monitors are created before
   the hooks land, or via other paths). The monitor/observation code is
   byte-identical (strings) between 3803cc4d and fdcb1d99, so the
   remaining delta is elsewhere — prime suspect is the default-on
   "Default landscape scene policy integration" window (doc: "runtime
   validation is required"), which predates my probe rounds and postdates
   3803cc4d. Next: binary-diff 3803cc4d vs current around
   vpSetCoverViewport/vpRefreshMainTransform, or bisect bundles between
   3803cc4d and the policy-integration builds (db26a8cc era) with the
   now-fixed map writer deployed (the map fix must ship in every test
   build — posture validation depends on it and masked earlier bisects).
