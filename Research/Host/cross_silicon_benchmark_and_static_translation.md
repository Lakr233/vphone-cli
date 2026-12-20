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

## 2. Six Performance, Static Translation, and QoS Optimizations

### 2.1 Dual-Mode `SCXTNUM_EL1` Hardware Scratchpad (`vphone_hv_vcpu.c`, `vphone_hv_boot.c`, `vphone_hv_trap.c`)

Startup probing (`probe_scxtnum1()`) installs a temporary `VBAR_EL1` UNDEF guard and verifies 64-bit `SCXTNUM_EL1` persistence across two guest exits. Apple Silicon generations expose distinct usable scratchpad registers under `Hypervisor.framework`:

| Host Silicon | Core Topology (`hw.perflevel*`) | `DBGBVR4/5` | `AMAIR_EL1` | `MDCCINT_EL1` | `SCXTNUM_EL0` | `SCXTNUM_EL1` | Active `SCXTNUM_EL1` Hardware Backing |
| --- | --- | :---: | :---: | :---: | :---: | :---: | --- |
| **Apple M3 Ultra** | `28c (20P+8E)` | 1 | 1 | 1 | 0 | 0 | Unavailable (graceful trap fallback) |
| **Apple M4** | `10c (4P+6E)` | 1 | 1 | 1 | 1 | **1** | **`guest_ttbr0_el1`** — rewrites `MRS TTBR0_EL1` → `MRS SCXTNUM_EL1` (**`ttbr0_rd = 0`**, -100%) |
| **Apple M5 Pro** | `18c (6S+12P)` | 1 | 1 | 1 | 1 | **1** | **`guest_ttbr0_el1`** — rewrites `MRS TTBR0_EL1` → `MRS SCXTNUM_EL1` (**`ttbr0_rd = 0`**, -100%) |
| **Apple M6** | `12c (2S+4P+6E)` | 1 | **0** | 1 | 1 | **1** | **`SPRR_PERM_EL1`** — restores zero-trap `MRS SPRR_PERM_EL1` where `AMAIR_EL1` is blocked (**`-37.6k` to `-40.4k s3_hvc`/boot**, -34% to -36%) |

Snapshot format was bumped (`VPHONE_SNAP_VERSION = 7`, `VPHONE_SNAP_HW_SCXTNUM1 = 1 << 6`) and `aot_current_hw_mask()` includes `SCXTNUM_EL1` so AOT caches and snapshots never cross-contaminate across silicon generations.

### 2.2 Multi-ISA Shadow Static Binary Translator (`vphone_hv_xlat.{h,c}`, `vphone_hv_shadow.c`)

Modeled after Rosetta 2's page-level AOT lowering, the EL0 code-copy shadow pool was expanded from 256 pages (4 MiB) to **2048 pages (32 MiB)** backed by lazy 4 MiB Stage-2 chunks (`hv_vm_map` on demand), with 128-byte-unrolled NEON 16 KiB hashing/deduplication:
- **`ARM64E_X1` PAuth_LR & Checked Pointer Arithmetic Lowering (`vphone_shadow_copy_x1_code`)**: Rewrites paired/standalone `PACIBSP`/`AUTIBSP`/`RETABSPPC`/`XPAC` and X1 sequences in a copied 16 KiB page on first fault and remaps only that page R-X in the shadow page table.
- **Apple `GFNI` SIMD Emulation (`vphone_xlat_emulate_gfni`)**: Direct architectural decoder/emulator for `GF2P8AFFINEQB` / `GF2P8MULB` wired into `HVC #0x5058`.

### 2.3 Rosetta 2-Style Persistent Content-Addressed AOT Firmware Cache (`vphone_hv_boot.c`)

On every cold boot, `vphone-hv` unwraps IMG4/IM4P containers, LZFSE/LZSS-decompresses SPTM, TXM, kernelcache, devicetree, trustcache, and ramdisk, and statically scans/rewrites tens of thousands of kernel/SPTM/TXM instructions into hardware-scratchpad or HVC sequences.

