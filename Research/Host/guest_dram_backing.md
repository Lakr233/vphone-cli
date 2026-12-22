# Guest DRAM backing in `vphone-hv`

Guest DRAM is one unlinked POSIX shared memory object (`shm_open`), for a cold
boot and for a warm snapshot restore. The `--sep-worker` process and the VirtIO
devices map the same object, so it has to be shareable by file descriptor.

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
the new object and skips its holes. The file must have exactly the size of guest
DRAM. The cost is that a restore reads the saved memory up front, and that VMs
restored from one snapshot do not share its pages.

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

This is accounting, not extra memory. A ledger-tagged memory entry is anonymous
and counted once, so it could give both properties. It was only tried within one
process; sharing it with `--sep-worker` needs a Mach port handed to the child
and replaces every `mmap` of the DRAM descriptor.
