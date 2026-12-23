// DyldSharedCacheIOMFBSwapEndConversion.swift — Submit iOS 27.3's swap in iOS 27.2's layout.
//
// iOS 27.3 grew the swap structure from 0x6e0 to 0x830 bytes. The new fields are
// spread over it, so the old ones moved by five different distances. No cloudOS
// has a kernel for the new layout, and a 27.2 kernel given the first 0x6e0 bytes
// of it, or a window that starts later, reads most fields from the wrong place.
//
// `_kern_SwapEnd` therefore builds the old structure on its stack, field range by
// field range, and submits that. The connection object is only read: it keeps
// the new layout for the setters. What has no place in the old structure is left
// out: the event waits, signals and enable mask of post-blend layers.
//
// The code needs 32 instructions. They go into `_kern_SwapEnd` itself, over the
// block that counts swaps for Core Analytics:
//
//     ldr w8, [x19, #counter] ; add w8, w8, #1 ; str w8, [x19, #counter]
//     cmp w8, #62 ; b.lo done
//     ...                          <- sends the report
//     str wzr, [x19, #counter]
//   done:
//
// Its first instruction becomes a branch to `done`, so nothing reaches the rest.
// The cost is that report, sent once every 62 swaps.

import Foundation
import VPhonePatchKit

enum DyldSharedCacheIOMFBSwapEndConversion {
    static let sourceSize: UInt32 = 0x830
    static let targetSize: UInt32 = 0x6E0

    /// Where the structure starts in the connection object.
    static let structureOffset: UInt32 = 0x18

    /// A run of fields that moved together. Offsets are in the connection
    /// object, as the framework's own setters write them.
    struct FieldRange: Equatable {
        /// Where iOS 27.3 keeps the run.
        let source: UInt32
        /// Where iOS 27.2 kept it, and the first offset after it.
        let target: Range<UInt32>
    }

    /// The whole 27.2 structure, in order and without gaps.
    ///
    /// Read from the setters of 27.2 (24B119) and 27.3 (24C69), and checked
    /// against the offsets the two releases' own kernels read in the handler.
    static let fields: [FieldRange] = [
        // Swap parameters, debug info, event wait and signal values.
        .init(source: 0x18, target: 0x18 ..< 0xB0),
        // Swap identifier, layer surfaces and rectangles, colours, event ports.
        .init(source: 0xF0, target: 0xB0 ..< 0x2E4),
        // Dirty region, subtitles, layer flags, brightness and EDR, colour
        // matrix, blit. Nothing writes the last 0xa0 bytes in either release.
        .init(source: 0x344, target: 0x2E4 ..< 0x620),
        // Secure layer and post-blend masks.
        .init(source: 0x720, target: 0x620 ..< 0x640),
        // Post-blend surfaces and rectangles.
        .init(source: 0x744, target: 0x640 ..< 0x6D0),
        // Swap flags, frame timestamps, low-power refresh metadata.
        .init(source: 0x820, target: 0x6D0 ..< 0x6F8),
    ]

    /// A field each moved run is recognised by: the setter that writes it, and
    /// its offset on iOS 27.3. A cache where any of them is elsewhere has a
    /// layout this conversion does not know.
    static let landmarks: [(symbol: String, offset: UInt32)] = [
        ("_kern_SwapBegin", 0xF0),
        ("_IOMobileFramebufferSwapDirtyRegion", 0x344),
        ("_kern_SwapSecureLayer", 0x720),
        ("_kern_SwapSetPostBlendLayer", 0x744),
        ("_kern_SwapSetLFCTimestamps", 0x829),
    ]
    static let landmarkSearchLength = 128

    struct Write: Equatable {
        let address: UInt64
        let bytes: Data
    }

    // MARK: - Recognising the layout

    /// Whether `instructions` address `offset` from some base register: a load,
    /// a store or an `add` with that displacement.
    static func addresses(_ offset: UInt32, in instructions: [ARM64Instruction]) -> Bool {
        instructions.contains { instruction in
            guard let operands = instruction.detail?.operands else { return false }
            if let memory = operands.first(where: { $0.type == .memory })?.mem {
                return memory.disp == Int32(offset) && memory.index == .invalid && memory.base != .sp
            }
            return instruction.mnemonic == "add" && operands.count == 3
                && operands[1].type == .register && operands[1].reg != .sp
                && operands[2].type == .immediate && operands[2].imm == Int64(offset)
                && operands[2].shift.amount == 0
        }
    }

