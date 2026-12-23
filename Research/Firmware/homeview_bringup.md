# HomeView virtualization bringup

## Firmware sources

Both HomeView boards use the `homeview` preset and cloudOS 26.4
(`23E5207q`). Select `HomeAccessory17,1` for J490 or `HomeAccessory17,2`
for J491 with `--device`.

| HomeView release | Restore IPSW | Source of the installed system and board tree |
| --- | --- | --- |
| 27.3 (`24V669`) | Shared HomeAccessory17,1 and HomeAccessory17,2 IPSW | Selected board in the IPSW |
| 27.2 (`24V514`) | Apple TV HD 26.6 (`23L773`) | Full OTA, requires macOS 27 for LZRAVEN |

For a local 27.3 restore, pass the IPSW directly to `vm create`. For example,
with the two downloads in the current directory, the second board uses

```zsh
vphone-cli vm create HomeView --device HomeAccessory17,2 --preset homeview \
  --iphone-source './HomeAccessory17,1,HomeAccessory17,2_27.3_24V669_Restore.ipsw' \
  --cloudos-source ./cloudOS.ipsw
```

The 27.3 BuildManifest lists separate customer erase identities for
`j490ap` and `j491ap`. Both use `141-74088-081.dmg.aea` for OS and their
own `Firmware/all_flash/DeviceTree.<board>.im4p`. The native restore has
no `OTA-SystemVersion.plist` or `OTAUserland`. The preserved IPSW manifest
distinguishes it from the HD restore, even though both use the same preset.

On 2026-12-14, `fw prepare` and `fw patch` completed for both boards using
the local 24V669 IPSW and cloudOS 23E5207q. Automatic detection chose J490
(erase identity 0). Explicit selection of HomeAccessory17,2 chose J491
(identity 1). Both runs recorded 241 patches, enabled USB touch and the
BreadBoard and userprofilesd lookups, and marked the OTA replacement
inapplicable. J491 was checked through firmware patching only.

## Tested result on 27.3

Restored J490 from the local IPSW through Launchpad and DFU on 2026-12-14
with 8 CPUs, 8 GiB RAM, a 64 GB disk and NAT. The guest reported
`HomeAccessory17,1`, 27.3.0 (`24V669`), kernel 25.4.0 and a 544 × 544 point
display at 2×. No OTA was used. Boot reached the native orange Hello /
Hold iPhone Nearby screen. A stopped `native-setup` snapshot preserved
that state before testing the VM-only setup preference.

With the optional preference enabled, `setup.status` reported both
`pending=false` and `setup_done=false`. Swipe up from the bottom of
the animated clock to reach the grid. Scroll down, tap World Clock, tap
Add, then close Choose a City. The original Cupertino and New York clocks
remained. An earlier check confused the idle timeout with app dismissal.
The bottom-edge gesture needs the repair below. No pairing, account or
HomeKit configuration was performed.
The initial Wi-Fi warning and blank grid tile are covered below.

### Framebuffer submission and artwork

With only the 27.2 display path, BreadBoard stayed running but the
virtual display was black. Serial output repeated `CLCDTransaction size
mismatch`. The 26.4 `kernelcache.research.vphone600` with the existing
27 handler expects 0x6e0 bytes. Resolve `_kern_SwapEnd` in the installed
IOMobileFramebuffer dyld image and follow the selector-5 call setup.
On 24V669 the call passes connection +0x18 and 0x830 bytes. Changing
only the length produced `IOMFB_SWAP_SUBMIT_LOST` with swapID zero.

Compare the frame token store after method 4 in `_kern_SwapBegin`, then
check the array of IOSurface IDs in `_kern_SwapSetLayer`. The offsets
relative to the connection are 0xb0 and 0xb4 on 26.6.2 (23G90), 0xf0 and
0xf4 on 24V669. Aligning the input to connection +0x58 places the token
at payload +0x98 again. The 0x6e0-byte region fits in the original record.
`dyld-exp-homeview_swapend` matches the decoded input add and method-5
arguments, records both changes for undo and re-attests the modified page.
The two writes were verified by reverting and reapplying them. Neither
serial error recurred. This verifies normal single-display rendering.

Since 2026-12-23 the patch converts the whole transaction instead: the
alignment left the fields before the token and from connection +0x344 on
in the wrong place. 24V669 has the iPhone 27.3 layout; see "iOS 27.3 swap
layout" in `Research/0_binary_patch_comparison.md`. The conversion was
checked against the 24V669 framework, not on a running HomeView guest.

