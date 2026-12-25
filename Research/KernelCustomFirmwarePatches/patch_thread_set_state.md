# JB-23b `patchThreadSetStateEntitlementFlag`

## Scope

Opt-in Frida Stalker patch. Emitted only when firmware patching uses `--frida`
(`KernelJBPatcher.applyFrida`). Baseline JB/EXP firmware is byte-identical when
off (26.4 emits 83 kernel-jb records without `--frida`, 85 with).

## Problem

Frida Stalker follows an existing thread by rewriting its core CPU registers via
the `thread_set_state` MIG routine, which lands in `thread_set_state_from_user()`.
That path passes:

```c
// osfmk/kern/thread_act.c
thread_set_state_from_user(...)
    -> thread_set_state_internal(..., TSSF_TRANSLATE_TO_USER | TSSF_CHECK_ENTITLEMENT);  // 0x1 | 0x200 = 0x201
```

`thread_set_state_internal()` (with `thread_set_state_allowed()` inlined) then, on
any flags carrying `TSSF_CHECK_ENTITLEMENT`, requires the caller task to hold
`com.apple.private.thread-set-state`. Frida's target does not, so the kernel
raises `GUARD_TYPE_MACH_PORT / THREAD_SET_STATE` and terminates it.

## Approach — clear the flag, don't NOP the check

Instead of NOPing an entitlement-failure branch inside `thread_set_state_allowed()`,
clear `TSSF_CHECK_ENTITLEMENT` (bit 9, 0x200) in the flags the *user setters* pass:

```asm
mov  w6, #0x201        // before  (TSSF_TRANSLATE_TO_USER | TSSF_CHECK_ENTITLEMENT)
mov  w6, #0x1          // after   (TSSF_TRANSLATE_TO_USER only)
```

`w6` is the 7th argument to `thread_set_state_internal` (`flags`) by the AArch64
calling convention. Clearing bit 9:

- `TSSF_TRANSLATE_TO_USER` (0x1) is preserved, so user-pointer translation on the
  `from_user` path is unchanged.
- Both entitlement-gated branches in `thread_set_state_allowed()` (the
  core-register and fatal-PAC-debug clauses, each `flags & TSSF_CHECK_ENTITLEMENT`)
  fall through to "allowed" — the function's first test is `tbnz w6, #9`, which is
  now not taken, so a non-mach-exception thread returns allowed immediately.
- The `TH_IN_MACH_EXCEPTION` guard (independent of this flag) stays enforced.

This is narrower and more source-faithful than editing the check: it disables the
entitlement requirement only for user-initiated `thread_set_state`, at the exact
call sites that request it.

## Reveal Procedure

1. `findString("com.apple.private.thread-set-state")`.
2. `findStringRefs` → all ADRP+ADD xrefs; group by `findFunctionStart`. Require
   they resolve to a single function — `thread_set_state_internal` (the entitlement
   checks are inlined there). Recover `[fnStart, fnEnd)` via `findFuncEnd`.
