[Patch comparison](../0_binary_patch_comparison.md)

# iPhone Duo: native status and input log

Duo native-status follow-up (2026-10-26): native dynamic Duo session admission
is enabled although no Duo controller is in the 18 startup controllers.
SystemStatusUI's AxisAlignableSplit2007 factory matches native display width
and scaled camera exclusion geometry; do not infer that 2034->2007 width alone
fixes it. Added manifest-gated, default-off read-only status_provider.inspect
(native factory previews only; no screen/provider publication). Corrected
Duo inventory Class comparison and controller setup lookup. Runtime results
pending; generic status component visibility remains outside native acceptance.

Native status readback (3c7497fe): actual exclusion is a 125.333x36.667-point
pill; native factory selects DynamicSplitSmallIsland at both 2034 and 2007
reference widths. Width-only explanation rejected. Added isolated native
notch-size factory preview (no publication). Extended ten-second root-scene
orientation pulse to the exact approved UI alias only, requiring original
Main root and unchanged CADisplay backing. Native server actuation/rollback
under that alias remains pending runtime validation.

ca903010 runtime: isolated 2007-width + native notch-size (37x37) factory
argument selects AxisAlignableSplit2007, without publication. On the approved
UI alias the root server orientation updates 1->3 to match native arbitration;
landscape Home/Dock is visible. Explicit direction and identity restoration
verified, SB/BBD process start times stable, counts 1/6 unchanged. Persistent
rotation, correct native status rendering, and runtime inner/outer switching
remain unimplemented. JSON evidence recorded in Research/Guest/Evidence.

Status renderer verification: +[SpringBoard _statusBarClass] conditionally
selects STUIStatusBar_Wrapper using Speakeasy feature flags. Added only class
readback to the existing status inventory; no flag override, class selection
hook or live renderer replacement. Runtime class inventory pending.

ed4011db readback confirms live STUIStatusBar_Wrapper -> STUIStatusBar ->
DynamicSplitSmallIsland; feature-flag forcing is unnecessary. Added default-off
eight-second inner reference-metric lookup scoped to the exact owned UI alias
and screen. Original native factory must accept its 2007 profile. Real-screen
construction, hardware and window geometry are retained; original factory
restores before identity/component rollback. Visible native status result
pending; this remains a bounded experiment.

1ca946c8 live lookup did not reach accepted-reference selection; provider and
screenshot stay generic. Direction round trip and complete rollback verify
without process restart. Extend bounded classmethod inventory to the four
native factory levels and exact owned component construction/mounted reset,
with thread-local recursion/scope guards and conditional IMP restoration.
No C detour or physical/global Main override is added. Outcome pending.

Native status cache trace: UIKitMainLike, nonexternal screens use an embedded
_referenceBounds-keyed provider cache before factory entry. Add a native
non-MainLike UI-derived identity preview, using only an exact unpublished
configuration's thread-local identity substitution during native building.
Physical Main remains untouched; verify Main parent/CADisplay/geometry before
any separate explicit ten-second publication. Add actual target-screen cache
predicate readback. CoverSheet button geometry is included in common display
acceptance; no button-specific patch. Runtime preview pending.

User now explicitly authorizes true-device dimensions: acceptance becomes
2007x2853@3 (669x951pt), superseding custom678. Correct the shared Duo inner
boot profile from2034 to2007 pixels. Native-size tests must use native Home
classification, without the custom678 classifier adapter. The independent
non-MainLike native UI identity preview passes with original Main parent and
same CADisplay; physical Main remains unchanged. Control Center and CoverSheet
join unified layout acceptance; no independent UI scaling is added.

71240384 native-size boot verifies2007x2853@3, FBS/UIScreen669x951 and native
D77 classification without custom678 mapping. Nonembedded UI migration reaches
native factory but selects Fallback, not Duo; rollback/process stability pass.
Wallpaper remains portrait-only; status/glyph/Control Center acceptance open.
Touch now takes priority: right/center/bottom input attempts did not launch
visible targets, including a clean rot0 boot. Added read-only HID geometry
inventory and default-off15-second UIKit touch observation (unchanged event
forwarding, bounded logs, restored original IMP). Both panels' actual hit ranges
remain unverified. No controller/button scaling patch is introduced.

Native input trace e237688b proves expected pixel/3 coordinates across inner
right/bottom regions; all are intercepted by STUIStatusBarForegroundView.
HID touchscreen is present/integrated with four contacts and0..32767 X/Y.
Correct read-only registryID ABI to SDK CFTypeRef/CFNumber (initial IDs invalid;
input untouched). Add owned-alias native phone-idiom inheritance/trait
propagation with verified restoration, plus foreground/status frame readback.
Actual Duo rendering, normal Home hit delivery and both-panel acceptance
remain pending; no coordinate/button/window scaling workaround is added.

2dc1eacf shows idiom field0 but trait collection remains-1 and Fallback persists.
Use native _updateTraits before trait propagation. Complete reversible native
component-window handoff: deactivate distinct old-profile window after new
component connects; hide own replacement before disconnect and restore/verify
old visibility. Native default bar frame is54x951 atx615; actual foreground
still covers entire669x951 and intercepts touches. Added window-role tracing;
no frame/hitTest/input remap. Runtime result pending.

