import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

struct RemoteDiskMachineTests {
    // MARK: - Fixture

    private static let url = "nbd://192.0.2.10:10809/vm-1"

    /// A template's `config.plist`, and a machine folder that holds only the
    /// `MachineState` its caller made from the same template.
    private final class Fixture {
        let root: URL
        let library: VPhoneLibrary
        let resources: VPhoneResources
        let manifest: URL
        var image: (disk: String, mountPoint: URL)?

        var folder: URL { library.url(forName: "vm-1") }
        var state: URL { folder.appendingPathComponent("MachineState") }
        var cache: URL { folder.appendingPathComponent("RemoteDisk.cache") }

        init(mounted: Bool = false) throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            resources = try .romFixture(in: root)
            library = VPhoneLibrary(root: root.appendingPathComponent("machines"))

            let templates = VPhoneLibrary(root: root.appendingPathComponent("templates"))
            let template = try VPhoneBundleOperations.create(
                .init(name: "tpl", cpuCount: 2, memoryMB: 1024, diskSizeGB: 1), in: templates, resources: resources,
            )
            let network = template.manifest.networkConfig.with(
                macAddress: "02:00:00:00:00:01",
                ipv4: .some(.init(address: "192.0.2.20", prefixLength: 24)),
                portForwards: .some([.init(hostPort: 8022, guestPort: 22)]),
            )
            try template.manifest.updating(machineIdentifier: Data([0xEC, 0x1D]), networkConfig: network).write(to: template.configURL)
            manifest = template.configURL

            try fm.createDirectory(at: state, withIntermediateDirectories: true)
            if mounted { try mount() }
            try fillState()
        }

        deinit {
            if let image { _ = try? Self.run("/usr/bin/hdiutil", ["detach", "-force", image.disk]) }
            _ = chmod(state.path, 0o755)
            try? FileManager.default.removeItem(at: root)
        }

        private func mount() throws {
            let file = root.appendingPathComponent("state.dmg").path
            _ = try Self.run("/usr/bin/hdiutil", ["create", "-size", "8m", "-fs", "HFS+", "-volname", "state", "-quiet", file])
            let output = try Self.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-owners", "on", "-mountpoint", state.path, file])
            let disk = try #require(output.split(whereSeparator: \.isWhitespace).first.map(String.init))
            image = (disk, state)
        }

        private func fillState() throws {
            try Data("nvram".utf8).write(to: state.appendingPathComponent("nvram.bin"))
            try Data(repeating: 0x5E, count: 512 * 1024).write(to: state.appendingPathComponent("SEPStorage"))
            try Data("old".utf8).write(to: state.appendingPathComponent("identity.plist"))
            for name in ["PatchPlan.plist", "PatchReceipt.plist"] {
                try Data(name.utf8).write(to: state.appendingPathComponent(name))
            }
            let firmware = state.appendingPathComponent("hv-fw")
            try FileManager.default.createDirectory(at: firmware, withIntermediateDirectories: true)
            for name in ["sptm", "txm", "kernelcache", "devicetree", "trustcache", "sep-firmware", "root_hash"] {
                try Data(name.utf8).write(to: firmware.appendingPathComponent("\(name).img4"))
            }
            let hash = String(repeating: "ab", count: 48)
            try Data("\(hash)\n".utf8).write(to: firmware.appendingPathComponent("boot-manifest-hash.txt"))
            try Data("boot-manifest-hash=\(hash)\nsystem-volume-root-hash=root_hash.img4\n".utf8)
                .write(to: firmware.appendingPathComponent(".staged-manifest"))
        }

        @discardableResult
        func create(epoch: String? = nil, cacheMegabytes: Int? = nil, keepsIdentity: Bool = false) throws -> (bundle: VPhoneBundle, missingRecords: [String]) {
            try VPhoneBundleOperations.createOnRemoteDisk(
                .init(
                    name: "vm-1",
                    disk: RemoteDiskMachineTests.url,
                    options: .init(reconnectTimeoutSeconds: 90, epoch: epoch, cacheMegabytes: cacheMegabytes),
                    manifestSource: manifest,
                    keepsIdentity: keepsIdentity,
                ),
                in: library,
                resources: resources,
            )
        }

        /// The machine folder is gone and the state is on another Mac.
        func moveToAnotherMac() throws {
            for entry in try entries(folder) where entry != "MachineState" {
                try FileManager.default.removeItem(at: folder.appendingPathComponent(entry))
            }
        }

