import Foundation

// A paired Mac's language model, for what this iPhone has saved.
//
//   POST /v1/compute/enrich    YapEnrichRequest → YapEnrichResponse
//   POST /v1/compute/ask       YapMemoryAskRequest → YapMemoryAskResponse
//
// Saving never waits for a Mac. What is shared to Yap is written to a queue on this iPhone,
// and the queue is worked through whenever a Mac is there: a saved Reel gets its takeaway
// that evening if that is when the Mac is next in reach.

// MARK: - The Queue

public enum YapEnrichmentKind: String, Codable, CaseIterable, Sendable {
    case reel, short, link, pdf, meeting
}

/// Something saved here that a Mac has still to read.
public struct YapPendingEnrichment: Codable, Equatable, Identifiable, Sendable {
    /// The saved item's own id: the same one the item has in Yap.
    public var id: String
    public var kind: YapEnrichmentKind
    public var title: String
    public var text: String
    public var enqueuedAt: Date
    /// Times a Mac took it and nothing usable came back.
    public internal(set) var attempts: Int
    public internal(set) var notBefore: Date
    /// New each time the item is put in the queue, so an answer about an older text of it is
    /// recognized and dropped.
    var revision: UUID

    public init(
        id: String, kind: YapEnrichmentKind, title: String, text: String, enqueuedAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.title = YapMacParityText.line(title, limit: 200)
        self.text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(YapRemoteEnrichmentClient.maxTextCharacters))
        self.enqueuedAt = enqueuedAt
        attempts = 0
        notBefore = enqueuedAt
        revision = UUID()
    }

    public func shownTitle(_ privacy: YapMacParityPrivacy) -> String {
        privacy.shown(title)
    }

    var bytes: Int { text.utf8.count + title.utf8.count }
}

/// The queue, on disk. The share extension adds to it while Yap works through it.
public struct YapEnrichmentQueueStore: Sendable {
    public static let fileName = "mac-enrichment-queue.json"
    public static let maxItems = 200
    public static let maxBytes = 4 * 1024 * 1024
    public static let maxAttempts = 6

    private let file: YapLockedJSONFile<[YapLossyCodable<YapPendingEnrichment>]>
    private let maxItems: Int
    private let maxBytes: Int

    /// - Parameter containerURL: `YapSharedStore.containerURL`.
    public init(containerURL: URL, maxItems: Int = maxItems, maxBytes: Int = maxBytes) {
        file = YapLockedJSONFile(url: containerURL.appendingPathComponent("mac-parity/\(Self.fileName)", isDirectory: false))
        self.maxItems = max(1, maxItems)
        self.maxBytes = maxBytes
    }

    public func items() -> [YapPendingEnrichment] {
        (file.read() ?? []).compactMap(\.value)
    }

    /// Puts `item` in the queue, in place of an earlier one with its id. When the queue is
    /// full the ones waiting longest leave it, and their ids are returned: they stay saved in
    /// Yap, without a takeaway. An item with no text has nothing to read and is not added.
    @discardableResult
    public func enqueue(_ item: YapPendingEnrichment) throws -> [String] {
        guard !item.text.isEmpty else { return [] }
        return try change { items in
            items.removeAll { $0.id == item.id }
            items.append(item)
            var dropped: [String] = []
            while items.count > maxItems || (items.count > 1 && items.reduce(0, { $0 + $1.bytes }) > maxBytes) {
                dropped.append(items.removeFirst().id)
            }
            return dropped
        }
    }

    /// The item was deleted from Yap: what is known about it goes, and an answer that is on
    /// its way is dropped when it comes.
    public func remove(id: String) throws {
        try change { $0.removeAll { $0.id == id } }
    }

    public func removeAll() throws {
        try change { $0 = [] }
    }

    func next(now: Date, excluding tried: Set<UUID>) -> YapPendingEnrichment? {
        items().first { $0.notBefore <= now && !tried.contains($0.revision) }
    }

    func contains(_ item: YapPendingEnrichment) -> Bool {
        items().contains { $0.revision == item.revision }
    }

    func settle(_ item: YapPendingEnrichment) throws {
        try change { $0.removeAll { $0.revision == item.revision } }
    }

