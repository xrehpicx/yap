import Foundation

// What the texting style profile remembers, and how each thing is learned. A plain value:
// the lock, the gate and the file are `YapTextingStyleProfile`'s.

/// Whether one habit is on. It takes a few explicit overrides to switch on, and then stays
/// on well past the point that did it: once Yap leaves capitals alone there is nothing left
/// to override, and that silence must not switch it off again.
struct YapStyleLean: Codable, Equatable, Sendable {
    static let halfLife = 30.0 * 86_400
    static let maximum = 8.0
    static let maximumPassive = 3.0

    private(set) var overrides = YapStyleWeight()
    private(set) var keeps = YapStyleWeight()
    private(set) var latched = false

    init() {}

    func isOn(at now: Int) -> Bool {
        let overridden = overrides.value(at: now, halfLife: Self.halfLife)
        let kept = keeps.value(at: now, halfLife: Self.halfLife)
        guard overridden > 0 else { return false }
        let share = overridden / (overridden + kept)
        return latched ? overridden >= 1 && share >= 0.4 : overridden >= 2.5 && share >= 0.6
    }

    /// Whether the user has been seen to keep what Yap does.
    func isKept(at now: Int) -> Bool {
        !isOn(at: now) && keeps.value(at: now, halfLife: Self.halfLife) >= 1
    }

    var isEmpty: Bool { overrides.weight == 0 && keeps.weight == 0 }

    /// The user undid what Yap did. Months of leaving it alone give way quickly.
    mutating func override(at now: Int) {
        overrides.add(1, at: now, halfLife: Self.halfLife, cap: Self.maximum)
        keeps.scale(by: 0.7)
        latched = isOn(at: now)
    }

    /// The user did by hand what Yap had stopped doing.
    mutating func reverse(at now: Int) {
        keeps.add(1, at: now, halfLife: Self.halfLife, cap: Self.maximum)
        overrides.scale(by: 0.7)
        latched = isOn(at: now)
    }

    /// The user left what Yap did as it was.
    mutating func keep(at now: Int) {
        guard keeps.value(at: now, halfLife: Self.halfLife) < Self.maximumPassive else { return }
        keeps.add(0.15, at: now, halfLife: Self.halfLife, cap: Self.maximumPassive)
        latched = isOn(at: now)
    }

    /// The user went along with the habit. Says nothing while it is off.
    @discardableResult
    mutating func confirm(at now: Int) -> Bool {
        guard isOn(at: now) else { return false }
        overrides.add(0.35, at: now, halfLife: Self.halfLife, cap: Self.maximum)
        return true
    }

    mutating func forgetFuture(now: Int) {
        overrides.forgetFuture(now: now)
        keeps.forgetFuture(now: now)
    }

    private enum CodingKeys: String, CodingKey {
        case overrides = "o", keeps = "k", latched = "on"
    }

    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        overrides = (try? c.decode(YapStyleWeight.self, forKey: .overrides)) ?? YapStyleWeight()
        keeps = (try? c.decode(YapStyleWeight.self, forKey: .keeps)) ?? YapStyleWeight()
        latched = c.yapBool(.latched) ?? false
    }
}

struct YapFieldStyleFingerprint: Codable, Equatable, Sendable {
    var relaxedCaps = YapStyleLean()
    var noPeriod = YapStyleLean()

    init() {}

    private enum CodingKeys: String, CodingKey {
        case relaxedCaps = "caps", noPeriod = "period"
    }

    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        relaxedCaps = (try? c.decode(YapStyleLean.self, forKey: .relaxedCaps)) ?? YapStyleLean()
        noPeriod = (try? c.decode(YapStyleLean.self, forKey: .noPeriod)) ?? YapStyleLean()
    }
}

/// How many messages go out in one breath.
struct YapStyleBurst: Codable, Equatable, Sendable {
    /// A message sent this soon after the last belongs with it.
    static let gap = 60
    static let maximumLength = 20

    private(set) var lastSendAt = 0
    private(set) var current = 0
    /// 0 before the first burst has ended.
    private(set) var average = 0.0

