// ARM64EncoderTests.swift — every ARM64Encoder output asserted against keystone.
//
// The expected words below are keystone-engine's. They are frozen constants,
// not a live call: they were taken at repo commit `78cbeea` from the repo venv,
// one instruction at a time —
//
//   .venv/bin/python3 -c "from keystone import *; \
//     ks = Ks(KS_ARCH_ARM64, KS_MODE_LITTLE_ENDIAN); print(ks.asm('cset w0, eq')[0])"
//
// keystone is what the Python patchers called, so agreement with it is the
// migration's correctness bar: a disagreement is a bug in ARM64Encoder. Nothing
// in this file runs Python, so the bar survived `scripts/patchers/` leaving.
//
// `asmCallSiteCases` is not an arbitrary sample — it is the closed set of
// instructions the 19 patchers in scripts/patchers/ assembled at 78cbeea, one
// entry per `asm(...)` / `asm_at(...)` call site, each tagged with that site.
// `operandCoverageCases` then exercises the rest of each encoder's operand range
// (encoding-boundary immediates, backward branches, every shift amount), because
// the call sites alone leave most fields pinned at one value.
//
// `encodeMovkX` and `encodeStpX` came after the Python was gone. Their words
// are keystone 0.9.2 (Homebrew `keystone`) through a ten-line C driver outside
// the repository: `ks_asm` on the KS_ARCH_ARM64 / KS_MODE_LITTLE_ENDIAN engine,
// one instruction per line. The same driver reproduced the kernel's own bytes for
// `mov x26, #0x180000000`, `dup v0.2d, x22` and `str q0, [sp, #0x70]` before
// it was trusted with these. `encodeLdpX` and `encodeMrsTPIDREL1` are from
// `kstool arm64` of the same version. Keystone refuses every LSE atomic, so the
// words of `encodeLdsetW` are Apple clang's (`.arch armv8.1-a`).

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("V201 floating-point pacing encoder")
struct ARM64FramePacingEncoderTests {
    // Independently assembled with Keystone 0.9.2's native C API and clang/as.
    @Test func `signed double conversion preserves rounding and register fields`() {
        #expect(ARM64Encoder.encodeFcvtzsXFromD(rd: 10, rn: 0) == ARM64.encodeU32(0x9E78_000A))
        #expect(ARM64Encoder.encodeFcvtzsXFromD(rd: 0, rn: 0) == ARM64.encodeU32(0x9E78_0000))
        #expect(ARM64Encoder.encodeFcvtzsXFromD(rd: 30, rn: 31) == ARM64.encodeU32(0x9E78_03FE))
        #expect(ARM64Encoder.encodeFcvtzsXFromD(rd: 31, rn: 31) == ARM64.encodeU32(0x9E78_03FF))
        #expect(ARM64Encoder.encodeFcvtzsXFromD(rd: -1, rn: 0) == nil)
        #expect(ARM64Encoder.encodeFcvtzsXFromD(rd: 32, rn: 0) == nil)
        #expect(ARM64Encoder.encodeFcvtzsXFromD(rd: 0, rn: -1) == nil)
        #expect(ARM64Encoder.encodeFcvtzsXFromD(rd: 0, rn: 32) == nil)
    }
}

// Frozen from Keystone 0.9.2 (`kstool arm64 "<insn>"`) outside the repository; also round-tripped through Capstone.
@Suite("VirtIO balloon zflags bit-clear encoder")
struct ARM64VirtioBalloonEncoderTests {
    @Test func `matches Keystone and decodes shifted right operand`() throws {
        let cases: [(UInt32, UInt32, Data?)] = [
            (0x0A7A_7503, 29, ARM64Encoder.encodeBicWShiftedRight(rd: 3, rn: 8, rm: 26, lsr: 29)),
            (0x0A62_0020, 0, ARM64Encoder.encodeBicWShiftedRight(rd: 0, rn: 1, rm: 2, lsr: 0)),
            (0x0A62_0420, 1, ARM64Encoder.encodeBicWShiftedRight(rd: 0, rn: 1, rm: 2, lsr: 1)),
            (0x0A60_7FFE, 31, ARM64Encoder.encodeBicWShiftedRight(rd: 30, rn: 31, rm: 0, lsr: 31)),
        ]
        let disasm = ARM64Disassembler()
        for (word, shift, encoded) in cases {
            let bytes = try #require(encoded)
            #expect(bytes == ARM64.encodeU32(word))
            let insn = try #require(disasm.disassembleOne(bytes))
            #expect(insn.mnemonic == "bic")
            if shift > 0 {
                #expect(insn.detail?.operands.last?.shift.type == .lsr)
                #expect(insn.detail?.operands.last?.shift.amount == shift)
            }
        }
        #expect(ARM64Encoder.encodeBicWShiftedRight(rd: 32, rn: 0, rm: 0, lsr: 0) == nil)
        #expect(ARM64Encoder.encodeBicWShiftedRight(rd: 0, rn: 32, rm: 0, lsr: 0) == nil)
        #expect(ARM64Encoder.encodeBicWShiftedRight(rd: 0, rn: 0, rm: 32, lsr: 0) == nil)
        #expect(ARM64Encoder.encodeBicWShiftedRight(rd: 0, rn: 0, rm: 0, lsr: 32) == nil)
    }
}

// Keystone 0.9.2, native ks_asm driver; also decoded through Capstone.
@Suite("GLES viewport floating point encoders")
struct ARM64ViewportEncoderTests {
    @Test func `scalar conversion matches Keystone and semantic operands`() {
        let cases: [(String, UInt32, Data?)] = [
            ("fcvt", 0x1E22_C042, ARM64Encoder.encodeFcvtDFromS(rd: 2, rn: 2)),
            ("fcvt", 0x1E22_C01F, ARM64Encoder.encodeFcvtDFromS(rd: 31, rn: 0)),
            ("fcvt", 0x1E22_C3E0, ARM64Encoder.encodeFcvtDFromS(rd: 0, rn: 31)),
            ("fadd", 0x1E62_2842, ARM64Encoder.encodeFaddSubD(subtract: false, rd: 2, rn: 2, rm: 2)),
            ("fadd", 0x1E7E_281F, ARM64Encoder.encodeFaddSubD(subtract: false, rd: 31, rn: 0, rm: 30)),
            ("fsub", 0x1E63_3842, ARM64Encoder.encodeFaddSubD(subtract: true, rd: 2, rn: 2, rm: 3)),
            ("fsub", 0x1E7E_3BE0, ARM64Encoder.encodeFaddSubD(subtract: true, rd: 0, rn: 31, rm: 30)),
        ]
        for (mnemonic, word, encoded) in cases {
            #expect(encoded == ARM64.encodeU32(word))
            #expect(ARM64Disassembler().disassembleOne(encoded!)?.mnemonic == mnemonic)
        }
        let converted = ARM64Disassembler().disassembleOne(cases[0].2!)!
        #expect(converted.detail?.operands.map(\.reg) == [.d(2), .s(2)])
        #expect(ARM64Encoder.encodeFcvtDFromS(rd: 32, rn: 0) == nil)
        #expect(ARM64Encoder.encodeFcvtDFromS(rd: 0, rn: 32) == nil)
        #expect(ARM64Encoder.encodeFaddSubD(subtract: false, rd: 32, rn: 0, rm: 0) == nil)
        #expect(ARM64Encoder.encodeFaddSubD(subtract: true, rd: 0, rn: 32, rm: 0) == nil)
        #expect(ARM64Encoder.encodeFaddSubD(subtract: true, rd: 0, rn: 0, rm: 32) == nil)
    }
}

