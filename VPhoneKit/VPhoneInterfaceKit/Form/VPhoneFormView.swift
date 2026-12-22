import AppKit

// MARK: - Form

/// A scrolled column of titled groups of rows, as System Settings draws them.
///
/// Sections and rows are views made once. Hide and show them with `isHidden`;
/// the rest closes up. For a list that changes, give a section new `rows`.
public final class VPhoneFormView: NSView {
    public enum Metrics {
        public static let margin: CGFloat = 20
        static let sectionSpacing: CGFloat = 20
        static let rowInset: CGFloat = 10
        static let rowSpacing: CGFloat = 8
        static let rowMinHeight: CGFloat = 36
        static let cornerRadius: CGFloat = if #available(macOS 26, *) { 12 } else { 8 }
    }

    public let scrollView: NSScrollView
    private let stack: VPhoneStackView

    /// - Parameter topMargin: the room above the first section; an inspector
    ///   under a toolbar leaves it out.
    public init(_ sections: [NSView] = [], topMargin: CGFloat = Metrics.margin) {
        stack = VPhoneStackView.vertical(spacing: Metrics.sectionSpacing, [])
        scrollView = NSScrollView.vertical(stack, insets: NSEdgeInsets(
            top: topMargin, left: Metrics.margin, bottom: Metrics.margin, right: Metrics.margin,
        ))
        super.init(frame: .zero)
        embed(scrollView)
        setSections(sections)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    public func setSections(_ sections: [NSView]) {
        stack.setViews([])
        for section in sections {
            stack.addFullWidth(section)
        }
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

// MARK: - Section

/// Rows in one rounded box, with a title over it and a note under it.
public final class VPhoneFormSection: NSView {
    private let stack: VPhoneStackView
    private let box = VPhoneFormBox()
    private let rowStack = VPhoneStackView.vertical(spacing: 0, [])
    private let headerLabel = VPhoneLabel("", .headline, truncation: .byTruncatingMiddle)
    private let headerRow: VPhoneStackView
    private let footerLabel = VPhoneLabel.wrapping("", VPhoneTextStyle(
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .secondaryLabelColor,
    ))
    private let footerRow: VPhoneStackView

    /// - Parameters:
    ///   - headerAccessory: a view at the trailing end of the title's line.
    ///   - footerAccessory: buttons under the box, at the trailing edge.
    public init(
        _ header: String? = nil,
        footer: String? = nil,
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
        stack = VPhoneStackView.vertical(spacing: 8, [])
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        footerRow.addFullWidth(footerLabel)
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
        self.rows = rows
        updateRows()
        updateHeader()
        updateFooter()
    }

    /// Rows in a box with no title.
    public convenience init(_ rows: [NSView], footer: String? = nil) {
        self.init(nil, footer: footer, rows)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private var hasHeaderAccessory = false
    private var hasFooterAccessory = false

    public var header: String? {
        didSet { updateHeader() }
    }

    /// Text under the box, in the secondary color.
    public var footer: String? {
        didSet { updateFooter() }
    }

    public var footerColor: NSColor {
        get { footerLabel.textColor ?? .secondaryLabelColor }
        set { footerLabel.textColor = newValue }
    }

    public var rows: [NSView] = [] {
        didSet { updateRows() }
    }

    private func updateHeader() {
        headerLabel.text = header ?? ""
        headerRow.isHidden = (header ?? "").isEmpty && !hasHeaderAccessory
    }

    private func updateFooter() {
        footerLabel.text = footer ?? ""
        footerLabel.isHidden = (footer ?? "").isEmpty
        footerRow.isHidden = footerLabel.isHidden && !hasFooterAccessory
    }

    private func updateRows() {
        guard rows != rowStack.arrangedSubviews else { return }
        rowStack.setViews([])
        for row in rows {
            // Any view can be a row; one that is not already gets its insets.
            rowStack.addFullWidth(row)
        }
        needsLayout = true
    }

    /// Hiding a row lays the section out again, so the lines between rows are
    /// settled here.
    override public func layout() {
        super.layout()
        var isFirst = true
        for case let row as VPhoneFormRow in rows {
            row.showsSeparator = !row.isHidden && !isFirst
            if !row.isHidden {
                isFirst = false
            }
        }
        box.isHidden = isFirst && !rows.contains { !($0 is VPhoneFormRow) }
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
        layer?.borderWidth = 1
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.quinarySystemFill.cgColor
            layer?.borderColor = NSColor.quinaryLabelColor.cgColor
        }
    }
}

// MARK: - Row

/// One line of a section: a title with a value or control at the trailing
/// edge, or one view across the whole width.
public class VPhoneFormRow: NSView {
    public let titleLabel: VPhoneLabel
    private let subtitleLabel = VPhoneLabel("", .caption, truncation: .byTruncatingMiddle)
    private let separator = VPhoneDivider()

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
        install(VPhoneStackView.horizontal(spacing: 8, views))
        toolTip = help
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

    private func install(_ content: NSView) {
        let metrics = VPhoneFormView.Metrics.self
        translatesAutoresizingMaskIntoConstraints = false
        embed(content, insets: NSEdgeInsets(horizontal: metrics.rowInset, vertical: metrics.rowSpacing))
        minHeight(metrics.rowMinHeight)
        separator.isHidden = true
        addSubview(separator)
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: topAnchor),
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
