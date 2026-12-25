// CustomFirmwareJetsamTests.swift — `CustomFirmwareJetsamPatcher`.
//
// The synthetic images below are assembled here in the shape of the function in
// Apple's launchd, so every rule of the reveal, and every refusal, runs without
// firmware. The suite over a real `launchd` needs a pristine one in
// `ipsws/ref_extract/macho_pristine` and skips without it; it checks relations
// between the sites and names no address of any release.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

// MARK: - A synthetic launchd

/// A thin Mach-O with `__text`, `__cstring`, one imported function and
/// `LC_FUNCTION_STARTS`, assembled from labels.
private struct SyntheticLaunchd {
    typealias Encode = (_ pc: Int, _ labels: [String: Int]) throws -> Data

    enum Signing: CaseIterable {
        /// arm64: no pointer authentication.
        case none
        /// arm64e: `pacibsp` and `retab`.
        case returnAddress
        /// arm64e.x1: `pacibsppc` and `retabsppc`.
        case returnAddressAndPC
    }

    /// How the merge learns that an entry is named "Global".
    enum Comparison: CaseIterable {
        /// `strcmp`, 0 for equal names.
        case strcmp
        /// launchd's own helper around it, true for equal names.
        case helper

        func encode(from pc: Int, to target: Int) -> Data? {
            switch self {
            case .strcmp: ARM64Encoder.encodeCompareBranch(nonzero: false, register: 0, from: pc, to: target)
            case .helper: ARM64Encoder.encodeTestBitBranch(nonzero: true, register: 0, bit: 0, from: pc, to: target)
            }
        }
    }

    static let textAddress: UInt64 = 0x1_0000_0000
    static let textOffset = 0x200
    static let stringsOffset = 0x1000
    static let stubOffset = 0x2000
    static let commandsSize = 72 + 3 * 80 + 24 + 80

    var words: [Encode] = []
    var labels: [String: Int] = [:]
    var functions: [Int] = []
    var strings = ["Global", CustomFirmwareJetsamPatcher.failureMessage]
    var hasFunctionStarts = true
    var importedName = "_strcmp"

    var pc: Int {
        Self.textOffset + words.count * 4
    }

    mutating func label(_ name: String) {
        labels[name] = pc
    }

    mutating func function(_ name: String) {
        functions.append(pc)
        label(name)
    }

    mutating func emit(_ bytes: Data) {
        words.append { _, _ in bytes }
    }

    mutating func emit(_ word: UInt32) {
        emit(ARM64.encodeU32(word))
    }

    mutating func branch(to name: String, _ encode: @escaping (Int, Int) -> Data?) {
        words.append { pc, labels in
            let target = try #require(labels[name])
            return try #require(encode(pc, target))
        }
    }

    /// `adrp`/`add` of the `index`th string.
    mutating func string(_ index: Int, into register: UInt32) {
        let offset = strings[..<index].reduce(Self.stringsOffset) { $0 + $1.utf8.count + 1 }
        let address = Self.textAddress + UInt64(offset)
        words.append { pc, _ in
            try #require(ARM64Encoder.encodeADRP(rd: register, pc: Self.textAddress + UInt64(pc), target: address))
        }
        words.append { _, _ in
            try #require(ARM64Encoder.encodeAddImm12(rd: register, rn: register, imm12: UInt32(address & 0xFFF)))
        }
    }

    mutating func prologue(_ signing: Signing) {
        switch signing {
        case .none: break
        case .returnAddress: emit(ARM64.pacibsp)
        case .returnAddressAndPC: emit(0xDAC1_A7FE)
        }
    }

    mutating func epilogue(_ signing: Signing, function name: String) {
        switch signing {
        case .none: emit(ARM64.ret)
        case .returnAddress: emit(ARM64.retab)
        case .returnAddressAndPC:
            // retabsppc <the pacibsppc>: imm16 counts words backwards.
            words.append { pc, labels in
                let start = try #require(labels[name])
                return ARM64.encodeU32(0x5520_001F | UInt32((pc - start) / 4) << 5)
            }
        }
    }

    func wordIndex(of name: String) throws -> Int {
        let offset = try #require(labels[name])
        return (offset - Self.textOffset) / 4
    }

