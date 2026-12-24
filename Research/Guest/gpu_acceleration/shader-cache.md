[GPU Acceleration in the Guest](../gpu_acceleration.md)

# Lag after every boot

## Lag After Every Boot

Home Screen page swipes on `hz120-ipadpro`, by time since the VM started:

| Since start | On time | Hitches | Host shader compile | Busiest guest processes |
| --- | --- | --- | --- | --- |
| 7 s | 84% | 14 | 59% of a core | dasd 53%, SpringBoard 35%, backboardd 28%, MTLCompilerService 22% |
| 54 s | 89% | 1 | 1% | SpringBoard 25%, backboardd 17% |
| 85 s | 98% | 3 | 0% | backboardd 28%, SpringBoard 28% |

That is the lag the issue describes: after-boot work in the guest plus shaders
being compiled again, gone in about a minute and a half.

The shaders are compiled again because the host's shader cache is never hit.
Opening four apps that had all been opened in earlier boots cost 1.40 CPU-seconds
of host `MTLCompilerService` the first time after a restart and 0.19 the second
time in the same boot.

## Why the cache misses

By default, Virtualization gives ParavirtualizedGraphics a cache directory per VM,
`$DARWIN_USER_CACHE_DIR/com.apple.paravirtualizedgraphics-<number>`, and each
host GPU task keeps its Metal function cache in a `task-<key>` directory under
it. The vphone launcher now keeps a durable copy in the machine folder
(see "Cache location and migration" below). The historical observations here
predate that relocation. `-[PGRemoteTask calculateCachePathAndExtension:taskRoot:]` picks the key:

- when the device's feature byte `0x36` is set, it reads 60 bytes of the guest's
  task root page and takes the 20 at offset `0x28`; if they are not all zero,
  the key is those 20 bytes in hex, 40 characters;
- otherwise the key is ten random bytes, 20 characters.

