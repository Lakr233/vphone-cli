[Patch comparison](../0_binary_patch_comparison.md)

# Signing, trust and personal teams

## TXM missing-profile compatibility (2026-11-10)

`txm-cfw-executable_remap` includes `.missing_profile` whenever
`kernel-boot-amfi_trustcache` is enabled, as in standard. The correction
preserves native classification and non-null profile validation while
admitting a type-4 signature whose profile association AMFI skipped.
All required sites must match before records are emitted. Native replay and
complete-image comparisons pass on hash-pinned cloudOS 26.1–26.4 TXMs
(83 tests in eight suites, zero skips); guest launch validation remains
pending. See
[the investigation and validation limits](../Firmware/txm_missing_profile.md).

## The MIS online-authorization patch leaves `standard` (2026-09-30)

No new Apple binary patch. Row 17 (`mis_trust_auth`) is now **off by default**
and renamed `dyld-cfw-mis_trust_auth` → **`dyld-exp-mis_trust_auth`**, which the
naming rule requires: `effect` is `exp` for a patch `standard` leaves off.
Renamed with it: `DyldSharedCacheMISTrustAuthPatcher.patchID` and the
`on(...)` gate in `VPhoneCustomFirmwareInstaller`. The `cfw patch-mis-trust-auth`
verb and the patcher itself are unchanged and still work when the patch is
ticked on.

**What forced it.** On a *pristine* 24A435 cache — `iPhone17,3_27.0_24A435` +
cloudOS `26.4-23E5207q`, first `cfw install` on a fresh VM — the patcher cannot
find its site at all:

    Error: Patch site not found: checkTrustAndAuthorization: the prologue at
    0x22406F814 neither seeds 0xE8008026 nor already reads
    `pacibsp ; mov x0, #0 ; retab` — MIS has been rewritten

and `cfw install` dies there, after the lockdown-mode patch and before
everything that follows. The cache really was pristine: the same log shows a
first-time `maxSlide 0x20000000 -> 0x0` and fresh writes from the lsd, libxpc
and lockdown-mode patchers. So this is **not** the already-patched-anchor case
fixed earlier the same day for 26.x — 24A435's `checkTrustAndAuthorization`
genuinely matches neither shape `locateSite` accepts.

**And the message was wrong.** MIS has *not* been rewritten. Measured on the
pristine 24A435 SystemOS cryptex (`043-70113-702.dmg.aea`, decrypted with
`fw aea-key` + `/usr/bin/aea` and mounted read-only; `cfw patch-mis-trust-auth
--dry-run` against it reproduces the failure verbatim, same VMA):

| | 26.6.2 | 24A435 |
|---|---|---|
| function | `0x1BC6AE364` | `0x22406F814` |
| seed | `mov w21, #0x8026 ; movk w21, #0xe800, lsl #16` @ `+0x4C` | `mov w23, #0x8001 ; movk w23, #0xe800, lsl #16` @ `+0x34` |
| reaches `0xE8008026` | seeded directly, **subtracts** down (`sub w21, w21, #0x2` → `…8024`) | **adds** up, `add w26, w23, #0x25` @ `+0x124` |
| return register | `w21` (the seeded one) | `w26` (derived) |

A whole-image decode of `libmis` (94,984 instructions, `0x224060000`–`0x2240BCC23`)
finds **zero** mov-family instructions with immediate `0x8026` and **zero** raw
`0xE8008026` words: on 24A435 the constant is never written literally at all.
Everything else is as the patcher expects — the naming literal at `0x2240BCC23`
occurs once, has exactly one adrp+add reference (`0x22406FB1C`) and that
reference is inside the function; the nearest preceding `pacibsp` is the
function start itself, and the instruction before it is an unconditional `b`.
So the location routes were right and only `findSeededError` missed.

`findSeededError` now accepts both, and the two are not interchangeable. The
`0x8026` low half stands on its own. The `0x8001` low half is only the bottom of
the MIS error range and proves nothing by itself, so it is accepted only when
the same function also contains an `add w<result>, w<seed>, #imm` that
arithmetically equals `0xE8008026`; the scan stops at the next function's
`pacibsp`. That corroboration is not decoration: the function *preceding*
`checkTrustAndAuthorization` on 24A435 carries the identical
`mov w8, #0x8001 ; movk w8, #0xe800` idiom 18 instructions earlier, which is
also why the seed window stays forward-only from the function start. Matching is
on Capstone-decoded immediates and registers throughout, and nothing new is
written, so no new encoder and no keystone trip.

