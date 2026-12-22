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
        let acquired = try reacquireAfterBriefSpawnRace(at: dir)
        acquired.release()
    }

    private func reacquireAfterBriefSpawnRace(at dir: URL) throws -> VPhoneMachineLaunchLock {
        for _ in 0 ..< 50 {
            do {
                return try VPhoneMachineLaunchLock(directory: dir)
            } catch let error as POSIXError where error.code == .EWOULDBLOCK {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        return try VPhoneMachineLaunchLock(directory: dir)
    }

    @Test func `detached child inherits the launch lock past parent release until exit`() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("child.log")
        try Data().write(to: log)

        let lock = try VPhoneMachineLaunchLock(directory: dir)
        let pid = try VPhoneDetachedProcess.spawn(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["2"],
            logFile: log,
            disclaim: false,
            launchLock: lock,
        )
        defer {
            _ = kill(pid, SIGKILL)
            _ = waitpid(pid, nil, 0)
        }

        // Releasing the parent's handle immediately after spawn is idempotent
        // and leaves the child owning fd 3 until it exits.
        lock.release()
        lock.release()
        #expect(VPhoneMachineLaunchLock.isHeld(directory: dir))
        #expect(throws: POSIXError(.EWOULDBLOCK)) {
            _ = try VPhoneMachineLaunchLock(directory: dir)
        }
        #expect(throws: POSIXError(.EBADF)) {
            _ = try VPhoneDetachedProcess.spawn(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["1"],
                logFile: log,
                disclaim: false,
                launchLock: lock,
            )
        }

        _ = kill(pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)

        let afterExit = try reacquireAfterBriefSpawnRace(at: dir)
        #expect(VPhoneMachineLaunchLock.isHeld(directory: dir))
        afterExit.release()
    }

    @Test func `release is idempotent and frees the lock before deinit`() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = try VPhoneMachineLaunchLock(directory: dir)
        #expect(VPhoneMachineLaunchLock.isHeld(directory: dir))
        lock.release()
        lock.release()
        let reacquired = try reacquireAfterBriefSpawnRace(at: dir)
        withExtendedLifetime(lock) {
            #expect(VPhoneMachineLaunchLock.isHeld(directory: dir))
            reacquired.release()
        }
    }

    @Test func `unsupported filesystem flock errors are classified for fallback`() {
        #expect(VPhoneMachineLaunchLock.isUnsupportedFilesystemError(POSIXError(.ENOTSUP)))
        #expect(VPhoneMachineLaunchLock.isUnsupportedFilesystemError(POSIXError(.EOPNOTSUPP)))
        #expect(VPhoneMachineLaunchLock.isUnsupportedFilesystemError(POSIXError(.ENOLCK)))
        #expect(!VPhoneMachineLaunchLock.isUnsupportedFilesystemError(POSIXError(.EWOULDBLOCK)))
        #expect(!VPhoneMachineLaunchLock.isUnsupportedFilesystemError(POSIXError(.EACCES)))
    }
}
