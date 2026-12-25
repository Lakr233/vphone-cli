[Patch comparison](../0_binary_patch_comparison.md)

# HomePod mini

## HomePod local app installation (2026-10-23)

`system-installd-exp-homepod_adhoc` is selected only by `homepod-mini` on
HomePod 27. It loads a dedicated TVOS arm64e build of the existing MIS
signature-option and MobileInstallation ad-hoc adapters into installd via
`/hm`. Native MIS still validates the signature and produces its metadata;
the verifier's `allowAdhocSigning` switch accepts the missing certificate.
No embedded-profile bypass, device identity, profile scope or spawn hooks
are compiled into this library. Opt-out restores installd's original backup
before removing the alias and library. HomePod lacks misagent, so the test
app uses the research tvOS SDK and a local signature with no profile.
See `Research/Guest/xcode_install_signature_gate.md` for validation.
TempPod passes real Xcode installation, headless execution, source breakpoint,
stepping, variable inspection and Objective-C expression evaluation. Live
opt-out restores installd and launchd byte-identically to their original
backups and removes the owned aliases/marker/libraries; the default preset
has been restored. Full bundle admission, 77 selected Swift tests and the
persona ABI/policy harness pass.

## HomePod Xcode installation persona (2026-10-23)

The existing `system-installcoordination_proxy-cfw-persona_lookup` now has a
HomePod 27 deployment, selected by `homepod-mini`. TempPod reproduced the
iPhone's Protobox denial of the installation proxy's UserManager lookup.
HomePod loads a dedicated TVOS arm64e `libvphoneinstallpersona.dylib` in
launchd via the short `/vp` alias. It reuses the existing root-owned marker,
exact service/path/signing-identity and kernel-validated audit-token checks.
Other sandbox calls retain their arguments and native result. No spawn,
jetsam or iPhone environment hooks are included. Opt-out restores launchd
from its original backup before removing the marker, alias and library.
Xcode installation, process launch and LLDB stack inspection pass; see
`Research/Guest/ios27_xcode_persona_lookup.md`.

## HomePod cryptex DDI staging (2026-10-23)

`system-cryptexd-exp-homepod_staging` is a selectable HomePod 27 guest patch,
enabled by `homepod-mini` and, since 2026-12-23, `tvos-4k` and `visionos`; the
iOS and Apple TV HD presets exclude it. It
injects the TVOS arm64e `libvphonecryptexstaging.dylib` into cryptexd through
a load command, preserving the daemon's entitlements and an original `.bak`.
Deselecting restores the daemon before removing the library. Only failed
`F_SETPROTECTIONCLASS` calls returning `EPERM` become `ENOTSUP`, the daemon's
existing unsupported-filesystem fallback. Other fcntl calls tail-forward
their complete ABI arguments. Apple ticket/signature/trust-cache/graft checks
remain on the native path. DDI persistence and nonce persistence use Apple's
until-reboot mode. The research SEP's digest-storage failure is tolerated only
for error 104 in the cryptex POSIX domain and an info plist naming Apple's DDI,
`/System/Developer`, and DeveloperModeRequired true; the preceding native
signature lock is unchanged. This does not enable the broad iPhone environment or its
display hooks. Validation and deployment results are recorded in
`Research/Guest/developer_disk_images.md`.
TempPod confirmed the staging errno, then exposed an authenticated APFS
`clas` mismatch (tvOS ticket `0xf4`, research kernel `0xf2`). The independent
`preboot-homepod-exp-cryptex_class` repair sets or adds only the concrete uint32
`/product/cryptex1-product-class` to `0xf4`, which the kernel's native Image4
runtime reads. It preserves equality verification and global product-id;
Preboot backup composition makes it reversible. No kernel instruction is
patched. Reveal/validation procedure is in the same research document.
TempPod now reports `connected` with a compatible, usable 27B48 tvOS cryptex
DDI. Device/process/app/file queries and Xcode Device Hub DDI readiness pass.
HomePod has no display, so Device Hub live preview is unsupported as expected;
Xcode app installation, launch and LLDB stack inspection now pass. The
initial UIKit template asserts when it requests a display-backed window
scene; application UI support is separate from DDI readiness.
Live opt-out restores cryptexd and the whole personalized DeviceTree to their
pre-patch bytes, removing the injected library. Full bundle admission, 76
selected Swift tests, and the scoped native adapter harness pass.
Apple TV 4K (2026-12-23): the same two patches, unchanged, apply to arm64e
Apple TV guests. The class repair also accepts the `AppleTV14,1` and
`AppleTV18,1` trees; the Apple TV HD's plain-arm64 cryptexd cannot load the
library, so it stays excluded. AppleTV14,1 27.0 over cloudOS 27.2 mounts the
27C47 tvOS cryptex DDI; with both off it fails with `mount [hdi]` again.
Vision Pro (2026-12-23): the class repair writes the visionOS value `0xf5` to
the `RealityDevice14,1` tree, and the install marks the tvOS-built library
visionOS and signs it again. RealityDevice14,1 27.2.1 over cloudOS 27.2 mounts
the 27C47 visionOS cryptex DDI; with both off `mount [hdi]` returns.

