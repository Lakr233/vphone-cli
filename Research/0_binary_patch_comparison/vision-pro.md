[Patch comparison](../0_binary_patch_comparison.md)

# Apple Vision Pro

## The guest's own programs decide (2026-12-25)

Every visionOS patch was tied to visionOS 26.4 and 27.2, some also to cloudOS 26.4
and 27.2, so a 27.3 guest got none of them. No declaration names a release now. The
installer still refuses them on other devices, the presets are the same, and the
26.4-only experiments stay off until they are chosen.

| Patch | What decides now |
| --- | --- |
| `preboot-exp-visionos_virtual_product` | MobileGestalt's product table, found around the virtual machine's own record (`{identifier[20], flags, type, 0}`, flag 1 is virtual), and the product types that `wakeboardd` compares the answer of `MGGetProductType` with for equality. The product is a virtual one of the table that `wakeboardd` has a display for; between several, the one Home was seen on. If `wakeboardd` has a display for the machine's own product, nothing is needed. An update of the boot images keeps the product the installed tree has |
| `system-datamigrator-exp-visionos_windowless_progress` | The digest of `24N124` is gone. The migrator logs "No plugins. Not showing the migration progress window." on one path and "Showing migration progress window" on the other. The branch is the one `cbz x0` to the first path, the skipped code must store its incident in the stack slot that path clears, and both logs must be there once. Found in the migrator of `24N340` too |
| `system-wakeboard-exp-visionos_frame_pacing` | The conversion as before. `wakeboardd` of 27.3.1 has no such function: `_rt_v201_vsync_queue_dequeue` subtracts the display's start from the current time and divides by the period with `sdiv`, which never rounds up. That form is recognised and needs nothing |
| `system-launchdaemons-exp-visionos_nonfatal_services` | The four jobs in launchd's cache. Jobs without a panic policy need nothing; a cache with none of the jobs is a miss |
| The UXM adapter and its lookups | polarisd is known by its signing identity `com.apple.polarisd` anywhere on the System volume: 27.3.1 has it in `/usr/libexec`, not in Polaris.framework, and the adapter refused its lookup there. Each optional rule is written only when a launchd job publishes its service and the caller it names is in the guest |
| `system-preferences-exp-visionos_skip_buddy`, `system-featureflags-exp-visionos_environments`, `system-featureflags-exp-visionos_legacy_uxm` | The device alone; the two feature-flag edits still check the fields they own |

`wakeboardd` of 27.3.1 `24N340` knows four product types: two real headsets, and two
virtual ones (`0x90532c43`, `0xb540cd8f`) that share the framebuffer display.

A 27.3.1 machine made without this change showed what the gate cost: it installed
without a complaint and panicked at its first start, "realitycamerad … fatal signal 6",
on a camera processor a VM does not have. The four jobs in launchd's cache of `24N340`:

| Job | Policy in 27.3.1 | Result |
| --- | --- | --- |
| `com.apple.polarisd` | `_PanicOnCrash`, `com.apple.private.spawn-panic-crash-behavior` | removed |
| `com.apple.realitycamerad` | both | removed |
| `com.apple.realitycoprocessorloaderd` | `_PanicOnCrash` | removed |
| `com.apple.arkitd` | `_PanicOnCrash`, for repeated crashes and behind the feature flag `ARKitCore/arkitd_panic_on_crash`; off without it | removed |

No other job of that cache panics on its first crash. backboardd, containermanagerd,
logd, usermanagerd and watchdogd do on repeated ones, and lockdownd, remoted, trustd
and remotepairingdeviced only under automation; a VM has what these need, so they
keep their policy. A job that is absent or has neither key needs nothing, and the
install names it. A cache that cannot be read, or has none of the four jobs, is a miss.

## visionOS preset: nonfatal headset services (2026-11-09)

The `visionos` preset now turns on
`system-launchdaemons-exp-visionos_nonfatal_services`. polarisd exits at once
on a VM ("Failed to register expert session"); with its panic-on-crash policy
intact, a freshly created visionOS 26.4 guest panicked at its first boot. The
patch keeps its identifier and stays off in every other preset.
Details in `Research/Firmware/visionos_bringup.md`.

## visionOS preset: desktop on by default (2026-12-23, 3.3.2)

The preset also
turns on the display adapters and the desktop preferences (ForceNoBuddy and the
camera entry in PluginDenyList). Without them a new machine kept a black window.
No patch was added; `system-preferences-exp-visionos_skip_buddy` now also covers
PluginDenyList and visionOS 27.2.

## Experimental visionOS 26.4 native UI

The RealityDevice14,1 / N301AP userland (23O247) can render native Home and
Settings with the PCC 26.4 research kernel. This is an experimental pairing,
with a manually configured cold-boot checkpoint rather than a fresh-install
certification. See [the recipe, evidence and limitations](../Firmware/visionos_bringup.md).

- `preboot-exp-visionos_virtual_product` changes only the known generic VM product
  token to native V201. The board identity remains RealityDevice14,1. The
  existing Preboot composition backup provides reversal. Without it wakeboardd
  of 27.2.1 aborts in its HMD product lookup, on the 26.4 donor as well.
  The cloudOS 27.2 research-board mix also starts wakeboardd with the V201 token.
- An environment-only update applies the visionOS Mach-O platform to the staged
  GPU compiler plugin, as a full install already does. Without that step the
  update replaces the working platform tag with iOS, and `MTLCompilerService`
  refuses to load the plugin during composite pipeline creation.
