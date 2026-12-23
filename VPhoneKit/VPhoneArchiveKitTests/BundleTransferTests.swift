import Darwin
import Foundation
import Synchronization
import Testing
@testable import VPhoneArchiveKit
import VPhoneCoreKit

/// `vm export` / `vm import`, moved here with the implementation when they came
/// off the two-stage `tar` pipe. The format contract they pin — gnutar, one
/// top-level directory, `.tzst` at zstd 3, `.txz` at xz 9, the extension chosen
/// from the preset — is the reason these tests came along unchanged: archives
/// in those shapes are already on people's disks.
///
/// `.serialized` for the same reason as `RoundTripTests`: libarchive leaves
/// `tar.XXXXXXXX` temp files in the process's working directory when several
/// extractions run at once.
@Suite("VM bundle export and import", .serialized)
struct BundleTransferTests {
    // MARK: - Fixtures

    private func makeRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A resources folder with stand-ins for the bundle's OpenAVB and OpenSEP,
    /// which `create` copies into a new machine. Any image with OpenAVB's
    /// console prefix is OpenAVB, and any without Apple's SEP version string
    /// is OpenSEP.
    private func makeROMResources() throws -> VPhoneResources {
        let base = try makeRoot()
        let fm = FileManager.default
        try fm.createDirectory(at: base.appendingPathComponent("OpenAVB"), withIntermediateDirectories: true)
        try fm.createDirectory(at: base.appendingPathComponent("OpenSEP"), withIntermediateDirectories: true)
        try Data("OpenBootROM: stand-in\n".utf8).write(to: base.appendingPathComponent("OpenAVB/OpenAVB.bin"))
        try Data("OpenSEP stand-in\n".utf8).write(to: base.appendingPathComponent("OpenSEP/OpenSEP.bin"))
        return VPhoneResources(base: base)
    }

    @discardableResult
    private func makeBundle(
        _ name: String,
        cpuCount: UInt = 2,
        in library: VPhoneLibrary,
    ) throws -> VPhoneBundle {
        let resources = try makeROMResources()
        defer { try? FileManager.default.removeItem(at: resources.base) }
        return try VPhoneBundleOperations.create(
            .init(
                name: name,
                cpuCount: cpuCount,
                memoryMB: 2048,
                diskSizeGB: 1,
            ),
            in: library,
            resources: resources,
        )
    }

    private func systemTar(_ args: [String]) throws -> VPhoneProcessResult {
        try VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/bin/tar"), args)
    }

    // MARK: - Round trip

    @Test func sparseImportPeak() throws {
        // A second data extent after a long gap must not have to extend a
        // partially written file. Check during extraction, before hole punching.
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        for dir in [source, target] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let size: Int64 = 32 << 20
        let marker = Data(repeating: 0xA5, count: 1 << 20)
        let disk = source.appendingPathComponent("Disk.img")
        try marker.write(to: disk)
        let file = try FileHandle(forWritingTo: disk)
        try file.seek(toOffset: UInt64(size) - UInt64(marker.count))
        try file.write(contentsOf: marker)
        try file.close()

        let archive = root.appendingPathComponent("disk.tar")
        try VPhoneArchiveWriter.create(archive: archive, from: source)
        var options = VPhoneArchiveExtractOptions.intoHostDirectory
        options.sparseFiles = true
        let restored = target.appendingPathComponent("Disk.img")
        var firstSize: Int64?
        var peak: Int64 = 0
        try VPhoneArchiveExtractor.extract(archive, into: target, options: options, bytesRead: { _ in
            var info = stat()
            guard lstat(restored.path, &info) == 0, info.st_blocks > 0 else { return }
            if firstSize == nil { firstSize = info.st_size }
            peak = max(peak, info.st_blocks * 512)
        })
        #expect(firstSize == size)
        #expect(peak < size / 2)
        #expect(FileManager.default.contentsEqual(atPath: disk.path, andPath: restored.path))
    }

    @Test(arguments: [VPhoneBundleTransfer.ExportCompression.fast, .max], [false, true])
    func `export and import keep a sparse VM disk sparse`(
        compression: VPhoneBundleTransfer.ExportCompression, endsWithData: Bool,
    ) throws {
        try checkSparseTransfer(size: 16 << 20, compression: compression, endsWithData: endsWithData)
    }

    // Set TEST_RUNNER_VPHONE_LARGE_SPARSE_TRANSFER=1 for the full-size round trip.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VPHONE_LARGE_SPARSE_TRANSFER"] == "1"))
    func `a 64 GiB disk with a trailing hole stays sparse after import`() throws {
        try checkSparseTransfer(size: 64 << 30, compression: .fast, endsWithData: false)
    }

    // Opt in with TEST_RUNNER_VPHONE_SPARSE_DISK_FIXTURE pointing to a stopped
    // VM's sparse Disk.img on the test volume. Only the APFS clone is modified.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VPHONE_SPARSE_DISK_FIXTURE"] != nil))
    func `a real VM disk round trips byte for byte without filling its holes`() throws {
        let source = try #require(ProcessInfo.processInfo.environment["VPHONE_SPARSE_DISK_FIXTURE"])
        var original = stat()
        try #require(lstat(source, &original) == 0)
        try #require((original.st_mode & S_IFMT) == S_IFREG)
        try #require(original.st_size > original.st_blocks * 512)

        // Stop a regressed export or import before it starves host swap headroom.
        let temporary = FileManager.default.temporaryDirectory
        let reserve = 16 << 30
        let space = try temporary.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        try #require(Int64(space.volumeAvailableCapacity ?? 0) > original.st_blocks * 512 + Int64(reserve))
        var nextCheck = ContinuousClock.now
        func lowSpace() -> Bool {
            guard ContinuousClock.now >= nextCheck else { return false }
            nextCheck = .now + .seconds(1)
            let capacity = try? temporary.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            return (capacity?.volumeAvailableCapacity ?? 0) < reserve
        }
        let (before, after) = try roundTripSparseDisk(
            size: original.st_size, compression: .fast, isCancelled: lowSpace,
        ) { disk in
            let clone = disk.deletingLastPathComponent().appendingPathComponent("fixture.img")
            try #require(clonefile(source, clone.path, UInt32(CLONE_NOFOLLOW)) == 0)
            try #require(rename(clone.path, disk.path) == 0)
        }
        let sourceHoles = before.st_size - before.st_blocks * 512
        let restoredHoles = after.st_size - after.st_blocks * 512
        #expect(restoredHoles >= sourceHoles / 2)
    }

