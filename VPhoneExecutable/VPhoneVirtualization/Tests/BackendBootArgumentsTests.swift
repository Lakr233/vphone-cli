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

struct VPhoneIPv4Address {
    let raw: UInt32
}

enum VPhoneNetworkPlan {
    struct HostLink {
        let port: UInt16
        let macAddress: VPhoneIPv4Address
        let serverAddress: VPhoneIPv4Address
        let prefixLength: Int
    }
}

/// `BootArgumentsTests` covers the real `bootArguments`; here its answer is given.
enum VPhoneHypervisorBootPlanner {
    nonisolated(unsafe) static var arguments: String?

    static func bootArguments(for _: VPhoneBundle, isDFU: Bool) -> String? { isDFU ? nil : arguments }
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
        var screenRefreshRate = 60
        let memorySize: UInt64 = 1 << 30
        let kernelDebugPort: Int? = nil
        let headless = false, hasInternalBattery = true
        let snapshotLoadDir: String? = nil
        var enablePhysRW = false
    }
}

// MARK: - The recording session

nonisolated(unsafe) private var recorded: String?
nonisolated(unsafe) private var recordedRefreshRate: UInt32 = 0
nonisolated(unsafe) private var recordedShaderCachePath: String?
nonisolated(unsafe) private var recordedEnablePhysRW = false

@_cdecl("vphone_hv_session_create")
func recordConfiguration(
    _ configuration: UnsafePointer<vphone_hv_config_t>, _: UnsafeMutablePointer<CChar>?, _: Int,
) -> OpaquePointer? {
    recorded = configuration.pointee.boot_args.map { String(cString: $0) }
    recordedRefreshRate = configuration.pointee.screen_refresh_hz
    recordedShaderCachePath = configuration.pointee.shader_cache_path.map { String(cString: $0) }
    recordedEnablePhysRW = configuration.pointee.enable_phys_rw
    return nil
}

/// The kernel arguments, refresh rate, and shader cache path of a machine have
/// to reach the C session, and absent values have to leave them NULL.
@main
enum BackendBootArgumentsTests {
    static func main() {
        let local = VPhoneMachineDisk.image(URL(fileURLWithPath: "/nonexistent/Disk.img"))
        let remote = VPhoneMachineDisk.remote(.init(
            url: "nbd://host/disk", reconnectTimeoutSeconds: 1, cacheFile: URL(fileURLWithPath: "/nonexistent/cache"),
            cacheMegabytes: 64, epoch: nil,
        ))
        check(
            "local disk", disk: local, shaderCachePath: "/tmp/com.apple.paravirtualizedgraphics-1",
            planned: "if_attach_nx=0x3", expected: "if_attach_nx=0x3",
            expectedShaderCachePath: "/tmp/com.apple.paravirtualizedgraphics-1",
        )
        check(
            "remote disk", disk: remote, refreshRate: 120, shaderCachePath: "",
            planned: "if_attach_nx=0x3", expected: "if_attach_nx=0x3", expectedShaderCachePath: nil,
        )
        check("nothing needed", disk: local, planned: nil, expected: nil, expectedShaderCachePath: nil)
        check(
            "DFU", disk: local, isDFU: true, shaderCachePath: "/tmp/com.apple.paravirtualizedgraphics-1",
            planned: "if_attach_nx=0x3", expected: nil, expectedShaderCachePath: nil,
        )
        check(
            "phyrw enabled", disk: local, enablePhysRW: true,
            planned: nil, expected: nil, expectedShaderCachePath: nil, expectedEnablePhysRW: true,
        )
        print("backend boot arguments, refresh rate, shader cache and phyrw: 5 cases passed")
    }

    static func check(
        _ name: String, disk: VPhoneMachineDisk, isDFU: Bool = false, refreshRate: Int = 60,
        shaderCachePath: String? = nil, enablePhysRW: Bool = false,
        planned: String?, expected: String?, expectedShaderCachePath: String?,
        expectedEnablePhysRW: Bool = false,
    ) {
        VPhoneHypervisorBootPlanner.arguments = planned
        recorded = "never created"
        recordedRefreshRate = 0
        recordedShaderCachePath = "never created"
        recordedEnablePhysRW = !expectedEnablePhysRW
        _ = try? VPhoneHypervisorBackend(
            options: .init(disk: disk, isDFU: isDFU, screenRefreshRate: refreshRate, enablePhysRW: enablePhysRW),
            manifest: .init(), netFD: nil, macAddress: nil, ecid: 1,
            controlSockPath: "", cameraSockPath: "", usbSockPath: "", usbmuxdSockPath: "",
            balloonEnabled: false, balloonFloorBytes: 0, shaderCachePath: shaderCachePath, headless: true,
            onExit: { _, _ in },
        )
        guard recorded == expected else {
            FileHandle.standardError.write(Data("FAIL \(name): \(recorded ?? "NULL")\n".utf8))
            exit(1)
        }
        guard recordedRefreshRate == refreshRate else {
            FileHandle.standardError.write(Data("FAIL \(name): expected \(refreshRate) Hz, got \(recordedRefreshRate) Hz\n".utf8))
            exit(1)
        }
        guard recordedShaderCachePath == expectedShaderCachePath else {
            FileHandle.standardError.write(
                Data("FAIL \(name): expected shaderCachePath \(expectedShaderCachePath ?? "NULL"), got \(recordedShaderCachePath ?? "NULL")\n".utf8),
            )
            exit(1)
        }
        guard recordedEnablePhysRW == expectedEnablePhysRW else {
            FileHandle.standardError.write(
                Data("FAIL \(name): expected enable_phys_rw \(expectedEnablePhysRW), got \(recordedEnablePhysRW)\n".utf8),
            )
            exit(1)
        }
    }
}