@Suite("GLES blit position encoders")
struct ARM64BlitEncoderTests {
    // Independently assembled with Keystone 0.9.2's native C API.
    @Test func `matches Keystone and rejects unencodable operands`() throws {
        let cases: [(String, UInt32, Data?)] = [
            ("ldrh", 0x7941_6A10, ARM64Encoder.encodeLdrHUnsignedOffset(rt: 16, rn: 16, offset: 180)),
            ("ldr", 0x3DC0_1440, ARM64Encoder.encodeLoadStoreSIMD(load: true, quad: true, rt: 0, rn: 2, offset: 80)),
            ("str", 0x3D80_17E0, ARM64Encoder.encodeLoadStoreSIMD(load: false, quad: true, rt: 0, rn: 31, offset: 80)),
            ("ldr", 0xBD40_5440, ARM64Encoder.encodeLoadStoreSIMD(load: true, quad: false, rt: 0, rn: 2, offset: 84)),
            ("str", 0xBD00_57E0, ARM64Encoder.encodeLoadStoreSIMD(load: false, quad: false, rt: 0, rn: 31, offset: 84)),
            ("ucvtf", 0x1E23_0207, ARM64Encoder.encodeUcvtfSFromW(rd: 7, rn: 16)),
            ("fsub", 0x1E20_38E0, ARM64Encoder.encodeFsubS(rd: 0, rn: 7, rm: 0)),
        ]
        for (mnemonic, word, encoded) in cases {
            #expect(encoded == ARM64.encodeU32(word))
            #expect(try ARM64Disassembler().disassembleOne(#require(encoded))?.mnemonic == mnemonic)
        }
        for offset: UInt32 in [1, 8192, .max] {
            #expect(ARM64Encoder.encodeLdrHUnsignedOffset(rt: 0, rn: 0, offset: offset) == nil)
        }
        for quad in [false, true] {
            let scale: UInt32 = quad ? 16 : 4
            for offset in [scale - 1, scale * 4096] {
                #expect(ARM64Encoder.encodeLoadStoreSIMD(load: true, quad: quad, rt: 0, rn: 0, offset: offset) == nil)
            }
        }
        #expect(ARM64Encoder.encodeUcvtfSFromW(rd: 32, rn: 0) == nil)
        #expect(ARM64Encoder.encodeFsubS(rd: 0, rn: 0, rm: 32) == nil)
    }
}

// LDR literal and BR cases below were checked using the same native Keystone
// 0.9.2 C driver, outside the repository, for the iOS 16 IOSurface transport stub.

@Suite("Literal transport stub encoders")
struct ARM64LiteralStubTests {
    @Test func `Keystone checked literal load and branch operands`() {
        #expect(ARM64Encoder.encodeLdrXLiteral(rt: 16, from: 0, to: 8) == ARM64.encodeU32(0x5800_0050))
        #expect(ARM64Encoder.encodeLdrXLiteral(rt: 0, from: 0, to: -1048576) == ARM64.encodeU32(0x5880_0000))
        #expect(ARM64Encoder.encodeLdrXLiteral(rt: 30, from: 0, to: 1048572) == ARM64.encodeU32(0x587F_FFFE))
        #expect(ARM64Encoder.encodeBR(rn: 16) == ARM64.encodeU32(0xD61F_0200))
        #expect(ARM64Encoder.encodeBR(rn: 0) == ARM64.encodeU32(0xD61F_0000))
        #expect(ARM64Encoder.encodeBR(rn: 30) == ARM64.encodeU32(0xD61F_03C0))
        #expect(ARM64Encoder.encodeBR(rn: 31) == nil)
        #expect(ARM64Encoder.encodeLdrXLiteral(rt: 32, from: 0, to: 8) == nil)
        #expect(ARM64Encoder.encodeLdrXLiteral(rt: 16, from: 0, to: 7) == nil)
        #expect(ARM64Encoder.encodeLdrXLiteral(rt: 16, from: 0, to: 1048576) == nil)
        #expect(ARM64Encoder.encodeLdrXLiteral(rt: 16, from: 0, to: -1048580) == nil)
    }
}

// MARK: - Case Model

/// One encoder output paired with the keystone encoding of the same instruction.
struct ARM64EncodingCase: Sendable, CustomStringConvertible {
    /// The assembly the Python patcher passed to keystone.
    let source: String
    /// keystone-engine's encoding of `source` (at `address`, where it matters).
    let keystone: UInt32
    /// What `ARM64Encoder` produced; nil means the encoder refused.
    let encoded: Data?
    /// The patcher call site this instruction comes from, or the field being covered.
    let origin: String

    var description: String {
        "\(source)  [\(origin)]"
    }
}

private func word(_ data: Data) -> UInt32 {
    let bytes = [UInt8](data)
    return UInt32(bytes[0])
        | UInt32(bytes[1]) << 8
        | UInt32(bytes[2]) << 16
        | UInt32(bytes[3]) << 24
}

// MARK: - Parity Against Keystone

struct ARM64EncoderKeystoneParityTests {
    // MARK: The instructions the patchers assemble

