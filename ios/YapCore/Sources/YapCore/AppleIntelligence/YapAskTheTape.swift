import Foundation

// Ask the Tape: a question about what was said, answered from it, with every sentence leading back
// to the moment it comes from.
//
// Apple's on-device model writes the answer in the app (`YapAskTheTapeService`). It is only ever
// shown lines that were found here, each under a short name ("T3"), and only a sentence that names
// one of them is kept. Nothing of a question or an answer is saved or logged.

// MARK: - What Can Be Asked About

/// An Ambient moment or a meeting, as it is searched. Made only of what may be read right now.
public struct YapTapeDocument: Equatable, Sendable, YapPrivateContent {
    public enum Kind: Equatable, Sendable {
        case moment
        case meeting
    }

    public struct Passage: Equatable, Sendable, YapPrivateContent {
        /// The turn's id, or "notes", "summary", "highlight" as in `YapSemanticDocument`.
        public let id: String
        public let turnID: UUID?
        public let speaker: String?
        public let text: String
        public let at: Date
    }

    public let id: String
    public let kind: Kind
    /// `nil` for an Ambient moment, which has none.
    public let title: String?
    public let passages: [Passage]

    public init(episode: YapAmbientEpisode) {
        id = episode.id
        kind = .moment
        title = nil
        passages = episode.turns.map(Self.passage)
    }

    /// `nil` for a meeting that is locked, or still being recorded.
    public init?(meeting entry: YapMeetingLibraryEntry) {
        guard !entry.isLocked, !entry.isRecording, !entry.isAmbient else { return nil }
        id = entry.id
        kind = .meeting
        title = entry.title
        func written(_ id: String, _ text: String?) -> [Passage] {
            guard let text, !text.isEmpty else { return [] }
            return [Passage(id: id, turnID: nil, speaker: nil, text: text, at: entry.startedAt)]
        }
        // A meeting from the Mac comes without its transcript. With one, the highlights are the same
        // words again and the summary is Yap's own count of them.
        let retold = entry.turns.isEmpty
            ? (entry.vibes?.highlights ?? []).flatMap { written("highlight", $0) } + written("summary", entry.brief.summary) : []
        passages = entry.turns.map(Self.passage) + written("notes", entry.notes) + retold
    }

    private static func passage(_ turn: YapTranscriptTurn) -> Passage {
        Passage(id: turn.id.uuidString, turnID: turn.id, speaker: turn.speaker, text: turn.text, at: turn.timestamp)
    }
}

/// The time a question is about, when it names one: "yesterday", "on Tuesday", "this week".
public enum YapTapeWhen {
    public static func range(in question: String, now: Date, calendar: Calendar = .current) -> Range<Date>? {
        let words = YapOnDeviceText.words(question)
        let text = " " + words.joined(separator: " ") + " "
        let today = calendar.startOfDay(for: now)
        func days(_ from: Int, _ until: Int) -> Range<Date>? {
            guard let start = calendar.date(byAdding: .day, value: from, to: today),
                  let end = calendar.date(byAdding: .day, value: until, to: today), start < end else { return nil }
            return start..<end
        }
        if text.contains(" yesterday ") { return days(-1, 0) }
        if [" today ", " this morning ", " this afternoon ", " tonight ", " this evening "].contains(where: text.contains) { return days(0, 1) }
        if text.contains(" last week ") || text.contains(" past week ") { return days(-7, 1) }
        if text.contains(" this week "), let week = calendar.dateInterval(of: .weekOfYear, for: now) { return week.start..<week.end }
        // "By Friday" is when something is due, and not when it was said.
        for (index, name) in ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"].enumerated() {
            guard text.contains(" on \(name) ") || text.contains(" last \(name) ") else { continue }
            let back = (calendar.component(.weekday, from: now) - (index + 1) + 7) % 7
            let since = back == 0 && text.contains(" last \(name) ") ? 7 : back
            return days(-since, 1 - since)
        }
        return nil
    }
}

// MARK: - Searching

