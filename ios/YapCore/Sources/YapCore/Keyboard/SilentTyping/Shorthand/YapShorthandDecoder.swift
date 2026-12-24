import Foundation

/// Reads a sentence that was typed short: `cn u snd th rprt` is "Can you send the report".
///
/// Every token has readings, each with a cost: the short forms Yap and the user know, the words it
/// may be without its vowels, and, where that is on, the words one letter may begin. What one word
/// says about the next decides between them, for the whole sentence at once.
///
/// A word that is a word stays as it is, and so does anything that may be deliberate: capitals, a
/// name, a number, an address. Tokens another lane has already read are decided along with the
/// rest, by its readings.
///
/// With Privacy Lock on, or when there is no telling, it decides nothing, whoever has read the tokens.
public struct YapShorthandDecoder: YapSentenceDecoding, YapRedactedDebugOutput {
    /// The user's own stubs. Under Privacy Lock there are none.
    public var book: YapStubBook
    /// The names and words of the user's that a token may be short for as well.
    public let terms: [String]
    public var prefersCurlyApostrophe: Bool
    private let termKeys: Set<String>

    /// Longer than any sentence. Only the end of more is read, and nothing is made for the rest.
    static let maximumTokens = 80
    static let maximumReadings = 10
    static let maximumTerms = 2_000
    private static let surestInitial = YapSilentDecoding.doubtfulConfidence - 0.05

    public init(book: YapStubBook = YapStubBook(), terms: [String] = [], prefersCurlyApostrophe: Bool = false) {
        self.book = book
        self.terms = Array(terms.prefix(Self.maximumTerms))
        termKeys = Set(self.terms.map { $0.lowercased() })
        self.prefersCurlyApostrophe = prefersCurlyApostrophe
    }

    public var redactedSummary: String { "YapShorthandDecoder(\(terms.count) terms)" }

    /// Reads the words of the language ahead of the first sentence: a few milliseconds, off the main
    /// thread.
    public static func warm() { _ = YapSkeletonIndex.english }

    public func decode(_ lattice: YapSentenceLattice, in context: YapSilentContext) -> YapSilentDecoding? {
        guard !context.gate.isPrivacyLocked else { return nil }
        let over = lattice.tokens.count - Self.maximumTokens
        guard over > 0 else { return read(lattice, in: context)?.decoding }
        // What another lane has read of the words before the end is taken word by word.
        let start = YapSentenceLattice(leading: lattice.leading, tokens: Array(lattice.tokens[..<over]))
        let end = YapSentenceLattice(tokens: Array(lattice.tokens[over...]))
        let first = YapReferenceSentenceDecoder().decode(start, in: context), last = read(end, in: context, goesOn: true)?.decoding
        guard first != nil || last != nil else { return nil }
        func asTyped(_ lattice: YapSentenceLattice) -> YapSilentDecoding {
            YapSilentDecoding(text: lattice.source, words: lattice.tokens.map { .init($0.typed, typed: $0.typed) })
        }
        let parts = [first ?? asTyped(start), last ?? asTyped(end)]
        return YapSilentDecoding(text: parts[0].text + parts[1].text, words: parts[0].words + parts[1].words)
    }

    /// The last `maximumTokens` words of a sentence, with the space before them.
    static func end(of sentence: String) -> Substring {
        var start = sentence.endIndex, words = 0, isInWord = false
        while start > sentence.startIndex {
            let place = sentence.index(before: start)
            if sentence[place].isWhitespace {
                isInWord = false
            } else if !isInWord {
                guard words < maximumTokens else { break }
                words += 1
                isInWord = true
            }
            start = place
        }
        return sentence[start...]
    }

    // MARK: Writing it out

