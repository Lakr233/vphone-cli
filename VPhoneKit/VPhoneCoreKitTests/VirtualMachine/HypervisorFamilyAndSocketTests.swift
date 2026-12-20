import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

@Suite("Hypervisor guest families and VirtualUSB sockets")
struct HypervisorFamilyAndSocketTests {
    // MARK: - All 7 Guest Families on Hypervisor

    @Test func `all seven guest families resolve screen, PPI, balloon eligibility, and sockets on hypervisor`() throws {
        // Guard against adding a new Family without updating this matrix.
        #expect(VPhoneGuestDevice.Family.allCases.count == 7)

        struct Case {
            let family: VPhoneGuestDevice.Family
            let device: VPhoneGuestDevice
            let expectedWidth: Int
            let expectedHeight: Int
            let expectedPPI: Int
            let expectedScale: Double
            let expectedBalloon: Bool
            let expectedBattery: Bool
            let expectedLowPowerSync: Bool
            let expectedVphoned: String
        }

        let matrix: [Case] = [
            Case(
                family: .iPhone, device: .iPhone17_3,
                expectedWidth: 1179, expectedHeight: 2556, expectedPPI: 460, expectedScale: 3.0,
                expectedBalloon: true, expectedBattery: true, expectedLowPowerSync: true, expectedVphoned: "vphoned",
            ),
            Case(
                family: .iPad, device: .iPad16_1,
                expectedWidth: 1488, expectedHeight: 2266, expectedPPI: 326, expectedScale: 2.0,
                expectedBalloon: true, expectedBattery: true, expectedLowPowerSync: true, expectedVphoned: "vphoned",
            ),
            Case(
                family: .appleTV, device: .appleTV5_3,
                expectedWidth: 1920, expectedHeight: 1080, expectedPPI: 72, expectedScale: 1.0,
                expectedBalloon: false, expectedBattery: false, expectedLowPowerSync: false, expectedVphoned: "vphoned-tvos",
            ),
            Case(
                family: .homePod, device: .audioAccessory5_1,
                expectedWidth: 320, expectedHeight: 320, expectedPPI: 72, expectedScale: 1.0,
                expectedBalloon: false, expectedBattery: false, expectedLowPowerSync: false, expectedVphoned: "vphoned-tvos",
            ),
            Case(
                family: .homeView, device: .homeAccessory17_1,
                expectedWidth: 1088, expectedHeight: 1088, expectedPPI: 264, expectedScale: 2.0,
                expectedBalloon: false, expectedBattery: false, expectedLowPowerSync: false, expectedVphoned: "vphoned-tvos",
            ),
            Case(
                family: .watch, device: .watch7_18,
                expectedWidth: 416, expectedHeight: 496, expectedPPI: 326, expectedScale: 2.0,
                expectedBalloon: false, expectedBattery: true, expectedLowPowerSync: false, expectedVphoned: "vphoned-watchos",
            ),
            Case(
                family: .vision, device: .realityDevice14_1,
                expectedWidth: 1280, expectedHeight: 720, expectedPPI: 72, expectedScale: 1.0,
                expectedBalloon: false, expectedBattery: true, expectedLowPowerSync: false, expectedVphoned: "vphoned-visionos",
            ),
        ]

        #expect(Set(matrix.map(\.family)) == Set(VPhoneGuestDevice.Family.allCases))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-hv-families-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for entry in matrix {
            #expect(entry.device.family == entry.family)
            #expect(entry.family.supportsVirtioMemoryBalloon == entry.expectedBalloon)
            #expect(entry.device.supportsVirtioMemoryBalloon == entry.expectedBalloon)
            #expect(entry.family.hasInternalBattery == entry.expectedBattery)
            #expect(entry.device.hasInternalBattery == entry.expectedBattery)
            #expect(entry.family.supportsLowPowerModeSync == entry.expectedLowPowerSync)
            #expect(entry.device.supportsLowPowerModeSync == entry.expectedLowPowerSync)
            #expect(VPhoneResources.vphonedName(for: entry.family) == entry.expectedVphoned)

            let manifest = VPhoneVirtualMachineManifest
                .newVM(cpuCount: 4, memoryMB: 4096)
                .updating(guestDevice: entry.device)

            let vmDir = root.appendingPathComponent(entry.family.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
            let configURL = vmDir.appendingPathComponent("config.plist")
            try manifest.write(to: configURL)

            let loaded = try VPhoneVirtualMachineManifest.load(from: configURL)
            #expect(loaded.guestDevice == entry.device)
            #expect(loaded.guestDevice.family == entry.family)
            #expect(loaded.guestDevice.supportsVirtioMemoryBalloon == entry.expectedBalloon)
            #expect(loaded.screenConfig.width == entry.expectedWidth)
            #expect(loaded.screenConfig.height == entry.expectedHeight)
            #expect(loaded.screenConfig.pixelsPerInch == entry.expectedPPI)
            #expect(loaded.screenConfig.scale == entry.expectedScale)

            #expect(VPhoneHypervisorBootPlanner.usbSocketURL(in: vmDir).path == vmDir.appendingPathComponent("vphone-usb.sock").path)
            #expect(VPhoneHypervisorBootPlanner.usbmuxdSocketURL(in: vmDir).path == vmDir.appendingPathComponent("vphone-usbmuxd.sock").path)
            #expect(VPhoneHypervisorBootPlanner.vsockSocketURL(in: vmDir).path == vmDir.appendingPathComponent("vphone-vsock.sock").path)
            #expect(VPhoneHypervisorBootPlanner.cameraSocketURL(in: vmDir).path == vmDir.appendingPathComponent("vphone-camera.sock").path)
        }
    }

