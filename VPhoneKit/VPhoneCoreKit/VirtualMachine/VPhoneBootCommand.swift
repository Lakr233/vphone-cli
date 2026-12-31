import ArgumentParser
import Darwin
import Foundation

// MARK: - Manifest values the Command can take as arguments

/// Kept here, with the other ArgumentParser conformances, rather than beside
/// the type: the manifest is a data model and has no other reason to know that
/// a command line exists.
extension VPhoneVirtualMachineManifest.PlatformFusing: ExpressibleByArgument {}

// MARK: - VPhoneBootCommand

/// The options for booting a guest.
///
/// `vphone-hv` and `vphone-cli` share this declaration. `vphone-hv` links
/// `VPhoneVirtualMachineKit` and runs it directly; `vphone-cli` forwards it
/// through `bootArguments` to `vphone-hv`.
///
/// Keeping one declaration ensures `vphone-cli boot --help` and
/// `vphone-hv --help` cannot drift apart.
///
/// Note it has no `run()` that boots. `vphone-cli`'s entry point recognises
/// this command type and spawns instead, so `run()` here would only ever be a
/// trap for whoever calls it directly.
public struct VPhoneBootCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "boot",
        abstract: "Boot a virtual iPhone",
        discussion: """
        Boots a virtual iPhone from a manifest plist that describes all paths
        and hardware, using `vphone-hv` (Hypervisor.framework, with SIP fully
        enabled). It supports normal and `--dfu` boots.

        `vphone-cli` carries no entitlements itself, so it launches normally
        and starts `vphone-hv` for you.

        Example:
          vphone-cli boot --config ./config.plist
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

    @Flag(name: .customLong("ramdisk"), help: "Boot into an SSH ramdisk (without starting normal iOS)")
    public var ramdisk: Bool = false

    @Option(name: .customLong("ssh-port"), help: "Host loopback TCP port forwarded to guest SSH port 22 in --ramdisk mode (0 for automatic)")
    public var sshPort: Int?

    @Flag(name: .customLong("headless"), help: "Boot without a VM window or menu bar")
    public var headless: Bool = false

    @Option(help: "Expose the guest HTTP/WebSocket API on the host, for example 127.0.0.1:8765")
    public var apiListen: String?

    @Option(help: "Use a 921600-baud H4 serial controller instead of a USB dongle (requires hardware Bluetooth)")
    public var bluetoothSerial: String?

    @Option(
        name: .customLong("bluetooth-tcp"),
        help: "Connect to an H4-over-TCP controller on host:port (plaintext; use loopback or a trusted tunnel; requires hardware Bluetooth)",
    )
    public var bluetoothTCP: String?

    @Option(help: "Kernel GDB debug stub port on host (omit for system-assigned port; valid: 6000...65535)")
    public var kernelDebugPort: Int?

    @Option(help: "Path to signed vphoned binary for guest auto-update")
    public var vphonedBin: String = ".vphoned.signed"

    @Option(
        help: "Automatically install the given IPA/TIPA after the guest control channel connects. Unavailable with --dfu.",
        transform: URL.init(fileURLWithPath:),
    )
    public var installIPA: URL?

    @Option(
        name: .customLong("snapshot-load"),
        help: "Restore VM from a warm snapshot directory. Puts the machine's disk back to the moment of saving; anything the guest wrote since then is lost.",
    )
    public var snapshotLoad: String?

    @Option(
        name: .customLong("enable-feature"),
        help: "Enable an opt-in VM feature for this boot only (comma-separated or repeated; available: phyrw). Unavailable with --dfu.",
    )
    public var enableFeature: [String] = []

    public init() {}

    /// Construct a forwarding command without leaving any ArgumentParser
    /// property wrapper in its undecoded definition state.
    public init(
        config: URL,
        dfu: Bool = false,
        ramdisk: Bool = false,
        sshPort: Int? = nil,
        headless: Bool = false,
        apiListen: String? = nil,
        bluetoothSerial: String? = nil,
        bluetoothTCP: String? = nil,
        kernelDebugPort: Int? = nil,
        vphonedBin: String = ".vphoned.signed",
        installIPA: URL? = nil,
        snapshotLoad: String? = nil,
        enableFeature: [String] = [],
    ) {
        self.config = config
        self.dfu = dfu
        self.ramdisk = ramdisk
        self.sshPort = sshPort
        self.headless = headless
        self.apiListen = apiListen
        self.bluetoothSerial = bluetoothSerial
        self.bluetoothTCP = bluetoothTCP
        self.kernelDebugPort = kernelDebugPort
        self.vphonedBin = vphonedBin
        self.installIPA = installIPA
        self.snapshotLoad = snapshotLoad
        self.enableFeature = enableFeature
    }

    public func parsedEnabledFeatures() throws -> [VPhoneMachineFeature] {
        do {
            return try VPhoneMachineFeature.parse(enableFeature)
        } catch {
            throw ValidationError("\(error)")
        }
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
        if dfu, ramdisk {
            throw ValidationError("`--dfu` and `--ramdisk` cannot be used together.")
        }
        if let sshPort {
            guard ramdisk else {
                throw ValidationError("`--ssh-port` is only valid with `--ramdisk`.")
            }
            guard (0 ... 65535).contains(sshPort) else {
                throw ValidationError("`--ssh-port` must be between 0 and 65535.")
            }
        }
        if ramdisk, snapshotLoad?.isEmpty == false {
            throw ValidationError("`--snapshot-load` is unavailable with `--ramdisk`.")
        }
        if bluetoothSerial != nil, bluetoothTCP != nil {
            throw ValidationError("--bluetooth-serial and --bluetooth-tcp cannot be used together.")
        }
        if bluetoothSerial != nil, dfu || ramdisk || !manifest.usesHardwareBluetooth {
            throw ValidationError("--bluetooth-serial requires hardware Bluetooth and a normal boot.")
        }
        if bluetoothTCP != nil, dfu || ramdisk || !manifest.usesHardwareBluetooth {
            throw ValidationError("--bluetooth-tcp requires hardware Bluetooth and a normal boot.")
        }
        if let bluetoothTCP, VPhoneBluetoothTCPEndpoint.parse(bluetoothTCP) == nil {
            throw ValidationError("`--bluetooth-tcp` requires host:port with a nonzero port, for example 127.0.0.1:6402.")
        }
        let bundle = VPhoneBundle(url: config.deletingLastPathComponent(), manifest: manifest)
        // In DFU too: a restore would rewrite the disk every clone shares.
        try VPhoneMachineTemplates.requireBootable(bundleURL: bundle.url)
        try requireDiskSupport(of: bundle)
        if !dfu, !ramdisk,
           let existingVariant = VPhoneRestoreInfo.load(fromBundle: bundle)?.variant,
           existingVariant != "jb"
        {
            throw BundleStateError(
                "This VM was created as '\(existingVariant)', which this build does not support. Create a new VM and try again.",
            )
        }
        // A restored guest without CFW panics at pid 1 and shows only a black
        // screen, so say so before booting it.
        if !dfu, !ramdisk, VPhoneRestoreInfo.customFirmwareInstalled(inBundle: bundle) == false {
            throw BundleStateError(
                "CFW installation on this VM did not complete, so it cannot boot. Run `vphone-cli cfw install \(bundle.name)`, then launch it again.",
            )
        }

        if dfu || ramdisk, let packageURL = installPackageURL {
            throw ValidationError(
                "`--install-ipa` is unavailable with `\(dfu ? "--dfu" : "--ramdisk")` because this mode does not start the guest control channel: \(packageURL.path)",
            )
        }

        if dfu || ramdisk, apiListen != nil {
            throw ValidationError("`--api-listen` is unavailable with `\(dfu ? "--dfu" : "--ramdisk")`.")
        }
        let features = try parsedEnabledFeatures()
        if dfu, !features.isEmpty {
            throw ValidationError("`--enable-feature` is unavailable with `--dfu`.")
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

    /// The boots `vphone-hv` can only do with a local disk image: its DFU ROM
    /// and its warm snapshots read the image as a file.
    public func requireDiskSupport(of bundle: VPhoneBundle) throws {
        if dfu {
            try bundle.requireLocalDisk(for: "a DFU boot")
        }
        if ramdisk {
            try bundle.requireLocalDisk(for: "an SSH ramdisk boot")
        }
        if snapshotLoad?.isEmpty == false {
            try bundle.requireLocalDisk(for: "restoring a warm snapshot")
        }
    }

    // MARK: - Forwarding

    /// This command rendered back into arguments for `vphone-hv`.
    ///
    /// Several callers used to hand-build this list — the launch command, and
    /// four sites in the create orchestrator — each spelling the flags out
    /// again and each free to forget one. Rendering from the parsed value keeps
    /// the spelling in the same file as the declaration, so adding an option
    /// cannot silently fail to reach the guest.
    ///
    /// The subcommand name is deliberately omitted: `vphone-hv` *is* the boot
    /// command, so its arguments start at the first option.
    public var bootArguments: [String] {
        var args = ["--config", config.path]
        if dfu {
            args.append("--dfu")
        }
        if ramdisk {
            args.append("--ramdisk")
        }
        if let sshPort {
            args += ["--ssh-port", String(sshPort)]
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
        if let bluetoothTCP {
            args += ["--bluetooth-tcp", bluetoothTCP]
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
        if let snapshotLoad {
            args += ["--snapshot-load", snapshotLoad]
        }
        if !enableFeature.isEmpty {
            if let features = try? VPhoneMachineFeature.parse(enableFeature) {
                for feature in features {
                    args += ["--enable-feature", feature.rawValue]
                }
            } else {
                for raw in enableFeature {
                    args += ["--enable-feature", raw]
                }
            }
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

/// Direct-boot firmware staging for `vphone-hv`, the `Hypervisor.framework`
/// VM process.
///
/// `vphone-hv` boots SPTM, TXM, XNU, DeviceTree, TrustCache, and OpenSEP/SEPOS
/// directly without AVPBooter or private Virtualization.framework entitlements.
/// Those personalized boot artifacts live on the guest Disk.img's Preboot volume
/// under `<96-hex-boot-manifest-hash>/`; `cfw install` stages them into
/// `<bundle>/hv-fw/`, and launching an older restored machine stages them lazily
/// from a read-only mount of Preboot (no root required).
public enum VPhoneHypervisorBootPlanner {
    public static let firmwareDirectoryName = "hv-fw"
    public static let ramdiskFirmwareDirectoryName = ".ramdisk-fw"
    public static let bootManifestHashFileName = "boot-manifest-hash.txt"
    public static let stagedManifestFileName = ".staged-manifest"
    public static let vsockSocketFileName = "vphone-vsock.sock"
    public static let cameraSocketFileName = "vphone-camera.sock"
    public static let usbSocketFileName = "vphone-usb.sock"
    public static let usbmuxdSocketFileName = "vphone-usbmuxd.sock"
    public static let usbSocketEnvironmentVariable = "VPHONE_USB_SOCKET"
    public static let usbmuxdSocketEnvironmentVariable = "USBMUXD_SOCKET_ADDRESS"
    public static let staleKernelcacheShadowFiles = ["kc.raw", "kc.im4p"]
    public static let allAlternateShadowFiles = [
        "sptm.raw", "sptm.im4p",
        "txm.raw", "txm.im4p",
        "kc.raw", "kc.im4p",
        "dt.raw", "dt.im4p",
        "trustcache.raw", "trustcache.im4p",
        "sep-firmware.raw", "sep-firmware.im4p",
        "root_hash.raw", "root_hash.im4p",
    ]
    /// The System volume's root hash. `vphone-hv` forwards it to the kernel as
    /// iBoot does, in `/chosen/system-volume-auth-blob` and, as the root
    /// snapshot's name, `/chosen/root-snapshot-name`. A sealed volume (the
    /// Minimal preset) cannot boot without it.
    public static let rootHashFileName = "root_hash.img4"
    /// The `.staged-manifest` key recording whether staging found a root hash
    /// on Preboot. Firmware staged before it existed has no such line and is
    /// staged again, so it gains the root hash.
    static let stagedRootHashKey = "system-volume-root-hash"

    /// Removes the sockets a VM process bound in the machine's folder. A
    /// process that was killed leaves them, and those of root refuse the user
    /// who launches the machine next. Call it once the process is gone.
    public static func removeSockets(in bundleURL: URL) {
        for name in [
            "vphone.sock",
            vsockSocketFileName,
            cameraSocketFileName,
            usbSocketFileName,
            usbmuxdSocketFileName,
        ] {
            _ = unlink(bundleURL.appendingPathComponent(name).path)
        }
    }

    public enum Error: Swift.Error, CustomStringConvertible, LocalizedError {
        case missingBootManifestHash(URL)
        case missingStagedFirmware(URL, missing: [String])
        case prebootStagingFailed(String)

        public var description: String {
            switch self {
            case let .missingBootManifestHash(dir):
                "Missing or invalid \(bootManifestHashFileName) in \(dir.path). Run `vphone-cli cfw install` or verify the VM's Preboot volume."
            case let .missingStagedFirmware(dir, missing):
                "Missing staged hypervisor firmware in \(dir.path): \(missing.joined(separator: ", "))."
            case let .prebootStagingFailed(reason):
                "Could not stage hypervisor firmware from Preboot: \(reason)"
            }
        }

        public var errorDescription: String? { description }
    }

    public static func firmwareDirectory(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent(firmwareDirectoryName, isDirectory: true)
    }

    public static func ramdiskFirmwareDirectory(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent(ramdiskFirmwareDirectoryName, isDirectory: true)
    }

    /// Canonical staged direct-boot firmware directory for `bundleURL` (`<bundle>/hv-fw/`).
    /// Shared by `vphone-cli` and `VPhoneVirtualMachineKit`.
    public static func stagedFirmwareDirectory(for bundleURL: URL) -> URL {
        firmwareDirectory(in: bundleURL)
    }

    /// The directory `bundle` boots from: `<bundle>/hv-fw/`, or
    /// `MachineState/hv-fw/` with a remote disk, whose Preboot volume this Mac
    /// cannot read.
    public static func stagedFirmwareDirectory(for bundle: VPhoneBundle) -> URL {
        firmwareDirectory(in: bundle.manifest.hasRemoteDisk ? VPhoneMachineState.directory(in: bundle.url) : bundle.url)
    }

    public static func vsockSocketURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent(vsockSocketFileName)
    }

    public static func cameraSocketURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent(cameraSocketFileName)
    }

    /// Canonical per-VM user-space VirtualUSB socket for Full-SIP DFU/Recovery
    /// (`<vmDir>/vphone-usb.sock`, consumed via `VPHONE_USB_SOCKET`).
    public static func usbSocketURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent(usbSocketFileName)
    }

    /// Canonical per-VM user-space `usbmuxd` socket for Full-SIP `ideviceinstaller`
    /// and `iproxy` (`<vmDir>/vphone-usbmuxd.sock`, exported via `USBMUXD_SOCKET_ADDRESS`).
    public static func usbmuxdSocketURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent(usbmuxdSocketFileName)
    }

    /// Returns `<vmDir>/vphone-usb.sock` when a Full-SIP VirtualUSB controller is
    /// actively accepting connections at that path, or `nil` when absent or stale.
    public static func liveUSBSocketURL(in bundleURL: URL) -> URL? {
        let url = usbSocketURL(in: bundleURL)
        guard case let .success(fd) = VPhoneUnixSocket.connect(to: url.path) else {
            return nil
        }
        close(fd)
        return url
    }

    /// Returns `<vmDir>/vphone-usbmuxd.sock` when a Full-SIP `usbmuxd` bridge is
    /// actively accepting connections at that path, or `nil` when absent or stale.
    public static func liveUSBMuxdSocketURL(in bundleURL: URL) -> URL? {
        let url = usbmuxdSocketURL(in: bundleURL)
        guard case let .success(fd) = VPhoneUnixSocket.connect(to: url.path) else {
            return nil
        }
        close(fd)
        return url
    }

    /// `libusbmuxd` socket address (`UNIX:<path>`) for host libimobiledevice
    /// tools targeting this Full-SIP VM. `libusbmuxd`'s `connect_usbmuxd_socket`
    /// requires the `UNIX:` prefix to open a Unix domain socket rather than
    /// parsing a TCP `host:port` endpoint.
    public static func usbmuxdSocketAddress(in bundleURL: URL) -> String {
        "UNIX:\(usbmuxdSocketURL(in: bundleURL).path)"
    }

    /// Environment variable assignment (`USBMUXD_SOCKET_ADDRESS=UNIX:<path>`)
    /// for host libimobiledevice tools targeting this Full-SIP VM.
    public static func usbmuxdEnvironmentAssignment(in bundleURL: URL) -> String {
        "\(usbmuxdSocketEnvironmentVariable)=\(usbmuxdSocketAddress(in: bundleURL))"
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
        guard let hash = readStagedManifestValue("boot-manifest-hash", in: bundleURL) else { return nil }
        return isBootManifestHash(hash) ? hash : nil
    }

    /// The value of the first `key=value` line for `key` in
    /// `<bundle>/hv-fw/.staged-manifest`, or `nil` when there is none.
    static func readStagedManifestValue(_ key: String, in bundleURL: URL) -> String? {
        let url = firmwareDirectory(in: bundleURL).appendingPathComponent(stagedManifestFileName)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for line in raw.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let value = trimmed.split(separator: "=", maxSplits: 1).dropFirst().first,
               trimmed.hasPrefix("\(key)=")
            {
                return String(value).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// Whether `<bundle>/hv-fw/` has all required direct-boot components, a
    /// valid 96-hex `boot-manifest-hash.txt`, no `.staged-manifest` mismatch,
    /// the System volume root hash when staging found one, and no stale
    /// `.raw`/`.im4p` shadow files overriding staged `.img4` payloads.
    public static func hasStagedFirmware(in bundleURL: URL) -> Bool {
        guard let bmh = readBootManifestHash(in: bundleURL) else { return false }
        let fwDir = firmwareDirectory(in: bundleURL)
        guard missingRequiredFirmware(in: fwDir).isEmpty else { return false }
        let fm = FileManager.default
        let manifestPath = fwDir.appendingPathComponent(stagedManifestFileName).path
        if fm.fileExists(atPath: manifestPath) {
            guard readStagedManifestHash(in: bundleURL) == bmh else { return false }
            // Staged before the root hash was, or the root hash it found is gone.
            switch readStagedManifestValue(stagedRootHashKey, in: bundleURL) {
            case "none": break
            case rootHashFileName:
                guard fm.isReadableFile(atPath: fwDir.appendingPathComponent(rootHashFileName).path) else { return false }
            default: return false
            }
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

    /// Resolves `OpenAVB.bin` for `vphone-hv`: prefers the machine's own copy
    /// when it is OpenAVB, falling back to the bundle's shipped `OpenAVB.bin`.
    /// A machine that still names Apple's AVPBooter boots OpenAVB too.
    public static func resolveOpenAVB(for bundle: VPhoneBundle, resources: VPhoneResources = .resolve()) -> URL? {
        if let name = bundle.manifest.romImages?.avpBooter,
           let candidate = try? bundle.manifest.resolve(path: name, in: bundle.url),
           VPhoneBootROM.kind(at: candidate) == .openAVB
        {
            return candidate
        }
        let fallback = VPhoneBootROM.openAVBSource(resources: resources)
        return FileManager.default.isReadableFile(atPath: fallback.path) ? fallback : nil
    }

    /// Resolves `OpenSEP.bin` for `vphone-hv`: prefers the machine's own copy
    /// when it is OpenSEP, falling back to the bundle's shipped `OpenSEP.bin`.
    public static func resolveOpenSEP(for bundle: VPhoneBundle, resources: VPhoneResources = .resolve()) -> URL? {
        if let name = bundle.manifest.romImages?.avpSEPBooter,
           let candidate = try? bundle.manifest.resolve(path: name, in: bundle.url),
           VPhoneSEPROM.kind(at: candidate) == .openSEP
        {
            return candidate
        }
        let fallback = VPhoneSEPROM.openSEPSource(resources: resources)
        return FileManager.default.isReadableFile(atPath: fallback.path) ? fallback : nil
    }

    // MARK: - Boot Arguments

    /// Kernel arguments a guest needs because its userland is not the release
    /// its cloudOS kernel belongs to. Empty when it needs none.
    ///
    /// A restore boots through iBEC and LLB, which carry them in their patched
    /// boot-args string; a direct boot runs neither and adds them to its own line.
    ///
    /// - iOS 16 to 18: `if_attach_nx=0x3` keeps Network.framework on BSD sockets.
    ///   It cannot use the newer kernel's Skywalk channels: every program that
    ///   opens a connection would crash in `os_channel_create_extended`.
    /// - visionOS 26.4 on cloudOS 26.4, the tested pair: `ool_port_array_enforced=0`
    ///   is the default of the XR kernel. Its communications services send
    ///   descriptors the cloudOS default rejects.
    public static func compatibilityBootArguments(for guest: VPhoneGuestDevice, iOS: String?, cloudOS: String?) -> String {
        /// `26.4.0` and `26.4` are one release.
        func release(_ version: String?) -> [Int] {
            var numbers = (version ?? "").split(separator: ".").map { Int($0) ?? -1 }
            while numbers.last == 0 { numbers.removeLast() }
            return numbers
        }
        if let major = release(iOS).first, (16 ... 18).contains(major) {
            return "if_attach_nx=0x3"
        }
        if guest.family == .vision, release(iOS) == [26, 4], release(cloudOS) == [26, 4] {
            return "ool_port_array_enforced=0"
        }
        return ""
    }

    /// What a direct boot of `bundle` adds to the kernel's default line, by the
    /// versions the machine was restored with. Nil leaves that line as it is:
    /// for a guest that needs nothing, for DFU, where iBoot builds the line, and
    /// when no version is recorded.
    public static func bootArguments(for bundle: VPhoneBundle, isDFU: Bool, isRamdisk: Bool = false) -> String? {
        guard !isDFU else { return nil }
        var parts: [String] = []
        if isRamdisk {
            parts.append("rd=md0 debug=0x14e serial=3")
        }
        if let restored = VPhoneRestoreInfo.load(fromBundle: bundle) {
            let compat = compatibilityBootArguments(
                for: bundle.manifest.guestDevice, iOS: restored.ios.version, cloudOS: restored.cloudOS.version,
            )
            if !compat.isEmpty {
                parts.append(compat)
            }
        } else if !isRamdisk {
            print("[vphone] No restored version is recorded for this machine; its kernel starts with the default boot arguments")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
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
        ComponentSpec(
            outputName: rootHashFileName,
            fourcc: "isys",
            required: false,
            candidatePaths: [
                "usr/standalone/firmware/root_hash.img4",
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
        var stagedRootHash = false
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
            if spec.outputName == rootHashFileName { stagedRootHash = true }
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
        let rootHashRecord = stagedRootHash ? rootHashFileName : "none"
        try Data("boot-manifest-hash=\(bootHash)\n\(stagedRootHashKey)=\(rootHashRecord)\n".utf8).write(
            to: destinationDir.appendingPathComponent(stagedManifestFileName),
            options: .atomic,
        )
        return bootHash
    }

    /// Lazily stages `<bundle>/hv-fw/` from the VM's `Disk.img` Preboot volume
    /// when not already staged. Uses a read-only `diskutil` attach/mount and
    /// needs no root privileges.
    ///
    /// With a remote disk nothing is staged: this checks what `MachineState`
    /// was given (``VPhoneMachineState``) and never writes to it.
    public static func stageFirmwareIfNeeded(for bundle: VPhoneBundle) throws {
        if bundle.manifest.hasRemoteDisk {
            try VPhoneMachineState.requireBootable(in: bundle.url)
            if let identity = try VPhoneMachineIdentity.load(in: bundle.url) {
                try VPhoneMachineIdentity.requireAgreement(identity, with: bundle)
            }
            return
        }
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
        VPhoneWorkFolderGuard.shared.made(work)
        defer {
            _ = rmdir(mountPoint.path)
            _ = rmdir(work.path)
            // Whatever could not be cleaned up: a machine can start next, and the
            // guard would wait beside it and then eject its disk.
            VPhoneWorkFolderGuard.shared.forget(work, disk)
        }
        guard mkdir(mountPoint.path, 0o700) == 0 else {
            throw Error.prebootStagingFailed("cannot create mount point: \(String(cString: strerror(errno)))")
        }

        let attach = try VPhoneWorkFolderGuard.shared.attaching(disk) {
            try VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/usr/sbin/diskutil"),
                ["image", "attach", "-readOnly", "-noMount", disk.path],
            )
        }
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

        let prebootDevice = try VPhoneGuestDiskLayout.prebootVolume(ofContainer: container, physicalStore: store) {
            let listResult = try VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/usr/sbin/diskutil"),
                ["apfs", "list", "-plist", container],
            )
            guard listResult.succeeded else {
                throw Error.prebootStagingFailed("diskutil apfs list failed for \(container)")
            }
            return Data(listResult.stdout.utf8)
        }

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
