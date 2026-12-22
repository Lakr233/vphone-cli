import AppKit
import VPhoneInterfaceKit

// MARK: - App Info Inspector

/// The trailing inspector: `apps.info`, `apps.binary`, URL schemes and the
/// CoreTelephony network policy of the selected app.
final class VPhoneAppInfoView: NSView {
    private let model: VPhoneAppBrowserModel
    private let switcher = VPhoneSwitcherView()
    private let empty = VPhoneEmptyStateView()

    // Header
    private let nameLabel = VPhoneLabel.wrapping("", .headline, maxLines: 2, selectable: true)
    private let bundleIDLabel = VPhoneLabel.wrapping("", .mono(color: .secondaryLabelColor), maxLines: 2, selectable: true)
    private let spinner = NSProgressIndicator.spinner(.small)

    private let bundleSection = VPhoneAppInfoSectionView(VPhoneLocalization.string("Bundle"))
    private let bundleGrid = VPhoneAppInfoGridView()

    private let containerSection = VPhoneAppInfoSectionView(VPhoneLocalization.string("Data Container"))
    private let containerPlaceholder = VPhoneAppInfoView.placeholder()
    private let containerPath = VPhoneAppInfoView.value()
    private let containerButtons = VPhoneStackView.horizontal([])
    private let groupTitle = VPhoneLabel(VPhoneLocalization.string("App Groups"), .caption)
    private let groupList = VPhoneStackView.vertical(spacing: 8, [])
    private var groups: [VPhoneAppContainer] = []

    private let schemeSection = VPhoneAppInfoSectionView(VPhoneLocalization.string("URL Schemes"))
    private let schemePlaceholder = VPhoneAppInfoView.placeholder()
    private let schemeList = VPhoneAppInfoView.value()

    private let binarySection = VPhoneAppInfoSectionView(VPhoneLocalization.string("Mach-O"))
    private let binaryGrid = VPhoneAppInfoGridView()
    private let signingError = VPhoneLabel.wrapping("", .mono(color: .systemOrange), selectable: true)

    private let entitlementSection = VPhoneAppInfoSectionView(VPhoneLocalization.string("Entitlements"))
    private let entitlementPlaceholder = VPhoneAppInfoView.placeholder()
    private let entitlementList = VPhoneAppInfoView.value()
    private let copyEntitlements = VPhoneButton(
        VPhoneLocalization.string("Copy as Property List"),
        help: VPhoneLocalization.string("Copy the entitlements as an XML property list"),
    ).small()
    private var entitlements: [VPhoneAppEntitlement] = []

    private let networkSection = VPhoneAppInfoSectionView(VPhoneLocalization.string("Network Access"))
    private let networkPlaceholder = VPhoneAppInfoView.placeholder()
    private let networkState = VPhoneAppInfoNoteView()
    private let networkGrid = VPhoneAppInfoGridView()
    private let allowNetwork = VPhoneButton(
        VPhoneLocalization.string("Allow Network"),
        help: VPhoneLocalization.string("Allow Wi-Fi and cellular data for this app"),
    ).small()

