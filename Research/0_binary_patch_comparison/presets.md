[Patch comparison](../0_binary_patch_comparison.md)

# Patch sets and presets

## Patch sets and presets (2026-09-28)

every patch is now *declared*, and
selection happens before any byte is written. The declarations live in nine
bundled patch sets under `VPhoneExecutable/VPhoneCommand/FirmwarePatcher/PatchSets/`
(`bootchain`, `kernel.base`, `kernel.cfw`, `kernel.hypervisor`,
`kernel.frida`, `devicetree`, `guest.system`, `guest.display`,
`guest.identity`), listed by `FirmwarePatchSetCatalog`. A declaration's
identifier is the record identifier the patcher already emits, or the common
prefix when one patch writes several sites — so `jb.kcall10` is one selectable
patch covering its four records, and `sandbox_ext` covers every
`sandbox_ext_<index>`. 122 patches are declared in total. `vphone-cli fw patches`
prints them; `--json` is what the Launchpad patch editor reads.

Two presets ship, prewritten, in
`VPhone.bundle/Contents/Resources/patches_presets/`. Both name all nine sets and
differ only in their selection: `standard` (the default, and what a VM gets
unless `--preset` says otherwise) blocks the four Frida relaxations, the
three `hv_vmm_present` concealment patches, and the iPhone17,3 identity rewrites;
`extended` blocks nothing.

**iPad guests (2026-10-01; every current iPad 2026-10-02):** five DeviceTree
patches, on in `standard`, exist only for a VM whose userland comes from an
iPad restore IPSW (iPad mini A17 Pro, iPad A16, iPad Air M3 11/13, iPad Pro
M4 and M5 11/13 — see `VPhoneGuestDevice.known`). Since 2026-10-02 their
values are read at `fw patch` time from the board's own
`DeviceTree.<board>.im4p` in the restore tree rather than a table, so an
M-series board keeps Stage Manager (no `disable-chamois`) and the iPad (A16)
has no `medusa-overlay-app-capability`: `devicetree-cfw-ipad_artwork`,
`devicetree-cfw-ipad_product`, `devicetree-cfw-ipad_buttons`,
`devicetree-cfw-ipad_identity` and (2026-10-02) `devicetree-cfw-ipad_audio`,
which takes the board's `/product/audio` node. (`/product/haptics`, which no
iPad tree has, is not one of them: since 2026-10-03
`devicetree-cfw-product_haptics_node` removes it from every guest's tree,
iPhone and iPad alike — see "Why the haptics node goes" below.) They are
written to a second device tree,
`Firmware/all_flash/DeviceTree.vphone600ap.guest.im4p`, which `fw prepare`
copies from the vphone600 one and the hybrid manifest names as `DeviceTree`;
`RestoreDeviceTree` keeps pointing at the original, so restore still boots
the `iPhone99,11` identity `restored_external` checks. On that copy the
iPhone-shaped base properties (`artwork_device_subtype`,
`island_notch_location`, camera offsets) and the `-exp-` identity rewrites
are not applied; the iPad edits set the root `model` / `target-type` /
`target-sub-type` / `compatible` to iPad16,1 / J410 / J410AP /
`J410AP, VPHONE600AP, AppleVirtualPlatformARM`, `/product`
`artwork-device-idiom` to `pad` (subtype 2266, scale 2), fill the `syscfg`
placeholders J410AP carries with its values, add the iPad multitasking
capabilities, and remove the phone-only placeholders and the ringer switch.
GPU, framebuffer and boot properties stay vphone600's. `cfw install` skips
`preboot-exp-devicetree_identity` on an iPad guest. Values were copied from
`DeviceTree.j410ap.im4p` in `iPad16,1,iPad16,2_26.6.2_23G90_Restore.ipsw`.

