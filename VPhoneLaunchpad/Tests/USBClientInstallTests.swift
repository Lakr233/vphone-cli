import CryptoKit
import Foundation

typealias Installer = VPhoneLaunchpadUSBClientInstaller
typealias Identity = VPhoneLaunchpadUSBClientIdentity
typealias Problem = VPhoneLaunchpadUSBClientProblem
typealias Check = VPhoneLaunchpadUSBClientCheck

@main
struct USBClientTests {
    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = CommandLine.arguments
        if arguments.count == 5, arguments[1] == "crash" {
            try crashingLaunchpad(app: arguments[2], port: arguments[3], log: arguments[4])
        }
        URLProtocol.registerClass(ReleaseServer.self)
        let suite = try InstallSuite(
            image: URL(fileURLWithPath: arguments[1]),
            work: URL(fileURLWithPath: arguments[3], isDirectory: true),
        )
        try await suite.run()
        try await ConnectionSuite(
            fakeClient: URL(fileURLWithPath: arguments[2]),
            image: URL(fileURLWithPath: arguments[1]),
            work: URL(fileURLWithPath: arguments[3], isDirectory: true),
        ).run()
        print("All USB client tests passed.")
    }
}

nonisolated func check(_ condition: Bool, _ what: String, line: UInt = #line) {
    guard condition else {
        print("FAILED at line \(line): \(what)")
        exit(1)
    }
    print("ok: \(what)")
}

/// Answers for github.com.
nonisolated final class ReleaseServer: URLProtocol, @unchecked Sendable {
    enum Answer {
        case file(Data)
        /// Announces `length` bytes, or none, and ends after `data`.
        case short(Data, length: Int?)
        case broken(Data, length: Int)
        case status(Int)
        case redirect(String)
        case failure(URLError.Code)
        case silent
    }

    nonisolated(unsafe) static var answer = Answer.status(500)

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "github.com"
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func stopLoading() {}

    override func startLoading() {
        switch Self.answer {
        case let .file(data): send(data, length: data.count)
        case let .short(data, length): send(data, length: length)
        case let .broken(data, length):
            respond(200, ["Content-Length": "\(length)"])
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case let .status(status):
            respond(status, [:])
            client?.urlProtocolDidFinishLoading(self)
        case let .redirect(target):
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": target],
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
            respond(302, [:])
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .silent: respond(200, [:])
        }
    }

    private func send(_ data: Data, length: Int?) {
        respond(200, length.map { ["Content-Length": "\($0)"] } ?? [:])
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func respond(_ status: Int, _ headers: [String: String]) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }
}

/// Download, check, install, find and remove.
struct InstallSuite {
    let image: URL
    let work: URL
    let data: Data
    /// The released app, copied out of the image.
    let released: URL
    let downloads: URL
    let files = FileManager.default

    init(image: URL, work: URL) throws {
        self.image = image
        self.work = work
        data = try Data(contentsOf: image)
        downloads = work.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        released = work.appendingPathComponent("released/usbip.app", isDirectory: true)
        let mount = work.appendingPathComponent("mount", isDirectory: true)
        try files.createDirectory(at: mount, withIntermediateDirectories: true)
        try files.createDirectory(at: released.deletingLastPathComponent(), withIntermediateDirectories: true)
        try USBClientSupport.mounted(image, at: mount) {
            try files.copyItem(at: mount.appendingPathComponent("usbip.app"), to: released)
        }
    }

    func run() async throws {
        try await refusedDownloads()
        try await images()
        try signatures()
        try await good()
        try await cancel()
    }

    private func installer(_ name: String, identity: Identity = .current, serving: Data? = nil) -> Installer {
        var installer = Installer()
        installer.folder = work.appendingPathComponent("installed-\(name)", isDirectory: true)
        installer.temporaryFolder = downloads
        installer.otherFolders = []
        installer.identity = identity
        if let serving {
            ReleaseServer.answer = .file(serving)
            installer.release = VPhoneLaunchpadUSBClientRelease(
                version: "0.1.0",
                downloadURL: installer.release.downloadURL,
                size: Int64(serving.count),
                sha256: SHA256.hash(data: serving).map { String(format: "%02x", $0) }.joined(),
            )
        }
        return installer
    }