bf9002f1 verifies published phone traits0, real native AxisAlignableSplit2007,
compact right-top foreground bounds and restored SBIconView hit delivery.
Visibility/component/idiom rollback pass, but logical-screen status data is
empty. Add constructor-armed, default-pass COW lookup adapter on exported
STUIStatusBarGetVisualProviderClassForScreen; an explicit8s reference-metadata
pulse retains original Main/UI identity/wrapper/data channel and native
selection, bypassing embedded cache only on an isolated lookup argument.
No fabricated values/classes or geometry changes. Runtime result pending.

f3d69e48 native lookup succeeds but renderer remains cachedDynamic; resetVisualProvider
only clears region/item/alpha dictionaries. Correctly clear class cache toNil
and call native reinitializeStatusBar; preserve original actual provider for
verified rollback. No explicit chosen-class assignment. Add read-only host
socket display.geometry and richer touch orientation/type/coordinate traces
for user's post-rotation offset report. Portrait mapping alone is not full
panel/rotation acceptance; no unmeasured input remap is introduced.

64a73aa0 ordinary rotation90 is refused while SBS pose3 remains pinned; no
actual landscape was reached. Host/VZ/capture remain2007x2853; both touch paths
agree in portrait. Add fresh native SB inverse-map bridge and iPhone19,4-only
synchronized SBS pose/gravity rotation, preserving hinge/tabletop and existing
logical AX request; owned-state rollback and old-model behavior retained.
Cover/inner regression matrix added. No generic gravity mapping or host input
transform changed. Rotated acceptance remains pending.

FoldGuard crash correction: real21:06:04 startup IPS PID294 is PAC_EXCEPTION261
in objc_msgSend(retain) from vpGuardedCopyRender+84 during native render commit.
The id-return guard ARC-retained an unmanaged C++ render-layer pointer. Change
return/original-call types tovoid*, validate native pointer/GPR ABI, retainNULL
exception behavior, add non-ObjC pointer regression fixture and bounded actual
nonnull forwarding log. Native deployment/startup acceptance pending; new
geometry experiments paused. Sanitized crash evidence saved.

76b6ff90 FoldGuard validation:7 host fixture checks and full build/admission
pass. Real guest ABI ^v36@0:8^v16I24^I28 accepted. Boot plus two controlled
SpringBoard first-commit reconstructions show no new IPS; existing invalid-name
exception fallback remains operational. Non-null path regression is proven
in host fixture, not yet observed in these guest launches.

Crash-fixed native pose isolation reaches90 degrees (scene4, host-90) before
AX is called; subsequent same rotation succeeds. Avoid racing fold transition:
Duo waits for native UI receipt after pose/gravity and uses native rollback;
ordinary-device AX behavior retained. Logical reply fields stay consistent
with the verified receipt. Multi-angle/runtime hit verification pending.

86eea0ac achieves true90-degree UI and host-90 with mapped pose1/gravity0;
raw host/guest injection points agree. Fix confirmed socket contract mismatch:
full screenshots are upright JPEGs but tap/swipe used fixed portrait pixels.
Shared inverse transform now covers windowed/headless input and both Duo sizes,
with current guest orientation/live VZ dimensions. Native-settle-first AX
reassertion refreshes screenshot/pointer caches. Focused four-direction tests
added; full live screenshot-coordinate acceptance pending.

Remove unconditional near-edge coordinate snapping from host touch dispatch:
ordinary clicks must preserve their requested point. Native edge flags and
explicit snappedScrollStart home gestures remain. Full-screenshot inverse
mapping plus near-edge runtime matrix will verify the combined correction.

Same default-off original-Main lookup now accepts only the two canonical Duo
panel bounds and verifies native AxisAlignableSplitV68Cover selection on outer
466x678, alongside proven inner2007 profile. Outer live acceptance pending.

Duo db26a8cc inner input runtime checkpoint: four orientations now deliver
upright screenshot pixel(60,1050) to Home point(20,350) through both host and
native fixed-panel input paths, with unchanged SpringBoard process. Evidence:
Guest/Evidence/iphone_duo_inner_four_direction_touch_20261026.json. Initial
rotation settle timeout still requires investigation; outer panel/full-area
coverage and persistent native status remain unaccepted. No new binary patch
was introduced for this checkpoint.

Duo cleanup: removed the rejected virtual-panel-to-builtin CADisplay type and
scale override; constructor now only discards its stale marker. Outer baseline
has correct1398x2034 pixels but surfaceType0 and failed visual status/Dock
acceptance. Native cover role1 remains the next verification target.

Bounded cover-role verification: extend the existing backboardd primary-only
DeviceSurfaceType probe to native cover1 via surface.cover. Retain30-second
rollback, original identity/mode/count, and guard older rollback timers by
lease generation. Orientation-events probe remains inner2-only. No secondary
CADisplay or runtime mode mutation. Runtime acceptance pending.

c6f0cdbe runtime: primary cover1 reaches SB-main at native466x678, but native
outer UI remains incorrect (side Dock, invisible status, auxiliary window
receiving lower-right touch). Role-only hypothesis is insufficient. Keep the
cover probe default-off; no new always-on behavior is accepted from this test.

Cover acceptance correction: explicit closed pose after SB reconstruction
makes native FullyClosed policy ready and primaryContent without a readiness
patch. Main cover status is visibly rendered after1-second settling (earlier
instant screenshot was premature). Keep native cover layout distinct from
inner; side Dock lacks a true-cover comparison. Status remains pulse-only.

