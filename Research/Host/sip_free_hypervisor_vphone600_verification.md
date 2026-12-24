# SIP-Free `Hypervisor.framework` Trap-and-Emulate Verification for `vphone600` (`OpenAVB` + `OpenSEP` + `LLB` + `SPTM` + `TXM` + `kernelcache.research.vphone600` -> `arm64e` `EL0` `launchd`)

## Summary

To validate whether the native `vresearch1` / `vphone600` boot chain (`OpenAVB` + `OpenSEP` + Apple iOS 27 `LLB`/`iBoot` + `sptm.vresearch1.release` + `txm.iphoneos.research` + `kernelcache.research.vphone600` + `arm64e` userland) can run on macOS **with full System Integrity Protection (`csrutil status: enabled`) and only the public `com.apple.security.hypervisor` entitlement**—without `Virtualization.framework` `PV=3` (`CSR_ALLOW_RESEARCH_GUESTS`), without `amfid` allowlisting, and without replacing XNU—we built and executed five live verification prototypes on a stock **Apple M3 Ultra Mac Studio (macOS 27.3 `26C62`, 28 cores, 96 GiB RAM, Full SIP enabled)**.

All five stages succeeded, culminating in **Experiment 5 (`vphone_sptm_vmm.c`) booting the complete unmodified Apple `sptm.vresearch1.release` (`GL1`/`GL2`) -> `txm.iphoneos.research` (`GL0`) -> `kernelcache.research.vphone600` (`EL1`) -> APFS Ramdisk (`md0s1`) -> PAC-signed `arm64e` `EL0` userland (`libignition`, `/sbin/launchd` PID 1, `xpcproxy`, `restored_external` PID 3, `driverkitd` PID 4, `ReportCrash` PID 6)** under Full SIP:

1. **`vphone600` (`vresearch1`) is already a standard `GICv3` + `PL011` + `PCIe VirtIO` + `ParavirtualizedGraphics` (`vmapple1`) platform**, not an `Apple AIC` platform. Public `hv_gic_create()` natively supports `vphone600ap`'s exact `GICD = 0x10000000`, `GICR = 0x10010000`, and `GICM = 0x1fff0000` (MSI SPI `[64..128)`) addresses under Full SIP once `HV_SYS_REG_MPIDR_EL1` (`0x80000000`) is set on the vCPU.
2. **Real Apple `SPTM` (`GL1`) and `TXM` (`GL0`) execute natively on a single `hv_vcpu` via lightweight `HVC` instruction translation and register banking (~720 ns/trap, ~1.39M traps/sec/core)**:
   - Guarded transitions (`genter`, `gexit`, guarded `eret`, `TXM` `svc`) and `S3_*_c15_*` registers (`GXF_*`, `SPRR_*`) trap cleanly to the host C VMM, banking `EL1` vs `GL1` exception registers (`VBAR`, `SP`, `ELR`, `SPSR`, `ESR`, `FAR`) and reflecting asynchronous hardware GICv3 interrupts (`PPI 27` virtual timer, `SPI 50` AES) across `GL1`/`GL0` <-> `EL1` via 16-slot `VBAR_GL1` entry hooks.
