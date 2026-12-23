import Foundation

/// A word that may not be what was meant, for the Lens to mark.
public struct YapFaultLineCandidate: Equatable, Sendable, YapRedactedDebugOutput {
    public enum Reason: String, Sendable {
        /// Autocorrect changed it, or had something else in mind and left it.
        case autocorrect
        /// It was swiped, and the swipe could have been another word.
        case glide
        /// It was typed out of step with the words round it.
        case offRhythm
        /// It was written out from something shorter.
        case shorthand
        /// It was typed without looking.
        case burst
        /// It was heard, or read off lips.
        case heard
    }

    public static let maximumAlternates = 3

    public var word: String
    /// Where it is in the text the Lens has, when that is known. Otherwise it is looked for.
    public var range: Range<Int>?
    public var reason: Reason
    /// What it could have been, likeliest first.
    public private(set) var alternates: [String]

    public init(word: String, range: Range<Int>? = nil, reason: Reason, alternates: [String] = []) {
        self.word = word
        self.range = range
        self.reason = reason
        var kept: [String] = []
        for other in alternates where !other.isEmpty && other != word && !kept.contains(other) { kept.append(other) }
        self.alternates = Array(kept.prefix(Self.maximumAlternates))
    }

    public var redactedSummary: String {
        "YapFaultLineCandidate(\(reason.rawValue), \(word.count) graphemes, \(alternates.count) alternates)"
    }
}

/// The doubtful words typed since the field was entered. In memory only, and never those of a
/// private field: whoever keeps one says when to `forget()`.
public struct YapFaultLineLedger: Equatable, Sendable, YapRedactedDebugOutput {
    public static let capacity = 24

    /// Oldest first.
    public private(set) var candidates: [YapFaultLineCandidate] = []

    // How long the thumbs usually take from letter to letter, and what this word was like.
    private var typicalGap: TimeInterval = 0
    private var gapCount = 0
    private var lastLetterAt: TimeInterval?
    private var letters = 0
    private var longestGap: TimeInterval = 0

    static let gapsBeforeJudging = 12
    static let shortestHesitation: TimeInterval = 0.45
    static let hesitationFactor = 3.0
    /// Longer than this the user was doing something else.
    static let longestHesitation: TimeInterval = 2.5

    public init() {}

    public mutating func note(_ candidate: YapFaultLineCandidate) {
        guard !candidate.word.isEmpty else { return }
        if let last = candidates.last, last.word == candidate.word, candidate.alternates.isEmpty || last == candidate { return }
        candidates.append(candidate)
        if candidates.count > Self.capacity { candidates.removeFirst(candidates.count - Self.capacity) }
    }

    /// The word was put right, or taken out.
    public mutating func resolve(word: String) {
        guard let index = candidates.lastIndex(where: { $0.word == word }) else { return }
        candidates.remove(at: index)
    }

    public mutating func letterTyped(at now: TimeInterval) {
        defer {
            lastLetterAt = now
            letters += 1
        }
        guard letters > 0, let lastLetterAt, now > lastLetterAt else { return }
        let gap = now - lastLetterAt
        longestGap = max(longestGap, gap)
        guard gap < 1 else { return }
        gapCount += 1
        typicalGap += (gap - typicalGap) / Double(min(gapCount, 40))
    }

    /// A word that was typed letter by letter is done.
    public mutating func wordFinished(_ word: String) {
        let hesitated = letters >= 4 && gapCount >= Self.gapsBeforeJudging
            && longestGap > max(Self.shortestHesitation, typicalGap * Self.hesitationFactor)
            && longestGap < Self.longestHesitation
        startWord()
        if hesitated { note(YapFaultLineCandidate(word: word, reason: .offRhythm)) }
    }

    /// What comes next begins a word: letters before it are not counted with it.
    public mutating func startWord() {
        letters = 0
        longestGap = 0
        lastLetterAt = nil
    }

    public mutating func forget() { self = YapFaultLineLedger() }

    var heldText: [String] { candidates.flatMap { [$0.word] + $0.alternates } }

    public var redactedSummary: String { "YapFaultLineLedger(\(candidates.count) words)" }
}
