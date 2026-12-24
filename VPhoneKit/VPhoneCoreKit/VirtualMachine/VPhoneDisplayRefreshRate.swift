import Foundation

/// The refresh rate that `vphone-hv` gives the guest's display.
///
/// The guest draws at the rate of the host's display mode. ProMotion began as a
/// kernel patch that wrote 120 Hz over it, which finds no place in newer kernels,
/// so the machine's choice for that patch now also sets the mode itself. See
/// `Research/Guest/display_refresh_rate.md`.
public enum VPhoneDisplayRefreshRate {
    /// The patch, under its name and the one that 2.4.2 to 2.9.0 wrote.
    public static let proMotionPatches: Set<String> = ["kernel-cfw-display_promotion", "kernel-exp-display_refresh_120hz"]

    /// 120, or 60 where the owner or the machine's preset leaves ProMotion out.
    public static func hertz(forMachineAt directory: URL, family: VPhoneGuestDevice.Family) -> Int {
        let selection = plist("PatchSelection.plist", in: directory)
        if names("BlockedPatches", of: selection) { return 60 }
        if names("AllowedPatches", of: selection) { return 120 }
        let plan = plist("PatchPlan.plist", in: directory)
        if plan?["EnabledPatches"] is [String] { return names("EnabledPatches", of: plan) ? 120 : 60 }
        return family == .vision ? 60 : 120
    }

    private static func names(_ key: String, of plist: [String: Any]?) -> Bool {
        !proMotionPatches.isDisjoint(with: plist?[key] as? [String] ?? [])
    }

    private static func plist(_ name: String, in directory: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }
}
