@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("VMAppleKRW anchor stamper")
struct VMAppleKRWAnchorStamperTests {
    static let kcBase: UInt64 = 0xFFFF_FE00_0700_0000
    static let kernelOffset: UInt64 = 0x1000
    static let kextOffset: UInt64 = 0x2000
    static let constOffset: UInt64 = 0x2800
    static let constSize: UInt64 = 0x100
    static let sampleUUID: [UInt8] = [
        0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
        0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x01,
    ]

    /// Build a minimal synthetic `MH_FILESET` kernel collection containing
    /// `com.apple.kernel` (with `LC_UUID`) and `dev.owngoal.libvmapplekrw` (with `__TEXT,__const`).
    static func syntheticCollection(
        constContents: [UInt8],
        includeVMAppleKRW: Bool = true,
        includeConstSection: Bool = true,
        includeKernelUUID: Bool = true,
    ) -> Data {
        func section(_ segment: String, _ name: String, _ off: UInt64, _ size: UInt64) -> KDKMachO.Section {
            .init(
                name: name,
                segmentName: segment,
                address: kcBase + off,
                size: size,
                offset: UInt32(off),
                align: 3,
                relocationOffset: 0,
                relocationCount: 0,
                flags: 0,
                reserved1: 0,
                reserved2: 0,
                reserved3: 0,
            )
        }

        func segment(_ name: String, _ off: UInt64, _ size: UInt64, _ sections: [KDKMachO.Section] = []) -> [UInt8] {
            var bytes: [UInt8] = []
            KDKMachO.write(
                .init(
                    command: KDKMachO.lcSegment64,
                    commandSize: UInt32(72 + 80 * sections.count),
                    name: name,
                    address: kcBase + off,
                    memorySize: size,
                    fileOffset: off,
                    fileSize: size,
                    maxProtection: 5,
                    initialProtection: 5,
                    sectionCount: UInt32(sections.count),
                    flags: 0,
                    sections: sections,
                ),
                to: &bytes,
            )
            return bytes
        }

        func header(_ type: UInt32, _ loads: [[UInt8]]) -> [UInt8] {
            let flat = loads.flatMap(\.self)
            return KDKMachO.Header(
                magic: KDKMachO.magic64,
                cpuType: 0x0100_000C,
                cpuSubtype: 2,
                fileType: type,
                commandCount: UInt32(loads.count),
                commandsSize: UInt32(flat.count),
                flags: type == KDKMachO.mhFileset ? 0 : KDKMachO.mhDylibInCache,
                reserved: 0,
            ).bytes + flat
        }

        func filesetEntry(_ id: String, offset: UInt64) -> [UInt8] {
            var raw: [UInt8] = []
            let nameBytes = Array((id + "\0").utf8)
            let totalSize = ((32 + nameBytes.count) + 7) & ~7
            raw.appendLE(KDKMachO.lcFilesetEntry)
            raw.appendLE(UInt32(totalSize))
            raw.appendLE(kcBase + offset)
            raw.appendLE(offset)
            raw.appendLE(UInt32(32))
            raw.appendLE(UInt32(0))
            raw += nameBytes
            raw += [UInt8](repeating: 0, count: totalSize - raw.count)
            return raw
        }

        func uuidCommand(_ uuid: [UInt8]) -> [UInt8] {
            var raw: [UInt8] = []
            raw.appendLE(KDKMachO.lcUUID)
            raw.appendLE(UInt32(24))
            raw += uuid
            return raw
        }

        var bytes = [UInt8](repeating: 0, count: 0x4000)

        var topLoads: [[UInt8]] = [
            segment("__TEXT", 0, 0x4000),
            filesetEntry(KDKKernelCollection.kernelIdentifier, offset: kernelOffset),
        ]
        if includeVMAppleKRW {
            topLoads.append(filesetEntry(VMAppleKRWAnchorStamper.bundleIdentifier, offset: kextOffset))
        }
        let top = header(KDKMachO.mhFileset, topLoads)
        bytes.replaceSubrange(0 ..< top.count, with: top)

        var kernelLoads: [[UInt8]] = [
            segment("__TEXT", kernelOffset, 0x1000),
        ]
        if includeKernelUUID {
            kernelLoads.append(uuidCommand(sampleUUID))
        }
        let kernelImage = header(0x2, kernelLoads)
        bytes.replaceSubrange(Int(kernelOffset) ..< Int(kernelOffset) + kernelImage.count, with: kernelImage)

        if includeVMAppleKRW {
            let sections = includeConstSection ? [section("__TEXT", "__const", constOffset, constSize)] : []
            let kextImage = header(0xB, [segment("__TEXT", kextOffset, 0x1000, sections)])
            bytes.replaceSubrange(Int(kextOffset) ..< Int(kextOffset) + kextImage.count, with: kextImage)
            if includeConstSection {
                bytes.replaceSubrange(Int(constOffset) ..< Int(constOffset) + constContents.count, with: constContents)
            }
        }

        return Data(bytes)
    }

    static func blankAnchor(version: UInt32 = VMAppleKRWAnchorStamper.supportedVersion, flags: UInt32 = 0xA5A5_0001) -> [UInt8] {
        var raw = [UInt8](repeating: 0, count: VMAppleKRWAnchorStamper.anchorSize)
        raw.setLE(VMAppleKRWAnchorStamper.magic, at: 0)
        raw.setLE(version, at: 8)
        raw.setLE(flags, at: 12)
        return raw
    }

