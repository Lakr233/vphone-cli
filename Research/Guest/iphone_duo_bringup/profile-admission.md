[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Inner panel: content policy and profiles

## Native content policy versus scene surface (2026-10-26)

`83435b6f` was built, installed, bound and deployed on duotest-m5; guest
environment update reported that exact version and vphoned answered after
5 seconds. Read-only inspection of the real coordinator's `_resolver` finds:

- The prevailing policy is already **FoldingDual**, with primary content
  requested on **.inner** while the hinge provider reports openFlat/180°.
- Its only display proxy is **legacyMain**, whose surface is **.default**.
  Applied/target mode is `.primaryContent` (enum 2), not an inner-screen role.
- `SBCoverDisplayConfigurationTransformer.activeTransformMode` is 0,
  applied cover insets are zero, and both hardware identifiers are nil.
- The actual SB-main UIScreen is 678×951 at 3x, and its scene already has
  regular horizontal/vertical size classes while retaining Phone idiom.

Thus pose delivery and policy selection work, but the native scene surface
classification does not describe an inner/cover pair. Neither always-
connected count nor mode 2 proves that classification. Next investigation
belongs at the ShellSceneKit display/profile-to-scene boundary, which feeds
the common scene traits; no per-widget layout override was introduced.
The native SBF surface names are default=0, cover=1, inner=2, type3=3;
content mode names are unknown=0, disabled=1, primaryContent=2,
auxiliaryContent=3. These are decoded from this guest's symbol-backed tables.

The shared native source has now been traced further: ShellSceneKit
`FBSHardwareSource.resolveDisplay(hardware:)` reads
`CADisplayHardware.bksDisplayTraits.surfaceType`; the hardware initializer
fetches those traits through `BKSDisplayService.traitsForDisplayUUID:`.
backboardd `_BKDisplayXXGetDisplayTraits` obtains the render display's
`extendedProperties`, reads the CFNumber `DeviceSurfaceType` (defaults to
zero when missing), and builds `BKSDisplayTraits`. This is render-display
metadata, not proof of an IORegistry property. The ShellSceneKit conversion
preserves known surface values 0/1/2.

A new default-off probe intercepts only
`CAWindowServerDisplay.extendedProperties` in backboardd for deviceName
`primary`, adds `DeviceSurfaceType=2` to a copy, and automatically returns
to native metadata after 30 seconds. It preserves the native source ID,
mode, display count and remaining properties. Runtime activation requires
the explicit `com.vphone.display.surface.inner` notification. The next test
recreates only SpringBoard during that window to test native profile/scene
construction; this diagnostic setup is not no-restart fold acceptance.

**Observed result (0932888f):** primary extendedProperties was originally
nil. During the probe, native traits became inner and the existing
`legacyMain` proxy changed to `.inner`, preserving Main identity/count 1.
SpringBoard stayed alive (PID 279), but its resolver remained `Ready To
Resolve: NO` with no primary/active scene even after a fresh open pose.
Static `_startResolvingContentModeOfDisplay:` explains why: for inner it
requires a cover proxy, and for cover it searches for an inner proxy before
resolving a folding device. A default surface, by contrast, becomes ready
immediately. No readiness check was patched. After the 30-second metadata
restore, a SpringBoard-only kickstart restored `.default`, readiness YES
and SB-main. backboardd PID 61 and start time were unchanged throughout.

The next bounded probe supplies both metadata roles: real primary as inner
and the owned CA software display as cover. The software display has a real
UUID (unlike primary's nil uniqueId), so BKS can query it separately. Native
connection types and identity factories remain untouched. This tests whether
correct surface metadata suffices to construct the pair without the prior
wrong built-in adapter. Its default 1x scale and lack of reported cloning
support are known limitations, not accepted cover/rotation behavior.

**Observed result (47b16e3f):** Main native traits read back as surfaceType 2;
the real software source was connected as Unknown[7-1] (connectionType 3,
not UIKit-main-like, not always-connected). It did not create a cover window
scene; the resolver still had only legacyMain/.inner and remained not ready.
No SpringBoard crash was observed during this metadata-only experiment.
After expiry the probe display was removed and a SpringBoard-only kickstart
restored Main-only/default traits, SB-main and readiness. Actual screenshot
`/tmp/duo-pair-restored-home.png` confirms a usable home screen with the old
narrow grid; it is recovery evidence, not inner-layout success.

The proposed follow-up combines the primary surface change and intended cover metadata with the
previous one-shot built-in metadata adapter. Automatic approval review
rejected that specific retest because the adapter previously crashed
SpringBoard and the interruption requires explicit user approval. The
rejected command did not run; readback confirms the one-shot marker is
absent. The guest stays at the recovered baseline while that approval is
pending. No alternative execution route was used.

Additional read-only analysis resolves the previous crash more precisely:
the fault at `ManagedDisplaysController.scene(_:didUpdateIsCloningSource:)`
is its **"Cloning source already exists: "** assertion, in
`ManagedDisplaysController.swift` line 38. It is not an optional-unwrapping
failure. Before that earlier test, both surfaces were unspecified/default.
Correct inner/cover roles may affect primary/auxiliary content selection,
but whether they remove the competing-cloning-source condition is still
unverified. Do not suppress this invariant or report the retest as passed.

## Profile admission predicate and separate trait readback

Read-only disassembly of the current guest's
`SBDDisplayProfileManager.managedProfilesForDisplay(_:)` resolves its first
admission condition: `display.kind == .main || display.connection ==
.integrated`. The enum cases were resolved through the actual import
targets and symbol-backed case descriptors, not inferred from tag numbers.
Unknown software displays fail both branches regardless of surfaceType;
this accounts for the absent cover managed scene in 47b16e3f. The existing
one-shot adapter changes the second condition, but the crash-prone combined
retest remains approval-gated.

A safer independent check is prepared: inspection queries BKS native traits
for the owned software display's actual UUID, as well as primary's nil UUID.
This can verify whether cover metadata reaches the service while leaving
the software display untagged/disconnected and keeping SpringBoard alive.
No panel-type adapter, scene rebuild or framebuffer mutation is needed for
that readback. Main's successful inner readback alone was not proof of a
complete pair.

The first 29bb799e readback did not see the new untagged CADisplay in the
SpringBoard client's cached inventory, although vphoned's explicitly
refreshed inventory confirmed its real UUID. Main traits read back as 2;
the existing default scene remained ready, and SpringBoard PID/start time
were identical before/during/after this independent test. The software
probe was removed. The reader now explicitly invalidates the local
CADisplay inventory before enumerating it, without changing display modes.

Additional static tracing of `FBSDisplayMonitor.updateTransformsWithCompletion:`
shows a per-source `_updatable` check before the transform-invalidation
update path. This provides a concrete distinction to inspect after the
earlier no-op compatibility-monitor refresh. Source observations now also
record public monitor initialization, actual transformer class, per-source
updatable flags and the targeted source methods. It is not yet evidence
that FBDisplayManager's source is non-updatable or that another monitor
has been identified. Core source update functions absent from its runtime
method list must not be assumed to be swizzlable ObjC selectors.

**Observed result (baa0b497):** explicit local CADisplay inventory refresh
lets the independent query reach both BKS records: primary/nil UUID reports
surfaceType 2, and the real software UUID reports surfaceType 1. The probe
display stayed untagged and disabled, no scene was rebuilt, and SpringBoard
PID 37/start time were identical before/after. The probe was removed.
This verifies metadata delivery independently of the still-unmet integrated
scene admission condition. Home's own readback is artwork subtype 0,
BSPlatform deviceClass 0 and homeButtonType 2. No public-monitor init hook
calls were observed; those hooks do not establish the actual monitor owner.

The main-source invalidation gate is now source-derived: native monitor
initialization takes `mainDisplay.isExternal` as the main source's trigger
mask; source initialization sets `_updatable = (triggers != 0)` and
`_observing = (triggers & 1)`. For the measured non-external main panel this
creates an explicit-refresh skip even though the transformer is present.
Additional sources use trigger 1. These are instruction/call-flow findings,
not yet an in-process flag readback.

A separate default-off `com.vphone.display.invalidation.pulse` diagnostic
validates the Main source/BOOL ivar ABI, temporarily enables only its
`_updatable` flag, calls the native monitor refresh, then restores the prior
flag in `@finally`. The original transform result passes through unchanged;
no viewport, panel type, physical mode or identity is replaced. A logged
transform-call delta plus process/scene continuity is required before using
this route to implement any logical bounds change. This is independent of
the still-pending built-in-panel adapter retest approval.

**Observed result (087cc63d):** live source flags are `[0,1,1,1,1,1]`, matching
the static main/external trigger distinction. The reversible pulse reached
the original SBMainDisplayConfigurationTransformer: native completion
reported transform calls **1 → 2**. The flag was restored immediately;
independent inspection again read Main=0. SpringBoard PID/start time and
backboardd PID/start time were identical before/after, and SB-main/678×951
remained unchanged. This explains the earlier completion-without-transform
result and establishes actual runtime delivery without the rejected panel
classification retest.
