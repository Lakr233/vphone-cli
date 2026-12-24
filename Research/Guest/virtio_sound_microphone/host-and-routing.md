[Microphone input through virtio-snd](../virtio_sound_microphone.md)

# State, driver API, host and routing

## 0. Where the chain stands

| Layer | State |
| --- | --- |
| Host backend | Was already there: the VM's `VZVirtioSoundDeviceConfiguration` has a `VZHostAudioInputStreamSource`. What was missing is the microphone usage description macOS wants from the process that opens the microphone (§3). |
| Guest kernel | `AppleVirtIOSound` reports stream 0 as an input stream (`direction 1, formats 0xa0020, rates 0x480, channels 1-2`) and serves selector 9, the receive transfer the macOS plugin uses (§6). |
| Guest HAL plugin | Publishes a second device, the microphone, with the input stream (§5). |
| Guest routing | The microphone device must be named `Digital Mic`, the route handler for play-and-record needs its speaker-protection gate opened, and the streams must accept the format that route sets on them (§4). With the three, Voice Memos records on an iPad guest (iPadOS 26.6.2). On an iPhone guest (iOS 27.0) the route builds and Voice Memos fails before any I/O, in the capture stack (§6). |
| Guest tunings | An iPhone guest's device tree and tuning set are the D47's, made for its four microphones and its speaker. With them a recording was silent, then loud and noisy; §7 is what was removed and what the same recording measures now. |

## 2. The AudioServerDriver input API

Introspected from the host's shared cache with `class_copyMethodList`. The
`AudioServerDriver.tbd` the guest plugin links needs no additions: it binds
whole classes (`objc-classes:`), and selectors resolve at runtime.

`ASDAudioDevice`, input-relevant surface: `addInputStream:`,
`removeInputStream:`, `inputStreams`, `hasInput`, `canBeDefaultInputDevice`
(+ setter), `inputLatency`, `inputSafetyOffset`, `inputMaximumIOFrameSize`
(+ setters), `willDoReadInputBlock` (+ setter + `willDoReadInputBlockUnretainedPtr`),
`startIOForClient:` / `stopIOForClient:`, `beginIOOperationBlock` /
`endIOOperationBlock`.

`ASDStream`: `initWithDirection:withPlugin:` (direction is the scope
fourcc), `setDirection:`/`direction`, **`readInputBlock` (+ setter +
`readInputBlockUnretainedPtr`)**, `readIsolatedInputBlock`, `terminalType`
(+ setter), `startingChannel`, `latency`, `setIsActive:`,
`channelCategoryForChannelIndex:` / `channelNameForChannelIndex:` /
`channelNumberForChannelIndex:`, and a DSP-hook family
(`processInputBlock`, `convertInputBlock`, `mixOutputBlock`, …) the virtio
plugin leaves alone.


The guest's framework has the same input surface: its own method dump lists
`addInputStream:`, `removeInputStream:`, `inputStreams`, `hasInput`,
`setCanBeDefaultInputDevice:`, `setInputLatency:`, `setInputSafetyOffset:`,
`setWillDoReadInputBlock:` on `ASDAudioDevice` and `readInputBlock`,
`setReadInputBlock:`, `readInputBlockUnretainedPtr` on `ASDStream`. Every
block property has an `…UnretainedPtr` twin, the copy the I/O thread calls,
which `performStopIO` and `stopStream` clear (`virtio_sound.md` §6): the read
block, like the mix block, has to be set again before every start.

## 3. The host side

`VZHostAudioInputStreamSource` opens the Mac's microphone when the guest
starts its input stream, in the `vphone-vm` process. macOS asks the user on
behalf of the process responsible for that, and refuses a process whose
bundle has no `NSMicrophoneUsageDescription`. `VPhone.bundle` had none.

* `VPhone.bundle/Contents/Info.plist` now carries the description, and
  `InfoPlist.xcstrings` (the catalog that already translated the location
  prompt for `VPhoneLocation.app`) is compiled into the bundle's own
  `Resources` as well, so the prompt is in the user's language.
  `ValidateBundle.sh` checks both.
