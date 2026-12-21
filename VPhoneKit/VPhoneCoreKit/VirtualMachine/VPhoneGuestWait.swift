import Foundation

// MARK: - VPhoneGuestWait

/// Waits for vphoned in a launched VM to answer on `vphone.sock`. `vm launch
/// --detach` and Launchpad's first boot and `vm wait` share it; each keeps its
/// own wording for the outcomes. Synchronous, with the clock and the checks
/// injected.
public enum VPhoneGuestWait {
    public enum Outcome: Equatable, Sendable {
        /// vphoned answered after this many whole seconds.
        case answered(Int)
        /// The VM process is gone.
        case exited
        case panicked
        case timedOut
        case cancelled
    }

    /// How long the wait keeps going before it gives up.
    public enum Budget: Equatable, Sendable {
        /// A wall-clock cap in seconds (`vm launch --detach --timeout`).
        case seconds(Int)
        /// A poll-iteration cap (Launchpad first boot / wait).
        case attempts(Int)
    }

    /// A seconds budget applies to the reply as well as the start of the probe.
    /// Check exit status at the deadline. An attempts budget counts completed
    /// polls and keeps the Launchpad polling interval after each failed probe.
    public static func run(
        budget: Budget,
        pollInterval: TimeInterval,
        ping: () -> Bool,
        exited: () -> Bool,
        panicked: () -> Bool,
        cancelled: () -> Bool,
        progress: (Int) -> Void,
        now: () -> Date = Date.init,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
    ) -> Outcome {
        run(budget: budget, pollInterval: pollInterval, pingWithin: { _ in ping() },
            exited: exited, panicked: panicked, cancelled: cancelled, progress: progress,
            now: now, sleep: sleep)
    }

    /// Supplies each probe with the wall-clock time it has left to read a reply.
    /// An attempts budget leaves each probe's own timeout in effect.
    public static func run(
        budget: Budget,
        pollInterval: TimeInterval,
        pingWithin: (TimeInterval?) -> Bool,
        exited: () -> Bool,
        panicked: () -> Bool,
        cancelled: () -> Bool,
        progress: (Int) -> Void,
        now: () -> Date = Date.init,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
    ) -> Outcome {
        let started = now()
        let deadline: Date? = if case let .seconds(seconds) = budget {
            started.addingTimeInterval(TimeInterval(seconds))
        } else { nil }
        var attempts = 0
        while true {
            if case let .attempts(count) = budget, attempts >= count { return .timedOut }
            if cancelled() { return .cancelled }
            if let deadline, now() >= deadline { return exited() ? .exited : .timedOut }
            if panicked() { return .panicked }
            if exited() { return .exited }
            progress(Int(now().timeIntervalSince(started)))
            let answered = pingWithin(deadline?.timeIntervalSince(now()))
            let received = now()
            if let deadline, received >= deadline { return exited() ? .exited : .timedOut }
            if answered { return .answered(Int(received.timeIntervalSince(started))) }
            sleep(min(pollInterval, deadline?.timeIntervalSince(received) ?? pollInterval))
            attempts += 1
        }
    }
}
