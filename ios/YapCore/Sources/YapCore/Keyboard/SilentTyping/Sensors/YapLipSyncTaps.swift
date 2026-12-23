import Foundation

// Lip Sync Taps: tapping the first letter of each word while mouthing it. Many words look the same on
// the lips, and few of those begin with the same letter.

/// The letters tapped for the line that is being mouthed.
public struct YapLipSyncTaps: Equatable, Sendable, YapRedactedDebugOutput {
    /// `YapLipPhraseBank` has no line that is longer.
    public static let maximumLetters = YapLipPhraseBank.maximumWords
    /// A finger is quicker than a mouth: what was tapped this shortly before a line began is its own.
    static let headStart: TimeInterval = 1.2

    private struct Tap: Equatable, Sendable {
        var letter: Character
        var at: TimeInterval
    }

    private var taps: [Tap] = []

    public init() {}

    public var initials: String { String(taps.map(\.letter)) }
    public var isEmpty: Bool { taps.isEmpty }

    public mutating func tap(_ letter: Character, at now: TimeInterval) {
        guard letter.isASCII, letter.isLetter, taps.count < Self.maximumLetters else { return }
        taps.append(Tap(letter: Character(letter.lowercased()), at: now))
    }

    public mutating func delete() { _ = taps.popLast() }
    public mutating func clear() { taps = [] }

    /// The mouth began to move. What was tapped for the line before goes.
    public mutating func lineBegan(at now: TimeInterval) {
        taps.removeAll { $0.at < now - Self.headStart }
    }

    public var redactedSummary: String { "YapLipSyncTaps(\(taps.count) letters)" }

    // MARK: Which lines they leave

    /// The candidates that begin their words as was tapped, the likeliest first.
    ///
    /// The closest there are to the taps, and a slip of one letter does not cost the line. When none
    /// is anywhere near, the taps were about a line that is not known, and the lips decide alone.
    public static func constrain(_ candidates: [YapLipCandidate], to initials: String, limit: Int = 3) -> [YapLipCandidate] {
        let tapped = Array(initials.lowercased())
        guard !tapped.isEmpty else { return Array(candidates.prefix(max(limit, 0))) }
        let costs = candidates.map { cost(of: Self.initials(of: $0.text), tapped: tapped) }
        guard let best = costs.min(), best <= max(1, Double(tapped.count) * 0.4) else {
            return Array(candidates.prefix(max(limit, 0)))
        }
        var kept = zip(candidates, costs).filter { $0.1 <= best + 0.3 }.map(\.0)
        // Their share among those that are left, and less of it when a letter was off.
        let total = kept.reduce(0) { $0 + $1.confidence }
        let trust = exp(-0.4 * best)
        for index in kept.indices {
            let share = total > 0 ? kept[index].confidence / total : 1 / Double(kept.count)
            kept[index].confidence = max(share * trust, kept[index].confidence)
        }
        return Array(kept.sorted { ($1.confidence, $0.distance) < ($0.confidence, $1.distance) }.prefix(max(limit, 0)))
    }

    static func initials(of phrase: String) -> [Character] {
        YapLipLexicon.words(in: phrase).compactMap(\.first)
    }

    /// Letters put in, left out and mistaken. Words at the end that no letter was tapped for yet
    /// cost next to nothing.
    static func cost(of initials: [Character], tapped: [Character]) -> Double {
        let left = 0.6, trailing = 0.2, extra = 1.0, wrong = 1.0
        var row = (0...initials.count).map { Double($0) * left }
        for (index, letter) in tapped.enumerated() {
            var next = [Double(index + 1) * extra]
            for (place, initial) in initials.enumerated() {
                next.append(min(row[place] + (letter == initial ? 0 : wrong), row[place + 1] + extra, next[place] + left))
            }
            row = next
        }
        return row.enumerated().map { $1 + Double(initials.count - $0) * trailing }.min() ?? .infinity
    }
}
