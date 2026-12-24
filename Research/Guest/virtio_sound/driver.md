[Guest audio through virtio-snd](../virtio_sound.md)

# The device and VirtualAudio's setup

## 1. Nothing in iOS drives the virtio sound device

The cloudOS kernelcache (`kernelcache.research.vphone600`) carries the kernel
half. `com.apple.driver.AppleVirtIO` has a personality matching virtio device
`0x19` (virtio-snd):

| Key | Value |
| --- | --- |
| `IOClass` | `AppleVirtIOSound` |
| `IOProviderClass` | `AppleVirtIOTransport` |
| `IOVirtIOPrimaryMatch` | `0x00191af4` |
| `IOUserClientClass` | `AppleVirtIOSoundUserClient` |

The userspace half is a CoreAudio HAL plugin, and only macOS has one:
`/System/Library/Audio/Plug-Ins/HAL/AppleVirtIOSound.driver` (factory
`AVIOPluginFactory`, classes `AVIOPlugin : ASDPlugin`, `AVIODevice :
ASDAudioDevice`, `AVIOStream : ASDStream`). The guest's
`/System/Library/Audio/Plug-Ins/HAL` holds `BuiltinAudioPlugin`, `AppleAOPAudioPlugin`,
Bluetooth, AirPlay and USB plugins and nothing for virtio. The cloudOS 26.4 system
image has no HAL plugins at all, and the iPhone 27.0 image has none for virtio
either (checked in each IPSW's `.dmg.aea.mtree`, which is plaintext once the
`pbze` chunks are decompressed).

### The user-client protocol

Read out of the macOS plugin's arm64e slice. Every selector forwards one
virtio-snd request, so the structures are the virtio specification's:

| Selector | Call | virtio-snd request |
| --- | --- | --- |
| 1 | `IOConnectCallMethod`: 1 scalar (stream ID) in, 32-byte struct out | `PCM_INFO` → `virtio_snd_pcm_info` |
| 3 | `IOConnectCallMethod`: 1 scalar in, 24-byte struct in | `PCM_SET_PARAMS` (`virtio_snd_pcm_set_params`; header left zero, the kernel fills it) |
| 4 | scalar | `PCM_PREPARE` |
| 5 | scalar | `PCM_START` |
| 6 | scalar | `PCM_STOP` |
| 7 | scalar | `PCM_RELEASE` |
| 8 | `IOConnectCallAsyncMethod`: 1 scalar in, the PCM bytes as the input struct | TX transfer |
| 9 | `IOConnectCallAsyncMethod`: 1 scalar in, the period buffer as the output struct | RX transfer |

The stream count is the `AVIOSoundStreamCountKey` property on the
`AppleVirtIOSound` service. Async references use three slots, with the callout
signed with the zero discriminator (`paciza`) as any C function pointer is on
arm64e. The macOS plugin sizes a period as a twelfth of a second rounded up to a
page, keeps twelve periods, flushes whole periods every 1/24 s on a dispatch
timer, and only lets the I/O thread reuse a region once its transfer has
completed. Its device clock is free running from `mach_absolute_time`, with a
timestamp period of `rate × 260 / 1000` frames and safety offsets of 100 frames.

### `VPhoneVirtIOSound.driver`

`VPhoneGuestComponents/VirtIOSound` is the iOS plugin built from that protocol.
It is written on AudioServerDriver, the private framework `BuiltinAudioPlugin`
itself uses on iOS (its log shows `ASD_Initialize`); the classes are declared in
`VPVirtIOSoundAudioServerDriver.h` and bound through `AudioServerDriver.tbd`.
It publishes two HAL devices per `AppleVirtIOSound` service, a speaker with one
output stream per virtio output stream and a microphone with one input stream
per virtio input stream, each at the format the device offers (32-bit float,
48 kHz from `VZHostAudioOutputStreamSink` and `VZHostAudioInputStreamSource`).
A virtio stream is released when CoreAudio stops and the last transfer has come
back, so an idle guest does not keep the host audio device running and the host
microphone is open only while the guest records.

