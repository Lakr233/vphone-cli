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

    // MARK: - Patches for other releases

    /// A visionOS 27.3.1 machine lost a patch its preset selects, since the
    /// declaration named 26.4 and 27.2, and the install said the preset had
    /// left it off.
    @Test func aSelectedGuestPatchForAnotherReleaseSaysSo() throws {
        let patch = FirmwareGuestSystemPatchSet.ios17Wallpaper
        let base = VPhoneVersion("27.3.1"), cloud = VPhoneVersion("27.2")
        func plan() throws -> Plan {
            try Plan(plan: VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset, patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: base, cloudOS: cloud,
            ), iOSBase: base, cloudOS: cloud, guestKernel: .iOS27)
        }
        var selected = try plan()
        #expect(!selected.isEnabled(patch) && selected.otherReleasePatches.contains(patch))
        // The patches of that list stay off for good; this one does not.
        #expect(!selected.notApplicablePatches.contains(patch) && !selected.selectedPatches.contains(patch))
        let reason = "not for iOS 27.3.1 on cloudOS 27.2: declared for iOS 17.7, cloudOS 26.1"
        #expect(selected.reasonOff(patch) == reason)

        let encoder = PropertyListEncoder()
        #expect(try PropertyListDecoder().decode(Plan.self, from: encoder.encode(selected)) == selected)

        // The current choice decides, both ways, also for a plan written
        // before there was such a list.
        let standard = FirmwarePatchSetCatalog.standardPreset
        let followed1 = selected.followGuestSelection(preset: standard, blocked: [patch], allowed: [])
        #expect(followed1)
        #expect(selected.reasonOff(patch) == "off in preset standard")
        var old = try PropertyListDecoder().decode(Plan.self, from: PropertyListSerialization.data(fromPropertyList: [
            "Preset": "standard", "EnabledPatches": [String](), "IOSBaseVersion": "27.3.1", "CloudOSVersion": "27.2",
        ] as [String: Any], format: .binary, options: 0))
        #expect(old.otherReleasePatches.isEmpty && old.reasonOff(patch) == "off in preset standard")
        let followed2 = old.followGuestSelection(preset: standard, blocked: [], allowed: [])
        #expect(followed2)
        #expect(old.reasonOff(patch) == reason)
    }

    /// The list is not a decision about the machine: once a bundle declares the
    /// patch for its release, the next update applies it.
    @Test func aPatchForAnotherReleaseComesBackWhenItsDeclarationChanges() throws {
        let patch = FirmwareGuestSystemPatchSet.visionOSNonfatalServices
        var recorded = try PropertyListDecoder().decode(Plan.self, from: PropertyListSerialization.data(fromPropertyList: [
            "Preset": "visionos", "EnabledPatches": [String](), "OtherReleasePatches": [patch],
            "IOSBaseVersion": "27.3.1", "CloudOSVersion": "27.2",
        ] as [String: Any], format: .binary, options: 0))
        let followed3 = recorded.followGuestSelection(preset: FirmwarePatchSetCatalog.visionOSPreset, blocked: [], allowed: [])
        #expect(followed3)
        #expect(recorded.isEnabled(patch) && !recorded.otherReleasePatches.contains(patch))

        var kept = recorded
        kept.notApplicablePatches = [patch]
        let followed4 = kept.followGuestSelection(preset: FirmwarePatchSetCatalog.visionOSPreset, blocked: [], allowed: [])
        #expect(followed4)
        #expect(!kept.isEnabled(patch) && kept.reasonOff(patch) == "not needed by this guest")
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

    /// A list of patches that stay off names only the old patch. Read as the one
    /// it was merged into, it would keep that one off as well.
    @Test(arguments: ["NotApplicablePatches", "UnplacedPatches", "OtherReleasePatches"])
    func `an old patch that stayed off does not keep its successor off`(list: String) throws {
        let merged = FirmwarePatchSetCatalog.mergedPatches.keys.sorted()
        let plan = try PropertyListDecoder().decode(Plan.self, from: PropertyListSerialization.data(fromPropertyList: [
            "Preset": "standard", "EnabledPatches": [String](), list: merged,
            "IOSBaseVersion": "27.3.1", "CloudOSVersion": "27.2",
        ] as [String: Any], format: .binary, options: 0))
        #expect(!merged.isEmpty)
        #expect((plan.notApplicablePatches + plan.unplacedPatches + plan.otherReleasePatches).isEmpty)
    }

    // MARK: - Patches of another kind of device

    /// The call an install and an environment update make. A preset exported
    /// before the bundle knew the HomeView and visionOS patches selects them on
    /// every device, and an iPhone's install ended with a refusal.
    @Test func anOlderBlockPresetFollowsTheKindOfDevice() throws {
        let gesture = FirmwareGuestSystemPatchSet.homeViewHomeGesture
        let services = FirmwareGuestSystemPatchSet.visionOSNonfatalServices
        let older = VPhonePatchPreset(
            identifier: "older", title: "Older", summary: "Exported by an older bundle.",
            patchSets: FirmwarePatchSetCatalog.standardPreset.patchSets,
            selection: .block(FirmwarePatchSetCatalog.manualOnlyPatches.subtracting([gesture, services])),
        )
        let recorded = try PropertyListDecoder().decode(Plan.self, from: PropertyListSerialization.data(fromPropertyList: [
            "Preset": "older", "EnabledPatches": [services], "IOSBaseVersion": "27.3.1", "CloudOSVersion": "26.4",
        ] as [String: Any], format: .binary, options: 0))

        var plan = recorded
        let change = plan.followGuestSelection(preset: older, blocked: [], allowed: [], device: .iPhone17_3)
        #expect(change.isResolved)
        #expect(Set([gesture, services]).isSubset(of: change.forAnotherDevice))
        #expect(!plan.isEnabled(gesture) && !plan.isEnabled(services))
        #expect(!change.added.contains(gesture) && !change.dropped.contains(services))
        #expect(FirmwareGuestPatchResolution.refusal(enabled: Set(plan.enabledPatches), for: .iPhone17_3) == nil)
        #expect(Set([gesture, services]).isSubset(of: FirmwareGuestPatchResolution.patchesForOtherDevices(than: .iPhone17_3)))

        // A HomeView keeps its own, and one named by the owner stays and stops.
        plan = recorded
        let own = plan.followGuestSelection(preset: older, blocked: [], allowed: [], device: .homeAccessory17_1)
        #expect(plan.isEnabled(gesture) && !own.forAnotherDevice.contains(gesture))
        plan = recorded
        _ = plan.followGuestSelection(preset: older, blocked: [], allowed: [gesture], device: .iPhone17_3)
        #expect(FirmwareGuestPatchResolution.refusal(enabled: Set(plan.enabledPatches), for: .iPhone17_3) != nil)

        // A preset that does not resolve leaves the recorded plan, without them.
        plan = recorded
        let unread = plan.followGuestSelection(preset: nil, blocked: [], allowed: [], device: .iPhone17_3)
        #expect(!unread.isResolved && unread.forAnotherDevice == [services] && plan.enabledPatches.isEmpty)
    }
}
