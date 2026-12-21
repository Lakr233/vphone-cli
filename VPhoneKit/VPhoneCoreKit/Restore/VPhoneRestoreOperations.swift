import Darwin
import Foundation

public enum VPhoneRestoreError: Error, Equatable {
    case ecidUnresolved
    case ambiguousRecoveryProbe([String])
    case noSHSH
    case aeaDecryptFailed(String)
    case aeaStillEncrypted(String)
}

/// Without this, ArgumentParser prints the case name — a restore run with no
/// cached blob said `Error: noSHSH`, beside sibling failures from
/// `VPhoneRestoreBackendError` that have read as sentences all along.
///
/// `noRestoreDir` used to sit in the enum above and is gone: its one thrower
/// was `--offline`'s local restore-tree glob, and that now goes through
/// `VPhoneRestoreLayout.findRestoreDirectory`, whose own
/// `noRestoreDirectory(_:)` names the bundle it looked in.
extension VPhoneRestoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .ecidUnresolved:
            "ECID not found. Pass --ecid, or restore a VM whose udid-prediction.txt includes one."
        case let .ambiguousRecoveryProbe(names):
            "Multiple running VMs expose a USB recovery socket (\(names.joined(separator: ", "))). Pass a VM name or --ecid."
        case .noSHSH:
            "No saved SHSH blob found for this VM. Run `restore --get-shsh` first, or run without --offline."
        case let .aeaDecryptFailed(name):
            "Unable to decrypt \(name). Download the firmware again and retry the restore."
        case let .aeaStillEncrypted(name):
            "\(name) is still encrypted after decryption. Download the firmware again and retry the restore."
        }
    }
}

public enum VPhoneRestoreOperations {
    // MARK: - ECID

    /// ECID from `--ecid`, else the `ECID=` line of the bundle's udid-prediction.txt.
    public static func resolveECID(explicit: String?, bundle: VPhoneBundle) -> String? {
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        return predictedValue(forKey: "ECID=", bundle: bundle)
    }

    // MARK: - UDID

    /// UDID from the `UDID=` line of the bundle's udid-prediction.txt, or nil.
    public static func resolveUDID(bundle: VPhoneBundle) -> String? {
        predictedValue(forKey: "UDID=", bundle: bundle)
    }

