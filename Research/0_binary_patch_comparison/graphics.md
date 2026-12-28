[Patch comparison](../0_binary_patch_comparison.md)

# Graphics, display and video

## Task3 shader cache on cloudOS 26.5+ and native cloudOS 27.2 (2026-12-28)

`kernel-cfw-paravirt_gpu_task3` (JB-32) widened its applicability from
`cloudOS == 26.4` to `cloudOS >= 26.4`. No new patch identifier and no new
bytes on cloudOS 26.4.

**Why.** Disassembly of `AppleParavirtGPUIOGPUFamily.kext` across staged
cloudOS kernels showed:

- `cloudOS 26.1` (`23B78`): `AppleParavirtGPU::setupVersion` requests binary
  version `238` (`< 245`) and lacks the 26.4+ feature table; stays excluded
  (`cloudOS < 26.4`).
- `cloudOS 26.5` (`23F77`) and `cloudOS 26.6` (`23G71`): `setupVersion` still
  requests `245`, and `AppleParavirtTask`'s initializer still writes the
  40-byte Task2 header into a 16 KiB descriptor, leaving `TaskRoot+0x28..0x3b`
  zero. The previous `cloudOS == 26.4` gate excluded these kernels, causing
  every respawned guest process to fall back to a random per-process host
  shader cache directory and cold-recompile shaders. All five Task3 patch
  sites resolve and emit cleanly on `26.5` and `26.6`.
- `cloudOS 27.2` (`24B119`): `AppleParavirtGPUIOGPUFamily.kext` implements
  Task3 natively (`setupVersion` requests `252`, `getAPVFeaturesForVersion`
  sets `supportsTask3`, and `AppleParavirtTask` zeroes and populates the
  20-byte `cdhash` at `TaskRoot+0x28..0x3b`). `patchParavirtTask3Version()`
  now recognizes both an already-patched kernel and native `>= 252` Task3
  roots via `ARM64Disassembler` semantic matching, reporting `patchesInPlace`
  with zero bytes written.

## PV video decoder flow in `standard` (2026-11-28)

`system-videocodecd-cfw-pv_decoder_flow` installs a `videocodecd`-only library
and UUID-bound metadata discovered from the final guest cache. It separates
buffer allocation from blocked frame output, guards decoder lifetime and
excludes output callbacks from the existing reply budget. `standard` and
`experimental` enable it; other presets leave it off. Selection has no release
or device-family whitelist: installation
checks the actual arm64e iOS/iPadOS ABI, runtime exports and private code
contracts. The library targets iOS 16; other binary platforms and plain
arm64 are skipped with an explicit not-applicable receipt. Unknown private
layouts also skip. Any other discovery error leaves the repair off and
pending with a warning; discovery never fails an install. Offline discovery
passes on iOS 26.6.1, 26.6.2, 27.0, 27.1 and 27.2; guest playback is
measured on 27.0/27.1 by the author. Maintainer sweep (2026-12-09, iPhone17,3
`standard`, fresh machines): 18.6.2 on cloudOS 26.1 skips as an unsupported
layout and installs normally; 26.0 (cloudOS 26.1), 26.6.2 (26.4 beta), 27.0.1
and 27.2 (27.2) install the pair and `videocodecd` loads it. A 1080p30 HEVC
and H.264 clip plays in Safari on all five (two screenshots 5 s apart show
moving frames; 900 frames at the end wherever the counter was read). The
stalled-callback case itself was not reproduced there.
The repair does not edit VideoToolbox's on-disk instructions. Removing both
added files restores native behavior on the next daemon launch. Installation
and removal use the private disk-clone transaction. Without a clone, a first
installation leaves this repair pending; an existing pair cannot be changed.
Root cause, native-host
controls, guest on/off/on results and limits are in
[the video decoder research note](../Guest/hevc_paravirtual_decoder_stall.md).

## GPU bundle now comes from the selected PCC image (2026-09-24)

