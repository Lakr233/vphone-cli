import Foundation

enum AttitudeMethod: String, GuestMethod {
    case motionAttitudeGet = "motion.attitude.get"
    case motionAttitudeSet = "motion.attitude.set"
    case motionAttitudeClear = "motion.attitude.clear"

    var spec: MethodSpec {
        switch self {
        case .motionAttitudeGet: MethodSpec(summary: "Read the simulated device attitude (roll, pitch, yaw in degrees) and whether it is enabled.", result: [.required("enabled", .boolean),
                                                     .required("pitch", .number),
                                                     .required("provider_installed", .integer),
                                                     .required("reference_frame", .string),
                                                     .required("roll", .number),
                                                     .required("units", .string),
                                                     .required("yaw", .number)])
        case .motionAttitudeSet: MethodSpec(.required("roll", .number, "Roll in degrees", min: -180, max: 180), .required("pitch", .number, "Pitch in degrees", min: -90, max: 90), .required("yaw", .number, "Yaw in degrees", min: -180, max: 180), .optional("enabled", .boolean, "Whether the simulated attitude is active", default: true), summary: "Set the simulated device attitude (roll, pitch, yaw in degrees) that motion sensors report.", result: [.required("enabled", .boolean),
                                                     .required("pitch", .number),
                                                     .required("provider_installed", .integer),
                                                     .required("reference_frame", .string),
                                                     .required("roll", .number),
                                                     .required("units", .string),
                                                     .required("yaw", .number)])
        case .motionAttitudeClear: MethodSpec(summary: "Turn off the simulated device attitude and reset its angles to zero.", result: [.required("enabled", .boolean),
                                                       .required("pitch", .number),
                                                       .required("provider_installed", .integer),
                                                       .required("reference_frame", .string),
                                                       .required("roll", .number),
                                                       .required("units", .string),
                                                       .required("yaw", .number)])
        }
    }
}

enum MotionVectorMethod: String, GuestMethod {
    case accelerometerGet = "motion.accelerometer.get"
    case accelerometerSet = "motion.accelerometer.set"
    case magnetometerGet = "motion.magnetometer.get"
    case magnetometerSet = "motion.magnetometer.set"

    var spec: MethodSpec {
        let vector: [ResultKey] = [
            .required("enabled", .boolean), .required("provider_running", .boolean),
            .required("units", .string), .required("x", .number), .required("y", .number), .required("z", .number),
        ]
        let limit: Double = self == .accelerometerSet ? 16 : 1000
        return switch self {
        case .accelerometerGet, .magnetometerGet:
            MethodSpec(summary: "Read the motion vector override and its units.", result: vector)
        case .accelerometerSet, .magnetometerSet:
            MethodSpec(
                .required("x", .number, "X component", min: -limit, max: limit),
                .required("y", .number, "Y component", min: -limit, max: limit),
                .required("z", .number, "Z component", min: -limit, max: limit),
                .optional("enabled", .boolean, "Apply the override", default: true),
                summary: "Set device linear acceleration in g or the reference magnetic field in µT.",
                result: vector,
            )
        }
    }
}

enum AltimeterMethod: String, GuestMethod {
    case get = "motion.altimeter.get"
    case set = "motion.altimeter.set"

    var spec: MethodSpec {
        let result: [ResultKey] = [
            .required("enabled", .boolean), .required("pressure_hpa", .number),
            .required("provider_running", .boolean),
        ]
        return switch self {
        case .get:
            MethodSpec(summary: "Read the simulated barometric pressure.", result: result)
        case .set:
            MethodSpec(
                .required("pressure_hpa", .number, "Barometric pressure in hPa", min: 300, max: 1100),
                .optional("enabled", .boolean, "Apply the override", default: true),
                summary: "Set pressure for relative altitude updates.", result: result,
            )
        }
    }
}
