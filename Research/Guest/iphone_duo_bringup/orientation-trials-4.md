[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Orientation trials: rotation audit

**Production rotation audit:** e4c3c421 display.rotation90 without experimental
flags failed native settle deadline. Current logical inner669x951 scene still
reports default surface0; prior rotation success depended on inner role2.
Add consumed-once logical-role experiment at SBWindowScene.surfaceType (native
q16 ABI), deriving2/1 only for exact SB-main/Main and canonical669x951/466x678.
Keep original hardware source/role/count and resolver untouched; reentry guard,
original fallback elsewhere. This tests logical scene capability selection,
not a forced frame/orientation. Persistent enablement, startup pose mapping and
cross-panel orientation preservation require validation before promotion.

**604ff90e logical-role trial:** one-shot SB-main role returns2 and native
inverse mapping changes to[3,4,2,1]; Home/status masks become30. BBD rotation
events enabled, primary supports rotation. display.rotation90 still times out.
After publishing device1/gravity0 and native inputs.refresh, fresh scene reads
interface4 but coordinate bounds remain669x951; legacy global orientation wait
still refuses. Captured image is physical portrait with rotated Home, upright
status and missing wallpaper. Thus scene-role adaptation alone creates mixed
orientation domains and is NOT accepted. Restore open/device1/gravity0, recreate
SB without consumed marker; default source0 retained. Need coherent root/legacy
orientation, scene coordinate and wallpaper update, not forced enum mappings.

Rotation follow-up cross-check: icli_interface_degrees reads legacy SpringBoard
orientation, separate from the newly exported scene interfaceOrientation.
Historical native per-scene status policy(896e6d1e) followed Home orientation
correctly but used wrong provider/data configuration. Current persistent Main
native Axis profile fixes that prior status profile boundary. Retarget only
that existing one-shot scene-status scope from obsolete678x951 to accepted
669x951, for a combined logical-role + native per-scene-status trial. It remains
default-off. Wallpaper/root settings/capture orientation must all be checked;
do not equate one corrected direction getter with successful rotation.

397e50d9 combined trial: per-scene status window and Home both rotate4 at
951x669; visible window still lacks time/wallpaper. GUI Settings click correctly
maps to landscape(666.67,573) but hits auxiliary-content window. Read-only
resolver shows decisive mismatch: FoldingDual prevailing, readyYES, sole
legacyMain proxy surface.default with applied/target unknown; primary/active
scenes nil. This contradicts scene.surface.inner. Restored default via SB-only
restart after device1/gravity0. Do not promote this combination as working.

Next one-shot logical-role experiment synchronizes that existing sole
legacyMain proxy using its native setSurfaceType: and resolver update, with
single-source/Main/nonexternal/native-size/ABI guards. Reuses existing native
single-panel readiness boundary, no extra source. Synchronize again after
viewport scene sizing. This tests consistent logical role across scene and
content resolver instead of bypassing auxiliary-window hit testing. Pending.

**985fa8f7 logical-role/resolver trial:** sole legacyMain proxy becomes.inner,
FoldingDual resolves applied/target primaryContent and primaryWindowScene is
SB-main. After native device1/gravity0+inputs refresh, scene4 and UIScreen951x669
read back. Actual GUI landscape Settings icon click opened verified Preferences
PID380; trace expired before click (recorded0), so no new point-level hit claim.
Formal display.rotation90 then succeeds with mapped physical1/gravity0. Native
landscape Settings visibly renders. Time absent and Home wallpaper still black;
combination remains default-off. Capture saved; cleanup open/device1/gravity0
and unarmed SB-only reconstruction restores production inner. Need status data
subscription and wallpaper lifecycle, not input coordinate hacks.

Native presentation investigation: per-scene STUI wrapper can differ from
UIApplication.statusBarForEmbeddedDisplay; UIStatusBar_Base exposes native
inProcessStateProvider/server and SBMainStatusBarStateProvider has time/all-but-
battery cloak states. Wallpaper controller exposes active sources/required/
traits-active state and native window/presenter/container. Add read-only
presentation.inspect comparing both bars and wallpaper state. No cloak writes,
provider replacement, fabricated status values, or wallpaper drawing. Runtime
comparison of production versus role/scene experiment pending.

7e87cc74 comparison: production scene/embedded bars are the same wrapper/server,
with nil inProcessStateProvider. In role+scene experiment they are distinct
wrappers and distinct UIStatusBarServer clients; provider remains nil, updates
enabled. Wallpaper window/container remain669x951 while scene rotates; both
normal/experimental required/traits-active flags are0, so blanket visibility
forcing is unsupported. Active source changes LockScreen+Home to Home only.
Restored unarmed production after reading. Add eight-second default-off native
server/client binding test: redirect existing embedded Main server to visible
scene bar, temporarily detach its other server, force native data update, then
restore exact owned bindings. No data fabrication/cloak writes or new server.
Runtime acceptance pending.

f0609c2b data-server lease trial did NOT apply: no lease-entry log, unchanged
scene/embedded server pointers in before/applied/restored snapshots, time absent.
Cannot reject data-binding hypothesis from a refused probe. Add explicit scope/
client-binding/ABI rejection diagnostics and semantic object-argument signature
checks (generated setters may include class spelling). Restore now logs actual
readback verification rather than unconditional restoration wording. Trial
cleanup returned unarmed production; no data lease persisted.

**c2f9d947 guard result:** lease refused because embedded Main server client
is nil, while scene server client matches its visible bar. No binding changed.
Native UIStatusBarServer has only client/source fields; setStatusBar tears down
its existing source before assignment. Do not weaken guard and describe the
inactive object as a known-good active Main data channel. Remove this unexecuted
server-reuse pulse/notification and add read-only homeItemsDisabled, registered,
foreground/hidden and server-client comparison to presentation.inspect. Current
trial automatically restored unarmed production. Time issue remains unresolved.

4ce7a072 registration comparison: visible per-scene bar registeredYES,
foregroundYES, hiddenNO, serverUpdatesDisabledNO, homeItemsDisabledNO. Embedded
old bar hiddenYES/registeredNO/clientnil. Thus home-items-disabled hypothesis
not supported. Add scoped native registration refresh (disable server updates
then restoreNO in finally, forceUpdateDataYES) and read-only renderer data/
part-list descriptions. No data editing, old-server reuse or cloak changes.
Current comparison trial ended with unarmed production restored. Pending live.

419bdab4 reregister actually ran, but before/applied/settled timeEntry stays
NO/nil in both visible scene and inactive embedded renderer; part lists nil.
This is upstream data absence, not rendered text clipping or registration flag.
Add read-only actual app.mainStatusBarStateProvider cloak flags and native
statusBarStateAggregator date-provider/token/formatter/time-string state.
Separate default-off clock.refresh calls the native _restartTimeItemTimer only;
it does not write time values, enable entries, or clear cloak policy. Runtime
before/after acceptance pending. Comparison cleanup restored normal production.

750ccd86 native clock restart did not repair time: experiment source string
empty, all cloak flags false, formatters present; normal unarmed comparison
source string1:40AM. Thus not an intentional cloak and not fixed by subscription
restart. Add native date/formatter format/style/locale diagnostics. Narrow the
existing per-scene constructor experiment's temporary Main override to one
query, restoring native predicate for subsequent nested construction queries;
log caller address. This tests accidental initialization scope without writing
time values. Still default-off; runtime behavior pending.

d8df21eb single-query scope did not restore time. Normal and experimental
native dates are valid, locale=en_US, formats h:mm a/h:mm and styles match;
normal cache contains1:46AM while experimental cache empty. Add native formatter
output observation and a first20-call pass-through observer around aggregator
_updateTimeItemsWithDate: (only logical-role experiment), logging input date and
before/after cached string. No argument/result mutation. This distinguishes
empty formatter output from later lifecycle overwrite; runtime pending.

42a22028 trace: formatter direct output1:51AM is valid, while first20 native
_updateTimeItemsWithDate callbacks print empty input/before/after at same instant,
caller223326864 (the native minute-provider callback). Static callback retains
its x1 argument and passes it as date; SBFOverridableDateProvider owns dictionary
of minute handlers and _fireHandlersForDate. Add actual input/current-getter
object class and NSDate-kind checks; do not substitute a date or patch callback
ABI before confirming the invalid argument. Trial cleanup restored default.

457e820d callback type evidence: empty-rendering input is __NSDate/isDateYES,
while provider-current getter is valid __NSTaggedDate. This is not an object
ABI/type mismatch. Add exact reference-date interval as a string (preserve
nonfinite evidence without invalid JSON), underlying provider class and getter
date. Do not replace callback argument until numeric invalidity is established.
Trial cleanup completed, production default restored.

**f7d145ca root-cause reveal:** callback NSDate interval=+inf; provider and
underlying SBFMachNextMinuteDateProvider.date getters return valid current dates.
Symbol-backed native scheduler1baea2614 loads referenceView.window.windowScene.
screen.maximumFramesPerSecond and computes1/FPS when referenceView exists;
only nil reference takes zero frame adjustment. Detached live reference yields
nil screen/0 FPS -> infinity -> invalid callback date and rapid timer repeats.
Add one-shot role-experiment wrappers for native minute registration/tick:
if reference exists but cadence unavailable/nonpositive, temporarily clear its
runtime-located weak slot, invoke untouched native operation, restore weak slot
in finally if still nil. This selects the native nil-reference path, not an
invented date/frame rate. Valid attached references pass through. Runtime pending.

**4e40b3b6 clock reference runtime:** initial deployment unexpectedly reproduced
old f7d145ca hash; source/build audit found new functions unreferenced because
constructor insertion had not landed. Connected installation explicitly; unused
warnings gone, dylib SHA changed tode3bc9a8031d57ff59d417c3f065f7772ea81b05ad431855d93967e136f1735b.
Corrected exact bundle deployed. Runtime logs confirm adapter installation and
STUIStatusBar_Wrapper reference with nil screen/FPS0. Subsequent date callbacks
finite, native source string2:11AM, then minute update timeEntry enabledYES2:12AM
and visible time above native ring. No fabricated date or FPS. Early snapshots
had no renderer data until minute post; initial delivery remains unresolved.
Trial cleanup unarmed. Evidence: iphone_duo_clock_reference_fix_20261027.json
and iphone_duo_scene_clock_recovered_20261027.png.

Presentation lifecycle follow-up: wrapper.forceUpdate:YES only invokes its
_updateWithData:nil force:YES; forceUpdateData:YES separately reads native
server data and converts it. After renderer reconstruction request native data
before layout refresh; existing bounded startup retries also retry when renderer
currentData remains nil. No field synthesis. Add separate eight-second wallpaper
orientation probe using existing controller willAnimateRotationToInterface-
Orientation:duration:force: with actual scene direction, preserving original
controller direction and restoring through same API if scope/value still owned.
No wallpaper image or individual layer/frame mutation. Runtime pending.

cf3c0467 wallpaper pulse was NOT landscape acceptance: scene getter1 disagreed
with rotated Home; pulse changed wallpaper4->1 and made portrait background
visible under sideways Home. Separate root synchronization achieved root/scene/
Home/status4 but wallpaper remained black. Default restored afterward.

Native reveal: SBWallpaperController._updateWallpaperContainerViewBoundsFor-
Orientation first checks traits-active, then PBUIPosterWallpaperRemoteView-
Controller.supportsLandscapeWallpaperContents; that global method soft-links
PF_IS_PAD_DEVICE. A native per-display variant exists. Added one-shot scoped
adapter only around Main-inner wallpaper container update: ask native supports-
LandscapeWallpaperContentsForDisplayConfiguration with unchanged current Main
configuration instead of global idiom query. No forcedYES or iPad impersonation.
Wallpaper pulse now uses arbiter output, not stale scene getter. Runtime pending.

69f677e2 per-display wallpaper capability actual result global0/perDisplay0;
confirmed scene4, controller4->4 pulse does not restore wallpaper. Removed the
failed capability-query adapter. Further native reveal: _isTraitsArbiterWallpaper-
Active gates on SpringBoard/TraitsArbiterWallpaperTokyoDrift, then idiom/Maglev;
current guest SpringBoard feature-domain plist lacks this flag (TraitsArbiter
and TraitsArbiterActuation present). Add separate consumed-once exact-feature
lookup override for SB process only using existing checked detour; all other
flags/native behavior unchanged. This selects native pipeline for validation,
not a hardcoded wallpaper transform. No disk feature flag edits/default enable.
Runtime pending; prior experiment cleanup restored default.

7eda0424 native wallpaper traits flag test installed successfully(result0),
_isTraitsArbiterWallpaperActive=1, scene4, yet wallpaper remained black. A second
bounded trial also supplied real backboardd Main DeviceSurfaceType2; no visual
improvement. Waited beyond metadata lease before cleanup. Thus flag-only and
hardware-role-only explanations are insufficient. Add read-only wallpaper
window sb_traitsParticipant, delegate role-management decision, and loaded
presenter/root view geometry/visibility to locate missing native actuation.
No participant or remote view mutation. Default production restored.

dc7604a1 live participant evidence: traits-activeYES and delegate manages
wallpaperYES, but wallpaper sb_traitsParticipant=nil. Presenter/root views are
visible alpha1 at669x951; no zero-size/hidden-view explanation. Native
windowSceneDidConnect constructs _SBWallpaperSecureWindow with scene, but sets
SBTraitsParticipantRoleWallpaper through _setRoleHint only for idiom1/5 with
Maglev enabled. Add default-off exact-window pre-visibility role-hint assignment
under wallpaper traits + logical-role experiments, preserving existing hints.
Use subclass-only setHidden override and always forward original visibility;
no forced visibility/geometry or role on other windows. Native scene machinery
must establish participant and layout. Runtime pending.
