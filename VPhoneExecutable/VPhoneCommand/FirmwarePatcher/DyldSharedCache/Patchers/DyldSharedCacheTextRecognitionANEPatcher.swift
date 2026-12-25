// TextRecognition runs its E5 text detector on a new enough Neural Engine and
// a CPU detector otherwise; from iOS 27 the same answer also chooses the Latin,
// Arabic and Devanagari recognizers and the orientation model. The iPhone
// firmware ships the CPU detector without its weights, because a physical iPhone
// never loads it, so a guest that is not given the E5 models fails every
// accurate request with CRImageReaderError 9.
//
// `vphone-hv` attaches no Neural Engine and the guest's device tree has none,
// so MobileGestalt has no `AppleNeuralEngineSubtype` and the predicate is false
// whatever it is compared with. The E5 models do not need the engine: `cfw
// install` adds their MIL sources from the host (see
// `CustomFirmwareTextRecognitionModels`) and E5RT compiles them for the devices
// the caller allows. Up to iOS 26 the framework names no devices. From iOS 27 it
// allows the Neural Engine alone (`E5RTProgramLibraryCompilationOptions.pureANE`),
// beside a `pureCPU` option that nothing in it uses.
//
// The changes belong together, each found by the name and the behaviour of the
// function it is in:
//
// 1. The predicate the detector's own `useE5Detector` asks answers true. It is
//    verified to return the byte its block stores from `MGGetSInt64Answer`.
// 2. `pureANE` continues in `pureCPU`. Both are verified to do nothing but
//    store a set of devices and a flag. Without them, the framework's options
//    are verified to be the defaults.
// 3. A caller that takes the predicate's answer for an engine to run on (the
//    table structure encoder, which hands Espresso the Neural Engine) asks
//    `deviceHasAppleNeuralEngine` instead, which stays false. Such a caller is
//    known by the engine number, read from that predicate's own block.
//
// A function nothing calls is refused: patching it would be reported as live
// and change nothing.

import Foundation
import VPhonePatchKit

public struct DyldSharedCacheTextRecognitionANEPatch: Sendable {
    /// The instructions to replace, in address order. Empty without TextRecognition.
    public let siteVMAs: [UInt64]
    public let wasAlreadyPatched: Bool
    public let sitesWritten: Int
    public let reattestation: DyldSharedCacheReattestation?
    public let outcome: FirmwareGuestPatchOutcome
}

public enum DyldSharedCacheTextRecognitionANEPatcher {
    public static let imagePath = "/System/Library/PrivateFrameworks/TextRecognition.framework/TextRecognition"
    /// `CRNeuralTextDetectorV3.useE5Detector`, in Swift and in Objective-C.
    static let detectorChoiceSymbols = [
        "_$s15TextRecognition08CRNeuralA10DetectorV3C05useE5D0SbyFZ",
        "+[CRNeuralTextDetectorV3 useE5Detector]",
    ]
    /// The predicates on the Neural Engine are named `_deviceHas…NeuralEngine`.
    static let predicateName = (prefix: "_deviceHas", suffix: "NeuralEngine")
    static let existenceSymbol = "_deviceHasAppleNeuralEngine"
    /// Static getters of `TextRecognition.E5RTProgramLibraryCompilationOptions`.
    static let neuralEngineOptionsSymbol = "_$s15TextRecognition36E5RTProgramLibraryCompilationOptionsV7pureANEACvgZ"
    static let cpuOptionsSymbol = "_$s15TextRecognition36E5RTProgramLibraryCompilationOptionsV7pureCPUACvgZ"
    /// Where a TextRecognition without those getters makes its options.
    static let defaultOptionsSymbol = "+[CRE5MLUtilities E5RTProgramLibraryCompilationOptionsForModelSource:]"
    static let objcImage = "/usr/lib/libobjc.A.dylib"
    static let plainObjectSymbols = ["_objc_alloc_init", "_objc_autoreleaseReturnValue"]
    static let gestaltImage = "/usr/lib/libMobileGestalt.dylib"
    static let gestaltSymbol = "_MGGetSInt64Answer"
    static let espressoImage = "/System/Library/PrivateFrameworks/Espresso.framework/Espresso"
    static let createContextSymbol = "_espresso_create_context"
    static let maximumTextSize: UInt64 = 64 << 20

    /// Bytes to put at an address, and whether they are there already.
    struct Edit: Equatable {
        let address: UInt64
        let replacement: Data
        let alreadyPatched: Bool
    }

