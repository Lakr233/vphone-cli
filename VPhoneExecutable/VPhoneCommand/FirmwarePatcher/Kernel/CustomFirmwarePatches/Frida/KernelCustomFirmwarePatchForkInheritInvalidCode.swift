// KernelCustomFirmwarePatchForkInheritInvalidCode.swift — optional Frida
// fork-after-instrumentation support.
//
// Declared as `kernel-exp-frida_fork_inherit_invalid_code`, off in `standard`.
//
// Frida rewrites code the way a debugger does: vm_protect(VM_PROT_COPY), write,
// re-protect executable. vm_map_protect then calls vm_map_entry_cs_associate
// with vmkf_remap_prot_copy, which registers the range with the code-signing
// monitor as a debug region and marks the entry `vme_xnu_user_debug` and
// `csm_associated`. That association is what lets the process run the page.
// vm_map_fork copies each entry with both bits cleared (non-macOS
// vm_map_entry_copy_csm_assoc), and TXM's fork hook does nothing, so a fork
// child has no debug region: its first execute fault re-validates the page in
// the VM, finds it tainted and kills it with CODESIGNING "Invalid Page".
//
// The child's entry is associated anyway, as ordinary signed code:
// vm_map_store_entry_link calls vm_map_entry_cs_associate(map, entry, flags)
// with the flags it was given, NONE in fork. The monitor refuses a modified
// page, and the failure path strips VM_PROT_EXECUTE from both protections, so
// the child sees the page r--/rw-. This patch hooks the one link call
// vm_map_fork's share and fast-copy paths make and changes only its flags:
// when the parent's entry was a debug entry and the parent (the current task)
// holds `com.apple.private.cs.debugger`, the link passes
// vmkf_remap_prot_copy, so the association takes the debug-region path —
// exactly what the parent's own vm_protect(VM_PROT_COPY) did. The child gets
// the same per-region permission the parent had, and nothing else: no
// CS_DEBUGGED, no CS_KILL change, no other region. Exec and posix_spawn never
// run vm_map_fork; an unentitled parent's child is copied as today.
// Reveal + validation: Research/KernelCustomFirmwarePatches/patch_fork_inherit_invalid_code.md.

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    /// The entitlement a parent must hold for its fork children to inherit
    /// its debug-region association of rewritten code pages. It is Apple's
    /// own debugger key, the one TXM's debugger gate asks for; vphone adds
    /// no entitlement of its own.
    static let forkInheritInvalidCodeEntitlement = "com.apple.private.cs.debugger"

    private static let forkInheritInvalidCodeID = "kernel-exp-frida_fork_inherit_invalid_code"
    /// posix_spawn asks for it with IOTaskHasEntitlement on every cloudOS 26 and 27
    /// kernel. thread_set_state, which this used to go by, has the check inlined
    /// up to cloudOS 26.2.
    private static let coalitionSpawnEntitlement = "com.apple.private.coalition-spawn"
    /// Panics of vm_map_fork: of a kernel map, or up to cloudOS 26.3 its name in the
    /// format of another.
    private static let vmMapForkStrings = ["vm_map_fork(%p): attempting to fork from a kernel map @%s:%d", "vm_map_fork"]

    @discardableResult
    func patchForkInheritInvalidCode() -> Bool {
        log("\n[FRIDA] fork: an entitled parent's debug regions are re-associated in the child")

        guard let fork = Self.vmMapForkStrings.lazy.compactMap({ self.functionReferencing($0) }).first else {
            log("  [-] vm_map_fork not recovered from its panics; failing closed")
            return false
        }
        guard let layout = readVmMapEntryLayout() else { return false }
        guard let site = findForkEntryLink(in: fork, layout) else {
            log("  [-] vm_map_fork: no unique share/fast-copy entry link with a callee-saved old entry; failing closed")
            return false
        }
        guard let hasEntitlement = findIOTaskHasEntitlement() else {
            log("  [-] IOTaskHasEntitlement not recovered from posix_spawn's coalition check; failing closed")
            return false
        }
        log("  [+] vm_map_fork at 0x\(String(fork, radix: 16)), link hook at 0x\(String(site.call, radix: 16)) (old entry x\(site.oldEntry))")
        log("  [+] vm_map_entry_cs_associate at 0x\(String(layout.associate, radix: 16)) with flags 0x\(String(layout.remapProtCopy, radix: 16)), debug bit \(layout.userDebug)")
        log("  [+] IOTaskHasEntitlement at 0x\(String(hasEntitlement, radix: 16))")

        let entitlement = Array(Self.forkInheritInvalidCodeEntitlement.utf8) + [0]
        let caveSize = Self.forkInheritCaveWords * 4 + (entitlement.count + 3) / 4 * 4
        guard let cave = findCodeCave(size: caveSize) else {
            log("  [-] no executable code cave of \(caveSize) bytes")
            return false
        }
        guard let caveData = buildForkInheritCave(
            at: cave,
            link: site.callee,
            linkFlags: site.flags,
            flagsArgument: site.flagsArgument,
            oldEntry: site.oldEntry,
            layout: layout,
            hasEntitlement: hasEntitlement,
            entitlement: entitlement,
        ) else {
            log("  [-] cave assembly or Capstone round-trip failed")
            return false
        }
        guard let hook = ARM64Encoder.encodeBL(from: site.call, to: cave),
              let check = disasm.disassembleOne(hook, at: UInt64(site.call)),
              check.mnemonic == "bl", check.detail?.operands.first?.imm == Int64(cave)
        else {
            log("  [-] cannot encode the branch from vm_map_fork to the cave")
            return false
        }

        emit(
            cave,
            caveData,
            patchID: Self.forkInheritInvalidCodeID + ".cave",
            virtualAddress: fileOffsetToVA(cave),
            description: "fork cave: old entry debug && IOTaskHasEntitlement(NULL, \(Self.forkInheritInvalidCodeEntitlement)) ? link with remap_prot_copy added : link [frida]",
        )
        emit(
            site.call,
            hook,
            patchID: Self.forkInheritInvalidCodeID + ".hook",
            virtualAddress: fileOffsetToVA(site.call),
            description: "bl 0x\(String(site.callee, radix: 16)) -> bl cave 0x\(String(cave, radix: 16)) [vm_map_fork entry link, frida]",
        )
        return true
    }

    // MARK: - Semantic matchers

    private func moveRegister(_ insn: ARM64Instruction) -> (rd: ARM64Register, rm: ARM64Register)? {
        guard insn.mnemonic == "mov", let o = insn.detail?.operands, o.count == 2,
              o[0].type == .register, o[1].type == .register
        else { return nil }
        return (o[0].reg, o[1].reg)
    }

    /// vm_map_fork's link of a shared or quickly copied entry:
    ///
    ///     mov x0, xMap ; mov x1, xNew ; mov x2, #0 ; mov x3, #0 ; mov x4, #flags
    ///     bl  vm_map_store_entry_link
    ///
    /// The flags are none up to cloudOS 26.4 beta, and one bit of their own from
    /// 26.4 on, which the cave keeps. Up to 26.3 the entry is the third argument
    /// and the flags are the fourth and fifth, so the places of both are read from
    /// what the link passes to `vm_map_entry_cs_associate`.
    ///
    /// The old entry is the register R of the inlined vm_map_entry_copy's
    /// "inherit permanent" step: `ldr wA, [R, #word] ; and wA, wA, #permanent`
    /// followed by a store of the merged word to `[xNew, #word]`. A second link
    /// site may share the callee; that slow-copy loop links a copy entry, so the
    /// right one is where x1 is the new entry and differs from R. R must be
    /// callee-saved and outside the cave's own x19…x23 (x24…x28).
    private func findForkEntryLink(
        in fork: Int, _ layout: KernelVmMapEntryLayout,
    ) -> (call: Int, callee: Int, oldEntry: UInt32, flagsArgument: UInt32, flags: UInt64)? {
        let end = findFuncEnd(fork, maxSize: 0x2000)
        let count = (end - fork) / 4
        let w = disasm.disassemble(in: buffer.data, at: fork, count: count)
        guard w.count == count else { return nil }
        func ops(_ i: Int) -> [ARM64Operand] { w[i].detail?.operands ?? [] }
        func flagsMem(_ i: Int) -> ARM64Register? {
            guard let m = ops(i).last, m.type == .memory, m.mem.index == .invalid,
                  m.mem.disp == layout.flagsOffset
            else { return nil }
            return m.mem.base
        }

        // The inherit-permanent step: old entry R, new entry N.
        var pairs = Set<[UInt32]>()
        for i in 0 ..< max(0, count - 9) where w[i].mnemonic == "ldr" {
            guard let old = flagsMem(i), w[i + 1].mnemonic == "and",
                  ops(i + 1).count == 3, ops(i + 1)[2].type == .immediate,
                  ops(i + 1)[2].imm.nonzeroBitCount == 1, ops(i + 1)[2].imm & Int64(layout.associatedBits) != 0,
                  let store = (i + 2 ... i + 8).first(where: { w[$0].mnemonic == "str" && flagsMem($0) != nil }),
                  let new = flagsMem(store), new != old,
                  let rOld = registerNumber(old), let rNew = registerNumber(new)
            else { continue }
            pairs.insert([rOld, rNew])
        }
        guard pairs.count == 1, let pair = pairs.first else { return nil }
        let (oldEntry, newEntry) = (pair[0], pair[1])
        guard (24 ... 28).contains(oldEntry) else { return nil }

        var arguments: [Int: (entry: Int, flags: Int)?] = [:]
        var sites: [(call: Int, callee: Int, flagsArgument: Int, flags: UInt64)] = []
        for i in 5 ..< count where w[i].mnemonic == "bl" {
            guard let callee = decodeBL(at: fork + i * 4), jbIsInCodeRange(callee) else { continue }
            // The last write of an argument register in the five instructions before.
            func last(_ argument: Int) -> ARM64Instruction? {
                w[(i - 5) ..< i].last { insn in
                    insn.detail?.operands.first.map { $0.type == .register && ($0.reg == .x(argument) || $0.reg == .w(argument)) } == true
                }
            }
            guard last(0) != nil, last(4) != nil else { continue }
            if arguments[callee] == nil {
                arguments[callee] = .some(linkArguments(callee, layout.associate))
            }
            guard case let (entry, flags)?? = arguments[callee],
                  let entryMove = last(entry).flatMap(moveRegister), registerNumber(entryMove.rm) == newEntry,
                  let flagsMove = last(flags),
                  let value = moveImmediate(flagsMove, to: .x(flags)) ?? moveImmediate(flagsMove, to: .w(flags))
            else { continue }
            sites.append((fork + i * 4, callee, flags, UInt64(bitPattern: value)))
        }
        guard sites.count == 1, let site = sites.first else { return nil }
        return (site.call, site.callee, oldEntry, UInt32(site.flagsArgument), site.flags)
    }

    /// Which arguments the function at `link` hands on as the entry and the flags
    /// of `vm_map_entry_cs_associate`, which it calls or ends in.
    private func linkArguments(_ link: Int, _ associate: Int) -> (entry: Int, flags: Int)? {
        // The argument each callee-saved register holds, and x1 and x2 of the next call.
        var kept: [ARM64Register: Int] = [:]
        var passed: [ARM64Register: Int] = [:]
        for off in stride(from: link, to: findFuncEnd(link, maxSize: 0x1000), by: 4) {
            guard let insn = disasAt(off) else { return nil }
            if let move = moveRegister(insn) {
                if move.rd == .x(1) || move.rd == .x(2) {
                    passed[move.rd] = kept[move.rm]
                } else if let argument = (0 ... 4).first(where: { move.rm == .x($0) }), kept[move.rd] == nil,
                          registerNumber(move.rd).map({ $0 >= 19 }) == true
                {
                    kept[move.rd] = argument
                }
            } else if insn.mnemonic == "bl" || insn.mnemonic == "b" {
                if (insn.mnemonic == "bl" ? decodeBL(at: off) : jbDecodeBBranch(at: off)) == associate,
                   let entry = passed[.x(1)], let flags = passed[.x(2)], entry != flags
                {
                    return (entry, flags)
                }
                if insn.mnemonic == "bl" { passed = [:] }
            }
        }
        return nil
    }

    private func registerNumber(_ reg: ARM64Register) -> UInt32? {
        guard let name = reg.name, name.count > 1, let kind = name.first, "wx".contains(kind),
              let value = UInt32(name.dropFirst()), value < 31
        else { return nil }
        return value
    }

    /// `IOTaskHasEntitlement(task, name)`: the call every reference to the
    /// coalition-spawn entitlement string feeds (string in x1, the second
    /// argument). The cave passes a NULL task, which the function resolves to
    /// the current task (iokit/bsddev/IOKitBSDInit.cpp); its entry must show
    /// that: `cbnz x0` then `mrs x0, tpidr_el1`.
    private func findIOTaskHasEntitlement() -> Int? {
        guard let strOff = buffer.findString(Self.coalitionSpawnEntitlement) else { return nil }
        let refs = findStringRefs(strOff)
        guard !refs.isEmpty else { return nil }
        var targets = Set<Int>()
        for ref in refs {
            guard ARM64Inst.rd(buffer.readU32(at: ref.addOff)) == 1 else { return nil }
            var target: Int?
            for off in stride(from: ref.addOff + 4, through: ref.addOff + 16, by: 4) {
                if let t = decodeBL(at: off) { target = t; break }
            }
            guard let target else { return nil }
            targets.insert(target)
        }
        guard targets.count == 1, let fn = targets.first, fn + 8 * 4 <= buffer.count else { return nil }
        let head = disasm.disassemble(in: buffer.data, at: fn, count: 8)
        guard head.count == 8, head[0].mnemonic == "pacibsp",
              let cbnz = head.firstIndex(where: { $0.mnemonic == "cbnz" && $0.detail?.operands.first?.reg == .x(0) }),
              (cbnz + 1 ..< 8).contains(where: { buffer.readU32(at: fn + $0 * 4) == ARM64.mrs_x0_tpidr_el1 })
        else { return nil }
        return fn
    }

    // MARK: - Cave

    private static let forkInheritCaveWords = 35
    private static let forkInheritCaveShape = [
        "pacibsp", "sub", "stp", "stp", "stp", "str", "mov", "mov", "mov", "mov",
        "mov", "mov", "ldr", "tbz", "mov", "adrp", "add", "bl", "cbz", "movk",
        "mov", "mov", "mov", "mov", "mov", "bl", "ldr", "ldr", "ldr", "ldr",
        "ldr", "ldr", "ldr", "add", "retab",
    ]

    /// The cave vm_map_fork calls in place of
    /// `vm_map_store_entry_link(map, entry, 0, 0, flags)`, here with the flags in
    /// x4 (`flagsArgument`). The link associates
    /// the entry with the code-signing monitor using `flags`; the cave only adds
    /// one bit to that argument:
    ///
    ///       pacibsp
    ///       sub  sp, sp, #0x40
    ///       stp  x29, x30, [sp] ; stp x19, x20, [sp, #0x10] ; stp x21, x22, [sp, #0x20]
    ///       str  x23, [sp, #0x30]
    ///       mov  x29, sp
    ///       mov  x19…x23, x0…x4             ; the link's arguments
    ///       ldr  w8, [xOLD, #word]          ; the parent's entry (callee-saved in vm_map_fork)
    ///       tbz  w8, #debug, link           ; not a debug region in the parent
    ///       mov  x0, #0                     ; NULL task: the current (parent) task
    ///       adrp x1, entitlement ; add x1, x1, #lo12
    ///       bl   IOTaskHasEntitlement
    ///       cbz  w0, link
    ///       movk x23, #flag, lsl #lane      ; vmkf_remap_prot_copy, as vm_map_protect passes it
    /// link: mov  x0…x4, x19…x23
    ///       bl   vm_map_store_entry_link    ; its result stays in x0
    ///       ldr  x29, x30, x19…x23 from the frame
    ///       add  sp, sp, #0x40
    ///       retab
    ///       <entitlement string, NUL, padded to a word>
    private func buildForkInheritCave(
        at cave: Int,
        link: Int,
        linkFlags: UInt64,
        flagsArgument: UInt32,
        oldEntry: UInt32,
        layout: KernelVmMapEntryLayout,
        hasEntitlement: Int,
        entitlement: [UInt8],
    ) -> Data? {
        guard (24 ... 28).contains(oldEntry), flagsArgument <= 4 else { return nil }
        let frame: UInt32 = 0x40
        let strOff = cave + Self.forkInheritCaveWords * 4
        guard let caveVA = fileOffsetToVA(cave), let strVA = fileOffsetToVA(strOff) else { return nil }
        // The flag is one bit; it goes into the original flags with one movk, so
        // nothing of those may be in its lane.
        let flags = layout.remapProtCopy
        guard flags.nonzeroBitCount == 1 else { return nil }
        let bit = flags.trailingZeroBitCount
        let lane = UInt32(bit / 16 * 16)
        let laneValue = UInt16(truncatingIfNeeded: flags >> UInt64(lane))
        guard linkFlags >> UInt64(lane) & 0xFFFF == 0 else { return nil }
        func pc(_ i: Int) -> Int { cave + i * 4 }
        let call = 20
        var words: [Data?] = [
            ARM64.pacibsp,
            ARM64Encoder.encodeSubImm12(rd: 31, rn: 31, imm12: frame),
            ARM64Encoder.encodeStpX(rt1: 29, rt2: 30, rn: 31, offset: 0),
            ARM64Encoder.encodeStpX(rt1: 19, rt2: 20, rn: 31, offset: 0x10),
            ARM64Encoder.encodeStpX(rt1: 21, rt2: 22, rn: 31, offset: 0x20),
            ARM64Encoder.encodeStrXUnsignedOffset(rt: 23, rn: 31, offset: 0x30),
            ARM64Encoder.encodeAddImm12(rd: 29, rn: 31, imm12: 0),
        ]
        for k: UInt32 in 0 ... 4 {
            words.append(ARM64Encoder.encodeMovX(rd: 19 + k, rm: k))
        }
        words += [
            ARM64Encoder.encodeLdrWUnsignedOffset(rt: 8, rn: oldEntry, offset: UInt32(layout.flagsOffset)),
            ARM64Encoder.encodeTestBitBranch(nonzero: false, register: 8, bit: layout.userDebug, from: pc(13), to: pc(call)),
            ARM64.movX0_0,
            ARM64Encoder.encodeADRP(rd: 1, pc: caveVA + 15 * 4, target: strVA),
            ARM64Encoder.encodeAddImm12(rd: 1, rn: 1, imm12: UInt32(strVA & 0xFFF)),
            ARM64Encoder.encodeBL(from: pc(17), to: hasEntitlement),
            ARM64Encoder.encodeCompareBranch(nonzero: false, register: 0, from: pc(18), to: pc(call)),
            ARM64Encoder.encodeMovkX(rd: 19 + flagsArgument, imm16: laneValue, shift: lane),
        ]
        for k: UInt32 in 0 ... 4 {
            words.append(ARM64Encoder.encodeMovX(rd: k, rm: 19 + k))
        }
        words.append(ARM64Encoder.encodeBL(from: pc(25), to: link))
        for (rt, offset): (UInt32, UInt32) in [(29, 0), (30, 8), (19, 0x10), (20, 0x18), (21, 0x20), (22, 0x28), (23, 0x30)] {
            words.append(ARM64Encoder.encodeLdrXUnsignedOffset(rt: rt, rn: 31, offset: offset))
        }
        words.append(ARM64Encoder.encodeAddImm12(rd: 31, rn: 31, imm12: frame))
        words.append(ARM64.retab)
        guard words.count == Self.forkInheritCaveWords else { return nil }
        var code = Data()
        for word in words {
            guard let word else { return nil }
            code.append(word)
        }

        // Capstone round-trip: the shape, every branch where it was aimed, the
        // old-entry register, the tested bit and the flags.
        let check = disasm.disassemble(code, at: UInt64(cave), count: Self.forkInheritCaveWords)
        func op(_ i: Int, _ k: Int) -> ARM64Operand? {
            guard i < check.count, let o = check[i].detail?.operands, o.count > k else { return nil }
            return o[k]
        }
        guard check.count == Self.forkInheritCaveWords,
              check.map(\.mnemonic) == Self.forkInheritCaveShape,
              op(12, 1)?.mem.base == .x(Int(oldEntry)),
              op(13, 1)?.imm == Int64(layout.userDebug), op(13, 2)?.imm == Int64(pc(call)),
              op(17, 0)?.imm == Int64(hasEntitlement),
              op(18, 1)?.imm == Int64(pc(call)),
              op(19, 1).map({ $0.shift.type == .lsl ? $0.imm << Int64($0.shift.amount) : $0.imm }) == Int64(bitPattern: flags),
              op(25, 0)?.imm == Int64(link)
        else { return nil }

        // The string's padding must not look like free space: findCodeCave
        // takes any all-zero, all-ones or `udf #0` word, and a later patch's
        // cave would overwrite the terminator (a 36-byte key puts its NUL at the
        // start of a word, which zero padding would leave all zero).
        var data = code
        data.append(contentsOf: entitlement)
        while data.count % 4 != 0 {
            data.append(0xFF)
        }
        for i in stride(from: 0, to: data.count, by: 4) {
            let word = data.loadLE(UInt32.self, at: i)
            guard word != 0, word != 0xFFFF_FFFF, word != 0xD420_0000 else { return nil }
        }
        return data
    }
}
