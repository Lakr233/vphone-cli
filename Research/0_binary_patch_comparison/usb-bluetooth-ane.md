[Patch comparison](../0_binary_patch_comparison.md)

# USB, Bluetooth and the Neural Engine

## Virtual USB DriverKit capability (2026-11-08)

`devicetree-cfw-virtual_usb_driverkit` writes `/product/supports-driverkit`
as little-endian UInt32 1 with flags 0 after board presentation, for iPhone
and iPad runtime trees, including Duo and the legacy shared iPhone tree.
Restore trees and the existing watch/HomeView patch policies are unchanged.
The corresponding `preboot-cfw-devicetree_virtual_usb_driverkit` repair uses
the existing staged backup and receipt flow. `cfw patch-dt-driverkit`
performs only this property repair on an unencrypted virtual iPhone/iPad
DeviceTree asset, preserving IMG4 personalization and compression.

The Apple TV, Apple TV 4K, HomePod mini and HomeView presets block the
Preboot repair (it is in `tvOSBlockedPatches`), and the visionOS preset
blocks both identifiers. The repair only ever runs on iPhone and iPad
guests, but `cfw install` refuses a TV-family guest whose plan enables any
guest patch its gate does not admit: with the repair on, every Apple TV
4K creation stopped after the restore (2.16.0 candidate on macOS 27.2,
2026-11-09). `TV family presets pass their installation gates` pins it.

The motivation is a runtime tree with no `supports-driverkit` capability,
no enumerated virtual USB touchscreen and `AppleUserHIDDrivers` launch
failures. Correctly normalized input reached the host dispatch path but
not backboardd's digitizer handlers. The missing capability is a
prerequisite under investigation; guest validation must establish whether
enabling it restores the driver and input. Serialized-tree regressions
cover runtime role and family selection, gate-off byte preservation,
canonicalization, idempotence and personalized IMG4 preservation.

## Bluetooth HCI transport (2026-11-24)

Default-off. With it allowed, bluetoothd constructs chipset 0 instead of 6000
in a virtual machine, so its BTVirtual transports are created without a
chipset callback table, and a shim loaded by SystemHook installs its own
callbacks that carry H4 over the UNIX socket `/private/var/mobile/vphone-bthci.sock` to the host through vphoned. See
`Research/Guest/bluetooth_hci_transport.md`.

| Patch | Target | Change |
| --- | --- | --- |
| `system-bluetoothd-exp-hci_transport` | `/usr/sbin/bluetoothd` | The `mov w1, #0x1770` before the chipset constructor call becomes `mov w1, #0` (24A446: file offset `0x50a1a4`, `01ee8252` to `01008052`) |

### Controller identity during hardware Bluetooth boots (2026-12-15)