    /// What a compile option getter stores for its caller.
    struct CompileOptions: Equatable {
        /// The set of devices E5RT may compile for.
        var devices: UInt64
        /// Whether every operation has to run on the Neural Engine.
        var fullyResident: Bool
    }

    @discardableResult
    public static func patch(
        chunksDirectory: URL,
        dryRun: Bool = false,
        captureUndo: Bool = false,
        onUndo: ((DyldSharedCacheUndoLog) -> Void)? = nil,
        log: ((String) -> Void)? = DyldSharedCacheCodeSignature.stderrLog,
    ) throws -> DyldSharedCacheTextRecognitionANEPatch {
        let chunks = try DyldSharedCacheChunkSet(directory: chunksDirectory, captureUndo: captureUndo)
        do {
            let resolver = try DyldSharedCacheSymbolResolver(chunks: chunks)
            let result = try patch(chunks: chunks, resolver: resolver, dryRun: dryRun, log: log)
            if captureUndo, let undo = chunks.takeUndoLog() { onUndo?(undo) }
            return result
        } catch {
            if captureUndo, let failure = error as? DyldSharedCachePatchRollbackError {
                onUndo?(failure.recoveryUndo)
            }
            throw error
        }
    }

    @discardableResult
    public static func patch(
        chunks: DyldSharedCacheChunkSet,
        resolver: DyldSharedCacheSymbolResolver,
        dryRun: Bool = false,
        log: ((String) -> Void)? = DyldSharedCacheCodeSignature.stderrLog,
    ) throws -> DyldSharedCacheTextRecognitionANEPatch {
        if let absent = try resolver.absenceFact(ofImage: imagePath) {
            return DyldSharedCacheTextRecognitionANEPatch(
                siteVMAs: [], wasAlreadyPatched: false, sitesWritten: 0, reattestation: nil,
                outcome: .notNeeded(absent),
            )
        }
        try resolver.requireLocalSymbols()
        let edits = try discover(chunks: chunks, resolver: resolver, log: log)
        let pending = edits.filter { !$0.alreadyPatched }
        log?("  [\(pending.isEmpty ? "=" : dryRun ? "~" : "+")] E5 models on the CPU at \(edits.count) sites\(pending.isEmpty ? " already patched" : "")")

        var reattestation: DyldSharedCacheReattestation?
        if !dryRun, !pending.isEmpty {
            let spans = pending.map { DyldSharedCacheWriteSpan(vma: $0.address, length: $0.replacement.count) }
            let snapshots = try DyldSharedCachePatchTransaction.snapshots(for: spans, in: chunks)
            chunks.clearRecordedWrites()
            reattestation = try DyldSharedCachePatchTransaction.run(snapshots: snapshots, label: "TextRecognition E5 model patch", log: log) {
                for edit in pending {
                    try chunks.write(at: edit.address, edit.replacement)
                }
                let result = try DyldSharedCacheCodeSignature.reattest(in: chunks, modifiedSpans: spans, log: log)
                guard result.isFullyAttested else {
                    throw PatcherError.patchVerificationFailed("TextRecognition re-attestation skipped \(result.skipped.count) page(s)")
                }
                for edit in pending {
                    guard try chunks.bytesAtVMA(edit.address, length: edit.replacement.count) == edit.replacement else {
                        throw PatcherError.patchVerificationFailed("TextRecognition E5 model patch did not read back at 0x\(hex(edit.address))")
                    }
                }
                return result
            }
        }
        return DyldSharedCacheTextRecognitionANEPatch(
            siteVMAs: edits.map(\.address),
            wasAlreadyPatched: pending.isEmpty,
            sitesWritten: dryRun ? 0 : pending.count,
            reattestation: reattestation,
            outcome: pending.isEmpty ? .alreadyInPlace : .applied,
        )
    }

    // MARK: - Discovery