The speaker's 1/24 s flush timer is armed in `startStream` and disarmed when
`stopStream` starts the drain; draining needs no flush, since the device's
returns end it. Until 2026-10-09 the timer was created at the first start and
never stopped, so after the first sound of a boot audiomxd woke 24 times a
second with nothing playing: 21,700–22,500 wakeups and 1.8–2.6 s of CPU per 15
idle minutes on an iPhone 27.0 guest, against under 1,000 wakeups and 0.1 s
with the timer disarmed (see
[`service_trimming.md`](../service_trimming.md#idle-cost-of-vphones-own-components)).

The input side (the macOS plugin's receive path, why the microphone is a
second device named `Digital Mic`, what VirtualAudio needed, and what is
verified so far) is in `virtio_sound_microphone.md`.

`cfw install` and `cfw update-environment` install it at
`/System/Library/Audio/Plug-Ins/HAL/VPhoneVirtIOSound.driver`
(`system-virtiosound-cfw-hal_plugin`).

Optional values in the `com.apple.coreaudio` domain exist for routing work
and are read when audiomxd loads the plugin: `VPhoneVirtIOSoundTransportType`
(four characters, default `usb `), `VPhoneVirtIOSoundDeviceUID` and
`VPhoneVirtIOSoundInputDeviceUID`.

## 2. VirtualAudio never finished initializing (iPad guests)

Restarting `audiomxd` in an iPad guest (ipad-pro-13, iPad17,3 / J820, iPadOS
26.6.2) and reading its log shows the HAL loading `BuiltinAudioPlugin` fine and
then VirtualAudio, the routing layer in
`/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin`, abort:

```
audio_dsp_manager  Found device acousticID = 8018
audio_dsp_manager  Device tuning directory not found: /Library/Audio/Tunings/AID8018
RoutingSettings_J98.cpp:804   Creating subport config for spatial recording
RoutingSettings_J98.cpp:805   PRECONDITION FAILURE (std::logic_error).
VirtualAudio_PlugIn.mm:2135  VA Init Status: 1
-CMVAEndptMgr- vaemGetVirtualAudioDeviceIDs: No Audio Device Available.  This is a serious error.
```

and every later session request logs `VirtualAudio PlugIn is not initialized yet`.
With no VirtualAudio device there is no audio route at all, which is also why
YouTube and bilibili in Safari would not start playing.

### What the routing code expects

The J98 routing settings (`sub_47420c` in the 26.6.2 `VirtualAudio`) build one
microphone sub-port configuration per recording mode the device advertises, and
each builder (`0x4988c0` spatial, `0x498ae0` multicam, `0x498d00` webcam) throws
when its mode is advertised but the configuration was not built:

| Mode | Advertised by |
| --- | --- |
| Spatial (stereo) recording | `MGGetBoolAnswer("DeviceSupportsStereoAudioRecording")` (`0x477698`), which libMobileGestalt answers from the *presence* of `IODeviceTree:/product/audio/stereo-sound-recording` (a copy-property call tested for non-NULL; `0x186ff4ee8` → `0x186fcfb20` in the host's copy) |
| Webcam recording | `AVGestaltGetBoolAnswer(AVGQ3J3FEVOOCNOKKTK3XQPUQ47DYY)` (`0x4776bc`), byte `0x11` of AVFCapture's per-board capability table, set for `J817-J818-J820-J821` |

For these boards (product IDs 195 and 196) the routing code skips its own
input-processing path ("Input processing disabled", `RoutingSettings_J98.cpp:400`)
and builds the configurations from the tuning directory named by the device
tree's acoustic ID (`0x491738` onwards: `AU`, `VAD`, `…_mic_peripheral_sender_all_mics`).
A real J820 has `acoustic-id = 2029`, and the iPad image ships
`/Library/Audio/Tunings/AID2029` (and `AID2028`).

For these boards (product IDs 195 and 196) the routing code skips its own
input-processing path ("Input processing disabled", `RoutingSettings_J98.cpp:400`)
and builds the configurations from the tuning directory named by the device
tree's acoustic ID (`0x491738` onwards: `AU`, `VAD`, `…_mic_peripheral_sender_all_mics`).
A real J820 has `acoustic-id = 2029`, and the iPad image ships
`/Library/Audio/Tunings/AID2029` (and `AID2028`).

### Why the guest had the wrong acoustic ID

`devicetree-cfw-product_audio_node` adds the D47 iPhone's `/product/audio`,
whose `acoustic-id` is 8018. That is right for an iPhone guest — the iPhone image
ships `AID8018` and `D47` tunings — but the iPad identity patches copy `/product`
properties from the iPad's own tree and never touched this child node, so an iPad
guest advertised J820's recording modes over tunings it does not have.

The first attempt here removed `stereo-sound-recording`. That cleared the first
failure, and the webcam builder failed next (`RoutingSettings_J98.cpp:855/856`).
The webcam answer comes from the board name itself, so the flags were never the
fault; the tuning directory was. That attempt is not in the tree.

### The fix

- `devicetree-cfw-ipad_audio`: for an iPad guest's installed tree, `fw patch`
  replaces `/product/audio` with the board tree's node
  (`DeviceTreePatcher.presentBoardAudio`): every property as the board has it,
  placeholders included, except the board's `AAPL,phandle`.
- `fw patch` now reads the board tree through the `FirmwareOriginals` stash, so a
  copy of `DeviceTree.<board>.im4p` stays in the VM folder after the restore tree
  is deleted.
- `preboot-cfw-devicetree_board_audio`: `cfw install` and `cfw update-environment`
  apply the same replacement to the restored Preboot `devicetree.img4`
  (`vphone-cli cfw patch-dt-board-audio <devicetree.img4> <board.im4p>`), taking
  the board tree from `FirmwareOriginals`. An iPhone guest has no board tree
  there and is left alone.
- An iPad VM patched before `fw patch` kept the board tree has no copy in
  `FirmwareOriginals`, and the update used to skip the repair without a word
  (ipad-mini-01: acousticID stayed 8018, `VA Init Status: 1`). Both commands now
  recover it first (`VPhoneBoardDeviceTree` in VPhoneArchiveKit):
  - the firmware is read from the `FirmwareOriginals/<restore tree>` folder name
    (`iPhoneOS_iPad16,1_26.6.2_23G90_Restore`), or from `restore-info.json`
    when no such folder is there; the board is the guest device's
    `deviceClass` (`config.plist` `guestProductType`, iPad16,1 → j410ap);
  - every `*.ipsw` in the shared cache (`~/.vphone/ipsws`, or
    `$VPHONE_ROOT/ipsws`) and in the `ipsws` folder beside the VM's library is
    matched by its BuildManifest, never its file name: same `ProductVersion`
    and `ProductBuildVersion`, the device among `SupportedProductTypes`, and a
    build identity for the board whose `DeviceTree` path is
    `DeviceTree.<board>.im4p`. That one member is read out without unpacking
    the IPSW;
  - it is written to `FirmwareOriginals/<restore tree>/Firmware/all_flash/`,
    mode 0777, so later runs find it there like a tree `fw patch` kept. The
    search and the write run with the invoking user's credentials, through
    the pinned VM folder; the file is the user's, not root's.

  The output says which it did:

  ```
  [*] FirmwareOriginals has no DeviceTree.j410ap.im4p; looking for the iPad16,1 26.6.2 (23G90) IPSW in /Users/<user>/.vphone/ipsws
  [+] Board device tree recovered: Firmware/all_flash/DeviceTree.j410ap.im4p from /Users/<user>/.vphone/ipsws/<file>.ipsw, kept as FirmwareOriginals/iPhoneOS_iPad16,1_26.6.2_23G90_Restore/Firmware/all_flash/DeviceTree.j410ap.im4p
  [*] Board device tree: FirmwareOriginals/iPhoneOS_iPad16,1_26.6.2_23G90_Restore/Firmware/all_flash/DeviceTree.j410ap.im4p
  ```

  When no IPSW matches, the run goes on without the repair and says so in one
  `[!] Board audio repair skipped, so this iPad16,1 guest will have no sound: …`
  line naming the build it looked for. The manual fix is still the fallback:
  put that IPSW in `~/.vphone/ipsws`, or copy its
  `Firmware/all_flash/DeviceTree.<board>.im4p` into
  `FirmwareOriginals/<restore tree>/Firmware/all_flash/` yourself, and run the
  environment update again.
