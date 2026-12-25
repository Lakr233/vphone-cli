// DyldSharedCacheAFSCLZ4FallbackPatcher.swift — Route LZ4 decmpfs types 15 and
// 16 in AppleFSCompression to its built-in default type 8 (LZVN).
//
// Why
// ---
// iOS 27's AppleFSCompression adds two LZ4 transparent-compression types:
// decmpfs type 15 (inline in the `com.apple.decmpfs` extended attribute) and
// type 16 (64 KiB chunks in `com.apple.ResourceFork`). SplashBoard's
// `-[XBApplicationSnapshotManifestImpl _imageAccessQueue_saveData:forSnapshot:]`
// passes `kAFSCCompressionTypes = @16` with `kAFSCCompressionSystemRulesKey = @[]`
// directly to `CreateStreamCompressorQueueWithOptions` (both in SpringBoard and
// in `/usr/libexec/splashboardd`), bypassing `SystemCompressionRules.plist`.
//
// `AppleFSCompression` checks only `VOL_CAP_FMT_DECMPFS_COMPRESSION` on the
// target APFS volume; it never probes the kernel for per-type decompression
// handlers. On a 26.x or 18.x base kernel, `AppleFSCompressionTypeZlib.kext`
// registers only types 3, 4 and 7..14. Files written as type 15 or 16 commit to
// disk with `UF_COMPRESSED`, and every subsequent `open(2)` fails in XNU's
// `decmpfs_validate_compressed_file` with `EIO` (`fetch == NULL`), leaving app
// switcher cards and SplashBoard snapshots unreadable across every process.
//
// What is rewritten
// -----------------
// In `_CreateStreamCompressorQueueWithOptions`, caller-supplied
// `CompressionTypes` values first pass `get_compression_info(type, &scheme,
// &chunking)` (`1 <= type <= 16`; only `{3, 4, 7..16}` succeed). Odd
// single-chunk types (`{3, 7, 9, 11, 13, 15}`) are promoted by `+ 1` into
// `queue->type` (`{4, 8, 10, 12, 14, 16}`) and join the zero-check block, while
// even multi-chunk types branch to an out-of-line store block:
//
//   checkZero:
//     ldr   wR, [xQueue, #type]
//     cbnz  wR, done                   ; site 1 -> retargeted to site 2
//   fallbackType8:
//     mov   wD, #8
//     str   wD, [xQueue, #type]
//     add   x1, xQueue, #scheme
//     add   x2, xQueue, #chunking
//     mov   w0, #8
//     (mov  w3, #1)                    ; optional 4th argument in 27.2+
//     bl    get_compression_info
//   done:
//     ldr   wS, [xQueue, #scheme]
//     ...
//   evenStore:
//     str   wR, [xQueue, #type]
//     cbz   wR, fallbackType8          ; site 2 -> `tbnz wR, #4, fallbackType8`
//     b     done
//
// At site 2, `wR` is guaranteed by `get_compression_info` to be in
// `{4, 8, 10, 12, 14, 16}`, where bit 4 (`0x10`) is set if and only if
// `wR == 16` (from `@16` or promoted `@15`). Replacing the dead `cbz` at site 2
// with `tbnz wR, #4, fallbackType8` and retargeting site 1's `cbnz wR, done` to
// site 2 routes both types 15 and 16 into `AppleFSCompression`'s own default
// type 8 (LZVN resource fork, which automatically writes type 7 LZVN xattr when
// the file fits inline), while leaving `wR == 0` and `{3, 4, 7..14}` untouched.

import Foundation
import VPhonePatchKit

public struct DyldSharedCacheAFSCLZ4FallbackPatch: Sendable {
    public let checkZeroGateVMA: UInt64?
    public let multiChunkGateVMA: UInt64?
    public let wasAlreadyPatched: Bool
    public let sitesWritten: Int
    public let reattestation: DyldSharedCacheReattestation?
    public let outcome: FirmwareGuestPatchOutcome
}

public enum DyldSharedCacheAFSCLZ4FallbackPatcher {
    public static let imagePath = "/System/Library/PrivateFrameworks/AppleFSCompression.framework/AppleFSCompression"
    public static let queueSymbol = "_CreateStreamCompressorQueueWithOptions"

