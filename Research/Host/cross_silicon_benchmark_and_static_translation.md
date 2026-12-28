# Cross-Silicon Performance Benchmarking, Rosetta 2-Style Static Translation, S/P/E QoS Scheduling, and VMM Tuning (Apple M3 / M4 / M5 / M6)

This note documents the native benchmark suite, Rosetta 2-style static binary translation & persistent AOT cache, topology-aware **S / P / E Core-Tier QoS Scheduler**, and `Hypervisor.framework` optimizations built and verified across **all four Apple Silicon generations — Apple M3 Ultra, Apple M4, Apple M5 Pro, and Apple M6** — all running with **System Integrity Protection fully enabled (`csrutil status: enabled`)** and **only** the public `com.apple.security.hypervisor` entitlement.

---

## 1. Benchmark Architecture (Why Native Instead of App Store Geekbench / 3DMark)

FairPlay-encrypted App Store IPAs (`Geekbench 6`, `3DMark`) require UIKit, SpringBoard, and an Apple ID App Store session; they cannot run on headless CloudOS / restore ramdisk firmwares, non-UIKit device combinations, or cross-OS kernel boot matrices. To cover **both** full interactive iOS/iPadOS guests and every CloudOS/firmware/device/host-silicon combination with **zero Python** and **zero external runtime dependencies**, we built a two-tier native benchmark stack:

1. **Host VMM Microbenchmark & Matrix Harness (`vphone-bench`, `VPhoneHypervisor/vphone_hv_bench.m`)**:
   - `--micro`: Dynamically queries `hw.nperflevels` / `hw.perflevel<i>.name` (`Super` `S`, `Performance` `P`, `Efficiency` `E`), runs a live full-chip concurrent **S / P / E clock & QoS separation probe** plus 1-thread peak turbo probe, and measures bare `Hypervisor.framework` `HVC #0` round-trip latency, `hv_vm_protect` Stage-2 page-permission switching latency, `ARM64E_X1` static translation throughput, `GFNI` SIMD emulation rate, `Shadow TTBR0` PTE synchronization throughput, and host Metal 3D PBR (`1488×2266`) + FP32 Compute GFLOPS on a dedicated `QOS_CLASS_USER_INTERACTIVE` worker after a 20 ms DVFS ramp.
   - `--matrix <dir>`: Runs every firmware combination directory (`fw-*`) plus stress profiles (`cold --no-aot-cache`, `warm AOT cache`, `smp=4`, `ram=4096 smp=2`, `smp=4 sepos-preboot`) with structured `--bench-json` VMM telemetry and outputs Markdown + JSON reports.
2. **In-Guest Geekbench 6 + 3DMark Native Suite (`VPhoneDaemon/Native/vphoned_benchmark.{h,m}`)**:
   - Exposed via `vphoned` JSON-RPC (`benchmark.run`, `benchmark.capabilities`) and `vphone-cli vm benchmark [<name>] [--profile quick|standard] [--json]`, plus a standalone iOS `arm64` CLI build (`-DVPHONE_GUEST_BENCH_MAIN`).
   - Clears any inherited `PRIO_DARWIN_BG` daemon clamp, runs Single-Core + Memory + Metal GPU + Storage on a dedicated `QOS_CLASS_USER_INTERACTIVE` pthread after a 25 ms DVFS promotion warmup, and runs Multi-Core on a dedicated `DISPATCH_QUEUE_CONCURRENT` `QOS_CLASS_USER_INTERACTIVE` queue preceded by an all-vCPU 20 ms WFI wakeup ramp.
   - **CPU (Single-Core & Multi-Core)**: AES-128-CTR (`CommonCrypto`), SHA-256 (`CommonCrypto`), LZ hash-chain compression, QuickSort, ARM64 NEON 4×4 SGEMM, Radix-2 FFT, Ray-Sphere intersection, 64 MiB STREAM bandwidth, and 16 MiB pointer-chase latency.
   - **GPU (`ParavirtualizedGraphics` Metal, runtime `dlopen` with graceful headless skip)**: `1488×2266` offscreen 3D PBR rasterization (FPS, frame time, Gtexels/s, Mtris/s), FP32 FMA compute shader (GFLOPS), and `MTLBlitCommandEncoder` buffer copy bandwidth (GiB/s).
   - **Storage (VirtIO-blk + APFS)**: `F_NOCACHE` sequential read/write throughput (MiB/s) and 4 KiB random read IOPS / average latency (µs).

---

## 2. Performance, Static Translation, Shadow MMU, and QoS Optimizations

### 2.1 Dual-Mode `SCXTNUM_EL1` Hardware Scratchpad (`vphone_hv_vcpu.c`, `vphone_hv_boot.c`, `vphone_hv_trap.c`)

Startup probing (`probe_scxtnum1()`) installs a temporary `VBAR_EL1` UNDEF guard and verifies 64-bit `SCXTNUM_EL1` persistence across two guest exits. Apple Silicon generations expose distinct usable scratchpad registers under `Hypervisor.framework`:

| Host Silicon | Core Topology (`hw.perflevel*`) | `DBGBVR4/5` | `AMAIR_EL1` | `MDCCINT_EL1` | `SCXTNUM_EL0` | `SCXTNUM_EL1` | Active `SCXTNUM_EL1` Hardware Backing |
| --- | --- | :---: | :---: | :---: | :---: | :---: | --- |
| **Apple M3 Ultra** | `28c (20P+8E)` | 1 | 1 | 1 | 0 | 0 | Unavailable (graceful trap fallback) |
| **Apple M4** | `10c (4P+6E)` | 1 | 1 | 1 | 1 | **1** | **`guest_ttbr0_el1`** — rewrites `MRS TTBR0_EL1` → `MRS SCXTNUM_EL1` (**`ttbr0_rd = 0`**, -100%) |
| **Apple M5 Pro** | `18c (6S+12P)` | 1 | 1 | 1 | 1 | **1** | **`guest_ttbr0_el1`** — rewrites `MRS TTBR0_EL1` → `MRS SCXTNUM_EL1` (**`ttbr0_rd = 0`**, -100%) |
| **Apple M6** | `12c (2S+4P+6E)` | 1 | **0** | 1 | 1 | **1** | **`SPRR_PERM_EL1`** — restores zero-trap `MRS SPRR_PERM_EL1` where `AMAIR_EL1` is blocked (**`-37.6k` to `-40.4k s3_hvc`/boot**, -34% to -36%) |

Snapshot format was bumped (`VPHONE_SNAP_VERSION = 8`, `VPHONE_SNAP_HW_SCXTNUM1 = 1 << 6`) and `aot_current_hw_mask()` includes `SCXTNUM_EL1` so AOT caches (`VPHONE_AOT_ABI_VER`, now 5) and snapshots never cross-contaminate across silicon generations.

