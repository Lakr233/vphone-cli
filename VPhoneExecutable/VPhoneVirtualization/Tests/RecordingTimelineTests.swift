import AVFoundation
import CoreVideo

@main
enum RecordingTimelineTests {
    static func main() async throws {
        var timeline = VPhoneRecordingTimeline()
        // An unaccepted capture must not establish the origin, and the first
        // frame timestamp must carry the timeline's media timescale.
        let initial = timeline.presentationTime(for: 100)
        precondition(initial == CMTime(value: 0, timescale: VPhoneRecordingTimeline.mediaTimeScale))
        precondition(initial?.timescale == VPhoneRecordingTimeline.mediaTimeScale)
        precondition(timeline.firstCaptureUptimeNanoseconds == nil)

        // Sub-millisecond captures quantize to the same 600 Hz tick and must be
        // skipped instead of colliding inside AVAssetWriter.
        let origin: UInt64 = 5_000_000_000
        let captures: [(offset: UInt64, expectedTicks: Int64?)] = [
            (0, 0),
            (500_000, nil), // 0.5 ms -> same 600 Hz tick as 0
            (800_000, nil), // 0.8 ms -> same 600 Hz tick as 0
            (40_000_000, 24), // 40 ms
            (40_500_000, nil), // 40.5 ms -> same 600 Hz tick as 40 ms
            (360_000_000, 216), // 360 ms (320 ms gap)
            (400_000_000, 240), // 400 ms
        ]

        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        input.mediaTimeScale = VPhoneRecordingTimeline.mediaTimeScale
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: CMTime(value: 0, timescale: VPhoneRecordingTimeline.mediaTimeScale))

        var expectedPresentationTimes: [CMTime] = []
        for sample in captures {
            let captured = origin + sample.offset
            let pts = timeline.presentationTime(for: captured)
            guard let expectedTicks = sample.expectedTicks else {
                precondition(pts == nil, "Expected sub-tick capture at +\(sample.offset) ns to be skipped")
                continue
            }
            guard let pts else { fatalError("Missing timestamp at +\(sample.offset) ns") }
            precondition(pts.timescale == VPhoneRecordingTimeline.mediaTimeScale)
            precondition(pts.value == expectedTicks)

            let deadline = ContinuousClock.now + .seconds(3)
            while !input.isReadyForMoreMediaData && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
            precondition(status == kCVReturnSuccess)
            guard let buffer else { fatalError("Missing pixel buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), 0, CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            precondition(adaptor.append(buffer, withPresentationTime: pts))

            timeline.didAppend(at: captured)
            expectedPresentationTimes.append(pts)
            precondition(timeline.firstCaptureUptimeNanoseconds == origin)
            precondition(timeline.presentationTime(for: captured) == nil)
            precondition(timeline.presentationTime(for: captured - 1) == nil)

            // Out-of-order didAppend before the origin must not underflow or
            // regress the timeline.
            timeline.didAppend(at: origin - 1)
            precondition(timeline.firstCaptureUptimeNanoseconds == origin)
            precondition(timeline.presentationTime(for: origin - 1) == nil)
            precondition(timeline.presentationTime(for: captured) == nil)
        }

        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }

        // Read back the written movie via AVAssetReader to verify sample PTS
        // without relying on external tools such as ffprobe.
        let asset = AVURLAsset(url: output)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { fatalError("Missing video track in recorded movie") }
        let naturalTimeScale = try await track.load(.naturalTimeScale)
        precondition(naturalTimeScale == VPhoneRecordingTimeline.mediaTimeScale)

        let reader = try AVAssetReader(asset: asset)
        let trackOutput = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA],
        )
        reader.add(trackOutput)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }

        var recordedTimes: [CMTime] = []
        while let sampleBuffer = trackOutput.copyNextSampleBuffer() {
            recordedTimes.append(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        }
        guard reader.status == .completed else { throw reader.error ?? CocoaError(.fileReadUnknown) }

        precondition(
            recordedTimes.count == expectedPresentationTimes.count,
            "Expected \(expectedPresentationTimes.count) frames, got \(recordedTimes.count)",
        )
        for (actual, expected) in zip(recordedTimes, expectedPresentationTimes) {
            precondition(
                abs(actual.seconds - expected.seconds) < 0.002,
                "PTS mismatch: expected \(expected.seconds)s, got \(actual.seconds)s",
            )
            precondition(
                actual.timescale == VPhoneRecordingTimeline.mediaTimeScale && actual.value == expected.value,
                "Expected \(expected.value)/\(expected.timescale), got \(actual.value)/\(actual.timescale)",
            )
        }
    }
}
