// FirmwareGuestPatchOutcome.swift — What a guest finder did with a selected patch.
//
// The guest half of an install runs each finder as a `cfw` verb in a child
// process. A finder either changed the guest, found its own change there, or
// read a fact that says this guest has nothing to change, or read all its facts
// and knows no change that fits them. A finder that cannot tell throws, the verb
// fails, and the install reports the patch as missed: "the symbol is absent" is
// no answer on its own, since a release that renamed the symbol gives the same
// one.

import Foundation

public enum FirmwareGuestPatchOutcome: Equatable, Sendable {
    /// The change was written, or would be on a dry run.
    case applied
    /// The finder recognised its own change in the bytes.
    case alreadyInPlace
    /// The guest has nothing to change, by this fact read from it.
    case notNeeded(String)
    /// The finder matched, and no known change fits what it read. A miss that
    /// does not end the install; see ``FirmwarePatchLeftOut``.
    case leftOut(FirmwarePatchLeftOut)

    private static let notNeededPrefix = "  [=] not needed: "
    private static let leftOutPrefix = "  [!] left out: "

    /// What a verb prints for the install that runs it, on one line whatever
    /// the fact quotes from the guest. Nil when the patch is in the guest.
    public var line: String? {
        switch self {
        case .applied, .alreadyInPlace: nil
        case let .notNeeded(fact): Self.notNeededPrefix + fact.split(whereSeparator: \.isNewline).joined(separator: " ")
        case let .leftOut(leftOut): Self.leftOutPrefix + leftOut.reason
        }
    }

    /// The fact in the output of a verb that succeeded, or nil when the verb
    /// left its patch in the guest.
    public static func notNeededFact(inOutput output: String) -> String? {
        reported(notNeededPrefix, inOutput: output)
    }

    /// Why a verb that succeeded left its patch out, or nil when it did not.
    public static func leftOut(inOutput output: String) -> FirmwarePatchLeftOut? {
        reported(leftOutPrefix, inOutput: output).map(FirmwarePatchLeftOut.init(printed:))
    }

    private static func reported(_ prefix: String, inOutput output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .last { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
    }
}