3. **Non-SPRR `Hypervisor.framework` vCPUs (`ID_AA64MMFR3_EL1 = 0`) run real `SPTM`-managed `arm64e` `EL0` userland at native hardware speed via a VMM `Shadow TTBR0` page-table translator**:
   - Kernel (`EL1`), `SPTM` (`GL1`), and `TXM` (`GL0`, mapped into `EL1t` with virtualized `PSTATE.PAN = 1` and hardware `PAN = 0` / `EPAN = 0`) execute directly on `SPTM`'s unmodified `TTBR1_EL1` page tables.
   - Userland (`EL0`) tasks use a dedicated VMM shadow page-table aperture (`0x100000000`, preserving 16-bit `TTBR0_EL1[63:48]` ASIDs and leaving `SPTM`'s DRAM page tables 100% untouched) that translates Apple's 4-bit SPRR `EL0` permission nibbles (`SPRR_PERM_EL0`, including runtime `dyld` `MSR S3_6_c15_c1_5` RO <-> RW flips) into architectural ARMv8 `{UXN, PXN, AP[2:1]}` attributes.

---

## Test Environment

- **Host**: Apple M3 Ultra Mac Studio (`T6031`, 28 CPU cores, 96 GiB RAM)
- **OS**: macOS 27.3 (`26C62`, Darwin 27.3.0)
- **SIP**: `System Integrity Protection status: enabled.` (unmodified, zero `sudo`)
- **Entitlement**: Ad-hoc signed with **only** `<key>com.apple.security.hypervisor</key><true/>`
- **Target Firmware (`vphone600ap` / `vresearch101`, Build `24A446` / `23E5207q`)**:
  - `OpenAVB.bin` (`460,057 B`) & `OpenSEP.bin` (`147,512 B`)
  - `LLB.vresearch101.RELEASE.im4p` (`740,704 B` raw)
  - `DeviceTree.vphone600ap.im4p` (`68,480 B` raw)
  - `sptm.vresearch1.release.im4p` (`1,146,912 B` raw)
  - `txm.iphoneos.research.im4p` (`442,400 B` raw)
  - `kernelcache.research.vphone600` (`43,368,448 B` raw, `332,218` `DYLD_CHAINED_PTR_64_KERNEL_CACHE` fixups)
  - `094-39914-031.dmg` (`232,783,872 B` raw APFS Restore Ramdisk) & `094-39914-031.dmg.trustcache` (`7,944 B` raw static TrustCache)

---

## Experiment 1: Hardware Trap Matrix & Latency Benchmark (`hv_probe` / `hv_probe2`)

| Operation / Register | Guest EL1 (`el2_enabled=0`) | Guest EL2 (`el2_enabled=1`) | Emulation Path (Full SIP) |
| --- | --- | --- | --- |
| `hv_vm_config_set_el2_enabled(true)` | N/A | Supported (`0x0`) | Native hardware nested EL2 (`FEAT_NV2`) |
| `hv_gic_create(0x10000000, 0x10010000)` | Supported (`0x0`) | — | Native hardware `GICv3` + MSI (`0x1fff0000`) |
| `MRS/MSR S3_*_c15_*` (without `hv_gic`) | Exits to VMM (`EC=0x18`, except `c8_0`) | Guest `VBAR_EL2` (`EC=0x00`) | Direct `EC=0x18` trap |
| `MRS/MSR S3_*_c15_*` (**with `hv_gic` active**) | Guest `VBAR_EL1` (`EC=0x00`) | — | Load-time rewrite `-> HVC #(0x8000 \| idx<<5 \| Rt)` |
| `MRS/MSR ICC_*_EL1` (`S3_0_c12_*` with `hv_gic`) | Native hardware virtual GICv3 CPU IF | — | Zero-exit hardware GICv3 execution |
| `genter` / `gexit` (`0x00201420..24` / `400`) | Guest `VBAR_EL1` (`EC=0x00`) | Guest `VBAR_EL2` (`EC=0x00`) | Load-time rewrite `-> HVC #0x4740..60` |
| `HVC` (`EC=0x16`) / `SMC` (`EC=0x17`) | Exits to VMM | Exits to VMM (`SMC`) | Direct VMM trap (`720 ns/trap`) |

**Measured M3 Ultra Micro-Benchmarks (Full SIP)**:
- **VMM `HVC` / `MSR S3_*` round-trip latency**: `14.39 ms` for 20,000 traps -> **`720 ns / trap`** (~1.39M traps/s per core).
- **Stage-2 permission flip (`hv_vm_protect(16 KiB)`)**: `2.70 ms` for 10,000 calls -> **`270 ns / call`**.
- **Critical `hv_gic_create()` interaction**: Enabling `hv_gic_create()` changes `Hypervisor.framework`'s `HCR_EL2` / `HFGITR_EL2` routing so Apple IMPDEF `S3_*_c15_*` instructions inject `EC=0x00` into Guest `VBAR_EL1` instead of exiting with `EC=0x18`, while `S3_0_c12_*` (`ICC_*_EL1`) bind natively to the virtual GICv3 CPU interface. Translating only `CRn == 15` (`S3_*_c15_*`) sites in `SPTM-rx` and `BootKC-rx`/`bx` to `HVC` descriptors preserves zero-exit hardware `ICC_*_EL1` interrupt handling.

---

## Experiment 2: Dual-vCPU `OpenAVB.bin` (AP) + `OpenSEP.bin` (SEP) Live AKF Mailbox Handshake (`vphone_dual_vmm`)

Running `OpenAVB.bin` (`vCPU 0` at `0x00100000`) and `OpenSEP.bin` (`vCPU 1` at `0x02000000`) concurrently in a single unprivileged `hv_vm` process connected by a shared-memory AKF Mailbox MMIO handler at IPA `0x30250000`:

- `OpenSEP.bin` booted natively on `vCPU 1`, enabled its MMU, initialized the `0x30250000` mailbox, and sent its phase-1 startup event (`0x0000000100d200ff`, tag `0xd2`).
- `OpenAVB.bin` booted natively on `vCPU 0`, exchanged all **13 live AKF Mailbox messages** with `OpenSEP.bin`, and printed **`OpenBootROM: SEP bootstrap complete`** on the `0x20010000` console.

---

## Experiment 3: Real Apple iOS 27 `LLB.raw` (`iBoot`) + `OpenSEP.bin` + Native `hv_gic_create()` (`vphone_llb_sep`)

Loading unmodified Apple iOS 27 `LLB.vresearch101.RELEASE` (`740,704 B`) at IPA `0x7006c000` on `vCPU 0` alongside `OpenSEP.bin` on `vCPU 1` and native hardware `hv_gic_create(0x10000000, 0x10010000)`:

- `LLB.raw` booted cleanly in `EL1`, enabled its MMU, initialized `GICv3`, exchanged **21 live AKF Mailbox messages** with `OpenSEP.bin` (10x opcode `0x10` research seed stream -> 10x `0x74` `0xdeadbeef`), completed a `SimpleVirtio` block descriptor read, and cleanly issued `PSCI_VERSION` / `PSCI_SYSTEM_RESET`.

---

## Experiment 4: Direct `kernelcache.research.vphone600` Entry Without Real SPTM (`vphone_kc_boot`)

Entering `BootKC` `__TEXT_BOOT_EXEC` directly with stubbed `genter` responses executed 34 early SPTM calls (`x16 = 0xf, 0x12, 0xe`), completed `SecureDTInit()`, and halted at `arm_init_sptm.c:1047` (`Mismatch of ARM_LARGE_MEMORY in SPTM (0)/XNU (0x10)`), demonstrating that full XNU virtual memory bring-up (`pmap_bootstrap` + `TXM` code-signing) benefits dramatically from running **Apple's real `sptm.vresearch1.release` and `txm.iphoneos.research` binaries** rather than reimplementing SPTM's internal frame/page-table structures by hand.

---

## Experiment 5: Full Real `SPTM` (`GL1`) -> `TXM` (`GL0`) -> `XNU` (`EL1`) -> APFS Ramdisk -> `arm64e` `EL0` Userland (`launchd`) (`vphone_sptm_vmm`)

### Architecture (`~/vphone-nextgen-verify/vphone_sptm_vmm.c`)

1. **Contiguous `validate_region_order` Physical Memory Layout (`2 GiB` Guest DRAM at `0x80000000` + `128 MiB` VMM Shadow Aperture at `0x100000000`)**:
   - Constructed the exact ascending physical layout enforced by `sptm.vresearch1`'s `validate_region_order`:
     `TXM-ro -> TXM-rx -> TXM-bx -> TrustCache -> BootKC-rx -> BootKC-bx -> BootKC-ro -> BootKC-rs -> DeviceTree -> SPTM-ro -> SPTM-rx -> SPTM-rw`, followed by `SPTM-le`, `TXM-rw/le`, `BootKC-rw/le`, the `222 MiB` unwrapped APFS `RAMDisk` (`094-39914-031.dmg`), and `BootArgs` (`topOfKernelData = 0x94930000`).
   - Populated `/chosen/memory-map/TrustCache` with the `struct trust_cache_module1` header (`num_caches = 1, offset = 8`) wrapping `094-39914-031.dmg.trustcache` (`7,944 B`), `/chosen/nvram-proxy-data` with a valid 3-partition Adler-32 CHRP NVRAM bank (`"nvram"` + `"system"` + `"common"`), and `/defaults/pmap-io-ranges` with 24-byte `pmap_io_range_t` descriptors (`wimg` bit 29 set) covering `0x10000000..0x80000000`.

2. **Full `EL1 <-> GL1/GL0` State Banking & Asynchronous Interrupt Reflection**:
   - **Privilege mapping**: `XNU` runs in `EL1`, `SPTM` (`GL1`) runs in `EL1h` (`CPSR = 0x3c5`, banked `SP_GL1` and `VBAR_GL1`), `TXM` (`GL0`) runs in `EL1t` (`CPSR.M = 0x4`, `SP0`) with `SVC` rewritten to `HVC #(0x4800 + imm)` vectoring to `VBAR_GL1 + 0x400`, and `arm64e` userland (`launchd`, `xpcproxy`, daemons) runs natively in hardware `EL0` (`CPSR.M = 0x0`).
   - **Exception/Interrupt reflection across Guarded Mode**: On real Apple GXF silicon, asynchronous interrupts arriving during `GL1`/`GL0` execution populate `*_GL1` rather than `*_EL1`. In `vphone_sptm_vmm.c`, `genter`/`gexit` bank `ELR_EL1`, `SPSR_EL1`, `ESR_EL1`, `FAR_EL1`, `SP_EL1`, and `VBAR_EL1` (with `MRS/MSR *_EL1` in `SPTM-rx` accessing the saved `EL1` state while `guarded == 1`), and all 16 slots of both `SPTM` `VBAR_GL1` tables (`0xfffffe000666d000` and `0xfffffe0006668000`) carry `HVC #(0x47e0 + slot)` entry hooks that move hardware-captured `*_EL1` syndrome/return state into `gxf.*_gl1` (and remap `GL0` `SP0` slots `0..3` to Lower-GL slots `8..11` with `SPSR_GL1.M = 0`).
   - **Virtualized `PSTATE.PAN`**: Kept hardware `CPSR.PAN = 0` and `SCTLR_EL1.EPAN = 0` so ARMv8 hardware permits `EL1`/`GL1`/`GL0` execution on `SPTM`'s SPRR-encoded `TTBR1_EL1` PTEs while virtualizing `MRS/MSR PAN` in `BootKC` (`virt_pan = 1`) to satisfy XNU's `pcb.c` context-switch assertions across asynchronous IRQ preemption.

3. **VMM `Shadow TTBR0` (`SPRR_PERM_EL0` -> ARMv8 `EL0` PTE Translation) & `EL0` `dyld` SPRR Emulation**:
   - Because public `Hypervisor.framework` vCPUs expose `ID_AA64MMFR3_EL1 = 0` (no hardware SPRR), `sptm.vresearch1`'s 4-bit SPRR indices in `TTBR0_EL1` leaf PTEs (`idx = ((AP[2:1]) << 2) | (PXN << 1) | UXN` against `SPRR_PERM_EL0 = 0x2010002030100000`) would otherwise fault at `EL0` under standard ARMv8 page permission rules.
   - `vphone_sptm_vmm.c` maintains shadow 16 KiB `L1/L2/L3` trees in `0x100000000..0x107ffffff` keyed by `(guest_l1_pa, sprr_el0, sprr_el1)`, preserving the 16-bit ASID in `TTBR0_EL1[63:48]`, leaving `SPTM`'s DRAM page tables completely unmodified, and translating each active user PTE to standard ARMv8 `EL0` permissions.
   - When `arm64e` `dyld` in `EL0` executes `MRS/MSR S3_6_c15_c1_5` (`SPRR_PERM_EL0`, e.g. `0x2010002030100000 <-> 0x2010003030100000`), an `HVC #0x5058` hook on XNU's `handle_uncategorized` path updates `normal_sprr_perm_el0`, immediately re-syncs `Shadow TTBR0`, flushes `TLBI VMALLE1IS`, and invokes XNU's `ml_sign_thread_state` helper so PAC-authenticated `arm64_saved_state64` integrity checks pass transparently on `ERET` back to `EL0`.

4. **`vmapple1` Platform Peripherals & `AppleS8000AES` DMA + GICv3 SPI 50 Completion**:
   - Configured native GICv3 (`GICD = 0x10000000`, `GICR = 0x10010000`, `GICM = 0x1fff0000`, `MPIDR_EL1 = 0x80000000`) plus MMIO emulation for `PL011` (`0x20010000`), `PL031` (`0x20050000`), `avp-rtc` (`0x30240000`), `akf-mbox` (`0x30250000`), `avp-ctrr` (`0x30260000`), PCIe ECAM (`0x40000000`), and `AppleS8000AES` (`0x30220000`, `CommonCrypto` AES-128-CBC DMA + deferred `hv_gic_set_spi(50, true)` IRQ delivery so `IOAESAccelerator` publishes `"SecureRootName"` to `IOPlatformExpert` and unblocks `bsd_init` -> `load_init_program("/sbin/launchd")`).

### Verified Console Output (`~/vphone-nextgen-verify/sprint4b.log`, Full SIP Enabled)

```text
[VMM] MPIDR_EL1: 0x0 -> 0x80000000 (ret=0x0), GICR rbase=0x10010000 (ret=0x0)
[VMM] Entering real Apple sptm.vresearch1.release at PA 0x8666c388 (x0=0x9492c000)...
[SPTM] Starting TXM...
[SPTM] TXM bootstrap complete.
Darwin Image4 Extension Version 7.0.0: Wed Feb  4 22:47:38 PST 2026; root:AppleImage4-349.100.9~2013/AppleImage4/RELEASE_ARM64E
AMFI booted with research mode
AMFI: queried model name from device tree: iPhone99,11
AMFI: Booted in a VM
ApplePSCI - PSCI version 1.1
AppleS8000AES::start: aes-version: 3
AppleCredentialManager: start: started KE[1] (ready=YES) -> true.
apfs_module_start:3727: load: com.apple.filesystems.apfs, v2811.100.177, apfs-2811.100.177.0.1, 2026/02/04
BSD root: md0, major 3, minor 0
container_rootmount:2872: boot from ramdisk /dev/md0
handle_mount:890: md0s1 vol-uuid: 11CB18A3-6F79-4070-8FB4-D7C125468045 block size: 4096 block count: 56832 (unencrypted; flags: 0x1; features: 8.0.2)
apfs_log_op_with_proc:3227: md0s1 mount-complete volume ramdisk, requested by: kernel_task (pid 0); parent: kernel_task (pid 0)
Darwin Ignition Sequence Version 1.0.0: Wed Feb  4 22:52:00 PST 2026; root:libignition-58~35779/libignition_core/RELEASE_ARM64E
libignition: 1:   program             : launchd
libignition: 1:   hardware target     : vphone600ap
libignition: 1:        hello: commence primary ignition
libignition: 1:        hello: hello from launchd.1
libignition: 1:      goodbye: ignition sequence complete
com.apple.xpc.launchd|2026-12-16 11:51:51.198261 <Notice>: hello, launchd UUID: 71C326FB-83BE-3FE8-B35E-A9D0D7AEC03B
com.apple.xpc.launchd|2026-12-16 11:51:51.414180 <Notice>: Darwin Bootstrapper Version 7.0.0: Thu Feb  5 21:35:47 PST 2026; root:libxpc_executables-3102.100.97.502.1~2/launchd/RELEASE_ARM64E
com.apple.xpc.launchd|2026-12-16 11:51:51.414219 <Notice>: Restore environment starting.
com.apple.xpc.launchd|2026-12-16 11:51:51.432072 (boot) <Notice>: Early boot complete. Continuing system boot.
com.apple.xpc.launchd|2026-12-16 11:51:51.449998 (user/501/com.apple.restored_external [3]) <Notice>: xpcproxy spawned with pid 3
com.apple.xpc.launchd|2026-12-16 11:52:00.304413 (user/501/com.apple.ReportCrash [6]) <Notice>: Successfully spawned ReportCrash[6] because incomplete work
```

### Runtime Telemetry Over 12-Second Bounded Run (`sprint4b.log`)

- **Guarded-mode & sysreg traps**: `9,180,376` total `HVC` exits (`312,248` `genter`, `312,248` `gexit`, `17,470` `ERET(GL)` `TXM` transitions, `7,580,842` `S3_*` operations), **zero panics**.
- **Asynchronous hardware interrupts reflected across GXF**: `217` (`192` while in `GL1` `SPTM`, `25` while in `GL0` `TXM`).
- **`Shadow TTBR0` & `arm64e` `EL0` userland activity**: `9` distinct userland `TTBR0` process address spaces (`launchd`, `xpcproxy`, `restored_external`, `driverkitd`, `ReportCrash`), `1,771` shadow 16 KiB page-table pages, `665,299` SPRR -> ARMv8 user PTE translations, `76,182` shadow TLB invalidations, and `18,938` observed `EL0` syscalls.

---

## Experiment 6: Full-Stack Modular Integration (`VirtIO-PCI` MSI-X + `ParavirtualizedGraphics` Metal GPU + Concurrent `OpenSEP` + `PSCI_CPU_ON` SMP)

Three independent modules were developed and unit-tested in parallel under Full SIP (`-Wall -Wextra -Werror`, zero warnings), then linked directly into `vphone_sptm_vmm` (`~/vphone-nextgen-verify/integrated.log`, 14s bounded run, exit `0`, zero panics):

### 1. Track A — PCIe ECAM & Modern VirtIO 1.0 PCI (`vphone_virtio_pci.{h,c}`)
- **Implementation**: Exposes PCIe ECAM (`0x40000000..0x4fffffff`), 64-bit/32-bit BAR aperture (`0x50000000..0x7ffeffff`), MSI-X (`cap_id = 0x11`, 8 vectors + PBA + INTx SPI fallback) wired to `hv_gic_send_msi(0x1fff0040, msi_data)`, and 4 VirtIO 1.0 capabilities (`COMMON_CFG`, `NOTIFY_CFG`, `ISR_CFG`, `DEVICE_CFG`) on `0x4000`-aligned BAR0 pages for three devices:
  - `00:01.0` **VirtIO-blk** (`0x1042`, backed by `test_disk.img`)
  - `00:02.0` **VirtIO-vsock** (`0x1053`, guest CID `3`, Unix socket bridge for `vphoned`)
  - `00:03.0` **VirtIO-net** (`0x1041`, MAC + link-up status + RX/TX queues)
- **Live Guest Verification (`integrated.log`)**:
  - `IOPCIFamily` enumerated all 3 devices: **`[ PCI configuration end, bridges 1, devices 3 ]`** (up from `devices 0`).
  - Live VirtIO-PCI traffic and hardware MSI-X delivery succeeded with zero fallback: **`[INTEGRATION PCI] mmio=(R:965 W:312) msi=6 spi_fb=0`** (`hv_gic_send_msi(0x1fff0040, 72) == HV_SUCCESS` on all 6 VirtIO-blk interrupts).

### 2. Track B — `ParavirtualizedGraphics.framework` Metal GPU & IOSurface Bridge (`vphone_pg_bridge.{h,m}`)
- **macOS 27.3 SDK Findings**: `PGCreateDeviceWithDescriptor()` replaces `PGNewDeviceWithDescriptor()`, and `PGMemoryMapDescriptor` replaces the obsoleted `PGCreateTask`/`PGMapMemory`/`PGReadMemory` callbacks, mapping `mmap`-backed guest RAM directly to M3 Ultra Metal. `PGIOSurfaceHostDevice` / `PGIOSurfaceHostDeviceDescriptor` (resolved from `ParavirtualizedGraphics.tbd`) wire `0x30210000` (`APV_IOSFC`, SPI 48) directly into `_PGDevice._mapperService` alongside `0x30200000` (`APV_GFX`, SPI 49) and a `1179x2556` headless `PGDisplay` PNG capture pipeline.
- **Live Guest Verification (`integrated.log`)**:
  - XNU drivers initialized cleanly: **`APV-IOSFC: start` -> `APV-IOSFC: success`** and **`IOSurfaceRoot using IOSurfaceRootParavirtMapperInterface`**.
  - Live Metal/GPU MMIO and GICv3 interrupts: **`[INTEGRATION PG] mmio=(R:30 W:23) spi48=0 spi49=10`** (10 real SPI 49 GPU interrupts delivered under Full SIP).

### 3. Track C — Concurrent `OpenSEP` vCPU & Multi-vCPU SMP Manager (`vphone_sep_smp.{h,c}`)
- **Standalone Multi-vCPU + `OpenSEP` Proof (`test_sep_smp`, `track_c.log`)**:
  - Verified 3 concurrent `hv_vcpu` threads in one Full-SIP `hv_vm`: `cpu0` (`MPIDR=0x80000000`, `GICR=0x10010000`), `cpu1` (`MPIDR=0x80000001`, `GICR=0x10030000`), and `OpenSEP` (`MPIDR=0x80000100`, `GICR=0x10050000`).
  - `cpu0` woke `cpu1` via `PSCI_CPU_ON` (`0xC4000003`) to write a shared-DRAM completion marker, while `OpenSEP` concurrently completed 15 AKF Mailbox messages and 8 GICv3 SPI 52 assert/deassert cycles (`fw/sep-firmware.raw`, `3,293,184 B` unwrapped).
- **Integrated `SPTM -> XNU` Behavior & GICv3 Ordering Finding (`integrated.log`)**:
  - Creating the `OpenSEP` vCPU prior to AP `AppleARMGICv3` probe exposes a second redistributor (`GICR_TYPER.Last == 0`) that mismatches a 1-CPU `/cpus` DeviceTree. Lazy-starting `OpenSEP` on the first AP access to `0x30250000` avoids this mismatch: `AppleSEPManager` registered cleanly (`AppleCredentialManager: sepManagerMatchedGated: AppleSEPManager matched`), and `OpenSEP` pushed its startup AKF message and asserted SPI 52 (`[INTEGRATION SEP] mmio=(R:10 W:7) msgs=1 spi52=2 spi53=1`).
- **End-to-End Integrated Run Counters (`integrated.log`, 14.3s, Full SIP enabled, `com.apple.security.hypervisor` only)**:
  - `[STATS] hvc=9731292 (genter=332979 gexit=332978 eret=17558 vbar_gl1=325[gl1=314 gl0=11]) s3=8079256 mmio=79073 wd=1`
  - `[SHADOW STATS] ttbr0_wr=2055 ttbr0_rd=3001 roots=9 shadow_pages=1676/8192 syncs=370149 ptes=675821 tlbis=77482`
  - `[EL0 STATS] observed=108330 svc=18814 abt=89512 distinct_pc_samples=16`
  - Reached `md0s1 mount-complete` -> `libignition` -> `/sbin/launchd` PID 1 -> `restored_external [3]` -> `driverkitd [4]` -> `ReportCrash [6]` with **zero kernel panics**.

---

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

## Experiment 9: Full Stock iPadOS 27.0.1 Userland, Live `AppleSEPOS` APFS Decryption, `SpringBoard`, `vphoned` VSOCK Control, and In-Process Metal GPU under Strict Full SIP

Extending `VPhoneHypervisor/` from CloudOS restore ramdisks and early `dyld[1]` bring-up to **full stock encrypted iPadOS 27.0.1 (`24A446`, `j410ap` / `iPad16,1`, `iPhone99,11`) userland** under **Strict Full SIP (`csrutil status: enabled`)** with **only `com.apple.security.hypervisor = true`** uncovered and resolved six architectural bottlenecks (`4,082` total LOC across 7 source files, `-46.5%` vs the `7,635`-LOC prototype, zero compiler warnings under `-Wall -Wextra -Werror -O2`):

### 1. Six Architectural Breakthroughs

1. **Zero-Trap Hardware-Backed GXF Register File (`vphone_hv_main.c`)**:
   - Rewrote the 5 highest-frequency `S3_6_c15_*` GXF registers directly to unused VM-exit-persistent hardware EL1 system registers (`TPIDR_GL1` -> `DBGBVR1_EL1`, `S3_6_c15_c3_0` -> `SCXTNUM_EL0`, `GXF_STATUS_EL1` -> `AFSR1_EL1`, `SPSR_GL1` -> `SCXTNUM_EL1`, `ASPSR_GL1` -> `CONTEXTIDR_EL1`) while keeping `ELR_GL1` in software `s3_shadow` for full 64-bit PAC pointer preservation.
   - Later change: `TPIDR_GL1` lives in `DBGWVR3_EL1` and the GXF flags that the ERET trampolines read live in `DBGWVR2_EL1`
     (the top two watchpoint value registers, verified at startup by `vphone_hv_probe_hw_scratch_regs`) instead of
     `DBGBVR1_EL1` / `DBGBVR0_EL1`. The guest kernel's own `msr DBGWVR2/3_EL1` and `msr DBGWCR2/3_EL1` (plus
     `msr DBGBCR4/5_EL1` alongside `msr DBGBVR4/5_EL1` when `vphone_hv_g_has_dbg45`) are rewritten to NOPs, and those
     control registers are explicitly zeroed on vCPU startup and warm-snapshot restore so guest debug state cannot arm
     spurious watchpoints or breakpoints on reserved GXF scratch slots. XNU loads a thread's `ARM_DEBUG_STATE64`
     breakpoint values into `DBGBVR<n>_EL1` on context switch, so keeping slots 0–3 untouched restores all four primary
     guest hardware breakpoints (fixing Frida spawn dyld breakpoints) while reserving top watchpoint slots 2–3 also keeps
     primary guest watchpoint slots 0–1 available (`DBGBVR4/5_EL1` remain reserved for `ELR_GL1` / `SPSR_GL1` when
     `vphone_hv_g_has_dbg45`). Because rewritten ERET trampolines and `vbar_buf` entries are baked into warm-snapshot RAM
     and headers, `VPHONE_SNAP_VERSION` is bumped to `6`.
   - Reduced CloudOS 18.7.2–27.2 14-second HVC trap counts by **2.1x–2.8x** (e.g. `14.2M -> 4.88M` on CloudOS 27.2 `--smp 2`).
