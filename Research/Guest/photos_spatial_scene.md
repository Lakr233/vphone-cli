# Photos Spatial Scene and precompiled ANE models

**Spatial Scene (`com.apple.MobileAsset.UAF.Photos.SpatialPhotosRelive`) cannot
execute its precompiled `.hwx`-only ANE models under `vphone-cli` 3.x (`vphone-hv`
with SIP enabled) or over unauthenticated host cache copies.** Both guest-kernel
iOS 27 compatibility blockers reported in
[#1002](https://github.com/Lakr233/vphone-cli/issues/1002) — `AppleImage4`
`c1ma` nonce-slot resolution on `cloudOS 26.4` kernels and `AppleVirtIONeuralEngineDevice`
selector-22 chunked transfers above 200 MiB — are root-caused and patched in
`KernelCustomFirmwarePatcher` (`kernel-cfw-image4_cryptex1_vma2` and
`kernel-cfw-virtio_ane_chunking`). The precompiled `.hwx` execution boundary
itself is a host macOS entitlement and Cryptex vnode-trust requirement.

The initial runtime observations below came from the reporter's 2.x
`Virtualization.framework` guests on an M5 Pro running macOS 26.7.3, followed by
binary analysis against `cloudOS 26.4` (`23E5207q`), `cloudOS 27.2` (`24B115` /
`27.2_24B119`), iOS/macOS 27 `AppleNeuralEngine.framework`, and Apple's public
Pallas `SpatialPhotosRelive` asset catalog.

## Keeping ModelManager

Photos looks up `com.apple.modelmanager` to resolve its
`SpatialPhotosRelive` assets. The iOS 27.0.1 guest reported ModelManager
error 1008 when the [trimmed profile](service_trimming.md) disabled
`com.apple.modelmanagerd`. The default trimmed profile disables
`com.apple.modelmanagerd` on both iOS 26 and 27; pass
`com.apple.modelmanagerd` in `allow` to keep it. An independent launchd
disable override, one the profile does not own, is left alone.

For a trimmed guest, check `services.profile` first. The top-level
`list_version` describes the running daemon, and the version in `record`
describes the last apply. To keep ModelManager, call
`services.profile.apply` with `profile` set to `trimmed`, `force` set to
`true`, the recorded `groups`, any non-empty recorded `extra` (as
`disable`), and `allow` set to the recorded allow list plus
`com.apple.modelmanagerd`. Launchpad's Guest System → Trimmed → Apply
preserves the recorded groups, allow and extra (omitting `disable` when
`extra` is empty), and becomes available on an already trimmed guest
whenever the daemon's list version differs from the record. Check
`enabled`, `disabled` and `failed`, then restart the guest. Verify that
the service lookup succeeds on demand. An idle daemon need not have a
running process.

## Root causes and status across the four stages

| Stage | Symptom in #1002 | Root cause | Repository status |
| --- | --- | --- | --- |
| Secure MobileAsset personalization (iOS 27 on `cloudOS 26.4`) | iOS 26.6.2 (`23G90`) personalized and mounted the asset. On 27.0.1 (`24A446`) over `cloudOS 26.4`, `mobileassetd` failed with `SecureUnableToPersonalize(6535)` / `SecureMobileAssetErrorDomain Code=102` and `AppleImage4: failed to resolve nonce slot handle: fourcc = c1ma, handle = 0x5`. | `26.4` `AppleImage4.kext` already defines all five nonce slots (including `handle = 0x5`, `'vnum'`) on `CHIP_CRYPTEX1_MOBILE_ASSET_VMA2` and `CHIP_CRYPTEX1_MOBILE_ASSET_DFU_VMA2`, but tags them `'c1av'` / `'c1dv'`. iOS 27 `libimg4` and `27.2` `AppleImage4.kext` unified VMA2 with AP as `'c1ma'` / `'c1md'`. | **Fixed** natively on `cloudOS 27.2` (`27.2_24B119`), and fixed for `cloudOS 26.4` kernels by `kernel-cfw-image4_cryptex1_vma2` (`KernelCustomFirmwarePatchImage4Cryptex1.swift`). |
| Large model chunked transfer (`> 200 MiB`) | The 388,087,808-byte predictor reached the host in two chunks on 26.6.2, but failed with `0xe00002c2` (`kIOReturnBadArgument`) on iOS 27. | Both `cloudOS 26.4` and `27.2_24B119` carry the `26.4` `vphone600` donor `AppleVirtIONeuralEngineDevice.kext` (`cloudOS 27.2` ships none). Selector `22` (`0x16`, `sChunking`) enforces `checkStructureInputSize == 0x1c8`, whereas iOS 27's `_ANEVirtualClient` doubled `genericFileName` (`+0x21`) from `char[0x100]` to `char[0x200]` (`0x2c8` total, shifting `csIdentity` `+0x121 → +0x221` and `overWriteFileName` `+0x1a1 → +0x2a1`). | **Fixed** across both `26.4` and `27.2_24B119` kernelcaches by `kernel-cfw-virtio_ane_chunking` (`KernelCustomFirmwarePatchVirtioANEChunking.swift`). |
| Precompiled `.hwx`-only asset format | Guest ANE client refused the ~24 MB FoV model (`hwxTransferSupported=0`); assets contain only `model.hwx` and an empty `weight.bin`. | Every Pallas `SpatialPhotosRelive` variant — including macOS `.generic` (`com.apple.photos.spatialphotosrelive.fov.main.generic`, which unpacks an `H17S` Cryptex DMG) — ships only unsigned precompiled `0xbeefface` ANE `.hwx` binaries with 0-byte `weight.bin` and no `model.mil`. Unlike `TextRecognition` (`CustomFirmwareTextRecognitionModels`), there is no MIL graph to recompile or fall back to GPU/CPU. | **Unchanged by design.** No MIL source exists in Apple's catalog to substitute. |
| Host ANE / ModelManager admission (3.x `vphone-hv` and 2.x VZ) | On 2.x VZ, host `AppleH16ANEInterface` rejected forwarded `.hwx` copies under `/var/folders/...` with `0xe00002e2` (`kIOReturnNotPermitted`). On 3.x `vphone-hv`, no paravirtual ANE device is attached (`ane-disabled=1`). | See [Host ANE and 3.x `vphone-hv` boundaries](#host-ane-and-3x-vphone-hv-boundaries) below. | **Blocked by host macOS SIP, entitlement, and Cryptex trust boundaries.** |

## iOS 27 `AppleImage4` `c1ma` / `c1md` nonce slots

Inspecting `AppleImage4.kext` from `vphone600_26.4_23E5207q` (`26.4`),
`26.6_23G71` (`26.6`), and `27.2_24B119` (`27.2`) explains why `mobileassetd`
failed only on iOS/iPadOS 27 userlands paired with a pre-27 kernel:

- In `26.4` and `26.6`, `__DATA_CONST` contains separate AP and VMA2 Cryptex1
  MobileAsset chip descriptors:
  - `CHIP_CRYPTEX1_MOBILE_ASSET` (`'c1ma'`) / `CHIP_CRYPTEX1_MOBILE_ASSET_DFU` (`'c1md'`)
  - `CHIP_CRYPTEX1_MOBILE_ASSET_VMA2` (`'c1av'`, `0x63316176`) → `+0x50` points to
    `CHIP_CRYPTEX1_MOBILE_ASSET_DFU_VMA2` (`'c1dv'`, `0x63316476`, `+0x50 == NULL`)
  - Both VMA2 descriptors already carry all five nonce-slot handles (including
    `handle = 0x5`, `'vnum'`), matching `27.2`.
- In `27.2`, Apple kept the `CHIP_CRYPTEX1_MOBILE_ASSET_VMA2` and
  `CHIP_CRYPTEX1_MOBILE_ASSET_DFU_VMA2` descriptors but changed their FourCC tags
  at `+0x00` to `'c1ma'` (`0x63316d61`) and `'c1md'` (`0x63316d64`), matching
  what iOS 27's `libimg4` passes into `image4_environment_generate_nonce_proposal()`.

`kernel-cfw-image4_cryptex1_vma2` (`KernelCustomFirmwarePatchImage4Cryptex1.swift`,
gated on `iOSBase: .major(27), cloudOS: .release(26, 4)` and `applyIOS27 &&
applyIOS27LegacyKernel`) locates both descriptors by exact NUL-bounded name
strings, `ARM64E_KERNEL` plain non-auth chained rebase decoding at `+0x08`,
version `1` at `+0x10`, and the `+0x50` peer link, then rewrites `'c1av' → 'c1ma'`
and `'c1dv' → 'c1md'`. On `cloudOS 27.2` (`27.2_24B119`), the descriptors already
carry `'c1ma'` / `'c1md'` and the patch self-guards with zero edits.

## iOS 27 `AppleVirtIONeuralEngineDevice` selector-22 chunking ABI

The `27.2_24B119` kernelcache recipe lists both `com.apple.security.AppleImage4`
and `com.apple.iokit.AppleVirtIONeuralEngineDevice` in `kexts.txt`, taking the
first available kext from the `27.2` base and then falling back to the `26.4`
`vphone600` donor. Because `cloudOS 27.2` ships `AppleImage4.kext` (27.2) but
does **not** ship `AppleVirtIONeuralEngineDevice.kext`, both `cloudOS 26.4` and
`27.2_24B119` kernelcaches carry the `26.4` `AppleVirtIONeuralEngineDevice.kext`.

In `26.4` `AppleVirtIONeuralEngineDevice.kext`, external method selector `22`
(`0x16`, `AppleVirtIONeuralEngineDeviceUserClient::sChunking` →
`AppleVirtIONeuralEngineDevice::chunking(VirtANEChunkingInStruct *, uint8_t *)`)
validates an exact `0x1c8`-byte (`456`-byte) `VirtANEChunkingInStruct` in
`sMethods[22]` (`scalarIn = 0`, `structIn = 0x1c8`, `scalarOut = 0`,
`structOut = 1`):

| Field | `26.4` kext (`0x1c8`) | iOS 27 `_ANEVirtualClient` (`0x2c8`) |
| --- | --- | --- |
| `chunkSequence` (`int32_t`) | `+0x00` | `+0x00` |
| `ioSIDGenericData` (`uint32_t`) | `+0x04` | `+0x04` |
| `cacheURLIdentifierIOSID` (`uint32_t`) | `+0x08` | `+0x08` |
| `genericDataSize` (`uint64_t`) | `+0x10` | `+0x10` |
| `modelInputPathLength` (`uint64_t`) | `+0x18` | `+0x18` |
| `fileType` (`uint8_t`) | `+0x20` | `+0x20` |
| `genericFileName` | `+0x21` (`char[0x100]`) | `+0x21` (`char[0x200]`) |
| `csIdentity` | `+0x121` (`char[0x80]`) | `+0x221` (`char[0x80]`) |
| `overWriteFileName` | `+0x1a1` (`char[0x20]`) | `+0x2a1` (`char[0x25]`, padded to `0x2c8`) |

All three selector-`0x16` `IOConnectCallMethod` sites in iOS 27
`AppleNeuralEngine.framework` (`_ANEVirtualClient`) pass `inputStructCnt = 0x2c8`
(`712` bytes), so `IOUserClient::externalMethod` immediately returns `0xe00002c2`
(`kIOReturnBadArgument`) whenever a transfer exceeds the `200 MiB` single-surface
threshold. Merely relaxing `checkStructureInputSize` without shifting the string
offsets would read empty bytes from the upper half of `genericFileName` instead
of `csIdentity` and `overWriteFileName`.

`kernel-cfw-virtio_ane_chunking` (`KernelCustomFirmwarePatchVirtioANEChunking.swift`,
gated on `iOSBase: .major(27)` and `applyIOS27` so both `26.4` and `27.2_24B119`
receive it) atomically updates:

1. `sMethods[22].checkStructureInputSize` in `__DATA_CONST`: `0x1c8 → 0x2c8`.
2. `csIdentity` address computation in the chunking dictionary builder
   (anchored via the unique `"chunkSequence"` `ADRP+ADD` xref and verified
   against `add xD, xN, #0x21` for `genericFileName` on the same base register):
   `add xD, xN, #0x121 → #0x221`.
3. `overWriteFileName[0]` non-empty check: `ldrb wT, [xN, #0x1a1] → [xN, #0x2a1]`.
4. `overWriteFileName` address computation: `add xD, xN, #0x1a1 → #0x2a1`.

## Host ANE and 3.x `vphone-hv` boundaries

Even with Secure MobileAsset personalization (`c1ma`) and `> 200 MiB` VirtIO ANE
chunking (`0x2c8`) working on the guest side, precompiled `.hwx`-only
`SpatialPhotosRelive` models remain blocked at the host boundary for three
independent architectural reasons:

1. **No MIL fallback in Apple's catalog.** Every `com.apple.MobileAsset.UAF.Photos.SpatialPhotosRelive`
   variant served by Pallas — including macOS's `.generic` package — contains
   only hardware-specific precompiled `0xbeefface` `model.hwx` binaries (for
   example `UC_PHOTOS_SPATIALPHOTOSRELIVE_FOV_MAIN_GENERIC_GENERIC_H17S_Cryptex.dmg`)
   with a 0-byte `weight.bin` and no `model.mil`. There is no portable graph for
   CoreML GPU/CPU compilation or `CustomFirmwareTextRecognitionModels`-style MIL
   injection.
2. **3.x `vphone-hv` runs under Full SIP with only `com.apple.security.hypervisor`.**
   As documented in [hypervisor paravirtual accelerators and USB](../Host/hypervisor_paravirt_accelerators_and_usb.md),
   `vphone-cli` 3.x does not use `Virtualization.framework`'s private
   `_VZMacNeuralEngineDeviceConfiguration` and does not attach VirtIO ANE
   (`0x1a02106b`; guests boot with `ane-disabled=1`). Direct host ANE access via
   `aned` / `AppleH16ANEInterface` requires private Apple entitlements
   (`com.apple.aned.private.allow`, `com.apple.ane.iokit-user-access`,
   `com.apple.private.ane.privileged-vm-client`), and host `AlchemistService` /
   `modelmanagerd` enforces `com.apple.modelmanager.inference`
   (`ModelCatalog.BundlePolicy` for `com.apple.photos.spatialphotosrelive.main`
   sets `unentitledUseCases: []`, `alwaysAllowUnentitled: false`). An ad-hoc or
   third-party Developer ID binary cannot hold those entitlements with SIP
   enabled.
3. **Host Cryptex vnode trust on forwarded `.hwx` files (2.x VZ).** Even when
   Apple's private `_VZMacNeuralEngineDeviceConfiguration` backend is attached
   (as on 2.x), forwarding a guest `.hwx` copies its bytes into an ordinary host
   file under `/var/folders/...`, stripping the AppleImage4-authenticated Cryptex
   mount provenance. Host `AppleH16ANEInterface::aneVnodeTrustVerification`
   requires either a valid embedded signature or an authenticated Cryptex mount
   vnode, so unsigned `0xbeefface` `.hwx` copies fail with `0xe00002e2`
   (`kIOReturnNotPermitted`). Neither `Virtualization.framework` nor
   `Hypervisor.framework` exposes a supported host-side handoff for guest Cryptex
   vnode provenance. Keep normal personalization, precompiled-input eligibility,
   and host verification intact.

## Unslid reference symbols across firmware pairings

The `symbols.json.gz` maps under
`VPhoneExecutable/VPhoneVirtualization/Resources/kernelcache_recipes` record the
following unslid symbols:

| Recipe and image | Symbol | Unslid address |
| --- | --- | --- |
| `donors/vphone600_26.4_23E5207q`, `kernelcache.release.vphone600` | `_image4_environment_generate_nonce_proposal` | `0xfffffe0007bf5d0c` |
| Same donor | `_AppleVirtIONeuralEngineDeviceVersionString` | `0xfffffe000728e7c8` |
| `bases/27.2_24B119`, `kernelcache.release.vresearch101` | `_image4_environment_generate_nonce_proposal` | `0xfffffe0007d1dfec` |

## Verification checklist for guest-side retesting

When retesting Secure MobileAsset personalization or `> 200 MiB` VirtIO ANE
chunking on an iOS 27 guest:

1. Ensure `com.apple.modelmanagerd` is kept in the guest service profile (not
   disabled by `trimmed`).
2. Confirm `kernel-cfw-image4_cryptex1_vma2` (on `cloudOS 26.4` kernels) or
   native `27.2` `AppleImage4` (`cloudOS 27.2`) resolves `c1ma` nonce slot
   `handle = 0x5` so `mobileassetd` personalizes and mounts Secure MobileAsset
   Cryptexes without error `6535` / `102`.
3. Where a paravirtual ANE backend is attached, confirm `kernel-cfw-virtio_ane_chunking`
   eliminates `0xe00002c2` (`kIOReturnBadArgument`) on selector-22 transfers
   above 200 MiB.
4. Keep host `.hwx` admission failures (`0xe00002e2` on 2.x VZ, or `ane-disabled=1`
   on 3.x `vphone-hv`) tracked separately from guest personalization and
   chunking.
