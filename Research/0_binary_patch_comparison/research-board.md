[Patch comparison](../0_binary_patch_comparison.md)

# Boot ROMs, research board and NVRAM

## OpenAVB replaces AVPBooter on new machines (2026-10-18)

New machines boot OpenAVB (`Resources/OpenAVB/OpenAVB.bin`, built from
`owngoal-dev/OpenAVB` at `3c7e7f6`, with no carried patches; upstream
includes vphone's six Virtualization.framework fixes, the last of which lets a
guest reboot: the ROM waits for a SEP restarted by the reset) instead of
Virtualization.framework's `AVPBooter.vresearch1.bin`. OpenAVB checks no image
digest, so `avpbooter-boot-dgst_bypass` has nothing to patch on such a machine:
`fw patch` drops the AVPBooter component when `romImages.avpBooter` names an
OpenAVB image and logs `Boot ROM: OpenAVB, which needs no ROM patch`. The patch
stays in presets and plans, so `fw patches` reports no drift. Machines created
before keep Apple's ROM and the patch; `vm config --rom openavb|apple` switches
one without a restore.

Two boot-chain files change form, not content:

| Component | Before | Now | Why |
| --- | --- | --- | --- |
| iBSS IM4P | patched payload written back uncompressed | written back LZFSE-compressed, as Apple ships it | OpenAVB decodes only LZFSE; Apple's ROM takes either |
| iBSS over DFU | sent as is | preceded by a 112-byte stage-0 identity (payload and image sizes and SHA-256, load base `0x7006c000`, EL2) when the ROM answers OpenAVB's patch-store report | OpenAVB refuses an iBSS nobody described |

