import Foundation
import Testing
@testable import VPhoneArchiveKit

@Suite("LocalZipExtractorTests")
struct LocalZipExtractorTests {
    @Test("Extracts stored and deflated ZIP entries with filter and writable permissions")
    func extractsStoredAndDeflatedWithFilter() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-local-zip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let src = root.appendingPathComponent("src", isDirectory: true)
        let sub = src.appendingPathComponent("Firmware/dfu", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)

        let manifestData = Data("manifest-contents-1234567890".utf8)
        let largeData = Data((0 ..< 256_000).map { UInt8($0 & 0xFF) })
        let skippedData = Data(repeating: 0xAB, count: 65_536)

        try manifestData.write(to: src.appendingPathComponent("BuildManifest.plist"))
        try largeData.write(to: sub.appendingPathComponent("iBSS.im4p"))
        try skippedData.write(to: src.appendingPathComponent("skip-os.dmg"))
        // Make one source file read-only to test makeWritable.
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o444)],
            ofItemAtPath: sub.appendingPathComponent("iBSS.im4p").path,
        )

        let zipURL = root.appendingPathComponent("test.ipsw")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.currentDirectoryURL = src
        proc.arguments = ["-q", "-r", zipURL.path, "BuildManifest.plist", "Firmware", "skip-os.dmg"]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        let dst = root.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)

        let usedFastPath = try VPhoneLocalZipExtractor.extract(
            zipURL,
            into: dst,
            makeWritable: true,
            filter: { $0 != "skip-os.dmg" },
        )
        #expect(usedFastPath)
        #expect(try Data(contentsOf: dst.appendingPathComponent("BuildManifest.plist")) == manifestData)
        #expect(try Data(contentsOf: dst.appendingPathComponent("Firmware/dfu/iBSS.im4p")) == largeData)
        #expect(!FileManager.default.fileExists(atPath: dst.appendingPathComponent("skip-os.dmg").path))

        let perms = try FileManager.default.attributesOfItem(
            atPath: dst.appendingPathComponent("Firmware/dfu/iBSS.im4p").path,
        )[.posixPermissions] as? NSNumber
        #expect(((perms?.uint16Value ?? 0) & 0o200) != 0)
    }

    @Test("Non-ZIP files return false for libarchive fallback")
    func nonZipReturnsFalse() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-local-zip-nonzip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let notZip = root.appendingPathComponent("plain.bin")
        try Data("not a zip archive at all".utf8).write(to: notZip)
        let dst = root.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)

        let usedFastPath = try VPhoneLocalZipExtractor.extract(notZip, into: dst)
        #expect(!usedFastPath)
    }

    @Test("Refuses extracting through an intermediate symlink directory under destination")
    func refusesIntermediateSymlinkDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-local-zip-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let src = root.appendingPathComponent("src", isDirectory: true)
        let sub = src.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("escape-payload".utf8).write(to: sub.appendingPathComponent("payload.bin"))

        let zipURL = root.appendingPathComponent("escape.zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.currentDirectoryURL = src
        proc.arguments = ["-q", "-r", zipURL.path, "sub/payload.bin"]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let dst = root.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: dst.appendingPathComponent("sub"),
            withDestinationURL: outside,
        )

        #expect(throws: VPhoneArchiveError.self) {
            _ = try VPhoneLocalZipExtractor.extract(zipURL, into: dst)
        }
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("payload.bin").path))
    }
}
