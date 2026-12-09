// PatchScopeTests.swift — The origin a refused patch reports, and the carried-set check.
//
// Hand-made manifests pin the rules; one case runs the shipped catalogue through
// `FirmwarePipeline.resolvePlan`, the call `fw prepare` and `fw patch` make.

import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("Patch scope")
struct VPhonePatchScopeTests {
    private func patch(_ identifier: String) -> VPhonePatchDeclaration {
        VPhonePatchDeclaration(
            identifier: identifier,
            title: identifier,
            target: .firmware(.kernelcache),
            applicability: .always,
            bootEssential: false,
        )
    }

    private func set(_ identifier: String, patches: [VPhonePatchDeclaration]) -> VPhonePatchSetManifest {
        VPhonePatchSetManifest(
            identifier: identifier,
            name: identifier,
            minimumPatchKitVersion: VPhoneVersion(major: 1),
            patches: patches,
            requires: [],
            provides: [],
            conflictsWith: [],
            after: [],
        )
    }

    private func preset(
        _ sets: [String],
        id identifier: String = "test",
        selection: VPhonePatchSelection = .all,
    ) -> VPhonePatchPreset {
        VPhonePatchPreset(
            identifier: identifier,
            title: identifier,
            patchSets: sets.map { .bundled($0) },
            selection: selection,
        )
    }

    private var manifests: [VPhonePatchSetManifest] {
        [set("a", patches: [patch("one")]), set("b", patches: [patch("two")])]
    }

    private func description(
        _ preset: VPhonePatchPreset,
        allowed: Set<String>,
        presets: [VPhonePatchPreset],
    ) -> String? {
        do {
            _ = try VPhonePatchPlan.resolve(
                preset: preset,
                patchSets: manifests,
                iOSBase: nil,
                cloudOS: nil,
                allowed: allowed,
                presets: presets,
            )
            return nil
        } catch {
            return "\(error)"
        }
    }

    @Test
    func `A patch of an uncarried set names its set and the presets that carry it`() throws {
        let first = preset(["a"], id: "first")
        let second = preset(["a", "b"], id: "second")
        let text = try #require(description(first, allowed: ["two"], presets: [first, second]))
        #expect(text.contains("declared by patch set b; presets that carry it: second"))
        #expect(text.hasSuffix("; run vphone-cli fw set-patches <machine> --preset first to clear it"))
    }

    @Test
    func `A patch of a set no preset carries says so`() throws {
        let first = preset(["a"], id: "first")
        let text = try #require(description(first, allowed: ["two"], presets: [first]))
        #expect(text.contains("declared by patch set b; no bundled preset carries it"))
    }

    @Test
    func `An id no set declares has no origin`() throws {
        let only = preset(["a"], selection: .block(["typo"]))
        let text = try #require(description(only, allowed: [], presets: [only]))
        #expect(text == "Preset test names patch typo, which no selected set declares")
    }

    @Test
    func `An override id no set declares carries the clearing command`() throws {
        let only = preset(["a"])
        let text = try #require(description(only, allowed: ["typo"], presets: [only]))
        #expect(text == "Preset test names patch typo, which no selected set declares; run vphone-cli fw set-patches <machine> --preset test to clear it")
    }

    @Test
    func `The first unknown id reported is the alphabetically first`() throws {
        let ids = ["q", "z", "c", "m", "x", "b", "k", "t", "e", "r"]
        let only = preset(["a"])
        for _ in 0 ..< 5 {
            let text = try #require(description(only, allowed: Set(ids.shuffled()), presets: [only]))
            #expect(text.contains("names patch b,"))
        }
    }

    @Test
    func `The pipeline resolves a standard run that allows a restore image patch with its origin`() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("patch-scope-\(UUID().uuidString)")
        let pipeline = FirmwarePipeline(
            vmDirectory: directory,
            preset: FirmwarePatchSetCatalog.standardPreset,
            allowedPatches: ["filesystem-boot-cryptex_merge"],
        )
        let thrown = #expect(throws: VPhonePatchPlanError.self) {
            try pipeline.resolvePlan(iOSBase: nil, cloudOS: nil)
        }
        let text = try #require(thrown).description
        #expect(text.contains("declared by patch set com.vphone.patchset.restore.image"))
        #expect(text.contains("minimal, watchos"))
        #expect(text.hasSuffix("; run vphone-cli fw set-patches <machine> --preset standard to clear it"))
    }

    @Test
    func `set-patches lists every uncarried id, sorted, and skips carried and undeclared ones`() {
        let messages = VPhonePatchScope.uncarriedPatchMessages(
            ids: ["filesystem-boot-cryptex_merge", "kernel-exp-hv_vmm", "no-such-patch", "filesystem-boot-gpu_driver"],
            in: FirmwarePatchSetCatalog.bundled,
            preset: FirmwarePatchSetCatalog.standardPreset,
            presets: FirmwarePatchSetCatalog.builtInPresets,
        )
        let origin = "declared by patch set com.vphone.patchset.restore.image; presets that carry it: minimal, watchos"
        #expect(messages == [
            "Preset standard does not carry patch filesystem-boot-cryptex_merge (\(origin))",
            "Preset standard does not carry patch filesystem-boot-gpu_driver (\(origin))",
        ])
    }
}
