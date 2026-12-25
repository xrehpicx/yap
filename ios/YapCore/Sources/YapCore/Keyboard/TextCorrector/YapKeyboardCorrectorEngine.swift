import Foundation

// MARK: - Injected sources

/// The spell checker the corrector asks. The extension plugs the system text checker in
/// here; tests use a fixed dictionary so every result is deterministic.
public protocol YapSpellChecking {
    func isMisspelled(_ word: String, language: String) -> Bool
    /// Likely intended words, most likely first.
    func guesses(forWord word: String, language: String) -> [String]
    /// Words that begin with `partial`, most likely first.
    func completions(forPartialWord partial: String, language: String) -> [String]
}

/// One `UILexicon` entry: a contact name, or a text replacement and what it expands to.
public struct YapSupplementaryLexiconEntry: Equatable, Hashable, Sendable {
    public var userInput: String
    public var documentText: String

    public init(userInput: String, documentText: String) {
        self.userInput = userInput
        self.documentText = documentText
    }
}

// MARK: - QuickType bar

/// One candidate in the QuickType bar.
public struct YapQuickTypeCandidate: Equatable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        /// What was typed, kept exactly as it is.
        case verbatim
        /// The word an automatic replacement took the place of.
        case undo
        case correction
        case completion
        case contraction
        case textReplacement
        case learnedTerm
        case nextWord
        /// A word a swipe could have been. The one that went in is marked
        /// `willAutoApply`; a tap on another puts it in that one's place.
        case glide
        /// The Undo pill after a swipe left from Delete: `text` is everything the swipe
        /// took out, and a tap puts it back.
        case restoreDeleted
        /// A word suggestion that replaces the currently selected word in place.
        case selectionReplacement
    }

    /// What tapping the candidate puts in the text.
    public var text: String
    /// What the bar shows. The verbatim candidate is shown in quotation marks.
    public var displayText: String
    public var kind: Kind
    /// Space or punctuation will apply this candidate. The bar highlights it.
    public var willAutoApply: Bool

    public init(text: String, displayText: String? = nil, kind: Kind, willAutoApply: Bool = false) {
        self.text = text
        self.displayText = displayText ?? text
        self.kind = kind
        self.willAutoApply = willAutoApply
    }
}

/// The three slots of the QuickType bar (spec section 3.6.1).
public struct YapQuickTypeBarState: Equatable, Sendable {
    /// Always three: verbatim or undo, the top candidate, the second candidate or next word.
    public var slots: [YapQuickTypeCandidate?]
    /// Predictions are not allowed in this field. The bar shows Yap's own controls instead.
    public var isSuppressed: Bool

    public init(
        verbatim: YapQuickTypeCandidate? = nil,
        primary: YapQuickTypeCandidate? = nil,
        secondary: YapQuickTypeCandidate? = nil,
        isSuppressed: Bool = false
    ) {
        slots = [verbatim, primary, secondary]
        self.isSuppressed = isSuppressed
    }

    /// Slot 0: the typed token, or the word to restore.
    public var verbatim: YapQuickTypeCandidate? { slots[0] }
    /// Slot 1: the best correction or completion.
    public var primary: YapQuickTypeCandidate? { slots[1] }
    /// Slot 2: the second candidate, or a next-word prediction.
    public var secondary: YapQuickTypeCandidate? { slots[2] }

    public var isEmpty: Bool {
        slots.allSatisfy { $0 == nil }
    }

    /// A bar the typing engine put up by itself, not one worked out from the text: a
    /// swiped word's alternates, or the Undo pill after a Delete swipe.
    public var isPinned: Bool {
        slots.contains { $0?.kind == .glide || $0?.kind == .restoreDeleted }
    }

    /// The Undo pill, when that is what the bar is showing.
    public var restoreCandidate: YapQuickTypeCandidate? {
        slots.compactMap { $0 }.first { $0.kind == .restoreDeleted }
    }

    /// True when the bar is offering word-replacement suggestions for a selected word.
    public var isSelectionSuggestions: Bool {
        slots.contains { $0?.kind == .selectionReplacement }
    }

    public static let empty = YapQuickTypeBarState()
    public static let suppressed = YapQuickTypeBarState(isSuppressed: true)
}

/// What the accessory bar above the keys shows: QuickType, or Yap's own controls.
///
/// Yap's Voice, Catch-Up and Snippets controls take the bar over only while they have
/// something to show, or where there is nothing to predict (spec section 3.6.1).
public enum YapAccessoryBarContent: Equatable, Sendable {
    /// What Yap's own surfaces are doing.
    public enum Activity: String, Sendable {
        case idle
        /// Recording a dictation.
        case capturing
        /// Waiting for a transcript or a result.
        case pending
        /// Showing a result the user has not dismissed.
        case result
    }

    public enum Reason: String, Sendable {
        case capturing
        case pending
        case result
        /// A secure or restricted field: nothing is predicted and nothing typed is read.
        case privacyRestricted
        /// Predictions are allowed here but there are none to show.
        case noPredictions
    }

    /// The three QuickType slots, with a compact Yap toggle at the edge of the bar.
    case quickType(YapQuickTypeBarState)
    /// Yap's controls across the whole bar.
    case yapControls(Reason)

    /// Decides what the bar shows. Capture comes first, then a pending request, then a
    /// result; after those a field that allows no predictions, and an empty bar.
    public static func resolve(
        activity: Activity,
        quickType: YapQuickTypeBarState,
        policy: YapKeyboardPrivacyPolicy
    ) -> YapAccessoryBarContent {
        switch activity {
        case .capturing: return .yapControls(.capturing)
        case .pending: return .yapControls(.pending)
        case .result: return .yapControls(.result)
        case .idle: break
        }
        if policy.isRestricted { return .yapControls(.privacyRestricted) }
        if !policy.allowsPredictions || quickType.isSuppressed || quickType.isEmpty {
            return .yapControls(.noPredictions)
        }
        return .quickType(quickType)
    }

    /// The compact Yap toggle stays at the edge of the bar while QuickType has the rest.
    public var showsCompactYapToggle: Bool {
        if case .quickType = self { return true }
        return false
    }
}

// MARK: - Correction inputs and outputs

/// The run of letters and apostrophes that ends at the cursor.
public struct YapTypedToken: Equatable, Sendable {
    public var text: String
    /// Everything before the token.
    public var prefix: String

    public var precedingCharacter: Character? { prefix.last }
}

