// FirmwareGuestPatchOutcome.swift — What a guest finder did with a selected patch.
//
// The guest half of an install runs each finder as a `cfw` verb in a child
// process. A finder either changed the guest, found its own change there, or
// read a fact that says this guest has nothing to change. A finder that cannot
// tell throws, the verb fails, and the install reports the patch as missed:
// "the symbol is absent" is no answer on its own, since a release that renamed
// the symbol gives the same one.

import Foundation

public enum FirmwareGuestPatchOutcome: Equatable, Sendable {
    /// The change was written, or would be on a dry run.
    case applied
    /// The finder recognised its own change in the bytes.
    case alreadyInPlace
    /// The guest has nothing to change, by this fact read from it.
    case notNeeded(String)

    private static let notNeededPrefix = "  [=] not needed: "

    /// What a verb prints for the install that runs it, on one line whatever
    /// the fact quotes from the guest. Nil when the patch is in the guest.
    public var notNeededLine: String? {
        guard case let .notNeeded(fact) = self else { return nil }
        return Self.notNeededPrefix + fact.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// The fact in the output of a verb that succeeded, or nil when the verb
    /// left its patch in the guest.
    public static func notNeededFact(inOutput output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .last { $0.hasPrefix(notNeededPrefix) }
            .map { String($0.dropFirst(notNeededPrefix.count)) }
    }
}