The runtime part of `system-bluetoothd-exp-hci_transport` also synchronizes
the installed Preboot device tree after the selected controller answers
Read BD_ADDR. The identity is unknown during restore. The same HCI patch
selection and installed receipt govern the change. On 24A446 both
`/chosen/mac-address-bluetooth0` and `/arm-io/bluetooth/local-mac-address`
go from flagged SysCfg placeholders to six literal bytes in display order.
The Bluetooth node gains `vphone-bt-address` to identify that exact edit.
The reverse operation requires both values to match the marker. A round
trip on the personalized iPhone14,5 tree restored the original 78,910-byte
IMG4 byte for byte. See [Bluetooth identity](../Guest/bluetooth_hci_transport.md#controller-identity).

## Accurate text recognition on the paravirtual Neural Engine

`dyld-cfw-text_recognition_ane` makes accurate text recognition work in iOS 27
guests. It is enabled in `standard`, is not boot-essential, and is blocked in
the Apple TV, HomeView, HomePod and visionOS presets.

**Symptom.** `VNRecognizeTextRequest` at the accurate level, and vphoned's
`ui.ocr`, fail with `CRImageReaderError` 9; the fast level works. The log shows
Espresso loading `cr_td_model_v3_eir.mlmodelc.bundle` and failing with
`Missing weights path model.espresso.weights_nonane status=-2`.

**Cause.** TextRecognition chooses its detector, its Latin, Arabic and
Devanagari recognizers and its orientation model by
`deviceHasModernNeuralEngine`: E5 models when true, Espresso CPU models
otherwise. The predicate requires `deviceHasAppleNeuralEngine`, which answers
false as soon as `MobileGestalt_get_isVirtualDevice` is true, before it asks
Espresso for a Neural Engine context. The iPhone firmware ships the CPU
detector's network without its weights: the 24A446 restore image has no
weights file in that bundle and no MobileAsset carries one, and a physical
iPhone (24C5037i) loads the E5 detector, with the CPU detector failing the same
way there when loaded directly. vphone removes nothing here.

The guest's Neural Engine itself is usable: `espresso_create_context(10007, -1)`
succeeds and `AppleNeuralEngineSubtype` is 128. Two simpler changes fail:

- Selecting E5 alone: each firmware E5 bundle holds only `H18.bundle`. E5RT
  looks for the host's family (`H14G`, `H14` and their variants for an M2),
  then compiles `<bundle>/model.mil`, which the firmware does not ship.
- Dropping the VM check from `deviceHasAppleNeuralEngine`: the Espresso
  Chinese/Japanese and Korean recognizers then ask for the Neural Engine
  (`cp=65552`), whose H18-only binaries fail on the paravirtual device
  (`submit with arguments requires context_metal`,
  `CRImageReaderErrorDomain -8`).

**Change.** Two parts under one identifier, because neither works alone:

1. In the shared cache, the `tbz` that makes the modern answer depend on the
   cached existence answer becomes a `nop`. The block then caches
   `MGGetSInt64Answer("AppleNeuralEngineSubtype", 1) > 31` alone; the existence
   predicate keeps its VM answer. The block is found by its local symbol; its
   call must reach `_MGGetSInt64Answer` in libMobileGestalt, directly or
   through a branch stub, and the compare with 31, the `cset gt`, the store and
   the `tbz` target must all match. `___deviceHasH16OrLaterNeuralEngine_block_invoke`,
   the same block with 207, is rejected. One page is re-attested, and the
   original word goes to the undo log.
2. `cfw install` and `cfw update-environment` add the host's `model.mil` and
   the weight files it reads (`@model_path/...`, only `weights/weight.bin`
   today) beside `H18.bundle` in each `cr_*_e5.mlmodelc.bundle`. macOS ships
   the same five models as MIL in
   `/System/Library/PrivateFrameworks/TextRecognition.framework/Resources`, and
   compiles them per process itself. On macOS 27.0.1 (26A434) they are
   byte-identical to the iOS 27.0 Simulator's, and the guest's `H18.e5` records
   `espressoc_host -i .../cr_td_model_v3_e5.mlmodelc.bundle/model.mil`. A model
   is accepted only when every file both sides carry (`codemap.bin`,
   `constant_input_pe_pe_to_fp16.bin`) is byte-identical and each guest
   `H*.e5` names every input and output in the host's `metadata.json`. All
   models are checked before anything is written. A bundle whose `model.mil`
   the firmware already ships is left alone. The added files are journaled in
   `/usr/share/vphone/TextRecognitionModels.plist`; turning the patch off
   removes exactly those, the folders it created and the journal. A file whose
   contents are already current is left in place, because E5RT keys each app's
   compiled models by the source file and would otherwise recompile them after
   every environment update. The cache patch is not applied when the models
   could not be added.

**Cost.** Each app compiles the models on its first accurate request, about
50 s on an M2 host, then keeps them in its own
`Library/Caches/<app>/com.apple.e5rt.e5bundlecache`; later requests take
0.1–0.8 s, across reboots too. macOS does the same for these models (44–47 s
for a fresh process on the same host). The paravirtual Neural Engine refuses
precompiled binaries outside internal builds
(`validateEnvironmentForPrecompiledBinarySupport`), and the firmware's only
precompiled variant is H18 anyway.

**Validation.** The cache patch was dry-run on the 24A446 caches of iPhone18,2
and iPad17,1, which place the site at the same address. Live validation used
an iPhone18,2 guest on 24A446 with an M2 host on macOS 27.0.1, through the
built CLI's `cfw update-environment`. Before, accurate recognition failed as
above. After, with no hook in the test process, accurate recognition
succeeded by default, for English, for Chinese, Japanese and Korean with
their languages, with the CPU, GPU and Neural Engine devices requested
explicitly, and at revisions 1–3; the E5 models were compiled from the
system path and loaded on the Neural Engine, and the CPU detector was not
loaded. `ui.ocr` returned the home screen's text. Both kept working after a
reboot and after another `update-environment`, without recompiling. Turning
the patch off restored all 82 cache files and the undo log byte for byte,
removed the added files, folders and journal, and brought back the original
failure; turning it on again reproduced the same cache bytes. Other builds
have not been tested and may need different matching.
