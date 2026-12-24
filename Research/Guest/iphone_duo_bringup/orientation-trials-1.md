[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Orientation trials: conversion and scene policy

## Authorized single-Main orientation trials (2026-10-26)

The user explicitly approved the single-Main role/scene-orientation retest
and completed the macOS administrator prompt. Version 4bdf2d54 was installed,
bound and guest-deployed with matching replies; the guest dylib SHA-256 is
a871f1bd57e216a3d42d9af43976778078dbf7c024d86775202a70cbc27f1161,
identical to the installed bundle. No virtual display or type promotion was
introduced. This authorization does not imply approval of the separate
previously rejected built-in virtual-panel retest.

The first quiet trial established the inner role but reached the pulse when
native arbitration and root settings were both portrait. The guard correctly
logged already-aligned and wrote nothing. SB PID 327/start 1792977748.972443
and backboardd PID 61/start 1792977649.952058 stayed unchanged during the
observations. Input portrait/native interface 4 at startup, then input Ll/
native interface 1 after six seconds, show the direction disagreement also
survives removal of the heavy observer. Its cause is not yet established.

The second trial triggers on the measured startup mismatch. SB-main root
uiSettings.interfaceOrientation changes 1->4 at 09:27:33, restores to 1 at
09:27:43 and is verified at 09:27:44. Home remains orientation 4 with
951×678 frame throughout; StatusBarWindow and UIWindowScene remain direction
1 at 678×951. SB PID 468/start 1792978044.13892 and backboardd PID/start stay
unchanged. Thus the protected native settings write and recovery work, but
that server settings field is not the missing driver for coherent client
scene/status-bar rotation. Both trial cleanup paths reconstruct a default
surface-0 SB, explicitly restore open-flat portrait and verify the baseline.

Static UIKit tracing explains this boundary: UIWindowScene.interfaceOrientation
chooses _effectiveUIClientSettings when _canReceiveDeviceOrientationEvents is
true, otherwise _effectiveUISettings. SBWindowScene also returns YES from
_windowsIgnoreSceneClientOrientation. Do not treat a server settings-field
change alone as client/window rotation evidence.

A new default-off probe uses the public
UIWindowScene.requestGeometryUpdateWithPreferences:errorHandler: API and
UIWindowSceneGeometryPreferencesIOS.initWithInterfaceOrientations:, checked
against the local iOS 27.1 SDK and this guest's method ABI. It requests only
the existing native arbitrated direction on the real Main inner scene,
logs errors, and requests the original geometry again after ten seconds.
Separate controls invoke the native pipeline's settled-pose and input-update
methods without changing masks. Lightweight snapshots also capture the
provider's first three typed orientation fields, deferral/fold/cover flags
and effective UI/client settings. Built, with installation/acceptance pending.

**Observed result (a9fd2032):** installed/bound/deployed replies match the
version. The native geometry API returns UISceneErrorDomain 101 for both
the requested orientation 4 and restoration request 1: "The current windowing
mode does not allow for programmatic changes to interface orientation."
Neither client settings nor visible window directions change. Settled-pose
and input-refresh calls execute their validated native methods, but likewise
do not change the interface result.

The new typed provider readback is valid and fast: baseline directions are
[1,1,1], then [3,4,3] after Ll, matching the actual provider's default/cover/
inner fields. Direction deferral is false, coversheet-presented is 0, fold
holder count and settle-window-active are 0. With correct Ll inputs the
native interface remains 1; startup instead shows portrait inputs with
native interface 4. These observations exclude missing input publication,
the measured deferral/lock states, or another simple explicit-refresh call
as sufficient explanations. They do not establish the precise policy cause.
Snapshots remain 0.68-3.78ms. SB PID 322/start 1792980218.917553 and
backboardd PID 61/start 1792980126.985616 are unchanged across the trial.
Cleanup verifies a fresh default surface-0 portrait SB and pose [1,1,1].

Static follow-up locates the system-owned extension point:
SBTraitsPipelineManager.newBlockBasedOrientationPolicySpecifier:forRole:
constructs SBTraitsPipelineBlockBasedPolicySpecifier. Its stage callback
tail-calls the supplied block with the stage and update context. This is
an actual system arbitration component, unlike the rejected application
geometry request. Its policy API/semantics remain under read-only analysis;
no custom policy is installed yet.

Additional standard-event trials preserve/restore the rotation-lock state
and launch Safari about:blank, then return Home. Neither a lock cycle nor
the app transition resolves the observed orientation discrepancy. Safari is
verified foreground through RunningBoard. No application code is modified.

A separate coherent-input trial pairs SBS poses with the existing virtual
gravity configuration/notification, without AX rotate requests or their
early-failure rollback. Pose directions [3,4,3], [1,1,1], [4,3,4] and bridge
delivery values 4,1,3 are recorded, but interface results are 1,4,2. This
does not establish correct rotation. Crucially, the bridge's delivered value
is its own attempted-publication record, not native BKOrientationManager
effective-state readback; do not treat it as endpoint acceptance.

The current backboardd binary exposes typed getters for
isOrientationEventsEnabled, currentRawDeviceOrientation,
effectiveDeviceOrientation, currentUserInterfaceOrientation and
lastEffectiveInterfaceOrientation. Static updateDeviceOrientation uses
dispatch_sync; refreshEffectiveDeviceOrientation uses dispatch_async, so a
simple reversed dispatch-order claim is unsupported. The update's first
gate is _queue_ignoreAccelerometerAndOrientationEventsForTesting. A new
explicit read-only probe collects the actual native values off the BBD main
queue, including the primary display's rotation support when available.
An optional ten-second, original-value-preserving event-enable probe is
restricted to the active inner metadata experiment; already-enabled state
causes no mutation.

TraitsArbiter's native TRAArbiterUpdateContext also provides
forceOrientationResolution. A separate default-off control asks the real
Main inner arbiter for its native default update context, sets that flag and
uses setNeedsUpdateArbitrationWithContext/updateArbitrationIfNeeded. It does
not install a new policy, change supported masks or supply a direction.
These controls are built; actual native endpoint/forced-resolution behavior
remains pending verification.

**Native endpoint result (ffe8184d):** orientation events are already enabled,
device orientation is not locked and the primary display supports rotation.
The event-enable probe therefore performs no mutation. During direct virtual
gravity publication, the real manager's currentRawDeviceOrientation and
effectiveDeviceOrientation both read 0, despite the bridge recording the
requested nonzero delivery. Forced native arbitration executes but cannot
repair the missing effective input. Observations remain within one SB/BBD
process lifetime; default portrait recovery completes afterward.

Static analysis now identifies the writer: refreshEffectiveDeviceOrientation
creates a CMDeviceOrientationManager, starts updates with a nil handler,
calls deviceOrientationBlocking, stops updates and posts that sampled
orientation back. In this sensor-less guest it replaces the virtual input
with Unknown. The virtual sink explicitly called this method immediately
after every high-level updateDeviceOrientation:changeSource:. The high-level
update already stores the raw direction and invokes native effective-state
notification; another hardware poll is not required.

The sink now omits that poll on its high-level update path. The older
raw-post/fallback paths and gravity mapping remain unchanged. Existing
accelerometer gravity/HID/subscription and orientation queue/dedup/backlight
regression suites pass, as does the complete VPhone bundle build. Runtime
endpoint persistence and whole-UI rotation after this change remain pending;
neither the tests nor build prove the requested Duo layout/switching goal.

**Runtime result (63af20bd, 2026-10-26):** installation policy/preflight pass;
the stopped duotest-m5 is explicitly bound and update-environment returns
this exact bundle with status 0. The no-hardware-poll trial now reads native
BBD raw/effective direction 4 throughout three landscape samples, then 1
after portrait restoration. Previously those landscape endpoints were 0.
This validates the virtual input repair, not whole-interface rotation.

The remaining disagreement is reproducible: pose directions [3,4,3] yield
arbitrated device 3 but interface 1; pose [1,1,1] yields device 1 but interface
4 on the scoped inner surface. Home follows the arbitrated interface while
the status window stays at 1. Native forced arbitration does not repair it.
The actual landscape-request screenshot remains a centered four-column
portrait grid with a horizontal wide Dock and missing status content.
Both SB PID 276/start 1792989181.8242991 and BBD PID 61/start
1792989166.9892559 remain unchanged across the measured body. Every screen
sample reports unlocked and screen_off=false. Cleanup expires metadata and
reconstructs an unarmed SB (PID 315): surface 0, all pose directions 1,
arbitrated/scene/Home/status directions 1, original portrait layout recovered.
Evidence: /tmp/duo-approved-no-hardware-poll-trial. The inner/outer layout,
status/Dock coordination and usable rotation goals remain unaccepted.

The subsequent read-only policy-detail trial confirms current/nonFlat inputs
Ll with backlight on, and the ordinary native default resolver (no custom
resolution policy installed). Static tracing of its device-to-interface
conversion block reaches SBWindowScene.systemSpaceOrientationForDeviceOrientation:.
For surface inner, the shipped forward table is [4,3,1,2] and inverse table
[3,4,2,1]; for other surfaces, its native toll-free branch uses identity.
The measured device 1 -> interface 4 / device 3 -> interface 1 therefore
matches deliberate real-inner-panel conversion, rather than lost input.

A default-off ten-second probe selects the native toll-free branch only for
the exact weakly held, active Main inner scene at 678x951. It uses the native
paired forward/inverse conversions and forces native arbitration afterward;
it supplies no window directions, masks or new policy. Original conversion
is restored automatically or explicitly, with generation cancellation.
The lightweight snapshot records all four forward/inverse results so this
can be distinguished from downstream scene/status/layout acceptance.
This new conversion probe is not yet runtime-validated.

**Conversion runtime (ac5e5f4d):** the live paired maps change from
[4,3,1,2]/[3,4,2,1] to identity. Native device/interface/scene/Home directions
then agree at portrait 1, landscape 3, portrait 1. SB PID 279/start
1792989833.697464 and BBD PID 61/start 1792989816.037673 stay unchanged
during the body. The timer logs restoration at 12:44:14; the sample named
automatic_restore was captured just before its ten-second deadline and is
not itself a restored-map observation. Cleanup's explicit restore and fresh
unarmed SB return the default surface/portrait baseline.

The screenshot still fails acceptance: status content stays at the side,
widgets clip and the landscape Dock geometry remains wrong. Static native
status-bar inspection explains another shared-policy gate:
SBStatusBarWindow._sbStatusBarWindowShouldRotate queries the owning scene's
sbhScreenType and requires D77 (32) on the phone path. The real scene's
sbhScreenType calls the same context classifier that selects D74 at 678x951.
Thus changing only an icon layout provider cannot open this shared gate.

A separate consumed-once inner-family marker now tests the shared scene
sbhScreenType boundary, scoped to real Main inner and actual 678x951.
It obtains D77 from the native classifier using a distinct reference context
at 669x951, and returns that native type to scene consumers; actual display,
screen and scene geometry remain 678x951. No context or reference geometry
is published and no status/window method or app mask is replaced. This
one-instance experiment ends with a fresh unarmed SB, as the existing
single-Main trial does. Runtime family propagation and UI acceptance remain
pending, including whether the icon manager actually adopts the new family.

**Initial shared-family trial (dfbcdc9c):** the startup adapter installs, but
its identity/configuration guard rejects publication: SBWindowScene has no
displayConfiguration on this build. Native scene type stays 23, so this run
does not test a D77 classification change. The ten-second conversion timer
does restore the original [4,3,1,2] map in a post-deadline snapshot, and
cleanup returns unarmed surface 0 / type 23 / portrait. The classifier now
reads FBDisplayManager.mainConfiguration (already validated at 678x951),
still requiring its identity to match the real Main scene before using it.
This correction is built; the corrected classifier's runtime result is pending.

**Corrected family runtime (04596e28):** guest/library SHA-256 both
2c861f3bc30fbbefaab14acce5cad8754ba828f2a23efc739e250131c0d9cb64.
The adapter now accepts Main at 678x951: original scene type 23 becomes 32,
and the actual SBHIconManager adopts the native D77 default layout provider.
This is shared-family propagation, beyond the earlier provider-only test.
It still fails visual acceptance: overlapping/offscreen page content and
Dock remain, while StatusBarWindow stays portrait. Native device/interface/
client-scene/Home directions agree at 1 -> 3 -> 1 during the canonical
conversion lease; server root settings stay 1. The automatic restore sample
verifies the original map again. SB PID 284/start 1792990659.378324 and BBD
PID 61/start 1792990630.973835 remain unchanged during the body. Unarmed
cleanup returns type 23 / surface 0 / portrait.

A further no-conversion-override trial uses the native inverse table to
submit physical device 3 for system-space portrait 1, and device 2 for
system-space landscape 3. Native scene/Home directions again follow
1 -> 3 -> 1, with server root settings still 1 and status still portrait.
Thus the inner mapping is a native mounting convention, not by itself a
system defect; the canonical probe is an optional virtual-coordinate
experiment, not a necessary shipped fix. The real virtual input sink repair
remains independently validated. Next, combine the already-authorized root
settings pulse with the now-validated shared family and native input map,
to test whether the server/client disagreement explains the remaining UI.

**Combined root pulse:** with shared scene D77 and inverse-mapped physical
pose, the existing pulse changes SB-main's server direction 1 -> 3 -> 1,
while client scene/Home remain at native 3 during landscape. Status and
page/Dock corruption do not improve. A server direction scalar alone is
therefore insufficient even after the scene-family gate is open.

Static tracing identifies a narrower shared classification entry than the
exported context wrapper. SBHScreenTypeForScreen bypasses that wrapper and
calls _SBHScreenTypeLookupCommon, as the context path also does; the global
current-device family is cached. The native helper's exported symbol is
verified in the image exports trie. Its ABI is x0..x2 scalar values, a CGRect
HFA in d0..d3 and two scalars in d4/d5; the scoped probe preserves every
argument and asks the original helper about a local 669x951 reference only
when actual bounds are 678x951, accepting only native D77 result 32.

The separate consumed-once shared-family marker installs this helper detour
at SB construction, reusing the existing MISFixDetour implementation already
loaded into SpringBoard. It checks relocatability/readback and uses private
COW cache pages; there is no disk-cache edit or effect on another process.
The scene-only adapter is not armed at the same time. Snapshots separately
record global, UIScreen and scene families, native effective geometry, and
native status-window orientation/rotation permission. Restore is a fresh
unarmed SB after the bounded trial. Build passes; runtime acceptance pending.

**Common classifier runtime (652fa4fc):** constructor detour returns 0
(installed). Global, UIScreen and scene families all read 32 throughout
the measured body, without the scene-only adapter. Native status rotation
permission becomes YES and its native supported mask becomes 30, compared
with NO/2 in the unarmed baseline. Landscape screenshots now show separated
Today/Home panes and a spaced vertical Dock instead of overlapped pages and
stacked Dock icons; portrait returns a centered compact Dock. This is visible
system-policy progress, not full acceptance: the status window retains native
orientation 1 even while scene/effectiveGeometry/Home are 3, and status content
is missing. The native D77 portrait grid itself is still four columns.

SB PID 276/start 1792991587.638048 and BBD PID 61/start 1792991567.953109
stay unchanged during the body; samples are awake/unlocked. Cleanup creates
unarmed SB PID 347, all three families 23, surface 0 and all directions 1;
native status permission/mask return to NO/2. No detour survives that process.
The next default-off diagnostic replays the existing shared application
pipeline orientation callback with the native resolved direction and force
refresh, while recording pipeline setup state and application-wide directions.
It does not invoke an individual window/status setter or change any mask.

**Actuation callback runtime (3efe7381):** pipeline setup/running-updates
both read 0. In native landscape, application.activeInterfaceOrientation,
scene effectiveGeometry and Home are already 3, while
statusBarOrientationForEmbeddedDisplay, statusBarOrientation and the native
status-window cache remain 1. Replaying the shared pipeline callback executes
with direction 3 and changes none of those observations. This is an embedded
direction-slot disagreement after successful global arbitration, not a stuck
pipeline setup phase. The unarmed portrait baseline is restored afterward.

A separate default-off ten-second probe now calls the system's native
setStatusBarOrientation:forEmbeddedDisplayAnimated: wrapper with the existing
arbiter direction. It synchronizes the embedded-display slot, not individual
window angles. Exact app/scene weak scopes, generation cancellation,
original/current-value guards, restore readback and retained failed checkpoints
bound the experiment. Newer native directions are preserved. Runtime result
remains pending; this control is not an enabled shipping fix.

**Embedded-slot result (dee331c8):** the native wrapper is invoked for
1 -> 3, but immediate and later readback remain 1. No requested slot change
lands. The timer preserves the already-original value; fresh unarmed cleanup
returns surface 0 / families 23 / portrait. Do not report this as a successful
embedded-direction repair or a restore from an applied direction 3.

Native SBWindowSceneStatusBarManager explains the no-op route. initWithScene:
uses isMainDisplayWindowScene to reuse the old application's embedded bar;
its _isEmbeddedDisplay later checks the scene FBS identity's isMainDisplay.
setStatusBarOrientation: therefore dispatches Main to the legacy application
setter instead of the native per-scene window setter. Non-Main scenes already
have a complete per-scene construction/update path.

A separate consumed-once scene-status policy experiment selects that existing
per-scene path for only the actual Main inner at 678x951. Construction uses a
thread-local, exact-scene isMainDisplayWindowScene override, restored in
finally; outside construction that scene getter remains native. Its manager
uses the per-scene route while it belongs to the scoped inner scene. The
native constructors, frames, directions and supported masks remain in charge.
No FBS identity, CADisplay type/count or individual window angle is replaced.
The adapter is installed only in the marked SB instance and ends with a fresh
unarmed instance. Runtime acceptance remains pending.

**Initial scene-policy runtime (6581d4c8):** hooks install, but there is no
accepted per-scene construction log and native status orientation stays 1.
This is not evidence that the native nonembedded route ran. Metadata confirms
the manager owns a private _windowScene ivar rather than the assumed object
getter. The correction reads that actual ivar, resolves the scene's native
_fbsDisplayIdentity, and requires identifier SB-main plus the real Main root
at 678x951. The explicitly armed inner startup may still have surface 0
during construction, so only that construction phase accepts 0 or 2; runtime
route selection still requires 2. New constructor logs record these native
inputs, so a rejected scope is visible. Corrected runtime remains pending.

**Corrected per-scene runtime (896e6d1e):** native construction logs
SB-main / Main / initial surface 0 and accepts the explicitly armed inner
startup. The status window now has the native _SBStatusBarWindowRootViewController
and follows Home through portrait 1 / landscape 3 / portrait 1 with matching
678x951 / 951x678 frames. SB PID 281/start 1792993815.337351 and BBD
PID 61/start 1792993791.974462 remain unchanged during the measured body.
Battery content becomes visible at the top in both orientations. This is
native status-window propagation progress, not full status acceptance:
time/other data are still missing.

An unmodified Safari about:blank launch is verified foreground by RunningBoard
and fills the landscape display; returning Home retains the separated native
D77 panes/Dock. Its battery overlay overlaps Safari's toolbar and time remains
absent. The per-manager policy adapter therefore does not unify all status
style/data/safe-area decisions. Cleanup restores ordinary unarmed portrait.

Native FBSDisplayIdentity.isMainDisplay is only a type==0 predicate; native
isMainRootDisplay first checks isRootIdentity and then calls isMainDisplay.
A separate consumed-once root-scene policy experiment now separates these
two uses: existing native Main roots retain the original hardware-root YES
answer for display discovery, while isMainDisplay returns NO for their legacy
UI policy classification. Original type/root/identity fields, UIKitMainLike,
always-connected state and display count remain unchanged. Other identities
pass through. This test does not arm the per-manager adapter, so all native
UI consumers see the same root UI classification instead of per-component
exceptions. Snapshots record both predicates and native manager path.
The UI/root-role combination is experimental; build passes, runtime pending.

**Root-role startup result (8ae865f9):** marked SB PID 283 launches at
14:05:13 and traps at 14:05:15 in
FBSDisplayMonitor._initWithDisplays:mainDisplay:bookendObserver:transformer:.cold.1.
The native failure string is "failed to initialize mainConfiguration".
The automatically relaunched, unmarked SB PID 299 returns families 23 and
Main/MainRoot predicates YES. Its surface remains temporarily 2 from the
backboard metadata lease, so a surface-only startup guard did not detect the
lost experimental instance. No observation from that replacement process
validates the role adapter. Full cleanup then restores surface 0 / families
23 / portrait in SB PID 329. The crash report is preserved at
/tmp/duo-root-scene-policy-crash.ips.

Monitor construction requires native Main semantics in addition to the
post-construction Main-root lookup. The revised one-instance experiment
therefore wraps both native monitor initializer entry points in a
thread-local hardware-identity scope, restored in finally. Main semantics
inside that scope remain original, so native validation stays enabled;
outside it, the tested UI role rule remains as above. Other arguments and
configuration fields pass through unchanged. The old observational monitor
wrapper composes with this constructor scope. Startup acceptance now also
requires Main NO / MainRoot YES and families [32,32,32], so an automatic
unarmed relaunch cannot be mistaken for a successful experiment. Build passes;
the corrected hardware/UI scope has not yet been runtime-validated.

**Monitor-scope runtime (0613339d):** native monitor initialization now
logs success, but marked SB PID 286 traps at 14:19:56 during
UISystemShellApplication.init -> FBInterfaceOrientationService default
orientation submission. The failing argument is a nil display identity.
Static tracing shows the default submission searches alwaysConnectedIdentities
with a native isMainDisplay predicate before forwarding to the identity-based
setter. Retaining only monitor-construction Main semantics therefore does
not preserve physical orientation-service lookup. The new startup guard
correctly rejects the automatically relaunched unmarked PID 297 instead of
continuing UI tests. Cleanup restores unarmed PID 315, default portrait.
Evidence: /tmp/duo-hardware-ui-scope-crash.ips.

The next one-instance revision extends the same finally-restored hardware
scope around the physical orientation service's default lookup/submission
and its identity-based submission entry. It passes orientation, identity,
animation settings and direction through unchanged and keeps the native nil
argument assertion. UI queries outside these hardware calls still see the
experimental per-scene classification. No assert or on-disk cache is patched.
Build passes; runtime outcome remains pending.

**Direction-scope result (49fcc209):** native monitor and physical
orientation submission both complete, then marked SB PID 300 aborts at
14:34:44 in XBApplicationController.initWithMainDisplayConfiguration:...
during application bootstrap. Startup guards reject the unmarked recovery;
cleanup restores SB PID 320, surface 0 / families 23 / portrait. Evidence:
/tmp/duo-hardware-direction-scope-crash.ips. Global Main predicate conversion
is therefore rejected as an architecture: display discovery, physical
orientation and application bootstrap all require the original Main model.
Do not disable those checks or keep adding consumer-specific exceptions.
The global role-conversion implementation has now been removed; its stale
startup marker is consumed and discarded with a diagnostic.

The next control is read-only: build a native UI-only configuration object
from unchanged Main, with a distinct identifier, native-valid Unknown type 7,
UIKitMainLike retained, and original Main backing/root linkage. Type 2 is
reserved/invalid in the native validity bitmap and is not used. Record the
actual native identity flags, both physical/connected counts before and after,
non-nil render object equality, and a hosted-configuration change on only a
distinct scene-settings copy. No monitor entry, physical display or live scene
is changed. This establishes a concrete UI-context candidate for review;
publication into a running scene is not part of the preview.

**UI-object preview runtime (116c3c42):** native type-7 configuration builds
at 678x951 with UIKitMainLike YES, integrated connection 0, nonexternal and
alwaysConnected YES. Its Main/root predicates are NO, it has the exact original
Main as parent, and both non-nil CADisplay references are identical. FrontBoard
connected identities stay 1 -> 1; CADisplay object enumeration stays 6 -> 6.
The latter is an object count, not a physical-port count. Only a distinct
scene-settings copy receives the new hosted configuration; original frame
remains unchanged and nothing is published. Persistent evidence:
Research/Guest/Evidence/iphone_duo_ui_context_candidate_20261026.json.

The user explicitly permits UI-derived identities while retaining a single
physical Main. A separate default-off ten-second pulse now tests publishing
this hosted configuration into only the existing SB-main scene. It retains
the original hosted/UI configurations, weak exact scene/server scopes,
generation cancellation, current-value guards and verified restore retries.
An explicit second control can call the native UIScene display-identity-update
entry only while the matching hosted lease is current. Original hardware Main,
monitor entries and CADisplay objects are not edited. Snapshot client identity
and both counts to distinguish server-field publication from real UI migration.
Runtime publication/activation/rollback are not yet validated.