/// What the corrector needs to know about the moment a word is finished or a bar is drawn.
public struct YapCorrectorContext: Sendable {
    /// The effective text before the cursor.
    public var contextBefore: String
    /// The first character of `contextBefore` is the first character of the field.
    public var startsAtFieldStart: Bool
    public var isCapsLockActive: Bool
    /// Contractions are written with `’` rather than `'`.
    public var prefersCurlyApostrophe: Bool
    public var traits: YapTextFieldTraits
    public var policy: YapKeyboardPrivacyPolicy
    /// The automatic replacement the next Backspace would take back, if any.
    public var pendingUndo: LastAutoReplacement?
    /// The text currently selected in the field, when any.
    public var selectedText: String?

    public init(
        contextBefore: String,
        startsAtFieldStart: Bool = false,
        isCapsLockActive: Bool = false,
        prefersCurlyApostrophe: Bool = false,
        traits: YapTextFieldTraits = YapTextFieldTraits(),
        policy: YapKeyboardPrivacyPolicy? = nil,
        pendingUndo: LastAutoReplacement? = nil,
        selectedText: String? = nil
    ) {
        self.contextBefore = contextBefore
        self.startsAtFieldStart = startsAtFieldStart
        self.isCapsLockActive = isCapsLockActive
        self.prefersCurlyApostrophe = prefersCurlyApostrophe
        self.traits = traits
        self.policy = policy ?? traits.policy
        self.pendingUndo = pendingUndo
        self.selectedText = selectedText
    }
}

/// A replacement that will be applied when the word is finished.
public struct YapCorrectionDecision: Equatable, Sendable {
    public enum Source: String, Sendable {
        case textReplacement
        case standaloneI
        /// A name or brand term typed in lowercase, restored to its own capitals.
        case lexiconCasing
        case contraction
        case spellChecker
    }

    public var original: String
    public var replacement: String
    public var source: Source
    public var score: Double
    public var margin: Double

    public var replacementKind: LastAutoReplacement.ReplacementKind {
        source == .textReplacement ? .textReplacement : .correction
    }
}

// MARK: - Keyboard-aware edit distance

/// Where the letters are on the deck, in key widths across and rows down: which of them a
/// thumb can slip between. QWERTY until the keyboard says otherwise.
public struct YapLetterKeyMap: Equatable, Sendable {
    /// `a` to `z`.
    let x: [Double]
    let y: [Double]
    /// Two keys no further apart than this are neighbours: one key across, or a row down and
    /// up to one key across.
    static let neighborDistance = 1.45

    public static let qwerty = YapLetterKeyMap(rows: [
        // Each row is centred under the ten keys of the top row.
        ("qwertyuiop".map(String.init), 0.5), ("asdfghjkl".map(String.init), 1.0), ("zxcvbnm".map(String.init), 2.0)
    ]) ?? YapLetterKeyMap(x: [], y: [])

    private init(x: [Double], y: [Double]) {
        self.x = x
        self.y = y
    }

    /// The middle of each letter's key, `a` to `z`. `nil` unless there are 26 of them.
    public init?(centers: [(x: Double, y: Double)]) {
        guard centers.count == 26, centers.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        self.init(x: centers.map(\.x), y: centers.map(\.y))
    }

    /// Rows of keys one key width apart, each from the middle of its first key. Keys that are
    /// not letters only take their place. `nil` unless all 26 letters are there.
    public init?(rows: [(keys: [String], start: Double)]) {
        var centers = [(x: Double, y: Double)](repeating: (.nan, .nan), count: 26)
        for (row, entry) in rows.enumerated() {
            for (column, key) in entry.keys.enumerated() {
                guard key.utf8.count == 1, let ascii = key.utf8.first, (97...122).contains(ascii) else { continue }
                centers[Int(ascii) - 97] = (Double(column) + entry.start, Double(row))
            }
        }
        self.init(centers: centers)
    }

    @inline(__always)
    func areNeighbors(_ first: Int, _ second: Int) -> Bool {
        let dx = x[first] - x[second], dy = y[first] - y[second]
        return dx * dx + dy * dy <= Self.neighborDistance * Self.neighborDistance
    }
}

/// A weighted edit distance over the letters as they are on the deck (spec section 3.6.3).
///
/// A slip onto a neighbouring key costs far less than a substitution across the keyboard,
/// and a missing apostrophe costs almost nothing.
public enum YapKeyboardEditDistance {
    public static let adjacentSubstitutionCost = 0.45
    public static let transpositionCost = 0.55
    public static let insertionOrDeletionCost = 0.75
    public static let distantSubstitutionCost = 1.40
    public static let apostropheInsertionCost = 0.20

    /// An automatic correction needs at least this score.
    public static let autoApplyScore = 0.90
    /// Twitter fields ask for more.
    public static let conservativeAutoApplyScore = 0.95
    /// The best guess must beat the runner-up by at least this much.
    public static let autoApplyMargin = 0.20
    /// Only the checker's first guesses are considered, weighted by rank.
    public static let rankFactors = [1.0, 0.85, 0.72]

    @inline(__always)
    private static func asciiLetterIndex(_ character: Character) -> Int? {
        guard let ascii = character.asciiValue else { return nil }
        if ascii >= 97 && ascii <= 122 { return Int(ascii) - 97 }
        if ascii >= 65 && ascii <= 90 { return Int(ascii) - 65 }
        return nil
    }

    /// Whether two letters sit on neighbouring keys of the deck.
    public static func areAdjacent(
        _ first: Character, _ second: Character, on keys: YapLetterKeyMap = .qwerty
    ) -> Bool {
        guard first != second,
              let ai = asciiLetterIndex(first),
              let bi = asciiLetterIndex(second)
        else { return false }
        return keys.areNeighbors(ai, bi)
    }

