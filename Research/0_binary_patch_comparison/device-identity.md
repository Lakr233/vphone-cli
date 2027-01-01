[Patch comparison](../0_binary_patch_comparison.md)

# Device identity

## Direct-boot device-tree template resolution (2026-12-31)

**Symptom.** Settings → General → About (`Model Number`) on direct-booted 3.x
guests displayed `syscfg/Mod#/0x20,zeroes/0x20syscfg/Regn/0x20,zeroes/0x20`.
`libMobileGestalt` also cached poisoned answers in
`com.apple.MobileGestalt.plist` (`CacheExtra`): `RegionCode = "syscfg"`
(splitting `RegionInfo` before `'/'`), `RegulatoryModelNumber = "syscfg/RMd#/0x20"`,
`SoftwareBundleVersion = "syscfg/SBVr/0x10,zeroes/0x10"`, and
`yK+xavymRGZ3xWc1tb8XDg = "syscfg/Regn/0x20,zeroes/0x20"`.

**Cause.** Apple flattened DeviceTrees mark template properties with bit 31
(`0x80000000`) in the 32-bit length/flags word (`length = plen & 0x0fffffff`).
Under direct boot (`vphone_hv_boot_load_direct_fw`), `vphone_dt_sanitize_templates`
previously only renamed 12-byte template properties (`name[0] = '_'`) and cleared
bit 31 on serialization, leaving every template whose length was not 12 bytes
(`model-number`, `region-info`, `regulatory-model-number`, `mlb-serial-number`,
`config-number`, `/chosen/software-bundle-version`, `/chosen/software-behavior`,
`mac-address-*`, `local-mac-address`) as raw template DSL ASCII text in
`IODeviceTree`.

**Reveal procedure (`iBEC.vresearch101.RELEASE.im4p`, 24C101).** String
cross-references to `"synth_syscfg"` (`0x0b7c74`), `"syscfg/"` (`0x0b7f31`),
`"syscfg-mismatch/"` (`0x0b7f39`), `"macaddr/"` (`0x0b7f4a`), `"zeroes/"`
(`0x0b7f53`), `"string/"` (`0x0b7f5b`), and `"hex/"` (`0x0b7f63`) establish
iBoot's behavior:

1. `0x1cfc0..0x1d268` constructs `synth_syscfg` from the platform configuration
   page (`vphone_hv_g_sv_buf`, already populated by
   `vphone_hv_populate_platform_cfg` at the start of
   `vphone_hv_boot_load_direct_fw`): 32-byte strings at `+0x500` (`SrNm`),
   `+0x520` (`Regn`, `"LL/A"`), and `+0x540` (`Mod#`, `"VPHONE01"`), plus
   6-byte MAC addresses at `+0x040/+0x048/+0x050/+0x058` (`EMac`, `EMc2`,
   `WMac`, `BMac`) when the 8-byte slot is non-zero.
2. `0x4a40c..0x4a8ac` and `0x4c3b8..0x4c658` evaluate each template property's
   comma-separated clauses left-to-right (`syscfg/<4CC>[/<len>]`,
   `syscfg-mismatch/<4CC>[/<len>]`, `macaddr/<var>`, `zeroes/<len>`,
   `string/<len>/<lit>`, `hex/<hex>[/<len>]`), clearing the template bit on the
   first match and **removing** the property from the node (`nprops--`) when no
   clause matches.

**Host and guest fix.** This is an iBoot handoff correction in `vphone-hv`, with
no firmware binary patch or preset change:

- `vphone_dt_resolve_templates` (`VPhoneHypervisor/vphone_hv_fw.c`, called from
  `vphone_hv_boot_load_direct_fw` with `vphone_hv_g_sv_buf`) implements the
  6-operator template evaluator and removes unresolved template properties
  instead of renaming 12-byte templates to `'_'`. `/device-tree/model-number`
  resolves to 32-byte zero-padded `"VPHONE01"`, `/device-tree/region-info` to
  32-byte zero-padded `"LL/A"` (`Model Number` = `VPHONE01LL/A`, `RegionCode` =
  `"LL"`), `/device-tree/regulatory-model-number` is removed (`nil`), and
  zeroes-fallback properties (`config-number`, `mlb-serial-number`,
  `software-bundle-version`, `software-behavior`, `local-mac-address`) evaluate
  to zero bytes. Covered by `VPhoneHypervisor/Tests/DeviceTreeTemplateTests.c`
  (`make -C VPhoneHypervisor test-dt-templates`).
