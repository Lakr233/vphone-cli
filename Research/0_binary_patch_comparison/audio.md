[Patch comparison](../0_binary_patch_comparison.md)

# Guest audio

## VirtualAudio device-state null gate (2026-10-24)

`system-virtualaudio-cfw-device_state_null_gate` (guest system set,
iOS 27, on in `standard`, blocked in `tvos` and `tvos-4k`; verb `cfw
patch-virtualaudio-device-state-null-gate`, riding the shared staged
copy with the other four VirtualAudio verbs) makes
VirtualAudio_Device's two device-state updates wait for the
DeviceStateManager singleton instead of dereferencing it when it does
not exist. Live evidence on the iPhone Duo guest: deferred
initialization is dispatched at plugin init but on a machine with no
haptic hardware it exits without constructing the manager — no
"Ending Deferred Initialization" is ever logged, no thread is parked
inside it at crash time — so TheInstance() returns null forever and a
route push that arrives once the gates answer true reads it: audiomxd
dies, anywhere from ~10 s to ~130 s into its life. The patch redirects
each update's gate-check call to TheInstance, so the `cbz w0, <skip>`
the function already carries now tests the singleton: no manager, the
update is skipped through the function's own path; manager present,
the fall-through re-calls TheInstance and the whole update runs
untouched, as designed. The plugin header gates the patch to arm64e.x1
(cpusubtype 12, iOS 27.1's iPhone19,4): the 26.6.2 and 27.0 plugins
are plain arm64e and are left byte-identical. Two earlier variants were
replaced after live runs taught better: a `…-device_state_guard` that
permanently skipped both updates (stopped the crash, but wins by
discarding the channel a foldable's audio graph learns the posture
from) and a `…-device_state_early_publish` that left the deferred-init
actuator wait at once (a no-op on this guest — the wait loop is never
reached, because the manager's construction needs haptics hardware a
VM does not have). See the full section below.

## Guest audio: a HAL plugin, and an iPad's own audio node (2026-10-02)

The guest never produced sound, although `vphone-vm` has always attached a
virtio sound device with a host output sink. Two faults; the full reveal is
`Research/Guest/virtio_sound.md`.

| Patch | Component | Effect |
| --- | --- | --- |
| `system-virtiosound-cfw-hal_plugin` (new) | `/System/Library/Audio/Plug-Ins/HAL/VPhoneVirtIOSound.driver`, `cfw install` and `cfw update-environment` | Installs the CoreAudio HAL plugin for `AppleVirtIOSound`, built from `VPhoneGuestComponents/VirtIOSound`. |
| `devicetree-cfw-ipad_audio` (new) | An iPad guest's installed DeviceTree, `fw patch` | Replaces `/product/audio` with the board tree's node (`DeviceTreePatcher.presentBoardAudio`), all properties as the board has them except its `AAPL,phandle`. |
| `preboot-cfw-devicetree_board_audio` (new) | Restored Preboot `devicetree.img4`, `cfw install` and `cfw update-environment` | The same replacement for an iPad VM patched before it (`vphone-cli cfw patch-dt-board-audio`), from the board tree in `FirmwareOriginals`. When that has none (a VM patched before `fw patch` kept it), the tree is first recovered from the VM's IPSW in `~/.vphone/ipsws`, matched by BuildManifest version, build, product type and board, and kept in `FirmwareOriginals`; with no matching IPSW the repair is skipped with one `[!]` line naming the fix. |
| `devicetree-cfw-product_haptics_node` (new, 2026-10-03) | Every guest's DeviceTree, `fw patch`: an iPhone guest's one tree, an iPad guest's installed tree and its `RestoreDeviceTree` | Removes `/product/haptics` (`DeviceTreePatcher.removeHaptics(from:)`), whatever the variant and the board. |
| `preboot-cfw-devicetree_haptics` (new, 2026-10-03) | Restored Preboot `devicetree.img4`, `cfw install` and `cfw update-environment`, every guest | The same removal for a VM patched before it (`vphone-cli cfw patch-dt-haptics`); it needs no board tree. A guest that booted before it keeps cached MobileGestalt answers, which vphoned drops at its next startup, see below. |

`fw patch` now reads an iPad's board tree through the `FirmwareOriginals` stash,
so `DeviceTree.<board>.im4p` stays in the VM folder after the restore tree goes.

**Why the haptics node goes.** vphone600 carries `/product/haptics`
(`closed-loop`, `supports-3rd-party-haptics`). With it MobileGestalt answers
yes to `DeviceSupportsHaptics` and `DeviceSupportsClosedLoopHaptics`,
ToneLibrary sets `playHapticTracks` on every tone, and mediaplaybackd builds a
`CHHapticEngine` whose server, `com.apple.audio.hapticd` in audiomxd, never
answers on a VM: six one-second XPC timeouts, `FigHapticEngineCreate` fails
4099, and `itemfig_rebuildRenderPipelinesAndBoss` fails the item — the
ringtone never starts although its route and audio queue are built. It was
first seen on iPad guests, whose own trees (`DeviceTree.j410ap`, `.j820ap`)
have no such node, and fixed there by making the node follow the board. An
iPhone guest (iPhone99,11, iOS 27.0) then failed the same way — the same
hapticd timeouts, the same 4099, the tone dropped — and a real iPhone's tree
does have the node, so following the board cannot fix it. What is missing is
the actuator and the haptic server, and no VM has either; every guest's tree
loses the node, and the board-following patch and its Preboot repair were
replaced by these two. The restore tree loses it as well: an iPad guest's
`RestoreDeviceTree` is patched exactly as an iPhone guest's tree is, and
restore reads nothing from the node. Without it the guest answers as a device
with no Taptic Engine does and tones play. The answers are cached in
`/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches/com.apple.MobileGestalt.plist`,
written at first boot, so a guest that has already booted keeps the old ones
until that file is removed and the guest restarted; a guest created with the
patch never has them. The host cannot remove it: the file is on the guest's
Data volume, a FileVault volume whose keys are in the guest's SEP, which the
host sees locked and cannot mount (the volume the installer mounts beside
System, s3, is xART). vphoned removes it at startup instead, when it is older
than the Preboot `devicetree.img4` the guest booted
(`VPhoneDaemon/Daemon/GuestMobileGestaltCache.swift`): the host rewrites that
tree only with the VM stopped and only when a repair changed it, so an older
cache was worked out from an older tree. It logs `vphoned: MobileGestalt
cache predates the device tree, removed it; …`, and `/v1/health` reports
`mobilegestalt_restart_pending` until the guest restarts, since running
processes keep the answers they read. An existing guest therefore needs `cfw
update-environment`, one boot, and one restart. This is no patch declaration
of its own: it writes nothing to the tree, and with the repairs off the tree
is not rewritten and the cache stays. Removing the file by hand (`files.remove`, then
`system.reboot`) is what vphoned does, less the reboot. Detail and the
measurements: `Research/Guest/virtio_sound.md` §7.

**Why a plugin.** The cloudOS kernel has `AppleVirtIOSound` and its user client,
but only macOS ships the HAL plugin that drives it; neither cloudOS nor any iOS
image has one. `VPhoneVirtIOSound.driver` speaks the same user-client selectors
as the macOS `AppleVirtIOSound.driver`, on AudioServerDriver as Apple's own
plugins are. It is output only. Its host checks are `make -C VPhoneGuestComponents
test-virtiosound`; `Build/ValidateBundle.sh` checks the staged bundle's signature
and factory.

**Why the audio node.** On an iPad guest VirtualAudio never initialized
(`RoutingSettings_J98.cpp:805`, then `:856`, `PRECONDITION FAILURE`), so audiomxd
had no device at all and Safari video would not start. J820's routing code builds
its stereo and webcam microphone sub-ports from the tuning directory the device
tree's `acoustic-id` names. `devicetree-cfw-product_audio_node` gives every guest
the D47 iPhone's node, `acoustic-id = 8018`; the iPhone image ships `AID8018`, the
iPad image ships `AID2028`/`AID2029` (J820's is 2029). Removing the
`stereo-sound-recording` flag was tried first and only moved the failure to the
webcam sub-port, whose flag comes from AVFCapture's per-board table; that attempt
is not in the tree. iPhone guests are unchanged.

**system-virtualaudio-cfw-speaker_route_throws.** The counterweight to the
virtio plugin's `PuffinOutput` masquerade. iOS's speaker-route walker treats
the synthetic speaker's missing protection metadata as fatal six different
ways — five C++ throws out of an AudioServerPlugIn callback (terminate) and
one direct `bl std::terminate` after a fault log — and MediaExperience's
serialization replay hits the first of them on every launch. The patcher
(`FirmwarePatcher/CustomFirmware/ExecutablePatches/VirtualAudio/`) branches
each site to the function's own epilogue: anchored on the exception strings,
shape-matched through Capstone (allocation call, x1 message load, constructor
call, `brk` or branch terminator; the terminate as the last call of the fault
logger's back-to-back `bl` run), never an offset. The installer stage re-seals
the `.plugin` bundle after `patchMachO` re-signs the binary — the outer
CodeResources still named the old bytes, and the code-signing monitor killed
audiomxd on load. Research detail: `Research/Guest/virtualaudio_speaker_route_throws.md`.

## VirtualAudio's mute-set throw — the chime's last blocker (2026-10-03)

`system-virtualaudio-cfw-mute_set_throw` (new), same
`VirtualAudio.plugin` binary, verb `cfw patch-virtualaudio-mute`, applied by
`cfw install` and `cfw update-environment` riding the same `patchMachO`
staged copy as `patch-virtualaudio` — staging restarts from the pristine
`.bak`, so the two verbs must share one call.

**Fault.** Establishing the speaker route asks the HAL device itself to
unmute: `Device_HAL_Common`'s set wrapper pushes `kAudioDevicePropertyMute`
('mute'/'outp'/0) and reads it back. The HAL *server* pre-validates the
device-level set at `HALS_UCPlugIn.cpp:1190` and rejects it 'what'
(2003329396) without ever forwarding the selector to the plugin — proven by a
guest probe whose `hasProperty:` override saw 60 selectors and never 'mute',
while the control-level 'bcvl' set on the same device succeeds (so no
plugin-side fix exists on iOS). The wrapper answers the failure by throwing
`CAException("Unable to set property data.")` out of the callback;
`RoutingManager.cpp:3515` catches it and abandons the route — the aggregate's
master stays `Null_Device`, no `PVMSetCurrentState`, and the boot charge chime
is silent. Every caller ignores the wrapper's return value, so the fix is the
same shape as the walker patch: branch the throw to the wrapper's own
epilogue. The FAIL/EXCEPTION diagnostics still log; the route proceeds.

**Reveal** (all Capstone-decoded, no literal address): anchor on the cstring
containing `Set mute value of %u on HAL device`, referenced exactly once in
`__text`; the wrapper is the enclosing pacibsp-to-pacibsp function. The site
is the wrapper's CAException block — allocation call, vtable/status stores
into `[x0]`/`[x0, #8]`, throw call, `brk` terminator; a CAException carries no
message string, so the walker patch's runtime_error shape does not match, and
the block runs 17 instructions where that scan budgeted 16 (the new scan
budgets 32). Discriminated from iOS 27's second, unrelated CAException (the
deactivated-device throw) by requiring an adrp+add forming a cstring
containing `Unable to set property data.` within 0x40 bytes above the site —
the EXCEPTION log that always precedes this throw. The epilogue is the
wrapper's single `retab` walked back through the shared guarded-canary chain;
it cannot be searched forwards from the throw because the throw sits below
the epilogue, so the retab is enumerated within the wrapper's bounds.
Verified on the real iPadOS 26.6.2 and iOS 27 binaries: exactly one site and
epilogue each (0xee224 → 0xedfcc; 0x111ac8 → 0x11179c), byte-identical
re-runs, and both verbs composing on one copy. Research detail:
`Research/Guest/virtualaudio_speaker_route_throws.md`.

## Guest audio through a Mac's microphone and speakers (2026-10-04)

An iPhone guest's audio node and tuning set are the D47's. Four changes take
out what they assume about its hardware; the measurements are in
`Research/Guest/virtio_sound_microphone.md` §7 and
`Research/Guest/virtio_sound.md` §9.

| Patch | Component | Effect |
| --- | --- | --- |
| `devicetree-cfw-product_audio_microphone_array` (new) | Every guest's DeviceTree, `fw patch` | Removes `supports-spatial-audio-capture` and `supports-audio-mix` from `/product/audio` (`DeviceTreePatcher.removeMicrophoneArrayClaims(from:)`). With them iOS 27's Voice Memos records through the four-microphone spatial route and the recording is silent. |
| `preboot-cfw-devicetree_microphone_array` (new) | Restored Preboot `devicetree.img4`, `cfw install` and `cfw update-environment`, every guest | The same removal for a VM patched before it (`vphone-cli cfw patch-dt-microphone-array`). |
| `system-virtualaudio-cfw-microphone_graph_chains` (new) | `/Library/Audio/Tunings/<AID>/VAD/graph_configurations.plist` and each `*_mic*_measurement.austrip` beside it | Every `<mic>_general` configuration with a `<mic>_measurement` sibling takes the sibling's `graph`, `austrip` and `propstrip` (`patch-virtualaudio-microphone-chains`), and every AUNBandEQ in those strips has its global gain set to 0 dB (`patch-virtualaudio-microphone-gain`; +18 dB on `bottom_mic_measurement`). A set with no such pair is left alone. |
| `system-virtualaudio-cfw-speaker_raw_chains` (new) | `/Library/Audio/Tunings/<AID>/VAD/graph_configurations.plist` | Every `speaker_*` configuration other than `speaker_raw` and `speaker_measurement` takes `speaker_raw`'s `graph`, `austrip`, `propstrip` and `volumeCommands` (`patch-virtualaudio-speaker-raw`). A set with no `speaker_raw` is left alone. |

All four are on in `standard`, need no firmware change, and are in the
installer's late list, so `cfw update-environment` brings them to a VM whose
plan predates them. The tuning files themselves are untouched except for the
one parameter word in each measurement strip; a strip whose saved state is
not whole parameter records is refused rather than rewritten.

Validation on `mictest-iphone` (iPhone99,11, iOS 27.0, cloudOS 26.4):
`vphone-cli cfw patch-virtualaudio-microphone-chains` on the guest's own
plist reported `back_mic_general`, `beamformed_mic_general`,
`bottom_mic2_general`, `bottom_mic_general` and `front_mic_general`, and a
second run none; `patch-virtualaudio-microphone-gain` on its
`bottom_mic_measurement.austrip` reported `AUNBEQ_2 global gain 18.0 dB -> 0
dB`, changing one word of the saved state; `patch-virtualaudio-speaker-raw`
reported eight speaker configurations. After `cfw update-environment` and a
boot, audiomxd built the recording route with `DSP chain
'bottom_mic_measurement'` and the guest's plist read back `speaker_general:
graph=speaker_raw austrip=speaker_measurement vol=["vugd"]`.

## VirtualAudio's device-state null gate — the singleton a guest never gets (2026-10-24)

`system-virtualaudio-cfw-device_state_null_gate` (new), same
`VirtualAudio.plugin` binary, verb `cfw
patch-virtualaudio-device-state-null-gate`, riding the same
`patchMachO` staged copy as the other four VirtualAudio verbs in both
`cfw install` and `cfw update-environment`. Patcher:
`FirmwarePatcher/CustomFirmware/ExecutablePatches/VirtualAudio/CustomFirmwareVirtualAudio.swift`
(`patchDeviceStateNullGate`, anchoring in `locateDeviceStateNullGate`
and `gatedDeviceStateSite`).

**Fault.** With the four speaker-route patches live on iPhone19,4 27.1
(24A94425, arm64e.x1), audiomxd segfaults (EXC_BAD_ACCESS far=0) on
queue AudioControl, in the plugin at 0xa16b0 reached
`HALS_AHPPlugIn::ObjectSetPropertyData` ←
`__vaemVADSerializationListener_block_invoke`. Publishing the route wakes
`VirtualAudio_Device`'s update (function at 0xa08bc), which pushes the
route's state at `DeviceStateManager` twice, each push behind its own
capability gate (checks at 0xfe810 and 0x225b88): gate `bl`, `cbz w0,
<skip>`, `bl` TheInstance (0x2b2988), `mov x20, x0`, `ldr x21, [x0]` —
the faulting unchecked read. The singleton's global (0x74ff28) is stored
only at 0x3ad0a8, deep in "Deferred Initialization" (0x3ab344, a
dispatch block whose only caller, 0x39924c, has no direct `bl`).

**Why no patch can publish the manager on a guest.** Deferred
initialization runs at plugin init — its "Beginning" log appears within a
second of launch — but on a machine with no haptic hardware it exits
without reaching SetInstance: the whole-life syslog of an audiomxd run
never logs "Ending Deferred Initialization", and when the fault lands no
thread is parked anywhere inside 0x3ab344…0x3ae2cc. It is not blocked;
it bails. The manager is a haptics-domain object (its accessor's own
assertion names DeviceStateManager; the actuator-port wait at 0x3ac024 —
100 ms polls against an 8-second deadline composed by the
`movz`/`movk`/`movk` triple at 0x3abed8 — is the same dependency in
another form) and a VM has no actuator to construct it around. So
TheInstance() logs "TheInstance() called before SetInstance()" and
returns null for the process's whole life, and any push that arrives
once the gates answer true faults. Observed crash times ran from ~10 s
to ~130 s into a life — the push timing varies with what triggers route
events; the first variant of this story ("0.6 s after every launch")
was the crash *loop's* cadence, not a fixed race window.

**Reveal** (all Capstone-decoded, no literal address). TheInstance is
found from its own diagnostic: the "TheInstance() called before
SetInstance()" cstring, referenced exactly once in `__text`; the
prologue above the reference is its entry. Every direct `bl` to that
entry — six on 27.1 — is filtered to the gated shape both device-state
updates share: a call at −8, the `cbz w0` at −4 skipping forward past
the whole update (target beyond the `ldr` at +8), the return moved aside
at +4 (`mov xN, x0`), and the unchecked dereference at +8 (`ldr xM,
[x0]`). Exactly two callers carry the shape; a build with a different
count is refused rather than half-patched. The plugin header gates
everything first: cputype arm64 and cpusubtype (masked of the LIB64
bit) 12 — arm64e.x1. Any other subtype reports "nothing to do" and
writes nothing, which is what keeps 26.6.2 and 27.0 byte-identical; a
file that is not a thin arm64 image falls through to the anchor's own
refusal.

**The write.** Each gate-check `bl` is redirected to TheInstance —
0xa16a0 `bl 0xfe810` → `bl 0x2b2988` (0x9401745c → 0x940844ba) and
0xa16dc `bl 0x225b88` → `bl 0x2b2988` (0x9406112b → 0x940844ab), from
`ARM64Encoder.encodeBL`. The `cbz w0, <skip>` below each now tests the
singleton: null, the update is skipped through the function's own path —
exactly what every build does when its gate answers false; present, the
fall-through re-calls TheInstance and the whole update (the save, the
dereference, the lock, the push) runs untouched. Nothing is deleted and
nothing is permanently disabled: the update happens whenever there is a
manager to receive it, which is everything this code can do on a guest
whose manager cannot be constructed and everything it does on one whose
manager can. The gate-check calls themselves are queries whose results
only fed those branches; their loss is the check, which the singleton's
existence now subsumes. Idempotent: a re-run finds the gate slot already
calling TheInstance and writes nothing.

**The two variants this replaces, and what each taught.** The first cut
(`…-device_state_guard`, 2026-10-23) made each gate's `cbz w0` branch
unconditional, permanently skipping both pushes. Live-validated: five
minutes of stable audiomxd, crash reports frozen, the system-sound
stream routed on `PuffinOutput` with its DSP chain running. Rejected on
review: it wins by discarding the feature — on a foldable those pushes
are how the audio graph learns the posture. The second cut
(`…-device_state_early_publish`, same night) left the deferred-init
actuator wait at once (`b.ls` → `b` at 0x3ac044) so construction and
SetInstance would run immediately. Offline it resolved cleanly; live it
was a no-op — the wait loop's "Beginning loop to wait for actuator port"
log never appears on this guest, because the product-flag routing at
0x3abf28 branches around the loop, and deferred init bails before
SetInstance regardless. That run produced the construction evidence
above (no "Ending", no parked thread) and one more crash at 31 s of
process life. The null gate is the third and honest cut: it does not
pretend the manager can exist; it makes the update wait for one.

**The other callers, examined and left alone.** The remaining
HapticAttenuationIODelegate callers (0x4f7dec dereferences unguarded
behind a capability flag that reads false without a Taptic Engine;
0x4f7b94/0x4f9114/0x5013ac pass the singleton into 0x2b30b4, reached
only through the coordinator's activation, which needs an actuator
port) never faulted across every observed run. With the null gate they
keep their existing behavior: on a guest they are never reached, and if
a future build ever reaches them pre-construction the gate's matcher
refuses (it requires the gate shape) and the site gets its own patch.

**Status.** Patcher, declaration, verb, installer wiring, tvOS block
lists and unit tests are in; on the real 27.1 binary the verb resolves
TheInstance at 0x2b2988 and redirects exactly the two gate-check calls
(six bytes), a second run is byte-identical, and the 27.0 and 26.6.2
plugins keep their SHA-256s. `FirmwarePatcherTests` shows no new
failures against a HEAD baseline. Verified in the guest (2026-10-24
morning, bundle `2.12.0-local.6a386de6`): the update log records both
redirects (0xa16a0, 0xa16dc -> bl 0x2b2988), audiomxd holds one pid
from t+30 s past t+5 min — the very window (10-130 s) the early-publish
run died in — the audiomxd crash count stays at the 30 the earlier
variants left, and RTAID telemetry still shows the SystemSounds stream
routed on `PuffinOutput` with its DSP chain running.
