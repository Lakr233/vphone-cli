import Darwin
import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

@Suite("Recorded VM plan reading across installer modes")
struct VPhoneVirtualMachinePatchPlanTests {
    typealias Plan = VPhoneVirtualMachinePatchPlan

    private func withMachine(_ test: (URL, VPhoneConfinedDirectory) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        try test(url, VPhoneConfinedDirectory(root: url.path))
    }

    @Test func missingPlanWithoutCompanionRecordsOnlyRefusesEnvironmentUpdate() throws {
        try withMachine { _, machine in
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: true)
            }
            let plan = try Plan.read(in: machine, requiredForEnvironmentUpdate: false)
            #expect(plan == nil)
        }
    }

    @Test(arguments: ["PatchSelection.plist", "PatchReceipt.plist", "PatchPreset.plist"])
    func missingPlanWithCompanionRecordFailsClosedInAllModes(companion: String) throws {
        try withMachine { _, machine in
            try machine.writeFile(companion, contents: Data(), mode: 0o600)
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: true)
            }
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: false)
            }
        }
    }

    @Test(arguments: [
        Data(),
        Data("invalid plist".utf8),
        Data("<plist><dict/></plist>".utf8),
        Data("<plist><dict><key>EnabledPatches</key><array/></dict></plist>".utf8),
        Data("<plist><dict><key>Preset</key><integer>1</integer><key>EnabledPatches</key><array/></dict></plist>".utf8),
        Data("<plist><dict><key>Preset</key><string>minimal</string><key>EnabledPatches</key><false/></dict></plist>".utf8),
    ])
    func malformedPlanFailsClosedInAllModes(contents: Data) throws {
        try withMachine { _, machine in
            try machine.writeFile(Plan.fileName, contents: contents, mode: 0o600)
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: true)
            }
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: false)
            }
        }
    }

    @Test(arguments: [true, false])
    func missingEnabledPatchesRefusesInstallOrUpdate(requiredForEnvironmentUpdate: Bool) throws {
        try withMachine { _, machine in
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["Preset": "minimal"], format: .binary, options: 0,
            )
            try machine.writeFile(Plan.fileName, contents: data, mode: 0o600)
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: requiredForEnvironmentUpdate)
            }
        }
    }

    @Test func nonRegularAndSymlinkPlanFailClosedInAllModes() throws {
        try withMachine { url, machine in
            _ = try machine.directory(Plan.fileName, create: true, mode: 0o700)
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: true)
            }
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: false)
            }
            try FileManager.default.removeItem(at: url.appendingPathComponent(Plan.fileName))

            // Valid target symlink must fail with ELOOP, not succeed.
            let target = url.appendingPathComponent("valid-plan.plist")
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["Preset": "standard", "EnabledPatches": [String]()],
                format: .binary, options: 0,
            )
            try data.write(to: target)
            let link = url.appendingPathComponent(Plan.fileName)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: true)
            }
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: false)
            }
            try FileManager.default.removeItem(at: link)

            // Dangling symlink must fail with ELOOP, not be mistaken for ENOENT.
            try FileManager.default.createSymbolicLink(
                at: link,
                withDestinationURL: url.appendingPathComponent("does-not-exist.plist"),
            )
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: true)
            }
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: false)
            }
        }
    }

    @Test func unreadablePlanFailsClosedInAllModes() throws {
        guard geteuid() != 0 else { return }
        try withMachine { url, machine in
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["Preset": "minimal", "EnabledPatches": [FirmwareRestoreImagePatchSet.cryptexMerge]],
                format: .binary, options: 0,
            )
            try machine.writeFile(Plan.fileName, contents: data, mode: 0o600)
            let path = url.appendingPathComponent(Plan.fileName).path
            #expect(chmod(path, 0) == 0)
            defer { _ = chmod(path, 0o600) }
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: true)
            }
            #expect(throws: PatcherError.self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: false)
            }
        }
    }

    @Test(arguments: [[], ["system-example"], [FirmwareRestoreImagePatchSet.cryptexMerge]])
    func readablePlanPreservesRecordedSelection(patches: [String]) throws {
        try withMachine { _, machine in
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["Preset": "standard", "EnabledPatches": patches],
                format: .binary, options: 0,
            )
            try machine.writeFile(Plan.fileName, contents: data, mode: 0o600)
            let envPlan = try #require(try Plan.read(in: machine, requiredForEnvironmentUpdate: true))
            let fullPlan = try #require(try Plan.read(in: machine, requiredForEnvironmentUpdate: false))
            #expect(envPlan.enabledPatches == patches)
            #expect(fullPlan.enabledPatches == patches)
        }
    }

    /// A `PatchSelection.plist` of an earlier release that names patches which were
    /// renamed, merged or withdrawn since must not stop the machine from being patched.
    @Test(arguments: ["BlockedPatches", "AllowedPatches"])
    func `A selection that names old patches still gives a plan`(list: String) throws {
        // A patch of a set the preset does not carry is refused with the way out (PatchScopeTests).
        let renamed = FirmwarePatchSetCatalog.renamedPatches
            .filter { $0.value != FirmwareRestoreImagePatchSet.launchdCacheLoader }
        let old = Array(renamed.keys) + FirmwarePatchSetCatalog.mergedPatches.keys
            + FirmwarePatchSetCatalog.withdrawnPatches + ["kernel-boot-kcall10"]
        let record = try PropertyListSerialization.data(
            fromPropertyList: ["Preset": "standard", list: old] as [String: Any], format: .xml, options: 0,
        )
        let selection = try PropertyListDecoder().decode(VPhoneVirtualMachinePatchSelection.self, from: record)

        let pipeline = FirmwarePipeline(
            vmDirectory: FileManager.default.temporaryDirectory, variant: .jb, verbose: false,
            preset: FirmwarePatchSetCatalog.standardPreset,
            blockedPatches: Set(selection.blockedPatches), allowedPatches: Set(selection.allowedPatches),
        )
        let plan = try #require(try pipeline.resolvePlan(iOSBase: VPhoneVersion("27.3.1"), cloudOS: VPhoneVersion("27.2")))
        #expect(plan.isEnabled("kernel-boot-kcall10") == (list == "AllowedPatches"))
        for new in FirmwarePatchSetCatalog.mergedPatches.values {
            #expect(plan.isEnabled(new), "\(new) must stay on")
        }
    }
}