    /// What takes the place of the open sentence. `nil` when nothing in it is short for anything,
    /// or it may not be written out here.
    public func expansion(in context: YapSilentContext) -> YapSilentEdit? {
        guard !context.gate.isPrivacyLocked, context.gate.allows(YapSilentFeature.expand), !context.hasSelection else { return nil }
        let whole = context.openSentence, sentence = Self.end(of: whole)
        guard let read = read(YapSentenceLattice(text: String(sentence)), in: context, goesOn: sentence.startIndex > whole.startIndex),
              let first = read.decoding.words.firstIndex(where: \.isAdded) else { return nil }
        // What comes before the first new word stays where it is.
        let kept = read.pieces[..<first].reduce(read.leading) { $0 + $1.typed + $1.trailing }
        let words = Array(read.decoding.words[first...])
        let chips = !context.gate.allows(YapSilentFeature.safetyChips) ? [] : YapShorthandSafety.chips(
            for: words, capitalizedFirst: first == 0 && read.isCapitalized, isGuess: { !read.pieces[$0 + first].isSettled })
        // The Lens looks for the word alone.
        var doubts = words.filter { $0.confidence < YapSilentDecoding.doubtfulConfidence }.map { word in
            YapFaultLineCandidate(word: Self.core(word.text), reason: .shorthand, alternates: word.alternates.map(Self.core))
        }
        for chip in chips where !doubts.contains(where: { $0.word == chip.word }) {
            doubts.append(YapFaultLineCandidate(word: chip.word, reason: .shorthand, alternates: chip.alternates))
        }
        return YapSilentEdit(
            source: .expand, replacing: String(sentence.dropFirst(kept.count)), with: String(read.decoding.text.dropFirst(kept.count)),
            words: words, doubts: doubts, chips: chips)
    }

    // MARK: Reading

    private struct Option {
        var reading: YapSilentReading
        /// In lowercase: what the word before is asked about, and the word after.
        var first: String
        var last: String
        /// The user has said what this is short for.
        var isSettled = false

        init(_ reading: YapSilentReading, isSettled: Bool = false) {
            self.reading = reading
            self.isSettled = isSettled
            let words = reading.text.split(separator: " ")
            first = YapGlideContext.key(words.first.map(String.init) ?? "")
            last = YapGlideContext.key(words.last.map(String.init) ?? "")
        }
    }

    private struct Piece {
        var typed: String
        var trailing: String
        var isSettled = false
    }

    private struct Read {
        var leading: String
        var pieces: [Piece]
        var decoding: YapSilentDecoding
        var isCapitalized: Bool
    }

    /// Not for Privacy Lock: `decode` and `expansion` are what ask for that.
    /// - Parameter lattice: no more than `maximumTokens`.
    /// - Parameter goesOn: there is more of the sentence before it.
    private func read(_ lattice: YapSentenceLattice, in context: YapSilentContext, goesOn: Bool = false) -> Read? {
        guard !lattice.tokens.isEmpty else { return nil }
        let features = Set(YapSilentFeature.allCases.filter { context.gate.allows($0) })
        let parts = lattice.tokens.map { YapShorthandToken($0.typed) }
        let options = lattice.tokens.indices.map { index -> [Option] in
            let token = lattice.tokens[index]
            // Another lane has been here, and knows better what this may be.
            if token.readings.contains(where: { $0.text != token.typed }) {
                return token.readings.sorted { $0.cost < $1.cost }.prefix(Self.maximumReadings).map { Option($0) }
            }
            let own = readings(
                of: parts[index], after: index > 0 ? parts[index - 1] : nil, isFirst: index == 0 && !goesOn, features: features)
            return own.isEmpty ? [Option(YapSilentReading(token.typed, kind: .asTyped, cost: 0))] : own
        }
        guard options.contains(where: { $0.count > 1 || $0[0].reading.kind != .asTyped }) else { return nil }

        let through = costs(through: options)
        var words: [YapSilentDecoding.Word] = [], pieces: [Piece] = []
        var hasExpansion = false
        for (index, token) in lattice.tokens.enumerated() {
            let ranked = options[index].indices.sorted { (through[index][$0], $0) < (through[index][$1], $1) }
            let best = options[index][ranked[0]]
            let isUntouched = best.reading.text == token.typed || best.reading.kind == .asTyped
            var text = token.typed
            if !isUntouched {
                hasExpansion = true
                text = styled(best.reading.text, like: token.typed, part: parts[index])
            } else if parts[index].core == "i", features.contains(.expand) {
                text = parts[index].with("I")
            }
            let margin = ranked.count > 1 ? through[index][ranked[1]] - through[index][ranked[0]] : .infinity
            var confidence = margin.isFinite ? 1 - exp(-max(margin, 0)) : 1
            // One letter is never enough to be sure by.
            if best.reading.kind == .initial { confidence = min(confidence, Self.surestInitial) }
            var alternates: [String] = []
            for other in ranked.dropFirst() {
                let reading = options[index][other].reading
                let alternate = reading.kind == .asTyped ? token.typed : styled(reading.text, like: token.typed, part: parts[index])
                if alternate != text, !alternates.contains(alternate) { alternates.append(alternate) }
            }
            words.append(YapSilentDecoding.Word(
                text, typed: token.typed, confidence: confidence,
                alternates: Array(alternates.prefix(YapFaultLineCandidate.maximumAlternates))))
            pieces.append(Piece(typed: token.typed, trailing: token.trailing, isSettled: best.isSettled))
        }
        // An "i" that is to be a capital is no reason to take the space away.
        guard hasExpansion else { return nil }

        let isCapitalized = !goesOn && words[0].text != lattice.tokens[0].typed && startsSentence(lattice, in: context)
        if isCapitalized {
            words[0].text = Self.capitalized(words[0].text)
            words[0].alternates = words[0].alternates.map { $0 == lattice.tokens[0].typed ? $0 : Self.capitalized($0) }
        }
        let text = zip(words, pieces).reduce(lattice.leading) { $0 + $1.0.text + $1.1.trailing }
        guard text != lattice.source else { return nil }
        return Read(
            leading: lattice.leading, pieces: pieces, decoding: YapSilentDecoding(text: text, words: words), isCapitalized: isCapitalized)
    }

