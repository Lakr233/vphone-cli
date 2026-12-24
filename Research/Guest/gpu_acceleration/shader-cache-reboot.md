[GPU Acceleration in the Guest](../gpu_acceleration.md)

# The shader cache across reboots

## The guest's own shader cache is thrown away at every boot

Per round, on a cold boot (guest `processes.list` CPU at each window edge, host
`proc_pid_rusage` of the VM service and the GPU tasks): the first go-home differs
from later ones in one way only. The **guest's** `MTLCompilerService` takes
0.41 s of CPU there (0.49 s in open1, 0.15 s in open2, then nothing), while
SpringBoard and backboardd use the same CPU in every round. Host disk reads of
`Disk.img` are negligible. Its log (`logs.syslog` for `MTLCompilerService`)
shows the work is all for backboardd: over three rounds, 71
`MTLSpecializeFunctionToArchive` requests (820 ms) and 90 `MTLBuildFunctions`
(189 ms), on every boot.

Why the guest compiles at all, and why it starts over at each boot:

- CoreAnimation normally renders from precompiled pipelines in
  `MTLBinaryArchive`s. On the paravirtual GPU, backboardd logs `Precompiled
  pipelines disabled on unsupported hardware.`, so every pipeline is built at
  run time, on its render thread.
- backboardd does keep a Metal cache. `StartWindowServer` calls
  `MTLSetShaderCachePath` with its system container's Caches
  (`/private/var/containers/Data/System/<uuid>/Library/Caches`, holding
  `functions.{list,data}` and `32023/libraries.*`). Within one boot it works: a
  backboardd killed and relaunched compiles nothing.
- Across a boot it does not. The cache key is constant: the driver's
  `-[AppleParavirtDevice setupCompiler]` passes `cacheUUID` = SHA-256 of its
  own build date, and Metal mixes in only its build stamp. But
  `libCoreFSCache.dylib` writes `kern.bootsessionuuid` into the head of
  `functions.list` (bytes 4–39, after the magic `45 36 27 18`). At open it
  resets a cache stamped by another boot. Seen directly: the header went from
  `96E73E64-…` to `30366BEF-…` with the boot session, and `functions.list`
  from 19,372 bytes to 1,004. A clean `system.shutdown` changes nothing.
  Every guest Metal cache follows the same rule, SpringBoard's and the apps'
  (`/var/mobile/Library/Caches/<bundle id>/com.apple.metal`) included.
