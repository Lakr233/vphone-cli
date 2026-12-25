// CustomFirmwareJetsamDiscovery.swift — Locate the jetsam guard in launchd.

import Foundation
import VPhonePatchKit

extension CustomFirmwareJetsamPatcher {
    /// `ARM64Disassembler` is stateless across calls and `Sendable`.
    private static let disassembler = ARM64Disassembler()

    // MARK: - Image

    /// The parts of the Mach-O this patch reads: `__TEXT,__text`, the function
    /// boundaries, and every file-backed section, so a string hit can be turned
    /// into a VA.
    struct Image {
        let data: Data
        let textOffset: Int
        let textSize: Int
        let textVMA: UInt64
        /// File offsets of the functions in `__text`, ascending, from
        /// `LC_FUNCTION_STARTS`. A prologue is no substitute: arm64 has no
        /// `pacibsp` to look for, and arm64e.x1 signs with another instruction.
        let functionStarts: [Int]
        /// File-backed sections, in file order. Zero-fill sections (`__bss`,
        /// `__common`) are dropped: their `fileOffset` is 0, so leaving them in
        /// lets one claim the range `[0, size)` and mislocate a hit in the
        /// Mach-O header.
        let sections: [MachOSectionInfo]

        init(data rawData: Data) throws {
            // Zero-base so the integer subscripts used throughout are valid.
            let data = rawData.startIndex == 0 ? rawData : Data(rawData)
            guard data.count > 32, data.loadLE(UInt32.self, at: 0) == 0xFEED_FACF else {
                throw PatcherError.invalidFormat("launchd jetsam: not a 64-bit Mach-O")
            }
            let parsed = MachOParser.parseSections(from: data)
            guard let text = parsed["__TEXT,__text"] else {
                throw PatcherError.invalidFormat("launchd jetsam: __TEXT,__text not found")
            }
            guard text.size <= UInt64(data.count),
                  Int(text.fileOffset) + Int(text.size) <= data.count
            else {
                throw PatcherError.invalidFormat("launchd jetsam: __TEXT,__text runs past the file")
            }
            let textOffset = Int(text.fileOffset)
            let textSize = Int(text.size)
            self.data = data
            self.textOffset = textOffset
            self.textSize = textSize
            textVMA = text.address
            functionStarts = MachOParser.functionStarts(from: data).compactMap { address in
                guard address >= text.address, address - text.address < text.size, address & 3 == 0 else { return nil }
                return textOffset + Int(address - text.address)
            }
            sections = parsed.values
                .filter { $0.fileOffset != 0 && $0.size != 0 }
                .sorted { $0.fileOffset < $1.fileOffset }
        }

        var textEnd: Int {
            textOffset + textSize
        }

        func isInText(_ offset: Int) -> Bool {
            offset >= textOffset && offset < textEnd
        }

        /// VA of a `__TEXT,__text` file offset. `__text` is one contiguous
        /// mapping, so the two differ by a constant.
        func virtualAddress(ofTextOffset offset: Int) -> UInt64 {
            textVMA &+ UInt64(offset - textOffset)
        }

        /// The file-backed section containing `offset`, if any.
        func section(containing offset: Int) -> MachOSectionInfo? {
            sections.first {
                offset >= Int($0.fileOffset) && offset - Int($0.fileOffset) < Int(clamping: $0.size)
            }
        }

        /// The function containing `offset`, from its first instruction to the
        /// next function's.
        func function(containing offset: Int) -> Range<Int>? {
            guard isInText(offset), let start = functionStarts.last(where: { $0 <= offset }) else { return nil }
            return start ..< (functionStarts.first { $0 > offset } ?? textEnd)
        }
    }

    // MARK: - Reveal

    /// The guard, and what the log prints about how it was found.
    struct Site: Equatable {
        let stringVMA: UInt64
        let xrefOffset: Int
        let functionOffset: Int
        /// First instruction of the block that reports the category and ends
        /// launchd.
        let failureOffset: Int
        /// The conditional branch into that block or, once patched, the same
        /// branch into the return block.
        let gateOffset: Int
        let returnBlockOffset: Int
        /// True when nothing in the function reaches the failure block any more.
        let isAlreadyPatched: Bool
    }

