import Foundation

// People & Voices, and Quick Sort: which unnamed voices are one person, which are asked about
// next, and what taking an answer back means. Nothing here reads a file, a screen or a clock.
//
// The Mac has the same rules in `native/Sources/yap-helper/People/QuickSort.swift`.

// MARK: - Words

/// The four states a voice can be in. Nothing else is shown.
public enum YapVoiceState: String, Codable, Sendable, CaseIterable {
    case known
    /// "Sounds like Maya", until the user says so.
    case guess
    case unsorted
    /// A television, a crowd, an echo. Never asked about again.
    case notAPerson
}

/// How well Yap knows a voice: three dots, never a count.
public enum YapVoiceStrength: Int, Codable, Sendable, CaseIterable, Comparable {
    case none, learning, good, strong

    public init(samples: Int) {
        switch samples {
        case ..<1: self = .none
        case 1...2: self = .learning
        case 3...7: self = .good
        default: self = .strong
        }
    }

    /// How many of the three dots are filled.
    public var dots: Int { rawValue }

    public var label: String {
        switch self {
        case .none: return "Voice not learned yet"
        case .learning: return "Learning"
        case .good: return "Good"
        case .strong: return "Strong"
        }
    }

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Somebody a voice may belong to.
public struct YapVoiceCandidate: Equatable, Identifiable, Sendable {
    public var personID: String
    public var name: String
    /// The cosine of the two voices, or 0 when they were not compared.
    public var score: Double
    public var isSelf: Bool

    public var id: String { personID }

    public init(personID: String, name: String, score: Double, isSelf: Bool = false) {
        self.personID = personID
        self.name = name
        self.score = score
        self.isSelf = isSelf
    }

    /// 0 to 99, as people read it: a voice across a room scores low as a cosine and is usually
    /// right. The same scale as the Mac's `SpeakerMatchSuggestion.percent`.
    public var percent: Int {
        guard score.isFinite else { return 0 }
        if score >= 0.90 { return 99 }
        let raw = score >= 0.68 ? 90 + (score - 0.68) * 80 : 72 + (score - 0.50) * 100
        return Int(min(98, max(0, raw.rounded())))
    }
}

/// One unnamed voice of one conversation.
public struct YapUnsortedVoice: Equatable, Identifiable, Sendable {
    public var id: String
    public var conversationID: String
    public var heardAt: Date
    public var speechSeconds: Double
    public var turnCount: Int
    /// What it sounded like, at unit length. `nil` when it was not kept.
    public var vector: [Float]?
    /// The model `vector` is from. Vectors of two models are never compared.
    public var space: String?
    public var candidates: [YapVoiceCandidate]
    /// How often the user has said "Not sure".
    public var skips: Int
    public var isNotAPerson: Bool

    public init(
        id: String, conversationID: String, heardAt: Date, speechSeconds: Double, turnCount: Int,
        vector: [Float]? = nil, space: String? = nil, candidates: [YapVoiceCandidate] = [], skips: Int = 0,
        isNotAPerson: Bool = false
    ) {
        self.id = id
        self.conversationID = conversationID
        self.heardAt = heardAt
        self.speechSeconds = speechSeconds
        self.turnCount = turnCount
        self.vector = vector
        self.space = space
        self.candidates = candidates
        self.skips = skips
        self.isNotAPerson = isNotAPerson
    }
}

/// One card: the same voice in one conversation or several.
public struct YapVoiceGroup: Equatable, Identifiable, Sendable {
    /// The one with the most speech first.
    public private(set) var voices: [YapUnsortedVoice]

    init(_ voices: [YapUnsortedVoice]) { self.voices = voices.sorted(by: YapQuickSort.isBigger) }

    public var id: String { voices.first?.id ?? "" }
    public var speechSeconds: Double { voices.reduce(0) { $0 + $1.speechSeconds } }
    public var turnCount: Int { voices.reduce(0) { $0 + $1.turnCount } }
    public var conversationCount: Int { Set(voices.map(\.conversationID)).count }
    public var skips: Int { voices.map(\.skips).max() ?? 0 }
    public var lastHeardAt: Date? { voices.map(\.heardAt).max() }