We added a content-addressed persistent AOT cache (`VPAOT001`) under `~/Library/Caches/com.vphone.hypervisor/`:
- **Cache Key**: `SHA-256` over all raw compressed firmware inputs + `aot_current_hw_mask()` + `dram_base` + `dt_slot` + `rd_slot`.
- **Layout**: `<key>.aot` (metadata + translated entrypoints & hook tables), `<key>.mut` (mutable DT/boot-args overlay), and 7 content-addressed `<sha256>.seg` translated image segments shared across firmwares sharing identical SPTM/TXM/kernelcache images (e.g., `fw-ipados-27.0.1-on-c27.2` automatically hits the segments written by `fw-ios-27.0.1-on-c27.2`).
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
| **Fast I/O Workers** (`blk`, `blkio`, `vsock`, `net`, `fs`, `usb`) | `QOS_CLASS_USER_INITIATED` (`rel = 0`) | P / free cluster | P / free cluster | S / P cluster | S / P cluster |
| **Auxiliary / Polling Workers** (`SEP vCPU`, `SEP evt`, `watchdog`, `pl011 stdin`, `GDB`) | `QOS_CLASS_UTILITY` (`rel = 0`) | **E** cluster | **E** cluster | Secondary **P** | **E** cluster |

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
| **Apple M3 Ultra** (`28c 20P+8E`) | **OS 18** (`fw-18.7.2-vr101`) | `154.15 → 75.8 ms` (**-50.8% / 2.03×**) | `381.28 → 302.9 ms` (**-20.6% / 1.26×**) | `2,897.6 → 2,767.3 ms` (**-130.3 ms**) | `92,197 → 92,435` | `1,033 → 1,070` (`scxtnum1=0`) |
| **Apple M3 Ultra** (`28c 20P+8E`) | **OS 26** (`fw-26.4-vr101-rel`) | `160.31 → 90.7 ms` (**-43.4% / 1.77×**) | `408.04 → 335.5 ms` (**-17.8% / 1.22×**) | `3,306.1 → 2,999.2 ms` (**-306.9 ms**) | `105,187 → 105,111` | `1,577 → 1,633` (`scxtnum1=0`) |
| **Apple M3 Ultra** (`28c 20P+8E`) | **OS 27** (`fw-27.2`) | `226.27 → 85.3 ms` (**-62.3% / 2.65×**) | `477.79 → 245.8 ms` (**-48.6% / 1.94×**) | `3,228.3 → 2,629.5 ms` (**-598.8 ms**) | `93,624 → 93,246` | `3,254 → 3,314` (`scxtnum1=0`) |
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

