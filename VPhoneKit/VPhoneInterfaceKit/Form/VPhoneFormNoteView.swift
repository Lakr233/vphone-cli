import AppKit

// MARK: - Message

/// What a section has to say for now, in place of its footer: a problem, a
/// warning or how something ended.
public struct VPhoneFormMessage {
    public var text: String
    public var color: NSColor
    /// Whether the text has the warning sign in front of it.
    public var isWarning = false
    /// A line under the text in the quiet color.
    public var note: String?
    /// All there is to say, when the text is only a part of it. The button
    /// that shows it is there whether the text fits or not.
    public var details: String?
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

    /// Something to know before going on. It has a sign as well, as not
    /// everybody can tell the color.
    public static func warning(_ text: String, note: String? = nil) -> Self {
        var message = Self(text, color: .warningText)
        message.isWarning = true
        message.note = note
        return message
    }

    /// All it says.
    var whole: String {
        details ?? [text, note].compactMap(\.self).joined(separator: "\n")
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
/// that shows all of it, and lets it be copied. The message's own button stays
/// beside that one, unless the view is too narrow for both.
public class VPhoneFormNoteView: NSView {
    static let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)

    private let label = VPhoneLabel.wrapping("", VPhoneTextStyle(font: font))
    /// Shows all of a message that is cut.
    private let detailsButton = VPhoneButton(look: .borderless)
    /// The message's own.
    private let actionButton = VPhoneButton(look: .borderless)
    private lazy var detailsEnd = trailingAnchor.constraint(equalTo: detailsButton.trailingAnchor)
    private lazy var labelEnd = trailingAnchor.constraint(equalTo: label.trailingAnchor)
    private lazy var reserved = heightAnchor.constraint(equalToConstant: 0)
    private var message = VPhoneFormMessage("")
    /// The message as it is drawn.
    private var text = NSAttributedString()
    private var popover: NSPopover?

    /// - Parameter lines: lines kept for the text; 0 follows it.
    public init(lines: Int = 0) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for view in [label, detailsButton, actionButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        detailsButton.onPress = { [weak self] in self?.showAll() }
        actionButton.onPress = { [weak self] in self?.message.action?.perform() }
        for button in [detailsButton, actionButton] {
            button.isHidden = true
            // As tall as the text beside it.
            button.setContentHuggingPriority(.required, for: .vertical)
            button.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            button.lastBaselineAnchor.constraint(equalTo: label.lastBaselineAnchor).isActive = true
        }
        let end = bottomAnchor.constraint(equalTo: label.bottomAnchor)
        // Kept lines the text does not need stay empty.
        end.priority = .init(740)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            labelEnd,
            end,
            bottomAnchor.constraint(greaterThanOrEqualTo: label.bottomAnchor),
            detailsEnd,
            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor),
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
        if message.whole != self.message.whole {
            // It shows the text there was.
            popover?.close()
        }
        self.message = message
        showText()
        needsLayout = true
    }

    /// A text that fits its lines is copied from here.
    override public func menu(for _: NSEvent) -> NSMenu? {
        guard !message.text.isEmpty else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: VPhoneFormWording.copy, action: #selector(copyText), keyEquivalent: "").target = self
        return menu
    }

    @objc private func copyText() {
        Self.copy(message)
    }

    fileprivate static func copy(_ message: VPhoneFormMessage) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.whole, forType: .string)
    }

    private func showText() {
        let text = attributed()
        if text != self.text {
            self.text = text
            label.attributedStringValue = text
            label.setAccessibilityValue(message.whole)
        }
        label.isHidden = message.text.isEmpty
        needsLayout = true
    }

    private func attributed() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        // The kept lines are counted without it.
        paragraph.paragraphSpacing = lines > 0 ? 0 : 4
        let text = NSMutableAttributedString()
        if message.isWarning, !message.text.isEmpty {
            text.append(Self.warningSign)
        }
        text.append(NSAttributedString(string: message.text, attributes: [.foregroundColor: message.color]))
        if let note = message.note {
            text.append(NSAttributedString(string: "\n" + note, attributes: [.foregroundColor: NSColor.secondaryLabelColor]))
        }
        text.addAttributes([.font: Self.font, .paragraphStyle: paragraph], range: NSRange(location: 0, length: text.length))
        return text
    }

    /// The sign and a space, no taller than the line it stands in. There is
    /// one, so that a text which stays the same is the same.
    private static let warningSign: NSAttributedString = {
        let attachment = NSTextAttachment()
        let configuration = NSImage.SymbolConfiguration(pointSize: font.pointSize - 1, weight: .regular)
            .applying(.init(paletteColors: [.warningText]))
        let image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        if let image {
            let height = min(image.size.height, font.ascender)
            attachment.image = image
            attachment.bounds = NSRect(
                x: 0, y: (font.capHeight - height) / 2,
                width: image.size.width * height / image.size.height, height: height,
            )
        }
        let sign = NSMutableAttributedString(attachment: attachment)
        sign.append(NSAttributedString(string: " "))
        return sign
    }()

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

    // MARK: - Buttons

    override public func layout() {
        super.layout()
        let room = labelEnd.constant
        updateButtons()
        if labelEnd.constant != room {
            // The text wraps at its new width in this pass, not a later one.
            super.layout()
        }
    }

    /// The least that is left for the text beside two buttons.
    private static let minimumTextWidth: CGFloat = 220

    /// Settled once the width is known. The buttons take their room from the
    /// text, never a line of their own. Their titles are decided first and set
    /// once, so that a layout pass that finds nothing new changes nothing.
    private func updateButtons() {
        guard bounds.width > 0 else { return }
        var action = message.text.isEmpty ? nil : message.action?.title
        var details: String?
        if lines > 0, !message.text.isEmpty {
            let width = bounds.width - Self.room(for: action)
            if message.details != nil || Self.height(text, width: width) > reserved.constant + 0.5 {
                details = VPhoneFormWording.details
                if width - Self.room(for: details) < Self.minimumTextWidth {
                    // It is with the whole text then.
                    action = nil
                }
            }
        }
        Self.show(action, on: actionButton)
        Self.show(details, on: detailsButton)
        let actionRoom = Self.room(for: action)
        if detailsEnd.constant != actionRoom {
            detailsEnd.constant = actionRoom
        }
        let room = actionRoom + Self.room(for: details)
        if labelEnd.constant != room {
            labelEnd.constant = room
        }
    }

    private static func show(_ title: String?, on button: VPhoneButton) {
        if let title, button.title != title {
            button.attributedTitle = buttonTitle(title)
        }
        if button.isHidden != (title == nil) {
            button.isHidden = title == nil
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
        var whole = message
        if !actionButton.isHidden {
            // It stands beside the text already.
            whole.action = nil
        }
        controller.view = VPhoneMessageDetailView(whole) { [weak self, weak popover] in
            popover?.performClose(nil)
            // The one there is now, should it have changed meanwhile.
            self?.message.action?.perform()
        }
        popover.contentViewController = controller
        popover.show(relativeTo: detailsButton.bounds, of: detailsButton, preferredEdge: .minY)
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
        let label = VPhoneLabel.wrapping(message.whole, selectable: true)
        label.preferredMaxLayoutWidth = Self.width
        let scroll = NSScrollView.vertical(label)
        scroll.width(Self.width)
        scroll.height(min(ceil(label.intrinsicContentSize.height), Self.maximumHeight))
        var buttons: [NSView] = [VPhoneSpacer(), VPhoneButton(VPhoneFormWording.copy) {
            VPhoneFormNoteView.copy(message)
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
