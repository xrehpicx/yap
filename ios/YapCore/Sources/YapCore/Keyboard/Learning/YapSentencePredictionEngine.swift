import Foundation

/// The rest of a sentence, or a whole one, to offer.
public struct YapSentenceCandidate: Equatable, Hashable, Sendable {
    public enum Source: String, Sendable {
        /// Something the user has written before.
        case personal
        /// Something heard or dictated lately, or still to be done.
        case ambient
        /// Put together from the words the user usually writes one after another.
        case markov
        /// One of Yap's own everyday sentences.
        case starter
    }

    /// What goes into the text, without a space before or after it.
    public var text: String
    public var source: Source
    /// Higher is likelier. Only comparable within one list.
    public var score: Double

    public init(text: String, source: Source, score: Double) {
        self.text = text
        self.source = source
        self.score = score
    }
}

/// Finishes sentences: with what this user has written before, what was heard or dictated
/// lately, the words they usually write one after another, and a few hundred everyday
/// sentences for before there is any of that.
///
/// **Learning.** A finished sentence of three to twelve words is kept, and counts for more
/// each time it is written or picked, and for less each time it is taken back out. What it
/// counts for halves every 30 days. A sentence that holds anything like a password, a code, an
/// address or a link is never kept.
///
/// **Privacy.** The contract is `YapPersonalKeyboardModel`'s. Every method that learns asks
/// whether the field is sensitive, and does nothing if it is, if Privacy Lock is on or if
/// learning is off. Turning Privacy Lock on wipes everything of the user's from memory at
/// once, Ambient's phrases too, and nothing is read or written while it is on: all that is
/// left to offer then is Yap's own sentences. Nothing here goes over the network.
///
/// **Size.** 600 sentences at the most, under 300 KB on disk. The ones that count least go.
///
/// **Threads.** One lock guards everything. `init`, `refresh`, `flush` and
/// `resetAllLearnedData` touch the disk, and nothing else does.
public final class YapSentencePredictionEngine: @unchecked Sendable {
    /// The most sentences that are kept.
    public static let maximumPhrases = 600
    /// How long a sentence is, in words, to be worth keeping.
    public static let learnedWordRange = 3...12
    /// The most phrases of Ambient's that are held.
    public static let maximumAmbientPhrases = 60
    static let maximumPhraseBytes = 160
    static let halfLife: TimeInterval = 30 * 86_400
    /// No file this type writes comes near this. A larger one is not read.
    static let maximumFileBytes = 1_000_000

    /// A sentence of the user's, and what became of it.
    struct Learned: Equatable {
        var phrase: YapSentencePhrase
        /// How often it was written, picked from the bar, and taken back out. They only ever
        /// go up, so that two processes can put theirs together by taking the higher.
        var uses = 0
        var accepts = 0
        var rejects = 0
        /// Seconds since 2001.
        var lastUsed: Double
        /// Where it was written, if the caller said.
        var context: String?

        private static let countLimit = 1_000

        mutating func count(_ field: WritableKeyPath<Learned, Int>) {
            self[keyPath: field] = min(self[keyPath: field] + 1, Self.countLimit)
        }

        /// What it counts for before time has its say. At zero or under it is not offered.
        var net: Int { uses + 2 * accepts - 3 * rejects }

        func weight(at now: Double) -> Double {
            let age = max(now - lastUsed, 0)
            return Double(net) * exp2(-age / YapSentencePredictionEngine.halfLife)
        }
    }

    private struct Ambient {
        var phrase: YapSentencePhrase
        /// It is a thing to do, and can follow "let's".
        var isAction: Bool
    }

    /// Where the sentences are kept. `nil` keeps them in memory only.
    public let storageURL: URL?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// Held for the whole of a read or write of the file. Taken before `lock`.
    private let diskLock = NSLock()
    private let flushQueue = DispatchQueue(label: "app.yap.keyboard.sentences", qos: .utility)

