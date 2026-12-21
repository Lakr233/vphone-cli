import Foundation
import Observation

struct VPhoneMotionConfiguration: Equatable, Sendable {
    var enabled = false
    var x = 0.0
    var y = 0.0
    var z = 0.0
}

struct VPhoneMotionReply: Sendable {
    var configuration: VPhoneMotionConfiguration
    var providerRunning: Bool
}

// Pressure is the only value sent to the guest. The second field edits the
// same measurement using ISA pressure altitude, not a GPS elevation.
enum VPhoneBarometer {
    static let range = 300.0 ... 1100.0
    static let standard = 1013.25
    // Match the editor's six decimal places at both pressure limits.
    static let heights = roundedHeight(range.upperBound) ... roundedHeight(range.lowerBound)

    private static func roundedHeight(_ pressure: Double) -> Double {
        (altitude(pressure) * 1e6).rounded() / 1e6
    }

    static func altitude(_ pressure: Double) -> Double {
        let metres = 44330.77 * (1 - pow(pressure / standard, 0.190263))
        // Several heights can map to the same six-decimal pressure. Prefer
        // the shortest decimal that reproduces the stored pressure exactly.
        let stored = (pressure * 1e6).rounded()
        for scale in [1.0, 10, 100, 1000, 10000, 100000] {
            let candidate = (metres * scale).rounded() / scale
            if (rawPressure(candidate) * 1e6).rounded() == stored { return candidate }
        }
        return metres
    }

    static func pressure(_ altitude: Double) -> Double {
        min(range.upperBound, max(range.lowerBound, rawPressure(altitude)))
    }

    private static func rawPressure(_ altitude: Double) -> Double {
        standard * pow(1 - altitude / 44330.77, 1 / 0.190263)
    }
}

// MARK: - Live Motion Controls

@MainActor
@Observable
final class VPhoneMotionModel {
    var enabled = false {
        didSet {
            guard !applyingGuest, enabled != oldValue else { return }
            // Disabling must work even while an axis contains a partial edit.
            var value = parsedConfiguration ?? configuration
            value.enabled = enabled
            enqueue(value)
        }
    }

    var xText = "0" {
        didSet {
            if xText != oldValue { axesChanged() }
        }
    }

    var yText = "0" {
        didSet {
            if yText != oldValue { axesChanged(editingHeight: true) }
        }
    }

    var zText = "0" {
        didSet { axesChanged() }
    }

    private(set) var isConnected = false
    private(set) var isReading = false
    private(set) var isSending = false
    private(set) var hasLoaded = false
    private(set) var providerRunning = false
    private(set) var error: String?
    private(set) var hasLocalChanges = false
    private(set) var configuration = VPhoneMotionConfiguration()

    @ObservationIgnored private let read: @MainActor () async throws -> VPhoneMotionReply
    @ObservationIgnored private let write: @MainActor (VPhoneMotionConfiguration) async throws -> VPhoneMotionReply
    @ObservationIgnored private let barometric: Bool
    @ObservationIgnored private let locale: Locale
    @ObservationIgnored private let ranges: [ClosedRange<Double>]
    @ObservationIgnored private let rejectionMessage: String
    @ObservationIgnored private var applyingGuest = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pending: VPhoneMotionConfiguration?
    @ObservationIgnored private var writer: Task<Void, Never>?
    @ObservationIgnored private var lastWriteAt: ContinuousClock.Instant?
    private static let minimumWriteInterval: Duration = .milliseconds(33)

    init(
        locale: Locale = .current,
        ranges: [ClosedRange<Double>] = [-1000 ... 1000, -1000 ... 1000, -1000 ... 1000],
        barometric: Bool = false,
        rejectionMessage: String = "Guest did not apply the gyroscope configuration",
        read: @escaping @MainActor () async throws -> VPhoneMotionReply,
        write: @escaping @MainActor (VPhoneMotionConfiguration) async throws -> VPhoneMotionReply,
    ) {
        self.locale = locale
        self.barometric = barometric
        precondition(ranges.count == 3)
        self.ranges = ranges
        self.rejectionMessage = rejectionMessage
        self.read = read
        self.write = write
        if barometric { applyFields(VPhoneMotionConfiguration(x: VPhoneBarometer.standard)) }
    }

    var canEdit: Bool {
        isConnected && hasLoaded && !isReading
    }

    var hasInvalidAxes: Bool {
        parsedConfiguration == nil
    }

    var canRetry: Bool {
        canEdit && !isSending && hasLocalChanges && error != nil
    }

    /// Computed key-path bindings let the steppers repair a partially typed axis.
    var xValue: Double {
        get { number(xText, range: ranges[0]) ?? configuration.x }
        set {
            let next = formatted(newValue)
            if xText != next { xText = next }
        }
    }

