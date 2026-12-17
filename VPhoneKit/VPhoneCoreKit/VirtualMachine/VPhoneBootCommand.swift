import ArgumentParser
import Darwin
import Foundation

// MARK: - Manifest values the Command can take as arguments

/// Kept here, with the other ArgumentParser conformances, rather than beside
/// the type: the manifest is a data model and has no other reason to know that
/// a command line exists.
extension VPhoneVirtualMachineManifest.PlatformFusing: ExpressibleByArgument {}
extension VPhoneBackend: ExpressibleByArgument {}

// MARK: - VPhoneBootCommand

/// The options for booting a guest.
///
/// Both binaries parse this same declaration. `vphone-vm` runs it: it builds
/// the machine and becomes the NSApplication. `vphone-cli` only *forwards* it,
/// re-rendering itself through `bootArguments` and spawning `vphone-vm`.
///
/// Keeping one declaration is what makes the two agree about `--dfu`, and
/// means `vphone-cli boot --help` and
/// `vphone-vm --help` cannot drift apart.
///
/// Note it has no `run()` that boots. `vphone-cli`'s entry point recognises
/// this command type and spawns instead, so `run()` here would only ever be a
/// trap for whoever calls it directly.
public struct VPhoneBootCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "boot",
        abstract: "Boot a virtual iPhone",
        discussion: """
        Creates a Virtualization.framework VM with platform version 3 (vphone)
        and boots it from a manifest plist that describes all paths and hardware.

        The VM itself runs in the companion `vphone-vm` binary, which is the only
        one signed with the private virtualization entitlements. `vphone-cli`
        carries none, so it launches normally and starts `vphone-vm` for you.

        Requires:
          - macOS 15+ (Sequoia or later)
          - SIP/AMFI disabled

        Example:
          vphone-cli --config ./config.plist
        """,
    )

    @Option(
        name: .shortAndLong,
        help: "Path to VM manifest plist (config.plist). Required.",
        transform: URL.init(fileURLWithPath:),
    )
    public var config: URL

    @Flag(name: .shortAndLong, help: "Boot into DFU mode")
    public var dfu: Bool = false

    @Flag(name: .customLong("headless"), help: "Boot without a VM window or menu bar")
    public var headless: Bool = false

    @Option(help: "Expose the guest HTTP/WebSocket API on the host, for example 127.0.0.1:8765")
    public var apiListen: String?

    @Option(help: "Use a 921600-baud H4 serial controller instead of a USB dongle (requires hardware Bluetooth)")
    public var bluetoothSerial: String?

    @Option(help: "Kernel GDB debug stub port on host (omit for system-assigned port; valid: 6000...65535)")
    public var kernelDebugPort: Int?

    @Option(help: "Path to signed vphoned binary for guest auto-update")
    public var vphonedBin: String = ".vphoned.signed"

    @Option(
        help: "Automatically install the given IPA/TIPA after the guest control channel connects. Unavailable with --dfu.",
        transform: URL.init(fileURLWithPath:),
    )
    public var installIPA: URL?

    @Option(help: "Virtualization backend override: hypervisor (default, Full-SIP) | pv3 (Virtualization.framework PV=3)")
    public var backend: VPhoneBackend?

    public init() {}

    /// Construct a forwarding command without leaving any ArgumentParser
    /// property wrapper in its undecoded definition state.
    public init(
        config: URL,
        dfu: Bool = false,
        headless: Bool = false,
        apiListen: String? = nil,
        bluetoothSerial: String? = nil,
        kernelDebugPort: Int? = nil,
        vphonedBin: String = ".vphoned.signed",
        installIPA: URL? = nil,
        backend: VPhoneBackend? = nil,
    ) {
        self.config = config
        self.dfu = dfu
        self.headless = headless
        self.apiListen = apiListen
        self.bluetoothSerial = bluetoothSerial
        self.kernelDebugPort = kernelDebugPort
        self.vphonedBin = vphonedBin
        self.installIPA = installIPA
        self.backend = backend
    }

    /// DFU mode is always headless.
    public var noGraphics: Bool {
        dfu || headless
    }

    public var installPackageURL: URL? {
        installIPA?.standardizedFileURL
    }

    public mutating func validate() throws {
        let manifest = try VPhoneVirtualMachineManifest.load(from: config)
        if bluetoothSerial != nil, dfu || !manifest.usesHardwareBluetooth {
            throw ValidationError("--bluetooth-serial requires hardware Bluetooth and a normal boot.")
        }
        let bundle = VPhoneBundle(url: config.deletingLastPathComponent(), manifest: manifest)
        // In DFU too: a restore would rewrite the disk every clone shares.
        try VPhoneMachineTemplates.requireBootable(bundleURL: bundle.url)
        if !dfu,
           let existingVariant = VPhoneRestoreInfo.load(fromBundle: bundle)?.variant,
           existingVariant != "jb"
        {
            throw BundleStateError(
                "This VM was created as '\(existingVariant)', which this build does not support. Create a new VM and try again.",
            )
        }
        // A restored guest without CFW panics at pid 1 and shows only a black
        // screen, so say so before booting it.
        if !dfu, VPhoneRestoreInfo.customFirmwareInstalled(inBundle: bundle) == false {
            throw BundleStateError(
                "CFW installation on this VM did not complete, so it cannot boot. Run `sudo vphone-cli cfw install \(bundle.name)`, then launch it again.",
            )
        }

        if dfu, let packageURL = installPackageURL {
            throw ValidationError(
                "`--install-ipa` is unavailable with `--dfu` because DFU mode does not start the guest control channel: \(packageURL.path)",
            )
        }

        if dfu, apiListen != nil {
            throw ValidationError("`--api-listen` is unavailable with `--dfu`.")
        }
        if backend == .hypervisor {
            do {
                try VPhoneHypervisorBootPlanner.validateUnsupportedOptions(boot: self)
            } catch {
                throw ValidationError("\(error)")
            }
        }
        if let apiListen {
            let address = URLComponents(string: "tcp://\(apiListen)")
            guard let address, let host = address.host, !host.isEmpty,
                  let port = address.port, (0 ... 65535).contains(port),
                  address.path.isEmpty, address.query == nil, address.fragment == nil
            else {
                throw ValidationError("`--api-listen` requires host:port, for example 127.0.0.1:8765.")
            }
        }

        guard let packageURL = installPackageURL else { return }

        guard FileManager.default.fileExists(atPath: packageURL.path) else {
            throw ValidationError("`--install-ipa` file does not exist: \(packageURL.path)")
        }

        guard VPhoneInstallPackage.isSupportedFile(packageURL) else {
            throw ValidationError(
                "`--install-ipa` only supports .ipa or .tipa packages: \(packageURL.lastPathComponent)",
            )
        }
    }

    // MARK: - Forwarding

    /// This command rendered back into arguments for `vphone-vm`.
    ///
    /// Several callers used to hand-build this list — the launch command, and
    /// four sites in the create orchestrator — each spelling the flags out
    /// again and each free to forget one. Rendering from the parsed value keeps
    /// the spelling in the same file as the declaration, so adding an option
    /// cannot silently fail to reach the guest.
    ///
    /// The subcommand name is deliberately omitted: `vphone-vm` *is* the boot
    /// command, so its arguments start at the first option.
    public var bootArguments: [String] {
        var args = ["--config", config.path]
        if dfu {
            args.append("--dfu")
        }
        if headless {
            args.append("--headless")
        }
        if let apiListen {
            args += ["--api-listen", apiListen]
        }
        if let bluetoothSerial {
            args += ["--bluetooth-serial", bluetoothSerial]
        }
        if vphonedBin != ".vphoned.signed" {
            args += ["--vphoned-bin", vphonedBin]
        }
        if let port = kernelDebugPort {
            args += ["--kernel-debug-port", String(port)]
        }
        if let ipa = installIPA {
            args += ["--install-ipa", ipa.path]
        }
        return args
    }

    /// The VM folder, not the command line, is what is wrong, so these print
    /// without the usage text a `ValidationError` brings.
    struct BundleStateError: Error, CustomStringConvertible {
        let description: String

        init(_ description: String) {
            self.description = description
        }
    }
}

