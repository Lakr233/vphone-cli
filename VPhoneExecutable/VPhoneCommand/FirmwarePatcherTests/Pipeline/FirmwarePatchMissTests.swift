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
/// `late` is what it learns only while it applies them.
private final class RecordingPatcher: Patcher, PatchOutcomeReporting {
    struct Late {
        var written: Set<String> = []
        var outcomes = PatchOutcomes()
    }

    let component: String
    let verbose = false
    private let written: Set<String>
    private var outcomes: PatchOutcomes
    private let late: Late
    private(set) var recordsFromApply: [PatchRecord] = []

    var patchesInPlace: Set<String> { outcomes.inPlace }
    var patchesNotNeeded: [String: String] { outcomes.notNeeded }
    var patchesUntriedByVersion: Set<String> { outcomes.untriedByVersion }
    var patchesLeftOut: [String: FirmwarePatchLeftOut] { outcomes.leftOut }

    init(component: String, written: Set<String>, outcomes: PatchOutcomes = PatchOutcomes(), late: Late = Late()) {
        self.component = component
        self.written = written
        self.outcomes = outcomes
        self.late = late
    }

    func findAll() throws -> [PatchRecord] {
        records(written)
    }

    func apply() throws -> Int {
        recordsFromApply = records(late.written)
        outcomes.inPlace.formUnion(late.outcomes.inPlace)
        outcomes.notNeeded.merge(late.outcomes.notNeeded) { first, _ in first }
        outcomes.leftOut.merge(late.outcomes.leftOut) { first, _ in first }
        return written.count
    }

