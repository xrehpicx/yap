import Foundation

// Promises, closed when they are kept: "I'll send Sarah the Q4 benchmark deck" is done once
// "Here's the Q4 benchmark deck" goes to Sarah, on whichever device either was said.
//
//   POST /v1/compute/open-loops/resolve    YapOpenLoopResolveRequest → YapOpenLoopResolveResponse
//
// Closing one that is still open is the worse mistake: the promise is then forgotten. So a
// message closes a promise only when it is to the person it was made to, is about the same
// thing, and says that it has been done. Anything less leaves it open.

public struct YapOpenLoop: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable {
        case open, done, dismissed
    }

    public var id: String
    public var summary: String
    public var recipientHint: String?
    public var topicKeywords: [String]
    public var createdAt: Date
    public var status: Status
    /// When `status` last changed. Between two devices the later change stands.
    public var statusChangedAt: Date

    public init(
        id: String,
        summary: String,
        recipientHint: String? = nil,
        topicKeywords: [String] = [],
        createdAt: Date,
        status: Status = .open,
        statusChangedAt: Date? = nil
    ) {
        self.id = id
        self.summary = summary
        self.recipientHint = recipientHint
        self.topicKeywords = topicKeywords
        self.createdAt = createdAt
        self.status = status
        self.statusChangedAt = statusChangedAt ?? createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, summary, recipientHint, topicKeywords, createdAt, status, statusChangedAt
    }

    // Times are seconds since 1970, like every other time Yap Sync carries.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let createdAt = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .createdAt))
        self.init(
            id: try c.decode(String.self, forKey: .id),
            summary: try c.decode(String.self, forKey: .summary),
            recipientHint: try? c.decodeIfPresent(String.self, forKey: .recipientHint),
            topicKeywords: (try? c.decodeIfPresent([String].self, forKey: .topicKeywords)) ?? [],
            createdAt: createdAt,
            status: try c.decodeIfPresent(Status.self, forKey: .status) ?? .open,
            statusChangedAt: (try? c.decodeIfPresent(Double.self, forKey: .statusChangedAt)).map(Date.init(timeIntervalSince1970:))
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(summary, forKey: .summary)
        try c.encodeIfPresent(recipientHint, forKey: .recipientHint)
        try c.encode(topicKeywords, forKey: .topicKeywords)
        try c.encode(createdAt.timeIntervalSince1970, forKey: .createdAt)
        try c.encode(status, forKey: .status)
        try c.encode(statusChangedAt.timeIntervalSince1970, forKey: .statusChangedAt)
    }

    public func shownSummary(_ privacy: YapMacParityPrivacy) -> String {
        privacy.shown(summary)
    }
}

/// Something that went out from this iPhone: a dictation, or a message from the keyboard.
/// Nothing of it is kept.
public struct YapOutgoingMessage: Equatable, Sendable {
    public var text: String
    /// Who it is to, when that is known. `nil` when only the text can say.
    public var recipient: String?
    public var sentAt: Date
    public var source: Source

    public enum Source: String, Codable, Sendable {
        case dictation, keyboard
    }

    public init(text: String, recipient: String? = nil, sentAt: Date = Date(), source: Source = .dictation) {
        self.text = text
        self.recipient = recipient
        self.source = source
        self.sentAt = sentAt
    }
}

// MARK: - Matching

public enum YapOpenLoopMatcher {
    /// Long texts are documents, not messages.
    static let maxCharacters = 4_000

    /// The promises `message` keeps. When it could be about either of two different ones,
    /// neither.
    public static func fulfilled(by message: YapOutgoingMessage, among loops: [YapOpenLoop]) -> [YapOpenLoop] {
        let read = Message(message)
        let matches = loops.compactMap { loop -> (loop: YapOpenLoop, topic: Set<String>, matched: Set<String>)? in
            guard isOpen(loop, at: message.sentAt) else { return nil }
            let topic = topic(of: loop)
            return matched(topic, of: loop, in: read).map { (loop, topic, $0) }
        }
        return matches.filter { match in
            !matches.contains { $0.matched == match.matched && $0.topic != match.topic }
        }.map(\.loop)
    }

    /// A message from before the promise, or before it was opened again, does not keep it.
    static func isOpen(_ loop: YapOpenLoop, at date: Date) -> Bool {
        loop.status == .open && date > loop.createdAt && date >= loop.statusChangedAt
    }

