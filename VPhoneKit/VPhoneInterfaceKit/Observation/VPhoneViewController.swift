import AppKit

/// A view controller whose work follows its window: tasks start when the view
/// first appears and are cancelled when the window closes or the view leaves
/// it. A window that is minimized, or hidden with its app, keeps them running.
/// Keyboard shortcuts are asked for each time a key is pressed.
open class VPhoneViewController: NSViewController {
    private var tasks: [VPhoneViewTask] = []
    private var isRunning = false
    private weak var observedWindow: NSWindow?

    /// Shortcuts for actions that have no menu item, such as toolbar buttons.
    /// Read on every key equivalent, so they may depend on the model's state.
    open var shortcuts: [VPhoneShortcut] {
        []
    }

    public init() {
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) {
        nil
    }

    /// Subclasses build their views in `viewDidLoad`, inside this one.
    override open func loadView() {
        view = VPhoneControllerView(
            onKeyEquivalent: { [weak self] in self?.performShortcut($0) ?? false },
            onWindowChange: { [weak self] in self?.windowChanged($0) },
        )
    }

    // MARK: - Tasks

    fileprivate func add(_ task: VPhoneViewTask) {
        tasks.append(task)
        if isRunning {
            task.start()
        }
    }

    override open func viewWillAppear() {
        super.viewWillAppear()
        // Tab reaches controls that come after the window first opened.
        view.window?.autorecalculatesKeyViewLoop = true
        guard !isRunning else { return }
        isRunning = true
        for task in tasks {
            task.start()
        }
    }

    private func windowChanged(_ window: NSWindow?) {
        let center = NotificationCenter.default
        if let observedWindow, observedWindow !== window {
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: observedWindow)
        }
        if let window, window !== observedWindow {
            center.addObserver(self, selector: #selector(stopTasks), name: NSWindow.willCloseNotification, object: window)
        }
        observedWindow = window
        if window == nil {
            stopTasks()
        }
    }

    @objc private func stopTasks() {
        isRunning = false
        for task in tasks {
            task.stop()
        }
        tasksDidStop()
    }

    /// For work a controller started outside `task(_:)` and wants to end with
    /// them: the window closed, or the view left it.
    open func tasksDidStop() {}

    // MARK: - Shortcuts

    private func performShortcut(_ event: NSEvent) -> Bool {
        // A sheet has the window's attention; its own controller answers.
        guard view.window?.attachedSheet == nil else { return false }
        return shortcuts.contains { $0.perform(event) }
    }
}

// MARK: - Tasks

/// In an extension, so that a subclass in another file links: a method of the
/// class itself is emitted under another symbol than its callers look for.
public extension VPhoneViewController {
    /// Runs `work` from the time the view appears until its window closes.
    func task(_ work: @escaping @MainActor () async -> Void) {
        add(VPhoneViewTask(work))
    }

    /// Runs `work` as `task(_:)` does, and again from the start each time `id`
    /// changes. The run before is cancelled.
    func task<ID: Equatable>(
        id: @escaping @MainActor () -> ID,
        _ work: @escaping @MainActor () async -> Void,
    ) {
        let task = VPhoneViewTask(work)
        add(task)
        observeChange(of: { _ in id() }) { _, _ in task.restart() }
    }
}

@MainActor
private final class VPhoneViewTask {
    private let work: @MainActor () async -> Void
    private var task: Task<Void, Never>?
    private var isStarted = false

    init(_ work: @escaping @MainActor () async -> Void) {
        self.work = work
    }

    deinit {
        task?.cancel()
    }

    func start() {
        isStarted = true
        task?.cancel()
        task = Task { [work] in await work() }
    }

    func restart() {
        if isStarted {
            start()
        }
    }

    func stop() {
        isStarted = false
        task?.cancel()
        task = nil
    }
}

// MARK: - Shortcuts

/// A key and its modifiers, with what they do.
@MainActor
public struct VPhoneShortcut {
    public static let returnKey = "\r"
    public static let deleteKey = "\u{8}"

    let key: String
    let modifiers: NSEvent.ModifierFlags
    let isEnabled: Bool
    let action: @MainActor () -> Void

    public init(
        _ key: String,
        _ modifiers: NSEvent.ModifierFlags = .command,
        isEnabled: Bool = true,
        action: @escaping @MainActor () -> Void,
    ) {
        self.key = key
        self.modifiers = modifiers
        self.isEnabled = isEnabled
        self.action = action
    }

    func perform(_ event: NSEvent) -> Bool {
        guard isEnabled, event.type == .keyDown else { return false }
        let pressed = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard pressed == modifiers else { return false }
        // With Command held, a layout for another script gives the Latin letter
        // in `characters` only.
        let characters = [event.charactersIgnoringModifiers, event.characters].compactMap { $0?.lowercased() }
        // Backspace reports DEL; menus and this type write it as BS.
        guard characters.contains(key) || (key == Self.deleteKey && characters.contains("\u{7F}")) else { return false }
        action()
        return true
    }
}

private final class VPhoneControllerView: NSView {
    private let onKeyEquivalent: (NSEvent) -> Bool
    private let onWindowChange: (NSWindow?) -> Void

    init(onKeyEquivalent: @escaping (NSEvent) -> Bool, onWindowChange: @escaping (NSWindow?) -> Void) {
        self.onKeyEquivalent = onKeyEquivalent
        self.onWindowChange = onWindowChange
        super.init(frame: .zero)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange(window)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        super.performKeyEquivalent(with: event) || onKeyEquivalent(event)
    }
}
