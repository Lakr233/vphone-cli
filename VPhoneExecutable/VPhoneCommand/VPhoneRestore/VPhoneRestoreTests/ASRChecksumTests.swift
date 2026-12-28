import CryptoKit
import Foundation
import MobileRestoreCore
import Testing

@_silgen_name("sha1")
private func glueSHA1(
    _ message: UnsafePointer<UInt8>,
    _ messageLen: Int,
    _ out: UnsafeMutablePointer<UInt8>
) -> Int32

/// Byte-for-byte parity tests for the CommonCrypto-backed ASR chunk SHA-1 helper.
struct ASRChecksumTests {
    private static let digestSize = Int(VPHONE_ASR_SHA1_DIGEST_SIZE)
    private static let asrChunkSize = 131_072

    private func asrDigest(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Self.digestSize)
        data.withUnsafeBytes { raw in
            let ptr = raw.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!
            vphone_restore_asr_sha1(ptr, raw.count, &digest)
        }
        return Data(digest)
    }

    private func glueDigest(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Self.digestSize)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                _ = glueSHA1(base, raw.count, &digest)
            } else {
                var empty: UInt8 = 0
                _ = glueSHA1(&empty, 0, &digest)
            }
        }
        return Data(digest)
    }

    private func makePayload(length: Int, seed: UInt8 = 0x5A) -> Data {
        var bytes = [UInt8](repeating: 0, count: length)
        for i in 0 ..< length {
            bytes[i] = UInt8(truncatingIfNeeded: (i &* 131) ^ (i >> 7) ^ Int(seed))
        }
        return Data(bytes)
    }

    @Test func `matches libimobiledevice-glue and CryptoKit across chunk boundaries and partial tails`() {
        let lengths = [
            0, 1, 2, 55, 56, 63, 64, 65,
            127, 128, 129, 1023, 1024, 4095, 4096,
            8192, 65_535, 65_536, 131_071, Self.asrChunkSize,
            Self.asrChunkSize + 1, Self.asrChunkSize * 2 + 37,
        ]

        for length in lengths {
            let payload = makePayload(length: length, seed: UInt8(truncatingIfNeeded: length))
            let actual = asrDigest(payload)
            let glue = glueDigest(payload)
            let cryptoKit = Data(Insecure.SHA1.hash(data: payload))

            #expect(actual == glue, "Mismatch vs libimobiledevice-glue for length \(length)")
            #expect(actual == cryptoKit, "Mismatch vs CryptoKit for length \(length)")
        }
    }

    @Test func `matches FIPS 180-4 reference vectors`() {
        let vectors: [(String, String)] = [
            ("", "da39a3ee5e6b4b0d3255bfef95601890afd80709"),
            ("abc", "a9993e364706816aba3e25717850c26c9cd0d89d"),
            ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
             "84983e441c3bd26ebaae4aa1f95129e5e54670f1"),
        ]

        for (input, expectedHex) in vectors {
            let digest = asrDigest(Data(input.utf8))
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            #expect(hex == expectedHex)
        }
    }

    @Test func `appends exact 20-byte digest in place after full and trailing ASR chunks`() {
        let totalSize = Self.asrChunkSize * 2 + 12_345
        let image = makePayload(length: totalSize, seed: 0xC3)
        let sentinel: UInt8 = 0xEE
        var offset = 0

        while offset < totalSize {
            let chunkLen = min(Self.asrChunkSize, totalSize - offset)
            var buffer = [UInt8](repeating: sentinel, count: Self.asrChunkSize + Self.digestSize + 8)
            image.copyBytes(to: &buffer, from: offset ..< (offset + chunkLen))

            buffer.withUnsafeMutableBytes { raw in
                let base = raw.baseAddress!
                let out = base.advanced(by: chunkLen).assumingMemoryBound(to: UInt8.self)
                vphone_restore_asr_sha1(base, chunkLen, out)
            }

            let writtenDigest = Data(buffer[chunkLen ..< (chunkLen + Self.digestSize)])
            let expected = glueDigest(image[offset ..< (offset + chunkLen)])
            #expect(writtenDigest == expected)
            #expect(buffer[chunkLen + Self.digestSize] == sentinel)

            offset += chunkLen
        }
    }
}
