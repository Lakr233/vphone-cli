import Foundation

/// Reads the sources of the windows the menus open and of the HomePod display, and
/// asks for a translation of every text in them, so that a new one cannot stay
/// English.
struct WindowTexts {
    /// Folders below `UserInterface`.
    static let folders = ["Panels", "Browsers", "GuestTools", "HomePod", "Menu"]
    /// Metal's own names and errors.
    private static let technicalFiles: Set<String> = ["VPhoneHomePodMetalRenderer.swift", "VPhoneHomePodShader.swift"]

    // MARK: - Where Texts Are Translated

    /// Calls that translate every literal they get.
    private static let localizingCalls: Set<String> = [
        "VPhoneLocalization.string", "VPhoneLocalization.text", "VPhoneLocalization.format", "Self.text", "text",
        "VPhoneHomePodDefaultsError", "DistanceError",
    ]

    /// Calls that translate the texts among their arguments.
    private static let translatingCalls: Set<String> = [
        "VPhoneAlert.present", "VPhoneHomePodMetadataRow", "makeField", "makeLine", "makeSection",
    ]

    /// Properties and arguments whose reader translates the text.
    private static let translatedLater: [String: Set<String>] = [
        "VPhoneAttitudeDialView.swift": ["title"],
        "VPhoneCellularController.swift": ["currentNext"],
        "VPhoneGuestPanelsWindowController.swift": ["rejectionMessage"],
        "VPhoneKeychainBrowserModel.swift": ["classFilters"],
        "VPhoneMotionController.swift": ["axes", "rangeHint", "section"],
        "VPhoneMotionModel.swift": ["rejectionMessage"],
        "VPhoneTVRemoteInput.swift": ["label"],
    ]

    // MARK: - What Is Not Translated

    /// Names, units, and what the guest or a file takes as it is.
    private static let untranslated: Set<String> = [
        "IPv4", "IPv6", "LTE", "3G (WCDMA)", "5G NSA", "5G SA", "Mbps", "ms", "%@ × %@ pt", "%@ × %@ px", "SHA-256: %@", "%@+core",
        "Apple Park Loop", "Carrier", "Carrier 2", "On", "VPhone", "vphoned", "com.apple.springboard", "true", "false", "root", "mobile",
        "Guest Console.log", "Class\tAccount\tService\tAccess Group\tProtection\tValue",
    ]

    /// Values for the system or the log, by the property or argument they are for.
    private static let technicalPlaces: Set<String> = [
        "autosaveName", "comment", "dateFormat", "defaultValue", "identifier", "logToken", "rawValue", "symbol",
    ]

    /// Calls that read a reply, ask the guest or write the log.
    private static let technicalCalls: Set<String> = [
        "bool", "call", "callList", "contains", "double", "hasPrefix", "hasSuffix", "int", "object", "objects", "print", "protocolError",
        "setAccessibilityIdentifier", "string",
    ]

    // MARK: - Check

    /// What is wrong with the literals of every window.
    static func failures(in userInterface: URL, translations: Translations) throws -> [String] {
        try folders.flatMap { folder in
            let files = FileManager.default.enumerator(at: userInterface.appending(path: folder), includingPropertiesForKeys: nil)
            let sources = (files?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" && !technicalFiles.contains($0.lastPathComponent) }
            guard !sources.isEmpty else { return ["no sources in \(folder)"] }
            return try sources.sorted { $0.path < $1.path }.flatMap { file in
                try SourceText.all(in: String(contentsOf: file, encoding: .utf8)).compactMap { text in
                    problem(with: text, in: file.lastPathComponent, isMenu: folder == "Menu", translations)
                        .map { "\(file.lastPathComponent):\(text.line): \($0) \"\(text.text)\"" }
                }
            }
        }
    }

    private static func problem(with text: SourceText, in file: String, isMenu: Bool, _ translations: Translations) -> String? {
        guard !text.isKey, text.hasWord, !untranslated.contains(text.text) else { return nil }
        let places = Set([text.label, text.declaration, text.assigned].compactMap(\.self))
        guard places.isDisjoint(with: technicalPlaces) else { return nil }

        let call = text.calls.first ?? ""
        // VPhoneLocalization.menu translates the rows, and the menus' own check reads them.
        let isText = text.isSentence || !isMenu && text.isShownWord
        let isLocalized = localizingCalls.contains(call) || call == "String" && text.label == "localized"
        guard isLocalized || isText && !technicalCalls.contains(call.components(separatedBy: ".").last ?? "") else { return nil }
        guard translations.translate(text.text) else { return "no translation for" }
        guard isLocalized || translatingCalls.contains(call) || isMenu || !places.isDisjoint(with: translatedLater[file] ?? []) else {
            return "VPhoneLocalization does not get"
        }
        return nil
    }
}

// MARK: - Reading

private extension SourceText {
    /// Whether anything is left to read without the interpolated values.
    var hasWord: Bool {
        words.contains(/\p{L}{2}/)
    }

    /// The text without the values it is given.
    private var words: String {
        text.replacing(/%[\d.$]*(?:l*[dux]|f|@)/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// An identifier, a key, a symbol, an address or a signal, not a word.
    private var isName: Bool {
        !words.contains(" ") && words.contains(/_|\.\p{L}|\p{Ll}\p{Lu}|^SIG/)
    }

    /// A sentence, or a word with a capital letter.
    var isSentence: Bool {
        !isName && (words.contains(/^\p{Lu}/) || words.contains(/\p{L}{2}.* .*\p{L}/))
    }

    /// A word in a place that is shown.
    var isShownWord: Bool {
        guard !isName else { return false }
        let shown = ["help", "label", "message", "placeholder", "state", "status", "stringvalue", "subtitle", "text", "title", "tooltip"]
        return calls.contains { $0.hasSuffix("show") || $0.hasPrefix("VPhoneLabel") }
            || [declaration, assigned].contains { place in shown.contains { place?.lowercased().hasSuffix($0) == true } }
    }
}
