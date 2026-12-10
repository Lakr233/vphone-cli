// KernelVirtioBalloonTests.swift — Tests for `kernel-cfw-virtio_balloon`
// (AppleVirtIOBalloonMemory 4K/16K page ratio + unzeroed IOBufferMemoryDescriptor
// allocation).
//
// Synthetic instruction words below come from Keystone 0.9.2 (`kstool arm64`)
// outside the repository and match the vphone600 26.x / 27.x sequences.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("kernel-cfw-virtio_balloon")
struct KernelVirtioBalloonTests {
    // MARK: - Synthetic Kernel Fixture

    struct SyntheticOffsets {
        let initRatio: Int
        let initOptions: Int
        let removeRatio: Int
        let iobmdZFlags: Int
    }

    static func syntheticKernel() throws -> (data: Data, offsets: SyntheticOffsets) {
        let cstringOff = 0x1000
        let textOff = 0x2000

        let classStr = "AppleVirtIOBalloonMemory\0"
        let fileStr = "IOBufferMemoryDescriptor.cpp\0"
        var cstrings = Data()
        let classStrOff = cstringOff
        cstrings.append(Data(classStr.utf8))
        let fileStrOff = cstringOff + cstrings.count
        cstrings.append(Data(fileStr.utf8))
        if cstrings.count < 0x1000 {
            cstrings.append(Data(repeating: 0, count: 0x1000 - cstrings.count))
        }

        var text = Data()
        func emitWord(_ w: UInt32) {
            withUnsafeBytes(of: w.littleEndian) { text.append(contentsOf: $0) }
        }
        func emitData(_ d: Data?) throws {
            text.append(try #require(d))
        }
        var currentOff: Int { textOff + text.count }

        // Function 1: AppleVirtIOBalloonMemory::MetaClass::MetaClass() (string anchor)
        emitWord(ARM64.pacibspU32)
        let classAdrpOff = currentOff
        try emitData(ARM64Encoder.encodeADRP(rd: 1, pc: UInt64(classAdrpOff), target: UInt64(classStrOff)))
        try emitData(ARM64Encoder.encodeAddImm12(rd: 1, rn: 1, imm12: UInt32(classStrOff & 0xFFF)))
        emitWord(ARM64.retabU32)

        // Function 2: AppleVirtIOBalloonMemory::initWithCount
        emitWord(ARM64.pacibspU32)
        emitWord(0x5280_0028) // mov w8, #1
        emitWord(0x1AD5_2108) // lsl w8, w8, w21
        emitWord(0x9340_7D08) // sxtw x8, w8
        emitWord(0x5288_0009) // mov w9, #0x4000
        let initRatioOff = currentOff
        emitWord(0x9AC8_0928) // udiv x8, x9, x8
        emitWord(0x8B34_4109) // add x9, x8, w20, uxtw
        emitWord(0xD100_0529) // sub x9, x9, #1
        emitWord(0x9AC8_0936) // udiv x22, x9, x8
        let initOptionsOff = currentOff
        emitWord(0x5280_0200) // mov w0, #0x10
        emitWord(0x5288_0001) // mov w1, #0x4000
        emitWord(0x5288_0002) // mov w2, #0x4000
        try emitData(ARM64Encoder.encodeBL(from: currentOff, to: currentOff + 0x100))
        emitWord(ARM64.retabU32)

        // Function 3: AppleVirtIOBalloonMemory::removePages
        emitWord(ARM64.pacibspU32)
        emitWord(0x5280_0028) // mov w8, #1
        emitWord(0x1AD9_2108) // lsl w8, w8, w25
        emitWord(0x9340_7D08) // sxtw x8, w8
        emitWord(0x5288_0009) // mov w9, #0x4000
        let removeRatioOff = currentOff
        emitWord(0x9AC8_0928) // udiv x8, x9, x8
        emitWord(0x1AC8_0AC9) // udiv w9, w22, w8
        emitWord(ARM64.retabU32)

        // Function 4: IOBufferMemoryDescriptor::initWithPhysicalMask
        emitWord(ARM64.pacibspU32)
        emitWord(0x321C_004B) // orr w11, w2, #0x10
        emitWord(0xEB09_007F) // cmp x3, x9
        emitWord(0x1A82_817A) // csel w26, w11, w2, hi
        try emitData(ARM64Encoder.encodeTestBitBranch(nonzero: true, register: 26, bit: 5, from: currentOff, to: currentOff + 0x2C))
        emitWord(0xF100_029F) // cmp x20, #0
        emitWord(0x5282_0088) // mov w8, #0x1004
        emitWord(0x5282_0489) // mov w9, #0x1024
        emitWord(0x1A88_0128) // csel w8, w9, w8, eq
        emitWord(0xF100_087F) // cmp x3, #2
        try emitData(ARM64Encoder.encodeBCond(from: currentOff, to: currentOff + 0x20, condition: .lo))
        emitWord(0xAA16_03E0) // mov x0, x22
        emitWord(0xAA15_03E1) // mov x1, x21
        emitWord(0xAA03_03E2) // mov x2, x3
        let iobmdZFlagsOff = currentOff
        emitWord(0xAA08_03E3) // mov x3, x8
        try emitData(ARM64Encoder.encodeBL(from: currentOff, to: currentOff + 0x80))
        let fileAdrpOff = currentOff
        try emitData(ARM64Encoder.encodeADRP(rd: 8, pc: UInt64(fileAdrpOff), target: UInt64(fileStrOff)))
        try emitData(ARM64Encoder.encodeAddImm12(rd: 8, rn: 8, imm12: UInt32(fileStrOff & 0xFFF)))
        emitWord(ARM64.retabU32)

        while text.count < 0x1000 {
            emitWord(ARM64.nopU32)
        }

        // Minimal 64-bit Mach-O header with __TEXT_CONST and __TEXT_EXEC segments.
        var image = Data()
        func append32(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { image.append(contentsOf: $0) }
        }
        func append64(_ value: UInt64) {
            withUnsafeBytes(of: value.littleEndian) { image.append(contentsOf: $0) }
        }
        func appendSeg(name: String, vmAddr: UInt64, fileOff: Int, size: Int, prot: UInt32) {
            append32(0x19) // LC_SEGMENT_64
            append32(72)
            var seg = Data(name.utf8).prefix(16)
            seg.append(Data(repeating: 0, count: 16 - seg.count))
            image.append(seg)
            append64(vmAddr)
            append64(UInt64(size))
            append64(UInt64(fileOff))
            append64(UInt64(size))
            append32(prot)
            append32(prot)
            append32(0)
            append32(0)
        }

        append32(0xFEED_FACF)
        append32(0x0100_000C)
        append32(2)
        append32(2)
        append32(2) // ncmds
        append32(144) // sizeofcmds
        append32(0)
        append32(0)
        appendSeg(name: "__TEXT", vmAddr: 0xFFFF_FE00_0700_0000, fileOff: 0, size: 0x2000, prot: 1)
        appendSeg(name: "__TEXT_EXEC", vmAddr: 0xFFFF_FE00_0700_2000, fileOff: textOff, size: text.count, prot: 5)

        image.append(Data(repeating: 0, count: cstringOff - image.count))
        image.append(cstrings)
        image.append(text)

        return (
            image,
            SyntheticOffsets(
                initRatio: initRatioOff,
                initOptions: initOptionsOff,
                removeRatio: removeRatioOff,
                iobmdZFlags: iobmdZFlagsOff,
            ),
        )
    }

    static func word(_ data: Data) -> UInt32 {
        data.loadLE(UInt32.self, at: 0)
    }

    // MARK: - Synthetic Tests

    @Test func `patches all four sites and is idempotent on second run`() throws {
        let (data, offsets) = try Self.syntheticKernel()
        let patcher = KernelCustomFirmwarePatcher(data: data, verbose: false)
        patcher.parseMachO()
        patcher.buildADRPIndex()

        #expect(patcher.patchVirtioBalloon())
        #expect(patcher.patches.count == 4)
        #expect(patcher.patches.allSatisfy { $0.patchID == FirmwarePatchSetCatalog.virtioBalloonPatch })

        let byOffset = Dictionary(uniqueKeysWithValues: patcher.patches.map { ($0.fileOffset, $0) })
        #expect(Self.word(try #require(byOffset[offsets.initRatio]).patchedBytes) == 0xD280_0088) // movz x8, #4
        #expect(Self.word(try #require(byOffset[offsets.initOptions]).patchedBytes) == 0x52B0_0000) // movz w0, #0x8000, lsl #16
        #expect(Self.word(try #require(byOffset[offsets.removeRatio]).patchedBytes) == 0xD280_0088) // movz x8, #4
        #expect(Self.word(try #require(byOffset[offsets.iobmdZFlags]).patchedBytes) == 0x0A7A_7503) // bic w3, w8, w26, lsr #29

        // Idempotent second pass emits 0 records and leaves bytes untouched.
        let second = KernelCustomFirmwarePatcher(data: patcher.patchedData, verbose: false)
        second.parseMachO()
        second.buildADRPIndex()
        #expect(second.patchVirtioBalloon())
        #expect(second.patches.isEmpty)
        #expect(second.patchedData == patcher.patchedData)
    }

    @Test func `blocked gate leaves kernel bytes unchanged`() throws {
        let (data, _) = try Self.syntheticKernel()
        let patcher = KernelCustomFirmwarePatcher(data: data, verbose: false)
        patcher.parseMachO()
        patcher.buildADRPIndex()
        patcher.gate = VPhonePatchGate(declared: [FirmwarePatchSetCatalog.virtioBalloonPatch], enabled: [])

        #expect(patcher.patchVirtioBalloon())
        #expect(patcher.patches.isEmpty)
        #expect(patcher.patchedData == data)
    }

    @Test func `refuses partially patched sites without writing`() throws {
        var (data, offsets) = try Self.syntheticKernel()
        // Pre-patch only one of the four sites.
        let oneWord = try #require(ARM64Encoder.encodeMovzX(rd: 8, imm16: 4))
        data.replaceSubrange(offsets.initRatio ..< offsets.initRatio + 4, with: oneWord)

        let patcher = KernelCustomFirmwarePatcher(data: data, verbose: false)
        patcher.parseMachO()
        patcher.buildADRPIndex()
        #expect(!patcher.patchVirtioBalloon())
        #expect(patcher.patches.isEmpty)
        #expect(patcher.patchedData == data)
    }

    // MARK: - Real Kernelcache Test (Operator-Supplied)

    static var fixture: String? { ProcessInfo.processInfo.environment["VPHONE_VP600_KERNEL"] }

    @Test(.enabled(
        if: fixture != nil,
        "VPHONE_VP600_KERNEL is not set; point it at a kernelcache.*.vphone600 or mixed .im4p to run",
    ))
    func `patches a real vphone600 kernelcache cleanly and idempotently`() throws {
        let path = try #require(Self.fixture)
        let (payload, _) = try IM4PHandler.load(contentsOf: URL(fileURLWithPath: path))

        let patcher = KernelCustomFirmwarePatcher(data: payload, verbose: true)
        patcher.parseMachO()
        patcher.buildADRPIndex()
        #expect(patcher.patchVirtioBalloon())
        #expect(patcher.patches.count == 4)

        let second = KernelCustomFirmwarePatcher(data: patcher.patchedData, verbose: false)
        second.parseMachO()
        second.buildADRPIndex()
        #expect(second.patchVirtioBalloon())
        #expect(second.patches.isEmpty)
    }
}
