import Darwin
import Dispatch
import Foundation

// MARK: - VPhoneProcessResult

public struct VPhoneProcessResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var succeeded: Bool {
        exitCode == 0
    }
}

// MARK: - VPhoneProcessTimeout

/// A `runCapturing` call with a `timeout` whose child did not exit in time.
/// The child was sent SIGTERM and then SIGKILL; `stdout` and `stderr` hold
/// what it printed before that, when its pipes closed.
public struct VPhoneProcessTimeout: Error, CustomStringConvertible, Sendable {
    public let executable: String
    public let seconds: TimeInterval
    public let stdout: String
    public let stderr: String

    public var description: String {
        "\(executable) did not finish within \(Int(seconds.rounded())) seconds and was stopped"
    }
}

// MARK: - VPhoneProcessRunner

public enum VPhoneProcessRunner {
    /// A reader records its result before leaving the drain group. The lock
    /// protects the result across the reader and caller threads.
    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Data, Error> = .success(Data())

        func read(from handle: FileHandle) {
            defer { try? handle.close() }
            let result = Result { try handle.readToEnd() ?? Data() }
            lock.lock()
            self.result = result
            lock.unlock()
        }

        func take() throws -> Data {
            lock.lock()
            defer { lock.unlock() }
            return try result.get()
        }
    }

    /// Run `executable args` to completion, capturing stdout/stderr.
    /// Throws if the process cannot be launched or an output pipe cannot be
    /// read; a nonzero exit is returned in the result, not thrown.
    ///
    /// Both pipes are drained concurrently. Blocking readers observe EOF
    /// independently of FileHandle readability-handler notifications.
    ///
    /// `timeout` bounds the run for a child that can wait on something no one
    /// may ever answer, such as a privacy prompt on the screen of an
    /// unattended Mac. When it elapses the child gets SIGTERM, then SIGKILL,
    /// and the call throws `VPhoneProcessTimeout`. nil waits as long as the
    /// child runs.
    public static func runCapturing(
        _ executable: URL,
        _ args: [String],
        cwd: URL? = nil,
        env: [String: String]? = nil,
        timeout: TimeInterval? = nil,
    ) throws -> VPhoneProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        if let cwd {
            process.currentDirectoryURL = cwd
        }
        if let env {
            process.environment = env
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let exited = DispatchSemaphore(value: 0)
        if timeout != nil {
            process.terminationHandler = { _ in exited.signal() }
        }

        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()
        try process.run()
        for (handle, box) in [
            (outPipe.fileHandleForReading, outBox),
            (errPipe.fileHandleForReading, errBox),
        ] {
            group.enter()
            Thread.detachNewThread {
                box.read(from: handle)
                group.leave()
            }
        }
        if let timeout, exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 5)
            }
            // A child that outlives SIGKILL is stuck in the kernel and keeps
            // its pipes open, so the readers are not waited for past a second.
            let drained = group.wait(timeout: .now() + 1) == .success
            throw VPhoneProcessTimeout(
                executable: executable.lastPathComponent,
                seconds: timeout,
                stdout: drained ? String(decoding: (try? outBox.take()) ?? Data(), as: UTF8.self) : "",
                stderr: drained ? String(decoding: (try? errBox.take()) ?? Data(), as: UTF8.self) : "",
            )
        }
        process.waitUntilExit()
        group.wait()

        return VPhoneProcessResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: try outBox.take(), as: UTF8.self),
            stderr: String(decoding: try errBox.take(), as: UTF8.self),
        )
    }

    // `runCountingTarPipe` lived here: a two-stage `/usr/bin/tar` pipe with a
    // byte counter between the stages, used only by `vm export` and
    // `vm import`. Both now pack and unpack in-process through
    // `VPhoneArchiveKit`, which counts its own bytes, so the helper had no
    // callers left. It is gone rather than kept: a public convenience for
    // spawning tar is an invitation to shell out again, and the point of the
    // migration was that a machine with no `zstd(1)` on PATH can still import
    // a `.tzst`. The `/usr/bin/tar` call sites left in FirmwarePatcher unpack
    // onto a mounted guest volume with --preserve-permissions; none of them
    // ever went through here.

    /// Run `executable args`, inheriting the parent's stdout/stderr so output
    /// streams live to the terminal (for long-running tools: downloads, restore,
    /// CFW install). Returns the child's exit status; throws only on spawn failure.
    /// When `echo` is false, the child's stdout/stderr are redirected to the null
    /// device so nothing reaches the terminal; the exit status is still returned.
    public static func runStreaming(
        _ executable: URL,
        _ args: [String],
        cwd: URL? = nil,
        env: [String: String]? = nil,
        echo: Bool = true,
    ) throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        if let cwd {
            process.currentDirectoryURL = cwd
        }
        if let env {
            process.environment = env
        }

        if !echo {
            let devNull = FileHandle.nullDevice
            process.standardOutput = devNull
            process.standardError = devNull
        }
        // When echo is true: no pipe redirection → child inherits our stdio (live streaming).

        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Signals forwarded from this process to the foreground child's process group.
    private static let foregroundForwardedSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP, SIGQUIT]

    /// Run `executable args` as a controlling-terminal FOREGROUND job.
    ///
    /// Spawns the child in its own process group (`POSIX_SPAWN_SETPGROUP`) and
    /// hands the controlling terminal to it via `tcsetpgrp` when a tty is
    /// available, restoring our foreground group on return. Stop signals
    /// (`SIGINT`, `SIGTERM`, `SIGHUP`, `SIGQUIT`) sent to this process are
    /// forwarded to the child's process group over a `kqueue` so non-TTY
    /// callers (Launchpad, `--detach`, CI) never orphan the child.
    public static func runForeground(
        _ executable: URL,
        _ args: [String],
        cwd: URL? = nil,
        env: [String: String]? = nil,
        echo: Bool = true,
        inheritedFileDescriptors: [Int32] = [],
    ) throws -> Int32 {
        try runForegroundWithInheritedDescriptors(
            executable,
            args,
            cwd: cwd,
            env: env,
            echo: echo,
            inheritedFileDescriptors: inheritedFileDescriptors,
        )
    }

    /// Runs `executable args` via `posix_spawn` in its own process group,
    /// optionally keeping extra file descriptors open in the child and
    /// forwarding stop signals to the child's process group until it exits.
    private static func runForegroundWithInheritedDescriptors(
        _ executable: URL,
        _ args: [String],
        cwd: URL?,
        env: [String: String]?,
        echo: Bool,
        inheritedFileDescriptors: [Int32],
    ) throws -> Int32 {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO)
        if echo {
            posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO)
            posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        }
        for fd in inheritedFileDescriptors where fd >= 0 {
            _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD, 0) & ~FD_CLOEXEC)
            posix_spawn_file_actions_addinherit_np(&actions, fd)
        }
        if let cwd {
            if #available(macOS 26.0, *) {
                posix_spawn_file_actions_addchdir(&actions, cwd.path)
            } else {
                posix_spawn_file_actions_addchdir_np(&actions, cwd.path)
            }
        }

        let queue = kqueue()
        guard queue >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(queue) }

        // Ignore forwarded signals in this process *before* posix_spawn so no
        // signal arriving during spawn can terminate us and orphan the child.
        // Any signal not already ignored (SIG_DFL or a caught handler, both of
        // which exec resets to SIG_DFL) is restored to SIG_DFL and unblocked in
        // the child via POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK so a
        // caller running on a thread with blocked signals cannot mask forwarded
        // stop signals in the child; an inherited SIG_IGN stays ignored.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        var childMask = sigset_t()
        pthread_sigmask(0, nil, &childMask)
        let sigIgnBits = unsafeBitCast(SIG_IGN, to: Int.self)
        var previousActions: [(Int32, sigaction)] = []
        previousActions.reserveCapacity(foregroundForwardedSignals.count)
        var signalChanges: [kevent] = []
        signalChanges.reserveCapacity(foregroundForwardedSignals.count)
        for number in foregroundForwardedSignals {
            var previous = sigaction()
            sigaction(number, nil, &previous)
            previousActions.append((number, previous))
            if unsafeBitCast(previous.__sigaction_u, to: Int.self) != sigIgnBits {
                sigaddset(&defaults, number)
                sigdelset(&childMask, number)
            }
            var ignore = sigaction()
            ignore.__sigaction_u.__sa_handler = SIG_IGN
            sigaction(number, &ignore, nil)
            signalChanges.append(kevent(
                ident: UInt(number),
                filter: Int16(EVFILT_SIGNAL),
                flags: UInt16(EV_ADD),
                fflags: 0,
                data: 0,
                udata: nil,
            ))
        }
        defer {
            for (number, action) in previousActions {
                var restored = action
                sigaction(number, &restored, nil)
            }
        }
        guard kevent(queue, signalChanges, Int32(signalChanges.count), nil, 0, nil) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK),
        )
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &childMask)

        var argv = ([executable.path] + args).map { strdup($0) }
        argv.append(nil)
        defer { for ptr in argv { free(ptr) } }

        var ownedEnvp: [UnsafeMutablePointer<CChar>?]?
        if let env {
            var pairs = env.map { strdup("\($0.key)=\($0.value)") }
            pairs.append(nil)
            ownedEnvp = pairs
        }
        defer {
            if let pairs = ownedEnvp {
                for ptr in pairs { free(ptr) }
            }
        }

        var ttyFD = FileHandle.standardInput.fileDescriptor
        var openedTTY = false
        var hasTTY = isatty(ttyFD) != 0
        if !hasTTY {
            let fd = open("/dev/tty", O_RDWR)
            if fd >= 0 {
                ttyFD = fd
                openedTTY = true
                hasTTY = true
            }
        }
        let savedFg = hasTTY ? tcgetpgrp(ttyFD) : -1
        let prevTTOU = hasTTY ? signal(SIGTTOU, SIG_IGN) : nil
        let prevTTIN = hasTTY ? signal(SIGTTIN, SIG_IGN) : nil
        defer {
            if hasTTY {
                signal(SIGTTOU, prevTTOU)
                signal(SIGTTIN, prevTTIN)
            }
            if openedTTY {
                close(ttyFD)
            }
        }

        var pid: pid_t = 0
        let spawnResult: Int32 = if var customEnvp = ownedEnvp {
            posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &customEnvp)
        } else {
            posix_spawn(&pid, executable.path, &actions, &attributes, &argv, environ)
        }
        guard spawnResult == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(spawnResult))
        }

        if hasTTY {
            _ = tcsetpgrp(ttyFD, pid)
        }
        defer {
            if hasTTY, savedFg > 0 {
                _ = tcsetpgrp(ttyFD, savedFg)
            }
        }

        var childExit = kevent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil,
        )
        // ESRCH means the child has already exited and only needs to be reaped.
        var running = kevent(queue, &childExit, 1, nil, 0, nil) == 0
        while running {
            var event = kevent()
            let count = kevent(queue, nil, 0, &event, 1, nil)
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                break
            }
            if event.filter == Int16(EVFILT_SIGNAL) {
                let sig = Int32(event.ident)
                if kill(-pid, sig) != 0, errno == ESRCH {
                    _ = kill(pid, sig)
                }
            } else if event.filter == Int16(EVFILT_PROC) {
                running = false
            }
        }

        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR {
                break
            }
        }
        if (status & 0x7f) == 0 {
            return (status >> 8) & 0xff
        }
        return status & 0x7f
    }
}
