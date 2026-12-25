[Patch comparison](../0_binary_patch_comparison.md)

# iPhone SE 3 and older iOS

## SE 3 iOS 18.6.2 pairing and driver extraction (2026-11-12)

The SE
catalog uses cloudOS 26.1 and the existing iOS 18.6 GPU transport. Fresh
preparation can take the 18.6 driver directly from the PCC OS image when
its AEA metadata supplies a valid embedded key, with read-only mounting
and platform validation. No GPU ABI rule or patch gate changed. See
[fresh creation, Metal readbacks and remaining limits](../Guest/iphone_se3_ios18.md).

## iPhone SE 3 (2026-11-12)

`iPhone14,6` / D49AP uses its own
750×1334 panel at 2x and existing board-presentation and LLB scale patches.
`devicetree-cfw-home_button_type` copies the concrete D49AP Home button
value into the installed SE tree only; restore trees and other devices keep
their existing bytes. No new patch identifier or preset. See
[bring-up and validation](../Guest/iphone_se3_bringup.md).

## iOS 18 guests on the research board (2026-10-21)

iOS 18.1 to 18.7.2 run on their own release's research board kernel, rebuilt
with the vphone600 kexts of the public cloudOS 26.1 (23B78), which still ships
vphone600 components. The userland comes from the iPhone XS family's IPSWs
(iPhone11,2/4/6), the only ones carrying every 18.x release, 18.7.x included.
`minimal` boots them as restored; `standard` boots them since 2026-10-24 (see
"`standard` on the iOS 18 research board kernels" below).

### The kernelcache

`kernel-boot-vresearch101_kext_mix` with the bases `18.1_22B83` to
`18.7.2_22H124` and the donor `vphone600_26.1_23B78`. Across versions an
import cannot be bound by name, so every donor import was resolved by code
identity, from 26.1 to 18.7.2 and from 18.7.2 to each release, checked against
the Apple-symbolicated macOS 26.1 (25B5062e) and 15.7.3 (24G419) KDKs; both
maps carry the names those targets have. The 26.1 map and the 18.x maps had
given 60 donor imports a neighbour's name, consistently on both sides, so the
research builds bound them correctly: the `IORegistryEntry` twins below, and
54 `OSMetaClass`, `IORegistryEntry`, `IOService`, `IOUserClient`,
`IOHIDDevice`, `IOHIDEventService` and `IOSCSIProtocolServices` virtuals
(the SCSI task management run was three slots off). The recipes give them
their real names. Every virtual one is proven by its vtable slot: the PAC
discriminator a donor kext signs the slot with is the
`ptrauth_string_discriminator` of the method's mangled name, the same slot in
both KDKs carries it, and each of the eight kernelcaches holds a signed
pointer with it to the renamed address. The `IORegistryEntry` twins also
have code markers:

| Function | Marker |
| --- | --- |
| `setLocation(const char *, plane)` | `OSSymbol::withCString`, then a virtual call with PAC diversifier 0x3025 |
| `setName(const char *, plane)` | the same, diversifier 0x848a |
| `setLocation(const OSSymbol *, plane)` | `plane + 0x30` (pathLocationKey), else `gIOLocationKey` |
| `setName(const OSSymbol *, plane)` | `plane + 0x28` (pathNameKey), else `gIONameKey`, and a `kernel_debug_string` call |
| `applyToChildren` / `applyToParents` | the same code but `ldr x1, [plane, #0x20]` (childKey) or `#0x18` (parentKey) |

