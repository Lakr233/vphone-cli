// CustomFirmwareWatchAudioBudget.swift — let MediaExperience treat a watch VM as virtual.
//
// A watch VM has no ApplePPM, so Playback-category audio fails the MediaExperience
// power budget. MediaExperience already skips the budget for a virtual device, but
// `_CMSMDeviceState_UpdateDeviceClass` sets that flag only for two legacy
// `MGGetProductType` tokens and never asks MobileGestalt `IsVirtualDevice`, so a VM
// misses it. This makes the first token comparison always reach the existing block
// that sets the flag: one instruction, with the second comparison and the flag
// stores kept as anchors. The compiler lays that block out in two ways:
//
//     cmp x0, x8 ; b.ne next ; mov w8, #1 ; strb w8, [flag]      watchOS 26.4
//     cmp x0, x8 ; b.eq set   …   set: bl <outlined store> ; b next   27.2, 27.3.1
//
// The first is a `nop` over `b.ne`, the second a `b` over `b.eq` to the same block.
// Disassembly in `Research/Guest/watch_audio.md`.

import Foundation
import MachOKit
import VPhonePatchKit

/// Selects MediaExperience's existing virtual-device budget policy on a watch VM.
public enum CustomFirmwareWatchAudioBudget {
    public static let patchID = "filesystem-exp-watch_audio"
    public static let imagePath = "/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience"
    public static let stdoutLog: @Sendable (String) -> Void = { print($0) }

    static let classifier = "_CMSMDeviceState_UpdateDeviceClass"
    static let getter = "_CMSMDeviceState_IsAVirtualDevice"
    static let consumers = ["_cmsmSystemSoundNeedsMediaBudget", "_CMSUtility_DoesSessionNeedAudioBudget"]

    /// The two legacy VM product tokens `_CMSMDeviceState_UpdateDeviceClass`
    /// compares `MGGetProductType` against, in the `mov w8, #lo` / `movk w8,
    /// #hi, lsl #16` halves the comparison is built from: `0xfc319ad9` at the
    /// first comparison, `0x71c6787b` at the second. Both must still be present
    /// or the classifier is not the one that was reviewed.
    static let legacyProductTokenHalves: [[Int64]] = [[0x9AD9, 0xFC31], [0x787B, 0x71C6]]

    public enum Outcome: String, Sendable { case patched, wouldPatch, alreadyPatched }

    public struct Site: Sendable {
        public let address: UInt64
        public let original: Data
        /// The instruction that always takes the block that sets the flag.
        public let replacement: Data
        public var alreadyPatched: Bool { original == replacement }
    }

    public struct Report: Sendable {
        public let outcome: Outcome
        public let site: Site
        public let records: [PatchRecord]
    }

    // MARK: - Cache patch

    @discardableResult
    public static func patchCache(
        in chunks: DyldSharedCacheChunkSet, dryRun: Bool = false,
        log: ((String) -> Void)? = stdoutLog,
    ) throws -> Report {
        let symbols = try imageSymbols(in: chunks)
        let site = try discover(symbols: symbols) { try chunks.bytesAtVMA($0, length: $1) }
        
        log?("  [.] MediaExperience VM classification at 0x\(String(site.address, radix: 16))\(site.alreadyPatched ? " (already patched)" : "")")

        if site.alreadyPatched { return Report(outcome: .alreadyPatched, site: site, records: []) }
        let span = DyldSharedCacheWriteSpan(vma: site.address, length: 4)

        let preview = try DyldSharedCacheCodeSignature.reattest(in: chunks, modifiedSpans: [span], dryRun: true, log: nil)
        guard preview.isFullyAttested else {
            throw PatcherError.patchVerificationFailed("Watch audio budget: cache signature does not cover the patch")
        }

        if dryRun { return Report(outcome: .wouldPatch, site: site, records: []) }
        let location = try chunks.fileRange(of: span)
        _ = try chunks.write(at: site.address, site.replacement)

        let signed = try DyldSharedCacheCodeSignature.reattest(in: chunks, modifiedSpans: [span], log: log)
        guard signed.isFullyAttested else {
            throw PatcherError.patchVerificationFailed("Watch audio budget: cache re-attestation failed")
        }

        let record = PatchRecord(
            patchID: "\(patchID).budget_device_class", component: location.chunkURL.lastPathComponent,
            fileOffset: location.range.lowerBound, virtualAddress: site.address,
            originalBytes: site.original, patchedBytes: site.replacement,
            description: "Select MediaExperience's virtual-device audio budget policy",
        )

        return Report(outcome: .patched, site: site, records: [record])
    }

