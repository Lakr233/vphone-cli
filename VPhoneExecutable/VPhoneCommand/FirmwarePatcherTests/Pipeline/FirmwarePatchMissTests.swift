// FirmwarePatchMissTests.swift — A selected patch whose place is not found is reported, in every component.
//
// Up to 3.4.5 only the kernelcache was looked at. Any other component passed as
// soon as one of its patches landed, so TXM without its developer mode patch
// was "patched", and a machine that cannot boot was the first to say so.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

/// Writes one record for each of `written`, and says what it knows of others.
private final class RecordingPatcher: Patcher, PatchOutcomeReporting {
    let component: String
    let verbose = false
    private let written: Set<String>
    let patchesInPlace: Set<String>
    let patchesNotNeeded: [String: String]
    let patchesUntriedByVersion: Set<String>

    init(component: String, written: Set<String>, outcomes: PatchOutcomes = PatchOutcomes()) {
        self.component = component
        self.written = written
        patchesInPlace = outcomes.inPlace
        patchesNotNeeded = outcomes.notNeeded
        patchesUntriedByVersion = outcomes.untriedByVersion
    }

    func findAll() throws -> [PatchRecord] {
        written.sorted().map {
            PatchRecord(
                patchID: $0, component: component, fileOffset: 0,
                originalBytes: Data([0]), patchedBytes: Data([1]), description: "",
            )
        }
    }

    func apply() throws -> Int {
        written.count
    }
}

private struct RawFirmwareLoader: FirmwarePipeline.FirmwareLoader {
    func load(from url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func save(_ data: Data, to url: URL) throws {
        try data.write(to: url)
    }
}

@Suite("A selected patch that is not found")
struct FirmwarePatchMissTests {
    private static let serialLabel = "ibec-cfw-serial_label"
    private static let bootArgs = "ibec-boot-boot_args"

    private static func record(_ patch: String, of component: String) -> PatchRecord {
        PatchRecord(
            patchID: patch, component: component, fileOffset: 0,
            originalBytes: Data([0]), patchedBytes: Data([9]), description: "",
        )
    }

    /// Patches one file as `component`, with only `selected` turned on.
    private func patch(
        _ component: VPhoneFirmwareComponent = .iBEC,
        names: [String]? = nil,
        selected: Set<String>,
        written: Set<String>,
        writtenLater: Set<String> = [],
        outcomes: PatchOutcomes = PatchOutcomes(),
        standIn: String? = nil,
    ) throws -> (pipeline: FirmwarePipeline, result: Result<[PatchRecord], any Error>) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let restoreDir = root.appendingPathComponent("iPhone17,3_27.3_24C69_Restore")
        try FileManager.default.createDirectory(at: restoreDir, withIntermediateDirectories: true)


        let preset = VPhonePatchPreset(
            identifier: "test", title: "Test", summary: "",
            patchSets: FirmwarePatchSetCatalog.standardPreset.patchSets, selection: .allow(selected),
        )
        let pipeline = FirmwarePipeline(
            vmDirectory: root, variant: .jb, verbose: false, preset: preset, loader: RawFirmwareLoader(),
        )
        let plan = try #require(try pipeline.resolvePlan(iOSBase: VPhoneVersion("27.3"), cloudOS: VPhoneVersion("26.4")))
        #expect(plan.enabled == selected)
        // With two names, the second image takes `writtenLater`.
        let descriptors = try (names ?? [component.rawValue]).enumerated().map { index, name in
            try Data([0, 0, 0, 0]).write(to: restoreDir.appendingPathComponent(name))
            return FirmwarePipeline.ComponentDescriptor(
                name: name, inRestoreDir: true, searchPatterns: [name],
                patcherFactories: [{ _, _ in
                    RecordingPatcher(component: name, written: index == 0 ? written : writtenLater, outcomes: outcomes)
                }],
                replacement: standIn.map { patch in
                    { (Data([9, 9]), Self.record(patch, of: name)) }
                },
            )
        }
        let result = Result { try pipeline.patchComponents(descriptors, restoreDir: restoreDir, plan: plan) }
        return (pipeline, result)
    }

    @Test func `exactly the patch without a place is reported`() throws {
        let (pipeline, result) = try patch(selected: [Self.serialLabel, Self.bootArgs], written: [Self.bootArgs])
        #expect(pipeline.unplacedPatches == [Self.serialLabel])
        // The guest boots without the label: the run goes on.
        #expect(try result.get().map(\.patchID) == [Self.bootArgs])
    }

