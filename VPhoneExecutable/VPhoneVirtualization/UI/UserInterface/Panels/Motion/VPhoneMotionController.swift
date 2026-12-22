import AppKit
import VPhoneInterfaceKit

// MARK: - Sensor

enum VPhoneMotionSensor: String {
    case gyroscope, attitude, accelerometer, magnetometer, altimeter

    var identifier: String { rawValue }
    var axes: [String] {
        switch self {
        case .altimeter: ["Pressure", "Pressure Altitude"]
        case .attitude: ["Roll", "Pitch", "Yaw"]
        default: ["X", "Y", "Z"]
        }
    }

    var ranges: [ClosedRange<Double>] {
        if self == .altimeter { return [VPhoneBarometer.range, VPhoneBarometer.heights, 0 ... 0] }
        if self == .attitude { return [-180 ... 180, -90 ... 90, -180 ... 180] }
        let limit = self == .accelerometer ? 16.0 : 1000.0
        return Array(repeating: -limit ... limit, count: 3)
    }

    var units: String {
        switch self {
        case .gyroscope: "rad/s"
        case .attitude: "°"
        case .accelerometer: "g"
        case .magnetometer: "µT"
        case .altimeter: "hPa"
        }
    }

    var step: Double { self == .gyroscope || self == .accelerometer ? 0.1 : 1 }

    var rangeHint: String {
        switch self {
        case .altimeter: "Enter a pressure from 300 to 1100 hPa or its equivalent altitude."
        case .attitude: "Roll and yaw: -180 to 180°. Pitch: -90 to 90°."
        case .accelerometer: "Enter a number from -16 to 16 for each axis."
        default: "Enter a number from -1000 to 1000 for each axis."
        }
    }

    var section: String {
        switch self {
        case .gyroscope: "Angular Velocity"
        case .attitude: "Device Attitude"
        case .accelerometer: "Linear Acceleration"
        case .magnetometer: "Magnetic Field"
        case .altimeter: "Barometer & Altimeter"
        }
    }

    /// What else to know about the simulation, under its switch.
    fileprivate var note: String? {
        switch self {
        case .attitude:
            VPhoneLocalization.string("Angles describe a stationary pose. Zero is face up. Enable simulation before launching the guest app.")
        case .accelerometer:
            VPhoneLocalization.string("Acceleration adds to gravity in phone axes. Enable Device Attitude to simulate tilt.")
        case .magnetometer:
            VPhoneLocalization.string("Device Attitude rotates this reference field into phone axes.")
        case .gyroscope, .altimeter: nil
        }
    }
}

// MARK: - Page

/// The editor of one motion sensor's simulated values.
final class VPhoneMotionController: VPhoneGuestToolController {
    private let model: VPhoneMotionModel
    private let sensor: VPhoneMotionSensor
    private let connected: @MainActor () -> Bool
    private let attitudeDials: VPhoneAttitudeDialsWindowController?

    /// - Parameter attitudeDials: the dials around the guest's display, which
    ///   then own the model's connection, as they outlive this window.
    init(
        model: VPhoneMotionModel,
        sensor: VPhoneMotionSensor,
        connected: @escaping @MainActor () -> Bool,
        attitudeDials: VPhoneAttitudeDialsWindowController? = nil,
    ) {
        self.model = model
        self.sensor = sensor
        self.connected = connected
        self.attitudeDials = attitudeDials
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let form = VPhoneFormView([makeSimulationSection(), makeAxesSection()])
        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(form)
        form.setContentHuggingPriority(.init(1), for: .vertical)
        if let attitudeDials {
            stack.addFullWidth(VPhoneAttitudeDialsToggleView(controller: attitudeDials))
        }
        stack.addFullWidth(VPhoneDivider())
        stack.addFullWidth(VPhoneMotionSyncStatusView(model: model, sensor: sensor))
        // This window reports in its own way: it has a Retry button there.
        install(stack, showsStatusBar: false)

        observe { controller in
            let canEdit = controller.model.canEdit
            controller.enabledCheckbox.isOn = controller.model.enabled
            controller.enabledCheckbox.isEnabled = canEdit
            controller.resetButton.isEnabled = canEdit
            for row in controller.axisViews {
                row.isEnabled = canEdit
            }
            controller.hintRow.isHidden = !controller.model.hasInvalidAxes
        }
        if attitudeDials == nil {
            task(id: connected) { [model, connected] in
                await model.connectionChanged(connected())
            }
        }
    }