    /// The cost of turning what was typed into `candidate`. Case and apostrophe style are
    /// ignored.
    ///
    /// - Parameter keys: the deck it was typed on.
    public static func cost(typed: String, candidate: String, on keys: YapLetterKeyMap = .qwerty) -> Double {
        let normA = normalized(typed)
        let normB = normalized(candidate)
        if normA == normB { return 0 }
        let a = Array(normA)
        let b = Array(normB)
        let n = a.count
        let m = b.count
        if n == 0 {
            var total = 0.0
            for ch in b { total += (ch == "'" ? apostropheInsertionCost : insertionOrDeletionCost) }
            return total
        }
        if m == 0 {
            return Double(n) * insertionOrDeletionCost
        }

        // Single flat DP buffer instead of n+1 separate heap arrays.
        let strideLen = m + 1
        var table = Array(repeating: 0.0, count: (n + 1) * strideLen)
        for i in 1...n { table[i * strideLen] = Double(i) * insertionOrDeletionCost }
        for j in 1...m {
            table[j] = table[j - 1] + (b[j - 1] == "'" ? apostropheInsertionCost : insertionOrDeletionCost)
        }
        for i in 1...n {
            let row = i * strideLen
            let prevRow = (i - 1) * strideLen
            let typedCharacter = a[i - 1]
            for j in 1...m {
                let wanted = b[j - 1]
                let substitution: Double
                if typedCharacter == wanted {
                    substitution = 0
                } else if areAdjacent(typedCharacter, wanted, on: keys) {
                    substitution = adjacentSubstitutionCost
                } else {
                    substitution = distantSubstitutionCost
                }
                let insertCost = wanted == "'" ? apostropheInsertionCost : insertionOrDeletionCost
                var best = min(
                    table[prevRow + j] + insertionOrDeletionCost,
                    table[row + j - 1] + insertCost,
                    table[prevRow + j - 1] + substitution
                )
                if i > 1, j > 1, typedCharacter == b[j - 2], a[i - 2] == wanted, typedCharacter != wanted {
                    let prevPrevRow = (i - 2) * strideLen
                    best = min(best, table[prevPrevRow + j - 2] + transpositionCost)
                }
                table[row + j] = best
            }
        }
        return table[n * strideLen + m]
    }

    /// The most edit cost a word of this length may carry and still be corrected automatically.
    public static func editLimit(forLength length: Int) -> Double {
        switch length {
        case ..<2: return 0
        case 2: return 0.20
        case 3: return 0.60
        case 4...6: return 0.80
        case 7...9: return 1.25
        default: return 1.50
        }
    }

    /// Confidence from 0 to 1 that a guess is what was meant. It reaches the auto-apply
    /// score only for the checker's first guess, at or under the edit limit for the length.
    public static func score(cost: Double, length: Int, rank: Int) -> Double {
        let limit = editLimit(forLength: length)
        guard limit > 0, rank >= 0, rank < rankFactors.count else { return 0 }
        let ratio = cost / limit
        let spatial = 1 / (1 + 0.11 * ratio * ratio * ratio * ratio)
        return spatial * rankFactors[rank]
    }

    static func normalized(_ word: String) -> String {
        // Fast path: pure lowercase ASCII without curly apostrophes needs zero allocation.
        var isAlreadyNormalizedASCII = true
        var isAllASCII = true
        for byte in word.utf8 {
            if byte >= 0x80 {
                isAllASCII = false
                isAlreadyNormalizedASCII = false
                break
            }
            if byte >= 65 && byte <= 90 {
                isAlreadyNormalizedASCII = false
            }
        }
        if isAlreadyNormalizedASCII { return word }
        if isAllASCII {
            return String(decoding: word.utf8.map { ($0 >= 65 && $0 <= 90) ? ($0 &+ 32) : $0 }, as: UTF8.self)
        }
        let lowered = word.lowercased()
        guard lowered.contains("’") else { return lowered }
        return lowered.replacingOccurrences(of: "’", with: "'")
    }
}

// MARK: - Engine

/// The QuickType candidates, the autocorrection gate and the session's suppressed words
/// (spec section 3.6).
///
/// It never touches the text: it says what should replace what, and the session coordinator
/// applies it after checking the shadow buffer. It holds no large lexicon, no embedding and
/// no model. Its sources are the injected spell checker, the supplementary lexicon, Yap's
/// learned corrections (read-only), and two small static tables.
/// Immutable reference-counted container for supplementary lexicon and learned
/// correction tables so dispatching `YapKeyboardCorrectorEngine` to the QuickType queue
/// is a single O(1) ARC retain with zero dictionary copies.
private final class YapCorrectorLexiconBox: @unchecked Sendable {
    static let empty = YapCorrectorLexiconBox(
        textReplacements: [:], lexiconTerms: [:], learnedTerms: [:], learnedRewrites: [:]
    )

    let textReplacements: [String: String]
    let lexiconTerms: [String: String]
    let learnedTerms: [String: String]
    let learnedRewrites: [String: String]

    init(
        textReplacements: [String: String],
        lexiconTerms: [String: String],
        learnedTerms: [String: String],
        learnedRewrites: [String: String]
    ) {
        self.textReplacements = textReplacements
        self.lexiconTerms = lexiconTerms
        self.learnedTerms = learnedTerms
        self.learnedRewrites = learnedRewrites
    }
}

/// Immutable reference-counted container for per-session suppressions and recently
/// accepted words, keeping `YapKeyboardCorrectorEngine` dispatch O(1) across queues.
private final class YapCorrectorSessionBox: @unchecked Sendable {
    static let empty = YapCorrectorSessionBox(sessionSuppressed: [], recentlyAccepted: [])

    let sessionSuppressed: Set<String>
    let recentlyAccepted: [String]

    init(sessionSuppressed: Set<String>, recentlyAccepted: [String]) {
        self.sessionSuppressed = sessionSuppressed
        self.recentlyAccepted = recentlyAccepted
    }
}

/// Immutable reference-counted container for the terms of the field the cursor is in.
private final class YapCorrectorFieldBox: @unchecked Sendable {
    static let empty = YapCorrectorFieldBox([])

    /// The likeliest first, as they are written.
    let terms: [String]
    let byKey: [String: String]

    init(_ terms: [String]) {
        self.terms = terms
        byKey = Dictionary(terms.map { (YapKeyboardEditDistance.normalized($0), $0) }, uniquingKeysWith: { first, _ in first })
    }
}

public struct YapKeyboardCorrectorEngine {
    public var spellChecker: any YapSpellChecking
    public var language: String

    /// What the keyboard has learned from this user: their own next words and completions,
    /// and the words they stopped Yap correcting. Safe to read from the QuickType queue.
    public var personalModel: YapPersonalKeyboardModel?
    /// Offers an emoji for the word in the last slot of the bar. `nil` offers none.
    public var emojiPredictor: YapEmojiPredictionEngine?
    /// Offers the answer after a sum that ends in `=`.
    public var offersInlineMath = false
    /// Where the letters are, for telling a slip onto the next key from another word.
    public var letterKeys = YapLetterKeyMap.qwerty
    /// Words that are short for something, and so are not put right. The user's own text
    /// replacements and names come before it.
    public var tokenGuard: (any YapSilentTokenGuard)?

    private var lexiconBox: YapCorrectorLexiconBox = .empty
    private var sessionBox: YapCorrectorSessionBox = .empty
    private var fieldBox: YapCorrectorFieldBox = .empty

