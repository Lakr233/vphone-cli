import Darwin
import Foundation

@_silgen_name("vphone_usb_socket_set_path")
private func c_vphone_usb_socket_set_path(_ path: UnsafePointer<CChar>?)

@_silgen_name("vphone_usb_socket_copy_path")
private func c_vphone_usb_socket_copy_path(_ outBuf: UnsafeMutablePointer<CChar>?, _ outCap: size_t) -> Bool

@_silgen_name("vphone_usb_socket_copy_override_path")
private func c_vphone_usb_socket_copy_override_path(_ outBuf: UnsafeMutablePointer<CChar>?, _ outCap: size_t) -> Bool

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

    private static let scopeLock = NSRecursiveLock()
    private static let socketPathBufferCapacity = 1024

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

    /// Executes `body` with the mutex-protected `MobileRecoveryCore` socket
    /// path override set to `socketURL.path` (when non-nil), restoring the
    /// prior override on exit without mutating global `environ`. Serialized
    /// across threads with a recursive lock so nested `VPhoneRestoreService` ->
    /// `VPhoneRestoreRunner` scopes remain safe.
    public static func withSocket<T>(_ socketURL: URL?, _ body: () throws -> T) rethrows -> T {
        guard let socketURL else {
            return try body()
        }
        scopeLock.lock()
        let previousOverride = currentOverridePath()
        setOverridePath(socketURL.path)
        defer {
            setOverridePath(previousOverride)
            scopeLock.unlock()
        }
        return try body()
    }

    /// Returns the socket path `MobileRecoveryCore` currently resolves (the
    /// scoped override if active, otherwise `VPHONE_USB_SOCKET` from the
    /// environment, or `nil` when neither is set).
    static func currentResolvedPath() -> String? {
        var buffer = [CChar](repeating: 0, count: socketPathBufferCapacity)
        let copied = buffer.withUnsafeMutableBufferPointer { ptr in
            c_vphone_usb_socket_copy_path(ptr.baseAddress, ptr.count)
        }
        guard copied else { return nil }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }

    private static func currentOverridePath() -> String? {
        var buffer = [CChar](repeating: 0, count: socketPathBufferCapacity)
        let copied = buffer.withUnsafeMutableBufferPointer { ptr in
            c_vphone_usb_socket_copy_override_path(ptr.baseAddress, ptr.count)
        }
        guard copied else { return nil }
        return buffer.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
    }

    private static func setOverridePath(_ path: String?) {
        if let path {
            path.withCString { cString in
                c_vphone_usb_socket_set_path(cString)
            }
        } else {
            c_vphone_usb_socket_set_path(nil)
        }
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