    /// Counts a try that came to nothing. Returns `true` when that was the last one.
    func noteFailure(of item: YapPendingEnrichment, now: Date) throws -> Bool {
        try change { items in
            guard let index = items.firstIndex(where: { $0.revision == item.revision }) else { return false }
            items[index].attempts += 1
            items[index].notBefore = now.addingTimeInterval(Self.retryDelay(after: items[index].attempts))
            guard items[index].attempts >= Self.maxAttempts else { return false }
            items.remove(at: index)
            return true
        }
    }

    /// One minute, five, thirty, two hours, then six.
    public static func retryDelay(after attempts: Int) -> TimeInterval {
        let delays: [TimeInterval] = [60, 300, 1_800, 7_200, 21_600]
        return delays[min(max(attempts, 1), delays.count) - 1]
    }

    private func change<Answer>(_ body: (inout [YapPendingEnrichment]) -> Answer) throws -> Answer {
        try file.update(orElse: []) { stored in
            var items = stored.compactMap(\.value)
            let answer = body(&items)
            stored = items.map(YapLossyCodable.init)
            return answer
        }
    }
}

/// `YapLossy`, for a file that is also written.
struct YapLossyCodable<Value: Codable & Sendable>: Codable, Sendable {
    let value: Value?
    init(_ value: Value) { self.value = value }
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    func encode(to encoder: Encoder) throws { try value?.encode(to: encoder) }
}

// MARK: - What Comes Back

public enum YapShelf: String, Codable, CaseIterable, Sendable {
    case places, watch, read, recipes, ideas, receipts, reference
}

/// What a Mac made of something saved.
public struct YapEnrichment: Codable, Equatable, Sendable {
    public var takeaway: String?
    public var quotes: [String]
    /// The names in it, for Heard.
    public var entities: [String]
    public var suggestedShelf: YapShelf?
    public var actionItems: [String]
    public var macName: String?
    public var enrichedAt: Date

    public init(
        takeaway: String? = nil,
        quotes: [String] = [],
        entities: [String] = [],
        suggestedShelf: YapShelf? = nil,
        actionItems: [String] = [],
        macName: String? = nil,
        enrichedAt: Date = Date()
    ) {
        self.takeaway = takeaway
        self.quotes = quotes
        self.entities = entities
        self.suggestedShelf = suggestedShelf
        self.actionItems = actionItems
        self.macName = macName
        self.enrichedAt = enrichedAt
    }

    /// What of an answer about `text` can be used. `nil` when none of it can. A quote has to
    /// be in the text: a model that makes one up is putting words in someone's mouth.
    static func validated(_ answer: YapEnrichResponse, of text: String, macName: String, now: Date) -> YapEnrichment? {
        let spoken = " " + YapMacParityText.words(text).joined(separator: " ") + " "
        let quotes = (answer.quotes ?? []).filter {
            let words = YapMacParityText.words($0)
            return !words.isEmpty && spoken.contains(" " + words.joined(separator: " ") + " ")
        }
        let takeaway = YapMacParityText.line(answer.takeaway ?? "", limit: 280)
        let enrichment = YapEnrichment(
            takeaway: takeaway.isEmpty ? nil : takeaway,
            quotes: YapMacParityText.lines(quotes, limit: 5, length: 400),
            entities: YapMacParityText.lines(answer.entities ?? [], limit: 20, length: 80),
            suggestedShelf: answer.suggestedShelf.flatMap { YapShelf(rawValue: YapMacParityText.code($0)) },
            actionItems: YapMacParityText.lines(answer.actionItems ?? [], limit: 10, length: 200),
            macName: macName,
            enrichedAt: now
        )
        let isEmpty = enrichment.takeaway == nil && enrichment.quotes.isEmpty && enrichment.entities.isEmpty
            && enrichment.suggestedShelf == nil && enrichment.actionItems.isEmpty
        return isEmpty ? nil : enrichment
    }

    /// This one on top of `earlier`: what it does not say is kept from before. Merging the
    /// same answer twice changes nothing.
    public func merged(over earlier: YapEnrichment?) -> YapEnrichment {
        guard let earlier else { return self }
        var merged = self
        merged.takeaway = takeaway ?? earlier.takeaway
        merged.quotes = quotes.isEmpty ? earlier.quotes : quotes
        merged.entities = entities.isEmpty ? earlier.entities : entities
        merged.suggestedShelf = suggestedShelf ?? earlier.suggestedShelf
        merged.actionItems = actionItems.isEmpty ? earlier.actionItems : actionItems
        return merged
    }

