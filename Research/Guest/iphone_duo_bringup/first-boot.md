[iPhone Duo bring-up](../iphone_duo_bringup.md)

# First boot

## Kernel CSSC fallback (2026-10-25)

This branch starts from upstream main, without the static CSSC trampoline
experiment. On an independent Banana clone, the installed experimental image
panicked with PID 1 SIGILL at user PC 0x2bd6380e8, ESR 0x02000000. The kernel's
exception codes contained the copied instruction 0xdac1a7fe (PACIBSPPC), matching
/usr/lib/libSystem.B.dylib at image offset 0x10e8. CSSC allocation had aborted
the entire X1 cache operation, leaving PAuth/CPA conversion unapplied; the
installer nevertheless continued. The new route retains upstream PAuth/CPA
conversion and handles CSSC independently in the kernel.

Reveal procedure for `kernelcache.research.vphone600`, UUID
784F88D3-2AF5-3D4A-AB00-365607646E44:

1. Find the unique function referencing `Undefined kernel instruction: pc=%p
   instr=%x`. Identify it as XNU handle_uncategorized by decoded control flow,
   not a recovered symbol (the indexed research symbol JSON is absent).
2. Validate its copyin of four bytes from the saved PC and its EL0/EL1 gate.
   Hook only the user path before undefined-instruction triage. The observed
   handler file offset is 0x1e626ec; the hook is 0x1e62918.
3. Follow the handler's existing signed-state manipulation sequence to recover
   ml_check_signed_state (0x1caa37c), ml_sign_thread_state (0x1caa32c) and its
   interrupt disable/restore helpers. Validate register and saved-state ABI,
   PACGA bodies, and the original stack-canary checked epilogue. These names
   are source correlations; offsets are observations, never runtime constants.
4. Plan the complete fixed-size payload and one entry branch before writing.
   Restrict it to persistent __TEXT_EXEC; do not use boot-only reclaimed text.
   Unknown or ambiguous layouts abort the selected operation.

The fallback accepts only 64-bit user saved states with an uncategorized
exception and successful instruction copyin. It evaluates scalar ABS/CNT/CTZ
and signed/unsigned MIN/MAX register and immediate forms, preserving the
saved NZCV and all unrelated registers. W results zero-extend and register 31
is ZR. A successful operation verifies the old signed state, updates the
destination and PC, and re-signs with the new LR/X16/X17 when applicable.
There are no stack accesses while SPSel selects the interrupt stack. The
original canary check and epilogue remain in use. Unknown words preserve the
original instruction, registers, kernel flags and exception path.

Kernel emulation has per-execution exception overhead. Native CSSC execution
does not enter this fallback; PAuth/CPA retain the existing X1 conversion path.

### At the exception vector (2026-12-24)

That overhead is the kernel's whole way in and out: the saved state, the copyin
and two signatures of the thread state. On an M1 one `cnt` took 127 ns in an
`arm64e` program and 184 ns in one without pointer authentication. The Duo's
system libraries use `cnt` in inner loops. libcompression counts bits for every
block it unpacks, so `STExtractionService`, which unpacks the speech assets the
guest downloads by itself, spent nearly all of its time in this path.

`vphone-hv` now evaluates the same instructions in front of the kernel's
handler (`VPhoneHypervisor/vphone_hv_cssc.c`). When it loads the kernelcache it
finds the one vector table whose entries 8 to 11 branch to handlers that begin
with `stp x0, x1, [sp, #-16]!`, puts its code into a zeroed cave of the kernel's
text, and points entry 8 at it. The code takes only an undefined-instruction
exception of a program that is not single-stepped and one of the instructions
above. It works on the exception stack and returns over the VMM's own ERET
sequence. Everything else goes to the kernel's handler with the registers as the
vector left them, and the kernel's fallback stays in place behind it.

The instruction is read with `ldtr`. The page can lose its access flag between
the exception and that read, because the kernel clears the flag from any CPU to
see which pages are in use. The read then faults inside the kernel, which is a
panic. Entry 4 therefore checks first whether the fault came from this one
`ldtr`. If it did, it puts the first exception back and hands it to the kernel,
which reads the page in.

A program without pointer authentication runs on a vector table of the VMM, whose
entries turn pointer authentication on and go to the kernel's table. Most
programs of others are of this kind, and so is `STExtractionService`. A second
copy of the code lies directly behind that table and serves vector 8 there: it
evaluates the instruction and returns with neither register changed. For
everything else it puts `x0` and `x1` back and goes on to the entry as before.
If there is no room behind the table, or a saved state is from an older version,
these programs take the longer way over the kernel's table (95 ns).

