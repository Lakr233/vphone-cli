[SIP-Free `Hypervisor.framework` Trap-and-Emulate Verification for `vphone600` (`OpenAVB` + `OpenSEP` + `LLB` + `SPTM` + `TXM` + `kernelcache.research.vphone600` -> `arm64e` `EL0` `launchd`)](../sip_free_hypervisor_vphone600_verification.md)

# Experiments 7 and 8

## Experiment 7: Phase 3 Unified Flagship VMM (`--smp 2` Multi-Core XNU + `OpenSEP` -> `SEPOS` + `AppleSEPBooter` Live AKF Pop + Pure VirtIO-blk APFS Root Mount)

Phase 3 executed three parallel engineering tracks and merged all three into the unified `~/vphone-nextgen-verify/vphone_sptm_vmm.c` (`-Wall -Wextra -Werror -O2`, zero warnings, Full SIP `enabled`, `com.apple.security.hypervisor` only):

### 1. Track 1 — True 2-Core AP SMP (`--smp 2`) Running `SPTM -> TXM -> XNU -> arm64e launchd`
- **Per-Core Virtualization Architecture**: Moved `hv_vcpu_t`, `gxf_state_t`, and per-CPU `Shadow TTBR0` translation arenas (`SHADOW_BASE + cpu_id * SHADOW_SIZE`) into thread-local `vphone_ap_cpu_t` contexts (`__thread t_cpu`), pre-creating `cpu0` (`MPIDR=0x80000000`, `GICR=0x10010000`) and `cpu1` (`MPIDR=0x80000001`, `GICR=0x10030000`) before AP start and dispatching `PSCI_CPU_ON` (`0xC4000003`) through `vphone_smp_handle_psci()`. Confirmed zero `S3_5_c15_*` Fast IPI accesses (XNU uses native GICv3 SGIs between `cpu0` and `cpu1`).
- **Complete `SPRR_PERM_EL0` Banking Fix**: Restoring `sprr_perm_el0 = normal_sprr_perm_el0` on `GEXIT`, returning `normal_sprr_perm_el0` on unguarded `EL1` `MRS`, and syncing `Shadow TTBR0` + `TLBI` on unguarded `EL1` `MSR S3_6_c15_c1_5` eliminated early `ReportCrash` userland faults — `restored_external [3]` and `driverkitd [4]` stayed alive cleanly through `CHECKPOINT MONITOR: [0x1180] create_ramdisk`.

### 2. Track 2 — `OpenSEP` -> Real Apple `SEPOS` (`TZ0`) & `AppleSEPManager` `RX_STATUS` Fix (`vphone_sep_sepos.{h,c}`)
- **Standalone Real Apple `SEPOS` Handoff (`test_sepos_handoff`, `p3_sepos.log`)**: Wrapped `fw/sep-firmware.im4p` (`3,293,262` B) in a manifestless DER `IMG4` container, drove `OpenSEP` through Phase-1/2 + opcode `0x06`, and proved `OpenSEP` transfers control to **real Apple `SEPOS` (`elfour`) at `0x06000000` (`TZ0`)**, where `SEPOS` enabled its Stage-1 MMU (`SCTLR_EL1=0xfc50f99d`, `TTBR1_EL1` at `0xffffffff00000000`), verified `CNTFRQ_EL0 == 24 MHz`, popped the `0xfe` shared boot-buffer (`CORE`/`CONS`/`PNIC`/`TRAC`) via 4x 32-bit AKF reads, and wrote live `elfour` output into AP shared DRAM (`26` AKF messages).
- **Root Cause & Fix for XNU `AppleSEPManager` Inbox Drain**: XNU's `AppleSEPManager` checks `RX_STATUS` (`0x3025001c`) **bits `[23:20]` (`0x00f00000`) for inbox message count** (not merely bit 17 `EMPTY == 0`). Returning `((count < 15 ? count : 15) << 20)` when `count > 0` with 4/8/16-byte FIFO latching enabled live XNU `AppleSEPManager` inbox consumption (`isv0:1`, `AppleSEPBooter::_bootAction: SEP status: 1`).

