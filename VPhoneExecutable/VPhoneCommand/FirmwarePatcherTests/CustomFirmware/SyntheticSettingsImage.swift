// SyntheticSettingsImage.swift — A small Mach-O with the parts the Settings row finders read.
//
// Swift conformances whose witnesses call a provider with the Optional check,
// a Game Center row built from a named import, function starts and symbol
// tables. File offsets equal the distance from the base, so the same bytes can
// stand alone as Preferences or be one image of a shared cache.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct SyntheticSettingsImage: Sendable {
    static let rootProviders = [
        "PrimaryAppleAccountListItemProvider", "iCloudListItemProvider",
        "WalletAndApplePayOrPaymentAndContactlessListItemProvider",
    ]

    var installName = "/Applications/Preferences.app/Preferences"
    var providers = Self.rootProviders
    /// How often each provider's function has the Optional check.
    var checks = 1
    var gameCenterImport = "_MCFeatureGameCenterAllowed"

    private static let text = 0x800, protocols = 0x2000, conformances = 0x2100, types = 0x2300, names = 0x2400
    private static let got = 0x4000, linkEdit = 0x5000, size = 0x6000

    func data(at base: UInt64) throws -> Data {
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
        func relative(from offset: Int, to target: Int) {
            put32(target - offset, at: offset)
        }
        func call(from: Int, to: Int) throws -> Data {
            try #require(ARM64Encoder.encodeBL(from: from, to: to))
        }

        // Code: one release function, then a wrapper and a body for each provider.
        var functions = [Self.text]
        put(ARM64.ret, at: Self.text)
        for (index, name) in providers.enumerated() {
            let wrapper = Self.text + 0x100 + index * 0x200, body = wrapper + 0x40
            functions += [wrapper, body]
            try put(call(from: wrapper, to: body) + ARM64.ret, at: wrapper)
            var code = ARM64.pacibsp
            for _ in 0 ..< checks {
                let branch = body + code.count + 8
                code += ARM64.encodeU32(0xD73F_0909) // blraa x8, x9
                code += ARM64.encodeU32(0x7100_041F) // cmp w0, #1
                code += try #require(ARM64Encoder.encodeBCond(from: branch, to: branch + 12, condition: .ne))
                code += try call(from: branch + 4, to: Self.text)
                code += try #require(ARM64Encoder.encodeB(from: branch + 8, to: branch + 16))
                code += ARM64.nop
            }
            put(code + ARM64.nop + ARM64.retab, at: body)

            let conformance = Self.conformances + index * 0x40, type = Self.types + index * 0x10
            let nameOffset = Self.names + index * 0x80
            relative(from: Self.protocols + index * 4, to: conformance)
            relative(from: conformance + 4, to: type)
            put32(0x10000, at: conformance + 12) // resilient witnesses
            put32(1, at: conformance + 16)
            relative(from: conformance + 24, to: wrapper)
            relative(from: type + 8, to: nameOffset)
            put(Data(name.utf8), at: nameOffset)
        }
        let row = Self.text + 0x1000
        functions.append(row)
        var code = ARM64.pacibsp + ARM64.nop
        code += ARM64.encodeU32(0x3900_0268) // strb w8, [x19]
        code += ARM64.encodeU32(0xAA13_03E0) // mov x0, x19
        code += ARM64.nop
        code += try #require(ARM64Encoder.encodeMovzW(rd: 2, imm16: 8))
        code += try call(from: row + code.count, to: Self.text)
        code += ARM64.nop
        code += try #require(ARM64Encoder.encodeADRP(rd: 8, pc: base + UInt64(row + code.count), target: base + UInt64(Self.got)))
        code += ARM64.encodeU32(0xF940_0108) // ldr x8, [x8]
        put(code + ARM64.retab, at: row)
        functions.append(row + 0x100)

        // __LINKEDIT: function starts, one symbol, its indirect entry, strings.
        var starts = Data(), last = 0
        for function in functions.sorted() {
            var delta = function - last
            last = function
            repeat {
                let low = UInt8(delta & 0x7F)
                delta >>= 7
                starts.append(delta == 0 ? low : low | 0x80)
            } while delta != 0
        }
        starts.append(0)
        put(starts, at: Self.linkEdit)
        put32(1, at: Self.linkEdit + 0x100) // nlist: string index 1
        put(Data(gameCenterImport.utf8), at: Self.linkEdit + 0x301)

        // The header.
        let path = Data(installName.utf8) + [0], pathSize = (path.count + 7) & ~7
        var command = 32, commands = 0
        func add(_ kind: Int, size: Int) -> Int {
            defer { command += size; commands += 1 }
            put32(kind, at: command)
            put32(size, at: command + 4)
            return command
        }
        func segment(_ name: String, at offset: Int, size: Int, sections: [(name: String, offset: Int, size: Int, type: Int)] = []) {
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
            }
        }
        segment("__TEXT", at: 0, size: Self.got, sections: [
            ("__text", Self.text, row + 0x100 - Self.text, 0), ("__swift5_proto", Self.protocols, providers.count * 4, 0),
        ])
        segment("__DATA_CONST", at: Self.got, size: Self.linkEdit - Self.got, sections: [("__got", Self.got, 8, 6)])
        segment("__LINKEDIT", at: Self.linkEdit, size: Self.size - Self.linkEdit)
        let identity = add(0xD, size: 24 + pathSize)
        put32(24, at: identity + 8)
        put(path, at: identity + 24)
        let functionStarts = add(0x26, size: 16)
        put32(Self.linkEdit, at: functionStarts + 8)
        put32(starts.count, at: functionStarts + 12)
        let symbols = add(0x2, size: 24)
        for (index, value) in [Self.linkEdit + 0x100, 1, Self.linkEdit + 0x300, 0x100].enumerated() {
            put32(value, at: symbols + 8 + index * 4)
        }
        let dynamic = add(0xB, size: 80)
        put32(Self.linkEdit + 0x200, at: dynamic + 56)
        put32(1, at: dynamic + 60)
        try #require(command <= Self.text)
        put32(0xFEED_FACF, at: 0)
        put32(0x0100_000C, at: 4)
        put32(2, at: 8)
        put32(6, at: 12)
        put32(commands, at: 16)
        put32(command - 32, at: 20)
        return image
    }
}
