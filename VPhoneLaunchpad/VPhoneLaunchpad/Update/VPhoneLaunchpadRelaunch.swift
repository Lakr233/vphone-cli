import AppKit
import VPhoneCoreKit

/// Quits this copy of Launchpad and opens the one that took its place.
enum VPhoneLaunchpadRelaunch {
    static func quit() {
        // Quitting may wait for work on the main queue, which stands still
        // for as long as a task that calls this is on it.
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                // AppKit ignores `terminate` without a word while a sheet is
                // open that does not allow it, and no sheet does by itself.
                for window in NSApp.windows {
                    window.preventsApplicationTerminationWhenModal = false
                }
                NSApp.terminate(nil)
            }
        }
    }

    /// Called as this copy quits. A process of its own waits for that and
    /// opens `app`: two copies at once would share the machines.
    static func open(_ app: URL) {
        let script = """
        while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.1; done
        for delay in 0.3 1 1; do /bin/sleep $delay; /usr/bin/open "$2" && exit; done
        """
        _ = try? VPhoneDetachedProcess.spawn(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script, "sh", "\(getpid())", app.path],
            logFile: URL(fileURLWithPath: "/dev/null"),
            disclaim: true,
        )
    }
}