    static func discover(
        chunks: DyldSharedCacheChunkSet, resolver: DyldSharedCacheSymbolResolver, log: ((String) -> Void)?,
    ) throws -> [Edit] {
        let symbols = try resolver.symbols(inImage: imagePath)
        let choices = detectorChoiceSymbols.filter { symbols[$0] != nil }
        guard choices.count == 1, let choice = choices.first else {
            throw PatcherError.patchSiteNotFound("expected one CRNeuralTextDetectorV3 useE5Detector, found \(choices.count)")
        }
        func address(_ symbol: String) throws -> UInt64 {
            let found = try resolver.addresses(of: symbol, inImage: imagePath)
            guard found.count == 1, let address = found.first else {
                throw PatcherError.patchSiteNotFound("expected one \(symbol) in TextRecognition, found \(found.count)")
            }
            return address
        }
        let disassembler = ARM64Disassembler()
        let text = try textSection(chunks: chunks, resolver: resolver)
        let textEnd = text.address + UInt64(text.code.count)
        let starts = try resolver.functionStarts(inImage: imagePath).sorted()
        func body(_ range: Range<UInt64>) throws -> [ARM64Instruction] {
            try disassembler.disassemble(
                chunks.readAtVMA(range.lowerBound, length: Int(range.upperBound - range.lowerBound)), at: range.lowerBound,
            )
        }
        func code(_ symbol: String) throws -> [ARM64Instruction] {
            try body(function(containing: address(symbol), starts: starts, textEnd: textEnd))
        }
        func readStub(_ address: UInt64) throws -> [ARM64Instruction] {
            disassembler.disassemble(try chunks.readAtVMA(address, length: 12), at: address)
        }

        let name = try predicate(
            askedBy: code(choice),
            among: symbols.filter { $0.key.hasPrefix(predicateName.prefix) && $0.key.hasSuffix(predicateName.suffix) }.mapValues(\.address),
        )
        let predicate = try predicateEdit(
            name: name, predicate: code(name), block: code(blockSymbol(of: name)),
            answer: resolver.address(of: gestaltSymbol, inImage: gestaltImage), readStub: readStub,
        )
        var edits = [predicate]
        var called = [(name: name, address: predicate.address)]
        if symbols[neuralEngineOptionsSymbol] != nil || symbols[cpuOptionsSymbol] != nil {
            let options = try compileOptionsEdit(neuralEngine: code(neuralEngineOptionsSymbol), cpu: code(cpuOptionsSymbol))
            edits.append(options)
            called.append((neuralEngineOptionsSymbol, options.address))
        } else {
            try requireDefaultOptions(
                in: code(defaultOptionsSymbol),
                allowed: plainObjectSymbols.map { try resolver.address(of: $0, inImage: objcImage) }, readStub: readStub,
            )
            log?("  [.] E5 compile options name no device")
        }

        let calls = callers(of: Set(called.map(\.address)), in: text.code, at: text.address, disassembler: disassembler)
        try requireCallers(calls, of: called)
        for function in called {
            log?("  [.] \(function.name) @ 0x\(hex(function.address)), \(calls[function.address]?.count ?? 0) callers")
        }
        let engine = try neuralEngineNumber(
            in: code(blockSymbol(of: existenceSymbol)),
            createContext: resolver.address(of: createContextSymbol, inImage: espressoImage), readStub: readStub,
        )
        let engineEdits = try engineChoiceEdits(
            calls: calls[predicate.address] ?? [], starts: starts, textEnd: textEnd,
            engine: engine, existence: address(existenceSymbol), read: body,
        )
        log?("  [.] calls that choose Espresso engine \(engine) by it: \(engineEdits.isEmpty ? "none" : engineEdits.map { "0x\(hex($0.address))" }.joined(separator: ", "))")
        return (edits + engineEdits).sorted { $0.address < $1.address }
    }

    static func blockSymbol(of function: String) -> String { "__" + function + "_block_invoke" }

    static func textSection(
        chunks: DyldSharedCacheChunkSet, resolver: DyldSharedCacheSymbolResolver,
    ) throws -> (address: UInt64, code: Data) {
        let address = try resolver.headerAddress(ofImage: imagePath)
        let prefix = try chunks.readAtVMA(address, length: 32)
        let commands = Int(prefix.loadLE(UInt32.self, at: 20))
        guard prefix.loadLE(UInt32.self, at: 0) == 0xFEED_FACF, commands <= 1 << 20 else {
            throw PatcherError.invalidFormat("TextRecognition has no usable Mach-O header")
        }
        let sections = MachOParser.parseSections(from: try chunks.readAtVMA(address, length: 32 + commands))
        guard let text = sections["__TEXT,__text"], text.size > 0, text.size <= maximumTextSize, text.size % 4 == 0 else {
            throw PatcherError.invalidFormat("TextRecognition has no usable __text section")
        }
        return (text.address, try chunks.readAtVMA(text.address, length: Int(text.size)))
    }

    // MARK: - The predicate