    @Test(arguments: [VPhoneBundleTransfer.ExportCompression.fast, .max], [16, 32, 48, 64])
    func `import preserves short holes between data blocks`(
        compression: VPhoneBundleTransfer.ExportCompression, holeKiB: Int,
    ) throws {
        // Tar headers can shift the decompressed buffers relative to the disk.
        // Put data on both sides of every page-aligned hole.
        let page = 16_384
        let holeLength = holeKiB * 1024
        let spacing = page + holeLength
        let count = 256
        let size = spacing * count + page
        let (before, after) = try roundTripSparseDisk(size: Int64(size), compression: compression) { disk in
            try Data(repeating: 0xA5, count: size).write(to: disk)
            let file = try FileHandle(forWritingTo: disk)
            for index in 0 ..< count {
                try punchHole(in: file, at: Int64(index * spacing + page), length: Int64(holeLength))
            }
            try file.close()
        }
        // Allow filesystem allocation granularity to vary. A buffer-relative
        // scan can lose nearly every 16 or 32 KiB hole in this layout.
        let sourceHoles = before.st_size - before.st_blocks * 512
        let restoredHoles = after.st_size - after.st_blocks * 512
        try #require(sourceHoles > 0)
        #expect(restoredHoles >= sourceHoles / 2)
    }

    private func punchHole(in file: FileHandle, at offset: Int64, length: Int64) throws {
        var hole = fpunchhole_t()
        hole.fp_offset = off_t(offset)
        hole.fp_length = off_t(length)
        try #require(fcntl(file.fileDescriptor, F_PUNCHHOLE, &hole) == 0)
    }

    private func checkSparseTransfer(
        size: Int64, compression: VPhoneBundleTransfer.ExportCompression, endsWithData: Bool,
    ) throws {
        let (before, after) = try roundTripSparseDisk(size: size, compression: compression) { disk in
            let marker = Data(repeating: 0xA5, count: 4096)
            try marker.write(to: disk)
            let file = try FileHandle(forWritingTo: disk)
            let halfSize = size / 2
            try file.seek(toOffset: UInt64(halfSize))
            try file.write(contentsOf: marker)
            try file.truncate(atOffset: UInt64(size))
            if endsWithData {
                try file.seek(toOffset: UInt64(size) - UInt64(marker.count))
                try file.write(contentsOf: marker)
            }
            // Extending a file can allocate zero-filled blocks on this host.
            // Punch aligned holes explicitly so the input is sparse.
            let tailReservation: Int64 = endsWithData ? 16_384 : 0
            try punchHole(in: file, at: 16_384, length: halfSize - 16_384)
            try punchHole(in: file, at: halfSize + 16_384, length: halfSize - 16_384 - tailReservation)
            try file.close()
        }
        try #require(before.st_blocks * 512 < size / 4)
        #expect(after.st_blocks * 512 < size / 4)
    }

