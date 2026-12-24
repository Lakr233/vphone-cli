import Foundation
import IcliKit
import IcliSystem
import VphonedNative

// MARK: - Fold Posture

extension GuestAPI {
    static func foldFromDeviceHub(angle: Double) throws {
        _ = try setDevicePose(["position": NSNumber(value: min(max(angle, 0), 180) / 180)])
    }

    /// A device orientation DeviceHub's picker chose (1 portrait … 6 face
    /// down): the pose override takes it with the hinge where it is. The
    /// orientation DeviceHub reads back is published only once the interface
    /// has turned, so a refused turn leaves its model where the guest is: an
    /// iPhone19,4 scene refuses programmatic orientation (see
    /// `display.rotation`), and in book the override, which means 90°, slides
    /// the fold toward the cover, so book is left alone. With CoreMotion's
    /// relay the host controls carry the orientation at any fold.
    static func orientFromDeviceHub(_ deviceOrientation: Int32) throws {
        foldLock.lock()
        defer { foldLock.unlock() }
        GuestFoldPose.cancelStartupRestore()
        defer { GuestFoldPose.finishExplicitRequest() }
        let hinge = settledFoldAngle().map { Int32(hingeState(for: $0)) } ??
            (vp_device_pose_get()["hinge"] as? NSNumber)?.int32Value ?? 1
        guard hinge != 2 || vp_core_motion_hinge() else {
            throw GuestAPIError.unavailable("a partially open fold does not turn through the pose override")
        }
        let before = interfaceRotationDegrees()
        guard try turn(to: deviceOrientation, hinge: hinge, tabletop: 0, reaching: { $0 != before }) else {
            throw GuestAPIError.operationFailed("SpringBoard did not turn the interface")
        }
    }

    /// Set the device orientation and wait up to 3 s for the interface to
    /// reach `turned`. With CoreMotion's relay the host controls carry it
    /// with the angle the hinge holds, and CoreMotion turns it into each
    /// panel's. Otherwise the pose override takes it; only once the interface
    /// has turned is it published (DeviceHub's stand-in reads it), and a
    /// refused one is put back, since SpringBoard keeps it and later folds
    /// carry it.
    static func turn(to deviceOrientation: Int32, hinge: Int32, tabletop: Int32,
                             reaching turned: (Int?) -> Bool) throws -> Bool {
        let relayed = vp_core_motion_hinge()
        if relayed, deviceOrientation == 2 {
            throw GuestAPIError.invalidRequest(
                "the host controls have no upside-down orientation",
                hint: "Use ambiguous, portrait, landscape-left, landscape-right, face-up or face-down"
            )
        }
        let previous = GuestFoldedDevice.orientation(pose: vp_device_pose_get())
        if relayed {
            let stored = (vp_hinge_get()["orientation"] as? NSNumber)?.int32Value
            let orientations = GuestFoldedDevice.orientations(turningTo: deviceOrientation, stored: stored, held: previous)
            guard let angle = settledFoldAngle(), orientations.allSatisfy({ vp_hinge_set(angle, $0) }) else {
                throw GuestAPIError.operationFailed("The virtual hinge did not take the orientation")
            }
        } else {
            guard vp_device_pose_set(deviceOrientation, hinge, tabletop) else {
                throw GuestAPIError.operationFailed("SpringBoard refused the device pose")
            }
        }
        for _ in 0 ..< 30 where !turned(interfaceRotationDegrees()) {
            usleep(100_000)
        }
        guard turned(interfaceRotationDegrees()) else {
            if !relayed, let previous, (1 ... 6).contains(previous), previous != deviceOrientation {
                _ = vp_device_pose_set(previous, hinge, tabletop)
            }
            return false
        }
        if !relayed { vp_device_orientation_publish(deviceOrientation) }
        return true
    }

    /// The hinge state a settled angle reports: closed under 5°, open flat
    /// from 170°, partially open between — the bands Apple's recorded Duo
    /// samples hold.
    static func hingeState(for angle: Double) -> Int {
        if angle < 5 { return 1 }
        if angle >= 170 { return 3 }
        return 2
    }

    static func brightnessState() -> [String: Any] {
        ["value": brightness(), "auto": autoBrightness().map { $0 as Any } ?? NSNull()]
    }

    /// A notify(3) state is a full UInt64, beyond what a JSON double holds
    /// exactly, so a decimal string is accepted as well as a number. A JSON
    /// boolean also decodes as NSNumber and is refused.
    static func notificationState(_ value: Any) throws -> UInt64 {
        let number = (value as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0 }
        let text = (value as? String) ?? number?.stringValue
        guard let text, let state = UInt64(text) else {
            throw GuestAPIError.invalidRequest("state must be an unsigned 64-bit integer")
        }
        return state
    }
}

