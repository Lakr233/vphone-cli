# C23 `patch_hook_cred_label_update_execve`

Patch identifier: `kernel-boot-hook_cred_label`. It gives a set-uid or set-gid
file on a nosuid volume its ordinary effect at exec.

## Every value comes from the kernel (2026-12-25)

This part describes the present code. The notes of 2026-03-06 below it explain
the idea and the 26.1 kernel; their offsets, tools and file names are history.

### What was wrong

On the cloudOS 27.2 kernel the patch reported success and did nothing. Two
independent faults, which had to be corrected together:

1. **The wrong function.** `vnode_getattr` was "the nearest `BL` before the first
   string that contains `vnode_getattr`". The 27.2 kernel has a new and earlier
   one, `vm: shared_region: [%d(%s)] ... vnode_getattr(%p) failed`, and the call
   before it is a pointer hash for the log line. That function never returns
   zero, so the cave took every exec for a failed `vnode_getattr` and skipped
   the whole step.
2. **The wrong word.** `proc.p_flag` was written down as `+0x454`. It is `+0x444`
   on 27.2, where `+0x454` looks like the reference count. With only the first
   fault corrected, each set-uid exec would have changed that word.

### How each value is found

`KernelSetIDExecLayout.swift` reads the values, `KernelFunctionDataflow.swift`
answers where a register or stack slot in one function comes from. Each step
must have exactly one answer.

| Value | Where the kernel shows it |
|---|---|
| `exec_handle_sugid` | the one function that names the exact string `/dev/null` |
| `proc.p_flag` | the word in which it sets P_SUGID (`LDSET`, mask `0x100`) and clears it (`LDCLR`); both must be the same word of the same process |
| `vfs_context_current` | the function whose result that process is loaded from; it must return a field of the thread in `TPIDR_EL1` |
| `vnode_attr` mode, owner, group; `ucred` uid and first group | the compares that are reached only with bit 11 (VSUID) or bit 10 (VSGID) of the mode set |
| `mac_cred_label_update_execve` | called with the new credential by the block whose address is the only code address `exec_handle_sugid` takes |
| ops slot, `mpc_ops`, discriminator | the `BLRAA` in that function; x1 must be the new credential, x2 the process, x3 the vnode, and the slot of the Sandbox policy must be signed for this call |
| `vnode_getattr` | the call whose third argument is the result of `vfs_context_current`, in every function that names the exact string `vnode_getattr failed`; stubs and tail branches are followed |
| the request (`va_active`) | what `exec_check_permissions` writes before it calls the same function for the vnode and context of its `image_params`; it must read the mode at the same offset afterwards |
| `sizeof(struct vnode_attr)` | the distance of the two that exec allocates behind `image_params`; it must fit the cave's frame |

Two checks more: every other function that names a string with the word
`vnode_getattr` must call the function found, and where the kernel has the
symbols they must agree.

When a value is missing, ambiguous or contradicted, the patch writes nothing,
returns false and logs what is missing. All of it is resolved before the first
write, so there is never half a patch.

### What is still a constant

`P_SUGID` (`0x100`), VSUID and VSGID (bits 11 and 10) and the request bits for
owner, group and mode (7, 8 and 9, only used to check that the kernel's own
request has them) are numbers of the source, not of a build. The cave's frame of
`0x400` bytes is its own choice. The order `va_supported`, `va_active`,
`va_vaflags` at the start of `vnode_attr` is confirmed by the request itself.

### The cave

It is entered like the hook, saves x0 to x7, x29 and x30 in its frame, and
restores all of them before it branches to the original hook. Between that it
uses only registers a call may change. Three things differ from the first
version besides the offsets:

- `P_SUGID` is set with `LDSET`, the instruction the kernel uses for it. The old
  load, `ORR` and store could lose a flag another thread set in between.
- The result of `vnode_getattr` is tested as the 32-bit value it is.
- It starts with `BTI C`, because the hook is reached by an indirect call.

The request is the kernel's own (`0x20000120390`: owner, group and mode with the
size, file identifier and file system identifiers) and no longer `0x380`.

### Reveal and validation for a new kernel

1. `fw patch` logs the values with file offsets. A line with `[-]` names the step
   that found nothing: look at that function in the new kernel, and correct the
   step for all kernels. Do not add a case for one version.
