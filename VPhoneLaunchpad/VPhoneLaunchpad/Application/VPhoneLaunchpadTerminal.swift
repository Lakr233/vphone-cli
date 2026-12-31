import AppKit
import Darwin
import GhosttyTerminal
import VPhoneCoreKit
import VPhoneInterfaceKit

// MARK: - Theme

/// The one terminal look for every console and log. The light palette is the
/// project's; the dark side keeps the same ANSI colours. The terminal view
/// picks the side from its appearance.
enum VPhoneLaunchpadTerminalTheme {
    static let configuration = TerminalConfiguration {
        $0.withCursorStyle(.block)
        $0.withCursorStyleBlink(true)
        $0.withFontSize(10)
        $0.withFontThicken(true)
        $0.withCustom("window-padding-color", "extend")
        // The default background is clear: the sheet or window shows through.
        $0.withBackgroundOpacity(0)
    }

    static let theme = TerminalTheme(
        light: TerminalConfiguration {
            $0.withBackground("feffff")
            $0.withForeground("000000")
            $0.withCursorColor("98989d")
            $0.withCursorText("ffffff")
            $0.withSelectionBackground("abd8ff")
            $0.withSelectionForeground("000000")
            palette(&$0)
        },
        dark: TerminalConfiguration {
            $0.withBackground("1e1e1e")
            $0.withForeground("ffffff")
            $0.withCursorColor("98989d")
            $0.withCursorText("000000")
            $0.withSelectionBackground("3f638b")
            $0.withSelectionForeground("ffffff")
            palette(&$0)
        },
    )

    private static func palette(_ builder: inout TerminalConfiguration.Builder) {
        let colors = [
            "#1a1a1a", "#cc372e", "#26a439", "#cdac08", "#0869cb", "#9647bf", "#479ec2", "#98989d",
            "#464646", "#ff453a", "#32d74b", "#e5bc00", "#0a84ff", "#bf5af2", "#69c9f2", "#ffffff",
        ]
        for (index, color) in colors.enumerated() {
            builder.withPalette(index, color: color)
        }
    }
}

// MARK: - Log terminal

/// A log file shown in a Ghostty terminal.
///
/// The file is the only source. The view replays its tail once its surface is
/// up and follows it off the main actor while it stays in a window; Ghostty
/// parses on its own queue. No output passes through the app model, so a
/// chatty guest or restore never updates another view. Keystrokes go
/// nowhere: the terminal is read only.
final class VPhoneLaunchpadLogTerminalView: NSView {
    private let url: URL
    private let terminal = VPhoneLaunchpadTerminalView(frame: .zero)
    private let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
    private var follower: Task<Void, Never>?
    private var hasFollowed = false

