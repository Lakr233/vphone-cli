import Foundation

extension String {
    /// Sentences one after another, with the space between them that the
    /// language has: Chinese and Japanese have none.
    init(sentences: [String]) {
        self = sentences.dropFirst().reduce(sentences.first ?? "") { String(localized: "\($0) \($1)") }
    }
}
