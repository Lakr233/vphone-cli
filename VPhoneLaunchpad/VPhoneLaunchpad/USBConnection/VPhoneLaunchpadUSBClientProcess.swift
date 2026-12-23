import Foundation
import VPhoneCoreKit

/// One running USB client. It holds one machine's connection to this Mac for
/// as long as it runs, so ending it detaches the machine.
///
/// It is started responsible for itself, so macOS does not attribute it to
/// Launchpad. Should Launchpad crash or be killed, a second process, which
/// waits on a pipe only Launchpad holds open, ends the client: no connection
/// stays behind that nothing shows.
final nonisolated class VPhoneLaunchpadUSBClientProcess: Sendable {
    private let child: VPhoneLaunchpadChildProcess
    private let output: Output
    private let watchdog: Watchdog

    /// Checks `app` once more and starts it on the server at `port`.
    init(
        app: URL,
        identity: VPhoneLaunchpadUSBClientIdentity,
        endpoint: VPhoneLaunchpadUSBService.Endpoint,
        log: URL,
    ) throws {
        let client = try VPhoneLaunchpadUSBClientCheck.app(app, identity)
        let output = Output()
        let child = try VPhoneLaunchpadChildProcess(
            executable: client.executable,
            arguments: [
                "--remote", "127.0.0.1", "--tcp-port", "\(endpoint.port)",
                "attach", "--busid", endpoint.busID,
            ],
            logFile: log,
            onLine: output.append,
        )
        do {
            watchdog = try Watchdog(client: child.processIdentifier, executable: client.executable)
            try Self.checkStarted(child, identity)
        } catch {
            child.kill()
            throw error
        }
        self.child = child
        self.output = output
    }

    /// One that has already exited is not a failed check: its status says why.
    private static func checkStarted(
        _ child: VPhoneLaunchpadChildProcess,
        _ identity: VPhoneLaunchpadUSBClientIdentity,
    ) throws {
        do {
            try VPhoneLaunchpadUSBClientCheck.process(child.processIdentifier, identity)
        } catch {
            for _ in 0 ..< 20 where child.isRunning {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if child.isRunning {
                throw error
            }
        }
    }

    var isRunning: Bool {
        child.isRunning
    }

    /// The exit status: 0 after `stop`, 1 with an error in `lastLine`.
    func wait() async -> Int32 {
        let status = await child.wait()
        watchdog.end()
        return status
    }

    /// Ends the client, which detaches the device first. One that does not
    /// end in time is killed.
    func stop(timeout: Duration = .seconds(5)) async {
        child.terminate()
        let deadline = ContinuousClock.now + timeout
        while child.isRunning, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        child.kill()
        _ = await wait()
    }

    /// The last thing the client printed, without its `error: `.
    var lastLine: String? {
        output.lastLine
    }

    // MARK: - Output

    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var line: String?

        func append(_ text: String) {
            let text = text.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty {
                lock.withLock { line = String(text.prefix(500)) }
            }
        }

        var lastLine: String? {
            lock.withLock { line.map { $0.hasPrefix("error: ") ? String($0.dropFirst("error: ".count)) : $0 } }
        }
    }

    // MARK: - Watchdog

    /// `/bin/sh` reading a pipe nobody writes to. The read ends when the last
    /// writer, Launchpad, is gone. It then ends the client, if that process ID
    /// is still the client's.
    private final class Watchdog: @unchecked Sendable {
        private static let script = """
        while read -r _; do :; done
        for signal in TERM KILL; do
            [ "$(/bin/ps -o comm= -p "$1")" = "$2" ] || exit 0
            kill -s "$signal" "$1"
            sleep 5
        done
        """

        private let lock = NSLock()
        private let pipe = Pipe()
        private var pid: pid_t?

        init(client: pid_t, executable: URL) throws {
            // Nothing else Launchpad starts may keep the pipe open.
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
            pid = try VPhoneDetachedProcess.spawn(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", Self.script, "vphone-usb-watchdog", "\(client)", executable.path],
                logFile: URL(fileURLWithPath: "/dev/null"),
                disclaim: true,
                standardInput: pipe.fileHandleForReading.fileDescriptor,
            )
            try? pipe.fileHandleForReading.close()
        }

        /// Killed before the pipe closes, so it does not act.
        func end() {
            let pid = lock.withLock {
                defer { self.pid = nil }
                return self.pid
            }
            guard let pid else {
                return
            }
            kill(pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            try? pipe.fileHandleForWriting.close()
        }

        deinit {
            end()
        }
    }
}
