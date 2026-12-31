import CoreFoundation
import Foundation
import IcliKit

// MARK: - Verified foreground

/// The process that owns the interface an accessibility operation targets.
/// `==` compares the process, not how it was identified: icli verifies
/// SpringBoard on most calls, and on others cannot.
struct ForegroundApp: Equatable {
    let bundle: String
    let pid: Int
    let verified: Bool
    let source: String

    var json: [String: Any] {
        ["bundle_id": bundle, "pid": pid, "verified": verified, "source": source]
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.bundle == rhs.bundle && lhs.pid == rhs.pid
    }
}

extension GuestAPI {
    static let springboardBundle = "com.apple.springboard"
    private static let springboardExecutable = "/System/Library/CoreServices/SpringBoard.app/SpringBoard"

    /// The foreground process for accessibility work. A verified result is
    /// used as reported. An unverified one is accepted only for SpringBoard's
    /// own UI (Home Screen, Lock Screen), when `frontmostApp()` reports it
    /// without a verified source; every other unverified result fails.
    static func verifiedForeground() throws -> ForegroundApp {
        let front = frontmostApp()
        let source = front["source"] as? String ?? ""
        guard let bundle = front["bundle_id"] as? String, !bundle.isEmpty else {
            throw foregroundFailure(front)
        }
        let verified = foregroundBoolean(front["verified"])
        let springboard = verified == false && bundle == springboardBundle
            && (source == "unavailable" || source == "springboard_query")
        guard verified == true || springboard else {
            throw foregroundFailure(front)
        }
        let pid = bundle == springboardBundle ? try springboardPID() : try appPID(bundle)
        return ForegroundApp(bundle: bundle, pid: pid, verified: verified == true, source: source)
    }

    // Use the same observation that failed verification. A second lookup can
    // see a different app. Never include process lists or raw handle errors.
    private static func foregroundFailure(_ front: [String: Any]) -> IcliError {
        let message = "Cannot verify the foreground application for accessibility input"
        let diagnostics = front["runningboard"] as? [String: Any]
        let detail: String
        switch diagnostics?["reason"] as? String {
        case "runningboard_unavailable": detail = "RunningBoard is unavailable"
        case "process_list_failed": detail = "could not list processes"
        case "no_process_handles": detail = "no process handles were available"
        case "no_process_states": detail = "no process states were available"
        case "several_focal_apps": detail = "multiple apps reported focus"
        case "several_focal_roles": detail = "multiple apps had a foreground role"
        case "several_hidden_apps": detail = "multiple hidden apps reported focus"
        case "no_focal_app" where diagnostics?["handle_error"] != nil:
            detail = "some process handles could not be read"
        case "no_focal_app": detail = "no app reported focus"
        default: return .unavailable(message)
        }
        return .unavailable(message + ": " + detail)
    }

    private static let uniqueProcess = "Cannot verify a unique foreground process for accessibility input"

    /// `GuestAppLookup.running()` never lists SpringBoard, so its pid comes from the
    /// process list: the one row whose executable is SpringBoard's.
    private static func springboardPID() throws -> Int {
        let rows = (try? listProcesses(filter: "SpringBoard"))?["processes"] as? [[String: Any]] ?? []
        let matches = rows.filter { $0["executable"] as? String == springboardExecutable }
        guard matches.count == 1, let pid = matches[0]["pid"] as? Int, pid > 1 else {
            throw IcliError.unavailable(uniqueProcess)
        }
        return pid
    }

    private static func appPID(_ bundle: String) throws -> Int {
        let matches = try GuestAppLookup.running().filter { $0["bundle_id"] as? String == bundle }
        guard matches.count == 1, let number = matches[0]["pid"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              let pid = Int(exactly: number.doubleValue), pid > 1, pid <= Int(Int32.max)
        else { throw IcliError.unavailable(uniqueProcess) }
        return pid
    }

    private static func foregroundBoolean(_ value: Any?) -> Bool? {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
}
