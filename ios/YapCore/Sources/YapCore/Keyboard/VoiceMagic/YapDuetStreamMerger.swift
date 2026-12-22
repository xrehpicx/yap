import Foundation

/// A word the recognizer heard, and when. Times are system uptime, the clock touches are
/// stamped with, so words and taps can be put in order.
public struct YapTimedSpeechToken: Codable, Equatable, Sendable {
    public var text: String
    public var startUptime: TimeInterval
    public var endUptime: TimeInterval
    /// 0 to 1.
    public var confidence: Double
    /// What else it may have been, the likeliest first.
    public var alternates: [String]

    public init(
        text: String, startUptime: TimeInterval, endUptime: TimeInterval, confidence: Double = 1, alternates: [String] = []
    ) {
        self.text = text
        self.startUptime = startUptime
        self.endUptime = max(startUptime, endUptime)
        self.confidence = confidence
        self.alternates = alternates
    }
}

/// Something done on the keyboard while speaking.
public struct YapDuetTapEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// `,` `.` `?` or a line break.
        case punctuation(String)
        /// Typed text that goes in as it is: "GX-4417".
        case literalRun(String)
        /// The word being said gets a capital.
        case shiftCapitalize
        /// Takes back the last clause.
        case backspacePhrase
        /// The first letter of the name being said.
        case firstLetterHint(Character)
    }

    public var kind: Kind
    /// When it was tapped. For a literal run, when its first key was.
    public var uptime: TimeInterval

    public init(_ kind: Kind, at uptime: TimeInterval) {
        self.kind = kind
        self.uptime = uptime
    }
}

public struct YapDuetMergeResult: Equatable, Sendable {
    public struct Piece: Equatable, Sendable {
        public enum Source: Equatable, Sendable {
            case speech(YapTimedSpeechToken)
            case punctuation
            case literal
        }

        public var text: String
        public var source: Source
    }

    public var pieces: [Piece]
    /// The pieces with the spaces between them.
    public var text: String
    /// Capitals and first letters with no word near them in time. While words are still
    /// coming in, pass them again with the next ones.
    public var unresolvedEvents: [YapDuetTapEvent]

    /// The words that are left, as they now read: what `YapLastDictationEvidence` is made of.
    public var spokenTokens: [YapTimedSpeechToken] {
        pieces.compactMap { piece in
            guard case .speech(let token) = piece.source else { return nil }
            return token
        }
    }
}

/// Duet: typing and speaking at once, put together by when each happened.
///
/// The same words and taps always give the same text, in whatever order they are passed. It
/// keeps nothing between calls, so a live preview merges everything again as words arrive.
public struct YapDuetStreamMerger: Sendable {
    public static let defaultToleranceWindow: TimeInterval = 0.35

    /// How late a tap may be for the end of a word it was meant for, and how far from a word a
    /// capital or a first letter may be.
    public var toleranceWindow: TimeInterval
    /// A silence this long ends a clause, for `backspacePhrase`.
    public var clausePause: TimeInterval

    private let lexicon: YapPhoneticLexicon

    /// - Parameter lexiconNames: contacts, `UILexicon` entries and Yap's vocabulary, for the
    ///   first letter hint. Their sounds are worked out here, so keep the merger.
    public init(
        lexiconNames: [String] = [],
        toleranceWindow: TimeInterval = YapDuetStreamMerger.defaultToleranceWindow,
        clausePause: TimeInterval = 0.7
    ) {
        self.init(lexicon: YapPhoneticLexicon(lexiconNames), toleranceWindow: toleranceWindow, clausePause: clausePause)
    }

    public init(
        lexicon: YapPhoneticLexicon,
        toleranceWindow: TimeInterval = YapDuetStreamMerger.defaultToleranceWindow,
        clausePause: TimeInterval = 0.7
    ) {
        self.lexicon = lexicon
        self.toleranceWindow = max(toleranceWindow, 0)
        self.clausePause = clausePause
    }

