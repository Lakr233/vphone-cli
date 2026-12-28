// ManifestHashPatcherTests.swift — Tests for AEA digest streaming and precomputed cache reuse.

import CryptoKit
@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit

@Suite("ManifestHashPatcher AEA digest streaming & cache")
struct ManifestHashPatcherTests {
    private func withTempDir(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("manifest-hash-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    private func encryptAEA(plaintext: URL, output: URL, keyBase64: String) throws {
        let result = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/aea"),
            [
                "encrypt",
                "-i", plaintext.path,
                "-o", output.path,
                "-profile", "1",
                "-key-value", "base64:\(keyBase64)",
            ],
        )
        #expect(result.succeeded, "aea encrypt failed: \(result.stderr)")
    }

    @Test func `sha384File matches CryptoKit SHA384 across empty and multi-byte payloads`() throws {
        try withTempDir { dir in
            for payload in [Data(), Data("hello vphone".utf8), Data(repeating: 0x5A, count: 1_500_000)] {
                let file = dir.appendingPathComponent(UUID().uuidString)
                try payload.write(to: file)
                let expected = Data(SHA384.hash(data: payload))
                let actual = try ManifestHashPatcher.sha384File(at: file)
                #expect(actual == expected)
            }
        }
    }

    @Test func `streamingDecryptedDigest matches original plaintext SHA384 without writing temp files`() throws {
        try withTempDir { dir in
            var payload = Data(count: 256 * 1024 + 137)
            for idx in payload.indices {
                payload[idx] = UInt8((idx * 31 + 7) & 0xFF)
            }
            let plainURL = dir.appendingPathComponent("payload.bin")
            let aeaURL = dir.appendingPathComponent("payload.bin.aea")
            try payload.write(to: plainURL)
            let keyBase64 = Data((0 ..< 32).map { UInt8($0) }).base64EncodedString()
            try encryptAEA(plaintext: plainURL, output: aeaURL, keyBase64: keyBase64)

            let expected = Data(SHA384.hash(data: payload))
            let actual = try ManifestHashPatcher.streamingDecryptedDigest(
                of: aeaURL,
                keyValue: "base64:\(keyBase64)",
            )
            #expect(actual == expected)
            let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(!entries.contains { $0.hasPrefix(".manifest-hash-") })
        }
    }

    @Test func `PrecomputedAEADigestCache hits when unchanged and invalidates on modification or replacement`() throws {
        try withTempDir { dir in
            let aeaURL = dir.appendingPathComponent("os.dmg.aea")
            try Data("AEA1-initial".utf8).write(to: aeaURL)
            let digest = Data(SHA384.hash(data: Data("plain-v1".utf8)))

            let cache = PrecomputedAEADigestCache()
            cache.record(digest: digest, forAEAFile: aeaURL)
            #expect(cache.digest(forAEAFile: aeaURL) == digest)

            // Same-path overwrite with different size must invalidate immediately.
            try Data("AEA1-modified-longer-payload".utf8).write(to: aeaURL)
            #expect(cache.digest(forAEAFile: aeaURL) == nil)

            // Re-record, then replace atomically via rename (new inode, same size).
            cache.record(digest: digest, forAEAFile: aeaURL)
            #expect(cache.digest(forAEAFile: aeaURL) == digest)
            let replacement = dir.appendingPathComponent("os.dmg.aea.tmp")
            try Data("AEA1-modified-longer-payload".utf8).write(to: replacement)
            _ = try FileManager.default.replaceItemAt(aeaURL, withItemAt: replacement)
            #expect(cache.digest(forAEAFile: aeaURL) == nil)
        }
    }

    @Test func `ManifestHashPatcher reuses precomputed AEA digest in BuildManifest without decrypting`() throws {
        try withTempDir { dir in
            // Write a synthetic AEA1-prefixed file that cannot actually be decrypted by
            // /usr/bin/aea; if ManifestHashPatcher tried to decrypt it, apply() would throw.
            let aeaURL = dir.appendingPathComponent("new-filesystem.dmg.aea")
            try Data("AEA1-not-decryptable-sentinel".utf8).write(to: aeaURL)
            let plainFile = dir.appendingPathComponent("small.bin")
            let plainData = Data("kernel-payload".utf8)
            try plainData.write(to: plainFile)

            let expectedOSDigest = Data(SHA384.hash(data: Data("synthetic-os-image".utf8)))
            let expectedSmallDigest = Data(SHA384.hash(data: plainData))

            let cache = PrecomputedAEADigestCache()
            cache.record(digest: expectedOSDigest, forAEAFile: aeaURL)

            let manifest: [String: Any] = [
                "BuildIdentities": [
                    [
                        "Manifest": [
                            "OS": [
                                "Digest": Data(repeating: 0, count: 48),
                                "Info": ["Path": "new-filesystem.dmg.aea"],
                            ],
                            "StaticTrustCache": [
                                "Digest": Data(repeating: 0, count: 48),
                                "Info": ["Path": "small.bin"],
                            ],
                        ],
                    ],
                ],
            ]
            let manifestData = try PropertyListSerialization.data(
                fromPropertyList: manifest,
                format: .xml,
                options: 0,
            )

            let patcher = ManifestHashPatcher(
                data: manifestData,
                restoreDir: dir,
                verbose: false,
                precomputedAEADigests: cache,
            )
            let count = try patcher.apply()
            #expect(count == 1)

            let updated = try #require(
                PropertyListSerialization.propertyList(from: patcher.patchedData, format: nil) as? [String: Any],
            )
            let identities = try #require(updated["BuildIdentities"] as? [[String: Any]])
            let updatedManifest = try #require(identities.first?["Manifest"] as? [String: [String: Any]])
            #expect(updatedManifest["OS"]?["Digest"] as? Data == expectedOSDigest)
            #expect(updatedManifest["StaticTrustCache"]?["Digest"] as? Data == expectedSmallDigest)
        }
    }
}
