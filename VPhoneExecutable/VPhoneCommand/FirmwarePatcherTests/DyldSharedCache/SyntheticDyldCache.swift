// SyntheticDyldCache.swift — A small dyld shared cache built from what a test needs.
//
// One chunk with a `dyld_cache_header`, an image table, one executable mapping,
// a Mach-O header for each image and real SHA-256 page slots, and the
// `.symbols` file beside it. The finders walk it exactly as they walk Apple's,
// so what they do with a symbol, a string or an image that is not there can be
// tested without a firmware download.

import CryptoKit
@testable import FirmwarePatcher
import Foundation

struct SyntheticDyldCache {
    struct Image: Sendable {
        var installName: String
        /// C strings, one after the other.
        var strings: [String] = []
        /// Local symbols and the code each one names.
        var functions: [(symbol: String, code: Data)] = []
        /// Declares a `__TEXT` segment whose `__text` starts at the first
        /// function, so the header is followed by padding, as in Apple's images.
        var hasTextSegment = false
        /// The whole image, header included, for its address. Replaces the above.
        var contents: (@Sendable (UInt64) throws -> Data)?
    }

    /// SHARED_REGION_BASE_ARM64, where the real cache also starts.
    static let base: UInt64 = 0x1_8000_0000
    static let pageSize = 0x4000
    static let chunkName = "dyld_shared_cache_arm64e"

    /// Each image takes two pages: header and code, then strings.
    private static let imageSize = 2 * pageSize
    private static let codeOffset = 0x400

    var images: [Image]
    /// C strings of the first page, which belongs to no image.
    var strayStrings: [String] = []
    /// C strings of a subcache of their own, where a real cache keeps the class
    /// and selector names dyld looks up, and the protection of its mapping.
    var names: [String] = []
    var namesProtection = 1
    /// The suffix of the chunk's name.
    var architecture = "arm64e"

    /// Where the `index`th function of an image would start if every function
    /// took 0x100 bytes, which is also how they are laid out.
    static func functionAddress(image: Int, index: Int = 0) -> UInt64 {
        base + UInt64(pageSize + image * imageSize + codeOffset + index * 0x100)
    }

    /// Runs `body` over the cache in a folder of its own.
    func withDirectory<Result>(_ body: (URL) throws -> Result) throws -> Result {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-synthetic-dyld-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try write(to: directory)
        return try body(directory)
    }

    func write(to directory: URL) throws {
        let size = Self.pageSize + images.count * Self.imageSize
        var bytes = Data(count: size)
        func put(_ data: Data, at offset: Int) {
            bytes.replaceSubrange(offset ..< offset + data.count, with: data)
        }
        func put32(_ value: Int, at offset: Int) {
            put(Self.little(UInt32(value)), at: offset)
        }
        func put64(_ value: UInt64, at offset: Int) {
            put(Self.little(value), at: offset)
        }

        let mappingOffset = 0x238, imagesOffset = 0x300, pathsOffset = 0x800
        put(Data("dyld_v1  arm64e".utf8), at: 0)
        put32(mappingOffset, at: 0x10)
        put32(1, at: 0x14)
        put64(UInt64(size), at: 0x28) // codeSignatureOffset
        put64(Self.base, at: 0xE0) // sharedRegionStart
        put64(UInt64(size), at: 0xE8) // sharedRegionSize
        put32(imagesOffset, at: 0x1C0)
        put32(images.count, at: 0x1C4)
        put32(0x0100_000C, at: 0x228) // cputype, CPU_TYPE_ARM64
        put32(2, at: 0x22C) // cpusubtype, CPU_SUBTYPE_ARM64E
        put64(Self.base, at: mappingOffset)
        put64(UInt64(size), at: mappingOffset + 8)
        put32(5, at: mappingOffset + 24) // maxProt
        put32(5, at: mappingOffset + 28) // initProt r-x, where C strings live
        put(Self.cStrings(strayStrings), at: 0x2000)

        var symbols: [(name: String, address: UInt64)] = []
        var entries = Data()
        var pathOffset = pathsOffset
        for (index, image) in images.enumerated() {
            let offset = Self.pageSize + index * Self.imageSize
            put64(Self.base + UInt64(offset), at: imagesOffset + index * 32)
            put32(pathOffset, at: imagesOffset + index * 32 + 24)
            let path = Self.cStrings([image.installName])
            put(path, at: pathOffset)
            pathOffset += path.count
            if let contents = image.contents {
                try put(contents(Self.base + UInt64(offset)), at: offset)
                entries += Self.little(UInt64(offset)) + Self.little(UInt32(symbols.count)) + Self.little(UInt32(0))
                continue
            }

            let nameSize = (path.count + 7) & ~7
            put(Self.little(UInt32(0xFEED_FACF)), at: offset)
            put32(0x0100_000C, at: offset + 4) // CPU_TYPE_ARM64
            put32(2, at: offset + 8) // CPU_SUBTYPE_ARM64E
            put32(6, at: offset + 12) // MH_DYLIB
            let segment = image.hasTextSegment ? Self.textSegment(at: Self.base + UInt64(offset)) : Data()
            put32(image.hasTextSegment ? 2 : 1, at: offset + 16)
            put32(segment.count + 24 + nameSize, at: offset + 20)
            put(segment, at: offset + 32)
            let identity = offset + 32 + segment.count
            put32(0xD, at: identity) // LC_ID_DYLIB
            put32(24 + nameSize, at: identity + 4)
            put32(24, at: identity + 8)
            put(path, at: identity + 24)

            entries += Self.little(UInt64(offset))
            entries += Self.little(UInt32(symbols.count))
            entries += Self.little(UInt32(image.functions.count))
            for (position, function) in image.functions.enumerated() {
                let address = Self.functionAddress(image: index, index: position)
                put(function.code, at: Int(address - Self.base))
                symbols.append((function.symbol, address))
            }
            put(Self.cStrings(image.strings), at: offset + Self.pageSize)
        }

        let signature = Self.signature(of: bytes)
        put64(UInt64(signature.count), at: 0x30) // codeSignatureSize
        try (bytes + Self.signature(of: bytes)).write(to: directory.appendingPathComponent("dyld_shared_cache_\(architecture)"))
        try Self.symbolFile(symbols, entries: entries)
            .write(to: directory.appendingPathComponent("dyld_shared_cache_\(architecture).symbols"))
        guard !names.isEmpty else { return }
        try Self.nameChunk(names, at: Self.base + UInt64(size), protection: namesProtection)
            .write(to: directory.appendingPathComponent("dyld_shared_cache_\(architecture).01.dyldreadonly"))
    }

