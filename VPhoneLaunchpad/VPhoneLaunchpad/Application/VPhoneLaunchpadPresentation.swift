import AppKit
import Observation
import VPhoneInterfaceKit

/// Keeps one sheet or alert in step with a piece of state: it opens when the
/// state asks for an item, closes when the state no longer does, and gives
/// way to another sheet when the state asks for a different item.
///
/// It opens over whatever sheet is already up. Closing takes along the sheets
/// and alerts opened from it. One that another part of the app has opened a
/// sheet over stays until that one has closed, so nothing the user is filling
/// in goes away with the sheet under it.
@MainActor
@Observable
final class VPhoneLaunchpadPresentation<Item>: VPhoneLaunchpadClosing {
    private struct Shown {
        let id: AnyHashable
        let window: NSWindow
        /// The window whose view asked for the sheet. The sheet may be over
        /// another one on that window.
        weak var owner: NSWindow?
    }

    private let item: () -> Item?
    private let id: (Item) -> AnyHashable
    private let begin: (Item, NSWindow, @escaping @MainActor () -> Void) -> Void
    private let onDismiss: (Item) -> Void
    private var shown: Shown?
    @ObservationIgnored private var coverObserver: (any NSObjectProtocol)?

    /// - Parameters:
    ///   - item: what the state asks for; nil for nothing.
    ///   - id: two items with the same one share a sheet.
    ///   - begin: opens the sheet over a window, and calls its last argument
    ///     once it has closed, however that came about.
    ///   - onDismiss: clears the state, where the user closed the sheet.
    init(
        item: @escaping () -> Item?,
        id: @escaping (Item) -> AnyHashable,
        begin: @escaping (Item, NSWindow, @escaping @MainActor () -> Void) -> Void,
        onDismiss: @escaping (Item) -> Void,
    ) {
        self.item = item
        self.id = id
        self.begin = begin
        self.onDismiss = onDismiss
        VPhoneLaunchpadPresentationList.add(self)
    }

    var isShown: Bool {
        shown != nil
    }

    fileprivate var wantedID: AnyHashable? {
        item().map(id)
    }

    fileprivate func update(over window: NSWindow?) {
        guard let window else { return }
        // All of them first, so that a sheet does not open on one that is
        // going away.
        VPhoneLaunchpadPresentationList.closeUnwanted()
        guard let next = item(), shown == nil else { return }
        let covered = window.frontmostSheet
        begin(next, window) { [weak self, weak window] in
            self?.finish(next, over: window)
        }
        let sheet = window.frontmostSheet
        if sheet !== covered {
            shown = Shown(id: id(next), window: sheet, owner: window)
            coverObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didEndSheetNotification,
                object: sheet,
                queue: .main,
            ) { [weak self, weak window] _ in
                // The sheet that closed is still on its window here.
                DispatchQueue.main.async {
                    self?.update(over: window)
                }
            }
        }
    }

    fileprivate func closeIfUnwanted() {
        guard let shown, wantedID != shown.id, !VPhoneLaunchpadPresentationList.isCovered(shown.window) else { return }
        // Each call returns once the sheet is off its window.
        for sheet in shown.window.sheetsOver.reversed() + [shown.window] {
            sheet.sheetParent?.endSheet(sheet)
        }
    }

    /// Whether this one's sheet is among `sheets`, the ones over `window`, and
    /// was asked for from below `window`.
    fileprivate func covers(_ window: NSWindow, with sheets: [NSWindow]) -> Bool {
        guard let shown, sheets.contains(shown.window) else { return false }
        return !([window] + sheets).contains { $0 === shown.owner }
    }

    private func finish(_ item: Item, over window: NSWindow?) {
        shown = nil
        if let coverObserver {
            NotificationCenter.default.removeObserver(coverObserver)
        }
        coverObserver = nil
        onDismiss(item)
        // The state may already ask for the next one, and this one is still on
        // the window here.
        DispatchQueue.main.async { [weak self, weak window] in
            self?.update(over: window)
        }
    }
}

// MARK: - All of them

@MainActor
private protocol VPhoneLaunchpadClosing: AnyObject {
    func closeIfUnwanted()
    func covers(_ window: NSWindow, with sheets: [NSWindow]) -> Bool
}

@MainActor
private enum VPhoneLaunchpadPresentationList {
    private struct Entry {
        weak var presentation: (any VPhoneLaunchpadClosing)?
    }

    private static var entries: [Entry] = []

    static func add(_ presentation: any VPhoneLaunchpadClosing) {
        entries.removeAll { $0.presentation == nil }
        entries.append(Entry(presentation: presentation))
    }

    /// Whether a sheet from another part of the app is over `window`.
    static func isCovered(_ window: NSWindow) -> Bool {
        let sheets = window.sheetsOver
        return entries.contains { $0.presentation?.covers(window, with: sheets) == true }
    }

    static func closeUnwanted() {
        for entry in entries {
            entry.presentation?.closeIfUnwanted()
        }
    }
}

extension VPhoneViewController {
    /// Shows `presentation` over this view's window whenever its state asks
    /// for it. What was asked for while the view was off screen opens when it
    /// appears.
    func present(_ presentation: VPhoneLaunchpadPresentation<some Any>) {
        task(id: { presentation.wantedID }) { [weak self] in
            presentation.update(over: self?.view.window)
        }
    }
}

private extension NSWindow {
    /// The sheet on this window, the one on that, and so on.
    var sheetsOver: [NSWindow] {
        var sheets: [NSWindow] = []
        while let sheet = (sheets.last ?? self).attachedSheet {
            sheets.append(sheet)
        }
        return sheets
    }

    var frontmostSheet: NSWindow {
        sheetsOver.last ?? self
    }
}