    /// What the cheapest sentence costs with each of the readings in it: up to that word from the
    /// front, and from there on from the back. What one word says about the next is worked out as it
    /// is needed, both times, and not kept: all there is to hold is one number for each reading.
    private func costs(through options: [[Option]]) -> [[Double]] {
        var context = YapShorthandContext()
        func step(_ from: Option, _ to: Option) -> Double { -context.bonus(for: to.first, after: from.last) }

        var through = [options[0].map { $0.reading.cost - context.bonus(for: $0.first, after: nil) }]
        through.reserveCapacity(options.count)
        for index in options.indices.dropFirst() {
            through.append(options[index].map { to in
                var least = Double.infinity
                for (from, cost) in zip(options[index - 1], through[index - 1]) { least = min(least, cost + step(from, to)) }
                return to.reading.cost + least
            })
        }
        var after = [Double](repeating: 0, count: options[options.count - 1].count)
        for index in options.indices.reversed() {
            for place in after.indices { through[index][place] += after[place] }
            guard index > 0 else { break }
            after = options[index - 1].map { from in
                var least = Double.infinity
                for (to, cost) in zip(options[index], after) { least = min(least, step(from, to) + to.reading.cost + cost) }
                return least
            }
        }
        return through
    }

    /// Whether the first word begins a sentence, as far as anyone can tell from here.
    private func startsSentence(_ lattice: YapSentenceLattice, in context: YapSilentContext) -> Bool {
        let source = lattice.source
        // A sentence another lane made is not in the text yet: it goes in at the cursor.
        let before = context.before.hasSuffix(source) ? String(context.before.dropLast(source.count)) : context.before
        return YapAutoCapEvaluator.isSentenceStart(
            contextBefore: before + lattice.leading, startsAtFieldStart: context.startsAtFieldStart)
    }

    // MARK: Readings

    private enum Cost {
        static let stub = 0.3, nextStub = 0.9, learned = 0.1
        static let telegraph = 0.6, rank = 0.85, dropped = 0.1, name = 1.5
        /// Vowels that were typed are there because the word is written with them.
        static let keptVowel = 1.2
        static let asTyped = 6.0
        static let ill = 1.0
        static let initial = 1.0, initialRank = 0.6, initialAsTyped = 6.0
    }

