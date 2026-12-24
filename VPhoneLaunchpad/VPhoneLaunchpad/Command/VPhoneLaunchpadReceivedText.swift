import Foundation

/// Texts that reach Launchpad in English, in the user's language: the messages
/// of the privileged helper, and why `vphone-cli` calls a template outdated.
///
/// The helper runs as root, outside the user's session, and an installed one
/// can be older than this app. So they are translated when they arrive.
/// `Tests/TranslationTests.sh` compares the lists with the sources they are
/// from.
nonisolated enum VPhoneLaunchpadReceivedText {
    /// `message` in the user's language, with its paths, versions and names
    /// as they are. A text that is not listed stays as it came.
    static func translated(_ message: String) -> String {
        for format in helper + templates {
            if let values = values(in: message, of: format) {
                return String(format: Bundle.main.localizedString(forKey: format, value: nil, table: nil), arguments: values)
            }
        }
        return message
    }

    /// The text at each `%@` of `format`, or nil when `message` has another
    /// format.
    static func values(in message: String, of format: String) -> [String]? {
        let pattern = format.components(separatedBy: "%@").map(NSRegularExpression.escapedPattern(for:)).joined(separator: "(.*)")
        let expression = try? NSRegularExpression(pattern: "\\A" + pattern + "\\z", options: .dotMatchesLineSeparators)
        guard let match = expression?.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) else {
            return nil
        }
        return (1 ..< match.numberOfRanges).map { (message as NSString).substring(with: match.range(at: $0)) }
    }

    /// The first that fits counts, so the ones that begin with a value or end
    /// with a reason come last.
    static let helper = helperTexts("").map(\.key)
    static let templates = templateTexts("").map(\.key)

    // Resources, so that Xcode finds them for the string catalogue. Only their
    // keys are used.

    private static func helperTexts(_ value: String) -> [LocalizedStringResource] {
        [
            // Authorization
            "The helper's authorization rule has been changed. Reinstall the helper, then try again.",
            "The request did not include administrator authorization.",
            "The request's administrator authorization is not valid.",
            "Administrator authorization was canceled.",
            "This action needs an administrator. Enter an administrator's name and password, then try again.",

            // Core Bundle
            "VPhone.bundle \(value) is not supported. Use \(value).",
            "VPhone.bundle \(value) is not installed. Install it in Core Bundle, then try again.",
            "The published SHA-256 \"\(value)\" is not valid.",
            "The download does not match the published SHA-256. Download it again.",
            "The download does not contain VPhone.bundle. Download it again.",
            "VPhone.bundle is missing \(value). Download it again.",
            "VPhone.bundle version does not match \(value). Download it again.",
            "VPhone.bundle contains an unsafe file at \(value). Download it again.",
            "VPhone.bundle has an invalid code signature. Download it again.",
            "Unable to save the download. Try again.",
            "Unable to extract the downloaded archive. Download it again.",
            "Unable to install VPhone.bundle. Try again.",
            "Unable to read the code signature of \(value). Reinstall VPhone.bundle.",
            "Unable to verify \(value). Reinstall VPhone.bundle.",
            "\(value) was modified after installation. Reinstall VPhone.bundle.",
            "\"\(value)\" is not a valid bundle version.",
            "\(value) is not secure. It must be a folder owned by root that only root can modify.",

            // Firmware
            "A CFW install or environment update is already running on this machine. Wait for it to finish, then try again.",
            "Not enough free disk space to run this alongside the CFW installs or environment updates already running. Wait for them to finish or free up space, then try again.",
            "Unable to determine the VM library's volume.",
            "Unable to check permissions on the external volume root.",
            "The external volume root must be owned by root before CFW can use it for temporary files.",
            "The external volume root is writable by your account; refusing to place privileged CFW temporary files there.",
            "The CFW work directory on \(value) is not a real directory.",
            "Unable to create the CFW work directory on \(value): \(value)",
            "Unable to find the user account for the CFW request.",
            "\"\(value)\" is not a valid machine name.",
            "\(value) must be a root-owned private directory.",
            "\(value) must be a regular file, not a link.",

            // Library
            "Name at least one machine library.",
            "Too many machine libraries.",
            "The library path cannot include symbolic links.",
            "The library path \(value) must be an absolute path without . or .. components.",
            "The library folder \(value) does not exist.",
            "Unable to open the library folder \(value): \(value).",
            "macOS refused vphone-launchpad's helper access to \(value). A library on an external or network volume needs Full Disk Access for the helper: in System Settings > Privacy & Security > Full Disk Access, click +, press Command-Shift-G, enter \(value), then try again.",
            "\(value) is on a volume that ignores ownership. Select the volume in Finder, choose File > Get Info, turn off \"Ignore ownership on this volume\", run sudo chown -R \(value) \"\(value)\", then try again.",
            "\(value) is not owned by your user account.",
            "\(value) is not a folder, or is a symbolic link.",
            "\(value) is not a folder.",
            "Unable to find the user account with ID \(value).",

            // vphone-cli
            "Unable to release the DHCP leases (vphone-cli exited with \(value)).",
            "Unable to start vphone-cli. \(value)",
            "Unable to read \(value): \(value)",
        ]
    }

    /// `VPhoneMachineTemplateReason` in VPhoneCoreKit.
    private static func templateTexts(_ value: String) -> [LocalizedStringResource] {
        [
            "keyed by format \(value); this vphone-cli uses \(value)",
            "built by bundle series \(value); this vphone-cli is \(value)",
            "a create with the same options now resolves differently (\(value))",
            "its preset \(value) cannot be resolved by this vphone-cli",
            "boot-chain patches differ from its receipt: \(value)",
            "keyed by format \(value) without a setup boot; rebuild with this vphone-cli",
            "its preset \(value) cannot be resolved for iOS \(value) / cloudOS \(value)",
            "restore layout changed (revision \(value) to \(value)); rebuild with this vphone-cli",
            "built with newer bundle \(value); this vphone-cli is \(value)",
            "template bundle or patch plan cannot be read",
            "immutable restore patches differ from its receipt: \(value)",
            "missing FirmwareOriginals for \(value) needed to upgrade offline",
            "template key format \(value) to \(value)",
            "built with bundle \(value); current is \(value)",
            "patches changed on \(value): \(value)",
            "guest patches changed: \(value)",
        ]
    }
}
