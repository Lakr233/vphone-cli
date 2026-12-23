import AppKit
import Observation
import VPhoneInterfaceKit

// MARK: - Run

/// One `cfw install`, `cfw update-environment` or `cfw update-kernel` the
/// helper runs on a stopped machine. Its output goes to a log of its own,
/// which the progress sheet follows, as well as to the machine's console
/// log; the model keeps only how many of its lines warn.
@MainActor
@Observable
final class VPhoneLaunchpadMaintenanceRun {
    enum Kind: Sendable {
        case installCustomFirmware
        case updateGuestEnvironment
        case updateKernel

        var title: String {
            switch self {
            case .installCustomFirmware: String(localized: "Install Custom Firmware")
            case .updateGuestEnvironment: String(localized: "Update Guest Environment")
            case .updateKernel: String(localized: "Update Kernel")
            }
        }

        /// The machine's state while it runs.
        var activity: String {
            switch self {
            case .installCustomFirmware: String(localized: "Installing custom firmware…")
            case .updateGuestEnvironment: String(localized: "Updating guest environment…")
            case .updateKernel: String(localized: "Updating kernel…")
            }
        }

        var failure: String {
            switch self {
            case .installCustomFirmware: String(localized: "Unable to install custom firmware. Check the log for details.")
            case .updateGuestEnvironment: String(localized: "Unable to update the guest environment.")
            case .updateKernel: String(localized: "Unable to update the kernel.")
            }
        }

        func sheetTitle(_ machine: String) -> String {
            switch self {
            case .installCustomFirmware: String(localized: "Install Custom Firmware on \(machine)")
            case .updateGuestEnvironment: String(localized: "Update Guest Environment of \(machine)")
            case .updateKernel: String(localized: "Update Kernel of \(machine)")
            }
        }

        func success(after duration: String) -> String {
            switch self {
            case .installCustomFirmware: String(localized: "Custom firmware installed in \(duration).")
            case .updateGuestEnvironment: String(localized: "Guest environment updated in \(duration).")
            case .updateKernel: String(localized: "Kernel updated in \(duration).")
            }
        }

        /// - Parameter warnings: `2 warnings`, which are in the log.
        func success(with warnings: String) -> String {
            switch self {
            case .installCustomFirmware: String(localized: "Custom firmware installed with \(warnings).")
            case .updateGuestEnvironment: String(localized: "Guest environment updated with \(warnings).")
            case .updateKernel: String(localized: "Kernel updated with \(warnings).")
            }
        }

        var command: String {
            switch self {
            case .installCustomFirmware: "cfw install"
            case .updateGuestEnvironment: "cfw update-environment"
            case .updateKernel: "cfw update-kernel"
            }
        }
    }

    let kind: Kind
    let machine: VPhoneLaunchpadMachinePath
    let startedAt = Date()
    private(set) var finishedAt: Date?
    private(set) var succeeded = false
    private(set) var warnings = VPhoneLaunchpadMaintenanceWarnings()
    /// Set by the caller once the run has failed, in the words the alert
    /// would use.
    var failure: VPhoneLaunchpadError?
    let log: VPhoneLaunchpadLogWriter

    init(kind: Kind, machine: VPhoneLaunchpadMachinePath) {
        self.kind = kind
        self.machine = machine
        log = VPhoneLaunchpadLogWriter(url: VPhoneLaunchpadMachineLibrary.consoleLog(machine, suffix: "-maintenance"))
    }

    var isRunning: Bool {
        finishedAt == nil
    }

    /// How it ended, once it has succeeded.
    var outcome: String {
        guard warnings.count > 0 else {
            return kind.success(after: VPhoneLaunchpadCreationController.duration((finishedAt ?? Date()).timeIntervalSince(startedAt)))
        }
        return kind.success(with: AttributedString(localized: "^[\(warnings.count) warning](inflect: true)").plainText)
    }

    func read(_ line: String) {
        warnings.read(line)
    }

    func finish(succeeded: Bool) {
        self.succeeded = succeeded
        finishedAt = Date()
    }
}

// MARK: - Sheet

/// A maintenance run's output as it arrives. It follows the machine's latest
/// run, so it stays useful when another one starts.
final class VPhoneLaunchpadMaintenanceController: VPhoneSheetController {
    private let model: VPhoneLaunchpadModel
    private let machine: VPhoneLaunchpadMachinePath

    init(model: VPhoneLaunchpadModel, machine: VPhoneLaunchpadMachinePath) {
        self.model = model
        self.machine = machine
        super.init(title: machine.name, width: VPhoneLaunchpadSheetSize.wide)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let log = VPhoneLaunchpadMachineLibrary.consoleLog(machine, suffix: "-maintenance")
        let content = NSView()
        content.embed(
            VPhoneLaunchpadLogTerminalView(url: log).minHeight(420),
            insets: NSEdgeInsets(horizontal: 16, vertical: 12),
        )
        install(
            content: content,
            accessory: [VPhoneButton(String(localized: "Open Log File")) { NSWorkspace.shared.open(log) }],
            actions: [VPhoneButton(String(localized: "Close")) { [weak self] in self?.dismissSheet() }.asCancel()],
        )
        observe { controller in
            let machine = controller.machine
            let run = controller.model.machines.maintenance[machine]
            controller.title = run?.kind.sheetTitle(machine.name) ?? machine.name
        }
    }
}

// MARK: - Elapsed

/// How long an operation has taken, counting while it is on screen.
final class VPhoneLaunchpadElapsedView: NSView {
    private let label = VPhoneLabel("", .digits(color: .secondaryLabelColor)).fixedWidth()
    private var clock: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        embed(label)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var start: Date? {
        didSet {
            if start != oldValue {
                update()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        update()
    }

    private func update() {
        clock?.cancel()
        clock = nil
        guard let start else { return }
        label.text = Self.timer(since: start)
        if window != nil {
            clock = Self.count(from: start, in: label)
        }
    }

    /// Fills `label` at every whole second since `start`.
    private static func count(from start: Date, in label: VPhoneLabel) -> Task<Void, Never> {
        Task { [weak label] in
            while !Task.isCancelled {
                let elapsed = max(0, Date().timeIntervalSince(start))
                try? await Task.sleep(for: .seconds(1 - elapsed.truncatingRemainder(dividingBy: 1)))
                guard !Task.isCancelled, let label else { return }
                label.text = timer(since: start)
            }
        }
    }

    /// `0:07`, and `1:02:03` past an hour.
    private static func timer(since start: Date) -> String {
        let seconds = Int(max(0, Date().timeIntervalSince(start)))
        return Duration.seconds(seconds).formatted(.time(pattern: seconds < 3600 ? .minuteSecond : .hourMinuteSecond))
    }
}