    func build() throws -> Data {
        var text = Data()
        for (index, word) in words.enumerated() {
            try text.append(word(Self.textOffset + index * 4, labels))
        }
        var starts = Data()
        var last = 0
        for start in functions {
            var delta = start - last
            last = start
            repeat {
                let byte = UInt8(delta & 0x7F)
                delta >>= 7
                starts.append(delta == 0 ? byte : byte | 0x80)
            } while delta != 0
        }
        starts.append(0)
        let cstrings = Data(strings.joined(separator: "\0").utf8) + [0]
        let startsOffset = Self.stringsOffset + 0x800
        try #require(Self.textOffset + text.count <= Self.stringsOffset && cstrings.count <= 0x800)

        var image = Data()
        func append(_ values: UInt32...) {
            values.forEach { image.append(ARM64.encodeU32($0)) }
        }
        func append64(_ values: UInt64...) {
            values.forEach { withUnsafeBytes(of: $0.littleEndian) { image.append(contentsOf: $0) } }
        }
        func name(_ value: String) {
            image.append(Data(value.utf8) + Data(repeating: 0, count: 16 - value.utf8.count))
        }
        func section(_ sectionName: String, offset: Int, size: Int, flags: UInt32 = 0, entrySize: UInt32 = 0) {
            name(sectionName)
            name("__TEXT")
            append64(Self.textAddress + UInt64(offset), UInt64(size))
            append(UInt32(offset), 0, 0, 0, flags, 0, entrySize, 0)
        }
        let commands = hasFunctionStarts ? (count: 4, size: Self.commandsSize + 16) : (count: 3, size: Self.commandsSize)
        append(0xFEED_FACF, 0x0100_000C, 0, 2, UInt32(commands.count), UInt32(commands.size), 0, 0)
        append(0x19, 72 + 3 * 80)
        name("__TEXT")
        append64(Self.textAddress, 0x4000, 0, 0x4000)
        append(5, 5, 3, 0)
        section("__text", offset: Self.textOffset, size: text.count)
        section("__cstring", offset: Self.stringsOffset, size: cstrings.count)
        section("__stubs", offset: Self.stubOffset, size: 16, flags: 8, entrySize: 16)
        let symbolOffset = Self.stubOffset + 0x100
        let nameOffset = symbolOffset + 0x100
        let indirectOffset = nameOffset + 0x100
        append(0x02, 24, UInt32(symbolOffset), 1, UInt32(nameOffset), UInt32(importedName.utf8.count + 2))
        append(0x0B, 80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt32(indirectOffset), 1, 0, 0, 0, 0)
        if hasFunctionStarts {
            append(0x26, 16, UInt32(startsOffset), UInt32(starts.count))
        }
        image.append(Data(repeating: 0, count: 0x4000 - image.count))
        // One undefined external symbol, whose name is at index 1.
        image.replaceSubrange(symbolOffset ..< symbolOffset + 5, with: [1, 0, 0, 0, 1])
        image.replaceSubrange(nameOffset + 1 ..< nameOffset + 1 + importedName.utf8.count, with: Data(importedName.utf8))
        image.replaceSubrange(Self.textOffset ..< Self.textOffset + text.count, with: text)
        image.replaceSubrange(Self.stringsOffset ..< Self.stringsOffset + cstrings.count, with: cstrings)
        image.replaceSubrange(startsOffset ..< startsOffset + starts.count, with: starts)
        return image
    }
}

/// What the guard tests, one per encoding a compiler can pick for it.
private enum Guard: CaseIterable {
    case bitClear, bitSet, zero, nonzero, notEqual

    func encode(from pc: Int, to target: Int) -> Data? {
        switch self {
        case .bitClear: ARM64Encoder.encodeTestBitBranch(nonzero: false, register: 9, bit: 2, from: pc, to: target)
        case .bitSet: ARM64Encoder.encodeTestBitBranch(nonzero: true, register: 9, bit: 35, from: pc, to: target)
        case .zero: ARM64Encoder.encodeCompareBranch(nonzero: false, register: 9, from: pc, to: target)
        case .nonzero:
            ARM64Encoder.encodeCompareBranch(nonzero: true, register: 9, from: pc, to: target, width64: true)
        case .notEqual: ARM64Encoder.encodeBCond(from: pc, to: target, condition: .ne)
        }
    }
}