    /// Built-in default resource-fork compressor in `AppleFSCompression` (LZVN).
    static let defaultCompressionType: Int64 = 8
    /// Bit 4 (`0x10`) isolates type 16 among valid multi-chunk types `{4, 8, 10, 12, 14, 16}`.
    static let lz4MultiChunkTypeBit: UInt32 = 4
    /// Upper bound on `_CreateStreamCompressorQueueWithOptions` when the next symbol is far away.
    static let maximumFunctionBytes = 0x2000

    struct Site: Sendable, Equatable {
        let checkZeroGateAddress: UInt64
        let multiChunkGateAddress: UInt64
        let fallbackAddress: UInt64
        let checkZeroReplacement: Data
        let multiChunkReplacement: Data
        let alreadyPatched: Bool
    }

    // MARK: - Entry points

    @discardableResult
    public static func patch(
        chunksDirectory: URL,
        dryRun: Bool = false,
        captureUndo: Bool = false,
        onUndo: ((DyldSharedCacheUndoLog) -> Void)? = nil,
        log: ((String) -> Void)? = DyldSharedCacheCodeSignature.stderrLog,
    ) throws -> DyldSharedCacheAFSCLZ4FallbackPatch {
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
    ) throws -> DyldSharedCacheAFSCLZ4FallbackPatch {
        if let absent = try resolver.absenceFact(ofImage: imagePath) {
            return DyldSharedCacheAFSCLZ4FallbackPatch(
                checkZeroGateVMA: nil,
                multiChunkGateVMA: nil,
                wasAlreadyPatched: false,
                sitesWritten: 0,
                reattestation: nil,
                outcome: .notNeeded(absent),
            )
        }

        let symbols = try resolver.symbols(inImage: imagePath)
        guard let function = symbols[queueSymbol]?.address else {
            try resolver.requireLocalSymbols()
            throw DyldSharedCacheError.symbolNotFound(symbol: queueSymbol, image: imagePath)
        }
        let next = symbols.values.map(\.address).filter { $0 > function }.min()
        let length = Int(min(
            next.map { $0 - function } ?? UInt64(maximumFunctionBytes),
            UInt64(maximumFunctionBytes),
        ))
        guard length >= 64, length % 4 == 0 else {
            throw PatcherError.invalidFormat("\(queueSymbol): unexpected function length \(length)")
        }

        let instructions = ARM64Disassembler().disassemble(
            try chunks.bytesAtVMA(function, length: length),
            at: function,
        )
        let site = try findSite(in: instructions)

        log?("  [.] \(queueSymbol) @ 0x\(hex(function)); LZ4 gates @ 0x\(hex(site.checkZeroGateAddress)), 0x\(hex(site.multiChunkGateAddress))")
        log?("  [\(site.alreadyPatched ? "=" : dryRun ? "~" : "+")] route decmpfs types 15/16 to built-in default type 8 (LZVN)\(site.alreadyPatched ? " already patched" : "")")

        var reattestation: DyldSharedCacheReattestation?
        if !dryRun, !site.alreadyPatched {
            let spans = [
                DyldSharedCacheWriteSpan(vma: site.checkZeroGateAddress, length: site.checkZeroReplacement.count),
                DyldSharedCacheWriteSpan(vma: site.multiChunkGateAddress, length: site.multiChunkReplacement.count),
            ]
            let snapshots = try DyldSharedCachePatchTransaction.snapshots(for: spans, in: chunks)
            chunks.clearRecordedWrites()
            reattestation = try DyldSharedCachePatchTransaction.run(
                snapshots: snapshots,
                label: "AppleFSCompression LZ4 fallback patch",
                log: log,
            ) {
                try chunks.write(at: site.checkZeroGateAddress, site.checkZeroReplacement)
                try chunks.write(at: site.multiChunkGateAddress, site.multiChunkReplacement)
                let result = try DyldSharedCacheCodeSignature.reattest(in: chunks, modifiedSpans: spans, log: log)
                guard result.isFullyAttested else {
                    throw PatcherError.patchVerificationFailed(
                        "AppleFSCompression re-attestation skipped \(result.skipped.count) page(s)",
                    )
                }
                guard try chunks.bytesAtVMA(site.checkZeroGateAddress, length: site.checkZeroReplacement.count) == site.checkZeroReplacement,
                      try chunks.bytesAtVMA(site.multiChunkGateAddress, length: site.multiChunkReplacement.count) == site.multiChunkReplacement
                else {
                    throw PatcherError.patchVerificationFailed(
                        "AppleFSCompression LZ4 fallback patch did not read back",
                    )
                }
                return result
            }
        }

        return DyldSharedCacheAFSCLZ4FallbackPatch(
            checkZeroGateVMA: site.checkZeroGateAddress,
            multiChunkGateVMA: site.multiChunkGateAddress,
            wasAlreadyPatched: site.alreadyPatched,
            sitesWritten: dryRun || site.alreadyPatched ? 0 : 2,
            reattestation: reattestation,
            outcome: site.alreadyPatched ? .alreadyInPlace : .applied,
        )
    }

