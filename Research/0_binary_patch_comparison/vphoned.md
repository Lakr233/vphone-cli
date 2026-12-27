[Patch comparison](../0_binary_patch_comparison.md)

# vphoned and system services

## vphoned system job bootstrap entitlement (2026-12-25)

`VPhoneDaemon.entitlements` adds `com.apple.private.xpc.launchd.system-job-bootstrap`
(true). On an iPhone17,3 iOS 27.3 (24C69) guest, `bootstrap.install` unpacked
Irisin and then `services.load` of
`/var/containers/Bundle/Application/.jbroot-000114514191980C/Library/LaunchDaemons/wiki.qaq.irisind.plist`
failed with launchd status 147, "The specified service did not ship in the
requestor's bundle". The load is sent to the system domain. Stock 27.3
`launchd` requires this entitlement before a root caller may bootstrap a
system job from a path, and returns 147 when the caller lacks it. Stock
27.2.1 `launchd` does not contain the entitlement. The guest `launchd` matches
the stock 27.3 check. The signed `/usr/bin/vphoned` on that guest did not
carry the entitlement. `StageBundle.sh` signs every `vphoned` variant with
this file. After a guest environment update with the entitlement, the same
machine installed Irisin 5.1.13. The following `owngoal-bootstrap-vphone`
install still failed: Fila's postinst calls the bootstrap `launchctl`, which
does not carry this entitlement, and launchd answered 147 again.

## vphoned on iOS 18 (2026-10-23)

the daemon strongly imports Span types
from `@rpath/libswiftCompatibilitySpan.dylib`, but the guest payload omitted
the back-deployment library. The bundle now carries the signed iPhoneOS
library, and the existing vphoned installation steps (both restore-image
injection and full/environment-only CFW install) copy it to
`/usr/lib/vphone/libswiftCompatibilitySpan.dylib`. The iOS daemon gains that
fallback rpath after `/usr/lib/swift`, preserving the system implementation
on iOS 26+. The restore-image trust-cache scan includes the added file.
Bundle admission checks its signature/platform and the daemon's search path.
No new patch, preset, instruction replacement, or version change is needed;
TV/watch daemon payloads are unchanged. This fixes a confirmed missing
dependency; an iOS 18 guest boot still needs runtime validation.

## iOS 27 disabled services (2026-10-13)

`system-jetsamproperties-cfw-disable_allowed` removes every
`DisableAllowed = false` from
`System/Library/LaunchDaemons/com.apple.jetsamproperties.*.plist`. The guest
system set selects it for iOS 27 only; `cfw install` and environment updates
back each file up and restore it when deselected. iOS 27 marks 19 daemons
this way, and launchd loads a marked job whatever its disabled override says
(`force-enabled` in `launchctl print`). launchd reads the file the device
tree's `target-type` names, so every guest but the iPhone17,3 was affected:
the trimmed service profile left five jobs running and a slimmed template's
setup boot failed its check, and the OTA block could not stop
`mobile.softwareupdated`. No executable is patched. On an iPad16,1 24A446
guest the patch took 19 marks out of each of J410 and J411; after it no job
was force-enabled, none of the profile's 144 was loaded, and a slimmed
template built from nothing passed its setup boot. See
[evidence and verification](../Guest/service_trimming.md#ios-27-and-disableallowed).

## Cellular services

The iOS/iPadOS 18+ Guest System patch
`system-apps-cfw-cellular` loads `/usr/lib/libvphonecellular.dylib` across
iOS and iPadOS 18, 26, and 27 for Core Telephony (`CTTelephonyNetworkInfo`
and `CTCellularData`) radio and data-line simulation, SpringBoard status bar
indicators, and the Settings Cellular / Cellular Data page (with voice-line
controls suppressed on iPad). On iPhone and cellular iPad boards (`iPad16,2`,
`iPad15,8`, `iPad15,4`, `iPad15,6`, `iPad16,4`, `iPad16,6`, `iPad17,2`,
`iPad17,4`), simulation is enabled by default with Line 1 on 5G SA (`nr`)
and carrier name `"Carrier"` (`"Carrier 2"` for Line 2); Wi-Fi-only iPads
remain disabled by default. Settings checks cellular data capability at
launch and uses simulated plans and subscription contexts for the native
Cellular page when enabled. The host panel and Settings share line power,
data and voice selections; carrier names are status bar labels. Relaunch
Settings to refresh the root list. The modem, provisioning and network
routing remain unchanged.

`libvphonecellular.dylib` also reads an optional, cosmetic subscriber profile
from `VPhoneCellularSubscriber` in the same mobile preferences domain. The
stored dictionary accepts `phoneNumber`, `label`, `carrierName`, `mcc`, `mnc`,
`isoCountryCode`, `allowsVOIP`, and `line` (1 or 2). The phone number is
limited to 32 characters with ASCII digits and `+ ( ) - space` separators and
at least seven digits; the label and carrier name are limited to 32 characters;
MCC is three digits, MNC is two or three digits, and ISO is two Latin letters.
Missing or invalid fields use neutral ITU test-network defaults (`001` / `01`)
and the user-assigned `zz` country code; the carrier name falls back to the
line's `VPhoneCellularCarriers` value. An empty number keeps the original
no-number behavior.

When the profile line is powered and the simulation is enabled, the hook
constructs synthetic `CTCarrier` objects for every active simulated line in
`CTTelephonyNetworkInfo.serviceSubscriberCellularProviders`; other active lines
use their own display carrier name and the neutral test-network codes.
`subscriberCellularProvider` follows the active data line, then voice line,
then the first active line. Context-scoped `CTTelephonyNetworkInfo` getters and
the `CoreTelephonyClient` hooks answer from the profile only when the supplied
`CTXPCServiceSubscriptionContext` resolves to the profile's line (`slotID` or
the synthetic line UUID); a nil context resolves to the active service. Other
contexts fall through to the original implementation.