    /// Every distinct `asm(...)` / `asm_at(...)` instruction that was in
    /// scripts/patchers/ at 78cbeea, the last commit that carried it. The three
    /// fixed ones (`nop`, `ret`, `mov x0, #1`) live in ARM64Constants and are
    /// checked in `constantsMatchKeystone` below.
    ///
    /// `origin` names the patcher and the Python expression, not a line number.
    /// The set was derived with `grep -rnE '\basm(_at)?\(' scripts/patchers/`;
    /// that tree is gone, so re-derive from `git show 78cbeea:scripts/patchers`.
    static let asmCallSiteCases: [ARM64EncodingCase] = [
        // asm("mov w0, #0\nret") — force the camera check to return 0
        ARM64EncodingCase(
            source: "mov w0, #0",
            keystone: 0x5280_0000,
            encoded: ARM64Encoder.encodeMovzW(rd: 0, imm16: 0),
            origin: #"camera_dsc asm("mov w0, #0\nret")"#,
        ),
        // asm("mov w0, #3\nret")
        ARM64EncodingCase(
            source: "mov w0, #3",
            keystone: 0x5280_0060,
            encoded: ARM64Encoder.encodeMovzW(rd: 0, imm16: 3),
            origin: #"camera_dsc asm("mov w0, #3\nret")"#,
        ),
        // asm_at(f"b #{kern_va}", pub_va) — redirect the public stub at its own address
        ARM64EncodingCase(
            source: "b #0x1010 @0x1000",
            keystone: 0x1400_0004,
            encoded: ARM64Encoder.encodeB(from: 0x1000, to: 0x1010),
            origin: #"iomfb_force_kern asm_at("b #{kern_va}", pub_va)"#,
        ),
        // asm_at(f"b #0x{patch_target:X}", patch_off) — the same shape, backwards
        ARM64EncodingCase(
            source: "b #0x1000 @0x2000",
            keystone: 0x17FF_FC00,
            encoded: ARM64Encoder.encodeB(from: 0x2000, to: 0x1000),
            origin: #"jetsam asm_at("b #{patch_target}", patch_off)"#,
        ),
        // asm(f"mov w3, #{target_size}"), where TARGET_SIZE == 0x588
        ARM64EncodingCase(
            source: "mov w3, #0x588",
            keystone: 0x5280_B103,
            encoded: ARM64Encoder.encodeMovzW(rd: 3, imm16: 0x588),
            origin: #"iomfb_swapend asm("mov w3, #{target_size}")"#,
        ),
        // The next seven build the SwapEnd call-setup sequence in _self_test().
        ARM64EncodingCase(
            source: "ldr w0, [x0, #0x14]",
            keystone: 0xB940_1400,
            encoded: ARM64Encoder.encodeLdrWUnsignedOffset(rt: 0, rn: 0, offset: 0x14),
            origin: #"iomfb_swapend asm("ldr w0, [x0, #0x14]")"#,
        ),
        ARM64EncodingCase(
            source: "add x2, x19, #0x18",
            keystone: 0x9100_6262,
            encoded: ARM64Encoder.encodeAddImm12(rd: 2, rn: 19, imm12: 0x18),
            origin: #"iomfb_swapend asm("add x2, x19, #0x18")"#,
        ),
        ARM64EncodingCase(
            source: "mov w1, #5",
            keystone: 0x5280_00A1,
            encoded: ARM64Encoder.encodeMovzW(rd: 1, imm16: 5),
            origin: #"iomfb_swapend asm("mov w1, #5")"#,
        ),
        ARM64EncodingCase(
            source: "mov w3, #0x548",
            keystone: 0x5280_A903,
            encoded: ARM64Encoder.encodeMovzW(rd: 3, imm16: 0x548),
            origin: #"iomfb_swapend asm("mov w3, #0x548")"#,
        ),
        ARM64EncodingCase(
            source: "mov x4, #0",
            keystone: 0xD280_0004,
            encoded: ARM64Encoder.encodeMovzX(rd: 4, imm16: 0),
            origin: #"iomfb_swapend asm("mov x4, #0")"#,
        ),
        ARM64EncodingCase(
            source: "mov x5, #0",
            keystone: 0xD280_0005,
            encoded: ARM64Encoder.encodeMovzX(rd: 5, imm16: 0),
            origin: #"iomfb_swapend asm("mov x5, #0")"#,
        ),
        // asm("bl #0x40") — plain asm(), so keystone assembles it at address 0.
        ARM64EncodingCase(
            source: "bl #0x40 @0x0",
            keystone: 0x9400_0010,
            encoded: ARM64Encoder.encodeBL(from: 0, to: 0x40),
            origin: #"iomfb_swapend asm("bl #0x40")"#,
        ),
        // asm(f"mov {m['cset_reg']}, #1") — cset_reg is always a W register; the
        // matcher rejects any destination that does not start with "w".
        ARM64EncodingCase(
            source: "mov w8, #1",
            keystone: 0x5280_0028,
            encoded: ARM64Encoder.encodeMovzW(rd: 8, imm16: 1),
            origin: #"watchdogd asm("mov {cset_reg}, #1")"#,
        ),
        // asm("cset w0, eq") — the one instruction with no encoder before this change
        ARM64EncodingCase(
            source: "cset w0, eq",
            keystone: 0x1A9F_17E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .eq),
            origin: #"xpc_lwcr asm("cset w0, eq")"#,
        ),
    ]

    // MARK: The rest of each encoder's operand range

    static let operandCoverageCases: [ARM64EncodingCase] = [
        // --- encodeB: both signs, and both ends of the imm26 range -------
        ARM64EncodingCase(
            source: "b #0x7FFFFFC @0x0",
            keystone: 0x15FF_FFFF,
            encoded: ARM64Encoder.encodeB(from: 0, to: 0x7FFFFFC),
            origin: "B max forward",
        ),
        ARM64EncodingCase(
            source: "b #0x0 @0x8000000",
            keystone: 0x1600_0000,
            encoded: ARM64Encoder.encodeB(from: 0x8000000, to: 0),
            origin: "B max backward",
        ),
        // --- encodeBL ----------------------------------------------------
        ARM64EncodingCase(
            source: "bl #0x1100 @0x1000",
            keystone: 0x9400_0040,
            encoded: ARM64Encoder.encodeBL(from: 0x1000, to: 0x1100),
            origin: "BL forward",
        ),
        ARM64EncodingCase(
            source: "bl #0x2000 @0x3000",
            keystone: 0x97FF_FC00,
            encoded: ARM64Encoder.encodeBL(from: 0x3000, to: 0x2000),
            origin: "BL backward",
        ),
        // --- encodeTestBitBranch: b5 both ways, TBZ and TBNZ, both signs --
        ARM64EncodingCase(
            source: "tbz w8, #0xb, #0x14",
            keystone: 0x3658_00A8,
            encoded: ARM64Encoder.encodeTestBitBranch(
                nonzero: false,
                register: 8,
                bit: 11,
                from: 0,
                to: 0x14,
            ),
            origin: "TBZ W, bit<32",
        ),
        ARM64EncodingCase(
            source: "tbz w8, #0xa, #0x14",
            keystone: 0x3650_00A8,
            encoded: ARM64Encoder.encodeTestBitBranch(
                nonzero: false,
                register: 8,
                bit: 10,
                from: 0,
                to: 0x14,
            ),
            origin: "TBZ W, bit<32",
        ),
        ARM64EncodingCase(
            source: "tbnz w0, #0, #0x8",
            keystone: 0x3700_0040,
            encoded: ARM64Encoder.encodeTestBitBranch(
                nonzero: true,
                register: 0,
                bit: 0,
                from: 0,
                to: 8,
            ),
            origin: "TBNZ bit 0",
        ),
        ARM64EncodingCase(
            source: "tbz x9, #32, #0x40",
            keystone: 0xB600_0209,
            encoded: ARM64Encoder.encodeTestBitBranch(
                nonzero: false,
                register: 9,
                bit: 32,
                from: 0,
                to: 0x40,
            ),
            origin: "TBZ X, b5 set",
        ),
        ARM64EncodingCase(
            source: "tbnz x3, #63, #0x0 @0x100",
            keystone: 0xB7FF_F803,
            encoded: ARM64Encoder.encodeTestBitBranch(
                nonzero: true,
                register: 3,
                bit: 63,
                from: 0x100,
                to: 0,
            ),
            origin: "TBNZ bit 63, backward",
        ),
        // --- encodeADRP: forward, backward, and same page ----------------
        ARM64EncodingCase(
            source: "adrp x2, #0x5000 @0x1000",
            keystone: 0x9000_0022,
            encoded: ARM64Encoder.encodeADRP(rd: 2, pc: 0x1000, target: 0x5000),
            origin: "ADRP forward",
        ),
        ARM64EncodingCase(
            source: "adrp x0, #0x1000 @0x9000",
            keystone: 0x90FF_FFC0,
            encoded: ARM64Encoder.encodeADRP(rd: 0, pc: 0x9000, target: 0x1000),
            origin: "ADRP backward",
        ),
        ARM64EncodingCase(
            source: "adrp x17, #0x1000 @0x1FFF",
            keystone: 0x9000_0011,
            encoded: ARM64Encoder.encodeADRP(rd: 17, pc: 0x1FFF, target: 0x1000),
            origin: "ADRP same page, unaligned PC",
        ),
        // --- encodeAddImm12 ----------------------------------------------
        ARM64EncodingCase(
            source: "add x2, x2, #0xabc",
            keystone: 0x912A_F042,
            encoded: ARM64Encoder.encodeAddImm12(rd: 2, rn: 2, imm12: 0xABC),
            origin: "ADD imm12",
        ),
        ARM64EncodingCase(
            source: "add x0, x0, #0",
            keystone: 0x9100_0000,
            encoded: ARM64Encoder.encodeAddImm12(rd: 0, rn: 0, imm12: 0),
            origin: "ADD imm12 = 0",
        ),
        // --- encodeMovzW / encodeMovzX: every legal hw --------------------
        ARM64EncodingCase(
            source: "movz w5, #0x1234, lsl #16",
            keystone: 0x52A2_4685,
            encoded: ARM64Encoder.encodeMovzW(rd: 5, imm16: 0x1234, shift: 16),
            origin: "MOVZ W hw=1",
        ),
        ARM64EncodingCase(
            source: "movz x3, #0x4000",
            keystone: 0xD288_0003,
            encoded: ARM64Encoder.encodeMovzX(rd: 3, imm16: 0x4000, shift: 0),
            origin: "MOVZ X hw=0",
        ),
        ARM64EncodingCase(
            source: "movz x9, #0xbeef, lsl #32",
            keystone: 0xD2D7_DDE9,
            encoded: ARM64Encoder.encodeMovzX(rd: 9, imm16: 0xBEEF, shift: 32),
            origin: "MOVZ X hw=2",
        ),
        ARM64EncodingCase(
            source: "movz x1, #0xdead, lsl #48",
            keystone: 0xD2FB_D5A1,
            encoded: ARM64Encoder.encodeMovzX(rd: 1, imm16: 0xDEAD, shift: 48),
            origin: "MOVZ X hw=3",
        ),
        // --- encodeMovX ---------------------------------------------------
        ARM64EncodingCase(
            source: "mov x0, x20",
            keystone: 0xAA14_03E0,
            encoded: ARM64Encoder.encodeMovX(rd: 0, rm: 20),
            origin: "MOV X reg",
        ),
        ARM64EncodingCase(
            source: "mov x9, xzr",
            keystone: 0xAA1F_03E9,
            encoded: ARM64Encoder.encodeMovX(rd: 9, rm: 31),
            origin: "MOV X from XZR",
        ),
        ARM64EncodingCase(
            source: "mov x30, x1",
            keystone: 0xAA01_03FE,
            encoded: ARM64Encoder.encodeMovX(rd: 30, rm: 1),
            origin: "MOV X high Rd",
        ),
        // --- encodeCsetW: all 14 conditions, plus other destinations ------
        ARM64EncodingCase(
            source: "cset w0, ne",
            keystone: 0x1A9F_07E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .ne), origin: "CSET ne",
        ),
        ARM64EncodingCase(
            source: "cset w0, hs",
            keystone: 0x1A9F_37E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .hs), origin: "CSET hs",
        ),
        ARM64EncodingCase(
            source: "cset w0, lo",
            keystone: 0x1A9F_27E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .lo), origin: "CSET lo",
        ),
        ARM64EncodingCase(
            source: "cset w0, mi",
            keystone: 0x1A9F_57E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .mi), origin: "CSET mi",
        ),
        ARM64EncodingCase(
            source: "cset w0, pl",
            keystone: 0x1A9F_47E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .pl), origin: "CSET pl",
        ),
        ARM64EncodingCase(
            source: "cset w0, vs",
            keystone: 0x1A9F_77E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .vs), origin: "CSET vs",
        ),
        ARM64EncodingCase(
            source: "cset w0, vc",
            keystone: 0x1A9F_67E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .vc), origin: "CSET vc",
        ),
        ARM64EncodingCase(
            source: "cset w0, hi",
            keystone: 0x1A9F_97E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .hi), origin: "CSET hi",
        ),
        ARM64EncodingCase(
            source: "cset w0, ls",
            keystone: 0x1A9F_87E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .ls), origin: "CSET ls",
        ),
        ARM64EncodingCase(
            source: "cset w0, ge",
            keystone: 0x1A9F_B7E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .ge), origin: "CSET ge",
        ),
        ARM64EncodingCase(
            source: "cset w0, lt",
            keystone: 0x1A9F_A7E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .lt), origin: "CSET lt",
        ),
        ARM64EncodingCase(
            source: "cset w0, gt",
            keystone: 0x1A9F_D7E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .gt), origin: "CSET gt",
        ),
        ARM64EncodingCase(
            source: "cset w0, le",
            keystone: 0x1A9F_C7E0,
            encoded: ARM64Encoder.encodeCsetW(rd: 0, condition: .le), origin: "CSET le",
        ),
        ARM64EncodingCase(
            source: "cset w8, ne",
            keystone: 0x1A9F_07E8,
            encoded: ARM64Encoder.encodeCsetW(rd: 8, condition: .ne), origin: "CSET Rd=8",
        ),
        ARM64EncodingCase(
            source: "cset w19, eq",
            keystone: 0x1A9F_17F3,
            encoded: ARM64Encoder.encodeCsetW(rd: 19, condition: .eq), origin: "CSET Rd=19",
        ),
        // --- encodeLdrWUnsignedOffset: zero, SP base, both imm12 ends -----
        ARM64EncodingCase(
            source: "ldr w7, [x19]",
            keystone: 0xB940_0267,
            encoded: ARM64Encoder.encodeLdrWUnsignedOffset(rt: 7, rn: 19, offset: 0),
            origin: "LDR W offset 0",
        ),
        ARM64EncodingCase(
            source: "ldr w8, [sp, #0xcc]",
            keystone: 0xB940_CFE8,
            encoded: ARM64Encoder.encodeLdrWUnsignedOffset(rt: 8, rn: 31, offset: 0xCC),
            origin: "LDR W base = SP",
        ),
        ARM64EncodingCase(
            source: "ldr w8, [x0, #0x454]",
            keystone: 0xB944_5408,
            encoded: ARM64Encoder.encodeLdrWUnsignedOffset(rt: 8, rn: 0, offset: 0x454),
            origin: "LDR W mid offset",
        ),
        ARM64EncodingCase(
            source: "ldr w30, [x29, #0x3ffc]",
            keystone: 0xB97F_FFBE,
            encoded: ARM64Encoder.encodeLdrWUnsignedOffset(rt: 30, rn: 29, offset: 0x3FFC),
            origin: "LDR W max imm12",
        ),
        // --- the shared region size patch, and encodeMovkX's lanes ----------
        ARM64EncodingCase(
            source: "movz x22, #0xc000, lsl #16",
            keystone: 0xD2B8_0016,
            encoded: ARM64Encoder.encodeMovzX(rd: 22, imm16: 0xC000, shift: 16),
            origin: "kernel-boot-shared_region_size size movz lo",
        ),
        ARM64EncodingCase(
            source: "movk x22, #0x1, lsl #32",
            keystone: 0xF2C0_0036,
            encoded: ARM64Encoder.encodeMovkX(rd: 22, imm16: 0x1, shift: 32),
            origin: "kernel-boot-shared_region_size size movk hi",
        ),
        ARM64EncodingCase(
            source: "movk x0, #0xffff",
            keystone: 0xF29F_FFE0,
            encoded: ARM64Encoder.encodeMovkX(rd: 0, imm16: 0xFFFF, shift: 0),
            origin: "MOVK X hw=0",
        ),
        ARM64EncodingCase(
            source: "movk x9, #0xbeef, lsl #16",
            keystone: 0xF2B7_DDE9,
            encoded: ARM64Encoder.encodeMovkX(rd: 9, imm16: 0xBEEF, shift: 16),
            origin: "MOVK X hw=1",
        ),
        ARM64EncodingCase(
            source: "movk x30, #0x1234, lsl #48",
            keystone: 0xF2E2_469E,
            encoded: ARM64Encoder.encodeMovkX(rd: 30, imm16: 0x1234, shift: 48),
            origin: "MOVK X hw=3",
        ),
        // --- encodeStpX: the patch's store, zero, both imm7 ends ----------
        ARM64EncodingCase(
            source: "stp x26, x22, [sp, #0x70]",
            keystone: 0xA907_5BFA,
            encoded: ARM64Encoder.encodeStpX(rt1: 26, rt2: 22, rn: 31, offset: 0x70),
            origin: "kernel-boot-shared_region_size stp",
        ),
        ARM64EncodingCase(
            source: "stp x3, x4, [x5]",
            keystone: 0xA900_10A3,
            encoded: ARM64Encoder.encodeStpX(rt1: 3, rt2: 4, rn: 5, offset: 0),
            origin: "STP X offset 0",
        ),
        ARM64EncodingCase(
            source: "stp x0, x1, [x2, #-0x200]",
            keystone: 0xA920_0440,
            encoded: ARM64Encoder.encodeStpX(rt1: 0, rt2: 1, rn: 2, offset: -0x200),
            origin: "STP X min imm7",
        ),
        ARM64EncodingCase(
            source: "stp x29, x30, [sp, #0x1f8]",
            keystone: 0xA91F_FBFD,
            encoded: ARM64Encoder.encodeStpX(rt1: 29, rt2: 30, rn: 31, offset: 0x1F8),
            origin: "STP X max imm7",
        ),
        // --- encodeLdpX: the patch's restore, zero, both imm7 ends --------
        ARM64EncodingCase(
            source: "ldp x0, x1, [sp, #0x10]",
            keystone: 0xA941_07E0,
            encoded: ARM64Encoder.encodeLdpX(rt1: 0, rt2: 1, rn: 31, offset: 0x10),
            origin: "kernel-boot-hook_cred_label restore",
        ),
        ARM64EncodingCase(
            source: "ldp x3, x4, [x5]",
            keystone: 0xA940_10A3,
            encoded: ARM64Encoder.encodeLdpX(rt1: 3, rt2: 4, rn: 5, offset: 0),
            origin: "LDP X offset 0",
        ),
        ARM64EncodingCase(
            source: "ldp x0, x1, [x2, #-0x200]",
            keystone: 0xA960_0440,
            encoded: ARM64Encoder.encodeLdpX(rt1: 0, rt2: 1, rn: 2, offset: -0x200),
            origin: "LDP X min imm7",
        ),
        ARM64EncodingCase(
            source: "ldp x29, x30, [sp, #0x1f8]",
            keystone: 0xA95F_FBFD,
            encoded: ARM64Encoder.encodeLdpX(rt1: 29, rt2: 30, rn: 31, offset: 0x1F8),
            origin: "LDP X max imm7",
        ),
        // --- encodeMrsTPIDREL1 --------------------------------------------
        ARM64EncodingCase(
            source: "mrs x8, tpidr_el1",
            keystone: 0xD538_D088,
            encoded: ARM64Encoder.encodeMrsTPIDREL1(rt: 8),
            origin: "kernel-boot-fpfs_scoped_open thread",
        ),
        ARM64EncodingCase(
            source: "mrs x0, tpidr_el1",
            keystone: 0xD538_D080,
            encoded: ARM64Encoder.encodeMrsTPIDREL1(rt: 0),
            origin: "MRS TPIDR_EL1 lowest Rt",
        ),
        ARM64EncodingCase(
            source: "mrs x30, tpidr_el1",
            keystone: 0xD538_D09E,
            encoded: ARM64Encoder.encodeMrsTPIDREL1(rt: 30),
            origin: "MRS TPIDR_EL1 highest Rt",
        ),
    ]

    // Frozen from Keystone 0.9.2 ks_asm outside the repository.
    static let x1ComparisonCases: [ARM64EncodingCase] = [
        .init(source: "cmp w1, #12", keystone: 0x7100_303F, encoded: ARM64Encoder.encodeCmpWImmediate(rn: 1, imm12: 12), origin: "X1 grade"),
        .init(source: "cmp w8, #12", keystone: 0x7100_311F, encoded: ARM64Encoder.encodeCmpWImmediate(rn: 8, imm12: 12), origin: "X1 exec"),
        .init(source: "cmp w0, #0", keystone: 0x7100_001F, encoded: ARM64Encoder.encodeCmpWImmediate(rn: 0, imm12: 0), origin: "minimum immediate"),
        .init(source: "cmp w30, #4095", keystone: 0x713F_FFDF, encoded: ARM64Encoder.encodeCmpWImmediate(rn: 30, imm12: 4095), origin: "maximum immediate"),
        .init(source: "cmp wsp, #2", keystone: 0x7100_0BFF, encoded: ARM64Encoder.encodeCmpWImmediate(rn: 31, imm12: 2), origin: "WSP register"),
        .init(source: "ccmp w1, #2, #6, ne", keystone: 0x7A42_1826, encoded: ARM64Encoder.encodeCcmpWImmediate(rn: 1, imm5: 2, nzcv: 6, condition: .ne), origin: "X1 grade"),
        .init(source: "ccmp w8, #2, #6, ne", keystone: 0x7A42_1906, encoded: ARM64Encoder.encodeCcmpWImmediate(rn: 8, imm5: 2, nzcv: 6, condition: .ne), origin: "X1 exec"),
        .init(source: "ccmp w0, #0, #0, eq", keystone: 0x7A40_0800, encoded: ARM64Encoder.encodeCcmpWImmediate(rn: 0, imm5: 0, nzcv: 0, condition: .eq), origin: "minimum fields"),
        .init(source: "ccmp wzr, #31, #15, le", keystone: 0x7A5F_DBEF, encoded: ARM64Encoder.encodeCcmpWImmediate(rn: 31, imm5: 31, nzcv: 15, condition: .le), origin: "maximum fields"),
    ]

    static let x1LoweringCases: [ARM64EncodingCase] = [
        .init(source: "madd x0, x1, x2, x3", keystone: 0x9B02_0C20, encoded: ARM64Encoder.encodeMaddSubX(subtract: false, rd: 0, rn: 1, rm: 2, ra: 3), origin: "lower MADDPT"),
        .init(source: "msub x30, x29, x28, x27", keystone: 0x9B1C_EFBE, encoded: ARM64Encoder.encodeMaddSubX(subtract: true, rd: 30, rn: 29, rm: 28, ra: 27), origin: "lower MSUBPT"),
        .init(source: "mul xzr, x0, xzr", keystone: 0x9B1F_7C1F, encoded: ARM64Encoder.encodeMaddSubX(subtract: false, rd: 31, rn: 0, rm: 31, ra: 31), origin: "Keystone madd xzr,x0,xzr,xzr; XZR alias"),
        .init(source: "add x9, x8, x11, lsl #2", keystone: 0x8B0B_0909, encoded: ARM64Encoder.encodeAddSubXShifted(subtract: false, rd: 9, rn: 8, rm: 11, shift: 2), origin: "lower ADDPT"),
        .init(source: "sub x3, x3, x4", keystone: 0xCB04_0063, encoded: ARM64Encoder.encodeAddSubXShifted(subtract: true, rd: 3, rn: 3, rm: 4), origin: "lower SUBPT"),
        .init(source: "add x30, x29, xzr, lsl #7", keystone: 0x8B1F_1FBE, encoded: ARM64Encoder.encodeAddSubXShifted(subtract: false, rd: 30, rn: 29, rm: 31, shift: 7), origin: "XZR and shift"),
        .init(source: "sub x0, x30, x1, lsl #63", keystone: 0xCB01_FFC0, encoded: ARM64Encoder.encodeAddSubXShifted(subtract: true, rd: 0, rn: 30, rm: 1, shift: 63), origin: "maximum shift"),
        .init(source: "add sp, sp, x2, lsl #4", keystone: 0x8B22_73FF, encoded: ARM64Encoder.encodeAddSubXExtended(subtract: false, rd: 31, rn: 31, rm: 2, shift: 4), origin: "SP and maximum extension shift"),
        .init(source: "sub sp, x1, x2", keystone: 0xCB22_603F, encoded: ARM64Encoder.encodeAddSubXExtended(subtract: true, rd: 31, rn: 1, rm: 2), origin: "SP destination"),
        .init(source: "add x0, sp, xzr, lsl #3", keystone: 0x8B3F_6FE0, encoded: ARM64Encoder.encodeAddSubXExtended(subtract: false, rd: 0, rn: 31, rm: 31, shift: 3), origin: "SP and XZR differ"),
        .init(source: "paciasp", keystone: 0xD503_233F, encoded: ARM64.paciasp, origin: "Keystone hint #25"),
        .init(source: "autiasp", keystone: 0xD503_23BF, encoded: ARM64.autiasp, origin: "Keystone hint #29"),
        .init(source: "autibsp", keystone: 0xD503_23FF, encoded: ARM64.autibsp, origin: "Keystone hint #31"),
        .init(source: "autia1716", keystone: 0xD503_219F, encoded: ARM64.autia1716, origin: "Keystone hint #12"),
        .init(source: "autib1716", keystone: 0xD503_21DF, encoded: ARM64.autib1716, origin: "Keystone hint #14"),
    ]

    // Keystone 0.9.2, ks_asm via a scratch C driver linked to libkeystone.a.
    static let task3Cases: [ARM64EncodingCase] = [
        .init(source: "ldr x0, [x19, #0x28]", keystone: 0xF940_1660, encoded: ARM64Encoder.encodeLdrXUnsignedOffset(rt: 0, rn: 19, offset: 40), origin: "Task3 owner"),
        .init(source: "ldr x30, [sp, #152]", keystone: 0xF940_4FFE, encoded: ARM64Encoder.encodeLdrXUnsignedOffset(rt: 30, rn: 31, offset: 152), origin: "Task3 LR restore"),
        .init(source: "ldr xzr, [x0, #32760]", keystone: 0xF97F_FC1F, encoded: ARM64Encoder.encodeLdrXUnsignedOffset(rt: 31, rn: 0, offset: 32760), origin: "maximum offset"),
        .init(source: "ldr x9, [sp]", keystone: 0xF940_03E9, encoded: ARM64Encoder.encodeLdrXUnsignedOffset(rt: 9, rn: 31, offset: 0), origin: "zero offset"),
        .init(source: "str w10, [x9, #40]", keystone: 0xB900_292A, encoded: ARM64Encoder.encodeStrWUnsignedOffset(rt: 10, rn: 9, offset: 40), origin: "Task3 hash copy"),
        .init(source: "str wzr, [x8, #56]", keystone: 0xB900_391F, encoded: ARM64Encoder.encodeStrWUnsignedOffset(rt: 31, rn: 8, offset: 56), origin: "Task3 zero fallback"),
        .init(source: "str w0, [sp]", keystone: 0xB900_03E0, encoded: ARM64Encoder.encodeStrWUnsignedOffset(rt: 0, rn: 31, offset: 0), origin: "SP and zero offset"),
        .init(source: "str w30, [x29, #16380]", keystone: 0xB93F_FFBE, encoded: ARM64Encoder.encodeStrWUnsignedOffset(rt: 30, rn: 29, offset: 16380), origin: "maximum offset"),
        .init(source: "sub sp, sp, #160", keystone: 0xD102_83FF, encoded: ARM64Encoder.encodeSubImm12(rd: 31, rn: 31, imm12: 160), origin: "Task3 aligned frame"),
        .init(source: "sub x0, x1, #4095", keystone: 0xD13F_FC20, encoded: ARM64Encoder.encodeSubImm12(rd: 0, rn: 1, imm12: 4095), origin: "maximum immediate"),
        .init(source: "sub x30, sp, #0", keystone: 0xD100_03FE, encoded: ARM64Encoder.encodeSubImm12(rd: 30, rn: 31, imm12: 0), origin: "zero immediate"),
    ]

    // Frozen from Keystone 0.9.2 (Homebrew `kstool -b arm64 "<insn>" <address>`) outside the repository.
    static let aksUnlockBagCases: [ARM64EncodingCase] = [
        .init(source: "cmp w8, #4", keystone: 0x7100_111F, encoded: ARM64Encoder.encodeCmpWImmediate(rn: 8, imm12: 4), origin: "aks_unlock_bag count 4"),
        .init(source: "cmp w8, #5", keystone: 0x7100_151F, encoded: ARM64Encoder.encodeCmpWImmediate(rn: 8, imm12: 5), origin: "aks_unlock_bag count 5"),
        .init(source: "b.eq #0x14 @0x4", keystone: 0x5400_0080, encoded: ARM64Encoder.encodeBCond(from: 0x4, to: 0x14, condition: .eq), origin: "aks_unlock_bag accept"),
        .init(source: "b.ne #0x1000 @0x2000", keystone: 0x54FF_8001, encoded: ARM64Encoder.encodeBCond(from: 0x2000, to: 0x1000, condition: .ne), origin: "B.cond backward"),
        .init(source: "b.le #0x1ffffc @0x100000", keystone: 0x547F_FFED, encoded: ARM64Encoder.encodeBCond(from: 0x10_0000, to: 0x1F_FFFC, condition: .le), origin: "B.cond max forward"),
        .init(source: "b.hi #0x0 @0x100000", keystone: 0x5480_0008, encoded: ARM64Encoder.encodeBCond(from: 0x10_0000, to: 0, condition: .hi), origin: "B.cond max backward"),
    ]

    // Frozen from Keystone 0.9.2 (Homebrew `kstool -b arm64 "<insn>" <address>`) outside the repository.
    static let watchBudgetFixtureCases: [ARM64EncodingCase] = [
        .init(source: "cmp x0, x8", keystone: 0xEB08_001F, encoded: ARM64Encoder.encodeCmpX(rn: 0, rm: 8), origin: "watch budget fixture"),
        .init(source: "cmp x31, x30", keystone: 0xEB1E_03FF, encoded: ARM64Encoder.encodeCmpX(rn: 31, rm: 30), origin: "register boundary"),
        .init(source: "movk w8, #0xfc31, lsl #16", keystone: 0x72BF_8628, encoded: ARM64Encoder.encodeMovkW(rd: 8, imm16: 0xFC31, shift: 16), origin: "first VM token"),
        .init(source: "movk w8, #0x71c6, lsl #16", keystone: 0x72AE_38C8, encoded: ARM64Encoder.encodeMovkW(rd: 8, imm16: 0x71C6, shift: 16), origin: "second VM token"),
        .init(source: "movk w0, #0xffff", keystone: 0x729F_FFE0, encoded: ARM64Encoder.encodeMovkW(rd: 0, imm16: 0xFFFF), origin: "unshifted lane"),
        .init(source: "strb w8, [x9]", keystone: 0x3900_0128, encoded: ARM64Encoder.encodeStrBUnsignedOffset(rt: 8, rn: 9, offset: 0), origin: "flag store"),
        .init(source: "ldrb w0, [x0]", keystone: 0x3940_0000, encoded: ARM64Encoder.encodeLdrBUnsignedOffset(rt: 0, rn: 0, offset: 0), origin: "flag getter"),
        .init(source: "strb w31, [sp, #4095]", keystone: 0x393F_FFFF, encoded: ARM64Encoder.encodeStrBUnsignedOffset(rt: 31, rn: 31, offset: 4095), origin: "byte offset boundary"),
        .init(source: "ldrb w30, [x29, #4095]", keystone: 0x397F_FFBE, encoded: ARM64Encoder.encodeLdrBUnsignedOffset(rt: 30, rn: 29, offset: 4095), origin: "byte offset boundary"),
    ]

    static let allCases: [ARM64EncodingCase] = asmCallSiteCases + operandCoverageCases + x1ComparisonCases + x1LoweringCases + task3Cases + aksUnlockBagCases + watchBudgetFixtureCases

    @Test func `Task3 encoders reject invalid registers and offsets`() {
        for invalid in [UInt32(32), 100] {
            #expect(ARM64Encoder.encodeLdrXUnsignedOffset(rt: invalid, rn: 0, offset: 0) == nil)
            #expect(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 0, rn: invalid, offset: 0) == nil)
            #expect(ARM64Encoder.encodeStrWUnsignedOffset(rt: invalid, rn: 0, offset: 0) == nil)
            #expect(ARM64Encoder.encodeStrWUnsignedOffset(rt: 0, rn: invalid, offset: 0) == nil)
            #expect(ARM64Encoder.encodeSubImm12(rd: invalid, rn: 0, imm12: 0) == nil)
            #expect(ARM64Encoder.encodeSubImm12(rd: 0, rn: invalid, imm12: 0) == nil)
        }
        #expect(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 0, rn: 0, offset: 4) == nil)
        #expect(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 0, rn: 0, offset: 32768) == nil)
        #expect(ARM64Encoder.encodeStrWUnsignedOffset(rt: 0, rn: 0, offset: 2) == nil)
        #expect(ARM64Encoder.encodeStrWUnsignedOffset(rt: 0, rn: 0, offset: 16384) == nil)
        #expect(ARM64Encoder.encodeSubImm12(rd: 0, rn: 0, imm12: 4096) == nil)
    }

    @Test func `new X1 encoders refuse unencodable operands`() {
        #expect(ARM64Encoder.encodeMaddSubX(subtract: false, rd: 32, rn: 0, rm: 0, ra: 0) == nil)
        #expect(ARM64Encoder.encodeMaddSubX(subtract: false, rd: 0, rn: 32, rm: 0, ra: 0) == nil)
        #expect(ARM64Encoder.encodeMaddSubX(subtract: false, rd: 0, rn: 0, rm: 32, ra: 0) == nil)
        #expect(ARM64Encoder.encodeMaddSubX(subtract: false, rd: 0, rn: 0, rm: 0, ra: 32) == nil)
        #expect(ARM64Encoder.encodeAddSubXShifted(subtract: false, rd: 32, rn: 0, rm: 0) == nil)
        #expect(ARM64Encoder.encodeAddSubXShifted(subtract: false, rd: 0, rn: 32, rm: 0) == nil)
        #expect(ARM64Encoder.encodeAddSubXShifted(subtract: false, rd: 0, rn: 0, rm: 32) == nil)
        #expect(ARM64Encoder.encodeAddSubXShifted(subtract: false, rd: 0, rn: 0, rm: 0, shift: 64) == nil)
        #expect(ARM64Encoder.encodeAddSubXExtended(subtract: false, rd: 0, rn: 0, rm: 0, shift: 5) == nil)
        #expect(ARM64Encoder.encodeAddSubXExtended(subtract: false, rd: 32, rn: 0, rm: 0) == nil)
        #expect(ARM64Encoder.encodeCmpWImmediate(rn: 32, imm12: 2) == nil)
        #expect(ARM64Encoder.encodeCmpWImmediate(rn: 0, imm12: 4096) == nil)
        #expect(ARM64Encoder.encodeCcmpWImmediate(rn: 32, imm5: 2, nzcv: 6, condition: .ne) == nil)
        #expect(ARM64Encoder.encodeCcmpWImmediate(rn: 0, imm5: 32, nzcv: 6, condition: .ne) == nil)
        #expect(ARM64Encoder.encodeCcmpWImmediate(rn: 0, imm5: 2, nzcv: 16, condition: .ne) == nil)
    }

    // MARK: Parity

    @Test(arguments: ARM64EncoderKeystoneParityTests.allCases)
    func `matches keystone`(_ testCase: ARM64EncodingCase) throws {
        let data = try #require(testCase.encoded, "encoder refused \(testCase.source)")
        #expect(data.count == 4, "\(testCase.source): expected 4 bytes, got \(data.count)")
        let produced = word(data)
        #expect(
            produced == testCase.keystone,
            """
            \(testCase.source) [\(testCase.origin)]
              ARM64Encoder: 0x\(String(produced, radix: 16, uppercase: true))
              keystone:     0x\(String(testCase.keystone, radix: 16, uppercase: true))
            """,
        )
    }

    /// Every `asm(...)` site the patchers had is represented, and each one
    /// disassembles back to the mnemonic the Python source named.
    @Test(arguments: ARM64EncoderKeystoneParityTests.allCases)
    func `round trips through capstone`(_ testCase: ARM64EncodingCase) throws {
        let data = try #require(testCase.encoded)
        let disasm = ARM64Disassembler()
        // Address 0 is fine: only the mnemonic is asserted, and the keystone parity
        // test above already pins the PC-relative operand bits exactly.
        let insn = try #require(
            disasm.disassembleOne(data, at: 0),
            "capstone could not decode \(testCase.source)",
        )
        let expectedMnemonic = String(testCase.source.prefix(while: { $0 != " " }))
        // A MOVZ with any `hw` is expressible as MOV (wide immediate), and capstone
        // always prints that alias — the keystone source spells it either way.
        let accepted: Set<String> = expectedMnemonic == "movz"
            ? ["movz", "mov"]
            : [expectedMnemonic]
        #expect(
            accepted.contains(insn.mnemonic),
            "\(testCase.source): capstone read it as '\(insn.mnemonic) \(insn.operandString)'",
        )
    }

    // MARK: Fixed constants used at asm() sites

    /// `nop`, `ret` and `mov x0, #1` are `asm()` results in cfw_asm.py (NOP / RET /
    /// MOV_X0_1) and ship as constants rather than encoder calls. The rest of the
    /// public table is checked alongside them, since keystone was available.
    ///
    /// `retaa`, `retab` and `pacibsp` are absent: this keystone build rejects those
    /// mnemonics (KS_ERR_ASM_MNEMONICFAIL). `pacibsp` is checked through its `hint
    /// #27` spelling, which keystone does accept; retaa/retab stay on the capstone
    /// round-trip in ARM64ConstantTests.
    @Test func `constants match keystone`() {
        let expected: [(String, Data, UInt32)] = [
            ("nop", ARM64.nop, 0xD503_201F),
            ("ret", ARM64.ret, 0xD65F_03C0),
            ("pacibsp (hint #27)", ARM64.pacibsp, 0xD503_237F),
            ("movz x0, #0", ARM64.movX0_0, 0xD280_0000),
            ("movz x0, #1", ARM64.movX0_1, 0xD280_0020),
            ("movz w0, #0", ARM64.movW0_0, 0x5280_0000),
            ("movz w0, #1", ARM64.movW0_1, 0x5280_0020),
            ("mov x0, x20", ARM64.movX0X20, 0xAA14_03E0),
            ("movz w0, #0xa1", ARM64.movW0_0xA1, 0x5280_1420),
            ("movz w0, #0x90", ARM64.movW0_0x90, 0x5280_1200),
            ("movz w8, #0xa", ARM64.movW8_0xA, 0x5280_0148),
            ("strb w8, [x19]", ARM64.strbW8X19, 0x3900_0268),
            ("cmp w0, w0", ARM64.cmpW0W0, 0x6B00_001F),
            ("cmp x0, x0", ARM64.cmpX0X0, 0xEB00_001F),
            ("strb w0, [x20, #0x30]", ARM64.strbW0X20_30, 0x3900_C280),
            ("strb w0, [x20, #0x20]", ARM64.strbW0X20_20, 0x3900_8280),
            ("cbz x2, #8", ARM64.cbzX2_8, 0xB400_0042),
            ("str x0, [x2]", ARM64.strX0X2, 0xF900_0040),
            ("cmp xzr, xzr", ARM64.cmpXzrXzr, 0xEB1F_03FF),
        ]
        for (source, data, keystone) in expected {
            let produced = String(word(data), radix: 16, uppercase: true)
            let reference = String(keystone, radix: 16, uppercase: true)
            #expect(word(data) == keystone, "\(source): constant 0x\(produced) != keystone 0x\(reference)")
        }
    }

    /// The three constants that stand in for `asm()` results are byte-identical to
    /// the encoder path, so a patcher may use either without a behaviour change.
    @Test func `constants agree with encoders`() {
        #expect(ARM64.movX0_1 == ARM64Encoder.encodeMovzX(rd: 0, imm16: 1))
        #expect(ARM64.movX0_0 == ARM64Encoder.encodeMovzX(rd: 0, imm16: 0))
        #expect(ARM64.movW0_0 == ARM64Encoder.encodeMovzW(rd: 0, imm16: 0))
        #expect(ARM64.movW0_1 == ARM64Encoder.encodeMovzW(rd: 0, imm16: 1))
        #expect(ARM64.movX0X20 == ARM64Encoder.encodeMovX(rd: 0, rm: 20))
    }
}