    /// Whether a Mac may say that `message` keeps `loop`. It can settle what is not certain
    /// here: who the message is to, and whether one shared word is enough. It cannot overrule
    /// what the message says: a sentence about the promise has to say that it was done, and
    /// none about it may have a "not" anywhere in it.
    static func mayBeKept(_ loop: YapOpenLoop, by message: YapOutgoingMessage) -> Bool {
        guard isOpen(loop, at: message.sentAt), !isToSomeoneElse(message, loop) else { return false }
        let topic = topic(of: loop)
        let about = Message(message).sentences.filter { !topic.isDisjoint(with: $0.words.map(stem)) }
        return !about.contains(where: \.isDenial)
            && about.contains { saysDone($0, topic, of: loop, sharing: 1) != nil }
    }

    static func isToSomeoneElse(_ message: YapOutgoingMessage, _ loop: YapOpenLoop) -> Bool {
        let (to, hint) = (name(message.recipient), name(loop.recipientHint))
        return !to.isEmpty && !hint.isEmpty && !isSame(to, hint)
    }

    // MARK: What It Is About

    private static let fillers: Set<String> = [
        "a", "about", "an", "and", "at", "back", "by", "for", "from", "her", "him", "i", "ill", "in", "it", "its", "me",
        "my", "of", "on", "or", "our", "over", "some", "that", "the", "their", "them", "these", "thing", "this", "those",
        "to", "today", "tomorrow", "tonight", "up", "we", "will", "with", "you", "your", "monday", "tuesday", "wednesday",
        "thursday", "friday", "saturday", "sunday", "week", "stuff", "something", "new", "latest"
    ]
    /// A promise to hand something over is kept by handing it over.
    private static let deliveries: Set<String> = [
        "send", "share", "forward", "email", "mail", "give", "get", "bring", "pass", "text", "message", "dm",
        "prepare", "write", "draft", "make", "create"
    ]
    /// One to do something is kept only by having done that: handing over the contract is not
    /// having reviewed it.
    private static let deeds: [String: Set<String>] = [
        "review": ["reviewed"], "book": ["booked"], "pay": ["paid"], "sign": ["signed"], "fix": ["fixed"],
        "update": ["updated"], "submit": ["submitted"], "schedule": ["scheduled"], "call": ["called"],
        "order": ["ordered"], "check": ["checked"], "cancel": ["cancelled", "canceled"], "finish": ["finished"],
        "complete": ["completed"], "read": ["read"], "test": ["tested"], "merge": ["merged"], "upload": ["uploaded"],
        "print": ["printed"], "confirm": ["confirmed"], "return": ["returned"], "buy": ["bought"]
    ]
    private static let handedOver: Set<String> = ["sent", "shared", "forwarded", "emailed", "mailed", "delivered"]

    static func topic(of loop: YapOpenLoop) -> Set<String> {
        let source = loop.topicKeywords.isEmpty ? [loop.summary] : loop.topicKeywords
        let verbs = deliveries.union(deeds.keys)
        let recipient = Set(name(loop.recipientHint))
        return Set(source.prefix(20).flatMap(YapMacParityText.words)
            .filter { !fillers.contains($0) && !verbs.contains($0) && !recipient.contains($0) }
            .map(stem))
    }

    /// `decks` and `deck` are one word.
    private static func stem(_ word: String) -> String {
        word.count > 3 && word.hasSuffix("s") && !word.hasSuffix("ss") ? String(word.dropLast()) : word
    }

    /// The words of `topic` in a sentence that says the promise was kept, to the person it
    /// was made to. `nil` when there is no such sentence.
    private static func matched(_ topic: Set<String>, of loop: YapOpenLoop, in message: Message) -> Set<String>? {
        let hint = name(loop.recipientHint)
        guard !topic.isEmpty, !hint.isEmpty else { return nil }
        let needed = min(topic.count, max(2, min(3, (topic.count + 1) / 2)))
        let addressed = message.isAddressed(to: hint)
        for sentence in message.sentences where addressed || sentence.reportsGiving(to: hint) {
            if let common = saysDone(sentence, topic, of: loop, sharing: needed) { return common }
        }
        return nil
    }

