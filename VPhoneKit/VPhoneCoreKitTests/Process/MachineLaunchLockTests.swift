import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

/// Exclusive directory flock lifecycle and inheritance across detached spawn.
struct MachineLaunchLockTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-launch-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func `second lock on the same directory or symlink alias fails with EWOULDBLOCK until released`() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let alias = dir.deletingLastPathComponent().appendingPathComponent("\(dir.lastPathComponent)-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: dir)
        defer { try? FileManager.default.removeItem(at: alias) }

        do {
            let holder = try VPhoneMachineLaunchLock(directory: dir)
            withExtendedLifetime(holder) {
                #expect(throws: POSIXError(.EWOULDBLOCK)) {
                    _ = try VPhoneMachineLaunchLock(directory: dir)
                }
                #expect(throws: POSIXError(.EWOULDBLOCK)) {
                    _ = try VPhoneMachineLaunchLock(directory: alias)
                }
            }
        }

        // Concurrent tests in this process invoke posix_spawn, which can briefly
        // duplicate O_CLOEXEC descriptors until the child finishes exec. Wait
        // briefly for any in-flight spawn to drop the closed fd before asserting.
        var reacquired: VPhoneMachineLaunchLock?
        for _ in 0 ..< 50 {
            do {
                reacquired = try VPhoneMachineLaunchLock(directory: dir)
                break
            } catch let error as POSIXError where error.code == .EWOULDBLOCK {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        let acquired = try #require(reacquired)
        withExtendedLifetime(acquired) {}
    }

    @Test func `detached child inherits the launch lock past parent release until exit`() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("child.log")
        try Data().write(to: log)

        let pid: pid_t
        do {
            let lock = try VPhoneMachineLaunchLock(directory: dir)
            pid = try VPhoneDetachedProcess.spawn(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["2"],
                logFile: log,
                disclaim: false,
                launchLock: lock,
            )
        }
        defer {
            _ = kill(pid, SIGKILL)
            _ = waitpid(pid, nil, 0)
        }

        // Parent released its descriptor, but the child still holds fd 3.
        #expect(throws: POSIXError(.EWOULDBLOCK)) {
            _ = try VPhoneMachineLaunchLock(directory: dir)
        }

        _ = kill(pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)

        let afterExit = try VPhoneMachineLaunchLock(directory: dir)
        withExtendedLifetime(afterExit) {}
    }
}