    /// All required names are private local symbols; restrict lookup to this image's table entry
    static func imageSymbols(in chunks: DyldSharedCacheChunkSet) throws -> [String: UInt64] {
        let cache = try DyldCache(url: chunks.mainCacheURL)
        guard cache.header.platform == .watchOS, !cache.header.isSimulator,
              let images = cache.imageInfos else {
            throw PatcherError.invalidFormat("Watch audio budget requires a native watchOS cache")
        }

        let matches = images.filter { $0.path(in: cache) == imagePath }
        guard matches.count == 1, let image = matches.first,
              image.address >= cache.header.sharedRegionStart else {
            throw PatcherError.patchSiteNotFound("Watch audio budget: missing unique MediaExperience image")
        }

        let table = try chunks.localSymbolTable()
        guard let entry = table.entry(forDylibOffset: image.address - cache.header.sharedRegionStart) else {
            throw PatcherError.patchSiteNotFound("Watch audio budget: MediaExperience local symbols are missing")
        }

        let symbols = table.symbols(in: entry)
        for name in [classifier, getter] + consumers {
            guard let address = symbols[name], chunks.mapping(forVMA: address)?.isExecutable == true else {
                throw PatcherError.patchSiteNotFound("Watch audio budget: missing executable \(name) in MediaExperience")
            }
        }

        return symbols
    }

    // MARK: - Discovery

    static func discover(symbols: [String: UInt64], read: (UInt64, Int) throws -> Data) throws -> Site {
        func fail() -> PatcherError { .patchSiteNotFound("Watch audio budget: unexpected VM-classification control flow") }

        guard let start = symbols[classifier], let get = symbols[getter], get > start, get - start < 4096 else { throw fail() }

        let decoder = ARM64Disassembler()
        let body = try read(start, Int(get - start))
        let code = decoder.disassemble(body, at: start)
        let flag = try virtualFlagAddress(getter: get, read: read)
        try validateBudgetConsumers(symbols: symbols, getter: get, read: read)
        var sites: [Site] = []

        for i in code.indices where i >= 3 && i + 1 < code.count {
            let compare = code[i], gate = code[i + 1]
            guard compare.mnemonic == "cmp", let args = compare.detail?.operands, args.count == 2,
                  args[0].reg == .x(0), args[1].reg == .x(8),
                  ["b.ne", "nop", "b.eq", "b"].contains(gate.mnemonic) else { continue }

            // Both legacy product-token comparisons must remain present, in order.
            let prefix = code[max(0, i - 5)..<i]
            let halves = productTokenHalves(in: prefix)

            guard sites.count < legacyProductTokenHalves.count else { throw fail() }
            guard halves == legacyProductTokenHalves[sites.count],
                  prefix.contains(where: { $0.mnemonic == "bl" }) else { throw fail() }

            let replacement: Data
            if gate.mnemonic == "b.ne" || gate.mnemonic == "nop" {
                // The block follows, and the branch skips exactly it.
                guard let store = flagStore(in: code, from: i + 2, count: 17, flag: flag) else { throw fail() }
                if gate.mnemonic == "b.ne" {
                    guard let next = branchTarget(gate), next == store.address + 4 else { throw fail() }
                }
                replacement = ARM64.nop
            } else {
                // The block is elsewhere, and may call an outlined store.
                guard let set = branchTarget(gate), let index = code.firstIndex(where: { $0.address == set }),
                      try setsFlag(in: code, from: index, flag: flag, read: read),
                      let jump = ARM64Encoder.encodeB(from: Int(gate.address), to: Int(set)) else { throw fail() }
                replacement = jump
            }

            let offset = Int(gate.address - start)
            sites.append(Site(
                address: gate.address, original: body.subdata(in: offset..<offset + 4), replacement: replacement,
            ))
        }

        guard sites.count == 2, !sites[1].alreadyPatched else { throw fail() }
        return sites[0]
    }

    // MARK: - Classifier anchors

