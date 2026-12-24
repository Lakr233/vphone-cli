[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Inner panel: single-root viewport

## Single-root effective viewport (2026-10-26, runtime pending)

The next experiment uses that verified native refresh to replace exactly
one effective Main configuration, preserving the original identity, native
mode and renderer. `copyWithOverrideBounds:` supplies 466×678 cover bounds
(or 678×466 when the raw configuration is landscape); requesting inner
returns the original native 678×951 configuration. No derived identity or
second transform result is added, respecting SBFBSDisplayTransformer's
singleton requirement. Activation is default-off and explicit via
`com.vphone.display.viewport.cover` / `.inner`.

Cover automatically requests native restoration after 45 seconds. A request
generation check prevents an older timer from overwriting a newer user
selection. A new SpringBoard instance also starts with the native transform.
Acceptance requires actual effective configuration, UIScreen/scene bounds,
visible UI, input mapping and process continuity in both directions; a
transform log alone will not establish screen switching or inner layout.

**Observed result (db4f509e):** effective Main publication reached the actual
SpringBoard UIScreen, changing its bounds to **466×678**, while its mode
remained **2034×2853**. Screenshot `/tmp/duo-viewport-cover.png` shows the
old home layout clipped at the smaller rectangle, including clipped widgets
and an absent Dock. This is not a usable outer screen. The timed restoration
returned UIScreen to 678×951; an explicit inner request also completed.
SpringBoard and backboardd PID/start time remained unchanged throughout.
Thus the native runtime configuration path works, but bounds-only copying
is insufficient and must not be called successful screen switching.

Native `FBSDisplayConfiguration.copyWithOverrideMode:` uses its own builder
to update effective mode, pixel size, native bounds and logical bounds
together. `FBSDisplayMode._copyWithOverrideSize:scale:` creates a virtual
frontend descriptor; it does not call CADisplay.setCurrentMode or
setDisplayProperties. The next revision follows these native copy helpers
for a coherent 466×678@3 effective descriptor, retaining the original
CADisplay and physical mode. It also reads window-scene coordinate bounds
and visible window frames so an updated UIScreen cannot mask stale windows.

**Observed result (c915dfd5):** UIScreen mode correctly became 1398×2034 and
bounds 466×678. Independent CADisplay readback still reported physical
2034×2853/120 Hz. However, window-scene coordinate space remained 678×951,
as did the status-bar, home, folder, wallpaper and other visible windows.
The screenshot remained clipped. An explicit inner request was issued
within the test sequence (before the 45-second timer), restoring the original
mode/bounds. Both system process PID/start times were identical before,
cover and inner. Effective mode updates alone therefore do not resize the
system's root scene.

SpringBoard's own `_shouldConfigureScreenDisplayConfigurationBasedOnSceneSettings`
returns YES. Native FBScene provides `updateUISettingsWithBlock:`, whose
block wrapper passes its mutable UI settings to the supplied block. The
next default-off experiment coordinates SB-main's root scene frame and,
when available, its FBS display configuration in one native settings update
after effective-mode publication. It targets the single server scene through
the existing displayProfileManager.fbScenes API, with runtime setter ABI
checks, request-generation checks and the same cover/inner restoration path.
No individual status-bar, Dock, icon or application window frame is changed.
Root server settings are also logged before mutation to verify actual classes.

The fe02bc25 read-only baseline identifies UIApplicationSceneSettings, but
its generic displayConfiguration KVC access raises an undefined-key
exception. Inspection catches it; SpringBoard remains alive and no root
geometry experiment was activated. The corrected path uses SpringBoard's
native FBS settings extension `sb_hostedDisplayConfiguration` /
`sb_setHostedDisplayConfiguration:`; the setter is present on
FBSMutableSceneSettings, inherited by UIMutableApplicationSceneSettings.
Individual optional-field read failures no longer abort the rest of the
display inspection.

UIKitServices also supplies the actual UISDeviceContext/UISDisplayContext
used by SBHScreenTypeForDeviceAndDisplayContexts. A read-only family probe
now creates native default contexts for the current configuration, mutates
only a distinct display-context copy's artworkSubtype, and asks that native
classifier for 0/2034/2853/2796. It never publishes a context or modifies a
screen/global device setting. This tests missing profile metadata separately
from geometry; the runtime classifier results are still pending.

**Observed result (6eca5020):** native root inspection succeeds. The profile
owns SB-main, SB-systemAperture and SB-systemApertureCurtain, all FBScene
objects with UIApplicationSceneSettings, original frame 678×951, hosted
Main configuration and interface orientation 1. The guarded SB-main
transaction changed its server frame and actual scene coordinate bounds
to 466×678. All visible windows nevertheless remained 678×951, and the
screenshot was still clipped. Explicit native-inner restoration updated
the root back to 678×951; both system process PID/start times remained
unchanged. No individual window resize was attempted.

The pure native context classifier returned D74 for every artwork-only
candidate (0/2034/2853/2796). Artwork alone is therefore not established as
the remedy. A follow-up pure-copy probe also records the default context's
actual geometry and classifies explicit copied configurations at 678×951,
669×951 and 466×678. These preview sizes are never published.

Further static tracing identifies a common stale-context candidate:
SBWindowScene._sbDisplayContext calls
`+[UISDisplayContext sb_defaultContextForDisplayConfiguration:]`. For
isMainRootDisplay this factory directly returns the cached embedded default
context; other displays receive a context built from their configuration.
The next default-off probe scopes that factory to the exact UISDisplayContext
class, real primary Main, and an explicit test flag. It returns a mutable
copy with the current FBS configuration, leaving the cached context intact.
Root geometry transactions now select all profile scenes by matching display
identity rather than enumerating window/component names. Native factory
behavior is restored after explicit/timed inner restoration; generation
checks prevent stale work from overwriting a later request. Runtime window
reflow with this shared context adapter remains pending.

**Observed result (bf39730c):** native context-copy calls report cached and
configured geometry already equal at 466×678. All three root profile scenes
receive frame 466×678; main UIScreen/mode and coordinate bounds agree.
Visible system windows still remain 678×951 and the screenshot is clipped.
The cached-default-context hypothesis is therefore rejected. Its replacement
hook/notification were removed from source; runtime inner restoration also
returned the experiment to native behavior with unchanged process start times.

The pure-copy geometry classifier independently returns D74 for 678×951,
D77 for 669×951 and D76 for 466×678, with the original context confirmed as
FBSDisplayConfiguration 678×951. This identifies an actual native-table
mismatch for the requested custom 678-point inner width. The target is not
silently changed to 669; canonical geometry is only a classification preview.

Static window policy gives a further explicit boundary:
SBWindow._shouldResizeWithScene returns the negation of
`screen.displayIdentity.isMainDisplay`. Home windows on Main thus do not
take the ordinary scene-resize path. SBStatusBarWindow instead inherits the
UIWindow resize behavior and opts into size-class adjustment; its other
runtime resize/hosting flags still require readback. The diagnostic now
records those flags, scene-derived window bounds, and UIScreen reference
bounds without changing a window.

A separate default-off `com.vphone.display.viewport.pipeline.cover` test
coordinates the effective mode/root settings, observes the real Main scene
geometry callback, then requests one native SpringBoard pipeline orientation
refresh with the current unchanged interface orientation, zero duration and
the native force option. The method validates orientations 1–4; runtime ABI
and generation checks scope this to the current SB-main geometry commit.
The original delegate callback is always preserved. Inner restoration uses
the same coordinator, and no individual window frame setter is called by
the component. Visible window reflow under this native refresh is pending.

**Observed result (2061f359):** the native pipeline refresh executes at
orientation 1 for cover and inner generations, but still does not resize
the windows. Runtime native gates narrow the problem: status-bar windows
are scene-sized, non-hosted, SDK transform rotations enabled and allowed
to resize; home/folder windows have the same flags except
_shouldResizeWithScene=0. Both report native sceneBoundsInWindowOrientation
466×678 while retaining frame 678×951. UIScreen reference/unjailed/native
bounds also match the effective cover mode. This rules out another missing
rectangle or hosted-window exclusion for these observed windows.

The next default-off `com.vphone.display.viewport.resize.cover` test extends
the virtual Main's resize capability only during one scoped native geometry
propagation. The SBWindow base predicate preserves its original answer
except for windows belonging to the exact currently-propagated scene.
The shared scene callback notifies only windows already marked scene-sized,
using their native `_sceneBoundsDidChange` implementation. UIKit itself
calculates/sets its frames and size classes. The component supplies no
individual window rectangle and branches on no status-bar/Dock/widget class
names. Profile ownership, display identity, current geometry, ABI and request
generation are checked before propagation. Per-scene generation stamps
prevent recursive/repeated updates; the scoped capability is restored in
`@finally`. Native-mode/root restoration follows the existing inner path.
Actual visible reflow is still pending.

**Observed results (ab83c88e / 3e74efa3):** full native
`_sceneBoundsDidChange` propagation notifies 16 scene-sized windows and
changes 13 frames on each cover/inner generation. Cover is visibly unusable:
content is offset/clipped and the Dock becomes vertical with overlapping
icons. Explicit inner restoration visibly recovers the baseline; SB and
backboardd PID/start times do not change. An isolated SB restart was performed
only after that successful restoration to clean the next probe's state.

The follow-up 3e74efa3 calls only UIKit's native
`_resizeWindowFrameToSceneBoundsIfNecessary`, preserving SpringBoard's
transform-layer handling. It produces the same 16/13 counts and the same
bad cover layout. Actual status/home window and root-view frames/bounds are
466×678, interface orientation remains portrait (1), and both window/root
affine transforms are identity. The extra transform-layer callback therefore
does not explain the failure. UIScreen, effective mode, root scene and these
windows agree, but downstream home layout policy still disagrees. Explicit
inner restoration returns all observed geometry to 678×951 and visibly
recovers the baseline. SB PID 37/start 1792961169.9321101 and backboardd
PID 61/start 1792961169.940402 remain unchanged across both directions.
These are geometry propagation results, not usable display-switch acceptance.
All adapters remain default-off; no hardware mode/type/count change is used.

**Native policy readback (ce4ec5ed):** a landscape-left open-flat pose
changes TRA device-orientation inputs/current/nonFlat to Ll and
systemArbitratedDeviceOrientation to 3. supportsLiveDeviceRotation=1 and
continuousFoldPinnedInterfaceOrientation=0, but the arbitrated interface
orientation stays 1 and the home controller's supported mask is 2.
The actual manager/provider remains D74. On cover resize the content/folder
views themselves do become 466×678, still portrait, while native dockEdge
changes 4→8 and the visible region shrinks to 346×678. This is downstream
policy disagreement, not merely an unresized intermediate view.

Static tracing of SBHomeScreenController initialization reveals the actual
rotation capability gate: UIDevice idiom Pad/CarPlay or scene.surfaceType
equal to inner (2). Its isRotationSupported getter returns that cached result.
The current .default surface therefore explains the phone home rotation
exclusion independently of the size-family mismatch. No arbitrary rotation
mask or per-app orientation override has been added.

A separate default-off, consumed-once startup experiment tests content
readiness for a virtual machine with one active physical fold surface.
After the native resolver registration, it may request native resolution
only when there is exactly one connected real Main root and exactly one
nonexternal inner proxy. It neither creates/promotes a software CADisplay
nor emits two transformed configurations. The ordinary FoldingDual content
policy then resolves the real inner surface at an explicit open-flat pose.
The test retains 678×951 and requires an isolated SB reconstruction after
the 30-second render-metadata probe expires to restore baseline policy.
The flag is consumed before hook installation; the next SB instance has no
adapter. This differs from the rejected built-in virtual-panel retest and
does not arm its flag. Runtime acceptance remains pending.

**Observed result (75951707):** the scoped registration hook fires with one
real Main and one nonexternal inner proxy. Native FoldingDual resolution
progresses from unknown to primaryContent on .inner, and constructs the
home controller with supportedInterfaceOrientations=30 (all four), compared
with mask 2 for the baseline .default surface. No per-app rotation mask was
changed. The native policy gate identified above is therefore confirmed.
The manager/provider nevertheless remains D74 at 678×951, the grid stays
narrow, and TRA interface orientation remains portrait despite Ll device
inputs. A second bounded test with a settled home scene and the normal
display.rotation=90 request also returns "did not apply". This is partial
native content/rotation-capability progress, not rotation acceptance.

Both tests expire the render metadata and reconstruct a fresh, unarmed SB
instance. Live traits return surfaceType 0; a current screenshot confirms
the original portrait main screen and horizontal Dock. The SB crash query
returns zero reports. An in-guest MercuryPosterExtension crash banner was
visible during one sample; no attribution to this experiment is established.
No virtual-display type promotion, second source or hardware mode is used.
The next read-only diagnostic adds the pipeline's native orientation-state
description, scene.surfaceType and arbiter method inventory to identify the
remaining interface-orientation policy. The original 678×951 target remains
in force pending the user's separate size preference answer.

**Correction after reviewing the full second-test image/window log:** the
rotation RPC refusal is not proof that native rotation stayed portrait.
The second sample's Home window, root view and icon content are 951×678,
Home interface/effective orientation is 4, and TRA interface orientation is
also 4. The host screenshot is 2853×2034. StatusBarWindow remains 678×951
at orientation 1, and content is visibly clipped/misaligned. Thus native
inner-role rotation does occur, while global readback/rotation acceptance
and the system-window/profile layout disagree. Do not repeat the earlier
"interface orientation remains portrait" interpretation for this second
test. The requested usable rotation still fails acceptance.

Default legacy Main also renders a working home while the fold content
coordinator's primary/active scene getters are nil. A nil getter must not be
reported as no UI. The read-only diagnostic now also inspects SpringBoard's
actual embeddedDisplayWindowScene/activeDisplayWindowScene accessors.

During rotation testing Auto-Lock was temporarily extended from 60 to 600
seconds. Its existing setter inserts rangeMinimum=120 when absent. Restoring
value=60 plus a profiled refresh therefore produces an effective 120 seconds.
The current complete UserSettings input was verified as only
restrictedValue.maxInactivity={value:60,rangeMinimum:120}. Automatic approval
rejected both a direct replacement and a freshly-read/preserving merge that
removes that added minimum, citing possible deletion of other managed fields.
Neither rejected write executed. Explicit user confirmation for this narrow
restoration is pending; do not describe Auto-Lock as restored to 60 meanwhile.

**Latest read-only baseline (0bdf35ef):** SpringBoard's actual scene accessors
now expose the default Main even when the fold coordinator getters are nil.
The native pipeline reports sceneSurfaceType=0, portrait layout/interface
orientation and both backlight predicates YES. Native TRAArbiter exposes
orientationResolutionStage, inputsValidationStage and multiline description
APIs; this is a concrete inspection path for remaining policy decisions.

A further bounded single-inner sample uses pose alone, with no AX rotate
request/rollback. Three seconds after Ll input, global AX/native layout are
still portrait; three seconds after the next Pu input, AX returns 90 and
native layout/interface orientation is 4 while device inputs are Pu. Both
samples preserve sceneSurfaceType=2 and show StatusBarWindow still portrait.
This establishes a delayed/disagreeing interface result, not the cause or a
correct rotation implementation. Do not infer that a pose RPC reply or its
first global orientation readback proves settled UI. The metadata probe
expires, the startup flag is consumed, and the cleanup reconstructs an
unarmed default SB. The native 669×951 size trial and the separate managed
setting restoration confirmation remain unanswered.

Final cleanup readback caught a further boundary: a fresh unarmed SB had
returned to default surface metadata, but pose readback was Ll and the
capture was still sideways. Reconstructing SB alone is not sufficient
restoration proof. Explicit display.posture(open-flat, portrait) plus the
ordinary display.rotation(0), followed by a three-second wait, produced
pose orientation/device_orientation=1, global interface degrees=0 and a
visually normal 2034×2853 portrait home with horizontal Dock. The same
0bdf35ef component remains installed, with all startup experiment flags
consumed; Auto-Lock remains the separately disclosed 120 seconds pending
approval to remove the test-added input minimum.

Native persistence explains that cleanup reappearance: unlike the old
single-default baseline, the inner content experiment populated
SBFDevicePoseLastKnownCMMagicPose with device=3/cover=4/inner=3 and
isAvailable=true. Restoring live pose alone did not rewrite that cache.
Its complete current dictionary was read and preserved; only isAvailable
was reset to false to invalidate the experiment's saved horizontal pose.
The angle cache was already unavailable. This touches no managed setting.
An additional fresh-default-SB restoration check follows this invalidation.

That fresh-instance check reports override orientation=0, physical
device_orientation=3 and AX interface=0. Invalidating the saved override
does not reset the underlying CoreMotion physical pose. Explicitly setting
open-flat/portrait again restores orientation/device_orientation=1 and the
verified normal portrait home. Leave that live state in place; do not claim
the physical CoreMotion source or restart restoration is fixed by the cache
invalidation. Final installed/bound environment: 2.12.1-local.0bdf35ef.
