// SyntheticUserlandKernel.swift — A kernel that offers its userland what a test names.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

extension SyntheticKernel {
    /// The places `KernelUserlandInterface.read` looks at, with the values of `interface`.
    init(offering interface: KernelUserlandInterface) throws {
        self.init()
        if let size = interface.frameSize {
            try function("swap", Self.rejecting([.word(Self.word(ARM64Encoder.encodeCmpWImmediate(rn: 2, imm12: size)))]))
            data.append(.init(name: "methods", content: Self.methodRow("swap", size: size)))
        }
        if let size = interface.sharedRegionSize {
            try function("in shared region", Self.regionCheck(size: size))
        }
        if let version = interface.diskImagesInterface {
            strings.append(.init(name: "abi", content: "%s: Incompatible client: expected ABI version %u, got %u"))
            try function("disk image client", Self.interfaceCheck(version: version))
        }
        if let tag = interface.mobileAssetTag {
            try addMobileAssetChips(tag: tag)
        }
        if interface.asksContainerManager {
            strings.append(.init(name: "upcall", content: "failed to upcall to containermanagerd: %d"))
        }
    }

    static func word(_ data: Data?) throws -> UInt32 {
        try #require(data).loadLE(UInt32.self, at: 0)
    }

    /// {handler, 0 scalars in, size, 0, 0}, as in an external method table.
    static func methodRow(_ handler: String, size: UInt32) -> [Quad] {
        [.signed(handler, 0x1234), .value(UInt64(size) << 32), .value(0)]
    }

    /// `check` sets the flags; only equal goes on.
    private static func rejecting(_ check: [Code]) -> [Code] {
        [.word(ARM64.pacibspU32)] + check
            + [.branch(.ne, "reject"), .word(ARM64.retabU32), .label("reject"), .word(ARM64.retabU32)]
    }

    static func interfaceCheck(version: UInt32) throws -> [Code] {
        try [
            .word(ARM64.pacibspU32), .word(word(ARM64Encoder.encodeCmpWImmediate(rn: 8, imm12: version))),
            .branch(.ne, "reject"), .word(ARM64.retabU32), .label("reject"), .address(0, "abi"), .word(ARM64.retabU32),
        ]
    }

    /// `x0 - 0x180000000 < size`. Some kernels add the negated base instead.
    static func regionCheck(size: UInt64, addingNegatedBase: Bool = false) throws -> [Code] {
        let base: [Data?] = addingNegatedBase ? [
            ARM64Encoder.encodeMovzX(rd: 8, imm16: 0xFFFF, shift: 48), ARM64Encoder.encodeMovkX(rd: 8, imm16: 0xFFFE, shift: 32),
            ARM64Encoder.encodeMovkX(rd: 8, imm16: 0x8000, shift: 16),
        ] : [ARM64Encoder.encodeMovXOnes(rd: 8, value: 0x1_8000_0000)]
        let bound: [Data?] = [
            ARM64Encoder.encodeMovzX(rd: 10, imm16: UInt16(size >> 16 & 0xFFFF), shift: 16),
            ARM64Encoder.encodeMovkX(rd: 10, imm16: UInt16(size >> 32 & 0xFFFF), shift: 32),
        ]
        let relative = [
            ARM64Encoder.encodeAddSubXShifted(subtract: !addingNegatedBase, rd: 9, rn: 0, rm: 8),
        ]
        let words = try (base + relative + bound + [ARM64Encoder.encodeCmpX(rn: 9, rm: 10)]).map { try Code.word(word($0)) }
        return [.word(ARM64.pacibspU32)] + words
            + [.branch(.hs, "outside"), .word(ARM64.retabU32), .label("outside"), .word(ARM64.retabU32)]
    }

    private mutating func addMobileAssetChips(tag: String) throws {
        func quad(_ tag: String) throws -> Quad {
            try #require(tag.utf8.count == 4)
            return .value(tag.utf8.reduce(0) { $0 << 8 | UInt64($1) })
        }
        strings.append(.init(name: "vma2 name", content: "CHIP_CRYPTEX1_MOBILE_ASSET_VMA2"))
        strings.append(.init(name: "dfu name", content: "CHIP_CRYPTEX1_MOBILE_ASSET_DFU_VMA2"))
        let middle = [Quad](repeating: .value(0), count: 7)
        try data.append(.init(name: "vma2", content: [quad(tag), .pointer("vma2 name"), .value(1)] + middle + [.pointer("dfu")]))
        try data.append(.init(name: "dfu", content: [
            quad(tag == "c1ma" ? "c1md" : "c1dv"), .pointer("dfu name"), .value(1),
        ] + middle + [.value(0)]))
    }
}
