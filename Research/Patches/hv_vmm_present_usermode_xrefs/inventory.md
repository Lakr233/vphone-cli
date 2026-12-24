[`kern.hv_vmm_present` user-mode call sites — iPhone17,3 26.1 (23B85)](../hv_vmm_present_usermode_xrefs.md)

# Call sites

## Inventory by class

### A. CANONICAL `sysctlbyname("kern.hv_vmm_present", …)` callers — 35

Each line is `<binary>  string@<vmaddr>  xref@<vmaddr>`. The xref
address is the **`add` instruction** that finalizes the pointer value
in `x0`; immediately followed by the canonical 5-arg `sysctlbyname`
preamble and a `bl`.

```
usr/lib/libMobileGestalt.dylib                                                          string@0x1b0201c60  xref@0x1b0198d00
System/Library/Frameworks/CoreVideo.framework/CoreVideo                                 string@0x19d17a4bb  xref@0x19d122eb8
System/Library/Frameworks/CoreML.framework/CoreML                                       string@0x1950ed0d0  xref@0x194c3c754
System/Library/Frameworks/StoreKit.framework/Support/storekitd                          string@0x10031a890  xref@0x100176f6c
System/Library/PrivateFrameworks/CoreRE.framework/CoreRE                                string@0x1e3171b20  xref@0x1e2790f28
System/Library/PrivateFrameworks/Espresso.framework/Espresso                            string@0x1949204e5  xref@0x193bef83c
System/Library/PrivateFrameworks/AppleNeuralEngine.framework/AppleNeuralEngine          string@0x1ad297375  xref@0x1ad248248
System/Library/PrivateFrameworks/AppStoreDaemon.framework/Support/appstored             string@0x10046dae6  xref@0x1003e25b8
System/Library/PrivateFrameworks/AppStoreUtilities.framework/AppStoreUtilities          string@0x23ff916d7  xref@0x23ff8bfe4
System/Library/PrivateFrameworks/ApplePushService.framework/ApplePushService            string@0x1b235fd50  xref@0x1b2358d10
System/Library/PrivateFrameworks/AuthKit.framework/AuthKit                              string@0x1933c11de  xref@0x19322f7e8
System/Library/PrivateFrameworks/AAAFoundation.framework/AAAFoundation                  string@0x1c86581a1  xref@0x1c8650ee4
System/Library/PrivateFrameworks/AirPlaySupport.framework/AirPlaySupport                string@0x2223618a0  xref@0x222306a28
System/Library/PrivateFrameworks/CorePrescription.framework/CorePrescription            string@0x2471fe6ed  xref@0x2471ebc18
System/Library/PrivateFrameworks/CorePrescription.framework/XPCServices/CorePrescriptionService.xpc/CorePrescriptionService string@0x100092175  xref@0x100005064
System/Library/PrivateFrameworks/CoreCDP.framework/CoreCDP                              string@0x1dedfa62d  xref@0x1dedbb724
System/Library/PrivateFrameworks/DVTInstrumentsUtilities.framework/DVTInstrumentsUtilities  string@0x247f42ad0  xref@0x247f1154c
System/Library/PrivateFrameworks/DeviceCheckInternal.framework/DeviceCheckInternal      string@0x2487a018c  xref@0x24878d10c
System/Library/PrivateFrameworks/DeviceIdentity.framework/DeviceIdentity                string@0x2260a4b25  xref@0x2260862a4
System/Library/PrivateFrameworks/EmailFoundation.framework/EmailFoundation              string@0x1c61cd1f7  xref@0x1c6165e88
System/Library/PrivateFrameworks/FindMyBase.framework/FindMyBase                        string@0x1df635420  xref@0x1df5fb8d4
System/Library/PrivateFrameworks/IDSFoundation.framework/IDSFoundation                  string@0x1a7ea0fe4  xref@0x1a7c65dc4
System/Library/PrivateFrameworks/IOSurfaceAccelerator.framework/IOSurfaceAccelerator    string@0x2547cd71c  xref@0x2547caa48
System/Library/PrivateFrameworks/MobileActivation.framework/MobileActivation            string@0x2598f06c6  xref@0x2598e2618
System/Library/PrivateFrameworks/PhotoFoundation.framework/PhotoFoundation              string@0x1d8ba907c  xref@0x1d8b9e7fc
System/Library/PrivateFrameworks/RenderBox.framework/RenderBox                          string@0x195e54555  xref@0x195d344a0
System/Library/PrivateFrameworks/TrialServer.framework/TrialServer                      string@0x26f32471e  xref@0x26f224120
System/Library/PrivateFrameworks/VisionKitCore.framework/VisionKitCore                  string@0x1b442d9cf  xref@0x1b435f0a4
System/Library/PrivateFrameworks/WatchdogServiceManagement.framework/WatchdogServiceManagement string@0x272725b23  xref@0x272725114
System/Library/PrivateFrameworks/WebGPU.framework/WebGPU                                string@0x225722b6c  xref@0x22552c2bc
System/Library/PrivateFrameworks/caulk.framework/caulk                                  string@0x27512204f  xref@0x275112808
System/Library/DataClassMigrators/MobileActivationMigrator.migrator/MobileActivationMigrator string@0x72aa     xref@0x3024
System/Library/ExtensionKit/Extensions/HostInferenceProviderService.appex/HostInferenceProviderService string@0x1000112b0  xref@0x10000b890
Applications/CheckerBoard.app/CheckerBoard                                              string@0x10006fb56  xref@0x1000192e8
Applications/StoreKitUISceneService.app/StoreKitUISceneService                          string@0x1000a2ca0  xref@0x100083f04
```