Across every VM and every boot on this Mac — 1823 task directories — the name is
20 characters, the random form. Not one is keyed. So the keyed branch is never
taken here, for any guest, which matches the feature byte being off:
`-[_PGDevice features]` returns the struct inline at device `+0x4e4`, and byte
`0x36` of it (device `+0x51a`) is what gates the read. The guest side has nothing
to offer it either: the AppleParavirt kext's task-root setup makes no use of a
cdhash or any 20-byte identity (its code-signing strings are XNU's, not the
kext's).

So this cannot be fixed by a guest firmware patch, which is the only thing
`fw`/`cfw` produce:

- The cache that misses is the **host's**, kept by `PGRemoteTask` in the VM
  service's address space.
- Whether it is keyed is decided **host-side** by that feature byte, which is off
  on this ParavirtualizedGraphics version and is not something the guest is seen
  to switch.
- Even with the feature on, the key is read from the guest's task-root page, and
  giving the guest driver code to populate it would be new kext code — but it
  would still only matter if the host read it, which it does not.

**Correction (2026-10-19):** the guest does switch that byte. It is
supportsTask3, set by the binary version the guest kext negotiates, and a
kernel patch can ask for it. See "The keyed host cache: binary version 252
(Task3)" below. The rest of this paragraph predates that.

Reaching the host cache would mean changing the host ParavirtualizedGraphics
framework. That is Apple's code on the sealed system volume, and the shipped
bundle runs only system libraries, so it is out of scope. The post-boot
recompile is therefore a limitation of the host paravirtual GPU, not a guest
patch we can write. (A per-app `MTLBinaryArchive` inside a guest app would
persist that app's own pipelines, but that is an app change, not a VM one.)

## Seeding the cache from the host (2026-10-18)

The section above concluded that only Apple's framework could fix the misses.
The cache is plain files in a user-owned directory, so a host process can write
into it before a task opens it. That works. A seed is safe only when it holds
what **the same guest process** compiled in an earlier boot. A seed that mixes
entries from several processes hangs the guest GPU. The safe form works, but
it buys little: about two points of on-time frames. So nothing ships.

Measured on `Lychee` (iPhone, iOS 27.0.1, cloudOS 26.4 (23E5207q) driver,
macOS 27.0.1 host, bundle 2.10.1).

## What the host checks on a hit

`-[ParavirtualizedGraphicsGPUTask handshakeWithTaskRoot:…cachePath:cacheExtension:reply:]`
in `com.apple.gpusw.ParavirtualizedGraphicsGPUTask` consumes the sandbox
extension and calls `MTLSetShaderCachePath(cachePath)`. Without a path it sets
`FS_CACHE_SIZE=0`. Everything after that is Metal's ordinary per-process
function cache, `MTLCompilerFSCache` under `MultiLevelBinaryFSCache` in
`Metal.framework`. PG adds no format and no check of its own.

`MTLCompilerFSCache::getElementImpl(MTLUINT256_t, void**, size_t*)` looks up the
key, requires the entry to be longer than 64 bytes, and compares the first 32
bytes with `SHA-256` of the body and the next 32 with the key it asked for. A
mismatch calls `invalidateCache()`, and a match returns the body. That is the
whole check. Nothing on a hit names a process, a device or a driver. A
well-formed entry is used as it is, whatever task wrote it.

PG then builds the pipeline with
`newComputePipelineStateWithDescriptor:options:0 reflection:nil error:`, after
`setResourceIndex:` and `setForceResourceIndex:YES` from the guest's command.
On failure it logs `Failed to create compute pipeline: …` to its host log.

## File layout

- `com.apple.paravirtualizedgraphics-<ecid in decimal>/task-<random>/<arch>/functions.{list,data}`,
  `<arch>` being `16777235_530` here. A task's directory goes away when its
  process exits. The framework leaves a directory that no task owns where it
  is: ten made by earlier experiments outlived many boots.
- `functions.list`: a 32-byte constant header, then for each entry its fields
  and its key, then 8 zero bytes. The first entry's fields are `u32` tag, `u64`
  0, `u64` size, `u64` offset; the others' are `u64` 0, `u64` size, `u64`
  offset. A key is 32 bytes and comes *after* its entry's fields.
- `functions.data`: the entries, 8-byte aligned, padded to a multiple of 64 KiB.
  An entry is `SHA-256(body)`, its own key, then the body. `size` counts all
  three.
- Bodies are of two kinds. A Mach-O (`feedfacf`) holds an AGX binary with
  `__TEXT,__text` and `__GPU_METADATA`, `__GPU_LD_MD`, `__GPU_STATS_MD`,
  and the rest. A blob starting `ef13c710` carries argument names
  (`mvp_matrix`, `view_matrix`, `Params_t`…), which looks like reflection.
  These are the "pairs" seen earlier. In the 656-entry task, 400 are Mach-O
  and 256 are blobs.

## Why a mixed seed breaks

The same key holds different bytes in different processes. Every
cross-process difference found (44 shared keys over six tasks of one boot)
falls in one of three places:

- `__GPU_STATS_MD`: the compile time. Harmless.
- One `u32` in `__GPU_LD_MD`, in the record `0x0c, 0x10, ID, 0, 0, len, name`
  (the name being the AGX function's, such as `fca15dhmha4` or `eot`). In one
  task the ID follows the order of compilation: entries 29 to 43 carry 29 to
  43. Each binary therefore embeds a per-process compile counter.
- One or two words in the reflection blobs (for example 121 against 123).

Rewriting every Mach-O ID to `1000000 + n`, with the SHA-256 recomputed, did
**not** stop the failure on its own. The ID is not the whole story, and what
else ties an entry to its process was not pinned down.

The failure itself, now with both logs:

- Host (`log stream` for the GPU task and `MTLCompilerService`): every compile
  in backboardd's task succeeds, and no `Failed to create compute pipeline`
  is logged. `downsample_4_compute` is never sent to the compiler: it is a hit.
- Guest (`logs.syslog` for backboardd, taken while Camera launches): within
  about 2 s, backboardd's CoreAnimation command buffers end with
  `Caused GPU Hang Error (00000003:kIOGPUCommandBufferCallbackErrorHang)`.
  The GPU restarts, and only then does the next `newComputePipelineState…`
  fail. That failure is the `Compilation failed` abort in
  `CA::OGL::MetalContext::get_compute_pipeline` under
  `BlurStateCompute::downsample_box_4`.

So a hit is not rejected. It is *executed*, and the binary from another process
hangs the GPU. The ddmin pair from earlier, list positions 34 and 35, turns out
to be AGX's own blit kernel `blit_uber_buf_to_tex_uint`, not a CoreAnimation
kernel. The oracle was also flaky. Neither result was worth chasing.

## Seeding a task with its own entries

The first task the guest creates after start, about 7 s in, is backboardd's.
That is its render server: a backboardd crash takes down that host task.
`prefill` here fills only that task's directory, with the files the same task
had at the end of the previous boot.

| Seed for backboardd's task | Boot, unlock, launch Camera | Result |
| --- | --- | --- |
| Its own files from a previous cold boot | 3 runs | 0 restarts each |
| The `boot1` union of every task | 2 runs | 14 and 393 restarts |
| The `boot1` union with every ID rewritten | 1 run | 105 restarts |

The full test then ran as three pairs: a cold boot, then a boot whose backboardd
task was seeded with that cold boot's backboardd files. Each boot launched all
eleven apps, Camera included. Compile CPU is the per-process delta of host
`MTLCompilerService` CPU time across the workload.

| Run | GPU restarts | New backboardd / cameracaptured crashes | Host compile CPU | Compiles, all (backboardd) |
| --- | --- | --- | --- | --- |
| cold 1 | 0 | 0 | 3.86 s | 640 (374) |
| seeded 1 | 0 | 0 | 1.58 s | 270 (4) |
| cold 2 | 0 | 0 | 3.76 s | 632 (373) |
| seeded 2 | 0 | 0 | 1.58 s | 273 (7) |
| cold 3 | 0 | 0 | 3.89 s | 640 (374) |
| seeded 3 | 0 | 0 | 1.82 s | 313 (27) |

These runs also reported frame pacing. Those numbers are void, for two
reasons. They came from `AppUsage.lastSubmittedTime` of the host task's
`AGXDeviceUserClient`, which was later seen not to move at all during
animations. And the workload's `{"t":"home"}` is not a command
(`unknown command: home`; the home button is `{"t":"key","name":"home"}`),
so the apps opened on top of each other and the stores never held the
go-home animation.

Two more seeded runs went wrong because the harness picked a leftover union
directory instead of backboardd's task. They gave 1010 restarts each, which
confirms the mixed case once more.

## Where the first-use lag is

The complaint, reproduced: after a boot, opening Settings and going home is
choppy, and it smooths out after a few rounds. Frames here come from the guest:
a launchd job polls QuartzCore's exported `CARenderServerGetFrameCounter(0)`
every 0.5 ms and logs each change. Lychee renders at 60 Hz (gaps cluster at
14–17 ms). "On time" is a gap of 20 ms or less. Each window is the 3 s after
`apps.launch` of Settings (open) or the home key (close), five rounds, starting
about 14 s after the VM is up.

| Window | Cold A on time (bb compiles, Settings compiles) | Cold B | backboardd seeded from cold B |
| --- | --- | --- | --- |
| open1 | 69.8% (29, 23) | 68.3% (31, 20 in open2) | 75.6% (0, 15) |
| close1 | **36.1%** (57) | **43.6%** (61) | **38.1%** (0) |
| open2 | 76.1% (19) | 51.1% (20) | 81.6% (0) |
| close2 | 80.0% (2) | 73.3% (1) | 74.4% (1) |
| open3–5 | 83–86% | 78–87% | 80–86% |
| close3–5 | 79–84% | 69–77% | 70–78% |

Seeding backboardd's host task removed every **host** compile, and the first
go-home was still as choppy (38%). There is a second compile stage, in the
guest, and that is where the remaining first-use cost sits.
