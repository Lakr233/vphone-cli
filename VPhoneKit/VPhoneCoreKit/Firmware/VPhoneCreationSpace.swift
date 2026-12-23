import Foundation

// MARK: - VPhoneCreationSpace

/// The disk space a creation takes until `cfw install` has finished, in GB
/// (10^9 bytes): what `vm create` checks before it downloads anything, and what
/// New Machine shows (`fw catalog --json`).
///
/// The most is in use when `cfw install` starts: the IPSWs, which stay in the
/// cache, the unpacked restore tree, the disk with the restored system, and the
/// space `cfw install` asks for. The `minimal` preset has its peak earlier, in
/// `fw patch`, which holds the merged system image twice; its `cfw install`
/// writes nothing and asks for nothing. The size of the virtual disk is not part
/// of it: `Disk.img` is sparse, so a larger one takes no more.
///
/// Measured: a creation with an iPhone19,4 on iOS 27.2, the merged image of an
/// iPhone and the disk of an Apple Vision Pro. Everything else is CALCULATED from
/// Apple's files. IPSWs: the largest of the family in the catalog. Disks: the raw
/// size of the system image of one to four releases, rounded up.
public struct VPhoneCreationSpace: Codable, Equatable, Sendable {
    /// The device's IPSW and, for a release that has one, its OTA.
    public let firmwareGB: Int
    public let cloudOSGB: Int
    /// Everything but the downloads.
    public let buildGB: Int
    /// The same with a preset that merges the system image before the restore
    /// (`minimal`). Nothing enforces this number later.
    public let restoredSystemBuildGB: Int

    /// The free space a full `cfw install` asks for. On an iPhone it takes
    /// 13.3 GiB, measured: the decrypted SystemOS cryptex and its copy on the disk.
    /// Not measured: the unpacked OTA of an Apple TV 4K is 12 GiB in Apple's files
    /// and may take more on the disk. The Launchpad helper has the same number
    /// (`VPhoneLaunchpadHelperFirmwareAdmission.freeSpacePerRun`).
    public static let customFirmwareInstallGiB: Int64 = 20

    /// `minimal` copies the system and the cryptexes file by file into one image,
    /// where they take more room than in Apple's. Measured on an iPhone with iOS
    /// 27.0.1: 15.2 GB for a system image of 10.5, 8.5 GB for cryptexes of 6.3.
    static let mergedSystemGrowth = 1.45
    static let mergedCryptexesGB = 8.5

    /// What `minimal` leaves free at its peak.
    static let mergeReserveGB = 5.0

    /// The macOS recovery image that `fw patch` downloads once for `kmutil`, where
    /// it rebuilds the kernelcache.
    static let recoveryImageGB = 1.3

    static let cloudOSIPSWGB = 1.2

    /// The device's IPSW and the disk after the restore.
    static func sizes(of family: VPhoneGuestDevice.Family) -> (ipsw: Double, disk: Double) {
        switch family {
        case .iPhone: (13.5, 11)
        case .iPad: (12.3, 10)
        case .appleTV: (5.3, 9)
        case .homePod: (4.3, 7)
        case .homeView: (8.6, 12)
        case .watch: (6.9, 12)
        // The one measured disk: 15 GB, for a system image of 17.8.
        case .vision: (13.1, 15)
        }
    }

    init(firmwareGB: Int, cloudOSGB: Int, buildGB: Int, restoredSystemBuildGB: Int) {
        self.firmwareGB = firmwareGB
        self.cloudOSGB = cloudOSGB
        self.buildGB = buildGB
        self.restoredSystemBuildGB = restoredSystemBuildGB
    }

    /// For `device`, an iPhone when unknown, with the userland of `ota`.
    public init(device: VPhoneGuestDevice?, ota: VPhoneOTARelease? = nil) {
        // An OTA is restored over the IPSW of its base device.
        let restored = ota == nil ? device : device?.otaRestoreBase ?? device
        let sizes = Self.sizes(of: restored?.family ?? .iPhone)
        let otaGB = Double(ota?.size ?? 0) / 1e9
        let installGB = Double(Self.customFirmwareInstallGiB << 30) / 1e9
        // Unpacked, the files take about 2 % more. The payload of the OTA is
        // copied into the machine folder.
        let tree = (sizes.ipsw + Self.cloudOSIPSWGB) * 1.02 + otaGB + Self.recoveryImageGB
        let hasCryptexes = [.iPhone, .iPad].contains(restored?.family ?? .iPhone)
        let mergedGB = sizes.disk * Self.mergedSystemGrowth + (hasCryptexes ? Self.mergedCryptexesGB : 0)
        firmwareGB = Int((sizes.ipsw + otaGB).rounded(.up))
        cloudOSGB = Int(Self.cloudOSIPSWGB.rounded(.up))
        buildGB = Int((tree + sizes.disk + installGB).rounded(.up))
        restoredSystemBuildGB = Int((tree + 2 * mergedGB + Self.mergeReserveGB).rounded(.up))
    }
}

