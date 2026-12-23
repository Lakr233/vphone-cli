import Foundation
import VPhoneCoreKit
import VPhonePatchKit

/// What `fw patch` resolved, recorded for `cfw install`.
public struct VPhoneVirtualMachinePatchPlan: Codable, Sendable, Hashable {
    public var presetIdentifier: String
    public var patchSets: [String]
    public var enabledPatches: [String]
    public var notApplicablePatches: [String]
    /// The enabled kernel patches that are not in the patched kernelcache
    /// (`FirmwarePipeline.unplacedPatches`). They stay in `enabledPatches`: a
    /// release that does not know this list then reads the plan as before.
    public var unplacedPatches: [String]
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
        unplacedPatches: Set<String> = [],
    ) {
        presetIdentifier = plan.presetIdentifier
        patchSets = plan.patchSets.map(\.identifier)
        let notApplicable = notApplicablePatches.intersection(plan.enabled)
        enabledPatches = plan.enabled.subtracting(notApplicable).sorted()
        self.notApplicablePatches = notApplicable.sorted()
        self.unplacedPatches = unplacedPatches.intersection(enabledPatches).sorted()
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

    /// The enabled patches without the unplaced ones.
    public var placedPatches: Set<String> {
        Set(enabledPatches).subtracting(unplacedPatches)
    }

    private enum CodingKeys: String, CodingKey {
        case presetIdentifier = "Preset"
        case patchSets = "PatchSets"
        case enabledPatches = "EnabledPatches"
        case notApplicablePatches = "NotApplicablePatches"
        case unplacedPatches = "UnplacedPatches"
        case iOSBaseVersion = "IOSBaseVersion"
        case cloudOSVersion = "CloudOSVersion"
        case parameters = "Parameters"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        presetIdentifier = try container.decode(String.self, forKey: .presetIdentifier)
        patchSets = try container.decodeIfPresent([String].self, forKey: .patchSets) ?? []
        // The installer uses this list to recognise a sealed restore image.
        // Only an explicit empty array records that no patches were enabled.
        enabledPatches = try FirmwarePatchSetCatalog.currentIdentifiers(
            container.decode([String].self, forKey: .enabledPatches),
        )
        notApplicablePatches = try FirmwarePatchSetCatalog.currentIdentifiers(
            container.decodeIfPresent([String].self, forKey: .notApplicablePatches) ?? [],
        )
        unplacedPatches = try FirmwarePatchSetCatalog.currentIdentifiers(
            container.decodeIfPresent([String].self, forKey: .unplacedPatches) ?? [],
        )
        iOSBaseVersion = try container.decodeIfPresent(String.self, forKey: .iOSBaseVersion)
        cloudOSVersion = try container.decodeIfPresent(String.self, forKey: .cloudOSVersion)
        parameters = try container.decodeIfPresent([String: String].self, forKey: .parameters) ?? [:]
    }

    public static let fileName = "PatchPlan.plist"

    /// A selection or preset can be saved before the first plan. Any of
    /// these records rules out assuming a VM predates patch plans.
    private static let companionRecordFileNames = [
        "PatchSelection.plist",
        "PatchReceipt.plist",
        FirmwarePatchWorkspace.presetFileName,
    ]

    /// Environment updates always require a readable plan. Full installs and
    /// kernel updates can proceed without one only if all patch records are absent.
    public static func read(
        in bundleDirectory: VPhoneConfinedDirectory,
        requiredForEnvironmentUpdate: Bool,
    ) throws -> Self? {
        let recovery = "If a backup of this VM contains the matching plan, restore it before retrying."
        func planError(_ reason: String, underlying error: any Error) -> PatcherError {
            let message = requiredForEnvironmentUpdate
                ? "cfw update-environment requires a readable \(fileName)."
                : reason
            return .invalidFormat("\(message) \(recovery) (\(error))")
        }

        let data: Data
        do {
            data = try bundleDirectory.readData(fileName)
        } catch VPhoneConfinedDirectoryError.missing where !requiredForEnvironmentUpdate {
            if let record = try companionRecord(in: bundleDirectory) {
                throw PatcherError.invalidFormat("\(fileName) is missing, but \(record) is present. \(recovery)")
            }
            print("[*] No patch plan recorded")
            return nil
        } catch {
            throw planError("Could not read \(fileName).", underlying: error)
        }

        let plan: Self
        do {
            plan = try PropertyListDecoder().decode(Self.self, from: data)
        } catch {
            throw planError("Could not decode \(fileName).", underlying: error)
        }

        print("[*] Patch preset: \(plan.presetIdentifier)  (\(plan.enabledPatches.count) patches on)")
        return plan
    }

    private static func companionRecord(in bundleDirectory: VPhoneConfinedDirectory) throws -> String? {
        do {
            return try companionRecordFileNames.first { try bundleDirectory.exists($0) }
        } catch {
            throw PatcherError.invalidFormat(
                "Could not inspect companion patch records while \(fileName) is missing. (\(error))",
            )
        }
    }
}