Duo lifecycle: vphoned captures actual completed pose readback and replays it
on SpringBoard finishedstartup with generation cancellation. This addresses
observed unknown pose after SB-only relaunch; no new binary patch or geometry
override. Built, not yet guest-validated.

290da141 pose lifecycle runtime: closed/device1 and closed/device3 survive
separate SB-only reconstructions with identical SBS readback. Final closed/
device1 restored. Evidence in Guest/Evidence/iphone_duo_pose_replay_20261026.json.
This acceptance is pose lifecycle only, not the remaining live display switch.

Duo same-Main viewport: pair root scene displayConfiguration with
sb_hostedDisplayConfiguration and frame, validating both native setter ABIs
before mutation. Derived from the already verified UI migration path; no new
identity or CADisplay mode. Runtime acceptance pending.

cf557df1 paired-update test was blocked by an overly strict generated-object
ABI check, not a native setter failure. Correct to semantic object-argument
validation. Same-process dimension roundtrip verified, rendered cover still
clipped; rerun required before evaluating the paired-update implementation.

0cd9e242 live paired-configuration acceptance: root/Home bounds switch both
ways,15 window frames update natively, SB PID unchanged. Rendering not accepted:
scene family31 versus cached UIScreen/global32 during cover. Native family
cache/re-evaluation and backing/capture/input viewport remain unresolved.

Duo default-off viewport-family experiment: native context reclassification
at exported SBH screen/global lookup boundaries, scoped to active same-Main
cover lease. Preserves original paths otherwise, with recursion guard; no
cache memory edits or hardcoded component layout. Runtime pending.

0d172c0d runtime: screen lookup adapter accepted, global adapter safely
refused Unrelocatable. Cover screen/scene31 versus global32; rendered layout
still invalid. Same-process return to inner32 verified. Default-off experiment
only, no global relocation guard bypass.

MISFixDetour bounded B.cond support for the revealed global-family prologue:
ordinary conditional branch relocates through inverse condition + absolute
jump; overwritten-range destinations and AL/NV/BC.cond remain rejected.
Native host taken/fallthrough and condition/destination tests passed. Shared
helper affects future admitted detours; complete build/runtime checks pending.

c75a6a9a global adapter experiment failed runtime acceptance: both hooks
installed but pre-transition diagnostics/RPCs stalled. No new SB crash report.
VM recovered after restart without the consumed experiment marker. Host
relocation tests remain limited evidence; global experiment stays default-off
pending hang diagnosis. Goal not achieved.

Global-family hang diagnostic adds bounded raw entry/return/stack records to
the existing default-off experiment; no behavioral bypass. Static slow path
confirmed dispatch_once; actual blocking location remains unproven.

7afd766f runtime: both global/per-screen native reclassification work; all
families32->31->32 with unchanged SB PID293. Raw trace shows first24 calls
return normally depth1. Prior hang not reproduced, cause unresolved. Visual
layout still invalid, so family-query coherence alone is not sufficient.

Duo controlled viewport now invokes the revealed native SBHIconManager
screen-type/options setter after scene sizing, updating its retained layout
provider and native downstream consumers. Scoped SB-main only, unchanged
layout options, scene-derived family31/32, no icon-model reset. Runtime pending.

afa31362 runtime: native SBHIconManager family32->31->32 and matching native
providers, same SB PID292. Cover widgets/grid reflow, Dock no longer overlaps.
Remaining physical-canvas black area/status/host viewport-input integration;
not end-to-end panel switching acceptance. Inner restored.

Duo geometry diagnostics: expose fresh SB main-queue configuration/coordinate
bounds, scale, orientation and viewport generation through display.geometry.
Avoid stale device.screen extent for forthcoming host viewport/input work.
No rendering or input behavior changed by this diagnostic addition.

Duo host automation viewport geometry separates active extent from physical
HID backing; cropped screenshots and inverse input use the same four-angle
transform. Two focused geometry tests pass. Native GUI integration and guest
runtime acceptance pending; no new binary patch.

ae8d0e56 live automation: cover screenshot1398x2034, inner restored2007x2853;
four edge screenshot points map exactly to expected UIKit points. Native
status pulse removes full-screen interception (three Home hits, one actual
status-region hit). GUI/rotation/persistent status acceptance still pending.

Duo persistent native Main status: actual GUI click confirms full-screen old
status intercepts correct coordinates. Enable verified native profile at SB
startup only for iPhone19,4, with bounded readiness retries and native refresh
after logical viewport sizing. No hitTest override or arbitrary view frames.
Build/runtime validation pending; this promotes the existing gated patch.

2f446502 persistent status runtime: no pulse, real GUI Settings icon click
hits SBIconView and opens verified Settings; further GUI About navigation
works. Native ring/time visible. Inner portrait GUI interception fixed;
outer/rotation/viewport integration still pending.

Duo native window integration: clipped active viewport around fixed physical
VM view, fresh logical-size polling and enclosing-rotation input mapping.
Host-only change, pending live GUI acceptance. No physical VZ resize.

22357146 native GUI viewport: cropped cover Home and real mouse Settings click
accepted, plus Settings General navigation. Timed inner restore leaves existing
app scene at cover size; app-scene transition propagation still required.
Not complete runtime inner/outer usability. Explicit inner Home restored.

Duo read-only workspace request preview added to investigate system-level
foreground app resizing. Native factory + context/entity readback only; no
transaction execution, no per-app frame patch. Runtime preview pending.