2. The values so far, addresses unslid in the research kernels:

   | cloudOS | `vfs_context_current` | `vnode_getattr` | `p_flag` | ops entry |
   |---|---|---|---|---|
   | 26.1 | `0xfffffe0007b796dc` | `0xfffffe0007ccd1b4` | `0x454` | `0xfffffe0007a58518` |
   | 26.2 | `0xfffffe0007b80cdc` | `0xfffffe0007cd4d8c` | `0x454` | `0xfffffe0007a60ab8` |
   | 26.3 | `0xfffffe0007b84334` | `0xfffffe0007cd84f8` | `0x454` | `0xfffffe0007a66db0` |
   | 26.4 beta | `0xfffffe0008d7f39c` | `0xfffffe0008ee4394` | `0x454` | `0xfffffe0007a8b628` |
   | 26.4 | `0xfffffe0008ab5ffc` | `0xfffffe0008c19ce0` | `0x454` | `0xfffffe0007a0b900` |
   | 26.5 | `0xfffffe0008ab7178` | `0xfffffe0008c1c0d4` | `0x454` | `0xfffffe0007a0ba80` |
   | 26.6 | `0xfffffe0008abf758` | `0xfffffe0008c262d8` | `0x454` | `0xfffffe0007a0fa58` |
   | 26.7 | `0xfffffe0008abf884` | `0xfffffe0008c26d84` | `0x454` | `0xfffffe0007a0fa58` |
   | 27.2 | `0xfffffe0008d5499c` | `0xfffffe0008ecfb14` | `0x444` | `0xfffffe0007b039d0` |

   The same on all nine: slot 18, discriminator `0xEC79`, `ucred` `+0x18` and
   `+0x28`, `vnode_attr` `+0x44`, `+0x48` and `+0x4C`, size `0x1C8`.
3. `KernelHookCredLabelTests` runs the cave instruction by instruction against a
   synthetic kernel: set-uid, set-gid, both, neither, an error and no vnode. The
   other cases check that nothing is written when one thing is missing.
4. That proves the code and its place, not the effect. In a guest, with a file
   owned by root on the data volume: `chmod 4755` a program that prints `getuid()`
   and `geteuid()`, start it as mobile and expect `501 0`; without the bit,
   `501 501`. `issetugid()` has to be 1, and `seteuid(501)` followed by
   `seteuid(0)` has to work. Then start processes for some minutes: a wrong
   `p_flag` shows itself as a panic or as processes that never exit. Passed on
   iOS 27.3.1 (24C101) with the cloudOS 27.2 kernel, 2026-12-25.

## Scope

- Kernel analyzed: `kernelcache.research.vphone600`
- Concrete target image: `ipsws/PCC-CloudOS-26.1-23B85/kernelcache.research.vphone600`
- Analysis date: `2026-03-06`
- Method: IDA MCP + local `research/reference/xnu` + focused Python dry-run
- Trust policy: historical notes for this patch were treated as untrusted and re-derived from the live PCC 26.1 research kernel

## Executive Verdict (2026-03-06)

`patch_hook_cred_label_update_execve` should be implemented as a **faithful upstream C23 wrapper trampoline**, not as an early-return patch.

The correct PCC 26.1 target is the sandbox `mac_policy_ops[18]` entry for `mpo_cred_label_update_execve`. On this kernel that table entry points to the wrapper at `0xfffffe00093bdb64` (`sub_FFFFFE00093BDB64`), not directly to the internal helper at `0xfffffe00093bbbf4` (`sub_FFFFFE00093BBBF4`).

The rebuilt repo implementation now follows upstream C23 behavior:

- retarget `ops[18]` to a code cave,
- assemble the cave body via keystone `asm()` instead of hardcoded instruction words,
- fetch file metadata with `vnode_getattr(vp, &vap, vfs_context_current())`,
- if `VSUID`/`VSGID` are present, copy owner UID/GID into the pending new credential,
- set `proc->p_flag |= P_SUGID` when either field changes,
- then branch back to the original wrapper.

This means C23 is **not** a direct sandbox-disable patch. It is a compatibility trampoline that preserves exec-time setugid credential state before the normal sandbox wrapper continues.

## Verified Binary Facts

### 1. The live PCC 26.1 `ops[18]` entry points to the wrapper

Focused dry-run and local pointer decode on `kernelcache.research.vphone600` show:

- sandbox `mac_policy_conf` at file offset `0x00A54428`
- `mpc_ops` table at file offset `0x00A54488`
- `ops[18]` entry at file offset `0x00A54518`
- original raw chained pointer: `0x8010EC79023B9B64`
- decoded target file offset: `0x023B9B64`
- decoded target VA: `0xfffffe00093bdb64`

So on this kernel, `ops[18]` is the wrapper `sub_FFFFFE00093BDB64`.

### 2. The wrapper calls the internal helper