3. Scan code for direct `b`/`bl` whose target lands in `[fnStart - 0x10, fnEnd)`
   (the internal function's entry, allowing a small landing-pad lead-in).
4. For each such call, scan back up to 8 instructions for `mov w6, #0x201`
   (`w6` = flags; abandon if `w6` is otherwise written first).
5. Patch each such setter to `mov w6, #0x1` via `ARM64Encoder.encodeMovzW`,
   Capstone-verifying the re-encode decodes to `mov/movz w6, #1`.

No file offsets, VAs, register numbers, or preassembled bytes are hardcoded.
Kernels without the shape are skipped without changing bytes (fail-open no-op),
and the patch only runs under `--frida`.

## Static Validation — 26.4

Kernel: `ipsws/c0ecdb4b…/kernelcache.research.vphone600`, UUID
`BCD06230-CCBE-8E48-50FF-D9C166D83CD5`.

`patch-component --component kernel-cfw --frida` emits exactly two
`kernelcache_frida.thread_set_state_entitlement_flag` records:

```text
0x01D95720: mov w6, #0x201 -> mov w6, #0x1
0x01D9594C: mov w6, #0x201 -> mov w6, #0x1
```

(VA `0xfffffe0008d99720` / `0xfffffe0008d9994c` — the `thread_set_state_from_user`
setter and the inlined `act_set_state_from_user` setter, both feeding the same
`thread_set_state_internal` at `0xfffffe0008d5c170`.) Without `--frida`, zero such
records are emitted.

## Notes

- The 26.4 research kernel has no `tss_should_crash` early-out in the compiled
  `thread_set_state_allowed()` (it goes straight to `tbnz w6, #9`), so the
  DEVELOPMENT boot-arg bypass is not available — a code patch is required.
- Companion: Frida Stalker's repeated `VM_PROT_COPY` overwrite also needs the
  `vm_map_delete` immutable-code fix — JB-25c
  (`patch_vm_map_delete_immutable_code.md`), applied together under `--frida`.

## Validation — cloudOS 27.2 (xnu-13432)

Kernel: `kernelcache.research.vresearch101` from the 27.2 cloudOS (24B115);
the VM boots the research-board *mix*, where the same two sites land at
`0x1DFBB64` / `0x1DFBD90`. The patch is shape-based, so both forms match.

**The patch still applies and is still correct.** `thread_set_state_allowed`
is unchanged from 26.4 — same inlined sequence, same `[thread,#0xb8]` /
`[task,#0x310]` / `+0x58` offsets, same PAC diversifiers `0x8280` / `0x5ab6`,
same `tbnz wFlags,#9` entitlement gate and `tbz w8,#0x1f`
`TH_IN_MACH_EXCEPTION` fallthrough. Only register allocation differs.

`movz w6,#0x201` occurs exactly twice in the image (0x201 is not an encodable
logical immediate, so there is no `orr` form). All eleven callers of
`thread_set_state_internal` were checked: the other nine pass 0, 1,
`w21 ∈ {0x1c1, 1}`, or `orr w6,w8,#1` with `w8 ∈ {0x804,0x4,0xc0c,0x1c}` from
the exception-delivery path — none carries bit 9. Both patched sites are real
MIG server routines (one auth-signed pointer each at `0x739528` / `0x739568`,
same table, diversity `0x3a83`); the second rejects `current_thread()`, i.e.
`act_set_state`.

### Runtime A/B — `fridalab272`, frida 17.28.1

iOS 27.2 (24B119) / cloudOS 27.2, `jb`, roothide, preset `standard` + the five
Frida patches. Target `nfcd` pid 63, `Stalker.follow()` on an existing
non-agent thread (tid 259), identical script and pid both ways; the only
difference is the two instructions, reverted in place in `hv-fw/kernelcache.img4`.

| kernel | result |
| --- | --- |
| `mov w6,#0x1` (patched) | `followed`, blocks compiled, **target alive** |
| `mov w6,#0x201` (reverted) | **target killed** — session drops at `Stalker.follow` |

Interceptor-only attach, `Stalker.follow()` on the agent's own thread, and six
rounds of follow/unfollow/`garbageCollect` re-instrumentation all pass with the
patch on. Attach also works without `txm-exp-precheck_admission`, so the
ad-hoc agent dylib does not need the legacy force-admit path.

### New in 27.2: a MACF gate ahead of the entitlement check

27.2 adds a block at the top of `thread_set_state_internal` that 26.4 does not
have, entered only when `TSSF_TRANSLATE_TO_USER` (bit 0) is set — the bit this
patch deliberately preserves:

```asm
tbz  w6, #0, skip          ; only the from_user path
bl   <0x24FF314>           ; MACF policy walk, mpc_ops slot 47 (+0x178)
cbz  w0, skip
mov  w0, #8                ; KERN_NO_ACCESS
```

The callee walks `mac_policy_list`, reading `mpc_ops+0x178`, and returns 0 when
no policy implements it. Slot 47 **is new in 27.2**: scanning both kernels for
the dispatch idiom (`ldr xA,[xB,#0x20]` / `ldr xC,[xA,#imm]` / `cbz xC`) finds
842 sites over 251 distinct slots in 26.4 and 848 over 258 in 27.2; slot 47 has
**0** sites in 26.4 and **2** in 27.2 (`0x24FF400`, `0x24FF534`). It arrived
with slots 44, 49, 55-58, 60, 61, 159, 199 and 1450.

Every policy registered in the 27.2 kernelcache was enumerated via the five GOT
slots holding `mac_policy_register` (`0x24DC244`) and the `x0` of each call site:

| Policy | `mpc_ops` | `ops[47]` |
|---|---|---|
| AKSAnalytics | `0x86A438` | NULL |
| AppleImage4 | `0x8CD268` | NULL |
| AMFI | `0x910B80` | NULL |
| EndpointSecurity | `0x993518` | `0x11EEAF0` |
| Sandbox | `0xAFF940` | NULL |

AMFI builds its ops table at runtime in `0xEC278C`, installing 24 hooks; `+0x178`
is not among them and the static slot is zero. EndpointSecurity is the only
implementer, and its hook cannot deny: `mov w0, #0` at `0x11EEBD0` is the sole
value-setting instruction and `retab` at `0x11EEBE8` the sole return, with every
path converging there. It posts an ES event and returns "no objection". The gate
therefore returns 0 unconditionally, matching the runtime A/B above.

The entitlement-flag patch does not reach this gate: it sits ahead of the whole
chain and answers on its own. A policy that starts implementing slot 47 with a
deciding hook would block user `thread_set_state` regardless of that flag, which
is why this analysis is kept here. Nothing patches that gate today: it is not
worth a checkbox that changes nothing, and `cfw update-kernel` reflashes an
existing machine without a rebuild if that ever changes.

## The three optional clause patches (`patchThreadSetStateClauses`)

Added 2026-12-23 for Frida, all experimental, all declared in
`FirmwareKernelFridaPatchSet` and blocked by every shipped preset. They relax the
cases the entitlement flag alone (`kernel-exp-frida_thread_set_state_entitlement_flag`)
does not cover. Full rows: `Research/0_binary_patch_comparison.md`, JB-41..JB-43.

The permission chain they sit in, as 27.2 builds it:

```c
    if (flags & TSSF_TRANSLATE_TO_USER)                 // the cloudOS 27 MACF hook
        if (MACF_SET_STATE_CHECK(...) != 0) return KERN_NO_ACCESS;   // not patched
    if (!(flags & TSSF_CHECK_ENTITLEMENT) &&
        !(thread->options & TH_IN_MACH_EXCEPTION)) goto allowed;
    if (!(policy & IPC_SPACE_POLICY_DEFAULT))       goto allowed;
[1] clause C: cross-task AND target in a Mach exception  -> entitlement or deny
[2] clause D: audit token's pid != target's pid          -> violation report, deny
    clause E: GPR flavors, mask 0x242                    -> entitlement or deny
[3] clause F: debug flavors, mask 0xC010                 -> entitlement or deny
```

The fast-allow needs **both** tests to pass, which is why clearing
`TSSF_CHECK_ENTITLEMENT` is not enough on its own: a thread stopped in a Mach
exception still walks the whole chain.

| Record | Site | Effect | Gate |
|---|---|---|---|
| `…_tss_clause_exception` | `tbz w<options>,#31` | clause C off | all |
| `…_tss_clause_audit` | `cbz x<audit>` | clause D off, report included | where the clause can refuse: 26.6 and newer |
| `…_tss_clause_debug_flavors` | `cbz w0` before the `0xC010` mask | clause F off | all |

Three sites considered and dropped: the `tbz w<flags>,#0` that skips the MACF
call outright and the `cbz w0` that discards its verdict, neither of which
changes anything on a kernel measured so far; and the `tbnz w<flags>,#9` opening
the fast-allow, which allows everything at once — the entitlement patch plus the
exception and audit clauses reach the same state, and two routes to one state are
hard to explain in a patch editor.

`…_tss_clause_audit` is written only where clause D can refuse, which is read from
its code and not from a version. On 26.6 and newer it returns `KERN_NO_ACCESS` after
the `ipc_triage_policy_violation` call. On 26.4 beta to 26.5 that call falls through
to the next clause on every path, and 26.1 to 26.3 have no clause D: the in-exception
test leads directly to the `TSSF_CHECK_ENTITLEMENT` test. Both are reported as not
needed.

`…_tss_clause_debug_flavors` has an effect only while the entitlement patch is
off. With `TSSF_CHECK_ENTITLEMENT` cleared the fast-allow fires before clause F
is reached, so the two are alternatives rather than a pair.

Each is one conditional branch rewritten to the unconditional branch it already
points at, from `ARM64Encoder.encodeB`, Capstone round-tripped on mnemonic and
target. No anchor names a register: the flags and audit-token registers differ
between releases. Each site must resolve exactly once or it is skipped.

### Validation

Run against the decompressed research kernelcaches, asserting both the site and
the rewritten branch:

| | 27.2 `vresearch101` | 26.4 `vphone600` |
|---|---|---|
| `tss_clause_exception` | `0x1D2C824` `tbz w8,#0x1f` → `b 0x1D2C89C` | `0x1D58228` → `b 0x1D58288` |
| `tss_clause_audit` | `0x1D2C89C` `cbz x27` → `b 0x1D2C8E0` | `0x1D58288` `cbz x28` → `b 0x1D58340` |
| `tss_clause_debug_flavors` | `0x1D2C95C` `cbz w0` → `b 0x1D2C9A4` | `0x1D5839C` → `b 0x1D583D0` |

Three records on each kernel. The register differences between the two columns (`w20`/`w6`, `x27`/`x28`) are
why the anchors match on shape alone.

`KernelCustomFirmwarePatchThreadSetStateClausesTests` carries the same two
functions as instruction fixtures — the kernels' own bytes, with the
entitlement-string ADRP/ADD pairs re-encoded onto a string the fixture carries
and the `BL`s neutralised — and checks each shape is found once at these
offsets, and that a duplicated function or a missing string writes nothing.

### Runtime A/B — guest `tss272`, 2026-12-23

iOS 27.2 (24B119) on cloudOS 27.2 (24B115), `jb`, roothide, preset `standard`,
built from this branch and installed through Launchpad as `3.3.1-local.5a3d43a0`.
Each row is one `fw set-patches` + `cfw update-kernel` + boot; nothing else
changed between rows. In the mixed kernel the guest boots, the three sites land
at `0x1DBC824` / `0x1DBC89C` / `0x1DBC95C`, found by the same shape anchors.

| patches on | probe | result |
|---|---|---|
| none (`standard`) | `Stalker.follow()` on another thread | target **killed** |
| none (`standard`) | frida spawn + attach | `crash … while initializing suspended process` |
| entitlement flag | `Stalker.follow()` | `FOLLOW-OK`, target alive |
| entitlement flag | **unentitled** frida-server, spawn + attach | server **killed**: `EXC_GUARD` / `GUARD_TYPE_MACH_PORT`, `THREAD_SET_STATE on mach port 1` |
| + `tss_clause_exception` | same, unentitled frida-server | `SPAWN-OK` → `ATTACH-OK`, server alive |
| entitlement flag | exception handler in another task, `EXCEPTION_STATE_IDENTITY` | victim `SIGTRAP` — reply state not applied |
| + `tss_clause_exception` | same handler | victim `SIGTRAP` — refused one clause later |
| + `tss_clause_audit` | same handler | victim **survives**, exit 0 |
| neither, flag **off** | `thread.setHardwareBreakpoint()` | target **killed** |
| `tss_clause_debug_flavors`, flag off | same | `HWBP-OK`, target alive |

The handler probe is a two-process harness: the handler takes the victim's task
port, arms `EXCEPTION_STATE_IDENTITY | MACH_EXCEPTION_CODES` with
`ARM_THREAD_STATE64`, and on the `brk` replies with PC+4. The kernel applies that
reply with the handler's audit token, which names the handler's pid, not the
victim's — the clause `tss_clause_audit` drops. Build it `arm64`, not `arm64e`:
on `arm64e` `arm_thread_state64_set_pc_fptr` takes a `PAC_EXCEPTION` on a PC that
was signed in the other process.

Each row confirms the chain order this note describes: the exception clause
answers before the audit clause, and the audit clause before the flavor clauses.

### The Frida case for the exception clause

Corrected 2026-12-23 by the runtime A/B above: the premise below was wrong.

The claim was that `frida -f` meets this clause on every spawn and that the
entitlement-flag patch does not cover it. It was reached with a frida-server that
did **not** carry `com.apple.private.thread-set-state`. The frida-server in the
project's own `frida_<ver>_iphoneos-arm64.deb` does carry it — frida-core added
it in `71e20f4e`, "server: Add missing entitlement for iOS >= 17", 2023-07-12 —
and this guest honours it. Clause C's entitlement escape therefore passes, and
`frida -f` with a stock server needs only the entitlement-flag patch.

Measured, one variable at a time, on one kernel with `tss_clause_exception` off:
removing that single key from the server's entitlements, re-signing and changing
nothing else flips spawn from working to the `EXC_GUARD` kill above; a re-signed,
thinned server that *keeps* the key still works; and turning
`tss_clause_exception` on makes the stripped server work again. Re-sign with
`--apple-adhoc` — an ldid-shaped signature without the adhoc flag is `SIGKILL`ed
on this guest, which is a separate trap, not a clause refusal.

So the clause is real and this patch does drop it, but what it buys is
`thread_set_state` into a thread stopped in a Mach exception **from a caller that
does not hold that entitlement**. A stock frida-server is not such a caller, so
nobody running stock frida needs this patch.

The mechanism, as measured in frida-server 17.28.1 arm64e:

frida-server spawns the target suspended, then installs itself as the exception
handler **on the target's thread** — `thread_swap_exception_ports`, frida-server
17.28.1 arm64e `0x10005F388`, mask `0x442` (`EXC_MASK_BAD_ACCESS |
EXC_MASK_BREAKPOINT | EXC_MASK_CRASH`), behavior `EXCEPTION_DEFAULT`. It
breakpoints dyld, and when the breakpoint fires it handles the exception in its
own task and writes the stopped thread's registers: function `0x10005F7F0`, the
one carrying `frida_spawn_instance_handle_breakpoint`,
`frida_spawn_instance_unset_helpers` and `' at dyld!0x%zx'`, with the
`thread_set_state` calls at `0x100060438` and `0x100060AF4`, flavor 1 and count
70 (`ARM_UNIFIED_THREAD_STATE`).

That is `targ != cur` with `TH_IN_MACH_EXCEPTION` set on the target thread — the
two conditions clause C tests. It matters that the fast-allow needs **both**
`!(flags & TSSF_CHECK_ENTITLEMENT)` **and** `!(thread->options &
TH_IN_MACH_EXCEPTION)`: clearing the flag, which is all
`kernel-exp-frida_thread_set_state_entitlement_flag` does, leaves the second
test standing, so the chain is entered and clause C is evaluated anyway — it
then passes, for stock frida-server, only because of the entitlement.

frida-server imports `_thread_set_exception_ports` and
`_thread_swap_exception_ports` but not `_task_set_exception_ports`, so this is
always per-thread, on a thread of another task.

Behavior is `EXCEPTION_DEFAULT`, not one of the `_STATE` behaviors, so the kernel
neither carries thread state in the message nor applies state from the reply.
Frida therefore never reaches the audit-token clause, which the kernel evaluates
only on the exception-delivery path where it passes a real token.
`tss_clause_audit` is carried for handlers that do use an `EXCEPTION_STATE`
behavior, so that the set covers every clause able to refuse and a VM can be set
up for the tool in hand without hand-patching a kernelcache.

All three are guest-tested as of 2026-12-23; see the runtime A/B above.