public struct YapTapeHit: Equatable, Sendable, YapPrivateContent {
    public let documentID: String
    public let kind: YapTapeDocument.Kind
    public let title: String?
    public let passage: YapTapeDocument.Passage
}

public enum YapTapeSearch {
    /// Words of a question that are about the asking, and not about what was said.
    private static let asking: Set<String> = [
        "tell", "remind", "remember", "recall", "find", "show", "give", "anyone", "anybody", "someone", "somebody",
        "today", "yesterday", "tonight", "morning", "afternoon", "evening", "week", "last", "past", "time",
        "happen", "happened", "happening", "going", "new", "talk", "talked", "talking", "mention", "mentioned", "discuss", "discussed", "tape",
    ]

    /// Whether it says what it is about, and not only when: "what happened yesterday" does not.
    public static func namesASubject(_ query: String) -> Bool { !terms(query).isEmpty }

    private static func terms(_ query: String) -> Set<String> {
        let words = YapSemanticText.contentWords(in: query, language: "en").filter { !asking.contains($0) }
        return YapOnDeviceText.stems(words.joined(separator: " "))
    }

    /// The passages that have the words of `query`, rarer words counting for more, together with the
    /// ones that mean the same (`semantic`, from `YapSemanticSearchModel`). Best first, at most two
    /// from one document while others are waiting.
    public static func hits(
        for query: String, in documents: [YapTapeDocument], semantic: [YapSemanticHit] = [],
        during time: Range<Date>? = nil, limit: Int
    ) -> [YapTapeHit] {
        let wanted = terms(query)
        let means = Dictionary(semantic.map { ("\($0.documentID)|\($0.passageID)", $0.score) }, uniquingKeysWith: max)
        var found: [(hit: YapTapeHit, matched: Set<String>, meaning: Double)] = []
        var frequency: [String: Int] = [:]
        for document in documents {
            for passage in document.passages where time?.contains(passage.at) ?? true {
                let said = YapOnDeviceText.stems([passage.speaker, passage.text].compactMap { $0 }.joined(separator: " "))
                let matched = wanted.intersection(said)
                for term in matched { frequency[term, default: 0] += 1 }
                let meaning = means["\(document.id)|\(passage.id)"] ?? 0
                // "What happened yesterday?" has no words to look for: then the time alone finds it.
                guard !matched.isEmpty || meaning > 0 || (wanted.isEmpty && time != nil) else { continue }
                found.append((YapTapeHit(documentID: document.id, kind: document.kind, title: document.title, passage: passage), matched, meaning))
            }
        }
        func weight(_ term: String) -> Double { 1 / (1 + log(Double(max(1, frequency[term] ?? 1)))) }
        let most = max(wanted.reduce(0) { $0 + weight($1) }, 0.001)
        let ranked = found.map { item -> (hit: YapTapeHit, score: Double) in
            var score = item.matched.reduce(0) { $0 + weight($1) } / most + 0.7 * item.meaning
            // Without words to go by, a sentence that says something goes before "okay".
            if wanted.isEmpty { score += min(1, Double(YapSemanticText.wordCount(item.hit.passage.text)) / 20) }
            return (item.hit, score)
        }.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.hit.passage.at != $1.hit.passage.at { return $0.hit.passage.at > $1.hit.passage.at }
            return $0.hit.passage.id < $1.hit.passage.id
        }
        var perDocument: [String: Int] = [:]
        var first: [YapTapeHit] = []
        var rest: [YapTapeHit] = []
        for item in ranked {
            perDocument[item.hit.documentID, default: 0] += 1
            if perDocument[item.hit.documentID, default: 0] <= 2 { first.append(item.hit) } else { rest.append(item.hit) }
        }
        return Array((first + rest).prefix(max(0, limit)))
    }
}

// MARK: - Citations

