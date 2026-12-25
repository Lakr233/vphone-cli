[Patch comparison](../0_binary_patch_comparison.md)

# ARM64E_X1 lowering

## Application exception actions and X1 lowering (2026-11-06)

SystemHook
preserves the inherited X1 `EXC_BAD_INSTRUCTION` action when an application
installs its own task exception ports. Other exception bits, non-X1 and
remote-task requests are forwarded unchanged. This extends the existing
spawn policy; no firmware patch, preset or system-library instruction is
added. An app-scoped equivalent survived two cold starts, fold/unfold and
background resume on an iOS 27.1 legacy-TXM guest after independent remap
and Intents workarounds. Full SystemHook runtime deployment remains separate.
See [failure, policy and validation boundaries](../Guest/x1_exception_actions.md).

## X1 lowering a page at a time (2026-12-19)

LaunchHook's X1 exception
server now writes the faulting page with every PAuth_LR prologue and
immediate-form epilogue pair on it lowered, not only the faulting word. On
iPhone19,4 27.2 (24B91020) on an M4 host the one-word server ran 90 % busy for
the first 70 s of boot, and `locationd` (16–21 thousand exceptions to start)
missed vphoned's 10-second watchdog and was killed in a loop (#1112). With
page batches a boot takes 18,310 exceptions instead of 182,922 and
`locationd` 1,947. No firmware patch, preset or system-library instruction
changes. See [measurements and pairing rule](../Guest/x1_page_batch_lowering.md).

## Legacy Duo TXM remap evidence (2026-11-06)