    @Test func `a missed boot-essential patch ends the run`() throws {
        let (pipeline, result) = try patch(selected: [Self.serialLabel, Self.bootArgs], written: [Self.serialLabel])
        #expect(pipeline.unplacedPatches == [Self.bootArgs])
        let error = #expect(throws: PatcherError.self) { try result.get() }
        #expect(error?.description.contains(Self.bootArgs) == true)
    }

    @Test(arguments: [
        (VPhoneFirmwareComponent.txm, "txm-cfw-get_task_allow", "txm-cfw-debugger_entitlement"),
        (.llb, "llb-boot-boot_args", "llb-cfw-serial_label"),
        (.deviceTree, "devicetree-cfw-serial_number", "devicetree-cfw-product_audio_node"),
    ])
    func `every component is looked at`(component: VPhoneFirmwareComponent, placed: String, missed: String) throws {
        let (pipeline, _) = try patch(component, selected: [placed, missed], written: [placed])
        #expect(pipeline.unplacedPatches == [missed])
    }

    /// The kernel of an Apple Watch: the mix that replaces the shipped file is
    /// the only patch the preset selects for it.
    @Test func `a stand-in is a patch of its own`() throws {
        let (pipeline, result) = try patch(selected: [Self.bootArgs], written: [], standIn: Self.bootArgs)
        #expect(try result.get().map(\.patchID) == [Self.bootArgs])
        #expect(pipeline.misses.isEmpty)
    }

    @Test func `a patch without a place in the stand-in is missed by its name`() throws {
        let (pipeline, result) = try patch(
            selected: [Self.serialLabel, Self.bootArgs], written: [], standIn: Self.serialLabel,
        )
        #expect(pipeline.unplacedPatches == [Self.bootArgs])
        let error = #expect(throws: PatcherError.self) { try result.get() }
        #expect(error?.description.contains(Self.bootArgs) == true)
    }

    @Test func `a patch whose result is already there is not missed`() throws {
        let (pipeline, result) = try patch(
            selected: [Self.serialLabel, Self.bootArgs], written: [Self.serialLabel],
            outcomes: PatchOutcomes(inPlace: [Self.bootArgs]),
        )
        #expect(try result.get().count == 1)
        #expect(pipeline.misses.isEmpty)
        // It is in the firmware, so it counts as applied.
        #expect(!pipeline.notApplicablePatches.contains(Self.bootArgs))
    }

    @Test func `a patch that is not needed is recorded as such`() throws {
        for outcomes in [
            PatchOutcomes(notNeeded: [Self.bootArgs: "a fact"]), PatchOutcomes(untriedByVersion: [Self.bootArgs]),
        ] {
            let (pipeline, result) = try patch(
                selected: [Self.serialLabel, Self.bootArgs], written: [Self.serialLabel], outcomes: outcomes,
            )
            #expect(try result.get().count == 1)
            #expect(pipeline.misses.isEmpty)
            #expect(pipeline.notApplicablePatches == [Self.bootArgs])
        }
    }

    /// A guest that presents its board has a shared and an installed tree, and
    /// each gets only some of the patches.
    @Test func `the two device trees are one component`() throws {
        let artwork = "devicetree-cfw-ipad_artwork"
        let serial = "devicetree-cfw-serial_number"
        let (pipeline, result) = try patch(
            .deviceTree, names: ["DeviceTree", "GuestDeviceTree"],
            selected: [artwork, serial], written: [artwork, serial], outcomes: PatchOutcomes(notNeeded: [artwork: "a fact"]),
        )
        #expect(try result.get().count == 2)
        #expect(pipeline.misses.isEmpty)
        #expect(pipeline.notApplicablePatches.isEmpty)

        let (other, _) = try patch(
            .deviceTree, names: ["DeviceTree", "GuestDeviceTree"],
            selected: [artwork, serial], written: [serial], writtenLater: [serial],
        )
        #expect(other.misses.map(\.identifier) == [artwork])
    }

    @Test func `the line names the patch, the component and the firmware`() throws {
        let (pipeline, _) = try patch(selected: [Self.serialLabel, Self.bootArgs], written: [Self.serialLabel])
        let line = try #require(pipeline.misses.first).line(firmware: FirmwarePatchMiss.firmware(iOS: "27.3", cloudOS: "26.4"))
        for part in [Self.bootArgs, "iBEC", "iOS 27.3 on cloudOS 26.4", "the finder did not match", "boot-essential"] {
            #expect(line.contains(part))
        }
    }

    @Test func `nothing is missed when every selected patch has a record`() throws {
        let both: Set = [Self.serialLabel, Self.bootArgs]
        let (pipeline, result) = try patch(selected: both, written: both)
        #expect(pipeline.unplacedPatches.isEmpty)
        #expect(try result.get().count == 2)
    }
}
