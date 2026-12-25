[Patch comparison](../0_binary_patch_comparison.md)

# Kernel and cloudOS versions

## Set-uid exec on the cloudOS 27.2 kernel (`kernel-boot-hook_cred_label`, 2026-12-25)

The patch reported success on 27.2, but its cave skipped its work on every exec,
so the set-uid bit of a file on the nosuid data volume (`sudo`, for one) had no
effect. No new patch, identifier or preset; the finder and the cave of
`kernel-boot-hook_cred_label` changed.

**Cause.** `vnode_getattr` was taken from the first string that contains its
name. 27.2 has an earlier one in the shared region code, and the call nearest to
it is a pointer hash that never returns zero, so the cave always skipped its
work. Besides, `proc.p_flag` was fixed at `+0x454`; on 27.2 it is `+0x444`, and
`+0x454` looks like the reference count. A correct function with the old offset
would have damaged that field, so both changed at once.

**Now.** Functions, structure offsets, the ops slot with its discriminator and
the attribute request are read from the kernel's own set-uid path. If one of
them is missing or two places disagree, nothing is written and the log names it.
P_SUGID is set with an atomic `LDSET` as the kernel does.

| | 26.1 to 26.7 | 27.2 |
|---|---|---|
| ops entry | slot 18 -> cave -> original hook | the same |
| `vnode_getattr` before | right | a pointer hash |
| `p_flag` before / now | `+0x454` / `+0x454` | `+0x454` / `+0x444` |
| P_SUGID before / now | load, `ORR`, store / `LDSET` | the same |
| attribute request before / now | `0x380` / the kernel's own `0x20000120390` | the same |
| cave before / now | 46 words / 40 words | the same |

**Checked.** Offline on the research kernels of cloudOS 26.1, 26.2, 26.3, 26.4
beta, 26.4, 26.5, 26.6, 26.7 and 27.2, on four release kernels and on the 27.2
kernel with the 26.4 donor drivers: every value resolves, and the caves differ
only in addresses and `p_flag`. In a guest, iPhone17,3 with iOS 27.3.1 (24C101) on
the cloudOS 27.2 kernel, which failed all of it before: a 4755 file of root gives
`mobile` euid 0 with the saved uid right, a 2755 file egid 0, 6755 both, 0755
neither, and `sudo` asks for a password. 816 process starts in 20 seconds left no
process behind and caused no panic. The steps are in
[the patch note](../KernelCustomFirmwarePatches/patch_hook_cred_label_update_execve.md).

**What the kernel does itself.** The stock `exec_handle_sugid` of these nine
kernels never changes uid or gid, on a volume without nosuid either: the step is
not built in, and the cave supplies it. After the label update it always copies
the effective ids to the saved ones. For a set-gid file the caller's effective
group is replaced in the group list, the others stay.

## The FileProvider trampoline reads its offsets from the kernel (`kernel-boot-fpfs_scoped_open`, 2026-12-25)

The trampoline walks thread -> read-only half -> `proc` -> `p_comm` to find the
FileProvider daemons. All three offsets were written down for the 26.4 kernel.
The first one is different on almost every release, so on the other 26 kernels
the walk went through a wrong field:

| cloudOS | thread -> read-only half | -> `proc` | `p_comm` |
|---|---|---|---|
| 26.1, 26.2, 26.3 | `+0x3E0` | `+0x18` | `+0x56C` |
| 26.4 beta, 26.4 | `+0x3F0` | `+0x18` | `+0x56C` |
| 26.5, 26.6, 26.7 | `+0x3F8` | `+0x18` | `+0x56C` |
| 27.2 | `+0x400` | `+0x18` | `+0x55C` |

`KernelProcessNameLayout.swift` reads them now:

- **The process** the way `exec_handle_sugid` gets the running one: the thread's
  field that `vfs_context_current` returns, and the field of it that is the
  process whose P_SUGID is set.
- **`p_comm`** from the log calls with `process %s[%d]` in their format. The
  argument for `%s` is the result of `get_bsdtask_info` plus the offset. Two
  functions at least must show it, all must agree and ask the same function. The
  27.2 shared region code logs `[%d(%s)]` with pid and name of one process, and
  that name has to be at the same offset.

If one is missing or two disagree, nothing is written and the log names it. Three
checks are new besides: the entry must be signed for the type of
`mpo_vnode_check_open` (`0x1586`, which Clang derives from its prototype), it must
still be the kernel's own (a neutered entry keeps its signature, and the
trampoline would hand over to the allow stub), and a thread without a process is
allowed instead of read. The trampoline has 22 words, 20 before.

The gate is unchanged: a 27 base on a pre-27 kernel. On the 27.2 kernel every
value resolves and the trampoline is right offline. To use it there, the sandbox
patch has to leave `ops[267]` alone on that kernel as well, both under one
condition, and a guest has to show that the first vnode opens after launchd do
not panic.

## Which patches a guest needs is read from two kernels (2026-12-25)

A guest runs the userland of one release on the kernel of another. Until 3.4.6 the
version numbers of both decided which patches that takes. Now a value decides that
the kernels carry themselves. Apple built the guest's userland for the kernel of
the same firmware, so what that kernel takes is what the userland sends.
`KernelUserlandInterface` reads the values from the guest's own kernelcache and from
the kernel being patched with the same code, and `KernelGuestNeeds` compares them.

| Kernels | Frame | Shared region | Disk image interface | VMA2 tag | Asks containermanagerd |
| --- | --- | --- | --- | --- | --- |
| cloudOS 18.1 | `0x508` | 6 GiB | 8 | none | yes |
| cloudOS 18.6 and 18.7.2, iOS 18.6 | `0x514` | 6 GiB | 8 | none | yes |
| cloudOS 26.1 and 26.2, iOS 26.1 | `0x560` | 6 GiB | 9 | none | yes |
| cloudOS 26.3, iOS 26.3.1 | `0x588` | 6 GiB | 9 | none | yes |
| cloudOS 26.4 beta to 26.7, iOS and iPadOS 26.4 to 26.6.2, watchOS 26.4 | `0x588` | 6 GiB | 9 | `c1av` | yes |
| cloudOS 27.2, also with the 26.4 drivers; the 27.0 to 27.2 kernels of the devices | `0x6E0` | 57 GiB | 11 | `c1ma` | no |
| all 27.3 and 27.3.1 kernels of the devices | `0x830` | 57 GiB | 11 | `c1ma` | no |

