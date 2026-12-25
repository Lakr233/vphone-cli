// KernelUserlandInterface.swift — What a kernel offers the userland of its own release.
//
// A guest runs the userland of one release on the kernel of another. Whether a
// kernel patch is needed then depends on both: the 26.4 kernel takes a frame of
// 0x588 bytes, and an iOS 27 userland hands over 0x6e0. A version number says
// neither. The device's own kernel does: Apple built that userland for it, so
// what it takes is what the userland sends. `fw patch` reads these values from the
// kernelcache of the guest's own firmware, and the patcher reads the same values
// from the kernel it patches and compares (KernelGuestNeeds).
//
// Every reader finds its value by what the kernel does with it, and returns nil
// when there is not exactly one. All of them were run on the kernels of cloudOS
// 26.1 to 27.2 and on those of iPhone, iPad, Apple Watch, Apple TV, Apple Vision
// Pro, HomePod and HomeView (Research/0_binary_patch_comparison/kernels.md).

import Foundation
import VPhonePatchKit

public struct KernelUserlandInterface: Codable, Sendable, Hashable {
    /// The size of a frame IOMobileFramebuffer takes (`IOMFBSwapRec`).
    public var frameSize: UInt32?
    /// `SHARED_REGION_SIZE_ARM64`: what a dyld shared cache has to fit in.
    public var sharedRegionSize: UInt64?
    /// The client interface version AppleDiskImages2 insists on.
    public var diskImagesInterface: UInt32?
    /// AppleImage4's tag for the VMA2 MobileAsset cryptex, `c1av` or `c1ma`.
    public var mobileAssetTag: String?
    /// Whether an exec asks containermanagerd for the process's containers.
    public var asksContainerManager: Bool
    /// Whether the kernel, and so its userland, is built for plain arm64.
    public var isPlainARM64: Bool

    public init(
        frameSize: UInt32? = nil,
        sharedRegionSize: UInt64? = nil,
        diskImagesInterface: UInt32? = nil,
        mobileAssetTag: String? = nil,
        asksContainerManager: Bool = false,
        isPlainARM64: Bool = false,
    ) {
        self.frameSize = frameSize
        self.sharedRegionSize = sharedRegionSize
        self.diskImagesInterface = diskImagesInterface
        self.mobileAssetTag = mobileAssetTag
        self.asksContainerManager = asksContainerManager
        self.isPlainARM64 = isPlainARM64
    }

    /// What the own kernels of iOS 27.0.1 to 27.3.1 offer, but for the wider frame of
    /// 27.3. For a machine whose plan was recorded before the plan held these values,
    /// and for `patch-component` when it is given no kernel to read.
    public static let iOS27 = Self(
        frameSize: 0x6E0, sharedRegionSize: 0xE_4000_0000, diskImagesInterface: 11, mobileAssetTag: "c1ma",
    )

    /// The same for the userlands before it, which run on every kernel vphone boots
    /// without the patches for a newer one.
    public static let beforeIOS27 = Self(
        frameSize: 0x588, sharedRegionSize: 0x1_8000_0000, diskImagesInterface: 9, asksContainerManager: true,
    )

    private enum CodingKeys: String, CodingKey {
        case frameSize = "FrameSize"
        case sharedRegionSize = "SharedRegionSize"
        case diskImagesInterface = "DiskImagesInterface"
        case mobileAssetTag = "MobileAssetTag"
        case asksContainerManager = "AsksContainerManager"
        case isPlainARM64 = "PlainARM64"
    }

    /// Reads a kernelcache: a personalized IMG4, an IM4P or a plain Mach-O.
    public static func read(from kernelcache: Data) throws -> Self {
        // Quiet: a value it lacks is an answer here.
        let kernel = try KernelCustomFirmwarePatcher(
            data: IOMobileFramebufferSwapEndKernelSize.payload(of: kernelcache), verbose: false,
        )
        kernel.parseMachO()
        guard !kernel.codeRanges.isEmpty else {
            throw PatcherError.invalidFormat("the guest's own kernelcache is not a kernel")
        }
        kernel.buildADRPIndex()
        return kernel.readUserlandInterface()
    }
}