Workspace preview correction: fresh unfinalized request has empty entities;
no transaction run. Current layout must be read from scene.layoutStateProvider,
not transition coordinator. Diagnostic corrected; runtime readback pending.

c1ff6b18 live layout provider identifies the single primary Preferences scene.
Unsubmitted preview now populates identical native previous/target entities
and locally finalizes to verify preservation. No transaction submission.

Native app-scene refresh experiment preserves current entity/role and native
layout attributes, validates from/to identity and unchanged state, then uses
executeTransitionRequest under explicit workspace.refresh notification only.
Finalized preview identity preservation verified; submission runtime pending.

a81fcd09 live workspace refresh: same Settings PID317/scene ID retained through
cover narrow -> inner dual-column layouts; both native transactions accepted.
Prior stale app size on return resolved in controlled trial. Persistent switch
integration and rotation acceptance remain outstanding.

Persistent Duo fold integration: native family/status default initialization,
nonexpiring apply viewport controls, automatic guarded app transaction refresh,
pose RPC fresh-bounds acknowledgement and boot/relaunch replay. Host always
uses inner-sized physical backing and crops cover; old blackout chrome disabled.
Build passed before UI-copy cleanup; full runtime acceptance pending.

e4c3c421 formal Fold Posture GUI drives persistent cover/inner/Book without
VM/SB/app restart: SB37, Settings306 stable; correct native dimensions and
visible app layouts. Cover holds beyond45s. Open restored. Broader acceptance
and research-path cleanup pending.

Default Duo rotation still refuses with logical scene surface0. Added default-
off one-shot native-size SB-main surface role adapter (inner2/cover1), preserving
physical CADisplay/resolver identity and all unrelated scenes. Runtime pending.

604ff90e role experiment not accepted: native mapping and masks update, but
scene4 disagrees with legacy orientation and wallpaper/status transforms.
Exited one-shot experiment and restored default inner. Keep default-off.

Rotation diagnostic: retarget existing default-off native per-scene status
policy to native669x951 for combination with now-verified native Axis profile.
No default enablement or per-window angle assignment. Runtime pending.

Combined rotation trial revealed scene.inner versus resolver default/unknown
content mismatch. Default-off logical-role probe now updates the existing
single Main proxy via native setter/resolution with matching size-derived role.
No auxiliary-window hiding or touch interception override. Runtime pending.

985fa8f7: coherent logical role restores primaryContent; landscape GUI Settings
launch and rotation90 RPC succeed. Home wallpaper/time still missing, so no
default promotion. Point trace expired and is not touch-coordinate acceptance.
Recovered default persistent inner afterward.

Read-only presentation diagnostic compares scene/embedded status data providers
and native cloak flags plus wallpaper activation/window state. Targets remaining
rotation time/wallpaper issue without forcing visibility or data. Pending live.

Native presentation comparison finds separate servers for scene versus embedded
bar, not an in-process cloak flag. Added bounded original-Main server binding
probe with native setters and restoration, only within logical-role experiment.
No default behavior change; build/runtime validation pending.

f0609c2b data lease was refused before mutation, not a negative data-channel
result. Add precise preflight reasons and semantic object-setter ABI checks;
verify restore readback. No default enablement.

c2f9d947 proves old embedded server has nil client, so proposed active-server
handoff precondition is false. Removed that unused pulse path, retained richer
read-only item/registration diagnostics. No default behavior change.

4ce7a072 rules out homeItemsDisabled: visible scene client registered with
normal flags; old embedded client hidden/unregistered. Add default-off native
registration refresh plus data/parts diagnostic, no fabricated values.

419bdab4 native re-registration did not restore missing time data. Added source
aggregator/provider diagnostics and scoped native time subscription refresh.
No fabricated clock value or visibility override; default path unchanged.

750ccd86 upstream time differs normal versus experiment despite false cloak
flags; native timer refresh ineffective. Add formatter/date observation and
narrow constructor-only Main override to one query. No default enablement.

Time diagnostic: identical normal/experimental date formats did not explain
empty cache. Add bounded pass-through native update trace and formatter-output
readback under existing one-shot role experiment. Default path unchanged.

Native callback trace narrows time failure to empty callback input despite
valid getter/formatter output. Add input type versus provider-current-date
observation. No data substitution or callback behavior change.

457e820d native minute callback carries NSDate with empty description versus
valid current getter; type mismatch hypothesis excluded. Add numeric interval
and underlying provider observation only. No date replacement.

Native minute date +inf traced to detached reference view -> nil screen ->
1/0 FPS. Scoped experiment selects existing native nil-reference scheduling
branch during registration/tick, preserving weak-slot semantics/restoration.
No timestamp substitution, cadence guess or default enablement. Pending live.

4e40b3b6 actual installed clock fallback verified: detached wrapper/nil screen/
FPS0 takes native nil-reference path, finite date notifications and visible
minute time restored. Fixed missing constructor installation discovered via
unchanged hash/unused warnings. Initial renderer data timing and wallpaper
remain incomplete; no default role/scene-policy promotion.

Native status initialization now requests existing native data as well as
layout refresh; bounded retry for empty initial renderer data. Separate default-
off wallpaper controller rotation pulse uses scene direction and native restore.
No timestamp, wallpaper image or manual window-frame replacement.

