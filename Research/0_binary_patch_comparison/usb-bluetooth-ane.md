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

## Accurate text recognition without a Neural Engine

`dyld-cfw-text_recognition_ane` is for accurate text recognition in iOS 26 and
iOS 27 guests; "Validation" below says what has been shown so far. It is enabled
in `standard`, is not boot-essential, and is blocked in the Apple TV, HomeView,
HomePod and visionOS presets.

**Symptom.** `VNRecognizeTextRequest` at the accurate level, and vphoned's
`ui.ocr`, fail with `CRImageReaderError` 9; the fast level works. The log shows
Espresso loading `cr_td_model_v3_eir.mlmodelc.bundle` and failing with
`Missing weights path model.espresso.weights_nonane status=-2`.

**Cause.** `CRNeuralTextDetectorV3.useE5Detector` chooses between two text
detectors: the E5 model when the device has a new enough Neural Engine, an
Espresso CPU model otherwise. The iPhone firmware ships the CPU detector's
network without its weights: the 24A446 and 23G90 restore images have no weights
file in that bundle, no MobileAsset of 24A446 carries one, and a physical iPhone
(24C5037i) loads the E5 detector, with the CPU detector failing the same way
there when loaded directly. vphone removes nothing here.

The predicate it asks caches `MGGetSInt64Answer("AppleNeuralEngineSubtype", 1) >
limit`. libMobileGestalt answers from the `ane-type` property of the device
tree. `vphone-hv` attaches no Neural Engine and the guest's tree has no such
property, so the answer is the default 1 and the predicate is false for every
limit.

| | iOS 26.6.2 (23G90) | iOS 27.3.1 (24C101) |
| --- | --- | --- |
| Predicate | `_deviceHasH16OrLaterNeuralEngine`, limit 207 | `_deviceHasModernNeuralEngine`, limit 31 |
| What it chooses | the detector | the detector, the Latin, Arabic and Devanagari recognizers, the orientation model, the table encoder's engine |
| Devices E5RT may compile for | VisionCore's default: no list, so all three | `E5RTProgramLibraryCompilationOptions.pureANE`: the Neural Engine alone |
| E5 models in the firmware | the detector, `H17` only | five, `H18` only |

**Why the earlier change had no effect.** The patch first removed only the
test of `deviceHasAppleNeuralEngine` inside the predicate's block. That was
enough under Virtualization.framework, whose guests had a paravirtual Neural
Engine with subtype 128. Since 3.0 a guest has none: the comparison still
gives false, and the installer reported a patch as live that changed nothing.

**What E5RT does without a Neural Engine.** Checked with the E5RT C interface
and the host's `cr_td_model_v3_e5` program on macOS 27.3.1 in a virtual machine
without a Neural Engine:

| Devices | Compile | Load |
| --- | --- | --- |
| Neural Engine (4) | error 11, `No available backends on platform [universal] for compute units ane` | |
| not set | succeeds | succeeds |
| CPU (1) | succeeds | succeeds |

An option object starts with all three devices: the constructor of
`E5RT::E5CompilerOptions` in 26.6.2 stores the list 4, 2, 1. So the iOS 27
options need a change and the iOS 26 ones should not. For 26.6.2 this is read
from code; its own E5RT has not compiled the model without a Neural Engine yet.

**Change.** Parts under one identifier, because none works alone:

1. The predicate answers true: its first two instructions become
   `mov w0, #1; ret`. It is the one `_deviceHas…NeuralEngine` function that
   `useE5Detector` calls (iOS 27, Swift) or continues in (iOS 26,
   Objective-C). It is accepted when it returns the byte that its own block
   stores from a comparison of `MGGetSInt64Answer`'s result.
2. `pureANE` continues in `pureCPU`: its first instruction becomes a branch.
   Both are accepted when all they do is store one device and the residency
   flag, and the devices differ. The framework also has
   `pureANEWithVMCPUFallback`, which gives the `pureCPU` values in a virtual
   machine; it decides by `kern.hv_vmm_present`, a name vphone's own
   concealment patch can change, so it is not used. Everything that asks for
   `pureANE` (the detector and the E5 recognizers) gets options a guest can
   compile. A framework without these getters is accepted when its options are
   a plain new object of the default class.