The application no longer ships `AppleParavirtGPUMetalIOGPUFamily.tar`. During
`fw prepare`, `vphone-cli` creates a temporary PV=3 VM, boots it in DFU, and
restores the selected cloudOS IPSW through its own `VPhoneRestoreBridge`. The
preparer copies `AppleParavirtGPUMetalIOGPUFamily.bundle` from the sealed System
volume into the VM restore tree and removes the temporary VM. This is the
default path; `--gpu-driver-bundle` reuses a validated bundle instead. Both
cloudOS 26.1 and 26.4 PCC AEA key URLs returned HTTP 403 on 2026-09-24, so
the preparer no longer requests those keys before the temporary restore.
The temporary VM has no network device (2026-10-13): the restore runs over
the virtual USB device, and with the default `nat` NIC the Mac's shared vmnet
network and DHCP service came up for some seconds after the restore.
Both the JB host-mount installer and the filesystem merge copy this staged
bundle into the iPhone guest. The 26.4 `23E5207q` restored bundle has
`DTPlatformVersion=26.4`, `CFBundleVersion=64.4.4`, and binary SHA-256
`29ba36c7bc87d82c40fa1cecdf357e7a383fa70eb46df0d75869f5ac562aedbc`.
It lacks the compiler-plugin dylib present in the 26.1 bundle. A first boot
without it connected vphoned but left the VM window black: `MTLCompilerService`
repeatedly aborted in `messageHandler`, and `backboardd` reported
`XPC_ERROR_CONNECTION_INTERRUPTED` after repeated Metal compilation attempts.
The repository now builds `Siblings/GraphicLoader/main.mm` (the 0xjohnnydev compiler
plugin reimplementation) into an arm64e iPhoneOS dylib. `build.sh` signs and
compresses it into `vphone-cli.app/Contents/Resources/gpu/compiler-plugin.tar.zst`.
`fw prepare` decompresses and merges that dylib into the firmware-sourced GPU
bundle, and both JB installation paths require it. This adds a guest payload;
it does not patch the Apple GPU driver binary.

**`find -name '._*' -delete` → `deleteAppleDoubleFiles`,** and this one was nearly a
silent regression worth writing down. On a volume with native extended attributes,
**Foundation does not show `._*` entries at all**: `FileManager.contentsOfDirectory` and
`enumerator(at:)` both omit them, because Foundation reads such a name as the partner
file's metadata rather than as a file. `fileExists(atPath:)` compounds it by answering
*true* for a `._x` that is not in the directory. Measured on APFS:

| how the file was made | in `readdir` | in `contentsOfDirectory` |
|---|---|---|
| `open(2)` (what tar and libarchive do) | yes | **no** |
| `Data.write(to:)` / `FileManager.createFile` | **no** — folded into the partner's xattrs | no |

So the first port of this sweep — a `FileManager.enumerator` walk — found nothing,
deleted nothing and reported success, on exactly the files it exists to remove. The
shipped version walks with `opendir`/`readdir` and removes with `unlink(2)`, which is
what `find` did. `chownRecursively` shares that walk for the same reason. Both are
covered by `Tests/FirmwarePatcherTests/CryptexFileOpsTests.swift`, whose fixtures are
made with `open(2)` and asserted with `readdir` — a Foundation-built fixture would make
the test pass by having nothing to find.

**The rest are like-for-like:** `chmod` → `FileManager.setAttributes`, `chown -R 0:0` →
`lchown` over that walk (BSD `chown -R` defaults to `-P`, so symlinks are not followed),
`ln -sf` → `createSymbolicLink` after removing what was there, with the one deliberate
difference that a real directory in the link's place is now an error instead of ln(1)'s
silent nested link. `diskutil image resize --plist | plutil -extract max raw` loses the
shell and `plutil`: the plist is parsed in-process, starting at `<?xml` so that a warning
on diskutil's merged stderr can no longer be handed back as the `--size` argument.

