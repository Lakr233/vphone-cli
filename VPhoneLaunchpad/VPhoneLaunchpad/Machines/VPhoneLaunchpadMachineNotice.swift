import Foundation

/// When and how an operation on a machine ended.
nonisolated struct VPhoneLaunchpadOperationEnd: Equatable, Sendable {
    enum Result: CaseIterable, Sendable {
        case succeeded
        /// Succeeded, with warnings in its output.
        case warned
        case failed
        /// Stopped by the user, also at the administrator password. Not a
        /// failure.
        case cancelled
    }

    var date: Date
    var result: Result
}

/// What the inspector says about a machine in its one line.
nonisolated enum VPhoneLaunchpadMachineNotice: Equatable, Sendable {
    /// Its Core Bundle is gone, so it cannot start.
    case damaged
    case creation(VPhoneLaunchpadOperationEnd.Result)
    case maintenance(VPhoneLaunchpadOperationEnd.Result)
    /// It is connected over USB, and its guest may ask whom to trust.
    case trust

    /// The most pressing one. Of the operations of this session the newest
    /// counts, so a repair ends an earlier failure; one that ended well makes
    /// way for what the user has to do.
    /// - Parameters:
    ///   - creation: how its creation ended; nil when it was not created in
    ///     this session.
    ///   - maintenance: how its latest maintenance run ended.
    static func current(
        isDamaged: Bool,
        isConnected: Bool,
        creation: VPhoneLaunchpadOperationEnd?,
        maintenance: VPhoneLaunchpadOperationEnd?,
    ) -> Self? {
        if isDamaged {
            return .damaged
        }
        var newest: (notice: Self, end: VPhoneLaunchpadOperationEnd)?
        if let creation {
            newest = (.creation(creation.result), creation)
        }
        // A run that was cancelled changed nothing; a creation that was
        // cancelled left the machine unfinished.
        if let maintenance, maintenance.result != .cancelled, maintenance.date >= newest?.end.date ?? .distantPast {
            newest = (.maintenance(maintenance.result), maintenance)
        }
        if isConnected, newest == nil || newest?.end.result == .succeeded {
            return .trust
        }
        return newest?.notice
    }
}
