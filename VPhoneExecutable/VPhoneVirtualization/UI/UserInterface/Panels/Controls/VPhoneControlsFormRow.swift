import AppKit
import VPhoneInterfaceKit

/// Form rows whose control takes all the room the title leaves. In a plain
/// `VPhoneFormRow` a spacer after the title takes it, from anything but a
/// single text field.
enum VPhoneControlsFormRow {
    /// - Parameter views: the control that stretches, and what stands beside it.
    @MainActor
    static func filling(_ title: String, _ views: [NSView], help: String? = nil) -> VPhoneFormRow {
        VPhoneFormRow(content: line(title, views)).help(help)
    }

    /// The same line for use inside a row that holds more than one.
    @MainActor
    static func line(_ title: String, _ views: [NSView]) -> VPhoneStackView {
        let label = VPhoneLabel(title)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        // Under the window's hold on its own size, which a long title or
        // value must not push wider.
        label.setContentCompressionResistancePriority(.init(490), for: .horizontal)
        return VPhoneStackView.horizontal([label] + views)
    }

    /// Lets a pop-up with long titles shorten them to the row.
    @MainActor
    static func shrink(_ popUp: NSPopUpButton) {
        popUp.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        popUp.minWidth(80)
    }
}
