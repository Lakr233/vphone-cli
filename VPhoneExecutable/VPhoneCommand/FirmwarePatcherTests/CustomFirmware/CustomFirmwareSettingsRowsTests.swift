import CryptoKit
import FirmwarePatcher
import Foundation
import Testing

@Suite("Settings root rows")
struct CustomFirmwareSettingsRowsTests {
    /// Up to 3.4.5 only the file of 24A435 was accepted, by its SHA-256. The
    /// rows are found in any Preferences that builds them the same way.
    @Test
    func `the rows are found by what they are, each once`() throws {
        let original = try SyntheticSettingsImage().data(at: 0x1_0000_0000)
        let result = try CustomFirmwareSettingsRows.patchPreferences(original)
        #expect(result.edits.map(\.identifier).sorted()
            == (SyntheticSettingsImage.rootProviders + ["GameCenter", "GameCenter"]).sorted())
        #expect(result.edits.allSatisfy { $0.before != $0.after })
        let changed = zip(original, result.data).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
        #expect(changed.allSatisfy { at in result.edits.contains { ($0.fileOffset ..< $0.fileOffset + 4).contains(at) } })
        // A patched file is no input: the caller has the original.
        #expect(throws: (any Error).self) { try CustomFirmwareSettingsRows.patchPreferences(result.data) }
    }

    @Test
    func `a row that is missing or found twice changes nothing`() throws {
        var renamed = SyntheticSettingsImage()
        renamed.providers[1] = "CloudListItemProvider"
        var repeated = SyntheticSettingsImage()
        repeated.checks = 2
        var noImport = SyntheticSettingsImage()
        noImport.gameCenterImport = "_MCFeatureOther"
        var noCheck = SyntheticSettingsImage()
        noCheck.checks = 0
        for image in [renamed, repeated, noImport, noCheck] {
            #expect(throws: (any Error).self) { try CustomFirmwareSettingsRows.patchPreferences(image.data(at: 0x1_0000_0000)) }
        }
    }

    /// Any file can be handed to the finder now, so a damaged one must end in an error.
    @Test
    func `a damaged file is refused, not read out of bounds`() throws {
        let original = try SyntheticSettingsImage().data(at: 0x1_0000_0000)
        for size in stride(from: 0, to: original.count, by: 97) {
            #expect(throws: (any Error).self) { try CustomFirmwareSettingsRows.patchPreferences(original.prefix(size)) }
        }
        for offset in stride(from: 0, to: 0x400, by: 4) {
            var damaged = original
            damaged.replaceSubrange(offset ..< offset + 4, with: Data(repeating: 0xFF, count: 4))
            _ = try? CustomFirmwareSettingsRows.patchPreferences(damaged)
        }
    }

    @Test(arguments: [0, 31, 64, 4096])
    func `rejects unreviewed input`(size: Int) {
        #expect(throws: (any Error).self) {
            try CustomFirmwareSettingsRows.patchPreferences(Data(repeating: 0, count: size))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VPHONE_SETTINGS_FIXTURE"] != nil))
    func `reviewed fixture and undo`() throws {
        let path = try #require(ProcessInfo.processInfo.environment["VPHONE_SETTINGS_FIXTURE"])
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        let result = try CustomFirmwareSettingsRows.patchPreferences(original)
        let hash = SHA256.hash(data: result.data).map { String(format: "%02x", $0) }.joined()
        #expect(hash == "de1d55444059bd4f017aa945de625ff834a07b9ae56f346732856b087e25d74e")
        #expect(result.edits.count == 5)
        var restored = result.data
        for edit in result.edits {
            #expect(edit.before != edit.after)
            restored.replaceSubrange(edit.fileOffset ..< edit.fileOffset + 4, with: edit.before)
        }
        #expect(restored == original)
        #expect(throws: (any Error).self) {
            try CustomFirmwareSettingsRows.patchPreferences(result.data)
        }
    }
}