    // Guarded by `lock`.
    private var learned: [UInt64: Learned] = [:]
    private var ambient: [Ambient] = []
    private var learningEnabled: Bool
    private var privacyLocked: Bool
    private var usesAmbient: Bool
    private var wordModel: YapPersonalKeyboardModel?
    private var currentEpoch = 0
    private var hasUnsavedChanges = false
    /// Privacy Lock emptied `learned`, and the file has not been taken in again since.
    private var wasWipedByLock = false

    // Guarded by `diskLock`.
    /// The reset that `learned` comes after. `nil` for none so far.
    private var resetID: UUID?
    /// A reset that could not be written. Until it is, the file is neither read nor added to.
    private var resetIsPending = false

    /// How long to wait for another process that is using the file, in seconds. Set before the
    /// engine is shared.
    var fileLockTimeout: TimeInterval = 2

    /// Reads what was saved, if anything. A few milliseconds: make it off the main thread.
    ///
    /// - Parameters:
    ///   - loadsNow: `false` reads nothing, and can be made anywhere. `load(from:)` or `refresh`
    ///     reads it later.
    ///   - now: The clock the weights fade by. Tests pass their own.
    public init(
        storageURL: URL?,
        isLearningEnabled: Bool = true,
        isPrivacyLocked: Bool = false,
        useAmbientContextForPredictions: Bool = true,
        loadsNow: Bool = true,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.storageURL = storageURL
        self.now = now
        learningEnabled = isLearningEnabled
        privacyLocked = isPrivacyLocked
        usesAmbient = useAmbientContextForPredictions
        if loadsNow { refresh() }
    }

    /// Where the sentences live inside the shared container: beside the words the keyboard
    /// has learned.
    public static func storageURL(inContainer container: URL) -> URL {
        container
            .appendingPathComponent("KeyboardLearning", isDirectory: true)
            .appendingPathComponent("sentence-model.json", isDirectory: false)
    }

    // MARK: - Privacy

    /// The user's own switch. Off, no sentence is learned and none learned or heard is offered.
    /// What is already known stays until `resetAllLearnedData()`; Ambient's phrases are dropped
    /// from memory until learning is turned back on and they are handed over again.
    public var isLearningEnabled: Bool {
        get { lock.withLock { learningEnabled } }
        set {
            lock.withLock {
                guard learningEnabled != newValue else { return }
                learningEnabled = newValue
                currentEpoch += 1
                if !newValue { ambient = [] }
            }
        }
    }

    /// Yap's Privacy Lock. The moment it goes on, every sentence learned and everything of
    /// Ambient's is wiped from memory, saved or not. What was saved is left alone and not read
    /// while locked; the first `refresh` or `flush` after that takes it in again. Ambient's
    /// phrases have to be handed over again.
    public var isPrivacyLocked: Bool {
        get { lock.withLock { privacyLocked } }
        set {
            lock.withLock {
                guard privacyLocked != newValue else { return }
                privacyLocked = newValue
                currentEpoch += 1
                guard newValue else { return }
                learned = [:]
                ambient = []
                hasUnsavedChanges = false
                wasWipedByLock = true
            }
        }
    }

    /// "Use Ambient context for predictions". Off, what was handed over is let go at once.
    public var useAmbientContextForPredictions: Bool {
        get { lock.withLock { usesAmbient } }
        set {
            lock.withLock {
                usesAmbient = newValue
                if !newValue { ambient = [] }
            }
        }
    }

    /// Whether a sentence written in a field may be learned right now.
    public func allowsLearning(isSensitiveField: Bool) -> Bool {
        lock.withLock { !isSensitiveField && learningEnabled && !privacyLocked }
    }

    /// The epoch, and whether what is typed right now may be learned. The epoch goes up with
    /// each reset and each time Privacy Lock or learning goes on or off: what was typed in one
    /// is never learned in another.
    var learningConditions: (epoch: Int, allowsLearning: Bool) {
        lock.withLock { (currentEpoch, learningEnabled && !privacyLocked) }
    }

    /// The user's words and what follows what, for sentences put together from them. It has
    /// its own Privacy Lock and its own switch, and hands out nothing where they forbid it.
    public var personalModel: YapPersonalKeyboardModel? {
        get { lock.withLock { wordModel } }
        set { lock.withLock { wordModel = newValue } }
    }

    // MARK: - Learning

