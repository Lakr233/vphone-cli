[Guest audio through virtio-snd](../virtio_sound.md)

# 6. Playing past the first stop, at the right rate, without gaps (2026-10-03, night)

Three faults in the plugin itself survived everything above. Each was found on
a new iPad16,1 / 26.6.2 guest (`audiotest-ipad`) with counters the plugin now
writes to `/var/mobile/vpquery.log` each time the stream stops:

```
stream 1: 9.08 s, 108 writes, 0 starved, 0 bytes dropped, in 400384 frames (44079/s, hal 44100), out 435792 frames (47977/s); start 2.54, lead 1.46, in flight 2.00-3.00 periods; host 48000.2/s (+5 ppm), returns <= 86 ms apart
```

`writes` are periods handed to the kernel, `starved` the ones that found the
device with nothing left in flight (a gap on the host), `in` what the HAL
handed the mix block and `out` what went to the ring. After the semicolon:
`start` is what the device still held, in periods, when this run began (0 for
a fresh start), `lead` the silence queued ahead of its first write, `in
flight` the range seen at each submission, `host` the rate the device
returned bytes at once the run was five seconds old, with its distance from
the wire rate, and the longest gap between two returns. A stream that keeps
running writes a shorter line every minute. The counters start again at every
start.

## Every start after the first failed

Symptom: the first playback after audiomxd launches works; after any stop —
the screen turning off, the next ringtone, pausing in Safari — every start
ends five seconds later in

```
HALS_IOContext_Legacy_Impl::IsTimeRunning_Helper: Device PuffinOutput is not running.
HALS_IOContext_Legacy_Impl::IOWorkLoop: could not establish a timeline after waiting 5000000 microseconds
```

and the plugin's `getZeroTimestampBlock` is never called during those five
seconds. AudioServerDriver does that itself (guest framework, image base
`0x249eae000`; offsets in the image):

* `-[ASDAudioDevice performStartIO]` (`0x5b2c`) copies each I/O block from its
  property — whose getter (`0x5fd4` for `getZeroTimestampBlock`) returns the
  very ivar being assigned — into that ivar and its unretained twin, starts
  the streams, sets `_running` and posts `'goin'`.
* `-[ASDAudioDevice performStopIO]` (`0x7ae8`) stops the streams, clears
  `_running`, then **releases every one of those blocks and stores nil in both
  ivars** (`0x7bc4`…`0x7d40`), and posts `'goin'`.
* `-[ASDStream stopStream]` (`0x7fb8`) does the same to the stream's blocks,
  `writeMixBlock` among them.

So a block set once at init survives exactly one start. The plugin now sets
them before every start: `installIOBlocks` at the top of the device's
`performStartIO`, `installMixBlock` before `[super startStream]`.

This is also what the "frozen seed" reading in
`virtualaudio_speaker_route_throws.md` had actually seen. The boot chime was
the first start and played; the ringtone after it was the second and timed
out. Moving the seed with every period did not fix that — a later run happened
to make its first start the tested one.

## The timestamp period must not change with the rate

Symptom, once starts worked: choppy playback, the HAL handing over about
45,700–46,000 frames a second on a 44100 device, and four times a second

```
HALS_IORawClock::Update: Re-anchoring IO timeline. Sample time is not consecutive,
HostTime is increasing, Ring buffer size: 12480.
```

12480 is the period the device published at init (48000 × 0.26 s). The rate
change to 44100 (`set nsrt`, answered by the device itself, see item 6
of the validation list below) had also moved `timestampPeriod` to 11466, but nothing makes the HAL
read that property again, so it kept checking that every zero timestamp
advanced by 12480 frames, found 11466, and re-anchored. The clock now keeps
the period's frame count for the life of the device and changes only how long
a period lasts (`VPClockSetRate`): 12480 frames take 0.26 s at 48000 and
0.283 s at 44100. Measured after: 44,086–44,094 frames/s in, zero re-anchors.

The seed follows the same rule the HAL states in that log family: it names the
timeline and moves only at an anchor (`performStartIO`, a rate change). Moved
with every period it produced `Re-anchoring IO timeline. Zero timestamp seed
changed` every 0.26 s.

