import Foundation

// MARK: - Machine path

/// A machine's library root and name. Machines in two libraries may share a
/// name, so the pair, not the name, identifies a machine.
nonisolated struct VPhoneLaunchpadMachinePath: Hashable, Sendable {
    /// A canonical root, as `VPhoneMachineConsoleLog.canonical` makes it.
    let libraryRoot: String
    let name: String

    var url: URL {
        URL(fileURLWithPath: libraryRoot, isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }

    var libraryArguments: [String] {
        ["--library-root", libraryRoot]
    }
}

// MARK: - vm list / vm info

/// Mirrors `VPhoneBundleReport`, the JSON `vphone-cli vm list --json` and
/// `vm info --json` print.
nonisolated struct VPhoneLaunchpadMachine: Decodable, Hashable, Identifiable, Sendable {
    struct Network: Decodable, Hashable, Sendable {
        struct IPv4: Decodable, Hashable, Sendable {
            let address: String
            let prefixLength: Int
            let router: String?
            let dns: [String]?
        }

        struct PortForward: Decodable, Hashable, Sendable {
            let transport: String
            let hostAddress: String?
            let hostPort: Int
            let guestPort: Int

            private enum CodingKeys: String, CodingKey {
                case transport = "protocol"
                case hostAddress, hostPort, guestPort
            }

            /// The spelling `vm config --forward` takes.
            var argument: String {
                "\(transport):\(hostAddress ?? "127.0.0.1"):\(hostPort):\(guestPort)"
            }
        }

        let mode: String
        let macAddress: String
        /// Nil from a bundle older than fixed addresses, and when DHCP decides.
        let ipv4: IPv4?
        let portForwards: [PortForward]?
        /// The guest's mDNS name without `.local`; nil when not managed.
        let localHostName: String?
        /// False when the guest is not given this Mac's name locally.
        let resolvesMacName: Bool?
        /// False when this guest is isolated from other machines on its subnet.
        let reachesPeers: Bool?
    }

    struct OSVersion: Decodable, Hashable, Sendable {
        let version: String
        let build: String
    }

    struct RestoreInfo: Decodable, Hashable, Sendable {
        let ios: OSVersion
        let cloudOS: OSVersion
        let variant: String?
        let device: String?
    }

    let name: String
    let cpuCount: Int
    let memoryMB: Int
    let diskSizeBytes: Int64
    let network: Network
    let restoreInfo: RestoreInfo?
    /// `false` when the last CFW install did not finish, `nil` when unknown.
    let customFirmwareInstalled: Bool?
    let udid: String?
    /// Whether vphone-hv unlocks the guest each time it starts. Nil from a
    /// bundle older than the setting.
    let unlocksAtStartup: Bool?
    /// Whether vphone-hv forwards the Mac's location to the guest. Nil from a
    /// bundle older than the setting.
    let syncsHostLocation: Bool?
    /// The template the machine was cloned from, or nil.
    let template: String?
    /// How `template` stands to the template with that identifier now:
    /// `current`, `earlierBuild` or `deleted`. `vphone-cli` decides it
    /// (`VPhoneMachineTemplateSource.isClone(of:)`), so Launchpad never reads
    /// the template records itself. A String, so a value this Launchpad
    /// does not know leaves the row out rather than failing the list.
    let templateMatch: String?
    /// The library `vm list` was run on. Not part of the JSON.
    var libraryRoot = ""
    /// The guest's product type, such as iPad16,1, read by the library from
    /// the machine folder. Not part of the JSON: `restoreInfo.device` is the
    /// restore identity's model, the same for every guest.
    var guestProductType: String?

    private enum CodingKeys: String, CodingKey {
        case name, cpuCount, memoryMB, diskSizeBytes, network, restoreInfo, customFirmwareInstalled, udid, unlocksAtStartup,
             syncsHostLocation, template, templateMatch
    }

    /// Read from disk at launch time rather than from the last `vm list`, so a
    /// machine that was just installed is not refused on stale data. Mirrors
    /// `vm launch`: restore-info.json with no variant is an unfinished install.
    static func customFirmwareIncomplete(at path: VPhoneLaunchpadMachinePath) -> Bool {
        let file = path.url.appendingPathComponent("restore-info.json")
        guard let data = try? Data(contentsOf: file),
              let info = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        return info["variant"] == nil
    }

    static func hasRemoteDisk(at path: VPhoneLaunchpadMachinePath) -> Bool {
        let manifest = NSDictionary(contentsOf: path.url.appendingPathComponent("config.plist"))
        return (manifest?["diskImage"] as? String)?.contains("://") == true
    }

    /// The inspector's Template row: nil for a machine not cloned from a
    /// template, or when the bundle did not say how it matches.
    var templateOrigin: VPhoneLaunchpadTemplateOrigin? {
        guard let template, let match = templateMatch.flatMap(VPhoneLaunchpadTemplateOrigin.Match.init(rawValue:)) else {
            return nil
        }
        return VPhoneLaunchpadTemplateOrigin(identifier: template, match: match)
    }

    var path: VPhoneLaunchpadMachinePath {
        VPhoneLaunchpadMachinePath(libraryRoot: libraryRoot, name: name)
    }

    var id: VPhoneLaunchpadMachinePath {
        path
    }

    /// The table's iOS sort key; a machine not yet restored sorts first.
    var iosVersion: String {
        restoreInfo?.ios.version ?? ""
    }

    /// True for an iPad guest.
    var isPad: Bool {
        guestProductType?.hasPrefix("iPad") == true
    }

    /// True for an Apple TV guest.
    var isAppleTV: Bool {
        guestProductType?.hasPrefix("AppleTV") == true
    }

    var isHomeView: Bool {
        guestProductType?.hasPrefix("HomeAccessory") == true
    }

    var isHomePod: Bool {
        guestProductType?.hasPrefix("AudioAccessory") == true
    }

    var isWatch: Bool {
        guestProductType?.hasPrefix("Watch") == true
    }

    /// The guest OS name, including accessory and watch guests.
    var osName: String {
        if guestProductType?.hasPrefix("RealityDevice") == true {
            return "visionOS"
        }
        return isHomeView ? "HomeView Software" : isHomePod ? "HomePod Software" : isWatch ? "watchOS" : isAppleTV ? "tvOS" : isPad ? "iPadOS" : "iOS"
    }

    /// Apple TV, HomePod and HomeView guests run the tvOS build of vphoned,
    /// as `VPhoneGuestDevice.Family.usesTVOS` groups them.
    static func usesTVOS(_ productType: String?) -> Bool {
        guard let productType else { return false }
        return ["AppleTV", "AudioAccessory", "HomeAccessory"].contains { productType.hasPrefix($0) }
    }

    static func requiresStandaloneRestore(for productType: String?) -> Bool {
        guard let productType else { return false }
        return ["AppleTV", "AudioAccessory", "HomeAccessory", "RealityDevice"].contains {
            productType.hasPrefix($0)
        }
    }

    /// config.plist's `guestProductType`, else the product type in the name
    /// of the restore tree `fw prepare` keeps in `FirmwareOriginals`
    /// (`iPhone17,3_…_Restore`, or `iPhoneOS_iPad16,1_…_Restore` for an iPad
    /// and `iPhoneOS_RealityDevice14,1_…_Restore` for an Apple Vision Pro),
    /// for configs written before the key.
    static func guestProductType(in folder: URL) -> String? {
        let config = NSDictionary(contentsOf: folder.appendingPathComponent("config.plist"))
        if let type = config?["guestProductType"] as? String {
            return type
        }
        let originals = folder.appendingPathComponent("FirmwareOriginals", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: originals.path)) ?? []
        for name in names.sorted() where name.hasSuffix("_Restore") {
            if let type = name.split(separator: "_").first(where: { $0.wholeMatch(of: /(iPhone|iPad|AppleTV|AudioAccessory|HomeAccessory|Watch|RealityDevice)\d+,\d+/) != nil }) {
                return String(type)
            }
        }
        return nil
    }

    var networkDescription: String {
        switch network.mode {
        case "nat": String(localized: "NAT")
        case "tunnel": String(localized: "Tunnel")
        case "hostOnly": String(localized: "Host only")
        default: String(localized: "None")
        }
    }

    /// The fixed address, or nil when DHCP decides.
    var addressDescription: String? {
        network.ipv4.map { "\($0.address)/\($0.prefixLength)" }
    }
}

