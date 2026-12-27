import Foundation

// MARK: - VPhoneGuestLaunchError

public enum VPhoneGuestLaunchError: Error, CustomStringConvertible {
    case missingCompanion(name: String, expectedAt: URL)
    case missingEntitlements(guest: URL)

    public var description: String {
        switch self {
        case let .missingCompanion(name, url):
            """
            \(name) not found at \(url.path). The app bundle is incomplete. Rebuild the VPhone scheme in Xcode.
            """

        case let .missingEntitlements(guest):
            """
            \(guest.lastPathComponent) at \(guest.path) is missing the public com.apple.security.hypervisor entitlement.
            Rebuild the VPhone scheme in Xcode (or run `make -C VPhoneHypervisor`) to sign this binary.
            """
        }
    }
}

// MARK: - VPhoneGuestLaunchPlanner

/// Decides, once, whether a guest can be started at all, then hands out the
/// concrete command for each boot.
///
/// The guest runs in `vphone-hv`, which carries the public
/// `com.apple.security.hypervisor` entitlement and nothing else; `vphone-cli`
/// carries none. A `vphone-hv` that is missing, or was rebuilt without its
/// signature (`swift test -c release` can replace a signed binary with its
/// linker-signed build, which answers `--help` but cannot create a VM), is
/// reported here, before anything boots.
///
/// It is a value rather than a set of static calls because `vm create` boots
/// the guest more than once, and checking the binary once per boot would be
/// wasteful.
public struct VPhoneGuestLaunchPlanner: Sendable {
    /// The VM process, shipped beside `vphone-cli`.
    public static let executableName = "vphone-hv"

    /// The guest binary. Host preflight checks this, because this is the
    /// binary that has to carry the entitlement.
    public let guestExecutable: URL

    public init() throws {
        try self.init(executable: VPhoneResources.siblingExecutable(Self.executableName))
    }

    /// Use a trusted file URL for `vphone-hv` when it lives outside the
    /// caller's executable directory. The same entitlement check applies.
    public init(executable: URL) throws {
        guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw VPhoneGuestLaunchError.missingCompanion(
                name: Self.executableName,
                expectedAt: executable,
            )
        }
        guard try Self.hasHypervisorEntitlement(executable) else {
            throw VPhoneGuestLaunchError.missingEntitlements(guest: executable)
        }
        guestExecutable = executable
    }

    /// The command to spawn for one boot.
    public func plan(_ arguments: [String]) -> (executable: URL, arguments: [String]) {
        (guestExecutable, arguments)
    }

    /// Run a guest to completion and return its exit status.
    ///
    /// stdio is inherited so the guest's serial output streams straight to the
    /// terminal, and the child is placed in the terminal's foreground group so
    /// that Ctrl-C behaves normally.
    @discardableResult
    public func run(
        _ arguments: [String],
        cwd: URL? = nil,
        inheritedFileDescriptors: [Int32] = [],
    ) throws -> Int32 {
        let (exe, args) = plan(arguments)
        return try VPhoneProcessRunner.runForeground(
            exe,
            args,
            cwd: cwd,
            inheritedFileDescriptors: inheritedFileDescriptors,
        )
    }

    // MARK: - Signature

    private static func hasHypervisorEntitlement(_ binary: URL) throws -> Bool {
        let result = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            ["-d", "--entitlements", "-", "--xml", binary.path],
        )
        guard result.succeeded,
              let plist = try? PropertyListSerialization.propertyList(
                  from: Data(result.stdout.utf8),
                  format: nil,
              ) as? [String: Any]
        else { return false }
        return plist["com.apple.security.hypervisor"] as? Bool == true
    }
}
