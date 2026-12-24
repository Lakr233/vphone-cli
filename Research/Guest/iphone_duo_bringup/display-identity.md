[iPhone Duo bring-up](../iphone_duo_bringup.md)

# Inner panel: display identity

## Why the inner panel boots with the outer panel's layout (2026-10-25)

A machine started with `display-posture.plist {position: open}` boots the
inner panel — framebuffer 2034×2853, `device.screen` 678×951 pt — yet the
home screen lays out a 466×678-pt grid centered on it (measured from pixels:
content band x≈339–1695 px of 2034, ~113-pt side margins), with the wallpaper
and status bar full-bleed. Settings, launched on the same boot, lays out for
the full 678 pt (two-column sidebar, elements to x=658 pt): the display
server serves the real bounds; only SpringBoard's home grid keeps the outer
panel's fit. What was ruled out, in order:

- **MobileGestalt cache staleness.** The cache's `ScreenDimensions`
  (`CacheExtra` key `ybGkijAwLTwevankfVzsDQ`, 16 bytes = two little-endian
  doubles) held 1398×2034 from the boot it was built in. Dropping it
  (`files.remove`) and relaunching SpringBoard changed nothing; restarting
  backboardd changed nothing; a full reboot with the cache deleted rebuilt it
  at 2034×2853 — and the grid stayed small. The cache follows the
  framebuffer; the grid does not follow the cache.
- **The device tree's panel data.** The booted tree (vphone600ap) has no
  width/height anywhere (decoded with a scratch parser over the im4p; display
  props are syscfg-backed strings, `syscfg/gsmi` etc.). The real V68 tree
  carries the display pipeline as hardware nodes — `arm-io/dcp` and
  `arm-io/dcpext0`, one DCP per panel, plus per-panel i2c display-eeproms —
  none of which a paravirt guest can have; its single `gfx` node
  (`compatible "paravirtualizedgraph…"`) carries no panel identity.
