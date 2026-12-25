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
`ui.ocr`, fail with `CRImageReaderError` 9 (iOS 27) or 6 (26.6.2), in both
releases the case `unknownError`; the fast level works. The log shows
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
| E5 models in the iPhone17,3 firmware | the detector, `H17` only | five, `H17` only; the same five in 27.0.1 and 27.2 |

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
options need a change and the iOS 26 ones do not.

**What iOS 26.6.2 needs besides.** The first three changes below and the host's
files in the shipped folder are not enough there. A small program in a 26.6.2
guest (iPhone17,3 23G90), which called VisionCore as TextRecognition does, gave
the causes one after the other:

| Step | Result |
| --- | --- |
| Open `NAME.mlmodelc.bundle` with the host's files added | not a program library ("Found bundles: {H17.bundle}. Expected: {jit.bundle universal.bundle jit.bundle H13.bundle}"), and `isModelSourceURL:` answers no: it accepts only the extension `mlmodelc` |
| The same files in a folder `NAME.mlmodelc` | read as a source; the compiler refuses the program: "Operation type ios17.cast does not exist in opset ios18" |
| The `cast` of the input before its `expand_dims` | accepted; BNNS then works on the program with one core and has no result after 99 s |
| The same with plain fp16 constants for the 270 `constexpr_blockwise_shift_scale` | compiles in 0.25 s, loads and recognizes text |

The second line is about operations on 8-bit integers, whatever the message
says: `dequantize` of such a tensor is refused in the same way, and a program
that only casts one compiles. The device list does not matter: the refusal is the
same with VisionCore's default, the CPU alone and all three, and the GPU alone
has no backend. An operation set the compiler does not have is refused by name
("Unknown opset 'ios26'"). When neither the library nor the source test accepts
the folder,
`+[CRE5MLUtilities E5RTProgramLibraryForModelURL:error:]` returns nil without an
error, which is why the log and the client get an unknown error.

iOS 27.3.1 does not go through VisionCore. Its `E5RTProgramLibrary` calls the
E5RT compiler for the folder it is given, whatever its name, and compiles the
host's program as it is.

**The compile options of iOS 27.** Read in the shared caches of 27.0.1 (24A446),
27.2 (24B119) and 27.3.1 (24C101). The options are a set of devices and the flag
`fullyANEResident`; a caller of the loader takes them from a function that does
nothing but store the two:

| Maker | Stores | 27.0.1 and 27.2 | 27.3.1 |
| --- | --- | --- | --- |
| `init()` | no device, resident | the text detector | no caller |
| `pureANE` | Neural Engine, resident | the recognizers | the text detector and the recognizers |
| `pureCPU` | CPU, not resident | not there | no caller |

One function hands them to E5RT, and it is the same code in all three releases.
Without a device it does not set the list, which leaves E5RT's own. Otherwise it
passes on the devices it knows (1, 2 and 4), and adds device 1 when the flag is
clear. That is the device for what the Neural Engine cannot run, the CPU, and
the one that `pureCPU` names in 27.3.1.

**Change.** Parts under one identifier, because none works alone. Part 4 is
only for a framework that opens its models through VisionCore, part 5 has a form
for each of the two loaders:

1. The predicate answers true: its first two instructions become
   `mov w0, #1; ret`. It is the one `_deviceHas…NeuralEngine` function that
   `useE5Detector` calls (iOS 27, Swift) or continues in (iOS 26,
   Objective-C). It is accepted when it returns the byte that its own block
   stores from a comparison of `MGGetSInt64Answer`'s result.
2. The options that the callers of the model loader take become the CPU's.
   With a `pureCPU`, the first instruction of the maker becomes a branch to it.
   Without one (27.0.1, 27.2), the first four instructions of `pureANE` and of
   `init()` become what `pureCPU` consists of: `mov w9, #1; str x9, [x8];
   strb wzr, [x8, #8]; ret`. The number of the CPU is not a constant of the
   patch: it follows from the function above, whose code is walked for each
   device with the flag set and clear, and a `pureCPU` has to name the same. A
   maker is accepted when all it does is store the options in the table, and
   every caller of the loader has to take its options from one of the two. The
   detector's `init()` is changed as well because the CPU alone is what both
   models have been shown to work with in a guest. The framework also has
   `pureANEWithVMCPUFallback`, which gives the `pureCPU` values in a virtual
   machine; it decides by `kern.hv_vmm_present`, a name vphone's own
   concealment patch can change, so it is not used. A framework without these
   options is accepted when it uses a plain new object of the default class.
3. A caller of the predicate that also names Espresso's Neural Engine asks
   `deviceHasAppleNeuralEngine` instead, which stays false in a guest. Today
   this is `-[CRTableStructureRecognizer getEncoderEngine:]`, which would
   otherwise move the table encoder from the GPU (engine 5) to the Neural
   Engine (10007). The number is read from the block of
   `deviceHasAppleNeuralEngine`, which asks Espresso for such a context.
4. The detector's `defaultURLOfModelInThisBundle` asks its bundle for the
   resource `cr_td_model_v3_e5.mlmodelc` of type `bundle`. The two instructions
   that load the type become `mov x3, #0; nop`, so it gets the folder
   `cr_td_model_v3_e5.mlmodelc`. The extension VisionCore accepts is read from
   its `isModelSourceURL:`, and the edit is made only when the resource already
   ends in it and the type does not.
