# VirtIO memory balloon evaluation

Whether `VZVirtioTraditionalMemoryBalloonDevice` can return idle RAM from a
running iOS or iPadOS guest to the Mac without shutting the guest down
([#1005](https://github.com/Lakr233/vphone-cli/issues/1005)). Evaluated on
2026-12-09 on an Apple Silicon Mac (`Mac17,9`, 64 GiB RAM), macOS 27.2.1
(`26B131`), against a disposable `vm clone --new-identity` copy of an
`iPad16,1` guest running iPadOS 27.0.1 (`24A446`) on a `cloudOS` 26.4
(`23E5207q`, `vphone600`) kernel, configured with 4096 MiB RAM, 9 vCPUs, and
the SEP coprocessor on OpenSEP.

## Summary

Stock `VZVirtioTraditionalMemoryBalloonDevice` is broken and unsafe on unpatched
Apple Silicon XNU guests, for two independent reasons detailed below. However,
because `vphone` owns the guest kernel patcher (`kernel-cfw-virtio_balloon`),
the host VirtIO transport (`VPhoneVirtioMemoryBalloonDevice` over
`VZCustomVirtioDeviceConfiguration`, `deviceID = 5`), and guest pressure
telemetry (`vphoned` `memory.pressure`), `vphone` ships a **native elastic
memory balloon** (`vphone-cli vm config <name> --memory-min <MB|off>` and
`vphone.sock` `{"t":"balloon"}`) that eliminates both defects:

- **Immediate cold-boot host RAM savings (`-3,845.8 MiB` on an 8 GiB iPadOS
  27.0.1 VM):** On an `8192 MiB` guest configured with `--memory-min 4096`,
  reserving `4096 MiB` of unzeroed balloon buffers on `DRIVER_OK` (before
  `launchd` starts) keeps `VirtualMachine.xpc` `ri_phys_footprint` at
  **`4430.25 MiB`** instead of **`8276.01 MiB`**.
- **Closed-loop burst expansion and zero-compressor reclaim:** When a guest
  workload bursts (`2560 MiB` dirty allocation), the host controller monitors
  `vphoned` `memory.pressure` (`kern.memorystatus_level` scaled by boot
  `max_mem`) and automatically deflates the balloon upward (`4096 -> 4608 MiB`,
  up to the `8192 MiB` ceiling) with zero Jetsam kills and zero
  `kIOReturnUnderflow`. Once the burst exits, it gently re-inflates back to the
  `4096 MiB` floor and issues single-page `madvise(page_ptr, 16384, MADV_FREE)`
  per 16 KiB page (`vm.free_shared` advancing 1:1) so macOS `vm_pageout_scan`
  can evict dirtied Stage-2 pages in O(1) without `vm_compressor` or swap.
- **Fail-closed safety against older kernels:** `vphone-vm` attaches the balloon
  device only when the machine's `PatchReceipt.plist` lists
  `kernel-cfw-virtio_balloon` under `Parts.kernelcache.Patches` (installed on
  new VMs under `standard`/`experimental`, or added to existing VMs via
  `vphone-cli cfw update-kernel <name>`).

### Why stock `VZVirtioTraditionalMemoryBalloonDevice` fails on unpatched guests

Two independent defects block runtime reclaim on stock `Virtualization.framework`
+ unpatched `AppleVirtIO.kext`:

1. **Guest driver 4x over-allocation and irreversible deflate underflow
   (`com.apple.driver.AppleVirtIO`).** `AppleVirtIOBalloon` is compiled into
   `AppleVirtIO.kext` in every supported `vphone600` kernelcache recipe
   (`18.x`, `26.x`, `27.2`) and binds to `VZVirtioTraditionalMemoryBalloonDevice`
   (`0x00051af4`). However, `AppleVirtIOBalloonMemory` converts VirtIO's fixed
   4 KiB page counts (`num_pages`) into `0x4000`-byte (16 KiB)
   `IOBufferMemoryDescriptor` allocations using `0x4000 / PAGE_SIZE` instead of
   `0x4000 / 0x1000`. On `arm64e` (`PAGE_SIZE = 0x4000`), that divisor is `1`
   instead of `4`:
   - Every inflate request wires **4x** the requested bytes in the guest while
     reporting all four 4 KiB sub-PFNs per 16 KiB buffer to the host.
   - The driver records `4 * D` VirtIO pages as its current balloon size while
     holding `D` descriptors in its `OSArray`. When the host raises
     `targetVirtualMachineMemorySize` back to `memorySize` (`num_pages = 0`),
     `removePages` checks `D >= 4 * D`, underflows with `0xe00002bd`, and frees
     nothing. Once inflated, the balloon cannot be deflated back to zero
     without rebooting the guest.
2. **Host `Virtualization.framework` keeps the full `ri_phys_footprint`
   (`FB22614752`).** Even after the guest hands 960 MiB (`245,760` valid 4 KiB
   PFNs) to `Virtualization.framework`, the host VM service only marks the
   backing pages `MADV_FREE_REUSABLE`: `vmmap` `DIRTY` drops by ~856 MiB and
   `vm.page_reusable_count` rises by +773.6 MiB, while the VM service's
   `ri_phys_footprint` (`4236.3 -> 4238.6 MiB`) and `ri_resident_size` do not
   decrease. Even if the two `0x4000 / PAGE_SIZE` divisions in
   `AppleVirtIO.kext` were patched in the guest kernelcache, `Virtualization`
   would still charge the committed pages to the VM service's physical
   footprint.

## Static analysis of `AppleVirtIOBalloon`

Inspected in the `vphone600` donor KDK `AppleVirtIO` Mach-O (`cloudOS` 26.4
`23E5207q`, `KDK_26.4_23E5207i.kdk/System/Library/Extensions/AppleVirtIO.kext/AppleVirtIO`)
and cross-checked against the staged `27.2` (`24B119`) `AppleVirtIO` binary.

### Matching, features, and IORegistry surface

- `Info.plist` declares personality `AppleVirtIOBalloon` matching
  `IOProviderClass = AppleVirtIOTransport` and `IOVirtIOPrimaryMatch =
  0x00051af4` (VirtIO traditional memory balloon, PCI device `0x1002` / VirtIO
  device ID `5`).
- In `AppleVirtIOBalloon::start(IOService *)` (`0x32644` in `26.4`), the driver
  negotiates device features (`0x32528`), OR-ing bits `0`
  (`VIRTIO_BALLOON_F_MUST_TELL_HOST`) and `1` (`VIRTIO_BALLOON_F_STATS_VQ`)
  into its driver mask and masking against host-offered features (`this+0xb8`).
  `Virtualization.framework` offers only bits `0` (`MUST_TELL_HOST`) and `2`
  (`DEFLATE_ON_OOM`), so `inflateq` (`vq[0]`, `this+0x90`) and `deflateq`
  (`vq[1]`, `this+0x98`) are configured while `statsq` (`vq[2]`, `this+0xa0`)
  is skipped (`0x328c4`).
- `start` sets `DRIVER_OK` and calls `IOService::registerService(0)`
  (`0x329f8`), so an `AppleVirtIOBalloon` node appears in the `IOService`
  plane. It makes no `setProperty` calls: neither `num_pages` nor `actual` is
  exposed in IORegistry. `actual` is written only to VirtIO device config
  offset `+0x4` (`0x32b9c` on inflate completion, `0x32d54` on deflate
  completion).

### The `0x4000 / PAGE_SIZE` bug on 16 KiB kernels

The VirtIO 1.2 balloon specification (§5.5.4) defines `num_pages`, `actual`,
and queue PFNs in fixed 4 KiB (`0x1000`) units (`VIRTIO_BALLOON_PFN_SHIFT =
12`), independent of the guest's architectural page size.

Three parts of `AppleVirtIO` encode the 4 KiB unit for `0x4000`-byte (16 KiB)
buffers:

- `AppleVirtIOBalloonMemory::initWithCount` (`0x2fcb4` in `26.4`, `0x30c74` in
  `27.2`) allocates fixed `0x4000`-byte buffers with `0x4000` alignment via
  `IOBufferMemoryDescriptor::withOptions(0x10, 0x4000, 0x4000)` (`0x2fd40`)
  and wires each with `prepare(0)` (`0x2fd84`).
- `AppleVirtIOBalloonMemory::getVirtioPageCount` (`0x2ff48`) returns
  `array->getCount() << 2` (`ubfiz x0, x0, #2, #32` at `0x2ff74`), i.e. 4
  VirtIO 4 KiB pages per `0x4000`-byte descriptor.
- `AppleVirtIOBalloonTransaction::init` (`0x8c24`) divides
  `getVirtioPageCount() / array->getCount() = 4` (`0x8d50`) and emits 4
  consecutive 32-bit 4 KiB PFNs (`(pa >> 12) + 0..3`) per descriptor
  (`0x8da4..0x8ddc`).

However, both allocation and removal convert a VirtIO page delta `N` into a
descriptor count by dividing `0x4000` by `1 << _PAGE_SHIFT_CONST` (`PAGE_SIZE`)
rather than `0x1000`:

| Function | `26.4` (`23E5207q`) | `27.2` (`24B119`) | Instruction sequence | `x86_64` (`PAGE_SHIFT=12`) | `arm64e` (`PAGE_SHIFT=14`) |
| --- | --- | --- | --- | --- | --- |
| `AppleVirtIOBalloonMemory::initWithCount` | `0x2fd0c..0x2fd3c` | `0x30ccc..0x30cfc` | `w8 = 1 << *_PAGE_SHIFT_CONST; x8 = 0x4000 / x8; count = (N + x8 - 1) / x8` | `x8 = 4` -> `N / 4` descriptors (`N * 4 KiB`) | `x8 = 1` -> `N` descriptors (**`N * 16 KiB` = 4x**) |
| `AppleVirtIOBalloonMemory::removePages` | `0x300c4..0x300e4` | `0x31094..0x310b4` | `w8 = 1 << *_PAGE_SHIFT_CONST; x8 = 0x4000 / x8; pop = N / x8; require arrayCount >= pop` | `x8 = 4` -> pops `N / 4` descriptors | `x8 = 1` -> requires `D >= N`, **underflows (`0xe00002bd`) when `N > D`** |

Tracing a request for `N` VirtIO 4 KiB pages on `arm64e`:

1. `AppleVirtIOBalloon::configChangeHandler` (`0x32a08`) reads
   `config.num_pages` (`w2 = N`) and compares it with `this->currentPages`
   (`this+0xb0`, `w1 = 0`), calling `inflate(0, N)` (`0x3301c`).
2. `inflate` allocates `D = N` descriptors of 16 KiB (**`4 * N` KiB wired**),
   submits them on `inflateq`, and adds `getVirtioPageCount()` (`4 * N`) to
   `this->currentPages` (`0x33174..0x33180`), so `this->currentPages` becomes
   `4 * N`.
3. Immediately after `inflate` returns to `configChangeHandler` (`0x32a70`),
   `w2 (N) < w1 (4 * N)` triggers `deflate(4 * N, N)` (`0x331f4`, delta
   `3 * N`), which fails because `this->allocatedMemory` (`this+0xa8`) only
   receives the descriptors asynchronously in `inflateCompleted` (`0x32ba0`).
4. Once `inflateCompleted` appends the `D = N` descriptors, `this->allocatedMemory`
   has `array->getCount() == N` while `this->currentPages == 4 * N`.
   - In `inflateCompleted`'s trailing `configChangeHandler` call (`0x32c08`),
     `deflate(4 * N, N)` asks `removePages` for `3 * N` descriptors;
     `N < 3 * N` underflows (`0x300e0`) and returns `0xe00002bd`.
   - When the host later resets `targetVirtualMachineMemorySize` to full boot
     RAM (`config.num_pages = 0`), `deflate(4 * N, 0)` asks `removePages` for
     `4 * N` descriptors; `N < 4 * N` again underflows and frees zero pages.
   - Even if the host chooses an intermediate target `T = 3 * N` so the delta
     `4 * N - 3 * N = N <= D` succeeds, `removePages` pops all `N` descriptors
     and drops `this->currentPages` to `0`; `deflateCompleted` (`0x32d84`) then
     immediately re-invokes `configChangeHandler`, which sees `0 < 3 * N` and
     inflates `3 * N` descriptors (**`12 * N` KiB**).

This matches the external macOS Tahoe guest report cited in
[#1005](https://github.com/Lakr233/vphone-cli/issues/1005)
([OffloopHQ/tart#1](https://github.com/OffloopHQ/tart/pull/1)), where a 1 GiB
reduction wired ~4.25 GiB in the guest and resetting the target could not
recover the machine (`macOS` and `cloudOS` share `AppleVirtIO.kext`).

## Live probe measurements on iPadOS 27.0.1

A temporary opt-in probe attached
`VZVirtioTraditionalMemoryBalloonDeviceConfiguration` before
`config.validate()`, adjusted `targetVirtualMachineMemorySize` on the main
actor via `vphone.sock`, and sampled:

- **Host attribution:** `proc_pid_rusage(RUSAGE_INFO_V4)` (`ri_phys_footprint`
  and `ri_resident_size`) for `vphone-vm` and both
  `com.apple.Virtualization.VirtualMachine` XPC services holding the bundle's
  state files (with SEP enabled, `Virtualization` spawns one main service for
  guest RAM and `Disk.img`, plus a second ~41 MiB service holding
  `SEPStorage`), alongside `/usr/bin/vmmap --summary` on the main VM service
  and `vm.page_reusable_count` / `vm_statistics64`.
- **Guest telemetry:** `IOServiceGetMatchingService("AppleVirtIOBalloon")`,
  `host_statistics64(HOST_VM_INFO64)` (`wire_count`, `free_count`,
  `compressor_page_count`), and `kern.memorystatus_level` via `vphoned`.

### Baseline and validation

- `config.validate()` accepted `VZVirtioTraditionalMemoryBalloonDeviceConfiguration`
  alongside `VZMacPlatformConfiguration` (`PV=3`), OpenSEP, and the paravirt
  graphics/media/ANE devices.
- The guest booted in 10-16 s and bound `AppleVirtIOBalloon` on
  `AppleVirtIOPCITransport` (`IOVirtIOPrimaryMatch = "0x00051af4"`).
- Unlike Linux `Virtualization` guests (which fault guest RAM lazily), a `PV=3`
  iPadOS guest commits all 4096 MiB at boot (`IOSurface` + `App-Specific Tag 1`
  in `vmmap --summary`). With or without the balloon device attached at full
  target (4096 MiB), after unlocking and warming `Preferences`, `MobileSafari`,
  and 256 MiB of dirty anonymous pages, the main VM service stood at
  `ri_phys_footprint = 4236.2 MiB` (`4294.2 MiB` across `vphone-vm` + main VZ
  service + SEP VZ service).

### Step and recovery matrix

Run A (30 s post-boot settle, isolated small steps):

| Stage | Target (MiB) | Requested reduction | Guest `wired` (MiB) | Guest `memorystatus_level` | Main VZ `phys_footprint` (MiB) | Host `reusable` (MiB) | Observation |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Baseline | 4096 | 0 | 590.6 | 43% | 4145.2 | 1817.9 | `AppleVirtIOBalloon` bound, `currentPages = 0` |
| `-16 MiB` | 4080 (`num_pages = 4,096`) | 16 MiB | 679.2 (`+88.6`, settling to `616.6`) | 41% | 4235.6 | 1850.0 (`+32.1`) | Allocates `4,096` x 16 KiB = 64 MiB (`currentPages = 16,384`) |
| `-64 MiB` | 4032 (`num_pages = 16,384`) | 64 MiB | 616.6 (`+0.0` vs settled `-16 MiB`) | 41% | 4145.4 | 1900.8 | `num_pages (16,384) == currentPages (16,384)`: driver sees zero delta |
| Reset | 4096 (`num_pages = 0`) | 0 | 616.6 (`-0.06`, **no recovery**) | 41% | 4145.4 | 1940.4 | `removePages` underflows (`4,096 < 16,384`); balloon stays wired |

Run B (warmed guest, exercising stepped deflate re-entry and a 960 MiB effective inflate):

| Stage | Target (MiB) | Predicted balloon state from disassembly | Guest `wired` (MiB) | Guest `memorystatus_level` | Main VZ `phys_footprint` (MiB) | Host `reusable` (MiB) | Main VZ `vmmap` `DIRTY` (`IOSurface` + `Tag 1`) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Warm baseline (`2A`) | 4096 | `D = 0`, `current = 0` (0 MiB) | 642.5 | 39% | 4236.3 | 2752.5 | `3.6 GiB + 384.7 MiB` |
| `-16 MiB` (`2B`) then Reset (`2C`) | 4080 -> 4096 | `D = 4,096`, `current = 16,384` (64 MiB trapped) | 656.6 | 39% | 4236.3 | 2942.6 | `3.6 GiB + 381.1 MiB` |
| `-48 MiB` (`2D`, `num_pages = 12,288`) then Reset | 4048 -> 4096 | `16,384 - 12,288 = 4,096 == D` deflates to `0`, then `deflateCompleted` re-inflates `12,288` x 16 KiB = **192 MiB** (`D = 12,288`, `current = 49,152`), trapped on reset | 779.6 (`+137.1` vs `2A`) | 37% | 4146.1 | 2674.4 | `3.5 GiB + 373.8 MiB` |
| `-128 MiB` (`2E`, `num_pages = 32,768`) then Reset (`2F`) | 3968 -> 4096 | `32,768 < current (49,152)`: attempts deflate of `16,384 > D (12,288)`, underflows; stays at **192 MiB** | 798.3 | 32% | 4236.4 | 2700.3 | `3.5 GiB + 373.8 MiB` |
| `-384 MiB` (`2G`, `num_pages = 98,304`) then Reset | 3712 -> 4096 | `98,304 - 49,152 = 49,152` new descriptors (**+768.0 MiB**, total **960.0 MiB**, `D = 61,440`, `current = 245,760`), trapped on reset | **1613.7** (`+815.4` vs `2F`, `+971.2` vs `2A`) | **19%** | **4238.6** (`+2.3` vs `2A`) | **3473.9** (`+773.6` vs `2F`) | **`2.8 GiB + 328.7 MiB`** (`-856 MiB`) |

Every transition in Run B followed the disassembly's exact state machine:

- `Preferences` and `MobileSafari` remained responsive at `19%`
  `memorystatus_level` (2 s relaunch round-trip), and `host_vm.swapouts` did
  not advance (`114,084` throughout), because 960 MiB left ~1 GiB of guest
  compressor/cache headroom on a 4096 MiB VM. Any request >= 1024 MiB on a
  4096 MiB VM attempts to wire >= 4096 MiB and exhausts the guest immediately.
- On the host, handing 960 MiB of guest PFNs to `Virtualization.framework`
  converted ~800 MiB of VZ guest backing pages from `DIRTY` to
  `MADV_FREE_REUSABLE` (`reusable` +773.6 MiB), but the main
  `com.apple.Virtualization.VirtualMachine` process's `ri_phys_footprint`
  remained at 4238.6 MiB.

## Host `Virtualization.framework` and XNU Ledger Mechanics

Disassembling `com.apple.Virtualization.VirtualMachine` (`308.2.7` on macOS
`27.2.1`, `26B131`) alongside XNU (`osfmk/vm/` and `osfmk/arm/pmap/`) and
running standalone `Hypervisor.framework` micro-benchmarks explains why
`ri_phys_footprint` stays flat while idle even when `reusable` rises:

1. **Why VZ uses `MAP_MEM_LEDGER_TAGGED` (`0x1003d52f0`):** The XPC service
   allocates guest RAM in `128 MiB` (`0x8000000`) chunks via
   `mach_make_memory_entry_64(..., MAP_MEM_NAMED_CREATE | MAP_MEM_LEDGER_TAGGED | VM_PROT_ALL /* 0x22007 */)`
   and maps them with `VM_MAKE_TAG(240)` (`App-Specific Tag 1`) before calling
   `hv_vm_map`. Without `MAP_MEM_LEDGER_TAGGED`, pages faulted in both the host
   user `pmap` and HVF's Stage-2 `guest_pmap` are double-billed in
   `task_ledgers.phys_footprint` (~`1.5x-2x`, matching the `~7.3 GiB`
   `resident_bytes` observed on a `4.0 GiB` VM).
2. **Why `MADV_FREE_REUSABLE` does not immediately lower `ri_phys_footprint`:**
   `MAP_MEM_LEDGER_TAGGED` sets `object->vo_ledger_tag = VM_LEDGER_TAG_DEFAULT`
   and `entry->use_pmap = FALSE` (`osfmk/vm/vm_map.c:3527-3535`), billing
   `object->resident_page_count` directly to `task_ledgers.tagged_footprint`
   (`vmmap` surfaces this ledger under its `IOSurface` dirty summary). When VZ's
   traditional balloon handler (`0x1001934b8`) calls
   `madvise(hva, len, MADV_FREE_REUSABLE)`, XNU marks the pages clean and
   reusable (`vm.page_reusable_count` increases 1:1, `+773.6 MiB` on the
   `+768 MiB` step in Run B), but skips `pmap` footprint debits because
   `use_pmap` is false. `tagged_footprint` (`ri_phys_footprint`) only debits
   when `vm_pageout_scan` actually removes clean pages (`vm_page_remove` in
   `osfmk/vm/vm_resident.c:3485-3492`) under host memory pressure — avoiding
   `vm_compressor` and SSD swap — or when a GPA is never faulted in the first
   place.
3. **ARM64 range-`madvise` `PP_ATTR_MODIFIED` caveat (`osfmk/arm/pmap/pmap.c:7405`):**
   When `madvise` is called with `size > PAGE_SIZE` (`> 16 KiB`),
   `vm_object_deactivate_pages` (`osfmk/vm/vm_object.c:2705-2717`) delegates
   ref/mod clearing to `pmap_clear_refmod_range_options(caller_pmap, ...)`,
   which walks `caller_pmap` leaf PTEs. For guest pages dirtied exclusively via
   HVF Stage-2 (`guest_pmap`) with no host user PTE in `caller_pmap`, the range
   walk sees empty user PTEs and leaves `PP_ATTR_MODIFIED` set on the physical
   page, allowing `pmap_disconnect_options(PMAP_OPTIONS_COMPRESSOR_IFF_MODIFIED)`
   (`osfmk/vm/vm_pageout.c:3801`) to re-mark the page dirty during eviction.
   Single-page `madvise(page_ptr, 16384, MADV_FREE)` bypasses the `size > PAGE_SIZE`
   range fast path and clears `PP_ATTR_MODIFIED` by physical `ppnum` across all
   pmaps.
4. **Comparison with Linux guests (`FB22614752`):** Linux `6.18` guests
   (`CONFIG_VIRTIO_BALLOON=y`) deflate cleanly without amplification, confirming
   the same host ledger behavior (`reusable` `+263` to `+520 MiB`, idle
   `ri_phys_footprint` flat until host pageout). Overwriting host mappings from
   outside `VirtualMachine.xpc` without `hv_vm_unmap` leaves Stage-2 holding the
   original `vm_object` reference and desynchronizes `hva` from `gpa`.

## Implemented `vphone` Elastic Memory Balloon Architecture (2026-12-10)

Unlike generic `Virtualization.framework` clients, `vphone` controls the guest
kernel patcher (`KernelCustomFirmwarePatcher`), the guest root daemon
(`vphoned`), and the entitled host VM runner (`vphone-vm`). Combining a 4-word
guest kernel patch with a custom host VirtIO balloon backend solves both the
guest 4x/underflow bug and the host Stage-2 `MAP_MEM_LEDGER_TAGGED` footprint
problem without modifying `VirtualMachine.xpc`:

### 1. Guest kernel patch: `kernel-cfw-virtio_balloon`

Implemented in
`VPhoneExecutable/VPhoneCommand/FirmwarePatcher/Kernel/CustomFirmwarePatches/Drivers/KernelCustomFirmwarePatchVirtioBalloon.swift`
(on in `standard` and `experimental`; blocked in `tvos`, `tvos-4k`, `homeview`,
`homepod-mini`, and `visionos`):

1. **16 KiB hardware-page ratio (`initWithCount` + `removePages`):** Replaces
   both `udiv xRatio, xB, xA` (`0x4000 / (1 << PAGE_SHIFT) == 1`) instructions
   in `AppleVirtIOBalloonMemory` with `movz xRatio, #4` (`0x4000 / 0x1000 == 4`).
   Inflate and deflate are 1:1 accurate and 100% reversible down to `0` PFNs
   without `kIOReturnUnderflow` (`0xe00002bd`).
2. **Non-zeroing single-page balloon allocation (Elastic Boot Ceiling):**
   - In `AppleVirtIOBalloonMemory::initWithCount`, replaces `mov w0, #0x10`
     (`kIOMemoryPhysicallyContiguous`) before
     `IOBufferMemoryDescriptor::withOptions(..., 0x4000, 0x4000)` with
     `movz w0, #0x8000, lsl #16` (`0x80000000`, unused bit 31 of `IOOptionBits`).
     Because each buffer is a single `0x4000`-aligned 16 KiB page, omitting
     `0x10` routes `initWithPhysicalMask` through `IOMallocAligned_internal` ->
     `kernel_memory_allocate` (and frees symmetrically through
     `IOFreeAligned_internal` on deflate).
   - In `IOBufferMemoryDescriptor::initWithPhysicalMask`, replaces
     `mov x3, xFlags` before `bl IOMallocAligned_internal` (`zflags = 0x1004`
     or `0x1024`, where bits `0..1` are `0` and bit `2` is `Z_ZERO = 0x4`) with
     `bic w3, wFlags, wOptions, lsr #29`. When bit 31 of `options` is `0` (every
     other caller in XNU), `wOptions >> 29` is in `0..3` and `w3` is unchanged;
     when bit 31 is `1`, `0x80000000 >> 29 == 0x4` clears `Z_ZERO`, omitting
     `KMA_ZERO` in `vm_page_alloc_list`. The guest kernel wires the physical
     page without writing a single byte to it, so untouched GPAs never trigger a
     Stage-2 fault in `VirtualMachine.xpc`.

Verified across `26.1` release (`23B78`), `26.4` release (`23E5207q`), `26.4`
research (`iPad16,1` `27.0.1` `24A446` restore: `0x10A84CC`, `0x10A84F0`,
`0x10A8884`, `0x2410AF0`), and `27.2` mix (`24B119`).

### 2. Host custom VirtIO device + per-16K `MADV_FREE` + closed-loop controller

Implemented in
`VPhoneExecutable/VPhoneVirtualization/UI/HostDevices/VPhoneVirtioMemoryBalloonDevice.swift`:

1. **Early-boot MSI-X config trigger (`DRIVER_OK`):** `AppleVirtIOBalloon::start`
   enables configuration-change notifications (`vtable + 0x5e8`) four
   instructions before setting `VIRTIO_CONFIG_S_DRIVER_OK`, and returns without
   polling initial `num_pages`. `VPhoneVirtioMemoryBalloonDevice` initializes
   `VZVirtioDeviceSpecificConfiguration` (`deviceID = 5`, 2 virtqueues,
   `VIRTIO_BALLOON_F_MUST_TELL_HOST`) to `num_pages = 0` during PCI reset and
   pushes `0 -> targetPFNs` via `updateDeviceSpecificConfiguration` inside
   `customVirtioDeviceDidAcceptDriverOk:` — inflating the boot ceiling during
   early XNU `IOMatchedAtBoot` before `launchd` starts userland.
2. **Single-page `madvise(pagePtr, 16384, MADV_FREE)`:** On `inflateq` (`vq[0]`),
   PFNs are deduplicated to 16 KiB GPAs (`UInt64(pfn & ~3) << 12`), translated
   through 2 MiB-aligned cached `VZGuestMemoryMapping` slices without user-space
   dereference, and advised with `size == 16384 == PAGE_SIZE`. On unfaulted
   boot-ceiling pages `madvise_free_pages` is a zero-fault no-op; on pages
   previously dirtied by guest Stage-2 writes, `size == PAGE_SIZE` clears
   `PP_ATTR_MODIFIED` and `vmp_dirty` by physical `ppnum`.
3. **Target-adaptive closed-loop watermarks (`VPhoneBalloonWatermarks`):**
   Because XNU computes
   `kern.memorystatus_level = (memorystatus_available_pages * 100) / atop_64(max_mem)`
   against boot `memorySize` rather than the active balloon target, the
   controller converts `memorystatus_level` back to true free bytes
   (`availableBytes = level * memorySize / 100`) and derives thresholds and
   step sizes from `targetGuestMemoryBytes` (`smallTarget` = `<= 3072 MiB`):
   - **Burst relief (deflate):** `+512/+1024 MiB` when
     `availableBytes < clamp(10% * target, 192 MiB, 640 MiB)` or
     `vm_pressure_level >= 4`; `+256/+512 MiB` when
     `availableBytes < clamp(18% * target, 320 MiB, 1152 MiB)` or
     `vm_pressure_level >= 2`.
   - **Host memory pressure (`.warning` / `.critical`):** `-256/-512 MiB` down
     to `minimumMemorySize ?? max(1536 MiB, memorySize / 2)` while
     `availableBytes >= burstThreshold + pressureStep + 128 MiB`.
   - **Post-burst settle (re-inflate):** `-128/-256 MiB` after 2 consecutive
     3 s ticks once `availableBytes >= burstThreshold + reclaimStep + clamp(maxMem / 32, 128 MiB, 256 MiB)`,
     guaranteeing at least `128 MiB` hysteresis above the burst band across
     all envelopes from `1536 MiB` to `16 GiB+`.
   - **Zero-wakeup idle gating:** When no `--memory-min` floor is active, the
     balloon has zero inflated pages, and macOS `DispatchSourceMemoryPressure`
     is `.normal`, the controller cancels its 3 s `vphoned` `memory.pressure`
     polling task completely (0 idle VSOCK wakeups) and wakes it on demand if
     host pressure rises or the balloon inflates.
4. **Configuration and socket control:**
   - Persistent elastic floor: `vphone-cli vm config <name> --memory-min <MB|off>`
     (`minimumMemorySize` in `config.plist`, minimum `1536 MiB`,
     `minimumMemoryMB` in `vm info --json`).
   - Live status & override on `vphone.sock`:
     `{"t":"balloon"}`, `{"t":"balloon","target_mb":4096}`,
     `{"t":"balloon","min_mb":4096,"auto":true}`.

### 3. Live verification on 8192 MiB iPadOS 27.0.1 (`24A446`)

Tested on 2026-12-10 on a clone of `ipad-mini` (`8192 MiB` max RAM, 9 vCPUs,
`iPad16,1` iPadOS `27.0.1` on `cloudOS` `26.4` `23E5207q` updated with
`cfw update-kernel` and `--memory-min 4096`):

| Phase | Active guest target (MiB) | Inflated 16K pages (`actual_pfns`) | Guest `available_mb` (`level`) | Main VZ `ri_phys_footprint` (MiB) | Host `vm.free_shared` (16K pages) | Outcome |
| --- | --- | --- | --- | --- | --- | --- |
| Unballooned `8192 MiB` cold boot | 8192 | `0` (`0`) | 4587 (`56%`) | **8276.01** | 17,284,594 | Full 8 GiB Stage-2 RAM faulted at boot |
| Manual runtime deflate/inflate check (`6144 -> 8192 -> 4096`) | 6144 -> 8192 -> 4096 | `131,072 -> 0 -> 262,144` (`1,048,576`) | 2211 (`27%`) | — | `17,420,059 -> 17,684,092` (**`+264,033`**) | 100% reversible to `0` PFNs; 1:1 `vm.free_shared` advance on `4096 MiB` (`262,144` pages) inflate |
| Elastic Boot Ceiling (`--memory-min 4096`) cold boot | **4096** | `262,144` (`1,048,576`) | 1556 (`19%`) | **4430.25** (**`-3845.76 MiB`**) | 17,965,600 | Boot-reserved 4 GiB never Stage-2-faulted; `madvise_errors = 0` |
| Closed-loop `2560 MiB` dirty guest burst (`auto = true`) | **4096 -> 4608** | `229,376` (`917,504`) | `1146 -> 1556` (`14% -> 19%`) | **4942.34** (`+511.95 MiB`) | 17,970,575 | Auto-deflated `+512 MiB` at `14%`; host footprint grew only by the 512 MiB burst delta; `exit = 0`, zero Jetsam |
| Post-burst closed-loop settle (`t+51s..60s`) | **4608 -> 4352 -> 4096** | `262,144` (`1,048,576`) | 1474 (`18%`) | 4942.34 (clean/evictable) | **18,006,097** (**`+35,522`**) | Stepped `-256 MiB` x 2 back to `4096 MiB` floor with per-16K `MADV_FREE` (`32,768` newly dirtied pages freed to `vm.free_shared`) and held steady |

### 4. Multi-OS and Multi-Device Verification Matrix on Apple M6 (2026-12-10)

Verified end to end across 5 additional guest device, OS, and `cloudOS`
kernelcache combinations on an Apple M6 host (`Mac18,5`, 32 GiB RAM, macOS
`27.2.1` `26B131`), covering `arm64e` and `arm64e.x1` / BTI mixed kernelcaches,
6 GiB and 8 GiB RAM envelopes, 3 full `floor <-> max` reversibility cycles,
closed-loop dirty bursts, host `memory.dump`, guest soft `system.reboot`,
`--block kernel-cfw-virtio_balloon` hot-disable gating, and `tvos-4k` preset
exclusion:

| Case | Guest Device | Userland Build | `cloudOS` Kernel | Max / Floor (MiB) | Cold-Boot Main VZ `ri_phys_footprint` | 3x Full `floor <-> max` Cycles | Dirty Burst & Post-Burst Settle | Lifecycle & Gate Checks |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `M1` | `iPhone19,4` (Duo) | iOS `27.2` (`24B91020`) | `26.4` (`23E5207q`) | `8192 / 4096` | **`4357.51 MiB`** (`1,048,576` PFNs) | 3/3 passed (`0 <-> 1,048,576` PFNs, `madvise_errors = 0`) | `2560 MiB` burst expanded `4096 -> 6144 MiB` (`exit = 0`), settled back to `4096 MiB`; host pageout reclaimed VZ `phys_footprint` live from **`5817.14 -> 4141.92 MiB`** (`resident = 3192.06 MiB`) | Pre-`update-kernel` fail-closed (`supported: false`); `pause`/`resume` passed; soft `system.reboot` re-inflated early (`4350.39 MiB`) |
| `M2` | `iPhone14,6` (SE 3) | iOS `18.6.2` (`22G100`) | `26.1` (`23B85`) | `6144 / 3072` | **`3252.45 MiB`** (`786,432` PFNs, `-2891.55 MiB` vs max) | 3/3 passed (`0 <-> 786,432` PFNs, `madvise_errors = 0`) | `1920 MiB` burst expanded `3072 -> 5120 MiB` (`exit = 0`), settled on untrimmed iOS 18.6.2 to **`3328 MiB`** (`level = 25%`, locked above `22%` safety margin with zero oscillation) | Fresh `vm create` emitted `kernel-cfw-virtio_balloon` in `PatchReceipt.plist` out of the box |
| `M3` | `iPhone17,3` (iPhone 16) | iOS `26.6.2` (`23G90`) | `26.4` (`23E5207q`) | `8192 / 4096` | **`7340.00 MiB`** (`--memory-min off`) -> **`4338.89 MiB`** (`--memory-min 4096`, **`-3001.11 MiB`** same VM) | 3/3 passed (`0 <-> 1,048,576` PFNs, `madvise_errors = 0`) | `2560 MiB` burst (`exit = 0`) + post-burst settle to `4096 MiB` held VZ `phys_footprint` at **`4435.65 MiB`** | Confirmed `--memory-min off` leaves `actual_pfns = 0` at full `8192 MiB` |
| `M4` | `iPhone17,3` (iPhone 16) | iOS `27.2` (`24B119`) | `27.2` (`24B115`, mixed `arm64e.x1` / BTI) | `8192 / 4096` | **`4346.86 MiB`** (`1,048,576` PFNs) | 3/3 passed (`0 <-> 1,048,576` PFNs, `madvise_errors = 0`) | `2560 MiB` burst (`exit = 0`) + settle to `4096 MiB` | `pause`/`resume`, sparse `memory.dump` (`AP.core` `5.30 GB` stored in `0.7s`, VZ `phys_footprint` **`4208.84 MiB`**), soft `system.reboot` (`4401.82 MiB`), and `--block kernel-cfw-virtio_balloon` hot-disable round-trip (`supported: false`) all passed |
| `M5` | `AppleTV14,1` (Apple TV 4K 3rd gen) | tvOS `27.0` (`24J361`) | `26.4` (`23E5207q`) | `4096 / 2048` (`tvos-4k`) | PCI balloon omitted (fail-closed) | N/A (`supported: false`) | N/A | `tvos-4k` preset excluded `kernel-cfw-virtio_balloon` from `PatchReceipt.plist`; booted cleanly to `PineBoard` with `{"t":"balloon"}` reporting `supported: false` |

### 5. Small-Memory Verification (`1.5-4 GiB` Envelopes, 2026-12-10)

Verified `VPhoneBalloonWatermarks` and the lowered `1536 MiB` elastic floor on a
disposable untrimmed clone of `ipad-mini` (`iPad16,1`, iPadOS `27.0.1` `24A446`,
`cloudOS` `26.4` `23E5207q`, 6 vCPUs):

| Case | Max / Floor (MiB) | Cold-Boot / Settled Target (MiB) | Host VZ `ri_phys_footprint` (MiB) | Guest `available_mb` (`level`) | Observation |
| --- | --- | --- | --- | --- | --- |
| `S4` (baseline) | `2048 / off` | `2048` | `2095–2185` | `389–634` (`19–31%`) | Static 2 GiB baseline (`374` procs, `SpringBoard` PID 36) |
| `S1` | `4096 / 2048` | **`2048`** (`deflate_batches = 0`) | **`2098–2188`** | `368–450` (`9–11%`) | Held `2048 MiB` with zero false expansion; `1024 MiB` incompressible PRNG burst (`script.eval`, `crashed: false`) auto-deflated `+256 MiB` x 4 to `3072 MiB` (`VZ fp = 3204.32 MiB`) and settled `-128 MiB` x 5 to `2432 MiB` with live host reclaim (`VZ fp -> 2481.69–2571.94 MiB`, `madvise_errors = 0`) |
| `S2` | `4096 / 1536` | `1536 -> 1792` (1 step, held steady) | **`1930`** (`-165..-255` vs `S4`) | `409` (`10%`) | Lower footprint than static 2 GiB while retaining 4 GiB burst ceiling (`265` procs, `SpringBoard` PID 36, `madvise_errors = 0`) |
| `S3` | `2048 / 1536` | `1536 -> 1792` (1 step, held steady) | `1673` at boot, **`1839–1929`** settled | `450–491` (`22–24%`) | In-place reclaim below 2 GiB (`339` procs, `SpringBoard` PID 35, `madvise_errors = 0`) |
