// KernelImage4Cryptex1Tests.swift — Tests for kernel-cfw-image4_cryptex1_vma2
// (aligning AppleImage4's VMA2 Cryptex1 MobileAsset FourCCs c1av/c1dv -> c1ma/c1md).

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("kernel-cfw-image4_cryptex1_vma2")
struct KernelImage4Cryptex1Tests {
    // MARK: - Constants

    static let baseVA: UInt64 = 0xFFFF_FE00_0700_4000
    static let textFileOff = 0
    static let textSize = 0x2000
    // Intentionally place __DATA_CONST at vmaddr - baseVA != fileoff to verify
    // VA-based ARM64E_KERNEL non-auth chained rebase decoding.
    static let dataConstFileOff = 0x2000
    static let dataConstVMOffset: UInt64 = 0x4000
    static let dataConstSize = 0x1000

    static let c1av: UInt32 = 0x6331_6176
    static let c1dv: UInt32 = 0x6331_6476
    static let c1ma: UInt32 = 0x6331_6D61
    static let c1md: UInt32 = 0x6331_6D64

    // MARK: - Synthetic Mach-O

    struct SyntheticImage {
        let data: Data
        let apVmaOff: Int
        let apDfuOff: Int
        let vma2Off: Int
        let dfuVma2Off: Int
    }

    static func encodePlainRebase(targetVA: UInt64, next: UInt64 = 6) -> UInt64 {
        let offsetFromBase = targetVA &- baseVA
        return (next << 51) | (offsetFromBase & 0x0000_07FF_FFFF_FFFF)
    }