    /// What a token may be short for. Empty when it is to stay as it is.
    private func readings(
        of token: YapShorthandToken, after previous: YapShorthandToken?, isFirst: Bool, features: Set<YapSilentFeature>
    ) -> [Option] {
        let core = token.core, short = core.lowercased()
        guard features.contains(.expand), !core.isEmpty, core.count <= YapSkeletonIndex.maximumLetters else { return [] }
        if features.contains(.stubs), let own = book.own(short), !own.isEmpty {
            return [Option(YapSilentReading(own, kind: .stub, cost: 0), isSettled: true)]
        }
        // Capitals are meant, but for the one a sentence begins with.
        switch YapKeyboardCorrectorEngine.casePattern(of: core) {
        case .lower: break
        case .title: guard isFirst else { return [] }
        case .upper, .mixed: return []
        }
        if previous?.isNumber == true, YapStubTable.units.contains(short) { return [] }
        if core.count == 1, let previous, YapStubTable.labels.contains(previous.core.lowercased()) { return [] }
        if YapStubTable.keptAsTyped.contains(short) || short == "a" || short == "i" { return [] }

        var found: [Option] = []
        func add(_ text: String, _ kind: YapSilentReading.Kind, _ cost: Double, isSettled: Bool = false) {
            guard !found.contains(where: { $0.reading.text == text }) else { return }
            found.append(Option(YapSilentReading(text, kind: kind, cost: cost), isSettled: isSettled))
        }
        if features.contains(.stubs) {
            if let learned = book.text(for: short) { add(learned, .stub, Cost.learned) }
            for (place, text) in YapStubTable.expansions(of: short).enumerated() {
                // With First-Letter Taps on, "c" is as likely another word. "u" is still "you".
                let isOpen = features.contains(.initials) && core.count == 1 && !["u", "r", "n"].contains(short)
                add(text, .stub, Cost.stub + Cost.nextStub * Double(place) + (isOpen ? Cost.initial : 0))
            }
        }
        guard token.isPlainWord else {
            return found.isEmpty ? [] : found + [Option(YapSilentReading(core, kind: .asTyped, cost: Cost.asTyped))]
        }
        let index = YapSkeletonIndex.english
        let isWord = index.entry(for: short) != nil || termKeys.contains(short)
        // "Ill be there": the one word that is nearly always the other when something is done after it.
        if short == "ill", features.contains(.telegraph) {
            return [
                Option(YapSilentReading(core, kind: .asTyped, cost: 0)), Option(YapSilentReading("I'll", kind: .spelling, cost: Cost.ill))
            ]
        }
        // A word that happens to be a stub has been handled by now. Any other is what it is.
        if found.isEmpty, isWord { return [] }
        if features.contains(.telegraph) {
            if let contraction = YapKeyboardCorrectorEngine.contractions[short] {
                return [Option(YapSilentReading(contraction, kind: .spelling, cost: 0), isSettled: true)]
            }
            if core.count > 1 { for (text, cost) in telegraphed(short, token: token, in: index) { add(text, .telegraph, cost) } }
        }
        if features.contains(.initials) {
            if core.count == 1, let letter = short.first {
                for match in index.commonest[letter] ?? [] {
                    add(match.word, .initial, Cost.initial + Cost.initialRank * Double(YapGlideLexicon.priorCost(rank: match.rank)))
                }
            } else if found.isEmpty, core.count <= Self.maximumRun {
                for (text, cost) in phrases(for: short, in: index) { add(text, .initial, cost) }
            }
        }
        guard !found.isEmpty else { return [] }
        let kept = found.sorted { $0.reading.cost < $1.reading.cost }.prefix(features.contains(.initials) ? 24 : Self.maximumReadings)
        return kept + [Option(YapSilentReading(core, kind: .asTyped, cost: core.count == 1 ? Cost.initialAsTyped : Cost.asTyped))]
    }

    private func telegraphed(_ short: String, token: YapShorthandToken, in index: YapSkeletonIndex) -> [(String, Double)] {
        // Most of what has a vowel after its first letter, and is no word Yap knows, is a name or
        // another language. Not so with a last "e", or when hardly anything is missing.
        let inner = short.utf8.dropFirst().filter(YapSkeletonIndex.isVowel).count
        let isNearlyWhole = inner > 0 && !(inner == 1 && short.last == "e")
        if isNearlyWhole, short.count < 5 { return [] }
        var found: [(String, Double)] = []
        for match in index.matches(for: short) where match.dropped > 0 && !YapShorthandSafety.isCoarse(match.word) {
            if isNearlyWhole, match.dropped > 2 || match.rank > 6_000 { continue }
            var cost = Cost.telegraph + Cost.rank * Double(YapGlideLexicon.priorCost(rank: match.rank)) + Cost.dropped * Double(match.dropped)
            cost += Cost.keptVowel * Double(inner)
            if YapShorthandSafety.kind(of: match.word) == .name { cost += Cost.name }
            found.append((match.word, cost))
        }
        if let letters = YapSkeletonIndex.letters(of: short) {
            for term in terms {
                guard term.utf8.first.map({ $0 | 0x20 }) == letters[0], term.utf8.allSatisfy({ $0 < 128 }),
                      let dropped = YapSkeletonIndex.dropped(from: term.utf8, leaving: letters), dropped > 0 else { continue }
                let rank = Double(YapGlideLexicon.priorCost(rank: YapGlideLexicon.userWordRank))
                found.append((term, Cost.telegraph + Cost.rank * rank + Cost.dropped * Double(dropped)))
            }
        }
        return Array(found.sorted { ($0.1, $0.0) < ($1.1, $1.0) }.prefix(Self.maximumReadings))
    }

