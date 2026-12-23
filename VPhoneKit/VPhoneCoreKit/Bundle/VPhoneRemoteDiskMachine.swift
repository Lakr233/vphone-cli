import Darwin
import Foundation

// MARK: - Machine state

/// `MachineState/` in the folder of a machine with a remote disk: everything
/// that belongs to the disk but is not on it. It can be a volume mounted by
/// whoever serves the disk, so files in it are only ever read or written in
/// place, never renamed into or out of it.
///
/// | Entry | Used |
/// | --- | --- |
/// | `nvram.bin`, `SEPStorage` | by every boot, in place |
/// | `hv-fw/` | by every boot, read only: the direct-boot firmware a local machine stages from its disk's Preboot volume |
/// | `identity.plist` | by every boot (``VPhoneMachineIdentity``); the first one writes it |
/// | ``recordNames`` | by `vm create`, which copies them into the machine folder |
///
/// All but the identity comes from the template the disk was copied from. None
/// of that depends on the machine's ECID (`Research/Host/remote_disk_machines.md`).
public enum VPhoneMachineState {
    public static let directoryName = "MachineState"
    public static let nvramName = "nvram.bin"
    public static let sepStorageName = "SEPStorage"
    /// `vphone-hv` always works on this many bytes and fills a shorter file
    /// with zeros, which panics the guest's SEP.
    static let sepStorageBytes: Int64 = 512 * 1024

    /// What the host knows about the guest's patches and versions. Launch
    /// reads them from the machine folder: whether the kernel has the memory
    /// balloon driver, whether vphoned may be updated, what `vm info` reports.
    public static let recordNames = [
        "PatchPlan.plist", "PatchReceipt.plist", "PatchSelection.plist", "PatchPreset.plist", "restore-info.json",
    ]
    /// The records without which a machine behaves differently from its
    /// template; the others only exist for some templates.
    static let expectedRecordNames: Set<String> = ["PatchPlan.plist", "PatchReceipt.plist", "restore-info.json"]

    public static func directory(in machine: URL) -> URL {
        machine.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// The manifest name of a file in the state directory.
    static func path(of name: String) -> String {
        "\(directoryName)/\(name)"
    }

    /// Whether `MachineState` is a volume of its own.
    public static func isMounted(in machine: URL) -> Bool {
        var folder = stat()
        var state = stat()
        return lstat(machine.path, &folder) == 0 && lstat(directory(in: machine).path, &state) == 0
            && state.st_mode & S_IFMT == S_IFDIR && state.st_dev != folder.st_dev
    }

    /// Throws unless `MachineState` holds what a boot needs. `vphone-hv` would
    /// create a missing `SEPStorage`, and an unmounted state volume looks
    /// exactly like that.
    static func requireBootable(in machine: URL) throws {
        let state = directory(in: machine)
        guard isRealDirectory(state) else {
            throw VPhoneRemoteDiskError.missingStateDirectory(path: state.path)
        }
        for (name, minimum) in [(nvramName, Int64(1)), (sepStorageName, sepStorageBytes)] {
            let file = state.appendingPathComponent(name)
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= minimum else {
                throw VPhoneRemoteDiskError.unusableStateFile(path: file.path)
            }
        }
        let firmware = VPhoneHypervisorBootPlanner.firmwareDirectory(in: state)
        func incomplete(_ reason: String) -> VPhoneRemoteDiskError {
            .incompleteFirmware(path: firmware.path, reason: reason)
        }
        guard isRealDirectory(firmware) else {
            throw incomplete("it is missing or not a real directory")
        }
        var missing = VPhoneHypervisorBootPlanner.missingRequiredFirmware(in: firmware)
        // Optional when staged from a disk that has none. Here a missing one
        // is an incomplete copy, and the guest hangs waiting for its SEP.
        if !["sep-firmware.img4", "sep-firmware.im4p"].contains(where: {
            FileManager.default.isReadableFile(atPath: firmware.appendingPathComponent($0).path)
        }) {
            missing.append("sep-firmware")
        }
        guard missing.isEmpty else {
            throw incomplete("it has no \(missing.joined(separator: ", "))")
        }
        guard VPhoneHypervisorBootPlanner.readStagedManifestHash(in: state) != nil else {
            throw incomplete("its \(VPhoneHypervisorBootPlanner.stagedManifestFileName) is missing or invalid")
        }
        guard VPhoneHypervisorBootPlanner.hasStagedFirmware(in: state) else {
            throw incomplete("its files do not match its \(VPhoneHypervisorBootPlanner.stagedManifestFileName)")
        }
    }

    static func isRealDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }
}

