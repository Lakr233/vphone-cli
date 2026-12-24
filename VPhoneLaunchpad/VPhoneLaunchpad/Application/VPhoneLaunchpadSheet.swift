import AppKit
import VPhoneInterfaceKit

// MARK: - Size

enum VPhoneLaunchpadSheetSize {
    /// Every sheet is this wide, so moving from one to the next keeps its
    /// edges. Tables in a sheet size their columns to fit it.
    static let width: CGFloat = 520
    /// The one exception: the patch table, whose columns need the room.
    static let wide: CGFloat = 800
    /// The tallest a form sheet grows, title and buttons included: a
    /// 1440×900 screen keeps the buttons in reach below the menu bar, the
    /// window's toolbar and the Dock.
    static let maximum: CGFloat = 600
    /// Guest System alone is taller: every app a template can remove has its
    /// row, with the button under them, and still fits the same screen.
    static let tall: CGFloat = 720
    /// The sheet's title and button rows, which stay put while its form scrolls.
    static let chrome: CGFloat = 96
    /// A page control over the form.
    static let pages: CGFloat = 38
}

// MARK: - Pages

/// A segmented control over a sheet's form that shows one page of it at a
/// time, so a sheet with several groups of settings stays short instead of
/// growing past the screen. The pages share one height.
final class VPhoneLaunchpadSheetPagesView: NSView {
    init(_ segments: NSView, over content: NSView) {
        super.init(frame: .zero)
        let row = VPhoneStackView.vertical(
            spacing: 0,
            alignment: .centerX,
            insets: NSEdgeInsets(top: 16, left: 0, bottom: 0, right: 0),
            [segments],
        )
        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(row)
        stack.addFullWidth(content)
        embed(stack)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}

// MARK: - Errors

extension VPhoneFormMessage {
    /// The line that says why, the `Error:` that `vphone-cli` ends with, and
    /// what went wrong; without such a line the last one stands under it.
    /// Details… shows the rest, and the command.
    static func failure(_ error: VPhoneLaunchpadError) -> Self {
        let detail = (error.detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = VPhoneLaunchpadFailureReason.line(detail.components(separatedBy: "\n"))
        let last = VPhoneLaunchpadLogWriter.compactFailureDetail(detail, maxLines: 1)
        var lines = [reason ?? error.message, reason == nil ? last : error.message].filter { !$0.isEmpty }
        if lines.last == lines.first {
            lines = [error.message]
        }
        var message = Self(lines.joined(separator: "\n"), color: .errorText)
        if error.command != nil || last != detail {
            message.details = (error.command ?? error.message) + "\n" + detail
        }
        return message
    }

    /// What a command that failed has said, the line that says why first.
    static func failure(output: String) -> Self {
        Self(VPhoneLaunchpadFailureReason.first(output) ?? output, color: .errorText)
    }
}

extension VPhoneEmptyStateView {
    /// What a command that failed has said, the line that says why first.
    /// Without one the text opens at its end, where the reason mostly is.
    func setFailure(_ title: String, symbol: String = "exclamationmark.triangle", output: String) {
        let text = VPhoneLaunchpadFailureReason.first(output)
        set(title, symbol: symbol, message: text ?? output, opensAtEnd: text == nil)
    }
}

extension VPhoneViewController {
    /// Shows an action's error as an alert over this view's window, and calls
    /// `clear` when it is dismissed. An error from before the view appeared is
    /// shown when it does. The alert goes away, and the error stays, when
    /// `isEnabled` turns false.
    func alertErrors(
        isEnabled: @escaping () -> Bool = { true },
        _ error: @escaping () -> VPhoneLaunchpadError?,
        clear: @escaping @MainActor @Sendable () -> Void,
    ) {
        let id = { (error: VPhoneLaunchpadError) in [error.message, error.detail ?? ""] }
        present(VPhoneLaunchpadPresentation(item: { isEnabled() ? error() : nil }, id: id) { error, window, done in
            window.inform(error.alert.title, error.alert.text, ok: String(localized: "OK"), onDismiss: done)
        } onDismiss: { dismissed in
            if isEnabled(), error().map(id) == id(dismissed) {
                clear()
            }
        })
    }
}
