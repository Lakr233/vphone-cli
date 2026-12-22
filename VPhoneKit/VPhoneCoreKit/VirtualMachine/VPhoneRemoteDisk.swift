import Foundation

// MARK: - Remote disk

/// A machine's disk on a Network Block Device server, which `vphone-hv`
/// attaches itself (`VPhoneHypervisor/README.md`, "Remote disk").
///
/// The manifest's `diskImage` holds the URL instead of a file name. A URL is
/// never a plain file name, so a vphone build without remote disks refuses the
/// manifest instead of booting a stale `Disk.img` beside it.
public enum VPhoneRemoteDisk {
    /// The block engine's read cache, in the machine folder. The engine locks
    /// it for as long as the disk is attached, so it also marks a running
    /// machine, as an open `Disk.img` does for a local one.
    public static let cacheFileName = "RemoteDisk.cache"
    public static let defaultCacheMegabytes = 4096
    /// Below a minute, a server that fails over or restarts would end the
    /// disk, and with it the guest.
    public static let reconnectTimeoutRange = 60 ... 600
    /// What the engine stores in the cache file.
    public static let maximumEpochBytes = 255

    /// Seconds a machine may take to stop: 20 with a disk image. A remote disk
    /// first writes back what its server has not confirmed. With two addresses
    /// that can meet a silent server, which costs the block engine's I/O
    /// timeout of 30 seconds before the reconnect timeout starts, and as much
    /// again at its end.
    public static func stopTimeout(of manifest: VPhoneVirtualMachineManifest) -> Int {
        guard let options = manifest.remoteDisk else { return 20 }
        return 20 + options.reconnectTimeoutSeconds + (manifest.diskImage.contains(",") ? 2 * 30 : 0)
    }

    public static func isURL(_ value: String) -> Bool {
        value.contains("://")
    }

    /// Accepts what the engine parses, less what a machine must not use:
    /// `nbd://host[:port]/export`, or two of them separated by a comma, the
    /// second a failover address of the same volume.
    public static func validate(url value: String) throws {
        let endpoints = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard endpoints.count <= 2 else {
            throw VPhoneRemoteDiskError.invalidURL(value, "it names more than two addresses")
        }
        for endpoint in endpoints {
            try validate(endpoint: endpoint)
        }
    }

    private static func validate(endpoint: String) throws {
        func invalid(_ reason: String) -> VPhoneRemoteDiskError {
            .invalidURL(endpoint, reason)
        }
        // The engine matches the scheme byte for byte.
        guard endpoint.hasPrefix("nbd://") else {
            throw invalid(endpoint.lowercased().hasPrefix("nbds") ? "NBD over TLS is not supported" : "it does not start with nbd://")
        }
        guard endpoint.utf8.count <= 2048, endpoint.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }),
              let components = URLComponents(string: endpoint)
        else {
            throw invalid("it is not a URL; percent-encode special characters")
        }
        guard components.user == nil, components.password == nil else {
            throw invalid("NBD has no credentials in its URL")
        }
        guard components.query == nil, components.fragment == nil else {
            throw invalid("it has a query or fragment")
        }
        guard let host = components.host, !host.isEmpty else {
            throw invalid("it has no host")
        }
        if let port = components.port, !(1 ... 65535).contains(port) {
            throw invalid("port \(port) is outside 1-65535")
        }
        guard components.path.count > 1, components.path.hasPrefix("/"), !components.path.contains("\0") else {
            throw invalid("it has no export name")
        }
    }
}

// MARK: - Manifest

extension VPhoneVirtualMachineManifest {
    /// How a remote disk is attached; present exactly when `diskImage` is a URL.
    public struct RemoteDiskOptions: Codable, Equatable, Sendable {
        /// How long the guest's I/O waits for a lost server before the disk
        /// fails for good.
        public let reconnectTimeoutSeconds: Int
        /// The caller's name for the volume and its write generation, such as
        /// `<volume>/<generation>`. It must differ between volumes, and change
        /// whenever anything but this machine may have written the volume. It
        /// alone decides whether the read cache is reused: the export's URL
        /// may change under it. Nil: the cache starts empty every time.
        public let epoch: String?
        /// Size cap of the read cache; nil is
        /// ``VPhoneRemoteDisk/defaultCacheMegabytes``.
        public let cacheMegabytes: Int?

