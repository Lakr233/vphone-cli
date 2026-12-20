import Darwin
import Foundation
import notify

enum GuestMemoryWarning {
    static var installed: Bool {
        FileManager.default.isReadableFile(atPath: "/usr/lib/libvphonememorywarning.dylib")
    }

    // Darwin notifications can coalesce. Never have two unacknowledged
    // warnings in flight or queue a warning for a different foreground app.
    private static let busy = NSLock()

    static func send(pid: Int) throws {
        guard busy.try() else { throw GuestAPIError.operationFailed("A memory warning is already in progress.") }
        defer { busy.unlock() }

        let name = "com.vphone.memory.warning.\(pid)"
        let stamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let received = DispatchSemaphore(value: 0)
        var request: Int32 = 0
        guard notify_register_check(name, &request) == 0 else {
            throw GuestAPIError.operationFailed("Cannot register the memory warning.")
        }
        defer { notify_cancel(request) }
        var response: Int32 = 0
        guard notify_register_dispatch(name + ".reply", &response, .global(), { token in
            var value: UInt64 = 0
            if notify_get_state(token, &value) == 0, value == stamp { received.signal() }
        }) == 0 else { throw GuestAPIError.operationFailed("Cannot observe the memory warning reply.") }
        defer { notify_cancel(response) }

        guard notify_set_state(request, stamp) == 0, notify_post(name) == 0 else {
            throw GuestAPIError.operationFailed("Cannot send the memory warning.")
        }
        guard received.wait(timeout: .now() + 2) == .success else {
            throw GuestAPIError.unavailable("The app did not confirm the warning. Keep a supported UIKit app in the foreground.")
        }
    }
}