/// Where a sentence of an answer comes from.
public struct YapTapeCitation: Equatable, Identifiable, Sendable, YapPrivateContent {
    /// "T3".
    public let ref: String
    public let documentID: String
    public let kind: YapTapeDocument.Kind
    public let title: String?
    /// `nil` for something written: the notes or the summary of a meeting.
    public let turnID: UUID?
    public let speaker: String?
    public let at: Date
    public let quote: String

    public var id: String { ref }
}

/// The lines the model has been shown for one question, and the names it knows them by.
///
/// It is also what keeps a question within what the model can take in: a line is cut short, a search
/// hands over a few, and after a number of them there are no more, however often it asks.
public struct YapTapeLedger: Sendable {
    public static let snippetTokens = 70
    public static let snippetsPerSearch = 6
    /// Instructions, the tool, the question and the answer have the rest of `YapModelBudget.contextSize`.
    public static let tokenLimit = 1_600
    public static let questionTokens = 120
    public static let answerTokens = 600
    /// The first is Yap's own, for the question as it was asked. A model that finds no answer goes on
    /// looking for one for as long as it is let.
    public static let searchLimit = 3
    static let nothingFound = "Nothing found."
    static let noMoreRoom = "No more lines fit. Answer from the ones you have."

    public private(set) var citations: [YapTapeCitation] = []
    public private(set) var tokensUsed = 0
    /// Every line that was handed over, in order.
    public private(set) var lines = ""
    /// How often it was asked for some.
    public private(set) var searches = 0
    private var refs: [String: String] = [:]
    private let calendar: Calendar

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    /// The hits as the model reads them, a line each. One it has seen is named and not repeated.
    public mutating func handOver(_ hits: [YapTapeHit]) -> String {
        searches += 1
        guard !hits.isEmpty else { return Self.nothingFound }
        var lines: [String] = []
        for hit in hits.prefix(Self.snippetsPerSearch) {
            // Two highlights of one meeting have the same id.
            let key = "\(hit.documentID)|\(hit.passage.id)|\(hit.passage.turnID == nil ? hit.passage.text : "")"
            if let known = refs[key] {
                guard tokensUsed + 6 <= Self.tokenLimit else { break }
                lines.append("\(known): see above")
                tokensUsed += 6
                continue
            }
            let ref = "T\(citations.count + 1)"
            let quote = YapOnDeviceText.oneLine(hit.passage.text)
            let citation = YapTapeCitation(
                ref: ref, documentID: hit.documentID, kind: hit.kind, title: hit.title, turnID: hit.passage.turnID,
                speaker: hit.passage.speaker, at: hit.passage.at, quote: quote
            )
            let line = "\(ref) | \(when(citation.at)) | \(who(citation)): \(YapModelBudget.clipped(quote, toTokens: Self.snippetTokens))"
            let cost = YapModelBudget.tokens(in: line) + 1
            guard tokensUsed + cost <= Self.tokenLimit else {
                lines.append(Self.noMoreRoom)
                break
            }
            tokensUsed += cost
            refs[key] = ref
            citations.append(citation)
            lines.append(line)
            self.lines += self.lines.isEmpty ? line : "\n" + line
        }
        return lines.isEmpty ? Self.noMoreRoom : lines.joined(separator: "\n")
    }

    /// "Tue 22 Dec 2026, 15:40", the same in every region: it is read by the model.
    private func when(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEE d MMM yyyy, HH:mm"
        return formatter.string(from: date)
    }

    private func who(_ citation: YapTapeCitation) -> String {
        let speaker = citation.speaker.map { YapModelBudget.clipped(YapOnDeviceText.oneLine($0), toTokens: 12) } ?? "Notes"
        guard let title = citation.title, !title.isEmpty else { return speaker }
        return "\(speaker) in \(YapModelBudget.clipped(YapOnDeviceText.oneLine(title), toTokens: 16))"
    }

    func citation(_ ref: String) -> YapTapeCitation? { citations.first { $0.ref == ref } }

    /// Everything a number in an answer may come from.
    fileprivate func evidence(for citation: YapTapeCitation) -> String {
        "\(when(citation.at)) \(citation.title ?? "") \(citation.speaker ?? "") \(citation.quote)"
    }
}