    /// The one Neural Engine predicate the detector's choice calls or continues in.
    static func predicate(askedBy choice: [ARM64Instruction], among predicates: [String: UInt64]) throws -> String {
        let targets = Set(choice.compactMap { callTarget($0) })
        let asked = predicates.filter { targets.contains($0.value) }
        guard asked.count == 1, let name = asked.first?.key, name != existenceSymbol else {
            throw PatcherError.patchSiteNotFound("useE5Detector: expected one Neural Engine predicate, found \(asked.keys.sorted())")
        }
        return name
    }

    /// The predicate's entry, once its code is verified: it returns the byte
    /// its block stores from comparing MobileGestalt's answer. Its first two
    /// instructions become `mov w0, #1 ; ret`.
    static func predicateEdit(
        name: String, predicate: [ARM64Instruction], block: [ARM64Instruction],
        answer: UInt64, readStub: (UInt64) throws -> [ARM64Instruction],
    ) throws -> Edit {
        guard predicate.count >= 2 else {
            throw PatcherError.patchSiteNotFound("\(name): too short")
        }
        let stored = try storedAnswer(name: name, in: block, answer: answer, readStub: readStub)
        let replacement = ARM64.movW0_1 + ARM64.ret
        if Data(predicate[0].bytes + predicate[1].bytes) == replacement {
            return Edit(address: predicate[0].address, replacement: replacement, alreadyPatched: true)
        }
        let answered = predicate.prefix(through: predicate.firstIndex(where: isReturn) ?? predicate.count - 1)
        let returned = zip(answered, answered.dropFirst()).compactMap { load, end -> UInt64? in
            guard isReturn(end), load.mnemonic == "ldrb", let operands = load.detail?.operands, operands.count == 2,
                  operands[0].type == .register, operands[0].reg == .w(0)
            else { return nil }
            return byteAddress(of: load, after: Array(answered))
        }
        guard returned == [stored] else {
            throw PatcherError.patchSiteNotFound("\(name) does not return the answer its block stores")
        }
        return Edit(address: predicate[0].address, replacement: replacement, alreadyPatched: false)
    }

    /// Where the block stores `MGGetSInt64Answer(…) > limit`.
    static func storedAnswer(
        name: String, in block: [ARM64Instruction], answer: UInt64, readStub: (UInt64) throws -> [ARM64Instruction],
    ) throws -> UInt64 {
        let calls = block.indices.filter { index in
            guard let target = DyldSharedCacheMetalVertexFormatPatcher.branchTarget(block[index], mnemonic: "bl") else { return false }
            return reaches(target, answer, readStub: readStub)
        }
        guard calls.count == 1, let call = calls.first else {
            throw PatcherError.patchSiteNotFound("\(blockSymbol(of: name)): expected one \(gestaltSymbol) call, found \(calls.count)")
        }
        var stored: [UInt64] = []
        let after = Array(block[(call + 1)...])
        if let compare = after.first, compare.mnemonic == "cmp", let compared = compare.detail?.operands,
           compared.count == 2, compared[0].type == .register, compared[0].reg == .x(0), compared[1].type == .immediate,
           after.count > 1, after[1].mnemonic == "cset", let set = after[1].detail?.operands,
           let result = set.first, result.type == .register
        {
            for store in after.dropFirst(2) where store.mnemonic == "strb" {
                guard let operands = store.detail?.operands, operands.count == 2,
                      operands[0].type == .register, operands[0].reg == result.reg,
                      let address = byteAddress(of: store, after: after)
                else { continue }
                stored.append(address)
            }
        }
        guard stored.count == 1, let address = stored.first else {
            throw PatcherError.patchSiteNotFound("\(blockSymbol(of: name)): expected one stored answer, found \(stored.count)")
        }
        return address
    }

    /// The absolute address a byte load or store uses: the last `adrp` into its
    /// base register before it, plus its offset.
    static func byteAddress(of access: ARM64Instruction, after code: [ARM64Instruction]) -> UInt64? {
        guard let operands = access.detail?.operands, operands.count == 2, operands[1].type == .memory,
              operands[1].mem.disp >= 0, operands[1].mem.disp < 4096
        else { return nil }
        let base = operands[1].mem.base
        guard let page = code.last(where: { instruction in
            instruction.address < access.address && instruction.detail?.operands.first.map { $0.type == .register && $0.reg == base } == true
        }), page.mnemonic == "adrp", let value = DyldSharedCacheHomeViewEnvironmentPatcher.immediate(page, 1)
        else { return nil }
        return value + UInt64(operands[1].mem.disp)
    }

