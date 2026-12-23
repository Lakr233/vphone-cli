// CryptexRootlessMergeTests.swift — Tests for rootless `minimal` preset merge helpers.
//
// Covers:
// - BSD `mtree -c` ownership/mode reconstruction (`rewriteMtreeOwnership`), including
//   vis-escaped filenames, line continuations, nested directories, symlinks, non-root
//   owners (501:501, 25:25, 0:80), setuid/setgid/sticky/zero modes, and `/usr/sbin/mtree`
//   parser validation.
// - Unprivileged blank RAW APFS disk image creation, RW attach/write/detach,
//   case-sensitive formatting of both GPT and partitionless images,
//   `diskutil info -plist` parsing, shrink, and ledger recording for `copyImageContents`,
//   `chownRecursively`, and `setMode`.

import Darwin
@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit

@Suite("Cryptex rootless merge & mtree reconstruction")
struct CryptexRootlessMergeTests {
    // MARK: - Mtree helpers

    @Test func `vis escape decoding handles spaces, hashes, backslashes, tabs and UTF-8`() {
        #expect(CryptexFilesystemPatcher.decodeMtreeVis("plain.txt") == "plain.txt")
        #expect(CryptexFilesystemPatcher.decodeMtreeVis(#"sub\040dir"#) == "sub dir")
        #expect(CryptexFilesystemPatcher.decodeMtreeVis(#"\043leadinghash"#) == "#leadinghash")
        #expect(CryptexFilesystemPatcher.decodeMtreeVis(#"a\134b.txt"#) == #"a\b.txt"#)
        #expect(CryptexFilesystemPatcher.decodeMtreeVis(#"a\011b.txt"#) == "a\tb.txt")
        #expect(CryptexFilesystemPatcher.decodeMtreeVis(#"caf\303\251.txt"#) == "café.txt")
        #expect(CryptexFilesystemPatcher.decodeMtreeVis(#"cafe\314\201.txt"#) == "cafe\u{0301}.txt")
        #expect(CryptexFilesystemPatcher.decodeMtreeVis(#"hello\sworld\\end"#) == #"hello world\end"#)
    }

    @Test func `mtree mode formatting matches BSD mtree -c`() {
        #expect(CryptexFilesystemPatcher.formatMtreeMode(0) == "0")
        #expect(CryptexFilesystemPatcher.formatMtreeMode(0o644) == "0644")
        #expect(CryptexFilesystemPatcher.formatMtreeMode(0o755) == "0755")
        #expect(CryptexFilesystemPatcher.formatMtreeMode(0o070) == "0070")
        #expect(CryptexFilesystemPatcher.formatMtreeMode(0o4755) == "04755")
        #expect(CryptexFilesystemPatcher.formatMtreeMode(0o2755) == "02755")
        #expect(CryptexFilesystemPatcher.formatMtreeMode(0o1777) == "01777")
    }

    @Test func `rewriteMtreeOwnership reconstructs true uid, gid and mode across real mtree -c output`() throws {
        let scratch = try makeScratch()
        defer {
            // Restore readable mode on `.file` so cleanup succeeds even if anything inspects it.
            _ = chmod(scratch.appendingPathComponent("tree/.file").path, 0o600)
            try? FileManager.default.removeItem(at: scratch)
        }

        let tree = scratch.appendingPathComponent("tree", isDirectory: true)
        let subDir = tree.appendingPathComponent("sub dir", isDirectory: true)
        let nestedDir = subDir.appendingPathComponent("nested", isDirectory: true)
        let hashDir = tree.appendingPathComponent("a#b", isDirectory: true)
        let emptyDir = tree.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hashDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)

        let dotFile = tree.appendingPathComponent(".file")
        let normalFile = tree.appendingPathComponent("normal.txt")
        let spacedFile = subDir.appendingPathComponent("file with spaces.txt")
        let setuidFile = subDir.appendingPathComponent("suid_tool")
        let wirelessFile = nestedDir.appendingPathComponent("café.txt")
        let hashFile = hashDir.appendingPathComponent("#leadinghash")
        let linkNormal = subDir.appendingPathComponent("link to normal")
        let linkNested = nestedDir.appendingPathComponent("rel link")

