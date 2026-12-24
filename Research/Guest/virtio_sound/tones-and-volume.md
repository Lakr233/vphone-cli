[Guest audio through virtio-snd](../virtio_sound.md)

# Tones, volume and the speaker chain

## 7. Tones stayed silent: the guest claimed a Taptic Engine (2026-10-03, night)

With routing and the plugin both working, Safari played and a ringtone preview
still did not. audiomxd shows the tone's route built and its AudioQueue
created (`AudioQueueObject: New output; format 2 ch, 44100 Hz, aac`) and
deleted six seconds later without ever starting. The reason is in
mediaplaybackd, which plays tones for the client:

```
itemfig_postReadyForInspectionPayload…: Track ID 1 soun … Track ID 2 hapt … Track ID 3 hapt
FigHapticEngineCreate: called, AudioSession:… Locality:…
activating connection: mach=true … name=com.apple.audio.hapticd
XPC timeout
AVHapticClient.mm:1160  Initial XPC call to server timed out. Invalidating connection to prevent hang
   (six times, one second apart)
CHHapticEngine.mm:649   createHapticPlayerWithOptions: ERROR: Server failure: … Code=4099
<<< FigHapticEngine >>> signalled err=4099
playerfig_prepareWorkingItem2: itemfig_rebuildRenderPipelinesAndBoss() failed with err=4099
playerfig_prepareWorkingItem: current item … failed to prepare (4099), advancing to next item
```

A system tone carries haptic tracks beside its audio. In MediaToolbox
(26.6.2 cache), `itemfig_rebuildRenderPipelinesAndBossGuts` calls
`FigHapticEngineCreate` when the item's `PlayHapticTracks` is set, and any
error from it leaves through the function's failure exit (`cbnz w27` at
`0x197832dd4`): the item fails as a whole, audio included.
`com.apple.audio.hapticd` is a Mach service of audiomxd
(`com.apple.audiomxd.plist`), and on a VM nothing behind it answers.

`PlayHapticTracks` comes from the client. ToneLibrary sets
`[playerItem setPlayHapticTracks:YES]` when
`-hasSynchronizedVibrationsCapability` is true, and logs how it decided:
"MobileGestalt returned %{BOOL}u for the deviceSupportsHaptics capability, and
%{BOOL}u for the deviceSupportsClosedLoopHaptics capability". Those answers
come from the device tree:

| Tree | `/product` children | `/product/haptics` |
| --- | --- | --- |
| vphone600 (guest) | vphone600-gestalt-variants, maps, haptics, usb-device, util | `closed-loop = 1`, `supports-3rd-party-haptics = 1` |
| `DeviceTree.j410ap` (iPad16,1) | camera, facetime, maps, audio | none |
| `DeviceTree.j820ap` (iPad17,3) | camera, facetime, maps, audio | none |

So the guest says it has a Taptic Engine and the iPad it presents does not.
The first fix made the node follow the board, which removed it on an iPad.

**An iPhone guest fails the same way.** On an iPhone99,11 guest running iOS
27.0, a tone preview logged the same six hapticd timeouts, the same
`FigHapticEngineCreate` 4099, and the item failed and was dropped. That guest
boots the shared vphone600 tree, has no board tree of its own to follow, and a
real iPhone's tree does have `/product/haptics`; following the board can never
remove it there. What decides it is not the device the guest presents but the
hardware behind it: no VM has a haptic actuator, and nothing serves
`com.apple.audio.hapticd`. So the removal is now unconditional.
`devicetree-cfw-product_haptics_node` takes the node out of every tree
`fw patch` writes — an iPhone guest's one tree, an iPad guest's installed tree,
and its `RestoreDeviceTree`, which is patched exactly as an iPhone guest's
tree is and from which restore reads nothing of the node — and
`preboot-cfw-devicetree_haptics` (`vphone-cli cfw patch-dt-haptics <dt>`)
does the same to a guest that is already installed, with no board tree
needed. `cfw install` and `cfw update-environment` run it for every guest.

**The answers are cached.** libMobileGestalt writes
`/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches/com.apple.MobileGestalt.plist`
at first boot. On the test guest the node was gone from `IODeviceTree` after
`cfw update-environment`, and Settings still showed the Haptics row and
mediaplaybackd still timed out on hapticd, until that file was removed and the
guest rebooted:

```
vphone-launchpad-cli guest rpc <machine> files.remove \
  '{"path":"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches/com.apple.MobileGestalt.plist"}'
vphone-launchpad-cli guest rpc <machine> system.reboot '{"force":true}'
```

