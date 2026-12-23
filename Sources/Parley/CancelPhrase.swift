import Foundation

/// A transcript that is only a cancel phrase, or that ends in one, thrown
/// away before anything is sent. Whole-transcript matches are conservative
/// like `SpokenAnswer` (repetitions allowed: "cancel cancel"); a trailing
/// phrase discards the take, so a mid-thought correction ("delete the file,
/// scratch that") never reaches the agent. A phrase mid-sentence still
/// sends ("never mind, just do it").
enum CancelPhrase {
    static let phrases: [[String]] = [
        ["cancel"], ["scratch", "that"], ["start", "over"], ["never", "mind"], ["forget", "it"],
    ]

    /// Lowercase, punctuation (apostrophes included) stripped, whitespace
    /// collapsed — the same shape as `SpokenAnswer.normalize`.
    static func normalize(_ text: String) -> String {
        let scalars = text.lowercased().unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0) && !CharacterSet.symbols.contains($0)
        }
        return String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func isCancel(_ transcript: String) -> Bool {
        let words = normalize(transcript).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return false }
        // Trailing phrase: the take ends in a cancel phrase.
        if phrases.contains(where: { words.count >= $0.count && Array(words.suffix($0.count)) == $0 }) {
            return true
        }
        // Whole transcript made only of cancel phrases.
        var index = 0
        while index < words.count {
            guard let phrase = phrases.first(where: { $0.first == words[index] }),
                Array(words[index..<min(index + phrase.count, words.count)]) == phrase
            else { return false }
            index += phrase.count
        }
        return true
    }
}