// VMAppleKRWAnchorStamper.swift — Stamp link-time kernel addresses into dev.owngoal.libvmapplekrw.
//
// An arm64e MH_FILESET kernel collection assigns fixed unslid virtual addresses to
// the collection, the kernel (`com.apple.kernel`), and every linked kext. libvmapplekrw
// embeds a 56-byte little-endian anchor in its `__TEXT,__const` section carrying
// `VMAPPLEKRW_ANCHOR_MAGIC` and version 1. Stamping the unslid addresses and kernel
// LC_UUID right after kmutil links the collection lets the kext derive the runtime
// KASLR slide (`&gVMAppleKRWAnchor - unslid_self_va`) and locate the slid kernel and
// collection bases without symbol imports.

import Foundation
import VPhonePatchKit

public enum VMAppleKRWAnchorStamper {
    /// Bundle identifier of the linked libvmapplekrw kext fileset entry.
    public static let bundleIdentifier = "dev.owngoal.libvmapplekrw"

    /// `VMAPPLEKRW_ANCHOR_MAGIC` (`0x57524B4E45504F4FULL`).
    public static let magic: UInt64 = 0x5752_4B4E_4550_4F4F

    /// Anchor wire format version supported by this stamper.
    public static let supportedVersion: UInt32 = 1

    /// `VMAPPLEKRW_ANCHOR_FLAG_POPULATED` — unslid addresses were stamped by the linker pipeline.
    public static let flagPopulated: UInt32 = 1 << 0

    /// `VMAPPLEKRW_ANCHOR_FLAG_HAS_UUID` — `kernel_uuid` was populated from `com.apple.kernel` `LC_UUID`.
    public static let flagHasUUID: UInt32 = 1 << 1

    /// Byte size of the packed little-endian anchor structure:
    /// `magic: u64` (8) + `version: u32` (4) + `flags: u32` (4)
    /// + `unslid_self_va: u64` (8) + `unslid_kernel_base: u64` (8)
    /// + `unslid_kc_base: u64` (8) + `kernel_uuid: [u8; 16]` (16) = 56 bytes.
    public static let anchorSize = 56

    static let magicOffset = 0
    static let versionOffset = 8
    static let flagsOffset = 12
    static let unslidSelfVAOffset = 16
    static let unslidKernelBaseOffset = 24
    static let unslidKCBaseOffset = 32
    static let kernelUUIDOffset = 40

    public struct Anchor: Equatable, Sendable {
        public let magic: UInt64
        public let version: UInt32
        public let flags: UInt32
        public let unslidSelfVA: UInt64
        public let unslidKernelBase: UInt64
        public let unslidKCBase: UInt64
        public let kernelUUID: [UInt8]

        public init(
            magic: UInt64,
            version: UInt32,
            flags: UInt32,
            unslidSelfVA: UInt64,
            unslidKernelBase: UInt64,
            unslidKCBase: UInt64,
            kernelUUID: [UInt8],
        ) {
            self.magic = magic
            self.version = version
            self.flags = flags
            self.unslidSelfVA = unslidSelfVA
            self.unslidKernelBase = unslidKernelBase
            self.unslidKCBase = unslidKCBase
            self.kernelUUID = kernelUUID
        }
    }

    public struct StampResult: Equatable, Sendable {
        public let payload: Data
        public let fileOffset: Int
        public let anchor: Anchor
    }

    /// Stamp `unslid_self_va`, `unslid_kernel_base`, `unslid_kc_base`, and
    /// `kernel_uuid` into the unique anchor inside `dev.owngoal.libvmapplekrw`'s
    /// `__TEXT,__const` section of a decompressed `MH_FILESET` kernel collection.
    public static func stamp(in payload: Data) throws -> StampResult {
        let collection = try KDKKernelCollection(payload)
        let unslidKCBase = collection.baseAddress
        guard unslidKCBase != 0 else {
            throw PatcherError.invalidFormat("kernel collection has no __TEXT segment base address")
        }

        let kernelImage = try collection.image(KDKKernelCollection.kernelIdentifier)
        let unslidKernelBase = kernelImage.baseAddress
        guard unslidKernelBase != 0 else {
            throw PatcherError.invalidFormat("\(KDKKernelCollection.kernelIdentifier) has no __TEXT segment base address")
        }
        guard let kernelUUID = try collection.kernelUUID(), kernelUUID.count == 16 else {
            throw PatcherError.invalidFormat("\(KDKKernelCollection.kernelIdentifier) has no LC_UUID")
        }

        let location = try locateAnchor(in: collection)
        let fileOffset = location.fileOffset
        let version = try collection.bytes.u32(fileOffset + versionOffset)
        guard version == supportedVersion else {
            throw PatcherError.invalidFormat(
                "libvmapplekrw anchor version \(version) is unsupported (expected \(supportedVersion))",
            )
        }
        let existingFlags = try collection.bytes.u32(fileOffset + flagsOffset)
        let flags = existingFlags | flagPopulated | flagHasUUID
        let unslidSelfVA = location.virtualAddress

        var bytes = [UInt8](payload)
        bytes.setLE(flags, at: fileOffset + flagsOffset)
        bytes.setLE(unslidSelfVA, at: fileOffset + unslidSelfVAOffset)
        bytes.setLE(unslidKernelBase, at: fileOffset + unslidKernelBaseOffset)
        bytes.setLE(unslidKCBase, at: fileOffset + unslidKCBaseOffset)
        bytes.replaceSubrange(
            fileOffset + kernelUUIDOffset ..< fileOffset + kernelUUIDOffset + 16,
            with: kernelUUID,
        )

        let anchor = Anchor(
            magic: magic,
            version: version,
            flags: flags,
            unslidSelfVA: unslidSelfVA,
            unslidKernelBase: unslidKernelBase,
            unslidKCBase: unslidKCBase,
            kernelUUID: kernelUUID,
        )
        return StampResult(payload: Data(bytes), fileOffset: fileOffset, anchor: anchor)
    }

