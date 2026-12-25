@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("Kernel ARM64E_X1 exception port")
struct KernelX1ExceptionPortTests {
    // MARK: - Synthetic kernel

    static let anchor = "com.apple.security.only-one-exception-port"
    static let textStart = 0x1000
    static let accept = textStart + 0x0C
    static let site = textStart + 0x14
    static let nextFunction = textStart + 0x100
    /// `pacibsppc`, read off iOS 27.1's VirtualAudio (see CustomFirmwareVirtualAudioTests).
    static let pacibsppc: UInt32 = 0xDAC1_A7FE

    /// One `__TEXT_EXEC` segment holding the validator and the function after it:
    ///
    ///     +0x00  pacibsp
    ///     +0x04  adrp x8, anchor@page ; add x8, x8, anchor@pageoff
    ///     +0x0c  accept: mov w0, #0 ; retab
    ///     +0x14  cbnz w8, <siteTarget> ; mov w0, #0x11 ; retab
    ///     +0x20  (duplicate) cbnz w9, accept ; mov w0, #0x11 ; retab
    ///     +0x100 <nextPrologue> ; mov w0, #0 ; cbnz w8, .-4 ; mov w0, #0x11 ; retab
    static func kernel(siteTarget: Int = accept, duplicate: Bool = false, nextPrologue: UInt32 = pacibsppc) throws -> Data {
        let textSize = 0x1000
        let stringOffset = textStart + textSize + 0x100
        var bytes = [UInt8](repeating: 0, count: stringOffset + 0x100)

        func put(_ data: Data?, at offset: Int) throws {
            let data = try #require(data)
            bytes.replaceSubrange(offset ..< offset + data.count, with: data)
        }
        func put(_ word: UInt32, at offset: Int) throws { try put(ARM64.encodeU32(word), at: offset) }

        var header = Data()
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
        func append64(_ value: UInt64) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
        for value: UInt32 in [0xFEED_FACF, 0x0100_000C, 2, 2, 1, 72, 0, 0, 0x19, 72] { append32(value) }
        var segname = Data("__TEXT_EXEC".utf8)
        segname.append(contentsOf: [UInt8](repeating: 0, count: 16 - segname.count))
        header.append(segname)
        append64(0xFFFF_FE00_0700_4000 + UInt64(textStart))
        append64(UInt64(textSize))
        append64(UInt64(textStart))
        append64(UInt64(textSize))
        for value: UInt32 in [5, 5, 0, 0] { append32(value) }
        try put(header, at: 0)

        let mov0 = ARM64Encoder.encodeMovzW(rd: 0, imm16: 0)
        let movInvalidRight = ARM64Encoder.encodeMovzW(rd: 0, imm16: 0x11)
        try put(ARM64.pacibspU32, at: textStart)
        try put(ARM64Encoder.encodeADRP(rd: 8, pc: UInt64(textStart + 4), target: UInt64(stringOffset)), at: textStart + 4)
        try put(ARM64Encoder.encodeAddImm12(rd: 8, rn: 8, imm12: UInt32(stringOffset & 0xFFF)), at: textStart + 8)
        try put(mov0, at: accept)
        try put(ARM64.retabU32, at: accept + 4)
        try put(ARM64Encoder.encodeCompareBranch(nonzero: true, register: 8, from: site, to: siteTarget), at: site)
        try put(movInvalidRight, at: site + 4)
        try put(ARM64.retabU32, at: site + 8)
        if duplicate {
            try put(ARM64Encoder.encodeCompareBranch(nonzero: true, register: 9, from: site + 0xC, to: accept), at: site + 0xC)
            try put(movInvalidRight, at: site + 0x10)
            try put(ARM64.retabU32, at: site + 0x14)
        }

        try put(nextPrologue, at: nextFunction)
        try put(mov0, at: nextFunction + 4)
        try put(ARM64Encoder.encodeCompareBranch(nonzero: true, register: 8, from: nextFunction + 8, to: nextFunction + 4), at: nextFunction + 8)
        try put(movInvalidRight, at: nextFunction + 0xC)
        try put(ARM64.retabU32, at: nextFunction + 0x10)

        bytes.replaceSubrange(stringOffset ..< stringOffset + anchor.utf8.count, with: Array(anchor.utf8))
        return Data(bytes)
    }

    static func patcher(_ data: Data, verbose: Bool = false) -> KernelCustomFirmwarePatcher {
        let patcher = KernelCustomFirmwarePatcher(data: data, verbose: verbose)
        patcher.parseMachO()
        patcher.buildADRPIndex()
        return patcher
    }

    /// The reject is `cbnz wN, <accept>; mov w0, #0x11`, and the patch is `b <accept>`.
    @discardableResult
    static func expectAcceptBranch(_ patch: PatchRecord, original data: Data) throws -> Int {
        let disasm = ARM64Disassembler()
        let original = disasm.disassembleOne(in: data, at: patch.fileOffset)
        let target = try #require(KernelCustomFirmwarePatcher.backwardCbnzTarget(original, from: 0))
        #expect(KernelCustomFirmwarePatcher.returnsInvalidRight(disasm.disassembleOne(in: data, at: patch.fileOffset + 4)))
        let branch = try #require(disasm.disassembleOne(patch.patchedBytes, at: UInt64(patch.fileOffset)))
        let operands = try #require(branch.detail?.operands)
        #expect(branch.mnemonic == "b")
        #expect(operands.count == 1 && operands[0].type == .immediate && Int(operands[0].imm) == target)
        return target
    }

    // MARK: - The locator

    @Test func `a kernel without the validator is refused`() throws {
        let patcher = KernelCustomFirmwarePatcher(data: Data(repeating: 0, count: 256), verbose: false)
        #expect(throws: (any Error).self) { try patcher.patchX1ExceptionPort() }
        #expect(patcher.patches.isEmpty)
    }