- To self-heal existing guests that already cached leaked template strings on
  their Data volume, `GuestMobileGestaltCache.dropIfStaleOnStartup`
  (`VPhoneDaemon/Daemon/GuestMobileGestaltCache.swift`) drops
  `com.apple.MobileGestalt.plist` once when `CacheExtra` still holds a template
  string (`GuestMobileGestaltAnswers.hasUnresolvedDeviceTreeTemplate`) and none
  of the four template-backed properties in live `IODeviceTree`
  (`region-info`, `model-number`, `regulatory-model-number`, and
  `/chosen/software-bundle-version`) start with `"syscfg/"`
  (`vp_device_tree_property_has_prefix`).

**Validation (2026-12-31, Apple M5 Pro Mac17,9, macOS 27.3.1 26C91).**
Tested on an existing `iPad16,1` guest (`ipad-mini`, iPadOS 27.3.1 `24C101` on
cloudOS 27.2 `24B115`) upgraded from `3.6.1-local.53ec19be` to the fixed bundle
(`3.6.1-local.ad3f72be`, `policy = passed`, `preflight = passed`):

| Check | Before (`3.6.1-local.53ec19be`) | After (`3.6.1-local.ad3f72be`, 2 cold boots) |
| --- | --- | --- |
| Settings → General → About `ProductModel` | `syscfg/Mod#/0x20,zeroes/0x20syscfg/Regn/0x20,zeroes/0x20` | `VPHONE01LL/A` |
| `MobileGestalt` `RegionCode` (`h63QSdBCiT/z0WU6rdQv6Q`) | `"syscfg"` | `"LL"` |
| `MobileGestalt` `RegulatoryModelNumber` (`97JDvERpVwO+GHtthIh7hA`) | `"syscfg/RMd#/0x20"` | absent (`nil`) |
| `MobileGestalt` `SoftwareBundleVersion` (`DViRIxZ/ZwO007CLcEYvZw`) | `"syscfg/SBVr/0x10,zeroes/0x10"` | `""` |
| `MobileGestalt` `yK+xavymRGZ3xWc1tb8XDg` | `"syscfg/Regn/0x20,zeroes/0x20"` | `"LL/A"` |
| `MobileGestalt` leaked template count | 4 | 0 (dropped once on boot 1, rebuilt clean on boot 2 without re-dropping) |

Other guest families (iPhone, watchOS, tvOS, visionOS, HomePod, HomeView) were
not cold-booted in this pass.

## iPhone product type for apps (2026-12-25)

`system-apps-cfw-product_type` in Guest System, for iPhone guests that do not
fold, installs `/usr/lib/libvphoneproducttype.dylib` and
`/usr/lib/libvphoneproducttype.plist`. SystemHook loads the dylib into apps
outside system UI services and into SpringBoard and backboardd, where it
detours `MGGetProductType` with MISFixDetour to answer the plist's type. No system executable, kernel or DSC
byte changes, and the device tree keeps the VM's product-id.

`cfw install` reads the iPhone's product-id from the board tree in
`FirmwareOriginals` (`DeviceTreePatcher.iPhoneProductID`) and its type from
MobileGestalt's product table in the guest's cache
(`CustomFirmwareProductType`, on the table reader of
`preboot-exp-visionos_virtual_product`). A board tree that is not an iPhone's,
names the VM's product, or whose product-id the table lacks or lists as virtual
is refused, and the patch is recorded as failed.

| Guest | Board product-id | Type in the table | Before | After |
| --- | --- | --- | --- | --- |
| iPhone17,3, iOS 26.6.2 23G90 | D47AP `1c2775a0…` (record 55) | `0x32bfe8d5` | `0xe474c033`, the VM's (record 485) | `0x32bfe8d5` in apps, SpringBoard and backboardd |

Presenting D47AP's product-id in the device tree instead, as the Duo does,
boot-looped the guest on backboardd's secure indicator. Evidence:
`Research/Guest/iphone_product_type.md`.

## Answers for vphone600's syscfg placeholders (2026-11-14)

**Symptom.** A `minimal` guest with Developer Mode pairs with Xcode, and a second
later panics: CoreDevice mounts the personalized Developer disk image
(`Xcode_iOS_Cryptex_DDI`), cryptexd loads its trust cache, and launchd kills init
with `jetsam property category (Daemon) is not initialized`. Every reconnect of
the paired host repeats it.

