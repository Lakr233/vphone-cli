[Patch comparison](../0_binary_patch_comparison.md)

# Installing from Xcode

## Direct-boot long OS version (2026-12-30)

The host forwards the selected kernel IMG4's `MANP/love` into
`/chosen/manifest-properties/love`, including when AOT code is reused.
This supplies AppleImage4's missing long OS version during Cryptex DDI
authentication. It is an iBoot handoff correction, with no binary patch,
signature bypass or preset change. See the
[reveal procedure and validation](../Guest/developer_disk_images/devices.md#direct-boot-long-os-version-2026-12-30).

## Direct-boot production and security state (2026-12-29)

Direct boot must also publish four four-byte `/chosen` properties:
`certificate-production-status`, `certificate-security-mode`,
`effective-production-status-ap` and `effective-security-mode-ap`.
All are `1` for the production/secure platform identity supplied by
`vphone_hv_populate_platform_cfg`. The previous handoff omitted them, and
the guest's image mounter reported all four states as false. Clients requesting
production/secure personalized DDI tickets then failed Image4 validation with
error 13 even though the board, chip, security domain and image matched.

This restores iBoot's publication of the platform identity. In the original
cloudOS 26.4 (23E5207q) `iBoot-13822.100.791.502.1`, the LLB and iBEC payloads
are identical (SHA-256
`7ce891d78cd707654b32608ddc60b8a210fe0515d9b5c1b0fd1e0e116290cc44`).
Capstone string cross-references reveal these file-offset call paths:

- Certificate production: `0xb038 -> 0x70b7c -> 0x1c4ac`.
- Effective production: `0xb0bc -> 0x70b78 -> 0x1c490`.
- Both security properties: `0xb078` / `0xb0fc -> 0x71440`.

The production getters read MMIO `0x400008`. The security getter combines
that value with `0x40000c`: the encoded boolean is their logical OR.
The host supplies `1` at both addresses. All four publication sites call
`0xd004`, which extracts the boolean bit and stores a 32-bit value.
These offsets document this binary's reveal procedure; the host change does
not match or patch instructions, and introduces no firmware patch or preset.

Before the host fix, a same-boot trial on iOS 26.6.2 / cloudOS 26.4 using
the same 16E5121h DDI failed with true ticket states, succeeded with false
states matching the guest, and failed again with true states. This establishes
the ticket mismatch, not a cold-boot test of the new host handoff.

Cold boots of fresh clones on M1 Macs with macOS 27.3.1, with an unmodified
`ideviceimagemounter` 1.4.0 that requests a new ticket with true states for the
27B48 DDI:

| Guest | Host without the properties (3.5.0) | Host with them |
| --- | --- | --- |
| iPhone17,3, iOS 26.4 (23E246) | states false, refused with error 13 | states true, mounted |
| iPhone17,3, iOS 27.3 (24C69) | states false, refused | states true, mounted |
| iPad15,3, iPadOS 26.4 (23E246) | states false, refused | not run |
| iPad15,3, iPadOS 27.0.1 (24A446) | states false, refused | not run |

The states are those that the guest's image mounter reports. Not tested:
CoreDevice (`devicectl`, Xcode), debugging, HomePod, Apple TV, Vision Pro, and
cryptexes personalized before this change. These are global identity
properties: XNU also consults effective production state when enabling
CoreSight registers.

## Direct-boot DDI identity (2026-12-24)

The host now supplies the missing
`/chosen/security-domain`, `use-ddi-secure-boot` and `chip-epoch` properties.
Cold-boot validation on iOS 26.6.2 confirms successful mounting of Apple's
unchanged 27C47 DDI and usable CoreDevice services. This is boot-handoff data,
not a firmware binary patch or preset change; see
[the DDI research note](../Guest/developer_disk_images/devices.md#direct-boot-ddi-identity-2026-12-24).

## An interpose does not cross the shared cache (2026-09-30)

**This supersedes the paragraph above that says the hook "covers
*installation*".** It does not. `libmisfix.dylib` reaches misagent and nothing
else that matters, and no version of it can reach installd, because
`__DATA,__interpose` replaces **call sites** in the images dyld links and every
call site on installd's path is inside the cache:

```
MobileInstallation.framework  →  libmis.dylib        (cache to cache)
libmis.dylib                  →  libMobileGestalt    (cache to cache)
```

Measured on test-26.4, `libmisfix[726]`, with `LogQueries` on, the query log
carrying each caller's image (`MISFixCallerImage`, `dladdr` on the return
address) and the validation log made unconditional. One
`devicectl device install app` of a paid-team-signed AirBuild.app produced
exactly one line from installd:

```
libmisfix[726]: MGCopyAnswer(BuildVersion) from installd passed through
```

`from installd` is the finding: the only call the hook catches is the one the
**main executable** makes itself. misagent works for that reason and no other —
its own binary calls `MGCopyAnswer`, three times per install, each answered
`-> override`.

What installd did instead, in the same capture:

```
amfi_interface_query_bootarg_state returned error Function not implemented
cdhash: <private> is trusted
Trust evaluate failure: [leaf IssuerCommonName LeafMarkerOid SubjectCommonName]
Skipping a profile because of error 0xe8008012.
+[MICodeSigningVerifier _validateSignatureAndCopyInfoForURL:withOptions:error:]:
    80: Failed to verify code signature of …/AirBuild.app : 0xe8008015
```

Three things follow, and each corrects something previously written here:

1. **The signature was never the problem.** `cdhash … is trusted`. The failure
   is the profile: libmis walked the installed profiles and skipped every one
   with `0xE8008012` — this device is not in `ProvisionedDevices` — leaving
   `0xE8008015`, "a valid provisioning profile for this executable was not
   found".
2. **libmis resolved a UDID without going through the interpose.** No
   `MGCopyAnswer(UniqueDeviceID)` line exists from installd, yet the comparison
   plainly happened. Its other route is closed —
   `amfi_interface_query_bootarg_state` returns `ENOSYS`, so the
   `amfi_emulate_device_udid` path libmis prefers is dead on this guest and the
   MobileGestalt fallback is what ran.
3. **`AllowAdHocSigning` has never taken effect in installd.** No
   `MISValidateSignatureAndCopyInfo` line appears either, from a log that no
   longer returns early on an unconvertible path argument. `MICodeSigningVerifier`
   lives in MobileInstallation, not in installd, so that call is cache-to-cache
   too. The measured table at the top of `MISFixSignature.c` was taken by
   calling libmis directly; it is still true of libmis and was never reached
   through installd.

`DYLD_INSERT_LIBRARIES` does not change this. Commit `d44a0e9` had already
moved libmisfix from a `LC_LOAD_WEAK_DYLIB` of installd to SystemHook's insert
list, which is the strongest position an interpose can hold, and the capture
above is from that arrangement.

**What can still work.** Three routes, in the order they were judged:

- **Rewrite the callee, not the call sites.** A detour at the top of
  `MGCopyAnswer` and `MISValidateSignatureAndCopyInfo` is reached by every
  caller, cache-internal or not. It stays a guest dylib, so
  `cfw update-environment` deploys it to an existing VM and no cache page is
  written — nothing for TXM to reject, which is what makes it preferable to a
  new libmis patch after #532. It needs the process to make a cache text page
  writable (copy-on-write) and to obtain executable memory for the trampoline;
  `MISFixCacheWriteProbe.c` measures both behind `ProbeCacheWrite`, in installd
  only.
- **A shared-cache patch on libmis**, forcing the `ProvisionedDevices` check to
  pass and the ad-hoc option on. Same family as row 17, so the same risk: row 17
  is the patch that stopped a 27.0 guest booting.
- **Give the VM the right UDID instead of lying about it.** A modern UDID is
  `<chip-id>-<ECID>`; `chip-id` is fixed at `0x0000FE01` by the virtual SoC but
  the ECID is chosen at `vm create`, and the SHSH blob is personalised against
  it either way. A VM created with the ECID of a device the team has already
  registered needs no hook at all. It does not help an ad-hoc IPA, which has no
  profile to match.

**A mistake in the first probe, recorded because it is easy to repeat.** dyld
applies interposing to `dlsym` as well as to call sites, so
`dlsym(RTLD_DEFAULT, "MGCopyAnswer")` returns *libmisfix's own replacement* —
the probe measured its own text and never touched the cache. It then asked for
`VM_PROT_WRITE` in place of `VM_PROT_EXECUTE` on the page it was executing
from, which faults on the next instruction fetch and crash-looped installd
until the flag was cleared.

A handle-scoped `dlsym` is interposed too — measured, on a handle to
libMobileGestalt itself — so there is no spelling of `dlsym` that answers this.
What dyld leaves alone is the interposing image's own imports, which is why
`MISFixDetour` takes an address that libmisfix obtained with `&`, and refuses
to take a name at all.

## An Xcode install works, and what it took (2026-09-30)

Measured on test-26.4, `xcrun devicectl device install app` with
`AirBuild-Debug.ipa` — a paid team's app (`QDJ93ZUQ9B`), signed
`Apple Development`, whose embedded profile provisions eight real devices and
no VM:

```
App installed:
• bundleID: plus.yellow.AirBuild
• installationURL: file:///private/var/containers/Bundle/Application/9A626C1C-…/AirBuild.app/
```

and it launches. So does a `codesign --sign -` bundle with no certificate and
no profile at all. Four separate refusals had to go, in this order, and each
one was only visible once the one before it was gone.

1. **The interpose never ran.** Replaced by `MISFixDetour`: a four-word
   absolute jump at the top of the callee, the displaced instructions
   relocated onto an `mmap`ed trampoline, the target page taken
   copy-on-write. Installed in installd's own address space, so nothing on
   disk and no other process changes — which is the whole difference between
   this and row 17, the libmis cache patch that stopped a 27.0 guest booting.
   Measured: `detour: MISValidateSignatureAndCopyInfoWithProgress at
   0x1bf41c830 in libmis.dylib`.

   `MISValidateSignatureAndCopyInfo` itself is a thunk in front of the
   `…WithProgress` body, shorter than the jump, and `MISFixDetour` refuses it
   with `MISFixDetourTooShort` rather than write over whatever follows. Its
   callers are covered anyway, because it branches into the hooked function.

2. **`0xE8008015`, no valid profile.** Widening the options does not help a
   CMS-signed app: `AllowAdHocSigning` is about ad-hoc signatures, and this one
   is real. The profile has to actually install, and misagent refuses it
   because a VM's UDID is in no `ProvisionedDevices`. misagent asks
   `MISProfileGetValue(profile, "ProvisionsAllDevices")` *first* and only
   consults the device list when that is false — so `MISFixProfileScope.c`
   detours `MISProfileGetValue` and answers that one key `true`. The profile
   then installs for real and MIS validates the app against it:

   ```
   misagent: Installing provisioning profile: 50806e9b-…
   MISValidateSignature(…/extracted/Payload/AirBuild.app) -> 0x0
     info[SigningID] = plus.yellow.AirBuild   info[TeamID] = QDJ93ZUQ9B
     info[SignerCertificate] = <1484 bytes>   info[Entitlements] = <7 entries>
     info[ValidatedByProfile] = true          info[SignerType] = 3
   ```

   Nothing is faked: the signature, the certificate, the entitlements and the
   cdhash are the ones Apple issued. The only claim widened is which devices
   the profile covers.

3. **`0xE8008012` from `-[MIInstallableBundle _installEmbeddedProfilesWithError:]`.**
   Kept as a backstop for a profile that still cannot install, in
   `MISFixInstallPolicy.c`: the real implementation runs, and a refusal is
   logged and turned into "there is no profile" rather than a failed install.

4. **`-[MICodeSigningVerifier performValidationWithError:]`, line 424, "Failed
   to extract signer identity".** The gate behind the gate, and the one that
   stops an ad-hoc signature: MIS accepts the bundle and MobileInstallation
   then wants a CMS leaf certificate out of it, which `codesign --sign -`
   does not produce.

   The verifier already knows what to do. It carries `allowAdhocSigning` as a
   settable property — the same shape as the MIS option — and installd never
   turns it on, so `MISFixInstallPolicy.c` forces the getter. The real
   validation then succeeds and fills `signingInfo` for real.

Both Objective-C hooks are swizzles, not detours. A method list is data, so
replacing an implementation reaches every caller without making any cache text
writable; where that is available it is strictly better.

### The dead end that proved the shape of the fix

Before `allowAdhocSigning` was found, `performValidationWithError:` was forced
to return `YES` after it had failed. That got no further:

```
-[MIExecutableBundle codeSigningInfoByValidatingResources:…]: 1306:
    Code signing identifier ((null)) does not match bundle identifier (wiki.qaq.vphone.signtest)
```

The verifier had bailed before storing anything, so its caller read a nil
signing identifier. A refusal can be allowed through; an answer that was never
computed cannot be invented. The override was removed once the property made
it unnecessary, and the rule generalises to every gate above MIS.

The class's interface came from the runtime, not from a disassembly:
`class_copyMethodList` and `class_copyIvarList` printed into the note log.
`MISFixInstallPolicy.c` still does that, but only when a selector it expects
has gone, which is the one moment the list earns its few hundred lines.

### Still refused, deliberately

A bundle with no signature at all (`0xE800801C`) and an app with no
`application-identifier` entitlement (`MIInstallerErrorDomain` 63). Both are
real absences rather than policy, and everything downstream needs what they
are missing. Unsigned bundles reach the guest through vphoned's
`apps.install`, which re-signs in the container and never involves installd.

### A trap in the measurement, not in the guest

Two runs failed with `0xE8008017` on a bundle whose signature was fine. The
IPA had been repacked on the host with `zip -r`, which writes AppleDouble
`._*` files next to every resource; they break the sealed resource envelope.
`COPYFILE_DISABLE=1 zip -X` after deleting them, and the same bundle installs.
Worth remembering before reading `0xE8008017` as a guest-side gate.

## One route for libmisfix, SpringBoard included (2026-09-30)

Row 20. On test-27.0 (`iPhone17,3 27.0 (24A435)`) a paid team's IPA installed
through installd — `ValidatedByProfile = true` — and was then refused at
launch with "Unable to Verify App":

```
SpringBoard[36]: Trust evaluate failure: [leaf IssuerCommonName LeafMarkerOid SubjectCommonName]
SpringBoard[36]: validation failed because of missing trust and/or authorization (0xe8008026)
```

That is row 17's failure, raised by SpringBoard's own launch-time call into
libmis. libmisfix already declines that check — `RespectUppTrustAndAuthorization
= false` in `MISFixSignature.c` — but SpringBoard never carried it.

**Why 26.4 looked fine.** test-26.4's `PatchPlan.plist` was written before
`dyld-exp-mis_trust_auth` left `standard`, so that guest's cache still carried
row 17 and SpringBoard's check was short-circuited there. 24A435 is outside
row 17's gate, so 27.0 was the first guest where the launch depended on the
hook. SpringBoard is started the same way on both, below.

### The first fix was a load command, and it was built on a misreading

The first commit (7a41371) linked libmisfix into SpringBoard with
`LC_LOAD_WEAK_DYLIB`, as installd and misagent then were. SpringBoard's header
has 16 spare bytes on both 23E246 and 24A435 (`sizeofcmds` 1336, first section
at 1384), so that needed a `/mf` root alias and an `inject-dylib
--reclaim-source-version` that dropped `LC_SOURCE_VERSION` to leave the signer
room. It worked — AirBuild launched on test-27.0 after a cold boot — and it
was reverted the same day, because the reason given for it was wrong.

It rested on "SpringBoard does not carry SystemHook", read off
`vphone-systemhook.log`: SystemHook's constructor writes a line for any
`.app/` executable and SpringBoard's never appeared. That log cannot show it.
The first writer is always a root xpcproxy, which creates the file 0644, and
every later line from a mobile process is dropped silently. The only `.app/`
lines in it came from DeviceOMatic, which runs as root. SignTest, a sandboxed
mobile app with no line either, has `/usr/lib/SystemHook-vphone.dylib` in the
`usedImages` of its own crash report.

### What SpringBoard actually carries

A temporary probe in libmisfix read each process's `KERN_PROCARGS2` — the
environment the kernel copied at exec, which survives dyld pruning a variable
it refuses — alongside `environ`, `dlopen(RTLD_NOLOAD)` of SystemHook and
`amfi_check_dyld_policy_self`. On test-27.0:

| Process | `DYLD_INSERT_LIBRARIES` at exec | SystemHook | dyld policy |
| --- | --- | --- | --- |
| SpringBoard, boot (pid 36) and respawned | `SystemHook-vphone.dylib` | present | `0x17f` |
| installd, misagent | `SystemHook-vphone.dylib:libmisfix.dylib` | present | `0x17f` |

So the chain works in SpringBoard; what it lacked was the second entry. Which
libraries to insert is decided in the **parent**, at the spawn. installd and
misagent are started through xpcproxy, whose SystemHook asks
`vpIsMISFixTarget`. SpringBoard's job is `POSIXSpawnType` App and launchd
starts it itself — the launchd hook's spawn log has every neighbouring
xpcproxy child but not SpringBoard's pid — and the launchd hook inserted
SystemHook alone. SystemHook's list naming SpringBoard was never consulted for
it. The `_Conclave` key on SpringBoard's job turned out to be irrelevant.

### One route for libmisfix

- `vpIsMISFixTarget` and `vpMISFixFor` moved to
  `Shared/InjectionEnvironment.h`, and the launchd hook asks them as
  SystemHook does. A target gets `VP_MIS_FIX` inserted beside SystemHook
  whichever process starts it, and only when `/usr/lib/libmisfix.dylib`
  exists, so a guest without it never names a missing library.
- `vpInsertHooks` had a latent bug on that path: with SystemHook already in
  the environment and only the extra library to add, it built the new
  `DYLD_INSERT_LIBRARIES` and then discarded it, because substitution was
  keyed on `addHook` alone. xpcproxy rebuilds its child's environment, so it
  never showed. `make test-injection-environment` covers it.
- No guest binary carries a load command for libmisfix. The declarations
  `system-installd-cfw-adhoc_signature`, `system-misagent-cfw-device_identity`
  and `system-springboard-cfw-launch_authorization` are gone — rows 18–20
  below describe what they were — and `cfw install` renames each `.bak` an
  earlier install left back over the patched binary and removes `/mf`. The
  SystemHook route inserted libmisfix into installd and misagent regardless of
  those declarations, so unticking one never turned the hook off; libmisfix now
  ships with `system-launchdaemons-boot-environment` like the other hooks.
- `inject-dylib --reclaim-source-version` and its test were removed with the
  only caller that needed them.
- SystemHook's logs are opened 0666 and `fchmod`ed on each open, so the owner
  widens a file an earlier root writer created. Sandboxed processes still
  cannot reach `/var/mobile/Library/Caches`; their absence from the log means
  nothing, and a crash report's `usedImages` is the check.

Inside SpringBoard libmisfix installs the MIS detours only:
`MISFixInstallPolicy.c` returns at once outside installd, so MobileInstallation
is never loaded into SpringBoard or misagent to be swizzled. SpringBoard is
not in vphoned's `udidHookedDaemons`: it never asks for the UDID, and stopping
it restarts the home screen.

**Validated with the insertion, on fresh VMs (2026-09-30).** test-26.4
(`iPhone17,3 26.4 (23E246)`) and test-27.0 (`27.0 (24A435)`), both on cloudOS
26.4 (23E5207q), deleted and recreated from local IPSWs with `vm create` and
this `cfw install`, so no binary on either ever carried a libmisfix load
command. On both, from the first boot:

```
launchdhook: event=inserted+misfix child=36 path=/System/Library/CoreServices/SpringBoard.app/SpringBoard
libmisfix[36]:  env at exec has DYLD_INSERT_LIBRARIES=/usr/lib/SystemHook-vphone.dylib:/usr/lib/libmisfix.dylib
libmisfix[253]: (misagent) the same; installd the same, with its MISValidate… detour in place
```

SpringBoard's lines now appear in `vphone-systemhook.log` too. No new `.ips`
from SpringBoard, installd or misagent. AirBuild installed through installd
(`ideviceinstaller`) opens on both. The one `panic-full` on each guest is the
post-restore reboot `vm create` makes before `cfw install` has put the dyld
cache in place (`initproc failed to start … libSystem.B.dylib`), not a boot of
the installed guest.

**Validated first with the load command, on test-27.0 (2026-09-30).**

```
libmisfix[36]: loaded into /System/Library/CoreServices/SpringBoard.app/SpringBoard
libmisfix[36]: detour: MISValidateSignatureAndCopyInfoWithProgress at 0x22406d13c in libmis.dylib
libmisfix[36]: MISValidateSignature(…/AirBuild.app) -> 0x0
apps.launch plus.yellow.AirBuild -> {"frontmost_verified":true,"pid":375}
```

after a cold `vm stop` / `vm start`: SpringBoard reaches the home screen,
carries libmisfix from boot, no new `.ips` from SpringBoard, installd or
misagent, and AirBuild — a paid team's dev-signed IPA installed through
installd — opens to its own sign-in screen instead of "Unable to Verify App".
trustd still logs `Trust evaluate failure: [leaf IssuerCommonName LeafMarkerOid
SubjectCommonName]`; that evaluation is what `checkTrustAndAuthorization`
consumes, and it is no longer asked.

## CoreDevice install proxy persona lookup (2026-10-07)

`system-installcoordination_proxy-cfw-persona_lookup` is an iOS-27 guest
compatibility patch, enabled in standard. Its root-owned marker
`/usr/lib/vphone-installcoordination-persona-lookup` enables the existing
launchd hook to allow only the system `installcoordination_proxy`, verified by
executable path, signing identifier and kernel-validated audit token, to look
up `com.apple.mobile.usermanagerd.xpc`. Other requests retain their original
sandbox check. Disabling the patch removes the marker. Both CFW install and
environment update reconcile its receipt. No kernel or proxy binary patch is
needed; an experimental entitlement-only version is restored from backup.

The original failure is a Protobox mach-lookup denial before UserManager's
persona-fetch authorization. Adding a temporary exception entitlement was
verified ineffective on the running guest and has been removed. IDA analysis
of this guest's launchd confirms the bootstrap lookup gate and name filters
2, 3 and 12. See [evidence, implementation and validation](../Guest/ios27_xcode_persona_lookup.md).
