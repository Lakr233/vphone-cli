import Foundation

// MARK: - VPhoneCreationSpace

/// The disk space a creation takes until `cfw install` has finished, in GB
/// (10^9 bytes): what `vm create` compares with the free space, and what New
/// Machine shows (`fw catalog --json`).
///
/// The most is in use when `cfw install` starts: the IPSWs, which stay in the
/// cache, the unpacked restore tree, the disk with the restored system, and the
/// space `cfw install` asks for. The `minimal` preset has its peak at the end of
/// the restore: the restore tree holds the encrypted merged image, and the disk
/// the same system again. Its `cfw install` writes nothing and asks for nothing.
/// The size of the virtual disk is not part of it: `Disk.img` is sparse, so a
/// larger one takes no more.
///
/// Measured: a creation with an iPhone19,4 on iOS 27.2, one with `minimal` and an
/// iPhone11,6 on iOS 18.7.2, the merged image of an iPhone on iOS 27.0.1, the disk
/// of an Apple Vision Pro, and the size of every IPSW in the catalog. Everything
/// else is CALCULATED from Apple's files, `minimal` with iOS 27 too. Disks: the raw
/// size of the system image of one to four releases, rounded up.
public struct VPhoneCreationSpace: Codable, Equatable, Sendable {
    public let ipswGB: Int
    /// 0 for a device restored from its own IPSW.
    public let otaGB: Int
    public let cloudOSGB: Int
    /// Everything but the downloads.
    public let buildGB: Int
    /// The same with a preset that merges the system image before the restore
    /// (`minimal`). Nothing enforces this number later.
    public let restoredSystemBuildGB: Int

    /// `minimal` copies the system and the cryptexes file by file into one image,
    /// where they take more room than in Apple's. Measured on an iPhone with iOS
    /// 27.0.1: 15.2 GB for a system image of 10.5, 8.5 GB for cryptexes of 6.3.
    static let mergedSystemGrowth = 1.45
    static let mergedCryptexesGB = 8.5

    /// The merged image encrypted for the restore, as a share of it. Measured with
    /// iOS 18.7.2: 8.3 GB of 18.8.
    static let encryptedShare = 0.5

    /// What a `minimal` restore takes beside its files, part of it swap for the
    /// virtual machine. Measured: 4.4 GB.
    static let restoreOverheadGB = 5.0

    /// What `minimal` leaves free at its peak.
    static let restoreReserveGB = 5.0

    /// The macOS recovery image that `fw patch` downloads once for `kmutil`, where
    /// it rebuilds the kernelcache.
    static let recoveryImageGB = 1.3

    static let cloudOSIPSWGB = 1.2

    /// The free space a full `cfw install` asks for: what it takes, and at least
    /// 6 GiB more.
    ///
    /// - An iPhone or iPad: 13.3 GiB, measured, for the decrypted SystemOS cryptex
    ///   and its copy on the disk.
    /// - Apple Vision Pro and HomeView: 0.1 GiB, measured. Their systems, like the
    ///   other ones of tvOS, have no cryptexes to copy. They ask for the 10 GiB of
    ///   an environment update.
    /// - An Apple TV, HomePod or HomeView whose userland comes from an OTA: 2.3 times
    ///   the size of the OTA, for a System volume that is written anew. Measured on a
    ///   HomePod mini: 6.5 GiB for an OTA of 2.8. The largest OTA in the catalog has
    ///   6.1 GiB, so 14. The old disk keeps its blocks until the install has finished.
    /// - An iPhone or iPad updated by a full OTA: not measured. It writes the
    ///   System volume anew and decrypts the OS image and the cryptexes beside it,
    ///   so it keeps the 50 GiB that every install asked for up to 3.3.2.
    public static func customFirmwareInstallGiB(family: VPhoneGuestDevice.Family, hasOTA: Bool) -> Int64 {
        switch family {
        case .iPhone, .iPad: hasOTA ? formerInstallGiB : 20
        case .appleTV, .homePod, .homeView: hasOTA ? 20 : 10
        case .vision: 10
        case .watch: 20
        }
    }