* Launchpad's `Info.plist` and catalog carry the same text. A VM that
  Launchpad starts is responsible for itself (`responsibility_spawnattrs_setdisclaim`),
  but when that call is unavailable the VM is attributed to Launchpad, the
  same arrangement as the location descriptions there.
* The bundle's programs are signed ad hoc, so the permission macOS records
  is tied to a code hash: a new bundle version asks again.

Which hash, and what would make macOS ask once, measured on the host
(2026-10-04) with a small tool that reads
`AVCaptureDevice.authorizationStatus(for: .audio)`, started responsible for
itself as Launchpad starts a VM. Both builds of it were signed ad hoc with
`designated => identifier "…"`, the one requirement an ad hoc signature could
share between builds:

| Tool | Status |
| --- | --- |
| build 1, before asking | `notDetermined` |
| build 1, after the prompt was allowed | `authorized` |
| build 1 copied to another folder | `authorized` |
| build 2, in another folder and in build 1's place | `notDetermined` |
| another program started by an allowed one, without the disclaim | `authorized` |
| the same, after the program that started it exited | `authorized` |

So the permission follows the code hash of the responsible process, not its
path, and for ad hoc code a designated requirement that names only an
identifier changes nothing. The responsible process of a VM that Launchpad
starts is that bundle's `vphone-cli` (`responsibility_get_pid_responsible_for_pid`
on a running `vphone-vm` and on its Virtualization XPC service both give it),
which is why every bundle build is asked again. A program started by one that
holds the permission is not asked, and stays so after its parent exits.
Asking once therefore needs a process with a stable signature to be
responsible for the VM: Launchpad itself, which is signed with a Developer ID
and already carries the description, or a small signed launcher inside it
that starts `vphone-cli` and stays. Launchpad disclaims the VM on purpose, so
that is its decision to change and is not done here.

The host captures at its own rate and Virtualization.framework hands the
guest the 48 kHz float frames the stream was set up for.

## 4. The routing side

### The device's name decides the port

VirtualAudio's device factory builds a physical device, and a port, only for
the UIDs in its table (`0xe1354`… in the 26.6.2 binary): `Speaker`,
`AppleSongbirdDSP`, `PuffinInput`, `PuffinOutput`, `Actuator`, `AOP Audio-1`,
`HP16Mic`, `Digital Mic`, `DigitalMic`, `Mic`, `Hawking`, `Flicker`,
`Penrose`, … One UID names one kind of port, so the speaker (`PuffinOutput`,
`pspk`) and the microphone cannot be one HAL device: the plugin publishes two
per `AppleVirtIOSound` service.

Three names were candidates for the microphone:

| UID | What VirtualAudio builds | Result |
| --- | --- | --- |
| `Hawking` | a `phki` port, "Hawking Input" (`Device_Hawking_Aspen.cpp`). The earlier experiment that found it ran with an output-only device. | Not the built-in microphone: record routes are written against `pmbi`. Not tried with an input stream. |
| `PuffinInput` | `Device_Puffin.cpp`'s input twin of the speaker (`0x28f24c`; it throws "Puffin audio device has no input streams" without one). Port type `pmbi` (`0x28f09c`). | The port is published, bare. Every record route asks it for the product's microphone sub-ports and throws: `Port.cpp:776 EXCEPTION (std::logic_error): "No match found for internal sub-port ID: vcrg"` for speech detection (`crec`/`vrom`), `… btm1` for a recording app (`cpar`/`imdf`), then `Route change failed: nort.` |
| **`Digital Mic`** | the codec microphone (`Device_DigitalMic_Aspen.cpp`), with the sub-ports the routing settings define for the product. | `Adding port [ type: pmbi; uid: Built-In Microphone … rout: 1 ]`, no sub-port exception, and the route source reads `'pmbi'; iPad Microphone; Built-In Microphone`. |

So the microphone device is `Digital Mic` unless
`VPhoneVirtIOSoundInputDeviceUID` names another. With it, at audiomxd launch
VirtualAudio reads the input volume control (`Device Digital Mic, hardware
volume range: -60.000000 0.000000 [inpt/0]`) and builds the speech-detection
aggregate on it (`VAD [vspd] AggDev`, master `Digital Mic`).