    /// The words of `topic` in `sentence`, when there are `needed` of them and it says that
    /// what was promised has been done. `nil` for a question, a "not yet" and a "not".
    private static func saysDone(
        _ sentence: Sentence, _ topic: Set<String>, of loop: YapOpenLoop, sharing needed: Int
    ) -> Set<String>? {
        guard !sentence.isQuestion else { return nil }
        let stems = sentence.words.map(stem)
        let common = topic.intersection(stems)
        guard !common.isEmpty, common.count >= needed else { return nil }
        // The Q3 deck is not the Q4 deck, whatever else they share.
        let numbers = topic.filter { $0.contains(where: \.isNumber) }
        let said = stems.filter { $0.contains(where: \.isNumber) }
        guard numbers.isEmpty || said.isEmpty || !numbers.isDisjoint(with: said) else { return nil }
        guard let cue = sentence.cue(for: cues(of: loop), topic: common) else { return nil }
        let last = common.compactMap { stems.firstIndex(of: $0) }.max() ?? 0
        return sentence.isHeldBack(before: max(cue, last)) ? nil : common
    }

    private static func cues(of loop: YapOpenLoop) -> (words: Set<String>, handsOver: Bool) {
        let words = YapMacParityText.words(loop.summary)
        // The first thing promised is the promise: "send the update" is a delivery.
        for word in words {
            if let done = deeds[word] { return (done, false) }
            if deliveries.contains(word) { return (handedOver, true) }
        }
        return (handedOver, true)
    }

    // MARK: Who It Is To

    /// The words of a name: "my manager" is `manager`, "Sarah Chen" is `sarah`, `chen`.
    private static func name(_ value: String?) -> [String] {
        YapMacParityText.words(value ?? "").filter { !["my", "the", "our", "a", "to"].contains($0) }
    }

    /// "Sarah" may be Sarah Chen. Sarah Miller is not.
    private static func isSame(_ a: [String], _ b: [String]) -> Bool {
        !a.isEmpty && !b.isEmpty && (Set(a).isSubset(of: b) || Set(b).isSubset(of: a))
    }

    // MARK: Reading a Message

    private struct Message {
        let recipient: [String]
        let sentences: [Sentence]

        init(_ message: YapOutgoingMessage) {
            recipient = YapOpenLoopMatcher.name(message.recipient)
            var sentences: [Sentence] = []
            var text = ""
            let characters = Array(message.text.prefix(YapOpenLoopMatcher.maxCharacters))
            for (index, character) in characters.enumerated() {
                text.append(character)
                // A full stop inside an address or a number does not end a sentence.
                let endsHere = index + 1 == characters.count || characters[index + 1].isWhitespace
                if character.isNewline || (endsHere && ".!?;".contains(character)) {
                    sentences.append(Sentence(text))
                    text = ""
                }
            }
            sentences.append(Sentence(text))
            self.sentences = sentences.filter { !$0.words.isEmpty }
        }

        /// To `hint`: because that is who it goes to, or, when that is not known, because it
        /// opens or closes with the name.
        func isAddressed(to hint: [String]) -> Bool {
            guard recipient.isEmpty else { return YapOpenLoopMatcher.isSame(recipient, hint) }
            guard let first = hint.first else { return false }
            let opening = (sentences.first?.words ?? []).drop { ["hi", "hey", "hello", "dear", "ok", "okay", "so"].contains($0) }
            if opening.first == first { return true }
            let closing = sentences.last?.words ?? []
            return closing.last == first
                && !["from", "by", "with", "about", "for", "of", "and", "to"].contains(closing.dropLast().last ?? "")
        }
    }

    private struct Sentence {
        let words: [String]
        let isQuestion: Bool
        /// How many words greet somebody: two in "Hey Sarah, just sent it". Without the comma
        /// it may be Sarah who sent it.
        let greeting: Int

        private static let mine: Set<String> = ["i", "ive", "we", "weve"]
        /// Notes on the deck are not the deck.
        private static let asides: Set<String> = ["on", "about", "regarding", "why", "how", "what", "when", "where", "from", "who"]
        private static let denials: Set<String> = [
            "not", "havent", "hasnt", "hadnt", "didnt", "dont", "doesnt", "cant", "cannot", "couldnt", "wont", "wouldnt",
            "shouldnt", "isnt", "arent", "wasnt", "werent", "aint", "never", "nothing", "neither", "without", "unable"
        ]
        private static let notYet: Set<String> = denials.union([
            "will", "ill", "well", "shall", "should", "would", "id", "could", "can", "might", "may", "must", "need", "want",
            "going", "gonna", "plan", "planning", "trying", "almost", "nearly", "forgot", "if", "once", "when", "until",
            "before", "still", "let"
        ])
        private static let laterOn: Set<String> = ["tomorrow", "later", "soon", "tonight"]

