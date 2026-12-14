import Foundation

/// The record of the completed bootstrap: a property list, so guest components
/// can read it with a system parser. Earlier vphoned wrote JSON, which the
/// first load converts.
struct GuestBootstrapRecord {
    let url: URL
    /// Earlier JSON records, newest first. Only the first one is ours to
    /// remove; the other may sit on the read-only system volume.
    let oldURLs: [URL]

    /// Loading converts an old record (read, save, remove), and startup and
    /// `bootstrap.inspect` load concurrently, so one thread works at a time.
    /// Recursive: `load` calls `save`.
    private static let lock = NSRecursiveLock()

    func load() throws -> [String: Any]? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        if exists(url) {
            let record = try dictionary(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil))
            removeOldRecord()
            return record
        }
        guard let old = oldURLs.first(where: exists) else { return nil }
        let record = try dictionary(JSONSerialization.jsonObject(with: Data(contentsOf: old)))
        do {
            try save(record)
            removeOldRecord()
        } catch {
            NSLog("vphoned: could not convert the bootstrap record: %@", String(describing: error))
        }
        return record
    }

    func save(_ record: [String: Any]) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755],
        )
        try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0)
            .write(to: url, options: .atomic)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func dictionary(_ value: Any) throws -> [String: Any] {
        guard let record = value as? [String: Any] else {
            throw GuestAPIError.operationFailed("Completed bootstrap marker is invalid")
        }
        return record
    }

    private func removeOldRecord() {
        if let old = oldURLs.first {
            try? FileManager.default.removeItem(at: old)
        }
    }
}