    public func merge(tokens: [YapTimedSpeechToken], events: [YapDuetTapEvent]) -> YapDuetMergeResult {
        var words = Self.withoutRepeats(tokens
            .filter { token in token.text.contains { !$0.isWhitespace } }
            .enumerated()
            .sorted { ($0.element.startUptime, $0.offset) < ($1.element.startUptime, $1.offset) }
            .map(\.element))
        let taps = Self.withoutRepeats(events.enumerated()
            .sorted { ($0.element.uptime, $0.offset) < ($1.element.uptime, $1.offset) }
            .map(\.element))

        // What changes a word goes first, a first letter before a capital.
        var unresolved: [YapDuetTapEvent] = []
        var capitalized = Set<Int>()
        var placed: [Int: [YapDuetTapEvent]] = [:]
        for tap in taps {
            switch tap.kind {
            case .firstLetterHint(let letter):
                let near = wordsNear(tap.uptime, in: words)
                if near.isEmpty { unresolved.append(tap) }
                for index in near {
                    guard let name = name(for: words[index], startingWith: letter) else { continue }
                    words[index] = name
                    break
                }
            case .shiftCapitalize:
                if let index = wordsNear(tap.uptime, in: words).first {
                    capitalized.insert(index)
                } else {
                    unresolved.append(tap)
                }
            case .punctuation, .literalRun, .backspacePhrase:
                placed[boundary(at: tap.uptime, in: words), default: []].append(tap)
            }
        }

        var assembly = Assembly(clausePause: clausePause)
        for index in 0...words.count {
            for tap in placed[index] ?? [] { assembly.add(tap) }
            if index < words.count { assembly.add(words[index], isCapitalized: capitalized.contains(index)) }
        }
        return YapDuetMergeResult(pieces: assembly.pieces, text: Self.text(of: assembly.pieces), unresolvedEvents: unresolved)
    }

    // MARK: Repeats

    /// The same thing this close together is one thing delivered twice. No finger and no voice
    /// repeats itself so fast.
    static let repeatTolerance: TimeInterval = 0.01

    /// - Parameter taps: in order of time.
    private static func withoutRepeats(_ taps: [YapDuetTapEvent]) -> [YapDuetTapEvent] {
        var kept: [YapDuetTapEvent] = []
        for tap in taps {
            let isRepeat = kept.reversed()
                .prefix { tap.uptime - $0.uptime <= repeatTolerance }
                .contains { $0.kind == tap.kind }
            if !isRepeat { kept.append(tap) }
        }
        return kept
    }

    /// A word heard twice over the same stretch of time is kept once, as the recognizer was
    /// surest of it. One said twice has two times, and both stay.
    ///
    /// - Parameter words: in order of time.
    private static func withoutRepeats(_ words: [YapTimedSpeechToken]) -> [YapTimedSpeechToken] {
        var kept: [(token: YapTimedSpeechToken, sound: String)] = []
        for word in words {
            let sound = sound(of: word)
            var index = kept.count - 1
            while index >= 0, word.startUptime - kept[index].token.startUptime <= repeatTolerance {
                if kept[index].sound == sound, abs(word.endUptime - kept[index].token.endUptime) <= repeatTolerance { break }
                index -= 1
            }
            guard index >= 0, word.startUptime - kept[index].token.startUptime <= repeatTolerance else {
                kept.append((word, sound))
                continue
            }
            let earlier = kept[index].token
            // The text settles a tie, so that the order they came in does not.
            let isSurer = (word.confidence, word.text.count, word.text) > (earlier.confidence, earlier.text.count, earlier.text)
            let (surer, other) = isSurer ? (word, earlier) : (earlier, word)
            kept[index].token.text = surer.text
            kept[index].token.confidence = surer.confidence
            kept[index].token.alternates = surer.alternates + other.alternates.filter { !surer.alternates.contains($0) }
        }
        return kept.map(\.token)
    }