extension SyntheticLaunchd {
    /// The overlay merge as launchd has it: skip "Global", skip values that are
    /// no integer, check the category, merge, return true. The failure block
    /// follows the return. A neighbour in front has a guard of its own into its
    /// own return block, and helpers follow.
    static func overlay(
        signing: Signing = .returnAddress,
        guard check: Guard = .bitClear,
        comparison: Comparison = .strcmp,
        edit: (inout SyntheticLaunchd, _ point: Point) -> Void = { _, _ in },
    ) -> SyntheticLaunchd {
        var image = SyntheticLaunchd()
        image.labels["strcmp"] = stubOffset
        image.function("neighbour")
        image.prologue(signing)
        image.branch(to: "neighbour return") { ARM64Encoder.encodeCompareBranch(nonzero: false, register: 0, from: $0, to: $1) }
        image.emit(ARM64.nop)
        image.label("neighbour return")
        image.emit(ARM64.movW0_1)
        image.epilogue(signing, function: "neighbour")

        image.function("merge entry")
        image.prologue(signing)
        image.emit(ARM64Encoder.encodeMovX(rd: 21, rm: 2))
        image.branch(to: "value") {
            ARM64Encoder.encodeCompareBranch(nonzero: false, register: 1, from: $0, to: $1, width64: true)
        }
        image.string(0, into: 1)
        image.branch(to: comparison == .strcmp ? "strcmp" : "names are equal", ARM64Encoder.encodeBL)
        image.label("Global")
        image.branch(to: "return", comparison.encode)
        image.label("value")
        image.branch(to: "helper", ARM64Encoder.encodeBL)
        image.label("type")
        image.branch(to: "return") { ARM64Encoder.encodeBCond(from: $0, to: $1, condition: .ne) }
        edit(&image, .beforeGuard)
        image.label("guard")
        image.branch(to: "failure", check.encode)
        image.branch(to: "helper", ARM64Encoder.encodeBL)
        edit(&image, .afterMerge)
        image.label("return")
        image.emit(ARM64.movW0_1)
        image.epilogue(signing, function: "merge entry")
        edit(&image, .beforeFailure)
        image.label("failure")
        image.emit(ARM64Encoder.encodeMovX(rd: 8, rm: 20))
        image.label("message")
        image.string(1, into: 0)
        image.branch(to: "helper", ARM64Encoder.encodeBL)

        image.function("helper")
        image.emit(ARM64.ret)
        image.namesAreEqual()
        edit(&image, .end)
        return image
    }

    enum Point { case beforeGuard, afterMerge, beforeFailure, end }

    /// launchd's comparison: true for two nil pointers, false for one, else
    /// `strcmp(a, b) == 0`.
    private mutating func namesAreEqual() {
        function("names are equal")
        emit(0xAA00_03E8) // mov x8, x0
        emit(0xAA01_0009) // orr x9, x0, x1
        emit(0xF100_013F) // cmp x9, #0
        emit(0x1A9F_17E0) // cset w0, eq
        for register: UInt32 in [8, 1] {
            branch(to: "compared") {
                ARM64Encoder.encodeCompareBranch(nonzero: false, register: register, from: $0, to: $1, width64: true)
            }
        }
        emit(0xA9BF_7BFD) // stp x29, x30, [sp, #-0x10]!
        emit(0x9100_03FD) // mov x29, sp
        emit(0xAA08_03E0) // mov x0, x8
        branch(to: "strcmp", ARM64Encoder.encodeBL)
        emit(0x7100_001F) // cmp w0, #0
        label("result")
        emit(0x1A9F_17E0) // cset w0, eq
        emit(0xA8C1_7BFD) // ldp x29, x30, [sp], #0x10
        label("compared")
        emit(ARM64.ret)
    }

    /// The edit of version 3.4.5 and earlier: the first conditional branch to
    /// the return block, the one after the comparison with "Global", without
    /// its condition.
    func withFormerEdit(in data: Data, at check: String = "Global") throws -> Data {
        var data = data
        let offset = try #require(labels[check])
        let target = try #require(labels["return"])
        try data.replaceSubrange(offset ..< offset + 4, with: #require(ARM64Encoder.encodeB(from: offset, to: target)))
        return data
    }
}

// MARK: - The guard

@Suite("launchd jetsam guard — synthetic images")
struct CustomFirmwareJetsamSyntheticTests {
    private static let disassembler = ARM64Disassembler()