Wallpaper pulse exposed stale direction, not valid fix. Native legacy landscape
gate is PF_IS_PAD_DEVICE; default-off Main-inner container scope now asks existing
per-display capability API, preserving native result. No image/frame override.
Runtime pending; production default restored.

69f677e2 global/per-display wallpaper support bothfalse; removed ineffective
adapter. Added one-process exact TraitsArbiterWallpaperTokyoDrift flag probe
under separate once marker, leaving all other queries native. Default-off,
no on-disk feature override. Runtime pending.

7eda0424 feature override activates native traits path but wallpaper still
fails, including bounded real-Main inner metadata comparison. Add read-only
participant/delegate/remote-view evidence; no further default enablement.

Wallpaper managed-role gap verified: allowed delegate, no participant. One-shot
probe supplies the same native wallpaper role hint before visibility on exact
Main-inner wallpaper subclass, leaving native registration/geometry in charge.
No default enablement or manual wallpaper frame. Pending live.

### 2026-10-27 Duo active-viewport input mapping

The host VM view now derives its input geometry from the active Duo viewport (`activePanelPixels / screenScale`) and the bottom-left clipped viewport origin. Mouse, trackpad, and synthetic touch events therefore use the same visible outer/inner rectangle while the fixed backing framebuffer remains available for rendering and screenshot crop. This closes the path where outer-screen touches were normalized against the hidden 2007x2853 backing surface.

> **Duo landscape integration (2026-10-27):** The previously one-shot logical-role and per-scene status policies are now enabled for the exact `iPhone19,4` Duo default path. They retain one physical Main and native framebuffer modes while allowing the native scene orientation/status arbitration to see the active inner role. Build/admission passed; runtime rotation and wallpaper acceptance remain under validation.

> **Duo rotation arbitration refresh (2026-10-27):** `display.rotation` now publishes the native pose and immediately emits the existing mapping, input, arbitration, and actuation refresh notifications before waiting for SpringBoard's scene receipt. Without this sequence, the pose changed but `display.orientation` stayed portrait; with it, the running scene read back landscape bounds `951×669` and orientation 90 without restarting SpringBoard.

> **Landscape presentation follow-up (2026-10-27):** The live rotation path exposed a delayed wallpaper rollback: `vpPulseNativeWallpaperOrientation` restored portrait after eight seconds, recreating the black landscape band. The rollback was removed for the normal Duo path; wallpaper now follows SpringBoard's current native arbitration, while clock refresh remains tied to the same orientation sequence.

> **Duo Fold Posture titlebar control (2026-10-27):** Foldable VM windows now expose a Duo-only circular control beside Home. It cycles `closed → book → open → closed` through the existing `VPhoneGuestControl.setFoldPosition` / `display.posture` path, mirrors the same fold-position callback used by the Fold Posture panel, and updates its accessibility value/tool tip after each accepted reply.

> **CoverSheet lock glyph scale (2026-10-27):** Runtime class enumeration identified `UICoverSheetButton` as the shared lock-screen action button class. The Duo path now wraps its native `layoutSubviews` and applies a 0.82 transform only to child `UIImageView` glyphs; the circular button container and action handling are unchanged. The hook installed successfully on `duotest-m5` (`cover sheet glyph scale: UICoverSheetButton UIImageView scale=0.82`).

> **Host rotation authority correction (2026-10-27):** Duo `display.geometry.interfaceOrientation` can remain portrait while the authoritative `display.orientation` endpoint is already landscape because the inner panel uses an inverse native mounting map. The host orientation poll now prefers `display.orientation` and uses geometry only for active bounds, preventing a portrait host window with sideways notifications/status content.

> **Glyph sizing correction (2026-10-27):** The initial `UICoverSheetButton` transform experiment did not produce a reliable layout callback/readback, so the guessed scale was removed. The current source retains only a recursive native layout probe; no arbitrary glyph scale is accepted until Duo's actual constraint/bounds metrics are observed.

> **FoldDisplay source split (2026-10-27):** `libvphonefolddisplay.m` was reduced from the monolithic implementation by extracting the status-bar provider/profile section into `FoldDisplay/StatusProfile.inc` and the wallpaper traits section into `FoldDisplay/WallpaperTraitsExperiment.inc`. The files are include-only implementation fragments copied from the original source; no new runtime target or duplicate dylib is introduced. A full VPhone bundle build passed after restoring declaration-order bridges for the existing monitor/diagnostic helpers.

> **Split recovery (2026-10-27):** After an interrupted edit temporarily left declaration-order bridges incomplete, the status and wallpaper include fragments were restored with explicit shared helper declarations. The source now builds cleanly again; the split remains source-only and the existing runtime bundle was not replaced by this maintenance pass.

> **FoldDisplay module split (2026-10-28):** The two include fragments are gone. `libvphonefolddisplay.dylib` now builds from thirteen `FoldDisplay<Section>.m` translation units plus `libvphonefolddisplay.m`, which keeps only the constructor (backboardd probes, SpringBoard hooks, the `com.vphone.display.*` notification registry, then the display pipeline observation). State shared across files is declared in `FoldDisplayPrivate.h` under `#pragma GCC visibility push(hidden)`; everything else stays `static`. The export table is unchanged (only `VPhoneStatusScreenPreview`), no patch or hook changed, and on duotest-m5 the split and pre-split builds gave the same install log and the same rotation/fold results.