## Nothing was queued ahead of the host

The virtio device plays what it is handed as it arrives, and the mix arrives
in real time: a period (4096 frames, 85 ms) is submitted when it fills, by a
timer that runs every 42 ms. With nothing queued ahead, any period later than
the one before it finished is a gap. Measured with the clock already fixed:
89 of 513 writes starved in one 44 s tone, 138 of 203 in the next.

The stream now queues `VPhoneVirtIOSoundLeadPeriods` periods of silence
(default 2, 171 ms) ahead of each run, and the device reports the lead plus
one period as `outputLatency` so video is presented against when the sound is
heard (at least that much; it now follows what the host keeps, see "Picture
against sound" below). Measured: 0 of 499 and 0 of 237 writes starved.

**Restarts lost the lead.** A tone switch restarts the stream while the device
is still draining the last one. Queued at `startStream`, the lead was rounded
down to whole periods in flight, counted a nearly played buffer as whole, and
the host went on playing until the HAL's first cycle: such restarts starved
25–28 of about 60 writes, and one slow fresh start 18 of 144. The I/O thread
now queues the lead itself, before its first write of a run
(`VPMixQueueLead`): it tops what is queued up to the lead, counting what the
draining run still holds except the oldest period in flight. `startStream`
only leaves the request, so the ring's `written` keeps the single writer its
contract names. Measured after, on `audiotest-ipad`: 21 restarts while
draining and 7 fresh starts, none starved; on the final build the same on an
iPhone guest and on an upgraded guest. A restart queues at most one period
(85 ms) more than a fresh start, and that does not build up.

**Drift needs nothing.** The guest's clock and the host's audio clock are
different clocks, so the cushion could in principle erode or grow over a long
stream. Measured over a 13 minute Safari stream: the host returned 48000.0 to
48000.1 frames a second, 1–2 ppm, about 0.08 periods an hour. (Short runs
print tens to a few hundred ppm; that is the five-second window, not the
clocks.) Not measured: other host output devices — USB, Bluetooth — whose
clocks are their own. Two things in those runs that drift does not explain,
seen once each and not reproduced: a 13 minute run on an earlier build that
sat one period low and starved about 5%, and a single 205 ms stall on the
host. The first return after a start comes 2–80 ms after the write, so the
host keeps a small buffer of its own, and a `starved` write is not always an
audible gap.

**Picture against sound.** The lead is reported to the HAL as latency so that
a player holds its picture back by as much. Measured 2026-10-04 on
`avtest-ipad` (iPad16,1 / 26.6.2): a clip with a white flash and a 1 kHz beep
every two seconds, played in the guest's Safari, with the VM's window and the
Mac's mixed audio captured on one clock (ScreenCaptureKit, the window at 120
frames a second). The time from each flash to its beep:

| Player | Beep after flash | Pairs |
| --- | --- | --- |
| Safari in the guest, first run | -9.3 ms (sd 6.8) | 22 |
| Safari in the guest, second run | -8.0 ms (sd 7.9) | 20 |
| AVPlayer in a window on the Mac itself | -14.5 ms (sd 5.6) | 12 |

The guest is within a frame of a player native to the Mac, so the reported
latency is what the queue adds. The capture is taken at the Mac's compositor
and mixer; the display and the output device after them are the same for
both players and are not in the numbers.

**Bluetooth output.** The same measurement with the Mac playing through
AirPods Pro (48 kHz output), 2026-10-04:

| Player | Beep after flash | Notes |
| --- | --- | --- |
| AVPlayer in a window on the Mac itself | -140 ms | AVFoundation sends the sound early by the output's latency |
| Safari in the guest | +365 to +372 ms (sd 6) | `in flight` 3-5 periods, up to 8; 0 starved; host +18 ppm |

At the mixer the guest's sound was 370 ms late where the native player's was
140 ms early, so at the ear about half a second late. Two things the
reported latency left out: Virtualization's host sink keeps more in flight
for a Bluetooth output (3-5 periods against 1-2 on the built-in speakers,
each 85 ms more than the lead assumed), and the output's own latency after
the mixer, which a native player compensates and the guest never heard of.