| Patch | Applied when |
| --- | --- |
| `kernel-boot-iomfb_swapend` | the kernel takes less than `0x6E0` and the guest sends that or more |
| `kernel-boot-shared_region_size` | the guest's region is larger than the kernel's |
| `kernel-boot-di2` | the guest's interface number is higher |
| `kernel-cfw-image4_cryptex1_vma2` | the kernel says `c1av`, the guest's own `c1ma` |
| `kernel-boot-container_manager_upcall_force_success` | the kernel asks at exec, the guest's own does not |
| `kernel-boot-fpfs_scoped_open` | as `kernel-boot-di2`. Its offsets are right on 27.2 too, but there it has not run in a guest |
| `kernel-boot-iouc_sandbox_gate`, else `kernel-cfw-paravirt_user_clients` | the guest sends the wider frame. This is a stand-in: which denial kept that generation's display black was never found |
| `kernel-cfw-virtio_ane_chunking` | the guest sends the wider frame, and the kernel has the driver. Also a stand-in: the request size is in no device kernel |
| `kernel-boot-arm64e_x1` | the device has an ARM64E_X1 userland |
| `kernel-boot-x1_exception_port` | the kernel refuses the port. 26.1 to 26.3 always do, 27.2 because its rule is enforced (mode 3). 26.4 beta to 26.7 only count violations, and the patch is reported as not needed |
| `kernel-cfw-aks_unlock_bag`, `kernel-boot-cssc_emulation`, `kernel-boot-exec_security_policy_kill`, the Frida patches, `kernel-cfw-paravirt_gpu_task3` | the site is there. A kernel that has the change itself is reported as in place |

**Where the guest's kernel comes from.** `fw patch` reads the kernelcache that the
restore tree's manifest names for the device; for a guest made from an OTA,
`fw prepare` stages that file. The values go into `PatchPlan.plist` as `GuestKernel`,
so `cfw update-kernel` needs no restore tree. A plan of an older release has no such
key. Which generation it was for shows in the patches it selected, and it is read as
that. With neither file nor plan, `fw patch` says so and stops.

**When the mix cannot be built.** `cfw update-kernel` then takes the kernelcache of
the last `fw patch` from the restore tree, unless the owner switched a kernel patch
since. Only kernel patches are compared, and those 3.4.5 left out by version do not
count. The finders of the patches that run did not write then look into that
kernelcache. One that is neither in place nor unneeded is reported as MISSED.

**Read, not run.** The table comes from the kernelcaches. In a guest, a pairing that
gained a patch is still to be tested: iOS 27 on cloudOS 26.1 to 26.3, and an iOS 26
guest with `cssc_emulation`, `exec_security_policy_kill` and `aks_unlock_bag`.

## `standard` on a cloudOS 27.2 kernel (2026-11-16)

*The flags `applyIOS27` and `applyIOS27LegacyKernel` named here were removed on
2026-12-25; the section above says what decides now.*

The 27.2 kernelcache
recipe (`27.2_24B119`: cloudOS 27.2's 24B112 kernel with the vphone600 26.4
donor kexts) was usable only under `minimal`, which runs no kernel patcher.
Under `standard` the JB kernel layer aborted with "cannot validate required
ARM64E_X1 kernel admission" and, before that, silently missed seven other
boot-essential patches. Two separate causes, and no new patch identifier,
preset or instruction site for either.

**1. Shims for the 26.4 kernel were required on a kernel that is not 26.4.**
`applyIOS27` meant "the iPhone base is 27" and gated both the patches a 27
userland needs on any kernel and the ones that only make the 26.4 kernel
behave the way a 27 kernel already does. The second group is now
`applyIOS27LegacyKernel` (base 27 *and* cloudOS 26.4), mirroring the restore
seal's existing condition. Each patch was classified by running it against
both kernels: `ioucFailedSandbox`, `cssc`, `arm64eX1Admission`,
`execSecurityPolicyKill` and `fpfsScopedVnodeOpen` resolve on both and stay on
`applyIOS27`; `diskImages2ClientAbi`, `sharedRegionSize`,
`containerManagerUpcall`, both `iomfbSwapEnd` gates and sandbox `ops[124]`
resolve only on 26.4 and are now skipped on a 27 kernel. The 27.2
`vresearch101` kernel already carries subtype-12 support in `exec_mach_imgact`
and `vm_shared_region`, and carries a `cmp w1,#0xc` → grade `0xd` arm in
`ml_grade_binary`, but dispatches to that arm only when
`cpu_datap->cpu_subtype == 0xc` while booting with `cpu_subtype == 2`
(rejecting an `arm64e.x1` `/sbin/launchd` with `EBADARCH`, `errno 86`,
`#1023`); on a 27 kernel `kernel-boot-arm64e_x1` routes `ml_grade_binary`'s
`cpu_subtype == 2` branch to the subtype-12 grader instead of opening the
three 26.4 caves. Meanwhile the 27.2 kernel has no container-manager upcall
to force, iOS 27 having deleted it, and DiskImages2 previously applied its notification-port widen while
its two ABI gates matched nothing, growing an array whose bound checks stayed
stock — an all-or-nothing claim that held within one gate group but not across
the pair.

**2. iOS 27 collections carry BTI landing pads, which hid the real misses.**
A called function begins with `BTI C` one word ahead of its `PACIBSP`, so every
`BL` targets the pad while `findFunctionStart` reports the prologue. Caller
lookups keyed on the prologue came back empty, and `findFuncEnd` started on a
pad hit that function's own `PACIBSP` immediately and reported an empty body,
so callee scans found nothing. `functionEntries` / `isCall` / `callers(of:)` /
`functionBody(at:)` in `KernelPatcherBase` accept both entry forms, and
`findFuncEnd` steps past a leading pad. That alone restored
`kernel-boot-apfs_vfsop_mount`, `kernel-boot-handle_fsioc_graft` and the
`postValidation` compare. Three further reveals were retargeted on their own
evidence: apfs renamed `authenticate_root_hash` to `validate_root_hash`
(same string-table slot, same neighbours — both names accepted);
`_apfs_graft` and `_handle_fsioc_graft` are no longer the first referrer of
their own name string, so every reference is tried and the body holding the
call wins; AMFI's trust-cache query gained an argument, moving the
`AMFIIsCDHashInTrustCache` out-param from x2 to x3, so the match discovers the
register and the always-allow stub stores through it (`encodeMovX` /
`encodeAddImm12` / `encodeCompareBranch` / `encodeStrXUnsignedOffset`
reproduce the frozen x2 words exactly); the TXM post-validation flag test sits
~0x64 past the log call instead of ~0x14, so the anchor is the
`ldrb wM,[xN,#imm] ; tbnz wM,#0` pair rather than "the first TBNZ in a narrow
window"; and `vm_map_protect`'s fused gate is unchanged except that the
vm_map_entry flag moved from bit 22 to bit 18, so the anchor is "a single
entry-flag bit" and whole-text uniqueness, not the bit index.