    /// Find the one branch that leads to the failure message, and the block the
    /// same function returns through for an entry it passes over.
    ///
    /// Every step has one answer or throws; none falls back to a looser one.
    static func locate(in image: Image) throws -> Site {
        let stringVMA = try failureMessageAddress(in: image)

        let references = findADRPADDReferences(to: stringVMA, in: image)
        guard references.count == 1, let xref = references.first else {
            throw missing("\(references.count) references to \"\(failureMessage)\" in __text, expected one")
        }
        guard let bounds = image.function(containing: xref) else {
            throw missing(String(format: "LC_FUNCTION_STARTS names no function around 0x%X", xref))
        }
        let flow = Flow(bounds: bounds, image: image)

        // The basic block that loads the message starts at the last place before
        // it that something branches to, or that follows the end of a block.
        guard let failure = flow.blockStart(containing: xref), failure > bounds.lowerBound,
              flow.endsFlow(at: failure - 4)
        else {
            throw missing(String(format: "the block reporting the category at 0x%X can be entered without a branch", xref))
        }

        let passes = flow.branches.filter {
            $0.isConditional && $0.offset < failure && isTrueReturnBlock($0.target, in: image)
        }
        let returns = Set(passes.map(\.target))
        guard returns.count == 1, let returnBlock = returns.first else {
            throw missing("\(returns.count) blocks return true ahead of the category check, expected one")
        }

        let entries = flow.branches.filter { $0.target == failure }
        if entries.isEmpty {
            // A compiler leaves no block without a way in; a retargeted guard
            // does. A computed jump could be another way in, so it proves nothing.
            guard !flow.hasComputedJump, let gate = passes.last else {
                throw missing(String(format: "no branch reaches the block reporting the category at 0x%X", xref))
            }
            return Site(
                stringVMA: stringVMA, xrefOffset: xref, functionOffset: bounds.lowerBound, failureOffset: failure,
                gateOffset: gate.offset, returnBlockOffset: returnBlock, isAlreadyPatched: true
            )
        }
        guard entries.count == 1, let gate = entries.first, gate.isConditional else {
            throw missing(String(
                format: "expected one conditional branch into the block reporting the category at 0x%X, found %@",
                xref, entries.count == 1 ? "an unconditional one" : "\(entries.count) branches"
            ))
        }
        return Site(
            stringVMA: stringVMA, xrefOffset: xref, functionOffset: bounds.lowerBound, failureOffset: failure,
            gateOffset: gate.offset, returnBlockOffset: returnBlock, isAlreadyPatched: false
        )
    }

    private static func missing(_ reason: String) -> PatcherError {
        .patchSiteNotFound("launchd jetsam: \(reason)")
    }

    /// Address of the failure message, which has to be a whole C string and the
    /// only one of its kind.
    static func failureMessageAddress(in image: Image) throws -> UInt64 {
        let message = Data(failureMessage.utf8) + [0]
        var addresses: [UInt64] = []
        var from = image.data.startIndex
        while let hit = image.data.range(of: message, in: from ..< image.data.endIndex) {
            from = hit.lowerBound + 1
            guard let section = image.section(containing: hit.lowerBound) else { continue }
            let start = Int(section.fileOffset)
            guard hit.lowerBound == start || image.data[hit.lowerBound - 1] == 0 else { continue }
            addresses.append(section.address &+ UInt64(hit.lowerBound - start))
        }
        guard addresses.count == 1, let address = addresses.first else {
            throw missing("\(addresses.count) strings read \"\(failureMessage)\", expected one")
        }
        return address
    }

    /// File offsets of the ADRP in every `ADRP Rd, page` / `ADD Rd, Rd, #off`
    /// pair in `__TEXT,__text` that computes `targetVMA`.
    ///
    /// The pair need not be adjacent — the compiler interleaves other setup
    /// between them — so the most recent ADRP per destination register is kept
    /// and matched against a later ADD that reads it, within eight instructions.
    ///
    /// Decoded from the instruction words rather than through Capstone: this is
    /// the one scan that covers all of `__text` (93k instructions in launchd),
    /// and the two opcode predicates below are exact. `ARM64Inst` documents the
    /// same split — raw predicates for the hot loops, Capstone once a specific
    /// instruction is in hand, which is what every semantic test in this file
    /// uses.
    static func findADRPADDReferences(to targetVMA: UInt64, in image: Image) -> [Int] {
        let targetPage = targetVMA & ~0xFFF
        let targetPageOffset = UInt32(targetVMA & 0xFFF)

        // Rd -> (instruction index, page the ADRP produced)
        var pending: [UInt32: (index: Int, page: UInt64)] = [:]
        var references: [Int] = []

        var offset = image.textOffset
        var index = 0
        while offset + 4 <= image.textEnd {
            let word = image.data.loadLE(UInt32.self, at: offset)

            if ARM64Inst.isADRP(word) {
                pending[ARM64Inst.rd(word)] = (index, adrpPage(word, at: image.virtualAddress(ofTextOffset: offset)))
            } else if isAddImm64(word) {
                let rn = ARM64Inst.rn(word)
                if let adrp = pending[rn],
                   adrp.page == targetPage,
                   ARM64Inst.addSubImm12(word) == targetPageOffset,
                   index - adrp.index <= 8
                {
                    references.append(image.textOffset + (adrp.index * 4))
                }
            }

            offset += 4
            index += 1
        }
        return references
    }

