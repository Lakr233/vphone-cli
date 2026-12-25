[Patch comparison](../0_binary_patch_comparison.md)

# Apple TV

## The setup patches look at the guest (2026-12-25)

All four named tvOS 27.2. An Apple TV 4K on 27.3 or 27.3.1 lost the focus adapter, the
local activation (setup then fails with -71136) and the PineBoard lookup (setup stays
black). The presets are the same, and no release is named now:

| Patch | What decides |
| --- | --- |
| `system-setup-exp-deferred_focus` | `/Applications/Setup.app/Setup`, and its window class with the WaffleIron focus system. A guest without the app has nothing to patch; an app without the window is a miss. The library itself compared the version again; it only checks the classes and method types it uses now |
| `system-mobileactivationd-exp-tv_activation` | The `should_hactivate` method, found as on iPhone |
| `system-setupbackground-exp-pineboard_lookup` | SetupBackground's own entitlements. One that has the lookup is left alone |
| `system-tv-exp-legacy_setup` | An app with the bundle identifier `com.apple.purplebuddy`. Without it the changed flags would leave the guest with no setup, so that is a miss. Still off in every preset |

## Apple TV RootHide bootstrap and environment hooks (2026-10-26)

No new
declaration or instruction patch. An arm64e Apple TV now admits
`system-launchdaemons-boot-environment` and
`system-launchd-boot-jetsam_panic_guard_bypass`
(`FirmwareGuestPatchResolution.tvArm64eGuestPatches`); both stay blocked in
`tvos` and `tvos-4k` and on the plain-arm64 HD. On TV the environment is
`launchdhook-vphone.dylib` and `SystemHook-vphone.dylib` alone, their
`LC_BUILD_VERSION` rewritten to tvOS (`MachOBuildPlatform`) and re-signed at
install, with `/vh`; turning it off removes them. The launchd patch is
unchanged: on `tv4k`'s tvOS 26.6 arm64e launchd it rewrote `tbnz w0, #0,
0xdac4` at `0xDA68` to `b 0xdac4` (anchor `jetsam property category`) and
`/vh` went in as `LC_LOAD_WEAK_DYLIB`. With both on, `tv4k` booted to the
home screen with SystemHook in every process and the vphoned RootHide root
as `VPHONE_JB_ROOT`; with both off again launchd came back from its backup
and the libraries and `/vh` were removed. vphoned installs Irisin's
`appletvos-arm64e` package as the RootHide bootstrap on any tvOS guest and
refuses rootless there; both were validated live on `tv4k`. See
[tvOS support](../Firmware/tvos_support/vphoned-and-roothide.md#roothide-bootstrap).

## Apple TV remote and native Setup (2026-10-24)

The current
`tvos-4k` preset selects `system-setupbackground-exp-pineboard_lookup`
and blocks `system-tv-exp-legacy_setup`. The environment update
restores the original CompanionServices flags from their backup, returning
to the new Setup app. Live debugger inspection localized Select's failure:
Hello's native focus target exists but is deferred; a directional press
commits it, after which Select executes the ordinary Hello callback and
opens Language. `system-setup-exp-deferred_focus` installs a tvOS dylib into
Setup via `/tf`, preserving its original entitlements and a reversible backup.
Its adapter uses native TV button-focus policy (`0`) only for an active key
Setup window whose WaffleIron system has default deferral (`3`) and no explicit
override. It observes scene/key/focus updates, preserves other overrides, and
uses UIKit's own preferred-focus machinery and eligibility checks. Earlier
focus-initialization prototypes expired after the native 60-second idle timer.
A live policy-0 test retained focus past 80 seconds and Select entered the
native country picker. The adapter changes no
pairing, drawing, ScenePhase, window suppression or setup-completion state.
This patch is selected only by `tvos-4k`; legacy setup remains off.
Installed cold-boot testing passes the first Select after more than 65 seconds
idle at Hello, without directional priming or a debugger. Completed
AX/button taps now survive panel focus loss; pending holds are cancelled and
neither may cross a guest reconnection. The actual AX-button/queue harness
covers this live-discovered delivery failure. See the
[input investigation](../Firmware/tvos_27_setup_input.md). Remote clicks, holds,
Home/Settings navigation and Control Center have passed live testing.

Native Setup then reached manual activation and failed with -71136. The
matching tvOS mobileactivationd retains the existing `should_hactivate`
local-state path, but the TV preset had excluded it. The new declaration
`system-mobileactivationd-exp-tv_activation` reuses that unchanged patcher,
selected only by `tvos-4k` and admitted only for arm64e Apple TV. The installer uses one activation declaration per
device, retaining the existing backup/revert path. Installed native Manual
setup now advances past activation to room choice and Terms & Conditions.
Cold boot of `a4b9ffc4` exposed a packaging failure: the final Setup bundle
seal discarded the entitlements preserved by `patchMachO`, causing native
TCC Bluetooth usage-description crashes. Both applying the focus adapter
and restoring its backup now preserve original entitlements through bundle
sealing. Corrected bundle `da14d7a4` retains the full pristine entitlement set
byte-identically and passes the idle/AX input test. After user-confirmed Terms,
native Setup completes to Home with its own SetupDone/TVBuddy completion
flags true and TVSetupVersion=15. The original VM is also updated, with its
prior setup and data preserved. Navigation, Control Center, Siri search,
Power sleep and TV wake pass; audio effects without active media remain
unverified. A final read-only daemon correction uses TV version/completion
policy instead of the iOS setup version; 376 logic checks pass. Its bundle
`9ffd2d6e` is installed on both machines. Final cold boots report TV setup
and current versions 15, pending=false, and no Setup process. The clone
returns directly to Home; the original remains running with its data intact.
Both receipts have zero pending changes and legacy setup off.

## Apple TV 4K, 4th generation (2026-10-23)

`AppleTV18,1` / `J265AP`
reuses `tvos-4k`, the Apple TV HD 26.6 restore base, and cloudOS 26.4 beta
(`23E5207q`). Its only catalog release is the supplied Pallas tvOS 27.2 beta
OTA (`24K120`; asset alias `24K6120` shares the archive). OTA manifest
validation refuses other OS versions for this board. Patch discovery preserves
the recorded J265 identity over the HD manifest, and Launchpad selects the 4K
preset. The real OTA staged its
J265 tree and all 42 chunks; `fw patch` processed all 11 components with 239
patches, and the selected cache patchers passed dry runs against its userland.
Launchpad and the bundle move to series 2.13 so earlier Launchpad builds cannot
choose the HD preset for the new device. Restore and full CFW installation
completed on 2026-10-24. The guest daemon reports AppleTV18,1 / 27.2.0;
rendering initially stalled in SetupBackground and then reached the animated
4K Hello screen after repairing its service lookup. Select did not advance
the new Setup scene; no Hello-handler entry appeared in a live log capture.
Live validation exposed a missing sandbox lookup in the new SetupBackground
app: a native probe with its original three entitlements took 15.049 seconds
to initialize PBSDisplayManager; adding only
`com.apple.security.exception.mach-lookup.global-name = [com.apple.PineBoardServices]`
reduced that to 0.005 seconds. The 10-second scene watchdog kills the original
before initialization returns. New declaration
`system-setupbackground-exp-pineboard_lookup` targets that app's entitlements,
applies only to 27.2, and remains opt-in; the installer also
requires an Apple TV identity. It preserves all existing entitlements and
backs up the executable for reversal through `cfw update-environment`.
The supported `tvos-4k` preset instead selects `system-tv-exp-legacy_setup`
for 27.2: `TVSetupV2.Enabled = false` and `TVSetupV2HW.Enabled = false` in
`System/Library/FeatureFlags/Domain/CompanionServices.plist`. PineBoard then
selects the native TVSetup retained in this OTA. A cold-boot experiment
reached its 4K Language screen; consumer HID and native keyboard Down/Up
moved focus to Simplified Chinese and restored English. This does not
complete setup or select a language. Both feature dictionaries are required;
metadata, unrelated flags and encoding are preserved, and a `.bak` supports
reversal through the normal guest patch selection. All 59 focused tests
passed. The installed final bundle `2.13.0-local.aaf2152c` cold-boots to
Language on two cold boots (vphoned in six and five seconds) with the
temporary override removed and no crash reports. Its System `.bak` matches the
original plist and SetupBackground is restored byte-identically. Native
Return advances to Region; Escape returns to Language, without completing
setup. No instruction patch or new preset is introduced. The installer promotes the
installed TV OTA's SystemVersion after committing its private disk clone,
fixing the host's stale 26.6 restore-base label. See
[bring-up notes](../Firmware/tvos_support/apple-tv-4k.md).

## tvOS 27 on the Apple TV 4K (2026-10-16)

No new patch. The 4K's tvOS 27.0
(24J361) OTA goes over the HD's 26.6 IPSW, and the plan resolves for the OTA's
version. `system-tv-exp-ota_userland` now applies from 26.0 on (it was gated on
26, so a 27 plan dropped it and the HD userland booted and panicked). The
`tvos-4k` preset and arm64e TV admission add the iOS 27 shared-cache patches
`dyld-boot-iomfb_force_kern`, `dyld-boot-lockdown_mode`,
`dyld-boot-lsd_embedded_reg`, `dyld-boot-maxslide` and `dyld-boot-xpc_lwcr`,
all gated on 27. Validated on `tv27-4k`: TVSetup at 2160p in the host window,
input, GPU time, vphoned. See
[tvOS support](../Firmware/tvos_support/apple-tv-4k-ota.md#tvos-27-on-the-apple-tv-4k).