    @Test func `non-iOS variants (Apple TV 4K and foldable iPhone Duo) preserve exact screen geometry on hypervisor`() throws {
        let tv4k = VPhoneVirtualMachineManifest.newVM().updating(guestDevice: .appleTV14_1)
        #expect(tv4k.screenConfig == .init(width: 3840, height: 2160, pixelsPerInch: 144, scale: 2.0))
        #expect(!tv4k.guestDevice.supportsVirtioMemoryBalloon)

        let duo = VPhoneVirtualMachineManifest.newVM().updating(guestDevice: .iPhone19_4)
        #expect(duo.screenConfig == .init(width: 1398, height: 2034, pixelsPerInch: 460, scale: 3.0))
        #expect(duo.guestDevice.supportsVirtioMemoryBalloon)
    }

    @Test func `stageVphoned stages matching daemon binary for all seven guest families on hypervisor`() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-stage-all-\(UUID().uuidString)", isDirectory: true)
        let guestResources = root.appendingPathComponent("guest-resources", isDirectory: true)
        try FileManager.default.createDirectory(at: guestResources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let payloads: [String: Data] = [
            "vphoned": Data("ios".utf8),
            "vphoned-tvos": Data("tvos".utf8),
            "vphoned-watchos": Data("watchos".utf8),
            "vphoned-visionos": Data("visionos".utf8),
        ]
        for (name, bytes) in payloads {
            try bytes.write(to: guestResources.appendingPathComponent(name))
        }

        let resources = VPhoneResources(base: root)
        let layout = VPhoneLaunchLayout(resources: resources)
        let devices: [(VPhoneGuestDevice, String)] = [
            (.iPhone17_3, "vphoned"),
            (.iPad16_1, "vphoned"),
            (.appleTV5_3, "vphoned-tvos"),
            (.audioAccessory5_1, "vphoned-tvos"),
            (.homeAccessory17_1, "vphoned-tvos"),
            (.watch7_18, "vphoned-watchos"),
            (.realityDevice14_1, "vphoned-visionos"),
        ]

        for (device, expectedName) in devices {
            let vmDir = root.appendingPathComponent(device.productType, isDirectory: true)
            try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
            let manifest = VPhoneVirtualMachineManifest.newVM().updating(guestDevice: device)
            let bundle = VPhoneBundle(url: vmDir, manifest: manifest)
            #expect(try layout.stageVphoned(into: bundle) == true)
            let staged = try Data(contentsOf: vmDir.appendingPathComponent(".vphoned.signed"))
            #expect(staged == payloads[expectedName])
        }
    }

