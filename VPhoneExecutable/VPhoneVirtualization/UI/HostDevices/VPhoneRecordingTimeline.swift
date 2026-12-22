import CoreMedia

/// Movie timestamps retain elapsed capture time even when the recorder skips
/// samples. Timestamps are quantized and deduplicated at `mediaTimeScale` so
/// sub-tick capture bursts never collide inside QuickTime's `AVAssetWriter`.
/// The first successfully written sample starts the movie at zero.
struct VPhoneRecordingTimeline {
    static let mediaTimeScale: CMTimeScale = 600

    private(set) var firstCaptureUptimeNanoseconds: UInt64?
    private var lastPresentationTicks: Int64?

    func presentationTime(for capturedAt: UInt64) -> CMTime? {
        guard let first = firstCaptureUptimeNanoseconds else {
            return CMTime(value: 0, timescale: Self.mediaTimeScale)
        }
        guard capturedAt >= first,
              let ticks = Self.quantizedTicks(elapsedNanoseconds: capturedAt - first)
        else { return nil }
        if let lastPresentationTicks, ticks <= lastPresentationTicks { return nil }
        return CMTime(value: ticks, timescale: Self.mediaTimeScale)
    }

    mutating func didAppend(at capturedAt: UInt64) {
        guard let first = firstCaptureUptimeNanoseconds else {
            firstCaptureUptimeNanoseconds = capturedAt
            lastPresentationTicks = 0
            return
        }
        guard capturedAt >= first,
              let ticks = Self.quantizedTicks(elapsedNanoseconds: capturedAt - first)
        else { return }
        if let lastPresentationTicks {
            self.lastPresentationTicks = max(lastPresentationTicks, ticks)
        } else {
            lastPresentationTicks = ticks
        }
    }

    private static func quantizedTicks(elapsedNanoseconds elapsed: UInt64) -> Int64? {
        let scale = UInt64(mediaTimeScale)
        let seconds = elapsed / 1_000_000_000
        let remainingNanoseconds = elapsed % 1_000_000_000
        let remainingTicks = (remainingNanoseconds * scale + 500_000_000) / 1_000_000_000
        let (secondTicks, mulOverflow) = seconds.multipliedReportingOverflow(by: scale)
        guard !mulOverflow else { return nil }
        let (totalTicks, addOverflow) = secondTicks.addingReportingOverflow(remainingTicks)
        guard !addOverflow else { return nil }
        return Int64(exactly: totalTicks)
    }
}
