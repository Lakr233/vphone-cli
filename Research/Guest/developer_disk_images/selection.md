[Developer disk images on virtual guests](../developer_disk_images.md)

# How the host chooses a DDI

There are three separate choices: platform/variant, compatible developer-tool
contents, and the installation protocol/build identity.

1. **Platform and variant.** Olive reports tvOS, so CoreDevice searches for a
   tvOS DDI and selects the customer/public variant. It does not require an
   `AudioAccessory5,1`-named DDI directory. The observed choice works despite
   `reality=virtual` and the tvOS restore metadata listing Apple TVs rather
   than HomePods.
2. **Host content compatibility.** `version.plist` supplies Platform, Variant,
   ProductBuildVersion and ProjectMetadata. CoreDevice exposes content
   compatibility, usability and its version-check policy. The installed
   iOS/tvOS/watchOS/xrOS DDIs all report build 27B48, CoreDevice 651.31,
   `contentIsCompatible=true` and `isUsable=true` on this host. This selection
   compares developer-tool content; it is not an exact match to the guest's
   firmware build 24K120.
3. **Protocol and identity.** On this tvOS 27.2 guest, CoreDevice explicitly
   chooses its >=27 cryptex path. The expanded BuildManifest identifies
   `tvOS Customer Developer Disk Image Cryptex`. This uses a generic Cryptex1
   identity, rather than the AP board/chip identity of a PersonalizedDMG.

The framework implements `DeveloperDiskImage.bestAvailableDDI`,
`matchingDDIs`, `DDIMetadata.isUsableAndNotOlder` and project-metadata
comparison. Static inspection confirms candidate validation and unusable/old
DDI rejection paths. The complete ranking and tie-breaking algorithm was not
reconstructed; none is needed to establish the actual choice on Olive.

The expanded installed store is `/Library/Developer/DeveloperDiskImages`.
The updater can also consume candidates from the selected Xcode, user-supplied
directories and `/Library/Developer/CoreDevice/CandidateDDIs`. On this host
the latter contains the platform DDI containers. Use the updater rather than
editing the installed root-owned store by hand:

```zsh
xcode-select -p
xcrun devicectl list preferredDDI --verbose
xcrun devicectl help manage ddis update
```

`preferredDDI` without a platform also reports absent macOS/rtKitOS DDIs on
this host. Those warnings are unrelated to Olive's usable tvOS choice.

## Personalized images versus cryptex images

| Route | Selection/signing | Guest operation |
| --- | --- | --- |
| Legacy Developer image | Image plus detached signature | mobile image mounter |
| PersonalizedDMG | AP chip/board/security domain, device identifiers and DDI nonce; AP IM4M | Upload image; MountImage with trust cache and image info |
| Cryptex DDI | Generic Cryptex1 identity, product class, UDID and cryptex nonce; Cryptex1 ticket | Remote cryptex install with image, IM4M, trust cache, info and volume root hash |

The installed iOS manifest does contain AP chip `0xfe01`, board `0x90`,
`ComputeModule14,2` / `vresearch101ap`. It does not follow that every virtual
board can use that AP identity, or that a tvOS PDI has the same coverage.
The generic Cryptex1 identities omit AP chip/board fields: they use chip
`0xff10` and product classes `0xf2` iOS, `0xf3` watchOS, `0xf4` tvOS and
`0xf5` xrOS. Olive's successful ticket demonstrates the practical difference.

Open-source implementations corroborate the protocol split:

- [libimobiledevice's image mounter](https://github.com/libimobiledevice/libimobiledevice/blob/master/tools/ideviceimagemounter.c)
  queries personalization identifiers/nonces, selects an AP build identity,
  requests the ticket, uploads the image and supplies its trust cache.
- [pymobiledevice3's cryptex client](https://github.com/doronz88/pymobiledevice3/blob/master/pymobiledevice3/services/cryptexd.py)
  uses `com.apple.security.cryptexd.remote` over RSD/RemoteXPC and transfers the
  five assets. Its Xcode-compatible request uses image index 10 and nonce
  domain handle 4. That nonce is distinct from the PDI nonce.
- [Its TSS builder](https://github.com/doronz88/pymobiledevice3/blob/master/pymobiledevice3/restore/tss.py)
  constructs the Cryptex1 ticket request. The generic DMG is authenticated
  through the volume root hash; it is not itself an individually personalized
  AP image.

These are protocol references, not proposed runtime dependencies. No Python
was executed or added. Do not extrapolate the host's automatic >=27 policy to
all older releases: direct cryptex tooling has its own version requirements.