BreadBoard initially showed wireframe placeholders for every app. Its
IconServices log repeated Cocoa error 4099, and launchd reported zero
runs of iconservicesagent. Starting the service alone did not help.
Adding its registered `com.apple.iconservices` endpoint to BreadBoard's
existing 27.3 lookup list restored the icons across the grid. Campo
uses its own list. The 27.2 BreadBoard list is unchanged.

### Siri AI display initialization

The 24V669 crash reports for `com.apple.campo` named
`/Applications/Siri AI.app/Siri AI` and trapped in
`BKSDisplayServicesStart` during `UIApplicationMain`. The existing iPhone
installer targets a different app path. For 27.3 on 26.4 the HomeView
preset separately selects `system-campo-exp-homeview_display`. It uses
Campo's display lookups and the HomeView backup and bundle signing path.
After a cold boot the same process stayed alive through opening Ask Siri,
returning to the app grid and testing World Clock. No further Siri AI
crash was recorded during that test. No voice request was made.

Background reports for duetexpertd and ProxiedCrashCopier appeared during
bring-up, as on 27.2. An analyticsagent report appeared on the final boot.
The tested UI paths remained responsive.

### Network status and default widget stack on 24V669

On J490 with NAT, a guest HTTPS request to Apple's captive portal returned
Success while World Clock displayed a Wi-Fi warning. CoreWiFi reported no
interface or SSID and zero warning flags. In BreadBoardFramework, trace
`WifiMonitor` from registration for events 2 and 0x26 to the SSID presence
test at 0x253c55ae8 and the flags check (mask 0x8001) at 0x253c55068.
The VM has an IP path without a radio.

`system-breadboard-exp-wired_network` observes that path in BreadBoard.
For an interface monitoring SSID changes it supplies empty SSID data
only when the real value is absent and Network reports a satisfied,
non-loopback path with IP and DNS. Transitions notify the same observer.
The real warning flags remain in use. This tests path availability, not
the reachability of individual servers.

The 24V669 BreadBoardFramework analysis records are
`ev_5153e13947a8fba1336527c09423da59acae2e34639787e856ba032b240c0601`
(registration),
`ev_fa1083d5631ba0f9cc5eb39b8ef9410895bf058b5d9e5ad0a307bc62c3a8f152`
(SSID) and
`ev_e4e06e7101109c45a5f14f9f5fe3c172d5d2af8068a906164e679612e050066d`
(warning flags).

The signed BreadBoard executable has 24 bytes of header padding. Its
empty 16-byte LC_DATA_IN_CODE directly precedes LC_CODE_SIGNATURE.
Reclaiming the empty command makes room for the 40-byte weak load of
`/usr/lib/vphome` while retaining space for signing. The installer
rebuilds from the executable backup so the display lookup and all three
runtime selections can be removed independently. The library reads
`/usr/share/vphone/HomeView.plist` in BreadBoard only.

Charcuterie logged `proactive_never_answered` for the default stack.
Tracing BreadBoard startup showed that the recommendation service
actually produced three widgets. Even when supplied synchronously,
the grid logged `Default stack first update cancelled`, followed by
`widgets=0 following=true` and a `prewarm_guest` write. A concurrent
duetexpertd crash alone does not explain the empty tile.
In the 24V669 app grid builder, follow `Features.widgetSmartStacks` to
the branch at 0x2543165f8. The enabled path asks for the default stack
at grid index 2. The other path invokes 0x254317b68 twice at indices
2 and 5. Testing the latter produced Weather Unavailable and an Open
Music prompt. Weather reported an AMS fetch error and location access
was off.

`system-breadboard-exp-widget_fallback` selects the single-widget path.
It backs up BreadBoard.plist, replacing the development phase with
`Enabled=false` for `widgetSmartStacks` alone. The two keys cannot
coexist. BreadBoard's library selects Calendar Month for the non-personal
systemSmall Weather widget constructed by Charcuterie without a persona
or activity. The extension, container, kind and family come from the
guest's Chrono catalog. Regular Weather, ambient widgets and the Music
slot are outside this substitution. Deselect the widget patch and update
the guest environment to return to the original Smart Stack layout.

Verified on the unpaired J490 with bundle `2.20.0-local.f8ee8afe` on
2026-12-14. With NAT, World Clock showed no warning and guest HTTPS
returned Success. With the network device removed, the Wi-Fi warning
returned. Restoring the original NAT configuration cleared it again.
The app grid showed December with the 14th highlighted even offline.
Tapping the tile presented Calendar's recognition prompt. Back showed
the public month view, where scrolling and Today both worked. No
personal device, account or location was configured. This workaround
does not repair personalized stack recommendations or Weather fetching.

### Home gesture on 24V669

