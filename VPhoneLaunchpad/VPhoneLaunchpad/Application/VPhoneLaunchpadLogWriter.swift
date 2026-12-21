import Foundation

// MARK: - Writer

/// Appends lines to a log file on a serial queue, so command output is
/// written from the thread that read it and never waits on the main actor.
/// Lines that arrive while a write is under way go out together in the next
/// one, so a chatty command costs a write per batch, not per line. Keeps the
/// last few lines for error details.
final nonisolated class VPhoneLaunchpadLogWriter: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "com.vphone.launchpad.log")
    private let lock = NSLock()
    private var handle: FileHandle?
    private var recent: [String] = []
    /// Bytes not yet handed to the queue, and whether a write is scheduled
    /// to take them. Both under `lock`.
    private var pending = Data()
    private var isFlushScheduled = false

    /// Starts an empty log at `url`, replacing any earlier one.
    init(url: URL) {
        self.url = url
        queue.async { [self] in
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { return }
            handle = try? FileHandle(forWritingTo: url)
        }
    }

    deinit {
        try? handle?.close()
    }

    /// Wait for the previous run's file to be replaced and all queued
    /// writes to finish before a reader consumes the log.
    func flush() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: handle != nil) }
        }
    }

    func write(_ line: String) {
        let schedules = lock.withLock {
            recent.append(line)
            if recent.count > 12 {
                recent.removeFirst(recent.count - 12)
            }
            pending.append(contentsOf: line.utf8)
            pending.append(0x0A)
            let schedules = !isFlushScheduled
            isFlushScheduled = true
            return schedules
        }
        if schedules {
            queue.async { [self] in
                let data = lock.withLock {
                    let data = pending
                    pending = Data()
                    isFlushScheduled = false
                    return data
                }
                try? handle?.write(contentsOf: data)
            }
        }
    }

    /// The last lines written, for an error's detail text.
    var tail: String {
        lock.withLock { recent.joined(separator: "\n") }
    }

    /// Formats an error detail string for a compact multi-line footer so the
    /// final error lines at the end of a command log remain visible instead of
    /// being clipped off below a `lineLimit`. When `detail` begins with a short
    /// explanation block separated from a log tail by a blank line (`"\n\n"`),
    /// the explanation's leading lines are kept alongside the end of the tail.
    static func compactFailureDetail(_ detail: String, maxLines: Int = 6) -> String {
        guard maxLines > 0 else { return "" }
        let rawLines = detail.split(separator: "\n", omittingEmptySubsequences: false)
        guard rawLines.count > maxLines else { return detail }

        if let separator = detail.range(of: "\n\n") {
            let leadLines = detail[..<separator.lowerBound]
                .split(separator: "\n")
                .filter { !$0.allSatisfy(\.isWhitespace) }
            let restLines = detail[separator.upperBound...]
                .split(separator: "\n")
                .filter { !$0.allSatisfy(\.isWhitespace) }
            if !leadLines.isEmpty, !restLines.isEmpty {
                if leadLines.count + 1 + restLines.count <= maxLines {
                    return leadLines.joined(separator: "\n") + "\n\n" + restLines.joined(separator: "\n")
                }
                if leadLines.count + restLines.count <= maxLines {
                    return leadLines.joined(separator: "\n") + "\n" + restLines.joined(separator: "\n")
                }
                let restBudget = min(restLines.count, maxLines - min(leadLines.count, max(1, maxLines / 3)))
                let leadBudget = min(leadLines.count, maxLines - restBudget)
                let keptLead = leadLines.prefix(leadBudget)
                guard restBudget > 0 else {
                    return keptLead.joined(separator: "\n")
                }
                return keptLead.joined(separator: "\n") + "\n" + restLines.suffix(restBudget).joined(separator: "\n")
            }
        }

        let lines = rawLines.filter { !$0.allSatisfy(\.isWhitespace) }
        return lines.suffix(maxLines).joined(separator: "\n")
    }
}