        FileManager.default.createFile(atPath: dotFile.path, contents: Data())
        try Data("hello\n".utf8).write(to: normalFile)
        try Data("space\n".utf8).write(to: spacedFile)
        try Data("suid\n".utf8).write(to: setuidFile)
        try Data("utf8\n".utf8).write(to: wirelessFile)
        try Data("hash\n".utf8).write(to: hashFile)
        try FileManager.default.createSymbolicLink(atPath: linkNormal.path, withDestinationPath: "../normal.txt")
        try FileManager.default.createSymbolicLink(atPath: linkNested.path, withDestinationPath: "../file with spaces.txt")

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dotFile.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: normalFile.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: spacedFile.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: setuidFile.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: wirelessFile.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: hashFile.path)

        func inode(of url: URL) throws -> UInt64 {
            var st = stat()
            guard lstat(url.path, &st) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
            }
            return UInt64(st.st_ino)
        }

        // Simulate true guest on-disk APFS inodes (including non-root owners and setuid/sticky bits).
        let trueInodes: [UInt64: VPhoneAPFSInodeAttributes] = try [
            inode(of: tree): .init(uid: 0, gid: 0, mode: S_IFDIR | 0o755),
            inode(of: dotFile): .init(uid: 0, gid: 80, mode: S_IFREG | 0o000),
            inode(of: normalFile): .init(uid: 0, gid: 0, mode: S_IFREG | 0o644),
            inode(of: subDir): .init(uid: 0, gid: 0, mode: S_IFDIR | 0o755),
            inode(of: spacedFile): .init(uid: 501, gid: 501, mode: S_IFREG | 0o644),
            inode(of: setuidFile): .init(uid: 0, gid: 0, mode: S_IFREG | 0o4755),
            inode(of: nestedDir): .init(uid: 25, gid: 25, mode: S_IFDIR | 0o1777),
            inode(of: wirelessFile): .init(uid: 25, gid: 25, mode: S_IFREG | 0o640),
            inode(of: hashDir): .init(uid: 0, gid: 0, mode: S_IFDIR | 0o755),
            inode(of: hashFile): .init(uid: 0, gid: 80, mode: S_IFREG | 0o644),
            inode(of: emptyDir): .init(uid: 0, gid: 0, mode: S_IFDIR | 0o755),
            inode(of: linkNormal): .init(uid: 0, gid: 0, mode: S_IFLNK | 0o755),
            inode(of: linkNested): .init(uid: 501, gid: 501, mode: S_IFLNK | 0o755),
        ]

        let patcher = makePatcher(scratch)
        let rawMtreeURL = scratch.appendingPathComponent("raw.mtree")
        FileManager.default.createFile(atPath: rawMtreeURL.path, contents: nil)
        _ = try patcher.runProcess("/usr/sbin/mtree", ["-c", "-p", tree.path], output: rawMtreeURL)
        let rawText = try String(contentsOf: rawMtreeURL, encoding: .utf8)

        let rewritten = CryptexFilesystemPatcher.rewriteMtreeOwnership(
            mtreeText: rawText,
            mountPath: tree.path,
            trueInodes: trueInodes,
        )
        let rewrittenURL = scratch.appendingPathComponent("rewritten.mtree")
        try rewritten.write(to: rewrittenURL, atomically: true, encoding: .utf8)

        let lines = rewritten.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let setLines = lines.filter { $0.hasPrefix("/set ") }
        #expect(!setLines.isEmpty)
        for setLine in setLines {
            #expect(setLine.contains("uid=0"))
            #expect(setLine.contains("gid=0"))
            #expect(!setLine.contains("uid=\(getuid())") || getuid() == 0)
        }

        func line(startingWith token: String) -> String? {
            lines.first { line in
                let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
                return trimmed.hasPrefix(token + " ") || trimmed == token
            }
        }

        let dotEntry = try #require(line(startingWith: ".file"))
        #expect(dotEntry.contains("gid=80"))
        #expect(dotEntry.contains("mode=0"))
        #expect(!dotEntry.contains("uid="))

        let spacedEntry = try #require(line(startingWith: #"file\040with\040spaces.txt"#))
        #expect(spacedEntry.contains("uid=501"))
        #expect(spacedEntry.contains("gid=501"))
        #expect(spacedEntry.contains("mode=0644"))

        let suidEntry = try #require(line(startingWith: "suid_tool"))
        #expect(suidEntry.contains("mode=04755"))
        #expect(!suidEntry.contains("uid="))
        #expect(!suidEntry.contains("gid="))

        let nestedEntry = try #require(line(startingWith: "nested"))
        #expect(nestedEntry.contains("type=dir"))
        #expect(nestedEntry.contains("uid=25"))
        #expect(nestedEntry.contains("gid=25"))
        #expect(nestedEntry.contains("mode=01777"))

        let wirelessEntry = try #require(
            line(startingWith: #"cafe\314\201.txt"#) ?? line(startingWith: #"caf\303\251.txt"#)
        )
        #expect(wirelessEntry.contains("uid=25"))
        #expect(wirelessEntry.contains("gid=25"))

        let hashEntry = try #require(line(startingWith: #"\043leadinghash"#))
        #expect(hashEntry.contains("gid=80"))
        #expect(!hashEntry.contains("uid="))

        let linkNestedEntry = try #require(line(startingWith: #"rel\040link"#))
        #expect(linkNestedEntry.contains("type=link"))
        #expect(linkNestedEntry.contains("uid=501"))
        #expect(linkNestedEntry.contains("gid=501"))

        // Verify parseRootTime still extracts the root timestamp cleanly.
        let rootTime = try patcher.parseRootTime(mtree: rewrittenURL)
        #expect(rootTime.hasSuffix("000000000"))
        #expect(rootTime.count >= 19)

        // Validate the rewritten specification with `/usr/sbin/mtree -f`:
        // Exit code 0 (match) or 2 (attribute mismatch, expected since the local host
        // tree is owned by the current user, not 0/25/501) proves zero syntax errors.
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/sbin/mtree")
        verify.arguments = ["-f", rewrittenURL.path, "-p", tree.path]
        let stderrPipe = Pipe()
        verify.standardOutput = Pipe()
        verify.standardError = stderrPipe
        try verify.run()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        verify.waitUntilExit()
        let stderrText = String(decoding: stderrData, as: UTF8.self)
        #expect(verify.terminationStatus == 0 || verify.terminationStatus == 2)
        #expect(stderrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    // MARK: - diskutil info & blank image sizing

    @Test func `volumeInfo parses VolumeName and TotalSize with leading diskutil chatter`() throws {
        let plist = """
        Warning: noisy line from diskutil
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>VolumeName</key>
            <string>LuckG23G71.D47OS</string>
            <key>TotalSize</key>
            <integer>9300000000</integer>
        </dict>
        </plist>
        """
        let info = try CryptexFilesystemPatcher.volumeInfo(fromDiskutilInfoPlist: plist)
        #expect(info.volumeName == "LuckG23G71.D47OS")
        #expect(info.totalSize == 9_300_000_000)
    }

    @Test func `volumeInfo falls back to System when VolumeName is missing or empty`() throws {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>VolumeName</key>
            <string>   </string>
            <key>Size</key>
            <integer>4294967296</integer>
        </dict>
        </plist>
        """
        let info = try CryptexFilesystemPatcher.volumeInfo(fromDiskutilInfoPlist: plist)
        #expect(info.volumeName == "System")
        #expect(info.totalSize == 4_294_967_296)
    }

    @Test func `blankImageSize adds mergeHeadroom and aligns up to 4 KiB`() {
        let size = CryptexFilesystemPatcher.blankImageSize(volumeTotalSize: 5_000_000_001, sourceFileSize: 4_000_000_000)
        #expect(size >= 5_000_000_001 + CryptexFilesystemPatcher.mergeHeadroom)
        #expect(size % 4096 == 0)

        let fromFile = CryptexFilesystemPatcher.blankImageSize(volumeTotalSize: 0, sourceFileSize: 8_000_000_000)
        #expect(fromFile == 8_000_000_000 + CryptexFilesystemPatcher.mergeHeadroom)
    }

    // MARK: - Unprivileged blank APFS image + ledger helpers

    @Test func `blank RAW APFS image creates, mounts RW without root, records ledger, detaches and shrinks`() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }

        let patcher = makePatcher(scratch)
        let imageURL = scratch.appendingPathComponent("blank.dmg")
        let initialSize: Int64 = 64 << 20

        try patcher.createBlankAPFSImage(at: imageURL, size: initialSize, volumeName: "VPhoneTestOS")
        #expect(FileManager.default.fileExists(atPath: imageURL.path))

        let ledger = VPhoneAPFSOwnershipLedger(defaultOwner: (0, 0))
        let hostTempFile = scratch.appendingPathComponent("host-temp.bin")
        try Data("host".utf8).write(to: hostTempFile)
        var hostStat = stat()
        #expect(stat(hostTempFile.path, &hostStat) == 0)

        do {
            let (device, mount) = try patcher.attachImage(path: imageURL, readonly: false, forceRW: false)
            defer {
                patcher.targetOwnershipLedger = nil
                patcher.targetMountDevice = nil
                try? patcher.detachImage(deviceNode: device)
            }

            let info = try patcher.queryVolumeInfo(deviceNode: device)
            #expect(info.volumeName == "VPhoneTestOS")
            #expect(info.totalSize > 0)

            var mountStat = stat()
            #expect(stat(mount, &mountStat) == 0)
            patcher.targetOwnershipLedger = ledger
            patcher.targetMountDevice = mountStat.st_dev

            // Writing and updating mode/owner inside the mounted volume succeeds
            // without root and records into the ledger; host temp files on another
            // device must not pollute the guest ledger.
            let guestDir = URL(fileURLWithPath: mount).appendingPathComponent("TestBundle", isDirectory: true)
            try FileManager.default.createDirectory(at: guestDir, withIntermediateDirectories: true)
            let guestFile = guestDir.appendingPathComponent("Binary")
            try Data("macho".utf8).write(to: guestFile)

            try patcher.chownRecursively(uid: 0, gid: 80, at: guestDir)
            try patcher.setMode(0o755, at: guestFile)
            try patcher.setMode(0o600, at: hostTempFile)

            var guestFileStat = stat()
            #expect(stat(guestFile.path, &guestFileStat) == 0)
            let recorded = ledger.pendingAttributes(forInode: UInt64(guestFileStat.st_ino))
            #expect(recorded?.uid == 0)
            #expect(recorded?.gid == 80)
            #expect(recorded?.permissionBits == 0o755)
            #expect(ledger.pendingAttributes(forInode: UInt64(hostStat.st_ino)) == nil)
        }

        #expect(patcher.attachedDevices.isEmpty)
        try patcher.shrinkImage(dmg: imageURL)
        let shrunkSize = (try FileManager.default.attributesOfItem(atPath: imageURL.path)[.size] as? NSNumber)?.int64Value ?? initialSize
        #expect(shrunkSize < initialSize)
    }

    /// The restore image used to be a second RAW copy of the merged one, which
    /// `fw patch` had no other use for.
    @Test(arguments: [true, false])
    func `the merged image moves to its place with the bytes a RAW copy has`(partitioned: Bool) throws {
        let scratch = try makeScratch()
        let patcher = makePatcher(scratch)
        defer {
            for device in Array(patcher.attachedDevices) {
                try? patcher.detachImage(deviceNode: device)
            }
            try? FileManager.default.removeItem(at: scratch)
        }

        let merged = try patcher.createTmpDir().appendingPathComponent("disk.dmg")
        try patcher.createBlankAPFSImage(at: merged, size: 64 << 20, volumeName: "System", partitioned: partitioned)
        let (device, mount) = try patcher.attachImage(path: merged, readonly: false, forceRW: false)
        let payload = Data((0 ..< 4 << 20).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
        try payload.write(to: URL(fileURLWithPath: mount).appendingPathComponent("payload"))
        try patcher.detachImage(deviceNode: device)
        try patcher.shrinkImage(dmg: merged)
        let copy = scratch.appendingPathComponent("copy.dmg")
        try patcher.convertToUDRWImage(input: merged, output: copy)
        var before = stat()
        #expect(stat(merged.path, &before) == 0)

        // An earlier run that failed can leave an image behind.
        let final = scratch.appendingPathComponent("new-filesystem.dmg")
        try Data("stale".utf8).write(to: final)
        try patcher.moveMergedImage(from: merged, to: final)

        var after = stat()
        #expect(stat(final.path, &after) == 0)
        #expect(after.st_ino == before.st_ino)
        #expect(!FileManager.default.fileExists(atPath: merged.path))
        #expect(FileManager.default.contentsEqual(atPath: final.path, andPath: copy.path))

        let (movedDevice, movedMount) = try patcher.attachImage(path: final, readonly: true)
        #expect(try Data(contentsOf: URL(fileURLWithPath: movedMount).appendingPathComponent("payload")) == payload)
        try patcher.detachImage(deviceNode: movedDevice)
        #expect(throws: (any Error).self) { try patcher.moveMergedImage(from: merged, to: final) }
    }

    @Test func `copyImageContents preserves source ledger owners, setuid bits and mode-0 .file`() throws {
        let scratch = try makeScratch()
        defer {
            _ = chmod(scratch.appendingPathComponent("src/.file").path, 0o600)
            _ = chmod(scratch.appendingPathComponent("dst/.file").path, 0o600)
            try? FileManager.default.removeItem(at: scratch)
        }

        let src = scratch.appendingPathComponent("src", isDirectory: true)
        let dst = scratch.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)

        let srcDotFile = src.appendingPathComponent(".file")
        let srcTool = src.appendingPathComponent("tool")
        let srcLink = src.appendingPathComponent("alias")
        FileManager.default.createFile(atPath: srcDotFile.path, contents: Data())
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: srcDotFile.path)
        try Data("payload".utf8).write(to: srcTool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: srcTool.path)
        try FileManager.default.createSymbolicLink(atPath: srcLink.path, withDestinationPath: "tool")

        func inode(of url: URL) throws -> UInt64 {
            var st = stat()
            guard lstat(url.path, &st) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
            }
            return UInt64(st.st_ino)
        }

        let sourceLedger = VPhoneAPFSOwnershipLedger(originalInodes: try [
            inode(of: src): .init(uid: 0, gid: 0, mode: S_IFDIR | 0o755),
            inode(of: srcDotFile): .init(uid: 0, gid: 80, mode: S_IFREG | 0o000),
            inode(of: srcTool): .init(uid: 0, gid: 0, mode: S_IFREG | 0o4755),
            inode(of: srcLink): .init(uid: 501, gid: 501, mode: S_IFLNK | 0o755),
        ])
        let targetLedger = VPhoneAPFSOwnershipLedger(defaultOwner: (0, 0))

        try makePatcher(scratch).copyImageContents(
            source: src,
            destination: dst,
            sourceLedger: sourceLedger,
            targetLedger: targetLedger,
            clearSetID: false,
        )

        let dstRootAttrs = try #require(targetLedger.pendingAttributes(forInode: inode(of: dst)))
        #expect(dstRootAttrs.uid == 0)
        #expect(dstRootAttrs.gid == 0)
        #expect(dstRootAttrs.permissionBits == 0o755)

        let dstDotAttrs = try #require(targetLedger.pendingAttributes(forInode: inode(of: dst.appendingPathComponent(".file"))))
        #expect(dstDotAttrs.uid == 0)
        #expect(dstDotAttrs.gid == 80)
        #expect(dstDotAttrs.permissionBits == 0o000)

        let dstToolAttrs = try #require(targetLedger.pendingAttributes(forInode: inode(of: dst.appendingPathComponent("tool"))))
        #expect(dstToolAttrs.uid == 0)
        #expect(dstToolAttrs.gid == 0)
        #expect(dstToolAttrs.permissionBits == 0o4755)

        let dstLinkAttrs = try #require(targetLedger.pendingAttributes(forInode: inode(of: dst.appendingPathComponent("alias"))))
        #expect(dstLinkAttrs.uid == 501)
        #expect(dstLinkAttrs.gid == 501)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: dst.appendingPathComponent("alias").path) == "tool")
    }

    @Test func `partitionless APFS image applies ledger, passes fsck_apfs, and produces root-owned mtree`() throws {
        let scratch = try makeScratch()
        let patcher = makePatcher(scratch)
        defer {
            for device in Array(patcher.attachedDevices) {
                try? patcher.detachImage(deviceNode: device)
            }
            try? FileManager.default.removeItem(at: scratch)
        }

        let imageURL = scratch.appendingPathComponent("partitionless.raw")
        try patcher.createBlankAPFSImage(
            at: imageURL,
            size: 64 * 1024 * 1024,
            volumeName: "RootlessOS",
            partitioned: false,
        )

        let ledger = VPhoneAPFSOwnershipLedger(defaultOwner: (0, 0))
        do {
            let (device, mount) = try patcher.attachImage(path: imageURL, readonly: false, forceRW: false)
            defer { try? patcher.detachImage(deviceNode: device) }

            let details = try patcher.queryVolumeDetails(deviceNode: device)
            #expect(details.partitioned == false)
            #expect(details.volumeName == "RootlessOS")

            let root = try VPhoneConfinedDirectory.pin(absolutePath: mount, ownershipLedger: ledger)
            try root.setPermissions(mode: 0o755, owner: (0, 0))
            _ = try root.directory("usr/libexec", create: true, mode: 0o755)
            try root.writeFile("usr/libexec/vphoned", contents: Data("daemon".utf8), mode: 0o755, owner: (0, 0))
            try root.writeFile("usr/libexec/suidtool", contents: Data("suid".utf8), mode: 0o4755, owner: (0, 0))
            _ = try root.directory("private/var/mobile", create: true, mode: 0o755)
            try root.setOwner("private/var/mobile", uid: 501, gid: 501)
            try root.writeFile("private/var/mobile/pref.plist", contents: Data("plist".utf8), mode: 0o640, owner: (501, 501))
            try patcher.removeHostEventLog(mount: mount)
        }

        try patcher.shrinkImage(dmg: imageURL)
        let modified = try VPhoneAPFSInodeTable.applyLedger(ledger, imageAt: imageURL, volume: .first)
        #expect(modified >= 5)

        let volumeDevice = try patcher.attachImageWithoutMounting(path: imageURL)
        defer { try? patcher.detachImage(deviceNode: volumeDevice) }
        _ = try patcher.runProcess("/sbin/fsck_apfs", ["-n", volumeDevice])
        try patcher.detachImage(deviceNode: volumeDevice)

        let mtreeURL = try patcher.createMtree(filesystem: imageURL)
        let mtreeText = try String(contentsOf: mtreeURL, encoding: .utf8)
        #expect(mtreeText.contains("uid=0 gid=0"))
        #expect(mtreeText.contains("uid=501 gid=501"))
        #expect(mtreeText.contains("mode=04755"))
    }

    // MARK: - Case-sensitive blank images

    @Test func `the format target is the GPT image's Apple_APFS partition or the partitionless whole disk`() throws {
        // `diskutil image attach -noMount` of a GPT image from
        // `diskutil image create blank -fs APFS`.
        let gpt = """
        /dev/disk14  \tGUID_partition_scheme
        /dev/disk14s1\tApple_APFS
        /dev/disk15  \tApple_APFS_Container
        /dev/disk15s1\tApple_APFS_Volume
        """
        let fromGPT = try #require(CryptexFilesystemPatcher.blankImageFormatTarget(attachOutput: gpt, partitioned: true))
        #expect(fromGPT.device == "/dev/disk14s1")
        #expect(fromGPT.wholeDisk == "/dev/disk14")

        let whole = "/dev/disk16\n"
        let fromWhole = try #require(CryptexFilesystemPatcher.blankImageFormatTarget(attachOutput: whole, partitioned: false))
        #expect(fromWhole.device == "/dev/disk16")
        #expect(fromWhole.wholeDisk == "/dev/disk16")

        #expect(CryptexFilesystemPatcher.blankImageFormatTarget(attachOutput: whole, partitioned: true) == nil)
        #expect(CryptexFilesystemPatcher.blankImageFormatTarget(attachOutput: "", partitioned: false) == nil)
    }

    @Test(arguments: [true, false])
    func `a blank merge image is case-sensitive like an iOS system volume`(partitioned: Bool) throws {
        let scratch = try makeScratch()
        let patcher = makePatcher(scratch)
        defer {
            for device in Array(patcher.attachedDevices) {
                try? patcher.detachImage(deviceNode: device)
            }
            try? FileManager.default.removeItem(at: scratch)
        }

        let imageURL = scratch.appendingPathComponent(partitioned ? "gpt.raw" : "whole.raw")
        try patcher.createBlankAPFSImage(at: imageURL, size: 64 << 20, volumeName: "System", partitioned: partitioned)

        let (device, mount) = try patcher.attachImage(path: imageURL, readonly: false, forceRW: false)
        let details = try patcher.queryVolumeDetails(deviceNode: device)
        #expect(details.partitioned == partitioned)
        #expect(details.volumeName == "System")
        let root = URL(fileURLWithPath: mount)
        try Data("upper".utf8).write(to: root.appendingPathComponent("Name"))
        try Data("lower".utf8).write(to: root.appendingPathComponent("name"))
        let names = try FileManager.default.contentsOfDirectory(atPath: mount).filter { $0.lowercased() == "name" }
        #expect(names.sorted() == ["Name", "name"])
        try patcher.detachImage(deviceNode: device)
    }
}