A guest created with the patch never caches the wrong answers: its tree is
written before its first boot. An existing one needs the file removed, and
the host cannot do it. The guest's container holds s1 System, s2 Data, s3
xART, s4 Hardware, s5 Preboot and s7 User; Data and User are FileVault
volumes whose keys are in the guest's SEP, and `diskutil mount` on the host
answers "This is an encrypted and locked APFS Volume". The volume the
installer mounts beside System is xART, where the gigalocker lives. An
earlier installer change that removed the cache from that volume could never
find it: after a live `cfw update-environment` the cache still had its
first-boot modification time.

So vphoned does what the two commands above do, less the reboot, at startup
(`VPhoneDaemon/Daemon/GuestMobileGestaltCache.swift`). The rule is the age of
the cache against the tree the guest booted,
`/private/preboot/<hash>/usr/standalone/firmware/devicetree.img4`, the file
the installer patches. The host changes that tree only with the VM stopped,
and the installer writes a guest file only when its verb changed it, so a
cache older than the tree was worked out from an older tree and is removed:

```
vphoned: MobileGestalt cache predates the device tree, removed it; a restart makes the new answers take effect
```

A cache written after the tree was written by a boot of that tree, and is
left alone without a line. That covers every Preboot tree repair (the haptics
removal, the board audio node) and needs no state, so it works the first
time a new vphoned runs on an old guest. Processes that read the cache keep
their answers until they exit, so the removal takes full effect at the next
boot; vphoned does not restart the guest itself. Until then `/v1/health`
reports `mobilegestalt_restart_pending: true`.

For an existing guest that is `cfw update-environment`, one boot (vphoned
drops the cache), and one restart. A new guest, and every later boot of an
updated one, does nothing: its cache is newer than its tree.

**Verified** (`audiotest-ipad`): after the cache was rebuilt the Ringtone page
has no Haptics row, mediaplaybackd makes no hapticd connection, and a tone
preview plays on the Mac — heard, and in `vpquery.log` a 20 s stream with 237
writes and none starved.

**Verified on an iPhone guest** (`audiotest-iphone`, iPhone99,11 / iOS 27.0):
with the node removed and the cache rebuilt the Ringtone page has no Haptics
row, mediaplaybackd makes no hapticd connection, and with ProductID 8010 a
tone preview plays (§6, "iPhone guests").

**Verified as an upgrade** (`mgtest-ipad`, iPad16,1 / 26.6.2, created with a
bundle from before the removal, so it booted with the node and cached the
old answers, Haptics row showing): after `cfw update-environment` from this
build the node is gone from `IODeviceTree`; on the first boot vphoned leaves
its marker for that boot session in
`/var/root/Library/Caches/com.vphone.vphoned.mobilegestalt-dropped` and the
cache file is new; after one restart the Haptics row is gone, the cache keeps
its modification time (nothing removed again), and a tone plays — 16.12 s,
190 writes, none starved. `/v1/health` was not read in that run; the marker
file is what its field reports.

## 8. The volume moved a number and nothing else (2026-10-04)

On an iPhone guest (iOS 27.0) the volume keys moved the guest's volume
(`active_volume` 0.5 → 0.625) and the Mac played at the same level
throughout. Every route activation and every volume change logged

```
OutputVolumeControl_HAL_Common.cpp:1314  Setting hardware volume to -29.000000 dB
Device_HAL_Common.mm:317   Set decibel volume value of -29.000000 on HAL device 43 (selector: kAudioDevicePropertyVolumeDecibels; scope: 'outp'; element: 0).
HALS_UCPlugIn.cpp:1191     HALS_UCPlugIn::ObjectSetPropertyData: failed: … Error: 2003329396
Device_HAL_Common.mm:330   FAIL with status 2003329396 ("what"): mDeviceID 43 (uid "PuffinOutput"); selector "vold"; scope 'outp'; element 0
```