extension KernelUserlandInterface: CustomStringConvertible {
    public var description: String {
        func hex(_ value: (some BinaryInteger)?) -> String {
            value.map { "0x" + String($0, radix: 16) } ?? "unknown"
        }
        return "frame \(hex(frameSize)), shared region \(hex(sharedRegionSize)), "
            + "disk images \(diskImagesInterface.map(String.init) ?? "unknown"), "
            + "MobileAsset tag \(mobileAssetTag ?? "none")"
            + (asksContainerManager ? ", asks containermanagerd at exec" : "")
            + (isPlainARM64 ? ", plain arm64" : "")
    }
}

// MARK: - Readers

extension KernelCustomFirmwarePatcher {
    /// Needs the Mach-O parsed and the ADRP index built.
    func readUserlandInterface() -> KernelUserlandInterface {
        KernelUserlandInterface(
            frameSize: readFrameSize(),
            sharedRegionSize: readSharedRegionSize(),
            diskImagesInterface: readDiskImagesInterface(),
            mobileAssetTag: readMobileAssetTag(),
            asksContainerManager: buffer.findString("failed to upcall to containermanagerd") != nil,
            // cpusubtype CPU_SUBTYPE_ARM64_ALL or _V8, with the capability bits off.
            isPlainARM64: buffer.count >= 12 && buffer.original.loadLE(UInt32.self, at: 8) & 0x00FF_FFFF < 2,
        )
    }

    /// The size both checks of IOMobileFramebufferUserClient agree on: a row
    /// {function, 0, size, 0, 0} of an external method table, which no second row
    /// repeats, and `cmp w2, #size ; b.ne` in the handler.
    func readFrameSize() -> UInt32? {
        let plausible: ClosedRange<UInt32> = 0x400 ... 0xFFF
        let raw = buffer.original
        var compared = Set<UInt32>()
        for (start, end) in codeRanges {
            for offset in stride(from: start, to: min(end, raw.count) - 4, by: 4) {
                // SUBS WZR, W2, #imm12
                let word = raw.loadLE(UInt32.self, at: offset)
                guard word & 0xFFC0_03FF == 0x7100_005F, plausible.contains(word >> 10 & 0xFFF),
                      disasAt(offset + 4)?.mnemonic == "b.ne"
                else { continue }
                compared.insert(word >> 10 & 0xFFF)
            }
        }
        var rows: [UInt32: Int] = [:]
        for segment in segments where segment.name.hasSuffix("DATA_CONST") {
            let end = min(Int(segment.fileOffset) + Int(segment.fileSize), raw.count)
            for offset in stride(from: Int(segment.fileOffset), to: end - 23, by: 8) {
                let size = raw.loadLE(UInt32.self, at: offset + 12)
                guard compared.contains(size), raw.loadLE(UInt32.self, at: offset + 8) == 0,
                      raw.loadLE(UInt64.self, at: offset + 16) == 0,
                      raw.loadLE(UInt32.self, at: offset + 4) >= 0x8000_0000
                else { continue }
                rows[size, default: 0] += 1
            }
        }
        let sizes = rows.filter { $0.value == 1 }.map(\.key)
        return sizes.count == 1 ? sizes[0] : nil
    }

    /// The version in front of AppleDiskImages2's "Incompatible client" message:
    /// `cmp wN, #version ; b.ne`, the same in every function that logs it.
    func readDiskImagesInterface() -> UInt32? {
        let raw = buffer.original
        let message = Data("Incompatible client: expected ABI version".utf8)
        var versions = Set<UInt32>()
        var from = raw.startIndex
        while let found = raw.range(of: message, in: from ..< raw.endIndex) {
            from = found.upperBound
            var start = found.lowerBound
            while start > raw.startIndex, raw[start - 1] != 0 { start -= 1 }
            for reference in findStringRefs(start - raw.startIndex) {
                let version = stride(from: reference.adrpOff - 8, to: max(0, reference.adrpOff - 0x200), by: -4).lazy
                    .compactMap { self.versionCompared(at: $0) }.first
                guard let version else { return nil }
                versions.insert(version)
            }
        }
        return versions.count == 1 ? versions.first : nil
    }