No patch site moved and no patch was added or removed. The OpenAVB-side
changes (read-only ROM aperture, chip ID 0, DFU suffix CRC, remote-boot bit,
USB device left running, SEP not ready after a warm reset) were carried as
patches at first and are now upstream (owngoal-dev/OpenAVB#1 and #2).
`Firmware/openavb_boot_rom.md` describes
each one and how it was found.

## OpenSEP replaces AVPSEPBooter on new machines (2026-10-18)

New machines start the SEP from OpenSEP (`Resources/OpenSEP/OpenSEP.bin`,
built from `owngoal-dev/OpenSEP` at `39ff3d7` for its `vresearch1` platform,
with no carried patches) instead of Virtualization.framework's
`AVPSEPBooter.vresearch1.bin`. Apple's SEP ROM was never patched and OpenSEP is
not either, so no patch, preset or plan changes: there is no SEP ROM component
in `fw patch`. The SEP firmware (`sep-firmware.vphone600.RELEASE.im4p`, sent as
`RestoreSEP` and loaded by iBoot) is unchanged and unpatched. Machines created
before keep Apple's SEP ROM; `vm config --seprom opensep|apple` switches one
without a restore. `Firmware/opensep_sep_rom.md` has the contract and the
validation.

## The research board stands in for vphone600 (2026-10-19)

Only the 26.1–26.4 beta cloudOS releases (up to 23E5207q) carry a vphone600ap
build identity. The 26.4 release and every one up to 26.7, and the 18.x
releases, have the research board alone (vresearch101ap). `FirmwareManifest`
now takes the research identities for the vphone600 components when there is
no vphone600ap, and leaves `RecoveryMode` out when the identity has none.
The new set `com.vphone.patchset.research.board` turns those components into
vphone600's. Every shipped preset names it. When the restore tree's
`RestoreDeviceTree` is not the research board's, `fw patch` records its patches
as not applicable (`FirmwarePipeline.resolveFirmwareApplicability`), so a
cloudOS with vphone600 components builds no SEP component, converts nothing
and stays byte-identical, and receipts do not claim the patches.

**`devicetree-boot-vresearch101_conversion`**
(`DeviceTreeResearchBoardConversion.swift`) rewrites the research tree before
any other device tree patch runs, whatever the selection, because those are
written against vphone600 paths and values. It finds the research tree by its
root `target-type` (`VRESEARCH101`) and then:

- sets the root identity (`VPHONE600AP`, `iPhone99,11`);
- adds the seven nodes the research board lacks: `/buttons`,
  `/arm-io/multi-touch`, `/arm-io/bluetooth`,
  `/product/vphone600-gestalt-variants` with its `d47vm2025vre-variant`,
  `/product/maps` and `/product/haptics`. Each goes where vphone600 has it and
  gets an unused `AAPL,phandle`;
- sets the phone's `/product`, `/defaults`, `/filesystems` and gestalt
  variant properties, most of them `syscfg/` placeholders (flag 0x8000);
- removes `/defaults/pmap-max-asids` and `/product/kernel-core-dump-location`.

Existing phandles are kept, so `interrupt-parent`, `device-interrupt-parent`
and `serial-device` keep naming the nodes they named. The earlier port
renumbered every node and repaired those three references by hand, which
would have broken any other reference.

Checked against Apple: converting the vresearch101 tree of cloudOS 26.1
(`399b664d`) and of the 26.4 beta (`c0ecdb4b`) gives their vphone600 tree
property for property. The only differences are the build `time-stamp`, the
order properties are stored in, and the phandle numbers, which are compared
through the node each reference names. `DeviceTreeResearchBoardTests` runs
that comparison whenever an IPSW in `ipsws/` carries both trees.

**`sep-boot-vresearch101_sepd_dispatch`** (`SEPResearchBoardPatcher.swift`)
patches SEPD in the research board's SEP firmware. On the 26.4 beta, which
carries both, vphone600's SEPD sends operation 0x31 to the handler it shares
with 0x12 and others, which zeroes the reply; vresearch101's gives 0x31 a
handler of its own, which replies with a constant from `__const`. The patch
copies 0x12's switch table entry into 0x31's. The table is found on decoded
operands, as the bounds-checked switch (`cmp`, `csel ls`, `adrp` + `add` or
`adr` + `nop`, `ldrsw … lsl #2`, `adr`, `add`, `br`) whose bound covers 0x31,
and must be the only one. SEPD is found through the root argument object after
the "Built by legion2P" banner. The table lies in `__text`, and from 26.4 on SEPD
carries `__TEXT,__fipspost_hmac`, an HMAC-SHA256 of `__text` with an all-zero
key (both stock 26.4 SEPDs match it), which is recomputed. 26.1's SEPD has no
such section. A rebuilt `sepi` container keeps its `PAYP` load properties
(`arms`, `tz0s`): `IM4PHandler` now finds the `PAYP` element by its DER length,
which gives the same 10-byte header for TXM and the kernel as before and 6
bytes for the SEP image. `SEPResearchBoardTests` checks all of this against
Apple's 26.1 and 26.4 beta images when an IPSW in `ipsws/` carries both.

### The research board's kernelcache

**`kernel-boot-vresearch101_kext_mix`** (`KernelCacheMixer`) gives the research
board's kernelcache the iPhone virtualisation kexts it lacks (paravirtual GPU,
touch, audio, FairPlay, ...). For the cloudOS's `kernelcache.release.vresearch101`
it finds the recipe in `Contents/Resources/kernelcache_recipes` by SHA-256, then:

1. extracts the donor, the vphone600 kernelcache of the 26.4 beta (23E5207q,
   read once from its cloudOS IPSW), and the base into KDKs with
   the native `KDKExtraction` pipeline, naming the stripped symbols from the
   recipe's maps;
2. keeps the recipe's bundle list: the base without its research-board-only
   kexts, plus the donor kexts that link against the base kernel;
3. stages the bundles as a volume and links it with `kmutil create -a arm64e
   -n boot -s all -z -x --compress --img4-encode --split-ro-rx-tags`, run by
   the kmutil release Apple built the base with (below, "The kmutil of the
   base's own release");
4. puts back Apple's CPU subtype if the builder wrote another, makes calls
   through the auth stubs the macOS 27 builder keeps direct again
   (`KernelCollectionStubCalls`, below), and checks that every requested bundle
   was linked.

The mix replaces both `KernelCache` and `RestoreKernelCache`, so restore boots
it too. The pipeline keeps kmutil's container (its `PAYP` properties describe
the new layout) and saves the preset's kernel patches into it
(`ComponentDescriptor.replacement`); `minimal` adds none. The shipped kernels stay
in `FirmwareOriginals`. Mixes are cached in `~/.vphone/kernelcache/mix`, keyed
by the kernelcaches, the maps and bundle list and the builder layout.

