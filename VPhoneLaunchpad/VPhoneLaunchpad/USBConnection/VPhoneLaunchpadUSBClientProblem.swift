import Foundation

/// Why the USB client could not be downloaded, checked, installed or started.
nonisolated enum VPhoneLaunchpadUSBClientProblem: Error, Equatable {
    case offline(String)
    case refused(status: Int)
    /// The download ended early or went on past the release's size.
    case wrongSize(expected: Int64, received: Int64)
    case wrongDigest(expected: String, received: String)
    /// The image, or the app in it, is not what the release contains.
    case unexpectedContent(String)
    /// The signature is broken, by somebody else, or not notarized.
    case untrusted(String)
    case wrongEntitlements([String])
    case needsNewerSystem(String)
    case unableToInstall(String)

    /// What the user is told, with the details under it.
    var presented: VPhoneLaunchpadError {
        switch self {
        case let .offline(reason):
            VPhoneLaunchpadError(
                String(localized: "Unable to download the USB client. Check your connection and try again."),
                detail: reason,
            )
        case let .refused(status):
            VPhoneLaunchpadError(
                String(localized: "GitHub did not provide the USB client. Try again later."),
                detail: "HTTP \(status)",
            )
        case let .wrongSize(expected, received):
            VPhoneLaunchpadError(
                String(localized: "The download is incomplete or is not the expected file. Try again."),
                detail: String(localized: "Expected \(expected) bytes\nReceived \(received) bytes"),
            )
        case let .wrongDigest(expected, received):
            VPhoneLaunchpadError(
                String(localized: "The download is not the file this version of Launchpad expects. Nothing was installed."),
                detail: String(localized: "Expected \(expected)\nReceived \(received)"),
            )
        case let .unexpectedContent(reason):
            VPhoneLaunchpadError(
                String(localized: "The download has unexpected contents. Nothing was installed."),
                detail: reason,
            )
        case let .untrusted(reason):
            VPhoneLaunchpadError(
                String(localized: "The USB client’s signature could not be verified, so it was not used."),
                detail: reason,
            )
        case let .wrongEntitlements(found):
            VPhoneLaunchpadError(
                String(localized: "The USB client’s signature could not be verified, so it was not used."),
                detail: found.joined(separator: "\n"),
            )
        case let .needsNewerSystem(version):
            VPhoneLaunchpadError(String(localized: "The USB client needs macOS \(version) or later."))
        case let .unableToInstall(reason):
            VPhoneLaunchpadError(String(localized: "Unable to install the USB client. Try again."), detail: reason)
        }
    }
}
