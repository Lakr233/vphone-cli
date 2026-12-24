[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Orientation trials: pose replay and viewport

**db26a8cc live inner screenshot-input matrix (2026-10-26):** exact bundle
binding and update-environment status0 verified. First rotation90 attempt
failed the two-second native settle deadline; no input matrix was accepted.
Explicit cleanup restored baseline. A fresh controlled trial with three more
seconds before the first rotation passed0/90/180/270. At each angle the upright
screenshot pixel(60,1050) delivered Home-window point(20,350), identically for
host tap and independent normalized fixed-panel injection. All16 Home touch
begin/end records match exactly. SpringBoard PID363/start1793023069.980664
remained unchanged across the matrix; cleanup then reconstructed baseline.
Evidence: Evidence/iphone_duo_inner_four_direction_touch_20261026.json.
This validates one near-edge point on the native inner panel, not full-area
coverage or outer-panel acceptance. The initial settle failure remains an open
startup timing issue; adding a test delay is not a production fix. Native
status and single-inner readiness remain controlled/default-off preparations.

**Outer baseline db26a8cc:** selected Closed via native Fold Posture UI and
restarted only duotest-m5. CADisplay1398x2034, main/UIScreen466x678@3 verified.
Native cover status lookup selected AxisAlignableSplitV68Cover, but screenshot
had no visible status content and a side-positioned Dock; this is NOT UI
acceptance. SB-main reports surfaceType0 rather than native cover1. First
near-edge touch reached Home at(20,100); later queued taps did not yield enough
observations to accept coverage. Next experiment should validate Main's cover
role before changing component widths. Runtime switching is still unproven.

Cleanup: removed the retired CADisplay displayType/pointScale promotion
implementation (owned virtual panel -> builtin), which previously triggered
cloning assertions. Stale one-shot markers are consumed and logged without
installing any hook. This does not remove UI-derived identity research or
change the one-physical-Main constraint.

Next bounded cover experiment uses the already traced extendedProperties ->
BKSDisplayTraits -> ShellSceneKit source path, with DeviceSurfaceType1 on
primary only. surface.cover has the same30-second lease as inner; generation
prevents an older lease timer undoing a newer test. Reconstructing SB samples
metadata for this diagnostic only; it does not prove live panel switching.

**c6f0cdbe cover-role result:** exact install/binding/environment bundle verified.
SB PID286 read surfaceType1 with466x678pt /1398x2034px, root/interface1.
The screenshot still has the side Dock and no visible status module. A lower
right host screenshot tap reaches(446,600) exactly, but is received by
SBWindowSceneAuxiliaryContentWindow. Thus correcting cover metadata alone
is insufficient for outer UI acceptance. Investigate native content-mode and
auxiliary-window ownership next; do not replace this failure with width hacks.
Evidence: Evidence/iphone_duo_cover_role_state_20261026.json and
iphone_duo_cover_role_incomplete_20261026.png. No live switch proved.

**Correction after pose + render-settle verification:** the previous
immediate screenshot was insufficient to declare cover status rendering
broken. Re-publishing fullyClosed/portrait after SB reconstruction selects
FullyClosed, Ready To Resolve YES, legacyMain cover applied/target
primaryContent WITHOUT adding a cover readiness override. A fresh original
Main status pulse followed by1 second settling shows native time and ring
battery/data visibly. Evidence: iphone_duo_cover_status_settled_20261026.png;
resolver detail /tmp/duo-cover-content-policy/runtime.log. Cover Dock remains
on the side; there is no supplied true-cover reference establishing that
layout as incorrect, so do not hardcode the inner Dock placement. Prior
auxiliary-window interception is not invariant: closed-pose trial lower-right
(446,600) reaches SBHomeScreenWindow/SBIconListView. Native status is still
pulse-only and runtime panel switching remains unverified. Next production
work must replay current fold pose after SB reconnection, wait for native
render state, and preserve separate native inner/cover profiles.

**Pose lifecycle implementation (runtime pending):** GuestFoldPose now observes
com.apple.springboard.finishedstartup and retries the latest actual pose at
0.5/1.5/3 seconds on a serial utility queue. Explicit posture/rotation requests
invalidate pending generations before publication and record the final SBS
readback afterward, including rollback on failure. Replay leaves hinge angle
untouched, skips already matching state, and only runs with an enabled hinge.
The existing boot ladder remains; this adds SB-relaunch handling rather than
making the boot snapshot permanently authoritative. Full VPhone build passed;
live closed/nonportrait replay and superseding-request acceptance still needed.

**290da141 runtime pose replay accepted:** installed/bound/environment version
matched. Two separate SB-only reconstructions preserved exact SBS pose:
closed + device1 and closed + device3; before/after orientation, hinge and
tabletop match. Final explicit closed/device1 restored. Evidence:
Evidence/iphone_duo_pose_replay_20261026.json. This proves lifecycle replay,
not runtime logical panel switching; overlapping-request timing remains a
separate validation case. No screen layout override was added.

**Runtime viewport reconciliation:** old vpUpdateRootSceneGeometry changed
only sb_hostedDisplayConfiguration + frame, whereas the later verified native
UI migration required both displayConfiguration and its hosted extension.
Update the same-Main viewport path to validate both setters before mutation
and publish the same configuration into both. Identity/render source remain
unchanged. This closes a concrete state inconsistency; runtime switch and
render/input geometry acceptance must still be re-run on native inner backing.

cf557df1 runtime preserved SB PID37 through669x951 ->466x678 ->669x951.
Cover scene type31, but UIScreen/global type32 and Home window669x951; image
clipped. IMPORTANT: paired configuration update did NOT execute: generated
setDisplayConfiguration: encodes its object class name, so the initial exact
encoding check rejected it. Corrected to the semantic NSMethodSignature
validation already used by vpSetUISceneConfigurations. This run therefore
cannot reject the paired-update hypothesis. Explicit inner restore completed.

**0cd9e242 paired update actually executed:** native settings transactions
updated all3 root scenes; scene sizing notified18 windows, changed15. Main,
UIScreen, Home-window/root bounds now roundtrip669x951 ->466x678 ->669x951,
SB PID37 unchanged. Cover rendering still fails: widget top clipped, overlapping
Dock, fixed physical2007x2853 backing has black unused area. Scene family31
changes correctly, while UIScreen/global families remain32. This confirms the
previously identified per-screen associated-object/global dispatch_once cache
boundary is now material for runtime switching. Do not overwrite cache slots
or hardcode widget sizes; the next experiment should re-evaluate native screen
classification from the active scene context and then verify native layout
invalidation. Evidence: Evidence/iphone_duo_paired_viewport_20261026.json and
paired_viewport_incomplete image. Explicit inner restore completed.

Native family cache experiment: consumed-once viewport-family marker installs
export-resolved per-screen/current-device lookup adapters. Only during an
explicit cover viewport lease, on the main thread, for exact SB-main/Main
screen, re-query SBHScreenTypeForDeviceAndDisplayContexts using that scene's
native device/display contexts. Other callers fall through; recursion guarded.
No associated-object or dispatch_once cache writes and no component dimensions.
Accept only native Duo31/32 results. Runtime call/visual acceptance pending.

**0d172c0d family experiment:** installed/bound/environment matched. Startup
screen detour0(OK), global detour2(Unrelocatable) — refusal preserved, not
bypassed. Same SB PID293 roundtrips. Cover families global32/screen31/scene31,
restored32/32/32. Thus native scene-context reclassification successfully
crosses the per-screen cache boundary, but global cache remains and visual
clipping/Dock overlap persists. No full-family or layout acceptance. Evidence:
Evidence/iphone_duo_viewport_family_20261026.json. Explicit inner restore done.
Next analysis must inspect the native global lookup entry and/or layout
provider lifecycle; do not guess a trampoline or overwrite dispatch_once data.

**Global entry relocation reveal:** symbol-backed disassembly of current
SBHScreenTypeForCurrentDevice starts ADRP/LDR/CMN/B.NE; fourth instruction
branches to its dispatch_once slow path, outside overwritten16 bytes. Extend
MISFixDetour with ordinary B.cond relocation: invert condition over existing
absolute x16 jump; preserve NZCV; reject conditions AL/NV, BC.cond and targets
inside overwritten region. No offset-specific patch or dispatch_once write.
ConditionalBranchRelocationTests.c checks all14 ordinary conditions with
positive/negative targets and rejection cases; native arm64 executes both
NE taken/fallthrough paths (22/11) successfully. Guest acceptance pending.

**c75a6a9a guest result NOT accepted:** exact deployment version matched;
consumed viewport-family marker installed both detours (screen0/global0).
Before entering cover transition, the first snapshot notification stalled,
and subsequent process/file RPCs also stopped responding. No fresh SB IPS
was present after recovery (latest remains210608). Stopped VM via Launchpad,
waited for stopped state, restarted without consumed marker: vphoned answered
in4s and file/device RPCs recovered. This is a hang, not established crash or
proof of a specific relocation bug. Native host branch tests do not establish
correctness of this complete guest call graph. Do not promote global adapter
to default. Need blocked-thread stack/targeted recursion evidence before more
changes; preserve /tmp/duo-full-family-recovery.log and failed trial outputs.

Hang follow-up: symbol-backed slow-path disassembly confirms global getter
branches to a dispatch_once helper; it does not itself establish recursion.
Add bounded raw append records around original trampoline and native-context
query (first24 calls), with PID/depth/stack addresses, no Foundation formatting.
This distinguishes original-getter blocking from context-query reentry without
rewriting caches or suppressing initialization. Runtime evidence pending.

Diagnostic refinement: record only the compiler-provided immediate caller
address instead of backtrace unwinding, avoiding loader/unwinder activity in
the suspected once-initializer path. Phase/depth remain the primary evidence.

**7afd766f trace + full-family runtime:** first24 global calls all show
enter-original -> returned-original32 -> returned-context32, depth1. Guest
screen/file RPCs remain responsive. Then same PID293 performs full family
roundtrip32/32/32 ->31/31/31 ->32/32/32 with native point bounds changing and
restoring. Prior hang did not reproduce; cause remains unresolved (do not call
it a proven relocation bug or a proven timing fix). Visual cover layout still
clipped/overlapping despite all family queries agreeing. Family-only root-cause
hypothesis is insufficient. Evidence: iphone_duo_all_family_roundtrip_20261026.

Next static candidate: SBIconController.listLayoutProvider is a native tail
call to ambientListLayoutProvider; the latter is retained state with a setter.
SBHDefaultIconListLayoutProvider exposes initWithScreenType and immutable
screenType, and SBIconListView has setLayoutProvider. These are evidence for
existing layout-object lifecycle investigation, not authority to force widget
sizes, reset Home icon arrangement, or swap arbitrary providers yet.

**Native layout lifecycle reveal:** SBHIconManager retains _screenType and
_listLayoutProvider. Its setScreenType:listLayoutProviderLayoutOptions:animated:
checks changes, constructs the native provider with that family/options, calls
setListLayoutProvider:animated:, then reaches rootFolderController/view/window/
windowScene and floatingDockViewControllerForWindowScene:. Use this existing
system manager entry after the scoped native scene-resize propagation. Preserve
layout options; use the scene's native31/32 result; verify method/ivar ABI and
exact SB-main/Home controller. No resetHomeScreenLayout or per-icon dimensions.
The same path restores the native inner provider on return. Runtime pending.

**afa31362 native layout lifecycle runtime:** first deployment was interrupted
when Launchpad exited; process inventory confirmed no remaining CFW task and
old environment version, then retry succeeded with exact bundle/status0.
Controlled switch retained SB PID292. Manager log32->31 creates native D76
provider, return31->32 creates D77. All3 family queries match. Cover screenshot
now shows complete widgets and reflowed icon grid without Dock overlap, unlike
family-query-only experiments. This is concrete native layout progress.
Remaining: physical2007x2853 screenshot contains active1398x2034 cover region
and black unused area; status pulse not enabled; host viewport/capture/touch
must follow logical extent before usability acceptance. Explicit inner return
completed. Evidence: iphone_duo_native_layout_roundtrip_20261026.json and
iphone_duo_native_cover_layout_viewport_20261026.png.

**Geometry source correction:** afa31362 cover device.screen still returned
669x951 despite live SB configuration/screen466x678. Do not base host viewport
on this Icli cached extent. Extend existing fresh orientation-map handshake
with canonical configurationBounds, coordinateBounds, scale, UIKit orientation
and viewport generation in the same main-queue record; expose display.geometry
as a read-only alias. Host physical framebuffer remains independently known.
Consumer integration and live snapshot acceptance pending.

**Host viewport coordinate implementation (runtime pending):** add shared
VPhoneDisplayViewport separating active canonical pixels from fixed panel.
Fresh display.geometry provides active bounds/scale/UIKit orientation. Socket
input converts upright cropped coordinates using active extent, then normalizes
against full physical panel. Full screenshot validates geometry before/after,
checks full upright image dimensions, and crops the rotated active rectangle;
legacy full-panel path remains when fresh geometry is unavailable. Four-angle
crop/input equivalence and invalid-bound tests passed (2 Swift Testing tests).
Native GUI clipping, transition generation validation and live touch/capture
acceptance remain outstanding; do not label windowed GUI accepted.

**ae8d0e56 cropped automation runtime:** install/admin authorization and exact
binding/environment confirmed. First preparation screenshot refused unstable
geometry; stable retry produced cover1398x2034 and restored2007x2853. Four
host screenshot pixel taps(60,300),(1338,300),(60,1800),(1338,1800) arrive at
UIKit points(20,100),(446,100),(20,600),(446,600). Baseline full-size old status
intercepts all; with native Main status pulse, three hit Home and upper-right
hits native status foreground. Cropped image has no unused black canvas.
Status content not visible in captured image; native GUI crop and rotated
viewport live acceptance remain pending. Inner return executed. Evidence:
iphone_duo_cropped_viewport_touch_20261026.json / iphone_duo_cropped_cover_20261026.png.

**Actual GUI touch failure reproduced:** CUA clicked the visible Settings icon
in the native VM window. UIKit received(388,703), correct for that icon, but
SBStatusBarWindow/STUIStatusBarForegroundView still covered669x951 and consumed
both phases. Thus prior pulse acceptance did not fix everyday operation.
Promote the verified original-Main native status profile to persistent startup
on exact hw.machine=iPhone19,4 only (manifest-gated library). Register finished-
startup plus bounded startup retries; keep existing single-Main/native-size
checks. Reconstruct status natively after viewport scene sizing. Legacy restore
notification refreshes the persistent profile instead of restoring the broken
fallback; other models retain original behavior. Runtime GUI acceptance pending.

**2f446502 persistent GUI acceptance:** exact bundle/environment deployed.
Initial update refused stale Launchpad disk holder; lsof no longer showed
that holder and retry succeeded. Without any main_status pulse, startup
selected persistent native inner provider and top-right time/ring displayed.
CUA clicked Settings in the actual VM window: point(387.6667,702.3333) hit
SBHomeScreenWindow/SBIconView instead of the former full-screen status view.
RunningBoard verified com.apple.Preferences PID323 foreground; visible Settings
rendered. A second actual-window click opened About. Evidence:
iphone_duo_persistent_status_gui_touch_20261026.json and settings screenshot.
This accepts default inner portrait GUI interception fix, not all touch modes
or outer/rotation/no-restart panel switching. Current guest remains usable in
Settings; no temporary status lease was needed.

**Native GUI viewport integration (pending runtime):** container now rotates
an active clipped viewport while retaining the full physical VM view at the
same scale/top-left anchor. Mouse AppKit conversion therefore still reaches
physical-panel coordinates. View orientation follows the enclosing clip turn;
pointer normalization accounts for active/panel ratio. Foldable window polls
fresh geometry, accepts exact native inner/cover extents within its backing,
and adjusts aspect ratio. Other guests retain full-panel extent. Native GUI
click/rotation/edge gestures still require live validation; automation-only
acceptance is not substituted.

**22357146 native GUI cover acceptance:** deployed exact version. During the
same SB process's controlled cover viewport the actual VM window crops black
unused backing and shows native cover Home with ring/time. CUA Settings click
hits Home SBIconView at(233,578); RunningBoard verifies Preferences PID343.
Settings fills active cover, and actual-window General-row click navigates.
Timed inner restoration exposed an additional gap: SB/window regained669x951
but already-open Settings retained cover-sized scene, leaving black area.
Re-entering cover fills it again. Need foreground application scene transition
propagation, not per-app hardcoded sizing. Explicit inner+Home restored.
Evidence: iphone_duo_native_cover_window_touch_20261026.json/settings image.

Application-scene propagation investigation: root SB scene frame update does
not resize existing foreground app scene. SBMainWorkspace exposes native
createRequestWithOptions:displayConfiguration: and requestTransitionWithOptions:
displayConfiguration:builder:. Request carries applicationContext/from/to
entities and layout coordinator; SBWorkspaceApplicationSceneTransitionContext
supports waitsForSceneUpdates and requested layout attributes. Add a separate
workspace.preview notification that ONLY creates the native default request
and logs current/request context/entities. It never finalizes/submits/runs a
transaction. Verify preservation of foreground state before a mutation trial.

b26933d4 preview runtime: native request factory succeeds for Main669x951,
but a newly created/unfinalized request has empty application context/from/to
entities even with verified Preferences PID310 foreground. No transaction
submitted. Static method review found the diagnostic read current layout from
the wrong object: SBLayoutStateTransitionCoordinator has no layoutState getter;
SBSceneLayoutStateProvider owns layoutState/previousLayoutState. Correct preview
to scene.layoutStateProvider.layoutState and include object classes/scene ID.
The earlier null does NOT prove absence of current native application layout.

c1ff6b18 current-state readback succeeded: SB-main layoutStateProvider holds
one primary element sceneID:com.apple.Preferences-default, full space,
maximized/system-managed sizing. Native SBLayoutElement exposes workspaceEntity
and layoutRole. Extend unsubmitted preview to copy that same single entity/
role into previous+target context, then invoke native local request finalize.
Static base finalize binds context.setRequest and context.finalize; no workspace
submission. Read from/to/layout after finalization before any transaction trial.
No app frame write, no app reset/relaunch.

265d61f3 finalized preview preserved primary sceneID:com.apple.Preferences-
default in both from/to and full-screen layout, but native default attributes
lost prior contentOrientation/interaction metadata. Preserve existing native
layoutAttributesForElement via setRequestedLayoutAttributes:forEntity before
finalization. Add separate controlled workspace.refresh submission: require
one application entity, primary role, identical from/to uniqueIdentifier,
unchanged current layout object/display configuration, and prior viewport
request generation. Call native executeTransitionRequest only after guards.
No per-app code/frame, relaunch or default-on submission. Runtime pending.

**a81fcd09 native app transaction runtime accepted:** exact installed/bound/
environment version. Both cover and return workspace.refresh submitted=1 for
same sceneID:com.apple.Preferences-default. Settings PID317 stays foreground
through all3 stages; SB geometry PID stays constant. Cover screenshot shows
narrow navigation layout; inner return shows full dual-column Settings without
prior black app region. Native layout attributes preserved. Evidence:
iphone_duo_app_scene_roundtrip_20261027.json + cover/inner_return PNGs.
This proves one same-app controlled roundtrip, not persistence/rotation/multi-
app acceptance. Next integrate guarded refresh into viewport completion and
expose persistent fold switching; retain one physical Main.

**Persistent fold integration (runtime pending):** exact Duo now installs the
verified family adapters by default with its native status profile. New apply.
cover/inner notifications enable persistent viewport (no45-second rollback),
coherent scene sizing, native icon-manager family change and guarded native
foreground-app refresh after scene propagation. display.posture posts desired
viewport and waits up to3s for fresh matching canonical bounds + persistent
flag. Startup/relaunch pose restoration republishes viewport. Host always boots
one2007x2853 Main, including closed boots; active cover remains1398x2034 crop.
Disable old fold blackout chrome on Duo and update Fold Posture explanation.
No second physical display, no runtime VZ resize. Native GUI/persistence/rotation
acceptance remains required; successful build is not goal completion.

**e4c3c421 formal control acceptance:** exact install/binding/environment.
Used native Fold Posture GUI Closed -> Open -> Book -> Open, no once markers
or diagnostic notifications. Closed466x678 remained persistent at least53.56s
after initial read (beyond old45s lease). Open/Book669x951. SB PID37 unchanged;
Settings PID306 unchanged and visually narrow cover/full dual-column inner.
Native icon provider and preserved-entity app transactions ran automatically.
Final control restored Open. Evidence: iphone_duo_persistent_fold_controls_
20261027.json plus persistent_cover/inner PNGs. Goal not yet complete: rotation,
repeat-cycle/relaunch/cold-closed restoration and retired-path cleanup remain.
