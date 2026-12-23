import AppKit
import VPhoneInterfaceKit

// MARK: - State

/// A machine's run state as the table shows it, or the bar of an export, an
/// import or a creation's IPSW download, with the text as help.
final class VPhoneLaunchpadMachineStateView: NSView {
    private let icon = VPhoneLaunchpadStatusView()
    private let label = VPhoneLabel()
    private let bar = NSProgressIndicator.bar(.small)
    private let percent = VPhoneLabel("", .digits(color: .secondaryLabelColor))

    init() {
        super.init(frame: .zero)
        percent.fixedWidth()
        bar.minWidth(24)
        embed(VPhoneStackView.horizontal(spacing: 6, [icon, label, bar, percent]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    static var damagedHelp: String {
        String(localized: "Its Core Bundle is not installed or does not work with this version of Launchpad. Choose Change Core Bundle… in its Maintenance menu to run it with another version.")
    }

    /// - Parameters:
    ///   - progress: shown as a bar in place of the state's icon.
    ///   - isDamaged: whether the machine's Core Bundle is not installed,
    ///     which a stopped machine shows as its state.
    func show(
        _ state: VPhoneLaunchpadMachineLibrary.RunState,
        progress: Double? = nil,
        isDamaged: Bool = false,
    ) {
        let (status, text) = state.display(isDamaged: isDamaged)
        icon.status = status
        icon.isHidden = progress != nil
        label.text = text
        label.isHidden = progress != nil
        bar.isHidden = progress == nil
        percent.isHidden = progress == nil
        if let progress {
            bar.doubleValue = progress
            percent.text = progress.formatted(.percent.precision(.fractionLength(0)))
            toolTip = text
        } else {
            toolTip = isDamaged && state == .stopped ? Self.damagedHelp : nil
        }
    }
}

extension VPhoneLaunchpadMachineLibrary.RunState {
    /// Its symbol and its name; an operation is its own name.
    func display(isDamaged: Bool) -> (status: VPhoneLaunchpadStatus, text: String) {
        switch self {
        case .running: (.passed, String(localized: "Running"))
        case .stopped where isDamaged: (.failed, String(localized: "Damaged"))
        case .stopped: (.pending, String(localized: "Stopped"))
        case let .busy(activity): (.running, activity)
        }
    }
}

extension VPhoneLaunchpadMachineLibrary.Import {
    var state: VPhoneLaunchpadMachineLibrary.RunState {
        .busy(isWaiting ? String(localized: "Waiting to import…") : String(localized: "Importing…"))
    }

    var progress: Double? {
        isWaiting ? nil : fraction ?? 0
    }
}

// MARK: - State row

/// A machine's state in the inspector and, in the same row while one runs,
/// the operation on it: its name, one spinner or bar, how long it has taken,
/// and the way to its steps or output.
final class VPhoneLaunchpadMachineStateRow {
    private(set) lazy var row = VPhoneFormRow(
        String(localized: "State"),
        VPhoneStackView.horizontal(spacing: 6, [stateIcon, stateLabel, elapsed, bar, percent, showButton]),
        icon: spinner,
    )

    private let spinner = VPhoneLaunchpadStatusView(.running)
    private let stateIcon = VPhoneLaunchpadStatusView()
    private let stateLabel = VPhoneLabel()
    private let elapsed = VPhoneLaunchpadElapsedView()
    private let bar = NSProgressIndicator.bar(.small).width(44)
    private let percent = VPhoneLabel("", .digits(color: .secondaryLabelColor)).fixedWidth()
    private let showButton = VPhoneButton(String(localized: "Show…")).small()

    /// - Parameters:
    ///   - progress: shown as a bar in place of the spinner.
    ///   - startedAt: when a running machine was started.
    ///   - operationStartedAt: what the elapsed time counts from.
    ///   - onShow: opens the operation's own sheet, if it has one.
    func show(
        _ state: VPhoneLaunchpadMachineLibrary.RunState,
        progress: Double? = nil,
        isDamaged: Bool = false,
        startedAt: Date? = nil,
        operationStartedAt: Date? = nil,
        onShow: (@MainActor () -> Void)? = nil,
    ) {
        let (status, text) = state.display(isDamaged: isDamaged)
        let isBusy = status == .running
        let title = isBusy ? text : String(localized: "State")
        row.title = title
        row.titleLabel.toolTip = isBusy ? text : nil
        spinner.isHidden = !isBusy || progress != nil
        stateIcon.isHidden = isBusy
        stateIcon.status = status
        stateLabel.isHidden = isBusy
        stateLabel.toolTip = isDamaged && state == .stopped ? VPhoneLaunchpadMachineStateView.damagedHelp : nil
        stateLabel.text = if state == .running, let startedAt {
            String(localized: "Running since \(startedAt.formatted(date: .omitted, time: .shortened))")
        } else {
            text
        }
        elapsed.isHidden = operationStartedAt == nil || progress != nil
        elapsed.start = operationStartedAt
        bar.isHidden = progress == nil
        percent.isHidden = progress == nil
        if let progress {
            bar.doubleValue = progress
            percent.text = progress.formatted(.percent.precision(.fractionLength(0)))
        }
        showButton.isHidden = onShow == nil
        showButton.onPress = onShow ?? {}
    }
}

// MARK: - Core Bundle

/// The version a machine runs with, as the table shows it, with a warning
/// when that version is gone or the guest environment came from another.
final class VPhoneLaunchpadMachineBundleView: NSView {
    private let label = VPhoneLabel("", truncation: .byTruncatingMiddle)
    private let icon = VPhoneSymbolView("exclamationmark.triangle.fill", size: 11, color: .systemYellow)

    init() {
        super.init(frame: .zero)
        embed(VPhoneStackView.horizontal(spacing: 4, [label, icon, VPhoneSpacer()]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func show(_ version: String?, warning: String?) {
        label.text = version ?? "—"
        icon.isHidden = warning == nil
        toolTip = warning ?? version
    }

    static func warning(
        for machine: VPhoneLaunchpadMachinePath,
        version: String?,
        in model: VPhoneLaunchpadModel,
    ) -> String? {
        if let version, !model.bundles.selectableVersions.contains(version) {
            return String(localized: "VPhone.bundle \(version) is not installed. Choose Change Core Bundle… in the Maintenance menu to run this machine with another version.")
        }
        if let binding = model.machines.bindings[machine], binding.hasMixedVersions, let guest = binding.guestEnvironment {
            return String(sentences: [
                String(localized: "The guest environment is from \(guest)."),
                VPhoneLaunchpadMachineInspectorView.mixedHelp,
            ])
        }
        return nil
    }
}
