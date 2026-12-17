import Foundation
import Testing
@testable import VPhoneCoreKit

struct ManifestTests {
    private func sampleManifest() -> VPhoneVirtualMachineManifest {
        VPhoneVirtualMachineManifest(
            cpuCount: 8,
            memorySize: 8 * 1024 * 1024 * 1024,
            romImages: .init(avpBooter: "AVPBooter.vresearch1.bin", avpSEPBooter: "AVPSEPBooter.vresearch1.bin"),
        )
    }

    @Test func `round trips through plist`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("config.plist")
        try sampleManifest().write(to: url)
        let loaded = try VPhoneVirtualMachineManifest.load(from: url)

        #expect(loaded.cpuCount == 8)
        #expect(loaded.memorySize == 8 * 1024 * 1024 * 1024)
        #expect(loaded.romImages?.avpBooter == "AVPBooter.vresearch1.bin")
    }

    @Test func `updating replaces only given fields`() {
        let updated = sampleManifest().updating(cpuCount: 4, memorySize: nil)
        #expect(updated.cpuCount == 4)
        #expect(updated.memorySize == 8 * 1024 * 1024 * 1024)
        // networkConfig is preserved when not passed.
        #expect(updated.networkConfig.mode == .nat)
    }

    @Test func `old manifests keep the hardware keyboard enabled`() throws {
        let encoder = PropertyListEncoder()
        let data = try encoder.encode(sampleManifest())
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["hardwareKeyboardEnabled"] == nil)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(loaded.usesHardwareKeyboard)
    }

    @Test(arguments: [true, false])
    func `keyboard setting survives plist and unrelated edits`(enabled: Bool) throws {
        let original = sampleManifest().updating(hardwareKeyboardEnabled: enabled)
        let data = try PropertyListEncoder().encode(original)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(loaded.usesHardwareKeyboard == enabled)
        #expect(loaded.hardwareKeyboardEnabled == enabled)
        let edited = loaded.updating(cpuCount: 4, machineIdentifier: Data([1, 2, 3]))
        #expect(edited.usesHardwareKeyboard == enabled)
        #expect(edited.cpuCount == 4)
        #expect(edited.machineIdentifier == Data([1, 2, 3]))
        #expect(edited.diskImage == original.diskImage)
        #expect(edited.networkConfig == original.networkConfig)
        #expect(edited.updating(guestDevice: .default).usesHardwareKeyboard == enabled)
        #expect(edited.updating(hardwareKeyboardEnabled: !enabled).usesHardwareKeyboard == !enabled)
    }

    @Test func `serial HCI is forwarded only for the selected boot and requires hardware Bluetooth`() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.plist")
        let device = "/dev/cu.usbserial-0001"
        var boot = VPhoneBootCommand(config: url, bluetoothSerial: device)
        #expect(boot.bootArguments == ["--config", url.path, "--bluetooth-serial", device])
        #expect(VPhoneBootCommand(config: url).bootArguments == ["--config", url.path])
        try sampleManifest().write(to: url)
        #expect(throws: (any Error).self) { try boot.validate() }
        try sampleManifest().updating(hardwareBluetooth: true).write(to: url)
        try boot.validate()
        boot.dfu = true
        #expect(throws: (any Error).self) { try boot.validate() }
    }

    @Test func `old manifests do not unlock at startup`() throws {
        let data = try PropertyListEncoder().encode(sampleManifest())
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["unlocksAtStartup"] == nil)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(!loaded.unlocksScreenAtStartup)
    }

    @Test(arguments: [true, false])
    func `unlock setting survives plist and unrelated edits`(enabled: Bool) throws {
        let original = sampleManifest().updating(unlocksAtStartup: enabled)
        let data = try PropertyListEncoder().encode(original)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(loaded.unlocksAtStartup == enabled)
        let edited = loaded.updating(cpuCount: 4, hardwareKeyboardEnabled: !enabled)
        #expect(edited.unlocksScreenAtStartup == enabled)
        #expect(edited.updating(guestDevice: .default).unlocksScreenAtStartup == enabled)
        #expect(edited.updating(unlocksAtStartup: !enabled).unlocksScreenAtStartup == !enabled)
    }

    @Test func `old manifests do not share the host location`() throws {
        let data = try PropertyListEncoder().encode(sampleManifest())
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["syncsHostLocation"] == nil)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(!loaded.sharesHostLocation)
    }

    @Test(arguments: [true, false])
    func `host location setting survives plist and unrelated edits`(enabled: Bool) throws {
        let original = sampleManifest().updating(syncsHostLocation: enabled)
        let data = try PropertyListEncoder().encode(original)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(loaded.syncsHostLocation == enabled)
        let edited = loaded.updating(cpuCount: 4, unlocksAtStartup: !enabled)
        #expect(edited.sharesHostLocation == enabled)
        #expect(edited.updating(guestDevice: .default).sharesHostLocation == enabled)
        #expect(edited.updating(syncsHostLocation: !enabled).sharesHostLocation == !enabled)
    }

    @Test func `old manifests do not hold the developer tunnel`() throws {
        let data = try PropertyListEncoder().encode(sampleManifest())
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["holdsDeveloperTunnel"] == nil)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(!loaded.keepsDeveloperTunnelOpen)
    }

    @Test(arguments: [true, false])
    func `developer tunnel setting survives plist and unrelated edits`(enabled: Bool) throws {
        let original = sampleManifest().updating(holdsDeveloperTunnel: enabled)
        let data = try PropertyListEncoder().encode(original)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(loaded.holdsDeveloperTunnel == enabled)
        let edited = loaded.updating(cpuCount: 4, syncsHostLocation: !enabled)
        #expect(edited.keepsDeveloperTunnelOpen == enabled)
        #expect(edited.updating(guestDevice: .default).keepsDeveloperTunnelOpen == enabled)
        #expect(edited.updating(romImages: .default).keepsDeveloperTunnelOpen == enabled)
        #expect(edited.updating(holdsDeveloperTunnel: !enabled).keepsDeveloperTunnelOpen == !enabled)
    }

    @Test func `old manifests leave hardware Bluetooth off`() throws {
        let data = try PropertyListEncoder().encode(sampleManifest())
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["hardwareBluetooth"] == nil)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(!loaded.usesHardwareBluetooth)
    }

    @Test(arguments: [true, false])
    func `hardware Bluetooth setting survives plist and unrelated edits`(enabled: Bool) throws {
        let data = try PropertyListEncoder().encode(sampleManifest().updating(hardwareBluetooth: enabled))
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(loaded.hardwareBluetooth == enabled)
        let edited = loaded.updating(cpuCount: 4, syncsHostLocation: true)
        #expect(edited.usesHardwareBluetooth == enabled)
        #expect(edited.updating(guestDevice: .default).usesHardwareBluetooth == enabled)
        #expect(edited.updating(romImages: .default).usesHardwareBluetooth == enabled)
        #expect(edited.updating(hardwareBluetooth: !enabled).usesHardwareBluetooth == !enabled)
    }

    @Test func `old manifests leave Bluetooth capture off`() throws {
        let data = try PropertyListEncoder().encode(sampleManifest())
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["bluetoothCapture"] == nil)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(!loaded.capturesBluetooth)
    }

    @Test(arguments: [true, false])
    func `Bluetooth capture setting survives plist and unrelated edits`(enabled: Bool) throws {
        let data = try PropertyListEncoder().encode(sampleManifest().updating(bluetoothCapture: enabled))
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(loaded.bluetoothCapture == enabled)
        let edited = loaded.updating(cpuCount: 4, syncsHostLocation: true, hardwareBluetooth: !enabled)
        #expect(edited.capturesBluetooth == enabled)
        #expect(edited.updating(guestDevice: .default).capturesBluetooth == enabled)
        #expect(edited.updating(romImages: .default).capturesBluetooth == enabled)
        #expect(edited.updating(bluetoothCapture: !enabled).capturesBluetooth == !enabled)
    }

    // MARK: - cameraSources

    @Test func `old manifests have no camera sources`() throws {
        let data = try PropertyListEncoder().encode(sampleManifest())
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["cameraSources"] == nil)
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(loaded.cameraSources == nil)
    }

    @Test func `camera sources survive plist and unrelated edits`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sources = [
            VPhoneCameraSource(kind: .systemCamera, cameraDeviceID: "cam-1", rotation: 1, back: true),
            VPhoneCameraSource(kind: .videoFile, videoPath: "/tmp/clip.mov", front: true),
            VPhoneCameraSource(kind: .testPattern),
        ]
        let url = dir.appendingPathComponent("config.plist")
        try sampleManifest().updating(cameraSources: sources).write(to: url)
        let loaded = try VPhoneVirtualMachineManifest.load(from: url)
        #expect(loaded.cameraSources == sources)

        let edited = loaded.updating(cpuCount: 4, syncsHostLocation: true)
        #expect(edited.cameraSources == sources)
        #expect(edited.updating(guestDevice: .default).cameraSources == sources)
        #expect(edited.updating(romImages: .default).cameraSources == sources)

        var rotated = sources
        rotated[0].rotation = 3
        try edited.updating(cameraSources: rotated).write(to: url)
        #expect(try VPhoneVirtualMachineManifest.load(from: url).cameraSources == rotated)

        try edited.updating(cameraSources: []).write(to: url)
        #expect(try VPhoneVirtualMachineManifest.load(from: url).cameraSources == [])
    }

    /// Bad entries are dropped, a bad rotation is 0, and the sides are
    /// normalized; the manifest still loads.
    @Test func `bad camera sources never stop the config loading`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("config.plist")
        try sampleManifest().write(to: url)
        var plist = try #require(PropertyListSerialization.propertyList(
            from: Data(contentsOf: url), format: nil,
        ) as? [String: Any])
        plist["cameraSources"] = [
            ["kind": "hologram", "front": true, "back": true],
            ["kind": "videoFile", "front": true, "back": true],
            ["kind": "videoFile", "videoPath": "", "front": true, "back": false],
            ["kind": "systemCamera", "rotation": 9, "front": false, "back": false],
            ["kind": "testPattern", "front": "yes", "back": false],
            ["kind": "videoFile", "videoPath": "relative.mov", "front": false, "back": false],
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)

        let loaded = try VPhoneVirtualMachineManifest.load(from: url)
        let sources = try #require(loaded.cameraSources)
        #expect(sources.map(\.kind) == [.systemCamera, .videoFile])
        #expect(sources[0].rotation == 0)
        #expect(sources[1].videoPath == "relative.mov")
        #expect(sources.filter(\.front).count == 1)
        #expect(sources.filter(\.back).count == 1)
        #expect(sources[0].front && sources[0].back)

        plist["cameraSources"] = "not a list"
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
        #expect(try VPhoneVirtualMachineManifest.load(from: url).cameraSources == nil)
    }

    @Test func `minimum memory floor survives plist, unrelated edits, and clearing`() throws {
        let floorBytes: UInt64 = 4096 * 1024 * 1024
        let defaultData = try PropertyListEncoder().encode(sampleManifest())
        let defaultPlist = try #require(PropertyListSerialization.propertyList(from: defaultData, format: nil) as? [String: Any])
        #expect(defaultPlist["minimumMemorySize"] == nil)

        let data = try PropertyListEncoder().encode(sampleManifest().updating(minimumMemorySize: .some(floorBytes)))
        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(loaded.minimumMemorySize == floorBytes)
        let edited = loaded.updating(cpuCount: 4, syncsHostLocation: true)
        #expect(edited.minimumMemorySize == floorBytes)
        #expect(edited.updating(guestDevice: .default).minimumMemorySize == floorBytes)
        #expect(edited.updating(romImages: .default).minimumMemorySize == floorBytes)
        #expect(edited.updating(minimumMemorySize: .some(nil)).minimumMemorySize == nil)
    }

    @Test func `balloon watermarks adapt to small and large targets without oscillation`() {
        let mib: UInt64 = 1024 * 1024
        #expect(VPhoneVirtualMachineManifest.minimumAllowedElasticMemorySize == 1536 * mib)

        // Small 2 GiB VM at 1.5 GiB floor: stays stable with ~400-700 MiB free.
        let small = VPhoneBalloonWatermarks(targetGuestMemoryBytes: 1536 * mib, maxMemoryBytes: 2048 * mib)
        #expect(small.criticalThresholdBytes == 192 * mib)
        #expect(small.burstThresholdBytes == 320 * mib)
        #expect(small.reclaimStepBytes == 128 * mib)
        #expect(small.burstStepBytes == 256 * mib)
        #expect(small.settleReclaimThresholdBytes == 576 * mib)

        // Elastic 4 GiB / 2 GiB VM: 700 MiB free at floor neither expands nor oscillates.
        let elastic4G = VPhoneBalloonWatermarks(targetGuestMemoryBytes: 2048 * mib, maxMemoryBytes: 4096 * mib)
        #expect(elastic4G.burstThresholdBytes < 400 * mib)
        #expect(elastic4G.settleReclaimThresholdBytes < 700 * mib)

        // Large 8 GiB target preserves the original verified watermarks.
        let large = VPhoneBalloonWatermarks(targetGuestMemoryBytes: 8192 * mib, maxMemoryBytes: 8192 * mib)
        #expect(large.criticalThresholdBytes == 640 * mib)
        #expect(large.urgentDriftThresholdBytes == 896 * mib)
        #expect(large.burstThresholdBytes == 1152 * mib)
        #expect(large.reclaimStepBytes == 256 * mib)
        #expect(large.burstStepBytes == 512 * mib)
        #expect(large.settleReclaimThresholdBytes == 1664 * mib)

        // Anti-oscillation invariant across all common VM envelopes:
        // reclaiming one step always leaves at least 128 MiB above the burst band.
        for maxMB: UInt64 in [2048, 3072, 4096, 6144, 8192, 16384] {
            for targetMB: UInt64 in [1536, 2048, 3072, 4096, 6144, 8192] where targetMB <= maxMB {
                let w = VPhoneBalloonWatermarks(
                    targetGuestMemoryBytes: targetMB * mib,
                    maxMemoryBytes: maxMB * mib,
                )
                #expect(w.criticalThresholdBytes < w.urgentDriftThresholdBytes)
                #expect(w.urgentDriftThresholdBytes < w.burstThresholdBytes)
                #expect(w.settleReclaimThresholdBytes - w.reclaimStepBytes >= w.burstThresholdBytes + 128 * mib)
                #expect(w.pressureReclaimThresholdBytes - w.pressureStepBytes >= w.burstThresholdBytes + 128 * mib)
            }
        }
    }

    @Test func `guest pressure polling stays off when unballooned and host pressure is normal`() {
        let mib: UInt64 = 1024 * 1024
        let maxMem: UInt64 = 4096 * mib

        // Default unballooned steady state: zero idle VSOCK wakeups.
        #expect(!VPhoneBalloonWatermarks.shouldPollGuestPressure(
            driverReady: true,
            autoMode: true,
            hostPressureActive: false,
            inflatedPages16K: 0,
            targetPFNs: 0,
            minimumFloorBytes: nil,
            memorySizeBytes: maxMem,
        ))

        // Floor equal to max memory is effectively unballooned.
        #expect(!VPhoneBalloonWatermarks.shouldPollGuestPressure(
            driverReady: true,
            autoMode: true,
            hostPressureActive: false,
            inflatedPages16K: 0,
            targetPFNs: 0,
            minimumFloorBytes: maxMem,
            memorySizeBytes: maxMem,
        ))

        // Before DRIVER_OK, never poll even with a floor configured.
        #expect(!VPhoneBalloonWatermarks.shouldPollGuestPressure(
            driverReady: false,
            autoMode: true,
            hostPressureActive: true,
            inflatedPages16K: 0,
            targetPFNs: 524_288,
            minimumFloorBytes: 2048 * mib,
            memorySizeBytes: maxMem,
        ))

        // Host warning/critical pressure wakes polling immediately.
        #expect(VPhoneBalloonWatermarks.shouldPollGuestPressure(
            driverReady: true,
            autoMode: true,
            hostPressureActive: true,
            inflatedPages16K: 0,
            targetPFNs: 0,
            minimumFloorBytes: nil,
            memorySizeBytes: maxMem,
        ))

        // Configured elastic floor below max memory enables polling.
        #expect(VPhoneBalloonWatermarks.shouldPollGuestPressure(
            driverReady: true,
            autoMode: true,
            hostPressureActive: false,
            inflatedPages16K: 0,
            targetPFNs: 0,
            minimumFloorBytes: 2048 * mib,
            memorySizeBytes: maxMem,
        ))

        // Inflated balloon pages keep polling active even in manual mode.
        #expect(VPhoneBalloonWatermarks.shouldPollGuestPressure(
            driverReady: true,
            autoMode: false,
            hostPressureActive: false,
            inflatedPages16K: 1024,
            targetPFNs: 4096,
            minimumFloorBytes: nil,
            memorySizeBytes: maxMem,
        ))

        // Manual mode at full RAM does not poll.
        #expect(!VPhoneBalloonWatermarks.shouldPollGuestPressure(
            driverReady: true,
            autoMode: false,
            hostPressureActive: true,
            inflatedPages16K: 0,
            targetPFNs: 0,
            minimumFloorBytes: 2048 * mib,
            memorySizeBytes: maxMem,
        ))
    }

    @Test func `network config round trips through plist`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let net = VPhoneVirtualMachineManifest.NetworkConfig(mode: .bridged, macAddress: "", bridgeInterface: "en0")
        let url = dir.appendingPathComponent("config.plist")
        try sampleManifest().updating(networkConfig: net).write(to: url)
        let loaded = try VPhoneVirtualMachineManifest.load(from: url)

        #expect(loaded.networkConfig.mode == .bridged)
        #expect(loaded.networkConfig.bridgeInterface == "en0")
    }

    /// Manifests written before bridgeInterface existed omit that key; they must
    /// still decode, with bridgeInterface defaulting to nil.
    @Test func `decodes manifest without bridge interface key`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("config.plist")
        try sampleManifest().write(to: url) // default network → bridgeInterface nil
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("bridgeInterface")) // nil optional is omitted from the plist

        let loaded = try VPhoneVirtualMachineManifest.load(from: url)
        #expect(loaded.networkConfig.bridgeInterface == nil)
    }

    // MARK: - File names

    /// Writes the sample manifest, then sets one file-name field (a top-level
    /// key, or `romImages.<key>`) to `value` in the raw plist.
    private func writeManifest(setting field: String, to value: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("config.plist")
        try sampleManifest().write(to: url)
        var plist = try #require(PropertyListSerialization.propertyList(
            from: Data(contentsOf: url),
            format: nil,
        ) as? [String: Any])
        if field.hasPrefix("romImages.") {
            var roms = try #require(plist["romImages"] as? [String: Any])
            roms[String(field.dropFirst("romImages.".count))] = value
            plist["romImages"] = roms
        } else {
            plist[field] = value
        }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
        return url
    }

    /// An imported config.plist is untrusted: vphone-vm opens the NVRAM
    /// file and attaches the disk read-write, so every file name must stay
    /// directly inside the VM folder.
    @Test(arguments: ["diskImage", "nvramStorage", "sepStorage", "romImages.avpBooter", "romImages.avpSEPBooter"])
    func `file names that leave the bundle fail to load`(field: String) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for value in ["../x", "/abs", "a/b", "..", ".", ""] {
            let url = try writeManifest(setting: field, to: value, in: dir)
            do {
                _ = try VPhoneVirtualMachineManifest.load(from: url)
                Issue.record("\(field) = \"\(value)\" was accepted")
            } catch let error as VPhoneManifestError {
                guard case let .invalidPath(_, reported) = error else {
                    Issue.record("Expected an invalid path error for \(field), got \(error)")
                    continue
                }
                #expect(reported == field)
            }
        }
    }

    @Test func `default file names load`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("config.plist")
        try VPhoneVirtualMachineManifest.newVM().write(to: url)
        let loaded = try VPhoneVirtualMachineManifest.load(from: url)
        #expect(loaded.diskImage == "Disk.img")
        #expect(try loaded.resolve(path: loaded.nvramStorage, in: dir) == dir.appendingPathComponent("nvram.bin"))
        #expect(throws: VPhoneManifestError.self) {
            _ = try loaded.resolve(path: "../nvram.bin", in: dir)
        }
    }

    @Test func `plain file name rule`() {
        #expect(VPhoneVirtualMachineManifest.isPlainFileName("Disk.img"))
        #expect(VPhoneVirtualMachineManifest.isPlainFileName("..hidden"))
        #expect(!VPhoneVirtualMachineManifest.isPlainFileName("a\u{0}b"))
        #expect(!VPhoneVirtualMachineManifest.isPlainFileName(String(repeating: "x", count: 256)))
    }

    /// write(to:) is atomic, so a config.plist that is a symbolic link is
    /// replaced rather than written through.
    @Test func `write replaces a symbolic link`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let outside = dir.appendingPathComponent("outside.txt")
        try Data("keep".utf8).write(to: outside)
        let url = dir.appendingPathComponent("config.plist")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)

        try sampleManifest().write(to: url)
        #expect(try String(contentsOf: outside, encoding: .utf8) == "keep")
        #expect(VPhoneVirtualMachineManifest.fileKind(at: url) == .regularFile)
    }

    // MARK: - intercept / interceptBlockQUIC

    /// Encode `sampleManifest()`, overlay the given `networkConfig` entries,
    /// and return the plist data so a decode can be asserted.
    private func manifestData(networkConfig overrides: [String: Any]) throws -> Data {
        let data = try PropertyListEncoder().encode(sampleManifest())
        var plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        var net = (plist["networkConfig"] as? [String: Any]) ?? [:]
        for (key, value) in overrides { net[key] = value }
        plist["networkConfig"] = net
        return try PropertyListSerialization.data(
            fromPropertyList: plist, format: .binary, options: 0)
    }

    private func decodeManifest(networkConfig overrides: [String: Any]) throws
        -> VPhoneVirtualMachineManifest {
        try PropertyListDecoder().decode(
            VPhoneVirtualMachineManifest.self, from: manifestData(networkConfig: overrides))
    }

    private typealias Cfg = VPhoneVirtualMachineManifest.NetworkConfig

    @Test func `intercept endpoint parses and round-trips`() throws {
        let loaded = try decodeManifest(networkConfig: ["intercept": "127.0.0.1:1080"])
        #expect(loaded.networkConfig.intercept == "127.0.0.1:1080")
        let parsed = try Cfg.parseInterceptEndpoint("127.0.0.1:1080")
        #expect(parsed.host == "127.0.0.1")
        #expect(parsed.port == 1080)
        #expect(parsed.user == nil)
        #expect(parsed.password == nil)

        // Round-trips through encode/decode.
        let data = try PropertyListEncoder().encode(loaded)
        let again = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(again.networkConfig.intercept == "127.0.0.1:1080")
    }

    /// Decode keeps the raw string verbatim; grammar validation is at
    /// config/plan time, not manifest decode.
    @Test func `intercept decodes verbatim without grammar validation`() throws {
        let loaded = try decodeManifest(networkConfig: ["intercept": "not a valid endpoint"])
        #expect(loaded.networkConfig.intercept == "not a valid endpoint")
    }

    @Test func `bracketed IPv6 intercept parses with brackets stripped`() throws {
        let parsed = try Cfg.parseInterceptEndpoint("[::1]:1080")
        #expect(parsed.host == "::1")
        #expect(parsed.port == 1080)
    }

    @Test func `socks5 URL parses credentials`() throws {
        let userOnly = try Cfg.parseInterceptEndpoint("socks5://u@127.0.0.1:1080")
        #expect(userOnly.host == "127.0.0.1")
        #expect(userOnly.port == 1080)
        #expect(userOnly.user == "u")
        #expect(userOnly.password == nil)

        let userPass = try Cfg.parseInterceptEndpoint("socks5://u:p@127.0.0.1:1080")
        #expect(userPass.user == "u")
        #expect(userPass.password == "p")
    }

    /// The three recognised tokens are preserved verbatim for later
    /// substitution: `${vm.name}`/`${vm.id}` as the username, `${env:NAME}`
    /// as the password (its colon would otherwise split the userinfo).
    @Test func `valid intercept tokens are accepted`() throws {
        #expect(try Cfg.parseInterceptEndpoint("socks5://${vm.name}@h:1080").user == "${vm.name}")
        #expect(try Cfg.parseInterceptEndpoint("socks5://${vm.id}@h:1080").user == "${vm.id}")
        #expect(try Cfg.parseInterceptEndpoint("socks5://u:${env:PW}@h:1080").password == "${env:PW}")
    }

    @Test(arguments: [
        "127.0.0.1",        // missing port
        "127.0.0.1:0",      // port out of range
        "127.0.0.1:65536",  // port out of range
        ":1080",            // empty host
        "http://h:1",       // wrong scheme
        "socks5://h:abc",   // non-numeric port
        "socks5://${bogus}@h:1", // unrecognised token
    ])
    func `malformed intercept is rejected by the parser`(value: String) {
        #expect(throws: (any Error).self) { try Cfg.parseInterceptEndpoint(value) }
    }

    /// A literal password never leaks: the reject message redacts it to `***`,
    /// whether or not `URLComponents` parses the value.
    @Test(arguments: ["socks5://u:s3cret@h:abc", "socks5://u:s3cret@:1080"])
    func `a literal password is redacted in the reject message`(value: String) {
        do {
            _ = try Cfg.parseInterceptEndpoint(value)
            Issue.record("expected \(value) to be rejected")
        } catch {
            let message = String(describing: error)
            #expect(message.contains("***"))
            #expect(!message.contains("s3cret"))
        }
    }

    @Test func `non-boolean interceptBlockQUIC is rejected`() throws {
        for bad: Any in ["yes", 1] {
            #expect(throws: DecodingError.self) {
                _ = try decodeManifest(networkConfig: ["interceptBlockQUIC": bad])
            }
        }
    }

    @Test func `interceptBlockQUIC defaults false and round-trips true`() throws {
        #expect(!(try decodeManifest(networkConfig: [:]).networkConfig.blockQUIC))
        let on = try decodeManifest(networkConfig: ["interceptBlockQUIC": true])
        #expect(on.networkConfig.blockQUIC)
        let data = try PropertyListEncoder().encode(on)
        let again = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(again.networkConfig.blockQUIC)
    }

    @Test func `interceptUDP and interceptDNS default off and round-trip`() throws {
        let absent = try decodeManifest(networkConfig: [:]).networkConfig
        #expect(!absent.udp)
        #expect(absent.interceptDNS == nil)
        let on = try decodeManifest(networkConfig: ["interceptUDP": true, "interceptDNS": "1.1.1.1"])
        #expect(on.networkConfig.udp)
        #expect(on.networkConfig.interceptDNS == "1.1.1.1")
        let data = try PropertyListEncoder().encode(on)
        let again = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
        #expect(again.networkConfig.udp)
        #expect(again.networkConfig.interceptDNS == "1.1.1.1")
    }

    @Test func `backend defaults to hypervisor and round-trips through plist and edits`() throws {
        let legacy = sampleManifest()
        #expect(legacy.backend == nil)
        #expect(legacy.effectiveBackend == .hypervisor)

        for choice in VPhoneBackend.allCases {
            let original = sampleManifest().updating(backend: choice)
            let data = try PropertyListEncoder().encode(original)
            let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: data)
            #expect(loaded.backend == choice)
            #expect(loaded.effectiveBackend == choice)
            #expect(loaded.updating(cpuCount: 4).backend == choice)
            #expect(loaded.updating(guestDevice: .default).backend == choice)
            #expect(loaded.updating(romImages: .default).backend == choice)
        }
    }

    @Test func `hypervisor boot planner stages Preboot firmware and builds vphone-hv arguments`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let preboot = root.appendingPathComponent("preboot", isDirectory: true)
        let bundleDir = root.appendingPathComponent("vm", isDirectory: true)
        try FileManager.default.createDirectory(at: preboot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hash = String(repeating: "ab", count: 48)
        let fud = preboot.appendingPathComponent("\(hash)/usr/standalone/firmware/FUD", isDirectory: true)
        let kcDir = preboot.appendingPathComponent("\(hash)/System/Library/Caches/com.apple.kernelcaches", isDirectory: true)
        try FileManager.default.createDirectory(at: fud, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: kcDir, withIntermediateDirectories: true)

        func fakeIMG4(_ fourcc: String) -> Data {
            var data = Data([0x30, 0x20, 0x16, 0x04])
            data.append(contentsOf: "IMG4".utf8)
            data.append(contentsOf: [0x30, 0x14, 0x16, 0x04])
            data.append(contentsOf: "IM4P".utf8)
            data.append(contentsOf: [0x16, 0x04])
            data.append(contentsOf: fourcc.utf8)
            return data
        }

        try fakeIMG4("sptm").write(to: fud.appendingPathComponent("Ap,SecurePageTableMonitor.img4"))
        try fakeIMG4("trxm").write(to: fud.appendingPathComponent("Ap,TrustedExecutionMonitor.img4"))
        try fakeIMG4("krnl").write(to: kcDir.appendingPathComponent("kernelcache"))
        try fakeIMG4("dtre").write(to: preboot.appendingPathComponent("\(hash)/usr/standalone/firmware/devicetree.img4"))
        try fakeIMG4("trst").write(to: fud.appendingPathComponent("StaticTrustCache.img4"))
        try fakeIMG4("sepi").write(to: preboot.appendingPathComponent("\(hash)/usr/standalone/firmware/sep-firmware.img4"))

        let prebootConfined = try VPhoneConfinedDirectory(root: preboot.path)
        let stagedHash = try VPhoneHypervisorBootPlanner.stageFirmware(
            fromPreboot: prebootConfined,
            into: VPhoneHypervisorBootPlanner.firmwareDirectory(in: bundleDir),
        )
        #expect(stagedHash == hash)
        #expect(VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))
        #expect(VPhoneHypervisorBootPlanner.readBootManifestHash(in: bundleDir) == hash)

        let manifest = VPhoneVirtualMachineManifest(
            cpuCount: 8,
            memorySize: 4096 * 1024 * 1024,
            romImages: .init(avpBooter: "OpenAVB.bin", avpSEPBooter: "OpenSEP.bin"),
            backend: .hypervisor,
        )
        try manifest.write(to: bundleDir.appendingPathComponent("config.plist"))
        try Data([0]).write(to: bundleDir.appendingPathComponent("Disk.img"))
        try Data(count: 64).write(to: bundleDir.appendingPathComponent("SEPStorage"))
        try Data([0x01, 0x02]).write(to: bundleDir.appendingPathComponent("OpenSEP.bin"))
        let bundle = VPhoneBundle(url: bundleDir, manifest: manifest)

        let args = try VPhoneHypervisorBootPlanner.arguments(for: bundle)
        #expect(args.contains("--config"))
        #expect(args.contains(bundle.configURL.path))
        #expect(args.contains("--boot-disk"))
        #expect(args.contains("--boot-manifest-hash"))
        #expect(args.contains(hash))
        #expect(args.contains("--sep-storage"))
        #expect(args.contains("--opensep"))
        #expect(args.contains("--vsock-sock"))
        #expect(args.contains("--smp"))
        #expect(args[args.firstIndex(of: "--smp")! + 1] == "4")
        #expect(args[args.firstIndex(of: "--dram-mb")! + 1] == "4096")
        #expect(args[args.firstIndex(of: "--wd")! + 1] == "0")
        #expect(!args.contains("--headless"))
        #expect(!args.contains("--mac"))
        #expect(!args.contains("--net-fd"))
    }

    @Test func `hypervisor boot planner passes headless mac and net-fd`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-hv-flags-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fwDir = VPhoneHypervisorBootPlanner.firmwareDirectory(in: dir)
        try FileManager.default.createDirectory(at: fwDir, withIntermediateDirectories: true)
        let hash = String(repeating: "ab", count: 48)
        try Data((hash + "\n").utf8).write(
            to: fwDir.appendingPathComponent(VPhoneHypervisorBootPlanner.bootManifestHashFileName),
        )
        for name in ["sptm.img4", "txm.img4", "kernelcache.img4", "devicetree.img4", "trustcache.img4"] {
            try Data([0]).write(to: fwDir.appendingPathComponent(name))
        }
        try Data([0]).write(to: dir.appendingPathComponent("Disk.img"))

        let manifest = VPhoneVirtualMachineManifest(
            cpuCount: 4,
            memorySize: 4096 * 1024 * 1024,
            networkConfig: .init(mode: .tunnel, macAddress: "AA:BB:CC:DD:EE:FF"),
            romImages: .init(avpBooter: "OpenAVB.bin", avpSEPBooter: "OpenSEP.bin"),
            backend: .hypervisor,
        )
        let configURL = dir.appendingPathComponent("config.plist")
        try manifest.write(to: configURL)
        let bundle = VPhoneBundle(url: dir, manifest: manifest)
        let boot = VPhoneBootCommand(config: configURL, headless: true, backend: .hypervisor)

        let args = try VPhoneHypervisorBootPlanner.arguments(for: bundle, boot: boot, netFileDescriptor: 7)
        #expect(args.contains("--headless"))
        #expect(args.contains("--mac"))
        #expect(args[args.firstIndex(of: "--mac")! + 1] == "aa:bb:cc:dd:ee:ff")
        #expect(args.contains("--net-fd"))
        #expect(args[args.firstIndex(of: "--net-fd")! + 1] == "7")

        let offManifest = VPhoneVirtualMachineManifest(
            cpuCount: 4,
            memorySize: 4096 * 1024 * 1024,
            networkConfig: .init(mode: .off, macAddress: "aa:bb:cc:dd:ee:ff"),
            romImages: .init(avpBooter: "OpenAVB.bin", avpSEPBooter: "OpenSEP.bin"),
            backend: .hypervisor,
        )
        let offBundle = VPhoneBundle(url: dir, manifest: offManifest)
        let offArgs = try VPhoneHypervisorBootPlanner.arguments(for: offBundle, boot: VPhoneBootCommand(config: configURL, headless: false))
        #expect(!offArgs.contains("--headless"))
        #expect(!offArgs.contains("--mac"))
        #expect(!offArgs.contains("--net-fd"))
    }

    @Test func `userspace network configuration for hypervisor maps off nat and tunnel`() throws {
        #expect(try VPhoneNetworking.userspaceConfiguration(for: .init(mode: .off, macAddress: "")) == nil)

        let natConfig = try #require(
            try VPhoneNetworking.userspaceConfiguration(for: .init(mode: .nat, macAddress: ""), vmName: "phone1"),
        )
        #expect(natConfig.hostAddress == VPhoneUserspaceNetworkConfiguration.default.hostAddress)
        #expect(natConfig.guestAddress == VPhoneUserspaceNetworkConfiguration.default.guestAddress)
        #expect(natConfig.vmName == "phone1")

        let tunnelManifestConfig = VPhoneVirtualMachineManifest.NetworkConfig(
            mode: .tunnel,
            macAddress: "02:11:22:33:44:55",
            ipv4: .init(address: "10.42.0.9", prefixLength: 24, router: "10.42.0.1", dns: ["1.1.1.1"]),
        )
        let tunnelConfig = try #require(
            try VPhoneNetworking.userspaceConfiguration(for: tunnelManifestConfig, vmName: "phone2", vmID: "udid-1"),
        )
        #expect(tunnelConfig.hostAddress == VPhoneIPv4Address(10, 42, 0, 1))
        #expect(tunnelConfig.guestAddress == VPhoneIPv4Address(10, 42, 0, 9))
        #expect(tunnelConfig.dnsServers == [VPhoneIPv4Address(1, 1, 1, 1)])
        #expect(tunnelConfig.vmName == "phone2")
        #expect(tunnelConfig.vmID == "udid-1")
    }

    @Test func `hypervisor boot planner clears stale shadow files and validates staged manifest`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vphone-hv-stale-\(UUID().uuidString)")
        let preboot = root.appendingPathComponent("preboot", isDirectory: true)
        let bundleDir = root.appendingPathComponent("vm", isDirectory: true)
        let fwDir = VPhoneHypervisorBootPlanner.firmwareDirectory(in: bundleDir)
        try FileManager.default.createDirectory(at: preboot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fwDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hash = String(repeating: "cd", count: 48)
        let fud = preboot.appendingPathComponent("\(hash)/usr/standalone/firmware/FUD", isDirectory: true)
        let kcDir = preboot.appendingPathComponent("\(hash)/System/Library/Caches/com.apple.kernelcaches", isDirectory: true)
        try FileManager.default.createDirectory(at: fud, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: kcDir, withIntermediateDirectories: true)

        func fakeIMG4(_ fourcc: String) -> Data {
            var data = Data([0x30, 0x20, 0x16, 0x04])
            data.append(contentsOf: "IMG4".utf8)
            data.append(contentsOf: [0x30, 0x14, 0x16, 0x04])
            data.append(contentsOf: "IM4P".utf8)
            data.append(contentsOf: [0x16, 0x04])
            data.append(contentsOf: fourcc.utf8)
            return data
        }

        try fakeIMG4("sptm").write(to: fud.appendingPathComponent("Ap,SecurePageTableMonitor.img4"))
        try fakeIMG4("trxm").write(to: fud.appendingPathComponent("Ap,TrustedExecutionMonitor.img4"))
        try fakeIMG4("krnl").write(to: kcDir.appendingPathComponent("kernelcache"))
        try fakeIMG4("dtre").write(to: preboot.appendingPathComponent("\(hash)/usr/standalone/firmware/devicetree.img4"))
        try fakeIMG4("trst").write(to: fud.appendingPathComponent("StaticTrustCache.img4"))

        // Plant stale .raw / .im4p shadow files before staging.
        try Data("stale".utf8).write(to: fwDir.appendingPathComponent("kc.raw"))
        try Data("stale".utf8).write(to: fwDir.appendingPathComponent("kc.im4p"))
        try Data("stale".utf8).write(to: fwDir.appendingPathComponent("dt.raw"))

        let prebootConfined = try VPhoneConfinedDirectory(root: preboot.path)
        _ = try VPhoneHypervisorBootPlanner.stageFirmware(fromPreboot: prebootConfined, into: fwDir)

        #expect(!FileManager.default.fileExists(atPath: fwDir.appendingPathComponent("kc.raw").path))
        #expect(!FileManager.default.fileExists(atPath: fwDir.appendingPathComponent("kc.im4p").path))
        #expect(!FileManager.default.fileExists(atPath: fwDir.appendingPathComponent("dt.raw").path))
        #expect(VPhoneHypervisorBootPlanner.readStagedManifestHash(in: bundleDir) == hash)
        #expect(VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))

        // A stale kc.raw shadowing staged kernelcache.img4 invalidates the cache.
        try Data("stale".utf8).write(to: fwDir.appendingPathComponent("kc.raw"))
        #expect(!VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))
        try FileManager.default.removeItem(at: fwDir.appendingPathComponent("kc.raw"))
        #expect(VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))

        // A mismatched .staged-manifest invalidates the cache.
        let otherHash = String(repeating: "ef", count: 48)
        try Data("boot-manifest-hash=\(otherHash)\n".utf8).write(
            to: fwDir.appendingPathComponent(VPhoneHypervisorBootPlanner.stagedManifestFileName),
        )
        #expect(!VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))
    }

    @Test func `hypervisor boot planner rejects pv3-only CLI options and lists unsupported manifest features`() throws {
        let configURL = URL(fileURLWithPath: "/tmp/nonexistent/config.plist")
        let unsupportedBoots: [VPhoneBootCommand] = [
            VPhoneBootCommand(config: configURL, dfu: true, backend: .hypervisor),
            VPhoneBootCommand(config: configURL, apiListen: "127.0.0.1:8765", backend: .hypervisor),
            VPhoneBootCommand(config: configURL, bluetoothSerial: "/dev/cu.usbserial-1", backend: .hypervisor),
            VPhoneBootCommand(config: configURL, kernelDebugPort: 6500, backend: .hypervisor),
            VPhoneBootCommand(config: configURL, installIPA: URL(fileURLWithPath: "/tmp/app.ipa"), backend: .hypervisor),
        ]
        for boot in unsupportedBoots {
            #expect(throws: VPhoneHypervisorBootPlanner.Error.self) {
                try VPhoneHypervisorBootPlanner.validateUnsupportedOptions(boot: boot)
            }
        }
        try VPhoneHypervisorBootPlanner.validateUnsupportedOptions(
            boot: VPhoneBootCommand(config: configURL, headless: true, backend: .hypervisor),
        )

        let manifest = sampleManifest().updating(
            unlocksAtStartup: true,
            syncsHostLocation: true,
            holdsDeveloperTunnel: true,
            hardwareBluetooth: true,
        )
        let features = VPhoneHypervisorBootPlanner.unsupportedManifestFeatures(for: manifest)
        #expect(features == ["--unlock-at-startup", "--sync-host-location", "--developer-tunnel", "--hardware-bluetooth"])
    }
}
