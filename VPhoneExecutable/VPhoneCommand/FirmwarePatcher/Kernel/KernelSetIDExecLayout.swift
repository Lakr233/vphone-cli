// KernelSetIDExecLayout.swift — What the kernel's own exec code says about a set-uid exec.
//
// A cave that repeats a part of the kernel's exec path needs functions and
// structure offsets that change between releases. All of them are read here from
// the code that already uses them, and each from a place that says what it is:
//
//   exec_handle_sugid        the one function that names "/dev/null"
//     proc.p_flag            the word in which it sets and clears P_SUGID
//     vfs_context_current    where its process comes from; it returns a field of
//                            the running thread
//     vnode_attr, ucred      what it compares once the mode has VSUID or VSGID
//     the MAC exec block     the one code address it takes
//   mac_cred_label_update_execve   what that block calls with the new credential
//     the hook               the slot it calls, with which discriminator, and what
//                            is in x1, x2 and x3
//   vnode_getattr            in the function that logs "vnode_getattr failed", the
//                            call whose third argument is vfs_context_current()
//     the request            what exec_check_permissions asks it for
//     vnode_attr's size      the distance of the two that exec allocates together
//
// Every step wants exactly one answer. None, several or two that disagree make
// the whole read fail with the name of what is missing: a wrong offset here
// writes into a live process.

import Foundation
import VPhonePatchKit

struct KernelSetIDExecLayout: Equatable {
    /// File offsets of the functions.
    var vfsContextCurrent: Int
    var vnodeGetattr: Int

    /// thread -> its read-only half, and from there -> proc.
    var threadReadOnly: Int
    var threadProcess: Int
    /// proc.p_flag
    var processFlags: Int

    /// ucred.cr_uid and ucred.cr_groups[0]
    var credentialUID: Int
    var credentialGID: Int

    /// vnode_attr
    var attributeUID: Int
    var attributeGID: Int
    var attributeMode: Int
    var attributeSize: Int
    /// vnode_attr.va_active as exec asks for it, with va_supported and va_vaflags zero.
    var attributeRequest: UInt64

    /// mac_policy_conf.mpc_ops, and mpo_cred_label_update_execve in it.
    var policyOperations: Int
    var hookSlot: Int
    var hookDiscriminator: UInt16
}

struct KernelLayoutError: Error {
    let missing: String

    init(_ missing: String) {
        self.missing = missing
    }
}

// MARK: - Source Constants

/// Fixed by the BSD interface or by XNU's public headers, not by a build.
enum KernelSetIDConstants {
    /// P_SUGID, bsd/sys/proc.h
    static let processSetID: UInt64 = 0x100
    /// VSUID and VSGID (S_ISUID and S_ISGID), bsd/sys/vnode.h
    static let modeSetUIDBit = 11
    static let modeSetGIDBit = 10
    /// VNODE_ATTR_va_uid, va_gid and va_mode, bsd/sys/vnode.h
    static let attributesUsed: UInt64 = 1 << 7 | 1 << 8 | 1 << 9
}

// MARK: - Reading

extension KernelCustomFirmwarePatcherBase {
    /// Reads the layout, or fails with the name of the first thing this kernel does not show.
    func readSetIDExecLayout() throws -> KernelSetIDExecLayout {
        let handler = try setIDHandler()
        let flags = try processFlags(in: handler)
        let (context, threadReadOnly, threadProcess) = try currentContext(from: flags.process)
        let comparison = try setIDComparison(in: handler)
        let hook = try credentialHook(from: handler, context: context, threadProcess: threadProcess)
        let getattr = try vnodeGetattr(context: context)
        let request = try attributeRequest(to: getattr, comparison: comparison)
        return try KernelSetIDExecLayout(
            vfsContextCurrent: context,
            vnodeGetattr: getattr,
            threadReadOnly: threadReadOnly,
            threadProcess: threadProcess,
            processFlags: flags.offset,
            credentialUID: comparison.uid.credential,
            credentialGID: comparison.gid.credential,
            attributeUID: comparison.uid.attribute,
            attributeGID: comparison.gid.attribute,
            attributeMode: comparison.mode,
            attributeSize: attributeSize(attributes: request.attributes, comparison: comparison),
            attributeRequest: request.active,
            policyOperations: hook.operations,
            hookSlot: hook.slot,
            hookDiscriminator: hook.discriminator,
        )
    }