Nothing needs root. `fw kernelcache <vm>` stages the mix (both extractions and
the volume) and links it as the user; `fw patch` builds it the same way when
it runs as the user, and as root (the Minimal preset's patch through the
Launchpad helper) only reads it from the cache, so root never runs the
user's toolchain. kmutil records the absolute path of every codeless kext,
which moves the end of `__PRELINK_INFO`: the volume is linked from a clone in
`/private/var/tmp` whose path takes the length of the build root Apple linked
the base in, read from the base's own prelink info, so a mix does not depend
on where it is built. The 26.6 mix then has the segment layout of the
hand-built research mix that booted.

`fw prepare` pairs a cloudOS without vphone600ap and refuses one whose
kernelcache no recipe covers; `vm create` also refuses, before its restores,
a base whose kmutil version no known macOS release ships. `cfw update-kernel` mixes again from the
research board kernelcache in `FirmwareOriginals`, or takes the cached mix, and
patches that; it needs no restore tree. A mix is taken from the cache only when
it holds the LC_UUID of the shipped kernel and all of the recipe's kexts.

Native extraction checked on 2026-10-23: all 264 fileset images of the 26.4
beta vphone600 and vresearch101 collections match the pinned reference in
recovered references, synthesized symbols and exported bytes. The full KDK
trees match 313/263 files, with plist values compared semantically. See
[native KDK extraction](../Kernel/native_kdk_export.md). On the 26.6 base
(23G71), the volume it stages for kmutil matches what the reference extractor
gives: all 151 executables byte for byte, all 160 Info.plists in value.

**macOS 27's kmutil keeps auth stubs.** The kmutil of macOS 27.0.1 (26A434)
links the same volume with every kext's `__TEXT_EXEC,__auth_stubs` left in place
(apfs: 0x2340 bytes), and a call to another image goes `BL stub` → `ADRP/ADD
x17` (the `__auth_got` slot) → `LDR x16, [x17]` → `BRAA x16, x17`. Apple's own
iOS 27 kernelcaches keep them as well (iPhone17,3 27.0 apfs: 0x2360 bytes), so
this is the new toolchain's layout, not a flag: `kmutil create` has none for it.
Apple's 26.6 `vresearch101` kernelcache has them at size 0, every call direct,
and the kernel patches look for those direct calls. On the stub-kept mix,
`kernel-boot-apfs_seal_broken`, `kernel-boot-apfs_mount_upgrade_checks.mov_w0_0`,
the three `kernel-boot-syscallmask` sites and both `kernel-cfw-debugger` sites
missed (24 base patches instead of 28), and the guest panicked at its first boot
after `cfw install` disabled the root snapshot: `"root volume seal is broken"
@authapfs.c:698`. Trimming is not the cause; `--slim off` panics the same way.

`KernelCollectionStubCalls` runs after the link. For each stub it checks the
four-instruction shape and reads the target from the `__auth_got` slot, a
`DYLD_CHAINED_PTR_64_KERNEL_CACHE` pointer into this collection's code (any
other format, cache level or target is refused). Every `B`/`BL` in a kext's
code sections that lands on a stub is re-encoded with `ARM64Encoder` to land on
the target. That is what the macOS 26 builder emits, and the stubs are left
unreferenced. Rewriting corecrypto's code breaks its FIPS power-on self test
(`"FIPS Kernel POST Failed (-2074)!" @corecrypto_kext.c:356`, in the restore
ramdisk), so an image with `__TEXT,__fips_hmacs` is sealed again: HMAC-SHA256,
keyed with the byte 0, of its `__text`. The existing seal must equal that HMAC
of the code as linked, or the step refuses. A collection that calls directly
is left alone. When anything changes, the container is rewritten uncompressed,
as patched components are.