- **The device pose.** With the hinge HID reporting 180° continuously
  (preference persisted, provider enumerated, state 3 open-flat),
  `display.posture {position: open}` applied live, apps cycled, screen
  cycled — the grid never widens. This matches the gate reversed earlier:
  `FBDisplayManager.alwaysConnectedIdentities.count >= 2`. One display means
  one identity, and SpringBoard sizes the home grid from the product's
  default fit (the outer panel's) whatever the framebuffer says.
- **Two VZ displays.** A build appending a second
  `VZMacGraphicsDisplayConfiguration` (the posture's panel first, the other
  panel second) boots and behaves exactly like one display — and with the
  flat IOService probe added for this (`device.displays`) the reason is
  measured, not inferred: `AppleParavirtGPU` still reports
  `DisplayPortCount = 1` and exactly one `AppleParavirtDisplay` exists
  (2034×2853, `primary = 0`) with two host displays configured, the same as
  with one. The iOS guest's paravirt GPU personality binds only the first
  connector, so the route is closed; the change was reverted.

One anomaly is on record: a single live run (2026-10-25, single display,
before the pose-restore ladder existed) did flip the home screen to a light
full-width layout after a screen-off → `display.posture {open, 1 s sweep}`
→ unlock sequence; repeated attempts under the same and under dual-display
builds, before and after app cycles, never reproduced it. Treat it as an
SB display-mode-transition artifact of the VM sub-type restore path, not a
working mechanism.

**What ships from this round.** vphoned now re-applies the saved posture
after each boot (`GuestFoldPose`: the pose override is volatile per
SpringBoard instance, and the VM sub-type's own `SBFDevicePoseLastKnown*`
restore never fires on a single display). The boot-time panel choice and the
pose therefore stay in agreement across reboots for everything that does
follow the pose — hinge data, CoreMotion, CoreDevice, pose-dependent UI.

**The remaining lever for the grid** is the one the fold-guard section
already points at: a second always-connected display *identity*. The V68
donor tree names the hardware that carries it (`dcp`/`dcpext0`); with the
host route closed, the identity has to come from inside the guest — a
backboardd-injected second display identity over the one framebuffer (the
`libvphonehinge` pattern, applied to the display set), or an interpose in
SpringBoard answering the gate itself (`FBDisplayManager
alwaysConnectedIdentities`). Both start from the same forensics: locate the
display-set builder and the identity type in the guest's dyld shared cache
(backboardd / FrontBoard), then decide whether a phantom identity renders
onto the primary scene or needs a mirror. The identity-faking experiment
carries the same crash-loop risk the foldable product-id patch had; keep the
forced-boot escape documented there in reach.

## Display-identity forensics, staged (2026-10-25, second round)

The guest's shared cache is readable while it runs, at
`/System/Cryptexes/OS/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e_x1*`
(81 files, ~11 GB; the small `x1` header carries the image-text table at
header+0x2cb68, stride 32 — `uuid[16], textAddress u64, textSize u32,
pathOffset u32`; each subcache's own header names its address range).
Pulled to `/tmp/duo-forensics/dsc/`: `.09` (FrontBoardServices 0x1a7a24000),
`.15` (SpringBoardFoundation 0x1bae8c000), `.16`, `.17` (FrontBoard
0x1c4522000), `.36` (SpringBoard 0x223155000, SpringBoardDisplay
0x223fe0000, SpringBoardUI 0x222769000), `.77` linkedit (671 MB of symbol
strings). Unpulled but mapped: BackBoardServices → `.03`,
SpringBoardDisplayServices (0x2aa519000) → `.67`.

What the strings name so far:

- The identity type is `FBSDisplayIdentity` (FrontBoardServices; its one
  `alwaysConnected` string sits beside `FBSDisplayIdentity.m` at x1.09
  offset 0x76cef87) and `FBDisplayManager` is the hub ("do not set the
  display type to main, use mainConfiguration on FBDisplayManager"). The
  gate the pose reversal named — always-connected identities count ≥ 2 — is
  a property of these, not of SpringBoard.
- iOS 27 ships `SpringBoardDisplay.framework` and
  `SpringBoardDisplayServices.framework` — a whole display-layout framework
  family to read before choosing an interpose point.
- "Cover-display cover-size reduction skipped (not a genuine cover device):
  sizeMatchesCover / bounds / expected / hasMultipleAlwaysConnectedDisplays"
  exists at x1.36 offset 0x3a794f7 — but it belongs to
  PhotosIntelligenceCore (Photos' own foldable layout), so it names the
  pattern, not SpringBoard's gate.

The next steps, in order: class-dump `FBDisplayManager` and
`FBSDisplayIdentity` from x1.09's ObjC metadata (class symbols live in the
x1.77 linkedit at offsets 0x50c7a8e/0x50c7a4a; Swift `$s` names are not
string-visible there, so method lists come from the metadata, not the
symbol table); xref the consumer in SpringBoardFoundation/SpringBoard via
the dyldreadonly CFSTR chain the fold-guard work used; then decide the
interpose — the cheap first try is answering the count gate with the one
real identity duplicated, which satisfies `.count >= 2` without inventing
an object, and observing whether the grid starts following the pose.

## The gate's surface, confirmed on the host (2026-10-25, third round)

The host ships the same display-identity stack, so the surface is readable
without touching the guest — verified live on this Mac (FrontBoard +
FrontBoardServices dlopen, runtime introspection):

- `+[FBDisplayManager alwaysConnectedIdentities]` — a **class method**,
  returning `@[FBSDisplayIdentity "Main"]` on a single-display system
  (alwaysConnected=1, main=1, virtualized=0), count 1 — the guest's
  situation exactly.
- `FBSDisplayIdentity` implements `copyWithZone:` (a copy answers ` isEqual:`
  as the original, description "Main"), `isAlwaysConnected`,
  `isMainDisplay`, `isVirtualized`, `displayID`, `type`, and the private
  `_initWithType:UIKitMainLike:displayID:connectionType:connectionSeed:pid:
external:uniqueIdentifier:secure:alwaysConnected:root:`.
- `FBSDisplayMonitor` (`_initWithDisplays:mainDisplay:bookendObserver:
transformer:`, `_lock_alwaysConnectedConfigurations`) is the client-side
holder; identities arrive from backboardd by XPC
(`initWithXPCDictionary:`).

So the cheap interpose is fully specified: in a SpringBoard-injected dylib
(the fold-guard pattern), swizzle the **metaclass** method
`+[FBDisplayManager alwaysConnectedIdentities]`; when the original answers
exactly one identity, answer `@[original, [original copy]]`. Every count
gate passes; no object is invented; the duplicate shares its displayID, so
identity-keyed consumers may dedupe it — whether the home grid then follows
the pose is precisely what the experiment observes. The delivery wiring
(inject-dylib into SpringBoard, a declared patch set) and the crash-risk
escape stay as the fold-guard documented them.

## The interpose is built; delivery is the open end (2026-10-25, fourth round)

`libvphonefolddisplay.dylib` is written, built, declared and staged:
`VPhoneGuestComponents/FoldDisplay/` (Makefile + StageBundle wired, patch
`system-springboard-cfw-fold_display` in `FirmwareGuestSystemPatchSet`,
SystemHook loads it beside the fold-guard). It swizzles the metaclass
method `+[FBDisplayManager alwaysConnectedIdentities]` and pads a
single-identity answer with a copy of the real one, logging to
`/var/mobile/Library/Caches/vphone-folddisplay.log`.

Delivery is blocked in the selection plumbing, measured: `fw set-patches
--allow system-springboard-cfw-fold_display` records it, but
`cfw update-environment` keeps answering "on in the current selection,
newer than this VM's patch plan" —
`FirmwareGuestPatchResolution.effectiveEnabled(planEnabled:selectionEnabled:)`
intersects with the plan the machine was created with, so a patch the plan
never had cannot be turned on in place, and the plan never gains it (three
consecutive updates printed the same message; the dylib never reached
/usr/lib, which the sealed system volume makes runtime-unwritable —
files.write to /usr/lib fails at mktemp). Next step is in the installer,
not the guest: make update-environment add selection-new patches to the
plan before computing the deploy set (VPhoneCustomFirmwareInstaller.swift
around the `effectiveEnabled` call), or rebuild the plan for the machine;
then boot and read the log — "pad installed" is the success line, and the
observation target is the home grid following `display.posture` for the
first time.

**First light, and the next hook (2026-10-25, fifth round).** The delivery
blocker dissolved: the guest-library install table in
`VPhoneCustomFirmwareInstaller` was hard-coded, and adding
`libvphonefolddisplay.dylib` to it (foldable-gated, beside the hinge and
the guard) made `cfw update-environment` install it — the "newer than this
VM's patch plan" line is informational, not the gate. The dylib loaded and
logged **"pad installed over +alwaysConnectedIdentities"** on boot. But
that is the log's only line, through posture changes and an unlock: the
class method `+[FBDisplayManager alwaysConnectedIdentities]` is never
called at runtime. SpringBoard reads its display set through
`FBSDisplayMonitor` (the XPC-fed client the same reversal named), so the
next hook is `-[FBSDisplayMonitor _initWithDisplays:mainDisplay:
bookendObserver:transformer:]`: append a copy of an always-connected
identity to the displays array it receives. The whole pipeline —
component, staging, declaration, allow, update-environment — is now proven
end to end; the iteration is one swizzle away.

**Second hook installed, same shape of answer (2026-10-25, sixth round).**
The monitor swizzle is in and logs its install line, but
`_initWithDisplays:mainDisplay:bookendObserver:transformer:` is also never
called — SpringBoard builds its monitor through the other initializer
(`_initWithBookendObserver:transformer:`; displays then arrive over XPC
into the bookend observer). The next candidates, in order of centrality:
`_lock_alwaysConnectedConfigurations` (the configurations getter the count
logic must read) and `_lock_enumerateConnectedWithBlock:`. All three
selector names are already in the host dump; the deployment pipeline is
warm — one swizzle per round.

## The configuration is right; the role is the question (2026-10-25, seventh round)

Hooks on `+[FBDisplayManager mainConfiguration]` and `+mainIdentity`
(running inside SpringBoard, logged per call) answered the open question
from the bottom up:

- `+mainConfiguration` **is called** — once per SpringBoard launch — and
  its answer is **perfect**: `FBSDisplayConfiguration "Main"`,
  `bounds {678, 951}`, mode `678x951@3x (2034x2853/3) 120Hz`,
  `renderingCenter {1017, 1426.5}`, pixelDensity 460,
  `CADisplay.deviceName = primary`. The display-configuration plumbing is
  correct end to end; SpringBoard lays the 466-point grid on top of a
  correct 678-point configuration.
- `+mainIdentity` and every identity/count accessor (`+alwaysConnected`,
  `-[FBSDisplayMonitor alwaysConnectedIdentities]`,
  `_lock_alwaysConnectedConfigurations`,
  `_initWithDisplays:…`) are **never called** in SpringBoard at runtime —
  the two-display gate as reversed statically is not exercised on this
  guest; the fold machinery never starts far enough to ask.
- Also eliminated with probes this round: `/chosen` carries no display
  geometry (only rotation/corner-radius/scale=3; the vphoned display
  probe now dumps it), `com.apple.backboardd.plist` holds no display
  configuration, and `IconState.plist` records no grid geometry.

The remaining suspect is the display's **role classification**:
`CADisplay.deviceName = primary`, and on a foldable the boot-primary
display is the cover panel — which is exactly the 466-point layout being
drawn. `renderingCenter` non-zero also marks a display whose rendering
surface is bigger than its bounds (the foldable frame). Where that
classification lives is server-side: backboardd
(`/usr/libexec/backboardd`, not in the shared cache, not present on the
host for introspection) builds the display set from IOKit and pushes it
to clients. The next workstream is the libvphonehinge pattern aimed at
backboardd: hook its display-set construction and answer two displays —
or reclassify the one — so the pushed set carries a main display, not a
cover-primary. Deployment note recorded the hard way:
`cfw update-environment` runs the **machine's current binding** — always
check the reply's `bundle` field, or an update silently deploys the
previous bundle.

## The backboardd surface, mapped (2026-10-25, eighth round)

`/usr/libexec/backboardd` pulled from the guest (800 KB, arm64e.x1, not in
the shared cache; macOS ships none of this for host introspection) and its
strings named the display management core:

- `_BKDisplayXXGetSystemIdentifiers` / `_BKDisplayXXSetSystemIdentifiers`
  (and `BKDisplayGetSystemIdentifiers`/`Set…`) — the system display
  identifier set, the thing a second panel would join.
- `displayWithHardwareIdentifier:`,
  `windowServerDisplayForDisplayIdentifier:`, `_lock_evaluateAllDisplaysForReason:`
  — the enumeration and evaluation entry points.
- `BKDisplayCloneMirroringManager` and
  `BKSDisplayServicesSetCloneMirroringModeForSourceDisplayToDest` (in
  BackBoardServices, guest x1.03) — Apple's own display-mirroring path, a
  documented fallback if a padded second display ever needs a surface.

The plan for the next session is therefore fully specified: inject into
backboardd the way `libvphonehinge` does (SystemHook already loads per
process), find the class owning `_lock_evaluateAllDisplaysForReason:` via
the ObjC metadata in the pulled binary, and pad the evaluated display set
with a second entry — or reclassify the one — so the pushed set carries a
main display instead of a cover-primary. Then the boot question (does the
grid go wide) and the runtime question (does a re-evaluate on hinge change
switch layouts live) both have one lever to answer them.

## Recovering from the broad runtime probe (2026-10-25, ninth round)

`2.12.1-local.8a55d450` repeatedly left the VM running without a usable
vphoned connection. USB syslog and its process list remained available:
the proxy and worker, SpringBoard, and backboardd were alive; copying
vphoned crash reports with `--keep` retrieved none. Failed boots stopped
logging after `vp_vcam_start`, before the HTTP/WebSocket listening line.
The Data/User volumes were encrypted and locked when attached read-only,
so offline access did not recover their logs; the attachment was ejected.

Disabling only the backboardd half in the next source build, installing
`2.12.1-local.ad5f3ecd`, checking its machine binding, and running
`cfw update-environment` restored vphoned in **5 seconds**. Its screen RPC
reports 678×951 at scale 3, unlocked and on; the screenshot still shows the
narrow four-column grid. This is recovery, not either layout goal.

The recovered append-only probe log contains
`evaluator owner: BKDisplayCloneMirroringManager` and the evaluator hook
installation line, but **no completed `round N:` line**. Thus the owner
was found, contrary to the earlier handoff; it is the clone-mirroring
manager, not evidence of a display-topology producer. The broad scan or
hook is implicated by the isolation result; its exact blocking operation
has not been established with a thread stack. Guest timestamps move back
at boot until host synchronization, so compare log order and boot markers,
not timestamp monotonicity.

The replacement diagnostic is restricted to that named class, delayed ten
seconds onto the main queue, logging only its declared selectors and type
encodings. It does not scan every class or replace evaluator methods.

**Validated replacement:** `2.12.1-local.42c33f10` also answers vphoned
after 5 seconds. The delayed probe logs **23 methods** and `complete`.
The live evaluator signatures are `v24@0:8@16` (all displays) and
`v32@0:8@16@24` (one display). Its other methods include
`_lock_evaluateCarPlayDisplay:label:`,
`_lock_evaluateContinuityDisplay:label:`,
`_lock_setupCloningToDestination:fromSourceDisplayUUID:fromVirtualMode:hideByDefault:`,
`_lock_evaluateExistingClonesForReason:`, and
`addModeRequest:forSourceDisplay:toDestinationDisplay:clientPID:`.
This interface points to clone mirroring; it does not establish a provider
of the home screen's foldable layout. Do not pad its arguments as if they
were the display-identity collection.

The next narrower candidate is
`-[SBMainDisplayConfigurationTransformer transformDisplayConfiguration:]`,
whose class/method diagnostic strings occur in the guest's x1.36 cache
alongside SpringBoard display code. This is a **static candidate only**:
its runtime invocation, signature and input/output remain unmeasured.
SpringBoardHome lives at unslid `0x1c45c1000` in this image inventory; its
layout selection also remains to be traced. Neither candidate justifies
overriding a geometry or role yet.

## Screen-type lookup evidence (2026-10-25, tenth round, runtime pending)

The current guest's SpringBoardHome symbol table identifies
`SBHScreenTypeForDeviceAndDisplayContexts` at `0x1c45c8b1c`,
`SBHScreenTypeForScreen` at `0x1c45d537c`, and
`SBHScreenTypeForCurrentDevice` at `0x1c465d930`. The latter is cached with
dispatch_once; the per-screen function also reads/writes an associated
object cache. Both lead to `_SBHScreenTypeLookupCommon` / `_SBHScreenTypeLookup`.
These addresses are analysis evidence for this build, not runtime patch
offsets.

Decoding the symbol-backed screen-name tables gives 31 = D76 and 32 = D77.
The metric switch's D76 case calls a size SPI; its D77 case loads two doubles
from the platform screen-size table: **669×951**, not the guest's **678×951**.
The adjacent pair is **466×678**. Thus exact-size matching deserves testing
before assuming the backboardd primary role is the cause. This does not yet
prove which enum the running SpringBoard selects, nor justify silently
changing the requested 678-point canvas to 669 points.

The source now has a guarded, observational configuration-transform hook
and a delayed probe for current/per-screen enum values and
SBIconListGridLayoutConfiguration method signatures. The transform-only
build passed, but its install remains pending at Launchpad's administrator
stage; the subsequent enum-probe source has not yet been built or deployed.
The guest remains on the verified `2.12.1-local.42c33f10`. Continue the
existing install operation instead of launching another installation.

**Runtime result:** after authorization completed, the combined probe build
`2.12.1-local.dec1671c` was installed, bound and deployed successfully;
vphoned answered after 5 seconds. The configuration transformer is called
and returns a set containing the same **678×951** configuration. Crucially,
both `SBHScreenTypeForCurrentDevice()` and `SBHScreenTypeForScreen(mainScreen)`
return **23, iPhone 14 Pro Max (D74)**. They do not return D76. The old
cover-role explanation is therefore not an established explanation for the
grid; the measured phone fallback is the next target. The grid configuration
class has `screenType` / `setScreenType:` and portrait/landscape list-size
and layout-inset setters. Inspect the layout providers before deciding
where to substitute the inner layout family, so a late enum override does
not leave all its derived metrics configured for D74.

**Provider experiment:** `63a6dba0` established the typed initializer
`-[SBHDefaultIconListLayoutProvider initWithScreenType:layoutOptions:]`
(`@32@0:8Q16Q24`) and `+currentDeviceScreenType` (`Q16@0:8`). In
`9ed488e5`, mapping D74 to the symbol-resolved D77 value at those entries
booted successfully and logged 12 substitutions. The following native
construction created 18 D76 and 9 D77 providers. The screenshot changed
icon/dock metrics but remained narrow, so the first substitution is not
accepted as inner-screen layout. The next isolation also maps explicit
D76 provider construction to D77, while inspecting the icon-manager
layout-update interface for subsequent live switching.
