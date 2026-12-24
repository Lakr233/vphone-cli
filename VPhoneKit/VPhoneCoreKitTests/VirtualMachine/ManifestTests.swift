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

    @Test func `bluetooth TCP endpoint parser accepts host port forms and rejects malformed values`() {
        let ipv4 = VPhoneBluetoothTCPEndpoint.parse("127.0.0.1:6402")
        #expect(ipv4 == .init(host: "127.0.0.1", port: 6402))
        #expect(ipv4?.displayAddress == "127.0.0.1:6402")
        #expect(ipv4?.isLoopback == true)

        let localhost = VPhoneBluetoothTCPEndpoint.parse("localhost:1")
        #expect(localhost == .init(host: "localhost", port: 1))
        #expect(localhost?.isLoopback == true)

        let upperLocalhost = VPhoneBluetoothTCPEndpoint.parse("LOCALHOST:06402")
        #expect(upperLocalhost == .init(host: "LOCALHOST", port: 6402))
        #expect(upperLocalhost?.isLoopback == true)

        let trailingDotLocalhost = VPhoneBluetoothTCPEndpoint.parse("localhost.:6402")
        #expect(trailingDotLocalhost == .init(host: "localhost.", port: 6402))
        #expect(trailingDotLocalhost?.isLoopback == true)

        let upperTrailingDotLocalhost = VPhoneBluetoothTCPEndpoint.parse("LOCALHOST.:6402")
        #expect(upperTrailingDotLocalhost == .init(host: "LOCALHOST.", port: 6402))
        #expect(upperTrailingDotLocalhost?.isLoopback == true)

        let ipv6 = VPhoneBluetoothTCPEndpoint.parse("[::1]:6402")
        #expect(ipv6 == .init(host: "::1", port: 6402))
        #expect(ipv6?.displayAddress == "[::1]:6402")
        #expect(ipv6?.isLoopback == true)

        let linkLocal = VPhoneBluetoothTCPEndpoint.parse("[fe80::1%en0]:6402")
        #expect(linkLocal == .init(host: "fe80::1%en0", port: 6402))
        #expect(linkLocal?.displayAddress == "[fe80::1%en0]:6402")
        #expect(linkLocal?.isLoopback == false)

        let linkLocalEscaped = VPhoneBluetoothTCPEndpoint.parse("[fe80::1%25en0]:6402")
        #expect(linkLocalEscaped == .init(host: "fe80::1%en0", port: 6402))
        #expect(linkLocalEscaped?.isLoopback == false)

        let remoteIPv4 = VPhoneBluetoothTCPEndpoint.parse("192.0.2.1:6402")
        #expect(remoteIPv4 == .init(host: "192.0.2.1", port: 6402))
        #expect(remoteIPv4?.isLoopback == false)

        let remoteHost = VPhoneBluetoothTCPEndpoint.parse("hci.example.com:6402")
        #expect(remoteHost == .init(host: "hci.example.com", port: 6402))
        #expect(remoteHost?.isLoopback == false)

        let trailingDotHost = VPhoneBluetoothTCPEndpoint.parse("hci.example.com.:6402")
        #expect(trailingDotHost == .init(host: "hci.example.com.", port: 6402))
        #expect(trailingDotHost?.isLoopback == false)

        let digitLabelHost = VPhoneBluetoothTCPEndpoint.parse("3com.com:6402")
        #expect(digitLabelHost == .init(host: "3com.com", port: 6402))
        #expect(digitLabelHost?.isLoopback == false)

        let overlongHost = (0 ..< 5).map { _ in String(repeating: "a", count: 51) }.joined(separator: ".") + ":6402"
        for invalid in [
            "",
            "6402",
            ":6402",
            "127.0.0.1",
            "127.0.0.1:0",
            "127.0.0.1:65536",
            "localhost:+6402",
            "user@127.0.0.1:6402",
            "127.0.0.1:6402/x",
            "tcp://127.0.0.1:6402",
            " 127.0.0.1:6402",
            "bad%20host:6402",
            "bad%2Fhost:6402",
            "[not-an-ip]:6402",
            "[]:6402",
            "[fe80::1%]:6402",
            "::1:6402",
            "...:6402",
            "-foo:6402",
            "foo-:6402",
            "a..b:6402",
            ".a:6402",
            "a..:6402",
            ".:6402",
            "999.999.999.999:6402",
            "1.2.3:6402",
            "1:6402",
            "127.0.0.1.:6402",
            "1.2.3.4.5:6402",
            String(repeating: "a", count: 64) + ":6402",
            overlongHost,
            "a_b:6402",
        ] {
            #expect(VPhoneBluetoothTCPEndpoint.parse(invalid) == nil, "\(invalid)")
        }
    }

    @Test func `TCP HCI is forwarded only for the selected boot and validates conflicts`() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.plist")
        var boot = VPhoneBootCommand(config: url, bluetoothTCP: "127.0.0.1:6402")
        #expect(boot.bootArguments == ["--config", url.path, "--bluetooth-tcp", "127.0.0.1:6402"])
        try sampleManifest().write(to: url)
        #expect(throws: (any Error).self) { try boot.validate() }
        try sampleManifest().updating(hardwareBluetooth: true).write(to: url)
        try boot.validate()
        boot.dfu = true
        #expect(throws: (any Error).self) { try boot.validate() }
        boot.dfu = false
        boot.bluetoothSerial = "/dev/cu.usbserial-0001"
        #expect(throws: (any Error).self) { try boot.validate() }
        boot.bluetoothSerial = nil
        boot.bluetoothTCP = "127.0.0.1:0"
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

        let net = VPhoneVirtualMachineManifest.NetworkConfig(mode: .tunnel, macAddress: "02:11:22:33:44:55")
        let url = dir.appendingPathComponent("config.plist")
        try sampleManifest().updating(networkConfig: net).write(to: url)
        let loaded = try VPhoneVirtualMachineManifest.load(from: url)

        #expect(loaded.networkConfig.mode == .tunnel)
        #expect(loaded.networkConfig.macAddress == "02:11:22:33:44:55")
    }

    /// A 2.x configuration may still carry the backend it ran on, bridged
    /// networking with its interface, and the nat peers flag. It loads: the
    /// backend and the flags are ignored, bridged becomes nat, and the Apple
    /// ROMs it names stay named until `adoptBundledROMs` replaces them.
    @Test func `decodes a 2.x manifest with a backend and bridged networking`() throws {
        let data = try PropertyListEncoder().encode(sampleManifest())
        var plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        plist["backend"] = "pv3"
        var net = try #require(plist["networkConfig"] as? [String: Any])
        net["mode"] = "bridged"
        net["bridgeInterface"] = "en0"
        net["reachesPeers"] = true
        net["ipv4"] = ["address": "203.0.113.50", "prefixLength": 24, "router": "203.0.113.1", "dns": ["203.0.113.2"]]
        plist["networkConfig"] = net
        let legacy = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)

        let loaded = try PropertyListDecoder().decode(VPhoneVirtualMachineManifest.self, from: legacy)
        #expect(loaded.networkConfig.mode == .nat)
        #expect(loaded.networkConfig.ipv4 == nil, "the LAN address bridged used is dropped")
        #expect(loaded.cpuCount == 8)
        #expect(loaded.romImages?.avpBooter == "AVPBooter.vresearch1.bin")
        #expect(loaded.romImages?.avpSEPBooter == "AVPSEPBooter.vresearch1.bin")

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let rewritten = try #require(String(data: encoder.encode(loaded), encoding: .utf8))
        for key in ["backend", "bridgeInterface", "reachesPeers", "bridged"] {
            #expect(!rewritten.contains(key))
        }
    }

    /// Only a bridged configuration loses its fixed address; nat keeps it.
    @Test func `a nat configuration keeps its fixed address`() throws {
        let loaded = try decodeManifest(networkConfig: [
            "mode": "nat", "macAddress": "",
            "ipv4": ["address": "192.168.127.20", "prefixLength": 24, "router": "192.168.127.1"],
        ])
        #expect(loaded.networkConfig.ipv4?.address == "192.168.127.20")
        #expect(loaded.networkConfig.ipv4?.router == "192.168.127.1")
    }

    @Test func `an unknown network mode still fails to decode`() throws {
        #expect(throws: DecodingError.self) {
            try decodeManifest(networkConfig: ["mode": "vmnet-host"])
        }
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

    @Test func `hypervisor boot planner stages Preboot firmware and exposes stagedFirmwareDirectory`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let preboot = root.appendingPathComponent("preboot", isDirectory: true)
        let bundleDir = root.appendingPathComponent("vm", isDirectory: true)
        try FileManager.default.createDirectory(at: preboot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(
            VPhoneHypervisorBootPlanner.stagedFirmwareDirectory(for: bundleDir)
                == VPhoneHypervisorBootPlanner.firmwareDirectory(in: bundleDir),
        )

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
        let stagedDir = VPhoneHypervisorBootPlanner.stagedFirmwareDirectory(for: bundleDir)
        let stagedHash = try VPhoneHypervisorBootPlanner.stageFirmware(
            fromPreboot: prebootConfined,
            into: stagedDir,
        )
        #expect(stagedHash == hash)
        #expect(VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))
        #expect(VPhoneHypervisorBootPlanner.missingRequiredFirmware(in: stagedDir).isEmpty)
        #expect(VPhoneHypervisorBootPlanner.readBootManifestHash(in: bundleDir) == hash)
    }

    @Test func `boot command forwards its arguments to vphone-hv`() throws {
        let configURL = URL(fileURLWithPath: "/tmp/vm/config.plist")
        let ipaURL = URL(fileURLWithPath: "/tmp/app.ipa")
        let hvBoot = VPhoneBootCommand(
            config: configURL,
            headless: true,
            apiListen: "127.0.0.1:8765",
            bluetoothSerial: "/dev/cu.usbserial-1",
            kernelDebugPort: 6500,
            vphonedBin: "/tmp/custom.vphoned",
            installIPA: ipaURL,
        )
        #expect(hvBoot.bootArguments == [
            "--config", configURL.path,
            "--headless",
            "--api-listen", "127.0.0.1:8765",
            "--bluetooth-serial", "/dev/cu.usbserial-1",
            "--vphoned-bin", "/tmp/custom.vphoned",
            "--kernel-debug-port", "6500",
            "--install-ipa", ipaURL.path,
        ])

        let hvDFUBoot = VPhoneBootCommand(
            config: configURL,
            dfu: true,
        )
        #expect(hvDFUBoot.bootArguments == [
            "--config", configURL.path,
            "--dfu",
        ])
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

        // This Preboot has no root hash: staging records that, and the cache holds.
        _ = try VPhoneHypervisorBootPlanner.stageFirmware(fromPreboot: prebootConfined, into: fwDir)
        let rootHash = fwDir.appendingPathComponent(VPhoneHypervisorBootPlanner.rootHashFileName)
        #expect(!FileManager.default.fileExists(atPath: rootHash.path))
        #expect(VPhoneHypervisorBootPlanner.readStagedManifestValue("system-volume-root-hash", in: bundleDir) == "none")
        #expect(VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))
    }

    @Test func `hypervisor boot planner stages the system volume root hash and restages firmware staged without it`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vphone-hv-roothash-\(UUID().uuidString)")
        let preboot = root.appendingPathComponent("preboot", isDirectory: true)
        let bundleDir = root.appendingPathComponent("vm", isDirectory: true)
        let fwDir = VPhoneHypervisorBootPlanner.firmwareDirectory(in: bundleDir)
        defer { try? FileManager.default.removeItem(at: root) }

        let hash = String(repeating: "ab", count: 48)
        let firmware = preboot.appendingPathComponent("\(hash)/usr/standalone/firmware", isDirectory: true)
        let fud = firmware.appendingPathComponent("FUD", isDirectory: true)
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

        // The layout a restore leaves on Preboot.
        try fakeIMG4("sptm").write(to: fud.appendingPathComponent("Ap,SecurePageTableMonitor.img4"))
        try fakeIMG4("trxm").write(to: fud.appendingPathComponent("Ap,TrustedExecutionMonitor.img4"))
        try fakeIMG4("trst").write(to: fud.appendingPathComponent("StaticTrustCache.img4"))
        try fakeIMG4("krnl").write(to: kcDir.appendingPathComponent("kernelcache"))
        try fakeIMG4("dtre").write(to: firmware.appendingPathComponent("devicetree.img4"))
        try fakeIMG4("isys").write(to: firmware.appendingPathComponent("root_hash.img4"))

        let prebootConfined = try VPhoneConfinedDirectory(root: preboot.path)
        _ = try VPhoneHypervisorBootPlanner.stageFirmware(fromPreboot: prebootConfined, into: fwDir)

        let rootHash = fwDir.appendingPathComponent(VPhoneHypervisorBootPlanner.rootHashFileName)
        #expect(try Data(contentsOf: rootHash) == fakeIMG4("isys"))
        #expect(VPhoneHypervisorBootPlanner.readStagedManifestValue("system-volume-root-hash", in: bundleDir) == "root_hash.img4")
        #expect(VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))

        // The staged root hash gone: stage again.
        try FileManager.default.removeItem(at: rootHash)
        #expect(!VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))

        // Firmware staged before the root hash was (3.1.0): the manifest has no
        // root hash line, so it is staged again.
        _ = try VPhoneHypervisorBootPlanner.stageFirmware(fromPreboot: prebootConfined, into: fwDir)
        #expect(VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))
        try FileManager.default.removeItem(at: rootHash)
        try Data("boot-manifest-hash=\(hash)\n".utf8).write(
            to: fwDir.appendingPathComponent(VPhoneHypervisorBootPlanner.stagedManifestFileName),
        )
        #expect(VPhoneHypervisorBootPlanner.readStagedManifestHash(in: bundleDir) == hash)
        #expect(!VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))

        // A shadow `.im4p` of the root hash would win over the staged `.img4`
        // in `vphone-hv`; staging removes it.
        try Data("stale".utf8).write(to: fwDir.appendingPathComponent("root_hash.im4p"))
        _ = try VPhoneHypervisorBootPlanner.stageFirmware(fromPreboot: prebootConfined, into: fwDir)
        #expect(!FileManager.default.fileExists(atPath: fwDir.appendingPathComponent("root_hash.im4p").path))
        #expect(VPhoneHypervisorBootPlanner.hasStagedFirmware(in: bundleDir))
    }
}