    /// Lowercased shortcut to expansion ("omw" to "On my way!").
    private var textReplacements: [String: String] { lexiconBox.textReplacements }
    /// Lowercased name to the name as the user's contacts write it.
    private var lexiconTerms: [String: String] { lexiconBox.lexiconTerms }
    /// Lowercased intended term to the term as Yap learned it.
    private var learnedTerms: [String: String] { lexiconBox.learnedTerms }
    /// Lowercased heard word to the term it stands for, offered but never forced.
    private var learnedRewrites: [String: String] { lexiconBox.learnedRewrites }
    /// Words the user restored after a correction. Never corrected again this session.
    public var sessionSuppressed: Set<String> { sessionBox.sessionSuppressed }
    private var recentlyAccepted: [String] { sessionBox.recentlyAccepted }

    public init(
        spellChecker: any YapSpellChecking,
        language: String = "en_US",
        lexicon: [YapSupplementaryLexiconEntry] = [],
        learnedCorrections: [YapLearnedCorrection] = []
    ) {
        self.spellChecker = spellChecker
        self.language = language
        if !lexicon.isEmpty {
            updateSupplementaryLexicon(lexicon)
        }
        if !learnedCorrections.isEmpty {
            updateLearnedCorrections(learnedCorrections)
        }
    }

    // MARK: Sources

    /// Replaces the supplementary lexicon: contact names and text replacements.
    public mutating func updateSupplementaryLexicon(_ entries: [YapSupplementaryLexiconEntry]) {
        var newReplacements: [String: String] = [:]
        var newLexiconTerms: [String: String] = [:]
        newReplacements.reserveCapacity(entries.count / 4)
        newLexiconTerms.reserveCapacity(entries.count)
        for entry in entries {
            let input = entry.userInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let output = entry.documentText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !input.isEmpty, !output.isEmpty else { continue }
            if Self.normalized(input) == Self.normalized(output) {
                // A name: every word of it is vocabulary, with its own capitals. All but the
                // everyday ones: "Test User" does not make "test" a name.
                for word in Self.words(in: output) where YapGlideLexicon.shouldKeepUserTerm(word) {
                    newLexiconTerms[Self.normalized(word)] = word
                }
            } else if !input.contains(where: \.isWhitespace) {
                newReplacements[Self.normalized(input)] = output
            }
        }
        lexiconBox = YapCorrectorLexiconBox(
            textReplacements: newReplacements,
            lexiconTerms: newLexiconTerms,
            learnedTerms: lexiconBox.learnedTerms,
            learnedRewrites: lexiconBox.learnedRewrites
        )
    }

    /// Replaces Yap's learned corrections. They are only read: the terms the user means are
    /// protected from correction and keep their capitals. Nothing is learned or stored here.
    public mutating func updateLearnedCorrections(_ corrections: [YapLearnedCorrection]) {
        var newLearnedTerms: [String: String] = [:]
        var newLearnedRewrites: [String: String] = [:]
        for correction in corrections where correction.isUsable {
            let intended = correction.intended.trimmingCharacters(in: .whitespacesAndNewlines)
            let heard = correction.heard.trimmingCharacters(in: .whitespacesAndNewlines)
            let intendedWords = Self.words(in: intended)
            for word in intendedWords where YapGlideLexicon.shouldKeepUserTerm(word) {
                newLearnedTerms[Self.normalized(word)] = word
            }
            let isSingleWordPair = intendedWords.count == 1 && Self.words(in: heard).count == 1
            if isSingleWordPair, !correction.isContextual,
               correction.confidence >= correction.applyConfidence,
               Self.normalized(heard) != Self.normalized(intended) {
                newLearnedRewrites[Self.normalized(heard)] = intendedWords[0]
            }
        }
        lexiconBox = YapCorrectorLexiconBox(
            textReplacements: lexiconBox.textReplacements,
            lexiconTerms: lexiconBox.lexiconTerms,
            learnedTerms: newLearnedTerms,
            learnedRewrites: newLearnedRewrites
        )
    }

    /// Knows any names, replacements or learned terms of the user's.
    var holdsLexicons: Bool {
        !(textReplacements.isEmpty && lexiconTerms.isEmpty && learnedTerms.isEmpty && learnedRewrites.isEmpty)
    }

    /// Replaces the terms of the field. They come first among what completes a word, keep their
    /// capitals and are not put right.
    public mutating func updateFieldTerms(_ terms: [String]) {
        fieldBox = terms.isEmpty ? .empty : YapCorrectorFieldBox(terms.filter { !$0.isEmpty })
    }

    public var fieldTerms: [String] { fieldBox.terms }

    /// The names and terms the user's own vocabulary adds to the dictionary, each as it is
    /// written: contact names and the words Yap has learned. For the glide decoder. Everyday
    /// words are not among them, whoever is called by one.
    public var vocabularyTerms: [String] {
        Array(lexiconBox.lexiconTerms.values) + Array(lexiconBox.learnedTerms.values) + fieldBox.terms
    }

    /// Whether the QuickType queue's copy and this one share one set of tables: a copy of
    /// the corrector is one reference to the vocabulary, however many names it knows.
    func sharesTables(with other: YapKeyboardCorrectorEngine) -> Bool {
        lexiconBox === other.lexiconBox
    }

    // MARK: Session

    /// The user restored this word. It is not corrected again until the session resets.
    public mutating func suppress(_ word: String) {
        let key = Self.normalized(word)
        guard !key.isEmpty, !sessionBox.sessionSuppressed.contains(key) else { return }
        var next = sessionBox.sessionSuppressed
        next.insert(key)
        sessionBox = YapCorrectorSessionBox(
            sessionSuppressed: next,
            recentlyAccepted: sessionBox.recentlyAccepted
        )
    }

    public func isSuppressed(_ word: String) -> Bool {
        sessionBox.sessionSuppressed.contains(Self.normalized(word))
    }

    /// The user accepted this candidate. It is kept in RAM and ranks first among completions.
    public mutating func noteAccepted(_ word: String) {
        let key = Self.normalized(word)
        guard !key.isEmpty else { return }
        var next = sessionBox.recentlyAccepted
        next.removeAll { $0 == key }
        next.append(key)
        if next.count > 32 {
            next.removeFirst(next.count - 32)
        }
        sessionBox = YapCorrectorSessionBox(
            sessionSuppressed: sessionBox.sessionSuppressed,
            recentlyAccepted: next
        )
    }

    /// Forgets the suppressed and recently accepted words. Called when the keyboard
    /// disappears and when the document changes.
    public mutating func resetSession() {
        sessionBox = .empty
    }

