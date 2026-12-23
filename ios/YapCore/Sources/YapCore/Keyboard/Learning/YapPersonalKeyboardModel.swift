import Foundation

/// A term to add to the user's vocabulary, written the way it should be typed.
public struct YapVocabularyTerm: Equatable, Hashable, Sendable {
    public var text: String
    /// How often it was seen.
    public var count: Int

    public init(text: String, count: Int = 1) {
        self.text = text
        self.count = count
    }
}

/// What the keyboard has learned from this user, on this device and nowhere else.
///
/// It keeps words, pairs and triples of words, which swiped words were corrected to what,
/// where the thumbs land on each key, which autocorrections were refused, and which emoji
/// follow which words. Sentences are not kept here (`YapSentencePredictionEngine` keeps those),
/// and nothing here goes over the network.
///
/// **Privacy.** Every method that learns asks whether the field is sensitive, and does
/// nothing if it is, if Privacy Lock is on, or if learning is switched off. Turning Privacy
/// Lock on also wipes everything here from memory. While learning is only switched off,
/// words, swipe habits and emoji are kept but not handed out; the words the user stopped Yap
/// correcting and the thumb drift still apply, as neither shows anything.
///
/// **Size.** Every table has a fixed capacity and drops what counts least when it is full.
/// Full, it takes under 1.5 MB (`approximateByteCount`).
///
/// **Threads.** One lock guards everything, so the main thread and the QuickType queue can
/// share one instance. Learning a word is a few binary searches. Only `flush`, `refresh`,
/// `resetAllLearnedData` and `init` touch the disk.
public final class YapPersonalKeyboardModel: @unchecked Sendable {
    /// The most of each kind that is kept.
    ///
    /// The defaults are also the most there can be. Whatever a limit is set to, it is brought
    /// into its range, so no caller can make the model outgrow its size.
    public struct Limits: Equatable, Sendable {
        public static let unigramRange = 4...10_000
        public static let bigramRange = 1...25_000
        public static let trigramRange = 1...15_000
        public static let swipeCorrectionRange = 1...512
        public static let refusalRange = 1...1_000
        public static let emojiRange = 1...512

        public var unigrams: Int { didSet { unigrams = Self.clamp(unigrams, to: Self.unigramRange) } }
        public var bigrams: Int { didSet { bigrams = Self.clamp(bigrams, to: Self.bigramRange) } }
        public var trigrams: Int { didSet { trigrams = Self.clamp(trigrams, to: Self.trigramRange) } }
        public var swipeCorrections: Int {
            didSet { swipeCorrections = Self.clamp(swipeCorrections, to: Self.swipeCorrectionRange) }
        }
        public var refusals: Int { didSet { refusals = Self.clamp(refusals, to: Self.refusalRange) } }
        public var emoji: Int { didSet { emoji = Self.clamp(emoji, to: Self.emojiRange) } }

        public init(
            unigrams: Int = unigramRange.upperBound,
            bigrams: Int = bigramRange.upperBound,
            trigrams: Int = trigramRange.upperBound,
            swipeCorrections: Int = swipeCorrectionRange.upperBound,
            refusals: Int = refusalRange.upperBound,
            emoji: Int = emojiRange.upperBound
        ) {
            // Observers do not run in an initializer.
            self.unigrams = Self.clamp(unigrams, to: Self.unigramRange)
            self.bigrams = Self.clamp(bigrams, to: Self.bigramRange)
            self.trigrams = Self.clamp(trigrams, to: Self.trigramRange)
            self.swipeCorrections = Self.clamp(swipeCorrections, to: Self.swipeCorrectionRange)
            self.refusals = Self.clamp(refusals, to: Self.refusalRange)
            self.emoji = Self.clamp(emoji, to: Self.emojiRange)
        }