    init() {}

    mutating func send(at now: Int) {
        if current > 0, now >= lastSendAt, now - lastSendAt <= Self.gap {
            current = min(current + 1, Self.maximumLength)
        } else {
            if current > 0 {
                let next = average == 0 ? Double(current) : average * 0.8 + Double(current) * 0.2
                average = (next * 100).rounded() / 100
            }
            current = 1
        }
        lastSendAt = now
    }

    private enum CodingKeys: String, CodingKey {
        case lastSendAt = "at", current = "n", average = "avg"
    }

    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        lastSendAt = max(0, c.yapInt(.lastSendAt) ?? 0)
        current = min(max(0, c.yapInt(.current) ?? 0), Self.maximumLength)
        average = min(max(0, c.yapDouble(.average) ?? 0), Double(Self.maximumLength))
    }
}

struct YapTextingStyleState: Codable, Equatable, Sendable {
    // Bounds. Full to every one of them, the file is still under `maximumFileBytes`.
    static let learnedPairLimit = 48
    static let keptWordLimit = 64
    static let openerLimit = 24
    static let reactionsPerWord = 6
    static let voiceTermLimit = 160
    static let dayLimit = 30
    static let countLimit = 99_999

    static let day = 86_400.0
    static let shorthandHalfLife = 60 * day
    static let keptWordHalfLife = 90 * day
    /// An opener is a habit of the week, not of the year.
    static let openerHalfLife = 14 * day
    static let reactionHalfLife = 45 * day
    static let voiceHalfLife = 120 * day

    /// How much evidence it takes to say anything: twice, not once.
    static let evidence = 1.5
    static let openerEvidence = 1.2
    /// The most evidence one pair keeps, both sides together. A new habit has to outweigh
    /// this much of an old one.
    static let pairMaximum = 16.0
    static let weightMaximum = 12.0

