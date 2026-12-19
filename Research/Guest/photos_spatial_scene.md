# Photos Spatial Scene and precompiled ANE models

**Spatial Scene is still blocked in the reported configurations.** The
trimmed service profile disables ModelManager unless the apply keeps it.
Neither guest in
[#1002](https://github.com/Lakr233/vphone-cli/issues/1002) successfully
loaded both precompiled models. The runtime observations below come from
that report on an M5 Pro running macOS 26.7.3.

## Keeping ModelManager

Photos looks up `com.apple.modelmanager` to resolve its
`SpatialPhotosRelive` assets. The iOS 27.0.1 guest reported ModelManager
error 1008 when the [trimmed profile](service_trimming.md) disabled
`com.apple.modelmanagerd`. List version 5 kept the job on both iOS 26 and
27. List version 6 trims it again by default. Pass
`com.apple.modelmanagerd` in `allow` to keep it. An independent launchd
disable override, one the profile does not own, is left alone.

For a trimmed guest, check `services.profile` after updating vphoned.
The top-level `list_version` describes the running daemon. The version in
`record` describes the last apply. To keep the job, call
`services.profile.apply` with `profile` set to `trimmed`, `force` set to
`true`, the recorded `groups` and `extra` (as `disable`), and `allow` set
to the recorded allow list plus `com.apple.modelmanagerd`. Guest System →
Trimmed → Apply sends the recorded groups, allow and extra again. When the
record's list version differs from the daemon's, that Apply is available
on an already trimmed guest, so the new default can be taken without
dropping those choices. A version 5 record that no longer owns the job
disables it on that apply unless `allow` names it. Check `enabled`,
`disabled` and `failed`, then restart the guest. Verify that the service
lookup succeeds on demand. An idle daemon need not have a running process.

## Other failure points

| Stage | Evidence in the report | What the repository controls |
| --- | --- | --- |
| Secure MobileAsset | iOS 26.6.2 (23G90) personalized and mounted the asset. On 27.0.1 (24A446), `mobileassetd` reported 6535 and 102. AppleImage4 could not resolve `c1ma` handle 5 while generating a nonce proposal. | The restore code reads `RequiresNonceSlot` and writes `anid` for LLB and `snid` for SEP stages in `MobileRestoreCore/Firmware/Images/img4.c`. Neither field registers a runtime MobileAsset slot. The [darwinOS cryptex installer](../Firmware/trusted_darwinos_cryptexes.md) handles a separate workflow. |
| Guest precompiled input | The guest ANE client refused the roughly 24 MB field-of-view model with `hwxTransferSupported=0`. | The guest framework decides whether it supports precompiled input. The existing TextRecognition path supplies matching MIL sources and weights. The reported Photos assets contain only HWX and an empty weights file. |
| Large model transfer | The 388,087,808-byte predictor reached the host in two chunks on 26.6.2. On 27.0.1 the client reported `0xe00002c2` (`kIOReturnBadArgument`) above its 200 MiB threshold. | `VPhoneVirtualMachine.swift` attaches `_VZMacNeuralEngineDeviceConfiguration`. Apple's client and VirtIO device implement the transfer. vphoned's HTTP file stream uses a separate socket device. The error alone does not identify the invalid argument. |
| Host admission | For a forwarded HWX, host `AppleH16ANEInterface` logged failed vnode trust and program signature checks, then `0xe00002e2` (`kIOReturnNotPermitted`). | The host cache file belongs to Apple's paravirtual ANE implementation. No code in the VM launcher hands the host ANE a trusted asset reference. |

The reporter found no embedded signature on the HWX. The evidence is
consistent with losing the guest's authenticated Cryptex mount context when
the host writes a new cache file. Byte equality alone cannot establish that
context on a different vnode. A working implementation would need a host
path that independently authenticates the asset or a supported way for the
host to verify its provenance. Neither the current integration nor Apple's
[documented VM configuration](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration)
exposes such a handoff. Keep normal personalization, precompiled-input
eligibility and host verification intact.

## Comparing the firmware pairings

Both reported guests used cloudOS 26.4 beta (23E5207q). At `178d1e2a`,
`VPhoneFirmwareCatalog` pairs iPhone17,3 on iOS 27.0.1, 27.2 and 27.3
with cloudOS 27.2 (24B115). Its `27.2_24B119` recipe takes the first
available kext from the base, then the 26.4 vphone600 donor. Its list
includes both AppleImage4 and AppleVirtIONeuralEngineDevice. Changing
the base alone does not establish the version of every driver.

The `symbols.json.gz` maps under
`VPhoneExecutable/VPhoneVirtualization/Resources/kernelcache_recipes` list
the nonce proposal API in both original images. The following addresses
are unslid. Neither map establishes which slots the running guest can resolve.

| Recipe and image | Symbol | Address in that map |
| --- | --- | --- |
| `donors/vphone600_26.4_23E5207q`, `kernelcache.release.vphone600` | `_image4_environment_generate_nonce_proposal` | `0xfffffe0007bf5d0c` |
| Same donor | `_AppleVirtIONeuralEngineDeviceVersionString` | `0xfffffe000728e7c8` |
| `bases/27.2_24B119`, `kernelcache.release.vresearch101` | `_image4_environment_generate_nonce_proposal` | `0xfffffe0007d1dfec` |

For a controlled retest, keep the Mac, device, guest build (24A446),
service profile and asset versions fixed. Compare clean guests using the
reported and current cloudOS pairings. Record the actual kernel UUID and
driver versions for each. Use 23G90 as the personalization control.

1. Confirm a native secure asset mount and successful ModelManager lookup.
   Record any nonce failure separately from a catalog or XPC error.
2. Check whether the guest accepts each model unchanged. If it refuses
   precompiled input, mark subsequent stages untested for that model.
3. For accepted inputs, compare the small model and the predictor. Check
   for completion of both predictor chunks before attributing a failure to
   host admission.
4. Confirm successful host program creation for both models and render a
   Spatial Scene in Photos. A ready catalog entry or a complete cache file
   alone is insufficient.
