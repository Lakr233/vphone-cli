[Remaining standalone X1 images — iOS 27.1 (24A94425)](../standalone_x1_remaining_24A94425.md)

# Scope and follow-up

## Scope and accounting

- iPhone userland: iOS 27.1 `24A94425`; research kernel: cloudOS 26.4 `23E5207q`.
- The read-only System-volume snapshot was taken before the 35 accessibility
  additions were installed. It includes the installed physical OS cryptex.
- The auditor examined 252,612 regular files of at least 32 bytes, skipped 35
  backup entries and selected 1,211 native/universal X1 `MH_DYLIB` / `MH_BUNDLE`
  images. There were no traversal/read failures or failed image analyses.
- Of those images, 157 needed no lowering. Another 35 had complete plans and
  match the newly declared accessibility patches, subsequently validated and
  installed. Excluding both groups leaves the 1,019 entries below.
- Executables, standalone dyld, kernel extensions and shared caches are outside
  this report. Symlinks and backups are skipped. Other mounted cryptex or
  developer images require their own audit. User-installed app payloads on the
  Data volume are outside this snapshot scan.

| Remaining plan state | Images | Planned instructions | Unvisited candidates | Original bytes |
| --- | ---: | ---: | ---: | ---: |
| `needsLowering` | 1,012 | 927,475 | 0 | 325,777,312 |
| `incomplete` | 7 | 8,269 | 1,896 | 31,911,024 |
| Total | 1,019 | 935,744 | 1,896 | 357,688,336 |

`needsLowering` means the production planner can account for all current X1
candidates and re-attest the changed code slots **in memory**. It does not mean
the image has been installed, re-signed as a bundle, reverted or exercised at
runtime. `incomplete` retains candidates the control-flow walk cannot prove;
instruction-shaped data and real unreachable/unrecovered code must be separated
before any additional rewrite is considered. Neither state is a strict pass.

The inherited exception translator can handle some execution paths, while a
debugger or crash reporter may receive their faults first. A path's appearance
here therefore establishes remaining coverage work, not an inevitable crash
in every application. Directory groups below describe location, not usage
frequency or severity.

## Shared-cache relationship markers

The follow-up comparison reads the complete installed X1 cache image and image
text tables: **4,702 images**, cache UUID
`9AA9EFEB-A633-3CEC-B98D-F4598C0DD0BF`. All 1,019 standalone Mach-O headers were
also read from the original read-only snapshot, including `LC_UUID`,
`LC_ID_DYLIB` when present and load dependencies. Their file sizes match the
original audit. The 15 numbered message-send headers and four duplicate-build
headers were additionally checked against the running guest.

Physical OS/App cryptex prefixes are normalized for path comparison; DriverKit
paths retain their separate namespace. Matching uses full paths, install names
and UUIDs, not basenames. The complete inventory now keeps **Cache relation**
separate from the original **Plan state**:

| Cache relation | Images | Meaning |
| --- | ---: | --- |
| `sameBuildInCache` | 4 | Both the install name and UUID match a cache image. The corresponding cache-extracted copies pass the production audit with zero planned instructions and zero unvisited candidates. |
| `differentBuildInCache` | 1 | `libSystem.B_asan.dylib` shares an install name with ordinary cached `libSystem.B.dylib`, but has a different UUID and an ASan runtime dependency. The ASan variant is not covered by the normal cached build. |
| `familyOnly` | 15 | `libobjcMsgSend34`–`48` have no matching cache path, install name or UUID. The unnumbered and `1`–`33` cache images cover the observed message-send calls; they do not convert these 15 files. |
| `notInCache` | 999 | No normalized physical-path, install-name or UUID match in this cache. Loading conditions still need separate review. |

The four matching builds are:

| Standalone copy | Matching cache install name | Shared UUID |
| --- | --- | --- |
| `/Applications/DiagnosticsService.app/PlugIns/Diagnostic-8441.appex/Frameworks/DiagnosticsSupport.framework/DiagnosticsSupport` | `/System/Library/PrivateFrameworks/DiagnosticsSupport.framework/DiagnosticsSupport` | `D2077019-FE23-321A-8E22-EAB9BC0EA606` |
| `/Applications/LimitedModeShieldApp.app/Frameworks/AppManagedFeaturesUI.framework/AppManagedFeaturesUI` | `/System/Library/PrivateFrameworks/AppManagedFeaturesUI.framework/AppManagedFeaturesUI` | `B5308F9A-B43B-34E4-969E-AEC862E3F43E` |
| `/System/Cryptexes/OS/usr/libexec/AppleLatticeSupport.framework/AppleLatticeSupport` | `/System/Library/PrivateFrameworks/AppleLatticeSupport.framework/AppleLatticeSupport` | `293FD6BF-A428-37C4-8EDD-546E3BDEAD67` |
| `/System/Cryptexes/OS/usr/libexec/Moments.framework/Moments` | `/System/Library/PrivateFrameworks/Moments.framework/Moments` | `4D06F757-577D-3266-BB42-C64DF727F5F1` |