    static func isReturn(_ instruction: ARM64Instruction) -> Bool {
        instruction.isReturn || ["ret", "retaa", "retab"].contains(instruction.mnemonic)
    }

    /// Where a `bl` or a tail call goes.
    static func callTarget(_ instruction: ARM64Instruction) -> UInt64? {
        DyldSharedCacheMetalVertexFormatPatcher.branchTarget(instruction, mnemonic: "bl")
            ?? DyldSharedCacheMetalVertexFormatPatcher.branchTarget(instruction, mnemonic: "b")
    }

    static func reaches(_ target: UInt64, _ function: UInt64, readStub: (UInt64) throws -> [ARM64Instruction]) -> Bool {
        target == function
            || (try? readStub(target)).flatMap(DyldSharedCacheHomeViewEnvironmentPatcher.stubDestination) == function
    }

    // MARK: - The compile options

    /// The first instruction of the Neural Engine option becomes a branch to
    /// the CPU option, so every caller gets the CPU's.
    static func compileOptionsEdit(neuralEngine: [ARM64Instruction], cpu: [ARM64Instruction]) throws -> Edit {
        guard let first = neuralEngine.first, let target = cpu.first?.address,
              let replacement = ARM64Encoder.encodeB(from: Int(first.address), to: Int(target))
        else { throw PatcherError.patchSiteNotFound("\(neuralEngineOptionsSymbol): no code") }
        guard let cpuOptions = compileOptions(of: cpu), cpuOptions.devices.nonzeroBitCount == 1, !cpuOptions.fullyResident else {
            throw PatcherError.patchSiteNotFound("\(cpuOptionsSymbol) does not name one device")
        }
        if Data(first.bytes) == replacement {
            return Edit(address: first.address, replacement: replacement, alreadyPatched: true)
        }
        guard let options = compileOptions(of: neuralEngine), options.devices.nonzeroBitCount == 1,
              options.devices != cpuOptions.devices, options.fullyResident
        else {
            throw PatcherError.patchSiteNotFound("\(neuralEngineOptionsSymbol) does not name the Neural Engine alone")
        }
        return Edit(address: first.address, replacement: replacement, alreadyPatched: false)
    }

    /// Refuses options that are more than a new object of their class, whose
    /// defaults name no device: a device list could leave the CPU out.
    static func requireDefaultOptions(
        in code: [ARM64Instruction], allowed: [UInt64], readStub: (UInt64) throws -> [ARM64Instruction],
    ) throws {
        let inside = code.first.map { $0.address ..< $0.address + UInt64(code.count * 4) } ?? 0 ..< 0
        let targets = code.compactMap { callTarget($0) }.filter { !inside.contains($0) }
        let reached = allowed.filter { function in targets.contains { reaches($0, function, readStub: readStub) } }
        guard targets.count == allowed.count, reached.count == allowed.count else {
            throw PatcherError.patchSiteNotFound("\(defaultOptionsSymbol) does more than make the default options")
        }
    }

    /// The options a getter returns through `x8`, when storing constants there
    /// is all it does.
    static func compileOptions(of code: [ARM64Instruction]) -> CompileOptions? {
        var constants: [Int: UInt64] = [:]
        var devices: UInt64?
        var fullyResident: Bool?
        func number(_ register: ARM64Register) -> Int? {
            (0 ..< 31).first { register == .x($0) || register == .w($0) }
        }
        func value(_ register: ARM64Register) -> UInt64? {
            register == .wzr || register == .xzr ? 0 : number(register).flatMap { constants[$0] }
        }
        for instruction in code {
            if isReturn(instruction) {
                guard let devices, let fullyResident else { return nil }
                return CompileOptions(devices: devices, fullyResident: fullyResident)
            }
            guard let operands = instruction.detail?.operands, operands.count == 2, operands[0].type == .register else { return nil }
            switch instruction.mnemonic {
            case "mov":
                guard operands[1].type == .immediate, operands[1].imm >= 0, let register = number(operands[0].reg), register != 8 else { return nil }
                constants[register] = UInt64(operands[1].imm)
            case "str":
                guard operands[1].type == .memory, operands[1].mem.base == .x(8), operands[1].mem.disp == 0,
                      devices == nil, let stored = value(operands[0].reg)
                else { return nil }
                devices = stored
            case "strb":
                guard operands[1].type == .memory, operands[1].mem.base == .x(8), operands[1].mem.disp == 8,
                      fullyResident == nil, let stored = value(operands[0].reg), stored <= 1
                else { return nil }
                fullyResident = stored == 1
            default:
                return nil
            }
        }
        return nil
    }