An upward swipe from the clock brought up the drawer, but the same swipe
inside World Clock left the app in front. BreadBoard's UIKit log identified
`ShowAppDrawer: Began` in the foreground app. The system gesture coordinator
registered ShowAppDrawer enabled at priority 1 and DismissApp disabled at
priority 2. The foreground transition did not switch the two. The HID edge
flags and coordinates already reached the system gesture window.

`system-breadboard-exp-home_gesture` tracks these two named recognizers
when Charcuterie registers them with the system gesture manager. It observes
FrontBoard's `app-` scenes as they are parented. If an active foreground
app still has the drawer gesture instead of dismissal, it swaps enablement
until the last foreground app leaves. The shell handles gesture thresholds,
cancellation, animation and the destination. The adapter does not send a
Home key or change the VM's touch coordinates.

Verified on J490, bundle `2.20.0-local.2e5e936a`, using the windowed
Launchpad swipe path. From the drawer, open World Clock, swipe from
(542, 1065) to (543, 454) in 300 ms and capture the screen immediately.
The drawer returned at the same scroll position, including on a second
launch. The log reported app dismissal enabled on entry and disabled on
exit. Settings stayed open after a 22-pixel edge drag, scrolled from
(502, 890) to (505, 340), and dismissed on the full edge swipe. Timers
also returned to the drawer. Launching World Clock directly over the
idle clock returned to the clock. The subsequent upward swipe opened
the drawer. Waiting for the idle clock alone does not verify dismissal.

## Tested result on 27.2

The earlier 27.2 validation used a separate `HomeView` installation on
HomeAccessory17,1 / J490, HomeView 27.2 (24V514), cloudOS 26.4 (23E5207q), with
8 CPUs, 8 GiB RAM and a 64 GB disk. Its host and guest bundle was
`2.15.0-local.176e4e80` with the VM-specific setup bypass enabled. Shipped
`homeview` still defaults to native setup. The `native-setup` stopped snapshot
preserves the working Hello/proximity-setup state before enabling the bypass;
`native-baseline` preserves the earlier clean boot before the compatibility
repairs, for reproducing the original display-service failure.

Verified after the two scoped sandbox exception repairs: native Hello and
Hold iPhone Nearby setup, actual UserProfiles guest-profile retrieval,
bypass enable and exact preference restoration on disable, stable BreadBoard,
framebuffer at 1088 square / 544 square points / 2x, virtual USB touchscreen,
and native touch navigation dashboard → World Clock → Add City → Close →
dashboard. No clock, account, HomeKit or provisioning choices were saved.
`device.info` now completes. Final boot has setup pending false, setup_done
false, no Setup.app process, and stable BreadBoard PID 39. The host window's
OS subtitle uses the tvOS platform independently of remote-versus-touch input.

Guest DNS resolution of `captive.apple.com` and a bounded HTTPS fetch of its
connectivity success page both work. The dashboard still shows Weather
Unavailable and a connectivity warning; those higher-level services have not
been provisioned or validated. HomeView-shell accessibility discovery still
uses IcliKit's PineBoard fallback and cannot verify the shell foreground;
accessibility in native World Clock works. Panel density/dimensions remain
provisional, and audio, camera and physical-device proximity pairing are not
validated here.

Screenshots (local build artifacts, not firmware inputs):

- `.build/homeview-validation/native-setup.png`
- `.build/homeview-validation/dashboard.png`
- `.build/homeview-validation/touch-city-dialog.png`
- `.build/homeview-validation/current.png`

Final code validation: VPhone bundle build/admission and installed-bundle
preflight pass; 57 patch catalog/resolution tests and 400 daemon logic checks
pass for the runtime repairs. Earlier model/device-tree suites remain recorded
below. No Python files were added.

## Evidence and scope

Inspected 2026-10-30, using the supplied Pallas SoftwareUpdate response, extracted
AssetData at `__tvOS/HomeViewBundle`, and root filesystem at
`__tvOS/__HomeView_27.2` under the operator's `_AppleOSImages` directory. These
began as firmware observations. The subsequent clean VM restore and first
runtime failure are recorded below; usable native UI and touch remain unverified.

The Pallas response advertises a full, encrypted AEA update for 27.2, build
`24V514`, supporting `HomeAccessory17,1` and `HomeAccessory17,2`. Its
`SupportedDeviceModels` array names only `J490AP`; the extracted boot manifest
covers both products and includes both `DeviceTree.j490ap.im4p` and
`DeviceTree.j491ap.im4p`. Keep both board identities rather than aliasing J491 to
J490. This asset is not a restore IPSW. The initial implementation uses the
existing Apple TV HD restore-base/OTA-userland workflow. A later clean restore
reached vphoned and backboardd, but the native shell crashes before usable UI.

## Device presentation