> **QuickAction glyph scale made layout-proof (2026-10-28):** The button lays out its glyph with `setFrame:`, which undid the glyph transform whenever a layout pass followed the walk. Each `CSQuickActionImageGlyphView` now moves to a runtime subclass (`VPhoneQuickActionGlyphView`) whose `setFrame:` keeps the transform, and both glyphs take one factor, 0.70 of their native layout size (flashlight 14.2x25.7pt, camera 24.3x18.4pt, matching a real iPhone Duo screenshot), replacing the 16pt-long-side and 0.82 targets. The glyph class itself is still not modified.

> **Duo inner display spike, Stage 0 (2026-10-28, branch spike/duo-virtual-inner, opt-in marker):** `libvphonefolddisplay.dylib` adds a 2853x2007 `CAWindowServerVirtualDisplay` in backboardd, tagged `unknown` (65536), and in SpringBoard reports it as CADisplay type 0 everywhere except inside `-[FBSDisplayConfiguration _initWithImmutableDisplay:originalDisplay:isMainDisplay:assertIfInvalid:]`, where it is type 4 (always-connected, not UIKit-main-like). BacklightServices and SpringBoard's embedded-scene gate both require type 0; FrontBoard's cloning source requires that only Main be main-like. Result on duospike-inner: always-connected `{Main, Unknown[7]}`, inner scenes on `Unknown[7]`, PosterKit `DISPLAY_TYPE_AUX` with dynamic rotation, SpringBoard stable. Details in `Research/Guest/iphone_duo_bringup.md`.

> **CoverSheet native metrics probe (2026-10-27):** Static UIKit analysis of `UICoverSheetButton` identifies `_contentView` (`UIImageView`), `_image`, `_selectedImage`, `imageContentMode`, and `edgeInsets` as the real glyph layout inputs. Runtime inspection of `UIApplication.windows` while locked found no live `UICoverSheetButton` instances, so no scale was applied. The source now records the native metrics entry points and live hierarchy count; a guessed transform remains disabled.

> **Native Duo quick-action metrics (2026-10-27):** The real lock-screen classes are `CSQuickActionImageGlyphView` and `CSQuickActionsButton`, not `UICoverSheetButton`. Runtime SpringBoard evidence captured native initializer values: button diameter 58pt; camera symbol scale 0.31648; flashlight symbol scale 0.368; button frame 84pt with icon image frame 48pt. Temporary lifecycle/metrics probes were removed from the source after capture; no guessed scale or transform is shipped.

> **Duo quick-action profile evidence (2026-10-27):** The real initializer path supplies button diameter 58pt and per-symbol scales (questionmark 0.368, camera 0.31648, flashlight 0.368). `CSQuickActionsButton` reports iconContentScale=1, iconImageSize=48pt, and native iconImageFrame 48pt inside the 84pt button. These values are now the authoritative runtime baseline; all temporary probes were removed and no guessed scaling is shipped.

> **QuickAction profile resolution (2026-10-27):** The native `CSQuickActionsButton` class method and glyph initializers were traced at runtime. The active Duo scene resolves `buttonDiameter=58`, `iconContentScale=1`, `iconImageSize=48`, camera `symbolScaleValue=0.31648`, and flashlight `symbolScaleValue=0.368`. These values originate in SpringBoard's profile path; no transform or replacement image was installed. The remaining icon-size discrepancy therefore belongs to profile selection/trait inputs, not a missing host scale conversion.

> **QuickAction profile investigation (2026-10-27):** The live Duo profile path was confirmed to construct `CSQuickActionImageGlyphView` with native scales and button diameter, while `CSQuickActionsButton` computes a 48pt icon frame inside an 84pt button. Runtime source/profile searches found no external QuickActions plist override; the remaining discrepancy is the SpringBoard profile/trait selection that supplies those native values. No arbitrary scale has been added.

> **Duo wallpaper admission startup correction (2026-10-27):** The round-16
> caller-scoped `PF_IS_PAD_DEVICE` landscape wallpaper gate and traits
> admission were previously armed only by a one-shot cache marker. Fresh boots
> could therefore return to the two-band path. For `iPhone19,4`, startup now
> installs the same gate unconditionally; the marker remains accepted for
> older guests. This changes admission only for the known Duo model and keeps
> the lock-screen wallpaper path unchanged.

> **Poster compositor follower (2026-10-28):** `libvphoneposterprobe.dylib`
> now coalesces orientation requests for hosted poster renderer processes and
> leaves the PosterBoard wallpaper editor untouched. It reads the settled
> daemon orientation notification before falling back to the map file and
> asks SpringBoard to reconcile newly-created floating poster hosts. The
> SpringBoard-side adapter preserves the editor's portrait bounds and centers
> it inside the landscape presenter, avoiding the repeated-request loading
> loop and the off-center sheet.

