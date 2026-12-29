# OpenKRW

MIT-licensed, AI-Native ARM64e kernel read/write, introspection, and execution stack for Apple Silicon XNU research environments.

## Architecture

OpenKRW consists of four decoupled layers:

1. **Kernel Extension (`kext/OpenKRW.kext`)**
   - Minimal-KPI `IOService` (`OpenKRWService`) + `IOUserClient` (`OpenKRWUserClient`) matching `IOResources`.
   - Dual-tier entitlement gating via `IOUserClient::copyClientEntitlement`:
     - `dev.owngoal.openkrw.allow`: full read/write, physical R/W, PAC signing, `KAlloc`/`KFree`, and 8-arg `KCall`.
     - `dev.owngoal.openkrw.read-only`: read-only introspection (`GetInfo`, `KRead`, `PhysRead`, `KVToPhys`, `WalkPT`, `Scan`, `WalkChain`, `PACOp` strip/verify, `ReadSysReg`).
   - Zero-copy 256 KiB shared kernel/user **Arena** (`kOpenKRWMemoryArena = 0`) backed by `IOBufferMemoryDescriptor::inTaskWithOptions`.
   - Page-by-page IRQ-masked `AT S1E1R`/`AT S1E1W` preflight rejecting unmapped pages and Device memory unless `OPENKRW_FLAG_ALLOW_MMIO` is set.
   - FPAC-safe PAC oracle (strip + re-sign comparison; never executes `aut*` on untrusted pointers).
   - Static link anchor (`gOpenKRWAnchor` in `__TEXT,__const`) for instant KASLR slide resolution in `MH_FILESET` kernelcaches, with automatic AT-guarded fallback scanning from `&copyin`.

2. **C11 Client Library (`userland/libopenkrw` -> `libopenkrw.a`)**
   - Clean C11 API (`include/openkrw/openkrw.h`) with automatic Arena mapping and inline/copyin-copyout fallback.

3. **`libkrw` Plugin (`userland/libkrw_plugin` -> `libkrw-openkrw.dylib`)**
   - Drop-in Siguza `libkrw` compatible plugin exporting `krw_initializer`, `kcall_initializer`, and extended OpenKRW helpers.

4. **AI-Native CLI (`userland/cli` -> `openkrw`)**
   - Structured `--json` output on every subcommand, live in-memory `MH_FILESET` / `__PRELINK_INFO` kext enumeration, and a streaming JSONL `batch` executor for agent workflows.

## 14-Selector UserClient ABI

All selectors are invoked via `IOConnectCallMethod` on `OpenKRWUserClient`. Shared fixed-width structs live in [`include/openkrw/openkrw_abi.h`](include/openkrw/openkrw_abi.h).