The pspk route runs in HardwareOnly volume mode: VirtualAudio leaves the
loudness to the device and sets `vold` (and `mute`) on it. The HAL turns a
device-level `vold` or `mute` into a set on the device's volume or mute
control, and the set reaches the control: `ASDLevelControl`'s
`setProperty:` (`0x41f50` in the guest's AudioServerDriver) clamps the value
and tail-calls `changeDecibelValue:` or `changeScalarValue:`, and
`ASDBooleanControl`'s calls `changeValue:`. The framework's own are

```
42a20: mov w0, #0x0 ; ret        -[ASDLevelControl changeDecibelValue:]
42a28: mov w0, #0x0 ; ret        -[ASDLevelControl changeScalarValue:]
3b680: mov w0, #0x0 ; ret        -[ASDBooleanControl changeValue:]
```

— a driver is expected to subclass them, and until it does every change is
refused with 'what'. That is also the mute set `mute_set_throw` quiets: the
selector was never withheld from the plugin, it arrived at the mute control
and was refused there.

The plugin's controls are now subclasses whose hooks take the change, and
the device turns them into a gain its streams apply: silence when muted,
otherwise the control's decibels as a factor, ramped across one I/O block,
on the mix as the I/O thread hands it over. The microphone device takes mute
only.

The speaker's control ranges from -36 dB to 0 dB, not the macOS plugin's -60:
VirtualAudio maps the guest's volume onto the range in a straight line
(`VolumeProperties for Port: pspk is [ Min: …; Max: 0 ]`), so the bottom
decides how loud half volume is, and -30 dB through a Mac's speakers is
close to nothing.

Measured on the iPhone guest, Safari playing: three volume-up and five
volume-down presses log `device speaker: unmuted, -15.8 dB, gain 0.163` →
`-9.0 dB, gain 0.355` → `-20.2 dB, gain 0.097`; audiomxd logs `Setting
hardware volume to -13.500000 dB` with no `FAIL` for `vold` or `mute`; the
stream runs 240 s with 0 starved.

Not this: Control Center's volume slider on an iOS 27 guest stays full and
does not move. SpringBoard cannot reach the volume service at all —

```
kernel: Protobox: SpringBoard(36) deny(1) mach-lookup com.apple.mediaexperience.avvolumeclient.xpc
SpringBoard: -AVVolumeClient- -[AVVolumeClient initInternalWithType:]: Failed to create FigVolumeController for type 1: -16155
SpringBoard: [MRAVVolumeClientEndpoint] VolumeController unavailable; will retry on next activation
```

audiomxd registers the service and SpringBoard holds
`com.apple.private.mediaexperience.controlcentervolumeclient.allow`; the
lookup is refused by the kernel's sandbox. Traced — see
`Research/Guest/ios27_cc_volume_sandbox.md`. The profile evaluated for
SpringBoard is the one baked into the cloudOS 26.4 Sandbox kext (iOS 27 ships
no userland platform profile collection), and it predates the iOS 27 service:
the 26.4 collection names the old `com.apple.coremedia.volumecontroller.xpc`
and the sibling mediaexperience services but not `avvolumeclient` nor the
`controlcentervolume` entitlement. mach-lookup is evaluated by the in-kernel
Protobox engine (reached from launchd/libxpc's `sandbox_check_by_audit_token`),
not a `mac_policy_ops` hook, so `kernel-boot-sandbox_ext` cannot reach it.
The obvious guest-side fix — add the global-name to SpringBoard's own
`com.apple.security.exception.mach-lookup.global-name` array and re-sign, the
escape hatch Campo uses — was tried and **does not work for SpringBoard**: the
name is confirmed in SpringBoard's DER entitlements yet the denial is
unchanged, because SpringBoard's platform profile does not honour the
exception entitlement the way Campo's `temporary-sandbox` profile does. The
remaining options (a scoped `sandbox_check` short-circuit in the launchd hook,
or a kernel Protobox patch) and their blast radius are in the note. The volume
keys do not go through that service.

## 9. Playback sounded like wind: the speaker chain was the board's (2026-10-04)

With recordings on an iPhone guest matching the Mac's own (see
`virtio_sound_microphone.md` §7), playing one back in the guest still
sounded noisy. Every `speaker_*` configuration of the D47 tuning set
(AID8018) but two runs `speaker_general.dspg`: a loudness normalizer
(`AULDNM`), a DC blocker, a virtual bass (`AUVirtualBass`), rotation shading,
crosstalk cancellation, an equalizer, a volume taper, a multiband compressor,
a second equalizer, two `AUBuzzKill`s and a limiter — a small speaker's
correction. audiomxd's own level report across it, for a system sound:
`PreDSP … rms:[-52.6], peaks:[-35.4]`, `PostDSP … rms:[-26.5], peaks:[-7.8]`,
26 dB up. Through a Mac's speakers the quiet low end of a recording comes
out as noise.

`speaker_raw` is the same route with rotation shading, a volume
(`AUVolume`, driven by the `vugd` graph parameter rather than
`speaker_general`'s `vtvs`) and a limiter. `system-virtualaudio-cfw-speaker_raw_chains`
gives every `speaker_*` entry in `graph_configurations.plist` other than
`speaker_raw` and `speaker_measurement` the raw one's `graph`, `austrip`,
`propstrip` and `volumeCommands` (`vphone-cli cfw
patch-virtualaudio-speaker-raw`). It runs after `speaker_graph_chains`, which
is still what keeps the chain factory off the physical speaker.

Without the normalizer the middle of the volume slider was quiet: the route
sets the plugin's control in a straight line of decibels over its -36 dB
range, -20.2 dB at 7/16. The plugin now takes the control's position in its
range, squared, as the gain (`applyGain`): -14.4 dB at 7/16, -12 dB at half,
unity at the top. The control's decibels are what VirtualAudio reads back and
are unchanged.

Heard on `mictest-iphone` by the person testing: "much better" with the raw
chain, then "a little quiet", which the taper answers. Not measured: the
level across the raw chain, the volume keys after the change (the plugin's
log shows the value still arrives), and an iPad guest, whose tuning set this
patch also rewrites if it has a `speaker_raw`.

## Reveal and validation

1. Kernel side present: `strings` on the decompressed kernelcache shows the
   `AppleVirtIOSound` personality above.
2. Plugin loaded: `logs.syslog` for `audiomxd` shows
   `com.vphone.audio/virtiosound` lines `stream 0: 48000 Hz, 2 channels…` and
   `published 1 virtio sound device(s)`.
3. VirtualAudio initialized: `audiomxd` logs `Defaults key ProductIDOverride
   was defined to 8010`, `PlugIn initialized ? 2` / `VA Init Status: 0`, no
   `PRECONDITION FAILURE`, and no `VirtualAudio PlugIn is not initialized yet`
   when an app opens a session. The plugin and vphoned supply the override
   (§6); `vpquery.log` says what the plugin found and did.
4. Sound on the host: audible, and still audible after a stop. Beyond the
   plugin's own defaults (§6) the speaker route needs the VirtualAudio patches
   (`virtualaudio_speaker_route_throws.md`). In `vpquery.log`, every stop —
   the second and later ones included — leaves a counter line with `writes` in
   proportion to the seconds played, `0 starved`, and `in` at the nominal
   rate; `logs.syslog` for audiomxd shows no `Re-anchoring IO timeline` and no
   `could not establish a timeline`.
5. Hardware volume: the plugin answers the pspk route's volume queries with a
   real control set — dsrc selector ('ispk' "Speakers"), mute, volume — added
   from `halInitializeWithPluginHost:` after device init, before
   `addAudioDevice:`. Init-time `addControl:` fails the whole device
   activation (`HALS_PlugIn.cpp:162`); this lifecycle moment does not.
   Validated by staged isolation on ipad-pro-13 (2026-10-03): with
   `endpointTypeInfo` deleted, audiomxd restart, RingtonePreview playback,
   and a tone tap preview all left it absent — no more `Unspecified` rewrite
   — and `[volm/outp/0]` writes on the VAD succeed. Two constraints the
   controls themselves carry on iOS: construct them through the
   explicit-class initializers (`initWithValue:…andObjectClassID:` and the
   decibel twin), never the factories — the factories are state-dependent and
   returned the raw FourCharCode 'togl' as an `id`, crash-looping audiomxd —
   and never call `booleanValue` on the result (the getter is `value`;
   the selector does not exist and faults inside audiomxd). And the controls
   alone still do not give the device a mute property: iOS ASDAudioDevice's
   device-level dispatch has no 'mute' case at all, so
   `VPVirtIOSoundDevice` overrides the five ASD property methods and answers
   `kAudioDevicePropertyMute` from a shadow ivar, forwarding sets to the
   registered mute control (see the handoff in
   `virtualaudio_speaker_route_throws.md` for the disassembly).
6. Dual-rate (44100 ringtone previews): the device advertises
   `@[@44100, @48000]` and the 48 kHz stream carries a 44100 physical format;
   `setSamplingRate:`/`deviceChangedToSamplingRate:` move an atomic HAL rate
   under the mix block, which linearly resamples 44100→48000 onto the wire
   while the clock re-derives how long its period lasts (§6). Verified
   booting and answering at both nominal rates — and disproven as the ringtone gate: a 44100-nominal
   boot fails the tone tap exactly like a 48000 one. The gate is the
   RingtonePreview category itself; see the session-5 section of
   `virtualaudio_speaker_route_throws.md`.
