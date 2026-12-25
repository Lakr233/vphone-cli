[Patch comparison](../0_binary_patch_comparison.md)

# HomeView

## HomeView patches look at the guest (2026-12-25)

They named 27.2 and 27.3, most of them also cloudOS 26.4, so HomeView 27.4 or another
cloudOS would have lost them. Now:

| Patch | What decides |
| --- | --- |
| `system-breadboard-exp-mach_lookup`, `system-userprofilesd-exp-keybag_lookup`, `system-campo-exp-homeview_display` | The program's own entitlements. The lookups that are missing are added; a program that has them all is left alone and recorded as not applicable. There is one list for BreadBoard, with `com.apple.iconservices`, which 27.2 does not need but may have |
| `system-campo-exp-homeview_display` | The app is found by its bundle identifier, `com.apple.campo`, not by the name "Siri AI". A guest without it has nothing to patch |
| `system-breadboard-exp-wired_network`, `…-widget_fallback`, `…-home_gesture` | The class and selector names that each part of the library hooks, looked up in the shared cache. One part that does not fit is a miss and leaves the others alone |
| `dyld-exp-homeview_environment_service` | The service, its client entitlement check and both of its rejection paths. A cache without BreadBoardServices' environment service needs nothing. Still off in every preset |

The names are searched in every mapping of every subcache. On 24V514 (27.2) and 24V690
(27.3.1) all fourteen are in `.26.dyldreadonly`, a mapping without execute permission,
and eight of them nowhere else. The first version of this check read the executable
mappings alone and left out all three features on a cache that has everything.

The service lookups do not depend on the library. When the library cannot be
installed, because a name is missing or because BreadBoard's header has no room for
its load command, only the features that need it are missed and the program is composed
again with the lookups alone. Nothing of a failed attempt stays in the guest: the
library, its policy file and the changed feature flag are taken back. BreadBoard of
24V514 has the header of 24V669 and 24V690, 24 free bytes and an empty
`LC_DATA_IN_CODE` before the signature, so the library fits there too. A header with
40 free bytes after its load commands is used as it is.

## HomeView 27.3 (24V669, 2026-12-14)

