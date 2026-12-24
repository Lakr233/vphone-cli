[Microphone input through virtio-snd](../virtio_sound_microphone.md)

# Guest plugin and validation

## 5. What the guest plugin does

`VPhoneGuestComponents/VirtIOSound`:

* **Two devices per service**, sharing one user-client connection
  (`VPVirtIOSoundConnection`). The macOS plugin has one device with both
  directions on one connection and a queue per stream; the guest keeps that
  and only splits the HAL device. A second `IOServiceOpen` was not tried.
* **Streams**: `VPVirtIOSoundStream` holds what both directions share (the
  virtio stream's identity and format, the serial queue, SET_PARAMS and
  PREPARE, the property inventory); `VPVirtIOSoundOutputStream` is the
  speaker path as it was; `VPVirtIOSoundInputStream` is new.
* **Input transfers** (`submitReads`): four periods of the input ring are
  with the kernel at a time (selector 9, the slot as the output structure),
  submitted between PREPARE and START as the macOS plugin does, and each
  completion submits the next. A completion counts as one period, as in the
  macOS plugin; a failed one is zeroed first, and is not replaced at once but
  a period later, so a kernel that refuses the selector costs four calls a
  period and no more.
* **The ring** (`VPVirtIOSoundInputRing`, `consumed <= filled <= submitted`)
  and **the reader** (`VPVirtIOSoundInputReader`) are in
  `VPVirtIOSoundRing.[ch]` and tested on the host
  (`make test-virtiosound`). The reader is where the guest departs from the
  macOS plugin, which copies out whatever is there and zero-fills a short
  read: captured frames arrive a period (85 ms) at a time and the HAL reads a
  few milliseconds at a time, so read straight through the ring runs empty
  just before every period lands. Reads are served once two periods are
  buffered, a read that finds too little waits for two again, and more than
  four periods buffered are trimmed back to two, which bounds the delay when
  the host captures faster than the guest's clock reads. The device reports
  the two periods as `inputLatency`.
* **Stop**: the reads still out come back as the host fills them, a period
  apart, and the device is released (STOP, RELEASE) after the last, so the
  host microphone closes about a third of a second after the guest stops
  recording. Releasing first would leave the kernel holding ring slots with
  nothing known about when it returns them; that is the fallback after one
  second, for a host that has stopped filling them, and the stream then
  waits for the slots before it can be set up again. A start that finds the
  stream still draining carries on with the device as it is.
* **A full ring** (the HAL not reading) leaves fewer than four reads out, and
  no completion would bring the count back; the stream looks again a period
  later.
* **Stream formats**: a format set that `ASDStream` refuses becomes the
  device's rate change when the device supports the rate (§4), on both
  kinds of stream.
* **Device**: `canBeDefaultInputDevice`, `inputSafetyOffset` 100, the wire
  rate and the speaker's 44100 twin (captured frames are converted as they
  are read; "Reading at 44100" below),
  `willDoReadInputBlock` answering for the device's own direction, and the
  macOS plugin's input control set: data source `'imic'` "Microphone", mute
  and volume in the input scope, built the way the speaker's are.

### Reading at 44100

The speaker's device answers 44100 beside the wire's 48000, and a session
that plays and records sets the rate it wants on both streams of its
aggregate. With the microphone answering 48000 only, a session that asked for
44100 did not fail; it was given 48000. Measured on `avtest-ipad`
(iPad16,1 / 26.6.2) with a test app (`playAndRecord`, preferred rate 44100,
an `AVAudioEngine` playing a 440 Hz tone and tapping its input):

```
VirtualAudio_Device.cpp:3135  Client request to set nominal sample rate to 44100.000000 on VAD: '[vdef]'.
HALS_AHPPlugIn.cpp:126        HALS_AHPPlugIn::ObjectSetPropertyData: got an error from the plug-in routine …, Error: 560226676
-CMVAEndptMgr- vaemSetSampleRateForDevice: FAILED to set default sample rate. Giving up.
-CMSessionMgr- cmsSetDeviceSampleRateAndBufferSize: Unable to set sample rate. But let's keep going without exiting this routine.
```

