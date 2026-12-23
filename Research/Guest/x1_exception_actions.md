# Preserve X1 lowering when applications install crash reporters

## Failure and reproduction

An iOS 27.1 (24A94425) / cloudOS 26.4 (23E5207q) Duo guest can launch an app,
then lose the inherited `EXC_BAD_INSTRUCTION` action when the app registers its
own task exception ports. The launchd handler can no longer lower an X1
instruction encountered later in a standalone image.

Observed with Taobao 10.69.0 (59622514), after separately addressing a legacy
TXM remap failure and an Intents metadata assertion:

1. Launch the app on a host requiring X1 lowering.
2. Its crash reporter calls `task_set_exception_ports` for mask `0x106e`.
3. FramePacing later calls into the separately loaded
   `libMetalMetricsInterpose.dylib` (`arm64e.x1`).
4. `FPMTLMetricsInterposeGetDetachCode` or `FPMTLMetricsInterposeInit` executes
   `PACIBSPPC` (`0xdac1a7fe`) and the process terminates with `SIGILL`; the
   recorded terminating process is the app's own `exc handler`.

Lowering one function exposed the next unlowered function. Keeping the inherited
exception action instead let the existing X1 handler deal with the actual
instruction sites without adding a system-library offset or binary patch.

## Change and boundaries

SystemHook now interposes `task_set_exception_ports` using the same cached
inherited-action discovery as `VPhoneX1Spawn.c` already uses for spawn attributes.
For the current task, if an inherited action has the existing X1 shape
(`EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES`, flavor 0, a non-null port), remove
only `EXC_MASK_BAD_INSTRUCTION` from the application's registration. In the
observed case `0x106e` becomes `0x106a`. An otherwise empty request is a no-op.

Other exception bits, remote-task requests, port/behavior/flavor arguments and
underlying error results are forwarded unchanged. If discovery fails or finds
no compatible inherited action, the entire request is unchanged. Discovery
retains the send right for the lifetime of the process, as the existing spawn
path does. This adds no firmware patch declaration or preset.

The inherited-action shape is the existing spawn policy's heuristic, not a new
attestation of its receiver. `task_swap_exception_ports`, thread-level exception
registration and direct Mach messages are outside this change. On a matching
guest, genuine illegal instructions also continue through the inherited handler
and its original forwarding path, rather than the app's new crash reporter.
This is an explicit crash-reporting tradeoff of preserving guest compatibility.

## Validation

- `test-x1-task-exceptions` uses ASan/UBSan and mocks only the Mach boundary. It
  checks mixed and BAD_INSTRUCTION-only masks, unchanged non-X1 registrations,
  remote tasks, invalid empty requests, missing/query-failed inherited actions,
  incompatible behavior/flavor, send-right ownership, one-time discovery and
  propagation of registration errors.
- Existing `test-x1-lowering` and `test-mach-ports-compat` remain separate
  regression checks.
- The full `VPhone` Debug bundle build, signing and bundle admission pass with
  Xcode 27.1. This includes the arm64e guest SystemHook payload.
- An application-scoped equivalent on the above guest recorded both the
  inherited compatible action and the `0x106e` to `0x106a` registration. Two
  cold starts reached the homepage; fold/unfold rendered; backgrounding for
  16 seconds and restoring retained the same PID. Crash count did not grow.
  That runtime check used an app-local shim, not this complete SystemHook build.

The app-local check also needed a bounded executable-remap fallback on this
guest's old flashed TXM and removal of optional Siri parameter-combination
metadata to avoid Foundation's `_predicateSecurityAction`. Neither workaround
is part of this PR. In particular, this change alone does not establish that
the untouched application will start on every guest or that the Intents
assertion has a general fix. No application binaries, account credentials,
SINF data, models or raw private captures are included in the repository.

## The type of the port

Up to 3.3.2 launchdhook allocated an ordinary port for its action. iPhone19,4
with iOS 27.2 (`24B91020`) on cloudOS 27.2 (`24B115`) then stayed at the Apple
logo: calaccessd, dataaccessd and MessagesBlastDoorService died on the first
`PACIBSPPC` (`0xdac1a7fe`) of `main`, reported by their own `exc handler`. On
cloudOS 26.4 the same iOS started. The check of 2026-12-15 reached SpringBoard
on the same kernel with the same kind of port; what differed then is not known.

launchd never saw those exceptions. `exception_deliver` asks
`ipc_is_valid_exception_port` about the port of the action before it sends the
message. A task with the entitlement
`com.apple.security.hardened-process.containment.ipc` is contained, and for such
a task the kernel wants a port made with `MPO_EXCEPTION_PORT`. By the source of
XNU 12377.121.6 only ReportCrash's own service port, a debugged task and a
caller with the entitlement to set exception ports are exempt. There a violation
(`IPC_SEC_POLICY_RESTRICT_CONTAINED_EXCEPTION_PORT`) is only counted. In the
cloudOS 27.2 kernel the same rule is enforced: `exception_deliver` answers
`KERN_DENIED` and the exception goes to the host's port as a crash.

