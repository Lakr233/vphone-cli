@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

/// Every fixture is frozen from TextRecognition of iOS 27.3.1 (24C101) or
/// 26.6.2 (23G90) at its own address, so branches and page references stay as
/// Apple built them.
@Suite("TextRecognition E5 models without a Neural Engine")
struct DyldSharedCacheTextRecognitionANETests {
    typealias Patcher = DyldSharedCacheTextRecognitionANEPatcher

    struct Function {
        let address: UInt64
        var words: [UInt32]
        var code: [ARM64Instruction] {
            ARM64Disassembler().disassemble(words.reduce(into: Data()) { $0 += ARM64.encodeU32($1) }, at: address)
        }

        func with(_ index: Int, _ word: Data?) throws -> Function {
            var copy = self
            copy.words[index] = try #require(word).loadLE(UInt32.self, at: 0)
            return copy
        }

        func applying(_ edit: Patcher.Edit) -> Function {
            var copy = self
            for offset in stride(from: 0, to: edit.replacement.count, by: 4) {
                copy.words[Int(edit.address - address) / 4 + offset / 4] = edit.replacement.loadLE(UInt32.self, at: offset)
            }
            return copy
        }
    }

    /// `_deviceHasModernNeuralEngine`, through its fast-path `ret`.
    let predicate = Function(address: 0x1_DFD6_0A64, words: [
        0xd0075d08, 0xf943b508, 0xb100051f, 0x54000081, 0xd0075d08, 0x395b6500, 0xd65f03c0,
    ])
    /// `___deviceHasModernNeuralEngine_block_invoke`.
    let block = Function(address: 0x1_DFDB_16BC, words: [
        0xd503237f, 0xa9bf7bfd, 0x910003fd, 0xb0075a88, 0xf943b108, 0xb100051f, 0x540001c1, 0xb0075a88, 0x395b6108, 0x36000128,
        0xb00484e0, 0x911f0000, 0x52800021, 0x940b7dec, 0xf1007c1f, 0x1a9fd7e8, 0xb0075a89, 0x391b6528, 0xa8c17bfd, 0xd65f0fff,
    ])
    let answer: UInt64 = 0x1_E009_0EA0
    /// `___deviceHasAppleNeuralEngine_block_invoke`, through its last call.
    let existenceBlock = Function(address: 0x1_DFD4_DC78, words: [
        0xd503237f, 0xa9be4ff4, 0xa9017bfd, 0x910043fd, 0x940d345e, 0x940d1521, 0xaa0003f3, 0x940de42b, 0xaa0003f4, 0x940d1539,
        0x340000d4, 0xb0075da8, 0x391b611f, 0xa9417bfd, 0xa8c24ff4, 0xd65f0fff, 0x5284e2e0, 0x12800001, 0x940d13f0, 0xf100001f,
        0x1a9f07e8, 0xb0075da9, 0x391b6128,
    ])
    let createContext: UInt64 = 0x1_E009_2C80
    /// The two getters: `{ devices 4, resident }` and `{ devices 1 }`.
    let neuralEngineOptions = Function(address: 0x1_DFE8_4408, words: [0x52800089, 0xf9000109, 0x52800029, 0x39002109, 0xd65f03c0])
    let cpuOptions = Function(address: 0x1_DFE8_441C, words: [0x52800029, 0xf9000109, 0x3900211f, 0xd65f03c0])
    /// `-[CRTableStructureRecognizer getEncoderEngine:]` from its call on.
    let engineChoice = Function(address: 0x1_DFD8_E4A0, words: [
        0x97ff4971, 0xf00485e8, 0x91138108, 0xf00485e9, 0x91140129, 0x7100001f, 0x9a881135, 0x528000a8, 0x5284e2e9, 0x1a881133,
    ])