    // MARK: - Semantic site discovery

    static func findSite(in code: [ARM64Instruction]) throws -> Site {
        var blCounts: [UInt64: Int] = [:]
        var bneTargets: Set<UInt64> = []
        for instruction in code {
            if let callee = branchTarget(instruction, mnemonic: "bl") {
                blCounts[callee, default: 0] += 1
            } else if let target = branchTarget(instruction, mnemonic: "b.ne") {
                bneTargets.insert(target)
            }
        }

        var sites: [Site] = []
        for i in code.indices {
            guard let load = wordMemoryAccess(code[i], mnemonic: "ldr"),
                  load.displacement > 0
            else { continue }

            let checkZeroGate = code[i + 1 < code.count ? i + 1 : i]
            guard i + 8 < code.count,
                  let site1 = compareBranch(checkZeroGate, mnemonic: "cbnz"),
                  site1.register == load.valueRegister
            else { continue }

            let fallbackStart = code[i + 2]
            guard let defaultReg = wRegisterIndex(of: fallbackStart, immediateMoveValue: defaultCompressionType),
                  let fallbackStore = wordMemoryAccess(code[i + 3], mnemonic: "str"),
                  fallbackStore.valueRegister == defaultReg,
                  fallbackStore.base == load.base,
                  fallbackStore.displacement == load.displacement
            else { continue }

            // 27.0 calls `get_compression_info(8, &scheme, &chunking)` directly
            // (3 setup instructions at i+4..i+6, `bl` at i+7); 27.2 passes a 4th
            // flag in `w3` (4 setup instructions at i+4..i+7, `bl` at i+8).
            for callOffset in [7, 8] where i + callOffset + 1 < code.count {
                guard isContiguous(code, from: i, through: i + callOffset + 1),
                      let getInfo = branchTarget(code[i + callOffset], mnemonic: "bl"),
                      (blCounts[getInfo] ?? 0) >= 2
                else { continue }

                let setup = code[(i + 4) ..< (i + callOffset)]
                guard let schemeDisp = matchingFallbackSetup(
                    setup,
                    queueBase: load.base,
                    typeDisplacement: load.displacement,
                ) else { continue }

                let doneInstruction = code[i + callOffset + 1]
                guard let schemeLoad = wordMemoryAccess(doneInstruction, mnemonic: "ldr"),
                      schemeLoad.base == load.base,
                      schemeLoad.displacement == schemeDisp
                else { continue }

                let fallbackAddress = fallbackStart.address
                let doneAddress = doneInstruction.address

                for j in code.indices where j + 2 < code.count {
                    guard j > i + callOffset || j + 2 < i,
                          isContiguous(code, from: j, through: j + 2),
                          bneTargets.contains(code[j].address),
                          let evenStore = wordMemoryAccess(code[j], mnemonic: "str"),
                          evenStore.valueRegister == load.valueRegister,
                          evenStore.base == load.base,
                          evenStore.displacement == load.displacement,
                          branchTarget(code[j + 2], mnemonic: "b") == doneAddress
                    else { continue }

                    let multiChunkGate = code[j + 1]
                    let site2Unpatched: Bool
                    let site2Patched: Bool
                    if let cbz = compareBranch(multiChunkGate, mnemonic: "cbz"),
                       cbz.register == load.valueRegister,
                       cbz.target == fallbackAddress
                    {
                        site2Unpatched = true
                        site2Patched = false
                    } else if let tbnz = testBitBranch(multiChunkGate, mnemonic: "tbnz"),
                              tbnz.register == load.valueRegister,
                              tbnz.bit == Int64(lz4MultiChunkTypeBit),
                              tbnz.target == fallbackAddress
                    {
                        site2Unpatched = false
                        site2Patched = true
                    } else {
                        continue
                    }

                    let site1Unpatched = site1.target == doneAddress
                    let site1Patched = site1.target == multiChunkGate.address
                    guard site1Unpatched || site1Patched else { continue }
                    if site1Patched != site2Patched {
                        throw PatcherError.patchSiteNotFound(
                            "\(queueSymbol): half-patched LZ4 fallback gates at 0x\(hex(checkZeroGate.address)) and 0x\(hex(multiChunkGate.address))",
                        )
                    }

                    guard let site1PC = Int(exactly: checkZeroGate.address),
                          let site2PC = Int(exactly: multiChunkGate.address),
                          let fallbackPC = Int(exactly: fallbackAddress),
                          let checkZeroReplacement = ARM64Encoder.encodeCompareBranch(
                              nonzero: true,
                              register: load.valueRegister,
                              from: site1PC,
                              to: site2PC,
                          ),
                          let multiChunkReplacement = ARM64Encoder.encodeTestBitBranch(
                              nonzero: true,
                              register: load.valueRegister,
                              bit: lz4MultiChunkTypeBit,
                              from: site2PC,
                              to: fallbackPC,
                          )
                    else {
                        throw PatcherError.patchVerificationFailed(
                            "\(queueSymbol): LZ4 fallback branch target out of encoding range",
                        )
                    }

                    sites.append(Site(
                        checkZeroGateAddress: checkZeroGate.address,
                        multiChunkGateAddress: multiChunkGate.address,
                        fallbackAddress: fallbackAddress,
                        checkZeroReplacement: checkZeroReplacement,
                        multiChunkReplacement: multiChunkReplacement,
                        alreadyPatched: site1Patched && site2Patched,
                    ))
                }
            }
        }

        guard sites.count == 1, let site = sites.first else {
            throw PatcherError.patchSiteNotFound(
                "\(queueSymbol): expected one LZ4 fallback gate pair, found \(sites.count)",
            )
        }
        return site
    }

