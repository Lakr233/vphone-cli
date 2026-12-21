import Darwin
import Foundation
import Testing
@testable import VPhoneRestore

@_silgen_name("vphone_usb_socket_copy_path")
private func test_vphone_usb_socket_copy_path(_ outBuf: UnsafeMutablePointer<CChar>?, _ outCap: size_t) -> Bool

@Suite(.serialized)
struct VPhoneUSBSocketScopeTests {
    private enum ProbeError: Error {
        case expected
    }

    private func rawEnvValue() -> String? {
        getenv(VPhoneUSBSocketScope.environmentVariable).map { String(cString: $0) }
    }

    private func rawUSBMuxdEnvValue() -> String? {
        getenv(VPhoneUSBSocketScope.usbmuxdEnvironmentVariable).map { String(cString: $0) }
    }

    @Test func `withSocket sets override without mutating environ and restores nested scopes`() {
        let envBefore = rawEnvValue()
        let outerURL = URL(fileURLWithPath: "/tmp/vphone-scope-outer/vphone-usb.sock")
        let innerURL = URL(fileURLWithPath: "/tmp/vphone-scope-inner/vphone-usb.sock")

        #expect(VPhoneUSBSocketScope.currentResolvedPath() == envBefore)

        VPhoneUSBSocketScope.withSocket(outerURL) {
            #expect(VPhoneUSBSocketScope.currentResolvedPath() == outerURL.path)
            #expect(rawEnvValue() == envBefore)

            VPhoneUSBSocketScope.withSocket(nil) {
                #expect(VPhoneUSBSocketScope.currentResolvedPath() == outerURL.path)
            }

            VPhoneUSBSocketScope.withSocket(innerURL) {
                #expect(VPhoneUSBSocketScope.currentResolvedPath() == innerURL.path)
                #expect(rawEnvValue() == envBefore)
            }

            #expect(VPhoneUSBSocketScope.currentResolvedPath() == outerURL.path)
        }

        #expect(VPhoneUSBSocketScope.currentResolvedPath() == envBefore)
        #expect(rawEnvValue() == envBefore)
    }

    @Test func `withSocket restores prior state when body throws`() {
        let envBefore = rawEnvValue()
        let outerURL = URL(fileURLWithPath: "/tmp/vphone-scope-throw-outer/vphone-usb.sock")
        let innerURL = URL(fileURLWithPath: "/tmp/vphone-scope-throw-inner/vphone-usb.sock")

        VPhoneUSBSocketScope.withSocket(outerURL) {
            #expect(throws: ProbeError.self) {
                try VPhoneUSBSocketScope.withSocket(innerURL) {
                    #expect(VPhoneUSBSocketScope.currentResolvedPath() == innerURL.path)
                    throw ProbeError.expected
                }
            }
            #expect(VPhoneUSBSocketScope.currentResolvedPath() == outerURL.path)
        }

