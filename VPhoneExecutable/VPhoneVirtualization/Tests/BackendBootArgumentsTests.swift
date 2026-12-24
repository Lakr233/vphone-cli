import Foundation
import VPhoneHypervisorEmbed

// MARK: - Stand-ins for VPhoneCoreKit

struct VPhoneVirtualMachineManifest {
    let usesHardwareKeyboard = true
}

struct VPhoneBundle {
    let url: URL
    let manifest: VPhoneVirtualMachineManifest
}

enum VPhoneMachineDisk {
    struct Remote {
        let url: String
        let reconnectTimeoutSeconds: UInt32
        let cacheFile: URL
        let cacheMegabytes: UInt32
        let epoch: String?
    }

    case image(URL)
    case remote(Remote)
    var isRemote: Bool { if case .remote = self { true } else { false } }
}

/// `BootArgumentsTests` covers the real rules; here their answers are given.
enum VPhoneHypervisorBootPlanner {
    nonisolated(unsafe) static var arguments: String?
    nonisolated(unsafe) static var preloads = false

    static func bootArguments(for _: VPhoneBundle, isDFU: Bool) -> String? { isDFU ? nil : arguments }
    static func preloadsSEPFirmware(for _: VPhoneBundle, isDFU: Bool) -> Bool { !isDFU && preloads }
    static func stagedFirmwareDirectory(for bundle: VPhoneBundle) -> URL { bundle.url }
    static func stageFirmwareIfNeeded(for _: VPhoneBundle) throws {}
    static func resolveOpenAVB(for _: VPhoneBundle) -> URL? { nil }
    static func resolveOpenSEP(for _: VPhoneBundle) -> URL? { nil }
}

enum VPhoneVirtualMachine {
    struct Options {
        let configURL = URL(fileURLWithPath: "/nonexistent/config.plist")
        let nvramURL = URL(fileURLWithPath: "/nonexistent/nvram.bin")
        let sepStorageURL = URL(fileURLWithPath: "/nonexistent/SEPStorage")
        let disk: VPhoneMachineDisk
        let isDFU: Bool
        let cpuCount = 2, screenWidth = 1, screenHeight = 1, screenPPI = 1
        let screenScale = 1.0
        let memorySize: UInt64 = 1 << 30
        let kernelDebugPort: Int? = nil
        let headless = false, hasInternalBattery = true
        let snapshotLoadDir: String? = nil
    }
}

// MARK: - The recording session

nonisolated(unsafe) private var recorded: String?
nonisolated(unsafe) private var recordedPreload = false

@_cdecl("vphone_hv_session_create")
func recordConfiguration(
    _ configuration: UnsafePointer<vphone_hv_config_t>, _: UnsafeMutablePointer<CChar>?, _: Int,
) -> OpaquePointer? {
    recorded = configuration.pointee.boot_args.map { String(cString: $0) }
    recordedPreload = configuration.pointee.preload_sep_firmware
    return nil
}

/// The kernel arguments of a machine have to reach the C session, and a machine
/// that needs none has to leave them NULL. The same goes for the SEP firmware.
@main
enum BackendBootArgumentsTests {
    static func main() {
        let local = VPhoneMachineDisk.image(URL(fileURLWithPath: "/nonexistent/Disk.img"))
        let remote = VPhoneMachineDisk.remote(.init(
            url: "nbd://host/disk", reconnectTimeoutSeconds: 1, cacheFile: URL(fileURLWithPath: "/nonexistent/cache"),
            cacheMegabytes: 64, epoch: nil,
        ))
        check("local disk", disk: local, planned: "if_attach_nx=0x3", expected: "if_attach_nx=0x3")
        check("remote disk", disk: remote, planned: "if_attach_nx=0x3", expected: "if_attach_nx=0x3")
        check("nothing needed", disk: local, planned: nil, expected: nil)
        check("DFU", disk: local, isDFU: true, planned: "if_attach_nx=0x3", expected: nil)
        check("SEP firmware", disk: local, planned: "if_attach_nx=0x3", expected: "if_attach_nx=0x3", preloads: true)
        check("SEP firmware in DFU", disk: local, isDFU: true, planned: nil, expected: nil, preloads: true)
        print("backend boot arguments: 6 checks passed")
    }

    static func check(
        _ name: String, disk: VPhoneMachineDisk, isDFU: Bool = false, planned: String?, expected: String?,
        preloads: Bool = false,
    ) {
        VPhoneHypervisorBootPlanner.arguments = planned
        VPhoneHypervisorBootPlanner.preloads = preloads
        recorded = "never created"
        recordedPreload = !preloads
        _ = try? VPhoneHypervisorBackend(
            options: .init(disk: disk, isDFU: isDFU), manifest: .init(), netFD: nil, macAddress: nil, ecid: 1,
            controlSockPath: "", cameraSockPath: "", usbSockPath: "", usbmuxdSockPath: "",
            balloonEnabled: false, balloonFloorBytes: 0, headless: true, onExit: { _, _ in },
        )
        guard recorded == expected, recordedPreload == (preloads && !isDFU) else {
            FileHandle.standardError.write(Data("FAIL \(name): \(recorded ?? "NULL"), preload \(recordedPreload)\n".utf8))
            exit(1)
        }
    }
}
