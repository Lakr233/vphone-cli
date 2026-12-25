import Foundation
import VPhonePatchKit

/// The visionOS migrator can start before its progress window can obtain a
/// Metal device. Bypass only construction of that window: the stock path taken
/// when there is no plug-in to run leaves the window's incident empty, and what
/// follows runs the collected migration jobs either way.
///
/// The migrator says which path is which in its own log, so its two messages
/// anchor the branch, not the release the program came with.
public enum CustomFirmwareVisionOSMigrationProgress {
    static let withoutWindowMessage = "No plugins. Not showing the migration progress window."
    static let withWindowMessage = "Showing migration progress window"

    public enum Outcome: String, Sendable { case patched, wouldPatch, alreadyPatched }

    struct Site {
        let branch: UInt64
        let fileOffset: Int
        /// The store that leaves the window's incident empty.
        let withoutWindow: UInt64
        let alreadyPatched: Bool
    }

    @discardableResult
    public static func patch(at url: URL, dryRun: Bool = false, log: ((String) -> Void)? = nil) throws -> Outcome {
        var data = try Data(contentsOfFileToRewrite: url)
        let outcome = try patch(&data, dryRun: dryRun, log: log)
        if outcome == .patched { try data.write(to: url) }
        return outcome
    }

    /// Changes the caller's bytes only after the whole change is verified.
    @discardableResult
    static func patch(_ data: inout Data, dryRun: Bool = false, log: ((String) -> Void)? = nil) throws -> Outcome {
        var output = Data(data)
        let site = try locate(in: output)
        try CustomFirmwareVisionOSFramePacing.validateSignature(in: output, covering: site.fileOffset)
        if site.alreadyPatched {
            let stale = try CustomFirmwareMachOCodeSignature.reattest(
                &output, modifiedOffsets: [site.fileOffset], dryRun: true,
            )
            guard stale.isEmpty else {
                throw PatcherError.patchVerificationFailed("the migration progress branch has a stale code-page hash")
            }
            log?("  [.] visionOS migration already skips the progress window")
            return .alreadyPatched
        }

        guard let from = Int(exactly: site.branch), let to = Int(exactly: site.withoutWindow),
              let replacement = ARM64Encoder.encodeB(from: from, to: to) else {
            throw PatcherError.patchVerificationFailed("cannot encode windowless migration branch")
        }
        output.replaceSubrange(site.fileOffset..<site.fileOffset + 4, with: replacement)
        let slots = try CustomFirmwareMachOCodeSignature.reattest(&output, modifiedOffsets: [site.fileOffset])
        guard !slots.isEmpty, try locate(in: output).alreadyPatched else {
            throw PatcherError.patchVerificationFailed("migration progress code page was not re-attested")
        }
        log?("  [+] visionOS migration will run the collected jobs without opening the progress window")
        guard !dryRun else { return .wouldPatch }
        data = output
        return .patched
    }

    // MARK: - In-image anchors