### 3. Track 3 — Pure PCIe VirtIO-blk APFS RootFS Boot (`--boot-disk`, Zero `RAMDisk`) & AES SPI 50 Priority Fix
- Wrapped `fw/ramdisk.raw` in a 4 KiB-aligned GPT `Apple_APFS` partition (`virtio_apfs_root.img`, `232,824,832` B) attached to VirtIO-blk `00:01.0`, fixed AES IRQ routing to check `GICD_ISENABLER1` bit 18 (`SPI 50`) before `GICD_ISENABLER2` bit 18 (`SPI 82`), and confirmed `7.0 TiB` free disk space + `/usr/bin/aea` + direct `updates.cdn-apple.com` / `mesu.apple.com` reachability on Mac Studio for local full-iOS IPSW provisioning.

### Verified Unified Runs (`vphone_sptm_vmm`, Full SIP Enabled, `com.apple.security.hypervisor` Only)

1. **Mode 1 — Dual-Core SMP Full Stack (`./vphone_sptm_vmm --smp 2 --wd 14`, `p3_final.log`, exit `0`, zero panics)**:
   - **SMP**: `cpu0` (`hvc=8,185,201`, `el0_obs=78,639`) + `cpu1` (`hvc=6,331,398`, `el0_obs=55,035`), total `14,516,599` HVCs, `961,382` `Shadow TTBR0` PTE translations, `21,209` `EL0` syscalls, `16` userland roots.
   - **PCIe / VirtIO-blk**: `[ PCI configuration end, bridges 1, devices 3 ]`, live VirtIO-blk GPT/APFS discovery on `disk0s1` (`56832` 4K blocks, `enhanced apfs is enabled`), `[INTEGRATION PCI] mmio=(R:965 W:339) msi=33 spi_fb=0`, `[AES IRQ] en1=0x1f0020 en2=0x70701 -> spi_id=50`.
   - **ParavirtualizedGraphics**: `IOSurfaceRootParavirtMapperInterface` + `IOMobileFramebufferLegacy::start`, `[INTEGRATION PG] mmio=(R:30 W:23) gfx=(R:28 W:17) iosfc=(R:2 W:6) spi48=0 spi49=10 png_rc=0`.
   - **Live SEP (`vphone_sep_sepos`)**: `[INTEGRATION SEP] mmio=(R:9 W:6 isv0:1) msgs=1 spi52=1 spi53=1`, `AppleSEPBooter::_bootAction: SEP status: 1`.
   - **Userland**: `md0s1 mount-complete` -> `libignition` -> `launchd` (PID 1) -> `restored_external [3]` (`CHECKPOINT MONITOR: [0x1180] create_ramdisk`) -> `driverkitd [4]` (zero `ReportCrash`).
2. **Mode 2 — Dual-Core Pure VirtIO-blk Disk Boot (`./vphone_sptm_vmm --smp 2 --boot-disk --wd 14`, `p3_final_disk.log`, exit `0`, zero `RAMDisk`)**:
   - `Got boot device = ... vphone-blk0 Media ...` -> `BSD root: disk0s1` -> `apfs_log_op_with_proc: disk1s1 mount-complete volume ramdisk` over **`61` hardware GICv3 MSI-X VirtIO-blk interrupts (`spi_fb=0`)**, halting cleanly at the expected unsealed-volume `bsd_init.c:979` root-hash check (`is_root_hash_authentication_required`).

---

## Experiment 8: `VPhoneHypervisor/` Production Architecture, O(1) Shadow MMU, and Multi-Generation Matrix

The prototype C/Objective-C sources (`7,635` LOC across 12 files) were consolidated into a standalone, zero-dependency, zero-warning (`-Wall -Wextra -Werror -O2`) `VPhoneHypervisor/` directory signed strictly with `com.apple.security.hypervisor = true` (`3,723` LOC across 7 source files, **-51.2% LOC**).

### 1. Code Consolidation & Performance Optimizations