| Selector | Name | Privilege | Description |
|---:|---|---|---|
| `0` | `GetInfo` | Read-only | Returns `openkrw_info_t` (ABI version, page size, capabilities, slid kernel/KC/kext bases, slide, `TCR_EL1`, `TTBR1_EL1`, kernel UUID). |
| `1` | `KRead` | Read-only | Page-by-page `AT S1E1R`-guarded kernel virtual memory read (Arena, inline struct, or `copyout`). |
| `2` | `KWrite` | Full | Page-by-page `AT S1E1W`-guarded write with optional I-cache maintenance (`OPENKRW_FLAG_ICACHE_FLUSH`) or physical-mapping RO bypass (`OPENKRW_FLAG_FORCE_PHYS_RW`). |
| `3` | `PhysRead` | Read-only | Physical / MMIO read via `IOMemoryDescriptor::withAddressRange` with exact `1/2/4/8`-byte width + `dsb sy` support. |
| `4` | `PhysWrite` | Full | Physical / MMIO write with exact `1/2/4/8`-byte width + `dsb sy` support. |
| `5` | `KVToPhys` | Read-only | IRQ-masked `AT S1E1R` or `AT S1E1W` translation returning `(PA, PAR_EL1, fault)`. |
| `6` | `WalkPT` | Read-only | Full L0–L3 ARMv8 page-table walk decoding `TCR_EL1` (`T1SZ`/`TG1`, `T0SZ`/`TG0`) and hierarchical `PXN`/`UXN`/`APTable`. |
| `7` | `Scan` | Read-only | In-kernel hole-skipping pattern scanner (`BYTES` with mask, `U32`, `U64`, `PAC_PTR`) writing `openkrw_scan_hit_t[]` into Arena. |
| `8` | `WalkChain` | Read-only | Bounded pointer-chain dereference (`OPENKRW_WALK_CHAIN`) and cycle-detecting linked-list walker (`OPENKRW_WALK_LIST`) with up to 8 field slices per node. |
| `9` | `PACOp` | Strip/Verify: RO; Sign: Full | FPAC-safe `xpaci`/`xpacd`, `pacia`/`pacib`/`pacda`/`pacdb`, and strip+re-sign verification. |
| `10` | `ReadSysReg` | Read-only | Reads 16 whitelisted EL1 system registers (`MIDR_EL1`, `MPIDR_EL1`, `ID_AA64*`, `SCTLR_EL1`, `TCR_EL1`, `TTBR1_EL1`, `MAIR_EL1`, `VBAR_EL1`, `CURRENTEL`, `TPIDR_EL1`). |
| `11` | `KAlloc` | Full | Allocates session-scoped (auto-freed on `clientClose`) or `OPENKRW_ALLOC_PERSISTENT` wired kernel buffers via `IOBufferMemoryDescriptor`. |
| `12` | `KFree` | Full | Releases a kernel buffer by KVA or session handle. |
| `13` | `Batch` | Per-op | Executes up to 512 batched operations in one IOCTL (Arena or inline struct), including `OPENKRW_OP_KCALL` (8 args `x0..x7 -> ret_x0, ret_x1`, `BLR`/`BLRAA`/`BLRAB`) with `AT S1E1R` + `WalkPT` `PXN == 0` preflight. |

## Build Instructions

Requires Xcode on macOS with both `MacOSX.sdk` and `iPhoneOS.sdk`:

```sh
# Build kernel extension (arm64e) and iOS guest artifacts (arm64 + arm64e)
make all

# Build individually
make kext    # -> build/OpenKRW.kext
make guest   # -> build/guest/{libopenkrw.a, libkrw-openkrw.dylib, openkrw}

# Build and run host unit tests
make test
```

## AI-Native CLI Examples

Every command accepts `--json` for deterministic machine-readable output:

```sh
# Kernel bases, slide, capabilities, and UUID
openkrw --json info

# Enumerate live kernelcache kexts matching a filter
openkrw --json kexts --filter Apple

# Translate VA -> PA and inspect full L0-L3 page table attributes
openkrw --json vtop 0xfffffff007004000
openkrw --json ptwalk 0xfffffff007004000

# Read 64 bytes or patch a 32-bit instruction with I-cache invalidation
openkrw --json read 0xfffffff007004000 64
openkrw --json write 0xfffffff007008000 --u32 0xd503201f --icache --phys-rw

# Hole-skipping masked pattern scan and PAC-stripped pointer scan
openkrw --json scan 0xfffffff007004000 0x100000 --bytes feedfacf0c000001 --mask ffffffffffffffff
openkrw --json scan 0xfffffff008000000 0x40000 --pac-ptr 0xfffffff007004000

# Walk a kernel linked list with cycle detection and multi-field slicing
openkrw --json walk 0xfffffff010000000 --next 0x0 --max 32 --strip-pac --field 0x60:4 --field 0x10:8:strip

# Multi-hop pointer chain dereference
openkrw --json deref 0xfffffff010000000 0x10 0x28 -0x8 --strip-pac --field 0x0:8

# FPAC-safe PAC operations and EL1 sysregs
openkrw --json pac verify-ia 0x8021fff007004000 0x0
openkrw --json sysreg all

# Streaming JSONL batch execution for agents
cat <<'EOF' | openkrw batch
{"op":"sysreg","name":"TCR_EL1"}
{"op":"vtop","addr":"0xfffffff007004000"}
{"op":"kread","addr":"0xfffffff007004000","size":16}
{"op":"kcall","fn":"0xfffffff007123450","args":["0x1","0x2"],"pac":"blr"}
EOF
```

## License

MIT License — Copyright (c) 2026 Owngoal. See [`LICENSE`](LICENSE).