## ProMotion joins `standard` (2026-10-09)

No new Apple binary patch and no new bytes. JB-30, the 120 Hz timing element,
leaves `standard`'s block list and `FirmwarePatchSetCatalog.manualOnlyPatches`,
so every new VM's paravirtual display advertises 120 Hz. It has no version gate,
so it lands on every base. The pipeline's no-plan fallback in
`buildComponentList` is on too, so a pipeline built without a preset agrees with
`standard`; the patcher's own `applyProMotion` default stays false, so
`KernelcacheCustomFirmwareComparisonTests` still compares against the records the
reference was taken from.

**Why.** Measured since 2026-10-04 (`Research/Guest/display_refresh_rate.md`): the
host scans out every frame the guest presents up to 120, the userland renders at
the advertised rate with no change of its own, a static screen costs what it did
at 60 Hz, and a guest with the patch booted on iPadOS 26.6.2 and iOS 27.0. The cost
is unchanged: up to twice the host CPU and GPU while the guest animates.

**Depends on Lakr233/vphone-cli#643 for iOS 26.** On an iPhone17,3 26.6.2 guest
with the 2.9.0 guest components, SpringBoard deadlocked in three of three 120 Hz
boots. Its main thread held `libvphoneattitude`'s `@synchronized` lock in the
`setDeviceMotionUpdateInterval:` hook while waiting for Core Motion's MotionThread,
which was waiting for that lock in the `isDeviceMotionActive` hook (guest spindump,
symbolicated against 23G90). #643 fixes that lock order. With its fix cherry-picked,
the same guest booted at 120 Hz and scrolled Settings at 119.3 frames per second.
Details: `Research/Guest/display_refresh_rate.md`, "iPhone 26.6.2, and the attitude
hook deadlock".

**Renamed, with a migration.** The editor titles it ProMotion and the naming rule
gives `cfw` to a patch `standard` turns on, so the record is
**`kernel-cfw-display_promotion`**. The old `kernel-exp-display_refresh_120hz`
shipped from 2.4.2, unlike the same-day `kernel-exp-paravirt_user_clients`, so a
VM may have it checked. `FirmwarePatchSetCatalog.renamedPatches` maps old to new,
and `VPhonePatchPresetStore` reads `PatchSelection.plist`, `PatchPlan.plist` and
`PatchReceipt.plist` through it: such a VM resolves instead of failing `fw patch`
with `unknownPatch`, and its kernelcache counts as already carrying the patch.

**Existing `standard` VMs** now read as wanting it in the kernelcache part and
keep 60 Hz until `cfw update-kernel` or a restore writes it.

**Opting out.** `vphone-cli fw set-patches <vm> --block
kernel-cfw-display_promotion`, then `cfw update-kernel`.

## Heap index buffers reach the host whole (2026-10-14)