    init(model: VPhoneAppBrowserModel) {
        self.model = model
        super.init(frame: .zero)
        embed(switcher)
        let scroll = layOut()
        observe { $0.update(scroll) }
        observe { $0.spinner.isHidden = !$0.model.isLoadingDetail }
        observe { view in
            let model = view.model
            view.allowNetwork.isEnabled = model.detail?.networkPolicy?.allowed == false
                && !model.isBusy && model.control.isConnected
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    // MARK: - Layout

    private func layOut() -> NSScrollView {
        let header = VPhoneStackView.horizontal(alignment: .top, [
            VPhoneStackView.vertical(spacing: 2, [nameLabel, bundleIDLabel]),
            VPhoneSpacer(),
            spinner,
        ])

        bundleSection.add(bundleGrid)

        containerButtons.setViews([
            VPhoneButton(
                VPhoneLocalization.string("Show in Files"),
                help: VPhoneLocalization.string("Open the File Browser at the data container"),
            ) { [model] in
                if let path = model.detail?.dataPath {
                    model.reveal(path: path)
                }
            }.small(),
            VPhoneButton(VPhoneLocalization.string("Copy Path")) { [model] in
                if let path = model.detail?.dataPath {
                    model.copy([path])
                }
            }.small(),
        ])
        containerSection.add(containerPlaceholder)
        containerSection.add(containerPath)
        containerSection.add(containerButtons, fillsWidth: false)
        containerSection.add(groupTitle)
        containerSection.add(groupList)
        containerSection.setSpacing(12, after: containerButtons)

        schemeSection.add(schemePlaceholder)
        schemeSection.add(schemeList)

        binarySection.add(binaryGrid)
        binarySection.add(signingError)

        // A click would otherwise redraw the attributed text in one style.
        entitlementList.allowsEditingTextAttributes = true
        copyEntitlements.onPress = { [model] in
            if let detail = model.detail {
                model.copy([detail.entitlementsPlist])
            }
        }
        entitlementSection.add(entitlementPlaceholder)
        entitlementSection.add(entitlementList)
        entitlementSection.add(copyEntitlements, fillsWidth: false)

        allowNetwork.onPress = { [model] in Task { await model.repairNetworkPolicy() } }
        networkSection.add(networkPlaceholder)
        networkSection.add(networkState)
        networkSection.add(networkGrid)
        networkSection.add(allowNetwork, fillsWidth: false)

        let content = VPhoneStackView.vertical(spacing: 16, [])
        for part in [
            header, bundleSection, containerSection, schemeSection, binarySection, entitlementSection, networkSection,
        ] {
            content.addFullWidth(part)
        }
        return .vertical(content, insets: NSEdgeInsets(all: 12))
    }

    private static func placeholder() -> VPhoneLabel {
        .wrapping("", .system(11, color: .secondaryLabelColor))
    }

    /// A selectable monospaced value that wraps long paths instead of clipping.
    fileprivate static func value(secondary: Bool = false) -> VPhoneLabel {
        .wrapping("", .mono(color: secondary ? .secondaryLabelColor : .labelColor), selectable: true)
    }

    // MARK: - Content

    private func update(_ scroll: NSScrollView) {
        if let detail = model.detail, model.selectedApp?.id == detail.bundleID {
            updateHeader(detail)
            updateContainers(detail)
            updateSchemes(detail)
            updateBinary(detail)
            updateEntitlements(detail)
            updateNetwork(detail)
            switcher.show(scroll)
        } else if model.selection.count > 1 {
            showEmpty(
                VPhoneLocalization.string("Multiple Apps Selected"),
                symbol: "square.stack",
                message: VPhoneLocalization.string("Select one app to see its info."),
            )
        } else if model.selectedApp == nil || switcher.current == nil {
            showEmpty(
                VPhoneLocalization.string("No App Selected"),
                symbol: "info.circle",
                message: VPhoneLocalization.string("Select an app to see its bundle, binary and data container."),
            )
        }
        // Otherwise the detail of another app is a moment away, and what is
        // shown stays until then.
    }

    private func showEmpty(_ title: String, symbol: String, message: String) {
        empty.set(title, symbol: symbol, message: message)
        switcher.show(empty)
    }

    private func updateHeader(_ detail: VPhoneAppDetail) {
        nameLabel.text = detail.displayName
        bundleIDLabel.text = detail.bundleID
        bundleSection.error = detail.infoError
        bundleGrid.setRows([
            (VPhoneLocalization.string("Version"), detail.version),
            (VPhoneLocalization.string("Build"), detail.build),
            (VPhoneLocalization.string("Type"), detail.type),
            (VPhoneLocalization.string("Signer"), detail.signer),
            (VPhoneLocalization.string("Minimum OS"), detail.minimumOS),
            (VPhoneLocalization.string("SDK"), detail.sdk),
            (VPhoneLocalization.string("Path"), detail.bundlePath),
            (VPhoneLocalization.string("Executable"), detail.executable),
        ])
    }

    private func updateContainers(_ detail: VPhoneAppDetail) {
        let hasData = !detail.dataPath.isEmpty
        containerPlaceholder.isHidden = hasData
        containerPlaceholder.text = detail.hasInfo
            ? VPhoneLocalization.string("This app has no data container.")
            : VPhoneLocalization.string("Loading…")
        containerPath.isHidden = !hasData
        containerPath.text = detail.dataPath
        containerButtons.isHidden = !hasData
        groupTitle.isHidden = detail.groupContainers.isEmpty
        groupList.isHidden = detail.groupContainers.isEmpty
        guard groups != detail.groupContainers else { return }
        groups = detail.groupContainers
        groupList.setViews([])
        for group in groups {
            groupList.addFullWidth(VPhoneAppInfoGroupView(group, model: model))
        }
    }

    private func updateSchemes(_ detail: VPhoneAppDetail) {
        let schemes = detail.urlSchemes
        schemePlaceholder.isHidden = !schemes.isEmpty
        schemePlaceholder.text = detail.hasInfo
            ? VPhoneLocalization.string("This app declares no URL schemes.")
            : VPhoneLocalization.string("Loading…")
        schemeList.isHidden = schemes.isEmpty
        schemeList.text = schemes.map { "\($0)://" }.joined(separator: "\n")
    }

    private func updateBinary(_ detail: VPhoneAppDetail) {
        binarySection.error = detail.binaryError
        let encrypted = detail.encrypted.map {
            $0 ? VPhoneLocalization.string("Yes (FairPlay)") : VPhoneLocalization.string("No")
        }
        binaryGrid.setRows([
            (VPhoneLocalization.string("Encrypted"), encrypted ?? ""),
            (
                VPhoneLocalization.string("Entitlements"),
                detail.hasBinary || detail.hasInfo ? String(detail.entitlements.count) : "",
            ),
        ])
        signingError.isHidden = detail.signingError == nil
        signingError.text = detail.signingError ?? ""
    }

    private func updateEntitlements(_ detail: VPhoneAppDetail) {
        let isEmpty = detail.entitlements.isEmpty
        entitlementPlaceholder.isHidden = !isEmpty
        entitlementPlaceholder.text = detail.hasBinary || detail.hasInfo
            ? VPhoneLocalization.string("The binary has no entitlements.")
            : VPhoneLocalization.string("Loading…")
        entitlementList.isHidden = isEmpty
        copyEntitlements.isHidden = isEmpty
        guard entitlements != detail.entitlements else { return }
        entitlements = detail.entitlements
        entitlementList.attributedStringValue = Self.text(entitlements)
    }

    /// Each key over its value, indented. One text, so that an app with
    /// hundreds of entitlements costs one label and can be selected across.
    private static func text(_ entitlements: [VPhoneAppEntitlement]) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for (index, entitlement) in entitlements.enumerated() {
            let key = NSMutableParagraphStyle()
            key.paragraphSpacingBefore = index == 0 ? 0 : 8
            text.append(NSAttributedString(string: entitlement.key + "\n", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: key,
            ]))
            let value = NSMutableParagraphStyle()
            value.firstLineHeadIndent = 8
            value.headIndent = 8
            value.paragraphSpacingBefore = 2
            let end = index == entitlements.count - 1 ? "" : "\n"
            text.append(NSAttributedString(string: entitlement.value + end, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: value,
            ]))
        }
        return text
    }

    private func updateNetwork(_ detail: VPhoneAppDetail) {
        networkSection.error = detail.networkPolicyError
        let policy = detail.networkPolicy
        networkPlaceholder.isHidden = policy != nil || detail.networkPolicyError != nil
        networkPlaceholder.text = VPhoneLocalization.string("Loading…")
        networkState.isHidden = policy == nil
        allowNetwork.isHidden = policy == nil
        networkGrid.setRows(policy?.entries.map { ($0.title, $0.value) } ?? [])
        guard let policy else { return }
        networkState.set(
            policy.allowed
                ? VPhoneLocalization.string("Wi-Fi and cellular data allowed")
                : VPhoneLocalization.string("Network access is restricted"),
            symbol: policy.allowed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            color: policy.allowed ? .systemGreen : .systemOrange,
        )
    }
}

