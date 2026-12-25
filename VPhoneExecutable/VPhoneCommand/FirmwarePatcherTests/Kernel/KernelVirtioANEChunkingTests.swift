// KernelVirtioANEChunkingTests.swift — Tests for kernel-cfw-virtio_ane_chunking
// (updating AppleVirtIONeuralEngineDevice selector-22 chunking ABI for iOS 27).

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("kernel-cfw-virtio_ane_chunking")
struct KernelVirtioANEChunkingTests {
    // MARK: - Constants

    static let baseVA: UInt64 = 0xFFFF_FE00_0700_4000
    static let textFileOff = 0
    static let textSize = 0x1000
    static let textExecFileOff = 0x1000
    static let textExecSize = 0x1000
    static let dataConstFileOff = 0x2000
    static let dataConstSize = 0x1000

    static let legacyStructSize: UInt32 = 0x1C8
    static let ios27StructSize: UInt32 = 0x2C8

    // MARK: - Synthetic Mach-O

    struct SyntheticImage {
        let data: Data
        let dispatchSizeOff: Int
        let csIdentityOff: Int
        let overwriteCheckOff: Int
        let overwriteNameOff: Int
    }

    static func syntheticKernel(
        dispatchStructIn: UInt32 = legacyStructSize,
        includeGenericFileNameAnchor: Bool = true,
        overwriteCheckBaseReg: UInt32 = 23,
    ) throws -> SyntheticImage {
        var bytes = [UInt8](repeating: 0, count: dataConstFileOff + dataConstSize)

        func writeData(_ data: Data?, at offset: Int) throws {
            let data = try #require(data)
            bytes.replaceSubrange(offset ..< offset + data.count, with: data)
        }
        func writeU32(_ value: UInt32, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) {
                bytes.replaceSubrange(offset ..< offset + 4, with: $0)
            }
        }
        func writeU64(_ value: UInt64, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) {
                bytes.replaceSubrange(offset ..< offset + 8, with: $0)
            }
        }
        func writeSegment(
            at offset: Int,
            name: String,
            vmAddr: UInt64,
            vmSize: UInt64,
            fileOff: UInt64,
            fileSize: UInt64,
            prot: UInt32,
        ) {
            writeU32(0x19, at: offset) // LC_SEGMENT_64
            writeU32(72, at: offset + 4)
            let nameBytes = Array(name.utf8.prefix(16))
            bytes.replaceSubrange(offset + 8 ..< offset + 8 + nameBytes.count, with: nameBytes)
            writeU64(vmAddr, at: offset + 24)
            writeU64(vmSize, at: offset + 32)
            writeU64(fileOff, at: offset + 40)
            writeU64(fileSize, at: offset + 48)
            writeU32(prot, at: offset + 56)
            writeU32(prot, at: offset + 60)
            writeU32(0, at: offset + 64)
            writeU32(0, at: offset + 68)
        }

        // Mach-O 64-bit header (3 LC_SEGMENT_64 commands = 216 bytes)
        writeU32(0xFEED_FACF, at: 0)
        writeU32(0x0100_000C, at: 4)
        writeU32(2, at: 8)
        writeU32(2, at: 12)
        writeU32(3, at: 16)
        writeU32(216, at: 20)
        writeSegment(
            at: 32,
            name: "__TEXT",
            vmAddr: baseVA,
            vmSize: UInt64(textSize),
            fileOff: UInt64(textFileOff),
            fileSize: UInt64(textSize),
            prot: 5,
        )
        writeSegment(
            at: 104,
            name: "__TEXT_EXEC",
            vmAddr: baseVA + UInt64(textExecFileOff),
            vmSize: UInt64(textExecSize),
            fileOff: UInt64(textExecFileOff),
            fileSize: UInt64(textExecSize),
            prot: 5,
        )
        writeSegment(
            at: 176,
            name: "__DATA_CONST",
            vmAddr: baseVA + UInt64(dataConstFileOff),
            vmSize: UInt64(dataConstSize),
            fileOff: UInt64(dataConstFileOff),
            fileSize: UInt64(dataConstSize),
            prot: 3,
        )

        // "chunkSequence" C-string in __TEXT
        let chunkSeqOff = 0x500
        let chunkSeqUTF8 = Array("chunkSequence".utf8)
        bytes.replaceSubrange(chunkSeqOff ..< chunkSeqOff + chunkSeqUTF8.count, with: chunkSeqUTF8)
        bytes[chunkSeqOff + chunkSeqUTF8.count] = 0

        // Function in __TEXT_EXEC
        let fnOff = textExecFileOff + 0x100
        let sChunkingOff = textExecFileOff + 0x040
        try writeData(ARM64.encodeU32(ARM64.pacibspU32), at: sChunkingOff)
        try writeData(ARM64.encodeU32(ARM64.retabU32), at: sChunkingOff + 4)

        var cur = fnOff
        try writeData(ARM64.encodeU32(ARM64.pacibspU32), at: cur); cur += 4
        try writeData(ARM64Encoder.encodeADRP(rd: 1, pc: UInt64(cur), target: UInt64(chunkSeqOff)), at: cur); cur += 4
        try writeData(ARM64Encoder.encodeAddImm12(rd: 1, rn: 1, imm12: UInt32(chunkSeqOff & 0xFFF)), at: cur); cur += 4

        let csIdentityOff = cur
        try writeData(ARM64Encoder.encodeAddImm12(rd: 0, rn: 23, imm12: 0x121), at: cur); cur += 4

        if includeGenericFileNameAnchor {
            try writeData(ARM64Encoder.encodeAddImm12(rd: 0, rn: 23, imm12: 0x21), at: cur); cur += 4
        }

        let overwriteCheckOff = cur
        try writeData(ARM64Encoder.encodeLdrBUnsignedOffset(rt: 8, rn: overwriteCheckBaseReg, offset: 0x1A1), at: cur); cur += 4

        let overwriteNameOff = cur
        try writeData(ARM64Encoder.encodeAddImm12(rd: 0, rn: 23, imm12: 0x1A1), at: cur); cur += 4

        try writeData(ARM64.encodeU32(ARM64.retabU32), at: cur)

        // IOExternalMethodDispatch entry for sChunking in __DATA_CONST
        let dispatchOff = dataConstFileOff + 0x100
        let authRebasePtr: UInt64 = (UInt64(1) << 63) | (UInt64(0x0030_BCAD) << 32) | UInt64(sChunkingOff)
        writeU64(authRebasePtr, at: dispatchOff)
        writeU32(0, at: dispatchOff + 8) // checkScalarInputCount
        writeU32(dispatchStructIn, at: dispatchOff + 12) // checkStructureInputSize
        writeU32(0, at: dispatchOff + 16) // checkScalarOutputCount
        writeU32(1, at: dispatchOff + 20) // checkStructureOutputSize

        return SyntheticImage(
            data: Data(bytes),
            dispatchSizeOff: dispatchOff + 12,
            csIdentityOff: csIdentityOff,
            overwriteCheckOff: overwriteCheckOff,
            overwriteNameOff: overwriteNameOff,
        )
    }

    // MARK: - Whether a guest needs it

    /// The driver of the synthetic kernel beside a guest that sends one frame size or
    /// the other. The request grew in the release that grew the frame.
    @Test(arguments: [
        (KernelUserlandInterface.iOS27, true, 4), (.beforeIOS27, true, 0), (.iOS27, false, 0),
    ])
    func `is written for a newer client of a kernel with the driver`(
        guest: KernelUserlandInterface, hasDriver: Bool, records: Int,
    ) throws {
        var data = try Self.syntheticKernel().data
        if !hasDriver {
            let name = try #require(data.range(of: Data("chunkSequence".utf8)))
            data.replaceSubrange(name, with: Data(count: name.count))
        }
        let id = FirmwareKernelCustomFirmwarePatchSet.virtioANEChunking
        let patcher = KernelCustomFirmwarePatcher(data: data, verbose: false)
        patcher.gate = VPhonePatchGate(declared: KernelCustomFirmwarePatcher.patchesForGuest, enabled: [id])
        patcher.parseMachO()
        patcher.buildADRPIndex()
        patcher.guest = guest
        patcher.compareWithGuest()
        patcher.patchForGuestAfterGroupC()
        #expect(patcher.patches.count == records)
        #expect((patcher.patchesNotNeeded[id] == nil) == (records > 0))
    }

    // MARK: - Synthetic Patch Tests

    @Test func `patches dispatch size and all three shifted VirtANEChunkingInStruct field offsets`() throws {
        let image = try Self.syntheticKernel()
        let patcher = KernelCustomFirmwarePatcher(data: image.data, verbose: false)
        patcher.parseMachO()

        #expect(patcher.patchVirtIOANEChunkingIOS27())
        #expect(patcher.patches.count == 4)

        let id = FirmwareKernelCustomFirmwarePatchSet.virtioANEChunking
        let dispatch = try #require(patcher.patches.first { $0.patchID == "\(id).dispatch_size" })
        #expect(dispatch.fileOffset == image.dispatchSizeOff)
        #expect(dispatch.originalBytes == ARM64.encodeU32(Self.legacyStructSize))
        #expect(dispatch.patchedBytes == ARM64.encodeU32(Self.ios27StructSize))

        let disasm = ARM64Disassembler()

        let cs = try #require(patcher.patches.first { $0.patchID == "\(id).cs_identity" })
        #expect(cs.fileOffset == image.csIdentityOff)
        let csInsn = try #require(disasm.disassembleOne(cs.patchedBytes))
        #expect(csInsn.mnemonic == "add")
        #expect(csInsn.detail?.operands.count == 3)
        #expect(csInsn.detail?.operands[0].reg == .x(0))
        #expect(csInsn.detail?.operands[1].reg == .x(23))
        #expect(csInsn.detail?.operands[2].imm == 0x221)

        let check = try #require(patcher.patches.first { $0.patchID == "\(id).overwrite_check" })
        #expect(check.fileOffset == image.overwriteCheckOff)
        let checkInsn = try #require(disasm.disassembleOne(check.patchedBytes))
        #expect(checkInsn.mnemonic == "ldrb")
        #expect(checkInsn.detail?.operands.count == 2)
        #expect(checkInsn.detail?.operands[0].reg == .w(8))
        #expect(checkInsn.detail?.operands[1].mem.base == .x(23))
        #expect(checkInsn.detail?.operands[1].mem.disp == 0x2A1)

        let name = try #require(patcher.patches.first { $0.patchID == "\(id).overwrite_name" })
        #expect(name.fileOffset == image.overwriteNameOff)
        let nameInsn = try #require(disasm.disassembleOne(name.patchedBytes))
        #expect(nameInsn.mnemonic == "add")
        #expect(nameInsn.detail?.operands.count == 3)
        #expect(nameInsn.detail?.operands[0].reg == .x(0))
        #expect(nameInsn.detail?.operands[1].reg == .x(23))
        #expect(nameInsn.detail?.operands[2].imm == 0x2A1)
    }

    @Test func `does not match a second time over patched bytes`() throws {
        let image = try Self.syntheticKernel()
        let patcher = KernelCustomFirmwarePatcher(data: image.data, verbose: false)
        patcher.parseMachO()
        #expect(patcher.patchVirtIOANEChunkingIOS27())

        let second = KernelCustomFirmwarePatcher(data: patcher.patchedData, verbose: false)
        second.parseMachO()
        #expect(!second.patchVirtIOANEChunkingIOS27())
        #expect(second.patches.isEmpty)
    }

    @Test func `refuses incomplete shapes without partial writes`() throws {
        let cases = try [
            Self.syntheticKernel(dispatchStructIn: Self.ios27StructSize),
            Self.syntheticKernel(includeGenericFileNameAnchor: false),
            Self.syntheticKernel(overwriteCheckBaseReg: 22),
        ]
        for image in cases {
            let patcher = KernelCustomFirmwarePatcher(data: image.data, verbose: false)
            patcher.parseMachO()
            #expect(!patcher.patchVirtIOANEChunkingIOS27())
            #expect(patcher.patches.isEmpty)
            #expect(patcher.patchedData == image.data)
        }
    }

    // MARK: - Real Kernels

    private func verifyRealKernel(at path: String) throws {
        let (payload, _) = try IM4PHandler.load(contentsOf: URL(fileURLWithPath: path))
        let patcher = KernelCustomFirmwarePatcher(data: payload, verbose: true)
        patcher.parseMachO()
        #expect(patcher.patchVirtIOANEChunkingIOS27())
        #expect(patcher.patches.count == 4)

        let id = FirmwareKernelCustomFirmwarePatchSet.virtioANEChunking
        let dispatch = try #require(patcher.patches.first { $0.patchID == "\(id).dispatch_size" })
        #expect(dispatch.originalBytes == ARM64.encodeU32(Self.legacyStructSize))
        #expect(dispatch.patchedBytes == ARM64.encodeU32(Self.ios27StructSize))

        let disasm = ARM64Disassembler()
        let cs = try #require(patcher.patches.first { $0.patchID == "\(id).cs_identity" })
        let csInsn = try #require(disasm.disassembleOne(cs.patchedBytes))
        #expect(csInsn.mnemonic == "add" && csInsn.detail?.operands.last?.imm == 0x221)

        let check = try #require(patcher.patches.first { $0.patchID == "\(id).overwrite_check" })
        let checkInsn = try #require(disasm.disassembleOne(check.patchedBytes))
        #expect(checkInsn.mnemonic == "ldrb" && checkInsn.detail?.operands.last?.mem.disp == 0x2A1)

        let name = try #require(patcher.patches.first { $0.patchID == "\(id).overwrite_name" })
        let nameInsn = try #require(disasm.disassembleOne(name.patchedBytes))
        #expect(nameInsn.mnemonic == "add" && nameInsn.detail?.operands.last?.imm == 0x2A1)

        let second = KernelCustomFirmwarePatcher(data: patcher.patchedData, verbose: false)
        second.parseMachO()
        #expect(!second.patchVirtIOANEChunkingIOS27())
        #expect(second.patches.isEmpty)
    }

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["VPHONE_VP600_KERNEL"] != nil,
        "VPHONE_VP600_KERNEL is not set; point it at a kernelcache.*.vphone600 to run",
    ))
    func `patches a real vphone600 26 point 4 kernel`() throws {
        let path = try #require(ProcessInfo.processInfo.environment["VPHONE_VP600_KERNEL"])
        try verifyRealKernel(at: path)
    }

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["VPHONE_MIX27_KERNEL"] != nil,
        "VPHONE_MIX27_KERNEL is not set; point it at a 27.2_24B119 mixed kernelcache to run",
    ))
    func `patches a real cloudOS 27 point 2 mixed kernelcache`() throws {
        let path = try #require(ProcessInfo.processInfo.environment["VPHONE_MIX27_KERNEL"])
        try verifyRealKernel(at: path)
    }
}