New guest patch **`system-paravirt_gpu-cfw-heap_index_offset`**, on in
`standard`: four words in the paravirtual GPU driver. Until 2026-12-25 it was
declared for cloudOS 26.4 only; now
[the installed driver decides](opengl-es.md#the-driver-decides-2026-12-25).

**Symptom.** Unity games (Wing Fighter on iOS 27.0.1, Subway Surfers on iPadOS
26.6.2) drew meshes with the right vertices and the wrong triangles. A probe
from a launchd job showed every plain-buffer path correct and every index
buffer sub-allocated 64 KiB or more into an `MTLHeap` wrong, unless the draw's
own `indexBufferOffset` forced the 64-bit command.

**Cause.** `-[PGSerializerRenderCommandEncoder drawIndexedPrimitives:…]` picks
a compact command with 16-bit fields when the draw's arguments fit in 16 bits,
then stores `[indexBuffer parentResourceOffset] + indexBufferOffset` in one of
those fields (`strh`). The heap offset is never part of the test, so it wraps.

**Patch.** The selecting `cbz`/`cbnz` in each of the three methods (two in the
`baseVertex:baseInstance:` one) becomes a `b` to the full command:

| Offset (23E5207q) | Offset (24B115) | Before | After |
| --- | --- | --- | --- |
| `0x140b0` | `0x148ac` | `dc0000b5` `cbnz x28, +0x18` | `06000014` `b +0x18` |
| `0x1421c` | `0x14a20` | `db0000b5` `cbnz x27, +0x18` | `06000014` `b +0x18` |
| `0x143b4` | `0x14bc4` | `540100b5` `cbnz x20, +0x28` | `0a000014` `b +0x28` |
| `0x143c4` | `0x14bd4` | `78010034` `cbz w24, +0x2c` | `0b000014` `b +0x2c` |

The sites are found by content, not offset: the compact command's `mov w2,
#size ; mov w3, #command` pair is unique in `__text`, the word before it must
be the `cbz`/`cbnz`, and its target must hold the full command's pair. The
patched 23E5207q driver hashes to
`5c172ab9ff049e7107ea9e4bd276c6b024f6b31e4556f9a847e5be5e6692cf2d` before
signing (pristine `29ba36c7…aedbc`); `CustomFirmwareParavirtGPUIndexOffsetTests`
checks it against `VPHONE_MACHO_PRISTINE`.

**Where.** `cfw install`, right after the GPU bundle step, through the
`patch-paravirt-gpu-index-offset` verb, from a `.bak` beside the driver, then
`codesign` over the bundle as for `VirtualAudio.plugin`. Off restores the `.bak`.
A bundle the same run reinstalled from the restore tree is already pristine, so
off then needs nothing and the receipt does not keep the patch live. An existing
VM gets it from `cfw update-environment` on the stopped machine: the guest patch
steps run there too, without the restore tree, over the driver already in place.

**Not covered.** `drawPatches:…`, `drawIndexedPatches:…` and
`-[PGSerializerBlitCommandEncoder copyFromTexture:…toBuffer:…]` store
`parentResourceOffset` in 16 bits too. They were not measured and are left as
they are.

## Guest Metal caches survive a reboot (2026-10-19)

Row 29. `system-systemhook-cfw-metal_cache_reuse`, declared in the Guest
System set, is on in `standard` and `experimental` and blocked in both Apple TV
presets (they carry no SystemHook). Its target is the marker
`/usr/lib/vphone-metal-cache-reuse`: `cfw install` and `cfw update-environment`
write it when the patch is selected and remove it when it is not, so it is
revertible. While the marker exists, SystemHook's constructor sets
`FS_CACHE_REUSE_ON_REBOOT=1` before anything else unless the variable already
has an explicit value, so `libCoreFSCache` can keep
each Metal cache stamped by an earlier boot instead of resetting it. No system
binary, shared cache or kernel byte changes.

Verified on `Lychee` (iPhone, iOS 27.0.1, cloudOS 26.4) with real reboots:
backboardd's `functions.list` keeps its boot UUID header and size across three
boots, guest compiles for backboardd during five Settings rounds fall from
about 145 to 0, no GPU restart, and the first go-home goes from about 31% to
37–44% on time. Numbers and method: `Guest/gpu_acceleration.md`, "Real reboots
with the patch (2026-10-19)".

Host cache storage (2026-10-20): the launcher keeps a durable whole-directory
snapshot in `<machine>/ShaderCache`, seeds Apple's normal ECID working cache
before boot, and checkpoints after guest shutdown and again in the parent CLI
after vphone-vm exits. A symlink experiment was rejected after sandbox denials
and repeated compilation; the working root remains a real directory. This adds
no binary patch and changes no Task3 key bytes. Index/data pairs stay together;
copies are staged before whole-directory replacement and never merged across
independent trees. Permissions use the shared symlink-safe host-file walker.
The final bundle passed two Settings/Camera boot cycles with zero host GPU task
compiles and zero GPU resets, including restoration after moving aside Apple's
working directory. All 14 cache file checksums matched after each shutdown.
Migration checks and runtime evidence are in `Guest/gpu_acceleration.md`,
"Cache location and migration".

Deletion correction: a missing machine snapshot now clears an already managed
host working copy on the next boot, instead of importing it again. A shutdown
checkpoint does not recreate a deleted snapshot. The working copy's existing
`.host-ecid` marker distinguishes this reset from the first-use import. This
resets host caches only; guest caches inside `Disk.img` remain. Frame-counter
gaps in the earlier measurements do not independently demonstrate visible
animation stutter; the user reports smooth warmed animations.
The corrected bundle's reset/reboot test recorded 607 then seven host GPU task
compilation events (129 then one during Settings), with zero GPU resets on both
boots. Fourteen cache/permission tests and the complete bundle build pass.

Standard promotion (2026-10-20): JB-32 is now enabled by Standard as
`kernel-cfw-paravirt_gpu_task3`; all four record suffixes and kernel writes are
unchanged. The shipped plist and catalog fallback agree. tvOS presets retain
an explicit block. The old `kernel-exp-paravirt_gpu_task3` identifier migrates
in VM selections, plans and receipts, including explicit opt-outs. New template
keys include the enabled kernel patch, so a pre-Task3 template cannot satisfy
the new Standard plan. Existing VMs bind the new bundle and run
`cfw update-environment` and `cfw update-kernel` while stopped, keeping data.
See `Documents/en/storage/shader-cache.md` and the Standard promotion section in
`Guest/gpu_acceleration.md`. The previous opt-in notes describe development
validation; older host compatibility remains untested.
Promotion validation: 62 focused tests passed, as did the full `VPhone` bundle
build and admission check. The built CLI recognized Lychee's old Task3 receipt
under the new name as applied, enabled by its preset and not pending.

Review fixes (2026-10-21): JB-32 is declared for cloudOS 26.4 only. On the
cloudOS 26.1, 26.2 and 26.3 research kernels the owning-task anchor in the
superclass initializer does not resolve, and an ungated Standard patch made
`fw patch` and `cfw update-kernel` abort for every iOS 18.6.2–26.3.1 machine.
The `.features` site no longer loads a fixed 245: it branches to
`.features_code` (`sub x0,xV,#246; tbnz x0,#63; tbnz wV,#31; mov w0,#245`,
else `mov x0,xV`), which passes the granted version through when it is the
kext's own or lower, and a refusal unchanged. A host that does not know the
requested version grants its own maximum without the refusal bit
(`-[_PGDevice setBinaryVersion:]`: macOS 15.6.1 → 209, 26.0 → 233,
26.4 → 245, 27.0.1 → 252), so the fixed 245 had claimed 8 feature flags on a
15.6.1 host and 4 on 26.0 that the host never enabled. The clamp uses only
existing Keystone-checked encoders; the Task3 fixture test executes it for
252, 246, 245, 233, 209 and a refusal. The persistent host shader cache is no
longer required to launch: a VM that cannot prepare one logs a warning and
boots without it.

## iOS 18 GPU transport (2026-11-05)

Row 37. An iPhone17,3 iOS 18.6.2 guest on the cloudOS 26.1 kernel had no Metal
device, because `fw prepare` staged the cloudOS's paravirtual driver and iOS 18
cannot load a 26.x one. `system-systemhook-cfw-ios18_gpu_transport` is selected by
`standard` for iOS 18.6 on cloudOS 26.1 only. TV, HomePod and HomeView presets
exclude it, a VM with no plan does not get it, and opt-in cannot widen the gate.

**Reveal.** Trace each user-client call from a guest test process with the
prototype detours; diff every `bl _IOConnectCall*` site of IOGPU.framework in the
22G100 and 23B85 caches by caller symbol (`w1` selector, scalar and struct
counts); sweep accepted struct sizes of each AppleParavirtGPU method against the
26.1 kernel from a guest test binary. The full table and the steps for another
pairing are in `Research/Guest/ios18_gpu_transport.md`.

**Change.** No Apple binary is modified. `fw prepare` stages the driver from the
iOS release's own cloudOS (18.6, 22G86), cached in `~/.vphone/gpu-drivers` and
otherwise recovered by the usual temporary restore. SystemHook detours four IOKit
entry points with MISFixDetour, only while the marker exists, and translates IOGPU
device-client calls only. `cfw install` writes the marker only when the installed
driver's `DTPlatformVersion` is the iOS release; switching the patch off removes
it. Rules are unit-tested by `make test-ios18-gpu`.

**Validation.** See `Research/Guest/ios18_gpu_transport.md`, "Verified".

**Icon store (2026-11-05).** The guest's IconServices store kept the transparent
graphic icons it rendered before the transport, so Settings' rows stayed blank.
`cfw install` writes the marker once, and vphoned (`GuestIconServicesCache`)
removes the store at startup when it was created before the marker, then stops
iconservicesagent; the Data volume is out of the host's reach. No Apple binary
change.

**Safari (2026-11-13).** An iPhone SE 3 on iOS 18.6.2 (22G100) and cloudOS
26.1 (23B85) still showed black page content with the iOS 18 GPU transport
installed. The accessibility tree exposed the page and text written by
JavaScript. Disabling GPU-process DOM rendering exposed the page background
but no text. Disabling GraphicsLayer accelerated drawing restored text.
Disabling GPU-process canvas rendering restored the blue rectangle drawn by
the test page's 2D canvas.

`system-systemhook-cfw-ios18_safari_software_rendering` is selected by
`standard` for the iOS 18.6 / cloudOS 26.1 pairing. Its system-volume marker
lets SystemHook supply the two overrides in MobileSafari's volatile argument
domain at startup. Blocking the patch removes the marker on the next CFW
environment update. See the [Safari validation in the transport notes](../Guest/ios18_gpu_transport.md#safari).

**Astronomy and Safari guest rendering (2026-11-18).** On iPhone SE 3 with
iOS 17.7 and cloudOS 26.1, the Astronomy poster's Calliope sky mesh draws
corrupt triangles behind otherwise intact planets. The selectable
`system-systemhook-cfw-ios17_astronomy_background` fallback omits that indexed
background draw and preserves star sprites and planet rendering. The installer
sets the marker only with the validated legacy GPU transport present. See
[Astronomy background](../Guest/ios17_bringup.md#astronomy-background).

The existing Safari marker on iOS 18.6 now also sets
`CanvasUsesAcceleratedDrawing` to false through Cocoa's WebKit preference API
before a MobileSafari page is created. The GPU-process preference alone
does not control accelerated buffers created in WebContent. See
[Safari](../Guest/ios18_gpu_transport.md#safari).

## Always On display (2026-11-02)

No new patch identifier and no new bytes in an Apple binary.
`preboot-cfw-devicetree_iphone_product` (the iPhone product repair, which `cfw
install` and `cfw update-environment` run) also adds
`/product/vphone-always-on-display = 1` when the board's own tree has
`/arm-io/disp0` `always-on-time`. MobileGestalt reads nothing by that name.
vphoned reads it at startup and answers DeviceSupportsAlwaysOnDisplay
(`2OOJf1VhaM7NxfRok3HbWQ`) and DeviceSupportsAlwaysOnTime
(`j8/Omm6s1lsmTDFsXjsBfA`) yes in the MobileGestalt cache's `CacheExtra`
(`GuestMobileGestaltAnswers`, `GuestMobileGestaltCache.presentAlwaysOnDisplayOnStartup`).
Settings then offers Always On Display and SpringBoard dims the Lock Screen
instead of turning it off. Issue #650.

**Why not the tree.** libMobileGestalt (24A446) answers the three questions from
one node:

| Answer | Source |
| --- | --- |
| DeviceSupportsAlwaysOnTime | `IODeviceTree:/arm-io/disp0` `always-on-time` |
| DeviceSupportsAlwaysOnDisplay | AlwaysOnTime, else `disp0` `always-on-device` |
| DeviceSupportsAlwaysOnDisplayFlipbook | AlwaysOnTime, else `disp0` `always-on-device-flipbook` |

Settings shows the row only with AlwaysOnTime (DisplayAndBrightnessSettings
asks for it; with AlwaysOnDisplay alone there is no row, measured). The board's
`always-on-time` therefore answers the flipbook yes too. CoreBrightness reads it
in backboardd (`-[CBAODState initializeAODSupportConfiguration]`) and drives the
flipbook through the panel controller (DCP), which the paravirtual panel does
not have. An iPhone18,1 27.0.1 guest with an `/arm-io/disp0` stub carrying the
board's `always-on-time` lost backboardd at every boot (`rebooting due to
critical process crashes: backboardd`) and launchd restarted it into the device
recovery environment. A second guest made without the stub booted, and
answering all three yes in its `CacheExtra` crashed it the same way. Without
the flipbook, `-[BLSHBacklightOSInterfaceProvider initWithPlatformProvider:]`
gives SpringBoard BacklightServices' own renderer (`BLSHPseudoFlipbook`), which
works on a guest. Answering the first two in the cache leaves the flipbook
unanswered there and so no. Keeping `always-on-time` in the tree and answering
the flipbook no in the cache would not do: the tree decides whenever the cache
is missing, at a guest's first boot and after every drop, and one boot with the
flipbook is enough to lose backboardd.

A guest that went through that crash loop kept losing backboardd after the
answers and the whole cache were removed; the cause was not found. Do not
test the flipbook answer on a VM you want to keep.

**When the answers land.** libMobileGestalt writes the cache when a process
first asks after it is gone: at a guest's first boot, and after vphoned drops a
cache older than the tree. vphoned waits for it (up to 10 minutes), adds the
answers once, and sets `mobilegestalt_restart_pending`; the cache keeps them
across boots, and a rebuilt cache gets them again at the next start. A new
machine's creation boots more than once, so it is offered from its first use.

**The window.** On a foldable guest the VM window covers the panel while
`display.orientation` says `screen_off`, so a waking panel does not show its
frame from before (`bde6440c`). SpringBoard posts `hasBlankedScreen` for the
always-on Lock Screen too, so the window covered it. FoldDisplay now publishes
whether the panel went off since SpringBoard last lit the screen
(`com.vphone.folddisplay.panel-dark`: 1 stayed on, 2 went off), and
`screen_off` is SpringBoard's blank and that.

**Verified.**
- New machine: iPhone18,1 27.0.1, cloudOS 26.4, bundle from this branch on
  2.14.2. `cfw install` logged `product/vphone-always-on-display: 'absent' ->
  '01000000'`; with nothing done by hand, the cache had both answers yes and the
  flipbook unanswered, Settings showed Always On Display On, and the locked
  screen stayed dimmed with the clock moving (9:34 to 9:36). No backboardd crash.
- Existing machine: iPhone19,4 27.1 (24A94425), `vm set-bundle
  --update-environment`. The repair added the marker; the next boot dropped the
  cache, the rebuilt one got the answers and the restart was reported pending;
  after the restart the Lock Screen went always-on, the panel state stayed 1,
  `screen_off` false, and the VM window showed it. With Always On Display
  switched off in Settings the panel went off (state 2), `screen_off` was true
  and the window covered it, then uncovered it on wake.

**Not covered.** Other iPhones with the display were not run. Apple Watch:
N227b's tree has `always-on-time` too, but on a Watch7,18 26.4 guest the same two
answers left the screen fully dark after the timeout (Carousel decides; not
investigated), so the repair stays iPhone-only. No iPad board has the property.
The VM keeps rendering while dimmed: there is no low-power display.
