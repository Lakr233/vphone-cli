import Darwin
import Foundation
import IcliKit
import IcliSystem
import VphonedNative

/// icli's application calls for one app, without the description of every
/// installed app they start with. What the direct lookup does not know, such
/// as an app of a bootstrap that is not registered, goes to icli as before.
enum GuestAppLookup {
    /// `bundle_id` and `pid` of every app RunningBoard reports as running.
    static func running() throws -> [[String: Any]] {
        try vp_app_processes(nil) ?? (runningApps()["apps"] as? [[String: Any]] ?? [])
    }

    static func pid(of bundleID: String) throws -> Int? {
        try running().first { $0["bundle_id"] as? String == bundleID }?["pid"] as? Int
    }

    static func name(of bundleID: String) throws -> String {
        guard !bundleID.isEmpty else { return "" }
        if let name = vp_app_record(bundleID)?["name"], !name.isEmpty { return name }
        let apps = try searchApps(bundleID)["apps"] as? [[String: Any]] ?? []
        return apps.first { $0["bundle_id"] as? String == bundleID }?["name"] as? String ?? ""
    }

    /// icli's `launchApp`, with its errors.
    static func launch(_ bundleID: String) throws {
        guard vp_app_record(bundleID) != nil else {
            _ = try launchApp(bundleID)
            return
        }
        var refusal: NSString?
        switch vp_launch_app(bundleID, &refusal) {
        case 0: break
        case 1: throw IcliError.locked
        default: throw IcliError.failed("launch refused: \(bundleID)" + (refusal.map { ": \($0)" } ?? ""))
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        repeat {
            if frontmostApp()["bundle_id"] as? String == bundleID { return }
            Thread.sleep(forTimeInterval: 0.1)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw IcliError.failed("app did not become frontmost: \(bundleID)")
    }

    /// icli's `killApp`, with its answer and errors.
    static func terminate(_ bundleID: String) throws -> [String: Any] {
        guard let bundle = vp_app_record(bundleID)?["bundle_path"],
              let executable = Bundle(path: bundle)?.executablePath,
              let pids = pids(of: bundleID, executable: executable)
        else {
            var result = try killApp(bundleID, force: true)
            result["sigkill"] = nil // icli's addition
            return result
        }
        for pid in pids where kill(pid_t(pid), SIGTERM) != 0 && errno != ESRCH {
            throw IcliError.failed("could not stop app: \(String(cString: strerror(errno)))")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while true {
            guard let left = self.pids(of: bundleID, executable: executable) else {
                throw IcliError.failed("cannot tell whether the app stopped: \(bundleID)")
            }
            if left.isEmpty { break }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw IcliError.failed("app is still running: \(bundleID)")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return ["killed": bundleID, "pids": pids, "already_stopped": pids.isEmpty]
    }

    /// The processes that run the app's executable, and those RunningBoard
    /// attributes to the app: one can outlive an update of its bundle.
    private static func pids(of bundleID: String, executable: String) -> [Int]? {
        vp_app_processes(executable)?.filter {
            $0["runs_executable"] as? Bool == true || $0["bundle_id"] as? String == bundleID
        }.compactMap { $0["pid"] as? Int }
    }
}
