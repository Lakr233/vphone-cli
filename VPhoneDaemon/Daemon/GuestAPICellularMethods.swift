import Foundation

enum CellularMethod: String, GuestMethod {
    case get = "cellular.get"
    case set = "cellular.set"

    var spec: MethodSpec {
        let fields: [ResultKey] = [
            .required("state", .integer),
            .required("voice_line", .integer), .required("carrier1", .string), .required("carrier2", .string),
            .required("line1_enabled", .boolean), .required("line2_enabled", .boolean),
            .required("data_line", .integer), .required("enabled", .boolean),
            .required("line1", .string), .required("line2", .string), .required("provider_running", .boolean),
        ]
        return switch self {
        case .get:
            MethodSpec(summary: "Read simulated Core Telephony services.", result: fields)
        case .set:
            MethodSpec(
                .required("enabled", .boolean, "Override Core Telephony in installed apps"),
                .required("line1", .string, "Installed SIM technology: off, wcdma, lte, nrnsa or nr"),
                .required("line2", .string, "Installed SIM technology: off, wcdma, lte, nrnsa or nr"),
                .required("data_line", .integer, "Active data line, or 0 if cellular data is off", min: 0, max: 2),
                .optional("line1_enabled", .boolean, "Enable the first installed SIM"),
                .optional("line2_enabled", .boolean, "Enable the second installed SIM"),
                .optional("voice_line", .integer, "Default voice line, or zero if none", min: 0, max: 2),
                .optional("carrier1", .string, "First carrier name, up to 32 characters"),
                .optional("carrier2", .string, "Second carrier name, up to 32 characters"),
                .optional("expected_state", .integer, "Radio and selection state from cellular.get for conditional edits", min: 0, max: 8191),
                summary: "Set both cellular services without changing network routing.", result: fields,
            )
        }
    }
}