    /// The guard gets the return block as its target and keeps its condition.
    /// The "Global" and type checks ahead of it stay as Apple compiled them, so
    /// entries of a loaded category still reach the merge.
    @Test(arguments: SyntheticLaunchd.Signing.allCases)
    private func `only the category check is retargeted`(signing: SyntheticLaunchd.Signing) throws {
        let synthetic = SyntheticLaunchd.overlay(signing: signing)
        let pristine = try synthetic.build()
        var data = pristine
        let outcome = try CustomFirmwareJetsamPatcher.patch(&data)

        let guardOffset = try #require(synthetic.labels["guard"])
        #expect(outcome.verdict == .patched)
        #expect(outcome.gateOffset == guardOffset)
        #expect(outcome.functionOffset == synthetic.labels["merge entry"])
        #expect(outcome.failureOffset == synthetic.labels["failure"])
        #expect(outcome.returnBlockOffset == synthetic.labels["return"])

        let changed = pristine.indices.filter { pristine[$0] != data[$0] }
        #expect(!changed.isEmpty)
        #expect(changed.allSatisfy((guardOffset ..< guardOffset + 4).contains))
        let written = try #require(Self.disassembler.disassembleOne(in: data, at: guardOffset))
        #expect(written.mnemonic == "tbz")
        #expect(written.detail?.operands.first?.reg == .w(9))
        #expect(written.detail?.operands[1].imm == 2)
        #expect(CustomFirmwareJetsamPatcher.branchTarget(written) == synthetic.labels["return"])
    }

    @Test(arguments: Guard.allCases)
    private func `every form of the check keeps its condition`(check: Guard) throws {
        let synthetic = SyntheticLaunchd.overlay(guard: check)
        var data = try synthetic.build()
        let offset = try #require(synthetic.labels["guard"])
        let target = try #require(synthetic.labels["return"])
        try CustomFirmwareJetsamPatcher.patch(&data)
        #expect(Data(data[offset ..< offset + 4]) == check.encode(from: offset, to: target))
    }

    @Test(arguments: SyntheticLaunchd.Signing.allCases)
    private func `a second run changes nothing`(signing: SyntheticLaunchd.Signing) throws {
        var data = try SyntheticLaunchd.overlay(signing: signing).build()
        let first = try CustomFirmwareJetsamPatcher.patch(&data)
        let once = data
        let second = try CustomFirmwareJetsamPatcher.patch(&data)
        #expect(second.verdict == .alreadyPatched)
        #expect(second.gateOffset == first.gateOffset)
        #expect(second.returnBlockOffset == first.returnBlockOffset)
        #expect(second.record == nil)
        #expect(data == once)
    }

    @Test
    func `a dry run writes nothing`() throws {
        let pristine = try SyntheticLaunchd.overlay().build()
        var data = pristine
        let outcome = try CustomFirmwareJetsamPatcher.patch(&data, dryRun: true)
        #expect(outcome.verdict == .wouldPatch)
        #expect(outcome.record?.originalBytes != outcome.record?.patchedBytes)
        #expect(data == pristine)
    }

    // MARK: The edit of earlier versions

    /// The result is byte for byte what a pristine file gives, whether the file
    /// carries the earlier edit alone or with the guard already retargeted.
    @Test(arguments: SyntheticLaunchd.Comparison.allCases, SyntheticLaunchd.Signing.allCases)
    private func `the earlier edit is taken back`(
        comparison: SyntheticLaunchd.Comparison,
        signing: SyntheticLaunchd.Signing,
    ) throws {
        let synthetic = SyntheticLaunchd.overlay(signing: signing, comparison: comparison)
        let pristine = try synthetic.build()
        var expected = pristine
        try CustomFirmwareJetsamPatcher.patch(&expected)

        for start in [pristine, expected] {
            let former = try synthetic.withFormerEdit(in: start)
            var dry = former
            let plan = try CustomFirmwareJetsamPatcher.patch(&dry, dryRun: true)
            #expect(plan.verdict == .wouldPatch)
            #expect(dry == former)

            var data = former
            let outcome = try CustomFirmwareJetsamPatcher.patch(&data)
            #expect(outcome.verdict == .patched)
            #expect(outcome.restored?.fileOffset == synthetic.labels["Global"])
            #expect(outcome.sitesWritten == (start == pristine ? 2 : 1))
            #expect(data == expected)
            #expect(try CustomFirmwareJetsamPatcher.patch(&data).verdict == .alreadyPatched)
        }
    }

