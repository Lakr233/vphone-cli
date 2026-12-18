import Darwin
import Foundation

// MARK: - VPhoneUSBSocketScope

/// Scopes `VPHONE_USB_SOCKET` around `MobileRecoveryCore` / `MobileRestoreCore`
/// calls when a VM bundle has a live Full-SIP VirtualUSB socket (`vphone-usb.sock`).
///
/// Under Full SIP, `vphone-hv` emulates Apple's `0x1a01106b` VirtIO-USB device
/// controller in user space and listens on `<vmDir>/vphone-usb.sock`. Setting
/// `VPHONE_USB_SOCKET` directs `libirecovery` to that socket without needing
/// kernel VHCI (`AppleUSBUserHCI`).
public enum VPhoneUSBSocketScope {
    public static let environmentVariable = "VPHONE_USB_SOCKET"
    public static let socketFileName = "vphone-usb.sock"

    private static let environmentLock = NSRecursiveLock()

    /// Canonical VirtualUSB DFU/Recovery socket path for a VM bundle.
    public static func socketURL(in vmDir: URL) -> URL {
        vmDir.appendingPathComponent(socketFileName, isDirectory: false)
    }

    /// Returns `<vmDir>/vphone-usb.sock` when a server is actively listening on
    /// that Unix domain socket, or `nil` when absent or stale (`ECONNREFUSED`).
    public static func liveSocketURL(in vmDir: URL) -> URL? {
        let url = socketURL(in: vmDir)
        guard isLiveUnixSocket(atPath: url.path) else { return nil }
        return url
    }

    /// Executes `body` with `VPHONE_USB_SOCKET` set to `socketURL.path` (when
    /// non-nil), restoring the prior environment state on exit. Serialized
    /// across threads with a recursive lock so nested `VPhoneRestoreService` ->
    /// `VPhoneRestoreRunner` scopes remain safe.
    public static func withSocket<T>(_ socketURL: URL?, _ body: () throws -> T) rethrows -> T {
        guard let socketURL else {
            return try body()
        }
        environmentLock.lock()
        let previous: String? = getenv(environmentVariable).map { String(cString: $0) }
        setenv(environmentVariable, socketURL.path, 1)
        defer {
            if let previous {
                setenv(environmentVariable, previous, 1)
            } else {
                unsetenv(environmentVariable)
            }
            environmentLock.unlock()
        }
        return try body()
    }

    // MARK: - Socket Probe

    private static let maximumSunPathLength = MemoryLayout.size(ofValue: sockaddr_un().sun_path)

    private static func isLiveUnixSocket(atPath path: String) -> Bool {
        withAddressablePath(path) { addressable in
            let bytes = addressable.utf8CString
            var address = sockaddr_un()
            guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return false }
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                for (index, byte) in bytes.enumerated() {
                    buffer[index] = UInt8(bitPattern: byte)
                }
            }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            return connected == 0
        }
    }

    private static func withAddressablePath<T>(_ path: String, _ body: (String) -> T) -> T {
        guard path.utf8CString.count > maximumSunPathLength else { return body(path) }
        var template = Array("/tmp/vphone.XXXXXX".utf8CString)
        let folder = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }
        guard let folder else { return body(path) }
        let link = folder + "/d"
        let target = (path as NSString).deletingLastPathComponent
        defer {
            unlink(link)
            rmdir(folder)
        }
        guard symlink(target, link) == 0 else { return body(path) }
        return body(link + "/" + (path as NSString).lastPathComponent)
    }
}