    /// What may stick to the first word of a message: "wait," and "oh…".
    private static let edges = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)

    /// Made anew with every reset, so a process still holding what was there before can tell.
    var lineage = UUID()
    /// The `YapStyleResetStamp` it was saved under, `nil` for none. A file saved under any
    /// other than the last is never read.
    var resetID: UUID?
    /// How often each form of a pair is typed: "cuz" and "because" alike.
    private(set) var forms: [String: YapStyleWeight] = [:]
    /// Shorthand of the user's own, and what it stands for as it is shown.
    private(set) var learnedPairs: [String: String] = [:] {
        didSet { indexPairs() }
    }
    /// Words with no pair that the user has taken back from autocorrect.
    private(set) var keptWords: [String: YapStyleWeight] = [:]
    private(set) var fingerprints: [String: YapFieldStyleFingerprint] = [:]
    private(set) var openers: [String: [String: YapStyleWeight]] = [:]
    private(set) var reactions: [String: [String: YapStyleWeight]] = [:]
    /// Spoken names and terms, as they are written. Never mixed with the typed ones.
    private(set) var voiceTerms: [String: YapStyleWeight] = [:] {
        didSet { voiceIndex = Self.index(voiceTerms.keys) }
    }
    private(set) var swipe = YapSwipeCurveStyle.neutral
    private(set) var swipeTunes = 0
    private(set) var burst = YapStyleBurst()
    /// Oldest first.
    private(set) var days: [YapTypingDayCounters] = []

    // Worked out from the above, and not written down: the corrector asks for every word.

    /// The long forms of `learnedPairs` as they are shown, by how they are looked up.
    private var learnedLongForms: [String: String] = [:]
    private var learnedShortForms: [String: [String]] = [:]
    /// The voice terms as they are written, by how they are looked up.
    private var voiceIndex: [String: String] = [:]

    init() {}

    private mutating func indexPairs() {
        learnedLongForms = Self.index(learnedPairs.values)
        learnedShortForms = Dictionary(
            grouping: learnedPairs.keys.sorted(), by: { YapStyleText.normalized(learnedPairs[$0] ?? "") }
        )
    }

    private static func index(_ texts: some Collection<String>) -> [String: String] {
        Dictionary(texts.map { (YapStyleText.normalized($0), $0) }, uniquingKeysWith: { min($0, $1) })
    }

    // MARK: Shorthand

    /// What `form` is a form of: the long form of its pair, normalized.
    private func pair(of form: String) -> String? {
        if let long = YapShorthandTable.pairs[form] ?? learnedPairs[form] { return YapStyleText.normalized(long) }
        return YapShorthandTable.longForms[form] != nil || learnedLongForms[form] != nil ? form : nil
    }

    private func shorthands(for long: String) -> [String] {
        (YapShorthandTable.shortForms[long] ?? []) + (learnedShortForms[long] ?? [])
    }

    private func display(_ form: String) -> String {
        YapShorthandTable.longForms[form] ?? learnedLongForms[form] ?? YapStyleText.display(form)
    }

    private struct Standing {
        var long: String
        var longValue: Double
        /// Strongest first.
        var shorts: [(form: String, value: Double)]
        var shortValue: Double { shorts.reduce(0) { $0 + $1.value } }
        var total: Double { longValue + shortValue }
        var shortShare: Double { total > 0 ? shortValue / total : 0 }
        var prefersShorthand: Bool { total >= YapTextingStyleState.evidence && shortShare >= 0.6 }
        var prefersLongForm: Bool { total >= YapTextingStyleState.evidence && shortShare <= 0.4 }
    }

    private func standing(of form: String, at now: Int) -> Standing? {
        guard let long = pair(of: form) else { return nil }
        func value(_ form: String) -> Double { forms[form]?.value(at: now, halfLife: Self.shorthandHalfLife) ?? 0 }
        let shorts = shorthands(for: long).map { (form: $0, value: value($0)) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.form < $1.form }
        return Standing(long: long, longValue: value(long), shorts: shorts)
    }

    private mutating func strengthen(form: String, by amount: Double, at now: Int) {
        forms[form, default: YapStyleWeight()]
            .add(amount, at: now, halfLife: Self.shorthandHalfLife, cap: Self.pairMaximum)
        guard let standing = standing(of: form, at: now), standing.total > Self.pairMaximum else { return }
        for member in [standing.long] + standing.shorts.map(\.form) {
            forms[member]?.scale(by: Self.pairMaximum / standing.total)
        }
    }

    /// A word typed by hand, with what stood before it for the long forms of several words.
    mutating func typed(_ word: String, after context: String, at now: Int) {
        guard let word = YapStyleText.word(word) else { return }
        let before = context.suffix(80).split(whereSeparator: \.isWhitespace)
            .suffix(YapShorthandTable.maximumWords).map { YapStyleText.normalized(String($0)) }
        // The longest first: "I don't know" is not also "don't know".
        for count in stride(from: min(before.count, YapShorthandTable.maximumWords - 1), through: 1, by: -1) {
            let phrase = (before.suffix(count) + [word]).joined(separator: " ")
            guard pair(of: phrase) != nil else { continue }
            if phrase == "kind of", let determiner = before.dropLast(count).last,
               YapShorthandTable.kindDeterminers.contains(determiner) {
                return
            }
            strengthen(form: phrase, by: 1, at: now)
            return
        }
        if pair(of: word) != nil { strengthen(form: word, by: 1, at: now) }
    }

    /// The user took back a correction. A word with no pair has to be taken back twice, since
    /// the first may have been a slip.
    mutating func rejected(typed: String, proposed: String, at now: Int) -> Bool {
        guard let typed = YapStyleText.word(typed), typed != YapStyleText.normalized(proposed) else { return false }
        if let long = pair(of: typed) {
            // Worth more than having typed the other form many times before.
            for form in [long] + shorthands(for: long) where form != typed { forms[form]?.scale(by: 0.5) }
            strengthen(form: typed, by: 2, at: now)
        } else {
            keptWords.strengthen(
                typed, by: 1, at: now, halfLife: Self.keptWordHalfLife, cap: 4, limit: Self.keptWordLimit
            )
        }
        return true
    }

    mutating func learnPair(_ shorthand: String, for longForm: String, at now: Int) -> Bool {
        guard let short = YapStyleText.word(shorthand), let shown = YapStyleText.phrase(longForm) else { return false }
        let long = YapStyleText.normalized(shown)
        guard short != long else { return false }
        if let known = YapShorthandTable.pairs[short] {
            // One meaning each: a common one is not redefined.
            guard YapStyleText.normalized(known) == long else { return false }
        } else {
            // Neither side may be the other side of a pair already, or they would chain.
            let isLongForm = learnedPairs[short] == nil && pair(of: short) != nil
            let isShorthand = YapShorthandTable.pairs[long] != nil || learnedPairs[long] != nil
            guard !isLongForm, !isShorthand else { return false }
            if let old = learnedPairs[short], YapStyleText.normalized(old) != long { forget(pair: short) }
            learnedPairs[short] = shown
            keptWords[short] = nil
        }
        strengthen(form: short, by: 2, at: now)
        while learnedPairs.count > Self.learnedPairLimit,
              let faintest = learnedPairs.keys.filter({ $0 != short }).min(by: {
                  let a = forms[$0]?.value(at: now, halfLife: Self.shorthandHalfLife) ?? 0
                  let b = forms[$1]?.value(at: now, halfLife: Self.shorthandHalfLife) ?? 0
                  return a != b ? a < b : $0 < $1
              }) {
            forget(pair: faintest)
        }
        return true
    }

    private mutating func forget(pair short: String) {
        learnedPairs[short] = nil
        forms = forms.filter { pair(of: $0.key) != nil }
    }

    func preferredForm(for text: String, at now: Int) -> String? {
        let form = YapStyleText.normalized(text)
        guard form.utf8.count <= YapStyleText.maximumPhraseBytes, let standing = standing(of: form, at: now) else {
            return nil
        }
        if standing.prefersShorthand, let best = standing.shorts.first {
            // "Hyderabad" has its capital anywhere: it does not ask for one in "hyd".
            if text == display(standing.long) { return best.form }
            return YapStyleText.matchingCase(of: text, best.form)
        }
        if standing.prefersLongForm {
            return YapStyleText.matchingCase(of: text, display(standing.long))
        }
        return nil
    }

    func suppressesCorrection(of typed: String, to proposed: String, at now: Int) -> Bool {
        guard let form = YapStyleText.word(typed), form != YapStyleText.normalized(proposed) else { return false }
        if let standing = standing(of: form, at: now) {
            // Someone who writes it both ways meant the one they typed.
            let own = forms[form]?.value(at: now, halfLife: Self.shorthandHalfLife) ?? 0
            let share = form == standing.long ? 1 - standing.shortShare : standing.shortShare
            return own >= Self.evidence && share >= 0.4
        }
        if (keptWords[form]?.value(at: now, halfLife: Self.keptWordHalfLife) ?? 0) >= Self.evidence { return true }
        return voiceStrength(of: form, at: now) > 0
    }

    /// How much of the user's own `word` is, 0 to 1.
    func strength(of word: String, at now: Int) -> Double {
        let form = YapStyleText.normalized(word)
        guard form.utf8.count <= YapStyleText.maximumPhraseBytes else { return 0 }
        if let standing = standing(of: form, at: now) {
            let isLong = form == standing.long
            guard isLong ? standing.prefersLongForm : standing.prefersShorthand else { return 0 }
            let own = forms[form]?.value(at: now, halfLife: Self.shorthandHalfLife) ?? 0
            return min(own / 6, 1) * (isLong ? 1 - standing.shortShare : standing.shortShare)
        }
        let kept = (keptWords[form]?.value(at: now, halfLife: Self.keptWordHalfLife) ?? 0) >= Self.evidence ? 0.5 : 0
        return max(kept, voiceStrength(of: form, at: now) * 0.5)
    }

    /// The pairs whose short form is the one the user writes.
    func shorthandHabits(at now: Int) -> Int {
        Set(forms.keys.compactMap(pair(of:))).filter { standing(of: $0, at: now)?.prefersShorthand == true }.count
    }

    func longFormHabits(at now: Int) -> Int {
        Set(forms.keys.compactMap(pair(of:))).filter { standing(of: $0, at: now)?.prefersLongForm == true }.count
    }

    /// Words that are this user's and not the dictionary's.
    var personalWords: Int { learnedPairs.count + keptWords.count + voiceTerms.count }

    // MARK: Voice

    /// Adds spoken terms. Nothing that was learned from typing is touched, and a word with a
    /// pair is left out: saying "because" says nothing about writing "cuz".
    mutating func spoke(_ terms: [String], at now: Int) -> Bool {
        var written = voiceTerms
        var index = voiceIndex
        for term in terms.prefix(200) {
            guard let shown = YapStyleText.phrase(term) else { continue }
            let form = YapStyleText.normalized(shown)
            guard form.count >= 2, pair(of: form) == nil else { continue }
            // The way it was written last is the way it is kept.
            if let old = index[form], old != shown {
                written[shown] = written.removeValue(forKey: old)
            }
            index[form] = shown
            written.strengthen(
                shown, by: 1, at: now, halfLife: Self.voiceHalfLife, cap: Self.weightMaximum, limit: Self.voiceTermLimit
            )
        }
        guard written != voiceTerms else { return false }
        voiceTerms = written
        return true
    }

    func voiceVocabulary(limit: Int, at now: Int) -> [String] {
        voiceTerms.ranked(at: now, halfLife: Self.voiceHalfLife, minimum: 0.1).prefix(max(0, limit)).map(\.key)
    }

    private func voiceStrength(of form: String, at now: Int) -> Double {
        guard let value = voiceIndex[form].flatMap({ voiceTerms[$0] })?.value(at: now, halfLife: Self.voiceHalfLife)
        else { return 0 }
        return value >= 0.1 ? min(value / 3, 1) : 0
    }

    // MARK: Punctuation, openers, reactions, swipes

    mutating func punctuated(_ event: YapPunctuationStyleEvent, in bucket: YapFieldStyleBucket, at now: Int) -> Bool {
        var style = fingerprints[bucket.rawValue] ?? YapFieldStyleFingerprint()
        switch event {
        case .deletedAutoCapital: style.relaxedCaps.override(at: now)
        case .keptAutoCapital: style.relaxedCaps.keep(at: now)
        case .typedLowercaseStart: style.relaxedCaps.confirm(at: now)
        case .typedCapitalStart: style.relaxedCaps.reverse(at: now)
        case .deletedDoubleSpacePeriod: style.noPeriod.override(at: now)
        case .keptDoubleSpacePeriod: style.noPeriod.keep(at: now)
        case .sentWithoutPeriod: style.noPeriod.confirm(at: now)
        case .typedTrailingPeriod: style.noPeriod.reverse(at: now)
        }
        guard style != fingerprints[bucket.rawValue] ?? YapFieldStyleFingerprint() else { return false }
        fingerprints[bucket.rawValue] = style
        return true
    }

    func fingerprint(_ bucket: YapFieldStyleBucket) -> YapFieldStyleFingerprint {
        fingerprints[bucket.rawValue] ?? YapFieldStyleFingerprint()
    }

    mutating func opened(with word: String, in bucket: YapFieldStyleBucket, at now: Int) -> Bool {
        guard let word = YapStyleText.word(word.trimmingCharacters(in: Self.edges)) else { return false }
        openers[bucket.rawValue, default: [:]].strengthen(
            word, by: 1, at: now, halfLife: Self.openerHalfLife, cap: Self.weightMaximum, limit: Self.openerLimit
        )
        return true
    }

    func topOpeners(in bucket: YapFieldStyleBucket, limit: Int, at now: Int) -> [String] {
        (openers[bucket.rawValue] ?? [:])
            .ranked(at: now, halfLife: Self.openerHalfLife, minimum: Self.openerEvidence)
            .prefix(max(0, limit)).map { YapStyleText.display($0.key) }
    }

    mutating func reacted(_ emoji: String, after word: String, at now: Int) -> Bool {
        guard let emoji = YapReactionTable.emoji(emoji), let key = YapReactionTable.key(for: word) else { return false }
        reactions[key, default: [:]].strengthen(
            emoji, by: 1, at: now, halfLife: Self.reactionHalfLife, cap: Self.weightMaximum, limit: Self.reactionsPerWord
        )
        return true
    }

    func reactions(for word: String, limit: Int, at now: Int) -> [String] {
        guard let key = YapReactionTable.key(for: word) else { return [] }
        return (reactions[key] ?? [:]).ranked(at: now, halfLife: Self.reactionHalfLife, minimum: 0.1)
            .prefix(max(0, limit)).map(\.key)
    }

    /// The emoji used most after any word.
    func topReactions(limit: Int, at now: Int) -> [String] {
        var totals: [String: Double] = [:]
        for emoji in reactions.values.joined() {
            totals[emoji.key, default: 0] += emoji.value.value(at: now, halfLife: Self.reactionHalfLife)
        }
        return totals.filter { $0.value >= 0.1 }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(max(0, limit)).map(\.key)
    }

    mutating func corrected(
        swipe intended: String, from misdecoded: String, curvatures: (intended: Double?, misdecoded: Double?)
    ) -> Bool {
        guard swipe.learn(
            intended: intended, misdecoded: misdecoded,
            intendedCurvature: curvatures.intended, misdecodedCurvature: curvatures.misdecoded
        ) else { return false }
        swipeTunes = min(swipeTunes + 1, Self.countLimit)
        return true
    }

    mutating func sent(at now: Int) { burst.send(at: now) }

    // MARK: Days

    mutating func count(at date: Date, calendar: Calendar, _ change: (inout YapTypingDayCounters, Int) -> Void) {
        let key = YapTypingDayCounters.key(for: date, calendar: calendar)
        var day = days.first { $0.day == key } ?? YapTypingDayCounters(day: key)
        change(&day, YapTypingDayCounters.hour(of: date, calendar: calendar))
        // A day still to come is from a clock that was wrong. Tomorrow may be a time zone.
        let latest = YapTypingDayCounters.key(for: date.addingTimeInterval(Self.day), calendar: calendar)
        days = Array((days.filter { $0.day != key && $0.day <= latest } + [day.bounded()])
            .sorted { $0.day < $1.day }.suffix(Self.dayLimit))
    }

    // MARK: Disk

    private enum CodingKeys: String, CodingKey {
        case lineage, resetID = "reset", forms, learnedPairs = "pairs", keptWords = "kept", fingerprints = "style", openers
        case reactions, voiceTerms = "voice", swipe, swipeTunes = "tunes", burst, days
    }

    /// A part that cannot be read is lost on its own. What is worked out from the parts is
    /// not there yet: `sanitized` does that, and what was read is not used without it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        typealias Weights = [String: YapStyleWeight]
        lineage = (try? c.decode(UUID.self, forKey: .lineage)) ?? UUID()
        // One that cannot be read is not the same as none: it fits no stamp.
        resetID = c.contains(.resetID) ? (try? c.decode(UUID.self, forKey: .resetID)) ?? UUID() : nil
        learnedPairs = (try? c.decode([String: String].self, forKey: .learnedPairs)) ?? [:]
        forms = (try? c.decode(Weights.self, forKey: .forms)) ?? [:]
        keptWords = (try? c.decode(Weights.self, forKey: .keptWords)) ?? [:]
        fingerprints = (try? c.decode([String: YapFieldStyleFingerprint].self, forKey: .fingerprints)) ?? [:]
        openers = (try? c.decode([String: Weights].self, forKey: .openers)) ?? [:]
        reactions = (try? c.decode([String: Weights].self, forKey: .reactions)) ?? [:]
        voiceTerms = (try? c.decode(Weights.self, forKey: .voiceTerms)) ?? [:]
        swipe = (try? c.decode(YapSwipeCurveStyle.self, forKey: .swipe)) ?? .neutral
        swipeTunes = min(max(0, c.yapInt(.swipeTunes) ?? 0), Self.countLimit)
        burst = (try? c.decode(YapStyleBurst.self, forKey: .burst)) ?? YapStyleBurst()
        days = (try? c.decode([YapTypingDayCounters].self, forKey: .days)) ?? []
    }

    /// What is in the file held to the same rules as what is learned, whoever wrote it.
    func sanitized(now: Int) -> YapTextingStyleState {
        var state = self
        func present(_ weights: [String: YapStyleWeight]) -> [String: YapStyleWeight] {
            weights.compactMapValues { weight in
                var weight = weight
                weight.forgetFuture(now: now)
                return weight.weight > 0 ? weight : nil
            }
        }
        var pairs: [String: String] = [:]
        for (short, long) in learnedPairs.sorted(by: { $0.key < $1.key }).prefix(Self.learnedPairLimit)
        where YapStyleText.word(short) == short && YapShorthandTable.pairs[short] == nil {
            pairs[short] = YapStyleText.phrase(long)
        }
        state.learnedPairs = pairs.filter { short, long in
            let form = YapStyleText.normalized(long)
            return form != short && pairs[form] == nil && YapShorthandTable.pairs[form] == nil
                && YapShorthandTable.longForms[short] == nil
        }
        let paired = state
        state.forms = present(forms).filter { paired.pair(of: $0.key) != nil }
        state.keptWords = present(keptWords)
            .filter { YapStyleText.word($0.key) == $0.key && paired.pair(of: $0.key) == nil }
            .strongest(Self.keptWordLimit, at: now, halfLife: Self.keptWordHalfLife)
        state.voiceTerms = present(voiceTerms).filter { YapStyleText.phrase($0.key) == $0.key }
            .strongest(Self.voiceTermLimit, at: now, halfLife: Self.voiceHalfLife)

        let buckets = Set(YapFieldStyleBucket.allCases.map(\.rawValue))
        state.fingerprints = fingerprints.filter { buckets.contains($0.key) }.mapValues { style in
            var style = style
            style.relaxedCaps.forgetFuture(now: now)
            style.noPeriod.forgetFuture(now: now)
            return style
        }
        state.openers = openers.filter { buckets.contains($0.key) }.mapValues { words in
            present(words).filter { YapStyleText.word($0.key) == $0.key }
                .strongest(Self.openerLimit, at: now, halfLife: Self.openerHalfLife)
        }
        state.reactions = reactions.filter { YapReactionTable.words.contains($0.key) }.mapValues { emoji in
            present(emoji).filter { YapReactionTable.emoji($0.key) == $0.key }
                .strongest(Self.reactionsPerWord, at: now, halfLife: Self.reactionHalfLife)
        }
        var seen = Set<Int>()
        state.days = Array(days.filter { $0.day > 0 && seen.insert($0.day).inserted }.map { $0.bounded() }
            .sorted { $0.day < $1.day }.suffix(Self.dayLimit))
        return state
    }

    /// The same with the faintest half of everything that grows let go of.
    func thinned(now: Int) -> YapTextingStyleState {
        var state = self
        state.voiceTerms = voiceTerms.strongest(voiceTerms.count / 2, at: now, halfLife: Self.voiceHalfLife)
        state.keptWords = keptWords.strongest(keptWords.count / 2, at: now, halfLife: Self.keptWordHalfLife)
        state.openers = openers.mapValues {
            $0.strongest($0.count / 2, at: now, halfLife: Self.openerHalfLife)
        }
        state.days = Array(days.suffix(days.count / 2))
        let pairs = learnedPairs.keys.sorted {
            (forms[$0]?.weight ?? 0, $1) > (forms[$1]?.weight ?? 0, $0)
        }
        for short in pairs.suffix(pairs.count - pairs.count / 2) { state.forget(pair: short) }
        return state
    }
}