    private func roundTripSparseDisk(
        size: Int64, compression: VPhoneBundleTransfer.ExportCompression,
        isCancelled: (() -> Bool)? = nil, prepare: (URL) throws -> Void,
    ) throws -> (stat, stat) {
        let root = try makeRoot()
        let importedRoot = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: importedRoot)
        }
        let library = VPhoneLibrary(root: root)
        let bundle = try makeBundle("sparse", in: library)
        let disk = bundle.url.appendingPathComponent("Disk.img")
        try prepare(disk)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: disk.path,
        )
        var before = stat()
        try #require(lstat(disk.path, &before) == 0)
        try #require(before.st_size == size)
        try #require(before.st_blocks * 512 < size)

        let archive = root.appendingPathComponent("sparse.\(compression.fileExtension)")
        try VPhoneBundleTransfer.export(
            bundleNamed: "sparse", to: archive, includeIPSW: false, compression: compression, in: library,
            isCancelled: isCancelled,
        )
        let imported = try VPhoneBundleTransfer.importArchive(
            from: archive, name: "copy", in: VPhoneLibrary(root: importedRoot),
            isCancelled: isCancelled,
        )
        let restored = imported.url.appendingPathComponent("Disk.img")
        var after = stat()
        try #require(lstat(restored.path, &after) == 0)
        #expect(after.st_size == before.st_size)
        #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
        #expect(after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
        print("Sparse transfer \(compression), logical=\(before.st_size), source=\(before.st_blocks * 512), restored=\(after.st_blocks * 512) bytes")
        let comparison = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/cmp"), ["-s", disk.path, restored.path],
        )
        #expect(comparison.succeeded)
        return (before, after)
    }

    @Test func `export then import round trips`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        try makeBundle("orig", cpuCount: 8, in: lib)

        let archive = root.appendingPathComponent("orig.tgz")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib)
        #expect(FileManager.default.fileExists(atPath: archive.path))

        // Import into a fresh library, renaming.
        let root2 = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root2) }
        let lib2 = VPhoneLibrary(root: root2)
        let imported = try VPhoneBundleTransfer.importArchive(from: archive, name: "copy", in: lib2)
        #expect(imported.name == "copy")
        #expect(imported.manifest.cpuCount == 8)
        #expect(imported.manifest.memorySize == 2048 * 1024 * 1024)
        #expect(try lib2.bundle(named: "copy").manifest.cpuCount == 8)
    }

    @Test func `import rejects existing name`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        try makeBundle("orig", in: lib)
        let archive = root.appendingPathComponent("orig.tgz")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib)
        // Importing back under the same existing name must fail.
        #expect(throws: VPhoneLibraryError.alreadyExists(name: "orig")) {
            _ = try VPhoneBundleTransfer.importArchive(from: archive, name: nil, in: lib)
        }
    }

    @Test func `import with rename does not clobber archived name collision`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        // Existing "orig" (cpu 16) that must NOT be touched by the import.
        try makeBundle("orig", cpuCount: 16, in: lib)

        // Archive of a DIFFERENT "orig" (cpu 4) from a separate library.
        let root2 = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root2) }
        let lib2 = VPhoneLibrary(root: root2)
        try makeBundle("orig", cpuCount: 4, in: lib2)
        let archive = root2.appendingPathComponent("orig.tgz")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib2)

        let imported = try VPhoneBundleTransfer.importArchive(from: archive, name: "renamed", in: lib)
        #expect(imported.name == "renamed")
        #expect(imported.manifest.cpuCount == 4)
        #expect(try lib.bundle(named: "orig").manifest.cpuCount == 16) // untouched
    }

    // MARK: - Exclusions

    @Test func `export excludes restore dir by default`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        let b = try makeBundle("orig", in: lib)
        let restoreDir = b.url.appendingPathComponent("iPhone_Restore")
        try FileManager.default.createDirectory(at: restoreDir, withIntermediateDirectories: true)
        try Data([0]).write(to: restoreDir.appendingPathComponent("marker"))

        let archive = root.appendingPathComponent("orig.tgz")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib)
        let members = try VPhoneArchiveReader.entries(of: archive).map(\.path)
        #expect(!members.contains { $0.contains("iPhone_Restore") })
    }

    @Test func `export includes restore dir when asked`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        let b = try makeBundle("orig", in: lib)
        let restoreDir = b.url.appendingPathComponent("iPhone_Restore")
        try FileManager.default.createDirectory(at: restoreDir, withIntermediateDirectories: true)
        try Data([0]).write(to: restoreDir.appendingPathComponent("marker"))

        let archive = root.appendingPathComponent("orig.tgz")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: true, in: lib)
        let members = try VPhoneArchiveReader.entries(of: archive).map(\.path)
        #expect(members.contains("orig/iPhone_Restore/marker"))
    }

    @Test func `export excludes regenerable staging files`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        let b = try makeBundle("orig", in: lib)
        try Data([0]).write(to: b.url.appendingPathComponent(".vphoned.signed"))

        let archive = root.appendingPathComponent("orig.tgz")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib)
        let members = try VPhoneArchiveReader.entries(of: archive).map(\.path)
        #expect(!members.contains { $0.contains(".vphoned.signed") })
        // The real payload still travels.
        #expect(members.contains("orig/Disk.img"))
        #expect(members.contains("orig/config.plist"))
    }

    /// Snapshots are clones on the machine's own volume; in an archive each
    /// would be another full disk image. They stay out even with
    /// `--include-ipsw`.
    @Test func `export leaves snapshots behind`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        let b = try makeBundle("orig", in: lib)
        try Data([1]).write(to: b.url.appendingPathComponent("nvram.bin"))
        try VPhoneMachineSnapshots.create("clean", of: b)

        for includeIPSW in [false, true] {
            let archive = root.appendingPathComponent("orig-\(includeIPSW).tgz")
            try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: includeIPSW, in: lib)
            let members = try VPhoneArchiveReader.entries(of: archive).map(\.path)
            #expect(!members.contains { $0.contains(VPhoneMachineSnapshots.directoryName) })
            #expect(members.contains("orig/Disk.img"))
        }
    }

    /// They hold the private keys the machine trusts, and the archive may go to
    /// somebody else.
    @Test func `export leaves pair records behind`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        let b = try makeBundle("orig", in: lib)
        let records = b.url.appendingPathComponent("PairRecords")
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: false)
        try Data([6]).write(to: records.appendingPathComponent("0000FE01AA.plist"))

        for includeIPSW in [false, true] {
            let archive = root.appendingPathComponent("orig-\(includeIPSW).tgz")
            try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: includeIPSW, in: lib)
            let members = try VPhoneArchiveReader.entries(of: archive).map(\.path)
            #expect(!members.contains { $0.contains("PairRecords") })
            #expect(members.contains("orig/Disk.img"))
        }
    }

    /// A machine prepared while IPSWs were cached inside it still carries them.
    /// They are a cache, so they stay out even with `--include-ipsw`, which is
    /// about the restore tree; so do staging directories left by a failed detach.
    @Test func `export excludes the IPSW cache and staging leftovers`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        let b = try makeBundle("orig", in: lib)
        let fm = FileManager.default
        for directory in [".ipsw-cache", ".firmware-prepare-A", ".pcc-restoration-B", ".pcc-system-C"] {
            let url = b.url.appendingPathComponent(directory)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try Data([0]).write(to: url.appendingPathComponent("payload"))
        }
        let gpu = b.url.appendingPathComponent("iPhone_Restore/.pcc-gpu")
        try fm.createDirectory(at: gpu, withIntermediateDirectories: true)
        try Data([0]).write(to: gpu.appendingPathComponent("marker"))

        for includeIPSW in [false, true] {
            let archive = root.appendingPathComponent("orig-\(includeIPSW).tgz")
            try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: includeIPSW, in: lib)
            let members = try VPhoneArchiveReader.entries(of: archive).map(\.path)
            #expect(!members.contains { $0.contains("payload") })
            #expect(members.contains("orig/Disk.img"))
            #expect(members.contains("orig/iPhone_Restore/.pcc-gpu/marker") == includeIPSW)
        }
    }

    // MARK: - Malformed input

    @Test func `import rejects multi top level archive`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // An archive with TWO top-level dirs is not a single bundle → badArchive.
        let src = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src.appendingPathComponent("a"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("b"), withIntermediateDirectories: true)
        try Data([0]).write(to: src.appendingPathComponent("a/x"))
        try Data([0]).write(to: src.appendingPathComponent("b/y"))
        let archive = root.appendingPathComponent("multi.tgz")
        try VPhoneArchiveWriter.create(archive: archive, from: src, compression: .gzip(level: 1))

        #expect(throws: VPhoneBundleTransferError.self) {
            _ = try VPhoneBundleTransfer.importArchive(
                from: archive,
                name: nil,
                in: VPhoneLibrary(root: root.appendingPathComponent("library")),
            )
        }
    }

    /// Its disk is not in the folder, and an archive that names a server must
    /// not make this Mac attach it.
    @Test func `a machine on a remote disk is neither exported nor imported`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VPhoneLibrary(root: root.appendingPathComponent("library"))
        let bundle = try makeBundle("remote", in: library)
        let config = try #require(NSMutableDictionary(contentsOf: bundle.configURL))
        config["diskImage"] = "nbd://192.0.2.10/vm-1"
        config["remoteDisk"] = ["reconnectTimeoutSeconds": 60]
        config["nvramStorage"] = "MachineState/nvram.bin"
        config["sepStorage"] = "MachineState/SEPStorage"
        #expect(config.write(to: bundle.configURL, atomically: true))

        let archive = root.appendingPathComponent("remote.tzst")
        #expect(throws: VPhoneRemoteDiskError.self) {
            try VPhoneBundleTransfer.export(bundleNamed: "remote", to: archive, includeIPSW: false, in: library)
        }
        #expect(!FileManager.default.fileExists(atPath: archive.path))

        try VPhoneArchiveWriter.create(archive: archive, from: bundle.url, topLevel: "remote", compression: .gzip(level: 1))
        #expect(throws: VPhoneBundleTransferError.self) {
            try VPhoneBundleTransfer.importArchive(from: archive, name: "copy", in: library)
        }
        #expect(!FileManager.default.fileExists(atPath: library.url(forName: "copy").path))
    }

    @Test func `import rejects invalid manifest without reserving name`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let bundleDir = root.appendingPathComponent("original")
        try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        let config = bundleDir.appendingPathComponent("config.plist")
        try "not a plist".write(to: config, atomically: true, encoding: .utf8)
        let archive = root.appendingPathComponent("vm.tgz")
        let lib = VPhoneLibrary(root: root.appendingPathComponent("library"))

        func pack() throws {
            try? fm.removeItem(at: archive)
            try VPhoneArchiveWriter.create(
                archive: archive,
                from: bundleDir,
                topLevel: "original",
                compression: .gzip(level: 1),
            )
        }
        try pack()
        #expect(throws: VPhoneManifestError.self) {
            _ = try VPhoneBundleTransfer.importArchive(from: archive, name: nil, in: lib)
        }
        // Neither a destination bundle nor a hidden staging directory may remain.
        #expect(try fm.contentsOfDirectory(atPath: lib.root.path).isEmpty)

        let manifest = VPhoneVirtualMachineManifest(
            cpuCount: 2,
            memorySize: 2048 * 1024 * 1024,
            romImages: nil,
        )
        try manifest.write(to: config)
        try pack()
        let imported = try VPhoneBundleTransfer.importArchive(from: archive, name: nil, in: lib)
        #expect(imported.url == lib.url(forName: "original"))
        #expect(try lib.bundle(named: "original").manifest.cpuCount == 2)
    }

    // MARK: - Links and file names from someone else's export

    /// vphone-hv overwrites nvram.bin, attaches Disk.img read-write and
    /// rewrites config.plist, so a link from any of them to a host file would
    /// let an archive write outside its bundle.
    @Test(arguments: ["nvram.bin", "config.plist", "Disk.img"])
    func `import rejects a bundle file linked to an absolute path`(member: String) throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let lib = VPhoneLibrary(root: root.appendingPathComponent("source"))
        let bundle = try makeBundle("orig", in: lib)
        let file = bundle.url.appendingPathComponent(member)
        let outside = root.appendingPathComponent("outside-\(member)")
        if fm.fileExists(atPath: file.path) {
            try fm.moveItem(at: file, to: outside)
        } else {
            try Data("host file".utf8).write(to: outside)
        }
        try fm.createSymbolicLink(atPath: file.path, withDestinationPath: outside.path)

        let archive = root.appendingPathComponent("orig.tgz")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib)

        let lib2 = VPhoneLibrary(root: root.appendingPathComponent("library"))
        #expect(throws: VPhoneBundleTransferError.self) {
            _ = try VPhoneBundleTransfer.importArchive(from: archive, name: nil, in: lib2)
        }
        #expect(try fm.contentsOfDirectory(atPath: lib2.root.path).isEmpty)
    }

    @Test func `import rejects a top level symbolic link`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        // A real bundle elsewhere on this Mac that the archive's only entry
        // points at; following the link would make the import look valid.
        let elsewhere = VPhoneLibrary(root: root.appendingPathComponent("elsewhere"))
        let target = try makeBundle("target", in: elsewhere)
        let src = root.appendingPathComponent("src")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: src.appendingPathComponent("vm").path,
            withDestinationPath: target.url.path,
        )
        let archive = root.appendingPathComponent("link.tgz")
        try VPhoneArchiveWriter.create(archive: archive, from: src, compression: .gzip(level: 1))
        let members = try VPhoneArchiveReader.entries(of: archive)
        #expect(members.map(\.path) == ["vm"])
        #expect(members.first?.isSymlink == true)

        let lib = VPhoneLibrary(root: root.appendingPathComponent("library"))
        #expect(throws: VPhoneBundleTransferError.self) {
            _ = try VPhoneBundleTransfer.importArchive(from: archive, name: nil, in: lib)
        }
        #expect(try fm.contentsOfDirectory(atPath: lib.root.path).isEmpty)
    }

    @Test func `import keeps relative links inside the bundle and rejects escaping ones`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let lib = VPhoneLibrary(root: root.appendingPathComponent("source"))
        let bundle = try makeBundle("orig", in: lib)
        let restoreDir = bundle.url.appendingPathComponent("iPhone_Restore")
        try fm.createDirectory(at: restoreDir, withIntermediateDirectories: true)
        try Data([0]).write(to: restoreDir.appendingPathComponent("marker"))
        try fm.createSymbolicLink(
            atPath: restoreDir.appendingPathComponent("sibling").path,
            withDestinationPath: "marker",
        )
        try fm.createSymbolicLink(
            atPath: restoreDir.appendingPathComponent("parent").path,
            withDestinationPath: "../config.plist",
        )

        let archive = root.appendingPathComponent("orig.tgz")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: true, in: lib)
        let lib2 = VPhoneLibrary(root: root.appendingPathComponent("library"))
        let imported = try VPhoneBundleTransfer.importArchive(from: archive, name: nil, in: lib2)
        let importedRestore = imported.url.appendingPathComponent("iPhone_Restore")
        #expect(try fm.destinationOfSymbolicLink(atPath: importedRestore.appendingPathComponent("sibling").path)
            == "marker")

        for escaping in ["../../outside", "/etc/hosts", "marker/../../../outside"] {
            let link = restoreDir.appendingPathComponent("escape")
            try? fm.removeItem(at: link)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: escaping)
            try? fm.removeItem(at: archive)
            try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: true, in: lib)
            let lib3 = VPhoneLibrary(root: root.appendingPathComponent("library-\(UUID().uuidString)"))
            #expect(throws: VPhoneBundleTransferError.self) {
                _ = try VPhoneBundleTransfer.importArchive(from: archive, name: nil, in: lib3)
            }
        }
    }

    @Test func `import rejects a manifest file name outside the bundle`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let lib = VPhoneLibrary(root: root.appendingPathComponent("source"))
        let bundle = try makeBundle("orig", in: lib)
        var plist = try #require(PropertyListSerialization.propertyList(
            from: Data(contentsOf: bundle.configURL),
            format: nil,
        ) as? [String: Any])
        plist["nvramStorage"] = "../x"
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: bundle.configURL)

        // Packed directly: `vm export` itself loads the manifest and would refuse it.
        let archive = root.appendingPathComponent("orig.tgz")
        try VPhoneArchiveWriter.create(
            archive: archive,
            from: bundle.url,
            topLevel: "orig",
            compression: .gzip(level: 1),
        )
        let lib2 = VPhoneLibrary(root: root.appendingPathComponent("library"))
        #expect(throws: VPhoneManifestError.self) {
            _ = try VPhoneBundleTransfer.importArchive(from: archive, name: nil, in: lib2)
        }
        #expect(try fm.contentsOfDirectory(atPath: lib2.root.path).isEmpty)
    }

    // MARK: - Compression presets

    private static let zstdMagic: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD]
    private static let xzMagic: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]

    private func magic(_ url: URL, _ n: Int) throws -> [UInt8] {
        try Array(Data(contentsOf: url).prefix(n))
    }

    /// Takes a body rather than returning the pair, because it makes two
    /// temporary libraries and has to outlive neither.
    ///
    /// It used to `return (archive, imported)`, which meant neither root could
    /// be removed here — and none of the three callers removed them either. Each
    /// holds a 1 GiB `Disk.img`, so every `swift test` left six of them in
    /// `FileManager.temporaryDirectory` for good: the directory had reached
    /// 383 GB and filled the volume. Every other test in this file and in
    /// `BundleOpsTests` already paired `makeRoot()` with a `defer`; this helper
    /// was the one place that could not.
    private func withExportAndImport(
        _ compression: VPhoneBundleTransfer.ExportCompression?,
        _ body: (_ archive: URL, _ imported: VPhoneBundle) throws -> Void,
    ) throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        try makeBundle("orig", cpuCount: 6, in: lib)
        let archive = root.appendingPathComponent("orig.archive")
        if let compression {
            try VPhoneBundleTransfer.export(
                bundleNamed: "orig",
                to: archive,
                includeIPSW: false,
                compression: compression,
                in: lib,
            )
        } else {
            try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib)
        }
        let dstRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: dstRoot) }
        let imported = try VPhoneBundleTransfer.importArchive(
            from: archive,
            name: "copy",
            in: VPhoneLibrary(root: dstRoot),
        )
        try body(archive, imported)
    }

    /// The `try` is hoisted out of `#expect` in these three: inside a throwing
    /// closure the macro's expansion does not carry the throw out, so
    /// `#expect(try magic(...))` is "errors thrown from here are not handled".
    @Test func `export defaults to fast zstd`() throws {
        try withExportAndImport(nil) { archive, imported in
            let magic = try magic(archive, 4)
            #expect(magic == Self.zstdMagic)
            #expect(imported.manifest.cpuCount == 6)
        }
    }

    @Test func `export fast produces zstd and round trips`() throws {
        try withExportAndImport(.fast) { archive, imported in
            let magic = try magic(archive, 4)
            #expect(magic == Self.zstdMagic)
            #expect(imported.manifest.cpuCount == 6)
        }
    }

    @Test func `export max produces xz and round trips`() throws {
        try withExportAndImport(.max) { archive, imported in
            let magic = try magic(archive, 6)
            #expect(magic == Self.xzMagic)
            #expect(imported.manifest.cpuCount == 6)
        }
    }

    /// Replaces the old `compressionPresetTarArgs`, which pinned the same
    /// contract as `tar` flag strings. The levels are not tuning: `.tzst` and
    /// `.txz` files produced at these settings are already in circulation.
    @Test func `compression presets pin levels and extensions`() {
        #expect(VPhoneBundleTransfer.ExportCompression.fast.archiveCompression == .zstd(level: 3))
        #expect(VPhoneBundleTransfer.ExportCompression.max.archiveCompression == .xz(level: 9))
        #expect(VPhoneBundleTransfer.ExportCompression.fast.fileExtension == "tzst")
        #expect(VPhoneBundleTransfer.ExportCompression.max.fileExtension == "txz")
    }

    @Test func `export to directory auto names with extension`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        try makeBundle("orig", cpuCount: 6, in: lib)

        let outDir = try makeRoot()
        defer { try? FileManager.default.removeItem(at: outDir) }
        let zstdOut = try VPhoneBundleTransfer.export(
            bundleNamed: "orig",
            to: outDir,
            includeIPSW: false,
            in: lib,
        )
        #expect(zstdOut == outDir.appendingPathComponent("orig.tzst"))
        #expect(FileManager.default.fileExists(atPath: zstdOut.path))
        let xzOut = try VPhoneBundleTransfer.export(
            bundleNamed: "orig",
            to: outDir,
            includeIPSW: false,
            compression: .max,
            in: lib,
        )
        #expect(xzOut == outDir.appendingPathComponent("orig.txz"))
        #expect(FileManager.default.fileExists(atPath: xzOut.path))
    }

    // MARK: - Progress

    @Test func `export and import report progress`() throws {
        final class Collector {
            private(set) var dones: [Int64] = []
            private(set) var total: Int64 = 0
            func add(_ done: Int64, _ total: Int64) {
                dones.append(done); self.total = total
            }
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        try makeBundle("orig", cpuCount: 6, in: lib)

        let exp = Collector()
        let archive = root.appendingPathComponent("orig.tzst")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib) {
            exp.add($0, $1)
        }
        #expect(!exp.dones.isEmpty)
        #expect(exp.total > 0) // bundle logical size
        #expect(try #require(exp.dones.last) > 0)
        #expect(exp.dones == exp.dones.sorted()) // monotonically non-decreasing
        // A bar that only moved once per member would sit at zero for the whole
        // export: Disk.img is one entry and everything else is tiny.
        #expect(exp.dones.count > 1)

        let imp = Collector()
        let dstRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: dstRoot) }
        _ = try VPhoneBundleTransfer.importArchive(
            from: archive,
            name: "copy",
            in: VPhoneLibrary(root: dstRoot),
        ) {
            imp.add($0, $1)
        }
        let archiveSize = try Data(contentsOf: archive).count
        #expect(!imp.dones.isEmpty)
        #expect(imp.total == Int64(archiveSize)) // total == compressed file size
        #expect(imp.dones == imp.dones.sorted())
        #expect(imp.dones.last == Int64(archiveSize)) // whole archive accounted for

        // That last one cannot fail on its own: `importArchive` reports
        // `(total, total)` unconditionally once extraction returns, precisely
        // so a tar end-of-archive marker short of the last byte does not leave
        // the bar at 99%. So it would stay green with the per-block callback
        // ripped out entirely. What proves the callback fires is the positions
        // BEFORE that final report — a bar that only learned where it was at
        // the end is not a progress bar.
        let intermediate = Set(imp.dones.dropLast())
        #expect(intermediate.count > 1, "import reported \(intermediate.count) position(s) before the final one")
        #expect(intermediate.contains { $0 < Int64(archiveSize) })
    }

    /// The progress total has to be reachable. `archivedLogicalSize` counts the
    /// bytes that will be packed, and a hardlinked file is packed once however
    /// many names it has — the writer's link resolver turns the later names
    /// into size-0 references. Counting each name's size instead put the total
    /// permanently above the packed bytes, so the bar could not reach 100%.
    @Test func `export progress total counts A hardlinked file once`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        let bundle = try makeBundle("orig", in: lib)

        // One 100 KiB payload under three names, the shape a procursus
        // bootstrap has all over it.
        let payload = bundle.url.appendingPathComponent("linked.bin")
        try Data(repeating: 0x7A, count: 100 * 1024).write(to: payload)
        for alias in ["linked_b.bin", "linked_c.bin"] {
            try FileManager.default.linkItem(
                at: payload,
                to: bundle.url.appendingPathComponent(alias),
            )
        }

        final class Collector {
            private(set) var done: Int64 = 0
            private(set) var total: Int64 = 0
            func add(_ done: Int64, _ total: Int64) {
                self.done = done; self.total = total
            }
        }
        let progress = Collector()
        let archive = root.appendingPathComponent("orig.tzst")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib) {
            progress.add($0, $1)
        }

        #expect(progress.total > 0)
        #expect(progress.done == progress.total, "packed \(progress.done) of a claimed \(progress.total)")
        // All three names travel; only the bytes do not travel three times.
        let members = try VPhoneArchiveReader.entries(of: archive).map(\.path)
        for alias in ["linked.bin", "linked_b.bin", "linked_c.bin"] {
            #expect(members.contains("orig/\(alias)"))
        }
    }

    // MARK: - Compatibility, both directions

    /// An export holds exactly one top-level directory named after the VM, and
    /// an entry for that directory itself — what `tar -C <library> <name>`
    /// produced. `importArchive` requires it, and so does every archive already
    /// written by an older copy of this program.
    @Test func `export carries one top level bundle directory`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        try makeBundle("orig", in: lib)
        let archive = root.appendingPathComponent("orig.tar")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib)

        // "orig/", with the slash a tar header gives a directory — the same
        // spelling the old pipeline's `tar -C <library> orig` produced.
        let members = try VPhoneArchiveReader.entries(of: archive).map(\.path)
        #expect(members.first == "orig/")
        #expect(members.allSatisfy { $0.hasPrefix("orig/") })
    }

    /// The old code path spawned `/usr/bin/tar --format gnutar -cf - -C <root>
    /// <name>` into a compressing consumer. Reproducing that shape here checks
    /// the direction that cannot be checked any other way once the pipe is
    /// gone: an archive produced before this change still imports.
    ///
    /// gzip rather than zstd only so the check does not need a `zstd(1)` on
    /// PATH — which is the whole point of the migration. The compressor is
    /// detected either way; `Research/Host/archive_extraction_contracts.md` records
    /// the .tzst and .txz runs.
    @Test func `import reads archive written by the old tar pipeline`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        try makeBundle("legacy", cpuCount: 6, in: lib)

        let archive = root.appendingPathComponent("legacy.tgz")
        let packed = try systemTar([
            "--format", "gnutar", "-czf", archive.path,
            "--exclude", "*_Restore*",
            "-C", lib.root.path, "legacy",
        ])
        try #require(packed.succeeded, "system tar could not pack the legacy-shaped archive")

        let dstRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: dstRoot) }
        let imported = try VPhoneBundleTransfer.importArchive(
            from: archive,
            name: "fromlegacy",
            in: VPhoneLibrary(root: dstRoot),
        )
        #expect(imported.name == "fromlegacy")
        #expect(imported.manifest.cpuCount == 6)
        #expect(FileManager.default.fileExists(atPath: imported.url.appendingPathComponent("Disk.img").path))
    }

    /// And the other direction: what this writes is an ordinary tar. Checked
    /// after `decompress`, so the check does not need a `zstd(1)` either; the
    /// zstd stream itself is pinned by the magic-byte tests above.
    @Test func `system tar reads what export writes`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        try makeBundle("orig", cpuCount: 6, in: lib)

        let archive = root.appendingPathComponent("orig.tzst")
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: archive, includeIPSW: false, in: lib)
        let plain = root.appendingPathComponent("orig.tar")
        try VPhoneArchiveWriter.decompress(archive, to: plain)

        let listed = try systemTar(["-tf", plain.path])
        #expect(listed.succeeded)
        #expect(listed.stdout.contains("orig/Disk.img"))
        #expect(listed.stdout.contains("orig/config.plist"))

        let out = try makeRoot()
        defer { try? FileManager.default.removeItem(at: out) }
        let extracted = try systemTar(["-xf", plain.path, "-C", out.path])
        #expect(extracted.succeeded)
        let config = out.appendingPathComponent("orig/config.plist")
        #expect(try VPhoneVirtualMachineManifest.load(from: config).cpuCount == 6)
    }

    private static func physicalFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size,
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    // Sample while the operation runs, including hashing, which has no
    // progress callback. A failed task_info call invalidates the measurement.
    private static func checkFootprint(_ operation: String, _ body: () throws -> Void) throws {
        let baseline = try #require(physicalFootprint())
        let samples = Mutex<(peak: UInt64?, count: Int)>((baseline, 0))
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler {
            samples.withLock { state in
                guard let previous = state.peak else { return }
                state.peak = physicalFootprint().map { max(previous, $0) }
                state.count += 1
            }
        }
        timer.resume()
        defer { timer.cancel() }
        try body()
        let after = try #require(physicalFootprint())
        let result = samples.withLock { $0 }
        try #require(result.count > 0)
        let sampled = try #require(result.peak)
        let delta = max(sampled, after) - baseline
        #expect(delta < 128 << 20, "\(operation) grew phys_footprint by \(delta / (1 << 20)) MiB")
    }

    /// Packing or fingerprinting a multi-gigabyte VM `Disk.img` must stream
    /// through a fixed buffer. `FileHandle.read(upToCount:)` returned an
    /// autoreleased `NSData` on every 1 MiB chunk, piling up ~60 GiB on Swift
    /// concurrency threads when exporting a 64 GiB disk. Placed in this
    /// `.serialized` suite so concurrent `xz -9` tests cannot skew `phys_footprint`.
    @Test func `packing and fingerprinting a large sparse file keep physical memory bounded`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let archive = root.appendingPathComponent("disk.tgz")

        let logicalSize: Int64 = (512 << 20) + 1
        let disk = source.appendingPathComponent("Disk.img")
        let fd = Darwin.open(disk.path, O_CREAT | O_TRUNC | O_WRONLY, 0o644)
        try #require(fd >= 0)
        defer { _ = Darwin.close(fd) }
        // The last read must hash and pack just one byte of the reused buffer.
        var marker: UInt8 = 0xA5
        try #require(pwrite(fd, &marker, 1, logicalSize - 1) == 1)
        try Self.checkFootprint("packing") {
            var packed: Int64 = 0
            try VPhoneArchiveWriter.create(
                archive: archive,
                from: source,
                compression: .gzip(level: 1),
                bytesPacked: { packed = $0 },
            )
            #expect(packed == logicalSize)
        }
        try Self.checkFootprint("fingerprinting") {
            let fingerprint = try VPhoneTreeFingerprint.capture(source)
            let entry = try #require(fingerprint.entries.first { $0.path == "Disk.img" })
            // shasum -a 256 over 512 MiB of zeros followed by 0xA5.
            #expect(entry.contentSHA256 == "8170f38852dfeb14fec059b1b87c21a90bae33465fdeccd44ee0be9d05aa14d9")
        }
    }

    @Test func `repeated cancellations release xz encoder memory`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(repeating: 0xA5, count: 4 << 20).write(to: source.appendingPathComponent("Disk.img"))
        let archive = root.appendingPathComponent("disk.txz")

        // Skipping close after archive_write_fail retained about 3.6 MiB
        // per cancellation with the bundled xz encoder at level 1.
        try Self.checkFootprint("cancelling xz") {
            for _ in 0 ..< 48 {
                var packed: Int64 = 0
                do {
                    try VPhoneArchiveWriter.create(
                        archive: archive, from: source, compression: .xz(level: 1),
                        bytesPacked: { packed = $0 },
                        isCancelled: { packed >= 2 << 20 },
                    )
                    Issue.record("Expected cancellation while packing Disk.img")
                } catch VPhoneArchiveError.cancelled {}
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["source"])
    }

    @Test(arguments: [false, true], [false, true])
    func `export honors cancellation callback`(existing: Bool, midStream: Bool) throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        let bundle = try makeBundle("orig", in: lib)
        let disk = bundle.url.appendingPathComponent("Disk.img")
        try Data(repeating: 0xA5, count: 4 << 20).write(to: disk)
        let archive = root.appendingPathComponent("orig.tzst")
        let previous = Data("previous backup".utf8)
        if existing { try previous.write(to: archive) }
        let fm = FileManager.default
        let before = try fm.contentsOfDirectory(atPath: root.path).sorted()
        var packed: Int64 = 0

        #expect {
            try VPhoneBundleTransfer.export(
                bundleNamed: "orig",
                to: archive,
                includeIPSW: false,
                in: lib,
                progress: { done, _ in packed = done },
                isCancelled: { !midStream || packed >= 1 << 20 },
            )
        } throws: { error in
            if case VPhoneArchiveError.cancelled = error { return true }
            return false
        }
        #expect(midStream ? (1 << 20 ..< 4 << 20).contains(packed) : packed == 0)
        #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == before)
        if existing { #expect(try Data(contentsOf: archive) == previous) }
    }

    @Test func `export replaces an existing backup only after packing succeeds`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = VPhoneLibrary(root: root)
        let bundle = try makeBundle("orig", in: lib)
        try Data(repeating: 0xA5, count: 2 << 20).write(to: bundle.url.appendingPathComponent("Disk.img"))
        let archive = root.appendingPathComponent("orig.tzst")
        let previous = Data("previous backup".utf8)
        try previous.write(to: archive)
        var during: Data?
        try VPhoneBundleTransfer.export(bundleNamed: "orig", to: root, includeIPSW: false, in: lib) { _, _ in
            if during == nil { during = try? Data(contentsOf: archive) }
        }
        #expect(during == previous)
        #expect(try VPhoneArchiveReader.entries(of: archive).contains { $0.path == "orig/Disk.img" })
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["orig", "orig.tzst"])
        let probe = root.appendingPathComponent("umask-probe")
        let probeFD = Darwin.open(probe.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        try #require(probeFD >= 0)
        _ = Darwin.close(probeFD)
        var archiveStat = stat()
        var probeStat = stat()
        try #require(lstat(archive.path, &archiveStat) == 0)
        try #require(lstat(probe.path, &probeStat) == 0)
        #expect(archiveStat.st_mode & 0o777 == probeStat.st_mode & 0o777)
    }

    // TEST_RUNNER_VPHONE_TEST_CLI points to the vphone-cli built from this checkout.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VPHONE_TEST_CLI"] != nil), arguments: [SIGINT, SIGTERM])
    func `interrupting vm export preserves the previous backup`(signal: Int32) throws {
        let cli = try #require(ProcessInfo.processInfo.environment["VPHONE_TEST_CLI"])
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = try makeBundle("orig", in: VPhoneLibrary(root: root))
        // An all-zero image can compress into the encoder's output buffer
        // without any observable write until the final close.
        let disk = try FileHandle(forWritingTo: bundle.url.appendingPathComponent("Disk.img"))
        var prefix = Data(count: 1 << 20)
        prefix.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        try disk.write(contentsOf: prefix)
        try disk.close()
        let archive = root.appendingPathComponent("orig.tzst")
        let previous = Data("previous backup".utf8)
        try previous.write(to: archive)
        let fm = FileManager.default
        let before = try fm.contentsOfDirectory(atPath: root.path).sorted()
        let process = Process()
        let errors = Pipe()
        process.standardError = errors
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["vm", "export", "--library-root", root.path, "orig", "--out", archive.path]
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        // Wait for output instead of racing the installation of signal handlers.
        let deadline = ContinuousClock.now + .seconds(10)
        while process.isRunning, ContinuousClock.now < deadline {
            let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])
            if let staged = files.first(where: { $0.lastPathComponent.hasPrefix(".vphone-archive-") }),
               try staged.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 > 0 { break }
            Thread.sleep(forTimeInterval: 0.005)
        }
        if !process.isRunning {
            let output = try errors.fileHandleForReading.readToEnd() ?? Data()
            Issue.record("Export exited before interruption: \(String(decoding: output, as: UTF8.self))")
            return
        }
        try #require(ContinuousClock.now < deadline)
        try #require(kill(process.processIdentifier, signal) == 0)
        process.waitUntilExit()
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus != 0)
        let output = try errors.fileHandleForReading.readToEnd() ?? Data()
        #expect(String(decoding: output, as: UTF8.self).contains("Cancelled"))
        #expect(try Data(contentsOf: archive) == previous)
        #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == before)
    }
}