A fifth, `llb-cfw-display_scale`, fixes the screen scale. UIScreen's scale is
MobileGestalt's `main-screen-scale`, and libMobileGestalt — the only reader
of the property in the 26.6.2 userland — takes it from
`IODeviceTree:/chosen/display-scale`. LLB (single-stage boot) writes that
property as `((v_depth >> 16) & 0xff) + 1` from the boot video word, which
the paravirtual display always reports as 3x, whatever the panel's size or
the `pixelsPerInch` VZ is given (264 and 326 were tried). At 3x the iPad
mini's 1488x2266 panel is 496x755 points and iPadOS lays its home screen
out over itself. The patch, anchored on the ADRP+ADD of the `display-scale`
literal and the following `ubfx wN, wM, #16, #8 ; add wN, wN, #1 ;
str wN, [x0]`, replaces the `add` with `mov wN, #<artwork scale>`
(`ARM64Encoder.encodeMovzW`). Found at `LLB.vresearch101.RELEASE` 0xB9CC in
cloudOS 26.4 (23E5207q). Editing the MobileGestalt cache's cached screen
struct (`oBbtJ8x+s1q0OkaiocPuog`, `{1488, 2266, 326, 3.0f}`) does not change
the live scale. Emitted only for an iPad guest.

See `Documents/en/firmware/ipados.md`.