The app then ran at 48000 and captured 47,600 frames a second. A device with
a codec honours 44100, and an app that builds its formats on the rate it
asked for does not expect otherwise, so the microphone now answers it too.

The virtio stream stays at the wire rate, as the speaker's does. The input
stream carries a 44100 physical format beside its own, the device lists both
rates, and when the device runs at the other one the read block converts:
`VPVirtIOSoundConverter` (`VPVirtIOSoundConverter.[ch]`, tested on the host)
is asked how many wire frames the read takes, those come from the reader as
before, and each frame handed to the HAL is the straight line between the two
wire frames around it. The phase is kept in whole units of 1/44100 of a wire
frame, so the count is exact and the ratio does not drift. It is the
speaker path's conversion turned around, and it filters nothing first: what
lies between 22,050 and 24,000 Hz folds back, which a microphone has next to
none of. Only 32-bit float with one or two channels is converted, which is
what the host sends; any other format keeps the wire rate alone.

The same app after the change, both rates in one launch:

| Asked | Session | App captured | Plugin, microphone | Plugin, speaker |
| --- | --- | --- | --- | --- |
| 48000 | 48000 | 571,200 frames in 12 s | `141 reads, in 577536 frames (47937/s), out 568960 frames, 8960 silent, 0 bytes skipped` | `142 writes, 0 starved, … (47971/s, hal 48000)` |
| 44100 | 44100 | 524,790 frames in 12 s; 44,100 a second after the first | `device rate 48000 -> 44100`, `141 reads, in 577536 frames (47862/s), out 568425 frames, 10031 silent, 0 bytes skipped` | `142 writes, 0 starved, … (44046/s, hal 44100)` |

`out` on the microphone line counts wire frames whatever rate the HAL reads
at. The pitch says the conversion runs the right way: with the guest's tone
coming out of the Mac's speakers into its microphone, the capture's power at
440 Hz was 44–45 dB at both rates, against 9–18 dB at 404 Hz and 479 Hz,
where a rate taken the wrong way round would have put it.

Listened to (2026-10-04): 25 s recorded at 44100 on `avtest-ipad` through
the Mac's AirPods Pro microphone, with a build from before the 120 Hz low
cut, sounds normal: no clicks, no metallic edge, no change of speed. Its
level is -22 dB mean, -4 dB peak, and above 17 kHz it is at -74 dB, so the
unfiltered straight-line conversion left no fold-back worth hearing.

## 6. Reveal and validation

Measured on `mictest-ipad` (iPad16,1, iPadOS 26.6.2), recording in Voice
Memos:

1. Plugin: `vpquery.log` after `=== plugin load ===` lists both streams'
   `PCM_INFO`, `stream 0: input, 48000 Hz, 2 channels, 32-bit float, period
   32768 bytes, lead 2 period(s)`, `device Digital Mic: 48000 Hz nominal …`,
   `microphone controls added: dsrc 'imic', mute, volume`, `published 2
   virtio sound device(s)`.
2. HAL: `HALS_Device::Activate: activating device 37: Digital Mic`, and the
   input-scope queries arrive (`'stm#'`, `'saft'`, `'ltnc'`, `'dflt'` on
   `'inpt'`).
3. VirtualAudio: `VA Init Status: 0`, `Adding port [ type: pmbi; uid:
   Built-In Microphone; … rout: 1 ]`, no `No match found for internal
   sub-port ID`.
4. Route: `cfw update-environment` logs `SP-gate playbackAndRecord handler
   0xe92c0 … 0xec370; log block 0xea588; gate 0xea274`; Record then leaves no
   `HAL Speaker Protection is missing` and no `Route change failed`, and
   `vpquery.log` reads `stream 1: format set to 48000 Hz through the device`.
5. The kernel serves selector 9: `stream 0: first read back: result 0x0,
   argument 0x0`. The completion carries no byte count, which is why the
   macOS plugin counts a period.