| one `cnt`, M1 | kernel's fallback | at the vector |
| --- | ---: | ---: |
| `arm64e` program | 127 ns | 35 ns |
| `arm64` program | 184 ns | 35 ns |

The system libraries themselves are slower on the Duo than on an iPhone guest,
because reference counting, hashing and JSON use `umin`, `umax` and `ctz` all the
time. On one M1 with both guests at rest, before the second copy: JSON 18.0 ms
against 14.4 ms and a dictionary of strings 6.8 ms against 4.1 ms in an `arm64e`
program, 24.3 ms against 15.1 ms and 10.6 ms against 4.2 ms in an `arm64` one.

A fresh clone of a Duo unpacks downloaded assets and draws its widgets for the
first time. CPU use of the whole guest after the start, % of one core, and the
mean time to open four apps, in two runs of each version on one M1. 3.4.1 has the
other changes for that version as well:

| after | 3.4.0 | 3.4.1 | 3.4.0, opening | 3.4.1, opening |
| --- | ---: | ---: | ---: | ---: |
| 60 s | 398, 393 | 375, 333 | 4.1 s, 2.2 s | 2.6 s, 1.6 s |
| 150 s | 374, 279 | 235, 130 | 4.8 s, 2.1 s | 2.1 s, 1.5 s |
| 240 s | 374, 251 | 9, 8 | 3.9 s, 2.6 s | 1.4 s, 1.2 s |

`make test-cssc` runs the assembled code on the Mac and compares it with plain
C for every form, checks that all other exceptions and instructions are passed
on unchanged, and covers the page that goes away. In the guest 1.68 million
calls in each of six threads gave no wrong result. If a kernel's vectors look
different, nothing is changed and the log says `scalar CSSC stays with the
guest kernel`.

## Scope and inputs (2026-10-23)

This experiment attempts to boot the iPhone Duo userland on the existing
vphone600 virtual hardware. It registers one outer panel, not two displays or a hinge.
The inner panel, folding poses and physical Duo hardware are not emulated.

- Host: Apple Silicon, macOS 27.0.1 (26A434), without CSSC, CPA or PAuth_LR.
- Guest: `iPhone19,4`, board `v68ap`, iOS 27.1 (24A94425).
- IPSW: <https://updates.cdn-apple.com/2026FallFCS/3f41a447-d8a6-48ae-83ae-056a64f57fd4/iPhone19,4_27.1_24A94425_Restore.ipsw>.
- Size: 12,724,731,538 bytes.
- SHA-256, verified after download:
  `58fbfda85615e90221136d55288f64c9f41386510f8cd77feb8c9d20cc0a782e`.
- CloudOS: 26.4 beta (23E5207q), the existing recommended vphone600 image.
- Preset: `standard`; boot ROMs: the bundle's OpenAVB and OpenSEP.
- VM configuration: 8 CPUs, 8192 MiB RAM, 64 GiB disk, created without a template.
- Core Bundle: a local 2.12.0 build; installed and passed execution policy
  and host preflight.

## Evidence and initial implementation

The restore archive's `BuildManifest.plist` and `Restore.plist` both name
`iPhone19,4`, build 24A94425 and device class `v68ap`. Restore.plist records
CPID 33120 (`0x8160`), BDID 14 (`0x0e`), platform `t8160`.

The archive contains `Firmware/all_flash/DeviceTree.v68ap.im4p`. Its `/product`
records `app-macho-architecture = arm64e.x1`, `artwork-device-idiom = phone`,
`artwork-device-subtype = 2034`, `artwork-scale-factor = 3`, plus `display0`
and `display1` children. The former has display index 0, rotation 0 and scale
3; the latter has index 1, rotation 270 and scale 3. Those are source device
properties, not proof that both panels work in the VM.

