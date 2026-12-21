import Darwin
import Foundation
import notify

// Use the test process's PID so concurrent runners never share a channel.
@main
enum MemoryWarningTests {
    static func main() throws {
        let pid = Int(getpid())
        let name = "com.vphone.memory.warning.\(pid)"
        let reply = name + ".reply"
        var token: Int32 = 0
        precondition(notify_register_check(reply, &token) == 0)
        defer { notify_cancel(token) }
        let response = token
        let queue = DispatchQueue(label: "memory-warning.test")

        func exercise(stale: Bool) throws {
            var request: Int32 = 0
            let answered = DispatchSemaphore(value: 0)
            precondition(notify_register_dispatch(name, &request, queue) { @Sendable current in
                var stamp: UInt64 = 0
                precondition(notify_get_state(current, &stamp) == 0 && stamp != 0)
                // A second client must fail immediately even with a different target.
                do {
                    try GuestMemoryWarning.send(pid: -pid)
                    fatalError("Concurrent warning accepted")
                } catch GuestAPIError.operationFailed(let message, _) {
                    precondition(message.contains("already in progress"))
                } catch { fatalError("Unexpected error: \(error)") }
                precondition(notify_set_state(response, stale ? stamp - 1 : stamp) == 0)
                precondition(notify_post(reply) == 0)
                answered.signal()
            } == 0)
            defer { notify_cancel(request) }
            do {
                try GuestMemoryWarning.send(pid: pid)
                precondition(!stale, "Accepted a stale acknowledgement")
            } catch GuestAPIError.unavailable where stale {}
            precondition(answered.wait(timeout: .now() + 1) == .success)
        }

        try exercise(stale: true)
        try exercise(stale: false)
        try exercise(stale: false)
        print("Memory warning acknowledgement, contention and timeout recovery passed")
    }
}