    /// Whether a word is one the keyboard should leave alone: in the dictionary, a contact
    /// name, a learned term, a text replacement, or restored by the user.
    public func isKnownWord(_ word: String) -> Bool {
        let key = Self.normalized(word)
        guard !key.isEmpty else { return false }
        if sessionSuppressed.contains(key) || lexiconTerms[key] != nil || learnedTerms[key] != nil || fieldBox.byKey[key] != nil
            || textReplacements[key] != nil || personalModel?.isAllowlisted(key) == true {
            return true
        }
        return !spellChecker.isMisspelled(word, language: language)
    }

    /// Computes a next-letter log-probability distribution for the adaptive hitbox engine from
    /// personal vocabulary, narrow spell-checker completions, and next-word predictions. Safe
    /// to call on the serial QuickType queue.
    public func nextLetterDistribution(
        in context: YapCorrectorContext,
        barState: YapQuickTypeBarState
    ) -> YapNextLetterDistribution? {
        guard context.policy.allowsAdaptiveLanguageScoring else { return nil }
        if let token = Self.trailingToken(in: context.contextBefore), !token.text.isEmpty {
            let prefix = token.text
            let normalizedPrefix = Self.normalized(prefix)
            var rankedCandidates: [String] = []
            var seen = Set<String>()
            func appendIfPrefix(_ word: String, to target: inout [String]) {
                let norm = Self.normalized(word.trimmingCharacters(in: .whitespacesAndNewlines))
                guard norm.count > normalizedPrefix.count, norm.hasPrefix(normalizedPrefix) else { return }
                if seen.insert(norm).inserted { target.append(norm) }
            }
            // Bar slots in priority order: primary (top completion), secondary, verbatim.
            for slot in [barState.primary, barState.secondary, barState.verbatim] {
                guard let candidate = slot, candidate.kind == .completion || candidate.kind == .learnedTerm else { continue }
                appendIfPrefix(candidate.text, to: &rankedCandidates)
            }
            if prefix.count >= 2, let own = personalModel?.completions(for: prefix) {
                for word in own { appendIfPrefix(word, to: &rankedCandidates) }
            }
            for term in fieldBox.terms where term.count > prefix.count {
                appendIfPrefix(term, to: &rankedCandidates)
            }
            var distribution = YapNextLetterDistribution.fromRankedWords(
                rankedCandidates,
                characterOffset: normalizedPrefix.count
            )
            // `UITextChecker.completions` returns matches in alphabetical order, not frequency
            // order. Only consult it when the prefix is specific enough that the full completion
            // set is small (<= 8 words), so we never bias broad prefixes toward `'a'`, and score
            // every valid continuation equally rather than by alphabetical rank.
            if prefix.count >= 3, rankedCandidates.count < 4 {
                let checkerMatches = spellChecker.completions(forPartialWord: prefix, language: language)
                if !checkerMatches.isEmpty, checkerMatches.count <= 8 {
                    var equalWeights = [Float](repeating: Float(YapEnglishLetterModel.floor), count: 26)
                    var any = false
                    for word in checkerMatches {
                        let norm = Self.normalized(word.trimmingCharacters(in: .whitespacesAndNewlines))
                        guard norm.count > normalizedPrefix.count, norm.hasPrefix(normalizedPrefix) else { continue }
                        let idx = norm.index(norm.startIndex, offsetBy: normalizedPrefix.count)
                        if let letterIndex = YapEnglishLetterModel.index(of: norm[idx]) {
                            equalWeights[letterIndex] = 0
                            any = true
                        }
                    }
                    if any {
                        let narrowDist = YapNextLetterDistribution(logProbabilities: equalWeights)
                        distribution = distribution.map { $0.merged(with: narrowDist) } ?? narrowDist
                    }
                }
            }
            return distribution
        }
        // Start of a new word: gently boost the starting letters of predicted next words in
        // true priority order (primary, secondary, verbatim) over the English initial baseline.
        let predictedWords = [barState.primary, barState.secondary, barState.verbatim].compactMap { slot -> String? in
            guard let slot, slot.kind == .nextWord else { return nil }
            return slot.text
        }
        guard !predictedWords.isEmpty else { return nil }
        return YapNextLetterDistribution.fromRankedWords(
            predictedWords,
            characterOffset: 0,
            baseFallback: { YapEnglishLetterModel.logProbability(of: $0, after: nil) }
        )
    }

    // MARK: Autocorrection

    /// The replacement to apply now that the word before the cursor is finished, or `nil` to
    /// leave it as typed.
    public func autoCorrection(in context: YapCorrectorContext) -> YapCorrectionDecision? {
        guard let token = Self.trailingToken(in: context.contextBefore) else { return nil }
        return evaluate(token, in: context, includingCandidates: false).decision
    }

    // MARK: QuickType

    /// The three slots for the current text.
    public func barState(in context: YapCorrectorContext) -> YapQuickTypeBarState {
        guard context.policy.allowsPredictions else { return .suppressed }

        if let selected = context.selectedText, !selected.isEmpty {
            return selectionBarState(for: selected, in: context)
        }

        if let token = Self.trailingToken(in: context.contextBefore) {
            let evaluation = evaluate(token, in: context, includingCandidates: true)
            let emoji = Self.isCorrectable(token) ? emojiCandidate(for: token.text, in: context) : nil
            let verbatim = YapQuickTypeCandidate(
                text: token.text, displayText: "“\(token.text)”", kind: .verbatim
            )
            return YapQuickTypeBarState(
                verbatim: verbatim,
                primary: evaluation.candidates.first,
                secondary: emoji ?? evaluation.candidates.dropFirst().first
            )
        }

        // "245*18=": the answer goes in after the sum, which is left as it was typed.
        if offersInlineMath, let answer = YapInlineMathEngine.result(forTextBeforeCursor: context.contextBefore) {
            return YapQuickTypeBarState(primary: YapQuickTypeCandidate(text: answer, kind: .nextWord))
        }

        var undo: YapQuickTypeCandidate?
        if let pending = context.pendingUndo, pending.kind != .suggestion {
            undo = YapQuickTypeCandidate(text: pending.original, kind: .undo)
        }
        let predictions = nextWordCandidates(in: context)
        return YapQuickTypeBarState(
            verbatim: undo ?? predictions.dropFirst(2).first,
            primary: predictions.first,
            secondary: emojiCandidate(for: nil, in: context) ?? predictions.dropFirst().first
        )
    }