    /// Where a thread has its process, the way exec_handle_sugid gets the running one.
    func readCurrentProcess() throws -> (context: Int, threadReadOnly: Int, threadProcess: Int) {
        let (function, threadReadOnly, threadProcess) = try currentContext(from: processFlags(in: setIDHandler()).process)
        return (function, threadReadOnly, threadProcess)
    }

    func only<Value: Hashable>(_ values: some Sequence<Value>, _ name: String) throws -> Value {
        let values = Set(values)
        guard let value = values.first, values.count == 1 else {
            throw KernelLayoutError(values.isEmpty ? "\(name): not found" : "\(name): \(values.count) candidates, not one")
        }
        return value
    }

    // MARK: exec_handle_sugid

    private func setIDHandler() throws -> KernelFunctionDataflow {
        let functions = functions(naming: cStrings(containing: "/dev/null") { $0 == "/dev/null" })
        guard let function = functions.first, functions.count == 1 else {
            throw KernelLayoutError("exec_handle_sugid: \(functions.count) functions name \"/dev/null\", not one")
        }
        return function
    }

    private static let atomicSet: Set<String> = ["ldset", "ldseta", "ldsetl", "ldsetal", "stset", "stsetl"]
    private static let atomicClear: Set<String> = ["ldclr", "ldclra", "ldclrl", "ldclral", "stclr", "stclrl"]

    /// The word whose P_SUGID exec_handle_sugid clears first and sets later.
    private func processFlags(in handler: KernelFunctionDataflow) throws -> (process: KernelValue, offset: Int) {
        func places(_ mnemonics: Set<String>) -> [KernelValue] {
            handler.instructions.enumerated().compactMap { index, instruction in
                guard mnemonics.contains(instruction.mnemonic), let mask = instruction.detail?.operands.first,
                      handler.value(of: mask, at: index) == .constant(KernelSetIDConstants.processSetID)
                else { return nil }
                return handler.address(at: index)
            }
        }
        let set = try only(places(Self.atomicSet), "proc.p_flag, the word in which exec_handle_sugid sets P_SUGID")
        let cleared = try only(places(Self.atomicClear), "proc.p_flag, the word in which exec_handle_sugid clears P_SUGID")
        guard set == cleared else {
            throw KernelLayoutError("proc.p_flag: exec_handle_sugid sets P_SUGID in one word and clears it in another")
        }
        return (set.address.base, set.address.offset)
    }

    // MARK: vfs_context_current

    /// `current_proc()` is `vfs_context_current()->vc_thread...->proc`, inlined
    /// here, so the process names the function.
    private func currentContext(from process: KernelValue) throws -> (function: Int, threadReadOnly: Int, threadProcess: Int) {
        let sources: [[Int]] = process.alternatives.compactMap {
            guard case let .load(.result(function), offset) = $0 else { return nil }
            return [function, offset]
        }
        let source = try only(sources, "vfs_context_current, whose result exec_handle_sugid takes its process from")
        guard let function = dataflow(ofFunctionAround: source[0]), function.start == source[0] else {
            throw KernelLayoutError("vfs_context_current: no function at its address")
        }
        let results = function.instructions.indices.filter { function.instructions[$0].isReturn }.map { function.register(0, before: $0) }
        guard case let .load(.currentThread, offset) = try only(results, "vfs_context_current, its result") else {
            throw KernelLayoutError("vfs_context_current: the function found does not return a field of the running thread")
        }
        try confirm("_vfs_context_current", is: source[0])
        return (source[0], offset, source[1])
    }

    /// A kernel with symbols has to agree with what its code says.
    private func confirm(_ symbol: String, is function: Int) throws {
        guard let named = resolveSymbol(symbol), calledFunction(at: named) != function else { return }
        throw KernelLayoutError("\(symbol.dropFirst()): the symbol names another function than the code does")
    }

    // MARK: vnode_attr and ucred