        public init(reconnectTimeoutSeconds: Int, epoch: String? = nil, cacheMegabytes: Int? = nil) {
            self.reconnectTimeoutSeconds = reconnectTimeoutSeconds
            self.epoch = epoch
            self.cacheMegabytes = cacheMegabytes
        }

        public var effectiveCacheMegabytes: Int {
            cacheMegabytes ?? VPhoneRemoteDisk.defaultCacheMegabytes
        }

        public func validate() throws {
            guard VPhoneRemoteDisk.reconnectTimeoutRange.contains(reconnectTimeoutSeconds) else {
                throw VPhoneRemoteDiskError.invalidTimeout(reconnectTimeoutSeconds)
            }
            if let epoch {
                guard !epoch.isEmpty, !epoch.contains("\0"), epoch.utf8.count <= VPhoneRemoteDisk.maximumEpochBytes else {
                    throw VPhoneRemoteDiskError.invalidEpoch
                }
            }
            if let cacheMegabytes, !(64 ... 1 << 20).contains(cacheMegabytes) {
                throw VPhoneRemoteDiskError.invalidCacheSize(cacheMegabytes)
            }
        }
    }

    public var hasRemoteDisk: Bool {
        VPhoneRemoteDisk.isURL(diskImage)
    }
}

// MARK: - Attachment

/// What the VM process attaches as the guest's disk.
public enum VPhoneMachineDisk: Equatable, Sendable, CustomStringConvertible {
    case image(URL)
    case remote(VPhoneRemoteDiskAttachment)

    public init(of bundle: VPhoneBundle) throws {
        guard bundle.manifest.hasRemoteDisk else {
            self = try .image(bundle.manifest.resolve(path: bundle.manifest.diskImage, in: bundle.url))
            return
        }
        self = try .remote(VPhoneRemoteDiskAttachment(of: bundle))
    }

    public var isRemote: Bool {
        if case .remote = self { true } else { false }
    }

    public var description: String {
        switch self {
        case let .image(url): url.path
        case let .remote(disk): disk.url
        }
    }
}

/// The block engine options of a remote disk.
public struct VPhoneRemoteDiskAttachment: Equatable, Sendable {
    public let url: String
    /// `--disk-reconnect-timeout`
    public let reconnectTimeoutSeconds: UInt32
    /// `--disk-cache`
    public let cacheFile: URL
    /// `--disk-cache-mb`
    public let cacheMegabytes: UInt32
    /// `--disk-epoch`, or nil for a cache no later run may use.
    public let epoch: String?

    public init(of bundle: VPhoneBundle) throws {
        guard let options = bundle.manifest.remoteDisk else {
            throw VPhoneRemoteDiskError.missingOptions(machine: bundle.name)
        }
        try VPhoneRemoteDisk.validate(url: bundle.manifest.diskImage)
        try options.validate()
        url = bundle.manifest.diskImage
        reconnectTimeoutSeconds = UInt32(options.reconnectTimeoutSeconds)
        cacheFile = bundle.url.appendingPathComponent(VPhoneRemoteDisk.cacheFileName)
        cacheMegabytes = UInt32(options.effectiveCacheMegabytes)
        epoch = options.epoch
    }
}

// MARK: - Local disk only

extension VPhoneBundle {
    /// Refuses an operation that reads or writes the disk image in the
    /// machine folder. `operation` completes "… is not possible".
    public func requireLocalDisk(for operation: String) throws {
        guard !manifest.hasRemoteDisk else {
            throw VPhoneRemoteDiskError.needsLocalDisk(machine: name, operation: operation)
        }
    }
}

// MARK: - Errors