        private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
            min(max(value, range.lowerBound), range.upperBound)
        }
    }

    /// How many refusals of its correction put a word on the allowlist.
    public static let refusalsBeforeAllowlisting = 2
    /// A word, pair or emoji is offered once it weighs this much: seen twice, not long ago.
    /// Something typed once is never shown back.
    static let suggestionWeight: Float = 1.5

    struct State: Equatable {
        var words: YapPersonalVocabulary
        var bigrams: YapWeightTable<UInt32>
        var trigrams: YapWeightTable<UInt64>
        /// `predicted` and `intended`, joined.
        var swipePairs: YapWeightedStrings
        /// Words picked in place of what a swipe was read as.
        var swipePicks: YapWeightedStrings
        var refusals: YapWeightedStrings
        /// A word and an emoji, joined.
        var emoji: YapWeightedStrings
        var drift = YapThumbDriftProfile()

        init(limits: Limits) {
            words = YapPersonalVocabulary(capacity: limits.unigrams)
            bigrams = YapWeightTable(capacity: limits.bigrams)
            trigrams = YapWeightTable(capacity: limits.trigrams)
            swipePairs = YapWeightedStrings(capacity: limits.swipeCorrections)
            swipePicks = YapWeightedStrings(capacity: limits.swipeCorrections)
            refusals = YapWeightedStrings(capacity: limits.refusals)
            emoji = YapWeightedStrings(capacity: limits.emoji)
        }
    }

    public let limits: Limits
    /// Where the model is kept. `nil` keeps it in memory only.
    public let storageURL: URL?

    private let now: @Sendable () -> Date
    /// Recursive, so that `ifCurrent` can hold it while something is learned.
    private let lock = NSRecursiveLock()
    /// Held for the whole of a read or write of the file, by this model. The file lock keeps
    /// out the others. Always taken in this order: `diskLock`, the file lock, `lock`.
    private let diskLock = NSLock()
    private let flushQueue = DispatchQueue(label: "app.yap.keyboard.learning", qos: .utility)

    // Guarded by `lock`.
    private var state: State
    private var learningEnabled: Bool
    private var privacyLocked: Bool
    private var hasUnsavedChanges = false
    /// Privacy Lock emptied `state`, and the file has not been taken in again since. Until it
    /// is, `state` must not be written over the file.
    private var wasWipedByLock = false
    private var currentEpoch = 0
    private var held: [WeakHeld] = []

    // Guarded by `diskLock`.
    /// The reset that `state` comes after. Each reset has an identifier of its own, and they
    /// are only ever compared for equality: there is no order, count or clock to get wrong.
    private var resetStamp = YapPersonalKeyboardModel.neverReset
    /// A reset whose stamp could not be written. Until it is, the file is neither read nor
    /// written here: what was to be forgotten may still be in it.
    private var resetIsPending = false
    private var knownFile: FileIdentity?

    /// How long to wait for another process that is using the files, in seconds. Set before
    /// the model is shared.
    var fileLockTimeout: TimeInterval = 2

    /// Reads the saved model, if there is one. A few milliseconds when it is full, so make
    /// it off the main thread.
    ///
    /// - Parameter now: The clock the weights fade by. Tests pass their own.
    public init(
        storageURL: URL?,
        limits: Limits = Limits(),
        isLearningEnabled: Bool = true,
        isPrivacyLocked: Bool = false,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.storageURL = storageURL
        self.limits = limits
        self.now = now
        learningEnabled = isLearningEnabled
        privacyLocked = isPrivacyLocked
        state = State(limits: limits)
        refresh()
    }

    /// Where the model lives inside the shared container: a folder of its own.
    public static func storageURL(inContainer container: URL) -> URL {
        container
            .appendingPathComponent("KeyboardLearning", isDirectory: true)
            .appendingPathComponent("personal-model.bin", isDirectory: false)
    }

    // MARK: - Privacy

    /// The user's own switch. Off, nothing is learned and nothing learned is suggested.
    /// What is already known stays until `resetAllLearnedData()`.
    public var isLearningEnabled: Bool {
        get { read { _ in learningEnabled } }
        set {
            lock.lock()
            defer { lock.unlock() }
            guard learningEnabled != newValue else { return }
            learningEnabled = newValue
            beginEpoch()
        }
    }

    /// Yap's Privacy Lock. On, nothing is learned and nothing learned is suggested.
    ///
    /// The moment it goes on, everything learned is wiped from memory, saved or not, and
    /// turning it off does not bring it back. A saved file is left alone and not read while
    /// locked; the first `refresh` or `flush` after that takes it in again. To delete it too,
    /// use `resetAllLearnedData()`.
    public var isPrivacyLocked: Bool {
        get { read { _ in privacyLocked } }
        set {
            lock.lock()
            defer { lock.unlock() }
            guard privacyLocked != newValue else { return }
            privacyLocked = newValue
            if newValue {
                state = State(limits: limits)
                hasUnsavedChanges = false
                wasWipedByLock = true
            }
            beginEpoch()
        }
    }

    /// Whether something typed in a field may be learned right now.
    public func allowsLearning(isSensitiveField: Bool) -> Bool {
        read { _ in !isSensitiveField && learningEnabled && !privacyLocked }
    }

    private struct WeakHeld {
        weak var words: YapHeldWords?
    }

    /// Goes up with each reset, and each time Privacy Lock or learning goes on or off. What
    /// was typed in one epoch is never learned in another: it was typed before a reset, or
    /// while nothing was to be noted.
    var epoch: Int { read { _ in currentEpoch } }

    /// The epoch, and whether something typed right now may be learned, read together.
    var learningConditions: (epoch: Int, allowsLearning: Bool) {
        read { _ in (currentEpoch, learningEnabled && !privacyLocked) }
    }

    /// Clears `words` at the moment an epoch ends, without waiting for the next key.
    func watch(_ words: YapHeldWords) {
        lock.lock()
        defer { lock.unlock() }
        held.removeAll { $0.words == nil || $0.words === words }
        held.append(WeakHeld(words: words))
    }

    /// Runs `body` if `epoch` is not over, and does not let it end until `body` is done.
    func ifCurrent(_ epoch: Int, _ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard epoch == currentEpoch else { return }
        body()
    }

    /// Call with `lock` held.
    private func beginEpoch() {
        currentEpoch += 1
        for entry in held { entry.words?.clear() }
    }

    private func read<T>(_ body: (State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(state)
    }

    /// Reads something that may be shown. `nil` while locked or switched off.
    private func suggest<T>(_ body: (State, UInt16) -> T) -> T? {
        let today = YapRecencyDecay.day(of: now())
        lock.lock()
        defer { lock.unlock() }
        guard learningEnabled, !privacyLocked else { return nil }
        return body(state, today)
    }

    /// The only way anything is learned: the three conditions are checked here, once.
    @discardableResult
    private func learn(isSensitiveField: Bool, _ body: (inout State, UInt16) -> Bool) -> Bool {
        let today = YapRecencyDecay.day(of: now())
        lock.lock()
        defer { lock.unlock() }
        guard !isSensitiveField, learningEnabled, !privacyLocked else { return false }
        guard body(&state, today) else { return false }
        hasUnsavedChanges = true
        return true
    }

    // MARK: - Words

    /// A word was finished: typed, swiped or picked.
    ///
    /// - Parameters:
    ///   - previous: The word before it in the same sentence, and `beforePrevious` the one
    ///     before that.
    ///   - keepsSpelling: Its capitals are the sentence's or Caps Lock's, not its own.
    /// - Returns: whether it was learned.
    @discardableResult
    public func recordWord(
        _ word: String,
        previous: String? = nil,
        beforePrevious: String? = nil,
        keepsSpelling: Bool = false,
        isSensitiveField: Bool
    ) -> Bool {
        guard let term = Self.term(word) else { return false }
        return learn(isSensitiveField: isSensitiveField) { state, today in
            addWord(
                term, previous: previous, beforePrevious: beforePrevious,
                keepsSpelling: keepsSpelling, to: &state, today: today
            )
        }
    }

    private func addWord(
        _ term: Term, previous: String?, beforePrevious: String?,
        keepsSpelling: Bool, to state: inout State, today: UInt16
    ) -> Bool {
        makeRoom(for: term, in: &state, today: today)
        let display = keepsSpelling ? term.key : term.display
        guard let id = state.words.add(
            1, to: display, key: term.key, keepsSpelling: keepsSpelling, today: today
        ) else { return false }
        // Looked up only now: making room may have dropped or renumbered them.
        guard let first = previous.flatMap(Self.term).flatMap({ state.words.id(of: $0.key) }) else { return true }
        state.bigrams.add(1, to: Self.pair(first, id), today: today)
        guard let second = beforePrevious.flatMap(Self.term).flatMap({ state.words.id(of: $0.key) }) else { return true }
        state.trigrams.add(1, to: Self.triple(second, first, id), today: today)
        return true
    }

    /// Drops a twentieth of the words when a new one finds no room, and with them every
    /// pair and triple they were in.
    private func makeRoom(for term: Term, in state: inout State, today: UInt16) {
        guard state.words.count >= state.words.capacity, state.words.id(of: term.key) == nil else { return }
        let renamed = state.words.evict(max(state.words.capacity / 20, 1), today: today)
        state.bigrams.remap { key in
            guard let a = renamed[Int(key >> 16)], let b = renamed[Int(key & 0xFFFF)] else { return nil }
            return Self.pair(Int(a), Int(b))
        }
        state.trigrams.remap { key in
            guard let a = renamed[Int(key >> 32)], let b = renamed[Int((key >> 16) & 0xFFFF)],
                  let c = renamed[Int(key & 0xFFFF)]
            else { return nil }
            return Self.triple(Int(a), Int(b), Int(c))
        }
    }

    /// How much a word counts today: about how often it was typed lately. Zero if unknown.
    public func weight(of word: String) -> Double {
        guard let term = Self.term(word) else { return 0 }
        return suggest { state, today in
            state.words.id(of: term.key).map { Double(state.words.weight($0, today: today)) } ?? 0
        } ?? 0
    }

    /// The words this user tends to type next, likeliest first. A triple counts for more
    /// than a pair, and only what was typed at least twice is offered.
    public func nextWords(after previous: String, beforePrevious: String? = nil, limit: Int = 3) -> [String] {
        guard limit > 0, let previous = Self.term(previous) else { return [] }
        return suggest { state, today in
            guard let first = state.words.id(of: previous.key) else { return [] }
            let second = beforePrevious.flatMap(Self.term).flatMap { state.words.id(of: $0.key) }
            var found: [(id: Int, score: Float)] = []
            var place = state.bigrams.lowerBound(Self.pair(first, 0))
            while place < state.bigrams.count, Int(state.bigrams.keys[place] >> 16) == first {
                let weight = state.bigrams.weight(at: place, today: today)
                if weight >= Self.suggestionWeight {
                    let id = Int(state.bigrams.keys[place] & 0xFFFF)
                    let triple = second.map {
                        state.trigrams.weight(of: Self.triple($0, first, id), today: today)
                    } ?? 0
                    found.append((id, weight + 3 * triple))
                }
                place += 1
            }
            return Self.best(found, limit: limit).map { Self.shown(state.words.word($0)) }
        } ?? []
    }

    /// The user's own words that begin with `prefix`, the most used first.
    public func completions(for prefix: String, limit: Int = 3) -> [String] {
        guard limit > 0, let prefix = Self.term(prefix) else { return [] }
        return suggest { state, today in
            let found = state.words.ids(withPrefix: prefix.key)
                .map { (id: $0, score: state.words.weight($0, today: today)) }
                .filter { $0.score >= Self.suggestionWeight }
            return Self.best(found, limit: limit).map { Self.shown(state.words.word($0)) }
        } ?? []
    }

    /// The most used words, for a glide lexicon of the user's own.
    public func frequentWords(limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        return suggest { state, today in
            let found = (0..<state.words.count)
                .map { (id: $0, score: state.words.weight($0, today: today)) }
                .filter { $0.score >= Self.suggestionWeight }
            return Self.best(found, limit: limit).map { Self.shown(state.words.word($0)) }
        } ?? []
    }

    /// A word as it is offered. The pronoun may have been filed in lowercase: it began a
    /// sentence, where its capital says nothing. An everyday word may have been filed with a
    /// capital that was not its own ("Test", from a swipe that was read as a contact's name),
    /// and is offered in lowercase. Whoever types it puts back the capital a sentence asks for.
    private static func shown(_ word: String) -> String {
        if word == "i" || word.hasPrefix("i'") { return "I" + word.dropFirst() }
        return YapGlideLexicon.shouldKeepUserTerm(word) ? word : word.lowercased()
    }

    private static func best(_ found: [(id: Int, score: Float)], limit: Int) -> [Int] {
        found.sorted { $0.score != $1.score ? $0.score > $1.score : $0.id < $1.id }.prefix(limit).map(\.id)
    }

    /// Adds terms from somewhere other than the keys. A term already known at least that
    /// well is left alone, so handing over the same terms twice changes nothing.
    ///
    /// - Returns: how many terms were new or raised.
    @discardableResult
    public func adoptVocabulary(_ terms: [YapVocabularyTerm], isSensitiveField: Bool) -> Int {
        var adopted = 0
        learn(isSensitiveField: isSensitiveField) { state, today in
            for entry in terms {
                guard let term = Self.term(entry.text) else { continue }
                let target = Float(min(max(entry.count, 2), 5))
                let known = state.words.id(of: term.key).map { state.words.weight($0, today: today) } ?? 0
                guard target > known + 0.01 else { continue }
                makeRoom(for: term, in: &state, today: today)
                if state.words.add(
                    target - known, to: term.display, key: term.key, keepsSpelling: false, today: today
                ) != nil { adopted += 1 }
            }
            return adopted > 0
        }
        return adopted
    }

    // MARK: - Swipes

    /// The user put `intended` in place of the word a swipe was read as. The next swipe
    /// that could be either leans toward it.
    ///
    /// A correction the other way round cancels out before it counts for itself, so a slip
    /// is undone by correcting it once.
    @discardableResult
    public func recordSwipeCorrection(predicted: String, intended: String, isSensitiveField: Bool) -> Bool {
        guard let predicted = Self.term(predicted), let intended = Self.term(intended),
              predicted.key != intended.key
        else { return false }
        return learn(isSensitiveField: isSensitiveField) { state, today in
            let opposite = YapWeightedStrings.pair(intended.key, predicted.key)
            let standing = state.swipePairs.weight(of: opposite, today: today)
            if standing > 0 { state.swipePairs.add(-1, to: opposite, today: today) }
            if standing < 1 {
                let pair = YapWeightedStrings.pair(predicted.key, intended.key)
                state.swipePairs.add(1 - standing, to: pair, today: today)
            }
            state.swipePicks.add(1, to: intended.key, today: today)
            return true
        }
    }

    // MARK: - Thumbs

    /// A letter key was hit `touch` away from the middle of its keycap, and the letter was
    /// the one that was meant.
    @discardableResult
    public func recordTouch(_ touch: YapThumbDrift, for letter: Character, isSensitiveField: Bool) -> Bool {
        learn(isSensitiveField: isSensitiveField) { state, _ in
            state.drift.record(touch, for: letter)
        }
    }

    public var thumbDrift: YapThumbDriftProfile {
        read { $0.drift }
    }

    // MARK: - Autocorrection

    /// The user took back an automatic correction of `original`. After two, the word is
    /// left alone for good.
    ///
    /// - Returns: whether the word is on the allowlist now.
    @discardableResult
    public func recordRefusedCorrection(of original: String, isSensitiveField: Bool) -> Bool {
        let key = Self.refusalKey(original)
        guard !key.isEmpty, key.utf8.count <= 64 else { return false }
        learn(isSensitiveField: isSensitiveField) { state, today in
            state.refusals.count(key, today: today)
            return true
        }
        return isAllowlisted(original)
    }

    /// Whether autocorrection should leave this word alone.
    public func isAllowlisted(_ word: String) -> Bool {
        let key = Self.refusalKey(word)
        return read { Int($0.refusals.entries[key]?.weight ?? 0) >= Self.refusalsBeforeAllowlisting }
    }

    /// Every word the user stopped Yap correcting, in alphabetical order. Empty while
    /// locked or switched off.
    public var allowlistedWords: [String] {
        suggest { state, _ in
            state.refusals.entries
                .filter { Int($0.value.weight) >= Self.refusalsBeforeAllowlisting }
                .map(\.key).sorted()
        } ?? []
    }

    /// Lets Yap correct a word again.
    public func removeFromAllowlist(_ word: String) {
        let key = Self.refusalKey(word)
        lock.lock()
        defer { lock.unlock() }
        guard state.refusals.entries[key] != nil else { return }
        state.refusals.remove(key)
        hasUnsavedChanges = true
    }

    /// Any word at all, unlike `term`: what was refused may hold a digit.
    private static func refusalKey(_ word: String) -> String {
        YapKeyboardEditDistance.normalized(word.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Emoji

    /// An emoji was put straight after a word.
    @discardableResult
    public func recordEmoji(_ emoji: String, after word: String, isSensitiveField: Bool) -> Bool {
        guard emoji.count == 1, let character = emoji.first, YapTextClass.isEmoji(character),
              emoji.utf8.count <= 64, let term = Self.term(word)
        else { return false }
        return learn(isSensitiveField: isSensitiveField) { state, today in
            state.emoji.add(1, to: YapWeightedStrings.pair(term.key, emoji), today: today)
            return true
        }
    }

    /// The emoji this user has put after a word at least twice, the most used first.
    public func emoji(after word: String, limit: Int = 3) -> [String] {
        guard limit > 0, let term = Self.term(word) else { return [] }
        return suggest { state, today in
            var found: [(emoji: String, weight: Float)] = []
            for key in state.emoji.entries.keys {
                guard let (word, emoji) = YapWeightedStrings.halves(of: key), word == term.key else { continue }
                let weight = state.emoji.weight(of: key, today: today)
                if weight >= Self.suggestionWeight { found.append((emoji, weight)) }
            }
            found.sort { $0.weight != $1.weight ? $0.weight > $1.weight : $0.emoji < $1.emoji }
            return found.prefix(limit).map(\.emoji)
        } ?? []
    }

    // MARK: - Size

    /// The number of words, pairs and triples kept.
    public var counts: (unigrams: Int, bigrams: Int, trigrams: Int) {
        read { ($0.words.count, $0.bigrams.count, $0.trigrams.count) }
    }

    /// What the tables take in memory: exact for the arrays, an estimate for the rest.
    public var approximateByteCount: Int {
        read {
            $0.words.byteCount + $0.bigrams.byteCount + $0.trigrams.byteCount
                + $0.swipePairs.byteCount + $0.swipePicks.byteCount + $0.refusals.byteCount
                + $0.emoji.byteCount + 52 * MemoryLayout<Float>.stride
        }
    }

    // MARK: - Terms

    struct Term {
        /// Lowercased, with a straight apostrophe: what it is filed under.
        var key: String
        /// As it is written.
        var display: String
    }

    /// A word as the model files it: letters, with apostrophes or hyphens inside. `nil` for
    /// anything with a digit or a symbol in it, which may be a code, an address or part of
    /// a password, and for anything too long to be a word.
    static func term(_ word: String) -> Term? {
        var display = word
        if !display.utf8.allSatisfy({ $0 < 0x80 }) {
            display = display.replacingOccurrences(of: "’", with: "'").precomposedStringWithCanonicalMapping
        }
        guard let first = display.first, let last = display.last, first.isLetter, last.isLetter,
              display.utf8.count <= YapPersonalVocabulary.maximumWordBytes,
              display.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "-" })
        else { return nil }
        let key = YapKeyboardEditDistance.normalized(display)
        guard key.utf8.count <= YapPersonalVocabulary.maximumWordBytes else { return nil }
        return Term(key: key, display: display)
    }

    private static func pair(_ first: Int, _ second: Int) -> UInt32 {
        UInt32(first) << 16 | UInt32(second)
    }

    private static func triple(_ first: Int, _ second: Int, _ third: Int) -> UInt64 {
        UInt64(first) << 32 | UInt64(second) << 16 | UInt64(third)
    }
}

