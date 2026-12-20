import CoreFoundation
import Foundation

// MARK: - Gyroscope RPC

extension VPhoneGuestControl {
    func readGyroscope() async throws -> VPhoneMotionReply {
        guard guestCapabilities.contains("motion_gyroscope_toggle") else {
            throw ControlError.unsupportedCapability("motion_gyroscope_toggle")
        }
        let result = try await call("motion.gyroscope.get")
        return try vectorReply(result)
    }

    func setGyroscope(_ value: VPhoneMotionConfiguration) async throws -> VPhoneMotionReply {
        guard guestCapabilities.contains("motion_gyroscope_toggle") else {
            throw ControlError.unsupportedCapability("motion_gyroscope_toggle")
        }
        let result = try await call("motion.gyroscope.set", params: [
            "enabled": value.enabled, "x": value.x, "y": value.y, "z": value.z,
        ])
        return try vectorReply(result)
    }

    func altimeter(_ value: VPhoneMotionConfiguration? = nil) async throws -> VPhoneMotionReply {
        guard guestCapabilities.contains("motion_altimeter") else {
            throw ControlError.unsupportedCapability("motion_altimeter")
        }
        let result: [String: Any]
        if let value {
            result = try await call("motion.altimeter.set", params: [
                "enabled": value.enabled, "pressure_hpa": value.x,
            ])
        } else {
            result = try await call("motion.altimeter.get")
        }
        guard let enabled = result["enabled"] as? NSNumber, CFGetTypeID(enabled) == CFBooleanGetTypeID(),
              let pressure = result["pressure_hpa"] as? NSNumber, CFGetTypeID(pressure) != CFBooleanGetTypeID(),
              VPhoneBarometer.range.contains(pressure.doubleValue)
        else { throw ControlError.protocolError("invalid barometric pressure") }
        return VPhoneMotionReply(
            configuration: VPhoneMotionConfiguration(enabled: enabled.boolValue, x: pressure.doubleValue),
            providerRunning: result.bool("provider_running") ?? false,
        )
    }

    func motionVector(_ sensor: String, value: VPhoneMotionConfiguration? = nil) async throws -> VPhoneMotionReply {
        guard guestCapabilities.contains("motion_vectors") else {
            throw ControlError.unsupportedCapability("motion_vectors")
        }
        let result: [String: Any]
        if let value {
            result = try await call("motion.\(sensor).set", params: [
                "enabled": value.enabled, "x": value.x, "y": value.y, "z": value.z,
            ])
        } else {
            result = try await call("motion.\(sensor).get")
        }
        return try vectorReply(result, limit: sensor == "accelerometer" ? 16 : 1000)
    }

    private func vectorReply(_ result: [String: Any], limit: Double = 1000) throws -> VPhoneMotionReply {
        guard let enabled = result["enabled"] as? NSNumber,
              CFGetTypeID(enabled) == CFBooleanGetTypeID(),
              let x = result["x"] as? NSNumber, let y = result["y"] as? NSNumber, let z = result["z"] as? NSNumber,
              [x, y, z].allSatisfy({
                  CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite && abs($0.doubleValue) <= limit
              })
        else { throw ControlError.protocolError("invalid motion vector") }
        return VPhoneMotionReply(
            configuration: VPhoneMotionConfiguration(enabled: enabled.boolValue, x: x.doubleValue, y: y.doubleValue, z: z.doubleValue),
            providerRunning: result.bool("provider_running") ?? false,
        )
    }
}
