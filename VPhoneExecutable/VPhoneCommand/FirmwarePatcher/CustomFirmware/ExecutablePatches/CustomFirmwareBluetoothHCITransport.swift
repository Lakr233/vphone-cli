// bluetoothd's virtual-machine branch constructs its chipset from the constant
// 6000 (0x1770), which registers a callback table and bypasses the raw-HCI
// transports. Chipset 0 registers no table but still creates the three
// virtual transports, which the guest shim then drives.
//
// The site is found by instruction shape, never by address. Five consecutive
// instructions:
//   mov xR, x0 ; mov w1, #0x1770 ; bl T ; adrp xA, ... ; str xR, [xA, #imm]
// where T is also the target of a `bl` right after `mov w1, #0xbb8` (the
// chipset-3000 construction of the same constructor). The patch turns the
// second instruction into `mov w1, #0`.

import Foundation
import VPhonePatchKit

public enum CustomFirmwareBluetoothHCITransport {
    public static let patchID = FirmwareGuestSystemPatchSet.bluetoothHCITransport
    public static let relativePath = "usr/sbin/bluetoothd"

    public enum Outcome: String, Sendable { case patched, wouldPatch, alreadyPatched, absent }

    public struct Report: Sendable {
        public let outcome: Outcome
        public let records: [PatchRecord]
    }

    private static let stockChipset: UInt16 = 0x1770
    private static let sisterChipset: UInt16 = 0xBB8

    /// Dry-runs the patch on `bytes`: throws `siteAbsent` when the site is not
    /// there, returns when it is patched already or would be patched.
    public static func requireSite(_ bytes: Data) throws {
        var copy = bytes
        if try patch(&copy, dryRun: true).outcome == .absent {
            throw CustomFirmwareBluetoothTransportError.siteAbsent
        }
    }

    @discardableResult
    public static func patch(
        at url: URL, dryRun: Bool = false, log: ((String) -> Void)? = nil,
    ) throws -> Report {
        var data = try Data(contentsOfFileToRewrite: url)
        let report = try patch(&data, dryRun: dryRun, log: log)
        if report.outcome == .patched { try data.write(to: url) }
        return report
    }

    /// Locate, encode and re-attest a private copy before changing the caller's
    /// bytes. An ambiguous shape is a hard refusal.
    @discardableResult
    public static func patch(
        _ data: inout Data, dryRun: Bool = false, log: ((String) -> Void)? = nil,
    ) throws -> Report {
        guard let offset = try locate(in: data) else {
            return Report(outcome: .absent, records: [])
        }
        guard let replacement = ARM64Encoder.encodeMovzW(rd: 1, imm16: 0),
              let stock = ARM64Encoder.encodeMovzW(rd: 1, imm16: stockChipset)
        else { throw PatcherError.patchVerificationFailed("cannot encode bluetoothd chipset constant") }
        guard let text = MachOParser.parseSections(from: data)["__TEXT,__text"] else {
            throw PatcherError.patchSiteNotFound("bluetoothd has no __TEXT,__text")
        }
        let decoder = ARM64Disassembler()
        guard let decoded = decoder.disassembleOne(replacement, at: 0),
              decoded.mnemonic == "mov", decoded.detail?.operands.count == 2,
              decoded.detail?.operands[0].reg.name == "w1", decoded.detail?.operands[1].imm == 0
        else { throw PatcherError.patchVerificationFailed("invalid bluetoothd chipset replacement") }

        var output = Data(data)
        let current = output.subdata(in: offset..<offset + 4)
        if current == replacement {
            let stale = try CustomFirmwareMachOCodeSignature.reattest(
                &output, modifiedOffsets: [offset], dryRun: true,
            )
            guard stale.isEmpty else {
                throw PatcherError.patchVerificationFailed("bluetoothd has stale code-page hashes")
            }
            log?("  [.] bluetoothd chipset already constructs 0")
            return Report(outcome: .alreadyPatched, records: [])
        }
        guard current == stock else {
            throw PatcherError.patchSiteNotFound("unexpected bluetoothd chipset word")
        }

        let address = text.address + UInt64(offset) - UInt64(text.fileOffset)
        let record = PatchRecord(
            patchID: patchID, component: "bluetoothd", fileOffset: offset,
            virtualAddress: address, originalBytes: current, patchedBytes: replacement,
            beforeDisasm: "mov w1, #0x1770", afterDisasm: "mov w1, #0",
            description: "Construct the virtual-machine chipset as 0 for the raw-HCI transport",
        )
        output.replaceSubrange(offset..<offset + 4, with: replacement)
        let slots = try CustomFirmwareMachOCodeSignature.reattest(&output, modifiedOffsets: [offset])
        guard !slots.isEmpty, try locate(in: output) != nil else {
            throw PatcherError.patchVerificationFailed("bluetoothd write did not re-attest a code page")
        }
        log?("  [+] bluetoothd 0x\(String(offset, radix: 16)): mov w1, #0x1770 -> mov w1, #0")
        for slot in slots { log?("      [+] re-attest: \(slot)") }
        if !dryRun { data = output }
        return Report(outcome: dryRun ? .wouldPatch : .patched, records: [record])
    }