    // MARK: - Callers

    /// The `bl` and `b` instructions that reach each target.
    static func callers(
        of targets: Set<UInt64>, in code: Data, at address: UInt64, disassembler: ARM64Disassembler,
    ) -> [UInt64: [UInt64]] {
        var result: [UInt64: [UInt64]] = [:]
        let code = Data(code)
        for offset in stride(from: 0, to: code.count - code.count % 4, by: 4) {
            // Only words of the B/BL class go to the decoder; the rest of a
            // whole framework's code is of no interest here.
            guard code[offset + 3] & 0x7C == 0x14,
                  let instruction = disassembler.disassembleOne(in: code, at: offset, address: address + UInt64(offset)),
                  let target = callTarget(instruction), targets.contains(target)
            else { continue }
            result[target, default: []].append(instruction.address)
        }
        return result
    }

    /// Refuses a function nothing in the framework reaches: changing it would be
    /// reported as live and have no effect.
    static func requireCallers(_ calls: [UInt64: [UInt64]], of functions: [(name: String, address: UInt64)]) throws {
        for function in functions where calls[function.address, default: []].isEmpty {
            throw PatcherError.patchSiteNotFound("nothing in TextRecognition calls \(function.name); changing it would have no effect")
        }
    }

    static func function(containing address: UInt64, starts: [UInt64], textEnd: UInt64) throws -> Range<UInt64> {
        guard let start = starts.last(where: { $0 <= address }),
              case let end = starts.first(where: { $0 > address }) ?? textEnd, end > address, end - start <= maximumTextSize
        else { throw PatcherError.patchSiteNotFound("0x\(hex(address)) is in no TextRecognition function") }
        return start ..< end
    }

    /// The Espresso engine number the existence predicate asks a context for.
    static func neuralEngineNumber(
        in block: [ARM64Instruction], createContext: UInt64, readStub: (UInt64) throws -> [ARM64Instruction],
    ) throws -> Int64 {
        var engines: Set<Int64> = []
        for (index, call) in block.enumerated() {
            guard let target = DyldSharedCacheMetalVertexFormatPatcher.branchTarget(call, mnemonic: "bl"),
                  reaches(target, createContext, readStub: readStub),
                  let argument = block[..<index].last(where: { constantMove($0, into: 0) != nil }),
                  let engine = constantMove(argument, into: 0)
            else { continue }
            engines.insert(engine)
        }
        guard engines.count == 1, let engine = engines.first else {
            throw PatcherError.patchSiteNotFound("\(blockSymbol(of: existenceSymbol)): expected one Espresso engine, found \(engines.count)")
        }
        return engine
    }

    /// A caller that also names the engine chooses hardware by the predicate's
    /// answer; its call goes to the existence predicate. More than one such call
    /// in a function cannot be told apart and is refused.
    static func engineChoiceEdits(
        calls: [UInt64], starts: [UInt64], textEnd: UInt64, engine: Int64, existence: UInt64,
        read: (Range<UInt64>) throws -> [ARM64Instruction],
    ) throws -> [Edit] {
        var byFunction: [Range<UInt64>: [UInt64]] = [:]
        for call in calls {
            byFunction[try function(containing: call, starts: starts, textEnd: textEnd), default: []].append(call)
        }
        var edits: [Edit] = []
        for (function, sites) in byFunction {
            guard try read(function).contains(where: { constantMove($0) == engine }) else { continue }
            guard sites.count == 1, let site = sites.first,
                  let replacement = ARM64Encoder.encodeBL(from: Int(site), to: Int(existence))
            else {
                throw PatcherError.patchSiteNotFound("the function at 0x\(hex(function.lowerBound)) asks for it \(sites.count) times and names the Neural Engine")
            }
            edits.append(Edit(address: site, replacement: replacement, alreadyPatched: false))
        }
        return edits
    }

    /// The constant a `mov` puts into a register, or into register `into`.
    static func constantMove(_ instruction: ARM64Instruction, into register: Int? = nil) -> Int64? {
        guard instruction.mnemonic == "mov", let operands = instruction.detail?.operands, operands.count == 2,
              operands[0].type == .register, operands[1].type == .immediate
        else { return nil }
        if let register, operands[0].reg != .w(register), operands[0].reg != .x(register) { return nil }
        return operands[1].imm
    }

    private static func hex(_ value: UInt64) -> String { String(value, radix: 16) }
}