    static func syntheticKernel(
        vma2Tag: UInt32 = c1av,
        dfuVma2Tag: UInt32 = c1dv,
        vma2PeerMatchesDFU: Bool = true,
        dfuVma2PeerZero: Bool = true,
    ) -> SyntheticImage {
        var bytes = [UInt8](repeating: 0, count: dataConstFileOff + dataConstSize)

        func writeU32(_ value: UInt32, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) {
                bytes.replaceSubrange(offset ..< offset + 4, with: $0)
            }
        }
        func writeU64(_ value: UInt64, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) {
                bytes.replaceSubrange(offset ..< offset + 8, with: $0)
            }
        }
        func writeSegment(
            at offset: Int,
            name: String,
            vmAddr: UInt64,
            vmSize: UInt64,
            fileOff: UInt64,
            fileSize: UInt64,
            prot: UInt32,
        ) {
            writeU32(0x19, at: offset) // LC_SEGMENT_64
            writeU32(72, at: offset + 4)
            let nameBytes = Array(name.utf8.prefix(16))
            bytes.replaceSubrange(offset + 8 ..< offset + 8 + nameBytes.count, with: nameBytes)
            writeU64(vmAddr, at: offset + 24)
            writeU64(vmSize, at: offset + 32)
            writeU64(fileOff, at: offset + 40)
            writeU64(fileSize, at: offset + 48)
            writeU32(prot, at: offset + 56)
            writeU32(prot, at: offset + 60)
            writeU32(0, at: offset + 64)
            writeU32(0, at: offset + 68)
        }

        // Mach-O 64-bit header (2 LC_SEGMENT_64 commands = 144 bytes)
        writeU32(0xFEED_FACF, at: 0)
        writeU32(0x0100_000C, at: 4)
        writeU32(2, at: 8)
        writeU32(2, at: 12)
        writeU32(2, at: 16) // ncmds
        writeU32(144, at: 20) // sizeofcmds
        writeSegment(
            at: 32,
            name: "__TEXT",
            vmAddr: baseVA,
            vmSize: UInt64(textSize),
            fileOff: UInt64(textFileOff),
            fileSize: UInt64(textSize),
            prot: 5,
        )
        writeSegment(
            at: 104,
            name: "__DATA_CONST",
            vmAddr: baseVA + dataConstVMOffset,
            vmSize: UInt64(dataConstSize),
            fileOff: UInt64(dataConstFileOff),
            fileSize: UInt64(dataConstSize),
            prot: 3,
        )

        // C-strings in __TEXT
        func writeCString(_ string: String, at offset: Int) -> UInt64 {
            let utf8 = Array(string.utf8)
            bytes.replaceSubrange(offset ..< offset + utf8.count, with: utf8)
            bytes[offset + utf8.count] = 0
            return baseVA + UInt64(offset - textFileOff)
        }

        let apNameVA = writeCString("CHIP_CRYPTEX1_MOBILE_ASSET", at: 0x400)
        let apDfuNameVA = writeCString("CHIP_CRYPTEX1_MOBILE_ASSET_DFU", at: 0x440)
        let vma2NameVA = writeCString("CHIP_CRYPTEX1_MOBILE_ASSET_VMA2", at: 0x480)
        let dfuVma2NameVA = writeCString("CHIP_CRYPTEX1_MOBILE_ASSET_DFU_VMA2", at: 0x4C0)

        func dataConstVA(_ fileOff: Int) -> UInt64 {
            baseVA + dataConstVMOffset + UInt64(fileOff - dataConstFileOff)
        }

        let apDfuOff = dataConstFileOff + 0x080
        let apVmaOff = dataConstFileOff + 0x100
        let dfuVma2Off = dataConstFileOff + 0x180
        let vma2Off = dataConstFileOff + 0x200

        // AP descriptors (already c1ma / c1md — must remain untouched)
        writeU32(c1md, at: apDfuOff)
        writeU64(encodePlainRebase(targetVA: apDfuNameVA), at: apDfuOff + 0x08)
        writeU64(1, at: apDfuOff + 0x10)

        writeU32(c1ma, at: apVmaOff)
        writeU64(encodePlainRebase(targetVA: apNameVA), at: apVmaOff + 0x08)
        writeU64(1, at: apVmaOff + 0x10)
        writeU64(encodePlainRebase(targetVA: dataConstVA(apDfuOff), next: 4), at: apVmaOff + 0x50)

        // VMA2 descriptors
        writeU32(dfuVma2Tag, at: dfuVma2Off)
        writeU64(encodePlainRebase(targetVA: dfuVma2NameVA), at: dfuVma2Off + 0x08)
        writeU64(1, at: dfuVma2Off + 0x10)
        writeU64(dfuVma2PeerZero ? 0 : encodePlainRebase(targetVA: dataConstVA(vma2Off)), at: dfuVma2Off + 0x50)

        writeU32(vma2Tag, at: vma2Off)
        writeU64(encodePlainRebase(targetVA: vma2NameVA), at: vma2Off + 0x08)
        writeU64(1, at: vma2Off + 0x10)
        let vma2PeerTarget = vma2PeerMatchesDFU ? dataConstVA(dfuVma2Off) : dataConstVA(apDfuOff)
        writeU64(encodePlainRebase(targetVA: vma2PeerTarget, next: 4), at: vma2Off + 0x50)

        return SyntheticImage(
            data: Data(bytes),
            apVmaOff: apVmaOff,
            apDfuOff: apDfuOff,
            vma2Off: vma2Off,
            dfuVma2Off: dfuVma2Off,
        )
    }

    // MARK: - Plan & Applicability

    @Test func `gate targets an iOS 27 userland on a cloudOS 26 point 4 kernel`() throws {
        let id = FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2
        for (base, cloud, expected) in [
            ("27.0.1", "26.4", true),
            ("27.2", "26.4", true),
            ("27.2", "27.2", false),
            ("26.6.2", "26.4", false),
        ] {
            let plan = try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(base),
                cloudOS: VPhoneVersion(cloud),
            )
            #expect(plan.isEnabled(id) == expected, "\(base)/\(cloud)")
        }

        let blocked = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: VPhoneVersion("27.0.1"),
            cloudOS: VPhoneVersion("26.4"),
            blocked: [id],
        )
        #expect(!blocked.isEnabled(id))
    }

    // MARK: - Synthetic Patch Tests

    @Test func `rewrites VMA2 c1av and c1dv to c1ma and c1md without touching AP descriptors`() throws {
        let image = Self.syntheticKernel()
        let patcher = KernelCustomFirmwarePatcher(data: image.data, verbose: false)
        patcher.parseMachO()

        #expect(patcher.patchImage4Cryptex1MobileAssetFourCC())
        #expect(patcher.patches.count == 2)

        let vma2 = try #require(patcher.patches.first { $0.patchID == "\(FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2).vma2" })
        #expect(vma2.fileOffset == image.vma2Off)
        #expect(vma2.originalBytes == ARM64.encodeU32(Self.c1av))
        #expect(vma2.patchedBytes == ARM64.encodeU32(Self.c1ma))

        let dfu = try #require(patcher.patches.first { $0.patchID == "\(FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2).dfu_vma2" })
        #expect(dfu.fileOffset == image.dfuVma2Off)
        #expect(dfu.originalBytes == ARM64.encodeU32(Self.c1dv))
        #expect(dfu.patchedBytes == ARM64.encodeU32(Self.c1md))

        // AP descriptors and adjacent +0x04 / +0x08 words remain intact.
        let patched = patcher.patchedData
        #expect(patched.loadLE(UInt32.self, at: image.apVmaOff) == Self.c1ma)
        #expect(patched.loadLE(UInt32.self, at: image.apDfuOff) == Self.c1md)
        #expect(patched.loadLE(UInt32.self, at: image.vma2Off + 4) == 0)
        #expect(patched.loadLE(UInt64.self, at: image.vma2Off + 8) == image.data.loadLE(UInt64.self, at: image.vma2Off + 8))
    }

    @Test func `self-guards cleanly when tags are already c1ma and c1md`() {
        let image = Self.syntheticKernel()
        let patcher = KernelCustomFirmwarePatcher(data: image.data, verbose: false)
        patcher.parseMachO()
        #expect(patcher.patchImage4Cryptex1MobileAssetFourCC())

        let second = KernelCustomFirmwarePatcher(data: patcher.patchedData, verbose: false)
        second.parseMachO()
        #expect(!second.patchImage4Cryptex1MobileAssetFourCC())
        #expect(second.patches.isEmpty)
    }

    @Test func `refuses mismatched peer link or unexpected FourCC without partial edits`() {
        let cases: [SyntheticImage] = [
            Self.syntheticKernel(vma2PeerMatchesDFU: false),
            Self.syntheticKernel(dfuVma2PeerZero: false),
            Self.syntheticKernel(vma2Tag: 0x4142_4344),
        ]
        for image in cases {
            let patcher = KernelCustomFirmwarePatcher(data: image.data, verbose: false)
            patcher.parseMachO()
            #expect(!patcher.patchImage4Cryptex1MobileAssetFourCC())
            #expect(patcher.patches.isEmpty)
            #expect(patcher.patchedData == image.data)
        }
    }

    // MARK: - Real Kernels

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["VPHONE_VP600_KERNEL"] != nil,
        "VPHONE_VP600_KERNEL is not set; point it at a kernelcache.*.vphone600 to run",
    ))
    func `patches a real vphone600 26 point 4 kernel`() throws {
        let path = try #require(ProcessInfo.processInfo.environment["VPHONE_VP600_KERNEL"])
        let (payload, _) = try IM4PHandler.load(contentsOf: URL(fileURLWithPath: path))

        let patcher = KernelCustomFirmwarePatcher(data: payload, verbose: true)
        patcher.parseMachO()
        #expect(patcher.patchImage4Cryptex1MobileAssetFourCC())
        #expect(patcher.patches.count == 2)

        let vma2 = try #require(patcher.patches.first { $0.patchID == "\(FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2).vma2" })
        let dfu = try #require(patcher.patches.first { $0.patchID == "\(FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2).dfu_vma2" })
        #expect(vma2.originalBytes == ARM64.encodeU32(Self.c1av))
        #expect(vma2.patchedBytes == ARM64.encodeU32(Self.c1ma))
        #expect(dfu.originalBytes == ARM64.encodeU32(Self.c1dv))
        #expect(dfu.patchedBytes == ARM64.encodeU32(Self.c1md))

        let second = KernelCustomFirmwarePatcher(data: patcher.patchedData, verbose: false)
        second.parseMachO()
        #expect(!second.patchImage4Cryptex1MobileAssetFourCC())
        #expect(second.patches.isEmpty)
    }

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["VPHONE_MIX27_KERNEL"] != nil,
        "VPHONE_MIX27_KERNEL is not set; point it at a 27.2_24B119 mixed kernelcache to run",
    ))
    func `self-guards on a cloudOS 27 point 2 mixed kernelcache`() throws {
        let path = try #require(ProcessInfo.processInfo.environment["VPHONE_MIX27_KERNEL"])
        let (payload, _) = try IM4PHandler.load(contentsOf: URL(fileURLWithPath: path))

        let patcher = KernelCustomFirmwarePatcher(data: payload, verbose: true)
        patcher.parseMachO()
        #expect(!patcher.patchImage4Cryptex1MobileAssetFourCC())
        #expect(patcher.patches.isEmpty)
    }
}