    private struct Comparison {
        struct Field: Hashable {
            var attribute: Int
            var credential: Int
        }

        /// image_params.ip_origvattr and ip_vfs_context
        var original: Int
        var context: Int
        var mode: Int
        var uid: Field
        var gid: Field
    }

    /// exec_handle_sugid compares the owner only when the mode has VSUID, and
    /// the group only when it has VSGID.
    private func setIDComparison(in handler: KernelFunctionDataflow) throws -> Comparison {
        let uid = try setIDComparison(in: handler, bit: KernelSetIDConstants.modeSetUIDBit, name: "VSUID")
        let gid = try setIDComparison(in: handler, bit: KernelSetIDConstants.modeSetGIDBit, name: "VSGID")
        guard uid.credential == gid.credential, uid.original == gid.original, uid.mode == gid.mode else {
            throw KernelLayoutError("vnode_attr and ucred: exec_handle_sugid tests VSUID and VSGID on different structures")
        }
        guard uid.field.attribute != gid.field.attribute, uid.field.credential != gid.field.credential else {
            throw KernelLayoutError("vnode_attr and ucred: owner and group are the same field")
        }
        // The credential is the one of the context that is passed on to vnode_getattr.
        guard case let .load(.load(.argument(0), context), _) = uid.credential else {
            throw KernelLayoutError("ucred: exec_handle_sugid does not compare the credential of its image_params")
        }
        return Comparison(original: uid.original, context: context, mode: uid.mode, uid: uid.field, gid: gid.field)
    }

    private struct BitComparison: Hashable {
        var original: Int
        var mode: Int
        var credential: KernelValue
        var field: Comparison.Field
    }

    private func setIDComparison(in handler: KernelFunctionDataflow, bit: Int, name: String) throws -> BitComparison {
        var found: Set<BitComparison> = []
        for (index, instruction) in handler.instructions.enumerated() where ["tbz", "tbnz"].contains(instruction.mnemonic) {
            guard let operands = instruction.detail?.operands, operands.count == 3, operands[1].imm == Int64(bit),
                  case let .load(attributes, mode) = handler.value(of: operands[0], at: index),
                  case let .load(.argument(0), original) = attributes,
                  let taken = handler.branchTarget(of: index)
            else { continue }
            let (set, clear) = instruction.mnemonic == "tbnz" ? (taken, index + 1) : (index + 1, taken)
            // Only what cannot happen with the bit clear depends on it.
            for compare in handler.reachable(from: set).subtracting(handler.reachable(from: clear))
                where handler.instructions[compare].mnemonic == "cmp"
            {
                guard let sides = handler.instructions[compare].detail?.operands, sides.count == 2, sides[1].type == .register else { continue }
                let values = sides.map { handler.value(of: $0, at: compare) }
                for (file, own) in [(values[0], values[1]), (values[1], values[0])] {
                    guard case .load(attributes, let attribute) = file, case let .load(credential, field) = own,
                          credential != attributes
                    else { continue }
                    found.insert(BitComparison(original: original, mode: mode, credential: credential,
                                               field: .init(attribute: attribute, credential: field)))
                }
            }
        }
        return try only(found, "vnode_attr and ucred, what exec_handle_sugid compares when the mode has \(name)")
    }

    // MARK: mpo_cred_label_update_execve

