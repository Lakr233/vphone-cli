// FirmwarePatchOutcome.swift — What became of a selected patch that wrote nothing.
//
// A selected patch ends in one of four ways: it was applied, its change was
// already in place, it is not needed, or it was missed. The first needs a
// record. The next two need a fact the patcher read from the firmware or the
// device. Everything else is a miss, and a miss is a fault of the finder: a
// release that moved the site is no reason to go on without the patch.
//
// One miss is no such fault: the finder matched and read everything, and no
// known change fits what it read. See `FirmwarePatchLeftOut`.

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
    /// Patches no known change exists for on this firmware, by what the finder
    /// read. Not for a finder that did not match: see ``FirmwarePatchLeftOut``.
    var patchesLeftOut: [String: FirmwarePatchLeftOut] { get }
    /// Records of patches whose outcome is known only once `apply()` has the
    /// firmware open. `findAll()` leaves these patches out, so no record ever
    /// has to be taken back.
    var recordsFromApply: [PatchRecord] { get }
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

    var patchesLeftOut: [String: FirmwarePatchLeftOut] {
        [:]
    }

    var recordsFromApply: [PatchRecord] {
        []
    }
}

/// Why a patch is not in the firmware although its finder did its work: no
/// known change fits the facts it read, and the guest starts without the patch.
///
/// It is still a miss. It prints its MISSED line, counts in the summary and is
/// in the receipt's `Missed`; it only does not end the run, also for a
/// boot-essential patch. That makes it a way around the rule that a miss is an
/// error, so it stays narrow: a finder that did not match, or could not read
/// one of its facts, throws instead. Nothing it could not read may be guessed.
public struct FirmwarePatchLeftOut: Equatable, Sendable {
    /// One line: the facts, then what they leave no known change for.
    public let reason: String

    /// - Parameters:
    ///   - facts: what the finder read from this firmware, with the values.
    ///   - consequence: what has no known change, and what the guest does without it.
    public init(facts: String, consequence: String) {
        reason = "\(facts); \(consequence)".split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// The reason a verb printed, read back by the install that ran it.
    init(printed reason: String) {
        self.reason = reason
    }
}

/// What the patchers of one run said about patches without a record.
struct PatchOutcomes: Equatable {
    var inPlace: Set<String> = []
    var notNeeded: [String: String] = [:]
    var untriedByVersion: Set<String> = []
    var leftOut: [String: FirmwarePatchLeftOut] = [:]

    mutating func add(_ patcher: any PatchOutcomeReporting) {
        inPlace.formUnion(patcher.patchesInPlace)
        notNeeded.merge(patcher.patchesNotNeeded) { first, _ in first }
        untriedByVersion.formUnion(patcher.patchesUntriedByVersion)
        leftOut.merge(patcher.patchesLeftOut) { first, _ in first }
    }

    mutating func merge(_ other: PatchOutcomes) {
        inPlace.formUnion(other.inPlace)
        notNeeded.merge(other.notNeeded) { first, _ in first }
        untriedByVersion.formUnion(other.untriedByVersion)
        leftOut.merge(other.leftOut) { first, _ in first }
    }

    /// Takes the facts `patcher` learned while it applied its patches. A patch
    /// that has a record was written, so a fact that says it was not is a fault
    /// of the patcher, and neither of the two can be trusted.
    mutating func addAfterApply(_ patcher: any PatchOutcomeReporting, records: [PatchRecord]) throws {
        let known = Set(notNeeded.keys).union(leftOut.keys)
        add(patcher)
        let learned = Set(patcher.patchesNotNeeded.keys).subtracting(known).union(patcher.patchesLeftOut.keys)
        let contradicted = learned.filter { identifier in
            records.contains { $0.patchID == identifier || $0.patchID.hasPrefix(identifier + ".") }
        }.sorted()
        guard contradicted.isEmpty else {
            throw PatcherError.patchVerificationFailed(
                "\(contradicted.joined(separator: ", ")) was applied and is also reported as not applied",
            )
        }
    }

    func explains(_ identifier: String) -> Bool {
        inPlace.contains(identifier) || notNeeded[identifier] != nil || untriedByVersion.contains(identifier)
            || leftOut[identifier] != nil
    }
}

/// A selected patch that is not in the firmware or the guest, without a fact
/// that says why not.
public struct FirmwarePatchMiss: Hashable, Sendable {
    public static let finderDidNotMatch = "the finder did not match"
    /// For a kernelcache an earlier `fw patch` wrote. No finder of this version ran.
    public static let notWrittenByLastRun = "the last `fw patch` did not write it"

    public let identifier: String
    /// The part the patch belongs to: a boot-chain component, or its file in the guest.
    public let component: String
    public let bootEssential: Bool
    public let reason: String
    /// The finder matched, and no known change fits what it read. Never ends the run.
    public let isLeftOut: Bool

    public init(_ declaration: VPhonePatchDeclaration, reason: String = Self.finderDidNotMatch) {
        identifier = declaration.identifier
        component = declaration.target.description
        bootEssential = declaration.bootEssential
        self.reason = reason
        isLeftOut = false
    }

    public init(_ declaration: VPhonePatchDeclaration, leftOut: FirmwarePatchLeftOut) {
        identifier = declaration.identifier
        component = declaration.target.description
        bootEssential = declaration.bootEssential
        reason = leftOut.reason
        isLeftOut = true
    }

    /// The error line for one miss. `firmware` names the versions, as
    /// ``firmware(iOS:cloudOS:)`` does.
    public func line(firmware: String) -> String {
        "[!] MISSED \(identifier) in \(component), \(firmware): \(reason)"
            + (bootEssential && !isLeftOut ? " (boot-essential)" : "")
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
        let cause = if misses.allSatisfy(\.isLeftOut) {
            ": no known change fits this firmware."
        } else if misses.allSatisfy({ $0.reason == notWrittenByLastRun }) {
            ": the last `fw patch` did not write them. This kernel may have no use for them."
        } else {
            "; the finder needs a repair for this firmware."
        }
        return "[!] \(misses.count) selected patch(es) MISSED: "
            + misses.map(\.identifier).sorted().joined(separator: ", ")
            + ". They are not in effect as this version writes them" + cause
    }

    /// Ends the run when a patch the guest cannot boot without was missed.
    public static func requireBootEssentials(_ misses: [FirmwarePatchMiss], firmware: String) throws {
        let essential = misses.filter { $0.bootEssential && !$0.isLeftOut }
        guard !essential.isEmpty else { return }
        throw PatcherError.patchSiteNotFound(
            "boot-essential on \(firmware): "
                + essential.map { "\($0.identifier) in \($0.component) (\($0.reason))" }.joined(separator: "; "),
        )
    }
}