**A version gate went on the declaration with it.** `experimental` is
`Kind = All`, so without one it would still turn this patch on for a 27 guest
and produce an unbootable VM — and after the matcher fix it would now succeed in
doing so. `applicability` is `iOSBase: .oneOf([.major(18), .major(26)])`. That
is not a preference (a preference belongs in a preset's block list, and
`standard` blocks it too) but the statement `applicability` exists for: applying
it on 27 breaks the guest. An unreadable base satisfies only `.any`, so an
unknown release skips the patch, which is the safe direction.

**Why teaching the patcher the new shape is not, by itself, the answer.** Even
when it applies, this patch stops an iOS 27 guest booting (issue #532:
`TXM [Error]: Errno: selector: 45 | 78` → `dyld[1]: Library not loaded:
/usr/lib/libSystem.B.dylib … (no such file, no dyld cache)` → `initproc failed
to start`). Making it apply on 24A435 without also taking it out of `standard`
would have converted a failed install into a guest that installs and then does
not boot. Both were done, in that order.

**VERIFIED (2026-09-30):** with the patch out of `standard`, `cfw install
test-27.0` completes, and `iPhone17,3_27.0_24A435` + cloudOS `26.4-23E5207q`
**boots clean** — `panicked: false`, vphoned answering 6s after launch,
SpringBoard running (pid 36), `apps.list` returning 264 apps. **Issue #532 is
closed**, and its cause is confirmed to have been this patch rather than
anything else in the 27 install.

**What replaced it.** `libmisfix.dylib` already reaches the same outcome from
userspace, and by the better route — it steers the call rather than forging the
return. `vpWidenedOptions` in `VPhoneGuestComponents/MISFix/MISFixSignature.c`
sets `RespectUppTrustAndAuthorization = kCFBooleanFalse` in the options
dictionary; libmis calls `checkTrustAndAuthorization` only when that flag is
set, so `0xE8008026` is never produced, and because the ordinary success path
still runs, the `info` dictionary (`CdHash`, `Entitlements`, `SignerType`,
`TeamID`, `SigningID`, `ProfileUUID`) is filled for real. No cache page is
written and nothing is re-attested, so there is nothing for TXM to reject.

**The gap this leaves, stated plainly.** `cfw install` injects `libmisfix.dylib`
into `installd` and `misagent` only, so the hook covers *installation*. An app
signed with a **free personal-team** certificate is launched by SpringBoard,
which asks MIS itself and is not hooked, so on a 26.x base that launch can still
hit `0xE8008026` — a regression against the 2026-09-30 on-device validation of
row 17 on 26.6.2. Ad-hoc / `ldid`-signed apps are unaffected either way: they
carry no provisioning profile, so the online-authorization branch is not
reached, and `AllowAdHocSigning` is what they need. Paid-team profiles were
never affected. Closing the SpringBoard gap means injecting the same hook there,
which cannot be done with a load command (SpringBoard's load-command padding at
`0x548` is not free — inserting would overwrite 56 bytes of the first section)
and so has to go through SystemHook's `posix_spawn` interposition.

**Effect on the shipped presets.** `standard` adds `dyld-exp-mis_trust_auth` to
its block list, mirrored in `FirmwarePatchSetCatalog.manualOnlyPatches` via the
new `FirmwarePatchSetCatalog.misTrustAuthPatch`; `The shipped preset plists match
the built-in copies` checks the two agree. `experimental` is `Kind = All` and so
still turns it on, which is correct: that preset is documented as everything the
bundle declares, including patches a 26.4 guest does not survive.

## Flutter AOT executable-remap compatibility

The existing guest SystemHook component has a guarded `vm_remap` fallback for
an observed Flutter AOT callback layout whose returned RX permission disagrees
with the actual read-only destination. The fallback creates a private RW copy,
then changes it to RX; other calls pass through. No kernel patch or protection
policy change is added. See `Research/Guest/flutter_aot_remap_compatibility.md`
for exact guards, failure semantics, reproduction and validation limits.

