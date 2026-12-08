import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit

@Suite("Recorded VM plan for environment updates")
struct VPhoneVirtualMachinePatchPlanTests {
    typealias Plan = VPhoneVirtualMachinePatchPlan

    private func withMachine(_ test: (VPhoneConfinedDirectory) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        try test(VPhoneConfinedDirectory(root: url.path))
    }

    @Test(arguments: [nil, Data("invalid plist".utf8), Data("<plist><dict/></plist>".utf8)] as [Data?])
    func unusablePlanRefusesEnvironmentUpdate(contents: Data?) throws {
        try withMachine { machine in
            if let contents {
                try machine.writeFile(Plan.fileName, contents: contents, mode: 0o600)
            }
            #expect(throws: (any Error).self) {
                try Plan.read(in: machine, requiredForEnvironmentUpdate: true)
            }
            #expect(try Plan.read(in: machine, requiredForEnvironmentUpdate: false) == nil)
        }
    }

    @Test(arguments: [[], ["system-example"]])
    func readablePlanPreservesRecordedSelection(patches: [String]) throws {
        try withMachine { machine in
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["Preset": "standard", "EnabledPatches": patches],
                format: .binary, options: 0,
            )
            try machine.writeFile(Plan.fileName, contents: data, mode: 0o600)
            let plan = try #require(try Plan.read(in: machine, requiredForEnvironmentUpdate: true))
            #expect(plan.enabledPatches == patches)
        }
    }
}