    /// Where the function `instructions` begin with is over. The next one begins
    /// by signing its return address. So does this one, unless it returned
    /// before that; a null check may come first (`cbz x0, <fail> ; pacibsp`).
    static func functionEnd(in instructions: [ARM64Instruction]) -> Int {
        let signings = instructions.indices.filter { instructions[$0].mnemonic.hasPrefix("pacib") }
        guard let first = signings.first else { return instructions.endIndex }
        if instructions[..<first].contains(where: { $0.mnemonic.hasPrefix("ret") }) { return first }
        return signings.dropFirst().first ?? instructions.endIndex
    }

    /// Throws unless every landmark is where iOS 27.3 has it.
    static func requireKnownLayout(
        chunks: DyldSharedCacheChunkSet,
        resolver: DyldSharedCacheSymbolResolver,
        disassembler: ARM64Disassembler,
    ) throws {
        for landmark in landmarks {
            let address = try resolver.address(of: landmark.symbol, inImage: DyldSharedCacheIOMFBSwapEndPatcher.imagePath)
            let code = try chunks.readAtVMA(address, length: landmarkSearchLength * 4, allowShort: true)
            let instructions = disassembler.disassemble(code, at: address, count: landmarkSearchLength)
            guard addresses(landmark.offset, in: Array(instructions[..<functionEnd(in: instructions)])) else {
                throw PatcherError.patchSiteNotFound(
                    "\(landmark.symbol) does not use offset 0x\(String(landmark.offset, radix: 16)): this swap layout is not known",
                )
            }
        }
    }

    // MARK: - Finding room

    /// The swap counter's block: `skip` is its first instruction, `end` the
    /// first one after it.
    struct CounterBlock: Equatable {
        let skip: UInt64
        let end: UInt64
    }

    static func counterBlock(in instructions: [ARM64Instruction], after start: Int) throws -> CounterBlock {
        func operands(_ index: Int) -> [ARM64Operand] {
            instructions[index].detail?.operands ?? []
        }
        /// The connection offset `mnemonic` moves `register` from or to.
        func counter(_ index: Int, _ mnemonic: String, _ register: ARM64Register) -> Int32? {
            let found = operands(index)
            guard instructions[index].mnemonic == mnemonic, found.count == 2,
                  found[0].reg == register, found[1].type == .memory,
                  found[1].mem.base == .x(19), found[1].mem.index == .invalid
            else { return nil }
            return found[1].mem.disp
        }

        var blocks: [CounterBlock] = []
        for index in start ..< max(start, instructions.count - 5) {
            guard let offset = counter(index, "ldr", .w(8)), counter(index + 2, "str", .w(8)) == offset,
                  instructions[index + 1].mnemonic == "add", operands(index + 1).count == 3,
                  operands(index + 1)[0].reg == .w(8), operands(index + 1)[1].reg == .w(8),
                  operands(index + 1)[2].type == .immediate, operands(index + 1)[2].imm == 1,
                  instructions[index + 3].mnemonic == "cmp", operands(index + 3).first?.reg == .w(8),
                  ["b.lo", "b.cc"].contains(instructions[index + 4].mnemonic),
                  let end = branchTarget(instructions[index + 4]),
                  let endIndex = instructions.firstIndex(where: { $0.address == end }), endIndex > index + 5,
                  counter(endIndex - 1, "str", .wzr) == offset
            else { continue }
            blocks.append(.init(skip: instructions[index].address, end: end))
        }
        guard blocks.count == 1, let block = blocks.first else {
            throw PatcherError.patchSiteNotFound("_kern_SwapEnd swap counter: expected one, found \(blocks.count)")
        }
        // Reached only through its first instruction.
        let interior = block.skip + 4 ..< block.end
        for instruction in instructions where !(block.skip ..< block.end).contains(instruction.address) {
            if let target = branchTarget(instruction), interior.contains(target) {
                throw PatcherError.patchSiteNotFound(
                    "_kern_SwapEnd swap counter: a branch at 0x\(String(instruction.address, radix: 16)) enters it",
                )
            }
        }
        return block
    }

    private static func branchTarget(_ instruction: ARM64Instruction) -> UInt64? {
        let mnemonic = instruction.mnemonic
        guard mnemonic == "b" || mnemonic == "bl" || mnemonic.hasPrefix("b.")
            || mnemonic.hasPrefix("cb") || mnemonic.hasPrefix("tb"),
            let target = instruction.detail?.operands.last, target.type == .immediate
        else { return nil }
        return UInt64(bitPattern: target.imm)
    }

    // MARK: - The conversion

