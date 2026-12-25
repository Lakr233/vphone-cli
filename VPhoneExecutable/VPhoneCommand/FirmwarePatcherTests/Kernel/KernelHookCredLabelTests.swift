// KernelHookCredLabelTests.swift — Tests for `kernel-boot-hook_cred_label`: what the cave does, and when nothing is written.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("kernel-boot-hook_cred_label")
struct KernelHookCredLabelTests {
    static func patcher(_ image: Data) -> KernelCustomFirmwarePatcher {
        let patcher = KernelCustomFirmwarePatcher(data: image, verbose: false)
        patcher.parseMachO()
        patcher.buildADRPIndex()
        patcher.buildBLIndex()
        patcher.buildSymbolTable()
        return patcher
    }

    // MARK: - What the Cave Does

    /// The process flags, the credential and the attributes of one kernel.
    struct Fields {
        var processFlags: UInt64
        var credentialUID: UInt64 = 0x18
        var credentialGID: UInt64 = 0x28
        var attributeUID: UInt64 = 0x44
        var attributeGID: UInt64 = 0x48
        var attributeMode: UInt64 = 0x4C
    }

    struct Exec: CustomTestStringConvertible {
        var mode: UInt64
        var error: UInt64 = 0
        var hasVnode = true
        /// What vnode_getattr leaves in the half of x0 that is not its result.
        var upperHalf: UInt64 = 0

        var testDescription: String {
            "mode \(String(mode, radix: 8)), error \(error)\(hasVnode ? "" : ", no vnode")"
        }
    }

    static let execs = [
        Exec(mode: 0o104755), Exec(mode: 0o102755), Exec(mode: 0o106755), Exec(mode: 0o100755),
        Exec(mode: 0o104755, error: 2), Exec(mode: 0o104755, hasVnode: false),
    ]

    /// Applies the patch and runs its cave once for every kind of exec.
    static func check(_ kernel: SyntheticKernel, _ fields: Fields, _ execs: [Exec] = execs, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let (image, places) = try kernel.image()
        let patcher = patcher(image)
        try #require(patcher.patchHookCredLabelUpdateExecve(), sourceLocation: sourceLocation)
        try #require(patcher.patches.count == 2, sourceLocation: sourceLocation)
        let cave = try #require(patcher.patches.first { $0.patchID == "kernel-boot-hook_cred_label.c23_cave" }, sourceLocation: sourceLocation)
        let entry = try #require(places["operations"]) + 18 * 8

        // The hook's pointer keeps its signature and leads to the cave.
        let old = image.loadLE(UInt64.self, at: entry), new = patcher.buffer.readU64(at: entry)
        #expect(new >> 32 == old >> 32, sourceLocation: sourceLocation)
        #expect(Int(new & 0xFFFF_FFFF) == cave.fileOffset, sourceLocation: sourceLocation)

        for exec in execs {
            try run(exec, cave: cave, places: places, fields: fields, sourceLocation: sourceLocation)
        }
    }