    private func versionCompared(at offset: Int) -> UInt32? {
        guard let compare = disasAt(offset), compare.mnemonic == "cmp", disasAt(offset + 4)?.mnemonic == "b.ne",
              let operands = compare.detail?.operands, operands.count == 2,
              operands[0].type == .register, operands[0].reg.name?.hasPrefix("w") == true,
              operands[1].type == .immediate, (1 ... 0xFF).contains(operands[1].imm)
        else { return nil }
        return UInt32(operands[1].imm)
    }

    /// Whether an address lies in the arm64 shared region is asked by taking
    /// `SHARED_REGION_BASE_ARM64` from it and comparing with the region's size.
    func readSharedRegionSize() -> UInt64? {
        let base: UInt64 = 0x1_8000_0000
        guard let baseMove = ARM64Encoder.encodeMovXOnes(rd: 0, value: base)?.loadLE(UInt32.self, at: 0),
              // The last half of -base.
              let negativeMove = ARM64Encoder.encodeMovkX(rd: 0, imm16: 0x8000, shift: 16)?.loadLE(UInt32.self, at: 0)
        else { return nil }
        let raw = buffer.original
        var sizes = Set<UInt64>()
        for (start, end) in codeRanges {
            for offset in stride(from: start + 0x18, to: min(end, raw.count) - 0x28, by: 4) {
                let word = raw.loadLE(UInt32.self, at: offset) & ~0x1F
                guard word == baseMove || word == negativeMove else { continue }
                sizes.formUnion(rangesCompared(in: disasm.disassemble(in: raw, at: offset - 0x18, count: 16), base: base))
            }
        }
        // Smaller ranges are other checks near the region's base.
        let regions = sizes.filter { $0 >= base }
        return regions.count == 1 ? regions.first : nil
    }

    /// What `<address> - base` is compared with in a run of instructions.
    private func rangesCompared(in instructions: [ARM64Instruction], base: UInt64) -> Set<UInt64> {
        var constants: [ARM64Register: UInt64] = [:]
        var relative = Set<ARM64Register>()
        var found = Set<UInt64>()
        for instruction in instructions {
            guard let operands = instruction.detail?.operands, let first = operands.first, first.type == .register else { continue }
            let target = first.reg
            switch instruction.mnemonic {
            case "mov", "movz", "movn":
                guard operands.count == 2, operands[1].type == .immediate else { break }
                constants[target] = UInt64(bitPattern: operands[1].imm)
                relative.remove(target)
                continue
            case "movk":
                guard let low = constants[target], operands.count == 2, operands[1].type == .immediate else { break }
                let shift = UInt64(operands[1].shift.amount)
                guard shift < 64 else { break }
                constants[target] = low & ~(0xFFFF << shift) | (UInt64(bitPattern: operands[1].imm) & 0xFFFF) << shift
                continue
            case "sub", "subs", "add", "adds":
                guard operands.count == 3, operands[2].type == .register, let value = constants[operands[2].reg],
                      value == (instruction.mnemonic.hasPrefix("sub") ? base : 0 &- base)
                else { break }
                constants[target] = nil
                relative.insert(target)
                continue
            case "cmp":
                if relative.contains(target), operands.count == 2, operands[1].type == .register,
                   let size = constants[operands[1].reg]
                {
                    found.insert(size)
                }
                continue
            case "str", "strb", "strh", "stp", "stur", "cbz", "cbnz", "tbz", "tbnz", "tst", "cmn", "ccmp":
                continue
            default:
                break
            }
            // Anything else gives the register a value that is not followed.
            constants[target] = nil
            relative.remove(target)
        }
        return found
    }

    /// The tag of AppleImage4's VMA2 MobileAsset chip, when it has one.
    func readMobileAssetTag() -> String? {
        guard let tags = mobileAssetChipTags() else { return nil }
        return String(bytes: withUnsafeBytes(of: tags.vma2.tag.bigEndian, Array.init), encoding: .ascii)
    }
}