    var yValue: Double {
        get { number(yText, range: ranges[1]) ?? (barometric ? VPhoneBarometer.altitude(configuration.x) : configuration.y) }
        set {
            let next = formatted(newValue)
            if yText != next { yText = next }
        }
    }

    var zValue: Double {
        get { number(zText, range: ranges[2]) ?? configuration.z }
        set {
            let next = formatted(newValue)
            if zText != next { zText = next }
        }
    }

    private func number(_ text: String, range: ClosedRange<Double>) -> Double? {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
        guard let value = Double(normalized), value.isFinite, range.contains(value) else { return nil }
        return value
    }

    private func formatted(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0 ... 6)).locale(locale))
    }

    private var parsedConfiguration: VPhoneMotionConfiguration? {
        guard let x = number(xText, range: ranges[0]), let y = number(yText, range: ranges[1]),
              let z = number(zText, range: ranges[2]) else { return nil }
        return VPhoneMotionConfiguration(enabled: enabled, x: x, y: barometric ? 0 : y, z: z)
    }

    private func axesChanged(editingHeight: Bool = false) {
        if barometric, !applyingGuest {
            applyingGuest = true
            if editingHeight, let metres = number(yText, range: ranges[1]) {
                xText = formatted(VPhoneBarometer.pressure(metres))
            } else if !editingHeight, let pressure = number(xText, range: ranges[0]) {
                yText = formatted(VPhoneBarometer.altitude(pressure))
            }
            applyingGuest = false
        }
        guard !applyingGuest, let value = parsedConfiguration, value != configuration else { return }
        enqueue(value)
    }

    private func applyFields(_ value: VPhoneMotionConfiguration) {
        applyingGuest = true
        defer { applyingGuest = false }
        enabled = value.enabled
        xText = formatted(value.x)
        yText = formatted(barometric ? VPhoneBarometer.altitude(value.x) : value.y)
        zText = formatted(value.z)
        configuration = value
    }

    func reset() {
        guard canEdit else { return }
        let zero = VPhoneMotionConfiguration(enabled: enabled, x: barometric ? VPhoneBarometer.standard : 0)
        applyFields(zero)
        enqueue(zero)
    }

    func retry() {
        startWriter()
    }

    /// A read belongs to the view's connection task; an accepted edit's write
    /// survives closing the panel. Never apply a read/ack from an old connection.
    func connectionChanged(_ connected: Bool) async {
        generation &+= 1
        let current = generation
        isConnected = connected
        hasLoaded = false
        if hasLocalChanges {
            pending = configuration
        }
        guard connected else {
            isReading = false
            providerRunning = false
            return
        }
        isReading = true
        defer {
            if generation == current {
                isReading = false
            }
        }
        do {
            let reply = try await read()
            guard generation == current, isConnected, !Task.isCancelled else { return }
            providerRunning = reply.providerRunning
            if !hasLocalChanges {
                applyFields(reply.configuration)
            }
            hasLoaded = true
            error = nil
            startWriter()
        } catch {
            guard generation == current, !Task.isCancelled else { return }
            self.error = String(describing: error)
        }
    }

    private func enqueue(_ value: VPhoneMotionConfiguration) {
        guard canEdit else { return }
        configuration = value
        pending = value
        hasLocalChanges = true
        error = nil
        startWriter()
    }

    private func startWriter() {
        guard writer == nil, isConnected, hasLoaded, pending != nil else { return }
        writer = Task { await drain() }
    }

    private func drain() async {
        isSending = true
        defer {
            isSending = false
            writer = nil
        }
        while isConnected, hasLoaded, pending != nil {
            if let last = lastWriteAt {
                let elapsed = last.duration(to: .now)
                if elapsed < Self.minimumWriteInterval {
                    try? await Task.sleep(for: Self.minimumWriteInterval - elapsed)
                }
            }
            guard isConnected, hasLoaded, let value = pending else { break }
            pending = nil
            let current = generation
            lastWriteAt = .now
            do {
                let reply = try await write(value)
                guard generation == current, isConnected else { continue }
                providerRunning = reply.providerRunning
                // The guest returns the persisted configuration, not merely
                // transport success. Keep newer edits in the fields untouched.
                guard reply.configuration == value else {
                    error = rejectionMessage
                    pending = configuration
                    break
                }
                hasLocalChanges = pending != nil
                error = nil
            } catch {
                guard generation == current, isConnected else { continue }
                if pending != nil {
                    continue
                } // A newer edit supersedes this failed write.
                self.error = String(describing: error)
                pending = configuration
                break
            }
        }
    }
}
