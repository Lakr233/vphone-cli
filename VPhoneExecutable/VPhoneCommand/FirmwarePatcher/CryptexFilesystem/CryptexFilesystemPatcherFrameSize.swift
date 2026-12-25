// CryptexFilesystemPatcherFrameSize.swift — The display frame in the size the guest's kernel accepts.
//
// The kernel refuses a frame whose size is not the one it was built for, and the
// VM window stays black. A cloudOS kernel is often older or newer than the
// system it runs, so both sizes are read, from the kernelcache this restore tree
// boots and from the shared cache in the mounted image, and they alone decide.
//
// `cfw install` makes the same change with `dyld-boot-iomfb_swapend`. A restore
// image is sealed, so here it has to be made before the seal. The trust cache is
// built from the image after this step and lists the cache's new cdhash.

import Foundation
import VPhoneCoreKit
import VPhonePatchKit

extension CryptexFilesystemPatcher {
    struct FrameSizeResult {
        let outcome: FirmwareGuestPatchOutcome
        /// Nil when nothing was written.
        let record: PatchRecord?
    }

    /// Where the merged image keeps its shared caches. A watch has no cryptexes.
    var sharedCacheDirectory: String {
        let caches = "System/Library/Caches/com.apple.dyld"
        return guestFamily == .watch ? caches : "System/Cryptexes/OS/\(caches)"
    }

    func matchFrameSize(targetMount: String) throws {
        // The boot components come before the filesystem, so this is the kernel
        // the guest boots, with its kext mix and patches.
        let kernelcache = try restoreDir.appending(path: FirmwarePipeline.manifestComponentPath("KernelCache", in: restoreDir))
        let accepted = try autoreleasepool {
            try IOMobileFramebufferSwapEndKernelSize.acceptedSize(in: Data(contentsOf: kernelcache))
        }
        let directory = try URL(filePath: pinTargetMount(targetMount).directory(sharedCacheDirectory).path)
        let result = try Self.matchFrameSize(cacheDirectory: directory, accepted: accepted)
        frameSizeResult = result
        switch result.outcome {
        case .applied: print("  [+] \(result.record?.patchDescription ?? "converted")")
        case .alreadyInPlace: print("  [=] already converted")
        case let .notNeeded(fact): print("  [=] not needed: \(fact)")
        // `fw patch` prints the MISSED line, with the firmware.
        case .leftOut: break
        }
    }

    /// Every shared cache under `cacheDirectory` belongs to one system, so they
    /// all need the same change.
    static func matchFrameSize(cacheDirectory: URL, accepted: UInt32) throws -> FrameSizeResult {
        let architectures = DyldSharedCacheChunkSet.architectures(in: cacheDirectory)
        guard !architectures.isEmpty else { throw DyldSharedCacheError.noChunksFound(directory: cacheDirectory.path) }
        var results: [FrameSizeResult] = []
        for architecture in architectures {
            // The cache's mappings must be gone before the image is detached.
            try autoreleasepool {
                let chunks = try DyldSharedCacheChunkSet(directory: cacheDirectory, architecture: architecture)
                let patch = try DyldSharedCacheIOMFBSwapEndPatcher.patch(
                    chunks: chunks, resolver: DyldSharedCacheSymbolResolver(chunks: chunks),
                    targetSize: accepted, matchingKernel: true, comparedLayoutsOnly: true, log: nil,
                )
                results.append(FrameSizeResult(outcome: patch.outcome, record: try record(of: patch)))
            }
        }
        guard let first = results.first, results.allSatisfy({ $0.outcome == first.outcome }) else {
            throw PatcherError.patchVerificationFailed(
                "the shared caches \(architectures.joined(separator: " and ")) submit frames of different sizes",
            )
        }
        return first
    }

    private static func record(of patch: DyldSharedCacheIOMFBSwapEndPatch) throws -> PatchRecord? {
        guard patch.sitesWritten > 0 else { return nil }
        func size(_ value: UInt32) -> String { "0x\(String(value, radix: 16, uppercase: true))" }
        return try PatchRecord(
            patchID: FirmwareRestoreImagePatchSet.frameSize,
            component: VPhoneFirmwareComponent.filesystem.rawValue,
            fileOffset: 0,
            virtualAddress: patch.siteVMA,
            originalBytes: DyldSharedCacheIOMFBSwapEndPatcher.replacement(forTargetSize: patch.originalSize),
            patchedBytes: DyldSharedCacheIOMFBSwapEndPatcher.replacement(forTargetSize: patch.targetSize),
            beforeDisasm: "mov w3, #\(size(patch.originalSize))",
            afterDisasm: "mov w3, #\(size(patch.targetSize))",
            description: "display frame \(size(patch.originalSize)) -> \(size(patch.targetSize))",
        )
    }
}
