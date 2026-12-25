// SyntheticProgram.swift — A small signed Mach-O built from what a test needs.
//
// One function in __text, imports behind __stubs, C strings with a CFString
// constant for each, constants, symbols and a SHA-256 code directory. File
// offsets equal the distance from the base, so the same bytes can stand alone
// as a program or be one image of a synthetic shared cache.

import CryptoKit
@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct SyntheticProgram: Sendable {
    /// Where the parts of a program built at `base` are.
    struct Layout {
        let base: UInt64
        fileprivate let stringOffsets: [String: Int]
        fileprivate let importIndices: [String: Int]

        var text: UInt64 { base + UInt64(SyntheticProgram.text) }

        func stub(_ name: String) throws -> UInt64 {
            try base + UInt64(SyntheticProgram.stubs + #require(importIndices[name]) * 12)
        }

        func constantString(_ text: String) throws -> UInt64 {
            let index = try #require(stringOffsets.keys.sorted().firstIndex(of: text))
            return base + UInt64(SyntheticProgram.constantStrings + index * 32)
        }

        /// `bl <import>` at the `index`th instruction of the text.
        func call(_ name: String, at index: Int) throws -> Data {
            try #require(ARM64Encoder.encodeBL(from: Int(text) + index * 4, to: Int(stub(name))))
        }

        /// `adrp`/`add` of a CFString constant into x2, at the `index`th instruction.
        func load(_ string: String, at index: Int) throws -> Data {
            let target = try constantString(string)
            return try #require(ARM64Encoder.encodeADRP(rd: 2, pc: text + UInt64(index * 4), target: target))
                + #require(ARM64Encoder.encodeAddImm12(rd: 2, rn: 2, imm12: UInt32(target & 0xFFF)))
        }
    }

    static let codeLimit = 0x7000, size = 0x8000
    fileprivate static let text = 0x1000, stubs = 0x2000, strings = 0x2400, constants = 0x3000
    fileprivate static let constantStrings = 0x4000
    private static let linkEdit = 0x5000, indirect = 0x5800, names = 0x6000
    private static let signature = 0x7000, hashes = signature + 0x100

    var imports: [String] = []
    var strings: [String] = []
    var constants = Data()
    /// Defined symbols, by the index of the instruction each one names.
    var functions: [(name: String, index: Int)] = []
    /// A rebase holds its target's distance from the base, or its address.
    var pointersAreOffsets = true
    var code: @Sendable (Layout) throws -> Data

    /// The slot of the page that holds the text.
    static let textHash = hashes + text / 0x1000 * 32 ..< hashes + text / 0x1000 * 32 + 32

    func data(at base: UInt64 = 0x1_0000_0000) throws -> Data {
        var image = Data(count: Self.size)
        func put(_ bytes: Data, at offset: Int) {
            image.replaceSubrange(offset ..< offset + bytes.count, with: bytes)
        }
        func put32(_ value: Int, at offset: Int) {
            put(ARM64.encodeU32(UInt32(truncatingIfNeeded: value)), at: offset)
        }
        func put64(_ value: UInt64, at offset: Int) {
            put(withUnsafeBytes(of: value.littleEndian) { Data($0) }, at: offset)
        }
        func big(_ value: Int, at offset: Int) {
            put(withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }, at: offset)
        }

        var stringOffsets: [String: Int] = [:], next = Self.strings + 1
        for string in strings {
            stringOffsets[string] = next
            put(Data(string.utf8), at: next)
            next += string.utf8.count + 1
        }
        try #require(next <= Self.constants && constants.count <= Self.constantStrings - Self.constants)
        for (index, string) in stringOffsets.keys.sorted().enumerated() {
            let record = Self.constantStrings + index * 32
            try put64(UInt64(#require(stringOffsets[string])) + (pointersAreOffsets ? 0 : base), at: record + 16)
            put64(UInt64(string.utf8.count), at: record + 24)
        }
        put(constants, at: Self.constants)
        let layout = Layout(
            base: base, stringOffsets: stringOffsets,
            importIndices: Dictionary(uniqueKeysWithValues: imports.enumerated().map { ($1, $0) }),
        )
        let text = try code(layout)
        try #require(text.count <= Self.stubs - Self.text)
        put(text, at: Self.text)

        // Symbols: the imports first, so that an indirect entry is its index.
        var name = 1
        for (index, symbol) in (imports.map { ($0, nil) } + functions.map { ($0.name, $0.index) } as [(String, Int?)]).enumerated() {
            let entry = Self.linkEdit + index * 16
            put32(name, at: entry)
            if let instruction = symbol.1 {
                image[entry + 4] = 0x0E
                image[entry + 5] = 1
                put64(base + UInt64(Self.text + instruction * 4), at: entry + 8)
            } else {
                image[entry + 4] = 0x01
                put32(index, at: Self.indirect + index * 4)
            }
            put(Data(symbol.0.utf8), at: Self.names + name)
            name += symbol.0.utf8.count + 1
        }

        var command = 32, commands = 0
        func add(_ kind: Int, size: Int) -> Int {
            defer { command += size; commands += 1 }
            put32(kind, at: command)
            put32(size, at: command + 4)
            return command
        }
        func segment(_ name: String, at offset: Int, size: Int, sections: [(name: String, offset: Int, size: Int, type: Int, entry: Int)]) {
            let start = add(0x19, size: 72 + sections.count * 80)
            put(Data(name.utf8), at: start + 8)
            put64(base + UInt64(offset), at: start + 24)
            put64(UInt64(size), at: start + 32)
            put64(UInt64(offset), at: start + 40)
            put64(UInt64(size), at: start + 48)
            put32(sections.count, at: start + 64)
            for (index, section) in sections.enumerated() {
                let entry = start + 72 + index * 80
                put(Data(section.name.utf8), at: entry)
                put(Data(name.utf8), at: entry + 16)
                put64(base + UInt64(section.offset), at: entry + 32)
                put64(UInt64(section.size), at: entry + 40)
                put32(section.offset, at: entry + 48)
                put32(section.type, at: entry + 64)
                put32(section.entry, at: entry + 72)
            }
        }
        segment("__TEXT", at: 0, size: Self.constantStrings, sections: [
            ("__text", Self.text, text.count, 0, 0), ("__stubs", Self.stubs, imports.count * 12, 8, 12),
            ("__cstring", Self.strings, next - Self.strings, 2, 0), ("__const", Self.constants, constants.count, 0, 0),
        ])
        segment("__DATA_CONST", at: Self.constantStrings, size: 0x1000, sections: [
            ("__cfstring", Self.constantStrings, strings.count * 32, 0, 0),
        ])
        segment("__LINKEDIT", at: Self.linkEdit, size: Self.size - Self.linkEdit, sections: [])
        let symbols = add(0x2, size: 24)
        for (index, value) in [Self.linkEdit, imports.count + functions.count, Self.names, 0x800].enumerated() {
            put32(value, at: symbols + 8 + index * 4)
        }
        let dynamic = add(0xB, size: 80)
        put32(Self.indirect, at: dynamic + 56)
        put32(imports.count, at: dynamic + 60)
        let signature = add(0x1D, size: 16)
        put32(Self.signature, at: signature + 8)
        put32(Self.size - Self.signature, at: signature + 12)
        put32(0xFEED_FACF, at: 0)
        put32(0x0100_000C, at: 4)
        put32(2, at: 8)
        put32(2, at: 12)
        put32(commands, at: 16)
        put32(command - 32, at: 20)

        // A signature with one SHA-256 code directory over 4 KB pages.
        let pages = Self.codeLimit / 0x1000, directory = Self.signature + 0x20
        for (offset, value) in [(0, 0xFADE_0CC0), (4, 0x400), (8, 1), (12, 0), (16, 0x20)] {
            big(value, at: Self.signature + offset)
        }
        for (offset, value) in [
            (0, 0xFADE_0C02), (4, Self.hashes - directory + pages * 32), (8, 0x20001),
            (16, Self.hashes - directory), (20, 44), (28, pages), (32, Self.codeLimit),
        ] { big(value, at: directory + offset) }
        put(Data([32, 2, 0, 12]), at: directory + 36)
        put(Data("com.example.program".utf8), at: directory + 44)
        for page in 0 ..< pages {
            let bytes = image.subdata(in: page * 0x1000 ..< (page + 1) * 0x1000)
            put(Data(SHA256.hash(data: bytes)), at: Self.hashes + page * 32)
        }
        return image
    }
}