    /// The user finished a sentence. One longer than twelve words is kept in the parts its
    /// commas make of it.
    ///
    /// - Parameter contextKey: Where it was written, if that is worth telling apart (work and
    ///   home, one app and another). A sentence counts for a little more where it came from.
    /// - Returns: whether anything of it was learned.
    @discardableResult
    public func recordSentence(_ sentence: String, contextKey: String? = nil, isSensitiveField: Bool = false) -> Bool {
        guard allowsLearning(isSensitiveField: isSensitiveField), YapSentenceText.isHarmless(sentence) else { return false }
        let phrases = Self.clauses(of: sentence)
        guard !phrases.isEmpty else { return false }
        return learn(isSensitiveField: isSensitiveField) { time in
            for phrase in phrases {
                note(phrase, \.uses, at: time)
                if let contextKey { learned[phrase.id]?.context = String(contextKey.prefix(40)) }
            }
            return true
        }
    }

    /// The user picked `text`, offered after `contextBefore`. It is offered sooner from now on.
    public func noteAccepted(_ text: String, after contextBefore: String, isSensitiveField: Bool = false) {
        judge(text, after: contextBefore, \.accepts, isSensitiveField: isSensitiveField)
    }

    /// The user took `text` straight back out. It is not offered there again until they have
    /// written it often enough to make up for it.
    public func noteRejected(_ text: String, after contextBefore: String, isSensitiveField: Bool = false) {
        judge(text, after: contextBefore, \.rejects, isSensitiveField: isSensitiveField)
    }

    /// Counts for every sentence that would have given `text` here. Where there is none (it
    /// was Ambient's, or Yap's own), it becomes one of the user's, with the words before it.
    private func judge(
        _ text: String, after contextBefore: String, _ field: WritableKeyPath<Learned, Int>, isSensitiveField: Bool
    ) {
        guard let picked = YapSentencePhrase(text) else { return }
        let open = YapSentenceText.openWords(in: contextBefore)
        let tail = open.map(\.hash)
        learn(isSensitiveField: isSensitiveField) { time in
            let givers = learned.filter { _, entry in
                Self.gives(entry.phrase, picked.hashes, after: tail)
            }.map(\.key)
            for id in givers {
                learned[id]?.count(field)
                learned[id]?.lastUsed = time
            }
            if !givers.isEmpty { return true }
            guard let whole = Self.joining(open, picked), YapSentenceText.isHarmless(whole.text) else { return false }
            note(whole, field, at: time)
            return true
        }
    }

    private static func gives(_ phrase: YapSentencePhrase, _ words: [UInt64], after tail: [UInt64]) -> Bool {
        if tail.isEmpty { return phrase.hashes == words }
        guard phrase.wordCount > words.count, let match = phrase.match(tail) else { return false }
        return phrase.hashes[match.next...] == words[...]
    }

    /// `picked` with the last three words before it, or fewer where it is long.
    private static func joining(_ open: [YapSentenceText.Word], _ picked: YapSentencePhrase) -> YapSentencePhrase? {
        let room = max(learnedWordRange.upperBound - picked.wordCount, 0)
        let lead = open.suffix(min(3, room)).map(\.text)
        guard let whole = YapSentencePhrase((lead + [picked.text]).joined(separator: " ")),
              whole.wordCount >= 2, whole.text.utf8.count <= maximumPhraseBytes
        else { return nil }
        return whole
    }

    /// Call inside `learn`.
    private func note(_ phrase: YapSentencePhrase, _ field: WritableKeyPath<Learned, Int>, at time: Double) {
        let id = phrase.id
        var entry = learned[id] ?? Learned(phrase: phrase, lastUsed: time)
        // As it was written last.
        entry.phrase = phrase
        entry.count(field)
        entry.lastUsed = max(entry.lastUsed, time)
        learned[id] = entry
        Self.makeRoom(in: &learned, at: time)
    }

    /// The only way anything is learned: the three conditions are checked here, once.
    @discardableResult
    private func learn(isSensitiveField: Bool, _ body: (Double) -> Bool) -> Bool {
        let time = now().timeIntervalSinceReferenceDate
        return lock.withLock {
            guard !isSensitiveField, learningEnabled, !privacyLocked, body(time) else { return false }
            hasUnsavedChanges = true
            return true
        }
    }

