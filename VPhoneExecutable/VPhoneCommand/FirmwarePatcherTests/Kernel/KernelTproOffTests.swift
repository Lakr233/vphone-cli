// KernelTproOffTests.swift — `kernel-exp-frida_tpro_off` on the guard as cloudOS
// 26.2 and later have it, and with the byte flags of 26.1.
//
// The words are keystone 0.9.2, as KernelImageFixture says.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct KernelTproOffTests {
    /// `ldrh`/`strh` of the region's flags, or `ldrb`/`strb`.
    private static let halfword: (load: UInt32, store: UInt32) = (0x794C_9268, 0x790C_9268)
    private static let byte: (load: UInt32, store: UInt32) = (0x3959_2268, 0x3919_2268)

    /// The guard of VM_REGION_FLAG_TPRO_ENABLED, and the flag it reads.
    private static func kernel(load: UInt32, store: UInt32, value: UInt64 = 1) throws -> (KernelImageFixture, flag: Int) {
        var kernel = KernelImageFixture()
        let flag = kernel.data([value])
        let function = try kernel.function([
            0xD503_237F, // pacibsp
            0x9000_0009, // adrp x9, <flag>
            0xB940_0129, // ldr w9, [x9, <flag>]
            0x3400_00E9, // cbz w9, skip
            0xB940_AA89, // ldr w9, [x20, #0xa8]
            0x6B08_013F, // cmp w9, w8
            0x5400_0083, // b.lo skip
            load, // ldrh w8, [x19, #0x648]
            0x321F_0108, // orr w8, w8, #2
            store, // strh w8, [x19, #0x648]
            // skip:
            0xD65F_0FFF, // retab
        ])
        let at = function + 4
        try kernel.write(#require(ARM64Encoder.encodeADRP(rd: 9, pc: UInt64(at), target: UInt64(flag))), at: at)
        try kernel.write(
            #require(ARM64Encoder.encodeLdrWUnsignedOffset(rt: 9, rn: 9, offset: UInt32(flag & 0xFFF))), at: at + 4,
        )
        return (kernel, flag)
    }

    @Test(arguments: [halfword, byte])
    func `the flag of the guard is cleared`(access: (load: UInt32, store: UInt32)) throws {
        let (kernel, flag) = try Self.kernel(load: access.load, store: access.store)
        let patcher = kernel.customFirmwarePatcher
        #expect(patcher.patchTproOff())
        let patch = try #require(patcher.patches.first)
        #expect(patcher.patches.count == 1)
        #expect(patch.fileOffset == flag)
        #expect(patch.patchedBytes == Data(count: 4))
    }

    @Test func `a byte read and written back as a halfword is not the guard`() throws {
        let patcher = try Self.kernel(load: Self.byte.load, store: Self.halfword.store).0.customFirmwarePatcher
        #expect(!patcher.patchTproOff())
        #expect(patcher.patches.isEmpty)
    }

    @Test func `a flag that is not set is refused`() throws {
        let patcher = try Self.kernel(load: Self.halfword.load, store: Self.halfword.store, value: 2).0.customFirmwarePatcher
        #expect(!patcher.patchTproOff())
        #expect(patcher.patches.isEmpty)
    }
}