## Re-sealing through the shared CodeResources (2026-11-05)

No new patch identifier and no new bytes in an Apple binary. Every installer
step that re-seals a guest bundle (`sealGuestBundle`, first reached by the
VirtualAudio patches) ran `codesign -f` on a CodeResources that iOS stores as
one file for every bundle sealing no resources: 6111 hard links on iOS 27.2
24B91020. codesign rewrote it in place, so the plugin's seal landed in all of
them. xpcroleaccountd then refused Instruments' dtsecurity XPC service
(`errSecCSBadResource`, `setup_role_account failed, error 0x4f`), and
DTServiceHub could build no symbolicator: Time Profiler stacks were bare
addresses (issue Lakr233/vphone-cli#824).

**Change.** `sealGuestBundle` gives a hard-linked CodeResources or executable a
file of its own before codesign runs. When the shared CodeResources is no longer
Apple's seal and the bundle's original executable (`.bak`) was signed over that
seal (CodeDirectory special slot 3), the installer writes Apple's seal back
through every link. The seal is rebuilt by `CustomFirmwareBundleSeal`, byte for
byte the shipped file (18.6.2 and 27.2 checked). A damaged guest is repaired by
the next install or Update Guest Environment that reaches the VirtualAudio
step.

**Reveal and validation.** `Research/Guest/instruments_symbolication.md`.

## Local pairing connections in remotepairingdeviced

`system-remotepairingdeviced-cfw-local_connections` permits pairing control and
tunnel connections originating on the device itself, so apps inside the guest
can connect. It is enabled in `standard` and is not boot-essential.
The declaration covers iOS 17, 18, 26 and 27; the guest installer follows
that declaration when applying or reverting the patch.

On 24A446 and 24C5037i, the daemon's local-path predicate calls
`nw_connection_copy_current_path`, `nw_path_is_local`, and
`nw_path_uses_interface_type(path, 4)`. Three callers use that result to reject
connections: one control-channel callback and two tunnel callbacks. The
control rejection logs `Rejecting control channel connection originating from
local machine`; both tunnel callbacks log `Rejecting tunnel connection
originating from local machine`.

The imported symbols identify the predicate; the rejection strings' ADRP/ADD
references and branches identify its three callers. Replacing those callers'
`bl <local-path predicate>` with `mov w0, #0` bypasses the local-connection
rejections.

On iOS 18.6.2 (22G100) and 26.6.2 (23G90), the predicate and its three
callers have the same shape. On iOS 17.7 (21H16), the same predicate has
four callers: a control callback and three tunnel callbacks. That build
uses `adr` for its rejection messages, tests the control result directly
with `tbz w0`, and loads each tunnel's local-connection override with a
direct `ldrb` rather than a runtime field offset. The matcher accepts both
layouts and still requires every caller to correspond to a rejection
message and its branch. An unknown caller or ambiguous gate is refused
before the file is written.

Offline validation on 2026-11-12 used the CLI against the original Apple
binaries from 21H16, 22G100, 23G90, 24A446, 24B5110a and 24C5037i. The 17.7
image changes 16 bytes at four sites; the other five change 12 bytes at
three sites. All changes are confined to the reported call instructions.
Dry runs and repeated application leave the input unchanged; partially
applied inputs converge to the same output. Corrupting a rejection message
or a gate instruction causes failure without writing the input. Other
builds may need different matching.

Live validation on 22G100 used iPhone17,3 userland over cloudOS 26.1
(23B85), with a 2.16.1 bundle containing this change. Without the patch,
same-device control connections were reset and the daemon logged its local
machine rejection. After `cfw update-environment`, the three installed
instructions were `mov w0, #0`; pairing verification, TLS, CDTunnel and RSD
discovery succeeded. Turning the patch off restored all three original
calls from the backup. The guest's Personalized DDI failed to mount at
`/System/Developer`, so this run does not establish Accessibility or screen
capture through CoreDevice.

The iPhone19,4 builds of 27.1 (24A94425) and 27.2 (24B91020) are `arm64e.x1`:
their functions open with `pacibsppc`, so function bounds also accept the
PC-salted prologues. On those two builds and 24A446 the patch again changes
exactly 12 bytes at the three gates and a second application is a no-op. This
is offline validation only; the 27.1 and 27.2 Duo guests have not run it.

Apple TV, HomeView and HomePod presets block the patch, as they block the
other iOS 27 guest-executable patches, because no tvOS 27 `remotepairingdeviced`
has been checked, and a site miss there would abort a strict OTA update.

Live validation on 24A446 with bundle 2.15.2 confirmed that same-device
connections were reset during the control handshake before patching.
After patching, pairing verification, TLS tunnels, Accessibility and screen
capture passed on bridged and NAT networking and after reboot.
The installed CLI's `cfw update-environment` also passed application,
reversion and reapplication on 24A446: the guest receipt followed the
selection, reversion restored the original binary, and both applications
produced the same signed binary and working local connections after boot.

## Free personal-team apps offline: ReleaseType Internal (2026-11-18)

**Symptom.** An app Xcode signs with a free Apple Account installs on a
`minimal` guest but does not launch, and Settings' Verify App fails. The guest
log shows `online-auth-agent: Failed to copy activation record`
(MobileActivation -1), then "Could not perform authorization attempt" and
`MDMProvisioningProfileTrust … error 4`. A free team's profile needs an online
authorization signed with the activation record's identity; a guest activated
without Apple's servers has none, and only Apple can sign one. A paid team's
profile does not ask.

| Patch | Component | Change |
| --- | --- | --- |
| `filesystem-exp-internal_release_type` | SystemVersion.plist, before the reseal | No byte change. Sets `ReleaseType = Internal` in `/System/Library/CoreServices/SystemVersion.plist` and the merged OS cryptex's copy, and adds `/usr/share/misc/os_variant_override` = `content,diagnostics,ui,security`. libmis's `MISValidateSignatureAndCopyInfoWithProgress` clears `RespectUppTrustAndAuthorization` and `OnlineAuthorization` when `MGGetBoolAnswer("IsVirtualDevice")` and `MGCopyAnswer("ReleaseType") isEqualToString:@"Internal"` (26.5 `0x1BBFB8CB0`; 27.2 `0x22601D4C0`, both answers cached once per process). MobileGestalt's `ReleaseType` is the SystemVersion.plist key, falling back to an os_variant check only when the key is missing (26.5 `0x1B1BEDDA4`). A free personal team's profile otherwise needs an online authorization signed with the activation record's identity, which a guest activated without Apple's servers lacks (`online-auth-agent: Failed to copy activation record`). The free-team fix of row 17 without touching libmis; the override keeps os_variant on customer behaviour. On in `minimal` for iPhone and iPad guests; a watch is left alone. |

Stock iOS 27.2 has no `ReleaseType` key and no override file. What still sees
"Internal" is anything that asks MobileGestalt for `ReleaseType` or reads
SystemVersion.plist itself. Checked on iOS 27.2 (24B119) with cloudOS 27.2,
normal environment, Developer Mode on: a free team's app built with Xcode ran
without the online authorization.

**Who else reads it.** 95 images in the iOS 27.2 (24B119) shared cache hold the
string `ReleaseType`. Besides libmis, libMobileGestalt and CoreFoundation, they
include:
- software update and assets: MobileSoftwareUpdate, SoftwareUpdateCore,
  SoftwareUpdateServices, SoftwareUpdateController, MobileAssetDaemon;
- diagnostics and crash reporting: OSAnalytics, DiagnosticRequestService,
  AutoBugCaptureCore, SymptomDiagnosticReporter, CoreCaptureDaemon, PowerlogCore;
- activation, backup and installation: MobileActivation, MobileBackup,
  InstalledContentLibrary, ContainerManagerCommon;
- Security, UIKitCore and BaseBoard;
- `libsystem_darwin`, whose os_variant checks the override above keeps on
  customer behaviour.

Most of the rest are accessories, media and analytics frameworks. Only libmis's
check has been followed in code. The others may still see "Internal" when they
ask MobileGestalt or read the plist themselves. On the guests tested with it
(18.6, 26.5, 27.2), SpringBoard, Settings, pairing, the Developer disk image and
app installation worked, and on 27.2 so did a sysdiagnose. These were not
compared side by side with an unpatched guest. Software Update, MobileAsset
downloads and crash report submission need Apple's servers and were not
exercised.
