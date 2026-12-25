// FirmwarePatchOutcome.swift — What became of a selected patch that wrote nothing.
//
// A selected patch ends in one of four ways: it was applied, its change was
// already in place, it is not needed, or it was missed. The first needs a
// record. The next two need a fact the patcher read from the firmware or the
// device. Everything else is a miss, and a miss is a fault of the finder: a
// release that moved the site is no reason to go on without the patch.

import Foundation
import VPhonePatchKit

/// A patcher that can say why a selected patch has no record.
protocol PatchOutcomeReporting {
    /// The finder recognised the finished state in the bytes.
    var patchesInPlace: Set<String> { get }
    /// Patches with nothing to do, each with the fact that says so.
    var patchesNotNeeded: [String: String] { get }
    /// Patches a version comparison kept the patcher from looking for. Only for
    /// comparisons that are already there: a version is no reason to leave a
    /// patch out, so do not add to them.
    var patchesUntriedByVersion: Set<String> { get }
}

extension PatchOutcomeReporting {
    var patchesInPlace: Set<String> {
        []
    }

    var patchesNotNeeded: [String: String] {
        [:]
    }

    var patchesUntriedByVersion: Set<String> {
        []
    }
}

/// What the patchers of one run said about patches without a record.
struct PatchOutcomes {
    var inPlace: Set<String> = []
    var notNeeded: [String: String] = [:]
    var untriedByVersion: Set<String> = []

    mutating func add(_ patcher: any PatchOutcomeReporting) {
        inPlace.formUnion(patcher.patchesInPlace)
        notNeeded.merge(patcher.patchesNotNeeded) { first, _ in first }
        untriedByVersion.formUnion(patcher.patchesUntriedByVersion)
    }

    func explains(_ identifier: String) -> Bool {
        inPlace.contains(identifier) || notNeeded[identifier] != nil || untriedByVersion.contains(identifier)
    }
}

/// A selected patch that is not in the firmware or the guest, without a fact
/// that says why not.
public struct FirmwarePatchMiss: Hashable, Sendable {
    public static let finderDidNotMatch = "the finder did not match"

    public let identifier: String
    /// The part the patch belongs to: a boot-chain component, or its file in the guest.
    public let component: String
    public let bootEssential: Bool
    public let reason: String

    public init(_ declaration: VPhonePatchDeclaration, reason: String = Self.finderDidNotMatch) {
        identifier = declaration.identifier
        component = declaration.target.description
        bootEssential = declaration.bootEssential
        self.reason = reason
    }

    /// The error line for one miss. `firmware` names the versions, as
    /// ``firmware(iOS:cloudOS:)`` does.
    public func line(firmware: String) -> String {
        "[!] MISSED \(identifier) in \(component), \(firmware): \(reason)"
            + (bootEssential ? " (boot-essential)" : "")
    }

    /// The reason for a step that threw. A finder names itself in its error,
    /// also when it ran in a child process.
    public static func reason(for error: any Error) -> String {
        let text = "\(error)".split(whereSeparator: \.isNewline).joined(separator: " ")
        return "\(text.contains("Patch site not found") ? finderDidNotMatch : "its step failed"): \(text)"
    }

    public static func firmware(iOS: String?, cloudOS: String?) -> String {
        "iOS \(iOS ?? "unknown") on cloudOS \(cloudOS ?? "unknown")"
    }

    /// Repeats every miss at the end of a run, or nil when there is none.
    public static func summary(_ misses: [FirmwarePatchMiss]) -> String? {
        guard !misses.isEmpty else { return nil }
        return "[!] \(misses.count) selected patch(es) MISSED: "
            + misses.map(\.identifier).sorted().joined(separator: ", ")
            + ". They are not in effect as this version writes them; the finder needs a repair for this firmware."
    }

    /// Ends the run when a patch the guest cannot boot without was missed.
    public static func requireBootEssentials(_ misses: [FirmwarePatchMiss], firmware: String) throws {
        let essential = misses.filter(\.bootEssential)
        guard !essential.isEmpty else { return }
        throw PatcherError.patchSiteNotFound(
            "boot-essential on \(firmware): "
                + essential.map { "\($0.identifier) in \($0.component) (\($0.reason))" }.joined(separator: "; "),
        )
    }
}