    /// Convenience wrapper returning only the stamped `MH_FILESET` payload bytes.
    public static func stampPayload(_ payload: Data) throws -> Data {
        try stamp(in: payload).payload
    }

    /// Read and decode the unique libvmapplekrw anchor from a decompressed `MH_FILESET`
    /// kernel collection.
    public static func readAnchor(in payload: Data) throws -> Anchor {
        let collection = try KDKKernelCollection(payload)
        let location = try locateAnchor(in: collection)
        let fileOffset = location.fileOffset
        let readMagic = try collection.bytes.u64(fileOffset + magicOffset)
        let version = try collection.bytes.u32(fileOffset + versionOffset)
        guard version == supportedVersion else {
            throw PatcherError.invalidFormat(
                "libvmapplekrw anchor version \(version) is unsupported (expected \(supportedVersion))",
            )
        }
        let flags = try collection.bytes.u32(fileOffset + flagsOffset)
        let unslidSelfVA = try collection.bytes.u64(fileOffset + unslidSelfVAOffset)
        let unslidKernelBase = try collection.bytes.u64(fileOffset + unslidKernelBaseOffset)
        let unslidKCBase = try collection.bytes.u64(fileOffset + unslidKCBaseOffset)
        let kernelUUID = try collection.bytes.bytes(fileOffset + kernelUUIDOffset, 16)
        return Anchor(
            magic: readMagic,
            version: version,
            flags: flags,
            unslidSelfVA: unslidSelfVA,
            unslidKernelBase: unslidKernelBase,
            unslidKCBase: unslidKCBase,
            kernelUUID: kernelUUID,
        )
    }

    // MARK: - Anchor Lookup

    private struct AnchorLocation {
        let fileOffset: Int
        let virtualAddress: UInt64
    }

    private static func locateAnchor(in collection: KDKKernelCollection) throws -> AnchorLocation {
        let kextImage = try collection.image(bundleIdentifier)
        guard let constSection = kextImage.sections.first(where: {
            $0.segmentName == "__TEXT" && $0.name == "__const"
        }) else {
            throw PatcherError.invalidFormat(
                "\(bundleIdentifier) has no __TEXT,__const section for the libvmapplekrw anchor",
            )
        }

        let sectionOffset = try Int(collection.offset(of: constSection.address))
        guard let sectionSize = Int(exactly: constSection.size) else {
            throw PatcherError.invalidFormat("\(bundleIdentifier) __TEXT,__const size overflows host integer range")
        }
        try collection.bytes.check(sectionOffset, sectionSize)
        guard sectionSize >= 8 else {
            throw PatcherError.patchSiteNotFound(
                "libvmapplekrw anchor magic not found in \(bundleIdentifier) __TEXT,__const (section too small: \(sectionSize) bytes)",
            )
        }

        let sectionBytes = try collection.bytes.bytes(sectionOffset, sectionSize)
        var magicBytes: [UInt8] = []
        magicBytes.reserveCapacity(8)
        magicBytes.appendLE(magic)

        var matches: [Int] = []
        let limit = sectionSize - 8
        for offset in 0 ... limit {
            if sectionBytes[offset] == magicBytes[0],
               sectionBytes[offset ..< offset + 8].elementsEqual(magicBytes)
            {
                matches.append(offset)
            }
        }

        guard !matches.isEmpty else {
            throw PatcherError.patchSiteNotFound(
                "libvmapplekrw anchor magic 0x\(String(magic, radix: 16)) not found in \(bundleIdentifier) __TEXT,__const",
            )
        }
        guard matches.count == 1, let localOffset = matches.first else {
            throw PatcherError.invalidFormat(
                "found \(matches.count) libvmapplekrw anchor magics in \(bundleIdentifier) __TEXT,__const; expected exactly 1",
            )
        }
        guard localOffset + anchorSize <= sectionSize else {
            throw PatcherError.invalidFormat(
                "libvmapplekrw anchor at __TEXT,__const+0x\(String(localOffset, radix: 16)) is truncated (need \(anchorSize) bytes, section size \(sectionSize))",
            )
        }

        return AnchorLocation(
            fileOffset: sectionOffset + localOffset,
            virtualAddress: constSection.address &+ UInt64(localOffset),
        )
    }
}