// MARK: - Glide decoder

extension YapPersonalKeyboardModel: YapGlidePersonalizing {
    public var glideThumbDrift: YapThumbDriftProfile { thumbDrift }

    /// What each word gains for being one this user types, picks, or types after
    /// `previousWord`.
    public func glideBoosts(for words: [String], after previousWord: String?) -> [Double] {
        let terms = words.map(Self.term)
        let previous = previousWord.flatMap(Self.term)
        return suggest { state, today in
            guard state.words.count > 0 || state.swipePicks.count > 0 else {
                return [Double](repeating: 0, count: words.count)
            }
            let first = previous.flatMap { state.words.id(of: $0.key) }
            return terms.map { term in
                guard let term else { return 0 }
                var boost = 0.25 * min(1, Double(state.swipePicks.weight(of: term.key, today: today)) / 3)
                if let id = state.words.id(of: term.key) {
                    let weight = Double(state.words.weight(id, today: today))
                    boost += 0.35 * min(1, log1p(weight) / log1p(20))
                    if let first {
                        let follows = Double(state.bigrams.weight(of: Self.pair(first, id), today: today))
                        boost += 0.40 * min(1, follows / 4)
                    }
                }
                return boost
            }
        } ?? [Double](repeating: 0, count: words.count)
    }

