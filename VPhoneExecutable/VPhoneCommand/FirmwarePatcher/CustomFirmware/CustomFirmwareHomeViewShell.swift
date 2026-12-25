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
            "CWFInterface", "CWFEvent", "CWFEventID", "startMonitoringEventType:error:", "eventHandler", "setEventID:",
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

    /// Throws when the shared cache lacks a name `feature` hooks.
    public static func require(_ feature: String, in chunks: DyldSharedCacheChunkSet) throws {
        let missing = try chunks.missingStrings(names[feature] ?? [])
        guard missing.isEmpty else {
            throw PatcherError.patchSiteNotFound(
                "the HomeView library hooks \(missing.joined(separator: ", ")), which this shared cache does not have",
            )
        }
    }
}
