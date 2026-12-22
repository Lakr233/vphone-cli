import AppKit
import VPhoneInterfaceKit

/// An (i) button that keeps a command out of the row and shows it, with a
/// copy button, in a popover.
///
/// The popover opens below the button, or above it near the bottom of the
/// screen: a side popover covers the rows next to it.
enum VPhoneLaunchpadCommandInfoButton {
    static func make(_ command: @escaping @MainActor () -> String) -> VPhonePopoverButton {
        VPhonePopoverButton("info.circle", help: String(localized: "Show the command")) {
            let command = command()
            let label = VPhoneLabel.wrapping(command, .mono(NSFont.systemFontSize - 1), selectable: true)
            label.preferredMaxLayoutWidth = 480
            label.maxWidth(480)
            let copy = VPhoneButton(String(localized: "Copy Command")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
            return VPhoneStackView.horizontal(
                alignment: .firstBaseline,
                insets: NSEdgeInsets(all: 12),
                [label, copy],
            )
        }
    }
}