Decoded both unencrypted `dtre` IM4P LZFSE payloads with system Compression and
parsed the flattened device-tree property and child records. The observations
are:

| Property | J490 | J491 |
| --- | --- | --- |
| root model | `HomeAccessory17,1` | `HomeAccessory17,2` |
| target type | `J490` | `J491` |
| target subtype / unique model | `J490AP` | `J491AP` |
| artwork idiom | `home` | `home` |
| artwork scale | uint32 `2` | uint32 `2` |
| artwork subtype | uint32 `1088` | uint32 `1088` |
| app Mach-O architecture | `arm64` | `arm64` |
| artwork display gamut | `sRGB` | `sRGB` |
| framebuffer identifier | string `0` | string `0` |

J490 also has product description `HomeView`, a physical SPI `multi-touch` node
with compatible `hid-transport,thirdpartyspi`, and no `horseman`, `siri-hub`, or
`supports-driverkit` property. Do not copy the donor's SPI hardware into the
virtual machine. Its virtual USB touchscreen requires the research platform's
input path and DriverKit availability.

**Display width, height, and PPI remain unverified.** A 1088 × 1088 virtual canvas
and its chosen density are provisional bringup configuration, not a recovered
panel specification. The artwork subtype alone does not establish a square
panel. Only the 2× scale is directly confirmed by the board trees. The firmware
also contains `System/Library/Display/J490/159-od.bin`; its presence does not
establish geometry without a format-aware interpretation.

## Native shell and setup

`System/Library/LaunchDaemons/com.apple.BreadBoard.plist` declares an
`EmbeddedHomeScreen`, runs as `mobile`, and keeps
`/System/Library/CoreServices/BreadBoard.app/BreadBoard` alive. Its Info.plist
names bundle `com.apple.BreadBoard`, AppleTVOS 27.2, and `UIDeviceFamily` values
3 and 8. The executable delegates to BreadBoardFoundation and
BreadBoardFramework. This is a separate home-screen shell from Apple TV's
PineBoard and HomePod's SoundBoard.

Extracted the following libraries from the supplied dyld cache into scratch
storage with `ipsw dyld extract --slide --objc`, then opened them with REA/Hopper:

| Image | Extracted SHA-256 |
| --- | --- |
| BreadBoardFramework | `f3336f3e9aade1bdfb02fcb50a10880f42c26f892119f635a29aa9e97573bd93` |
| PlasterBoard | `eab287030957f20a1fc01ff955244fef995f70599fe5d7cad84a3b6e9a814096` |
| SetupAssistant | `98839ae56bab964195fa9e333c238640a9f5deb3525104f15fed5fd4e641c81f` |

BreadBoardFramework contains a Buddy presenter and a log for Buddy reporting
setup configuration complete (REA
`ev_bc929f1c0f4b7e7e922f924824529734a8e91f15ed7a567b4ead85a159308940`).
PlasterBoard imports `BYSetupAssistantNeedsToRun` and contains
`PLSetupAssistant.Monitor` (REA
`ev_6f2d43c1eac88b80251d26254d9a76334d29c8de8e64df24ba86b398736b8ea2`).
Those strings identify the path but do not by themselves prove its behavior.

SetupAssistant provides the useful implementation evidence:

- `_Internal_BYSetupAssistantNeedsToRun` at analysis address `0x1a72d0aa8`
  first reads `ForceNoBuddy` through `BYPreferencesController.buddyPreferences`.
  A true value returns false. Otherwise the HomeAccessory branch reads
  `SetupDone` and returns its inverse. It does not take Apple TV's additional
  upgrade mini-buddy path. REA
  `ev_80062f779da35c9d883b73d5df5b64dbdd7e836a89c033a9cf6f15d8edc59037`.
- Public `BYSetupAssistantNeedsToRun` at `0x1a72c9890` independently checks the
  same `ForceNoBuddy` override before the cached launch sentinel. REA
  `ev_bb935bac166764c4f67ee86246c4d3765b74fe7a049cc284d3837ed552fbe6e2`.
- `BYSetupAssistantHasCompletedInitialRun` at `0x1a72d0d58` returns true for
  `ForceNoBuddy`, otherwise reads `SetupFinishedAllSteps`. REA
  `ev_d400f50b3f8f9ec501e79a941a41c9930cedcf914f3bdda860ea77bfb12dc782`.
- The `buddyPreferences` singleton initializer at `0x1a72d75d4` passes the
  `com.apple.purplebuddy` domain to its initializer. REA
  `ev_cb855ce0e90c1720e643fc55cd2afe19dfab9998e3fe695ae32078208c32cc4c`.
  The shared-cache Objective-C selector stubs at `0x1a806dcc0` and
  `0x1a8004800` were decoded and their selector data read to confirm
  `buddyPreferences` and `boolForKey:` respectively. Preference reads use
  `CFPreferencesCopyValue` with the controller's domain, current user, any host.