    static func virtualFlagAddress(getter: UInt64, read: (UInt64, Int) throws -> Data) throws -> UInt64 {
        let accessor = ARM64Disassembler().disassemble(try read(getter, 12), at: getter)

        guard accessor.count == 3, accessor[0].mnemonic == "adrp", accessor[1].mnemonic == "ldrb",
              accessor[2].mnemonic == "ret",
              let page = accessor[0].detail?.operands, page.count == 2, page[1].imm >= 0,
              let load = accessor[1].detail?.operands, load.count == 2,
              load[0].reg == .w(0), load[1].type == .memory, load[1].mem.base == page[0].reg,
              load[1].mem.disp >= 0 else {
            throw PatcherError.patchSiteNotFound("Watch audio budget: unexpected virtual-device getter")
        }

        return UInt64(page[1].imm) + UInt64(load[1].mem.disp)
    }

    static func validateBudgetConsumers(
        symbols: [String: UInt64], getter: UInt64, read: (UInt64, Int) throws -> Data
    ) throws {
        for name in consumers {
            guard let address = symbols[name] else {
                throw PatcherError.patchSiteNotFound("Watch audio budget: missing budget consumer check")
            }

            let calls = ARM64Disassembler().disassemble(try read(address, 64), at: address).filter {
                $0.mnemonic == "bl" && $0.detail?.operands.first?.imm == Int64(getter)
            }

            guard calls.count == 1 else {
                throw PatcherError.patchSiteNotFound("Watch audio budget: missing budget consumer check")
            }
        }
    }

    static func productTokenHalves(in code: ArraySlice<ARM64Instruction>) -> [Int64] {
        let halves = code.compactMap { instruction -> Int64? in
            guard ["mov", "movk"].contains(instruction.mnemonic),
                  let operands = instruction.detail?.operands, operands.count == 2,
                  operands[0].type == .register, operands[0].reg == .w(8),
                  operands[1].type == .immediate else { return nil }

            if instruction.mnemonic == "movk" {
                guard operands[1].shift.type == .lsl, operands[1].shift.amount == 16 else { return nil }
            } else {
                guard operands[1].shift.amount == 0 else { return nil }
            }

            return operands[1].imm
        }

        return Array(halves.suffix(2))
    }

    static func branchTarget(_ branch: ARM64Instruction) -> UInt64? {
        guard let target = branch.detail?.operands.last, target.type == .immediate, target.imm > 0 else { return nil }
        return UInt64(target.imm)
    }

    /// The store of 1 into `flag` among `count` instructions from index `first`.
    static func flagStore(
        in code: [ARM64Instruction], from first: Int, count: Int, flag: UInt64,
    ) -> ARM64Instruction? {
        for index in max(first, 1)..<max(first, 1, min(code.count, first + count)) {
            let store = code[index]

            guard store.mnemonic == "strb",
                  let operands = store.detail?.operands, operands.count == 2,
                  operands[0].type == .register,
                  operands[1].type == .memory, operands[1].mem.disp >= 0,
                  code[index - 1].mnemonic == "mov",
                  let value = code[index - 1].detail?.operands, value.count == 2,
                  value[0].type == .register, value[0].reg == operands[0].reg,
                  value[1].type == .immediate, value[1].imm == 1,
                  let page = code[..<index].last(where: {
                      $0.mnemonic == "adrp" && $0.detail?.operands.first?.reg == operands[1].mem.base
                  }), let pageOperands = page.detail?.operands, pageOperands.count == 2,
                  pageOperands[1].type == .immediate, pageOperands[1].imm >= 0
            else { continue }

            if UInt64(pageOperands[1].imm) + UInt64(operands[1].mem.disp) == flag { return store }
        }

        return nil
    }

    /// Whether the block at index `first` sets `flag`, itself or in the one
    /// function it calls. The block ends at its first branch.
    static func setsFlag(
        in code: [ARM64Instruction], from first: Int, flag: UInt64, read: (UInt64, Int) throws -> Data,
    ) throws -> Bool {
        let block = code[first...].prefix(20).prefix { $0.mnemonic != "b" && !$0.mnemonic.hasPrefix("cb") && !$0.isReturn }
        if flagStore(in: code, from: first, count: block.count, flag: flag) != nil { return true }

        let calls = block.filter { $0.mnemonic == "bl" }
        guard calls.count == 1, let call = calls.first, let callee = branchTarget(call) else { return false }
        let outlined = ARM64Disassembler().disassemble(try read(callee, 512), at: callee)
        guard let end = outlined.firstIndex(where: \.isReturn) else { return false }
        return flagStore(in: outlined, from: 0, count: end, flag: flag) != nil
    }
}