        init(_ text: String) {
            words = YapMacParityText.words(text)
            isQuestion = text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
            let opening = text.firstIndex(of: ",").map { YapMacParityText.words(String(text[..<$0])).count } ?? 0
            greeting = opening <= 3 ? opening : 0
        }

        /// Where it says it is done, by whoever is writing: "sent", "here's", "attached", a
        /// link. "Tom sent" and "you sent" are someone else's doing.
        func cue(for cues: (words: Set<String>, handsOver: Bool), topic: Set<String>) -> Int? {
            words.indices.first { index in
                let word = words[index]
                if cues.handsOver, word == "http" || word == "https" { return true }
                let subject = words[min(greeting, index)..<index].last { !["just", "already", "finally", "now", "have"].contains($0) }
                let isMine = subject.map(Self.mine.contains) ?? true
                let says: Bool
                if cues.handsOver, word == "heres"
                    || (word == "here" && ["is", "are"].contains(words.dropFirst(index + 1).first ?? "")) {
                    says = true
                } else if cues.handsOver, word == "attached" {
                    says = isMine || subject.map {
                        ["is", "are", "its", "find"].contains($0) || topic.contains(YapOpenLoopMatcher.stem($0))
                    } ?? true
                } else {
                    says = isMine && cues.words.contains(word)
                }
                guard says else { return false }
                let between = words[(index + 1)...].prefix { !topic.contains(YapOpenLoopMatcher.stem($0)) }
                let namesItAfter = index + 1 + between.count < words.count
                return !namesItAfter || Self.asides.isDisjoint(with: between)
            }
        }

        /// "I sent it to Sarah", "I sent Sarah the deck".
        func reportsGiving(to hint: [String]) -> Bool {
            guard let first = hint.first else { return false }
            return words.indices.dropFirst().contains { index in
                words[index] == first
                    && (YapOpenLoopMatcher.handedOver.contains(words[index - 1])
                        || (words[index - 1] == "to" && !YapOpenLoopMatcher.handedOver.isDisjoint(with: words[..<index])))
            }
        }

        /// There is a "not" in it, wherever it stands.
        var isDenial: Bool { !Self.denials.isDisjoint(with: words) }

        /// It says not yet, or not: up to the words that matter, so that "here's the deck,
        /// let me know if you can open it" is still a deck that was sent. One it ends on
        /// takes all of it back: "I sent it, or rather I did not".
        func isHeldBack(before index: Int) -> Bool {
            words.prefix(index + 1).contains(where: Self.notYet.contains) || words.contains(where: Self.laterOn.contains)
                || words.last.map(Self.denials.contains) ?? false
        }
    }
}

// MARK: - Asking a Mac

struct YapOpenLoopResolveRequest: Codable, Equatable, Sendable {
    struct Message: Codable, Equatable, Sendable {
        /// SHA-256 of the message, in hex.
        var hash: String
        var summary: String
        /// Seconds since 1970.
        var sentAt: Double
        var source: YapOutgoingMessage.Source
    }

    var requestId: UUID
    var messages: [Message]
}

struct YapOpenLoopResolveResponse: Decodable, Sendable {
    struct Closed: Decodable, Sendable {
        var loopId: String
        var confidence: Double
        var evidenceHash: String
    }

    /// The Mac's own promises, by the ids both devices know them by.
    var closed: [Closed]

    private enum CodingKeys: String, CodingKey {
        case closed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        closed = try c.decode([YapLossy<Closed>].self, forKey: .closed).compactMap(\.value)
    }
}

/// SHA-256 (FIPS 180-4), written out because this folder imports nothing but Foundation. It
/// names a message to the Mac; nothing is kept secret with it.
enum YapSHA256 {
    private static let primes: [UInt64] = {
        var found: [UInt64] = []
        var number: UInt64 = 2
        while found.count < 64 {
            if !found.contains(where: { number % $0 == 0 }) { found.append(number) }
            number += 1
        }
        return found
    }()