    /// Page address an ADRP at `pc` produces.
    static func adrpPage(_ word: UInt32, at pc: UInt64) -> UInt64 {
        let immhi = (word >> 5) & 0x7FFFF
        let immlo = (word >> 29) & 0x3
        let imm21 = (immhi << 2) | immlo
        // Sign-extend the 21-bit immediate, then scale by the 4 KiB page.
        let signed = Int64(Int32(bitPattern: imm21 << 11) >> 11)
        return (pc & ~0xFFF) &+ UInt64(bitPattern: signed << 12)
    }

    /// `ADD Xd, Xn, #imm12` with `LSL #0` — `[31:22] = 1001000100`.
    ///
    /// Requiring `sh == 0` is what keeps `add xd, xn, #imm, lsl #12` out; a
    /// shifted-register `add` has a different `[28:24]` and never reaches here.
    static func isAddImm64(_ word: UInt32) -> Bool {
        (word & 0xFFC0_0000) == 0x9100_0000
    }

    // MARK: - Control flow

    /// The direct branches of one function, and where its blocks begin and end.
    struct Flow {
        struct Branch: Equatable {
            let offset: Int
            let target: Int
            let isConditional: Bool
        }

        let bounds: Range<Int>
        /// Ascending by offset. Calls are not branches.
        private(set) var branches: [Branch] = []
        /// Offsets after which control does not continue: returns, unconditional
        /// jumps and traps.
        private(set) var ends: Set<Int> = []
        /// A jump through a register, whose destinations are not known here.
        private(set) var hasComputedJump = false

        init(bounds: Range<Int>, image: Image) {
            self.bounds = bounds
            for offset in stride(from: bounds.lowerBound, to: bounds.upperBound - 3, by: 4) {
                guard let insn = CustomFirmwareJetsamPatcher.disassembler.disassembleOne(in: image.data, at: offset)
                else { continue }
                if CustomFirmwareJetsamPatcher.isReturn(insn) || insn.mnemonic == "brk" {
                    ends.insert(offset)
                } else if CustomFirmwareJetsamPatcher.conditionalBranchMnemonics.contains(insn.mnemonic) {
                    if let target = CustomFirmwareJetsamPatcher.branchTarget(insn) {
                        branches.append(Branch(offset: offset, target: target, isConditional: true))
                    }
                } else if insn.isJump, !insn.isCall {
                    ends.insert(offset)
                    if insn.mnemonic == "b", let target = CustomFirmwareJetsamPatcher.branchTarget(insn) {
                        branches.append(Branch(offset: offset, target: target, isConditional: false))
                    } else {
                        hasComputedJump = true
                    }
                }
            }
        }

        func endsFlow(at offset: Int) -> Bool {
            ends.contains(offset)
        }

        /// First instruction of the basic block containing `offset`.
        func blockStart(containing offset: Int) -> Int? {
            guard bounds.contains(offset) else { return nil }
            let targets = branches.lazy.map(\.target).filter { bounds.contains($0) && $0 <= offset }.max()
            let afterEnds = ends.lazy.map { $0 + 4 }.filter { $0 <= offset }.max()
            return max(bounds.lowerBound, targets ?? bounds.lowerBound, afterEnds ?? bounds.lowerBound)
        }
    }

    /// Branch destination as a file offset, from Capstone's typed operands.
    ///
    /// Every branch form here carries its destination as its last immediate:
    /// `b`/`b.<cond>` have only one operand, `cbz`/`cbnz` a register then the
    /// target, `tbz`/`tbnz` a register, a bit number, then the target. Reading
    /// the last immediate covers all three without parsing operand text. The
    /// instruction was decoded at its own file offset, so the immediate is a
    /// file offset too.
    static func branchTarget(_ insn: ARM64Instruction) -> Int? {
        guard let detail = insn.detail else { return nil }
        for operand in detail.operands.reversed() where operand.type == .immediate {
            return Int(operand.imm)
        }
        return nil
    }

    /// True when the instruction returns from the function — `ret`, `retaa`,
    /// `retab`, `retabsppc`, by the decoder's own classification rather than a
    /// mnemonic prefix.
    static func isReturn(_ insn: ARM64Instruction) -> Bool {
        insn.isReturn
    }

