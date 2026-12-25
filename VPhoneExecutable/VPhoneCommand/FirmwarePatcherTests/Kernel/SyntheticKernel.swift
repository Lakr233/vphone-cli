// SyntheticKernel.swift — A kernel collection small enough to write down.
//
// Functions, strings and data are given by name; `image()` places them and
// resolves the references between them.

import Foundation
import Testing
import VPhonePatchKit

struct SyntheticKernel {
    enum Code {
        case word(UInt32)
        /// ADRP and ADD of the address of something named.
        case address(UInt32, String)
        /// An instruction that names a function or a label of its own function.
        case to(String, (_ from: Int, _ to: Int) -> Data?)
        case label(String)

        var size: Int {
            switch self {
            case .word, .to: 4
            case .address: 8
            case .label: 0
            }
        }

        static func call(_ function: String) -> Code {
            .to(function) { ARM64Encoder.encodeBL(from: $0, to: $1) }
        }

        static func jump(_ target: String) -> Code {
            .to(target) { ARM64Encoder.encodeB(from: $0, to: $1) }
        }

        static func branch(_ condition: ARM64Condition, _ label: String) -> Code {
            .to(label) { ARM64Encoder.encodeBCond(from: $0, to: $1, condition: condition) }
        }

        static func compareBranch(_ register: UInt32, nonzero: Bool, _ label: String) -> Code {
            .to(label) { ARM64Encoder.encodeCompareBranch(nonzero: nonzero, register: register, from: $0, to: $1, width64: true) }
        }

        static func testBranch(_ register: UInt32, bit: UInt32, nonzero: Bool, _ label: String) -> Code {
            .to(label) { ARM64Encoder.encodeTestBitBranch(nonzero: nonzero, register: register, bit: bit, from: $0, to: $1) }
        }
    }

    enum Quad {
        case value(UInt64)
        /// A chained rebase, and one signed with IA and a discriminator.
        case pointer(String)
        case signed(String, UInt16)
    }

    struct Entry<Content> {
        var name: String
        var content: Content
    }

    var strings: [Entry<String>] = []
    /// Sixteen aligned bytes each, read-only like the strings.
    var literals: [Entry<[UInt64]>] = []
    var data: [Entry<[Quad]>] = []
    var functions: [Entry<[Code]>] = []
    /// Free words behind the code, where a cave can go.
    var free = 128

    // MARK: - Editing

    mutating func function(_ name: String, _ code: [Code]) {
        functions.append(Entry(name: name, content: code))
    }

    mutating func edit(_ name: String, _ change: (inout [Code]) throws -> Void) throws {
        let index = try #require(functions.firstIndex { $0.name == name })
        try change(&functions[index].content)
    }

    mutating func replace(in name: String, _ old: UInt32, with new: [Code]) throws {
        try edit(name) { code in
            let index = try #require(code.firstIndex {
                if case .word(old) = $0 {
                    true
                } else {
                    false
                }
            })
            code.replaceSubrange(index ... index, with: new)
        }
    }

    // MARK: - Image

    static let baseVA: UInt64 = 0xFFFF_FE00_0700_4000

    func image() throws -> (data: Data, places: [String: Int]) {
        let names = strings.map(\.name) + literals.map(\.name) + data.map(\.name) + functions.map(\.name)
        try #require(Set(names).count == names.count, "two things have the same name")

        let stringsStart = 0x1000, dataStart = 0x3000, codeStart = 0x4000, end = 0x8000
        var places: [String: Int] = [:]
        var image = Data(count: end)

        var offset = stringsStart
        for string in strings {
            let bytes = Data(string.content.utf8)
            places[string.name] = offset
            image.replaceSubrange(offset ..< offset + bytes.count, with: bytes)
            offset += bytes.count + 1
        }
        for literal in literals {
            offset = (offset + 15) & ~15
            places[literal.name] = offset
            for quad in literal.content {
                withUnsafeBytes(of: quad.littleEndian) { image.replaceSubrange(offset ..< offset + 8, with: $0) }
                offset += 8
            }
        }
        try #require(offset <= dataStart)

        offset = dataStart
        for entry in data {
            places[entry.name] = offset
            offset += entry.content.count * 8
        }
        try #require(offset <= codeStart)

        offset = codeStart
        for function in functions {
            places[function.name] = offset
            offset += function.content.reduce(0) { $0 + $1.size }
        }
        try #require(offset + free * 4 <= end)
        for unused in stride(from: offset + free * 4, to: end, by: 4) {
            image.replaceSubrange(unused ..< unused + 4, with: ARM64.nop)
        }

        for entry in data {
            var place = try #require(places[entry.name])
            for quad in entry.content {
                let value: UInt64
                switch quad {
                case let .value(plain):
                    value = plain
                case let .pointer(name):
                    value = try UInt64(#require(places[name]))
                case let .signed(name, discriminator):
                    let target = try #require(places[name])
                    value = 0x8010 << 48 | UInt64(discriminator) << 32 | UInt64(target)
                }
                withUnsafeBytes(of: value.littleEndian) { image.replaceSubrange(place ..< place + 8, with: $0) }
                place += 8
            }
        }
        for function in functions {
            let start = try #require(places[function.name])
            var names = places
            var place = start
            for code in function.content {
                if case let .label(name) = code {
                    names[name] = place
                }
                place += code.size
            }
            place = start
            for code in function.content {
                let bytes: Data
                switch code {
                case let .word(word):
                    bytes = ARM64.encodeU32(word)
                case let .address(register, name):
                    let target = try #require(names[name], "\(name) is not in the kernel")
                    let page = try #require(ARM64Encoder.encodeADRP(rd: register, pc: UInt64(place), target: UInt64(target)))
                    let offset = try #require(ARM64Encoder.encodeAddImm12(rd: register, rn: register, imm12: UInt32(target & 0xFFF)))
                    bytes = page + offset
                case let .to(name, encode):
                    let target = try #require(names[name], "\(name) is not in the kernel")
                    bytes = try #require(encode(place, target))
                case .label:
                    bytes = Data()
                }
                image.replaceSubrange(place ..< place + bytes.count, with: bytes)
                place += bytes.count
            }
        }

        let header = Self.header(segments: [
            ("__TEXT", 0, dataStart, 1), ("__DATA_CONST", dataStart, codeStart, 3), ("__TEXT_EXEC", codeStart, end, 5),
        ])
        image.replaceSubrange(0 ..< header.count, with: header)
        return (image, places)
    }

    private static func header(segments: [(name: String, start: Int, end: Int, protection: UInt32)]) -> Data {
        var header = Data()
        func append<Value: FixedWidthInteger>(_ values: Value...) {
            for value in values {
                withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
            }
        }
        // MH_MAGIC_64, CPU_TYPE_ARM64, arm64e, MH_FILESET
        append(0xFEED_FACF as UInt32, 0x0100_000C, 2, 12, UInt32(segments.count), UInt32(segments.count * 72), 0, 0)
        for segment in segments {
            append(0x19 as UInt32, 72) // LC_SEGMENT_64
            header.append(Data(segment.name.utf8) + Data(count: 16 - segment.name.utf8.count))
            let size = UInt64(segment.end - segment.start)
            append(baseVA + UInt64(segment.start), size, UInt64(segment.start), size)
            append(segment.protection, segment.protection, 0, 0)
        }
        return header
    }
}
