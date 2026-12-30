import ArgumentParser
import Foundation
import Testing
import VPhoneCoreKit

struct MachineFeatureTests {
    @Test func `parse accepts single, comma-separated, and repeated features without duplicates`() throws {
        #expect(try VPhoneMachineFeature.parse([]) == [])
        #expect(try VPhoneMachineFeature.parse("phyrw") == [.phyrw])
        #expect(try VPhoneMachineFeature.parse("phyrw,phyrw") == [.phyrw])
        #expect(try VPhoneMachineFeature.parse(["phyrw", " phyrw "]) == [.phyrw])
    }

    @Test func `parse rejects empty and unknown feature names with known list`() {
        #expect(throws: VPhoneMachineFeature.ParseError.emptyFeatureName) {
            _ = try VPhoneMachineFeature.parse("")
        }
        #expect(throws: VPhoneMachineFeature.ParseError.emptyFeatureName) {
            _ = try VPhoneMachineFeature.parse("phyrw,")
        }
        do {
            _ = try VPhoneMachineFeature.parse("unknown-flag")
            Issue.record("Expected unknownFeature error")
        } catch let error as VPhoneMachineFeature.ParseError {
            #expect(error == .unknownFeature("unknown-flag"))
            #expect(error.description.contains("phyrw"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func `boot command parses and forwards --enable-feature and rejects it with --dfu`() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("config.plist")
        let manifest = VPhoneVirtualMachineManifest(
            cpuCount: 4,
            memorySize: 4 * 1024 * 1024 * 1024,
            romImages: nil,
        )
        try manifest.write(to: configURL)
        try Data().write(to: dir.appendingPathComponent(manifest.diskImage))

        var cmd = try VPhoneBootCommand.parse(["--config", configURL.path, "--enable-feature", "phyrw"])
        #expect(try cmd.parsedEnabledFeatures() == [.phyrw])
        #expect(cmd.bootArguments.contains("--enable-feature"))
        #expect(cmd.bootArguments.contains("phyrw"))
        try cmd.validate()

        // --enable-feature is rejected with --dfu (parse calls validate()).
        #expect(throws: (any Error).self) {
            _ = try VPhoneBootCommand.parse(["--config", configURL.path, "--dfu", "--enable-feature", "phyrw"])
        }

        // Unknown feature is rejected on parse/validate.
        #expect(throws: (any Error).self) {
            _ = try VPhoneBootCommand.parse(["--config", configURL.path, "--enable-feature", "bogus"])
        }

        // Without --enable-feature, bootArguments omits the flag.
        let plainCmd = try VPhoneBootCommand.parse(["--config", configURL.path])
        #expect(!plainCmd.bootArguments.contains("--enable-feature"))
    }
}
