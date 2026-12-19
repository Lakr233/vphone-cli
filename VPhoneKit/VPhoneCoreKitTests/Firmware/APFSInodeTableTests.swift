import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

@Suite("APFS Inode Table & Ownership Ledger", .serialized)
struct APFSInodeTableTests {
    // MARK: - Subprocess & Diskutil Helpers

    struct CommandResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    @discardableResult
    static func run(
        _ executable: String,
        _ arguments: [String],
        expectZero: Bool = true,
    ) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let stdout = String(decoding: outData, as: UTF8.self)
        let stderr = String(decoding: errData, as: UTF8.self)
        if expectZero, process.terminationStatus != 0 {
            throw NSError(
                domain: "APFSInodeTableTests",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: """
                    Command failed (\(process.terminationStatus)): \(executable) \(arguments.joined(separator: " "))
                    stdout: \(stdout)
                    stderr: \(stderr)
                    """,
                ],
            )
        }
        return CommandResult(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    struct AttachedDisk {
        let wholeDisk: String // e.g. "/dev/disk12"
        let containerRef: String // e.g. "disk13"
    }

    static func attachNoMount(_ imageURL: URL) throws -> AttachedDisk {
        let attach = try run("/usr/sbin/diskutil", ["image", "attach", "--noMount", imageURL.path])
        let wholeDisk = attach.stdout
            .split(whereSeparator: \.isNewline)
            .first?
            .split(whereSeparator: \.isWhitespace)
            .first
            .map(String.init) ?? ""
        #expect(wholeDisk.hasPrefix("/dev/disk"))

        let containerRef = try findSynthesizedContainer(forWholeDisk: wholeDisk)
        return AttachedDisk(wholeDisk: wholeDisk, containerRef: containerRef)
    }

    static func findSynthesizedContainer(forWholeDisk wholeDisk: String) throws -> String {
        let baseName = URL(fileURLWithPath: wholeDisk).lastPathComponent
        let plistResult = try run("/usr/sbin/diskutil", ["apfs", "list", "-plist"])
        let plistData = Data(plistResult.stdout.utf8)
        guard let root = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let containers = root["Containers"] as? [[String: Any]]
        else {
            throw NSError(domain: "APFSInodeTableTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Unable to parse diskutil apfs list -plist",
            ])
        }
        for container in containers {
            guard let ref = container["ContainerReference"] as? String else { continue }
            if let stores = container["PhysicalStores"] as? [[String: Any]] {
                for store in stores {
                    if let devID = store["DeviceIdentifier"] as? String,
                       devID == baseName || devID.hasPrefix("\(baseName)s")
                    {
                        return ref
                    }
                }
            }
        }
        throw NSError(domain: "APFSInodeTableTests", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "No APFS container found for \(wholeDisk)",
        ])
    }

    struct DiskutilVolumeInfo {
        let deviceIdentifier: String
        let name: String
        let uuid: UUID
    }

    static func listVolumes(inContainer containerRef: String) throws -> [DiskutilVolumeInfo] {
        let plistResult = try run("/usr/sbin/diskutil", ["apfs", "list", "-plist", containerRef])
        let plistData = Data(plistResult.stdout.utf8)
        guard let root = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let containers = root["Containers"] as? [[String: Any]],
              let container = containers.first,
              let volumes = container["Volumes"] as? [[String: Any]]
        else {
            return []
        }
        return volumes.compactMap { vol in
            guard let devID = vol["DeviceIdentifier"] as? String,
                  let name = vol["Name"] as? String,
                  let uuidStr = (vol["APFSVolumeUUID"] ?? vol["VolumeUUID"]) as? String,
                  let uuid = UUID(uuidString: uuidStr)
            else {
                return nil
            }
            return DiskutilVolumeInfo(deviceIdentifier: devID, name: name, uuid: uuid)
        }
    }

    static func mountNoOwners(deviceIdentifier: String, mountPoint: URL) throws {
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try run("/usr/sbin/diskutil", [
            "mount",
            "-mountOptions", "nosuid,nodev,noowners,nobrowse",
            "-mountPoint", mountPoint.path,
            deviceIdentifier,
        ])
    }

    static func unmountAndEject(mountPoints: [URL] = [], wholeDisk: String) {
        for mp in mountPoints {
            _ = try? run("/usr/sbin/diskutil", ["unmount", "force", mp.path], expectZero: false)
        }
        _ = try? run("/usr/sbin/diskutil", ["eject", wholeDisk], expectZero: false)
    }

    static func makeTempWorkDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-apfs-inode-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. End-to-End GPT Multi-Volume APFS & ConfinedDirectory Ledger

    @Test
    func `GPT multi-volume APFS end-to-end ledger patching and fsck_apfs`() throws {
        let workDir = try Self.makeTempWorkDir()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let imageURL = workDir.appendingPathComponent("multi-vol-gpt.img")
        try Self.run("/usr/sbin/diskutil", [
            "image", "create", "blank",
            "--format", "RAW",
            "--size", "2g",
            "--fs", "APFS",
            "--volumeName", "BaseVol",
            imageURL.path,
        ])

        var attached = try Self.attachNoMount(imageURL)
        let sysMount = workDir.appendingPathComponent("mnt-sys")
        let prebootMount = workDir.appendingPathComponent("mnt-preboot")
        var activeWholeDisk: String? = attached.wholeDisk
        defer {
            if let disk = activeWholeDisk {
                Self.unmountAndEject(mountPoints: [sysMount, prebootMount], wholeDisk: disk)
            }
        }

        let initialVols = try Self.listVolumes(inContainer: attached.containerRef)
        #expect(initialVols.count == 1)
        try Self.run("/usr/sbin/diskutil", ["apfs", "deleteVolume", initialVols[0].deviceIdentifier])
        try Self.run("/usr/sbin/diskutil", ["apfs", "addVolume", attached.containerRef, "APFS", "TestSys", "-role", "S", "-nomount"])
        try Self.run("/usr/sbin/diskutil", ["apfs", "addVolume", attached.containerRef, "APFS", "TestPreboot", "-role", "B", "-nomount"])
        try Self.run("/usr/sbin/diskutil", ["apfs", "addVolume", attached.containerRef, "APFS", "xART", "-nomount"])

        let vols = try Self.listVolumes(inContainer: attached.containerRef)
        let sysVol = try #require(vols.first { $0.name == "TestSys" })
        let prebootVol = try #require(vols.first { $0.name == "TestPreboot" })
        let xartVol = try #require(vols.first { $0.name == "xART" })

        // Mount TestSys and TestPreboot with noowners as unprivileged user
        try Self.mountNoOwners(deviceIdentifier: sysVol.deviceIdentifier, mountPoint: sysMount)
        try Self.mountNoOwners(deviceIdentifier: prebootVol.deviceIdentifier, mountPoint: prebootMount)

        let sysLedger = VPhoneAPFSOwnershipLedger(defaultOwner: (0, 0))
        let prebootLedger = VPhoneAPFSOwnershipLedger(defaultOwner: (0, 0))

        let sysDir = try VPhoneConfinedDirectory(root: sysMount.path, ownershipLedger: sysLedger)
        let prebootDir = try VPhoneConfinedDirectory(root: prebootMount.path, ownershipLedger: prebootLedger)

        // Write files with distinct owners & special mode bits
        try sysDir.writeFile("root-tool", contents: Data("root-bin".utf8), mode: 0o755, owner: (0, 0))
        try sysDir.writeFile("mobile-cfg", contents: Data("mobile-data".utf8), mode: 0o640, owner: (501, 501))
        try sysDir.writeFile("suid-helper", contents: Data("suid-bin".utf8), mode: 0o4755, owner: (0, 0))

        // Nested created directories + existing directory preservation check
        let nestedLeaf = try sysDir.directory("nested/sub/dir", create: true, mode: 0o755)
        try sysDir.setOwner("nested", uid: 501, gid: 501)
        try sysDir.setMode("nested", 0o750)
        // Re-opening existing directory with create: true must NOT clobber its ownership/mode
        _ = try sysDir.directory("nested", create: true, mode: 0o700)
        try nestedLeaf.writeFile("inside.txt", contents: Data("inside".utf8), mode: 0o644, owner: (0, 80))

        // Symlink
        try sysDir.createSymlink(target: "root-tool", at: "tool-link")
        try sysDir.setOwner("tool-link", uid: 501, gid: 20)

        // Verify in-mount ledger overlay on reads (status, openRegularFile, pin, requireOwner)
        let suidStatus = try #require(try sysDir.status("suid-helper"))
        #expect(suidStatus.st_uid == 0)
        #expect(suidStatus.st_gid == 0)
        #expect((suidStatus.st_mode & 0o7777) == 0o4755)

        let mobileFile = try sysDir.openRegularFile("mobile-cfg", requireOwner: 501)
        #expect(mobileFile.owner == 501)
        #expect(mobileFile.group == 501)
        #expect((mobileFile.mode & 0o7777) == 0o640)

        #expect(throws: VPhoneConfinedDirectoryError.foreignOwner("mobile-cfg", 501)) {
            _ = try sysDir.openRegularFile("mobile-cfg", requireOwner: 0)
        }

        let nestedPath = sysMount.appendingPathComponent("nested").path
        let realPtr = try #require(realpath(nestedPath, nil))
        let realNestedPath = String(cString: realPtr)
        free(realPtr)
        let pinnedNested = try VPhoneConfinedDirectory.pin(
            absolutePath: realNestedPath,
            requireOwner: 501,
            ownershipLedger: sysLedger,
        )
        let pinnedMeta = try pinnedNested.metadata()
        #expect(pinnedMeta.st_uid == 501)
        #expect(pinnedMeta.st_gid == 501)
        #expect((pinnedMeta.st_mode & 0o7777) == 0o750)

        // Prepare source subtree for copyTree -> TestPreboot
        let treeSrc = try sysDir.directory("export-tree", create: true, mode: 0o755)
        try treeSrc.writeFile("keep-suid", contents: Data("suid".utf8), mode: 0o4755, owner: (0, 0))
        try treeSrc.writeFile("user-file", contents: Data("user".utf8), mode: 0o640, owner: (501, 501))
        try treeSrc.createSymlink(target: "user-file", at: "link-to-user")
        try treeSrc.setOwner("link-to-user", uid: 501, gid: 501)

        // copyTree preserving setuid (clearSetID: false)
        try prebootDir.copyTree(from: treeSrc, to: "copied-keep", clearSetID: false)
        // copyTree clearing setuid (clearSetID: true) with explicit owner override
        try prebootDir.copyTree(from: treeSrc, to: "copied-clear", owner: (0, 0), clearSetID: true)
        // copyFile across ledger-backed volumes
        try sysDir.copyFile(from: "mobile-cfg", to: "copied-mobile-cfg", in: prebootDir)

        // Untracked file written outside VPhoneConfinedDirectory -> APFS stores 99:99 on noowners mount
        let untrackedURL = sysMount.appendingPathComponent("untracked-outside.txt")
        try Data("outside".utf8).write(to: untrackedURL)

        // Capture all inode numbers before unmount
        func inodeOf(_ dir: VPhoneConfinedDirectory, _ rel: String) throws -> UInt64 {
            let st = try #require(try dir.status(rel))
            return UInt64(st.st_ino)
        }

        let inoRootTool = try inodeOf(sysDir, "root-tool")
        let inoMobileCfg = try inodeOf(sysDir, "mobile-cfg")
        let inoSuidHelper = try inodeOf(sysDir, "suid-helper")
        let inoNested = try inodeOf(sysDir, "nested")
        let inoNestedSub = try inodeOf(sysDir, "nested/sub")
        let inoNestedDir = try inodeOf(sysDir, "nested/sub/dir")
        let inoInside = try inodeOf(sysDir, "nested/sub/dir/inside.txt")
        let inoLink = try inodeOf(sysDir, "tool-link")
        let inoUntracked = try inodeOf(sysDir, "untracked-outside.txt")

        let inoCopiedKeepDir = try inodeOf(prebootDir, "copied-keep")
        let inoCopiedKeepSuid = try inodeOf(prebootDir, "copied-keep/keep-suid")
        let inoCopiedKeepUser = try inodeOf(prebootDir, "copied-keep/user-file")
        let inoCopiedKeepLink = try inodeOf(prebootDir, "copied-keep/link-to-user")
        let inoCopiedClearSuid = try inodeOf(prebootDir, "copied-clear/keep-suid")
        let inoCopiedClearUser = try inodeOf(prebootDir, "copied-clear/user-file")
        let inoCopiedMobileFile = try inodeOf(prebootDir, "copied-mobile-cfg")

        // Unmount & eject before offline B-tree reads/writes
        Self.unmountAndEject(mountPoints: [sysMount, prebootMount], wholeDisk: attached.wholeDisk)
        activeWholeDisk = nil

        // Verify volume selectors: .first, .index, .role, .name, .uuid
        let sysByRole = try VPhoneAPFSInodeTable.readVolumeInodes(
            imageAt: imageURL,
            volume: .role(VPhoneAPFSInodeTable.roleSystem),
        )
        let sysByFirst = try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: imageURL, volume: .first)
        let sysByUUID = try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: imageURL, volume: .uuid(sysVol.uuid))
        #expect(sysByRole == sysByFirst)
        #expect(sysByRole == sysByUUID)

        let prebootByIndex = try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: imageURL, volume: .index(1))
        let prebootByRole = try VPhoneAPFSInodeTable.readVolumeInodes(
            imageAt: imageURL,
            volume: .role(VPhoneAPFSInodeTable.rolePreboot),
        )
        #expect(prebootByIndex == prebootByRole)

        let xartByName = try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: imageURL, volume: .name("xART"))
        let xartByUUID = try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: imageURL, volume: .uuid(xartVol.uuid))
        #expect(xartByName == xartByUUID)
        #expect(!xartByName.isEmpty)

        // Confirm untracked file really was stored as 99:99 before applyLedger
        let untrackedBefore = try #require(sysByRole[inoUntracked])
        #expect(untrackedBefore.uid == VPhoneAPFSInodeTable.unknownUID)
        #expect(untrackedBefore.gid == VPhoneAPFSInodeTable.unknownGID)

        // Apply ledgers offline to both TestSys and TestPreboot
        let sysModified = try VPhoneAPFSInodeTable.applyLedger(
            sysLedger,
            imageAt: imageURL,
            volume: .role(VPhoneAPFSInodeTable.roleSystem),
            defaultForUnknownOwner: (0, 0),
        )
        #expect(sysModified >= 10)

        let prebootModified = try VPhoneAPFSInodeTable.applyLedger(
            prebootLedger,
            imageAt: imageURL,
            volume: .role(VPhoneAPFSInodeTable.rolePreboot),
            defaultForUnknownOwner: (0, 0),
        )
        #expect(prebootModified >= 7)

        // Attach and run fsck_apfs -n on the GPT APFS partition slice!
        attached = try Self.attachNoMount(imageURL)
        activeWholeDisk = attached.wholeDisk
        let fsck = try Self.run("/sbin/fsck_apfs", ["-n", "\(attached.wholeDisk)s1"], expectZero: false)
        #expect(fsck.status == 0, "fsck_apfs failed:\n\(fsck.stdout)\n\(fsck.stderr)")
        Self.unmountAndEject(wholeDisk: attached.wholeDisk)
        activeWholeDisk = nil

        // Re-read both volumes offline and verify EVERY inode attribute
        let sysAfter = try VPhoneAPFSInodeTable.readVolumeInodes(
            imageAt: imageURL,
            volume: .role(VPhoneAPFSInodeTable.roleSystem),
        )
        let prebootAfter = try VPhoneAPFSInodeTable.readVolumeInodes(
            imageAt: imageURL,
            volume: .role(VPhoneAPFSInodeTable.rolePreboot),
        )

        #expect(sysAfter[inoRootTool]?.uid == 0)
        #expect(sysAfter[inoRootTool]?.gid == 0)
        #expect(sysAfter[inoRootTool]?.permissionBits == 0o755)

        #expect(sysAfter[inoMobileCfg]?.uid == 501)
        #expect(sysAfter[inoMobileCfg]?.gid == 501)
        #expect(sysAfter[inoMobileCfg]?.permissionBits == 0o640)

        #expect(sysAfter[inoSuidHelper]?.uid == 0)
        #expect(sysAfter[inoSuidHelper]?.gid == 0)
        #expect(sysAfter[inoSuidHelper]?.permissionBits == 0o4755)

        #expect(sysAfter[inoNested]?.uid == 501)
        #expect(sysAfter[inoNested]?.gid == 501)
        #expect(sysAfter[inoNested]?.permissionBits == 0o750)

        #expect(sysAfter[inoNestedSub]?.uid == 0)
        #expect(sysAfter[inoNestedSub]?.gid == 0)
        #expect(sysAfter[inoNestedSub]?.permissionBits == 0o755)

        #expect(sysAfter[inoNestedDir]?.uid == 0)
        #expect(sysAfter[inoNestedDir]?.gid == 0)
        #expect(sysAfter[inoNestedDir]?.permissionBits == 0o755)

        #expect(sysAfter[inoInside]?.uid == 0)
        #expect(sysAfter[inoInside]?.gid == 80)
        #expect(sysAfter[inoInside]?.permissionBits == 0o644)

        #expect(sysAfter[inoLink]?.uid == 501)
        #expect(sysAfter[inoLink]?.gid == 20)
        #expect((sysAfter[inoLink]?.mode ?? 0) & S_IFMT == S_IFLNK)

        // Untracked file had 99:99 rewritten to defaultForUnknownOwner (0, 0)
        #expect(sysAfter[inoUntracked]?.uid == 0)
        #expect(sysAfter[inoUntracked]?.gid == 0)

        // Verify copyTree (clearSetID: false) preserved source ledger owner & setuid bit
        #expect(prebootAfter[inoCopiedKeepDir]?.uid == 0)
        #expect(prebootAfter[inoCopiedKeepDir]?.gid == 0)
        #expect(prebootAfter[inoCopiedKeepDir]?.permissionBits == 0o755)

        #expect(prebootAfter[inoCopiedKeepSuid]?.uid == 0)
        #expect(prebootAfter[inoCopiedKeepSuid]?.gid == 0)
        #expect(prebootAfter[inoCopiedKeepSuid]?.permissionBits == 0o4755)

        #expect(prebootAfter[inoCopiedKeepUser]?.uid == 501)
        #expect(prebootAfter[inoCopiedKeepUser]?.gid == 501)
        #expect(prebootAfter[inoCopiedKeepUser]?.permissionBits == 0o640)

        #expect(prebootAfter[inoCopiedKeepLink]?.uid == 501)
        #expect(prebootAfter[inoCopiedKeepLink]?.gid == 501)
        #expect((prebootAfter[inoCopiedKeepLink]?.mode ?? 0) & S_IFMT == S_IFLNK)

        // Verify copyTree (clearSetID: true, owner: (0, 0)) cleared setuid & overrode owner
        #expect(prebootAfter[inoCopiedClearSuid]?.uid == 0)
        #expect(prebootAfter[inoCopiedClearSuid]?.gid == 0)
        #expect(prebootAfter[inoCopiedClearSuid]?.permissionBits == 0o755)

        #expect(prebootAfter[inoCopiedClearUser]?.uid == 0)
        #expect(prebootAfter[inoCopiedClearUser]?.gid == 0)
        #expect(prebootAfter[inoCopiedClearUser]?.permissionBits == 0o640)

        // Verify copyFile preserved overlaid source ledger attributes
        #expect(prebootAfter[inoCopiedMobileFile]?.uid == 501)
        #expect(prebootAfter[inoCopiedMobileFile]?.gid == 501)
        #expect(prebootAfter[inoCopiedMobileFile]?.permissionBits == 0o640)
    }

    // MARK: - 2. Partitionless Raw APFS Container Image (NXSB at offset 0)

    @Test
    func `partitionless raw APFS container image read, patch, and fsck_apfs`() throws {
        let workDir = try Self.makeTempWorkDir()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let imageURL = workDir.appendingPathComponent("raw-apfs.img")
        FileManager.default.createFile(atPath: imageURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: imageURL)
        try handle.truncate(atOffset: 64 * 1024 * 1024)
        try handle.close()

        // Format directly on the raw block device (no GPT)
        var rawAttach = try Self.run("/usr/sbin/diskutil", ["image", "attach", "--noMount", imageURL.path])
        let firstDisk = rawAttach.stdout
            .split(whereSeparator: \.isNewline).first?
            .split(whereSeparator: \.isWhitespace).first
            .map(String.init) ?? ""
        #expect(firstDisk.hasPrefix("/dev/disk"))
        var activeWholeDisk: String? = firstDisk
        let mountPoint = workDir.appendingPathComponent("mnt-raw")
        defer {
            if let disk = activeWholeDisk {
                Self.unmountAndEject(mountPoints: [mountPoint], wholeDisk: disk)
            }
        }

        try Self.run("/sbin/newfs_apfs", ["-v", "RawOnly", firstDisk])
        Self.unmountAndEject(wholeDisk: firstDisk)
        activeWholeDisk = nil

        // Re-attach so macOS synthesizes the raw APFS container
        let attached = try Self.attachNoMount(imageURL)
        activeWholeDisk = attached.wholeDisk
        let vols = try Self.listVolumes(inContainer: attached.containerRef)
        let rawVol = try #require(vols.first { $0.name == "RawOnly" })

        try Self.mountNoOwners(deviceIdentifier: rawVol.deviceIdentifier, mountPoint: mountPoint)
        let ledger = VPhoneAPFSOwnershipLedger(defaultOwner: (0, 0))
        let rootDir = try VPhoneConfinedDirectory(root: mountPoint.path, ownershipLedger: ledger)

        try rootDir.writeFile("suid-raw", contents: Data("raw".utf8), mode: 0o4755, owner: (0, 0))
        try rootDir.writeFile("secret", contents: Data("sec".utf8), mode: 0o600, owner: (501, 20))
        let inoSuid = UInt64(try #require(try rootDir.status("suid-raw")).st_ino)
        let inoSecret = UInt64(try #require(try rootDir.status("secret")).st_ino)

        Self.unmountAndEject(mountPoints: [mountPoint], wholeDisk: attached.wholeDisk)
        activeWholeDisk = nil

        // Confirm NXSB is literally at byte offset 32 (partitionless)
        let headerHandle = try FileHandle(forReadingFrom: imageURL)
        let headBytes = try #require(try headerHandle.read(upToCount: 64))
        try headerHandle.close()
        #expect(Array(headBytes[32 ..< 36]) == Array("NXSB".utf8))

        let modified = try VPhoneAPFSInodeTable.applyLedger(ledger, imageAt: imageURL, volume: .name("RawOnly"))
        #expect(modified >= 2)

        rawAttach = try Self.run("/usr/sbin/diskutil", ["image", "attach", "--noMount", imageURL.path])
        let verifyDisk = rawAttach.stdout
            .split(whereSeparator: \.isNewline).first?
            .split(whereSeparator: \.isWhitespace).first
            .map(String.init) ?? ""
        activeWholeDisk = verifyDisk
        let fsck = try Self.run("/sbin/fsck_apfs", ["-n", verifyDisk], expectZero: false)
        #expect(fsck.status == 0, "fsck_apfs raw failed:\n\(fsck.stdout)\n\(fsck.stderr)")
        Self.unmountAndEject(wholeDisk: verifyDisk)
        activeWholeDisk = nil

        let inodes = try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: imageURL, volume: .first)
        #expect(inodes[inoSuid]?.uid == 0)
        #expect(inodes[inoSuid]?.gid == 0)
        #expect(inodes[inoSuid]?.permissionBits == 0o4755)
        #expect(inodes[inoSecret]?.uid == 501)
        #expect(inodes[inoSecret]?.gid == 20)
        #expect(inodes[inoSecret]?.permissionBits == 0o600)
    }

    // MARK: - 3. Multi-Level FS Root B-Tree Traversal

    @Test
    func `multi-level FS Root B-tree traversal patches all leaves and passes fsck_apfs`() throws {
        let workDir = try Self.makeTempWorkDir()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let imageURL = workDir.appendingPathComponent("multilevel.img")
        try Self.run("/usr/sbin/diskutil", [
            "image", "create", "blank",
            "--format", "RAW",
            "--size", "2g",
            "--fs", "APFS",
            "--volumeName", "ManyFiles",
            imageURL.path,
        ])

        var attached = try Self.attachNoMount(imageURL)
        let mountPoint = workDir.appendingPathComponent("mnt-many")
        var activeWholeDisk: String? = attached.wholeDisk
        defer {
            if let disk = activeWholeDisk {
                Self.unmountAndEject(mountPoints: [mountPoint], wholeDisk: disk)
            }
        }

        let vols = try Self.listVolumes(inContainer: attached.containerRef)
        let manyVol = try #require(vols.first { $0.name == "ManyFiles" })
        try Self.mountNoOwners(deviceIdentifier: manyVol.deviceIdentifier, mountPoint: mountPoint)

        // Create 200 files so the FS Root B-tree splits across multiple leaf nodes (level >= 1)
        let ledger = VPhoneAPFSOwnershipLedger(defaultOwner: (0, 0))
        let rootDir = try VPhoneConfinedDirectory(root: mountPoint.path, ownershipLedger: ledger)
        var tracked: [(ino: UInt64, uid: uid_t, gid: gid_t, mode: mode_t)] = []
        for idx in 0 ..< 200 {
            let name = String(format: "file-%04d.dat", idx)
            let uid: uid_t = idx % 2 == 0 ? 0 : 501
            let gid: gid_t = idx % 2 == 0 ? 0 : 20
            let mode: mode_t = idx % 10 == 0 ? 0o4755 : 0o644
            try rootDir.writeFile(name, contents: Data("payload-\(idx)".utf8), mode: mode, owner: (uid, gid))
            let ino = UInt64(try #require(try rootDir.status(name)).st_ino)
            tracked.append((ino, uid, gid, mode))
        }

        Self.unmountAndEject(mountPoints: [mountPoint], wholeDisk: attached.wholeDisk)
        activeWholeDisk = nil

        // Missing volume must throw .volumeNotFound
        #expect {
            _ = try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: imageURL, volume: .name("DoesNotExist"))
        } throws: { error in
            if case VPhoneAPFSInodeTableError.volumeNotFound = error {
                return true
            }
            return false
        }

        // Patch all 200 inodes across all leaf blocks
        let modified = try VPhoneAPFSInodeTable.applyLedger(ledger, imageAt: imageURL, volume: .name("ManyFiles"))
        #expect(modified >= 200)

        // Verify fsck_apfs -n passes on the multi-level tree
        attached = try Self.attachNoMount(imageURL)
        activeWholeDisk = attached.wholeDisk
        let fsck = try Self.run("/sbin/fsck_apfs", ["-n", "\(attached.wholeDisk)s1"], expectZero: false)
        #expect(fsck.status == 0, "fsck_apfs multi-level failed:\n\(fsck.stdout)\n\(fsck.stderr)")
        Self.unmountAndEject(wholeDisk: attached.wholeDisk)
        activeWholeDisk = nil

        // Verify all 200 inodes read back accurately
        let inodes = try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: imageURL, volume: .name("ManyFiles"))
        for entry in tracked {
            let attr = try #require(inodes[entry.ino])
            #expect(attr.uid == entry.uid)
            #expect(attr.gid == entry.gid)
            #expect(attr.permissionBits == entry.mode)
        }
    }

    // MARK: - 4. Encrypted Volume Rejection

    @Test
    func `encrypted APFS volume throws encryptedVolumeUnsupported`() throws {
        let workDir = try Self.makeTempWorkDir()
        defer { try? FileManager.default.removeItem(at: workDir) }

        let imageURL = workDir.appendingPathComponent("encrypted.img")
        try Self.run("/usr/sbin/diskutil", [
            "image", "create", "blank",
            "--format", "RAW",
            "--size", "2g",
            "--fs", "APFS",
            "--volumeName", "PlainVol",
            imageURL.path,
        ])

        let attached = try Self.attachNoMount(imageURL)
        var activeWholeDisk: String? = attached.wholeDisk
        defer {
            if let disk = activeWholeDisk {
                Self.unmountAndEject(wholeDisk: disk)
            }
        }

        try Self.run("/usr/sbin/diskutil", [
            "apfs", "addVolume", attached.containerRef, "APFS", "SecretVol",
            "-passphrase", "test-passphrase",
            "-nomount",
        ])

        Self.unmountAndEject(wholeDisk: attached.wholeDisk)
        activeWholeDisk = nil

        #expect {
            _ = try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: imageURL, volume: .name("SecretVol"))
        } throws: { error in
            if case VPhoneAPFSInodeTableError.encryptedVolumeUnsupported = error {
                return true
            }
            return false
        }

        #expect {
            _ = try VPhoneAPFSInodeTable.applyOwnership(
                imageAt: imageURL,
                volume: .name("SecretVol"),
                updates: [:],
            )
        } throws: { error in
            if case VPhoneAPFSInodeTableError.encryptedVolumeUnsupported = error {
                return true
            }
            return false
        }
    }

    // MARK: - 5. ConfinedDirectory Ledger Unit Checks (Host Temp Dir)

    @Test
    func `VPhoneConfinedDirectory ledger overlay for setPermissions, copy, and pre-existing originalInodes`() throws {
        let workDir = try Self.makeTempWorkDir()
        defer { try? FileManager.default.removeItem(at: workDir) }

        // Pre-populate a file so we can seed originalInodes
        let preExistingURL = workDir.appendingPathComponent("preexisting.bin")
        try Data("orig".utf8).write(to: preExistingURL)
        var preStat = stat()
        #expect(lstat(preExistingURL.path, &preStat) == 0)
        let preIno = UInt64(preStat.st_ino)

        let ledger = VPhoneAPFSOwnershipLedger(
            originalInodes: [
                preIno: VPhoneAPFSInodeAttributes(uid: 0, gid: 0, mode: S_IFREG | 0o4755),
            ],
            defaultOwner: (0, 0),
        )
        let dir = try VPhoneConfinedDirectory(root: workDir.path, ownershipLedger: ledger)

        // Reading pre-existing file returns originalInodes overlay
        let preStatus = try #require(try dir.status("preexisting.bin"))
        #expect(preStatus.st_uid == 0)
        #expect(preStatus.st_gid == 0)
        #expect((preStatus.st_mode & 0o7777) == 0o4755)

        // setPermissions on a pinned subdir with owner == nil preserves existing owner while updating mode
        let sub = try dir.directory("sub", create: true, mode: 0o755)
        try dir.setOwner("sub", uid: 501, gid: 501)
        try sub.setPermissions(mode: 0o2750, owner: nil)
        let subMeta = try sub.metadata()
        #expect(subMeta.st_uid == 501)
        #expect(subMeta.st_gid == 501)
        #expect((subMeta.st_mode & 0o7777) == 0o2750)

        // copy(_:to:mode:) records full mode & defaultOwner into ledger
        let openedPre = try dir.openRegularFile("preexisting.bin", requireOwner: 0)
        try dir.copy(openedPre, to: "streamed.bin", mode: 0o4750)
        let streamedStatus = try #require(try dir.status("streamed.bin"))
        #expect(streamedStatus.st_uid == 0)
        #expect(streamedStatus.st_gid == 0)
        #expect((streamedStatus.st_mode & 0o7777) == 0o4750)
    }

    // MARK: - Sealed volume nodes

    /// A 4 KiB file system tree node: `btn_flags` at 32, `btn_level` at 34,
    /// and, for a node with a header, `o_type` at 24.
    static func fileSystemNode(flags: UInt16, objectType: UInt32?) -> Data {
        var block = Data(count: 4096)
        block.withUnsafeMutableBytes { raw in
            if let objectType {
                raw.storeBytes(of: UInt64(0x402).littleEndian, toByteOffset: 8, as: UInt64.self)
                raw.storeBytes(of: objectType.littleEndian, toByteOffset: 24, as: UInt32.self)
            }
            raw.storeBytes(of: flags.littleEndian, toByteOffset: 32, as: UInt16.self)
        }
        return block
    }

    @Test
    func `a sealed volume's header-less hashed node is accepted and keeps its zero header`() throws {
        // BTNODE_ROOT | BTNODE_HASHED | BTNODE_NOHEADER, as on the guest's
        // System volume after a restore.
        var block = Self.fileSystemNode(flags: 0x0019, objectType: nil)
        #expect(VPhoneAPFSInodeTable.fileSystemNodeHasNoHeader(block))
        try VPhoneAPFSInodeTable.validateFileSystemNode(block, paddr: 15_476_745)

        VPhoneAPFSInodeTable.finishFileSystemNodeWrite(&block)
        #expect(block.prefix(32).allSatisfy { $0 == 0 })
        try VPhoneAPFSInodeTable.validateFileSystemNode(block, paddr: 15_476_745)
    }

    @Test
    func `a header-less node with a non-zero header is rejected`() {
        var block = Self.fileSystemNode(flags: 0x0012, objectType: nil)
        block[8] = 0x01
        #expect(throws: VPhoneAPFSInodeTableError.self) {
            try VPhoneAPFSInodeTable.validateFileSystemNode(block, paddr: 7)
        }
    }

    @Test
    func `a node with a header still needs its checksum and B-tree type`() throws {
        var block = Self.fileSystemNode(flags: 0x0002, objectType: 0x0000_0003)
        #expect(!VPhoneAPFSInodeTable.fileSystemNodeHasNoHeader(block))
        #expect(throws: VPhoneAPFSInodeTableError.self) {
            try VPhoneAPFSInodeTable.validateFileSystemNode(block, paddr: 9)
        }

        VPhoneAPFSInodeTable.finishFileSystemNodeWrite(&block)
        try VPhoneAPFSInodeTable.validateFileSystemNode(block, paddr: 9)

        block[100] ^= 0xFF
        #expect(throws: VPhoneAPFSInodeTableError.self) {
            try VPhoneAPFSInodeTable.validateFileSystemNode(block, paddr: 9)
        }

        var wrongType = Self.fileSystemNode(flags: 0x0002, objectType: 0x0000_000B)
        VPhoneAPFSInodeTable.finishFileSystemNodeWrite(&wrongType)
        #expect(throws: VPhoneAPFSInodeTableError.self) {
            try VPhoneAPFSInodeTable.validateFileSystemNode(wrongType, paddr: 9)
        }
    }

    @Test
    func `a header-less index node names its children relative to the root tree OID`() throws {
        // Values from a guest System volume: root OID 98181, whose first child
        // is stored as 3405 and is OID 101586 in the volume's object map.
        let sealed = Self.fileSystemNode(flags: 0x0019, objectType: nil)
        #expect(try VPhoneAPFSInodeTable.fileSystemChildOID(stored: 3405, in: sealed, rootTreeOID: 98181) == 101_586)

        var plain = Self.fileSystemNode(flags: 0x0001, objectType: 0x0000_0002)
        VPhoneAPFSInodeTable.finishFileSystemNodeWrite(&plain)
        #expect(try VPhoneAPFSInodeTable.fileSystemChildOID(stored: 3405, in: plain, rootTreeOID: 98181) == 3405)

        #expect(throws: VPhoneAPFSInodeTableError.self) {
            try VPhoneAPFSInodeTable.fileSystemChildOID(stored: .max, in: sealed, rootTreeOID: 98181)
        }
    }

    // MARK: - Volume selection

    @Test
    func `roles match flags by bit and enumerated roles exactly`() {
        // apfs_role values of an iOS guest's volumes.
        let system: UInt16 = 0x0001, data: UInt16 = 0x0040, xart: UInt16 = 0x0100
        let hardware: UInt16 = 0x0140, preboot: UInt16 = 0x0010, update: UInt16 = 0x00C0
        #expect(VPhoneAPFSInodeTable.volumeRole(system, matches: VPhoneAPFSInodeTable.roleSystem))
        #expect(VPhoneAPFSInodeTable.volumeRole(preboot, matches: VPhoneAPFSInodeTable.rolePreboot))
        #expect(VPhoneAPFSInodeTable.volumeRole(xart, matches: VPhoneAPFSInodeTable.roleXART))
        #expect(!VPhoneAPFSInodeTable.volumeRole(hardware, matches: VPhoneAPFSInodeTable.roleXART))
        #expect(VPhoneAPFSInodeTable.volumeRole(hardware, matches: VPhoneAPFSInodeTable.roleHardware))
        #expect(VPhoneAPFSInodeTable.volumeRole(data, matches: VPhoneAPFSInodeTable.roleData))
        #expect(!VPhoneAPFSInodeTable.volumeRole(update, matches: VPhoneAPFSInodeTable.roleData))
        #expect(!VPhoneAPFSInodeTable.volumeRole(update, matches: VPhoneAPFSInodeTable.roleBaseband))
        #expect(!VPhoneAPFSInodeTable.volumeRole(system, matches: VPhoneAPFSInodeTable.roleXART))
    }

    @Test
    func `a diskutil apfs list volume entry selects its volume by APFSVolumeUUID`() throws {
        let text = "61706673-7575-6964-0100-766F6C756D02"
        let selector = VPhoneAPFSVolumeSelector(diskutilVolume: [
            "APFSVolumeUUID": text,
            "DeviceIdentifier": "disk11s3",
            "Name": "xART",
        ])
        #expect(selector == .uuid(try #require(UUID(uuidString: text))))
        #expect(VPhoneAPFSVolumeSelector(diskutilVolume: ["VolumeUUID": text]) == nil)
        #expect(VPhoneAPFSVolumeSelector(diskutilVolume: nil) == nil)
    }
}
