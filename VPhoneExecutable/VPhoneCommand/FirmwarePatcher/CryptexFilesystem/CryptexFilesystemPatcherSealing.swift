// CryptexFilesystemPatcherSealing.swift — Trust cache, mtree and SystemVolume seal generation.
//
// Split out of CryptexFilesystemPatcher.swift. Everything that turns the merged image into a
// sealed system volume: the static trust cache, the mtree, the digest database and root hash
// produced by apfs_sealvolume, and the Ap,SystemVolumeCanonicalMetadata container.

import Foundation
import VPhoneCoreKit
import Img4tool

extension CryptexFilesystemPatcher {
    /// `ipsw img4 im4p create --type T --version V` three times over. Img4tool is
    /// already a dependency of this module and builds the same DER: the IM4P
    /// SEQUENCE is the string "IM4P", the four-character type, the description
    /// — which is what ipsw's `--version` set — and the payload OCTET STRING.
    /// Dropping the subprocess takes the last Homebrew program out of the
    /// firmware pipeline.
    private func wrap(_ payload: URL, fourcc: String, description: String, named: String) throws -> URL {
        let im4pPath = try createTmpDir().appending(path: named)
        // Mapped: the mtree .aar this wraps is the whole system volume's
        // metadata and runs to hundreds of megabytes.
        let im4p = try IM4P(
            fourcc: fourcc,
            description: description,
            payload: Data(contentsOf: payload, options: .mappedIfSafe),
        )
        try im4p.data.write(to: im4pPath)
        return im4pPath
    }

    func wrapRootHash(_ rootHashPath: URL) throws -> URL {
        try wrap(rootHashPath, fourcc: "isys", description: "0", named: "metadata.root_hash")
    }

    func wrapTrustcache(_ trustcache: URL) throws -> URL {
        try wrap(trustcache, fourcc: "trst", description: "1", named: "new.filesystem")
    }

    func compressCanonicalMetadata(mtree: URL, digestDb: URL) throws -> URL {
        let tmpDir = try createTmpDir()
        let targetMtree = tmpDir.appending(path: mtree.lastPathComponent)
        try FileManager.default.copyItem(at: mtree, to: targetMtree)
        let targetDigestDb = tmpDir.appending(path: digestDb.lastPathComponent)
        try FileManager.default.copyItem(at: digestDb, to: targetDigestDb)

        let archivePath = tmpDir.appending(path: "payload.aar")
        _ = try runProcess("/usr/bin/aa", [
            "archive",
            "-d", tmpDir.path,
            "-o", archivePath.path,
        ])

        return try wrap(archivePath, fourcc: "msys", description: "0", named: "metadata.mtree")
    }

