import AppKit
import VPhoneInterfaceKit

// MARK: - Mode

/// The toolbar switch each guest tool window shows.
enum VPhoneGuestToolMode: String, CaseIterable, Identifiable {
    case read
    case write

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .read: VPhoneLocalization.string("Read")
        case .write: VPhoneLocalization.string("Write")
        }
    }

    /// The key that switches to it, with Command.
    var shortcut: String {
        switch self {
        case .read: "1"
        case .write: "2"
        }
    }

    @MainActor
    static func segments(onChange: @escaping @MainActor (Self) -> Void) -> VPhoneSegments<Self> {
        VPhoneSegments(
            allCases.map { ($0, $0.title) },
            help: VPhoneLocalization.string("Switch between reading from and writing to the guest (⌘1, ⌘2)"),
            onChange: onChange,
        )
    }
}

// MARK: - Status

struct VPhoneGuestToolStatus {
    let message: String
    let isError: Bool
}

/// The bottom bar shared by the guest windows: connection, activity, result.
final class VPhoneGuestToolStatusBarView: NSView {
    private let dot = VPhoneDotView(diameter: 8)
    private let spinner = NSProgressIndicator.spinner(.small)
    private let symbol = VPhoneSymbolView()
    private let label = VPhoneLabel("", .mono(), truncation: .byTruncatingMiddle, selectable: true)

    init() {
        super.init(frame: .zero)
        embed(VPhoneBackgroundView(.windowBackgroundColor))
        embed(VPhoneStackView.horizontal(
            insets: NSEdgeInsets(horizontal: 8, vertical: 0),
            [dot, spinner, symbol, label, VPhoneSpacer()],
        ))
        height(24)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        update(isConnected: false, activity: nil, status: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(isConnected: Bool, activity: String?, status: VPhoneGuestToolStatus?) {
        let connection = isConnected
            ? VPhoneLocalization.string("Guest connected")
            : VPhoneLocalization.string("Guest disconnected")
        dot.color = isConnected ? .systemGreen : .systemOrange
        spinner.isHidden = activity == nil
        symbol.isHidden = activity != nil || status == nil
        if let activity {
            label.text = activity
            label.textColor = .secondaryLabelColor
        } else if let status {
            symbol.set(
                status.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                size: 11,
                color: status.isError ? .systemOrange : .systemGreen,
            )
            label.text = status.message
            label.textColor = status.isError ? .labelColor : .secondaryLabelColor
        } else {
            label.text = isConnected
                ? VPhoneLocalization.string("Connected")
                : VPhoneLocalization.string("Guest not connected")
            label.textColor = .secondaryLabelColor
        }
        label.toolTip = label.text
        setAccessibilityLabel(connection)
        setAccessibilityValue(label.text)
    }
}

// MARK: - Metadata

/// A small caption label above a value.
final class VPhoneGuestToolsFieldView: NSView {
    private let valueLabel = VPhoneLabel(
        "",
        .mono(NSFont.systemFontSize),
        truncation: .byTruncatingMiddle,
        selectable: true,
    )

    init(_ title: String, _ value: String = "") {
        super.init(frame: .zero)
        embed(VPhoneStackView.vertical(spacing: 2, [VPhoneLabel(title, .caption), valueLabel]))
        self.value = value
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var value: String {
        get { valueLabel.text }
        set {
            valueLabel.text = newValue
            valueLabel.toolTip = newValue
        }
    }
}
