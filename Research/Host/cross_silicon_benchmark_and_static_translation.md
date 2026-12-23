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

## 2. Ten Performance, Static Translation, Shadow MMU, and QoS Optimizations

### 2.1 Dual-Mode `SCXTNUM_EL1` Hardware Scratchpad (`vphone_hv_vcpu.c`, `vphone_hv_boot.c`, `vphone_hv_trap.c`)

Startup probing (`probe_scxtnum1()`) installs a temporary `VBAR_EL1` UNDEF guard and verifies 64-bit `SCXTNUM_EL1` persistence across two guest exits. Apple Silicon generations expose distinct usable scratchpad registers under `Hypervisor.framework`:

| Host Silicon | Core Topology (`hw.perflevel*`) | `DBGBVR4/5` | `AMAIR_EL1` | `MDCCINT_EL1` | `SCXTNUM_EL0` | `SCXTNUM_EL1` | Active `SCXTNUM_EL1` Hardware Backing |
| --- | --- | :---: | :---: | :---: | :---: | :---: | --- |
| **Apple M3 Ultra** | `28c (20P+8E)` | 1 | 1 | 1 | 0 | 0 | Unavailable (graceful trap fallback) |
| **Apple M4** | `10c (4P+6E)` | 1 | 1 | 1 | 1 | **1** | **`guest_ttbr0_el1`** — rewrites `MRS TTBR0_EL1` → `MRS SCXTNUM_EL1` (**`ttbr0_rd = 0`**, -100%) |
| **Apple M5 Pro** | `18c (6S+12P)` | 1 | 1 | 1 | 1 | **1** | **`guest_ttbr0_el1`** — rewrites `MRS TTBR0_EL1` → `MRS SCXTNUM_EL1` (**`ttbr0_rd = 0`**, -100%) |
| **Apple M6** | `12c (2S+4P+6E)` | 1 | **0** | 1 | 1 | **1** | **`SPRR_PERM_EL1`** — restores zero-trap `MRS SPRR_PERM_EL1` where `AMAIR_EL1` is blocked (**`-37.6k` to `-40.4k s3_hvc`/boot**, -34% to -36%) |

Snapshot format was bumped (`VPHONE_SNAP_VERSION = 8`, `VPHONE_SNAP_HW_SCXTNUM1 = 1 << 6`) and `aot_current_hw_mask()` includes `SCXTNUM_EL1` so AOT caches (`VPHONE_AOT_ABI_VER`, now 4) and snapshots never cross-contaminate across silicon generations.