    private static func nameChunk(_ names: [String], at address: UInt64, protection: Int) -> Data {
        var header = Data(count: 0x100)
        func put(_ data: Data, at offset: Int) {
            header.replaceSubrange(offset ..< offset + data.count, with: data)
        }
        let strings = cStrings(names)
        put(Data("dyld_v1  arm64e".utf8), at: 0)
        put(little(UInt32(0x80)), at: 0x10)
        put(little(UInt32(1)), at: 0x14)
        put(little(address), at: 0x80)
        put(little(UInt64(strings.count)), at: 0x88)
        put(little(UInt64(header.count)), at: 0x90)
        put(little(UInt32(protection)), at: 0x98)
        put(little(UInt32(protection)), at: 0x9C)
        return header + strings
    }

    /// LC_SEGMENT_64 for `__TEXT` with the one section `__text`.
    private static func textSegment(at address: UInt64) -> Data {
        func name(_ text: String) -> Data { Data(text.utf8) + Data(count: 16 - text.utf8.count) }
        let code = little(address + UInt64(codeOffset)) + little(UInt64(pageSize - codeOffset))
        var command = little(UInt32(0x19)) + little(UInt32(152)) + name("__TEXT")
        command += little(address) + little(UInt64(imageSize)) + little(UInt64(0)) + little(UInt64(imageSize))
        command += little(UInt32(5)) + little(UInt32(5)) + little(UInt32(1)) + little(UInt32(0))
        command += name("__text") + name("__TEXT") + code
        return command + Data(count: 32) // offset, align, relocations, flags, reserved
    }

    // MARK: - The symbols file

    private static func symbolFile(_ symbols: [(name: String, address: UInt64)], entries: Data) -> Data {
        var table = Data(), names = Data([0])
        for symbol in symbols {
            table += little(UInt32(names.count))
            table += little(UInt32(0))
            table += little(symbol.address)
            names += cStrings([symbol.name])
        }
        var info = Data()
        let tableOffset = 24
        let entriesOffset = tableOffset + table.count
        let namesOffset = entriesOffset + entries.count
        for value in [tableOffset, symbols.count, namesOffset, names.count, entriesOffset, entries.count / 16] {
            info += little(UInt32(value))
        }
        var file = Data(count: 0x200)
        file.replaceSubrange(0 ..< 15, with: Data("dyld_v1  arm64e".utf8))
        file.replaceSubrange(0x48 ..< 0x50, with: little(UInt64(file.count)))
        return file + info + table + entries + names
    }

    // MARK: - The code signature

    private static func signature(of bytes: Data) -> Data {
        let slotCount = bytes.count / pageSize, hashOffset = 0x30
        var directory = Data(count: hashOffset)
        func put(_ value: Int, at offset: Int) {
            directory.replaceSubrange(offset ..< offset + 4, with: big(UInt32(value)))
        }
        put(0xFADE_0C02, at: 0) // CS_CodeDirectory
        put(hashOffset + slotCount * 32, at: 4)
        put(0x0002_0400, at: 8) // version
        put(hashOffset, at: 16)
        put(slotCount, at: 28)
        put(bytes.count, at: 32) // codeLimit
        directory[36] = 32 // hashSize
        directory[37] = 2 // CS_HASHTYPE_SHA256
        directory[39] = 14 // log2(pageSize)
        for page in 0 ..< slotCount {
            directory += Data(SHA256.hash(data: bytes[page * pageSize ..< (page + 1) * pageSize]))
        }
        var blob = Data()
        for value in [0xFADE_0CC0, 20 + directory.count, 1, 0, 20] {
            blob += big(UInt32(value))
        }
        return blob + directory
    }

    // MARK: - Bytes

    private static func cStrings(_ strings: [String]) -> Data {
        strings.reduce(into: Data()) { $0 += Data($1.utf8) + [0] }
    }

    private static func little(_ value: some FixedWidthInteger) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func big(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
