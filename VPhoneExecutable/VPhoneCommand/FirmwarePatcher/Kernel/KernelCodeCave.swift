// KernelCodeCave.swift — Position-dependent code for a kernel code cave.

import Foundation
import VPhonePatchKit

/// Instructions for a cave, written before its place is known.
struct KernelCodeCave {
    private typealias Word = (_ offset: Int, _ labels: [String: Int]) -> Data?

    private var words: [Word] = []
    private var labels: [String: Int] = [:]

    var size: Int {
        words.count * 4
    }

    /// Adds an instruction that is the same wherever the cave lies.
    mutating func add(_ word: Data?) {
        words.append { _, _ in word }
    }

    /// Adds an instruction that names another place in the kernel.
    mutating func add(to target: Int, _ encode: @escaping (_ from: Int, _ to: Int) -> Data?) {
        words.append { offset, _ in encode(offset, target) }
    }

    /// Adds an instruction that names a label of this cave.
    mutating func add(to label: String, _ encode: @escaping (_ from: Int, _ to: Int) -> Data?) {
        words.append { offset, labels in labels[label].flatMap { encode(offset, $0) } }
    }

    /// Names the place of the next instruction.
    mutating func mark(_ label: String) {
        labels[label] = words.count
    }

    /// The bytes for a cave at `start`, or nil when one instruction cannot be encoded.
    func encoded(at start: Int) -> Data? {
        let places = labels.mapValues { start + $0 * 4 }
        var code = Data()
        for (index, word) in words.enumerated() {
            guard let bytes = word(start + index * 4, places), bytes.count == 4 else { return nil }
            code.append(bytes)
        }
        return code
    }
}