The initial model entry uses the outer display's 1398 x 2034 pixels at 460
ppi and 3x, as published in [Apple's technical specifications](https://www.apple.com/iphone-duo/specs/).
The catalog adds only the released 27.1 IPSW, paired with the existing
recommended cloudOS. No new instruction patch or preset is introduced;
the current iOS 27 and ARM64E_X1 patches are exercised on this new userland.

`VPhoneCoreKitTests/GuestDeviceTests` and
`VPhoneCoreKitTests/FirmwareCatalogReportTests` passed: 26 tests total.
The complete `VPhone` Debug build passed. Its finished bundle and a ZIP
round-trip both passed strict, nested, all-architecture signature validation
before the local bundle was installed through Launchpad.

## Boot validation

**Result: does not boot to userspace on this host.** Firmware preparation,
boot-chain patching, DFU restore and CFW installation completed. Template
setup failed while waiting for vphoned because the guest panicked. A subsequent
windowed `vm start <name> --wait --timeout 300` reproduced it before any guest
agent connection or SpringBoard UI:

```text
initproc failed to start -- exit reason namespace 2 subcode 0x4 description: none
Panicked task ... pid 1: launchd
Kernel UUID: 784F88D3-2AF5-3D4A-AB00-365607646E44
```

Namespace 2/subcode 4 reports SIGILL. The saved user-space backtrace LR is not
a recovered fault PC or a verified unslid symbol address. Do not infer an
exact instruction from it without the image load address and fault state.
Runtime addresses and local machine identifiers are omitted from this record.
The VM was stopped after preserving the console log. Its disk,
firmware and installed guest environment remain available for investigation.

### Identified instruction compatibility gap

Host feature queries return zero for `hw.optional.arm.FEAT_CSSC`,
`hw.optional.arm.FEAT_CPA` and `hw.optional.arm.FEAT_PAuth_LR`.
The installed, already X1-lowered `/usr/lib/dyld` still contains scalar CSSC
instructions: for example `UMIN X8,X8,X1` at image offset `0x9570`, `UMAX`
at `0x8ba8`, and `CTZ W10,W21` at `0x1af04`. These are measured offsets in
the 24A94425 dyld, for investigation only, never patch-site constants.

`VPhoneArm64eX1Lowering` and the runtime X1 handler currently lower PAuth_LR
and CPA forms, not these CSSC operations. CSSC therefore is a confirmed
compatibility gap and a candidate explanation for the SIGILL, not yet a
proved fault-site attribution. The cache's early-boot closure and later
runtime code also need auditing before claiming 27.1 support. A safe fix
needs correct register width, operand aliasing, NZCV preservation and immediate
forms; replacing a min/max with an unconditional move is not equivalent.

### Other observed gaps

- Four optional VirtualAudio patches failed together because the old reveal
  expected a `retab` after the throw at `0x171cd0`:
  `system-virtualaudio-cfw-mute_set_throw`,
  `system-virtualaudio-cfw-speaker_protection_gate`,
  `system-virtualaudio-cfw-speaker_route_throws`, and
  `system-virtualaudio-cfw-volume_mode_precondition`.
- The shared-region preflight attempted the ordinary arm64e filename and
  skipped its check; later cache patching correctly found 79 X1 chunks and
  measured `sharedRegionSize = 0x17ce04000`, `maxSlide = 0x20000000`, then
  zeroed maxSlide. No cache-size overflow was reported by that later stage.
- Existing X1 lowering reported 2735 instructions in launchd, with zero
  unvisited candidates. This only counts the instruction forms it recognizes;
  it does not establish support for every instruction in the binary.

The registered model and catalog entry are experimental bring-up inputs,
not a claim of successful Duo support. No CSSC or audio patch was added by
this experiment. Supporting this firmware on hosts without CSSC requires
additional instruction compatibility work; emulating both displays and the
hinge is a separate gap. These results establish limitations of the current
implementation, not that supporting the device is technically impossible.

The original manifests and device tree were extracted by HTTP ranges with
the repository's `VPhoneRemoteZip`. Raw logs and scratch artifacts remain
local; host paths, per-machine identifiers and runtime addresses are not
included in this research record.

## Boot on a host with CSSC (2026-10-23)

**Result: boots to SpringBoard.** On a Mac17,9 (M5 Pro), macOS 27.0.1
(26A434), `hw.optional.arm.FEAT_CSSC` is 1; `FEAT_CPA`, `FEAT_CPA2` and
`FEAT_PAuth_LR` are 0. Scalar `UMIN`/`UMAX`/`CTZ` execute on the host. The
same IPSW, the same standard preset and a Core Bundle containing this
document's first commit (no CSSC lowering) completed every `vm create
--device iPhone19,4 --no-template` step, including template setup, which
waits for vphoned. The home screen rendered at 1398 x 2034. Its side dock and
status column on the right are the Duo's outer-display design, not a fault.
CSSC is therefore the blocker on hosts without it; PAuth_LR and CPA remain
covered by X1 lowering.

### On-demand X1 handling stalled the userland

That boot was barely usable: windows took seconds to draw, widgets stayed
blank, and FrontBoard killed extensions. 18 minutes after boot, launchd
(PID 1) had used 685 CPU-seconds. Crash reports showed `MercuryPosterExtension`
(43 reports), `WidgetRenderer_Default`, `DockFolderViewService` and others
ending in `scene-create watchdog transgression … 10.00 seconds`, many with a
pending `EXC_BAD_INSTRUCTION` whose code is the X1 word itself:
`0xdac1a7fe` (`PACIBSPPC`) in SwiftUI and `/usr/lib/usd/libusd_ms.dylib`,
`0x5520031f` (`RETABSPPC`) in `libusd_ms.dylib`.

The cause is the design of the X1 path, not a missing instruction form.
`dyld-boot-arm64e_x1_bootstrap` lowers only the 38 cache images needed
before launchd installs its exception service; every other image faults
into that service, which runs on one thread in PID 1, suspends the task,
makes a private copy of the page and lowers one instruction. A private copy
means each process re-faults every site it executes, so SwiftUI-heavy
extensions queue on launchd until the 10-second scene watchdog fires, and
the poster extension's restarts keep the queue full.

### Lowering the rest of the cache ahead of time

`dyld-cfw-arm64e_x1_cache` (guest system set, iOS 27, on in `standard`,
blocked in both tvOS presets; verb `vphone-cli cfw patch-arm64e-x1-cache`)
runs the bootstrap patch's planner over every X1 image outside the
bootstrap closure, writes through the undo-capturing chunk set and
re-attests every modified page. An image the planner cannot plan is left to
the on-demand handler and logged; none were on 24A94425.

| 24A94425 cache | Value |
| --- | --- |
| Images | 4,664 (4,508 with X1 code, 0 skipped) |
| Instruction rewrites | 24,606,083 in 212,573 page runs |
| Left to the on-demand handler (unvisited candidates) | 250,443 |
| Examples | UIKitCore 235,776; `libusd_ms.dylib` 353,431; SwiftUI 134,497; SwiftUICore 116,029 |

The installed guest receives 24,606,071 rewrites, 12 fewer: other dyld
patches already occupy those sites.

The planner needed changes to be affordable at this size; each was checked
by patching a stock copy of the cache and comparing all 81 cache files with
the previous version's output (and, for the bootstrap patch, with the bytes
HEAD wrote), and every comparison was identical:

| Change | Full pass on M5 Pro |
| --- | --- |
| Serial, page-decoding planner | about 26 min (dry run) |
| Parallel images, thread-local C locale (Capstone's `vsnprintf` serialized every thread on the global locale), one-word decodes instead of a 16-page cache that thrashed | 8.5 min |
| Decode cache keyed by instruction word; code ranges unpacked to `[UInt32]` once (a generic `loadLE` across PatchKit's resilient boundary cost a metadata lookup per word) | 200 s |
| Bitmap visited/scheduled sets, largest images first, PC-relative words cached once Capstone confirms a single address/page/no move at a second address, top-byte gates before mnemonic comparisons | 95 s |
| One decoder per worker reused across images; branch, literal and ADR/ADRP words keyed by family (offset field cleared, target computed from the encoding, the operand's aliased register/memory views rebuilt), each family trusted only after Capstone agrees at a second target; planning readers map each chunk once | 1,241 → 914 user CPU-s (wall time not comparable: load average 24–31) |
| Words outside the lowered and flow top bytes checked for decodability only (a word-keyed answer shared by all workers); data-in-code and dispatch tables as a bitmap instead of a scanned range list; replacement text through the word cache | 914 → 291 user CPU-s, 41 s wall at load 5–8 |

The planning core, `CustomFirmwareArm64eX1.planCode`, is shared with the
standalone-executable patches; its output is unchanged by these edits.

After `vm set-bundle … --update-environment` applied the patch to the
existing guest, launchd had used 14.8 CPU-seconds two minutes after boot,
no poster or widget-renderer watchdog kills recurred, and Settings drew its
first screen within seconds of launch. Standalone X1 binaries outside the
cache (app executables, plug-ins such as `VirtualAudio.plugin`, daemons)
still use the on-demand handler.

### Undo words instead of page runs (issue #789, 2026-11-03)

`cfw install` on a 16 GB M4 Mac mini stopped after `X1 bootstrap cache:
228314 instruction rewrites in 2875 page run(s)` for over an hour and the
host slowly froze. The lowering was not the problem; its undo log was. The
chunk set captured the original bytes of every page run it wrote, and the
verb merged them into `.vphone-dsc-undo.json` as base64. Measured on a stock
24A94425 cache with the 2.15.0 CLI (M5 Pro, 64 GB):

| Step | 2.15.0 | Words |
| --- | --- | --- |
| `patch-arm64e-x1-bootstrap-cache` | 3.6 s, 0.45 GB peak | 1.6–5.2 s, 0.20 GB |
| `patch-arm64e-x1-cache` | 99 s, **24.5 GB** peak | 48–68 s, **3.2 GB** |
| `patch-iomfb-force-kern` (the next verb, 10 sites) | 33 s, 19.6 GB | 0.03 s, 0.01 GB |
| Undo data on the guest | 4.4 GB JSON | 1.8 KB JSON + 298 MB words |
| `patch-dsc-revert` of all three | — | 12.5 s, 0.42 GB |

Every cache verb that recorded anything after the X1 step decoded and
re-encoded the whole 4.4 GB file, about 20 GB each.

The X1 lowering now records one (address, original word) pair per
instruction it changed, 12 bytes apiece, in `.vphone-dsc-undo.words` beside
the JSON log (`DyldSharedCacheUndoLog.words`), and writes its page runs with
`capturingOriginal: false`. The JSON format is unchanged, so an older CLI
reads every other patch's records and treats the X1 patches as having none.
Verbs that captured no words never open the words file. Two FileHandle reads
(`DyldSharedCacheChunkSet.read`, the re-attest page loop) now drain their
autoreleased buffers per read: without that, the remaining 9.3 GB peak was
3.3 GB of write-phase reads plus 3.4 GB of re-attest reads, all kept alive
until the process exited.

A guest installed by 2.15.0 or earlier still holds the page runs. `cfw
install` and `update-environment` run `cfw patch-dsc-undo-words` first,
which keeps from each X1 run only the words that differ from the cache now.
On the 2.15.0 log above that took 331 s with an 8.05 GB peak once (it still
has to decode the 4.4 GB JSON), and a second run is a 0.13 s no-op. It keeps
24,834,435 words: the 24,834,397 lowered instructions, the corecrypto HMAC
record (8 words), and 30 words of `iomfb_force_kern` that fall inside X1 page
runs. Reverting only the X1 patches while that one stays puts those 30 words
back to stock, exactly as reverting the page runs did.

Checks on the 24A94425 cache: the new CLI's bootstrap + whole-cache +
force-kern output is byte-identical to 2.15.0's in all 80 chunks; reverting
those three from words gives back the stock cryptex's 80 chunks
byte for byte, signatures included, and so does reverting them from the
converted 2.15.0 log. `DyldSharedCacheUndoWordsTests` covers the merge
rule, the file format and its damage checks, page-grouped restore over a
synthetic cache, refusal of an unmapped word, and the conversion.

### VirtualAudio on 27.1

The four VirtualAudio CFW patches failed on 24A94425 because every function
there starts with `PACIBSPPC` and returns with `RETABSPPC <label>`; the
reveal knew only `PACIBSP`/`RETAB`. The patcher now accepts both families
and requires a labelled return to name the function being walked. Capstone
reports that label as `#0`, so it is read from the decoded word's field.
All nine sites patch on 27.1 and the 26.6.2 and 27.0 sites are unchanged.
With them live, audiomxd crash-looped on this guest (a null read in
`VirtualAudio.plugin` reached from `SetPropertyData`): the device update
reads the DeviceStateManager singleton before deferred initialization
publishes it. Root-caused and fixed by
`system-virtualaudio-cfw-device_state_null_gate` (make the two gated
device-state updates wait for the DeviceStateManager singleton — on a
guest with no haptic hardware it is never constructed — instead of
dereferencing null; arm64e.x1 plugins only, earlier builds
byte-identical) — see
`Research/Guest/virtualaudio_speaker_route_throws.md` § "Layer 5" and
`Research/0_binary_patch_comparison.md`. Verified on this VM
(2026-10-24 morning, bundle `2.12.0-local.6a386de6`): both gate calls
redirected as designed, audiomxd holds one pid past five minutes — the
window the two earlier variants died in — with zero new crash reports
and the system-sound stream still routed on `PuffinOutput`.
