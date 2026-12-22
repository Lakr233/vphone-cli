import AppKit
import GhosttyTerminal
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