/// The template a machine was cloned from, as `vm list --json` reports it
/// (`template` and `templateMatch`).
///
/// The identifier names a key, and a template deleted and built again gets
/// the same one, but a clone of the earlier build shares no block and no key
/// with the new template. Which of the two a machine came from is
/// `vphone-cli`'s call (`VPhoneMachineTemplateSource.isClone(of:)`), made
/// from `TemplateSource.plist` and `Template.plist`, which Launchpad does not
/// read.
nonisolated struct VPhoneLaunchpadTemplateOrigin: Hashable, Sendable {
    /// `VPhoneMachineTemplateMatch`.
    enum Match: String, Hashable, Sendable {
        /// Cloned from the template that has the identifier now.
        case current
        /// Cloned from an earlier build with the same key, since deleted.
        case earlierBuild
        /// No template has the identifier now.
        case deleted
    }

    let identifier: String
    let match: Match
}

// MARK: - fw catalog

/// Mirrors `VPhoneFirmwareCatalogReport` from `vphone-cli fw catalog --json`.
nonisolated struct VPhoneLaunchpadFirmwareCatalog: Decodable, Sendable {
    struct Image: Decodable, Hashable, Sendable {
        let name: String
        let url: String
        /// The build, from a bundle that knows `url`'s name does not carry it.
        var build: String?
        /// The files the firmware needs in the IPSW cache, relative to it, from
        /// a bundle that lists them: an OTA and the IPSW it is restored over.
        var files: [String]?

        /// The build in parentheses at the end of the name
        /// (`cloudOS 26.5 (23F75)`), or nil.
        var buildInName: String? {
            guard name.hasSuffix(")"), let open = name.lastIndex(of: "(") else {
                return nil
            }
            let build = name[name.index(after: open) ..< name.index(before: name.endIndex)]
            return build.isEmpty ? nil : String(build)
        }

        /// The major version in the name: 27 for `iOS 27.2`, `iOS 27 beta 3`
        /// or `cloudOS 27.2 (24B115)`.
        var majorVersion: Int? {
            name.split(separator: " ").first { $0.first?.isNumber == true }
                .flatMap { $0.split(separator: ".").first }
                .flatMap { Int($0) }
        }
    }

    /// `VPhoneCreationSpace`, in GB.
    struct Space: Decodable, Hashable, Sendable {
        let ipswGB: Int
        let otaGB: Int
        let cloudOSGB: Int
        let buildGB: Int
        let restoredSystemBuildGB: Int

        /// For a bundle before 3.3.3, whose `cfw install` asks for 50 GiB: the
        /// sizes of an iPhone, the largest guest but for Apple Vision Pro. The
        /// `minimal` preset never asked for that space, but its `fw patch` held the
        /// merged system image twice.
        static let older = Space(ipswGB: 14, otaGB: 0, cloudOSGB: 2, buildGB: 80, restoredSystemBuildGB: 71)
    }

    struct Pairing: Decodable, Hashable, Identifiable, Sendable {
        let ios: Image
        let recommendedCloudOS: Image
        /// The release's own cloudOS, on the research board, from a bundle that
        /// links its kernelcache mix (`fw kernelcache`).
        var matchingCloudOS: Image?
        /// The disk space a creation takes, from a bundle that says it.
        var space: Space?

        var id: String {
            ios.url
        }

        /// Every cloudOS the pairing names: the recommended one, then the
        /// release's own.
        var cloudOSImages: [Image] {
            [recommendedCloudOS] + (matchingCloudOS.map { [$0] } ?? [])
        }

        /// Whether a new machine gets the release's own cloudOS unless told
        /// otherwise: only for a preset that restores a resealed system onto
        /// a stock kernel (`minimal`), which `fw prepare` refuses for iOS 27
        /// on a cloudOS 26 kernel. Everything else stays on the recommended
        /// cloudOS 26.4, whose kernel `standard` patches for 27.x and which
        /// needs no kernelcache rebuild.
        func defaultsToOwnCloudOS(restoredSystem: Bool) -> Bool {
            matchingCloudOS != nil && needsCloudOS27(restoredSystem: restoredSystem)
        }

        /// Whether `fw prepare` refuses this release on a cloudOS 26 kernel:
        /// `minimal` (a resealed system on a stock kernel) on iOS or iPadOS 27
        /// and later (`FirmwareRestoreImagePatchSet.cloudOSRefusal`). iPhone
        /// and iPad only, as there. The refusal looks at the cryptex merge
        /// patch itself, so a preset with the restore image patch set but that
        /// patch blocked counts here without being refused.
        func needsCloudOS27(restoredSystem: Bool) -> Bool {
            restoredSystem && (ios.name.hasPrefix("iOS ") || ios.name.hasPrefix("iPadOS "))
                && (ios.majorVersion ?? 0) >= 27
        }

        /// The cloudOS a new machine gets unless told otherwise
        /// (``defaultsToOwnCloudOS(restoredSystem:)``).
        func defaultCloudOS(restoredSystem: Bool) -> Image {
            defaultsToOwnCloudOS(restoredSystem: restoredSystem) ? matchingCloudOS ?? recommendedCloudOS : recommendedCloudOS
        }

        /// The build the bundle gives, else the one from an IPSW name such as
        /// `iPhone17,3_27.0_24A435_Restore.ipsw` or
        /// `iPad_Pro_M4_27.0.1_24A446_Restore.ipsw`: the field before `Restore`.
        var build: String {
            if let build = ios.build {
                return build
            }
            let fields = (ios.url as NSString).lastPathComponent.split(separator: "_")
            return fields.count >= 4 ? String(fields[fields.count - 2]) : ""
        }

        var isBeta: Bool {
            ios.name.localizedCaseInsensitiveContains("beta")
        }
    }

    /// One guest device and its pairings, oldest first.
    struct Device: Decodable, Hashable, Identifiable, Sendable {
        /// The product type `fw prepare --device` takes.
        let productType: String
        let name: String
        /// The guest family identifier, including homePod and watch.
        let family: String
        let pairings: [Pairing]

        var id: String {
            productType
        }

        var isPad: Bool {
            family == "iPad"
        }

        var isAppleTV: Bool {
            family == "appleTV"
        }

        var isWatch: Bool {
            family == "watch"
        }

        var isHomeView: Bool {
            family == "homeView"
        }

        var isHomePod: Bool {
            family == "homePod"
        }

        var isVision: Bool {
            family == "vision"
        }

        /// These guests restore independently of the iOS setup workflow.
        var requiresStandaloneRestore: Bool {
            isAppleTV || isHomePod || isHomeView || isVision
        }

        /// The system its IPSWs install.
        var osName: String {
            if isVision { return "visionOS" }
            return isHomeView ? "HomeView Software" : isHomePod ? "HomePod Software" : isWatch ? "watchOS" : isAppleTV ? "tvOS" : isPad ? "iPadOS" : "iOS"
        }

        /// The name with its product type, `iPhone 16 (iPhone17,3)`: Launchpad
        /// showed only the product type before, which reads as iPhone 17.
        var detailedName: String {
            name == productType ? name : "\(name) (\(productType))"
        }

        /// The newest release, or the newest build when every one is a beta.
        var defaultPairing: Pairing? {
            pairings.last { !$0.isBeta } ?? pairings.last
        }
    }

    /// The iPhone the `pairings` list is for.
    let device: String
    let pairings: [Pairing]
    /// Every guest device, from a bundle with iPad guests; nil before.
    let devices: [Device]?

    /// The guest devices, or the iPhone alone from a bundle without `devices`.
    var guests: [Device] {
        devices ?? [Device(productType: device, name: device, family: "iPhone", pairings: pairings)]
    }
}