    /// Every correction learned for one of `predicted`, which are lowercased. One pass over
    /// a few hundred pairs, whatever the number of words asked about.
    public func glideCorrections(forPredicted predicted: Set<String>) -> [YapGlideCorrection] {
        suggest { state, today in
            var found: [YapGlideCorrection] = []
            for key in state.swipePairs.entries.keys {
                guard let (from, to) = YapWeightedStrings.halves(of: key), predicted.contains(from) else { continue }
                let weight = Double(state.swipePairs.weight(of: key, today: today))
                found.append(YapGlideCorrection(
                    predicted: from, intended: to,
                    // One correction settles a close call, three all but the clearest path.
                    bonus: min(1.05 * weight.squareRoot(), YapGlideDecoder.maximumCorrectionBonus)
                ))
            }
            return found
        } ?? []
    }
}

// MARK: - Disk

extension YapPersonalKeyboardModel {
    public enum StorageError: Error {
        /// The model or its reset stamp is there and cannot be read: the device has not been
        /// unlocked since it started, or the stamp is damaged. Nothing is loaded or saved. A
        /// damaged stamp stays that way until `resetAllLearnedData` replaces it.
        ///
        /// Also thrown where a symbolic link stands in the place of a file or of any folder
        /// above it.
        case unreadable
        /// Another process has been using the files for too long. Nothing is loaded or saved;
        /// the next `refresh` or `flush` tries again.
        case busy
    }