    static func run(
        _ exec: Exec, cave: PatchRecord, places: [String: Int], fields: Fields, sourceLocation: SourceLocation,
    ) throws {
        let credential: UInt64 = 0xFFFF_FE10_0000_1000, process: UInt64 = 0xFFFF_FE20_0000_2000
        let vnode: UInt64 = exec.hasVnode ? 0xFFFF_FE30_0000_3000 : 0, context: UInt64 = 0xFFFF_FE50_0000_4000
        let owner: UInt64 = 501, group: UInt64 = 20, flags: UInt64 = 0x4004
        let context_current = places["vfs_context_current"], getattr = places["vnode_getattr"]

        var runner = KernelCaveRunner()
        runner.x[1] = credential
        runner.x[2] = process
        runner.x[3] = vnode
        runner.write(flags, to: process + fields.processFlags, bytes: 4)
        let before = runner
        let end = try runner.run(cave.patchedBytes, at: cave.fileOffset) { state, target in
            switch target {
            case context_current:
                state.x[0] = context
            case getattr, getattr.map({ $0 + 4 }):
                #expect(state.x[0] == vnode && state.x[2] == context, "\(exec)", sourceLocation: sourceLocation)
                let attributes = state.x[1]
                #expect(attributes >= state.sp && attributes + 0x1C8 <= before.sp, "vnode_attr outside the frame", sourceLocation: sourceLocation)
                #expect(state.read(attributes, bytes: 8) == 0, "va_supported", sourceLocation: sourceLocation)
                #expect(state.read(attributes + 8, bytes: 8) & 0x380 == 0x380, "va_active", sourceLocation: sourceLocation)
                #expect(state.read(attributes + 0x10, bytes: 4) == 0, "va_vaflags", sourceLocation: sourceLocation)
                if exec.error == 0 {
                    state.write(owner, to: attributes + fields.attributeUID, bytes: 4)
                    state.write(group, to: attributes + fields.attributeGID, bytes: 4)
                    state.write(exec.mode, to: attributes + fields.attributeMode, bytes: 2)
                }
                state.x[0] = exec.upperHalf << 32 | exec.error
            default:
                state.x[0] = 1
            }
        }

        // On to the hook, as if the cave had not been there.
        #expect(end == places["hook"], "\(exec)", sourceLocation: sourceLocation)
        #expect(Array(runner.x[0 ... 7]) == Array(before.x[0 ... 7]), "\(exec)", sourceLocation: sourceLocation)
        #expect(Array(runner.x[18 ... 30]) == Array(before.x[18 ... 30]), "\(exec)", sourceLocation: sourceLocation)
        #expect(runner.sp == before.sp, "\(exec)", sourceLocation: sourceLocation)

        let works = exec.hasVnode && exec.error == 0
        let setsUID = works && exec.mode & 0o4000 != 0, setsGID = works && exec.mode & 0o2000 != 0
        var expected: [UInt64: UInt64] = [:]
        if setsUID {
            expected[credential + fields.credentialUID] = owner
        }
        if setsGID {
            expected[credential + fields.credentialGID] = group
        }
        if setsUID || setsGID {
            expected[process + fields.processFlags] = flags | 0x100
        }
        #expect(runner.written == Set(expected.keys.flatMap { address in (0 ..< 4).map { address + $0 } }), "\(exec)", sourceLocation: sourceLocation)
        for (address, value) in expected {
            #expect(runner.read(address, bytes: 4) == value, "\(exec)", sourceLocation: sourceLocation)
        }
        if exec.hasVnode {
            #expect(runner.calls == [context_current, getattr].compactMap(\.self) || runner.calls == [context_current, getattr.map { $0 + 4 }].compactMap(\.self),
                    "\(exec)", sourceLocation: sourceLocation)
        } else {
            #expect(runner.calls.isEmpty, sourceLocation: sourceLocation)
        }
    }

    @Test func `a 26 kernel gets a cave that gives the new credential the file's owner and group`() throws {
        try Self.check(.setID(), Fields(processFlags: 0x454))
    }

    @Test func `only the lower half of what vnode_getattr returns counts`() throws {
        try Self.check(.setID(), Fields(processFlags: 0x454), [Exec(mode: 0o104755, upperHalf: 0x7777), Exec(mode: 0o104755, error: 2, upperHalf: 0x7777)])
    }

    @Test func `the earlier vnode_getattr string of 27 does not change which function is called`() throws {
        var kernel = SyntheticKernel.setID(.init(is27: true))
        try Self.check(kernel, Fields(processFlags: 0x454))
        // And neither does the order of the strings.
        kernel.strings.reverse()
        try Self.check(kernel, Fields(processFlags: 0x454))
    }

    @Test(arguments: [0x444, 0x448, 0x460] as [UInt32]) func `P_SUGID goes to the word this kernel keeps it in`(offset: UInt32) throws {
        try Self.check(.setID(.init(setFlags: offset, clearedFlags: offset)), Fields(processFlags: UInt64(offset)))
    }

    @Test func `the 27 2 kernel has both at once`() throws {
        try Self.check(.setID(.init(setFlags: 0x444, clearedFlags: 0x444, is27: true)), Fields(processFlags: 0x444))
    }

    @Test func `moved credential and attribute fields are followed`() throws {
        var kernel = SyntheticKernel.setID()
        try kernel.replace(in: "exec_handle_sugid", 0xB940_1ACA, with: [.word(0xB940_1ECA)]) // ldr w10, [x22, #0x1c]
        try kernel.replace(in: "exec_handle_sugid", 0x9100_A2CA, with: [.word(0x9100_C2CA)]) // add x10, x22, #0x30
        try kernel.replace(in: "exec_handle_sugid", 0xB940_452B, with: [.word(0xB940_4D2B)]) // ldr w11, [x9, #0x4c]
        try kernel.replace(in: "exec_handle_sugid", 0xB940_4929, with: [.word(0xB940_5129)]) // ldr w9, [x9, #0x50]
        try kernel.replace(in: "exec_handle_sugid", 0x7940_9928, with: [.word(0x7940_A928)]) // ldrh w8, [x9, #0x54]
        try kernel.replace(in: "exec_check_permissions", 0x7940_9AA8, with: [.word(0x7940_AAA8)]) // ldrh w8, [x21, #0x54]
        try Self.check(kernel, Fields(
            processFlags: 0x454, credentialUID: 0x1C, credentialGID: 0x30, attributeUID: 0x4C, attributeGID: 0x50, attributeMode: 0x54,
        ))
    }

    // MARK: - When Nothing Is Written

    /// A kernel that does not show something, or shows it twice.
    struct Gap: CustomTestStringConvertible, Sendable {
        var testDescription: String
        /// What the log has to name; nil when the layout itself is complete.
        var missing: String?
        var is27 = false
        var change: @Sendable (inout SyntheticKernel) throws -> Void

        init(
            _ description: String, missing: String?, is27: Bool = false,
            _ change: @escaping @Sendable (inout SyntheticKernel) throws -> Void,
        ) {
            testDescription = description
            self.missing = missing
            self.is27 = is27
            self.change = change
        }
    }

    static func rename(_ string: String, to content: String, in kernel: inout SyntheticKernel) throws {
        let index = try #require(kernel.strings.firstIndex { $0.name == string })
        kernel.strings[index].content = content
    }

    static func asking(for message: String, calling function: String) -> [SyntheticKernel.Code] {
        [
            .word(ARM64.pacibspU32),
            .call("vfs_context_current"),
            .word(0xAA00_03E2), // mov x2, x0
            .call(function),
            .address(0, message),
            .call("log"),
            .word(ARM64.retabU32),
        ]
    }

    static let gaps: [Gap] = [
        // exec_handle_sugid and proc.p_flag
        Gap("nothing names /dev/null", missing: "exec_handle_sugid: 0") { try rename("/dev/null", to: "/dev/zero", in: &$0) },
        Gap("P_SUGID is set in one word and cleared in another", missing: "clears it in another") { $0 = .setID(.init(setFlags: 0x454, clearedFlags: 0x450)) },
        Gap("two functions name /dev/null", missing: "exec_handle_sugid: 2") {
            $0.function("other", [.word(ARM64.pacibspU32), .address(0, "/dev/null"), .call("lookup"), .word(ARM64.retabU32)])
        },
        Gap("P_SUGID is never set", missing: "sets P_SUGID: not found") { try $0.replace(in: "exec_handle_sugid", 0xB829_3108, with: [.word(ARM64.nopU32)]) },
        Gap("P_SUGID is never cleared", missing: "clears P_SUGID: not found") { try $0.replace(in: "exec_handle_sugid", 0xB829_1109, with: [.word(ARM64.nopU32)]) },
        Gap("P_SUGID is set in two words", missing: "sets P_SUGID: 2") {
            // add x8, x8, #4; ldset w9, w8, [x8] ahead of the real one
            try $0.replace(in: "exec_handle_sugid", 0xDAC1_0230, with: [
                .word(0xDAC1_0230), .to("done") { _, _ in ARM64Encoder.encodeAddImm12(rd: 8, rn: 19, imm12: 0x440) },
                .word(0x5280_2009), .word(0xB829_3108),
            ])
        },
        Gap("p_flag is too far away for the cave", missing: nil) {
            try $0.edit("exec_handle_sugid") { code in
                for (index, word) in code.enumerated().reversed() {
                    // add x8, x8, #1, lsl #12 behind each address of the flags
                    if case .word(0x5280_2009) = word {
                        code.insert(.word(0x9140_0508), at: index)
                    }
                }
            }
        },
        // vfs_context_current
        Gap("the process does not come from vfs_context_current", missing: "vfs_context_current, whose result") {
            try $0.edit("exec_handle_sugid") { $0[$0.firstIndex {
                if case .to("vfs_context_current", _) = $0 {
                    true
                } else {
                    false
                }
            }!] = .word(ARM64.nopU32) }
        },
        Gap("vfs_context_current does not return a field of the thread", missing: "does not return a field of the running thread") {
            try $0.replace(in: "vfs_context_current", 0xAA01_03E0, with: [.word(0x5280_0000)])
        },
        // vnode_attr and ucred
        Gap("the owner is not compared", missing: "VSUID: not found") { try $0.replace(in: "exec_handle_sugid", 0x6B0B_015F, with: [.word(ARM64.nopU32)]) },
        Gap("the group is not compared", missing: "VSGID: not found") { try $0.replace(in: "exec_handle_sugid", 0x6B09_019F, with: [.word(ARM64.nopU32)]) },
        Gap("exec_check_permissions reads the mode somewhere else", missing: "request exec_check_permissions passes") {
            try $0.replace(in: "exec_check_permissions", 0x7940_9AA8, with: [.word(0x7940_9EA8)])
        },
        Gap("exec_check_permissions does not ask for the mode", missing: "without owner, group or mode") {
            try $0.replace(in: "exec_check_permissions", 0xD280_7208, with: [.word(0xD280_3208)]) // mov x8, #0x190
        },
        Gap("the request is not a constant", missing: "is not a constant") {
            try $0.replace(in: "exec_check_permissions", 0xD280_7208, with: [.word(0xF940_0A88)]) // ldr x8, [x20, #0x10]
        },
        Gap("va_supported does not start as zero", missing: "is not a constant", is27: true) {
            $0.literals[0].content[0] = 1
        },
        Gap("the size of vnode_attr is not shown", missing: "size of the two") { try $0.replace(in: "execve", 0xA902_A408, with: [.word(ARM64.nopU32)]) },
        Gap("vnode_attr is larger than the cave's frame", missing: nil) {
            try $0.replace(in: "execve", 0x9114_8009, with: [.to("execve") { _, _ in ARM64Encoder.encodeAddImm12(rd: 9, rn: 0, imm12: 0x358 + 0x388) }])
        },
        // vnode_getattr
        Gap("nothing logs vnode_getattr failed", missing: "vnode_getattr, the call with") { try rename("vnode_getattr failed", to: "vnode_getattr has failed", in: &$0) },
        Gap("two functions log vnode_getattr failed and call different functions", missing: "2 candidates") {
            $0.function("second", asking(for: "vnode_getattr failed", calling: "lookup"))
        },
        Gap("another function that names vnode_getattr calls something else", missing: "does not call the one") {
            $0.strings.append(.init(name: "third", content: "vnode_getattr returned %d"))
            $0.function("third caller", asking(for: "third", calling: "lookup"))
        },
        // the hook
        Gap("the hook gets the credential and the vnode the other way round", missing: "x1, x2 and x3") {
            try $0.replace(in: "mac_cred_label_update_execve", 0xAA15_03E1, with: [.word(0xAA18_03E1)]) // mov x1, x24
            try $0.replace(in: "mac_cred_label_update_execve", 0xAA18_03E3, with: [.word(0xAA15_03E3)]) // mov x3, x21
        },
        Gap("the hook does not get the process", missing: "x1, x2 and x3") {
            try $0.replace(in: "mac_cred_label_update_execve", 0xAA16_03E2, with: [.word(0xAA13_03E2)]) // mov x2, x19
        },
        Gap("the kernel calls another slot", missing: nil) {
            try $0.replace(in: "mac_cred_label_update_execve", 0xF940_4969, with: [.word(0xF940_4D69)]) // ldr x9, [x11, #0x98]
        },
        Gap("the slot is signed for another call", missing: nil) {
            let index = try #require($0.data.firstIndex { $0.name == "operations" })
            $0.data[index].content[18] = .signed("hook", 0xEC78)
        },
        Gap("the block takes no credential", missing: "mac_cred_label_update_execve, which") { try $0.replace(in: "block", 0xAA13_03E1, with: [.word(0xAA00_03E1)]) },
        // room
        Gap("there is no room for the cave", missing: nil) { $0.free = 8 },
    ]

    @Test(arguments: gaps) func `nothing is written when`(gap: Gap) throws {
        var kernel = SyntheticKernel.setID(.init(is27: gap.is27))
        try gap.change(&kernel)
        let (image, _) = try kernel.image()
        let patcher = Self.patcher(image)
        #expect(!patcher.patchHookCredLabelUpdateExecve())
        #expect(patcher.patches.isEmpty)
        #expect(patcher.buffer.data == image)
    }

    @Test(arguments: ["_vnode_getattr", "_vfs_context_current"]) func `a symbol that disagrees stops the patch`(symbol: String) throws {
        let (image, places) = try SyntheticKernel.setID().image()
        let agreeing = Self.patcher(image)
        agreeing.symbols[symbol] = places[String(symbol.dropFirst())]
        #expect(agreeing.patchHookCredLabelUpdateExecve())

        let disagreeing = Self.patcher(image)
        disagreeing.symbols[symbol] = places["lookup"]
        #expect(!disagreeing.patchHookCredLabelUpdateExecve())
        #expect(disagreeing.buffer.data == image)
    }
}
