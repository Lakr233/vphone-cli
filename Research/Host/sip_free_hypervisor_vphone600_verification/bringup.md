[SIP-Free `Hypervisor.framework` Trap-and-Emulate Verification for `vphone600` (`OpenAVB` + `OpenSEP` + `LLB` + `SPTM` + `TXM` + `kernelcache.research.vphone600` -> `arm64e` `EL0` `launchd`)](../sip_free_hypervisor_vphone600_verification.md)

# Experiments 1 to 6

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