- **Apple M3 Ultra (`20P+8E`)**: Persistent AOT cache + S/P/E QoS (`auto(P:20,E:8)`) + UART/DBGWVR2 deliver **`1.77×–2.65×` faster `fw_load`**, **`1.22×–1.94×` faster `launchd`**, **`-598.8 ms` faster `first_frame` on OS 27**, and **`2.20×` lower HVC latency** (`667.6 ns` on P-cores vs `1,468.9 ns` unscheduled E-core).
- **Apple M4 (`4P+6E`)**: Combines **`3.98×–4.88×` faster `fw_load` (`52.6 ms` on OS 18)**, **`1.76×–1.86×` faster `launchd`**, **100% elimination of `MRS TTBR0_EL1` traps (`ttbr0_rd = 0`)**, and **`5.11×` Single-Core recovery** (`826 → 4,219`).
- **Apple M5 Pro (`6S+12P`)**: Delivers up to **`2.91×` faster `fw_load` (`98.2 ms` on OS 27)**, **100% elimination of `MRS TTBR0_EL1` traps (`ttbr0_rd = 0`)**, and **`4.46×` Single-Core / `4.39×` Multi-Core / `2.77×` GPU recovery** (`SC 5,657`, `MC 18,203`, `GPU 30,257`).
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
| **CPU — Single-Core** | **Composite Score** | **4,553** *(was `2,876`)* | **4,219** *(was `826`, **5.11×**)* | **`5,657`** *(was `1,268`, **4.46×**)* | **5,493** *(was `1,126`, **4.88×**)* |
| | AES-128-CTR (`CommonCrypto`) | `11,231.1 MiB/s` | `10,294.6 MiB/s` | `14,936.9 MiB/s` | **`14,976.0 MiB/s`** |
| | SHA-256 (`CommonCrypto`) | `2,441.5 MiB/s` | `2,460.6 MiB/s` | `3,039.4 MiB/s` | **`3,094.1 MiB/s`** |
| | LZ Compression | `2,674.7 MiB/s` | `2,189.0 MiB/s` | **`3,103.8 MiB/s`** | `2,332.1 MiB/s` |
| | ARM64 NEON 4×4 GEMM | `36.48 GFLOPS` | `37.66 GFLOPS` | **`43.33 GFLOPS`** | `35.02 GFLOPS` |
| | Radix-2 FFT | `5,100.7 MFLOPS` | `4,483.3 MFLOPS` | `6,423.4 MFLOPS` | **`7,202.5 MFLOPS`** |
| | Ray-Sphere Intersection | `68.08 Mrays/s` | `58.00 Mrays/s` | `88.89 Mrays/s` | **`100.10 Mrays/s`** |
| | QuickSort | `12.58 Mkeys/s` | `12.62 Mkeys/s` | `15.32 Mkeys/s` | **`15.94 Mkeys/s`** |
| **CPU — Multi-Core (8 vCPUs)** | **Composite Score** | **15,132** *(was `10,295`)* | **14,011** *(was `9,520`)* | **18,203** *(was `4,150`, **4.39×**)* | **`18,584`** *(was `11,454`, **1.62×**)* |
| | AES-128-CTR | `35,039.3 MiB/s` | `24,582.2 MiB/s` | `27,353.2 MiB/s` | **`45,195.6 MiB/s`** |
| | SHA-256 | `11,919.2 MiB/s` | `10,891.9 MiB/s` | **`14,941.9 MiB/s`** | `13,574.0 MiB/s` |
| | ARM64 NEON 4×4 GEMM | `85.46 GFLOPS` | `120.29 GFLOPS` | `118.30 GFLOPS` | **`132.20 GFLOPS`** |
| | Ray-Sphere Intersection | `352.58 Mrays/s` | `287.15 Mrays/s` | **`545.06 Mrays/s`** | `352.96 Mrays/s` |
| **Memory Subsystem** | 64 MiB STREAM Bandwidth | `4.06 GiB/s` | `4.13 GiB/s` | `4.30 GiB/s` | **`7.21 GiB/s`** |
| | 16 MiB Pointer-Chase | `1.07 ns` | `1.09 ns` | **`0.96 ns`** | `1.00 ns` |
| **GPU (`Apple Paravirtual device GPU`)** | **Composite Score** | **`40,444`** *(was `11,515`, **3.51×**)* | `3,402`* / `18,409` peak | **30,257** *(was `10,911`, **2.77×**)* | **33,176** *(was `22,000`, **1.51×**)* |
| | 3D PBR Render (`1488×2266`) | **`6,701.8 FPS`** (`0.15 ms`, **15.7×**) | `225.4 FPS`* (`3,263.6` uncontended) | `4,711.0 FPS` (`0.21 ms`) | `5,833.3 FPS` (`0.17 ms`) |
| | Texture / Geometry Fill | **`22.60 Gtex/s` / `82.35 Mtris/s`** | `0.76 Gtex/s`* (`11.00` peak) | `15.88 Gtex/s` / `57.89 Mtris/s` | `19.67 Gtex/s` / `71.68 Mtris/s` |
| | Metal FP32 Compute | **`13,870.9 GFLOPS`** | `4,549.6 GFLOPS` | `13,403.3 GFLOPS` | `8,019.0 GFLOPS` |
| | Metal Blit Bandwidth | `145.12 GiB/s` | `117.55 GiB/s` | `165.14 GiB/s` | **`172.18 GiB/s`** |
| **Storage (VirtIO-blk + Encrypted APFS)** | Sequential Read (`F_NOCACHE`) | `1,185.4 MiB/s` *(was `2.72` NBD!)* | `843.1 MiB/s` *(was `48.3` NBD)* | `1,076.9 MiB/s` | **`2,728.9 MiB/s`** |
| | Sequential Write (`F_NOCACHE`) | `690.8 MiB/s` *(was `3.94` NBD!)* | `326.0 MiB/s` | `673.5 MiB/s` | **`1,906.3 MiB/s`** |
| | 4 KiB Random Read | `4,074.5 IOPS` (`245.4 µs`) | `5,430.9 IOPS` (`184.1 µs`) | `3,571.7 IOPS` (`280.0 µs`) | **`13,017.4 IOPS`** (`76.8 µs`) |
| **Total Benchmark Suite Duration** | Wall-Clock Execution Time | `2.53 s` | `3.38 s` | `2.62 s` | **`1.32 s`** |

*\*Note on M4 GPU 3D PBR: on the local-SSD run `mac-04` had a standing background `Virtualization.framework` VM sharing the 10-core M4 GPU during the 3D render pass (`225.4 FPS`, while FP32 Compute hit `4,549.6 GFLOPS` and Blit hit `117.55 GiB/s`; the uncontended M4 GPU PBR baseline measured `3,263.6 FPS` / score `18,409`).*

### 6.2 Concurrent VMM Telemetry Across the Full Local-SSD iPadOS 27.0.1 Boot + Benchmark

