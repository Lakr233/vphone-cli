[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Inner panel: display modes

## System-wide acceptance and rejected UI-only approach

The user explicitly requires correct status bar, Dock and rotation in
addition to inner-screen home layout and live inner/cover switching.
Per-application layout fixes are not an acceptable final solution.

`7f5eff72` (mapping both D74 and D76 requests to D77) still produced a
narrow grid. The diagnostic `73dbf17b` read the active root layout:
the folder view is 678×951, its provider is D77, but its native config is
4×6 with portrait insets `{82,145.5,219,145.5}`, list-spacing size
669×951, and dock background insets `{0,134,21,134}`. Thus forcing D77
does not establish a full-width system display state; it introduces its
own status/Dock mismatches and is rejected as the implementation path.
The provider substitutions and experimental inner/cover notification
handlers were removed from source. The machine is being restored to the
non-mutating `63a6dba0` diagnostic baseline.

With the screen awake and rotation unlocked, a 90-degree request was
refused on both SpringBoard and Settings. The virtual accelerometer is
enumerated, its orientation sink reports ready and deliveries, and the
interface still reports 0 degrees. `display.posture` also installs a
test-automation pose override with a default portrait orientation; changing
that override to landscape-right did not produce an interface rotation.
Its interaction with normal rotation is a hypothesis, not a demonstrated
root cause. Do not "fix" this by independently rotating UI components.

The remaining investigation is the shared display boundary: logical display
roles/modes and their propagation into display/scene traits, safe areas and
orientation transitions. One coherent state change must drive home layout,
status bar, Dock and ordinary app scenes. Verify both directions of the
screen switch and portrait/landscape without VM or SpringBoard restart.

## System mode boundary (2026-10-25, live read-only evidence)

The baseline rollback completed and booted in 5 seconds. Build
`b21d1148` adds `display.modes`, a read-only CADisplay query. On the guest:

- primary LCD is displayId 1, displayType 0, native bounds 2034×2853;
- its only advertised mode is 2034×2853 at 120 Hz;
- `allowsVirtualModes` is false, but both `setAllowsVirtualModes:` and
  `setCurrentMode:` exist;
- five wireless display objects have zero bounds and no modes. They are
  not evidence of five usable/always-connected panels.

This is a candidate for changing logical mode inside the guest without
asking VZ to replace its physical framebuffer. It is not proven support.
A built follow-up exposes a bounded `display.mode` experiment: request
dimensions no larger than the native framebuffer, preserve the original
mode, read CADisplay back, and request rollback on a mismatch. Independent
`device.screen`, screenshots, display configuration and process continuity
are required even if its local mode readback matches. The experiment's
install is currently waiting for renewed administrator authorization.

All old identity-padding hooks are now observational pass-throughs in
source, in addition to removing provider substitutions. They must not
invent duplicate identities if the new transition starts exercising a
previously unused accessor.

## Mode switching negative result: no arbitrary IOMFB modes

`ca1e88b5` tried 1398×2034 through `CADisplay.setCurrentMode:`. It raised
"mode ... is not valid for display ...". Explicit restoration succeeded;
independent screen readback remained 678×951, and SpringBoard PID/start
time were unchanged. Static analysis of the **guest** QuartzCore resolved
CADisplay's method metadata correctly (relative list-of-lists, then the
cache's shared selector base). The setter checks `mode._display == self`
and nonzero `mode._mode` before constructing CADisplayProperties.

More importantly, the guest implementations of `allowsVirtualModes` and
`setAllowsVirtualModes:` are deprecated stubs: the getter returns false,
the setter logs and returns. Their diagnostic strings explicitly say
"is deprecated!". Runtime mode enumeration after the attempted enable
still showed false and only the native mode. The mere selector-presence
fields in `display.modes` must not be treated as actual capability.

`27f93d44` then sent the same bounded request through
`CADisplayProperties.currentMode` / `CADisplay.setDisplayProperties:`.
It reached the display service but **crashed backboardd**, not a valid
transition: incident `CADFABE7-D598-47D2-9F09-32FE71FE0D12`,
`backboardd-2026-10-25-225733.ips`, SIGABRT in
`com.apple.coreanimation.display.primary`. The stack is
`Server::set_display_properties` → `IOMFBDisplay::set_mode` →
`IOMFBDisplay::update_framebuffer_locked` → `abort`. backboardd restarted
from PID 61 to 291, while the caller remained waiting on the lost service.
This rules out supplying an arbitrary hardware mode through this route;
do not suppress the abort or claim a no-restart switch.

The waiting requests were closed after collecting the crash, and the VM
was stopped for recovery. The experimental `display.mode` write entry has
been removed from source; only read-only `display.modes` remains. Recovery
build/deployment is in progress. Further work must preserve the native
framebuffer and investigate supported logical-display/scene configuration
or render-server virtual-display facilities, with real bounds and input
mapping acceptance. No per-app geometry workaround was retained.

**Recovery verified:** `862de5d7` is bound and deployed; vphoned answers
after 5 seconds and `display.mode` returns Unknown method. This build keeps
only the read-only mode inventory and observational hooks. The pose ABI was
also checked against the actual SpringBoard receiver: the first 64-bit
field is copied directly into pose state, while the following 32-bit fields
feed the synthetic magic event and hinge-angle lookup. It is not evidence
of an overlooked bitmask argument. Further direction work needs readback of
the actual device-pose provider and its display transition consumers.

## Pose delivery verified; display-content coordinator next

`display.pose` now reads the actual SpringBoard snapshot via
`SBSTestAutomationService.getDevicePose`, whose guest ABI is
`{?=qiii}16@0:8`. The completion-based spelling belongs to the server
protocol and is not a client method. Build `8d497ab4` booted in 5 seconds.
An explicit open/landscape-left request with a 100 ms hinge sweep returned
normal hinge-provider readback; `display.pose` then returned orientation 3,
device_orientation 3, hinge 3, tabletop 0, while `display.orientation`
remained 0. Thus pose delivery is demonstrated, but scene/display
transitions do not follow. The hinge unit tests also passed after restoring
an accidentally truncated source tail; the failed link was never deployed.

Static metadata identifies the shared downstream component
`SBDisplayContentModeCoordinator`, with
`poseProvider:didUpdateFromPose:toPose:`, `primaryWindowScene`,
`activeWindowScene`, `currentTransitionContext`, and
`displayContentModeForWindowScene:`. SpringBoard exposes it through
`displayContentModeCoordinator`. A read-only diagnostic now inspects these
objects on the main queue after boot, or on
`com.vphone.display.inspect`; it does not replace layout values or force a
transition. This observation is intended to locate the shared state break
before choosing any mutation.

## Shared posture fix and software-display lifecycle probe

The coordinator exists. With open-flat and closed poses it reports the same
`SB-main` as primary and active window scene, content mode 2, and no current
transition context. The pose provider's own description changes correctly
between `.openFlat` and `.closed`; this is not merely an RPC echo.

A separate real bug was observed: the boot restore ladder replayed its old
open posture after a successful user close. `GuestFoldPose` now cancels the
ladder before an explicit validated posture request and stops retrying after
the new pose readback confirms restoration. Publication and cancellation
share a lock, so an in-flight retry finishes before the explicit request.
On `d5b17793`, a close issued just after boot still read hinge=1 after
121 seconds, beyond the old 90-second ladder. This fixes state ownership;
it does not by itself fix display layout.

An explicit, non-automatic backboardd experiment uses
`CAWindowServerVirtualDisplay.initWithOptions:` and `CAWindowServer.addDisplay:`.
The guest initializer's recovered keys are `kCAVirtualDisplayWidth`,
`kCAVirtualDisplayHeight`, `kCAVirtualDisplayUpdateRate`, and
`kCAVirtualDisplayName`. It registered displayId 7, type 3, name
`VPhone Cover Probe`, 1398×2034@60, while primary remained 2034×2853 and
backboardd PID/start time were unchanged. SpringBoard still kept only
SB-main/mode 2. Thus software rendering topology can be added without
changing the hardware mode, but its FrontBoard/Duo role is not established.

The explicit remove call returned and cleared the retained probe reference,
but the daemon's CADisplay list still showed id 7. Removal is not yet claimed
verified: CADisplay caches its inventory. The next probe calls
`CADisplay.updateDisplays` (verified in guest code to invalidate its cache),
logs the render server's own display inventory after add/remove, and reads
the existing FBDisplayManager monitor's connected/always-connected identities.
These are diagnostic reads, not evidence that normal SpringBoard consumers
previously called those getters. Never duplicate identities to fake this
missing connection.

**Inventory boundary verified on `6004bbe4`:** adding the probe puts id 7 in
both the render server's `displays` and refreshed CADisplay inventory. The
existing SpringBoard FBDisplayManager monitor still reports exactly
`connectedIdentities = {Main}` and `alwaysConnectedIdentities = {Main}`;
the active scene remains SB-main/mode 2. Thus the missing integration is
between render-display registration and the system display-identity/scene
publication path. A second CA display alone does not make a Duo panel.

Removal is now verified without a VM/backboardd restart: the render server
inventory loses the named probe, and a cache-refreshed CADisplay query
returns ids 1–6 only. The previous id-7 readback after removal was stale
client inventory. The experiment is left removed, with native primary
geometry unchanged. Follow the central BackBoard/FrontBoard identity
publication boundary, not a fabricated duplicate Main identity.

## Identity publication predicates (2026-10-26)

The BackBoard `GetSystemIdentifiers` path resolves a particular render
display and reads that object's `systemIdentifiers`; it is not a global
list of panels. Runtime sampling found one UUID on the primary display and
nil on the software display. No identifier value was written or duplicated.

`FBSDisplayMonitor.allowsUnknownDisplays` was already true. Enabling it
again made no difference. `system.respring` is unsuitable for isolating
initialization: its implementation explicitly includes the restart-render-
server option. A subsequent `services.kickstart` of only SpringBoard did
preserve backboardd PID/start time and id 7. The newly initialized monitor
then contained source `7-7`, but it was **disconnected**; connected and
always-connected identity sets still contained only Main.

The software display was initially `enabled=0` despite valid size/mode and
`isSupported=true`. Explicit `setEnabled:YES` read back 1 without restarting
backboardd; it still did not connect the FBS source. Main has pointScale 3,
the software display pointScale 1; neither scale nor hardware mode was
changed by this probe.

Guest FBS source-update code now explains a concrete predicate: except for
always-connected sources, a zero CADisplay tag or empty mode list clears the
raw configuration. The software source has tag 0. Guest
`NSStringFromBKSDisplayTags` identifies bit 16 as `unknown`; the other
documented bits are hidden, debounce, AirPlay, musicOnly, car,
carInstruments and continuity. The next experiment resolves the unknown bit
through that guest function and tags only the owned software display, then
observes real FBS identity creation. It does not declare a second Main or
change the physical display type. Connection/role acceptance is pending.

**Tag connection verified on `86558897`:** after a software display source
had been enumerated, applying the guest-described unknown tag (65536)
caused its FBS raw configuration to be constructed and passed through the
normal transformer. A later asynchronous read showed connected identities
`{Main, Unknown[7-1]}` with the same SpringBoard PID 278/start time across
the tag change. No identity was copied or manually inserted. The new
identity has displayID 7, type 7, connectionType 3, UIKitMainLike=false and
alwaysConnected=false. The always-connected set and active SB scene remain
Main/SB-main. This establishes real connection publication, not Duo role
acceptance.

The enabled-state test was also completed: the virtual display starts
disabled, explicit enable reads back true, and a fresh SpringBoard can
enumerate source 7, but it remains disconnected while tag is zero. This
separates source discovery, enabled rendering, connection tagging and
built-in-panel role classification.

Destroying a connected tagged display removed it from the render server
but left the FBS identity cached. The test was cleaned by a SpringBoard-only
kickstart after removal; final reads confirm connected/always-connected
sets contain Main only, pose remains closed, and backboardd PID 61 is alive.
Future transient cleanup must publish tag=0 and verify disconnection before
destroying the render object. Permanent emulated panels should keep stable
objects/identities across screen selection instead of being created and
destroyed for each fold.

## One-shot built-in software-panel adapter (2026-10-26, acceptance pending)

The next experiment adapts one owned render display at the common metadata
boundary in SpringBoard: only a CADisplay whose native type is virtual (3)
and deviceName is exactly `VPhone Cover Probe` reports built-in type (0) and
pointScale 3 to the native FBS source factory. All other displays pass
through. It preserves the render server's real display ID, modes and
connection seed; no FBS identity is copied or inserted into an array.
The guest classifier's built-in branch supplies UIKit-main-like and
always-connected attributes, which are the measured differences from
Unknown[7-1]. This is an emulated-panel role adapter, not a home-screen grid
or Dock override. Its actual scene behavior is unproven until runtime reads.

Activation is deliberately one-shot: SpringBoard consumes
`/var/mobile/Library/Caches/vphone-duo-internal-panel.once` containing `1`
before installing the metadata hooks. A subsequent SpringBoard instance
without a new marker stays on the baseline, including after a crash. The
test must verify two native always-connected identities, correct logical
sizes, resulting window scenes, and real fold/rotation behavior. The
physical framebuffer/mode remains untouched.

**Observed result:** the one-shot adapter produced
`Unknown.main[7]`, 466×678 at 3x, and native always-connected count 2.
SpringBoard then trapped in
`ManagedDisplaysController.scene(_:didUpdateIsCloningSource:)` while
activating a managed display profile (incident report
`SpringBoard-2026-10-26-005058.ips`). The next instance had no one-shot
marker and returned to ordinary Unknown[7-1]/count 1. The probe display was
removed and SpringBoard-only cleanup restored the baseline. Count 2 alone
is therefore insufficient: an Unknown render display is not a complete
Duo main/cover role, and the assertion must not be suppressed.

## Native root-derived logical configuration (2026-10-26, preview pending)

Guest `FBSDisplayConfigurationBuilder.buildWithError:` has an explicit
identity-derivation branch: setting uniqueIdentifier creates a new identity
with the original identity (or its existing root) as parent, preserving
display ID, connection metadata and root semantics. This is distinct from
duplicating Main or changing an unrelated virtual render display to Main.
The transform protocol returns a set, so one native source can publish
distinct effective logical configurations.

The next experiment previews a copy of the real Main configuration with
cover bounds 466×678 and a stable uniqueIdentifier `vphone-duo-cover`, built
by that native builder. It validates the resulting parent/unique ID before
any publication. A default-off in-process switch can then request
`FBSDisplayMonitor.updateTransformsWithCompletion:` to add/remove the
projection through the original source's transform result. The original
physical mode and render display are retained. Preview/scene acceptance is
not yet established. A macOS scratch attempt could not obtain an iOS-style
Main FBS monitor and trapped before reaching the builder; it supplies no
negative evidence about this guest derivation path.

**Observed result (4efbeb4b):** guest preview successfully built
`Main+<vphone-duo-cover>` with root Main, cover bounds 466×678 and unchanged
2034×2853 physical mode. A one-shot startup enabled publication and the
actual `SBMainDisplayConfigurationTransformer` emitted both configurations.
SpringBoard then aborted in
`-[SBFBSDisplayTransformer transformDisplayConfiguration:].cold.1`
(`SpringBoard-2026-10-26-012941.ips`). The outer transformer explicitly checks
that the inner transform set has exactly one member. This rejects the
single-source/two-effective-configurations route before monitor startup;
native identity derivation alone does not establish a Duo panel. The next
instance automatically returned to baseline. The enable notification now
refuses publication and stale one-shot markers are discarded; builder
preview remains read-only.