The speaker's output latency now follows both
(`VPhoneGuestComponents/VirtIOSound/VPVirtIOSoundLatency.h`):

- *Queued ahead of the host.* The output stream takes the most in flight
  any write found per five-second window, once a run has been going five
  seconds, plus the period being filled; never less than the lead plus one
  period. It moves up after two windows in a row that ask for more (to the
  lesser of them, so one burst does not count) and down after twelve, a
  minute, that ask for less.
- *The Mac's output.* `vphone-vm` reads the default output device from
  CoreAudio, the device Virtualization's `VZHostAudioOutputStreamSink` plays
  to ("the same device that AudioQueueNewOutput uses", its header): device
  latency + its output stream's latency, at its nominal rate
  (`VPhoneHostAudioLatencySync`), the sum the headers give for the time
  after the HAL's output time. The native player's 14.5 ms on the built-in
  speakers is that part (15.6 ms there). The safety offset and IO buffer,
  mixed ahead of the output time, are left out: at the mixer the guest's
  sound was already 8 ms ahead on the built-in speakers, so what lies before
  the mixer is covered by the in-flight part. Built-in speakers of a MacBook
  Pro: 60 + 690 frames, 15.6 ms. It sends the figure after every connect and whenever the
  default output device or its latency, safety offset, buffer size, rate or
  streams change, with `audio.host_latency` (`Research/vphoned_http_api.md`);
  vphoned stores it as `VPhoneVirtIOSoundHostLatency` in
  `com.apple.coreaudio` for user mobile and posts
  `com.vphone.audio.host-latency`. The plugin reads the key at load, on that
  notification and at each start of the speaker's I/O.

The device's `outputLatency` is the sum, in frames of its nominal rate. A
change goes through `requestConfigurationChange:`: AudioServerPlugIn.h
requires RequestDeviceConfigurationChange for a change of presentation
latency, and the host performs it with I/O stopped and restarts I/O after,
so a player hears a short break when it moves. ASD's `setOutputLatency:`
(disassembled, guest AudioServerDriver) stores the value and calls
`changedProperty:forObject:` with 'ltnc'/'outp', which the plugin turns into
the host's PropertiesChanged. Not yet confirmed on a guest: that the HAL in
audiomxd performs the change, and that a player already playing picks the
new latency up rather than only the next one.

What to expect, from the measurements above: on the built-in speakers the
queued part stays at 3 periods and the host adds 15.6 ms, so the guest's
sound moves from 8 ms to about 24 ms ahead of its picture at the mixer
(native: 14.5 ms). On AirPods the queued part should settle at 6 periods
(512 ms) and the host add about 150 ms, about 400 ms more than before,
which would leave the guest roughly 100 ms late at the ear unless
Virtualization's sink buffers less than the half second measured. The
plugin logs each step to `vpquery.log`: `speaker latency … frames at …
Hz` at load, `stream 0: queued ahead of the host 3 -> N periods`, `host
latency notification: … ms stored`, `speaker latency A -> B frames …
requesting a configuration change`, then `speaker latency B frames
applied` once the host performed it.

## Nothing left to set by hand

Both settings §4 and §5 asked for are now what the plugin does unasked, on an
iPad or an iPhone guest (`hw.machine` starting "iPad" or "iPhone"; any other
guest gets neither, so it has the whole speaker route or none of it):

* the device UID is `PuffinOutput` unless `VPhoneVirtIOSoundDeviceUID` names
  another. Elsewhere the default stays `VPhoneVirtIOSound:0`, which
  VirtualAudio leaves unclaimed;