    private struct FileIdentity: Equatable {
        var modified: Date?
        var size: Int?
        var number: Int?
    }

    private static let magic: UInt32 = 0x4B_50_59_31
    private static let formatVersion: UInt16 = 2
    private static let headerBytes = 30
    /// Stands for "there has been no reset". No reset is given this one.
    private static let neverReset = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    /// No file this type writes comes near this. A larger one is not read.
    static let maximumFileBytes = 4_000_000

    private var stampURL: URL? {
        storageURL?.appendingPathExtension("reset")
    }

    /// Catches up with the disk: forgets everything if another process reset the model, and
    /// takes in what another process added. Call it when the keyboard appears.
    public func refresh() {
        diskLock.lock()
        defer { diskLock.unlock() }
        try? withFiles { try catchUp() }
    }

    /// Runs `work` while no other process, and no other model in this one, uses the files.
    /// Everything that reads or writes them goes through here, so that whatever `work` finds
    /// out about the reset stamp stays true until it is done. Call with `diskLock` held.
    private func withFiles<T>(_ work: () throws -> T) throws -> T? {
        guard let storageURL, let stampURL else { return nil }
        return try YapLearningFileLock.withLock(
            for: storageURL, and: [stampURL], timeout: fileLockTimeout, setUpFolder: Self.setUpFolder, work
        )
    }