    /// Word-replacement suggestions for a single selected word (preserving any leading or
    /// trailing whitespace and outer punctuation). Returns `.empty` for multi-word selections
    /// or non-word spans.
    public func selectionBarState(for selected: String, in context: YapCorrectorContext) -> YapQuickTypeBarState {
        guard context.policy.allowsPredictions, !selected.isEmpty, selected.count <= 256,
              let span = Self.splitSelectedWord(selected)
        else { return .empty }

        let token = YapTypedToken(text: span.core, prefix: context.contextBefore + span.leading)
        guard Self.isCorrectable(token),
              !YapSmartPunctuationEngine.isCodeLike(contextBefore: context.contextBefore, traits: context.traits)
        else { return .empty }

        let text = span.core
        let key = Self.normalized(text)
        let pattern = Self.casePattern(of: text)
        func shaped(_ word: String) -> String {
            Self.apostrophe(Self.applying(pattern, to: word), curly: context.prefersCurlyApostrophe)
        }

        var seen: Set<String> = [text]
        var replacements: [YapQuickTypeCandidate] = []
        func add(_ word: String) {
            guard !word.isEmpty, replacements.count < 3, seen.insert(word).inserted else { return }
            replacements.append(YapQuickTypeCandidate(
                text: span.leading + word + span.trailing,
                displayText: word,
                kind: .selectionReplacement,
                willAutoApply: false
            ))
        }

        if let expansion = textReplacements[key] { add(expansion) }
        if text == "i" { add("I") }
        if let contraction = Self.contractions[key] { add(shaped(contraction)) }
        if let ambiguous = Self.ambiguousContractions[key] { add(shaped(ambiguous)) }
        if let canonical = fieldBox.byKey[key] ?? learnedTerms[key] ?? lexiconTerms[key] { add(canonical) }
        if let rewrite = learnedRewrites[key] { add(rewrite) }

        if context.traits.spellCheckingEnabled, text.count >= 2,
           spellChecker.isMisspelled(text, language: language) {
            for guess in scoredGuesses(for: text).sorted(by: { $0.score > $1.score }) {
                add(shaped(guess.word))
            }
        }

        if replacements.count < 3, text.count >= 2 {
            let own = personalModel?.completions(for: text) ?? []
            var completions = (own + spellChecker.completions(forPartialWord: text, language: language))
                .filter { $0.count > text.count }
            let recent = recentlyAccepted
            completions = completions.enumerated().sorted { first, second in
                let a = recent.contains(Self.normalized(first.element))
                let b = recent.contains(Self.normalized(second.element))
                return a == b ? first.offset < second.offset : a
            }.map(\.element)
            for completion in completions.prefix(4) {
                add(shaped(completion))
            }
        }

        if replacements.count < 3 {
            let lower = text.lowercased()
            let title = Self.applying(.title, to: lower)
            let upper = text.uppercased()
            switch pattern {
            case .lower:
                add(title)
                if text.count > 1 { add(upper) }
            case .title:
                add(lower)
                if text.count > 1 { add(upper) }
            case .upper:
                add(title)
                add(lower)
            case .mixed:
                add(lower)
                add(title)
            }
        }

        if replacements.count < 3, let emoji = emojiCandidate(for: text, in: context) {
            add(emoji.text)
        }

        switch replacements.count {
        case 0:
            return .empty
        case 1:
            return YapQuickTypeBarState(primary: replacements[0])
        case 2:
            return YapQuickTypeBarState(primary: replacements[0], secondary: replacements[1])
        default:
            return YapQuickTypeBarState(verbatim: replacements[1], primary: replacements[0], secondary: replacements[2])
        }
    }

    /// Splits a single selected word into outer whitespace/punctuation and the core word.
    /// Returns `nil` for multi-word selections, empty text, or non-word tokens.
    static func splitSelectedWord(_ selected: String) -> (leading: String, core: String, trailing: String)? {
        func isOuter(_ character: Character) -> Bool {
            character.isWhitespace || character.isNewline
                || (!character.isLetter && !character.isNumber)
        }
        var start = selected.startIndex
        while start < selected.endIndex, isOuter(selected[start]) {
            start = selected.index(after: start)
        }
        var end = selected.endIndex
        while end > start {
            let previous = selected.index(before: end)
            guard isOuter(selected[previous]) else { break }
            end = previous
        }
        guard start < end else { return nil }
        let core = String(selected[start..<end])
        guard core.count <= 64,
              core.contains(where: \.isLetter),
              core.allSatisfy({ $0.isLetter || YapTextClass.isApostrophe($0) })
        else { return nil }
        return (String(selected[..<start]), core, String(selected[end...]))
    }

    /// An emoji for the word at the cursor, which it takes the place of when tapped, or,
    /// with no word there, for the finished word or phrase before it, which it follows.
    private func emojiCandidate(for word: String?, in context: YapCorrectorContext) -> YapQuickTypeCandidate? {
        guard let emojiPredictor,
              !YapSmartPunctuationEngine.isCodeLike(contextBefore: context.contextBefore, traits: context.traits)
        else { return nil }
        let found = word.map { emojiPredictor.predictions(for: $0, model: personalModel, limit: 1) }
            ?? emojiPredictor.predictions(forTextBeforeCursor: context.contextBefore, model: personalModel, limit: 1)
        return found.first.map { YapQuickTypeCandidate(text: $0, kind: word == nil ? .nextWord : .completion) }
    }

    /// Next-word candidates after a space, from the static table. Empty in a field where
    /// predictions are not allowed, and when the cursor does not follow a space.
    public func nextWordCandidates(in context: YapCorrectorContext) -> [YapQuickTypeCandidate] {
        guard context.policy.allowsNextWordPrediction else { return [] }
        let text = context.contextBefore
        if let last = text.last, !last.isWhitespace { return [] }

        let words: [String]
        if YapAutoCapEvaluator.isSentenceStart(
            contextBefore: text, startsAtFieldStart: context.startsAtFieldStart
        ) {
            words = YapNextWordTable.sentenceStarters
        } else {
            let trimmed = String(text.reversed().drop(while: YapTextClass.isInlineSpace).reversed())
            let token = Self.trailingToken(in: trimmed)
            let previous = token?.text ?? ""
            let known = previous.isEmpty ? [] : YapNextWordTable.predictions(after: previous)
            let general = known.isEmpty ? YapNextWordTable.fallback : known
            // What this user usually writes next, then what people in general do.
            let own = previous.isEmpty ? [] : personalModel?.nextWords(
                after: previous, beforePrevious: token.flatMap { Self.wordBefore($0) }
            ) ?? []
            words = own + general.filter { word in !own.contains { $0.lowercased() == word.lowercased() } }
        }
        return words.prefix(3).map { word in
            var shaped = context.isCapsLockActive ? word.uppercased() : word
            shaped = Self.apostrophe(shaped, curly: context.prefersCurlyApostrophe)
            return YapQuickTypeCandidate(text: shaped, kind: .nextWord)
        }
    }

    // MARK: Evaluation

