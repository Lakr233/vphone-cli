import Foundation
import Testing
@testable import VPhoneCoreKit

struct RestoreOperationsTests {
    private func bundle(in root: URL) throws -> VPhoneBundle {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let manifest = VPhoneVirtualMachineManifest(
            cpuCount: 2,
            memorySize: 1024 * 1024,
            romImages: .init(avpBooter: "a", avpSEPBooter: "b"),
        )
        return VPhoneBundle(url: root, manifest: manifest)
    }

    @Test func `resolve ECID prefers explicit`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let b = try bundle(in: root)
        #expect(VPhoneRestoreOperations.resolveECID(explicit: "0xABCD", bundle: b) == "0xABCD")
    }

    @Test func `resolve ECID from prediction file`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let b = try bundle(in: root)
        try "UDID=AAAA-1122334455667788\nECID=1122334455667788\n"
            .write(to: root.appendingPathComponent("udid-prediction.txt"), atomically: true, encoding: .utf8)
        #expect(VPhoneRestoreOperations.resolveECID(explicit: nil, bundle: b) == "1122334455667788")
    }

    @Test func `resolve ECID nil when missing`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let b = try bundle(in: root)
        #expect(VPhoneRestoreOperations.resolveECID(explicit: nil, bundle: b) == nil)
    }

    @Test func `resolve UDID from prediction file`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let b = try bundle(in: root)
        try "UDID=AAAABBBB-1122334455667788\nECID=1122334455667788\n"
            .write(to: root.appendingPathComponent("udid-prediction.txt"), atomically: true, encoding: .utf8)
        #expect(VPhoneRestoreOperations.resolveUDID(bundle: b) == "AAAABBBB-1122334455667788")
    }

    @Test func `resolve UDID nil when missing`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let b = try bundle(in: root)
        #expect(VPhoneRestoreOperations.resolveUDID(bundle: b) == nil)
    }

    @Test func `is AEA encrypted detects magic`() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let enc = dir.appendingPathComponent("a.aea")
        try (Data([0x41, 0x45, 0x41, 0x31]) + Data([0, 1, 2])).write(to: enc)
        let plain = dir.appendingPathComponent("b.dmg")
        try Data([0, 0, 0, 0, 9]).write(to: plain)
        #expect(try VPhoneRestoreOperations.isAEAEncrypted(enc) == true)
        #expect(try VPhoneRestoreOperations.isAEAEncrypted(plain) == false)
    }

    private func writeLibraryBundle(_ name: String, ecid: String? = nil, in root: URL) throws -> URL {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest = VPhoneVirtualMachineManifest(
            cpuCount: 2,
            memorySize: 1024 * 1024,
            romImages: .init(avpBooter: "a", avpSEPBooter: "b"),
        )
        try manifest.write(to: dir.appendingPathComponent("config.plist"))
        if let ecid {
            try "UDID=AAAA-\(ecid)\nECID=\(ecid)\n"
                .write(to: dir.appendingPathComponent("udid-prediction.txt"), atomically: true, encoding: .utf8)
        }
        return dir
    }

    @Test func `recovery probe target resolves explicit VM name and predicted ECID`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vmDir = try writeLibraryBundle("iPadmini", ecid: "0x1122334455667788", in: root)
        let library = VPhoneLibrary(root: root)

        let inferred = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
            name: "iPadmini",
            explicitECID: nil,
            in: library,
            environmentUSBSocket: nil,
            hasLiveUSBSocket: { _ in false },
        )
        #expect(inferred.vmDir?.standardizedFileURL == vmDir.standardizedFileURL)
        #expect(inferred.ecidText == "0x1122334455667788")

        let overridden = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
            name: "iPadmini",
            explicitECID: "0xABCD",
            in: library,
            environmentUSBSocket: nil,
            hasLiveUSBSocket: { _ in false },
        )
        #expect(overridden.vmDir?.standardizedFileURL == vmDir.standardizedFileURL)
        #expect(overridden.ecidText == "0xABCD")
    }

    @Test func `recovery probe target preserves environment socket when name omitted`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try writeLibraryBundle("iPadmini", ecid: "1122334455667788", in: root)
        let library = VPhoneLibrary(root: root)

        let target = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
            name: nil,
            explicitECID: "0x99",
            in: library,
            environmentUSBSocket: "/tmp/from-launchpad/vphone-usb.sock",
            hasLiveUSBSocket: { _ in true },
        )
        #expect(target.vmDir == nil)
        #expect(target.ecidText == "0x99")
    }

    @Test func `recovery probe target auto-selects single live VM or throws when ambiguous`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let alpha = try writeLibraryBundle("alpha", ecid: "0x0001", in: root)
        let beta = try writeLibraryBundle("beta", ecid: "0x0002", in: root)
        let library = VPhoneLibrary(root: root)

        let singleLive = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
            name: nil,
            explicitECID: nil,
            in: library,
            environmentUSBSocket: nil,
            hasLiveUSBSocket: { $0.standardizedFileURL == beta.standardizedFileURL },
        )
        #expect(singleLive.vmDir?.standardizedFileURL == beta.standardizedFileURL)
        #expect(singleLive.ecidText == "0x0002")

        #expect(throws: VPhoneRestoreError.ambiguousRecoveryProbe(["alpha", "beta"])) {
            _ = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
                name: nil,
                explicitECID: nil,
                in: library,
                environmentUSBSocket: nil,
                hasLiveUSBSocket: {
                    $0.standardizedFileURL == alpha.standardizedFileURL
                        || $0.standardizedFileURL == beta.standardizedFileURL
                },
            )
        }
    }

    @Test func `recovery probe target matches VM by normalized ECID without env socket`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try writeLibraryBundle("alpha", ecid: "0x0011223344556677", in: root)
        let beta = try writeLibraryBundle("beta", ecid: "0x00AABBCCDDEEFF00", in: root)
        let library = VPhoneLibrary(root: root)

        let matched = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
            name: nil,
            explicitECID: "aabbccddeeff00",
            in: library,
            environmentUSBSocket: nil,
            hasLiveUSBSocket: { _ in false },
        )
        #expect(matched.vmDir?.standardizedFileURL == beta.standardizedFileURL)
        #expect(matched.ecidText == "aabbccddeeff00")
    }

    @Test func `recovery probe target explicit name overrides environment socket`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vmDir = try writeLibraryBundle("iPadmini", ecid: "0x1122334455667788", in: root)
        let library = VPhoneLibrary(root: root)

        let target = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
            name: "iPadmini",
            explicitECID: nil,
            in: library,
            environmentUSBSocket: "/tmp/other/vphone-usb.sock",
            hasLiveUSBSocket: { _ in false },
        )
        #expect(target.vmDir?.standardizedFileURL == vmDir.standardizedFileURL)
        #expect(target.ecidText == "0x1122334455667788")
    }

    @Test func `recovery probe target throws notFound for unknown explicit name`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try writeLibraryBundle("alpha", ecid: "0x0001", in: root)
        let library = VPhoneLibrary(root: root)

        #expect(throws: VPhoneLibraryError.notFound(name: "missing")) {
            _ = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
                name: "missing",
                explicitECID: nil,
                in: library,
                environmentUSBSocket: nil,
                hasLiveUSBSocket: { _ in false },
            )
        }
    }

    @Test func `recovery probe target rejects duplicate live bundles sharing explicit ECID`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let alpha = try writeLibraryBundle("alpha", ecid: "0x00AABBCCDDEEFF00", in: root)
        let beta = try writeLibraryBundle("beta", ecid: "aabbccddeeff00", in: root)
        let library = VPhoneLibrary(root: root)

        let singleLive = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
            name: nil,
            explicitECID: "0xAABBCCDDEEFF00",
            in: library,
            environmentUSBSocket: nil,
            hasLiveUSBSocket: { $0.standardizedFileURL == beta.standardizedFileURL },
        )
        #expect(singleLive.vmDir?.standardizedFileURL == beta.standardizedFileURL)
        #expect(singleLive.ecidText == "0xAABBCCDDEEFF00")

        #expect(throws: VPhoneRestoreError.ambiguousRecoveryProbe(["alpha", "beta"])) {
            _ = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
                name: nil,
                explicitECID: "0xAABBCCDDEEFF00",
                in: library,
                environmentUSBSocket: nil,
                hasLiveUSBSocket: {
                    $0.standardizedFileURL == alpha.standardizedFileURL
                        || $0.standardizedFileURL == beta.standardizedFileURL
                },
            )
        }
    }

    @Test func `recovery probe target falls back to sole bundle when no socket is live`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sole = try writeLibraryBundle("sole", ecid: "0x0011223344556677", in: root)
        let library = VPhoneLibrary(root: root)

        let target = try VPhoneRestoreOperations.resolveRecoveryProbeTarget(
            name: nil,
            explicitECID: nil,
            in: library,
            environmentUSBSocket: nil,
            hasLiveUSBSocket: { _ in false },
        )
        #expect(target.vmDir?.standardizedFileURL == sole.standardizedFileURL)
        #expect(target.ecidText == "0x0011223344556677")
    }
}
