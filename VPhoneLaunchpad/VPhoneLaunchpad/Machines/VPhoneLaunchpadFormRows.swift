import AppKit
import VPhoneInterfaceKit

extension VPhoneFormRow {
    /// A title and a switch, with a button that says what the switch does.
    static func toggle(_ title: String, _ control: VPhoneSwitch, about: String) -> VPhoneFormRow {
        control.setAccessibilityLabel(title)
        control.setAccessibilityHelp(about)
        let button = VPhonePopoverButton("info.circle", help: String(localized: "About This Option")) {
            let label = VPhoneLabel.wrapping(about, selectable: true)
            label.preferredMaxLayoutWidth = 300
            let content = NSView()
            content.embed(label.width(300), insets: NSEdgeInsets(all: 14))
            return content
        }
        return VPhoneFormRow(title, VPhoneStackView.horizontal([button, control]))
    }

    /// A symbol and a sentence, in place of the controls it explains.
    static func notice(_ symbol: String, _ label: VPhoneLabel) -> VPhoneFormRow {
        VPhoneFormRow(content: VPhoneStackView.horizontal(
            spacing: 10,
            [VPhoneSymbolView(symbol, size: NSFont.systemFontSize, color: .secondaryLabelColor), label],
        ))
    }
}

extension NSView {
    /// Takes the room of its row that the spacer beside it would.
    @discardableResult
    func fillingRow() -> Self {
        // A label hugs the width it was last wrapped at, which is none before
        // it has text.
        setContentHuggingPriority(.init(1), for: .horizontal)
        let wide = widthAnchor.constraint(equalToConstant: 2000)
        // Below what keeps a neighbour's text whole.
        wide.priority = .init(200)
        wide.isActive = true
        return self
    }
}
