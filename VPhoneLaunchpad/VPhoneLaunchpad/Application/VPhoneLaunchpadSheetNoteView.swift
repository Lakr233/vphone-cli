import AppKit
import VPhoneInterfaceKit

/// The line under the table of a sheet: what to know about the selection, or
/// what its actions wait for. It keeps its room while there is nothing to say,
/// so the table stays as it is.
final class VPhoneLaunchpadSheetNoteView: NSView {
    private let spinner = NSProgressIndicator.spinner(.small)
    private let note = VPhoneFormNoteView(lines: 1)

    init() {
        super.init(frame: .zero)
        let line = VPhoneStackView.horizontal(
            spacing: 6,
            insets: NSEdgeInsets(horizontal: 16, vertical: 0),
            [spinner, note.flexibleWidth()],
        )
        line.height(32)
        embed(line)
        show(nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// - Parameter isBusy: whether the message is about work under way.
    func show(_ message: VPhoneFormMessage?, isBusy: Bool = false) {
        spinner.isHidden = !isBusy
        note.show(message ?? VPhoneFormMessage(""))
    }
}
