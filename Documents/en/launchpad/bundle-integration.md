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

- Keep the bundle intact and launch `Contents/MacOS/vphone-cli` as a process. The bundle is a container for executables and resources, not a macOS app or a dynamically loaded plug-in. The CLI locates its companions `vphone-hv` and `vphone-vm` by resolving its own executable path.
- Install and update the whole bundle as one versioned unit. Do not rewrite a signed binary in place.
- `vphone-hv`, the default backend, needs no AMFI admission. Only the PV=3 backend does: when `vphone-vm` changes, its cdhash changes, so arrange AMFI admission for the new build before launching a PV=3 machine.
- Your application owns download, release verification, host authorization, installation and update policy. Developer Tools access and AMFI authorization (PV=3 only) are separate host decisions.
- The VM library and caches stay outside `VPhone.bundle`, under `~/.vphone` by default. Host-side VM outputs use mode `0777` so a separate workstation process can access them, including after a root-run create. Guest filesystem permissions inside `Disk.img` keep their own semantics.

## Bundle contents

| Path | Role |
| --- | --- |
| `Contents/MacOS/vphone-cli` | Unentitled command entry point |
| `Contents/MacOS/vphone-hv` | Default Full-SIP `Hypervisor.framework` VMM; public `com.apple.security.hypervisor` entitlement only |
| `Contents/MacOS/vphone-vm` | Optional PV=3 advanced research VM and window process; private virtualization entitlements |
| `Contents/MacOS/vphone-escalator` | AMFI allowlist tool for the current `vphone-vm` cdhash, used only by the PV=3 backend |
| `Contents/MacOS/libswiftCompatibilitySpan.vphone.dylib` | Swift back-deployment library for `vphone-vm` on macOS 15 |
| `Contents/Resources/guest-resources/vphoned` | Pre-signed guest daemon with its own entitlements; the bundle contains no unsigned copy |
| `Contents/Resources/guest-resources/*.dylib` | Guest libraries: launchd hook, SystemHook, camera hooks, the GPU compiler plugin, and the fixes and device adapters listed in [`VPhoneGuestComponents`](../../../VPhoneGuestComponents/README.md) |
| `Contents/Resources/guest-resources/*.plist` | Guest launch daemon configuration, camera hook and MISFix filters |
| `Contents/Resources` | Localized strings; no signing script or entitlement file is shipped |

`Contents/MacOS` holds only programs that run on the Mac. `guest-resources` holds only files installed into the guest, and every Mach-O in it is built for iOS. `ValidateBundle.sh` enforces both rules.

## Signing

All executable payloads use ad hoc code signatures. Only the child processes that need them carry private entitlements. The bundle has no `CFBundleExecutable`, app launcher, SMJobBless helper, installer, password prompt, or automatic root acquisition.

## Privacy permissions

macOS asks for a privacy permission (microphone, location) on behalf of the responsible process and ties the grant to that process's code signature.

- If you start `vphone-cli` with responsibility disclaimed, it becomes the responsible process for `vphone-hv` or `vphone-vm`. It is signed ad hoc, so each new bundle build is asked again.
- If you start `vphone-cli` as an ordinary child of a process with a stable signature, without disclaiming responsibility, the permission is asked once.

Launchpad does the second with `vphone-launchpad-launcher`, which it carries in its own `Contents/MacOS`. macOS attributes a tool there to the enclosing app, so the prompt, the usage description and the grant are the app's. Under the hardened runtime the app's main executable must carry the matching resource entitlement (`com.apple.security.device.audio-input`, `com.apple.security.personal-information.location`); without it macOS refuses the request without asking.

## Version compatibility

Launchpad accepts only a bundle from its own series, the first two numbers of the version. `VPhoneLaunchpadNames.isCompatibleBundleVersion` (in [`VPhoneLaunchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift`](../../../VPhoneLaunchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift)) compares a bundle version with Launchpad's own version; there is no separate minimum. Launchpad 3.0.y accepts every bundle 3.0.x and refuses 2.x and 3.1 or later. Patch releases within a series stay interchangeable in both directions. A change to anything Launchpad relies on in the bundle (`vphone-cli` arguments or output, `vphone-escalator`, the bundle layout or receipt) needs a new minor version, which starts a new series.

## See also

- [Core Bundles and local builds](core-bundles.md)
- [Launchpad command line](launchpad-cli.md)
- [Host setup](../get-started/host-setup.md)
