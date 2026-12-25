// CustomFirmwareGuestApplication.swift — A guest app found by its bundle identifier.
//
// Apple renames app folders between releases: HomeView's Campo ships as
// `Siri AI.app`. The bundle identifier is what the system launches it by.

import Foundation
import VPhoneCoreKit
import VPhonePatchKit

public struct CustomFirmwareGuestApplication: Equatable, Sendable {
    /// Campo, the Siri app.
    public static let siri = "com.apple.campo"
    /// The setup app of earlier tvOS releases, TVSetup.
    public static let legacyTVSetup = "com.apple.purplebuddy"

    /// The bundle, relative to the System volume.
    public let bundle: String
    /// Its main executable, relative to the System volume.
    public let executable: String

    /// The app in `/Applications` with this bundle identifier, or nil when the
    /// guest has none.
    public static func find(
        bundleIdentifier: String, in system: VPhoneConfinedDirectory,
    ) throws -> CustomFirmwareGuestApplication? {
        let folder = "Applications"
        guard try system.isDirectory(folder) else { return nil }
        var found: [CustomFirmwareGuestApplication] = []
        for name in try system.directory(folder).entries().sorted() where name.hasSuffix(".app") {
            let bundle = "\(folder)/\(name)"
            let info = "\(bundle)/Info.plist"
            guard try system.isRegularFile(info),
                  let plist = try PropertyListSerialization.propertyList(
                      from: system.readData(info), format: nil,
                  ) as? [String: Any],
                  plist["CFBundleIdentifier"] as? String == bundleIdentifier
            else { continue }
            guard let executable = plist["CFBundleExecutable"] as? String,
                  !executable.isEmpty, !executable.contains("/"),
                  try system.isRegularFile("\(bundle)/\(executable)")
            else {
                throw PatcherError.invalidFormat("/\(bundle) names no executable")
            }
            found.append(.init(bundle: bundle, executable: "\(bundle)/\(executable)"))
        }
        guard found.count <= 1 else {
            throw PatcherError.patchSiteNotFound(
                "\(found.count) apps are named \(bundleIdentifier): \(found.map(\.bundle).joined(separator: ", "))",
            )
        }
        return found.first
    }
}