## HomePod integration with upstream main (2026-10-23)

Merged upstream `d14231a4` into the HomePod branch, retaining upstream's
2.12 compatibility contract, Apple Watch, research-board and sealed restore
image workflows alongside HomePod's donor inference, OTA userland and audio
routing. The `homepod-mini` shipped preset now names the research-board set
and blocks the new manual Frida relaxations and iOS Bluetooth-controller
patch, matching its built-in definition. HomePod's original global product
token, 48 kHz audio-only routing and Sound Glow policies are unchanged.
Validation: full VPhone bundle (including admission checks) and Launchpad
builds passed; 683 CoreKit, 170 selected patch/pipeline and 105 archive tests
passed. The CoreKit throughput threshold needed one isolated retry after
failing during the full parallel run. Two research-board firmware comparison
tests skipped without their optional fixtures. HomePod display, setup,
welcome, Siri and Sound Glow native harnesses and Launchpad machine/cache,
compatibility, template and control harnesses passed. No bundle was installed
and no live VM behavior was retested for this merge.

## HomePod 27.2 OTA and native Sound Glow (2026-10-23, live verified)

The 27.0 donor lacks the artwork/color extraction and native media animation
cases introduced in 27.2. `system-homepod-exp-ota_userland` stages the full
Apple HomePod mini OTA over the same device's 27.0 IPSW, retaining its restore
identity and cloudOS boot chain, as the Apple TV OTA pairing does.
`system-homepod-exp-sound_glow` injects the existing guest adapter into
NowPlayingCap and generates `/usr/share/vphone/HomePodSoundGlow.plist`.
Its narrow native `AccessorySettingProvider.mediaUI` getter selects value 1;
Apple's artwork service, color extractor and CAPAnimationEffect.media remain
responsible for rendering. Opt-out restores the original app and removes the
policy. Both declarations are HomePod-only, require 27.2 or later, and are
selected by default only by `homepod-mini`. A native HomePod IPSW, whose
restore tree records no OTA, leaves the replacement out. Original product identity and
existing audio/Siri behavior are retained. Local validation and native
evidence are recorded in [Sound Glow](../Firmware/homepod_sound_glow.md).
Live 27.2 boot and clear Music/AirPlay audio are verified. Initial playback
exposed an unresolved own-device endpoint in the native artwork request.
A scoped request adapter selects MediaRemote's local destination only for
that own-device UID; native request/response and artwork processing remain
intact. Remote requests and opt-out pass through. The routing correction,
artwork processing succeed live in 24K120. Purple and yellow album artwork
produce distinct native animated colors; pause fades to idle and resume works.
A follow-up to the existing Siri speech patch uses a mixable, ducking auxiliary
session with notify-on-deactivation after the live interruption test made
Music abandon the receiver. The owner confirmed full speech while Music stayed
on HomePod; native frames handed off to Siri and returned to colored music.
Successful installation now records the actual mounted HomePod SystemVersion
after disk commit, preserving cloudOS and variant. Preparing an OTA alone does
not promote the host label; full-install command/creator variant recording
retains HomePod identity. Restore-info tests cover this merge.
Opt-out removes the policy and injected load command and restores white native
playback. Re-enable plus cold boot restores audible music and colored native
animation, confirmed by the owner and changing valid RGB reports. Final live
bundle: `2.11.0-local.8e60e757`; original 27.0 VM and default bundle preserved.

## HomePod setup completion on 26.5 (2026-10-26)

