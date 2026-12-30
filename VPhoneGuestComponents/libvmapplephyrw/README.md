# libvmapplephyrw

Physical memory read and write for iOS running in a virtual machine, built for `vphone-cli` and `iphone-cli`.

It needs no kernel extension and makes no change to the kernelcache. Programs in iOS userspace call into the hypervisor directly via `HVC #0`; when the virtual machine enables physical access, the hypervisor handles the call past guest page tables, PPL, SPTM and KTRR, and returns the result to the caller.

When physical access is disabled in the virtual machine (or on real hardware), `HVC #0` is not intercepted and raises `SIGILL`, which `vmapplephyrw_probe()` catches and reports as `ENOTSUP`.

## What is in it

| Product | What it is |
|---|---|
| `vmapplephyrw` | Command-line tool for iOS (`/usr/bin/vmapplephyrw`) |
| `libvmapplephyrw.a` | Static library for C/C++ programs, see [`vmapplephyrw.h`](include/vmapplephyrw/vmapplephyrw.h) |
| `libkrw-vmapplephyrw.dylib` | Plugin for [libkrw](https://github.com/Siguza/libkrw) providing `physread` and `physwrite` (`kcall_initializer`) |

No special entitlements are required. On systems with code signing enabled, only the binary's SHA-256 CodeDirectory hash needs to be trusted.

## In C

```c
#include <vmapplephyrw/vmapplephyrw.h>

vmapplephyrw_info_t info;
uint64_t value = 0;
if (vmapplephyrw_probe() == 0) {
    if (vmapplephyrw_get_info(&info) == 0) {
        pr64(info.kernel_pa, &value);
    }
    pw64(0x800123450ULL, 0x41ULL);
}
```

- `vmapplephyrw_get_info()` queries the kernel base, KASLR slide, kernelcache base, live physical addresses, `TTBR1_EL1`/`TCR_EL1`/`MAIR_EL1`, page size, kernel UUID and DRAM bounds from the hypervisor. Field names and semantics align with `libvmapplekrw`'s `vmapplekrw_info_t`.
- `vmapplephyrw_phys_load()` and `vmapplephyrw_phys_store()` perform one aligned access of 1, 2, 4 or 8 bytes to RAM or MMIO device registers.
- `pr64()`, `pw64()`, `pr32()` and `pw32()` are typed shortcuts for 64-bit and 32-bit accesses.
- `vmapplephyrw_physread()` and `vmapplephyrw_physwrite()` transfer arbitrary lengths with an explicit granule (`1`, `2`, `4`, `8`) or `0` for natural maximal accesses (RAM only; pass an explicit granule for MMIO).
- Returns `0` on success, `ENOTSUP` if the virtual machine does not expose physical memory (or the info query), `EINVAL` for bad size/alignment or a null pointer, and `EFAULT` if nothing responds at that physical address or it cannot be written (such as ROM).
- After modifying a guest page table, the hypervisor updates its own shadow page tables and flushes instruction caches; guest TLB invalidation remains the guest's responsibility.

## On the command line

```sh
vmapplephyrw probe
vmapplephyrw info
vmapplephyrw --json info
vmapplephyrw pr64 0x800000000 4
vmapplephyrw pw64 0x800123450 0x41
vmapplephyrw pr32 0x200000000 2
vmapplephyrw pw32 0x200000000 0x1
```

`pr16`, `pr8`, `pw16` and `pw8` are also supported, and `--json` works with every subcommand.

## The virtual machine's part

A virtual machine implements three vendor hypervisor calls over `HVC #0`, documented in [`vmapplephyrw_host.h`](include/vmapplephyrw/vmapplephyrw_host.h):

- From EL0, `HVC #0` is architecturally undefined and traps to EL1's undefined-instruction handler; the virtual machine intercepts it there when `X0` is `VMAPPLEPHYRW_HOST_PHYS_READ`, `VMAPPLEPHYRW_HOST_PHYS_WRITE` or `VMAPPLEPHYRW_HOST_PHYS_INFO`, updates the saved `X0` (and `X1` on a successful read or info query), advances `PC` by 4, and resumes EL0 through the kernel's state-signing return path.
- From EL1, `HVC #0` traps directly to EL2 with the same register ABI.
- When the feature is disabled, EL0 `HVC #0` is left unhandled (`SIGILL`), and EL1 returns `-1` (`VMAPPLEPHYRW_HOST_UNSUPPORTED`).

## Building

Xcode with the macOS and iOS SDKs is needed.

```sh
make        # build/guest/{libvmapplephyrw.a,libkrw-vmapplephyrw.dylib,vmapplephyrw}
make test   # unit tests on the Mac (mocked backend + live SIGILL probe test)
```

## License

MIT, see [`LICENSE`](LICENSE).
