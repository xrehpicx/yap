import Foundation

/// How much text fits in what Apple's on-device model can take in at once.
///
/// On iOS 26 that is 4,096 tokens for the instructions, the question, everything a tool hands back
/// and the answer together, and a request that does not fit fails. iOS 26.4 can count tokens; this
/// is for every version, and counts high.
public enum YapModelBudget {
    public static let contextSize = 4_096

    /// About three bytes a token. English is nearer four, and a Chinese character, which is three
    /// bytes, is about one.
    public static func tokens(in text: String) -> Int {
        (text.utf8.count + 2) / 3
    }

    /// The beginning of `text`, cut between words where there are any, at most `limit` tokens long.
    public static func clipped(_ text: String, toTokens limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard tokens(in: text) > limit else { return text }
        // Room for the "…", which is a token itself.
        let room = max(0, (limit - 1) * 3)
        var used = 0
        var end = text.startIndex
        var wordEnd: String.Index?
        for index in text.indices {
            let character = text[index]
            let bytes = String(character).utf8.count
            guard used + bytes <= room else { break }
            if character.isWhitespace { wordEnd = index }
            used += bytes
            end = text.index(after: index)
        }
        if end == text.startIndex { return "" }
        // One very long word is cut where it is.
        let cut = wordEnd.flatMap { text.distance(from: $0, to: end) < 40 ? $0 : nil } ?? end
        return text[..<cut].trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}
