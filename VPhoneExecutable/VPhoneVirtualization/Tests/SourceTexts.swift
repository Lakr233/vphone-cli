import Foundation

/// The string literals of a Swift file and what the code does with them, so
/// that a test can ask for a translation of everything a person reads.
struct SourceText {
    let line: Int
    /// The literal's text, with `%@` for every interpolated value.
    let text: String
    /// The calls around the literal, the nearest first, as they are written.
    let calls: [String]
    /// The label of the argument the literal belongs to.
    let label: String?
    /// The nearest property or function the literal is in.
    let declaration: String?
    /// What the line assigns to.
    let assigned: String?
    /// Whether the literal is a dictionary key, a subscript, a case's value or
    /// something a value is compared with.
    let isKey: Bool

    static func all(in source: String) -> [SourceText] {
        var scanner = Scanner(Array(source))
        scanner.scan()
        return scanner.found.sorted { $0.line < $1.line }
    }
}

// MARK: - Scanner

private struct Scanner {
    private enum Scope {
        case call(name: String, label: String?)
        case list
        case block(declaration: String?)
    }

    private let characters: [Character]
    private var index = 0
    private var line = 1
    private var scopes: [Scope] = []
    /// The words and signs of the statement so far, the newest last.
    private var tokens: [String] = []
    private var declaration: String?
    private var assigned: String?
    private(set) var found: [SourceText] = []

    init(_ characters: [Character]) {
        self.characters = characters
    }

    private func peek(_ offset: Int = 0) -> Character? {
        characters.indices.contains(index + offset) ? characters[index + offset] : nil
    }

    private mutating func advance() {
        if peek()?.isNewline == true { line += 1 }
        index += 1
    }

    /// Reads up to the parenthesis that ends an interpolated value, or to the end.
    mutating func scan(insideInterpolation: Bool = false) {
        let depth = scopes.count
        while let character = peek() {
            if insideInterpolation, character == ")", scopes.count == depth { return }
            switch character {
            case "/" where peek(1) == "/":
                while let next = peek(), !next.isNewline { _ = next; advance() }
            case "/" where peek(1) == "*":
                skipBlockComment()
            case "\"",
                 "#" where peek(1) == "\"":
                readLiteral()
            case "(":
                scopes.append(.call(name: calledName(), label: nil))
                tokens.append("(")
                advance()
            case "[":
                scopes.append(.list)
                tokens.append("[")
                advance()
            case "{":
                scopes.append(.block(declaration: declaration))
                declaration = nil
                assigned = nil
                tokens.append("{")
                advance()
            case ")", "]", "}":
                if scopes.count > depth || !insideInterpolation { _ = scopes.popLast() }
                tokens.append(String(character))
                advance()
            case ",":
                setLabel(nil)
                tokens.append(",")
                advance()
            case ":":
                if let word = tokens.last, isWord(word) { setLabel(word) }
                tokens.append(":")
                advance()
            case "=" where peek(1) != "=" && peek(-1).map({ "=!<>".contains($0) }) != true:
                assigned = tokens.last { isWord($0) }
                tokens.append("=")
                advance()
            case _ where character.isNewline:
                assigned = nil
                advance()
            case _ where character.isWhitespace:
                advance()
            case _ where character.isLetter || character == "_":
                readWord()
            default:
                tokens.append(String(character))
                advance()
            }
        }
    }

    // MARK: - Words

    private func isWord(_ token: String) -> Bool {
        token.first.map { $0.isLetter || $0 == "_" } == true
    }

    private mutating func readWord() {
        var word = ""
        while let character = peek(), character.isLetter || character.isNumber || character == "_" {
            word.append(character)
            advance()
        }
        if let previous = tokens.last, ["var", "func", "let"].contains(previous) {
            declaration = word
        }
        tokens.append(word)
    }

    /// `VPhoneLocalization.string` for `VPhoneLocalization.string(`.
    private func calledName() -> String {
        var name: [String] = []
        for token in tokens.reversed() {
            guard name.last.map(isWord) == true ? token == "." : isWord(token) || token == "." else { break }
            name.append(token)
        }
        return name.reversed().joined()
    }

    private mutating func setLabel(_ label: String?) {
        guard case let .call(name, _) = scopes.last else { return }
        scopes[scopes.count - 1] = .call(name: name, label: label)
    }

    private mutating func skipBlockComment() {
        var depth = 0
        while let character = peek() {
            if character == "/", peek(1) == "*" { depth += 1; advance() }
            if character == "*", peek(1) == "/" { depth -= 1; advance() }
            advance()
            if depth == 0 { return }
        }
    }

    // MARK: - Literals

    private mutating func readLiteral() {
        let start = line
        var hashes = 0
        while peek() == "#" { hashes += 1; advance() }
        let isMultiline = peek(1) == "\"" && peek(2) == "\""
        let quote = Array(repeating: Character("\""), count: isMultiline ? 3 : 1) + Array(repeating: "#", count: hashes)
        let escape = [Character("\\")] + Array(repeating: "#", count: hashes)
        for _ in 0 ..< (isMultiline ? 3 : 1) { advance() }

        // Values inside the literal are read with the literal's own surroundings.
        let before = tokens
        var text = ""
        while peek() != nil, !starts(with: quote) {
            guard starts(with: escape) else {
                peek().map { text.append($0) }
                advance()
                continue
            }
            for _ in escape { advance() }
            guard let character = peek() else { break }
            advance()
            switch character {
            case "(":
                scan(insideInterpolation: true)
                advance()
                text += "%@"
            case "n": text += "\n"
            case "t": text += "\t"
            case "u":
                var code = ""
                advance()
                while let digit = peek(), digit != "}" { code.append(digit); advance() }
                advance()
                UInt32(code, radix: 16).flatMap(Unicode.Scalar.init).map { text.unicodeScalars.append($0) }
            case _ where character.isNewline: break
            default: text.append(character)
            }
        }
        for _ in quote { advance() }
        tokens = before
        found.append(make(text, line: start))
        tokens.append("\"")
    }

    private func starts(with other: [Character]) -> Bool {
        other.indices.allSatisfy { peek($0) == other[$0] }
    }

    private func make(_ text: String, line: Int) -> SourceText {
        var calls: [String] = []
        var label: String?
        var enclosing: String?
        for scope in scopes.reversed() {
            switch scope {
            case let .call(name, argument):
                if calls.isEmpty { label = argument }
                calls.append(name)
            case let .block(name):
                enclosing = enclosing ?? name
            case .list: break
            }
        }
        // `case "a", "b":` and `case a = "a"`.
        var isKey = tokens.last { $0 != "\"" && $0 != "," } == "case" || tokens.suffix(3).first == "case" && tokens.last == "="
        isKey = isKey || [["=", "="], ["!", "="]].contains(Array(tokens.suffix(2)))
        if case .list = scopes.last {
            var next = index
            while next < characters.count, characters[next].isWhitespace { next += 1 }
            isKey = isKey || (next < characters.count && (characters[next] == ":" || characters[next] == "]" && tokens.last == "["))
        }
        return SourceText(
            line: line,
            text: text,
            calls: calls,
            label: label,
            declaration: enclosing ?? declaration,
            assigned: assigned,
            isKey: isKey,
        )
    }
}