    /// First `<key>value` line of the bundle's udid-prediction.txt, or nil.
    private static func predictedValue(forKey key: String, bundle: VPhoneBundle) -> String? {
        let pred = bundle.url.appendingPathComponent("udid-prediction.txt")
        guard let text = try? String(contentsOf: pred, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix(key) {
            let value = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    // MARK: - Recovery probe target

    public struct RecoveryProbeTarget: Equatable, Sendable {
        public let vmDir: URL?
        public let ecidText: String?

        public init(vmDir: URL?, ecidText: String?) {
            self.vmDir = vmDir
            self.ecidText = ecidText
        }
    }

    /// Resolve which VM bundle and ECID `vphone-cli recovery-probe` should probe.
    ///
    /// - Explicit `name`: always binds to that VM's bundle directory and defaults
    ///   `ecidText` from its `udid-prediction.txt` when `--ecid` is omitted.
    /// - Omitted `name` with `VPHONE_USB_SOCKET` already set in the environment
    ///   (e.g. Launchpad calling `recovery-probe --ecid … --timeout 2`): preserves
    ///   the environment socket untouched without scanning the library.
    /// - Omitted `name` without `VPHONE_USB_SOCKET`: resolves a matching VM from
    ///   `library` by `--ecid` (preferring one with a live `vphone-usb.sock`) or
    ///   by selecting the unique VM with a live `vphone-usb.sock`.
    public static func resolveRecoveryProbeTarget(
        name: String?,
        explicitECID: String?,
        in library: VPhoneLibrary,
        environmentUSBSocket: String? = ProcessInfo.processInfo.environment[VPhoneHypervisorBootPlanner.usbSocketEnvironmentVariable],
        hasLiveUSBSocket: (URL) -> Bool = { VPhoneHypervisorBootPlanner.liveUSBSocketURL(in: $0) != nil },
    ) throws -> RecoveryProbeTarget {
        if let name, !name.isEmpty {
            let bundle = try library.bundle(named: name)
            return RecoveryProbeTarget(
                vmDir: bundle.url,
                ecidText: resolveECID(explicit: explicitECID, bundle: bundle),
            )
        }

        if let environmentUSBSocket, !environmentUSBSocket.isEmpty {
            return RecoveryProbeTarget(vmDir: nil, ecidText: explicitECID)
        }

        let bundles = (try? library.bundles()) ?? []
        if let explicitECID, !explicitECID.isEmpty {
            let trimmedECID = explicitECID.trimmingCharacters(in: .whitespacesAndNewlines)
            if let requested = VPhoneBootPatterns.normalizeECID(trimmedECID) {
                let matching = bundles.filter { bundle in
                    resolveECID(explicit: nil, bundle: bundle)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .flatMap(VPhoneBootPatterns.normalizeECID) == requested
                }
                let liveMatches = matching.filter { hasLiveUSBSocket($0.url) }
                if liveMatches.count == 1 {
                    return RecoveryProbeTarget(vmDir: liveMatches[0].url, ecidText: explicitECID)
                }
                if liveMatches.count > 1 {
                    throw VPhoneRestoreError.ambiguousRecoveryProbe(liveMatches.map(\.name).sorted())
                }
                if matching.count == 1 {
                    return RecoveryProbeTarget(vmDir: matching[0].url, ecidText: explicitECID)
                }
            }
            return RecoveryProbeTarget(vmDir: nil, ecidText: explicitECID)
        }

        let live = bundles.filter { hasLiveUSBSocket($0.url) }
        if live.count == 1 {
            return RecoveryProbeTarget(
                vmDir: live[0].url,
                ecidText: resolveECID(explicit: nil, bundle: live[0]),
            )
        }
        if live.count > 1 {
            throw VPhoneRestoreError.ambiguousRecoveryProbe(live.map(\.name).sorted())
        }
        if bundles.count == 1 {
            return RecoveryProbeTarget(
                vmDir: bundles[0].url,
                ecidText: resolveECID(explicit: nil, bundle: bundles[0]),
            )
        }
        return RecoveryProbeTarget(vmDir: nil, ecidText: nil)
    }

    // MARK: - AEA

    /// True if the file begins with the AEA1 magic (`41 45 41 31`).
    public static func isAEAEncrypted(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = handle.readData(ofLength: 4)
        return head == Data([0x41, 0x45, 0x41, 0x31])
    }

    /// Decrypt every AEA1-encrypted `*.dmg.aea` with macOS's aea tool, keeping
    /// the `.aea` filename expected by the offline restore manifest.
    public static func decryptAEAImages(inRestoreDir dir: URL) throws {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for aea in entries where aea.lastPathComponent.hasSuffix(".dmg.aea") {
            guard try isAEAEncrypted(aea) else { continue }
            let decrypted = dir.appendingPathComponent(".\(aea.lastPathComponent).decrypted-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: decrypted) }
            let key = try vphoneRunBlocking { try await VPhoneAEA.symmetricKey(of: aea) }
            let code = try VPhoneProcessRunner.runStreaming(
                URL(fileURLWithPath: "/usr/bin/aea"),
                ["decrypt", "-i", aea.path, "-o", decrypted.path, "-key-value", key],
            )
            guard code == 0 else { throw VPhoneRestoreError.aeaDecryptFailed(aea.lastPathComponent) }
            guard fm.fileExists(atPath: decrypted.path) else {
                throw VPhoneRestoreError.aeaDecryptFailed(aea.lastPathComponent)
            }
            guard try !isAEAEncrypted(decrypted) else {
                throw VPhoneRestoreError.aeaStillEncrypted(aea.lastPathComponent)
            }
            guard rename(decrypted.path, aea.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }
}
