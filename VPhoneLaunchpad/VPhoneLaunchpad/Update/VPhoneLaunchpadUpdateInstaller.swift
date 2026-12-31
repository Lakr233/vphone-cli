import Darwin
import Foundation
import Security

/// Puts a new release in place of this copy of Launchpad. The new copy is
/// unpacked beside the old one and checked there, so what was checked is what
/// runs, and the last step is one rename: there is a whole app in place at
/// every moment.
nonisolated struct VPhoneLaunchpadUpdateInstaller: Sendable {
    enum Step: CaseIterable, Sendable {
        case download
        case check
        case install
    }

    private static let identifier = "com.vphone.launchpad"
    private static let appName = "vphone-launchpad.app"
    private static let stagingPrefix = ".vphone-launchpad.update-"
    private static let receiptName = ".previous-app"

    /// The copy to replace.
    var app = Bundle.main.bundleURL
    /// Where the download goes until it is unpacked.
    var temporaryFolder = FileManager.default.temporaryDirectory

    private var folder: URL {
        app.deletingLastPathComponent()
    }

    // MARK: - This copy

    /// The team whose Developer ID signed this copy, which must have signed
    /// the new one too. Throws when this copy cannot replace itself: it has no
    /// such signature or was changed since, belongs to someone else, or macOS
    /// runs it from a read-only place because it was never moved out of the
    /// download folder.
    @concurrent func team() async throws -> String {
        guard access(folder.path, W_OK) == 0, access(app.path, W_OK) == 0 else {
            throw VPhoneLaunchpadError(String(localized: "Launchpad cannot replace itself where it is now. Move it to the Applications folder and open it again."))
        }
        guard let code = try? Self.code(at: app),
              let team = Self.information(on: code)[kSecCodeInfoTeamIdentifier as String] as? String,
              (try? Self.code(at: app, requirement: Self.developerID(team), flags: 0)) != nil
        else {
            throw VPhoneLaunchpadError(String(localized: "This copy of Launchpad is not notarized, so it cannot update itself. Download the notarized version from GitHub."))
        }
        return team
    }

    // MARK: - Prepare

    /// Downloads and checks `release`, and returns the new copy, ready for
    /// `install`. Whatever it wrote is removed when it fails or is canceled.
    @concurrent func prepare(
        _ release: VPhoneLaunchpadUpdateRelease,
        willStart: @escaping @Sendable (Step) -> Void = { _ in },
        progress: @escaping @Sendable (Int64) -> Void = { _ in },
    ) async throws -> URL {
        let team = try await team()
        willStart(.download)
        let archive = try await download(release, progress: progress)
        defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }

        willStart(.check)
        let staged = folder
            .appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
            .appendingPathComponent(Self.appName, isDirectory: true)
        do {
            try Self.unpack(archive, into: staged.deletingLastPathComponent())
            try Self.check(staged, version: release.version, team: team)
            try Task.checkCancellation()
        } catch {
            discard(staged)
            throw error
        }
        return staged
    }

    private func download(
        _ release: VPhoneLaunchpadUpdateRelease,
        progress: @escaping @Sendable (Int64) -> Void,
    ) async throws -> URL {
        let failure = String(localized: "Unable to download Launchpad \(release.version). Check your connection and try again.")
        let file: URL
        let digest: String
        do {
            (file, digest) = try await VPhoneLaunchpadDownload.fetch(
                // Trying again must not get the same bytes out of a cache.
                URLRequest(url: release.downloadURL, cachePolicy: .reloadIgnoringLocalCacheData),
                as: release.downloadURL.lastPathComponent,
                in: temporaryFolder,
                limit: release.size,
                refused: { VPhoneLaunchpadError(failure, detail: "HTTP \($0)") },
                progress: progress,
            )
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw VPhoneLaunchpadError(failure, detail: error.localizedDescription)
        } catch is VPhoneLaunchpadDownload.TooLarge {
            throw Self.damaged
        }
        guard digest == release.sha256 else {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
            throw Self.damaged
        }
        return file
    }

    private static var damaged: VPhoneLaunchpadError {
        VPhoneLaunchpadError(String(localized: "The download does not match the checksum on GitHub, so it was not installed. Try again."))
    }

    /// Extended attributes stay behind: a signature check refuses some, and
    /// a quarantine mark would have macOS run the new copy from elsewhere.
    /// `--norsrc` would write those in the zip as files, which breaks the seal.
    private static func unpack(_ archive: URL, into staging: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", "--noextattr", "--noqtn", archive.path, staging.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let output = Pipe()
        process.standardError = output
        let failure = String(localized: "Unable to unpack the new version of Launchpad. Try again.")
        do {
            try FileManager.default.createDirectory(
                at: staging,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700],
            )
            try process.run()
        } catch {
            throw VPhoneLaunchpadError(failure, detail: error.localizedDescription)
        }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw VPhoneLaunchpadError(failure, detail: text)
        }
    }

    // MARK: - Check

    /// Passes only Launchpad `version`, unchanged since `team` signed it with
    /// a Developer ID and Apple notarized it, on a macOS it can run on.
    private static func check(_ app: URL, version: String, team: String) throws {
        let failure = String(localized: "The download is not signed by the developer of this copy and notarized by Apple, so it was not installed.")
        var status = stat()
        guard lstat(app.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else {
            throw VPhoneLaunchpadError(failure, detail: appName)
        }
        let code: SecStaticCode
        do {
            code = try Self.code(at: app, requirement: "identifier \"\(identifier)\" and \(developerID(team))")
        } catch {
            throw VPhoneLaunchpadError(failure, detail: error.localizedDescription)
        }
        let properties = information(on: code)[kSecCodeInfoPList as String] as? [String: Any]
        guard properties?["CFBundleShortVersionString"] as? String == version else {
            throw VPhoneLaunchpadError(String(localized: "The download is not Launchpad \(version), so it was not installed."))
        }
        let minimum = properties?["LSMinimumSystemVersion"] as? String ?? "0"
        let numbers = minimum.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
            majorVersion: numbers[0],
            minorVersion: numbers[1],
            patchVersion: numbers[2],
        )) else {
            throw VPhoneLaunchpadError(String(localized: "Launchpad \(version) needs macOS \(minimum) or later."))
        }
    }

    /// Signed with `team`'s Developer ID certificate, and notarized.
    private static func developerID(_ team: String) -> String {
        [
            "anchor apple generic",
            "certificate 1[field.1.2.840.113635.100.6.2.6] exists",
            "certificate leaf[field.1.2.840.113635.100.6.1.13] exists",
            "certificate leaf[subject.OU] = \"\(team)\"",
            "notarized",
        ].joined(separator: " and ")
    }

    /// The code at `url`. With a requirement, only when every file is as it
    /// was signed and the signature meets it. The default flags also refuse
    /// what Finder may add to an installed app, such as a tag.
    private static func code(
        at url: URL,
        requirement text: String? = nil,
        flags: UInt32 = kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode,
    ) throws -> SecStaticCode {
        var code: SecStaticCode?
        var result = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        if result == errSecSuccess, let code, let text {
            var requirement: SecRequirement?
            result = SecRequirementCreateWithString(text as CFString, [], &requirement)
            if result == errSecSuccess {
                result = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags), requirement)
            }
        }
        guard result == errSecSuccess, let code else {
            let reason = SecCopyErrorMessageString(result, nil) as String? ?? "\(result)"
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(result), userInfo: [NSLocalizedDescriptionKey: reason])
        }
        return code
    }

    private static func information(on code: SecStaticCode) -> [String: Any] {
        var information: CFDictionary?
        SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        return information as? [String: Any] ?? [:]
    }

    // MARK: - Install

    /// Swaps `staged` with this copy, which then lies where `staged` was until
    /// `clearLeftovers` finds nothing running from it.
    func install(_ staged: URL) throws {
        // The old app keeps its file identity across RENAME_SWAP. Record it
        // before the swap so cleanup can check which copy it found.
        let staging = staged.deletingLastPathComponent()
        guard let receipt = Self.receipt(for: app, in: staging),
              (try? receipt.write(to: staging.appendingPathComponent(Self.receiptName), options: .withoutOverwriting)) != nil
        else {
            discard(staged)
            throw VPhoneLaunchpadError(String(localized: "Unable to put the new version of Launchpad in place. Try again."))
        }
        guard renamex_np(staged.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            let reason = String(cString: strerror(errno))
            discard(staged)
            throw VPhoneLaunchpadError(String(localized: "Unable to put the new version of Launchpad in place. Try again."), detail: reason)
        }
    }

    func discard(_ staged: URL) {
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
    }

    private static func receipt(for copy: URL, in staging: URL) -> Data? {
        var status = stat()
        guard lstat(copy.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return nil }
        return Data("\(staging.lastPathComponent)\n\(status.st_dev):\(status.st_ino)\n".utf8)
    }

    /// Removes what earlier updates left. A machine started by an old copy
    /// still runs under that copy's launcher, to which macOS attributes its
    /// microphone, camera and location, so that copy stays until later.
    func clearLeftovers() {
        let files = FileManager.default
        let names = ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(Self.stagingPrefix) }
        guard !names.isEmpty, let running = Self.runningExecutables() else { return }
        for name in names where !running.contains(where: { $0.contains("/\(name)/") }) {
            let suffix = String(name.dropFirst(Self.stagingPrefix.count))
            guard UUID(uuidString: suffix)?.uuidString == suffix else { continue }
            let leftover = folder.appendingPathComponent(name, isDirectory: true)
            let copy = leftover.appendingPathComponent(Self.appName, isDirectory: true)
            let receipt = leftover.appendingPathComponent(Self.receiptName)
            var status = stat()
            guard lstat(leftover.path, &status) == 0, status.st_uid == getuid(), status.st_mode & S_IFMT == S_IFDIR,
                  let contents = try? files.contentsOfDirectory(atPath: leftover.path),
                  Set(contents) == [Self.appName, Self.receiptName],
                  let expected = Self.receipt(for: copy, in: leftover),
                  lstat(receipt.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
                  status.st_size == expected.count, (try? Data(contentsOf: receipt)) == expected
            else { continue }
            // Never recursively remove the parent, even if another file appears.
            guard (try? files.removeItem(at: copy)) != nil else { continue }
            unlink(receipt.path)
            rmdir(leftover.path)
        }
    }

    private static func runningExecutables() -> [String]? {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return nil }
        var ids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = proc_listallpids(&ids, Int32(ids.count * MemoryLayout<pid_t>.size))
        guard count > 0, count < ids.count else { return nil }
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return ids.prefix(Int(count)).compactMap { id in
            let length = proc_pidpath(id, &path, UInt32(path.count))
            return length > 0 ? String(decoding: path.prefix(Int(length)), as: UTF8.self) : nil
        }
    }
}
