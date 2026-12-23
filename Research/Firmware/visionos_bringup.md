# visionOS native UI bring-up

## visionOS 27.2.1 on cloudOS 27.2

The tested guest uses the `RealityDevice14,1` restore IPSW for visionOS 27.2.1
(`24N124`) and the cloudOS 27.2 IPSW (`24B115`). The `27.2_24B119` kernelcache
recipe supplies the virtual hardware kexts and the GPU driver comes from a
temporary restore of `24B115`. On the Mac mini M6 running macOS 27.0, this
pairing reached the native Home View and Settings About after an ordinary
cold boot. Mouse clicks opened Settings and switched through Home View to
Safari, which loaded `apple.com`. The host window reported 60 fps when those
views settled, with brief dips during app launches.

![Native visionOS 27.2.1 Home View after cold boot](Assets/visionos-27.2.1-home.png)

Automated mouse-wheel input did not move the Safari page in this check.

Build and install the core bundle, then set `visionos_ipsw` and
`cloudos_ipsw` to the two local IPSW paths. The default `visionos` preset is
enough; no `--allow` and no preference set by hand is needed:

```sh
vphone-launchpad-cli vm create VisionPro-27.2.1 \
  --device RealityDevice14,1 --preset visionos --no-template --slim off \
  --iphone-source "$visionos_ipsw" --cloudos-source "$cloudos_ipsw" \
  --cpu 4 --memory 6144
```

An existing machine that follows the `visionos` preset gets the same state from
Update Guest Environment (`vphone-cli cfw update-environment`).

### Why the window was black up to 3.3.1

The frames are black in the guest already; the host shows what it receives. The
visionOS background is black too, so a shell that draws no Home View looks like
a dead display. Three conditions must hold, and each missing one alone leaves
the window black:

| Missing | Effect |
| --- | --- |
| The display adapters (virtual product, UXM and HMD lookups, windowless migration progress) | The guest shows no frame. |
| `com.apple.purplebuddy/ForceNoBuddy` = `true` | SurfBoard logs `Should MuseBuddy run? YES` and starts the headset setup assistant. A VM cannot draw it; it takes the Home gesture and app launches are refused. |
| `RealityCameraUXMPlugin.plugin` in `com.apple.userexperiencemanagerd/PluginDenyList` | userexperiencemanagerd waits for the headset camera; app launches are refused. |

Up to 3.3.1 the preset left all three out, and this page asked for the two
preferences by hand. On one 27.2.1 machine each preference was removed alone
and put back: black without either, Home View after about 20 s with both.

A preference written shortly before a hard stop can be lost, although reading it
back gives the new value. `system-preferences-exp-visionos_skip_buddy` therefore
applies both at every boot. On the first boot SurfBoard and userexperiencemanagerd
have read the old values before the helper writes, so after a change it restarts
the two. userexperiencemanagerd hangs in its wait for the camera and does not exit
on SIGTERM; it gets SIGKILL. When testing by hand, read them again after the
restart.

The 26.4 donor also booted 24N124 and completed native data migration with the
windowless selection, but the host display API returned no frame in that
configuration. The desktop procedure above uses the 27.2 donor.

Use the host window or the host display API to validate output. The guest
screenshot RPC can show the empty iPad compatibility surface while the native
visionOS desktop is visible in the host window.

## visionOS 26.4

Experimental pairing: RealityDevice14,1 / N301AP, visionOS 26.4 (23O247),
with the cloudOS/PCC 26.4 research kernel and boot chain. The guest retains
Apple's visionOS userland, SurfBoard, backboardd, wakeboardd, UXM and Polaris.
The 1280 × 720 VM canvas is provisional; physical stereo output is unverified.

Native environment backgrounds and virtual immersion controls are covered by
the [environment follow-up](visionos_environments.md), including the independent
lookup/feature-flag selections and real White Sands rendering evidence.
Native V201 pacing and the observed Chinese language-switch recovery are covered
by the [frame-pacing follow-up](visionos_frame_pacing.md).