    // MARK: - Typed operand helpers

    private struct WordMemory {
        let valueRegister: UInt32
        let base: ARM64Register
        let displacement: Int32
    }

    private static func isContiguous(_ code: [ARM64Instruction], from start: Int, through end: Int) -> Bool {
        guard start <= end, code.indices.contains(start), code.indices.contains(end) else { return false }
        for index in start ..< end {
            guard code[index].isDecoded, code[index].size == 4,
                  code[index].address + 4 == code[index + 1].address
            else { return false }
        }
        return code[end].isDecoded && code[end].size == 4
    }

    private static func matchingFallbackSetup(
        _ setup: ArraySlice<ARM64Instruction>,
        queueBase: ARM64Register,
        typeDisplacement: Int32,
    ) -> Int32? {
        var schemeDisp: Int32?
        var chunkDisp: Int32?
        var sawTypeArg = false

        for instruction in setup {
            if let disp = addImmediateOffset(instruction, destination: .x(1), base: queueBase) {
                guard schemeDisp == nil, disp > 0, disp != typeDisplacement else { return nil }
                schemeDisp = disp
            } else if let disp = addImmediateOffset(instruction, destination: .x(2), base: queueBase) {
                guard chunkDisp == nil, disp > 0, disp != typeDisplacement else { return nil }
                chunkDisp = disp
            } else if isImmediateMove(instruction, destination: .w(0), value: defaultCompressionType) {
                guard !sawTypeArg else { return nil }
                sawTypeArg = true
            } else if wRegisterIndex(of: instruction, immediateMoveInto: 3) != nil {
                // Optional 4th boolean flag (`mov w3, #1`) added in 27.2.
                continue
            } else {
                return nil
            }
        }

        guard sawTypeArg, let scheme = schemeDisp, let chunk = chunkDisp, scheme != chunk else {
            return nil
        }
        return scheme
    }

