import Darwin
import Foundation

@_silgen_name("vphone_usb_socket_set_path")
private func c_vphone_usb_socket_set_path(_ path: UnsafePointer<CChar>?)

@_silgen_name("vphone_usb_socket_copy_path")
private func c_vphone_usb_socket_copy_path(_ outBuf: UnsafeMutablePointer<CChar>?, _ outCap: size_t) -> Bool

@_silgen_name("vphone_usb_socket_copy_override_path")
private func c_vphone_usb_socket_copy_override_path(_ outBuf: UnsafeMutablePointer<CChar>?, _ outCap: size_t) -> Bool

// MARK: - VPhoneUSBSocketScope

/// Scopes `VPHONE_USB_SOCKET` and `USBMUXD_SOCKET_ADDRESS` around
/// `MobileRecoveryCore` / `MobileRestoreCore` calls when a VM bundle has live
/// Full-SIP VirtualUSB (`vphone-usb.sock`) and/or `usbmuxd`
/// (`vphone-usbmuxd.sock`) sockets.
///
/// Under Full SIP, `vphone-hv` emulates Apple's `0x1a01106b` VirtIO-USB device
/// controller in user space and listens on `<vmDir>/vphone-usb.sock` (for
/// DFU/Recovery via `libirecovery`) and `<vmDir>/vphone-usbmuxd.sock` (for
/// Restore OS / normal mode via `libusbmuxd` with `UNIX:<path>`).
public enum VPhoneUSBSocketScope {
    public static let environmentVariable = "VPHONE_USB_SOCKET"
    public static let socketFileName = "vphone-usb.sock"
    public static let usbmuxdEnvironmentVariable = "USBMUXD_SOCKET_ADDRESS"
    public static let usbmuxdSocketFileName = "vphone-usbmuxd.sock"

    private static let scopeLock = NSRecursiveLock()
    private static let socketPathBufferCapacity = 1024

    /// Canonical VirtualUSB DFU/Recovery socket path for a VM bundle.
    public static func socketURL(in vmDir: URL) -> URL {
        vmDir.appendingPathComponent(socketFileName, isDirectory: false)
    }

    /// Canonical Full-SIP `usbmuxd` socket path for a VM bundle.
    public static func usbmuxdSocketURL(in vmDir: URL) -> URL {
        vmDir.appendingPathComponent(usbmuxdSocketFileName, isDirectory: false)
    }

    /// Returns `<vmDir>/vphone-usb.sock` when a server is actively listening on
    /// that Unix domain socket, or `nil` when absent or stale (`ECONNREFUSED`).
    public static func liveSocketURL(in vmDir: URL) -> URL? {
        let url = socketURL(in: vmDir)
        guard isLiveUnixSocket(atPath: url.path) else { return nil }
        return url
    }

    /// Returns `<vmDir>/vphone-usbmuxd.sock` when a server is actively listening
    /// on that Unix domain socket, or `nil` when absent or stale (`ECONNREFUSED`).
    public static func liveUSBMuxdSocketURL(in vmDir: URL) -> URL? {
        let url = usbmuxdSocketURL(in: vmDir)
        guard isLiveUnixSocket(atPath: url.path) else { return nil }
        return url
    }

    /// Formats a `libusbmuxd` Unix domain socket address (`UNIX:<path>`).
    /// `libusbmuxd`'s `connect_usbmuxd_socket` requires the `UNIX:` prefix so it
    /// connects to a Unix socket rather than parsing a TCP `host:port` endpoint.
    public static func usbmuxdSocketAddress(for url: URL) -> String {
        "UNIX:\(url.path)"
    }