- `BYSetupAssistantPrepareLaunchSentinel` at `0x1a72d109c` evaluates native
  setup state and publishes transitions through the donor framework. REA
  `ev_42c8fe42dfebb1f8ee69566e8131a8137daf6e3ccf08ea7b68f083152e69f570`.

Addresses above identify this analyzed build only. They are not patch offsets
and must never be used by runtime patch logic. Hopper's function dossiers do not
provide complete function body ranges; recovered pseudocode and indirect calls
retain that limitation. All REA native sessions were closed after inspection.

## Optional setup bypass

The existing native setup maintenance executable has a `--homeview` mode. It
runs as mobile (uid/euid 501), verifies HomeAccessory17 or J490/J491 hardware
identity, and reads `/usr/share/vphone/HomeViewSetup.plist`. When enabled it sets
only `ForceNoBuddy` in mobile's `com.apple.purplebuddy` preferences. It does not
set `SetupDone`, change HomeKit or account state, or terminate HPSetup processes.

Before mutation it atomically saves the exact prior value, including absence,
in `HomeViewSetupOriginal.plist` under mobile's
`Library/Application Support/vphone`. Repeated enabled runs preserve the
original journal. Removing the enabled policy restores that value, verifies the
native setup state and launch sentinel, and only then removes the journal.
`HomeViewSetupStatus.plist` records the native API results and errors. The
maintenance launch entry must remain installed for a later deselection to
restore the saved preference.

The underlying state helper now accepts an explicit key list. The HomePod
wrapper continues to use its original two completion keys. HomeView uses only
`ForceNoBuddy`; journals from one key set cannot be applied as the other.

## Validation and remaining bringup work

Host native state tests cover an originally absent, false, and true
`ForceNoBuddy`, repeated enabling, exact restoration, unrelated setup choices,
and rejection of a journal from the other mode. Existing HomePod journal and
process-ordering tests pass. The guest sources pass a tvOS arm64e syntax check
with `-Wall -Wextra -Werror`. These checks do not establish that BreadBoard
starts, touch reaches it, or the notification dismisses an already-presented
setup scene on a VM.

On a fresh machine, first validate OTA staging, model detection, restore-base
handoff, the shared-cache/kernel compatibility, paravirtual graphics, and the
native BreadBoard setup screen with the bypass off. Then validate touch on the
virtual USB input path. Enable the bypass and inspect both its status plist and
the shell's visible response; expected native results are `NeedsSetup=false`
and `CompletedInitialRun=true`. Disable it and repeat after reboot, checking
that the journal restores the original override and setup choices remain
unchanged. Capture serial logs and the first failing process before adding
further compatibility patches. Audio, camera, proximity, HomeKit provisioning,
account services, and final panel geometry remain unvalidated.

## CLI workflow

The `homeview` preset is selected automatically for either supported product.
The native setup screen remains enabled by default. Choose 27.3 for the
native IPSW. Only the 27.2 OTA requires macOS 27 to unpack LZRAVEN.

```zsh
vphone-cli vm create HomeView --device HomeAccessory17,1
```

Use `HomeAccessory17,2` for the J491 board. To opt into the setup bypass during
creation, export a preset through the existing patch-selection interface:

```zsh
vphone-cli fw export-preset --preset homeview \
  --allow system-homeview-exp-setup_bypass --output /tmp/homeview-no-setup.plist
vphone-cli vm create HomeView --device HomeAccessory17,1 \
  --preset /tmp/homeview-no-setup.plist
```

On an existing stopped machine, change the guest patch choice, install it, and
boot again:

```zsh
vphone-cli fw set-patches HomeView --preset homeview \
  --allow system-homeview-exp-setup_bypass
sudo vphone-cli cfw update-environment HomeView
vphone-cli vm launch HomeView
```

Return to native setup by setting the `homeview` preset without the allow
list, updating the environment, and rebooting. The helper stays installed even
when off so it can restore its original preference journal at the next boot.
The helper does not claim that accounts, activation, networking, or HomeKit
provisioning completed. The installer admits only the HomeView guest patch
subset; Apple TV setup/focus/activation adapters and HomePod-specific patches
remain excluded.

This catalog adds the `homeView` family and `homeview` preset to the
Launchpad/CLI contract. Both components move to series 2.15, and Launchpad's
minimum bundle and device-to-preset mapping are updated together.