    /// Without proof of the original condition the file is refused, and never
    /// passes for patched.
    @Test
    func `an earlier edit whose condition is unknown is refused`() throws {
        func refusesFormerEdit(_ reason: String, _ synthetic: SyntheticLaunchd, at check: String = "Global") throws {
            let pristine = try synthetic.build()
            try refuses(reason, data: synthetic.withFormerEdit(in: pristine, at: check))
            var patched = pristine
            try CustomFirmwareJetsamPatcher.patch(&patched)
            try refuses(reason, data: synthetic.withFormerEdit(in: patched, at: check))
        }
        // Another function than strcmp.
        for comparison in SyntheticLaunchd.Comparison.allCases {
            var synthetic = SyntheticLaunchd.overlay(comparison: comparison)
            synthetic.importedName = "_strcoll"
            try refusesFormerEdit("cannot be recovered", synthetic)
        }
        // A helper that returns true for different names.
        var inverted = SyntheticLaunchd.overlay(comparison: .helper)
        let result = try inverted.wordIndex(of: "result")
        inverted.words[result] = { _, _ in ARM64.encodeU32(0x1A9F_07E0) } // cset w0, ne
        try refusesFormerEdit("cannot be recovered", inverted)
        // The same edit of another check, which leaves code nothing leads to.
        try refusesFormerEdit("not the known one", .overlay(), at: "type")
    }

    /// A jump to the return block that ends a block of its own is Apple's.
    @Test
    func `a jump to the return block is no earlier edit`() throws {
        let synthetic = SyntheticLaunchd.overlay { image, point in
            guard point == .beforeGuard else { return }
            image.branch(to: "guard") { ARM64Encoder.encodeCompareBranch(nonzero: true, register: 3, from: $0, to: $1) }
            image.branch(to: "return", ARM64Encoder.encodeB)
        }
        var data = try synthetic.build()
        let outcome = try CustomFirmwareJetsamPatcher.patch(&data)
        #expect(outcome.gateOffset == synthetic.labels["guard"])
        #expect(outcome.restored == nil)
        #expect(outcome.sitesWritten == 1)
    }

    // MARK: Refusals

    private func refuses(_ reason: String, _ synthetic: SyntheticLaunchd) throws {
        try refuses(reason, data: synthetic.build())
    }

    private func refuses(_ reason: String, data pristine: Data) throws {
        var data = pristine
        let error = #expect(throws: PatcherError.self) { try CustomFirmwareJetsamPatcher.patch(&data) }
        let text = String(describing: error)
        #expect(text.contains(reason), "\(text)")
        #expect(data == pristine)
    }

    @Test
    func `a missing or repeated message is refused`() throws {
        var synthetic = SyntheticLaunchd.overlay()
        synthetic.strings[1] = "invalid jetsam property category type: 0x%x"
        try refuses("0 strings", synthetic)
        // Another string that only ends like the message is not the message.
        synthetic.strings[1] = "the " + CustomFirmwareJetsamPatcher.failureMessage
        try refuses("0 strings", synthetic)
        synthetic = .overlay()
        synthetic.strings.append(CustomFirmwareJetsamPatcher.failureMessage)
        try refuses("2 strings", synthetic)
    }

    @Test
    func `a message used never or twice is refused`() throws {
        try refuses("2 references", .overlay { image, point in
            guard point == .end else { return }
            image.string(1, into: 0)
            image.emit(ARM64.ret)
        })
        var unused = SyntheticLaunchd.overlay()
        let index = try unused.wordIndex(of: "message")
        unused.words[index] = { _, _ in ARM64.nop }
        try refuses("0 references", unused)
    }

