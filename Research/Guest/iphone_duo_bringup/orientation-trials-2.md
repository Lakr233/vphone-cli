[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Orientation trials: native status and touch

**First lease result (fc9aa0d0):** no hosted transaction executes. The pulse
mistakenly stored UIWindowScene._FBSScene (a read-only FBS client) where the
previous geometry experiments used the writable FBScene server. Activation
correctly refuses because no matching hosted lease appears; all identities
remain original Main and counts stay 1/6. SB PID 298/start
1792999850.589847 and BBD PID 61/start 1792999821.026773 remain unchanged.
The timer verifies the already-original state, not a rollback from an applied
configuration. Cleanup returns unarmed default portrait.

The correction resolves the writable SB-main server through the existing
root-server inventory and separately retains the exact client binding for
UI activation/restoration checks. Static UIScene tracing verifies the native
update entry registers the supplied configuration with UIScreen, then selects
the screen using the scene settings' displayIdentity. Record both hosted and
actual server display identities and inspect mutable identity/config setters
without calling them, so hosted publication is not mistaken for migration.
Corrected publication/activation remains pending runtime verification.

**Writable-server result (249a5f50):** the hosted configuration really changes
to vphone-duo-ui-preview, and the native client update entry is invoked.
Actual server/client display identity nevertheless remains original Main
(type 0), as do the legacy UI/manager predicates. Counts remain connected 1
and CA objects 6; ten-second restoration removes the hosted value and verifies
the original state without an experimental process exit. This is a successful
hosted-field pulse/rollback, not UI identity migration.

The mutable settings object reports native setDisplayConfiguration: with
encoding v24@0:8@"FBSDisplayConfiguration"16. FBSSceneSettings.displayIdentity
is derived from displayConfiguration.identity, so the hosted extension alone
cannot change the identity UIKit uses. The next transaction updates both
displayConfiguration and hosted configuration, preserving both originals and
using pairwise current-value/generation guards. Setter ABI validation accepts
the native typed-object annotation semantically. Restoration handles either
fully applied or partially applied own values, preserving newer values.
The physical Main configuration/identity remains untouched. Build passes;
actual identity adoption and rollback are pending runtime verification.

**Actual identity result (ed2bf017):** the dual transaction changes hosted,
server display and real client display identities to vphone-duo-ui-preview,
type 7. Scene legacy-Main and manager embedded predicates become NO without
any global Main accessor or per-manager policy hooks. Connected displays remain
1 and CADisplay objects 6. Ten seconds later server/client identities return
to Main/type 0 and both predicates return YES. SB PID 299/start
1793001405.317071 and BBD PID 61/start 1793001368.974815 remain unchanged;
native transaction and original-state verification logs confirm both changes.
This validates live UI-identity migration/rollback on unchanged hardware Main.

The already-created status component is still the old legacy instance/window
(nil root controller), so identity adoption alone is not full chrome/data
acceptance. The next default-off control uses native scene-component registry
and lifecycle APIs to recreate that cached native component under the derived
identity. It retains the old component, disconnects the replacement before
identity rollback, then restores/registers/reconnects the original component
after the original identity is acknowledged. No window direction/frame or app
binary is patched. Component lifecycle/UI data results remain unvalidated.

**Native reference correction (user image, 2026-10-26):** the real inner
display uses a top-right vertical module: time above a circular battery/
cellular indicator. It does not use the generic left-time/right-battery bar.
Reference: Evidence/iphone_duo_native_status_reference_20261026.png
(2007x2853 pixels). The native D77 portrait four-column grid and compact Dock
match that reference; the actual virtual framebuffer target remains 678x951.
Do not call generic per-scene time/battery visibility Duo status acceptance.

The component-lifecycle trial (3128f885) does recreate a native component and
show generic time/battery; original component and UI identity restoration are
verified. Rotation still reveals inconsistent scene/server actuation for the
managed UI alias, so this is not usable rotation acceptance. In light of the
reference, stop pursuing generic status-bar layout as the target. UIKit exports
only generic visual providers, while SpringBoard contains the dedicated
SBDuoDisplaySystemUISceneController and imports SBSUIDuoDisplaySceneSpecification.
Trace that native system-UI scene's admission/creation path next.

**Native status selection trace (2026-10-26):** the coordinator's 18 startup
controllers exclude Duo, but its dynamic session-role configuration admits
SBSUIWindowSceneSessionRoleDuoDisplay with SBDuoDisplaySystemUISceneController,
vending strategy 3 and host level 10000001.6. This is an on-demand role;
absence from startup controllers alone does not establish a disabled gate or
identify its requesting process. Correct the inventory to compare real Class
objects and query the controller's +_setupInfo.

SystemStatusUI contains AxisAlignableSplit2007 (native width 2007, reference
scale 3, inherited 37x37-point notch). Native provider selection checks both
_nativeDisplayBounds width and _exclusionArea.rect dimensions, scaled using
_nativeScale/referenceScreenScale. Width mismatch alone is therefore not an
established cause. New default-off status_provider.inspect calls native
factories with isolated forwarding proxies for 2034/2007 reference widths,
retaining the real screen's exclusion area. These objects are never registered
or published to UIKit; no live provider is selected or replaced. Runtime
factory choices and actual exclusion geometry remain pending verification.

**Read-only status result (3c7497fe):** actual native bounds 2034x2853,
scale 3, exclusion UISDisplaySingleRectShape at
{152.3333,11.3333,125.3333,36.6667} points. Both 2034 and 2007 reference-width
arguments select DynamicSplitSmallIsland through the native iOS factory;
the AxisAlignableSplit factory returns nil for both. Width alone is disproven.
UIScreen._exclusionArea delegates to _displayInfoProvider.exclusionArea;
its native default originates in UISDisplayContext. The next pure factory
preview combines reference width with an isolated shape using the native
2007 provider's notchSize; that shape is never published. Native SB's D77
shape helper itself still describes a pill, so the Home-family adaptation
must not be assumed to fix status geometry.

The root orientation pulse previously rejected the approved live UI alias
because it required the UI identity itself to equal physical Main. Extend its
scope only to the currently leased exact UI identity, exact window scene,
rootIdentity equal to original Main, and identical CADisplay backing. Hosted
settings must match that UI identity. It still publishes only native arbiter
orientation through the FBScene server, with original-value/generation checks
and timed rollback. Runtime managed-scene rotation remains pending.

**Factory isolation result (ca903010):** retaining the real pill exclusion
still selects DynamicSplitSmallIsland at both widths. An isolated, unpublished
2007-wide factory argument with a 37x37-point shape selects the native
AxisAlignableSplit2007 via both iOS and AxisAlignableSplit factories. This
establishes native selection inputs, not live status rendering or a calibrated
camera location. Evidence: Evidence/iphone_duo_native_status_factory_20261026.json.
Do not assume the dynamic Duo scene role is the status renderer: its requesting
process and purpose have not yet been established.

**Managed UI orientation result (ca903010):** on the leased type-7 UI alias,
SB-main server interfaceOrientation changes 1->3 through the native settings
transaction, matching system arbitration and the visible landscape Home/Dock.
Other aperture scenes remain at 1; no window transform/frame is forced.
Explicit orientation restoration returns the server to 1, then UI identity
restoration returns type 7->0. Both process identities remain unchanged
(SB 292/start1793007445.879537, BBD61/start1793007410.980807) during the trial;
connected/CA object counts remain 1/6. Cleanup reconstructs unarmed baseline:
Main/type0, portrait1, surface0, native classifier23. Evidence:
Evidence/iphone_duo_ui_alias_orientation_20261026.json. This is a bounded
native direction transaction, not persistent rotation, full status acceptance
or completed runtime inner/outer switching.

Static creation tracing: SpringBoard +_statusBarClass returns native
STUIStatusBar_Wrapper only when SpringBoard/Speakeasy or
SpringBoard/SpeakeasyNewStatusBar is enabled; otherwise it delegates to
UIKit. The shipped flag plist contains SpeakeasyNewStatusBar and
SpeakeasyStatusBarWindowRotation with DevelopmentPhase=FeatureComplete.
That declaration is not a runtime boolean readback. Extend the existing
read-only status inventory with the application's actual class selection,
manager's wrapper, nested renderer, and renderer's native visual provider.
No feature flag override or renderer replacement is applied.

**Actual renderer result (ed4011db):** the live chain is already
STUIStatusBar_Wrapper -> STUIStatusBar -> DynamicSplitSmallIsland. Speakeasy
is therefore not established as a missing gate; no feature override is needed.
The native factory analysis does apply to the actual renderer.

Next default-off, eight-second status_profile pulse scopes the native iOS
provider factory to the current leased SB-main UI identity and exact UIScreen,
with the original Main parent and CADisplay checks reused. It supplies only
canonical inner reference metrics (2007x2853 and the native profile's own
notchSize) as an isolated factory argument. The original factory must return
the native 2007 profile; a constant provider class is never forced. Native
construction still receives its real UIScreen. No live screen, safe-area,
window geometry, physical display type or feature flag is changed. Native
scene-component creation is used to exercise the new lookup. Original factory
and native provider are restored before UI identity/component rollback.
This is a controlled rendering experiment, not a persistent display-profile
solution or native status acceptance until screenshot/readback verification.

**First live reference-lookup result (1ca946c8):** the screenshot remains a
classic horizontal bar and actual provider remains DynamicSplitSmallIsland;
there are zero accepted-reference log entries. Do not treat this as a native
status result. SB275/start1793008607.404166 and BBD61/start1793008600.006581
remain stable through the test. Native root directions round-trip 1->3->1;
original factory, component and identity restoration all verify.

The next bounded probe instruments all four native factory entrypoints (iOS,
Phone, Split, AxisAlignableSplit), rather than assuming the renderer enters
iOS. It records a bounded call/screen-scope inventory. Reference normalization
is additionally allowed during the exact owned native component constructor
and its mounted provider reset, where a newly created view can still report
the bootstrap screen. A thread-local construction scope and recursion guard
keep nested native factories from re-normalizing. All four original IMPs are
restored conditionally before component/identity rollback. No C-code detour,
on-disk change, global Main role override or direct provider-class return is
introduced by this probe. Runtime path and visible outcome remain pending.

**Embedded status cache boundary:** native STUIStatusBarGetVisualProviderClassForScreen
checks UIScreen._isEmbeddedScreen and, when true, reads a process cache keyed
by _referenceBounds before consulting any native provider factories. UIScreen's
embedded predicate is _isMainLikeScreen && !_isExternal. The UI alias was
explicitly UIKitMainLike, retaining the legacy embedded cache semantics even
though its FBS main-display predicate was false. A mounted provider reset alone
does not establish cache invalidation.

Add a pure native-builder preview of a non-MainLike derived UI identity. The
builder exposes a set-true operation only and inherits the source identity's
boolean. Construct a native identity copy with that boolean false and supply
it only while the builder copies a distinct unpublished UI configuration.
The getter substitution is thread-local to that exact unpublished source;
physical Main and other configuration accessors return their originals. All
other identity fields, Main parent, native CADisplay backing and geometry are
preserved; restore the getter before the preview returns. A separate explicit
ten-second pulse is available only if those invariants validate. No global
Main role change is revived. Runtime preview must pass before publication.
The status inventory now records embedded/cache predicates on both the scene
screen and actual renderer target screen.

CoverSheet acceptance is expanded by the user's side conversation: right-side
flashlight/camera circular buttons appear oversized. Treat native lock-screen
layout, spacing and hit regions as part of the common display-context result;
no individual button frame or icon-size patch is introduced.

**Acceptance target superseded by explicit user authorization (2026-10-26):**
the user authorizes real-device dimensions as acceptance. The target is now
2007x2853@3 = 669x951 points, matching Apple's installed iPhone Duo device
profile and the supplied native screenshot. Earlier instructions to retain
custom width678 no longer apply. Correct iPhone19_4InnerScreen to width2007;
this changes the bound bundle's next open/book boot, without runtime VZ resize
or another physical Main. Do not arm the custom-678 Home classifier adapter
for native-size acceptance. Control Center is also part of common acceptance:
module sizing and content bounds must be checked with status/Home/CoverSheet,
not independently scaled.

**Nonembedded builder preview result (4ee170f2):** native construction succeeds
with UIKitMainLike=false, Main=false, real Main parent preserved, exact same
CADisplay backing, and original bounds678x951. Physical Main remains MainLike.
No UI configuration was published by that preview. Repeat on the now-authorized
native-size boot before the controlled rendering test.

**Native-size result (71240384):** actual hardware mode/native size is
2007x2853, scale3. Main FBS configuration and UIScreen bounds are669x951;
global/UIScreen/scene Home classification is32 without the custom678 adapter.
The first post-boot log pull returned an older678 preview; a fresh timestamped
readback confirms native669 and repeats the non-MainLike builder invariants.

The nonembedded live trial preserves SB352/start1793010315.371838 and
BBD61/start1793010240.987467. The real renderer target equals the leased
UIScreen and reports embedded=false; native factory callbacks execute.
However actual provider is STUIStatusBarVisualProvider_Fallback and status
content is absent. Original component/identity restoration verifies and
restores DynamicSplitSmallIsland. A missing/incorrect per-screen idiom/trait
context is a hypothesis; it has not been read back or corrected. Do not call
this native status acceptance.

The user's further acceptance findings remain open: lock-screen button outer
size looks correct but its glyphs are oversized; landscape Home loses its
wallpaper; status is not Duo; Control Center modules/content sizing is wrong.
Snapshots show the wallpaper root controller still supports portrait mask2
while Home and other scene windows support30, including during landscape.
Do not patch each controller/button geometry to mask this shared inconsistency.

**Touch priority (2026-10-26):** user requires both panels' displayed and
hittable regions to coincide. Apple device metadata: outer primary surface1,
1398x2034@3=466x678, nativeOrientation/nativeRotation0; inner primary-1 surface2,
2007x2853@3=669x951, nativeOrientation/nativeRotation270. The VM still exposes
one physical primary with nativeOrientation0. A native portrait framebuffer
alone does not validate that mounting and hit transforms agree.

At current669x951, host-socket taps at the observed right-column Maps center,
center Clock and bottom Safari produce no app launch in screenshots. A guest
logical-coordinate tap also fails visually. RPC enqueue acknowledgements are
not hit-test evidence. A clean restart with all experiment controls off resets
CA currentOrientation fromrot90 torot0, but the same right Maps tap still does
not launch it. Device.screen reports669x951/scale3 and interfaceOrientation0.
The generic device.ioreg inventory stops at depth5/300 entries, so its two HID
rows do not establish missing drivers or digitizer extents.

Next probes are observational only: device.input_devices enumerates HID
services and whitelisted geometry/report-descriptor properties, without
sending an event. A fifteen-second SpringBoard sendEvent observer records
native touch coordinates, receiving window/scene and hit view while forwarding
the original event unchanged; at most24 begin/end/cancel observations, then
conditional restoration. No visual profile changes are made during this trace.
Runtime input cause and inner/outer hit-range acceptance remain pending.

**Touch cause narrowed by native receipt (e237688b):** all four test taps
arrive in the correct669x951-point space. Pixel(1486,1398) arrives at
(495.3333,466), pixel(1162,2105) at(387.3333,701.6667), and pixel(660,2690)
at(220,896.6667). These include positions beyond the outer466x678 extent.
Each is delivered to SBStatusBarWindow / STUIStatusBarForegroundView instead
of Home icons. Thus the observed dead/limited Home interaction is a status
foreground hit-testing interception, not evidence that the digitizer clips
to the outer panel. Native trace restored after16 observations.

HID inventory enumerates19 services, including a display-integrated Virtual
USB Touch Screen. Its191-byte report descriptor declares four contacts and
X/Y logical range0..32767 (16-bit fields); it does not encode an outer-pixel
clip. Other report/service fields are observational. The first registryID
implementation incorrectly treated IOHIDServiceClientGetRegistryID's return
as uint64_t; the local SDK header declares a borrowed CFTypeRef. Correct it
to a CFNumber read; do not use initial pointer-shaped IDs as registry values.
This diagnostic error never altered input dispatch.

Next bounded native UI-profile experiment preserves the nonembedded identity
and inherits the phone idiom from the real Main UIScreen through native
_setUserInterfaceIdiom: plus native trait propagation. It touches only the
exact owned alias screen, with identity/Main-parent checks and saved original
idiom. The real Main screen is excluded. Restore the alias trait only after
original UI identity/component restoration and retain failed checkpoints.
Read back field and trait idioms before interpreting status provider output.
Additional status/foreground frame observations will distinguish native
layout from hit-test bounds. No touch coordinate remap, global Main flag or
per-button/window geometry patch is introduced.

**Native trait field versus published collection (2dc1eacf):** alias starts
with _userInterfaceIdiom=-1 and traitCollection.userInterfaceIdiom=-1. Native
_setUserInterfaceIdiom: changes the field to0, but the published collection
remains-1; provider remains Fallback. Static _updateTraits calls the native
_defaultTraitCollectionForInterfaceOrientation: and _setDefaultTraitCollection:;
run that rebuild before native propagation, rather than assuming field mutation
invalidates the collection.

Both managed/default status frames and native input trace expose the second
boundary: manager.defaultStatusBarFrame is{615,0,54,951}, but renderer/wrapper/
foreground and defaultStatusBarLayoutFrame cover{0,0,669,951}. The retained
legacy Main window also remains visible while the replacement component is
active. Complete the owned component handoff: after the replacement connects,
hide only the distinct saved old-profile window, saving its exact hidden state.
On rollback hide the owned replacement before disconnecting it, then restore
and verify the old component/window's saved visibility. No frame, hitTest method
or touch coordinate is changed. Trace now distinguishes saved-legacy and
managed-replacement windows. Whether this yields native Duo provider/rendering
and restores Home hit delivery remains pending runtime verification.

**Real native provider + hit-delivery result (bf9002f1):** _updateTraits
changes the published alias trait idiom to0. The native factory now selects
AxisAlignableSplit2007; actual foreground frame is{581,0,88,123.6667} instead
of full-screen. The distinct old-profile window is hidden only after native
replacement connects. Right and lower Home taps reach SBHomeScreenWindow /
SBIconView, and the bottom tap reaches SBFloatingDockWindow / SBIconView at
exact expected coordinates. Original visibility/component/idiom restore all
verify. The new logical screen still lacks visible native status data: do not
call an empty, correctly classified renderer native status acceptance.

Next controlled probe keeps the original physical Main, UI identity, status
wrapper and native state/data subscription. At constructor time only, install
the existing COW detour on the symbol-exported
STUIStatusBarGetVisualProviderClassForScreen. Its default path is unchanged.
An explicit eight-second pulse supplies canonical inner reference metadata
and bypasses only the embedded lookup cache on an isolated argument proxy;
the original native function must select AxisAlignableSplit2007. Native
construction continues with the real screen, and native wrapper forceUpdate:
refreshes the original subscription. No UI identity migration, component
replacement, Main flag override, class constant return or synthetic status
values are used in this new path. Behavior restores automatically. Result
remains pending actual screenshot/data/hit and process verification.

**Original-Main first pulse (f3d69e48):** constructor COW detour installs
successfully and canonical native lookups select the inner class, but actual
renderer still reports DynamicSplitSmallIsland. Do not claim this migrates the
renderer or supplies visible Duo status. Static ivar-backed tracing corrects
an earlier assumption: resetVisualProvider resets _regions, _displayItemStates
and _partAlphas; it clears neither _visualProviderClass nor the provider itself.
The corrected native reconstruction clears the cached class toNil through its
native setter (never assigns a chosen class), then calls reinitializeStatusBar
and the native wrapper's forceUpdate:. Record original actual provider class
and verify native restoration; retain pending checkpoints. Runtime output
remains pending. A white captured frame during the first pulse is not native
status acceptance and must not be interpreted as successful app presentation.

The user reports touch misalignment after rotation. Portrait event-coordinate
proof is not rotated acceptance. Add read-only host socket display.geometry:
configured pixels, actual capture pixels, VZ graphics pixels, view bounds,
aspect-fit display rect, frame rotation, screen orientation and whether mouse
clicks use the guest pointer. The UIKit trace additionally records touch type,
scene interface orientation and screen/scene coordinate-space bounds. Compare
the same full pipeline before/after each quarter turn; do not assume a width/
height swap or reuse portrait calibration. Both panels and rotation round trips
remain required. No host input-transform change is made before measurement.

**Rotation refusal reproduced (64a73aa0):** after the known native portrait
setup (SBS device pose3, gravity270), ordinary display.rotation orientation90
is refused. SBS pose remains3 and the catch restores gravity270. Host configured,
VZ graphics and captured frames remain2007x2853; host view rotation stays0 and
mouse_uses_pointer=false. Both host and guest touch paths deliver the same
(133.6667,285.3333) point for normalized(0.2,0.3). This refused request did not
enter landscape and therefore is not rotated acceptance. Existing API updates
gravity and AX orientation but never updates the active SBS pose override.

Add a native mapping bridge: SpringBoard exports its current scene's actual
q24 deviceOrientationForSystemSpaceOrientation: inverse map, scene/surface/bounds
and monotonic generation time to an owned atomic JSON file on an explicit
Darwin request. The daemon accepts only a newly generated SB-main record;
no prior-boot/stale map is reused. display.orientation_mapping reads it.
On iPhone19,4 only, display.rotation resolves the logical request through that
native permutation and synchronizes SBS device pose plus matching gravity,
preserving hinge/tabletop. The logical AX request remains unchanged. A failed
request restores owned pose/gravity and the previous interface/pointer state.
Other models retain the existing path. No generic gravity enum or host affine
transform is changed. A pure mapping regression matrix covers native cover
and inner tables, aliases and invalid maps. Runtime rotation/hits pending.

**User-reported real SpringBoard crash (2026-10-26 21:06:04):** newest IPS
SpringBoard-2026-10-26-210608.ips is PID294, launched21:06:02.1981, captured
21:06:04.6442. EXC_BAD_ACCESS/SIGKILL, EXC_ARM_PAC_FAIL, termination
PAC_EXCEPTION261. It is not a planned SIGTERM/SIGKILL reconstruction. Faulting
main thread: objc_msgSend(retain) -> libvphonefoldguard vpGuardedCopyRender+84 ->
QuartzCore CA::Context::commit_transaction first commit; receiver layer class
SBRecordingIndicatorSecureLayer. It predates this rotation API call. Trial
PID313 stayed stable through its own body, then cleanup created343, so body
PID checks alone missed this preceding real startup failure. Sanitized evidence:
Evidence/iphone_duo_foldguard_pac_crash_20261026.json; full IPS preserved locally.

Root cause is the existing FoldGuard wrapper declaring the native C++
CA::Render::Layer* return as id. On non-null successful copies, ARC sends retain
to the non-ObjC pointer, causing PAC authentication failure. Exception/NULL
paths did not expose it on every launch. Correct both wrapper and original-call
return types to void*, use register-width non-ARC arguments with runtime ABI
validation (opaque pointer return, three pointer/integer GPR arguments), and
returnNULL on the existing exception fallback. Never apply ownership to the
opaque result. Host fixture deliberately returns a non-ObjC pointer and tests
argument forwarding, null/exception paths and incompatible ABI rejection.
A bounded successful non-null pass-through log supports runtime verification.
All new display/rotation experiments are paused until this crash fix passes
build, fixture and guest startup checks.

**FoldGuard verification (76b6ff90):** host pointer fixture passes7 checks;
complete VPhone build/admission passes. Guest logs confirm actual ABI
^v36@0:8^v16I24^I28 and unmanaged-pointer guard installation. Initial boot
PID37 and two controlled first-commit reconstructions (PIDs366,379) remain
alive; no new SpringBoard IPS appears, newest remains the21:06:04 PAC report.
Exception/NULL fallback is exercised on those launches. Non-null forwarding
is covered by the host regression fixture; no non-null runtime log was
observed in these three launches. This is bounded startup validation, not a
claim that every future crash is excluded. Display/rotation work can resume.

**Rotation transition isolated on crash-fixed76b6ff90:** publishing the native
90-degree plan (SBS device1 + gravity0) and allowing the native transition to
settle gives scene/interface4, activeInterfaceDegrees90 and host view rotation
-90. A subsequent same display.rotation90 succeeds. Immediate forced AX
rotation/early verification races this transition. Duo now waits up to2s for
actual native interface receipt after synchronized pose/gravity instead of
issuing a competing AssistiveTouch rotation. On failure owned physical state
restores and native restoration is awaited; ordinary devices keep their AX
path. Reply degrees/name use the verified logical receipt, while pose is read
back independently. Runtime multi-angle/touch acceptance remains pending.

**True landscape receipt (86eea0ac):** rotation90 now succeeds with native
physical pose1, gravity0, interface4/90 degrees and host view-90. Logical
screen is951x669 while VZ graphics/raw capture stay2007x2853. The two raw
fixed-panel injection paths agree at(665.6667,133.6667) in the landscape
window for panel-normalized(0.2,0.3). This establishes true landscape entry
and consistent raw paths; it is not yet full screenshot-coordinate acceptance.

A separate host contract bug is confirmed in source: the full `screenshot`
command saves vphoned's upright JPEG, but tap/swipe previously normalized its
pixel arguments against the unturned boot panel. The compact/raw VZ capture
used by display.geometry is different from that full screenshot. Add the
shared top-left screenshot->fixed-panel inverse to VPhoneDisplayOrientation
and use it for both windowed/headless tap/swipe; preserve one geometry for an
entire swipe. Prefer actual VZ panel dimensions and current guest orientation,
with the displayed view orientation only as the disconnected window fallback.
Geometry diagnostics now distinguish upright screenshot pixels/input angle.
Regression tests cover both native Duo panels through all four directions.

After native Duo pose settles, reassert only the same accepted AX angle to
refresh Icli's cached screenshot geometry and pointer state. This uses the
already-successful order from the isolation trial, rather than issuing AX
while the pose is still transitioning. Rollback similarly reasserts only after
native restoration settles. Runtime screenshot-coordinate matrix pending.

Input audit also finds that sendTouchEvent snapped every near-edge down to
normalized0.001/0.999 when guest edge-touch support was present. A normal tap
within the32-view-point edge zone could therefore move off its visible target.
Preserve the actual normalized point; retain native edge flags. Deliberate
trackpad home gestures already select an edge point in snappedScrollStart.
Validate a near-edge logical point through all four orientations and both
panels rather than accepting only center taps.

Extend the same original-Main native status lookup to the verified native
cover bounds466x678 /1398x2034, using the native
AxisAlignableSplitV68Cover profile's own notch metrics and requiring the
original factory to select that class. Main/root/scene identity stays exact;
no alias, second display, frame or input rewrite is introduced. This enables
independent outer-panel acceptance with the same mechanism. Outer runtime
provider/data/hit result is still pending; no claim is based on build alone.