### The route a recording app asks for

Voice Memos records with category `cpar` (play and record), mode `imdf`.
`RoutingHandler_PlaybackAndRecord_GenericConfig1` builds that route in full:

```
…GenericConfig1.cpp:160   Activating route [ … { [ source: 'pap ' … / destination: 'pspk'; Speaker; PuffinOutput ],
                                               [ source: 'pmbi'; iPad Microphone; Built-In Microphone / destination: 'pap ' … ] } ]
AggregateDeviceUtilities.cpp:622   Creating HAL Aggregate … master = "Digital Mic"; subdevices = ( "Digital Mic", PuffinOutput ); uid = "VAD [vdef] AggDev 7"
StreamUtilities.cpp:376   Created virtual stream for [vdef] (cpar/imdf) port pmbi with DSP chain 'none' …
StreamUtilities.cpp:376   Created virtual stream for [vdef] (cpar/imdf) port pspk with DSP chain 'speaker_general' …
…GenericConfig1.cpp:368   HAL Speaker Protection is missing. Failing route …
RoutingManager.cpp:3524   Routing is not supported: attempt to activate the routes failed.
VirtualAudio_PlugIn.mm:2815  EXCEPTION (routeUpdateInfo.first): "Route change failed: nort."
```

and then declines it for the capability the playback handler declined the
ringtone route for (`virtualaudio_speaker_route_throws.md`): HAL Speaker
Protection, which only a physical codec reports. The gate has the same shape
in both handlers and on both builds:

| Build | Gate | Decline's log block | Fall-through |
| --- | --- | --- | --- |
| iPadOS 26.6.2 | `0xea274  tbz w9, #0x0, 0xea588` | `0xea588  mov w0, #0x14` (above it `b 0xea6d4`) | `0xea278`, which reloads what it reads from the stack |
| iOS 27.0 | `0x10e468 tbz w9, #0x0, 0x10e6f0` | `0x10e6f0 mov w0, #0x14` (above it `b 0x10e814`) | `0x10e46c`, the same |

`system-virtualaudio-cfw-speaker_protection_gate` therefore writes a second
site, record `….playback_and_record`: the log block's head becomes a branch
back to the gate's fall-through, exactly as in the playback handler, found by
this handler's own file name
(`RoutingHandler_PlaybackAndRecord_GenericConfig1.cpp`). The verb
`cfw patch-virtualaudio-sp-gate` patches both; `cfw install` and
`cfw update-environment` already run it.

This handler also masks a volume-mode lookup with the 33-bit packing mask
(`0xea3fc`), but branches on it between two ways of building the route. It
is not a precondition and nothing declines there.

### The format the route sets on the streams

With the gate opened the route reached its last step and failed there:

```
Stream_HAL_Common.cpp:408   Synchronously setting physical format to [ 32/48000/2; … ] on stream 44.
HALS_UCPlugIn.cpp:1190      HALS_UCPlugIn::ObjectSetPropertyData: failed: … Error: 2003329396
HALPropertySynchronizer.h:311  error 2003329396 (what) setting property data for property [pft /glob/0] on id 44.
AggregateDevice_Duplex.h:163   EXCEPTION (kAudioHardwareUnspecifiedError): "failed to set the new format on the aggregate device"
```

Stream 44 is the speaker's, left at 44100 by the last system sound. A
playback route moves the rate through the device (`nsrt`, which the plugin
already answers itself because `ASDAudioDevice` refuses it for a plugin
device; `virtio_sound.md`, validation item 6). The duplex aggregate sets the
stream's physical format instead, and `ASDStream` refuses that the same
way. The plugin's streams now take a refused `pft `/`sfmt` set whose rate
the device supports and make it the device's rate change, which reaches
every stream: `stream 1: format set to 48000 Hz through the device`.

Two messages in the same capture did not stop the route and are left alone:
`error 'what' setting property data for property [ssrc/inpt/0] on id 37`
(VirtualAudio selecting a data source on the device; the plugin's selector
control answers the control-level property, not this device-level one) and
`We expect this device to report a correct clock domain, but it is coming
back as NULL/zero`.
