import Foundation

// MARK: - VPhoneFirmwarePairing

/// A known restore-IPSW ↔ cloudOS pairing for one guest device, with friendly
/// names for prompts and the direct download URLs `fw prepare` consumes.
public struct VPhoneFirmwarePairing: Sendable, Equatable {
    /// The guest's product type: `iPhone17,3`, or the iPad model `fw prepare
    /// --device` picks from an IPSW that covers several.
    public let device: String
    public let iosName: String
    public let iosURL: String
    public let cloudosName: String
    public let cloudosURL: String

    public init(
        device: String = VPhoneFirmwareCatalog.device,
        iosName: String,
        iosURL: String,
        cloudosName: String,
        cloudosURL: String,
    ) {
        self.device = device
        self.iosName = iosName
        self.iosURL = iosURL
        self.cloudosName = cloudosName
        self.cloudosURL = cloudosURL
    }
}

public extension VPhoneFirmwarePairing {
    /// The release's own cloudOS, where the research board stands in for
    /// vphone600: the newest of its major version that is not newer. Nil when
    /// there is none. iPhone only: every other guest has just the one cloudOS
    /// recommended for it.
    var matchingCloudOS: VPhoneCloudOSOption? {
        guard VPhoneGuestDevice.named(device)?.family == .iPhone,
              let version = iosName.split(separator: " ").last
        else { return nil }
        return VPhoneFirmwareCatalog.researchBoardCloudOS(forVersion: String(version))
    }
}

// MARK: - VPhoneCloudOSOption

public struct VPhoneCloudOSOption: Sendable, Equatable {
    public let name: String
    public let url: String
    public init(name: String, url: String) {
        self.name = name; self.url = url
    }
}

// MARK: - VPhoneResearchBoardCloudOS

/// A cloudOS release with only the research board (vresearch101ap) that has
/// kernelcache recipes (`kernelcache_recipes/bases`). A guest on it boots that
/// release's kernel, rebuilt with the vphone600 kexts.
struct VPhoneResearchBoardCloudOS: Sendable {
    let version: String
    let option: VPhoneCloudOSOption
    /// The families with a recipe of their own here (`guest` in its manifest),
    /// which links their own system's kexts. The other families share the
    /// iPhone's recipe, which every entry has. A test compares both with the
    /// manifests.
    let ownRecipes: Set<VPhoneGuestDevice.Family>
}

// MARK: - VPhoneOTARelease

/// A full OTA update for a release without its own IPSW. `fw prepare`
/// restores the base device's IPSW of `baseVersion` and takes this device's
/// device tree and userland from the OTA (`VPhoneGuestDevice.otaRestoreBase`).
public struct VPhoneOTARelease: Sendable, Equatable {
    public let productType: String
    public let version: String
    public let build: String
    public let url: String
    /// The `.aea` file's length, which a cached copy must have.
    public let size: Int64
    /// The AEA archive's symmetric key, base64, from AppleDB or Pallas; nil
    /// for an unencrypted ZIP OTA.
    public let key: String?
    /// The version of the base device's IPSW the OTA is restored over. The
    /// same as `version` while the base still gets releases; a later OTA goes
    /// over the base's last one, since only the userland is taken from it.
    public let baseVersion: String
    /// The oldest macOS whose libcompression unpacks the payload: the 27
    /// releases compress their chunks with LZRAVEN (`pbzm`), which macOS 27
    /// added. Nil when every supported host unpacks it.
    public let minimumHostMacOS: Int?

    public init(
        productType: String,
        version: String,
        build: String,
        url: String,
        size: Int64,
        key: String? = nil,
        baseVersion: String? = nil,
        minimumHostMacOS: Int? = nil,
    ) {
        self.productType = productType
        self.version = version
        self.build = build
        self.url = url
        self.size = size
        self.key = key
        self.baseVersion = baseVersion ?? version
        self.minimumHostMacOS = minimumHostMacOS
    }

    /// The major version of the macOS this process runs on.
    public static var hostMacOS: Int {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    }

    /// The macOS this process runs on, as `major.minor`.
    public static var hostMacOSVersion: String {
        let host = ProcessInfo.processInfo.operatingSystemVersion
        return "\(host.majorVersion).\(host.minorVersion)"
    }

    /// The first macOS whose libcompression decodes LZRAVEN (`pbzm`), the
    /// compression of the 27-series OTAs' payload.
    public static let lzravenMinimumMacOS = 27

    /// Whether a Mac running `hostMacOS` unpacks the payload.
    public func unpacks(onMacOS hostMacOS: Int = Self.hostMacOS) -> Bool {
        minimumHostMacOS.map { hostMacOS >= $0 } ?? true
    }

    /// Refuses this OTA on a Mac that cannot unpack it, before anything is
    /// downloaded or restored for it.
    public func checkHost() throws {
        guard let minimumHostMacOS, !unpacks() else { return }
        let name = VPhoneGuestDevice.named(productType)?.family.osName ?? productType
        throw VPhoneOTAHostError(
            message: "\(name) \(version) (\(build)) compresses its userland with LZRAVEN, which macOS \(minimumHostMacOS) and later unpack; "
                + "this Mac runs macOS \(Self.hostMacOSVersion). Choose an earlier release, or create this machine on macOS \(minimumHostMacOS) or later.",
        )
    }

    /// The IPSW cache's folder for OTAs.
    public static let cacheDirectoryName = "ota"

    /// The name the IPSW cache keeps it under, in its `ota` folder.
    public var fileName: String {
        "\(productType)_\(version)_\(build)_OTA.\(URL(string: url)?.pathExtension.lowercased() == "zip" ? "zip" : "aea")"
    }
}

/// An OTA this Mac cannot unpack.
public struct VPhoneOTAHostError: Error, LocalizedError {
    public let message: String
    public var errorDescription: String? {
        message
    }
}

// MARK: - VPhoneFirmwareCatalog

/// The known downloadable restore/cloudOS pairings, per guest device. Prompts
/// show the friendly `iosName`/`cloudosName`; selection resolves to the URLs.
public enum VPhoneFirmwareCatalog {
    /// The iPhone model every iPhone pairing targets, and the device a catalog
    /// lookup without one means.
    public static let device = "iPhone17,3"

    // cloudOS images (one per major); referenced by multiple iPhone builds.
    // cloud264 is the 26.4 beta (23E5207q), the last cloudOS with vphone600ap:
    // every release from 26.4 (23E244) to 26.7 (23H20) has only vresearch101ap,
    // so newer builds keep pairing with it.
    static let cloud261 = "https://updates.cdn-apple.com/private-cloud-compute/399b664dd623358c3de118ffc114e42dcd51c9309e751d43bc949b98f4e31349"
    static let cloud262 = "https://updates.cdn-apple.com/private-cloud-compute/0cb00f22e0f7a8b33995b49b2bdca77f781ed6093a09c570ac21b0f012bab908"
    static let cloud263 = "https://updates.cdn-apple.com/private-cloud-compute/edc92b58ab7e2f207a6407fd0a0e1a60f7d43bf9d93325bf6d3db3e154ee5525"
    static let cloud264 = "https://updates.cdn-apple.com/private-cloud-compute/c0ecdb4b310cf5239ab2b248dd3098eec297dc5aa3bbe6ada27273262b0b8b64"
    // cloud272 is the 27.2 seed (24B115) research board cloudOS. Its kernel registers
    // decmpfs type 16 (LZ4), which iOS 27 writes and the 26.4 kernel cannot open.
    static let cloud272 = "https://updates.cdn-apple.com/private-cloud-compute/b89f64746b914cd641d7d6906c21fbd3a1e932953d7e09ac583c643503bb4056"

    /// The cloudOS releases with vphone600 components, oldest first. Their
    /// kernel boots as shipped, without a kernelcache rebuild.
    static let vphone600CloudOS: [(version: String, option: VPhoneCloudOSOption)] = [
        ("26.1", .init(name: "cloudOS 26.1", url: cloud261)),
        ("26.2", .init(name: "cloudOS 26.2", url: cloud262)),
        ("26.3", .init(name: "cloudOS 26.3", url: cloud263)),
        ("26.4", .init(name: "cloudOS 26.4", url: cloud264)),
    ]

    /// The cloudOS releases with only the research board, oldest first. `fw
    /// kernelcache` links their kernelcache. To offer a new one, add its recipes
    /// and its entry here: the pairings follow.
    static let researchBoardCloudOS: [VPhoneResearchBoardCloudOS] = [
        .init(
            version: "26.4",
            option: .init(name: "cloudOS 26.4 (23E244)", url: "https://updates.cdn-apple.com/private-cloud-compute/6acb7959507f25a76753f5a08ee39f09671486eb7619367e42dc1869bd779035"),
            ownRecipes: [.watch],
        ),
        .init(
            version: "26.5",
            option: .init(name: "cloudOS 26.5 (23F75)", url: "https://updates.cdn-apple.com/private-cloud-compute/602f1132456a1323ac145ea13828c3ca72845259b50f99af1cef8329d5e25748"),
            ownRecipes: [.homePod],
        ),
        .init(
            version: "26.6",
            option: .init(name: "cloudOS 26.6 (23G71)", url: "https://updates.cdn-apple.com/private-cloud-compute/bdad1f912196b6c5fe9342e0bdee8768c7f5bb366cb0dde007f5c28c5d148042"),
            ownRecipes: [],
        ),
        .init(
            version: "26.7",
            option: .init(name: "cloudOS 26.7 (23H20)", url: "https://updates.cdn-apple.com/private-cloud-compute/46960a4703ec9b2a81df524d639ea9fe55b30e04f6cf7e21518c2049659509a7"),
            ownRecipes: [],
        ),
        // The 27.2 seed (24B115); its research board kernel is built with the macOS 27 toolchain.
        .init(
            version: "27.2",
            option: .init(name: "cloudOS 27.2 (24B115)", url: cloud272),
            ownRecipes: [.watch],
        ),
    ]

    /// The newest research board cloudOS an iPhone of this release can run on:
    /// of the release's major version, not newer than it, with a recipe.
    /// Launchpad takes it for `minimal` on iOS 27 and later, which `fw prepare`
    /// refuses on a cloudOS 26 kernel (`FirmwareRestoreImagePatchSet.cloudOSRefusal`);
    /// `vphone-cli vm create` keeps the recommendation.
    public static func researchBoardCloudOS(forVersion version: String) -> VPhoneCloudOSOption? {
        researchBoardCloudOS(for: .iPhone, version: version)
    }

    /// The newest research board cloudOS whose kernel serves a guest of `family`
    /// and `version`: of the guest's major version, not newer than the guest, and
    /// with a kernelcache recipe that fits. An iOS 27 userland does not boot on a
    /// stock cloudOS 26 kernel, so another major version is no candidate.
    static func researchBoardCloudOS(for family: VPhoneGuestDevice.Family, version: String) -> VPhoneCloudOSOption? {
        // A family with a recipe of its own boots no other.
        let needsOwn = hasOwnRecipe(family)
        return researchBoardCloudOS.last {
            isRelease($0.version, ofMajorAndNotNewerThan: version) && (!needsOwn || $0.ownRecipes.contains(family))
        }?.option
    }

