import Foundation

// MARK: - Folded Device

/// How a foldable guest is held: the angle its hinge rests at, and the way
/// the device is turned.
///
/// The virtual hinge stores its angle from the first fold or turn on
/// (`display.posture`, `display.rotation`, Xcode's DeviceHub), and keeps it
/// over a restart. A guest that was never folded has none, but it is held
/// some way all the same: SpringBoard's pose names the one it started in. It
/// is as foldable as any other, so its turns take the same way.
///
/// Nothing here touches the guest, so `VPhoneDaemon/Tests/run-logic-tests.sh`
/// builds this file on the Mac.
enum GuestFoldedDevice {
    /// The angle a hinge state names, as Apple's screen states have it:
    /// partially open is book (~100°). SpringBoard's own table for the pose
    /// override says 90°, but with CoreMotion's relay it reads the hinge.
    static let angleByHingeState: [Double] = [0, 0, 100, 180, 180]

    /// Pose orientations (1 portrait, 2 upside down, 3 landscape left, 4
    /// landscape right) by interface degrees, measured on the cover (hinge
    /// closed) and on the inner panel, which is mounted a quarter turn from it.
    private static let cover: [Int: Int32] = [0: 1, 90: 4, 180: 2, 270: 3]
    private static let inner: [Int: Int32] = [0: 3, 90: 1, 180: 4, 270: 2]

    /// The hinge's angle. `hinge` is `vp_hinge_get`'s reply, `pose`
    /// `vp_device_pose_get`'s, read only without a stored angle. Nil while
    /// SpringBoard has no pose, or one whose hinge is ambiguous (0).
    static func angle(hinge: [String: Any], pose: () -> [String: Any]) -> Double? {
        if hinge["enabled"] as? Bool == true {
            return (hinge["angle"] as? NSNumber)?.doubleValue
        }
        let pose = pose()
        guard pose["available"] as? Bool == true, let state = (pose["hinge"] as? NSNumber)?.intValue,
              state > 0, angleByHingeState.indices.contains(state)
        else { return nil }
        return angleByHingeState[state]
    }

    /// The pose orientation the device is held in, by `vp_device_pose_get`'s
    /// reply: CoreMotion's with its relay, else the test-automation override's.
    /// Not the one the hinge stores, which outlasts a restart of the guest
    /// while the relay starts at portrait again.
    static func orientation(pose: [String: Any]) -> Int32? {
        guard pose["available"] as? Bool == true else { return nil }
        return (pose["device_orientation"] as? NSNumber)?.int32Value
    }

    /// The orientations a turn to `wanted` gives the hinge, one after the
    /// other. The hinge hands the relay only one that differs from the one it
    /// has `stored`. A side it already names although the device is not `held`
    /// that way, as after a restart, would never arrive, so the hinge takes
    /// the real one first.
    static func orientations(turningTo wanted: Int32, stored: Int32?, held: Int32?) -> [Int32] {
        guard stored == wanted, let held, held != wanted, (1 ... 6).contains(held) else { return [wanted] }
        return [held, wanted]
    }

    /// The pose orientation that gives the lit panel these interface degrees.
    static func orientation(forInterfaceDegrees degrees: Int, closed: Bool) -> Int32? {
        (closed ? cover : inner)[degrees]
    }

    /// The interface degrees the lit panel has in this pose orientation; nil
    /// for face up and face down, which leave the interface as it is.
    static func interfaceDegrees(for orientation: Int32, closed: Bool) -> Int? {
        (closed ? cover : inner).first { $0.value == orientation }?.key
    }
}