    private func records(_ identifiers: Set<String>) -> [PatchRecord] {
        identifiers.sorted().map {
            PatchRecord(
                patchID: $0, component: component, fileOffset: 0,
                originalBytes: Data([0]), patchedBytes: Data([1]), description: "",
            )
        }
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
        late: RecordingPatcher.Late = .init(),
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
                    RecordingPatcher(component: name, written: index == 0 ? written : writtenLater, outcomes: outcomes, late: late)
                }],
                replacement: standIn.map { patch in
                    { (Data([9, 9]), [Self.record(patch, of: name)]) }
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

    // MARK: - Facts learned while applying

    private static let leftOut = FirmwarePatchLeftOut(
        facts: "the system submits 0x560 bytes and the kernel accepts only 0x588", consequence: "no change between the two is known",
    )

    /// The finder matched and read everything, and no known change fits. That is
    /// a miss with its own reason, and the guest starts without the patch.
    @Test(arguments: [true, false])
    func `a patch left out by facts is a miss that does not end the run`(whileApplying: Bool) throws {
        let facts = PatchOutcomes(leftOut: [Self.bootArgs: Self.leftOut])
        let (pipeline, result) = try patch(
            selected: [Self.serialLabel, Self.bootArgs], written: [Self.serialLabel],
            outcomes: whileApplying ? PatchOutcomes() : facts, late: .init(outcomes: whileApplying ? facts : PatchOutcomes()),
        )
        #expect(try result.get().map(\.patchID) == [Self.serialLabel])
        // The plan and the receipt take their `Missed` from here.
        #expect(pipeline.unplacedPatches == [Self.bootArgs])
        #expect(pipeline.notApplicablePatches.isEmpty)
        let miss = try #require(pipeline.misses.first)
        let line = miss.line(firmware: FirmwarePatchMiss.firmware(iOS: "26.1", cloudOS: "26.4"))
        for part in ["[!] MISSED \(Self.bootArgs)", "iOS 26.1 on cloudOS 26.4", "0x560", "0x588"] {
            #expect(line.contains(part))
        }
        #expect(!line.contains(FirmwarePatchMiss.finderDidNotMatch))
        let summary = try #require(FirmwarePatchMiss.summary(pipeline.misses))
        #expect(summary.hasPrefix("[!] 1 selected patch(es) MISSED: \(Self.bootArgs)"))
        #expect(!summary.contains("finder needs a repair"))
    }

    /// The way around "a miss is an error" is for a finder that matched. One
    /// that did not throws, or says nothing, and both still end the run.
    @Test func `a finder that did not match is never left out`() throws {
        let declaration = try #require(FirmwarePatchSetCatalog.allDeclarations.first { $0.identifier == Self.bootArgs })
        #expect(declaration.bootEssential)
        let unmatched = [FirmwarePatchMiss(declaration), FirmwarePatchMiss(declaration, reason: FirmwarePatchMiss.reason(for: PatcherError.patchSiteNotFound("x")))]
        for miss in unmatched {
            #expect(!miss.isLeftOut)
            #expect(throws: PatcherError.self) { try FirmwarePatchMiss.requireBootEssentials([miss], firmware: "") }
            // Also beside one that was left out.
            #expect(throws: PatcherError.self) {
                try FirmwarePatchMiss.requireBootEssentials([FirmwarePatchMiss(declaration, leftOut: Self.leftOut), miss], firmware: "")
            }
            #expect(FirmwarePatchMiss.summary([miss])?.contains("finder needs a repair") == true)
        }
        #expect(throws: Never.self) {
            try FirmwarePatchMiss.requireBootEssentials([FirmwarePatchMiss(declaration, leftOut: Self.leftOut)], firmware: "")
        }
    }

    /// `cfw update-kernel` with the kernelcache of an earlier run.
    @Test func `what an earlier run did not write is no fault of a finder`() throws {
        let declaration = try #require(FirmwarePatchSetCatalog.allDeclarations.first { $0.identifier == Self.bootArgs })
        let older = FirmwarePatchMiss(declaration, reason: FirmwarePatchMiss.notWrittenByLastRun)
        let summary = try #require(FirmwarePatchMiss.summary([older]))
        #expect(summary.contains(Self.bootArgs) && summary.contains("last `fw patch`"))
        #expect(!summary.contains("finder needs a repair"))
        #expect(FirmwarePatchMiss.summary([older, FirmwarePatchMiss(declaration)])?.contains("finder needs a repair") == true)
    }

    @Test func `a record and a fact from applying settle their patches`() throws {
        let (applied, records) = try patch(
            selected: [Self.serialLabel, Self.bootArgs], written: [Self.serialLabel], late: .init(written: [Self.bootArgs]),
        )
        #expect(try records.get().map(\.patchID) == [Self.serialLabel, Self.bootArgs])
        #expect(applied.misses.isEmpty && applied.notApplicablePatches.isEmpty)

        let (native, result) = try patch(
            selected: [Self.serialLabel, Self.bootArgs], written: [Self.serialLabel],
            late: .init(outcomes: PatchOutcomes(notNeeded: [Self.bootArgs: "a fact"])),
        )
        #expect(try result.get().map(\.patchID) == [Self.serialLabel])
        #expect(native.misses.isEmpty)
        #expect(native.notApplicablePatches == [Self.bootArgs])
    }

    /// What was written stays on record: a patcher that then calls the patch not
    /// applied contradicts itself, and the run ends with the patch's name.
    @Test func `a written patch cannot be reported as not applied afterwards`() throws {
        for outcomes in [PatchOutcomes(notNeeded: [Self.bootArgs: "a fact"]), PatchOutcomes(leftOut: [Self.bootArgs: Self.leftOut])] {
            for late in [RecordingPatcher.Late(outcomes: outcomes), .init(written: [Self.bootArgs], outcomes: outcomes)] {
                let (_, result) = try patch(
                    selected: [Self.serialLabel, Self.bootArgs],
                    written: late.written.isEmpty ? [Self.serialLabel, Self.bootArgs] : [Self.serialLabel], late: late,
                )
                let error = #expect(throws: PatcherError.self) { try result.get() }
                #expect(error?.description.contains(Self.bootArgs) == true)
            }
        }
    }

    /// The patchers that were there before this step learn nothing in `apply()`:
    /// asking them again changes no outcome and adds no record.
    @Test func `the other patchers keep their outcomes`() throws {
        let sptm = SPTMSecondaryCPUPatcher(
            data: SPTMSecondaryCPUTests.image(code: SPTMSecondaryCPUTests.code(SPTMSecondaryCPUTests.resetPath)), verbose: false,
        )
        let trees = DeviceTreeGuestDeviceTests.Guest.allCases.map { guest in
            DeviceTreePatcher(
                data: DeviceTreeGuestDeviceTests.tree.serialized(), verbose: false, device: guest.device, role: guest.role,
                sourceTree: (guest.device.family == .appleTV ? DeviceTreeGuestDeviceTests.tvBoard() : DeviceTreeGuestDeviceTests.board()).serialized(),
            )
        }
        let patchers: [any Patcher & PatchOutcomeReporting] = [sptm] + trees
        for patcher in patchers {
            let records = try patcher.findAll()
            var before = PatchOutcomes()
            before.add(patcher)
            _ = try patcher.apply()
            var after = before
            try after.addAfterApply(patcher, records: records)
            #expect(after == before, "\(patcher.component)")
            #expect(patcher.recordsFromApply.isEmpty && patcher.patchesLeftOut.isEmpty)
        }
        // A fact that was known before the write never made a record void.
        let (pipeline, result) = try patch(
            selected: [Self.bootArgs], written: [Self.bootArgs], outcomes: PatchOutcomes(notNeeded: [Self.bootArgs: "a fact"]),
        )
        #expect(try result.get().map(\.patchID) == [Self.bootArgs])
        #expect(pipeline.misses.isEmpty && pipeline.notApplicablePatches.isEmpty)
    }

    @Test func `nothing is missed when every selected patch has a record`() throws {
        let both: Set = [Self.serialLabel, Self.bootArgs]
        let (pipeline, result) = try patch(selected: both, written: both)
        #expect(pipeline.unplacedPatches.isEmpty)
        #expect(try result.get().count == 2)
    }
}
