import Foundation

// MARK: - Positions

/// Apple's three screen states, from suiatool's help text shipped in
/// SpringBoardFoundation: `closed` 0°, `book` ~100°, `open` 180°.
enum VPhoneFoldPosition: String, CaseIterable {
    case closed, book, open

    /// The state a hinge at `angle` is in, by the guest's own limits
    /// (`VPhoneHingeStateForAngle`): closed below 5°, open flat from 170°.
    init(angle: Double) {
        self = angle < 5 ? .closed : angle < 170 ? .book : .open
    }

    var angle: Double {
        switch self {
        case .closed: 0
        case .book: 100
        case .open: 180
        }
    }

    var title: String {
        switch self {
        case .closed: String(localized: "Closed", bundle: VPhoneLocalization.bundle)
        case .book: String(localized: "Book", bundle: VPhoneLocalization.bundle)
        case .open: String(localized: "fold.posture.open", defaultValue: "Open", bundle: VPhoneLocalization.bundle)
        }
    }
}

/// Sweep profile passed to `display.posture`.
enum VPhoneFoldProfile: String, CaseIterable {
    case continuous
    case fade

    var title: String {
        switch self {
        case .continuous: String(localized: "Continuous", bundle: VPhoneLocalization.bundle)
        case .fade: String(localized: "Fade", bundle: VPhoneLocalization.bundle)
        }
    }
}

/// The hinge states SpringBoard's pose override reports, by the number
/// `display.posture` echoes back.
enum VPhoneFoldHingeState: Int, CaseIterable {
    case ambiguous = 0
    case closed = 1
    case partiallyOpen = 2
    case openFlat = 3
    case open = 4

    init(reported value: Int) {
        self = Self(rawValue: value) ?? .ambiguous
    }

    var title: String {
        switch self {
        case .ambiguous: String(localized: "Unknown", bundle: VPhoneLocalization.bundle)
        case .closed: String(localized: "Closed", bundle: VPhoneLocalization.bundle)
        case .partiallyOpen: String(localized: "Partially Open", bundle: VPhoneLocalization.bundle)
        case .openFlat: String(localized: "Open Flat", bundle: VPhoneLocalization.bundle)
        case .open: String(localized: "fold.posture.open", defaultValue: "Open", bundle: VPhoneLocalization.bundle)
        }
    }
}

/// `display.posture`'s reply: the pose the guest accepted and the state of
/// the virtual hinge service beside it.
struct VPhoneFoldReply {
    let position: VPhoneFoldPosition
    /// The angle the guest published, which a sweep settles into.
    let angle: Double
    let hingeState: Int
    /// Whether backboardd's virtual hinge service is enumerated and running.
    let providerRunning: Bool
    /// Whether the sweep reached the service at all (it may be off; the pose
    /// override is the primary and does not fail the call).
    let applied: Bool
    /// The sweep the guest ran, nil when the pose was set instantly.
    let sweepMilliseconds: Double?

    var hinge: VPhoneFoldHingeState {
        VPhoneFoldHingeState(reported: hingeState)
    }
}

// MARK: - Model

/// The fold posture control: quick screen-state buttons, continuous hinge
/// angle slider, sweep profile/duration controls, and live feedback synced
/// from the guest's `foldAngle`.
@MainActor
@Observable
final class VPhoneFoldModel {
    private enum PendingTarget {
        case position(VPhoneFoldPosition)
        case angle(Double)
    }

    let control: VPhoneGuestControl
    private(set) var isSending = false
    private(set) var reply: VPhoneFoldReply?
    private(set) var status: VPhoneGuestToolStatus?

    /// The screen state the control drives. Synced with `control.foldPosition`.
    var position: VPhoneFoldPosition
    /// Continuous hinge angle in degrees (`0...180`).
    var angle: Double
    /// Whether the change sweeps through the angles or swaps at once.
    var animates = true
    /// Sweep length in seconds.
    var duration = 3.0
    /// Sweep easing profile (`continuous` or `fade`).
    var profile: VPhoneFoldProfile = .continuous

    @ObservationIgnored private var pendingTarget: PendingTarget?
    @ObservationIgnored private var isSyncingFromGuest = false

    var isConnected: Bool {
        control.isConnected
    }

    var canFold: Bool {
        control.isConnected
    }

    init(control: VPhoneGuestControl) {
        self.control = control
        let initialAngle = control.foldAngle ?? VPhoneFoldPosition.open.angle
        self.angle = initialAngle
        self.position = control.foldPosition ?? VPhoneFoldPosition(angle: initialAngle)
    }

    /// Mirrors external fold updates (CLI, DeviceHub, WDA) into the panel when
    /// no local request is in flight.
    func syncFromGuest() {
        guard !isSending, pendingTarget == nil, let guestAngle = control.foldAngle else { return }
        isSyncingFromGuest = true
        defer { isSyncingFromGuest = false }
        if abs(angle - guestAngle) >= 0.5 {
            angle = guestAngle
        }
        let guestPosition = control.foldPosition ?? VPhoneFoldPosition(angle: guestAngle)
        if position != guestPosition {
            position = guestPosition
        }
    }

    func set(_ target: VPhoneFoldPosition) async {
        guard !isSyncingFromGuest, control.isConnected else { return }
        angle = target.angle
        await enqueue(.position(target))
    }

    func setAngle(_ degrees: Double) async {
        guard !isSyncingFromGuest, control.isConnected else { return }
        let clamped = min(max(degrees.rounded(), 0), 180)
        angle = clamped
        isSyncingFromGuest = true
        position = VPhoneFoldPosition(angle: clamped)
        isSyncingFromGuest = false
        await enqueue(.angle(clamped))
    }

    private func enqueue(_ target: PendingTarget) async {
        pendingTarget = target
        guard !isSending else { return }
        await drainPending()
    }

    private func drainPending() async {
        while let next = pendingTarget {
            pendingTarget = nil
            guard control.isConnected else { break }
            isSending = true
            do {
                let sweepDuration: Double? = animates ? duration : 0
                let sweepProfile: VPhoneFoldProfile? = animates ? profile : nil
                let reply: VPhoneFoldReply
                switch next {
                case let .position(target):
                    reply = try await control.setFoldPosition(
                        target,
                        duration: sweepDuration,
                        profile: sweepProfile,
                    )
                case let .angle(degrees):
                    reply = try await control.setFoldAngle(
                        degrees,
                        duration: sweepDuration,
                        profile: sweepProfile,
                    )
                }
                self.reply = reply
                isSyncingFromGuest = true
                angle = reply.angle
                position = reply.position
                isSyncingFromGuest = false
                var message = String(
                    localized: "Folded to \(reply.position.title) — \(Int(reply.angle.rounded()))°.",
                    bundle: VPhoneLocalization.bundle
                )
                if !reply.providerRunning {
                    message += " " + String(localized: "The hinge service is off; only the pose changed.", bundle: VPhoneLocalization.bundle)
                }
                status = VPhoneGuestToolStatus(message: message, isError: false)
            } catch {
                status = VPhoneGuestToolStatus(
                    message: String(
                        localized: "Unable to fold. \(VPhoneControlsModel.guestMessage(error))",
                        bundle: VPhoneLocalization.bundle
                    ),
                    isError: true,
                )
            }
            isSending = false
        }
    }
}