A guest with Core Bundle and
environment 2.15.2 still had the flashed 2.13.8 TXM receipt containing
`precheck_admission` and `trustcache_bypass`. A same-task fixed private 16 KiB
main-executable remap returned success and RX/RX, while `vm_region_64` found
R/R and the subsequent call faulted. A bounded app-local RW-copy-then-RX
workaround advanced execution. This does not test or contradict #831 on
freshly restored guests. No patch or preset changes; see the
[deployment evidence and limits](../Firmware/txm_executable_remap_caveats.md#existing-duo-guest-reported-rx-but-actual-r-only-alias-2026-11-06).

## Standalone accessibility X1 coverage and audit (2026-11-13)

The existing HomePop and debug-library patches do not cover the separate
`UIKitPopAccessibility` image. On iOS 27.1 `24A94425`, a development app
faulted in `+[AXUIKitPopGlue initialize]` on `pacibsppc`; crash handling then
preceded a scene watchdog. The guest system patch set now declares the other
35 standalone X1 `.axbundle` images in this userland, including UIKit and
SwiftUI, and uses complete, reversible lowering with the existing installer.
Ordinary and missing images remain unchanged; unvalidated OS presets stay
excluded. Native signing, repeat conversion, backups and app startup with
accessibility enabled were checked. The read-only `cfw audit-arm64e-x1`
command discovers native and universal images independently of their names;
`--strict` rejects remaining instructions, incomplete plans and scan errors.
The same firmware still has 1,012 unlisted images with complete plans and
seven incomplete images. See the [coverage study](../Guest/accessibility_library_x1.md)
and [complete remaining inventory](../Guest/standalone_x1_remaining_24A94425.md).

## X1 plug-ins found on the volume (2026-12-25)

Which plug-ins a release ships as X1 images outside the shared cache changes. On
iPhone19,4 27.3.1 (24C101) 18 of the declared accessibility images do not exist,
and 48 X1 images beside them had no patch: 36 `.axuiservice`, 6 `.bundle` and
6 `.cifilter`. Two patches now cover what no other patch names, one for each
folder that holds such plug-ins:

| Patch | Folder | Lowered on 27.3.1 | Missed |
| --- | --- | --- | --- |
| `system-accessibilitybundles-cfw-arm64e_x1` | `System/Library/AccessibilityBundles` | 42 | 0 |
| `system-coreimagefilters-cfw-arm64e_x1` | `System/Library/CoreImage` | 6 | 0 |

A file is selected by its Mach-O CPU subtype (12), its type (library or bundle)
and the X1 instructions in it. No name, version or build decides. Images with a
patch of their own are left to it, also when it is off.

- An image is lowered completely or stays as it was. One with an instruction
  that has no known replacement, or with code the walk does not reach, is a miss
  with its name; the others are still lowered.
- The four X1 instructions without a replacement (`madpt`, `mlapt`,
  `pacia171615`, `pacib171615`) count as X1 code also where the walk does not
  reach them.
- Apple TV, HomePod and HomeView guests get neither patch, also with a custom
  preset that an older bundle exported and that cannot name them.
- The image has to be the executable of a bundle directly in the folder. X1 code
  in another place cannot be sealed by the install and is a miss.
- The original stays beside the image as `.bak`. Turning the patch off finds the
  originals by these files, puts them back and seals the bundles again.

A declared image that needs nothing now says why: `this firmware has no <image>`,
`<image> is arm64e already`, `<image> is not an X1 image` or `<image> has no X1
instructions`.

Checked on copies of both folders of 24C101: 48 images lowered in about 5
seconds, all 48 seals pass `codesign --verify --strict`, no other file changed,
and a second run wrote the same bytes. The 18 images with X1 code left all have a patch of
their own. Turned off, the 48 images differ from Apple's only in the code
signature and its size fields, because sealing signs them again.

Not run in a guest. To test on a Duo: AssistiveTouch, VoiceOver and Zoom from
Settings, a photo with a Portrait filter, and no new crash report of
AccessibilityUIServer.

## CIBarcode standalone X1 lowering (2026-10-29, local validation)

`system-cibarcode-cfw-arm64e_x1` applies the existing static X1 planner to
`/System/Library/CoreImage/CIBarcode.cifilter/CIBarcode`, outside the shared
cache. It is enabled in `standard`, and blocked in the TV and HomePod presets. Since
2026-12-25 it and the HomePop plug-in below are no longer tied to iOS 27.1: they are
two of the [optional images](#2026-11-10-standalone-debug-library-x1-lowering), whose
own subtype and instructions decide. The measured 24A94425 image UUID is
`807AC7DC-7FE2-3E60-BA1B-0E879FF70012`. After whole-cache lowering, an app
reached its normal main run loop but faulted on a utility queue in this
image at relative address 5960 with `EXC_BAD_INSTRUCTION` / `0xDAC1A7FE`,
called by `+[CIFilter(CIFilterRegistryPrivate) filterWithName:setDefaults:]`.
This offset is evidence only; the patch discovers reachable instructions
through the existing planner, not a fixed offset. The installer stages from
`.bak`, re-attests/signs and seals the filter bundle, and restores the backup
when deselected. On the pulled stock image, the planner lowered 425
instructions, re-attested 19 slots, and left zero unvisited candidates;
the recorded fault site was lowered and a second pass was byte-identical.
The X1 and catalogue suites passed (39 tests). An environment update on an
existing M3 Max Duo preserved a byte-identical original `.bak` and recorded
the new patch in its Guest receipt. The previously crashing app reached its
home screen in both open and closed postures without a new CIBarcode crash.
App-specific environment-risk checks remain active; login and transactions
were not tested. The build used local Xcode 26 compatibility adjustments
outside this patch. A full multi-firmware golden corpus was not available.

## ARM64E_X1 whole-cache lowering (2026-10-23)

`dyld-cfw-arm64e_x1_cache`
(guest system set, iOS 27, on in `standard`, blocked in `tvos` and
`tvos-4k`; verb `cfw patch-arm64e-x1-cache`) lowers the X1 instructions of
every shared-cache image outside `dyld-boot-arm64e_x1_bootstrap`'s 38-image
closure, with the same planner and replacement table, and re-attests each
modified page. Without it every other image faults into launchd's
single-threaded on-demand handler once per site per process; on iPhone19,4
27.1 (24A94425) that left launchd at 685 CPU-seconds 18 minutes after boot
and FrontBoard killing SwiftUI-heavy extensions at the 10-second scene
watchdog. On that cache it writes 24,606,083 instructions in 212,573 page
runs across 4,508 images, skips none, and leaves 250,443 unvisited
candidates to the on-demand handler; a full pass takes about 95 s on an
M5 Pro. The planner's speedups (parallel images, thread-local locale,
word-keyed decode cache, verified PC-relative moves, bitmap sets) were each
checked to produce byte-identical caches, including the bootstrap patch's
output against HEAD. The 27.1 VirtualAudio reveal now accepts
`PACIBSPPC`/`RETABSPPC` prologues and returns; the audiomxd crash those
four patches triggered on 27.1 is root-caused as the pre-init
DeviceStateManager read and fixed by
`system-virtualaudio-cfw-device_state_null_gate` above.
See [Duo bring-up](../Guest/iphone_duo_bringup.md).

## ARM64E_X1 undo as words (2026-11-03, issue #789)

the two X1 cache
patches (`dyld-boot-arm64e_x1_bootstrap`, `dyld-cfw-arm64e_x1_cache`) no
longer keep their undo as page runs in `.vphone-dsc-undo.json`. They record
each changed instruction's address and original word in
`.vphone-dsc-undo.words` beside it; the cache bytes they write are
unchanged. On 24A94425 the whole-cache step went from a 24.5 GB to a 3.2 GB
peak, the undo data from 4.4 GB to 298 MB, and each later cache verb from
about 20 GB to 10 MB. A log written by 2.15.0 or earlier is converted once
by the hidden `cfw patch-dsc-undo-words` verb before the cache patches run.
See [Undo words](../Guest/iphone_duo_bringup/first-boot.md#undo-words-instead-of-page-runs-issue-789-2026-11-03).

## X1 undo ownership on shared pages

A difference from an old page
snapshot can also come from another patch. During conversion and before
reverting any patch, the CLI removes an X1 word if another patch recorded
the same original at the same virtual address, chunk and file offset.
This also repairs previously converted word logs while the other record
is still available. Reverting that other patch first removes the evidence
needed for repair, so the CLI checks ownership before removing records.

## ARM64E_X1 plan cache and batched page runs (2026-11-23)

the two X1
cache patches write the same bytes; how long they take changed. Measured on
the pristine iPhone19,4 27.2 (24B91020) SystemOS cache on an M5 Pro under a
load average of 20 to 60, so single runs vary by tens of percent. Before:
bootstrap 1.8 s, whole cache 78 to 101 s, of which planning 36 to 42 s
(parallel), the write loop 34 s and re-attestation 25 s (both one thread).
Sampling the write loop put 50% of the main thread in `read()` of each
page's originals (cold 16 KiB reads) and 39% in an `open()` and `close()`
per page run, twice for each of 219,876 runs. Re-attestation spent its time
on a seek, read, read and write per page and on 219,876 log lines. Now
`DyldSharedCacheChunkSet.Batch` keeps one descriptor per chunk and reads
ahead 4 MiB blocks keyed by file offset, the words are patched in place
rather than through a `Data` each, and `DyldSharedCacheCodeSignature`
reads each chunk's slot table once, reads pages 4 MiB at a time, hashes
chunks in parallel and writes each changed run of slots back once; the
whole-cache pass logs only the summary (`logsEachSlot: false`). Write and
re-attest together take 4.6 s. The plan is then stored in
`~/.vphone/x1-plans/<key>.plan` (`DyldSharedCacheArm64eX1PlanCache`), keyed
by SHA-256 of the format version, the patch identifier, the LC_UUID of the
image holding the planner and of VPhonePatchKit, and each mapped chunk's
name, size and code directory (its whole contents if it had none; the
unmapped `.atlas` is left out). Every cache patch re-attests what it
writes, so any changed page changes the key, and any rebuild of the planner
plans again. A later run on the same cache with the same build reads the
plan instead: bootstrap 0.2 s, whole cache 4.4 s. The whole-cache plan is
35 MB and the bootstrap plan 0.4 MB (LZFSE over address deltas and words).
A stored plan must name only words with a lowered top byte; otherwise the
run rolls back from its undo record and names the file to remove. As root
(Launchpad's `cfw install`) a plan is read only when it belongs to root or
the invoking user, and the folder is created only below an existing data
root without following a link, then handed to the user. Both verbs take
`--plan-cache <dir>` and `--no-plan-cache`. **Verified byte-identical:**
all 84 files of the cache folder (82 chunks, the undo log and its words)
after both verbs, against HEAD 6349636f, for the batched build without a
plan cache and for the cold and warm plan-cache runs. **Validated on a
guest:** test VM `x1test-duo` (iPhone19,4 27.2 24B91020, cloudOS 26.4
23E5207q, `--no-template`) created through Launchpad, whose `cfw install`
runs as root: every create step passed (installCFW 305 s), both passes wrote
the same rewrite counts, and root created `~/.vphone/x1-plans` (0777) and
both plans owned by the invoking user. The guest reached the home screen
with widgets drawn, Settings opened, and launchd settled at 32 CPU-seconds
(17 s at 41 s of uptime, 32.0 s at 200 s, 32.1 s at 230 s). No panic; the
one crash report, ReportSystemMemory, is an EXC_BREAKPOINT "BUG IN
LIBDISPATCH: mach semaphore API failure", not an X1 SIGILL. **Not
exercised:** reusing a stored plan as root.

## Native-X1 hosts skip userspace ARM64E_X1 lowering (2026-12-09, issues #751, #1023)

on an Apple M6 host (`hw.optional.arm.FEAT_PAuth_LR = 1` and
`hw.optional.arm.FEAT_CPA = 1`, matching `vp_probe_native_x1` in
`VPhoneX1Exception.c`), PID 1 installs no runtime X1 exception handler and
standalone `arm64e.x1` executables such as `/usr/libexec/tzinit` execute
`PACIBSPPC` natively (signing frames with SP+PC). Lowering `libunwind.dylib`
in the shared cache (`autib171615` → SP-only `autib1716`) or lowering
`libc++abi.dylib` against unlowered `libunwind` therefore mixes SP-only and
SP+PC frames in the same process and panics first boot in `tzinit` with
`EXC_ARM_PAC_FAIL` (namespace 28 subcode `0x105`). `VPhoneCustomFirmwareInstaller`
now gates all 55 userspace `ARM64E_X1` static lowering declarations
(`FirmwareGuestSystemPatchSet.arm64eX1UserspaceLoweringPatches`) off when
`CustomFirmwareArm64eX1.hostSupportsNativeExecution()` is true — leaving
`kernel-boot-arm64e_x1` enabled so the guest kernel admits both subtype 12
and legacy subtype 2 — records them in `PatchReceipt.plist` `NotApplicable`
so `fw patches` and template adoption report no drift, and reverts them from
`.bak` / the DSC undo log if `cfw update-environment` runs on a disk migrated
from a non-native host. Function-boundary scanners in the `lsd`, `xpc`,
`lockdown_mode` and `iomfb` DSC patchers also stop on `retabsppc`/`retaasppc`
and register returns when running over an unlowered X1 cache.

## iPhone19,2 / ARM64E_X1 compatibility (validated 2026-10-17)

the tested
pairing is iPhone 18 Pro 27.0.1 (24A446), V63AP, with cloudOS 26.4
(23E5207q). Cache discovery selects `dyld_shared_cache_arm64e_x1` and its
matching subcaches; ordinary arm64e caches remain on their existing path.
MachOKit 0.54.1 supplies the X1 cache format support. The `standard` preset
selects the following boot-essential patches when their iOS 27 applicability
matches; non-X1 Mach-O inputs are unchanged.

| Patch | Target | Final role |
| --- | --- | --- |
| `kernel-boot-arm64e_x1` | vphone600 kernel | Admit subtype 12 at grading, exec-PAC and authenticated shared-region gates |
| `system-dyld-boot-arm64e_x1_bootstrap` | `/usr/lib/dyld` | Reach PID 1 before runtime handling exists |
| `system-launchd-boot-arm64e_x1_bootstrap` | `/sbin/launchd` | Reach exception-service installation |
| `system-fsck-boot-arm64e_x1_bootstrap` | `/sbin/fsck` | Keep the forked checker off runtime-modified signed pages |
| `system-mount-boot-arm64e_x1_bootstrap` | `/sbin/mount` | Keep forked mount helpers off runtime-modified signed pages |
| `system-diskarbitrationd-cfw-arm64e_x1` (3.3.3, not boot-essential) | `/usr/libexec/diskarbitrationd` | Keep its forked helpers off runtime-modified signed pages; see [Programs that fork](../Guest/x1_exception_actions.md#programs-that-fork) |
| `dyld-boot-arm64e_x1_bootstrap` | 38 shared-cache images | Lower the measured pre-handler and pre-fork closure; re-attest pages and refresh corecrypto's FIPS HMAC |
| `restoreramdisk-boot-apfs_sha3_hash` | RestoreRamDisk and RestoreTrustCache | Select the iOS 27 root-hash algorithm and admit the re-attested sealing tool |

**Kernel reveal.** The analyzed image is `kernelcache.research.vphone600`,
XNU `12377.100.591.502.1`, UUID
`784F88D3-2AF5-3D4A-AB00-365607646E44`. Its symbol JSON is absent from this
checkout, so the `ml_grade_binary` and `exec_mach_imgact` names are XNU and
control-flow correlations rather than recovered symbols. The measured subtype
comparisons are `0xfffffe000933ceb4`, `0xfffffe00091bad94` and
`0xfffffe00091bb088`. Runtime patching does not embed those addresses: it
finds the unique subtype-2 grading tail, follows real BL callers to the
IMGPF_NOJOP/EBADARCH gate, then finds the shared-region gate and its subtype-2
success assignment. All three must resolve uniquely. Each site branches to an
allocated cave containing `cmp Wn,#12; ccmp Wn,#2,#6,ne; b resume`, preserving
subtype 2 and making subtype 12 take the same authenticated paths.

**Instruction path.** `VPhoneArm64eX1Lowering` converts the supported
PAuth_LR return/authentication forms to their SP-only forms and scalar
ADDPT/SUBPT/MADDPT/MSUBPT to existing arithmetic encodings. This removes PC
binding and CPA overflow poisoning; it provides instruction compatibility,
not hardware-equivalent X1 security. Before installing the exception service,
launchd forks an isolated child that executes `PACIBSPPC` and `ADDPT`. Native
success leaves compatibility disabled. A trap or probe failure installs the
service and propagates its port through spawn before child execution.
Supported faults suspend the target, validate the faulting word, create a
private writable copy of that process's page, write one lowered instruction,
restore RX, flush the instruction cache and retry the same PC. PID 1 uses the
per-thread fallback because it hosts the service; other tasks use
`task_suspend` to close the thread-creation race. Unknown or unsupported
instructions are forwarded to the captured kernel exception destination.

**Restore seal.** For iOS 27 with cloudOS 26.4, the restore patch resolves the
manifest-selected `SystemVolume` `isys` root-hash payload first. Only hash type
`0x106` (`sha3_256_4k`) needs a changed restore tool. For that image, the
patch resolves the manifest-selected ramdisk, locates `apfs_sealvolume`'s
options template from its unique getopt xref and decoded copy sequence,
changes hash type `1` (`sha256`) to `0x106`, and re-attests the modified
CodeDirectory page. The ordered trust-cache pass replaces exactly that
executable's cdhash, preserves the two metadata bytes and restores v1 sort
order. The 27.0.1 (24A446) IPSWs for iPhone17,1–5 and iPhone18,1–5 all
have root-hash type `1` in both SystemVolume entries; iPhone19,2 has `0x106`.
SHA-256 images leave both cloudOS restore files pristine. The logical plan
and template key keep the user's selection stable; `PatchPlan.plist` records
the patch as not applicable and omits it from the effective plan and restore
receipt. Unknown
hash types or malformed metadata abort before patching; discovery,
signature coverage or uniqueness failures also abort the SHA3 patch.

**Validation and limits.** On an M5 Max guest, the unsupported-feature path
completed a clean offline restore, logged `Sealing System Volume`, and the
first disk boot logged successful on-disk root-hash authentication. Settings,
Safari and Calculator launched; the instruction probe completed 20,000 calls
without a repeat fault or file change, the unknown-opcode case retained
SIGILL, and the task-suspension fix passed 240 concurrent vphoned snapshot
requests across ten restarts. Focused Swift/C tests, strict arm64e compilation
and analysis, the signer suite, the complete Debug bundle build and bundle
admission pass. The native fast path still requires validation on a host whose
virtual CPU exposes both probed X1 features. The tvOS presets block all seven
iPhone-specific X1 and restore patches, including for a tvOS 27 userland.

**tvOS 26.4 support (2026-10-15).** AppleTV5,3 / J42d uses a
monolithic arm64 TVOS userland with the cloudOS 26.4 vphone600ap kernel.
`devicetree-cfw-tv_app_architecture` copies the donor's concrete app architecture.
`system-dyld-exp-tv_tpro` reversibly disables the two hardware-TPRO parameter
lookups in standalone and cached dyld, preserving native page-in linking.
`kernel-exp-tv_tpro_pagers` changes the native tunable's four-byte default
through validated name/descriptor/startup-registration discovery. Both TPRO
operations are opt-in, off in Standard. The persistent kernel fix allowed a
normal four-CPU boot into TVSetup and Settings, with arrow/Return/Escape input.
Activation remains Failed; audio and third-party apps are unverified.
Diagnostic helpers and unused approaches are excluded from this PR;
a normal boot and Escape navigation were confirmed after their removal.
TV dyld installation requires a private APFS disk clone and validates its original
standalone backup and cache undo before modifying an existing patch. Paired
errors abort the install before disk replacement; rollback retires the undo
record only after cache re-attestation and standalone restoration succeed.
Details and evidence: [tvOS support](../Firmware/tvos_support.md).

**tvOS follow-up (2026-10-15).** Apple TV guests run vphoned. tvOS dyld
refused the iOS-platform daemon (`wrong platform to load into process`), so the
bundle also ships `vphoned-tvos`, the same arm64 binary with `LC_BUILD_VERSION`
platform tvOS, chosen by guest family at install and launch.
`system-vphoned-boot-install` and `system-launchd_cache_loader-boot-unsecure_cache_gate`
are admitted for TV; the cache-gate patcher NOPs the same branch in the
plain-arm64 loader unchanged. `system-dyld-exp-tv_tpro` and
`kernel-exp-tv_tpro_pagers` now apply to every tvOS 26 userland on cloudOS 26.4
rather than 26.4 alone: the tunable is the cloudOS kernel's, and tvOS 26.6
(23L773) needed and booted with both. The new `tvos` preset is Standard with
both on and the iOS display, camera, audio, sensor, GPU and shared-cache
patches off. vphoned's consumer `0x0C/0x40` is the TV button (press type
17): Home on a press, Control Center when held.

**Apple TV 4K (2026-10-15).** New research patch
`system-tv-exp-ota_userland` (manual-only; on only in the `tvos-4k` preset) empties
the restored System volume and `aa extract`s the AppleTV14,1 OTA's
`payloadv2` chunks staged in `<vm>/OTAUserland`, over an Apple TV HD 26.6
restore with the J255 identity. On an arm64e TV guest the installer also admits
`system-extensions-boot-gpu_bundle` and rewrites the paravirtual GPU driver's
and compiler plugin's `LC_BUILD_VERSION` to tvOS (`MachOBuildPlatform`) before
re-signing; the guest then renders through the paravirtual GPU at 2160p.
`fw prepare --device AppleTV14,1` stages the OTA natively (system
AppleArchive: AEA decryption, segmented archive) and the `tvos-4k` preset is
`tvos` with the GPU bundle and the userland swap on and both TV TPRO patches
off. See
[tvOS support](../Firmware/tvos_support/apple-tv-4k-ota.md#apple-tv-4k-from-its-ota).

## 2026-11-06: standalone HomePop accessibility X1 lowering

On iPhone19,4 / iOS 27.1 (24A94425), an app's accessibility initialization
loaded SpringBoardHomePopAccessibility.axbundle outside the shared cache.
Its arm64e.x1 image faulted at +[AXSpringBoardHomePopGlue initialize] + 0:
image offset 0xc58, PACIBSPPC, SIGILL 0xdac1a7fe. The original image UUID is
BA1A37E2-D388-3876-A68E-89FDB4145618. Existing static X1 lowering converts
66 instructions, re-attests three code slots and leaves zero candidates.

The new system-homepopaccessibility-cfw-arm64e_x1 declaration follows the
existing reversible Mach-O and bundle-seal installer path. TV, HomePod and HomeView presets block it like
CIBarcode. No shared-cache bytes or application code are intentionally changed.

Validation completed on the same guest with a local build of this change:
50 focused X1 and bundled-catalogue tests passed. The installed image reads
PACIBSP at 0xc58; repeating lowering leaves its SHA-256 unchanged and reports
zero unvisited candidates. A separate vphoned script process loaded the real
bundle and invoked +[AXSpringBoardHomePopGlue initialize] successfully without
crashing. The bank app loaded its homepage and answered accessibility UI queries.
Open/closed pose requests and a second app launch were exercised; these checks
are local VM evidence, not broad accessibility or real-device acceptance.

## 2026-11-10: standalone debug-library X1 lowering

An LLDB launch selecting `/usr/lib/system/introspection/libdispatch.dylib` on
iOS 27.1 `24A94425` stopped at `libdispatch_init`'s `pacibsppc` before app entry.
Standalone debugger, view-hierarchy and GPU libraries are outside the shared
cache, and an attached debugger can intercept their X1 faults before the
inherited handler. The existing task-exception preservation does not cover
remote-task debugger registrations.

The Guest System set now declares twelve independently selectable debug images,
including introspection dispatch and the FramePacing dependency
`libMetalMetricsInterpose.dylib`. Selection is checked against actual Mach-O
content across OS versions. Missing and ordinary arm64/arm64e images remain
byte-identical and receive `NotApplicable` receipts. Complete conversion and
native signing precede guest writes; a pristine backup supports deselection,
and failed bundle sealing restores the prior executable, backup and seal.
Shared CodeResources protection is reused. Unvalidated OS presets leave these
images off by default.

Measurements, source paths, no-op iOS 26 results and the remaining live-debugger
validation boundary are in [debug_library_x1.md](../Guest/debug_library_x1.md).

## 2026-12-23: diskarbitrationd is lowered on disk

`system-diskarbitrationd-cfw-arm64e_x1` lowers `/usr/libexec/diskarbitrationd`
with the installer of the debug images: complete conversion or none, a backup,
and `NotApplicable` for a guest whose program has no X1 instructions or is
missing. Only for iOS 27, on in `standard` and `experimental`, off in `tvos`, `tvos-4k`,
`homeview`, `homepod-mini` and `visionos`.

diskarbitrationd forks its helpers. Once launchd has lowered a page of a program
in memory, no forked child can run that program, so all five helpers died when
Files was opened. In iOS 27.2 for iPhone19,4 884 instructions on 32 pages are
lowered, with no candidate left over. Measurements, and the other X1 programs that
import `fork`:
[x1_exception_actions.md](../Guest/x1_exception_actions.md#programs-that-fork).

## ARM64E_X1 exception port under the cloudOS 27 IPC policy (2026-12-15)

`kernel-boot-x1_exception_port` (`patchX1ExceptionPort`,
`Kernel/CustomFirmwarePatches/Process/KernelCustomFirmwarePatchX1ExceptionPort.swift`)
is boot-essential, gated to `iOSBase: .major(27)` with `cloudOS: .major(27)`,
and blocked in the Apple TV, HomeView and HomePod presets.

**Symptom.** iOS 27.2 on the cloudOS 27.2 kernel mix (`27.2_24B119`) panics
during boot on iPhone19,2 and iPhone19,4 in `bank_get_value`
(`SEND_PREPROCESS`, `BANK_DEFAULT_TASK_VALUE`) on a NULL `task->bank_context`,
on calaccessd's first voucher send.

**Cause.** launchdhook registers an `EXC_MASK_BAD_INSTRUCTION` port for
ARM64E_X1 lowering and propagates it to children with
`posix_spawnattr_setexceptionports_np`. The cloudOS 27 exception-port policy
in `set_exception_behavior_allowed` rejects that port with
`KERN_INVALID_RIGHT` (0x11). posix_spawn then fails with `EINVAL` after the
exec point of no return: `proc_transstart` and `task_bank_init` are skipped
on a task whose bank context was already reset, and the next voucher send
dereferences it.

**Reveal procedure.**
1. Find the string `com.apple.security.only-one-exception-port` and its
   ADRP+ADD references in `__TEXT_EXEC`.
2. Bound each referencing function by the nearest B-key PAC prologue
   (`pacibsp`, `pacibsppc`, `pacnbibsppc`) before and after the reference.
3. In that range, decode with `ARM64Disassembler` and match
   `cbnz wN, <target>` with `target` inside the function and before the
   branch, followed by `mov w0, #0x11`.
4. Require exactly one site, and replace the `cbnz` with
   `b <target>` (`ARM64Encoder.encodeB`), so the policy reject falls through
   to the accept path.

**Verified kernels.**

| Kernel | File offset | VA |
| --- | --- | --- |
| cloudOS 27.2 `24B119` kernelcache mix (`27.2_24B119`) | `0x1d6b1ec` | `0xfffffe0008d6f1ec` |
| cloudOS 27.2 `24B115` | `0x1cdb1ec` | |

The same shape resolves uniquely in the cloudOS 26.4 vphone600 kernel
(`0x1bff620`), which the gate leaves alone.

**Registration only.** The kernel runs the same check again when it delivers an
exception. For a task with `com.apple.security.hardened-process.containment.ipc`
(calaccessd, dataaccessd, the BlastDoor services, WebKit) cloudOS 27.2 refuses an
ordinary port there, so this patch let the task start and it died on its first X1
instruction. Since 3.3.3 launchdhook makes an exception port, which this check
accepts by the code; see
[x1_exception_actions.md](../Guest/x1_exception_actions.md#the-type-of-the-port).
No guest was run without the patch, and it stays for guests that still carry an
older launchdhook.

**Validation.** `KernelX1ExceptionPortTests` covers the gate, a synthetic
Mach-O (unique site, duplicate rejection, forward `cbnz`, `pacibsppc`
bounding) and, with `VPHONE_EXCEPTION_PORT_KERNEL` set to a raw kernel, the
real site. With this patch and `kernel-boot-cssc_emulation`, `vm create` of
iOS 27.2 on cloudOS 27.2 for iPhone19,2 and iPhone19,4 boots to SpringBoard
without the panic.
