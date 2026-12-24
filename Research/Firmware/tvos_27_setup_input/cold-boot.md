[tvOS 27.2 Setup input investigation](../tvos_27_setup_input.md)

# Completion and cold-boot validation

## Read-only TV completion reporting

A completed TV guest can have `SetupDone = true` while the iPhone
`SetupVersion` key is absent. The daemon previously interpreted that absence
as version zero and compared it with `BYBuddyIOSCurrentVersion` (11), falsely
reporting setup pending. The matching tvOS SetupAssistant framework uses a
different version key and an additional completion condition.

Inspection of the matching extracted SetupAssistant (SHA-256
`51aa489f9d09ce8a78b267394276356df101a7db64d2fcf83c66c27994d636f6`)
finds the TV path in `_Internal_BYSetupAssistantNeedsToRun`
(`0x1a7033aa8`). After its general supported-device and audio-accessory gates,
the TV rule reports pending when any of these is true: `SetupDone` is false,
`TVSetupVersion` is below the native TV version, or
`TVBuddyCompletedSuccessfully` is false. At `0x1a7033c40` it reads
`TVSetupVersion`, accepts values above 14, and at `0x1a7033d30` checks the TV
completion Boolean. The exported Int32 `BYBuddyTVOSCurrentVersion` at
`0x1a705a7c4` contains 15 in this build; the adjacent iOS constant contains
11. Its exported `BYBuddyTVOSVersionKey` is `TVSetupVersion`.
The native integer preference reader uses `com.apple.purplebuddy`, user
`mobile`, and any host. Its Apple TV discriminator compares MobileGestalt
`DeviceClassNumber` with 4 (`0x1a7035150`).

REA evidence:
`ev_89652f73c821f5e89e1a7e48711fc5958d466174b7df65871be6a56b81fc8587`
and integer reader
`ev_35d80a3e106c7f22bd95d6256a017818b9f251576de010066175d2a865f43997`.
Bounded native disassembly is
`/private/tmp/tvremote-native-tv-status.asm`; the snapshot is
`/private/tmp/tvremote-setupassistant-status-rea.json`. The provider is closed.

The minimal status correction is a runtime TV-specific preference policy:
read the TV version key, load the TV current-version constant, and retain both
native completion conditions. iPhone and HomePod should keep their existing
status path. The exported `BYSetupAssistantNeedsToRun` wrapper additionally
consults its launch sentinel/cache; duplicating the verified preference rule
keeps the daemon health check cheap and avoids importing that process-dependent
cache behavior. This reporting correction must not write completion keys or
silently extend the existing iPhone setup-skip operation to TV. Native Setup
completion and observed post-completion preferences remain live evidence to
record separately.

## Installed cold-boot validation, 2026-10-24

Administrator authorization installed `8e456731`, followed by activation build
`a4b9ffc4`. Both patches were recorded applied with zero pending patches and
legacy TVSetup disabled. The first cold boot exposed a packaging defect:
`patchMachO` preserved the original Setup entitlements, but the later outer
bundle seal used the default `preserveEntitlements: false` and removed them.
Setup repeatedly terminated with TCC's missing
`NSBluetoothAlwaysUsageDescription` diagnosis. The pulled installed executable
had no entitlements, compared with the pristine executable's complete set.
This was an installation defect, not evidence that Setup needs a new Bluetooth
permission, a usage-description edit, or a TCC bypass.

Corrected build `2.13.0-local.da14d7a4` preserves entitlements at both the final
apply seal and the backup-restoration seal. Its full bundle build and admission
passed. After redeploying from the pristine backup and cold booting, the actual
installed Setup's entitlements compare byte-identically with pristine Setup.
The pulled executable verifies with the actual Info.plist and CodeResources
using host resource-content verification disabled; the focus payload and
activation daemon signatures also verify. A separate scratch restoration seal
of the pristine executable preserves its exact entitlement XML and passes full
signature verification for that scratch bundle.

Hello was visible at 21:23:00 UTC. The first guest input was one actual remote
panel AX Select at approximately 21:24:16, after more than 65 seconds idle.
It advanced to native Quick Start by 21:24:19 without directional input, direct
RPC priming, a debugger, or manual policy calls. This validates persistent
focus initialization, idle behavior, and the installed completed-tap queue fix.
The previous English and United States choices persisted, so their pickers did
not reappear on that boot.

Using only the installed remote, Down focused Set Up Manually and Select
advanced through activation to native room choice, then Office, Data & Privacy,
and Terms & Conditions. No activation error appeared. Terms initially remained unaccepted:
the computer-use tool's runtime confirmation policy requires action-time user
confirmation to accept Terms of Service or an EULA, even with prior approval.
The user was asked at the displayed screen; no completion preferences or native
step callbacks were changed while awaiting that confirmation.

The original configured VM was never reset. Its update to the corrected bundle
was started independently while the clone remained at Terms. Launchpad's
administrator authorization expires after 300 seconds; any new credential
prompt must be completed by the user before that environment update can run.

At 00:25 UTC on 2026-10-25 the user explicitly authorized the displayed Agree
action and completed the new administrator prompt. Native Setup then skipped
account sign-in through its offered route, declined optional Siri/location and
both analytics choices, preserved America/Sao_Paulo through native city search,
and advanced Welcome to Home. English/US remained unchanged; Office is only
the clone's room. Read-only checks find SetupDone=true,
TVBuddyCompletedSuccessfully=true, TVSetupVersion=15, and no running Setup.
The clone was stopped after this capture. The original VM was updated to
`da14d7a4`, booted to Home/screensaver with its prior completed state intact,
and passed actual remote navigation/Settings/Back, held TV Control Center,
Siri search/dictation UI, held Power sleep, and TV wake. Volume and mute events
were balanced, but audible volume/mute/playback effects are not claimed with
no active media. Home was restored and all inputs released.

The completed TV still made the old status API report pending, because it used
the iOS version namespace. The final read-only reporting correction separates
TVSetupVersion/BYBuddyTVOSCurrentVersion/TVBuddyCompletedSuccessfully from the
unchanged iOS/HomePod policy and existing skip operation. Its logic harness
passes 376 checks, including missing/stale/current TV state and non-TV model
boundaries; the complete bundle builds and passes admission. Candidate
`9ffd2d6e` was prepared in Launchpad, awaiting macOS administrator authentication
before live status verification. At that point both VMs remained bound to
working `da14d7a4`; the original was running and the completed clone stopped. Unused defective
intermediate bundles `8e456731` and `a4b9ffc4` were removed from the store.

At 02:08:25 UTC on 2026-10-25 the final status bundle installed successfully,
including policy and host preflight. Both VM environments were updated before
the authorization timeout. Cold boot of the completed native-Setup clone
answered vphoned in five seconds and returned this actual status:

```json
{"current_version":15,"setup_version":15,"setup_done":true,"pending":false,"running":false,"pid":0}
```

The actual UI capture `/private/tmp/tv-remote-live-9ffd-clone-reboot-home.jpg`
shows Home without Setup returning; no input was needed. The clone was then
stopped. Cold boot of the original VM also answered in five seconds and
returned the same completed TV status. Both are bound to and report the guest
environment `2.13.0-local.9ffd2d6e`; their receipts have zero pending patches,
the native focus and local-activation patches applied, and legacy setup off.
No preference resets, setup completion writes, or debugger intervention were
used for these final boots. The original VM remains running.
Its final UI capture `/private/tmp/tv-remote-live-9ffd-source-home-after.jpg`
shows Home without Setup. The actual final remote exposes all 13 enabled
controls, and Back followed by Right moves native Home focus successfully.
The original VM was left at Home with every input released.