    static func locate(in data: Data) throws -> Site {
        let sections = MachOParser.parseSections(from: data)
        guard let text = sections["__TEXT,__text"], text.address % 4 == 0,
              text.size <= UInt64(data.count), UInt64(text.fileOffset) <= UInt64(data.count) - text.size
        else { throw PatcherError.invalidFormat("datamigrator text section") }
        let base = Int(text.fileOffset)
        let code = ARM64Disassembler().disassemble(data.subdata(in: base..<base + Int(text.size)), at: text.address)

        let without = try constantString(withoutWindowMessage, in: data, sections: sections)
        let with = try constantString(withWindowMessage, in: data, sections: sections)
        func references(to address: UInt64) -> [Int] {
            code.indices.dropLast().filter { index in
                guard code[index].mnemonic == "adrp", code[index + 1].mnemonic == "add",
                      let page = code[index].detail?.operands, page.count == 2,
                      let low = code[index + 1].detail?.operands, low.count == 3, low[2].type == .immediate,
                      low[1].reg == page[0].reg
                else { return false }
                return UInt64(bitPattern: page[1].imm &+ low[2].imm) == address
            }
        }
        let withoutLogs = references(to: without), withLogs = references(to: with)
        guard withoutLogs.count == 1, let start = withoutLogs.first, withLogs.count == 1, let shown = withLogs.first else {
            throw PatcherError.patchSiteNotFound(
                "the migration progress messages are logged \(withoutLogs.count) and \(withLogs.count) times, expected once each",
            )
        }

        // The path without a window: log, leave the incident empty, go on.
        guard let end = code[start...].prefix(12).firstIndex(where: { $0.mnemonic == "b" }), end - start >= 4,
              let slot = stackSlot(code[end - 1], storing: "xzr"),
              code[start..<end].filter({ $0.mnemonic == "bl" }).count == 1
        else { throw PatcherError.patchSiteNotFound("the migration path without a progress window has another shape") }
        let empty = code[end - 1].address

        // Everything between the branch and that path is about the window.
        let branches = code[..<start].indices.filter { index in
            let instruction = code[index]
            guard let last = instruction.detail?.operands.last, last.type == .immediate else { return false }
            switch instruction.mnemonic {
            case "cbz":
                return instruction.detail?.operands.first?.reg.name == "x0" && UInt64(bitPattern: last.imm) == code[start].address
            case "b":
                return UInt64(bitPattern: last.imm) == empty
            default:
                return false
            }
        }
        guard branches.count == 1, let branch = branches.first, branch < shown,
              code[branch..<start].contains(where: { stackSlot($0, storing: "x0") == slot })
        else { throw PatcherError.patchSiteNotFound("unique visionOS migration progress branch") }
        return Site(
            branch: code[branch].address,
            fileOffset: base + Int(code[branch].address - text.address),
            withoutWindow: empty,
            alreadyPatched: code[branch].mnemonic == "b",
        )
    }

    /// The stack offset `str <register>, [sp, #offset]` writes.
    private static func stackSlot(_ instruction: ARM64Instruction, storing register: String) -> Int32? {
        guard instruction.mnemonic == "str", let detail = instruction.detail, !detail.writeback,
              detail.operands.count == 2, detail.operands[0].reg.name == register,
              detail.operands[1].type == .memory, detail.operands[1].mem.base.name == "sp",
              detail.operands[1].mem.index == .invalid
        else { return nil }
        return detail.operands[1].mem.disp
    }

    /// The address of the one CFString constant that holds `text`. Its
    /// character pointer is a rebase, which holds the target or its distance
    /// from the image's base, by the format of the image's fixups.
    static func constantString(_ text: String, in data: Data, sections: [String: MachOSectionInfo]) throws -> UInt64 {
        func bytes(_ section: MachOSectionInfo) throws -> Data {
            guard section.size <= UInt64(data.count), UInt64(section.fileOffset) <= UInt64(data.count) - section.size
            else { throw PatcherError.invalidFormat("datamigrator string section") }
            return data.subdata(in: Int(section.fileOffset)..<Int(section.fileOffset) + Int(section.size))
        }
        guard let characters = sections["__TEXT,__cstring"], characters.address >= UInt64(characters.fileOffset) else {
            throw PatcherError.patchSiteNotFound("datamigrator has no C strings")
        }
        let strings = try bytes(characters)
        let needle = Data(text.utf8) + [0]
        guard let match = strings.range(of: needle), match.lowerBound == 0 || strings[match.lowerBound - 1] == 0 else {
            throw PatcherError.patchSiteNotFound("datamigrator does not log \"\(text)\"")
        }
        let target = characters.address + UInt64(match.lowerBound)
        let imageBase = characters.address - UInt64(characters.fileOffset)

        var found: [UInt64] = []
        for (name, section) in sections where name.hasSuffix(",__cfstring") {
            let records = try bytes(section)
            for offset in stride(from: 0, to: records.count - records.count % 32, by: 32) {
                let pointer = records.loadLE(UInt64.self, at: offset + 16)
                guard records.loadLE(UInt64.self, at: offset + 24) == UInt64(text.utf8.count),
                      pointer >> 62 == 0 else { continue }
                let value = pointer & (1 << 43 - 1)
                if value == target || value == target - imageBase { found.append(section.address + UInt64(offset)) }
            }
        }
        guard found.count == 1, let address = found.first else {
            throw PatcherError.patchSiteNotFound("datamigrator has \(found.count) constants for \"\(text)\"")
        }
        return address
    }
}
