import Foundation

/// A run of text without spaces, taken apart: `"cn?` is a quotation mark, the word and a question
/// mark. Only the word is ever written out.
struct YapShorthandToken {
    let leading: Substring
    let core: String
    let trailing: Substring

    init(_ typed: String) {
        var start = typed.startIndex, end = typed.endIndex
        while start < end, Self.opens(typed[start]) { start = typed.index(after: start) }
        while end > start, Self.closes(typed[typed.index(before: end)]) { end = typed.index(before: end) }
        leading = typed[..<start]
        core = String(typed[start..<end])
        trailing = typed[end...]
    }

    func with(_ word: String) -> String { leading + word + trailing }

    /// Written as a word is: nothing in it but letters of English.
    var isPlainWord: Bool { !core.isEmpty && core.utf8.allSatisfy { ($0 | 0x20) >= 97 && ($0 | 0x20) <= 122 } }
    var hasVowel: Bool { core.utf8.contains { YapSkeletonIndex.isVowel($0 | 0x20) } }
    var isNumber: Bool { core.last?.isNumber == true && core.allSatisfy { $0.isNumber || ".,:/-$€£".contains($0) } }

    private static func opens(_ character: Character) -> Bool {
        YapTextClass.openingDelimiters.contains(character) || YapTextClass.isStraightOrCurlyQuote(character)
    }

    private static func closes(_ character: Character) -> Bool {
        YapTextClass.sentenceTerminators.contains(character) || YapTextClass.closingDelimiters.contains(character)
            || character == "," || character == ";" || character == ":"
    }
}