Version 9 also saves `SMCR_EL1` and `TPIDR2_EL0` of every vCPU. Without `SMCR_EL1` a restored guest runs with `EZT0 = 0` and its kernel panics on the next ZT0 access (`SME exception from kernel`, `esr=0x76000004`, issue #1183). Older snapshots do not hold these values, so they are refused at load and have to be saved again.

Version 10 moves the fast-state slots of 2.9 from 32 to 64 bytes. The stubs that index them are part of the saved guest memory, so a snapshot from an older build is refused too.

Version 11 also saves `AFSR1_EL1` (`VPHONE_SNAP_HW_AFSR1 = 1 << 7`). With `hv_gic_create()` active, `AFSR0_EL1` reads as zero and `MDCCINT_EL1` traps, so `ASPSR_GL1` took `AMAIR_EL1` from `SPRR_PERM_EL1` on M3 to M5, `SPRR_PERM_EL1` then took `SCXTNUM_EL1` from `TTBR0_EL1` on M4 and M5, and M6 had no register for it at all. `AFSR1_EL1` keeps 25 bits (`0x01ffffff`) across exits on M3 to M6; it now holds `ASPSR_GL1` and `GXF_STATUS`, which gives the other registers back as in the table above. Its stubs are part of the saved guest memory as well, so older snapshots are refused (#1309).

Version 12 has the layout of version 11. Its guest memory can hold the stub for `SPRR_PERM_EL1` of 2.12, which an older build must not run, so older builds refuse it. A snapshot of version 11 still loads: it has no such stub, and its writes go on to exit.

### 2.2 Multi-ISA Shadow Static Binary Translator (`vphone_hv_xlat.{h,c}`, `vphone_hv_shadow.c`)

Modeled after Rosetta 2's page-level AOT lowering, the EL0 code-copy shadow pool was expanded from 256 pages (4 MiB) to **2048 pages (32 MiB)** backed by lazy 4 MiB Stage-2 chunks (`hv_vm_map` on demand), with 128-byte-unrolled NEON 16 KiB hashing/deduplication:
- **`ARM64E_X1` PAuth_LR & Checked Pointer Arithmetic Lowering (`vphone_shadow_copy_x1_code`)**: Rewrites paired/standalone `PACIBSP`/`AUTIBSP`/`RETABSPPC`/`XPAC` and X1 sequences in a copied 16 KiB page on first fault and remaps only that page R-X in the shadow page table.
- **Apple `GFNI` SIMD Emulation (`vphone_xlat_emulate_gfni`)**: Direct architectural decoder/emulator for `GF2P8AFFINEQB` / `GF2P8MULB` wired into `HVC #0x5058`.

### 2.3 Rosetta 2-Style Persistent Content-Addressed AOT Firmware Cache (`vphone_hv_boot.c`)

On every cold boot, `vphone-hv` unwraps IMG4/IM4P containers, LZFSE/LZSS-decompresses SPTM, TXM, kernelcache, devicetree, trustcache, and ramdisk, and statically scans/rewrites tens of thousands of kernel/SPTM/TXM instructions into hardware-scratchpad or HVC sequences.

We added a content-addressed persistent AOT cache (`VPAOT001`) under `~/Library/Caches/com.vphone.hypervisor/`:
- **Cache Key**: `SHA-256` over all raw compressed firmware inputs + `aot_current_hw_mask()` + `dram_base` + `dt_slot` + `rd_slot`.
- **Layout**: `<key>.aot` (metadata + translated entrypoints & hook tables), `<key>.mut` (mutable DT/boot-args overlay), and 7 content-addressed `<sha256>.seg` translated image segments shared across firmwares sharing identical SPTM/TXM/kernelcache images (e.g., `fw-ipados-27.0.1-on-c27.2` automatically hits the segments written by `fw-ios-27.0.1-on-c27.2`).
- **Fast Stat-Fingerprint Index (`<stat_hash>.idx`)**: On warm boots, `vphone-hv` hashes `(file_size, mtime_ns, hw_mask, dram_base, dt_slot, rd_slot)` into a `<stat_hash>.idx` lookup file pointing to the `<key>.aot` entry, skipping SHA-256 hashing over ~45 MiB of compressed firmware files (falling back to full content SHA-256 on miss). This cuts warm `fw_load` on live iPadOS 27.0.1 from `98.34 ms → 36.39 ms` (**2.70×**) on M5 Pro and `111.34 ms → 36.03 ms` (**3.09×**) on M3 Ultra.
- **Bypass**: `--no-aot-cache` forces a cold translation pass for A/B benchmarking.

### 2.4 Per-vCPU `DBGWVR2` Write Elision & Line-Buffered UART Fast Path (`vphone_hv_vcpu.c`, `vphone_hv_mmio.c`)

- **Write Elision**: `vphone_hv_update_dbgbvr0()` caches `hw_dbgwvr2` per vCPU and skips redundant `hv_vcpu_set_sys_reg(HV_SYS_REG_DBGWVR2_EL1, ...)` calls when unchanged.
- **UART Batching**: Both HVC and PL011 MMIO console outputs buffer up to 512 bytes per line before flushing, cutting host `write(2)` syscalls during verbose XNU boot.

### 2.5 Zero-`mmap` Coalesced Scatter-Gather VirtIO-blk DMA (`vphone_hv_pci.c`, `vphone_hv_pci_blk.c`)

Replaced per-descriptor host `mmap`/`munmap` bounce paths with a persistent `MAP_SHARED` view (`bus->ram_shared`) of guest DRAM and coalesced contiguous guest physical descriptors into single `preadv(2)` / `pwritev(2)` scatter-gather syscalls (verified race-free under ASan and TSan via `make test-blkio`).

### 2.6 Topology-Aware S / P / E Core-Tier QoS Scheduler (`vphone_hv_qos.{h,c}`, `vphone_hv_vcpu.c`, `vphone_hv_pci_*.c`, `vphone_hv_sep*.c`)

Previously, `apply_vcpu_qos()` was a no-op when `VPHONE_HV_VCPU_QOS` was unset, and every `pthread_create(..., NULL, ...)` in `vphone-hv` inherited `QOS_CLASS_DEFAULT` / `LEGACY` (`0x15` under headless/SSH/daemon sessions). Empirical 1-cycle ADD-chain frequency probing proved that unpromoted pthreads start on **Efficiency (`E`) cores** across M3 Ultra (`2.53 GHz` vs `4.04 GHz` P-core), M4 (`2.59 GHz` vs `4.43 GHz` P-core), and M6 (`2.60 GHz` vs `4.77 GHz` S-core), causing up to **2.2× HVC regression** and **4–5× Single-Core inversions**.

`vphone_hv_qos.{h,c}` (default `auto` mode, still overridable via `VPHONE_HV_VCPU_QOS=off|inherit|background|utility|default|user_initiated|user_interactive|auto`) clears any inherited `PRIO_DARWIN_BG` process clamp, queries `hw.nperflevels` / `hw.perflevel<i>.{name,physicalcpu}`, and maps every VMM thread to its exact Apple Silicon cluster:

| VMM Thread Class | Assigned Darwin QoS | M3 Ultra (`20P+8E`) | M4 (`4P+6E`) | M5 Pro (`6S+12P`) | M6 (`2S+4P+6E`) |
| --- | --- | --- | --- | --- | --- |
| **Tier-0 AP vCPUs** (`cpu0 .. tier0-1`) | `QOS_CLASS_USER_INTERACTIVE` (`rel = 0`) | `cpu0..19` → **P** | `cpu0..3` → **P** | `cpu0..5` → **S** | `cpu0..1` → **S** |
| **Tier-1 AP vCPUs** (`S`-present `P` cluster) | `QOS_CLASS_USER_INTERACTIVE` (`rel = -8`) | — | — | `cpu6..17` → **P** *(bursts to idle S)* | `cpu2..5` → **P** *(bursts to idle S)* |
| **Spillover AP vCPUs** (`cpu_id >= S+P`) | `QOS_CLASS_USER_INITIATED` (`rel = -8`) | `cpu20+` → **E-spill** | `cpu4..7` → **E-spill** *(bursts to idle P)* | — | `cpu6..7` → **E-spill** *(bursts to idle S/P)* |
| **Fast I/O Workers** (`blk`, `blkio`, `vsock`, `net`, `fs`, `usb`) | `QOS_CLASS_USER_INTERACTIVE` (`rel = -4`) | P / free cluster | P / free cluster | S / P cluster | S / P cluster |
| **Auxiliary / Polling Workers** (`SEP vCPU`, `SEP evt`, `watchdog`, `pl011 stdin`, `GDB`) | `QOS_CLASS_UTILITY` (`rel = 0`) | **E** cluster | **E** cluster | Secondary **P** | **E** cluster |

### 2.7 Bijective 64-Bit Effective SPRR Permission Key (`vphone_hv.h`, `vphone_hv_shadow.c`, `vphone_hv_mmu.c`, `vphone_hv_trap.c`, `vphone_hv_vcpu.c`)

XNU toggles `SPRR_PERM_EL1` nibble 2 (`0x2020a52a302abaf5` ↔ `0x2020a52a302abbf5`) hundreds of thousands of times per boot, even though both encodings decode identically (`EL1 RO, NX`) in `decode_sprr_perm_bits()`. Previously, `vphone_shadow` keyed variants and `root_cache` lookups on the raw `(sprr_el0, sprr_el1)` pair, duplicating shadow page tables and triggering redundant TLB invalidations.

`vphone_shadow_eff_perm_key(sprr_el0, sprr_el1)` packs each of the 16 SPRR indices into its canonical 4-bit decoded Stage-1 permission code (`0` = unmapped, `1..8` = the 8 distinct outputs of `decode_sprr_perm_bits`), eliminating redundant shadow page table variants and cutting `shadow.ptes` by **`-74%` to `-79%`** (`15.89M → 3.36M` on M5 Pro, `15.89M → 4.09M` on M3 Ultra; verified by `test_eff_perm_key_dedup` in `ShadowTLBITests.c`).

### 2.8 Topology-Aware Native macOS 27 `hv_vcpu_invalidate_tlb` & Cached HW Probe (`vphone_hv_vcpu.c`, `vphone_hv_mmu.c`)

On macOS 27+ (weak-linked via `__builtin_available(macOS 27.0, *)`, preserving `-mmacosx-version-min=15.2`), `vphone-hv` probes `hv_vcpu_invalidate_tlb` once per process (caching the hardware register probe across VM resets in `g_hw_probe_cache`) and replaces guest-injected `tlbi_stub` `HVC #0x5057` round-trips with direct host TLBI calls:
- **Single-die chips (`total_cpus <= 20`: M4 `10c`, M6 `12c`, M5 Pro `18c`)**: uses `hv_vcpu_invalidate_tlb` for **all** TLBI kinds, eliminating **`100%` of `tlbi_stub` exits** (`1.77M → 0` on M5 Pro).
- **Dual-die UltraFusion chips (`total_cpus > 20`: M3 Ultra `28c`)**: because `hv_vcpu_invalidate_tlb` only exposes inner-shareable (`IS`) broadcast opcodes (`HV_TLBI_OP_*IS`), sending cross-die UltraFusion broadcasts for core-local TLBIs regressed boot by `+3 s`; `vphone-hv` therefore restricts `hv_vcpu_invalidate_tlb` to broadcast ops (`tlbi_kind >= TLBI_VAA_IS`) on `>20`-core hosts while keeping core-local `TLBI_VA`/`TLBI_ASID`/`TLBI_ALL` on the local core.

### 2.9 Host-Maintained Per-vCPU Fast-State Caves & Guest-EL1 Inline Trampolines (`vphone_hv_boot.c`, `vphone_hv_vcpu.c`, `vphone_hv_trap.c`)

Hardware probing confirmed that non-context debug registers (`DBGBVR0..3`, `DBGWVR0..3`) sign-extend bit 47 and cannot store arbitrary 64-bit registers. Instead, `vphone-hv` reserves a host-maintained per-vCPU fast-state table (`vphone_hv_fast_vcpu_t[VPHONE_MAX_AP_CPUS]`, 64 bytes a slot: `cur_sprr0`, `normal_sprr0`, `guest_ttbr0`, `s3_c15_c3_0`, `cur_sprr1`) in `kc_rx` and `sptm_rx` trailing zero caves (synced on init, snapshot restore, `sync_hw_sprr`, `GENTER`/`GEXIT`, `TTBR0_EL1` write, and `S3_6_c15_c3_0` write) and emits flag-preserving Guest-EL1 inline stubs (`MPIDR_EL1 & 0x3f` indexed):
- **All silicon (M3–M6)**: eliminates **`100%` of `MRS S3_6_c15_c3_0` traps** (`1.03M → 0` on M5 Pro, `988k → 0` on M3 Ultra).
- **M3 Ultra (`scxtnum0=0, scxtnum1=0`)**: eliminates **`100%` of `MRS TTBR0_EL1` traps (`528.7k → 0`)**, **`96.2%` of EL1 `MRS S3_6_c15_c1_5` traps (`3.02M → 115.8k`)**, and replaces `HVC #0x5058` at `el0_ec0_hook_va` with a 38-instruction Guest-EL1 inline trampoline (`AT S1E0R` + `PAR_EL1` + `LDTR` match `0xd53ef1a0` → write `normal_sprr0` from `kc_fast_state[cpu_id]` → `BL ml_sign_state; B el0_ec0_ret`), eliminating **`97.1%` of M3 Ultra's EL0 `SPRR_PERM_EL0` exits (`17.82M → 515.9k`)** with zero panics across all 34 compatible OS 18–27 firmwares.
- **The `LDTR` of that trampoline needs a guard (Macs without `SCXTNUM_EL0`: M1 and M3 Ultra are known, M2 was not checked).** The guest kernel clears the access flag of a page on any CPU and at any time to see whether it is in use, so the page can go between `AT S1E0R` and `LDTR`. The kernel has no recovery for this address and panics: `Kernel data abort`, `esr 0x9600000b`, `far` = `x9` = the program's pc in the shared cache, `x10` = `0x180000000`, `x11` = a successful `PAR_EL1`. Seen once on 2026-12-24 with 3.4.0, an iPad with iPadOS 27.0.1 on an M1; the code is the same from 3.2.0 to 3.4.1. `vphone_hv_read_guard_install()` puts eleven words behind the trampoline and points vector 0 (the kernel on a thread's stack) at them: a fault of this one instruction continues at `slow_hvc`, everything else goes to the kernel's handler. If the vectors are not laid out as expected, the trampoline is left out and each read exits to the VMM. When the VMM finds the program's page gone too, it returns to the program at the same pc, so that the kernel reads the page in, instead of ending it with an illegal instruction.
  Proof in a guest (iOS 26.5, M1): with an `LDTR` changed to fault every time, the build without the guard panics during the start with the same picture, and the one with the guard starts and completes 24 of 24 cold app launches. Remove `~/Library/Caches/com.vphone.hypervisor` between such builds: they share the ABI version, and the cached text of the first would serve all of them.
- **M1 and M2 (`hv_gic` without `AFSR0_EL1` or `MDCCINT_EL1`)**: `AMAIR_EL1` backs `ASPSR_GL1` (`vphone_hv_amair_backs_aspsr()`), so `MRS`/`MSR ASPSR_GL1` no longer exit. `SPRR_PERM_EL1` loses that register and is read from `cur_sprr1` instead, by `kc_rx` stubs and the `sptm_rx` leaf getter. On M1 this was read back from a warm snapshot, whose `host_hw_regs` was `0x09` (`dbg45:1,amair:1,afsr0:0,mdccint:0`, #1204).
- **`MSR S3_6_c15_c3_0` in SPTM, all silicon**: the leaf setter (`BTI C; MSR S3_6_c15_c3_0, X0; RET`) compares `X0` with the slot over all 64 bits, returns when it is unchanged, and executes the original `HVC` only when it differs. It keeps `X0` and `NZCV` and uses no guest watchpoint register.
- **Small caves**: when an image's trailing zero cave cannot hold every stub, the stub count is halved until it fits, with a `[VMM] WARN:` line. Sites without a stub keep trapping.

Before the last three, one heavy app launch on an M2 host took about 7.8M `ASPSR_GL1`, 6.1M `SPRR_PERM_EL1` and 465k `S3_6_c15_c3_0` exits. Counts after them have not been measured yet.

### 2.10 Time-Bounded 20 µs Post-I/O VirtIO-blk Poll (`vphone_hv_pci_blk.c`, `vphone_hv_qos.c`)

Promoted `VPHONE_HV_QOS_ROLE_IO_FAST` to `QOS_CLASS_USER_INTERACTIVE` (`rel = -4`) and replaced the 256-iteration (~60 ns) worker spin in `blk_worker_main` with a time-bounded **20 µs** poll immediately following a serviced I/O batch (`hot_poll = true`), sleeping at `0%` CPU in `pthread_cond_wait` whenever idle. This lifted encrypted APFS 4 KiB random read throughput by **`+48.9%` on M5 Pro (`3,572 → 5,318 IOPS`)** and **`+45.8%` on M3 Ultra (`4,075 → 5,942 IOPS`)**.

### 2.11 Register Accesses of an SPTM Call (`vphone_hv_trap.c`)

A call into SPTM costs two exits, `GENTER` and `GEXIT`. In each the VMM exchanges the registers of the guest's kernel for those of SPTM. Calls into `Hypervisor.framework` in one such pair that changes nothing (`make test-guarded-calls` checks these numbers; the VMM reads the `PC` once more in each exit, and `X0` to `X3` when the call changes page tables):

| Registers that work | Before: reads / writes | After: reads / writes |
| --- | ---: | ---: |
| M1, M2 (`AMAIR_EL1` holds `ASPSR_GL1`) | 13 / 20 | 14 / 14 |
| the same with `SCXTNUM_EL0` | 13 / 22 | 16 / 14 |
| M3 | 13 / 19 | 14 / 14 |
| M4, M5 | 13 / 21 | 16 / 14 |
| M6 | 13 / 21 | 16 / 14 |

- **`ELR`, `SPSR`, `ESR` and `FAR_EL1` at `GEXIT`: four writes gone.** While SPTM runs, the vCPU's registers always equal the saved copy `el1_saved[2..5]` when the guest goes on. SPTM cannot reach the registers: its accesses are rewritten to HVCs, and a write now changes the copy and the register. TXM runs at EL0. An exception inside GXF overwrites the registers, but it goes to a slot of `VBAR_GL1`, and the HVC there puts them back before SPTM's handler runs. Before SPTM has set `VBAR_GL1` there are no such slots, so `GEXIT` still writes the registers then. A snapshot saved inside GXF by an older build can hold a write that is only in the copy; loading a snapshot brings the registers up to date.
- **`SCXTNUM_EL0` at `GENTER` and `GEXIT`: compared, and written only if it differs.** It cannot be left out at `GENTER`. EL0 does not run inside GXF, but it ran before, and it can write this register without an exit. SPTM saves what it reads in `SPRR_PERM_EL0` when it starts TXM and writes it back afterwards, which would turn a value that a program chose into the guest's `SPRR_PERM_EL0`.
- **`CONTEXTIDR_EL1` (`ESR_GL1`) at `GENTER`: compared, and written only if it differs.** Nearly every call has the same syndrome.
- **`ASPSR_GL1` at `GENTER`: written only when bit 0 was clear**, where the register was just read. With `AFSR1_EL1` it has to be written, because the register is 0 outside GXF. `AFSR1_EL1` was already written only once in each direction.

No guest has run with this yet, and no time was measured: these are counts. On a vCPU that never ran, a read and a write cost the same on an M5 Pro (8 to 10 ns, median of 401 rounds of 2000 calls), so what the comparisons save depends on what a write costs after an exit.

### 2.12 SPRR Writes of an Address-Space Switch (`vphone_hv_boot.c`, `vphone_hv_trap.c`)

When SPTM changes the address space it calls two small functions, one after the other, without looking at the registers first. Each sets a register to a constant (`BTI C; MOVZ/MOVK X8; MSR; RET`), and each write was an exit: `SPRR_PERM_EL0` (`S3_6_c15_c1_5`) to `0x2010002030100000`, and `SPRR_PERM_EL1` (`S3_6_c15_c1_6`) to `0x2020a52a302abae6`. The functions are found by what they do, and their stubs use only `X16` and `X17`, which are free at any function boundary. Both functions were found in the SPTM of cloudOS 26.4 and 27.2, and the stubs had room there.

**`SPRR_PERM_EL0`, all silicon.** The stub returns when the VMM would change nothing: the value equals the current one (`cur_sprr0`), the one outside GXF (`normal_sprr0`) and, where `SCXTNUM_EL0` stands for the register, what is in it now. The last one is needed because EL0 can write `SCXTNUM_EL0` without an exit. Otherwise it executes the original `HVC`.

**`SPRR_PERM_EL1`, where a register stands for it.** A comparison does not help: `GEXIT` puts the kernel's value back, so SPTM's constant is new after every `GENTER`. Inside GXF the value is SPTM's own and has no effect on page permissions, which come from the shadow tables, so the stub writes the register and returns.

| Silicon | What stands for `SPRR_PERM_EL1` | Setter |
| --- | --- | --- |
| M1, M2 | the slot `cur_sprr1` | exits as before |
| M3, M4, M5 | `AMAIR_EL1` | no exit inside GXF |
| M6 | `SCXTNUM_EL1` | no exit inside GXF |

- The start-up probe uses either register only when a write by EL1 is read back by EL1 and by the VMM, also after an exit.
- On these Macs nothing reads `cur_sprr1`: getters are rewritten to the register, and stubs that load the slot are not made. The slot may therefore be behind.
- On M1 and M2 the kernel and SPTM read the slot. It lies in the text segment of SPTM (`__TEXT_EXEC`, read and execute only), so a stub cannot store to it.
- The VMM no longer trusts `hw_sprr1` for a guest that comes from GXF. `GEXIT` reads the register and writes the kernel's value if it differs. A write by SPTM that exits does the same, and a read that exits takes the value from the register. The other handlers that run inside GXF (`TTBR0_EL1`, `SPRR_PERM_EL0`) leave `SPRR_PERM_EL1` alone.
- Outside GXF (`AFSR1_EL1` bit 0 clear, while the machine starts) the write exits, because it then changes the kernel's value. The constant `0x201020303c1000c0`, which SPTM sets for the kernel, never gets a stub.
- An interrupt between the instructions of a stub changes nothing: SPTM keeps its pointer to per-CPU data across the two functions, so it cannot go on on another CPU, and `GEXIT` drops SPTM's `SPRR_PERM_EL1` in either case.

The read at `GEXIT` costs every call one read on M3 to M6, which makes 15 (M3) or 17 (M4 to M6) reads in the table of 2.11. An exit takes about 650 ns (section 3), so the stub pays for itself when more than about one call in 60 changes the address space. `sptm_calls.ops` of `--bench-json` gives that share: operation 13 is `sptm_switch_root`.

`make test-guarded-calls` runs the functions and the stubs instruction by instruction with fake registers, on nine combinations of registers and in random order with other writes, interrupts and TXM. **No guest has run with this yet**, so neither the number of exits saved nor any time is known.

---

## 3. Host Microbenchmarks & S / P / E Clock Separation (`vphone-bench --micro`) Across M3 Ultra / M4 / M5 Pro / M6

All four hosts verified with **Full SIP enabled** and `com.apple.security.hypervisor` only, running with `vphone_hv_qos` active (`auto`). Core tiers reflect exact kernel `sysctl hw.nperflevels` / `hw.perflevel*.name` (`S` = Super, `P` = Performance, `E` = Efficiency).

| Microbenchmark Metric | Apple M3 Ultra (`28c 20P+8E`, 96 GiB, macOS 27.3) | Apple M4 (`10c 4P+6E`, 16 GiB, macOS 27.2.1) | Apple M5 Pro (`18c 6S+12P`, 64 GiB, macOS 27.3) | Apple M6 (`12c 2S+4P+6E`, 32 GiB, macOS 27.2.1) |
| --- | ---: | ---: | ---: | ---: |
| Active QoS Topology | `auto(P:20,E:8)` | `auto(P:4,E:6)` | `auto(S:6,P:12)` | `auto(S:2,P:4,E:6)` |
| 1-Thread Peak (`S`/`P`) Clock | `4.04 GHz` *(was `2.53` E-core)* | `4.43 GHz` | `4.48 GHz` | **`4.77 GHz`** |
| All-Core Concurrent Tier Clocks | `P(20)=3.57` / `E(8)=2.74 GHz` | `P(4)=3.94` / `E(6)=2.96 GHz` | `S(6)=4.14` / `P(12)=4.10 GHz` | `S(2)=4.29` / `P(4)=4.42` / `E(6)=3.26 GHz` |
| `HVC #0` Trap Latency | `667.6 ns` (`1.50 M/s`, **2.20×** vs E-core) | **`624.7 ns`** (`1.60 M/s`) | `677.3 ns` (`1.48 M/s`) | `636.0 ns` (`1.57 M/s`) |
| `hv_vm_protect` Latency | `164.3 ns/call` | **`145.9 ns/call`** | `168.0 ns/call` | `148.3 ns/call` |
| `ARM64E_X1` Static Xlat | `4.91 GiB/s` (`1,318.0 M insns/s`) | `5.41 GiB/s` (`1,451.7 M insns/s`) | `6.74 GiB/s` (`1,810.6 M insns/s`) | **`7.49 GiB/s`** (`2,010.0 M insns/s`) |
| `GFNI` SIMD Emulation | `109.82 M ops/s` (`9.1 ns/op`) | `117.85 M ops/s` (`8.5 ns/op`) | `112.27 M ops/s` (`8.9 ns/op`) | **`135.33 M ops/s`** (`7.4 ns/op`) |
| `Shadow TTBR0` Sync | `554.20 M PTEs/s` (VA `26.9 ns`) | `769.30 M PTEs/s` (VA `23.8 ns`) | `795.65 M PTEs/s` (VA `23.4 ns`) | **`931.44 M PTEs/s`** (VA `20.3 ns`) |
| Host Metal 3D PBR (`1488×2266`) | **`14,101.0 FPS`** (`0.07 ms`, `47.55 Gtex/s`) | `6,027.6 FPS` (`0.17 ms`, `20.32 Gtex/s`) | `7,775.4 FPS` (`0.13 ms`, `26.22 Gtex/s`) | `5,747.8 FPS` (`0.17 ms`, `19.38 Gtex/s`) |
| Host Metal FP32 Compute | **`32,348.1 GFLOPS`** | `7,498.4 GFLOPS` | `11,466.5 GFLOPS` | `10,044.4 GFLOPS` |

### 3.1 What the guest asks SPTM for

`--bench-json` counts SPTM calls by operation (`sptm_calls`). Headless restore ramdisks, 14 s, medians of 2 or 3 starts; the M4 had 2 vCPUs, the others 4.

| Host | cloudOS 27.2: calls that change no page table | cloudOS 26.4 |
| --- | ---: | ---: |
| Apple M3 Ultra | 70.0 % | 77.8 % |
| Apple M4 | 70.2 % | 78.0 % |
| Apple M5 Pro | 69.9 % | 77.8 % |
| Apple M6 | 70.0 % | 77.9 % |

About 99 % of these calls are operation 16: about 332,000 of 480,000 `GENTER`s on cloudOS 27.2, and 404,000 of 525,000 on 26.4. With its `GEXIT`, that one operation makes about half of all exits. A way to serve it inside the guest would still have to pick up what other vCPUs published and the TLB flushes that are owed, as every return does. A full iOS guest was not measured, and its mix may differ.

---

## 4. Per-Silicon × OS 18 / 26 / 27 Comprehensive Performance Improvement Matrix (`--smp 2 --headless`)

Direct apples-to-apples comparison on every silicon generation using the pre-optimization Step-1 baseline binary (`vphone-hv-base`) vs. post-optimization **Warm (AOT Cache Hit + S/P/E QoS `auto`)** across **OS 18 (`fw-18.7.2-vr101`)**, **OS 26 (`fw-26.4-vr101-rel`)**, and **OS 27 (`fw-27.2`)**.

| Host Silicon | OS Family (Representative) | `fw_load`: Base → Warm (Gain) | `launchd`: Base → Warm (Gain) | `first_frame`: Base → Warm (Delta) | `s3_hvc`: Base → Warm (Gain) | `ttbr0_rd`: Base → Warm (Gain) |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| **Apple M3 Ultra** (`28c 20P+8E`) | **OS 18** (`fw-18.7.2-vr101`) | `154.15 → 71.3 ms` (**-53.7% / 2.16×**) | `381.28 → 299.3 ms` (**-21.5% / 1.27×**) | `2,897.6 → 2,710.8 ms` (**-186.8 ms**) | `92,197 →` **`73,772` (-20.0%)** | `1,033 →` **`0` (-100%)** |
| **Apple M3 Ultra** (`28c 20P+8E`) | **OS 26** (`fw-26.4-vr101-rel`) | `160.31 → 85.6 ms` (**-46.6% / 1.87×**) | `408.04 → 335.1 ms` (**-17.9% / 1.22×**) | `3,306.1 → 3,059.2 ms` (**-246.9 ms**) | `105,187 →` **`83,056` (-21.0%)** | `1,577 →` **`0` (-100%)** |
| **Apple M3 Ultra** (`28c 20P+8E`) | **OS 27** (`fw-27.2`) | `226.27 → 91.8 ms` (**-59.4% / 2.46×**) | `477.79 → 342.1 ms` (**-28.4% / 1.40×**) | `3,228.3 → 2,857.8 ms` (**-370.5 ms**) | `93,624 →` **`74,294` (-20.6%)** | `3,254 →` **`0` (-100%)** |
| **Apple M4** (`10c 4P+6E`) | **OS 18** (`fw-18.7.2-vr101`) | `256.90 → 52.6 ms` (**-79.5% / 4.88×**) | `447.20 → 239.8 ms` (**-46.4% / 1.86×**) | `2,570.6 → 2,352.5 ms` (**-218.1 ms**) | `69,062 → 68,929` | `1,011 →` **`0` (-100%)** |
| **Apple M4** (`10c 4P+6E`) | **OS 26** (`fw-26.4-vr101-rel`) | `264.01 → 66.4 ms` (**-74.8% / 3.98×**) | `465.36 → 264.6 ms` (**-43.1% / 1.76×**) | `2,894.5 → 2,685.3 ms` (**-209.2 ms**) | `77,658 → 77,623` | `1,538 →` **`0` (-100%)** |
| **Apple M4** (`10c 4P+6E`) | **OS 27** (`fw-27.2`) | `295.13 → 67.4 ms` (**-77.2% / 4.38×**) | `501.62 → 274.6 ms` (**-45.3% / 1.83×**) | `2,736.1 → 2,493.1 ms` (**-243.0 ms**) | `69,626 → 69,795` | `2,975 →` **`0` (-100%)** |
| **Apple M5 Pro** (`18c 6S+12P`) | **OS 18** (`fw-18.7.2-vr101`) | `210.21 → 149.8 ms` (**-28.7% / 1.40×**) | `421.83 → 385.2 ms` (**-8.7% / 1.10×**) | `2,794.5 → 2,995.3 ms` | `69,136 → 69,575` | `1,017 →` **`0` (-100%)** |
| **Apple M5 Pro** (`18c 6S+12P`) | **OS 26** (`fw-26.4-vr101-rel`) | `233.62 → 143.0 ms` (**-38.8% / 1.63×**) | `469.78 → 420.1 ms` (**-10.6% / 1.12×**) | `3,455.5 → 3,666.6 ms` | `77,863 → 77,942` | `1,565 →` **`0` (-100%)** |
| **Apple M5 Pro** (`18c 6S+12P`) | **OS 27** (`fw-27.2`) | `285.55 → 98.2 ms` (**-65.6% / 2.91×**) | `463.27 → 315.9 ms` (**-31.8% / 1.47×**) | `2,992.3 → 2,839.4 ms` (**-152.9 ms**) | `70,276 → 69,812` | `3,061 →` **`0` (-100%)** |
| **Apple M6** (`12c 2S+4P+6E`) | **OS 18** (`fw-18.7.2-vr101`) | `142.73 → 65.9 ms` (**-53.8% / 2.17×**) | `325.43 → 236.3 ms` (**-27.4% / 1.38×**) | `2,361.3 → 2,289.8 ms` (**-71.5 ms**) | `106,730 →` **`69,125` (-35.2%)** | `1,151 → 1,133` (`SCXTNUM_EL1` → `SPRR1`) |
| **Apple M6** (`12c 2S+4P+6E`) | **OS 26** (`fw-26.4-vr101-rel`) | `140.81 → 98.6 ms` (**-30.0% / 1.43×**) | `343.70 → 301.9 ms` (**-12.2% / 1.14×**) | `2,639.6 → 2,625.6 ms` (**-14.0 ms**) | `117,938 →` **`77,569` (-34.2%)** | `1,366 → 1,480` (`SCXTNUM_EL1` → `SPRR1`) |
| **Apple M6** (`12c 2S+4P+6E`) | **OS 27** (`fw-27.2`) | `170.55 → 59.0 ms` (**-65.4% / 2.89×**) | `312.95 → 209.1 ms` (**-33.2% / 1.50×**) | `2,427.5 → 2,343.7 ms` (**-83.8 ms**) | `109,781 →` **`70,039` (-36.2%)** | `3,320 → 3,349` (`SCXTNUM_EL1` → `SPRR1`) |

### Summary of Architectural Gains by Silicon Generation

- **Apple M3 Ultra (`20P+8E`)**: Persistent AOT v2+`.idx` cache + S/P/E QoS (`auto(P:20,E:8)`) + per-vCPU fast-state caves + Guest-EL1 `el0_ec0` inline trampoline + UltraFusion-aware `IS`-only `host_tlbi` deliver **`1.87×–2.46×` faster matrix `fw_load`** (`3.09×` on live iPadOS: `111.34 → 36.03 ms`), **`100%` elimination of `MRS TTBR0_EL1` (`ttbr0_rd = 0`) across all 34/34 compatible OS 18–27 firmwares**, **`-20.0%` to `-21.0%` lower matrix `s3_hvc`** (`-65.7%` on full iPadOS 27.0.1 boot), **`-97.1%` fewer EL0 `SPRR_PERM_EL0` traps (`17.82M → 515.9k`)**, **`-63.5%` fewer total HVCs (`34.22M → 12.50M`)**, and **`2.20×` lower HVC latency** (`667.6 ns` on P-cores vs `1,468.9 ns` unscheduled E-core).
- **Apple M4 (`4P+6E`)**: Combines **`3.98×–4.88×` faster `fw_load` (`52.6 ms` on OS 18)**, **`1.76×–1.86×` faster `launchd`**, **100% elimination of `MRS TTBR0_EL1` traps (`ttbr0_rd = 0`)**, and **`5.11×` Single-Core recovery** (`826 → 4,219`).
- **Apple M5 Pro (`6S+12P`)**: Delivers **`2.70×` faster live `fw_load` (`98.34 → 36.39 ms`)**, **`-1,394 ms` faster `first_frame` (`5,408 → 4,014 ms`)**, **`100%` elimination of `MRS TTBR0_EL1`, `MRS S3_6_c15_c3_0`, and `tlbi_stub` exits (`0` each)**, **`-78.9%` fewer `shadow.ptes` (`15.89M → 3.36M`)**, **`+48.9%` 4K random read IOPS (`3,572 → 5,318 IOPS`)**, and **`4.46×` Single-Core / `4.39×` Multi-Core / `2.77×` GPU recovery**.
- **Apple M6 (`2S+4P+6E`)**: Delivers up to **`2.89×` faster `fw_load` (`59.0 ms` on OS 27)**, **`1.50×` faster `launchd` (`209.1 ms`, `182.1 ms` on `fw-ios-27.3-on-c27.2.1`)**, **100% elimination of `MRS SPRR_PERM_EL1` traps** (`-34.2%` to `-36.2%` total S3 traps), and **`4.88×` Single-Core / `1.62×` Multi-Core / `1.51×` GPU lift** (`SC 5,493`, `MC 18,584`, `GPU 33,176`).

---

## 5. Full 37-Case Cross-Device / CloudOS / iOS / iPadOS Matrix (M3 Ultra, M4, M5 Pro, M6)

All 37 combinations — CloudOS 18.1–27.2.1 (`vresearch101` & `vphone600`), hybrid iOS 18.6.2–27.3 on CloudOS 18.6–27.2.1, iPadOS 27.0.1 on CloudOS 27.2, and 5 stress configurations — were executed across **all four Apple Silicon hosts** (and re-verified across all 37 cases on M6 after enabling `auto(S:2,P:4,E:6)` QoS).

- **Compatible Pass Rate**: **34 / 34 on M3 Ultra**, **34 / 34 on M4**, **34 / 34 on M5 Pro**, **34 / 34 on M6** → **136 / 136 compatible matrix runs PASS (100%)**.
- **Expected Cross-Major Incompatible Fixtures (3 / 37)**: `fw-ios-27.0-on-c26.4`, `fw-ios-27.0.1-on-c26.4`, and `fw-ios-27.1-on-c27.2` intentionally test incompatible SPTM/kernel pairings and panic identically across all four hosts.

| Combination | M3 Ultra `fw_load` / `launchd` (ms, AOT) | M4 `fw_load` / `launchd` (ms, `t0r`) | M5 Pro `fw_load` / `launchd` (ms, `t0r`) | M6 `fw_load` / `launchd` (ms, `s3`, `auto` QoS) | Status |
| --- | ---: | ---: | ---: | ---: | :---: |
| `fw-18.1-vr101` | 67.23 / 262.55 (HIT) | 221.71 / 402.10 (**0**) | 285.52 / 607.10 (**0**) | 115.6 / 276.0 (55,567) | PASS |
| `fw-18.6-vr101` | 77.97 / 285.10 (HIT) | 221.16 / 409.09 (**0**) | 194.12 / 423.77 (**0**) | 95.5 / 263.4 (69,068) | PASS |
| `fw-18.7.2-vr101` | 75.8 / 302.9 (HIT) | **52.6 / 239.8** (**0**) | 149.8 / 385.2 (**0**) | 65.9 / 236.3 (69,125) | PASS |
| `fw-18.7.2-vr101-rel` | 116.17 / 357.74 (HIT) | 155.26 / 352.92 (**0**) | 224.03 / 446.61 (**0**) | 77.5 / 247.0 (69,207) | PASS |
| `fw-26.1-vphone` | 94.77 / 320.00 (HIT) | 261.83 / 461.48 (**0**) | 250.26 / 484.33 (**0**) | 110.9 / 226.2 (78,623) | PASS |
| `fw-26.1-vr101` | 90.99 / 309.57 (HIT) | 177.39 / 373.90 (**0**) | 204.29 / 335.57 (**0**) | 86.1 / 255.7 (78,275) | PASS |
| `fw-26.2-vphone` | 92.23 / 319.20 (HIT) | 277.34 / 485.32 (**0**) | 214.98 / 434.41 (**0**) | 110.8 / 293.5 (78,831) | PASS |
| `fw-26.3-vphone` | 89.61 / 236.22 (HIT) | 268.70 / 478.32 (**0**) | 204.99 / 420.78 (**0**) | 104.3 / 287.9 (78,771) | PASS |
| `fw-26.4-fcs-vr101` | 150.61 / 462.21 (HIT) | 258.91 / 460.72 (**0**) | 200.25 / 358.73 (**0**) | 106.2 / 294.9 (77,363) | PASS |
| `fw-26.4-vphone-rel` | 92.88 / 262.65 (HIT) | 271.01 / 497.91 (**0**) | 219.96 / 456.94 (**0**) | 84.4 / 286.6 (77,448) | PASS |
| `fw-26.4-vphone-res` | 89.86 / 273.21 (HIT) | 193.98 / 433.86 (**0**) | 206.85 / 377.06 (**0**) | 91.1 / 282.9 (77,942) | PASS |
| `fw-26.4-vr101-rel` | 90.7 / 335.5 (HIT) | **66.4 / 264.6** (**0**) | 143.0 / 420.1 (**0**) | 98.6 / 301.9 (77,569) | PASS |
| `fw-26.4-vr101-res` | 90.71 / 322.60 (HIT) | 178.66 / 393.86 (**0**) | 201.14 / 426.65 (**0**) | 86.1 / 276.0 (77,364) | PASS |
| `fw-26.5-vr101` | 96.56 / 357.58 (HIT) | 260.08 / 479.99 (**0**) | 207.49 / 422.52 (**0**) | 104.2 / 298.0 (78,611) | PASS |
| `fw-26.6-vr101` | 89.79 / 334.51 (HIT) | 258.32 / 483.76 (**0**) | 223.36 / 426.88 (**0**) | 102.0 / 289.5 (78,251) | PASS |
| `fw-26.7-vr101` | 92.08 / 325.12 (HIT) | 260.08 / 473.05 (**0**) | 319.30 / 567.57 (**0**) | 110.2 / 235.9 (79,052) | PASS |
| `fw-27.2` (AOT HIT) | 85.3 / 245.8 (HIT) | **67.4 / 282.2** (**0**) | 101.2 / 315.9 (**0**) | **59.0 / 209.1** (70,039) | PASS |
| `fw-27.2-vr101-rel` | 205.79 / 754.44 (HIT) | 201.23 / 422.95 (**0**) | 207.64 / 367.47 (**0**) | 98.2 / 237.4 (69,830) | PASS |
| `fw-27.2.1-vr101` | 91.14 / 350.39 (HIT) | 270.25 / 486.37 (**0**) | 226.33 / 495.92 (**0**) | 110.5 / 316.3 (70,562) | PASS |
| `fw-27.2.1-vr101-rel` | 97.95 / 326.57 (HIT) | 197.72 / 414.48 (**0**) | 214.34 / 481.03 (**0**) | 86.3 / 302.0 (69,684) | PASS |
| `fw-ios-18.6.2-on-c18.6` | 78.42 / 293.40 (HIT) | 260.75 / 450.35 (**0**) | 228.72 / 437.91 (**0**) | 69.7 / 240.1 (68,853) | PASS |
| `fw-ios-18.6.2-on-c26.1` | 79.67 / 331.51 (HIT) | 220.95 / 426.14 (**0**) | 360.79 / 636.28 (**0**) | 54.3 / 232.2 (75,238) | PASS |
| `fw-ios-26.4-on-c26.4` | 92.28 / 333.48 (HIT) | 320.53 / 550.68 (**0**) | 292.25 / 613.22 (**0**) | 84.5 / 284.5 (78,255) | PASS |
| `fw-ios-27.0-on-c26.4` | 94.60 / 349.24 (HIT) | 245.40 / 476.39 (**0**) | 260.85 / 572.35 (**0**) | 88.1 / 306.6 (26,406) | PANIC (expected) |
| `fw-ios-27.0-on-c27.2` | 89.56 / 321.05 (HIT) | 231.58 / 440.54 (**0**) | 358.23 / 700.90 (**0**) | 63.2 / 262.9 (70,699) | PASS |
| `fw-ios-27.0.1-on-c26.4` | 97.43 / 349.81 (HIT) | 245.92 / 429.14 (**0**) | 430.00 / 781.19 (**0**) | 85.1 / 288.2 (26,497) | PANIC (expected) |
| `fw-ios-27.0.1-on-c27.2` | 92.52 / 254.93 (HIT) | 163.38 / 303.16 (**0**) | 290.55 / 595.95 (**0**) | 62.2 / 265.2 (70,312) | PASS |
| `fw-ios-27.1-on-c27.2` | 91.57 / 246.26 (HIT) | 256.35 / 461.32 (**0**) | 234.43 / 492.98 (**0**) | 82.8 / 208.9 (22,326) | PANIC (expected) |
| `fw-ios-27.2-on-c27.2` | 92.02 / 326.77 (HIT) | 245.49 / 472.35 (**0**) | 267.94 / 599.82 (**0**) | 81.8 / 265.2 (69,842) | PASS |
| `fw-ios-27.3-on-c27.2` | 92.97 / 330.82 (HIT) | 243.91 / 463.26 (**0**) | 295.74 / 532.26 (**0**) | 78.8 / 195.0 (69,774) | PASS |
| `fw-ios-27.3-on-c27.2.1` | 95.82 / 331.55 (HIT) | 203.40 / 344.43 (**0**) | 310.00 / 542.32 (**0**) | **62.6 / 182.1** (69,686) | PASS |
| `fw-ipados-27.0.1-on-c27.2` (AOT HIT) | 82.16 / 359.30 (HIT) | 167.35 / 381.73 (**0**) | 177.41 / 470.71 (**0**) | **58.0 / 249.8** (70,138) | PASS |
| `fw-27.2 [cold --no-aot-cache]` | 180.9 / 428.0 (COLD) | 144.5 / 352.4 (**0**) | 171.6 / 423.8 (**0**) | 121.7 / 241.9 (69,923) | PASS |
| `fw-27.2 [warm AOT cache]` | 90.9 / 338.1 (HIT) | 69.1 / 281.2 (**0**) | 101.2 / 375.8 (**0**) | **59.0 / 239.3** (70,039) | PASS |
| `fw-27.2 [smp=4]` | 91.0 / 329.4 (HIT) | 72.0 / 274.6 (**0**) | **98.2 / 366.9** (**0**) | **63.4 / 252.3** (69,383) | PASS |
| `fw-27.2 [ram=4096 smp=2]` | 90.0 / 315.2 (HIT) | 69.5 / 279.8 (**0**) | 105.1 / 353.4 (**0**) | **60.0 / 250.0** (70,093) | PASS |
| `fw-27.2 [smp=4 sepos-preboot]` | 117.7 / 283.7 (HIT) | 83.5 / 296.4 (**0**) | 118.4 / 363.7 (**0**) | **75.0 / 261.0** (69,797) | PASS |

---

## 6. Live Encrypted iPadOS 27.0.1 (`iPad16,1`) In-Guest Benchmark Across All 4 Silicon Generations (100% Local NVMe SSD)

Every host ran the **exact same guest OS build** (`iPad16,1` / `J410AP`, encrypted iPadOS 27.0.1 build `24A446` on CloudOS 26.4 `23E5207q`, JB, **8 vCPUs, 8 GiB RAM**, `OpenSEP.bin` + `SEPStorage`, `ParavirtualizedGraphics` Metal GPU, Full SIP enabled) on **100% Local NVMe SSD** (zero NBD network bottleneck) with our topology-aware **S / P / E QoS Scheduler (`auto`)** active on both host VMM and in-guest `vphone-guest-bench --standard`.

### 6.1 In-Guest Geekbench 6 + 3DMark Native Scores (`vphone-guest-bench --standard`, 100% Local NVMe SSD)

| Category | Metric | Apple M3 Ultra (`28c 20P+8E`, Local SSD) | Apple M4 (`10c 4P+6E`, Local SSD) | Apple M5 Pro (`18c 6S+12P`, Local SSD) | Apple M6 (`12c 2S+4P+6E`, Local SSD) |
| --- | --- | ---: | ---: | ---: | ---: |
| **CPU — Single-Core** | **Composite Score** | **4,614** *(was `2,876`)* | **4,219** *(was `826`, **5.11×**)* | **`5,535`** *(peak `5,657`, was `1,268`)* | **5,493** *(was `1,126`, **4.88×**)* |
| | AES-128-CTR (`CommonCrypto`) | `11,674.4 MiB/s` | `10,294.6 MiB/s` | `12,823.9 MiB/s` *(peak `14,937`)* | **`14,976.0 MiB/s`** |
| | SHA-256 (`CommonCrypto`) | `2,603.7 MiB/s` | `2,460.6 MiB/s` | `3,017.6 MiB/s` | **`3,094.1 MiB/s`** |
| | LZ Compression | `2,703.0 MiB/s` | `2,189.0 MiB/s` | **`3,091.6 MiB/s`** | `2,332.1 MiB/s` |
| | ARM64 NEON 4×4 GEMM | `35.79 GFLOPS` | `37.66 GFLOPS` | **`40.50 GFLOPS`** *(peak `43.33`)* | `35.02 GFLOPS` |
| | Radix-2 FFT | `5,090.0 MFLOPS` | `4,483.3 MFLOPS` | `6,689.0 MFLOPS` | **`7,202.5 MFLOPS`** |
| | Ray-Sphere Intersection | `64.95 Mrays/s` | `58.00 Mrays/s` | `88.98 Mrays/s` | **`100.10 Mrays/s`** |
| | QuickSort | `13.19 Mkeys/s` | `12.62 Mkeys/s` | `15.89 Mkeys/s` | **`15.94 Mkeys/s`** |
| **CPU — Multi-Core (8 vCPUs)** | **Composite Score** | **17,505** *(was `15,132`, **+15.7%**)* | **14,011** *(was `9,520`)* | **17,866** *(peak `18,203`, was `4,150`)* | **`18,584`** *(was `11,454`, **1.62×**)* |
| | AES-128-CTR | `40,379.1 MiB/s` *(+15.2%)* | `24,582.2 MiB/s` | `36,694.3 MiB/s` *(+34.2%)* | **`45,195.6 MiB/s`** |
| | SHA-256 | `14,435.2 MiB/s` *(+21.1%)* | `10,891.9 MiB/s` | **`14,967.4 MiB/s`** | `13,574.0 MiB/s` |
| | ARM64 NEON 4×4 GEMM | `108.73 GFLOPS` *(+27.2%)* | `120.29 GFLOPS` | `120.71 GFLOPS` | **`132.20 GFLOPS`** |
| | Ray-Sphere Intersection | `355.57 Mrays/s` | `287.15 Mrays/s` | **`368.85 Mrays/s`** *(peak `545.1`)* | `352.96 Mrays/s` |
| **Memory Subsystem** | 64 MiB STREAM Bandwidth | `6.13 GiB/s` *(was `4.06`, **+51.0%**)* | `4.13 GiB/s` | `5.67 GiB/s` *(was `4.30`, **+31.9%**)* | **`7.21 GiB/s`** |
| | 16 MiB Pointer-Chase | `1.14 ns` | `1.09 ns` | `1.31 ns` *(peak `0.96`)* | **`1.00 ns`** |
| **GPU (`Apple Paravirtual device GPU`)** | **Composite Score** | **`32,741`** *(peak `40,444`, was `11,515`)* | `3,402`* / `18,409` peak | **26,540** *(peak `30,257`, was `10,911`)* | **33,176** *(was `22,000`, **1.51×**)* |
| | 3D PBR Render (`1488×2266`) | **`5,095.0 FPS`** *(peak `6,701.8`)* | `225.4 FPS`* (`3,263.6` uncontended) | `4,235.0 FPS` *(peak `4,711.0`)* | `5,833.3 FPS` (`0.17 ms`) |
| | Texture / Geometry Fill | **`17.18 Gtex/s` / `62.61 Mtris/s`** | `0.76 Gtex/s`* (`11.00` peak) | `14.28 Gtex/s` / `52.04 Mtris/s` | `19.67 Gtex/s` / `71.68 Mtris/s` |
| | Metal FP32 Compute | **`14,531.1 GFLOPS`** *(+4.8%)* | `4,549.6 GFLOPS` | `10,729.7 GFLOPS` *(peak `13,403`)* | `8,019.0 GFLOPS` |
| | Metal Blit Bandwidth | `139.44 GiB/s` *(peak `145.1`)* | `117.55 GiB/s` | **`189.21 GiB/s`** *(+14.6%)* | `172.18 GiB/s` |
| **Storage (VirtIO-blk + Encrypted APFS)** | Sequential Read (`F_NOCACHE`) | `972.3 MiB/s` *(peak `1,185.4`)* | `843.1 MiB/s` *(was `48.3` NBD)* | `635.5 MiB/s` *(peak `1,076.9`)* | **`2,728.9 MiB/s`** |
| | Sequential Write (`F_NOCACHE`) | `515.3 MiB/s` *(peak `690.8`)* | `326.0 MiB/s` | `616.9 MiB/s` *(peak `673.5`)* | **`1,906.3 MiB/s`** |
| | 4 KiB Random Read | `5,941.9 IOPS` (`168.3 µs`, **+45.8%**) | `5,430.9 IOPS` (`184.1 µs`) | `5,318.0 IOPS` (`188.0 µs`, **+48.9%**) | **`13,017.4 IOPS`** (`76.8 µs`) |
| **Total Benchmark Suite Duration** | Wall-Clock Execution Time | `2.23 s` *(was `2.53 s`, **-11.9%**)* | `3.38 s` | `2.00 s` *(was `2.62 s`, **-23.7%**)* | **`1.32 s`** |

*\*Note on M4 GPU 3D PBR: on the local-SSD run `mac-04` had a standing background `Virtualization.framework` VM sharing the 10-core M4 GPU during the 3D render pass (`225.4 FPS`, while FP32 Compute hit `4,549.6 GFLOPS` and Blit hit `117.55 GiB/s`; the uncontended M4 GPU PBR baseline measured `3,263.6 FPS` / score `18,409`).*

### 6.2 Concurrent VMM Telemetry Across the Full Local-SSD iPadOS 27.0.1 Boot + Benchmark

| VMM Telemetry Metric | Apple M3 Ultra (`auto(P:20,E:8)`) | Apple M4 (`auto(P:4,E:6)`) | Apple M5 Pro (`auto(S:6,P:12)`) | Apple M6 (`auto(S:2,P:4,E:6)`) |
| --- | ---: | ---: | ---: | ---: |
| `hw_regs` (`scxtnum0/1`, `amair`, `host_tlbi`) | `0/0`, `amair=1`, `tlbi=IS` | `1/1`, `amair=1`, `tlbi=all` | `1/1`, `amair=1`, `tlbi=all` | `1/1`, **`amair=0`**, `tlbi=all` |
| `fw_load` (ms, AOT v2+`.idx` HIT) | **`36.03`** *(was `111.34`, **3.09×**)* | `661.33` *(first local fill)* | **`36.39`** *(was `98.34`, **2.70×**)* | `42.60` |
| `launchd` (ms) | **`358.09`** *(was `397.03`)* | `956.50` | **`354.92`** *(was `383.73`)* | **`293.88`** |
| Time to `vphoned` listening / HTTP | **`15 s` / `17–18 s`** *(was `24 s`!)* | **`13 s`** | **`11 s` / `13–14 s`** *(was `16 s`!)* | **`9 s`** |
| **Total HVCs** | **`12,501,924`** *(was `34.22M`, **-63.5%**)* | `10,784,109` | **`10,365,718`** *(was `14.16M`, **-26.8%**)* | `11,413,922` |
| `el0_ec0` (`SPRR_PERM_EL0` EL0 traps) | **`515,876`** *(was `17.82M`, **-97.1%**!)* | `330,291` (`cc=16`) | `481,363` (`cc=16`) | **`331,999`** (`cc=16`) |
| `ttbr0_rd` (`MRS TTBR0_EL1` traps) | **`0`** *(was `528,746`, **-100%**!)* | **`0` (-100%)** | **`0` (-100%)** | `480,710` (`SCXTNUM_EL1` → `SPRR1`) |
| `tlbi_stub` (`HVC #0x5057` TLBI exits) | `769,710` *(local only; IS → host)* | — | **`0`** *(was `1.77M`, **-100%**!)* | — |
| `shadow.ptes` (shadow PTE rewrites) | **`4,085,612`** *(was `15.89M`, **-74.3%**)* | — | **`3,359,184`** *(was `15.89M`, **-78.9%**)* | — |
| `s3_hvc` (Apple S3 sysreg traps) | **`1,975,702`** *(was `5.76M`, **-65.7%**)* | `2,387,182` | **`1,675,695`** *(was `2.97M`, **-43.5%**)* | `2,434,813` (`MRS SPRR1 = 0`) |
| `MRS S3_6_c15_c3_0` traps | **`0`** *(was `988k`, **-100%**!)* | `801k` *(pre-cave)* | **`0`** *(was `1.03M`, **-100%**!)* | `845k` *(pre-cave)* |

> **Root-Cause Breakdown & Optimization Summary for M3 Ultra (`24 s → 15 s / 17–18 s`) and M5 Pro (`16 s → 11 s / 13–14 s`)**:
> 1. **M3 Ultra (`scxtnum0=0, scxtnum1=0`)**: Previously lacked hardware `SCXTNUM_EL0/EL1`, forcing `17.82M` EL0 `SPRR_PERM_EL0` exits, `3.02M` EL1 `MRS S3_6_c15_c1_5` exits, `988k` `MRS S3_6_c15_c3_0` exits, and `529k` `MRS TTBR0_EL1` exits (`34.22M` total HVCs). Adding host-maintained per-vCPU fast-state caves (`kc_rx` / `sptm_rx`) + the 38-instruction Guest-EL1 `el0_ec0` inline trampoline + bijective `eff_perm_key` + UltraFusion `IS`-only `hv_vcpu_invalidate_tlb` eliminated **21.72M VM exits (`-63.5%`)**, cut `el0_ec0` by **`-97.1%` (`17.82M → 515.9k`)**, zeroed `ttbr0_rd` and `MRS S3_6_c15_c3_0`, cut `fw_load` **3.09×** (`111.34 → 36.03 ms`), lifted Multi-Core (`15,132 → 17,505`, **`+15.7%`**), STREAM (`4.06 → 6.13 GiB/s`, **`+51.0%`**), and 4K Random Read (`4,075 → 5,942 IOPS`, **`+45.8%`**), and brought `vphoned` boot down to **`15 s` listening / `17–18 s` HTTP** (`24 s` previously).
> 2. **M5 Pro (`scxtnum0=1, scxtnum1=1`, `6S+12P`)**: Previously lost `~3–5 s` to `15.89M` redundant `shadow.ptes` from `SPRR_PERM_EL1` nibble-2 toggles, `1.77M` `tlbi_stub` round-trips, `1.03M` `MRS S3_6_c15_c3_0` traps, `98.34 ms` raw firmware SHA-256 hashing, and `280 µs` VirtIO-blk wakeup latency. With `eff_perm_key`, single-die `hv_vcpu_invalidate_tlb` (`tlbi_stub = 0`), per-vCPU fast-state caves (`MRS S3_6_c15_c3_0 = 0`), `<stat_hash>.idx` (`fw_load = 36.39 ms`, **2.70×**), and `IO_FAST` + 20 µs `hot_poll` (`4K Rand Read = 5,318 IOPS`, **`+48.9%`**), M5 Pro cut `first_frame` by **`-1,394 ms` (`5,408 → 4,014 ms`)**, eliminated **3.79M HVCs (`-26.8%`)** and **12.53M `shadow.ptes` (`-78.9%`)**, and cut `vphoned` boot to **`11 s` listening / `13–14 s` HTTP** (`16 s` previously).

---

## 7. Verification Summary

- `make test-qos` (`QoSTests` covering M3 Ultra `20P+8E`, M4 `4P+6E`, M5 Pro `6S+12P`, M6 `2S+4P+6E`, and env overrides, ASan + UBSan): **PASS**
- `make test-code-copies`, `ShadowTLBITests`, `PowerSourceTests` (ASan + UBSan): **PASS**
- `SnapshotTests` (`VPHONE_SNAP_VERSION == 8`, `VPHONE_SNAP_HW_SCXTNUM1`): **PASS**
- `ShadowTLBITests` (`test_eff_perm_key_dedup` + TLBI merge/asid tests, ASan + UBSan): **PASS**
- `make test-blkio` (`blkio-tests` + `blkio-virtio-tests`, plain / ASan / TSan): **PASS (0 data races)**
- `zsh VPhoneDaemon/Tests/run-methods-tests.sh`: **PASS (`221` methods, 0 failures)**
- `xcodebuild -workspace VPhone.xcworkspace -scheme VPhone -configuration Debug build`: **PASS (`Bundle admission passed`, `vphone-hv` entitlements verified as `com.apple.security.hypervisor = true` only)**
- `vphone-bench --micro` dynamic S/P/E tier & clock verification: M3 Ultra `28 cores (20P+8E)` (`4.04 GHz`), M4 `10 cores (4P+6E)` (`4.43 GHz`), M5 Pro `18 cores (6S+12P)` (`4.48 GHz`), M6 `12 cores (2S+4P+6E)` (`4.77 GHz`)
- `git ls-files '*.py'`: **empty (0 tracked Python files)**
