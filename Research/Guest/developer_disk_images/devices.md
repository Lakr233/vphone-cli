[Developer disk images on virtual guests](../developer_disk_images.md)

# Direct boot, Vision Pro and Apple TV

## Direct-boot DDI identity (2026-12-24)

Direct boot skips iBoot, so the host must supply three four-byte `/chosen`
properties that Apple's DDI path requires:

- `security-domain = 1` matches `vphone_hv_populate_platform_cfg` and the DDI's
  board `0x90`, chip `0xfe01` identity. Without it, `mobile_image_mounter`
  reports `SecurityDomain=0` and CoreDevice fails selection with `0xe800010f`.
- `use-ddi-secure-boot = 1` selects Image4's `CHIP_VMA2` DDI trust root.
  Without it, `MobileStorageMounter` selects `CHIP_AP_SHA2_384`, fails
  certificate trust with Image4 error 80, and mounting returns `0xe8000076`.
- `chip-epoch = 1` supplies the CEPO constraint. Selecting the DDI root alone
  passes certificate trust but fails the missing epoch with Image4 error 2.

The captured iBoot device tree supplies both the DDI flag and epoch. The host
writes all three properties after cached and uncached firmware paths converge.
No guest executable, Apple DDI, signature check or production-mode flag changes.

Cold-boot trials used iOS 26.6.2 (23G90) over cloudOS 26.4 (23E5207q), Xcode
27.3 and Apple's 27C47 DDI. The rebuilt host boots normally, vphoned answers,
`/chosen/security-domain` is four-byte `1`, and the image mounter reports
`SecurityDomain=1`. With all three properties, the commands below mount the
DDI, report compatible, usable Cryptex DDI services, and enumerate processes:

```sh
xcrun devicectl device info ddiServices --device <UDID> --auto-mount-ddis
xcrun devicectl device info processes --device <UDID>
```

On the same guest, cold-booting the host with only `security-domain` reproduces
`0xe8000076`; cold-booting the final fixed host restores both successes.
The full VPhone build and bundle signature verification pass. These runtime
results were obtained on the Fleet integration baseline `e82917d1b` with the
same handoff change. Other OS versions and device kinds were not exercised.

## Vision Pro support (2026-12-23)

A Vision Pro guest (RealityDevice14,1 27.2.1/24N124 over cloudOS 27.2/24B115)
refused the visionOS cryptex DDI for the same reason as the guests below: the
kernel logged a property mismatch at `clas` and cryptexd reported `mount [hdi]`.
visionOS images are signed with class `0xf5`, so the class repair writes that
value for this model. Its cryptexd is arm64e and imports the same `fcntl`,
`xpc_dictionary_get_uint64` and `cryptex_signature_lock_with_sep`, so the same
library serves it. The library is built for tvOS; the install marks its copy
visionOS and signs it again.

With both patches the 27C47 visionOS DDI (27.3.47.0) installs,
`/System/Developer` is mounted and the instruments process list answers. The
staging log shows the until-reboot mapping and the SEP digest fallback here too.
The DDI is gone after a reboot and installs again. Deselecting both restores
cryptexd from its backup and brings `mount [hdi]` back.

## Apple TV 4K support (2026-12-23)

An Apple TV 4K guest (AppleTV14,1 27.0/24J361 over cloudOS 27.2/24B115) refused
the tvOS cryptex DDI the way HomePod did: cryptexd accepted the ticket, then the
kernel's Image4 evaluation of the APFS manifest failed at `clas` and cryptexd
reported `mount [hdi]`. The guest's restored tree has no
`/product/cryptex1-product-class` either, so the kernel reports the iOS `0xf2`.

The two HomePod patches below now also serve arm64e Apple TV guests, and the
`tvos-4k` preset enables them. Neither changed what it writes. With both, the
27C47 tvOS DDI (27.3.47.0) installs, `/System/Developer` is mounted and the
instruments process list answers. The staging log shows the until-reboot mapping
and the SEP digest fallback, so the class repair alone is not enough. As on
HomePod, the DDI is gone after a reboot and installs again. Deselecting both
restores cryptexd from its backup and brings `mount [hdi]` back.

AppleTV18,1 shares the preset and is admitted, but was not run. The Apple TV HD
is excluded: its userland is plain arm64 and the library is arm64e.
