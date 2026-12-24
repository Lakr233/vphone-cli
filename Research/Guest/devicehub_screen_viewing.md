# DeviceHub screen viewing

For host DDI selection, the newer cryptex protocol and the HomePod-specific
staging investigation, see [Developer disk images on virtual guests](developer_disk_images.md)
(2026-10-23). Its live HomePod result does not extend the validation below to
HomePod screen streaming.

Xcode 27 ships `DeviceHub.app` (`Xcode.app/Contents/Applications`, bundle id
`com.apple.dt.Devices`). It lists vphone guests as "iPad / iPhone — Virtual
Machine" and, for a paired guest with its developer disk image (DDI) mounted,
opens a live view of the screen. Before this work the view spun forever on
every guest, 26.x and 27.x alike.

Measured with Xcode 27.0 (27A266a) and CoreDevice 642.16 on macOS 27.0.1,
against `iPad16,1` 26.6.2 (23G90) and 27.0.1 (24A446) and `iPhone17,3` 26.6.2
and 27.0.1 guests over cloudOS 26.4, 2026-10-06 and 2026-10-07.

Status: the live view works on iPadOS 26, iOS 26 and iOS 27 (an iPhone Duo
follows its fold, see [iPhone Duo: the fold](devicehub_screen_viewing/duo-fold.md)); iPadOS 27 refuses
pairing and is untested. Known issue: under load (several VMs streaming, or the
Mac busy restoring or downloading) the view can stall for seconds or fall
seconds behind and stay there until the stream restarts. A single stream on a
quiet Mac showed no growing delay in two hours, though two short encode stalls
still occurred (see
[Known issue](devicehub_screen_viewing/stalls.md#known-issue-stalls-and-growing-latency-under-load)). A stream
that splits each frame into bands deadlocked the host GPU until the library
also loaded into `avconferenced` (see
[Banded streams](devicehub_screen_viewing/banded-streams.md)).

## Pages

- [What stopped it](devicehub_screen_viewing/cause.md)
- [The fix and its validation](devicehub_screen_viewing/fix.md)
- [Banded streams deadlock the host GPU](devicehub_screen_viewing/banded-streams.md)
- [Stalls, encoding and measuring](devicehub_screen_viewing/stalls.md)
- [iPhone Duo: the fold](devicehub_screen_viewing/duo-fold.md)
