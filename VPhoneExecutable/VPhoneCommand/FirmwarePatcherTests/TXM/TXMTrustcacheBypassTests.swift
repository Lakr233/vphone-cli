// TXMTrustcacheBypassTests.swift — `txm-boot-trustcache_bypass` behind the selector 24 bypass.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("txm-boot-trustcache_bypass")
struct TXMTrustcacheBypassTests {
    private static let trustcache = "txm-boot-trustcache_bypass"
    private static let selector24 = "txm-boot-selector24_bypass"

    /// Selector 24 with its hash flags call. The bypass rewrites the two words behind
    /// the prologue and branches from there to the epilogue.
    private static let handler: [UInt32] = [
        0xD503_237F, // pacibsp
        0xD101_03FF, // sub sp, sp, #0x40
        0xA902_4FF4, // stp x20, x19, [sp, #0x20]
        0xA903_7BFD, // stp x29, x30, [sp, #0x30]
        0x9100_C3FD, // add x29, sp, #0x30
        0xAA00_03F4, // mov x20, x0
        0xD503_201F, // nop
        0xF940_1E81, // ldr x1, [x20, #0x38]
        0x9100_13E2, // add x2, sp, #4
        0x9400_0009, // bl other
        0xA943_0680, // ldp x0, x1, [x20, #0x30]
        0x9100_23E2, // add x2, sp, #8
        0x9400_0006, // bl other
        0x5280_1420, // mov w0, #0xa1
        0xA943_7BFD, // ldp x29, x30, [sp, #0x30]
        0xA942_4FF4, // ldp x20, x19, [sp, #0x20]
        0x9101_03FF, // add sp, sp, #0x40
        0xD65F_0FFF, // retab
        // other:
        0xD503_201F, // nop
        0xD65F_03C0, // ret
    ]
    private static let flagsCall = 9 * 4

    private func patcher(enabled: Set<String>) -> TXMDevPatcher {
        let image = Self.handler.reduce(into: Data()) { $0.append(ARM64.encodeU32($1)) }
        let patcher = TXMDevPatcher(data: image, verbose: false)
        patcher.gate = VPhonePatchGate(declared: [Self.trustcache, Self.selector24], enabled: enabled)
        return patcher
    }

    @Test func `the call behind the early return is not needed`() throws {
        let patcher = patcher(enabled: [Self.trustcache, Self.selector24])
        try patcher.patchTrustcacheBypass()
        patcher.patchSelector24ForcePass()
        #expect(patcher.patches.map(\.patchID) == [Self.selector24 + ".mov", Self.selector24 + ".b"])
        #expect(patcher.patchesNotNeeded.keys.sorted() == [Self.trustcache])
    }

    /// Without the early return the call runs.
    @Test func `it is written when the selector 24 bypass is off`() throws {
        let patcher = patcher(enabled: [Self.trustcache])
        try patcher.patchTrustcacheBypass()
        patcher.patchSelector24ForcePass()
        #expect(patcher.patches.map(\.patchID) == [Self.trustcache])
        #expect(patcher.patches.map(\.fileOffset) == [Self.flagsCall])
        #expect(patcher.patchesNotNeeded.isEmpty)
    }
}