6. Sound arrives. A 41.7 s recording, decoded on the host: a noise floor
   near -47 dBFS and events up to -16 dBFS RMS, 0.19 s of zeros at its start
   (the lead). Its stop lines:

   ```
   stream 1: 41.88 s, 492 writes, 0 starved, 0 bytes dropped, in 2009280 frames (47980/s, hal 48000), out 2009280 frames (47980/s)
   stream 0: 41.88 s, 490 reads, in 2007040 frames (47926/s), out 2000320 frames (47765/s), 8960 silent, 0 bytes skipped
   ```

   `silent` is the lead (8192 frames) and the reads before the first
   period; nothing after.
7. A second recording, minutes later (the device set up again): `8.42 s, 98
   reads, in … (47665/s) … 8960 silent`.
8. A recording started 0.34 s after the last stopped, while its reads were
   still out: `6.22 s, 73 reads, in 299008 frames (48072/s) … 6720 silent`,
   and no `reads still out, releasing` line. audiomxd left no crash report.
9. Speaker unchanged: Safari playing for 47.47 s leaves `557 writes, 0
   starved, 0 bytes dropped, in … (44096/s, hal 44100)`. The same test while
   another VM on the host was using seven cores read `25 starved`; a busy
   host shows up there, on either side of this change.

The first recording after the VM starts is different, both times it was
measured. Its first run ended after 2.9 s (Voice Memos reconfigures once)
with the first read back 1.9 s and 2.8 s after the start, `16 reads, in
65536 frames (22427/s)` and `4 reads`, and on the speaker `394240` and
`752640 bytes dropped`: the host held both directions while it opened the
microphone. Later starts have no such pause.

Not done:

* Whether the Mac showed its microphone prompt for VPhone, with the usage
  description, was not observed (the recording had sound, so access was
  granted one way or the other).
* An iPhone guest (`mictest-iphone`, iPhone99,11 / iOS 27.0) gets as far as
  the route and no further. Both devices are published, `cfw install` opens
  the gate there (`0x10e468` → `0x10e6f0`), and Voice Memos' Record builds
  its route: `RoutingHandler_Record_N51.cpp:125 Activating route: [ …
  Category: 'cpar'; Mode: 'spcp' … Device Type: vdfi; { source: 'pmbi';
  iPhone Microphone; Built-In Microphone … } ]`, aggregate `VAD [vdfi]
  AggDev` on `Digital Mic`, DSP chain `flexible_video_recording`. No I/O
  starts, because the app gives up first. On iOS 27 Voice Memos records
  through an `AVCaptureSession`, and cameracaptured has no capture source to
  give it:

  ```
  cameracaptured: BWFigCaptureDeviceVendor _createDevice:…: Cannot create device without create function!
  cameracaptured: FigCaptureSourceBackingsProvider …: Error -12786 while creating FigCaptureDevice. Wiping com.apple.cameracapture.volatile …
  cameracaptured: cs_getBackingsForBuiltInCameras: 0 total in-memory backings
  VoiceMemos: -[VMAudioService _onQueueStartNewRecordingWithRecorder:uuid:completion:]_block_invoke -- Recording failed -- error: Error Domain=VoiceMemos.CaptureSessionRecorder.CaptureSessionRecorderError Code=1
  ```

  That is the capture stack's device discovery on a VM, not the sound
  plugin. No sound has been recorded on an iPhone guest: nothing run there
  records without `AVCaptureSession`. The cause and the cameracaptured hook
  that publishes the microphone anyway are in
  `ios27_capture_microphone_source.md`.

## 8. Open

* Whether the kernel returns reads still out at RELEASE is not known. The
  plugin does not depend on it in the normal stop; the one-second fallback
  does, and was not reached.
* `ssrc` on the input device (§4) is refused. Nothing depended on it.
* The 1.9 s pause at the first capture (§6) is the host's. If it matters,
  the lead queued on the speaker side is what would cover it.
* Only the built-in microphone port is published. Speech detection (`vspd`)
  builds its aggregate on it at launch and does not start I/O; if something
  in the guest starts listening on its own, the host microphone opens with
  it, which the Mac's microphone indicator shows. Dictation asks for consent
  first and was not enabled here.
