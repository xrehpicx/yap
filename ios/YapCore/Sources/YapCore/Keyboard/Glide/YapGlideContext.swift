import Foundation

/// What a word tends to be followed by, for telling apart words a swipe fits equally well:
/// after "looking" a path between "for" and "fir" is "for".
///
/// The language's own habits, counted once in a public collection of sentences. Nothing
/// here is learned from the user: that is `YapPersonalKeyboardModel`.
enum YapGlideContext {
    /// How much likelier than usual a word that `YapNextWordTable` predicts is taken to be.
    static let predictedWeight = YapGlideDecoder.followerBonus / YapGlideDecoder.Weight.context

    /// The words that `previous` makes likelier, lowercased, and by how much: the natural
    /// logarithm of how many times likelier each is than anywhere else, from 1 to 6.
    static func followers(of previous: String?) -> [String: Double] {
        guard let previous, !previous.isEmpty else { return [:] }
        let previousKey = key(previous)
        var found: [String: Double] = [:]
        for word in YapNextWordTable.predictions(after: previous) { found[key(word)] = predictedWeight }
        for piece in (table[previousKey] ?? "").utf8.split(separator: UInt8(ascii: " ")) {
            guard let digit = piece.last, digit >= UInt8(ascii: "1"), digit <= UInt8(ascii: "6"),
                  let word = String(piece.dropLast())
            else { continue }
            found[word] = max(found[word] ?? 0, Double(digit - UInt8(ascii: "0")))
        }
        return found
    }

    static func key(_ word: String) -> String {
        YapKeyboardEditDistance.normalized(word)
    }

    /// Each word with the rest of its line, which stays where it is in the binary until
    /// it is asked for: under 100 KB, made the first time a word is swiped after another.
    private static let table: [String: Substring] = {
        var table: [String: Substring] = [:]
        table.reserveCapacity(YapGlideContextPairs.wordCount)
        for line in YapGlideContextPairs.source.split(separator: "\n") {
            guard let space = line.utf8.firstIndex(of: UInt8(ascii: " ")) else { continue }
            table[String(line[..<space])] = line[line.utf8.index(after: space)...]
        }
        return table
    }()
}