    // MARK: - Simulation

    private lazy var enabledCheckbox = VPhoneCheckbox(
        VPhoneLocalization.string("Enable Simulation"),
    ) { [model] in model.enabled = $0 }

    private func makeSimulationSection() -> VPhoneFormSection {
        enabledCheckbox.setAccessibilityIdentifier(sensor.identifier + "-enabled")
        let effect = VPhoneLocalization.text(sensor == .altimeter
            ? "Enable simulation before opening the app. Relative altitude starts at zero when the app starts updates."
            : "Changes sync to the guest immediately. Disabling keeps your axis values.")
        var rows: [VPhoneFormRow] = [
            VPhoneFormRow(content: VPhoneStackView.horizontal([enabledCheckbox, VPhoneSpacer()])),
            .text(effect, .caption),
        ]
        if let note = sensor.note {
            rows.append(.text(note, .caption))
        }
        return VPhoneFormSection(rows)
    }

    // MARK: - Axes

    private lazy var axisViews = sensor.axes.indices.map {
        VPhoneMotionAxisView(model: model, sensor: sensor, index: $0)
    }

    private lazy var hintRow = VPhoneFormRow.text(
        VPhoneLocalization.text(sensor.rangeHint),
        .caption.colored(.systemOrange),
    )
    private lazy var resetButton = VPhoneButton(
        VPhoneLocalization.string("Reset"),
        symbol: "arrow.counterclockwise",
        help: VPhoneLocalization.text(sensor == .altimeter ? "Reset to 1013.25 hPa" : "Set all three axes to zero"),
    ) { [model] in model.reset() }

    private func makeAxesSection() -> VPhoneFormSection {
        resetButton.setAccessibilityIdentifier(sensor.identifier + "-reset")
        let section = VPhoneFormSection(
            VPhoneLocalization.text(sensor.section),
            axisViews.map { VPhoneFormRow(content: $0) } + [
                hintRow,
                VPhoneFormRow(content: VPhoneStackView.horizontal([resetButton, VPhoneSpacer()])),
            ],
        )
        if sensor == .altimeter, let first = axisViews.first {
            // Two words of different lengths; the fields under each other.
            for view in axisViews.dropFirst() {
                view.titleLabel.widthAnchor.constraint(equalTo: first.titleLabel.widthAnchor).isActive = true
            }
        }
        return section
    }
}

// MARK: - Attitude Dials

/// The switch for the dials around the guest's display. It works without a
/// connection, unlike the form above it.
private final class VPhoneAttitudeDialsToggleView: NSView {
    private let controller: VPhoneAttitudeDialsWindowController
    private lazy var checkbox = VPhoneCheckbox(
        VPhoneLocalization.string("Show Attitude Dials"),
    ) { [controller] in controller.isShown = $0 }

    init(controller: VPhoneAttitudeDialsWindowController) {
        self.controller = controller
        super.init(frame: .zero)
        checkbox.setAccessibilityIdentifier("attitude-show-dials")
        let stack = VPhoneStackView.vertical(spacing: 8, insets: NSEdgeInsets(all: 12), [checkbox])
        stack.addFullWidth(VPhoneLabel.wrapping(
            VPhoneLocalization.string("Drag or scroll a dial to adjust its angle. Hover to show its rotation axis."),
            .caption,
        ))
        embed(stack)
        observe { $0.checkbox.isOn = $0.controller.isShown }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}

// MARK: - Axis

/// One axis: its name, the number as text, the unit, and a stepper.
private final class VPhoneMotionAxisView: NSView {
    private static let texts: [ReferenceWritableKeyPath<VPhoneMotionModel, String>] = [\.xText, \.yText, \.zText]
    private static let values: [ReferenceWritableKeyPath<VPhoneMotionModel, Double>] = [\.xValue, \.yValue, \.zValue]

    let titleLabel: VPhoneLabel
    private let field: VPhoneTextField
    private let stepper: VPhoneMotionStepper

