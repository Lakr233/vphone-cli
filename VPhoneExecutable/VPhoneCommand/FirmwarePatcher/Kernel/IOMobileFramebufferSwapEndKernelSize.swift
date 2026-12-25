// IOMobileFramebufferSwapEndKernelSize.swift — The swap size a guest's kernel accepts.
//
// IOMobileFramebufferUserClient compares the size of a submitted frame twice:
// once in its external-method table and once in the handler itself,
//
//     cmp w2, #<size>      <- structureInputSize
//     b.ne <refused>
//
// Any other size is refused and the host window gets no frame. Which size that
// is belongs to the kernel, so it is read from the kernelcache the guest boots
// rather than derived from a version number. The handler's comparison is the
// one that is read: the table entry says "any size" once our own cloudOS 26.4
// kernel patch has been applied.

import Foundation
import Img4tool
import VPhonePatchKit

public enum IOMobileFramebufferSwapEndKernelSize {
    static let kextIdentifier = "com.apple.iokit.IOMobileGraphicsFamily"

    /// Sizes a swap structure can plausibly have. It has been 0x514 to 0x830 so
    /// far; the family's other comparisons of the same register are far smaller.
    static let plausibleSizes: ClosedRange<Int64> = 0x400 ... 0xFFF

    /// The size the kernel in `kernelcache` accepts. Takes a personalized IMG4,
    /// an IM4P or a plain Mach-O file set.
    public static func acceptedSize(in kernelcache: Data) throws -> UInt32 {
        let kernel = KernelCustomFirmwarePatcherBase(data: try payload(of: kernelcache), verbose: false)
        kernel.parseMachO()
        guard let text = kernel.filesetEntryTextRange(kextIdentifier) else {
            throw PatcherError.patchSiteNotFound("\(kextIdentifier) in the guest's kernelcache")
        }
        return try acceptedSize(in: kernel.disasm.disassemble(
            in: kernel.buffer.data, at: text.start, count: (text.end - text.start) / 4,
        ))
    }

    static func acceptedSize(in instructions: [ARM64Instruction]) throws -> UInt32 {
        let sizes = zip(instructions, instructions.dropFirst()).compactMap { compare, branch -> UInt32? in
            guard compare.mnemonic == "cmp", branch.mnemonic == "b.ne",
                  let operands = compare.detail?.operands, operands.count == 2,
                  operands[0].type == .register, operands[0].reg == .w(2),
                  operands[1].type == .immediate, operands[1].shift.amount == 0,
                  plausibleSizes.contains(operands[1].imm)
            else { return nil }
            return UInt32(operands[1].imm)
        }
        guard sizes.count == 1, let size = sizes.first else {
            throw PatcherError.patchSiteNotFound(
                "the swap handler's size check in \(kextIdentifier): expected one, found \(sizes.count)",
            )
        }
        return size
    }

    /// The Mach-O in a personalized IMG4, an IM4P, or `data` itself.
    static func payload(of data: Data) throws -> Data {
        if data.count >= 4, data.loadLE(UInt32.self, at: 0) == 0xFEED_FACF { return data }
        let container = try CustomFirmwarePostRestoreDeviceTree.Container(data)
        let im4p = try IM4P(container.im4pBytes)
        guard im4p.fourcc == "krnl" else {
            throw PatcherError.invalidFormat("expected a kernelcache, found '\(im4p.fourcc)'")
        }
        return try LZSSKernelcache.unpack(im4p: im4p.data) ?? im4p.payload()
    }
}