    /// exec_handle_sugid passes kauth_proc_label_update_execve a block that calls
    /// mac_cred_label_update_execve(context, new credential, vnode, ...). That
    /// function calls the hook of every policy.
    private func credentialHook(
        from handler: KernelFunctionDataflow,
        context: Int,
        threadProcess: Int,
    ) throws -> (operations: Int, slot: Int, discriminator: UInt16) {
        let blocks: [Int] = handler.instructions.enumerated().compactMap { index, instruction in
            guard ["pacia", "paciza"].contains(instruction.mnemonic), let pointer = instruction.detail?.operands.first,
                  case let .constant(address) = handler.value(of: pointer, at: index),
                  let offset = Int(exactly: address), jbIsInCodeRange(offset)
            else { return nil }
            return calledFunction(at: offset)
        }
        let start = try only(blocks, "the block exec_handle_sugid updates the credential label in")
        guard let block = dataflow(ofFunctionAround: start), block.start == start else {
            throw KernelLayoutError("the block exec_handle_sugid updates the credential label in: no function at its address")
        }
        let dispatchers: [Int] = block.calls.compactMap { index, target in
            guard case .load(.argument(0), _) = block.register(0, before: index),
                  block.register(1, before: index) == .argument(2),
                  case .load(.argument(0), _) = block.register(2, before: index)
            else { return nil }
            return target
        }
        let target = try only(dispatchers, "mac_cred_label_update_execve, which gets the new credential as its second argument")
        guard let dispatcher = dataflow(ofFunctionAround: target), dispatcher.start == target else {
            throw KernelLayoutError("mac_cred_label_update_execve: no function at its address")
        }

        let current = KernelValue.load(.result(context), threadProcess)
        let hooks: [[Int]] = dispatcher.instructions.enumerated().compactMap { index, instruction in
            guard instruction.mnemonic == "blraa", let operands = instruction.detail?.operands, operands.count == 2,
                  case let .load(.load(_, operations), slot) = dispatcher.value(of: operands[0], at: index),
                  case let .constant(discriminator) = dispatcher.value(of: operands[1], at: index), discriminator <= 0xFFFF
            else { return nil }
            // x1 the new credential, x2 the process, x3 the vnode: the cave reads all three.
            guard dispatcher.register(1, before: index) == .argument(1),
                  dispatcher.register(2, before: index).alternatives.contains(current),
                  dispatcher.register(3, before: index) == .argument(2)
            else { return [-1, 0, 0] }
            return [operations, slot, Int(discriminator)]
        }
        let hook = try only(hooks, "mpo_cred_label_update_execve, the hook mac_cred_label_update_execve calls")
        guard hook[0] >= 16, hook[1] >= 0, hook[1] % 8 == 0 else {
            throw KernelLayoutError("mpo_cred_label_update_execve: x1, x2 and x3 are not the new credential, the process and the vnode")
        }
        return (hook[0], hook[1] / 8, UInt16(hook[2]))
    }

    // MARK: vnode_getattr

    private func vnodeGetattr(context: Int) throws -> Int {
        let name = "vnode_getattr"
        let failed = functions(naming: cStrings(containing: name) { $0 == "vnode_getattr failed" })
        let targets = failed.flatMap { function in
            function.calls.filter { function.register(2, before: $0.index) == .result(context) }.map(\.target)
        }
        let target = try only(targets, "vnode_getattr, the call with vfs_context_current() as its third argument in the function that logs \"vnode_getattr failed\"")

        // Everything else that talks about vnode_getattr has to call it as well.
        for function in functions(naming: cStrings(containing: name) { Self.names(name, in: $0) }) where !function.calls.contains(where: { $0.target == target }) {
            throw KernelLayoutError(String(format: "vnode_getattr: the function at 0x%X logs that vnode_getattr failed and does not call the one at 0x%X", function.start, target))
        }
        try confirm("_vnode_getattr", is: target)
        return target
    }

    /// Whether `text` has `name` as a whole word: "vnode_getattr" but not "vnode_getattr_ext".
    private static func names(_ name: String, in text: String) -> Bool {
        let parts = text.components(separatedBy: name)
        func continues(_ character: Character?) -> Bool {
            character.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
        }
        return zip(parts, parts.dropFirst()).contains { !continues($0.last) && !continues($1.first) }
    }

