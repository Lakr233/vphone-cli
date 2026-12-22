import AppKit

/// A view controller whose work follows its time on screen: tasks start when
/// the view appears and are cancelled when it goes away, and keyboard
/// shortcuts are asked for each time a key is pressed.
open class VPhoneViewController: NSViewController {
    private var tasks: [VPhoneViewTask] = []
    private var isOnScreen = false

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
        view = VPhoneShortcutView { [weak self] event in
            self?.performShortcut(event) ?? false
        }
    }

    // MARK: - Tasks

    fileprivate func add(_ task: VPhoneViewTask) {
        tasks.append(task)
        if isOnScreen {
            task.start()
        }
    }

    override open func viewWillAppear() {
        super.viewWillAppear()
        guard !isOnScreen else { return }
        isOnScreen = true
        for task in tasks {
            task.start()
        }
    }

    override open func viewDidDisappear() {
        super.viewDidDisappear()
        isOnScreen = false
        for task in tasks {
            task.stop()
        }
    }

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
    /// Runs `work` while the view is on screen, from the start each time the
    /// view appears.
    func task(_ work: @escaping @MainActor () async -> Void) {
        add(VPhoneViewTask(work))
    }

    /// Runs `work` while the view is on screen, and again from the start each
    /// time `id` changes. The run before is cancelled.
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
        // Backspace reports DEL; menus and this type write it as BS.
        let characters = event.charactersIgnoringModifiers?.lowercased()
        guard characters == key || (key == Self.deleteKey && characters == "\u{7F}") else { return false }
        action()
        return true
    }
}

private final class VPhoneShortcutView: NSView {
    private let onKeyEquivalent: (NSEvent) -> Bool

    init(onKeyEquivalent: @escaping (NSEvent) -> Bool) {
        self.onKeyEquivalent = onKeyEquivalent
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        super.performKeyEquivalent(with: event) || onKeyEquivalent(event)
    }
}