| cloudOS 27.2 `24B119` kernelcache mix (`27.2_24B119`) | VA |
| --- | --- |
| Port check, called by `exception_deliver` | `0xfffffe0008d62b2c` |
| Call in `exception_deliver` | `0xfffffe0008d615d4` |
| Rule table, entry 13, mode 3 (enforced) | `0xfffffe0007714208` |

`kernel-boot-x1_exception_port` bypasses the check when the action is
registered, not when an exception is delivered.

launchdhook now makes the port with `mach_port_construct` and
`MPO_EXCEPTION_PORT`. XNU has had this type with movable send rights since
12377.1.9, so children inherit the action as before. No kernel changes: an
existing machine gets the new launchdhook with the guest environment, and the
next start of the guest uses it.

In iOS 27.2 for iPhone19,4, 19 programs have the entitlement: calaccessd,
dataaccessd, ten BlastDoor and Airlock services, and seven of WebKit, among
them WebContent, GPU and Networking. Many of them also have
`containment.vm.cow-defeatured`; lowering their pages with `VM_PROT_COPY` still
works.

`test-x1-exception-port` checks the type of the port, the registration and the
cleanup after a failure. On fresh clones of one iPhone19,4 machine (iOS 27.2,
cloudOS 27.2) that differ only in launchdhook:

| | 3.3.2 | exception port |
| --- | --- | --- |
| Desktop | Apple logo after 5 minutes | 11 s after launch |
| Reports of calaccessd in 5 minutes | 17 | 0 |
| Reports of MessagesBlastDoorService in 5 minutes | 8 | 0 |
| Safari (with a web page), Calendar, Settings | none opens | all open |

## Programs that fork

launchd lowers an X1 program in the memory of the running program. A child made
with `fork()` cannot run such a program: it dies at its first instruction in the
program (`CODESIGNING`, "Invalid Page", "crashed on child side of fork
pre-exec"). `posix_spawn` is not affected, and the parent goes on.

- For the changed page the cause is known: the kernel copies the mapping without
  the right to run changed code, see
  [patch_fork_inherit_invalid_code.md](../KernelCustomFirmwarePatches/patch_fork_inherit_invalid_code.md).
- For the other pages of the same program it is only measured, on cloudOS 26.4 and
  27.2: the child is killed there too. On 27.2 the report shows `r--/rw-` for the
  pages beside the changed one. The cause is not known.
- A changed page of the shared cache is different: on cloudOS 26.4 the child lost
  only that page (the probe of the note above).

A test program with each function on a page of its own, on iPhone19,4 with iOS
27.2, gives the same on cloudOS 26.4 and 27.2:

| Child of `fork()` runs | Nothing lowered in the parent | One page lowered in the parent |
| --- | --- | --- |
| a page without X1 instructions | works | killed |
| an X1 page the parent never ran | works, lowered in the child | killed |
| the lowered page | | killed |
| only `execl` | | killed |

So one lowered page is enough to lose every later child, also one that would
only call `exec`.

diskarbitrationd does this. When Files opens for the first time after a start,
it forks five helpers and all five die, on `cbz w0` right after `fork()`
returns (`+0x5044` in iOS 27.2). This was seen on cloudOS 27.2. On 26.4 there was
no report in three starts, for a reason not known. Files itself opens as usual.

The program is now lowered on disk (`system-diskarbitrationd-cfw-arm64e_x1`), as
`fsck` and `mount` have been since the first X1 guests, so launchd has nothing to
lower in the program itself. In the libraries it uses it still may.

26 X1 programs of iOS 27.2 for iPhone19,4 import `fork` or `vfork`, vphone's three
backup copies included. Apart from `fsck`, `mount` and diskarbitrationd none has
been seen failing, and importing it does not mean that a program uses it:

- in `/System/Library/Filesystems`: `mount_tmpfs`, `msdos.util`, `mount_hfs`,
  `fsck_hfs`, `hfs.util`, `fsck_exfat`, `exfat.util`, `ntfs.util`, `fsck_apfs`
- in `/usr`: `hostapd`, `configd`, `restoreserviced`, `bootpd`, `debugserver`,
  `mobile_diagnostics_relay`, `pppd`
- XPC services: `CostModelSegmenter`, `CoreMLSegmenter`, `E5MLCompiler`,
  `com.apple.MobileSoftwareUpdate.CleanupPreparePathService`

If one of them leaves such a report, add it to
`FirmwareGuestSystemPatchSet.arm64eX1ForkingPrograms` and to the presets that
leave these patches off.