    @Test("stamps unique anchor and round-trips all fields")
    func stampsUniqueAnchor() throws {
        var section = [UInt8](repeating: 0xCC, count: Int(Self.constSize))
        let anchorLocalOffset = 0x20
        let initial = Self.blankAnchor(version: 1, flags: 0x0000_0004)
        section.replaceSubrange(anchorLocalOffset ..< anchorLocalOffset + initial.count, with: initial)

        let original = Self.syntheticCollection(constContents: section)
        let result = try VMAppleKRWAnchorStamper.stamp(in: original)

        let expectedFileOffset = Int(Self.constOffset) + anchorLocalOffset
        let expectedSelfVA = Self.kcBase + Self.constOffset + UInt64(anchorLocalOffset)
        let expectedKernelBase = Self.kcBase + Self.kernelOffset
        let expectedKCBase = Self.kcBase

        #expect(result.fileOffset == expectedFileOffset)
        #expect(result.anchor.magic == VMAppleKRWAnchorStamper.magic)
        #expect(result.anchor.version == 1)
        #expect(result.anchor.flags == (0x0000_0004 | VMAppleKRWAnchorStamper.flagPopulated | VMAppleKRWAnchorStamper.flagHasUUID))
        #expect(result.anchor.unslidSelfVA == expectedSelfVA)
        #expect(result.anchor.unslidKernelBase == expectedKernelBase)
        #expect(result.anchor.unslidKCBase == expectedKCBase)
        #expect(result.anchor.kernelUUID == Self.sampleUUID)

        // Round-trip readback from the stamped MH_FILESET bytes.
        let readBack = try VMAppleKRWAnchorStamper.readAnchor(in: result.payload)
        #expect(readBack == result.anchor)

        // Surrounding bytes in __TEXT,__const remain untouched.
        let rawStamped = [UInt8](result.payload)
        #expect(rawStamped[Int(Self.constOffset) ..< expectedFileOffset].allSatisfy { $0 == 0xCC })
        #expect(rawStamped[expectedFileOffset + VMAppleKRWAnchorStamper.anchorSize ..< Int(Self.constOffset + Self.constSize)].allSatisfy { $0 == 0xCC })

        // Re-stamping an already-stamped payload is idempotent.
        let restamped = try VMAppleKRWAnchorStamper.stamp(in: result.payload)
        #expect(restamped.payload == result.payload)
        #expect(restamped.anchor == result.anchor)
    }

    @Test("throws when anchor magic is missing from __TEXT,__const")
    func throwsOnMissingMagic() {
        let emptySection = [UInt8](repeating: 0, count: Int(Self.constSize))
        let collection = Self.syntheticCollection(constContents: emptySection)
        #expect(throws: PatcherError.self) {
            _ = try VMAppleKRWAnchorStamper.stamp(in: collection)
        }
    }

    @Test("throws when anchor magic appears more than once")
    func throwsOnDuplicateMagic() {
        var section = [UInt8](repeating: 0, count: Int(Self.constSize))
        let anchor = Self.blankAnchor()
        section.replaceSubrange(0x00 ..< anchor.count, with: anchor)
        section.replaceSubrange(0x60 ..< 0x60 + anchor.count, with: anchor)
        let collection = Self.syntheticCollection(constContents: section)
        #expect(throws: PatcherError.self) {
            _ = try VMAppleKRWAnchorStamper.stamp(in: collection)
        }
    }

    @Test("throws on unsupported version, truncated anchor, missing kext, or missing kernel UUID")
    func throwsOnMalformedInputs() {
        // Unsupported version
        var badVersionSection = [UInt8](repeating: 0, count: Int(Self.constSize))
        let badVersionAnchor = Self.blankAnchor(version: 2)
        badVersionSection.replaceSubrange(0 ..< badVersionAnchor.count, with: badVersionAnchor)
        #expect(throws: PatcherError.self) {
            _ = try VMAppleKRWAnchorStamper.stamp(in: Self.syntheticCollection(constContents: badVersionSection))
        }

        // Truncated anchor near end of __TEXT,__const
        var truncatedSection = [UInt8](repeating: 0, count: Int(Self.constSize))
        var magicBytes: [UInt8] = []
        magicBytes.appendLE(VMAppleKRWAnchorStamper.magic)
        truncatedSection.replaceSubrange(Int(Self.constSize) - 16 ..< Int(Self.constSize) - 8, with: magicBytes)
        #expect(throws: PatcherError.self) {
            _ = try VMAppleKRWAnchorStamper.stamp(in: Self.syntheticCollection(constContents: truncatedSection))
        }

        // Missing VMAppleKRW fileset entry
        let validAnchor = Self.blankAnchor()
        #expect(throws: PatcherError.self) {
            _ = try VMAppleKRWAnchorStamper.stamp(in: Self.syntheticCollection(constContents: validAnchor, includeVMAppleKRW: false))
        }

        // Missing __TEXT,__const section
        #expect(throws: PatcherError.self) {
            _ = try VMAppleKRWAnchorStamper.stamp(in: Self.syntheticCollection(constContents: validAnchor, includeConstSection: false))
        }

        // Missing kernel LC_UUID
        #expect(throws: PatcherError.self) {
            _ = try VMAppleKRWAnchorStamper.stamp(in: Self.syntheticCollection(constContents: validAnchor, includeKernelUUID: false))
        }
    }
}
