import CoreFoundation
import Foundation
import VphonedNative

// MARK: - Device Attitude

extension GuestAPI {
    private static let attitudeLock = NSLock()

    static func executeAltimeter(_ method: AltimeterMethod, _ params: [String: Any]) throws -> [String: Any] {
        attitudeLock.lock()
        defer { attitudeLock.unlock() }
        if method == .set {
            guard let pressure = params["pressure_hpa"] as? NSNumber,
                  CFGetTypeID(pressure) != CFBooleanGetTypeID(),
                  (300 ... 1100).contains(pressure.doubleValue)
            else { throw GuestAPIError.invalidRequest("pressure_hpa must be between 300 and 1100") }
            guard let enabled = (params["enabled"] ?? true) as? NSNumber,
                  CFGetTypeID(enabled) == CFBooleanGetTypeID()
            else { throw GuestAPIError.invalidRequest("enabled must be a boolean") }
            guard vp_altimeter_set(pressure.doubleValue, enabled.boolValue)
            else { throw GuestAPIError.operationFailed("Could not publish barometric pressure") }
        }
        return vp_altimeter_get() as? [String: Any] ?? [:]
    }

    static func executeVector(_ m: MotionVectorMethod, _ params: [String: Any]) throws -> [String: Any] {
        attitudeLock.lock()
        defer { attitudeLock.unlock() }
        let magnetic = m == .magnetometerGet || m == .magnetometerSet
        if m == .accelerometerSet || m == .magnetometerSet {
            let axes = try ["x", "y", "z"].map { key -> Double in
                guard let n = params[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      n.doubleValue.isFinite, abs(n.doubleValue) <= (magnetic ? 1000 : 16)
                else { throw GuestAPIError.invalidRequest("Invalid \(key) component") }
                return n.doubleValue
            }
            guard let flag = (params["enabled"] ?? true) as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID()
            else { throw GuestAPIError.invalidRequest("enabled must be a boolean") }
            guard vp_vector_set(magnetic, axes[0], axes[1], axes[2], flag.boolValue)
            else { throw GuestAPIError.operationFailed("Could not publish the motion vector") }
        }
        return vp_vector_get(magnetic) as? [String: Any] ?? [:]
    }

    static func executeAttitude(_ m: AttitudeMethod, _ params: [String: Any]) throws -> [String: Any] {
        attitudeLock.lock()
        defer { attitudeLock.unlock() }
        if m != .motionAttitudeGet {
            var angles = [Double](repeating: 0, count: 3)
            var enabled = m == .motionAttitudeSet
            if m == .motionAttitudeSet {
                if let flag = params["enabled"] {
                    guard let number = flag as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                        throw GuestAPIError.invalidRequest("enabled must be a boolean", hint: "true or false")
                    }
                    enabled = number.boolValue
                }
                for (index, key) in ["roll", "pitch", "yaw"].enumerated() {
                    let limit = index == 1 ? 90.0 : 180.0
                    guard let number = params[key] as? NSNumber,
                          CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
                          abs(number.doubleValue) <= limit
                    else { throw GuestAPIError.invalidRequest("\(key) must be a number between -\(limit) and \(limit) degrees") }
                    angles[index] = number.doubleValue
                }
            }
            guard vp_attitude_set(angles[0], angles[1], angles[2], enabled) else {
                throw GuestAPIError.operationFailed("Could not publish the attitude configuration")
            }
        }
        return vp_attitude_get() as? [String: Any] ?? [:]
    }
}