    /// Writes what has changed since the last write. Atomic, and readable only once the
    /// device has been unlocked.
    ///
    /// - Returns: whether anything was written.
    @discardableResult
    public func flush() throws -> Bool {
        diskLock.lock()
        defer { diskLock.unlock() }
        lock.lock()
        let changed = hasUnsavedChanges
        lock.unlock()
        guard changed else { return false }
        return try withFiles { try save() } ?? false
    }

    /// The stamp is checked, the file taken in and the new one written under one file lock: a
    /// reset comes wholly before all of it or wholly after. Call inside `withFiles`.
    private func save() throws -> Bool {
        guard let storageURL else { return false }
        try catchUp()

        lock.lock()
        guard hasUnsavedChanges, !wasWipedByLock else {
            // Another process reset the model, or Privacy Lock wiped it: there is nothing
            // left to save, or the file has to be taken in first.
            lock.unlock()
            return false
        }
        let snapshot = state
        hasUnsavedChanges = false
        lock.unlock()
        do {
            try Self.encode(snapshot, resetStamp: resetStamp).write(
                to: storageURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        } catch {
            lock.lock()
            hasUnsavedChanges = true
            lock.unlock()
            throw error
        }
        knownFile = Self.identity(of: storageURL)
        return true
    }

    /// Saves off the calling thread, for when the keyboard goes away.
    public func flushInBackground() {
        lock.lock()
        let changed = hasUnsavedChanges
        lock.unlock()
        guard changed, storageURL != nil else { return }
        #if os(iOS)
        // An extension is suspended moments after its keyboard goes away: this asks for the
        // few milliseconds the write takes.
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving keyboard learning") { [weak self] expired in
            guard !expired else { return }
            _ = try? self?.flush()
        }
        #else
        flushQueue.async { [weak self] in _ = try? self?.flush() }
        #endif
    }

    /// Forgets everything, in memory and on disk, at once. Works whatever the privacy
    /// settings are.
    ///
    /// A stamp is left behind so that another process with the old model in memory (the app
    /// and the keyboard each have their own) forgets it too, instead of writing it back.
    ///
    /// The stamp goes first. Without it the file is left where it is, because deleting it
    /// would only look like a reset: the other process would write it back.
    ///
    /// - Returns: whether the reset is complete, with the stamp written and the file gone. On
    ///   `false`, tell the user and offer to try again. This model's memory is wiped either
    ///   way. If it was the stamp that failed, this model leaves the file alone and tries the
    ///   reset again on each `refresh` and `flush`, for as long as it lives.
    public func resetAllLearnedData() -> Bool {
        diskLock.lock()
        defer { diskLock.unlock() }
        lock.lock()
        state = State(limits: limits)
        hasUnsavedChanges = false
        beginEpoch()
        lock.unlock()
        guard storageURL != nil else { return true }
        resetIsPending = true
        do {
            try withFiles { try resetDisk() }
            return true
        } catch {
            return false
        }
    }

