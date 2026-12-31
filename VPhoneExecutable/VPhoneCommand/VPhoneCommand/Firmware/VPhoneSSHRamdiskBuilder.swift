import Compression
import CryptoKit
import Darwin
import FirmwarePatcher
import Foundation
import Img4tool
import VPhoneCoreKit

// MARK: - VPhoneSSHRamdiskBuilder

/// Builds, caches, and stages a direct-boot SSH Ramdisk for a vphone VM.
///
/// Extracts `RestoreRamDisk` and `RestoreTrustCache` on demand from the local
/// IPSW cache (`~/.vphone/ipsws`) or an explicit `--ipsw`, expands the raw APFS
/// image unprivileged, installs the bundled `ramdisk-*` userland (Dropbear SSH,
/// SFTP server, `posix_spawn`-only shell, `ramdisk-box` coreutils + mount/snaputil
/// helpers), injects host SSH public keys, merges a TrustCache v2 with REM
/// flags (`0xC0`), and stages `<vmDir>/.ramdisk-fw/` without touching `<vmDir>/hv-fw/`.
enum VPhoneSSHRamdiskBuilder {
    /// SHA-256 hex digest of default fallback password `"alpine"`.
    private static let defaultPasswordSHA256 =
        "937e8d5fbb48bd4949536cd65b8d35c426b80d2f830c5c308e2cdec422ae2244"

    private static let payloadBinaryNames = [
        "ramdisk-init",
        "ramdisk-dropbear",
        "ramdisk-sftp-server",
        "ramdisk-sh",
        "ramdisk-box",
    ]

    private static let ramdiskBoxApplets: [(dir: String, name: String)] = [
        ("usr/sbin", "mount_filesystems"),
        ("usr/sbin", "unmount_filesystems"),
        ("usr/bin", "snaputil"),
        ("sbin", "umount"),
        ("bin", "ls"),
        ("bin", "cp"),
        ("bin", "chmod"),
        ("usr/sbin", "chown"),
        ("usr/bin", "stat"),
        ("bin", "df"),
        ("usr/bin", "du"),
        ("usr/bin", "find"),
        ("usr/bin", "grep"),
        ("usr/bin", "head"),
        ("usr/bin", "tail"),
        ("usr/bin", "wc"),
        ("usr/bin", "cut"),
        ("usr/bin", "sort"),
        ("usr/bin", "uniq"),
        ("usr/bin", "tr"),
        ("usr/bin", "touch"),
        ("usr/bin", "readlink"),
        ("usr/bin", "realpath"),
        ("usr/bin", "basename"),
        ("usr/bin", "dirname"),
        ("bin", "pwd"),
        ("usr/bin", "id"),
        ("usr/bin", "whoami"),
        ("usr/bin", "uname"),
        ("usr/bin", "env"),
        ("usr/bin", "printenv"),
        ("bin", "sleep"),
        ("bin", "sync"),
        ("bin", "date"),
        ("usr/bin", "clear"),
        ("usr/bin", "xxd"),
        ("usr/bin", "hexdump"),
        ("usr/bin", "sha256sum"),
        ("usr/bin", "shasum"),
        ("usr/bin", "which"),
        ("bin", "dd"),
        ("bin", "kill"),
        ("bin", "ps"),
        ("sbin", "ifconfig"),
        ("usr/bin", "tar"),
        ("usr/bin", "gzip"),
        ("usr/bin", "gunzip"),
        ("usr/bin", "zcat"),
    ]

    enum BuilderError: Error, LocalizedError, CustomStringConvertible {
        case missingBundledBinary(String)
        case missingIPSW(build: String)
        case invalidIPSW(String)
        case commandFailed(String)

        var description: String {
            switch self {
            case let .missingBundledBinary(name):
                "Missing bundled SSH ramdisk component '\(name)' in VPhone.bundle. Rebuild or update your Core Bundle."
            case let .missingIPSW(build):
                "[missing-ramdisk-ipsw: \(build)] No cloudOS IPSW matching build \(build) was found in ~/.vphone/ipsws. Re-run with `--ipsw <path-to-cloudOS.ipsw>`."
            case let .invalidIPSW(detail):
                "Unable to extract RestoreRamDisk from IPSW: \(detail)"
            case let .commandFailed(detail):
                "Failed to prepare SSH ramdisk: \(detail)"
            }
        }