    private struct Evaluation {
        var decision: YapCorrectionDecision?
        var candidates: [YapQuickTypeCandidate] = []
    }

    private struct ScoredGuess {
        var word: String
        var score: Double
    }

    private func evaluate(
        _ token: YapTypedToken,
        in context: YapCorrectorContext,
        includingCandidates: Bool
    ) -> Evaluation {
        let text = token.text
        let key = Self.normalized(text)
        let pattern = Self.casePattern(of: text)
        let policy = context.policy

        var cachedMisspelled: Bool?
        func misspelled() -> Bool {
            if let cachedMisspelled { return cachedMisspelled }
            let value = spellChecker.isMisspelled(text, language: language)
            cachedMisspelled = value
            return value
        }
        var cachedGuesses: [ScoredGuess]?
        func guesses() -> [ScoredGuess] {
            if let cachedGuesses { return cachedGuesses }
            let value = scoredGuesses(for: text)
            cachedGuesses = value
            return value
        }
        func shaped(_ word: String) -> String {
            Self.apostrophe(Self.applying(pattern, to: word), curly: context.prefersCurlyApostrophe)
        }

        let isCorrectable = Self.isCorrectable(token)
            && !YapSmartPunctuationEngine.isCodeLike(contextBefore: context.contextBefore, traits: context.traits)
        let isCapsContext = context.isCapsLockActive
            || context.traits.resolvedAutocapitalization == .allCharacters
            || Self.endsWithAllCapsWord(token.prefix)

        func decide() -> YapCorrectionDecision? {
            guard policy.allowsAutocorrection, isCorrectable, !sessionSuppressed.contains(key) else {
                return nil
            }
            func make(_ replacement: String, _ source: YapCorrectionDecision.Source,
                      score: Double = 1, margin: Double = 1) -> YapCorrectionDecision? {
                guard replacement != text else { return nil }
                return YapCorrectionDecision(
                    original: text, replacement: replacement, source: source, score: score, margin: margin
                )
            }

            if let expansion = textReplacements[key] {
                return make(expansion, .textReplacement)
            }
            // The user has taken this correction back before, and more than once.
            if personalModel?.isAllowlisted(key) == true { return nil }
            // Mixed case is deliberate ("iPhone"), and capitals outside Caps Lock are an acronym.
            if pattern == .mixed { return nil }
            if pattern == .upper, !isCapsContext { return nil }
            if text == "i" { return make("I", .standaloneI) }

            if let canonical = fieldBox.byKey[key] ?? learnedTerms[key] ?? lexiconTerms[key] {
                // A known term is never corrected to something else. Typed in lowercase, and
                // not a word in its own right, it gets its capitals back.
                if pattern == .lower, canonical != text, misspelled() {
                    return make(canonical, .lexiconCasing)
                }
                return nil
            }

            if tokenGuard?.protects(text) == true { return nil }

            if let contraction = Self.contractions[key] {
                return make(shaped(contraction), .contraction)
            }
            if Self.ambiguousContractions[key] != nil { return nil }
            // Yap knows a term for this word. It is offered in the bar; the checker's guess
            // is not allowed to replace the word with something else in the meantime.
            if learnedRewrites[key] != nil { return nil }

            guard policy.allowsSpellcheckCorrection, text.count >= 3, misspelled() else { return nil }
            // A capitalised word in the middle of a sentence is probably a name.
            if pattern == .title,
               !YapAutoCapEvaluator.isSentenceStart(
                   contextBefore: token.prefix, startsAtFieldStart: context.startsAtFieldStart
               ) {
                return nil
            }

            let ranked = guesses().sorted { $0.score > $1.score }
            guard let best = ranked.first else { return nil }
            let runnerUp = ranked.dropFirst().first?.score ?? 0
            let margin = best.score - runnerUp
            let threshold = policy.usesConservativeCorrection
                ? YapKeyboardEditDistance.conservativeAutoApplyScore
                : YapKeyboardEditDistance.autoApplyScore
            guard best.score >= threshold, margin >= YapKeyboardEditDistance.autoApplyMargin else {
                return nil
            }
            return make(shaped(best.word), .spellChecker, score: best.score, margin: margin)
        }

        var evaluation = Evaluation(decision: decide())
        guard includingCandidates, policy.allowsPredictions else { return evaluation }

        var seen: Set<String> = [text]
        func add(_ word: String, _ kind: YapQuickTypeCandidate.Kind, willAutoApply: Bool = false) {
            guard !word.isEmpty, seen.insert(word).inserted else { return }
            evaluation.candidates.append(
                YapQuickTypeCandidate(text: word, kind: kind, willAutoApply: willAutoApply)
            )
        }

        if let decision = evaluation.decision {
            let kind: YapQuickTypeCandidate.Kind
            switch decision.source {
            case .textReplacement: kind = .textReplacement
            case .contraction: kind = .contraction
            case .lexiconCasing: kind = .learnedTerm
            case .standaloneI, .spellChecker: kind = .correction
            }
            add(decision.replacement, kind, willAutoApply: true)
        }
        if isCorrectable {
            if let expansion = textReplacements[key] { add(expansion, .textReplacement) }
            if let ambiguous = Self.ambiguousContractions[key] { add(shaped(ambiguous), .contraction) }
            if let contraction = Self.contractions[key] { add(shaped(contraction), .contraction) }
            if let canonical = fieldBox.byKey[key] ?? learnedTerms[key] ?? lexiconTerms[key] { add(canonical, .learnedTerm) }
            if !fieldBox.terms.isEmpty, text.count >= 2 {
                let begun = fieldBox.terms.filter { $0.count > text.count && Self.normalized($0).hasPrefix(key) }
                for term in begun.prefix(2) { add(pattern == .upper ? term.uppercased() : term, .learnedTerm) }
            }
            if let rewrite = learnedRewrites[key] { add(rewrite, .learnedTerm) }
            if context.traits.spellCheckingEnabled, text.count >= 2, misspelled() {
                for guess in guesses().sorted(by: { $0.score > $1.score }) {
                    add(shaped(guess.word), .correction)
                }
            }
        }
        if evaluation.candidates.count < 2 {
            let own = text.count >= 2 ? personalModel?.completions(for: text) ?? [] : []
            var completions = (own + spellChecker.completions(forPartialWord: text, language: language))
                .filter { $0.count > text.count }
            let recent = recentlyAccepted
            // Recently accepted words first; the checker's order otherwise.
            completions = completions.enumerated().sorted { first, second in
                let a = recent.contains(Self.normalized(first.element))
                let b = recent.contains(Self.normalized(second.element))
                return a == b ? first.offset < second.offset : a
            }.map(\.element)
            for completion in completions.prefix(4) {
                add(shaped(completion), .completion)
            }
        }
        return evaluation
    }