// MARK: - Section

/// A small uppercase title over a line, what went wrong, and the content.
private final class VPhoneAppInfoSectionView: NSView {
    private let note = VPhoneAppInfoNoteView(selectable: true)
    private let stack = VPhoneStackView.vertical([])

    init(_ title: String) {
        super.init(frame: .zero)
        stack.addFullWidth(VPhoneLabel(title.localizedUppercase, .system(11, weight: .semibold, color: .secondaryLabelColor)))
        stack.addFullWidth(VPhoneDivider())
        stack.addFullWidth(note)
        note.isHidden = true
        embed(stack)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var error: String? {
        didSet {
            note.isHidden = error == nil
            note.set(error ?? "", symbol: "exclamationmark.triangle.fill", color: .systemOrange)
        }
    }

    /// Text fills the section's width, so that it wraps there; buttons keep
    /// their own.
    func add(_ view: NSView, fillsWidth: Bool = true) {
        if fillsWidth {
            stack.addFullWidth(view)
        } else {
            stack.addArrangedSubview(view)
        }
    }

    func setSpacing(_ spacing: CGFloat, after view: NSView) {
        stack.setCustomSpacing(spacing, after: view)
    }
}

/// A colored symbol beside a sentence that wraps.
private final class VPhoneAppInfoNoteView: NSView {
    private let symbolView = VPhoneSymbolView()
    private let label: VPhoneLabel

