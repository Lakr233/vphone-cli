# Firmware compatibility

Which guest firmware and cloudOS pairings are known to boot. Check it before you pick a release for a new machine, or when a creation fails and you want to know whether the pairing was ever tested. For the results with current bundles only, see [Results with 3.x](#results-with-3x).

To see what the current catalog offers on your Mac, run:

```sh
vphone-cli fw catalog
```

## Tested Environments

Recorded end-to-end runs with the native JB pipeline. Rows without a date, or dated before 2026-12-19, predate 3.0. More results from that time are in [Legacy Firmware Results](../legacy/firmware-results.md).

| Validation | iPhone restore IPSW | PCC/cloudOS IPSW | Observed result |
| --- | --- | --- | --- |
| PR #486 | `17,3_26.6.2_23G90` | `26.4-23E5207q` | JB patches, restore, CFW, boot, vphoned ping |
| PR #486 | `17,3_27.0_24A435` | `26.4-23E5207q` | JB patches, restore, CFW, boot, vphoned ping |
| Launchpad CLI | `17,3_27.3_24C69` | `27.2-24B115` | standard preset (2026-12-16): kernelcache mix on the cloudOS 27.2 seed kernel, restore, CFW, setup, boot, vphoned; Home, Settings, Safari and SplashBoard `type 16` `.ktx` reads checked, with guest screenshots only (also checked on `26.4-23E5207q` with `dyld-boot-iomfb_swapend` and `system-backboardd-boot-wirelessperception_lookup`) |
| Launchpad CLI | `17,3_27.0.1_24A446` | `27.2-24B115` | standard preset (2026-12-01): kernelcache mix on the cloudOS 27.2 seed kernel, restore, CFW, boot, vphoned; 556 type 16 files opened, `files.read` of SplashBoard snapshots; standard preset only |
| Research board | `17,3_26.6_23G71` | `26.6-23G71` | standard and Minimal presets from the CLI, standard from Launchpad (2026-10-20): converted device tree and SEP, kernelcache mix, restore, CFW, boot, vphoned ping |
| Research board | `17,3_26.5_23F77` | `26.5-23F75` | standard preset from the CLI (2026-10-20): GPU driver from a temporary cloudOS restore, kernelcache mix, restore, CFW, boot, vphoned ping |
| Research board | `17,3_26.4_23E246` | `26.4-23E244` | standard preset from the CLI (2026-10-20): GPU driver from a temporary cloudOS restore, kernelcache mix, restore, CFW, boot, vphoned ping |
| Research board | `Apple_Vision_Pro_27.2.1_24N124` | `27.2-24B115` | `visionos` preset from the CLI (2026-12-23): kernelcache mix on the cloudOS 27.2 kernel, restore, CFW, boot, vphoned; Home View in the VM window, clicks and scrolling by dragging in Settings. On cloudOS 26.4 the window stayed empty |
| Research board | `Watch7,18_27.2_24S116` | `27.2-24B115` | `watchos` preset from Launchpad's CLI (2026-11-24): watch kernelcache mix on the cloudOS 27.2 kernel, restore, CFW, boot, vphoned ping |
| Research board | `Watch7,18_26.4_23T240` | `26.4-23E244` | `watchos` preset from the CLI and from Launchpad (2026-10-20): watch kernelcache mix, restore, boot, vphoned ping |
| Research board | `11,6_18.7.2_22H124` | `18.7.2-22H43` | Minimal preset from the CLI (2026-10-21): GPU driver from a temporary cloudOS restore, iOS 18 kernelcache mix linked over ssh by the kmutil of macOS 15.6.1, restore, boot, vphoned ping; screen, lock screen, unlock and home swipes checked. Again on a macOS 27.3.1 host (2026-12-23), where `vphone-cli` got the kmutil of macOS 15.6.1 itself and linked the mix without ssh: restore, boot, vphoned; Setup, Settings and Safari checked |
| Research board | `11,6_18.1_22B83` | `18.1-22B83` | Minimal preset from the CLI (2026-10-21): GPU driver from a temporary cloudOS restore, kernelcache mix linked over ssh by the kmutil of macOS 15.6.1, restore, boot, vphoned; Hello screen, lock screen, unlock and home swipes checked |
| Research board | `11,6_18.5_22F76` | `18.5-22F76` | Minimal preset from the CLI (2026-10-21): GPU driver from a temporary cloudOS restore, kernelcache mix linked over ssh by the kmutil of macOS 15.6.1, restore, boot, vphoned; lock screen, unlock and home swipes checked |
| Research board | `11,6_18.6_22G86` | `18.6-22G86` | standard preset from Launchpad's CLI (2026-10-24): kernelcache mix (cached), restore, CFW, boot, vphoned, Hello screen; Frida 17.24.3 attach, spawn, Interceptor and Stalker with the two Frida patches allowed |

### Which cloudOS to use

Use the cloudOS that `fw catalog` recommends for the release:

| Guest release | cloudOS |
| --- | --- |
| iOS 18.6.2, 26.0 and 26.1 | 26.1 |
| iOS 26.2 | 26.2 |
| iOS 26.3 | 26.3 |
| iOS 26.4 and later, and most other guests | 26.4 beta (`26.4-23E5207q`) |
| iPhone17,3 on iOS 27.0 and later, except the 27.0 betas and RC | 27.2 (`27.2-24B115`) |
| Apple Vision Pro and Apple Watch on 27.2 and later | 27.2 (`27.2-24B115`) |
| Apple Watch on watchOS 26 (26.4 and later) | 26.4 (`26.4-23E244`) |
| HomePod Software 26.5 | 26.5 (`26.5-23F75`) |
| iPhone11,6 | Its own release's |

The 26.4 beta is the newest cloudOS that contains `vphone600ap`, the identity the guest's kernel, SEP and device tree come from, and it needs nothing beyond `vphone-cli`. Three guests need 27.2 instead:

- iOS 27 writes decmpfs `type 16` (LZ4) files, such as SplashBoard snapshots, that the 26.4 kernel cannot open (`EIO`). An iPhone17,3 built on the 26.4 kernel must be rebuilt to read them.
- The window of an Apple Vision Pro on visionOS 27.2 stays empty on cloudOS 26.4.
- An Apple Watch boots only a kernel rebuilt with the watchOS kexts, and there are recipes for the kernels of cloudOS 26.4 (23E244) and 27.2. A later watchOS uses the newest one of its major version.

Every later cloudOS lists only the PCC boards and `vresearch101ap`: `iPhone99,11` is gone from `SupportedProductTypes`, and there is no `kernelcache.*.vphone600`, `sep-firmware.vphone600` or `DeviceTree.vphone600ap`. On such a cloudOS the research board stands in (the Research Board patch set):

- `fw patch` turns the research board's device tree and SEP into vphone600's and rebuilds its kernelcache with the vphone600 virtualization kexts, from a recipe for that kernelcache.
- KDK extraction and the link run as you (`vphone-cli fw kernelcache`), the link with the kmutil the kernelcache was built with. See [the kernelcache recipes](../../../VPhoneExecutable/VPhoneVirtualization/Resources/kernelcache_recipes/README.md) and [Firmware preparation](firmware-preparation.md).
- `fw prepare` refuses a cloudOS that no recipe covers.
- `fw catalog` lists an iPhone release's own cloudOS, the newest one with a recipe that is not newer than the release, beside the recommended one, and Launchpad offers it under **Firmware**.

The Minimal preset on iOS or iPadOS 27 and later does not work on a cloudOS 26 kernel: `fw prepare` and `fw patch` refuse it. Where the catalog has the release's own cloudOS (iPhone, iOS 27.2 and later), Launchpad takes it; otherwise New Machine warns that only the standard preset works. `vphone-cli vm create` keeps the recommended cloudOS, and its refusal names the own cloudOS where there is one.

| cloudOS | `vresearch101ap` | `vphone600ap` | kernelcache recipe |
| --- | --- | --- | --- |
| `26.4-23E5207q` (beta) | yes | yes | not needed |
| `26.4-23E244` | yes | no | yes |
| `26.4.1-23E254` | yes | no | no |
| `26.5-23F75` | yes | no | yes |
| `26.5.2-23F83` | yes | no | no |
| `26.6-23G71` | yes | no | yes |
| `26.6.1-23G82` | yes | no | no |
| `26.7-23H20` | yes | no | yes |
| `27.2-24B115` | yes | no | yes |

cloudOS 26.7 does not work: when it was last tried, the CFW patch `_vm_fault_enter_prepare` found no site in its kernel. It has not booted.

### iOS 18 guests

iOS 18.1 to 18.7.2 run on their own release's cloudOS, with the userland of the iPhone XS family's IPSWs:

- Create them with `vm create --device iPhone11,6`. The Minimal preset is the default; `--preset standard` was checked on 18.6.
- `fw catalog --device iPhone11,6` lists the releases.
- Their kernels are kernel-first, linked on any macOS by the kmutil of macOS 15 (see [Firmware preparation](firmware-preparation.md#the-kmutil-that-links-the-mix)).
- Launchpad offers them as the iPhone XS Max.

18.7.2 has booted with 3.x. The other releases were last checked with 2.x.

### iPhone17,3 on iOS 27.3

iOS 27.3 hands each frame to the display driver in a larger structure, which the kernel of cloudOS 27.2 refuses. `VPhone.bundle` 3.3.0 and newer convert every frame. A machine whose guest environment is older shows a black window until you update it; see [Troubleshooting](../help/troubleshooting.md#the-vm-window-stays-black-on-ios-273).

iOS 27.3.1 uses the same structure and has run with 3.4.6. The 27.4 beta should work, but has not been run.

watchOS, tvOS, visionOS, HomePod Software and HomeView 27.3.1 use it as well. `VPhone.bundle` 3.4.6 and newer convert their frames, and those of the `minimal` preset. An Apple Watch machine, or one with `minimal`, gets this only when you create it again: an update of the guest environment does not change its system files.

### iPhone19 models on cloudOS 27.2

An iPhone19 model on cloudOS 27.2 stays at the Apple logo, with calaccessd and other system services crashing again and again, when its guest environment is from `VPhone.bundle` 3.3.2 or earlier. Update the guest environment with 3.3.3 or newer; the machine keeps its data. The recommended cloudOS 26.4 beta does not have the problem.

Checked with iPhone19,4 on iOS 27.2. The other iPhone19 models have not been run with the repair.

## Results with 3.x

From the release notes of each version. The 3.3.3 and 3.4.0 runs were on Macs with M4 and M1 and macOS 27.3.1; the 3.4.6 runs were on Macs with M4 and macOS 27.3.1. None of these versions was tested on macOS 26 or earlier.

| Guest | Release | Last run with |
| --- | --- | --- |
| iPhone17,3 | iOS 27.3.1 on cloudOS 27.2 | 3.4.6 |
| iPhone17,3 | iOS 26.6.2 | 3.4.6 |
| iPhone19,4 (iPhone Duo) | iOS 27.3.1 | 3.4.6 |
| iPhone19,4 (iPhone Duo) | iOS 27.2 on cloudOS 27.2 | 3.4.0 |
| iPhone19,4 (iPhone Duo) | iOS 27.1 on cloudOS 26.4 | 3.3.3 |
| iPhone17,2 | iOS 26.5 | 3.3.3 |
| iPhone (model not recorded) | iOS 18.6.2, 27.0.1 and 27.2 | 3.3.2 |
| iPad (iPad16,1) | iPadOS 27.3.1 | 3.4.6 |
| Apple TV 4K | tvOS 26.6 | 3.4.0 |
| Apple TV 4K (AppleTV14,1) | tvOS 27.3.1 | 3.4.6 |
| Apple TV HD (AppleTV5,3) | tvOS 26.6.1 | 3.4.6 |
| HomePod mini (AudioAccessory5,1) | HomePod Software 27.3.1 | 3.4.6 |
| HomeView (HomeAccessory17,1) | 27.3.1, setup skipped | 3.4.6 |
| Apple Watch (Watch7,18) | watchOS 27.3.1 on cloudOS 27.2, up to the pairing screen | 3.4.6 |
| Apple Vision Pro | visionOS 27.3.1 on cloudOS 27.2 | 3.4.6 |

## Other iPhone models

Models other than iPhone17,3 are described in [Other iPhone models](iphone-models.md). These were last checked [with 2.x](../legacy/firmware-results.md#other-iphone-models), on cloudOS `26.4-23E5207q`, and have no recorded run with 3.x:

- iPhone18,1 (iPhone 17 Pro) on iOS 26.6.2
- iPhone18,2 (iPhone 17 Pro Max) on iOS 27.0.1
- iPhone19,2 (iPhone 18 Pro) on iOS 27.0.1

### iPhone18,1 and iPhone18,2 on iOS 27

These need the `kernel-boot-shared_region_size` patch ([issue #596](https://github.com/Lakr233/vphone-cli/issues/596), 27.0 and 27.0.1), which the `standard` preset turns on for an iOS 27 base. Their dyld shared cache is larger than the shared region of the cloudOS 26.4 kernel, and the patch widens that region.

Without the patch, `cfw install` refuses such a cache instead of leaving a guest whose launchd panics with `Library not loaded: /usr/lib/libSystem.B.dylib`. Leave the patch on, or use iPhone17,3 for iOS 27, or iOS 26 on these devices.

## iPadOS

iPad guests are described in [iPadOS guests](ipados.md). iPadOS 27.0.1 has run with 3.4.0, and 27.3.1 with 3.4.6. iPad16,1 on iPadOS 26.6.2 with cloudOS `26.4-23E5207q` was last checked [with 2.x](../legacy/firmware-results.md#ipados).

## Apple TV, HomePod and HomeView

The OTAs of tvOS 27.0 (24J361), tvOS 27.2 beta (24K120), tvOS 27.3.1 (24K330) and HomeView Software 27.2 (24V514) compress their payload with LZRAVEN, which only macOS 27 unpacks. On an older Mac, `fw catalog` leaves them out, and naming one is refused before anything is downloaded. The default for `AppleTV14,1` there is tvOS 26.6. HomePod Software, and HomeView Software from 27.3 on, come as IPSWs and do not have this limit.

Apple TV 4K (4th generation), `AppleTV18,1` / `J265AP`, is available for bring-up only, with the tvOS 27.2 beta and tvOS 27.3.1. It requires macOS 27 and the `tvos-4k` preset. It was last checked with 2.x, where it booted to the Language screen; setup was not completed. See the [bring-up notes](../../../Research/Firmware/tvos_support/apple-tv-4k.md).

Older releases, such as HomePod mini on 27.0 and Watch7,18 on watchOS 26.4, were last checked [with 2.x](../legacy/firmware-results.md#macos-2662-hosts).

For the full list of patches and where each applies, see the [patch inventory](../../../Research/0_binary_patch_comparison.md).

## See also

- [Firmware preparation](firmware-preparation.md)
- [Other iPhone models](iphone-models.md)
- [iPadOS guests](ipados.md)
- [Create and run a machine](../machines/create-and-run.md)
- [Legacy Firmware Results (Deprecated)](../legacy/firmware-results.md)
