import Foundation
import Observation

/// Stands in for the client of the privileged helper: notes what the helper is
/// asked for, in the library it is for, and never asks for a password.
@MainActor
@Observable
final class VPhoneLaunchpadHelperClient {
    enum State: Equatable {
        case unknown
        case notInstalled
        case outdated(installed: String, bundled: String)
        case ready(String)
        case unconfigured
    }

    private(set) var state: State = .ready("1")
    let bundledVersion: String? = "1"
    let isConfigured = true

    func refresh() async {}
    func install() async throws {}
    func uninstall() async throws {}

    func version() async throws -> String {
        "1"
    }

    func applyPreview(_ state: State) {
        self.state = state
    }

    func installCustomFirmware(
        bundleVersion: String, machineName: String, libraryRoot: String, keepArtifacts: Bool,
        onLine _: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        note("cfw install \(machineName)\(keepArtifacts ? " --keep-artifacts" : "")", bundleVersion, libraryRoot)
    }

    func patchRestoreImage(
        bundleVersion: String, machineName: String, libraryRoot: String,
        onLine _: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        note("fw patch \(machineName)", bundleVersion, libraryRoot)
    }

    func linkKernelcache(
        bundleVersion: String, machineName: String, libraryRoot: String,
        onLine _: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        note("fw kernelcache \(machineName)", bundleVersion, libraryRoot)
    }

    func updateGuestEnvironment(
        bundleVersion: String, machineName: String, libraryRoot: String,
        onLine _: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        note("cfw update-environment \(machineName)", bundleVersion, libraryRoot)
    }

    private func note(_ call: String, _ version: String, _ libraryRoot: String) -> Int32 {
        let calls = URL(fileURLWithPath: libraryRoot).appendingPathComponent("calls")
        guard let file = try? FileHandle(forWritingTo: calls) else { return 1 }
        _ = try? file.seekToEnd()
        try? file.write(contentsOf: Data("\(version) as root: \(call) --library-root \(libraryRoot)\n".utf8))
        try? file.close()
        return 0
    }

    // No creation calls these.

    private struct NotHere: Error {}

    func installBundle(version _: String, archive _: FileHandle, sha256 _: String) async throws {
        throw NotHere()
    }

    func removeBundle(version _: String) async throws {
        throw NotHere()
    }

    func updateKernel(
        bundleVersion _: String, machineName _: String, libraryRoot _: String,
        onLine _: @escaping @Sendable (String) -> Void,
    ) async throws -> Int32 {
        throw NotHere()
    }

    func startBridgedRelay(
        bundleVersion _: String, machineName _: String, libraryRoot _: String, interface _: String,
    ) async throws {
        throw NotHere()
    }

    func releaseOrphanedLeases(bundleVersion _: String, libraryRoots _: [String]) async throws -> Data {
        throw NotHere()
    }
}
