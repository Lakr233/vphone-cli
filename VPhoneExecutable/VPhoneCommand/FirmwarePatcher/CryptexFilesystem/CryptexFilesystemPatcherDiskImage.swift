// CryptexFilesystemPatcherDiskImage.swift — Disk image attach, convert and copy helpers.
//
// Split out of CryptexFilesystemPatcher.swift. The diskutil layer: attaching and
// detaching images, converting between RAW and UDRW, resizing, unmounting, and the
// copyfile-based volume copy used to merge a cryptex into the target volume.

import Foundation
import VPhoneCoreKit

extension CryptexFilesystemPatcher {
    func copyImageContents(
        source: URL,
        destination: URL,
        sourceLedger: VPhoneAPFSOwnershipLedger? = nil,
        targetLedger: VPhoneAPFSOwnershipLedger? = nil,
        clearSetID: Bool = true,
    ) throws {
        let input = try VPhoneConfinedDirectory.pin(absolutePath: source.path, ownershipLedger: sourceLedger)
        let output = try VPhoneConfinedDirectory.pin(absolutePath: destination.path, ownershipLedger: targetLedger)
        if let targetLedger {
            let srcMeta = try input.metadata()
            let dstMeta = try output.metadata()
            let attrs = sourceLedger?.effectiveAttributes(for: srcMeta)
                ?? VPhoneAPFSInodeAttributes(uid: srcMeta.st_uid, gid: srcMeta.st_gid, mode: srcMeta.st_mode)
            var perm = attrs.permissionBits
            if clearSetID {
                perm &= ~(S_ISUID | S_ISGID)
            }
            targetLedger.record(
                inode: UInt64(dstMeta.st_ino),
                uid: attrs.uid,
                gid: attrs.gid,
                mode: S_IFDIR | perm,
            )
            try? output.setPermissions(mode: perm)
        }
        // The caller just created the empty destination. Preserve guest links
        // without following them and refuse special files.
        for name in try input.entries() {
            if try input.isDirectory(name) {
                try output.copyTree(from: input.directory(name), to: name, clearSetID: clearSetID)
            } else if let link = try input.readLink(name) {
                try output.createSymlink(target: link, at: name)
                if let targetLedger,
                   let srcMeta = try input.status(name),
                   let dstMeta = try output.status(name)
                {
                    let attrs = sourceLedger?.effectiveAttributes(for: srcMeta)
                        ?? VPhoneAPFSInodeAttributes(uid: srcMeta.st_uid, gid: srcMeta.st_gid, mode: srcMeta.st_mode)
                    targetLedger.record(
                        inode: UInt64(dstMeta.st_ino),
                        uid: attrs.uid,
                        gid: attrs.gid,
                        mode: S_IFLNK | attrs.permissionBits,
                    )
                }
            } else if geteuid() != 0,
                      let srcMeta = try input.status(name),
                      srcMeta.st_mode & S_IFMT == S_IFREG,
                      srcMeta.st_size == 0,
                      (srcMeta.st_mode & 0o444) == 0
            {
                // Apple's system root ships 0-byte mode-0000 markers such as
                // `/.file` (volfs anchor). Non-root cannot open(O_RDONLY) a
                // mode-0 file, so recreate the empty file directly and record
                // its true on-disk ownership and permissions.
                let attrs = sourceLedger?.effectiveAttributes(for: srcMeta)
                    ?? VPhoneAPFSInodeAttributes(uid: srcMeta.st_uid, gid: srcMeta.st_gid, mode: srcMeta.st_mode)
                var perm = attrs.permissionBits
                if clearSetID {
                    perm &= ~(S_ISUID | S_ISGID)
                }
                try output.writeFile(name, contents: Data(), mode: perm, owner: nil)
                if let targetLedger, let dstMeta = try output.status(name) {
                    targetLedger.record(
                        inode: UInt64(dstMeta.st_ino),
                        uid: attrs.uid,
                        gid: attrs.gid,
                        mode: S_IFREG | perm,
                    )
                }
            } else {
                try input.copyFile(from: name, to: name, in: output)
                if let targetLedger,
                   let srcMeta = try input.status(name),
                   let dstMeta = try output.status(name)
                {
                    let attrs = sourceLedger?.effectiveAttributes(for: srcMeta)
                        ?? VPhoneAPFSInodeAttributes(uid: srcMeta.st_uid, gid: srcMeta.st_gid, mode: srcMeta.st_mode)
                    var perm = attrs.permissionBits
                    if clearSetID {
                        perm &= ~(S_ISUID | S_ISGID)
                    }
                    targetLedger.record(
                        inode: UInt64(dstMeta.st_ino),
                        uid: attrs.uid,
                        gid: attrs.gid,
                        mode: S_IFREG | perm,
                    )
                }
            }
        }
    }

