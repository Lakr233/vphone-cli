[Patch comparison](../0_binary_patch_comparison.md)

# Apple Watch

## The audio budget patch on any watchOS (2026-12-25)

The MediaExperience budget patch was made for watchOS 26.4 and skipped, with one line
in the log, on every other release, so music on a 27.x watch found no budget. The
release is not looked at any more. `CMSMDeviceState_UpdateDeviceClass` still compares
the product type with the same two virtual products, in the same order; the compiler
lays the code out in another way since 27.2:

| watchOS | First comparison | The flag store | Change |
| --- | --- | --- | --- |
| 26.4 | `b.ne` over the block that stores it | In the block | `b.ne` → `nop` |
| 27.2, 27.3.1 | `b.eq` to that block | In an outlined function the block calls | `b.eq` → `b`, same target |

The finder reads the flag's address from `CMSMDeviceState_IsAVirtualDevice` and accepts
a block only if it stores 1 there. Both comparisons and both budget consumers have to be
there; anything else is a miss.

## Frame size on watchOS 27.3 and later (2026-12-25)

watchOS 27.3.1 (`24S320`) submits each frame in `0x830` bytes. The kernel of a
watch machine on cloudOS 27.2 takes its kexts from watchOS 27.2 (`24S116`) and
accepts `0x6e0` only, so it refuses every frame. That follows from the two sizes;
the picture of such a guest has not been compared yet.
`fw patch` converts the frame in the restore image now
(`filesystem-boot-iomfb_swapend`, in `watchos` and `minimal`). watchOS 26.4 on cloudOS
26.4 and 27.2 on 27.2 have equal sizes and stay as they are. See
[Every swap size, and who decides](kernels.md#every-swap-size-and-who-decides-2026-12-25).

## Watch audio budget runtime check (2026-10-31)

A fresh Watch7,18 VM on
26.4 (23T240): native Resonate text-message
alert completed with `BudgetNotAvailable = 0`; explicit Playback-category
AVAudioPlayer prepared, started and advanced on Speaker/PuffinOutput. HAL I/O
ran on both paths. Untruncated live audiomxd captures show PID 110 throughout
and none of the previous budget failures. The owner confirmed audible
output. See [budget runtime check](../Guest/watch_audio.md#mediaexperience-budget-fresh-restore-runtime-check-2026-10-31).

## Watch audio budget patch (2026-10-31)

The `filesystem-exp-watch_audio`
payload includes a MediaExperience budget patch: `patchWatchAudioBudget`
NOPs the `CMSMDeviceState_UpdateDeviceClass` token-mismatch branch in the arm64e
cache so a watch VM takes MediaExperience's virtual-device budget exit,
reported as the
`filesystem-exp-watch_audio.budget_device_class` sub-record. Covered by an
always-on synthetic discovery test plus fixture-gated real-image tests; its
runtime effect on Playback media is confirmed on a 26.4 restore (host
audibility confirmed; see the budget runtime check above). See [watch audio](../Guest/watch_audio.md).

## Watch audio validated on a fresh restore (2026-10-31)

A new VM restored
from the latest bundle with the shipped `watchos` payload produces audible
system sounds (the charging chime and ringtones). A paired control restore
with `filesystem-exp-watch_audio` blocked produced no audio: the live HAL
directory had no virtio sound plugin, AVAudioSession reported no output routes
and zero rate/channels, and AVAudioPlayer of the built-in NanoRingtone3.caf
failed to prepare or play. Together these attribute the speaker route to the
payload. Playback-category media (music, text and notification tones) still
depends on the MediaExperience power-budget fix. No code change.
See [watch audio](../Guest/watch_audio.md).

## Watch preset audio (2026-10-30)

The standard `watchos` preset now includes
the validated watch audio payload, owned by the single `filesystem-exp-watch_audio`
declaration. The separate experimental speaker preset has been removed. Local-speaker
Playback sessions still fail MediaExperience's power budget, which this does not
address. Existing guests need a restore; other presets and the remaining broad
audio patches are unchanged. See [watch audio](../Guest/watch_audio.md).

## Watch speaker audio (2026-10-28)

`filesystem-exp-watch_audio`, selected
only by `watchos`, installs the watchOS-retargeted virtio sound HAL plugin
before the system image is sealed; native product 4017 for Watch7,18 selects
the existing HALSPP tunings and PuffinOutput publishes the speaker port. The
installer also rewrites the eight `speaker_*` chainTypes from `clhs` to `dflt`
in `Library/Audio/Tunings/AID*/VAD/graph_configurations_halspp.plist` through
the confined file-edit path, retaining all graphs, AU tunings, volume commands
and microphone entries. Native product selection and the graph rewrite alone
were not enough (the generic playback handler still declined the route), so
the payload also applies three playback-only VirtualAudio bypasses:
`patchSpeakerProtectionGate(handler: .playback)`, `patchVolumeModePrecondition`,
and the fault-logged inactive-protection terminating call, each matched by
source/log/mask or walker/epilogue control-flow anchors and each one four
bytes. Mute, play-and-record, the other walker exceptions, raw tunings and
microphone patches stay disabled. Verified on WatchAudioGraphTest: live
executable text differs from stock only in the three intended instructions
(twelve bytes total) and graph data only in the eight speaker chainTypes.
Ringtone playback selects Speaker / PuffinOutput, starts HAL I/O, survives
repeated stop/start, and keeps audiomxd at PID 110; the owner confirmed
audible output after unmuting the Mac. Local-speaker Playback sessions still
fail MediaExperience's power budget, which this does not address, and other
session categories and long-duration playback are not covered. All 103 focused
tests and full bundle build/admission passed. See
[watch audio](../Guest/watch_audio.md).

## Apple Watch guests (2026-10-20)

A Watch7,18 (Apple Watch Series 11, N227b) IPSW restores as a guest of its own
family (`VPhoneGuestDevice.watch7_18`, 416x496 at 330 ppi, scale 2). No
cloudOS ships a kernel for a watch VM, and the vphone600 kexts are iOS builds,
so the watch boots the 26.4 research board kernel (23E244) rebuilt with the
watchOS kexts of its own IPSW. It takes the `watchos` preset: `minimal` with the
watch board's device tree in place of the iPhone17,3 identity, and activation
stock (`filesystem-boot-mobileactivationd_should_hactivate` is off; pairing
needs it).

### The watch kernelcache

`kernel-boot-vresearch101_kext_mix` with the recipe `watch_26.4_23T240`. A
recipe now names the guest family it is for (`guest`) and its kext sources in
order (`sources`); each kext comes from the first source that has it, the KPI
bundles (System.kext) always from the base, so the base kernel resolves them.
The watch kernelcache is read from the IPSW named in the donor's manifest, only
that one file, so the recipe serves other builds of the guest too. (Until 3.4.5
it was read from the guest's own restore tree, and only the build the recipe was
made for could be linked.)

| Source | Kexts |
| --- | --- |
| `watch7c_26.4_23T240`: `kernelcache.release.watch7c` of the Watch7,18 IPSW | 105: the watchOS families and drivers a vphone600 target built with `OSPRODUCT=WatchOS` takes, per the KDK's KernelCacheBuilder makefiles |
| base: 23E244 `kernelcache.release.vresearch101` | 11: ARMGIC, PVPanic, ParavirtGPU, VPIOP, VirtIO, VirtualPlatform, usb.cdc, ParavirtIOSurface, VirtIOStorage, and AppleUSBXHCI/XHCIPCI for the VM's USB touch screen; plus the 7 KPI bundles |
| `vphone600_26.4_23E5207q` | 6: VideoToolboxParavirtualization, AvpFairPlayDriver, driverkit.serial, usb.cdc.acm, usb.serial, VirtIONeuralEngineDevice |

The 23E244 kernel was chosen because its KPI symbol sets, C++ class sizes and
syscall, Mach trap and MIG tables equal the watch kernel's. Both maps are the
research results: the watch kernelcache symbolicated with BinDiff against the
23E5207i KDK, and the 23E244 map of the iPhone recipe with about 2,400 fixes the
watch kexts' imports need (70 kernel-import binds resolved by three-way
alignment against the macOS 26.5.1 vmapple kernel, every `__ZTV`/MetaClass
label from `ipsw kernel cpp`, and IOSurface getters labelled 0x14 before their
entry, which failed PAC on `retab`). On 2026-10-20 the staged volume's kernel
and all 124 kext executables were byte-identical to the research mix that
booted to Setup with working touch.

#### watchOS 27.2

`watch_27.2_24S116` links the watchOS kexts of the Watch7,18 27.2 (24S116)
IPSW against the cloudOS 27.2 (24B115) kernel of the iPhone recipe
`27.2_24B119`. 24S116's kernel (xnu-13432.44.3) is the 27.2 build closest to
the base's (42.3); 24S118 is 44.4. Both kernels have the same KPI symbol sets
and C++ kernel class sizes, every watch family class a VM or donor kext
subclasses has the size it has in the base, and both caches were built by
KernelManagement 514.40.8, so the kmutil of the iPhone recipe links it.

The catalog pairs every later watchOS 27 with the same cloudOS and recipe. The
kernelcache the guest boots is then the one watchOS 27.2 (24S116) boots, with the
later release's userland on it.

| Source | Kexts |
| --- | --- |
| `watch7c_27.2_24S116` | 113 (106 + 7 KPI): 26.4's watchOS set without `hfs.kext` (gone in watchOS 27), plus `security.Image4` (APFS) and `EXBrightCalibrationConsumer` (light sensor) by OSBundleLibraries |
| base: 24B112 `kernelcache.release.vresearch101` | 11, as for 26.4 |
| `vphone600_26.4_23E5207q` | 6, as for 26.4 |

The watch map is BinDiff against the 23E5207i KDK; the base map is the
iPhone recipe's with the fixes the watch kexts' imports need (226 watch and
148 base kernel fixes, about 6,400 family and class labels). Each watch-kext
kernel import is checked three ways: the watch-to-base alignment, the macOS
27.2 vmapple names reached from each side, and the branch targets of both
functions. The last check is needed because an alignment anchored on a wrong
label agrees with it. The watch's `_ifnet_reference` sits on the entry of
`ifnet_release`, and the alignment passed it. Placeholder names (`fN`) also
collide across builds: the watch's ENODEV stub carried the name the base
gives ENXIO, and IOUSBHostFamily's indices are 2 apart. Every family import
of the base and donor kexts is checked again by code against the watch build.
Constructor twins are told apart by the vtable they store, destructor twins
by their tail call. The research notes are in
`data/27.2 watchOS/mix/README.md`. Offline (2026-11-23), kmutil 514.40.8 linked
all 130 bundles from the mix extraction (0 unresolved of 35,520 imports), and
`KernelCollectionStubCalls` made every stub call direct and resealed
corecrypto. The kernel patch finders miss `apfs_seal_broken` in the watch's
APFS. The `watchos` preset applies no kernel patch.

From Launchpad's CLI (2026-11-24), the `watchos` preset linked the mix,
restored, installed the CFW and booted to a vphoned ping. watchOS 27.2 ships
the watch speaker graph as `graph_configurations.plist` instead of
`graph_configurations_halspp.plist` (see `Research/Guest/watch_audio.md`).

### Device tree

The installed tree presents N227b through the board copy iPad and Apple TV
guests use (`devicetree-cfw-ipad_*`). A watch needs two more:

| Patch | Change |
| --- | --- |
| `devicetree-cfw-watch_presentation` | `/product` `artwork-display-gamut`, `artwork-dynamic-displaymode` and `framebuffer-identifier` from N227b; the `vphone600-gestalt-variants/d47vm2025vre-variant` tags MobileGestalt reads in place of syscfg on the VM (`tag-ards`, `-arsf`, `-codf`, `-tprt`, `-crid`, `-dcrd`, `-fbid`, `-prde` from the matching N227b properties, `-isnl` and `-waco` 0). With the D47's values the watch UI finds no screen class ("unsupported screen class, no apple logo found") and stays black. |
| `devicetree-cfw-watch_driverkit` | `/product/supports-driverkit = 1`. The VM's touch screen is a USB device behind XHCI whose HID driver is the dext `com.apple.AppleUserHIDDrivers`; launchd starts driverkitd only on a tree that says so, and N227b's does not (a watch has no USB touch screen). |

### Restore image

A watchOS image has no cryptexes: its dyld caches (arm64_32 and arm64e) are in
the OS image. For a watch `filesystem-boot-cryptex_merge` skips the cryptex
copies and dyld symlinks and only reseals the image with the guest payload.
`filesystem-boot-gpu_driver` marks the iOS driver and its compiler plugin
watchOS (`MachOBuildPlatform.watchOS`, re-signed, bundle resealed), as the
tvOS installer does; all its imports are in the watchOS 26.4 arm64e cache.
`filesystem-exp-launchd_cache_loader_unsecure_cache_gate` thins the universal
binary to its arm64e slice first (`MachOFatSlice`). vphoned is the arm64 daemon
marked watchOS (`vphoned-watchos`); its HID presses reach the crown as Home
(consumer 0x40). The side button is consumer Help (0x0C/0x95), not Power:
N227b's `/buttons` node names two buttons, `help` and `menu`, and Carousel's
`-[CSLHIDEventStreamWriter _eventForUsagePage:usage:down:]` maps 0x0C/0x40 to
the crown, 0x0C/0x95 to the side button (to the Action button only when
`shouldSimulateSting`) and vendor 0xFF01/0x200 to the Action button, which a
Series 11 lacks. `-[CSLUIHIDHandler init]` reads consumer Power (0x30) as the
separate `power` mask, which only sleeps or wakes the display. The VM window's
Device › Side Button (watch guests only) and the host automation key `side`
send 0x95; on 2026-10-20 it woke the `pair-watch` guest and opened Control
Center from the watch face, where 0x30 turned the display off.

vphoned links Vision (IcliKit's OCR) weakly: watchOS ships no Vision, and dyld
refused the daemon. Every other library it links strongly, and every symbol it
imports from them, is in the watchOS 26.4 arm64e cache; `ui.ocr` and
`ui.describe` report that the guest has no text recognition.

Checked on 2026-10-20: `vm create --device Watch7,18` with the Watch7,18 26.4
(23T240) IPSW and cloudOS 26.4 (23E244) links the mix, restores, boots, and
vphoned answers the first-boot ping.

### Pairing with a phone

See `Research/Guest/watch_pairing.md`. The watch preset now patches activation
(`filesystem-boot-mobileactivationd_should_hactivate`, on the arm64e slice of
the universal binary), and three patches are new:

| Patch | Target | Change |
| --- | --- | --- |
| `devicetree-cfw-watch_companion` | an iPhone guest's tree | `/product/watch-companion = 1`, added where the board copy removed a placeholder. vphone600's `syscfg/waco` has no syscfg value on a VM, so iBoot drops it and the phone pairs with no watch. |
| `system-bluetoothd-cfw-btvc_le_connection` | `/System/Library/FeatureFlags/Domain/BluetoothFeatures.plist`, `cfw install` / `cfw update-environment`, guest OS 26+ | `EnableBTVCLeConnection.Enabled = true`: bluetoothd's virtual LE controller may connect. Reverted from the `.bak` when turned off; enabled for iPhone, Apple TV HD, Apple TV 4K and HomePod guests. |
| `filesystem-exp-btvc_le_connection` | the same file in the restore image (`minimal`, `watchos`) | The same flag, written before the seal. |

On 2026-10-26 the Apple TV and HomePod presets also enable the guest BTVC
patch, and their installer admission includes it for both plain-arm64 and
arm64e userlands. The existing OS 26+ applicability and opt-out restoration
remain in place. HomePod mini 27.0 (24J361) and tvOS 27.2 (24K120) ship the
BTVC Bonjour, advertisement and LE connection implementation; the HomePod
connection manager still queries `EnableBTVCLeConnection`. Their original
feature plists omit the entry, which the existing plist patcher can add.
This enables transport testing; HomePod onboarding, Apple TV companion setup
and Home/AirPlay pairing have not been validated. Existing machines need the
updated Core Bundle and `cfw update-environment` while stopped, then a boot.