**Cause.** launchd names its jetsam properties file after the
`hw.jetsam_properties_product_type` sysctl:
`/System/Library/LaunchDaemons/com.apple.jetsamproperties.<type><suffix>.plist`,
with suffix `.darwin` when `os_variant_is_darwinos()`. With the sysctl unset it
loads no file (`sysctl hw.jetsam_properties_product_type was not set`), no
category is created, and the first overlay that names one, the DDI's
`/Library/JetsamProperties/com.apple.jetsamproperties.DDI.plist` with its
`Daemon` overrides for `dtappserviced` and the rest, hits the guard.

The kernel takes the sysctl from `/product/jetsam-properties-product-type`.
Apple's vphone600 tree (cloudOS 26.1 to the 26.4 beta) has it as the
placeholder `syscfg/jppt`, like 64 other properties, and keeps the answers for
its one variant in `/product/vphone600-gestalt-variants/d47vm2025vre-variant`
(`compatible = gestalt-variant-list`): `tag-jppt = "D47"`, `tag-kmtp = 3376`,
`tag-ketp = 6144`, `tag-prde = "iPhone 16 Research Device"` and so on. The
research board conversion reproduces both. A VM's syscfg has none of those keys,
so the boot chain drops every placeholder: a guest RAM image of a 27.2 guest
(dm-272) shows the flat tree the kernel booted with, whose `/product` has no
`jetsam-properties-product-type` and whose `/defaults` has no
`kern.max_task_pmem` or `kern.entitled_max_task_pmem`, while the variant beside
them still holds every tag. MobileGestalt answers from the tags (which is why
the guest still reports iPhone17,3), the kernel does not. With the type set to
`D47`, launchd loads the iPhone image's own
`com.apple.jetsamproperties.D47.plist`, which defines `Daemon` and the eleven
other categories.

The cloudOS 26.4 beta also ships `com.apple.jetsamproperties.VPHONE600.darwin.plist`
(cloudOS 26.5 and 27.2 do not): VRESEARCH101's file plus 290 iOS services and a
few raised limits. It is what a darwinOS userland on that board reads; an iOS
userland on Apple's variant reads D47's.

**Patch.** `devicetree-exp-syscfg_placeholders`
(`DeviceTreePatcher.resolveSyscfgPlaceholders`) runs after every other device
tree edit, on an iPhone or iPad guest, on the tree it boots: the installed
`DeviceTree.vphone600ap.guest.im4p` of a guest that presents its board (and of
an XS Max prepared with `devicetree-exp-board_target_type`, below), or the
shared tree of one that does not. The restore tree keeps its
placeholders. Every property still flagged as a placeholder (0x8000) whose
`syscfg/<key>` has an answer takes it, with flags 0. Two sources:

- `jppt`, `kmtp` and `ketp` describe the guest's own board, whose OS has to
  ship the jetsam file the type names. They come from the board's tree
  (`DeviceTree.<board>.im4p`): its `jetsam-properties-product-type` if it has
  one, else its `target-type`, and its `/defaults` limits. Real boards carry no
  `jetsam-properties-product-type` (D47AP 27.2 and D331pAP 18.6 checked; launchd
  then uses the target type), and D47AP's limits (3376 and 6144) are the
  variant's. Without the board's tree (an XS Max with a shared tree),
  `jppt` is the target type `deviceClass` names (`d331pap` -> `D331p`) and the
  limits stay placeholders.
- Every other key takes the variant's `tag-<key>`, found by the list's
  `compatible` (the `d47-gestalt-variants` rename does not hide it), exactly one
  variant, and only when its `tag-tprt` is the guest's product type. Those are
  Apple's answers for a virtual D47; another iPhone or an iPad has its own,
  which the board edits copy.

On the converted 27.2 tree that is 42 properties for an iPhone17,3: 39 under
`/product` and `/product/maps`, `/buttons/home-button-type` and the two
`/defaults` memory limits. Left for the boot chain: placeholders without a tag
(serial, model and regulatory numbers, the enclosure colours under `/chosen`,
`BMac`, `gsrp`) and `function-button_ringeren`, whose `tag-rgen` is empty.

On in `minimal`. In `manualOnlyPatches`, so `standard`, which patches launchd's
guard instead, keeps the tree it had, and `experimental`, which takes every
manual patch, gets it. `DeviceTreeResearchBoardTests` checks the fixture tree
(the iPhone17,3, an iPhone XS Max without its board tree, an SE 3 board tree, a
board with its own jetsam type, restore trees and watches) and, when an IPSW in
`ipsws/` carries Apple's vphone600 tree, that exactly the 23 untagged syscfg
keys stay, that the other 42 properties hold their tag's bytes and nothing else
changes.