    @Test func `branches the policy reject to the accept path`() throws {
        let data = try Self.kernel()
        let patcher = Self.patcher(data)
        try patcher.patchX1ExceptionPort()
        #expect(patcher.patches.count == 1)
        let patch = try #require(patcher.patches.first)
        #expect(patch.patchID == FirmwareKernelCustomFirmwarePatchSet.x1ExceptionPort)
        #expect(patch.fileOffset == Self.site)
        #expect(try Self.expectAcceptBranch(patch, original: data) == Self.accept)
    }

    @Test func `a B-key PAC prologue ends the validator`() throws {
        #expect(ARM64Disassembler().disassembleOne(ARM64.encodeU32(Self.pacibsppc))?.mnemonic == "pacibsppc")
        let patcher = try Self.patcher(Self.kernel(nextPrologue: ARM64.nopU32))
        #expect(throws: (any Error).self) { try patcher.patchX1ExceptionPort() }
        #expect(patcher.patches.isEmpty)
    }

    @Test func `two reject sites are refused`() throws {
        let patcher = try Self.patcher(Self.kernel(duplicate: true))
        #expect(throws: (any Error).self) { try patcher.patchX1ExceptionPort() }
        #expect(patcher.patches.isEmpty)
    }

    @Test func `a forward cbnz is not the policy reject`() throws {
        let patcher = try Self.patcher(Self.kernel(siteTarget: Self.site + 8))
        #expect(throws: (any Error).self) { try patcher.patchX1ExceptionPort() }
        #expect(patcher.patches.isEmpty)
    }

    // MARK: - The rules

    /// A validator that asks for rules 0 and 1, the second at the end of a function it
    /// jumps to, with their modes in the table the evaluator indexes.
    private static func ruleKernel(modes: (UInt64, UInt64), viaTailCall: Bool) throws -> SyntheticKernel {
        func word(_ data: Data?) throws -> SyntheticKernel.Code { try .word(SyntheticKernel.word(data)) }
        let entry = SyntheticKernel.Code.word(ARM64.pacibspU32), exit = SyntheticKernel.Code.word(ARM64.retabU32)
        var kernel = SyntheticKernel()
        kernel.strings = [.init(name: "entitlement", content: anchor)]
        // 0x18 bytes for each rule, the mode first.
        kernel.data = [.init(name: "rules", content: [.value(modes.0), .value(0), .value(0), .value(modes.1), .value(0), .value(0)])]
        try kernel.function("evaluate", [
            entry, word(ARM64Encoder.encodeMovzW(rd: 8, imm16: 0x18)), .word(0x9BA8_7C09), // umull x9, w0, w8
            .address(10, "rules"), exit,
        ])
        let second = try [word(ARM64Encoder.encodeMovzW(rd: 0, imm16: 1)), .call("evaluate")]
        try kernel.function("validator", [entry, word(ARM64Encoder.encodeMovzW(rd: 0, imm16: 0)), .call("evaluate")]
            + (viaTailCall ? [.jump("rest")] : second + [exit]))
        kernel.function("rest", [entry] + second + [exit])
        try kernel.function("set exception port", [
            entry, .address(8, "entitlement"), .jump("ask"),
            .label("accept"), word(ARM64Encoder.encodeMovzW(rd: 0, imm16: 0)), exit,
            .label("ask"), .call("validator"),
            .to("accept") { ARM64Encoder.encodeCompareBranch(nonzero: true, register: 0, from: $0, to: $1) },
            word(ARM64Encoder.encodeMovzW(rd: 0, imm16: 0x11)), exit,
        ])
        return kernel
    }

    @Test(arguments: [false, true])
    func `a kernel that only counts violations needs no patch`(viaTailCall: Bool) throws {
        let patcher = try Self.patcher(Self.ruleKernel(modes: (2, 1), viaTailCall: viaTailCall).image().data)
        try patcher.patchX1ExceptionPort()
        #expect(patcher.patches.isEmpty)
        let fact = try #require(patcher.patchesNotNeeded[FirmwareKernelCustomFirmwarePatchSet.x1ExceptionPort])
        #expect(fact.contains("0, 1"))
    }

    /// 27.2 refuses by the rule its validator reaches through a tail call. A mode
    /// nobody knows is no reason to leave the patch out either.
    @Test(arguments: [(2, 3), (3, 2), (2, 9)] as [(UInt64, UInt64)], [false, true])
    func `a kernel that refuses by one rule is patched`(modes: (UInt64, UInt64), viaTailCall: Bool) throws {
        let data = try Self.ruleKernel(modes: modes, viaTailCall: viaTailCall).image().data
        let patcher = Self.patcher(data)
        try patcher.patchX1ExceptionPort()
        #expect(patcher.patchesNotNeeded.isEmpty)
        #expect(patcher.patches.count == 1)
        try Self.expectAcceptBranch(#require(patcher.patches.first), original: data)
    }

    // MARK: - The real kernel

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VPHONE_EXCEPTION_PORT_KERNEL"] != nil))
    func `real kernel accepts the port instead of returning KERN_INVALID_RIGHT`() throws {
        let path = try #require(ProcessInfo.processInfo.environment["VPHONE_EXCEPTION_PORT_KERNEL"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let patcher = Self.patcher(data, verbose: true)
        try patcher.patchX1ExceptionPort()
        #expect(patcher.patches.count == 1)
        let patch = try #require(patcher.patches.first)
        try Self.expectAcceptBranch(patch, original: data)
        print("exception-port policy site=\(String(patch.fileOffset, radix: 16))")
    }
}