    /// exec_check_permissions asks vnode_getattr about the vnode of its
    /// image_params, in the context exec_handle_sugid takes the credential from,
    /// and then looks at the mode.
    private func attributeRequest(to getattr: Int, comparison: Comparison) throws -> (attributes: Int, active: UInt64) {
        struct Request: Hashable {
            var attributes: Int
            var words: [UInt64]?
        }
        let context = KernelValue.load(.argument(0), comparison.context)
        var requests: Set<Request> = []
        for caller in Set(callers(of: getattr).compactMap { dataflow(ofFunctionAround: $0)?.start }).sorted() {
            guard let function = dataflow(ofFunctionAround: caller) else { continue }
            for (index, target) in function.calls where target == getattr {
                let place = function.register(1, before: index)
                guard case .load(.argument(0), _) = function.register(0, before: index), case let .load(.argument(0), attributes) = place,
                      function.register(2, before: index) == context,
                      function.instructions.indices.contains(where: {
                          function.instructions[$0].mnemonic == "ldrh" && function.address(at: $0) == place.adding(comparison.mode)
                      })
                else { continue }
                let words = [0, 8, 16].map { constant(function.stored(at: place.adding($0), before: index)) }
                requests.insert(Request(attributes: attributes, words: words.contains(nil) ? nil : words.compactMap(\.self)))
            }
        }
        let request = try only(requests, "vnode_attr, the request exec_check_permissions passes to vnode_getattr")
        // va_supported, va_active, then va_vaflags.
        guard let words = request.words, words[0] == 0, words[2] == 0 else {
            throw KernelLayoutError("vnode_attr: the request of exec_check_permissions is not a constant")
        }
        guard words[1] & KernelSetIDConstants.attributesUsed == KernelSetIDConstants.attributesUsed else {
            throw KernelLayoutError(String(format: "vnode_attr: exec_check_permissions asks for 0x%llX, without owner, group or mode", words[1]))
        }
        return (request.attributes, words[1])
    }

    /// A value the code has as an immediate, or as a literal next to the strings.
    private func constant(_ value: KernelValue) -> UInt64? {
        switch value {
        case let .constant(value):
            return value
        case let .load(.constant(address), displacement):
            guard let start = Int(exactly: address) else { return nil }
            let place = start &+ displacement
            // A kernel collection has the kernel's own __TEXT,__const in __PRELINK_TEXT.
            guard segments.contains(where: {
                ["__TEXT", "__PRELINK_TEXT"].contains($0.name) && place >= Int($0.fileOffset) && place <= Int($0.fileOffset + $0.fileSize) - 8
            }), place >= 0, place <= buffer.original.count - 8 else { return nil }
            return buffer.original.loadLE(UInt64.self, at: place)
        default:
            return nil
        }
    }

    /// exec allocates image_params and its two vnode_attr as one structure, the
    /// two behind image_params, and stores their addresses next to each other.
    private func attributeSize(attributes: Int, comparison: Comparison) throws -> Int {
        let name = "vnode_attr, the size of the two that exec allocates with image_params"
        guard comparison.original == attributes + 8,
              let pair = Int32(exactly: attributes).flatMap({ ARM64Encoder.encodeStpX(rt1: 0, rt2: 0, rn: 0, offset: $0) })?.loadLE(UInt32.self, at: 0),
              let registers = ARM64Encoder.encodeStpX(rt1: 31, rt2: 31, rn: 31, offset: 0)?.loadLE(UInt32.self, at: 0),
              let fixed = ARM64Encoder.encodeStpX(rt1: 0, rt2: 0, rn: 0, offset: 0)?.loadLE(UInt32.self, at: 0)
        else { throw KernelLayoutError("\(name): not found") }
        let raw = buffer.original
        let anyRegisters = registers ^ fixed
        var sizes: Set<Int> = []
        for range in codeRanges {
            let stores = raw.withUnsafeBytes { bytes in
                stride(from: range.start, to: min(range.end, bytes.count) - 3, by: 4).filter {
                    UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)) & ~anyRegisters == pair
                }
            }
            for offset in stores {
                let start = max(range.start, offset - 64)
                let window = KernelFunctionDataflow(
                    start: start,
                    instructions: disasm.disassemble(in: raw, at: start, count: (offset - start) / 4 + 1),
                    callTarget: { $0 },
                )
                guard let index = window.index(at: offset), let operands = window.instructions[index].detail?.operands, operands.count == 3,
                      let place = window.address(at: index)
                else { continue }
                let structure = place.adding(-attributes)
                let first = window.value(of: operands[0], at: index).address
                let second = window.value(of: operands[1], at: index).address
                if first.base == structure, second.base == structure, first.offset > comparison.context, second.offset > first.offset {
                    sizes.insert(second.offset - first.offset)
                }
            }
        }
        return try only(sizes, name)
    }
}