    // MARK: First letters

    private static let maximumRun = 8

    /// A run of letters that is no word and short for none, read as the first letter of a word each.
    private func phrases(for run: String, in index: YapSkeletonIndex) -> [(String, Double)] {
        var context = YapShorthandContext()
        var beam: [(words: [String], cost: Double)] = [([], 0)]
        for letter in run {
            var words = (index.commonest[letter] ?? []).map { ($0.word, Double(YapGlideLexicon.priorCost(rank: $0.rank))) }
            for text in YapStubTable.expansions(of: String(letter)) where !words.contains(where: { $0.0 == text }) { words.append((text, 0.3)) }
            if letter == "a" { words.append(("a", 0.1)) }
            if letter == "i" { words.append(("I", 0)) }
            guard !words.isEmpty else { return [] }
            beam = Array(beam.flatMap { path in
                words.map { word, rank in
                    let bonus = context.bonus(for: YapGlideContext.key(word), after: path.words.last.map(YapGlideContext.key))
                    return (path.words + [word], path.cost + Cost.initialRank * rank - bonus)
                }
            }.sorted { $0.cost < $1.cost }.prefix(12))
        }
        // However well they go together, they were guessed from one letter each.
        return beam.prefix(3).map { ($0.words.joined(separator: " "), Cost.initial + 2 + max($0.cost - beam[0].cost, 0)) }
    }

    // MARK: Style

    private func styled(_ text: String, like typed: String, part: YapShorthandToken) -> String {
        guard text != typed else { return typed }
        // Another lane's reading has the marks round the word in it already.
        let hasMarks = text.count > part.leading.count + part.trailing.count
            && text.hasPrefix(part.leading) && text.hasSuffix(part.trailing)
        let bare = hasMarks ? String(text.dropFirst(part.leading.count).dropLast(part.trailing.count)) : text
        let text = YapKeyboardCorrectorEngine.apostrophe(bare, curly: prefersCurlyApostrophe)
        let isTitle = YapKeyboardCorrectorEngine.casePattern(of: part.core) == .title
        return part.with(isTitle ? Self.capitalized(text) : text)
    }

    static func core(_ text: String) -> String { YapShorthandToken(text).core }

    static func capitalized(_ text: String) -> String {
        guard let place = text.firstIndex(where: \.isLetter), text[..<place].allSatisfy({ !$0.isNumber }) else { return text }
        return text[..<place] + text[place].uppercased() + text[text.index(after: place)...]
    }
}

/// Words that autocorrect leaves alone, since a flick on Space writes them out. Under Privacy Lock
/// it does not, and there are none.
public struct YapShorthandTokenGuard: YapSilentTokenGuard, YapRedactedDebugOutput {
    private let allowsStubs: Bool
    private let allowsTelegraph: Bool
    private let own: Set<String>

    public var redactedSummary: String { "YapShorthandTokenGuard(\(own.count) of the user's)" }

    /// `nil` where nothing is protected.
    public init?(gate: YapSilentGate, book: YapStubBook) {
        allowsStubs = gate.allows(YapSilentFeature.stubs)
        allowsTelegraph = gate.allows(YapSilentFeature.telegraph)
        guard !gate.isPrivacyLocked, allowsStubs || allowsTelegraph else { return nil }
        own = allowsStubs ? Set((book.own + book.learned).map(\.short)) : []
    }

    public func protects(_ word: String) -> Bool {
        let short = word.lowercased()
        if allowsStubs, own.contains(short) || YapStubTable.contains(short) { return true }
        guard allowsTelegraph, short.count > 1, !YapStubTable.keptAsTyped.contains(short),
              short.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 && !YapSkeletonIndex.isVowel($0) }) else { return false }
        // "My" and "why" have no vowel either, and are short for nothing.
        return YapSkeletonIndex.english.entry(for: short) == nil
    }
}
