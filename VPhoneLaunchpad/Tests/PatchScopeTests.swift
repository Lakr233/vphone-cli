import Foundation

@main
struct PatchScopeTests {
    static func main() throws {
        try bootEssentialWarning()
        try carriedRule()
        try setRefusesUncarried()
        try pendingPlaces()
    }

    /// A catalog shaped like `fw patches --json`: set A is carried by both
    /// presets, set R only by `minimal`. `patchSets` is left out of the active
    /// preset when `omitPatchSets` is set, as a bundle that predates it does.
    static func catalog(active: String, omitPatchSets: Bool = false, inPreset: Set<String>) throws -> VPhoneLaunchpadPatchCatalog {
        func patch(_ id: String, set: String, target: String = "kernelcache", essential: Bool) -> String {
            """
            {"identifier":"\(id)","title":"\(id)","summary":"","patchSet":"\(set)","patchSetName":"\(set)",
             "target":"\(target)","applicability":"any","bootEssential":\(essential),"inPreset":\(inPreset.contains(id))}
            """
        }
        func preset(_ id: String, sets: [String]) -> String {
            let sets = omitPatchSets && id == active ? "" : #","patchSets":[\#(sets.map { "\"\($0)\"" }.joined(separator: ","))]"#
            return #"{"identifier":"\#(id)","title":"\#(id)","summary":""\#(sets)}"#
        }
        let json = """
        {"activePreset":"\(active)","blockedPatches":[],"allowedPatches":[],
         "presets":[\(preset("standard", sets: ["A"])),\(preset("minimal", sets: ["A", "R"]))],
         "patches":[\(patch("a1", set: "A", essential: true)),\(patch("g", set: "A", target: "dyldSharedCache", essential: false)),
                    \(patch("ge", set: "A", target: "dyldSharedCache", essential: true)),
                    \(patch("r1", set: "R", essential: true)),\(patch("r2", set: "R", essential: true))]}
        """
        return try JSONDecoder().decode(VPhoneLaunchpadPatchCatalog.self, from: Data(json.utf8))
    }

    static func ids(_ patches: [VPhoneLaunchpadPatchCatalog.Patch]) -> [String] {
        patches.map(\.identifier)
    }

    static func bootEssentialWarning() throws {
        let standard = try catalog(active: "standard", inPreset: ["a1", "ge"])
        precondition(
            VPhoneLaunchpadPatchSelection(preset: "standard").bootEssentialOff(in: standard).isEmpty,
            "An uncarried set's boot-essential patches are not counted under standard",
        )
        let guestEssentialBlocked = VPhoneLaunchpadPatchSelection(preset: "standard", blocked: ["ge"])
        let offPatches = guestEssentialBlocked.bootEssentialOff(in: standard)
        precondition(ids(offPatches) == ["ge"] && offPatches.allSatisfy { !$0.isBootChain },
                     "A blocked boot-essential guest patch is flagged outside the boot chain")

        let minimal = try catalog(active: "minimal", inPreset: ["a1", "r1"])
        let blocked = VPhoneLaunchpadPatchSelection(preset: "minimal", blocked: ["r1"])
        precondition(ids(blocked.bootEssentialOff(in: minimal)).contains("r1"), "A blocked carried patch is listed")

        let unknown = try catalog(active: "standard", omitPatchSets: true, inPreset: ["a1", "r1"])
        let off = VPhoneLaunchpadPatchSelection(preset: "standard", blocked: ["r1"])
        precondition(ids(off.bootEssentialOff(in: unknown)).contains("r1"), "Without patchSets every patch counts as carried")
    }

    static func carriedRule() throws {
        let standard = try catalog(active: "standard", inPreset: ["a1"])
        let a1 = try require(standard.patch("a1"))
        let r1 = try require(standard.patch("r1"))
        precondition(standard.carries(a1), "standard carries set A")
        precondition(!standard.carries(r1), "standard does not carry set R")
        precondition(standard.carryingPresets(of: r1).map(\.identifier) == ["minimal"], "Only minimal carries R")
        precondition(standard.carryingPresets(of: a1).map(\.identifier) == ["standard", "minimal"], "Catalog order")
    }