Checked on 2026-10-23 on macOS 27.0.1: the 26.6 mix has 12,096 stubs and
131,560 calls retargeted. The seven call-site patches above are found again,
and none that was found before is lost: 28 kernelcache patches applied. The
template of iPhone17,3 26.6.2 (23G90) on cloudOS 26.6 (23G71), standard preset,
restored, took the CFW install and the trim, and its setup boot connected.
Booted again on its own, it reported Darwin 25.6.0 with iOS 26.6.2, no panic
in its log, and vphoned answered `device.info`. The setup's first-boot step,
the template adoption and the clone were not finished: Launchpad restarted at
that point, which ends a creation in progress.

Checked on 2026-10-19: a `minimal` VM of iOS 26.6 on cloudOS 26.6 (23G71) restores
and boots, and vphoned answers. Checked on 2026-10-20 with the standard preset:
iOS 26.5 (23F77) on cloudOS 26.5 (23F75) and iOS 26.4 (23E246) on cloudOS 26.4
(23E244) restore and boot the same way, their GPU driver taken from a temporary
cloudOS restore. The 26.7 recipe is one the research workflow built and
validated statically; it has not run through this pipeline yet (26.7 has no
iPhone release to pair it with).

## Developer Mode and NVRAM: LLB skips the PCC scrub (2026-11-19)

**Symptom.** Settings › Privacy & Security › Developer Mode › Restart on a
`minimal` guest: AMFI logs `AMFI: armed security boot mode: 2` and the kernel
writes `security-mode-change-enable=2` to NVRAM, but the guest comes back with
Developer Mode off and no PreBoard prompt (`AMFI: finished: 0 1`). Guest RAM
after boot holds `/chosen/security-mode-change-enable = 0`, and the variable is
gone from `nvram.bin`. Other variables iOS writes for itself are lost the same
way.

**Cause.** The vresearch101 LLB has iBoot's handler (27.2 RELEASE `0x2572C`:
getenv, unsetenv, save NVRAM, set the `/chosen` property), but it runs after a
PCC NVRAM scrub in the LLB's init (`0x56FC`, called at `0x36A0`). Unless
`boot-command` is `upgrade`, the scrub reads 21 keep-list names (22 in
RESEARCH_RELEASE: auto-boot, boot-volume, boot-breadcrumbs,
one-time-boot-command, stress-rack, the `krn.*` and obliteration state,
darwin-init, ...), clears every variable that came from NVRAM (IPC message 13,
`0x5C020`), sets the kept ones again and saves NVRAM (`0x5E7C`). The request is
not kept, so the handler's getenv returns its default 0. Found by static
reading of the LLB; the scrub is the same in RELEASE and RESEARCH_RELEASE.

**Only PCC boot loaders scrub.** The scrub is in every Private Cloud Compute
boot loader read so far and in no iPhone one. All images are plain LZFSE, no
KBAG, so they were read directly (`ipsw img4 im4p extract`, Xcode
`llvm-objdump`):

| Image | Keep list |
| --- | --- |
| vresearch101 RELEASE 26.4β, 26.4, 26.5, 27.2 | 21 names |
| vresearch101 RESEARCH_RELEASE 26.5, 27.2 | 22 (adds boot-args, epdm-skip-nvram) |
| j226c and j236c (PCC servers) RELEASE 27.2 | 21, the same as vresearch101 |
| j226c and j236c RELEASE 26.5 | 14 (no darwin-init or obliteration state) |
| vresearch101 RELEASE 18.6 | 11 |
| j236c RELEASE 18.6 | 5 |
| iPhone17,3 (d47) LLB and iBoot 26.5, 27.2, RELEASE and RESEARCH_RELEASE; iPhone11,x 18.6 | no scrub |

In the iPhone17,3 27.2 LLB the init step that calls the scrub on vresearch101
(the same breadcrumb tags around it, `0x4080` → `0x62C4`) only loads NVRAM and
runs the Developer Mode handler. None of `boop-storage-nonces`, `darwin-init`,
`oblit*` or `epdm-skip-nvram` occurs in an iPhone image.