    /// The install fails as expected, installs nothing and leaves nothing in
    /// the temporary folder, its own folder, or mounted.
    private func fails(
        _ installer: Installer,
        _ what: String,
        line: UInt = #line,
        as isExpected: (Problem) -> Bool,
    ) async throws {
        do {
            _ = try await installer.install()
            check(false, what, line: line)
        } catch let problem as Problem {
            check(isExpected(problem), "\(what): \(problem)", line: line)
        }
        try nothingLeft(installer, line: line)
    }

    private func nothingLeft(_ installer: Installer, line: UInt = #line) throws {
        let temporary = try files.contentsOfDirectory(atPath: downloads.path)
        check(temporary.isEmpty, "nothing left in the temporary folder \(temporary)", line: line)
        let own = (try? files.contentsOfDirectory(atPath: installer.folder.path)) ?? []
        check(own.isEmpty, "nothing left where it would be installed \(own)", line: line)
        let mounts = try files.contentsOfDirectory(atPath: "/Volumes").filter { $0.hasPrefix("usbip") }
        check(mounts.isEmpty, "nothing left mounted", line: line)
    }

    // MARK: - Download

    private func refusedDownloads() async throws {
        let installer = installer("downloads")
        let size = installer.release.size
        check(Int64(data.count) == size, "The image under test has the release's size")

        var changed = data
        changed[data.count / 2] ^= 1
        ReleaseServer.answer = .file(changed)
        try await fails(installer, "One changed byte") {
            if case let .wrongDigest(expected, received) = $0 { expected == installer.release.sha256 && received != expected } else { false }
        }
        ReleaseServer.answer = .file(data + Data([0]))
        try await fails(installer, "Too large, announced") { $0 == .wrongSize(expected: size, received: size + 1) }
        ReleaseServer.answer = .short(data + Data(count: 2 << 20), length: nil)
        try await fails(installer, "Too large, not announced") {
            if case let .wrongSize(_, received) = $0 { received > size } else { false }
        }
        ReleaseServer.answer = .short(data.prefix(data.count / 2), length: nil)
        try await fails(installer, "Cut off, not announced") { $0 == .wrongSize(expected: size, received: size / 2) }
        ReleaseServer.answer = .broken(data.prefix(data.count / 2), length: data.count)
        try await fails(installer, "Connection lost") { if case .offline = $0 { true } else { false } }
        ReleaseServer.answer = .failure(.notConnectedToInternet)
        try await fails(installer, "Offline") { if case .offline = $0 { true } else { false } }
        ReleaseServer.answer = .status(404)
        try await fails(installer, "Not found") { $0 == .refused(status: 404) }
        ReleaseServer.answer = .redirect("http://github.com/plain.dmg")
        try await fails(installer, "Redirect to HTTP") { $0 == .refused(status: 302) }
    }

    // MARK: - Image