3. A caller of the predicate that also names Espresso's Neural Engine asks
   `deviceHasAppleNeuralEngine` instead, which stays false in a guest. Today
   this is `-[CRTableStructureRecognizer getEncoderEngine:]`, which would
   otherwise move the table encoder from the GPU (engine 5) to the Neural
   Engine (10007). The number is read from the block of
   `deviceHasAppleNeuralEngine`, which asks Espresso for such a context.
4. `cfw install` and `cfw update-environment` add the host's `model.mil` and
   the weight files it reads (`@model_path/...`, only `weights/weight.bin`
   today) beside the hardware binary in each `cr_*_e5.mlmodelc.bundle`. macOS
   ships the same models as MIL in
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

`deviceHasAppleNeuralEngine` itself is not changed. The Espresso Chinese,
Japanese and Korean recognizers, the form models and VisionKitCore ask it, and
with a true answer they would ask for the Neural Engine. `ane-type` is not added
to the device tree either: every reader of MobileGestalt would then believe in
an engine that is not there.

**Refused, and reported as a miss.** No or more than one `useE5Detector`,
predicate or block; a predicate that does not return its block's answer; compile
options that are neither of the two known shapes; a predicate or `pureANE` that
nothing in TextRecognition calls, which would again be a patch without effect.

**Not needed, and reported with the fact.** The guest's device tree has a Neural
Engine; the guest has no TextRecognition; TextRecognition has no E5 models.

**Who asks the predicates.** TextRecognition and the images that link it were
searched for direct calls; for 27.3.1 the search stopped early in VisionKitCore.
`_deviceHasH16OrLaterNeuralEngine` has one caller in 26.6.2, the detector's
`useE5Detector`, and none in 27.3.1. `_deviceHasModernNeuralEngine` has only the table encoder in 26.6.2, where it is not patched, and in 27.3.1 the
choices named above and two `hardwareAcceleration` arguments of the pixel
buffer code. CoreRecognition, VisionKitCore and InputToolKit ask
`deviceHasAppleNeuralEngine` alone.

**Not repaired by this patch.** `VNClassifyImageRequest` and
`VNGenerateImageFeaturePrintRequest` fail in a 27.3.1 guest before and after this
change, with "Loading espresso Network [espresso error: -2]", an input/output
error. The likely cause is of the same kind: Vision and VisionCore ship networks
such as `SCL_v0.3.1_…` and `MRC5heads_…` with an `H17.espresso.hwx` for the
Neural Engine and no `.espresso.weights`. Which file the request fails to open
was not traced.

**Existing guests.** The undo log of an earlier version holds a record of the
`tbz`. Such a record marks the earlier implementation as outdated, so an
environment update reverts it and applies this one.

**Validation, iOS 27.3.1.** Checked in a guest: iPhone17,3 24C101 with cloudOS
27.2, before and after an environment update that replaced the earlier change. The
finder ran on the guest's whole shared cache and wrote three sites.

| Request | Before | After |
| --- | --- | --- |
| `ui.ocr`, Settings | `CRImageReaderError` 9 | 20 lines on every call, 1.1 s |
| `ui.ocr`, Home Screen | not measured | 21 to 23 lines, 1.1 to 1.3 s |
| `ui.ocr`, first call after a restart, Lock Screen | `CRImageReaderError` 9 | 5 lines, 1.3 s |
| Accurate, Chinese and English, a picture of five lines | fails | five lines, both Chinese lines without an error; 1.8 s, then 1.4 s |
| Accurate, English only | not measured | the three Latin lines without an error; 1.2 s, then 1.0 s |
| Fast | four lines, 0.02 s once warm | the same |
| `VNDetectFaceRectanglesRequest` | no error, 0.06 s once warm | the same |

`deviceHasAppleNeuralEngine` still answers 0. `ui.ocr` straight after an unlock
can return no line, because the Lock Screen is still moving away and nothing on
the screen has text.

**Validation, iOS 26.x.** Checked offline only. The tests run the finder on code
copied from the shared cache of iPhone17,3 23G90, not on the whole cache. The
`H17.e5` of its detector names every input and output of the host's model, and
that program is written for the iOS 18 operation set.

The live results on 2.x (iPhone18,2, 24A446, a paravirtual Neural Engine) say
nothing about a guest of 3.x and are no longer listed here.
