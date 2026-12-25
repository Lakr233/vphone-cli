// KernelCustomFirmwarePatchImage4Cryptex1.swift — CFW kernel patch: align
// AppleImage4's VMA2 Cryptex1 MobileAsset FourCC tags with iOS 27 userland.
//
// Background: On cloudOS 26.4 (vphone600) and 26.6, AppleImage4.kext tags the
// VMA2 Cryptex1 MobileAsset chip descriptors in __DATA_CONST with VMA2-specific
// FourCCs ('c1av' and 'c1dv'), even though both descriptors already carry all
// five nonce slot handles (including handle 0x5 / 'vnum'). Starting in iOS 27
// (libimg4 / mobileassetd) and cloudOS 27.2, Apple unified the VMA2 descriptors
// with AP's 'c1ma' and 'c1md' tags. When an iOS 27 or iPadOS 27 userland boots
// on the 26.4 kernel, mobileassetd fails Secure MobileAsset Cryptex
// personalization with:
//   AppleImage4: failed to resolve nonce slot handle: fourcc = c1ma, handle = 0x5
//   SecureMobileAssetErrorDomain Code=102 "image4_environment_generate_nonce_proposal() failed"
//
// Reveal (zero hardcoded offsets):
//  1. Locate the exact NUL-bounded C strings "CHIP_CRYPTEX1_MOBILE_ASSET_VMA2"
//     and "CHIP_CRYPTEX1_MOBILE_ASSET_DFU_VMA2" (unique in the image).
//  2. Scan 8-byte-aligned descriptors in __DATA_CONST whose +0x08 non-auth
//     rebase pointer resolves to those strings, with +0x04 == 0 and +0x10 == 1.
//  3. Self-guard if both descriptors already carry 'c1ma' and 'c1md' (cloudOS 27.2).
//  4. Otherwise require 'c1av' / 'c1dv' and the one-way peer link from VMA2 +0x50
//     to DFU_VMA2 (with DFU_VMA2 +0x50 == NULL), then rewrite both 4-byte FourCCs.

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    /// AppleImage4's VMA2 MobileAsset chips: where each descriptor is, and its tag.
    typealias MobileAssetChipTags = (vma2: (offset: Int, tag: UInt32), dfu: (offset: Int, tag: UInt32))

    /// Find every exact NUL-bounded C-string occurrence in the working buffer.
    func findExactCStringOffsets(_ string: String) -> [Int] {
        var needle = Data(string.utf8)
        needle.append(0)
        var offsets: [Int] = []
        var searchStart = 0
        while let range = buffer.data.range(of: needle, in: searchStart ..< buffer.count) {
            if range.lowerBound == 0 || buffer.data[range.lowerBound - 1] == 0 {
                offsets.append(range.lowerBound)
            }
            searchStart = range.upperBound
        }
        return offsets
    }

    /// Decode an ARM64E_KERNEL plain non-auth chained rebase pointer (or raw
    /// unchained kernel VA) to a file offset.
    func decodeNonAuthRebaseFileOffset(_ raw: UInt64) -> Int? {
        guard raw != 0 else { return nil }
        if (raw >> 48) == 0xFFFF {
            return vaToFileOffset(raw)
        }
        // ARM64E_KERNEL plain rebase: bit 63 (auth) == 0, bit 62 (bind) == 0.
        guard (raw & (UInt64(3) << 62)) == 0 else { return nil }
        let low43 = raw & 0x0000_07FF_FFFF_FFFF
        let high8 = (raw >> 43) & 0xFF
        let targetVA = high8 == 0 ? (baseVA &+ low43) : ((high8 << 56) | low43)
        return vaToFileOffset(targetVA)
    }

    /// Both chip descriptors, found by the names they point at, or nil when they are
    /// not there or not unique.
    func mobileAssetChipTags() -> MobileAssetChipTags? {
        let vma2Names = findExactCStringOffsets("CHIP_CRYPTEX1_MOBILE_ASSET_VMA2")
        let dfuNames = findExactCStringOffsets("CHIP_CRYPTEX1_MOBILE_ASSET_DFU_VMA2")
        guard vma2Names.count == 1, dfuNames.count == 1 else {
            log("  [-] VMA2 MobileAsset chip name strings not unique (vma2=\(vma2Names.count), dfu=\(dfuNames.count))")
            return nil
        }
        var vma2Hits: [Int] = []
        var dfuHits: [Int] = []
        for segment in segments where segment.name.hasSuffix("DATA_CONST") {
            let start = Int(segment.fileOffset)
            for off in stride(from: start, to: min(start + Int(segment.fileSize), buffer.count) - 0x57, by: 8)
                where buffer.readU32(at: off + 0x04) == 0 && buffer.readU64(at: off + 0x10) == 1
            {
                let name = decodeNonAuthRebaseFileOffset(buffer.readU64(at: off + 0x08))
                if name == vma2Names[0] {
                    vma2Hits.append(off)
                } else if name == dfuNames[0] {
                    dfuHits.append(off)
                }
            }
        }
        guard vma2Hits.count == 1, dfuHits.count == 1 else {
            log("  [-] VMA2 MobileAsset chip descriptors not unique (vma2=\(vma2Hits.count), dfu=\(dfuHits.count))")
            return nil
        }
        return ((vma2Hits[0], buffer.readU32(at: vma2Hits[0])), (dfuHits[0], buffer.readU32(at: dfuHits[0])))
    }

    private static let c1avTag: UInt32 = 0x6331_6176 // 'c1av'
    private static let c1dvTag: UInt32 = 0x6331_6476 // 'c1dv'
    private static let c1maTag: UInt32 = 0x6331_6D61 // 'c1ma'
    private static let c1mdTag: UInt32 = 0x6331_6D64 // 'c1md'

    // MARK: - Patch

    @discardableResult
    public func patchImage4Cryptex1MobileAssetFourCC() -> Bool {
        let identifier = FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2
        guard gate.isEnabled(identifier) else { return false }

        log("\n[CFW]AppleImage4 VMA2 Cryptex1 MobileAsset FourCCs c1av/c1dv -> c1ma/c1md (iOS 27)")

        guard let chips = mobileAssetChipTags() else { return false }
        let (vma2Off, vma2Tag) = chips.vma2
        let (dfuOff, dfuTag) = chips.dfu

        if vma2Tag == Self.c1maTag, dfuTag == Self.c1mdTag {
            log("  [*] AppleImage4 already uses unified c1ma/c1md VMA2 tags; skipping")
            patchesInPlace.insert(FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2)
            return false
        }

        guard vma2Tag == Self.c1avTag, dfuTag == Self.c1dvTag else {
            log(String(format: "  [-] unexpected VMA2 FourCC tags (vma2=0x%08x, dfu=0x%08x)", vma2Tag, dfuTag))
            return false
        }

        guard decodeNonAuthRebaseFileOffset(buffer.readU64(at: vma2Off + 0x50)) == dfuOff,
              buffer.readU64(at: dfuOff + 0x50) == 0
        else {
            log("  [-] VMA2 -> DFU_VMA2 peer link mismatch at +0x50")
            return false
        }

        emit(
            vma2Off,
            ARM64.encodeU32(Self.c1maTag),
            patchID: "\(identifier).vma2",
            virtualAddress: fileOffsetToVA(vma2Off),
            description: "CHIP_CRYPTEX1_MOBILE_ASSET_VMA2 fourcc c1av -> c1ma [iOS 27 MobileAsset Cryptex1 nonce slot]",
        )
        emit(
            dfuOff,
            ARM64.encodeU32(Self.c1mdTag),
            patchID: "\(identifier).dfu_vma2",
            virtualAddress: fileOffsetToVA(dfuOff),
            description: "CHIP_CRYPTEX1_MOBILE_ASSET_DFU_VMA2 fourcc c1dv -> c1md [iOS 27 MobileAsset Cryptex1 DFU nonce slot]",
        )
        return true
    }
}