    private func identifyApfsSealvolume() throws -> URL {
        let iosVersion = try getProductVersion()
        let toolName = "apfs_sealvolume_\(iosVersion)"
        let defaultPath = restoreDir.appendingPathComponent(".tools").appendingPathComponent(toolName)
        // As root, never execute a tool from an environment override. When
        // unprivileged, honor `VPHONE_SEAL_DIR` if it contains this version
        // and otherwise fall back to the tool staged in `restoreDir/.tools`.
        let path: URL
        if geteuid() != 0,
           let envDir = ProcessInfo.processInfo.environment["VPHONE_SEAL_DIR"],
           !envDir.isEmpty
        {
            let envPath = URL(fileURLWithPath: envDir).appendingPathComponent(toolName)
            path = FileManager.default.fileExists(atPath: envPath.path) ? envPath : defaultPath
        } else {
            path = defaultPath
        }
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw FirmwareManifest.ManifestError.fileNotFound(path.path)
        }
        guard FileManager.default.isExecutableFile(atPath: path.path) else {
            throw ProcessError.notExecutable(path.path)
        }
        return path
    }

    func createDigestAndHash(filesystem: URL, mtree: URL, remap: Bool, editedSince: Date) throws -> (URL, URL) {
        // Not mounted: apfs_sealvolume needs only the device, and a mount would
        // change the volume after the mtree described it, so the root hash here
        // would differ from the one the restore computes from that mtree.
        let device = try attachImageWithoutMounting(path: filesystem)
        defer { try? detachImage(deviceNode: device) }

        let tmpDir = try createTmpDir()
        let digestDbPath = tmpDir.appending(path: "digest.db")
        let rootHashPath = tmpDir.appending(path: "root_hash")
        let mtreeRemapPath = tmpDir.appending(path: "mtree_remap.xml")
        let sealLogPath = tmpDir.appending(path: "seal.log")

        // The modification time the restore will derive from the mtree. A
        // cloudOS 27 restore ramdisk takes the "fast mtree path" and always
        // remaps, with the root's time.
        let fastMtree = Self.usesFastMtree(cloudOSVersion: FirmwarePipeline.readCloudOSProductVersion(restoreDir))
        let remap = remap || fastMtree
        let modificationTime = try !remap ? "" : fastMtree ? parseRootTime(mtree: mtree) : parseEditTime(mtree: mtree, since: editedSince)
        let remapContent = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \(remap ? """
            <key>MODIFICATION</key>
            <integer>\(modificationTime)</integer>
        """ : "")
        </dict>
        </plist>
        """
        print("Modification time: \(remap ? modificationTime : "none")")
        FileManager.default.createFile(atPath: mtreeRemapPath.path, contents: remapContent.data(using: .utf8))

        let sealvolume = try identifyApfsSealvolume()
        FileManager.default.createFile(atPath: sealLogPath.path, contents: nil)
        do {
            _ = try runProcess(sealvolume.path, [
                "-R", mtreeRemapPath.path,
                "-U", digestDbPath.path, // Save digest records
                "-M", rootHashPath.path, // Save root hash
                device,
            ], output: sealLogPath)
        } catch {
            // apfs_sealvolume says why it rejects a volume only in its log
            // (exit 65 = EX_DATAERR), which goes with the temporary directory.
            let log = (try? String(contentsOf: sealLogPath, encoding: .utf8)) ?? ""
            print("apfs_sealvolume log (last 60 lines):")
            print(log.split(separator: "\n", omittingEmptySubsequences: false).suffix(60).joined(separator: "\n"))
            throw error
        }
        return (digestDbPath, rootHashPath)
    }

    /// Whether a restore from the ramdisk of cloudOS `cloudOSVersion` seals
    /// with restored's "fast mtree path": it skips `mtree -m` and writes
    /// MODIFICATION from the time of the first entry of the mtree it was
    /// given (the root's), cut to whole seconds ("Found remapper time of:
    /// 1792721395", then apfs_sealvolume's "Timestamp set by B+I is
    /// 1792721395000000000").
    ///
    /// The restore option `SealedVolumeUseFastMtree` decides, and the
    /// restore ramdisk's `restored_external` supplies its default: false in
    /// cloudOS 26.4 (23E5207q), true in cloudOS 27.2 (24B115). Neither ramdisk
    /// has a `/usr/local/share/restore/options*.plist` to override it, and
    /// the host cannot: the option is not on restored's allow-list of host
    /// restore options. The iOS version being merged plays no part, so iOS 27
    /// on the cloudOS 26.4 ramdisk still goes through `mtree -m` ("Fast mtree
    /// path not enabled"), and sealing it with the root's time gives an
    /// "Invalid root hash". An unknown version counts as 26.x.
    static func usesFastMtree(cloudOSVersion: String?) -> Bool {
        (Int(cloudOSVersion?.split(separator: ".").first ?? "") ?? 0) >= 27
    }

    /// The time of the mtree's first entry (the root), cut to whole seconds and
    /// given in nanoseconds, as the fast mtree path writes it.
    func parseRootTime(mtree: URL) throws -> String {
        guard let mtreeData = FileManager.default.contents(atPath: mtree.path),
              let text = String(data: mtreeData, encoding: .utf8)
        else {
            throw FirmwareManifest.ManifestError.fileNotFound(mtree.path)
        }
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("/set") && !line.hasPrefix("#") {
            guard let match = line.range(of: #"time=[0-9]+"#, options: .regularExpression) else {
                continue
            }
            return String(line[match].dropFirst("time=".count)) + "000000000"
        }
        throw FirmwareManifest.ManifestError.fileNotFound("an entry with a time in \(mtree.path)")
    }

    /// The modification time of the first mtree entry edited since `since`, in
    /// nanoseconds.
    ///
    /// The restore seals the volume with the time its own `mtree -m` derives,
    /// and `mtree -m` takes it from the first entry, in walk order, whose time
    /// differs from the mtree. The restore gets the image as it was encrypted,
    /// before `removeSpecificSystemFiles`, so that is the first entry this run
    /// edited afterwards: the root when removing a host `.fseventsd` edited
    /// it, otherwise `/private/var` (`-nobrowse` mounts get no `.fseventsd`,
    /// so the root keeps the IPSW's time). The mtree lists entries in
    /// walk order. Any other value gives this side a root hash the restore
    /// rejects ("Invalid root hash").
    func parseEditTime(mtree: URL, since: Date) throws -> String {
        guard let mtreeData = FileManager.default.contents(atPath: mtree.path),
              let text = String(data: mtreeData, encoding: .utf8)
        else {
            throw FirmwareManifest.ManifestError.fileNotFound(mtree.path)
        }
        // File times have nanoseconds, so the edits are in the second `since`
        // falls in or later; everything before the edits is older.
        let threshold = Int(since.timeIntervalSince1970.rounded(.down))
        // An entry continues on the next line after a trailing backslash, so
        // each line is searched on its own and entries need not be joined.
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("/set") {
            guard let match = line.range(of: #"time=[0-9]+\.[0-9]+"#, options: .regularExpression) else {
                continue
            }
            let value = line[match].dropFirst("time=".count)
            let parts = value.split(separator: ".")
            guard let seconds = Int(parts[0]), seconds >= threshold else { continue }
            return parts.joined()
        }
        throw FirmwareManifest.ManifestError.fileNotFound("an entry edited since \(since) in \(mtree.path)")
    }

    func createMtree(filesystem: URL) throws -> URL {
        let trueInodes: [UInt64: VPhoneAPFSInodeAttributes]? = geteuid() == 0
            ? nil
            : try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: filesystem, volume: .first)

        let (device, mount) = try attachImage(path: filesystem, readonly: true)
        defer { try? detachImage(deviceNode: device) }

        let tmpDir = try createTmpDir()
        let mtreeFile = tmpDir.appending(path: "mtree.txt")
        FileManager.default.createFile(atPath: mtreeFile.path, contents: nil)
        _ = try runProcess("/usr/sbin/mtree", [
            "-c",
            "-p", mount,
        ], output: mtreeFile)

        if let trueInodes {
            let rawText = try String(contentsOf: mtreeFile, encoding: .utf8)
            let rewritten = Self.rewriteMtreeOwnership(
                mtreeText: rawText,
                mountPath: mount,
                trueInodes: trueInodes,
            )
            try rewritten.write(to: mtreeFile, atomically: true, encoding: .utf8)
        }
        return mtreeFile
    }

    // MARK: - Rootless Mtree Ownership Reconstruction

    /// Rewrite BSD `mtree -c` output produced on an unprivileged `noowners`
    /// mount so `/set` defaults use `uid=0 gid=0` and every entry carries the
    /// true on-disk `(uid, gid, mode)` from `trueInodes` (keyed by `st_ino`).
    static func rewriteMtreeOwnership(
        mtreeText: String,
        mountPath: String,
        trueInodes: [UInt64: VPhoneAPFSInodeAttributes],
    ) -> String {
        let normalizedMount = mountPath.hasSuffix("/") && mountPath.count > 1
            ? String(mountPath.dropLast())
            : mountPath
        let rawLines = mtreeText.split(separator: "\n", omittingEmptySubsequences: false)
        var outputLines: [String] = []
        outputLines.reserveCapacity(rawLines.count)

        var dirStack: [String] = []
        var setType: String?
        var setUID: uid_t?
        var setGID: gid_t?
        var setMode: mode_t?

        var index = 0
        while index < rawLines.count {
            let firstLine = rawLines[index]
            let firstTrimmed = firstLine.drop(while: { $0 == " " || $0 == "\t" })
            if firstTrimmed.isEmpty || firstTrimmed.hasPrefix("#") {
                outputLines.append(String(firstLine))
                index += 1
                continue
            }

            var logical = String(firstLine)
            while logical.hasSuffix("\\"), index + 1 < rawLines.count {
                logical.removeLast()
                index += 1
                let continuation = rawLines[index].drop(while: { $0 == " " || $0 == "\t" })
                if !continuation.isEmpty {
                    if !logical.isEmpty, let last = logical.last, last != " ", last != "\t" {
                        logical.append(" ")
                    }
                    logical.append(contentsOf: continuation)
                }
            }
            index += 1

            let indent = String(logical.prefix(while: { $0 == " " || $0 == "\t" }))
            let body = logical.dropFirst(indent.count)
            let tokens = splitASCIIWhitespace(body)
            guard let firstToken = tokens.first else {
                outputLines.append(logical)
                continue
            }

            if firstToken == "..", tokens.count == 1 {
                if !dirStack.isEmpty {
                    dirStack.removeLast()
                }
                outputLines.append(logical)
                continue
            }

            if firstToken == "/set" {
                var rebuilt = ["/set"]
                for token in tokens.dropFirst() {
                    if token.hasPrefix("uid=") {
                        setUID = 0
                        rebuilt.append("uid=0")
                    } else if token.hasPrefix("gid=") {
                        setGID = 0
                        rebuilt.append("gid=0")
                    } else if token.hasPrefix("type=") {
                        setType = String(token.dropFirst("type=".count))
                        rebuilt.append(token)
                    } else if token.hasPrefix("mode=") {
                        let rawMode = token.dropFirst("mode=".count)
                        if let parsed = UInt32(rawMode, radix: 8) {
                            setMode = mode_t(parsed & 0o7777)
                        }
                        rebuilt.append(token)
                    } else {
                        rebuilt.append(token)
                    }
                }
                outputLines.append(indent + rebuilt.joined(separator: " "))
                continue
            }

            if firstToken == "/unset" {
                for token in tokens.dropFirst() {
                    switch token {
                    case "all":
                        setType = nil
                        setUID = nil
                        setGID = nil
                        setMode = nil
                    case "type":
                        setType = nil
                    case "uid":
                        setUID = nil
                    case "gid":
                        setGID = nil
                    case "mode":
                        setMode = nil
                    default:
                        break
                    }
                }
                outputLines.append(logical)
                continue
            }

            let attributes = tokens.dropFirst()
            var explicitType: String?
            var explicitMode: mode_t?
            var remainingAttributes: [String] = []
            remainingAttributes.reserveCapacity(attributes.count)

            for token in attributes {
                if token.hasPrefix("type=") {
                    explicitType = String(token.dropFirst("type=".count))
                } else if token.hasPrefix("uid=") || token.hasPrefix("gid=") {
                    continue
                } else if token.hasPrefix("mode=") {
                    let rawMode = token.dropFirst("mode=".count)
                    if let parsed = UInt32(rawMode, radix: 8) {
                        explicitMode = mode_t(parsed & 0o7777)
                    }
                } else {
                    remainingAttributes.append(token)
                }
            }

            let entryType = explicitType ?? setType ?? "file"
            let fullPath: String
            if firstToken == "." {
                fullPath = normalizedMount
            } else {
                let decodedName = decodeMtreeVis(firstToken)
                if dirStack.isEmpty {
                    fullPath = normalizedMount + "/" + decodedName
                } else {
                    fullPath = normalizedMount + "/" + dirStack.joined(separator: "/") + "/" + decodedName
                }
                if entryType == "dir" {
                    dirStack.append(decodedName)
                }
            }

            var st = stat()
            let hasStat = lstat(fullPath, &st) == 0
            let trueUID: uid_t
            let trueGID: gid_t
            let trueMode: mode_t?
            if hasStat, let attrs = trueInodes[UInt64(st.st_ino)] {
                trueUID = attrs.uid
                trueGID = attrs.gid
                trueMode = attrs.permissionBits
            } else if hasStat {
                trueUID = 0
                trueGID = 0
                trueMode = explicitMode ?? (mode_t(st.st_mode) & 0o7777)
            } else {
                trueUID = 0
                trueGID = 0
                trueMode = explicitMode ?? setMode
            }

            var rebuiltTokens: [String] = [firstToken]
            rebuiltTokens.reserveCapacity(remainingAttributes.count + 5)
            if let explicitType {
                rebuiltTokens.append("type=\(explicitType)")
            }
            if setUID != trueUID {
                rebuiltTokens.append("uid=\(trueUID)")
            }
            if setGID != trueGID {
                rebuiltTokens.append("gid=\(trueGID)")
            }
            if let trueMode, setMode != trueMode {
                rebuiltTokens.append("mode=\(formatMtreeMode(trueMode))")
            }
            rebuiltTokens.append(contentsOf: remainingAttributes)
            outputLines.append(indent + rebuiltTokens.joined(separator: " "))
        }

        return outputLines.joined(separator: "\n")
    }

    /// Format a POSIX permission mode the way BSD `mtree -c` prints it:
    /// `0` for zero, 4-digit `0NNN` for `0001...0777`, 5-digit `0NNNN` when
    /// setuid/setgid/sticky bits are set.
    static func formatMtreeMode(_ mode: mode_t) -> String {
        let bits = mode & 0o7777
        if bits == 0 {
            return "0"
        }
        if bits > 0o777 {
            return String(format: "0%04o", bits)
        }
        return String(format: "0%03o", bits)
    }

    /// Decode BSD `vis(3)` escapes emitted by `/usr/sbin/mtree -c` (3-digit
    /// octal byte sequences including UTF-8 bytes, `\s`, `\t`, `\n`, `\\`,
    /// `\xHH`, `\^X`, `\M-X`, `\M^X`) back to the raw filename string.
    static func decodeMtreeVis(_ encoded: String) -> String {
        let utf8 = Array(encoded.utf8)
        guard utf8.contains(0x5C) else { return encoded }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.count)
        var i = 0
        while i < utf8.count {
            let b = utf8[i]
            guard b == 0x5C, i + 1 < utf8.count else {
                bytes.append(b)
                i += 1
                continue
            }
            let next = utf8[i + 1]
            // 3-digit octal escape `\OOO`
            if i + 3 < utf8.count,
               let d0 = octalDigit(next),
               let d1 = octalDigit(utf8[i + 2]),
               let d2 = octalDigit(utf8[i + 3])
            {
                let value = (UInt16(d0) << 6) | (UInt16(d1) << 3) | UInt16(d2)
                bytes.append(UInt8(value & 0xFF))
                i += 4
                continue
            }
            // Hex escape `\xHH`
            if next == 0x78, i + 3 < utf8.count,
               let h0 = hexDigit(utf8[i + 2]),
               let h1 = hexDigit(utf8[i + 3])
            {
                bytes.append((h0 << 4) | h1)
                i += 4
                continue
            }
            // Control escape `\^X`
            if next == 0x5E, i + 2 < utf8.count {
                let c = utf8[i + 2]
                bytes.append(c == 0x3F ? 0x7F : (c & 0x1F))
                i += 3
                continue
            }
            // Meta escapes `\M-X` and `\M^X`
            if next == 0x4D, i + 3 < utf8.count {
                let kind = utf8[i + 2]
                let c = utf8[i + 3]
                if kind == 0x2D {
                    bytes.append(c | 0x80)
                    i += 4
                    continue
                }
                if kind == 0x5E {
                    bytes.append((c == 0x3F ? 0x7F : (c & 0x1F)) | 0x80)
                    i += 4
                    continue
                }
            }
            switch next {
            case 0x5C: bytes.append(0x5C) // \\
            case 0x73: bytes.append(0x20) // \s
            case 0x74: bytes.append(0x09) // \t
            case 0x6E: bytes.append(0x0A) // \n
            case 0x72: bytes.append(0x0D) // \r
            case 0x62: bytes.append(0x08) // \b
            case 0x66: bytes.append(0x0C) // \f
            case 0x61: bytes.append(0x07) // \a
            case 0x76: bytes.append(0x0B) // \v
            case 0x30: bytes.append(0x00) // \0
            default: bytes.append(next)
            }
            i += 2
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func octalDigit(_ byte: UInt8) -> UInt8? {
        byte >= 0x30 && byte <= 0x37 ? byte - 0x30 : nil
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30 ... 0x39: byte - 0x30
        case 0x41 ... 0x46: byte - 0x41 + 10
        case 0x61 ... 0x66: byte - 0x61 + 10
        default: nil
        }
    }

    private static func splitASCIIWhitespace(_ text: Substring) -> [String] {
        var result: [String] = []
        var start: Substring.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch == " " || ch == "\t" {
                if let tokenStart = start {
                    result.append(String(text[tokenStart ..< index]))
                    start = nil
                }
            } else if start == nil {
                start = index
            }
            index = text.index(after: index)
        }
        if let tokenStart = start {
            result.append(String(text[tokenStart ..< text.endIndex]))
        }
        return result
    }

    func removeSpecificSystemFiles(filesystem: URL) throws -> Bool {
        let didEdit: Bool
        do {
            let (device, mount) = try attachImage(path: filesystem, forceRW: geteuid() == 0)
            defer { try? detachImage(deviceNode: device) }

            let removedPaths = [
                "private/var/MobileAsset/PreinstalledAssets",
                "private/var/MobileAsset/PreinstalledAssetsV2",
                "private/var/staged_system_apps",
            ]
            try removeHostEventLog(mount: mount)
            let directory = try VPhoneConfinedDirectory.pin(absolutePath: mount)
            var removed = false
            for path in removedPaths {
                do {
                    if try directory.exists(path) {
                        try directory.removeItem(path)
                        removed = true
                    }
                } catch VPhoneConfinedDirectoryError.missing {
                    // Some guest families have no MobileAsset directory at all.
                    continue
                }
            }
            didEdit = removed
        }
        if geteuid() != 0 {
            try VPhoneAPFSInodeTable.applyOwnership(
                imageAt: filesystem,
                volume: .first,
                updates: [:],
                defaultForUnknownOwner: (0, 0),
            )
        }
        return didEdit
    }

    func createTrustcache(filesystem: URL) throws -> URL {
        let (device, mount) = try attachImage(path: filesystem, readonly: true)
        defer { try? detachImage(deviceNode: device) }

        let oldTrustcache = try componentPath("StaticTrustCache")
        let oldTrustcachePath = restoreDir.appending(path: oldTrustcache)
        let newTrustcachePath = restoreDir.appending(path: "Firmware/new.trustcache")
        let tmpDir = try createTmpDir()

        // cryptexctl hashes Mach-O code directories only. launchd.plist's
        // detached signature is not one, so its cdhashes go in through a second
        // base trust cache. Unedited, they are Apple's and already in the first.
        var baseTrustcaches = [oldTrustcachePath]
        let volume = try VPhoneConfinedDirectory.pin(absolutePath: mount)
        if try volume.exists(CustomFirmwareDetachedSignature.launchdCacheSignaturePath) {
            let signature = try volume.readData(CustomFirmwareDetachedSignature.launchdCacheSignaturePath)
            let hashes = try CustomFirmwareDetachedSignature.codeDirectoryHashes(in: signature)
            let detached = tmpDir.appending(path: "detached.trustcache")
            try CustomFirmwareDetachedSignature.trustCache(hashes).write(to: detached)
            baseTrustcaches.append(detached)
        }

        let tcContainer = tmpDir.appending(path: "new.trustcache")
        _ = try runProcess("/System/Library/SecurityResearch/usr/bin/cryptexctl", [
            "generate-trust-cache", "--type", "static",
        ] + baseTrustcaches.flatMap { ["--base-trust-cache", $0.path] } + [
            "--output-file", tcContainer.path,
            mount,
        ])
        try addConstraintCategories(to: tcContainer)

        if FileManager.default.fileExists(atPath: newTrustcachePath.path) {
            try FileManager.default.removeItem(at: newTrustcachePath)
        }
        try FileManager.default.moveItem(at: tcContainer, to: newTrustcachePath)

        return newTrustcachePath
    }

    /// Apple's trust caches for what the merged volume holds: the OS's, and
    /// each cryptex's merged into it. A watch has no cryptexes.
    static let originalTrustCacheComponents = ["StaticTrustCache", "Cryptex1,SystemTrustCache", "Cryptex1,AppTrustCache"]

    /// Give cryptexctl's cache the launch-constraint categories of Apple's.
    ///
    /// cryptexctl writes a version 1 cache, which has no category, so every
    /// system service launched with category 0 and the kernel logged
    /// "launched as a system service unexpectedly but met System Service
    /// constraints" for each. Apple's caches are version 2 and carry a
    /// category for each CDHash. See `TrustCache.withConstraintCategories`
    /// for which entries get one.
    func addConstraintCategories(to trustCache: URL) throws {
        let manifest = try getBuildIdentityManifest(path: restoreDir.appending(path: "iPhone-BuildManifest.plist"))
        let originals = try Self.originalTrustCacheComponents.filter { manifest[$0] != nil }.map { component in
            let path = try getComponentPath(component: component, buildManifest: manifest)
            return try TrustCache(payload: IM4P(contentsOf: restoreDir.appending(path: path)).payload())
        }
        let container = try IM4P(contentsOf: trustCache)
        let generated = try TrustCache(payload: container.payload())
        var cache = generated.withConstraintCategories(from: originals, inherited: resignedCDHashes)
        if trustedDarwinOS {
            let before = cache.entries.count
            cache = cache.allowingBothRestrictedExecutionPhases()
            print("  [+] Restricted Execution Mode: all \(cache.entries.count) entries allowed in both phases (\(before - cache.entries.count) duplicates dropped)")
        }
        try IM4P(fourcc: container.fourcc, description: container.description, payload: cache.payload)
            .data.write(to: trustCache)
        let categorized = cache.entries.filter { $0.constraintCategory != 0 }.count
        print("  [+] Constraint categories for \(categorized) of \(cache.entries.count) trust cache entries")
        for entry in cache.entries where resignedCDHashes[entry.cdHash] != nil {
            let hex = entry.cdHash.map { String(format: "%02x", $0) }.joined()
            print("  [+] Re-signed cdhash \(hex) (hash type \(entry.hashType)): category \(entry.constraintCategory)")
        }
    }
}