All 35 readers share the same five-argument shape. Most also share a
post-call idiom: store the boolean result into a static byte (cache),
and a sibling `getter()` reads the cached byte. libMobileGestalt is the
clearest exemplar:

```
0x1b0198cf0  stur  wzr, [x29, #-4]
0x1b0198cf4  mov   w8, #4
0x1b0198cf8  str   x8, [sp]
0x1b0198cfc  adrp  x0, #0x1b0201000
0x1b0198d00  add   x0, x0, #0xc60       ; "kern.hv_vmm_present"
0x1b0198d04  sub   x1, x29, #4
0x1b0198d08  mov   x2, sp
0x1b0198d0c  mov   x3, #0
0x1b0198d10  mov   x4, #0
0x1b0198d14  bl    #<sysctlbyname>
0x1b0198d18  cbnz  w0, ...skip...
0x1b0198d1c  ldur  w8, [x29, #-4]
0x1b0198d24  cset  w8, ne
0x1b0198d28  adrp  x9, #0x1ed446000
0x1b0198d2c  strb  w8, [x9, #0xcf8]      ; cached_is_vmm := (val != 0)
```

CoreML, CoreRE, Espresso, AppleNeuralEngine, MobileActivation,
caulk, RenderBox, etc. all do the same: one call, cached, sibling
accessor. That makes the patch surface for each one very small —
overwriting `cset w8, ne` with `mov w8, #0` (or NOPing the call and
zeroing the cached byte's accessor) is all that's needed per binary.

### B. False positives ruled out by xref analysis

15 of the 56 string-bearing binaries are **not** actual readers:

#### B.1 Embedded entitlement plist (the binary just declares it can read the OID)

These four embed a `com.apple.security.exception.sysctl.read-only` (or
`sysctl-read`) entitlement that names `kern.hv_vmm_present`. The
entitlement only authorises the sandbox; the actual `sysctlbyname` call
happens in libraries they link (almost certainly libMobileGestalt or
CoreFoundation). The binaries themselves contain no instruction
xref to the string.

```
Applications/Family.app/Family
Applications/PeopleMessageService.app/PeopleMessageService
Applications/PeopleViewService.app/PeopleViewService
System/Library/PrivateFrameworks/DataDetectorsUI.framework/PlugIns/com.apple.DataDetectorsUI.ActionsExtension.appex/com.apple.DataDetectorsUI.ActionsExtension
```

#### B.2 Compiled sandbox profile (the string lives inside an embedded SBPL blob)

The string is in `__TEXT,__const`, surrounded by high-entropy bytes that
match a compiled sandbox profile. No code reaches the string. As with
B.1, these only declare the OID is permitted — not that they read it.

```
usr/sbin/absd
usr/sbin/fairplayd.H2
System/Library/CoreServices/ClarityBoard.app/ClarityBoard
System/Library/PrivateFrameworks/CoreALD.framework/CoreALD
System/Library/PrivateFrameworks/IDS.framework/identityservicesd.app/identityservicesd
System/Library/PrivateFrameworks/SonicKit.framework/SonicKit
System/Library/PrivateFrameworks/VideosUI.framework/VideosUI
```

#### B.3 String present in `__cstring` but unreferenced (linker DCE leftover)

The string sits in the cstring section but no ADRP+ADD/LDR in any
executable section computes its vmaddr, and no 8-byte little-endian
encoding of the address (raw, image-relative, or 36-bit chained-fixup
shape) appears in any other section either.

```
usr/sbin/bluetoothd            23B85 ONLY — see the correction below     (verified: 0 ADRPs into the page; 0 byte-pointer matches)
System/Library/Frameworks/MediaToolbox.framework/MediaToolbox
System/Library/Frameworks/ManagedAppDistribution.framework/Support/managedappdistributiond
System/Library/PrivateFrameworks/ApplePushService.framework/apsd
System/Library/PrivateFrameworks/CMCapture.framework/CMCapture
System/Library/PrivateFrameworks/MagnifierSupport.framework/MagnifierSupport
System/Library/PrivateFrameworks/NeuralNetworks.framework/NeuralNetworks
System/Library/PrivateFrameworks/Recon3D.framework/Recon3D
System/Library/PrivateFrameworks/VFX.framework/VFX
```

> **Correction (2026-09-28): B.3 is per build, and `bluetoothd` left it.** This
> inventory is 26.1 (23B85). On **26.4 (23E246)** `usr/sbin/bluetoothd`
> (UUID `58F4BA7F-2E62-3E04-8ABB-03D06FD7A591`) reads the sysctl for real: the
> `sysctlbyname("kern.hv_vmm_present", …)` is at `0x1004ac7b4`, inside a
> `dispatch_once` at `0x1004ac798` whose flag is `0x100b51bc0`, so the answer is
> cached for the life of the process. Its Bluetooth chip-selection singleton
> (`0x10042fa40`) uses that flag to choose the virtual transport — the 6000 path.
>
> With the OID renamed the lookup returns ENOENT, 0 is cached, and the singleton
> falls through to the `MGIsDeviceOneOfType` table instead. Nothing in the table
> matches a virtual iPhone, the transport singleton at `0x100b50bd0` stays NULL,
> and `bluetoothd` faults on `ldr w23, [x0, #0x31c]` at `+0x402864`
> (EXC_BAD_ACCESS at `0x31c`). It crash-loops until launchd throttles
> `com.apple.bluetoothd`.
>
> That is why the guest never draws: `locationd`'s `CLSeparationAlertsServiceSilo`
> makes a **synchronous** call to `com.apple.server.bluetooth.general.xpc`, which is
> now throttled, so it blocks; the `com.apple.locationd.migrator` datamigrator
> plugin then hangs for 65+ minutes (stackshots under the guest's CrashReporter as
> `stacks+com.apple.datamigrator-*.ips`); SpringBoard waits for migration to finish.
> A black screen with no panic and no log line naming the cause.
>
> Consequence for the shipping design: both halves of the concealment — the kernel
> OID rename and the shared-cache mangle — are **off in the `standard` preset** as of
> this date and are opt-in only (`--preset extended`, or the two checkmarks
> together). A freshly restored 26.4 VM does not survive them. The pair is
> `kernelcache_exp.hv_vmm` + `hv_vmm_dsc`; see
> `FirmwarePatchSetCatalog.hypervisorConcealmentPatches`.
>
> What this does not say: nothing here re-verifies B.3 for the other eight binaries
> on 23E246, and nothing here says the 23B85 result was wrong for 23B85. Treat every
> "unreferenced" line as a claim about the build it was measured on.

#### B.4 Adjacent‑string anchor (REFERENCED but not a sysctl call)

```
System/Library/Frameworks/SoundAnalysis.framework/SoundAnalysis
```

The ADRP+ADD here computes `x8 = "kern.hv_vmm_present"`, then immediately
`x20 = x8 - 0x20`, i.e. it is using our string as a fixed offset to reach
a *different* sysctl name 32 bytes earlier in the cstring section. The
sysctlbyname call passes `x20`, not our string. No need to patch.

## What each CANONICAL caller is reasonable to expect to do

I am being literal here: I report what the framework path implies and
what the disassembly shows. Beyond what's listed I do not have direct
evidence of behaviour and would need runtime tracing to be sure.

| Component | Likely role of the check | Patching effect (only this caller) |
|---|---|---|
| `libMobileGestalt.dylib` | Implements `MGCopyAnswer("hv-vmm-present")` and similar — the answer most other Apple frameworks query through it. Single shared cache byte. | Many higher-level callers ask MobileGestalt instead of doing their own sysctl. Forcing MG's cache to 0 makes most “am I a VM?” checks throughout the system see "no" without further code changes. **Highest-leverage single patch.** |
| `CoreML.framework` / `Espresso.framework` / `AppleNeuralEngine.framework` / `CoreRE.framework` / `RenderBox.framework` / `WebGPU.framework` / `caulk.framework` | Compute / accel paths. Each independently caches a "running on VM" flag; their respective dispatchers gate ANE/Metal/HW codecs. | Disables their VM-aware fast-path bypasses. Practical effect: lets these libraries try the same code path they'd use on real silicon. On a research VM with PCC PV=3 they may now hit code that demands real ANE/SEP/etc. and fail — patch only if you specifically need them to take the silicon path. |
| `IOSurfaceAccelerator.framework` | Hardware surface allocation paths. | Same caveat — pushing it onto the silicon path may produce IOKit failures. |
| `RenderBox.framework`, `WebGPU.framework`, `Espresso.framework` | Already covered above (graphics/ML). | — |
| `CoreVideo.framework` | Video pipeline / capture surfaces. Caches a global. | Similar story to the accel libs. |
| `StoreKit.framework` (`storekitd`), `AppStoreDaemon` (`appstored`), `AppStoreUtilities`, `Applications/StoreKitUISceneService` | All of the App Store / IAP daemons and their host UI. They tag receipts with VM status. | Best candidate to patch *together*, because making the Store stop labelling sessions as "vm=1" while everything else stays the same is exactly the kind of selective lying the user asked for. Receipts and SKUI flow start looking like a real device. |
| `ApplePushService` (`ApplePushService`) | APNS client. APNS connection establishment includes a "device characteristics" payload. | Patching makes the APNS handshake claim the device is bare metal. Useful if push tokens are silently downgraded for VMs. |
| `AAAFoundation`, `AuthKit`, `IDSFoundation`, `DeviceIdentity`, `DeviceCheckInternal` | Apple ID / iCloud / iMessage attestation and DeviceCheck (anti-fraud) plumbing. Every one of them caches `is_vmm` to feed into device-binding/anti-abuse decisions. | Patching the AuthKit/IDS/DeviceCheck callers individually is the conservative way to make “Sign in with Apple ID”, iMessage activation, and DeviceCheck attestations stop self-flagging as VM, while leaving compute paths (CoreML, ANE) alone. **High-leverage for "make iMessage/iCloud trust this device" without disabling kernel-level VM behaviour.** |
| `MobileActivation.framework`, `MobileActivationMigrator` | Activation flow + migration tool. | Activation today uses kern.hv_vmm_present to decide whether to take the fastlane / dev path. Patching would normalise activation. |
| `CorePrescription.framework` (+ XPC service) | Health-data prescription store. | The check is almost certainly "don't sync prescriptions on a VM"; patching here gates Health/Rx data sync. |
| `EmailFoundation.framework` | Mail. | Likely a mail-account heuristic; patching is benign. |
| `PhotoFoundation.framework` | Photos. | Likely a "hide some assets on VMs" check. |
| `FindMyBase.framework` | Find My. | Anti-spoof gate. |
| `TrialServer.framework` | Internal A/B / trial-rollout client. | Trials' "exclude VMs" gate. |
| `WatchdogServiceManagement` | The watchdog manager. | Note `string@0x272725b23` lives in the same page as its own `__text`; this is a tiny binary with one and only one consumer. Patching is local and self-contained. |
| `VisionKitCore.framework`, `CoreCDP.framework` | Vision/CDP. Single sysctl, cached. | — |
| `AirPlaySupport.framework` | AirPlay. Cached flag. | Likely a "no AirPlay receiver on VM" gate. |
| `DVTInstrumentsUtilities.framework` | Xcode Instruments support library. | Dev-only; cosmetic. |
| `Applications/CheckerBoard.app` | Apple's internal CoreAccessibility test app — the build-time sample most likely link-imports the same telemetry helper as everyone else. | Cosmetic. |
| `HostInferenceProviderService.appex` | On-device generative-AI inference host. | Same family as the ML accel libs above; gate to compute paths. |

## Why the kernel-side patch breaks display while a user-side patch does not

The kernel-side patch (returning `0` from `sysctl_vmm_present` /
`IODTGetDefault("vmm-present")`) flips the answer for **every** consumer
in the boot pipeline, including kernel-internal users of `vmm-present`
(IOKit, IOSurface, display drivers, AGX). The display path consumes the
flag for its own paravirt routing — that's the symptom you observed.

A user-mode patch only changes what landed in the 35 dylib/exe call sites
above. None of them are on the display bring-up path; they all run
post-launchd, after the framebuffer/IOSurface plumbing is already up.
So the display works as VM, while the higher-level "this is a VM"
hints are suppressed wherever you choose.
