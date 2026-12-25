import CryptoKit
import Darwin
@testable import FirmwarePatcher
import Foundation
import Testing

@Suite("Settings Software Update cache")
struct DyldSharedCacheSettingsRowsTests {
    private static func cache(_ providers: [String], checks: Int = 1) -> SyntheticDyldCache {
        let image = SyntheticSettingsImage(
            installName: "/System/Library/PrivateFrameworks/Settings/GeneralSettingsUI.framework/GeneralSettingsUI",
            providers: providers, checks: checks,
        )
        return SyntheticDyldCache(images: [.init(installName: image.installName, contents: image.data(at:))])
    }

    /// Up to 3.4.5 only the image UUID of 24A435 was accepted.
    @Test
    func `the row is found by what it is`() throws {
        try Self.cache(["SoftwareUpdateListItemProvider", "AboutListItemProvider"]).withDirectory { directory in
            let first = try DyldSharedCacheSettingsRowsPatcher.patch(in: DyldSharedCacheChunkSet(directory: directory))
            #expect(!first.alreadyPatched)
            let second = try DyldSharedCacheSettingsRowsPatcher.patch(in: DyldSharedCacheChunkSet(directory: directory))
            #expect(second.alreadyPatched && second.address == first.address)
        }
    }

    @Test
    func `a row that is missing or found twice changes nothing`() throws {
        for cache in [
            Self.cache(["AboutListItemProvider"]), Self.cache(["SoftwareUpdateListItemProvider"], checks: 2),
            Self.cache(["SoftwareUpdateListItemProvider"], checks: 0),
        ] {
            try cache.withDirectory { directory in
                let file = directory.appendingPathComponent(SyntheticDyldCache.chunkName)
                let before = try Data(contentsOf: file)
                #expect(throws: (any Error).self) {
                    try DyldSharedCacheSettingsRowsPatcher.patch(in: DyldSharedCacheChunkSet(directory: directory))
                }
                #expect(try Data(contentsOf: file) == before)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VPHONE_SETTINGS_CACHE_FIXTURE"] != nil))
    func `fixture patch repeat and undo`() throws {
        let fm = FileManager.default
        let source = try URL(fileURLWithPath: #require(ProcessInfo.processInfo.environment["VPHONE_SETTINGS_CACHE_FIXTURE"]))
        let work = fm.temporaryDirectory.appendingPathComponent("settings-cache-test-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        for url in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            where url.lastPathComponent.hasPrefix("dyld_shared_cache_arm64e")
        {
            let to = work.appendingPathComponent(url.lastPathComponent)
            guard clonefile(url.path, to.path, 0) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        let chunks = try DyldSharedCacheChunkSet(directory: work, captureUndo: true)
        let dry = try DyldSharedCacheSettingsRowsPatcher.patch(in: chunks, dryRun: true)
        #expect(!dry.alreadyPatched)
        #expect(chunks.takeUndoLog()?.records.isEmpty == true)
        let (file, _) = try chunks.fileRange(of: DyldSharedCacheWriteSpan(vma: dry.address, length: 4))
        let original = try Data(contentsOf: file)
        _ = try DyldSharedCacheSettingsRowsPatcher.patch(in: chunks)
        let patched = try Data(contentsOf: file)
        #expect(SHA256.hash(data: patched).map { String(format: "%02x", $0) }.joined()
            == "dd79a85eb90dbe9dab116220ad2a5cde32109054e6f8bef5bee9e131690240c4")
        var undo = try #require(chunks.takeUndoLog())
        #expect(undo.records.count == 1)
        undo.stamp(patchID: FirmwareGuestSystemPatchSet.settingsSoftwareUpdate)
        let repeatSite = try DyldSharedCacheSettingsRowsPatcher.patch(in: chunks)
        #expect(repeatSite.alreadyPatched)
        #expect(chunks.takeUndoLog()?.records.isEmpty == true)
        #expect(try Data(contentsOf: file) == patched)
        let spans = try undo.restore(patchIDs: undo.patchIDs, in: work)
        #expect(try DyldSharedCacheCodeSignature.reattest(in: chunks, modifiedSpans: spans).isFullyAttested)
        #expect(try Data(contentsOf: file) == original)
    }
}