These markers do not change the on-disk instruction counts or certify an
explicit load of a standalone copy. `sameBuildInCache` means to verify that the
loader resolves to the cached implementation before adding a duplicate patch.
All four standalone files retain `needsLowering` in this inventory.

The ASan case shows why an install-name match alone is insufficient. Its UUID
is `27AA9A3A-C37D-3AB8-9BCA-476F32FBB2D7`, while the cache's ordinary
`/usr/lib/libSystem.B.dylib` is `F8E3D0E3-095F-350C-8370-0062EB4757A8`.
The standalone variant additionally links
`@rpath/libclang_rt.asan_ios_dynamic.dylib`; its 18 planned instructions remain
relevant if that variant is selected.

## Follow-up order

1. Keep the already validated boot/shared-cache, debugger and in-process
   accessibility coverage. The latter includes the UIKit and SwiftUI Pop glue;
   CIBarcode has a separate existing patch.
2. For an additional workflow, record the process's actual loaded image paths
   and the initial fault before promoting its dependencies into the patch set.
   Settings pages, assistant services, watch companion features and developer
   instrumentation have different loading conditions. A name alone is not a
   reason to mark a library mandatory for all apps.
3. Treat complete plans as candidates for native signing, resource-seal,
   repeat-application, rollback and runtime tests. Declare each accepted patch
   and preserve the opt-out behavior of unvalidated OS presets.
4. Analyze the seven incomplete images separately. Do not publish partial
   conversion as success or replace ambiguous words by raw pattern matching.

The dependency inspection found `usr/bin/swift-inspect` directly linking
`usr/lib/swift/libswiftRemoteMirror.dylib`; this does not establish that ordinary
Swift app startup loads it. DriverKit debug libraries also need actual
loader/feature evidence before assigning an application-wide priority. The
following case study distinguishes the standalone `libobjcMsgSend34`–`48`
entries from the message-send images observed in a running app.

## Higher-priority conversion candidates

The startup image snapshot contains none of the 1,019 remaining physical paths
or the four matching cached builds. There is **no newly reproduced mandatory
startup fix** in this follow-up. This observation covers that startup, not
subsequent features, tool processes or system services.

The **Review** column is a next-validation priority, not a measured probability
of crashing. `P1` identifies complete plans with a concrete tool or in-process
filter entry to exercise before claiming support for that workflow. `P2`
identifies additional feature or service checks. `analyze` preserves the seven
incomplete-plan blockers. `checkResolution` and `observeLoading` refer to the
cache-build and message-send-family cases above. `unranked` means the loading
conditions have not been reviewed; it does not mean low risk.

| Review | Images | Planned instructions | Evidence and conversion decision |
| --- | ---: | ---: | --- |
| `P1`: `libRemoteInjectionPayload.dylib`, `liboainject.dylib` | 2 | 123 | `RemoteInjectionAgent` directly links the former. Its `_local_loader_function` and the latter's attach initializer begin with `pacibsppc`. Prioritize static conversion validation for remote injection and allocation instrumentation, where a debugger can receive the exception first. |
| `P1`: six remaining Core Image plug-ins | 6 | 2,444 | Their `Info.plist` files declare concrete filters through `CIFilterList`. Exercise those filters and rendering under a debugger, then validate conversion of the selected plug-ins. Loading `CoreImage.framework` alone does not load every plug-in. |
| `P1`: `libSystem.B_asan.dylib` | 1 | 18 | The different-build cache marker and explicit ASan dependency require an ASan workflow check. Convert this variant if that workflow selects it; ordinary `libSystem.B` coverage is insufficient. |
| `P1`: `libswiftRemoteMirror.dylib` | 1 | 5,855 | `/usr/bin/swift-inspect` directly links it. Prioritize it for that inspection workflow, without treating it as a library loaded by every Swift app or LLDB launch. |

The six Core Image candidates and their declared entry names are:

| Plug-in | Planned instructions | Examples from `CIFilterList` |
| --- | ---: | --- |
| `CIInpainting.cifilter` | 154 | `CIInpaintFilter`, `CIInpaintDetailFilter` |
| `CIPassThrough.cifilter` | 16 | `CIPassThroughColorFilter`, `CIPassThroughWarpFilter` |
| `CIStyleEngine.cifilter` | 4 | `CIStyleEngineFilter`, `CIStyleEngineWarpFilter` |
| `CIToneMap.cifilter` | 4 | `CIToneMapFilter`, `CIToneMapWarpFilter` |
| `CIVisionFilters.cifilter` | 64 | `CIPersonSegmentation`, `CISaliencyMapFilter` |
| `PortraitFilters.cifilter` | 2,202 | `CIPortraitEffectStudio`, `CIPortraitEffectStage` |

The first recommended conversion-validation batch is the two injection
libraries plus these six filter plug-ins: **8 images, 2,567 planned instructions,
1,225,440 original bytes**. ASan and Swift inspection add two workflow-specific
candidates, for **10 P1 images and 8,440 planned instructions** overall. These
are candidates, not newly enabled patches or completed runtime validations.

Eight further images receive `P2`:

| Workflow | Images | Planned instructions | Evidence and validation boundary |
| --- | ---: | ---: | --- |
| Video encoding / temporal filtering: `AppleVideoEncoder`, `AppleMCTF` | 2 | 4,975 | `CMClassImplementations` declares H.264/HEVC and temporal-filter factories. Entries advertise paravirtualization support but also use IORegistry capability/service requirements. Confirm which factory is selected during encoding; a loaded `VideoToolbox.framework` is insufficient evidence. |
| Document preview / import: `QLWebKitBundle`, `iWorkImport` | 2 | 3,004 | The former declares the `QLWebKitBundle` principal class; system writing-tools and extension executables directly link the latter. Exercise preview/import and record the actual host process. |
| Audio service: `VirtualAudio` | 1 | 20,714 | Its HAL plug-in manifest registers `New_VirtualAudio_PlugIn`. Validate the audio-service load and input/output path; an app's image list does not describe the service's code. |
| Tool/audit support: `IDEDebugGaugeDataProviders`, `DTODRAssetStatus`, `AccessibilityAuditCategories` | 3 | 479 | The first two remain standalone DVT support bundles whose selection must be traced. The audit bundle declares `AXAuditPluginPEP`. Enabling a debug session alone does not prove these optional bundles were exercised. |

`RemoteInjectionAgent` and `swift-inspect` are executables and are outside the
1,019-library inventory. Audit their complete executable/dependency paths with
`--include-executables` before declaring either tool workflow covered. For each
accepted library, preserve complete lowering, native signing and resource
seals, repeat application, rollback and patch deselection. The seven incomplete
plans must be investigated rather than included in a bulk conversion.

## Why `libobjcMsgSend46` can remain in this inventory

The file at `/System/Cryptexes/OS/usr/lib/objc/libobjcMsgSend46.dylib` is a real
X1 image, not a false positive based on its name. Its UUID is
`499B1C67-EA76-3662-A0C9-A5B6BA209758`; the 86,016-byte file has a complete plan
for 27 instructions in one code-signature slot: 21 `addpt`, three `pacibsppc`
and three `autibsppc`. Its install name is `/usr/lib/objc/libobjcMsgSend46.dylib`.

A follow-up LLDB inspection of a development app on the same updated guest
established the relevant distinction:

- The process's image list contained `libobjcMsgSend.dylib` and numbered images
  `1` through `33`. It contained none of `34` through `48`; an explicit lookup
  of `libobjcMsgSend46.dylib` returned no matching module.
- The inspected `libobjc.A.dylib` links to the unnumbered
  `/usr/lib/objc/libobjcMsgSend.dylib`. The startup backtrace also entered that
  image's `_objc_msgSend_uncached` function.
- The unnumbered image's live Mach-O header carries `MH_DYLIB_IN_CACHE`.
  Its instructions at image-relative offsets `0x838`, `0xCA0` and `0xD18`
  were `add`, `pacibsp` and `autibsp`, respectively. The corresponding offsets
  in the standalone `46` file still hold `addpt`, `pacibsppc` and `autibsppc`.

The existing shared-cache bootstrap patch includes the unnumbered image and
`libobjcMsgSend5.dylib`; the remaining-cache patch selects the other cache
images. This is separate from the standalone-file audit. The measured startup
therefore uses an already lowered shared-cache implementation while the
unloaded standalone `46` file correctly remains `needsLowering`. This finding
does not identify the numbering scheme or prove that another firmware or
workflow can never load `46`.

