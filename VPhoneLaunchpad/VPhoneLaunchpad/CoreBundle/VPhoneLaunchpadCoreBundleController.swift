import AppKit
import UniformTypeIdentifiers
import VPhoneInterfaceKit

/// The installed VPhone.bundle versions and the releases to install.
final class VPhoneLaunchpadCoreBundleController: VPhoneSheetController {
    private let model: VPhoneLaunchpadModel
    private let bundles: VPhoneLaunchpadCoreBundle

    init(model: VPhoneLaunchpadModel) {
        self.model = model
        bundles = model.bundles
        super.init(title: String(localized: "Core Bundle"), width: VPhoneLaunchpadSheetSize.width)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        install(
            content: VPhoneFormView([installedSection, availableSection]),
            accessory: [checkForUpdatesButton, installLocalButton],
            actions: [VPhoneButton(String(localized: "Done")) { [weak self] in self?.dismissSheet() }.asDefault()],
        )
        view.height(520)

        observe { $0.updateInstalled() }
        observe { $0.updateAvailable() }
        observe { $0.updateFooter() }
        alertErrors { [bundles] in bundles.actionError } clear: { [bundles] in bundles.actionError = nil }
    }

    // MARK: - Footer

    private lazy var checkForUpdatesButton = VPhoneButton(
        String(localized: "Check for Updates"),
        help: String(localized: "Reload releases and builds, and run host preflight again."),
    ) { [bundles] in Task { await bundles.refresh() } }

    private lazy var installLocalButton = VPhoneButton(
        String(localized: "Install Local Build…"),
    ) { [weak self] in self?.chooseLocalBuild() }

    private func updateFooter() {
        checkForUpdatesButton.isEnabled = !bundles.isInstalling
        installLocalButton.isEnabled = model.canInstallBundles
        installLocalButton.toolTip = model.canInstallBundles
            ? String(localized: "Install a VPhone.bundle folder or .zip built on this Mac.")
            : String(localized: "Installing needs the privileged helper and Developer Tools access.")
    }

    // MARK: - Installed

    private let installedSection = VPhoneFormSection(
        String(localized: "Installed"),
        footer: [
            String(localized: "New machines use the default version. Each machine keeps its own Core Bundle, which you change from the machine list."),
            String(localized: "Stored in \(VPhoneLaunchpadBundleStore.root.path) and managed by the helper."),
        ].joined(separator: "\n"),
    )
    /// Kept by version, so a check that ends changes its row in place.
    private var installedRows: [String: (row: VPhoneFormRow, view: VPhoneLaunchpadInstalledBundleRowView)] = [:]

    private func updateInstalled() {
        let installed = bundles.installed
        installedSection.isHidden = installed.isEmpty
        installedRows = Dictionary(installed.map { bundle in
            (bundle.version, installedRows[bundle.version] ?? makeInstalledRow(bundle.version))
        }, uniquingKeysWith: { first, _ in first })
        installedSection.rows = installed.compactMap { installedRows[$0.version]?.row }
        for bundle in installed {
            let status = checkStatus(bundle)
            installedRows[bundle.version]?.view.update(
                origin: Self.origin(bundle),
                isDefault: bundle.version == bundles.defaultVersion,
                users: model.machines.machineNames(boundTo: bundle.version),
                status: status,
                summary: Self.checkSummary(bundle, status),
                help: Self.checkHelp(bundle),
            )
        }
    }

    private func makeInstalledRow(_ version: String) -> (VPhoneFormRow, VPhoneLaunchpadInstalledBundleRowView) {
        let view = VPhoneLaunchpadInstalledBundleRowView(version) { [weak self] in self?.menuItems(for: version) ?? [] }
        return (VPhoneFormRow(content: view), view)
    }

