import AppKit
import Darwin
import GhosttyTerminal
import VPhoneCoreKit
import VPhoneInterfaceKit

// MARK: - VPhoneRamdiskTerminalWindowController

/// AppKit SSH terminal window shown by `vphone-hv --ramdisk` in GUI mode.
///
/// Embeds a Ghostty terminal backed by a local PTY running `/usr/bin/ssh`
/// against `127.0.0.1:<sshPort>` once the guest SSH server announces its
/// `"SSH-2.0-"` greeting, with a toolbar button to copy the exact SSH command.
@MainActor
final class VPhoneRamdiskTerminalWindowController: NSObject, NSWindowDelegate {
    private let session: VPhoneSSHRamdiskSession
    private let vmName: String
    private var window: NSWindow?
    private var terminalController: VPhoneRamdiskSSHTerminalController?

    init(vmName: String, session: VPhoneSSHRamdiskSession) {
        self.vmName = vmName
        self.session = session
        super.init()
    }

    func showWindow() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let controller = VPhoneRamdiskSSHTerminalController(session: session)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 520),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false,
        )
        window.title = "\(vmName) — \(VPhoneLocalization.text("SSH Ramdisk"))"
        window.subtitle = "127.0.0.1:\(session.sshPort)"
        window.contentViewController = controller
        window.contentMinSize = NSSize(width: 480, height: 280)
        window.setContentSize(NSSize(width: 820, height: 520))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        let toolbar = NSToolbar(identifier: "VPhoneRamdiskTerminalToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar

        VPhoneAlert.hostWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        self.window = window
        self.terminalController = controller
    }

    func close() {
        terminalController?.stop()
        terminalController = nil
        window?.close()
        window = nil
    }

    func windowWillClose(_: Notification) {
        terminalController?.stop()
        terminalController = nil
        window = nil
    }

    @objc private func copySSHCommand(_: Any?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(session.sshCommandLine, forType: .string)
    }

    @objc private func reconnectSSH(_: Any?) {
        terminalController?.reconnect()
    }
}

extension VPhoneRamdiskTerminalWindowController: NSToolbarDelegate {
    private static let copyItemID = NSToolbarItem.Identifier("copySSH")
    private static let reconnectItemID = NSToolbarItem.Identifier("reconnectSSH")

    func toolbarAllowedItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.reconnectItemID, Self.copyItemID]
    }

    func toolbarDefaultItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.reconnectItemID, Self.copyItemID]
    }

    func toolbar(
        _: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar _: Bool,
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.copyItemID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = VPhoneLocalization.text("Copy SSH Command")
            item.paletteLabel = item.label
            item.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(copySSHCommand(_:))
            return item
        case Self.reconnectItemID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = VPhoneLocalization.text("Reconnect")
            item.paletteLabel = item.label
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(reconnectSSH(_:))
            return item
        default:
            return nil
        }
    }
}

// MARK: - VPhoneRamdiskSSHTerminalController

/// Ghostty terminal view backed by a local PTY running `/usr/bin/ssh`.
private final class VPhoneRamdiskSSHTerminalController: VPhoneViewController {
    private let session: VPhoneSSHRamdiskSession
    private let bridge = RamdiskLocalPTYBridge()
    private let terminal = TerminalView(frame: .zero)
    private var connectTask: Task<Void, Never>?

    init(session: VPhoneSSHRamdiskSession) {
        self.session = session
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.embed(VPhoneBackgroundView(NSColor(srgbRed: 0x1A / 255, green: 0x1A / 255, blue: 0x1A / 255, alpha: 1)))
        terminal.delegate = self
        terminal.controller = TerminalController(
            theme: VPhoneShellTerminalTheme.theme,
            terminalConfiguration: VPhoneShellTerminalTheme.configuration,
        )
        terminal.configuration = TerminalSurfaceOptions(backend: .inMemory(bridge.session))
        view.embed(terminal)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if connectTask == nil {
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
}

extension VPhoneRamdiskSSHTerminalController: TerminalSurfaceClipboardConfirmationDelegate {
    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        request.respond(allow: request.kind == .paste)
    }
}

// MARK: - RamdiskLocalPTYBridge

/// Spawns `/usr/bin/ssh` attached to a host PTY and bridges it to Ghostty's
/// `InMemoryTerminalSession`.
private final class RamdiskLocalPTYBridge: @unchecked Sendable {
    let session: InMemoryTerminalSession

    private let lock = NSLock()
    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var lastColumns: UInt16 = 80
    private var lastRows: UInt16 = 24

    private final class WeakRef: @unchecked Sendable {
        weak var value: RamdiskLocalPTYBridge?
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
        reader.name = "vphone.ramdisk.pty-reader"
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
        session.receive("\r\n[SSH session ended — click Reconnect to open a new session]\r\n")
    }
}