    /// Drops a twentieth of the sentences when there are too many: the ones that count least,
    /// and of those the ones not used for longest.
    private static func makeRoom(in learned: inout [UInt64: Learned], at time: Double) {
        guard learned.count > maximumPhrases else { return }
        let order = learned.map { (id: $0.key, weight: $0.value.weight(at: time), last: $0.value.lastUsed) }
            .sorted { ($0.weight, $0.last, $0.id) < ($1.weight, $1.last, $1.id) }
        let excess = learned.count - maximumPhrases + maximumPhrases / 20
        for entry in order.prefix(excess) { learned[entry.id] = nil }
    }

    /// The sentences in `text` that are worth keeping.
    static func clauses(of text: String) -> [YapSentencePhrase] {
        var found: [YapSentencePhrase] = []
        for sentence in sentences(in: text) {
            guard let whole = YapSentencePhrase(sentence) else { continue }
            if whole.wordCount <= learnedWordRange.upperBound {
                found.append(whole)
            } else {
                found += sentence.split(whereSeparator: { ",;:—–".contains($0) }).compactMap { YapSentencePhrase(String($0)) }
            }
        }
        return found.filter {
            learnedWordRange.contains($0.wordCount) && $0.text.utf8.count <= maximumPhraseBytes
                // Shouted once is not how it is written.
                && YapKeyboardCorrectorEngine.casePattern(of: $0.text) != .upper
        }
    }

