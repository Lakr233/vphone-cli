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
    public static func runCapturing(
        _ executable: URL,
        _ args: [String],
        cwd: URL? = nil,
        env: [String: String]? = nil,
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

    /// Run `executable args` as a controlling-terminal FOREGROUND job.
    ///
    /// Foundation spawns children in a new process group, which leaves them in
    /// the *background* of the terminal — an interactive program they run (e.g.
    /// `sudo`) then can't disable echo or read the tty (the password shows and
    /// isn't delivered). This hands the terminal to the child's group via
    /// `tcsetpgrp` for the duration, so sudo owns the tty and reads the password
    /// directly; our process never sees it. Our foreground group is restored on
    /// return. Falls back to a plain inherited run when there is no tty.
    public static func runForeground(
        _ executable: URL,
        _ args: [String],
        cwd: URL? = nil,
        env: [String: String]? = nil,
        echo: Bool = true,
        inheritedFileDescriptors: [Int32] = [],
    ) throws -> Int32 {
        if !inheritedFileDescriptors.isEmpty {
            return try runForegroundWithInheritedDescriptors(
                executable,
                args,
                cwd: cwd,
                env: env,
                echo: echo,
                inheritedFileDescriptors: inheritedFileDescriptors,
            )
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = args
        if let cwd {
            process.currentDirectoryURL = cwd
        }
        if let env {
            process.environment = env
        }
        // When echo is false, suppress the child's normal output — but it still
        // becomes the terminal's foreground group below, so an interactive sudo
        // it runs still prompts/reads via /dev/tty (independent of stdout/stderr).
        if !echo {
            let devNull = FileHandle.nullDevice
            process.standardOutput = devNull
            process.standardError = devNull
        }

        var ttyFD = FileHandle.standardInput.fileDescriptor
        var openedTTY = false
        if isatty(ttyFD) == 0 {
            let fd = open("/dev/tty", O_RDWR)
            guard fd >= 0 else {
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus
            }
            ttyFD = fd
            openedTTY = true
        }

        let savedFg = tcgetpgrp(ttyFD)
        // tcsetpgrp from a background group would raise SIGTTOU/SIGTTIN (default:
        // stop). Ignore them while we juggle the foreground group.
        let prevTTOU = signal(SIGTTOU, SIG_IGN)
        let prevTTIN = signal(SIGTTIN, SIG_IGN)
        defer {
            signal(SIGTTOU, prevTTOU)
            signal(SIGTTIN, prevTTIN)
            if openedTTY {
                close(ttyFD)
            }
        }

        try process.run()
        _ = tcsetpgrp(ttyFD, process.processIdentifier) // hand the tty to the child
        process.waitUntilExit()
        if savedFg > 0 {
            _ = tcsetpgrp(ttyFD, savedFg)
        } // take it back
        return process.terminationStatus
    }

    /// Runs `executable args` via `posix_spawn` so explicitly listed file
    /// descriptors remain open in the child (Foundation's `Process` uses
    /// `POSIX_SPAWN_CLOEXEC_DEFAULT` without inheriting extra descriptors).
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

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)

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
        // Forward SIGINT and SIGTERM to the child's process group while
        // waiting so signaling vphone-cli (especially without a TTY, such as
        // under --detach, Launchpad, or CI) cleanly terminates vphone-hv
        // instead of killing vphone-cli and orphaning the child with a dead
        // inherited descriptor. Installed after posix_spawn so the child
        // inherits the caller's original signal dispositions.
        let childPID = pid
        let prevINT = signal(SIGINT, SIG_IGN)
        let prevTERM = signal(SIGTERM, SIG_IGN)
        let signalQueue = DispatchQueue(label: "com.vphone.process-runner.signal-forward")
        let forwardSignal: @Sendable (Int32) -> Void = { sig in
            if kill(-childPID, sig) != 0, errno == ESRCH {
                _ = kill(childPID, sig)
            }
        }
        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        intSource.setEventHandler { forwardSignal(SIGINT) }
        intSource.resume()
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        termSource.setEventHandler { forwardSignal(SIGTERM) }
        termSource.resume()
        defer {
            intSource.cancel()
            termSource.cancel()
            signal(SIGINT, prevINT)
            signal(SIGTERM, prevTERM)
        }

        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR {
                break
            }
        }
        if hasTTY, savedFg > 0 {
            _ = tcsetpgrp(ttyFD, savedFg)
        }
        if (status & 0x7f) == 0 {
            return (status >> 8) & 0xff
        }
        return status & 0x7f
    }
}