    /// The word without its capitals and punctuation, or the mark when it is only that.
    private static func sound(of token: YapTimedSpeechToken) -> String {
        let words = YapVoiceMagicText.words(in: token.text)
        return words.isEmpty
            ? token.text.trimmingCharacters(in: .whitespacesAndNewlines) : words.map(\.normalized).joined(separator: " ")
    }

    // MARK: Time

    /// The number of words that come before a tap.
    ///
    /// Between two words that is plain. A tap during a word is a late one for the word before
    /// it if this one had only just begun, and an early one for this word otherwise.
    private func boundary(at uptime: TimeInterval, in words: [YapTimedSpeechToken]) -> Int {
        let begun = words.lastIndex { $0.startUptime <= uptime }.map { $0 + 1 } ?? 0
        guard begun > 0 else { return 0 }
        let word = words[begun - 1]
        guard uptime < word.endUptime else { return begun }
        let sinceStart = uptime - word.startUptime
        return sinceStart <= toleranceWindow && sinceStart < word.endUptime - uptime ? begun - 1 : begun
    }

    /// The words being said at a time, or within the tolerance of it, the nearest first.
    private func wordsNear(_ uptime: TimeInterval, in words: [YapTimedSpeechToken]) -> [Int] {
        var near: [(index: Int, distance: TimeInterval)] = []
        for (index, word) in words.enumerated() {
            let distance = max(word.startUptime - uptime, uptime - word.endUptime, 0)
            if distance <= toleranceWindow { near.append((index, distance)) }
        }
        // As near to two, the later: a key is pressed for what is about to be said.
        return near.sorted { $0.distance != $1.distance ? $0.distance < $1.distance : $0.index > $1.index }.map(\.index)
    }

    // MARK: First Letter

    /// A name must sound this much like the word. More when the word starts with the letter
    /// already, and so may well be right as it is.
    static let nameScore = 0.74
    static let nameScoreForSameLetter = 0.88

    private func name(for token: YapTimedSpeechToken, startingWith letter: Character) -> YapTimedSpeechToken? {
        let found = YapVoiceMagicText.words(in: token.text)
        guard found.count == 1, let word = found.first, let initial = YapVoiceMagicText.fold(String(letter)).first else { return nil }
        let (stem, possessive) = YapVoiceMagicText.splittingPossessive(word.core)
        let startsWithLetter = YapVoiceMagicText.fold(stem).first == initial

        var best: (text: String, score: Double)?
        for heard in [stem] + token.alternates.prefix(5) {
            let isAlternate = heard != stem
            // A second guess is worth less than the first.
            guard let match = lexicon.matches(
                for: heard, startingWith: initial,
                minimumScore: startsWithLetter ? Self.nameScoreForSameLetter : Self.nameScore, limit: 1
            ).first else { continue }
            let score = match.score - (isAlternate ? 0.05 : 0)
            if score > (best?.score ?? 0) { best = (match.name, score) }
        }
        guard let name = best?.text, name != stem else { return nil }

        var renamed = token
        let characters = Array(token.text)
        renamed.text = String(characters[..<word.start]) + name + possessive + String(characters[word.end...])
        renamed.alternates = [word.core] + token.alternates.filter { $0 != name && $0 != word.core }
        return renamed
    }

    // MARK: Putting It Together

    private struct Assembly {
        typealias Piece = YapDuetMergeResult.Piece

        let clausePause: TimeInterval
        var pieces: [Piece] = []
        /// A sentence was ended with a tap, or its first words were taken back.
        private var startsSentence = false

        init(clausePause: TimeInterval) {
            self.clausePause = clausePause
        }

        mutating func add(_ token: YapTimedSpeechToken, isCapitalized: Bool) {
            var token = token
            token.text = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isCapitalized || startsSentence { token.text = Self.capitalizingWord(token.text) }
            startsSentence = false
            pieces.append(Piece(text: token.text, source: .speech(token)))
        }