    // MARK: - Instruction shape

    /// nil when no site exists, the file offset of the site (instruction 2 of the
    /// run) when there is exactly one pre-patch or post-patch run, and a throw for
    /// anything else.
    static func locate(in data: Data) throws -> Int? {
        guard let text = MachOParser.parseSections(from: data)["__TEXT,__text"],
              text.size <= UInt64(data.count), UInt64(text.fileOffset) <= UInt64(data.count) - text.size
        else { throw PatcherError.patchSiteNotFound("not a Mach-O with a __TEXT,__text section") }
        let body = data.subdata(in: Int(text.fileOffset)..<Int(text.fileOffset) + Int(text.size))
        let code = ARM64Disassembler().disassemble(body, at: text.address)

        func movW1(_ instruction: ARM64Instruction, _ value: UInt16) -> Bool {
            guard instruction.isDecoded, ["mov", "movz"].contains(instruction.mnemonic),
                  let operands = instruction.detail?.operands, operands.count == 2,
                  operands[0].type == .register, operands[0].reg.name == "w1",
                  operands[1].type == .immediate else { return false }
            return operands[1].imm == Int64(value)
        }
        func callTarget(_ instruction: ARM64Instruction) -> Int64? {
            guard instruction.isDecoded, instruction.mnemonic == "bl",
                  let operands = instruction.detail?.operands, operands.count == 1,
                  operands[0].type == .immediate else { return nil }
            return operands[0].imm
        }

        var sisterTargets = Set<Int64>()
        for i in code.indices.dropFirst() where movW1(code[i - 1], sisterChipset) {
            if let target = callTarget(code[i]) { sisterTargets.insert(target) }
        }

        var pre: [Int] = [], post: [Int] = []
        for i in code.indices where i + 4 < code.count {
            let run = code[i...i + 4]
            guard zip(run, run.dropFirst()).allSatisfy({ $1.address == $0.address + 4 }),
                  let move = code[i].detail?.operands, code[i].mnemonic == "mov", code[i].isDecoded,
                  move.count == 2, move[0].type == .register, move[1].type == .register,
                  move[0].reg.name?.hasPrefix("x") == true, move[0].reg.name != "x0", move[1].reg.name == "x0",
                  let target = callTarget(code[i + 2]), sisterTargets.contains(target),
                  code[i + 3].isDecoded, code[i + 3].mnemonic == "adrp",
                  let page = code[i + 3].detail?.operands, page.count == 2, page[0].type == .register,
                  code[i + 4].isDecoded, code[i + 4].mnemonic == "str",
                  let store = code[i + 4].detail?.operands, store.count == 2,
                  store[0].type == .register, store[0].reg.name == move[0].reg.name,
                  store[1].type == .memory, store[1].mem.base.name == page[0].reg.name
            else { continue }
            let site = Int(text.fileOffset) + Int(code[i + 1].address - text.address)
            if movW1(code[i + 1], stockChipset) { pre.append(site) }
            else if movW1(code[i + 1], 0) { post.append(site) }
        }
        switch (pre.count, post.count) {
        case (1, 0): return pre[0]
        case (0, 1): return post[0]
        case (0, 0): return nil
        default: throw PatcherError.patchSiteNotFound("ambiguous bluetoothd chipset construction")
        }
    }
}