    /// What may be on screen.
    public func shown(_ privacy: YapMacParityPrivacy) -> YapEnrichment {
        guard privacy.isLocked else { return self }
        return YapEnrichment(takeaway: YapMacParityPrivacy.redactedText, macName: macName, enrichedAt: enrichedAt)
    }
}

struct YapEnrichRequest: Codable, Equatable, Sendable {
    var requestId: UUID
    var kind: YapEnrichmentKind
    var title: String
    var text: String
}

struct YapEnrichResponse: Codable, Equatable, Sendable {
    var takeaway: String?
    var quotes: [String]?
    var entities: [String]?
    var suggestedShelf: String?
    var actionItems: [String]?

    init(
        takeaway: String? = nil, quotes: [String]? = nil, entities: [String]? = nil,
        suggestedShelf: String? = nil, actionItems: [String]? = nil
    ) {
        self.takeaway = takeaway
        self.quotes = quotes
        self.entities = entities
        self.suggestedShelf = suggestedShelf
        self.actionItems = actionItems
    }

    /// It is written by a language model: a field of the wrong kind costs that field.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func list(_ key: CodingKeys) -> [String]? {
            (try? c.decodeIfPresent([YapLossy<String>].self, forKey: key))?.compactMap(\.value)
        }
        takeaway = try? c.decodeIfPresent(String.self, forKey: .takeaway)
        quotes = list(.quotes)
        entities = list(.entities)
        suggestedShelf = try? c.decodeIfPresent(String.self, forKey: .suggestedShelf)
        actionItems = list(.actionItems)
    }
}

/// What working through the queue came to. Ids and counts only.
public struct YapEnrichmentDrainReport: Equatable, Sendable {
    public var enriched: [String] = []
    /// Tried as often as they will be, and taken out of the queue.
    public var gaveUp: [String] = []
    /// Why it stopped with items still waiting. `nil` when it got through all that were due.
    public var stoppedBy: YapMacParityFailure?
}

// MARK: - Asking

