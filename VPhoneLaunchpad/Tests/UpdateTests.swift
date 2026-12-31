import CryptoKit
import Foundation

@main
struct UpdateTests {
    typealias Release = VPhoneLaunchpadUpdateRelease

    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        // A copy of this program, run from an old copy of the app.
        if CommandLine.arguments.count == 1 {
            sleep(60)
            return
        }
        try releases()
        try cleanup()
        if CommandLine.arguments[1] == "--cleanup-only" { return }
        URLProtocol.registerClass(ReleaseServer.self)
        try await install(
            old: URL(fileURLWithPath: CommandLine.arguments[1]),
            new: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])),
            work: URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true),
        )
        print("All update tests passed.")
    }

    static func check(_ condition: Bool, _ what: String, line: UInt = #line) {
        guard condition else {
            print("FAILED at line \(line): \(what)")
            exit(1)
        }
        print("ok: \(what)")
    }

    // MARK: - Releases

    private static func releases() throws {
        func release(_ tag: String, _ assets: [String], flag: String = "", digest: String = "\"sha256:ab\"") -> String {
            let assets = assets.map {
                "{\"name\": \"\($0)\", \"size\": 5, \"digest\": \(digest), \"browser_download_url\": \"https://github.com/\($0)\"}"
            }.joined(separator: ",")
            let flags = ["draft", "prerelease"].map { "\"\($0)\": \($0 == flag)" }.joined(separator: ",")
            return "{\"tag_name\": \"\(tag)\", \"html_url\": \"https://github.com/\(tag)\", \(flags), \"assets\": [\(assets)]}"
        }
        func signed(_ tag: String, flag: String = "", digest: String = "\"sha256:ab\"") -> String {
            release(tag, ["vphone-launchpad-\(tag).zip", "vphone-launchpad-\(tag)-notarized.zip"], flag: flag, digest: digest)
        }
        func answer(_ releases: String..., after installed: String = "3.4.3") throws -> String {
            switch try Release.answer(in: Data("[\(releases.joined(separator: ","))]".utf8), after: installed) {
            case .upToDate: "up to date"
            case let .notReady(version): "not ready \(version)"
            case let .available(release): "\(release.version) \(release.sha256) \(release.downloadURL.lastPathComponent)"
            }
        }
        let next = "3.4.4 ab vphone-launchpad-3.4.4-notarized.zip"
        try check(answer(signed("3.4.3"), signed("3.4.2")) == "up to date", "the same version is no update")
        try check(answer(signed("3.4.2")) == "up to date", "an older one is not offered")
        try check(answer(signed("3.4.4"), signed("3.4.3")) == next, "a newer one is")
        try check(answer(signed("3.4.9"), signed("3.4.10")).hasPrefix("3.4.10 "), "versions compare by number, in any order")
        try check(answer(release("3.4.5", ["vphone-launchpad-3.4.5.zip"]), signed("3.4.4")) == next, "a release not notarized yet gives way to one that is")
        try check(answer(release("3.4.5", ["vphone-launchpad-3.4.5.zip"])) == "not ready 3.4.5", "or is named")
        try check(answer(signed("3.4.5", flag: "draft"), signed("3.4.6", flag: "prerelease")) == "up to date", "drafts and prereleases do not count")
        try check(answer(signed("3.4.4", digest: "null")) == "not ready 3.4.4", "nor does a file without a digest")
        try check(answer(signed("nightly-9")) == "up to date", "nor another kind of tag")
    }

    // MARK: - Cleanup

    private static func cleanup() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: folder) }
        let app = folder.appendingPathComponent("vphone-launchpad.app", isDirectory: true)
        let installer = VPhoneLaunchpadUpdateInstaller(app: app)
        func staging(_ suffix: String = UUID().uuidString) throws -> URL {
            let directory = folder.appendingPathComponent(".vphone-launchpad.update-" + suffix, isDirectory: true)
            let staged = directory.appendingPathComponent(app.lastPathComponent, isDirectory: true)
            try files.createDirectory(at: staged, withIntermediateDirectories: true)
            return staged
        }
        try files.createDirectory(at: app, withIntermediateDirectories: true)
        let backup = try staging("backup")
        try installer.install(backup)
        let unmarked = try staging()
        let old = try staging()
        try installer.install(old)
        installer.clearLeftovers()
        check(files.fileExists(atPath: backup.path), "a similarly named backup is kept")
        check(files.fileExists(atPath: unmarked.path), "a UUID and an app name alone do not identify an old copy")
        check(!files.fileExists(atPath: old.deletingLastPathComponent().path), "the swapped-out copy is removed")

        let replaced = try staging()
        try installer.install(replaced)
        try files.moveItem(at: replaced, to: folder.appendingPathComponent("saved.app"))
        try files.createDirectory(at: replaced, withIntermediateDirectories: false)
        let extra = try staging()
        try installer.install(extra)
        let note = extra.deletingLastPathComponent().appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: note)
        installer.clearLeftovers()
        check(files.fileExists(atPath: replaced.path), "an unrelated replacement at the same path is kept")
        check(files.fileExists(atPath: extra.path), "the old app is kept when there are extra files")
        try check(Data(contentsOf: note) == Data("keep".utf8), "extra files beside the old app are kept")
    }

    // MARK: - Install

    private static func install(old: URL, new: Data, work: URL) async throws {
        let files = FileManager.default
        let applications = work.appendingPathComponent("Applications", isDirectory: true)
        let temporary = work.appendingPathComponent("temporary", isDirectory: true)
        for folder in [applications, temporary] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try run("/usr/bin/ditto", "-x", "-k", old.path, applications.path)
        let app = applications.appendingPathComponent("vphone-launchpad.app", isDirectory: true)
        let installer = VPhoneLaunchpadUpdateInstaller(app: app, temporaryFolder: temporary)
        func release(_ data: Data, _ version: String = "3.4.0", sha256: String? = nil) -> Release {
            let url = URL(string: "https://github.com/vphone-launchpad-\(version)-notarized.zip")!
            return Release(version: version, downloadURL: url, size: Int64(data.count), sha256: sha256 ?? digest(data), page: url)
        }
        func isUntouched() throws -> Bool {
            try version(of: app) == "3.3.3" && files.contentsOfDirectory(atPath: applications.path) == ["vphone-launchpad.app"]
                && files.contentsOfDirectory(atPath: temporary.path).isEmpty
        }
        func refuses(_ data: Data, _ release: Release, _ reason: String, _ what: String) async throws {
            ReleaseServer.answer = data
            do {
                _ = try await installer.prepare(release)
                check(false, what)
            } catch let error as VPhoneLaunchpadError {
                check(error.message.contains(reason), "\(what): \(error.message) \(error.detail ?? "")")
            }
            try check(isUntouched(), "and nothing is left of it")
        }

        try await check(!installer.team().isEmpty, "a notarized copy can update itself")
        try await refuses(new, release(new, sha256: String(repeating: "0", count: 64)), "checksum", "a wrong digest is refused")
        try await refuses(new + new, release(new), "checksum", "a longer file is refused")
        try await refuses(new, release(new, "3.4.9"), "is not Launchpad 3.4.9", "another version is refused")
        let noZip = Data("not a zip".utf8)
        try await refuses(noZip, release(noZip), "unpack", "a file that is no zip is refused")
        ReleaseServer.answer = nil
        do {
            _ = try await installer.prepare(release(new))
            check(false, "a missing file is refused")
        } catch let error as VPhoneLaunchpadError {
            check(error.detail == "HTTP 404", "a missing file is refused")
        }

        // The release with one file changed, then signed again by nobody.
        let forged = work.appendingPathComponent("forged", isDirectory: true)
        let zip = work.appendingPathComponent("new.zip")
        try new.write(to: zip)
        try run("/usr/bin/ditto", "-x", "-k", zip.path, forged.path)
        let forgedApp = forged.appendingPathComponent("vphone-launchpad.app", isDirectory: true)
        try Data("#!/bin/sh\n".utf8).write(to: forgedApp.appendingPathComponent("Contents/MacOS/vphone-launchpad-cli"))
        for (name, sign) in [("changed", false), ("ad hoc signed", true)] {
            if sign {
                try run("/usr/bin/codesign", "--force", "--deep", "--sign", "-", forgedApp.path)
            }
            let archive = work.appendingPathComponent("\(name).zip")
            try run("/usr/bin/ditto", "-c", "-k", "--keepParent", forgedApp.path, archive.path)
            let data = try Data(contentsOf: archive)
            try await refuses(data, release(data), "is not signed by the developer", "a \(name) copy is refused")
        }
        do {
            _ = try await VPhoneLaunchpadUpdateInstaller(app: forgedApp).team()
            check(false, "a copy without a team does not update itself")
        } catch {
            check(error.localizedDescription.contains("not notarized"), "a copy without a team does not update itself")
        }

        if CommandLine.arguments.count > 4 {
            let other = work.appendingPathComponent("other.app", isDirectory: true)
            try files.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[4]), to: other)
            let installer = VPhoneLaunchpadUpdateInstaller(app: other, temporaryFolder: temporary)
            try await check(!installer.team().isEmpty, "another developer's app is signed and notarized")
            ReleaseServer.answer = new
            do {
                _ = try await installer.prepare(release(new))
                check(false, "a release by another Developer ID is refused")
            } catch let error as VPhoneLaunchpadError {
                check(error.message.contains("is not signed by the developer"), "a release by another Developer ID is refused")
            }
        }

        ReleaseServer.answer = new
        let canceled = Task { try await installer.prepare(release(new)) }
        canceled.cancel()
        let result = await canceled.result
        check((try? result.get()) == nil, "a canceled download gives nothing")
        try check(isUntouched(), "and leaves nothing")

        let staged = try await installer.prepare(release(new))
        try check(version(of: staged) == "3.4.0" && version(of: app) == "3.3.3", "the new copy waits beside the old one")
        // Something still runs from the old copy, as a machine's launcher does.
        let launcher = app.appendingPathComponent("Contents/MacOS/test-launcher")
        try files.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: launcher)
        let machine = Process()
        machine.executableURL = launcher
        try machine.run()
        try installer.install(staged)
        try check(version(of: app) == "3.4.0" && version(of: staged) == "3.3.3", "the two are swapped")
        try run("/usr/bin/codesign", "--verify", "--strict", "--deep", app.path)
        try run("/usr/sbin/spctl", "--assess", "--type", "execute", app.path)
        check(true, "macOS accepts the new copy")
        installer.clearLeftovers()
        check(files.fileExists(atPath: staged.path), "the old copy stays while something runs from it")
        machine.terminate()
        machine.waitUntilExit()
        installer.clearLeftovers()
        try check(files.contentsOfDirectory(atPath: applications.path) == ["vphone-launchpad.app"], "and goes after that")
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func version(of app: URL) throws -> String? {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let properties = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        return properties?["CFBundleShortVersionString"] as? String
    }

    private static func run(_ tool: String, _ arguments: String...) throws {
        let process = try Process.run(URL(fileURLWithPath: tool), arguments: arguments)
        process.waitUntilExit()
        check(process.terminationStatus == 0, "\(tool) \(arguments.first ?? "")")
    }
}

/// Answers for github.com with `answer`, or with 404.
nonisolated final class ReleaseServer: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answer: Data?

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "github.com"
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func stopLoading() {}

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: Self.answer == nil ? 404 : 200, httpVersion: nil, headerFields: nil,
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.answer ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
}