// MARK: - Specification

/// A machine to make on a remote disk (`vm create --remote-disk`).
public struct VPhoneRemoteDiskMachine: Sendable {
    public let name: String
    public let disk: String
    public let options: VPhoneVirtualMachineManifest.RemoteDiskOptions
    /// The template's `config.plist`. Only read.
    public let manifestSource: URL
    /// Whether the machine is the one `MachineState` was last used by, moved
    /// here, rather than a new one.
    public let keepsIdentity: Bool

    public init(
        name: String,
        disk: String,
        options: VPhoneVirtualMachineManifest.RemoteDiskOptions,
        manifestSource: URL,
        keepsIdentity: Bool = false,
    ) {
        self.keepsIdentity = keepsIdentity
        self.name = name
        self.disk = disk
        self.options = options
        self.manifestSource = manifestSource
    }

    public func validate() throws {
        try VPhoneRemoteDisk.validate(url: disk)
        try options.validate()
    }
}

/// A change to a remote disk. Nil keeps the setting.
public struct VPhoneRemoteDiskEdit: Sendable {
    public var disk: String?
    public var reconnectTimeoutSeconds: Int?
    public var epoch: String?
    public var cacheMegabytes: Int?

    public init(disk: String? = nil, reconnectTimeoutSeconds: Int? = nil, epoch: String? = nil, cacheMegabytes: Int? = nil) {
        self.disk = disk
        self.reconnectTimeoutSeconds = reconnectTimeoutSeconds
        self.epoch = epoch
        self.cacheMegabytes = cacheMegabytes
    }
}

// MARK: - Operations

