[HomeView virtualization bringup](../homeview_bringup.md)

# Firmware and tested results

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