**What the scrub costs a guest.** Watching `nvram.bin` on the host through a
restart of a `minimal` 27.2 guest: with the stock LLB the store drops from 46
to 24 entries when LLB saves, losing `fm-activation-locked`, `fm-locktype`,
`fm-spstatus`, `StartupMute`, `SetupCountryOverride`,
`lca_wifi_country_override`, `user_language_enum` and
`com.apple.System.rtc-offset`; iOS writes some of them again later in the boot,
the Find My ones not within 150 seconds. With the patch nothing is dropped.

**What stays the same.** iBoot reads only the names in its own NVRAM table
(vresearch101 RELEASE `0xABB60`, 44 entries; the lookup at `0x3508` marks any
other variable from NVRAM with flag 4, and getenv returns NULL for it at
`0x5B354`). `boot-args` is in the table only in RESEARCH_RELEASE, so a guest's
`boot-args` still does not reach a RELEASE kernel (`0x1BF70`). The names LLB
does read and the scrub used to clear (`boot-command`, `recovery-boot-mode`,
`upgrade-retry`, the panicmedic counters, `backlight-level`, the boot nonce)
now persist as on an iPhone, so a guest can leave itself in recovery as a
device can. The scrub could already be skipped without a patch by setting
`boot-command=upgrade`.

| Patch | Component | Change |
| --- | --- | --- |
| `llb-exp-nvram_scrub_bypass` | LLB | The scrub's first test, `cbz x0, scrub` after the `bl` that looks up `"boot-command"` (its `x0`), becomes `b done`, the target of the `cbz w0, done` that follows the `bl` comparing it with `"upgrade"`; that path skips the scrub and its save. Matched within 0x800 bytes after each reference to the keep list's `stress-rack` entry (the same test also occurs outside the scrub): the lookup must be a `bl` whose `x0` is `adrp/add "boot-command"`, the first `cbz` must test `x0`, the compare must be a `bl` whose `w0` the second `cbz` tests, and the first `cbz` must land right after the second. Exactly one such site must exist; when the preset selects the patch, a miss or a second site fails `fw patch` instead of booting a guest whose Developer Mode never latches. Sites (`cbz` → `b`): 27.2 24B115 RELEASE `0x5BFC` → `0x5E80`, RESEARCH_RELEASE `0x5F00` → `0x6188`; 26.4 23E5207q, 26.4 23E244 and 26.5 23F75 RELEASE `0x55C0` → `0x5824`, RESEARCH_RELEASE `0x5878` → `0x5AE0`; 22G86 (iOS 18.6's cloudOS) RELEASE `0x5314` → `0x53E8`, RESEARCH_RELEASE `0x5628` → `0x56FC`; j236c RELEASE 27.2 `0x60B8` → `0x633C`. On in `minimal` and `watchos`; every other preset, `experimental` included, blocks it. |

**Checked** on a new `minimal` iPhone17,3 iOS 27.2 (24B119) guest with cloudOS
27.2 (24B115), normal environment, stock kernel and TXM: a restart keeps every
variable in `nvram.bin` (`fm-*`, `StartupMute`, `SetupCountryOverride`,
`user_language_enum`). Arming Developer Mode gives `AMFI: delaying developer
mode latching...` on the next boot and PreBoard's "Ready to Enable Developer
Mode"; Enable turns it on (`developer_mode.status` enabled), the LLB's handler
deletes the request from `nvram.bin`, and the next boot reaches Setup Assistant
with `AMFI: Developer Mode Is On` and no prompt. The control, the same guest
with the stock `cbz` word, lost the variables at LLB's save. The match finds exactly one
site in every vresearch101 LLB from cloudOS 18.6 (22G86) to 27.2, RELEASE and
RESEARCH_RELEASE; a selected patch that finds none, or more than one, fails
`fw patch`. Not checked: which variables guest userland may write.

This is the 2.x boot. A 3.x machine runs LLB only in DFU mode: in a normal boot
`vphone-hv` keeps the NVRAM and carries out the request itself
([guest NVRAM](../Host/guest_nvram.md)), whether this patch is on or not.

iOS 27.2 needs cloudOS 27.2 here. On the cloudOS 26.4 beta a `minimal` iOS
27.2 guest does not come up with or without this work: without it,
`apfs_sealvolume` fails with error 65 during the restore; with
`filesystem-exp-internal_release_type`, ramrod seals with `-a`, the seal
succeeds, and the first boot panics on "APFSX: could not validate root hash
Authentication error (80)" (reported in review, not reproduced here). Both
came from the merge sealing with the fast-mtree time, which only a cloudOS 27
ramdisk uses. With that fixed, the 26.4 kernel's shared region and the
lockdown-mode sysctl still stop the first boot, so `fw prepare` now refuses
the pairing. See "The cloudOS restore ramdisk, not the iOS version, decides"
in the `minimal` notes.

**Side effects: what now survives a restart.** The stock keep list holds none of
`boot-command`, `recovery-boot-mode`, `upgrade-retry`, `auto-boot-once` or
`panicmedic-*`, while iBoot's own NVRAM table reads all of them (27.2 RELEASE).
With the patch they survive as on an iPhone, so a guest could in principle keep
restarting into recovery or count panics towards panicmedic. Checked on a
`minimal` iPhone17,3 iOS 26.5 (23F77) guest on the recommended cloudOS 26.4
beta (23E5207q) with 4096 MB:
- The guest was panicked four times in a row, each time by writing `udf #0`
  at a halted vCPU's PC through the kernel gdb stub ("Undefined kernel
  instruction"), then stopped and started again.
- Every boot came back normally, with Developer Mode still on.
- Afterwards `nvram.bin` held the variables iOS writes for itself (`fm-*`,
  `StartupMute`, `SetupCountryOverride`, `boot-breadcrumbs`, `auto-boot=true`)
  but no `panicmedic-*` value, no panic info and no `recovery-boot-mode`. A
  panicked guest halts in the debugger and is restarted by the host, and the
  kernel writes no panic record to NVRAM there, so panicmedic has nothing to
  count.

Not reproduced: a guest that stops in recovery mode because of a kept variable.
vphoned cannot run `nvram`, and the guest's NVRAM can only be changed from
inside it, so there is no host-side way to clear one variable. Two ways back:
- A machine snapshot holds `nvram.bin` with the disk image and `SEPStorage`, so
  `vphone-cli vm snapshot revert <vm> <name>` on the stopped machine also
  returns NVRAM to that moment.
- With no snapshot, take the patch out and restore (not tried here):
  `vphone-cli fw set-patches <vm> --block llb-exp-nvram_scrub_bypass`, then
  `vphone-cli fw patch <vm>`, `vphone-cli vm launch <vm> --dfu` and
  `vphone-cli restore <vm>`. The LLB then runs the stock scrub again.
  (`vphone-cli vm create` has no `--block`; Launchpad's `vm create` has one.)

**Watch.** A `watchos` Apple Watch Series 11 (Watch7,18) guest with watchOS
26.4 (23T240) on cloudOS 26.4 (23E244), 4096 MB, with the patch:
- After the first restart the Developer Mode request was still there:
  `AMFI: armed security boot mode: 2`, then `AMFI: delaying developer mode
  latching...` on the next boot.
- The variables watchOS writes for itself (`SetupCountryOverride`,
  `lca_wifi_country_override`) were kept across both restarts, the second a
  cold stop and start, and both boots came up with no panic.
- Unpaired, the watch boots into its pairing screen (setup cannot be skipped
  there), and no PreBoard confirmation appeared. The second boot's AMFI
  consumed the request (`AMFI: finished: 0 1`), so Developer Mode stayed off.
- Paired with a virtual iPhone (iOS 27.2), Settings › Privacy & Security ›
  Developer Mode › Restart armed the request (`AMFI: armed security boot mode:
  2`), the next boot delayed latching (`AMFI: delaying developer mode
  latching...`), and confirming turned Developer Mode on. It was still on after
  a cold stop and start (`AMFI: finished: 1 1`), with no panic.
- A paired watch built without the patch lost the request at the restart: AMFI
  armed it, and the next boot went straight to `AMFI: finished: 0 1`.

**iPad.** A `minimal` iPad mini (A17 Pro, iPad16,1) with iPadOS 26.6.2 (23G90)
on the cloudOS 26.4 beta, 6144 MB, went through the same steps:
- the Developer Mode request survived the restart (`AMFI: delaying developer
  mode latching...`);
- PreBoard asked, and Enable turned Developer Mode on;
- `devicectl manage pair` worked, the Developer disk image was usable, and
  `device process launch com.apple.Preferences` launched Settings;
- Developer Mode was still on after another restart, with no panic.

PreBoard draws its text in a narrow column on the iPad; it still works.
iPadOS 27.0.1 (24A446), the catalog's default for that iPad, does not get
through a `minimal` restore here, with or without this work's patches. With
them, the first boot panics on `APFSX: could not validate root hash` (a
root_hash mismatch). With `llb-exp-nvram_scrub_bypass`,
`devicetree-exp-syscfg_placeholders` and `filesystem-exp-internal_release_type`
all blocked, restore already stops at "failed to seal system volume". So the
failure is not caused by these patches. It is the iOS 27 seal-time mismatch,
and past it the 26.4 kernel, described in the `minimal` notes ("The cloudOS
restore ramdisk, not the iOS version, decides"). `fw prepare` now refuses that
pairing, and there is no cloudOS 27.0 to name instead.

## Apply selected Preboot identity during guest updates (2026-10-21)

`preboot-exp-devicetree_identity` was advertised as an `update-environment`
guest patch but its installer call enabled identity only for full installs.
Launchpad's Apply to Guest therefore completed with the identity still pending.
Environment updates now run the existing identity rewrite when the current
resolved plan selects it, using the installed tree without a restore directory.
The patch bytes, presets, board-presenting guest guard, post-identity repair
backup and existing off-state behavior are unchanged. This fixes the same
delivery path for CLI updates, bundle changes and template guest-patch steps;
other Preboot repairs already used it. It does not enable the eight firmware
DeviceTree identity edits or establish that Apple will deliver Photos models.

Validation on `upstream/main` `047642f8` (2.10.1): 77 existing tests in eight
suites pass, covering guest device trees, patch resolution/catalogue/drift,
board audio, microphone-array removal, iPhone product properties and haptics.
The complete `VPhone` Debug build and bundle admission also pass.

## The iPhone17,3 presents its board (2026-10-25)

`VPhoneGuestDevice.presentsBoard` no longer excludes the iPhone17,3; only the
XS Max keeps the shared tree. An iPhone17,3 guest now gets the separate
installed tree and the `devicetree-cfw-ipad_*` presentation from
`DeviceTree.d47ap.im4p`, as every other iPhone does, and skips
`preboot-exp-devicetree_identity`. No patch is new. `ipad_identity` is on in
`standard`, so a `standard` iPhone17,3 guest now reports `iPhone17,3` instead
of `iPhone99,11`. The catalog's release list keeps its iPhone17,3 check
explicit (`VPhoneFirmwareCatalog.pairings`), so its pairings do not change. Checked on
a new `iPhone17,3 27.0.1 (24A446)` guest, cloudOS 26.4 (23E5207q), plain
`standard`: the restore tree split off `DeviceTree.vphone600ap.guest.im4p`;
the receipt records the `ipad_*` patches and
`preboot-cfw-devicetree_board_audio`; `device.info` reports `iPhone17,3` at
430x932 @3x; Settings > About shows Model Name iPhone 16 and an Action
Button row; the Camera app shows the .5/1x/2 lenses and the test pattern;
with Location Services on, `location.set` reads back a fresh simulated fix
and `bluetoothd`/`locationd` keep their boot PIDs (no #438). Crash reports
held only the documented restore-reboot panic and `duetexpertd` datavault
crashes, plus one `NANDTaskScheduler` PAC kill in its Core Data failure
logging (no ANS NAND on a VM), not on a device tree path.
