import AppKit
import VPhoneInterfaceKit

// MARK: - Notes

/// One paragraph under a section's rows.
struct VPhoneLaunchpadNote {
    var text: String
    var color: NSColor = .secondaryLabelColor
    /// A symbol before the text, in the text's color.
    var symbol: String?
    /// Zero is no limit. A note of one line gives way in the middle.
    var maxLines = 0
    var isSelectable = false
}

/// Paragraphs one under another, each in its own color.
final class VPhoneLaunchpadNotesView: NSView {
    private let font: NSFont
    private let stack: VPhoneStackView
    private var lines: [VPhoneLaunchpadNoteLine] = []

    init(font: NSFont = .systemFont(ofSize: NSFont.smallSystemFontSize), spacing: CGFloat = 4) {
        self.font = font
        stack = VPhoneStackView.vertical(spacing: spacing, [])
        super.init(frame: .zero)
        embed(stack)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var notes: [VPhoneLaunchpadNote] = [] {
        didSet {
            while lines.count < notes.count {
                let line = VPhoneLaunchpadNoteLine(font: font)
                lines.append(line)
                stack.addFullWidth(line)
            }
            for (index, line) in lines.enumerated() {
                line.isHidden = index >= notes.count
                if index < notes.count {
                    line.show(notes[index])
                }
            }
        }
    }
}

private final class VPhoneLaunchpadNoteLine: NSView {
    private let symbol = VPhoneSymbolView()
    private let label: VPhoneLabel

    init(font: NSFont) {
        label = VPhoneLabel.wrapping("", VPhoneTextStyle(font: font, color: .secondaryLabelColor))
        super.init(frame: .zero)
        embed(VPhoneStackView.horizontal(spacing: 6, alignment: .firstBaseline, [symbol, label]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func show(_ note: VPhoneLaunchpadNote) {
        symbol.isHidden = note.symbol == nil
        if let name = note.symbol {
            symbol.set(name, size: label.style.font.pointSize, color: note.color)
        }
        label.text = note.text
        label.textColor = note.color
        label.isSelectable = note.isSelectable
        label.maximumNumberOfLines = note.maxLines
        label.lineBreakMode = note.maxLines == 1 ? .byTruncatingMiddle : .byWordWrapping
        label.cell?.truncatesLastVisibleLine = note.maxLines > 0
        label.toolTip = note.maxLines == 1 ? note.text : nil
    }
}

// MARK: - Section

/// A form section whose note has several paragraphs, or a color that depends
/// on what it says. A section with one plain note uses its `footer`.
class VPhoneLaunchpadNotedSection: NSView {
    let section: VPhoneFormSection
    private let notesView = VPhoneLaunchpadNotesView()
    private let notesRow: VPhoneStackView

    init(_ header: String? = nil, _ rows: [NSView]) {
        section = VPhoneFormSection(header, rows)
        // In line with the rows' text, as the section places its own footer.
        notesRow = VPhoneStackView.vertical(insets: NSEdgeInsets(horizontal: 10, vertical: 0), [])
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        notesRow.addFullWidth(notesView)
        notesRow.isHidden = true
        let stack = VPhoneStackView.vertical(spacing: 8, [])
        stack.addFullWidth(section)
        stack.addFullWidth(notesRow)
        embed(stack)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var notes: [VPhoneLaunchpadNote] {
        get { notesView.notes }
        set {
            notesView.notes = newValue
            notesRow.isHidden = newValue.isEmpty
        }
    }
}

// MARK: - Rows

extension VPhoneFormRow {
    /// A title over a sentence that says what it does, and a control.
    static func described(_ title: String, _ summary: String, _ control: NSControl) -> VPhoneFormRow {
        control.setAccessibilityLabel(title)
        control.setAccessibilityHelp(summary)
        let texts = VPhoneStackView.vertical(spacing: 2, [])
        texts.addFullWidth(VPhoneLabel.wrapping(title))
        texts.addFullWidth(VPhoneLabel.wrapping(summary, .system(NSFont.smallSystemFontSize, color: .secondaryLabelColor)))
        // The control stays by the title however long the summary is.
        return VPhoneFormRow(content: VPhoneStackView.horizontal(alignment: .top, [texts, control]))
    }

    /// A symbol and a sentence, in place of the controls it explains.
    static func notice(_ symbol: String, _ label: VPhoneLabel) -> VPhoneFormRow {
        VPhoneFormRow(content: VPhoneStackView.horizontal(
            spacing: 10,
            [VPhoneSymbolView(symbol, size: NSFont.systemFontSize, color: .secondaryLabelColor), label],
        ))
    }

    /// Enables the row's controls, and grays its text along with them.
    func setEnabled(_ isEnabled: Bool) {
        Self.setEnabled(isEnabled, in: self)
    }

    private static func setEnabled(_ isEnabled: Bool, in view: NSView) {
        for child in view.subviews {
            if let label = child as? VPhoneLabel {
                label.alphaValue = isEnabled ? 1 : 0.5
            } else if let control = child as? NSControl {
                control.isEnabled = isEnabled
            } else {
                setEnabled(isEnabled, in: child)
            }
        }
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
