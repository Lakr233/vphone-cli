[tvOS 27.2 Setup input investigation](../tvos_27_setup_input.md)

# Activation path

## Final policy component trial and native activation boundary

At 20:50:58 UTC on 2026-10-24, the exact final built
`libvphonetvsetupfocus.dylib` was loaded into the newly relaunched Setup
process 342 on the diagnostic clone. No manual policy setter was called in
that process. Its initialization log reported the native TV button-focus
policy, and read-only inspection confirmed effective policy 0, override 0,
and a native focused item. Ordinary remote input selected Set Up Manually
from Quick Start and entered Activating Apple TV. English and United States
were preserved. This is an in-memory payload trial, not an installed
load-command/cold-boot validation.

Activation then displayed Activation Error. Dismissing OK returned to Quick
Start. One normal retry, captured in
`/private/tmp/tvremote-activation-retry-setup.json` and
`/private/tmp/tvremote-activation-retry-daemon.json`, logged five native
activation attempts failing with `NSOSStatusErrorDomain` code -71136, while
mobileactivationd received `createTunnel1SessionInfoWithCompletionBlock:`
requests from Setup. No agreements, accounts, or privacy permissions were
accepted; setup completion remains false.

The live mobileactivationd was pulled to
`/private/tmp/tvremote-live-mobileactivationd`. The existing activation patch
resolves its getter through agreeing symbol-table and Objective-C metadata
anchors, and its scratch-copy trial finds the original Boolean-field getter,
not an already patched getter. Both the TV preset and TV guest admission
currently exclude this patch. Whether enabling it covers the new assistant's
activation path requires matching binary inspection and live validation.
The debugger was detached, its temporary launch job unloaded, and the clone
stopped before further environment changes. The original VM was not reset.

## Native activation-state path and bounded TV admission

Offline inspection of that pulled tvOS 27.2 mobileactivationd establishes
that the existing patch targets a real native local-activation path in this
daemon. Its SHA-256 is
`4393ac6c559340933ab28b627c0cb96af4ce8b8f7b4c30d2f1884252a9e9b367`.
`-[DeviceType should_hactivate]` (`0x100017a14`) reads its original Boolean
field. `_use_hactivation` (`0x10001800c`) calls that getter on the shared
DeviceType. In `_dealwith_activation` (`0x10001ed48`), a true result logs
`Hactivation is enabled, short circuiting activation state to Activated.`,
writes DataArk `ActivationState = Activated`, `BrickState = false`, and
`ActivationExpired = false`, and returns successfully before activation-record
validation. The normal migration block (`0x10001cf00`, call site
`0x10001da70`) invokes this operation after its migration/registration work;
`_handle_unbrick` is another caller. The XPC method
`getActivationStateWithCompletionBlock:` (`0x100053ebc`) reads that same
DataArk ActivationState after migration and returns it in its result
dictionary. Missing state defaults to Unactivated; incomplete migration returns
Unavailable. This is native daemon state handling, not a Setup completion
override.

REA evidence: getter
`ev_114d4b4b985de1005eef1553e1244cd7e6b136971431d8c514a35a050a1fb3ee`,
use-hactivation wrapper
`ev_96a884a1e699df95851e7c5d108aa6fa9e44a84fbf8c89a1d59fed4cf7f62885`,
activation operation
`ev_b26592343ade26d74c66270bcf0a797e16bbc1f2f4613b0ee2043acb028d5ad8`,
XPC state result
`ev_4651dc76599f0a106990a77cf003629b10c2fbb39fba433196dfe84b418cce5b`,
and migration block
`ev_b5465951756c117b161ea10e77b13b68ca2f6e631eb310461e0c76c1feac8b9d`.
The provider-neutral snapshot is
`/private/tmp/tvremote-mobileactivationd-rea.json`.

The new assistant's matching CompanionSetupKit client also checks this native
activation state before creating a session. The extracted framework SHA-256 is
`a74b8220cc6419bcc66a4d2e8f9c42d2f97a951591dd51c6e763a807e2cca81e`.
Its checking phase logs `activation state checking` at `0x1d27f4460`, calls
the CSKMAEGetActivationState wrapper (`0x1d27fe4c4`) at `0x1d27f4638`, and
awaits its result. The wrapper's callback calls
`MAEGetActivationStateWithError` at `0x1d27fea5c`. The continuation logs the
result at `0x1d27f4978`, then compares it to
`kMAActivationStateActivated` and `kMAActivationStateFactoryActivated`.
The matching cache identifies the imported constant pointers at
`0x1e0141d58` and `0x1e0141d68`, respectively (`ipsw dyld a2s`). Either
equality reaches the normal nil-error async return at `0x1d27f4aa4` through
`0x1d27f4c60`. Only nonmatching states reach the later
`session request create` log at `0x1d27f4e98` and session-request wrapper.
Therefore the daemon's existing Activated state is accepted by the new native
client without editing that client's activation or completion decisions.

REA string/xref evidence:
`ev_0a9860e7983b0c477aa9f4734ebf27091cfb9466c338ebdc3ffcd16000ae5360`,
`ev_158fb534529ab7e451e6344f031905304716ad0dc1490f4f26f676cba4cd5ad2`,
and `ev_b36b585cfcfe82afff402182e9a1019e7e70d64b705b814bcc96b50d3aade663`.
Function dossier
`ev_2a41bd6918d78f3eaa09a2dbf8b830598d16c42a10b95afc7ecea81c302a16f8`
corroborates the state-comparison path. Hopper merged multiple Swift async
continuations into an oversized function; the bounded branch conclusion was
checked against native instruction disassembly, saved in
`/private/tmp/tvremote-csk-activation-state.asm` and
`/private/tmp/tvremote-csk-activation-wrapper.asm`. The REA snapshot is
`/private/tmp/tvremote-csk-rea.json`; the native provider was closed after this
inspection. These addresses are research evidence, not patch offsets.

The TV admission uses a separate declaration,
`system-mobileactivationd-exp-tv_activation`, gated to tvOS 27.2 and admitted
only for arm64e Apple TV. It reuses the unchanged `patch-mobileactivationd`
implementation. The installer selects one activation declaration per device
family for the shared file and reversible backup. The old global activation
declaration remains excluded from TV, preserving older TV preset behavior.
Static review found no routing blocker. A scratch trial using the pulled
binary successfully patched and re-signed it with its original entitlements
preserved; code-signature verification passed and a second patch was a no-op.
The re-signed scratch SHA-256 is
`999d10f1cd33e06a3ebd5000127022453b91c45ede55708d7d17a0bbf930c73b`.

This establishes the proposed fix's native state path and offline patch
compatibility. It does not prove that the final installed daemon boots,
reports Activated to Setup, or completes the assistant. Those remain live
cold-boot validation steps after bundle installation and environment update.
The observed -71136 failures alone do not establish the numerical error's
underlying meaning or prove that this omission is the only activation issue.
