[Patch comparison](../0_binary_patch_comparison.md)

# iPhone Duo: the second display

## Foldable second-display identity (2026-10-25)

`system-springboard-cfw-fold_display` (guest system set, declared but in
no preset yet — experimental, foldable guests only, iOS 27+; installs
`/usr/lib/libvphonefolddisplay.dylib`) answers the display-topology gate
the fold layouts key on. SpringBoard sizes its home grid from
`+[FBDisplayManager alwaysConnectedIdentities].count >= 2` (confirmed on
the host 2026-10-25: one `FBSDisplayIdentity "Main"`, NSCopying-capable),
and the guest's paravirt GPU binds a single connector
(`DisplayPortCount = 1` with two host displays configured), so the count
gate can never pass on hardware facts alone. The dylib — SystemHook
loads it into SpringBoard only — swizzles that metaclass method and pads
a single-identity answer with a copy of the real identity; it is
inert whenever the answer already has two or none, and logs to
`/var/mobile/Library/Caches/vphone-folddisplay.log`. Not yet delivered:
`cfw update-environment` cannot turn on a patch the machine's patch plan
never had (`effectiveEnabled` intersects with the plan), and /usr/lib is
sealed against runtime writes — see the bring-up doc for the delivery
blocker and the observation target once it boots.

