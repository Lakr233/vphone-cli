[Patch comparison](../0_binary_patch_comparison.md)

# Apple Vision Pro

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
  existing Preboot composition backup provides reversal. The selection is also
  available for visionOS 27.2 with the 26.4 donor after the 27.2.1 stock
  virtual-product boot aborted in wakeboardd's HMD product lookup.
  The cloudOS 27.2 research-board mix also starts wakeboardd with the V201 token.
- An environment-only update applies the visionOS Mach-O platform to the staged
  GPU compiler plugin, as a full install already does. Without that step the
  update replaces the working platform tag with iOS, and `MTLCompilerService`
  refuses to load the plugin during composite pipeline creation.
- `system-datamigrator-exp-visionos_windowless_progress` selects the native path
  that continues without a migration progress window. It preserves the gathered
  plugin count and skips only window construction. The patch checks the pristine
  24N124 executable digest and re-attests the changed code page. On an untrimmed
  24N124 guest, native data migration finished after the update and the progress
  window no longer crashed. The desktop was still black during that check.
- `system-launchdaemons-exp-visionos_nonfatal_services` journals only panic-on-crash
  policy fields for polarisd, realitycamerad, realitycoprocessorloaderd and arkitd.
  It retains the native jobs. The release gate also covers visionOS 27.2 after
  the 27.2.1 restore reboot reached launchd and panicked on realitycamerad.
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
  HMD properties, presentable-owner and system-setter lookup failures. Only those selections
  gained applicability to this pair. The other display services retain their gates.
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
  keys. Gated to visionOS 26.4 or 27.2 on cloudOS 26.4 or 27.2.
- `system-featureflags-exp-visionos_legacy_uxm` journals two UXM feature fields
  for a diagnostic legacy trial. Keep it off for native ClientSession users.

Since 3.3.2 the `visionos` preset turns on the virtual product, the UXM, HMD
properties, presentable-owner and system-setter lookups, the windowless migration
progress (27.2 only) and the desktop preferences, besides the nonfatal policy:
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