**3. The 27.2 LLB rejects the unsealed root volume (the no-Apple-logo boot).**
With the kernel layer fixed, a `standard` guest restored and then stopped in
iBoot recovery instead of booting: no Apple logo, no vphoned, `vm launch`
exiting 0. The cause is not the kernel at all. `cfw install` finishes by
renaming the root snapshot to `orig-fs.disabled.rn-*` so the VM boots the live
volume, and LLB verifies that volume before handing off. All five
`llb-boot-rootfs` bypasses missed on the cloudOS 27.2 LLB: the `__LINE__`
literals they pin (`0x3B7`, `0x3C2`, `0x110`) moved, and the shape fallback
could not run because it located the rootfs function through a unique
`cmp x8, #0x400 ; b.hs` size gate the 27 LLB no longer spells. iBoot's own
serial output names the gate that stopped it — `503b7933ad51055:977`, and
977 is `0x3D1`, the error code of the first verification gate in that
function. `rootfsFunction()` now falls back to the load the function opens
with, the unique `ldr xN, [xM, #0x3c8] ; cbz xN` whose structure offset is the
same on both boot chains, and the existing "last two gates" logic then finds
`0x3D1` and `0x3D8` exactly where `0x3B7` and `0x3C2` used to be. The old
anchor is tried first, so a boot chain that still has the size gate resolves
byte for byte as before: the 26.4 LLB keeps all five records at 0x36A1C,
0x366F0, 0x36A64, 0x3A608 and 0x3A7C8. The 27.2 LLB gains four
(0x41D18, 0x41D3C, 0x45C7C, 0x45E58). *Corrected 2026-12-25:* this said that the
`cmp x8, #0x400` NOP has no site there because the comparison is gone. It is
spelled `cmp x8, #0x3ff ; b.hi`, the same bound, at 0x41B70, and is patched since
3.4.6 (see "Finders that landed wrong or drifted"). This is a pre-existing boot-chain gap,
not a regression — `minimal` misses the same five and boots anyway, because it
keeps the sealed snapshot and never asks LLB to accept a modified volume.

**4. Two patches that matched on the 27 kernel but meant the wrong thing there.**
Matching is not applicability, and both of these matched cleanly and broke the
boot. `kernel-boot-post_validation{,_unsigned}` neutralise AMFI's "reject unless
SHA-256" gate by rewriting `cmp w0,#2` to `cmp w0,w0`. The 27 kernel asks the
opposite question a few instructions later — `cmp w0,#1` against
`CS_HASHTYPE_SHA1`, branching away when it is *not* SHA-1 — reached by the same
shape, `w0` from a `BL` then a `b.ne`. Forcing equality there rejects every
signature instead of admitting them: AMFI logged
`/sbin/launchd: in-kernel: Hash type is SHA1` and init panicked with
`namespace 9 code 0x1` (`OS_REASON_EXEC` / `EXEC_EXIT_REASON_BAD_MACHO`). The
immediate is now part of the match (`isSHA256RejectCompare`), so the SHA-1
constant is never a candidate and the 27 kernel takes neither record. The gate
it was reading is `cs_blob->csb_hashtype->cs_type` — `ldr x8,[x0,#0xa0] ; ldrb w0,[x8]`.

`kernel-boot-fpfs_scoped_open` is a 27-*userland* fix written with vphone600
*kernel* struct offsets: its trampoline walks `TPIDR_EL1 -> uthread +0x3F0 ->
proc +0x18 -> p_comm +0x56C` to compare the process name against `"Resolver"` /
`"fileprov"`. A 27 kernel lays those out differently, so the first vnode open
after launchd starts took a kernel data abort. It is `applyIOS27LegacyKernel`
now, and `ops[267]` is neutered wherever the trampoline is not installed, so
the entry is never left half-handled. Retargeting those offsets to the 27
kernel is the open follow-up (they are read from the kernel since 2026-12-25, see
above; the gate is unchanged); without the trampoline the ResolverService
parent-walk balloon may return on a 27-kernel guest.

**Validation.** On the 27.2 mix the kernel layers go from 23 base records with
five misses plus a fatal abort to **28 base and 85 CFW records**; the 26.4
reference kernel (iPhone19,2 27.2 on cloudOS 26.4) still produces 28 base and
107 CFW records at the same offsets, and a full `fw patch --preset standard`
over a 26.6.1 guest produces the same 236 records and byte-identical component
outputs before and after. `FirmwarePatcherTests` reports 137 issues both before
and after, all of them the missing `ipsws/` reference fixtures.

**A `standard` guest on the cloudOS 27.2 kernel boots.** `test_272_standard`
(iPhone17,3, iOS 27.2 24B119 on cloudOS 27.2 24B115, preset `standard`, no
overrides) reaches the UI with vphoned answering: `device.info` reports
`ios_version 27.2.0`, `kernel 27.2.0`, screen on and unlocked, 200 apps, no
panic. The remaining `fw patch` misses on that kernel were
`kernel-cfw-aks_unlock_bag` (self-guards on a kernel that already accepts five
scalars) and `kernel-cfw-display_promotion` (120 Hz; the guest runs at 60),
neither boot-essential; since 3.4.6 the first is in place and the second is found.

## Finders that landed wrong or drifted (2026-12-25, 3.4.6)