// MARK: - Range And Refusal

struct ARM64EncoderRangeTests {
    // MARK: Branches

    @Test func `branch refuses unaligned and out of range`() {
        #expect(ARM64Encoder.encodeB(from: 0, to: 2) == nil, "unaligned target")
        #expect(ARM64Encoder.encodeB(from: 0, to: 0x8000000) == nil, "one past +128 MB")
        #expect(ARM64Encoder.encodeB(from: 0x8000004, to: 0) == nil, "one past -128 MB")
        #expect(ARM64Encoder.encodeBL(from: 0, to: 1) == nil, "unaligned target")
        #expect(ARM64Encoder.encodeBL(from: 0, to: 0x8000000) == nil, "one past +128 MB")
        #expect(ARM64Encoder.encodeBCond(from: 0, to: 2, condition: .eq) == nil, "unaligned target")
        #expect(ARM64Encoder.encodeBCond(from: 0, to: 0x10_0000, condition: .eq) == nil, "one past +1 MB")
        #expect(ARM64Encoder.encodeBCond(from: 0x10_0004, to: 0, condition: .eq) == nil, "one past -1 MB")
    }

    @Test func `bit branch refuses bad operands`() {
        #expect(
            ARM64Encoder.encodeTestBitBranch(nonzero: false, register: 32, bit: 0, from: 0, to: 4) == nil,
            "register out of range",
        )
        #expect(
            ARM64Encoder.encodeTestBitBranch(nonzero: false, register: 0, bit: 64, from: 0, to: 4) == nil,
            "bit out of range",
        )
        #expect(
            ARM64Encoder.encodeTestBitBranch(nonzero: false, register: 0, bit: 0, from: 0, to: 0x8000) == nil,
            "one past +32 KB",
        )
    }

    // MARK: ADRP / ADD / MOVZ

    @Test func `adrp and add refuse out of range`() {
        // ADRP reaches +/-4 GB; one page past that must be refused.
        #expect(ARM64Encoder.encodeADRP(rd: 0, pc: 0, target: 1 << 32) == nil)
        #expect(ARM64Encoder.encodeAddImm12(rd: 0, rn: 0, imm12: 4096) == nil)
    }

    /// Keystone 0.9.2: `mov x25, #0x1c0000000`, `mov x25, #0x180000000`,
    /// `mov x9, #0x7ffffffffffffffe`, `orr x30, xzr, #0xff`, `orr x3, xzr, #0x8000000000000000`,
    /// `orr x0, xzr, #1`.
    @Test func `mov of a run of ones matches Keystone and refuses other values`() {
        #expect(ARM64Encoder.encodeMovXOnes(rd: 25, value: 0x1_C000_0000) == ARM64.encodeU32(0xB262_0BF9))
        #expect(ARM64Encoder.encodeMovXOnes(rd: 25, value: 0x1_8000_0000) == ARM64.encodeU32(0xB261_07F9))
        #expect(ARM64Encoder.encodeMovXOnes(rd: 9, value: 0x7FFF_FFFF_FFFF_FFFE) == ARM64.encodeU32(0xB27F_F7E9))
        #expect(ARM64Encoder.encodeMovXOnes(rd: 30, value: 0xFF) == ARM64.encodeU32(0xB240_1FFE))
        #expect(ARM64Encoder.encodeMovXOnes(rd: 3, value: 1 << 63) == ARM64.encodeU32(0xB241_03E3))
        #expect(ARM64Encoder.encodeMovXOnes(rd: 0, value: 1) == ARM64.encodeU32(0xB240_03E0))
        for value: UInt64 in [0, .max, 5, 0x3_8000_0001] {
            #expect(ARM64Encoder.encodeMovXOnes(rd: 0, value: value) == nil)
        }
        #expect(ARM64Encoder.encodeMovXOnes(rd: 31, value: 1) == nil)
    }

    @Test func `movz refuses unrepresentable shift`() {
        #expect(ARM64Encoder.encodeMovzW(rd: 0, imm16: 1, shift: 32) == nil, "W has hw 0..1")
        #expect(ARM64Encoder.encodeMovzX(rd: 0, imm16: 1, shift: 64) == nil, "X has hw 0..3")
        #expect(ARM64Encoder.encodeMovkX(rd: 0, imm16: 1, shift: 64) == nil, "X has hw 0..3")
        #expect(ARM64Encoder.encodeMovkX(rd: 0, imm16: 1, shift: 8) == nil, "a lane is 16 bits")
    }

    @Test func `stp refuses unscalable offsets`() {
        #expect(ARM64Encoder.encodeStpX(rt1: 0, rt2: 1, rn: 31, offset: 0x74) == nil, "multiple of 8")
        #expect(ARM64Encoder.encodeStpX(rt1: 0, rt2: 1, rn: 31, offset: 0x200) == nil, "one past imm7")
        #expect(ARM64Encoder.encodeStpX(rt1: 0, rt2: 1, rn: 31, offset: -0x208) == nil, "one below imm7")
        #expect(ARM64Encoder.encodeStpX(rt1: 32, rt2: 1, rn: 31, offset: 0) == nil)
    }

    @Test func `ldp refuses unscalable offsets and one register twice`() {
        #expect(ARM64Encoder.encodeLdpX(rt1: 0, rt2: 1, rn: 31, offset: 0x74) == nil, "multiple of 8")
        #expect(ARM64Encoder.encodeLdpX(rt1: 0, rt2: 1, rn: 31, offset: 0x200) == nil, "one past imm7")
        #expect(ARM64Encoder.encodeLdpX(rt1: 0, rt2: 1, rn: 31, offset: -0x208) == nil, "one below imm7")
        #expect(ARM64Encoder.encodeLdpX(rt1: 32, rt2: 1, rn: 31, offset: 0) == nil)
        #expect(ARM64Encoder.encodeLdpX(rt1: 1, rt2: 1, rn: 31, offset: 0) == nil)
    }

    // MARK: LDSET

    /// Apple clang's words, read back through Capstone: the mask is the first
    /// operand, the old value the second.
    @Test func `ldset matches clang`() throws {
        let cases: [(word: UInt32, text: String, encoded: Data?)] = [
            (0xB828_3128, "ldset w8, w8, [x9]", ARM64Encoder.encodeLdsetW(rs: 8, rt: 8, rn: 9)),
            (0xB820_3041, "ldset w0, w1, [x2]", ARM64Encoder.encodeLdsetW(rs: 0, rt: 1, rn: 2)),
            (0xB83E_33C0, "ldset w30, w0, [x30]", ARM64Encoder.encodeLdsetW(rs: 30, rt: 0, rn: 30)),
            (0xB83F_301E, "ldset wzr, w30, [x0]", ARM64Encoder.encodeLdsetW(rs: 31, rt: 30, rn: 0)),
        ]
        for (word, text, encoded) in cases {
            let bytes = try #require(encoded)
            #expect(bytes == ARM64.encodeU32(word), "\(text)")
            let instruction = try #require(ARM64Disassembler().disassembleOne(bytes))
            #expect("\(instruction.mnemonic) \(instruction.operandString)" == text)
        }
        // Without a destination it is written STSET.
        #expect(ARM64Encoder.encodeLdsetW(rs: 0, rt: 31, rn: 31) == ARM64.encodeU32(0xB820_33FF), "stset w0, [sp]")
        #expect(ARM64Encoder.encodeLdsetW(rs: 32, rt: 0, rn: 0) == nil)
        #expect(ARM64Encoder.encodeLdsetW(rs: 0, rt: 32, rn: 0) == nil)
        #expect(ARM64Encoder.encodeLdsetW(rs: 0, rt: 0, rn: 32) == nil)
        #expect(ARM64Encoder.encodeMrsTPIDREL1(rt: 32) == nil)
    }

    // MARK: CSET

    @Test func `cset refuses invalid register`() {
        #expect(ARM64Encoder.encodeCsetW(rd: 32, condition: .eq) == nil)
    }

    /// CSET encodes the inverse of the written condition, so inverting twice has to
    /// be the identity — otherwise the alias silently means the opposite thing.
    @Test func `condition inversion is an involution`() {
        for condition in ARM64Condition.allCases {
            #expect(condition.inverted.inverted == condition, "\(condition) inverted twice")
            #expect(condition.inverted != condition, "\(condition) is its own inverse")
            #expect(condition.inverted.rawValue == condition.rawValue ^ 1)
        }
    }

    // MARK: LDR

    @Test func `ldr refuses unscalable offsets`() {
        #expect(
            ARM64Encoder.encodeLdrWUnsignedOffset(rt: 0, rn: 0, offset: 0x13) == nil,
            "offset must be a multiple of 4",
        )
        #expect(
            ARM64Encoder.encodeLdrWUnsignedOffset(rt: 0, rn: 0, offset: 0x4000) == nil,
            "one past the scaled imm12 range",
        )
        #expect(ARM64Encoder.encodeLdrWUnsignedOffset(rt: 32, rn: 0, offset: 0) == nil)
        #expect(ARM64Encoder.encodeLdrWUnsignedOffset(rt: 0, rn: 32, offset: 0) == nil)
    }

    // MARK: Decode

    /// `decodeBranchTarget` is the inverse of `encodeB` / `encodeBL`; the two must
    /// agree, because the patchers use the decoder to find the site they then
    /// re-encode.
    @Test func `decode branch target inverts encode`() throws {
        let sites: [(UInt64, UInt64)] = [
            (0x1000, 0x1010), (0x2000, 0x1000), (0, 0x40), (0x8000000, 0),
        ]
        for (pc, target) in sites {
            let branch = try #require(ARM64Encoder.encodeB(from: Int(pc), to: Int(target)))
            let link = try #require(ARM64Encoder.encodeBL(from: Int(pc), to: Int(target)))
            for data in [branch, link] {
                let bytes = [UInt8](data)
                let insn = UInt32(bytes[0]) | UInt32(bytes[1]) << 8
                    | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
                #expect(ARM64Encoder.decodeBranchTarget(insn: insn, pc: pc) == target)
            }
        }
    }

    @Test func `decode branch target rejects non branches`() {
        #expect(ARM64Encoder.decodeBranchTarget(insn: ARM64.nopU32, pc: 0) == nil)
        #expect(ARM64Encoder.decodeBranchTarget(insn: ARM64.retU32, pc: 0) == nil)
    }
}

struct ARM64CompareBranchTests {
    @Test func `Compare branch matches Keystone and rejects unreachable targets`() throws {
        // Keystone 0.9.2 C API in /tmp/ks2.c, assembled at 0x2000.
        let backward = try #require(ARM64Encoder.encodeCompareBranch(
            nonzero: true, register: 16, from: 0x2000, to: 0x1000,
        ))
        #expect(word(backward) == 0x35FF_8010)
        // Keystone C API in /tmp/ks.c, cbz x0 to PC+16.
        let null = try #require(ARM64Encoder.encodeCompareBranch(
            nonzero: false, register: 0, from: 0x1000, to: 0x1010, width64: true,
        ))
        #expect(word(null) == 0xB400_0080)
        #expect(ARM64Encoder.encodeCompareBranch(nonzero: true, register: 16,
                                                 from: 0, to: 1 << 20) == nil)
        #expect(ARM64Encoder.encodeCompareBranch(nonzero: true, register: 32,
                                                 from: 0, to: 4) == nil)
    }
}
