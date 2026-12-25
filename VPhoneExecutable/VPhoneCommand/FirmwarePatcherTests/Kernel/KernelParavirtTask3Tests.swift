@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("Paravirtual GPU Task3")
struct KernelParavirtTask3Tests {
    // The raw vphone600 research kernel is operator supplied, never redistributed.
    static var fixture: String? { ProcessInfo.processInfo.environment["VPHONE_TASK3_KERNEL"] }

    private func prepared(_ data: Data) -> KernelCustomFirmwarePatcher {
        let patcher = KernelCustomFirmwarePatcher(data: data)
        patcher.parseMachO()
        patcher.buildADRPIndex()
        return patcher
    }

    @Test(.enabled(if: fixture != nil))
    func `discovers the complete patch in the supplied kernel`() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: #require(Self.fixture)))
        let patcher = prepared(data)
        #expect(patcher.patchParavirtTask3Version())
        #expect(patcher.patches.count == 5)
        let ids = Set(patcher.patches.map(\.patchID))
        let prefix = FirmwarePatchSetCatalog.paravirtTask3Patch
        #expect(ids == Set(["request", "features", "features_code", "identity_hook", "identity_code"].map { prefix + "." + $0 }))

        let code = try #require(patcher.patches.first { $0.patchID == prefix + ".identity_code" })
        let hook = try #require(patcher.patches.first { $0.patchID == prefix + ".identity_hook" })
        for availability in [(true, true), (false, true), (true, false)] {
            try executeTrampoline(code, hook: hook, procAvailable: availability.0, hashAvailable: availability.1)
        }

        // Hosts grant 252 (macOS 27), their own maximum (245 on 26.4, 233 on
        // 26.0, 209 on 15.6.1) or a refusal. Only a version above the kext's
        // own becomes the kext's own.
        let features = try #require(patcher.patches.first { $0.patchID == prefix + ".features" })
        let clamp = try #require(patcher.patches.first { $0.patchID == prefix + ".features_code" })
        for (granted, expected): (UInt64, UInt64) in [(252, 245), (246, 245), (245, 245), (233, 233), (209, 209), (0x8000_00F5, 0x8000_00F5)] {
            #expect(try executeFeatureClamp(clamp, branch: features, granted: granted) == expected)
        }

