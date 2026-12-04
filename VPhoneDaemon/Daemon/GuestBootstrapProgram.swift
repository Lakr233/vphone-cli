import Darwin
import Foundation

/// Finds a program a jailbreak bootstrap installs.
enum GuestBootstrapProgram {
    enum Lookup: Equatable {
        case noBootstrap
        case notFound(root: String)
        case found(String)
    }

    /// The first executable `name` under `jbroot`'s `bin`, `usr/bin` and `usr/local/bin`.
    /// A candidate counts only when `access(X_OK)` succeeds, so a dangling symlink is
    /// skipped.
    static func lookup(_ name: String, jbroot: String?) -> Lookup {
        guard let jbroot else { return .noBootstrap }
        let prefix = jbroot == "/" ? "" : jbroot
        for candidate in ["\(prefix)/bin/\(name)", "\(prefix)/usr/bin/\(name)", "\(prefix)/usr/local/bin/\(name)"]
            where access(candidate, X_OK) == 0
        {
            return .found(candidate)
        }
        return .notFound(root: jbroot)
    }
}