    /// The first 32 bits after the point of the `root`th root of `prime`: the largest whole
    /// number whose power is not over `prime`, scaled up, with the part before the point cut.
    private static func fraction(of prime: UInt64, root: Int) -> UInt32 {
        var low: UInt64 = 0
        var high: UInt64 = 1 << 38
        while high - low > 1 {
            let middle = (low + high) / 2
            // `middle` is the root times 2^32. Compared as 192-bit numbers, a word at a time.
            var power: [UInt64] = [1, 0, 0]
            for _ in 0..<root {
                var carry: UInt64 = 0
                for index in 0..<3 {
                    let (top, bottom) = power[index].multipliedFullWidth(by: middle)
                    let (sum, over) = bottom.addingReportingOverflow(carry)
                    power[index] = sum
                    carry = top + (over ? 1 : 0)
                }
            }
            let target: [UInt64] = root == 2 ? [0, prime, 0] : [0, prime << 32, 0]
            let isOver = power[2] != target[2] ? power[2] > target[2]
                : power[1] != target[1] ? power[1] > target[1] : power[0] > target[0]
            if isOver { high = middle } else { low = middle }
        }
        return UInt32(truncatingIfNeeded: low)
    }

    private static let start = primes.prefix(8).map { fraction(of: $0, root: 2) }
    private static let rounds = primes.map { fraction(of: $0, root: 3) }

    static func hex(of data: Data) -> String {
        var bytes = [UInt8](data)
        let bits = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        bytes.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: bits >> (56 - 8 * $0)) })

        func turned(_ value: UInt32, _ by: UInt32) -> UInt32 { value >> by | value << (32 - by) }
        var state = start
        for block in stride(from: 0, to: bytes.count, by: 64) {
            var words = (0..<16).map { word in
                bytes[(block + word * 4)..<(block + word * 4 + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            }
            for index in 16..<64 {
                let (a, b) = (words[index - 15], words[index - 2])
                let small = turned(a, 7) ^ turned(a, 18) ^ (a >> 3)
                let large = turned(b, 17) ^ turned(b, 19) ^ (b >> 10)
                words.append(words[index - 16] &+ small &+ words[index - 7] &+ large)
            }
            var s = state
            for index in 0..<64 {
                let mix = turned(s[4], 6) ^ turned(s[4], 11) ^ turned(s[4], 25)
                let choice = (s[4] & s[5]) ^ (~s[4] & s[6])
                let first = s[7] &+ mix &+ choice &+ rounds[index] &+ words[index]
                let turn = turned(s[0], 2) ^ turned(s[0], 13) ^ turned(s[0], 22)
                let majority = (s[0] & s[1]) ^ (s[0] & s[2]) ^ (s[1] & s[2])
                s = [first &+ turn &+ majority, s[0], s[1], s[2], s[3] &+ first, s[4], s[5], s[6]]
            }
            for index in 0..<8 { state[index] = state[index] &+ s[index] }
        }
        return state.map { String(format: "%08x", $0) }.joined()
    }
}

// MARK: - The Tracker

public struct YapCrossDeviceOpenLoopTracker: Sendable {
    public static let path = "/v1/compute/open-loops/resolve"
    public static let fileName = "open-loops.json"
    public static let maxLoops = 400
    public static let maxSummaryCharacters = 500
    public static let timeout: TimeInterval = 15
    /// How sure a Mac has to be: the same as for what is said near it.
    public static let minimumConfidence = 0.75
    static let maxMessageCharacters = 500
    static let maxResponseBytes = 64 * 1024

    private let file: YapLockedJSONFile<[YapLossyCodable<YapOpenLoop>]>
    private let api: YapMacParityAPI
    private let privacy: YapMacParityPrivacyCheck

    /// - Parameter containerURL: `YapSharedStore.containerURL`.
    public init(containerURL: URL, api: YapMacParityAPI, privacy: @escaping YapMacParityPrivacyCheck) {
        file = YapLockedJSONFile(url: containerURL.appendingPathComponent("mac-parity/\(Self.fileName)", isDirectory: false))
        self.api = api
        self.privacy = privacy
    }

    /// Every promise known here, newest first, the closed ones included so that they can be
    /// synced.
    public func loops() -> [YapOpenLoop] {
        (file.read() ?? []).compactMap(\.value).sorted { $0.createdAt > $1.createdAt }
    }

    /// Takes in what another device knows. Of two versions of one promise the one whose
    /// status changed last stands; at the same moment, the one that is closed.
    public func merge(_ incoming: [YapOpenLoop]) throws {
        try change { loops in
            for var loop in incoming where !loop.id.isEmpty {
                loop.summary = YapMacParityText.line(loop.summary, limit: Self.maxSummaryCharacters)
                guard let index = loops.firstIndex(where: { $0.id == loop.id }) else {
                    loops.append(loop)
                    continue
                }
                let known = loops[index]
                if loop.statusChangedAt > known.statusChangedAt
                    || (loop.statusChangedAt == known.statusChangedAt && known.status == .open) {
                    loops[index] = loop
                }
            }
            // Closed ones go first, then the oldest.
            if loops.count > Self.maxLoops {
                loops.sort { ($0.status == .open ? 1 : 0, $0.createdAt) > ($1.status == .open ? 1 : 0, $1.createdAt) }
                loops.removeLast(loops.count - Self.maxLoops)
            }
        }
    }