[Demonstration](https://x.com/onyxaxisowo/status/2118615639074263175)

![Native Home](Assets/visionos-26.4-home.png)

## Verified checkpoint

The manually configured VM displayed native Home through the normal WBDisplayTap
composite path (intent 0). After a cold boot, mouse clicks opened Settings →
General → About, showing visionOS 26.4 and Apple Vision Pro. The final BGRA
surface contained 146,394 nonblack pixels, with all alpha values nonzero.
Independent inspection of the actual VM window matched the captured surface.
SurfBoard, backboardd and Preferences remained live; the final HMD Run sample
passed 2,638 frames. A preceding boot exceeded 11,101 frames.

![Settings after cold boot](Assets/visionos-26.4-about.png)

Additional screenshot supplied by the author, showing native Home and the
Settings panel inside the actual VM window:

![Actual VM window](Assets/visionos-26.4-window.png)

Physical tracking, stereo output, account sign-in and audio playback have not
been validated. This checkpoint establishes native rendering and mouse input
in this VM, rather than physical headset compatibility.

## Restore baseline

Use visionOS 26.4 restore userland and cloudOS 26.4 boot/kernel components.
Device detection recognizes RealityDevice14,1 and its xros erase identity.
The shared cache resides directly under `/System/Library/Caches/com.apple.dyld`.

The `visionos` preset supplies a headless baseline: donor board identity, PCC
boot/kernel patches, GPU bundle, launchd cache support and an iPad-compatible
agent for application management. It excludes iPhone UI, camera, routing and shared-cache injections.
It also turns on `system-launchdaemons-exp-visionos_nonfatal_services`: polarisd
exits at once on a VM ("Failed to register expert session"), and with its
panic-on-crash policy intact every freshly created guest panicked at its first
boot (2.16.0 candidate, macOS 27.2 host, 2026-11-09). With it on, the same guest
booted with no panic and vphoned answered `methods.list`, `apps.list`,
`setup.status` and `processes.spawn`; `device.info`, `device.screen` and
`screen.screenshot` did not answer within 60 s with every UI adapter off.
`vm create` builds a visionOS guest without a template, as Launchpad already
did: a template's setup boot waits for data migration, which the headless guest
never finishes ("first-boot work did not settle within 600 s").
Since 3.3.2 the preset also turns on the display adapters and the desktop
preferences below, which give a new machine its Home View. The legacy UXM trial,
the environments, `com.apple.wakeboardd.system` and the frame pacing stay off.

Both PCC Metal driver executables are re-signed after retargeting their
LC_BUILD_VERSION to platform 11 (VISIONOS). Only the exact 26.4 userland/26.4
kernel pair receives `ool_port_array_enforced=0`, matching the XR kernel's
native OOL-port-array default. Existing iOS 16–18 Skywalk arguments are retained.

## Independent UI selections

| Identifier | Change |
| --- | --- |
| `preboot-exp-visionos_virtual_product` | Replace only the known virtual iPhone token with native V201, selecting wakeboardd's IOMobileFramebuffer path. Retain RealityDevice14,1 board identity. |
| `system-launchdaemons-exp-visionos_nonfatal_services` | Journal and remove panic-on-crash fields from four headset jobs, retaining their native services. On in the `visionos` preset (see above). |
| `system-launchd-exp-visionos_uxm_ipc` | Install the scoped UXM/Polaris launchd adapter. |
| `system-launchd-exp-visionos_hmd_properties_ipc` | Permit only backboardd's lookup of `com.apple.wakeboard.hmdproperties`. |
| `system-launchd-exp-visionos_hmd_presentable_ipc` | Permit only backboardd's lookup of `com.apple.wakeboard.hmdpresentable.owner`. |
| `system-launchd-exp-visionos_hmd_system_setter_ipc` | Permit only backboardd's lookup of `com.apple.wakeboard.hmdsystemsetter`. |
| `system-launchd-exp-visionos_wakeboard_system_ipc` | Permit only backboardd's lookup of `com.apple.wakeboardd.system`. |
| `system-preferences-exp-visionos_skip_buddy` | Journal and apply two native mobile preferences on boot: `com.apple.purplebuddy/ForceNoBuddy` and the headset camera entry in `com.apple.userexperiencemanagerd/PluginDenyList`. |

The display adapters and the preferences are gated to visionOS 26.4 or 27.2 on
cloudOS 26.4 or 27.2 and are on in the `visionos` preset, except
`com.apple.wakeboardd.system`. The windowless progress applies to 27.2 only. All
are declared in the guest-system set. The preset therefore turns the adapters on
for a 26.4 guest as well, whose desktop was reached only on the manually
configured VM below.
`system-featureflags-exp-visionos_legacy_uxm` is a separate diagnostic trial:
it selects BoundaryManagerLegacy, but native ClientSession users abort in that
mode. Keep it off for native UI; the installer rejects combining it with IPC.

The IPC adapter runs only in PID 1. Its base rules permit UXM →
`com.apple.polaris.daemon_default` and Polaris → `com.apple.UXMSessionService`.
Each exception validates operation, name-filter type, audit token/current PID
version, executable path, signing identifier and trusted root-owned marker.
Other calls retain their original ABI, return value and errno. Native services
retain their command-level entitlement checks.

Each optional display rule requires the shared adapter and its own marker.
Opting out removes only that rule's marker. Removing the shared adapter restores
backed-up launchd before removing its library/alias; an absent backup fails
without deleting rollback data.

The onboarding helper is a one-shot mobile/mobile job (UID/GID 501), without
KeepAlive, private entitlements or a remote API. Its System policy lives at
`/usr/share/vphone/VisionOSSkipBuddy.plist`. Before changing a key, it
durably publishes an inverse journal for it under mobile's Application
Support/vphone folder and afterwards reads the value back. It preserves the
original value or absence, rejects malformed values,
never overwrites an existing journal, and fsyncs newly created parent directories.
Of `PluginDenyList` it owns only the camera entry: other entries, also those added
later, stay. Opt-out retains the helper for the next boot to restore its own keys
while preserving unrelated preferences. This early UI decision skips onboarding;
it does not record enrollment or modify activation/account records.

## Manual configuration in the verified VM

The checkpoint also includes the native UXM `PluginDenyList` entry
`RealityCameraUXMPlugin.plugin` in mobile's `com.apple.userexperiencemanagerd`
defaults. UXM otherwise blocks creating the absent IR-camera control expert.
It was set by hand in that VM; since 3.3.2 the desktop preferences patch installs
and restores it.

Keep stock UXMSharedMemoryBlackboard/UXMShim and SurfBoard feature fields enabled.
Keep `com.apple.RealitySimulation/DisabledHostOptions` absent (native default 4).
An earlier diagnostic mask of 5 disabled AudioSceneService and caused a nil-service
CoreRE crash after rendering progressed. Ordinary MuseBuddy SetupDone and
BuddyRunVersion trials did not remove onboarding and were restored to absence.

The checkpoint was assembled incrementally. Its original installer receipt was
retained instead of rewritten to certify manual deployment. These sources
package the adapters and reversals; a fresh end-to-end restore and boot with
the latest upstream-based bundle remains a separate validation step.

## Apps menu and Irisin

The default `vphoned-visionos` now uses the full iOS agent through the visionOS
iPad compatibility environment. This supplies the existing app browser,
URL opening, IPA installation, bootstrap installation/removal and app-registration
RPCs. The Foundation-only agent used during bring-up is not shipped: nothing
installed it once the iOS agent ran under compatibility.

Compatibility mode can report an iOS ProductName, so the runtime detector also
checks the `RealityDevice` hardware identifier. The agent skips iPhone startup
policy and state polling on this platform. It advertises app/bootstrap/file/
process/service operations, HID, touch and available scripting, without enabling
the unverified iPhone camera, location, unlock or environment-update features.
Touches need the touchscreen vphoned registers at startup, since vphone-hv has
none; see [Injection paths](../Guest/trackpad_gesture_mapping.md#injection-paths).
The bootstrap selector offers rootless only; the guest independently rejects
RootHide before making changes.

Fresh installs stage the Span compatibility library on System, where the
agent's `/usr/lib/vphone` rpath finds it.

Runtime verification in the existing VM covered:

- App browser: 153 registered apps; 154 while the temporary test app existed.
- A new iPad-compatible IPA: installed into a User container, launched with a
  visible verification label, inspected and uninstalled with its own containers.
- Safari URL opening and bootstrap app-registration rebuild.
- Irisin 5.1.6 (`iphoneos-arm64`): installed through `bootstrap.install` from the
  verified official release, registered, launched and connected to a running
  `wiki.qaq.irisind`; `bootstrap.inspect` reports the completed rootless install.
- RootHide rejection and the explicit-force guard for bootstrap removal.
  The installed bootstrap was retained; destructive removal was not run.
- The VM window Home button still displays native Home, including the Irisin icon.

The full bundle build/admission and runtime classification tests pass. Native
visionOS IPA installation and arbitrary repository package compatibility are
not established by the iPad-compatible test package.

## Validation

Swift coverage checks device detection, platform retargeting, version gates,
product-token replacement, strict plist inverses, preset parity and independent
display dependencies. C tests cover IPC scope, ABI/errno forwarding, marker and
audit-token failures. Objective-C tests cover preference journal publication,
idempotence, malformed input, persistence failures and parent-directory durability.

The visible interaction checkpoint used the VM window's mouse path.

The upstream-based PR branch passed the complete VPhone bundle build and
admission check, 97 patch tests and 41 device/catalog tests, plus the native
IPC, preference and HID checks. The wider Core Kit suite is not green on this
host: 102 filesystem-fixture errors (ELOOP) also reproduce with unmodified
upstream sources, and a process-discovery timing assertion failed in one run.