    private func menuItems(for version: String) -> [NSMenuItem] {
        guard let bundle = bundles.installed.first(where: { $0.version == version }) else {
            return []
        }
        let bundles = bundles
        let isCompatible = VPhoneLaunchpadNames.isCompatibleBundleVersion(version)
        var items: [NSMenuItem] = [
            VPhoneMenuItem(
                String(localized: "Set as Default"),
                isEnabled: version != bundles.defaultVersion && isCompatible,
            ) { Task { await bundles.setDefault(version) } },
            VPhoneMenuItem(String(localized: "Run Preflight Again"), isEnabled: isCompatible) {
                Task { await bundles.verify(version) }
            },
        ]
        if bundles.isAccepted(version) {
            items.append(VPhoneMenuItem(String(localized: "Require Preflight")) { bundles.setAccepted(version, false) })
        } else if bundle.preflight == .failed, isCompatible {
            items.append(VPhoneMenuItem(String(localized: "Use Without Preflight")) { bundles.setAccepted(version, true) })
        }
        items += [
            VPhoneMenuItem(String(localized: "Show in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([VPhoneLaunchpadBundleStore.bundle(version: version)])
            },
            .separator(),
            VPhoneMenuItem(
                String(localized: "Remove…"),
                isEnabled: !bundles.isInstalling,
                isDestructive: true,
            ) { [weak self] in self?.confirmRemoval(of: version) },
        ]
        return items
    }

    private func confirmRemoval(of version: String) {
        let users = model.machines.machineNames(boundTo: version)
        view.window?.confirm(
            String(localized: "Remove VPhone.bundle \(version)?"),
            users.isEmpty
                ? String(localized: "Machines are not affected. You can install this version again later.")
                : String(localized: "\(users.formatted(.list(type: .and))) use this version and will be marked Damaged until you choose another Core Bundle for them or install it again."),
            action: String(localized: "Remove"),
            isDestructive: true,
            cancel: String(localized: "Cancel"),
        ) { [model] in Task { await model.removeBundle(version) } }
    }

    /// Where a bundle came from and when it was installed.
    private static func origin(_ bundle: VPhoneLaunchpadCoreBundle.Installed) -> String {
        let installedAt = bundle.receipt.installedAt
        let digest = shortDigest(bundle.receipt.sha256)
        if VPhoneLaunchpadLocalBundle.isLocal(version: bundle.version) {
            if let build = localBuild(bundle.version) {
                return String(localized: "Local build \(build), installed \(installedAt.formatted(date: .abbreviated, time: .shortened)), SHA-256 \(digest)")
            }
            return String(localized: "Local build, installed \(installedAt.formatted(date: .abbreviated, time: .shortened)), SHA-256 \(digest)")
        }
        if bundle.version != VPhoneLaunchpadNames.bundleVersion(of: bundle.version) {
            return String(localized: "GitHub Actions build, installed \(installedAt.formatted(date: .abbreviated, time: .shortened)), SHA-256 \(digest)")
        }
        return String(localized: "Installed \(installedAt.formatted(date: .abbreviated, time: .omitted)), SHA-256 \(digest)")
    }

    /// The build identifier of a `-local.<build>` version; nil for the bare
    /// `-local` an older Launchpad used.
    static func localBuild(_ version: String) -> String? {
        guard VPhoneLaunchpadLocalBundle.isLocal(version: version),
              let marker = version.range(of: "\(VPhoneLaunchpadLocalBundle.versionSuffix).", options: .backwards)
        else { return nil }
        return String(version[marker.upperBound...])
    }

    /// Policy exception and preflight folded into one status: the worst of
    /// the two, with a skipped preflight shown as a warning.
    private func checkStatus(_ bundle: VPhoneLaunchpadCoreBundle.Installed) -> VPhoneLaunchpadStatus {
        if bundle.policy == .running || bundle.preflight == .running {
            return .running
        }
        if bundle.policy == .passed, bundle.preflight == .passed {
            return .passed
        }
        if bundles.isAccepted(bundle.version) {
            return .warning
        }
        return bundle.policy == .pending && bundle.preflight == .pending ? .pending : .failed
    }

    private static func checkSummary(
        _ bundle: VPhoneLaunchpadCoreBundle.Installed,
        _ status: VPhoneLaunchpadStatus,
    ) -> String {
        switch status {
        case .running: String(localized: "Checking…")
        case .passed: String(localized: "Preflight passed")
        case .warning: String(localized: "Preflight skipped")
        case .pending: String(localized: "Not checked")
        case .failed: bundle.policy != .passed ? String(localized: "Not allowed to run") : String(localized: "Preflight failed")
        }
    }

    private static func checkHelp(_ bundle: VPhoneLaunchpadCoreBundle.Installed) -> String {
        let policy = bundle.policy == .passed ? String(localized: "Allowed to run.") : String(localized: "Not allowed to run.")
        return bundle.preflightDetail.isEmpty ? policy : "\(policy)\n\(bundle.preflightDetail)"
    }

    // MARK: - Available

    private let availableSection = VPhoneFormSection(String(localized: "Available"))
    private let releasesErrorLabel = VPhoneLabel.wrapping("", .secondary)
    private lazy var releasesErrorRow = VPhoneFormRow(content: VPhoneIconLabel(
        icon: VPhoneSymbolView("exclamationmark.triangle", color: .secondaryLabelColor),
        label: releasesErrorLabel,
    ))
    private lazy var loadingRow = VPhoneFormRow(content: VPhoneStackView.horizontal([
        NSProgressIndicator.spinner(.small),
        VPhoneLabel(String(localized: "Loading releases…"), .secondary),
    ]))
    private lazy var noReleasesRow = VPhoneFormRow.text(String(localized: "No versions available."))
    private lazy var allInstalledRow = VPhoneFormRow.text(String(localized: "Every release is installed."))
    private var releaseRows: [String: (row: VPhoneFormRow, view: VPhoneLaunchpadReleaseRowView)] = [:]

    private func updateAvailable() {
        let releases = bundles.releases
        let notInstalled = releases.filter { release in
            !bundles.installed.contains { $0.version == release.version }
        }
        releaseRows = Dictionary(notInstalled.map { release in
            (release.version, releaseRows[release.version] ?? makeReleaseRow())
        }, uniquingKeysWith: { first, _ in first })
        for release in notInstalled {
            releaseRows[release.version]?.view.update(
                release,
                isProminent: release == bundles.availableUpdate,
                canInstall: model.canInstallBundles,
            )
        }

        if let error = bundles.releasesError, releases.isEmpty {
            releasesErrorLabel.text = error
            availableSection.rows = [releasesErrorRow]
        } else if releases.isEmpty {
            availableSection.rows = [bundles.isFetchingReleases ? loadingRow : noReleasesRow]
        } else if notInstalled.isEmpty {
            availableSection.rows = [allInstalledRow]
        } else {
            availableSection.rows = notInstalled.compactMap { releaseRows[$0.version]?.row }
        }
    }

    private func makeReleaseRow() -> (VPhoneFormRow, VPhoneLaunchpadReleaseRowView) {
        let view = VPhoneLaunchpadReleaseRowView { [model] release in
            Task { await model.installBundle(release) }
        }
        return (VPhoneFormRow(content: view), view)
    }

    // MARK: - Local build

    private func chooseLocalBuild() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Install Local Build")
        panel.message = String(localized: "Choose a VPhone.bundle folder or a .zip that contains one.")
        panel.prompt = String(localized: "Install")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip, .bundle]
        panel.present { [model] url in
            Task { await model.installLocalBundle(url) }
        }
    }

    // MARK: - Formatting

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func shortDigest(_ digest: String) -> String {
        "\(digest.prefix(8))…"
    }
}

