// VPhoneVirtualMachinePatchSelection.swift — `<vm>/PatchSelection.plist`, a VM's choice of patches.

import Foundation
import VPhonePatchKit

/// A VM's patch choice: a preset, plus the boxes the user changed.
///
/// Only the differences from the preset are stored. A patch nobody touched follows
/// whatever the preset says, so a later preset revision reaches VMs that never
/// overrode it.
public struct VPhoneVirtualMachinePatchSelection: Codable, Sendable, Hashable {
    public var presetIdentifier: String
    /// Patches the user unchecked.
    public var blockedPatches: [String]
    /// Patches the user checked that the preset leaves off. Each still has to pass
    /// its own version gate, so checking a box cannot put a patch on an OS it was
    /// never meant for.
    public var allowedPatches: [String]

    public init(
        presetIdentifier: String = VPhonePatchPreset.standardIdentifier,
        blockedPatches: [String] = [],
        allowedPatches: [String] = [],
    ) {
        self.presetIdentifier = presetIdentifier
        self.blockedPatches = blockedPatches
        self.allowedPatches = allowedPatches
    }

    private enum CodingKeys: String, CodingKey {
        case presetIdentifier = "Preset"
        case blockedPatches = "BlockedPatches"
        case allowedPatches = "AllowedPatches"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        presetIdentifier = try container.decodeIfPresent(String.self, forKey: .presetIdentifier)
            ?? VPhonePatchPreset.standardIdentifier
        // A record outlives the bundle that wrote it. Names that were renamed, merged
        // or withdrawn since are read as `FirmwarePatchSetCatalog` maps them.
        blockedPatches = try FirmwarePatchSetCatalog.currentExcludedIdentifiers(
            container.decodeIfPresent([String].self, forKey: .blockedPatches) ?? [],
        )
        allowedPatches = try FirmwarePatchSetCatalog.currentIdentifiers(
            container.decodeIfPresent([String].self, forKey: .allowedPatches) ?? [],
        )
    }
}
