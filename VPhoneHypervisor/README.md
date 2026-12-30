# VPhoneHypervisor

Standalone, Full-SIP ARM64 `Hypervisor.framework` virtual machine monitor for Apple `vresearch1` / `vphone600` (`vphone600ap`, `vresearch101ap`, `j410ap`) boot chains — requiring **only** the public `com.apple.security.hypervisor` entitlement with **Full System Integrity Protection (`csrutil status: enabled`)**.

## Architecture

| File | Role |
| --- | --- |
| `vphone_hv.h` | Shared C ABI for platform constants, VirtIO-PCI, Metal GPU, OpenSEP/SEPOS, SMP/PSCI, Firmware/DT, and Shadow MMU |
| `vphone_hv_periph.h` | Public C ABI for extended VirtIO PCI peripherals (`net` FD bridge, `rng`, `input` touch/kbd, `snd`, multi-port `vsock`) and `PL061` / `pvpanic` MMIO |
| `vphone_hv_ui.h` | Public C ABI for the interactive AppKit + Metal `CAMetalLayer` GUI window (`vphone_ui_run_window` / `vphone_ui_stop`) |
| `vphone_hv_embed.h` | Public C ABI for running a guest inside another process: sessions, pause and warm snapshots, frames as `IOSurface`, touch, keys and buttons, network link, and guest DRAM or a disk the host manages |
| `vphone_hv_main.c` | Hot-path `hv_vcpu_run` trap-and-emulate engine, startup hardware scratchpad register probe (`AMAIR_EL1`, `AFSR0_EL1`, `AFSR1_EL1`, `MDCCINT_EL1`, `DBGBVR4/5_EL1`, `SCXTNUM_EL0`, dual-mode `SCXTNUM_EL1`) with zero-trap GXF register file + automatic S3 fallback, nested-pmap + cross-CPU shadow sync kick, split EL1/GL1 PAC + EL0 plain-`arm64` No-PAC trampoline, dynamic `VBAR_GL1` hooking, `AppleS8000AES` DMA + SPI 50, CLI |
| `vphone_hv_xlat.c` | Rosetta 2-style EL0 static binary translator (`ARM64E_X1` PAuth_LR / checked pointer arithmetic page-copy lowering) and Apple `GFNI` SIMD instruction emulator |
| `vphone_hv_cssc.c` | Scalar CSSC instructions (`cnt`, `ctz`, `abs`, `smax` and others) evaluated at the kernel's exception vector on Macs without FEAT_CSSC; installed into the kernel's text when it is loaded. Also the guard for the other place where injected code reads a program's instruction inside the kernel. Tested by `make test-cssc` |
| `vphone_hv_bench.m` | Standalone `vphone-bench` host microbenchmark (`--micro`: HVC latency, `hv_vm_protect`, host TLBI, X1 xlat, GFNI, shadow MMU sync, snapshot memory read, Metal 3D PBR + Compute) and firmware matrix runner (`--matrix <dir>`) |
| `vphone_hv_fw.c` | Zero-hardcoded-offset Mach-O (`LC_SEGMENT_64` / `LC_UNIXTHREAD`) loader, DER `IMG4`/`IM4P` + LZFSE/LZSS auto-unwrapper, dynamic kernel/SPTM hook locator, recursive Apple DeviceTree builder |
| `vphone_hv_shadow.c` | Per-vCPU O(1) dirty-VA + bijective 64-bit effective SPRR permission key (`vphone_shadow_eff_perm_key`) + SPRR-delta (`idx_mask`) + 512-entry (256x2 2-way) root-cached `Shadow TTBR0` translating Apple SPRR `EL0` attributes to architectural ARMv8 PTEs while preserving 16-bit ASIDs; where `SCXTNUM_EL0` works, EL0 runs copies of the shared cache pages that read `SPRR_PERM_EL0`, while `!scxtnum0` hosts (M3) use a Guest-EL1 inline `el0_ec0` trampoline backed by host-maintained per-vCPU fast-state caves (`make test-code-copies`, `make test-shadow-tlbi`, `make test-owed-flush-model`, `make test-tlbi-stub`) |
| `vphone_hv_pci.c` | PCIe ECAM (`0x40000000`), BARs (`0x50000000+`), MSI-X + INTx fallback (`0x1fff0040`), Modern VirtIO 1.0 `blk` (`00:01.0`, `queue_size=512`), dual-port `vsock` (`00:02.0`, `1339` `vphoned` + `1338` camera), `net` (`00:03.0`, userspace `SOCK_DGRAM` FD bridge), `rng` (`00:04.0`), `input` multi-touch (`00:05.0`) + keyboard (`00:06.0`), and `snd` (`00:07.0`, macOS `AudioToolbox` PCM output) |
| `vphone_hv_blkio.h` | Asynchronous disk engine for remote disks: `vphone_hv_blkio.c` (sessions, lifecycle), `_read.c` (cache tiers, loads, read-ahead), `_send.c` (write-behind, flush, barriers), `_nbd.c` (NBD client), `_cache.c` (cache file, boot set), `_file.c` (local backend, thread pool), and `vphone_hv_blktrace.c` (traces). See [Remote disk](#remote-disk) |
| `vphone_hv_pci_blk.c` | VirtIO-blk device on a plain local image: one worker and helpers for slow reads. See [Local disk](#local-disk) |
| `vphone_hv_pci_blkio.c` | VirtIO-blk device on top of that engine |
| `vphone_hv_blkbench.c` | `blkbench`: the engine without a guest, and trace replay |
| `vphone_hv_periph.c` | ARM PrimeCell `PL061` GPIO button controller (`0x20060000`, `SPI 37`: Home / Power / Vol+ / Vol-) and `pvpanic` (`0x20070000`) |
| `vphone_hv_gpu.m` | macOS `ParavirtualizedGraphics.framework` (`PGCreateDeviceWithDescriptor` + `PGMemoryMapDescriptor` + `PGIOSurfaceHostDevice`) Metal GPU (`0x30200000`, SPI 49) & IOSurface (`0x30210000`, SPI 48) bridge, interactive AppKit + `CAMetalLayer` live display window (zero CPU readback), and headless PNG frame export. Guest apps' graphics run in the framework's service processes ([why](../Research/Host/graphics_released_memory.md), `make test-gpu-tasks`) |
| `vphone_hv_sep.c` | Dual-VM `fork()` isolated `OpenSEP` -> real `AppleSEPOS` (`TZ0` `0x06000000`, dedicated `hv_gic`, `ACFG`, `VSTR` `sep_storage.bin`, signed `sep-firmware.img4`) over bidirectional 4/8/16-byte AKF Mailbox (`0x30250000`, SPI 52/53) + Multi-vCPU `SMP`/`PSCI` (`PSCI_CPU_ON`) manager |

## Build (Full SIP, Zero External Dependencies)

Requires only Apple Command Line Tools / Xcode (`clang`, `codesign`) on Apple Silicon with macOS 26+ (verified on macOS 27.2.1 & 27.3 across Apple M2, M3 Ultra, M4 [CLT-only], M5 Pro, and M6, and on macOS 26.7.2 on Apple M1):

```sh
cd VPhoneHypervisor
make clean && make
codesign -d --entitlements - ./vphone-hv
```

## Quick Test on Apple Silicon (Full SIP)

Stage firmware files (`.im4p`, `.img4`, or unwrapped `.raw` — auto-detected) into a directory (e.g. `fw/`):
- `sptm.im4p`, `txm.im4p`, `kc.im4p`, `dt.im4p`, `trustcache.im4p`, `ramdisk.im4p`, `sep-firmware.img4` (or `sep-firmware.im4p`), `OpenSEP.bin`, and optional `sep_storage.bin` (512 KiB `SEPStorage` for encrypted APFS unlock)

```sh
# 1. Dual-core CloudOS 26.4 / 27.2 restore ramdisk boot (VirtIO-PCI + Metal PGDevice + OpenSEP)
./vphone-hv --fw-dir ./fw --smp 2 --wd 14 --png frame.png

# 2. Quad-core AP SMP (4 AP vCPUs + concurrent OpenSEP = 5 vCPUs)
./vphone-hv --fw-dir ./fw --smp 4 --wd 14

# 3. Pre-boot real Apple SEPOS in TZ0 (0x06000000) in an isolated forked hv_vm alongside XNU
./vphone-hv --fw-dir ./fw --smp 4 --sepos-preboot --wd 14

# 4. Full stock encrypted iOS / iPadOS 27.0.1 APFS boot (live AppleSEPOS + SpringBoard + vphoned VSOCK)
./vphone-hv --fw-dir ./fw-ios27 --smp 4 --dram-mb 8192 --boot-disk --disk /path/to/Disk.cow.img \
  --boot-manifest-hash <96-hex-char-preboot-uuid> --wd 180 --png frame.png
# While booted, query stock guest vphoned over VirtIO-vsock (/tmp/vphone_vsock.sock -> CID 3:1339):
curl --unix-socket /tmp/vphone_vsock.sock http://localhost/v1/health
```

## CLI Options

| Flag | Default | Description |
| --- | --- | --- |
| `--fw-dir <dir>` | `fw` | Directory containing `sptm`, `txm`, `kc`, `dt`, `trustcache`, `ramdisk`, `sep-firmware`, `OpenSEP.bin` |
| `--smp <1..4>` | `2` | Number of AP vCPUs (`MPIDR_EL1` `0x80000000..0x80000003`) |
| `--dram-mb <MB>` | `2048` | Guest DRAM size in MiB (minimum `512`; use `4096` for full iOS `Disk.img`) |
| `--boot-disk` | off | Omit `RAMDisk` and boot directly from PCIe VirtIO-blk (`rd=disk0s1`) |
| `--disk <path\|url>` | `virtio_apfs_root.img` | Backing image for VirtIO-blk (`00:01.0`), or a [remote disk](#remote-disk) |
| `--disk-*` | | Remote disk tuning, trace and latency injection; `--help` lists them |
| `--cmdline <str>` | auto | Override Darwin `boot-args` |
| `--boot-manifest-hash <hex>` | zeroed | 48-byte (96 hex chars) `/chosen/boot-manifest-hash` for Preboot/Cryptex1 |
| `--sepos-preboot` | off | Launch `OpenSEP` -> `AppleSEPOS` (`TZ0` `0x06000000`) immediately inside a `fork()`-isolated `hv_vm` with its own dedicated `hv_gic` (also boots on-demand from `AppleSEPManager` when `sep-firmware.img4` + `sep_storage.bin` are present) |
| `--width <W> --height <H>` | `1488x2266` | `PGDisplay` portrait framebuffer dimensions |
| `--headless` | off | Run without opening the interactive AppKit + Metal display window (auto-enabled when `--wd > 0` or `--png` is set) |
| `--png <path>` | none | Export live rendered `PGDisplay` Metal frame to PNG on exit |
| `--bench-json <path>` | none | Write structured VMM telemetry JSON (boot phase timings, per-category HVC counts, top-12 S3 traps, [SPTM calls](#sptm-call-statistics), shadow MMU, PG/PCI/SEP stats) on exit |
| `--no-aot-cache` | off | Bypass persistent content-addressed AOT firmware translation cache (`~/Library/Caches/com.vphone.hypervisor/`) |
| `--vsock-sock <path>` | `/tmp/vphone_vsock.sock` | Host Unix socket bridged to guest VirtIO-vsock CID `3` port `1339` (`vphoned`) |
| `--camera-sock <path>` | none | Optional host Unix socket bridged to guest VirtIO-vsock CID `3` port `1338` (camera) |
| `--mac <xx:xx:xx:xx:xx:xx>` | `52:54:00:12:34:56` | VirtIO-net (`00:03.0`) guest MAC address |
| `--net-fd <fd>` | none | Inherited `AF_UNIX` `SOCK_DGRAM` file descriptor bridged to `VPhoneUserspaceNetwork` (full NAT/DHCP/DNS/VPN/SOCKS5/port-forwarding with zero root or `vmnet` entitlement) |
| `--sep-storage <path>` | `<fw-dir>/sep_storage.bin` | Override backing `SEPStorage` file path (isolated per machine) |
| `--opensep <path>` | `<fw-dir>/OpenSEP.bin` | Override `OpenSEP.bin` image path |
| `--config <path>` | none | Machine `config.plist` path tag for `vphone-cli` process ownership and `vm stop` |
| `--wd <sec>` | `14` | Bounded watchdog duration in seconds (`0` disables watchdog) |
| `--verbose` | off | Verbose VMM trap logging |

### SPTM call statistics

`--bench-json` says what brought the vCPUs into the guarded state (GXF) and what interrupted them there. Each vCPU adds to plain counters of its own on an exit that happens anyway. `make test-guarded-calls` covers them.

| Member | Meaning |
| --- | --- |
| `sptm_calls.page_table`, `.no_page_table` | Calls to SPTM's first dispatch table that change page tables, and those that do not. Only the first kind makes the VMM publish page-table changes of the call itself. Every return still picks up what other vCPUs published and any TLB flush that is owed |
| `sptm_calls.ops` | The same calls by operation number (`X16[15:0]`); 127 stands for all higher ones |
| `sptm_calls.tables`, `.domains` | Calls to other dispatch tables (`X16[47:32]`), and to other domains (`X16[55:48]`) |
| `sptm_calls.entries` | `GENTER #0` that is no call but resumes one or acknowledges an exception (`X16[63:56]`, iOS 27.2 and later) |
| `sptm_calls.genter_imm` | `GENTER` with an immediate other than 0; 1 resumes a call before iOS 27.2 |
| `gxf_exceptions` | Exceptions taken inside GXF, by kind and by slot of `VBAR_GL1` (8 to 11: TXM was running). `SVC` from TXM is not among them; `hvc.txm_svc` counts it |
| `interrupts.in_gxf` | IRQ and FIQ among them |
| `interrupts.raised_by_devices` | How often a device model asserted its line or sent an MSI |

Interrupts that reach the guest's kernel outside GXF are not counted: the GIC delivers them without an exit. Timer interrupts and those between vCPUs therefore show only when they arrive inside GXF.

## Local disk

A plain path given to `--disk` is read and written through the host's page cache. One worker thread takes requests from the virtqueue and runs them itself, and polls for 20 µs after I/O, so a guest with one request outstanding is never handed to another thread. When requests take longer than 40 µs, reads from the SSD in practice, up to 3 helpers start other requests beside it, and each request is completed when it is done. Reads of cached data stay on the worker. Helpers are created when first needed and sleep when idle.

What may run side by side:

- **Reads** do, except that a read which continues another one waits for it: the host reads ahead only for a stream that arrives in order.
- **Writes, discards, FLUSH and the Apple barrier** run one after another in the order of the virtqueue. FLUSH and the barrier therefore complete only after every write before them. On the root disk both leave the data in the page cache; on the util disk both run `F_FULLFSYNC`.
- **A read and a write or discard that overlap** keep their order. A read passes the others, FLUSH and the barrier.
- Everything else runs alone.

A snapshot, a device reset and a detach wait until all requests taken from the virtqueue are done. Requests that finish while an interrupt is being raised share the next one. While requests are fast, an interrupt covers up to 50 µs of them and the request after that; if that one turns out to be slow, those before it wait for it, as they did when a batch had one interrupt.

`make test-blk-queue` holds requests in flight to check all of this, and compares random overlapping requests with a model that runs them in order; it repeats it under ASan and TSan. `make blk-queue-bench` builds a benchmark that needs no guest: `./blk-queue-bench <scratch file> [seconds] [filter]` creates a 2 GiB file and measures reads, mixed and sequential I/O at depths 1, 2, 4 and 32.

## Remote disk

`--disk nbd://host[:port]/export[,nbd://host2[:port]/export]` serves the disk from an NBD server (fixed newstyle, no TLS, no authentication). The second address is a failover endpoint for the *same* volume. `nbd+unix:///export?socket=<path>`, `file://<path>`, and `host://root` (with an embedder-supplied `vphone_blkio_host_t` callback in `disk_io.host`) use the same engine. Plain paths are served by `vphone_hv_pci_blk.c` ([Local disk](#local-disk)). In `vphone_hv_config_t` the options are the `disk_io` struct. DFU mode needs a local image.

```sh
./vphone-hv --fw-dir ./fw --boot-disk --disk nbd://10.0.0.2:10809/vm1,nbd://10.0.0.3:10809/vm1 \
  --disk-cache /var/cache/vm1.blk --disk-epoch "$epoch" --disk-boot-set /var/cache/vm1.boot --wd 0
```

Requests are tracked per 64 KiB chunk. A miss fetches the whole chunk; guest writes complete once copied into the write buffer and stay there, visible to reads, until they are durable on the server.

### What the guest can rely on

- **Write.** Completed means copied into host memory (write-behind), like a drive with a volatile cache. With `--disk-no-write-behind` it means answered by the server. Every later read sees it. Overlapping writes reach the server in submission order.
- **FLUSH** completes after every write submitted before it was answered by the server *and* an NBD FLUSH sent after those answers was answered. It does not wait for trims.
- **Apple barrier** (`0x10000`) completes at once and orders: no write or trim submitted after it is sent before every write submitted before it was answered and covered by an NBD FLUSH. After a crash of the guest host, of the server, or of both, the volume holds every write up to some barrier, any subset of the writes between it and the next one, and nothing later. `--disk-barrier-is-flush` waits instead.
- **Trim** is a hint without a durability promise: it completes at once (with `--disk-no-write-behind`, when the server answers), and neither FLUSH nor a barrier waits for it. At mount APFS trims all free space in thousands of requests, and the FLUSH behind them would otherwise stand still for a second. Its order still holds: a trim is sent only after older writes that overlap it were answered and after the barriers before it, and a write that overlaps it is sent only after the trim was answered. Trims have a small send window of their own next to that of the writes; one that a write waits for goes first. What a trimmed range reads as is up to the server. A trim the server refuses is logged and ignored.
- **Lost connection.** Everything unanswered is sent again, and so is every write answered but not yet flushed: the server may have lost its volatile cache with the connection. A trim sent again cannot hit newer data, even when a FLUSH has completed since: no newer write to its range leaves the host before the trim is answered. I/O waits for up to `--disk-reconnect-timeout`, alternating between the endpoints. An endpoint whose size or capabilities differ is not used.
- **Storage errors and stalls with a second endpoint.** A server can lose its storage, for example its quorum, and stay reachable. When the URL names two endpoints, the answer `EIO` or `ESHUTDOWN` to a read, write, trim or flush ends the session like a lost connection. So does silence for `--disk-io-timeout` while requests are open: no further answer from it counts, everything unanswered or not yet flushed is sent again, and the other endpoint is tried first. The engine then alternates, at first without a pause, later with pauses of 50 ms up to 1 s.
  - `--disk-reconnect-timeout` counts from the first such error or expiry. Neither a handshake nor other successful requests restart it, because such a server often still does both; only success of what was refused or left unanswered does, and a refused flush only counts as repeated when it covers at least the same writes. After the timeout the disk fails with the storage error, or `ETIMEDOUT` after silence.
  - Silence can also mean a slow server. Once every endpoint was left for it, the I/O timeout doubles for each further round, so servers that need a little longer than the timeout still get the work done. It does not grow past the end of the reconnect timeout, so servers that are too slow end the disk at that point, or up to one I/O timeout later, instead of alternating for ever. With the defaults (30 s and 120 s) an answer may take about 60 s. The timeout is about the whole connection: a server that leaves writes open but keeps answering reads is only left once the reads stop.
  - After a refused flush, every write since the last successful one is sent again before the next flush. The server may have dropped the data and would call an empty flush a success.
  - A refused write stays in the write buffer, visible to reads. It does not matter what part of it reached the volume, since all of it is written again before any newer write that overlaps it. If it never succeeds, the cache file stays DIRTY and the next run ignores it.
  - A trim is not worth the disk. Once it was refused as often as there are endpoints, without one succeeding, trims that answer `EIO` are logged and dropped.
  - Detach follows the same rules: it returns an error only when no endpoint takes the last writes in time.
  - `EPERM`, `EINVAL`, `ENOSPC`, `ENOMEM` and all other errors are about the request and keep their meaning. With one endpoint `EIO` does too, and `ESHUTDOWN` and silence are a lost connection as before.

  Both endpoints must serve one volume whose flushed writes are on both. The storage must also keep the server that was left from carrying out old requests later (see the end of this section).
- **Failure.** When the outage lasts too long, or the server refuses a write the guest was told is done, or a flush fails (with two endpoints: for another reason than the above), the disk fails for good: the next FLUSH and all later I/O return errors, and nothing more is written. `vphone-hv` then exits with status 3; `vphone_hv_last_disk_error()` tells an embedding process.
- **Detach** drains the buffer, trims included, and flushes. Without a server that takes up to the reconnect timeout; if only trims are left by then, nothing is lost. A killed process loses what was not flushed, as a power cut would.

This is what APFS needs from a drive. It is copy-on-write: new data and metadata go to free blocks and are ordered before the checkpoint superblock that refers to them, by a barrier (`F_BARRIERFSYNC`, `DK_SYNCHRONIZE_OPTION_BARRIER`) or a flush; after a crash it mounts the newest checkpoint that verifies. `F_FULLFSYNC` in the guest becomes FLUSH. Trims keep the same order, so a freed block is never discarded ahead of a barrier the guest put before it. An iPadOS 27.0.1 guest sent only FLUSH in every boot traced so far, never the barrier; both are safe.

One risk stays with the operator: if a server is cut off with requests still queued inside it and executes them after the client moved on, an old write or trim can land on a newer write. The client lets the old connection finish for up to 250 ms and then resets it, which covers a server that is alive. A server that hangs must be fenced before the second endpoint accepts writes.

### Cache file

One sparse file: header, slot map, 64 KiB slots, evicted in CLOCK order at `--disk-cache-mb`. Opening it makes a DIRTY mark durable (`F_FULLFSYNC`) before anything else; only a clean detach writes the map and then CLEAN. The next run trusts it only if it is CLEAN, all checksums match, and `--disk-epoch` is the same non-empty string. **The caller must change the epoch whenever anything else may have written the volume**, such as another host running the machine. Two processes cannot open one cache file. A run that cannot use the file goes on without a cache, but removes the file first, or refuses to open the disk if it cannot: the file would still be CLEAN for a later run and miss the writes of this one. **The epoch must also name the volume**, for example `<volume>/<generation>`: only it, the disk size and the checksums are compared, so an epoch used for a second volume serves the first one's blocks. The URL is not compared. Another export name, either order of two endpoints and a failover during a run keep the cache valid.

### Measuring

```sh
make blkbench
./blkbench nbd://10.0.0.2:10809/scratch --allow-writes             # all workloads; OVERWRITES the export
./blkbench nbd://10.0.0.2:10809/vm1 --disk-no-memory-cache         # read-only, the path alone
./vphone-hv … --disk-trace boot.trace                              # any --disk, plain images included
./vphone-hv … --disk-inject-read-us 200 --disk-inject-write-us 300 # a slow server, simulated
./blkbench --summary boot.trace
./blkbench nbd://10.0.0.2:10809/vm1 --replay boot.trace [--think] [--allow-writes]
```

Write-behind, the memory and file caches, read-ahead and boot-set prefetch can each be switched off (`--disk-no-…`, or by leaving out the path). On a plain image the injected latency is added on the thread that runs the request, so reads wait for it side by side (at most 4), and writes and flushes one after another.

`make test-blkio` runs the engine against a fake server that delays, reorders, drops, lies and crashes, then repeats it under ASan and TSan. It uses `/opt/homebrew/bin/qemu-nbd` (or `$QEMU_NBD`) for one more test if present.

### S / P / E Core-Tier QoS Scheduling & Benchmarking (`vphone-bench` & `vphone-cli vm benchmark`)

`vphone-hv` automatically detects the host Apple Silicon core topology (`Super` `S`, `Performance` `P`, `Efficiency` `E` via `hw.nperflevels` / `hw.perflevel*.name`), clears any inherited `PRIO_DARWIN_BG` daemon clamp, schedules primary AP vCPUs on `S`/`P` cores (`QOS_CLASS_USER_INTERACTIVE`), fast VirtIO I/O workers on `QOS_CLASS_USER_INTERACTIVE` (`rel = -4`, with a 20 µs post-I/O VirtIO-blk poll), spillover AP vCPUs on `QOS_CLASS_USER_INITIATED`, and steers auxiliary/polling threads (SEP, watchdog, stdin, GDB) to `E` cores (`QOS_CLASS_UTILITY`). On macOS 27+, it also enables topology-aware native `hv_vcpu_invalidate_tlb` (all TLBIs on single-die `<=20`-core hosts; broadcast `IS` ops only on dual-die UltraFusion `>20`-core hosts). Override QoS via `VPHONE_HV_VCPU_QOS=auto|user_interactive|user_initiated|default|utility|background|vphoned|off`.

When `VPHONE_HV_VCPU_QOS=vphoned` is set, AP vCPUs stay at `QOS_CLASS_DEFAULT` while idle and are temporarily boosted to `QOS_CLASS_USER_INTERACTIVE` for `380 ms` (or `25 ms` renewal slices on single-vCPU `< 6%` idle-budget guests; extended up to `2 s` during the `:1339` vsock handshake and up to `5.8 s` until the first `VSOCK_OP_RW` reply byte) on guest port `1339` (`vphoned`) requests, using the vsock worker's existing `poll()` loop with no extra timer thread. Optional settings (invalid or out-of-range values are silently ignored):

| Variable | Range | Default | Description |
| --- | --- | --- | --- |
| `VPHONE_HV_VPHONED_PREVIEW_MS` | `1–5000` | off | Renew interactive boost on active frame export (`copy_iosurface` / `render_iosurface` / `render_slot`) or visible window presentation |
| `VPHONE_HV_VPHONED_IDLE_CPU_PERCENT` | `2–50` (`+ 2.5, 3.5, 4.5, 5.5`) | off | Soft idle CPU budget for warm-restored 1-vCPU guests actively rendering unwatched frames (requires `VPHONE_HV_VCPU_QOS=vphoned` and a valid `VPHONE_HV_VPHONED_PREVIEW_MS`; pacing wakes immediately on `:1339` requests or preview frames, defers for `1,700 ms` at `>= 6%` or `250 ms` below `6%` after an RPC/preview burst, and holds motion for `250 ms` at `>= 6%` or `3.8 s` after an observed frame advance below `6%` while leaving static displays unpaced) |

```sh
make test-qos
make bench
./vphone-bench --micro --json micro.json
./vphone-bench --matrix /path/to/fw-matrix --hv ./vphone-hv --md matrix.md --json matrix.json

# Run the in-guest Geekbench 6 + 3DMark native CPU / Metal GPU / VirtIO-blk storage suite on a booted VM:
vphone-cli vm benchmark <name> --profile standard [--json]
```

See [Cross-Silicon Benchmark & Static Translation](../Research/Host/cross_silicon_benchmark_and_static_translation.md) for measured Apple M3 Ultra, M4, M5 Pro, and M6 results.

## `VPhone.bundle` & `vphone-cli` Integration

`VPhone.bundle` builds and stages `Contents/MacOS/vphone-hv` (ad hoc signed with **only** `com.apple.security.hypervisor = true`, enforced by `ValidateBundle.sh`) as the VM process of every machine. `vphone-cli` starts it for `vm create` (from IPSWs or `--template`), `vm launch`, DFU restore (`vm launch --dfu`, then `restore`) and `vm template setup`, and checks it in `host preflight`; `vm stop` signals it. Machines on a remote disk (`vm create --remote-disk`, `vm storage`) are described in [Machines on a remote disk](../Research/Host/remote_disk_machines.md). `cfw install` does not boot a guest: it mounts the guest disk on the host as root. `VPhoneHypervisor/` stays self-contained for standalone builds.
