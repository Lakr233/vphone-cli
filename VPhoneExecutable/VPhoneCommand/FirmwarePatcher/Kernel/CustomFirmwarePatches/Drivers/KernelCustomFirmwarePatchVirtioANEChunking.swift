// KernelCustomFirmwarePatchVirtioANEChunking.swift — CFW kernel patch: update
// the 26.4 donor AppleVirtIONeuralEngineDevice selector-22 chunking ABI for
// iOS 27's widened VirtANEChunkingInStruct.
//
// Background: Both cloudOS 26.4 and the 27.2_24B119 mixed kernelcache carry
// the 26.4 vphone600 donor AppleVirtIONeuralEngineDevice.kext (cloudOS 27.2
// ships no VirtIO ANE kext). In 26.4, selector 22 (0x16, sChunking) expects a
// 0x1c8-byte VirtANEChunkingInStruct where:
//   +0x00..+0x20  scalar fields (chunkSequence, ioSIDGenericData, ...)
//   +0x21         char genericFileName[0x100]
//   +0x121        char csIdentity[0x80]
//   +0x1a1        char overWriteFileName[0x20]
//
// In iOS 27, AppleNeuralEngine.framework (_ANEVirtualClient) doubled
// genericFileName to char[0x200] and widened overWriteFileName to 0x25 bytes
// (padded to 0x2c8 bytes), shifting csIdentity (+0x121 -> +0x221) and
// overWriteFileName (+0x1a1 -> +0x2a1) while keeping +0x00..+0x21 unchanged.
// Without this patch, IOUserClient::externalMethod rejects every >200 MB
// chunked ANE model transfer with 0xe00002c2 (kIOReturnBadArgument).
//
// Reveal (zero hardcoded offsets, pure Capstone semantic operands + ARM64Encoder):
//  1. __DATA_CONST: unique 24-byte IOExternalMethodDispatch entry with code
//     pointer in codeRanges, scalarIn=0, structIn=0x1c8, scalarOut=0, structOut=1.
//  2. __TEXT_EXEC: unique "chunkSequence" C-string ADRP+ADD reference -> bound
//     enclosing function between PAC prologues -> find the unique base X register
//     with add #0x121 (csIdentity), add #0x21 (genericFileName confirmation),
//     ldrb [#0x1a1] (overWriteFileName empty check) and add #0x1a1 (overWriteFileName).
//  3. Emit all four sites atomically (dispatch size -> 0x2c8, #0x121 -> #0x221,
//     #0x1a1 -> #0x2a1), or emit nothing if any site fails validation.

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    private static let legacyChunkingStructSize: UInt32 = 0x1C8
    private static let ios27ChunkingStructSize: UInt32 = 0x2C8

    private static let genericFileNameOffset: Int64 = 0x21
    private static let legacyCSIdentityOffset: Int64 = 0x121
    private static let ios27CSIdentityOffset: UInt32 = 0x221
    private static let legacyOverwriteNameOffset: Int64 = 0x1A1
    private static let ios27OverwriteNameOffset: UInt32 = 0x2A1

    private static let chunkingPrologues: Set<String> = ["pacibsp", "pacibsppc", "pacnbibsppc"]

    // MARK: - Semantic Decode Helpers

    private static func xRegisterIndex(_ reg: ARM64Register) -> UInt32? {
        (0 ... 30).first { ARM64Register.x($0) == reg }.map(UInt32.init)
    }

    private static func wRegisterIndex(_ reg: ARM64Register) -> UInt32? {
        if reg == .wzr { return 31 }
        return (0 ... 30).first { ARM64Register.w($0) == reg }.map(UInt32.init)
    }

    /// Match `add xRd, xRn, #imm` (unshifted 64-bit general-register immediate add).
    private static func decodeAddXImmediate(_ insn: ARM64Instruction) -> (rd: UInt32, rn: UInt32, imm: Int64)? {
        guard insn.mnemonic == "add",
              let detail = insn.detail,
              !detail.updatesFlags,
              detail.operands.count == 3,
              detail.operands[0].type == .register,
              detail.operands[1].type == .register,
              detail.operands[2].type == .immediate,
              detail.operands[2].shift.type == .none || detail.operands[2].shift.amount == 0,
              let rd = xRegisterIndex(detail.operands[0].reg),
              let rn = xRegisterIndex(detail.operands[1].reg)
        else { return nil }
        return (rd, rn, detail.operands[2].imm)
    }

    /// Match `ldrb wRt, [xRn, #disp]` (unsigned immediate offset byte load).
    private static func decodeLdrbUnsignedOffset(_ insn: ARM64Instruction) -> (rt: UInt32, rn: UInt32, disp: Int64)? {
        guard insn.mnemonic == "ldrb",
              let detail = insn.detail,
              !detail.writeback,
              !detail.postIndex,
              detail.operands.count == 2,
              detail.operands[0].type == .register,
              detail.operands[1].type == .memory,
              detail.operands[1].mem.index == .invalid,
              let rt = wRegisterIndex(detail.operands[0].reg),
              let rn = xRegisterIndex(detail.operands[1].mem.base)
        else { return nil }
        return (rt, rn, Int64(detail.operands[1].mem.disp))
    }

    private func decodeChunkingDispatchTarget(_ raw: UInt64) -> Int? {
        if (raw >> 48) == 0xFFFF, let off = vaToFileOffset(raw), jbIsInCodeRange(off) {
            return off
        }
        // ARM64E_KERNEL auth rebase: bit 63 == 1, bit 62 == 0, low 32 bits = offset from baseVA.
        if (raw & (UInt64(1) << 63)) != 0, (raw & (UInt64(1) << 62)) == 0 {
            if baseVA != 0, let off = vaToFileOffset(baseVA &+ (raw & 0xFFFF_FFFF)), jbIsInCodeRange(off) {
                return off
            }
            let off = decodeChainedPtr(raw)
            if off >= 0, jbIsInCodeRange(off) {
                return off
            }
        }
        return nil
    }

    private func chunkingFunctionRange(containing offset: Int) -> (start: Int, end: Int)? {
        guard let range = codeRanges.first(where: { offset >= $0.start && offset < $0.end }) else {
            return nil
        }
        let minStart = max(range.start, offset - 0x1000)
        var fnStart = offset
        while fnStart > minStart {
            if let insn = disasAt(fnStart), Self.chunkingPrologues.contains(insn.mnemonic) {
                break
            }
            fnStart -= 4
        }

        let maxEnd = min(range.end, offset + 0x1000)
        var fnEnd = offset + 4
        while fnEnd < maxEnd {
            if let insn = disasAt(fnEnd), Self.chunkingPrologues.contains(insn.mnemonic) {
                if fnEnd >= fnStart + 4, let prev = disasAt(fnEnd - 4), prev.mnemonic == "bti" {
                    fnEnd -= 4
                }
                break
            }
            fnEnd += 4
        }
        return (fnStart, fnEnd)
    }

    // MARK: - Patch

    @discardableResult
    public func patchVirtIOANEChunkingIOS27() -> Bool {
        let identifier = FirmwareKernelCustomFirmwarePatchSet.virtioANEChunking
        guard gate.isEnabled(identifier) else { return false }

        log("\n[CFW]AppleVirtIONeuralEngineDevice selector-22 chunking ABI 0x1c8 -> 0x2c8 (iOS 27)")

        guard let dataConst = segments.first(where: { $0.name == "__DATA_CONST" }),
              dataConst.fileSize >= 24
        else {
            log("  [-] no __DATA_CONST segment")
            return false
        }

        // 1. Locate the unique sChunking IOExternalMethodDispatch entry in __DATA_CONST.
        let dcStart = Int(dataConst.fileOffset)
        let dcEnd = dcStart + Int(dataConst.fileSize)
        var dispatchHits: [Int] = []
        var off = dcStart
        while off + 24 <= dcEnd {
            if buffer.readU32(at: off + 8) == 0,
               buffer.readU32(at: off + 12) == Self.legacyChunkingStructSize,
               buffer.readU32(at: off + 16) == 0,
               buffer.readU32(at: off + 20) == 1,
               decodeChunkingDispatchTarget(buffer.readU64(at: off)) != nil
            {
                dispatchHits.append(off)
            }
            off += 8
        }

        guard dispatchHits.count == 1 else {
            log("  [-] VirtIO ANE sChunking dispatch entry not unique (found \(dispatchHits.count))")
            return false
        }
        let dispatchSizeOff = dispatchHits[0] + 12

        // 2. Locate the chunking dictionary builder via its unique "chunkSequence" string xref.
        if adrpIndex.isEmpty {
            buildADRPIndex()
        }
        let chunkSeqStrings = findExactCStringOffsets("chunkSequence")
        guard chunkSeqStrings.count == 1 else {
            log("  [-] \"chunkSequence\" string not unique (found \(chunkSeqStrings.count))")
            return false
        }
        let refs = findStringRefs(chunkSeqStrings[0]).filter { jbIsInCodeRange($0.adrpOff) }
        guard !refs.isEmpty else {
            log("  [-] no code references to \"chunkSequence\"")
            return false
        }

        struct FieldPatchCluster {
            let csIdentityOff: Int
            let csIdentityBytes: Data
            let overwriteCheckOff: Int
            let overwriteCheckBytes: Data
            let overwriteNameOff: Int
            let overwriteNameBytes: Data
        }

        var seenFunctions: Set<Int> = []
        var clusters: [FieldPatchCluster] = []

        for ref in refs {
            guard let (fnStart, fnEnd) = chunkingFunctionRange(containing: ref.adrpOff),
                  seenFunctions.insert(fnStart).inserted
            else { continue }

            var csIdentityByBase: [UInt32: [(off: Int, rd: UInt32)]] = [:]
            var genericNameByBase: [UInt32: [Int]] = [:]
            var overwriteCheckByBase: [UInt32: [(off: Int, rt: UInt32)]] = [:]
            var overwriteNameByBase: [UInt32: [(off: Int, rd: UInt32)]] = [:]

            var cur = fnStart
            while cur + 4 <= fnEnd {
                if let insn = disasAt(cur) {
                    if let add = Self.decodeAddXImmediate(insn) {
                        switch add.imm {
                        case Self.legacyCSIdentityOffset:
                            csIdentityByBase[add.rn, default: []].append((cur, add.rd))
                        case Self.genericFileNameOffset:
                            genericNameByBase[add.rn, default: []].append(cur)
                        case Self.legacyOverwriteNameOffset:
                            overwriteNameByBase[add.rn, default: []].append((cur, add.rd))
                        default:
                            break
                        }
                    } else if let ldrb = Self.decodeLdrbUnsignedOffset(insn),
                              ldrb.disp == Self.legacyOverwriteNameOffset
                    {
                        overwriteCheckByBase[ldrb.rn, default: []].append((cur, ldrb.rt))
                    }
                }
                cur += 4
            }

            for (rn, csHits) in csIdentityByBase {
                guard csHits.count == 1,
                      let genHits = genericNameByBase[rn], !genHits.isEmpty,
                      let checkHits = overwriteCheckByBase[rn], checkHits.count == 1,
                      let nameHits = overwriteNameByBase[rn], nameHits.count == 1
                else { continue }

                guard let csBytes = ARM64Encoder.encodeAddImm12(
                    rd: csHits[0].rd,
                    rn: rn,
                    imm12: Self.ios27CSIdentityOffset,
                ),
                    let checkBytes = ARM64Encoder.encodeLdrBUnsignedOffset(
                        rt: checkHits[0].rt,
                        rn: rn,
                        offset: Self.ios27OverwriteNameOffset,
                    ),
                    let nameBytes = ARM64Encoder.encodeAddImm12(
                        rd: nameHits[0].rd,
                        rn: rn,
                        imm12: Self.ios27OverwriteNameOffset,
                    )
                else {
                    log("  [-] failed to encode VirtANEChunkingInStruct shifted field instructions")
                    return false
                }

                clusters.append(FieldPatchCluster(
                    csIdentityOff: csHits[0].off,
                    csIdentityBytes: csBytes,
                    overwriteCheckOff: checkHits[0].off,
                    overwriteCheckBytes: checkBytes,
                    overwriteNameOff: nameHits[0].off,
                    overwriteNameBytes: nameBytes,
                ))
            }
        }

        guard clusters.count == 1 else {
            log("  [-] VirtANEChunkingInStruct field offset cluster not unique (found \(clusters.count))")
            return false
        }
        let cluster = clusters[0]

        // 3. Emit all four sites atomically.
        emit(
            dispatchSizeOff,
            ARM64.encodeU32(Self.ios27ChunkingStructSize),
            patchID: "\(identifier).dispatch_size",
            virtualAddress: fileOffsetToVA(dispatchSizeOff),
            description: "sChunking checkStructureInputSize 0x1c8 -> 0x2c8 [iOS 27 VirtANEChunkingInStruct]",
        )
        emit(
            cluster.csIdentityOff,
            cluster.csIdentityBytes,
            patchID: "\(identifier).cs_identity",
            virtualAddress: fileOffsetToVA(cluster.csIdentityOff),
            description: "VirtANEChunkingInStruct csIdentity offset +0x121 -> +0x221 [iOS 27]",
        )
        emit(
            cluster.overwriteCheckOff,
            cluster.overwriteCheckBytes,
            patchID: "\(identifier).overwrite_check",
            virtualAddress: fileOffsetToVA(cluster.overwriteCheckOff),
            description: "VirtANEChunkingInStruct overWriteFileName[0] check +0x1a1 -> +0x2a1 [iOS 27]",
        )
        emit(
            cluster.overwriteNameOff,
            cluster.overwriteNameBytes,
            patchID: "\(identifier).overwrite_name",
            virtualAddress: fileOffsetToVA(cluster.overwriteNameOff),
            description: "VirtANEChunkingInStruct overWriteFileName offset +0x1a1 -> +0x2a1 [iOS 27]",
        )
        return true
    }
}