    public static let formerInstallGiB: Int64 = 50

    /// The smallest and the largest IPSW in the catalog, by major version. 0 when
    /// the smallest is not known.
    static func ipswGB(of family: VPhoneGuestDevice.Family, major: Int?) -> ClosedRange<Double> {
        switch (family, major) {
        case (.iPhone, 18?): 8.2 ... 9.9
        case (.iPhone, 26?): 9.5 ... 11.6
        case (.iPhone, 27?): 10.9 ... 13.5
        case (.iPhone, _): 0 ... 13.5
        case (.iPad, 26?): 9.4 ... 11
        case (.iPad, 27?): 10.7 ... 12.3
        case (.iPad, _): 0 ... 12.3
        case (.appleTV, _): 0 ... 5.3
        case (.homePod, _): 0 ... 4.3
        case (.homeView, _): 0 ... 8.6
        case (.watch, _): 0 ... 6.9
        case (.vision, _): 0 ... 13.1
        }
    }

    /// The disk after the restore.
    static func diskGB(of family: VPhoneGuestDevice.Family) -> Double {
        switch family {
        case .iPhone: 11
        case .iPad: 10
        case .appleTV: 9
        case .homePod: 7
        case .homeView, .watch: 12
        // Measured: 15 GB, for a system image of 17.8.
        case .vision: 15
        }
    }

    init(ipswGB: Int, otaGB: Int, cloudOSGB: Int, buildGB: Int, restoredSystemBuildGB: Int) {
        self.ipswGB = ipswGB
        self.otaGB = otaGB
        self.cloudOSGB = cloudOSGB
        self.buildGB = buildGB
        self.restoredSystemBuildGB = restoredSystemBuildGB
    }

    /// An estimate, on the safe side, for `device` (an iPhone when unknown)
    /// restored from an IPSW of `version`. `ota` is the OTA its userland comes
    /// from; `hasOTA` says so for one that is not in the catalog.
    public init(device: VPhoneGuestDevice?, version: String?, ota: VPhoneOTARelease? = nil, hasOTA: Bool = false) {
        let base = Base(device: device, version: version, ota: ota, hasOTA: hasOTA)
        // Unpacked, the files take about 2 % more. The payload of the OTA is
        // copied into the machine folder.
        let tree = (base.ipsw.upperBound + Self.cloudOSIPSWGB) * 1.02 + base.ota + Self.recoveryImageGB
        let disk = Self.diskGB(of: base.family)
        let hasCryptexes = [.iPhone, .iPad].contains(base.family)
        let mergedGB = disk * Self.mergedSystemGrowth + (hasCryptexes ? Self.mergedCryptexesGB : 0)
        self.init(
            ipswGB: Int(base.ipsw.upperBound.rounded(.up)),
            otaGB: Int(base.ota.rounded(.up)),
            cloudOSGB: Int(Self.cloudOSIPSWGB.rounded(.up)),
            buildGB: Int((tree + disk + base.install).rounded(.up)),
            restoredSystemBuildGB: Int(
                (tree + mergedGB * (1 + Self.encryptedShare) + Self.restoreOverheadGB + Self.restoreReserveGB).rounded(.up),
            ),
        )
    }