        var errorDescription: String? { description }
    }

    struct PreparedRamdisk {
        let firmwareDirectory: URL
        let sshIdentityPath: String
        let cloudOSBuild: String
    }

    /// Stages `<vmDir>/.ramdisk-fw/` ready for `vphone-hv --ramdisk`.
    static func prepare(
        for bundle: VPhoneBundle,
        resources: VPhoneResources,
        explicitIPSW: URL? = nil,
    ) throws -> PreparedRamdisk {
        try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle)
        let baseFWDir = VPhoneHypervisorBootPlanner.stagedFirmwareDirectory(for: bundle)

        let (privKeyURL, _) = try VPhoneSSHRamdiskKeys.ensureHostKeypair()
        let authorizedKeys = try VPhoneSSHRamdiskKeys.collectAuthorizedKeys()
        let payloadBinaries = try resolvePayloadBinaries(resources: resources)

        let restoreInfo = VPhoneRestoreInfo.load(fromBundle: bundle)
        let targetBuild: String
        if let build = restoreInfo?.cloudOS.build, !build.isEmpty {
            targetBuild = build
        } else if let explicitIPSW {
            targetBuild = try readBuildVersion(fromIPSW: explicitIPSW)
        } else {
            throw BuilderError.missingIPSW(build: "unknown")
        }

        let payloadDigest = try computePayloadDigest(binaries: payloadBinaries, authorizedKeys: authorizedKeys)
        let cacheDir = VPhoneResources.ramdiskCacheDirectory()
            .appendingPathComponent("\(targetBuild)-\(payloadDigest)", isDirectory: true)
        let cachedRamdisk = cacheDir.appendingPathComponent("ramdisk.raw")
        let cachedTrustCache = cacheDir.appendingPathComponent("restore-trustcache.raw")

        let fm = FileManager.default
        if !fm.fileExists(atPath: cachedRamdisk.path) || !fm.fileExists(atPath: cachedTrustCache.path) {
            let ipswURL = try resolveIPSW(forBuild: targetBuild, explicitIPSW: explicitIPSW)
            print("[ramdisk] Preparing SSH ramdisk for cloudOS \(targetBuild) from \(ipswURL.lastPathComponent)...")
            try buildCachedRamdisk(
                fromIPSW: ipswURL,
                binaries: payloadBinaries,
                authorizedKeys: authorizedKeys,
                cacheDir: cacheDir,
            )
        } else {
            print("[ramdisk] Using cached SSH ramdisk (\(cacheDir.lastPathComponent))")
        }

