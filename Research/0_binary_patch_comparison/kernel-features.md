[Patch comparison](../0_binary_patch_comparison.md)

# Kernel compatibility and full OTA

## Opt-in libvmapplekrw kernel extension and guest tools (`com.vphone.patchset.krw`)

`com.vphone.patchset.krw` (`FirmwareKernelKRWPatchSet`) provides opt-in kernel
read/write research instrumentation without modifying default firmware outputs
or widening `vphoned` entitlements. The kext stands for a kernel that is already
compromised: `info` says where the kernel is, `kr64` and `kw64` are one load and
one store ([README](../../VPhoneGuestComponents/libvmapplekrw/README.md)). No
kernel code is patched for it and no protection is turned off, so an access the
kernel may not make panics as on a phone. `vm create --krw` allows both patches
for the new VM; `fw set-patches --allow` does it for one that exists. An iOS or
iPadOS guest is required (`guestRefusal`). Both declarations are in
`FirmwarePatchSetCatalog.manualOnlyPatches` and explicitly excluded in all nine
shipped presets (`standard`, `experimental`, `tvos`, `tvos-4k`, `homeview`,
`homepod-mini`, `visionos`, `minimal`, `watchos`):

|Patch|Component|Change|
|---|---|---|
|`kernel-exp-vmapplekrw_kext`|`kernelcache`|Links `dev.owngoal.libvmapplekrw` (`Contents/Resources/libvmapplekrw/libvmapplekrw.kext`) into the guest's `MH_FILESET` kernel collection through `KernelCacheMixer` — appended to the research-board kext mix when `researchBoardStandsIn` is true, or injected into a native `vphone600` kernelcache (`KernelCacheMixer.injectKexts`) using its `donors/` / `kernels/` recipe and `__PRELINK_INFO` bundle list — and runs `VMAppleKRWAnchorStamper` to populate the unique 56-byte `VMAPPLEKRW_ANCHOR_MAGIC` (`0x57524B4E45504F4F`) anchor in `dev.owngoal.libvmapplekrw`'s `__TEXT,__const` with `unslid_self_va`, `unslid_kernel_base`, `unslid_kc_base`, `kernel_uuid`, and `VMAPPLEKRW_ANCHOR_FLAG_POPULATED \| VMAPPLEKRW_ANCHOR_FLAG_HAS_UUID` before kernel patchers run and `PAYP`-preserving `IM4P` repackaging completes. Re-patching an existing VM via `cfw update-kernel` re-links with `libvmapplekrw.kext` when selected and marks the patch already in place only after verifying the anchor in the kernelcache bytes.|
|`system-vmapplekrw-exp-tools`|Guest System (`/usr/bin/vmapplekrw`, `/usr/lib/libkrw/libkrw-vmapplekrw.dylib`)|Installs `/usr/bin/vmapplekrw` (`0755`, `root:wheel`) and `/usr/lib/libkrw/libkrw-vmapplekrw.dylib` (`0755`, `root:wheel`) during `cfw install` / `cfw update-environment` (and cleanly removes both files and the empty `/usr/lib/libkrw` directory when turned off). Under `minimal` / `watchos`, `CryptexFilesystemPatcher` stages both files into the merged rootfs before `StaticTrustCache` generation so their cdhashes enter the sealed static trust cache.|

Default firmware builds leave `extraKexts` empty, so the kext changes neither
their mix cache keys nor their output. `vphoned` retains its existing entitlements
without `dev.owngoal.libvmapplekrw.*`.

A VM on a cloudOS with vphone600 components boots `kernelcache.research.vphone600`.
Its recipes are `kernels/<id>_research`; the maps of the release kernelcaches
(`donors/`, `kernels/`) were carried over to them, which is exact because both
hold the same kernel (same `LC_UUID`, same segment sizes). That link, like a mix,
needs the kmutil Apple used: KernelManagement 487.0.4 for cloudOS 26.1 (macOS 26.1)
and 487.60.1 for 26.2 and 26.3 (macOS 26.2).

## AppleFSCompression LZ4 decmpfs fallback on 26.x / 18.x kernels (2026-12-08)

`dyld-cfw-afsc_lz4_fallback` (`DyldSharedCacheAFSCLZ4FallbackPatcher`, verb
`cfw patch-afsc-lz4-fallback`) makes APFS transparent compression requested as
iOS 27's new LZ4 decmpfs types readable on 26.x and 18.x kernels. It is on in
`standard`, not boot-essential, gated to `iOSBase >= 27.0` with `cloudOS` 26.x
or 18.x, and blocked in the Apple TV, HomeView, HomePod and visionOS presets.