There is also a separate reason an on-disk candidate can coexist with a running
process: `VPhoneX1Exception.c` handles eligible `EXC_BAD_INSTRUCTION` faults by
lowering the instruction in a private copy of the process's memory page. It
does not rewrite the file, so a later disk audit still finds the original
instruction. No such repair of `46` was observed here, and this fallback is not
needed to explain this case. Debuggers and crash reporters can intercept the
fault before that handler, as the accessibility startup failure demonstrated.

Keep the 15 standalone entries in the 1,019-image inventory. Promote one to
required coverage only with its actual loading/execution evidence and the
conversion, signing and runtime checks above. An unused file is not validated
by successful app startup; neither is an executed file validated merely by
the existence of the exception fallback.

## Reproducing and tracking changes

```zsh
vphone-cli cfw audit-arm64e-x1 /path/to/readonly/System-volume --json --strict > x1-audit.json
```

Use a volume root containing `System/`, `usr/` and `Applications/`. For the
remaining set, select report rows with empty `declarations` and a `state` other
than `noLoweringNeeded`. Preserve the firmware version and compare paths, states
and counts on every userland/cryptex update. The full measured report correctly
exits with status 1. No update or runtime interception is enabled by this report.

Recompute the annotations separately: compare the selected cache's
`dyld_cache_image_info` paths and `dyld_cache_image_text_info` UUIDs with each
standalone image's logical path, `LC_ID_DYLIB` and `LC_UUID`. Verify the selected
cache UUID and read completeness. Audit matching cache-extracted images, then
compare actual loaded images and executed sites for the target workflow. Do not
derive cache coverage from a framework name, a sibling library or an install
name without its UUID. The standalone audit itself does not emit the cache or
review annotations and its strict exit status is unchanged.

Only guest system paths and static aggregate/site metadata are reproduced
below. Private application identifiers, workstation paths, device identities,
process logs and binary payloads are omitted.

## Incomplete plans

Example offsets are relative to the image file, including a universal-slice
base where applicable. They identify analysis evidence, not hardcoded patch
anchors; at most 16 examples are retained per image.

| Image | Planned instructions | Unvisited candidates | Example file offsets |
| --- | ---: | ---: | --- |
| `/System/Cryptexes/OS/usr/lib/libramrod.dylib` | 6,110 | 1 | `0x9A364` |
| `/System/DriverKit/usr/lib/system/libsystem_platform_debug.dylib` | 231 | 2 | `0x4FC4`, `0xA380` |
| `/System/Library/SyncBundles/AirFair.syncBundle/AirFair` | 42 | 31 | `0x15580`, `0x22408`, `0x26000`, `0x26C5C`, `0x29D50`, `0x31A3C`, `0x36690`, `0x38BAC`, `0x38BD0`, `0x47F8C`, `0x483E4`, `0x4C62C`, `0x4FD54`, `0x56FA0`, `0x57BB4`, `0x57BD4` |
| `/System/Library/SyncBundles/AirFair2.syncBundle/AirFair2` | 119 | 296 | `0x4C618`, `0x5EC54`, `0x5ECAC`, `0x5ED00`, `0x67A68`, `0x6CDE8`, `0x6CF3C`, `0x6D0C4`, `0x6D1B4`, `0x7C50C`, `0x8199C`, `0x83F20`, `0x9305C`, `0x937BC`, `0x98AD4`, `0x98ADC` |
| `/System/Library/SyncBundles/MusicLibrary.syncBundle/MusicLibrary` | 780 | 296 | `0xA78C`, `0x1CDC8`, `0x1CE20`, `0x1CE74`, `0x25BDC`, `0x2AF5C`, `0x2B0B0`, `0x2B238`, `0x2B328`, `0x3A680`, `0x3FB10`, `0x42094`, `0x511D0`, `0x51930`, `0x56C48`, `0x56C50` |
| `/usr/lib/libCoreFP.dylib` | 4 | 163 | `0x6D88`, `0x7094`, `0x9D44`, `0xD14C`, `0xD1EC`, `0xD27C`, `0xDD84`, `0x11600`, `0x11B64`, `0x11D94`, `0x14510`, `0x161F4`, `0x19590`, `0x1976C`, `0x19B58`, `0x19B88` |
| `/usr/lib/libCoreKE.dylib` | 983 | 1,107 | `0x9744`, `0x9768`, `0xA440`, `0xA8D4`, `0xFEA8`, `0xFEB8`, `0x100D8`, `0x1CDE8`, `0x1CE04`, `0x1CF10`, `0x1DFE4`, `0x3C0D4`, `0x3C310`, `0x3C31C`, `0x3C33C`, `0x3C35C` |
