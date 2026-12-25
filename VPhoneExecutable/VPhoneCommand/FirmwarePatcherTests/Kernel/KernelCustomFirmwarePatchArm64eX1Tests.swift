@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

@Suite("kernel-boot-arm64e_x1")
struct KernelCustomFirmwarePatchArm64eX1Tests {
    // vphone600 UUID 784F88D3-2AF5-3D4A-AB00-365607646E44 instruction fixtures.
    static let grade = Data(base64Encoded: "iNA41QjNQPkICUC5qQGAUh8FAHEpAZ8aHwQIcigBiBqJAYBSCUCgch8ACWsAAgBUiQGAUgkgoHIfAAlroQMAVB8JAHEgAgBUHwUAcSEDAFQoAYBSPwAAcQgBnxpJAYBSPwQAcSABiBrAA1/WPwQAcQECAFQIBQBRHwkAcaIBAFQAAYBSwANf1sEBADQ/BABxQAEAVD8IAHHBAABUXwwIcmgBgFIIFYgaAH2CCsADX9YAAIBSwANf1kABgFLAA1/WIAGAUsADX9Y=")!
    static let exec = Data(base64Encoded: "MQgGlOkDAKoJAgA0CAdAuYkBgFIJQKByHwEJayABAFSJAYBSCSCgch8BCWshAQBUCAtAuQhtABIfCQBxoQAAVIh6ABIEAAAUwAqAUjABABSIAgEyaEoAuQ==")!
    static let shared = Data(base64Encoded: "qM5FuQhtABIfCQBxYQMAVGhKQLkoA/g36JNDOSgXGDdgmkH5AB0AtLbN65f5AwCqwC//8ABAMJEfIAPVwC//8ADAMJEhBwCRAgCQUgMAgNIAS+2X+AMAqmGaQfkiBwCRvLbrl2hKQLkaMQxTWQCAUvgBALUEAAAUGQCAUmhKQLkaMQxT")!

    // vresearch101 27.2 (24B115 / 24B119 mix) ml_grade_binary + exec_mach_imgact fixtures.
    static let grade27 = Data(base64Encoded: "iAGAUgggoHIfAAhrgQQAVIjQONUI0UD5CAlAuR8FAHEgAgBUHwkAcSABAFQfMQBxYQMAVD8EAHFMAgBUgQMAND8EAHEAAwBUFQAAFAEDADQ/BABxgAIAVD8IAHHAAgBUDwAAFCgBgFI/AABxCAGfGkkBgFI/BABxIAGIGsADX9Y/CABxgAEAVD8wAHGBAABUXwwIcqgBgFIJAAAUAACAUsADX9ZAAYBSwANf1iABgFLAA1/WXwwIcmgBgFIIFYgaAH2CCsADX9Y=")!
    static let exec27 = Data(base64Encoded: "6TIGlCABADQIC0C5CV0AEj8xAHFgAABUPwkAcUECAFQfDQhyQAIAVMAKgFI=")!