    private static func sentences(in text: String) -> [String] {
        var found: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            var sentence: [Substring] = []
            for word in line.split(whereSeparator: \.isWhitespace) {
                sentence.append(word)
                guard let last = word.last, YapTextClass.sentenceTerminators.contains(last),
                      last != "." || !YapAutoCapEvaluator.isNonTerminalPeriod(word)
                else { continue }
                found.append(sentence.joined(separator: " "))
                sentence = []
            }
            if !sentence.isEmpty { found.append(sentence.joined(separator: " ")) }
        }
        return found
    }

    /// How many sentences are known.
    public var learnedCount: Int { lock.withLock { learned.count } }
    /// How many phrases of Ambient's are held.
    public var ambientCount: Int { lock.withLock { ambient.count } }

    // MARK: - Ambient

    /// What was heard, dictated or left to be done lately, the newest or most pressing first:
    /// what `extractAmbientPhrases(from:)` returns. It takes the place of what was handed over
    /// before, and is only ever held in memory. Ignored under Privacy Lock, with
    /// `isLearningEnabled` off, and with `useAmbientContextForPredictions` off.
    public func updateAmbientContext(snippets: [String]) {
        let epoch: Int? = lock.withLock { usesAmbient && learningEnabled && !privacyLocked ? currentEpoch : nil }
        guard let epoch else { return }
        var found: [Ambient] = []
        var seen = Set<UInt64>()
        for snippet in snippets.prefix(Self.maximumAmbientPhrases * 2) where found.count < Self.maximumAmbientPhrases {
            guard YapSentenceText.isHarmless(snippet) else { continue }
            for sentence in Self.sentences(in: snippet).prefix(3) {
                guard let phrase = Self.ambientPhrase(sentence), seen.insert(phrase.phrase.id).inserted else { continue }
                found.append(phrase)
            }
        }
        let held = Array(found.prefix(Self.maximumAmbientPhrases))
        lock.withLock {
            // Whatever ended the epoch may have been there to have this forgotten.
            guard currentEpoch == epoch, usesAmbient, learningEnabled, !privacyLocked else { return }
            ambient = held
        }
    }

    /// A sentence without what leads up to it: "We need to ship Build 15 tonight" is something
    /// to do, "ship Build 15 tonight", whoever has to do it.
    private static func ambientPhrase(_ sentence: String) -> Ambient? {
        var text = sentence.replacingOccurrences(of: "’", with: "'")
        var isAction = false
        var isShorter = true
        while isShorter {
            isShorter = false
            for lead in YapSentenceStarters.leads {
                guard let end = text.range(of: lead + " ", options: [.caseInsensitive, .anchored])?.upperBound else { continue }
                text = String(text[end...])
                isAction = true
                isShorter = true
                break
            }
        }
        guard let phrase = YapSentencePhrase(YapSentenceText.opening(text, isCapital: false)),
              (2...14).contains(phrase.wordCount), phrase.text.utf8.count <= maximumPhraseBytes
        else { return nil }
        let first = YapSentenceText.key(phrase.text.prefix { $0 != " " })
        return Ambient(phrase: phrase, isAction: isAction || YapSentenceStarters.actionVerbs.contains(first))
    }

    // MARK: - Predicting

    /// Sentences, or the rest of one, to go in after `contextBefore`, likeliest first. A word
    /// at the very end counts as finished, whether or not there is a space after it.
    ///
    /// - Parameters:
    ///   - startsSentence: Whether a sentence begins at the cursor. `nil` works it out, taking
    ///     `contextBefore` for the whole of the text.
    ///   - isSensitiveField: Only Yap's own sentences are offered.
    public func predictions(
        after contextBefore: String,
        limit: Int = 3,
        startsSentence: Bool? = nil,
        contextKey: String? = nil,
        isSensitiveField: Bool = false
    ) -> [YapSentenceCandidate] {
        guard limit > 0 else { return [] }
        let starts = startsSentence
            ?? YapAutoCapEvaluator.isSentenceStart(contextBefore: contextBefore, startsAtFieldStart: true)
        let open = starts ? [] : YapSentenceText.openWords(in: contextBefore)
        guard starts || !open.isEmpty else { return [] }
        let tail = open.map(\.hash)
        let time = now().timeIntervalSinceReferenceDate

        var found: [YapSentenceCandidate] = []
        /// What the user made of a sentence of Ambient's or Yap's own offered here before.
        var verdicts: [UInt64: Int] = [:]
        var words: YapPersonalKeyboardModel?
        lock.withLock {
            guard !privacyLocked, !isSensitiveField else { return }
            words = learningEnabled ? wordModel : nil
            if learningEnabled {
                for (id, entry) in learned {
                    if entry.rejects > 0 { verdicts[id] = entry.net }
                    guard let candidate = Self.personal(entry, after: open, tail, contextKey: contextKey, at: time) else { continue }
                    found.append(candidate)
                }
                if usesAmbient {
                    for (place, entry) in ambient.enumerated() {
                        guard let candidate = Self.heard(entry, at: place, of: ambient.count, after: open, tail) else { continue }
                        found.append(candidate)
                    }
                }
            }
        }
        if let words { found += Self.rollouts(after: open, with: words) }
        found += Self.starters(after: open, tail)

        found.sort { $0.score != $1.score ? $0.score > $1.score : $0.text < $1.text }
        var seen = Set<UInt64>()
        var best: [YapSentenceCandidate] = []
        for candidate in found where best.count < limit {
            guard let phrase = YapSentencePhrase(candidate.text), seen.insert(phrase.id).inserted else { continue }
            if candidate.source != .personal, !verdicts.isEmpty,
               let whole = Self.joining(open, phrase), verdicts[whole.id] ?? 1 <= 0 {
                continue
            }
            var shown = candidate
            shown.text = YapSentenceText.opening(candidate.text, isCapital: starts)
            best.append(shown)
        }
        return best
    }

    /// One word alone is only enough to go on when it says something, or when a sentence
    /// begins with it here and in the phrase.
    private static func isTelling(_ match: YapSentencePhrase.Match, after open: [YapSentenceText.Word]) -> Bool {
        if match.length > 1 { return true }
        guard let last = open.last else { return false }
        if beginsPhrase(match, after: open) { return true }
        return !YapSentenceStarters.functionWords.contains(last.key)
    }

    private static func beginsPhrase(_ match: YapSentencePhrase.Match, after open: [YapSentenceText.Word]) -> Bool {
        guard match.isFromStart else { return false }
        let before = open.dropLast(match.length)
        guard let word = before.last else { return true }
        return YapSentenceStarters.connectors.contains(word.key) || word.text.last == ","
    }

    private static func personal(
        _ entry: Learned, after open: [YapSentenceText.Word], _ tail: [UInt64], contextKey: String?, at time: Double
    ) -> YapSentenceCandidate? {
        guard entry.net > 0 else { return nil }
        let weight = entry.weight(at: time)
        let habit: Double = log2(1 + weight)
        var score: Double = 1 + 0.5 * habit
        if let contextKey, entry.context == String(contextKey.prefix(40)) { score += 0.15 }
        if open.isEmpty {
            // With nothing typed there is only habit to go by: once is not one.
            guard entry.uses > 1 || entry.accepts > 0 else { return nil }
            return YapSentenceCandidate(text: entry.phrase.text, source: .personal, score: score)
        }
        guard let match = entry.phrase.match(tail), isTelling(match, after: open) else { return nil }
        guard entry.phrase.wordCount - match.next > 1 || match.length > 1 else { return nil }
        let further = Double(match.length - 1)
        score += 0.35 * further
        return YapSentenceCandidate(text: entry.phrase.continuation(from: match.next), source: .personal, score: score)
    }

    private static func heard(
        _ entry: Ambient, at place: Int, of count: Int, after open: [YapSentenceText.Word], _ tail: [UInt64]
    ) -> YapSentenceCandidate? {
        guard !open.isEmpty else { return nil }
        // The order they came in settles a tie: the newest first.
        let age = Double(place) / Double(max(count, 1))
        let recency: Double = 0.05 * (1 - age)
        let topics = open.dropLast().suffix(8).filter { !YapSentenceStarters.functionWords.contains($0.key) && $0.key.count > 2 }
        let shared = topics.filter { entry.phrase.hashes.contains($0.hash) }.count
        let topical: Double = 0.15 * Double(min(shared, 3))
        let bonus = topical + recency
        if let match = entry.phrase.match(tail), isTelling(match, after: open), entry.phrase.wordCount - match.next > 1 {
            let further = Double(match.length - 1)
            let score: Double = 0.95 + 0.15 * further + bonus
            return YapSentenceCandidate(text: entry.phrase.continuation(from: match.next), source: .ambient, score: score)
        }
        guard leadsUp(open, toAction: entry.isAction) else { return nil }
        return YapSentenceCandidate(text: entry.phrase.text, source: .ambient, score: 0.9 + bonus)
    }

    /// Whether the words before the cursor ask for something to do ("let's", "we need to",
    /// "can you") or for what it is about.
    private static func leadsUp(_ open: [YapSentenceText.Word], toAction isAction: Bool) -> Bool {
        guard let last = open.last?.key else { return false }
        if YapSentenceStarters.topicCues.contains(last) { return true }
        guard isAction else { return false }
        let before = open.dropLast().last?.key ?? ""
        if last == "to" { return YapSentenceStarters.actionCuesBeforeTo.contains(before) }
        if YapSentenceStarters.actionCues.contains(last) { return true }
        // "can you", which is a question, and not "I think you".
        return YapSentenceStarters.subjects.contains(last) && open.count == 2
            && ["can", "could", "should", "will", "would"].contains(before)
    }

    /// Three to five words the user usually writes one after another from here.
    private static func rollouts(
        after open: [YapSentenceText.Word], with model: YapPersonalKeyboardModel
    ) -> [YapSentenceCandidate] {
        guard let last = open.last else { return [] }
        let before = open.dropLast().last?.key
        let openings = model.nextWords(after: last.key, beforePrevious: before, limit: 2)
        return openings.enumerated().compactMap { place, first in
            var chain = [first]
            var used: Set<String> = [last.key, YapSentenceText.key(first)]
            var previous = (last.key, first)
            while chain.count < 5 {
                let next = model.nextWords(after: previous.1, beforePrevious: previous.0, limit: 2)
                // The same word twice is a circle and not a sentence.
                guard let word = next.first(where: { !used.contains(YapSentenceText.key($0)) }) else { break }
                chain.append(word)
                used.insert(YapSentenceText.key(word))
                previous = (previous.1, word)
            }
            // Not left hanging on "and the".
            while let end = chain.last, YapSentenceStarters.danglingWords.contains(YapSentenceText.key(end)) { chain.removeLast() }
            guard chain.count > 2 else { return nil }
            let rank = Double(place), length = Double(chain.count)
            let score: Double = 0.8 - 0.04 * rank + 0.01 * length
            return YapSentenceCandidate(text: chain.joined(separator: " "), source: .markov, score: score)
        }
    }

    private static func starters(after open: [YapSentenceText.Word], _ tail: [UInt64]) -> [YapSentenceCandidate] {
        let phrases = YapSentenceStarters.phrases
        // The order of the list settles what nothing else does.
        let count = Double(max(phrases.count, 1))
        func order(_ place: Int) -> Double { 0.1 * (Double(place) / count) }
        guard !open.isEmpty else {
            return phrases.prefix(YapSentenceStarters.openerCount).enumerated().map { place, phrase in
                YapSentenceCandidate(text: phrase.text, source: .starter, score: 0.5 - order(place))
            }
        }
        return phrases.enumerated().compactMap { place, phrase in
            guard let match = phrase.match(tail), phrase.wordCount - match.next > 1 || match.length > 1,
                  match.length > 1 || beginsPhrase(match, after: open)
            else { return nil }
            let length = Double(match.length)
            let score: Double = 0.4 + 0.1 * length - order(place)
            return YapSentenceCandidate(text: phrase.continuation(from: match.next), source: .starter, score: score)
        }
    }

    // MARK: - Disk

    /// What the file holds. A build that does not know the version leaves it alone.
    private struct File: Codable {
        struct Entry: Codable {
            var text: String
            var uses: Int
            var accepts: Int
            var rejects: Int
            var lastUsed: Double
            var context: String?
        }

        static let currentVersion = 1
        var version = File.currentVersion
        var resetID: UUID?
        var sentences: [Entry] = []
    }

    /// Catches up with the disk: forgets everything if another process reset the sentences,
    /// and takes in what it added. Call it when the keyboard appears.
    public func refresh() {
        diskLock.lock()
        defer { diskLock.unlock() }
        try? withFile { url in try catchUp(url) }
    }

    /// Writes what has changed since the last write, together with what another process wrote
    /// in the meantime.
    ///
    /// - Returns: whether anything was written.
    @discardableResult
    public func flush() throws -> Bool {
        diskLock.lock()
        defer { diskLock.unlock() }
        guard lock.withLock({ hasUnsavedChanges }) else { return false }
        return try withFile { url in
            try catchUp(url)
            let snapshot: [Learned]? = lock.withLock {
                // Another process reset the sentences, or Privacy Lock wiped them.
                guard hasUnsavedChanges, !privacyLocked, !wasWipedByLock else { return nil }
                hasUnsavedChanges = false
                return Array(learned.values)
            }
            guard let snapshot else { return false }
            do {
                try write(snapshot, to: url)
            } catch {
                lock.withLock { hasUnsavedChanges = !privacyLocked }
                throw error
            }
            return true
        } ?? false
    }

    /// Saves off the calling thread, for when the keyboard goes away.
    public func flushInBackground() {
        guard storageURL != nil, lock.withLock({ hasUnsavedChanges }) else { return }
        #if os(iOS)
        // An extension is suspended moments after its keyboard goes away: this asks for the
        // few milliseconds the write takes.
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving keyboard sentences") { [weak self] expired in
            guard !expired else { return }
            _ = try? self?.flush()
        }
        #else
        flushQueue.async { [weak self] in _ = try? self?.flush() }
        #endif
    }

    /// Forgets every sentence, in memory and on disk, at once. Works whatever the privacy
    /// settings are. The file that is left says only that there was a reset, so that another
    /// process with the old sentences in memory forgets them too and does not write them back.
    ///
    /// - Returns: whether the reset is complete. On `false`, tell the user and offer to try
    ///   again: memory is wiped either way, and this engine leaves the file alone and tries
    ///   the reset again on each `refresh` and `flush`.
    @discardableResult
    public func resetAllLearnedData() -> Bool {
        diskLock.lock()
        defer { diskLock.unlock() }
        lock.withLock {
            learned = [:]
            hasUnsavedChanges = false
            currentEpoch += 1
        }
        guard storageURL != nil else { return true }
        resetIsPending = true
        return (try? withFile { url in try reset(url) }) != nil
    }

    /// Runs `work` while no other process, and no other engine in this one, uses the file.
    /// `nil` where there is no file to keep. Call with `diskLock` held.
    private func withFile<T>(_ work: (URL) throws -> T) throws -> T? {
        guard let storageURL else { return nil }
        return try YapLearningFileLock.withLock(
            for: storageURL, and: [], timeout: fileLockTimeout, setUpFolder: YapPersonalKeyboardModel.setUpFolder
        ) { try work(storageURL) }
    }

    /// Call inside `withFile`.
    private func reset(_ url: URL) throws {
        let id = UUID()
        try save(File(resetID: id), to: url)
        resetID = id
        resetIsPending = false
    }

    /// Call inside `withFile`.
    private func catchUp(_ url: URL) throws {
        if resetIsPending { try reset(url) }
        // Under Privacy Lock what was saved stays on the disk.
        guard !lock.withLock({ privacyLocked }) else { return }
        let file = try read(url)
        let time = now().timeIntervalSinceReferenceDate
        let isAfterAnotherReset = file.resetID != resetID
        resetID = file.resetID
        lock.withLock {
            if isAfterAnotherReset {
                learned = [:]
                hasUnsavedChanges = false
                currentEpoch += 1
            }
            // The lock went on while the file was being read. It is read again after it.
            guard !privacyLocked else { return }
            wasWipedByLock = false
            for entry in file.sentences {
                guard let theirs = Self.learned(from: entry) else { continue }
                let id = theirs.phrase.id
                guard var ours = learned[id] else {
                    learned[id] = theirs
                    continue
                }
                if theirs.lastUsed > ours.lastUsed {
                    ours.phrase = theirs.phrase
                    ours.context = theirs.context
                    ours.lastUsed = theirs.lastUsed
                }
                ours.uses = max(ours.uses, theirs.uses)
                ours.accepts = max(ours.accepts, theirs.accepts)
                ours.rejects = max(ours.rejects, theirs.rejects)
                learned[id] = ours
            }
            Self.makeRoom(in: &learned, at: time)
        }
    }

    /// `nil` for an entry this type would not have written.
    private static func learned(from entry: File.Entry) -> Learned? {
        guard entry.text.utf8.count <= maximumPhraseBytes, let phrase = YapSentencePhrase(entry.text),
              (2...learnedWordRange.upperBound).contains(phrase.wordCount), entry.lastUsed.isFinite
        else { return nil }
        let counts = [entry.uses, entry.accepts, entry.rejects].map { min(max($0, 0), 1_000) }
        return Learned(
            phrase: phrase, uses: counts[0], accepts: counts[1], rejects: counts[2],
            lastUsed: entry.lastUsed, context: entry.context
        )
    }

    /// An empty one when there is no file, and in the place of one that makes no sense: the
    /// next save writes over that. Throws when there is one that cannot be read, or that a
    /// later build wrote.
    private func read(_ url: URL) throws -> File {
        let data: Data
        do {
            let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
            guard (size?.intValue ?? 0) <= Self.maximumFileBytes else { return File(resetID: resetID) }
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return File(resetID: resetID)
        } catch {
            throw YapPersonalKeyboardModel.StorageError.unreadable
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return File(resetID: resetID) }
        guard file.version <= File.currentVersion else { throw YapPersonalKeyboardModel.StorageError.unreadable }
        return file
    }

    private func write(_ sentences: [Learned], to url: URL) throws {
        let entries = sentences.sorted { ($0.lastUsed, $0.phrase.text) > ($1.lastUsed, $1.phrase.text) }.map { entry in
            File.Entry(
                text: entry.phrase.text, uses: entry.uses, accepts: entry.accepts, rejects: entry.rejects,
                lastUsed: entry.lastUsed.rounded(), context: entry.context
            )
        }
        try save(File(resetID: resetID, sentences: entries), to: url)
    }

    /// Atomic, and unreadable while the iPhone is locked.
    private func save(_ file: File, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(file).write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}