// MARK: - Check

public extension VPhoneCreationSpace {
    /// The GB each volume must have free: the machine's for the build and the
    /// cache's for the files that are not there yet. One entry when both folders
    /// are on the same volume.
    func required(
        firmwareIsLocal: Bool,
        cloudOSIsLocal: Bool,
        restoredSystem: Bool,
        sameVolume: Bool,
    ) -> (machine: Int, cache: Int) {
        let build = restoredSystem ? restoredSystemBuildGB : buildGB
        let downloads = (firmwareIsLocal ? 0 : firmwareGB) + (cloudOSIsLocal ? 0 : cloudOSGB)
        return sameVolume ? (build + downloads, 0) : (build, downloads)
    }

    /// Refuses a creation in `machines` that the disk cannot hold. `iPhoneSource`
    /// and `cloudOSSource` are paths or URLs; a file that is already in `cache`
    /// or on this Mac needs no space, nor does an OTA given as a file
    /// (`otaIsLocal`).
    func check(
        machines: URL,
        cache: URL,
        iPhoneSource: String,
        cloudOSSource: String,
        ota: VPhoneOTARelease?,
        otaIsLocal: Bool = false,
        restoredSystem: Bool,
        isLocal: (String) -> Bool,
    ) throws {
        let otaFile = ota.map { cache.appendingPathComponent(VPhoneOTARelease.cacheDirectoryName).appendingPathComponent($0.fileName) }
        let hasOTA = otaIsLocal || otaFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? true
        let base = ota.flatMap(VPhoneFirmwareCatalog.restoreBaseURL(for:)) ?? iPhoneSource
        let machineVolume = VPhoneVolumeSpace(containing: machines), cacheVolume = VPhoneVolumeSpace(containing: cache)
        let needed = required(
            firmwareIsLocal: isLocal(base) && hasOTA,
            cloudOSIsLocal: isLocal(cloudOSSource),
            restoredSystem: restoredSystem,
            sameVolume: machineVolume?.device == cacheVolume?.device,
        )
        for (volume, gigabytes) in [(machineVolume, needed.machine), (cacheVolume, needed.cache)] {
            // A volume that does not say how much is free is not refused.
            guard let volume, let free = volume.freeBytes, free < Int64(gigabytes) * 1_000_000_000 else { continue }
            throw VPhoneCreationSpaceError(neededGB: gigabytes, freeGB: Int(free / 1_000_000_000), path: volume.path)
        }
    }
}

public struct VPhoneCreationSpaceError: Error, LocalizedError, CustomStringConvertible, Equatable {
    let neededGB: Int
    let freeGB: Int
    let path: String

    public var shortage: String {
        "This creation needs about \(neededGB) GB on the volume holding \(path), and \(freeGB) GB are free."
    }

    public var description: String {
        "Not enough disk space: \(shortage) Free up space, then run vm create again."
    }

    public var errorDescription: String? {
        description
    }
}

// MARK: - VPhoneVolumeSpace

/// The volume that holds a folder, which need not exist yet.
struct VPhoneVolumeSpace {
    let path: String
    let device: dev_t

    init?(containing folder: URL) {
        var folder = folder.standardizedFileURL
        var metadata = stat()
        while stat(folder.path, &metadata) != 0 {
            guard folder.path != "/" else { return nil }
            folder.deleteLastPathComponent()
        }
        path = folder.path
        device = metadata.st_dev
    }

    /// Nil when the volume does not say.
    var freeBytes: Int64? {
        let values = try? URL(fileURLWithPath: path)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // Some external volumes report 0 for the first.
        let free = max(values?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values?.volumeAvailableCapacity ?? 0))
        return free > 0 ? free : nil
    }
}