        let second = prepared(patcher.patchedData)
        #expect(!second.patchParavirtTask3Version())
        #expect(second.patches.isEmpty)
    }

    /// Run the feature-version clamp from the branch that replaced the
    /// `mov x0, xV` and return `x0` where it rejoins the kext, one past that site.
    private func executeFeatureClamp(_ code: PatchRecord, branch: PatchRecord, granted: UInt64) throws -> UInt64 {
        let decoder = ARM64Disassembler()
        let jump = try #require(decoder.disassemble(branch.patchedBytes, at: UInt64(branch.fileOffset)).first)
        let displaced = try #require(decoder.disassemble(branch.originalBytes, at: UInt64(branch.fileOffset)).first)
        let grantedRegister = try #require(displaced.detail?.operands.last?.reg)
        #expect(jump.mnemonic == "b" && jump.detail?.operands.first?.imm == Int64(code.fileOffset))
        let instructions = decoder.disassemble(code.patchedBytes, at: UInt64(code.fileOffset))
        // tbnz names the W register for bits below 32; keep one X slot per register.
        func wide(_ r: ARM64Register) -> ARM64Register {
            (0 ... 30).first { ARM64Register.w($0) == r }.map { .x($0) } ?? r
        }
        var registers: [ARM64Register: UInt64] = [wide(grantedRegister): granted, .x(0): 0x1234]
        var pc = code.fileOffset
        for _ in 0 ..< 10 {
            if pc == branch.fileOffset + 4 { break }
            let i = try #require(instructions.first { $0.address == UInt64(pc) })
            let p = try #require(i.detail?.operands)
            var next = pc + 4
            switch i.mnemonic {
            case "sub": registers[wide(p[0].reg)] = registers[wide(p[1].reg), default: 0] &- UInt64(p[2].imm)
            case "tbnz": if registers[wide(p[0].reg), default: 0] >> UInt64(p[1].imm) & 1 == 1 { next = Int(p[2].imm) }
            case "mov" where p[1].type == .immediate: registers[wide(p[0].reg)] = UInt64(p[1].imm)
            case "mov": registers[wide(p[0].reg)] = registers[wide(p[1].reg), default: 0]
            case "b": next = Int(p[0].imm)
            default: Issue.record("Unexpected clamp instruction: \(i)")
            }
            pc = next
        }
        #expect(pc == branch.fileOffset + 4)
        #expect(registers[wide(grantedRegister)] == granted)
        return registers[.x(0), default: 0]
    }

    /// Execute the emitted instructions with hostile caller-saved register
    /// clobbers at the two helper calls. This catches stack/LR/root-pointer
    /// mistakes and over-copying that a disassembly snapshot would miss.
    private func executeTrampoline(_ code: PatchRecord, hook: PatchRecord, procAvailable: Bool, hashAvailable: Bool) throws {
        let decoder = ARM64Disassembler()
        let instructions = decoder.disassemble(code.patchedBytes, at: UInt64(code.fileOffset))
        let original = try #require(decoder.disassemble(hook.originalBytes, at: UInt64(hook.fileOffset)).first)
        let displaced = try #require(original.detail?.operands)
        let selfReg = displaced[1].mem.base
        let rootReg = try #require(instructions.first?.detail?.operands.last?.mem.base)
        let taskLoad = try #require(instructions.first {
            $0.mnemonic == "ldr" && $0.detail?.operands.last?.mem.base == selfReg
        })
        let ownerOffset = try #require(taskLoad.detail?.operands.last?.mem.disp)
        var registers = Dictionary(uniqueKeysWithValues: (0 ... 30).map { (ARM64Register.x($0), UInt64(0x100 + $0)) })
        registers[selfReg] = 0x300000
        registers[rootReg] = 0x200000
        let saved = registers
        var sp: UInt64 = 0x100000
        var memory: [UInt64: UInt8] = [:]
        func readRegister(_ r: ARM64Register) -> UInt64 {
            if r == .sp { return sp }
            if let n = (0 ... 30).first(where: { ARM64Register.w($0) == r }) {
                return registers[.x(n), default: 0] & 0xffff_ffff
            }
            return registers[r, default: 0]
        }
        func writeRegister(_ r: ARM64Register, _ value: UInt64) {
            if r == .sp { sp = value }
            else if let n = (0 ... 30).first(where: { ARM64Register.w($0) == r }) { registers[.x(n)] = value & 0xffff_ffff }
            else if r != .xzr && r != .wzr { registers[r] = value }
        }
        func store(_ address: UInt64, _ value: UInt64, _ count: Int) {
            for byte in 0 ..< count { memory[address + UInt64(byte)] = UInt8(truncatingIfNeeded: value >> (byte * 8)) }
        }
        func load(_ address: UInt64, _ count: Int) -> UInt64 {
            (0 ..< count).reduce(0) { $0 | UInt64(memory[address + UInt64($1), default: 0]) << ($1 * 8) }
        }
        func address(_ operand: ARM64Operand) -> UInt64 { readRegister(operand.mem.base) &+ UInt64(bitPattern: Int64(operand.mem.disp)) }
        store(0x300000 + UInt64(ownerOffset), 0x400000, 8)
        store(0x300000 + UInt64(displaced[1].mem.disp), 0xdeadbeef, 8)
        for byte in 0 ..< 80 { memory[0x200000 + UInt64(byte)] = 0xcc }
        let hash = (0 ..< 20).map { UInt8($0 + 1) }
        for byte in 0 ..< 20 { memory[0x600000 + UInt64(byte)] = hash[byte] }
        var pc = code.fileOffset
        var calls = 0
        for _ in 0 ..< 150 {
            if pc == hook.fileOffset + 4 { break }
            let i = try #require(instructions.first { $0.address == UInt64(pc) })
            let p = try #require(i.detail?.operands)
            var next = pc + 4
            switch i.mnemonic {
            case "sub", "add":
                let left = readRegister(p[1].reg), right = UInt64(p[2].imm)
                writeRegister(p[0].reg, i.mnemonic == "add" ? left &+ right : left &- right)
            case "stp":
                store(address(p[2]), readRegister(p[0].reg), 8)
                store(address(p[2]) + 8, readRegister(p[1].reg), 8)
            case "ldr", "str":
                let width = (0 ... 30).contains { ARM64Register.w($0) == p[0].reg } || p[0].reg == .wzr ? 4 : 8
                if i.mnemonic == "ldr" { writeRegister(p[0].reg, load(address(p[1]), width)) }
                else { store(address(p[1]), readRegister(p[0].reg), width) }
            case "bl":
                #expect(readRegister(.x(0)) == (calls == 0 ? 0x400000 : 0x500000))
                for reg in 0 ... 17 { registers[.x(reg)] = UInt64(0x700000 + reg) }
                registers[.x(30)] = UInt64(pc + 4)
                registers[.x(0)] = calls == 0 ? (procAvailable ? 0x500000 : 0) : (hashAvailable ? 0x600000 : 0)
                calls += 1
            case "cbz":
                if readRegister(p[0].reg) == 0 { next = Int(p[1].imm) }
            case "b": next = Int(p[0].imm)
            default: Issue.record("Unexpected trampoline instruction: \(i)")
            }
            pc = next
        }
        #expect(pc == hook.fileOffset + 4)
        #expect(sp == 0x100000)
        #expect(calls == (procAvailable ? 2 : 1))
        for reg in 1 ... 30 { #expect(registers[.x(reg)] == saved[.x(reg)]) }
        #expect(registers[.x(0)] == 0xdeadbeef)
        let key = (0 ..< 20).map { memory[0x200028 + UInt64($0), default: 0] }
        #expect(key == (procAvailable && hashAvailable ? hash : Array(repeating: 0, count: 20)))
        #expect((0 ..< 40).allSatisfy { memory[0x200000 + UInt64($0)] == 0xcc })
        #expect((60 ..< 80).allSatisfy { memory[0x200000 + UInt64($0)] == 0xcc })
    }

    @Test(.enabled(if: fixture != nil), arguments: [
        "%s: Failed to create Page Table Lock\n",
        "(%u): failed to get the cdhash\n",
    ])
    func `missing identity anchor leaves every Task3 site unchanged`(text: String) throws {
        var data = try Data(contentsOf: URL(fileURLWithPath: #require(Self.fixture)))
        let anchor = Data(text.utf8)
        let range = try #require(data.range(of: anchor))
        data[range.lowerBound] = 0
        let patcher = prepared(data)
        #expect(!patcher.patchParavirtTask3Version())
        #expect(patcher.patches.isEmpty)
        #expect(patcher.patchedData == data)
    }

    // MARK: - Synthetic kernels

    /// The kext's version negotiation and task initializer with everything they lead
    /// to, as compiled up to cloudOS 26.3 or, with `writesBack`, since 26.4.
    private static func kernel(version: UInt16 = 245, writesBack: Bool) throws -> SyntheticKernel {
        func word(_ data: Data?) throws -> SyntheticKernel.Code { try .word(SyntheticKernel.word(data)) }
        func move(_ to: UInt32, _ from: UInt32) throws -> SyntheticKernel.Code { try word(ARM64Encoder.encodeMovX(rd: to, rm: from)) }
        func load(_ register: UInt32, _ name: String) -> [SyntheticKernel.Code] {
            [
                .to(name) { ARM64Encoder.encodeADRP(rd: register, pc: UInt64($0), target: UInt64($1)) },
                .to(name) { ARM64Encoder.encodeLdrXUnsignedOffset(rt: register, rn: register, offset: UInt32($1 & 0xFFF)) },
            ]
        }
        let entry = SyntheticKernel.Code.word(ARM64.pacibspU32), exit = SyntheticKernel.Code.word(ARM64.retabU32)

        var kernel = SyntheticKernel()
        kernel.strings = [
            .init(name: "setupVersion name", content: "setupVersion"),
            .init(name: "lock message", content: "%s: Failed to create Page Table Lock\n"),
            .init(name: "cdhash message", content: "(%u): failed to get the cdhash\n"),
        ]
        kernel.data = [
            .init(name: "superclass", content: [.pointer("vtable")]),
            .init(name: "vtable", content: [SyntheticKernel.Quad](repeating: .value(0), count: 18) + [.signed("superclass init", 0x6804)]),
            .init(name: "proc_struct_size", content: [.value(0x740)]),
        ]
        for name in ["log", "allocate", "task_reference", "guest features", "cs_get_cdhash", "append"] {
            kernel.function(name, [entry, exit])
        }

        try kernel.function("setupVersion", [
            entry, .address(0, "setupVersion name"), word(ARM64Encoder.encodeMovzW(rd: 8, imm16: version)),
            word(ARM64Encoder.encodeStrWUnsignedOffset(rt: 8, rn: 19, offset: 0x10)),
            word(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 9, rn: 19, offset: 8)),
            word(ARM64Encoder.encodeStrWUnsignedOffset(rt: 8, rn: 9, offset: 0x40)),
            word(ARM64Encoder.encodeLdrWUnsignedOffset(rt: 10, rn: 9, offset: 0x40)),
            move(0, 10), .call("guest features"), .address(0, "setupVersion name"), exit,
        ])

        let slot: [SyntheticKernel.Code] = writesBack
            ? [.word(0xF849_0D09), .word(0xAA08_03F1)] // ldr x9, [x8, #0x90]! ; mov x17, x8
            : [.word(0x9102_4109), .word(0xF940_4908), .word(0xAA09_03F1)] // add x9, x8, #0x90 ; ldr x8, [x8, #0x90] ; mov x17, x9
        try kernel.function("init", [entry, move(20, 2), move(19, 0)]
            // The descriptor and its 0x4000 bytes, kept at self + 0x228.
            + [word(ARM64Encoder.encodeMovzW(rd: 2, imm16: 0x4000)), .call("allocate"), move(22, 0),
               word(ARM64Encoder.encodeStrXUnsignedOffset(rt: 22, rn: 19, offset: 0x228))]
            + load(8, "superclass") + slot
            + [move(0, 19), move(2, 20), .word(writesBack ? 0xD73F_0931 : 0xD73F_0911)] // blraa x9 or x8, x17
            // The task root's header, up to its end at 0x28.
            + [word(ARM64Encoder.encodeMovzW(rd: 9, imm16: 2)), .word(0x2900_2500), // stp w0, w9, [x8]
               word(ARM64Encoder.encodeStrXUnsignedOffset(rt: 31, rn: 8, offset: 8)),
               word(ARM64Encoder.encodeStrWUnsignedOffset(rt: 31, rn: 8, offset: 0x10)),
               word(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 9, rn: 19, offset: 0x248)),
               .word(0xF801_4109), .word(0xF801_C11F), // stur x9, [x8, #0x14] ; stur xzr, [x8, #0x1c]
               word(ARM64Encoder.encodeStrWUnsignedOffset(rt: 31, rn: 8, offset: 0x24)),
               word(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 0, rn: 19, offset: 0x228)),
               word(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 16, rn: 0, offset: 0))]
            + [.address(0, "lock message"), .call("log"), exit])
        try kernel.function("superclass init", [
            entry, move(21, 2), move(19, 0), move(0, 21), .call("task_reference"),
            word(ARM64Encoder.encodeStrXUnsignedOffset(rt: 21, rn: 19, offset: 0x18)), exit,
        ])

        try kernel.function("append credentials", [
            entry, move(0, 23), .call("cs_get_cdhash"), .compareBranch(0, nonzero: false, "no hash"), move(3, 0),
            word(ARM64Encoder.encodeMovzW(rd: 2, imm16: 20)), .call("append"), .jump("task"),
            .label("no hash"), .address(3, "cdhash message"), .call("log"),
            .label("task"), word(ARM64Encoder.encodeLdrBUnsignedOffset(rt: 8, rn: 19, offset: 0x458)),
            .testBranch(8, bit: 1, nonzero: false, "end"),
        ] + load(8, "proc_struct_size") + [
            .word(0x8B13_0100), .compareBranch(0, nonzero: false, "end"), // add x0, x8, x19
            .label("end"), exit,
        ])
        try kernel.function("get_bsdtask_info", load(8, "proc_struct_size") + [
            .word(0xEB08_0001), .branch(.eq, "tail"), word(ARM64Encoder.encodeB(from: 0, to: 0x10)), // subs x1, x0, x8
            .label("tail"), word(ARM64Encoder.encodeLdrWUnsignedOffset(rt: 10, rn: 0, offset: 0x3C8)),
            .word(0x7209_015F), .word(0x9A81_03E0), .word(ARM64.retU32), // tst w10, #0x800000 ; csel x0, xzr, x1, eq
        ])
        return kernel
    }

    @Test(arguments: [false, true])
    func `finds the task's owner through either shape of the superclass call`(writesBack: Bool) throws {
        let (data, places) = try Self.kernel(writesBack: writesBack).image()
        let patcher = prepared(data)
        #expect(patcher.patchParavirtTask3Version())
        let prefix = FirmwarePatchSetCatalog.paravirtTask3Patch
        let records = Dictionary(uniqueKeysWithValues: patcher.patches.map { ($0.patchID, $0) })
        #expect(Set(records.keys) == Set(["request", "features", "features_code", "identity_hook", "identity_code"].map { prefix + "." + $0 }))

        let code = try #require(records[prefix + ".identity_code"]), hook = try #require(records[prefix + ".identity_hook"])
        // The initializer of the superclass keeps the task at + 0x18.
        let owner = try #require(ARM64Disassembler().disassemble(code.patchedBytes, at: UInt64(code.fileOffset)).first {
            $0.mnemonic == "ldr" && $0.detail?.operands.last?.mem.base == .x(19)
        })
        #expect(owner.detail?.operands.last?.mem.disp == 0x18)
        #expect(try hook.fileOffset > #require(places["init"]))
        for availability in [(true, true), (false, true), (true, false)] {
            try executeTrampoline(code, hook: hook, procAvailable: availability.0, hashAvailable: availability.1)
        }
        let clamp = try #require(records[prefix + ".features_code"]), features = try #require(records[prefix + ".features"])
        for (granted, expected): (UInt64, UInt64) in [(252, 245), (245, 245), (233, 233), (0x8000_00F5, 0x8000_00F5)] {
            #expect(try executeFeatureClamp(clamp, branch: features, granted: granted) == expected)
        }
    }

    /// cloudOS 27.2's kext asks for 252 and writes the identity itself.
    @Test func `a kext that asks for the version itself is left alone`() throws {
        let patcher = try prepared(Self.kernel(version: 252, writesBack: true).image().data)
        #expect(patcher.patchParavirtTask3Version())
        #expect(patcher.patches.isEmpty)
        #expect(patcher.patchesInPlace == [FirmwarePatchSetCatalog.paravirtTask3Patch])
    }

    @Test func `another use of the superclass table is not its initializer`() throws {
        var kernel = try Self.kernel(writesBack: false)
        // add x9, x8, #0x90 ; ldr x8, [x9, #0x90]
        try kernel.replace(in: "init", 0xF940_4908, with: [.word(0xF940_4928)])
        let patcher = try prepared(kernel.image().data)
        #expect(!patcher.patchParavirtTask3Version())
        #expect(patcher.patches.isEmpty)
        #expect(patcher.patchesInPlace.isEmpty)
    }
}