    /// The writes that make `_kern_SwapEnd` submit the old layout, in the order
    /// they are to be made: the new code first, the branches into it last.
    static func writes(
        in instructions: [ARM64Instruction],
        site: DyldSharedCacheIOMFBSwapEndPatcher.SizeSite,
    ) throws -> [Write] {
        let call = site.index + 3
        guard site.index >= 2, call + 2 < instructions.count else {
            throw PatcherError.patchSiteNotFound("_kern_SwapEnd call set-up")
        }
        let input = instructions[site.index - 2]
        guard DyldSharedCacheIOMFBSwapEndPatcher.inputOffset(of: input) == structureOffset else {
            throw PatcherError.patchSiteNotFound("_kern_SwapEnd input (add x2, x19, #0x18)")
        }
        // The call's result is saved right after it. That instruction gives way
        // to a branch and is moved, unchanged, behind the stack's release.
        let saved = instructions[call + 1]
        guard saved.mnemonic == "mov", let result = saved.detail?.operands, result.count == 2,
              result[0].type == .register, result[1].type == .register, result[1].reg == .x(0)
        else { throw PatcherError.patchSiteNotFound("_kern_SwapEnd result (mov x20, x0)") }

        let block = try counterBlock(in: instructions, after: call + 2)
        let start = block.skip + 4
        guard let code = code(
            at: start, continuingAt: instructions[site.index - 1].address,
            returningTo: instructions[call + 2].address, savingResult: Data(saved.bytes),
        ), let skip = ARM64Encoder.encodeB(from: Int(block.skip), to: Int(block.end)),
        let enter = ARM64Encoder.encodeB(from: Int(input.address), to: Int(start)),
        let leave = ARM64Encoder.encodeB(from: Int(saved.address), to: Int(start) + leaveIndex * 4),
        let size = ARM64Encoder.encodeMovzW(rd: 3, imm16: UInt16(targetSize))
        else { throw PatcherError.invalidFormat("could not encode the SwapEnd conversion") }
        guard start + UInt64(code.count) <= block.end else {
            throw PatcherError.patchSiteNotFound(
                "_kern_SwapEnd has room for \((block.end - start) / 4) instructions, the conversion needs \(code.count / 4)",
            )
        }
        return [
            Write(address: block.skip, bytes: skip + code),
            Write(address: saved.address, bytes: leave),
            // One write from the input pointer to the size. Its undo record is
            // then longer than the four bytes the earlier alignment recorded.
            Write(address: input.address, bytes: enter + Data(instructions[site.index - 1].bytes) + size),
        ]
    }

    /// Where the part after the call begins, in instructions.
    private static let leaveIndex = 4 + fields.count * 3

    /// x8 to x11 are free here: the call that follows may change them, and
    /// nothing before it uses them. The return address is already on the stack.
    private static func code(
        at start: UInt64,
        continuingAt setUp: UInt64,
        returningTo next: UInt64,
        savingResult: Data,
    ) -> Data? {
        let copyIndex = leaveIndex + 3
        var code = Data()
        func pc() -> Int { Int(start) + code.count }
        func append(_ bytes: Data?) -> Bool {
            guard let bytes else { return false }
            code += bytes
            return true
        }

        // Before the call: x8 walks the new structure, x9 the connection.
        guard append(ARM64Encoder.encodeSubImm12(rd: 31, rn: 31, imm12: targetSize)),
              append(ARM64Encoder.encodeAddImm12(rd: 8, rn: 31, imm12: 0))
        else { return nil }
        for field in fields {
            guard append(ARM64Encoder.encodeAddImm12(rd: 9, rn: 19, imm12: field.source)),
                  append(ARM64Encoder.encodeAddImm12(rd: 10, rn: 31, imm12: field.target.upperBound - structureOffset)),
                  append(ARM64Encoder.encodeBL(from: pc(), to: Int(start) + copyIndex * 4))
            else { return nil }
        }
        guard append(ARM64Encoder.encodeAddImm12(rd: 2, rn: 31, imm12: 0)),
              append(ARM64Encoder.encodeB(from: pc(), to: Int(setUp))),
              // After the call.
              append(ARM64Encoder.encodeAddImm12(rd: 31, rn: 31, imm12: targetSize)),
              append(savingResult),
              append(ARM64Encoder.encodeB(from: pc(), to: Int(next)))
        else { return nil }
        // Copy words from x9 to x8 until x8 reaches x10.
        let loop = pc()
        guard append(ARM64Encoder.encodeLdrWUnsignedOffset(rt: 11, rn: 9, offset: 0)),
              append(ARM64Encoder.encodeStrWUnsignedOffset(rt: 11, rn: 8, offset: 0)),
              append(ARM64Encoder.encodeAddImm12(rd: 9, rn: 9, imm12: 4)),
              append(ARM64Encoder.encodeAddImm12(rd: 8, rn: 8, imm12: 4)),
              append(ARM64Encoder.encodeCmpX(rn: 8, rm: 10)),
              append(ARM64Encoder.encodeBCond(from: pc(), to: loop, condition: .ne)),
              append(ARM64.ret)
        else { return nil }
        return code
    }
}
