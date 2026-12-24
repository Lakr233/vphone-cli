[SIP-Free `Hypervisor.framework` Trap-and-Emulate Verification for `vphone600` (`OpenAVB` + `OpenSEP` + `LLB` + `SPTM` + `TXM` + `kernelcache.research.vphone600` -> `arm64e` `EL0` `launchd`)](../sip_free_hypervisor_vphone600_verification.md)

# Experiment 9: Full Stock iPadOS 27.0.1 Userland, Live `AppleSEPOS` APFS Decryption, `SpringBoard`, `vphoned` VSOCK Control, and In-Process Metal GPU under Strict Full SIP

Extending `VPhoneHypervisor/` from CloudOS restore ramdisks and early `dyld[1]` bring-up to **full stock encrypted iPadOS 27.0.1 (`24A446`, `j410ap` / `iPad16,1`, `iPhone99,11`) userland** under **Strict Full SIP (`csrutil status: enabled`)** with **only `com.apple.security.hypervisor = true`** uncovered and resolved six architectural bottlenecks (`4,082` total LOC across 7 source files, `-46.5%` vs the `7,635`-LOC prototype, zero compiler warnings under `-Wall -Wextra -Werror -O2`):

## 1. Six Architectural Breakthroughs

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
   - Superseded: guest graphics now run in the framework's service, see [Graphics Memory the Guest Took Back](../graphics_released_memory.md). The original record follows.
   - On macOS 27.3, `PGDeviceDescriptor.enableProcessIsolation` defaults to `YES`, attempting to spawn privileged `ParavirtualizedGraphicsGPUTask` XPC helpers. Setting `enableProcessIsolation = NO` runs Metal command submission and `PGIOSurfaceHostDevice` in-process under Strict Full SIP, increasing full-iPadOS GPU MMIO/IRQ throughput **7.3x** (`gfx=(79/64) -> (580/470)`, `spi49=57 -> 463`) and unblocking `PGIOSurfaceHostDevice` (`iosfc=(2/6) spi48=0 -> (24/28) spi48=22`), while delivering live `frames=1` on CloudOS 26.1–27.2.

## 2. Verified Full Stock iPadOS 27.0.1 Userland Output (Apple M5 Pro, Strict Full SIP `enabled`, `com.apple.security.hypervisor` Only)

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

## 3. Post-iOS CloudOS Regression Matrix (Apple M5 Pro, Strict Full SIP `enabled` — 6/6 PASS, `4,082` LOC)

| Guest Release | Mode / Flags | HVCs (14s) | `ParavirtualizedGraphics` | `AppleSEPOS` / `OpenSEP` | Result |
| --- | --- | ---: | --- | --- | --- |
| **CloudOS 18.7.2 (`vresearch101ap`)** | `--smp 2 --wd 14` | 3,694,497 | `gfx=(21/17) iosfc=(2/6) spi49=10` | `isv0=1 msgs=20` | **PASS** (`restored_extern[3]`, `driverkitd[4]`) |
| **CloudOS 26.1 (`vphone600ap`)** | `--smp 2 --wd 14` | 5,424,451 | `gfx=(31/18) iosfc=(3/7) spi48=1 spi49=11 frames=1` | `isv0=1 msgs=20` | **PASS** (`restored_extern[6]`, `driverkitd[4]`) |
| **CloudOS 26.4 `RELEASE` (`vphone600ap`)** | `--smp 2 --wd 14` | — | `gfx=(31/18) iosfc=(3/7) spi48=1 spi49=11 frames=1` | `isv0=1 msgs=20` | **PASS** (`restored_extern[6]`, `driverkitd[4]`) |
| **CloudOS 26.6 (`vresearch101ap`)** | `--smp 2 --wd 14` | 7,001,278 | `gfx=(28/18) iosfc=(3/7) spi48=1 spi49=11 frames=1` | `isv0=1 msgs=20` | **PASS** (`IOMobileFramebufferUserClient`, `restored_extern[6]`) |
| **CloudOS 27.2 (`vresearch101ap`)** | `--smp 2 --wd 14` | 4,875,382 | `gfx=(31/18) iosfc=(3/7) spi48=1 spi49=11 frames=1` | `isv0=1 msgs=20` | **PASS** (`IOMobileFramebufferUserClient`, `restored_extern[6]`) |
| **CloudOS 27.2 (`vresearch101ap`)** | `--smp 4 --sepos-preboot --wd 14` | 4,709,245 | `gfx=(31/18) iosfc=(3/7) spi48=1 spi49=11 frames=1` | **`tz0=1 pc=0xffffffff00007af4 msgs=25`** | **PASS** (`psci_on=3`, dual-VM `SEPOS` + 4-core XNU) |

---