Version 9 also saves `SMCR_EL1` and `TPIDR2_EL0` of every vCPU. Without `SMCR_EL1` a restored guest runs with `EZT0 = 0` and its kernel panics on the next ZT0 access (`SME exception from kernel`, `esr=0x76000004`, issue #1183). Older snapshots do not hold these values, so they are refused at load and have to be saved again.

Version 10 moves the fast-state slots of 2.9 from 32 to 64 bytes. The stubs that index them are part of the saved guest memory, so a snapshot from an older build is refused too.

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
- **M1 and M2 (`hv_gic` without `AFSR0_EL1` or `MDCCINT_EL1`)**: `AMAIR_EL1` backs `ASPSR_GL1` (`vphone_hv_amair_backs_aspsr()`), so `MRS`/`MSR ASPSR_GL1` no longer exit. `SPRR_PERM_EL1` loses that register and is read from `cur_sprr1` instead, by `kc_rx` stubs and the `sptm_rx` leaf getter. On M1 this was read back from a warm snapshot, whose `host_hw_regs` was `0x09` (`dbg45:1,amair:1,afsr0:0,mdccint:0`, #1204).
- **`MSR S3_6_c15_c3_0` in SPTM, all silicon**: the leaf setter (`BTI C; MSR S3_6_c15_c3_0, X0; RET`) compares `X0` with the slot over all 64 bits, returns when it is unchanged, and executes the original `HVC` only when it differs. It keeps `X0` and `NZCV` and uses no guest watchpoint register.
- **Small caves**: when an image's trailing zero cave cannot hold every stub, the stub count is halved until it fits, with a `[VMM] WARN:` line. Sites without a stub keep trapping.

Before the last three, one heavy app launch on an M2 host took about 7.8M `ASPSR_GL1`, 6.1M `SPRR_PERM_EL1` and 465k `S3_6_c15_c3_0` exits. Counts after them have not been measured yet.

### 2.10 Time-Bounded 20 µs Post-I/O VirtIO-blk Poll (`vphone_hv_pci_blk.c`, `vphone_hv_qos.c`)

Promoted `VPHONE_HV_QOS_ROLE_IO_FAST` to `QOS_CLASS_USER_INTERACTIVE` (`rel = -4`) and replaced the 256-iteration (~60 ns) worker spin in `blk_worker_main` with a time-bounded **20 µs** poll immediately following a serviced I/O batch (`hot_poll = true`), sleeping at `0%` CPU in `pthread_cond_wait` whenever idle. This lifted encrypted APFS 4 KiB random read throughput by **`+48.9%` on M5 Pro (`3,572 → 5,318 IOPS`)** and **`+45.8%` on M3 Ultra (`4,075 → 5,942 IOPS`)**.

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

## 8. File-Backed Cold-Boot DRAM on a Mac Short of Memory (2026-12-22)

`622e782f` (2026-12-21) moved cold-boot guest DRAM from POSIX shared memory
(`shm_open`) to an unlinked regular file beside the machine's disk
(`.ram.anon.<pid>…`, mapped `MAP_SHARED`). The reason given
(#1151) is `phys_footprint`: the shm object is mapped by `hv_vm_map`, the
graphics device and the VMM, and is charged two to three times. On a Mac
short of memory the file-backed guest is one to two orders of magnitude
slower; why is in "What the two backings do" below.

Measured on an M3 Pro (6P+6E, 18 GB) whose own apps had filled memory before
any guest ran: swap 9.3–12.3 GB used, 0.09 GB free, the compressor turning
over 2,000–40,000 pages a second with no guest. Same machine (`ios2721`,
iPhone17,3 iOS 27.2.1 on cloudOS 27.2.1, 8 vCPU, 8 GiB), idle 45 s after
vphoned answered, `vm benchmark --profile standard`, the two runs three
minutes apart:

| Metric | File-backed (`622e782f`) | `shm_open` |
| --- | ---: | ---: |
| Suite duration | 36.4 s | 0.85 s |
| CPU single-core score | 505 | 5,166 |
| CPU multi-core score | 769 | 20,681 |
| Ray-sphere, single core | 9.1 Mrays/s | 75.7 Mrays/s |
| AES-128-CTR, single core | 612 MiB/s | 14,946 MiB/s |
| 64 MiB STREAM bandwidth | 0.75 GiB/s | 19.18 GiB/s |
| 4 KiB random read | 152 IOPS | 23,468 IOPS |
| Sequential read / write | 9.0 / 10.9 MiB/s | 3,590 / 1,427 MiB/s |
| GPU score | 3,924 | 11,567 |

A second shm run on the next boot gave single-core 5,241, multi-core 20,103
and GPU 15,885, so that column repeats. The file-backed column does not: a
`quick` run an hour earlier, taken while the guest was still in its first
boot and with 9.9 GB of swap in use against 12.3 GB here, scored single-core
2,705 and 73 Mrays/s but STREAM 0.27 GiB/s and 515 IOPS. How slow file-backed
DRAM gets depends on how hard the host is pressed at that moment; read the
column as a range, not a figure.

The first boot shows it most. A template setup boot of that guest never
passed with file-backed DRAM in eight setup boots: DataMigrator's plugins took
19 minutes to reach `MobileMailMigrator`, `vphone-hv` used about 1.3 of 8
cores, and the one boot left alone for 30 minutes ended in `userspace panic:
datamigrator plugin PassbookDataMigrator.migrator hang`. On
`shm_open` memory data migration was recorded as done by the poll at 122 s, and `vm template setup` settled in 25 s and finished in 83 s.

Upstream has since gone back: `ad58c954` (#1180, 3.2.x) allocates cold-boot
DRAM with `shm_open` again, after #1178 reported guests almost unresponsive on
a 16 GB M4, and `6674d399` reads a snapshot's `ram.base` into `shm_open`
memory instead of mapping a clone of the file. That is what every 3.x release
before `622e782f` did, footprint figure included; "A third backing" below
replaces it and is aimed at both goals. The two columns were measured with a
temporary environment switch between the two loops, since removed.
Not measured: a Mac with free memory, and how much of the file was resident
(`vmmap` and `ps` see the VMM's page table, not what the guest touches
through `hv_vm_map`).

Open question on the footprint: `45a227ad`, an ancestor of `622e782f` from earlier the same day,
gave VirtIO-blk a persistent second mapping of all DRAM (`bus->ram_shared`)
in place of the short-lived aliases that `vphone_hv_pci_blkio.c` still
describes as there "so that host mappings of guest pages do not count twice
in the footprint". On `ios2721` that mapping carried 2.4 GB of an 8.7 GB
footprint (`vmmap`, 8 GiB guest, 1.1–1.3x overall). Whether it is what took
the footprint to the 2–3x in #1151 was not tested.

### What the two backings do

A 1 GiB mapping dirtied once and mapped a second time, in a scratch C program
outside the VMM (same Mac, `proc_pid_rusage`, `mincore`, `fstat`):

| | Unlinked file | `shm_open` |
| --- | ---: | ---: |
| `phys_footprint` after dirtying | 2 MB | 1,026 MB |
| after reading through the second mapping | 2 MB | 2,050 MB |
| Blocks allocated on disk 12 s later | 1,024 MB | 0 |
| Still in RAM at that point | 100% | 57–100% |

So both figures in #1151 are accounting. Shared memory is charged once per
mapping for the same pages, and a file mapping is charged to nobody while its
pages sit in RAM all the same. What differs in fact is where the pages go.
The file's dirty pages were written to the SSD within seconds while every one
of them was still resident, so memory pressure is not what sends them there;
shared memory went to the compressor and came back at 3.7 µs a page when 99%
of it had been taken. `MADV_PAGEOUT` evicted neither. Dropping the file's cached pages with
`msync(MS_INVALIDATE)` and touching them again at random cost 85–124 µs a
page (126–185 MB/s), against 1–4 µs for a compressed page: an order of
magnitude or more, with swap-in (a compressed page that had gone on to the
swap file) not measured.

The write-back repeats. With the same 512 MiB re-dirtied every 5 s and every
page resident throughout, the SSD took about 512 MB roughly every 30 s
(`IOBlockStorageDriver` write bytes, `vm_stat` swap-outs; alternating 90 s
runs on the same host, 47 MB written in 90 s when idle):

| 90 s run | Written to disk | Of which swap-outs |
| --- | ---: | ---: |
| File, first | 2,217 MB | 0 |
| `shm_open`, first | 1,025 MB | 539 MB |
| File, second | 2,137 MB | 0 |
| `shm_open`, second | 270 MB | 0 |

Shared memory does reach the disk when the compressor spills to swap, in
bursts that depend on the host; the file is written on a timer whether memory
is short or not. A separate 3-minute `shm_open` run wrote at the idle rate
throughout.

The same on `ios2721`, from stopped to 90 s after vphoned answered with one
`standard` benchmark in between (`iostat -Id disk0`, `vm_stat`):

| | File-backed | `shm_open` |
| --- | ---: | ---: |
| Elapsed | 138 s | 100 s |
| Disk traffic, reads and writes | 23.9 GB | 6.5 GB |
| File page-ins, system-wide | 8.5 GB | 3.0 GB |
| Swap-outs | 0 | 1.0 GB |
| Compressions | 15.7 GB | 37.8 GB |
| `vphone-hv` `phys_footprint` | 298 MB | 8.5 GB |
| Single-core score | 580 | 5,140 |

Shared memory is not free here: it is what pushed 1 GB to swap. But 298 MB
for a guest with 8 GiB is not memory saved, it is memory no tool shows.

### A third backing: a ledger-tagged memory entry

`Research/Host/virtio_memory_balloon.md` records that Virtualization.framework
allocates guest RAM with `mach_make_memory_entry_64(MAP_MEM_NAMED_CREATE |
MAP_MEM_LEDGER_TAGGED)` so that the host and stage-2 mappings are not billed
twice. Checked here with a scratch program holding only
`com.apple.security.hypervisor`: a 1 GiB guest whose one vCPU writes a byte to
every page through `hv_vm_map`, after which the host reads every page through
its own mapping and then through a second one (`phys_footprint`, MB):

| Backing | Guest dirtied it | Host read it | Second host mapping |
| --- | ---: | ---: | ---: |
| `shm_open` | 1,026 | 2,051 | 3,075 |
| Tagged memory entry | 1,026 | 1,027 | 1,027 |
| Unlinked file | 2 | 3 | 3 |

So the 2–3x in #1151 is reproduced exactly (stage 2, plus each host mapping
that touches the page), the tagged entry is charged once, and the file is
charged nothing for 1 GiB the guest holds. A tagged entry is anonymous memory:
mapped twice outside a VM it stayed at 513–514 MB for 512 MiB, about half of
it was compressed within seconds on this host, and it came back at 1–2 µs a
page with no page-ins. One entry of 8,192 MiB was created and mapped whole.
It is a Mach port and not a descriptor, so it does not cross `posix_spawn`,
which is how `--sep-worker` is started; a child that was sent the port in a
Mach message mapped it and read and wrote the parent's pages.

Implementation (on upstream 3.2.2, `5c39c39b`, where DRAM is `shm_open`
memory). `vphone_hv_alloc_ram` creates one tagged entry for all of DRAM, on a
cold boot and on a snapshot load, which reads `ram.base` into it
(`vphone_hv_snap_read_ram_base`, upstream's). `vphone_hv_ram_map` maps a
range of DRAM from the entry. DRAM has no descriptor any more, and what
served one is removed: `vphone_hv_g_ram_fd`,
`vphone_pci_set_ram_fd` and the bus's `ram_fd`, the short-lived aliases the
two disk paths mapped from it (`blk_io_guest_segment` and the coalescing
loop in `vphone_hv_pci_blk.c`, the window in `vphone_hv_pci_blkio.c`), and
the worker's `--ram-fd` with `vphone_sep_create_ex`. Disk I/O reads and
writes guest memory through the bus's second mapping, or the first when
there is none. Through `vphone_hv_ram_map` go the
read-only kernel cache's fallback and per-page promotion in
`vphone_hv_boot.c`, and the bus's second mapping
(`vphone_pci_set_ram_shared`). The SEP worker asks for the entry:
`vphone_sep_int_spawn_with_port` checks in a random bootstrap name
(`com.vphone.hv.ram.<pid>.<random>`), spawns the worker with it as
`--ram-port`, answers the one request whose audit token carries the pid it
spawned with the entry in a port descriptor, and drops the receive right,
which takes the name with it (gone within 2 s in a scratch program). The
wait has no deadline and ends when the worker exits. Public API only
(`bootstrap_check_in`, `bootstrap_look_up`, `mach_msg`, `audit_token_to_pid`
from libbsm), and nothing of this task's that another child inherits is
touched. Two earlier forms were dropped: the entry put in a registered-port
slot around the spawn with `mach_ports_register` (a child another thread
spawned in that window would inherit it), and
`posix_spawnattr_set_registered_ports_np` (private). The entry itself in an
exception-port slot (masks 0x100, 0x200) or special port 7 or 9 of the child
made `posix_spawn` return `EINVAL`. `vphone_pci_set_ram_shared` refuses a mapping once a
VirtIO-blk device is attached. `make test-ram-entry` covers the allocation,
the mappings, a `ram.base` read into an entry (and a short one refused) and
the hand-off to a spawned child through these functions, with a second
process that knows the name refused.

Against upstream on one guest (2026-12-23). Two bundles of 3.2.2, upstream
`5c39c39b` and the same with this change, booted in alternation on
`restoretest` (8 vCPU, 8 GiB, restored and CFW-installed, not slimmed),
headless, on AC power, 19.7–23.4 GB of swap in use, the `kcfuzz` guest of another
checkout being rebooted by its own job throughout. Five `standard` runs per
boot from 90 s after SpringBoard was up, four boots of each (20 runs each):

| | Tagged entry | Upstream (`shm_open`) |
| --- | ---: | ---: |
| `phys_footprint`, settled | 7.8–8.0 GB | 10.3–10.9 GB |
| `phys_footprint`, after the runs | 8.4 GB | 11.3–11.4 GB |
| CPU single-core, median (range) | 5,001 (3,659–5,220) | 4,941 (3,284–5,222) |
| CPU multi-core, median (range) | 19,934 (13,390–21,146) | 18,679 (11,673–21,183) |
| 4 KiB random read, median | 24,587 IOPS | 24,495 IOPS |

No difference in speed, 2.5–3 GB less footprint for the same guest. A first
round of three boots each (nine runs each) had read otherwise: single-core
median 3,242 on the entry against 4,522, with the host's load average at
20–24 during two of the entry's boots and 9–10 during upstream's. What loaded
the host then was not recorded, so the second round logged, before every
run, the CPU used by everything but the guest. Its two entry runs taken while
another `vphone-hv` used 280–400 % CPU scored 4,188–4,480 single-core and
13,998–14,743 multi-core; the three entry boots without that scored
4,768–5,220. Each build also had one run under 4,000 with no such load: 3,659 on the
entry, with 11,920 system-wide page-ins during it against 5,304 at most in
the entry's other runs, and 3,284 on upstream with nothing unusual recorded. That fits host contention, as in the table
further down, but the first round's cause was not itself observed.

The figures below this point were taken before the rebase onto 3.2.2, on a
base where a snapshot load still mapped a clone of `ram.base`.

One build, backing switched by a temporary test hook since removed, on a
clone of `ios2721` (8 vCPU, 8 GiB), `standard` benchmark 45 s after vphoned
answered, 13–14 GB of swap in use, one boot each (a second 8 GiB guest of
another checkout started during the first run):

| | Tagged entry | `shm_open` |
| --- | ---: | ---: |
| CPU single / multi | 4,770 / 19,207 | 4,834 / 19,443 |
| 64 MiB STREAM | 18.05 GiB/s | 20.17 GiB/s |
| 4 KiB random read | 25,448 IOPS | 26,924 IOPS |
| Sequential read / write | 3,676 / 408 MiB/s | 4,304 / 1,524 MiB/s |
| GPU score | 12,128 | 11,755 |
| `phys_footprint` about 45 s after vphoned | 5.8 GB | 7.9 GB |

The two are not distinguishable in speed: other boots gave 5,005–5,241
single-core and 11,567–15,885 GPU on `shm_open` and 5,094–5,141 and
17,241–19,399 on the entry, and the sequential-write figure moved from 408 to
2,151 MiB/s between entry runs. The footprint is the difference. The teardown
of the `shm_open` guest showed where its extra goes: 7,937 MB, 5,576 MB once
the bus's second mapping was unmapped, 348 MB after `hv_vm_destroy`.

What was run on the entry, all on this Mac. The benchmark and footprint
figures in this section were taken before the hand-off to the SEP worker
became the bootstrap-name request, which changes only how the worker is
spawned; on that build: the Makefile tests, the bundle build, and a cold
boot, an in-process reboot and a DFU boot with the worker on
`--ram-port com.vphone.hv.ram.<pid>.<random>`. On the rebased build
(`restoretest`): the Makefile tests with upstream's `test-vsock-credit` and
`test-usb`, the bundle build, a cold boot (vphoned in 19 s), a forced reboot
in the same process with no IOSurface root leak and no panic, a snapshot save
(109 s for a `ram.base` of 7.6 GB, and 34 s the next time on the same guest,
against 17–23 s for the slimmed guest below; not timed on upstream) and load (answered in 15 s, guest uptime 126 s
before and 130 s after, the worker on `--ram-port`, no `PSXSHM` or file DRAM
open), and a DFU boot to `[dfu] ready for image upload`. The restore further
down was not run again on that build.

With the descriptor code removed, the same again: every Makefile target
(`blkbench`, `bench` and the whole of `test-blkio` included), the bundle
build, and on `restoretest` a cold boot, a forced reboot in the same process,
a snapshot save (34 s) and load (11 s) and a DFU boot. Three `standard` runs
90 s after SpringBoard scored 4,746–4,826 single-core, 28,374–28,735 IOPS on
4 KiB random reads and 4,253–4,528 MiB/s sequential read. Three runs straight
after SpringBoard gave 1,093, 1,675 and 21,741 IOPS while the guest was still
starting. No run was taken that early before the removal, but the removal
changes no line a local disk ran: no descriptor was set, so its I/O already
went through the second mapping, and the first round above had 3,972–7,351
IOPS runs under load on the build before it.

Rebased again onto `5f7ae6d0` (upstream's graphics, USB/IP and M1 work; only
the Makefile's target lists conflicted): every Makefile target with
upstream's new `test-tlbi-stub`, `test-gpu-tasks` and `test-usb-ip`, the
bundle build, and on a fresh clone of the template (8 GiB) a cold boot
(vphoned in 8 s), a forced reboot in the same process with no IOSurface root
leak, a snapshot save (82 s) and load (12 s, guest uptime 84 s before and
90 s after) and a DFU boot. Three settled runs scored 4,747–4,970
single-core and 26,007–26,560 IOPS. One `standard` run started as soon as
SpringBoard was up, on that clone's first boot after it was created,
returned an empty result (its error output was not kept); six runs on the
next boot, three of them as early, all returned results.

- Cold boot 12 times across the builds (vphoned in 7–9 s where timed), `lsof` with no `PSXSHM` and no
  `.ram.anon`, the worker on `--ram-fd -1 --ram-port 1` (the registered-port
  hand-off of that build) with one 8 GiB mapping and a 40 MB footprint. `setup.settle` settled, SpringBoard,
  backboardd, keybagd and securityd up, the lock screen drew, apple.com
  resolved, no new crash report, no panic.
- Promotion of read-only cache pages (`VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE`
  at an offset): 19 single 16 KiB holes of DRAM with the cache file mapped on
  both sides.
- A new machine from the template (`vm create --template`): first boot
  answered, 17 s in all.
- Guest reboot more than ten times (`system.reboot`, an in-process restart): vphoned
  back in 19–21 s, a new worker each time on slot 1, which shows the slot is
  restored.
- A RAM snapshot saved from an entry guest (`snapshot.save`, 23 s) and loaded
  (`boot --snapshot-load`): vphoned answered in 5 s with the guest's uptime
  carried on, DRAM from `.ram.cow.*`, the worker on `--ram-fd 4`.
- DFU: OpenAVB reached `[dfu] ready for image upload`. No restore was run.
- `make test-snapshot`, `test-power-source`, `test-shadow-tlbi`,
  `test-sep-mbox`, `test-code-copies`, `test-nvram-bank`, `test-qos` and
  `test-blkio` passed. `BlkioVirtioTests` runs with private memory and with a
  second mapping given to the bus (the descriptor mode went with the
  descriptor); it reaches `vphone_pci_set_ram_shared` but cannot tell the two
  mappings apart. The
  thread-sanitizer run of that test aborts in about one run in five on a race
  in `vphone_pci_destroy` (`dev->u.blk.stop`), on the same line as before
  this change.

The balloon still works, later. `madvise(MADV_FREE_REUSABLE)` on 512 MiB of
dirty memory took an `shm_open` mapping's footprint from 513 MB to 1 MB at
once; on a tagged entry it stayed at 513 MB, the system's reusable count rose
by 511 MB, and the footprint was 35 MB after 5 s and 1 MB after 10 s, once the
pageout scan had taken the pages (this host is short of memory; on an idle
one they may stay charged). In both the pages were gone when read again. It
was not run in a guest: these machines have no balloon driver
(`kernel-cfw-virtio_balloon` is not in their `PatchReceipt.plist`).

What the entry exposed, now fixed: guest DRAM was not freed on an in-process
restart. After two guest reboots `phys_footprint` read 16 GB on an 8 GiB
guest, 5.7, 8.3 and 13.5 GB along the way. A trace of the teardown showed the
entry's send right going from 1 to 0 and the footprint staying at 5,246 MB;
with the ParavirtualizedGraphics device not created it fell to 19 MB at that
line and the system got the memory back (free 484 to 3,845 MB, compressor
13,241 to 10,132 MB). On `shm_open` the same teardown took the footprint to
92 MB while the system's counters hardly moved (compressor 14,331 to
14,155 MB, free 244 to 300 MB): the memory was kept there as well, charged to
nobody. The entry did not add this leak, it bills it.

The holder is one host IOSurface per session. `PGIOSurfaceHostDevice` makes a
host IOSurface out of guest RAM address ranges for each surface the guest
maps, so the surface holds the whole RAM object, and its dealloc does not
release the ones still mapped; only `reset` does. A guest that reboots never
unmaps its framebuffer (1179x2556), so that one stayed: `leaks` reported one
`IOSurface` root leak per reboot, `vmmap` showed it as a 16 KiB region
carrying 1.1–1.5 GB of swapped pages, and its retain count was 1 after
everything else was gone and 0 after `reset`. The graphics helper processes
(`com.apple.gpusw.ParavirtualizedGraphicsGPUTask`) map guest RAM too, but
they exit with the device. `vphone_pg_destroy` now calls `reset` before it
lets the device go (`vphone_hv_gpu.m`). With it, three guest reboots left the
footprint where it was (5.9, 6.2, 6.3, 6.1 GB with a window; 5.6, 5.8, 5.8,
6.2 GB headless) and `leaks` found none. The same function runs when a
snapshot is saved from a guest that keeps running; after such a save the
guest answered, the lock screen drew, and the snapshot loaded. This fix does
not depend on the backing: the counters above show the same leak on
`shm_open`, and on upstream `main` (file-backed, built as it is) `leaks`
reported 0, 1 and 2 IOSurface root leaks after boot and two reboots while
free disk space went from 41.1 to 36.8 to 32.1 GB; with the fix alone on top
of `main` (`fix/hv-pg-iosurface-reboot-leak`) three reboots gave 0 each time
and free disk space did not fall. No slowdown attributable to the fix was
found. Timed by phase over two launches of each build in alternation, the
guest's reset to the new session, where the added call runs, took 0–1 s on
`main` and 1–2 s with the fix, and vphoned was connected 8–14 s after that on
both. The time until vphoned's `device.info` answered within 5 s varies
tenfold on `main` by itself: 618, 658, 75 and 56 s from the reboot request
on `main`, 63, 461 and 119 s with the fix (a fourth was lost to the Mac
sleeping). What makes one reboot slow was not isolated: two of the three
slow ones had 5.6–5.9 million system-wide page-ins, the third no more than
the fast ones.

A soak on the entry (`ios2721`, the other 8 GiB guest running, 13–15 GB of
swap in use) was cut by sleep and proves less than it first seemed: the Mac
slept with its lid closed from 17:02 to 23:36, so the script's nine minutes
were spread over six and a half hours. Over them `phys_footprint` went from
6.3 to 7.5 GB and the process itself wrote 4 MB to disk (the kernel writes
swap, which is not in that figure). Of its three `standard` runs (4,862, 957
and 4,689 single-core), the slow one was taken in a two-second dark wake at
20:39 and says nothing about the backing. Six runs on a fresh boot of the
same guest, awake and on battery, from 60 s after vphoned answered, gave
4,927, 4,745, 4,798, then 1,849, 1,719 and 1,581 (about 1.8 s each, GPU score
unchanged) once the host's load average had gone from 7 to 10–13: the other
guest was being started and ran at 105–170 % CPU, a media player at 113 %.

To see whether the backing causes such runs, the entry and `shm_open`
alternated on one guest: two builds, headless, three to five `standard` runs
per boot starting 45 s after vphoned answered, no sleep during the runs.
Single-core scores:

| host | entry | `shm_open` |
| --- | --- | --- |
| quiet (6 runs each) | 4,440–5,262 | 4,967–5,231 |
| a second 8 GiB guest idle, 19–20 GB of swap (6 runs each) | 4,752–5,001 | 4,615–5,039 |
| 8 busy threads at the vCPU threads' QoS class, first run after boot | 1,791–3,084 (7 boots) | 1,102–4,147 (8 boots) |
| the same, fourth and fifth run (8 runs each) | 4,753–4,846 | 4,676–4,836 |

With the busy threads (load average 15–50) both backings start slow and are
back by the fourth run; every part of the suite drops together (AES,
SHA-256, STREAM, storage, GPU), and a slow run mostly coincides with over
100,000 pages decompressed system-wide, a fast one with under 60,000. The
slowest run was on `shm_open` (1,102, load average 50). The slow runs follow
host CPU contention while the guest is still starting, on either backing; no
difference between the backings was found at this sample size. The footprint
in the first two rows was 5.8–6.7 GB on the entry and 8.2–9.7 GB on
`shm_open`.
Forcing the vCPU threads to background QoS (`VPHONE_HV_VCPU_QOS=background`)
on a quiet host gave 401–601; `utility` changed nothing there. A window that
is not on screen is not a cause: `ios2721` scored 4,441–4,732 with its window
off screen. One boot of the entry under the busy threads returned an empty
benchmark result three times (the error output was not kept); none of the 86
runs after it failed, and the cause is not known.

The six runs above were not reproduced. A settled guest benchmarked while a
second 8 GiB guest boots (two boots of each backing, eight runs each during
the second guest's boot) scored 4,589–4,890 on the entry and 4,710–4,849 on
`shm_open`, and settled guests under the busy threads are in the table. What
slowed those runs is not known. They were taken on battery with a window on
screen; every run in the table was on AC power and headless.

A restore on the entry, on the build with the bootstrap-name hand-off
(`vm create --no-template`, 8 GiB, `ios2721` stopped): the DFU boot
had the worker on `--ram-port` and neither `.ram.anon` nor `PSXSHM` open, the
guest entered restore mode, and restored reported `Status: Restore Finished`
about three minutes later. After `cfw install` (run once 50 GiB were free on
the volume) the first boot answered vphoned in 10 s and had SpringBoard at
40 s, with backboardd, keybagd and securityd up and no panic; a forced reboot
in the same process came back with no IOSurface left. The footprint on that
first boot was 8,863 MB, and 8.5–8.7 GB 90 s into the next boot, so the
5.8–6.7 GB of the boots above (a slimmed template clone) is not a ceiling:
this guest was built without a template and is not slimmed. On that second
boot `vmmap` showed 16.3 GB of shared-memory mappings, 15.9 GB of it
resident, against a physical footprint of 8.5 GB, which is the two mappings
of DRAM charged once. `shm_open` on this guest is in "Against upstream on one
guest" above. `standard`
scored 4,228 single-core and 8,240 multi-core about 100 s into the first
boot, and 3,759 / 12,132 and 4,714 / 14,678 on the second with `ios2721`
running beside it; the multi-core figures are below the 17,241–19,399 of the
entry runs above, on a different guest and host load.

Not run: a guest larger than 8 GiB, a Mac with free memory, macOS 15.2 and
26, the Launchpad launcher path, the Xcode test schemes, the balloon in a
guest, and a restore on the rebased build.

In XNU source (tag `xnu-12377.121.6`; this Mac runs `xnu-13432.41.4`, so
lines may have moved): `pshm_truncate` creates the segment with
`MAP_MEM_NAMED_CREATE` alone (`bsd/kern/posix_shm.c` L675–676), an internal
object accounted by pmap; `MAP_MEM_LEDGER_TAGGED` bills the object to the
creating task with no entitlement check (`osfmk/vm/vm_memory_entry.c`
L1215–1217, L411–424) and its map entries turn pmap accounting off
(`osfmk/vm/vm_map.c` L3735–3747); `phys_footprint` is documented as internal
plus compressed plus IOKit, purgeable and page-table memory, with no external
term (`osfmk/kern/task.c` L1255–1265); the pageout path sends internal pages
to the compressor and external ones to their pager (`osfmk/vm/vm_pageout.c`
L793–803, L4375–4381); a write fault on a file page reports it to the vnode
pager as dirtied (`osfmk/vm/vm_fault.c` L7234–7235). Read by a delegate and
not rechecked line by line: the footprint also orders idle-band kills and
picks the target of pressure notifications, so it is not display-only on
macOS, though the macOS config builds `memorystatus` without jetsam
(`config/MASTER.arm64.MacOSX` L94, checked); what starts the file's
write-back about every 30 s is not in open source (APFS); QEMU defaults to
anonymous memory and documents file-backed RAM for huge pages, VM templating
and persistent memory, with no warning against a disk file.

To see it again: fill the Mac's memory until `sysctl vm.swapusage` shows the
swap in use, boot a machine on a build with and without `622e782f`'s loop, and compare
`vm benchmark`; `lsof -p <vphone-hv pid>` lists `.ram.anon…` in one case and
`PSXSHM /vpr_…` in the other.