The gate of
`system-homepod-exp-setup_bypass` is now 26.5 or later (`.atLeast(26, 5)`
instead of `.major(27)`); the helper is unchanged. Under `homepod-mini` on the
26.5 kernelcache mix (`homepod-std`, HomePod Software 26.5, 23L471), an
environment update reported the patch "on in the current selection, newer
than this VM's patch plan" and staged the marker. On the next boot the helper
journalled both keys as absent, found all four SetupAssistant exports, and
reported `NeedsSetup=false`, `CompletedInitialRun=true`, `Succeeded=true`
with a fresh `lastPrepareLaunchSentinel`; HPSetup ended. Setting the two keys
with vphoned's `setup.skip` alone, as before, skips that sentinel, so
SoundBoard never runs its setup-gated initialization. No new instruction patch.

## HomePod AirPlay on a VM (2026-10-27)

New `system-homepod-exp-airplay_vm`
is HomePod-only, restricted to 26.5, and selected only by `homepod-mini`. It
installs the System marker `/usr/share/vphone/HomePodAirPlay.plist`; the
existing setup helper then sets AirPlay's own VM override,
`useWiFiAndAWDLOnVirtualMachine = 1` in mobile's `com.apple.airplay`,
through CFPreferences. Without it `APSIsVirtualMachine()` is true and
airplayd forces discovery mode none ("customer VM build"), so the HomePod has
no local endpoint and a Mac's Music fails with -15016. The helper journals the
original value the same way as the setup keys (absent included) and, only when
the value changed, sends SIGTERM to mobile's exact `airplayd`, `tvairplayd`
and `mediaremoted` so they reread it. Opt-out restores the journal at the next
boot. Live on `homepod-std` with bundle `2.13.5-local.47579029` after removing
the manually written pref: the status reported `Changed=true`, `Restarted=3`,
the journal recorded the key as absent, and the Mac's Music played to the
HomePod (selected, active, playing). Playback also needs the gPTP recipe
change in the HomePod kernelcache section. No new instruction patch. See
[Guest/homepod_airplay.md](../Guest/homepod_airplay.md).

## HomePod mini (2026-10-22)

`AudioAccessory5,1` / B520 uses its own
HomePod Software 27.0 (24J361) monolithic arm64e TVOS IPSW with the cloudOS
26.4 boot chain. The dedicated `homepod-mini` preset retains 27 compatibility
and vphoned, blocks the Apple TV OTA swap, HD TPRO workaround and iPhone
GPU/audio/environment hooks. New `devicetree-cfw-homepod_product` copies
concrete `horseman`, `siri-hub` and app architecture capabilities from B520's
donor tree only into its installed identity. No new kernel instruction patch.
See [HomePod mini support](../Firmware/homepod_mini_support.md) for evidence,
validation status and limitations.

## HomePod mini on the research board (2026-10-26)

HomePod Software 26.5 (23L471, AudioAccessory5,1) on cloudOS 26.5 (23F75), which
has no vphone600 components: the 26.5 research board kernel (`26.5_23F77`)
rebuilt with the HomePod's own kexts, as the watch is. `homepod-mini` keeps its
kernel and TXM patches and links this kernelcache. The firmware catalog
pairs HomePod Software 26.5 with this cloudOS, so Launchpad offers it; 27.x
keeps cloudOS 26.4.

### The HomePod kernelcache

`kernel-boot-vresearch101_kext_mix` with the recipe `homepod_26.5_23L471`
(`guest: homePod`; `KernelCacheRecipes.ownRecipeGuests` now names it, so a
HomePod no longer falls back to the iPhone recipe of the same kernel).

| Source | Kexts |
| --- | --- |
| `b520_26.5_23L471`: `kernelcache.release.b520` of the HomePod IPSW, from the guest restore tree | 91: the kexts of the vresearch101 target built with `OSPRODUCT=AppleTVOS` (`b520.mk` includes `sub.AppleTV.mk`; the method reproduces 179 of the 180 shipped b520 bundles, the miss being AppleUSBHostDeviceSupport as on the watch) |
| base: 23F75 `kernelcache.release.vresearch101` | 26: the kernel and its 7 KPI bundles, the virtual platform kexts (ARMGIC, PVPanic, ParavirtGPU, VPIOP, VirtIO, VirtualPlatform, ParavirtIOSurface, VirtIOStorage, the XHCI stack, M68Buttons, CallbackPowerSource, TypeCPhy, usb.cdc), and AMFI, corecrypto and AppleImage4 |
| `vphone600_26.4_23E5207q` | 6: VideoToolboxParavirtualization, AvpFairPlayDriver, driverkit.serial, usb.cdc.acm, usb.serial, VirtIONeuralEngineDevice |