* `ProductIDOverride` in the `com.apple.audio.virtualaudio` domain is 8010,
  from two places. The plugin sets it from `halInitializeWithPluginHost:` on
  every launch that does not find 8010 there. The plugin loads before
  VirtualAudio reads its defaults, and both are in audiomxd, so the
  in-process value is the one it reads; audiomxd's sandbox keeps the write
  off disk, which is why it is repeated every launch. Each launch logs one
  line after `=== plugin load ===` saying what was done and whether
  VirtualAudio was already mapped: `ProductIDOverride on 'iPhone99,11':
  unset, set to 8010 for this launch; VirtualAudio not loaded yet`. Nothing
  guarantees that order, so vphoned stores the same value when it starts
  (`VPhoneDaemon/Daemon/GuestVirtualAudioProduct.swift`, only on a guest that
  has the plugin): a stored value needs no order, and every later launch of
  audiomxd finds it. 8010 rather than §4's 198 because 198's category map
  has no ringtone-preview entry (`virtualaudio_speaker_route_throws.md`,
  layer 1).
* A value already stored gives way to both, so a guest that kept the 198 of
  §4 needs nothing deleted. `VPhoneVirtIOSoundProductID` in the plugin's
  settings (`com.apple.coreaudio`) names another ID for the plugin and
  vphoned alike; 0 there leaves VirtualAudio's key alone.

Measured on a new iPad16,1 / 26.6.2 guest (`avtest-ipad`, 2026-10-04):

| State | `vpquery.log` | audiomxd | `settings.get` |
| --- | --- | --- | --- |
| first boot, nothing set | `stored 8010, nothing to do; VirtualAudio not loaded yet` (vphoned was ahead of audiomxd) | — | 8010 |
| 198 stored by `settings.set`, audiomxd restarted | `stored 198, set to 8010 for this launch; VirtualAudio not loaded yet` | `Defaults key ProductIDOverride was defined to 8010`, `VA Init Status: 0` | 198 |
| the same guest restarted | `stored 8010, nothing to do; VirtualAudio not loaded yet` | — | 8010 |

What is left of the order: the first launch of audiomxd on a guest where
vphoned has not stored the value yet, which is the plugin's in-process set
alone, as before.

Verified on an iPad16,1 / 26.6.2 guest with all the keys deleted and rebooted:
VirtualAudio initializes, the boot chime and a ringtone preview start I/O on
`PuffinOutput (VAD [vdef] AggDev N)`, no `not initialized yet`.

## iPhone guests (2026-10-04)

An iPhone guest had been left out on the assumption that no ProductID
initializes there. Measured on a new iPhone99,11 / iOS 27.0 guest
(`audiotest-iphone`, cloudOS 26.4):

| State | VirtualAudio | Safari (mp3, 91 s) | Ringtone preview |
| --- | --- | --- | --- |
| nothing set | `ProductID to int is: 195`, `RoutingSettings_N71.cpp:1167 PRECONDITION FAILURE`, `VA Init Status: 1` | silent (`not initialized yet`) | silent |
| `ProductIDOverride` 8018, 8010 or 198 | `VA Init Status: 0`, `pspk` port on `PuffinOutput` | plays: 1067 writes, 0 starved, 44099 frames/s in (8018) | — |
| 8018, haptics node removed | as above | plays | silent: `The routing mutex was left held after handling a route change`, mediaplaybackd `No audio output is available` |
| 8010, haptics node removed | as above | plays | plays: 14.03 s, 165 writes, 0 starved |

audiomxd did not crash in any of them, including with `PuffinOutput` and no
override. 8018 is the acoustic ID of the D47 audio node the guest's tree
carries, and it fails a tone the way 198 does on an iPad, so both families
use 8010. The four VirtualAudio binary patches found their sites in the
iOS 27 binary (5 walker sites, the others one each) and the plugin's load
order held there too (`VirtualAudio not loaded yet`).

A long continuous stream for measurements, without a person: `apps.open_url`
with `https://www.soundhelix.com/examples/mp3/SoundHelix-Song-1.mp3`; Safari
plays it on load, and `ui.tap_element {"text":"Pause"}` stops it.

## The clock under a rate change

A rate change is answered by the device's own `setProperty` and can arrive
while I/O runs. The clock (`VPVirtIOSoundClock.c`) stores no period count —
it is the whole periods since the anchor at the reader's `now` — and
publishes each anchor as one snapshot versioned by the seed, so the I/O
thread never combines an old count with a new anchor. `make -C
VPhoneGuestComponents test-virtiosound` runs a writer re-anchoring against a
reader.
