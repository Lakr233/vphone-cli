import Foundation
import Security

/// Checks the USB client's code signature with the Security framework: on
/// disk after the download and before every start, and once more on the
/// started process before it runs.
nonisolated enum VPhoneLaunchpadUSBClientCheck {
    /// A copy that passed.
    struct Verified: Equatable, Sendable {
        let app: URL
        /// The program the signature names, which is what gets started.
        let executable: URL
        let version: String
    }

    /// Passes the app only as it was released: nothing in it changed, signed
    /// by the expected developer, notarized, with exactly the expected
    /// entitlements, and able to run on this macOS.
    static func app(
        _ app: URL,
        _ identity: VPhoneLaunchpadUSBClientIdentity,
        system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
    ) throws -> Verified {
        // A link could be pointed at something else after the check.
        var status = stat()
        guard lstat(app.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else {
            throw VPhoneLaunchpadUSBClientProblem.unexpectedContent(app.path)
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
            throw VPhoneLaunchpadUSBClientProblem.untrusted(message(result))
        }
        let entitlements = information[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        guard Set(entitlements.keys) == identity.entitlements,
              identity.controllerEntitlement.map({ entitlements[$0] as? Bool == true }) ?? true
        else {
            throw VPhoneLaunchpadUSBClientProblem.wrongEntitlements(entitlements.keys.sorted())
        }
        if let minimum = properties["LSMinimumSystemVersion"] as? String, !supports(minimum, system: system) {
            throw VPhoneLaunchpadUSBClientProblem.needsNewerSystem(minimum)
        }
        return Verified(app: app, executable: executable, version: version)
    }

    /// The disk image before it is mounted.
    static func image(_ image: URL, _ identity: VPhoneLaunchpadUSBClientIdentity) throws {
        _ = try validated(image, requirement: identity.imageRequirement)
    }

    /// A process that was started but has not run yet, in case the file was
    /// replaced between its check and the start.
    static func process(_ pid: pid_t, _ identity: VPhoneLaunchpadUSBClientIdentity) throws {
        var code: SecCode?
        var result = SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code)
        if result == errSecSuccess, let code {
            result = try SecCodeCheckValidity(code, [], compiled(identity.requirement))
        }
        guard result == errSecSuccess else {
            throw VPhoneLaunchpadUSBClientProblem.untrusted(message(result))
        }
    }

    // MARK: - Security framework

    private static func validated(_ url: URL, requirement: String) throws -> SecStaticCode {
        let requirement = try compiled(requirement)
        var code: SecStaticCode?
        var result = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard result == errSecSuccess, let code else {
            throw VPhoneLaunchpadUSBClientProblem.untrusted(message(result))
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        result = SecStaticCodeCheckValidity(code, flags, requirement)
        guard result == errSecSuccess else {
            throw VPhoneLaunchpadUSBClientProblem.untrusted(message(result))
        }
        return code
    }

    private static func compiled(_ text: String) throws -> SecRequirement {
        var requirement: SecRequirement?
        let result = SecRequirementCreateWithString(text as CFString, [], &requirement)
        guard result == errSecSuccess, let requirement else {
            throw VPhoneLaunchpadUSBClientProblem.untrusted(message(result))
        }
        return requirement
    }

    private static func message(_ status: OSStatus) -> String {
        SecCopyErrorMessageString(status, nil) as String? ?? "\(status)"
    }

    static func supports(_ minimum: String, system: OperatingSystemVersion) -> Bool {
        let numbers = minimum.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
        return (numbers[0], numbers[1], numbers[2]) <= (system.majorVersion, system.minorVersion, system.patchVersion)
    }
}
