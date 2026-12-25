import Foundation
import VPhoneCoreKit
import VPhonePatchKit

/// Lowers the X1 plug-ins in one folder that no patch of their own names.
///
/// Which plug-ins a release ships outside the shared cache changes with every
/// release, so the folder's files decide by their CPU subtype and code. Each
/// image goes through `CustomFirmwareArm64eX1Installation`, which lowers it
/// completely or leaves it as it was. The backup beside a lowered image is the
/// record of the change: a later run finds the images to restore by it.
public enum CustomFirmwareArm64eX1PlugIns {
    public struct Result: Sendable {
        /// Lowered images, by path.
        public var applied: [String] = []
        /// Images left with X1 code, and why, by path.
        public var missed: [String: String] = [:]
        /// Why the folder needs nothing, when it has no image to lower.
        public var notNeeded: String?

        /// One line that names every image left with X1 code.
        public var missReason: String? {
            guard !missed.isEmpty else { return nil }
            return "left as they were: " + missed.sorted { $0.key < $1.key }
                .map { "\(($0.key as NSString).lastPathComponent) (\($0.value))" }.joined(separator: ", ")
                .split(whereSeparator: \.isNewline).joined(separator: " ")
        }
    }

    /// `declared` are the images with a patch of their own, whether it is on or
    /// off. They are not touched here.
    public static func update(
        system: VPhoneConfinedDirectory,
        identifier: String,
        folder: String,
        declared: Set<String>,
        enabled: Bool,
        sealBundle: (String) throws -> Void,
        log: (String) -> Void = { print($0) },
    ) throws -> Result {
        var result = Result()
        guard try system.exists(folder) else {
            if enabled { result.notNeeded = "this firmware has no \(folder)" }
            return result
        }
        let found = CustomFirmwareArm64eX1Audit.discover(in: try system.directory(folder), prefix: folder + "/")
        let failures = found.failures.filter { !declared.contains($0.path) }
        if enabled {
            for failure in failures { result.missed[failure.path] = failure.error }
        } else if let failure = failures.first {
            throw PatcherError.invalidFormat("cannot look for earlier changes: \(failure.path): \(failure.error)")
        }

        let paths = enabled ? found.images : found.backups.map { String($0.dropLast(4)) }
        for path in paths.sorted() where !declared.contains(path) {
            do {
                guard let bundle = try bundle(of: path, folder: folder, in: system) else {
                    if enabled { try requireNoX1Code(in: system.readData(path), identifier: identifier) }
                    continue
                }
                let outcome = try CustomFirmwareArm64eX1Installation.update(
                    system: system, identifier: identifier, path: path, bundle: bundle,
                    enabled: enabled, priorApplied: false, summaryOnly: true, sealBundle: sealBundle, log: log,
                )
                if outcome == .applied { result.applied.append(path) }
            } catch let error as CustomFirmwareArm64eX1Installation.RollbackFailure {
                throw error
            } catch {
                result.missed[path] = String(describing: error)
            }
        }
        if enabled, result.applied.isEmpty, result.missed.isEmpty {
            result.notNeeded = "no other plug-in in \(folder) has X1 instructions"
        }
        return result
    }

    /// The bundle to seal again, for `folder/<bundle>/<its executable>`. Nil for
    /// an image in another place, which an install cannot seal.
    private static func bundle(of path: String, folder: String, in system: VPhoneConfinedDirectory) throws -> String? {
        let bundle = (path as NSString).deletingLastPathComponent
        let info = bundle + "/Info.plist"
        guard (bundle as NSString).deletingLastPathComponent == folder,
              try system.isRegularFile(info),
              let plist = try PropertyListSerialization.propertyList(from: system.readData(info), format: nil) as? [String: Any],
              plist["CFBundleExecutable"] as? String == (path as NSString).lastPathComponent
        else { return nil }
        return bundle
    }

    private static func requireNoX1Code(in image: Data, identifier: String) throws {
        var copy = image
        guard try CustomFirmwareArm64eX1.lowerCompletelyAndReattest(&copy, identifier: identifier).result.records.isEmpty else {
            throw PatcherError.invalidFormat("X1 code outside a plug-in's own executable")
        }
    }
}