> **Duo display: two displays only (2026-10-29):** `system-springboard-cfw-fold_display` (now titled "Foldable inner display") keeps only the two-display path, and it is always on for iPhone19,4: `libvphonefolddisplay.dylib` checks `hw.machine` in backboardd and SpringBoard instead of the `vphone-duo-inner-display` marker. backboardd: the 2853x2007 `CAWindowServerVirtualDisplay` added from `-[CAWindowServer _detectDisplays]` (server-ready fallback), tagged `unknown`; `DeviceSurfaceType` 1 for the primary and 2 for the inner display through `-[CAWindowServerDisplay extendedProperties]`; `BKHIDDirectTouchEventProcessor` digitizer routing and the 270° position turn while the inner display is lit. SpringBoard: the CADisplay type/pointScale/isExternal adapter with the FrontBoard classification scope, `mainLike` in the inner identity's XPC encoding, the inner screen's idiom, the shared scanout (`-[CADisplayStateControl transitionToDisplayState:withCompletion:]`), the compositor, the content mode resolver hand-over (the resolver is now recorded by a pass-through `-[SBFDisplayContentModeResolver _startResolvingContentModeOfDisplay:]`), and the per-screen `STUIStatusBarGetVisualProviderClassForScreen` detour. Removed hooks: the Main configuration transformer, monitor and identity observers, `SBWindowScene surfaceType`/`sbhScreenType`, `SBWindow _shouldResizeWithScene`, the scene geometry callback, the clock and time-item adapters, the scene status policy, the Main status lookup and status profile factories, `SBHScreenTypeFor*`, `_os_feature_enabled_impl` (`TraitsArbiterWallpaperTokyoDrift`), `PF_IS_PAD_DEVICE`, `_SBWallpaperSecureWindow setHidden:`, the quick-action glyph subclass, the `UIWindow` target-window fallback, the `SBSDeviceDeterminedConfiguration`/`CSProminentLayoutController` loggers, and every `com.vphone.display.*` notification. `libvphoneposterprobe.dylib` (the poster orientation follower) is no longer built, staged, listed in the guest environment, or loaded by SystemHook. Details in `Research/Guest/iphone_duo_bringup.md`.

> **Duo display: flicker, capture and rotation (2026-10-29):** in `system-springboard-cfw-fold_display`, the compositor is now a layer at the top of Main's `UIRootSceneWindow` (points) instead of a display-level `CAContext` (pixels), its hosts sync from a main run loop observer before Core Animation's commit and change only when a value changes, and its per-frame damage alternates two clear colors. New SpringBoard hook: `+[CMMagicPoseManager orientationForMagicPose:deviceSurface:]` answers with `+[CMDeviceStateEvent propertyAForConfigType:propertyA:propertyB:propertyC:]` directly, because the guest has no `CMMagicPoseManager` shared manager and every panel read ambiguous, so neither panel rotated. vphoned's `display.rotation` on a foldable sets the pose orientation for the lit panel. Details in `Research/Guest/iphone_duo_bringup.md`.

> **Local Duo inner-screen corner diagnostic (2026-10-29):** The existing
> FoldDisplay guest component checks UIScreen corner getter ABIs and, only
> for its recorded inner display identity, fills a zero radius from the main
> screen's native metric. Nonzero native radii and other displays pass through.
> This is a source-level experiment in the existing component, with no new
> firmware patch or preset. See the expanded Now Playing entry in
> `Research/Guest/iphone_duo_bringup.md` for evidence and deployment outcome.

> **Local optional external monitor prototype (2026-10-29):** Existing Duo
> FoldDisplay injection gains an explicit, off-at-boot 1080p/4K virtual monitor
> and a named external-display adapter. Existing inner-only policies now match
> the recorded inner identity. Guest RPC captures the external display itself
> for a separate host window. No new binary patch, preset or hardware graphics
> port is introduced. See `Research/Guest/virtual_external_display.md` for
> implementation boundaries and runtime results.
> Final implementation prepares two disabled render slots before SpringBoard
> discovery and refreshes their existing CADisplay objects after configuration.
> Native Broadcasts output, live 1080p-to-4K switching, and disconnect/reconnect
> passed on `2.14.0-local.b0297e92`; boot remains disconnected by default.
> **2026-12-23:** the display is an external one in every process, not only in backboardd and
> SpringBoard. backboardd writes CADisplay type 2 into both render slots and publishes the 4K
> slot at 2x, the way it already did for the inner panel; the overrides of type, scale and
> `isExternal` are removed. Before, `contextstored` aborted on every connection (iOS 27.2,
> `Invalid parameter not satisfying: [identity isExternal]`). Same library and patch
> (`system-springboard-cfw-fold_display`), no binary change, no change of a preset.
>
> The mirror on that display is shown on the Mac (it was black), upright and without remains of
> an earlier picture beside it. backboardd shares the pages of the external display as it does the
> inner panel's, and vphoned draws that layer instead of the display. Same library and patch.

