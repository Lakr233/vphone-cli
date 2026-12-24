# Guest DRAM backing in `vphone-hv`

Guest DRAM is one Mach memory entry made with `MAP_MEM_NAMED_CREATE |
MAP_MEM_LEDGER_TAGGED`, for a cold boot and for a warm snapshot restore
(`vphone_hv_alloc_ram`). It is anonymous memory: the host compresses it and swaps
it, and never writes it back to a file. Both flags are in the public headers and
need no entitlement. If the kernel refuses the entry the machine does not start,
and the error names the size and the kernel's return code.

Everything that maps DRAM maps this entry (`vphone_hv_ram_map`): the VMM, stage 2
through that mapping, the disk path's second mapping, and the `--sep-worker`
process.

## Why not a regular file

PR #1151 used an unlinked `MAP_SHARED` file to lower `phys_footprint`. Such a
file has the vnode pager behind it: the host writes the guest's dirty pages back
to disk and evicts them ahead of anonymous memory. On a Mac with 16 GB the guest
then stops answering (issue #1178).

Mac mini M4, 16 GB, macOS 27.2.1, 2026-12-22. iPadOS 27.0.1 on cloudOS 26.4 with
4 GB of guest RAM, about 60 s per run. Lockdown is one full `GetValue` every 2 s
with an 8 s timeout, counted from 30 s after launch.

| | Regular file | `shm_open` (2 runs) |
| --- | --- | --- |
| Lockdown requests answered | 0 of 8 | 15 of 15, 14 of 14 |
| Median latency | none answered | 0.014 s, 0.012 s |
| Host disk traffic | 17.6 GB | 4.3 GB, 10.1 GB |

Restoring one warm snapshot on the same Mac, vphoned `processes.list` counted
from 12 s after launch: 0 of 17 answered with a clone of `ram.base` mapped as
DRAM, 17 of 18 and 18 of 19 with `shm_open`.

## Snapshot restore

`vphone_hv_snap_read_ram_base` copies the allocated ranges of `ram.base` into
the new entry and skips its holes. The file must have exactly the size of guest
DRAM. The cost is that a restore reads the saved memory up front, and that VMs
restored from one snapshot do not share its pages.

From 32 MiB of allocated data on, it reads 4 MiB chunks with one thread per super
and performance core, at least two and at most eight. For 2 GiB, #1309 measured:

| Mac | One thread | Several threads |
| --- | --- | --- |
| M3 Ultra | 275.89 ms | 50.93 ms |
| M4 | 164.02 ms | 80.13 ms |
| M5 Pro | 107.33 ms | 38.28 ms |
| M6 | 156.09 ms | 65.48 ms |

## `phys_footprint`

A POSIX shm object is counted once per mapping. Measured with a small
Hypervisor.framework guest whose RAM has three mappings (host, Stage-2 and one
alias):

| Backing | RAM | `phys_footprint` |
| --- | --- | --- |
| `shm_open` | 2048 MB | 6149 MB |
| Regular file | 2048 MB | 5 MB |
| Mach memory entry with `MAP_MEM_LEDGER_TAGGED` | 2048 MB | 2053 MB |
| Mach memory entry without it | 256 MB | 770 MB |

This is accounting, not extra memory: the pages the guest uses are the same with
each of them. The tagged entry is the only one that is both anonymous and counted
once, and it is charged to `vphone-hv` alone, whichever process maps it.

Up to 3.3.0 DRAM was an `shm_open` object. Both on one 8 GiB guest (iOS 27.2.1,
8 vCPUs, headless), builds of 3.2.2 that differ only in this, booted in
alternation, four boots and 20 `vm benchmark --profile standard` runs each, on an
M3 Pro with 18 GB, macOS 27.2.1, 20 to 23 GB of swap in use (#1225):

| | Tagged entry | `shm_open` |
| --- | ---: | ---: |
| `phys_footprint`, settled | 7.8 to 8.0 GB | 10.3 to 10.9 GB |
| CPU single-core, median (range) | 5,001 (3,659 to 5,220) | 4,941 (3,284 to 5,222) |
| CPU multi-core, median (range) | 19,934 (13,390 to 21,146) | 18,679 (11,673 to 21,183) |
| 4 KiB random read, median | 24,587 IOPS | 24,495 IOPS |

No difference in speed was found. Two things behave differently:

- **Balloon.** `MADV_FREE_REUSABLE` takes pages of an `shm_open` object out of the
  footprint at once. Pages of a tagged entry leave it when the system takes them,
  so on a Mac with free memory the figure can stay up after the balloon inflated.
  The pages are free for the system either way.
- **Swap space used up.** The kernel then ends the process with the most compressed
  memory, if it holds more than half of it (`no_paging_space_action`). The
  published sources of macOS 15 and of the first macOS 26 (`xnu-11215.81.4`,
  `xnu-11417.140.69`, `xnu-12377.1.9`) do not count tagged memory there, so a
  guest is not picked and another process can be. `xnu-12377.121.6` counts it,
  once. An `shm_open` guest was counted once per mapping.

## Handing it to the SEP worker

A memory entry is a port, and `posix_spawn` gives a child no port of the
parent's: the entry in a special port or exception port slot of the spawn
attributes makes it fail with `EINVAL`, and the call for registered ports is
private. `vphone_sep_int_spawn_with_port` registers a random bootstrap name,
passes it as `--ram-port`, and answers one request, which must carry the pid of
the child it spawned in its audit token. Then the name is gone. The worker keeps
the mapping, not the port.

The parent waits until the child asks or exits. A Mac under load can take long to
start it, so the wait is logged from 10 s on and ends after 5 minutes. Without a
worker the guest has no SEP.

`make -C VPhoneHypervisor test-ram-entry` covers the allocation, the mappings, the
footprint of two mappings, the snapshot path, and the hand-over with a child that
asks, one that exits and one that stays silent.