**iOS 18 reads the target type.** iOS 18.6's launchd names the file after
`hw.targettype` ("sysctl hw.targettype was not set", in `/sbin/launchd` of
22G86), not the jetsam product type. The kernel takes `hw.targettype` from the
root `target-type`. An iPhone XS Max guest boots vphone600's tree, whose root
`target-type` is `VPHONE600`, and 18.6 ships no
`com.apple.jetsamproperties.VPHONE600.plist` (only D321, D331 and D331p). So on
18.6 `jppt = D331p` alone does not help: launchd still kills init when the DDI
mounts. A guest that presents its board already takes the board's
`target-type` (`copiedRootProperties`).

**Patch: `devicetree-exp-board_target_type`** gives the XS Max the same:
`DeviceTreePatcher.presentBoardTargetType` sets the root `target-type` of its
installed tree to its board's (`D331p` from `DeviceTree.d331pap.im4p`, or the
board name without it). Only that tree can carry it: `restored_external` and
iBoot's restore mode check the restore tree's root `target-type` against the
manifest, which is why an earlier attempt to change it at `fw patch` broke
restore (`CustomFirmwarePostRestoreDeviceTree`). So `fw prepare`
(`FirmwareManifest.generate(boardTargetType:)`) splits off
`DeviceTree.vphone600ap.guest.im4p` for the XS Max too when the patch is
selected, as it always does for a board-presenting guest. Restore only
personalizes that tree and writes it to Preboot, and `fw patch` patches it with
the `.installed` role. A board-presenting guest, the restore tree, and a tree
whose `target-type` is no longer `VPHONE600` are left alone. The last case keeps
`preboot-exp-devicetree_identity`'s D47 rewrite. With the board tree at hand in
`fw patch`, the syscfg patch above also takes D331p's `/defaults` limits (2098
and 2348).

Like the syscfg patch, it is on in `minimal` and `experimental` and off in
`standard`, which patches launchd's guard and keeps one tree for the XS Max.
Selecting it on a VM already prepared without it changes nothing until the next
`fw prepare`: there is no installed tree to patch.
`DeviceTreeResearchBoardTests` checks the installed tree with and without the
board's tree, and that shared and restore trees, board-presenting guests, a D47
identity and a closed gate keep their type. `FirmwareManifestSelectionTests`
checks that the split happens only with the flag and leaves `RestoreDeviceTree`
on vphone600's file.

**Validation (2026-11-14, iPhone17,3 27.2 on cloudOS 27.2, `minimal`).** Each
guest was paired with `devicectl manage pair`, which mounts the DDI at once.

| Guest | Jetsam guard | This patch | Result |
| --- | --- | --- | --- |
| Developer Mode box (trusted darwinOS) | off | off | launchd kills init on every reconnect |
| Developer Mode box (trusted darwinOS) | off | on | stays up; D47 limits enforced (a JetsamEvent killed `iconservicesagent` at its per-process limit); DDI daemons refused under Restricted Execution Mode |
| Userspace debugging, no trusted darwinOS | off | on | stays up; `dtappserviced` and `dtdeviceinfod` run; `devicectl device info details` reports Developer Mode enabled, `device info processes` lists 495 processes, `device process launch com.apple.Preferences` launches it |

No `panic(` in any of the patched guests' boot logs. The Developer Mode box
was a trusted darwinOS experiment, since dropped (`Firmware/trusted_darwinos_cryptexes.md`,
"Developer Mode"); the jetsam result does not depend on the environment.