`setName(const OSSymbol *)` had carried an extraction placeholder
(`_IOFreeDataSharable`, an unused KPI name of the 26.1 kernel) that no 18.x
symbol set lists; with the real names every donor import is a name the base's
own `com.apple.kpi.iokit` lists, and the symbol sets stay as Apple built them.
One import had been bound wrongly in every 18.x map: the donor's
`AppleEmbeddedHIDEventService::dispatchBiometricEvent` went to the base's
`IOHIDEventService` version (15 vtable slots in AppleEmbeddedLightSensor and
AppleSPU); in 18.7.2 the two are instruction-identical, and the recipes bind it
to the base's own `AppleEmbeddedHIDEventService` override.
18.5 to 18.7.2 take 18 donor kexts (the 16 of the 26.x recipes plus
IISAudioIsolatedStreamECProxy and ExclavesAudioKext, which the 26.1
AppleARMIISAudio needs); 18.1 to 18.3.1 take 15, without those three: 18.1
lacks the tightbeam API they import, and its addresses in 18.2.1 and 18.3.1
are not mapped reliably.

The 18.x kernels are kernel-first. They were first linked on another Mac or
macOS VM with an older kmutil over ssh (`VPHONE_KMUTIL_SSH`, since removed);
now the kmutil of macOS 15 links them on any macOS (below). Linked with the
kmutil of macOS 15.6.1, the 18.7.2 mix differs from the research build that
booted only in the 15 rebound pointers and the symbol sets that build had
extended.

### The kmutil of the base's own release

