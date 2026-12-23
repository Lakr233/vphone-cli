import Foundation

/// How many lines of `cfw install`, `cfw update-environment` or
/// `cfw update-kernel` say that something went wrong, which a run of several
/// hundred lines of patch detail otherwise buries: `[!]` steps left in their
/// prior state, `warning:` and `error:` lines, at any depth. The lines
/// themselves are English, for the log; the app shows only that there are
/// some.
nonisolated struct VPhoneLaunchpadMaintenanceWarnings: Equatable, Sendable {
    private(set) var count = 0

    mutating func read(_ line: String) {
        if Self.isWarning(line) {
            count += 1
        }
    }

    /// Cheap enough to ask of every line on the helper's queue, so only the
    /// few that count cross to the main actor.
    static func isWarning(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[!]") {
            return !trimmed.dropFirst(3).allSatisfy(\.isWhitespace)
        }
        let lowered = trimmed.lowercased()
        return lowered.hasPrefix("warning:") || lowered.hasPrefix("error:")
    }
}