    /// The user ticked it off, dismissed it, or opened it again. A promise opened again is
    /// not closed by a message from before that.
    public func setStatus(_ status: YapOpenLoop.Status, of id: String, now: Date = Date()) throws {
        try change { loops in
            guard let index = loops.firstIndex(where: { $0.id == id }) else { return }
            loops[index].status = status
            loops[index].statusChangedAt = now
        }
    }

    public func removeAll() throws {
        try change { $0 = [] }
    }

    /// Closes what `message` keeps, as far as this iPhone can tell by itself. Nothing is
    /// sent. Returns the promises that were closed.
    @discardableResult
    public func noteSent(_ message: YapOutgoingMessage) throws -> [YapOpenLoop] {
        guard !YapOpenLoopMatcher.fulfilled(by: message, among: loops()).isEmpty else { return [] }
        return try change { loops in
            // Decided again on what is there now: another process may have changed it.
            Self.close(YapOpenLoopMatcher.fulfilled(by: message, among: loops).map(\.id), in: &loops, at: message.sentAt)
        }
    }

    /// As `noteSent`, and when that closes nothing, asks a Mac about the promises the message
    /// may keep. With none of those, or no Mac, nothing is sent: "I haven't sent the deck"
    /// is not a question for a Mac, which would close its own copy too if it got that wrong.
    @discardableResult
    public func resolve(
        _ message: YapOutgoingMessage, fleet: YapMacParityFleet, now: Date = Date()
    ) async throws -> [YapOpenLoop] {
        let closed = try noteSent(message)
        guard closed.isEmpty else { return closed }
        // The Mac knows the promises, and not who the message is to.
        let addressed = message.recipient.map { "To \($0): " } ?? ""
        let summary = addressed + message.text
        let candidates = Set(loops().filter { YapOpenLoopMatcher.mayBeKept($0, by: message) }.map(\.id))
        guard !candidates.isEmpty, summary.count <= Self.maxMessageCharacters else { return [] }
        let hash = YapSHA256.hex(of: Data(message.text.utf8))
        let request = YapOpenLoopResolveRequest(
            requestId: UUID(),
            messages: [.init(
                hash: hash, summary: summary, sentAt: message.sentAt.timeIntervalSince1970, source: message.source
            )]
        )
        let answer = await api.firstAnswer(
            Self.path,
            feature: .openLoopClosure,
            fleet: fleet,
            privacy: privacy,
            timeout: Self.timeout,
            maxResponseBytes: Self.maxResponseBytes,
            now: now,
            as: YapOpenLoopResolveResponse.self,
            body: { _ in request },
            accept: { answer, _ in answer.closed }
        )
        guard case .success(let found) = answer else { return [] }
        // Only what the message may keep, only for this message, and only when it is sure.
        let sure = found.filter {
            candidates.contains($0.loopId) && $0.evidenceHash.lowercased() == hash
                && (Self.minimumConfidence...1).contains($0.confidence)
        }.map(\.loopId)
        guard !sure.isEmpty else { return [] }
        return try change { loops in
            // Read again as the promises are now: one may have changed while the Mac thought.
            let kept = loops.filter { sure.contains($0.id) && YapOpenLoopMatcher.mayBeKept($0, by: message) }
            return Self.close(kept.map(\.id), in: &loops, at: message.sentAt)
        }
    }

    private static func close(_ ids: [String], in loops: inout [YapOpenLoop], at date: Date) -> [YapOpenLoop] {
        loops.indices.compactMap { index in
            guard ids.contains(loops[index].id), YapOpenLoopMatcher.isOpen(loops[index], at: date) else { return nil }
            loops[index].status = .done
            loops[index].statusChangedAt = date
            return loops[index]
        }
    }

    private func change<Answer>(_ body: (inout [YapOpenLoop]) -> Answer) throws -> Answer {
        try file.update(orElse: []) { stored in
            var loops = stored.compactMap(\.value)
            let answer = body(&loops)
            stored = loops.map(YapLossyCodable.init)
            return answer
        }
    }
}