IDA MCP on the same PCC 26.1 research kernel shows:

- wrapper: `sub_FFFFFE00093BDB64`
- inner helper: `sub_FFFFFE00093BBBF4`
- call site inside wrapper: `0xfffffe00093be8d0`

So the runtime call chain is:

- sandbox policy table `ops[18]`
- wrapper `sub_FFFFFE00093BDB64`
- internal helper `sub_FFFFFE00093BBBF4`

### 3. Faithful upstream C23 branches back to the wrapper, not the helper

The rebuilt C23 cave uses the same high-level structure as upstream:

- save argument registers,
- call `vfs_context_current`,
- call `vnode_getattr`,
- update pending credential UID/GID from vnode owner when `VSUID`/`VSGID` are set,
- set `P_SUGID`,
- restore registers,
- branch back to the original wrapper entry.

For PCC 26.1, the resolved helper targets are:

- `vfs_context_current` body at file offset `0x00B756DC`
- `vnode_getattr` body at file offset `0x00CC91B4`
- branch-back target wrapper at file offset `0x023B9B64`

## XNU Cross-Reference

Open-source XNU confirms the field semantics used by the faithful C23 shellcode:

- `VSUID` / `VSGID` are defined in `research/reference/xnu/bsd/sys/vnode.h:807`
- `struct vnode_attr::{va_uid, va_gid, va_mode}` are defined in `research/reference/xnu/bsd/sys/vnode.h:690`
- `struct ucred::cr_uid` is defined in `research/reference/xnu/bsd/sys/ucred.h:155`
- `cr_gid` aliases `cr_groups[0]` in `research/reference/xnu/bsd/sys/ucred.h:211`
- `P_SUGID` is defined in `research/reference/xnu/bsd/sys/proc.h:177`
- exec-time MAC label update reaches this area through `kauth_proc_label_update_execve(...)` in `research/reference/xnu/bsd/kern/kern_credential.c:4367`
- exec path setugid handling is in `exec_handle_sugid(...)` in `research/reference/xnu/bsd/kern/kern_exec.c:6833`

## What C23 Does After Rebuild

### Facts

The rebuilt C23 now does exactly two writes in focused dry-run, and the cave body is keystone-generated rather than hand-written as raw instruction words:

1. retarget `ops[18]` from the original wrapper pointer to the code cave
2. emit a `0xB8`-byte cave implementing the setugid fixup trampoline

Focused dry-run output on `ipsws/PCC-CloudOS-26.1-23B85/kernelcache.research.vphone600`:

- `0x00A54518` — retarget `ops[18]` to faithful C23 cave
- `0x00AB1720` — faithful upstream C23 cave body

The patched chained-pointer qword becomes:

- new raw entry: `0x8010EC7900AB1720`

### Inference

C23’s role in the jailbreak patchset is best understood as a **boot-safety / semantic-preservation shim** around exec-time sandbox transition handling.

It does **not** directly remove the sandbox wrapper. Instead it ensures that setuid/setgid-derived credential state is already reflected in the pending exec credential before the original sandbox wrapper runs. That is consistent with the historical upstream choice to preserve exec-time credential semantics while other jailbreak patches relax deny decisions elsewhere.

## Validation Status

### Syntax validation

Passed:

- `python3 -m py_compile scripts/patchers/kernel_jb_patch_hook_cred_label.py scripts/patchers/kernel_jb.py`

### Focused dry-run validation

Passed in-memory only; no firmware image was written back.

Observed output:

- 2 patches emitted
- `ops[18]` correctly decoded and retargeted
- cave placed at `0x00AB1720`
- cave branches back to wrapper `0x023B9B64`
- cave encodes BL calls to `vfs_context_current` and `vnode_getattr`

## Repo Status After This Pass

- `scripts/patchers/kernel_jb_patch_hook_cred_label.py` now implements faithful upstream C23 semantics
- `scripts/patchers/kernel_jb.py` includes `patch_hook_cred_label_update_execve` in the active Group C schedule
- `Research/0_binary_patch_comparison.md` should describe C23 as a faithful wrapper trampoline, not as a mis-targeted early-return patch

## Practical Effect

After the rebuild, C23 should provide the following effect on the current PCC 26.1 research kernel:

- preserve exec-time `VSUID` / `VSGID` credential transfer,
- preserve `P_SUGID` marking,
- keep the original sandbox wrapper execution path alive,
- avoid the broader boot-risk of replacing the whole wrapper with an immediate success return.

That is the main reason this direction is safer than the old “return 0 from the hook path” interpretations.
