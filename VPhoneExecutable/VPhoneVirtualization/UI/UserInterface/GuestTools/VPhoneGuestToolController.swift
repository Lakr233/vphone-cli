import AppKit
import VPhoneInterfaceKit

/// The content of one guest window, over a status bar, with the window's
/// toolbar. Made when the window opens and dropped when it closes; what has to
/// outlive that belongs in the model.
class VPhoneGuestToolController: VPhoneViewController {
    let statusBar = VPhoneGuestToolStatusBarView()

    private(set) lazy var toolbar = makeToolbar()

    /// Overridden by a window that has a toolbar.
    func makeToolbar() -> VPhoneToolbar? {
        nil
    }

    /// Fills the window with `content`, and with the status bar under it
    /// unless the window reports in some other way.
    func install(_ content: NSView, showsStatusBar: Bool = true) {
        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(content)
        content.setContentHuggingPriority(.init(1), for: .vertical)
        if showsStatusBar {
            stack.addFullWidth(VPhoneDivider())
            stack.addFullWidth(statusBar)
        }
        view.embed(stack)
    }
}
