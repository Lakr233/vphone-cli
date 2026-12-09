// VPhonePatchScope.swift — Which set declares a patch, and which presets carry that set.
//
// A selection may only name patches of sets its preset carries. The resolver and
// `fw set-patches` both refuse the rest, and both say where the patch lives so the
// message points at a fix instead of at a typo that is not there.

import Foundation

public enum VPhonePatchScope {
    /// The identifier of the first manifest that declares `identifier`, or nil.
    public static func declaringSet(of identifier: String, in manifests: [VPhonePatchSetManifest]) -> String? {
        manifests.first { $0.patches.contains { $0.identifier == identifier } }?.identifier
    }

    /// The identifiers of the presets that name `patchSet`, in the order given.
    public static func carryingPresets(of patchSet: String, in presets: [VPhonePatchPreset]) -> [String] {
        presets.filter { $0.patchSets.contains { $0.identifier == patchSet } }.map(\.identifier)
    }

    /// "declared by patch set <set>; presets that carry it: <ids>", with
    /// "no bundled preset carries it" in place of the list when there are none.
    /// Nil when no manifest declares `identifier`.
    public static func origin(
        of identifier: String,
        in manifests: [VPhonePatchSetManifest],
        presets: [VPhonePatchPreset],
    ) -> String? {
        guard let set = declaringSet(of: identifier, in: manifests) else { return nil }
        let carriers = carryingPresets(of: set, in: presets)
        let tail = carriers.isEmpty
            ? "no bundled preset carries it"
            : "presets that carry it: \(carriers.joined(separator: ", "))"
        return "declared by patch set \(set); \(tail)"
    }

    /// One line per id, sorted, for each id whose declaring set `preset` does not
    /// carry. An id no manifest declares is not reported here.
    public static func uncarriedPatchMessages(
        ids: [String],
        in manifests: [VPhonePatchSetManifest],
        preset: VPhonePatchPreset,
        presets: [VPhonePatchPreset],
    ) -> [String] {
        let carried = Set(preset.patchSets.map(\.identifier))
        return ids.sorted().compactMap { id in
            guard let set = declaringSet(of: id, in: manifests), !carried.contains(set),
                  let origin = origin(of: id, in: manifests, presets: presets)
            else { return nil }
            return "Preset \(preset.identifier) does not carry patch \(id) (\(origin))"
        }
    }
}