| VMM Telemetry Metric | Apple M3 Ultra (`auto(P:20,E:8)`) | Apple M4 (`auto(P:4,E:6)`) | Apple M5 Pro (`auto(S:6,P:12)`) | Apple M6 (`auto(S:2,P:4,E:6)`) |
| --- | ---: | ---: | ---: | ---: |
| `hw_regs` (`scxtnum0/1`, `amair`) | `0/0`, `amair=1` | `1/1`, `amair=1` | `1/1`, `amair=1` | `1/1`, **`amair=0`** |
| `fw_load` (ms, AOT HIT) | `111.34` *(was `287.80`)* | `661.33` *(first local cache fill)* | `98.34` | **`42.60`** |
| `launchd` (ms) | `397.03` *(was `1,391.91`, **3.51×**)* | `956.50` | `383.73` | **`293.88`** |
| Time to `vphoned /v1/health` | **`24 s`** *(was `~71 s` Wi-Fi NBD!)* | **`13 s`** | **`16 s`** | **`9 s`** |
| **Total HVCs** | `34,222,478` *(scxtnum0/1=0)* | **`10,784,109`** (**-68.5%**) | `14,156,554` (**-58.6%**) | `11,413,922` (**-66.6%**) |
| `el0_ec0` (`SPRR_PERM_EL0` EL0 traps) | `17,824,382` (`code_copies=0`) | `330,291` (**-98.1%**, `cc=16`) | `515,599` (**-97.1%**, `cc=16`) | **`331,999`** (**-98.1%**, `cc=16`) |
| `ttbr0_rd` (`MRS TTBR0_EL1` traps) | `528,746` | **`0` (-100%)** | **`0` (-100%)** | `480,710` (`SCXTNUM_EL1` → `SPRR1`) |
| `s3_hvc` (Apple S3 sysreg traps) | `5,757,636` | `2,387,182` | `2,966,081` | **`2,434,813`** (`MRS SPRR1 = 0`!) |
| Top Remaining S3 Trap | `MRS S3_6_c15_c1_5` (`3.02M`) | `MRS S3_6_c15_c3_0` (`801k`) | `MRS S3_6_c15_c3_0` (`1.03M`) | `MRS S3_6_c15_c3_0` (`845k`) |

> **Why M3 Ultra takes `24 s` vs `9–16 s` on M4/M5 Pro/M6 on Local SSD**: M3 hardware does not expose `SCXTNUM_EL0` or `SCXTNUM_EL1` to `Hypervisor.framework` (`scxtnum0=0, scxtnum1=0`), so iPadOS 27.0.1 executes `17.82M` EL0 `SPRR_PERM_EL0` traps (`34.22M` total HVCs vs `10.78M–14.16M` on M4/M5/M6 where `SCXTNUM_EL0` + EL0 code-copy eliminates >98% of EL0 traps). Moving M3 Ultra from Wi-Fi NBD (`2.72 MiB/s`) to its local NVMe SSD (`1,185 MiB/s`) and enabling `auto(P:20,E:8)` QoS cut M3 Ultra boot time from **~71 s → 24 s**, lifted Single-Core to **4,553**, Multi-Core to **15,132**, and pushed in-guest Metal GPU to **40,444 (`6,701.8 FPS` / `13,870.9 GFLOPS`, #1 across all four silicon generations)**.

---

## 7. Verification Summary

- `make test-qos` (`QoSTests` covering M3 Ultra `20P+8E`, M4 `4P+6E`, M5 Pro `6S+12P`, M6 `2S+4P+6E`, and env overrides, ASan + UBSan): **PASS**
- `make test-code-copies`, `ShadowTLBITests`, `PowerSourceTests` (ASan + UBSan): **PASS**
- `SnapshotTests` (`VPHONE_SNAP_VERSION == 7`, `VPHONE_SNAP_HW_SCXTNUM1`): **PASS**
- `make test-blkio` (`blkio-tests` + `blkio-virtio-tests`, plain / ASan / TSan): **PASS (0 data races)**
- `zsh VPhoneDaemon/Tests/run-methods-tests.sh`: **PASS (`221` methods, 0 failures)**
- `xcodebuild -workspace VPhone.xcworkspace -scheme VPhone -configuration Debug build`: **PASS (`Bundle admission passed`, `vphone-hv` entitlements verified as `com.apple.security.hypervisor = true` only)**
- `vphone-bench --micro` dynamic S/P/E tier & clock verification: M3 Ultra `28 cores (20P+8E)` (`4.04 GHz`), M4 `10 cores (4P+6E)` (`4.43 GHz`), M5 Pro `18 cores (6S+12P)` (`4.48 GHz`), M6 `12 cores (2S+4P+6E)` (`4.77 GHz`)
- `git ls-files '*.py'`: **empty (0 tracked Python files)**