    /// Executes `body` with the mutex-protected `MobileRecoveryCore` socket
    /// path override set to `socketURL.path` (when non-nil), restoring the
    /// prior override on exit without mutating global `environ`. Serialized
    /// across threads with a recursive lock so nested `VPhoneRestoreService` ->
    /// `VPhoneRestoreRunner` scopes remain safe.
    public static func withSocket<T>(_ socketURL: URL?, _ body: () throws -> T) rethrows -> T {
        try withSockets(usbSocketURL: socketURL, usbmuxdSocketURL: nil, body)
    }

    /// Executes `body` with optional Full-SIP VirtualUSB (`VPHONE_USB_SOCKET`
    /// in-process override) and `usbmuxd` (`USBMUXD_SOCKET_ADDRESS=UNIX:<path>`)
    /// endpoints scoped around the call, restoring both on exit.
    ///
    /// When `usbmuxdSocketURL` is `nil`, `USBMUXD_SOCKET_ADDRESS` is not touched
    /// at all so PV=3 and physical-device restores remain completely unaffected.
    public static func withSockets<T>(
        usbSocketURL: URL?,
        usbmuxdSocketURL: URL?,
        _ body: () throws -> T,
    ) rethrows -> T {
        guard usbSocketURL != nil || usbmuxdSocketURL != nil else {
            return try body()
        }
        scopeLock.lock()

        let previousUSBOverride: String?
        if let usbSocketURL {
            previousUSBOverride = currentOverridePath()
            setOverridePath(usbSocketURL.path)
        } else {
            previousUSBOverride = nil
        }

        // libusbmuxd refuses a socket path longer than `sun_path`, which a
        // machine built under `.templates/.building-…` has; it gets the same
        // socket through a short link that lasts as long as the scope.
        let previousUSBMuxdEnv: String?
        let usbmuxdPath: AddressablePath?
        if let usbmuxdSocketURL {
            previousUSBMuxdEnv = getenv(usbmuxdEnvironmentVariable).map { String(cString: $0) }
            let addressable = AddressablePath(usbmuxdSocketURL.path)
            usbmuxdPath = addressable
            setUSBMuxdEnvironment(usbmuxdSocketAddress(for: URL(fileURLWithPath: addressable.path)))
        } else {
            previousUSBMuxdEnv = nil
            usbmuxdPath = nil
        }

        defer {
            if usbmuxdSocketURL != nil {
                setUSBMuxdEnvironment(previousUSBMuxdEnv)
                usbmuxdPath?.remove()
            }
            if usbSocketURL != nil {
                setOverridePath(previousUSBOverride)
            }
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

    private static func setUSBMuxdEnvironment(_ value: String?) {
        if let value {
            _ = value.withCString { address in
                setenv(usbmuxdEnvironmentVariable, address, 1)
            }
        } else {
            _ = unsetenv(usbmuxdEnvironmentVariable)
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
        let addressable = AddressablePath(path)
        defer { addressable.remove() }
        return body(addressable.path)
    }

    /// `path` itself when it fits `sun_path`, otherwise the same socket
    /// reached through a symbolic link to its folder, made in a private
    /// folder under `/tmp`. The link follows the folder, so a socket created
    /// after the link still resolves. `remove()` deletes the link and folder.
    struct AddressablePath {
        let path: String
        private let folder: String?

        init(_ path: String) {
            guard path.utf8CString.count > VPhoneUSBSocketScope.maximumSunPathLength else {
                (self.path, folder) = (path, nil)
                return
            }
            var template = Array("/tmp/vphone.XXXXXX".utf8CString)
            let made = template.withUnsafeMutableBufferPointer { buffer in
                mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
            }
            guard let made else {
                (self.path, folder) = (path, nil)
                return
            }
            let link = made + "/d"
            guard symlink((path as NSString).deletingLastPathComponent, link) == 0 else {
                rmdir(made)
                (self.path, folder) = (path, nil)
                return
            }
            (self.path, folder) = (link + "/" + (path as NSString).lastPathComponent, made)
        }

        func remove() {
            guard let folder else { return }
            unlink(folder + "/d")
            rmdir(folder)
        }
    }
}
