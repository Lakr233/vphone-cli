// IBootRootfsBoundTests.swift — `llb-boot-rootfs.bhs_0x400` on both spellings of the bound.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("llb-boot-rootfs.bhs_0x400")
struct IBootRootfsBoundTests {
    private static let record = "llb-boot-rootfs.bhs_0x400"

    /// The rootfs function with its size check, before one that compares another
    /// value with 1024 as well.
    private func patches(check: [UInt32], copies: Int = 1) -> [PatchRecord] {
        var words: [UInt32] = [ARM64.pacibspU32]
        for _ in 0 ..< copies {
            words += check
        }
        words += [
            // refused:
            0x5280_0020, // mov w0, #1
            0xD65F_0FFF, // retab
            0xD503_237F, // pacibsp
            0xF940_2289, // ldr x9, [x20, #0x40]
            0xF110_013F, // cmp x9, #0x400
            0x5400_0022, // b.hs away
            // away:
            0x5280_0000, // mov w0, #0
            0xD65F_0FFF, // retab
        ]
        let image = words.reduce(into: Data()) { $0.append(ARM64.encodeU32($1)) }
        let patcher = IBootPatcher(data: image, mode: .llb, verbose: false)
        patcher.patchRootfssBypass()
        return patcher.patches.filter { $0.patchID == Self.record }
    }

    private static let bounds: [[UInt32]] = [
        // Up to cloudOS 26.7.
        [
            0xF940_1E68, // ldr x8, [x19, #0x38]
            0xF110_011F, // cmp x8, #0x400
            0x5400_0022, // b.hs refused
            // refused:
        ],
        // cloudOS 27.
        [
            0xF940_1E68, // ldr x8, [x19, #0x38]
            0xF10F_FD1F, // cmp x8, #0x3ff
            0x5400_0028, // b.hi refused
            // refused:
        ],
    ]

    @Test(arguments: bounds)
    func `the refusal of a field of 1024 goes`(check: [UInt32]) {
        let records = patches(check: check)
        #expect(records.map(\.fileOffset) == [3 * 4])
        #expect(records.first?.patchedBytes == ARM64.nop)
    }

    @Test(arguments: bounds)
    func `two such checks are refused`(check: [UInt32]) {
        #expect(patches(check: check, copies: 2).isEmpty)
    }

    private static let others: [[UInt32]] = [
        // One off: 1024 itself would pass.
        [
            0xF940_1E68, // ldr x8, [x19, #0x38]
            0xF110_011F, // cmp x8, #0x400
            0x5400_0028, // b.hi refused
            // refused:
        ],
        [
            0xF940_1A68, // ldr x8, [x19, #0x30]
            0xF10F_FD1F, // cmp x8, #0x3ff
            0x5400_0028, // b.hi refused
            // refused:
        ],
    ]

    @Test(arguments: others)
    func `another bound or field is refused`(check: [UInt32]) {
        #expect(patches(check: check).isEmpty)
    }
}
