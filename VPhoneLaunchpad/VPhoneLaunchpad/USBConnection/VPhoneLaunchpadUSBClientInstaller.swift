import Foundation

/// Finds, installs and removes the USB client.
///
/// It is installed for this user only, in Launchpad's own Application Support
/// folder: that needs no administrator, keeps an app the user never opens out
/// of Applications, and marks the copy as Launchpad's, the only one it
/// replaces or removes. Launchpad never changes a file of it, including the
/// quarantine mark macOS may have set.
nonisolated struct VPhoneLaunchpadUSBClientInstaller: Sendable {
    enum Step: CaseIterable, Sendable {
        case download
        case check
        case install
    }

    var release = VPhoneLaunchpadUSBClientRelease.current
    var identity = VPhoneLaunchpadUSBClientIdentity.current
    var folder = URL.applicationSupportDirectory
        .appendingPathComponent("vphone-launchpad", isDirectory: true)
        .appendingPathComponent("USBClient", isDirectory: true)
    /// Where the download goes until the app is installed.
    var temporaryFolder = FileManager.default.temporaryDirectory
    /// Where the user may have installed a copy of their own.
    var otherFolders = [
        URL(fileURLWithPath: "/Applications", isDirectory: true),
        URL.homeDirectory.appendingPathComponent("Applications", isDirectory: true),
    ]

    private static let stagingPrefix = "staging-"
    private static let mountPointName = "image"

    /// Launchpad's own copy.
    var ownApp: URL {
        folder.appendingPathComponent(identity.appName, isDirectory: true)
    }

    var hasOwnApp: Bool {
        FileManager.default.fileExists(atPath: ownApp.path)
    }

    // MARK: - Find

    /// The first copy that passes every check: Launchpad's own, else one the
    /// user installed. Another version than the one this Launchpad was tested
    /// with may take other arguments, so it does not count.
    @concurrent func find() async -> VPhoneLaunchpadUSBClientCheck.Verified? {
        let apps = [ownApp] + otherFolders.map { $0.appendingPathComponent(identity.appName, isDirectory: true) }
        for app in apps where FileManager.default.fileExists(atPath: app.path) {
            if let verified = try? VPhoneLaunchpadUSBClientCheck.app(app, identity), verified.version == release.version {
                return verified
            }
        }
        return nil
    }

    // MARK: - Install

    /// Downloads the release, checks it and puts it in place of Launchpad's
    /// copy. Until the last step nothing is changed, and whatever it wrote is
    /// removed when it fails or is canceled.
    @concurrent func install(
        willStart: @escaping @Sendable (Step) -> Void = { _ in },
        progress: @escaping @Sendable (Int64) -> Void = { _ in },
    ) async throws -> VPhoneLaunchpadUSBClientCheck.Verified {
        willStart(.download)
        let image = try await download(progress: progress)
        defer { try? FileManager.default.removeItem(at: image.deletingLastPathComponent()) }

        willStart(.check)
        try VPhoneLaunchpadUSBClientCheck.image(image, identity)
        try Task.checkCancellation()
        let staging = try makeStagingFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        let staged = try unpack(image, into: staging)
        // The copy, not the image it came from: this is what will run.
        guard try VPhoneLaunchpadUSBClientCheck.app(staged, identity).version == release.version else {
            throw VPhoneLaunchpadUSBClientProblem.unexpectedContent(identity.appName)
        }
        try Task.checkCancellation()

        willStart(.install)
        try replaceOwnApp(with: staged)
        return try VPhoneLaunchpadUSBClientCheck.app(ownApp, identity)
    }

    /// The release's disk image, with its size and digest checked, in a
    /// private temporary folder of its own.
    func download(progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        let file: URL
        let digest: String
        do {
            (file, digest) = try await VPhoneLaunchpadDownload.fetch(
                // Trying again must not get the same bytes out of a cache.
                URLRequest(url: release.downloadURL, cachePolicy: .reloadIgnoringLocalCacheData),
                as: release.fileName,
                in: temporaryFolder,
                limit: release.size,
                refused: { VPhoneLaunchpadUSBClientProblem.refused(status: $0) },
                progress: progress,
            )
        } catch let error as VPhoneLaunchpadDownload.TooLarge {
            throw VPhoneLaunchpadUSBClientProblem.wrongSize(expected: release.size, received: error.received)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw VPhoneLaunchpadUSBClientProblem.offline(error.localizedDescription)
        }
        do {
            let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64 ?? 0
            guard size == release.size else {
                throw VPhoneLaunchpadUSBClientProblem.wrongSize(expected: release.size, received: size)
            }
            guard digest == release.sha256 else {
                throw VPhoneLaunchpadUSBClientProblem.wrongDigest(expected: release.sha256, received: digest)
            }
        } catch {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
            throw error
        }
        return file
    }

    /// Copies the app out of the image into `staging`. The image is mounted
    /// read-only and out of sight, and always unmounted again.
    func unpack(_ image: URL, into staging: URL) throws -> URL {
        let mountPoint = staging.appendingPathComponent(Self.mountPointName, isDirectory: true)
        try installing {
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        }
        defer {
            if (try? Self.diskImage(["detach", mountPoint.path])) == nil {
                _ = try? Self.diskImage(["detach", "-force", mountPoint.path])
            }
        }
        try Self.diskImage([
            "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, image.path,
        ])
        let source = mountPoint.appendingPathComponent(identity.appName, isDirectory: true)
        try Self.checkContents(of: source)
        let staged = staging.appendingPathComponent(identity.appName, isDirectory: true)
        try installing { try FileManager.default.copyItem(at: source, to: staged) }
        return staged
    }

    /// Passes a folder of plain files and folders. The released app has no
    /// links, so any link, wherever it points, is one that was added.
    private static func checkContents(of app: URL) throws {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        let root = try? app.resourceValues(forKeys: keys)
        guard root?.isDirectory == true, root?.isSymbolicLink != true else {
            throw VPhoneLaunchpadUSBClientProblem.unexpectedContent(app.lastPathComponent)
        }
        var failure: (any Error)?
        let entries = FileManager.default.enumerator(at: app, includingPropertiesForKeys: Array(keys)) { _, error in
            failure = error
            return false
        }
        var count = 0
        var size: Int64 = 0
        while let entry = entries?.nextObject() as? URL {
            let values = try? entry.resourceValues(forKeys: keys)
            count += 1
            size += Int64(values?.fileSize ?? 0)
            guard values?.isSymbolicLink == false, values?.isDirectory == true || values?.isRegularFile == true,
                  count <= 1000, size <= 100_000_000
            else {
                throw VPhoneLaunchpadUSBClientProblem.unexpectedContent(entry.lastPathComponent)
            }
        }
        if let failure {
            throw VPhoneLaunchpadUSBClientProblem.unexpectedContent(failure.localizedDescription)
        }
    }

    /// What an install leaves when Launchpad is killed during it, which may
    /// still have the image mounted.
    private func clearAbandonedInstalls() {
        let files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(Self.stagingPrefix) {
            let abandoned = folder.appendingPathComponent(name, isDirectory: true)
            let mountPoint = abandoned.appendingPathComponent(Self.mountPointName, isDirectory: true)
            if files.fileExists(atPath: mountPoint.path) {
                _ = try? Self.diskImage(["detach", "-force", mountPoint.path])
            }
            try? files.removeItem(at: abandoned)
        }
    }

    /// A private folder beside the installed copy, so the last step is a
    /// rename on one volume.
    private func makeStagingFolder() throws -> URL {
        try installing {
            let files = FileManager.default
            try files.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700],
            )
            clearAbandonedInstalls()
            let staging = folder.appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
            try files.createDirectory(
                at: staging,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700],
            )
            return staging
        }
    }

    /// One rename, so there is a whole copy in place at every moment. An
    /// earlier copy ends up in the staging folder, which is removed.
    private func replaceOwnApp(with staged: URL) throws {
        var existing = stat()
        let flags = lstat(ownApp.path, &existing) == 0 ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)
        guard renamex_np(staged.path, ownApp.path, flags) == 0 else {
            throw VPhoneLaunchpadUSBClientProblem.unableToInstall(String(cString: strerror(errno)))
        }
    }

    private func installing<Result>(_ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch {
            throw VPhoneLaunchpadUSBClientProblem.unableToInstall(error.localizedDescription)
        }
    }

    /// Runs `hdiutil`, for a minute at most.
    private static func diskImage(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
        } catch {
            throw VPhoneLaunchpadUSBClientProblem.unableToInstall(error.localizedDescription)
        }
        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: timeout)
        defer { timeout.cancel() }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw VPhoneLaunchpadUSBClientProblem.unableToInstall(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    // MARK: - Remove

    /// Removes Launchpad's own copy. One the user installed stays.
    @concurrent func remove() async throws {
        clearAbandonedInstalls()
        try FileManager.default.removeItem(at: folder)
    }
}
