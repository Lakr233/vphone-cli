import AppKit
import VPhoneInterfaceKit

/// Key facts for the selected service beside launchd's `print` description.
final class VPhoneServiceDetailView: NSView {
    private let model: VPhoneServicesModel
    private let switcher = VPhoneSwitcherView()
    private let empty = VPhoneEmptyStateView(
        VPhoneLocalization.string("No Service Selected"),
        symbol: "doc.text.magnifyingglass",
        message: VPhoneLocalization.string("Select a service to see launchd's description."),
    )
    private let facts = VPhoneServiceFactsView()
    private let descriptionSwitcher = VPhoneSwitcherView()
    private let descriptionText = VPhoneTextView(editable: false, inset: NSSize(width: 7, height: 12))
    private let descriptionError = VPhoneServiceDetailErrorView()
    private let descriptionLoading = VPhoneLoadingView(size: .small)
    private lazy var content = makeContent()

    init(model: VPhoneServicesModel) {
        self.model = model
        super.init(frame: .zero)
        embed(switcher)
        observe { view in
            guard let row = view.model.selectedRow else {
                view.switcher.show(view.empty)
                return
            }
            view.facts.update(row, detail: view.detail(of: row))
            view.switcher.show(view.content)
        }
        observe { $0.updateDescription() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private func makeContent() -> NSView {
        let factsScroll = NSScrollView.vertical(facts, insets: NSEdgeInsets(all: 12))
        let divider = VPhoneDivider(vertical: true)
        let content = NSView()
        for part in [factsScroll, divider, descriptionSwitcher] {
            part.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(part)
            NSLayoutConstraint.activate([
                part.topAnchor.constraint(equalTo: content.topAnchor),
                part.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        }
        factsScroll.width(280)
        NSLayoutConstraint.activate([
            factsScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            divider.leadingAnchor.constraint(equalTo: factsScroll.trailingAnchor),
            descriptionSwitcher.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            descriptionSwitcher.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        return content
    }

    /// launchd's description, once it is the selected service's own.
    private func detail(of row: VPhoneServiceRow) -> VPhoneServicesModel.Detail? {
        model.detail.flatMap { $0.label == row.label ? $0 : nil }
    }

    // MARK: - Description

    private func updateDescription() {
        guard let row = model.selectedRow else { return }
        if let detail = detail(of: row) {
            descriptionText.textView.textColor = detail.text.isEmpty ? .secondaryLabelColor : .labelColor
            descriptionText.text = detail.text.isEmpty
                ? VPhoneLocalization.string("launchd returned an empty description.")
                : detail.text
            descriptionText.textView.setAccessibilityLabel(
                VPhoneLocalization.string("launchd description of \(row.label)"),
            )
            if descriptionSwitcher.current !== descriptionText {
                descriptionSwitcher.show(descriptionText)
                descriptionText.textView.scroll(.zero)
            }
        } else if let error = model.detailError {
            descriptionError.message = error
            descriptionSwitcher.show(descriptionError)
        } else {
            descriptionSwitcher.show(descriptionLoading)
        }
    }
}

// MARK: - Facts

private final class VPhoneServiceFactsView: NSView {
    private let labelValue = wrappingValue()
    private let stateValue = VPhoneServiceStateLabelView(selectable: true)
    private let pidValue = value()
    private let lastExitValue = value()
    private let disabledValue = value()
    private let domainsValue = value()
    private let programValue = wrappingValue()
    private let printedFromValue = value()
    private var printedFromRow: NSGridRow?

    init() {
        super.init(frame: .zero)
        let rows: [(title: String, value: NSView)] = [
            (VPhoneLocalization.string("Label"), labelValue),
            (VPhoneLocalization.string("State"), stateValue),
            (VPhoneLocalization.string("PID"), pidValue),
            (VPhoneLocalization.string("Last Exit"), lastExitValue),
            (VPhoneLocalization.string("Disabled"), disabledValue),
            (VPhoneLocalization.string("Domains"), domainsValue),
            (VPhoneLocalization.string("Program"), programValue),
            (VPhoneLocalization.string("Printed From"), printedFromValue),
        ]
        let titles = rows.map { VPhoneLabel($0.title, .caption, selectable: true) }
        let grid = NSGridView(views: zip(titles, rows).map { [$0, $1.value] })
        grid.columnSpacing = 8
        grid.rowSpacing = 4
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = titles.map { $0.intrinsicContentSize.width.rounded(.up) }.max() ?? 0
        grid.column(at: 1).xPlacement = .fill
        printedFromRow = grid.row(at: rows.count - 1)
        embed(grid)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(_ row: VPhoneServiceRow, detail: VPhoneServicesModel.Detail?) {
        set(labelValue, row.label)
        stateValue.isRunning = row.isRunning
        set(pidValue, row.pidText)
        lastExitValue.text = row.lastExit.text + (row.lastExitStatus.map { $0 == 0 ? "" : "  (\($0))" } ?? "")
        lastExitValue.textColor = row.lastExit.isAbnormal ? .systemOrange : .labelColor
        lastExitValue.toolTip = row.lastExit.help
        set(disabledValue, row.disabledText)
        set(domainsValue, row.domainText.isEmpty ? "—" : row.domainText)
        set(programValue, row.program ?? "—")
        set(printedFromValue, detail?.domain ?? "")
        printedFromRow?.isHidden = detail == nil
    }

    private func set(_ label: VPhoneLabel, _ value: String) {
        label.text = value
        label.toolTip = value
    }

    private static func value() -> VPhoneLabel {
        VPhoneLabel("", .mono(), truncation: .byTruncatingMiddle, selectable: true)
    }

    /// A long label or path, wrapped to three lines before it truncates.
    private static func wrappingValue() -> VPhoneLabel {
        .wrapping("", .mono(), maxLines: 3, selectable: true)
    }
}

// MARK: - Error

/// Why launchd's description could not be read, at the top of its pane.
private final class VPhoneServiceDetailErrorView: NSView {
    private let label = VPhoneLabel.wrapping("", .secondary, selectable: true)

    init() {
        super.init(frame: .zero)
        let symbol = VPhoneSymbolView(
            "exclamationmark.triangle",
            size: NSFont.systemFontSize,
            color: .secondaryLabelColor,
        )
        let row = VPhoneStackView.horizontal(spacing: 6, alignment: .firstBaseline, [symbol, label])
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var message: String {
        get { label.text }
        set { label.text = newValue }
    }
}