Settings obtains the same profile for `CTCellularPlanItem` phone-number fields,
`TPSPhonebookTelephonyController.phoneNumberInfo`, and
`TPSPhonebookController.localizedSubscriptionTelephoneNumber` /
`subscriptionISOCountryCode`; the `TelephonyPreferences` and
`PhonebookTelephonySettings` classes are looked up directly via
`NSClassFromString` after loading those images. My Number is display-only:
`CTPhoneNumberInfo` reports `isEditable = NO` and `isSubscriptionEditable`
returns `NO`. The phone number and carrier are cosmetic labels; no modem, SIM,
calls, SMS, or cellular data are created.

The resolved profile and both carrier names are cached per process, with
synchronous reads limited to initial load and refresh. `libvphonecellular`
reloads the cache when `com.vphone.cellular.changed` fires, both in ordinary
application processes and in Settings.

For example, a synthetic profile can be set with:

```sh
vphone-launchpad-cli guest rpc <vm> settings.set '{
  "domain": "com.apple.backboardd",
  "key": "VPhoneCellularSubscriber",
  "type": "json",
  "value": {
    "phoneNumber": "+1 (555) 010-0199",
    "label": "mobile",
    "carrierName": "Test Carrier",
    "mcc": "001",
    "mnc": "01",
    "isoCountryCode": "zz",
    "allowsVOIP": true,
    "line": 1
  }
}'
```

`cellular.set` posts the notification and refreshes the display carrier; a
profile-only change requires a notification (or relaunch) after cfprefsd has
persisted the preference. The host cellular panel remains unchanged.

## vphoned paravirtual user-client entitlements (2026-11-01)

No binary change. `VPhoneDaemon.entitlements` adds four classes to
`com.apple.security.iokit-user-client-class`, each the research board's
counterpart of a hardware class vphoned already lists:

| Added | Counterpart already listed | An 18.6 binary that lists both |
| --- | --- | --- |
| `AppleParavirtDeviceUserClient` (GPU) | `AGXDeviceUserClient`, `IOGPUDeviceUserClient` | `Setup.app/Setup` |
| `AppleVirtIONeuralEngineDeviceUserClient` | `H11ANEInDirectPathClient` | `Spotlight.app/Spotlight` and ten others |
| `IOSurfaceAcceleratorParavirtClient` (scaler) | `IOSurfaceAcceleratorClient` | none; `backboardd` holds it as an exception |
| `AppleVideoToolboxParavirtualizationUserClient` (image codec) | `AppleJPEGDriverUserClient` | `photosfaced`, `audiomxd`, MediaConversionService's `ImageConversionService` and `VideoConversionService` |