    static func fixture27(withBTILandingPad: Bool = false, duplicateExec: Bool = false) throws -> (KernelCustomFirmwarePatcher, Int, Int) {
        var block = Data()
        if withBTILandingPad {
            block += ARM64.encodeU32(ARM64.btiCU32)
        }
        let gradeRelative = block.count
        block += grade27 + Data(repeating: 0xD4, count: 32)
        let execRelative = block.count
        block += exec27
        if duplicateExec { block += Data(repeating: 0xD4, count: 32) + exec27 }
        var (image, baseOffset) = KernelCustomFirmwarePatchSharedRegionSizeTests.kernel(withBlock: Array(block))
        let gradeOffset = baseOffset + gradeRelative
        let blTarget = withBTILandingPad ? baseOffset : gradeOffset
        let execOffset = baseOffset + execRelative
        image.replaceSubrange(execOffset ..< execOffset + 4, with: try #require(ARM64Encoder.encodeBL(from: execOffset, to: blTarget)))
        if duplicateExec {
            let other = execOffset + exec27.count + 32
            image.replaceSubrange(other ..< other + 4, with: try #require(ARM64Encoder.encodeBL(from: other, to: blTarget)))
        }
        let patcher = KernelCustomFirmwarePatcher(data: image, verbose: false)
        patcher.parseMachO()
        patcher.buildBLIndex()
        return (patcher, gradeOffset, execOffset)
    }

    /// Where the accepting side of the shared region gate gives the register its 2.
    enum RegionLayout {
        /// 26.4: three instructions before the reject block.
        case selectsBeforeReject
        /// 26.1 to 26.3: in a block of another path, after the reject block.
        case selectsFurtherOn
        /// No kernel: one path of the accepting side goes on without it.
        case leavesOnePathOut
        /// No kernel: one path of the accepting side ends at the reject block.
        case rejectsOnePath
    }

    /// The gate with the two branches that lead out of the excerpt closed.
    static func sharedRegion(_ layout: RegionLayout) throws -> Data {
        var region = shared
        func write(_ data: Data?, at offset: Int) throws {
            try region.replaceSubrange(offset ..< offset + 4, with: #require(data))
        }
        let reject = 0x78
        region.append(ARM64.ret)
        let far = region.count
        try region.append(#require(ARM64Encoder.encodeMovzW(rd: 25, imm16: 2)))
        try region.append(#require(ARM64Encoder.encodeB(from: far + 4, to: reject + 0xC)))
        let decoder = ARM64Disassembler()
        #expect(decoder.disassembleOne(in: region, at: 0x1C)?.mnemonic == "tbnz")
        #expect(decoder.disassembleOne(in: region, at: 0x24)?.mnemonic == "cbz")
        #expect(decoder.disassembleOne(in: region, at: 0x6C)?.mnemonic == "mov")
        let other = switch layout {
        case .selectsBeforeReject, .selectsFurtherOn: far
        case .leavesOnePathOut: reject + 0xC
        case .rejectsOnePath: reject
        }
        try write(ARM64Encoder.encodeTestBitBranch(nonzero: true, register: 8, bit: 3, from: 0x1C, to: other), at: 0x1C)
        try write(ARM64Encoder.encodeCompareBranch(nonzero: false, register: 0, from: 0x24, to: far, width64: true), at: 0x24)
        if layout == .selectsFurtherOn {
            try write(ARM64Encoder.encodeB(from: 0x64, to: far), at: 0x64)
            for offset in [0x68, 0x6C, 0x70, 0x74] {
                try write(ARM64.nop, at: offset)
            }
        }
        return region
    }

    static func fixture(duplicateExec: Bool = false, cave: Bool = true, layout: RegionLayout = .selectsBeforeReject) throws -> (KernelCustomFirmwarePatcher, Int, Int) {
        let sharedRegion = try Self.sharedRegion(layout)
        var block = grade + Data(repeating: 0xD4, count: 32)
        let execRelative = block.count
        block += exec
        if duplicateExec { block += Data(repeating: 0xD4, count: 32) + exec }
        block += Data(repeating: 0xD4, count: 0x300 - block.count)
        block += sharedRegion
        block += Data(repeating: 0xD4, count: 0x100 - (sharedRegion.count - shared.count))
        if cave { block += Data(repeating: 0, count: 64) }
        var (image, gradeOffset) = KernelCustomFirmwarePatchSharedRegionSizeTests.kernel(withBlock: Array(block))
        let execOffset = gradeOffset + execRelative
        image.replaceSubrange(execOffset ..< execOffset + 4, with: try #require(ARM64Encoder.encodeBL(from: execOffset, to: gradeOffset)))
        if duplicateExec {
            let other = execOffset + exec.count + 32
            image.replaceSubrange(other ..< other + 4, with: try #require(ARM64Encoder.encodeBL(from: other, to: gradeOffset)))
        }
        let patcher = KernelCustomFirmwarePatcher(data: image, verbose: false)
        patcher.parseMachO()
        patcher.buildBLIndex()
        return (patcher, gradeOffset, execOffset)
    }

    @Test func `widens only the grade and exec subtype comparisons`() throws {
        let (patcher, grade, exec) = try Self.fixture()
        #expect(patcher.patchArm64eX1Admission())
        #expect(patcher.patches.count == 6)
        let compares = [grade + 0x94, exec + 0x38, grade + 0x308]
        let decoder = ARM64Disassembler()
        for (offset, register) in zip(compares, [ARM64Register.w(1), .w(8), .w(8)]) {
            let branch = try #require(decoder.disassembleOne(in: patcher.patchedData, at: offset))
            #expect(branch.mnemonic == "b")
            let target = try #require(branch.detail?.operands.first?.imm)
            let trampoline = decoder.disassemble(in: patcher.patchedData, at: Int(target), count: 3)
            #expect(trampoline.map(\.mnemonic) == ["cmp", "ccmp", "b"])
            #expect(trampoline[0].detail?.operands.first?.reg == register)
            #expect(trampoline[0].detail?.operands.last?.imm == 12)
            #expect(trampoline[1].detail?.operands.first?.reg == register)
            #expect(trampoline[1].detail?.operands[1].imm == 2)
            #expect(trampoline[1].detail?.operands[2].imm == 6)
            #expect(trampoline[2].detail?.operands.first?.imm == Int64(offset + 4))
            #expect(patcher.patchedData[(offset + 4) ..< (offset + 20)] == patcher.buffer.original[(offset + 4) ..< (offset + 20)])
        }
        let written = Set(patcher.patches.flatMap { $0.fileOffset ..< $0.fileOffset + $0.patchedBytes.count })
        for position in patcher.patchedData.indices where !written.contains(position) {
            #expect(patcher.patchedData[position] == patcher.buffer.original[position])
        }
    }

    @Test func `finds the shared region gate wherever the compiler selects the arm64e region`() throws {
        let (patcher, grade, _) = try Self.fixture(layout: .selectsFurtherOn)
        #expect(patcher.patchArm64eX1Admission())
        #expect(patcher.patches.count == 6)
        #expect(patcher.patches.contains { $0.patchID == "kernel-boot-arm64e_x1.exec_shared_region" && $0.fileOffset == grade + 0x308 })
    }

    @Test(arguments: [RegionLayout.leavesOnePathOut, .rejectsOnePath])
    func `refuses a gate whose accepting side does not always select the arm64e region`(_ layout: RegionLayout) throws {
        let (patcher, _, _) = try Self.fixture(layout: layout)
        #expect(!patcher.patchArm64eX1Admission())
        #expect(patcher.patches.isEmpty)
        #expect(patcher.patchedData == patcher.buffer.original)
    }

    @Test func `ambiguous exec and missing cave leave the entire kernel unchanged`() throws {
        for (duplicate, cave) in [(true, true), (false, false)] {
            let (patcher, _, _) = try Self.fixture(duplicateExec: duplicate, cave: cave)
            #expect(!patcher.patchArm64eX1Admission())
            #expect(patcher.patches.isEmpty)
            #expect(patcher.patchedData == patcher.buffer.original)
        }
    }

    @Test func `rejects changed PAC ABI and flags paths before writing`() throws {
        let (original, grade, exec) = try Self.fixture()
        for offset in [grade + 0x9C, exec + 0x54, grade + 0x36C] {
            var image = original.buffer.original
            image.replaceSubrange(offset ..< offset + 4, with: ARM64.nop)
            let patcher = KernelCustomFirmwarePatcher(data: image, verbose: false)
            patcher.parseMachO()
            patcher.buildBLIndex()
            #expect(!patcher.patchArm64eX1Admission())
            #expect(patcher.patches.isEmpty)
            #expect(patcher.patchedData == image)
        }
    }

    @Test func `does not patch an already widened kernel again`() throws {
        let (original, _, _) = try Self.fixture()
        #expect(original.patchArm64eX1Admission())
        let patcher = KernelCustomFirmwarePatcher(data: original.patchedData, verbose: false)
        patcher.parseMachO()
        patcher.buildBLIndex()
        #expect(!patcher.patchArm64eX1Admission())
        #expect(patcher.patches.isEmpty)
    }

    /// The kernel's part goes by the guest, not by a release: `resolveFirmwareApplicability`
    /// drops it for a device whose userland is not ARM64E_X1. The guest files still have
    /// a gate each.
    @Test(arguments: [("26.4", false), ("27.0.1", true), ("28.0", false)])
    func `standard selects the kernel part on every release`(base: String, guestFiles: Bool) throws {
        let identifiers = [
            FirmwareGuestSystemPatchSet.arm64eX1DyldBootstrap,
            FirmwareGuestSystemPatchSet.arm64eX1CacheBootstrap,
            FirmwareGuestSystemPatchSet.arm64eX1CacheRemaining,
            FirmwareGuestSystemPatchSet.arm64eX1LaunchdBootstrap,
            FirmwareGuestSystemPatchSet.arm64eX1FsckBootstrap,
            FirmwareGuestSystemPatchSet.arm64eX1MountBootstrap,
        ]
        for cloud in ["26.4", "27.2"] {
            let standard = try VPhonePatchPlan.resolve(preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled, iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud))
            #expect(standard.isEnabled("kernel-boot-arm64e_x1"))
            for identifier in identifiers {
                #expect(standard.isEnabled(identifier) == guestFiles)
            }
        }
    }

    @Test(arguments: [(VPhoneGuestDevice.iPhone17_3, false), (.iPhone19_4, true)])
    func `the device decides whether the kernel part applies`(device: VPhoneGuestDevice, applies: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try VPhoneVirtualMachineManifest.newVM().updating(guestDevice: device).write(to: folder.appendingPathComponent("config.plist"))
        try RestoreTreeFixture.write(to: folder)
        let pipeline = FirmwarePipeline(vmDirectory: folder, variant: .jb, verbose: false, preset: FirmwarePatchSetCatalog.standardPreset)
        for (base, cloud) in [("26.4", "26.4"), ("27.2", "26.4"), ("27.2", "27.2")] {
            let plan = try #require(try pipeline.resolvePlan(iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud)))
            try pipeline.resolveFirmwareApplicability(
                restoreDir: folder, iOSBase: VPhoneVersion(base), cloudOS: VPhoneVersion(cloud), plan: plan,
            )
            #expect(pipeline.notApplicablePatches.contains("kernel-boot-arm64e_x1") == !applies)
        }
    }

    @Test func `routes 27-kernel subtype-2 ml_grade_binary arm to the subtype-12 grader`() throws {
        for withBTI in [false, true] {
            let (patcher, gradeOffset, _) = try Self.fixture27(withBTILandingPad: withBTI)
            #expect(patcher.patchArm64eX1Admission())
            #expect(patcher.patches.count == 1)
            let record = try #require(patcher.patches.first)
            #expect(record.patchID == "kernel-boot-arm64e_x1.host_subtype_grade")
            #expect(record.fileOffset == gradeOffset + 0x28)

            let decoder = ARM64Disassembler()
            let rewritten = try #require(decoder.disassembleOne(in: patcher.patchedData, at: gradeOffset + 0x28))
            #expect(rewritten.mnemonic == "b.eq")
            #expect(rewritten.detail?.operands.last?.imm == Int64(gradeOffset + 0x34))

            let written = Set(record.fileOffset ..< record.fileOffset + record.patchedBytes.count)
            for position in patcher.patchedData.indices where !written.contains(position) {
                #expect(patcher.patchedData[position] == patcher.buffer.original[position])
            }

            let second = KernelCustomFirmwarePatcher(data: patcher.patchedData, verbose: false)
            second.parseMachO()
            second.buildBLIndex()
            #expect(!second.patchArm64eX1Admission())
            #expect(second.patches.isEmpty)
        }

        let (ambiguous, _, _) = try Self.fixture27(duplicateExec: true)
        #expect(!ambiguous.patchArm64eX1Admission())
        #expect(ambiguous.patches.isEmpty)
    }
}