| Module | Before (LOC) | After (LOC) | Delta | Key Optimization / Architectural Improvement |
| --- | ---: | ---: | ---: | --- |
| Core VMM + Firmware + DT (`vphone_hv_main.c`, `vphone_hv_fw.c`, `vphone_hv.h`) | 2,834 | 1,468 | -48.2% | 100% dynamic Mach-O `LC_SEGMENT_64` / `LC_UNIXTHREAD` loader; auto DER `IMG4`/`IM4P` + LZFSE/LZSS unwrap; dynamic runtime `VBAR_GL1` hooking; generalized `handle_uncategorized` finder (`18.x` + `26.x` + `27.x`, `RELEASE` + `RESEARCH`); dynamic `random-seed` length; `boot_args.memSizeActual` (`+0x478`) |
| Shadow TTBR0 (`vphone_hv_shadow.c`) | (in core) | 254 | — | Per-vCPU O(1) dirty-VA incremental sync (`VPHONE_DIRTY_RING_SZ=16` via `TLBI VAE1IS`/`VALE1IS`) + 2048-bit `used_mask` populated-entry bitmap (`12.5 ns` vs `5,529.5 ns` synthetic **442.4x** speedup; **18.2x** real `iOS 27.0.1` `Disk.cow.img` HVC throughput speedup; **6.7x–220x** fewer full shadow scans) |
| VirtIO-PCI (`vphone_hv_pci.c`) | 1,733 | 798 | -54.0% | Compact ECAM + BAR + MSI-X/PBA + INTx fallback + Modern VirtIO 1.0 `blk`/`vsock`/`net` |
| OpenSEP / SEPOS + SMP/PSCI (`vphone_hv_sep.c`) | 2,560 | 887 | -65.4% | Unified OpenSEP/SEPOS coprocessor + 4-core AP SMP/PSCI; symmetric `SPI 52`/`53` `irq_en` gating; TZ0-internal IMG4 staging (`0x09800000`) + async `--sepos-preboot` with dynamic AP `GICD`/`GICR` relocation (`0x12000000`/`0x12010000`) isolating `SEPOS` `SEP_AIC` (`0x10000000`) |
| Metal GPU (`vphone_hv_gpu.m`) | 508 | 316 | -37.8% | macOS 27.2.1/27.3 `PGCreateDeviceWithDescriptor` + `PGMemoryMapDescriptor` + `PGIOSurfaceHostDevice` + unconditional on-demand `PGDisplay` PNG export |
| **Total** | **7,635** | **3,723** | **-51.2%** | Zero warnings (`-Werror`), zero `.py` files, zero Homebrew runtime dependencies |

### 2. Multi-Generation Apple Silicon & Multi-CloudOS P1–P4 Matrix (M3 Ultra / M4 / M5 Pro / M6 — 21/21 PASS)

All runs executed the exact final `VPhoneHypervisor` binary (`3,723` LOC, `com.apple.security.hypervisor` only) with bounded `--wd` watchdogs and zero stray processes left behind:

| Host Device (macOS / SIP) | Guest OS & Model | Mode / Flags | HVCs (Window) | Shadow (`full` / `va`) | Hardware Subsystems Verified | Result |
| --- | --- | --- | ---: | --- | --- | --- |
| **Apple M3 Ultra Mac Studio** (macOS 27.3 `26C62`, **Strict Full SIP `enabled`**) | CloudOS 26.4 `vphone600ap` (`iPhone99,11`) | `--smp 2 --png --wd 16` | 14,497,088 (16s) | 5,507 / 3,831 | `psci_on=1`, `launchd -> driverkitd + restored_external`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1 msgs=20` | **PASS** |
| **Apple M3 Ultra Mac Studio** (**Strict Full SIP**) | CloudOS 26.4 `vphone600ap` | `--smp 4 --png --wd 14` | 13,070,863 (14s) | 350 / 107 | **`psci_on=3` (4 AP + 1 OpenSEP = 5 vCPUs)**, `launchd.1`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1` | **PASS** |
| **Apple M3 Ultra Mac Studio** (**Strict Full SIP**) | CloudOS 26.4 `vphone600ap` | `--smp 2 --boot-disk --wd 14` | 660,937 (14s) | — | Pure PCIe VirtIO-blk APFS root mount (`disk0s1 -> disk1s1 mount-complete`, **61 MSI-X IRQs, `fb=0`**, zero RAMDisk) | **PASS** |
| **Apple M3 Ultra Mac Studio** (**Strict Full SIP**) | CloudOS 27.2 `24B115` `vresearch101ap` (`ComputeModule14,2`) | `--smp 2 --png --wd 16` | 14,743,082 (16s) | 2,972 / 1,884 | `ComputeModule14,2`, `launchd -> Restore environment starting. -> driverkitd`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1` | **PASS** |
| **Apple M3 Ultra Mac Studio** (**Strict Full SIP**) | CloudOS 26.4 `vphone600ap` | `--smp 2 --sepos-preboot --png --wd 16` | 17,889,260 (16s) | 54,860 / 17,923 | **Concurrent live `SEPOS` in `TZ0` (`tz0=1 pc=0xffffffff00007b24 msgs=25`)** + `psci_on=1` + `restored_external[3]`, `png_rc=0 (43K)` | **PASS** |
| **Apple M3 Ultra Mac Studio** (**Strict Full SIP**) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 2 --sepos-preboot --png --wd 16` | 19,220,142 (16s) | 51,898 / 16,397 | **Concurrent live `SEPOS` in `TZ0` (`tz0=1 pc=0xffffffff000078e8 msgs=25`)** + `psci_on=1` + `driverkitd[4]` + `restored_external[3]`, `png_rc=0 (43K)` | **PASS** |
| **Apple M4 Mac mini** (10-core / 16 GiB, macOS 27.2.1 `26B131`, **Strict Full SIP `enabled`**, CLT-only) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 2 --png --wd 16` | 16,760,615 (16s) | 6,168 / 4,473 | `psci_on=1`, `launchd -> restored_external[3] + driverkitd[4]`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1 msgs=20` | **PASS** |
| **Apple M4 Mac mini** (**Strict Full SIP**, CLT-only) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 4 --png --wd 14` | 13,877,841 (14s) | 276 / 68 | **`psci_on=3` (5 concurrent vCPUs)**, `launchd.1`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1` | **PASS** |
| **Apple M4 Mac mini** (**Strict Full SIP**, CLT-only) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 2 --sepos-preboot --png --wd 16` | 20,336,878 (16s) | 53,452 / 16,109 | **Concurrent live `SEPOS` in `TZ0` (`tz0=1 pc=0xffffffff000078e8 msgs=25`)** + `restored_external[3]` + `driverkitd[4]`, `png_rc=0 (43K)` | **PASS** |
| **Apple M4 Mac mini** (**Strict Full SIP**, CLT-only) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 2 --disk test_disk.img --png --wd 16` | 19,192,705 (16s) | 53,244 / 16,112 | **VirtIO-blk PCIe hardware MSI-X (`mmio=(905/312) msi=6 fb=0`)** + `restored_external[3]` + `driverkitd[4]`, `png_rc=0 (43K)` | **PASS** |
| **Apple M5 Pro** (18-core / 64 GiB, macOS 27.3 `26C62`, **Strict Full SIP `enabled`**) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 2 --png --wd 16` | 14,200,822 (16s) | 2,929 / 1,852 | `psci_on=1`, `launchd -> Restore environment starting.`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1 msgs=20` | **PASS** |
| **Apple M5 Pro** (**Strict Full SIP**) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 4 --png --wd 14` | 11,558,884 (14s) | 253 / 67 | **`psci_on=3` (5 concurrent vCPUs)**, `launchd.1`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1` | **PASS** |
| **Apple M5 Pro** (**Strict Full SIP**) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 2 --sepos-preboot --png --wd 16` | 15,763,308 (16s) | 2,895 / 1,883 | **Concurrent live `SEPOS` in `TZ0` (`tz0=1 pc=0xffffffff000078e8 msgs=25`)** + `launchd -> driverkitd`, `png_rc=0 (43K)` | **PASS** |
| **Apple M5 Pro** (**Strict Full SIP**) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 2 --disk test_disk.img --png --wd 16` | 13,679,349 (16s) | 2,973 / 1,893 | **VirtIO-blk PCIe hardware MSI-X (`mmio=(905/312) msi=6 fb=0`)** + `driverkitd` + `restored_external`, `png_rc=0 (43K)` | **PASS** |
| **Apple M5 Pro** (**Strict Full SIP**) | Full iOS 27.0.1 (`24A446` `j410ap`/`iPad16,1`) `Disk.cow.img` | `--smp 2 --dram-mb 4096 --boot-disk --png --wd 30` | 26,326,556 (30s) | 2,099 / 305 | **18.2x HVC throughput speedup** (`878K/s`); **1,343 VirtIO-blk MSI-X IRQs (`fb=0`)**; APFS `disk1s1` (`System`) + `disk1s5` (`Preboot`) -> `libignition -> dyld[1]`, `png_rc=0 (43K)`, 0 panics | **PASS** |
| **Apple M6 Mac** (macOS 27.2.1 `26B131`) | CloudOS 26.4 `vphone600ap` | `--smp 2 --png --wd 16` | 16,478,331 (16s) | 37,765 / 11,426 | `psci_on=1`, `launchd -> driverkitd[4] + restored_external[3]`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1` | **PASS** |
| **Apple M6 Mac** (macOS 27.2.1) | CloudOS 26.4 `vphone600ap` | `--smp 4 --png --wd 14` | 12,905,303 (14s) | 237 / 69 | **`psci_on=3` (5 concurrent vCPUs)**, `launchd.1`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1` | **PASS** |
| **Apple M6 Mac** (macOS 27.2.1) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 2 --png --wd 16` | 19,969,042 (16s) | 53,638 / 18,315 | `ComputeModule14,2`, `launchd -> driverkitd[4] + restored_external[3]`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1` | **PASS** |
| **Apple M6 Mac** (macOS 27.2.1) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 4 --png --wd 14` | 13,583,378 (14s) | 270 / 67 | **`psci_on=3` (5 concurrent vCPUs)**, `launchd.1`, `PG spi49=10 png_rc=0 (43K)`, `SEP isv0=1` | **PASS** |
| **Apple M6 Mac** (macOS 27.2.1) | CloudOS 26.4 `vphone600ap` | `--smp 2 --sepos-preboot --png --wd 16` | 22,797,221 (16s) | 84,722 / 24,812 | **Concurrent live `SEPOS` in `TZ0` (`tz0=1 pc=0xffffffff00007b24 msgs=25`)** + `driverkitd[4]` + `restored_external[3]`, `png_rc=0 (43K)` | **PASS** |
| **Apple M6 Mac** (macOS 27.2.1) | CloudOS 27.2 `24B115` `vresearch101ap` | `--smp 2 --sepos-preboot --png --wd 16` | 19,459,491 (16s) | 17,207 / 13,313 | **Concurrent live `SEPOS` in `TZ0` (`tz0=1 pc=0xffffffff000078e8 msgs=25`)** + `driverkitd[4]` + `restored_external[3]`, `png_rc=0 (43K)` | **PASS** |

### 3. Expanded Cross-Generation CloudOS & Kernel Variant Matrix (Apple M5 Pro, Strict Full SIP `enabled` — 12/12 PASS)

To validate zero-hardcoded-offset portability across **three major Apple OS generations (`18.x`, `26.x`, `27.x`)**, both virtual boards (`vphone600ap` and `vresearch101ap`), and both **`RELEASE`** and **`RESEARCH`** kernels/TXMs, 12 additional builds were tested under Strict Full SIP on Apple M5 Pro:

| Guest Release | Board (`DeviceTree`) | Variant (Kernel + TXM) | Mode / Flags | HVCs (Window) | Verified Subsystems | Result |
| --- | --- | --- | --- | ---: | --- | --- |
| **CloudOS 18.7.2 (`22H43`)** | `vresearch101ap` | `RESEARCH` | `--smp 2 --png --wd 14` | 10,489,108 (14s) | `psci_on=1`, `launchd -> Restore environment starting. -> driverkitd + restored_external`, `PG spi49=10 png_rc=0`, `SEP isv0=1` | **PASS** |
| **CloudOS 18.7.2 (`22H43`)** | `vresearch101ap` | `RESEARCH` | `--smp 2 --sepos-preboot --png --wd 16` | 14,436,364 (16s) | **Live `SEPOS` in `TZ0` (`tz0=1 pc=0xffffffff00006ae0 msgs=25`)** + `launchd -> Restore environment starting.`, `png_rc=0` | **PASS** |
| **CloudOS 18.7.2 (`22H43`)** | `vresearch101ap` | **`RELEASE`** | `--smp 2 --png --wd 16` | 11,988,898 (16s) | Unmodified `RELEASE` kernel + `RELEASE` TXM -> `launchd -> driverkitd`, `PG spi49=10 png_rc=0`, `SEP isv0=1` | **PASS** |
| **CloudOS 26.1 (`23B85`)** | `vphone600ap` | **`RELEASE`** | `--smp 2 --png --wd 16` | 9,754,496 (16s) | `RELEASE` kernel + TXM -> `launchd -> driverkitd[4] + restored_external[3]`, `PG spi49=10 png_rc=0`, `SEP isv0=1` | **PASS** |
| **CloudOS 26.1 (`23B85`)** | `vresearch101ap` | **`RELEASE`** | `--smp 2 --png --wd 16` | 8,150,189 (16s) | `RELEASE` kernel + TXM -> `launchd -> Restore environment starting. -> driverkitd`, `PG spi49=10 png_rc=0` | **PASS** |
| **CloudOS 26.4 (`23E5207q`)** | `vphone600ap` | `RESEARCH` | `--smp 2 --wd 16` | 11,902,613 (16s) | `launchd -> Restore environment starting. -> driverkitd`, `PG spi49=10`, `SEP isv0=1` | **PASS** |
| **CloudOS 26.4 (`23E5207q`)** | `vphone600ap` | **`RELEASE`** | `--smp 2 --wd 16` | 10,177,732 (16s) | `RELEASE` kernel + TXM -> `launchd -> Restore environment starting.`, `PG spi49=10`, `SEP isv0=1` | **PASS** |
| **CloudOS 26.4 (`23E5207q`)** | `vresearch101ap` | `RESEARCH` | `--smp 2 --wd 16` | 9,677,820 (16s) | `launchd -> Restore environment starting.`, `PG spi49=10`, `SEP isv0=1` | **PASS** |
| **CloudOS 26.4 (`23E5207q`)** | `vresearch101ap` | **`RELEASE`** | `--smp 2 --wd 16` | 10,980,058 (16s) | `RELEASE` kernel + TXM -> `launchd -> Restore environment starting.`, `PG spi49=10`, `SEP isv0=1` | **PASS** |
| **CloudOS 26.6 (`23G71`)** | `vresearch101ap` | `RESEARCH` | `--smp 2 --png --wd 16` | 12,601,371 (16s) | `launchd -> Restore environment starting.`, `PG spi49=10 png_rc=0`, `SEP isv0=1` | **PASS** |
| **CloudOS 26.6 (`23G71`)** | `vresearch101ap` | `RESEARCH` | `--smp 2 --sepos-preboot --png --wd 16` | 14,929,616 (16s) | **Live `SEPOS` in `TZ0` (`tz0=1 pc=0xffffffff00007c14 msgs=25`)** + `launchd -> Restore environment starting.`, `png_rc=0` | **PASS** |
| **CloudOS 27.2 (`24B115`)** | `vresearch101ap` | **`RELEASE`** | `--smp 2 --wd 16` | 11,397,279 (16s) | Unmodified `RELEASE` kernel + `RELEASE` TXM -> `launchd -> Restore environment starting.`, `PG spi49=10`, `SEP isv0=1` | **PASS** |

### 4. Bugs Discovered & Fixed During Matrix Testing
1. **CloudOS 18.7.2 (`22H43`) `/chosen/random-seed` Length (`64` vs `256` bytes)**: iOS 18 SPTM (`copy_and_clear_random_seed`) asserts that `/chosen/random-seed` matches its 64-byte DeviceTree placeholder, whereas iOS 26/27 use 256 bytes. Preserving the DeviceTree's existing `random-seed` / `cl4-entropy` lengths via `vphone_dt_prop_len()` enabled seamless zero-hardcoding boots across CloudOS 18.x, 26.x, and 27.x.
2. **CloudOS 27.2 (`24B115`) `boot_args.memSizeActual` (`+0x478`) & `handle_uncategorized` Instruction Scheduling**: CloudOS 27.2 asserts `boot_args.memSizeActual == dram-size` at `arm_init_sptm.c:1172` and schedules an extra instruction between `mov w2, #2` and `bl exception_triage; brk #1`. Populating `+0x478` and matching `BL; BRK #1` with the register setup within 64 bytes restored 100% dynamic boot across CloudOS 18.7.2, 26.1, 26.4, 26.6, 27.2, and iOS 27.0.1 (both `RELEASE` and `RESEARCH` builds).
3. **Concurrent `SEPOS` (`TZ0`) vs AP `GICD` MMIO Collision (`0x10000000`)**: On entering `TZ0`, real Apple `SEPOS` zeros its `SEP_AIC` register window at `0x10000000..0x10010000`, colliding directly with the shared VM's `hv_gic` distributor (`GICD = 0x10000000`) and wiping AP interrupt routing. Dynamically relocating AP's `GICD`/`GICR` to `0x12000000`/`0x12010000` (both in `hv_gic_config` and DeviceTree `compatible = "*gicv3*"` `reg`), staging `sep-firmware` inside `TZ0` (`0x09800000`), starting `--sepos-preboot` lazily after `AppleARMGICv3` probes redistributors, and symmetrically gating `SPI 52` on `irq_en` bit 4 enabled concurrent live `SEPOS` in `TZ0` alongside dual-core XNU `launchd` (`14–23M` HVCs in 16s, zero panics) across CloudOS 18.7.2, 26.4, 26.6, and 27.2.
4. **Unconditional On-Demand `--png` Export**: Removed the `frames > 0` guard in `vphone_hv_main.c` so `--png` always invokes `vphone_pg_save_png()` on demand and logs `png_rc=0`.
