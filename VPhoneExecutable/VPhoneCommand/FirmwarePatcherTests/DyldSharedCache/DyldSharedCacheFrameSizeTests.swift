// DyldSharedCacheFrameSizeTests.swift — The two swap sizes decide what a guest needs, not its release.
//
// Up to 3.4.5 the swap was converted on the releases somebody had listed. A
// release that was not listed kept a frame its kernel refuses, and the install
// called that "not looked for". These tests run the finder over a whole cache
// with a size of their own and check what it makes of the size the kernel takes.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct DyldSharedCacheFrameSizeTests {
    private typealias Patcher = DyldSharedCacheIOMFBSwapEndPatcher

    /// IOMobileFramebuffer as far as the finder reads it: the submitting
    /// function and the setters the known layout is recognised by.
    private static func cache(
        size: UInt16, architecture: String = "arm64e", function: String = Patcher.symbolName, landmarkShift: UInt32 = 0,
    ) throws -> SyntheticDyldCache {
        let landmarks = try DyldSharedCacheIOMFBSwapEndConversion.landmarks.map { landmark in
            let store = try #require(ARM64Encoder.encodeStrBUnsignedOffset(rt: 8, rn: 19, offset: landmark.offset + landmarkShift))
            return (symbol: landmark.symbol, code: ARM64.pacibsp + store + ARM64.retab)
        }
        return try SyntheticDyldCache(images: [.init(
            installName: Patcher.imagePath,
            functions: [(symbol: function, code: SwapEndFunction.assemble(size: size))] + landmarks,
        )], architecture: architecture)
    }

    private static func patch(_ directory: URL, accepted: UInt32) throws -> DyldSharedCacheIOMFBSwapEndPatch {
        try Patcher.patch(chunksDirectory: directory, targetSize: accepted, matchingKernel: true, log: nil)
    }

    private static func contents(_ directory: URL, architecture: String = "arm64e") throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent("dyld_shared_cache_\(architecture)"))
    }

    @Test
    func `A newer swap is converted once, and recognised afterwards`() throws {
        try Self.cache(size: 0x830).withDirectory { directory in
            let before = try Self.contents(directory)
            let first = try Self.patch(directory, accepted: 0x6E0)
            #expect(first.outcome == .applied)
            #expect((first.originalSize, first.targetSize) == (0x830, 0x6E0))
            let converted = try Self.contents(directory)
            #expect(converted != before)

            let second = try Self.patch(directory, accepted: 0x6E0)
            #expect(second.outcome == .alreadyInPlace)
            #expect(try Self.contents(directory) == converted)
        }
    }

    @Test
    func `An older swap is resized where only its last fields are missing`() throws {
        try Self.cache(size: 0x548).withDirectory { directory in
            try #expect(Self.patch(directory, accepted: 0x560).outcome == .applied)
            try #expect(Self.patch(directory, accepted: 0x560).originalSize == 0x560)
        }
    }

    @Test(arguments: [0x514, 0x560, 0x588, 0x6E0, 0x830])
    func `Equal sizes need nothing, and nothing is written`(size: Int) throws {
        try Self.cache(size: UInt16(size)).withDirectory { directory in
            let before = try Self.contents(directory)
            let result = try Self.patch(directory, accepted: UInt32(size))
            guard case let .notNeeded(fact) = result.outcome else {
                Issue.record("0x\(String(size, radix: 16)): \(result.outcome)")
                return
            }
            #expect(fact.contains(String(size, radix: 16, uppercase: true)))
            #expect(try Self.contents(directory) == before)
        }
    }

    /// Offered pairings that start today with a black window: they must go on
    /// installing, with a line that names both sizes.
    @Test(arguments: [(0x560, 0x588), (0x588, 0x560), (0x588, 0x6E0), (0x830, 0x588), (0x6E0, 0x830)])
    func `A pair without a known change is left out with both sizes`(sent: Int, accepted: Int) throws {
        try Self.cache(size: UInt16(sent)).withDirectory { directory in
            let before = try Self.contents(directory)
            let result = try Self.patch(directory, accepted: UInt32(accepted))
            guard case let .leftOut(leftOut) = result.outcome else {
                Issue.record("\(result.outcome)")
                return
            }
            for size in [sent, accepted] {
                #expect(leftOut.reason.contains("0x" + String(size, radix: 16, uppercase: true)))
            }
            #expect(try Self.contents(directory) == before)
            // What the verb prints is what the install reads.
            let line = try #require(result.outcome.line)
            #expect(FirmwareGuestPatchOutcome.leftOut(inOutput: "  [.] x\n\(line)\n") == leftOut)
            #expect(FirmwareGuestPatchOutcome.notNeededFact(inOutput: line) == nil)
        }
    }

    /// "Left out" is for sizes that were read. A finder that did not match
    /// throws, whatever the kernel accepts.
    @Test
    func `A function or a layout that was not found is a miss, not left out`() throws {
        let missing = try [
            Self.cache(size: 0x560, function: "_kern_SwapEndRenamed"),
            Self.cache(size: 0x830, landmarkShift: 4),
        ]
        for (cache, accepted) in zip(missing, [0x588, 0x6E0] as [UInt32]) {
            try cache.withDirectory { directory in
                let before = try Self.contents(directory)
                #expect(throws: (any Error).self) { try Self.patch(directory, accepted: accepted) }
                #expect(try Self.contents(directory) == before)
            }
        }
    }

    /// An Apple TV HD has only this cache.
    @Test
    func `A plain arm64 cache is read when it is the only one`() throws {
        try Self.cache(size: 0x588, architecture: "arm64").withDirectory { directory in
            #expect(DyldSharedCacheChunkSet.architectures(in: directory) == ["arm64"])
            guard case .notNeeded = try Self.patch(directory, accepted: 0x588).outcome else {
                Issue.record("the arm64 cache was not read")
                return
            }
            try Self.cache(size: 0x6E0).write(to: directory)
            #expect(DyldSharedCacheChunkSet.architectures(in: directory) == ["arm64e", "arm64"])
            #expect(DyldSharedCacheChunkSet.mainCacheURL(in: directory).lastPathComponent == "dyld_shared_cache_arm64e")
        }
    }

    // MARK: - The restore image

    private static let step = FirmwareRestoreImagePatchSet.frameSize

    @Test
    func `A restore image gets the same conversion, in each of its caches`() throws {
        try Self.cache(size: 0x830).withDirectory { directory in
            try Self.cache(size: 0x830, architecture: "arm64e_x1").write(to: directory)
            let result = try CryptexFilesystemPatcher.matchFrameSize(cacheDirectory: directory, accepted: 0x6E0)
            #expect(result.outcome == .applied)
            let record = try #require(result.record)
            #expect(record.patchID == Self.step)
            #expect(record.originalBytes != record.patchedBytes)
            for architecture in ["arm64e", "arm64e_x1"] {
                let chunks = try DyldSharedCacheChunkSet(directory: directory, architecture: architecture)
                let patch = try Patcher.patch(
                    chunks: chunks, resolver: DyldSharedCacheSymbolResolver(chunks: chunks),
                    targetSize: 0x6E0, matchingKernel: true, dryRun: true, log: nil,
                )
                #expect(patch.outcome == .alreadyInPlace, "\(architecture)")
            }
            // Merged again from the finished image.
            let again = try CryptexFilesystemPatcher.matchFrameSize(cacheDirectory: directory, accepted: 0x6E0)
            #expect(again.outcome == .alreadyInPlace && again.record == nil)
        }
    }

    /// `cfw install` raises both sizes, and has since those releases came out.
    /// The restore image never did, so it takes only the one whose fields were
    /// all compared.
    @Test
    func `A restore image is resized only where every field was compared`() throws {
        try Self.cache(size: 0x548).withDirectory { directory in
            let result = try CryptexFilesystemPatcher.matchFrameSize(cacheDirectory: directory, accepted: 0x560)
            #expect(result.outcome == .applied && result.record != nil)
        }
        try Self.cache(size: 0x514).withDirectory { directory in
            let before = try Self.contents(directory)
            let result = try CryptexFilesystemPatcher.matchFrameSize(cacheDirectory: directory, accepted: 0x560)
            guard case let .leftOut(leftOut) = result.outcome else {
                Issue.record("\(result.outcome)")
                return
            }
            #expect(leftOut.reason.contains("0x514") && leftOut.reason.contains("0x560") && result.record == nil)
            #expect(try Self.contents(directory) == before)
            try #expect(Self.patch(directory, accepted: 0x560).outcome == .applied)
        }
    }

    @Test
    func `A restore image without a cache, or with two that disagree, is an error`() throws {
        try Self.cache(size: 0x830).withDirectory { directory in
            try Self.cache(size: 0x6E0, architecture: "arm64e_x1").write(to: directory)
            #expect(throws: PatcherError.self) {
                try CryptexFilesystemPatcher.matchFrameSize(cacheDirectory: directory, accepted: 0x6E0)
            }
        }
        let empty = try makeScratch()
        defer { try? FileManager.default.removeItem(at: empty) }
        #expect(throws: DyldSharedCacheError.self) {
            try CryptexFilesystemPatcher.matchFrameSize(cacheDirectory: empty, accepted: 0x6E0)
        }
    }

    /// The image is open only while the merge runs, so the step is not among the
    /// records beforehand: it would count as applied whatever came of it.
    @Test
    func `The merge reports what became of the frame size`() throws {
        let root = try makeScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let patcher = makePatcher(root)
        #expect(CryptexFilesystemPatcher.steps.contains { $0.identifier == Self.step })
        #expect(try !patcher.findAll().contains { $0.patchID == Self.step })
        func reported() -> [Bool] {
            [
                patcher.recordsFromApply.contains { $0.patchID == Self.step }, patcher.patchesInPlace.contains(Self.step),
                patcher.patchesNotNeeded[Self.step] != nil, patcher.patchesLeftOut[Self.step] != nil,
            ]
        }
        #expect(reported() == [false, false, false, false])
        let cases: [(size: UInt16, accepted: UInt32, reported: [Bool])] = [
            (0x830, 0x6E0, [true, false, false, false]),
            (0x6E0, 0x6E0, [false, false, true, false]),
            (0x560, 0x588, [false, false, false, true]),
        ]
        for c in cases {
            try Self.cache(size: c.size).withDirectory { directory in
                patcher.frameSizeResult = try CryptexFilesystemPatcher.matchFrameSize(cacheDirectory: directory, accepted: c.accepted)
                #expect(reported() == c.reported, "0x\(String(c.size, radix: 16))")
            }
        }
    }

    @Test
    func `A watch keeps its caches in the system image`() throws {
        let root = try makeScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        for (product, directory) in [
            ("Watch7,18", "System/Library/Caches/com.apple.dyld"),
            ("iPhone17,3", "System/Cryptexes/OS/System/Library/Caches/com.apple.dyld"),
        ] {
            try PropertyListSerialization.data(
                fromPropertyList: ["SupportedProductTypes": [product]], format: .xml, options: 0,
            ).write(to: root.appending(path: "iPhone-BuildManifest.plist"))
            #expect(makePatcher(root).sharedCacheDirectory == directory)
        }
    }
}