An offline audit of the patches on all nine cloudOS kernels (26.1, 26.2, 26.3, 26.4
beta, 26.4, 26.5, 26.6, 26.7, 27.2) found patches that wrote at a wrong place, wrote one
instruction too many, or found nothing where there was something. What changed, with the
sites of the kernels:

| Patch | Fault | Now |
| --- | --- | --- |
| `kernel-boot-syscallmask` | The tail branch it redirected belonged to the next function, so it had no effect on any kernel. At its place it panics the guest: Sandbox compares the masks of a process with its profile after each exec. | Withdrawn. [Page](../KernelCustomFirmwarePatches/patch_syscallmask_apply_to_proc.md) with the readers of the masks per kernel. |
| `kernel-boot-handle_get_dev_by_role` | The third NOP removed the refusal of a lookup outside a volume group, which is about the arguments and not a permission. | Two records (26.4 beta `0xfffffe0008b7da14`, `…da28`; 27.2 `0xfffffe0008b4cf2c`, `…cf40`). The third branch stays (`0xfffffe0008b7dac0`, `0xfffffe0008b4cfd8`). |
| `kernel-boot-cred_label_update_execve` | `cbz x26` in the cave skipped onto the store, so a NULL flags pointer was written to. | It skips to `mov w0, #0`. |
| `kernel-cfw-proc_pidinfo` | `.nop_guard_a` removed the `kernproc` fallback of the inlined `current_proc()`. | Only `.nop_guard_b`. |
| `kernel-boot-dounmount` | Removed `vnode_rele(coveredvp)`: each unmount leaked a use count. | Withdrawn. [Page](../KernelCustomFirmwarePatches/patch_dounmount.md) |
| `kernel-boot-bsd_init_auth`, `kernel-boot-post_validation_unsigned`, `kernel-boot-amfi_execve` | Wrote what `bsd_init_rootvp`, `post_validation` and `cred_label_update_execve` write, and never had a record. | Merged into those; the old names are still read. |
| `kernel-cfw-aks_unlock_bag` | Reported missed on kernels that take five scalars. The block was told from its sibling by a register the compiler chose. | The case of selector 12 (`mov w1, #0xc` for the permission check after the arguments). 26.6, 26.7 and 27.2 test for 5 themselves (`cmp w8, #5` at `0xfffffe0007dfda70`, 27.2 `0xfffffe0007ff6970`) and are in place. |
| `kernel-cfw-display_promotion` | Missed on 27.2, where the three loads use other addressing forms. | Width, height and rate are three loads at d, d+2 and d+4 from one base, whatever the form. 27.2 `0xfffffe0007f67984`. |
| `llb-boot-rootfs.bhs_0x400` | Missed on 27.2, where the bound is spelled `cmp x8, #0x3ff ; b.hi`. | Both spellings, on the field loaded from `+0x38`. The branch is at 26.1 `0x2ACA0`, 26.2 and 26.3 `0x2AD20`, 26.4 beta `0x366F0`, 26.4, 26.5 and 26.6 `0x367F0`, 26.7 `0x36844`, 27.2 `0x41B74`. It has no effect in a guest and is checked offline only: LLB runs neither in a DFU restore nor in a normal boot, where `vphone-hv` loads the kernel itself. That is true of every `llb-*` patch. |
| `kernel-boot-shared_region_size` | Missed on 26.1 to 26.3. | The form with a register each for size and base. [Page](../KernelCustomFirmwarePatches/patch_shared_region_size.md) |
| `kernel-exp-frida_vm_map_delete_immutable_code` | Missed on 27.2 and called it success. | Reads the entry's layout from the kernel. [Page](../KernelCustomFirmwarePatches/patch_vm_map_delete_immutable_code.md) |
| `kernel-exp-frida_fork_inherit_invalid_code` | Found on the 26.4 beta kernel only. | Found on 26.4 to 27.2. [Page](../KernelCustomFirmwarePatches/patch_fork_inherit_invalid_code.md) |
| `txm-boot-trustcache_bypass` | With `txm-cfw-executable_remap` its call lies behind the early return of `txm-boot-selector24_bypass`, on every TXM. | Not written there and reported as not needed. With `txm-boot-precheck_admission`, or without the selector 24 bypass, it is written as before. |

The base the finders stand on:

- `findFuncEnd` took the next `pacibsp` for the end of a function. XNU has functions
  without one. It follows the control flow now: a function ends behind the last
  instruction its own branches reach that does not fall through.
- `findPanic` fell back to the third most called function when it could not confirm
  `_panic`. It now asks for callers that pass a format with `@%s:%d`, for more than half
  of the callers whose string is known, and has no fallback. `_panic` leads by a wide
  margin on all nine kernels (26.1: 8258 of 8467 callers; the next function has less than
  a hundred).
- The rows of `mac_policy_ops` and `sysent` are checked against the C type that the
  kernel signs each pointer with (`KernelFunctionPointerType`), before one is written.
- `kernel-boot-post_validation.cmp_w0_w0` has no site on 27.2: the function there refuses
  SHA-1 only. The base patch says so and reports no miss.

What had to stay the same did: every other record on the prepared machines, one or more
per cloudOS, has the offset and bytes of 3.4.4, apart from `kernel-boot-hook_cred_label`,
which changed on its own (see "Set-uid exec on the cloudOS 27.2 kernel").

## iOS 27 MobileAsset Cryptex1 FourCCs and VirtIO ANE chunking ABI (`kernel-cfw-image4_cryptex1_vma2`, `kernel-cfw-virtio_ane_chunking`, 2026-12-20, issue #1002)

`standard` and `experimental` now include two iOS-27 userland kernel
compatibility patches:

