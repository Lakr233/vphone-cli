import Foundation

/// Why a command failed, from its output: the one place that decides it for
/// every form, list and alert.
nonisolated enum VPhoneLaunchpadFailureReason {
    /// The line a failed `vphone-cli` ends with (`Error: …`), the reason in a
    /// sentence; nil when there is none.
    static func line(_ lines: [String]) -> String? {
        lines.last { $0.hasPrefix("Error: ") }.map { String($0.dropFirst("Error: ".count)) }
    }

    /// The output of a failed `vphone-cli` from that line on, and under it what
    /// came before; nil when there is no such line.
    static func first(_ output: String) -> String? {
        let lines = output.components(separatedBy: "\n")
        guard let index = lines.lastIndex(where: { $0.hasPrefix("Error: ") }) else { return nil }
        return [lines[index...].joined(separator: "\n").dropFirst("Error: ".count), lines[..<index].joined(separator: "\n")[...]]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }
}