AMFI, corecrypto and AppleImage4 are pinned to the base with the new recipe key
`kextOverrides`: b520 ships them too, but the T8006 kernel has a PPL
(`__PPLTEXT`, `__PPLDATA`) and their HomePod builds call into it; the
VRESEARCH1 kernel is SPTM/TXM (`__DATA_SPTM`) and has none. The seven KPI
symbol sets of the two kernels (xnu-12377.123.3 and .122.4) are identical.

gPTP (2026-10-27): `kextOverrides` also takes `IOTimeSyncFamily` from the base
and `IOgPTPPlugin` from `vphone600_26.4_23E5207q`, the pair of the iPhone 26.5
mix (now 89 kexts from b520, 7 from vphone600). The b520 plugin's
`IOTimeSyncgPTPManager` requires the PMU temperature sensor `PMU tdev1` and
fails to start on a VM, which left `audioclocksyncd` waiting and AirPlay 2's
PTP clock (`CM8021ASClockCreate`) hung. With Apple's VM build the manager
starts and the HomePod plays AirPlay 2 from the Mac. The vphone600 family
does not link against the 26.5 kernel (it imports an `IOPlatformExpert`
private function the base lacks). No instruction patch. See
[HomePod AirPlay](../Guest/homepod_airplay.md).

Both maps are research results: the b520 kernelcache symbolicated with BinDiff
against the 23E5207i KDK, and the 26.5 recipe map with additions. The fixes
(`HomePod/mix` in the research workspace, rebuilt by its `pipeline.sh`):

- Kernel imports of the HomePod kexts, through the kernel alignment: 54 fixed,
  15 kept after disassembly. One-instruction stubs (`mov w0,#k; ret`) lie
  8 bytes apart in both kernels, so names drift there and identical-code folding
  gives one stub many names: a `_kc.` placeholder binds to a byte-identical
  base stub; a real name stays a name bind (checked against Apple's names in
  macOS 25F80: `_t6000dart_vo_tte` and `_pmap_has_iofilter_protected_write`
  sit on the wrong base stub, the config-specific `_ml_page_protection_type`,
  `_secure_channel_shared_page` and `_ecc_log_memory_error_ce` stay the base's).
  The base map has `_ml_set_reset_time` inside `_ml_get_conttime_offset`, as
  23E244 had; the import binds to the `ret` the base PMGR calls.
- Family names the base VM kexts import from b520 builds: PAC-diversity vtable
  slots (`IOMobileFramebufferLegacy` slot 344 and
  `IOGPUEventMachine::incrementStampNoRelease`, as on the watch;
  `IOUSBHostPipe` slot 32), `kext_xfer_names`, and eleven IOSurface getters
  whose b520 labels sat 0x14 (two 0x2c) before their entry, on the previous
  function's `retab`, which fails PAC on return.
- Class data labels of both maps from `ipsw kernel cpp`; none of the 40 the
  donor kexts import moves.

Checked on 2026-10-26: bindcheck reports no unresolved bind for the HomePod,
base VM and donor kexts; the entry checks find no bind after a prologue (110
family, 1052 kernel, 2 donor family binds); `vphone-cli`'s native staging of
the recipe is byte-identical to the research mix (the kernel and all 119 kext
executables). Relinking the HomePod's own extraction reproduces the shipped
b520 kernelcache: the same size, and apart from the prelink `InfoPlistDigest`
entries only two words of the shared `__LINKEDIT` differ, as on the watch.

Checked on 2026-10-26 and 2026-10-27: `homepod-std` (Launchpad `vm create` with
the HomePod 26.5 IPSW, cloudOS 26.5 23F75 and `--preset homepod-mini`; `fw
kernelcache` staged as the user and linked as root) restores, boots, takes
`cfw install` and answers vphoned as `AudioAccessory5,1`, iOS 26.5. Its plan
holds `kernel-boot-vresearch101_kext_mix` beside `homepod-mini`'s kernel patches.