    init(model: VPhoneMotionModel, sensor: VPhoneMotionSensor, index: Int) {
        let title = VPhoneLocalization.text(sensor.axes[index])
        let text = Self.texts[index]
        let value = Self.values[index]
        let mono = VPhoneTextStyle.mono(NSFont.systemFontSize)
        titleLabel = VPhoneLabel(title, mono)
        field = VPhoneTextField(font: mono.font) { [model] in model[keyPath: text] = $0 }
        stepper = VPhoneMotionStepper(sensor.ranges[index], step: sensor.step) { [model] in
            model[keyPath: value] = $0
        }
        super.init(frame: .zero)

        // Whole, but willing to be as wide as another axis's longer name.
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.setAccessibilityLabel(title)
        field.setAccessibilityIdentifier(sensor.identifier + "-axis-" + sensor.axes[index].lowercased())
        stepper.setAccessibilityLabel(title)
        let unitLabel = VPhoneLabel(sensor == .altimeter && index == 1 ? "m" : sensor.units, .secondary)
        unitLabel.alignment = .right
        unitLabel.fixedWidth()
        if sensor == .altimeter {
            unitLabel.minWidth(26)
        }
        embed(VPhoneStackView.horizontal([titleLabel, field, unitLabel, stepper]))
        observe { view in
            view.field.text = model[keyPath: text]
            view.stepper.value = model[keyPath: value]
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var isEnabled = true {
        didSet {
            field.isEnabled = isEnabled
            stepper.isEnabled = isEnabled
        }
    }
}

/// A stepper over a number with a fraction.
private final class VPhoneMotionStepper: NSStepper {
    private let onChange: @MainActor (Double) -> Void

    init(_ range: ClosedRange<Double>, step: Double, onChange: @escaping @MainActor (Double) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
        minValue = range.lowerBound
        maxValue = range.upperBound
        increment = step
        valueWraps = false
        target = self
        action = #selector(change)
        fixedWidth()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Setting it does not call `onChange`.
    var value: Double {
        get { doubleValue }
        set {
            if doubleValue != newValue {
                doubleValue = newValue
            }
        }
    }

    @objc private func change() {
        onChange(doubleValue)
    }
}

// MARK: - Status

/// The bottom bar: whether the guest has what the fields say, and Retry when
/// it does not.
private final class VPhoneMotionSyncStatusView: NSView {
    private let model: VPhoneMotionModel
    private let sensor: VPhoneMotionSensor
    private let spinner = NSProgressIndicator.spinner(.small)
    private let symbol = VPhoneSymbolView("exclamationmark.triangle", size: 11, color: .systemOrange)
    private let label: VPhoneLabel
    private lazy var retryButton = VPhoneButton(VPhoneLocalization.string("Retry")) { [model] in
        if model.canRetry {
            model.retry()
        } else {
            Task { await model.connectionChanged(true) }
        }
    }

    init(model: VPhoneMotionModel, sensor: VPhoneMotionSensor) {
        self.model = model
        self.sensor = sensor
        let style = VPhoneTextStyle.mono(NSFont.preferredFont(forTextStyle: .caption1).pointSize)
        label = VPhoneLabel.wrapping("", style)
        super.init(frame: .zero)
        embed(VPhoneBackgroundView(.windowBackgroundColor))
        // As tall with a line of text as with the spinner, which comes and
        // goes with every edit.
        embed(VPhoneStackView.horizontal(
            insets: NSEdgeInsets(all: 8),
            [spinner, symbol, label, retryButton],
        ).minHeight(32))
        retryButton.font = style.font
        observe { $0.update() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private func update() {
        let isSyncing = model.isReading || model.isSending
        let error = model.isConnected && !isSyncing ? model.error : nil
        spinner.isHidden = !model.isConnected || !isSyncing
        symbol.isHidden = error == nil
        label.isSelectable = error != nil
        label.text = if !model.isConnected {
            VPhoneLocalization.string("Guest not connected")
        } else if isSyncing {
            VPhoneLocalization.string("Syncing…")
        } else if let error {
            VPhoneLocalization.text(error)
        } else if !model.hasLoaded {
            ""
        } else if model.providerRunning {
            VPhoneLocalization.string("Synced")
        } else if sensor != .gyroscope {
            VPhoneLocalization.string("Enable the device attitude patch and relaunch the guest app.")
        } else {
            VPhoneLocalization.string("Waiting for sensor service…")
        }
        let canRead = model.isConnected && !model.hasLoaded && !model.isReading
        retryButton.isHidden = !model.canRetry && !canRead
    }
}

#Preview {
    let sample = VPhoneMotionReply(
        configuration: VPhoneMotionConfiguration(enabled: true, x: 1.25, y: 0, z: -0.75),
        providerRunning: true,
    )
    let model = VPhoneMotionModel(read: { sample }, write: {
        VPhoneMotionReply(configuration: $0, providerRunning: true)
    })
    return VPhoneMotionController(model: model, sensor: .gyroscope, connected: { true })
}
