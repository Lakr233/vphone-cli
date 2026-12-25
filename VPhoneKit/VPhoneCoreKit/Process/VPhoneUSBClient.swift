import Darwin
import Foundation
import Security

// MARK: - Release

/// The USB over IP client that attaches a guest to this Mac: usbip-macos, by
/// another author, downloaded from the author's own GitHub release. It has no
/// license, so it is never part of vphone's repository or releases.
///
/// Attaching needs an entitlement Apple grants per developer
/// (`com.apple.developer.usb.host-controller-interface`), which this client
/// has. It counts only with the author's signature and the provisioning
/// profile inside the app, so the app is used exactly as it was released.
///
/// Launchpad installs it and starts it for a guest's USB device; `vphone-hv`
/// starts it for a host link (`VPhoneHostLinkClient`). Both check it here.
public struct VPhoneUSBClientRelease: Sendable {
    public let version: String
    public let downloadURL: URL
    public let size: Int64
    public let sha256: String

    public init(version: String, downloadURL: URL, size: Int64, sha256: String) {
        self.version = version
        self.downloadURL = downloadURL
        self.size = size
        self.sha256 = sha256
    }

    public var fileName: String {
        downloadURL.lastPathComponent
    }

    /// The one release vphone installs and starts: the version it was tested
    /// with, named by its digest. A new one needs a new Launchpad and bundle.
    public static let current = VPhoneUSBClientRelease(
        version: "0.1.0",
        downloadURL: URL(string: "https://github.com/karstx/usbip-macos/releases/download/v0.1.0/usbip-0.1.0.dmg")!,
        size: 3_649_545,
        sha256: "fec0e423f11ad567398aa45da4ded1d7c2e531c569e5db7f8affc2e91d19aaf1",
    )

    public static let name = "usbip"
    public static let author = "Karolis Stasaitis"
    public static let page = URL(string: "https://github.com/karstx/usbip-macos")!
    public static let pageName = "github.com/karstx/usbip-macos"
}

// MARK: - Location

/// Where the client is installed: Launchpad's own copy, for this user only,
/// in its Application Support folder, or a copy the user installed in
/// Applications.
public enum VPhoneUSBClientLocation {
    public static let launchpadFolder = URL.applicationSupportDirectory
        .appendingPathComponent("vphone-launchpad", isDirectory: true)
        .appendingPathComponent("USBClient", isDirectory: true)

    public static let otherFolders = [
        URL(fileURLWithPath: "/Applications", isDirectory: true),
        URL.homeDirectory.appendingPathComponent("Applications", isDirectory: true),
    ]

    /// Every place the app may be, Launchpad's copy first.
    public static func apps(named appName: String) -> [URL] {
        ([launchpadFolder] + otherFolders).map { $0.appendingPathComponent(appName, isDirectory: true) }
    }
}

// MARK: - Identity

/// Who must have signed the client, and what the signature must grant.
public struct VPhoneUSBClientIdentity: Sendable {
    /// The app's name in the image and where it is installed.
    public var appName: String
    /// The requirement the app meets, on disk and running.
    public var requirement: String
    /// The requirement the disk image meets, which has an identifier of its
    /// own.
    public var imageRequirement: String
    /// The app's entitlements, all of them: a copy with others is not the one
    /// that was released.
    public var entitlements: Set<String>
    /// The one of them that lets it add a USB controller to the Mac.
    public var controllerEntitlement: String?

    public init(
        appName: String = "usbip.app",
        requirement: String,
        imageRequirement: String,
        entitlements: Set<String>,
        controllerEntitlement: String? = nil,
    ) {
        self.appName = appName
        self.requirement = requirement
        self.imageRequirement = imageRequirement
        self.entitlements = entitlements
        self.controllerEntitlement = controllerEntitlement
    }

    public static let team = "DXEF6FH82Q"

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

