# VPhone bundle integration

This page is for anyone building an application that ships or drives `VPhone.bundle`, as `vphone-launchpad` does. It describes what the bundle contains and what the integrating application is responsible for.

## Build and validate

```sh
xcodebuild -workspace VPhone.xcworkspace -scheme VPhone \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/XcodeBundle build
```

The `VPhone` scheme produces `VPhone.bundle`, and `ValidateBundle.sh` checks it as part of the build.

## How to integrate

- Keep the bundle intact and launch `Contents/MacOS/vphone-cli` as a process. The bundle is a container for executables and resources, not a macOS app or a dynamically loaded plug-in. The CLI locates its companion `vphone-hv` by resolving its own executable path.
- Install and update the whole bundle as one versioned unit. Do not rewrite a signed binary in place.
- Your application owns download, release verification, host authorization, installation and update policy. Developer Tools access is a separate host decision.
- The VM library and caches stay outside `VPhone.bundle`, under `~/.vphone` by default. Host-side VM outputs use mode `0777` so a separate workstation process can access them, including after a root-run create. Guest filesystem permissions inside `Disk.img` keep their own semantics.

## Bundle contents

| Path | Role |
| --- | --- |
| `Contents/MacOS/vphone-cli` | Unentitled command entry point |
| `Contents/MacOS/vphone-hv` | VM and window process on `Hypervisor.framework`; public `com.apple.security.hypervisor` entitlement only |
| `Contents/MacOS/libswiftCompatibilitySpan.vphone.dylib` | Swift back-deployment library for `vphone-hv` on macOS 15 |
| `Contents/MacOS/libvphone-kmutil-shim.dylib` | Inserted into the ad hoc signed `kmutil` that links a kernelcache mix without root |
| `Contents/Frameworks/VPhonePatchKit.framework` | The patch API that `vphone-cli` and imported patch sets link against |
| `Contents/Helpers/VPhoneLocation.app` | Asks macOS for the Mac's location and hands it to the guest |
| `Contents/Resources/OpenAVB/OpenAVB.bin`, `Contents/Resources/OpenSEP/OpenSEP.bin` | The boot ROM and SEP ROM every machine starts from |
| `Contents/Resources/guest-resources/vphoned` | Pre-signed guest daemon with its own entitlements, with `vphoned-tvos`, `vphoned-watchos` and `vphoned-visionos` beside it; the bundle contains no unsigned copy |
| `Contents/Resources/guest-resources/*.dylib` | Guest libraries: launchd hook, SystemHook, camera hooks, the GPU compiler plugin, and the fixes and device adapters listed in [`VPhoneGuestComponents`](../../../VPhoneGuestComponents/README.md) |
| `Contents/Resources/guest-resources/*.plist` | Guest launch daemon configuration, camera hook and MISFix filters |
| `Contents/Resources` | Localized strings and licenses; no signing script or entitlement file is shipped |

`Contents/MacOS` holds only programs that run on the Mac. `guest-resources` holds only files installed into the guest, and every Mach-O in it is built for iOS. `ValidateBundle.sh` enforces both rules.

## Signing

All executable payloads use ad hoc code signatures and are intentionally not submitted for Apple notarization: `VPhone.bundle` contains code that modifies firmware and guest system components, which is prone to antivirus false positives when uploaded for notarization. `vphone-hv` carries the public `com.apple.security.hypervisor` entitlement and `vphoned` its own guest entitlements; no host program carries a private entitlement. The bundle has no `CFBundleExecutable`, app launcher, SMJobBless helper, installer, password prompt, or automatic root acquisition.

Because `VPhone.bundle` stays ad hoc signed, `vphone-launchpad` keeps its `SMJobBless` helper and root-owned bundle store so `vphone-launchpad-launcher` can trust the bundle path before sharing Launchpad's privacy permissions. If you want a completely `sudo`-less setup with no helper or administrator prompt, invoke `VPhone.bundle/Contents/MacOS/vphone-cli` directly instead of going through Launchpad.

## Privacy permissions

macOS asks for a privacy permission (microphone, location) on behalf of the responsible process and ties the grant to that process's code signature.

- If you start `vphone-cli` with responsibility disclaimed, it becomes the responsible process for `vphone-hv`. It is signed ad hoc, so each new bundle build is asked again.
- If you start `vphone-cli` as an ordinary child of a process with a stable signature, without disclaiming responsibility, the permission is asked once.

Launchpad does the second with `vphone-launchpad-launcher`, which it carries in its own `Contents/MacOS`. macOS attributes a tool there to the enclosing app, so the prompt, the usage description and the grant are the app's. Under the hardened runtime the app's main executable must carry the matching resource entitlement (`com.apple.security.device.audio-input`, `com.apple.security.personal-information.location`); without it macOS refuses the request without asking.

## Version compatibility

Launchpad accepts only a bundle from its own series, the first two numbers of the version. `VPhoneLaunchpadNames.isCompatibleBundleVersion` (in [`VPhoneLaunchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift`](../../../VPhoneLaunchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift)) compares a bundle version with Launchpad's own version; there is no separate minimum. Launchpad 3.0.y accepts every bundle 3.0.x and refuses 2.x and 3.1 or later. Patch releases within a series stay interchangeable in both directions. A change to anything Launchpad relies on in the bundle (`vphone-cli` arguments or output, the bundle layout or receipt) needs a new minor version, which starts a new series.

## See also

- [Core Bundles and local builds](core-bundles.md)
- [Launchpad command line](launchpad-cli.md)
- [Host setup](../get-started/host-setup.md)
