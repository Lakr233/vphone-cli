import Darwin
import Foundation

/// Starts the store bundle's `vphone-vmnet-relay` as root for one machine.
enum VPhoneLaunchpadHelperBridgedRelay {
    static func start(
        bundleVersion: String,
        machineName: String,
        libraryRoot: String,
        interface: String,
        callerUID: uid_t,
    ) throws {
        guard VPhoneLaunchpadNames.isCompatibleBundleVersion(bundleVersion) else {
            throw VPhoneLaunchpadHelperError("VPhone.bundle \(bundleVersion) is not supported. Use \(VPhoneLaunchpadNames.supportedBundleVersions).")
        }
        guard let receipt = VPhoneLaunchpadBundleReceipt.load(version: bundleVersion) else {
            throw VPhoneLaunchpadHelperError("VPhone.bundle \(bundleVersion) is not installed. Install it in Core Bundle, then try again.")
        }
        let executable = VPhoneLaunchpadBundleStore.executable(version: bundleVersion, named: "vphone-vmnet-relay")
        try VPhoneLaunchpadHelperCodeCheck.requireCDHash(executable, receipt.cdhashes["vphone-vmnet-relay"])
        guard VPhoneLaunchpadNames.isValidMachineName(machineName) else {
            throw VPhoneLaunchpadHelperError("\"\(machineName)\" is not a valid machine name.")
        }
        guard interface.range(of: "^[A-Za-z][A-Za-z0-9]*$", options: .regularExpression) != nil else {
            throw VPhoneLaunchpadHelperError("\"\(interface)\" is not a host interface name.")
        }
        _ = try VPhoneLaunchpadHelperFirmwareRequest.machineKey(libraryRoot: libraryRoot, machineName: machineName)
        let machine = URL(fileURLWithPath: libraryRoot, isDirectory: true)
            .appendingPathComponent(machineName, isDirectory: true)
        var folder = stat()
        guard lstat(machine.path, &folder) == 0, folder.st_uid == callerUID else {
            throw VPhoneLaunchpadHelperError("\(machine.path) is not owned by your user account.")
        }
        let socket = machine.appendingPathComponent("vphone-vmnet.sock")
        if isListening(socket) { return }

        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--interface", interface,
            "--socket", socket.path,
            "--owner-uid", String(callerUID),
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.standardError
        try process.run()

        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if isListening(socket) { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw VPhoneLaunchpadHelperError("The bridged network relay did not open \(socket.path).")
    }

    private static func isListening(_ socketURL: URL) -> Bool {
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketURL.path.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in pathBytes.enumerated() {
                buffer[index] = UInt8(bitPattern: byte)
            }
        }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
    }
}