extension VPhoneBundleOperations {
    /// Completes `<library>/<name>/`, which holds only a `MachineState`, into
    /// a machine on a remote disk: the template's `config.plist` with the disk
    /// and state names set, this bundle's ROMs, the template's records, and
    /// the identity in `MachineState` or, without `keepsIdentity`, none, so
    /// that the first start makes a new one.
    ///
    /// Returns the machine and the expected records `MachineState` lacks. A
    /// failure removes only what this call added.
    public static func createOnRemoteDisk(
        _ spec: VPhoneRemoteDiskMachine,
        in library: VPhoneLibrary,
        resources: VPhoneResources = .resolve(),
    ) throws -> (bundle: VPhoneBundle, missingRecords: [String]) {
        try requireValidName(spec.name)
        try spec.validate()
        let template = try VPhoneVirtualMachineManifest.load(from: spec.manifestSource)
        guard ["", VPhoneMachineState.directoryName + "/"].contains(where: {
            template.nvramStorage == $0 + VPhoneMachineState.nvramName
                && template.sepStorage == $0 + VPhoneMachineState.sepStorageName
        }) else {
            throw VPhoneRemoteDiskError.customStateNames(path: spec.manifestSource.path)
        }

        let folder = library.url(forName: spec.name)
        guard VPhoneMachineState.isRealDirectory(folder) else {
            throw VPhoneRemoteDiskError.missingFolder(path: folder.path)
        }
        let before = try Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
        let unexpected = before.subtracting([VPhoneMachineState.directoryName, ".DS_Store"])
        guard !unexpected.contains("config.plist") else {
            throw VPhoneLibraryError.alreadyExists(name: spec.name)
        }
        guard unexpected.isEmpty else {
            throw VPhoneRemoteDiskError.unexpectedEntries(path: folder.path, entries: unexpected.sorted())
        }
        try VPhoneMachineState.requireBootable(in: folder)
        let state = VPhoneMachineState.directory(in: folder)
        try requireWritable(state)
        let identity = try keptIdentity(spec, in: folder)

        // Out of the way before config.plist exists: a machine without an
        // identity adopts the record it finds when it starts.
        let discarded = spec.keepsIdentity ? nil : try VPhoneMachineIdentity.setAside(in: folder)
        do {
            var missing: [String] = []
            for name in VPhoneMachineState.recordNames {
                let source = state.appendingPathComponent(name)
                guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: source) else {
                    if VPhoneMachineState.expectedRecordNames.contains(name) { missing.append(name) }
                    continue
                }
                try Data(contentsOf: source).write(to: folder.appendingPathComponent(name), options: .atomic)
            }
            let manifest = template.updating(
                diskImage: spec.disk,
                remoteDisk: spec.options,
                nvramStorage: VPhoneMachineState.path(of: VPhoneMachineState.nvramName),
                sepStorage: VPhoneMachineState.path(of: VPhoneMachineState.sepStorageName),
            )
            // The template's folder name is not known here, so an mDNS name
            // derived from it is cleared like a hand-set one.
            var bundle = try resetIdentity(of: VPhoneBundle(url: folder, manifest: manifest), clonedFrom: "")
            bundle = try installBootROM(from: defaultROMSource(resources: resources), in: bundle)
            bundle = try installSEPROM(from: defaultSEPROMSource(resources: resources), in: bundle)
            // Stops at a mounted MachineState, which is another device.
            try VPhoneHostFilePermissions.makeAccessible(at: folder)
            if let identity {
                bundle = try identity.adopt(into: bundle)
            }
            let created = try VPhoneBundle.load(at: folder)
            // Last, because a failed creation leaves `MachineState` as it was.
            if identity == nil {
                try clearNVRAM(of: created)
            }
            if let discarded { _ = unlink(discarded.path) }
            return (created, missing)
        } catch {
            if let discarded { _ = Darwin.rename(discarded.path, VPhoneMachineIdentity.url(in: folder).path) }
            removeEntries(of: folder, except: before)
            throw error
        }
    }

    private static func keptIdentity(_ spec: VPhoneRemoteDiskMachine, in folder: URL) throws -> VPhoneMachineIdentity? {
        guard spec.keepsIdentity else { return nil }
        guard let identity = try VPhoneMachineIdentity.load(in: folder) else {
            throw VPhoneRemoteDiskError.missingIdentity(path: VPhoneMachineIdentity.url(in: folder).path)
        }
        return identity
    }

    /// Undoes ``createOnRemoteDisk(_:in:resources:)`` after a later step of
    /// its caller failed. The folder and `MachineState` stay.
    public static func undoCreateOnRemoteDisk(named name: String, in library: VPhoneLibrary) throws {
        try requireValidName(name)
        removeEntries(of: library.url(forName: name), except: [VPhoneMachineState.directoryName, ".DS_Store"])
    }

    private static func removeEntries(of folder: URL, except kept: Set<String>) {
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !kept.contains(entry) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(entry))
        }
    }

    /// Writes and removes a file, because `access(2)` does not know what a
    /// network file server allows.
    private static func requireWritable(_ directory: URL) throws {
        let probe = directory.appendingPathComponent(".vphone-write-check.\(UUID().uuidString)")
        let descriptor = open(probe.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw VPhoneRemoteDiskError.stateNotWritable(path: directory.path, reason: String(cString: strerror(errno)))
        }
        close(descriptor)
        guard unlink(probe.path) == 0 else {
            throw VPhoneRemoteDiskError.stateNotWritable(path: directory.path, reason: String(cString: strerror(errno)))
        }
    }

    // MARK: Changing the disk

    /// Points a stopped machine at another export or changes how it is
    /// attached.
    ///
    /// A new `disk` without an `epoch` clears the epoch: the old one described
    /// the old volume. A new `disk` under the same epoch keeps the cache: the
    /// epoch, not the URL, says what the volume holds. When the epoch changes
    /// the cache is deleted before the manifest is written.
    @discardableResult
    public static func updateRemoteDisk(
        of name: String,
        in library: VPhoneLibrary,
        edit: VPhoneRemoteDiskEdit,
    ) throws -> VPhoneBundle {
        let folder = try library.bundle(named: name).url
        return try whileStopped(folder, name: name) {
            // Read again under the lock.
            let bundle = try VPhoneBundle.load(at: folder)
            guard bundle.manifest.hasRemoteDisk, let current = bundle.manifest.remoteDisk else {
                throw VPhoneRemoteDiskError.notRemote(machine: name)
            }
            let disk = edit.disk ?? bundle.manifest.diskImage
            let options = VPhoneVirtualMachineManifest.RemoteDiskOptions(
                reconnectTimeoutSeconds: edit.reconnectTimeoutSeconds ?? current.reconnectTimeoutSeconds,
                epoch: edit.epoch ?? (edit.disk == nil ? current.epoch : nil),
                cacheMegabytes: edit.cacheMegabytes ?? current.cacheMegabytes,
            )
            try VPhoneRemoteDisk.validate(url: disk)
            try options.validate()
            if options.epoch != current.epoch {
                let cache = folder.appendingPathComponent(VPhoneRemoteDisk.cacheFileName)
                guard unlink(cache.path) == 0 || errno == ENOENT else { throw VPhoneHostFilePermissions.currentError() }
            }
            let updated = bundle.manifest.updating(
                diskImage: disk,
                remoteDisk: options,
                nvramStorage: bundle.manifest.nvramStorage,
                sepStorage: bundle.manifest.sepStorage,
            )
            try updated.write(to: bundle.configURL)
            try VPhoneHostFilePermissions.makeAccessible(at: bundle.configURL)
            return VPhoneBundle(url: folder, manifest: updated)
        }
    }

    // MARK: Deleting

    /// Deletes the folder of a machine on a remote disk, never what is on a
    /// mounted `MachineState`: that is refused, and `removefile` stops at any
    /// volume mounted after the check. The remote disk is not contacted.
    static func deleteRemoteDiskMachine(_ bundle: VPhoneBundle) throws {
        try whileStopped(bundle.url, name: bundle.name) {
            try requireStateUnmounted(bundle, to: "delete")
            guard removefile(bundle.url.path, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) == 0 else {
                throw VPhoneHostFilePermissions.currentError()
            }
        }
    }

    static func requireStateUnmounted(_ bundle: VPhoneBundle, to operation: String) throws {
        guard !VPhoneMachineState.isMounted(in: bundle.url) else {
            throw VPhoneRemoteDiskError.mountedState(
                machine: bundle.name,
                path: VPhoneMachineState.directory(in: bundle.url).path,
                operation: operation,
            )
        }
    }

    /// Runs `body` while no `vm launch` can start the machine.
    private static func whileStopped<T>(_ folder: URL, name: String, _ body: () throws -> T) throws -> T {
        let lock: VPhoneMachineLaunchLock?
        do {
            lock = try VPhoneMachineLaunchLock(directory: folder)
        } catch let error as POSIXError where error.code == .EWOULDBLOCK {
            throw VPhoneBundleActivityError.running(name: name, holders: [])
        } catch let error as POSIXError where VPhoneMachineLaunchLock.isUnsupportedFilesystemError(error) {
            lock = nil
        }
        defer { lock?.release() }
        try VPhoneBundleActivity.requireStopped(VPhoneBundle.load(at: folder))
        return try body()
    }
}