**Follow-up (2026-10-25):** The delivery blocker above was the installer's
hard-coded guest library table, now extended; installation is verified.
The count accessors were never called in SpringBoard, so the claimed
causal gate above remains unproven. Its main configuration already reports
678×951 points while the grid stays narrow. The subsequent backboardd
runtime-wide probe coincided with persistent RPC unavailability on
`2.12.1-local.8a55d450`: USB still sees both vphoned processes, SpringBoard
and backboardd, with no vphoned crash report retrieved. A build with only
the backboardd probe disabled (`2.12.1-local.ad5f3ecd`) restores RPC in
5 seconds. Replacing it with a delayed, named-class-only inspection
(`2.12.1-local.42c33f10`) also boots in 5 seconds and completes its
23-method dump. The owner is `BKDisplayCloneMirroringManager`, whose
interface concerns clone mirroring; it is not established as the home
grid's topology source. Neither wide layout nor runtime switching has
been demonstrated. See the bring-up document's ninth round.
Tenth-round static analysis adds a concrete size mismatch: SpringBoardHome's
D77 metric table is 669×951 while the guest reports 678×951. Configuration
transformation and cached screen-type probes are in progress; the actual
selected enum is not yet measured. No geometry override has been applied.
The combined runtime probe subsequently measured D74 (23), not D76, for
both the global and UIScreen lookup. The transformer preserves 678×951.
A follow-up experiment remaps that D74 fallback to D77 at
`SBHDefaultIconListLayoutProvider`'s typed initializer/current-device
accessor, resolving both enum values through `SBHScreenTypeForShortString`.
This changes derived grid generation without changing framebuffer size;
visual acceptance and runtime switching remain pending.
Both D74-only and D74/D76-to-D77 provider substitutions booted but left a
narrow grid. A scoped live experiment now uses the runtime-verified
`SBHIconManager setScreenType:listLayoutProviderLayoutOptions:animated:`
selector, with diagnostic Darwin notifications for inner/cover/inspect.
This is an unaccepted experiment, not a completed display switch.
**Rejected:** the D77 provider's own 145.5-point horizontal root insets and
inset Dock still give a narrow layout. Provider substitutions and the
experimental switch notifications have been removed from source. The
acceptance scope now explicitly includes status bar, Dock and rotation;
follow the shared display/scene configuration boundary rather than
accumulating application-level geometry overrides.
The next system-boundary experiment uses CADisplay mode requests through
vphoned. Read-only guest evidence confirms one primary 2034×2853@120 mode
and virtual-mode setter availability; actual switching is unproven. All
identity-padding hooks now pass the original collections through unchanged.
The tested arbitrary mode failed: deprecated virtual-mode accessors are
no-ops, and the modern display-properties request reached IOMFB but caused
backboardd to abort. The write experiment was removed and recovery build
`862de5d7` verified. Keep the native framebuffer intact for subsequent
logical-display investigation; do not suppress this failure with a patch.
A reversible software-render-display experiment now registers an actual
CAWindowServer virtual display without replacing the physical mode. It is
manually triggered, not created on boot. CADisplay sees id 7/type 3 at
1398×2034, but SpringBoard still has only SB-main; FrontBoard identity
propagation and removal-cache verification are pending. Separately, the
shared posture restore ladder now cancels on user requests and stops on
confirmed restore; an early close remained closed beyond 121 seconds.
`6004bbe4` verifies both software-display creation and removal in the render
server and cache-refreshed CADisplay inventory, without restarting the
display service. FrontBoard still exposes only Main in both connected and
always-connected identity sets. The software probe was removed; display
identity/scene publication remains the missing system integration.
`86558897` establishes native connection publication: the system-defined
unknown tag makes the real software display become `Unknown[7-1]` without
restarting SpringBoard during that transition. Its connection remains
virtual, non-main-like and non-always-connected, so it is not yet a Duo
panel. The experiment was removed and stale frontend identity state cleaned;
stable built-in role modeling and proper disconnect ordering remain open.
A default-off, one-shot experiment now adapts only the owned virtual panel's
CADisplay type/pointScale at the central SpringBoard display-source boundary.
It preserves native IDs and uses the original FBS identity factory; runtime
always-connected/scene acceptance is pending. No widget, status-bar or Dock
layout override is added.
The one-shot adapter reached count 2 and correct 3x cover bounds, but trapped
in a managed-display cloning invariant and automatically reverted. A new,
default-off experiment uses the native FBS builder's root-derived identity
support and transform-set updates on Main, preserving the original renderer
and hardware mode. It validates a preview before publishing; acceptance is
pending.
`4efbeb4b` validated the preview, but startup publication asserted in the
outer SBFBSDisplayTransformer's exactly-one-result invariant. That enable
path is now disabled, with baseline recovery verified. `83435b6f` exposes
the more specific mismatch: native FoldingDual policy already requests
primary content on .inner, while the sole scene proxy is legacyMain with
.default surface. Cover transform mode/insets are inactive; UIScreen and
regular scene size classes are already correct. Continue at the common
display-profile/scene surface boundary; layout, live switching, status bar,
Dock and rotation acceptance remain outstanding.
The surface source is now traced to BKSDisplayService traits, populated
from backboardd's CAWindowServerDisplay extendedProperties DeviceSurfaceType
value. A default-off, 30-second primary-only metadata probe tests native
inner classification without extra identities or framebuffer mutation;
runtime acceptance is pending.
`0932888f` confirms that this single shared metadata change reaches the
native .inner scene surface, but the resolver waits for a matching .cover.
Static native readiness logic corroborates the required pair. Baseline
readiness and SB-main were restored; backboardd never restarted. A bounded
software-cover/native-inner metadata test is next, without type/count hacks.
`47b16e3f` keeps SpringBoard alive but the software Unknown display still
gets no cover window scene. Recovery to Main/default and the visible home
screen is verified. The built-in-adapter follow-up was rejected by automatic
approval review and awaits explicit user permission; it has not executed.
Read-only analysis identifies the earlier managed-display failure as
"Cloning source already exists", rather than a missing optional.
Static managed-profile admission is now resolved as `.main` kind OR
`.integrated` connection; surface metadata alone does not meet it for the
Unknown software source. A read-only per-UUID BKS trait query is added so
intended cover metadata can be checked independently of scene admission.
The first readback exposed stale CADisplay client inventory, with guest
SpringBoard continuity verified. A local inventory refresh and observational
public-monitor initialization trace are prepared; the native invalidation
path's per-source updatable gate is now explicitly distinguished from
successful transform delivery.
`baa0b497` independently reads native primary=inner and owned software
UUID=cover metadata, preserving SpringBoard PID/start time and default scene.
Main invalidation is source-derived to depend on the isExternal trigger
mask. A separate reversible, default-off refresh pulse is prepared with
unchanged original configuration output; runtime delivery is pending.
`087cc63d` verifies Main updatable=0 and native transform calls 1 -> 2
under a reversible refresh pulse, with flags restored and both system
process PID/start times unchanged. A default-off single-Main effective-
bounds experiment now tests live cover/native-inner selection through that
path, preserving the singleton invariant and physical mode; UI acceptance
remains pending.
`db4f509e` reaches live UIScreen bounds 466x678 and restores 678x951 with
unchanged SpringBoard/backboardd processes, but the visible home is clipped
because the effective mode remains native-sized. Bounds-only publication
is not acceptance. The next revision uses native FBS effective-mode copies
to update the full frontend geometry descriptor, leaving CADisplay's
hardware mode alone, and adds scene/window frame readback.
`c915dfd5` updates effective mode to 1398x2034 and UIScreen bounds to
466x678 while physical CADisplay stays 2034x2853. The root scene and every
visible system window remain 678x951; screenshots are still clipped.
Explicit return to inner and process continuity pass. A guarded, default-off
native SB-main scene-settings geometry update is prepared to connect this
missing common coordinator, without per-window edits.
`fe02bc25` only inspected the root baseline; generic displayConfiguration
KVC is unavailable on UIApplicationSceneSettings. The next build uses
SpringBoard's native hosted-display FBS settings extension and adds pure
UIS device/display context copies for artwork-family classification.
`6eca5020` updates SB-main server frame and scene coordinate bounds through
the native hosted configuration extension, but all visible windows retain
678x951. No per-window fix is used. Artwork-only classification copies all
remain D74. The next guarded common-context probe replaces Main's cached
default-context selection with a configuration-based copy and coordinates
every root profile scene by display identity; visible reflow is pending.
`bf39730c` rejects the stale-context hypothesis: cached/current contexts
already agree at 466x678 while windows retain 678x951. That adapter is
removed. Native pure geometry classification confirms 678x951 -> D74,
669x951 -> D77 and 466x678 -> D76; the requested size stays 678x951.
Static SBWindow policy disables ordinary scene resize for Main. A guarded
native pipeline refresh plus read-only window-policy/reference-bounds
inspection is prepared; no per-window frame edit is used.
`2061f359` confirms the native pipeline refresh fires but does not resize.
Status/home windows are scene-sized/non-hosted and have correct scene-derived
target bounds; Home's Main-display predicate disables resize. A scoped
SBWindow base capability extension plus the common native scene-bounds
notification is prepared. It handles only preexisting scene-sized windows,
supplies no window rectangle and uses no per-component class list.
`ab83c88e` and sizing-only `3e74efa3` both propagate native scene resize to
16 windows (13 changed frames), with coherent 466x678 window/root geometry
and unchanged SB/backboardd process starts. Both still render a clipped
home and vertical/overlapping Dock. The sizing-only version confirms
portrait orientation and identity affine transforms, excluding the full
callback's transform-layer update as the cause. Explicit inner restoration
visibly recovers 678x951. This remains default-off diagnostic behavior;
usable switching and the requested inner home layout are not accepted.
`ce4ec5ed` native TRA readback receives landscape device inputs but keeps
portrait interface output/home mask 2. Native home rotation capability is
initialized from idiom or scene.surfaceType==inner, not just pixel size.
A consumed-once single-real-Main/one-inner-proxy readiness experiment is
prepared for native content resolution at 678x951; it does not create a
virtual display, change CADisplay type/count or expand transform results.
Runtime validation remains pending; the built-in panel retest stays off.
`75951707` confirms single-real-Main inner readiness yields native primary
content and home rotation mask 30 rather than baseline 2. The 678x951
manager remains D74 and interface rotation still refuses 90 degrees, so
neither inner layout nor rotation is accepted. Both bounded tests restored
native role 0 and a fresh unarmed SB; no SB crash report was returned.
Additional changes only inspect native pipeline/arbiter policy state.
Full second-test evidence corrects the RPC-only interpretation: Home and
its content do rotate natively to 951x678/orientation 4, and the screenshot
is 2853x2034, while StatusBarWindow stays portrait and layout is clipped.
The RPC still refuses, so its global orientation readback also disagrees.
This is partial native rotation, with usable whole-system rotation pending.
`0bdf35ef` adds read-only actual-scene/native orientation-state inspection.
A pose-only sample also shows interface output lagging/disagreeing with
device inputs across two 3-second observations, without AX rotate/rollback.
Default role/portrait UI is restored through a fresh unarmed SB. Causality
and settled, coherent rotation remain unproven; no per-app fix is added.
The next read-only preview builds coherent inner/cover mode copies with
native derived identities, retaining the same CADisplay. It inspects
identity capabilities and native arbiter/stage descriptions. Neither is
published; the obsolete two-result expansion code is removed entirely.
`42ab7eb3` verifies coherent mode/identity previews, but both children lose
isMainRootDisplay. Native mainConfiguration searches for that exact flag,
so singleton replacement is excluded without a runtime publication.
Native StatusBar arbitration supports all orientations. A default-off,
ten-second root-scene orientation pulse and pure-copy ABI preview are
prepared to test scene settings versus the native arbitration result.
`b3747114` verifies an independent mutable settings copy changes direction
1->4 without changing the original or frame. Before runtime publication,
detailed main-queue inspection was observed taking four seconds. Automatic
heavy diagnostics are removed and ordinary inspection becomes a bounded,
timed JSON snapshot. Short-wait negative UI conclusions require quiet
revalidation; the root-orientation pulse remains default-off.
`a30e60db` quiet snapshots measure 0.59-2.30ms. The awake six-second
cover/inner test preserves SB/backboardd starts and coherent geometry in
both directions, but confirms the same unusable clipped/overlapping cover
layout. D77's independent native profile is itself centered 4x6. Automatic
approval rejects the next single-Main role/force-SB-recreation trial before
execution; the once marker is verified absent. Explicit approval is pending,
with no root-orientation publication or role probe left active.
Source-only recovery review adds exact weak scene scope, atomic generation
cancellation, current-value checks and verified/retryable restoration to
the default-off orientation pulse. It is built but not deployed/tested;
the rejected role/restart operation still awaits explicit authorization.
The user subsequently authorizes the single-Main retest. `4bdf2d54` is
deployed with verified dylib hash. Actual root settings direction 1->4->1
and readback-verified recovery leave StatusBarWindow/scene at direction 1
while Home stays 4; the setting is not the shared rotation driver. System
process starts remain unchanged within each trial, and default portrait
recovery is verified afterward. The next default-off probe uses UIKit's
scene geometry request plus native settled-pose/input refresh controls;
no type promotion, extra display or app-mask override is included.
`a9fd2032` native geometry requests return UISceneErrorDomain 101 for this
system windowing mode. Validated pose/input refresh calls also do not fix
the result. Provider directions [3,4,3] are correct and measured deferral,
coversheet/fold holds are inactive; system process starts remain stable.
Default surface-0 portrait recovery is verified. The next analysis targets
the native system arbitration policy extension point; no policy is applied.
Standard lock/app events and paired SBS/gravity publication do not establish
correct rotation. The bridge's delivery record is not native effective-state
readback. Explicit BBD native getter snapshots, a scoped/restoring orientation
event-enable probe and native forceOrientationResolution update-context
control are prepared, without installing policies or altering app masks.
`ffe8184d` proves native raw/effective direction is 0 after virtual nonzero
publication while event delivery is enabled, unlocked and rotation-capable.
The high-level virtual accelerometer sink's extra hardware refresh is traced
to CMDeviceOrientationManager.deviceOrientationBlocking and re-publication.
Remove that poll: the native update already recomputes effective state.
Existing accelerometer regression suites and full bundle admission pass;
guest endpoint/UI acceptance is still pending. No enum/mask change is made.
`63af20bd` runtime validates that removal: native BBD raw/effective values
persist at 4 for landscape and return to 1 for portrait. SB/BBD process
lifetimes stay unchanged during the trial. The inner surface still maps
pose device 3 to interface 1 and device 1 to interface 4; Home follows that
result while status stays portrait. Usable rotation/layout still fails;
the unarmed default portrait baseline is restored after the experiment.
Native resolver tracing locates the inner-panel conversion table
[4,3,1,2] in SBWindowScene (inverse [3,4,2,1]), exactly matching that
measured offset. Prepare a default-off, ten-second, exact-Main-scene
native toll-free conversion probe with paired automatic restoration;
no per-window angles, masks, new display or policy are supplied.
`ac5e5f4d` validates paired-map correction: native device/interface/root
scene/Home agree at 1 -> 3 -> 1 without process restart. Status remains
portrait and widgets/Dock still fail visual acceptance. Native status
rotation also requires scene.sbhScreenType == D77 (32), while 678x951
classifies as D74. Prepare a separate consumed-once shared-scene-family
probe using a native-classified reference copy; no reference geometry is
published, no status-specific method or mask is changed. Validation pending.
`dfbcdc9c` safely declines family selection because the scene has no
displayConfiguration; type remains 23. The correction resolves configuration
through FBDisplayManager Main with the same identity guard. Post-deadline
runtime snapshot confirms automatic restoration of the direction map.
`04596e28` guest hash matches build; scene type and actual icon provider
both become D77 at unchanged 678x951. Status/page/Dock acceptance still
fails. Native inverse-mapped physical pose also produces UI 1 -> 3 -> 1
without any conversion override, showing the original table is the native
inner mounting convention. Root server settings remain 1 while client UI
follows 3; prepare combined existing root-pulse verification.
Combined D77-scene/native-pose/root-server pulse still fails status/page/
Dock acceptance. UIScreen bypasses the exported context classifier wrapper;
both paths share exported _SBHScreenTypeLookupCommon. Prepare a separate
consumed-once constructor probe at that common helper, using existing
process-private MISFixDetour mechanics, native reference classification
and all-argument passthrough. No on-disk cache is changed. Snapshot all
three family paths and native status rotation permission. Runtime pending.
`652fa4fc` validates all three families 32 and native status permission
YES/mask 30. Landscape pages and Dock visibly separate correctly compared
with the scene-only probe, but status native orientation remains 1 while
scene/effectiveGeometry/Home are 3. This is partial shared-policy progress.
Unarmed SB restores families 23 and native status NO/2. Prepare the shared
native application actuation callback refresh and global-direction/setup
readback; no individual window setter or mask is used.
`3efe7381` proves pipeline setup is finished and global active direction is
already 3; replaying native actuation leaves the embedded-display/status
slot at 1. Prepare a separate ten-second native embedded-slot sync with
exact scope/original-value guards and verified restoration. No individual
window setter or mask is used; runtime acceptance remains pending.
`dee331c8` native embedded setter does not apply 3 (readback stays 1).
Static manager tracing identifies Main's legacy application route; the
native per-scene route already exists. Prepare a consumed-once exact-Main-
inner construction/manager policy adapter to select that native path,
with thread-local construction scope and fresh-SB restoration. No identity,
display type/count, window angle or mask is replaced. Runtime pending.
`6581d4c8` installs hooks but does not enter the guarded native construction
branch. Correct the manager's actual _windowScene ivar/native scene identity,
and bound construction to SB-main/Main-root/678x951 with explicit startup
surface 0-or-2 admission; runtime remains inner-only. Log scope inputs and
retain fresh-unarmed-SB restoration. No route effect is yet accepted.
`896e6d1e` confirms native per-scene construction: status and Home now
follow 1 -> 3 -> 1 with matching frames and stable processes. Battery is
visible, but time is missing and the overlay overlaps unmodified Safari's
toolbar; full status/safe-area acceptance still fails. Prepare a separate
root UI-role probe, preserving original isMainRootDisplay discovery while
letting native Main roots select nonlegacy per-scene UI consistently.
No type/root/identity fields or display counts change. The per-manager
adapter is not armed in this new test. Runtime validation pending.
`8ae865f9` root-role startup traps in FBSDisplayMonitor mainConfiguration
initialization; unmarked automatic relaunch is not experiment acceptance.
Baseline is restored. The revision preserves original Main semantics for
both native monitor initializer scopes (finally-restored thread-local),
retaining native validation rather than disabling it. Add startup guards
for Main NO/MainRoot YES and all three families 32. Runtime pending.
`0613339d` native monitor initialization succeeds, then physical default
orientation lookup returns nil and traps in FBInterfaceOrientationService.
Startup guards reject the unmarked recovery and cleanup restores baseline.
Extend the original-Main hardware scope around default orientation lookup/
submission and identity-based submission, passing all arguments through
and preserving native assertions. No on-disk cache/identity fields change.
Runtime outcome pending.
`49fcc209` passes monitor/physical-orientation scopes but aborts at native
XBApplicationController bootstrap. Reject global Main-predicate conversion;
remove its implementation and discard stale markers. Prepare a read-only
native UI configuration object (valid type 7, UIKitMainLike, same Main root/
backing) and copied settings only. Check physical/connected counts and
non-nil render equality. No live scene or display inventory is modified.
`116c3c42` read-only native UI candidate builds with exact Main parent and
identical non-nil backing. Connected identities remain 1 -> 1 and CA objects
6 -> 6. Only a distinct settings copy changes. The user explicitly permits
UI-derived identities with one physical Main. Prepare a ten-second exact-
scene hosted lease, optional native client update and verified rollback;
runtime publication remains pending. Hardware Main predicates stay native.
`fc9aa0d0` pulse does not publish: it used a read-only FBS client rather
than the writable FBScene server. Activation safely refuses; counts/PIDs
remain unchanged. Resolve the real SB-main server and keep a separate exact
client binding. UIScene's native update registers a UIScreen configuration
then reads scene displayIdentity; distinguish hosted/server/client fields
and inspect mutable setters read-only. Corrected runtime remains pending.
`249a5f50` verifies hosted publication and rollback but not identity adoption:
server/client type stays 0. Native setDisplayConfiguration: is available with
a typed object ABI, and displayIdentity derives from that actual setting.
Prepare a guarded two-field transaction and original-value rollback, keeping
hardware Main unchanged. Native actual-identity adoption remains pending.
`ed2bf017` validates real UI identity 0 -> 7 -> 0, legacy/embedded flags
YES -> NO -> YES, stable SB/BBD and unchanged connected/CA counts 1/6.
Hardware Main stays native. The preexisting legacy status component remains
cached; prepare native component unregister/recreate/register lifecycle
under the derived identity with original component/identity restoration.
Chrome/data acceptance remains pending; no window angle/frame is supplied.
User's native reference establishes Duo's top-right time/ring status module.
Generic per-scene bar visibility from 3128f885 is not the target; rotation
still disagrees at scene/server actuation. Stop generic bar tuning and trace
native SBDuoDisplaySystemUISceneController / SBSUIDuoDisplaySceneSpecification.