Again with the reworked patch (bundle 2.17.1-local.bd93556f, `devicectl manage
pair`, then `device info details`, `device info processes` and `device process
launch com.apple.Preferences`; launchd's jetsam guard off throughout):

| Guest | Boxes | Patch writes | Result |
| --- | --- | --- | --- |
| iPhone17,3 26.5 (23F77) / cloudOS 26.5 (23F75), research board converted | Userspace debugging | `jppt` D47, `kmtp` 3376, `ketp` 6144 from D47's tree | DDI mounted, no panic; `dtappserviced` runs; processes listed; Settings launched |
| iPhone17,3 26.5 (23F77) / cloudOS 26.4 beta (23E5207q), Apple's vphone600 tree | Userspace debugging | the same | DDI mounted, no panic; 359 processes listed; Settings launched |
| iPhone17,3 26.5 (23F77) / cloudOS 26.5 (23F75) | Developer Mode | the same | Developer Mode on; CoreDevice: "The developer disk image could not be mounted on this device", nothing mounted |
| iPhone11,6 18.6 (22G86) / cloudOS 18.6 (22G86) | Developer Mode | `jppt` D331p from the board name | Developer Mode on; the same mount error |
| iPhone11,6 18.6 (22G86) / cloudOS 18.6 (22G86) | Userspace debugging | `jppt` D331p from the board name | DDI mounted, then the guest stopped answering: launchd's "jetsam property category (Daemon) is not initialized" in a RAM image, vCPUs halted in the debugger cross-call, no panic text (see "iOS 18 reads the target type") |

The Developer Mode box's mount error on 26.5 and 18.6 comes before any jetsam
step; on 27.2 the same box mounts the DDI. In trusted darwinOS, MobileStorageMounter
on iOS 18 and 26 refuses to load the DDI's trust cache, because that invalidates
the system's attestation, unless the boot-args set
`allow_msm_to_invalidate_attestations=1`.

With `devicetree-exp-board_target_type` (bundle 2.17.1-local.227b6d94,
iPhone11,6 18.6 (22G86) / cloudOS 18.6 (22G86), `minimal` with Userspace
debugging, launchd's jetsam guard off): `fw prepare` logged
`iPhone11,6: installed DeviceTree -> Firmware/all_flash/DeviceTree.vphone600ap.guest.im4p`,
`fw patch` logged `/target-type VPHONE600 → D331p from iPhone11,6's device
tree`, and restore and the first boot went through. After `devicectl manage
pair`, CoreDevice reported the cryptex DDI usable, `dtdeviceinfod` and
`dtappserviced` ran, `device info processes` listed 433 processes, and the boot
log has no `panic(`. `device process launch com.apple.Preferences` was refused
with "Device setup is not yet complete", since the guest was still in Setup
Assistant.

**Side effect: jetsam limits.** With `devicetree-exp-syscfg_placeholders` the
board's jetsam properties load, and their per-process limits apply. On a
`minimal` iPhone17,3 iOS 26.5 (23F77) guest on cloudOS 26.4 beta (23E5207q)
with 4096 MB, 492 of 494 processes had a limit:
- vphoned's main process 3376 MB, and its second, small process 6 MB (using
  1.5 MB); SpringBoard 550 MB; small daemons 4–6 MB, each using about half.
- Twelve apps were opened one after another (Safari, Maps, Photos, Camera,
  Notes, App Store, Weather, News, Calendar, Music, Settings, Health). No
  `JetsamEvent` report was written, and vphoned kept the same two processes.
- Only one process was above 80% of its limit: SystemVoiceAssistant, at
  4.9 of 6 MB.

## The host is told the configured UDID (2026-09-30)

No binary change. `vpIsMISFixTarget` (`VPhoneGuestComponents/Shared/InjectionEnvironment.h`)
adds `lockdownd` and `remoted`, so both spawn hooks insert `libmisfix.dylib`
into them. There only the MobileGestalt interpose acts:
`MISFixProcessOnlyNeedsIdentity` keeps the two MIS detours out of their copy of
libmis. lockdownd then answers `GetValue UniqueDeviceID`, and remoted puts in
the RSD handshake, the UDID set through `udid.set`. The hook now also matches
the obfuscated key remoted asks with (`re6Zb+zwFKJNlkQTUeT+/w`), and declares
`MGCopyAnswerWithError` with its real three arguments; the two-argument
prototype crashed remoted.

The third place the host reads the UDID, the USB serial string, is set by
vphoned (`VPhoneDaemon/Native/vphoned_usb.m`, entitlement
`com.apple.private.usbdevice.setdescription`), not by a patch.

Validated on test-27.0: `idevice_id`, lockdown and `remotectl show` report the
override after `udid.set` and after a reboot, and the guest's own after
`udid.clear`. Details and the measurements are in
`Research/Guest/xcode_install_signature_gate.md`, "The host sees it too".

## An iPhone guest's product description from D47AP (2026-10-04)

An iPhone17,3 guest had no Siri page, no Camera Control, no Action Button and no
Model Name, whatever its identity patches. Most of vphone600's `/product` is
`syscfg/xxxx` placeholders (flag `0x8000`) that no syscfg fills on a VM, and
MobileGestalt reads a placeholder as absent. An iPad guest already takes these
from its board tree (`devicetree-cfw-ipad_*`); an iPhone guest did not, although
its IPSW carries the iPhone's own tree, `Firmware/all_flash/DeviceTree.d47ap.im4p`.

| Patch | Component | Effect |
| --- | --- | --- |
| `preboot-cfw-devicetree_iphone_product` (new) | Restored Preboot `devicetree.img4`, `cfw install` and `cfw update-environment`, iPhone17,3 guests (a board-presenting guest already boots its own board's description) | `DeviceTreePatcher.presentPhoneProduct` (`vphone-cli cfw patch-dt-iphone-product <dt> <board>`): fills the `iPhoneProductProperties` placeholders in `/product` from D47AP, adds `iPhoneAddedProductProperties`, and fills `/buttons/function-button_ringeren`. Only a placeholder is overwritten, only with a real board value. The board tree comes from `FirmwareOriginals`, or is recovered there from the VM's IPSW in `~/.vphone/ipsws` (`VPhoneBoardDeviceTree.need` now answers for the iPhone17,3 too). |

What is copied, and why:

| Group | Properties | What it turns on |
| --- | --- | --- |
| Name | `product-name`, `product-description` | About › Model Name |
| Siri | `assistant`, `siri-gesture`, `dictation`, `offline-dictation`, `builtin-mics` | Settings › Siri, side-button Siri, dictation |
| Buttons | `side-button-location`, `volume-up-button-location`, `volume-down-button-location`; added `ringer-button-location`, `camera-button-location`, `supports-camera-button`; `/buttons/function-button_ringeren` | Settings › Action Button and Camera Control (with Accessibility pages) |
| Display, UI | `artwork-scale-factor`, `chrome-identifier`, `compatible-device-fallback`, `display-corner-radius`, `display-mirroring`, `oled-display`, `thin-bezel`, `large-format-phone`, `ui-pip`, `ui-reachability`, `ui-background-quality`, `ui-weather-quality`, `hme-in-arkit`, `carplay-2`, `location-reminders`, `watch-companion` | the rest of D47AP's description |

Deliberately left as vphone600 has them: anything that promises hardware the VM
does not have — `bluetooth-*`, `baseband-chipset`, `nfc-express`, `exclaves-enabled`,
`has-*`, `graphics-featureset-*`, `framebuffer-identifier`, `wifi-chipset`, the
display calibration placeholders — and the vphone600-only placeholders
(`gestalt-variant-id`, `variant-name`, `thinning-product-type`,
`jetsam-properties-product-type`, `vm-supports-generative-models`).
`/buttons` keeps no `compatible`, so no button driver binds to it and the
board's function reference in `function-button_ringeren` is never followed.

Measured on iOS 26.6.2 (23G90) + cloudOS 26.4 (23E5207q), preset `standard` plus
the nine identity patches, by applying the same edit to the installed tree by
hand: Settings shows Siri, Camera Control (Camera and Accessibility pages) and
the Action Button; Siri opens from a long side-button press (HID 0x0C/0x30); the
Action Button's long press (HID 0x0B/0x2D) runs Flashlight and Camera with the
Dynamic Island, with no tweak; the search field gains dictation. The guest boots
normally. Not yet measured: the change on a VM without the identity patches, on
iOS 18.x, and a Camera Control press.

## Pinned guest device name (2026-10-07)

Row 27. `libdevicename.dylib` makes configd publish the VM's name, which `vphone-vm` hands to vphoned after every connect and vphoned keeps in `/var/db/vphone/devicename.plist`, as the device name, and makes lockdownd refuse every rename; without the file it passes everything through. NVRAM was tried first and does not reach the guest: iBoot drops variables it does not know. It is the first library a process receives beside another: lockdownd already took `libmisfix.dylib`, so `vpInsertedLibrariesFor` in `Shared/InjectionEnvironment.h` now returns every installed library for a path and `vpInsertHookLibraries` adds each one an environment lacks. Single-library targets and their spawn log lines are unchanged. `preferences.plist` is never written: the pin is applied to configd's `SCDynamicStoreSetMultiple` publication, because the `SCPreferencesGetValue(kSCPrefSystem)` it flattens is also read and written back on configd's model-change path. Verified on iOS 27.0 (24A435) on 2026-10-07; iOS 26.x not run yet. See `Research/Guest/device_name_pinning.md` for the flow, the measurements and the verification.