A mix links in the base's layout only with the kernel collection builder
Apple linked the base with: macOS 15 and 26.0–26.3 put `__TEXT_EXEC` of the
kernel first, 26.4 and later last, 27 keeps the auth stubs, and the version
in between can move other things. kmutil itself only gathers the inputs and
stamps its version (and a hash and UUID of it) into `__PRELINK_INFO`; the
layout is `libKernelCollectionBuilder.dylib` (dyld's AppCacheBuilder), which
exists only inside the dyld shared cache. Every kernelcache names its
builder in `_PrelinkKCID`, and the version is the one the macOS release of
the time ships as `KernelManagement_executables-<version>`:

| `_PrelinkKCID` | Bases | macOS whose recovery kmutil reports it |
| --- | --- | --- |
| `KernelManagement_host-463.40.2` | 18.1, 18.2.1, 18.3.1 | 15.1 (24B83) |
| `KernelManagement_host-463.100.7` | 18.5, 18.6, 18.7, 18.7.2 | 15.6.1 (24G90) |
| `KernelManagement_host-487.100.11` | 26.4, 26.5, 26.6, 26.7, watch 26.4 | 26.5 (25F71) |
| `KernelManagement_host-514.40.8` | 27.2 | 27.2.1 (26B131) |

`KernelCollectionToolchain` uses this Mac's `/usr/bin/kmutil` when it is the
version (thinned to its arm64e slice: macOS 27's is also arm64e.x1), else
reads the release's recoveryOS (`BaseSystem` in its BuildManifest, about
0.9–1.1 GB) out of the IPSW with parallel range requests, decrypts it
(`VPhoneAEA`, `/usr/bin/aea`), mounts it read-only and takes `/usr/bin/kmutil`,
the arm64e dyld shared cache and KernelManagement's configuration. The
recovery kmutil is the binary of the full OS (its hash is in the static trust
cache). Then:

- **The builder as a dylib** (`DyldCacheDylibExtractor`): the image is copied
  out of the cache keeping each segment's address modulo 4 KiB, so only ADRP
  page deltas change; every slide-info (v5) pointer becomes an
  `DYLD_CHAINED_PTR_ARM64E` fixup with its key, address diversity and
  discriminator (a rebase, or a bind to the symbol a dependent exports there,
  re-exports followed); branches into other images or the cache's stub
  islands go to new auth stubs, and ADRP+LDR/ADD pairs into the cache's
  coalesced GOTs to new GOT slots. The cache drops split-seg info, so an
  ADRP's users are found by a forward scan of its block; an access the scan
  misses would stay pointing into the cache, and none is left in the four
  builders above (an ADRP whose uses are partly outside the image, or whose
  target is outside without a use, is refused). The macOS 15 builders also
  carry `__unwind_info`: its one personality names a coalesced GOT slot and
  gets its own; their LSDAs only catch everything (`catch (...)`), which needs
  no type table, and an LSDA that catches a type is refused. `__LINKEDIT` is
  rebuilt (exports, symbols with the locals the cache keeps, indirect symbols,
  function starts), and the result is signed ad hoc. dyld loads it from
  `DYLD_LIBRARY_PATH` in place of the cached copy (`dylib-from-disk-to-override-cache`).
- **The configuration**: macOS 26 renamed `PlatformDriverExtensionsDirectory`
  to `PlatformDriverExtensionsDirectories` in
  `KernelManagement.framework/Resources/com.apple.kernelmanagement.plist`,
  and macOS 15's kmutil traps on the new file ("Configuration has unrecognized
  format"). `libvphone-kmutil-shim.dylib` opens its own release's copy in its place.
- **No root**: kmutil skips kexts root does not own, or with group- or
  world-writable files, without a word, even for `kmutil find`. The shim,
  inserted into the ad hoc signed kmutil (the system one ignores `DYLD_`
  variables), reports the invoking user's files as `root:wheel` without those
  write bits.

The toolchain is checked with `kmutil create --help` before it is kept in
`~/.vphone/kernelcache/kmutil/<version>`. Checked on 2026-11-13 on macOS 27.2.1:

- the extractor gives the same bytes as the prototype it was ported from for
  the 26.5 and 27.2 builders; with them, the kmutil of macOS 26.5 links a
  145-kext oracle volume byte for byte as the system kmutil of a macOS 26.5
  Mac had (kmutil's version string included), and the kmutil of 27.2 links
  the same volume as this Mac's system kmutil does; the 26.5 kmutil with the
  27.2 builder gives the 27.2 output instead, so the builder decides the layout;
- the macOS 15.6.1 kmutil links the staged 18.6 mix, unprivileged, in about
  2 seconds, to the mix a macOS 15 Mac of the same kmutil version (463.100.7)
  had linked over ssh, except the volume's path (another directory of the same
  length) and the unique identifiers and UUID kmutil derives from it.
- `fw kernelcache --kernelcache <file>` (no VM), from an empty cache: 18.6
  (15.6.1's recoveryOS fetched, 848 MB, 3 min 44 s in all), 26.6 (26.5's), 18.1
  (15.1's) and 27.2 (this Mac's kmutil) all mix. The 18.1 mix linked by
  463.40.2, the version Apple used, differs from the 463.100.7 link that booted
  only in `__PRELINK_INFO` (the version string and what it shifts); every code
  segment is the same.
- 27.2 kexts call `strcmp` in the kernel's `__bootcode` through their auth stubs,
  so `KernelCollectionStubCalls` takes a stub target in `__TEXT_BOOT_EXEC` as
  well as `__TEXT_EXEC`; it refused the 27.2 mix before.
- X1-only macOS 27+ hosts (e.g. Mac18,5 Apple M6, issue #1023) carry only
  `dyld_shared_cache_arm64e_x1*` without an unsuffixed `dyld_shared_cache_arm64e`.
  `KernelCollectionToolchain` now falls back to `dyld_shared_cache_arm64e_x1` and
  `kmutil`'s `arm64e.x1` slice (subtype 12), `DyldCacheDylibExtractor` lifts
  subtype-12 `libKernelCollectionBuilder.dylib` images with
  `DYLD_CHAINED_PTR_ARM64E_USERLAND24` fixups and PAuth_LR return terminators,
  and `StageBundle.sh` builds `libvphone-kmutil-shim.dylib` universal (`arm64e` +
  `arm64e.x1`) when the compiler supports `arm64e.x1`.

### The iPhone XS Max guest

`VPhoneGuestDevice.iPhone11_6` (1242x2688 at 458 ppi, scale 3; iPhone11,4
maps onto it) keeps the iPhone17,3 presentation of the converted tree, with
two changes its userland needs. Its asset catalogs only carry 2436 and 2688
artwork and its SpringBoard has no Dynamic Island, so
`devicetree-cfw-artwork_device_subtype` writes 2688 and
`devicetree-cfw-island_notch_location` removes `island-notch-location`
instead of setting it; without them Hello and the wallpaper stay empty and the
home gesture breaks.

### Restore image

| Patch | Target | Change |
| --- | --- | --- |
| `filesystem-boot-ios18_surface_compression` | the image's `/private/var/preferences/.GlobalPreferences.plist`, iOS 18 only | `CAEnableIOSurfaceCompression`, `CAEnableFramebufferCompression` and `CAEnableDeepFramebuffer` = false. iOS 18's AppleParavirtIOSurface maps only address format 0 and rejects the compressed surfaces CoreAnimation asks for ("invalid address format (3)"); backboardd retries its framebuffer allocation forever and the screen stays black. A backboardd restart comes up without the keys too; only a reboot shows the fix. |

The GPU driver is the cloudOS's own, as for 26.x: 26.x drivers do not load on
iOS 18 (`_OBJC_IVAR_$_IOGPUMetalHeap._device` is missing). cloudOS 18.7.2
ships the 18.7 driver, so a driver now has to be of the cloudOS's release
(major and minor version), not its exact version. The compiler plugin is the
bundle's own, as for every guest.

Touch: iOS 18 guests take every touch through vphoned; a touch that starts at
an edge carries the digitizer edge flags (the edge swipe fix), so SpringBoard's
home gesture works there too.

Checked on 2026-10-21: `vm create --device iPhone11,6` with the XS family's
18.7.2 (22H124) IPSW and cloudOS 18.7.2 (22H43) recovered the GPU driver in a
temporary cloudOS restore, linked the mix over ssh with the kmutil of macOS
15.6.1, restored, booted, and vphoned answered. Setup's Hello screen and the
lock screen show their artwork, the bottom-edge swipe unlocks, and from
Settings it returns to the home screen. 18.1 (22B83) on cloudOS 18.1, the
oldest base and one of the three with 15 donor kexts, and 18.5 (22F76) on
cloudOS 18.5 passed the same checks. The other four recipes resolve every
donor import but have not been booted yet.

### 2026-11-04 — `kernel-boot-thread_guard_violation` on iOS 18.6.2 / cloudOS 26.1

iPhone17,3 iOS 18.6.2 (22G100) pairs with cloudOS 26.1 (23B85), so the guest
boots the 26.1 `kernelcache.research.vphone600` while its iOS 18 base turns
`kernel-boot-thread_guard_violation` on. The 2026-10-24 shape then picked the
wrong function: in 26.1 `set_exception_behavior_violation` (foff `0xB04178`)
the guard call, `thread_guard_violation(current_thread(), code, subcode, true)`,
is the seventh instruction after its `mrs x0, tpidr_el1` (the code is built in
between), and the only BL within six instructions of an `mrs x0, tpidr_el1` is
`send_set_exception_telemetry`'s `get_threadtask(current_thread())` (foff
`0xB76068`, 588 callers). `RET` there returns the thread as its own task. The
first page fault of boot (a `memmove` into an unmapped buffer while OSKext saves
kext mutable segments, ESR `0x96000046`) calls `counter_inc(&task->faults)`
through it, faults on the garbage counter, and recurses in `vm_fault` until
`sleh_invalid_stack` raises `Invalid kernel stack pointer (probable overflow).`
That panic is taken on SP1, so its debugger trap (`0xe7ffdeff` in
`DebuggerTrapWithState`) panics again: the serial console only ever shows
"Nested panic … Unexpected debugger trap while SP1 selected", with entry 1
never printed (upstream #715). CPU1–3 are never started.

Reveal procedure: the frame-pointer chain of CPU0 in the post-panic spin, read
over the kernel GDB stub (`vm launch --kernel-debug-port`, lldb `gdb-remote`),
walked to its oldest frame; exception frames are the records whose return
address is not preceded by a call, and their `arm_saved_state` sits 0x10 above
the record (pc `+0x108`, far `+0x118`).

The fix keeps both existing rules and adds one in front: of the BLs within ten
instructions after `mrs x0, tpidr_el1`, the one whose argument setup contains
`movk xN, #imm, lsl #48` with `imm >> 13 == GUARD_TYPE_MACH_PORT`
(`EXC_GUARD_ENCODE_TYPE`, bits 61–63 of the code) wins. When no call carries the
type, the six-instruction rule applies exactly as before; the 18.6 kernel
should keep `0xA21D34` either way, but that kernel was not re-run here (the
18.6 test case is the synthetic shape described above, not its words). On 26.1
the patch now lands on `thread_guard_violation` at
foff `0xB4FFCC` (`0xfffffe0007b53fcc`: `get_threadtask()` against `kernel_task`,
`code`/`subcode` into `thread+0x390/0x398`, fatal bit in `thread+0x4d2`, then
`ldset #0x1000` = `AST_GUARD` on `thread+0x404`).

The patch is still needed there. With it blocked, the 26.1 kernel boots and
vphoned connects, but SpringBoard and runningboardd crash-loop on
`EXC_GUARD`/`GUARD_TYPE_MACH_PORT` "Unknown flavor 67" and "flavor 10" from
`mach_msg` (77 reports within minutes, Apple logo only). With the corrected
target the guest reaches the Hello screen and
`[control] connected to vphoned HTTP API (iOS 18.6.2)`.

Validation: `KernelExcGuardTests` carries 26.1's
`set_exception_behavior_violation` word for word and the 18.6 shape; with
`VPHONE_VP600_KERNEL` set, the real-kernel test checks that the patched
function raises `AST_GUARD`. Booted on 18.6.2 / cloudOS 26.1 (standard preset).

### 2026-10-24 — `standard` on the iOS 18 research board kernels

Checked on iOS 18.6 (22G86) on cloudOS 18.6 (22G86), VM restored with
`--preset standard --no-template`: boot, Hello screen with a working display,
vphoned, Setup skipped, and Frida 17.24.3 (`frida-server` as a launch daemon)
attaching to SpringBoard, trustd and backboardd, spawning Settings with an
Interceptor hook and following a foreign SpringBoard thread with Stalker. Every
change below is a second shape, tried only when the 26.x shape is absent: the
cloudOS 26.4 beta vphone600 kernel (as 26.x and as 27.x), the 26.4/26.5/26.6
mixes and the 26.4b/26.4/26.5/26.6 LLB, iBSS, iBEC and TXM patch byte for byte as
before. The 18.6 offsets are of the mix kernelcache and the decompressed images.

**The `kmem_init` panic** was `kernel-boot-thread_guard_violation`, the one
kernel patch pinned to iOS 18 bases and so never before applied to an 18.x
*kernel*. Its anchor chain takes the first BL near the
`com.apple.security.only-one-exception-port` reference whose target has a
TBZ and then a BL; on 18.x that is a zone helper (`tbnz w2, #6` on the alloc
flags), whose callee is a per-CPU zone allocator. `RET` there made every
allocation return garbage, so `kmem_init`'s first `vm_map_enter` failed with
`KERN_INVALID_ARGUMENT`. 18.x `set_exception_behavior_violation` tests
`thid_should_crash` with `ldrb ; cmp #1 ; b.ne` and calls
`thread_guard_violation(current_thread(), …)`; the patch now takes the callee of
the BL after `mrs x0, tpidr_el1` in the window's callees when exactly one exists
(18.6 `0xA21D34`, which compares `get_threadtask()` with `kernel_task` first).
The 26.x kernels match neither shape, as before — except that an iOS 18 base on
a 26.x kernel (18.6.2 on cloudOS 26.1) does match the second one, wrongly; see
2026-11-04 below.

| Patch | 26.x shape | iOS 18 shape (18.6) |
| --- | --- | --- |
| `llb-boot-rootfs` | `mov w8, #0x3b7/#0x3c2/#0x110` (iBoot `__LINE__` codes) | lines moved to `0x3ab`, `0x3b6`, `0x10d`: the last two `cbz w0 ; mov w8, #line` gates of the function holding the unique `cmp x8, #0x400 ; b.hs` (`0x27890`, `0x278E4`), and in the caller of the function laid out after it that tests `ldr xN, [xM, #0x78]` for null, that null check (`0x2B594`) and its last `cbz w0 ; mov w8 ; b` gate (`0x2B790`). Without them LLB falls into recovery once CFW changed the System volume |
| TXM string refs | `adrp ; add` | lone `adr` (+ `nop`): get-task-allow `0x1B5B8`, debugger entitlement `0x1B404`, selector 42/29 stub `0x22EC8` |
| `txm-boot-sel42_29` | `strb w0, [x20, #0x30]` | the flag the gate tests is at `+0x20` (`+0x30` is a pointer): the store is chosen from the gate's `add xT, xObj, #flag ; ldarb` (`ARM64.strbW0X20_20`, keystone-checked) |
| `txm-boot-developer_mode_bypass` | NOP `tbnz w9, #0` before the "system policy" string | `cbz w9, <enable block>` earlier in the function becomes `b` (`0x1B9C4`) |
| `kernel-boot-post_validation` (NOP) | `tbnz` after the TXM CodeSignature log | `cmp w8, #1 ; b.eq`: the `b.eq` is NOPed (`0xEA4C3C`) |
| `kernel-boot-cred_label_update_execve` | separate deny and success caves | `findCodeCave` reserves nothing; when both lookups return the same run, the two share one 40-byte run (`0x984D1C`) |
| `kernel-boot-vm_fault_enter_prepare` | `tbz wFlags, #3 ; mov wT, #0 ; b` | up to four frame reloads between `mov` and `b` (`0xA7A6EC`) |
| `kernel-boot-proc_security_policy` | unique `mov w1, #0x3ea ; bl` | AppleSEPKeyStore makes the same call; ambiguity is resolved to `com.apple.kernel`'s `__TEXT_EXEC` (`0xF08CC8`) |
| `kernel-cfw-proc_pidinfo` | guard pair then `movz w0, #0x16 ; sub` | one frame store between (`0xF0664C`, `0xF06654`) |
| `dyld-boot-iomfb_swapend` | — | an 18.x userland on its own kernel needs no resize, and the resized structure fails (`swap_end returned error e00002c2`, black screen). First a cloudOS ≥ 26.0 condition; since 2026-12-25 the [two sizes](kernels.md#every-swap-size-and-who-decides-2026-12-25), which are equal there |
| `kernel-exp-frida_thread_set_state_entitlement_flag`, `kernel-exp-frida_syscall_filter_off` | cloudOS ≥ 26.4 | also cloudOS 18.x (same shapes, 18.6 `0xA606E0`/`0xA608E8`; `0xA0FB18`, `0xA0FBA8`, `0x113FB54`). TPRO and the immutable-code patch have no 18.x shape and stay ≥ 26.4 |

`kernel-boot-vm_map_protect` finds no gate on 18.x, as on 26.5 and later.
`txm-exp-precheck_admission` (formerly `txm-boot-precheck_admission`, the 27.0.1 fix) and `ibec-boot-bootx_precondition`
have no 18.x site and are not needed there.
The four VirtualAudio throw patches (`speaker_route_throws`, `mute_set_throw`,
`speaker_protection_gate`, `volume_mode_precondition`) look for code iOS 18.6's
VirtualAudio does not have, and are gated on iOS 26. Audio on an 18.x guest is
not checked.

The surface-compression keys `filesystem-boot-ios18_surface_compression` writes
into a `minimal` image live on the Data volume, which `cfw install` cannot reach.
On any other preset vphoned sets them at startup on an iOS 18 guest
(`GuestCoreAnimationCompression`) and restarts backboardd once.

`cfw update-kernel` now also serves a research-board VM: it installs the
kernelcache `fw patch` (run as the user) re-mixed and re-patched into the
restore tree, instead of refusing. The restore tree had to be there still until
2026-12-23; no VM from a template had one. Now the update mixes from
`FirmwareOriginals`, where `fw patch` also keeps the guest's own kernelcache
for a watch or HomePod mix.

### 2026-10-23 — Integrating the minimal, research-board, watch and iOS 18 presets

The combined PR stack retains its declared patch sets and version gates. The
integration adds host-side confinement without changing instruction matching or
replacement bytes. Privileged `fw patch` clones only firmware inputs into a
private directory, rejects links and foreign-owned inputs, and publishes regular
files back through the pinned machine directory. Disk.img is never copied or
rewritten by this step. Guest image mounts also live below the private work tree;
guest file edits use descriptor-relative reads and atomic replacement.

External patch sets are refused before any native plugin is loaded as root.
Kernel extraction runs as the invoking user; root only links a staged private
copy. The root restore-image step ignores user seal-tool overrides and downloads
the matching tool again from an Apple HTTPS restore CDN into its private tree,
rather than executing the user-writable staged copy. This requires network access
for privileged resealing. The advanced kernel extraction tool remains a firmware
preparation/build tool, not a dependency for starting an already prepared guest.

Validation covers malicious input/guest symlinks, snapshot publication, large SSH
stderr/stdin streams, legacy fixed-address NAT reporting, patch catalog and recipe
consistency, plus full bundle/Launchpad builds. Firmware fixture tests still
require the separately held reference IPSWs; a build or synthetic test is not a
claim that every newly supported OS has been restored and booted on this host.

## Experimental iPhone 15 / iOS 17.7 desktop bring-up

See `Research/Guest/ios17_bringup.md`. The existing seputil data patch now
accepts a Capstone-decoded ADR reference as well as ADRP+ADD. The measured
21H16 input has ADR x2 at 0x10000B85C referencing the complete format literal
at 0x10001D3B3; no UUID or instruction replacement is hardcoded. The existing
SwapEnd patch resolves size 0x508 and emits the cloudOS 26.1 size 0x560.
Existing thread-guard and paravirtual-user-client gates include 17. The iOS 18
BSD-only skywalk boot argument also covers 17. New opt-in declaration
`system-springboard-exp-ios17_desktop` installs a SpringBoard-only, iOS-17-only
library. It skips synchronous initial widget discovery and unavailable
AVFlashlight construction; no shared-cache code is modified for these hooks.
Selection restores SpringBoard and removes the library on opt-out; a restart
restores native methods.
No native iOS 17 kernel, Metal driver, camera or networking support is claimed.

The SE 3 and iPhone 15 17.7 guests use the cloudOS 18.6 GPU driver with the
existing `system-systemhook-cfw-ios18_gpu_transport` selection. The driver
weak-loads SystemHook before Metal registers the device. SystemHook translates
the 17.7 single-buffer submission and 40-byte kernel completion entries for
the 32-byte IOGPU reader. See the iOS 17.7 GPU rendering section of
`Research/Guest/ios17_bringup.md` for the runtime checks and remaining limits.

`system-wallpaper-cfw-ios17_image_assets` addresses the stock iOS 17
wallpaper's HEIC decode failure. It creates PNG copies of the images referenced
by wallpaper `7565` and updates their CAML references on a private disk clone.
The patch backs up the original CAML documents and restores them on deselection.