public actor YapRemoteEnrichmentClient {
    public static let enrichPath = "/v1/compute/enrich"
    public static let askPath = "/v1/compute/ask"
    public static let maxTextCharacters = 32_000
    public static let maxQuestionCharacters = 500
    static let maxSavedItems = 8
    static let maxSavedItemCharacters = 2_000
    public static let enrichTimeout: TimeInterval = 65
    public static let askTimeout: TimeInterval = 65
    static let maxResponseBytes = 512 * 1024

    public nonisolated let queue: YapEnrichmentQueueStore
    private let api: YapMacParityAPI
    private let privacy: YapMacParityPrivacyCheck
    private let now: @Sendable () -> Date
    private var isDraining = false

    public init(
        api: YapMacParityAPI,
        queue: YapEnrichmentQueueStore,
        privacy: @escaping YapMacParityPrivacyCheck,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.api = api
        self.queue = queue
        self.privacy = privacy
        self.now = now
    }

    /// Works through what is due, oldest first. Called whenever a Mac may have come into
    /// reach; when one is not there it returns at once and nothing is counted against the
    /// items. A call while another is running does nothing.
    ///
    /// - Parameters:
    ///   - fleet: asked for before every item, so that a check that has gone stale during a
    ///     long queue can be made again.
    ///   - save: merges the answer into the saved item (`YapEnrichment.merged(over:)`) and
    ///     says whether it is on disk. Only then does the item leave the queue: a run that
    ///     ends in between asks again rather than losing it.
    public func drain(
        fleet: @Sendable () async -> YapMacParityFleet,
        save: @Sendable (String, YapEnrichment) async -> Bool
    ) async -> YapEnrichmentDrainReport {
        var report = YapEnrichmentDrainReport()
        guard !isDraining else {
            report.stoppedBy = .busy
            return report
        }
        isDraining = true
        defer { isDraining = false }

        var tried = Set<UUID>()
        while let item = queue.next(now: now(), excluding: tried) {
            tried.insert(item.revision)
            if privacy().blocksOffload {
                report.stoppedBy = .privacyLocked
                return report
            }
            let answer = await enrich(item, fleet: await fleet())
            var failure: YapMacParityFailure?
            switch answer {
            case .success(let enrichment):
                // Deleted, or saved again with another text, while the Mac was reading.
                guard queue.contains(item) else { continue }
                if await save(item.id, enrichment) {
                    try? queue.settle(item)
                    report.enriched.append(item.id)
                    continue
                }
            case .failure(let reason):
                failure = reason
            }
            switch failure {
            case nil, .badResponse?, .server?:
                // This item's trouble. The others may still go through.
                if (try? queue.noteFailure(of: item, now: now())) == true { report.gaveUp.append(item.id) }
            case .invalidRequest?:
                try? queue.settle(item)
                report.gaveUp.append(item.id)
            case .timeout?:
                // It may be this item or the Mac: it waits, and so does the rest.
                if (try? queue.noteFailure(of: item, now: now())) == true { report.gaveUp.append(item.id) }
                report.stoppedBy = .timeout
                return report
            case let reason?:
                // The Mac cannot do any of them now.
                report.stoppedBy = reason
                return report
            }
        }
        return report
    }

    private func enrich(
        _ item: YapPendingEnrichment, fleet: YapMacParityFleet
    ) async -> Result<YapEnrichment, YapMacParityFailure> {
        let now = now()
        let request = YapEnrichRequest(
            requestId: item.revision, kind: item.kind, title: item.title, text: item.text
        )
        return await api.firstAnswer(
            Self.enrichPath,
            feature: .mlxEnrich,
            fleet: fleet,
            privacy: privacy,
            timeout: Self.enrichTimeout,
            maxResponseBytes: Self.maxResponseBytes,
            now: now,
            as: YapEnrichResponse.self,
            body: { _ in request },
            accept: { YapEnrichment.validated($0, of: item.title + "\n" + item.text, macName: $1.macName, now: now) }
        )
    }

    /// Asks a Mac about what was said and saved, on any day.
    ///
    /// - Parameter saved: what this iPhone's own search found among the saved items, best
    ///   first. The Mac has no copy of those and is sent the first few.
    public func ask(
        _ question: String, saved: [YapSavedExcerpt] = [], fleet: YapMacParityFleet
    ) async -> Result<YapMemoryAnswer, YapMacParityFailure> {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, question.count <= Self.maxQuestionCharacters else { return .failure(.invalidRequest) }
        let now = now()
        // They go under names of their own: a saved item's id can be anything, a link included.
        let sent = Array(saved.filter { $0.text.contains { $0.isLetter || $0.isNumber } }.prefix(Self.maxSavedItems))
        let request = YapMemoryAskRequest(requestId: UUID(), question: question, savedItems: sent.enumerated().map {
            YapMemoryAskRequest.SavedItem(
                id: "saved-\($0)",
                title: YapMacParityText.line($1.title, limit: 200),
                text: String($1.text.prefix(Self.maxSavedItemCharacters)),
                savedAt: $1.savedAt.timeIntervalSince1970
            )
        })
        let names = Dictionary(uniqueKeysWithValues: sent.enumerated().map { ("saved-\($0)", $1.id) })
        return await api.firstAnswer(
            Self.askPath,
            feature: .memoryAsk,
            fleet: fleet,
            privacy: privacy,
            timeout: Self.askTimeout,
            maxResponseBytes: Self.maxResponseBytes,
            now: now,
            as: YapMemoryAskResponse.self,
            body: { _ in request },
            accept: { response, mac in
                var response = response
                for index in response.citations.indices {
                    if let id = names[response.citations[index].id] { response.citations[index].id = id }
                }
                return YapMemoryAnswer(question: question, response: response, macName: mac.macName, answeredAt: now)
            }
        )
    }
}

// MARK: - Memory

struct YapMemoryAskRequest: Codable, Equatable, Sendable {
    struct SavedItem: Codable, Equatable, Sendable {
        var id: String
        var title: String
        var text: String
        /// Seconds since 1970.
        var savedAt: Double
    }

    var requestId: UUID
    var question: String
    var savedItems: [SavedItem]
}

/// Something saved here that may hold the answer to a question.
public struct YapSavedExcerpt: Equatable, Sendable {
    public var id: String
    public var title: String
    public var text: String
    public var savedAt: Date

