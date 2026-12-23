import Foundation

/// The USB over IP client that attaches a guest to this Mac: usbip-macos, by
/// another author, downloaded from the author's own GitHub release. It has no
/// license, so it is never part of vphone's repository or releases.
///
/// Attaching needs an entitlement Apple grants per developer
/// (`com.apple.developer.usb.host-controller-interface`), which this client
/// has. It counts only with the author's signature and the provisioning
/// profile inside the app, so the app is used exactly as it was released.
nonisolated struct VPhoneLaunchpadUSBClientRelease: Sendable {
    let version: String
    let downloadURL: URL
    let size: Int64
    let sha256: String

    var fileName: String {
        downloadURL.lastPathComponent
    }

    /// The one release this Launchpad installs: the version it was tested
    /// with, named by its digest. A new one needs a new Launchpad.
    static let current = VPhoneLaunchpadUSBClientRelease(
        version: "0.1.0",
        downloadURL: URL(string: "https://github.com/karstx/usbip-macos/releases/download/v0.1.0/usbip-0.1.0.dmg")!,
        size: 3_649_545,
        sha256: "fec0e423f11ad567398aa45da4ded1d7c2e531c569e5db7f8affc2e91d19aaf1",
    )

    static let name = "usbip"
    static let author = "Karolis Stasaitis"
    static let page = URL(string: "https://github.com/karstx/usbip-macos")!
    static let pageName = "github.com/karstx/usbip-macos"
}

/// Who must have signed the client, and what the signature must grant.
nonisolated struct VPhoneLaunchpadUSBClientIdentity: Sendable {
    /// The app's name in the image and where it is installed.
    var appName = "usbip.app"
    /// The requirement the app meets, on disk and running.
    var requirement: String
    /// The requirement the disk image meets, which has an identifier of its
    /// own.
    var imageRequirement: String
    /// The app's entitlements, all of them: a copy with others is not the one
    /// that was released.
    var entitlements: Set<String>
    /// The one of them that lets it add a USB controller to the Mac.
    var controllerEntitlement: String?

    static let team = "DXEF6FH82Q"

    /// Signed by the author with a Developer ID certificate, and notarized.
    private static let signedByAuthor = [
        "anchor apple generic",
        "certificate 1[field.1.2.840.113635.100.6.2.6] exists",
        "certificate leaf[field.1.2.840.113635.100.6.1.13] exists",
        "certificate leaf[subject.OU] = \"\(team)\"",
        "notarized",
    ].joined(separator: " and ")

    /// The code of the pinned release, for Apple silicon and Intel. Another
    /// build may call itself the same version.
    private static let releasedCode = [
        "4529620cb363af79d30e40e74383031c9106c3bc",
        "7986b64ef111a9b67a6f90ced1653aa431099822",
    ].map { "cdhash H\"\($0)\"" }.joined(separator: " or ")

    static let current = VPhoneLaunchpadUSBClientIdentity(
        requirement: "identifier \"net.karstx.usbip\" and \(signedByAuthor) and (\(releasedCode))",
        imageRequirement: signedByAuthor,
        entitlements: [
            "com.apple.application-identifier",
            "com.apple.developer.team-identifier",
            "com.apple.developer.usb.host-controller-interface",
        ],
        controllerEntitlement: "com.apple.developer.usb.host-controller-interface",
    )
}