    /// Whether `family` boots only a kernel linked with its own system's kexts.
    static func hasOwnRecipe(_ family: VPhoneGuestDevice.Family) -> Bool {
        researchBoardCloudOS.contains { $0.ownRecipes.contains(family) }
    }

    private static func majorVersion(_ version: String) -> Int? {
        version.split(separator: ".").first.flatMap { Int($0) }
    }

    private static func isRelease(_ candidate: String, ofMajorAndNotNewerThan version: String) -> Bool {
        guard let major = majorVersion(candidate), major == majorVersion(version) else { return false }
        return VPhoneFirmwareIndex.compareVersions(candidate, version) != .orderedDescending
    }

    /// The iPhone17,3 pairings, oldest first. Launchpad offers the last one by
    /// default, so the newest release stays last.
    public static let pairings: [VPhoneFirmwarePairing] = [
        .init(iosName: "iOS 18.6.2", iosURL: "https://updates.cdn-apple.com/2025SummerFCS/fullrestores/093-20738/98758B5A-311E-4538-B365-FEE3D8792CDF/iPhone17,3_18.6.2_22G100_Restore.ipsw", cloudosName: "cloudOS 26.1", cloudosURL: cloud261),
        .init(iosName: "iOS 26.0", iosURL: "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-40775/B7282E74-76C1-4D0A-8FAE-CE97FC2330C2/iPhone17,3_26.0_23A341_Restore.ipsw", cloudosName: "cloudOS 26.1", cloudosURL: cloud261),
        .init(iosName: "iOS 26.0.1", iosURL: "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-46329/C1717B2A-9E58-4131-A398-75D9B1D01A89/iPhone17,3_26.0.1_23A355_Restore.ipsw", cloudosName: "cloudOS 26.1", cloudosURL: cloud261),
        .init(iosName: "iOS 26.1", iosURL: "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-13864/668EFC0E-5911-454C-96C6-E1063CB80042/iPhone17,3_26.1_23B85_Restore.ipsw", cloudosName: "cloudOS 26.1", cloudosURL: cloud261),
        .init(iosName: "iOS 26.2", iosURL: "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-90760/1214478F-8ED8-4AE0-B693-2F63CE0259A9/iPhone17,3_26.2_23C55_Restore.ipsw", cloudosName: "cloudOS 26.2", cloudosURL: cloud262),
        .init(iosName: "iOS 26.2.1", iosURL: "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34150/D14FB1F1-B8C5-4A20-9250-8DD35EF19BF5/iPhone17,3_26.2.1_23C71_Restore.ipsw", cloudosName: "cloudOS 26.2", cloudosURL: cloud262),
        .init(iosName: "iOS 26.3", iosURL: "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-39165/E8E603F3-A2E2-4638-8067-394754896386/iPhone17,3_26.3_23D127_Restore.ipsw", cloudosName: "cloudOS 26.3", cloudosURL: cloud263),
        .init(iosName: "iOS 26.3.1", iosURL: "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90312/17B5C7BE-C560-43BD-BA9A-7DD1E5C2FC23/iPhone17,3_26.3.1_23D8133_Restore.ipsw", cloudosName: "cloudOS 26.3", cloudosURL: cloud263),
        .init(iosName: "iOS 26.4", iosURL: "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-06082/FE21226A-B87F-4FC7-9D4B-B97A9EAF5C20/iPhone17,3_26.4_23E246_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 26.4.1", iosURL: "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28526/10E1E3EC-6A3E-4620-A569-8E0C4361AB77/iPhone17,3_26.4.1_23E254_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 26.4.2", iosURL: "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60828/A4082066-CCC4-4903-89E6-FF4801EA609C/iPhone17,3_26.4.2_23E261_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 26.5", iosURL: "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-63074/5E6B4A05-BDBC-45FE-9606-22B8F4315989/iPhone17,3_26.5_23F77_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 26.5.2", iosURL: "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-25549/1AFB1F72-E48E-476A-9C21-42B27C846C01/iPhone17,3_26.5.2_23F84_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 26.6", iosURL: "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-58193/1F477C3E-934B-43C0-B428-753B9E005EC0/iPhone17,3_26.6_23G71_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 26.6.1", iosURL: "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-93817/B5362BAA-F3EE-49C8-BA43-309F0DAD1362/iPhone17,3_26.6.1_23G83_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 26.6.2", iosURL: "https://updates.cdn-apple.com/2026SummerFCS/29d685ce-f70d-45a0-9823-b1cd115f3927/iPhone17,3_26.6.2_23G90_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 27 beta 1", iosURL: "https://updates.cdn-apple.com/2026SpringSeed/fullrestores/122-99394/32118457-A80B-4953-BF2A-11F74FD7D375/iPhone17,3_27.0_24A5355q_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 27 beta 2", iosURL: "https://updates.cdn-apple.com/2026SpringSeed/fullrestores/140-21207/F0510574-F649-48C5-B535-0A477E342BFB/iPhone17,3_27.0_24A5370h_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 27 beta 3", iosURL: "https://updates.cdn-apple.com/2026SpringSeed/fullrestores/140-35950/D135F5B5-C2BE-4630-8AE9-C78A6F0E8381/iPhone17,3_27.0_24A5380h_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 27 beta 4", iosURL: "https://updates.cdn-apple.com/2026SpringSeed/fullrestores/140-57108/5E816D0E-89BB-4B95-8825-6A3EDF22E509/iPhone17,3_27.0_24A5390f_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 27 beta 5", iosURL: "https://updates.cdn-apple.com/2026SpringSeed/fullrestores/140-86338/57B34BF9-3BF5-4B47-BCCA-81B282175957/iPhone17,3_27.0_24A5408d_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 27 beta 6", iosURL: "https://updates.cdn-apple.com/2026SpringSeed/ad5b3026-b03e-4b21-8bcb-96d6ea527e09/iPhone17,3_27.0_24A5418b_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 27 beta 7", iosURL: "https://updates.cdn-apple.com/2026SpringSeed/ad5a4f9d-f005-466b-bbcf-3b466040074b/iPhone17,3_27.0_24A5424a_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 27 beta 8", iosURL: "https://updates.cdn-apple.com/2026SpringSeed/2d03d580-843b-4b2a-b09d-976b31c10744/iPhone17,3_27.0_24A5430a_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 27.0 RC", iosURL: "https://updates.cdn-apple.com/2026FallFCS/2d0cd01d-b4f9-4a20-a1e8-f3be54570da7/iPhone17,3_27.0_24A435_Restore.ipsw", cloudosName: "cloudOS 26.4", cloudosURL: cloud264),
        .init(iosName: "iOS 27.0", iosURL: "https://updates.cdn-apple.com/2026FallFCS/5130b3f9-3b4e-469a-b60e-93f6b310cdd9/iPhone17,3_27.0_24A437_Restore.ipsw", cloudosName: "cloudOS 27.2 (24B115)", cloudosURL: cloud272),
        .init(iosName: "iOS 27.0.1", iosURL: "https://updates.cdn-apple.com/2026FallFCS/38dca0ee-bb5d-4132-ad13-62d57bcd6d32/iPhone17,3_27.0.1_24A446_Restore.ipsw", cloudosName: "cloudOS 27.2 (24B115)", cloudosURL: cloud272),
        .init(iosName: "iOS 27.2", iosURL: "https://updates.cdn-apple.com/2026FallFCS/c6c0afa0-c002-45b9-ad4c-d2db3bfa30ac/iPhone17,3_27.2_24B119_Restore.ipsw", cloudosName: "cloudOS 27.2 (24B115)", cloudosURL: cloud272),
        .init(iosName: "iOS 27.2.1", iosURL: "https://updates.cdn-apple.com/2026FallFCS/f1cb4dfc-33bd-4c76-a4b2-c97b22339085/iPhone17,3_27.2.1_24B156_Restore.ipsw", cloudosName: "cloudOS 27.2 (24B115)", cloudosURL: cloud272),
        .init(iosName: "iOS 27.3", iosURL: "https://updates.cdn-apple.com/2026FallFCS/acc62a83-efe5-4042-ab8d-3a4d8bb051f3/iPhone17,3_27.3_24C69_Restore.ipsw", cloudosName: "cloudOS 27.2 (24B115)", cloudosURL: cloud272),
        .init(iosName: "iOS 27.3.1", iosURL: "https://updates.cdn-apple.com/2026FallFCS/f39d41c2-0a48-433b-9ff1-03f92aac808d/iPhone17,3_27.3.1_24C101_Restore.ipsw", cloudosName: "cloudOS 27.2 (24B115)", cloudosURL: cloud272),
    ]