    /// Who it may be, the most alike first: the average over its voices, by how much each said.
    public var candidates: [YapVoiceCandidate] {
        var sums: [String: (candidate: YapVoiceCandidate, score: Double, weight: Double)] = [:]
        for voice in voices {
            let weight = max(0.001, voice.speechSeconds)
            for candidate in voice.candidates where candidate.score.isFinite {
                let sum = sums[candidate.personID] ?? (candidate, 0, 0)
                sums[candidate.personID] = (candidate, sum.score + candidate.score * weight, sum.weight + weight)
            }
        }
        return sums.values.map { sum in
            var candidate = sum.candidate
            candidate.score = sum.score / sum.weight
            return candidate
        }.sorted { $0.score != $1.score ? $0.score > $1.score : ($0.name, $0.personID) < ($1.name, $1.personID) }
    }

    /// Who it sounds like, when one person stands out.
    public var suggestion: YapVoiceCandidate? {
        let ranked = candidates
        guard let best = ranked.first, best.score >= YapQuickSort.guessFloor else { return nil }
        if ranked.count > 1, best.score - ranked[1].score < YapQuickSort.guessMargin { return nil }
        return best
    }

    public var state: YapVoiceState { suggestion == nil ? .unsorted : .guess }

    /// "17 turns in 3 conversations".
    public var extent: String {
        let turns = turnCount == 1 ? "1 turn" : "\(turnCount) turns"
        return conversationCount > 1 ? "\(turns) in \(conversationCount) conversations" : turns
    }

    /// The people to choose from, by key: 1 is always Me (`nil` here), 2 to 9 are the likeliest.
    public func choices(among people: [YapVoiceCandidate]) -> [YapVoiceCandidate] {
        var seen = Set<String>()
        return (candidates + people).filter { !$0.isSelf && seen.insert($0.personID).inserted }
            .prefix(YapQuickSort.maximumChoices).map { $0 }
    }
}

// MARK: - Grouping and Ranking

public enum YapQuickSort {
    /// Less speech than this says too little about a voice to ask about it.
    public static let minimumSeconds = 6.0
    public static let batchSize = 8
    public static let secondsPerCard = 4.0
    /// Said "Not sure" this often, a voice is parked.
    public static let parkedAfterSkips = 2
    public static let clipSeconds = 3.0
    static let maximumChoices = 8

    /// How alike two voices of different conversations have to be to share a card. Higher than
    /// what puts a name on a voice: one answer names them all.
    static let joinSimilarity: Float = 0.70
    /// And no voice on the card may be less like any other than this.
    static let floorSimilarity: Float = 0.55
    static let guessFloor = 0.50
    static let guessMargin = 0.03
    /// More voices than this are not compared with each other. The biggest are.
    static let comparedLimit = 1_500

    static func isBigger(_ a: YapUnsortedVoice, _ b: YapUnsortedVoice) -> Bool {
        a.speechSeconds != b.speechSeconds ? a.speechSeconds > b.speechSeconds : a.id < b.id
    }

    /// Whether a voice is asked about at all.
    public static func isSortable(_ voice: YapUnsortedVoice) -> Bool {
        voice.speechSeconds >= minimumSeconds && !voice.isNotAPerson && voice.skips < parkedAfterSkips
    }

    /// The voices to ask about, those that sound like one person on one card, in the order they
    /// are asked about: the biggest first, then the ones Yap has a guess for, the surest first.
    /// What was skipped once comes after both.
    ///
    /// Two voices of the same conversation are never put together: there they were told apart.
    public static func cards(_ voices: [YapUnsortedVoice]) -> [YapVoiceGroup] {
        let sorted = voices.filter(isSortable).sorted(by: isBigger)
        var groups: [Draft] = []
        for (index, voice) in sorted.enumerated() {
            let draft = Draft(voice)
            guard index < comparedLimit, draft.space != nil else {
                groups.append(draft)
                continue
            }
            var best: (index: Int, similarity: Float)?
            for (at, group) in groups.enumerated() {
                guard let similarity = group.similarity(to: draft) else { continue }
                if best.map({ similarity > $0.similarity }) ?? true { best = (at, similarity) }
            }
            if let best { groups[best.index].absorb(draft) } else { groups.append(draft) }
        }
        return groups.map { YapVoiceGroup($0.voices) }.sorted(by: comesFirst)
    }

    static func comesFirst(_ a: YapVoiceGroup, _ b: YapVoiceGroup) -> Bool {
        if (a.skips > 0) != (b.skips > 0) { return a.skips == 0 }
        let first = a.suggestion, second = b.suggestion
        if (first == nil) != (second == nil) { return first == nil }
        if let first, let second, first.score != second.score { return first.score > second.score }
        return a.speechSeconds != b.speechSeconds ? a.speechSeconds > b.speechSeconds : a.id < b.id
    }

