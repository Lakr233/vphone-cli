import Foundation

/// Finds texts that put pieces of information beside each other with a dot
/// between them. The windows use a comma, a row or a column for that.
enum MiddleDots {
    /// The Japanese dot also stands inside words, so it counts only beside a
    /// space or a value.
    static func isJoined(_ text: String) -> Bool {
        text.contains(/[\u{B7}\u{2022}\u{2027}\u{2219}\u{22C5}]/)
            || text.contains(/(?:\s|%(?:\d+\$)?(?:@|arg|l*[diu]|[\d.]*f))[\u{30FB}\u{FF65}]/)
            || text.contains(/[\u{30FB}\u{FF65}](?:\s|%)/)
    }

    /// - Parameters:
    ///   - catalogs: every key and every language of these is read.
    ///   - sources: folders whose Swift files are read, for texts that are in no
    ///     catalog.
    static func failures(catalogs: [URL], sources: [URL]) throws -> [String] {
        precondition(isJoined("%@ \u{B7} %@") && isJoined("%lld\u{30FB}%@") && !isJoined("読み取り\u{30FB}設定"))
        return try catalogs.flatMap(problems(inCatalog:)) + sources.flatMap(problems(inSources:))
    }

    private static func problems(inCatalog catalog: URL) throws -> [String] {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any]
        let entries = root?["strings"] as? [String: [String: Any]] ?? [:]
        precondition(!entries.isEmpty, "No texts in \(catalog.path)")
        return entries.sorted { $0.key < $1.key }.flatMap { key, entry in
            let languages = entry["localizations"] as? [String: Any] ?? [:]
            let texts = [("key", key)] + languages.sorted { $0.key < $1.key }.flatMap { language, text in
                values(in: text).map { (language, $0) }
            }
            return texts.filter { isJoined($0.1) }.map { "\(catalog.lastPathComponent), \($0.0): a middle dot in \"\($0.1)\"" }
        }
    }

    /// The texts of one language, which has more than one where they differ by
    /// number or device.
    private static func values(in localization: Any) -> [String] {
        guard let parts = localization as? [String: Any] else { return [] }
        return parts.flatMap { name, part in
            name == "value" ? [part as? String].compactMap(\.self) : values(in: part)
        }
    }

    private static func problems(inSources folder: URL) throws -> [String] {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        let sources = files.filter { $0.pathExtension == "swift" }
        precondition(!sources.isEmpty, "No sources in \(folder.path)")
        return try sources.sorted { $0.path < $1.path }.flatMap { file in
            try SourceText.all(in: String(contentsOf: file, encoding: .utf8)).filter { !$0.isKey && isJoined($0.text) }.map {
                "\(file.lastPathComponent):\($0.line): a middle dot in \"\($0.text)\""
            }
        }
    }
}
