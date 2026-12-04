import Foundation

/// The hardware Bluetooth and capture switches of `vm edit`, each given as an
/// on flag, an off flag, or neither.
public enum VPhoneBluetoothFlags {
    public struct Conflict: Error, CustomStringConvertible, Equatable {
        public let description: String
    }

    /// true, false, or nil when neither flag of a pair is given. Both flags of
    /// a pair is a usage error.
    public static func resolve(
        hardware: Bool, noHardware: Bool, capture: Bool, noCapture: Bool,
    ) throws -> (hardware: Bool?, capture: Bool?) {
        if hardware, noHardware {
            throw Conflict(description: "--hardware-bluetooth and --no-hardware-bluetooth cannot be combined.")
        }
        if capture, noCapture {
            throw Conflict(description: "--bluetooth-capture and --no-bluetooth-capture cannot be combined.")
        }
        return (hardware ? true : (noHardware ? false : nil), capture ? true : (noCapture ? false : nil))
    }
}