    public static func batch(_ cards: [YapVoiceGroup]) -> [YapVoiceGroup] { Array(cards.prefix(batchSize)) }

    public static func estimatedSeconds(cards: Int) -> Int { Int((Double(max(0, cards)) * secondsPerCard).rounded()) }

    /// "12 unnamed voices · about 48 sec".
    public static func bannerTitle(cards: Int) -> String {
        let seconds = estimatedSeconds(cards: cards)
        let time = seconds < 90 ? "\(seconds) sec" : "\(Int((Double(seconds) / 60).rounded())) min"
        return "\(cards) unnamed voice\(cards == 1 ? "" : "s") · about \(time)"
    }

    /// Voices that are taken for one, while they are being put together.
    private struct Draft {
        var voices: [YapUnsortedVoice]
        var units: [[Float]] = []
        var sum: [Float] = []
        var space: String?

        init(_ voice: YapUnsortedVoice) {
            voices = [voice]
            guard let space = voice.space, let unit = voice.vector.flatMap(YapQuickSort.unit) else { return }
            self.space = space
            units = [unit]
            sum = unit.map { $0 * Float(max(1, voice.speechSeconds)) }
        }

        /// `nil` when the two do not belong together.
        func similarity(to other: Draft) -> Float? {
            guard let space, space == other.space, let theirs = other.units.first, sum.count == theirs.count,
                  !voices.contains(where: { mine in other.voices.contains { $0.conversationID == mine.conversationID } }),
                  let centroid = YapQuickSort.unit(sum) else { return nil }
            let similarity = YapQuickSort.dot(centroid, theirs)
            guard similarity >= joinSimilarity, units.allSatisfy({ YapQuickSort.dot($0, theirs) >= floorSimilarity })
            else { return nil }
            return similarity
        }

        mutating func absorb(_ other: Draft) {
            voices += other.voices
            units += other.units
            for index in sum.indices { sum[index] += other.sum[index] }
        }
    }

    static func unit(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return nil }
        let length = vector.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
        guard length > 1e-6, length.isFinite else { return nil }
        return vector.map { Float(Double($0) / length) }
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var sum: Float = 0
        for index in 0..<min(a.count, b.count) { sum += a[index] * b[index] }
        return sum
    }
}

// MARK: - A Batch

public enum YapQuickSortAnswer: Equatable, Sendable {
    case named(String)
    case notAPerson
    case notSure
    /// Put together with another card, which is then asked about for both.
    case merged(into: String)
}

/// Up to eight cards, the answers so far, and the way back from each. `Receipt` is whatever the
/// platform needs to undo an answer it has carried out.
public struct YapQuickSortBatch<Receipt> {
    private struct Step {
        var cards: [YapVoiceGroup]
        var index: Int
        var answer: YapQuickSortAnswer
        var turns: Int
        var receipt: Receipt?
    }

    public private(set) var cards: [YapVoiceGroup]
    public private(set) var index = 0
    private var steps: [Step] = []

    public init(cards: [YapVoiceGroup]) { self.cards = YapQuickSort.batch(cards) }

    public var current: YapVoiceGroup? { index < cards.count ? cards[index] : nil }
    public var isFinished: Bool { index >= cards.count }
    public var canUndo: Bool { !steps.isEmpty }
    public var answers: [YapQuickSortAnswer] { steps.map(\.answer) }

    /// Notes an answer that was carried out, and goes on to the next card.
    public mutating func record(_ answer: YapQuickSortAnswer, receipt: Receipt?) {
        guard let current else { return }
        steps.append(Step(cards: cards, index: index, answer: answer, turns: current.turnCount, receipt: receipt))
        index += 1
    }

    /// Puts the card being asked about together with a later one of this batch.
    public mutating func mergeCurrent(into id: String) -> Bool {
        guard let current, let at = cards.indices.first(where: { $0 > index && cards[$0].id == id }) else { return false }
        steps.append(Step(cards: cards, index: index, answer: .merged(into: id), turns: 0, receipt: nil))
        cards[at] = YapVoiceGroup(cards[at].voices + current.voices)
        cards.remove(at: index)
        return true
    }

    /// The last answer's receipt, to be undone by the caller first. `nil` when there is nothing
    /// on disk to undo.
    public var lastReceipt: Receipt? { steps.last?.receipt }

    /// Back to the card the last answer was about.
    public mutating func takeBackLast() {
        guard let step = steps.popLast() else { return }
        cards = step.cards
        index = step.index
    }

