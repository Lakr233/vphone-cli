[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Inner panel: logical identity

## Singleton logical-identity preview (2026-10-26)

The next read-only preview uses complete effective-mode copies for both
678×951 inner and 466×678 cover, then native builder-derived identities
rooted at the one real Main. It records each identity's native Main/root/
UIKitMainLike/connection flags and confirms CADisplay object preservation.
Neither preview is published. The earlier bounds-only cover preview kept
the original 2034×2853 mode and was not a coherent active configuration.
The unused two-result expansion branch is now removed from the transform
implementation entirely; singleton replacement, if later tested, must keep
exactly one result. This does not retry the rejected virtual-panel type
promotion. Native arbiter/stage multiline descriptions are also added to
the same read-only inspection to reveal active orientation constraints.

**Observed result (42ab7eb3):** both native builder children preserve the
real CADisplay, displayID 1, type 0, connectionType 0, UIKitMainLike and
alwaysConnected. Inner is coherently 678×951/2034×2853; cover is coherently
466×678/1398×2034. Both are isMainDisplay=YES but isMainRootDisplay=NO.
Static FBSDisplayMonitor.mainConfiguration explicitly searches effective
configurations for isMainRootDisplay, and mainIdentity reads its identity.
Replacing the only root with one of these children would therefore remove
the native mainConfiguration. No singleton publication was attempted.

Native arbiter multiline output exposes the actual preference tree,
participants and policy specifiers. The baseline orientation validators are
AllUnknownOrientation and OrientationLock (lock orientation unknown).
The StatusBar participant supports All while the baseline Home participant
supports Pu. That excludes a simple StatusBar-supported-mask restriction.

The next default-off orientation pulse tests the remaining root-scene
contract: compare the real Main inner scene's native arbitrated orientation
with its hosted FBScene uiSettings.interfaceOrientation, and publish only
that native result through updateUISettingsWithBlock. It supplies no window
frame, transform or application orientation mask. It requires the actual
active scene to be inner on the real Main root, and restores the previous
setting after ten seconds. A separate read-only mutable-copy preview first
checks the dynamic settings setter ABI and confirms the original unchanged.
Runtime acceptance is pending; this is not a completed rotation fix.

**Preflight (b3747114):** the native mutable-copy test reports original=1,
current original=1, copied=4, frame unchanged at 678×951. The dynamic
interface-orientation setter is available and the copy is independent.
The active-scene pulse has not yet been exercised.

**Observer effect discovered before publication:** the detailed inspection
on the new inner instance starts at 05:53:58 and finishes at 05:54:02.
Its notification executes on SpringBoard's main queue. It formats complete
arbiter trees, controller/model descriptions and method inventories; the
automatic 15-second startup inspection can overlap pose tests. This creates
an invasive timing boundary in the previous short-wait observations. It
does not invalidate the logged field values, but delayed UI/negative
settling conclusions must be repeated without the heavy observer.

The next version removes automatic SB/backboardd inventories and moves the
heavy routines to explicit `.inspect.detail` / `.families.inspect` controls.
The ordinary `.inspect` emits one bounded JSON snapshot of actual scene,
root settings, screen/window rectangles and scalar directions, including
getter/collection elapsedMs. It traverses no class lists or model/arbiter
descriptions. Automatic completion snapshots use the same lightweight path.
The root-orientation pulse remains default-off with its ten-second restore.

**Quiet observation / layout evidence (a30e60db):** the first bounded JSON
snapshot takes 1.81ms; later baseline snapshots take 2.30ms and the awake
switch samples approximately 0.59ms. Heavy diagnostics run only on explicit
requests and are kept outside timed UI tests. Independent native providers
confirm default options=0 for D74/D76/D77. D77 itself is 4×6 with portrait
spacing size 669×951 and insets {82,145.5,219,145.5}; merely correcting the
family cannot establish the requested wide home grid. D76 uses 466×678
spacing, four columns/six rows and insets {54,27,70,115}. These are pure
provider previews, not active model/provider replacements.

An initial quiet switching sample captured black images: live device.snapshot
proved locked=true/screen_off=true after the static-analysis idle period.
That sample is not UI acceptance evidence. The repeated test explicitly
unlocks, waits for the home animation, visually verifies the actual home,
then waits six seconds in each size. With locked=false/screen_off=false,
Main config, UIScreen, root geometry and home/status window frames become
466×678 (native bounds 1398×2034), then return to 678×951 (2034×2853).
SB PID 37/start 1792966426.947735 and backboardd PID 61/start
1792966426.955885 remain identical. The awake cover screenshot still shows
clipped content and an overlapping right-side Dock; explicit inner restore
visibly recovers the baseline. Thus the earlier bad-cover result survives
quiet, settled revalidation and is not explained away by observer latency.

The next quiet single-Main inner-role/scene-orientation trial was rejected
by automatic approval before execution. The stated reason covers writing
the once marker, changing display role and force-recreating SpringBoard;
it requests explicit authorization for the concrete potentially disruptive
retest. The marker was independently read and returned ENOENT, confirming
no arm occurred. A specific approval question is pending. This is separate
from the earlier built-in virtual-panel type-promotion approval, which also
remains pending. No alternative route is used to execute either rejected
operation. Current machine stays on a30e60db with the native inner viewport
restored, no root-orientation pulse performed and no role probe active.

Safe static follow-up finds SBHAdjustableRootIconListLayoutProvider inherits
the default provider and overrides layoutForIconLocation. Its implementation
copies the base configuration and reads rootSettings.rootFolderSettings to
adjust layout metrics; it is not itself evidence of a shared display-role
solution. The underlying interface/layout family and role publication still
need coherent treatment, not another isolated forced-provider substitution.

## Pending orientation trial: recovery review

The single-Main role trial still requires the specific authorization already
requested; the automatic goal continuation is not that authorization. A
fresh read again returns ENOENT for its once marker. No role operation or
force restart is retried.

Source-only review strengthens the default-off root-orientation pulse before
that trial: it captures the original direction and the published direction,
requires a valid original value, uses a weak reference to the exact scene
instance, and cancels obsolete native update blocks with an atomic request
generation. Each settings block compares the current value before writing.
Restoration begins at ten seconds, preserves newer different values and
does not replay a prior instance's checkpoint into a reconstructed scene.
Temporary scene/profile lookup misses retain the checkpoint while its weak
scene reference remains live; a missing lookup alone does not prove removal.
It verifies server settings after submission, retries up to three times and
retains an unverified checkpoint for explicit retry. Logs distinguish
verified restoration, supersession, ended scene scope and pending recovery;
they no longer equate a submitted write with completed recovery. Exceptions
in settings/restoration blocks are caught and leave a retryable checkpoint.
These guards are built for review, not deployed or runtime-accepted. The
running machine remains a30e60db; the pending role authorization remains a
runtime-validation blocker.
