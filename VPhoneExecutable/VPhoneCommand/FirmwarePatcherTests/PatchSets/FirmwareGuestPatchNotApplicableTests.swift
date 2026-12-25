// FirmwareGuestPatchNotApplicableTests.swift — A new guest has nothing pending that no update can clear.
//
// `cfw update-environment` used to leave two patches of a default iOS 27 iPhone
// pending for good: Campo, which that system does not have, and the inner
// display of a model that does not fold.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

@Suite("Guest patches that do not apply")
struct FirmwareGuestPatchNotApplicableTests {
    private static let campo = "system-campo-cfw-entitlements"
    private static let foldDisplay = FirmwareGuestSystemPatchSet.foldDisplay

    private static func part(_ target: VPhonePatchTarget) -> String {
        if case let .firmware(component) = target { return component.rawValue }
        return "Guest"
    }

    /// What `standard` turns on for these versions.
    private static func wanted(iOS: String, cloudOS: String) -> Set<String> {
        let declarations = FirmwarePatchSetCatalog.allDeclarations
        let preset = FirmwarePatchSetCatalog.standardPreset
        return FirmwarePatchDrift.wantedPatches(
            selected: Set(declarations.map(\.identifier).filter(preset.selection.includes)),
            declarations: declarations,
            iOSBase: VPhoneVersion(iOS),
            cloudOS: VPhoneVersion(cloudOS),
        )
    }

    /// The pending patches of a guest that has all of `wanted` except `missing`.
    private static func pending(wanted: Set<String>, missing: Set<String>, notApplicable: Set<String>) -> Set<String> {
        let declarations = FirmwarePatchSetCatalog.allDeclarations
        var applied: [String: Set<String>] = [:]
        for declaration in declarations {
            applied[part(declaration.target), default: []].formUnion(
                wanted.subtracting(missing).intersection([declaration.identifier]),
            )
        }
        return Set(FirmwarePatchDrift.states(
            declarations: declarations,
            wanted: wanted,
            planned: wanted,
            applied: applied,
            notApplicable: notApplicable,
            part: part,
        ).filter { $0.isPending == true }.map(\.identifier))
    }

    @Test(arguments: [VPhoneGuestDevice.iPhone17_3, .iPad16_1])
    func `A default guest that does not fold has nothing pending after an update`(device: VPhoneGuestDevice) {
        let wanted = Self.wanted(iOS: "27.3", cloudOS: "27.2")
        #expect(wanted.isSuperset(of: [Self.campo, Self.foldDisplay]))

        // What the install leaves out on such a guest, by the same rules it uses.
        let notApplicable = FirmwareGuestPatchResolution.patchesForOtherDevices(than: device)
            .union(FirmwareGuestPatchResolution.patchesOfMissingPrograms { $0 != "Applications/Campo.app/Campo" })
        let missing = notApplicable.intersection(wanted)
        #expect(missing.isSuperset(of: [Self.campo, Self.foldDisplay]))
        #expect(Self.pending(wanted: wanted, missing: missing, notApplicable: notApplicable) == [])

        // A receipt of an older version names neither; the next update writes the list.
        let older = notApplicable.subtracting([Self.campo, Self.foldDisplay])
        #expect(Self.pending(wanted: wanted, missing: missing, notApplicable: older) == [Self.campo, Self.foldDisplay])
    }

    @Test
    func `A guest that folds keeps counting a fold patch it does not have`() {
        let device = VPhoneGuestDevice.iPhone19_4
        let notApplicable = FirmwareGuestPatchResolution.patchesForOtherDevices(than: device)
        #expect(notApplicable.isDisjoint(with: FirmwareGuestPatchResolution.foldablePatches))
        let wanted = Self.wanted(iOS: "27.2", cloudOS: "27.2")
        #expect(Self.pending(wanted: wanted, missing: [Self.foldDisplay], notApplicable: notApplicable) == [Self.foldDisplay])
    }

    @Test
    func `A program that is there but was not patched stays pending`() {
        let notApplicable = FirmwareGuestPatchResolution.patchesOfMissingPrograms { _ in true }
        #expect(notApplicable == [])
        let wanted = Self.wanted(iOS: "27.3", cloudOS: "27.2")
        #expect(Self.pending(wanted: wanted, missing: [Self.campo], notApplicable: notApplicable) == [Self.campo])
    }