Validation on 2026-10-30: all 701 VPhoneCoreKit tests, 109 selected firmware
catalog/resolution/device-tree tests, and 32 patch-model tests pass in Xcode.
The native setup journal/process tests and Launchpad bundle-name/binding tests
also pass, including HomeView standalone restore classification. Both the
finished VPhone 2.15.0 scheme and Launchpad build successfully in Xcode. The
bundle passes admission and a separate deep/strict signature verification.
CLI smoke checks confirm both catalog identities, their separate OTA cache
names, the default-disabled setup patch, and export of an opt-in preset.
A network-backed `fw prepare --list` check could not resolve its server in this
execution environment. No firmware download, restore, or VM runtime result is
claimed by these checks.

## First clean runtime, 2026-10-30

The first attempt through an installed 2.14 Launchpad accidentally applied its
older non-HomeView slimming behavior. It is not a valid native baseline. A fresh
restore through the lower-level HomeView-aware path replaced that state before
the observations below. The clean Data volume reports `setup_done=false`,
setup pending, and service profile `none` (`record=null`, `disabled=[]`). No
setup preference or UI input was changed during this baseline inspection.

The clean VM reaches guest vphoned and `backboardd`. The actual macOS VM window,
captured through CUA, remains black with the white Apple boot logo. The window
reports HomeView, iOS 27.2.0 and a guest NAT address. This is boot graphics, not
evidence that BreadBoard renders a native HomeView scene. `device.info` and the
guest-dependent host screenshot request hang, while independent process, file,
service and crash-list RPCs continue to answer. The stalled diagnostic clients
were stopped. No successful guest screenshot or accessibility hierarchy was
obtained, so there was no eligible setup control to touch.

`services.print` shows `com.apple.backboardd` running as mobile, PID 75, one
launch and no exit. Its advertised endpoints include
`com.apple.backboard.display.services`, `com.apple.CARenderServer`, and the HID
services. `com.apple.BreadBoard` is installed and launched correctly, but its
service record shows eight runs and eight successive SIGTRAP crashes, with a
roughly ten-second relaunch cadence. This is a shell initialization failure,
not failure to import the launch daemon.

The pulled `BreadBoard-2026-10-30-191634.ips` (PID 319) reports
`EXC_BREAKPOINT` / `SIGTRAP` on the main thread:

```text
BKSDisplayServicesStart + 436
-[BKSSystemShellService initWithConfigurator:] + 716
-[FBSystemShell _initWithOptions:] + 664
FBSystemShellInitialize
BreadBoardFramework
```

The inspected donor BackBoardServices extraction has SHA-256
`f78622e9194149789fa2804cf69ee6c232160f07350e48920183687a27c1f7c3`.
REA inspection of `BKSDisplayServicesStart` at analysis address `0x19d2dca20`
shows that the fault at `+436` is the assertion for a **nonzero main-screen
query result**, rather than either of the later zero-width/zero-height
assertions. Evidence:
`ev_af213f97676042412efe1eed3a949f9eaf0b4ac9d63fffd56284337923b52723`.
Its `__BKSDisplayServicesGetMainScreenInfo` helper at `0x19d2dccf4` calls
`__BKSServerPortHelper` for `com.apple.backboard.display.services`, then makes
the main-screen MIG query. Evidence:
`ev_be76b6a28e2a7ad9a11695498345d971ab123e931d6932beda4a1d8e30f8b2b9`.
These addresses are evidence for this build only, not patch anchors.

Donor BreadBoard entitlements, decoded with `codesign` and `ldid -e`, explicitly
select `com.apple.private.sandbox.profile:embedded = temporary-sandbox`. Their
existing global mach-lookup exception list includes the system-app-server,
backlightd and AttentionAwareness services but omits
`com.apple.backboard.display.services`, `com.apple.CARenderServer`,
`com.apple.iohideventsystem`, and the backboard HID services. This resembles the
already documented Campo failure on a 27-series userland with the 26.4 research
kernel. The combination of the native communication assertion, the live
backboard endpoint, and the missing donor exceptions supports the same repair.
**A direct BreadBoard sandbox denial was not captured:** a bounded twelve-second
kernel live-log sample contained unrelated Protobox/Autobox denials, and the
BreadBoard live-log sample was empty. Historical `log show` could not run
because this guest does not contain `/usr/bin/log`.

The new `system-breadboard-exp-mach_lookup` declaration merges the existing
Campo backboard/frontboard service set into BreadBoard's own entitlements,
preserving its other entitlements and a backup for reversal. It is enabled by
the `homeview` preset only. **This is a targeted hypothesis pending the updated
bundle's runtime retest.** Do not count it as a successful native UI or touch
fix until BreadBoard stays alive and the setup screen renders.