    @Test
    func `an image without function starts is refused`() throws {
        var synthetic = SyntheticLaunchd.overlay()
        synthetic.hasFunctionStarts = false
        try refuses("LC_FUNCTION_STARTS", synthetic)
    }

    @Test
    func `a second way into the failure block is refused`() throws {
        try refuses("found 2 branches", .overlay { image, point in
            guard point == .beforeGuard else { return }
            image.branch(to: "failure") { ARM64Encoder.encodeCompareBranch(nonzero: true, register: 3, from: $0, to: $1) }
        })
        try refuses("without a branch", .overlay { image, point in
            guard point == .beforeFailure else { return }
            image.emit(ARM64.nop)
        })
    }

    @Test
    func `an unguarded failure block is refused`() throws {
        var synthetic = SyntheticLaunchd.overlay()
        let index = try synthetic.wordIndex(of: "guard")
        let target = try #require(synthetic.labels["failure"])
        synthetic.words[index] = { pc, _ in try #require(ARM64Encoder.encodeB(from: pc, to: target)) }
        try refuses("an unconditional one", synthetic)
    }

    /// With a computed jump in the function, a block nothing branches to may
    /// still be reached, so it is no proof of an earlier run.
    @Test
    func `a computed jump is no proof of an earlier run`() throws {
        var synthetic = SyntheticLaunchd.overlay { image, point in
            guard point == .afterMerge else { return }
            image.emit(0xD61F_0100) // br x8
        }
        let index = try synthetic.wordIndex(of: "guard")
        synthetic.words[index] = { _, _ in ARM64.nop }
        try refuses("no branch reaches", synthetic)
    }

    @Test
    func `an unclear way to pass over an entry is refused`() throws {
        // Two blocks that return true.
        try refuses("2 blocks", .overlay { image, point in
            if point == .beforeGuard {
                image.branch(to: "other") { ARM64Encoder.encodeCompareBranch(nonzero: true, register: 3, from: $0, to: $1) }
            } else if point == .beforeFailure {
                image.label("other")
                image.emit(ARM64.movW0_1)
                image.emit(ARM64.retab)
            }
        })
        // One block that returns false, which would end the merge.
        var stops = SyntheticLaunchd.overlay()
        let index = try stops.wordIndex(of: "return")
        stops.words[index] = { _, _ in ARM64.movW0_0 }
        try refuses("0 blocks", stops)
    }

    @Test
    func `a truncated function start table yields nothing`() throws {
        var data = try SyntheticLaunchd.overlay().build()
        #expect(MachOParser.functionStarts(from: data).count == 4)
        let command = 32 + SyntheticLaunchd.commandsSize
        data.replaceSubrange(command + 8 ..< command + 12, with: ARM64.encodeU32(.max))
        #expect(MachOParser.functionStarts(from: data).isEmpty)
        #expect(MachOParser.functionStarts(from: Data()).isEmpty)
    }
}

// MARK: - A real launchd

enum JetsamFixture {
    static let pristineLaunchd = URL(filePath: #filePath)
        .deletingLastPathComponent() // CustomFirmware
        .deletingLastPathComponent() // FirmwarePatcherTests
        .deletingLastPathComponent() // VPhoneCommand
        .deletingLastPathComponent() // VPhoneExecutable
        .deletingLastPathComponent() // <root>
        .appending(path: "ipsws/ref_extract/macho_pristine/launchd")

    static var hasLaunchd: Bool {
        FileManager.default.fileExists(atPath: pristineLaunchd.path)
    }

    static func codesignVerifies(_ data: Data) throws -> Bool {
        let file = FileManager.default.temporaryDirectory.appending(path: "launchd-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/codesign")
        process.arguments = ["-v", file.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

@Suite("launchd jetsam guard — a real launchd", .enabled(if: JetsamFixture.hasLaunchd))
struct CustomFirmwareJetsamRealImageTests {
    @Test
    func `the guard leads to the message and then to the return`() throws {
        let pristine = try Data(contentsOf: JetsamFixture.pristineLaunchd)
        let site = try CustomFirmwareJetsamPatcher.locate(in: .init(data: pristine))
        #expect(!site.isAlreadyPatched)
        #expect((site.functionOffset ..< site.failureOffset).contains(site.gateOffset))
        #expect((site.failureOffset ... site.failureOffset + 32).contains(site.xrefOffset))

        var data = pristine
        #expect(try CustomFirmwareJetsamPatcher.patch(&data).gateOffset == site.gateOffset)
        let site2 = try CustomFirmwareJetsamPatcher.locate(in: .init(data: data))
        #expect(site2.isAlreadyPatched)
        #expect(site2.gateOffset == site.gateOffset)
    }

    /// The default leaves the signature to the caller; `reattest` leaves a
    /// binary `codesign` accepts.
    @Test
    func `only a reattested binary verifies`() throws {
        var stale = try Data(contentsOf: JetsamFixture.pristineLaunchd)
        var fresh = stale
        #expect(try CustomFirmwareJetsamPatcher.patch(&stale).rehashes.isEmpty)
        #expect(try !JetsamFixture.codesignVerifies(stale))
        #expect(try CustomFirmwareJetsamPatcher.patch(&fresh, reattest: true).rehashes.count == 1)
        #expect(try JetsamFixture.codesignVerifies(fresh))
    }
}

// MARK: - Decoders and encoders

@Suite("launchd jetsam guard — instruction decoding")
struct CustomFirmwareJetsamDecodeTests {
    /// `ADD Xd, Xn, #imm12, LSL #0` only — an `LSL #12` form or a
    /// shifted-register add would make the xref land on the wrong string.
    @Test
    func `add immediate predicate rejects the neighbours`() throws {
        let disassembler = ARM64Disassembler()
        // The real thing: the ADD half of the string xref, straight out of the
        // project encoder rather than typed in.
        let addImm = try #require(ARM64Encoder.encodeAddImm12(rd: 0, rn: 0, imm12: 0xA09))
        let decoded = try #require(disassembler.disassembleOne(addImm, at: 0))
        #expect(decoded.mnemonic == "add")
        #expect(CustomFirmwareJetsamPatcher.isAddImm64(addImm.loadLE(UInt32.self, at: 0)))

        // And the neighbours it must not accept.
        #expect(!CustomFirmwareJetsamPatcher.isAddImm64(0x9140_0000)) // add x0, x0, #0, lsl #12
        #expect(!CustomFirmwareJetsamPatcher.isAddImm64(0x1100_0000)) // add w0, w0, #0 (32-bit)
        #expect(!CustomFirmwareJetsamPatcher.isAddImm64(0x8B08_1534)) // add x20, x9, x8, lsl #5
        #expect(!CustomFirmwareJetsamPatcher.isAddImm64(0xD100_0000)) // sub x0, x0, #0
    }

    /// `adrpPage` against Capstone, which resolves the page for us. The inputs
    /// come from `ARM64Encoder.encodeADRP`, so nothing here is a typed-in word.
    @Test
    func `adrp page agrees with capstone`() throws {
        let disassembler = ARM64Disassembler()
        for (pc, target) in [
            (UInt64(0x1_0000_FB0C), UInt64(0x1_0006_5A09)), // forward
            (UInt64(0x1_0000_0000), UInt64(0x1_0000_0FFF)), // same page
            (UInt64(0x1_0005_0000), UInt64(0x1_0000_1234)), // backward
        ] {
            let encoded = try #require(ARM64Encoder.encodeADRP(rd: 0, pc: pc, target: target))
            let insn = try #require(disassembler.disassembleOne(encoded, at: pc))
            let operands = try #require(insn.detail?.operands)
            #expect(insn.mnemonic == "adrp")
            #expect(operands.count >= 2 && operands[1].type == .immediate)
            let word = encoded.loadLE(UInt32.self, at: 0)
            #expect(CustomFirmwareJetsamPatcher.adrpPage(word, at: pc) == UInt64(operands[1].imm))
            #expect(CustomFirmwareJetsamPatcher.adrpPage(word, at: pc) == target & ~0xFFF)
        }
    }

    /// The return-block probe rests entirely on two questions — "does this
    /// return?" and "does control leave here?" — and both are answered from
    /// Capstone's instruction groups. Pinned against real decodes, because a
    /// mnemonic prefix gets each of the last three rows below wrong: `brk` is
    /// not a branch, and a conditional branch falls through.
    @Test
    func `block boundaries come from capstone groups`() throws {
        let disassembler = ARM64Disassembler()
        func decode(_ bytes: Data) throws -> ARM64Instruction {
            try #require(disassembler.disassembleOne(bytes, at: 0))
        }

        // Returns, from the project's own pre-encoded constants.
        for bytes in [ARM64.ret, ARM64.retaa, ARM64.retab] {
            let insn = try decode(bytes)
            #expect(CustomFirmwareJetsamPatcher.isReturn(insn))
        }

        // Control leaves: an unconditional relative jump and a relative call,
        // both straight out of `ARM64Encoder`.
        for bytes in try [
            #require(ARM64Encoder.encodeB(from: 0, to: 8)),
            #require(ARM64Encoder.encodeBL(from: 0, to: 8)),
        ] {
            let insn = try decode(bytes)
            #expect(CustomFirmwareJetsamPatcher.leavesBlock(insn))
            #expect(!CustomFirmwareJetsamPatcher.isReturn(insn))
        }

        // The register-indirect forms, and the breakpoint that a `hasPrefix("br")`
        // test would have mistaken for one. No encoder writes these — no patch
        // emits them — so the words come from the ISA field layout and every
        // claim about them is checked against Capstone's decode.
        let indirect: [(UInt32, String, Bool)] = [
            (0xD61F_0000, "br", true), // br x0
            (0xD63F_0000, "blr", true), // blr x0
            (0xD420_0000, "brk", false), // brk #0 — an exception, not a branch
        ]
        for (word, mnemonic, ends) in indirect {
            let insn = try decode(ARM64.encodeU32(word))
            #expect(insn.mnemonic == mnemonic)
            #expect(CustomFirmwareJetsamPatcher.leavesBlock(insn) == ends)
            #expect(!CustomFirmwareJetsamPatcher.isReturn(insn))
        }

        // Conditional branches fall through, so they end nothing — this is what
        // lets a `b.cond` sit inside the return block being probed.
        let conditional: [UInt32] = [
            0x5400_0000 | (2 << 5), // b.eq #8
            0x3400_0000 | (2 << 5), // cbz w0, #8
            0x3600_0000 | (2 << 5), // tbz w0, #0, #8
        ]
        for word in conditional {
            let insn = try decode(ARM64.encodeU32(word))
            #expect(CustomFirmwareJetsamPatcher.conditionalBranchMnemonics.contains(insn.mnemonic))
            #expect(!CustomFirmwareJetsamPatcher.leavesBlock(insn))
            #expect(!CustomFirmwareJetsamPatcher.isReturn(insn))
        }
    }

    /// `cbz`/`tbz` put the target last; reading the last immediate is what
    /// keeps one code path covering all of them.
    @Test
    func `branch target reads the last immediate`() throws {
        let disassembler = ARM64Disassembler()

        // tbz w8, #1, #8 — three operands, target last, from the encoder.
        let tbz = try #require(ARM64Encoder.encodeTestBitBranch(
            nonzero: false,
            register: 8,
            bit: 1,
            from: 0,
            to: 8,
        ))
        let tbzInsn = try #require(disassembler.disassembleOne(tbz, at: 0))
        #expect(tbzInsn.mnemonic == "tbz")
        #expect(CustomFirmwareJetsamPatcher.branchTarget(tbzInsn) == 8)

        // cbz w0, #8 and b.eq #8 — two and one operand. Neither has an encoder
        // in `ARM64Encoder` (no patch writes one), so the words are built here
        // from the ISA field layout and checked against Capstone's decode.
        let cbz: UInt32 = 0x3400_0000 | (2 << 5) // imm19 = 8 / 4
        let beq: UInt32 = 0x5400_0000 | (2 << 5) // imm19 = 8 / 4, cond = EQ
        for word in [cbz, beq] {
            let insn = try #require(disassembler.disassembleOne(ARM64.encodeU32(word), at: 0))
            #expect(CustomFirmwareJetsamPatcher.conditionalBranchMnemonics.contains(insn.mnemonic))
            #expect(CustomFirmwareJetsamPatcher.branchTarget(insn) == 8)
        }
    }
}