// MARK: - Looking for More

/// What a search of the model's own comes back with.
public enum YapTapeLookup: Equatable, Sendable {
    case lines(String)
    /// It has looked often enough. It is to answer from what it has.
    case spent
    /// Privacy Lock came on, or nobody waits for the answer any more. There is to be none.
    case stopped
}

/// Why the model's searching ended. Thrown at the model, as that is the one thing that stops it, and
/// kept here as well: what comes back out of a session is an error of the framework's own.
public final class YapTapeSearchEnd: Error, @unchecked Sendable {
    private let lock = NSLock()
    private var isSpent = false
    private var isStopped = false

    public init() {}

    /// The lines for the model. Throws once there are none to be had.
    public func lines(_ found: YapTapeLookup) throws -> String {
        switch found {
        case .lines(let lines): return lines
        case .spent: lock.withLock { isSpent = true }
        case .stopped: lock.withLock { isStopped = true }
        }
        throw self
    }

    /// It may answer once more, with nothing to look with. Never after it was stopped, whatever came
    /// first.
    public var allowsAnother: Bool { lock.withLock { isSpent && !isStopped } }
    public var wasStopped: Bool { lock.withLock { isStopped } }
}

public enum YapTapeWriting {
    /// Has the answer written: with a search to use when there is one, and without it when that was
    /// used up. `nil` when it cannot be, and as soon as `lines` has none: then the model is not asked
    /// at all, or not a second time.
    ///
    /// - Parameters:
    ///   - lines: every line there is for the question by then. `nil` under Privacy Lock and when
    ///     nobody waits any more. Asked right before each of the two.
    ///   - searching: writes it from the lines, with a search.
    ///   - plain: writes it from the lines alone.
    public static func draft(
        lines: () async -> String?, end: YapTapeSearchEnd,
        searching: ((String) async throws -> YapTapeDraft)?, plain: (String) async throws -> YapTapeDraft
    ) async -> YapTapeDraft? {
        if let searching {
            guard let some = await lines(), !Task.isCancelled else { return nil }
            do {
                let draft = try await searching(some)
                return end.wasStopped ? nil : draft
            } catch {
                guard end.allowsAnother else { return nil }
            }
        }
        guard !Task.isCancelled, let all = await lines(), !Task.isCancelled else { return nil }
        return try? await plain(all)
    }
}

// MARK: - Answers

/// What the model wrote, before any of it is believed.
public struct YapTapeDraft: Equatable, Sendable, YapPrivateContent {
    public struct Sentence: Equatable, Sendable, YapPrivateContent {
        public var text: String
        public var refs: [String]

        public init(text: String, refs: [String]) {
            self.text = text
            self.refs = refs
        }
    }

    public var sentences: [Sentence]

    public init(sentences: [Sentence]) {
        self.sentences = sentences
    }
}

public struct YapTapeAnswer: Equatable, Sendable, YapPrivateContent {
    public struct Sentence: Equatable, Identifiable, Sendable, YapPrivateContent {
        public let id: Int
        public let text: String
        /// Never empty.
        public let citations: [YapTapeCitation]
    }

    public static let sentenceLimit = 4
    static let citationsPerSentence = 3

    public let sentences: [Sentence]

    /// The sentences of `draft` that lead somewhere. One that names no line the model was shown is
    /// left out, and so is one with a number that is in none of its lines. `nil` when none is left:
    /// better no answer than one nobody can check.
    public init?(_ draft: YapTapeDraft, ledger: YapTapeLedger, question: String = "") {
        var kept: [Sentence] = []
        for sentence in draft.sentences {
            var seen = Set<String>()
            // Some it writes into the sentence, "[T3]", and not where they were asked for.
            let named = (sentence.refs + [sentence.text]).flatMap(Self.refs)
            let citations = named.filter { seen.insert($0).inserted }.compactMap(ledger.citation).prefix(Self.citationsPerSentence)
            let text = Self.withoutRefs(sentence.text)
            guard !citations.isEmpty, text.contains(where: \.isLetter), kept.count < Self.sentenceLimit else { continue }
            let evidence = citations.map(ledger.evidence).joined(separator: " ") + " " + question
            guard YapOnDeviceText.numbers(text).isSubset(of: Self.numbers(evidence)) else { continue }
            let said = Self.attributed(text, to: citations[0])
            // The line itself is under the sentence before, and need not be said again.
            if said != text, citations.allSatisfy({ line in kept.contains { $0.citations.contains(line) } }) { continue }
            kept.append(Sentence(id: kept.count, text: said, citations: Array(citations)))
        }
        guard !kept.isEmpty else { return nil }
        sentences = kept
    }

