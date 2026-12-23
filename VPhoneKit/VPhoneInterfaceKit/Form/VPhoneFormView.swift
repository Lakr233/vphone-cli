import AppKit

// MARK: - Form

/// A scrolled column of titled groups of rows, as System Settings draws them.
///
/// Sections and rows are views made once, and stay: a form keeps its height
/// while it is on screen, so nothing moves under the pointer. A row without a
/// value says so, and one that does not apply now is dimmed (`isEnabled`). A
/// section keeps lines for a note that changes (`footerLines`), and shows a
/// problem in them (`message`). What has no common form shares one place
/// (`VPhoneFormSlotView`, `VPhoneFormPagesView`), and a list whose length
/// changes scrolls in a room of its own (`VPhoneFormListView`).
///
/// `isHidden` closes a row or a section up. It is for what is settled before
/// the form appears.
public final class VPhoneFormView: NSView {
    public enum Metrics {
        public static let margin: CGFloat = 20
        /// Between two groups with a title or a note between their boxes.
        static let sectionSpacing: CGFloat = 30
        /// Between two boxes with nothing between them.
        static let boxSpacing: CGFloat = 10
        /// Between a box and the lines kept under it.
        static let keptLinesInset: CGFloat = 6
        /// After kept lines. One kept line stands in the space two groups have
        /// anyway, so a form without a message has no hole in it; a title that
        /// follows keeps its distance from a message.
        @MainActor static func spacing(afterKeptLines lines: Int, beforeTitle: Bool) -> CGFloat {
            lines == 1 && !beforeTitle ? sectionSpacing - keptLinesInset - VPhoneFormNoteView.height(of: 1) : 16
        }

        /// Between a box and its own title or note.
        static let titleSpacing: CGFloat = 10
        static let rowInset: CGFloat = 10
        static let rowSpacing: CGFloat = 10
        /// Over and under a control that is taller than text.
        static let controlSpacing: CGFloat = 8
        static let rowMinHeight: CGFloat = 36
        static let cornerRadius: CGFloat = if #available(macOS 26, *) { 12 } else { 8 }
    }

    public let scrollView: NSScrollView
    private let column: VPhoneFormColumnView