- `system-datamigrator-exp-visionos_windowless_progress` selects the native path
  that continues without a migration progress window. It preserves the gathered
  plugin count and skips only window construction. The patch finds the branch by the
  migrator's two log messages and re-attests the changed code page. On an untrimmed
  24N124 guest, native data migration finished after the update and the progress
  window no longer crashed. The desktop was still black during that check.
- `system-launchdaemons-exp-visionos_nonfatal_services` journals only panic-on-crash
  policy fields for polarisd, realitycamerad, realitycoprocessorloaderd and arkitd.
  It retains the native jobs. The 27.2.1 restore reboot reached launchd and
  panicked on realitycamerad without it.
- `system-launchd-exp-visionos_uxm_ipc` injects a PID-1-only adapter for two exact
  UXM/Polaris lookups absent from the PCC sandbox. Each optional display rule
  has a separate selection and root-owned marker:
  `system-launchd-exp-visionos_hmd_properties_ipc`,
  `system-launchd-exp-visionos_hmd_presentable_ipc`,
  `system-launchd-exp-visionos_hmd_system_setter_ipc`, and
  `system-launchd-exp-visionos_wakeboard_system_ipc`.
  Rules validate audit token/PID version, executable/signing identity, operation
  and filter type; other checks retain the native function's ABI and errno.
  The 27.2.1 test on the 26.4 donor observed UXM to Polaris and backboardd to
  HMD properties, presentable-owner and system-setter lookup failures, and the
  preset has only those three.
- `system-launchd-exp-visionos_environment_ipc` adds a separate root-owned
  `/usr/lib/vphone-visionos-environment-ipc` marker for RealityEnvironment's
  lookup of `com.apple.surfboard.environmentservice`. The 2026-11-08 runtime
  log records launchd error 159 and a matching kernel sandbox denial; the
  native app then traps in `BSServiceConnection` because its endpoint is nil.
  This rule requires the shared UXM adapter and validates the exact app path,
  signing identity and audit token. Removing its marker leaves the other
  rules unchanged. It does not supply environment assets or certify rendering.
- `system-featureflags-exp-visionos_environments` enables only the native
  `RealityEnvironment/ShowEnvironmentsOnSimulator/Enabled` flag. The inspected
  23O247 app reports non-synthetic environments unavailable on nonphysical
  hardware while this flag is off. Its field journal preserves the original
  Boolean or absence and feature-entry presence; opt-out restores those fields
  while retaining unrelated metadata. It remains independent of the IPC rule
  and does not download or install environment assets.
- `system-wakeboard-exp-visionos_frame_pacing` changes the V201 dequeue's
  positive-lateness conversion from ceiling to truncation so a sub-period
  return from synchronous presentation does not skip another full display
  tick. The existing 60 Hz native clock, rendering and submission waits remain
  intact. The patcher resolves in-image symbols and verifies typed instruction
  data flow plus the imported wait call, then re-attests only its code-page
  hash while preserving signature identity, entitlements and profile blobs.
  Opt-out restores the pristine executable backup. See
  [V201 pacing](../Firmware/visionos_frame_pacing.md) for evidence and limits.
- The visionOS agent's native immersion getter/setter and the host's
  `Device > Environment Immersion` actions replace the missing physical Crown
  operation. Only `vphoned-visionos` receives the native immersion-client
  entitlement; other agent variants and host programs retain theirs. The
  setter uses the original type-0 SurfBoard service and independently reads
  its level back. White Sands rendered through the normal native composite
  in the existing VM. See [the environment follow-up](../Firmware/visionos_environments.md)
  for ABI, request validation, reversal and runtime limits.
- `system-preferences-exp-visionos_skip_buddy` supplies a System policy and a
  one-shot UID 501 helper, which runs at every boot. It sets mobile's native
  ForceNoBuddy and adds the headset camera plug-in to userexperiencemanagerd's
  PluginDenyList, durably journals each original value or absence first and
  reads the result back. When it changed one, it restarts userexperiencemanagerd
  and SurfBoard, which had read the old value already; opt-out restores only these
  keys.
- `system-featureflags-exp-visionos_legacy_uxm` journals two UXM feature fields
  for a diagnostic legacy trial. Keep it off for native ClientSession users.

Since 3.3.2 the `visionos` preset turns on the virtual product, the UXM, HMD
properties, presentable-owner and system-setter lookups, the windowless migration
progress and the desktop preferences, besides the nonfatal policy:
without them a new machine shows a black window. The other choices are off in
every shipped preset, and all are off in every other preset. GPU
LC_BUILD_VERSION retargeting and the exact-pair OOL-port-array boot argument
reuse the existing GPU install and boot-argument patch paths. No new kernel
instruction patch is introduced.

### visionOS application management continuation

The default visionOS guest agent now runs the existing full iOS application
and Irisin interfaces through iPad compatibility. The Foundation-only bring-up agent is
not shipped. Runtime detection includes RealityDevice
hardware because compatibility mode reports iOS; iPhone startup policy and
state polling are excluded. Bootstrap selection and guest validation allow
rootless only. The existing vphoned installation step also installs its Span
runtime dependency. No new firmware patch identifier or kernel
instruction change is introduced. Runtime app installation/launch/removal,
Irisin installation and registration rebuild are recorded in the bring-up doc.
