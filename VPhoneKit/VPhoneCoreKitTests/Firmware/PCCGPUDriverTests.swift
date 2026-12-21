import Foundation
import Testing
@testable import VPhoneCoreKit

struct PCCGPUDriverTests {
    static func archive(fields: [String: Data]) throws -> URL {
        var body = Data()
        for name in fields.keys.sorted() {
            let record = Data(name.utf8) + Data([0]) + fields[name]!
            withUnsafeBytes(of: UInt32(record.count + 4).littleEndian) { body.append(contentsOf: $0) }
            body.append(record)
        }
        var image = Data("AEA1".utf8)
        for word in [UInt32(1), UInt32(body.count)] {
            withUnsafeBytes(of: word.littleEndian) { image.append(contentsOf: $0) }
        }
        image.append(body)
        let file = FileManager.default.temporaryDirectory.appending(path: "pcc-key-\(UUID().uuidString).aea")
        try image.write(to: file)
        return file
    }

    @Test(arguments: [false, true])
    func `an embedded PCC key decodes to exactly 32 bytes`(uppercase: Bool) throws {
        let key = (0 ..< 32).map { String(format: "%02x", $0) }.joined()
        let file = try Self.archive(fields: ["encryption_key": Data((uppercase ? key.uppercased() : key).utf8)])
        defer { try? FileManager.default.removeItem(at: file) }
        let encoded = try #require(try VPhoneAEA.embeddedSymmetricKey(of: file))
        #expect(encoded == "base64:" + Data((0 ..< 32).map(UInt8.init)).base64EncodedString())
    }

    @Test(arguments: ["", String(repeating: "0", count: 63), String(repeating: "0", count: 65),
                      String(repeating: "z", count: 64), "+0" + String(repeating: "0", count: 62)])
    func `a malformed embedded key is refused`(key: String) throws {
        let file = try Self.archive(fields: ["encryption_key": Data(key.utf8)])
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(throws: VPhoneAEA.Error.self) {
            try VPhoneAEA.embeddedSymmetricKey(of: file)
        }
    }

