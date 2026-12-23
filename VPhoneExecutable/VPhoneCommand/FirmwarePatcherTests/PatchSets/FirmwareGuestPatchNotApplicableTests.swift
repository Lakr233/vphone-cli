// FirmwareGuestPatchNotApplicableTests.swift — A new guest has nothing pending that no update can clear.
//
// `cfw update-environment` used to leave two patches of a default iOS 27 iPhone
// pending for good: Campo, which that system does not have, and the inner
// display of a model that does not fold.

@testable import FirmwarePatcher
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
    func `An unsupported GLES layout does not stay pending, a missing choice does`() {
        let depth = FirmwareGuestSystemPatchSet.glesDepthClip
        let identity = FirmwareGuestSystemPatchSet.paravirtGPUCompilerCache
        let restart = FirmwareGuestSystemPatchSet.glesPrimitiveRestart
        let vertex = FirmwareGuestSystemPatchSet.metalVertexIDFormat
        let all = [
            depth, identity, restart, vertex, "system-extensions-boot-gpu_bundle",
            FirmwareGuestSystemPatchSet.metalCacheReuse, FirmwareGuestSystemPatchSet.metalCacheReuseKey,
        ]
        func notApplicable(enabled: Set<String>, unavailable: Set<String>) -> (skipped: Set<String>, result: Set<String>) {
            let policy = FirmwareGuestPatchResolution.glesUpdatePolicy(
                enabled: enabled, previouslyApplied: [], unavailable: unavailable, gpuInstalled: false,
            )
            return (policy.skipped, FirmwareGuestPatchResolution.unsupportedGLESPatches(
                skipped: policy.skipped, unavailable: unavailable,
            ))
        }
        #expect(notApplicable(enabled: Set(all), unavailable: []).result == [])
        #expect(notApplicable(enabled: Set(all), unavailable: [vertex]).result == [vertex, restart])
        let identityMissing = notApplicable(enabled: Set(all), unavailable: [identity])
        #expect(identityMissing.result == identityMissing.skipped)
        #expect(identityMissing.result.isSuperset(of: [identity, depth]))
        // Without the key the compiler cache is left out, which its owner can change.
        let noKey = notApplicable(enabled: Set(all).subtracting([FirmwareGuestSystemPatchSet.metalCacheReuseKey]), unavailable: [])
        #expect(noKey.skipped.contains(identity))
        #expect(noKey.result == [])
    }
}
