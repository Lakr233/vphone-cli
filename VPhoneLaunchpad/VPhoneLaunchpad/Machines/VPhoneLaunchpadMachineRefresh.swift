/// A refresh requested after a machine changes must sample the library after
/// that request. A scan already in progress may have captured stale holders.
@MainActor
final class VPhoneLaunchpadMachineRefresh {
    private let scan: @MainActor () async -> Void
    private var active: Task<Void, Never>?
    private var pending: Task<Void, Never>?

    init(_ scan: @escaping @MainActor () async -> Void) {
        self.scan = scan
    }

    func schedule(periodic: Bool = false) -> Task<Void, Never> {
        if let pending { return pending }
        if periodic, let active { return active }

        let previous = active
        let next = Task {
            await previous?.value
            // No other scan can start until this task finishes. Requests
            // arriving during the scan can now queue a single later pass.
            active = pending
            pending = nil
            await scan()
            active = nil
        }
        pending = next
        return next
    }
}
