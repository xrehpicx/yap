import Foundation

/// A message to offer once another was sent.
public struct YapFollowUp: Equatable, Hashable, Sendable, YapRedactedDebugOutput {
    public enum Source: String, Sendable {
        /// The user has sent it after this message, or one like it, before.
        case personal
        /// They send it often at this time of day.
        case habit
        /// One of Yap's own.
        case starter

        /// Learned from the user, and hidden by everything that hides what is.
        public var isPersonal: Bool { self != .starter }
    }

    public var text: String
    public var source: Source
    /// Higher is likelier. Only comparable within one list.
    public var score: Double

    public init(text: String, source: Source, score: Double) {
        self.text = text
        self.source = source
        self.score = score
    }

    public var redactedSummary: String { "YapFollowUp(\(source.rawValue), \(text.count) characters)" }
}

/// A message that was sent, as far as follow-ups go.
struct YapFollowUpMessage: Equatable, Sendable, YapRedactedDebugOutput {
    static let offeredWords = 12
    static let offeredBytes = 120

    /// Single spaces.
    let text: String
    /// The same for the same words, whatever their capitals and marks. Short messages can be
    /// guessed from it, so it is as private as they are.
    let id: UInt64
    let kind: YapMessageKind?
    /// It is short enough to be offered whole.
    let canBeOffered: Bool

    /// `nil` for one with nothing in it, and for one that may hold a password, a code, an address
    /// or a link: that is neither learned nor answered to.
    init?(_ raw: String) {
        let words = raw.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, YapSentenceText.isHarmless(raw) else { return nil }
        text = words.joined(separator: " ")
        id = YapSentenceText.joined(words.map { YapSentenceText.hash($0) }[...])
        kind = YapFollowUpStarters.kind(of: text)
        canBeOffered = words.count <= Self.offeredWords && text.utf8.count <= Self.offeredBytes
            && !raw.trimmingCharacters(in: .whitespacesAndNewlines).contains(where: \.isNewline)
    }

    var redactedSummary: String { "YapFollowUpMessage(\(kind?.rawValue ?? "any"), \(text.count) characters)" }
}

/// One message the user sent right after another, and how often.
///
/// Of the first there is only a number and what it was about. The second is there in full, to be
/// offered.
struct YapFollowUpPair: Equatable, Sendable {
    struct Key: Hashable, Sendable {
        var first: UInt64
        var next: UInt64
    }

    /// Night, morning, afternoon and evening.
    static let dayParts = 4
    private static let countLimit = 1_000

    var key: Key
    var kind: YapMessageKind?
    var text: String
    /// By part of the day. They and `rejects` only ever go up, so that two processes can put
    /// theirs together by taking the higher.
    var uses = [Int](repeating: 0, count: YapFollowUpPair.dayParts)
    var rejects = 0
    /// Seconds since 2001.
    var lastUsed: Double

    var total: Int { uses.reduce(0, +) }
    /// One that was taken straight back out has to be sent again more often to make up for it.
    var net: Int { total - 2 * rejects }

    mutating func use(in part: Int) { uses[part] = min(uses[part] + 1, Self.countLimit) }
    mutating func reject() { rejects = min(rejects + 1, Self.countLimit) }

    func fading(at now: Double) -> Double { exp2(-max(now - lastUsed, 0) / YapFollowUpStore.halfLife) }

    static func dayPart(of hour: Int) -> Int { min(max(hour, 0), 23) / 6 }
}

/// Which messages are likely to follow one that was just sent. Fast enough for the main thread,
/// with everything there may be to go through: it knows a message by a number, and reads none.
///
/// It goes from the certain to the likely: what followed the very same message, what followed one
/// about the same thing, what is sent often at this time of day, and Yap's own. With none of
/// those, nothing is offered.
enum YapFollowUpEngine {
    static let limit = 3
    /// Once may have been chance, or an app's "clear" button.
    static let pairUses = 2
    /// What has nothing to do with the last message has to be a real habit.
    static let habitUses = 4
    /// How much of what followed a message this has to be.
    static let minimumShare = 0.25

