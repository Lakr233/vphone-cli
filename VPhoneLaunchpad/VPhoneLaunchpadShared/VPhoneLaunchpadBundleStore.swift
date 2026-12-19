import Foundation

// MARK: - Layout

/// The root-owned store that holds installed VPhone.bundle versions. Only the
/// helper writes here; the app and every child it starts only read. That is
/// what lets the helper run `vphone-cli` from the store as root: nobody but
/// root can swap the binary between verification and execution.
nonisolated enum VPhoneLaunchpadBundleStore {
    static let root = URL(
        fileURLWithPath: "/Library/Application Support/vphone-launchpad/Bundles",
        isDirectory: true,
    )

    static func directory(version: String) -> URL {
        root.appendingPathComponent(version, isDirectory: true)
    }

    static func bundle(version: String) -> URL {
        directory(version: version).appendingPathComponent("VPhone.bundle", isDirectory: true)
    }

    static func executable(version: String, named name: String) -> URL {
        bundle(version: version).appendingPathComponent("Contents/MacOS/\(name)")
    }

    static func receipt(version: String) -> URL {
        directory(version: version).appendingPathComponent("receipt.json")
    }

    /// The Mach-O files whose cdhash the receipt records at install time and
    /// the helper checks again before running anything as root.
    static let pinnedExecutables = ["vphone-cli", "vphone-vm"]

    /// Executables introduced in newer bundle series (e.g. `vphone-hv` in
    /// 2.21+) that are pinned in the receipt whenever present in the bundle,
    /// without rejecting older compatible bundles.
    static let optionalPinnedExecutables = ["vphone-hv"]
}

// MARK: - Receipt

/// Written by the helper next to each installed bundle.
nonisolated struct VPhoneLaunchpadBundleReceipt: Codable, Equatable, Sendable {
    let version: String
    let sha256: String
    let installedAt: Date
    /// Executable name to hex cdhash.
    let cdhashes: [String: String]

    static func load(version: String) -> VPhoneLaunchpadBundleReceipt? {
        guard let data = try? Data(contentsOf: VPhoneLaunchpadBundleStore.receipt(version: version)) else {
            return nil
        }
        return try? decoder.decode(Self.self, from: data)
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

// MARK: - Argument validation

/// Shapes both sides accept for names that end up in paths or argv. The app
/// checks them to give an early message; the helper checks them because it
/// must not trust the app.
nonisolated enum VPhoneLaunchpadNames {
    /// The bundle series this Launchpad drives: the first two numbers of its
    /// own version, which both the app and the helper carry as
    /// `CFBundleShortVersionString` (`MARKETING_VERSION` in
    /// `Configuration/Version.xcconfig`). Launchpad 3.0.y drives every
    /// VPhone.bundle 3.0.x and no other series, older or newer. Patch
    /// releases within a series stay interchangeable in both directions; a
    /// change Launchpad relies on starts a new series on both sides.
    /// Series 3.0: `vphone-hv` is the default backend and creation runs under
    /// Full SIP; a 2.x bundle would create PV=3 machines.
    /// A build without a readable version drives nothing.
    static let bundleSeries: Series? = series(of: Bundle.main.object(
        forInfoDictionaryKey: "CFBundleShortVersionString",
    ) as? String ?? "")

    /// What messages print for the supported versions, such as `3.0.x`.
    static var supportedBundleVersions: String {
        bundleSeries.map { "\($0.major).\($0.minor).x" } ?? "?"
    }

    struct Series: Equatable, Sendable {
        let major: Int
        let minor: Int
    }

    /// The series of a plain `major.minor.patch` version.
    static func series(of version: String) -> Series? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let major = Int(parts[0]), let minor = Int(parts[1]), Int(parts[2]) != nil
        else { return nil }
        return Series(major: major, minor: minor)
    }

    static func isValidVersion(_ value: String) -> Bool {
        matches(value, "^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$") && !value.contains("..")
    }

    /// The bundle's own version inside a store name. Builds that are not
    /// releases carry a suffix: `-local.<build>` for one made on this Mac
    /// (`-local` alone before builds were told apart), and `-ci.<commit>`
    /// for a GitHub Actions artifact.
    static func bundleVersion(of value: String) -> String {
        for pattern in [localSuffixPattern, "-ci\\.[0-9a-f]{7,40}$"] {
            if let suffix = value.range(of: pattern, options: .regularExpression) {
                return String(value[..<suffix.lowerBound])
            }
        }
        return value
    }

    /// `-local` followed by an optional build identifier. Each local build is
    /// stored under its own name, so two builds of one version can be
    /// installed side by side and machines can stay on either.
    private static let localSuffixPattern = "-local(\\.[0-9a-f]{8,64})?$"

    static func isLocalBuild(_ value: String) -> Bool {
        value.range(of: localSuffixPattern, options: .regularExpression) != nil
    }

    /// A store name or release tag whose version is in `series`, this
    /// Launchpad's own unless a test passes another.
    static func isCompatibleBundleVersion(_ value: String, series: Series? = bundleSeries) -> Bool {
        guard isValidVersion(value), let series else { return false }
        return Self.series(of: bundleVersion(of: value)) == series
    }

    static func isValidMachineName(_ value: String) -> Bool {
        matches(value, "^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$") && !value.contains("..")
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }
}