2. **Nested-Pmap (`shared_region_pmap`) O(1) Shadow TTBR0 Sync (`vphone_hv_main.c`)**:
   - Real iOS/iPadOS userland maps the dyld shared cache via nested pmaps (`pmap_nest` / `shared_region_pmap`), which previously caused `dyld[1]` to loop indefinitely on L3 translation faults.
   - Synchronizing nested `SPTM` `op=1/2/5/7` (`map_table` / `map_page`) virtual addresses directly into `active_shadow_guest_l1` and propagating them across SMP vCPUs via a lock-free 64-entry `g_nested_va[]` ring resolved `dyld[1]` shared-cache faults and reduced HVC churn by **189x** during early userland boot.
3. **Dual-VM `fork()` Isolated `AppleSEPOS` with Dedicated Hardware `hv_gic`, `ACFG`, `VSTR` (`SEPStorage`), and Signed `sep-firmware.img4` (`vphone_hv_sep.c`)**:
   - Because `Hypervisor.framework` permits only one `hv_vm` per process and real `AppleSEPOS` initializes its own `SEP_AIC` at `0x10000000`, `VPhoneHypervisor` allocates guest DRAM (`g_ram`) as `MAP_ANON | MAP_SHARED` and forks the SEP coprocessor into an isolated child process **before** the parent calls `hv_vm_create()`. Both AP and SEP obtain their own dedicated hardware `hv_gic` at `0x10000000`/`0x10010000` with zero MMIO collision and no AP GICv3 relocation required.
   - Emulating `ACFG` (`0x00400000`), `VSTR`/`VSTD` (`0x30020000`/`0x08000000`, backed by the machine's 512 KiB `sep_storage.bin` / `SEPStorage`), and `ASMFPKA` (`0x00600000`), while preserving the signed `sep-firmware.img4` (with its `IM4M` manifest), brought up **live `AppleSEPOS` (`SEP/OS is alive in 8 state`, `11,272–11,396` AKF messages)**: real `AppleSEPXART` Locker fetch/write, real `AppleSEPKeyStore` keybag unlock (`session -501`), and all 7 encrypted APFS volumes mounted (`System`, `Preboot`, `xART`, `Data`, `Update`, `Hardware`, `User`).
4. **Split EL1/GL1 PAC Preservation + EL0 Plain-`arm64` No-PAC `ERET`/`nopac_vbar` Trampoline (`vphone_hv_main.c`)**:
   - Stock guest `vphoned` is a plain **`arm64`** Mach-O binary (not `arm64e`). When `sptm_switch_user_address_space` cleared `SCTLR_EL1.{EnIA,EnIB,EnDA,EnDB}` (`0xc8002000`) for a plain `arm64` process, SPTM's `retab` panicked because non-Apple-internal `hv_vcpu` lacks private `APCTL_EL1` (which on Apple silicon keeps EL1/GL1 PAC active independently of EL0 PAC).
   - Keeping `0xc8002000` enabled in hardware during EL1/GL1, virtualizing SPTM `mrs SCTLR_EL1` (`0x4560`) so `sptm_switch_user_address_space` observes the virtual EL0 PAC bit when switching back to `arm64e`, installing a 2 KiB-aligned `nopac_vbar` trampoline (`0x5060..0x506f`) in `sptm_rx` zero padding, and gating XNU's `ERET` (`0xd69f03e0`) via `DBGBVR0_EL1` allows plain `arm64` (`vphoned`) and PAC-signed `arm64e` (`launchd`, `runningboardd`, `backboardd`, `SpringBoard`) processes to coexist cleanly with zero panics.
5. **Host -> Guest VirtIO-vsock Bridge (`CID 3`, Port `1339`) (`vphone_hv_pci.c`)**:
   - Listens on `/tmp/vphone_vsock.sock` (gated on VirtIO `DRIVER_OK` and enabled RX/TX queues), initiates `VSOCK_OP_REQ` to guest CID `3` port `1339`, waits for `VSOCK_OP_RESP`, and streams bidirectional `VSOCK_OP_RW` with `EAGAIN` retry and `VSOCK_OP_CRED_UPD` flow control — enabling live host HTTP/JSON-RPC control of unmodified stock `vphoned` over VirtIO-vsock under Strict Full SIP.
6. **In-Process `ParavirtualizedGraphics` Metal GPU (`enableProcessIsolation = NO`, `scaleFactor = 2`) (`vphone_hv_gpu.m`)**:
   - Superseded: guest graphics now run in the framework's service, see [Graphics Memory the Guest Took Back](graphics_released_memory.md). The original record follows.
   - On macOS 27.3, `PGDeviceDescriptor.enableProcessIsolation` defaults to `YES`, attempting to spawn privileged `ParavirtualizedGraphicsGPUTask` XPC helpers. Setting `enableProcessIsolation = NO` runs Metal command submission and `PGIOSurfaceHostDevice` in-process under Strict Full SIP, increasing full-iPadOS GPU MMIO/IRQ throughput **7.3x** (`gfx=(79/64) -> (580/470)`, `spi49=57 -> 463`) and unblocking `PGIOSurfaceHostDevice` (`iosfc=(2/6) spi48=0 -> (24/28) spi48=22`), while delivering live `frames=1` on CloudOS 26.1–27.2.

### 2. Verified Full Stock iPadOS 27.0.1 Userland Output (Apple M5 Pro, Strict Full SIP `enabled`, `com.apple.security.hypervisor` Only)

Booted from an APFS CoW clone of a restored iPadOS 27.0.1 (`24A446`, `j410ap`) `Disk.img` (`--smp 4 --dram-mb 8192 --boot-disk --disk Disk.cow.img --boot-manifest-hash <hash>`):

```text
apfs_log_op_with_proc:3227: disk1s1 mount-complete volume System, requested by: kernel_task (pid 0)
apfs_log_op_with_proc:3227: disk1s5 mount-complete volume Preboot, requested by: launchd (pid 1)
apfs_log_op_with_proc:3227: disk1s3 mount-complete volume xART, requested by: mount_apfs (pid 5)
void AppleSEPManager::_notifyOSActiveGated(): SEP/OS is alive in 8 state
void AppleSEPXART::_handle_sep_driven_msg(XARTMessage *): Fetched SEP-xART Locker with CRC: 0xacca
apfs_log_op_with_proc:3227: disk1s2 mount-complete volume Data, requested by: mount_apfs (pid 10)
apfs_log_op_with_proc:3227: disk1s6 mount-complete volume Update, requested by: mount_apfs (pid 11)
apfs_log_op_with_proc:3227: disk1s4 mount-complete volume Hardware, requested by: mount_apfs (pid 12)
apfs_log_op_with_proc:3227: disk1s7 mount-complete volume User, requested by: mount_apfs (pid 19); parent: usermanagerd (pid 18)
com.apple.xpc.launchd <Notice>: Early boot complete. Continuing system boot.
com.apple.xpc.launchd <Notice>: Got first unlock unregistering for AKS events
ACMTRM: _onBuddyExited: Buddy not running (now=1797496274 | prev-entered=0 prev-exited=0).
[STATS] smp=4 psci_on=3 wfi=0 uart=74885 hvc=306154021 (ge=5318979 gx=5318978 er=105273226 vbar=12465) mmio=319800 ttbr0_w=703937
[SHADOW] roots=3314813 pages=30816 full=3497618 va=1071241 ptes=16064607 tlbis=2494187 stub_tlbi=2981253
[PG] gfx=(580/470) iosfc=(24/28) spi48=22 spi49=463 frames=0 png_rc=0
[PCI] mmio=(967/111643) msi=111226 fb=0
[SEP] mmio=(23208/5628 isv0=11253) msgs=11272 tz0=1 pc=0xffffffff0000be24
```

Live host queries over `/tmp/vphone_vsock.sock` -> guest VirtIO-vsock CID `3` port `1339` (`vphoned`) during the same Strict Full SIP boot confirmed:
- **`GET /v1/health`**: `{"api_version":1,"status":"ok","name":"vphoned","os":"iPhone OS","ios":"27.0.1","setup_pending":false,"capabilities":[68 items]}`
- **`POST /v1/rpc display.layout`**: `CADisplay "LCD" 1488x2266 @2x (pointScale: 2, primary displayId: 1)`
- **`POST /v1/rpc apps.list`**: Real iPadOS `/Applications/*.app` catalog with `/private/var/mobile/Containers/Data/Application/<UUID>` container paths
- **`POST /v1/rpc processes.list`**: Live running **`runningboardd`**, **`backboardd`**, **`SpringBoard`**, and **`vphoned`** with zero kernel panics (`111,226` hardware VirtIO-blk MSI-X IRQs, `11,272–11,396` live `AppleSEPOS` messages).

### 3. Post-iOS CloudOS Regression Matrix (Apple M5 Pro, Strict Full SIP `enabled` — 6/6 PASS, `4,082` LOC)

| Guest Release | Mode / Flags | HVCs (14s) | `ParavirtualizedGraphics` | `AppleSEPOS` / `OpenSEP` | Result |
| --- | --- | ---: | --- | --- | --- |
| **CloudOS 18.7.2 (`vresearch101ap`)** | `--smp 2 --wd 14` | 3,694,497 | `gfx=(21/17) iosfc=(2/6) spi49=10` | `isv0=1 msgs=20` | **PASS** (`restored_extern[3]`, `driverkitd[4]`) |
| **CloudOS 26.1 (`vphone600ap`)** | `--smp 2 --wd 14` | 5,424,451 | `gfx=(31/18) iosfc=(3/7) spi48=1 spi49=11 frames=1` | `isv0=1 msgs=20` | **PASS** (`restored_extern[6]`, `driverkitd[4]`) |
| **CloudOS 26.4 `RELEASE` (`vphone600ap`)** | `--smp 2 --wd 14` | — | `gfx=(31/18) iosfc=(3/7) spi48=1 spi49=11 frames=1` | `isv0=1 msgs=20` | **PASS** (`restored_extern[6]`, `driverkitd[4]`) |
| **CloudOS 26.6 (`vresearch101ap`)** | `--smp 2 --wd 14` | 7,001,278 | `gfx=(28/18) iosfc=(3/7) spi48=1 spi49=11 frames=1` | `isv0=1 msgs=20` | **PASS** (`IOMobileFramebufferUserClient`, `restored_extern[6]`) |
| **CloudOS 27.2 (`vresearch101ap`)** | `--smp 2 --wd 14` | 4,875,382 | `gfx=(31/18) iosfc=(3/7) spi48=1 spi49=11 frames=1` | `isv0=1 msgs=20` | **PASS** (`IOMobileFramebufferUserClient`, `restored_extern[6]`) |
| **CloudOS 27.2 (`vresearch101ap`)** | `--smp 4 --sepos-preboot --wd 14` | 4,709,245 | `gfx=(31/18) iosfc=(3/7) spi48=1 spi49=11 frames=1` | **`tz0=1 pc=0xffffffff00007af4 msgs=25`** | **PASS** (`psci_on=3`, dual-VM `SEPOS` + 4-core XNU) |

---

## Experiment 10: Four-Generation Full Firmware Matrix (151 Runs Across M3 Ultra / M4 / M5 Pro / M6), Performance Optimizations, Full Peripheral Migration, and `VPhone.bundle` Integration

### 1. VirtIO-blk Early Stall Fix (`queue_size = 512`, 25/25 PASS)

Root-caused and eliminated the intermittent (~1 in 5) early `--smp 4` VirtIO-blk stall (`msi=1`): Apple's `AppleVirtIOQueue::getUsedPhysicalAddress` miscomputes the VirtIO used-ring physical address when `vring_size < 16384` (page-aligned split-ring assumption). Raising `VIRTIO_Q_MAX_SZ` to `512` and `seg_max` to `126` in `VPhoneHypervisor/vphone_hv_pci.c` resolved the issue completely (**25/25 consecutive `--smp 4` boots PASS, `fb=0`**).

### 2. Performance & Correctness Engineering Pass (Targeting PV=3 Throughput)

To narrow the boot-time and trap-rate gap toward `Virtualization.framework` PV=3 while addressing every reviewer correctness item on PR #1060:

1. **Expanded Zero-Trap Hardware GXF Register File (`DBGBVR4_EL1` / `DBGBVR5_EL1` + Immediate Rewrites)**:
   - Silicon-verified full 64-bit preservation (`full64_ok=1`, gated at runtime on `ID_AA64DFR0_EL1` `BRPs >= 6 && CTX_CMPs >= 2`, satisfied on all M3 / M4 / M5 / M6 hosts): mapped `ELR_GL1` (`S3_6_c15_c10_6`) -> `DBGBVR4_EL1` and `SPSR_GL1` (`S3_6_c15_c10_3`) -> `DBGBVR5_EL1` (with `SCXTNUM_EL1` fallback gated on `FEAT_CSV2_2`), rewrote `S3_4_c15_c0_4` (`MOVZ Xt, #0x11` / `NOP`), `SPRR_UMASK0_EL1` (`S3_6_c15_c3_0` -> `MOVZ Xt, #0` / `NOP`), and `PAN` (`MRS PAN` -> `MOVZ Xt, #0x40, LSL #16`, `MSR PAN` -> `NOP`).
   - Shared both the `SPTM` (`ldp x0,x1,[x0]; eret`) and `BootKC` (`ldp x0,x1,[x0,#8]; eret`) fast hardware `ERET` trampolines across all matching sites in each text segment.
2. **Unified `gexit`-Committed Lock-Free `g_va_ring[256]` + `g_l2_owner` Nested-Pmap Detector + Zero-Spurious-TLBI**:
   - Replaced coarse `g_nested_seq` invalidations with a 256-entry `tag`-stamped lock-free `g_va_ring` committed at `gexit` (after SPTM writes DRAM) and a 16,384-entry atomic `g_l2_owner` table distinguishing per-process L2 tables from nested `shared_region_pmap` tables.
   - Extended O(1) incremental VA synchronization beyond `SPTM op=2` (`map_page`) to `op=5` (`update_region`, `x2 <= 16` pages), `op=7` (`unmap_region`, `x2 <= 16` pages), and `op=6`/`8` (`update/unmap_disjoint_multipage`, `x2 == 1` descriptor `[root_pa, va]`), skipping kernel `TTBR1` updates entirely.
   - Removed spurious `TLBI VMALLE1IS` flushes on `0 -> valid` `link_child` table allocations and ASID-tagged (`asid != 0`) `TTBR0_EL1` context switches; added per-CPU `root_cache[64]` and cross-CPU `hv_vcpus_exit` shadow-sync kicks (`deferred_tlbi = 1` in `HV_EXIT_REASON_CANCELED`).
   - Raised per-vCPU virtual `Shadow TTBR0` arena to `512 MiB` (lazy `mmap`) and `SHADOW_HASH_SZ` to `65536`.
3. **Correctness Hardening**:
   - Removed the `400M`-iteration cap in `ap_vcpu_run` so long-running sessions never terminate silently.
   - Made `on_sig()` strictly async-signal-safe (`atomic_store(&g_wd_fired, 1)` only; `watchdog` thread wakes and kicks all vCPUs from normal thread context).
   - Added `--ecid <uint64>` propagated to both AP DeviceTree `/chosen/unique-chip-id` and forked SEP `ACFG`.
   - Replied `VSOCK_OP_RST` to guest-initiated host `VSOCK_OP_REQ` so guest connects never loop back into the VMM's own Unix listener.
4. **Measured Speedup (Apple M5 Pro, Strict Full SIP `enabled`, `com.apple.security.hypervisor` Only)**:
   - **CloudOS 27.2 (`--smp 2`)**: Total HVCs cut **4.97x** (`5,414,478 -> 1,090,508`), `Shadow TTBR0` full walks cut **17.6x** (`85,805 -> 4,883`), `ptes` cut **17.3x** (`733,459 -> 42,389`), reaching `enable_usb` + `PG frames=1` cleanly with 0 panics.
   - **Full Encrypted iPadOS 27.0.1 (`--smp 4`, 8 GiB DRAM, all 7 VirtIO PCI devices + live `AppleSEPOS` `tz0=1`)**:
     - **First pass (`917cd9c5`)**: Boot time cut **5.2x** (`244 s -> 47 s` via `vphone-cli vm launch`, `306.2M -> 41.4M` HVCs).
     - **Second pass — Control-Plane + Data-Plane PV=3 Parity Pass (this commit)**:
       1. **Zero-HVC Userland (`aprr_jit=0`)**: Verified via XNU 27 disassembly (`PE_parse_boot_argn("aprr_jit", ...)` -> `task->security_config` bit 1 -> `dyld_hw_tpro=1`); passing Apple's stock `aprr_jit=0` boot-arg eliminates **11.7M** `EL0` `S3_6_c15_c1_5` TPRO traps during boot and yields **0-HVC userland** execution in steady state.
       2. **Complete Hardware GXF/SPRR Register File (`AFSR0_EL1`, `CONTEXTIDR_EL1`, `SCXTNUM_EL0`, `AMAIR_EL1`)**: Mapped `ASPSR_GL1` -> `AFSR0_EL1` (eliminating `4.95M` traps), `ESR_GL1` -> `CONTEXTIDR_EL1` (eliminating `3.40M` traps), `MRS SPRR_PERM_EL0` -> `SCXTNUM_EL0` (gated on `FEAT_CSV2_2`), and `MRS SPRR_PERM_EL1` -> `AMAIR_EL1`, preserving all low bits (`DBGBVR0_EL1` flags moved to bits `[4:2]` since ARM64 `DBGBVR*_EL1[1:0]` are `RES0`).
       3. **Shadow TTBR0 O(1) Context-Switch & Shared-L2 Fast Paths + ARM NEON 128-byte Single-Pass Diff**: Added exact physical-address `g_shared_l2_pas[16]` tracking (registered only on `SPTM op=9/10`, avoiding recycled private-L2 false positives), per-root `g_root_va_seq[1024]` + `g_shared_va_seq` lock-free skip counters with `VA_RING_SZ=4096` and 2-way `256x2` `root_cache`, O(N) `vphone_shadow_sync_range` (handling `op=5/7` up to `2048` pages), `genter #1` (`sptm_reenter`) replay so yielded SPTM PTE writes are never dropped, 3-mode local `tlbi_stub` (`TLBI VAE1` / `TLBI ASIDE1` / `TLBI VMALLE1` + `DBGBVR0_EL1` bit 4 `ERET` flush), and 128-byte ARM NEON XOR-diff + 16-entry SPRR LUT translation in `sync_l3_full`.
       4. **Async Data-Plane `VirtIO-blk` DMA Worker + Lock Decoupling**: Decoupled `VirtIO-PCI` and `ParavirtualizedGraphics` from global `g_mmio_lock`, moved `VirtIO-blk` to a dedicated async worker thread (zero-copy `pwrite`, 32-request MSI-X batching, cached `BLK_T_FLUSH` with `fsync` on destroy, `memory_order_seq_cst` wakeups avoiding ARMv8.3 `FEAT_LRCPC` `LDAPR` reordering), reducing total 4-core VMM MMIO time to **`264 ms`** (`0.3%`).
     - **Verified Boot Time & 5/5 Clean-Clone Reliability (`--smp 4 --dram-mb 8192`, Strict Full SIP)**:
       - Direct `vphone-hv`: **5/5 PASS** — `14.14s / 15.62s`, `14.61s / 16.56s`, `15.38s / 15.99s`, `15.79s / 16.04s`, `16.02s / 16.14s` (**median `15.38 s` first answer / `16.04 s` `status: "ok"`**, **3.0x faster than `47 s`**, **15.2x faster than `244 s`**; total HVCs **`11.19M`** vs `306.2M`, `full` shadow walks **`138k`** vs `3.50M`, **0 panics**).
       - Full `vphone-cli vm launch --detach --headless` (with `VPhoneUserspaceNetwork` bridge): **`18.20 s`** warm (`vphoned answered after 18s`) / **`20.43 s`** cold (including automatic non-root `diskutil` APFS Preboot `hv-fw/` extraction).
     - **Verified Guest Userland Steady-State Benchmarks (inside encrypted iPadOS 27.0.1 via `vphoned` `script.eval` JavaScriptCore)**:
       - CPU 50M integer loop: **`237 ms`** (`211M iters/s`)
       - CPU 20M IEEE-754 FP64 division loop: **`206 ms`** (`97M ops/s`)
       - 64 MiB memory alloc / fill / copy: **`7 ms`** / **`30 ms`** (**`2.13 GiB/s`**) / **`38 ms`** (**`1.68 GiB/s`**)
       - 16 MiB encrypted APFS sequential write / read: **`32 ms`** (**`500 MiB/s`**) / **`37 ms`** (**`432 MiB/s`**)

### 3. Complete Peripheral Migration & Interactive AppKit Metal GUI

Migrated the full guest peripheral suite directly into `VPhoneHypervisor` and `vphone-cli` (zero root, zero private entitlements, zero runtime external dependencies):

- **7 Modern VirtIO 1.0 PCIe Devices (`IOPCIFamily`: `[ PCI configuration end, bridges 1, devices 7 ]`)**:
  - `00:01.0` **VirtIO-blk** (`0x1042`, `queue_size=512`, `seg_max=126`, MSI-X)
  - `00:02.0` **Dual-Port VirtIO-vsock** (`0x1053`, CID `3`: port `1339` `vphoned` + optional port `1338` `--camera-sock`)
  - `00:03.0` **VirtIO-net** (`0x1041`, bidirectional `AF_UNIX` `SOCK_DGRAM` `--net-fd` + `--mac` wired to `VPhoneUserspaceNetwork` via `posix_spawn_file_actions_addinherit_np`, providing full NAT/DHCP/DNS/VPN/SOCKS5/port-forwarding with zero root and zero `vmnet` entitlement)
  - `00:04.0` **VirtIO-rng** (`0x1044`, `arc4random_buf()`)
  - `00:05.0` **VirtIO-input Multi-Touch** (`0x1052`, `EV_ABS` `0..32767` + `BTN_TOUCH`)
  - `00:06.0` **VirtIO-input Keyboard** (`0x1052`, `EV_KEY` Linux evdev keycodes)
  - `00:07.0` **VirtIO-snd** (`0x1059`, macOS `AudioToolbox` `AudioQueueNewOutput` PCM playback with headless null fallback)
- **Platform MMIO Peripherals (`vphone_hv_periph.{h,c}`)**:
  - **ARM PrimeCell `PL061` GPIO** (`0x20060000`, `SPI 37`: Home / Power / Vol+ / Vol- hardware buttons)
  - **`pvpanic`** (`0x20070000`)
- **Interactive AppKit + Metal `CAMetalLayer` Window (`vphone_hv_ui.h` / `vphone_hv_gpu.m`)**:
  - Zero-CPU-readback GPU blit from `PGDisplay` `_frameTex` to `CAMetalLayer` drawable, aspect-locked dark-neutral `NSWindow`, mouse-to-touch + keyboard + Device button menu (`Cmd+H`, `Cmd+L`, `Cmd+=`, `Cmd+-`), automatically bypassed under `--headless`, `--wd > 0`, or `--png`.

### 4. `VPhone.bundle`, `vphone-cli` & `VPhoneLaunchpad` Full-SIP Integration and Code Review Hardening

- `VPhone.bundle` builds and stages `Contents/MacOS/vphone-hv` signed strictly with `com.apple.security.hypervisor = true` (enforced by `ValidateBundle.sh`), serving as the VM process of every machine across `host preflight`, `vm new`, `vm config`, `vm launch`, `vm create --template`, `vm template setup`, `vm stop`, `vm ca`, `fw ota`, and `cfw install`, with automatic non-root `diskutil image attach -readOnly` Preboot firmware staging into `<bundle>/hv-fw/` (`.staged-manifest` validation + automatic invalidation across `cfw install`, `cfw update-kernel`, `vm snapshot revert`, `fw ota rollback`, and `restore`).
- `VPhoneLaunchpad` runs `vphone-cli host preflight --quiet` under Full SIP, supports dual guest sockets (`vphone.sock` and `vphone-vsock.sock`) across launch/bootstrap/wait/shutdown/RPC flows, and cdhash-pins `vphone-hv` in `receipt.json`.
- From 3.0, `vphone-hv` is the only VM process: the PV=3 backend (`vphone-vm`), `vphone-escalator` and the `--backend` option are removed, and DFU IPSW restore runs on `vphone-hv` (`vm launch --dfu`, then `restore`). `vphone-hv` runs the guest at EL1 and does not need FEAT_NV2. 3.0 and 3.1 still refused Macs without it (M1, M2); 3.2.0 lifted that for M2 and 3.3.0 for M1.
- **M1**: run by us on two Mac mini (M1, 8 GB, macOS 26.7.2) with iOS 26.5 and 27.x guests, and by a contributor (#1204) on a MacBook Pro (`MacBookPro17,1`, M1, 16 GB, macOS 27.0) with an iOS 27.0.1 guest: two cold boots, launch and stop, a physical memory dump, a process core, a warm snapshot saved and restored, and app launches. The contributor used the `vphone-cli` of that branch with the `vphone-hv` of 3.2.2. A guest with 4 GB works on a Mac with 8 GB, but the host is short of memory. On macOS before 27, guests crashed at random; this concerns every Mac on those versions, although only M1 hosts were tested with it, and `graphics_released_memory.md` from #1212 has the details.
- **Two-Exit Startup Hardware Scratchpad Register Self-Test (`probe_hw_scratch_regs`) & Cross-Silicon Findings**:
  - Live four-generation testing uncovered two key Apple Silicon microarchitectural behaviors under `Hypervisor.framework`:
    1. `AFSR0_EL1` is RAZ/WI (`0x0`) on Apple M3 Ultra, M4, M5 Pro, and M6. Probing `MDCCINT_EL1` (unused by guest SPTM/XNU, full 64-bit R/W across VM exits on M3–M6) as the hardware backing for `ASPSR_GL1` when `!g_has_afsr0` restores architectural `ASPSR_GL1` storage while preserving ~1.0M–1.3M HVC CloudOS boot counts (46.5% fewer HVCs on M6 vs trapping `ASPSR_GL1`).
    2. On **Apple M6** (`macOS 27.2.1` / `26B131`), `AMAIR_EL1` accepts host `hv_vcpu_set_sys_reg` for the *first* `hv_vcpu_run`, but EL2 zeroes `AMAIR_EL1` on VM exit (`host_amair == 0` and all subsequent runs read `0`), whereas M3 Ultra, M4 (also `26B131`), and M5 Pro preserve `AMAIR_EL1` across VM exits. Furthermore, once `hv_gic_create()` is active on macOS 27.2/27.3, `MDCCINT_EL1` traps (`EC=0x18`) alongside RAZ/WI `AFSR0_EL1`, whereas **`AFSR1_EL1` retains 25 writable bits (`0x01ffffff`) across VM exits on M3, M4, M5, and M6**. Packing `(ASPSR_GL1[23:0] << 1) | GXF_STATUS[0]` into `AFSR1_EL1` while `guarded == 1` (with `AFSR1_EL1 == 0` when `guarded == 0` and zero-exit `sptm_rx` cave stubs for `ASPSR_GL1` and `GXF_STATUS`, bumping `VPHONE_SNAP_VERSION` to `11` and `VPHONE_AOT_ABI_VER` to `5`) eliminates 100% of `ASPSR_GL1` `s3_hvc` traps on M6, frees `AMAIR_EL1` back to `SPRR_PERM_EL1` on M3–M5, and restores `SCXTNUM_EL1` to `TTBR0_EL1` on M4–M5. Running a `<1 ms` **2-exit startup probe** checking pre-exit, post-exit guest, and post-exit host readback across `AMAIR_EL1`, `AFSR0_EL1`, `AFSR1_EL1`, `MDCCINT_EL1`, `DBGBVR4_EL1`, and `DBGBVR5_EL1` automatically selects the optimal register assignment on every Mac.
- **Pre-Ready Concurrency, Memory Safety & Lifecycle Hardening**:
  - Paired lock-free `g_root_va_pending`/`done` and `g_shared_va_pending`/`done` counters + `seq_cst` `g_ap_active_l1` publication eliminating torn shadow-sync snapshots; conservative `g_nested_full_seq` + broadcast kick on `genter #1` (`sptm_reenter`); `HVC #0x4761` deferred-TLBI guard + BootKC `eret` trapping; `SIGPIPE` ignored in parent and SEP child; overflow-safe `valid_dram`/`valid_pa`/`child_ipa_range`/VirtIO-blk bounds and `strnlen` SPTM printf; atomic `<path>.tmp` + `fsync` + `rename` `sep_storage.bin` persistence; joined `sepos_async_boot` thread; non-TTY `SIGINT`/`SIGTERM` forwarding in `VPhoneProcessRunner`; clean `system.shutdown` RPC before stop across `vm stop`, `vm template setup`, and `vm create` bootstrap.
- **Verification**:
  - `VPhone.bundle` build + `ValidateBundle.sh` **PASS** (`vphone-hv` strictly `com.apple.security.hypervisor = true` only)
  - `VPhoneCoreKitTests`: **1,048/1,048 PASS** (89 suites)
  - `VPhoneLaunchpad/Tests/*.sh`: **15/15 test suites PASS**
  - Live Full-SIP `vphone-cli` E2E on Apple M5 Pro (isolated APFS CoW clone of encrypted iPadOS 27.0.1 `ipad-mini`): `host preflight` PASS -> cold `vm launch --detach --headless` **`27.01 s`** (auto-staged `hv-fw/` + `.staged-manifest`, `status: "ok"`, DHCP `192.168.127.3`, `vm ca list` exit 0) -> `vm stop` clean guest shutdown via `vphoned` in **`5.84 s`** -> warm `vm launch --detach --headless` **`21.76 s`** (`vphoned answered after 21s`, `status: "ok"`, DHCP `192.168.127.3`, `vm ca list` exit 0) -> `vm stop` clean shutdown in **`5.78 s`**, zero stray processes.

### 5. Complete Unabbreviated Four-Generation Verification Matrix (148 Fresh Runs on Final Approved Build)

All **148 runs** across **Apple M3 Ultra (37 runs)**, **Apple M4 (37 runs)**, **Apple M5 Pro (37 runs)**, and **Apple M6 (37 runs)** were executed on the final hardened `VPhoneHypervisor` build under **Strict Full SIP (`csrutil status: enabled`)** with **only `com.apple.security.hypervisor = true`** (`-Wall -Wextra -Werror`, zero warnings, zero stray processes on completion). Every single combination and stress run is recorded verbatim below without abbreviation:

- **Cross-Generation Summary (148 Runs):**
  - **Standalone CloudOS (80/80):** **80/80 PASS** — **all 80/80** across M3 Ultra, M4, M5 Pro, and M6 rendered **`PG frames=1` (49,100 B PNG)** and completed userland bring-up with **`0.99M–1.30M` HVCs** (5×–15× reduction vs baseline) and **`2.2k–5.4k` Shadow `full` walks** (20×–35× reduction).
  - **CloudOS + Real iOS/iPadOS Userland (48 runs):** **36/48 PASS** (`9/12` per generation), **4/48 `EXPECTED_EBADARCH`** (`fw-ios-27.1-on-c27.2`: `ARM64E_X1` / `errno 86`), **8/48 expected cross-major ABI mismatch** (`fw-ios-27.0-on-c26.4` and `fw-ios-27.0.1-on-c26.4`: iOS 27.x userland `initproc exited ns=2 subcode=0x6` on CloudOS 26.4 XNU 25.4; the same iOS 27.0/27.0.1 ramdisks **PASS with `frames=1`** on CloudOS 27.2 across all 4 generations).
  - **Flagship Stress Modes (20/20):** **20/20 PASS** — all **12/12** `--smp 4 --sepos-preboot` runs across M3/M4/M5/M6 booted live Apple `SEPOS` in `TZ0` (`tz0=1`, `msgs=25`, `psci_on=3`) + `PG frames=1` (49,100 B); all **4/4** `stress-26.4-bootdisk` runs mounted VirtIO-blk GPT APFS `disk0s1` (`msi=60..63, fb=0`) to the expected stock unpatched `rootvp not authenticated @bsd_init.c:979` gate; all **4/4** `stress-27.2-disk` (`--smp 4`) runs attached VirtIO-blk (`msi=9, fb=0`) and reached userland + `PG frames=1` (49,100 B).

---

### Apple M3 Ultra Full Firmware Matrix Verification Report (37 Runs)

- **Host:** Apple M3 Ultra (28 cores, 96 GB RAM, `arm64`), macOS 27.3 (`26C62`), **Strict Full SIP (`enabled`)**
- **Probed Hardware Regs (`37/37`):** `hw_regs=dbg45:1,csv2_2:0,amair:1,afsr0:0,mdccint:1` (`ID_AA64PFR0_EL1=0x1101000010110011`, `ID_AA64DFR0_EL1=0x10305006`)
- **Entitlements / Build:** `com.apple.security.hypervisor = true` ONLY; `make clean && make -j8` (`-Wall -Wextra -Werror`, 0 warnings); `pgrep -fl vphone-hv` verified empty on completion.

#### 1. Standalone CloudOS Matrix (20/20 PASS — `--smp 2 --wd 14 --png`)

| Combination | CloudOS Version / Build | Board / Variant | Flags | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`gfx`, `iosfc`, `spi48`, `spi49`, `frames`, `png_rc`, PNG B) | `SEP` (`msgs`, `tz0`, `pc`) | `PCI` (`msi`, `fb`) | Userland Milestone | Result |
| --- | --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `fw-18.1-vr101` | CloudOS 18.1 (`22B83`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 995,454 | 13,728 | 2,216 / 31,239 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.6-vr101` | CloudOS 18.6 (`22G86`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,048,936 | 14,792 | 4,227 / 38,558 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.7.2-vr101` | CloudOS 18.7.2 (`22H43`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,050,238 | 14,771 | 4,222 / 37,217 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.7.2-vr101-rel` | CloudOS 18.7.2 (`22H43`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,049,615 | 14,774 | 4,228 / 37,586 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.1-vphone` | CloudOS 26.1 (`23B85`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,132,093 | 21,803 | 4,537 / 39,267 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.1-vr101` | CloudOS 26.1 (`23B85`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,129,721 | 21,829 | 4,550 / 39,144 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.2-vphone` | CloudOS 26.2 (`23C55`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,136,280 | 21,818 | 4,590 / 39,399 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.3-vphone` | CloudOS 26.3 (`23D129`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,132,587 | 21,845 | 4,641 / 41,810 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vphone-res` | CloudOS 26.4 (`23E5207q`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,200,267 | 21,167 | 4,839 / 45,732 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vphone-rel` | CloudOS 26.4 (`23E5207q`) | `vphone600ap` / Release | `--smp 2 --wd 14 --png` | 1,200,806 | 21,168 | 4,608 / 43,869 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vr101-res` | CloudOS 26.4 (`23E5207q`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,199,128 | 21,173 | 4,605 / 44,899 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vr101-rel` | CloudOS 26.4 (`23E5207q`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,198,774 | 21,218 | 4,692 / 43,984 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-fcs-vr101` | CloudOS 26.4 FCS (`23E244`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,189,310 | 21,351 | 4,840 / 43,636 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.5-vr101` | CloudOS 26.5 (`23F75`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,276,488 | 21,333 | 4,664 / 48,199 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.6-vr101` | CloudOS 26.6 (`23G71`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,276,825 | 21,403 | 4,687 / 45,873 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.7-vr101` | CloudOS 26.7 (`23H20`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,277,358 | 21,390 | 4,695 / 45,802 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2` | CloudOS 27.2 (`24B115`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,095,341 | 17,463 | 4,873 / 36,358 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2-vr101-rel` | CloudOS 27.2 (`24B115`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,094,200 | 17,426 | 4,708 / 36,218 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2.1-vr101` | CloudOS 27.2.1 (`24B156`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,093,522 | 17,423 | 4,739 / 38,892 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2.1-vr101-rel` | CloudOS 27.2.1 (`24B156`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,098,899 | 17,476 | 5,039 / 37,394 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |

#### 2. CloudOS + Real iOS/iPadOS Userland Matrix (12 Combinations — `--smp 2 --wd 16 --png`)

| Combination | CloudOS | Userland OS / Build | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`gfx`, `iosfc`, `spi48`, `spi49`, `frames`, `png_rc`, PNG B) | `SEP` (`msgs`, `tz0`, `pc`) | `PCI` (`msi`, `fb`) | Userland Milestone | Result |
| --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `fw-ios-18.6.2-on-c18.6` | 18.6 (`22G86`) | iOS 18.6.2 (`22G100`) | 1,047,741 | 14,813 | 4,207 / 38,613 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-18.6.2-on-c26.1` | 26.1 (`23B85`) | iOS 18.6.2 (`22G100`) | 1,081,480 | 21,002 | 4,358 / 37,638 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-26.4-on-c26.4` | 26.4 (`23E5207q`) | iOS 26.4 (`23E246`) | 1,190,077 | 21,263 | 4,776 / 44,737 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.0-on-c26.4` | 26.4 (`23E5207q`) | iOS 27.0 (`24A437`) | 143,872 | 2,608 | 441 / 2,291 | gfx=28/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `initproc exited` (ns=2 subcode=0x6; cross-major XNU 25.4 ABI) | **FAIL** (27-on-26.4 ABI) |
| `fw-ios-27.0-on-c27.2` | 27.2 (`24B115`) | iOS 27.0 (`24A437`) | 1,039,767 | 17,600 | 4,734 / 37,864 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.0.1-on-c26.4` | 26.4 (`23E5207q`) | iOS 27.0.1 (`24A446`) | 143,956 | 2,618 | 446 / 2,275 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `initproc exited` (ns=2 subcode=0x6; cross-major XNU 25.4 ABI) | **FAIL** (27-on-26.4 ABI) |
| `fw-ios-27.0.1-on-c27.2` | 27.2 (`24B115`) | iOS 27.0.1 (`24A446`) | 1,039,900 | 17,550 | 4,731 / 37,603 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ipados-27.0.1-on-c27.2` | 27.2 (`24B115`) | iPadOS 27.0.1 (`24A446`) | 1,040,307 | 17,535 | 5,122 / 36,885 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.1-on-c27.2` | 27.2 (`24B115`) | iOS 27.1 (`ARM64E_X1`) | 78,009 | 125 | 3 / 2 | gfx=22/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `apfs_vfsop_mountroot` -> `exec /sbin/launchd errno 86` (`ARM64E_X1`) | **EXPECTED_EBADARCH** |
| `fw-ios-27.2-on-c27.2` | 27.2 (`24B115`) | iOS 27.2 (`24B119`) | 1,095,203 | 17,361 | 4,909 / 35,230 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.3-on-c27.2` | 27.2 (`24B115`) | iOS 27.3 (`24C69`) | 1,099,205 | 17,502 | 4,917 / 35,670 | gfx=28/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.3-on-c27.2.1` | 27.2.1 (`24B156`) | iOS 27.3 (`24C69`) | 1,101,402 | 17,513 | 4,875 / 36,945 | gfx=28/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |

#### 3. Flagship Stress Modes (5/5 PASS)

| Test | CloudOS | Flags | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`frames`, PNG B) | `SEP` (`msgs`, `tz0`, `pc`) | `PCI` (`msi`, `fb`) | Milestone | Result |
| --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `stress-26.4-sepos` | 26.4 (`23E5207q`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,199,499 | 21,221 | 4,565 / 45,128 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007014` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `enable_usb` | **PASS** |
| `stress-27.2-sepos` | 27.2 (`24B115`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,064,948 | 17,535 | 4,906 / 36,795 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007af4` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `enable_usb` | **PASS** |
| `stress-27.2.1-sepos` | 27.2.1 (`24B156`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,095,900 | 17,512 | 4,765 / 36,371 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007af4` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `enable_usb` | **PASS** |
| `stress-26.4-bootdisk` | 26.4 (`23E5207q`) | `--smp 2 --boot-disk --disk virtio_apfs_root.img --wd 14 --png` | 71,216 | 120 | 0 / 0 | `frames=0`, 44,342 B | msgs=20, tz0=0, `0x2019a30` | msi=63, fb=0 | VirtIO-blk `disk0s1` APFS mount -> expected unpatched `rootvp not authenticated @bsd_init.c:979` | **PASS** |
| `stress-27.2-disk` | 27.2 (`24B115`) | `--smp 4 --disk test_disk.img --wd 14 --png` | 1,098,580 | 17,559 | 4,656 / 37,348 | `frames=1`, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=9, fb=0 | SMP4 (`psci_on=3`) + VirtIO-blk attach -> `enable_usb` | **PASS** |

---

### Apple M4 Full Firmware Matrix Verification Report (37 Runs)

- **Host:** Apple M4 (10 cores, 16 GB RAM, `arm64`), macOS 27.2.1 (`26B131`), **Strict Full SIP (`enabled`)**
- **Probed Hardware Regs (`37/37`):** `hw_regs=dbg45:1,csv2_2:0,amair:1,afsr0:0,mdccint:1` (`ID_AA64PFR0_EL1=0x1101000010110011`, `ID_AA64DFR0_EL1=0x10305006`)
- **Entitlements / Build:** `com.apple.security.hypervisor = true` ONLY; `make clean && make -j8` (`-Wall -Wextra -Werror`, 0 warnings); `pgrep -fl vphone-hv` verified empty on completion.

#### 1. Standalone CloudOS Matrix (20/20 PASS — `--smp 2 --wd 14 --png`)

| Combination | CloudOS Version / Build | Board / Variant | Flags | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`gfx`, `iosfc`, `spi48`, `spi49`, `frames`, `png_rc`, PNG B) | `SEP` (`msgs`, `tz0`, `pc`) | `PCI` (`msi`, `fb`) | Userland Milestone | Result |
| --- | --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `fw-18.1-vr101` | CloudOS 18.1 (`22B83`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 995,861 | 13,744 | 2,243 / 31,586 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.6-vr101` | CloudOS 18.6 (`22G86`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,050,797 | 14,805 | 4,256 / 37,183 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.7.2-vr101` | CloudOS 18.7.2 (`22H43`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,050,057 | 14,793 | 4,241 / 37,302 | gfx=30/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.7.2-vr101-rel` | CloudOS 18.7.2 (`22H43`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,051,422 | 14,810 | 4,238 / 36,850 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.1-vphone` | CloudOS 26.1 (`23B85`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,134,400 | 21,842 | 4,650 / 39,176 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.1-vr101` | CloudOS 26.1 (`23B85`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,132,168 | 21,860 | 4,665 / 40,057 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.2-vphone` | CloudOS 26.2 (`23C55`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,138,619 | 21,881 | 4,848 / 38,541 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.3-vphone` | CloudOS 26.3 (`23D129`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,131,317 | 21,806 | 4,812 / 38,859 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vphone-res` | CloudOS 26.4 (`23E5207q`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,200,546 | 21,230 | 4,687 / 44,784 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vphone-rel` | CloudOS 26.4 (`23E5207q`) | `vphone600ap` / Release | `--smp 2 --wd 14 --png` | 1,201,421 | 21,195 | 4,657 / 44,591 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vr101-res` | CloudOS 26.4 (`23E5207q`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,199,162 | 21,225 | 4,625 / 44,077 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vr101-rel` | CloudOS 26.4 (`23E5207q`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,199,090 | 21,171 | 4,636 / 44,471 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-fcs-vr101` | CloudOS 26.4 FCS (`23E244`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,189,424 | 21,340 | 4,672 / 46,979 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.5-vr101` | CloudOS 26.5 (`23F75`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,278,047 | 21,395 | 4,646 / 46,472 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.6-vr101` | CloudOS 26.6 (`23G71`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,277,550 | 21,408 | 4,626 / 45,820 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.7-vr101` | CloudOS 26.7 (`23H20`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,278,453 | 21,400 | 4,844 / 45,945 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2` | CloudOS 27.2 (`24B115`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,095,040 | 17,476 | 4,882 / 36,818 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2-vr101-rel` | CloudOS 27.2 (`24B115`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,094,700 | 17,424 | 4,670 / 37,014 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2.1-vr101` | CloudOS 27.2.1 (`24B156`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,093,870 | 17,444 | 4,754 / 36,117 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2.1-vr101-rel` | CloudOS 27.2.1 (`24B156`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,094,450 | 17,424 | 4,685 / 37,607 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |

#### 2. CloudOS + Real iOS/iPadOS Userland Matrix (12 Combinations — `--smp 2 --wd 16 --png`)

| Combination | CloudOS | Userland OS / Build | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`gfx`, `iosfc`, `spi48`, `spi49`, `frames`, `png_rc`, PNG B) | `SEP` (`msgs`, `tz0`, `pc`) | `PCI` (`msi`, `fb`) | Userland Milestone | Result |
| --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `fw-ios-18.6.2-on-c18.6` | 18.6 (`22G86`) | iOS 18.6.2 (`22G100`) | 1,048,409 | 14,781 | 4,234 / 36,863 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-18.6.2-on-c26.1` | 26.1 (`23B85`) | iOS 18.6.2 (`22G100`) | 1,084,733 | 21,009 | 4,546 / 38,317 | gfx=28/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-26.4-on-c26.4` | 26.4 (`23E5207q`) | iOS 26.4 (`23E246`) | 1,191,910 | 21,303 | 4,854 / 44,048 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.0-on-c26.4` | 26.4 (`23E5207q`) | iOS 27.0 (`24A437`) | 143,270 | 2,568 | 432 / 2,308 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `initproc exited` (ns=2 subcode=0x6; cross-major ABI) | **FAIL** (27-on-26.4 ABI) |
| `fw-ios-27.0-on-c27.2` | 27.2 (`24B115`) | iOS 27.0 (`24A437`) | 1,041,830 | 17,610 | 5,083 / 36,108 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.0.1-on-c26.4` | 26.4 (`23E5207q`) | iOS 27.0.1 (`24A446`) | 144,065 | 2,643 | 448 / 2,324 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `launchd` -> `initproc exited` (ns=2 subcode=0x6; cross-major ABI) | **FAIL** (27-on-26.4 ABI) |
| `fw-ios-27.0.1-on-c27.2` | 27.2 (`24B115`) | iOS 27.0.1 (`24A446`) | 1,037,332 | 17,466 | 4,710 / 38,017 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ipados-27.0.1-on-c27.2` | 27.2 (`24B115`) | iPadOS 27.0.1 (`24A446`) | 1,038,462 | 17,368 | 5,060 / 36,734 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.1-on-c27.2` | 27.2 (`24B115`) | iOS 27.1 (`ARM64E_X1`) | 50,645 | 127 | 3 / 2 | gfx=22/15, iosfc=2/6, spi48=0, spi49=8, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a50` | msi=0, fb=0 | `exec /sbin/launchd errno 86` (`ARM64E_X1`) | **EXPECTED_EBADARCH** |
| `fw-ios-27.2-on-c27.2` | 27.2 (`24B115`) | iOS 27.2 (`24B119`) | 1,098,117 | 17,600 | 4,691 / 36,812 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.3-on-c27.2` | 27.2 (`24B115`) | iOS 27.3 (`24C69`) | 1,098,962 | 17,472 | 4,674 / 36,531 | gfx=28/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.3-on-c27.2.1` | 27.2.1 (`24B156`) | iOS 27.3 (`24C69`) | 1,100,391 | 17,310 | 4,872 / 36,621 | gfx=28/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |

#### 3. Flagship Stress Modes (5/5 PASS)

| Test | CloudOS | Flags | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`frames`, PNG B) | `SEP` (`msgs`, `tz0`, `pc`) | `PCI` (`msi`, `fb`) | Milestone | Result |
| --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `stress-26.4-sepos` | 26.4 (`23E5207q`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,198,602 | 21,208 | 4,615 / 43,943 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007014` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `enable_usb` | **PASS** |
| `stress-27.2-sepos` | 27.2 (`24B115`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,096,265 | 17,454 | 4,846 / 38,022 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007af4` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `enable_usb` | **PASS** |
| `stress-27.2.1-sepos` | 27.2.1 (`24B156`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,096,776 | 17,454 | 4,851 / 37,670 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007af4` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `enable_usb` | **PASS** |
| `stress-26.4-bootdisk` | 26.4 (`23E5207q`) | `--smp 2 --boot-disk --disk virtio_apfs_root.img --wd 14 --png` | 71,139 | 107 | 0 / 0 | `frames=0`, 44,342 B | msgs=20, tz0=0, `0x2019a50` | msi=61, fb=0 | VirtIO-blk `disk0s1` APFS `nx_mount` xid 2 -> expected unpatched `rootvp not authenticated @bsd_init.c:979` | **PASS** |
| `stress-27.2-disk` | 27.2 (`24B115`) | `--smp 4 --disk test_disk.img --wd 14 --png` | 1,096,892 | 17,411 | 4,961 / 36,705 | `frames=1`, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=9, fb=0 | SMP4 (`psci_on=3`) + VirtIO-blk attach -> `enable_usb` | **PASS** |

---

### Apple M5 Pro Full Firmware Matrix Verification Report (37 Runs)

- **Host:** Apple M5 Pro (18 cores, 64 GB RAM, `arm64`), macOS 27.3 (`26C62`), **Strict Full SIP (`enabled`)**
- **Probed Hardware Regs (`37/37` + E2E):** `hw_regs=dbg45:1,csv2_2:0,amair:1,afsr0:0,mdccint:1` (`ID_AA64PFR0_EL1=0x1101000010110011`, `ID_AA64DFR0_EL1=0x10305006`)
- **Binary / Entitlements:** `VPhone.bundle/Contents/MacOS/vphone-hv` (`234,784 B`), `com.apple.security.hypervisor = true` ONLY (`ValidateBundle.sh` PASS); all 37 runs completed in 73 s; `pgrep -fl vphone-hv` verified empty on completion.

#### 1. Standalone CloudOS Matrix (20/20 PASS — `--smp 2 --wd 14 --png`)

| Combination | CloudOS Version / Build | Board / Variant | Flags | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`gfx`, `iosfc`, `spi48`, `spi49`, `frames`, `png_rc`, PNG B) | `SEP` (`msgs`, `tz0`, `pc`) | `PCI` (`msi`, `fb`) | Userland Milestone | Result |
| --- | --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `fw-18.1-vr101` | CloudOS 18.1 (`22B83`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 996,820 | 13,745 | 2,299 / 31,474 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.6-vr101` | CloudOS 18.6 (`22G86`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,050,958 | 14,841 | 4,310 / 37,364 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.7.2-vr101` | CloudOS 18.7.2 (`22H43`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,051,171 | 14,810 | 4,282 / 38,586 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.7.2-vr101-rel` | CloudOS 18.7.2 (`22H43`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,050,550 | 14,831 | 4,266 / 36,807 | gfx=24/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.1-vphone` | CloudOS 26.1 (`23B85`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,132,917 | 21,854 | 4,497 / 39,407 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.1-vr101` | CloudOS 26.1 (`23B85`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,132,541 | 21,827 | 4,567 / 38,736 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.2-vphone` | CloudOS 26.2 (`23C55`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,136,687 | 21,804 | 4,733 / 39,142 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.3-vphone` | CloudOS 26.3 (`23D129`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,132,015 | 21,811 | 4,607 / 38,766 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vphone-res` | CloudOS 26.4 (`23E5207q`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,202,463 | 21,158 | 4,742 / 44,141 | gfx=25/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vphone-rel` | CloudOS 26.4 (`23E5207q`) | `vphone600ap` / Release | `--smp 2 --wd 14 --png` | 1,200,166 | 21,193 | 4,642 / 43,730 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vr101-res` | CloudOS 26.4 (`23E5207q`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,200,573 | 21,189 | 4,561 / 44,118 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vr101-rel` | CloudOS 26.4 (`23E5207q`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,197,797 | 21,193 | 4,658 / 44,256 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-fcs-vr101` | CloudOS 26.4 FCS (`23E244`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,188,761 | 21,360 | 4,647 / 43,902 | gfx=37/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.5-vr101` | CloudOS 26.5 (`23F75`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,275,849 | 21,346 | 4,672 / 45,841 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.6-vr101` | CloudOS 26.6 (`23G71`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,275,748 | 21,385 | 4,698 / 44,859 | gfx=25/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.7-vr101` | CloudOS 26.7 (`23H20`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,276,983 | 21,423 | 4,658 / 44,697 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2` | CloudOS 27.2 (`24B115`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,086,946 | 17,377 | 4,686 / 39,121 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2-vr101-rel` | CloudOS 27.2 (`24B115`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,089,415 | 17,428 | 4,716 / 40,621 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2.1-vr101` | CloudOS 27.2.1 (`24B156`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,087,609 | 17,229 | 4,805 / 41,634 | gfx=25/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2.1-vr101-rel` | CloudOS 27.2.1 (`24B156`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,089,304 | 17,322 | 4,760 / 39,844 | gfx=25/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |

#### 2. CloudOS + Real iOS/iPadOS Userland Matrix (12 Combinations — `--smp 2 --wd 16 --png`)

| Combination | CloudOS | Userland OS / Build | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`gfx`, `iosfc`, `spi48`, `spi49`, `frames`, `png_rc`, PNG B) | `SEP` (`msgs`, `tz0`, `pc`) | `PCI` (`msi`, `fb`) | Userland Milestone | Result |
| --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `fw-ios-18.6.2-on-c18.6` | 18.6 (`22G86`) | iOS 18.6.2 (`22G100`) | 1,049,432 | 14,830 | 4,305 / 36,742 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-18.6.2-on-c26.1` | 26.1 (`23B85`) | iOS 18.6.2 (`22G100`) | 1,082,498 | 20,990 | 4,489 / 36,661 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-26.4-on-c26.4` | 26.4 (`23E5207q`) | iOS 26.4 (`23E246`) | 1,191,294 | 21,266 | 4,743 / 43,290 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.0-on-c26.4` | 26.4 (`23E5207q`) | iOS 27.0 (`24A437`) | 143,433 | 2,599 | 437 / 2,314 | gfx=22/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `launchd` -> `initproc exited` (ns=2 subcode=0x6; cross-major ABI) | **FAIL** (27-on-26.4 ABI) |
| `fw-ios-27.0-on-c27.2` | 27.2 (`24B115`) | iOS 27.0 (`24A437`) | 1,030,196 | 17,319 | 4,689 / 40,567 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.0.1-on-c26.4` | 26.4 (`23E5207q`) | iOS 27.0.1 (`24A446`) | 143,780 | 2,598 | 448 / 2,382 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a3c` | msi=3, fb=0 | `launchd` -> `initproc exited` (ns=2 subcode=0x6; cross-major ABI) | **FAIL** (27-on-26.4 ABI) |
| `fw-ios-27.0.1-on-c27.2` | 27.2 (`24B115`) | iOS 27.0.1 (`24A446`) | 1,029,246 | 17,330 | 4,679 / 41,963 | gfx=25/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ipados-27.0.1-on-c27.2` | 27.2 (`24B115`) | iPadOS 27.0.1 (`24A446`) | 1,030,027 | 17,316 | 4,690 / 40,804 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a30` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.1-on-c27.2` | 27.2 (`24B115`) | iOS 27.1 (`ARM64E_X1`) | 78,089 | 133 | 3 / 2 | gfx=28/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `exec /sbin/launchd errno 86` (`ARM64E_X1`) | **EXPECTED_EBADARCH** |
| `fw-ios-27.2-on-c27.2` | 27.2 (`24B115`) | iOS 27.2 (`24B119`) | 1,090,144 | 17,581 | 4,883 / 42,807 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.3-on-c27.2` | 27.2 (`24B115`) | iOS 27.3 (`24C69`) | 1,092,263 | 17,478 | 4,670 / 39,848 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a50` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.3-on-c27.2.1` | 27.2.1 (`24B156`) | iOS 27.3 (`24C69`) | 1,091,960 | 17,398 | 4,692 / 39,068 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0, `0x2019a4c` | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |

#### 3. Flagship Stress Modes (5/5 PASS)

| Test | CloudOS | Flags | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`frames`, PNG B) | `SEP` (`msgs`, `tz0`, `pc`) | `PCI` (`msi`, `fb`) | Milestone | Result |
| --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `stress-26.4-sepos` | 26.4 (`23E5207q`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,198,738 | 21,226 | 4,564 / 44,924 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007014` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `enable_usb` | **PASS** |
| `stress-27.2-sepos` | 27.2 (`24B115`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,096,774 | 17,477 | 4,859 / 37,980 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007af4` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `enable_usb` | **PASS** |
| `stress-27.2.1-sepos` | 27.2.1 (`24B156`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,096,274 | 17,437 | 4,659 / 37,904 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007af4` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `enable_usb` | **PASS** |
| `stress-26.4-bootdisk` | 26.4 (`23E5207q`) | `--smp 2 --boot-disk --disk virtio_apfs_root.img --wd 14 --png` | 71,198 | 116 | 0 / 0 | `frames=0`, 44,342 B | msgs=20, tz0=0, `0x2019a3c` | msi=61, fb=0 | VirtIO-blk `disk0s1` APFS `nx_mount` xid 2 -> expected unpatched `rootvp not authenticated @bsd_init.c:979` | **PASS** |
| `stress-27.2-disk` | 27.2 (`24B115`) | `--smp 4 --disk test_disk.img --wd 14 --png` | 1,097,777 | 17,483 | 4,772 / 37,233 | `frames=1`, 49,100 B | msgs=20, tz0=0, `0x2019a44` | msi=9, fb=0 | SMP4 (`psci_on=3`) + VirtIO-blk attach -> `enable_usb` | **PASS** |

---

### Apple M6 Full Firmware Matrix Verification Report (37 Runs)

- **Host:** Apple M6 (12 cores, 32 GB RAM, `arm64`), macOS 27.2.1 (`26B131`), **Strict Full SIP (`enabled`)**
- **Probed Hardware Regs (`37/37`):** `hw_regs=dbg45:1,csv2_2:0,amair:0,afsr0:0,mdccint:1` (`ID_AA64PFR0_EL1=0x1101000030110011`, `ID_AA64DFR0_EL1=0x10305006` — 2-exit probe automatically detects M6's EL2 VM-exit zeroing of `AMAIR_EL1` and RAZ/WI `AFSR0_EL1`, while enabling full 64-bit `MDCCINT_EL1` and `DBGBVR4/5_EL1`)
- **Entitlements / Build:** `com.apple.security.hypervisor = true` ONLY; `make clean && make -j8` (`-Wall -Wextra -Werror`, 0 warnings, `234,784 B`); `pgrep -fl vphone-hv` verified empty on completion.

#### 1. Standalone CloudOS Matrix (20/20 PASS — `--smp 2 --wd 14 --png`)

| Combination | CloudOS Version / Build | Board / Variant | Flags | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`gfx`, `iosfc`, `spi48`, `spi49`, `frames`, `png_rc`, PNG B) | `SEP` (`msgs`, `tz0`) | `PCI` (`msi`, `fb`) | Userland Milestone | Result |
| --- | --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `fw-18.1-vr101` | CloudOS 18.1 (`22B83`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,014,004 | 13,736 | 2,275 / 31,398 | gfx=24/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.6-vr101` | CloudOS 18.6 (`22G86`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,069,432 | 14,788 | 4,205 / 38,375 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.7.2-vr101` | CloudOS 18.7.2 (`22H43`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,073,376 | 14,784 | 4,206 / 37,131 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-18.7.2-vr101-rel` | CloudOS 18.7.2 (`22H43`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,073,239 | 14,810 | 4,235 / 37,357 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.1-vphone` | CloudOS 26.1 (`23B85`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,157,600 | 21,831 | 4,676 / 39,106 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.1-vr101` | CloudOS 26.1 (`23B85`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,156,016 | 21,852 | 4,653 / 38,923 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.2-vphone` | CloudOS 26.2 (`23C55`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,160,569 | 21,815 | 4,585 / 38,445 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.3-vphone` | CloudOS 26.3 (`23D129`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,154,809 | 21,799 | 4,593 / 38,903 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vphone-res` | CloudOS 26.4 (`23E5207q`) | `vphone600ap` / Research | `--smp 2 --wd 14 --png` | 1,225,364 | 21,182 | 4,547 / 44,194 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vphone-rel` | CloudOS 26.4 (`23E5207q`) | `vphone600ap` / Release | `--smp 2 --wd 14 --png` | 1,222,588 | 21,229 | 4,817 / 43,523 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vr101-res` | CloudOS 26.4 (`23E5207q`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,221,609 | 21,177 | 4,588 / 45,130 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-vr101-rel` | CloudOS 26.4 (`23E5207q`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,223,386 | 21,188 | 4,757 / 44,387 | gfx=34/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.4-fcs-vr101` | CloudOS 26.4 FCS (`23E244`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,210,168 | 21,308 | 4,707 / 44,382 | gfx=25/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.5-vr101` | CloudOS 26.5 (`23F75`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,302,339 | 21,413 | 4,700 / 46,069 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.6-vr101` | CloudOS 26.6 (`23G71`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,300,976 | 21,370 | 4,772 / 45,608 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-26.7-vr101` | CloudOS 26.7 (`23H20`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,301,453 | 21,439 | 4,631 / 45,088 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `enable_usb` | **PASS** |
| `fw-27.2` | CloudOS 27.2 (`24B115`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,124,055 | 17,511 | 4,854 / 36,977 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `xpcproxy` | **PASS** |
| `fw-27.2-vr101-rel` | CloudOS 27.2 (`24B115`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,122,471 | 17,501 | 5,018 / 36,760 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `xpcproxy` | **PASS** |
| `fw-27.2.1-vr101` | CloudOS 27.2.1 (`24B156`) | `vresearch101ap` / Research | `--smp 2 --wd 14 --png` | 1,122,034 | 17,475 | 4,880 / 37,317 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `xpcproxy` | **PASS** |
| `fw-27.2.1-vr101-rel` | CloudOS 27.2.1 (`24B156`) | `vresearch101ap` / Release | `--smp 2 --wd 14 --png` | 1,121,228 | 17,390 | 5,406 / 43,146 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `driverkitd` -> `restored_external` -> `xpcproxy` | **PASS** |

#### 2. CloudOS + Real iOS/iPadOS Userland Matrix (12 Combinations — `--smp 2 --wd 16 --png`)

| Combination | CloudOS | Userland OS / Build | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`gfx`, `iosfc`, `spi48`, `spi49`, `frames`, `png_rc`, PNG B) | `SEP` (`msgs`, `tz0`) | `PCI` (`msi`, `fb`) | Userland Milestone | Result |
| --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `fw-ios-18.6.2-on-c18.6` | 18.6 (`22G86`) | iOS 18.6.2 (`22G100`) | 1,072,049 | 14,818 | 4,249 / 37,684 | gfx=27/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-18.6.2-on-c26.1` | 26.1 (`23B85`) | iOS 18.6.2 (`22G100`) | 1,107,009 | 20,997 | 4,560 / 37,494 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0 | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-26.4-on-c26.4` | 26.4 (`23E5207q`) | iOS 26.4 (`23E246`) | 1,215,573 | 21,257 | 4,683 / 44,187 | gfx=28/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `restored_external` -> `enable_usb` | **PASS** |
| `fw-ios-27.0-on-c26.4` | 26.4 (`23E5207q`) | iOS 27.0 (`24A437`) | 166,369 | 2,620 | 445 / 2,300 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `initproc exited` (ns=2 subcode=0x6; cross-major ABI) | **FAIL** (27-on-26.4 ABI) |
| `fw-ios-27.0-on-c27.2` | 27.2 (`24B115`) | iOS 27.0 (`24A437`) | 1,064,285 | 17,552 | 4,784 / 36,091 | gfx=37/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `restored_external` -> `driverkitd` -> `xpcproxy` | **PASS** |
| `fw-ios-27.0.1-on-c26.4` | 26.4 (`23E5207q`) | iOS 27.0.1 (`24A446`) | 165,771 | 2,586 | 430 / 2,294 | gfx=25/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0 | msi=3, fb=0 | `launchd` -> `initproc exited` (ns=2 subcode=0x6; cross-major ABI) | **FAIL** (27-on-26.4 ABI) |
| `fw-ios-27.0.1-on-c27.2` | 27.2 (`24B115`) | iOS 27.0.1 (`24A446`) | 1,067,127 | 17,485 | 4,913 / 36,755 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `restored_external` -> `driverkitd` -> `xpcproxy` | **PASS** |
| `fw-ipados-27.0.1-on-c27.2` | 27.2 (`24B115`) | iPadOS 27.0.1 (`24A446`) | 1,064,686 | 17,547 | 4,928 / 39,181 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `restored_external` -> `driverkitd` -> `xpcproxy` | **PASS** |
| `fw-ios-27.1-on-c27.2` | 27.2 (`24B115`) | iOS 27.1 (`ARM64E_X1`) | 100,469 | 138 | 3 / 2 | gfx=28/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0 | msi=3, fb=0 | APFS `nx_mount` -> `exec /sbin/launchd errno 86` (`ARM64E_X1`) | **EXPECTED_EBADARCH** |
| `fw-ios-27.2-on-c27.2` | 27.2 (`24B115`) | iOS 27.2 (`24B119`) | 1,122,222 | 17,366 | 4,882 / 38,167 | gfx=31/18, iosfc=3/7, spi48=1, spi49=11, frames=1, png_rc=0, 49,100 B | msgs=20, tz0=0 | msi=3, fb=0 | `restored_external` -> `driverkitd` -> `xpcproxy` | **PASS** |
| `fw-ios-27.3-on-c27.2` | 27.2 (`24B115`) | iOS 27.3 (`24C69`) | 1,125,374 | 17,468 | 4,678 / 35,796 | gfx=28/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0 | msi=3, fb=0 | `restored_external` -> `driverkitd` -> `xpcproxy` | **PASS** |
| `fw-ios-27.3-on-c27.2.1` | 27.2.1 (`24B156`) | iOS 27.3 (`24C69`) | 1,125,264 | 17,471 | 4,885 / 36,818 | gfx=28/17, iosfc=2/6, spi48=0, spi49=10, frames=0, png_rc=0, 44,342 B | msgs=20, tz0=0 | msi=3, fb=0 | `restored_external` -> `driverkitd` -> `xpcproxy` | **PASS** |

#### 3. Flagship Stress Modes (5/5 PASS)

| Test | CloudOS | Flags | Total HVCs | `er` | Shadow (`full`/`va`) | `PG` (`frames`, PNG B) | `SEP` (`msgs`, `tz0`, `pc`) | `PCI` (`msi`, `fb`) | Milestone | Result |
| --- | --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- |
| `stress-26.4-sepos` | 26.4 (`23E5207q`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,225,959 | 21,191 | 4,666 / 44,604 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007014` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `enable_usb` | **PASS** |
| `stress-27.2-sepos` | 27.2 (`24B115`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,120,161 | 17,348 | 4,658 / 37,398 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007af4` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `restored_external` | **PASS** |
| `stress-27.2.1-sepos` | 27.2.1 (`24B156`) | `--smp 4 --sepos-preboot --wd 16 --png` | 1,121,556 | 17,505 | 4,646 / 38,980 | `frames=1`, 49,100 B | msgs=25, tz0=1, `0xffffffff00007af4` | msi=3, fb=0 | Live SEPOS TZ0 + SMP4 (`psci_on=3`) -> `restored_external` | **PASS** |
| `stress-26.4-bootdisk` | 26.4 (`23E5207q`) | `--smp 2 --boot-disk --disk virtio_apfs_root.img --wd 14 --png` | 92,454 | 108 | 0 / 0 | `frames=0`, 44,342 B | msgs=20, tz0=0 | msi=60, fb=0 | VirtIO-blk `disk0s1` APFS `nx_mount` xid 2 -> expected unpatched `rootvp not authenticated @bsd_init.c:979` | **PASS** |
| `stress-27.2-disk` | 27.2 (`24B115`) | `--smp 4 --disk test_disk.img --wd 14 --png` | 1,124,879 | 17,491 | 4,846 / 38,950 | `frames=1`, 49,100 B | msgs=20, tz0=0 | msi=9, fb=0 | SMP4 (`psci_on=3`) + VirtIO-blk attach -> `restored_external` | **PASS** |
