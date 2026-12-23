import Foundation

/// Finds texts of Launchpad that would reach a window in English: errors
/// written without the catalogue, texts the catalogue lacks, and what the
/// privileged helper and `vphone-cli` say that Launchpad does not translate. No text
/// may join information with a middle dot.
@main
enum TranslationTests {
    private typealias Received = VPhoneLaunchpadReceivedText

    /// A string of the helper that is no message: the name of its
    /// authorization rule and a line of its log.
    private static let notMessages = ["Used by vphone-launchpad to run its privileged helper as root.", "$ vphone-cli %arg  (as root)"]

    /// Their texts go to `vphone-launchpad-cli` and to the log only.
    private static let commandLineOnly = ["VPhoneLaunchpadControlCommands.swift", "VPhoneLaunchpadControlServer.swift"]

    static func main() throws {
        let launchpad = URL(fileURLWithPath: CommandLine.arguments[1])
        let extracted = URL(fileURLWithPath: CommandLine.arguments[2])
        let templates = try String(contentsOfFile: CommandLine.arguments[3], encoding: .utf8)
        let language = CommandLine.arguments[4]
        precondition(Bundle.main.preferredLocalizations.first == language, "The test runs in \(Bundle.main.preferredLocalizations), not in \(language)")

        let messages = try keys(in: extracted.appendingPathComponent("helper"), potential: true).filter { key in
            key.split(separator: " ").count > 2 && !notMessages.contains(key)
        }
        precondition(messages.count > 40, "Only \(messages.count) messages were found in the helper's sources")
        let reason = "reasons.append(\""
        let reasons = try keys(in: extracted.appendingPathComponent("templates"), potential: true).filter { key in
            key.contains(" ") && !key.hasPrefix("%arg") && templates.contains(reason + key.components(separatedBy: "%arg")[0])
        }
        precondition(reasons.count == templates.components(separatedBy: reason).count - 1, "Not every reason was found: \(reasons)")

        var failures = received(messages, Received.helper, language) + received(reasons, Received.templates, language)
        failures += unknownMessages()
        if language == "en" {
            failures += try plainErrors(in: launchpad.appendingPathComponent("VPhoneLaunchpad"))
            failures += try missingTexts(
                keys(in: extracted.appendingPathComponent("app"), potential: false),
                catalogue: launchpad.appendingPathComponent("VPhoneLaunchpad/Localizable.xcstrings"),
            )
            failures += try MiddleDots.failures(
                catalogs: ["Localizable", "InfoPlist"].map { launchpad.appendingPathComponent("VPhoneLaunchpad/\($0).xcstrings") },
                sources: ["VPhoneLaunchpad", "VPhoneLaunchpadHelper", "VPhoneLaunchpadShared"].map { launchpad.appendingPathComponent($0) },
            )
        }
        failures.forEach { print("FAIL \(language): \($0)") }
        print("Translations in \(language): \(failures.count) failures")
        exit(failures.isEmpty ? 0 : 1)
    }

    // MARK: - Received

    private static func received(_ messages: Set<String>, _ formats: [String], _ language: String) -> [String] {
        var failures: [String] = [], used: Set<String> = []
        for key in messages.sorted() {
            // A path with what separates a message from its reason, and with
            // what a format would replace.
            var values: [String] = [], message = ""
            for (index, part) in key.components(separatedBy: "%arg").enumerated() {
                if index > 0 {
                    values.append(index == 1 ? "/Volumes/A: 50% %@ “b”" : "value-\(index)")
                    message += values[index - 1]
                }
                message += part
            }
            guard let format = formats.first(where: { Received.values(in: message, of: $0) != nil }) else {
                failures.append("“\(key)” is not translated")
                continue
            }
            used.insert(format)
            let text = Received.translated(message)
            if (text == message) != (language == "en") {
                failures.append("“\(key)” becomes “\(text)”")
            }
            for value in values where !text.contains(value) {
                failures.append("“\(value)” is not in “\(text)”")
            }
        }
        failures += formats.filter { !used.contains($0) }.map { "nothing says “\($0)”" }
        return failures
    }

    /// An older or newer helper can say what this Launchpad does not know.
    private static func unknownMessages() -> [String] {
        ["The helper has a new reason at /Volumes/A: 50% %@. Try again.", "VPhone.bundle 9.9.9", "line one\nline two", ""].compactMap { message in
            let text = Received.translated(message)
            return text == message ? nil : "the unknown message “\(message)” becomes “\(text)”"
        }
    }

    // MARK: - App

    private static func plainErrors(in folder: URL) throws -> [String] {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return try files.filter { $0.pathExtension == "swift" && !commandLineOnly.contains($0.lastPathComponent) }.flatMap { file in
            // Previews show errors of their own.
            let source = try String(contentsOf: file, encoding: .utf8).replacing(/(?s)#if DEBUG\n.*?\n\s*#endif/, with: "")
            if source.contains(/VPhoneLaunchpadError\((?:\$0|message)\)/), file.lastPathComponent == "VPhoneLaunchpadHelperClient.swift" {
                return ["VPhoneLaunchpadHelperClient.swift: a message of the helper is passed on as it came"]
            }
            return source.matches(of: /(?:VPhoneLaunchpadError\(|detail:)\s*"((?:[^"\\\n]|\\.)*)"/).compactMap { match in
                let words = match.1.replacing(/\\\(.*?\)+/, with: "")
                return words.contains(/[A-Za-z]{2,} [a-z]{2,}/) ? "\(file.lastPathComponent): “\(match.1)” is written without String(localized:)" : nil
            }
        }
    }

    private static func missingTexts(_ keys: Set<String>, catalogue: URL) throws -> [String] {
        struct Catalogue: Decodable {
            struct Entry: Decodable {
                struct Text: Decodable {}
                let localizations: [String: Text]?
            }

            let strings: [String: Entry]
        }
        // The extraction does not know a value's type, so it writes %arg.
        func anyValue(_ key: String) -> String {
            key.replacing(/%(?:\d+\$)?(?:arg|@|lld|llu|lf|d|\.\d+f)/, with: "%")
        }
        let strings = try JSONDecoder().decode(Catalogue.self, from: Data(contentsOf: catalogue)).strings
        let entries = Dictionary(strings.map { (anyValue($0.key), $0.value) }) { first, _ in first }
        precondition(keys.count > 500, "Only \(keys.count) texts were found in Launchpad’s sources")
        return (keys.union(Received.helper + Received.templates)).sorted().compactMap { key in
            guard let entry = entries[anyValue(key)] else {
                return "“\(key)” is not in the catalogue"
            }
            let missing = ["zh-Hans", "ja", "ko", "vi"].filter { entry.localizations?[$0] == nil }
            return missing.isEmpty ? nil : "“\(key)” has no \(missing.joined(separator: ", "))"
        }
    }

    // MARK: - Extraction

    /// The strings `xcstringstool` found: the ones for the catalogue, or
    /// every other literal.
    private static func keys(in folder: URL, potential: Bool) throws -> Set<String> {
        struct Extraction: Decodable {
            struct Text: Decodable {
                let key: String
            }

            let tables: [String: [Text]]
        }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return try files.reduce(into: []) { keys, file in
            let tables = try JSONDecoder().decode(Extraction.self, from: Data(contentsOf: file)).tables
            for (table, texts) in tables where (table == "__PotentialKeys") == potential {
                keys.formUnion(texts.map(\.key))
            }
        }
    }
}
