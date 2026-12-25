// KernelProcessNameLayout.swift — How to get from the running thread to the name of its process.
//
//   thread -> read-only half -> proc   as exec_handle_sugid gets the running process
//   proc.p_comm                        what the kernel prints for "process %s[%d]"
//
// The name has two witnesses at least: the functions that log "process %s[%d] caught
// ..." and "process %s[%d] hit ...". Kernels whose shared region code logs
// "[%d(%s)]" have a third, which takes pid and name from one process.

import Foundation
import VPhonePatchKit

struct KernelProcessNameLayout: Equatable {
    /// thread -> its read-only half, and from there -> proc.
    var threadReadOnly: Int
    var threadProcess: Int
    /// proc.p_comm
    var processName: Int
}

extension KernelCustomFirmwarePatcherBase {
    /// Reads the layout, or fails with the name of the first thing this kernel does not show.
    func readProcessNameLayout() throws -> KernelProcessNameLayout {
        let (context, threadReadOnly, threadProcess) = try readCurrentProcess()
        return try KernelProcessNameLayout(
            threadReadOnly: threadReadOnly,
            threadProcess: threadProcess,
            processName: processName(current: .load(.result(context), threadProcess)),
        )
    }

    private func processName(current: KernelValue) throws -> Int {
        let what = "proc.p_comm, the name the kernel prints for \"process %s[%d]\""
        var names: Set<Int> = []
        var identifiers: Set<Int> = []
        // For each call, the functions its process can be the result of.
        var sources: [Set<Int>] = []
        var functions: Set<Int> = []
        for call in calls(printing: "process %s[%d]") {
            var source: Set<Int> = []
            for (process, offset) in call.addresses(0) {
                let results = process.alternatives.compactMap(Self.resultFunction)
                if !results.isEmpty {
                    names.insert(offset)
                    source.formUnion(results)
                }
            }
            for (process, offset) in call.loads(1) where process == current {
                identifiers.insert(offset)
            }
            if !source.isEmpty {
                sources.append(source)
                functions.insert(call.function.start)
            }
        }
        let name = try only(names, what)
        guard functions.count > 1 else {
            throw KernelLayoutError("\(what): only one function shows it")
        }
        // All of them ask get_bsdtask_info.
        guard let first = sources.first, !sources.reduce(first, { $0.intersection($1) }).isEmpty else {
            throw KernelLayoutError("\(what): the processes come from different functions")
        }

        let identifier = try only(identifiers, "proc.p_pid, the number the kernel prints for \"process %s[%d]\"")
        for call in calls(printing: "[%d(%s)]") {
            for (process, offset) in call.loads(0) where offset == identifier {
                guard call.addresses(1).allSatisfy({ $0.base != process || $0.offset == name }) else {
                    throw KernelLayoutError("\(what): \"[%d(%s)]\" prints another field")
                }
            }
        }
        return name
    }

    private static func resultFunction(_ value: KernelValue) -> Int? {
        if case let .result(function) = value {
            return function
        }
        return nil
    }

    private struct PrintingCall {
        let function: KernelFunctionDataflow
        let index: Int
        /// Conversions of the format string before the ones asked for.
        let skipped: Int

        /// What conversion `number` of the text asked for can get. Variable
        /// arguments are on the stack, eight bytes each.
        private func argument(_ number: Int) -> [KernelValue] {
            Array(function.stack((skipped + number) * 8, before: index).alternatives)
        }

        /// The addresses of fields among them: a structure and the offset in it.
        func addresses(_ number: Int) -> [(base: KernelValue, offset: Int)] {
            argument(number).map(\.address).filter { $0.offset != 0 }
        }

        /// The fields among them that were read from a structure.
        func loads(_ number: Int) -> [(base: KernelValue, offset: Int)] {
            argument(number).compactMap { value in
                if case let .load(base, offset) = value {
                    return (base, offset)
                }
                return nil
            }
        }
    }

    /// Every call that gets a format string with `text` in it.
    private func calls(printing text: String) -> [PrintingCall] {
        var skipped: [Int: Int] = [:]
        let strings = cStrings(containing: text)
        for string in strings {
            let bytes = buffer.original[string...].prefix(1024).prefix { $0 != 0 }
            guard let range = bytes.firstRange(of: Data(text.utf8)) else { continue }
            let before = String(decoding: bytes[..<range.lowerBound], as: UTF8.self).replacingOccurrences(of: "%%", with: "")
            // "%*d" takes two arguments.
            if !before.contains("*") {
                skipped[string] = before.count { $0 == "%" }
            }
        }
        var calls: [PrintingCall] = []
        for function in functions(naming: strings) {
            for (index, _) in function.calls {
                let strings = (0 ..< 8).compactMap { Self.constant(function.register($0, before: index)) }
                if let count = strings.compactMap({ skipped[$0] }).first {
                    calls.append(PrintingCall(function: function, index: index, skipped: count))
                }
            }
        }
        return calls
    }

    private static func constant(_ value: KernelValue) -> Int? {
        if case let .constant(address) = value {
            return Int(exactly: address)
        }
        return nil
    }
}