// MARK: - VPhoneHypervisorBootPlanner

/// Direct-boot staging and argument synthesis for `vphone-hv`, the Full-SIP
/// `Hypervisor.framework` backend.
///
/// `vphone-hv` boots SPTM, TXM, XNU, DeviceTree, TrustCache, and OpenSEP/SEPOS
/// directly without AVPBooter or private Virtualization.framework entitlements.
/// Those personalized boot artifacts live on the guest Disk.img's Preboot volume
/// under `<96-hex-boot-manifest-hash>/`; `cfw install` stages them into
/// `<bundle>/hv-fw/`, and launching an older restored machine stages them lazily
/// from a read-only mount of Preboot (no root required).
public enum VPhoneHypervisorBootPlanner {
    public static let firmwareDirectoryName = "hv-fw"
    public static let bootManifestHashFileName = "boot-manifest-hash.txt"
    public static let stagedManifestFileName = ".staged-manifest"
    public static let vsockSocketFileName = "vphone-vsock.sock"
    public static let staleKernelcacheShadowFiles = ["kc.raw", "kc.im4p"]
    public static let allAlternateShadowFiles = [
        "sptm.raw", "sptm.im4p",
        "txm.raw", "txm.im4p",
        "kc.raw", "kc.im4p",
        "dt.raw", "dt.im4p",
        "trustcache.raw", "trustcache.im4p",
        "sep-firmware.raw", "sep-firmware.im4p",
    ]

