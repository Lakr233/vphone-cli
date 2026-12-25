// KernelImageFixture.swift — A kernelcache reduced to a few functions, strings and pointers.
//
// The words of the functions are keystone 0.9.2 (Homebrew `kstool`, outside this
// repository), assembled function by function at address 0. `pacibsp`, `autibsp`,
// `retab`, `bti` and `braa` are the architecture's own words: keystone 0.9.2 does
// not know them. Calls, tail branches and string addresses depend on where a function
// lands, so the fixture writes them over the `nop`, or for a string the `adr` and `nop`,
// that stand in their place.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct KernelImageFixture {
    static let baseAddress: UInt64 = 0xFFFF_FE00_0700_4000
    private static let strings = 0x1000
    private static let pointers = 0x4000
    private static let code = 0x8000

    private(set) var image: Data
    private var nextString = Self.strings
    private var nextPointer = Self.pointers
    private var nextFunction = Self.code

    /// The free space at the end of the code is zero, where a cave can go.
    init(codeSize: Int = 0x8000) {
        image = Data()
        for word: UInt32 in [0xFEED_FACF, 0x0100_000C, 2, 2, 3, 3 * 72, 0, 0] {
            image.append(ARM64.encodeU32(word))
        }
        func segment(_ name: String, from start: Int, to end: Int, protection: UInt32) {
            image.append(ARM64.encodeU32(0x19) + ARM64.encodeU32(72))
            image.append(Data(name.utf8) + Data(count: 16 - name.utf8.count))
            for value in [Self.baseAddress + UInt64(start), UInt64(end - start), UInt64(start), UInt64(end - start)] {
                withUnsafeBytes(of: value.littleEndian) { image.append(contentsOf: $0) }
            }
            for word: UInt32 in [protection, protection, 0, 0] {
                image.append(ARM64.encodeU32(word))
            }
        }
        segment("__TEXT", from: 0, to: Self.pointers, protection: 1)
        segment("__DATA_CONST", from: Self.pointers, to: Self.code, protection: 3)
        segment("__TEXT_EXEC", from: Self.code, to: Self.code + codeSize, protection: 5)
        image.append(Data(count: Self.code + codeSize - image.count))
    }

    // MARK: - Contents

    mutating func string(_ value: String) -> Int {
        let offset = nextString
        write(Data(value.utf8), at: offset)
        nextString += value.utf8.count + 1
        precondition(nextString <= Self.pointers)
        return offset
    }

    /// Eight-byte values in `__DATA_CONST`.
    mutating func data(_ values: [UInt64]) -> Int {
        let offset = nextPointer
        for value in values {
            withUnsafeBytes(of: value.littleEndian) { write(Data($0), at: nextPointer) }
            nextPointer += 8
        }
        precondition(nextPointer <= Self.code)
        return offset
    }

    /// Append a function. The keys are indices into `words`: `strings` puts an
    /// `ADRP ; ADD` there, for the register the `adr` names, `calls` a `BL` and
    /// `jumps` a `B`.
    @discardableResult
    mutating func function(
        _ words: [UInt32], strings: [Int: Int] = [:], calls: [Int: Int] = [:], jumps: [Int: Int] = [:],
    ) throws -> Int {
        let start = nextFunction
        write(words.reduce(into: Data()) { $0.append(ARM64.encodeU32($1)) }, at: start)
        for (index, string) in strings {
            let at = start + index * 4
            let register = words[index] & 0x1F
            try write(#require(ARM64Encoder.encodeADRP(rd: register, pc: UInt64(at), target: UInt64(string))), at: at)
            try write(
                #require(ARM64Encoder.encodeAddImm12(rd: register, rn: register, imm12: UInt32(string & 0xFFF))), at: at + 4,
            )
        }
        for (index, target) in calls {
            try write(#require(ARM64Encoder.encodeBL(from: start + index * 4, to: target)), at: start + index * 4)
        }
        for (index, target) in jumps {
            try write(#require(ARM64Encoder.encodeB(from: start + index * 4, to: target)), at: start + index * 4)
        }
        nextFunction += words.count * 4
        return start
    }

    mutating func write(_ bytes: Data, at offset: Int) {
        image.replaceSubrange(offset ..< offset + bytes.count, with: bytes)
    }

    func word(at offset: Int) -> UInt32 {
        image.loadLE(UInt32.self, at: offset)
    }

    /// An authenticated chained fixup of a function pointer, as the tables of an
    /// arm64e kernel hold it.
    static func signed(_ target: Int, _ type: UInt16) -> UInt64 {
        1 << 63 | UInt64(type) << 32 | UInt64(target)
    }

    // MARK: - Patchers

    func indexed<Patcher: KernelPatcherBase>(_ patcher: Patcher) -> Patcher {
        patcher.parseMachO()
        patcher.buildADRPIndex()
        patcher.buildBLIndex()
        return patcher
    }

    var customFirmwarePatcher: KernelCustomFirmwarePatcher {
        indexed(KernelCustomFirmwarePatcher(data: image, verbose: false))
    }

    var basePatcher: KernelPatcher {
        indexed(KernelPatcher(data: image, verbose: false))
    }
}