    /// Images of our own making, which the digest is made to match so that
    /// the checks after it are the ones that refuse them.
    private func images() async throws {
        let unsigned = try makeImage("unsigned", signed: false) { try files.copyItem(at: released, to: $0) }
        try await fails(installer("unsigned", serving: unsigned), "Unsigned image") { isUntrusted($0) }
        let adHoc = try makeImage("ad-hoc") { try files.copyItem(at: released, to: $0) }
        try await fails(installer("ad-hoc", serving: adHoc), "Ad hoc signed image") { isUntrusted($0) }
        var otherTeam = Identity.current
        otherTeam.imageRequirement = otherTeam.imageRequirement.replacing(Identity.team, with: "ABCDE12345")
        check(otherTeam.imageRequirement.contains("ABCDE12345"), "The other team is asked for")
        try await fails(installer("other-team", identity: otherTeam, serving: data), "Image by another team") { isUntrusted($0) }

        // From here on the image passes and its contents do not.
        var lenient = Identity.current
        lenient.imageRequirement = "identifier \"image\""
        let content: [(String, (URL) throws -> Void, (Problem) -> Bool)] = [
            ("An app signed by somebody else", { try adHocApp($0) }, isUntrusted),
            ("No app", { try files.createDirectory(at: $0.appendingPathExtension("not"), withIntermediateDirectories: true) }, isUnexpected),
            ("A link in place of the app", { try files.createSymbolicLink(at: $0, withDestinationURL: released) }, isUnexpected),
            ("A link that leaves the app", { app in
                try files.copyItem(at: released, to: app)
                try files.createSymbolicLink(
                    atPath: app.appendingPathComponent("Contents/Resources/out").path,
                    withDestinationPath: "../../../../../..",
                )
            }, isUnexpected),
            ("A link to a file elsewhere", { app in
                try files.copyItem(at: released, to: app)
                let executable = app.appendingPathComponent("Contents/MacOS/usbip-macos")
                try files.removeItem(at: executable)
                try files.createSymbolicLink(atPath: executable.path, withDestinationPath: "/bin/ls")
            }, isUnexpected),
            ("Another version", { try files.copyItem(at: released, to: $0) }, isUnexpected),
        ]
        for (index, (what, fill, isExpected)) in content.enumerated() {
            let image = try makeImage("content-\(index)") { try fill($0) }
            var installer = installer("content-\(index)", identity: lenient, serving: image)
            if what == "Another version" {
                let release = installer.release
                installer.release = VPhoneLaunchpadUSBClientRelease(
                    version: "0.2.0", downloadURL: release.downloadURL, size: release.size, sha256: release.sha256,
                )
            }
            try await fails(installer, what, as: isExpected)
        }
        // The same image with the released app in it is accepted, so it is the
        // contents that were refused.
        let whole = try makeImage("whole") { try files.copyItem(at: released, to: $0) }
        _ = try await installer("whole", identity: lenient, serving: whole).install()
        check(true, "The released app in an image of our own")
    }

    private func isUntrusted(_ problem: Problem) -> Bool {
        if case .untrusted = problem { true } else { false }
    }

    private func isUnexpected(_ problem: Problem) -> Bool {
        if case .unexpectedContent = problem { true } else { false }
    }