    /// True when control leaves the block here without falling through: an
    /// unconditional jump (`b`, `br`, `braa`, …) or a call (`bl`, `blr`,
    /// `blraa`, …).
    ///
    /// A conditional branch is deliberately not one of these. It falls through,
    /// so the return can still be the instruction after it, which is what makes
    /// a compare-and-return epilogue a return block.
    ///
    /// Classification again, not prefixes: `hasPrefix("br")` also swallows
    /// `brk`, which is a breakpoint and ends nothing, and `hasPrefix("bl")`
    /// would only reach the authenticated calls by accident.
    static func leavesBlock(_ insn: ARM64Instruction) -> Bool {
        if insn.isCall {
            return true
        }
        return insn.isJump
            && !conditionalBranchMnemonics.contains(insn.mnemonic)
    }

    /// True when the block at `offset` does nothing but return true.
    ///
    /// The function is a dictionary applier: true asks for the next entry. The
    /// first instruction to write the result has to set it to 1, and control
    /// must reach the return without leaving the block first.
    static func isTrueReturnBlock(_ offset: Int, in image: Image) -> Bool {
        guard image.isInText(offset) else { return false }
        var returnsTrue = false
        for step in 0 ..< returnBlockProbeInstructions {
            let probe = offset + step * 4
            guard probe + 4 <= image.textEnd,
                  let insn = disassembler.disassembleOne(in: image.data, at: probe)
            else { return false }
            if isReturn(insn) {
                return returnsTrue
            }
            if leavesBlock(insn) || conditionalBranchMnemonics.contains(insn.mnemonic) {
                return false
            }
            guard let operands = insn.detail?.operands, let first = operands.first,
                  first.type == .register, first.reg == .w(0) || first.reg == .x(0)
            else { continue }
            guard insn.mnemonic == "mov", operands.count == 2,
                  operands[1].type == .immediate, operands[1].imm == 1
            else { return false }
            returnsTrue = true
        }
        return false
    }

    // MARK: - Replacement

    /// The same conditional branch with another destination, from the encoders,
    /// and read back to prove only the destination differs.
    static func retarget(_ data: Data, at offset: Int, to target: Int) -> Data? {
        guard let insn = disassembler.disassembleOne(in: data, at: offset), let detail = insn.detail else { return nil }
        let operands = detail.operands
        // The operand's register number, and whether it is the 64-bit name.
        func register() -> (number: UInt32, width64: Bool)? {
            guard let reg = operands.first, reg.type == .register else { return nil }
            for number in 0 ..< 31 {
                if reg.reg == .w(number) {
                    return (UInt32(number), false)
                }
                if reg.reg == .x(number) {
                    return (UInt32(number), true)
                }
            }
            return nil
        }

        let bytes: Data?
        switch insn.mnemonic {
        case "tbz", "tbnz":
            guard operands.count == 3, operands[1].type == .immediate, let register = register(),
                  let bit = UInt32(exactly: operands[1].imm)
            else { return nil }
            bytes = ARM64Encoder.encodeTestBitBranch(
                nonzero: insn.mnemonic == "tbnz", register: register.number, bit: bit, from: offset, to: target
            )
        case "cbz", "cbnz":
            guard operands.count == 2, let register = register() else { return nil }
            bytes = ARM64Encoder.encodeCompareBranch(
                nonzero: insn.mnemonic == "cbnz", register: register.number, from: offset, to: target,
                width64: register.width64
            )
        default:
            guard conditionalBranchMnemonics.contains(insn.mnemonic), let condition = detail.conditionCode
            else { return nil }
            bytes = ARM64Encoder.encodeBCond(from: offset, to: target, condition: condition)
        }

        guard let bytes, let written = disassembler.disassembleOne(bytes, at: UInt64(offset)),
              written.mnemonic == insn.mnemonic, branchTarget(written) == target,
              let writtenOperands = written.detail?.operands, writtenOperands.count == operands.count,
              written.detail?.conditionCode == detail.conditionCode,
              zip(writtenOperands, operands).dropLast().allSatisfy({
                  $0.type == $1.type && $0.reg == $1.reg && $0.imm == $1.imm
              })
        else { return nil }
        return bytes
    }

    // MARK: - Logging

    /// `mnemonic operands` for a single instruction, for the record's
    /// before/after fields. Text only — nothing matches on it.
    static func describe(_ bytes: Data, at offset: Int) -> String {
        guard let insn = disassembler.disassembleOne(bytes, at: UInt64(offset)) else { return bytes.hex }
        return insn.operandString.isEmpty ? insn.mnemonic : "\(insn.mnemonic) \(insn.operandString)"
    }
}
