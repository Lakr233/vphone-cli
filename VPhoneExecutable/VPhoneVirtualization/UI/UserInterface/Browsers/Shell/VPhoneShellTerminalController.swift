import AppKit
import GhosttyTerminal
import VPhoneInterfaceKit

// MARK: - Theme

/// The terminal's look. Both sides of the theme are the same dark palette:
/// this is a research instrument whose window sits beside the guest's screen,
/// not a document that should follow the system appearance.
enum VPhoneShellTerminalTheme {
    static let configuration = TerminalConfiguration {
        $0.withCursorStyle(.block)
        $0.withCursorStyleBlink(true)
        $0.withFontSize(11)
        $0.withCustom("window-padding-color", "extend")
    }

    static let theme = TerminalTheme(light: palette(), dark: palette())

    private static func palette() -> TerminalConfiguration {
        TerminalConfiguration {
            $0.withBackground("1a1a1a")
            $0.withForeground("ffffff")
            $0.withCursorColor("98989d")
            $0.withCursorText("1a1a1a")
            $0.withSelectionBackground("333333")
            $0.withSelectionForeground("ffffff")
            let colors = [
                "#1a1a1a", "#cc372e", "#26a439", "#cdac08", "#0869cb", "#9647bf", "#479ec2", "#98989d",
                "#464646", "#ff453a", "#32d74b", "#e5bc00", "#0a84ff", "#bf5af2", "#69c9f2", "#ffffff",
            ]
            for (index, color) in colors.enumerated() {
                $0.withPalette(index, color: color)
            }
        }
    }
}

// MARK: - The Session

/// Holds the terminal and the guest channel together.
///
/// Neither can be built first: the terminal needs somewhere to send what is
/// typed before a channel exists, and the channel needs the terminal to
/// deliver what the guest says. The box is what breaks that, and it is also
/// where the channel goes when the session ends, so a keystroke after the
/// fact reaches nothing instead of a closed connection.
final class VPhoneShellTerminalLink: @unchecked Sendable {
    let session: InMemoryTerminalSession

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var channel: VPhoneGuestShellChannel?
        private var isClosed = false

        func current() -> VPhoneGuestShellChannel? {
            lock.lock()
            defer { lock.unlock() }
            return channel
        }

        func set(_ channel: VPhoneGuestShellChannel?) {
            lock.lock()
            let previous = self.channel
            self.channel = channel
            let isLate = isClosed
            lock.unlock()
            if channel == nil { previous?.close() }
            if isLate { channel?.close() }
        }

        /// Closes the channel, or the one that is still being opened as soon
        /// as it arrives.
        func close() {
            lock.lock()
            isClosed = true
            let channel = channel
            lock.unlock()
            channel?.close()
        }
    }

    private let box = Box()
    private let opened = Date()

    init() {
        let box = self.box
        session = InMemoryTerminalSession(
            write: { data in box.current()?.send(data) },
            resize: { viewport in
                box.current()?.resize(columns: Int(viewport.columns), rows: Int(viewport.rows))
            },
        )
    }

    /// Opens a session in the guest. A refusal is written into the terminal
    /// rather than thrown: the window is already on screen, and the reason is
    /// the only thing it has to show.
    func connect(control: VPhoneGuestControl, program: String?) async {
        do {
            let channel = try await VPhoneGuestShellChannel.open(
                control: control,
                options: VPhoneGuestShellChannel.Options(program: program),
                onOutput: { [session] data in session.receive(data) },
                onEnd: { [weak self] ending in self?.finish(ending) },
            )
            box.set(channel)
        } catch {
            session.receive("\r\n\(error)\r\n")
            session.finish(exitCode: 1, runtimeMilliseconds: elapsed())
        }
    }

    /// Closing the window ends the session; the guest hangs its terminal up
    /// and anything the script started goes with it.
    func disconnect() {
        box.close()
    }

    private func finish(_ ending: VPhoneGuestShellChannel.Ending) {
        let code: UInt32
        switch ending {
        case let .exited(status):
            session.receive("\r\n[\(VPhoneLocalization.format("Session exited with status %lld", status))]\r\n")
            code = UInt32(truncatingIfNeeded: status)
        case let .signalled(number):
            session.receive("\r\n[\(VPhoneLocalization.format("Session ended on signal %lld", number))]\r\n")
            code = UInt32(128 + number)
        case let .failed(message):
            session.receive("\r\n[\(message)]\r\n")
            code = 1
        }
        box.set(nil)
        session.finish(exitCode: code, runtimeMilliseconds: elapsed())
    }

    private func elapsed() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince(opened)) * 1000)
    }
}

// MARK: - The Terminal

/// A terminal in the guest. `program` is nil for vphoned's own JavaScript
/// session, which needs nothing installed, or the name of a program from the
/// bootstrap.
final class VPhoneShellTerminalController: VPhoneViewController {
    private let control: VPhoneGuestControl
    private let program: String?
    private let link = VPhoneShellTerminalLink()
    private let terminal = TerminalView(frame: .zero)
    private var connection: Task<Void, Never>?

    init(control: VPhoneGuestControl, program: String?) {
        self.control = control
        self.program = program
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
        // Before the view is in a window, which is when it makes its surface:
        // the default backend would start a shell on this Mac.
        terminal.configuration = TerminalSurfaceOptions(backend: .inMemory(link.session))
        view.embed(terminal)
    }

    /// Starts the session once. A window that comes back from the Dock appears
    /// again, with the session it had.
    override func viewDidAppear() {
        super.viewDidAppear()
        guard connection == nil else { return }
        terminal.acquireProgrammaticFocus()
        connection = Task { [link, control, program] in
            await link.connect(control: control, program: program)
        }
    }

    /// Ends the session; for when the window closes.
    func endSession() {
        connection?.cancel()
        link.disconnect()
    }
}

extension VPhoneShellTerminalController: TerminalSurfaceClipboardConfirmationDelegate {
    /// A paste the user started goes through. A program in the guest does not
    /// get to read or write this Mac's clipboard.
    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        request.respond(allow: request.kind == .paste)
    }
}
