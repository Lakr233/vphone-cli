import Foundation

@main
struct PatchScopeTests {
    static func main() throws {
        try bootEssentialWarning()
        try carriedRule()
        try setRefusesUncarried()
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

    struct Missing: Error {}

    static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw Missing() }
        return value
    }
}
