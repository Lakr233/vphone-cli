[DeviceHub screen viewing](../devicehub_screen_viewing.md)

# Stalls, encoding and measuring

## Known issue: stalls and growing latency under load

Not fixed. What a user sees and what helps:

- With several VMs streaming, or while the Mac restores or downloads, the
  DeviceHub view can freeze for 1–3 s, or its delay can climb in steps to a
  couple of seconds and stay there.
- A new stream clears the accumulated delay; this was verified by restarting
  the guest's `avconferenced`. Whether reopening the device in DeviceHub alone
  starts a new stream was not checked.
- In testing, one VM streaming on an otherwise quiet Mac showed no growing
  delay; two encode stalls of up to 1.4 s still occurred in two hours.
- The VM's own window is unaffected, so it remains the reference for timing.

The guest's HEVC encode is paravirtualized to the Mac and shared by every VM
([Encoding happens on the Mac](#encoding-happens-on-the-mac)), which fits the
dependence on load, but no profile of a stall has been caught yet. The
sections below are the evidence so far.

### Latency grows over a long session

Measured on the 26.6.2 iPad from a guest screen change (an `apps.launch` RPC)
to the first changed DeviceHub frame; the VM's own window takes about 0.4 s
for the same change:

| Stream age | DeviceHub |
| --- | --- |
| new | 0.48 s |
| about 12 min | 0.55–0.59 s, rising in steps |
| about 50 min | 2.6 s |

Recreating the stream (killing the guest's `avconferenced`) resets it.

Ruled out:

- **Mac receiver.** For the whole session the video jitter queue stays at
  100 ms (briefly up to 500 ms), one frame is pending, and the playback offset
  is constant. The image queue displays about 25 ms after enqueue. DeviceHub
  and `avconferenced` use a few percent CPU.
- **Guest encoder and transport.** HEVC encoding takes about 5 ms a frame,
  RTT is 2 ms, the one-way delay estimate 9 ms, with no loss.
- **The audio stream.** The audio path is unhealthy (erasures, late packets,
  an audio jitter queue that reached 11.76 s before it was discarded), but a
  video-only stream (features `0x84`) grew at the same rate.
- **Clock drift.** The guest's monotonic clock runs within 3 ppm of the host's.

So the frames already carry late timestamps when they reach the Mac. The
likely place is the guest's mirroring into the capture display, ahead of the
encoder (backboardd to `FigVirtualDisplayProcessor`). Confirming it needs
per-frame timing inside the guest; the logs are too coarse.

### Stalls after a cold start

Separately, on the 27.0.1 iPhone, DeviceHub sometimes stuttered for a few
seconds right after a cold start while the VZ window stayed fluid. In the one
confirmed case the Mac's HEVC decoder received nothing for about five seconds
while the receiver still counted packets. DeviceHub then sent a FIR with
reason `No video displayed timeout fail safe` and recovered. In another cold
start, while the guest was still booting, the guest's encoder and
`FigVirtualDisplayProcessor` reports stopped for about 17 seconds while
transport health messages continued. On recovery, 22 `VTP_Send` calls failed
with `ENOBUFS` and one encode took 125 ms, which looks like a consequence of
the burst rather than its cause. Nine other cold starts were healthy (newest
presentation under 25 ms old), and a run under the same test load as the
failure peaked at 240 ms. This also points at the guest's capture or encode
path.

`alarmsSentForDecodeButNotDisplayedCount=16` stays at its threshold even
after presentation recovers, so that warning is no failure detector.

### Encoding happens on the Mac

A targeted spindump of the guest's `avconferenced` shows the queues
`com.apple.videotoolbox.paravirtualization.guest` and
`…paravirtualization.host-to-guest`: the guest's VideoToolbox HEVC encoder is
paravirtualized, and the conversion ahead of it goes through
`AppleM2ScalerParavirtDriver` and IOSurface kernel calls. Encoding a frame is a
round trip to the Mac's VideoToolbox and scaler, which every running VM
shares.

That fits the worst events seen on 2026-10-07: two VMs streaming at once
(26.6.2 iPad and 27.0.1 iPhone) logged `Delay Warning: Encoding time=…` at the
same second, up to about 1.2 s a frame against about 5 ms normally, and both
DeviceHub views fell 1.9–2.7 s behind, then recovered within about ten
seconds. The VZ windows stayed fluid throughout, so only the encode path
stalled, not the guests.

What triggers it is not established:

- Two such events fell in minutes where the Mac had 40–100 MB free and was
  compressing and paging in tens of thousands of pages a second. A later VM
  restore that paged just as hard did not reproduce a stall (encodes peaked at
  229 ms, DeviceHub stayed at 10–120 ms), so memory pressure alone is not it.
- Both events also coincided with starting screen-capture measurement
  processes. A burst of captures later, including one that hung, did not
  reproduce it either.

The slow growth in a single long session (above) is a different shape: no
encode warnings, just a lag that ratchets up. A 26.6.2 iPad stream that had
run for about an hour was measured at 2.1 s on 2026-10-07 as well.

### A single stream on a quiet Mac does not ratchet

On 2026-10-07 the 26.6.2 iPad streamed alone for about two hours, with the
other test VMs stopped and about 20 GB free, the frame-code probe running and
the guest's `avconferenced` log captured throughout:

| Condition | Duration | Result |
| --- | --- | --- |
| Probe animating, sampled every 5 s | 30 min | 0–70 ms, five-minute means −1 to 13 ms |
| Home screen idle 60 s, then the probe | 5 rounds | normal on every return |
| Screen off and locked 90 s, then unlock | 3 rounds | normal on every return |
| Home / app switch every ~40 s, spindump running | 14 min | no encode warning |
| Same, no capture vs. capturing the VZ window every 2 s | 6 phases of 6–8 min | 1 phase with 6 warnings (max 584 ms), the repeat 0 |

So neither idling, screen lock, UI transitions nor screen capture produce the
ratchet or the long encode stalls on their own. Both were only seen while
several VMs streamed or the Mac was busy restoring and downloading, which fits
the encode path being a shared paravirtual resource. Two stalls did occur in
this session (12:13 and 12:15 local, up to 1.4 s a frame) without such load;
none of the 29 spindumps taken around Home presses caught one.

During stalls `VCScreenCapture` logs `Frame PresentationTime … going backwards
… Dropping frame`. MediaToolbox's `FigVirtualDisplayProcessor` stamps a
submitted frame with the compositor's timestamp and, after `max(2 frame
intervals, 50 ms)` without one, re-encodes the last frame on its own timer;
when the two interleave a real frame can land 1–28 ms behind an idle one and
is dropped. The offsets do not accumulate, so this costs single frames, not
seconds.

## Encoding only when the screen draws

An open DeviceHub viewer cost the host about a core while the guest sat on
its Home Screen (iPhone19,4, iOS 27.1 24A94425, macOS 27.0.1 on an M5 Pro):
the VM process at 91%, against 14% with DeviceHub closed. The guest itself
used about a third of a core (`avconferenced` 17%).

The encoder runs on the host. `avconferenced` calls VideoProcessing's
`VCPCompressionSessionCreate` directly (AVConference `EncCreateHandle`), and
that real-time encoder wraps
`paravirtualized:com.apple.videotoolbox.videoencoder.ave.hevc`, the host's AVE
hardware. The real-time encoder runs AVE in user-DPB mode
(`VCPCompressionAllocateDPB`, `kVTEncodeFrameOptionKey_DPB_ReferenceFrames_*`),
so each encoded frame carries nested reference-frame dictionaries. A host
`sample` of the VM process showed, per stream, an `AVE_UCRecv` thread at
about 36% in `VTParavirtualizationHostEncoderSessionEmitEncodedFrame →
VTParavirtualizationCreateSerializedAtomDataBlockBufferForSampleBuffer →
CFPropertyListCreateData` and about 22% more in a synchronous wait for the
guest's reply, plus the `AppleM2ScalerDevice` queue at about 39%. No guest
setting leaves user-DPB mode: it is how the real-time encoder controls its
rate. The Mac decodes with `VCPDec`, about 1.2 ms a frame.

The cost scales with the frame rate, and the rate did not follow the screen.
The Mac's `avconferenced` logs each stream's input rate
(`[VCPDecStatsMonitor] … Input_fps=`): the idle Home Screen streamed about
42 fps on each of the Duo's two displays. The capture is FigVirtualDisplay's
writeback clone of each lit display in backboardd
(`IOMFBDisplay::clone_update`); after the screen draws it keeps writing frames
back at the capture rate for about a second, and a still screen sends nothing
(Settings left alone dropped to 0 fps, with or without the change below). The
live Clock icon on the Home Screen draws about ten times a second
(`CARenderServerGetFrameCounterByIndex(0, 0)`, the main display), so that
second never ends.

`libdevicehubfix` (`VPScreenCaptureIdle.c`) replaces
`-[VCScreenCaptureFigCaptureController
screenCaptureController:didReceiveSampleBuffer:transformFlags:]` in
`avconferenced`: a frame passes when the main display's frame counter moved
since the stream's last frame, and otherwise once every 250 ms. A frame that
carries a change can arrive after the counter moved; the 250 ms frame bounds
that delay and lets the encoder refine a still image. On the Duo the main
display is the panel the inner display is shown on, so one counter covers both
streams.

| sbdisplay-duo, DeviceHub open | before | after |
|---|---|---|
| idle Home Screen, input rate per display | 41–45 fps | 10 fps |
| idle Home Screen, host VM process | 91% | 46–50% |
| idle Home Screen, guest `avconferenced` | 17% | 7% |
| scrolling Settings, input rate per display | 58–60 fps | 54–60 fps |
| Settings left alone | 0 fps after ~1 s | 4 fps for ~1 s, then 0 |

A first version also passed eight frames after each change; with the Clock
icon changing every 100 ms that never ran out (30 fps with two frames).

## Other open items

- iPadOS 27 refuses pairing (see Validation), so DeviceHub is untested there.
- Touch input sent from DeviceHub has no automated check.
- The `0x14` port offset in the conditional dispatch is fixed, not derived;
  check it on the next 27.x build.
- The band-read barrier was tested on the 27.0.1 iPhone only. It depends on
  two private `VCPSideCarMetal` method names; if they change, the library logs
  that they were not found and banded streams can deadlock again.
- The idle-frame filter depends on the private
  `VCScreenCaptureFigCaptureController` callback and
  `CARenderServerGetFrameCounterByIndex`; if either is missing, the library
  logs it and every captured frame is encoded, as before.

## Measuring

- **Open a guest in DeviceHub without clicking:** `open
  "devices://device/open?id=<CoreDevice identifier>"`, using `identifier` from
  `xcrun devicectl list devices --json-output -` (not the UDID). It opens or
  raises a viewer window and starts the stream.
- **DeviceHub's windows are not in the accessibility tree.** Capture them
  with `screencapture -x -o -l <CGWindowID>`, the ID from
  `CGWindowListCopyWindowInfo` filtered by DeviceHub's pid.
- **Latency:** run a guest app that draws the guest's clock every frame as a
  machine-readable pattern (a green frame around a 4×8 grid: 24 bits of
  epoch ms / 10 and an 8-bit checksum), capture the VZ window and the
  DeviceHub window at the same moment, decode both, and subtract. That gives
  DeviceHub's delay over the VZ window to about ±30 ms, every few seconds,
  without touching the guest. Without such an app, change the guest screen
  through vphoned and capture until the frame differs, with the VM window as
  the baseline.
- **Capturing windows:** ScreenCaptureKit (`SCScreenshotManager` with
  `desktopIndependentWindow`) captures covered windows correctly, but two
  capturing processes at once hang each other; sample several window pairs
  from one process. `CGWindowListCreateImage` (looked up at run time) returned
  a frame minutes old for DeviceHub's main window, and `screencapture -l` is
  live but its timing varies by hundreds of milliseconds. DeviceHub has one
  viewer window: opening a second device with `devices://` reuses it.
- **Host logs:** `/usr/bin/log show` (zsh shadows `log`). In DeviceHub,
  `MediaStreamGetSupportInfo` and `MediaStreamStart` replies. In the Mac's
  `avconferenced`, `Health: VideoReceiver` (`videoJitterQueueSize`),
  `Health: VCVideoPlayer` (presentation times) and `VCPDec` (decoder input).
  Player addresses are reused across streams, so start a stream's series at
  its `displayLinkTickCount=0` line rather than matching the pointer.
- **Host IOSurface synchronization:** `sudo ktrace dump -b 1024 -T 210s -f
  C0x85 <file>` while streaming, then `ktrace trace -R <file> -N --ndjson`. In
  class `0x8521`, `0x85210000` registers an access, `0x85210004` waits,
  `0x85210008` is granted and `0x8521000c` releases; `arg1` is 1 for the
  scaler and other non-GPU access in the VM process and 2 for the GPU, `arg2`
  the surface ID, `arg3` 1 for a read and 2 for a write. `0x8521001c` is the
  scaler looking up a surface as it takes a request. A run writes 1–1.5 GB.
- **Guest logs:** vphoned `logs.syslog` takes `level` `all`, `error` or
  `fault`; info lines are not persisted. `avconferenced` prints
  `fvdp_statsReport`, `VCPEnc` and `Health: VideoTransmitter` every second.
- **Guest profiling:** follow `Research/Guest/display_refresh_rate.md` and
  never sample the host VM process at the same time. A targeted capture is
  enough: `spindump avconferenced 40 20 -onlyTarget -wait -noBinary -file
  <report>`.
- **Restarting the stream:** `processes.kill` sends `SIGTERM` by default,
  which `dtremotedisplayd` ignores; pass `"signal": "KILL"`. The stream
  itself lives in `avconferenced`.
- **Screenshots are no evidence of scanout.** vphoned's `screen.screenshot`
  and the control socket's `screenshot` read the guest, and DeviceHub's saved
  screenshot showed the home screen while its live panel was black. Look at
  the VZ window and DeviceHub's live panel directly.