    public enum Error: Swift.Error, CustomStringConvertible, LocalizedError {
        case missingBootManifestHash(URL)
        case missingStagedFirmware(URL, missing: [String])
        case prebootStagingFailed(String)
        case unsupportedOption(String)

        public var description: String {
            switch self {
            case let .missingBootManifestHash(dir):
                "Missing or invalid \(bootManifestHashFileName) in \(dir.path). Run `vphone-cli cfw install` or verify the VM's Preboot volume."
            case let .missingStagedFirmware(dir, missing):
                "Missing staged hypervisor firmware in \(dir.path): \(missing.joined(separator: ", "))."
            case let .prebootStagingFailed(reason):
                "Could not stage hypervisor firmware from Preboot: \(reason)"
            case let .unsupportedOption(reason):
                reason
            }
        }

        public var errorDescription: String? { description }
    }

    public static func firmwareDirectory(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent(firmwareDirectoryName, isDirectory: true)
    }

    public static func vsockSocketURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent(vsockSocketFileName)
    }

    /// True if `text` is a 96-hex-character (48-byte SHA-384) boot-manifest-hash.
    public static func isBootManifestHash(_ text: String) -> Bool {
        text.count == 96 && text.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x46)
                || (byte >= 0x61 && byte <= 0x66)
        }
    }

    /// Reads and validates `<bundle>/hv-fw/boot-manifest-hash.txt`.
    public static func readBootManifestHash(in bundleURL: URL) -> String? {
        let url = firmwareDirectory(in: bundleURL).appendingPathComponent(bootManifestHashFileName)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return isBootManifestHash(trimmed) ? trimmed : nil
    }

    /// Reads the `boot-manifest-hash` recorded in `<bundle>/hv-fw/.staged-manifest`,
    /// or `nil` when no staged manifest exists.
    public static func readStagedManifestHash(in bundleURL: URL) -> String? {
        let url = firmwareDirectory(in: bundleURL).appendingPathComponent(stagedManifestFileName)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for line in raw.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let value = trimmed.split(separator: "=", maxSplits: 1).dropFirst().first,
               trimmed.hasPrefix("boot-manifest-hash=")
            {
                let hash = String(value).trimmingCharacters(in: .whitespaces)
                return isBootManifestHash(hash) ? hash : nil
            }
        }
        return nil
    }

    /// Whether `<bundle>/hv-fw/` has all required direct-boot components, a
    /// valid 96-hex `boot-manifest-hash.txt`, no `.staged-manifest` mismatch,
    /// and no stale `.raw`/`.im4p` shadow files overriding staged `.img4` payloads.
    public static func hasStagedFirmware(in bundleURL: URL) -> Bool {
        guard let bmh = readBootManifestHash(in: bundleURL) else { return false }
        let fwDir = firmwareDirectory(in: bundleURL)
        guard missingRequiredFirmware(in: fwDir).isEmpty else { return false }
        let fm = FileManager.default
        let manifestPath = fwDir.appendingPathComponent(stagedManifestFileName).path
        if fm.fileExists(atPath: manifestPath) {
            guard readStagedManifestHash(in: bundleURL) == bmh else { return false }
            // A staged directory must not retain stale `.raw`/`.im4p` files that
            // take precedence over freshly staged `.img4` payloads in `vphone-hv`.
            if allAlternateShadowFiles.contains(where: { fm.fileExists(atPath: fwDir.appendingPathComponent($0).path) }) {
                return false
            }
        } else if fm.fileExists(atPath: fwDir.appendingPathComponent("kernelcache.img4").path),
                  staleKernelcacheShadowFiles.contains(where: { fm.fileExists(atPath: fwDir.appendingPathComponent($0).path) })
        {
            return false
        }
        return true
    }

    /// Removes `<bundle>/hv-fw/` so the next hypervisor boot stages fresh
    /// direct-boot firmware from Preboot.
    public static func invalidateStagedFirmware(in bundleURL: URL) {
        let fwDir = firmwareDirectory(in: bundleURL)
        try? FileManager.default.removeItem(at: fwDir)
    }

    /// Rejects CLI boot options that `vphone-hv` does not implement so they
    /// never fail silently under `--backend hypervisor`.
    public static func validateUnsupportedOptions(boot: VPhoneBootCommand?) throws {
        guard let boot else { return }
        var unsupported: [String] = []
        if boot.dfu { unsupported.append("--dfu") }
        if boot.kernelDebugPort != nil { unsupported.append("--kernel-debug-port") }
        if boot.apiListen != nil { unsupported.append("--api-listen") }
        if boot.installIPA != nil { unsupported.append("--install-ipa") }
        if boot.bluetoothSerial != nil { unsupported.append("--bluetooth-serial") }
        guard unsupported.isEmpty else {
            let list = unsupported.joined(separator: ", ")
            let verb = unsupported.count == 1 ? "is" : "are"
            throw Error.unsupportedOption(
                "\(list) \(verb) not supported by the hypervisor backend (`vphone-hv`); pass `--backend pv3` to use `vphone-vm`.",
            )
        }
    }

    /// Manifest-persisted features that are currently implemented only in
    /// `vphone-vm` (`--backend pv3`), returned as their `vm config` flag names.
    public static func unsupportedManifestFeatures(for manifest: VPhoneVirtualMachineManifest) -> [String] {
        var features: [String] = []
        if manifest.unlocksScreenAtStartup { features.append("--unlock-at-startup") }
        if manifest.sharesHostLocation { features.append("--sync-host-location") }
        if manifest.keepsDeveloperTunnelOpen { features.append("--developer-tunnel") }
        if manifest.usesHardwareBluetooth { features.append("--hardware-bluetooth") }
        return features
    }

    private static let requiredGroups: [(label: String, candidates: [String])] = [
        ("sptm", ["sptm.raw", "sptm.im4p", "sptm.img4"]),
        ("txm", ["txm.raw", "txm.im4p", "txm.img4"]),
        ("kernelcache", ["kc.raw", "kc.im4p", "kernelcache.img4"]),
        ("devicetree", ["dt.raw", "dt.im4p", "devicetree.img4"]),
        ("trustcache", ["trustcache.raw", "trustcache.im4p", "trustcache.img4"]),
    ]

    public static func missingRequiredFirmware(in fwDir: URL) -> [String] {
        let fm = FileManager.default
        return requiredGroups.compactMap { group in
            group.candidates.contains { fm.isReadableFile(atPath: fwDir.appendingPathComponent($0).path) }
                ? nil
                : group.label
        }
    }

    /// Translates a `VPhoneBundle` (and optional `VPhoneBootCommand`) into the
    /// argument vector for `vphone-hv`.
    public static func arguments(
        for bundle: VPhoneBundle,
        boot: VPhoneBootCommand? = nil,
        resources: VPhoneResources = .resolve(),
        netFileDescriptor: Int32? = nil,
    ) throws -> [String] {
        try validateUnsupportedOptions(boot: boot)
        let fwDir = firmwareDirectory(in: bundle.url)
        guard let bmh = readBootManifestHash(in: bundle.url) else {
            throw Error.missingBootManifestHash(fwDir)
        }
        let missing = missingRequiredFirmware(in: fwDir)
        guard missing.isEmpty else {
            throw Error.missingStagedFirmware(fwDir, missing: missing)
        }

        let disk = try bundle.manifest.resolve(path: bundle.manifest.diskImage, in: bundle.url)
        let sepStorage = try bundle.manifest.resolve(path: bundle.manifest.sepStorage, in: bundle.url)
        let smp = max(1, min(Int(bundle.manifest.cpuCount), 4))
        let dramMB = max(Int(bundle.manifest.memorySize / (1024 * 1024)), 512)
        let screen = bundle.manifest.screenConfig

        var args: [String] = [
            "--config", bundle.configURL.path,
            "--fw-dir", fwDir.path,
            "--boot-manifest-hash", bmh,
            "--disk", disk.path,
            "--boot-disk",
        ]
        if FileManager.default.isReadableFile(atPath: sepStorage.path) {
            args += ["--sep-storage", sepStorage.path]
        }
        if let openSEP = resolveOpenSEP(for: bundle, resources: resources) {
            args += ["--opensep", openSEP.path]
        }
        args += [
            "--vsock-sock", vsockSocketURL(in: bundle.url).path,
            "--smp", String(smp),
            "--dram-mb", String(dramMB),
            "--width", String(screen.width),
            "--height", String(screen.height),
            "--wd", "0",
        ]
        if boot?.headless == true {
            args.append("--headless")
        }
        if bundle.manifest.networkConfig.mode != .off {
            let rawMAC = bundle.manifest.networkConfig.macAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawMAC.isEmpty {
                let mac = (try? VPhoneNetworking.normalizeMACAddress(rawMAC)) ?? rawMAC
                args += ["--mac", mac]
            }
        }
        if let netFileDescriptor, netFileDescriptor >= 0 {
            args += ["--net-fd", String(netFileDescriptor)]
        }
        return args
    }

    /// Resolves `OpenSEP.bin` for `vphone-hv`: prefers the machine's own copy
    /// when it is OpenSEP, falling back to the bundle's shipped `OpenSEP.bin`.
    private static func resolveOpenSEP(for bundle: VPhoneBundle, resources: VPhoneResources) -> URL? {
        if let name = bundle.manifest.romImages?.avpSEPBooter,
           let candidate = try? bundle.manifest.resolve(path: name, in: bundle.url),
           VPhoneSEPROM.kind(at: candidate) == .openSEP
        {
            return candidate
        }
        let fallback = VPhoneSEPROM.openSEPSource(resources: resources)
        return FileManager.default.isReadableFile(atPath: fallback.path) ? fallback : nil
    }

    // MARK: - Preboot Staging

    private struct ComponentSpec {
        let outputName: String
        let fourcc: String
        let required: Bool
        let candidatePaths: [String]
    }

    private static let prebootComponents: [ComponentSpec] = [
        ComponentSpec(
            outputName: "sptm.img4",
            fourcc: "sptm",
            required: true,
            candidatePaths: [
                "usr/standalone/firmware/FUD/Ap,SecurePageTableMonitor.img4",
                "usr/standalone/firmware/FUD/Ap,SPTM.img4",
                "usr/standalone/firmware/FUD/SPTM.img4",
                "usr/standalone/firmware/SPTM.img4",
                "usr/standalone/firmware/sptm.img4",
            ],
        ),
        ComponentSpec(
            outputName: "txm.img4",
            fourcc: "trxm",
            required: true,
            candidatePaths: [
                "usr/standalone/firmware/FUD/Ap,TrustedExecutionMonitor.img4",
                "usr/standalone/firmware/FUD/TrustedExecutionMonitor.img4",
                "usr/standalone/firmware/txm.img4",
            ],
        ),
        ComponentSpec(
            outputName: "kernelcache.img4",
            fourcc: "krnl",
            required: true,
            candidatePaths: [
                "System/Library/Caches/com.apple.kernelcaches/kernelcache",
            ],
        ),
        ComponentSpec(
            outputName: "devicetree.img4",
            fourcc: "dtre",
            required: true,
            candidatePaths: [
                "usr/standalone/firmware/devicetree.img4",
            ],
        ),
        ComponentSpec(
            outputName: "trustcache.img4",
            fourcc: "trst",
            required: true,
            candidatePaths: [
                "usr/standalone/firmware/FUD/StaticTrustCache.img4",
                "usr/standalone/firmware/StaticTrustCache.img4",
                "usr/standalone/firmware/FUD/Ap,StaticTrustCache.img4",
                "usr/standalone/firmware/trustcache.img4",
            ],
        ),
        ComponentSpec(
            outputName: "sep-firmware.img4",
            fourcc: "sepi",
            required: false,
            candidatePaths: [
                "usr/standalone/firmware/sep-firmware.img4",
                "usr/standalone/firmware/FUD/sep-firmware.img4",
                "usr/standalone/firmware/FUD/SEP.img4",
            ],
        ),
    ]

    /// Extracts the four-character IM4P payload tag from the header of a DER
    /// `IMG4` or `IM4P` blob (first few hundred bytes), or nil if absent.
    static func im4pFourCC(in data: Data) -> String? {
        let magic = Data("IM4P".utf8)
        let searchEnd = min(data.count, 512)
        guard let range = data.range(of: magic, in: 0 ..< searchEnd) else { return nil }
        let after = range.upperBound
        // DER IA5String tag (0x16), length 4 (0x04), then 4 ASCII bytes.
        guard after + 6 <= data.count, data[after] == 0x16, data[after + 1] == 0x04 else {
            return nil
        }
        return String(decoding: data[(after + 2) ..< (after + 6)], as: UTF8.self)
    }

    /// Stages direct-boot firmware from an already-mounted Preboot volume root
    /// (`VPhoneConfinedDirectory`) into `destinationDir` (e.g., `<bundle>/hv-fw`
    /// or a temporary staging folder). Returns the 96-hex boot-manifest-hash.
    @discardableResult
    public static func stageFirmware(
        fromPreboot root: VPhoneConfinedDirectory,
        into destinationDir: URL,
    ) throws -> String {
        let entries = try root.entries()
        let hashDirs = entries.filter { name in
            isBootManifestHash(name) && ((try? root.isDirectory(name)) == true)
        }
        let chosenHash = hashDirs.first { hash in
            ((try? root.isRegularFile("\(hash)/usr/standalone/firmware/devicetree.img4")) == true)
                || ((try? root.isRegularFile("\(hash)/System/Library/Caches/com.apple.kernelcaches/kernelcache")) == true)
        } ?? hashDirs.first
        guard let bootHash = chosenHash else {
            throw Error.prebootStagingFailed("no 96-hex boot-manifest-hash directory found on Preboot")
        }

        // Collect all regular files under `<hash>/usr/standalone/firmware` (and
        // its subdirectories) and `<hash>/System/Library/Caches/com.apple.kernelcaches`
        // for IM4P fourcc fallback discovery when a component uses an alternate name.
        var scannedByFourCC: [String: String]?
        func fourCCIndex() -> [String: String] {
            if let existing = scannedByFourCC { return existing }
            var index: [String: String] = [:]
            let roots = [
                "\(bootHash)/usr/standalone/firmware",
                "\(bootHash)/System/Library/Caches/com.apple.kernelcaches",
            ]
            var queue = roots
            while let relDir = queue.first {
                queue.removeFirst()
                guard let dir = try? root.directory(relDir),
                      let children = try? dir.entries()
                else { continue }
                for child in children {
                    let relPath = "\(relDir)/\(child)"
                    if (try? root.isDirectory(relPath)) == true {
                        queue.append(relPath)
                    } else if (try? root.isRegularFile(relPath)) == true,
                              let bytes = try? root.readData(relPath),
                              let fourcc = im4pFourCC(in: bytes),
                              index[fourcc] == nil
                    {
                        index[fourcc] = relPath
                    }
                }
            }
            scannedByFourCC = index
            return index
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        // Remove any stale alternate-format payloads (`.raw` / `.im4p`) that
        // `vphone-hv` prefers over `.img4`, so updated firmware is never shadowed.
        for shadow in allAlternateShadowFiles {
            try? fm.removeItem(at: destinationDir.appendingPathComponent(shadow))
        }

        var missing: [String] = []
        for spec in prebootComponents {
            let directPath = spec.candidatePaths
                .map { "\(bootHash)/\($0)" }
                .first { (try? root.isRegularFile($0)) == true }
            let resolvedPath = directPath ?? fourCCIndex()[spec.fourcc]
            guard let sourcePath = resolvedPath else {
                if spec.required {
                    missing.append(spec.outputName)
                } else {
                    try? fm.removeItem(at: destinationDir.appendingPathComponent(spec.outputName))
                }
                continue
            }
            let payload = try root.readData(sourcePath)
            try payload.write(to: destinationDir.appendingPathComponent(spec.outputName), options: .atomic)
        }

        guard missing.isEmpty else {
            throw Error.prebootStagingFailed(
                "Preboot \(bootHash) is missing required firmware: \(missing.joined(separator: ", "))",
            )
        }

        try Data((bootHash + "\n").utf8).write(
            to: destinationDir.appendingPathComponent(bootManifestHashFileName),
            options: .atomic,
        )
        try Data("boot-manifest-hash=\(bootHash)\n".utf8).write(
            to: destinationDir.appendingPathComponent(stagedManifestFileName),
            options: .atomic,
        )
        return bootHash
    }

    /// Lazily stages `<bundle>/hv-fw/` from the VM's `Disk.img` Preboot volume
    /// when not already staged. Uses a read-only `diskutil` attach/mount and
    /// needs no root privileges.
    public static func stageFirmwareIfNeeded(for bundle: VPhoneBundle) throws {
        if hasStagedFirmware(in: bundle.url) {
            return
        }
        let disk = try bundle.manifest.resolve(path: bundle.manifest.diskImage, in: bundle.url)
        guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: disk) else {
            throw Error.prebootStagingFailed("disk image not found at \(disk.path)")
        }

        var template = Array("/private/var/tmp/vphone-hvfw.XXXXXXXX".utf8CString)
        let workPath = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }
        guard let workPath else {
            throw Error.prebootStagingFailed("cannot create work directory: \(String(cString: strerror(errno)))")
        }
        let work = URL(fileURLWithPath: workPath, isDirectory: true)
        let mountPoint = work.appendingPathComponent("preboot", isDirectory: true)
        defer {
            _ = rmdir(mountPoint.path)
            _ = rmdir(work.path)
        }
        guard mkdir(mountPoint.path, 0o700) == 0 else {
            throw Error.prebootStagingFailed("cannot create mount point: \(String(cString: strerror(errno)))")
        }

        let attach = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/sbin/diskutil"),
            ["image", "attach", "-readOnly", "-noMount", disk.path],
        )
        let disks = VPhoneGuestDiskLayout.attachedDisks(fromAttachOutput: attach.stdout)
        guard attach.succeeded, let whole = disks.wholeDisk, VPhoneGuestDiskLayout.isDeviceName(whole) else {
            if let leftover = disks.wholeDisk.flatMap({ VPhoneGuestDiskLayout.isDeviceName($0) ? $0 : nil }) {
                ejectDisk(leftover)
            }
            let detail = attach.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Error.prebootStagingFailed("diskutil image attach failed: \(detail)")
        }
        defer { ejectDisk(whole) }

        guard let store = disks.store, VPhoneGuestDiskLayout.isDeviceName(store) else {
            throw Error.prebootStagingFailed("disk image on \(whole) has no APFS partition")
        }
        let infoResult = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/sbin/diskutil"),
            ["info", "-plist", store],
        )
        guard infoResult.succeeded,
              let infoPlist = try? PropertyListSerialization.propertyList(
                  from: Data(infoResult.stdout.utf8), format: nil,
              ) as? [String: Any],
              let container = infoPlist["APFSContainerReference"] as? String,
              VPhoneGuestDiskLayout.isDeviceName(container)
        else {
            throw Error.prebootStagingFailed("\(store) is not an APFS physical store")
        }

        let listResult = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/sbin/diskutil"),
            ["apfs", "list", "-plist", container],
        )
        guard listResult.succeeded else {
            throw Error.prebootStagingFailed("diskutil apfs list failed for \(container)")
        }
        let prebootDevice = try VPhoneGuestDiskLayout.prebootVolume(
            fromAPFSList: Data(listResult.stdout.utf8),
            container: container,
            physicalStore: store,
        )

        let mountResult = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/sbin/diskutil"),
            ["mount", "-readOnly", "-mountOptions", "nosuid,nodev,noowners,nobrowse", "-mountPoint", mountPoint.path, prebootDevice],
        )
        guard mountResult.succeeded else {
            let detail = mountResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Error.prebootStagingFailed("diskutil mount failed for \(prebootDevice): \(detail)")
        }
        defer {
            let unmount = try? VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/usr/sbin/diskutil"), ["unmount", mountPoint.path],
            )
            if unmount?.succeeded != true {
                _ = try? VPhoneProcessRunner.runCapturing(
                    URL(fileURLWithPath: "/usr/sbin/diskutil"), ["unmount", "force", mountPoint.path],
                )
            }
        }

        let fwDir = firmwareDirectory(in: bundle.url)
        do {
            let prebootRoot = try VPhoneConfinedDirectory.pin(absolutePath: work.path).mountedVolume("preboot")
            _ = try stageFirmware(fromPreboot: prebootRoot, into: fwDir)
        }
        try VPhoneHostFilePermissions.makeAccessible(at: fwDir)
    }

    private static func ejectDisk(_ device: String) {
        let first = try? VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/sbin/diskutil"), ["eject", device])
        if first?.succeeded != true {
            _ = try? VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/sbin/diskutil"), ["unmountDisk", "force", device])
            _ = try? VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/sbin/diskutil"), ["eject", device])
        }
    }
}