    @Test
    func `Every optional program belongs to the patch that names it`() throws {
        let targets = Dictionary(uniqueKeysWithValues: FirmwarePatchSetCatalog.allDeclarations.map { ($0.identifier, $0.target) })
        for identifier in FirmwareGuestPatchResolution.optionalPrograms.keys {
            let target = try #require(targets[identifier])
            #expect(!target.isBootChain, "\(identifier)")
        }
        #expect(FirmwareGuestPatchResolution.patchesOfMissingPrograms { _ in false }
            == Set(FirmwareGuestPatchResolution.optionalPrograms.keys))
    }

    /// Most single X1 images have no version gate, so guests without X1 code
    /// select them too.
    @Test(arguments: ["18.6", "26.5", "27.3"])
    func `An X1 image without X1 code does not stay pending`(iOS: String) throws {
        let wanted = Self.wanted(iOS: iOS, cloudOS: "27.2")
        let images = FirmwareGuestSystemPatchSet.arm64eX1OptionalImages
        let missing = wanted.intersection(images.map(\.identifier))
        #expect(!missing.isEmpty)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let system = try VPhoneConfinedDirectory(root: root.path)
        func notApplicable() throws -> Set<String> {
            var result = Set<String>()
            for image in images {
                let outcome = try CustomFirmwareArm64eX1Installation.update(
                    system: system, identifier: image.identifier, path: image.path, bundle: image.bundle,
                    enabled: true, priorApplied: false,
                    sealBundle: { _ in Issue.record("sealed an unchanged bundle") }, log: { _ in },
                )
                if case .notApplicable = outcome { result.insert(image.identifier) }
            }
            return result
        }
        #expect(try Self.pending(wanted: wanted, missing: missing, notApplicable: notApplicable()) == [])
        for image in images {
            _ = try system.directory((image.path as NSString).deletingLastPathComponent, create: true)
            try system.writeFile(image.path, contents: CustomFirmwareArm64eX1InstallationTests.library(subtype: 0x8000_0002), mode: 0o755)
        }
        #expect(try Self.pending(wanted: wanted, missing: missing, notApplicable: notApplicable()) == [])
    }

    @Test(arguments: ["18.6", "26.5", "27.3"])
    func `A Mac that runs X1 code itself leaves no lowering patch pending`(iOS: String) {
        let wanted = Self.wanted(iOS: iOS, cloudOS: "27.2")
        let lowering = FirmwareGuestSystemPatchSet.arm64eX1UserspaceLoweringPatches.intersection(wanted)
        #expect(!lowering.isEmpty)
        let native = FirmwareGuestPatchResolution.patchesReplacedByHost(runsX1Natively: true)
        #expect(Self.pending(wanted: wanted, missing: lowering, notApplicable: native) == [])
        let other = FirmwareGuestPatchResolution.patchesReplacedByHost(runsX1Natively: false)
        #expect(Self.pending(wanted: wanted, missing: lowering, notApplicable: other) == lowering)
    }

    @Test
    func `The Safari and USB repairs are for the models the install gives them to`() {
        let safari = FirmwareGuestSystemPatchSet.ios18SafariSoftwareRendering
        let usb = FirmwareGuestSystemPatchSet.prebootVirtualUSBDriverKit
        func others(_ device: VPhoneGuestDevice) -> Set<String> {
            FirmwareGuestPatchResolution.patchesForOtherDevices(than: device).intersection([safari, usb])
        }
        #expect(others(.iPhone17_3) == [])
        #expect(others(.iPad16_1) == [safari])
        #expect(others(.appleTV14_1) == [safari, usb])
    }

    @Test
    func `A GLES patch left out is missed, with the patch that caused it`() {
        let depth = FirmwareGuestSystemPatchSet.glesDepthClip
        let identity = FirmwareGuestSystemPatchSet.paravirtGPUCompilerCache
        let restart = FirmwareGuestSystemPatchSet.glesPrimitiveRestart
        let vertex = FirmwareGuestSystemPatchSet.metalVertexIDFormat
        let all = [
            depth, identity, restart, vertex, "system-extensions-boot-gpu_bundle",
            FirmwareGuestSystemPatchSet.metalCacheReuse, FirmwareGuestSystemPatchSet.metalCacheReuseKey,
        ]
        func missed(enabled: Set<String>, unavailable: [String: String]) -> [String: String] {
            let policy = FirmwareGuestPatchResolution.glesUpdatePolicy(
                enabled: enabled, previouslyApplied: [], unavailable: Set(unavailable.keys), gpuInstalled: false,
            )
            let reasons = FirmwareGuestPatchResolution.glesMissReasons(
                policy: policy, enabled: enabled, unavailable: unavailable,
            )
            let misses = FirmwareGuestPatchResolution.missedPatches(
                enabled: enabled, live: enabled.subtracting(policy.skipped), notApplicable: [], reasons: reasons, failed: [],
            )
            return Dictionary(uniqueKeysWithValues: misses.map { ($0.identifier, $0.reason) })
        }
        #expect(missed(enabled: Set(all), unavailable: [:]).isEmpty)
        let vertexMissing = missed(enabled: Set(all), unavailable: [vertex: FirmwarePatchMiss.finderDidNotMatch])
        #expect(Set(vertexMissing.keys) == [vertex, restart])
        #expect(vertexMissing[vertex] == FirmwarePatchMiss.finderDidNotMatch)
        #expect(vertexMissing[restart]?.contains(vertex) == true)
        let identityMissing = missed(enabled: Set(all), unavailable: [identity: FirmwarePatchMiss.finderDidNotMatch])
        #expect(Set(identityMissing.keys).isSuperset(of: [identity, depth]))
        // Without the key the compiler cache is left out, which its owner can change.
        let noKey = missed(enabled: Set(all).subtracting([FirmwareGuestSystemPatchSet.metalCacheReuseKey]), unavailable: [:])
        #expect(noKey[identity]?.contains("is off") == true)
    }

    // MARK: - Another kind of device

    private static let devices: [VPhoneGuestDevice] = [
        .iPhone17_3, .iPhone19_4, .iPad16_1, .appleTV5_3, .appleTV14_1, .homeAccessory17_1, .audioAccessory5_1, .watch7_18,
        .realityDevice14_1,
    ]

    /// A custom preset keeps the block list of the bundle that exported it.
    @Test(arguments: devices)
    func `an older preset does not turn on the patches of another kind of device`(device: VPhoneGuestDevice) throws {
        let ruled = FirmwareGuestPatchResolution.deviceRules.reduce(into: Set<String>()) { $0.formUnion($1.patches) }
        let older = VPhonePatchPreset(
            identifier: "older", title: "Older", summary: "Exported before the bundle knew these patches.",
            patchSets: FirmwarePatchSetCatalog.standardPreset.patchSets,
            selection: .block(FirmwarePatchSetCatalog.manualOnlyPatches.subtracting(ruled)),
        )
        let selected = try #require(FirmwareGuestPatchResolution.effectiveEnabled(
            preset: older, planEnabled: [], iOSBaseVersion: "27.3.1", cloudOSVersion: "26.4", blocked: [], allowed: [],
        ))
        #expect(FirmwareGuestPatchResolution.refusal(enabled: selected, for: device) != nil)
        let others = FirmwareGuestPatchResolution.patchesForAnotherDevice(
            enabled: selected, device: device, preset: older, allowed: [],
        )
        #expect(FirmwareGuestPatchResolution.refusal(enabled: selected.subtracting(others), for: device) == nil)
        // Not needed in the receipt, and no patch of its own is gone.
        #expect(others.isSubset(of: FirmwareGuestPatchResolution.patchesForOtherDevices(than: device)))
        let own = FirmwareGuestPatchResolution.deviceRules.filter { $0.serves(device) }
            .reduce(into: Set<String>()) { $0.formUnion($1.patches) }
        #expect(others.isDisjoint(with: own))

        // One the owner named stays in and stops the install.
        for identifier in others.sorted() {
            let named = VPhonePatchPreset(
                identifier: "named", title: "Named", patchSets: older.patchSets, selection: .allow([identifier]),
            )
            let choices: [(preset: VPhonePatchPreset, allowed: Set<String>)] = [(older, [identifier]), (named, [])]
            for choice in choices {
                let left = FirmwareGuestPatchResolution.patchesForAnotherDevice(
                    enabled: selected, device: device, preset: choice.preset, allowed: choice.allowed,
                )
                #expect(!left.contains(identifier))
                #expect(FirmwareGuestPatchResolution.refusal(enabled: [identifier], for: device) != nil, "\(identifier)")
            }
        }
    }

    /// The install refuses a tvOS guest these, and a preset exported before the
    /// bundle had them cannot block them.
    @Test(arguments: devices)
    func `an older preset leaves the X1 plug-in folders out of a tvOS guest`(device: VPhoneGuestDevice) {
        let folders = Set(FirmwareGuestSystemPatchSet.arm64eX1PlugInFolders.map(\.identifier))
        let older = VPhonePatchPreset(
            identifier: "older", title: "Older", summary: "Exported before the bundle knew these patches.",
            patchSets: FirmwarePatchSetCatalog.standardPreset.patchSets, selection: .block([]),
        )
        let others = FirmwareGuestPatchResolution.patchesForAnotherDevice(
            enabled: folders, device: device, preset: older, allowed: [],
        )
        #expect(others == (device.usesTVOS ? folders : []))
    }

    @Test
    func `every device rule names declared patches once and serves some device`() {
        let rules = FirmwareGuestPatchResolution.deviceRules
        let named = rules.flatMap(\.patches)
        #expect(Set(named).count == named.count)
        #expect(Set(named).isSubset(of: FirmwareGuestPatchResolution.guestTargetIdentifiers))
        for rule in rules {
            #expect(Self.devices.contains(where: rule.serves), "\(rule.patches)")
            #expect(!Self.devices.allSatisfy(rule.serves), "\(rule.patches)")
        }
    }

    // MARK: - Missed

    @Test
    func `A guest patch is missed unless it is live or not needed`() throws {
        let wanted = Self.wanted(iOS: "27.3", cloudOS: "27.2")
        let device = VPhoneGuestDevice.iPhone17_3
        let notApplicable = FirmwareGuestPatchResolution.patchesForOtherDevices(than: device)
            .union(FirmwareGuestPatchResolution.patchesOfMissingPrograms { $0 != "Applications/Campo.app/Campo" })
        let videoFlow = FirmwareGuestSystemPatchSet.videoDecoderFlow
        #expect(wanted.contains(videoFlow))
        func misses(without absent: Set<String>) -> [FirmwarePatchMiss] {
            FirmwareGuestPatchResolution.missedPatches(
                enabled: wanted, live: wanted.subtracting(notApplicable).subtracting(absent),
                notApplicable: notApplicable, reasons: [videoFlow: FirmwarePatchMiss.finderDidNotMatch], failed: [],
            )
        }
        #expect(misses(without: []).isEmpty)

        let optional = misses(without: [videoFlow])
        #expect(optional.map(\.identifier) == [videoFlow])
        #expect(throws: Never.self) { try FirmwarePatchMiss.requireBootEssentials(optional, firmware: "") }
        let firmware = FirmwarePatchMiss.firmware(iOS: "27.3", cloudOS: "27.2")
        let line = try #require(optional.first).line(firmware: firmware)
        for part in [videoFlow, "iOS 27.3 on cloudOS 27.2", FirmwarePatchMiss.finderDidNotMatch] {
            #expect(line.contains(part))
        }
        #expect(FirmwarePatchMiss.summary(optional)?.contains(videoFlow) == true)

        // Left out by facts: a miss that does not end the install, unless its step failed.
        let swapEnd = FirmwareGuestDisplayPatchSet.swapEnd
        let leftOut = FirmwarePatchLeftOut(facts: "sent 0x560, accepted 0x588", consequence: "no change is known")
        for (reasons, isLeftOut) in [([:], true), ([swapEnd: "its step failed"], false)] as [([String: String], Bool)] {
            let missed = FirmwareGuestPatchResolution.missedPatches(
                enabled: [swapEnd], live: [], notApplicable: [], reasons: reasons, leftOut: [swapEnd: leftOut],
            )
            #expect(missed.map(\.identifier) == [swapEnd])
            #expect(missed.map(\.isLeftOut) == [isLeftOut])
            #expect(missed.first?.bootEssential == true)
            let goesOn = (try? FirmwarePatchMiss.requireBootEssentials(missed, firmware: "")) != nil
            #expect(goesOn == isLeftOut)
        }
        #expect(FirmwarePatchMiss.summary([]) == nil)

        let essential = misses(without: ["dyld-boot-maxslide"])
        #expect(essential.map(\.bootEssential) == [true])
        #expect(throws: PatcherError.self) { try FirmwarePatchMiss.requireBootEssentials(essential, firmware: "") }
    }
    /// A step that fails leaves a patch of an earlier install in place. The guest
    /// goes on with that version, which the run has to say.
    @Test
    func `A patch whose step failed is missed although the guest keeps an earlier one`() throws {
        let jetsam = "system-launchd-boot-jetsam_panic_guard_bypass"
        let maxSlide = "dyld-boot-maxslide"
        let reasons = [jetsam: FirmwarePatchMiss.finderDidNotMatch]
        func misses(enabled: Set<String>, live: Set<String>, failed: Set<String>) -> [FirmwarePatchMiss] {
            FirmwareGuestPatchResolution.missedPatches(
                enabled: enabled, live: live, notApplicable: [], reasons: reasons, failed: failed,
            )
        }
        let both: Set<String> = [jetsam, maxSlide]
        #expect(misses(enabled: both, live: both, failed: []).isEmpty)
        let kept = misses(enabled: both, live: both, failed: [jetsam])
        #expect(kept.map(\.identifier) == [jetsam])
        #expect(kept.first?.reason == "the guest keeps what an earlier install wrote: \(FirmwarePatchMiss.finderDidNotMatch)")
        // Not in the guest at all, and one that is off.
        #expect(misses(enabled: both, live: [maxSlide], failed: [jetsam]).first?.reason == FirmwarePatchMiss.finderDidNotMatch)
        #expect(misses(enabled: [maxSlide], live: both, failed: [jetsam]).isEmpty)
    }
}