        func update(_ edit: VPhoneRemoteDiskEdit) throws -> VPhoneBundle {
            try VPhoneBundleOperations.updateRemoteDisk(of: "vm-1", in: library, edit: edit)
        }

        func entries(_ url: URL) throws -> Set<String> {
            try Set(FileManager.default.contentsOfDirectory(atPath: url.path))
        }

        private static func run(_ tool: String, _ arguments: [String]) throws -> String {
            let result = try VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: tool), arguments)
            try #require(result.succeeded, "\(tool) \(arguments): \(result.stderr)")
            return result.stdout
        }
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func inode(_ url: URL) throws -> UInt64 {
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return UInt64(info.st_ino)
    }

    // MARK: - Create

    @Test func `completes the folder around the state in place, with a new identity`() throws {
        let fixture = try Fixture()
        let storage = fixture.state.appendingPathComponent("SEPStorage")
        let before = try inode(storage)
        let created = try fixture.create(epoch: "7")
        let manifest = try VPhoneBundle.load(at: fixture.folder).manifest

        #expect(manifest.diskImage == Self.url)
        #expect(manifest.remoteDisk == .init(reconnectTimeoutSeconds: 90, epoch: "7"))
        #expect(manifest.nvramStorage == "MachineState/nvram.bin")
        #expect(manifest.sepStorage == "MachineState/SEPStorage")
        #expect(try manifest.resolve(path: manifest.sepStorage, in: fixture.folder).path == storage.path)
        #expect(manifest.machineIdentifier.isEmpty)
        #expect(manifest.networkConfig.macAddress.isEmpty)
        #expect(manifest.networkConfig.ipv4 == nil)
        #expect(manifest.networkConfig.portForwards == nil)
        #expect(manifest.cpuCount == 2)
        #expect(try inode(storage) == before)
        #expect(!exists(fixture.state.appendingPathComponent("identity.plist")))
        #expect(try fixture.entries(fixture.folder) == [
            "MachineState", "config.plist", "OpenAVB.bin", "OpenSEP.bin", "PatchPlan.plist", "PatchReceipt.plist",
        ])
        #expect(created.missingRecords == ["restore-info.json"])
    }

    @Test func `coordinated OTA restores the remote wrapper and leaves the volume pair to its owner`() throws {
        let fixture = try Fixture()
        let bundle = try fixture.create().bundle
        let receipt = bundle.url.appendingPathComponent("PatchReceipt.plist")
        let state = fixture.state.appendingPathComponent("nvram.bin")
        let source = try Data(contentsOf: receipt)
        let config = try Data(contentsOf: bundle.configURL)
        try VPhoneOTAUpdate.withLock(of: bundle, operationID: "op01") {
            var record = VPhoneOTAUpdate.Record(bundle: bundle, build: "24A446", version: "27.0.1", source: Data())
            try VPhoneOTAUpdate.capture(record, of: bundle)
            #expect(throws: (any Error).self) { try VPhoneOTAUpdate.checkpoint(of: bundle) }
            #expect(throws: VPhoneOTAUpdate.Failure.self) {
                try VPhoneOTAUpdate.checkpoint(of: bundle, externalSnapshot: "ota-pair")
            }
            record.operationID = "op01"
            try VPhoneOTAUpdate.write(record, of: bundle)
            try VPhoneOTAUpdate.checkpoint(of: bundle, externalSnapshot: "ota-pair")
            try VPhoneOTAUpdate.checkpoint(of: bundle, externalSnapshot: "ota-pair")
            #expect(throws: VPhoneOTAUpdate.Failure.self) {
                try VPhoneOTAUpdate.checkpoint(of: bundle, externalSnapshot: "ota-other")
            }
            record = try VPhoneOTAUpdate.read(of: bundle)
            #expect(record.externalSnapshot == true)
            #expect(record.snapshot == "ota-pair")
            #expect(throws: VPhoneOTAUpdate.Failure.self) { try VPhoneOTAUpdate.requireOperation(nil, record: record) }
            #expect(throws: VPhoneOTAUpdate.Failure.self) { try VPhoneOTAUpdate.requireOperation("op02", record: record) }
            try VPhoneOTAUpdate.isolateNetwork(of: bundle)
            let isolatedConfig = try Data(contentsOf: bundle.configURL)
            try Data("target".utf8).write(to: receipt)
            try Data("provider".utf8).write(to: state)

            // Commit refuses a disposable local wrapper, succeeds on the restored remote wrapper,
            // and restores the source network configuration while keeping the remote NBD disk.
            record = try VPhoneOTAUpdate.read(of: bundle)
            record.phase = .completed
            try VPhoneOTAUpdate.write(record, of: bundle)
            let localWrapper = try VPhoneVirtualMachineManifest.load(from: fixture.manifest).updating(
                machineIdentifier: bundle.manifest.machineIdentifier,
                networkConfig: .init(mode: .off, macAddress: bundle.manifest.networkConfig.macAddress)
            )
            try localWrapper.write(to: bundle.configURL)
            #expect(throws: VPhoneOTAUpdate.Failure.self) {
                try VPhoneOTAUpdate.commit(of: try VPhoneBundle.load(at: bundle.url))
            }
            try isolatedConfig.write(to: bundle.configURL)
            try VPhoneOTAUpdate.commit(of: try VPhoneBundle.load(at: bundle.url))
            let committed = try VPhoneBundle.load(at: bundle.url)
            #expect(try VPhoneOTAUpdate.read(of: committed).phase == .committed)
            #expect(committed.manifest.diskImage == Self.url)
            #expect(committed.manifest.networkConfig == bundle.manifest.networkConfig)
            #expect(throws: VPhoneOTAUpdate.Failure.self) {
                try VPhoneOTAUpdate.rollback(of: committed)
            }

            try VPhoneOTAUpdate.rollback(of: committed, discardOnlineWrites: true)
            #expect(try VPhoneOTAUpdate.read(of: bundle).phase == .rolledBack)
            #expect(try Data(contentsOf: bundle.configURL) == config)
            #expect(try Data(contentsOf: receipt) == source)
            #expect(try Data(contentsOf: state) == Data("provider".utf8))
            #expect(!exists(bundle.url.appendingPathComponent("Disk.img")))
        }
    }

    @Test func `boots from the firmware in MachineState and stages nothing`() throws {
        let fixture = try Fixture()
        let bundle = try fixture.create().bundle
        try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle)
        #expect(VPhoneHypervisorBootPlanner.stagedFirmwareDirectory(for: bundle).path == fixture.state.appendingPathComponent("hv-fw").path)
        #expect(!exists(fixture.folder.appendingPathComponent("hv-fw")))
    }

    @Test(arguments: [
        "nvram.bin", "SEPStorage", "hv-fw", "hv-fw/kernelcache.img4", "hv-fw/sep-firmware.img4",
        "hv-fw/root_hash.img4", "hv-fw/boot-manifest-hash.txt", "hv-fw/.staged-manifest",
    ])
    func `an incomplete MachineState stops a create and a start`(missing: String) throws {
        let fixture = try Fixture()
        let file = fixture.state.appendingPathComponent(missing)
        let aside = fixture.root.appendingPathComponent("aside")
        try FileManager.default.moveItem(at: file, to: aside)
        #expect(throws: VPhoneRemoteDiskError.self) { try fixture.create() }
        #expect(try fixture.entries(fixture.folder) == ["MachineState"])

        try FileManager.default.moveItem(at: aside, to: file)
        let bundle = try fixture.create().bundle
        try FileManager.default.removeItem(at: file)
        #expect(throws: VPhoneRemoteDiskError.self) { try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle) }
        #expect(!exists(file))
    }

    @Test func `an empty SEP storage and a linked state directory are refused`() throws {
        let fixture = try Fixture()
        let storage = fixture.state.appendingPathComponent("SEPStorage")
        try Data().write(to: storage)
        #expect(throws: VPhoneRemoteDiskError.unusableStateFile(path: storage.path)) { try fixture.create() }

        let real = fixture.root.appendingPathComponent("elsewhere")
        try FileManager.default.moveItem(at: fixture.state, to: real)
        try FileManager.default.createSymbolicLink(at: fixture.state, withDestinationURL: real)
        #expect(throws: VPhoneRemoteDiskError.missingStateDirectory(path: fixture.state.path)) { try fixture.create() }
    }

    @Test func `only an otherwise empty folder is completed`() throws {
        let fixture = try Fixture()
        let stray = fixture.folder.appendingPathComponent("Disk.img")
        try Data([1]).write(to: stray)
        #expect(throws: VPhoneRemoteDiskError.unexpectedEntries(path: fixture.folder.path, entries: ["Disk.img"])) { try fixture.create() }
        try FileManager.default.removeItem(at: stray)
        try fixture.create()
        #expect(throws: VPhoneLibraryError.alreadyExists(name: "vm-1")) { try fixture.create() }
    }

    @Test func `a failed create leaves the folder as it was`() throws {
        let fixture = try Fixture()
        let identity = fixture.state.appendingPathComponent("identity.plist")
        let nvram = fixture.state.appendingPathComponent("nvram.bin")
        let saved = NVRAMFixture.file(first: "a=1", second: "a=2")
        try saved.write(to: nvram)
        #expect(throws: (any Error).self) {
            try VPhoneBundleOperations.createOnRemoteDisk(
                .init(name: "vm-1", disk: Self.url, options: .init(reconnectTimeoutSeconds: 60), manifestSource: fixture.manifest),
                in: fixture.library,
                resources: VPhoneResources(base: fixture.root.appendingPathComponent("no-roms")),
            )
        }
        #expect(try fixture.entries(fixture.folder) == ["MachineState"])
        #expect(exists(identity))
        #expect(try Data(contentsOf: nvram) == saved)
    }

    // MARK: - Identity

    private struct Identity: Equatable {
        let ecid: UInt64?
        let mac: String

        init(_ bundle: VPhoneBundle) {
            ecid = VPhoneMachineIdentity.ecid(from: bundle.manifest.machineIdentifier)
            mac = bundle.manifest.networkConfig.macAddress
        }
    }

    private func identityFile(_ fixture: Fixture) -> URL {
        fixture.state.appendingPathComponent("identity.plist")
    }

    @Test func `the first start records an identity and later ones keep it`() throws {
        let fixture = try Fixture()
        let created = try fixture.create().bundle
        #expect(!exists(identityFile(fixture)))
        let settled = try VPhoneMachineIdentity.settle(created)
        let identity = Identity(settled)
        #expect(identity.ecid ?? 0 != 0)
        #expect(VPhoneMACAddress(string: identity.mac)?.isUnicast == true)
        let record = try #require(try VPhoneMachineIdentity.load(in: fixture.folder))
        #expect(record.machineIdentifier == settled.manifest.machineIdentifier)
        #expect(record.macAddress == identity.mac)

        let before = try inode(identityFile(fixture))
        #expect(try Identity(VPhoneMachineIdentity.settle(VPhoneBundle.load(at: fixture.folder))) == identity)
        #expect(try inode(identityFile(fixture)) == before)
        #expect(try !fixture.entries(fixture.state).contains { $0.hasPrefix(".identity") })
    }

    @Test func `a machine made again around its state stays the same device`() throws {
        let fixture = try Fixture()
        let identity = try Identity(VPhoneMachineIdentity.settle(fixture.create().bundle))
        let nvram = fixture.state.appendingPathComponent("nvram.bin")
        let saved = NVRAMFixture.file(first: "a=1", second: "a=2")
        try saved.write(to: nvram)
        try fixture.moveToAnotherMac()
        let moved = try fixture.create(keepsIdentity: true).bundle
        #expect(Identity(moved) == identity)
        #expect(try Data(contentsOf: nvram) == saved)
        #expect(moved.manifest.networkConfig.portForwards == nil)
        try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: moved)
        #expect(try Identity(VPhoneMachineIdentity.settle(moved)) == identity)

        // The same state without the option is a new device.
        try fixture.moveToAnotherMac()
        let other = try fixture.create().bundle
        #expect(!exists(identityFile(fixture)))
        #expect(try Identity(VPhoneMachineIdentity.settle(other)) != identity)
        #expect(try Data(contentsOf: nvram) == NVRAMFixture.file(first: nil, second: nil))
    }

    @Test func `an identity to keep must be there and be usable`() throws {
        let fixture = try Fixture()
        let file = identityFile(fixture)
        func refusal() -> VPhoneRemoteDiskError? {
            #expect(throws: VPhoneRemoteDiskError.self) { try fixture.create(keepsIdentity: true) }
        }
        try FileManager.default.removeItem(at: file)
        #expect(refusal() == .missingIdentity(path: file.path))

        let ecid = try VPhoneMachineIdentity.machineIdentifier(ecid: 7)
        let good: [String: Any] = ["format": 1, "machineIdentifier": ecid, "macAddress": "02:00:00:00:00:05"]
        let changes: [(String, Any?)] = [
            ("format", 2), ("machineIdentifier", Data()), ("machineIdentifier", Data([1])), ("machineIdentifier", nil),
            ("machineIdentifier", try VPhoneMachineIdentity.machineIdentifier(ecid: 0)),
            ("macAddress", ""), ("macAddress", "x"), ("macAddress", "01:00:00:00:00:05"), ("macAddress", nil),
        ]
        for (key, value) in changes {
            var bad = good
            bad[key] = value
            #expect((bad as NSDictionary).write(to: file, atomically: true))
            #expect(refusal() == .malformedIdentity(path: file.path), "\(key)=\(String(describing: value))")
        }
        try Data().write(to: file)
        #expect(refusal() == .malformedIdentity(path: file.path))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: fixture.manifest)
        #expect(refusal() == .malformedIdentity(path: file.path))
        #expect(try fixture.entries(fixture.folder) == ["MachineState"])

        try FileManager.default.removeItem(at: file)
        #expect((good as NSDictionary).write(to: file, atomically: true))
        #expect(try Identity(fixture.create(keepsIdentity: true).bundle).ecid == 7)
    }

    @Test func `a first start interrupted anywhere ends with one identity`() throws {
        let fixture = try Fixture()
        let created = try fixture.create().bundle
        let fresh = try Data(contentsOf: created.configURL)

        // Before the record: there is no identity, and none is in config.plist.
        #expect(chmod(fixture.state.path, 0o500) == 0)
        #expect(throws: (any Error).self) { try VPhoneMachineIdentity.settle(created) }
        #expect(chmod(fixture.state.path, 0o755) == 0)
        #expect(try Data(contentsOf: created.configURL) == fresh)
        // While it was being written.
        try Data("half".utf8).write(to: fixture.state.appendingPathComponent(".identity.plist.tmp"))
        #expect(try VPhoneMachineIdentity.load(in: fixture.folder) == nil)

        // After the record, before config.plist.
        #expect(chmod(fixture.folder.path, 0o500) == 0)
        #expect(throws: (any Error).self) { try VPhoneMachineIdentity.settle(created) }
        #expect(chmod(fixture.folder.path, 0o755) == 0)
        #expect(try Data(contentsOf: created.configURL) == fresh)
        let record = try #require(try VPhoneMachineIdentity.load(in: fixture.folder))
        let settled = try VPhoneMachineIdentity.settle(VPhoneBundle.load(at: fixture.folder))
        #expect(settled.manifest.machineIdentifier == record.machineIdentifier)
        #expect(settled.manifest.networkConfig.macAddress == record.macAddress)

        // config.plist lost its last write in a power loss.
        try fresh.write(to: created.configURL)
        #expect(try Identity(VPhoneMachineIdentity.settle(VPhoneBundle.load(at: fixture.folder))) == Identity(settled))
        // Or another Mac takes over at that point.
        try fixture.moveToAnotherMac()
        #expect(try Identity(fixture.create(keepsIdentity: true).bundle) == Identity(settled))
    }

    @Test func `a start refuses the state of another machine`() throws {
        let fixture = try Fixture()
        let settled = try VPhoneMachineIdentity.settle(fixture.create().bundle)
        let manifest = settled.manifest
        let others = try [
            manifest.updating(machineIdentifier: VPhoneMachineIdentity.machineIdentifier(ecid: 1)),
            manifest.updating(networkConfig: manifest.networkConfig.with(macAddress: "02:00:00:00:00:09")),
        ]
        let mismatch = VPhoneRemoteDiskError.identityMismatch(machine: "vm-1", path: identityFile(fixture).path)
        for other in others {
            try other.write(to: settled.configURL)
            let config = try Data(contentsOf: settled.configURL)
            let bundle = try VPhoneBundle.load(at: fixture.folder)
            #expect(throws: mismatch) { try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle) }
            #expect(throws: mismatch) { try VPhoneMachineIdentity.settle(bundle) }
            #expect(try Data(contentsOf: settled.configURL) == config)
        }
        try Data("damaged".utf8).write(to: identityFile(fixture))
        #expect(throws: VPhoneRemoteDiskError.malformedIdentity(path: identityFile(fixture).path)) {
            try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: settled)
        }
    }

    @Test func `the MAC address of a recorded machine is not edited`() throws {
        let fixture = try Fixture()
        let identity = try Identity(VPhoneMachineIdentity.settle(fixture.create().bundle))
        for mac in [VPhoneNetworkEdit.MACChange.automatic, .random, .fixed("02:00:00:00:00:09")] {
            var edit = VPhoneNetworkEdit()
            edit.mac = mac
            #expect(throws: VPhoneRemoteDiskError.fixedIdentity(machine: "vm-1")) {
                try VPhoneBundleOperations.updateConfig(bundleNamed: "vm-1", in: fixture.library, cpuCount: nil, memoryMB: nil, networkEdit: edit)
            }
        }
        let updated = try VPhoneBundleOperations.updateConfig(
            bundleNamed: "vm-1", in: fixture.library, cpuCount: nil, memoryMB: nil, networkMode: .tunnel,
        )
        #expect(Identity(updated) == identity)
    }

    // MARK: - Settings

    @Test(arguments: [
        "nbd://host/export", "nbd://host:1/a/b", "nbd://[2001:db8::1]:10809/x", "nbd://a:1/x,nbd://b:1/x", "nbd://host/a%2Cb",
    ])
    func `accepts an NBD URL`(url: String) throws {
        try VPhoneRemoteDisk.validate(url: url)
    }

    @Test(arguments: [
        "", "Disk.img", "nbds://host/x", "file:///tmp/x", "nbd+unix:///x?socket=/tmp/s", "nbd://host", "nbd://host/", "nbd:///x",
        "nbd://user@host/x", "nbd://host/x?y", "nbd://host/x#y", "nbd://host:0/x", "nbd://host/a b", "nbd://a/x,", "nbd://a/x,nbd://b/x,nbd://c/x",
    ])
    func `refuses any other disk`(url: String) {
        #expect(throws: VPhoneRemoteDiskError.self) { try VPhoneRemoteDisk.validate(url: url) }
    }

    @Test func `refuses settings the engine must not get`() {
        typealias Options = VPhoneVirtualMachineManifest.RemoteDiskOptions
        for options in [
            Options(reconnectTimeoutSeconds: 59), Options(reconnectTimeoutSeconds: 601),
            Options(reconnectTimeoutSeconds: 60, epoch: ""), Options(reconnectTimeoutSeconds: 60, epoch: String(repeating: "e", count: 256)),
            Options(reconnectTimeoutSeconds: 60, epoch: "a\u{0}b"),
            Options(reconnectTimeoutSeconds: 60, cacheMegabytes: 0),
        ] {
            #expect(throws: VPhoneRemoteDiskError.self) { try options.validate() }
        }
    }

    @Test func `a manifest cannot mix a remote disk with a local machine's files`() throws {
        let fixture = try Fixture()
        let bundle = try fixture.create().bundle
        let good = try #require(NSDictionary(contentsOf: bundle.configURL) as? [String: Any])
        for (key, value) in [("diskImage", "Disk.img"), ("diskImage", "file:///etc/hosts"), ("nvramStorage", "nvram.bin"),
                             ("sepStorage", "MachineState/../../SEPStorage"), ("sepStorage", "Other/SEPStorage")]
        {
            var bad = good
            bad[key] = value
            #expect((bad as NSDictionary).write(to: bundle.configURL, atomically: true))
            #expect(throws: VPhoneManifestError.self, "\(key)=\(value)") { try VPhoneBundle.load(at: fixture.folder) }
        }
    }

    @Test func `other edits of config.plist keep the disk`() throws {
        let fixture = try Fixture()
        let disk = try fixture.create(epoch: "7").bundle.manifest.remoteDisk
        let updated = try VPhoneBundleOperations.updateConfig(bundleNamed: "vm-1", in: fixture.library, cpuCount: 4, memoryMB: 2048)
        #expect(updated.manifest.remoteDisk == disk)
        let adopted = try VPhoneBundleOperations.adoptBundledROMs(in: updated, resources: fixture.resources)
        #expect(adopted.manifest.updating(guestDevice: .default).updating(romImages: .default).remoteDisk == disk)
        #expect(adopted.manifest.updating(unlocksAtStartup: true).diskImage == Self.url)
    }

    @Test func `a stop waits for the write-back`() throws {
        let fixture = try Fixture()
        let one = try fixture.create().bundle
        #expect(VPhoneRemoteDisk.stopTimeout(of: one.manifest) == 110)
        let two = try fixture.update(.init(disk: "nbd://192.0.2.10/x,nbd://192.0.2.11/x"))
        #expect(VPhoneRemoteDisk.stopTimeout(of: two.manifest) == 170)
        #expect(VPhoneRemoteDisk.stopTimeout(of: .newVM()) == 20)
    }

    // MARK: - Cache and epoch

    @Test func `the engine gets the disk options, and no epoch when there is none`() throws {
        let fixture = try Fixture()
        guard case let .remote(disk) = try VPhoneMachineDisk(of: fixture.create(cacheMegabytes: 512).bundle) else {
            Issue.record("not a remote disk")
            return
        }
        #expect(disk.url == Self.url)
        #expect(disk.reconnectTimeoutSeconds == 90)
        #expect(disk.cacheFile.path == fixture.cache.path)
        #expect(disk.cacheMegabytes == 512)
        #expect(disk.epoch == nil)
    }

    /// The engine reuses a cache under an equal epoch and never otherwise
    /// (`VPhoneHypervisor/Tests/BlkioTests.c`, `cache_trust` and
    /// `cache_endpoints`), so the epoch it gets must be the caller's alone.
    @Test func `the engine's epoch is the caller's, whatever the URL`() throws {
        let fixture = try Fixture()
        try fixture.create(epoch: "vol/1")
        func engineEpoch(_ edit: VPhoneRemoteDiskEdit) throws -> String? {
            guard case let .remote(disk) = try VPhoneMachineDisk(of: fixture.update(edit)) else { return nil }
            return disk.epoch
        }
        #expect(try engineEpoch(.init(disk: "nbd://192.0.2.10/fresh-name", epoch: "vol/1")) == "vol/1")
        #expect(try engineEpoch(.init(disk: "nbd://192.0.2.11/x,nbd://192.0.2.10/x", epoch: "vol/1")) == "vol/1")
        #expect(try engineEpoch(.init(epoch: "vol/2")) == "vol/2")
    }

    @Test func `only a changed epoch deletes the cache`() throws {
        let fixture = try Fixture()
        try fixture.create(epoch: "1")
        func cacheSurvives(_ edit: VPhoneRemoteDiskEdit) throws -> Bool {
            try Data([1]).write(to: fixture.cache)
            _ = try fixture.update(edit)
            return exists(fixture.cache)
        }
        #expect(try cacheSurvives(.init(reconnectTimeoutSeconds: 120)))
        #expect(try cacheSurvives(.init(disk: Self.url, epoch: "1")))
        #expect(try cacheSurvives(.init(disk: "nbd://192.0.2.11/other-name", epoch: "1")))
        #expect(try !cacheSurvives(.init(epoch: "2")))
        // No epoch given with a disk: the old one described the old disk.
        #expect(try !cacheSurvives(.init(disk: "nbd://192.0.2.12/vm-1")))
        let options = try VPhoneBundle.load(at: fixture.folder).manifest.remoteDisk
        #expect(options == .init(reconnectTimeoutSeconds: 120))
    }

    @Test func `the disk of a running or local machine is not changed`() throws {
        let fixture = try Fixture()
        let bundle = try fixture.create(epoch: "1").bundle
        let edit = VPhoneRemoteDiskEdit(disk: "nbd://192.0.2.11/vm-1")

        let lock = try VPhoneMachineLaunchLock(directory: fixture.folder)
        #expect(throws: VPhoneBundleActivityError.self) { try fixture.update(edit) }
        lock.release()

        // As vphone-hv does for as long as the disk is attached.
        try Data([1]).write(to: fixture.cache)
        let handle = try FileHandle(forReadingFrom: fixture.cache)
        #expect(VPhoneBundleActivity.stateFileHolders(of: bundle).contains(getpid()))
        #expect(throws: VPhoneBundleActivityError.self) { try fixture.update(edit) }
        #expect(throws: VPhoneBundleActivityError.self) { try VPhoneBundleOperations.delete(bundleNamed: "vm-1", in: fixture.library) }
        try handle.close()
        #expect(try VPhoneBundle.load(at: fixture.folder).manifest.diskImage == Self.url)
        #expect(exists(fixture.cache))

        _ = try VPhoneBundleOperations.create(
            .init(name: "local", cpuCount: 1, memoryMB: 1024, diskSizeGB: 1), in: fixture.library, resources: fixture.resources,
        )
        #expect(throws: VPhoneRemoteDiskError.notRemote(machine: "local")) {
            try VPhoneBundleOperations.updateRemoteDisk(of: "local", in: fixture.library, edit: edit)
        }
    }

    // MARK: - Delete

    @Test func `delete removes the folder and its cache`() throws {
        let fixture = try Fixture()
        try fixture.create()
        try Data([1]).write(to: fixture.cache)
        try VPhoneBundleOperations.delete(bundleNamed: "vm-1", in: fixture.library)
        #expect(!exists(fixture.folder))
    }

    @Test func `a mounted MachineState is used in place and never deleted`() throws {
        let fixture = try Fixture(mounted: true)
        try fixture.create()
        #expect(VPhoneMachineState.isMounted(in: fixture.folder))
        let state = try fixture.entries(fixture.state)
        let folder = try fixture.entries(fixture.folder)
        #expect(state.isSuperset(of: ["nvram.bin", "SEPStorage", "hv-fw"]))

        func refusal(_ operation: String) -> VPhoneRemoteDiskError {
            .mountedState(machine: "vm-1", path: fixture.state.path, operation: operation)
        }
        #expect(throws: refusal("delete")) { try VPhoneBundleOperations.delete(bundleNamed: "vm-1", in: fixture.library) }
        #expect(throws: refusal("rename")) { try VPhoneBundleOperations.rename(bundleNamed: "vm-1", to: "vm-2", in: fixture.library) }
        #expect(try fixture.entries(fixture.state) == state)
        #expect(try fixture.entries(fixture.folder) == folder)

        // A volume mounted after the check: what delete calls stops at it.
        _ = removefile(fixture.folder.path, nil, removefile_flags_t(REMOVEFILE_RECURSIVE))
        #expect(try fixture.entries(fixture.state).isSuperset(of: state))
    }

    // MARK: - Local disk only

    @Test func `operations on a disk image refuse, and make none`() throws {
        let fixture = try Fixture()
        let bundle = try fixture.create().bundle
        let local = try VPhoneBundleOperations.create(
            .init(name: "local", cpuCount: 1, memoryMB: 1024, diskSizeGB: 1), in: fixture.library, resources: fixture.resources,
        )
        let before = try fixture.entries(fixture.folder)
        let operations: [(String, () throws -> Void)] = [
            ("snapshot", { try VPhoneMachineSnapshots.create("s", of: bundle) }),
            ("revert", { try VPhoneMachineSnapshots.revert(to: "s", of: bundle) }),
            ("clone", { try VPhoneBundleOperations.clone(bundleNamed: "vm-1", to: "copy", in: fixture.library) }),
            ("rebase", { _ = try VPhoneDiskRebase.plan(bundle, onto: local) }),
            ("rebase onto", { _ = try VPhoneDiskRebase.rebase(local, onto: bundle) }),
            ("OTA", { try VPhoneOTAUpdate.withLock(of: bundle) {} }),
            ("DFU", { try VPhoneBootCommand(config: bundle.configURL, dfu: true).requireDiskSupport(of: bundle) }),
            ("warm snapshot", { try VPhoneBootCommand(config: bundle.configURL, snapshotLoad: "/s").requireDiskSupport(of: bundle) }),
        ]
        for (name, operation) in operations {
            let error = #expect(throws: VPhoneRemoteDiskError.self, "\(name)") { try operation() }
            guard case .needsLocalDisk = error else {
                Issue.record("\(name): \(String(describing: error))")
                continue
            }
        }
        #expect(try fixture.entries(fixture.folder) == before)
        #expect(!exists(fixture.library.url(forName: "copy")))
        #expect(throws: VPhoneManifestError.self) { try bundle.manifest.resolve(path: bundle.manifest.diskImage, in: bundle.url) }
    }

    @Test func `the report names the remote disk`() throws {
        let fixture = try Fixture()
        let report = try VPhoneBundleReport(bundle: fixture.create().bundle)
        #expect(report.remoteDisk == Self.url)
        #expect(report.diskSizeBytes == 0)
    }
}