- **`kernel-cfw-image4_cryptex1_vma2`** (applied when this kernel says `c1av` and the guest's own `c1ma`, 2 sites): On `cloudOS 26.4` (`vphone600`), `AppleImage4.kext` tags `CHIP_CRYPTEX1_MOBILE_ASSET_VMA2` and `CHIP_CRYPTEX1_MOBILE_ASSET_DFU_VMA2` in `__DATA_CONST` as `'c1av'` / `'c1dv'`, whereas iOS 27 `libimg4` / `mobileassetd` and `cloudOS 27.2` `AppleImage4.kext` unify them with AP's `'c1ma'` / `'c1md'`. Without alignment, Secure MobileAsset Cryptex personalization fails on 26.4-kernel iOS/iPadOS 27 guests (`AppleImage4: failed to resolve nonce slot handle: fourcc = c1ma, handle = 0x5`, `SecureMobileAssetErrorDomain Code=102`, `SecureUnableToPersonalize(6535)`). Anchored by exact NUL-bounded chip name strings, `ARM64E_KERNEL` non-auth chained rebase decoding at `+0x08`, version word `1` at `+0x10`, and the one-way `VMA2` `+0x50` → `DFU_VMA2` peer link (`DFU_VMA2` `+0x50 == 0`); self-guards on kernels already carrying `'c1ma'` / `'c1md'` (`27.2_24B119`). Verified on `vphone600_26.4_23E5207q` release (`0x819748`, `0x8188D8`) and self-guard verified on `27.2_24B119`.
- **`kernel-cfw-virtio_ane_chunking`** (applied when the guest is of the generation that sends the wider frame, 4 sites): Even `27.2_24B119` inherits `AppleVirtIONeuralEngineDevice.kext` from the `26.4` `vphone600` donor (`cloudOS 27.2` ships none). In `26.4`, selector `22` (`0x16`, `sChunking`) expects a `0x1c8`-byte `VirtANEChunkingInStruct` (`genericFileName[0x100]` at `+0x21`, `csIdentity[0x80]` at `+0x121`, `overWriteFileName[0x20]` at `+0x1a1`). iOS 27's `_ANEVirtualClient` doubled `genericFileName` to `char[0x200]` and widened `overWriteFileName` to `0x25` bytes (`0x2c8` total), shifting `csIdentity` to `+0x221` and `overWriteFileName` to `+0x2a1`, causing `IOUserClient::externalMethod` to reject `> 200 MiB` chunked transfers with `0xe00002c2` (`kIOReturnBadArgument`). Anchored by the unique `IOExternalMethodDispatch` entry (`0, 0x1c8, 0, 1` with code pointer in `__DATA_CONST`) and the `"chunkSequence"` `ADRP+ADD` string xref in `__TEXT_EXEC`, decoded via `ARM64Disassembler` semantic operands and re-encoded via `ARM64Encoder.encodeAddImm12` / `encodeLdrBUnsignedOffset` (all-or-nothing across all 4 sites). Verified on both `vphone600_26.4_23E5207q` release (`0x8DA93C`, `0x103E240`, `0x103E31C`, `0x103E324`) and `27.2_24B119` mix (`0x987424`, `0x11ED9C0`, `0x11EDA9C`, `0x11EDAA4`). See [Photos Spatial Scene](../Guest/photos_spatial_scene.md).

## iOS 27.3 (`24C69`) on cloudOS 26.4 hybrid guests (2026-12-16)

> **Corrected 2026-12-23.** This section said that iOS 27.3 runs without new
> patches on cloudOS 27.2. It does not: the VM window stays black. The check
> compared guest screenshots, which the guest renders without submitting a swap,
> so they show a picture either way. The `+0x40` alignment below also misplaced
> most fields on cloudOS 26.4. See
> [iOS 27.3 swap layout](#ios-273-swap-layout-2026-12-23).

When iOS 27.3 (`24C69`, `iPhone17,3`) is paired with the cloudOS 26.4
(`23E5207q`) kernel, two guest-side compatibility patches are required, enabled
in `standard`. The first follows from the two swap sizes alone. The second is
gated to `iOSBase: .atLeast(major: 27, minor: 3)` with `cloudOS: .major(26)`:

1. **`dyld-boot-iomfb_swapend` (extended applicability).** In iOS 27.3
   `IOMobileFramebuffer`'s `_kern_SwapEnd` grew from `0x6E0` to `0x830` bytes
   and shifted the token/layer fields `+0x40` bytes (`connection +0xf0/+0xf4`),
   matching HomeView 27.3 (`24V669`). On cloudOS 26.4, `KernelCustomFirmwarePatchIomfbSwap`
   retargets `swap_submit` to `0x6E0`. Up to 3.2.2 the patch then moved the input
   pointer (`add x2, x19, #0x18 -> #0x58`) and the size (`mov w3, #0x830 ->
   #0x6e0`) on cloudOS 26.x only. The conversion described below replaces it.

2. **`system-backboardd-boot-wirelessperception_lookup` (new, boot-essential).**
   During `backboardd` startup, `_AWStartStandaloneServer` ->
   `-[AWAttentionAwareService getSupportedEvents]` synchronously queries
   `WirelessPerception` (`com.apple.wirelessperception.session`, served by
   `/usr/libexec/wirelessperceptiond`) on the main thread under a
   `dispatch_group_wait`. The cloudOS 26.4 kernel's built-in platform sandbox
   profile for `backboardd` predates this service (`Sandbox: backboardd deny(1)
   mach-lookup com.apple.wirelessperception.session`), invalidating the XPC
   connection and leaving `backboardd` wedged in `_dispatch_group_wait_slow`
   before `CARenderServer` or `com.apple.backboard.display.services` check in
   (stalling `com.apple.datamigrator` and `SpringBoard`).
   `BackboardWirelessPerception.h` in `launchdhook-vphone.dylib` mirrors
   `InstallCoordinationPersona.h`: when the root-owned marker
   `/usr/lib/vphone-backboardd-wirelessperception-lookup` is present,
   `vpSandboxCheckByAuditToken` allows `mach-lookup` (name filters 2, 3, 12)
   for `com.apple.wirelessperception.session` only when the requesting audit
   token resolves via `proc_pidpath` and `csops_audittoken` (`CS_OPS_IDENTITY`)
   to `/usr/libexec/backboardd` (`com.apple.backboardd`). Blocked in the Apple
   TV, HomeView, HomePod and visionOS presets.

**Validation.** Unit-tested by `BackboardWirelessPerceptionTests` (`make -C
VPhoneGuestComponents test-backboard-wirelessperception`) and
`FirmwarePatchSetCatalogTests`. Boot-tested end-to-end on `uozi-m6-01` (Apple
M6, macOS 27.2.1) for `iPhone17,3` `27.3 (24C69)` on both `cloudOS 27.2 (24B115)`
(full `vm create`, 236 patches, SplashBoard `.ktx` `decmpfs` type 16 read, Home,
Settings, Safari) and `cloudOS 26.4 (23E5207q)` (`cfw install` with both
patches, `vm template setup --strict` settling in 10s, Home & Settings at
1179×2556 @3x, `vphone-launchdhook-sandbox.log` recording `allow mach-lookup
com.apple.wirelessperception.session`, zero panics).

## iOS 27.3 swap layout (2026-12-23)

On an iOS 27.3 guest with the recommended cloudOS 27.2 the VM window stayed
black at 0 fps, while guest screenshots showed the picture.

**Cause.** `_kern_SwapEnd` submits a frame through external method 5 of
`IOMobileFramebufferUserClient`. The kernel compares the size of the structure
twice, in the method table and in the handler (`cmp w2, #size ; b.ne`), and
refuses any other:

| Release | Submits (`_kern_SwapEnd`) | Own kernel accepts |
| --- | --- | --- |
| cloudOS 26.4 `23E5207q` | | `0x588`, `0x6e0` with our kernel patch |
| cloudOS 27.2 `24B115` | | `0x6e0` |
| iOS 27.2 `24B119` | `0x6e0` | `0x6e0` |
| iOS 27.3 `24C69` | `0x830` | `0x830` |

[Every size that was read](#every-swap-size-and-who-decides-2026-12-25) is listed below.

Of the 101 external methods in that table, this size is the only difference
between the iPhone17,3 kernels of 27.2 and 27.3. No cloudOS accepts `0x830`.

**Why screenshots did not show it.** A guest screenshot is rendered on request by
the render server into a surface of its own and never reaches method 5. It says
nothing about what the VM window shows. Check the display with a picture of the
Mac window, or a frame taken from the host's side of the display, and with an fps
above 0.

**Layout.** The new fields are spread over the structure, so the old ones moved by
five distances. Offsets are in the connection object, whose structure starts at
`0x18`:

| 27.2 | 27.3 | Fields |
| --- | --- | --- |
| `0x018-0x0af` | same | swap parameters, debug info, event wait and signal values |
| `0x0b0-0x2e3` | `+0x40` | swap identifier, layer surfaces and rectangles, background colour, gamma and ICC, event ports |
| `0x2e4-0x57f` | `+0x60` | dirty region flag, subtitles, layer flags, brightness and EDR, colour matrix, blit, EDR compensation |
| `0x580-0x61f` | | nothing in the framework writes it, in either release |
| `0x620-0x63f` | `+0x100` | secure layer, post-blend masks |
| `0x640-0x6cf` | `+0x104` | post-blend surfaces and rectangles |
| `0x6d0-0x6f7` | `+0x150` | swap flags, frame timestamps, LPR metadata |

New in 27.3, without a place in the old structure: event wait and signal values
(`0xb0-0xef`) and ports (`0x324-0x343`) of post-blend layers, their enable mask
(`0x740`), and `0x7d4-0x81f`, which nothing in the framework writes.

The offsets come from comparing every `_kern_Swap*` setter of both releases. The
two iPhone kernels confirm them from the other side: the handler of 27.3 reads each
field the handler of 27.2 reads, `+0x40` and then `+0x60` further on.

So the alignment used up to 3.2.2, input `+0x40`, put only `0xb0-0x2e3` in place.
The parameters and event values before it and everything after it were read from
the wrong fields, on cloudOS 26.4 and on HomeView 27.3.

**Patch.** `dyld-boot-iomfb_swapend` and `dyld-exp-homeview_swapend` now make
`_kern_SwapEnd` build the 27.2 structure on its stack, range by range, and submit
that (`DyldSharedCacheIOMFBSwapEndConversion`):

- The connection object is only read, so it keeps its 27.3 layout for the setters.
  Every byte of the `0x6e0` is written before the call. The method has no output,
  so nothing comes back through the structure.
- The code uses `x8`-`x11`, which the call may change anyway, and `x30`, which the
  function has saved. The stack pointer is restored right after the call, before
  the result is saved, so the epilogue authenticates the return address against
  the value it was signed with. Stack use grows by `0x6e0` bytes.
- The 32 instructions go over the block of the same function that counts swaps and
  sends a Core Analytics report every 62nd: `ldr/add/str` of a counter in the
  connection, `cmp #62`, `b.lo`, the report, `str wzr`. Its first instruction
  becomes a branch past it. The patcher requires that nothing else in the function
  branches into it; in the images above nothing else in the framework does either.
  The report is what is lost.
- Left out: the events and the enable mask of post-blend layers. The kernel these
  guests run has no code for them.

**Gate.** None since 2026-12-25: every guest is looked at and the two sizes decide.
See [Every swap size, and who decides](#every-swap-size-and-who-decides-2026-12-25).
Up to 3.4.5 the patch was looked at on 27.3 and later, 26.0, 18, 17 and 16 only.

**Machines that exist.** An environment update applies it. One that has the earlier
alignment is recognised by its undo record, the 4 bytes of `add x2, x19, #0x18`
alone (`outdatedImplementations`), and gets it reverted and replaced in the same run.

**Checked on a guest (2026-12-23).** `iPhone17,3`, iOS 27.3 `24C69` on cloudOS 27.2
`24B115`, made with 3.2.2. The picture is the frame `vphone-hv` received, taken with
the `screenshot` request on the machine's control socket (a VM launched with a
window), and compared with the guest's own screenshot.

- With 3.2.2: the received frame is black, the guest screenshot shows the Home
  Screen.
- After one `cfw update-environment`: the received frame matches the guest
  screenshot, except for the black Dynamic Island area, which guest screenshots
  leave out. A second update left the patch as it was.
- Moving content, video, blur, rotation, screen off and on, and a restart: right.
  60 fps while something moves, 0 with the screen off, when the last frame stays.
  Colours were compared within sRGB, the colour space of the received frame. The
  display has no adjustable backlight, so brightness was not tested.

Not run on a guest: 27.3 on cloudOS 26.4, the replacement of an earlier alignment,
27.3.1, 27.4 beta and HomeView. For those the framework and the 26.4 kernel, with and
without its patch, were read.

### Every swap size, and who decides (2026-12-25)

A list of releases decided which guests were converted. Apple TV, HomePod,
Apple Vision Pro and Apple Watch were not on it, and neither was the restore
image of `minimal`. Their 27.3.x systems submit `0x830` as well, which the kernels
they are paired with refuse, and nothing said so.

`dyld-boot-iomfb_swapend` (`cfw install`; `dyld-exp-homeview_swapend` for
HomeView) and `filesystem-boot-iomfb_swapend` (`fw patch`, in the restore image of
`minimal` and `watchos`) now have no version condition. Both read the size
`_kern_SwapEnd` submits from the guest's shared cache and the size the kernel
accepts from the kernelcache that guest boots, and compare them
(`DyldSharedCacheIOMFBSwapEndPatcher.change(sent:accepted:)`):

| Submitted and accepted | Outcome |
| --- | --- |
| equal | not needed, with the size as the fact |
| `0x830` and `0x6e0` | the structure is converted, if five setters use the offsets of the table above |
| below `0x560` and `0x560` | `cfw install` raises the size, as for 26.0 and 18.6.2 before; in the restore image it is left out |
| any other pair | left out: a MISSED line with both sizes, and the run goes on |
| a size that cannot be read | an ordinary miss, which ends `fw patch` and `cfw install` |

Sizes that kernels accept, read from each kernelcache:

| Kernel | Accepts |
| --- | --- |
| cloudOS 18.1 | `0x508` |
| cloudOS 18.2.1, 18.3.1, 18.5, 18.6, 18.7, 18.7.2 | `0x514` |
| cloudOS 26.1, 26.2 | `0x560` |
| cloudOS 26.3, 26.4 beta `23E5207q`, 26.4, 26.5, 26.6, 26.7 | `0x588` |
| cloudOS 26.4 beta with `kernel-boot-iomfb_swapend`'s size patch for a 27 system | `0x6e0` |
| cloudOS 27.2 `24B115`, and the watch mix with the kexts of `24S116` | `0x6e0` |

Sizes that systems submit, read from each shared cache:

| System | Submits |
| --- | --- |
| iOS 17.7, 18.1 | `0x508` |
| iOS 18.2.1, 18.6.2, 18.7.2 | `0x514` |
| iOS 26.0 | `0x548` |
| iOS 26.1, 26.2, 26.2.1, iPadOS 26.1 | `0x560` |
| iOS 26.3.1, 26.4.2, 26.5.2, 26.6.2, iPadOS 26.6.2, HomePod 26.5, watchOS 26.4 `23T240`, tvOS 26.6.1 `23L781` (Apple TV HD) | `0x588` |
| iOS 27.0 `24A435`, 27.0.1, 27.2 `24B119`, 27.2.1, iPadOS 27.0.1 and 27.2.1, HomePod 27.0, 27.2 and 27.2.1, watchOS 27.2 `24S116`, visionOS 27.2.1 `24N124` | `0x6e0` |
| iOS 27.3 `24C69`, 27.3.1 `24C101`, 27.4 beta `24D5036l`, iPadOS 27.3.1, HomePod 27.3, watchOS 27.3.1 `24S320`, visionOS 27.3.1 `24N340`, tvOS and HomePod 27.3.1 `24K330`, HomeView 27.3 `24V669` and 27.3.1 `24V690` | `0x830` |

An Apple TV HD has a plain `arm64` cache and no other; the reader opens it.

**Every offered pairing.** All recommended ones resolve: iOS 18.1 to 18.7.2 on
their own cloudOS, 26.1 to 26.6.2, watchOS 26.4 and the Apple TV HD are equal;
18.6.2, 26.0 and 26.0.1 on cloudOS 26.1 are raised to `0x560` by `cfw install`; 27.0 to 27.2.1 are
equal, on cloudOS 26.4 through the kernel patch; 27.3 and later are converted.
`minimal` never raised a size and still does not: see the next paragraph.

**What a raise submits.** The field offsets of all `_kern_Swap*` setters, from the
disassembled framework of 18.6.2 `22G100`, 26.0 `23A341` and 26.1 `23B85`, relative
to the swap at `+0x18` of the connection:

| Swap | Against the `0x560` one of 26.1 |
| --- | --- |
| `0x548` (26.0) | Every setter stores at the same offsets. 26.1 adds seven fields at `0x548`, which only `_kern_SwapSecureLayer` writes, and 26.0 has no such function. What a raised swap has there is the next field of the 26.0 connection, a pointer that `_kern_GetLayerDefaultSurface` stores at `+0x560`. QuartzCore calls that function (seen in 26.1; the 26.0 cache was not searched), so the kernel may read the pointer as the secure layer |
| `0x514` (18.6.2) | Same up to `0x35c`. Brightness, its limits, the EDR values and the user adjustment sit one byte lower, ambient light and contrast two, the blit rectangle and the last two flags eighteen |

So a raised 18.6.2 swap shows the right picture and gives the kernel misplaced
brightness and blit values. `cfw install` has done that since 18.6.2 was
supported, and it stays. The restore image never did, so there both pairs are
left out and the guest is made as before.

A cloudOS chosen by hand can give a pair without a known change: 26.0, 26.1, 26.2 or
18.6.2 on 26.3 and later (`0x588`), 26.3 and later on 26.1 or 26.2 (`0x560`), and any 26.x
on 27.2 (`0x6e0`). Their window was black before as well. The check is exact, not
a minimum: the handler in the 26.4 beta kernel compares `w2` with `0x588`, takes
`b.ne`, logs "CLCDTransaction size mismatch" and returns `0xE00002BC`, and the
method table holds `0x588` for the same method. These machines are still made as
before, so the patch is *left out* there instead of ending the run.

**Left out.** The fourth outcome besides applied, not needed and missed
(`FirmwarePatchLeftOut`). It is a miss: it prints the MISSED line, counts in the
summary and is written to `Missed` in the plan and the receipt. It does not end the
run. Only a finder that matched and read every fact may report it, and it has to
name them. A finder that did not match throws, as before.

**In the restore image.** The conversion changes one page of one cache file. The
code signature's slot for that page is written again, and the trust cache of the
image is generated afterwards from the finished files, so it lists the new hash of
that file. On a copy of the cache of `24S320` with the kernel of cloudOS 27.2: 161
bytes of `dyld_shared_cache_arm64e.03` change, a second run changes nothing, and the
undo record restores the original byte for byte.

**Not run on a guest yet:** the conversion on Apple TV, HomePod, Apple Vision Pro
and Apple Watch, and in the restore image of `minimal`. For these the sizes, the
exact check and the changed bytes were read, not the picture.

**Finding it again.** Resolve `_kern_SwapEnd` and read the `mov w3, #size` of the
selector 5 call. In the kernelcache, find the one `cmp w2, #0x400...0xfff ; b.ne` in
`com.apple.iokit.IOMobileGraphicsFamily`. If they differ, list the immediate
offsets each `_kern_Swap*` and `_IOMobileFramebufferSwap*` function uses in both
releases and compare them in order; new fields show up as a change of the distance.

## SPTM's secondary CPU tunable stops a multi-vCPU cloudOS 18 guest (2026-11-12)

A cloudOS 18 guest with more than one vCPU stops the whole virtual machine on
macOS 27.2.1 (26B131, Virtualization.framework 308.2.7): "The virtual machine
stopped unexpectedly", once the kernel starts its second CPU. It happens in
the DFU restore and in a normal boot, with 2, 4 and 8 vCPUs; one vCPU boots.
Issue #901 is the same stop in the temporary cloudOS restore `fw prepare` runs
for the GPU driver, which has used one vCPU since.

### Cause

`com.apple.Virtualization.VirtualMachine` traps (`EXC_BREAKPOINT`, `brk 1`) on
a `com.apple.virtualization.thread.cpu-N` thread, N > 0, after logging
"Unhandled exception code 0x%x". Read with lldb on that thread at the log call
(iPhone11,6 18.5 22F76 on cloudOS 18.5 22F76, two vCPUs):

| Register | Value | Meaning |
| --- | --- | --- |
| exit syndrome | `0x82000007` | EC `0x20`, instruction abort from a lower EL, translation fault |
| guest PC | `0x200` | the synchronous exception vector of a `VBAR_EL1` of 0 |
| `VBAR_EL1` | `0` | not set yet |
| `SCTLR_EL1` | `0x30800180` | MMU off |
| `ELR_EL1` | `0x749b7494` | the instruction that faulted first |
| `ESR_EL1` | `0x97c48010` | EC `0x25`, data abort at the same EL, synchronous external abort, 64-bit read into `x4` |
| `FAR_EL1` | `0x218` | |
| `x2`, `x3`, `x6` | `0`, `0x218`, `0x610f0000` | base, offset, `MIDR_EL1` |

`ELR_EL1` is `0xfffffff027083494` in `sptm.vresearch1.release` (page offset
`0x3494`, and `x1` is in its `__DATA`), in the path a CPU other than the boot
CPU enters at reset:

```
fffffff027083414  mrs  x15, MPIDR_EL1        ; find this CPU's data, x1
...
fffffff02708346c  mrs  x6, MIDR_EL1
fffffff027083470  and  x2, x6, #0xfff0       ; part number
fffffff027083474  cmp  x2, #0
fffffff027083478  b.eq 0xfffffff027083480    ; <- patched to nop
fffffff02708347c  b    0xfffffff0270834ac
fffffff027083480  ldr  x2, [x1, #0xc90]
fffffff027083484  movk x3, #0, lsl #48 ... movk x3, #0x218
fffffff027083494  ldr  x4, [x2, x3]          ; faults
fffffff027083498  and  x4, x4, #0xffffffffffffff
fffffff02708349c  mov  x5, #0xb2
fffffff0270834a0  lsl  x5, x5, #56
fffffff0270834a4  orr  x4, x4, x5
fffffff0270834a8  str  x4, [x2, x3]
fffffff0270834ac  adrp x20, ...              ; then msr VBAR_EL1, x0
```

Offset `0x218` with the top byte as the field is XNU's `CORE_THRTL_CFG2`
(`CORE_THRTL_CFG2_OFFSET`, `c1pptThrtlRate` at bit 56,
`pexpert/pexpert/arm64/apple_arm64_regs.h`): a core throttle tunable applied
through the CPU's implementation-defined register block. The SPTM build takes
the block for a `MIDR_EL1` part number of 0, which is what a
Virtualization.framework vCPU reports (`0x610f0000`), and the register base in
the CPU's data is 0 on a VM. No store with that displacement exists in the
image. The read of physical `0x218` gets an external abort, the CPU vectors
to `0x200` with no vector table, and Virtualization.framework has no handler
for the instruction abort that follows. The boot CPU never takes this path.

cloudOS 26.1's SPTM (23B78) reads `MIDR_EL1` once in its reset path, after it
has set `VBAR_EL1`, and has no such block.

### Patch

`sptm-boot-secondary_cpu_throttle_tunable` (`SPTMSecondaryCPUPatcher`), in the
boot chain set, gated to cloudOS 18 and boot-essential: the `b.eq` becomes a
`nop`, so every CPU takes the `b` that skips the tunable. `minimal` and
`watchos` select it, as they do iBEC's and LLB's patches. SPTM is a firmware
component of its own (`VPhoneFirmwareComponent.sptm`), delivered by the
restore; on any other cloudOS no SPTM component is built.

Reveal procedure, all on decoded operands in `__TEXT_EXEC,__text`:

1. `mrs <r>, MIDR_EL1`, then `and <t>, <r>, #0xfff0`, then `cmp <t>, #0`.
2. `b.eq` whose target is the instruction after the `b` that follows it.
3. Between that target and the `b`'s target, an `ldr` and a `str` through the
   same base and index registers.

Exactly one site must match; none means an SPTM without the tunable or one
patched before, and nothing is written.

Validation: `SPTMSecondaryCPUTests`, then an 18.x guest restored with the
patch and booted with more than one vCPU. Checked 2026-11-12 on macOS 27.2.1:
iPhone11,6 18.5 (22F76) on cloudOS 18.5, `minimal`, four vCPUs, restored and
booted to vphoned, all four vCPU threads running; before the patch the same
machine stopped with 2, 4 and 8. An SPTM rebuilt without its `PAYP` segment
properties (`kcrf`, `kcwf`, `kcxf` and their sizes) makes iBoot panic before it
starts the kernel, so `IM4PHandler` keeps them. Not known: whether a host before
macOS 27.2 stops the same way. cloudOS 18.5 (22F76) and 18.6 (22G86) each
match one site, 26.1 (23B85) and 26.4 (23E5207q) none; the other 18.x SPTMs
were not read.