The baseline also produces repeated `duetexpertd` crashes at
`ATXEnableMobileAssetDataVault + 580`, with the recorded assertion
`Failed to initialize datavault for DuetExpertCenterAsset`, and ProxiedCrashCopier
crashes. They are separate observations; fixing the BreadBoard communication
path does not establish that these services recover. No setup-bypass runtime
test was performed while the shell could not initialize. All REA sessions were
closed after the static follow-up.

## BreadBoard entitlement repair retest

Retested installed bundle `2.15.0-local.ceb99033` after its guest environment
update. The installer merged fifteen previously absent services into
BreadBoard's existing exception list (73 total). Native guest screenshot
capture now succeeds; `/tmp/homeview-native-before.png` and
`/tmp/homeview-native-after.png` show the 1088-square virtual display with the
Apple boot logo. No native setup control is visible. `ui.tree` fails with
`frontmost application could not be verified`, so no touch was attempted.

The original display-service assertion is gone. BreadBoard reaches its
UIApplication main loop, then crashes on a cooperative Swift task. The new
`BreadBoard-2026-10-30-192039.ips` (PID 249) has
`_assertionFailure(_:_:file:line:flags:)` followed by BreadBoardFramework offset
`0x1b4b2c`. REA maps that continuation to a fatal error in
`BreadBoardFramework/PersonaIdentifier+Personas.swift`, line 118:
`failed to retrieve guest persona identifier: `.
Evidence: `ev_ecd077dff6ab3a600304541c83d3258a4d5d86d0065bf439eacf714858545c5f`.
The caller creates `UPProfileStore` and asynchronously retries the
`UserProfiles` Swift `guestProfile()` API. This is a separate dependency from
the initial display-service failure; it is not an assertion to bypass.

`userprofilesd` is running as mobile (PID 131), with one launch and no recorded
crash. A read-only scripting probe confirms that UserProfiles selects
`UPProfileStoreCoordinator`, rather than its unsupported-platform null source.
Static `_makeProfileStoreSource` corroborates that distinction (REA
`ev_6a6ce20de08f0343d0c04a6418221da2455de8cae9010edc6b25433e00d35221`).
There are no dedicated multiuser/persona/guest capabilities in either donor's
product-property inventory. The daemon's unsupported-guest-profile branch
would return code 2 with `This platform does not support the guest profile`
(REA `ev_68b03ef664942205bb648dc6d4defb364b0836cd491f65d0923166b1e0abecd3`).

A bounded native Foundation diagnostic, run as mobile with the observed
UserProfiles read-write entitlement, successfully retrieves an empty profile
snapshot with no error. Its read-only `fetchGuestProfileWithCompletion:` call
returns `UPProfileStoreErrorDomain` code 1 (`InternalError`), with underlying
`NSCocoaErrorDomain` code 4099:

```text
The connection to service named com.apple.mobile.keybagd.UserManager.xpc
was invalidated: Connection init failed at lookup with error 159 - Sandbox restriction.
```

This establishes a failed native dependency lookup rather than absence of
ordinary profile records. A second mobile diagnostic added BreadBoard's observed
UserManager client permissions: both service exceptions and persona
fetch/setbundle entitlements. It returned the identical underlying sandbox
restriction, while snapshot retrieval still succeeded. Merely adding those
client permissions does not repair the request; combined with the daemon's
native call path, this points to the daemon-side dependency. This rerun took
place after the root investigation enabled the optional setup policy, so the
persona failure also survives that policy. BreadBoard's donor already has
both UserManager service exceptions and persona fetch/setbundle entitlements.
The userprofilesd donor selects `temporary-sandbox` and has persona
create/delete/fetch entitlements, but its global exceptions include
`com.apple.mobile.usermanagerd.xpc` and omit
`com.apple.mobile.keybagd.UserManager.xpc`. Its native
`UPDPersonasController.createGuestUserPersonaWithCompletionHandler:` calls
`UMUserManager.sharedManager` then
`createUserPersona:passcodeData:completionHandler:` (REA
`ev_ebe027049ce1a2b12e292d54d05e5437dff379ab8d281b0687a425298893e4eb`).
The missing backend exception is therefore a focused candidate, pending
caller isolation and runtime repair validation. No profile reset, synthetic
persona, account enrollment, or setup completion was performed by the
diagnostic.

## Native setup renders after the backend lookup repair

Bundle `2.15.0-local.dc3b7ead` adds only
`com.apple.mobile.keybagd.UserManager.xpc` to userprofilesd's own lookup
exceptions. With the optional setup bypass disabled and its saved override
restored, the native maintenance status reads `Enabled=false`,
`Succeeded=true`, `NeedsSetup=true`, `CompletedInitialRun=false`.