    /// A line that was only copied is a quote, and says whose. "I'll send it by Friday" would read as
    /// if Yap were going to.
    private static func attributed(_ text: String, to citation: YapTapeCitation) -> String {
        func bare(_ text: String) -> String { YapOnDeviceText.words(text).joined(separator: " ") }
        guard let speaker = citation.speaker, !speaker.isEmpty, bare(citation.quote).contains(bare(text)) else { return text }
        return "\(speaker): “\(text)”"
    }

    /// The numbers in `text`, and the parts of a time: 15:40 is 15, 3 and 40 as well.
    private static func numbers(_ text: String) -> Set<String> {
        var all = YapOnDeviceText.numbers(text)
        for time in all where time.contains(":") {
            let parts = time.split(separator: ":").compactMap { Int($0) }
            all.formUnion(parts.map(String.init))
            guard parts.count == 2 else { continue }
            let hour = parts[0] % 12 == 0 ? 12 : parts[0] % 12
            all.formUnion(["\(hour)", "\(hour):\(String(format: "%02d", parts[1]))"])
        }
        return all
    }

    /// The names in `text`: "T3", "[T3, T4]", "t3".
    static func refs(in text: String) -> [String] {
        YapOnDeviceText.matches(#"\bT\d{1,3}\b"#, in: text).map { $0.uppercased() }
    }

    private static func withoutRefs(_ text: String) -> String {
        var clean = text
        for pattern in [#"\s*[\[(]\s*(?:T\d{1,3}[\s,;&]*(?:and\s+)?)+[\])]"#, #"\s*\bT\d{1,3}\b"#] {
            clean = clean.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return YapOnDeviceText.oneLine(clean)
    }
}

// MARK: - One Question at a Time

/// What the sheet shows. Privacy Lock empties it, and nothing that was on its way gets back in.
public struct YapTapeConversation: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case asking
        case answered(YapTapeAnswer)
        /// Nothing was found, or nothing the model said could be traced back.
        case notFound
        case failed
    }

    public struct Ticket: Equatable, Sendable {
        fileprivate let number: Int
    }

    public private(set) var question = ""
    public private(set) var phase: Phase = .idle
    public private(set) var isLocked: Bool
    private var number = 0

    /// Locked until somebody says otherwise.
    public init(isLocked: Bool = true) {
        self.isLocked = isLocked
    }

    public mutating func setLocked(_ locked: Bool) {
        if locked { clear() }
        isLocked = locked
    }

    /// `nil` under Privacy Lock, and for a question with nothing in it.
    public mutating func ask(_ text: String) -> Ticket? {
        let line = YapOnDeviceText.oneLine(text)
        guard !isLocked, line.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        number += 1
        question = YapModelBudget.clipped(line, toTokens: YapTapeLedger.questionTokens)
        phase = .asking
        return Ticket(number: number)
    }

    /// Whether the answer to `ticket` is still wanted.
    public func isCurrent(_ ticket: Ticket) -> Bool {
        !isLocked && ticket.number == number && phase == .asking
    }

    @discardableResult
    public mutating func settle(_ ticket: Ticket, _ result: Phase) -> Bool {
        guard isCurrent(ticket) else { return false }
        phase = result
        return true
    }

    public mutating func clear() {
        number += 1
        question = ""
        phase = .idle
    }
}
