import Foundation

// MARK: - Fold Angle

/// The angle a foldable guest's hinge rests at.
///
/// The virtual hinge has a stored angle from the first fold on
/// (`display.posture`, the Fold Posture panel, Xcode's DeviceHub), and keeps
/// it over a restart. A guest that was never folded has none, but it has a
/// posture all the same: SpringBoard's pose names the hinge state it started
/// in. A guest without a stored angle is as foldable as any other, so its
/// turns take the same way (`display.rotation`).
///
/// Nothing here touches the guest, so `VPhoneDaemon/Tests/run-logic-tests.sh`
/// builds this file on the Mac.
enum GuestFoldAngle {
    /// The angle a hinge state names, as Apple's screen states have it:
    /// partially open is book (~100°). SpringBoard's own table for the pose
    /// override says 90°, but with CoreMotion's relay it reads the hinge.
    static let byHingeState: [Double] = [0, 0, 100, 180, 180]

    /// `hinge` is `vp_hinge_get`'s reply, `pose` `vp_device_pose_get`'s, read
    /// only without a stored angle. Nil while SpringBoard has no pose yet, or
    /// one whose hinge is ambiguous (0).
    static func resting(hinge: [String: Any], pose: () -> [String: Any]) -> Double? {
        if hinge["enabled"] as? Bool == true {
            return (hinge["angle"] as? NSNumber)?.doubleValue
        }
        let pose = pose()
        guard pose["available"] as? Bool == true, let state = (pose["hinge"] as? NSNumber)?.intValue,
              state > 0, byHingeState.indices.contains(state)
        else { return nil }
        return byHingeState[state]
    }
}