    private func makeImage(_ name: String, signed: Bool = true, fill: (URL) throws -> Void) throws -> Data {
        let folder = work.appendingPathComponent("image-\(name)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try fill(folder.appendingPathComponent("usbip.app", isDirectory: true))
        let file = work.appendingPathComponent("\(name).dmg")
        try Tool.run("/usr/bin/hdiutil", ["create", "-quiet", "-srcfolder", folder.path, "-format", "UDZO", file.path])
        if signed {
            try Tool.run("/usr/bin/codesign", ["--sign", "-", "--identifier", "image", file.path])
        }
        return try Data(contentsOf: file)
    }

    // MARK: - Signature

    private func adHocApp(_ app: URL, entitlements: Set<String>? = Identity.current.entitlements) throws {
        try files.copyItem(at: released, to: app)
        try USBClientSupport.sign(app, identifier: "net.karstx.usbip", entitlements: entitlements)
    }

    private func signatures() throws {
        let identity = Identity.current
        let verified = try Check.app(released, identity)
        check(verified.version == "0.1.0", "The released app passes")
        check(
            verified.executable.resolvingSymlinksInPath().path
                == released.appendingPathComponent("Contents/MacOS/usbip-macos").resolvingSymlinksInPath().path,
            "The signature names the program to start",
        )

        // What the requirements ask for, each on its own.
        var sameSigner = identity
        sameSigner.requirement = identity.requirement.replacing(/cdhash H"[0-9a-f]{40}"/, with: "cdhash H\"\(String(repeating: "0", count: 40))\"")
        check(sameSigner.requirement != identity.requirement, "Other code is asked for")
        check(problem(released, sameSigner).map(isUntrusted) == true, "Another build by the same developer")
        for requirement in [identity.requirement, identity.imageRequirement] {
            check(requirement.contains(" and notarized"), "Notarization is required")
        }
        let adHoc = work.appendingPathComponent("not-notarized.app", isDirectory: true)
        try adHocApp(adHoc)
        var notNotarized = identity
        notNotarized.requirement = "identifier \"net.karstx.usbip\""
        check(problem(adHoc, notNotarized) == nil, "An app that is not notarized, when that is not asked for")
        notNotarized.requirement += " and notarized"
        check(problem(adHoc, notNotarized).map(isUntrusted) == true, "An app that is not notarized")

        let changes: [(String, (URL) throws -> Void)] = [
            ("A changed program", { app in
                let executable = app.appendingPathComponent("Contents/MacOS/usbip-macos")
                var data = try Data(contentsOf: executable)
                data[data.count / 4] ^= 1
                try data.write(to: executable)
            }),
            ("A changed resource", { try Data("x".utf8).write(to: $0.appendingPathComponent("Contents/Resources/AppIcon.icns")) }),
            ("An added file", { try Data("x".utf8).write(to: $0.appendingPathComponent("Contents/Resources/extra")) }),
            ("A removed profile", { try files.removeItem(at: $0.appendingPathComponent("Contents/embedded.provisionprofile")) }),
            ("An ad hoc signature", { app in
                try USBClientSupport.sign(app, identifier: "net.karstx.usbip", entitlements: identity.entitlements)
            }),
            ("No signature", { try Tool.run("/usr/bin/codesign", ["--remove-signature", $0.path]) }),
        ]
        for (index, (what, change)) in changes.enumerated() {
            let app = work.appendingPathComponent("changed-\(index)/usbip.app", isDirectory: true)
            try files.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: released, to: app)
            try change(app)
            check(problem(app, identity).map(isUntrusted) == true, what)
        }

        var otherTeam = identity
        otherTeam.requirement = identity.requirement.replacing(Identity.team, with: "ABCDE12345")
        check(problem(released, otherTeam).map(isUntrusted) == true, "Another team")
        var otherApp = identity
        otherApp.requirement = identity.requirement.replacing("net.karstx.usbip", with: "net.karstx.other")
        check(problem(released, otherApp).map(isUntrusted) == true, "Another app of the same team")

        // Signed as asked for, with other entitlements.
        var anySigner = identity
        anySigner.requirement = "identifier \"net.karstx.usbip\""
        for (index, (what, entitlements)) in [
            ("No entitlements", nil),
            ("A missing entitlement", identity.entitlements.subtracting([identity.controllerEntitlement!])),
            ("One entitlement too many", identity.entitlements.union(["com.apple.security.cs.disable-library-validation"])),
        ].enumerated() {
            let app = work.appendingPathComponent("entitlements-\(index).app", isDirectory: true)
            try adHocApp(app, entitlements: entitlements)
            check(problem(app, anySigner) == .wrongEntitlements((entitlements ?? []).sorted()), what)
        }
        let whole = work.appendingPathComponent("entitlements-whole.app", isDirectory: true)
        try adHocApp(whole)
        check(problem(whole, anySigner) == nil, "The expected entitlements")

        let link = work.appendingPathComponent("link.app")
        try files.createSymbolicLink(at: link, withDestinationURL: released)
        check(problem(link, identity).map(isUnexpected) == true, "A link to a good copy")

        let older = OperatingSystemVersion(majorVersion: 10, minorVersion: 14, patchVersion: 6)
        do {
            _ = try Check.app(released, identity, system: older)
            check(false, "A macOS the client does not support")
        } catch let problem as Problem {
            check(problem == .needsNewerSystem("10.15"), "A macOS the client does not support")
        }
        check(Check.supports("15.2", system: .init(majorVersion: 15, minorVersion: 2, patchVersion: 0)), "15.2 on 15.2")
        check(Check.supports("9", system: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0)), "9 on 15.0")
        check(!Check.supports("15.2.1", system: .init(majorVersion: 15, minorVersion: 2, patchVersion: 0)), "15.2.1 on 15.2")
    }

    private func problem(_ app: URL, _ identity: Identity) -> Problem? {
        do {
            _ = try Check.app(app, identity)
            return nil
        } catch {
            return error as? Problem
        }
    }

    // MARK: - Good

    private func good() async throws {
        ReleaseServer.answer = .file(data)
        var installer = installer("good")
        let steps = Recorder()
        let none = await installer.find()
        check(none == nil, "Nothing is found before the install")
        let installed = try await installer.install(willStart: { steps.add($0) })
        check(steps.all == Installer.Step.allCases, "Every step is reported in order")
        check(installed.app == installer.ownApp && installer.hasOwnApp, "Installed at \(installer.ownApp.lastPathComponent)")
        try Tool.run("/usr/bin/diff", ["-r", released.path, installer.ownApp.path])
        check(true, "Every file is the released one")
        check(try files.contentsOfDirectory(atPath: installer.folder.path) == ["usbip.app"], "Only the app is left")
        check(try files.contentsOfDirectory(atPath: downloads.path).isEmpty, "No download is left")
        check(getxattr(installer.ownApp.path, "com.apple.quarantine", nil, 0, 0, 0) == -1, "macOS set no quarantine mark")
        let mode = try files.attributesOfItem(atPath: installer.folder.path)[.posixPermissions] as? Int
        check(mode == 0o700, "Its folder is the user's alone")

        // What a Launchpad that was killed during an install leaves.
        try abandonInstall(in: installer)

        // Again, over a copy that was changed.
        try Data("x".utf8).write(to: installer.ownApp.appendingPathComponent("Contents/Resources/extra"))
        let changed = await installer.find()
        check(changed == nil, "A copy changed after the install is not used")
        _ = try await installer.install()
        let repaired = await installer.find()
        check(repaired?.app == installer.ownApp, "Installing again replaces it")
        check(try files.contentsOfDirectory(atPath: installer.folder.path) == ["usbip.app"], "The earlier copy and the abandoned install are gone")

        // A copy the user installed.
        let applications = work.appendingPathComponent("applications", isDirectory: true)
        try files.createDirectory(at: applications, withIntermediateDirectories: true)
        try files.copyItem(at: released, to: applications.appendingPathComponent("usbip.app"))
        installer.otherFolders = [applications]
        let own = await installer.find()
        check(own?.app == installer.ownApp, "Launchpad's own copy comes first")
        try abandonInstall(in: installer)
        try await installer.remove()
        check(!files.fileExists(atPath: installer.folder.path), "Removing takes Launchpad's folder")
        let users = await installer.find()
        check(users?.app.deletingLastPathComponent().lastPathComponent == "applications", "The user's copy stays and is used")
        installer.release = VPhoneLaunchpadUSBClientRelease(
            version: "0.2.0", downloadURL: installer.release.downloadURL, size: 1, sha256: "",
        )
        let other = await installer.find()
        check(other == nil, "Another version than the tested one is not used")
    }

    private func abandonInstall(in installer: Installer) throws {
        let mount = installer.folder.appendingPathComponent("staging-abandoned/image", isDirectory: true)
        try files.createDirectory(at: mount, withIntermediateDirectories: true)
        try Tool.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path])
    }

    private func cancel() async throws {
        ReleaseServer.answer = .silent
        let installer = installer("canceled")
        let task = Task { try await installer.install() }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        do {
            _ = try await task.value
            check(false, "Canceled")
        } catch is CancellationError {
            check(true, "Canceled")
        }
        try nothingLeft(installer)
    }
}

nonisolated enum Tool {
    static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw VPhoneLaunchpadError("\(tool) \(arguments.joined(separator: " "))", detail: text)
        }
    }
}

nonisolated enum USBClientSupport {
    static func mounted(_ image: URL, at mount: URL, _ body: () throws -> Void) throws {
        try Tool.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path])
        defer { try? Tool.run("/usr/bin/hdiutil", ["detach", mount.path]) }
        try body()
    }

    static func sign(_ app: URL, identifier: String, entitlements: Set<String>?) throws {
        var arguments = ["--force", "--sign", "-", "--identifier", identifier]
        if let entitlements {
            let file = app.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).plist")
            let values = Dictionary(uniqueKeysWithValues: entitlements.map { ($0, true) })
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            arguments += ["--entitlements", file.path]
            try Tool.run("/usr/bin/codesign", arguments + [app.path])
        } else {
            try Tool.run("/usr/bin/codesign", arguments + [app.path])
        }
    }
}

nonisolated final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [Installer.Step] = []

    func add(_ step: Installer.Step) {
        lock.withLock { steps.append(step) }
    }

    var all: [Installer.Step] {
        lock.withLock { steps }
    }
}