    /// Writes the stamp, and only then deletes the file. Call inside `withFiles`.
    private func resetDisk() throws {
        guard let storageURL, let stampURL else { return }
        // A new one each time, whatever is there now: a damaged stamp is simply replaced.
        let stamp = UUID()
        try Data(stamp.uuidString.utf8).write(
            to: stampURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        // From here the old file counts for nothing, even if it cannot be deleted.
        resetStamp = stamp
        resetIsPending = false
        knownFile = nil
        do {
            try FileManager.default.removeItem(at: storageURL)
        } catch CocoaError.fileNoSuchFile {
            // Nothing had been saved.
        }
    }

    /// Call inside `withFiles`.
    private func catchUp() throws {
        guard let storageURL else { return }
        if resetIsPending { try resetDisk() }
        let stamp = try readStamp()
        if stamp != resetStamp {
            resetStamp = stamp
            lock.lock()
            state = State(limits: limits)
            beginEpoch()
            hasUnsavedChanges = false
            lock.unlock()
            knownFile = nil
        }
        // Under Privacy Lock what was saved stays on the disk.
        lock.lock()
        let isLocked = privacyLocked
        if !isLocked, wasWipedByLock {
            wasWipedByLock = false
            knownFile = nil
        }
        lock.unlock()
        guard !isLocked else { return }
        guard let identity = Self.identity(of: storageURL), identity != knownFile else { return }
        guard (identity.size ?? 0) <= Self.maximumFileBytes else { return }
        guard let data = try? Data(contentsOf: storageURL) else { throw StorageError.unreadable }
        knownFile = identity
        // A damaged file, or one from the other side of a reset, is written over by the next save.
        guard let (loaded, stampThen) = Self.decode(data, limits: limits), stampThen == resetStamp else { return }
        let today = YapRecencyDecay.day(of: now())
        lock.lock()
        defer { lock.unlock() }
        // The lock went on while the file was being read. It is read again after it.
        guard !privacyLocked, !wasWipedByLock else { return }
        if state.isEmpty {
            state = loaded
        } else {
            merge(loaded, into: &state, today: today)
        }
    }

    /// `neverReset` if there is no stamp. Throws if there is one and it cannot be read, or is
    /// not exactly what `resetDisk` writes: taking that for "no reset" would let old data be
    /// loaded and written back.
    private func readStamp() throws -> UUID {
        guard let stampURL else { return Self.neverReset }
        let data: Data
        do {
            data = try Data(contentsOf: stampURL)
        } catch CocoaError.fileReadNoSuchFile {
            return Self.neverReset
        } catch {
            throw StorageError.unreadable
        }
        guard let stamp = UUID(uuidString: String(decoding: data, as: UTF8.self)),
              Data(stamp.uuidString.utf8) == data, stamp != Self.neverReset
        else { throw StorageError.unreadable }
        return stamp
    }

    /// For a folder that has just been made. Neither setting is worth losing a save over: each
    /// file is written with its own protection.
    static func setUpFolder(at url: URL) {
        var folder = url
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: folder.path
        )
        // What was learned stays on this device: it is not copied into a backup.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    private static func identity(of url: URL) -> FileIdentity? {
        guard let found = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return FileIdentity(
            modified: found[.modificationDate] as? Date,
            size: (found[.size] as? NSNumber)?.intValue,
            number: (found[.systemFileNumber] as? NSNumber)?.intValue
        )
    }

    /// Takes in what another process saved. The larger weight wins, so taking in the same
    /// file twice changes nothing.
    private func merge(_ other: State, into state: inout State, today: UInt16) {
        for id in 0..<other.words.count {
            guard let term = Self.term(other.words.word(id)) else { continue }
            let theirs = other.words.weight(id, today: today)
            let ours = state.words.id(of: term.key).map { state.words.weight($0, today: today) } ?? 0
            guard theirs > ours + 0.001 else { continue }
            makeRoom(for: term, in: &state, today: today)
            state.words.add(theirs - ours, to: term.display, key: term.key, keepsSpelling: ours > 0, today: today)
        }
        let ids = (0..<other.words.count).map { id in
            Self.term(other.words.word(id)).flatMap { state.words.id(of: $0.key) }
        }
        for (place, key) in other.bigrams.keys.enumerated() {
            guard let a = ids[Int(key >> 16)], let b = ids[Int(key & 0xFFFF)] else { continue }
            let more = other.bigrams.weight(at: place, today: today)
                - state.bigrams.weight(of: Self.pair(a, b), today: today)
            if more > 0.001 { state.bigrams.add(more, to: Self.pair(a, b), today: today) }
        }
        for (place, key) in other.trigrams.keys.enumerated() {
            guard let a = ids[Int(key >> 32)], let b = ids[Int((key >> 16) & 0xFFFF)], let c = ids[Int(key & 0xFFFF)]
            else { continue }
            let more = other.trigrams.weight(at: place, today: today)
                - state.trigrams.weight(of: Self.triple(a, b, c), today: today)
            if more > 0.001 { state.trigrams.add(more, to: Self.triple(a, b, c), today: today) }
        }
        for path in [\State.swipePairs, \.swipePicks, \.refusals, \.emoji] {
            for (key, entry) in other[keyPath: path].entries
            where entry.weight > (state[keyPath: path].entries[key]?.weight ?? 0) {
                if state[keyPath: path].entries[key] != nil { state[keyPath: path].remove(key) }
                _ = state[keyPath: path].restore(key, entry)
            }
        }
        if state.drift.isNeutral { state.drift = other.drift }
    }