**Symptom.** On an iOS 27.0.1 (24A446) guest booted over the cloudOS 26.4
(23E5207q) kernel, every newly saved SplashBoard application snapshot fails to
open with `EIO`, even as root and with no tweaks loaded: multitasking app
switcher cards render blank, and any reader opening files under
`SplashBoard/Snapshots` gets `EIO`. Files written uncompressed or with decmpfs
types 4 or 9 on the same volume read back normally.

**Cause.** iOS 27 adds two LZ4 (`COMPRESSION_LZ4 = 0x100`, internal scheme
`0x6ff`) transparent-compression types to `AppleFSCompression` (`ChunkCompression.cpp`
table at `0x253df559c` in 24A446) and `AppleFSCompressionTypeZlib.kext`
(182.40.4): type 15 (`0x0f`, single-chunk inline in the `com.apple.decmpfs`
xattr, chunking `0x10000`) and type 16 (`0x10`, 64 KiB chunks in
`com.apple.ResourceFork`, chunking `0x30000`). In 24A446, SplashBoard's
`-[XBApplicationSnapshotManifestImpl _imageAccessQueue_saveData:forSnapshot:]`
(`0x2ac1ebb80`, imported by `SpringBoard`, `CoverSheet` and
`/usr/libexec/splashboardd`) checks `VolumeSupportsCompression(path)` — which
tests only `VOL_CAP_FMT_DECMPFS_COMPRESSION` and never probes the kernel for
per-type handlers — and calls `CreateStreamCompressorQueueWithOptions` with
`kAFSCCompressionTypes = @16` and `kAFSCCompressionSystemRulesKey = @[]`.
Passing an empty `SystemCompressionRules` array overrides the bundle's
`SystemCompressionRules.plist`, so editing that plist does not prevent type 16
writes.

On cloudOS 26.4 (23E5207q), `AppleFSCompressionTypeZlib.kext` (174.100.2,
registration table at `0x156e0`, `cmp x23, #0xa`) registers only 10 decmpfs
types: `3, 4, 7, 8, 9, 10, 11, 12, 13, 14`. When a process opens a `UF_COMPRESSED`
file whose `com.apple.decmpfs` header names type 15 or 16, XNU's
`decmpfs_validate_compressed_file` (`bsd/kern/decmpfs.c:719-721`) finds no
registered `fetch` callback for that type and returns `EIO`. By contrast, the
cloudOS 27.2 (24B119) mixed kernelcache ships `AppleFSCompressionTypeZlib.kext`
182.40.4 (`0x195f0`, `cmp x24, #0xc`), which registers types 15 and 16 natively
and needs no userland fallback.

**Reveal and rewrite.** In `AppleFSCompression`'s exported
`_CreateStreamCompressorQueueWithOptions` (`0x253def19c..0x253def944` in 24A446;
`0x2615d2980..0x2615d3120` in 26B131, where the `CompressionTypes` parser sits
past the early-return `retab`, so disassembly runs to the next symbol in the
image capped at `0x2000` bytes), caller-supplied `CompressionTypes` values first
pass `get_compression_info` (`1 <= type <= 16`; only `{3, 4, 7..16}` succeed).
Odd single-chunk types (`{3, 7, 9, 11, 13, 15}`) are promoted by `+ 1` into
`queue->type` (`{4, 8, 10, 12, 14, 16}`) and reach `checkZero`, while even
multi-chunk types branch via `b.ne` to `evenStore`:

|Patch|Component|Change|
|---|---|---|
|`dyld-cfw-afsc_lz4_fallback`|dyld shared cache (`AppleFSCompression`)|Two 4-byte sites in `_CreateStreamCompressorQueueWithOptions`, discovered strictly from Capstone-decoded operands (`ldr wR, [xQueue, #type]; cbnz wR, done` followed contiguously by the `mov wD, #8; str wD, [xQueue, #type]; add x1, ...; add x2, ...; mov w0, #8; [mov w3, #1]; bl get_compression_info; ldr wS, [xQueue, #scheme]` default-type-8 block, paired with the unique `b.ne`-targeted `str wR, [xQueue, #type]; cbz wR, fallbackType8; b done` multi-chunk block). Site 1 (`0x253def8a0` in 24A446) rewrites `cbnz wR, done` (`0x350000e8`) to `cbnz wR, site2` (`0x35000228`); site 2 (`0x253def8e4` in 24A446) replaces the dead `cbz wR, fallbackType8` (`0x34fffe08`) with `tbnz wR, #4, fallbackType8` (`0x3727fe08`). Among valid multi-chunk types `{4, 8, 10, 12, 14, 16}`, bit 4 (`0x10`) is 1 iff `wR == 16` (from `@16` or promoted `@15`), routing both LZ4 types cleanly into `AppleFSCompression`'s own default type 8 (LZVN resource fork, or `8 - 1 = 7` LZVN inline xattr when `<= 3802` B) while leaving `wR == 0` and `{3, 4, 7..14}` untouched.|

**Validation.** `DyldSharedCacheAFSCLZ4FallbackTests` verifies discovery,
encoding, idempotency and lookalike/half-patch rejection against frozen slices
from both 24A446 (iOS 27.0.1, 3-argument `get_compression_info`) and 26B131
(27.2 codebase, 4-argument `get_compression_info`); `FirmwarePatchSetCatalogTests`
and `FirmwareGuestPatchResolutionTests` verify version gating, opt-out reversal
and non-iOS preset exclusions; and `VPhone` bundle build/admission passes. On an
APFS clone of the 80-file iOS 27.0.1 (24A446, iPad16,1/16,2) shared cache,
`vphone-cli cfw patch-afsc-lz4-fallback` matches the unique pair at `0x253def8a0`
and `0x253def8e4`, updates only `dyld_shared_cache_arm64e.48` (re-attesting code
signature slot 3707, `233f1a76.. -> f0e38e9f..`), treats a repeat run as an
idempotent no-op, and restores all 80 cache files byte-identically through
`cfw patch-dsc-revert`. On a live `iPad16,1` iPadOS 27.0.1 (24A446) guest over
cloudOS 26.4 (23E5207q) updated via `cfw update-environment`, newly written
SplashBoard snapshots under `/var/mobile/Library/SplashBoard/Snapshots/` carry
`UF_COMPRESSED` (`0x20`) with `com.apple.decmpfs` `compression_type == 8` (LZVN
resource fork; e.g. 3,391,496 B compressed to 233,294 B, and downscaled
327,688 B compressed to 45,721 B), open and read cleanly end-to-end with
`errno == 0`, and render visible multitasking switcher cards, whereas pre-patch
snapshots on the same volume (`compression_type == 16`) still return `EIO` until
overwritten or removed. Earlier userlands do not need this patch: iOS ≤ 18
SplashBoard writes uncompressed files and calls `APFSIOC_MARK_PURGEABLE`
(`0xc0084a44`), and pre-27 `AppleFSCompression` (`get_compression_info` capped
at `1..14`) matches the 10-type `AppleFSCompressionTypeZlib.kext` table shipped
in 18.6 and 26.1–26.6 kernels.

## The kernelcache reaches an installed guest without a restore (2026-10-05)

No new Apple binary patch. This adds a way to deliver the existing kernelcache
patches to a VM that is already installed, so it is recorded here.

A kernel patch toggled with `fw set-patches` could only reach an installed guest
through a restore, and a restore erases it (restored in the cloudOS ramdisk
repartitions whatever the host asks — `restore --no-erase` refuses; see
`Research/Restore/native_restore_architecture.md`). But the booting kernel lives
in Preboot as an IMG4, and iBoot accepts a modified IM4P under the original
signed IM4M — the same image4 bypass that lets `cfw install` rewrite
`devicetree.img4` there. `cfw update-kernel` (`VPhoneCustomFirmwareInstaller`
mode `.kernelUpdate`) host-mounts Preboot on a clone and swaps in a re-patched
kernelcache, keeping every volume. It re-patches the pristine kernelcache kept in
`FirmwareOriginals` with the VM's current selection
(`FirmwarePipeline.patchKernelcacheFile`, in the `.jb` variant — `.regular`
omits the AMFI/JB kernel patches and CS_KILLs launchd), so it needs no restore
tree and no prior `fw patch`. The splice is
`CustomFirmwarePostRestoreDeviceTree.kernelcacheReplacingPayload`, which carries
the whole IM4P (compression and any PAYP tail) verbatim and keeps the IMG4's
manifest.