**Other iPhone models (2026-10-05, issue #576):** the four
`devicetree-cfw-ipad_*` presentation patches and `devicetree-cfw-ipad_audio`
now apply to every guest device except the iPhone17,3
(`VPhoneGuestDevice.presentsBoard`): the iPhone 16 Plus, 16 Pro, 16 Pro Max
and 16e (iPhone17,4/1/2/5) and the iPhone 17, Air, 17 Pro, 17 Pro Max and 17e
(iPhone18,3/4/1/2/5). No patch is new and the IDs keep their `ipad_` names,
which presets list. Such a guest gets the separate installed tree, the board's
identity, `/product` and audio node, and skips
`preboot-exp-devicetree_identity`, as an iPad does. The phone properties
(`island-notch-location`, `ui-reachability`, `oled-display`, volume-button
geometry, `watch-companion`, `carplay-2`) take the board's values instead of
being removed. `llb-cfw-display_scale` is emitted only when the guest's scale
is not 3x, so it stays iPad-only. Checked on iPhone18,1 (V53AP) 26.6.2
(23G90) with cloudOS 26.4 (23E5207q): installed tree `model` iPhone18,1,
artwork subtype 2622 at 3x, `/product/audio` acoustic ID 8021 from the board;
the guest booted to the home screen at 402x874 points. See
`Documents/en/firmware/iphone-models.md`.

**Only the camera remains of EXP by default (2026-09-28).** `standard` is now the
JB baseline plus the virtual camera. Off by default, besides the concealment
below: `watchdogd.hv_vmm_cache` (moved into
`FirmwarePatchSetCatalog.hypervisorConcealmentPatches`, and no longer
`bootEssential` — watchdogd only panics once the OID is renamed), the eight
DeviceTree identity rewrites (`devicetree.target_sub_type`,
`compatible_secondary`, `product.fdr_product_type`, `product.sub_product_type`,
`product.unique_model`, `product.gestalt_variants_rename`,
`arm_io.device_type`, `arm_io.soc_generation`), and the post-restore Preboot
DeviceTree rewrite, now declared as `preboot_devicetree.identity`
(`.prebootDeviceTree`, Guest Identity set). Until now that rewrite was undeclared
and `cfw install` ran it on every VM; it now asks the plan first, and a VM with
no plan still gets it. The last two groups are
`FirmwarePatchSetCatalog.experimentalIdentityPatches`. Still on: the four board
presentation properties, camera offsets, the camera / FaceTime / audio / IOPM /
SMC / ISP nodes, and `camera_dsc`. Camera support reads `/product/camera`
through MobileGestalt and does not depend on the identity rewrites. Issue #438
(no location with EXP) is the reason. The `libvlocation.dylib` app hook that
worked around it is removed, and `location.*` is back on IcliKit's locationd
simulation with read-back. The Preboot DeviceTree comes from restore, so a VM
restored with the identity on keeps it until it is restored again.

**`hv_vmm_present` concealment is opt-in as of 2026-09-28, and it is not a
preference.** `kernelcache_exp.hv_vmm` (the kernel OID rename plus the
kernel-internal cstring mangle) and `hv_vmm_dsc` (the shared-cache mangle the JB
system installer runs) were made default-on by commit 228326d; on a freshly
restored 26.4 guest they are a brick. `bluetoothd` on 23E246 caches its
`sysctlbyname("kern.hv_vmm_present")` answer in a `dispatch_once`, gets ENOENT and
caches 0, and its chip-selection singleton then picks a transport from
`MGIsDeviceOneOfType` — nothing matches a virtual iPhone, the singleton stays
NULL, and it faults and crash-loops until launchd throttles it. `locationd` blocks
on a synchronous call to the throttled Bluetooth XPC service, the
`com.apple.locationd.migrator` datamigrator plugin hangs, and SpringBoard waits on
migration: black screen, no panic. The addresses and the full chain are in
`Research/Patches/hv_vmm_present_usermode_xrefs.md` (B.3 correction).

Neither half is useful alone — the rename without the cache mangle breaks the
graphics and ML paths, the mangle without the rename does nothing — so they are
declared as a pair, `FirmwarePatchSetCatalog.hypervisorConcealmentPatches`, and a
catalogue test refuses a shipped preset that enables one without the other. Both
lost `bootEssential`, which they never were: a shipped preset that drops a
boot-essential patch warns on every run. (The other former EXP patches stayed on
in this first change; the note above turns everything but the camera off.) A VM
records only the boxes its owner changed, in
`<vm>/PatchSelection.plist`, and `fw patch` writes what it resolved to
`<vm>/PatchPlan.plist` for `cfw install` to reuse.

**Patch sets also load from outside the bundle.** A `.vphonepatchset` is a macOS
loadable bundle whose `Contents/Resources/Manifest.plist` is read before any of
its code is mapped, and whose executable exports one symbol,
`vphone_patch_set_principal`, returning a `VPhonePatchSetPrincipal` that hands the
pipeline one `BufferedPatcher` per component the plan enabled. Not
`NSPrincipalClass`: PatchKit is built for library evolution, so a subclass of a
PatchKit class is registered with the ObjC runtime only when its metadata is first
realized, and `Bundle.principalClass` therefore resolves to the wrong class
entirely. `VPhoneExecutable/VPhoneCommand/VPhonePatchSetExample` is the template
and is what the loader tests load.

An external set can patch the boot chain only, and reaches a run through a preset
in `~/.vphone/patches_presets/` naming it by identifier *and* path — the manifest
at that path has to declare that identifier. `vphone-cli patchset import` copies a
set into `~/.vphone/patchsets` and ad hoc signs it, which is what makes a bundle
straight out of Xcode loadable at all: the linker signs the Mach-O but seals no
resources, so `codesign --verify` rejects it until one `codesign --force --sign -`
pass over the bundle fixes it. The signature is re-verified from disk at every
load. Root `cfw install` loads no external set, so nothing here is on a privileged
path.

**Version gates replaced three flags.** The patches `--frida`,
`--force-exc-guard` and `--force-dsc-maxslide` controlled now carry a structured
`VPhonePatchApplicability`: `kernel-boot-thread_guard_violation` is pinned to
`iOSBase: .major(18)` (whose runningboardd trips a flavor-10 Mach port guard and
crash-loops the UI), `dyld-boot-maxslide` to `.major(27)`, and the two
`kernel-exp-frida_*` patches to `cloudOS: .atLeast(26, 4)`. A preset can turn a
patch off, and a VM can turn one on that its preset leaves off, but neither can
widen a version gate — so forcing the guard or the slide onto a 26.x base is no
longer possible. That capability was opt-in for third-party RASP SDKs and was
never required to boot.

Two of the three flags are gone from the surface as well: `--force-exc-guard` no
longer exists, and `--frida` survives only on the `patch-component` developer
subcommand, not on `vm create` or `fw patch`. `--force-dsc-maxslide` is gone too
(2026-09-30): it was removed from `vm create`, `restore`, `cfw install`,
`VPhoneVirtualMachineCreateOptions`, the Launchpad new-machine sheet, the
Launchpad control verbs and the helper's `installCustomFirmware` XPC signature.
On a 27 base it never reached the patcher at all: the installer passed `--force`
only in a branch below the `27.` and `26.0`/`18.` cases, which the plan had
already closed. A helper built before this change has a different hash and shows
as outdated, so Launchpad reinstalls it before it is called with the new signature.

The `iosBaseIs18` / `iosBaseIs27` booleans are gone from the pipeline too: it now
carries a parsed `VPhoneVersion` (major, minor, patch). Two things still branch
on the release rather than on a selection, because they change *which shapes a
patch looks for* rather than whether it runs: the 18.x skywalk-netagent
boot-arg, and `KernelJailbreakPatcher.applyIOS27`. (The second is gone since
2026-12-25: the guest's own kernel decides, see [kernels.md](kernels.md).)

**Byte-identity check (2026-09-28):** the golden corpus was re-run over cloudOS
26.4 with iOS 26.1, 26.4 and 27.0 bases. `--preset standard` reproduced the
pre-patch-set output for all three, digest for digest, and `--preset extended`
reproduced the old `--frida` case exactly. No run emitted the
`declared by no patch set` warning, so every record the boot chain emits is
covered by a declaration. The one case that no longer exists is
`--force-exc-guard` on a 26.1 base, for the reason above.

## `fw patch` re-patches the originals, not its own output (2026-09-30)

No new Apple binary patch. This changes how every boot-chain patch in this
document is applied, so it is recorded here.

**The defect.** `FirmwarePipeline` patched each component in place: load the
file, run the patchers, save over the same path. Run `fw patch` a second time on
the same VM and the patchers were handed the first run's output, found none of
the shapes they had already replaced, and the component failed —
`Patch site not found: iBSS`, taking the whole run down at the second component.
`fw prepare` refuses to re-extract over an existing restore tree
("A restore tree already exists at …. Remove it, then prepare the firmware
again."), so there was no recovery path either: a VM could be patched exactly
once, for its whole life. Editing a VM's `PatchSelection.plist` to turn a patch
off and re-running was therefore impossible, which is why the only way to test a
preset change was to build a new machine, and why hand-editing the recorded
`PatchPlan.plist` was being used to get around it.

**Not the same defect as issue #532's second failure.** That one was a single
patcher, `DyldSharedCacheMISTrustAuthPatcher`, not recognising its own post-patch
shape on 27.0 — a DSC patcher, over a cache `cfw install` handles, fixed on
2026-09-30 by teaching `locateSite` the `pacibsp ; mov x0,#0 ; retab` form (see
row 17). This one is structural and sits above every boot-chain patcher: it
would bite even if each patcher were perfectly self-recognising, because nothing
kept the bytes they were meant to match against.

**The fix.** `FirmwarePipelineOriginals.swift`. The first run copies each
boot-chain file into `<vmDirectory>/FirmwareOriginals/`, mirroring its path
under the VM bundle, before anything is written; every later run loads from that
copy. `fw patch` is idempotent by construction — same VM, same plan, same bytes
on disk however many times it runs — and the pristine container is also put back
immediately before `loader.save`, because `ContainerFirmwareLoader.save`
repackages the IM4P it finds at the destination and would otherwise wrap the
second run's payload in the first run's container.

The stash is a direct child of the VM directory and never of the restore tree,
so `findRestoreDirectory` (which matches a directory *name* containing
"Restore") and the component globs (rooted at the restore tree, or
non-recursive in the VM root) cannot resolve a component to its own copy.

**Turning a patch off now reverts it.** When the resolved plan selects nothing
for a component — either every patch blocked, or the whole patch set dropped so
no patcher is built at all — the unpatched image is copied back. A component
nobody has ever patched is not rewritten, so its modification date stays where
the restore left it.

**Two components opt out** (`restorable: false`): `Filesystem`
(`CryptexFilesystemPatcher`) and `Manifest` (`ManifestHashPatcher`). Both name
`BuildManifest.plist`, but neither is a patcher over that one file — the first
rewrites cryptex images across the restore tree, the second rewrites hashes that
describe files other steps produced. Restoring the manifest alone would describe
a tree that no longer exists. Both run only for the `minimal` preset (see "The `minimal`
preset" below), which names no boot chain, kernel or TXM set: a `minimal` run over
a CFW-patched VM puts that boot chain back, which is what the restore image
expects.

**Existing VMs.** A machine patched by an earlier build has no stash, so the
first run under the new code would adopt its already-patched bytes as the
"original". That case is detected rather than accepted: if the component then
fails to patch, the copy is deleted — so it never becomes the baseline — and the
error says the VM was patched by a build that kept no originals and that the
restore tree must be removed and `fw prepare` re-run. Only `patchSiteNotFound` is
rewritten this way; every other failure means what it says and passes through.

Covered by `FirmwarePatcherTests/Pipeline/FirmwarePipelineOriginalsTests.swift`
(7 tests), which drives `patchComponents` over a synthetic component whose
patcher flips one byte and — like every real patcher — reports no site once that
byte is flipped. The real boot chain needs firmware fixtures that are not in the
repository. The same harness with `restorable: false` reproduces the old
failure, so the test for the fix and the test for the defect differ only in the
descriptor.

## Guest patches follow the selection, both ways (2026-10-04)

No new Apple binary patch. This changes how every guest-side patch in this
document (the dyld shared cache rows, the guest Mach-O and file patches, the
Preboot device-tree repairs) is applied after a VM exists, so it is recorded
here. Full write-up and live validation:
`Research/Firmware/post_creation_patch_changes.md`.

**Before.** `cfw install` applied the guest half from `PatchPlan.plist`, and
turning a guest patch off on an installed VM did nothing: the step was skipped
and the patched bytes stayed. The dyld cache patches were applied in place with
no record of what they replaced.

**Now.** `cfw install` and `cfw update-environment` resolve the guest half from
the VM's current `PatchSelection.plist`, apply what is on and revert what is
off. Mach-O, entitlement and guest-file patches revert from the `.bak` beside
the file; the Preboot device tree from `devicetree.img4.bak`; the dyld cache
from `.vphone-dsc-undo.json` in the cache directory, which holds the original
bytes of every content write a cache verb makes (slot hashes are re-derived by
re-attesting, not logged). Each cache verb takes `--undo-log`/`--undo-id`, and
the hidden `cfw patch-dsc-revert` verb applies the log. What is live is recorded
in the `Guest` part of `<vm>/PatchReceipt.plist`.

**Existing VMs.** A guest installed before this change has no undo log and no
backup for the files several patches share, so those patches are reported "not
revertible" when turned off and stay recorded as live; nothing is guessed. Every
dyld row above that a cache verb idempotently re-runs keeps its undo records, so
a revert works however many installs later it happens.

**Boot chain unchanged.** Boot-chain patches still reach a guest only through a
restore (AVPBooter through `fw patch`); `fw set-patches` and `fw patches <vm>`
say so per patch.

## The paravirtual user-client allowlist joins `standard` (2026-10-04)

No new Apple binary patch and no new bytes. JB-31
(`kernel-cfw-paravirt_user_clients`, formerly `kernel-exp-`; see "Renamed" below) leaves
`standard`'s block list and `FirmwarePatchSetCatalog.manualOnlyPatches`, so a
26.x or 18.x guest made with `standard` now gets the narrow IOUserClient
sandbox allowlist for classes beginning `ApplePar`, `AppleVid`, `AppleVir` and
`IOSurfac`. On 27 nothing changes: the declaration's `iOSBase` gate is
`.oneOf([.major(26), .major(18)])`, so the patch skips by version there, and the
boot-essential `kernel-boot-iouc_sandbox_gate` (JB-10b) already opens every user
client. The pipeline's no-plan fallback in `buildComponentList` follows the same
rule (on for an 18.x or 26.x base, off for 27 and for an unreadable base), so a
pipeline built without a preset agrees with `standard`. The patcher's own default
stays false, so `KernelcacheCustomFirmwareComparisonTests` still compares against
the records the reference was taken from.

**Why.** On an iPadOS 26.6.2 guest with the old `standard`, `cameracaptured`
crash-loops at every boot: its shader prewarm (`FigCapturePreloadShadersInternal`
→ CMCapture `PrewarmThreadSafeSBPs` → NRFV3 `-[NRFProcessorV3 prewarm]`)
dies with SIGSEGV at `0xc` inside
`AppleParavirtGPUMetalIOGPUFamily`. While it crash-loops, the first process to
touch the AVCapture defaults blocks on a synchronous XPC to it; when a guest app
starts recording that is SpringBoard's main thread (Control Center's sensor
indicator → `AVCaptureDeviceDiscoverySession` →
`AVCaptureProprietaryDefaultsSingleton` → `csr_ensureClientEstablished`), so the
UI freezes, `audiomxd`'s recording `StartIO` waits 18 s, and the first recording
after boot fails.

**Corrected the same day:** this gate was not the cause. `cameracaptured`
already has a Metal device; it dies on a bug in the paravirtual driver's heap
textures, and row 23 of the CFW table (`libvcamcaptured` skipping the
prewarm) is what stops it. The allowlist stays on for daemons and tools that
want the GPU (#22).

**What it widens, and why that is acceptable.** Every process whose sandbox
refuses one of those classes at this gate — daemons, command-line tools and
system XPC services such as `cameracaptured`, WebKit, `spotlightknowledged`,
`callservicesd` and `vphoned` — now passes it; apps gain nothing, because their
container profile already opens these devices. The prefix match admits every
class with those first eight bytes, which on this board means the paravirtual
GPU and device clients, the paravirtual VideoToolbox decoder, the VirtIO drivers
(the Neural Engine among them) and IOSurface's clients. Every other class is
still refused, which is why the narrow patch rather than the broad gate-off is
the shape on 26.x. For a research VM whose sandbox hooks are already stubbed
(JB-09) and whose IOUC MACF gate is already open (JB-10), this was the last thing
stopping a daemon reaching a device every app reaches. See
`Research/Guest/gpu_acceleration.md`, "On in `standard`".

**Renamed.** The patch was introduced the same day (37ed2e6) as
`kernel-exp-paravirt_user_clients`, opt-in. The `{component}-{effect}-{name}`
rule derives `exp` for a patch `standard` leaves off and `cfw` otherwise, so it
is renamed **`kernel-cfw-paravirt_user_clients`** (records `.redirect` and
`.cave`), as `dyld-cfw-mis_trust_auth` was renamed the other way on 2026-09-30.
`fw patch` resolves a VM's `PatchSelection.plist` against the catalogue and
throws `unknownPatch` for an identifier nothing declares, so a VM whose record
still names `kernel-exp-paravirt_user_clients` fails there until that entry is
removed. There is no migration.

**Opting out.** `vphone-cli fw set-patches <vm> --block
kernel-cfw-paravirt_user_clients`, then re-patch.

## Account prompt hooks are selectable (2026-10-25)

`system-preferences-cfw-followup_groups` (`libprefsfix.dylib`, Settings'
CoreFollowUp groups) and `system-apps-cfw-signin_sheets`
(`libsigninfix.dylib`, in-app sign-in sheets) were installed with the guest
environment and could not be turned off. Both are now declarations, on in
`standard` and `experimental`, blocked in the TV and HomePod presets, which
already block the environment. `cfw install` and `cfw update-environment`
install or remove each library per the plan, a VM with no plan keeps both,
and the live environment sync no longer reinstalls one that was turned off.
SystemHook skips a missing library, so removal takes effect on the next
launch of Settings or the app. No binary or loader changes. Account daemons
stay running either way; update and account daemons are disabled only by
vphoned's service profile ([service trimming](../Guest/service_trimming.md)).
