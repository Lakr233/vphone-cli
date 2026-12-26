import Darwin
import Foundation
import os
import VPhoneCoreKit

// MARK: - Host Link Client

/// Plugs the machine's host link adapter into this Mac: it starts usbip-macos
/// on the adapter's port, so `vm launch` needs no second command. The client
/// is the release Launchpad installs, Launchpad's copy or one in
/// Applications, checked on disk before every start and once more as a
/// process before it runs, as Launchpad checks it (`VPhoneUSBClientCheck`).
/// Without one, the log says how to attach the adapter by hand.
///
/// The adapter belongs to the engine, not to a session: it stays plugged in
/// while the guest restarts. So there is one client for the process, kept
/// through `teardownForRestart`, and `start` again for the next session does
/// nothing. A client that exits while vphone-hv runs is started again, after
/// a delay that grows while clients keep exiting at once, so a failing
/// client does not spin. `stop` ends it when the app quits, and the exit
/// handler when vphone-hv exits without quitting.
@MainActor
final class VPhoneHostLinkClient {
    static let shared = VPhoneHostLinkClient()

    /// A client that ran this long ran its course and is replaced at once.
    private static let healthyRun: Duration = .seconds(60)
    private static let firstRetryDelay: Duration = .seconds(5)
    private static let maxRetryDelay: Duration = .seconds(60)

    /// The engine listens on the port of the first session for as long as it
    /// runs, so this is that one.
    private var port: UInt16?
    private var session: pid_t?
    private var sessionStart: ContinuousClock.Instant?
    private var retryTask: Task<Void, Never>?
    private var retryDelay: Duration = .zero
    private var reportedMissingClient = false
    private var stopped = false

    private init() {
        _ = registerExitCleanup
    }

    /// Starts the client for the adapter on `port`, unless it runs already.
    /// `port` is the one the engine listens on (`hostLinkPort`): on a port
    /// another process listens on, the client would take that process's
    /// adapter, and stopping this machine would unplug it.
    func start(port: UInt16) {
        guard !stopped else { return }
        if self.port == nil {
            self.port = port
        }
        guard session == nil, retryTask == nil else { return }
        launch()
    }

    /// Ends the client and starts no other: the app is quitting. A guest
    /// restart keeps the client (`teardownForRestart` does not call this).
    func stop() {
        stopped = true
        retryTask?.cancel()
        retryTask = nil
        hostLinkClientPID.withLock { pid in
            if pid > 0 { kill(pid, SIGTERM) }
        }
    }

    // MARK: - Session

    private func launch() {
        guard !stopped, let port else { return }
        let identity = VPhoneUSBClientIdentity.current
        let version = VPhoneUSBClientRelease.current.version
        let apps = VPhoneUSBClientLocation.apps(named: identity.appName)
        guard let client = VPhoneUSBClientCheck.find(apps, identity, version: version) else {
            if !reportedMissingClient {
                reportedMissingClient = true
                print("[host-link] usbip-macos \(version) not found, or it failed its check, in "
                    + "\(apps.map(\.path).joined(separator: ", ")); plug the adapter in with: "
                    + "usbip-macos -r 127.0.0.1 -p \(port) attach --busid 1-1")
            }
            return
        }
        let pid: pid_t
        do {
            pid = try VPhoneDetachedProcess.spawn(
                executable: client.executable,
                arguments: ["--remote", "127.0.0.1", "--tcp-port", "\(port)", "attach", "--busid", "1-1"],
                logFile: Self.logFile,
                disclaim: true,
                suspended: true,
            )
        } catch {
            print("[host-link] cannot start usbip-macos: \(error.localizedDescription)")
            scheduleRetry(ranFor: .zero)
            return
        }
        // The file could have been replaced between its check and the start.
        do {
            try VPhoneUSBClientCheck.process(pid, identity)
        } catch {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            print("[host-link] usbip-macos was not run: \(error)")
            return
        }
        kill(pid, SIGCONT)
        session = pid
        sessionStart = .now
        hostLinkClientPID.withLock { $0 = pid }
        Thread.detachNewThread {
            // Waits without reaping, so the pid stays the client's until it is
            // cleared: the exit handler never signals a pid the system has
            // given to another process.
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
            hostLinkClientPID.withLock { if $0 == pid { $0 = 0 } }
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            let ended = status
            Task { @MainActor in VPhoneHostLinkClient.shared.sessionDidEnd(pid, status: ended) }
        }
        print("[host-link] plugging the adapter into this Mac: \(client.executable.path) on 127.0.0.1:\(port)")
    }

    private func sessionDidEnd(_ pid: pid_t, status: Int32) {
        guard session == pid else { return }
        session = nil
        let ranFor = sessionStart.map { ContinuousClock.now - $0 } ?? .zero
        let signal = status & 0x7F
        print("[host-link] usbip-macos exited with \(signal == 0 ? "status \((status >> 8) & 0xFF)" : "signal \(signal)")")
        guard !stopped else { return }
        scheduleRetry(ranFor: ranFor)
    }

    private func scheduleRetry(ranFor: Duration) {
        retryDelay = ranFor >= Self.healthyRun
            ? .zero
            : min(max(retryDelay * 2, Self.firstRetryDelay), Self.maxRetryDelay)
        if retryDelay > .zero {
            print("[host-link] trying again in \(Int(retryDelay.components.seconds)) s")
        }
        retryTask = Task { [weak self, retryDelay] in
            try? await Task.sleep(for: retryDelay)
            guard !Task.isCancelled, let self else { return }
            retryTask = nil
            launch()
        }
    }

    /// The machine's log: `vm launch` opens it as vphone-hv's standard output,
    /// and the client appends to it. A terminal works too; anything else, such
    /// as a pipe, which a client could block on, gets /dev/null.
    private static let logFile: URL = {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var status = stat()
        let named = path.withUnsafeMutableBytes { fcntl(STDOUT_FILENO, F_GETPATH, $0.baseAddress!) } != -1
        guard named, fstat(STDOUT_FILENO, &status) == 0,
              [S_IFREG, S_IFCHR].contains(status.st_mode & S_IFMT)
        else {
            return URL(fileURLWithPath: "/dev/null")
        }
        return URL(fileURLWithPath: path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
    }()
}

// MARK: - Exit Cleanup

/// The running client's pid, or 0. The guest's stop ends vphone-hv with
/// `exit()`, which skips `applicationWillTerminate` but runs atexit handlers,
/// on whichever thread called `exit()`. The handler signals under the lock,
/// and the reaper clears the pid under it before reaping the client. A client
/// left behind would end on its own once the adapter's connection closes.
private let hostLinkClientPID = OSAllocatedUnfairLock<pid_t>(initialState: 0)

private let registerExitCleanup: Void = {
    atexit {
        hostLinkClientPID.withLock { pid in
            if pid > 0 { kill(pid, SIGTERM) }
        }
    }
}()