    private struct Tally {
        var text: String
        var lastUsed: Double
        var net = 0
        var weight = 0.0
        var firsts = 0

        init(_ pair: YapFollowUpPair) {
            text = pair.text
            lastUsed = pair.lastUsed
        }

        mutating func add(_ count: Int, _ pair: YapFollowUpPair, at now: Double) {
            net += count
            weight += Double(count) * pair.fading(at: now)
            firsts += 1
            if pair.lastUsed > lastUsed {
                text = pair.text
                lastUsed = pair.lastUsed
            }
        }
    }

    /// - Parameters:
    ///   - pairs: what was learned. Empty where that may not be used.
    ///   - recent: what was sent in this conversation just now, by `id`. None of it comes again.
    static func followUps(
        to message: YapFollowUpMessage, pairs: some Collection<YapFollowUpPair>, recent: Set<UInt64> = [],
        hour: Int, now: Double, limit: Int = YapFollowUpEngine.limit
    ) -> [YapFollowUp] {
        guard limit > 0 else { return [] }
        let part = YapFollowUpPair.dayPart(of: hour)
        var same: [UInt64: Tally] = [:], alike: [UInt64: Tally] = [:], usual: [UInt64: Tally] = [:]
        var unwanted: [UInt64: Int] = [:]
        for pair in pairs {
            let next = pair.key.next
            if pair.rejects > 0 { unwanted[next, default: 0] += pair.net }
            if pair.key.first == message.id { same[next, default: Tally(pair)].add(pair.net, pair, at: now) }
            if let kind = message.kind, pair.kind == kind { alike[next, default: Tally(pair)].add(pair.net, pair, at: now) }
            if pair.uses[part] > 0 { usual[next, default: Tally(pair)].add(min(pair.uses[part], pair.net), pair, at: now) }
        }

        var found: [UInt64: YapFollowUp] = [:]
        func offer(_ tallies: [UInt64: Tally], base: Double, source: YapFollowUp.Source, _ isLikely: (Tally) -> Bool) {
            let all = Double(max(tallies.values.reduce(0) { $0 + max($1.net, 0) }, 1))
            for (id, tally) in tallies where found[id] == nil && isLikely(tally) && Double(tally.net) / all >= minimumShare {
                // Below nothing where an old habit was taken back out lately: that weighs more by now.
                let weight = max(tally.weight, 0)
                // Never as much as the step to the next, more certain list.
                let habit = weight / (weight + 4)
                found[id] = YapFollowUp(text: tally.text, source: source, score: base + 0.9 * habit)
            }
        }
        offer(same, base: 3, source: .personal) { $0.net >= pairUses }
        offer(alike, base: 2, source: .personal) { $0.net >= pairUses }
        offer(usual, base: 1, source: .habit) { $0.net >= habitUses && $0.firsts > 1 }
        if let kind = message.kind {
            let texts = starters[kind] ?? []
            for (place, starter) in texts.enumerated() where found[starter.id] == nil && unwanted[starter.id] ?? 1 > 0 {
                let order = Double(place) / Double(max(texts.count, 1))
                found[starter.id] = YapFollowUp(text: starter.text, source: .starter, score: 0.9 - 0.5 * order)
            }
        }
        return found.filter { $0.key != message.id && !recent.contains($0.key) }.values
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.text < $1.text }
            .prefix(limit).map { $0 }
    }

    /// Yap's own, with the number each is known by. Worked out once.
    private static let starters: [YapMessageKind: [(id: UInt64, text: String)]] = Dictionary(
        uniqueKeysWithValues: YapMessageKind.allCases.map { kind in
            (kind, YapFollowUpStarters.texts(for: kind).compactMap { text in YapFollowUpMessage(text).map { ($0.id, text) } })
        }
    )
}
