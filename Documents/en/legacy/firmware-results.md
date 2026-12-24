# Legacy Firmware Results (Deprecated)

Firmware test results made with 2.x bundles or earlier. They are kept as history. For the current release, see [Firmware compatibility](../firmware/compatibility.md). A result here does not say that the pairing works with 3.x.

The table under [Tested Environments](../firmware/compatibility.md#tested-environments) also holds results from before 3.0: the rows without a date, and those dated before 2026-12-19.

## macOS 26.6.2 hosts

Checked on 2026-10-23 with bundle 2.12.1 and on 2026-10-24 with 2.12.2, on Mac mini M4 hosts (Mac16,10, 16 GB, macOS 26.6.2 25G83). Every machine was created new from the CLI and booted twice headless: vphoned answered, `device.info` reported the release, and the serial log showed no panic. "Default" marks the newest pairing `fw catalog` gave that device on this Mac at the time.

| Guest | Firmware | cloudOS | Result |
| --- | --- | --- | --- |
| iPhone17,3 | iOS 27.0.1 (default) | `26.4-23E5207q` | template build, clone, two boots |
| iPhone18,2 | iOS 27.0.1 (default) | `26.4-23E5207q` | template build, clone, two boots |
| iPad16,1 | iPadOS 27.0.1 (default) | `26.4-23E5207q` | template build, clone, two boots |
| iPhone17,3 | iOS 26.6.2 | `26.4-23E5207q` | template build, clone, two boots |
| iPhone17,3 | iOS 26.6.2 | `26.6-23G71` | research board: native KDK extraction, macOS 26 link with no auth stubs left, 28 kernelcache patches, two boots |
| iPhone17,3 | iOS 26.5 | `26.5-23F75` | research board, as above |
| iPhone17,3 | iOS 26.4 | `26.4-23E244` | research board, as above |
| iPhone17,3 | iOS 18.6.2 | `26.1-23B85` | template build, clone, two boots |
| iPhone11,6 | iOS 18.7.2 (default) | `18.7.2-22H43` | Minimal, mix linked over ssh by the kmutil of a macOS 15.7.7 VM, two boots |
| iPhone11,6 | iOS 18.6 | `18.6-22G86` | as above: the first boot of this recipe |
| iPhone11,6 | iOS 18.7 | `18.7-22H20` | as above: the first boot of this recipe |
| Watch7,18 | watchOS 26.4 (default) | `26.4-23E244` | `watchos` preset, watch kernelcache mix, two boots |
| AppleTV5,3 | tvOS 26.6 (default) | `26.4-23E5207q` | `tvos` preset, two boots |
| AppleTV14,1 | tvOS 26.6 (default on macOS 26) | `26.4-23E5207q` | `tvos-4k` preset, 26.6 OTA userland, two boots |
| AudioAccessory5,1 | HomePod Software 27.0 (default on macOS 26) | `26.4-23E5207q` | `homepod-mini` preset, two boots |

tvOS 27.0 (AppleTV14,1) and HomePod Software 27.2 (AudioAccessory5,1) were refused before any download, because they need macOS 27.

Two more results from that time:

- **Apple TV 4K (4th generation)**, tvOS 27.2 beta (`24K120`) on cloudOS `26.4-23E5207q`, 2026-10-24: restored, custom firmware installed, two cold boots to vphoned and the 4K Language screen of the legacy TVSetup. Setup was not completed.
- **cloudOS 26.7 (23H20)** with the userland of iOS 26.6.2: its mix linked and its 28 kernelcache patches applied, but the CFW patch `_vm_fault_enter_prepare` found no site in that kernel. It did not boot.

## iOS 18 guests

All seven iPhone11,6 pairings, 18.1 to 18.7.2 on their own release's cloudOS, booted to vphoned with the Minimal preset and 2.17.1 builds (2026-11-13 and 14). See [the cryptex notes](../../../Research/Firmware/trusted_darwinos_cryptexes.md).

## Other iPhone models

| Host | iPhone restore IPSW | PCC/cloudOS IPSW | Observed result |
| --- | --- | --- | --- |
| Mac17,9 (M5 Pro) 27.0.1 | `18,1_26.6.2_23G90` (iPhone 17 Pro) | `26.4-23E5207q` | Launchpad `vm create` (2.5.1 local bundle): prepare, patch, restore, CFW, boot to the home screen at 402x874 pt @3x, `model` iPhone18,1, vphoned ping |
| Mac17,9 (M5 Pro) 27.0.1 | `18,2_27.0.1_24A446` (iPhone 17 Pro Max) | `26.4-23E5207q` | **boots** with the `kernel-boot-shared_region_size` patch (2026-10-06, bundle 2.6.0-local.0d5e6f90): `dyld cache mapped system-wide`, 0 panics, vphoned answers as 27.0.1, home screen at 440x956 pt @3x |
| Mac17,7 (M5 Max) 26.4 | `19,2_27.0.1_24A446` (iPhone 18 Pro) | `26.4-23E5207q` | **boots** with integrated ARM64E_X1 compatibility (2026-10-17): clean offline restore, validated root seal, vphoned ping, and Settings, Safari and Calculator launch |

The dyld shared cache of iPhone18,2 on 27.0.1 records a `sharedRegionSize` of `0x185804000`, larger than the `0x180000000` shared region of the cloudOS 26.4 kernel; iPhone17,3's (`0x17D508000`) fits. The `kernel-boot-shared_region_size` patch widens the region to `0x1C0000000`, the largest size under that kernel's own task-map ceilings.

## iPadOS

| Host | iPad restore IPSW | PCC/cloudOS IPSW | Observed result |
| --- | --- | --- | --- |
| Mac17,9 (M5 Pro) 27.0.1 | `iPad16,1,iPad16,2_26.6.2_23G90` | `26.4-23E5207q` | prepare, patch, restore, CFW (2.2.5 helper), boot to the iPadOS home screen at 744x1133 pt @2x, `model` iPad16,1, vphoned ping |
| Mac17,9 (M5 Pro) 27.0.1 | `iPad16,1,iPad16,2_27.0.1_24A446` | `26.4-23E5207q` | Launchpad `vm create --device iPad16,1` from the catalog (2.4.0 bundle): prepare, patch, restore, CFW, boot to the iPadOS home screen at 744x1133 pt @2x, `model` iPad16,1, `ios_version` 27.0.1, vphoned ping |

## iPhone17,3 on iOS 27.0.1

iOS 27.0.1 (24A446) fails its first boot on bundle 2.5.0 and earlier: TXM's selector-24 pre-check rejects every binary at init, and the boot panics with `unexpected SIGKILL of init`. Bundle 2.6.0 was the first to carry a fix, the `txm-boot-precheck_admission` patch, and booted 27.0.1 on `26.4-23E5207q` to vphoned (2026-10-04). See [the research note](../../../Research/Firmware/txm_selector24_cms_gate.md).

`txm-cfw-executable_remap` later replaced that patch. See [the replacement assessment](../../../Research/Firmware/txm_executable_remap.md).

## Earlier reported combinations

An earlier README recorded these pairings. They predate the single-mode flow or lack the same vphoned evidence.

| Host            | iPhone                | CloudOS         |
| --------------- | --------------------- | --------------- |
| Mac16,11 27.0b2 | `17,3_18.6.2_22G100`  | `26.1-23B85`    |
| Mac16,8 26.5.1  | `17,3_26.0_23A341`    | `26.1-23B85`    |
| Mac16,8 26.5.1  | `17,3_26.0.1_23A355`  | `26.1-23B85`    |
| Mac16,12 26.3   | `17,3_26.1_23B85`     | `26.1-23B85`    |
| Mac16,12 26.3   | `17,3_26.3_23D127`    | `26.1-23B85`    |
| Mac16,12 26.3   | `17,3_26.3_23D127`    | `26.3-23D128`   |
| Mac16,12 26.3   | `17,3_26.3.1_23D8133` | `26.3-23D128`   |
| Mac16,11 26.2   | `17,3_26.4_23E246`    | `26.4-23E5207q` |
| Mac16,11 26.2   | `17,3_26.5_23F77`     | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_26.5.2_23F84`   | `26.4-23E5207q` |
| Mac16,6 26.4.1  | `17,3_26.6_23G71`     | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_26.6.1_23G83`   | `26.4-23E5207q` |
| Mac16,6 26.6.1  | `17,3_26.6.2_23G90`   | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_27.0_24A5380h`  | `26.4-23E5207q` |
| Mac16,6 26.4.1  | `17,3_27.0_24A5390f`  | `26.4-23E5207q` |
| Mac16,6 26.6.1  | `17,3_27.0_24A5408d`  | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_27.0_24A5418b`  | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_27.0_24A5424a`  | `26.4-23E5207q` |
| Mac16,11 27.0b2 | `17,3_27.0_24A5430a`  | `26.4-23E5207q` |
| Mac16,6 26.6.1  | `17,3_27.0_24A435`    | `26.4-23E5207q` |

## See also

- [Legacy Versions (Deprecated)](versions.md)
- [Firmware compatibility](../firmware/compatibility.md)