    /// The checker's first three guesses that are single words, scored by keyboard distance
    /// and rank.
    private func scoredGuesses(for text: String) -> [ScoredGuess] {
        let all = spellChecker.guesses(forWord: text, language: language)
        var result: [ScoredGuess] = []
        for (rank, guess) in all.prefix(YapKeyboardEditDistance.rankFactors.count).enumerated() {
            guard !guess.isEmpty,
                  guess.allSatisfy({ $0.isLetter || YapTextClass.isApostrophe($0) }),
                  guess.contains(where: \.isLetter)
            else { continue }
            let cost = YapKeyboardEditDistance.cost(typed: text, candidate: guess, on: letterKeys)
            result.append(ScoredGuess(
                word: guess,
                score: YapKeyboardEditDistance.score(cost: cost, length: text.count, rank: rank)
            ))
        }
        return result
    }

    // MARK: Tokens and case

    /// The run of letters and apostrophes that ends at the cursor. A leading apostrophe is an
    /// opening quote and is left out. `nil` when the cursor does not follow a letter.
    public static func trailingToken(in text: String) -> YapTypedToken? {
        var start = text.endIndex
        while start > text.startIndex {
            let previous = text.index(before: start)
            let character = text[previous]
            guard character.isLetter || YapTextClass.isApostrophe(character) else { break }
            start = previous
        }
        while start < text.endIndex, YapTextClass.isApostrophe(text[start]) {
            start = text.index(after: start)
        }
        guard start < text.endIndex else { return nil }
        return YapTypedToken(text: String(text[start...]), prefix: String(text[..<start]))
    }

    /// The word before a token, with nothing but spaces between the two.
    static func wordBefore(_ token: YapTypedToken) -> String? {
        guard token.prefix.last.map(YapTextClass.isInlineSpace) == true else { return nil }
        let trimmed = String(token.prefix.reversed().drop(while: YapTextClass.isInlineSpace).reversed())
        return trailingToken(in: trimmed)?.text
    }

    /// Characters a token may not follow and still be corrected: it is then part of a handle,
    /// a hashtag, a path, a web address or an identifier.
    private static let protectedPrefixes: Set<Character> = [
        "@", "#", "/", "\\", ".", "_", ":", "=", "&", "$", "~", "+", "*", "^", "|", "<", ">", "`"
    ]

    static func isCorrectable(_ token: YapTypedToken) -> Bool {
        guard let last = token.text.last, !YapTextClass.isApostrophe(last),
              token.text.contains(where: \.isLetter)
        else { return false }
        if let preceding = token.precedingCharacter,
           protectedPrefixes.contains(preceding) || preceding.isNumber {
            return false
        }
        return true
    }

    enum CasePattern {
        case lower
        case title
        case upper
        case mixed
    }

    static func casePattern(of word: String) -> CasePattern {
        var letterCount = 0
        var upperCount = 0
        var firstWasUpper = false
        for character in word where character.isLetter {
            if letterCount == 0 {
                firstWasUpper = character.isUppercase
            }
            letterCount += 1
            if character.isUppercase {
                upperCount += 1
            }
        }
        guard letterCount > 0 else { return .lower }
        if upperCount == 0 { return .lower }
        if letterCount > 1 && upperCount == letterCount { return .upper }
        if firstWasUpper && upperCount == 1 { return .title }
        return .mixed
    }

    static func applying(_ pattern: CasePattern, to word: String) -> String {
        switch pattern {
        case .lower, .mixed:
            return word
        case .upper:
            return word.uppercased()
        case .title:
            guard let first = word.first else { return word }
            return first.uppercased() + word.dropFirst()
        }
    }

    static func apostrophe(_ word: String, curly: Bool) -> String {
        if curly {
            guard word.contains("'") else { return word }
            return word.replacingOccurrences(of: "'", with: "’")
        } else {
            guard word.contains("’") else { return word }
            return word.replacingOccurrences(of: "’", with: "'")
        }
    }

    static func normalized(_ word: String) -> String {
        YapKeyboardEditDistance.normalized(word)
    }

    /// The words of a name or term, without the punctuation around them.
    static func words(in text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).compactMap { piece in
            let word = piece.trimmingCharacters(in: .punctuationCharacters)
            return word.isEmpty ? nil : word
        }
    }

    /// Whether the last word before the token is written in capitals: the user is shouting,
    /// so capitals here are not an acronym.
    static func endsWithAllCapsWord(_ prefix: String) -> Bool {
        var end = prefix.endIndex
        while end > prefix.startIndex {
            let prev = prefix.index(before: end)
            if !prefix[prev].isWhitespace { break }
            end = prev
        }
        guard end > prefix.startIndex else { return false }
        var start = end
        while start > prefix.startIndex {
            let prev = prefix.index(before: start)
            if prefix[prev].isWhitespace { break }
            start = prev
        }
        var letterCount = 0
        for character in prefix[start..<end] where character.isLetter {
            guard character.isUppercase else { return false }
            letterCount += 1
        }
        return letterCount >= 2
    }

    // MARK: Contractions

    /// Apostrophe-drop forms that mean one thing only. Always corrected.
    public static let contractions: [String: String] = [
        "im": "I'm", "ive": "I've", "dont": "don't", "cant": "can't", "wont": "won't",
        "didnt": "didn't", "doesnt": "doesn't", "isnt": "isn't", "arent": "aren't",
        "wasnt": "wasn't", "werent": "weren't", "hasnt": "hasn't", "havent": "haven't",
        "hadnt": "hadn't", "couldnt": "couldn't", "wouldnt": "wouldn't", "shouldnt": "shouldn't",
        "mustnt": "mustn't", "youre": "you're", "theyre": "they're", "thats": "that's",
        "whats": "what's", "heres": "here's", "theres": "there's", "wheres": "where's",
        "youve": "you've", "theyve": "they've", "weve": "we've", "youll": "you'll",
        "theyll": "they'll", "itll": "it'll", "youd": "you'd", "theyd": "they'd",
        "couldve": "could've", "wouldve": "would've", "shouldve": "should've", "aint": "ain't"
    ]

    /// Forms that are words in their own right. Offered in the bar, never applied unasked.
    public static let ambiguousContractions: [String: String] = [
        "its": "it's", "were": "we're", "well": "we'll", "ill": "I'll", "id": "I'd",
        "shell": "she'll", "hell": "he'll", "wed": "we'd", "shed": "she'd", "lets": "let's"
    ]
}