    private static func wordMemoryAccess(_ instruction: ARM64Instruction, mnemonic: String) -> WordMemory? {
        guard instruction.mnemonic == mnemonic,
              let operands = instruction.detail?.operands,
              operands.count == 2,
              operands[0].type == .register,
              let reg = wRegisterNumber(operands[0].reg),
              operands[1].type == .memory,
              operands[1].mem.index == .invalid,
              isGeneralXRegister(operands[1].mem.base)
        else { return nil }
        return WordMemory(
            valueRegister: reg,
            base: operands[1].mem.base,
            displacement: operands[1].mem.disp,
        )
    }

    private static func addImmediateOffset(
        _ instruction: ARM64Instruction,
        destination: ARM64Register,
        base: ARM64Register,
    ) -> Int32? {
        guard instruction.mnemonic == "add",
              let operands = instruction.detail?.operands,
              operands.count == 3,
              operands[0].type == .register, operands[0].reg == destination,
              operands[1].type == .register, operands[1].reg == base,
              operands[2].type == .immediate,
              operands[2].shift.amount == 0,
              let disp = Int32(exactly: operands[2].imm)
        else { return nil }
        return disp
    }

    private static func isImmediateMove(
        _ instruction: ARM64Instruction,
        destination: ARM64Register,
        value: Int64,
    ) -> Bool {
        guard instruction.mnemonic == "mov",
              let operands = instruction.detail?.operands,
              operands.count == 2,
              operands[0].type == .register, operands[0].reg == destination,
              operands[1].type == .immediate, operands[1].imm == value
        else { return false }
        return true
    }

    private static func wRegisterIndex(
        of instruction: ARM64Instruction,
        immediateMoveValue value: Int64,
    ) -> UInt32? {
        guard instruction.mnemonic == "mov",
              let operands = instruction.detail?.operands,
              operands.count == 2,
              operands[0].type == .register,
              let reg = wRegisterNumber(operands[0].reg),
              operands[1].type == .immediate, operands[1].imm == value
        else { return nil }
        return reg
    }

    private static func wRegisterIndex(
        of instruction: ARM64Instruction,
        immediateMoveInto expected: UInt32,
    ) -> UInt32? {
        guard instruction.mnemonic == "mov",
              let operands = instruction.detail?.operands,
              operands.count == 2,
              operands[0].type == .register,
              let reg = wRegisterNumber(operands[0].reg),
              reg == expected,
              operands[1].type == .immediate
        else { return nil }
        return reg
    }

    private static func compareBranch(
        _ instruction: ARM64Instruction,
        mnemonic: String,
    ) -> (register: UInt32, target: UInt64)? {
        guard instruction.mnemonic == mnemonic,
              let operands = instruction.detail?.operands,
              operands.count == 2,
              operands[0].type == .register,
              let reg = wRegisterNumber(operands[0].reg),
              operands[1].type == .immediate
        else { return nil }
        return (reg, UInt64(bitPattern: operands[1].imm))
    }

    private static func testBitBranch(
        _ instruction: ARM64Instruction,
        mnemonic: String,
    ) -> (register: UInt32, bit: Int64, target: UInt64)? {
        guard instruction.mnemonic == mnemonic,
              let operands = instruction.detail?.operands,
              operands.count == 3,
              operands[0].type == .register,
              let reg = wRegisterNumber(operands[0].reg),
              operands[1].type == .immediate,
              operands[2].type == .immediate
        else { return nil }
        return (reg, operands[1].imm, UInt64(bitPattern: operands[2].imm))
    }

    private static func branchTarget(_ instruction: ARM64Instruction, mnemonic: String) -> UInt64? {
        guard instruction.mnemonic == mnemonic,
              let operands = instruction.detail?.operands,
              operands.count == 1,
              operands[0].type == .immediate
        else { return nil }
        return UInt64(bitPattern: operands[0].imm)
    }

    private static func wRegisterNumber(_ reg: ARM64Register) -> UInt32? {
        guard let match = (0 ..< 31).first(where: { reg == .w($0) }) else { return nil }
        return UInt32(match)
    }

    private static func isGeneralXRegister(_ reg: ARM64Register) -> Bool {
        (0 ..< 31).contains { reg == .x($0) }
    }

    private static func hex(_ value: UInt64) -> String { String(value, radix: 16) }
}