    init(selectable: Bool = false) {
        label = .wrapping("", .system(11), selectable: selectable)
        super.init(frame: .zero)
        embed(VPhoneStackView.horizontal(spacing: 6, alignment: .firstBaseline, [symbolView, label]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func set(_ text: String, symbol: String, color: NSColor) {
        symbolView.set(symbol, size: 11, color: color)
        label.text = text
    }
}

// MARK: - App Group

/// An app group's identifier over its path, with a menu for the path.
private final class VPhoneAppInfoGroupView: NSView {
    init(_ group: VPhoneAppContainer, model: VPhoneAppBrowserModel) {
        super.init(frame: .zero)
        let stack = VPhoneStackView.vertical(spacing: 2, [])
        let identifier = VPhoneAppInfoView.value()
        identifier.text = group.identifier
        let path = VPhoneAppInfoView.value(secondary: true)
        path.text = group.path
        let menu = VPhoneDynamicMenu {
            [
                VPhoneMenuItem(VPhoneLocalization.string("Show in Files")) { model.reveal(path: group.path) },
                VPhoneMenuItem(VPhoneLocalization.string("Copy Path")) { model.copy([group.path]) },
            ]
        }
        for label in [identifier, path] {
            stack.addFullWidth(label)
            label.menu = menu
        }
        embed(stack)
        self.menu = menu
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}

// MARK: - Key-Value Grid

/// Label and value rows; empty values are left out.
private final class VPhoneAppInfoGridView: NSView {
    private let grid = NSGridView()
    private var rows: [(title: VPhoneLabel, value: VPhoneLabel)] = []

    init() {
        super.init(frame: .zero)
        grid.addColumn(with: [])
        grid.addColumn(with: [])
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.rowAlignment = .firstBaseline
        grid.columnSpacing = 8
        grid.rowSpacing = 4
        embed(grid)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Fills the rows in place, adding rows only when there are more. Without
    /// a value to show the grid is hidden.
    func setRows(_ content: [(String, String)]) {
        // A grid with every row hidden pulls itself, and with it the pane, to
        // no width, also while it is hidden itself. Its rows stay as they are.
        isHidden = content.allSatisfy(\.1.isEmpty)
        guard !isHidden else { return }
        while rows.count < content.count {
            let title = VPhoneLabel("", .system(11, color: .secondaryLabelColor)).fixedWidth()
            let value = VPhoneAppInfoView.value()
            // The titles are as wide as the longest; the values get the rest.
            let width = value.widthAnchor.constraint(equalToConstant: 1000)
            width.priority = .defaultLow
            width.isActive = true
            grid.addRow(with: [title, value])
            rows.append((title, value))
        }
        for (index, row) in rows.enumerated() {
            let (title, value) = index < content.count ? content[index] : ("", "")
            row.title.text = title
            row.value.text = value
            grid.row(at: index).isHidden = value.isEmpty
        }
    }
}
