import CoreGraphics
import Foundation

/// The sentence under way in Blind Burst: what is in the field of it, letter by letter, and where
/// the finger was for each.
///
/// The letters go into the field as they are typed, so nothing is lost when the user presses Send in
/// the app. This follows them there. The field has the last word: what cannot be found in it any more
/// is let go of, and stays as it was typed.
public struct YapBurstSentence: Equatable, Sendable, YapRedactedDebugOutput {
    struct Unit: Equatable, Sendable {
        var character: Character
        /// Where the finger came down. `nil` for what was put there by something else.
        var point: CGPoint?
    }

    /// Longer than this it is no sentence, and what is typed on begins another.
    static let maximumUnits = 600

    private(set) var units: [Unit] = []

    public init() {}

    /// Exactly as it stands in the field, at the end of what is before the cursor.
    public var raw: String { String(units.map(\.character)) }
    public var isEmpty: Bool { units.isEmpty }
    /// There is a word in it to put right.
    public var hasLetters: Bool { units.contains { $0.character.isLetter } }

    /// The user ended it: ".", "?", "!" or a new line. A full stop inside a number or after "Dr" does not.
    public var isFinished: Bool {
        var rest = units[...]
        while let last = rest.last, last.character == " " { rest.removeLast() }
        guard let last = rest.last?.character else { return false }
        if last.isNewline { return true }
        guard YapTextClass.sentenceTerminators.contains(last) else { return false }
        guard last == "." else { return true }
        let word = String(rest.reversed().prefix { !$0.character.isWhitespace }.map(\.character).reversed())
        guard !YapAutoCapEvaluator.isNonTerminalPeriod(word[...]) else { return false }
        // With a space after it, it is a full stop. Without one it may yet be "3.5" or "e.g.".
        return rest.count < units.count || (word.count > 2 && word.dropLast().last?.isNumber == false)
    }

    public mutating func reset() { units = [] }

    /// - Parameters:
    ///   - text: what the key types.
    ///   - before: the text before the cursor, now that it is typed.
    public mutating func typed(_ text: String, at point: CGPoint?, before: String) {
        let expected = raw + text
        let tail = before.suffix(expected.count)
        if tail.count == expected.count, Self.folded(String(tail)) == Self.folded(expected) {
            // A capital, or a curly quote: the field's own.
            for (place, character) in tail.enumerated() where place < units.count { units[place].character = character }
            units += tail.suffix(text.count).map { Unit(character: $0, point: point) }
        } else if !refit(to: before) {
            units = []
        }
        if units.count > Self.maximumUnits { units = [] }
    }

    /// Delete, or anything else that took some of the end away.
    public mutating func shortened(before: String) {
        let raw = raw
        // The longest that is still there. All of it is when Delete took nothing.
        for count in stride(from: raw.count, to: 0, by: -1) where before.hasSuffix(raw.prefix(count)) {
            units.removeLast(units.count - count)
            return
        }
        units = []
    }

    /// The end is not what was typed: two spaces became a full stop, a space went before a comma, or
    /// a word was written out. What is before that is still ours.
    private mutating func refit(to before: String) -> Bool {
        var kept = units
        while let last = kept.last, last.character.isWhitespace { kept.removeLast() }
        let word = kept.reversed().prefix { !$0.character.isWhitespace }.count
        for dropped in word == kept.count ? [0] : [0, word] {
            let stem = kept.dropLast(dropped)
            guard !stem.isEmpty else { continue }
            let text = String(stem.map(\.character))
            // Only near the end: the same words may stand further back.
            let window = String(before.suffix(units.count + 80))
            guard let range = window.range(of: text, options: .backwards) else { continue }
            units = Array(stem) + window[range.upperBound...].map { Unit(character: $0, point: nil) }
            return true
        }
        return false
    }

    private static func folded(_ text: String) -> String {
        String(text.lowercased().map { character in
            switch character {
            case "’", "‘": return "'"
            case "“", "”": return "\""
            default: return character
            }
        })
    }

    public var redactedSummary: String { "YapBurstSentence(\(units.count) graphemes)" }
}
