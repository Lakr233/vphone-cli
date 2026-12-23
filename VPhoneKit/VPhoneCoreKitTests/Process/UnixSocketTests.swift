import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

/// Connecting to a Unix-domain socket by path, and the errors that tell a
/// stale or missing socket from one that refuses this user.
struct UnixSocketTests {
    @Test func `a path that does not fit sun_path is refused before any socket is made`() {
        let path = "/tmp/" + String(repeating: "a", count: 200)
        #expect(VPhoneUnixSocket.connect(to: path) == .failure(.pathTooLong))
    }

    @Test func `a missing socket file fails to connect with ENOENT`() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        #expect(VPhoneUnixSocket.connect(to: path) == .failure(.connect(ENOENT)))
    }

    @Test func `a listening socket connects and a closed one is refused`() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString.prefix(8)).sock").path
        try #require(path.utf8.count < 104)
        defer { unlink(path) }

        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(server >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in path.utf8.enumerated() {
                buffer[index] = byte
            }
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(server, 1) == 0)

        guard case let .success(fd) = VPhoneUnixSocket.connect(to: path) else {
            Issue.record("A listening socket did not accept the connection")
            close(server)
            return
        }
        close(fd)
        close(server)
        #expect(VPhoneUnixSocket.connect(to: path) == .failure(.connect(ECONNREFUSED)))
    }

    private func bindListener(at path: String) throws -> Int32 {
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(server >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in path.utf8.enumerated() {
                buffer[index] = byte
            }
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(server, 1) == 0)
        return server
    }

    @Test func `BoundPath unlinks only when the socket inode has not been replaced`() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString.prefix(8))-bound.sock").path
        try #require(path.utf8.count < 104)
        defer { unlink(path) }

        let first = try bindListener(at: path)
        let firstEntry = try #require(VPhoneUnixSocket.BoundPath(path))
        close(first)
        unlink(path)

        let second = try bindListener(at: path)
        defer { close(second) }
        let secondEntry = try #require(VPhoneUnixSocket.BoundPath(path))

        // Cleanup for the first instance must not unlink the replacement socket.
        firstEntry.unlinkIfUnchanged()
        #expect(FileManager.default.fileExists(atPath: path))

        // Cleanup for the current owner removes it cleanly.
        secondEntry.unlinkIfUnchanged()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func `removeStale removes a dead socket file while preserving a live listener`() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString.prefix(8))-stale.sock").path
        try #require(path.utf8.count < 104)
        defer { unlink(path) }

        let server = try bindListener(at: path)
        VPhoneUnixSocket.removeStale(at: path)
        #expect(FileManager.default.fileExists(atPath: path))

        close(server)
        VPhoneUnixSocket.removeStale(at: path)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    /// Root's socket refuses the next user with EACCES, served or not.
    @Test func `removeStale removes a dead socket of another user once no other user runs a VM`() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString.prefix(8))-root.sock").path
        try #require(path.utf8.count < 104)
        defer { unlink(path) }

        try close(bindListener(at: path))
        #expect(chmod(path, 0) == 0)
        VPhoneUnixSocket.removeStale(at: path, otherUsersRunMachine: { true })
        #expect(FileManager.default.fileExists(atPath: path))
        VPhoneUnixSocket.removeStale(at: path, otherUsersRunMachine: { false })
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func `BoundPath chmodIfUnchanged sets mode on the socket and never follows a replacement symlink`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-sock-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("vphone.sock").path
        try #require(socketPath.utf8.count < 104)

        let server = try bindListener(at: socketPath)
        let entry = try #require(VPhoneUnixSocket.BoundPath(socketPath))
        #expect(entry.chmodIfUnchanged(0o600) == 0)

        var sockInfo = stat()
        try #require(lstat(socketPath, &sockInfo) == 0)
        #expect((sockInfo.st_mode & 0o777) == 0o600)

        close(server)
        unlink(socketPath)

        let victim = dir.appendingPathComponent("victim")
        try Data("keep".utf8).write(to: victim)
        try #require(chmod(victim.path, 0o644) == 0)
        try #require(symlink(victim.path, socketPath) == 0)

        #expect(entry.chmodIfUnchanged(0o600) == ENOENT)
        var victimInfo = stat()
        try #require(lstat(victim.path, &victimInfo) == 0)
        #expect((victimInfo.st_mode & 0o777) == 0o644)
    }
}