    func predicateEdit(_ predicate: Function, _ block: Function) throws -> Patcher.Edit {
        try Patcher.predicateEdit(name: "_deviceHasModernNeuralEngine", predicate: predicate.code, block: block.code, answer: answer) { _ in [] }
    }

    /// iOS 27: Swift `CRNeuralTextDetectorV3.useE5Detector`.
    let choice = Function(address: 0x1_DFEE_1154, words: [0xd503237f, 0xa9bf7bfd, 0x910003fd, 0x97f9fe41, 0xa8c17bfd, 0xd65f0fff])
    /// iOS 26: `+[CRNeuralTextDetectorV3 useE5Detector]`, one tail call into
    /// `_deviceHasH16OrLaterNeuralEngine`, and that predicate with its block.
    let choice26 = Function(address: 0x1_B65E_F8A8, words: [0x17fd30e9])
    let predicate26 = Function(address: 0x1_B653_BC4C, words: [
        0xd01b66e8, 0xf944f508, 0xb100051f, 0x54000081, 0xd01b66e8, 0x3964c900, 0xd65f03c0,
    ])
    let block26 = Function(address: 0x1_B653_BC94, words: [
        0xd503237f, 0xa9bf7bfd, 0x910003fd, 0xd01b66e8, 0xf944ed08, 0xb100051f, 0x540001c1, 0xd01b66e8, 0x3964c108, 0x36000128,
        0xb01df920, 0x91068000, 0x52800021, 0x94b94cba, 0xf1033c1f, 0x1a9fd7e8, 0xd01b66e9, 0x3924c928, 0xa8c17bfd, 0xd65f0fff,
    ])
    let answer26: UInt64 = 0x1_B938_EFB0
    /// iOS 26: `+[CRE5MLUtilities E5RTProgramLibraryCompilationOptionsForModelSource:]`.
    let defaultOptions = Function(address: 0x1_B659_10BC, words: [
        0xd503237f, 0xa9bf7bfd, 0x910003fd, 0xf017c008, 0xf9478500, 0x94b7fa5c, 0xa8c17bfd, 0xd50323ff, 0xca1e07d0, 0xb6f00050,
        0xd4388e20, 0x14b7fa66,
    ])
    let plainObject: [UInt64] = [0x1_B938_FA40, 0x1_B938_FA80]

    // MARK: - What a guest gets

    /// What the predicate returns on a guest: runs the few instructions the
    /// block and the predicate consist of. `subtype` is MobileGestalt's answer,
    /// which is the caller's default 1 when the device tree has no `ane-type`.
    func modernAnswer(_ predicate: Function, _ block: Function, engineExists: Bool, subtype: UInt64) throws -> UInt64 {
        var memory: [UInt64: UInt64] = [0x1_EE90_26D8: engineExists ? 1 : 0]
        for code in [block.code, predicate.code] {
            var registers: [String: UInt64] = [:]
            var flags: (left: Int64, right: Int64) = (0, 0)
            var next = code.startIndex
            func key(_ register: ARM64Register) -> String { String((register.name ?? "").dropFirst()) }
            while next < code.endIndex {
                let instruction = code[next]
                let operands = instruction.detail?.operands ?? []
                next += 1
                switch instruction.mnemonic {
                case "pacibsp", "stp", "ldp": break
                case "ret", "retab": next = code.endIndex; if code.first?.address == predicate.address { return registers["0"] ?? 0 }
                case "adrp": registers[key(operands[0].reg)] = UInt64(operands[1].imm)
                case "mov": registers[key(operands[0].reg)] = operands[1].type == .immediate ? UInt64(operands[1].imm) : 0
                case "add": registers[key(operands[0].reg)] = (registers[key(operands[1].reg)] ?? 0) + UInt64(max(operands[2].imm, 0))
                // The once tokens: initialized.
                case "ldr": registers[key(operands[0].reg)] = .max
                case "ldrb", "strb":
                    let address = (registers[key(operands[1].mem.base)] ?? 0) + UInt64(operands[1].mem.disp)
                    if instruction.mnemonic == "ldrb" { registers[key(operands[0].reg)] = memory[address] ?? 0 }
                    else { memory[address] = registers[key(operands[0].reg)] ?? 0 }
                case "bl": registers["0"] = subtype
                case "cmn": flags = (Int64(bitPattern: registers[key(operands[0].reg)] ?? 0), -operands[1].imm)
                case "cmp": flags = (Int64(bitPattern: registers[key(operands[0].reg)] ?? 0), operands[1].imm)
                case "cset": registers[key(operands[0].reg)] = flags.left > flags.right ? 1 : 0
                case "b.ne": #expect(flags.left == flags.right)
                case "tbz":
                    if (registers[key(operands[0].reg)] ?? 0) & 1 == 0 {
                        next = try #require(code.firstIndex { $0.address == UInt64(operands[2].imm) })
                    }
                case "nop": break
                default: Issue.record("unexpected \(instruction)")
                }
            }
        }
        return 0
    }