Proven on test VMs (iPhone 27.0 24A435 + cloudOS 26.4) 2026-10-05, including a VM
with no restore tree, through the Launchpad helper: a marker in
`/var/mobile/Documents`, `kernel-exp-display_refresh_120hz` toggled with
`fw set-patches`, `cfw update-kernel`, then boot — the guest booted the
re-patched kernelcache and the marker survived. Flow: `fw set-patches` →
`cfw update-kernel`. `fw set-patches`, `fw patches` and the Launchpad inspector
route a kernel patch through `cfw update-kernel` and the rest of the boot chain
(TXM, DeviceTree, LLB, iBSS, iBEC) through the erasing restore. TXM and
DeviceTree are also in Preboot and could follow the same path later.

## CSSC kernel compatibility experiment (2026-10-25)

`kernel-boot-cssc_emulation` targets iOS 27 with cloudOS 26.4 or 27.x. It reuses the
kernel's undefined-instruction copyin, PAC-safe interrupt helpers and
signed-state check/sign ABI. Only known EL0 scalar CSSC words are evaluated;
unknown faults retain native triage. The single baseline-A64 payload occupies
persistent kernel text; no userland/cache CSSC trampolines or writable code
pages are introduced. Existing X1 PAuth/CPA lowering remains unchanged.
Selected X1 boot patch failures abort installation, and an unresolved CSSC
kernel handler aborts kernel preparation. TV and HomePod presets exclude
this operation. See `Research/Guest/iphone_duo_bringup.md` for the reveal
procedure and signed-state handling.

Since 2026-12-24 `vphone-hv` evaluates the same instructions at the kernel's
exception vector when it loads the kernelcache, in memory only: 35 ns in place
of 127 to 184 ns for one `cnt` on an M1. This patch stays as the fallback behind it, for
single-stepped programs and for an instruction whose page went away. See
`Research/Guest/iphone_duo_bringup/first-boot.md`, "At the exception vector".

## Experimental full OTA System update (2026-10-20)

`system-exp-ota_userland` is off in Standard and the TV presets. For a stopped
iPhone/iPad guest with a snapshot and prepared target firmware, it replaces
System from a matching full OTA and reapplies the target Guest patches from
a fresh receipt state. Data/User volumes and SEPStorage are retained. The same
private disk clone receives the target kernelcache and TXM payloads under their existing IMG4
manifest; this reuses the existing declared TXM patches, adding no instruction
patch or fixed offset. The whole System/kernel/TXM transaction aborts on compatibility
patch failure. This is host-driven payload installation; Apple's UpdateBrain
protocol and application migration are not implied. See
[the implementation and validation record](../Restore/data_preserving_full_ota.md).

## OTA removed-app state (2026-10-25)

capture preserves the guest's removed
system-app IDs, and complete/commit/verify include LaunchServices placeholders
in their absence checks. Reconciliation retains the original removal backups
and independent app data. No instruction patch or preset changes; see the
[removed-app regression](../Restore/data_preserving_full_ota.md#preserve-removed-system-apps-2026-10-25).
**2026-10-21 correction:** full updates also stage, validate and install
`payloadv2/links.txt`. The 24A446 iPad OTA omits 24,835 duplicate paths from
its numbered chunks. Missing J410 media resources made audiomxd trap in
CFRetain(NULL), blocking migration through liveactivitiesd and locationd.
No new binary patch is used; the installer restores the OTA's own hard links
through confined parent descriptors and checks the resulting inode.
Corrected migration and the reference-machine clone subsequently booted with
retained data. The clone's protected app reopened its existing data offline
at 4/3/2 GB with service profile none. Separate explicit compatibility steps
preserved a legacy re-signed app container and synchronized 38 retained Apple
app programs from the target IPSW; these are not new binary patches.
**2026-10-21 orchestration:** `fw ota` now captures guest policies, takes one
disk/SEP/NVRAM checkpoint with separate host configuration/firmware backups,
prepares a pinned target, verifies real target migration, restores Auto-Lock
through Settings with effective-policy readback, and reapplies the saved service
profile. The installer stages target removable-app programs on System;
`ota.apps.apply` updates matching, already-installed Apple app programs at their
original container paths and quarantines old serialized placeholders. Legacy
third-party container signing is a preflight refusal, never an implicit repair.
This adds no instruction patches. Full application and performance equivalence
remain outside this result; see the runbook for current verification scope.
