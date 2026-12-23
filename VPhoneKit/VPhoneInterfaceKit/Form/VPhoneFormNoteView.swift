import AppKit

// MARK: - Message

/// What a section has to say for now, in place of its footer: a problem, a
/// warning or how something ended.
public struct VPhoneFormMessage {
    public var text: String
    public var color: NSColor
    /// A button at the end of the text, for more about it.
    public var action: (title: String, perform: @MainActor () -> Void)?

    public init(
        _ text: String,
        color: NSColor = .secondaryLabelColor,
        action: (title: String, perform: @MainActor () -> Void)? = nil,
    ) {
        self.text = text
        self.color = color
        self.action = action
    }
}

/// The kit's own two buttons, which an app sets in its language before it
/// opens a form.
@MainActor
public enum VPhoneFormWording {
    /// Opens a message that does not fit its lines.
    public static var details = "Details…"
    /// Copies that message.
    public static var copy = "Copy"
}

// MARK: - Note

/// The text under a section's box: as tall as it is, or always as tall as the
/// lines kept for it. A text that needs more lines than that ends in a button
/// that shows all of it, and lets it be copied.
public class VPhoneFormNoteView: NSView {
    static let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)

    private let label = VPhoneLabel.wrapping("", VPhoneTextStyle(font: font))
    private let button = VPhoneButton(look: .borderless)
    private lazy var labelEnd = trailingAnchor.constraint(equalTo: label.trailingAnchor)
    private lazy var reserved = heightAnchor.constraint(equalToConstant: 0)
    private var message = VPhoneFormMessage("")
    /// Whether the text needs more than its lines.
    private var isCut = false
    private var popover: NSPopover?

    /// - Parameter lines: lines kept for the text; 0 follows it.
    public init(lines: Int = 0) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for view in [label, button] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        button.isHidden = true
        button.onPress = { [weak self] in
            guard let self else { return }
            isCut ? showAll() : message.action?.perform()
        }
        // As tall as the text beside it.
        button.setContentHuggingPriority(.required, for: .vertical)
        button.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        let end = bottomAnchor.constraint(equalTo: label.bottomAnchor)
        // Kept lines the text does not need stay empty.
        end.priority = .init(740)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            labelEnd,
            end,
            bottomAnchor.constraint(greaterThanOrEqualTo: label.bottomAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.lastBaselineAnchor.constraint(equalTo: label.lastBaselineAnchor),
        ])
        self.lines = lines
        keepLines()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Lines kept for the text; 0 follows it.
    public var lines = 0 {
        didSet {
            if lines != oldValue {
                keepLines()
            }
        }
    }

    private func keepLines() {
        label.maximumNumberOfLines = lines
        label.cell?.truncatesLastVisibleLine = lines > 0
        reserved.constant = Self.height(of: lines)
        reserved.isActive = lines > 0
        showText()
    }

    public func show(_ message: VPhoneFormMessage) {
        if message.text != self.message.text {
            // It shows the text there was.
            popover?.close()
        }
        self.message = message
        showText()
        needsLayout = true
    }

    private func showText() {
        let text = attributed(message.text, message.color)
        if label.attributedStringValue != text {
            label.attributedStringValue = text
        }
        label.isHidden = message.text.isEmpty
        needsLayout = true
    }

    private func attributed(_ text: String, _ color: NSColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        // The kept lines are counted without it.
        paragraph.paragraphSpacing = lines > 0 ? 0 : 4
        return NSAttributedString(string: text, attributes: [
            .font: Self.font, .foregroundColor: color, .paragraphStyle: paragraph,
        ])
    }

    /// The room `lines` lines take in any script: a Chinese or Korean line is
    /// taller than a Latin one of the same size.
    static func height(of lines: Int) -> CGFloat {
        let sample = Array(repeating: "Ag漢가", count: max(lines, 1)).joined(separator: "\n")
        return height(NSAttributedString(string: sample, attributes: [.font: font]), width: 1000)
    }

    private static func height(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        let cell = NSTextFieldCell(textCell: "")
        cell.wraps = true
        cell.attributedStringValue = text
        return ceil(cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height)
    }

    // MARK: - Button

    override public func layout() {
        super.layout()
        let room = labelEnd.constant
        updateButton()
        if labelEnd.constant != room {
            // The text wraps at its new width in this pass, not a later one.
            super.layout()
        }
    }

    /// Settled once the width is known. The button takes its room from the
    /// text, never a line of its own. Its title is decided first and set once,
    /// so that a layout pass that finds nothing new changes nothing.
    private func updateButton() {
        guard bounds.width > 0 else { return }
        var title = message.text.isEmpty ? nil : message.action?.title
        if lines > 0, !message.text.isEmpty {
            let width = bounds.width - Self.room(for: title)
            isCut = Self.height(attributed(message.text, message.color), width: width) > reserved.constant + 0.5
        } else {
            isCut = false
        }
        if isCut {
            title = VPhoneFormWording.details
        }
        if let title, button.title != title {
            button.attributedTitle = Self.buttonTitle(title)
        }
        if button.isHidden != (title == nil) {
            button.isHidden = title == nil
        }
        let room = Self.room(for: title)
        if labelEnd.constant != room {
            labelEnd.constant = room
        }
    }

    private static func buttonTitle(_ title: String) -> NSAttributedString {
        NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: NSColor.linkColor])
    }

    /// The width a button with this title takes from the text.
    private static func room(for title: String?) -> CGFloat {
        guard let title else { return 0 }
        if let room = rooms[title] { return room }
        let sample = VPhoneButton(look: .borderless)
        sample.attributedTitle = buttonTitle(title)
        let room = ceil(sample.intrinsicContentSize.width) + 8
        rooms[title] = room
        return room
    }

    private static var rooms: [String: CGFloat] = [:]

    // MARK: - All of it

    private func showAll() {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        let controller = NSViewController()
        controller.view = VPhoneMessageDetailView(message) { [weak self, weak popover] in
            popover?.performClose(nil)
            // The one there is now, should it have changed meanwhile.
            self?.message.action?.perform()
        }
        popover.contentViewController = controller
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        self.popover = popover
    }
}

// MARK: - All of a message

/// A whole message, which can be selected, with a button to copy it and the
/// message's own.
private final class VPhoneMessageDetailView: NSView {
    private static let width: CGFloat = 360
    private static let maximumHeight: CGFloat = 260

    init(_ message: VPhoneFormMessage, onAction: @escaping @MainActor () -> Void) {
        super.init(frame: .zero)
        let label = VPhoneLabel.wrapping(message.text, selectable: true)
        label.preferredMaxLayoutWidth = Self.width
        let scroll = NSScrollView.vertical(label)
        scroll.width(Self.width)
        scroll.height(min(ceil(label.intrinsicContentSize.height), Self.maximumHeight))
        var buttons: [NSView] = [VPhoneSpacer(), VPhoneButton(VPhoneFormWording.copy) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message.text, forType: .string)
        }.small()]
        if let action = message.action {
            buttons.append(VPhoneButton(action.title, action: onAction).small())
        }
        let stack = VPhoneStackView.vertical(spacing: 12, [scroll])
        stack.addFullWidth(VPhoneStackView.horizontal(buttons))
        embed(stack, insets: NSEdgeInsets(all: 16))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}