5. `cfw install` and `cfw update-environment` add the host's `model.mil` and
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

   Where part 4 applies, the detector's source goes into the folder of that
   name, and it is a rewritten copy (`CustomFirmwarePlainModelProgram`). The
   install makes it on the user's Mac from the host's own model; nothing of the
   model is in the repository or in `VPhone.bundle`. It writes each packed
   constant as `(data - offset) * scale` in fp16 and puts the cast of the input
   before its `expand_dims`. No value changes. The size of every file, constant
   and offset is checked against the file it is in, and any form of packing or
   operation on 8-bit integers that is not known is refused. The plain weights
   have 10.9 MB instead of 5.6 MB.

   A program is refused when it needs a MIL operation set that the guest's
   compiler does not name.

`deviceHasAppleNeuralEngine` itself is not changed. The Espresso Chinese,
Japanese and Korean recognizers, the form models and VisionKitCore ask it, and
with a true answer they would ask for the Neural Engine. `ane-type` is not added
to the device tree either: every reader of MobileGestalt would then believe in
an engine that is not there.

**Refused, and reported as a miss.** No or more than one `useE5Detector`,
predicate or block; a predicate that does not return its block's answer; compile
options that are neither of the two known shapes, or that a caller of the loader
takes from another place; no single device that is the CPU; a predicate or an
option maker that nothing in TextRecognition calls, which would again be a patch
without effect; a host model that is missing, of another version or in an unknown
form.

**Left out, and counted as a miss.** The install asks the finder first. When the
detector cannot open a model source, because VisionCore accepts neither the
folder it asks for nor its name without the type, or because the framework has
neither of the two known loaders, nothing is written, an earlier change is
reverted, and the log and the receipt say "left out: text recognition cannot be
reached on this release", with the reason. The reason of any miss is also kept in
`/usr/share/vphone/TextRecognitionModels.plist` (`LeftOut`). vphoned's `ui.ocr`
and `ui.describe` give it when a recognition fails, in place of the number of
the framework's error.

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
environment update reverts it and applies this one. The finder also runs in a
guest that already has the patch and writes the sites that are missing, so a
guest with parts 1 to 3 gets part 4. The undo log keeps the older originals.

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

**Validation, iOS 26.6.2.** Checked in a guest: iPhone17,3 23G90 with cloudOS
26.4, after an environment update from 3.4.5, and once more after a restart. There
was no panic, and neither vphoned nor the test program left a crash report.

| Request | Before | After |
| --- | --- | --- |
| `ui.ocr`, first call after a start, Lock Screen | not measured | 4 lines, 0.6 to 0.8 s, then 0.4 to 0.5 s |
| `ui.ocr`, Home Screen | `CRImageReaderError` 6 | 24 to 26 lines, 0.6 s |
| `ui.ocr`, Settings | `CRImageReaderError` 6 | 25 lines on every call, 0.6 s |
| Accurate, Chinese and English, a picture of five lines | fails | five lines, both Chinese lines without an error, faults in the Latin ones ("azy", "Strale"); 0.6 s, then 0.5 s |
| Accurate, English only | not measured | the three Latin lines without an error; 0.6 s, then 0.5 s |
| Fast | not measured | four lines, 0.02 s once warm |

With the patch turned off, the update removed the added folder and both edits,
and `ui.ocr` failed with error 6 again. With a reason recorded in the guest,
`ui.ocr` and `ui.describe` gave that reason. The next update with the patch on
replaced the record by the model.

iOS 27.3.1 was checked again with this version. The finder wrote the same three
sites, the guest got the five folders in the shipped form, and the values of the
table above were reached again: 20 lines of Settings in 1.1 s. In the first
minute after a start the same call took up to 2.7 s.

**Validation, iOS 27.2.** Checked in a guest: iPhone17,3 24B119 with cloudOS 27.2,
before and after an environment update that wrote four sites, and once more after a
restart. There was no panic, and no new kind of crash report.

| Request | Before | After |
| --- | --- | --- |
| `ui.ocr`, first call after a start, Lock Screen | not measured | 4 lines, 3.3 s, then 0.9 s; after the restart 1.8 s |
| `ui.ocr`, Home Screen | fails, with the recorded reason | 22 lines, 0.9 to 1.0 s |
| `ui.ocr`, Settings | fails, with the recorded reason | 18 lines on every call, 0.8 to 0.9 s; after the restart 1.2 s |
| Accurate, Chinese and English, a picture of five lines | `CRImageReaderError` | five lines, both Chinese lines without an error, faults in the Latin line with accents ("cafe", "serior"); 1.5 s, then 0.9 s |
| Accurate, English only | not measured | the three Latin lines without an error; 1.1 s, then 0.8 s |
| Fast | four lines | the same |

With a notification prompt on the screen, `ui.ocr` did not return the first line
of its title. The cause was not looked for.

**iOS 27.0.1.** No guest was checked. A dry run on the shared cache of 24A446 finds
the same four sites as in 27.2.

**Cost.** The added folder holds 11.2 MB in a 26.6.2 guest, 10.9 MB of it plain
weights; the packed weights of the host have 5.6 MB. An environment update took
24.0 to 24.3 s with the patch and 23.6 s without, and its peak memory rose from
1,664 to 1,694 MB. The conversion alone takes 0.1 s and 38 MB.

The live results on 2.x (iPhone18,2, 24A446, a paravirtual Neural Engine) say
nothing about a guest of 3.x and are no longer listed here.