    @Test func `an archive without an embedded key leaves recovery to the caller`() throws {
        let file = try Self.archive(fields: ["unrelated": Data([0])])
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try VPhoneAEA.embeddedSymmetricKey(of: file) == nil)
        let destination = file.deletingPathExtension()
        #expect(try !VPhonePCCGPUDriver.stage(fromSystemImage: file, into: destination, expectedPlatformVersion: "18.6"))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    /// A bundle with the files `validateBundle` checks and `DTPlatformVersion` `version`.
    static func bundle(version: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "gpu-\(UUID().uuidString)/\(VPhonePCCGPUDriver.name)")
        try FileManager.default.createDirectory(at: url.appending(path: "_CodeSignature"), withIntermediateDirectories: true)
        try Data().write(to: url.appending(path: "AppleParavirtGPUMetalIOGPUFamily"))
        try Data().write(to: url.appending(path: "_CodeSignature/CodeResources"))
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.apple.driver.AppleParavirtGPUMetalIOGPUFamily",
            "DTPlatformVersion": version,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appending(path: "Info.plist"))
        return url
    }

    @Test func `a driver matches its cloud OS release, whatever the point release`() throws {
        let driver = try Self.bundle(version: "18.7")
        defer { try? FileManager.default.removeItem(at: driver.deletingLastPathComponent()) }
        try VPhonePCCGPUDriver.validateBundle(at: driver, expectedPlatformVersion: "18.7.2")
        try VPhonePCCGPUDriver.validateBundle(at: driver, expectedPlatformVersion: "18.7")
        #expect(throws: VPhonePCCGPUDriver.Error.self) {
            try VPhonePCCGPUDriver.validateBundle(at: driver, expectedPlatformVersion: "18.6")
        }
        #expect(throws: VPhonePCCGPUDriver.Error.self) {
            try VPhonePCCGPUDriver.validateBundle(at: driver, expectedPlatformVersion: "26.4")
        }
    }

    @Test func `cryptexctl stages into the restore tree as an executable file`() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "pcc-cryptexctl-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let source = root.appending(path: "source-cryptexctl")
        let restoreDir = root.appending(path: "restore")
        try fm.createDirectory(at: restoreDir, withIntermediateDirectories: true)
        try Data([0xCF, 0xFA, 0xED, 0xFE]).write(to: source)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: source.path)

        try VPhonePCCCryptexctl.stage(file: source, into: restoreDir)
        let staged = VPhonePCCCryptexctl.staged(in: restoreDir)
        #expect(fm.isExecutableFile(atPath: staged.path))
        #expect(try Data(contentsOf: staged) == Data([0xCF, 0xFA, 0xED, 0xFE]))
    }

    @Test func `staging from an unencrypted system image stages GPU driver and cryptexctl and cleans mount`() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "pcc-system-image-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let imageRoot = root.appending(path: "image-root")
        let extensionsDir = imageRoot.appending(path: "System/Library/Extensions")
        let binDir = imageRoot.appending(path: "usr/bin")
        try fm.createDirectory(at: extensionsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)

        let stubDriver = try Self.bundle(version: "26.4")
        defer { try? fm.removeItem(at: stubDriver.deletingLastPathComponent()) }
        try fm.copyItem(at: stubDriver, to: extensionsDir.appending(path: VPhonePCCGPUDriver.name))

        let stubCryptexctl = binDir.appending(path: VPhonePCCCryptexctl.name)
        let cryptexctlBytes = Data([0xCF, 0xFA, 0xED, 0xFE, 0x01, 0x02])
        try cryptexctlBytes.write(to: stubCryptexctl)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: stubCryptexctl.path)

        let dmg = root.appending(path: "System.dmg")
        let created = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/hdiutil"),
            ["create", "-fs", "HFS+", "-format", "UDRO", "-srcfolder", imageRoot.path, "-volname", "StubPCC", dmg.path],
        )
        try #require(created.succeeded, "hdiutil create failed: \(created.stderr)")

        let restoreDir = root.appending(path: "iPhone_Restore")
        try fm.createDirectory(at: restoreDir, withIntermediateDirectories: true)
        let staged = try VPhonePCCGPUDriver.stage(
            fromSystemImage: dmg,
            into: restoreDir,
            expectedPlatformVersion: "26.4",
            stageCryptexctl: true,
        )
        #expect(staged)

        let stagedDriver = VPhonePCCGPUDriver.stagedBundle(in: restoreDir)
        try VPhonePCCGPUDriver.validateBundle(at: stagedDriver, expectedPlatformVersion: "26.4")
        let stagedCryptexctl = VPhonePCCCryptexctl.staged(in: restoreDir)
        #expect(fm.isExecutableFile(atPath: stagedCryptexctl.path))
        #expect(try Data(contentsOf: stagedCryptexctl) == cryptexctlBytes)

        // Also exercise VPhonePCCCryptexctl.stage(cloudOSDirectory:into:) through the shared mount helper.
        let cloudOSDir = root.appending(path: "cloudOS")
        try fm.createDirectory(at: cloudOSDir, withIntermediateDirectories: true)
        try fm.copyItem(at: dmg, to: cloudOSDir.appending(path: "System.dmg"))
        let manifest: [String: Any] = [
            "BuildIdentities": [
                ["Manifest": ["OS": ["Info": ["Path": "System.dmg"]]]],
            ],
        ]
        try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)
            .write(to: cloudOSDir.appending(path: "BuildManifest.plist"))

        let cryptexRestoreDir = root.appending(path: "iPhone_Restore_Cryptexctl")
        try fm.createDirectory(at: cryptexRestoreDir, withIntermediateDirectories: true)
        try VPhonePCCCryptexctl.stage(cloudOSDirectory: cloudOSDir, into: cryptexRestoreDir)
        let stagedCryptexctlDirect = VPhonePCCCryptexctl.staged(in: cryptexRestoreDir)
        #expect(fm.isExecutableFile(atPath: stagedCryptexctlDirect.path))
        #expect(try Data(contentsOf: stagedCryptexctlDirect) == cryptexctlBytes)

        // Confirm detach succeeded and no .pcc-system-* mount directory was left behind.
        let entries = try fm.contentsOfDirectory(atPath: root.path)
        #expect(!entries.contains { $0.hasPrefix(".pcc-system-") })
    }
}