    init(url: URL) {
        self.url = url
        super.init(frame: .zero)
        embed(terminal)
        terminal.delegate = self
        // Before the controller, which is what makes a surface: the default
        // backend would start a shell.
        terminal.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
        terminal.controller = TerminalController(
            theme: VPhoneLaunchpadTerminalTheme.theme,
            terminalConfiguration: VPhoneLaunchpadTerminalTheme.configuration,
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    deinit {
        follower?.cancel()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateFollower()
    }

    private func updateFollower() {
        guard window != nil else {
            follower?.cancel()
            follower = nil
            return
        }
        // A session holds little of what it is given before it has a
        // surface, so the replay waits for one.
        guard follower == nil, terminal.hasSurface else { return }
        if hasFollowed {
            session.receive("\u{1B}c")
        }
        hasFollowed = true
        follower = Task { [url, session] in
            #if DEBUG
                if VPhoneLaunchpadPreview.isActive {
                    session.receive(VPhoneLaunchpadPreview.log(for: url).joined(separator: "\r\n"))
                    return
                }
            #endif
            await VPhoneLaunchpadLogTail.follow(url, into: session)
        }
    }
}

extension VPhoneLaunchpadLogTerminalView: TerminalSurfaceLifecycleDelegate {
    func terminalDidAttachSurface(_: TerminalSurface) {
        terminal.hasSurface = true
        updateFollower()
    }

    func terminalDidDetachSurface() {
        terminal.hasSurface = false
    }
}

/// The terminal in a sheet with one button: a click selects text in it, but
/// it does not take the keyboard when the sheet opens, and Escape still
/// closes the sheet.
private final class VPhoneLaunchpadTerminalView: TerminalView {
    var hasSurface = false

    override var canBecomeKeyView: Bool {
        false
    }

    override func keyDown(with event: NSEvent) {
        if isEscape(event) {
            window?.performKeyEquivalent(with: event)
        } else {
            super.keyDown(with: event)
        }
    }

    /// Ghostty binds Escape and would take it here, ahead of the sheet.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        !isEscape(event) && super.performKeyEquivalent(with: event)
    }

    private func isEscape(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.charactersIgnoringModifiers == "\u{1B}"
    }
}

// MARK: - Tail

/// Follows a log file into a terminal session until the task is cancelled.
/// Polls, like the child process's own tail: the writer may be a process an
/// earlier Launchpad session started.
nonisolated enum VPhoneLaunchpadLogTail {
    /// How much of an existing log the terminal replays when it opens.
    static let replayBytes: UInt64 = 4 << 20
    static let chunkBytes = 1 << 20

    @concurrent
    static func follow(_ url: URL, into session: InMemoryTerminalSession) async {
        var file: UInt64?
        var offset: UInt64 = 0
        var newline = VPhoneLaunchpadNewlineTranslator()
        var reportedMissing = false

        while !Task.isCancelled {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
               let number = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
               let size = (attributes[.size] as? NSNumber)?.uint64Value,
               // A quiet log costs one stat a poll: it is opened only once
               // it has grown or been replaced.
               file != number || size != offset,
               let handle = try? FileHandle(forReadingFrom: url)
            {
                // A new run replaces the file. Start the terminal over.
                var skipsPartialLine = false
                if file != number || size < offset {
                    if file != nil || reportedMissing {
                        session.receive("\u{1B}c")
                    }
                    file = number
                    offset = size > replayBytes ? size - replayBytes : 0
                    skipsPartialLine = offset > 0
                    newline = VPhoneLaunchpadNewlineTranslator()
                }
                try? handle.seek(toOffset: offset)
                while !Task.isCancelled, var chunk = try? handle.read(upToCount: chunkBytes), !chunk.isEmpty {
                    offset += UInt64(chunk.count)
                    if skipsPartialLine {
                        guard let end = chunk.firstIndex(of: 0x0A) else {
                            continue
                        }
                        chunk = chunk[chunk.index(after: end)...]
                        skipsPartialLine = false
                    }
                    session.receive(newline.translate(chunk))
                }
                try? handle.close()
            } else if file == nil, !reportedMissing {
                reportedMissing = true
                session.receive("\u{1B}[2m\(String(localized: "No output yet."))\u{1B}[0m\r\n")
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}

// MARK: - SSH Ramdisk terminal

/// Interactive Ghostty terminal backed by a local PTY running `/usr/bin/ssh`
/// to a machine booted in SSH Ramdisk mode.
final class VPhoneLaunchpadSSHTerminalView: NSView, TerminalSurfaceClipboardConfirmationDelegate {
    private let session: VPhoneSSHRamdiskSession
    private let bridge = LaunchpadLocalPTYBridge()
    private let terminal = TerminalView(frame: .zero)
    private var connectTask: Task<Void, Never>?

    init(session: VPhoneSSHRamdiskSession) {
        self.session = session
        super.init(frame: .zero)
        terminal.delegate = self
        terminal.configuration = TerminalSurfaceOptions(backend: .inMemory(bridge.session))
        terminal.controller = TerminalController(
            theme: VPhoneLaunchpadTerminalTheme.theme,
            terminalConfiguration: VPhoneLaunchpadTerminalTheme.configuration,
        )
        embed(terminal)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, connectTask == nil {
            terminal.acquireProgrammaticFocus()
            startConnecting()
        }
    }

    func reconnect() {
        stop()
        bridge.session.receive("\u{1B}c")
        startConnecting()
    }

    func stop() {
        connectTask?.cancel()
        connectTask = nil
        bridge.stop()
    }

    private func startConnecting() {
        let sshSession = session
        let bridge = self.bridge
        connectTask = Task {
            bridge.session.receive("Waiting for iOS SSH Ramdisk on 127.0.0.1:\(sshSession.sshPort)...\r\n")
            while !Task.isCancelled {
                let ready = await Task.detached(priority: .utility) {
                    VPhoneSSHRamdiskBannerProbe.probe(port: sshSession.sshPort, timeoutSeconds: 1.0)
                }.value
                if ready { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !Task.isCancelled else { return }
            bridge.session.receive("Connecting via SSH...\r\n")
            bridge.startSSH(arguments: sshSession.sshArguments)
        }
    }

    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        request.respond(allow: request.kind == .paste)
    }
}

private nonisolated final class LaunchpadLocalPTYBridge: @unchecked Sendable {
    let session: InMemoryTerminalSession

    private let lock = NSLock()
    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var lastColumns: UInt16 = 80
    private var lastRows: UInt16 = 24

    private nonisolated final class WeakRef: @unchecked Sendable {
        weak var value: LaunchpadLocalPTYBridge?
    }

    init() {
        let ref = WeakRef()
        session = InMemoryTerminalSession(
            write: { data in ref.value?.writeInput(data) },
            resize: { viewport in
                ref.value?.resize(columns: UInt16(viewport.columns), rows: UInt16(viewport.rows))
            },
        )
        ref.value = self
    }

    deinit {
        stop()
    }

    func startSSH(arguments: [String]) {
        stop()

        var master: Int32 = -1
        var slave: Int32 = -1
        var ws = lock.withLock {
            winsize(ws_row: lastRows, ws_col: lastColumns, ws_xpixel: 0, ws_ypixel: 0)
        }
        guard openpty(&master, &slave, nil, nil, &ws) == 0 else {
            session.receive("\r\n[openpty failed: \(String(cString: strerror(errno)))]\r\n")
            return
        }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attr)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attr)
        }
        posix_spawn_file_actions_adddup2(&actions, slave, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, slave, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, slave, STDERR_FILENO)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID))

        let argvStrings = ["/usr/bin/ssh"] + arguments
        let cArgs = argvStrings.map { strdup($0) } + [nil]
        defer { for p in cArgs { free(p) } }

        let envStrings = [
            "TERM=xterm-256color",
            "LANG=en_US.UTF-8",
            "HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)",
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer { for p in cEnv { free(p) } }

        var pid: pid_t = -1
        let rc = posix_spawn(&pid, "/usr/bin/ssh", &actions, &attr, cArgs, cEnv)
        close(slave)
        guard rc == 0 else {
            close(master)
            session.receive("\r\n[ssh launch failed: \(String(cString: strerror(rc)))]\r\n")
            return
        }

        lock.withLock {
            masterFD = master
            childPID = pid
        }

        let reader = Thread { [weak self] in
            self?.readLoop(fd: master, pid: pid)
        }
        reader.name = "vphone.launchpad.ramdisk-pty"
        reader.start()
    }

    func stop() {
        let (fd, pid): (Int32, pid_t) = lock.withLock {
            let f = masterFD
            let p = childPID
            masterFD = -1
            childPID = -1
            return (f, p)
        }
        if pid > 0 {
            _ = kill(pid, SIGHUP)
            _ = kill(pid, SIGTERM)
        }
        if fd >= 0 {
            close(fd)
        }
    }

    private func writeInput(_ data: Data) {
        let fd = lock.withLock { masterFD }
        guard fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let w = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if w <= 0 {
                    if w < 0 && errno == EINTR { continue }
                    break
                }
                offset += w
            }
        }
    }

    private func resize(columns: UInt16, rows: UInt16) {
        let fd: Int32 = lock.withLock {
            lastColumns = max(columns, 20)
            lastRows = max(rows, 5)
            return masterFD
        }
        guard fd >= 0 else { return }
        var ws = winsize(ws_row: max(rows, 5), ws_col: max(columns, 20), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &ws)
    }

    private func readLoop(fd: Int32, pid: pid_t) {
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                session.receive(Data(buf.prefix(n)))
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        lock.withLock {
            if masterFD == fd {
                masterFD = -1
                close(fd)
            }
            if childPID == pid {
                childPID = -1
            }
        }
        session.receive("\r\n[SSH session ended]\r\n")
    }
}
