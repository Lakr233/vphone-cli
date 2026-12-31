import Darwin
import Foundation

// MARK: - Error

public enum VPhoneGuestDiskMountError: Error, CustomStringConvertible, LocalizedError, Equatable, Sendable {
    case invalidDiskImage(String)
    case customFirmwareIncomplete(String)
    case layout(String)
    case mountTimedOut(device: String, seconds: Int)
    case commandFailed(String)

    public var description: String {
        switch self {
        case let .invalidDiskImage(reason):
            reason
        case let .customFirmwareIncomplete(name):
            "Custom firmware installation on '\(name)' did not complete. Run 'vphone-cli cfw install \(name)' first."
        case let .layout(reason):
            "Cannot mount the guest's disk volumes: \(reason)."
        case let .mountTimedOut(device, seconds):
            "Mounting the guest volume \(device) did not finish within \(seconds) seconds, so it was stopped. "
                + "macOS may be waiting for someone at this Mac to allow VPhone to access removable volumes: "
                + "allow it in that prompt, or under System Settings > Privacy & Security > Files and Folders, then try again."
        case let .commandFailed(detail):
            detail
        }
    }

    public var errorDescription: String? {
        description
    }
}

// MARK: - Report

public struct VPhoneMountedGuestVolume: Codable, Equatable, Sendable {
    public let role: String
    public let device: String
    public let mountPoint: URL

    public init(role: String, device: String, mountPoint: URL) {
        self.role = role
        self.device = device
        self.mountPoint = mountPoint
    }
}

public struct VPhoneGuestDiskMountReport: Codable, Equatable, Sendable {
    public struct Volume: Codable, Equatable, Sendable {
        public let role: String
        public let device: String
        public let mountPoint: String

        public init(role: String, device: String, mountPoint: String) {
            self.role = role
            self.device = device
            self.mountPoint = mountPoint
        }
    }

    public let machine: String
    public let readOnly: Bool
    public let mountPoint: String
    public let volumes: [Volume]

    public init(machine: String, readOnly: Bool, mountPoint: String, volumes: [Volume]) {
        self.machine = machine
        self.readOnly = readOnly
        self.mountPoint = mountPoint
        self.volumes = volumes
    }
}

// MARK: - VPhoneGuestDiskMount

/// Host-side mount of a stopped machine's unencrypted APFS volumes (`System`,
/// `Preboot`) without starting the VM or needing root.
///
/// Reuses the same unprivileged `diskutil image attach -noMount` + `noowners`
/// mount path and offline `VPhoneAPFSInodeTable` B-tree ownership restoration
/// used by `cfw install`. Encrypted volumes (`Data`) remain locked offline,
/// and `xART` (the SEP gigalocker paired with `SEPStorage`) is left unmounted.
public enum VPhoneGuestDiskMount {
    public static let mountTimeout: TimeInterval = 120

    private struct RoleSpec {
        let name: String
        let mask: UInt16
        let required: Bool
    }

    private static let mountableRoles: [RoleSpec] = [
        RoleSpec(name: "System", mask: VPhoneAPFSInodeTable.roleSystem, required: true),
        RoleSpec(name: "Preboot", mask: VPhoneAPFSInodeTable.rolePreboot, required: false),
    ]

    public final class Session: @unchecked Sendable {
        fileprivate struct VolumeRecord {
            let role: String
            let selector: VPhoneAPFSVolumeSelector
            let beforeInodes: [UInt64: VPhoneAPFSInodeAttributes]?
        }

        public let bundleURL: URL
        public let machineName: String
        public let diskURL: URL
        public let readOnly: Bool
        public let mountRoot: URL
        public let volumes: [VPhoneMountedGuestVolume]

        private let workDirectory: URL?
        var wholeDisk: String
        private let records: [VolumeRecord]
        private let usesWorkFolderGuard: Bool
        private var launchLock: VPhoneMachineLaunchLock?
        private let unmountLock = NSLock()
        private var remainingVolumes: [VPhoneMountedGuestVolume]
        private var diskDetached = false
        private var workCleanedUp = false
        private var reconciledRoles: Set<String> = []
        private var snapshotRenamed = false
        private var hvFWInvalidated = false
        private var isUnmounted = false
        var testEjectOverride: (@Sendable (String, Bool) throws -> Void)?

