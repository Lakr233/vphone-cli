// KernelCustomFirmwarePatchVirtioBalloon.swift — CFW kernel patch: fix
// AppleVirtIOBalloonMemory's 4 KiB PFN / 16 KiB hardware-page arithmetic across
// inflate and deflate, and skip zero-filling balloon buffer allocations so
// boot-time memory ceiling reservations remain unfaulted on the host.
//
// Background: the VirtIO traditional balloon specification (VIRTIO_ID_BALLOON,
// deviceID = 5) always counts `num_pages`, `actual`, and virtqueue PFN entries in
// fixed 4096-byte (12-bit shift) units. Guest `com.apple.driver.AppleVirtIO`
// allocates balloon storage in `0x4000` (16 KiB) `IOBufferMemoryDescriptor`
// chunks, and `AppleVirtIOBalloonMemory::getPageCount()` correctly multiplies the
// chunk array count by 4 (`ubfiz x0, x0, #2, #32`) while the VirtIO PFN builder
// correctly emits 4 contiguous 4 KiB PFNs per 16 KiB chunk (`gpa >> 12` + 0..3).
//
// However, both `AppleVirtIOBalloonMemory::initWithCount` and
// `AppleVirtIOBalloonMemory::removePages` divide `0x4000` by `(1 << PAGE_SHIFT)`
// instead of `0x1000`:
//
//     mov  wA, #1
//     lsl  wA, wA, wPageShift      ; 1 << 14 == 0x4000 on 16 KiB arm64e
//     sxtw xA, wA
//     mov  wB, #0x4000
//     udiv xRatio, xB, xA          ; 0x4000 / 0x4000 == 1 instead of 4!
//
// On inflate, `initWithCount(req4KPages)` allocates `req4KPages` 16 KiB pages
// (4x over-inflation!), then `getPageCount()` reports `4 * req4KPages` back into
// `actual`. Because `actual > num_pages`, `AppleVirtIOBalloon` immediately tries
// to deflate the overshoot (`3 * req4KPages`), and in `removePages(toRemove4K)`
// `chunkCount - (toRemove4K / 1)` underflows (`req4KPages - 3 * req4KPages < 0`),
// returning `kIOReturnUnderflow` (`0xe00002bd`) and permanently trapping the
// guest's wired pages until reboot.
//
// In addition, `initWithCount` passes `options = 0x10`
// (`kIOMemoryPhysicallyContiguous`) to `IOBufferMemoryDescriptor::withOptions(
// 0x10, 0x4000, 0x4000)`, which zeroes every 16 KiB page via `KMA_ZERO` / `Z_ZERO`
// — faulting every reserved GPA in the host's `MAP_MEM_LEDGER_TAGGED` Stage-2 map
// and billing it permanently to `VirtualMachine.xpc`'s `ri_phys_footprint`. A
// single 16 KiB page aligned to `0x4000` is already physically contiguous, so
// passing bit 31 (`0x80000000`, unused across `IOOptionBits`) and clearing
// `Z_ZERO` (`0x4 == 0x80000000 >> 29`) at `IOBufferMemoryDescriptor::initWithPhysicalMask`'s
// `IOMallocAligned_internal` call site (`bic w3, wFlags, wOptions, lsr #29`)
// allocates and wires each 16 KiB page via `kernel_memory_allocate` without
// `KMA_ZERO`, touching zero bytes of guest DRAM and freeing symmetrically through
// `IOFreeAligned_internal` on deflate.
//
// Anchors (no hardcoded offsets or VAs):
// 1. `"AppleVirtIOBalloonMemory"` cstring referenced inside `com.apple.driver.AppleVirtIO`'s
//    text range, where the two `0x4000 / (1 << pageShift)` division sites sit in
//    `initWithCount` (followed by `withOptions(0x10, 0x4000, 0x4000)`) and
//    `removePages` (followed by `udiv wRem, wReq, wRatio`).
// 2. `"IOBufferMemoryDescriptor"` class anchor in XNU, with
//    `IOBufferMemoryDescriptor::initWithPhysicalMask` uniquely identified in
//    `com.apple.kernel` by its `options` normalization (`orr wTmp, wSrc, #0x10` +
//    `csel wOptions, ..., hi` + `tbnz wOptions, #5`) and `Z_ZERO_VM_TAG_BT_BIT`
//    (`0x1004` / `0x1024`) `IOMallocAligned_internal` call (corroborated against
//    the `initWithPhysicalMask` symbol when `LC_SYMTAB` is present).

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    /// VirtIO 4 KiB PFN count per 16 KiB arm64e hardware page (`0x4000 / 0x1000`).
    private static let balloonPFNsPerPage: UInt16 = 4
    /// High `IOOptionBits` flag (`0x8000_0000`, upper halfword `0x8000 << 16`)
    /// requesting an unzeroed single-page `IOBufferMemoryDescriptor` buffer.
    private static let balloonNoZeroOptionHi16: UInt16 = 0x8000

    private enum BalloonSiteState {
        case unpatched(ratioReg: UInt32)
        case patched
    }

    private enum BalloonOptionsState {
        case unpatched
        case patched
    }

    private enum IOBMDZFlagsState {
        case unpatched(flagsReg: UInt32, optionsReg: UInt32)
        case patched
    }

    @discardableResult
    func patchVirtioBalloon() -> Bool {
        log("\n[CFW]VirtIO memory balloon: 16 KiB page ratio (4x) + unzeroed balloon buffers")

        guard let kernRange = kernTextRange else {
            log("  [-] no kernel text range")
            return false
        }
        let xnuRange = filesetEntryTextRange("com.apple.kernel") ?? (start: kernRange.0, end: kernRange.1)
        let virtioRange = filesetEntryTextRange("com.apple.driver.AppleVirtIO")
            ?? kextTextRange(bundleID: "com.apple.driver.AppleVirtIO")
        guard let classNameOff = buffer.findString("AppleVirtIOBalloonMemory"),
              !findStringRefs(classNameOff, in: virtioRange).isEmpty
              || functionReferencesCString(containing: "AppleVirtIOBalloonMemory", from: virtioRange.start, to: virtioRange.end)
        else {
            log("  [-] AppleVirtIOBalloonMemory anchor not found in AppleVirtIO")
            return false
        }

        // 1. Locate initWithCount and removePages inside AppleVirtIO.
        guard let virtioSites = findBalloonMemorySites(in: virtioRange) else {
            return false
        }

        // 2. Locate IOBufferMemoryDescriptor::initWithPhysicalMask inside XNU text.
        guard let iobmdSite = findIOBufferNoZeroSite(in: xnuRange) else {
            return false
        }

        let allPatched: Bool = {
            if case .patched = virtioSites.initRatioState,
               case .patched = virtioSites.initOptionsState,
               case .patched = virtioSites.removeRatioState,
               case .patched = iobmdSite.state
            {
                return true
            }
            return false
        }()
        if allPatched {
            log("  [=] VirtIO memory balloon sites are already patched")
            patchesInPlace.insert(FirmwarePatchSetCatalog.virtioBalloonPatch)
            return true
        }

        // Refuse partial state rather than writing half a patch.
        guard case let .unpatched(initRatioReg) = virtioSites.initRatioState,
              case .unpatched = virtioSites.initOptionsState,
              case let .unpatched(removeRatioReg) = virtioSites.removeRatioState,
              case let .unpatched(flagsReg, optionsReg) = iobmdSite.state
        else {
            log("  [-] VirtIO memory balloon sites are in a mixed/partially patched state")
            return false
        }

        guard let initRatioMovz = ARM64Encoder.encodeMovzX(rd: initRatioReg, imm16: Self.balloonPFNsPerPage),
              let initOptionsMovz = ARM64Encoder.encodeMovzW(rd: 0, imm16: Self.balloonNoZeroOptionHi16, shift: 16),
              let removeRatioMovz = ARM64Encoder.encodeMovzX(rd: removeRatioReg, imm16: Self.balloonPFNsPerPage),
              let iobmdBic = ARM64Encoder.encodeBicWShiftedRight(rd: 3, rn: flagsReg, rm: optionsReg, lsr: 29)
        else {
            log("  [-] failed to encode VirtIO memory balloon instructions")
            return false
        }

        let patchID = FirmwarePatchSetCatalog.virtioBalloonPatch
        emit(
            virtioSites.initRatioOffset,
            initRatioMovz,
            patchID: patchID,
            virtualAddress: fileOffsetToVA(virtioSites.initRatioOffset),
            description: "AppleVirtIOBalloonMemory::initWithCount ratio udiv -> movz x\(initRatioReg), #4",
        )
        emit(
            virtioSites.initOptionsOffset,
            initOptionsMovz,
            patchID: patchID,
            virtualAddress: fileOffsetToVA(virtioSites.initOptionsOffset),
            description: "AppleVirtIOBalloonMemory::initWithCount withOptions 0x10 -> 0x80000000 (no-zero single page)",
        )
        emit(
            virtioSites.removeRatioOffset,
            removeRatioMovz,
            patchID: patchID,
            virtualAddress: fileOffsetToVA(virtioSites.removeRatioOffset),
            description: "AppleVirtIOBalloonMemory::removePages ratio udiv -> movz x\(removeRatioReg), #4",
        )
        emit(
            iobmdSite.offset,
            iobmdBic,
            patchID: patchID,
            virtualAddress: fileOffsetToVA(iobmdSite.offset),
            description: "IOBufferMemoryDescriptor::initWithPhysicalMask zflags mov x3, x\(flagsReg) -> bic w3, w\(flagsReg), w\(optionsReg), lsr #29",
        )
        return true
    }

    // MARK: - AppleVirtIOBalloonMemory Discovery

    private struct BalloonMemorySites {
        let initRatioOffset: Int
        let initRatioState: BalloonSiteState
        let initOptionsOffset: Int
        let initOptionsState: BalloonOptionsState
        let removeRatioOffset: Int
        let removeRatioState: BalloonSiteState
    }

    private func findBalloonMemorySites(in range: (start: Int, end: Int)) -> BalloonMemorySites? {
        var initHits: [(ratioOff: Int, ratioState: BalloonSiteState, optOff: Int, optState: BalloonOptionsState)] = []
        var removeHits: [(ratioOff: Int, ratioState: BalloonSiteState)] = []

        var off = range.start
        while off + 24 <= range.end {
            defer { off += 4 }
            // Match:
            //   [+0]  mov  wA, #1
            //   [+4]  lsl  wA, wA, wShift
            //   [+8]  sxtw xA, wA
            //   [+12] mov  wB, #0x4000
            //   [+16] udiv xOut, xB, xA   (or patched: mov xOut, #4)
            guard let regA = matchMovWImm(at: off, expectedImm: 1),
                  matchLslWReg(at: off + 4, dstAndLhs: regA),
                  matchSxtw(at: off + 8, regIdx: regA),
                  let regB = matchMovWImm(at: off + 12, expectedImm: 0x4000),
                  let (ratioReg, ratioState) = matchRatioSite(at: off + 16, dividendIdx: regB, divisorIdx: regA)
            else { continue }

            let ratioOff = off + 16

            // removePages immediately divides the requested 4K page count in 32-bit:
            //   [+20] udiv wRem, wReq, wRatio
            if matchUdivWByDivisor(at: off + 20, divisorIdx: ratioReg) {
                removeHits.append((ratioOff, ratioState))
                continue
            }

            // initWithCount follows within the same function with:
            //   mov w0, #0x10 (or 0x80000000); mov w1, #0x4000; mov w2, #0x4000; bl withOptions
            if let (optOff, optState) = findWithOptionsCallSite(after: off + 20, limit: min(range.end, off + 84)) {
                initHits.append((ratioOff, ratioState, optOff, optState))
            }
        }

        guard initHits.count == 1, let initHit = initHits.first else {
            log("  [-] AppleVirtIOBalloonMemory::initWithCount not found uniquely (found \(initHits.count))")
            return nil
        }
        guard removeHits.count == 1, let removeHit = removeHits.first else {
            log("  [-] AppleVirtIOBalloonMemory::removePages not found uniquely (found \(removeHits.count))")
            return nil
        }

        return BalloonMemorySites(
            initRatioOffset: initHit.ratioOff,
            initRatioState: initHit.ratioState,
            initOptionsOffset: initHit.optOff,
            initOptionsState: initHit.optState,
            removeRatioOffset: removeHit.ratioOff,
            removeRatioState: removeHit.ratioState,
        )
    }

    private func findWithOptionsCallSite(after start: Int, limit: Int) -> (Int, BalloonOptionsState)? {
        var hits: [(Int, BalloonOptionsState)] = []
        var scan = start
        while scan + 16 <= limit {
            let word = buffer.readU32(at: scan)
            if ARM64.funcBoundaryU32s.contains(word) { break }
            if let optState = matchBalloonWithOptionsArg0(at: scan),
               matchMovWImm(at: scan + 4, into: 1, expectedImm: 0x4000),
               matchMovWImm(at: scan + 8, into: 2, expectedImm: 0x4000),
               disasAt(scan + 12)?.mnemonic == "bl"
            {
                hits.append((scan, optState))
            }
            scan += 4
        }
        return hits.count == 1 ? hits.first : nil
    }

    // MARK: - IOBufferMemoryDescriptor::initWithPhysicalMask Discovery

    private func findIOBufferNoZeroSite(in kernRange: (start: Int, end: Int)) -> (offset: Int, state: IOBMDZFlagsState)? {
        guard buffer.findString("IOBufferMemoryDescriptor") != nil else {
            log("  [-] IOBufferMemoryDescriptor class anchor not found")
            return nil
        }
        let symbolEntry = resolveSymbol("__ZN24IOBufferMemoryDescriptor20initWithPhysicalMaskEP4taskjyy")

        var hits: [(offset: Int, state: IOBMDZFlagsState)] = []
        var scan = kernRange.start
        while scan + 28 <= kernRange.end {
            defer { scan += 4 }
            // Match zflags setup in IOBufferMemoryDescriptor::initWithPhysicalMask:
            //   [+0]  cmp  xInTask, #0
            //   [+4]  mov  wFlagsA, #0x1004   (Z_ZERO_VM_TAG_BT_BIT)
            //   [+8]  mov  wFlagsB, #0x1024   (Z_ZERO_VM_TAG_BT_BIT | Z_NOSOFTLIMIT)
            //   [+12] csel wFlags, wFlagsB, wFlagsA, eq
            guard matchCmpXZero(at: scan),
                  let flagsA = matchMovWImm(at: scan + 4, expectedImm: 0x1004),
                  let flagsB = matchMovWImm(at: scan + 8, expectedImm: 0x1024),
                  let flagsReg = matchCselW(at: scan + 12, lhs: flagsB, rhs: flagsA, condition: .eq),
                  let funcStart = findFunctionStart(scan)
            else { continue }

            if let symbolEntry, !functionEntries(funcStart).contains(symbolEntry) {
                continue
            }

            let funcEnd = min(kernRange.end, findFuncEnd(funcStart, maxSize: 0x1400))
            guard scan < funcEnd,
                  let optionsReg = findIOBMDOptionsRegister(from: funcStart, to: funcEnd)
            else { continue }

            // Within the next 7 instructions, right before `bl IOMallocAligned_internal`,
            // x3 / w3 receives zflags.
            var argScan = scan + 16
            let argLimit = min(funcEnd - 4, scan + 44)
            while argScan <= argLimit {
                if disasAt(argScan + 4)?.mnemonic == "bl",
                   let state = matchIOBMDArg3ZFlags(at: argScan, flagsReg: flagsReg, optionsReg: optionsReg)
                {
                    hits.append((argScan, state))
                }
                argScan += 4
            }
        }

        guard hits.count == 1, let hit = hits.first else {
            log("  [-] IOBufferMemoryDescriptor::initWithPhysicalMask zflags site not found uniquely (found \(hits.count))")
            return nil
        }
        return hit
    }

    /// Checks whether `[funcStart, funcEnd)` forms an `ADRP + ADD` pointer into a
    /// null-terminated string containing `needle` (covering both flat file-offset
    /// test buffers and multi-segment `MH_FILESET` virtual addresses, as well as
    /// modern XNU panic literals that embed `@IOBufferMemoryDescriptor.cpp:<line>`).
    private func functionReferencesCString(containing needle: String, from funcStart: Int, to funcEnd: Int) -> Bool {
        let needleBytes = Data(needle.utf8)
        var off = funcStart
        while off + 8 <= funcEnd {
            defer { off += 4 }
            guard let adrp = disasAt(off), adrp.mnemonic == "adrp",
                  let adrpOps = adrp.detail?.operands, adrpOps.count == 2,
                  adrpOps[0].type == .register, let adrpRd = xIndex(adrpOps[0].reg),
                  adrpOps[1].type == .immediate
            else { continue }

            // Capstone disassembles at `off` as PC, so `adrpOps[1].imm` is `(off & ~0xFFF) + pageDelta`.
            let pageDelta = adrpOps[1].imm - Int64(off & ~0xFFF)

            var look = off + 4
            let lookLimit = min(funcEnd, off + 40)
            while look + 4 <= lookLimit {
                defer { look += 4 }
                guard let add = disasAt(look) else { continue }
                if add.mnemonic == "add",
                   let addOps = add.detail?.operands, addOps.count == 3,
                   addOps[0].type == .register,
                   addOps[1].type == .register, addOps[1].reg == .x(Int(adrpRd)),
                   addOps[2].type == .immediate
                {
                    let imm12 = addOps[2].imm
                    var candidateOffsets: [Int] = []
                    let flatTarget = Int64(off & ~0xFFF) + pageDelta + imm12
                    if flatTarget >= 0, flatTarget < Int64(buffer.count) {
                        candidateOffsets.append(Int(flatTarget))
                    }
                    if let pcVA = fileOffsetToVA(off) {
                        let targetVA = UInt64(bitPattern: Int64(bitPattern: pcVA & ~0xFFF) &+ pageDelta &+ imm12)
                        if let vaOff = vaToFileOffset(targetVA), !candidateOffsets.contains(vaOff) {
                            candidateOffsets.append(vaOff)
                        }
                    }
                    for strStart in candidateOffsets where cstringAt(strStart, contains: needleBytes) {
                        return true
                    }
                }
                // Stop tracking if `adrpRd` was clobbered by a non-matching instruction.
                if let ops = add.detail?.operands, let first = ops.first,
                   first.type == .register,
                   first.reg == .x(Int(adrpRd)) || first.reg == .w(Int(adrpRd))
                {
                    break
                }
            }
        }
        return false
    }

    private func cstringAt(_ start: Int, contains needle: Data) -> Bool {
        guard start >= 0, start < buffer.count else { return false }
        let maxEnd = min(buffer.count, start + 256)
        var end = start
        while end < maxEnd, buffer.data[end] != 0 {
            end += 1
        }
        guard end > start else { return false }
        return buffer.data[start ..< end].range(of: needle) != nil
    }

    /// Recovers the callee-saved `wOptions` register in `initWithPhysicalMask`:
    /// `if (alignment > page_size) options |= kIOMemoryPhysicallyContiguous (0x10)`
    /// lowered as `orr wTmp, wSrc, #0x10; cmp ...; csel wOptions, wTmp, wSrc, hi`,
    /// corroborated by a `tbnz wOptions, #5, ...` (`kIOMemoryPageable = 0x20`) test.
    private func findIOBMDOptionsRegister(from funcStart: Int, to funcEnd: Int) -> UInt32? {
        var candidates: Set<UInt32> = []
        var scan = funcStart
        while scan + 12 <= funcEnd {
            defer { scan += 4 }
            guard let (tmpReg, srcReg) = matchOrrWImm(at: scan, expectedImm: 0x10),
                  disasAt(scan + 4)?.mnemonic == "cmp",
                  let optReg = matchCselW(at: scan + 8, lhs: tmpReg, rhs: srcReg, condition: .hi),
                  functionTestsBit(ofWReg: optReg, bit: 5, from: scan + 12, to: funcEnd)
            else { continue }
            candidates.insert(optReg)
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private func functionTestsBit(ofWReg regIdx: UInt32, bit: Int64, from start: Int, to end: Int) -> Bool {
        let target = ARM64Register.w(Int(regIdx))
        var scan = start
        while scan + 4 <= end {
            defer { scan += 4 }
            guard let insn = disasAt(scan),
                  insn.mnemonic == "tbnz" || insn.mnemonic == "tbz",
                  let ops = insn.detail?.operands, ops.count == 3,
                  ops[0].type == .register, ops[0].reg == target,
                  ops[1].type == .immediate, ops[1].imm == bit
            else { continue }
            return true
        }
        return false
    }

    // MARK: - Semantic Instruction Matchers

    private func wIndex(_ reg: ARM64Register) -> UInt32? {
        for i in 0 ... 30 where ARM64Register.w(i) == reg {
            return UInt32(i)
        }
        return nil
    }

    private func xIndex(_ reg: ARM64Register) -> UInt32? {
        for i in 0 ... 30 where ARM64Register.x(i) == reg {
            return UInt32(i)
        }
        return nil
    }

    private func matchMovWImm(at off: Int, expectedImm: UInt32) -> UInt32? {
        guard let insn = disasAt(off),
              insn.mnemonic == "mov" || insn.mnemonic == "movz",
              let ops = insn.detail?.operands, ops.count == 2,
              ops[0].type == .register, let rd = wIndex(ops[0].reg),
              ops[1].type == .immediate
        else { return nil }
        let raw32 = UInt32(truncatingIfNeeded: ops[1].imm)
        if raw32 == expectedImm {
            return rd
        }
        if ops[1].shift.type == .lsl, ops[1].shift.amount < 32, (raw32 << ops[1].shift.amount) == expectedImm {
            return rd
        }
        return nil
    }

    private func matchMovWImm(at off: Int, into expectedRd: UInt32, expectedImm: UInt32) -> Bool {
        matchMovWImm(at: off, expectedImm: expectedImm) == expectedRd
    }

    private func matchBalloonWithOptionsArg0(at off: Int) -> BalloonOptionsState? {
        if matchMovWImm(at: off, into: 0, expectedImm: 0x10) {
            return .unpatched
        }
        if matchMovWImm(at: off, into: 0, expectedImm: 0x8000_0000) {
            return .patched
        }
        return nil
    }

    private func matchLslWReg(at off: Int, dstAndLhs regIdx: UInt32) -> Bool {
        // Capstone 6 AArch64 attaches LSLV's shift register to operand shift
        // metadata rather than a 3rd explicit operand, leaving ops.count == 2.
        let reg = ARM64Register.w(Int(regIdx))
        guard let insn = disasAt(off),
              insn.mnemonic == "lsl" || insn.mnemonic == "lslv",
              let ops = insn.detail?.operands, ops.count == 2 || ops.count == 3,
              ops[0].type == .register, ops[0].reg == reg,
              ops[1].type == .register, ops[1].reg == reg
        else { return false }
        if ops.count == 3 {
            return ops[2].type == .register && wIndex(ops[2].reg) != nil
        }
        return true
    }

    private func matchSxtw(at off: Int, regIdx: UInt32) -> Bool {
        // SXTW Xd, Wn is an SBFM Xd, Xn, #0, #31 alias; Capstone's AArch64
        // TableGen detail may report the source register as either Wn or Xn
        // (and 2 or 4 operands depending on alias expansion).
        guard let insn = disasAt(off),
              let ops = insn.detail?.operands, ops.count >= 2,
              ops[0].type == .register, ops[0].reg == .x(Int(regIdx)),
              ops[1].type == .register,
              ops[1].reg == .w(Int(regIdx)) || ops[1].reg == .x(Int(regIdx))
        else { return false }
        if insn.mnemonic == "sxtw" {
            return true
        }
        if insn.mnemonic == "sbfm", ops.count == 4,
           ops[2].type == .immediate, ops[2].imm == 0,
           ops[3].type == .immediate, ops[3].imm == 31
        {
            return true
        }
        return false
    }

    private func matchRatioSite(at off: Int, dividendIdx: UInt32, divisorIdx: UInt32) -> (UInt32, BalloonSiteState)? {
        guard let insn = disasAt(off), let ops = insn.detail?.operands else { return nil }
        if insn.mnemonic == "udiv", ops.count == 3,
           ops[0].type == .register, let rd = xIndex(ops[0].reg),
           ops[1].type == .register, ops[1].reg == .x(Int(dividendIdx)),
           ops[2].type == .register, ops[2].reg == .x(Int(divisorIdx))
        {
            return (rd, .unpatched(ratioReg: rd))
        }
        if (insn.mnemonic == "mov" || insn.mnemonic == "movz"), ops.count == 2,
           ops[0].type == .register, let rd = xIndex(ops[0].reg),
           ops[1].type == .immediate, ops[1].imm == Int64(Self.balloonPFNsPerPage)
        {
            return (rd, .patched)
        }
        return nil
    }

    private func matchUdivWByDivisor(at off: Int, divisorIdx: UInt32) -> Bool {
        guard let insn = disasAt(off), insn.mnemonic == "udiv",
              let ops = insn.detail?.operands, ops.count == 3,
              ops[0].type == .register, wIndex(ops[0].reg) != nil,
              ops[1].type == .register, wIndex(ops[1].reg) != nil,
              ops[2].type == .register, ops[2].reg == .w(Int(divisorIdx))
        else { return false }
        return true
    }

    private func matchCmpXZero(at off: Int) -> Bool {
        guard let insn = disasAt(off), insn.mnemonic == "cmp",
              let ops = insn.detail?.operands, ops.count == 2,
              ops[0].type == .register, xIndex(ops[0].reg) != nil,
              ops[1].type == .immediate, ops[1].imm == 0
        else { return false }
        return true
    }

    private func matchOrrWImm(at off: Int, expectedImm: Int64) -> (rd: UInt32, rn: UInt32)? {
        guard let insn = disasAt(off), insn.mnemonic == "orr",
              let ops = insn.detail?.operands, ops.count == 3,
              ops[0].type == .register, let rd = wIndex(ops[0].reg),
              ops[1].type == .register, let rn = wIndex(ops[1].reg),
              ops[2].type == .immediate, ops[2].imm == expectedImm
        else { return nil }
        return (rd, rn)
    }

    private func matchCselW(at off: Int, lhs: UInt32, rhs: UInt32, condition: ARM64Condition) -> UInt32? {
        guard let insn = disasAt(off), insn.mnemonic == "csel",
              let detail = insn.detail, detail.conditionCode == condition,
              detail.operands.count == 3,
              detail.operands[0].type == .register, let rd = wIndex(detail.operands[0].reg),
              detail.operands[1].type == .register, detail.operands[1].reg == .w(Int(lhs)),
              detail.operands[2].type == .register, detail.operands[2].reg == .w(Int(rhs))
        else { return nil }
        return rd
    }

    private func matchIOBMDArg3ZFlags(at off: Int, flagsReg: UInt32, optionsReg: UInt32) -> IOBMDZFlagsState? {
        guard let insn = disasAt(off), let ops = insn.detail?.operands else { return nil }
        if insn.mnemonic == "mov", ops.count == 2,
           ops[0].type == .register, (ops[0].reg == .x(3) || ops[0].reg == .w(3)),
           ops[1].type == .register, (ops[1].reg == .x(Int(flagsReg)) || ops[1].reg == .w(Int(flagsReg)))
        {
            return .unpatched(flagsReg: flagsReg, optionsReg: optionsReg)
        }
        if insn.mnemonic == "bic", ops.count == 3,
           ops[0].type == .register, ops[0].reg == .w(3),
           ops[1].type == .register, ops[1].reg == .w(Int(flagsReg)),
           ops[2].type == .register, ops[2].reg == .w(Int(optionsReg)),
           ops[2].shift.type == .lsr, ops[2].shift.amount == 29
        {
            return .patched
        }
        return nil
    }
}
