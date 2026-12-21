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

    private func verifyForegroundSIGTERMForwarding(blockSIGTERMInCaller: Bool) throws {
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
        let childPIDFile = dir.appendingPathComponent("child.pid")
        let grandchildPIDFile = dir.appendingPathComponent("grandchild.pid")
        let grandchildPIDTmp = dir.appendingPathComponent("grandchild.pid.tmp")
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

        var args = Array(CommandLine.arguments.dropFirst())
        if args.first == "--block-sigterm" {
            args.removeFirst()
            var blocked = sigset_t()
            sigemptyset(&blocked)
            sigaddset(&blocked, SIGTERM)
            pthread_sigmask(SIG_BLOCK, &blocked, nil)
        }
        let status = try VPhoneProcessRunner.runForeground(
            URL(fileURLWithPath: args[0]),
            Array(args.dropFirst()),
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
        try #require(compile.succeeded, "swiftc failed: \(compile.stderr)")

        try Data().write(to: logURL)
        // Outer /bin/sh spawns a background grandchild in the same process group
        // and traps TERM only to wait on it without killing it. The grandchild
        // can receive SIGTERM and exit 42 only when runForeground signals the
        // entire child process group (`kill(-pid, SIGTERM)`).
        let grandchildScriptFile = dir.appendingPathComponent("grandchild.sh")
        let grandchildScript = """
        trap 'printf TERM > "\(markerFile.path)"; exit 42' TERM
        echo $$ > "\(grandchildPIDTmp.path)"
        /bin/mv "\(grandchildPIDTmp.path)" "\(grandchildPIDFile.path)"
        while :; do /bin/sleep 0.05; done
        """
        try grandchildScript.write(to: grandchildScriptFile, atomically: true, encoding: .utf8)
        let script = """
        echo $$ > "\(childPIDFile.path)"
        /bin/sh "\(grandchildScriptFile.path)" &
        child=$!
        trap 'wait "$child"; exit $?' TERM
        while [ ! -f "\(grandchildPIDFile.path)" ]; do /bin/sleep 0.01; done
        echo ready
        wait "$child"
        exit $?
        """
        var relayArgs = ["/bin/sh", "-c", script]
        if blockSIGTERMInCaller {
            relayArgs.insert("--block-sigterm", at: 0)
        }
        let relayPID = try VPhoneDetachedProcess.spawn(
            executable: relayBin,
            arguments: relayArgs,
            logFile: logURL,
            disclaim: false,
        )
        var relayReaped = false
        var childPID: pid_t?
        var grandchildPID: pid_t?
        var grandchildGone = false
        defer {
            if !relayReaped {
                _ = kill(relayPID, SIGKILL)
                var waitStatus: Int32 = 0
                while waitpid(relayPID, &waitStatus, 0) < 0, errno == EINTR {}
            }
            if !grandchildGone {
                if let cpid = childPID {
                    _ = kill(-cpid, SIGKILL)
                    _ = kill(cpid, SIGKILL)
                }
                if let gpid = grandchildPID {
                    _ = kill(gpid, SIGKILL)
                }
            }
        }

        let readyDeadline = Date().addingTimeInterval(5)
        while Date() < readyDeadline {
            let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            if logText.contains("ready\n"),
               let childText = try? String(contentsOf: childPIDFile, encoding: .utf8),
               let parsedChild = pid_t(childText.trimmingCharacters(in: .whitespacesAndNewlines)),
               parsedChild > 0,
               let grandchildText = try? String(contentsOf: grandchildPIDFile, encoding: .utf8),
               let parsedGrandchild = pid_t(grandchildText.trimmingCharacters(in: .whitespacesAndNewlines)),
               parsedGrandchild > 0
            {
                childPID = parsedChild
                grandchildPID = parsedGrandchild
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let cpid = try #require(childPID)
        let gpid = try #require(grandchildPID)
        #expect(gpid != cpid)

        #expect(kill(relayPID, SIGTERM) == 0)

        let exitDeadline = Date().addingTimeInterval(5)
        var relayStatus: Int32?
        while Date() < exitDeadline {
            if let status = VPhoneDetachedProcess.exitStatus(pid: relayPID) {
                relayReaped = true
                relayStatus = status
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let status = try #require(relayStatus)
        #expect(VPhoneDetachedProcess.describe(status: status) == "exit 42")
        #expect((try? String(contentsOf: markerFile, encoding: .utf8)) == "TERM")

        let reapDeadline = Date().addingTimeInterval(1)
        while Date() < reapDeadline {
            if kill(gpid, 0) != 0, errno == ESRCH {
                grandchildGone = true
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(grandchildGone)
    }

    @Test func `run foreground without inherited descriptors forwards SIGTERM to child process group`() throws {
        try verifyForegroundSIGTERMForwarding(blockSIGTERMInCaller: false)
    }

    @Test func `run foreground forwards SIGTERM when caller starts with SIGTERM blocked`() throws {
        try verifyForegroundSIGTERMForwarding(blockSIGTERMInCaller: true)
    }
}