        // Stage <vmDir>/.ramdisk-fw/ with base direct-boot firmware (without root_hash.img4),
        // our prepared ramdisk.raw, and a merged TrustCache v2 combining base + ramdisk entries.
        let stageDir = VPhoneHypervisorBootPlanner.ramdiskFirmwareDirectory(in: bundle.url)
        try? fm.removeItem(at: stageDir)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)

        let baseFiles = [
            "sptm.img4", "sptm.im4p", "sptm.raw",
            "txm.img4", "txm.im4p", "txm.raw",
            "kernelcache.img4", "kc.im4p", "kc.raw",
            "devicetree.img4", "dt.im4p", "dt.raw",
            "sep-firmware.img4", "sep-firmware.im4p", "sep-firmware.raw",
            VPhoneHypervisorBootPlanner.bootManifestHashFileName,
        ]
        for name in baseFiles {
            let src = baseFWDir.appendingPathComponent(name)
            guard fm.fileExists(atPath: src.path) else { continue }
            let dst = stageDir.appendingPathComponent(name)
            try fm.copyItem(at: src, to: dst)
        }

        // Copy (APFS clonefile when on same volume) ramdisk.raw into stageDir.
        let stagedRamdisk = stageDir.appendingPathComponent("ramdisk.raw")
        try fm.copyItem(at: cachedRamdisk, to: stagedRamdisk)

        // Merge base VM StaticTrustCache + cached ramdisk TrustCache -> trustcache.raw
        let ramdiskTC = try TrustCache(payload: Data(contentsOf: cachedTrustCache))
        let baseTC = try loadBaseTrustCache(in: baseFWDir)
        let mergedTC = mergeTrustCaches(base: baseTC, ramdisk: ramdiskTC)
        try mergedTC.payload.write(to: stageDir.appendingPathComponent("trustcache.raw"), options: .atomic)
        try? VPhoneHostFilePermissions.makeAccessible(at: stageDir)

        return PreparedRamdisk(
            firmwareDirectory: stageDir,
            sshIdentityPath: privKeyURL.path,
            cloudOSBuild: targetBuild,
        )
    }

    // MARK: - Payload Resolution & Digest

    private static func resolvePayloadBinaries(resources: VPhoneResources) throws -> [String: URL] {
        let fm = FileManager.default
        var map: [String: URL] = [:]
        for name in payloadBinaryNames {
            let bundled = resources.guestResources.appendingPathComponent(name)
            if fm.isReadableFile(atPath: bundled.path) {
                map[name] = bundled
                continue
            }
            let devFallback = resources.base.appendingPathComponent(".build/siblings/stage/ramdisk/\(name)")
            if fm.isReadableFile(atPath: devFallback.path) {
                map[name] = devFallback
                continue
            }
            throw BuilderError.missingBundledBinary(name)
        }
        return map
    }

    private static func computePayloadDigest(
        binaries: [String: URL],
        authorizedKeys: String,
    ) throws -> String {
        var hasher = SHA256()
        hasher.update(data: Data("vphone-ssh-ramdisk-v1\n".utf8))
        for name in payloadBinaryNames {
            guard let url = binaries[name] else { continue }
            hasher.update(data: Data(name.utf8))
            hasher.update(data: try Data(contentsOf: url))
        }
        hasher.update(data: Data(authorizedKeys.utf8))
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - IPSW Discovery & Local ZIP64 Extraction

    private static func resolveIPSW(forBuild build: String, explicitIPSW: URL?) throws -> URL {
        if let explicitIPSW {
            guard FileManager.default.isReadableFile(atPath: explicitIPSW.path) else {
                throw BuilderError.invalidIPSW("IPSW file not found: \(explicitIPSW.path)")
            }
            return explicitIPSW
        }

        let cacheDir = VPhoneResources.ipswCacheDirectory()
        if let items = try? FileManager.default.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles],
        ) {
            for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where url.pathExtension.lowercased() == "ipsw"
            {
                if let ipswBuild = try? readBuildVersion(fromIPSW: url), ipswBuild == build {
                    return url
                }
            }
        }
        throw BuilderError.missingIPSW(build: build)
    }

    private static func readBuildVersion(fromIPSW url: URL) throws -> String {
        let zip = try LocalZipArchive(url: url)
        let manifestData = try zip.read(entryEndingWith: "BuildManifest.plist")
        guard let plist = try PropertyListSerialization.propertyList(from: manifestData, format: nil) as? [String: Any],
              let build = plist["ProductBuildVersion"] as? String, !build.isEmpty
        else {
            throw BuilderError.invalidIPSW("\(url.lastPathComponent) BuildManifest.plist lacks ProductBuildVersion")
        }
        return build
    }

    private static func extractRamdiskArtifacts(
        fromIPSW url: URL,
    ) throws -> (ramdiskPayload: Data, restoreTrustCache: TrustCache?) {
        let zip = try LocalZipArchive(url: url)
        let manifestData = try zip.read(entryEndingWith: "BuildManifest.plist")
        guard let plist = try PropertyListSerialization.propertyList(from: manifestData, format: nil) as? [String: Any],
              let identities = plist["BuildIdentities"] as? [[String: Any]]
        else {
            throw BuilderError.invalidIPSW("BuildManifest.plist has no BuildIdentities")
        }

        var ramdiskPath: String?
        var trustCachePath: String?
        for identity in identities {
            guard let manifest = identity["Manifest"] as? [String: Any] else { continue }
            let info = identity["Info"] as? [String: Any]
            let restoreBehavior = info?["RestoreBehavior"] as? String ?? ""
            let rdPath = ((manifest["RestoreRamDisk"] as? [String: Any])?["Info"] as? [String: Any])?["Path"] as? String
            let tcPath = ((manifest["RestoreTrustCache"] as? [String: Any])?["Info"] as? [String: Any])?["Path"] as? String
            if let rdPath, !rdPath.isEmpty {
                ramdiskPath = rdPath
                trustCachePath = tcPath
                if restoreBehavior == "Erase" {
                    break
                }
            }
        }

        guard let ramdiskPath else {
            throw BuilderError.invalidIPSW("No RestoreRamDisk entry found in BuildManifest.plist")
        }

        let rdRawEntry = try zip.read(entryEndingWith: ramdiskPath)
        let ramdiskPayload = try unwrapFirmwarePayload(rdRawEntry)

        var restoreTC: TrustCache?
        if let trustCachePath, let tcRawEntry = try? zip.read(entryEndingWith: trustCachePath) {
            let tcPayload = try unwrapFirmwarePayload(tcRawEntry)
            restoreTC = try? TrustCache(payload: tcPayload)
        }
        return (ramdiskPayload, restoreTC)
    }

    private static func unwrapFirmwarePayload(_ data: Data) throws -> Data {
        if let im4p = try? IM4P(data) {
            return try im4p.payload()
        }
        return data
    }

    // MARK: - Ramdisk Expansion, Injection & TrustCache Build

    private static func buildCachedRamdisk(
        fromIPSW ipswURL: URL,
        binaries: [String: URL],
        authorizedKeys: String,
        cacheDir: URL,
    ) throws {
        let (rawAPFS, restoreTC) = try extractRamdiskArtifacts(fromIPSW: ipswURL)

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("vphone-sshrd-\(UUID().uuidString)", isDirectory: true)
        let dmgURL = work.appendingPathComponent("ramdisk.dmg")
        let mountURL = work.appendingPathComponent("mnt", isDirectory: true)
        try fm.createDirectory(at: mountURL, withIntermediateDirectories: true)
        VPhoneWorkFolderGuard.shared.made(work)
        defer {
            try? fm.removeItem(at: work)
            VPhoneWorkFolderGuard.shared.cleanedUp()
        }

        try rawAPFS.write(to: dmgURL)

        // Expand raw APFS container by +32 MiB to leave room for binaries + runtime files.
        let currentSize = (try fm.attributesOfItem(atPath: dmgURL.path)[.size] as? Int64) ?? Int64(rawAPFS.count)
        let targetBytes = ((currentSize + 32 * 1024 * 1024 + 4095) / 4096) * 4096
        try resizeRawAPFSImage(dmgURL, toBytes: UInt64(targetBytes))

        let attachment = try VPhoneWorkFolderGuard.shared.attaching(dmgURL) {
            try attachImage(dmgURL, at: mountURL)
        }
        var attached = true
        defer {
            if attached {
                _ = try? runTool("/usr/bin/hdiutil", ["detach", "-force", attachment.device])
            }
        }

        let mnt = attachment.mount
        var inheritedCategories: [Data: [Data]] = [:]
        var newEntries: [TrustCache.Entry] = []

        // Preserve original restored_external and capture its CDHash for constraintCategory inheritance.
        let restoredPath = mnt.appendingPathComponent("usr/local/bin/restored_external")
        let restoredBackup = mnt.appendingPathComponent("usr/local/bin/restored_external.apple")
        var originalRestoredCDHashes: [Data] = []
        if fm.fileExists(atPath: restoredPath.path) {
            if let origData = try? Data(contentsOf: restoredPath) {
                originalRestoredCDHashes = TrustCache.cdHashes(ofMachO: origData)
            }
            if !fm.fileExists(atPath: restoredBackup.path) {
                try fm.moveItem(at: restoredPath, to: restoredBackup)
            } else {
                try fm.removeItem(at: restoredPath)
            }
        }

        // Helper to copy a binary into the ramdisk and collect its CDHashes.
        func installBinary(_ key: String, to relativePath: String, inheritFrom: [Data] = []) throws {
            guard let src = binaries[key] else {
                throw BuilderError.missingBundledBinary(key)
            }
            let dst = mnt.appendingPathComponent(relativePath)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = unlink(dst.path)
            let data = try Data(contentsOf: src)
            try data.write(to: dst, options: .atomic)
            _ = chmod(dst.path, 0o755)
            for cdHash in TrustCache.cdHashes(ofMachO: data) {
                if !inheritFrom.isEmpty {
                    inheritedCategories[cdHash] = inheritFrom
                }
                newEntries.append(TrustCache.Entry(
                    cdHash: cdHash,
                    hashType: 2,
                    flags: TrustCache.restrictedExecutionBothPhases,
                    constraintCategory: 0,
                ))
            }
        }

        try installBinary("ramdisk-init", to: "usr/local/bin/restored_external", inheritFrom: originalRestoredCDHashes)
        try installBinary("ramdisk-dropbear", to: "usr/libexec/ramdisk-dropbear")
        try installBinary("ramdisk-sftp-server", to: "usr/libexec/sftp-server")
        try installBinary("ramdisk-sh", to: "bin/sh")
        try installBinary("ramdisk-box", to: "usr/libexec/ramdisk-box")

        // Create Dropbear symlinks without overwriting existing files.
        func ensureSymlink(at relativePath: String, target: String) throws {
            let dst = mnt.appendingPathComponent(relativePath)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            var st = stat()
            if lstat(dst.path, &st) == 0 {
                return
            }
            guard symlink(target, dst.path) == 0 else {
                throw BuilderError.commandFailed("symlink(\(target), \(relativePath)): \(String(cString: strerror(errno)))")
            }
        }

        try ensureSymlink(at: "usr/sbin/dropbear", target: "/usr/libexec/ramdisk-dropbear")
        try ensureSymlink(at: "usr/bin/dropbearkey", target: "/usr/libexec/ramdisk-dropbear")
        try ensureSymlink(at: "usr/bin/scp", target: "/usr/libexec/ramdisk-dropbear")

        for applet in ramdiskBoxApplets {
            try ensureSymlink(at: "\(applet.dir)/\(applet.name)", target: "/usr/libexec/ramdisk-box")
        }

        // Write SSH keys, fallback password hash ("alpine"), passwd/group/shells/motd, and mountpoints.
        for dir in ["var/root/.ssh", "etc/dropbear", "mnt1", "mnt2", "mnt6", "mnt7", "tmp", "var/tmp", "var/run"] {
            let url = mnt.appendingPathComponent(dir, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        _ = chmod(mnt.appendingPathComponent("var/root").path, 0o700)
        _ = chmod(mnt.appendingPathComponent("var/root/.ssh").path, 0o700)
        _ = chmod(mnt.appendingPathComponent("etc/dropbear").path, 0o700)

        let authKeysURL = mnt.appendingPathComponent("var/root/.ssh/authorized_keys")
        try Data(authorizedKeys.utf8).write(to: authKeysURL, options: .atomic)
        _ = chmod(authKeysURL.path, 0o600)

        let passwdHashURL = mnt.appendingPathComponent("etc/ramdisk_passwd")
        try Data((defaultPasswordSHA256 + "\n").utf8).write(to: passwdHashURL, options: .atomic)
        _ = chmod(passwdHashURL.path, 0o600)

        let etcFiles: [(String, String)] = [
            ("etc/passwd", "root:*:0:0:System Administrator:/var/root:/bin/sh\nmobile:*:501:501:Mobile User:/var/mobile:/bin/sh\n"),
            ("etc/group", "wheel:*:0:root\nmobile:*:501:mobile\n"),
            ("etc/shells", "/bin/sh\n"),
            ("etc/motd", "\n====================================================\n iOS SSH Ramdisk\n  Run 'mount_filesystems'   to mount /mnt1 /mnt2 /mnt6 /mnt7\n  Run 'unmount_filesystems' before shutting down\n  Run 'snaputil -l /mnt1'   to inspect APFS snapshots\n====================================================\n\n"),
        ]
        for (rel, text) in etcFiles {
            let url = mnt.appendingPathComponent(rel)
            if !fm.fileExists(atPath: url.path) {
                try Data(text.utf8).write(to: url, options: .atomic)
                _ = chmod(url.path, 0o644)
            }
        }

        _ = try runTool("/usr/bin/hdiutil", ["detach", attachment.device])
        attached = false

        // Normalize newly created APFS inodes to uid=0/gid=0 offline so Dropbear/launchd
        // never see the host user's UID even on strict ownership checks.
        if let inodes = try? VPhoneAPFSInodeTable.readVolumeInodes(imageAt: dmgURL, volume: .first) {
            let hostUID = getuid()
            var fixes: [UInt64: VPhoneAPFSInodeAttributes] = [:]
            for (ino, attrs) in inodes where attrs.uid == hostUID {
                fixes[ino] = VPhoneAPFSInodeAttributes(uid: 0, gid: 0, mode: attrs.mode)
            }
            if !fixes.isEmpty {
                try? VPhoneAPFSInodeTable.applyOwnership(imageAt: dmgURL, volume: .first, updates: fixes)
            }
        }

        // Build ramdisk TrustCache v2 combining RestoreTrustCache + our 5 new binaries.
        var combinedEntries: [TrustCache.Entry] = []
        if let restoreTC {
            combinedEntries.append(contentsOf: restoreTC.entries)
        }
        combinedEntries.append(contentsOf: newEntries)
        combinedEntries.sort { $0.cdHash.lexicographicallyPrecedes($1.cdHash) }

        let uuid = restoreTC?.uuid ?? Data((0 ..< 16).map { _ in UInt8.random(in: 0 ... 255) })
        var tc = TrustCache(version: 2, uuid: uuid, entries: combinedEntries)
        if let restoreTC {
            tc = tc.withConstraintCategories(from: [restoreTC], inherited: inheritedCategories)
        }
        tc = tc.allowingBothRestrictedExecutionPhases()

        // Publish atomically into ~/.vphone/ramdisks/<build>-<digest>/
        try fm.createDirectory(at: cacheDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stagingCache = cacheDir.deletingLastPathComponent()
            .appendingPathComponent(".tmp-\(cacheDir.lastPathComponent)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingCache, withIntermediateDirectories: true)
        try fm.moveItem(at: dmgURL, to: stagingCache.appendingPathComponent("ramdisk.raw"))
        try tc.payload.write(to: stagingCache.appendingPathComponent("restore-trustcache.raw"), options: .atomic)
        try? fm.removeItem(at: cacheDir)
        try fm.moveItem(at: stagingCache, to: cacheDir)
        try? VPhoneHostFilePermissions.makeAccessible(at: cacheDir)
    }

    private static func loadBaseTrustCache(in fwDir: URL) throws -> TrustCache? {
        for name in ["trustcache.raw", "trustcache.im4p", "trustcache.img4"] {
            let url = fwDir.appendingPathComponent(name)
            guard FileManager.default.isReadableFile(atPath: url.path) else { continue }
            let raw = try Data(contentsOf: url)
            let payload = try unwrapFirmwarePayload(raw)
            if let tc = try? TrustCache(payload: payload) {
                return tc
            }
        }
        return nil
    }

    private static func mergeTrustCaches(base: TrustCache?, ramdisk: TrustCache) -> TrustCache {
        var entriesByHash: [Data: TrustCache.Entry] = [:]
        if let base {
            for e in base.entries {
                entriesByHash[e.cdHash] = e
            }
        }
        for e in ramdisk.entries {
            if var existing = entriesByHash[e.cdHash] {
                existing.flags |= e.flags
                if existing.constraintCategory == 0 {
                    existing.constraintCategory = e.constraintCategory
                }
                entriesByHash[e.cdHash] = existing
            } else {
                entriesByHash[e.cdHash] = e
            }
        }
        let sorted = entriesByHash.values.sorted { $0.cdHash.lexicographicallyPrecedes($1.cdHash) }
        let uuid = base?.uuid ?? ramdisk.uuid
        return TrustCache(version: 2, uuid: uuid, entries: sorted)
            .allowingBothRestrictedExecutionPhases()
    }

    // MARK: - hdiutil Helpers

    private static func resizeRawAPFSImage(_ image: URL, toBytes targetBytes: UInt64) throws {
        let handle = try FileHandle(forUpdating: image)
        try handle.truncate(atOffset: targetBytes)
        try handle.close()

        let attachOut = try runTool(
            "/usr/bin/hdiutil",
            ["attach", "-plist", "-nomount", "-nobrowse", "-imagekey", "diskimage-class=CRawDiskImage", image.path],
        )
        guard let plist = try PropertyListSerialization.propertyList(from: attachOut, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let physicalStore = entities.first?["dev-entry"] as? String
        else {
            throw BuilderError.commandFailed("hdiutil attach -nomount did not return a device entry")
        }
        defer {
            _ = try? runTool("/usr/bin/hdiutil", ["detach", physicalStore])
        }
        _ = try runTool("/usr/sbin/diskutil", ["apfs", "resizeContainer", physicalStore, "0"])
    }

    private static func attachImage(_ image: URL, at mountPoint: URL) throws -> (device: String, mount: URL) {
        let output = try runTool(
            "/usr/bin/hdiutil",
            ["attach", "-plist", "-readwrite", "-owners", "off", "-nobrowse", "-mountpoint", mountPoint.path, "-imagekey", "diskimage-class=CRawDiskImage", image.path],
        )
        guard let plist = try PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let root = entities.first?["dev-entry"] as? String,
              let mountedPath = entities.compactMap({ $0["mount-point"] as? String }).first
        else {
            throw BuilderError.commandFailed("hdiutil attach did not return a mount point")
        }
        return (root, URL(fileURLWithPath: mountedPath, isDirectory: true))
    }

    private static func runTool(_ executable: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw BuilderError.commandFailed("\((executable as NSString).lastPathComponent) exited \(process.terminationStatus): \(msg)")
        }
        return outData
    }
}

// MARK: - LocalZipArchive

/// Lightweight synchronous ZIP64 central-directory reader for local `.ipsw` files.
private struct LocalZipArchive {
    struct Entry {
        let name: String
        let compressionMethod: UInt16
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
    }

    let url: URL
    let entries: [Entry]

    init(url: URL) throws {
        self.url = url
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        let tailLen = min(fileSize, 66000)
        try handle.seek(toOffset: fileSize - tailLen)
        let tail = handle.readData(ofLength: Int(tailLen))

        guard let eocd = Self.lastIndex(of: [0x50, 0x4B, 0x05, 0x06], in: tail) else {
            throw VPhoneSSHRamdiskBuilder.BuilderError.invalidIPSW("\(url.lastPathComponent) is not a valid ZIP archive")
        }

        var cdOffset = UInt64(Self.u32(tail, eocd + 16))
        var cdSize = UInt64(Self.u32(tail, eocd + 12))
        var entryCount = Int(Self.u16(tail, eocd + 10))

        if cdOffset == 0xFFFF_FFFF || cdSize == 0xFFFF_FFFF || entryCount == 0xFFFF {
            guard let loc = Self.lastIndex(of: [0x50, 0x4B, 0x06, 0x07], in: tail) else {
                throw VPhoneSSHRamdiskBuilder.BuilderError.invalidIPSW("missing ZIP64 locator")
            }
            let z64Offset = Self.u64(tail, loc + 8)
            try handle.seek(toOffset: z64Offset)
            let rec = handle.readData(ofLength: 56)
            guard rec.count >= 56, rec.prefix(4) == Data([0x50, 0x4B, 0x06, 0x06]) else {
                throw VPhoneSSHRamdiskBuilder.BuilderError.invalidIPSW("invalid ZIP64 EOCD")
            }
            entryCount = Int(Self.u64(rec, 32))
            cdSize = Self.u64(rec, 40)
            cdOffset = Self.u64(rec, 48)
        }

        try handle.seek(toOffset: cdOffset)
        let cd = handle.readData(ofLength: Int(cdSize))
        entries = try Self.parseCentralDirectory(cd, expected: entryCount)
    }

    func read(entryEndingWith suffix: String) throws -> Data {
        let entry: Entry
        if let exact = entries.first(where: { $0.name == suffix }) {
            entry = exact
        } else {
            let matches = entries.filter { $0.name.hasSuffix("/" + suffix) || $0.name == suffix }
            guard let shallowest = matches.min(by: {
                ($0.name.count(where: { $0 == "/" }), $0.name.count)
                    < ($1.name.count(where: { $0 == "/" }), $1.name.count)
            }) else {
                throw VPhoneSSHRamdiskBuilder.BuilderError.invalidIPSW("archive lacks '\(suffix)'")
            }
            entry = shallowest
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: entry.localHeaderOffset)
        let lfh = handle.readData(ofLength: 30)
        guard lfh.count == 30, lfh.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]) else {
            throw VPhoneSSHRamdiskBuilder.BuilderError.invalidIPSW("invalid local header for '\(entry.name)'")
        }
        let nameLen = UInt64(Self.u16(lfh, 26))
        let extraLen = UInt64(Self.u16(lfh, 28))
        try handle.seek(toOffset: entry.localHeaderOffset + 30 + nameLen + extraLen)
        let raw = handle.readData(ofLength: Int(entry.compressedSize))

        switch entry.compressionMethod {
        case 0:
            return raw
        case 8:
            return try Self.inflateRawDeflate(raw, expectedSize: Int(entry.uncompressedSize))
        default:
            throw VPhoneSSHRamdiskBuilder.BuilderError.invalidIPSW("unsupported ZIP compression method \(entry.compressionMethod)")
        }
    }

    private static func parseCentralDirectory(_ cd: Data, expected: Int) throws -> [Entry] {
        var result: [Entry] = []
        result.reserveCapacity(expected)
        var pos = 0
        while pos + 46 <= cd.count {
            guard cd[pos] == 0x50, cd[pos + 1] == 0x4B, cd[pos + 2] == 0x01, cd[pos + 3] == 0x02 else {
                break
            }
            let method = u16(cd, pos + 10)
            var comp = UInt64(u32(cd, pos + 20))
            var uncomp = UInt64(u32(cd, pos + 24))
            let nameLen = Int(u16(cd, pos + 28))
            let extraLen = Int(u16(cd, pos + 30))
            let commentLen = Int(u16(cd, pos + 32))
            var lfhOff = UInt64(u32(cd, pos + 42))

            let nameStart = pos + 46
            let extraStart = nameStart + nameLen
            guard extraStart + extraLen + commentLen <= cd.count else { break }
            let name = String(decoding: cd[nameStart ..< extraStart], as: UTF8.self)

            var ex = extraStart
            let exEnd = extraStart + extraLen
            while ex + 4 <= exEnd {
                let tag = u16(cd, ex)
                let len = Int(u16(cd, ex + 2))
                var cur = ex + 4
                let fieldEnd = min(cur + len, exEnd)
                if tag == 0x0001 {
                    if uncomp == 0xFFFF_FFFF, cur + 8 <= fieldEnd { uncomp = u64(cd, cur); cur += 8 }
                    if comp == 0xFFFF_FFFF, cur + 8 <= fieldEnd { comp = u64(cd, cur); cur += 8 }
                    if lfhOff == 0xFFFF_FFFF, cur + 8 <= fieldEnd { lfhOff = u64(cd, cur) }
                }
                ex += 4 + len
            }

            result.append(Entry(
                name: name,
                compressionMethod: method,
                compressedSize: comp,
                uncompressedSize: uncomp,
                localHeaderOffset: lfhOff,
            ))
            pos = exEnd + commentLen
        }
        return result
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) throws -> Data {
        let capacity = max(expectedSize, 64)
        var out = Data(count: capacity)
        let decoded = compressed.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                compression_decode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!,
                    capacity,
                    src.bindMemory(to: UInt8.self).baseAddress!,
                    compressed.count,
                    nil,
                    COMPRESSION_ZLIB,
                )
            }
        }
        guard decoded > 0 || expectedSize == 0 else {
            throw VPhoneSSHRamdiskBuilder.BuilderError.invalidIPSW("deflate decompression failed")
        }
        out.count = decoded
        return out
    }

    private static func lastIndex(of pattern: [UInt8], in data: Data) -> Int? {
        guard data.count >= pattern.count else { return nil }
        for i in stride(from: data.count - pattern.count, through: 0, by: -1) {
            var match = true
            for j in 0 ..< pattern.count where data[i + j] != pattern[j] {
                match = false
                break
            }
            if match { return i }
        }
        return nil
    }

    private static func u16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }

    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }

    private static func u64(_ d: Data, _ o: Int) -> UInt64 {
        UInt64(u32(d, o)) | (UInt64(u32(d, o + 4)) << 32)
    }
}
