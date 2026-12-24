import Foundation
import Testing
@testable import VPhoneCoreKit

struct DisplayRefreshRateTests {
    private static let patch = "kernel-cfw-display_promotion"

    private func rate(
        selection: [String: Any]? = nil,
        plan: [String: Any]? = nil,
        family: VPhoneGuestDevice.Family = .iPhone,
    ) throws -> Int {
        let machine = FileManager.default.temporaryDirectory.appendingPathComponent("vphone-refresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: machine, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: machine) }
        for (name, content) in [("PatchSelection.plist", selection), ("PatchPlan.plist", plan)] {
            guard let content else { continue }
            try PropertyListSerialization.data(fromPropertyList: content, format: .xml, options: 0)
                .write(to: machine.appendingPathComponent(name))
        }
        return VPhoneDisplayRefreshRate.hertz(forMachineAt: machine, family: family)
    }

    @Test
    func `a machine with ProMotion in its plan runs at 120`() throws {
        #expect(try rate(plan: ["EnabledPatches": ["kernel-boot-x", Self.patch]]) == 120)
        #expect(try rate(plan: ["EnabledPatches": ["kernel-exp-display_refresh_120hz"]]) == 120)
        // On cloudOS 27.2 the patch finds no place. The plan lists it as enabled and as unplaced.
        #expect(try rate(plan: ["EnabledPatches": [Self.patch], "UnplacedPatches": [Self.patch]]) == 120)
    }

    @Test
    func `a preset without ProMotion stays at 60`() throws {
        #expect(try rate(plan: ["EnabledPatches": [String]()]) == 60)
        #expect(try rate(plan: ["EnabledPatches": ["kernel-boot-x"]], family: .vision) == 60)
    }

    @Test
    func `the owner's choice comes before the plan`() throws {
        let on = ["EnabledPatches": [Self.patch]], off = ["EnabledPatches": [String]()]
        #expect(try rate(selection: ["BlockedPatches": [Self.patch]], plan: on) == 60)
        #expect(try rate(selection: ["AllowedPatches": [Self.patch]], plan: off) == 120)
        #expect(try rate(selection: ["BlockedPatches": [String](), "AllowedPatches": [String]()], plan: on) == 120)
    }

    @Test
    func `a machine without records`() throws {
        #expect(try rate() == 120)
        #expect(try rate(family: .vision) == 60)
        #expect(try rate(plan: ["Preset": "standard"]) == 120)
    }
}