    // MARK: - VirtualUSB & usbmuxd Socket Derivation and Liveness

    @Test func `hypervisor boot planner derives canonical USB and usbmuxd socket paths and environment names`() {
        let vmDir = URL(fileURLWithPath: "/tmp/example-vm", isDirectory: true)
        #expect(VPhoneHypervisorBootPlanner.usbSocketEnvironmentVariable == "VPHONE_USB_SOCKET")
        #expect(VPhoneHypervisorBootPlanner.usbmuxdSocketEnvironmentVariable == "USBMUXD_SOCKET_ADDRESS")
        #expect(VPhoneHypervisorBootPlanner.usbSocketURL(in: vmDir).path == "/tmp/example-vm/vphone-usb.sock")
        #expect(VPhoneHypervisorBootPlanner.usbmuxdSocketURL(in: vmDir).path == "/tmp/example-vm/vphone-usbmuxd.sock")
        #expect(
            VPhoneHypervisorBootPlanner.usbmuxdSocketAddress(in: vmDir)
                == "UNIX:/tmp/example-vm/vphone-usbmuxd.sock",
        )
        #expect(
            VPhoneHypervisorBootPlanner.usbmuxdEnvironmentAssignment(in: vmDir)
                == "USBMUXD_SOCKET_ADDRESS=UNIX:/tmp/example-vm/vphone-usbmuxd.sock",
        )
    }

    @Test func `hypervisor boot command supports dfu mode without rejection`() throws {
        let vmDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-hv-dfu-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: vmDir) }

        let configURL = vmDir.appendingPathComponent("config.plist")
        try VPhoneVirtualMachineManifest.newVM().write(to: configURL)

        var boot = VPhoneBootCommand(config: configURL, dfu: true)
        #expect(boot.noGraphics)
        #expect(boot.bootArguments == ["--config", configURL.path, "--dfu"])
        try boot.validate()
    }

    @Test func `live USB and usbmuxd socket probes distinguish listening sockets from missing or stale files`() throws {
        // Keep path short so sockaddr_un.sun_path accepts direct bind in the test.
        let vmDir = URL(fileURLWithPath: "/tmp/vp-sock-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: vmDir) }

        #expect(VPhoneHypervisorBootPlanner.liveUSBSocketURL(in: vmDir) == nil)
        #expect(VPhoneHypervisorBootPlanner.liveUSBMuxdSocketURL(in: vmDir) == nil)

        let usbPath = VPhoneHypervisorBootPlanner.usbSocketURL(in: vmDir).path
        let muxPath = VPhoneHypervisorBootPlanner.usbmuxdSocketURL(in: vmDir).path

        let usbFD = try bindListeningUnixSocket(at: usbPath)
        let muxFD = try bindListeningUnixSocket(at: muxPath)

        #expect(VPhoneHypervisorBootPlanner.liveUSBSocketURL(in: vmDir)?.path == usbPath)
        #expect(VPhoneHypervisorBootPlanner.liveUSBMuxdSocketURL(in: vmDir)?.path == muxPath)

        // Closing the listeners leaves stale socket entries on disk; probes must ignore them.
        close(usbFD)
        close(muxFD)
        #expect(FileManager.default.fileExists(atPath: usbPath))
        #expect(FileManager.default.fileExists(atPath: muxPath))
        #expect(VPhoneHypervisorBootPlanner.liveUSBSocketURL(in: vmDir) == nil)
        #expect(VPhoneHypervisorBootPlanner.liveUSBMuxdSocketURL(in: vmDir) == nil)
    }

    private func bindListeningUnixSocket(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        try #require(bytes.count <= MemoryLayout.size(ofValue: addr.sun_path))
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() {
                buf[i] = UInt8(bitPattern: b)
            }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 4) == 0 else {
            close(fd)
            Issue.record("Failed to bind/listen on \(path): errno=\(errno)")
            throw POSIXError(.EIO)
        }
        return fd
    }
}
