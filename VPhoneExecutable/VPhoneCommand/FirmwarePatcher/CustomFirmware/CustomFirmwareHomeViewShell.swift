// CustomFirmwareHomeViewShell.swift — What the BreadBoard library needs from a userland.
//
// `libvphonehomeview.dylib` hooks a few classes of BreadBoard's frameworks and
// leaves out a feature whose classes are not there. It can only say so in the
// guest's log, so the install asks the shared cache for the same names first
// and reports the feature as missed.

import Foundation
import VPhonePatchKit

public enum CustomFirmwareHomeViewShell {
    /// The feature flag of the shell's widget stacks.
    public static let widgetStacks = "widgetSmartStacks"

    /// The classes and selectors each feature of the library looks up.
    public static let names: [String: [String]] = [
        FirmwareGuestSystemPatchSet.homeViewNetwork: [
            "CWFInterface", "CWFEvent", "CWFEventID", "startMonitoringEventType:error:",
            "eventHandler", "setEventHandler:", "setEventID:",
        ],
        FirmwareGuestSystemPatchSet.homeViewWidgetFallback: [
            "CHSWidget", "CHSExtensionIdentity",
            "initWithExtensionIdentity:kind:family:intentReference:activityIdentifier:personaIdentifier:",
            "initWithExtensionBundleIdentifier:containerBundleIdentifier:deviceIdentifier:",
        ],
        FirmwareGuestSystemPatchSet.homeViewHomeGesture: [
            "FBScene", "setParentScene:", "_UISystemGestureManager",
            "addGestureRecognizer:recognitionEvent:toDisplayWithIdentity:",
        ],
    ]

    /// Those of `features` whose names the shared cache does not have, each
    /// with the error that says which.
    public static func unsupported(
        _ features: Set<String>, in chunks: DyldSharedCacheChunkSet,
    ) throws -> [String: PatcherError] {
        let hooked = features.reduce(into: Set<String>()) { $0.formUnion(names[$1] ?? []) }
        let missing = try Set(chunks.missingStrings(hooked.sorted()))
        return features.reduce(into: [:]) { result, feature in
            let absent = (names[feature] ?? []).filter(missing.contains)
            guard !absent.isEmpty else { return }
            result[feature] = .patchSiteNotFound(
                "the HomeView library hooks \(absent.joined(separator: ", ")), which this shared cache does not have",
            )
        }
    }

    /// Composes BreadBoard with the library for `features`, or without it when
    /// that fails: the shell needs its service lookups to show anything, and
    /// they do not depend on the library.
    ///
    /// `step` writes the program for the features it is given, none for no
    /// library. `settle` is told once which features the program on disk has,
    /// so that it takes back the files of the others: those just installed, or
    /// those of `prior` when neither step wrote the program. The result is why
    /// the library was left out. An error of the program without it is thrown.
    public static func compose(
        _ features: Set<String>, prior: Set<String>,
        settle: (_ kept: Set<String>) throws -> Void,
        _ step: (_ library: Set<String>) throws -> Void,
    ) throws -> (any Error)? {
        var failure: (any Error)?
        if !features.isEmpty {
            do {
                try step(features)
                try settle(features)
                return nil
            } catch {
                failure = error
            }
        }
        do {
            try step([])
        } catch {
            do {
                try settle(prior)
            } catch let cleanup {
                throw PatcherError.patchVerificationFailed("\(error); its files were not taken back: \(cleanup)")
            }
            throw error
        }
        try settle([])
        return failure
    }
}
