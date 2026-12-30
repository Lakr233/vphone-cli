@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct KDKRecoveryFlowTests {
    static let nop = ARM64.encodeU32(0xD503_201F)

    /// A recovery that sees only these instructions, from 0x1000 to 0x1200.
    func recovery(_ instructions: [UInt64: Data], functions: [Range<UInt64>], startupJumps: [UInt64: UInt64] = [:]) throws -> (KDKRecovery, KDKCode) {
        let recovery = try KDKRecovery(KDKExportFixtureTests.fixture().0)
        var bytes = [UInt8](repeating: 0, count: 0x200)
        for (pc, data) in instructions {
            bytes.replaceSubrange(Int(pc - 0x1000) ..< Int(pc - 0x1000) + data.count, with: data)
        }
        let code = KDKCode(section: .init(name: "__text", segmentName: "__TEXT_EXEC", address: 0x1000, size: 0x200,
                                          offset: 0, align: 2, relocationOffset: 0, relocationCount: 0, flags: 0x8000_0400,
                                          reserved1: 0, reserved2: 0, reserved3: 0), bytes: bytes)
        recovery.allCode = [code]
        recovery.allCodeStarts = [0x1000]
        recovery.allFunctions = functions.map { .init(start: $0.lowerBound, end: $0.upperBound) }
        recovery.allFunctionStarts = functions.map(\.lowerBound)
        recovery.functions["com.test.kext"] = recovery.allFunctions
        recovery.startupJumps = startupJumps
        return (recovery, code)
    }

    /// Where the page offsets lead that the recovery finds, by their instruction.
    func uses(_ instructions: [UInt64: Data], functions: [Range<UInt64>], startupJumps: [UInt64: UInt64] = [:]) throws -> [UInt64: [KDKReference]] {
        let (recovery, code) = try recovery(instructions, functions: functions, startupJumps: startupJumps)
        var pages: [UInt64: UInt64] = [:]
        for pc in stride(from: UInt64(0x1000), to: 0x1200, by: 4) {
            if let word = code.word(pc), ARM64Inst.isADRP(word) {
                pages[pc] = KDKInstruction.adrp(word, pc)
            }
        }
        let references = try recovery.recoverOff12(#require(recovery.images["com.test.kext"]), code, pages)
        return Dictionary(grouping: references, by: \.source).mapValues { $0.sorted { $0.extra < $1.extra } }
    }

    func adrp(_ register: UInt32, _ pc: UInt64, _ page: UInt64 = 0x8000) throws -> Data {
        try #require(ARM64Encoder.encodeADRP(rd: register, pc: pc, target: page))
    }

    func load(_ base: UInt32, _ offset: UInt32 = 0x20) throws -> Data {
        try #require(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 0, rn: base, offset: offset))
    }

    func call(_ pc: UInt64, _ target: UInt64) throws -> Data {
        try #require(ARM64Encoder.encodeBL(from: Int(pc), to: Int(target)))
    }

    func jump(_ pc: UInt64, _ target: UInt64) throws -> Data {
        try #require(ARM64Encoder.encodeB(from: Int(pc), to: Int(target)))
    }

    func skip(_ pc: UInt64, _ target: UInt64) throws -> Data {
        try #require(ARM64Encoder.encodeCompareBranch(nonzero: false, register: 1, from: Int(pc), to: Int(target)))
    }

    @Test func `outlined callee clobber stops tracking`() throws {
        var instructions: [UInt64: Data] = try [
            0x1000: adrp(19, 0x1000), 0x1004: call(0x1004, 0x1100), 0x1008: load(19), 0x100C: ARM64.ret, 0x1100: ARM64.ret,
        ]
        let functions: [Range<UInt64>] = [0x1000 ..< 0x1010, 0x1100 ..< 0x1110]
        #expect(try uses(instructions, functions: functions)[0x1008]?.map(\.target) == [0x8020])
        instructions[0x1100] = try adrp(19, 0x1100, 0x9000)
        instructions[0x1104] = ARM64.ret
        #expect(try uses(instructions, functions: functions)[0x1008]?.map(\.target) == [0x9020])
        instructions[0x1100] = ARM64.encodeU32(0xAA01_03F3) // mov x19, x1
        #expect(try uses(instructions, functions: functions).isEmpty)
    }

    @Test func `outlined ADRP hands register back to caller`() throws {
        let found = try uses([
            0x1000: call(0x1000, 0x1100), 0x1004: load(24, 0x28), 0x1008: ARM64.ret,
            0x1100: adrp(24, 0x1100), 0x1104: ARM64.ret,
        ], functions: [0x1000 ..< 0x1010, 0x1100 ..< 0x1110])
        #expect(found == [0x1004: [.init(kind: 6, source: 0x1004, target: 0x8028, extra: 0x1100)]])
    }

    /// Two paths lead to the load at 0x1010.
    @Test func `a use counts only if every path has loaded the page`() throws {
        var instructions: [UInt64: Data] = try [
            0x1000: skip(0x1000, 0x100C), 0x1004: adrp(19, 0x1004), 0x1008: jump(0x1008, 0x1010),
            0x100C: adrp(19, 0x100C), 0x1010: load(19), 0x1014: ARM64.ret,
        ]
        #expect(try uses(instructions, functions: [0x1000 ..< 0x1018])[0x1010]?.map(\.extra) == [0x1004, 0x100C])
        instructions[0x100C] = ARM64.encodeU32(0xAA00_03F3) // mov x19, x0: a structure of the caller
        #expect(try uses(instructions, functions: [0x1000 ..< 0x1018]).isEmpty)
        instructions[0x100C] = try adrp(19, 0x100C, 0x9000)
        #expect(try uses(instructions, functions: [0x1000 ..< 0x1018]).isEmpty)
    }

    @Test func `functions that come back`() throws {
        let brk = ARM64.encodeU32(0xD420_0020)
        let (recovery, _) = try recovery([
            0x1000: Self.nop, 0x1004: ARM64.ret, // runs on into the next one
            0x1010: jump(0x1010, 0x1010), // never ends
            0x1020: call(0x1020, 0x1010), 0x1024: ARM64.ret, // calls one that never ends
            0x1030: jump(0x1030, 0x1004), // a tail call
            0x1040: call(0x1040, 0x1050), 0x1044: ARM64.ret, 0x1050: call(0x1050, 0x1040), 0x1054: ARM64.ret, // only each other
            0x1060: skip(0x1060, 0x1068), 0x1064: brk, 0x1068: call(0x1068, 0x1030), 0x106C: ARM64.ret,
            0x1070: brk, 0x1074: ARM64.ret,
        ], functions: [0x1000 ..< 0x1004, 0x1004 ..< 0x1008] + (1 ..< 8).map { 0x1000 + $0 * 16 ..< 0x1010 + $0 * 16 })
        let returning: [UInt64] = [0x1000, 0x1004, 0x1030, 0x1060], stopping: [UInt64] = [0x1010, 0x1020, 0x1040, 0x1050, 0x1070]
        #expect((returning + stopping).filter { recovery.returns.comesBack($0) } == returning)
    }

    @Test func `code after a call depends on whether it comes back`() throws {
        var instructions: [UInt64: Data] = try [
            0x1000: adrp(19, 0x1000), 0x1004: call(0x1004, 0x1100), 0x1008: load(19), 0x100C: ARM64.ret,
            0x1100: Self.nop, 0x1104: ARM64.ret,
        ]
        let functions: [Range<UInt64>] = [0x1000 ..< 0x1010, 0x1100 ..< 0x1104, 0x1104 ..< 0x1108]
        #expect(try uses(instructions, functions: functions)[0x1008]?.map(\.target) == [0x8020])
        instructions[0x1100] = try jump(0x1100, 0x1100)
        #expect(try uses(instructions, functions: functions).isEmpty)
    }

    /// The copy routines save registers through another one that points into the stack.
    @Test func `a callee may save a register through any base`() throws {
        let found = try uses([
            0x1000: adrp(22, 0x1000), 0x1004: call(0x1004, 0x1100), 0x1008: load(22), 0x100C: ARM64.ret,
            0x1100: ARM64.encodeU32(0xA901_5DF6), // stp x22, x23, [x15, #0x10]
            0x1104: ARM64.encodeU32(0xAA00_03F6), // mov x22, x0
            0x1108: ARM64.encodeU32(0xA941_5DF6), // ldp x22, x23, [x15, #0x10]
            0x110C: ARM64.ret,
        ], functions: [0x1000 ..< 0x1010, 0x1100 ..< 0x1110])
        #expect(found[0x1008]?.map(\.target) == [0x8020])
    }

    /// The kernel turns the NOP at 0x1004 into a jump to 0x1010 for some boot arguments.
    @Test func `startup jumps are followed`() throws {
        let instructions: [UInt64: Data] = try [
            0x1000: adrp(8, 0x1000), 0x1004: Self.nop, 0x1008: load(8), 0x100C: ARM64.ret, 0x1010: load(8, 0x40), 0x1014: ARM64.ret,
        ]
        #expect(try uses(instructions, functions: [0x1000 ..< 0x1018]).keys.sorted() == [0x1008])
        #expect(try uses(instructions, functions: [0x1000 ..< 0x1018], startupJumps: [0x1004: 0x1010]).keys.sorted() == [0x1008, 0x1010])
    }

    @Test func `static_if entries name the NOP and its target`() throws {
        let (collection, original, _, _) = try KDKExportFixtureTests.fixture()
        var image = original
        let index = try #require(image.commands.firstIndex { $0.segment?.name == "__TEXT_EXEC" })
        var segment = try #require(image.commands[index].segment), section = segment.sections[0]
        section.segmentName = "__BOOTDATA"
        section.name = "__static_if"
        section.size = 16
        segment.sections = [section]
        image.commands[index].segment = segment
        let words = try [UInt8](collection.read(8, at: section.address))
        let source = section.address &+ UInt64(bitPattern: Int64(words.le(Int32.self, 0)))
        #expect(try KDKRecovery(collection).startupJumps(of: image) == [source: source &+ UInt64(bitPattern: Int64(words.le(Int32.self, 4)))])
    }

    /// Fields that look like a result but are none, beside the instructions that do write.
    @Test(arguments: [
        (0xFA49_0102, []), // ccmp x8, x9, #2, eq
        (0xF980_0268, []), // prfm #8, [x19]
        (0xD518_D083, []), // msr TPIDR_EL1, x3
        (0xD508_7823, []), // at s1e1w, x3
        (0xD538_D083, [3]), // mrs x3, TPIDR_EL1
        (0xC89F_FE68, []), // stlr x8, [x19]
        (0xC8DF_FE68, [8]), // ldar x8, [x19]
        (0xC80A_7E68, [10]), // stxr w10, x8, [x19]
        (0xF82A_0268, [8]), // ldadd x10, x8, [x19]
        (0xC8AA_7E68, [10]), // cas x10, x8, [x19]
        (0xF901_0E68, []), // str x8, [x19, #0x218]
        (0xF800_8E68, [19]), // str x8, [x19, #8]!
        (0xF840_8668, [8, 19]), // ldr x8, [x19], #8
        (0xA8C1_2668, [8, 9, 19]), // ldp x8, x9, [x19], #0x10
        (0xA900_2668, []), // stp x8, x9, [x19]
        (0x3D80_0268, []), // str q8, [x19]
        (0x4C9F_7E68, [19]), // st1 {v8.2d}, [x19], #0x10
        (0x9E66_0108, [8]), // fmov x8, d8
        (0x9E67_0108, []), // fmov d8, x8
        (0xD503_233F, [30]), // paciasp
        (0x8B0A_0268, [8]), // add x8, x19, x10
    ] as [(UInt32, [UInt32])])
    func `registers that an instruction writes`(word: UInt32, registers: [UInt32]) {
        #expect((0 ..< 32).filter { KDKInstruction.writes(word, $0) } == registers)
    }

    @Test func `instruction predicates agree with capstone`() throws {
        let encodings = [
            ARM64Encoder.encodeADRP(rd: 19, pc: 0x1000, target: 0x8000),
            ARM64Encoder.encodeAddImm12(rd: 20, rn: 19, imm12: 0x28),
            ARM64Encoder.encodeLdrXUnsignedOffset(rt: 0, rn: 19, offset: 0x20),
            ARM64Encoder.encodeLdrWUnsignedOffset(rt: 1, rn: 19, offset: 4),
            ARM64Encoder.encodeStrXUnsignedOffset(rt: 20, rn: 19, offset: 8),
            ARM64Encoder.encodeStpX(rt1: 19, rt2: 20, rn: 31, offset: 16),
            ARM64Encoder.encodeCmpWImmediate(rn: 0, imm12: 1),
        ]
        let decoder = ARM64Disassembler()
        for data in encodings {
            let data = try #require(data)
            let word = [UInt8](data).le(UInt32.self, 0)
            let instruction = try #require(decoder.disassembleOne(data, at: 0x1000))
            for register in 0 ..< 31 {
                let decodedWrite = instruction.detail?.operands.contains {
                    $0.type == .register && $0.writesRegister && ($0.reg == .x(register) || $0.reg == .w(register))
                } ?? false
                #expect(KDKInstruction.writes(word, UInt32(register)) == decodedWrite, "\(instruction.mnemonic), x\(register)")
            }
        }
        for data in [ARM64Encoder.encodeB(from: 0x1000, to: 0x800), ARM64Encoder.encodeBL(from: 0x1000, to: 0x2000),
                     ARM64Encoder.encodeCompareBranch(nonzero: true, register: 1, from: 0x1000, to: 0x1080),
                     ARM64Encoder.encodeTestBitBranch(nonzero: false, register: 2, bit: 40, from: 0x1000, to: 0xFC0)]
        {
            let data = try #require(data)
            let decoded = try #require(decoder.disassembleOne(data, at: 0x1000))
            let target = try #require(decoded.detail?.operands.last(where: { $0.type == .immediate })?.imm)
            #expect(KDKInstruction.branch([UInt8](data).le(UInt32.self, 0), 0x1000) == UInt64(bitPattern: target))
        }
    }
}
