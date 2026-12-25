// KernelFunctionPointerType.swift — The C type an arm64e kernel signs a function pointer with.
//
// XNU signs the pointers in its tables (`mac_policy_ops`, `sysent`) with a hash of
// their C type, and the hash is part of the chained fixup. So a table row can say
// which function it takes: a row that moved, or an index of another release, holds
// another type.

import Foundation

/// A C function type as clang encodes it for `ptrauth_type_discriminator`: `F`, the
/// result, the parameters, `E`. An integer of any width is `i` and any pointer `P`.
struct KernelFunctionPointerType: Equatable {
    let encoding: String

    init(encoding: String) {
        self.encoding = encoding
    }

    /// A function that returns `int`, which every MACF check and system call does.
    init(returningIntWith parameters: String) {
        encoding = "Fi\(parameters)E"
    }

    /// The discriminator, 1 … 0xFFFF: SipHash-2-4 of the encoding under clang's fixed key.
    var discriminator: UInt16 {
        UInt16(Self.sipHash(Array(encoding.utf8)) % 0xFFFF + 1)
    }

    /// Whether `pointer` is an authenticated chained fixup signed for this type.
    func signs(_ pointer: UInt64) -> Bool {
        pointer >> 63 == 1 && UInt16(truncatingIfNeeded: pointer >> 32) == discriminator
    }

    // MARK: - SipHash-2-4

    /// `llvm::getPointerAuthStableSipHash`'s key, b5d4c9eb 79104a79 6fec8b1b 428781d4.
    private static let key: (UInt64, UInt64) = (0x794A_1079_EBC9_D4B5, 0xD481_8742_1B8B_EC6F)

    private static func sipHash(_ bytes: [UInt8]) -> UInt64 {
        var v0 = key.0 ^ 0x736F_6D65_7073_6575
        var v1 = key.1 ^ 0x646F_7261_6E64_6F6D
        var v2 = key.0 ^ 0x6C79_6765_6E65_7261
        var v3 = key.1 ^ 0x7465_6462_7974_6573

        func rotate(_ value: UInt64, _ count: UInt64) -> UInt64 {
            value << count | value >> (64 - count)
        }
        func round() {
            v0 &+= v1; v2 &+= v3
            v1 = rotate(v1, 13) ^ v0; v3 = rotate(v3, 16) ^ v2
            v0 = rotate(v0, 32)
            v2 &+= v1; v0 &+= v3
            v1 = rotate(v1, 17) ^ v2; v3 = rotate(v3, 21) ^ v0
            v2 = rotate(v2, 32)
        }

        // Whole words, the last one filled up with zeros and the length.
        let padding = [UInt8](repeating: 0, count: 7 - bytes.count % 8) + [UInt8(truncatingIfNeeded: bytes.count)]
        let message = bytes + padding
        for start in stride(from: 0, to: message.count, by: 8) {
            let word = message[start ..< start + 8].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            v3 ^= word
            round(); round()
            v0 ^= word
        }
        v2 ^= 0xFF
        round(); round(); round(); round()
        return v0 ^ v1 ^ v2 ^ v3
    }
}

/// A row of `mac_policy_ops` and the C parameters of the hook it holds.
struct KernelPolicyHook {
    let name: String
    let index: Int
    let type: KernelFunctionPointerType

    init(_ name: String, _ index: Int, _ parameters: String) {
        self.name = name
        self.index = index
        type = KernelFunctionPointerType(returningIntWith: parameters)
    }
}

extension KernelPatcherBase {
    /// The rows of `hooks` in the `mac_policy_ops` at `table` that hold another
    /// function than expected. An empty row holds none and is not one of them: the
    /// policy does not check that operation.
    func misplacedPolicyHooks(_ hooks: [KernelPolicyHook], table: Int) -> [KernelPolicyHook] {
        hooks.filter { hook in
            let entry = table + hook.index * 8
            guard entry >= 0, entry + 8 <= buffer.count else { return true }
            let pointer = buffer.original.loadLE(UInt64.self, at: entry)
            return pointer != 0 && !hook.type.signs(pointer)
        }
    }
}
