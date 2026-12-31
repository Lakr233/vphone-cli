[Developer disk images on virtual guests](../developer_disk_images.md)

# Direct boot, Vision Pro and Apple TV

## Direct-boot long OS version (2026-12-30)

AppleImage4 reads `IMG4_IDENTIFIER_LOVE` from
`/chosen/manifest-properties/love`. Direct boot omitted that iBoot handoff.
On an iOS 27.1 / 24A94425 guest using the cloudOS 26.4 kernel, CoreDevice's
Cryptex DDI failed with `failed to query expert: p = long os version: 2`,
followed by boot-chain violation, manifest replay denial and APFS root-hash
authentication failure (CoreDevice 12040/12052).

Reveal procedure: in cloudOS 26.4 AppleImage4 349.100.9 (UUID
`631DB4B7-9507-33EA-A7A6-28AAEDAD77F8`), follow the runtime table's string
getter to the `love` key and its property callback. Initialization opens
`/chosen/manifest-properties`; the missing-property return is errno 2.
The original `iBoot-13822.100.791.502.1` publishes manifest properties through
a generic boolean/integer/string enumerator, so searching iBoot for a literal
`love` does not reveal the publisher.

The selected kernel IMG4 already carries `MANB/MANP/love` as an OCTET STRING.
It describes the boot kernel, not the displayed iOS version. On the iOS 27.1
(24A94425) guest over cloudOS 26.4 (23E5207q), a same-VM LOVE-present / absent /
present cold-boot experiment reproduced success / authentication failure /
success with unmodified CoreDevice 699.4 and 27C47. No native image mounter ran
in those trials. The iOS 26.6.2 run below checks compatibility after forwarding;
it does not establish that iOS 26 requires LOVE. The earlier iOS 26.6.2 mount
reported in the next section succeeded before this handoff was added.

The host now reads that property from the **selected kernel file** and writes
its bytes plus a NUL terminator after cached and uncached boot paths converge.
The parser follows the IMG4 → IM4M → MANB → MANP hierarchy, rejects duplicate
properties, malformed lengths/tags and non-string values, and does not search
payloads or certificates for matching text. Raw/IM4P overrides without a
manifest retain their device tree and produce a diagnostic; a neighboring
`kernelcache.img4` is never used as a substitute. Existing sibling properties
are preserved. No firmware instruction, DDI, signature check or preset changes.

Scratch ASan/UBSan tests covered creation, replacement, scope, duplicates,
types, truncation, DER bounds and existing payload extraction. An independent
device-tree comparison preserved all 1,546 (iOS 26) and 1,585 (iOS 27) existing
properties and their template flags. Adding a child can reallocate `/chosen`'s
child array, so boot obtains its `memory-map` pointer only after forwarding.

`make -C VPhoneHypervisor test-manifest-love` retains synthetic DER regression
tests for those parser and forwarding cases, including raw/IM4P/IMG4 payload
loading. It instruments the firmware source with ASan/UBSan and needs no guest,
Apple firmware or Hypervisor entitlement.

The full bundle built from `745dfdb1631a` plus this change passed admission
and deep signature verification. Cold boots of iOS 26.6.2 and 27.1, without
device-tree overrides, read back LOVE, began unmounted, mounted usable 27C47
Cryptex DDI and enumerated processes. The iOS 27 kernel confirmed payload,
manifest and sealed root-hash authentication. These results qualify the
boot-chain handoff; live DDI replacement and USB reconnect readiness are
separate concerns.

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