    /// What such a creation takes in any case, without a reserve and without
    /// anything that is only calculated: the smallest IPSW, the same again
    /// unpacked, and what `cfw install` refuses to start without. Only this is a
    /// reason to refuse a creation: a wrong estimate must not lock anybody out.
    public static func minimum(
        device: VPhoneGuestDevice?, version: String?, ota: VPhoneOTARelease? = nil, hasOTA: Bool = false,
    ) -> VPhoneCreationSpace {
        let base = Base(device: device, version: version, ota: ota, hasOTA: hasOTA)
        // Measured: 10.3 GB on an iPhone19,4 with iOS 27.2, which has the largest
        // IPSW. This is the part of it for the smallest one of iOS 27.
        let disk = device?.family == .iPhone && base.major == 27 ? 8.0 : 0
        return VPhoneCreationSpace(
            ipswGB: Int(base.ipsw.lowerBound),
            otaGB: Int(base.ota),
            cloudOSGB: Int(cloudOSIPSWGB),
            buildGB: Int(base.ipsw.lowerBound + disk + base.install),
            restoredSystemBuildGB: Int(base.ipsw.lowerBound),
        )
    }

    /// What both numbers start from, in GB.
    private struct Base {
        let family: VPhoneGuestDevice.Family
        let major: Int?
        let ipsw: ClosedRange<Double>
        let ota: Double
        let install: Double

        init(device: VPhoneGuestDevice?, version: String?, ota: VPhoneOTARelease?, hasOTA: Bool) {
            let hasOTA = hasOTA || ota != nil
            // An OTA is restored over the IPSW of its base device.
            family = (hasOTA ? device?.otaRestoreBase ?? device : device)?.family ?? .iPhone
            major = version.flatMap { Int($0.prefix { $0 != "." }) }
            let known = VPhoneCreationSpace.ipswGB(of: family, major: major)
            // An unknown device is counted as an iPhone, but nothing is certain.
            ipsw = (device == nil ? 0 : known.lowerBound) ... known.upperBound
            self.ota = Double(ota?.size ?? 0) / 1e9
            install = Double(VPhoneCreationSpace.customFirmwareInstallGiB(family: device?.family ?? .iPhone, hasOTA: hasOTA) << 30) / 1e9
        }
    }
}

// MARK: - Downloads

/// Which files a creation still has to download.
public struct VPhoneCreationDownloads: Equatable, Sendable {
    let ipsw: Bool
    let ota: Bool
    let cloudOS: Bool

    init(ipsw: Bool, ota: Bool, cloudOS: Bool) {
        self.ipsw = ipsw
        self.ota = ota
        self.cloudOS = cloudOS
    }

    /// The sources are paths or URLs, as `vm create` takes them. `isHere` says
    /// whether an IPSW is a file on this Mac or in `cache`.
    public init(
        iPhoneSource: String,
        cloudOSSource: String,
        otaSource: String?,
        ota: VPhoneOTARelease?,
        device: VPhoneGuestDevice?,
        cache: URL,
        isHere: (String) -> Bool,
    ) {
        let named = VPhoneFirmwareCatalog.otaRelease(source: iPhoneSource, preferring: device?.productType)
        ipsw = !isHere(VPhoneFirmwareCatalog.restoredIPSW(source: iPhoneSource, device: device?.productType))
        cloudOS = !isHere(cloudOSSource)
        let otaFiles = [
            (otaSource ?? (named == nil ? nil : iPhoneSource)).map { source in
                URL(string: source).flatMap { $0.isFileURL ? $0.path : nil } ?? (source as NSString).expandingTildeInPath
            },
            ota.map { cache.appendingPathComponent(VPhoneOTARelease.cacheDirectoryName).appendingPathComponent($0.fileName).path },
        ]
        self.ota = ota != nil && !otaFiles.compactMap(\.self).contains(where: FileManager.default.fileExists)
    }
}

// MARK: - Check

public extension VPhoneCreationSpace {
    /// The GB each volume must have free: the machine's for the build and the
    /// cache's for the files that are not there yet. One entry when both folders
    /// are on the same volume.
    internal func required(
        _ downloads: VPhoneCreationDownloads,
        restoredSystem: Bool,
        sameVolume: Bool,
    ) -> (machine: Int, cache: Int) {
        let build = restoredSystem ? restoredSystemBuildGB : buildGB
        let files = (downloads.ipsw ? ipswGB : 0) + (downloads.ota ? otaGB : 0) + (downloads.cloudOS ? cloudOSGB : 0)
        return sameVolume ? (build + files, 0) : (build, files)
    }