    /// Voices that got a name or were said to be nobody's.
    public var sortedCount: Int {
        steps.filter { step in
            switch step.answer {
            case .named, .notAPerson: return true
            case .notSure, .merged: return false
            }
        }.count
    }

    public var turnsNamed: Int {
        steps.reduce(0) { sum, step in
            if case .named = step.answer { return sum + step.turns }
            return sum
        }
    }

    /// "8 voices sorted · 112 turns named".
    public var summary: String {
        "\(sortedCount) voice\(sortedCount == 1 ? "" : "s") sorted · \(turnsNamed) turn\(turnsNamed == 1 ? "" : "s") named"
    }
}

extension YapQuickSortBatch: Sendable where Receipt: Sendable {}

// MARK: - Recognition Record

/// How often Yap was right about somebody, counted from what the user said and nothing else.
public struct YapRecognitionRecord: Equatable, Sendable {
    /// The last answers that count.
    public static let window = 50

    public var confirmed: Int
    public var corrected: Int

    /// - Parameter answers: oldest first, true where the user agreed.
    public init(answers: [Bool]) {
        let recent = answers.suffix(Self.window)
        confirmed = recent.filter { $0 }.count
        corrected = recent.count - confirmed
    }

    /// "Recognised 41 of the last 44 times". `nil` before the user has answered once.
    public var line: String? {
        let total = confirmed + corrected
        guard total > 0 else { return nil }
        return total == 1
            ? (confirmed == 1 ? "Recognised the one time you checked" : "Not recognised the one time you checked")
            : "Recognised \(confirmed) of the last \(total) times"
    }
}

// MARK: - Reminders

/// What is remembered about reminding.
public struct YapSortReminderState: Codable, Equatable, Sendable {
    public var dismissals = 0
    public var quietUntil: Date?
    public var lastShownAt: Date?
    /// "Don't remind me".
    public var isOff = false

    public init() {}
}

/// When Yap may bring up unnamed voices by itself. It never does so with a notification, and
/// never puts a number on the app's icon.
public enum YapSortReminder {
    public static let minimumVoices = 8
    public static let minimumTurns = 40
    public static let turnWindow: TimeInterval = 7 * day
    static let quietDays = [3, 7, 30]
    static let day: TimeInterval = 24 * 3600

    /// Asked when Yap is opened.
    ///
    /// - Parameters:
    ///   - sortable: cards there are to sort.
    ///   - unnamedTurns: turns of those voices in the last seven days.
    public static func shouldShow(
        _ state: YapSortReminderState, sortable: Int, unnamedTurns: Int, isRecording: Bool, isLocked: Bool, now: Date
    ) -> Bool {
        guard !isRecording, !isLocked, !state.isOff, sortable > 0, state.dismissals <= quietDays.count,
              sortable >= minimumVoices || unnamedTurns >= minimumTurns else { return false }
        if let quiet = state.quietUntil, now < quiet { return false }
        // A clock that was set back does not silence it for good.
        if let shown = state.lastShownAt, abs(now.timeIntervalSince(shown)) < day { return false }
        return true
    }

    public static func shown(_ state: YapSortReminderState, now: Date) -> YapSortReminderState {
        var next = state
        next.lastShownAt = now
        return next
    }

    /// Quiet for 3 days, then 7, then 30. Sent away a fourth time, only the banner in People &
    /// Voices is left.
    public static func dismissed(_ state: YapSortReminderState, now: Date) -> YapSortReminderState {
        var next = state
        next.dismissals += 1
        next.quietUntil = now.addingTimeInterval(Double(quietDays[min(next.dismissals, quietDays.count) - 1]) * day)
        return next
    }

    /// A batch was finished: the count starts again. "Don't remind me" stays.
    public static func finishedBatch(_ state: YapSortReminderState) -> YapSortReminderState {
        var next = YapSortReminderState()
        next.isOff = state.isOff
        next.lastShownAt = state.lastShownAt
        return next
    }

    public static func setOff(_ state: YapSortReminderState, _ isOff: Bool) -> YapSortReminderState {
        var next = isOff ? state : YapSortReminderState()
        next.isOff = isOff
        return next
    }

    /// "3 new voices in this meeting · name them". `nil` when there are none.
    public static func meetingLine(newVoices: Int) -> String? {
        guard newVoices > 0 else { return nil }
        return "\(newVoices) new voice\(newVoices == 1 ? "" : "s") in this meeting · name \(newVoices == 1 ? "it" : "them")"
    }
}