On this boot BreadBoard stays alive as PID 38, with last exit status zero.
The actual native `Setup.app` appears as PID 234. The first screen renders the
orange animated Hello scene and `Hold iPhone Nearby`; screenshots are
`/tmp/homeview-native-working-before.png` and
`/tmp/homeview-native-working-after.png`. Guest geometry is 544 × 544 points
at scale 2, matching the configured 1088 × 1088 virtual canvas. The host
reports `mouse_uses_pointer=false`. No clipping or overlapping text was seen
on this screen. This confirms the chosen virtual canvas works for initial UI;
it does not establish the physical device's panel geometry or density.

The accessibility tree exposes only a non-clickable `InstructionText` label,
so this native proximity-setup screen offers no actionable button to test
without provisioning. One harmless host touchscreen tap at the label center
(272, 463.75 points; 544, 927.5 screenshot pixels) is accepted. The recaptured
tree retains the same Setup PID, with the instruction now reading
`Make sure iPhone Bluetooth is on.` The instruction may rotate independently,
so this is not proof of a touch-triggered navigation transition. It confirms
host input submission; interactive native-control touch behavior still needs
a screen with an actionable control. Setup remains pending and `SetupDone`
remains false; no account or HomeKit provisioning was performed.

The same mobile native diagnostic with the matched UserManager client
entitlements now returns an actual `UPGuestProfile` with a native persona UUID
and **no NSError**. Snapshot retrieval also succeeds. This result, together
with the unchanged healthy BreadBoard PID and visible native setup UI,
validates the scoped userprofilesd backend lookup repair for this build. It
does not depend on the optional setup bypass. The diagnostic binary is staged
only in guest `/var/tmp` for investigation and is not a shipped component.

## Final native touch and setup-bypass validation

The same `.dc3b7ead` bundle was booted with the optional bypass on. Its native
maintenance verification reports `NeedsSetup=false` and
`CompletedInitialRun=true`; guest `setup.status` reports `pending=false`,
`running=false`, while `setup_done` remains **false**. Thus the bypass does not
write setup completion flags. The earlier off-mode boot restored its saved
override and rendered native Setup, validating the policy's inverse as well.

BreadBoard remains alive as PID 39, last exit zero. The native HomeView home
screen renders a green dashboard with the large date, month calendar, analog
clock and weather area. `/tmp/homeview-bypass-home.png` records this state.
The weather area initially displays loading placeholders, then explicitly
`Weather Unavailable`; World Clock advertises `No Internet Connection`.
No account or HomeKit provisioning was attempted to change that state.

Touch navigation is now verified against native actionable controls, using the
host's virtual touchscreen path:

1. A dashboard clock tap opens native World Clock (PID 358). The home shell's
   AX foreground detection is unavailable, so that initial tap used the
   screenshot as a bounded fallback. Once World Clock is foreground its
   accessibility tree reports its actual labels, buttons and hitpoints.
2. A host touch at its fresh Add hitpoint (477, 477 points, converted to
   954, 954 screenshot pixels at 2×) opens `Choose a City`.
   `/tmp/homeview-bypass-after-touch.png` records the native sheet.
3. A host touch at the sheet's fresh Close hitpoint (56, 56 points; 112, 112
   pixels) dismisses it. The recaptured tree again shows only the original
   Cupertino and New York clocks. No city or preference was added.
4. An upward gesture returns to the dashboard, verified in
   `/tmp/homeview-bypass-final.png`. The VM is left running in this state.

No overlapping or unexpectedly clipped controls were observed in the home
dashboard, World Clock or city chooser. Normal partial list content below the
viewport scrolls beyond the panel. The 1088-square virtual canvas is usable
for these verified native scenes; the physical display size/PPI remains
unestablished.

The one `device.info` retry also completes after the native shell boots,
reporting `model=HomeAccessory17,1`, native software `27.2.0`, kernel `25.4.0`
and a 544-square logical screen at 2×. Independent service checks after the
touch test still show BreadBoard PID 39 with no exit, and setup remains
suppressed without marking it done.

One automation limitation remains: on the HomeView dashboard,
`apps.foreground` incorrectly attempts the Apple TV `com.apple.PineBoard`
fallback and reports PID zero/unverified; `ui.tree` therefore cannot inspect
the shell. Foreground application AX works, as demonstrated by World Clock
and its city chooser. This does not prevent host touch input or native UI
operation, but shell-specific accessibility discovery needs a HomeView port.

The temporary diagnostic path `/var/tmp/homeview-profile-probe` was checked
after the final test and is absent. No diagnostic helper ships in the guest
environment. No REA or device-control session remains open, and no further
setup/account/provisioning action was performed.