    public init(id: String, title: String, text: String, savedAt: Date) {
        self.id = id
        self.title = title
        self.text = text
        self.savedAt = savedAt
    }
}

/// Where a Mac found something. It may be known here under the same id, or only on the Mac.
public struct YapMemoryCitation: Codable, Equatable, Identifiable, Sendable {
    /// The moment: `<session>#<turn>` of a recording, or a saved item's id.
    public var id: String
    /// The meeting or Ambient session the moment is in.
    public var sessionId: String?
    /// What the Mac calls it, when it says.
    public var title: String?
    /// Where in the recording.
    public var offsetSeconds: Double?

    public init(id: String, sessionId: String? = nil, title: String? = nil, offsetSeconds: Double? = nil) {
        self.id = id
        self.sessionId = sessionId
        self.title = title
        self.offsetSeconds = offsetSeconds
    }
}

struct YapMemoryAskResponse: Decodable, Sendable {
    /// `nil` when the Mac found nothing that answers the question.
    var answer: String?
    var citations: [YapMemoryCitation]

    private enum CodingKeys: String, CodingKey {
        case answered, answer, citations
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard c.contains(.answered) || c.contains(.answer) else {
            throw DecodingError.valueNotFound(Bool.self, .init(codingPath: [], debugDescription: "no answer"))
        }
        answer = try c.decodeIfPresent(String.self, forKey: .answer)
        citations = ((try? c.decodeIfPresent([YapLossy<YapMemoryCitation>].self, forKey: .citations)) ?? []).compactMap(\.value)
    }
}

public struct YapMemoryAnswer: Codable, Equatable, Sendable {
    public static let maxCharacters = 4_000
    public static let maxCitations = 12

    public var question: String
    /// `nil` when nothing that was said or saved answers it. Also for an answer that does not
    /// say where it is from: it would be the model's own.
    public var answer: String?
    public var citations: [YapMemoryCitation]
    public var macName: String
    public var answeredAt: Date

    init(question: String, response: YapMemoryAskResponse, macName: String, answeredAt: Date) {
        let answer = (response.answer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        self.question = question
        citations = Array(response.citations.filter {
            let key = YapMemoryCitationResolver.key($0.id)
            return !key.isEmpty && seen.insert(key).inserted
        }.prefix(Self.maxCitations))
        self.answer = answer.isEmpty || citations.isEmpty ? nil : String(answer.prefix(Self.maxCharacters))
        if self.answer == nil { citations = [] }
        self.macName = macName
        self.answeredAt = answeredAt
    }

    /// What may be on screen, also for an answer that was kept from before the lock.
    public func shown(_ privacy: YapMacParityPrivacy) -> YapMemoryAnswer {
        guard privacy.isLocked else { return self }
        var hidden = self
        hidden.question = YapMacParityPrivacy.redactedText
        hidden.answer = YapMacParityPrivacy.redactedText
        hidden.citations = []
        return hidden
    }
}

/// Something on this iPhone an answer can point to.
public struct YapMemorySource: Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case ambient, meeting, saved
    }

    public var id: String
    public var kind: Kind
    public var title: String
    public var date: Date

    public init(id: String, kind: Kind, title: String, date: Date) {
        self.id = id
        self.kind = kind
        self.title = title
        self.date = date
    }
}

public enum YapResolvedCitation: Equatable, Sendable {
    /// It can be opened here.
    case here(YapMemorySource)
    /// It is only on the Mac.
    case onMac(YapMemoryCitation)
}

public enum YapMemoryCitationResolver {
    /// The Mac and this iPhone can write one id differently: in capitals, or with the
    /// `iphone-` a meeting recorded here goes by.
    static func key(_ id: String) -> String {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return id.hasPrefix("iphone-") ? String(id.dropFirst(7)) : id
    }

    /// In the order the answer cites them. None under Privacy Lock.
    public static func resolve(
        _ citations: [YapMemoryCitation], among sources: [YapMemorySource], privacy: YapMacParityPrivacy
    ) -> [YapResolvedCitation] {
        guard !privacy.isLocked else { return [] }
        let known = Dictionary(sources.map { (key($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        return citations.map { citation in
            (known[key(citation.id)] ?? citation.sessionId.flatMap { known[key($0)] })
                .map(YapResolvedCitation.here) ?? .onMac(citation)
        }
    }
}
