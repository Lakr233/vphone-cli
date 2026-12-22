import AppKit

// MARK: - Pop-up

/// A pop-up button over a list of values.
public final class VPhonePopUp<Value: Hashable>: NSPopUpButton {
    public var onChange: @MainActor (Value) -> Void
    private var values: [Value] = []
    private var titles: [String] = []

    public init(
        _ options: [(value: Value, title: String)] = [],
        selected: Value? = nil,
        onChange: @escaping @MainActor (Value) -> Void = { _ in },
    ) {
        self.onChange = onChange
        super.init(frame: .zero, pullsDown: false)
        target = self
        action = #selector(change)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        // A long title is cut before it widens the window.
        setContentCompressionResistancePriority(.init(490), for: .horizontal)
        setOptions(options)
        self.selected = selected
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Replaces the list and keeps the selection where its value remains.
    public func setOptions(_ options: [(value: Value, title: String)]) {
        let newValues = options.map(\.value)
        let newTitles = options.map(\.title)
        guard newValues != values || newTitles != titles else { return }
        let current = selected
        values = newValues
        titles = newTitles
        removeAllItems()
        // Added as items, not titles: `addItems(withTitles:)` drops repeats.
        for title in newTitles {
            menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        }
        selected = current
    }

    /// Setting it does not call `onChange`; a value not in the list, or nil,
    /// leaves nothing selected.
    public var selected: Value? {
        get { values.indices.contains(indexOfSelectedItem) ? values[indexOfSelectedItem] : nil }
        set {
            let index = newValue.flatMap { values.firstIndex(of: $0) } ?? -1
            if indexOfSelectedItem != index {
                selectItem(at: index)
            }
        }
    }

    @objc private func change() {
        if let selected {
            onChange(selected)
        }
    }
}

// MARK: - Segments

/// A segmented control that has one value on at a time.
public final class VPhoneSegments<Value: Hashable>: NSSegmentedControl {
    public var onChange: @MainActor (Value) -> Void
    private let values: [Value]

    public init(
        _ options: [(value: Value, title: String)],
        selected: Value? = nil,
        help: String? = nil,
        onChange: @escaping @MainActor (Value) -> Void = { _ in },
    ) {
        values = options.map(\.value)
        self.onChange = onChange
        super.init(frame: .zero)
        trackingMode = .selectOne
        segmentDistribution = .fillEqually
        segmentCount = options.count
        for (index, option) in options.enumerated() {
            setLabel(option.title, forSegment: index)
        }
        toolTip = help
        target = self
        action = #selector(change)
        self.selected = selected
        fixedWidth()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Setting it does not call `onChange`.
    public var selected: Value? {
        get { values.indices.contains(selectedSegment) ? values[selectedSegment] : nil }
        set {
            let index = newValue.flatMap { values.firstIndex(of: $0) } ?? -1
            if selectedSegment != index {
                selectedSegment = index
            }
        }
    }

    @objc private func change() {
        if let selected {
            onChange(selected)
        }
    }
}

// MARK: - Slider

/// A slider that reports every move, and once more when it is let go.
public final class VPhoneSlider: NSSlider {
    public var onChange: @MainActor (Double) -> Void
    public var onCommit: @MainActor (Double) -> Void
    private let step: Double?
    /// The value is the user's while the knob is held; a model update then
    /// would pull it out from under the pointer.
    private var isTracking = false

    public init(
        _ range: ClosedRange<Double>,
        step: Double? = nil,
        onChange: @escaping @MainActor (Double) -> Void = { _ in },
        onCommit: @escaping @MainActor (Double) -> Void = { _ in },
    ) {
        self.step = step
        self.onChange = onChange
        self.onCommit = onCommit
        super.init(frame: .zero)
        minValue = range.lowerBound
        maxValue = range.upperBound
        isContinuous = true
        target = self
        action = #selector(change)
        flexibleWidth()
        minWidth(80)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Setting it does not call back, and is ignored while the knob is held.
    public var value: Double {
        get { doubleValue }
        set {
            if !isTracking, doubleValue != newValue {
                doubleValue = newValue
            }
        }
    }

    @objc private func change() {
        if let step {
            doubleValue = minValue + ((doubleValue - minValue) / step).rounded() * step
        }
        onChange(doubleValue)
        // The arrow keys and accessibility change it without a drag.
        if !isTracking {
            onCommit(doubleValue)
        }
    }

    override public func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isTracking = true
        super.mouseDown(with: event)
        isTracking = false
        onCommit(doubleValue)
    }
}

// MARK: - Stepper

/// A value with arrows to raise and lower it.
public final class VPhoneStepper: NSStepper {
    public var onChange: @MainActor (Int) -> Void

    public init(
        _ range: ClosedRange<Int>,
        step: Int = 1,
        value: Int,
        onChange: @escaping @MainActor (Int) -> Void = { _ in },
    ) {
        self.onChange = onChange
        super.init(frame: .zero)
        minValue = Double(range.lowerBound)
        maxValue = Double(range.upperBound)
        increment = Double(step)
        valueWraps = false
        integerValue = value
        target = self
        action = #selector(change)
        fixedWidth()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Setting it does not call `onChange`.
    public var value: Int {
        get { integerValue }
        set {
            if integerValue != newValue {
                integerValue = newValue
            }
        }
    }

    @objc private func change() {
        onChange(integerValue)
    }
}
