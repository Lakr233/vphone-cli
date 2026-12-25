@testable import FirmwarePatcher
import Foundation
import Img4tool
import Testing
import VPhonePatchKit

@Suite("LZSS kernelcaches")
struct LZSSKernelcacheTests {
    /// An IM4P as the Apple TV HD's: header, then `packed`.
    private static func image(packed: [UInt8], size: Int, checksum: UInt32) throws -> Data {
        var header = Data("complzss".utf8)
        for value in [checksum, UInt32(size), UInt32(packed.count), 1] {
            withUnsafeBytes(of: value.bigEndian) { header.append(contentsOf: $0) }
        }
        header.append(Data(count: 384 - header.count))
        return try IM4P(fourcc: "krnl", description: "KernelCacheBuilder", payload: header + packed).data
    }

    /// Eight bytes, then three times the last one, then "ab" and a match of the
    /// first four, which the window holds from 0xFEE on.
    private static let text = Data([0xCF, 0xFA, 0xED, 0xFE, 1, 2, 3, 0, 0, 0, 0, 0x61, 0x62, 0xCF, 0xFA, 0xED, 0xFE])
    private static let packed: [UInt8] = [
        0xFF, 0xCF, 0xFA, 0xED, 0xFE, 1, 2, 3, 0,
        0b0000_0110, 0xF5, 0xF0, 0x61, 0x62, 0xEE, 0xF1,
    ]

    @Test func `unpacks literals and matches`() throws {
        let image = try Self.image(packed: Self.packed, size: Self.text.count, checksum: LZSSKernelcache.adler32(Self.text))
        #expect(try LZSSKernelcache.unpack(im4p: image) == Self.text)
        #expect(try IOMobileFramebufferSwapEndKernelSize.payload(of: image) == Self.text)
    }

    @Test func `the checksum is Adler-32`() {
        #expect(LZSSKernelcache.adler32(Data("Wikipedia".utf8)) == 0x11E6_0398)
        #expect(LZSSKernelcache.adler32(Data(repeating: 0xFF, count: 10000)) == Self.plainAdler(Data(repeating: 0xFF, count: 10000)))
    }

    private static func plainAdler(_ data: Data) -> UInt32 {
        let sums = data.reduce((low: 1, high: 0)) { sums, byte in
            let low = (sums.low + Int(byte)) % 65521
            return (low, (sums.high + low) % 65521)
        }
        return UInt32(sums.high << 16 | sums.low)
    }

    @Test func `damaged data is refused`() throws {
        let checksum = LZSSKernelcache.adler32(Self.text)
        for image in try [
            Self.image(packed: Self.packed, size: Self.text.count, checksum: checksum ^ 1),
            Self.image(packed: Array(Self.packed.dropLast()), size: Self.text.count, checksum: checksum),
            Self.image(packed: Self.packed, size: 1 << 30, checksum: checksum),
            Self.image(packed: Self.packed, size: 0, checksum: checksum),
        ] {
            #expect(throws: PatcherError.self) { try LZSSKernelcache.unpack(im4p: image) }
        }
    }

    @Test func `any other payload is left to the library`() throws {
        let image = try IM4P(fourcc: "krnl", description: "", payload: Self.text).data
        #expect(try LZSSKernelcache.unpack(im4p: image) == nil)
        #expect(try IOMobileFramebufferSwapEndKernelSize.payload(of: image) == Self.text)
    }
}