- `libCoreFSCache` reads `FS_CACHE_REUSE_ON_REBOOT`. With it set, a cache from
  another boot is kept. Verified without rebooting: write a foreign UUID into
  the header and relaunch backboardd. Without the variable the cache resets
  (19,260 to 5,932 bytes). With it set through `launchd.setenv`, nothing
  changes (19,148 bytes, foreign header kept) and backboardd compiles 2
  functions in the guest instead of 92.

  **2026-11-03 correction:** on the measured iOS 26.6.2 base the same env=1
  branch also skips the 32-byte compiler cache key, not just the 64-byte
  boot/system stamp. Therefore a compiler update can retain stale shader
  output even after its key changes. The native GLES cache repair keeps the
  key comparison on the reuse path and derives the driver's key from the
  installed plugin; see [Native GLES semantics](opengl-es.md#native-gles-semantics).
  The measurements above establish cross-boot reuse but did not test compiler-version changes.

Effect on the first go-home, five Settings rounds after a backboardd relaunch
with a foreign UUID in its cache (a stand-in for a boot):

| Guest cache | Host cache for backboardd's new task | Runs | close1 on time | Guest compiles for backboardd |
| --- | --- | --- | --- | --- |
| reset (today) | cold | 3 | 50.9 / 50.0 / 51.9% | 92–93 |
| reused | cold (about 120 host compiles) | 2 | 56.4 / 56.9% | 2–3 |
| reused | seeded with its own files | 2 | 65.3 / 71.4% | 0–2 |

Later go-homes run at about 78–83% on time in every mode, and no run had a GPU
restart. Fixing both caches makes the first go-home better than any cold one,
and it is the only combination that does. It is not yet as smooth as a warm
one. Settings' own first open still compiles about 20 functions on the host.

What setting the variable at boot takes:

- iOS launchd ignores `/private/var/db/com.apple.xpc.launchd/config/system.plist`
  `EnvironmentVariables` (tried: not applied, cache reset). `launchd.setenv`
  lasts only until the next boot.
- So the variable comes from SystemHook (`VPhoneGuestComponents/SystemHook`),
  which is inserted into every spawn. Its constructor calls
  `setenv("FS_CACHE_REUSE_ON_REBOOT", "1", 0)` first, before the xpcproxy,
  `DISABLE_TWEAKS` and per-daemon early returns, and before any Metal code in
  the process runs. It does so only while `/usr/lib/vphone-metal-cache-reuse`
  exists. That marker is the patch `system-systemhook-cfw-metal_cache_reuse`
  (Guest System set, on in `standard`, off for Apple TV): `cfw install` and
  `cfw update-environment` write it when the patch is selected and remove it
  when it is not. A SystemHook without the marker behaves as before.
- The host half is the backboardd-only seed above, with the same caveat: it
  relies on backboardd's task being the first one created. It is not part of
  this patch.

## Real reboots with the patch (2026-10-19)

`Lychee` again, now on a local 2.10.1 build with the patch. Each run is a real
reboot: vphoned `system.shutdown`, then `vm start`, unlock, 10 s, then five
Settings rounds measured as above (guest `CARenderServerGetFrameCounter`
probe, 3 s windows, on time = gap of 20 ms or less). Guest compiles are the
`Compilation SUCCESS (ParentProcessName=backboardd…` lines in `logs.syslog` for
`MTLCompilerService` over the rounds. The header is bytes 4–39 of backboardd's
`functions.list` in its system container. The host cache was cold in every
run. GPU restarts are the `Trying to restart GPU` lines in that boot's
`Lychee.log`.

| Run | Bundle | Header after boot | `functions.list` before shutdown → after boot | backboardd guest compiles | GPU restarts | close1 on time | close2–5 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| base1 | 2.10.1 | new | 10,356 → 10,804 | 142 | 0 | 30.4% | 67–90% |
| base2 | 2.10.1 | new | 19,372 → 10,692 | 146 | 0 | 31.7% | 66–86% |
| new1 | patched | kept | 6,156 → 8,844 | 159 | 0 | 31.8% | 62–93% |
| new2 | patched | kept | 19,204 → 19,316 | **0** | 0 | **43.9%** | 67–90% |
| new3 | patched | kept | 19,316 → 19,316 | **0** | 0 | **37.3%** | 63–89% |

- The cache now outlives a reboot: the header stays `8A5597B7-…` through three
  boots and the file keeps its size, where every unpatched boot writes a new
  boot UUID and starts again from about 10 KB.
- new1 compiled as much as a cold boot because the boot before it was the
  first with the variable and did no rounds, so its cache held 6 KB. From then
  on (new2, new3) backboardd compiles nothing in the guest during the rounds,
  and `MTLCompilerService` logs nothing at all.
- The first go-home rises from about 31% to 37–44% on time. That is less than
  the 51% → 56% the fake-boot stand-in predicted for the guest cache alone
  (from a lower starting point here: a real boot has more going on in its first
  minute than a relaunched backboardd). Later rounds are unchanged. The rest
  of the first go-home is the host cache, which still recompiles at every boot.
- Installing it here: Lychee had no restore tree for `cfw install`, and
  `cfw update-environment` refused to run with less than 50 GiB free on the
  volume (17 GiB). The new SystemHook reached the guest through vphoned's live
  environment sync at `vm start`, and the marker was written with vphoned
  `files.write`, i.e. the bytes the installer writes, not the installer itself.
  The installer step is unchanged code in the same shape as the persona-lookup
  marker next to it, and is not exercised by this run.

## Verdict

- Per-process host seeding is safe in every run made: eleven with Camera or the
  Settings loop, three of them with all eleven apps.
- Neither cache alone fixes the first-use lag. The guest's Metal cache, reset at
  every boot through `kern.bootsessionuuid`, is half of it. The host's per-task
  cache, emptied with every task, is the other half. With both kept, the first
  go-home goes from about 51% to 65–71% on time.
- The guest half is an environment variable that Apple's own library honours,
  and it reaches every process. It ships as
  `system-systemhook-cfw-metal_cache_reuse`. On real reboots it keeps the
  guest cache and removes every guest compile, taking the first go-home from
  about 31% to 37–44%. The host half rests on the first-task assumption
  described above and does not ship.


The tools for these runs were scratch code outside the repo: a cache dumper, an
ID rewriter, the guest frame-counter job (C, built with `xcrun -sdk iphoneos
clang`) and zsh drivers. The method to repeat: watch the guest log for `Trying
to restart GPU` and capture backboardd's syslog while Camera launches. A result
without the restart count is worthless, and so is one that stops before Camera.
