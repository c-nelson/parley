import Foundation

/// How a spoken reply to a permission prompt is read. Transcripts are messy:
/// "Approve it.", "Deny. Deny.", and the tail of Parley's own "Approve or
/// deny?" caught by the microphone. So match keywords, not whole phrases,
/// and resolve anything ambiguous to "ask again" — never to approve.
enum SpokenAnswer: Equatable {
    case approve, deny

    static let approveWords: Set<String> = ["approve", "approved", "approving"]
    static let denyWords: Set<String> = ["deny", "denied", "no", "reject", "rejected", "cancel", "decline", "declined"]
    /// Words that turn "approve" into its opposite ("don't approve").
    static let negations: Set<String> = ["dont", "not", "never", "nope"]
    /// Parley's own question, if the mic picked it up.
    static let echoes = ["say approve or deny", "approve or deny"]

    /// Lowercase, punctuation (apostrophes included) stripped, whitespace
    /// collapsed.
    static func normalize(_ text: String) -> String {
        let scalars = text.lowercased().unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0) && !CharacterSet.symbols.contains($0)
        }
        return String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// approve only when an approve word is present and nothing denies or
    /// negates it; deny when only deny words are present; otherwise nil.
    static func classify(_ transcript: String) -> SpokenAnswer? {
        var text = " " + normalize(transcript) + " "
        for echo in echoes {
            text = text.replacingOccurrences(of: " \(echo) ", with: " ")
        }
        let words = Set(text.split(separator: " ").map(String.init))
        let approves = !words.isDisjoint(with: approveWords)
        let denies = !words.isDisjoint(with: denyWords)
        if approves, !denies, words.isDisjoint(with: negations) { return .approve }
        if denies, !approves { return .deny }
        return nil
    }
}
