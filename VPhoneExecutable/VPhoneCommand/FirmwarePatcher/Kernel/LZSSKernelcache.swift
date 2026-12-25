// LZSSKernelcache.swift — The kernelcache of a device that unpacks LZSS.
//
// The IM4P of the Apple TV HD's kernelcache holds a `compressed_kernel_header`
// ("complzss", 384 bytes, big-endian) and the LZSS data. The payload the image4
// library returns for it is wrong: it takes the header to be 376 bytes long.

import Foundation
import VPhonePatchKit

enum LZSSKernelcache {
    private static let signature = Data("complzss".utf8)
    private static let headerSize = 384
    /// The largest kernelcache read so far has 80 MB.
    private static let largestKernelcache = 1 << 28

    /// The kernelcache in an IM4P whose payload starts with the header, or nil when
    /// it does not.
    static func unpack(im4p: Data) throws -> Data? {
        // Before the payload an IM4P has its type, a tag and a short description.
        guard let start = im4p.prefix(0x200).range(of: signature)?.lowerBound,
              im4p.endIndex - start > headerSize
        else { return nil }
        let header = Data(im4p[start ..< start + headerSize])
        func field(_ offset: Int) -> UInt32 { UInt32(bigEndian: header.loadLE(UInt32.self, at: offset)) }
        let size = Int(field(12))
        guard (1 ... largestKernelcache).contains(size) else {
            throw PatcherError.invalidFormat("the kernelcache's LZSS header names a size of \(size) bytes")
        }
        let unpacked = decode(Data(im4p[(start + headerSize)...]), size: size)
        guard unpacked.count == size, adler32(unpacked) == field(8) else {
            throw PatcherError.invalidFormat("the kernelcache's LZSS data does not unpack to what its header names")
        }
        return unpacked
    }

    /// Okumura's LZSS: a window of 4096 bytes, matches of 3 to 18.
    private static func decode(_ packed: Data, size: Int) -> Data {
        var window = [UInt8](repeating: 0x20, count: 4096)
        var position = 4096 - 18
        var output = [UInt8]()
        output.reserveCapacity(size)
        func put(_ byte: UInt8) {
            output.append(byte)
            window[position] = byte
            position = (position + 1) & 4095
        }
        packed.withUnsafeBytes { source in
            var next = 0
            while next < source.count, output.count < size {
                let flags = source[next]
                next += 1
                for bit in 0 ..< 8 where output.count < size {
                    if flags >> bit & 1 == 1 {
                        guard next < source.count else { return }
                        put(source[next])
                        next += 1
                    } else {
                        guard next + 1 < source.count else { return }
                        let match = Int(source[next]) | Int(source[next + 1] & 0xF0) << 4
                        for index in 0 ..< Int(source[next + 1] & 0x0F) + 3 where output.count < size {
                            put(window[(match + index) & 4095])
                        }
                        next += 2
                    }
                }
            }
        }
        return Data(output)
    }

    static func adler32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { bytes in
            var low: UInt32 = 1, high: UInt32 = 0
            // As many as fit before the sums overflow.
            for start in stride(from: 0, to: bytes.count, by: 5552) {
                for index in start ..< min(start + 5552, bytes.count) {
                    low &+= UInt32(bytes[index])
                    high &+= low
                }
                low %= 65521
                high %= 65521
            }
            return high << 16 | low
        }
    }
}
