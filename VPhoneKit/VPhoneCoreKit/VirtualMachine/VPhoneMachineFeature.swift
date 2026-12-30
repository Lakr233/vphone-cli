import Foundation

// MARK: - VPhoneMachineFeature

/// Opt-in hypervisor features enabled for a single boot via `--enable-feature`.
///
/// Features are never written to `config.plist` or patch manifests: they apply
/// only to the current `vphone-hv` launch (and survive an in-process guest
/// reboot within that launch).
public enum VPhoneMachineFeature: String, CaseIterable, Sendable, Equatable, Hashable {
    /// Exposes guest physical memory read/write and kernel layout metadata over
    /// `HVC #0` (`VMAPPLEPHYRW_HOST_PHYS_*`), bypassing guest page tables, PPL,
    /// SPTM, and KTRR.
    case phyrw

    public static var supportedNamesDescription: String {
        allCases.map(\.rawValue).joined(separator: ", ")
    }

    public enum ParseError: Error, CustomStringConvertible, LocalizedError, Equatable {
        case emptyFeatureName
        case unknownFeature(String)

        public var description: String {
            switch self {
            case .emptyFeatureName:
                "`--enable-feature` requires a feature name (available: \(VPhoneMachineFeature.supportedNamesDescription))."
            case let .unknownFeature(name):
                "Unknown feature '\(name)' for `--enable-feature` (available: \(VPhoneMachineFeature.supportedNamesDescription))."
            }
        }

        public var errorDescription: String? { description }
    }

    /// Parses a single `--enable-feature` argument value (which may be a
    /// comma-separated list of feature names).
    public static func parse(_ rawValue: String) throws -> [VPhoneMachineFeature] {
        try parse([rawValue])
    }

    /// Parses one or more `--enable-feature` option values (each optionally
    /// comma-separated), preserving first-seen order without duplicates.
    public static func parse(_ rawValues: [String]) throws -> [VPhoneMachineFeature] {
        var result: [VPhoneMachineFeature] = []
        var seen: Set<VPhoneMachineFeature> = []
        for rawValue in rawValues {
            let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ParseError.emptyFeatureName
            }
            for token in trimmed.split(separator: ",", omittingEmptySubsequences: false) {
                let name = token.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else {
                    throw ParseError.emptyFeatureName
                }
                guard let feature = VPhoneMachineFeature(rawValue: name) else {
                    throw ParseError.unknownFeature(name)
                }
                if seen.insert(feature).inserted {
                    result.append(feature)
                }
            }
        }
        return result
    }
}