        fileprivate init(
            bundleURL: URL,
            machineName: String,
            diskURL: URL,
            readOnly: Bool,
            mountRoot: URL,
            workDirectory: URL?,
            wholeDisk: String,
            volumes: [VPhoneMountedGuestVolume],
            records: [VolumeRecord],
            usesWorkFolderGuard: Bool,
            launchLock: VPhoneMachineLaunchLock?,
        ) {
            self.bundleURL = bundleURL
            self.machineName = machineName
            self.diskURL = diskURL
            self.readOnly = readOnly
            self.mountRoot = mountRoot
            self.workDirectory = workDirectory
            self.wholeDisk = wholeDisk
            self.volumes = volumes
            self.remainingVolumes = volumes
            self.records = records
            self.usesWorkFolderGuard = usesWorkFolderGuard
            self.launchLock = launchLock
        }

        public var report: VPhoneGuestDiskMountReport {
            VPhoneGuestDiskMountReport(
                machine: machineName,
                readOnly: readOnly,
                mountPoint: mountRoot.path,
                volumes: volumes.map {
                    VPhoneGuestDiskMountReport.Volume(
                        role: $0.role,
                        device: $0.device,
                        mountPoint: $0.mountPoint.path,
                    )
                },
            )
        }

        /// Unmounts every mounted volume, ejects the virtual disk, confirms
        /// the image is detached before touching raw APFS blocks, restores
        /// POSIX ownership in the APFS B-tree when mounted read-write as a
        /// normal user, and invalidates staged `hv-fw` if `Preboot` was mounted
        /// read-write. Idempotent once complete; retryable if unmount, eject,
        /// or post-detach cleanup fails.
        public func unmount(force: Bool = false) throws {
            unmountLock.lock()
            defer { unmountLock.unlock() }

            if isUnmounted {
                return
            }

            defer {
                if diskDetached, !workCleanedUp {
                    if let work = workDirectory {
                        rmdir(mountRoot.path)
                        rmdir(work.path)
                    }
                    if usesWorkFolderGuard {
                        VPhoneWorkFolderGuard.shared.cleanedUp()
                    }
                    workCleanedUp = true
                }
            }

            let isPrivileged = geteuid() == 0

            if !diskDetached {
                while let volume = remainingVolumes.last {
                    if VPhoneGuestDiskMount.isMountPoint(volume.mountPoint) {
                        try VPhoneGuestDiskMount.unmountVolume(
                            volume.mountPoint,
                            privileged: isPrivileged,
                            force: force,
                        )
                        guard !VPhoneGuestDiskMount.isMountPoint(volume.mountPoint) else {
                            throw VPhoneGuestDiskMountError.commandFailed(
                                "Volume \(volume.role) at \(volume.mountPoint.path) remained mounted after unmount.",
                            )
                        }
                    }
                    rmdir(volume.mountPoint.path)
                    remainingVolumes.removeLast()
                }

                if let ejectOverride = testEjectOverride {
                    try ejectOverride(wholeDisk, force)
                } else {
                    switch VPhoneGuestDiskMount.attachmentState(of: wholeDisk, imageAt: diskURL) {
                    case .thisImage:
                        try VPhoneGuestDiskMount.eject(wholeDisk, imageAt: diskURL, force: force)
                    case .detachedOrOtherDisk:
                        break
                    case .unknown:
                        throw VPhoneGuestDiskMountError.commandFailed(
                            "Cannot confirm whether \(VPhoneGuestDiskMount.devicePath(for: wholeDisk)) still belongs to \(diskURL.lastPathComponent).",
                        )
                    }
                }

                try VPhoneGuestDiskMount.waitUntilDiskReleased(diskURL, wholeDisk: wholeDisk)
                diskDetached = true
            }

            var firstError: Error?

            if !readOnly {
                if !isPrivileged {
                    for record in records where !reconciledRoles.contains(record.role) {
                        guard let before = record.beforeInodes else {
                            reconciledRoles.insert(record.role)
                            continue
                        }
                        do {
                            try VPhoneGuestDiskMount.reconcileOwnership(
                                imageAt: diskURL,
                                selector: record.selector,
                                before: before,
                            )
                            reconciledRoles.insert(record.role)
                        } catch {
                            if firstError == nil {
                                firstError = error
                            }
                        }
                    }
                }

                if !snapshotRenamed, records.contains(where: { $0.role == "System" }) {
                    do {
                        try VPhoneAPFSSnapshot.rename(imageAt: diskURL, log: { _ in })
                        snapshotRenamed = true
                    } catch {
                        if firstError == nil {
                            firstError = error
                        }
                    }
                }

                if !hvFWInvalidated, records.contains(where: { $0.role == "Preboot" }) {
                    let hvFW = bundleURL.appendingPathComponent(VPhoneHypervisorBootPlanner.firmwareDirectoryName, isDirectory: true)
                    if FileManager.default.fileExists(atPath: hvFW.path) {
                        do {
                            try FileManager.default.removeItem(at: hvFW)
                            hvFWInvalidated = true
                        } catch {
                            if firstError == nil {
                                firstError = error
                            }
                        }
                    } else {
                        hvFWInvalidated = true
                    }
                }
            }

            if let firstError {
                throw firstError
            }

            launchLock?.release()
            launchLock = nil
            isUnmounted = true
        }
    }

