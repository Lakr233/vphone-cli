import Foundation
import VphonedNative

extension GuestAPI {
    private static let cellularLock = NSLock()

    static func executeCellular(_ method: CellularMethod, _ params: [String: Any]) throws -> [String: Any] {
        cellularLock.lock()
        defer { cellularLock.unlock() }
        if method == .set {
            guard let flag = params["enabled"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
                  let first = params["line1"] as? String, let second = params["line2"] as? String,
                  let number = params["data_line"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let index = Int32(exactly: number.doubleValue), (0 ... 2).contains(index)
            else { throw GuestAPIError.invalidRequest("Invalid cellular configuration") }
            let allowed = ["off", "wcdma", "lte", "nrnsa", "nr"]
            func carrier(_ key: String, _ fallback: String) throws -> String {
                guard let name = (params[key] ?? fallback) as? String, !name.isEmpty, name.count <= 32,
                      name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                      name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
                else { throw GuestAPIError.invalidRequest("Invalid carrier name") }
                return name
            }
            func active(_ key: String, _ radio: String) throws -> Bool {
                guard let value = params[key] else { return radio != "off" }
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
                      !flag.boolValue || radio != "off"
                else { throw GuestAPIError.invalidRequest("Invalid line state") }
                return flag.boolValue
            }
            let a = try active("line1_enabled", first), b = try active("line2_enabled", second)
            let suppliedVoice = params["voice_line"] ?? (a ? 1 : b ? 2 : 0)
            guard allowed.contains(first), allowed.contains(second),
                  index == 0 || (index == 1 ? a : b),
                  let v = suppliedVoice as? NSNumber, CFGetTypeID(v) != CFBooleanGetTypeID(),
                  let slot = Int32(exactly: v.doubleValue),
                  (slot == 0 && !a && !b) || (slot == 1 && a) || (slot == 2 && b)
            else { throw GuestAPIError.invalidRequest("Select an enabled line for each service") }
            var expected: Int32 = -1
            if let raw = params["expected_state"] {
                guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      let token = Int32(exactly: n.doubleValue), (0 ... 8191).contains(token)
                else { throw GuestAPIError.invalidRequest("Invalid cellular state token") }
                expected = token
            }
            let result = try vp_cellular_set(expected, flag.boolValue, first, second, index, slot, a, b,
                                             carrier("carrier1", "Test Carrier 1"), carrier("carrier2", "Test Carrier 2"))
            guard result >= 0 else { throw GuestAPIError.operationFailed("Cellular settings changed. Refresh and retry.") }
            guard result > 0 else { throw GuestAPIError.operationFailed("Could not publish cellular services") }
        }
        guard let state = vp_cellular_get() as? [String: Any],
              let first = state["line1"] as? String, let second = state["line2"] as? String,
              let data = state["data_line"] as? Int, let enabled = state["enabled"] as? Bool,
              let voiceIndex = state["voice_line"] as? Int, let a = state["line1_enabled"] as? Bool,
              let b = state["line2_enabled"] as? Bool, let carrier1 = state["carrier1"] as? String,
              let carrier2 = state["carrier2"] as? String,
              let token = state["state"] as? Int,
              let running = state["provider_running"] as? Bool
        else { throw GuestAPIError.operationFailed("Could not read cellular services") }
        return ["state": token, "enabled": enabled, "line1": first, "line2": second, "data_line": data, "provider_running": running,
                "voice_line": voiceIndex, "line1_enabled": a, "line2_enabled": b, "carrier1": carrier1, "carrier2": carrier2]
    }
}
