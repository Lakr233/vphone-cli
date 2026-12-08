import Foundation
import VPhoneCoreKit
import VPhonePatchKit

/// What `fw patch` resolved, recorded for `cfw install`.
public struct VPhoneVirtualMachinePatchPlan: Codable, Sendable, Hashable {
    public var presetIdentifier: String
    public var patchSets: [String]
    public var enabledPatches: [String]
    public var notApplicablePatches: [String]
    public var iOSBaseVersion: String?
    public var cloudOSVersion: String?
    /// The preset's knobs, carried through so `cfw install` reads the same values
    /// the boot chain was built with rather than resolving the preset again.
    public var parameters: [String: String]

    public init(
        plan: VPhonePatchPlan,
        iOSBase: VPhoneVersion?,
        cloudOS: VPhoneVersion?,
        notApplicablePatches: Set<String> = [],
    ) {
        presetIdentifier = plan.presetIdentifier
        patchSets = plan.patchSets.map(\.identifier)
        let notApplicable = notApplicablePatches.intersection(plan.enabled)
        enabledPatches = plan.enabled.subtracting(notApplicable).sorted()
        self.notApplicablePatches = notApplicable.sorted()
        iOSBaseVersion = iOSBase?.description
        cloudOSVersion = cloudOS?.description
        parameters = plan.parameters
    }

    /// Whether the patch declaring `identifier` was turned on for this VM.
    public func isEnabled(_ identifier: String) -> Bool {
        enabledPatches.contains(identifier)
    }

    public var selectedPatches: Set<String> {
        Set(enabledPatches).union(notApplicablePatches)
    }

    private enum CodingKeys: String, CodingKey {
        case presetIdentifier = "Preset"
        case patchSets = "PatchSets"
        case enabledPatches = "EnabledPatches"
        case notApplicablePatches = "NotApplicablePatches"
        case iOSBaseVersion = "IOSBaseVersion"
        case cloudOSVersion = "CloudOSVersion"
        case parameters = "Parameters"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        presetIdentifier = try container.decode(String.self, forKey: .presetIdentifier)
        patchSets = try container.decodeIfPresent([String].self, forKey: .patchSets) ?? []
        enabledPatches = try FirmwarePatchSetCatalog.currentIdentifiers(
            container.decodeIfPresent([String].self, forKey: .enabledPatches) ?? [],
        )
        notApplicablePatches = try FirmwarePatchSetCatalog.currentIdentifiers(
            container.decodeIfPresent([String].self, forKey: .notApplicablePatches) ?? [],
        )
        iOSBaseVersion = try container.decodeIfPresent(String.self, forKey: .iOSBaseVersion)
        cloudOSVersion = try container.decodeIfPresent(String.self, forKey: .cloudOSVersion)
        parameters = try container.decodeIfPresent([String: String].self, forKey: .parameters) ?? [:]
    }

    public static let fileName = "PatchPlan.plist"

    /// Read the recorded plan through the pinned machine directory. An
    /// environment update must know the installed VM's selection before it
    /// opens the disk. Other installer modes retain their legacy fallback.
    public static func read(
        in bundleDirectory: VPhoneConfinedDirectory,
        requiredForEnvironmentUpdate: Bool,
    ) throws -> Self? {
        do {
            let data = try bundleDirectory.readData(fileName)
            let plan = try PropertyListDecoder().decode(Self.self, from: data)
            print("[*] Patch preset: \(plan.presetIdentifier)  (\(plan.enabledPatches.count) patches on)")
            return plan
        } catch {
            if requiredForEnvironmentUpdate {
                throw PatcherError.invalidFormat(
                    "cfw update-environment requires a readable \(fileName). "
                        + "If a backup of this VM contains the matching plan, restore it before retrying. (\(error))",
                )
            }
            print("[!] Could not read \(fileName): \(error). Continuing without a recorded plan.")
            return nil
        }
    }
}