// MARK: - Rows

/// A bundle's name and a badge over smaller lines, with a status or button at
/// the trailing edge, on the name's line.
private class VPhoneLaunchpadBundleRowView: NSView {
    let titleLabel = VPhoneLabel("", .body, truncation: .byTruncatingMiddle)
    let badgeLabel: VPhoneLabel

    /// - Parameters:
    ///   - trailing: what stands at the trailing edge.
    ///   - baseline: the part of it whose text is on the name's line.
    init(
        badge: String,
        color: NSColor,
        captions: [VPhoneLabel],
        spacing: CGFloat,
        trailing: NSView,
        baseline: NSView,
    ) {
        badgeLabel = VPhoneLabel(badge, .body.colored(color)).fixedWidth()
        super.init(frame: .zero)
        let column = VPhoneStackView.vertical(spacing: 2, [])
        let name = VPhoneStackView.horizontal(spacing: 6, alignment: .firstBaseline, [titleLabel, badgeLabel, VPhoneSpacer()])
        // Pulled taller, it would put the name at its bottom and the badge at
        // its top.
        name.setHuggingPriority(.required, for: .vertical)
        for line in [name] + captions {
            column.addFullWidth(line)
        }
        for part in [column, trailing] {
            part.translatesAutoresizingMaskIntoConstraints = false
            addSubview(part)
            NSLayoutConstraint.activate([
                part.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
                part.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            ])
        }
        // As tall as the taller of the two: a button is taller than the name it
        // is aligned with.
        let top = column.topAnchor.constraint(equalTo: topAnchor)
        let bottom = column.bottomAnchor.constraint(equalTo: bottomAnchor)
        top.priority = .init(490)
        bottom.priority = .init(490)
        NSLayoutConstraint.activate([
            top,
            bottom,
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            trailing.leadingAnchor.constraint(equalTo: column.trailingAnchor, constant: 2 * spacing + 8),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor),
            baseline.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}

private final class VPhoneLaunchpadInstalledBundleRowView: VPhoneLaunchpadBundleRowView {
    private let originLabel = VPhoneLabel.wrapping("", .caption)
    private let usersLabel = VPhoneLabel.wrapping("", .caption)
    private let checkLabel: VPhoneIconLabel
    private let statusView = VPhoneLaunchpadStatusView()

    init(_ version: String, menu: @escaping @MainActor () -> [NSMenuItem]) {
        let summaryLabel = VPhoneLabel("", .system(NSFont.systemFontSize - 1))
        // The lines beside it wrap before the summary is cut short.
        summaryLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        summaryLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        checkLabel = VPhoneIconLabel(icon: statusView, label: summaryLabel)
        let menuButton = VPhoneMenuButton("", menu)
        menuButton.isBordered = false
        (menuButton.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        menuButton.item(at: 0)?.image = .symbol("ellipsis")
        menuButton.imagePosition = .imageOnly
        // The three dots alone are too low to click.
        menuButton.height(16)
        super.init(
            badge: String(localized: "Default"),
            color: .systemGreen,
            captions: [originLabel, usersLabel],
            spacing: 12,
            trailing: VPhoneStackView.horizontal(spacing: 12, [checkLabel, menuButton]),
            baseline: summaryLabel,
        )
        titleLabel.text = "VPhone.bundle \(version)"
        badgeLabel.toolTip = String(localized: "Used for new machines.")
    }

    func update(
        origin: String,
        isDefault: Bool,
        users: [String],
        status: VPhoneLaunchpadStatus,
        summary: String,
        help: String,
    ) {
        badgeLabel.isHidden = !isDefault
        originLabel.text = origin
        // Names a few machines; past that, a count with the names in the help.
        let names = users.formatted(.list(type: .and))
        usersLabel.text = if users.isEmpty {
            String(localized: "Not used by any machine")
        } else if users.count <= 3 {
            String(localized: "Used by \(names)")
        } else {
            String(localized: "Used by \(users.count) machines")
        }
        usersLabel.toolTip = users.count > 3 ? names : nil
        statusView.status = status
        checkLabel.label.text = summary
        checkLabel.toolTip = help
    }
}

private final class VPhoneLaunchpadReleaseRowView: VPhoneLaunchpadBundleRowView {
    private let detailLabel = VPhoneLabel.wrapping("", .caption)
    private let installButton = VPhoneButton(String(localized: "Download and Install"))
    private let onInstall: @MainActor (VPhoneLaunchpadRelease) -> Void

    init(onInstall: @escaping @MainActor (VPhoneLaunchpadRelease) -> Void) {
        self.onInstall = onInstall
        super.init(
            badge: String(localized: "Pre-release"),
            color: .warningText,
            captions: [detailLabel],
            spacing: 8,
            trailing: installButton,
            baseline: installButton,
        )
    }

    func update(_ release: VPhoneLaunchpadRelease, isProminent: Bool, canInstall: Bool) {
        titleLabel.text = "VPhone.bundle \(release.version)"
        badgeLabel.isHidden = !release.isPrerelease
        let date = release.publishedAt.formatted(date: .abbreviated, time: .omitted)
        let size = VPhoneLaunchpadCoreBundleController.size(release.size)
        let digest = VPhoneLaunchpadCoreBundleController.shortDigest(release.sha256)
        detailLabel.text = String(localized: "\(date), \(size), SHA-256 \(digest)")
        installButton.onPress = { [onInstall] in onInstall(release) }
        installButton.isEnabled = canInstall
        installButton.bezelColor = isProminent ? .controlAccentColor : nil
        toolTip = canInstall
            ? nil
            : String(localized: "Installing needs the privileged helper and Developer Tools access.")
    }
}
