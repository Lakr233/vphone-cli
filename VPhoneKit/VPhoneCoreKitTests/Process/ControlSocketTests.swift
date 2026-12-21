import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

/// `ping` against a temp-path Unix server that answers, refuses, or stays silent.
struct ControlSocketTests {
    /// Binds a listener at a short temp path. `reply` is written to each
    /// connection after its request line is read; nil leaves the client
    /// waiting.
    private final class Server {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString.prefix(8)).sock").path
        private let fd: Int32
        private let held = DispatchQueue(label: "ControlSocketTests.server")

        init(reply: String?) throws {
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            try #require(fd >= 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                for (index, byte) in path.utf8.enumerated() {
                    buffer[index] = byte
                }
            }
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            try #require(bound == 0)
            try #require(listen(fd, 4) == 0)
            let listener = fd
            held.async {
                while true {
                    let client = accept(listener, nil, nil)
                    if client < 0 { return }
                    var byte: UInt8 = 0
                    while Darwin.read(client, &byte, 1) == 1, byte != 0x0A {}
                    if let reply {
                        let line = Array((reply + "\n").utf8)
                        _ = Darwin.write(client, line, line.count)
                        close(client)
                    } else {
                        // Silent: keep the connection open until the test ends.
                        Thread.sleep(forTimeInterval: 5)
                        close(client)
                    }
                }
            }
        }

        deinit {
            shutdown(fd, SHUT_RDWR)
            close(fd)
            unlink(path)
        }
    }

    @Test func `an ok true reply is a ping`() throws {
        let server = try Server(reply: #"{"ok":true}"#)
        #expect(VPhoneControlSocket.ping(socketPath: server.path))
    }

    @Test func `an ok false reply is not a ping`() throws {
        let server = try Server(reply: #"{"ok":false}"#)
        #expect(!VPhoneControlSocket.ping(socketPath: server.path))
    }

    @Test func `no listener is not a ping`() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString.prefix(8)).sock").path
        #expect(!VPhoneControlSocket.ping(socketPath: path))
    }

    @Test func `a silent server is not a ping and returns in under 3 seconds`() throws {
        let server = try Server(reply: nil)
        let start = Date()
        #expect(!VPhoneControlSocket.ping(socketPath: server.path))
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func `vsock health ping and RPC speak HTTP over the Unix bridge`() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString.prefix(8))-vsock.sock").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer {
            shutdown(fd, SHUT_RDWR)
            close(fd)
            unlink(path)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in path.utf8.enumerated() {
                buffer[index] = byte
            }
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(fd, 4) == 0)

        let queue = DispatchQueue(label: "ControlSocketTests.vsock")
        queue.async {
            for _ in 0 ..< 2 {
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.read(client, &buf, buf.count)
                let req = n > 0 ? String(decoding: buf.prefix(n), as: UTF8.self) : ""
                let body: String = req.hasPrefix("GET /v1/health")
                    ? #"{"status":"ok","name":"vphoned"}"#
                    : #"{"type":"response","result":{"pong":true}}"#
                let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                let bytes = Array(response.utf8)
                _ = Darwin.write(client, bytes, bytes.count)
                close(client)
            }
        }

        #expect(VPhoneControlSocket.pingVsock(socketPath: path))
        let result = try VPhoneControlSocket.rpcVsock("health", params: [:], socketPath: path, timeout: 2)
        #expect(result["pong"] as? Bool == true)
    }

    @Test func `a ping with a remaining budget stops promptly against a silent server`() throws {
        let server = try Server(reply: nil)
        let start = ContinuousClock.now
        #expect(!VPhoneControlSocket.ping(socketPath: server.path, within: 0.25))
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test func `vsock ping rejects a truncated HTTP body`() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString.prefix(8))-trunc.sock").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer {
            shutdown(fd, SHUT_RDWR)
            close(fd)
            unlink(path)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in path.utf8.enumerated() {
                buffer[index] = byte
            }
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(fd, 4) == 0)

        let queue = DispatchQueue(label: "ControlSocketTests.truncated")
        queue.async {
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = Darwin.read(client, &buf, buf.count)
            let response = "HTTP/1.1 200 OK\r\nContent-Length: 40\r\nConnection: close\r\n\r\n{\"status\":\"ok\""
            let bytes = Array(response.utf8)
            _ = Darwin.write(client, bytes, bytes.count)
            close(client)
        }

        #expect(!VPhoneControlSocket.pingVsock(socketPath: path))
    }
}