    static func setRefusesUncarried() throws {
        let standard = try catalog(active: "standard", inPreset: ["a1"])
        let a1 = try require(standard.patch("a1"))
        let r1 = try require(standard.patch("r1"))
        var selection = VPhoneLaunchpadPatchSelection(preset: "standard")
        selection.set(r1, on: true, in: standard)
        precondition(selection == VPhoneLaunchpadPatchSelection(preset: "standard"), "An uncarried patch is not recorded")
        selection.set(a1, on: false, in: standard)
        precondition(selection.blocked == ["a1"] && selection.allowed.isEmpty, "A carried patch is recorded as before")
    }

    /// The rows of the inspector say what is pending in each place. Together
    /// they are all of it, whichever step delivers a patch: the kernel of a
    /// machine with a customised system waits for a restore, and AVPBooter is
    /// written by `fw patch`.
    static func pendingPlaces() throws {
        func catalog(_ patches: [(part: String, target: String, delivery: String?)], names: Bool = true) throws -> VPhoneLaunchpadPatchCatalog {
            let patches = patches.enumerated().map { index, patch in
                let part = names ? #""part":"\#(patch.part)","# : ""
                let delivery = names ? patch.delivery.map { #""delivery":"\#($0)","# } ?? "" : ""
                return """
                {"identifier":"p\(index)","title":"","summary":"","patchSet":"A","patchSetName":"A","target":"\(patch.target)",
                 \(part)\(delivery)"pending":true,"applicability":"any","bootEssential":false,"inPreset":true}
                """
            }
            let json = """
            {"activePreset":"standard","blockedPatches":[],"allowedPatches":[],"presets":[],"installed":true,
             "pendingPatches":\(patches.count),"patches":[\(patches.joined(separator: ","))]}
            """
            return try JSONDecoder().decode(VPhoneLaunchpadPatchCatalog.self, from: Data(json.utf8))
        }
        // Every delivery of `FirmwarePatchDelivery`, and one of a later bundle.
        let cases: [(part: String, target: String, delivery: String?, place: VPhoneLaunchpadPatchCatalog.Place)] = [
            ("AVPBooter", "AVPBooter", "fw-patch", .bootChain),
            ("LLB", "LLB", "restore", .bootChain),
            ("Filesystem", "Filesystem", "restore", .bootChain),
            ("kernelcache", "kernelcache", "restore", .kernel),
            ("kernelcache", "kernelcache", "update-kernel", .kernel),
            ("Guest", "dyldSharedCache", "update-environment", .guest),
            ("LLB", "LLB", "a-later-step", .bootChain),
            ("Guest", "dyldSharedCache", nil, .guest),
        ] + VPhoneFirmwareComponent.allCases.map {
            // Every part `fw patch` writes, by the names the bundle reports.
            ($0.rawValue, VPhonePatchTarget.firmware($0).description, "restore", $0 == .kernelcache ? .kernel : .bootChain)
        } + [
            .dyldSharedCache, .prebootDeviceTree, .guestExecutable(path: "/sbin/launchd"),
            .guestEntitlements(path: "/sbin/launchd"), .guestFile(path: "/usr/lib/libprefsfix.dylib"),
        ].map { (target: VPhonePatchTarget) in ("Guest", target.description, "update-environment", .guest) }
        for names in [true, false] {
            for entry in cases {
                let only = try catalog([(entry.part, entry.target, entry.delivery)], names: names)
                for place in VPhoneLaunchpadPatchCatalog.Place.allCases {
                    let count = only.pendingPatches(in: place)
                    precondition(count == (place == entry.place ? 1 : 0), "\(entry): \(count) in \(place)")
                }
                let blocked = VPhoneLaunchpadPatchSelection(blocked: ["p0"])
                precondition(only.guestOverrides(blocked) == (entry.place == .guest ? ["p0"] : []), "\(entry) as an override")
                precondition(!names || only.needsRestore == (entry.delivery == "restore"), "\(entry) needs a restore")
                precondition(!names || only.updatableKernelPatches == (entry.delivery == "update-kernel" ? 1 : 0), "\(entry) is updatable")
            }
            let all = try catalog(cases.map { ($0.part, $0.target, $0.delivery) }, names: names)
            let sum = VPhoneLaunchpadPatchCatalog.Place.allCases.map(all.pendingPatches(in:)).reduce(0, +)
            precondition(sum == all.pendingPatches && sum == cases.count, "The places add up to \(sum)")
        }
    }

    struct Missing: Error {}

    static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw Missing() }
        return value
    }
}