        mutating func add(_ tap: YapDuetTapEvent) {
            switch tap.kind {
            case .punctuation(let mark):
                // Spaces are put in where they belong.
                let mark = mark.contains(where: \.isNewline) ? mark : mark.trimmingCharacters(in: .whitespaces)
                guard !mark.isEmpty else { return }
                // The recognizer's own guess at the same place gives way.
                if case .speech(var token)? = pieces.last?.source, mark.allSatisfy({ Self.marks.contains($0) || $0.isNewline }) {
                    while let last = token.text.last, Self.marks.contains(last), !mark.contains(where: \.isNewline) {
                        token.text.removeLast()
                    }
                    if token.text.isEmpty {
                        pieces.removeLast()
                    } else {
                        pieces[pieces.count - 1] = Piece(text: token.text, source: .speech(token))
                    }
                }
                pieces.append(Piece(text: mark, source: .punctuation))
                startsSentence = mark.contains { YapTextClass.sentenceTerminators.contains($0) || $0.isNewline }
            case .literalRun(let run):
                guard !run.isEmpty else { return }
                pieces.append(Piece(text: run, source: .literal))
                startsSentence = false
            case .backspacePhrase:
                dropClause()
            case .shiftCapitalize, .firstLetterHint:
                break
            }
        }

        /// Takes back everything since the last clause ended: words, and what was typed among
        /// them. A mark at the very end goes with the clause it ended.
        private mutating func dropClause() {
            while pieces.last?.source == .punctuation { pieces.removeLast() }
            var first: Piece?
            var next: YapTimedSpeechToken?
            while let last = pieces.last {
                if last.source == .punctuation { break }
                if first != nil, let mark = last.text.last, Self.marks.contains(mark), last.source != .literal { break }
                if case .speech(let token) = last.source {
                    if let next, next.startUptime - token.endUptime >= clausePause { break }
                    next = token
                }
                first = last
                pieces.removeLast()
            }
            guard let first else { return }
            let isAtStart = pieces.last.map { piece in
                piece.source != .literal && (piece.text.last.map { YapTextClass.sentenceTerminators.contains($0) || $0.isNewline } ?? false)
            } ?? true
            startsSentence = isAtStart && first.text.first(where: \.isLetter)?.isUppercase == true
        }

        static let marks: Set<Character> = [",", ".", "?", "!", ";", ":", "…"]

        static func capitalizingWord(_ text: String) -> String {
            guard let index = text.firstIndex(where: { $0.isLetter || $0.isNumber }) else { return text }
            return String(text[..<index]) + YapVoiceMagicText.capitalizingFirst(String(text[index...]))
        }
    }

    // MARK: Spaces

    private static let closing: Set<Character> = [",", ".", "?", "!", ";", ":", "…", ")", "]", "}", "”", "’", "»", "%"]
    private static let opening: Set<Character> = ["(", "[", "{", "“", "‘", "«", "¿", "¡", "#", "@", "$", "€", "£", "₹"]
    private static let joining: Set<Character> = ["-", "–", "—", "/", "'", "_", "\\"]

    private static func text(of pieces: [YapDuetMergeResult.Piece]) -> String {
        var text = ""
        var joinsNext = true
        var isQuoteOpen = false
        for piece in pieces {
            var joinsPrevious = false
            var joinsFollowing = false
            if piece.source == .punctuation, let first = piece.text.first, let last = piece.text.last {
                if piece.text == "\"" {
                    joinsPrevious = isQuoteOpen
                    joinsFollowing = !isQuoteOpen
                    isQuoteOpen.toggle()
                } else {
                    joinsPrevious = closing.contains(first) || joining.contains(first) || first.isNewline
                    joinsFollowing = opening.contains(last) || joining.contains(last) || last.isNewline
                }
            } else if piece.source != .literal, let first = piece.text.first, let last = piece.text.last,
                      closing.contains(first), !YapVoiceMagicText.hasWords(piece.text), closing.contains(last) {
                // The recognizer gave a mark a token of its own.
                joinsPrevious = true
            }
            if !joinsNext, !joinsPrevious { text += " " }
            text += piece.text
            joinsNext = joinsFollowing
        }
        return text
    }
}