    /// iOS releases of the iPhones other than the iPhone17,3, one entry per
    /// IPSW, oldest first. Each model has an IPSW of its own. The URLs are
    /// Apple's, as ipsw.me lists them; betas and release candidates are left
    /// out.
    static let iPhoneReleases: [(devices: [String], releases: [(version: String, url: String)])] = [
        // iPhone 13
        (devices: ["iPhone14,5"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-40770/54CB7DA0-18C3-4D91-8AAB-8059CC33DB74/iPhone14,5_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-45503/AEE6ADB6-0679-4F1F-B993-EBBB13C41674/iPhone14,5_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-13835/EEFE67D9-69B3-4A40-93AF-31A09944E55C/iPhone14,5_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-90933/34B4B47F-CF76-46B7-93C4-47C11FEDCD08/iPhone14,5_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34141/A5FEF813-064D-4026-AF40-FCFB98CA5B48/iPhone14,5_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-40428/5593B463-BA4B-4303-9376-0DF7DBA28EA2/iPhone14,5_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90307/C07A4FC2-3823-4D07-B6F9-11C340A8D671/iPhone14,5_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-09211/10DE8814-850F-4FF1-B329-2C2FEA56DF0C/iPhone14,5_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28467/628446CD-3031-4FAE-9D39-C4A516B8734A/iPhone14,5_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60222/8FCCDB7B-F6E0-4748-B290-D4495184929D/iPhone14,5_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-62506/16FFD239-DB8F-4825-A8E9-7BEA6DE65DA0/iPhone14,5_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-25162/9C9BD92D-22DF-4870-879B-4BEE13050471/iPhone14,5_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-58468/DB53332C-8A31-429F-B4F7-7ADABD8D3FE7/iPhone14,5_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-93809/96E22755-682E-405F-A0F0-3C78486BF757/iPhone14,5_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/fa4f87a2-3e4c-4580-aa63-75a746df3cb1/iPhone14,5_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/db8d012e-06ee-4808-875b-9e8d84ddce89/iPhone14,5_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/90c4b7bf-5459-4bc4-9699-76de783e3f74/iPhone14,5_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/28a1e046-aaaf-4f60-9990-b6cfa708511a/iPhone14,5_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/05302ab2-05a1-411b-a6d7-e70f3e7580b4/iPhone14,5_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/ba37d4a6-03e6-4947-91d5-ee3169708c16/iPhone14,5_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/dea8829e-9c26-46df-9afe-782a94f8c3c9/iPhone14,5_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPhone SE (3rd generation), D49AP
        (devices: ["iPhone14,6"], releases: [
            ("18.6.2", "https://updates.cdn-apple.com/2025SummerFCS/fullrestores/093-21069/96BF6917-778F-4201-A1F8-7C001CC09340/iPhone14,6_18.6.2_22G100_Restore.ipsw"),
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-39844/C56BD2CF-DE3B-4623-9942-AF7CE773E0EF/iPhone14,6_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-45961/ED45F3F3-065E-4DC7-B5A9-891AFA36669A/iPhone14,6_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-12251/36490158-9BED-4231-BB67-D7981615A7D3/iPhone14,6_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-91283/7FDD0B70-4B5F-4EBC-881A-95EBD2861530/iPhone14,6_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34163/315BEC20-C9CA-4C84-A0E2-8037E9CA547F/iPhone14,6_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-40425/81D84665-22A7-48F5-9F88-CE029263E7E1/iPhone14,6_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-89585/2ABF5051-1F7E-4BF9-B9A7-7106A151DD69/iPhone14,6_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-08549/8D25B906-AB58-4788-A534-B4FDEFAB2035/iPhone14,6_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28503/107F1338-2504-4154-9285-12A43C8E3020/iPhone14,6_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60839/12479F8D-9151-4E2B-A216-591FDCAEDB74/iPhone14,6_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-33731/399836FD-5860-474A-87B5-D1B09B5D1477/iPhone14,6_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-25914/565853D5-5BF8-4DDA-BCB4-9CB29F3D0CC1/iPhone14,6_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-58378/B822CA24-6921-46E1-A688-213530A338CF/iPhone14,6_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-74982/71662C22-ABC5-40DB-9FC8-2E0BE78145EC/iPhone14,6_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/735cafef-d9d3-4e13-82f1-ef2ea64c3824/iPhone14,6_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/5b125a79-3e7d-492a-a914-44c8a21a2c8c/iPhone14,6_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/9c45896c-4c75-4721-9342-82c383f1eaee/iPhone14,6_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/57f5b9d2-d7e3-4458-a03e-a2ea5aa40a19/iPhone14,6_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/79176c45-132f-44d8-8f2b-7d8330ece2c3/iPhone14,6_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/9f33eed7-c500-4b80-930f-42c55fabede3/iPhone14,6_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/6c767de5-0a9b-492f-b65d-ef2a90624849/iPhone14,6_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPhone 16 Pro
        (devices: ["iPhone17,1"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-40536/E62697A1-4565-4068-867C-A64017377220/iPhone17,1_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-43810/F2F7E980-637D-43E2-95B0-086153F454D4/iPhone17,1_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-12752/58F5FDED-E1C5-47ED-A530-A8454B5E1052/iPhone17,1_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-91292/E0B40965-4758-4C5C-B83C-E9F75BCCE139/iPhone17,1_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34169/C32FC87E-E6D2-47D1-915A-EC741FE24B6E/iPhone17,1_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-53989/8683F123-A494-4419-82A9-DE287B1B281D/iPhone17,1_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90340/9306A4A2-C849-42B8-BF39-1FD9E2A20CE1/iPhone17,1_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-03453/2D779380-A8AB-4612-B820-43A317AE66D1/iPhone17,1_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28459/AD0EA9E1-53B4-48C8-81A3-D19DD7D8139D/iPhone17,1_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60269/F123C921-03F7-44FA-BF63-CD9F2D1F9BEF/iPhone17,1_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-75601/BB8D0F8A-1430-4123-8782-563C2005AF64/iPhone17,1_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-25812/09FF5085-9C4C-4DED-ACB2-0B0A07B46705/iPhone17,1_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57119/CBE71A83-42C2-4ED3-AAFC-190CFEF5E9C5/iPhone17,1_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-73026/F0618CC5-229F-4EE6-BCDD-3F987B287E0A/iPhone17,1_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/87a2b7df-6a1a-4c43-baa9-9b2315095b3f/iPhone17,1_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/16584c22-bd85-424c-a45d-5aa78098db98/iPhone17,1_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/59ffd938-75b6-41e5-af04-f4295ee8aeb3/iPhone17,1_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/ba681148-cc53-467c-bff5-dbcb03cb03bc/iPhone17,1_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/a75ca3b6-83d4-440d-99fc-99ecb7406750/iPhone17,1_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/d553beb6-b169-4e47-b075-3dddaefe381c/iPhone17,1_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/b43ae717-54e3-486d-a78d-82580daef75d/iPhone17,1_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPhone 16 Pro Max
        (devices: ["iPhone17,2"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-41023/5740BA6D-F4D8-4825-B5BE-CB70E3CF8B79/iPhone17,2_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-43738/0A1C263B-75EA-4DC1-9A0C-079BD4A650A8/iPhone17,2_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-14402/3BEC16D3-DCE3-455C-AE34-2114C57A9D3E/iPhone17,2_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-91662/EA5BF9C7-FE70-4CA2-A940-9367E535E8E7/iPhone17,2_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34217/D03B52DE-E9B3-42DD-87AE-7FAB872C8272/iPhone17,2_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-59425/A84BC28C-CF4D-42B4-8B16-ABAB4F0803E9/iPhone17,2_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-89601/D42C034F-0875-4AF8-A6A7-9E5B07964EB5/iPhone17,2_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-09210/3FE1318C-6856-4C1D-B511-A668E72E880C/iPhone17,2_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28520/A337CFF5-F5D1-4C4E-BA6F-1576CFC13708/iPhone17,2_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60239/FCB4CEE1-6A25-4BCD-9D66-CADE51B21E81/iPhone17,2_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-79891/E8EE3704-C08A-4187-BFAB-3A3031499D26/iPhone17,2_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-26194/0358D1F3-1C15-44F7-A711-93D2987CA188/iPhone17,2_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-58447/B097FD44-AF14-43CE-BEC0-CE218A859ADC/iPhone17,2_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-73460/FE7F3B72-D934-4017-9508-03178240D462/iPhone17,2_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/a1dbd14a-9e9d-49b3-9af6-02286d68883f/iPhone17,2_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/2f4f3b1f-a7cd-4c38-ae94-2ebd11a76253/iPhone17,2_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/3741bcd4-e0a6-43a7-bac1-74f363efb9ab/iPhone17,2_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/3a256522-d649-403a-8ec5-b6fbcb940cbe/iPhone17,2_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/174fcce0-6d12-4bae-a2c3-9fd2e13d6dff/iPhone17,2_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/30f10ee0-19a8-4952-a448-70cdcf06f1ca/iPhone17,2_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/34152b8c-c46a-4cf6-92ba-4249269428d5/iPhone17,2_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPhone 16 Plus
        (devices: ["iPhone17,4"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-41540/CB687B5F-0A31-4FBE-BFF9-D1069792A5DB/iPhone17,4_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-44016/0CDDD881-6A8B-4960-9DF7-C8A24D6FF68C/iPhone17,4_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-12124/FD18BC86-63E5-4FE1-AD33-D4B62995ECF2/iPhone17,4_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-91142/728A69B0-F3DD-41B5-ADCA-B7685FFC8402/iPhone17,4_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34222/91C8E99B-8830-4E83-A9B7-47A452520F96/iPhone17,4_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-43178/1862BD5D-CE56-4250-BEF9-FA48CCC0FFFE/iPhone17,4_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90343/B08DC413-474A-4345-860F-BD012CB23696/iPhone17,4_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-02138/98EB8109-8570-45AF-9989-808E8FDFB935/iPhone17,4_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28494/0BB1EDAA-9965-49EA-AB1E-DA534A7CF372/iPhone17,4_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60841/29E88F64-8C49-4789-83D1-674B0BA4E1B3/iPhone17,4_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-79783/F7C100D3-3A04-4D4F-8CDB-5ADDA10594E1/iPhone17,4_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-25874/6B056695-9268-4775-BB6E-5C0C3ED64C20/iPhone17,4_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-58925/2F435FAA-0C75-4034-8610-3ADEF6D2E78A/iPhone17,4_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75160/D83A8969-3179-4D59-9F72-37FFC825CD9A/iPhone17,4_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/911faed2-7d37-4532-8a4a-bd60530e1b11/iPhone17,4_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/601712cb-7aa9-4914-b421-91d45da959e6/iPhone17,4_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/ff004e4f-0c2c-489a-b3c2-42b07bb962bc/iPhone17,4_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/690caa55-74ed-47aa-b017-cb3a692bf20d/iPhone17,4_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/16086188-f4d1-4f35-ad68-658912567bb3/iPhone17,4_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/b5f3dd41-fdaa-4b78-874b-43cdf2675f6f/iPhone17,4_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/e52a7690-2acb-4fee-81d2-5ec047625ace/iPhone17,4_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPhone 16e
        (devices: ["iPhone17,5"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-40473/648A4749-E039-441F-8207-3CCCB0DEA68F/iPhone17,5_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-44366/261B2170-B316-415F-B6A2-80C41F2635E7/iPhone17,5_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-13748/1A9D15D6-0015-4590-B7CF-32EAAE847EEE/iPhone17,5_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-91680/D275D617-A543-46A6-A66D-70FEF31F909E/iPhone17,5_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-69799/13079A5C-BCE7-4243-8673-3A4D53B2306D/iPhone17,5_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-61657/C27364D5-1CDD-4B2A-8073-095F206A146F/iPhone17,5_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90412/C5B5B7F3-7034-43CF-8671-2564EB510B64/iPhone17,5_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-09229/FE79A39F-EAC1-4197-84A1-B85738D8D0E0/iPhone17,5_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28556/EB4B373E-CE25-4B71-A5E1-60CE9A35712B/iPhone17,5_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60273/CE3DB083-76B9-4E5D-94FB-DED041A78DAE/iPhone17,5_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-42069/B3E5E8B7-23BA-4E42-9DD5-AD3DF6EDFC0D/iPhone17,5_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-26559/1BB7BFFB-0CF4-4884-8CC5-9379EAE49F35/iPhone17,5_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57347/93853233-10D5-4C30-B6CA-AD4E70581573/iPhone17,5_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-74909/1F205126-CF35-4228-852C-4033E008A83C/iPhone17,5_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/19c41505-0ca3-4039-8594-b8169550b4c6/iPhone17,5_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/d79065c6-1467-4207-b204-4c8f9d080aa1/iPhone17,5_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/096468f2-4871-44bd-bcba-5b661400d70b/iPhone17,5_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/a31d2089-6410-4063-81a3-1f7f3f53277e/iPhone17,5_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/df2c0b32-ff11-47da-82f5-6cfa1f893c92/iPhone17,5_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/ce0e4a8e-c7f5-4ef5-832c-7315e74893ae/iPhone17,5_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/4d85fc99-a264-4229-ab58-1cd6a05885e1/iPhone17,5_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPhone 17 Pro
        (devices: ["iPhone18,1"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-45797/04671623-D2C1-4851-B2B4-19E96540E7D9/iPhone18,1_26.0_23A345_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-50562/D2196EC3-5BC9-4694-ADF0-243489046B4D/iPhone18,1_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-13936/78E94D51-CAD3-45DF-BC13-CD7D2E6E6E8F/iPhone18,1_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-91375/AC7B0625-98D2-4A75-9AF2-E01F93DFF78D/iPhone18,1_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-68716/36B64BD0-F945-45BD-8905-6E01F4F916E4/iPhone18,1_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/089-58415/DFFC8F23-94E8-46C2-B60C-1BA35DDE76D3/iPhone18,1_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-89687/5CA55B41-9683-4BCC-A5F6-5D39EBF86AA1/iPhone18,1_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-01483/985F1DAD-1F04-4D76-8D79-393E165867DD/iPhone18,1_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28571/4A9F66FB-09DA-4019-8C86-F1A14996572F/iPhone18,1_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60858/9DD6EA7E-DAD8-4CAC-A7CA-F6DC55F55E9F/iPhone18,1_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-58991/67D386A6-5CBD-44D8-9E90-C6107A892180/iPhone18,1_26.5_23F77_Restore.ipsw"),
            ("26.5.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-88894/CF6FDC3F-3E68-4ADE-85AA-390E18FCE138/iPhone18,1_26.5.1_23F81_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-26301/EB6F54FA-685C-4206-9233-4E5AF14A34A6/iPhone18,1_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57285/88580B31-DFDB-4502-884F-DA40EC871038/iPhone18,1_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75048/DA1909FD-EE14-421B-BB9C-A85335254485/iPhone18,1_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/f768ecdf-e037-44e6-bfa6-949b6d127c4f/iPhone18,1_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/e4bd9396-e611-4d22-b29a-0ed802448015/iPhone18,1_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/8451c50e-8b6f-4f5c-94c2-81469528464e/iPhone18,1_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/f7e03864-9d1c-4854-8f15-440ee15f9114/iPhone18,1_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/3940ea4c-2d34-40fb-8b5e-1cce1534a75b/iPhone18,1_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/fb00106d-b483-4b52-94be-7716af3d1830/iPhone18,1_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/e4b880bf-ecef-4862-8575-d5845b979bdd/iPhone18,1_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPhone 17 Pro Max
        (devices: ["iPhone18,2"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-45687/D1257A3B-15FD-4B7C-918F-24C20E9C8915/iPhone18,2_26.0_23A345_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-50536/B604C1FC-63A8-4D3F-9F48-D8DA2B3F6FA5/iPhone18,2_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-13227/120921ED-C509-4448-9094-116E911F3133/iPhone18,2_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-91582/DFC72BAF-5ED1-4EA6-AD28-EC152F00888B/iPhone18,2_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-96292/D73A6327-9058-4021-8AE6-05EDD1817682/iPhone18,2_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-61640/4D73254B-089A-43A3-8179-80F520F5328F/iPhone18,2_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-89691/F4F2DBF0-41AA-4B6E-ABDB-96EAB5D7CE1E/iPhone18,2_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-02792/6C4662D4-DD36-4EA9-8DC5-9EB9153CFAED/iPhone18,2_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28564/0FF93EFE-56DF-4C00-858E-B8213A4ED33D/iPhone18,2_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60865/DB8F9C6B-5DBB-4017-B160-1DE010879BB8/iPhone18,2_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-56404/B6269659-BD71-4CB7-AF7C-F8D9C3CC6E2D/iPhone18,2_26.5_23F77_Restore.ipsw"),
            ("26.5.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-88880/8FFF31F6-B39C-4572-AC7F-541BAB1F3A32/iPhone18,2_26.5.1_23F81_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-26432/CF51E589-7C43-4B55-B909-CF585DAD0570/iPhone18,2_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57413/ED42973A-9AB0-41DC-B564-11A133F29F29/iPhone18,2_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75094/69BCC770-5451-4FE7-ADF4-52E2A2AB0EB3/iPhone18,2_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/1a337b3d-ffd8-424a-abc4-092b64d551ab/iPhone18,2_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/8d2fc0d7-5c81-4712-ac4e-c4a88de4cef7/iPhone18,2_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/3b7299da-a6a5-4bf6-82db-cd37f8c2d160/iPhone18,2_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/82995481-b196-4d33-bd11-97788acc1d53/iPhone18,2_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/5cf23110-0e1e-4f62-aef3-746ff41c71f4/iPhone18,2_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/3ec21fa9-1dfa-4f6b-be41-f33b7b00321f/iPhone18,2_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/a6b8f086-1ecb-4aae-b9ba-1bfd83021c24/iPhone18,2_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPhone 17
        (devices: ["iPhone18,3"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-41338/A4CC0565-1F51-4F4B-B303-CA52DDE0E53B/iPhone18,3_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-44719/9A187866-AC58-449C-8B5A-597098F99465/iPhone18,3_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-12066/4F86CB11-E6FA-47CB-96A8-527A4CBD9273/iPhone18,3_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-91206/3B9DB894-526C-4B1E-9D67-AD838CEAB9A4/iPhone18,3_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-97410/74A69CBC-C68F-43AF-ACBD-3D9127A423B7/iPhone18,3_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/089-71645/C2713B5B-2752-4F35-A082-2963ED6DA5E3/iPhone18,3_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-91280/B587C50E-AFE4-43DF-954F-1EFD3637F11C/iPhone18,3_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-01484/6C4962EB-0B7E-4721-81A5-A0307FBB17EA/iPhone18,3_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28570/FEA1985C-5AF6-43BA-8A91-6F08B778B866/iPhone18,3_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60274/553CD561-76CB-4B5A-B029-23FB47055236/iPhone18,3_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-59599/450F9107-3236-4F2A-9A7B-806E99CD1568/iPhone18,3_26.5_23F77_Restore.ipsw"),
            ("26.5.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-88893/ABC2FBFD-AA2D-4FE6-A736-2F02E1BEC46A/iPhone18,3_26.5.1_23F81_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-26412/773D76F3-DC28-4A7C-BA4B-D2650858E1D5/iPhone18,3_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57094/9A1B4782-299B-4868-BE2F-23736A07D105/iPhone18,3_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75080/6B80B95C-7F76-4D7A-86DE-C095321A8146/iPhone18,3_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/c2f9fa07-0acc-4038-99f4-d7a4b1ac9c06/iPhone18,3_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/b18c9502-c21d-4555-9bf7-21f3a238e6d7/iPhone18,3_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/052dd27b-a831-4746-b00a-2e6a7f5a5586/iPhone18,3_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/fd6e15e5-2710-4a00-821d-215fdcf1af95/iPhone18,3_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/8b4addc4-3c52-43c0-99fa-7c1ea20f7225/iPhone18,3_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/21a8394e-cddd-4902-986e-528f4bd77ddd/iPhone18,3_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/c67def31-5fa6-4fab-b4e5-b5f0d9d5df9b/iPhone18,3_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPhone Air
        (devices: ["iPhone18,4"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-39795/6A1A4D22-A7DC-4C2C-A147-D4D9D4EB7D1F/iPhone18,4_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-44415/65359B2E-9997-4686-B335-CEEA4524A334/iPhone18,4_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-14211/A9EC7D63-0F1D-49B9-A57B-1D0C85EE98F8/iPhone18,4_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-91442/02FFE81E-3F12-4062-B78C-5822BF18B9ED/iPhone18,4_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34147/A3A2F9E9-F393-4ACE-BE3A-F420BB1B09AC/iPhone18,4_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-36499/FCDEA0A9-965D-4532-ADDB-7154132ADB5A/iPhone18,4_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90993/98D32C32-13A6-44CD-B971-C14B07D0ECBC/iPhone18,4_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-06787/B893F5E8-6B35-451C-AC71-E6F82D1438B4/iPhone18,4_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28480/EC855F8B-2096-43ED-8D87-1F058209B743/iPhone18,4_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60829/FCA761D9-CE09-4A4A-9F6B-6F3BDFCDA3A4/iPhone18,4_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-62508/AC32AA07-3983-4F2D-B953-E2C54534DF9F/iPhone18,4_26.5_23F77_Restore.ipsw"),
            ("26.5.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-88739/AF8FDCAB-F2FE-45B5-BD3A-0DA8509AAE6C/iPhone18,4_26.5.1_23F81_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-27097/3D77FCC8-81A6-4298-8721-90F70EE21076/iPhone18,4_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57973/6338BC4D-F714-4BAF-B5D6-8786310374C8/iPhone18,4_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-73502/CCE4FF03-AB03-49A0-B259-1AD69AA7CB5F/iPhone18,4_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/c459f07a-97b9-4057-ab6d-8241040687d9/iPhone18,4_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/fdb27442-4a14-48d1-bf30-574a47241a3f/iPhone18,4_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/91255a6b-fab1-4e33-a38a-6de41a2bb61c/iPhone18,4_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/9d7e9bfa-4de2-4654-8f87-c63c26c7cf03/iPhone18,4_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/63c5826a-4cda-45d6-8e80-cd6035a3d6d2/iPhone18,4_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/113e34ff-0b3a-4fca-a926-902eba8a2c39/iPhone18,4_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/c9d8b080-4776-468f-b995-e6e109c7c210/iPhone18,4_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPhone 17e
        (devices: ["iPhone18,5"], releases: [
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90413/DB3F26E5-E4EA-440E-89AD-41224783EBE1/iPhone18,5_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-03475/CDD56EEE-78C6-4E10-BE9E-A3E491E7850A/iPhone18,5_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28568/DA03BD6A-B629-48C6-8386-9C0C10D00740/iPhone18,5_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60276/437E50C4-A6AC-46FC-BC2C-0C990DF53C7E/iPhone18,5_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-41484/C3A82719-BEFF-4194-A5CC-494D9D336C24/iPhone18,5_26.5_23F77_Restore.ipsw"),
            ("26.5.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-88882/D5969BF4-8C08-4D55-8B88-05BFE453EDDA/iPhone18,5_26.5.1_23F81_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-26279/05914D79-44CE-4676-931A-196FD4097CC7/iPhone18,5_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57120/653D93F3-501E-451B-BE75-E90751A1BAF6/iPhone18,5_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-73050/DE636DB6-94E8-4B51-9925-6D7BA82DA935/iPhone18,5_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/543c77da-97fc-4e4e-b2e2-942b8d34c723/iPhone18,5_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/dff48a54-47d4-4a76-909e-21ac46b95468/iPhone18,5_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/dad095d6-083a-4ff2-a2be-29503e316461/iPhone18,5_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/8864e09a-978e-418a-8924-1ebd914df39b/iPhone18,5_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/02748097-576c-446e-85fc-dca0b3d4a482/iPhone18,5_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/04aca821-29e7-44a0-86b5-90c383413910/iPhone18,5_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/5d179e4c-1980-4930-96ae-95b19db4db59/iPhone18,5_27.3.1_24C101_Restore.ipsw"),
        ]),
        (devices: ["iPhone19,2"], releases: [
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/8cd333d4-1025-4e89-99a2-1373d2b5bfcb/iPhone19,2_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/fdde63b6-6de4-4199-a5d4-7ba4e46b758e/iPhone19,2,iPhone19,3,iPhone19,7_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/72981b11-802f-4be1-8345-01eecd9908fe/iPhone19,2,iPhone19,3,iPhone19,7_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/4c230496-5bab-4de7-ba87-8c403bec5394/iPhone19,2,iPhone19,3,iPhone19,7_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/0c005b40-e91c-4d78-a2d3-0f4a00b8c40e/iPhone19,2,iPhone19,3,iPhone19,7_27.3.1_24C101_Restore.ipsw"),
        ]),
        // Initial single-display bring-up; see Research/Guest/iphone_duo_bringup.md.
        (devices: ["iPhone19,4"], releases: [
            ("27.1", "https://updates.cdn-apple.com/2026FallFCS/3f41a447-d8a6-48ae-83ae-056a64f57fd4/iPhone19,4_27.1_24A94425_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/8d0335dc-f553-4d16-b07b-28951fde8f9e/iPhone19,4_27.2_24B91020_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/a553d457-a2b6-4b9d-86f9-2f9d67631fd6/iPhone19,4_27.2.1_24B91034_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/93115af1-9373-4350-9831-bb3913739d1a/iPhone19,4_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/846e696e-ebd5-4bd7-8099-b33c9361b3a7/iPhone19,4_27.3.1_24C101_Restore.ipsw"),
        ]),
    ]

    /// iPadOS releases, one entry per iPad IPSW, oldest first. Shared IPSWs list
    /// both Wi-Fi and Wi-Fi + Cellular models; `iPad15,8` has its own IPSW. The
    /// URLs are AppleDB's; betas and release candidates are left out.
    static let iPadReleases: [(devices: [String], releases: [(version: String, url: String)])] = [
        // iPad mini (A17 Pro)
        (devices: ["iPad16,1", "iPad16,2"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-40200/9E916D65-39EF-49BF-9246-0F1190E93B10/iPad16,1,iPad16,2_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-44520/43068DEC-6704-4E42-9F06-DB0391F44D69/iPad16,1,iPad16,2_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-12753/0AC11D64-550A-4C49-A257-7EC00EE9551A/iPad16,1,iPad16,2_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-81716/33E631AB-9ADD-48EC-BA4B-344BA1740DB1/iPad16,1,iPad16,2_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34203/F9F7CE68-7EAD-4FD7-A8AC-25FC05F9E57E/iPad16,1,iPad16,2_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-60060/B1928C4A-73EA-4118-B32C-8F5CB8DB5C37/iPad16,1,iPad16,2_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90322/BF9DA0EC-EA61-4F64-9726-386B5A9F5F6D/iPad16,1,iPad16,2_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-04123/1E3F7841-247B-4FB9-A6E5-555E7B37E905/iPad16,1,iPad16,2_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28463/D1829F98-B5E6-4CFF-BA6D-3944FB6F0169/iPad16,1,iPad16,2_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60229/671D5227-99FC-4400-8B87-759B124F3A25/iPad16,1,iPad16,2_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-72606/1CDD78CE-0B50-471B-83B4-B1873BF12350/iPad16,1,iPad16,2_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-26558/40877F89-3762-40A6-B87A-DCAE2D2A4640/iPad16,1,iPad16,2_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57473/555F9A51-FB16-4FDA-B60E-1AE599CB0E38/iPad16,1,iPad16,2_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-93812/387AE60F-41A6-4EBD-A1BC-E3AF66434C9C/iPad16,1,iPad16,2_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/cf7db64d-5866-4bf2-bfff-50a32f58bec3/iPad16,1,iPad16,2_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/e81c639f-1417-45aa-8a75-6f262083fe37/iPad16,1,iPad16,2_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/46399de6-53d0-47ec-baea-c203630bcee9/iPad16,1,iPad16,2_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/5312c473-c055-431a-a4cb-0d64aebe0413/iPad16,1,iPad16,2_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/e363693d-d615-4fe6-a005-e509682fcb57/iPad16,1,iPad16,2_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/2bd5ee37-05de-412b-b40e-1faaac6a844b/iPad16,1,iPad16,2_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/15e5296f-b8cf-4dc0-8039-a9fa1d58aecb/iPad16,1,iPad16,2_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPad (A16)
        (devices: ["iPad15,7"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-40869/5E29D9F8-D82C-41AB-B999-30DB3E3AB67E/iPad15,7_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-44823/3805B746-50BB-4226-AA51-A41218E4DC8B/iPad15,7_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-13278/C93C2D8A-8BB5-4754-8BE8-BD894B8BD280/iPad15,7_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-80977/82AABD09-DC93-460F-A1C6-D358527CB62D/iPad15,7_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34190/1727242B-9A24-44CA-AF0A-20F2CC10DC78/iPad15,7_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-59864/C987B5A8-9A87-498B-9739-CCCA36759BF2/iPad15,7_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90330/70651A4E-5FDE-42E6-A757-11D0B10967D6/iPad15,7_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-01462/F6D80D95-3B54-47F0-8E8E-6DAA861A3615/iPad15,7_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28497/8533F29A-DB67-4CF3-A37F-D5C0AA8117BF/iPad15,7_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60819/F9C65878-32AC-438B-BA6E-ABD08D386E7E/iPad15,7_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-36065/9064647F-C48C-4213-B5E6-7AA5E3377A7C/iPad15,7_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-26993/CFCC3254-9102-428F-94FA-FC61C2CE0706/iPad15,7_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-58697/CB8C4B63-F794-4EED-AD2F-15297E14B69E/iPad15,7_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-73569/4627D405-B284-43D6-AA1E-FF775D807C89/iPad15,7_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/ac34b338-5954-4440-acd7-eb623372b116/iPad15,7_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/cbdb3e7c-6078-4116-81f5-9ca857711975/iPad15,7_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/224ac70a-6dd1-4fd4-8d3a-45f3c4026600/iPad15,7_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/14528a7a-accd-49ef-9931-44bb85432620/iPad15,7_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/49305b30-c9f6-4d83-a1b9-724588b89304/iPad15,7_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/c55ce6d3-1823-4fcb-8d51-0828c1fa6137/iPad15,7_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/03c6d87f-9fc3-4508-9da8-5743795ebbf3/iPad15,7_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPad (A16, Wi-Fi + Cellular)
        (devices: ["iPad15,8"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-41815/907CEE95-DAF9-4392-9006-E469C5160EC1/iPad15,8_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-44777/F8F75692-8B65-454D-BF25-7B0C7F1D2FE9/iPad15,8_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-13445/39C4FBAA-06A5-4786-A4A9-DFEFA20EA5A2/iPad15,8_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-79700/144F5E49-FD00-4703-A2C4-2B6533E5B661/iPad15,8_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-19172/BE883B43-EB62-4573-81FE-8A08D54BA71E/iPad15,8_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/089-64565/168654DB-6070-4A47-AF16-C6834D048C6F/iPad15,8_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90328/B59D98CD-B27F-4309-B3E5-FB02997DAF7E/iPad15,8_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-04122/49E1424F-2FF6-4293-BF0C-A6670BF90079/iPad15,8_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28465/A35179EA-FF37-43C1-9512-FDE315C411C8/iPad15,8_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60816/8B039272-FAFD-4A0D-8812-0E1C5D1A8D13/iPad15,8_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-37842/7277C67C-42FA-4B0A-8038-8A6C42C3F571/iPad15,8_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-27109/B2E2F323-83F9-48C6-A19C-A21A5F3D6741/iPad15,8_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-58233/18350CC5-10E4-42BA-B78C-E4BD263AE767/iPad15,8_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-74807/6A684439-316B-4A63-A23C-DBCF5CB61B1E/iPad15,8_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/0c1943c0-2c70-4410-8ffd-968d1b396fd6/iPad15,8_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/a19dfefc-4acb-472a-b250-9b31a5837a83/iPad15,8_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/a7f92b43-b83e-43d9-9b50-1182f43f145b/iPad15,8_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/9d05d84a-50ed-46d2-bfaa-2347523753af/iPad15,8_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/226875e5-59bd-49ac-bd87-55a52a78808d/iPad15,8_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/e36bb875-ab98-4d56-9816-da8b9c0a4963/iPad15,8_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/9abafd46-168b-4f32-b6a3-6e38ef95083d/iPad15,8_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPad Air (M3), 11- and 13-inch
        (devices: ["iPad15,3", "iPad15,4", "iPad15,5", "iPad15,6"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-41910/8ED9149B-5FAA-46CA-BFF1-4F1AC5B70E05/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-44466/6E2168C0-561F-40A5-84C0-1E71B0EED75D/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-12827/9A6C58AA-2A00-4773-8A69-3CB0D7C21AF6/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-79199/1F1CC2FD-45B0-4A5C-A69C-16DB618D0ADF/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34196/5C6B83F9-16A3-40E7-961F-6AE05572177E/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-61590/387157F3-CEBD-4FF1-8E06-4E4F3EF185C1/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-89616/C5FDAFB4-B15A-482B-963E-3E8807692007/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-07874/61C4FAFB-925D-4CE4-95C7-04E0DF9E7484/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28513/B7952EA1-2E7B-4B5A-9098-08C7FB0B3065/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60254/E881A5D5-8452-4196-964E-A8614FF16AA6/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-70574/10C3FA3A-E70C-4A46-82AE-34C2320F8023/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-26796/75B1A13D-F146-4198-A1A0-F71D4E58A07B/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57887/5713215E-7923-4102-8D3C-0B03DA847759/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-93813/53D9BF7A-EC71-4F4B-B97A-ED3F8922CBEF/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/3ddb0f1f-46ed-48f4-aaad-9837e83144fa/iPad15,3,iPad15,4,iPad15,5,iPad15,6_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/0b0970ac-f84c-4323-82ab-f153c69c89b7/iPad15,3,iPad15,4,iPad15,5,iPad15,6_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/7cabbf62-92ba-48e9-afaa-d8ec39313fa8/iPad15,3,iPad15,4,iPad15,5,iPad15,6_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/e9922d41-a093-496f-86f4-b73e161b1c2b/iPad15,3,iPad15,4,iPad15,5,iPad15,6_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/73418b55-432c-4183-a4e2-0b29873c88f8/iPad15,3,iPad15,4,iPad15,5,iPad15,6_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/b31b0df4-c19f-425f-8d93-7c5539c2d870/iPad15,3,iPad15,4,iPad15,5,iPad15,6_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/4d19ddf6-221e-40c7-a7bb-5c75adf7d37d/iPad15,3,iPad15,4,iPad15,5,iPad15,6_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPad Pro (M4), 11- and 13-inch
        (devices: ["iPad16,3", "iPad16,4", "iPad16,5", "iPad16,6"], releases: [
            ("26.0", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-40671/F76C0CC9-322F-4F2B-B2D9-5DA6F0F7C160/iPad_Pro_M4_26.0_23A341_Restore.ipsw"),
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-45848/6007892D-DB8F-4F7F-BC2A-DFE468C1FB89/iPad_Pro_M4_26.0.1_23A355_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-12294/8B8B66E4-24AC-4D54-BBD3-F9D35832E74D/iPad_Pro_M4_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-81719/ECE32135-FCBE-4096-92DE-E12D6C3F4160/iPad_Pro_M4_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-21543/5EB13756-48DB-4A4E-A3F0-C36A1172C6D8/iPad_Pro_M4_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-61663/76E85FB6-6A25-4844-A3DD-FB15EA9D1466/iPad_Pro_M4_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-91004/34DCB1DE-C509-4AB2-96FC-A8FA83246209/iPad_Pro_M4_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-02774/55F8FBBE-EAD4-4FE9-B62F-3D75E28B8D3B/iPad_Pro_M4_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28530/6E00E32B-0B47-4F71-80CE-5380561EFE27/iPad_Pro_M4_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60853/499BEF59-2EC1-4E2D-AC10-B0122FF4B5DD/iPad_Pro_M4_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-64200/E70453A1-F1E6-405E-A39A-267AED87CCC2/iPad_Pro_M4_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-25404/3C9A5919-8296-4275-A2B7-E5D0C2162572/iPad_Pro_M4_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57655/D1CB1E3E-79BC-4304-8545-C667E82DF2AF/iPad_Pro_M4_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-74906/D199C9EE-0CA2-4BAC-B39D-EAAE6F711136/iPad_Pro_M4_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/9f44484a-c9ac-4a85-8240-435894b1464f/iPad_Pro_M4_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/459900f0-887c-4dee-a819-3395e7bf67b5/iPad_Pro_M4_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/7532c1a2-9d94-419d-ad88-bd0e3a0e2bbc/iPad_Pro_M4_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/b6694d59-2d1a-41ab-99bd-5acfb5e4ba8c/iPad_Pro_M4_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/5b69d25c-7aa6-4d1a-8348-573b5d045d66/iPad_Pro_M4_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/11ea00fa-52bc-499e-b5b0-48c484653b29/iPad_Pro_M4_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/01572dd4-ced3-4145-8d4b-4d6dd638a7b2/iPad_Pro_M4_27.3.1_24C101_Restore.ipsw"),
        ]),
        // iPad Pro (M5), 11- and 13-inch
        (devices: ["iPad17,1", "iPad17,2", "iPad17,3", "iPad17,4"], releases: [
            ("26.0.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/093-88260/57436729-3132-41A2-89D1-52AB75C7FD2C/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.0.1_23A8466_Restore.ipsw"),
            ("26.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-13189/7F17B1CD-05CE-421A-AFEC-AD7F5ED4CF95/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.1_23B85_Restore.ipsw"),
            ("26.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-79327/60AAF9BE-FCDB-4478-B5CF-A65E1177346F/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.2_23C55_Restore.ipsw"),
            ("26.2.1", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/047-34213/B71D7BDD-767E-4597-80E7-CBA54CA737E1/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.2.1_23C71_Restore.ipsw"),
            ("26.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-61625/38C75A42-C0A5-49AB-8DB1-0D31618617E2/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.3_23D127_Restore.ipsw"),
            ("26.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/047-90311/A91F8DEB-EF60-4571-8A16-81154C15F6F5/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.3.1_23D8133_Restore.ipsw"),
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-09212/2E89B1A1-1462-45AD-AB0F-301FCBC56358/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.4_23E246_Restore.ipsw"),
            ("26.4.1", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-28528/40A1B358-2D66-4974-9441-0ED88BCC5628/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.4.1_23E254_Restore.ipsw"),
            ("26.4.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-60809/BEBBE1E0-1A14-436B-8541-6F082F04DEB7/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.4.2_23E261_Restore.ipsw"),
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-39566/3DBC2822-E9B6-4D5B-9A74-A3B5E84315DF/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.5_23F77_Restore.ipsw"),
            ("26.5.2", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-25976/000BB0A6-045B-47FF-AE4E-D8BF722E24FD/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.5.2_23F84_Restore.ipsw"),
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-57200/196D099E-2EA7-46E3-8BDA-A06BFBBB01C4/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.6_23G71_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-74867/2D974F07-513F-4C4A-8B2D-816B22D03A24/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.6.1_23G83_Restore.ipsw"),
            ("26.6.2", "https://updates.cdn-apple.com/2026SummerFCS/c92fa0b5-4f21-4e74-8980-2926c7320a78/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.6.2_23G90_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026FallFCS/3d6d90ea-e942-4a86-834f-939769d6e3f4/iPad17,1,iPad17,2,iPad17,3,iPad17,4_27.0_24A437_Restore.ipsw"),
            ("27.0.1", "https://updates.cdn-apple.com/2026FallFCS/6074e110-d48d-40c2-b0e8-b611520941a3/iPad17,1,iPad17,2,iPad17,3,iPad17,4_27.0.1_24A446_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/b79b2e3c-6409-4d03-a01c-01b2a07cbabb/iPad17,1,iPad17,2,iPad17,3,iPad17,4_27.2_24B119_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/02c18e38-cadb-4d4e-a754-96c00d73e8eb/iPad17,1,iPad17,2,iPad17,3,iPad17,4_27.2.1_24B156_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/7013b3fc-0abe-4048-b4be-ff9fa0b29a6f/iPad17,1,iPad17,2,iPad17,3,iPad17,4_27.3_24C69_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/88ef775c-4a51-4f74-aef8-3ee37a572f50/iPad17,1,iPad17,2,iPad17,3,iPad17,4_27.3.1_24C101_Restore.ipsw"),
        ]),
    ]

    /// Native tvOS restore images. The HD also supplies the restore base
    /// for Apple TV 4K and HomeView 27.2 OTAs.
    static let tvReleases: [(devices: [String], releases: [(version: String, url: String)])] = [
        (devices: ["AppleTV5,3"], releases: [
            ("26.6", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-67287/F525C1FF-B49B-40AB-A5F4-A6F4A4847407/AppleTV5,3_26.6_23L773_Restore.ipsw"),
            ("26.6.1", "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/142-23175/686B5890-EE38-4DFD-9A0D-6848A994D337/AppleTV5,3_26.6.1_23L781_Restore.ipsw"),
        ]),
        (devices: ["HomeAccessory17,1", "HomeAccessory17,2"], releases: [
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/3f1c29a3-3ef4-4b35-b4fd-c3db59a4fe11/HomeAccessory17,1,HomeAccessory17,2_27.3_24V669_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/139a9ff9-719c-46d2-a193-1d8fcbca0154/HomeAccessory17,1,HomeAccessory17,2_27.3.1_24V690_Restore.ipsw"),
        ]),
    ]

    /// HomePod mini's native IPSWs. The boot chain still comes from cloudOS:
    /// the research board's for 26.5, rebuilt with the HomePod's kexts, and
    /// cloudOS 26.4 for 27, for which there is no HomePod recipe. These are
    /// research pairings, not a claim about Siri or Home pairing.
    static let homePodReleases: [(devices: [String], releases: [(version: String, url: String)])] = [
        (devices: ["AudioAccessory5,1"], releases: [
            ("26.5", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-40034/C2B2422A-6010-46B6-AF80-6D766EABA8D2/AudioAccessory5,1_26.5_23L471_Restore.ipsw"),
            ("27.0", "https://updates.cdn-apple.com/2026SFallFCS/a595a3b2-2c42-470a-9417-a705aaafa05c/AudioAccessory5,1_27.0_24J361_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/4ee5d3c9-158b-4ad9-95b4-6cfa9ac0f0d4/AudioAccessory5,1_27.2_24K122_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/f952d664-d8fd-46e3-894e-64dbdc4c01f3/AudioAccessory5,1_27.2.1_24K157_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/69f3f151-17b6-422f-8dd1-fbe06d6e2fec/AudioAccessory5,1_27.3_24K312_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/eb50197b-56cd-4e43-a703-ca0a70c675f0/AudioAccessory5,1_27.3.1_24K330_Restore.ipsw"),
        ]),
    ]

    /// Apple Watch releases. The watch boots the research board kernel of the
    /// newest cloudOS with a watch kernelcache recipe, rebuilt with the watchOS
    /// kexts of the release the recipe was made for.
    static let watchReleases: [(devices: [String], releases: [(version: String, url: String)])] = [
        (devices: ["Watch7,18"], releases: [
            ("26.4", "https://updates.cdn-apple.com/2026SpringFCS/fullrestores/122-09130/486B2E2B-DEDB-4DCF-80F0-7A84ED51B074/Watch7,18_26.4_23T240_Restore.ipsw"),
            ("27.2", "https://updates.cdn-apple.com/2026FallFCS/fullrestores/122-72904/D5EBE9D5-1530-43AD-AB84-9945467E37B0/Watch7,18_27.2_24S116_Restore.ipsw"),
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/fullrestores/142-53760/62EBB6DB-3881-4672-8906-9D2FC1603EFC/Watch7,18_27.2.1_24S132_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/142-75126/F2972761-9684-46E4-A121-A10D82562FF5/Watch7,18_27.3_24S310_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026WinterFCS/fullrestores/142-82533/16232868-A4BF-4A1B-9A74-0BF58A7AB05E/Watch7,18_27.3.1_24S320_Restore.ipsw"),
        ]),
    ]

    /// Apple Vision Pro releases, from the first a guest has shown its desktop
    /// on. visionOS 27 boots cloudOS 27.2's research board kernel (24B115),
    /// rebuilt with the vphone600 kexts; on cloudOS 26.4 it showed no picture.
    static let visionReleases: [(devices: [String], releases: [(version: String, url: String)])] = [
        (devices: ["RealityDevice14,1"], releases: [
            ("27.2.1", "https://updates.cdn-apple.com/2026FallFCS/6dde6100-c105-462d-81cc-99bdbd84de8b/Apple_Vision_Pro_27.2.1_24N124_Restore.ipsw"),
            ("27.3", "https://updates.cdn-apple.com/2026FallFCS/7896b2d9-5352-4ed1-b1a3-58b51bb2f714/Apple_Vision_Pro_27.3_24N311_Restore.ipsw"),
            ("27.3.1", "https://updates.cdn-apple.com/2026FallFCS/fe30979f-2cfd-4e84-be08-16a13cbae7a3/Apple_Vision_Pro_27.3.1_24N340_Restore.ipsw"),
        ]),
    ]

    /// iPhone XS Max releases, each paired with its own release's research board
    /// cloudOS: the 18.x kernelcache recipes rebuild that iOS 18 kernel with the
    /// cloudOS 26.1 vphone600 kexts. Kernel-first, linked by the kmutil of
    /// macOS 15 on any Mac (KernelCollectionToolchain), and only `minimal` boots it.
    static let iOS18ResearchBoardReleases: [(version: String, url: String, cloudOS: VPhoneCloudOSOption)] = [
        ("18.1", "https://updates.cdn-apple.com/2024FallFCS/fullrestores/072-12814/E17284F9-4885-4E16-840A-40DF173142B3/iPhone11,2,iPhone11,4,iPhone11,6_18.1_22B83_Restore.ipsw",
         .init(name: "cloudOS 18.1 (22B83)", url: "https://updates.cdn-apple.com/private-cloud-compute/729b85b9b89b4383e7dfafdf0f5867b8cd2f3e4e69b279c8785dc7d044e377b7")),
        ("18.2.1", "https://updates.cdn-apple.com/2024FallFCS/fullrestores/072-56807/7999846C-76E5-42DC-A3F0-96E5FD27FF44/iPhone11,2,iPhone11,4,iPhone11,6_18.2.1_22C161_Restore.ipsw",
         .init(name: "cloudOS 18.2.1 (22C161)", url: "https://updates.cdn-apple.com/private-cloud-compute/0aadbf7c7e768c73e1f0a6331fbcc96e3792a9f2176509f6225059fbad0bb6b6")),
        ("18.3.1", "https://updates.cdn-apple.com/2025WinterFCS/fullrestores/072-84318/BE724963-525E-4B8D-8E9F-018395E81BA2/iPhone11,2,iPhone11,4,iPhone11,6_18.3.1_22D72_Restore.ipsw",
         .init(name: "cloudOS 18.3.1 (22D72)", url: "https://updates.cdn-apple.com/private-cloud-compute/0ce2ff6ad1af4052bbabf38a4627506613ca5c2061e198888391a430357f0b39")),
        ("18.5", "https://updates.cdn-apple.com/2025SpringFCS/fullrestores/082-45658/0CEE897C-AD56-4422-BD70-FA3CB060E23C/iPhone11,2,iPhone11,4,iPhone11,6_18.5_22F76_Restore.ipsw",
         .init(name: "cloudOS 18.5 (22F76)", url: "https://updates.cdn-apple.com/private-cloud-compute/ceb5e5bde2427bf7a227b61ff307f79c4b9c701f46023262abd763758aea6453")),
        ("18.6", "https://updates.cdn-apple.com/2025SummerFCS/fullrestores/082-99059/7A2E93FF-79D9-4AD7-862B-5A4B812ADD90/iPhone11,2,iPhone11,4,iPhone11,6_18.6_22G86_Restore.ipsw",
         .init(name: "cloudOS 18.6 (22G86)", url: "https://updates.cdn-apple.com/private-cloud-compute/8b2181f68080c42ae57bb8bf516715841060ee3aaf8c0ff06e1cf627169ef574")),
        ("18.7", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/082-75719/D271E370-84A4-494D-8547-BDBE20AC1EEA/iPhone11,2,iPhone11,4,iPhone11,6_18.7_22H20_Restore.ipsw",
         .init(name: "cloudOS 18.7 (22H20)", url: "https://updates.cdn-apple.com/private-cloud-compute/9b0acae06a068476c5bf0c1ecdf686cf1ff4ead5a9dcf7429c7d86d01033ef9b")),
        ("18.7.2", "https://updates.cdn-apple.com/2025FallFCS/fullrestores/089-18690/1C111BF6-B55E-460B-AE63-5343B163CAE4/iPhone11,2,iPhone11,4,iPhone11,6_18.7.2_22H124_Restore.ipsw",
         .init(name: "cloudOS 18.7.2 (22H43)", url: "https://updates.cdn-apple.com/private-cloud-compute/d425a03c76f1ddb92a65a27d56e80beffe399605018d4d268f5ef8889d0ec9e7")),
    ]

    /// The cloudOS of an iOS 18 release's own major and minor version. Its
    /// paravirtual GPU driver is the one that release's userland can load.
    public static func iOS18CloudOS(forVersion version: String) -> VPhoneCloudOSOption? {
        let release = version.split(separator: ".").prefix(2).joined(separator: ".")
        return iOS18ResearchBoardReleases.first {
            $0.version.split(separator: ".").prefix(2).joined(separator: ".") == release
        }?.cloudOS
    }

    /// Full OTAs, oldest first. Each has an IPSW entry of its
    /// `baseVersion` for its OTA restore device. The keys
    /// are from AppleDB or the device's Pallas response.
    public static let otaReleases: [VPhoneOTARelease] = [
        // HomeView 27.2 (Pallas, 2026-10-30), staged over the Apple TV HD restore base.
        .init(
            productType: "HomeAccessory17,1",
            version: "27.2",
            build: "24V514",
            url: "https://updates.cdn-apple.com/2026FallFCS/0e08432f-4524-4949-ac8d-cddd47d4940f/com_apple_MobileAsset_SoftwareUpdate/91e6292d137569817d83050e9a21c6c93c25af6ab02fbaa7eeddb9ad5439b99a.aea",
            size: 6_509_559_808,
            key: "C6bVk4JwejgY6PfCJTX/nbrw/CtdphOG5EmsQMYe6As=",
            baseVersion: "26.6",
            minimumHostMacOS: VPhoneOTARelease.lzravenMinimumMacOS,
        ),
        .init(
            productType: "HomeAccessory17,2",
            version: "27.2",
            build: "24V514",
            url: "https://updates.cdn-apple.com/2026FallFCS/0e08432f-4524-4949-ac8d-cddd47d4940f/com_apple_MobileAsset_SoftwareUpdate/91e6292d137569817d83050e9a21c6c93c25af6ab02fbaa7eeddb9ad5439b99a.aea",
            size: 6_509_559_808,
            key: "C6bVk4JwejgY6PfCJTX/nbrw/CtdphOG5EmsQMYe6As=",
            baseVersion: "26.6",
            minimumHostMacOS: VPhoneOTARelease.lzravenMinimumMacOS,
        ),

        .init(
            productType: "AppleTV14,1",
            version: "26.6",
            build: "23L773",
            url: "https://updates.cdn-apple.com/2026SummerFCS/mobileassets/140-66625/46AFA27F-8E4E-4D21-AF03-8029192EF95D/com_apple_MobileAsset_SoftwareUpdate/9daea812eb5bdb959d1ea256bc95ad7258951fd5218eb3944d162ba868d463f7.aea",
            size: 4_764_729_344,
            key: "zm99NLG9ucGRIqHjpHC5BVHS3v55gz7bBmVfeizDMv0=",
        ),
        // tvOS 27 dropped the Apple TV HD, so the 27 userland goes over its
        // last IPSW. Its chunks are LZRAVEN, which only macOS 27 unpacks.
        .init(
            productType: "AppleTV14,1",
            version: "27.0",
            build: "24J361",
            url: "https://updates.cdn-apple.com/2026FallFCS/fbf3c544-b770-4756-9cca-abfb2d3cb65e/com_apple_MobileAsset_SoftwareUpdate/9bf3ad6ac49c25016599bbb77d8ea1c612cb745eb7ee9e502af1926c860b7e18.aea",
            size: 4_831_838_208,
            key: "L3wZrfSYx2pFDbJSYtEteNDspB26qBv0lxLlkWrKTYk=",
            baseVersion: "26.6",
            minimumHostMacOS: VPhoneOTARelease.lzravenMinimumMacOS,
        ),
        // Pallas SoftwareUpdate response, 2026-10-23: J265AP's only release
        // is the 27.2 beta. The 24K6120 asset alias points to this same archive;
        // use its restore build, 24K120, as with HomePod 27.2.
        .init(
            productType: "AppleTV18,1",
            version: "27.2",
            build: "24K120",
            url: "https://updates.cdn-apple.com/2026FallFCS/a0d11961-e437-45c7-8252-2d62f7e057b6/com_apple_MobileAsset_SoftwareUpdate/c6553d1b2d6e080adcd92fd8281e36a47dc870e22fb9d0ac057b4489916bcd9c.aea",
            size: 5_234_491_392,
            key: "B/S/c74WZgPJLoJc7BDr+IxDjtQZ2H8gUwWp7kq9RpI=",
            baseVersion: "26.6",
            minimumHostMacOS: 27,
        ),
        // Both full OTAs of tvOS 27.3.1 (Pallas, 2026-12-21). Pallas gives the
        // build as 24K6330 too; the archive is 24K330's.
        .init(
            productType: "AppleTV14,1",
            version: "27.3.1",
            build: "24K330",
            url: "https://updates.cdn-apple.com/2026FallFCS/34d43620-5439-480a-b8b6-1b97cd4690f5/com_apple_MobileAsset_SoftwareUpdate/84644fe77a035fdeb2e3631d223cffde200c96a229137a13fcbcfa386e2284ae.aea",
            size: 4_966_055_936,
            key: "Hdfz7Hc9KWn0UhFqPiPgyFzCLjqKyt1nr8uGUeeEst0=",
            baseVersion: "26.6",
            minimumHostMacOS: VPhoneOTARelease.lzravenMinimumMacOS,
        ),
        .init(
            productType: "AppleTV18,1",
            version: "27.3.1",
            build: "24K330",
            url: "https://updates.cdn-apple.com/2026FallFCS/a5c2315b-d3e7-4cd6-b83f-9dc37a0ef667/com_apple_MobileAsset_SoftwareUpdate/5db4421ee5d1c54ffe210f684391d8d15701b573f42340e01d76805b5a560e0a.aea",
            size: 5_301_600_256,
            key: "TXbHdjD3NQ5J5gEIIMzwUTZQ2K66RJsqlm1nRIRiwDE=",
            baseVersion: "26.6",
            minimumHostMacOS: VPhoneOTARelease.lzravenMinimumMacOS,
        ),
    ]

    /// The full OTA of `productType` at `build`, or nil when the catalog has none.
    public static func otaRelease(for productType: String, build: String) -> VPhoneOTARelease? {
        otaReleases.first { $0.productType == productType && $0.build == build }
    }

    /// The catalog OTA a firmware source names, by its URL or by the name the
    /// IPSW cache keeps it under, or nil for any other source.
    public static func otaRelease(source: String) -> VPhoneOTARelease? {
        let name = (source as NSString).lastPathComponent
        return otaReleases.first { $0.url == source || $0.fileName == name }
    }

    /// Shared assets can cover more than one board. Prefer the requested
    /// model while retaining mismatch diagnostics for an unrelated source.
    public static func otaRelease(source: String, preferring productType: String?) -> VPhoneOTARelease? {
        let name = (source as NSString).lastPathComponent
        let matches = otaReleases.filter { $0.url == source || $0.fileName == name }
        return matches.first { $0.productType == productType } ?? matches.first
    }

    /// The URL of the base device's IPSW `release` is restored over.
    public static func restoreBaseURL(for release: VPhoneOTARelease) -> String? {
        guard let device = VPhoneGuestDevice.named(release.productType) else { return nil }
        let base = device.otaRestoreBase ?? device
        let releases = (iPhoneReleases + iPadReleases + tvReleases + homePodReleases + watchReleases + visionReleases).first { $0.devices.contains(base.productType) }?.releases
        return releases?.first { $0.version == release.baseVersion }?.url
    }

    /// The IPSW a creation from `source` restores: the base device's when the
    /// source names a catalog OTA, else the source itself.
    public static func restoredIPSW(source: String, device: String?) -> String {
        otaRelease(source: source, preferring: device).flatMap(restoreBaseURL(for:)) ?? source
    }

    /// The version in the name Apple gives an IPSW, or nil for another name:
    /// `iPad_Pro_M4_26.0_23A341_Restore.ipsw` is 26.0.
    public static func version(ofIPSW source: String) -> String? {
        let parts = (source as NSString).lastPathComponent.split(separator: "_")
        guard parts.count >= 4, parts.last == "Restore.ipsw", let first = parts[parts.count - 3].first, first.isNumber else { return nil }
        return String(parts[parts.count - 3])
    }

    /// The device a source is for by its name: the one of a catalog OTA, or the
    /// first in Apple's name of an IPSW. Nil for another name.
    public static func device(ofSource source: String) -> VPhoneGuestDevice? {
        if let ota = otaRelease(source: source) { return .named(ota.productType) }
        let name = (source as NSString).lastPathComponent
        return VPhoneGuestDevice.known.first { name.hasPrefix($0.productType + "_") || name.hasPrefix($0.productType + ",") }
    }

    /// The catalog OTA whose userland a creation of `device` from `source` takes:
    /// the one the source names, or the one of the same version when the source is
    /// the IPSW of a base device. Nil for a device restored from its own IPSW.
    public static func userlandOTA(source: String, device: VPhoneGuestDevice?) -> VPhoneOTARelease? {
        if let named = otaRelease(source: source, preferring: device?.productType) { return named }
        guard let device, device.restoreBase != nil else { return nil }
        let own = otaReleases.filter { $0.productType == device.productType }
        let name = (source as NSString).lastPathComponent
        return own.first { $0.version == $0.baseVersion && (restoreBaseURL(for: $0) as NSString?)?.lastPathComponent == name } ?? own.last
    }

    /// The pairings for one guest device, oldest first: the iPhone17,3 list,
    /// or another model's releases, each with its `recommendedCloudOS`. Cellular
    /// iPads have their own device entries (sharing IPSWs with their Wi-Fi twins
    /// except `iPad15,8`, which ships its own).
    /// OTA releases are merged with the device's native restores. A same-version
    /// OTA uses its base IPSW URL and a later one names the OTA itself.
    /// An OTA a Mac running `hostMacOS` cannot unpack is left out,
    /// so the newest pairing, which a creation without sources takes, is one
    /// this Mac can build.
    public static func pairings(for device: String, hostMacOS: Int = VPhoneOTARelease.hostMacOS) -> [VPhoneFirmwarePairing] {
        guard let guest = VPhoneGuestDevice.named(device) else { return [] }
        if guest.notchedArtworkSubtype != nil {
            return iOS18ResearchBoardReleases.map { release in
                VPhoneFirmwarePairing(
                    device: guest.productType,
                    iosName: "iOS \(release.version)",
                    iosURL: release.url,
                    cloudosName: release.cloudOS.name,
                    cloudosURL: release.cloudOS.url,
                )
            }
        }
        guard guest.productType != VPhoneGuestDevice.iPhone17_3.productType else { return pairings }
        let otas = otaReleases.filter { $0.productType == guest.productType && $0.unpacks(onMacOS: hostMacOS) }
        var releases = (iPhoneReleases + iPadReleases + tvReleases + homePodReleases + watchReleases + visionReleases).first { $0.devices.contains(guest.productType) }?.releases ?? []
        releases += otas.compactMap { ota in
            guard let base = restoreBaseURL(for: ota) else { return nil }
            return (version: ota.version, url: ota.version == ota.baseVersion ? base : ota.url)
        }
        if !otas.isEmpty { releases.sort { $0.version.compare($1.version, options: .numeric) == .orderedAscending } }
        return releases.map { release in
            let cloudOS = recommendedCloudOS(for: guest.family, version: release.version)
            return VPhoneFirmwarePairing(
                device: guest.productType,
                iosName: "\(guest.family.osName) \(release.version)",
                iosURL: release.url,
                cloudosName: cloudOS.name,
                cloudosURL: cloudOS.url,
            )
        }
    }

    /// The cloudOS for `device`'s release at `url`, of `version`: its pairing's,
    /// else the one the rule gives that version on its family.
    public static func recommendedCloudOS(forDevice device: String, version: String, url: String) -> VPhoneCloudOSOption {
        let guest = VPhoneGuestDevice.named(device)
        let pairings = pairings(for: device)
        let name = "\((guest?.family ?? .iPhone).osName) \(version)"
        if let pairing = pairings.first(where: { $0.iosURL == url }) ?? pairings.first(where: { $0.iosName == name }) {
            return VPhoneCloudOSOption(name: pairing.cloudosName, url: pairing.cloudosURL)
        }
        // iPhone17,3's list is written out: a release it lacks takes the cloudOS
        // of the newest one before it in its major version.
        if guest == .iPhone17_3, let earlier = pairings.last(where: {
            isRelease(String($0.iosName.dropFirst("iOS ".count)), ofMajorAndNotNewerThan: version)
        }) {
            return VPhoneCloudOSOption(name: earlier.cloudosName, url: earlier.cloudosURL)
        }
        return recommendedCloudOS(for: guest?.family ?? .iPhone, version: version)
    }

    /// The cloudOS for a guest of `family` and `version`: the newest research
    /// board one whose kernelcache recipe fits it, for a guest that needs such a
    /// kernel, else the vphone600 one.
    static func recommendedCloudOS(for family: VPhoneGuestDevice.Family, version: String) -> VPhoneCloudOSOption {
        if needsResearchBoard(family, version: version), let own = researchBoardCloudOS(for: family, version: version) {
            return own
        }
        // The TV presets are made for the kernel of the newest one.
        return family.usesTVOS ? newestVPhone600CloudOS.option : vphone600CloudOS(forVersion: version)
    }

    /// Whether a vphone600 kernel does not serve the guest, or serves it less well
    /// than one with a fitting recipe.
    private static func needsResearchBoard(_ family: VPhoneGuestDevice.Family, version: String) -> Bool {
        switch family {
        case .watch, .homePod: hasOwnRecipe(family)
        // visionOS shows an empty window on the kernel of an earlier major version.
        case .vision: (majorVersion(version) ?? 0) > (majorVersion(newestVPhone600CloudOS.version) ?? 0)
        // Their presets patch the 26.4 kernel for later releases, and it needs no
        // rebuild. Of the iPhones only iPhone17,3 is paired with a newer kernel
        // (`pairings`); an Apple TV HD's TPRO patch covers no other.
        case .iPhone, .iPad, .appleTV, .homeView: false
        }
    }

    private static var newestVPhone600CloudOS: (version: String, option: VPhoneCloudOSOption) {
        vphone600CloudOS[vphone600CloudOS.endIndex - 1]
    }

    /// The newest cloudOS with vphone600 components that is not newer than the
    /// guest's release, else the oldest. For a version that is not a number, the
    /// newest.
    static func vphone600CloudOS(forVersion version: String) -> VPhoneCloudOSOption {
        guard majorVersion(version) != nil else { return newestVPhone600CloudOS.option }
        return (vphone600CloudOS.last { VPhoneFirmwareIndex.compareVersions($0.version, version) != .orderedDescending } ?? vphone600CloudOS[0]).option
    }

    /// Distinct cloudOS images (first-seen order) for the "choose the cloudOS" prompt.
    public static var cloudOSOptions: [VPhoneCloudOSOption] {
        var seen = Set<String>()
        var out: [VPhoneCloudOSOption] = []
        for p in pairings where seen.insert(p.cloudosName).inserted {
            out.append(VPhoneCloudOSOption(name: p.cloudosName, url: p.cloudosURL))
        }
        for o in researchBoardCloudOS.map(\.option) where seen.insert(o.name).inserted {
            out.append(o)
        }
        return out
    }

    /// JSON-friendly projection of the catalog: each build with its recommended
    /// cloudOS, for the iPhone and then per guest device, as this Mac can build
    /// them.
    public static var report: VPhoneFirmwareCatalogReport {
        report(hostMacOS: VPhoneOTARelease.hostMacOS)
    }

    /// The report for a Mac running `hostMacOS`.
    public static func report(hostMacOS: Int) -> VPhoneFirmwareCatalogReport {
        func entries(_ pairings: [VPhoneFirmwarePairing]) -> [VPhoneFirmwareCatalogReport.Entry] {
            pairings.map {
                let ota = otaRelease(source: $0.iosURL, preferring: $0.device)
                let base = ota.flatMap(restoreBaseURL(for:)).map { ($0 as NSString).lastPathComponent }
                return .init(
                    ios: .init(
                        name: $0.iosName,
                        url: $0.iosURL,
                        build: ota?.build,
                        files: ota.map { ["\(VPhoneOTARelease.cacheDirectoryName)/\($0.fileName)"] + (base.map { [$0] } ?? []) },
                    ),
                    recommendedCloudOS: .init(name: $0.cloudosName, url: $0.cloudosURL),
                    matchingCloudOS: $0.matchingCloudOS.map { .init(name: $0.name, url: $0.url) },
                    space: {
                        let guest = VPhoneGuestDevice.named($0.device)
                        return VPhoneCreationSpace(
                            device: guest,
                            version: version(ofIPSW: restoredIPSW(source: $0.iosURL, device: $0.device)),
                            ota: userlandOTA(source: $0.iosURL, device: guest),
                        )
                    }($0),
                )
            }
        }
        return VPhoneFirmwareCatalogReport(
            device: device,
            pairings: entries(pairings),
            devices: VPhoneGuestDevice.known.compactMap { guest in
                let pairings = pairings(for: guest.productType, hostMacOS: hostMacOS)
                guard !pairings.isEmpty else { return nil }
                return .init(
                    productType: guest.productType,
                    name: guest.productName,
                    family: guest.family.rawValue,
                    pairings: entries(pairings),
                )
            },
        )
    }
}

// MARK: - VPhoneFirmwareCatalogReport

/// Codable view of the firmware catalog for `fw catalog --json`.
///
/// `device` and `pairings` are the iPhone17,3 list that Launchpad releases
/// before iPad guests read; `devices` repeats it and adds every iPad.
public struct VPhoneFirmwareCatalogReport: Codable, Equatable, Sendable {
    public struct Firmware: Codable, Equatable, Sendable {
        public let name: String
        public let url: String
        /// The build, when `url`'s file name does not carry it: an OTA's.
        public let build: String?
        /// The files `fw prepare` needs in the IPSW cache, relative to it, when
        /// `url`'s file alone is not all: an OTA in `ota/` and the base IPSW it
        /// is restored over. Absent for an IPSW.
        public let files: [String]?
        public init(name: String, url: String, build: String? = nil, files: [String]? = nil) {
            self.name = name; self.url = url; self.build = build; self.files = files
        }
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let ios: Firmware
        public let recommendedCloudOS: Firmware
        /// The release's own cloudOS, on the research board, when one exists
        /// (`VPhoneFirmwarePairing.matchingCloudOS`).
        public let matchingCloudOS: Firmware?
        /// The disk space a creation takes. Absent from bundles before 3.3.3,
        /// whose `cfw install` asks for 50 GiB.
        public let space: VPhoneCreationSpace?
        public init(
            ios: Firmware,
            recommendedCloudOS: Firmware,
            matchingCloudOS: Firmware? = nil,
            space: VPhoneCreationSpace? = nil,
        ) {
            self.ios = ios
            self.recommendedCloudOS = recommendedCloudOS
            self.matchingCloudOS = matchingCloudOS
            self.space = space
        }
    }

    /// One guest device and its pairings, oldest first.
    public struct Device: Codable, Equatable, Sendable {
        /// The product type `fw prepare --device` takes.
        public let productType: String
        /// The marketing name, such as `iPad mini (A17 Pro)`.
        public let name: String
        /// The guest's `VPhoneGuestDevice.Family`, such as `iPhone` or `vision`.
        public let family: String
        public let pairings: [Entry]
        /// `kernel-first` made Launchpad up to 2.17 ask for an ssh builder for
        /// the iOS 18 guests. Every mix is now linked here by the kmutil its
        /// base names, so this is never set.
        public let kernelcacheLayout: String?
        public init(productType: String, name: String, family: String, pairings: [Entry], kernelcacheLayout: String? = nil) {
            self.productType = productType
            self.name = name
            self.family = family
            self.pairings = pairings
            self.kernelcacheLayout = kernelcacheLayout
        }
    }

    public let device: String
    public let pairings: [Entry]
    public let devices: [Device]

    public init(device: String, pairings: [Entry], devices: [Device]) {
        self.device = device
        self.pairings = pairings
        self.devices = devices
    }
}