The platform sandbox profile lets an unsandboxed process open an IOKit user
client only when its `iokit-user-client-class` or
`exception.iokit-user-client-class` entitlement names the class. vphoned named
only the hardware classes, so the `minimal` preset, which has none of
`kernel-boot-iouc_macf_gate`, `kernel-boot-iouc_sandbox_gate` and
`kernel-cfw-paravirt_user_clients`, refused it each paravirtual class. On an
iPhone17,3 26.5 23F77 Minimal guest created with the 2.12.2 bundle, each
first call after a boot logged, per call:

| Call | Refused (`IOUC … failed MACF in process pid …, vphoned`) |
| --- | --- |
| `screen.screenshot`, raw `screenshot` | `IOSurfaceAcceleratorParavirtClient` |
| `ui.ocr`, `ui.describe` | `AppleVideoToolboxParavirtualizationUserClient`, then `AppleVirtIONeuralEngineDeviceUserClient` |

The OCR calls read back the JPEG icli writes and run Vision on it. The codec
class is refused before Vision loads its models, while the image is decoded;
the decode falls back to software (Vision logs the 738×1600 image either way),
so the refusal costs no output. With the first three classes a guest created
the same way logged nothing for screenshots and only the codec class for OCR;
with all four it logged no `IOUC` line for vphoned through screenshots,
`ui.ocr` and `ui.describe`. The `minimal` merge copies vphoned with the
signature the bundle build gives it and rebuilds the static trust cache over
the result, so the new cdhash is trusted.
The `standard` preset opens these classes in the kernel and gains nothing
from the entries; on a real device the classes do not exist.