    public static let current = VPhoneUSBClientIdentity(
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

// MARK: - Check

/// Checks the USB client's code signature with the Security framework: on
/// disk after the download and before every start, and once more on the
/// started process before it runs.
public enum VPhoneUSBClientCheck {
    /// Why a copy did not pass.
    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// The app, or what it was found in, is not what the release contains.
        case unexpectedContent(String)
        /// The signature is broken, by somebody else, or not notarized.
        case untrusted(String)
        case wrongEntitlements([String])
        case needsNewerSystem(String)

        public var description: String {
            switch self {
            case let .unexpectedContent(reason): "unexpected content: \(reason)"
            case let .untrusted(reason): "signature not trusted: \(reason)"
            case let .wrongEntitlements(found): "unexpected entitlements: \(found.joined(separator: ", "))"
            case let .needsNewerSystem(version): "needs macOS \(version) or later"
            }
        }
    }

    /// A copy that passed.
    public struct Verified: Equatable, Sendable {
        public let app: URL
        /// The program the signature names, which is what gets started.
        public let executable: URL
        public let version: String
    }

    /// Passes the app only as it was released: nothing in it changed, signed
    /// by the expected developer, notarized, with exactly the expected
    /// entitlements, and able to run on this macOS.
    public static func app(
        _ app: URL,
        _ identity: VPhoneUSBClientIdentity,
        system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
    ) throws -> Verified {
        // A link could be pointed at something else after the check.
        var status = stat()
        guard lstat(app.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else {
            throw Failure.unexpectedContent(app.path)
        }
        let code = try validated(app, requirement: identity.requirement)

        var copied: CFDictionary?
        let result = SecCodeCopySigningInformation(
            code,
            SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation),
            &copied,
        )
        guard result == errSecSuccess, let information = copied as? [String: Any],
              let executable = information[kSecCodeInfoMainExecutable as String] as? URL,
              let properties = information[kSecCodeInfoPList as String] as? [String: Any],
              let version = properties["CFBundleShortVersionString"] as? String
        else {
            throw Failure.untrusted(message(result))
        }
        let entitlements = information[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        guard Set(entitlements.keys) == identity.entitlements,
              identity.controllerEntitlement.map({ entitlements[$0] as? Bool == true }) ?? true
        else {
            throw Failure.wrongEntitlements(entitlements.keys.sorted())
        }
        if let minimum = properties["LSMinimumSystemVersion"] as? String, !supports(minimum, system: system) {
            throw Failure.needsNewerSystem(minimum)
        }
        return Verified(app: app, executable: executable, version: version)
    }

    /// The disk image before it is mounted.
    public static func image(_ image: URL, _ identity: VPhoneUSBClientIdentity) throws {
        _ = try validated(image, requirement: identity.imageRequirement)
    }

    /// A process that was started but has not run yet, in case the file was
    /// replaced between its check and the start.
    public static func process(_ pid: pid_t, _ identity: VPhoneUSBClientIdentity) throws {
        var code: SecCode?
        var result = SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code)
        if result == errSecSuccess, let code {
            result = try SecCodeCheckValidity(code, [], compiled(identity.requirement))
        }
        guard result == errSecSuccess else {
            throw Failure.untrusted(message(result))
        }
    }

    /// The first of `apps` that passes every check and is `version`. Another
    /// version than the one vphone was tested with may take other arguments,
    /// so it does not count.
    public static func find(_ apps: [URL], _ identity: VPhoneUSBClientIdentity, version: String) -> Verified? {
        for app in apps where FileManager.default.fileExists(atPath: app.path) {
            if let verified = try? self.app(app, identity), verified.version == version {
                return verified
            }
        }
        return nil
    }

    // MARK: - Security framework

    private static func validated(_ url: URL, requirement: String) throws -> SecStaticCode {
        let requirement = try compiled(requirement)
        var code: SecStaticCode?
        var result = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard result == errSecSuccess, let code else {
            throw Failure.untrusted(message(result))
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        result = SecStaticCodeCheckValidity(code, flags, requirement)
        guard result == errSecSuccess else {
            throw Failure.untrusted(message(result))
        }
        return code
    }

    private static func compiled(_ text: String) throws -> SecRequirement {
        var requirement: SecRequirement?
        let result = SecRequirementCreateWithString(text as CFString, [], &requirement)
        guard result == errSecSuccess, let requirement else {
            throw Failure.untrusted(message(result))
        }
        return requirement
    }

    private static func message(_ status: OSStatus) -> String {
        SecCopyErrorMessageString(status, nil) as String? ?? "\(status)"
    }

    public static func supports(_ minimum: String, system: OperatingSystemVersion) -> Bool {
        let numbers = minimum.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
        return (numbers[0], numbers[1], numbers[2]) <= (system.majorVersion, system.minorVersion, system.patchVersion)
    }
}
