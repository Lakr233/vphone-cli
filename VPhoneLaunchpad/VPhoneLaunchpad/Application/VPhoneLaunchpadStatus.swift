import AppKit
import VPhoneInterfaceKit

// MARK: - Status

nonisolated enum VPhoneLaunchpadStatus: String, Codable, Sendable {
    case passed
    case warning
    case failed
    case pending
    case running
}

/// The state of a check or step as the system draws it: an SF Symbol in its
/// semantic color, or a small spinner while work is in flight. Every state
/// occupies the same square, so the triangle and the spinner do not push the
/// text beside them out of line.
final class VPhoneLaunchpadStatusView: NSView {
    private let symbol = VPhoneSymbolView()
    private let spinner = VPhoneSpinnerView(label: String(localized: "In progress"))

    init(_ status: VPhoneLaunchpadStatus = .pending) {
        self.status = status
        super.init(frame: .zero)
        embedCentered(symbol)
        embedCentered(spinner)
        width(16)
        height(16)
        update()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var status: VPhoneLaunchpadStatus {
        didSet {
            if status != oldValue {
                update()
            }
        }
    }

    /// What the symbol stands for, where no text beside it says so.
    var label: String? {
        didSet { symbol.setAccessibilityLabel(label) }
    }

    private func update() {
        spinner.isHidden = status != .running
        symbol.isHidden = status == .running
        switch status {
        case .running: break
        case .passed: symbol.set("checkmark.circle.fill", color: .systemGreen)
        case .warning: symbol.set("exclamationmark.triangle.fill", color: .systemYellow)
        case .failed: symbol.set("xmark.circle.fill", color: .systemRed)
        case .pending: symbol.set("circle.dashed", color: .secondaryLabelColor)
        }
    }
}