    // MARK: - Rootless Unsealed Target Image

    /// Read true on-disk APFS inode attributes from `imagePath`. If `imagePath`
    /// is a UDIF/compressed DMG rather than a raw APFS image, convert it to a
    /// temporary RAW copy first and delete the temporary copy immediately after.
    func readVolumeInodes(fromDiskImage imagePath: URL) throws -> [UInt64: VPhoneAPFSInodeAttributes] {
        do {
            return try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: imagePath, volume: .first)
        } catch VPhoneAPFSInodeTableError.invalidContainer {
            let tempRaw = try createTmpDir().appending(path: "inodes-source.dmg")
            defer { try? FileManager.default.removeItem(at: tempRaw) }
            try convertToUDRWImage(input: imagePath, output: tempRaw)
            return try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: tempRaw, volume: .first)
        }
    }

    /// Unprivileged counterpart to `convertToRawImage` + `mount -u -w`:
    /// Apple's `OS.dmg` is a sealed APFS volume, which non-root cannot remount
    /// read-write. Instead, read its true on-disk inode attributes, create a
    /// fresh unsealed blank RAW APFS image with matching volume name and merge
    /// headroom, attach it read-write without root, copy the OS tree while
    /// recording true ownership and modes into `targetLedger`, then eject and
    /// delete the decrypted OS input before merging cryptexes.
    func prepareUnsealedTargetImage(
        from osDmgPath: URL,
        to targetImagePath: URL,
        targetLedger: VPhoneAPFSOwnershipLedger,
    ) throws -> (device: String, mount: String) {
        let osInodes = try readVolumeInodes(fromDiskImage: osDmgPath)
        let osLedger = VPhoneAPFSOwnershipLedger(originalInodes: osInodes)

        let (osDevice, osMount) = try attachImage(path: osDmgPath, readonly: true)
        let volumeInfo: (volumeName: String, totalSize: Int64, partitioned: Bool)
        do {
            volumeInfo = try queryVolumeDetails(deviceNode: osDevice)
        } catch {
            try? detachImage(deviceNode: osDevice)
            throw error
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: osDmgPath.path)[.size] as? NSNumber)?.int64Value ?? 0
        let targetSize = Self.blankImageSize(volumeTotalSize: volumeInfo.totalSize, sourceFileSize: fileSize)
        do {
            try createBlankAPFSImage(
                at: targetImagePath,
                size: targetSize,
                volumeName: volumeInfo.volumeName,
                partitioned: volumeInfo.partitioned,
            )
        } catch {
            try? detachImage(deviceNode: osDevice)
            throw error
        }

        let (targetDevice, targetMount): (String, String)
        do {
            (targetDevice, targetMount) = try attachImage(path: targetImagePath, readonly: false, forceRW: false)
        } catch {
            try? detachImage(deviceNode: osDevice)
            throw error
        }

        do {
            print("- Copying OS filesystem into unsealed image…")
            try copyImageContents(
                source: URL(filePath: osMount),
                destination: URL(filePath: targetMount),
                sourceLedger: osLedger,
                targetLedger: targetLedger,
                clearSetID: false,
            )
            try detachImage(deviceNode: osDevice)
            try? FileManager.default.removeItem(at: osDmgPath)
        } catch {
            try? detachImage(deviceNode: osDevice)
            try? detachImage(deviceNode: targetDevice)
            throw error
        }

        return (targetDevice, targetMount)
    }

    /// Create a fresh, unsealed blank RAW APFS disk image that can be mounted
    /// read-write without root privileges, preserving whether the source OS
    /// image uses a GPT partition map or a whole-file APFS container.
    ///
    /// The volume is case-sensitive, as an iOS system volume is: APFS
    /// incompatible features 0x8 (normalization-insensitive), to which the
    /// seal adds 0x20. `diskutil image create blank` makes only
    /// case-insensitive APFS, so a GPT image has its APFS partition
    /// reformatted with `newfs_apfs -e`, which also formats the whole-file one.
    func createBlankAPFSImage(
        at output: URL,
        size: Int64,
        volumeName: String,
        partitioned: Bool = true,
    ) throws {
        if FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.removeItem(at: output)
        }
        let resolvedName = volumeName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = resolvedName.isEmpty ? "System" : resolvedName
        if partitioned {
            _ = try runProcess("/usr/sbin/diskutil", [
                "image", "create", "blank",
                "-size", String(size),
                "-volumeName", finalName,
                "-fs", "APFS",
                "-format", "RAW",
                output.path,
            ])
        } else {
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let handle = try FileHandle(forWritingTo: output)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
        }
        let attached = try VPhoneWorkFolderGuard.shared.attaching(output) {
            try runProcess("/usr/sbin/diskutil", ["image", "attach", "-noMount", output.path])
        }
        guard let target = Self.blankImageFormatTarget(attachOutput: attached, partitioned: partitioned) else {
            detachReportedImage(in: attached)
            let expected = partitioned ? "an Apple_APFS partition" : "a whole disk"
            throw ProcessError.failed(0, "diskutil did not report \(expected) for \(output.lastPathComponent):\n\(attached)")
        }
        attachedDevices.insert(target.wholeDisk)
        defer { try? detachImage(deviceNode: target.wholeDisk) }
        _ = try runProcess("/sbin/newfs_apfs", ["-e", "-v", finalName, target.device])
    }

    /// The device `createBlankAPFSImage` formats, read from the output of
    /// `diskutil image attach -noMount`, and the whole disk to detach after:
    /// the `Apple_APFS` partition of a GPT image, or the whole disk of a
    /// partitionless one.
    static func blankImageFormatTarget(attachOutput: String, partitioned: Bool) -> (device: String, wholeDisk: String)? {
        let rows = attachOutput.split(whereSeparator: \.isNewline).map {
            $0.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        let wholeDisk = rows.lazy.compactMap(\.first).first {
            $0.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil
        }
        guard let wholeDisk else { return nil }
        guard partitioned else { return (wholeDisk, wholeDisk) }
        let partition = rows.first { row in
            row.count >= 2 && row[1] == "Apple_APFS" && row[0].hasPrefix(wholeDisk + "s")
        }
        guard let device = partition?.first else { return nil }
        return (device, wholeDisk)
    }

    /// Compute the sparse RAW size for a blank merge target image, aligned up
    /// to a 4 KiB sector boundary.
    static func blankImageSize(volumeTotalSize: Int64, sourceFileSize: Int64) -> Int64 {
        let base = max(volumeTotalSize, sourceFileSize)
        let raw = base + mergeHeadroom
        let blockSize: Int64 = 4096
        return ((raw + blockSize - 1) / blockSize) * blockSize
    }

    func queryVolumeInfo(deviceNode: String) throws -> (volumeName: String, totalSize: Int64) {
        let details = try queryVolumeDetails(deviceNode: deviceNode)
        return (details.volumeName, details.totalSize)
    }

    func queryVolumeDetails(deviceNode: String) throws -> (volumeName: String, totalSize: Int64, partitioned: Bool) {
        let output = try runProcess("/usr/sbin/diskutil", ["info", "-plist", deviceNode])
        return try Self.volumeDetails(fromDiskutilInfoPlist: output)
    }

    /// Parse `VolumeName` and `TotalSize` from `diskutil info -plist`, tolerant
    /// of any warning text preceding the XML declaration.
    static func volumeInfo(fromDiskutilInfoPlist output: String) throws -> (volumeName: String, totalSize: Int64) {
        let details = try volumeDetails(fromDiskutilInfoPlist: output)
        return (details.volumeName, details.totalSize)
    }

    static func volumeDetails(fromDiskutilInfoPlist output: String) throws -> (volumeName: String, totalSize: Int64, partitioned: Bool) {
        let body = output.range(of: "<?xml").map { String(output[$0.lowerBound...]) } ?? output
        guard let data = body.data(using: .utf8),
              let root = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil,
              ) as? [String: Any]
        else {
            throw ProcessError.failed(0, "diskutil info did not return a plist:\n\(output)")
        }
        let rawName = (root["VolumeName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let volumeName = rawName.isEmpty ? "System" : rawName
        let totalSize = (root["TotalSize"] as? NSNumber)?.int64Value
            ?? (root["Size"] as? NSNumber)?.int64Value
            ?? 0
        let stores = root["APFSPhysicalStores"] as? [[String: Any]]
        let storeID = stores?.first?["APFSPhysicalStore"] as? String
        let partitioned = if let storeID {
            storeID.range(of: #"^disk[0-9]+s[0-9]+$"#, options: .regularExpression) != nil
        } else {
            true
        }
        return (volumeName, totalSize, partitioned)
    }

    func convertToRawImage(input: URL, output: URL) throws {
        let arguments = if #available(macOS 26, *) {
            ["image", "create", "from", "-format", "RAW", input.path, output.path]
        } else {
            ["image", "create", "from", "-format", "RAW", "-source", input.path, output.path]
        }
        _ = try runProcess("/usr/sbin/diskutil", arguments)

        // Resize to max. Asking diskutil how big it may get returns a plist, and
        // reading one value out of it used to be `/bin/sh -c "… | plutil -extract
        // max raw -o - -"`: a shell and a second tool to parse what this process
        // can read directly — and a pipeline whose stdout is also where diskutil's
        // own warnings land, so a noisy run produced a "size" that was a sentence.
        let sizes = try runProcess("/usr/sbin/diskutil", [
            "image", "resize", "-plist", output.path,
        ])
        let maxsize = try Self.maxResizeSize(fromDiskutilPlist: sizes)
        let size = (try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.int64Value ?? 0
        if let limit = Int64(maxsize), limit > size {
            _ = try runProcess("/usr/sbin/diskutil", [
                "image", "resize", "-size", maxsize, output.path,
            ])
            return
        }
        // An OS image with no partition map (iOS 26.5's 094-54920-099, 9.3 GB
        // with 537 MB free) has its container on the whole file, and diskutil's
        // max is then its current size: merging the System OS cryptex ran out
        // of space in the image. It grows as growImage grows such an image;
        // the room is sparse, and shrinkImage gives it back after the merge.
        try growImage(dmg: output, by: Self.mergeHeadroom)
    }

    /// Room the cryptexes and the guest additions need on the OS volume.
    static let mergeHeadroom: Int64 = 16 << 30

    /// The `max` value out of `diskutil image resize --plist`, as the string
    /// `--size` wants back.
    ///
    /// `runProcess` merges stderr into stdout, so the plist may arrive with a
    /// line of diskutil's own in front of it; the parse starts at the XML
    /// declaration rather than assuming the first byte is one.
    static func maxResizeSize(fromDiskutilPlist output: String) throws -> String {
        let body = output.range(of: "<?xml").map { String(output[$0.lowerBound...]) } ?? output
        guard let data = body.data(using: .utf8),
              let root = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil,
              ) as? [String: Any]
        else {
            throw ProcessError.failed(0, "diskutil did not return a plist:\n\(output)")
        }
        switch root["max"] {
        case let number as NSNumber: return number.stringValue
        case let string as String: return string
        default:
            throw ProcessError.failed(0, "no 'max' size in diskutil's plist:\n\(output)")
        }
    }

    func convertToUDRWImage(input: URL, output: URL) throws {
        if FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.removeItem(at: output)
        }
        // diskutil calls the former UDRW read-write format RAW.
        let arguments = if #available(macOS 26, *) {
            ["image", "create", "from", "-format", "RAW", input.path, output.path]
        } else {
            ["image", "create", "from", "-format", "RAW", "-source", input.path, output.path]
        }
        _ = try runProcess("/usr/sbin/diskutil", arguments)
    }

    /// Put the merged image at its place in the restore tree.
    ///
    /// It is RAW already and nothing else needs it, so it is renamed. A
    /// conversion to RAW only wrote the same bytes again, about 22 GiB for an
    /// iPhone, at the point where `fw patch` needs the most room.
    /// `createTmpDir` is inside `restoreDir`, so both names are on one volume.
    func moveMergedImage(from input: URL, to output: URL) throws {
        guard rename(input.path, output.path) == 0 else {
            let reason = String(cString: strerror(errno))
            throw ProcessError.failed(0, "could not move \(input.lastPathComponent) to \(output.lastPathComponent): \(reason)")
        }
    }

    func shrinkImage(dmg: URL) throws {
        _ = try runProcess("/usr/sbin/diskutil", [
            "image",
            "resize",
            "-size", "min",
            dmg.path,
        ])
    }

    /// Room `apfs_sealvolume` needs on the merged volume to remap its fsroot tree.
    static let sealHeadroom: Int64 = 2 << 30

    /// Add `bytes` to the image's size, for a tool that needs room on a
    /// volume `shrinkImage` left at its minimum.
    ///
    /// diskutil grows an image only up to the size its container already
    /// spans. A system image with no partition map sits on the whole file, so
    /// once it is merged at that size there is nothing left: watchOS 26.4's
    /// stopped at 11.2 GB on macOS 26.6.2 ("Requested size exceeds maximum
    /// size"), and the seal then ran out of space remapping its fsroot tree.
    /// Such an image grows by extending the file and letting the container
    /// fill it.
    func growImage(dmg: URL, by bytes: Int64) throws {
        // Extending a file whose size is unknown would cut it to `bytes`.
        guard let size = (try FileManager.default.attributesOfItem(atPath: dmg.path)[.size] as? NSNumber)?.int64Value,
              size > 0
        else {
            throw ProcessError.failed(0, "could not read the size of \(dmg.lastPathComponent) to grow it")
        }
        let sizes = try runProcess("/usr/sbin/diskutil", ["image", "resize", "-plist", dmg.path])
        let limit = try Int64(Self.maxResizeSize(fromDiskutilPlist: sizes))
        if let limit, size + bytes <= limit {
            _ = try runProcess("/usr/sbin/diskutil", [
                "image", "resize", "-size", String(size + bytes), dmg.path,
            ])
            return
        }
        // Only a container on the whole file grows with it: behind a partition
        // map, the map and its backup header would still end at the old size.
        let probe = try VPhoneWorkFolderGuard.shared.attaching(dmg) {
            try runProcess("/usr/sbin/diskutil", ["image", "attach", "-noMount", dmg.path])
        }
        detachReportedImage(in: probe)
        guard !Self.hasPartitionMap(attachOutput: probe) else {
            throw ProcessError.failed(0, "\(dmg.lastPathComponent) has a partition map, and diskutil grows it no further than \(limit.map(String.init) ?? "its current size") bytes; \(bytes) more are needed")
        }
        let handle = try FileHandle(forWritingTo: dmg)
        try handle.truncate(atOffset: UInt64(size + bytes))
        try handle.close()
        let volume = try attachImageWithoutMounting(path: dmg)
        defer { try? detachImage(deviceNode: volume) }
        // disk7s1 → disk7: `0` makes the container take all of its physical store.
        let container = volume.replacingOccurrences(of: #"s[0-9]+$"#, with: "", options: .regularExpression)
        _ = try runProcess("/usr/sbin/diskutil", ["apfs", "resizeContainer", container, "0"])
        print("  [+] Grew \(dmg.lastPathComponent)'s container past diskutil's limit by \(bytes) bytes")
    }

    /// Whether `diskutil image attach` reported a partition map (a
    /// `…_partition_scheme` disk or an `Apple_APFS` partition) rather than an
    /// APFS container on the whole image.
    static func hasPartitionMap(attachOutput output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.count >= 2 && (fields[1].hasSuffix("_partition_scheme") || fields[1] == "Apple_APFS")
        }
    }

    /// Attach an image without mounting anything, and return its APFS volume's
    /// device node.
    func attachImageWithoutMounting(path: URL) throws -> String {
        let output: String
        do {
            output = try VPhoneWorkFolderGuard.shared.attaching(path) {
                try runProcess("/usr/sbin/diskutil", ["image", "attach", "-noMount", path.path])
            }
        } catch let ProcessError.failed(status, output) {
            detachReportedImage(in: output)
            throw ProcessError.failed(status, output)
        }
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[0].hasPrefix("/dev/disk"), fields[1] == "Apple_APFS_Volume" else {
                continue
            }
            let device = String(fields[0])
            attachedDevices.insert(device)
            return device
        }
        detachReportedImage(in: output)
        throw FirmwareManifest.ManifestError.missingKey("APFS volume in \(path.lastPathComponent)")
    }

    /// Delete the event log the host's fseventsd keeps on a writable mount.
    ///
    /// Apple's system volumes have no `.fseventsd`, and the restore writes
    /// `.fseventsd/.ramdisk-boot-done` into the one it restores. A log the host
    /// left in the image shows up in the mtree, the restored volume then no
    /// longer matches it, and the restore fails at `seal_system_volume`
    /// ("mtree: cannot generate the XML dictionary"). Deleting the directory on
    /// the mounted volume also stops fseventsd writing it again for this mount.
    func removeHostEventLog(mount: String) throws {
        let directory = try pinTargetMount(mount)
        try directory.removeItem(".fseventsd")
    }

    /// attachImage returns the device and mount point
    func attachImage(path: URL, readonly: Bool = false, forceRW: Bool = false) throws -> (String, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        let mountPoint = try createMountDir().appending(path: "volume")
        // diskutil image attach refuses a mount point that does not exist
        // ("Mount point … doesn't exist", macOS 26.6.2).
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        process.arguments = if readonly {
            [
                "image", "attach", "-mountPoint", mountPoint.path, "-nobrowse",
                "-readOnly",
                path.path,
            ]
        } else {
            [
                "image", "attach", "-mountPoint", mountPoint.path, "-nobrowse",
                path.path,
            ]
        }

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let data = try VPhoneWorkFolderGuard.shared.attaching(path) {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return data
        }
        guard process.terminationStatus == 0 else {
            let output = String(data: data, encoding: .utf8) ?? ""
            detachReportedImage(in: output)
            throw ProcessError.failed(process.terminationStatus, output)
        }

        let output = String(decoding: data, as: UTF8.self)
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 3, fields[0].hasPrefix("/dev/disk"), fields[2].hasPrefix("/") else {
                continue
            }
            let device = fields[0]
            let mountPoint = fields[2]

            attachedDevices.insert(device)
            if forceRW {
                do {
                    _ = try runProcess("/sbin/mount", ["-u", "-w", device, mountPoint])
                } catch {
                    try? detachImage(deviceNode: device)
                    throw error
                }
            }
            return (device, mountPoint)
        }
        detachReportedImage(in: String(data: data, encoding: .utf8) ?? "")
        throw FirmwareManifest.ManifestError.missingKey("dev-entry or mount-point")
    }

    private func detachReportedImage(in output: String) {
        guard let range = output.range(of: #"/dev/disk[0-9]+"#, options: .regularExpression) else {
            return
        }
        let device = String(output[range])
        attachedDevices.insert(device)
        try? detachImage(deviceNode: device)
    }

    func detachImage(deviceNode: String) throws {
        do {
            _ = try runProcess("/usr/sbin/diskutil", ["eject", deviceNode])
        } catch {
            _ = try runProcess("/usr/sbin/diskutil", ["unmountDisk", "force", deviceNode])
            _ = try runProcess("/usr/sbin/diskutil", ["eject", deviceNode])
        }
        attachedDevices.remove(deviceNode)
        VPhoneWorkFolderGuard.shared.cleanedUp()
    }
}