    public init(_ sections: [NSView] = []) {
        column = VPhoneFormColumnView(sections)
        scrollView = NSScrollView.vertical(column, insets: NSEdgeInsets(
            horizontal: Metrics.margin, vertical: Metrics.margin,
        ), overlaysScroller: true)
        super.init(frame: .zero)
        embed(scrollView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    public func setSections(_ sections: [NSView]) {
        column.setSections(sections)
    }

    /// Gives the form the height of its content, up to `limit`, past which it
    /// scrolls. For a sheet, which then follows the form's height.
    @discardableResult
    public func fittingContent(limit: CGFloat) -> Self {
        guard let document = scrollView.documentView else { return self }
        let fit = heightAnchor.constraint(equalTo: document.heightAnchor)
        // Under the 750 with which text resists being cut: past the limit this
        // one gives way, not the section titles.
        fit.priority = .init(700)
        fit.isActive = true
        // A window keeps its size at priority 500, which is stronger than the
        // content's hugging: without this pull it grows with the form and
        // never shrinks.
        let hug = document.heightAnchor.constraint(equalToConstant: 0)
        hug.priority = .init(600)
        hug.isActive = true
        maxHeight(limit)
        return self
    }
}

// MARK: - Column

/// Sections one under another.
final class VPhoneFormColumnView: NSView {
    private let stack = VPhoneStackView.vertical(spacing: VPhoneFormView.Metrics.sectionSpacing, [])

    init(_ sections: [NSView]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        embed(stack)
        setSections(sections)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func setSections(_ sections: [NSView]) {
        stack.setViews([])
        for section in sections {
            stack.addFullWidth(section)
        }
        updateSpacing()
    }

    /// Boxes with no text between them stand closer together. A section calls
    /// this when its title, its note or its visibility changes.
    fileprivate func updateSpacing() {
        let shown = stack.arrangedSubviews.filter { !$0.isHidden }
        for (section, next) in zip(shown, shown.dropFirst()) {
            let spacing = Self.spacing(after: section as? VPhoneFormSection, before: next as? VPhoneFormSection)
            if stack.customSpacing(after: section) != spacing {
                stack.setCustomSpacing(spacing, after: section)
            }
        }
    }

    private static func spacing(after section: VPhoneFormSection?, before next: VPhoneFormSection?) -> CGFloat {
        if let section, section.footerLines > 0 {
            return VPhoneFormView.Metrics.spacing(afterKeptLines: section.footerLines, beforeTitle: next?.hasHeader == true)
        }
        return section?.hasFooter != false || next?.hasHeader != false
            ? VPhoneFormView.Metrics.sectionSpacing
            : VPhoneFormView.Metrics.boxSpacing
    }
}

// MARK: - Section

/// Rows in one rounded box, with a title over it and a note under it.
open class VPhoneFormSection: NSView {
    private let stack: VPhoneStackView
    private let box = VPhoneFormBox()
    private let rowStack = VPhoneFormRowStack()
    private let headerLabel = VPhoneLabel("", .headline, truncation: .byTruncatingMiddle)
    private let headerRow: VPhoneStackView
    private let note = VPhoneFormNoteView()
    private let footerRow: VPhoneStackView

    /// - Parameters:
    ///   - headerAccessory: a view at the trailing end of the title's line.
    ///   - footerLines: lines kept for a footer that changes, or for a
    ///     message; 0 is a footer that stays as it is.
    ///   - footerAccessory: buttons under the box, at the trailing edge.
    public init(
        _ header: String? = nil,
        footer: String? = nil,
        footerLines: Int = 0,
        headerAccessory: NSView? = nil,
        footerAccessory: NSView? = nil,
        _ rows: [NSView] = [],
    ) {
        let inset = VPhoneFormView.Metrics.rowInset
        headerRow = VPhoneStackView.horizontal(
            insets: NSEdgeInsets(horizontal: inset, vertical: 0),
            [headerLabel, VPhoneSpacer()] + (headerAccessory.map { [$0] } ?? []),
        )
        footerRow = VPhoneStackView.vertical(spacing: 6, insets: NSEdgeInsets(horizontal: inset, vertical: 0), [])
        stack = VPhoneStackView.vertical(spacing: VPhoneFormView.Metrics.titleSpacing, [])
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        footerRow.addFullWidth(note)
        if let footerAccessory {
            footerRow.addFullWidth(VPhoneStackView.horizontal([VPhoneSpacer(), footerAccessory]))
        }
        box.embed(rowStack)
        stack.addFullWidth(headerRow)
        stack.addFullWidth(box)
        stack.addFullWidth(footerRow)
        embed(stack)
        hasHeaderAccessory = headerAccessory != nil
        hasFooterAccessory = footerAccessory != nil
        self.header = header
        self.footer = footer
        self.footerLines = footerLines
        self.rows = rows
        updateRows()
        updateHeader()
        updateFooter()
    }

    /// Rows in a box with no title.
    public convenience init(_ rows: [NSView], footer: String? = nil, footerLines: Int = 0) {
        self.init(nil, footer: footer, footerLines: footerLines, rows)
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) {
        nil
    }

    private var hasHeaderAccessory = false
    private var hasFooterAccessory = false

    public var header: String? {
        didSet { updateHeader() }
    }

    /// Text under the box: one short sentence, if a mistake or a loss is to be
    /// prevented. A line break starts a paragraph.
    public var footer: String? {
        didSet { updateFooter() }
    }

    public var footerColor: NSColor = .secondaryLabelColor {
        didSet { updateFooter() }
    }

    /// Lines kept under the box whether there is a footer or not. A longer
    /// text ends in a button that shows all of it.
    public var footerLines = 0 {
        didSet { updateFooter() }
    }

    /// Takes the footer's place while there is one. Its section keeps lines
    /// for it: one if it is mostly empty, which takes no room of its own, two
    /// if it mostly has a text.
    public var message: VPhoneFormMessage? {
        didSet { updateFooter() }
    }

    public var rows: [NSView] = [] {
        didSet { updateRows() }
    }

    private func updateHeader() {
        headerLabel.text = header ?? ""
        headerRow.isHidden = !hasHeader
        updateFormSpacing()
    }

    private func updateFooter() {
        let shown = message ?? VPhoneFormMessage(footer ?? "", color: footerColor)
        note.lines = footerLines
        note.show(shown)
        note.isHidden = shown.text.isEmpty && footerLines == 0
        footerRow.isHidden = !hasFooter
        stack.setCustomSpacing(
            footerLines > 0 ? VPhoneFormView.Metrics.keptLinesInset : VPhoneFormView.Metrics.titleSpacing,
            after: box,
        )
        updateFormSpacing()
    }

    fileprivate var hasHeader: Bool {
        !(header ?? "").isEmpty || hasHeaderAccessory
    }

    fileprivate var hasFooter: Bool {
        !(message?.text ?? footer ?? "").isEmpty || footerLines > 0 || hasFooterAccessory
    }

    override open var isHidden: Bool {
        didSet {
            if isHidden != oldValue {
                updateFormSpacing()
            }
        }
    }

    private func updateFormSpacing() {
        var ancestor = superview
        while let view = ancestor, !(view is VPhoneFormColumnView) {
            ancestor = view.superview
        }
        (ancestor as? VPhoneFormColumnView)?.updateSpacing()
    }

    private func updateRows() {
        rowStack.rows = rows
        needsLayout = true
    }

    /// Hiding a row lays the section out again, so the box is settled here.
    override open func layout() {
        super.layout()
        box.isHidden = rows.allSatisfy(\.isHidden)
        rowStack.updateSeparators()
    }
}

/// Rows one under another, with a line between two that show.
private final class VPhoneFormRowStack: NSView {
    /// The line between two rows has a point of its own.
    private let stack = VPhoneStackView.vertical(spacing: 1, [])

    init() {
        super.init(frame: .zero)
        embed(stack)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var rows: [NSView] = [] {
        didSet {
            guard rows != stack.arrangedSubviews else { return }
            stack.setViews([])
            for row in rows {
                // Any view can be a row; one that is not already gets its insets.
                stack.addFullWidth(row)
            }
            updateSeparators()
        }
    }

    func updateSeparators() {
        var isFirst = true
        for row in rows {
            (row as? VPhoneFormRow)?.showsSeparator = !row.isHidden && !isFirst
            if !row.isHidden {
                isFirst = false
            }
        }
    }
}

// MARK: - List

/// The rows of a list whose length changes, in a room for a fixed number of
/// them: more scroll, and with none the room says so. A row of a section.
public final class VPhoneFormListView: NSView {
    private let rowStack = VPhoneFormRowStack()
    private let emptyLabel = VPhoneLabel("", .secondary)

    /// - Parameter visibleRows: how many rows of one line the room holds.
    public init(visibleRows: Int, empty: String = "") {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.text = empty
        embed(NSScrollView.vertical(rowStack, overlaysScroller: true))
        embedCentered(emptyLabel, margin: 8)
        height(CGFloat(visibleRows) * (VPhoneFormView.Metrics.rowMinHeight + 1) - 1)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    public var rows: [NSView] {
        get { rowStack.rows }
        set {
            rowStack.rows = newValue
            emptyLabel.isHidden = !newValue.isEmpty
        }
    }

    /// The row to scroll to once the list has a size.
    private weak var awaited: NSView?

    /// Scrolls until `row`, and the ones beside it, can be seen. Before the
    /// list is on screen this waits for its first layout.
    public func reveal(_ row: NSView) {
        layoutSubtreeIfNeeded()
        guard window != nil, bounds.height > 0 else {
            awaited = row
            return
        }
        awaited = nil
        row.scrollToVisible(row.bounds.insetBy(dx: 0, dy: -VPhoneFormView.Metrics.rowMinHeight))
    }

    override public func layout() {
        super.layout()
        guard window != nil, bounds.height > 0, let row = awaited else { return }
        awaited = nil
        // After this pass, which still places the rows.
        DispatchQueue.main.async { [weak self, weak row] in
            if let self, let row, row.isDescendant(of: self) {
                reveal(row)
            }
        }
    }

    /// What the room says while there are no rows.
    public var empty: String {
        get { emptyLabel.text }
        set { emptyLabel.text = newValue }
    }
}

private final class VPhoneFormBox: NSView {
    override var wantsUpdateLayer: Bool {
        true
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func updateLayer() {
        layer?.cornerRadius = VPhoneFormView.Metrics.cornerRadius
        layer?.cornerCurve = .continuous
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor
        }
    }
}

// MARK: - Row

/// One line of a section: a title with a value or control at the trailing
/// edge, or one view across the whole width.
public class VPhoneFormRow: NSView {
    public let titleLabel: VPhoneLabel
    private let subtitleLabel = VPhoneLabel("", .caption, truncation: .byTruncatingMiddle)
    private let separator = VPhoneDivider(color: .quinaryLabelColor)

    /// A title and what belongs to it.
    public init(_ title: String, _ trailing: NSView? = nil, icon: NSView? = nil, help: String? = nil) {
        titleLabel = VPhoneLabel(title)
        super.init(frame: .zero)
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        // A long value gives way before the title does.
        titleLabel.setContentCompressionResistancePriority(.init(700), for: .horizontal)
        subtitleLabel.isHidden = true
        let titles = VPhoneStackView.vertical(spacing: 2, [titleLabel, subtitleLabel])
        var views: [NSView] = icon.map { [$0] } ?? []
        views.append(titles)
        // A field or a slider takes the rest of the row itself; a spacer would
        // share it.
        if !(trailing is VPhoneTextField || trailing is NSSlider) {
            views.append(VPhoneSpacer(minLength: 0))
        }
        if let trailing {
            views.append(trailing)
        }
        install(
            VPhoneStackView.horizontal(spacing: 8, views),
            spacing: trailing.map(Self.isTallerThanText) == true
                ? VPhoneFormView.Metrics.controlSpacing
                : VPhoneFormView.Metrics.rowSpacing,
        )
        toolTip = help
        switch trailing {
        case is NSPopUpButton, is NSSlider, is VPhoneTextField:
            if trailing?.accessibilityLabel()?.isEmpty != false {
                trailing?.setAccessibilityLabel(title)
            }
        default:
            break
        }
    }

    /// One view across the row.
    public init(content: NSView) {
        titleLabel = VPhoneLabel()
        super.init(frame: .zero)
        install(content)
    }

    /// A title and a value, which can be selected and copied.
    public static func value(
        _ title: String,
        _ value: String = "",
        _ style: VPhoneTextStyle = .secondary,
        help: String? = nil,
    ) -> VPhoneFormValueRow {
        VPhoneFormValueRow(title, value, style, help: help)
    }

    /// A title, and a slider over the trailing part of the row, so that the
    /// sliders of a form start on one line.
    ///
    /// - Parameters:
    ///   - before: what stands at the slider's low end.
    ///   - after: what stands at its high end.
    public static func slider(
        _ title: String,
        _ slider: NSSlider,
        before: NSView? = nil,
        after: NSView? = nil,
    ) -> VPhoneFormRow {
        slider.setAccessibilityLabel(title)
        let label = VPhoneLabel(title)
        // A long title is cut before it widens the window.
        label.setContentCompressionResistancePriority(.init(490), for: .horizontal)
        let group = VPhoneStackView.horizontal([before, slider, after].compactMap(\.self))
        let content = VPhoneStackView.horizontal([label, VPhoneSpacer(), group])
        group.widthAnchor.constraint(equalTo: content.widthAnchor, multiplier: 0.55).isActive = true
        return VPhoneFormRow(content: content)
    }

    /// A title and a switch.
    public static func toggle(_ title: String, _ control: VPhoneSwitch, help: String? = nil) -> VPhoneFormRow {
        control.setAccessibilityLabel(title)
        return VPhoneFormRow(title, control, help: help)
    }

    /// A title, the current value and its stepper. The title is kept up to
    /// date by the caller, as it usually holds the value.
    public static func stepper(_ title: String, _ control: VPhoneStepper) -> VPhoneFormRow {
        control.setAccessibilityLabel(title)
        return VPhoneFormRow(title, control)
    }

    /// Text across the row, wrapped.
    public static func text(_ text: String, _ style: VPhoneTextStyle = .secondary) -> VPhoneFormRow {
        VPhoneFormRow(content: VPhoneLabel.wrapping(text, style))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    public var title: String {
        get { titleLabel.text }
        set { titleLabel.text = newValue }
    }

    /// Whether the row applies now. One that does not stays in its place, with
    /// its text dimmed and its controls off.
    public var isEnabled = true {
        didSet {
            if isEnabled != oldValue {
                Self.setEnabled(isEnabled, in: self)
            }
        }
    }

    private static func setEnabled(_ isEnabled: Bool, in view: NSView) {
        for child in view.subviews {
            if child is VPhoneLabel || child is VPhoneTextField {
                child.alphaValue = isEnabled ? 1 : 0.5
            }
            if child is VPhoneLabel {
                continue
            }
            if let control = child as? NSControl {
                control.isEnabled = isEnabled
            } else {
                setEnabled(isEnabled, in: child)
            }
        }
    }

    /// The box and the lines between rows follow; with every row hidden the
    /// box is too, and AppKit does not lay out what is in it.
    override public var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            var ancestor = superview
            while let view = ancestor, !(view is VPhoneFormSection) {
                ancestor = view.superview
            }
            ancestor?.needsLayout = true
        }
    }

    /// A smaller line under the title.
    public var subtitle: String? {
        didSet {
            subtitleLabel.text = subtitle ?? ""
            subtitleLabel.isHidden = (subtitle ?? "").isEmpty
        }
    }

    var showsSeparator = false {
        didSet { separator.isHidden = !showsSeparator }
    }

    /// Whether `view` is, or holds, a bordered button, a pop-up or a stepper.
    private static func isTallerThanText(_ view: NSView) -> Bool {
        switch view {
        case let stack as NSStackView: stack.arrangedSubviews.contains(where: isTallerThanText)
        case is NSStepper: true
        case is VPhoneCheckbox: false
        case let button as NSButton: button.isBordered
        default: false
        }
    }

    private func install(_ content: NSView, spacing: CGFloat = VPhoneFormView.Metrics.rowSpacing) {
        let metrics = VPhoneFormView.Metrics.self
        translatesAutoresizingMaskIntoConstraints = false
        embed(content, insets: NSEdgeInsets(horizontal: metrics.rowInset, vertical: spacing))
        minHeight(metrics.rowMinHeight)
        separator.isHidden = true
        addSubview(separator)
        NSLayoutConstraint.activate([
            separator.bottomAnchor.constraint(equalTo: topAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: metrics.rowInset),
            trailingAnchor.constraint(equalTo: separator.trailingAnchor, constant: metrics.rowInset),
        ])
    }
}

/// A title and a value that is only read.
public final class VPhoneFormValueRow: VPhoneFormRow {
    private let valueLabel: VPhoneLabel

    init(_ title: String, _ value: String, _ style: VPhoneTextStyle, help: String?) {
        valueLabel = VPhoneLabel(value, style, truncation: .byTruncatingMiddle, selectable: true)
        super.init(title, valueLabel)
        valueLabel.toolTip = help
    }

    public var value: String {
        get { valueLabel.text }
        set { valueLabel.text = newValue }
    }

    public var valueStyle: VPhoneTextStyle {
        get { valueLabel.style }
        set { valueLabel.style = newValue }
    }

    public var help: String? {
        get { valueLabel.toolTip }
        set { valueLabel.toolTip = newValue }
    }
}