public enum VPhoneRemoteDiskError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case invalidURL(String, String)
    case invalidTimeout(Int)
    case invalidEpoch
    case invalidCacheSize(Int)
    case missingOptions(machine: String)
    case needsLocalDisk(machine: String, operation: String)
    case notRemote(machine: String)
    case missingFolder(path: String)
    case unexpectedEntries(path: String, entries: [String])
    case customStateNames(path: String)
    case missingStateDirectory(path: String)
    case unusableStateFile(path: String)
    case stateNotWritable(path: String, reason: String)
    case incompleteFirmware(path: String, reason: String)
    case mountedState(machine: String, path: String, operation: String)
    case missingIdentity(path: String)
    case malformedIdentity(path: String)
    case identityMismatch(machine: String, path: String)
    case fixedIdentity(machine: String)

    public var description: String {
        switch self {
        case let .invalidURL(url, reason):
            "\(url) is not a usable remote disk: \(reason). Use nbd://host[:port]/export, or two of them separated by a comma for one volume with two addresses."
        case let .invalidTimeout(seconds):
            "The NBD timeout must be \(VPhoneRemoteDisk.reconnectTimeoutRange.lowerBound)-\(VPhoneRemoteDisk.reconnectTimeoutRange.upperBound) seconds, not \(seconds)."
        case .invalidEpoch:
            "The disk epoch must have 1-\(VPhoneRemoteDisk.maximumEpochBytes) bytes and no NUL. Leave it out to start with an empty cache every time."
        case let .invalidCacheSize(megabytes):
            "The disk cache must be 64-\(1 << 20) MB, not \(megabytes)."
        case let .missingOptions(machine):
            "\(machine)'s config.plist names a remote disk but has no remoteDisk settings. Set them with `vphone-cli vm storage \(machine) --disk <url> --nbd-timeout <seconds>`."
        case let .needsLocalDisk(machine, operation):
            "\(machine)'s disk is on a network server, so \(operation) is not possible: it needs a disk image in the machine folder. Do it where the disk is stored."
        case let .notRemote(machine):
            "\(machine) has a disk image in its folder, not a remote disk. Make a machine on a remote disk with `vphone-cli vm create --remote-disk`."
        case let .missingFolder(path):
            "\(path) does not exist or is not a real directory. Make the machine folder with its MachineState first."
        case let .unexpectedEntries(path, entries):
            "\(path) holds \(entries.joined(separator: ", ")) besides MachineState. A machine on a remote disk is only made in an otherwise empty folder."
        case let .customStateNames(path):
            "\(path) names its NVRAM or SEP storage something other than nvram.bin and SEPStorage."
        case let .missingStateDirectory(path):
            "\(path) is missing or not a real directory. Mount or restore the machine's state first."
        case let .unusableStateFile(path):
            "\(path) is missing, incomplete or not a regular file. If MachineState is a volume, mount it first. An empty file cannot stand in: the guest's keys would no longer match its disk."
        case let .stateNotWritable(path, reason):
            "\(path) cannot be written (\(reason)). The guest's SEP stores its state there."
        case let .incompleteFirmware(path, reason):
            "\(path) cannot start the guest: \(reason). Copy the whole hv-fw folder of the template whose disk this is; it cannot be read from a remote disk."
        case let .mountedState(machine, path, operation):
            "\(path) is a mounted volume. Unmount it before you \(operation) \(machine); nothing was changed."
        case let .missingIdentity(path):
            "\(path) does not exist, so there is no identity to keep. The machine never started; make it without --keep-identity."
        case let .malformedIdentity(path):
            "\(path) is not a usable identity record. Restore it from a backup. Without it the machine would become another device."
        case let .identityMismatch(machine, path):
            "\(machine)'s config.plist and \(path) name different machines, so it was not started. Mount the state that belongs to \(machine), or make the machine again around this state with `vphone-cli vm create --remote-disk … --keep-identity`."
        case let .fixedIdentity(machine):
            "\(machine)'s MAC address belongs to its identity in MachineState and cannot be changed."
        }
    }

    public var errorDescription: String? {
        description
    }
}
