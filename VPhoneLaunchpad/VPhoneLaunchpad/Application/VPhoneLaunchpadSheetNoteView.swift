import AppKit
import VPhoneInterfaceKit

/// A line at the bottom of a sheet, under a divider: what to know about the
/// selection, or something left to deal with and the button for it.
final class VPhoneLaunchpadSheetNoteView: NSView {
    let label: VPhoneLabel

    init(symbol: String, color: NSColor = .secondaryLabelColor, label: VPhoneLabel, button: NSView? = nil) {
        self.label = label
        super.init(frame: .zero)
        let style = VPhoneTextStyle.system(NSFont.systemFontSize - 1, color: .secondaryLabelColor)
        label.style = style
        let icon = VPhoneSymbolView(symbol, size: style.font.pointSize, color: color)
        let line = VPhoneStackView.horizontal(
            insets: NSEdgeInsets(horizontal: 16, vertical: 8),
            [VPhoneIconLabel(icon: icon, label: label), VPhoneSpacer()] + (button.map { [$0] } ?? []),
        )
        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(VPhoneDivider())
        stack.addFullWidth(line)
        embed(stack)
        // The table above it takes the room, not the note.
        line.setHuggingPriority(.init(740), for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}
