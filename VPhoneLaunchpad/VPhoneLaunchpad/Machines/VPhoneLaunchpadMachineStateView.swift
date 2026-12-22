import AppKit
import VPhoneInterfaceKit

// MARK: - State

/// A machine's run state as the table and the inspector show it, or the bar
/// of an export, an import or a creation's IPSW download.
final class VPhoneLaunchpadMachineStateView: NSView {
    private let icon = VPhoneLaunchpadStatusView()
    private let label = VPhoneLabel()
    private let bar = NSProgressIndicator.bar(.small)
    private let percent = VPhoneLabel("", .digits(color: .secondaryLabelColor))
    private let namesActivity: Bool

    /// - Parameter namesActivity: the activity beside the bar, as the
    ///   inspector has room for (Exporting… 6%); the table's column keeps only
    ///   the bar, with the text as help.
    init(namesActivity: Bool = false) {
        self.namesActivity = namesActivity
        super.init(frame: .zero)
        percent.fixedWidth()
        let width = bar.widthAnchor.constraint(equalToConstant: 120)
        // A table's column stretches or squeezes the bar instead.
        width.priority = .defaultLow
        width.isActive = true
        bar.minWidth(24)
        embed(VPhoneStackView.horizontal(spacing: 6, [icon, label, bar, percent]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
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
        let (status, text): (VPhoneLaunchpadStatus, String) = switch state {
        case .running: (.passed, String(localized: "Running"))
        case .stopped where isDamaged: (.failed, String(localized: "Damaged"))
        case .stopped: (.pending, String(localized: "Stopped"))
        case let .busy(activity): (.running, activity)
        }
        icon.status = status
        icon.isHidden = progress != nil
        label.text = text
        label.isHidden = progress != nil && !namesActivity
        bar.isHidden = progress == nil
        percent.isHidden = progress == nil
        if let progress {
            bar.doubleValue = progress
            percent.text = progress.formatted(.percent.precision(.fractionLength(0)))
            toolTip = text
        } else {
            toolTip = isDamaged && state == .stopped
                ? String(localized: "Its Core Bundle is not installed or does not work with this version of Launchpad. Choose Change Core Bundle… to run it with another version.")
                : nil
        }
    }

    /// An import's state: its progress once `vm import` reports it.
    func show(_ item: VPhoneLaunchpadMachineLibrary.Import) {
        show(item.state, progress: item.progress)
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
            return String(localized: "VPhone.bundle \(version) is not installed. Choose Change Core Bundle… to run this machine with another version.")
        }
        if let binding = model.machines.bindings[machine], binding.hasMixedVersions, let guest = binding.guestEnvironment {
            return String(localized: "The guest environment is from \(guest).") + " " + VPhoneLaunchpadMachineInspectorView.mixedHelp
        }
        return nil
    }
}