    @Test func `a guest without a Neural Engine selects the E5 models`() throws {
        // As shipped: a phone does, a guest does not.
        #expect(try modernAnswer(predicate, block, engineExists: true, subtype: 512) == 1)
        #expect(try modernAnswer(predicate, block, engineExists: false, subtype: 1) == 0)
        let edit = try predicateEdit(predicate, block)
        #expect(try modernAnswer(predicate.applying(edit), block, engineExists: false, subtype: 1) == 1)
    }

    @Test func `removing the existence test alone changes nothing on a guest`() throws {
        let earlier = try block.with(9, ARM64.nop)
        #expect(try modernAnswer(predicate, earlier, engineExists: false, subtype: 1) == 0)
    }

    // MARK: - The predicate

    @Test func `takes the predicate the detector itself asks`() throws {
        let predicates = ["_deviceHasAppleNeuralEngine": 0x1_DFDB_1674, "_deviceHasModernNeuralEngine": predicate.address,
                          "_deviceHasH16OrLaterNeuralEngine": 0x1_DFDB_1724]
        #expect(try Patcher.predicate(askedBy: choice.code, among: predicates) == "_deviceHasModernNeuralEngine")
        let predicates26 = ["_deviceHasAppleNeuralEngine": 0x1_B653_BAD8, "_deviceHasModernNeuralEngine": 0x1_B653_BB9C,
                            "_deviceHasH16OrLaterNeuralEngine": predicate26.address]
        #expect(try Patcher.predicate(askedBy: choice26.code, among: predicates26) == "_deviceHasH16OrLaterNeuralEngine")
        // Asks none, asks whether there is an engine at all, or asks two.
        #expect(throws: (any Error).self) { try Patcher.predicate(askedBy: choice.code, among: predicates26) }
        #expect(throws: (any Error).self) {
            try Patcher.predicate(askedBy: choice.code, among: ["_deviceHasAppleNeuralEngine": predicate.address])
        }
        let two = try choice.with(4, ARM64Encoder.encodeBL(from: Int(choice.address) + 16, to: 0x1_DFDB_1724))
        #expect(throws: (any Error).self) { try Patcher.predicate(askedBy: two.code, among: predicates) }
    }

    @Test func `patches the iOS 26 predicate the same way`() throws {
        func edit(_ block: Function) throws -> Patcher.Edit {
            try Patcher.predicateEdit(name: "p", predicate: predicate26.code, block: block.code, answer: answer26) { _ in [] }
        }
        #expect(try edit(block26) == .init(address: predicate26.address, replacement: ARM64.movW0_1 + ARM64.ret, alreadyPatched: false))
        #expect(throws: (any Error).self) { try edit(block) }
    }

    @Test func `answers true from the entry and accepts its own code`() throws {
        let edit = try predicateEdit(predicate, block)
        #expect(edit == .init(address: predicate.address, replacement: ARM64.movW0_1 + ARM64.ret, alreadyPatched: false))
        #expect(try predicateEdit(predicate.applying(edit), block).alreadyPatched)
    }

    @Test func `refuses a predicate that does not return its block's answer`() throws {
        // The neighbouring byte: the H16 predicate's.
        let other = try block.with(17, ARM64.encodeU32(0x391b6928))
        #expect(throws: (any Error).self) { try predicateEdit(predicate, other) }
        // Returns another register.
        let register = try predicate.with(5, ARM64.encodeU32(0x395b6501))
        #expect(throws: (any Error).self) { try predicateEdit(register, block) }
        // Also when the entry is patched already.
        let patched = try predicate.applying(predicateEdit(predicate, block))
        #expect(throws: (any Error).self) { try predicateEdit(patched, block.with(13, ARM64.nop)) }
    }

    @Test func `refuses a block that does not store a comparison of MobileGestalt's answer`() throws {
        for (index, word) in [
            (13, ARM64Encoder.encodeBL(from: Int(block.address) + 13 * 4, to: Int(answer) + 4)),
            (14, ARM64.nop),
            (15, ARM64Encoder.encodeMovzW(rd: 8, imm16: 1)),
            (17, ARM64.nop),
        ] {
            #expect(throws: (any Error).self, "instruction \(index)") { try predicateEdit(predicate, block.with(index, word)) }
        }
        // Two questions to MobileGestalt cannot be told apart.
        let twice = try block.with(12, ARM64Encoder.encodeBL(from: Int(block.address) + 12 * 4, to: Int(answer)))
        #expect(throws: (any Error).self) { try predicateEdit(predicate, twice) }
    }

    @Test func `follows a call through a branch stub`() throws {
        let stub: UInt64 = 0x1_E010_0000
        let page = try #require(ARM64Encoder.encodeADRP(rd: 16, pc: stub, target: answer))
        let low = try #require(ARM64Encoder.encodeAddImm12(rd: 16, rn: 16, imm12: UInt32(answer & 0xFFF)))
        let branch = try #require(ARM64Encoder.encodeBR(rn: 16))
        let far = try block.with(13, ARM64Encoder.encodeBL(from: Int(block.address) + 13 * 4, to: Int(stub)))
        let edit = try Patcher.predicateEdit(name: "_deviceHasModernNeuralEngine", predicate: predicate.code, block: far.code, answer: answer) { address in
            #expect(address == stub)
            return ARM64Disassembler().disassemble(page + low + branch, at: address)
        }
        #expect(edit.address == predicate.address)
        #expect(throws: (any Error).self) { try predicateEdit(predicate, far) }
    }

    // MARK: - The compile options

    @Test func `the Neural Engine option continues in the CPU option`() throws {
        #expect(Patcher.compileOptions(of: neuralEngineOptions.code) == .init(devices: 4, fullyResident: true))
        #expect(Patcher.compileOptions(of: cpuOptions.code) == .init(devices: 1, fullyResident: false))
        let edit = try Patcher.compileOptionsEdit(neuralEngine: neuralEngineOptions.code, cpu: cpuOptions.code)
        #expect(edit.address == neuralEngineOptions.address)
        let patched = neuralEngineOptions.applying(edit)
        #expect(DyldSharedCacheMetalVertexFormatPatcher.branchTarget(patched.code[0], mnemonic: "b") == cpuOptions.address)
        #expect(try Patcher.compileOptionsEdit(neuralEngine: patched.code, cpu: cpuOptions.code).alreadyPatched)
    }

    @Test func `refuses options that are not one device each`() throws {
        func refuses(_ neuralEngine: Function, _ cpu: Function) {
            #expect(throws: (any Error).self) { try Patcher.compileOptionsEdit(neuralEngine: neuralEngine.code, cpu: cpu.code) }
        }
        // The same option twice, and the two exchanged.
        refuses(cpuOptions, cpuOptions)
        refuses(cpuOptions, neuralEngineOptions)
        // Two devices.
        try refuses(neuralEngineOptions.with(0, ARM64Encoder.encodeMovzW(rd: 9, imm16: 6)), cpuOptions)
        try refuses(neuralEngineOptions, cpuOptions.with(0, ARM64Encoder.encodeMovzW(rd: 9, imm16: 3)))
        // Code that does more than store constants.
        try refuses(neuralEngineOptions.with(2, ARM64Encoder.encodeBL(from: 0, to: 64)), cpuOptions)
        try refuses(neuralEngineOptions, cpuOptions.with(2, ARM64.nop))
    }

    @Test func `accepts only default options where no device is named`() throws {
        try Patcher.requireDefaultOptions(in: defaultOptions.code, allowed: plainObject) { _ in [] }
        let more = try defaultOptions.with(3, ARM64Encoder.encodeBL(from: Int(defaultOptions.address) + 12, to: 0x1_B66B_3500))
        #expect(throws: (any Error).self) { try Patcher.requireDefaultOptions(in: more.code, allowed: plainObject) { _ in [] } }
        let other = try defaultOptions.with(5, ARM64Encoder.encodeBL(from: Int(defaultOptions.address) + 20, to: 0x1_B66B_3500))
        #expect(throws: (any Error).self) { try Patcher.requireDefaultOptions(in: other.code, allowed: plainObject) { _ in [] } }
        #expect(throws: (any Error).self) { try Patcher.requireDefaultOptions(in: [], allowed: plainObject) { _ in [] } }
    }

    // MARK: - The model source

    /// iOS 26: `+[CRTextDetectorModelV3E5ML defaultURLOfModelInThisBundle]`
    /// from its first call through the check of the path it got.
    let folderRequest = Function(address: 0x1_B652_B178, words: [
        0x94061e72, 0xaa1d03fd, 0x94b992dc, 0xaa0003f4, 0x901df9a2, 0x911c0042, 0x901df9a3, 0x91150063, 0x94063b22, 0xaa1d03fd,
        0x94b992d4, 0xaa0003f3, 0x94b9929a, 0xb4000133,
    ])
    let pathForResource: UInt64 = 0x1_B66B_9E20
    /// iOS 26: `+[_VisionCoreE5RTCompiledMLModelSource isModelSourceURL:]`.
    let sourceTest = Function(address: 0x1_E29F_E1EC, words: [
        0xd503237f, 0xa9bd57f6, 0xa9014ff4, 0xa9027bfd, 0x910083fd, 0xaa0203f3, 0x94cb4d9f, 0xaa1303e0, 0x9400e6ed, 0x34000220,
        0xaa1303e0, 0x9400e752, 0xaa1d03fd, 0x94cb4d90, 0xaa0003f5, 0x9400e95e, 0xaa1d03fd, 0x94cb4d8c, 0xaa0003f6, 0x90094c42,
        0x913b4042, 0x9400e6d8, 0xaa0003f4, 0x94cb4d5a, 0x94cb4d55, 0x14000002, 0x52800014, 0x94cb4d4a, 0xaa1403e0, 0xa9427bfd,
        0xa9414ff4, 0xa8c357f6, 0xd65f0fff,
    ])
    /// The constant strings those two functions name.
    let strings: [UInt64: String] = [0x1_F245_F700: "cr_td_model_v3_e5.mlmodelc", 0x1_F245_F540: "bundle", 0x1_F538_6ED0: "mlmodelc"]

    func request(_ function: Function) throws -> Patcher.FolderRequest {
        try Patcher.folderRequest(in: function.code, lookup: pathForResource) { try #require(strings[$0]) }
    }

    func accepted(_ function: Function) throws -> String {
        try Patcher.acceptedExtension(in: function.code, pathExtension: 0x1_E2A3_87A0, isEqual: 0x1_E2A3_7DA0) { try #require(strings[$0]) }
    }

    @Test func `asks for the folder the iOS 26 loader opens`() throws {
        // As shipped: a folder VisionCore does not take for a model source.
        let shipped = try request(folderRequest)
        #expect(shipped == .init(resource: "cr_td_model_v3_e5.mlmodelc", type: "bundle", typeAddress: folderRequest.address + 24))
        let accepted = try accepted(sourceTest)
        #expect(accepted == "mlmodelc")
        #expect(shipped.type != accepted)

        guard case let .folder(name, edit) = try Patcher.modelSource(request: shipped, accepted: accepted) else {
            Issue.record("no folder")
            return
        }
        #expect(name == "cr_td_model_v3_e5.mlmodelc")
        #expect((name as NSString).pathExtension == accepted)
        #expect(!edit.alreadyPatched)
        // The type becomes nil; the resource and the call are untouched.
        let patched = folderRequest.applying(edit)
        #expect(zip(patched.words, folderRequest.words).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset) == [6, 7])
        #expect(patched.code[6].mnemonic == "mov" && patched.code[6].detail?.operands[0].reg == .x(3) && patched.code[6].detail?.operands[1].imm == 0)
        let again = try request(patched)
        #expect(again == .init(resource: name, type: nil, typeAddress: edit.address))
        #expect(try Patcher.modelSource(request: again, accepted: accepted)
            == .folder(name, .init(address: edit.address, replacement: edit.replacement, alreadyPatched: true)))
    }

    @Test func `says why a detector has no way to a model source`() throws {
        func fact(_ resource: String, _ type: String?, _ accepted: String) throws -> String? {
            guard case let .unreachable(fact) = try Patcher.modelSource(
                request: .init(resource: resource, type: type, typeAddress: 0), accepted: accepted,
            ) else { return nil }
            return fact
        }
        #expect(try fact("detector", "bundle", "mlmodelc")
            == "VisionCore opens a model source in a .mlmodelc folder and the text detector asks for detector.bundle")
        #expect(try fact("detector.mlmodelc", "bundle", "mlpackage") != nil)
        #expect(try fact("detector.mlmodelc", "mlmodelc", "mlmodelc") != nil)
        #expect(try fact("detector", nil, "mlmodelc") != nil)
        #expect(try fact("detector.mlmodelc", "bundle", "mlmodelc") == nil)
    }

    @Test func `refuses a request or a test it cannot read`() throws {
        for (index, word) in [
            (4, ARM64.nop), (5, ARM64.nop), (7, ARM64.nop),
            // The type comes from somewhere else, is another number, or only looks cleared.
            (7, ARM64Encoder.encodeMovX(rd: 3, rm: 20)),
            (7, ARM64Encoder.encodeMovzX(rd: 3, imm16: 0)),
            (8, ARM64Encoder.encodeBL(from: Int(folderRequest.address) + 32, to: 0x1_B66B_9E40)),
            (0, ARM64Encoder.encodeBL(from: Int(folderRequest.address), to: Int(pathForResource))),
        ] {
            #expect(throws: (any Error).self, "instruction \(index)") { try request(folderRequest.with(index, word)) }
        }
        for (index, word) in [
            (15, ARM64.nop), (19, ARM64.nop), (20, ARM64.nop), (21, ARM64.nop),
            (21, ARM64Encoder.encodeBL(from: Int(sourceTest.address) + 84, to: 0x1_E2A3_7F60)),
        ] {
            #expect(throws: (any Error).self, "instruction \(index)") { try accepted(sourceTest.with(index, word)) }
        }
    }

    @Test func `reads the compiler's operation sets`() {
        let strings = Data("mil\0ios15\0ios16\0ios\0iosX\0ios18\0ios18.cast\0\0ios19\0".utf8)
        #expect(Patcher.operationSets(in: strings) == ["ios15", "ios16", "ios18", "ios19"])
        #expect(Patcher.operationSets(in: Data()).isEmpty)
    }

    // MARK: - Callers

    @Test func `finds calls and tail calls and refuses a function without any`() throws {
        let base: UInt64 = 0x1_0000_0000
        let code = try ARM64.nop
            + #require(ARM64Encoder.encodeBL(from: Int(base) + 4, to: Int(base) + 0x100))
            + #require(ARM64Encoder.encodeB(from: Int(base) + 8, to: Int(base) + 0x100))
            + #require(ARM64Encoder.encodeBL(from: Int(base) + 12, to: Int(base) + 0x200))
        let calls = Patcher.callers(of: [base + 0x100, base + 0x300], in: code, at: base, disassembler: ARM64Disassembler())
        #expect(calls == [base + 0x100: [base + 4, base + 8]])
        try Patcher.requireCallers(calls, of: [("used", base + 0x100)])
        #expect(throws: (any Error).self) { try Patcher.requireCallers(calls, of: [("used", base + 0x100), ("unused", base + 0x300)]) }
    }

    @Test func `reads the Neural Engine's Espresso number from the existence test`() throws {
        #expect(try Patcher.neuralEngineNumber(in: existenceBlock.code, createContext: createContext) { _ in [] } == 10007)
        #expect(throws: (any Error).self) {
            try Patcher.neuralEngineNumber(in: existenceBlock.code, createContext: createContext + 4) { _ in [] }
        }
    }

    @Test func `a caller that chooses the Neural Engine asks whether there is one`() throws {
        let existence: UInt64 = 0x1_DFD4_DC40
        let end = engineChoice.address + UInt64(engineChoice.words.count * 4)
        func edits(_ calls: [UInt64], _ function: Function, engine: Int64 = 10007) throws -> [Patcher.Edit] {
            try Patcher.engineChoiceEdits(
                calls: calls, starts: [function.address], textEnd: end, engine: engine, existence: existence,
            ) { _ in function.code }
        }
        let found = try edits([engineChoice.address], engineChoice)
        #expect(found.map(\.address) == [engineChoice.address])
        let patched = engineChoice.applying(try #require(found.first))
        #expect(DyldSharedCacheMetalVertexFormatPatcher.branchTarget(patched.code[0], mnemonic: "bl") == existence)
        // One that names no engine keeps the modern answer.
        #expect(try edits([engineChoice.address], engineChoice, engine: 10008).isEmpty)
        #expect(throws: (any Error).self) { try edits([engineChoice.address, engineChoice.address + 4], engineChoice) }
        #expect(throws: (any Error).self) { try edits([engineChoice.address - 4], engineChoice) }
    }

    // MARK: - Installed guests

    @Test func `a record of the existence test is the earlier implementation`() throws {
        let outdated = try #require(DyldSharedCacheUndoLog.outdatedImplementations[FirmwareGuestSystemPatchSet.textRecognitionANE])
        func record(_ address: UInt64, _ original: Data) -> DyldSharedCacheUndoLog.Record {
            .init(patchID: FirmwareGuestSystemPatchSet.textRecognitionANE, chunk: "", fileOffset: 0, vma: address, original: original)
        }
        #expect(outdated(record(block.address + 36, ARM64.encodeU32(block.words[9]))))
        for edit in try [
            predicateEdit(predicate, block),
            Patcher.compileOptionsEdit(neuralEngine: neuralEngineOptions.code, cpu: cpuOptions.code),
        ] {
            let function = edit.address == predicate.address ? predicate : neuralEngineOptions
            let original = function.words.prefix(edit.replacement.count / 4).reduce(into: Data()) { $0 += ARM64.encodeU32($1) }
            #expect(!outdated(record(edit.address, original)))
        }
        #expect(!outdated(record(engineChoice.address, ARM64.encodeU32(engineChoice.words[0]))))
    }
}