    /// What is missing for a creation in `machines`, or nil. `free` says which
    /// free space of a volume counts; one that does not say how much it has is
    /// never short.
    func shortage(
        machines: URL,
        cache: URL,
        downloads: VPhoneCreationDownloads,
        restoredSystem: Bool,
        free: (VPhoneVolumeSpace) -> Int64?,
    ) -> VPhoneCreationSpaceError? {
        let machineVolume = VPhoneVolumeSpace(containing: machines), cacheVolume = VPhoneVolumeSpace(containing: cache)
        let needed = required(downloads, restoredSystem: restoredSystem, sameVolume: machineVolume?.device == cacheVolume?.device)
        for (volume, gigabytes) in [(machineVolume, needed.machine), (cacheVolume, needed.cache)] {
            guard let volume, let free = free(volume), free < Int64(gigabytes) * 1_000_000_000 else { continue }
            return VPhoneCreationSpaceError(neededGB: gigabytes, freeGB: Int(free / 1_000_000_000), path: volume.path)
        }
        return nil
    }
}

/// The error is about a minimum. The same numbers of an estimate are a warning.
public struct VPhoneCreationSpaceError: Error, LocalizedError, CustomStringConvertible, Equatable {
    let neededGB: Int
    let freeGB: Int
    let path: String

    public var warning: String {
        "This creation can take \(neededGB) GB on the volume holding \(path), and \(freeGB) GB are free."
    }

    public var description: String {
        "Not enough disk space: this creation needs at least \(neededGB) GB on the volume holding \(path), "
            + "and \(freeGB) GB are free. Free up space, then run vm create again."
    }

    public var errorDescription: String? {
        description
    }
}

// MARK: - VPhoneVolumeSpace

/// The volume that holds a folder, which need not exist yet.
public struct VPhoneVolumeSpace {
    public let path: String
    public let device: dev_t

    public init?(containing folder: URL) {
        var folder = folder.standardizedFileURL
        var metadata = stat()
        while stat(folder.path, &metadata) != 0 {
            guard folder.path != "/" else { return nil }
            folder.deleteLastPathComponent()
        }
        // `resourceValues` answers for the volume a link is on, not for the one
        // it leads to.
        guard let resolved = realpath(folder.path, nil) else { return nil }
        defer { free(resolved) }
        path = String(cString: resolved)
        device = metadata.st_dev
    }

    /// What can be written now. Nil when the volume does not say.
    public var freeBytes: Int64? {
        var info = statfs()
        guard statfs(path, &info) == 0, info.f_bavail > 0 else { return nil }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    /// The same with what macOS says it could free for something important, as
    /// Finder shows it. That is a promise at most: while a creation filled a disk
    /// by 26 GiB, this number went down by 36.
    public var reclaimableBytes: Int64? {
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        // Some external volumes report 0.
        let bytes = max(values?.volumeAvailableCapacityForImportantUsage ?? 0, freeBytes ?? 0)
        return bytes > 0 ? bytes : nil
    }

    /// Whether a full `cfw install` that asks for `gibibytes` may start. It writes
    /// 13 GiB within two minutes, so the space must really be free. An install with
    /// the former 50 GiB, counted as before, may start too: nothing that worked
    /// then is refused now.
    public func hasRoomForInstall(gibibytes: Int64) -> Bool {
        Self.hasRoomForInstall(gibibytes: gibibytes, free: freeBytes ?? 0, reclaimable: reclaimableBytes ?? 0)
    }

    static func hasRoomForInstall(gibibytes: Int64, free: Int64, reclaimable: Int64) -> Bool {
        free > gibibytes << 30 || reclaimable > VPhoneCreationSpace.formerInstallGiB << 30
    }
}
