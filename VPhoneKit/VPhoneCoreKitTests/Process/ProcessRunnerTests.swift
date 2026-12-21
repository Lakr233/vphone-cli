import Foundation
import Testing
@testable import VPhoneCoreKit

@Suite(.serialized)
struct ProcessRunnerTests {
    @Test func `captures stdout and zero exit`() throws {
        let r = try VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/bin/echo"), ["hello", "world"])
        #expect(r.exitCode == 0)
        #expect(r.succeeded)
        #expect(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "hello world")
    }

    @Test func `captures nonzero exit`() throws {
        // `/usr/bin/false` exits 1 with no output.
        let r = try VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/bin/false"), [])
        #expect(r.exitCode == 1)
        #expect(!r.succeeded)
    }

    @Test @MainActor func `captures short lived stderr only commands`() throws {
        for _ in 0..<20 {
            let result = try VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/bin/sh"), ["-c", "printf err >&2"],
            )
            #expect(result.exitCode == 0)
            #expect(result.stdout.isEmpty)
            #expect(result.stderr == "err")
        }
    }

    @Test @MainActor func `captures both short lived output streams completely`() throws {
        for _ in 0..<20 {
            let result = try VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/bin/sh"), ["-c", "printf output; printf error >&2"],
            )
            #expect(result.exitCode == 0)
            #expect(result.stdout == "output")
            #expect(result.stderr == "error")
        }
    }

    @Test func `a timeout leaves a child that finishes in time alone`() throws {
        let r = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/bin/sh"), ["-c", "printf output; printf error >&2; exit 3"], timeout: 30,
        )
        #expect(r.exitCode == 3)
        #expect(r.stdout == "output")
        #expect(r.stderr == "error")
    }

    @Test func `a timeout stops a child that does not exit`() throws {
        let started = Date()
        var timedOut: VPhoneProcessTimeout?
        do {
            _ = try VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/bin/sh"), ["-c", "echo $$; exec /bin/sleep 60"], timeout: 1,
            )
        } catch let error as VPhoneProcessTimeout {
            timedOut = error
        }
        let error = try #require(timedOut)
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(error.executable == "sh")
        #expect(error.seconds == 1)
        let pid = try #require(pid_t(error.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func `a timeout kills a child that ignores SIGTERM`() throws {
        // SIG_IGN survives exec, so sleep keeps ignoring SIGTERM and only the
        // SIGKILL that follows it ends the child.
        var timedOut: VPhoneProcessTimeout?
        do {
            _ = try VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/bin/sh"), ["-c", "trap '' TERM; echo $$; exec /bin/sleep 60"], timeout: 1,
            )
        } catch let error as VPhoneProcessTimeout {
            timedOut = error
        }
        let error = try #require(timedOut)
        let pid = try #require(pid_t(error.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func `throws when the executable cannot be launched`() {
        #expect(throws: (any Error).self) {
            try VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/tmp/vphone-no-executable-\(UUID().uuidString)"), [],
            )
        }
    }

    @Test func `passes cwd`() throws {
        let r = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/bin/pwd"),
            [],
            cwd: URL(fileURLWithPath: "/tmp"),
        )
        // /tmp is a symlink to /private/tmp on macOS; accept either.
        let out = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(out == "/tmp" || out == "/private/tmp")
    }

    @Test func `drains both pipes concurrently without deadlock`() throws {
        // Child writes 100 KB to stderr BEFORE any stdout; a sequential
        // "read stdout fully first" drain would deadlock at the ~64 KB stderr
        // pipe buffer. Concurrent draining must complete without hanging.
        let r = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/bin/sh"),
            ["-c", "yes E | head -c 100000 1>&2; yes X | head -c 100000"],
        )
        #expect(r.exitCode == 0)
        #expect(r.stdout.utf8.count == 100_000)
        #expect(r.stderr.utf8.count == 100_000)
    }

    @Test func `run streaming returns exit code`() throws {
        #expect(try VPhoneProcessRunner.runStreaming(URL(fileURLWithPath: "/usr/bin/true"), []) == 0)
        #expect(try VPhoneProcessRunner.runStreaming(URL(fileURLWithPath: "/usr/bin/false"), []) == 1)
    }

    @Test func `run streaming echo false still returns exit code`() throws {
        // Child writes to stdout but echo:false discards it; exit code still propagates.
        #expect(try VPhoneProcessRunner.runStreaming(
            URL(fileURLWithPath: "/bin/sh"), ["-c", "echo noise; exit 0"], echo: false,
        ) == 0)
        #expect(try VPhoneProcessRunner.runStreaming(
            URL(fileURLWithPath: "/bin/sh"), ["-c", "echo noise >&2; exit 7"], echo: false,
        ) == 7)
    }

    @Test func `run foreground passes inherited file descriptors to child`() throws {
        var pair: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0)
        defer {
            close(pair[0])
            close(pair[1])
        }
        let childFD = pair[0]
        let status = try VPhoneProcessRunner.runForeground(
            URL(fileURLWithPath: "/bin/sh"),
            ["-c", "test -e /dev/fd/\(childFD)"],
            echo: false,
            inheritedFileDescriptors: [childFD],
        )
        #expect(status == 0)
    }

    @Test func `run foreground without inherited descriptors returns child exit code`() throws {
        let status = try VPhoneProcessRunner.runForeground(
            URL(fileURLWithPath: "/bin/sh"),
            ["-c", "exit 7"],
            echo: false,
        )
        #expect(status == 7)
    }

    @Test func `run foreground without inherited descriptors forwards SIGTERM to child process group`() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-fg-signal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let runnerSource = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("VPhoneCoreKit/Process/VPhoneProcessRunner.swift")
        let mainSwift = dir.appendingPathComponent("main.swift")
        let relayBin = dir.appendingPathComponent("relay")
        let logURL = dir.appendingPathComponent("relay.log")
        let grandchildPIDFile = dir.appendingPathComponent("grandchild.pid")
        let markerFile = dir.appendingPathComponent("trapped.txt")

        let relayMain = """
        import Darwin
        import Foundation

        for sig in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = SIG_DFL
            sigaction(sig, &action, nil)
        }
        var empty = sigset_t()
        sigemptyset(&empty)
        sigprocmask(SIG_SETMASK, &empty, nil)
        let args = CommandLine.arguments
        let status = try VPhoneProcessRunner.runForeground(
            URL(fileURLWithPath: args[1]),
            Array(args.dropFirst(2)),
            echo: true,
        )
        Darwin.exit(status)
        """
        try relayMain.write(to: mainSwift, atomically: true, encoding: .utf8)
        let compile = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/xcrun"),
            [
                "swiftc", "-swift-version", "6", "-strict-concurrency=complete",
                runnerSource.path, mainSwift.path, "-o", relayBin.path,
            ],
        )
        #expect(compile.succeeded, "swiftc failed: \(compile.stderr)")

        try Data().write(to: logURL)
        let script = """
        trap 'printf TERM > "\(markerFile.path)"; exit 42' TERM
        echo $$ > "\(grandchildPIDFile.path)"
        echo ready
        while :; do /bin/sleep 0.05; done
        """
        let relayPID = try VPhoneDetachedProcess.spawn(
            executable: relayBin,
            arguments: ["/bin/sh", "-c", script],
            logFile: logURL,
            disclaim: false,
        )
        var grandchildPID: pid_t?
        defer {
            if kill(relayPID, 0) == 0 {
                _ = kill(relayPID, SIGKILL)
            }
            if let gpid = grandchildPID, kill(gpid, 0) == 0 {
                _ = kill(-gpid, SIGKILL)
                _ = kill(gpid, SIGKILL)
            }
            _ = VPhoneDetachedProcess.exitStatus(pid: relayPID)
        }

        let readyDeadline = Date().addingTimeInterval(5)
        while Date() < readyDeadline {
            let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            if logText.contains("ready\n"),
               let pidText = try? String(contentsOf: grandchildPIDFile, encoding: .utf8),
               let parsed = pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)),
               parsed > 0
            {
                grandchildPID = parsed
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let gpid = try #require(grandchildPID)

        #expect(kill(relayPID, SIGTERM) == 0)

        let exitDeadline = Date().addingTimeInterval(5)
        var relayStatus: Int32?
        while Date() < exitDeadline {
            if let status = VPhoneDetachedProcess.exitStatus(pid: relayPID) {
                relayStatus = status
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let status = try #require(relayStatus)
        #expect(VPhoneDetachedProcess.describe(status: status) == "exit 42")
        #expect((try? String(contentsOf: markerFile, encoding: .utf8)) == "TERM")

        let reapDeadline = Date().addingTimeInterval(1)
        var grandchildGone = false
        while Date() < reapDeadline {
            if kill(gpid, 0) != 0, errno == ESRCH {
                grandchildGone = true
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(grandchildGone)
    }
}