> **Duo: folds through SpringBoard, and DeviceHub follows them (2026-10-29 night, PR Lakr233/vphone-cli#774):** no binary change. vphoned's `display.posture` `position` asks SpringBoard to fold itself through `SBSDisplayToolService` (entitlement `com.apple.springboard.sbdisplay.service`) and then sets only the virtual hinge (`Research/vphoned_http_api.md`, "Device pose"). In `system-springboard-cfw-fold_display`, `libvphonefolddisplay.dylib` (1) re-reads the shared panel's owner on `-[SpringBoard displayContentModeCoordinator:handleSwapTransitionFromPrimaryWindowScene:toPrimaryWindowScene:withContinuationLockProvider:]` as well, because a continuous close swaps the primary content as it finishes and the panel kept showing the (black) inner display for 3 s; and (2) in backboardd keeps every clone on the panel: `-[CAWindowServerDisplay addClone:options:]` on the inner render display attaches the clone to display 1 instead, and `removeClone:` removes a clone from its real `cloneMaster` (CoreAnimation aborts otherwise). backboardd moves a mirror (DeviceHub's capture display, AirPlay, recording) to the display with the primary content, so open it carried the inner display upright, while DeviceHub draws an open Duo's stream as the inner panel's native portrait framebuffer and turned it a quarter more; the panel is that framebuffer. Row 26's `libdevicehubfix` gains a `CMDeviceStateManager` stand-in in dtdeviceinfod (`VPCMAngleManager.m`: `isAvailable`, `startUpdatesToQueue:withHandler:`, `stopUpdates`, real `CMDeviceStateEvent`s with A device orientation 1, B the hinge state from `VPhoneHingeLatest`, C 0, delivered at start and on change): Xcode 27.1's DeviceHub (CoreDevicePop plugins) draws a foldable from CoreDevice's device motion state (`streamdevicemotionstate`), which a guest's CoreMotion could not answer ("Pose monitoring failed … 1001"), so the device was always drawn closed. **Validated on iPhone19,4 27.1 (24A94425):** closed shows the folded device with the cover screen, open the opened device with the inner screen upright and filling the panel, following live folds; the VM window is unchanged. **Open:** at book DeviceHub draws the cover (it names the inner panel only from DisplayInfo's `active` integrated display, and reporting the inner display as integrated makes DeviceHub want a per-display stream the guest cannot supply); DeviceHub's own pose controls (vendor-defined HID) are not wired to the guest.

> **Duo: a hardware-shaped inner display, and DeviceHub's controls (2026-10-29 late, PR Lakr233/vphone-cli#774):** supersedes the clone redirect above and closes both of its open items. In `system-springboard-cfw-fold_display`, backboardd's inner `CAWindowServerVirtualDisplay` is now a portrait 2007×2853 framebuffer at 3× (the simulator's inner `CADisplay`), its `extendedProperties` adding `DisplayRotation` 270, `DisplayScale` 3, `ChromeIdentifier` `com.apple.dt.devicekit.chrome.phone14` and `DeviceCornerRadius` 55 beside `DeviceSurfaceType` 2; its one 120 Hz timing is 2007×2853; the digitizer's 270° position turn and both clone hooks (`addClone:options:`, `removeClone:`) are removed; SpringBoard's compositor draws the inner display's frames onto the panel without a turn. SpringBoard lays the inner UI out at interface orientation 90 into that framebuffer. Row 26's `libdevicehubfix`: `dtremotedisplayd` answers `0x184` (adds `0x100`, drops system audio `0x8`, video output by display ID: DeviceHub draws each integrated panel from its own stream and shows its pose controls only then); in `dtdeviceinfod`, `CADisplay` `displayType` answers 0 (integrated) and `pointScale` 3 for the display named `VPhone Duo Inner`; the `CMAngleManager` stand-in skips `-[CMAngleManagerInternal stopAngleUpdatesPrivate]` (reached from `-[CMAngleManager dealloc]`, it asserts the real hinge notifier is available and aborted `dtdeviceinfod` whenever DeviceHub reconnected), its `minAngleDegrees`/`maxAngleDegrees` return floats, and its `angleDegrees`, `mechanicalAngleDegrees` and `velocityDegreesPerSeconds` return floats, as `dtdeviceinfod`'s `CMAngle_Bridge` declares them (`Tf`, read from `s0`): doubles read as 0° for every whole angle, which in book (where DeviceHub takes the angle from this stream) drew the device nearly shut and focused the cover; `CMDeviceStateManager`'s A is the device orientation vphoned publishes (`VPhoneDeviceOrientation`). vphoned (no binary change) decodes DeviceHub's vendor-defined HID controls (usage page `0xFF61`, usage `0x5B`, an IOKit binary-serialized dictionary from the DDI's `dtuhidd`) and folds or turns through `display.posture`'s paths. **Validated on iPhone19,4 27.1 (24A94425), sbdisplay-duo:** open and closed from DeviceHub's buttons follow and settle; book at 130° (DeviceHub's preset) draws the inner face upright with a vertical crease, as DeviceHub draws a simulator Duo; open and book fill the panel without black bars; 48 scripted folds over every path came back in the expected orientation; `display.rotation` 0/90/180/270 on the open inner panel turns it and DeviceHub's model with it. **Open:** DeviceHub's orientation picker and its book button were not pressed since the float fix (both run the paths measured above). **With the foldable product-id** (on in standard since Lakr233/vphone-cli#778) both `dtdeviceinfod` stand-ins (`CMAngleManager`, `CMDeviceStateManager`) step aside for CoreMotion's own managers, and locationd's relay takes DeviceHub's controls itself (dtuhidd's avpCustom service has the host controls' usage) while vphoned keeps the virtual hinge on each slider value and lights a sleeping cover before an opening run; measured on sbdisplay-duo, one guest fold per DeviceHub click. **2026-10-30:** in `system-springboard-cfw-fold_display` FoldDisplay turns SpringBoard's fold fade to black off for folds made awake (`SBDeviceContinuousFoldInteractionSettings.fadeToBlackEnabled`, via `+[SBDeviceContinuousFoldInteractionDomain rootSettings]`; kept for a fold that starts with the panel off or just lit, where it hides the inner content the effect carries over) and hands the shared panel to the inner display inside the primary-swap callback, so opening out of closed shows a few dark frames instead of 0.12 to 0.2 s of black (`Research/Guest/iphone_duo_bringup.md`, "the fold's fade to black on one panel").