        #expect(VPhoneUSBSocketScope.currentResolvedPath() == envBefore)
    }

    @Test func `withSocket and concurrent C readers are thread safe`() async {
        let envBefore = rawEnvValue()
        let candidatePaths = (0 ..< 8).map { "/tmp/vphone-scope-thread-\($0)/vphone-usb.sock" }
        let validSet = Set(candidatePaths)

        await withTaskGroup(of: Bool.self) { group in
            for idx in 0 ..< 4 {
                let path = candidatePaths[idx]
                group.addTask {
                    let url = URL(fileURLWithPath: path)
                    for _ in 0 ..< 40 {
                        let matched = VPhoneUSBSocketScope.withSocket(url) {
                            VPhoneUSBSocketScope.currentResolvedPath() == path
                        }
                        if !matched { return false }
                    }
                    return true
                }
            }

            for _ in 0 ..< 4 {
                group.addTask {
                    var buf = [CChar](repeating: 0, count: 1024)
                    for _ in 0 ..< 200 {
                        let copied = buf.withUnsafeMutableBufferPointer { ptr in
                            test_vphone_usb_socket_copy_path(ptr.baseAddress, ptr.count)
                        }
                        if copied {
                            let seen = buf.withUnsafeBufferPointer { ptr in
                                String(cString: ptr.baseAddress!)
                            }
                            if seen != envBefore && !validSet.contains(seen) {
                                return false
                            }
                        }
                    }
                    return true
                }
            }

            for await ok in group {
                #expect(ok)
            }
        }

        #expect(VPhoneUSBSocketScope.currentResolvedPath() == envBefore)
        #expect(rawEnvValue() == envBefore)
    }

    @Test func `usbmuxdSocketAddress adds UNIX prefix and derives canonical socket URL`() {
        let vmDir = URL(fileURLWithPath: "/tmp/example-vm", isDirectory: true)
        let muxURL = VPhoneUSBSocketScope.usbmuxdSocketURL(in: vmDir)
        #expect(VPhoneUSBSocketScope.usbmuxdSocketFileName == "vphone-usbmuxd.sock")
        #expect(VPhoneUSBSocketScope.usbmuxdEnvironmentVariable == "USBMUXD_SOCKET_ADDRESS")
        #expect(muxURL.path == "/tmp/example-vm/vphone-usbmuxd.sock")
        #expect(VPhoneUSBSocketScope.usbmuxdSocketAddress(for: muxURL) == "UNIX:/tmp/example-vm/vphone-usbmuxd.sock")
    }

    @Test func `withSockets gives libusbmuxd a short path to a socket past sun_path`() throws {
        let muxEnvBefore = rawUSBMuxdEnvValue()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(".templates/.building-0123456789ab-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("0123456789ab", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let muxURL = VPhoneUSBSocketScope.usbmuxdSocketURL(in: folder)
        #expect(FileManager.default.createFile(atPath: muxURL.path, contents: Data("mux".utf8)))
        #expect(muxURL.path.utf8.count >= 104)

        var linkFolder: String?
        VPhoneUSBSocketScope.withSockets(usbSocketURL: nil, usbmuxdSocketURL: muxURL) {
            let value = rawUSBMuxdEnvValue() ?? ""
            #expect(value.hasPrefix("UNIX:/tmp/vphone."))
            let path = String(value.dropFirst("UNIX:".count))
            #expect(path.utf8.count < 104)
            #expect(path.hasSuffix("/vphone-usbmuxd.sock"))
            #expect(FileManager.default.contents(atPath: path) == Data("mux".utf8))
            linkFolder = ((path as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        }

        #expect(rawUSBMuxdEnvValue() == muxEnvBefore)
        let removed = try #require(linkFolder)
        #expect(!FileManager.default.fileExists(atPath: removed))
    }

    @Test func `withSockets scopes USB override and USBMUXD_SOCKET_ADDRESS with UNIX prefix and restores on exit and throw`() {
        let usbEnvBefore = rawEnvValue()
        let muxEnvBefore = rawUSBMuxdEnvValue()

        let usbOuter = URL(fileURLWithPath: "/tmp/vphone-both-outer/vphone-usb.sock")
        let muxOuter = URL(fileURLWithPath: "/tmp/vphone-both-outer/vphone-usbmuxd.sock")
        let usbInner = URL(fileURLWithPath: "/tmp/vphone-both-inner/vphone-usb.sock")
        let muxInner = URL(fileURLWithPath: "/tmp/vphone-both-inner/vphone-usbmuxd.sock")

        // Passing nil for both leaves environment and override untouched.
        VPhoneUSBSocketScope.withSockets(usbSocketURL: nil, usbmuxdSocketURL: nil) {
            #expect(VPhoneUSBSocketScope.currentResolvedPath() == usbEnvBefore)
            #expect(rawUSBMuxdEnvValue() == muxEnvBefore)
        }

        // Passing nil for usbmuxdSocketURL does not touch USBMUXD_SOCKET_ADDRESS.
        VPhoneUSBSocketScope.withSockets(usbSocketURL: usbOuter, usbmuxdSocketURL: nil) {
            #expect(VPhoneUSBSocketScope.currentResolvedPath() == usbOuter.path)
            #expect(rawUSBMuxdEnvValue() == muxEnvBefore)
        }

        // Both set, with nested scope and throwing inner scope restoring prior values.
        VPhoneUSBSocketScope.withSockets(usbSocketURL: usbOuter, usbmuxdSocketURL: muxOuter) {
            #expect(VPhoneUSBSocketScope.currentResolvedPath() == usbOuter.path)
            #expect(rawEnvValue() == usbEnvBefore)
            #expect(rawUSBMuxdEnvValue() == "UNIX:\(muxOuter.path)")

            VPhoneUSBSocketScope.withSockets(usbSocketURL: usbInner, usbmuxdSocketURL: muxInner) {
                #expect(VPhoneUSBSocketScope.currentResolvedPath() == usbInner.path)
                #expect(rawUSBMuxdEnvValue() == "UNIX:\(muxInner.path)")
            }

            #expect(VPhoneUSBSocketScope.currentResolvedPath() == usbOuter.path)
            #expect(rawUSBMuxdEnvValue() == "UNIX:\(muxOuter.path)")

            #expect(throws: ProbeError.self) {
                try VPhoneUSBSocketScope.withSockets(usbSocketURL: usbInner, usbmuxdSocketURL: muxInner) {
                    #expect(VPhoneUSBSocketScope.currentResolvedPath() == usbInner.path)
                    #expect(rawUSBMuxdEnvValue() == "UNIX:\(muxInner.path)")
                    throw ProbeError.expected
                }
            }

            #expect(VPhoneUSBSocketScope.currentResolvedPath() == usbOuter.path)
            #expect(rawUSBMuxdEnvValue() == "UNIX:\(muxOuter.path)")
        }

        #expect(VPhoneUSBSocketScope.currentResolvedPath() == usbEnvBefore)
        #expect(rawEnvValue() == usbEnvBefore)
        #expect(rawUSBMuxdEnvValue() == muxEnvBefore)
    }

    @Test func `liveUSBMuxdSocketURL distinguishes listening socket from missing or stale file`() throws {
        let vmDir = URL(fileURLWithPath: "/tmp/vp-mux-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: vmDir) }

        #expect(VPhoneUSBSocketScope.liveUSBMuxdSocketURL(in: vmDir) == nil)

        let muxPath = VPhoneUSBSocketScope.usbmuxdSocketURL(in: vmDir).path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = muxPath.utf8CString
        try #require(bytes.count <= MemoryLayout.size(ofValue: addr.sun_path))
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (index, byte) in bytes.enumerated() {
                buf[index] = UInt8(bitPattern: byte)
            }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 4) == 0 else {
            close(fd)
            Issue.record("Failed to bind/listen on \(muxPath): errno=\(errno)")
            throw POSIXError(.EIO)
        }

        #expect(VPhoneUSBSocketScope.liveUSBMuxdSocketURL(in: vmDir)?.path == muxPath)
        close(fd)
        #expect(FileManager.default.fileExists(atPath: muxPath))
        #expect(VPhoneUSBSocketScope.liveUSBMuxdSocketURL(in: vmDir) == nil)
    }

    @Test func `recoveryProbe with vmDir scopes canonical socket path even before socket exists`() throws {
        let envBefore = rawEnvValue()
        let vmDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vp-probe-scope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: vmDir) }

        let expectedPath = VPhoneUSBSocketScope.socketURL(in: vmDir).path
        #expect(VPhoneUSBSocketScope.liveSocketURL(in: vmDir) == nil)

        final class Observer: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            private var observed: String?

            func stop() {
                lock.lock()
                done = true
                lock.unlock()
            }

            func isDone() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return done
            }

            func record(_ path: String) {
                lock.lock()
                if observed == nil {
                    observed = path
                }
                lock.unlock()
            }

            func result() -> String? {
                lock.lock()
                defer { lock.unlock() }
                return observed
            }
        }

        let observer = Observer()
        let group = DispatchGroup()
        group.enter()
        Thread.detachNewThread {
            defer { group.leave() }
            var buf = [CChar](repeating: 0, count: 1024)
            while !observer.isDone() {
                let copied = buf.withUnsafeMutableBufferPointer { ptr in
                    test_vphone_usb_socket_copy_path(ptr.baseAddress, ptr.count)
                }
                if copied {
                    let seen = buf.withUnsafeBufferPointer { ptr in
                        String(cString: ptr.baseAddress!)
                    }
                    if seen == expectedPath {
                        observer.record(seen)
                        return
                    }
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        defer {
            observer.stop()
            group.wait()
        }

        #expect(throws: VPhoneRestoreBackendError.recoveryProbeTimedOut(mode: "dfu/recovery")) {
            _ = try VPhoneRestoreService.recoveryProbe(ecid: nil, timeout: 2, vmDir: vmDir)
        }
        observer.stop()
        group.wait()

        #expect(observer.result() == expectedPath)
        #expect(VPhoneUSBSocketScope.currentResolvedPath() == envBefore)
    }
}