The native J490/J491 IPSW
supplies its own System volume. The recorded plan marks
`system-tv-exp-ota_userland` inapplicable for that restore. HomeView
27.2 still requires it over Apple TV HD. Native setup stays on by default and distance simulation off.
The HomeView preset pairs `dyld-exp-homeview_swapend` with
`dyld-boot-iomfb_force_kern` on 27.3 / cloudOS 26.4. In the existing
method-5 call, align the input to connection +0x58 and pass 0x6e0
bytes. A size-only change from 0x830 lost every swap with a zero ID.
Both edits share one undo group. The kernel and other presets keep
their previous display behavior. Since 2026-12-23 the whole structure is
converted instead; see [iOS 27.3 swap layout](kernels.md#ios-273-swap-layout-2026-12-23).
Since 2026-12-25 no release is named: the two sizes decide, also for 27.2.
On 24V669 `system-breadboard-exp-mach_lookup` also admits the
`com.apple.iconservices` endpoint. Without it the grid shows generic
icons and BreadBoard reports Cocoa error 4099. The separate
`system-campo-exp-homeview_display` declaration applies Campo's display
service list to its HomeView executable in `/Applications/Siri AI.app`.
It does not inherit BreadBoard's IconServices or Metal compiler lookups.
On the same pairing, `system-breadboard-exp-wired_network` adapts the
shell's Wi-Fi-only status monitor to the VM network path. It shares
BreadBoard's executable backup with the display lookup patch.
`system-breadboard-exp-widget_fallback` disables `widgetSmartStacks` in
BreadBoard and selects Calendar Month for the guest grid's local tile.
`system-breadboard-exp-home_gesture` tracks foreground app scenes to switch
the bottom edge between DismissApp and ShowAppDrawer. These selections
use a single BreadBoard library with independent policy keys.
See [HomeView firmware sources](../Firmware/homeview_bringup/results.md#firmware-sources).

## Network status without a Wi-Fi service (2026-12-25)

On 24V690 (27.3.1) `system-breadboard-exp-wired_network` was installed and every app
still showed the Wi-Fi warning. launchd starts `com.apple.wifid` only on a device tree
with one of the nodes in its `_LimitLoadToDeviceTree` (`wlan`, `marconi-wifi`, …), and a
VM has none. `com.apple.private.corewifi-xpc` is not published then. BreadBoard's
WifiMonitor logs "Could not start monitoring for CWFEvents" with Cocoa error 4099 at the
first event it asks for, and gives up.

The library answers a start that fails with this one error, a lost XPC connection, as
started. Any other refusal is passed on. CoreWiFi also drops the interface's event
handler together with the connection, sometimes before the first start, so the library
remembers the one BreadBoard set. Without it a path that came up after BreadBoard had
read the first state was never reported: the warning stayed after three of four restarts
of the shell. A CoreWiFi without `setEventHandler:` therefore gets none of these hooks,
and the install reports the feature as missed.

To check it, restart BreadBoard and read its log: "WifiPublisher observed state change
from WifiMonitor true", and World Clock shows no warning. `make test-homeview-network` in
`VPhoneGuestComponents` runs the order of events without a guest.

## HomeView distance simulation (2026-10-30, runtime validation pending)

`dyld-exp-homeview_environment_service` opens only BreadBoardServices'
environment-service internal-install branch, reviewed on the 27.2 userland.
The preceding client entitlement check remains intact; no global internal
build identity is changed. The reveal follows the native Platform getter's
call and validates the service's separate rejection paths with Capstone.
Writes use cache-page re-attestation and the existing undo log. The patch is
off in every shipped preset and is admitted only for HomeView installs.
The guest RPC uses the native environment request, near/increased detail and
far/decreased detail. Native reset clears all environment overrides and
requires explicit acknowledgement. Retail runtime probes confirmed the
internal-build gate; no live distance override or patch deployment has been
performed. See [distance investigation](../Firmware/homeview_distance.md).
Offline validation passes against an APFS cache clone: unique reviewed gate,
one instruction and one page hash changed, repeat is a no-op, and undo restores
every cache file byte-identically. Finished bundle build/admission and 94
focused Xcode tests pass; the live Near/Far UI effect is still unverified.
After user authorization, HomeView received this patch and guest environment
`2.15.0-local.b1ed0817`. Native ABI validation was corrected to accept the
protocol's `Vv` (oneway void) qualifier, with a focused regression test. The
installed daemon now activates the service and fetches native detail as root.
No distance override was written by the agent; the user will test Near/Far/reset.

## HomeView guest-profile backend lookup (2026-10-30)

The BreadBoard
display exception clears its first assertion, but its native guest-profile
fetch still fails with an NSError chain ending in sandbox restriction 159
for `com.apple.mobile.keybagd.UserManager.xpc`. A mobile native probe with
BreadBoard's relevant client entitlements reproduces it. Userprofilesd's
donor sandbox lacks that lookup. New `system-userprofilesd-exp-keybag_lookup`
adds exactly that one exception to userprofilesd, preserving the native
profile/persona APIs and authorizations; it never fabricates a profile.
Selected only in `homeview`, reversible from executable backup.
Native setup bypass verification passed independently (`NeedsSetup=false`,
`CompletedInitialRun=true`, with `SetupDone` untouched). Validated on the
clean HomeView VM: native guest-profile retrieval succeeds, BreadBoard
stays up, and Setup.app renders. Touch navigation works from the bypassed
dashboard into World Clock and its city chooser.

## HomeView native shell display startup (2026-10-30)

The clean guest
reaches vphoned and backboardd, but BreadBoard traps in
`BKSDisplayServicesStart+436`, at the nonzero display-service query status
assertion, before drawing its UI. Its donor entitlements use
`temporary-sandbox` and lack `com.apple.backboard.display.services` and the
backboard HID/render lookups already repaired for Campo on the 26.4 kernel.
New `system-breadboard-exp-mach_lookup` reuses that scoped exception merger,
preserves the rest of BreadBoard's entitlements, and keeps an executable
backup for deselection. On only in `homeview`; native setup
still stays on. Validated: the display-service assertion is gone. Native
startup also needs the userprofilesd lookup repair above. No new kernel or
instruction patch.

## HomeView bringup (2026-10-30)

Adds the opt-in
`system-homeview-exp-setup_bypass`, off in every shipped preset, including
the new `homeview` preset. The existing mobile setup helper runs in an
isolated HomeView mode, journals only `com.apple.purplebuddy/ForceNoBuddy`,
verifies the native SetupAssistant gates, and restores the exact original
key on deselection. No completion, activation or HomeKit state is fabricated.
`devicetree-cfw-homeview_touch` enables DriverKit for the VM's USB HID touch
screen on J490/J491 installed trees only. The existing
`devicetree-cfw-tv_app_architecture` also copies the `home` donor's app
architecture. `system-tv-exp-ota_userland` is reused for HomeView's own
arm64e full OTA over the HD restore base; Apple TV remote/setup adapters
remain off. No new instruction replacement or kernel patch. Restore,
native setup, bypass enable/disable, framebuffer and touch are now tested; see
[HomeView bringup](../Firmware/homeview_bringup.md).

## HomeView shell Metal compiler lookup (2026-10-30)

The existing `system-breadboard-exp-mach_lookup` patch now also appends exactly
`com.apple.MTLCompilerService` to BreadBoard's global Mach lookup exception list.
Campo's shared backboard/frontboard list is unchanged. This retains the native
`temporary-sandbox` profile, every donor entitlement, and the existing executable
backup/deselection path; no kernel or shader binary is changed.

Live HomeView 27.2 / 24V514 on cloudOS 26.4 repeatedly stalled BreadBoard during
app/Home gestures in RenderBox → Metal function specialization → compiler queue
wait. A unique-source public Metal probe, signed with the installed BreadBoard's
exact entitlements and run as mobile501, failed with MTLLibraryErrorDomain3,
lookup error159, `Sandbox restriction`. Earlier identical-source probes hit
cached libraries and concealed this denial. Adding only the compiler lookup to
that probe's entitlements made a fresh unique library compile in 0.05217s and
specialize in 0.001099s. Cache-path sandbox-extension warnings remained nonfatal;
no file permission exceptions were added. Raw evidence and variant entitlements
are in `.build/homeview-distance-runtime/public-metal-*`; native consumer tracing
is in `Research/Firmware/homeview_distance_consumers.md`. Full shell retest after
deployment remains pending at this entry's creation.

Deployment retest: Xcode built `VPhone` successfully (60.743s,
`BuildProject-Log-20261030-211312.txt`); Launchpad installed
`2.15.0-local.0cfd6bd1` with policy/preflight passing and updated HomeView's host
and guest environment bindings. The installed BreadBoard entitlements differ
from b53c29c8 only by the compiler lookup. The formerly hanging bottom Home
gesture now renders the glass app drawer, native environment fetch stays fast,
and Timers visibly launches to its native preset grid. Screenshot evidence is
`0cfd-after-home.jpg` and `0cfd-timers-settled.jpg` under the runtime directory.
The entitlement merge suite passed all7 tests, including the new HomeView
sandbox-preservation/Campo-isolation regression. Native distance ABI checks
also passed. No extra patch selection or boot-chain update was needed.

Final rollout: **2.15.0-local.e2850909** adds the native app-latching explanation
to Controls, preserving the same validated compiler lookup repair. Host and
guest environment bindings updated successfully, vphoned answered in6seconds,
and an acknowledged environment reset plus independent fetch returned
Automatic/detail2/override=false/style0/backlight2. The native clock is visibly
awake. Far/Near/Far actual FrontBoard settings and UIKit scene/view traits were
verified0→2→0 in the temporary observer; the Far reduction flushes when the app
backgrounds, matching Charcuterie's explicit latching policy. No ActivityKit
permission expansion is part of this patch or the installed bundle. All guest
test timers, activities, apps, helpers and overrides were cleaned up.
