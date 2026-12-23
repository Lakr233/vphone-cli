import Darwin

// MARK: - VPhoneProcessIdentity

/// A process by the unique ID the system gives it. Unlike a process ID it is
/// never given again until the Mac restarts, and a process keeps the one of
/// the process that started it after that has ended.
struct VPhoneProcessIdentity: Equatable {
    let pid: pid_t
    let uniqueID: UInt64
    let parentID: UInt64
}

extension VPhoneProcessIdentity {
    /// `PROC_PIDUNIQIDENTIFIERINFO` of XNU's `proc_info.h`, which the SDK
    /// leaves out: `proc_uniqidentifierinfo`, 16 bytes of UUID, then the two IDs.
    private static let flavor: Int32 = 17
    private static let size = 56

    /// Nil when the process is gone, or the system answers in another form.
    init?(pid: pid_t) {
        var info = [UInt64](repeating: 0, count: Self.size / MemoryLayout<UInt64>.size)
        guard pid > 0, proc_pidinfo(pid, Self.flavor, 0, &info, Int32(Self.size)) == Self.size, info[2] != 0 else { return nil }
        self.pid = pid
        uniqueID = info[2]
        parentID = info[3]
    }

    /// The running processes that `uniqueID` started, and what those started,
    /// as far as they are in `session` still.
    static func descendants(of uniqueID: UInt64, session: pid_t) -> [VPhoneProcessIdentity] {
        guard uniqueID != 0 else { return [] }
        var rest = VPhoneGuestProcesses.allPIDs().compactMap(VPhoneProcessIdentity.init).filter { getsid($0.pid) == session }
        var found: [VPhoneProcessIdentity] = []
        var parents: Set<UInt64> = [uniqueID]
        while !parents.isEmpty {
            let children = rest.filter { parents.contains($0.parentID) }
            rest.removeAll { parents.contains($0.parentID) }
            found += children
            parents = Set(children.map(\.uniqueID))
        }
        return found
    }

    /// Does nothing when the process ID belongs to another process by now.
    func signal(_ number: Int32) {
        guard VPhoneProcessIdentity(pid: pid)?.uniqueID == uniqueID else { return }
        kill(pid, number)
    }
}
