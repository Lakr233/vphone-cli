import Darwin
import Foundation

/// Freshness and consistency checks for a bootstrap's `/etc/master.passwd`
/// against its compiled databases (`pwd.db`, `spwd.db`) and generated
/// `/etc/passwd`.
///
/// A guest clock behind the databases' timestamps can make a rewritten
/// `master.passwd` look older than `pwd.db` and `spwd.db`, so timestamp checks
/// alone miss the divergence and leave `pw(8)` failing with
/// `pw_copy(): Invalid argument`. Comparing the six fields `pwd_mkdb -p` copies
/// into `/etc/passwd` catches that divergence without linking Berkeley DB.
enum GuestBootstrapAccounts {
    private struct Entry: Equatable {
        let name: String
        let uid: UInt32
        let gid: UInt32
        let gecos: String
        let home: String
        let shell: String
    }

    private static let databases = ["pwd.db", "spwd.db"]

    /// Whether `pwd.db` and `spwd.db` need to be rebuilt from `master.passwd`.
    /// Throws if `master.passwd` is absent or cannot be inspected.
    static func needsRebuild(in root: String, force: Bool = false) throws -> Bool {
        let etc = root + "/etc/"
        guard let master = try modified(etc + "master.passwd") else {
            throw GuestAPIError.operationFailed("RootHide account file is missing: \(etc)master.passwd")
        }
        if force {
            return true
        }
        for name in databases {
            guard let stamp = try modified(etc + name), !earlier(stamp, master) else {
                return true
            }
        }
        return !entriesMatch(etc: etc)
    }

    /// Compares the six fields `pwd_mkdb -p` copies from `master.passwd` into
    /// `passwd` (skipping the password field, comments, and blank lines).
    /// Numeric IDs are normalized to `UInt32` so signed system entries such as
    /// `nobody:*:-2:-2:` match `pwd_mkdb -p`'s unsigned `%u` output (`4294967294`).
    static func entriesMatch(etc: String) -> Bool {
        guard let masterData = try? Data(contentsOf: URL(fileURLWithPath: etc + "master.passwd")),
              let masterText = String(bytes: masterData, encoding: .isoLatin1)
        else {
            return false
        }
        let masterEntries = parseMaster(masterText)
        guard let passwdData = try? Data(contentsOf: URL(fileURLWithPath: etc + "passwd")),
              let passwdText = String(bytes: passwdData, encoding: .isoLatin1)
        else {
            return masterEntries.isEmpty
        }
        return masterEntries == parsePasswd(passwdText)
    }

    private static func parseMaster(_ text: String) -> [Entry] {
        accountLines(in: text).compactMap { line in
            let fields = line.components(separatedBy: ":")
            guard fields.count == 10,
                  let uid = parseID(fields[2]),
                  let gid = parseID(fields[3])
            else { return nil }
            return Entry(
                name: fields[0],
                uid: uid,
                gid: gid,
                gecos: fields[7],
                home: fields[8],
                shell: fields[9]
            )
        }
    }

    private static func parsePasswd(_ text: String) -> [Entry] {
        accountLines(in: text).compactMap { line in
            let fields = line.components(separatedBy: ":")
            guard fields.count == 7,
                  let uid = parseID(fields[2]),
                  let gid = parseID(fields[3])
            else { return nil }
            return Entry(
                name: fields[0],
                uid: uid,
                gid: gid,
                gecos: fields[4],
                home: fields[5],
                shell: fields[6]
            )
        }
    }

    private static func accountLines(in text: String) -> [String] {
        text.components(separatedBy: "\n").compactMap { raw in
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            return line
        }
    }

    private static func parseID(_ text: String) -> UInt32? {
        if text.isEmpty {
            return 0
        }
        if let unsigned = UInt32(text) {
            return unsigned
        }
        if let signed = Int32(text) {
            return UInt32(bitPattern: signed)
        }
        return nil
    }

    private static func earlier(_ lhs: timespec, _ rhs: timespec) -> Bool {
        (lhs.tv_sec, lhs.tv_nsec) < (rhs.tv_sec, rhs.tv_nsec)
    }

    private static func modified(_ path: String) throws -> timespec? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT {
                return nil
            }
            throw GuestAPIError.operationFailed("Could not inspect \(path): \(String(cString: strerror(errno)))")
        }
        return info.st_mtimespec
    }
}