    // MARK: Format

    /// A header with a checksum, then the tables. The same state always gives the same bytes.
    static func encode(_ state: State, resetStamp: UUID) -> Data {
        var body = YapByteWriter()
        body.write(list: state.words.bytes)
        body.write(list: state.words.lengths)
        body.write(list: state.words.weights)
        body.write(list: state.words.days)
        body.write(list: state.bigrams.keys)
        body.write(list: state.bigrams.weights)
        body.write(list: state.bigrams.days)
        body.write(list: state.trigrams.keys)
        body.write(list: state.trigrams.weights)
        body.write(list: state.trigrams.days)
        for table in [state.swipePairs, state.swipePicks, state.refusals, state.emoji] {
            body.write(UInt32(table.count))
            for (key, entry) in table.entries.sorted(by: { $0.key < $1.key }) {
                body.write(key)
                body.write(entry.weight)
                body.write(entry.day)
            }
        }
        body.write(list: state.drift.values)

        var file = YapByteWriter()
        file.write(magic)
        file.write(formatVersion)
        file.write(resetStamp)
        file.write(checksum(body.data))
        return file.data + body.data
    }

    /// `nil` for anything `encode` did not write, whole and unaltered.
    static func decode(_ data: Data, limits: Limits) -> (state: State, resetStamp: UUID)? {
        var reader = YapByteReader(data)
        guard reader.read(UInt32.self) == magic, reader.read(UInt16.self) == formatVersion,
              let stamp = reader.readUUID(), let sum = reader.read(UInt64.self),
              checksum(data.dropFirst(headerBytes)) == sum
        else { return nil }

        var state = State(limits: limits)
        let words = state.words.capacity
        guard let bytes = reader.readList(of: UInt8.self, limit: words * YapPersonalVocabulary.maximumWordBytes),
              let lengths = reader.readList(of: UInt8.self, limit: words),
              let weights = reader.readList(of: Float.self, limit: words),
              let days = reader.readList(of: UInt16.self, limit: words),
              let vocabulary = YapPersonalVocabulary(
                  capacity: limits.unigrams, bytes: bytes, lengths: lengths, weights: weights, days: days
              ),
              let bigrams = readTable(UInt32.self, capacity: limits.bigrams, from: &reader),
              let trigrams = readTable(UInt64.self, capacity: limits.trigrams, from: &reader)
        else { return nil }
        let count = vocabulary.count
        guard bigrams.keys.allSatisfy({ Int($0 >> 16) < count && Int($0 & 0xFFFF) < count }),
              trigrams.keys.allSatisfy({
                  Int($0 >> 32) < count && Int(($0 >> 16) & 0xFFFF) < count && Int($0 & 0xFFFF) < count
              })
        else { return nil }
        state.words = vocabulary
        state.bigrams = bigrams
        state.trigrams = trigrams

        for path in [\State.swipePairs, \.swipePicks, \.refusals, \.emoji] {
            guard let entries = reader.read(UInt32.self) else { return nil }
            for _ in 0..<entries {
                guard let key = reader.readString(), let weight = reader.readFloat(),
                      let day = reader.read(UInt16.self),
                      state[keyPath: path].restore(key, .init(weight: weight, day: day))
                else { return nil }
            }
        }
        guard let drift = reader.readList(of: Float.self, limit: 52).flatMap(YapThumbDriftProfile.init(values:)),
              reader.isAtEnd
        else { return nil }
        state.drift = drift
        return (state, stamp)
    }

    private static func readTable<Key>(
        _ type: Key.Type, capacity: Int, from reader: inout YapByteReader
    ) -> YapWeightTable<Key>? {
        guard let keys = reader.readList(of: Key.self, limit: capacity),
              let weights = reader.readList(of: Float.self, limit: capacity),
              let days = reader.readList(of: UInt16.self, limit: capacity)
        else { return nil }
        return YapWeightTable(capacity: capacity, keys: keys, weights: weights, days: days)
    }

    private static func checksum(_ data: Data) -> UInt64 {
        var value: UInt64 = 0xCBF2_9CE4_8422_2325
        data.withUnsafeBytes { raw in
            for byte in raw { value = (value ^ UInt64(byte)) &* 0x100_0000_01B3 }
        }
        return value
    }
}

extension YapPersonalKeyboardModel.State {
    var isEmpty: Bool {
        words.count == 0 && swipePairs.count == 0 && swipePicks.count == 0 && refusals.count == 0
            && emoji.count == 0 && drift.isNeutral
    }
}