    // MARK: - Mount

    public static func mount(
        bundle: VPhoneBundle,
        readOnly: Bool = false,
        mountPoint: URL? = nil,
        useWorkFolderGuard: Bool = false,
    ) throws -> Session {
        try bundle.requireLocalDisk(for: "mounting its guest disk")
        if customFirmwareIncomplete(in: bundle.url) {
            throw VPhoneGuestDiskMountError.customFirmwareIncomplete(bundle.name)
        }

        let launchLock: VPhoneMachineLaunchLock?
        do {
            launchLock = try VPhoneMachineLaunchLock(directory: bundle.url)
        } catch let error as POSIXError where VPhoneMachineLaunchLock.isUnsupportedFilesystemError(error) {
            launchLock = nil
        }

        var keepLock = false
        defer {
            if !keepLock {
                launchLock?.release()
            }
        }

        try VPhoneBundleActivity.requireStopped(bundle)
        let diskURL = try validatedDiskImage(of: bundle)
        let isPrivileged = geteuid() == 0

        var preMountInodes: [String: [UInt64: VPhoneAPFSInodeAttributes]] = [:]
        if !readOnly, !isPrivileged {
            for role in mountableRoles {
                do {
                    preMountInodes[role.name] = try VPhoneAPFSInodeTable.readVolumeInodes(
                        imageAt: diskURL,
                        volume: .role(role.mask),
                    )
                } catch VPhoneAPFSInodeTableError.volumeNotFound where !role.required {
                    continue
                }
            }
        }

        let (mountRoot, workDirectory) = try prepareMountRoot(
            requested: mountPoint,
            machineName: bundle.name,
            useWorkFolderGuard: useWorkFolderGuard,
        )

        var mounted: [VPhoneMountedGuestVolume] = []
        var attachedWholeDisk: String?
        var succeeded = false
        defer {
            if !succeeded {
                for volume in mounted.reversed() {
                    try? unmountVolume(volume.mountPoint, privileged: isPrivileged, force: true)
                    rmdir(volume.mountPoint.path)
                }
                if let whole = attachedWholeDisk {
                    ejectBestEffort(whole, imageAt: diskURL)
                }
                if let work = workDirectory {
                    rmdir(mountRoot.path)
                    rmdir(work.path)
                }
                if useWorkFolderGuard {
                    VPhoneWorkFolderGuard.shared.cleanedUp()
                }
            }
        }

        let attachArgs = ["image", "attach", "-noMount"] + (readOnly ? ["-readOnly"] : []) + [diskURL.path]
        let attachResult: VPhoneProcessResult
        if useWorkFolderGuard {
            attachResult = try VPhoneWorkFolderGuard.shared.attaching(diskURL) {
                try VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/sbin/diskutil"), attachArgs)
            }
        } else {
            attachResult = try VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/sbin/diskutil"), attachArgs)
        }

        let attached = attachResult.stdout
        let disks = VPhoneGuestDiskLayout.attachedDisks(fromAttachOutput: attached)
        guard attachResult.succeeded, let whole = disks.wholeDisk, VPhoneGuestDiskLayout.isDeviceName(whole) else {
            let leftover = disks.wholeDisk.flatMap { VPhoneGuestDiskLayout.isDeviceName($0) ? $0 : nil }
                ?? attached.range(of: #"/dev/disk[0-9]+"#, options: .regularExpression).map { String(attached[$0]) }
            if let leftover {
                ejectBestEffort(leftover, imageAt: diskURL)
            }
            let detail = attachResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VPhoneGuestDiskMountError.layout(
                attachResult.succeeded
                    ? "diskutil attached no disk image"
                    : "diskutil image attach failed (\(attachResult.exitCode)): \(detail)",
            )
        }
        attachedWholeDisk = whole

        guard let store = disks.store, VPhoneGuestDiskLayout.isDeviceName(store) else {
            throw VPhoneGuestDiskMountError.layout("the image on \(whole) has no APFS partition")
        }

        let infoOutput = try runTool("/usr/sbin/diskutil", ["info", "-plist", store])
        guard
            let plist = try? PropertyListSerialization.propertyList(from: Data(infoOutput.utf8), format: nil) as? [String: Any],
            let container = plist["APFSContainerReference"] as? String,
            VPhoneGuestDiskLayout.isDeviceName(container)
        else {
            throw VPhoneGuestDiskMountError.layout("\(store) is not an APFS physical store")
        }

        let containerVolumes = try VPhoneGuestDiskLayout.volumes(ofContainer: container, physicalStore: store) {
            try Data(runTool("/usr/sbin/diskutil", ["apfs", "list", "-plist", container]).utf8)
        }

        var records: [Session.VolumeRecord] = []
        for role in mountableRoles {
            let matches = containerVolumes.filter { ($0["Roles"] as? [String])?.contains(role.name) == true }
            if matches.isEmpty, !role.required {
                continue
            }
            guard matches.count == 1,
                  let device = matches[0]["DeviceIdentifier"] as? String,
                  device.hasPrefix("\(container)s"),
                  VPhoneGuestDiskLayout.isDeviceName(device)
            else {
                throw VPhoneGuestDiskMountError.layout(
                    "container \(container) has \(matches.count) \(role.name)-role volumes, not one",
                )
            }

            let volumeMount = mountRoot.appendingPathComponent(role.name, isDirectory: true)
            guard mkdir(volumeMount.path, 0o700) == 0 else {
                throw VPhoneGuestDiskMountError.commandFailed(
                    "Cannot create \(volumeMount.path): \(String(cString: strerror(errno)))",
                )
            }

            do {
                try mountVolume(device, at: volumeMount, readOnly: readOnly, privileged: isPrivileged)
                let confined = try VPhoneConfinedDirectory.pin(absolutePath: mountRoot.path).mountedVolume(role.name)
                guard try confined.mountedFrom() == "/dev/\(device)" else {
                    throw VPhoneGuestDiskMountError.layout("\(volumeMount.path) is not /dev/\(device)")
                }
            } catch {
                rmdir(volumeMount.path)
                throw error
            }

            let selector: VPhoneAPFSVolumeSelector = {
                if let uuidText = (matches[0]["APFSVolumeUUID"] as? String) ?? (matches[0]["VolumeUUID"] as? String),
                   let uuid = UUID(uuidString: uuidText)
                {
                    return .uuid(uuid)
                }
                return .role(role.mask)
            }()

            mounted.append(VPhoneMountedGuestVolume(role: role.name, device: device, mountPoint: volumeMount))
            records.append(Session.VolumeRecord(
                role: role.name,
                selector: selector,
                beforeInodes: preMountInodes[role.name],
            ))
        }

        let session = Session(
            bundleURL: bundle.url,
            machineName: bundle.name,
            diskURL: diskURL,
            readOnly: readOnly,
            mountRoot: mountRoot,
            workDirectory: workDirectory,
            wholeDisk: whole,
            volumes: mounted,
            records: records,
            usesWorkFolderGuard: useWorkFolderGuard,
            launchLock: launchLock,
        )
        succeeded = true
        keepLock = true
        return session
    }

    // MARK: - Helpers

    private static func customFirmwareIncomplete(in bundleURL: URL) -> Bool {
        let file = bundleURL.appendingPathComponent("restore-info.json")
        guard let data = try? Data(contentsOf: file),
              let info = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        return info["variant"] == nil
    }

    private static func validatedDiskImage(of bundle: VPhoneBundle) throws -> URL {
        let disk = bundle.url.appendingPathComponent(bundle.manifest.diskImage)
        var info = stat()
        guard lstat(disk.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw VPhoneGuestDiskMountError.invalidDiskImage("\(disk.path) is not a plain disk image file.")
        }
        if geteuid() == 0, let user = VPhoneInvokingUser.current, info.st_uid != user.uid {
            throw VPhoneGuestDiskMountError.invalidDiskImage("\(disk.path) is not owned by the account that started this command.")
        }
        return disk
    }

    private static func prepareMountRoot(
        requested: URL?,
        machineName: String,
        useWorkFolderGuard: Bool,
    ) throws -> (mountRoot: URL, workDirectory: URL?) {
        if let requested {
            let initial = requested.standardizedFileURL
            let fm = FileManager.default
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: initial.path, isDirectory: &isDir) {
                guard isDir.boolValue else {
                    throw VPhoneGuestDiskMountError.commandFailed("\(initial.path) exists and is not a directory.")
                }
            } else {
                try fm.createDirectory(at: initial, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            let resolvedPath: String
            if let real = realpath(initial.path, nil) {
                resolvedPath = String(cString: real)
                free(real)
            } else {
                resolvedPath = initial.path
            }
            let root = URL(fileURLWithPath: resolvedPath, isDirectory: true)
            for role in mountableRoles {
                let candidate = root.appendingPathComponent(role.name, isDirectory: true)
                if fm.fileExists(atPath: candidate.path) {
                    throw VPhoneGuestDiskMountError.commandFailed(
                        "\(candidate.path) already exists. Choose an empty mount directory.",
                    )
                }
            }
            return (root, nil)
        }

        var template = Array("/private/var/tmp/vphone-mount.XXXXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }
        guard let made else {
            throw VPhoneGuestDiskMountError.commandFailed(
                "Cannot create a mount folder in /private/var/tmp: \(String(cString: strerror(errno)))",
            )
        }
        let work = URL(fileURLWithPath: made, isDirectory: true)
        if useWorkFolderGuard {
            VPhoneWorkFolderGuard.shared.made(work)
        }
        let safeName = sanitizedFolderName(machineName)
        let root = work.appendingPathComponent(safeName, isDirectory: true)
        guard mkdir(root.path, 0o700) == 0 else {
            rmdir(work.path)
            if useWorkFolderGuard {
                VPhoneWorkFolderGuard.shared.cleanedUp()
            }
            throw VPhoneGuestDiskMountError.commandFailed(
                "Cannot create \(root.path): \(String(cString: strerror(errno)))",
            )
        }
        if geteuid() == 0, let user = VPhoneInvokingUser.current {
            _ = chown(work.path, 0, user.gid)
            _ = chmod(work.path, 0o750)
            _ = chown(root.path, 0, user.gid)
            _ = chmod(root.path, 0o750)
        }
        return (root, work)
    }

    private static func sanitizedFolderName(_ name: String) -> String {
        let cleaned = name.map { char -> Character in
            (char == "/" || char == ":" || char == "\0") ? "_" : char
        }
        let text = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != ".", text != "..", !text.hasPrefix(".") else {
            return "guest"
        }
        return text
    }

    private static func mountVolume(
        _ device: String,
        at mountPoint: URL,
        readOnly: Bool,
        privileged: Bool,
    ) throws {
        do {
            if privileged {
                let options = "\(readOnly ? "rdonly" : "rw"),nosuid,nodev,nobrowse"
                _ = try runTool("/sbin/mount_apfs", ["-o", options, "/dev/\(device)", mountPoint.path], timeout: mountTimeout)
            } else {
                var args = ["mount"]
                if readOnly {
                    args.append("readOnly")
                }
                args += ["-mountOptions", "nosuid,nodev,noowners,nobrowse", "-mountPoint", mountPoint.path, device]
                _ = try runTool("/usr/sbin/diskutil", args, timeout: mountTimeout)
            }
        } catch let timeout as VPhoneProcessTimeout {
            throw VPhoneGuestDiskMountError.mountTimedOut(device: device, seconds: Int(timeout.seconds))
        }
    }

    private static func devicePath(for device: String) -> String {
        device.hasPrefix("/dev/") ? device : "/dev/\(device)"
    }

    private static func canonicalPath(of path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func isMountPoint(_ url: URL) -> Bool {
        var child = stat()
        var parent = stat()
        guard lstat(url.path, &child) == 0,
              lstat(url.deletingLastPathComponent().path, &parent) == 0
        else {
            return false
        }
        return child.st_dev != parent.st_dev
    }

    private static func unmountVolume(_ mountPoint: URL, privileged: Bool, force: Bool) throws {
        var lastError: Error?
        for attempt in 0 ..< 3 {
            if !isMountPoint(mountPoint) {
                return
            }
            if attempt > 0 {
                usleep(100_000)
            }
            do {
                if privileged {
                    _ = try runTool("/sbin/umount", [mountPoint.path])
                } else {
                    _ = try runTool("/usr/sbin/diskutil", ["unmount", mountPoint.path])
                }
                return
            } catch {
                lastError = error
            }
        }

        if !isMountPoint(mountPoint) {
            return
        }

        guard force else {
            throw lastError ?? VPhoneGuestDiskMountError.commandFailed("Failed to unmount \(mountPoint.path).")
        }

        if privileged {
            _ = try runTool("/sbin/umount", ["-f", mountPoint.path])
        } else {
            _ = try runTool("/usr/sbin/diskutil", ["unmount", "force", mountPoint.path])
        }
    }

    private enum DeviceAttachment {
        case thisImage
        case detachedOrOtherDisk
        case unknown
    }

    private static func attachmentState(of device: String, imageAt diskURL: URL) -> DeviceAttachment {
        let devPath = devicePath(for: device)
        guard access(devPath, F_OK) == 0 else {
            return .detachedOrOtherDisk
        }
        let canonicalDisk = canonicalPath(of: diskURL.path)
        if let attached = VPhoneWorkFolderGuard.AttachedImage.holding(devPath) {
            if attached.path == diskURL.path || canonicalPath(of: attached.path) == canonicalDisk {
                return .thisImage
            }
            return .detachedOrOtherDisk
        }
        guard let seen = VPhoneWorkFolderGuard.AttachedImage.seen() else {
            return .unknown
        }
        let stillOurs = seen.contains { entry in
            entry.disk == devPath && (entry.path == diskURL.path || canonicalPath(of: entry.path) == canonicalDisk)
        }
        return stillOurs ? .thisImage : .detachedOrOtherDisk
    }

    private static func eject(_ device: String, imageAt diskURL: URL, force: Bool) throws {
        let devPath = devicePath(for: device)
        var lastError: Error?
        for attempt in 0 ..< 3 {
            switch attachmentState(of: device, imageAt: diskURL) {
            case .detachedOrOtherDisk:
                return
            case .unknown:
                throw VPhoneGuestDiskMountError.commandFailed(
                    "Cannot confirm whether \(devPath) still belongs to \(diskURL.lastPathComponent).",
                )
            case .thisImage:
                break
            }
            if attempt > 0 {
                usleep(100_000)
            }
            do {
                _ = try runTool("/usr/sbin/diskutil", ["eject", device])
                return
            } catch {
                lastError = error
            }
        }

        switch attachmentState(of: device, imageAt: diskURL) {
        case .detachedOrOtherDisk:
            return
        case .unknown:
            throw lastError ?? VPhoneGuestDiskMountError.commandFailed(
                "Cannot confirm whether \(devPath) still belongs to \(diskURL.lastPathComponent).",
            )
        case .thisImage:
            break
        }

        guard force else {
            throw lastError ?? VPhoneGuestDiskMountError.commandFailed("Failed to eject \(device).")
        }

        _ = try? runTool("/usr/sbin/diskutil", ["unmountDisk", "force", device])

        switch attachmentState(of: device, imageAt: diskURL) {
        case .detachedOrOtherDisk:
            return
        case .unknown:
            throw VPhoneGuestDiskMountError.commandFailed(
                "Cannot confirm whether \(devPath) still belongs to \(diskURL.lastPathComponent).",
            )
        case .thisImage:
            _ = try runTool("/usr/sbin/diskutil", ["eject", device])
        }
    }

    private static func ejectBestEffort(_ device: String, imageAt diskURL: URL) {
        try? eject(device, imageAt: diskURL, force: true)
    }

    private static func waitUntilDiskReleased(_ diskURL: URL, wholeDisk: String) throws {
        let selfPID = getpid()
        let devPath = devicePath(for: wholeDisk)
        let canonicalDisk = canonicalPath(of: diskURL.path)

        var lastHolders: [pid_t] = []
        var stillAttached = false
        var attachmentUnknown = false

        for _ in 0 ..< 100 {
            lastHolders = VPhoneBundleActivity.processesHolding([diskURL]).filter { $0 != selfPID }
            let images = VPhoneWorkFolderGuard.AttachedImage.all()
            if let images {
                stillAttached = images.contains { entry in
                    entry.path == diskURL.path || canonicalPath(of: entry.path) == canonicalDisk
                }
                attachmentUnknown = false
            } else {
                stillAttached = true
                attachmentUnknown = true
            }

            if !stillAttached, lastHolders.isEmpty {
                if access(devPath, F_OK) != 0 {
                    return
                }
                switch attachmentState(of: wholeDisk, imageAt: diskURL) {
                case .detachedOrOtherDisk:
                    return
                case .thisImage:
                    stillAttached = true
                case .unknown:
                    attachmentUnknown = true
                }
            }
            usleep(50_000)
        }

        var reasons: [String] = []
        if attachmentUnknown {
            reasons.append("could not confirm attachment state for \(devPath)")
        } else if stillAttached {
            reasons.append("\(devPath) is still attached")
        }
        if !lastHolders.isEmpty {
            let pidList = lastHolders.map(String.init).joined(separator: ", ")
            reasons.append("held open by PID \(pidList)")
        }
        let detail = reasons.isEmpty ? "still in use" : reasons.joined(separator: "; ")
        throw VPhoneGuestDiskMountError.commandFailed(
            "Disk image \(diskURL.lastPathComponent) was not released after eject (\(detail)); refusing to modify raw APFS metadata.",
        )
    }

    private static func reconcileOwnership(
        imageAt diskURL: URL,
        selector: VPhoneAPFSVolumeSelector,
        before: [UInt64: VPhoneAPFSInodeAttributes],
    ) throws {
        let current = try VPhoneAPFSInodeTable.readVolumeInodes(imageAt: diskURL, volume: selector)
        var updates: [UInt64: VPhoneAPFSInodeAttributes] = [:]
        for (inode, attrs) in current {
            if let original = before[inode] {
                if attrs.uid != original.uid || attrs.gid != original.gid {
                    updates[inode] = VPhoneAPFSInodeAttributes(
                        uid: original.uid,
                        gid: original.gid,
                        mode: attrs.permissionBits,
                    )
                }
            } else if attrs.uid != 0 || attrs.gid != 0 {
                updates[inode] = VPhoneAPFSInodeAttributes(
                    uid: 0,
                    gid: 0,
                    mode: attrs.permissionBits,
                )
            }
        }
        try VPhoneAPFSInodeTable.applyOwnership(
            imageAt: diskURL,
            volume: selector,
            updates: updates,
            defaultForUnknownOwner: (0, 0),
        )
    }

    @discardableResult
    private static func runTool(_ path: String, _ arguments: [String], timeout: TimeInterval? = nil) throws -> String {
        let result = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: path),
            arguments,
            timeout: timeout,
        )
        guard result.succeeded else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VPhoneGuestDiskMountError.commandFailed(
                "\(URL(fileURLWithPath: path).lastPathComponent) \(arguments.first ?? "") failed (\(result.exitCode)): \(detail)",
            )
        }
        return result.stdout
    }
}