The entries do not make OCR work on that guest. Its text detector,
`TextRecognition.framework/cr_td_model_v3_e5.mlmodelc.bundle`, ships only as
an H17 (Neural Engine) build; Espresso cannot plan it ("Failed to build the
model execution plan … error code: -2", "Could not initialize V3 detector
model"), and icli answers "System text recognition is unavailable on this
device." It does so with and without the Neural Engine class: with it, the
ANE client also logs "Unknown aneSubType" for the paravirtual device.
A test build of icli that retried with `usesCPUOnly` failed the same way;
the framework's other detector build, `cr_td_model_v3_eir`, has a
`model.espresso.net` but no `model.espresso.weights`. An iOS 18.6 22G86
Minimal guest with vphoned's earlier entitlements logs the same detector
error, so OCR did not work on Minimal guests before these entries either.

Not handled: Apple's own binaries. The same 26.5 boot logged `IOUC
AppleVideoToolboxParavirtualizationUserClient failed MACF … Preferences`.
Preferences in 18.6, like 73 of the 74 18.6 binaries that list
`AGXDeviceUserClient`, lists no paravirtual class. Signing those again with
the counterparts added would change Apple binaries, so the guest would no
longer match a device's signatures. `VPhoneSigner` also leaves the
resource-seal slot of an app's main executable empty, and the list of binaries
would differ from one iOS version to the next. `callservicesd` and `nearbyd`,
which are refused `AppleVirtIONeuralEngineDeviceUserClient`, run under sandbox
profiles of their own, which an entitlement does not change.

Checked again on 2026-11-02 with two `minimal` guests that also carried the
other Minimal changes of that week (launch-constraint categories in the static
trust cache, a signed `launchd.plist`, a stock LLB). int-265 (iPhone17,3 26.5
23F77 on cloudOS 23F75, with `--allow llb-boot-boot_args --allow
ibec-boot-boot_args` for a serial log): raw `screenshot`,
`screen.screenshot`, `ui.ocr` and `ui.describe` from vphoned logged no `IOUC`
or `failed sandbox` line for vphoned, where `iphone-265.log`, a 26.5 Minimal
boot with the earlier entitlements, had `IOUC
IOSurfaceAcceleratorParavirtClient failed MACF … vphoned`. Its one `IOUC` line
is `AppleVirtIONeuralEngineDeviceUserClient failed MACF … callservicesd`, an
Apple binary (above). `ui.ocr` still answered "System text recognition is
unavailable on this device." int-186 (iPhone11,6 18.6 22G86) logged no `IOUC`
or `failed sandbox` line for vphoned through the same calls; the 18.6 guests
logged none before the change either.

## vphoned launchd service entitlements (2026-10-20)

`VPhoneDaemon.entitlements` adds `com.apple.private.xpc.service-configure`
and `com.apple.private.xpc.service-attach` (true) for `services.kickstart`.
icli 0.9.1's device regression on iOS 27.0.1 guests found that launchd
refuses kickstart with status 144 unless the caller holds both; icli's own
binary carries them, and a library consumer such as vphoned has to sign
with them itself. Not yet observed on a guest with vphoned:
`services.stop` and `unload` were answered 144 without service-configure,
so whether they now succeed is unverified, and the notes that say so
(`Research/Guest/service_trimming.md`, `GuestServiceProfile`) are left as
they are until a guest shows otherwise.

## vphoned accessibility client entitlements (2026-09-30)

`VPhoneDaemon.entitlements` adds three true booleans:
`com.apple.private.accessibility.inspection`, `com.apple.accessibility.api`,
and `com.apple.private.accessibility.look-me-up-setup`. All 258 existing
upstream 2.2.3 keys and values are preserved, including the USB entitlement
and keychain access groups. No daemon or AX bootstrap code changes.

**Live evidence is from release 2.1.5, not 2.2.3.** Its actual daemon was
re-signed with only these three additions: all 257 original entitlement
values and all 51 file-backed Mach-O sections were unchanged. Strict code
signature verification, bundle validation, and preflight passed.

With identical fresh application lifecycles, the original daemon's tree
query and its alias failed with `-25215`. The re-signed daemon returned
12 nodes for Settings, 23 for Calculator, and 9 for Clock through both tree
routes, with non-null hit-test results. These results repeated after a
second full host-assisted VM boot.

Warm queries can work after another client initializes AX, so they alone
do not establish fresh-client readiness. The three keys were tested
together; each key's individual necessity was not isolated. Upstream
2.2.3 has passed the profile-preservation assertion but has not been
live-tested with this change.

## Opt-in native accessibility hierarchy (2026-09-30)

The opt-in native bridge behind ui.tree with nested:true follows private iOS
attribute 5001 (immediate children) and checks each edge against attribute 5002
(parent) using CFEqual identity. The existing flat interface continues to use
icli's visible-element query; this bridge does not infer ancestry from frames,
labels, identifiers, or the visible-element array. Primary attribute mappings
are in [MCPAXNodeSource.m](https://github.com/witchan/ios-mcp/blob/8f46b68/MCPAXNodeSource.m)
and [MCPAXAttributeBridge.m](https://github.com/witchan/ios-mcp/blob/8f46b68/MCPAXAttributeBridge.m).

An isolated entitled helper on an iOS 27 research VM returned 176 Settings
nodes with 173 matching parent back-references and 3 mismatches, 44 Calculator
nodes with 42 matches and 1 mismatch, and 66 Clock nodes with 65 matches and
no mismatch. Settings and Calculator are explicitly partial. Tests cover
unnamed, offscreen, zero-frame, and frameless structure; live snapshots preserve
unnamed containers and repeated objects through snapshot-local references.
Node, depth, query, and deadline limits
are explicit, and a missing or failed messaging timeout blocks the AX query.
Foreground PID stayed unchanged and accessibility switches were restored for
each helper run. Temporary services were unloaded and their directories removed.
Helper evidence is not an integrated daemon
release or cold-start readiness claim.

Installed-daemon cold-read testing subsequently exposed an initial Settings
snapshot containing only its unavailable root. The native walker now retries
only the first root label copy with error -25215 when this invocation actually
enabled accessibility, after one 400 ms readiness wait. It shares the original
deadline and query budget, preserves the initial error in readiness metadata,
and retains unresolved errors. No child error or action is retried.

After a supported bundle installation and VM restart, the first Settings
CLI read recovered and returned 220 nodes with 217 matching parent checks and
3 disagreements; subsequent reads returned 176. Fresh Calculator returned
44 partial nodes and Clock 66 complete nodes. Flat queries and the nested
alias also worked. These are diagnostic inspection results on that VM,
not full action-cycle performance acceptance or repeat cold-start reliability.

The Release build also reproduced SIGPIPE failures in bundle validation:
early-exiting grep and awk closed their file/vtool producers under pipefail.
Those probes now drain producer output while keeping matching, first-platform
selection, failure propagation, and all signature checks. The full workspace
build and strict signatures then passed.

## vphoned native accessibility element and settings files (2026-11-26)

`VPhoneDaemon/Native/` and `Daemon/` are synchronized folders in the Xcode
project, so the new files are picked up without a project file edit. No guest
binary, patch or entitlement changes: the files build into vphoned.

`vphoned_ax_element.m` and `vphoned_ax_settings.m` back the `ui.element.*`
and `accessibility.get`/`accessibility.set` methods. `vphoned_icli_ax.m`
wraps IcliKit's `icli_ax_elements_json` and `icli_ax_element_at_json` so the
daemon can read SpringBoard's accessibility elements at the Home Screen, where
IcliKit's own helper needs a verified frontmost app. The methods are
documented in `Research/vphoned_http_api.md`, "Element actions and
accessibility settings".

## Optional Settings row hiding (WIP, 2026-10-07)

Two standard-blocked declarations hide Apple Account, Game Center, iCloud and Wallet in Preferences (`system-preferences-exp-root_rows`) and Software Update in GeneralSettingsUI (`dyld-exp-settings_software_update_row`). Until 2026-12-25 both accepted one build, `24A435`, by its digest and image UUID. The witness walk already demands exactly one place for each row, so any build in which it finds them is patched and any other is refused unchanged. The installer uses pristine executable backups and cache undo records with page re-attestation. All five rows passed guest rollback, reapplication and reboot checks. See [research report](../Guest/2026-10-07_reverse-settings-rows-report.md). Broader firmware coverage and bundled deployment remain WIP; no kernel/SEP or runtime hook changes are included.

## Elastic VirtIO memory balloon (`kernel-cfw-virtio_balloon`, 2026-12-10, issue #1005)

`standard` and `experimental` now select `kernel-cfw-virtio_balloon` (blocked
in `tvos`, `tvos-4k`, `homeview`, `homepod-mini` and `visionos`), fixing both
16 KiB `arm64e` page-ratio divisions in `com.apple.driver.AppleVirtIO`
(`AppleVirtIOBalloonMemory::initWithCount` and `removePages`: `0x4000 / PAGE_SIZE`
→ `4`) and adding non-zeroing single-page balloon buffer allocation via unused
`IOOptionBits` bit 31 (`0x80000000`) + conditional `Z_ZERO` clear
(`bic w3, wFlags, wOptions, lsr #29`) at `IOBufferMemoryDescriptor::initWithPhysicalMask`'s
`IOMallocAligned_internal` call site. On the host, `vphone-vm` attaches
`VPhoneVirtioMemoryBalloonDevice` (`VZCustomVirtioDeviceConfiguration`,
`deviceID = 5`, gated on `PatchReceipt.plist` listing
`kernel-cfw-virtio_balloon`), triggers early-boot inflation on `DRIVER_OK`
before `launchd` faults `dyld_shared_cache`, issues single-page
`madvise(pagePtr, 16384, MADV_FREE)` per inflated 16 KiB page to clear Stage-2
`PP_ATTR_MODIFIED` by `ppnum`, and runs a closed-loop watermark controller
over `DispatchSourceMemoryPressure` + `vphoned` `memory.pressure` (`vm config
--memory-min`, `vphone.sock` `{"t":"balloon"}`). Verified across 26.1, 26.4
release, 26.4 research and 27.2 mix kernelcaches, and live on an 8192 MiB
iPadOS 27.0.1 (`24A446`) guest with `--memory-min 4096`: cold-boot
`VirtualMachine.xpc` `ri_phys_footprint` dropped from `8276.01 MiB` to
`4430.25 MiB` (`-3845.76 MiB`), a 2560 MiB dirty guest burst automatically
expanded the target to `4608 MiB` with zero Jetsam kills, and post-burst
settle automatically stepped back to `4096 MiB` (`vm.free_shared` advancing
1:1, zero `kIOReturnUnderflow`). See
[VirtIO memory balloon](../Host/virtio_memory_balloon.md).
