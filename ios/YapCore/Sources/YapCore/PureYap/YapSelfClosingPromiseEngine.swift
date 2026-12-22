import Foundation

// "One Line That Closes Itself": a promise the user made, as one line that plays the five
// seconds it was made in, and closes when the user later says it is done. What counts as a
// promise is `YapPromiseFilter`'s to say, the same on the iPhone and the Mac.

// MARK: - What Goes In

/// One thing said, in a conversation or a dictation.
public struct YapPromiseTurn: Equatable, Sendable {
    public var recordingID: String
    public var speaker: String
    /// Said by the owner of this iPhone. Only their promises are kept, and only they can
    /// say one is done.
    public var isUser: Bool
    public var text: String
    /// When the first word was said.
    public var spokenAt: Date
    public var span: YapTapeSpan
    /// One for each word of `text`, when the recognizer gave them.
    public var words: [YapTapeWord]
    /// The recognizer heard people talking over each other here: whose words these are is
    /// a guess.
    public var isOverlapped: Bool

    public init(
        recordingID: String, speaker: String, isUser: Bool, text: String, spokenAt: Date, span: YapTapeSpan,
        words: [YapTapeWord] = [], isOverlapped: Bool = false
    ) {
        self.recordingID = recordingID
        self.speaker = speaker
        self.isUser = isUser
        self.text = text
        self.spokenAt = spokenAt
        self.span = span
        self.words = words
        self.isOverlapped = isOverlapped
    }
}

/// Something Yap knows was done without hearing it: "Merged Build 12".
public struct YapResolvedAction: Equatable, Sendable {
    public var id: String
    public var text: String
    public var resolvedAt: Date

    public init(id: String, text: String, resolvedAt: Date) {
        self.id = id
        self.text = text
        self.resolvedAt = resolvedAt
    }
}

// MARK: - What Comes Out

/// What closed a promise.
public struct YapPromiseEvidence: Codable, Equatable, Sendable {
    /// Names this evidence, so an undone close is not made again from it. Holds no words.
    public let id: String
    /// Where it was said. `nil` for an action nobody said out loud, and once that recording
    /// is deleted.
    public internal(set) var source: YapSourceTapeClip?

    static let maxIDBytes = 64
}

public struct YapPromise: Codable, Equatable, Identifiable, Sendable {
    public enum State: Codable, Equatable, Sendable {
        case open
        case closed(closedAt: Date, evidenceAnchor: YapPromiseEvidence)
    }

    /// Holds no words: safe to log.
    public let id: String
    /// The one line: "Send the deck to Alex by Friday".
    public let text: String
    public let recipient: String?
    public let deliverable: String?
    public let due: String?
    public let spokenAt: Date
    /// The five seconds the promise starts in.
    public let source: YapSourceTapeClip
    public internal(set) var state: State

    let verb: String
    let deliverableWords: Set<String>
    /// Evidence the user said was wrong.
    var rejectedEvidence: [String]

    public var isOpen: Bool { state == .open }

    static let maxRejectedEvidence = 20
    /// More than a sentence that is listened to can give any of the texts.
    static let maxTextBytes = 4 * YapPromiseFilter.maxSentenceLength
}

extension YapPromise {
    /// Read back from disk it is checked again: a file can be damaged, or made up.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        recipient = try c.decodeIfPresent(String.self, forKey: .recipient)
        deliverable = try c.decodeIfPresent(String.self, forKey: .deliverable)
        due = try c.decodeIfPresent(String.self, forKey: .due)
        spokenAt = try c.decode(Date.self, forKey: .spokenAt)
        source = try c.decode(YapSourceTapeClip.self, forKey: .source)
        state = try c.decode(State.self, forKey: .state)
        verb = try c.decode(String.self, forKey: .verb)
        deliverableWords = Set(try c.decodeNewest(String.self, forKey: .deliverableWords, max: YapPromiseFilter.maxSentenceLength))
        rejectedEvidence = try c.decodeNewest(String.self, forKey: .rejectedEvidence, max: Self.maxRejectedEvidence)

        var evidence = rejectedEvidence
        var dates = [spokenAt]
        if case .closed(let closedAt, let anchor) = state {
            evidence.append(anchor.id)
            dates.append(closedAt)
        }
        let optional: [String?] = [text, recipient, deliverable, due, deliverableWords.joined()]
        let texts = optional.compactMap { $0 }
        guard id.utf8.count <= YapPromiseEvidence.maxIDBytes, YapPromiseFilter.verbs.contains(verb),
              evidence.allSatisfy({ $0.utf8.count <= YapPromiseEvidence.maxIDBytes }),
              texts.allSatisfy({ $0.utf8.count <= Self.maxTextBytes }),
              dates.allSatisfy({ $0.timeIntervalSinceReferenceDate.isFinite }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "Not a promise"))
        }
    }
}

private extension KeyedDecodingContainer {
    /// The last `max` of a list. What comes before them is skipped, not read, and one that is
    /// damaged costs that one, not the list.
    func decodeNewest<T: Decodable>(_ type: T.Type, forKey key: Key, max: Int) throws -> [T] {
        var list = try nestedUnkeyedContainer(forKey: key)
        for _ in 0..<Swift.max(0, (list.count ?? 0) - max) { _ = try list.decode(Skipped.self) }
        var out: [T] = []
        while !list.isAtEnd {
            if let value = try list.decode(Lossy<T>.self).value { out.append(value) }
        }
        return Array(out.suffix(max))
    }
}

private struct Skipped: Decodable {
    init(from decoder: Decoder) throws {}
}

private struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

// MARK: - The Engine

/// Holds the promises. A value: the app keeps it, and saves it with `serialized()` and
/// `init(serialized:)`. Every change is made here, so nothing gets in while a lock is on and
/// nothing forgotten comes back.
public struct YapSelfClosingPromiseEngine: Codable, Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        public var opened: [String] = []
        public var closed: [String] = []
        public var isEmpty: Bool { opened.isEmpty && closed.isEmpty }
    }

    static let maxPromises = 200
    static let maxRemembered = 500
    /// No more than this is saved, or read.
    public static let maxSerializedBytes = 2 * 1024 * 1024
    /// Talk by someone else over this much of a promise makes it cross-talk. Less is an
    /// "mhm", or two turns that touch.
    static let crossTalkSeconds = 0.5
    static let crossTalkShare = 0.25

    /// Oldest first.
    private var stored: [YapPromise] = []
    private var dismissed: [String] = []
    private var forgottenRecordings: [String] = []

    public init() {}

    // MARK: Saving

    /// Holds no more than an engine that was never saved, whatever is in the file.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dismissed = try c.decodeNewest(String.self, forKey: .dismissed, max: Self.maxRemembered)
            .filter { $0.utf8.count <= YapPromiseEvidence.maxIDBytes }
        forgottenRecordings = try c.decodeNewest(String.self, forKey: .forgottenRecordings, max: Self.maxRemembered)
            .filter(YapSourceTapeClip.isRecordingID)
        // What was let go stays gone, also when the file has it.
        let gone = Set(dismissed), goneRecordings = Set(forgottenRecordings)
        stored = try c.decodeNewest(YapPromise.self, forKey: .stored, max: Self.maxPromises)
            .filter { !gone.contains($0.id) && !goneRecordings.contains($0.source.recordingID) }
    }

    /// Reads what `serialized()` made. More than `maxSerializedBytes` is refused before any of
    /// it is decoded, so ask for the file's size before loading it.
    public init(serialized data: Data) throws {
        guard data.count <= Self.maxSerializedBytes else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Too large to be saved promises"))
        }
        self = try JSONDecoder().decode(Self.self, from: data)
    }

    /// Never more than `init(serialized:)` takes: the oldest promises go first.
    public func serialized() throws -> Data {
        var copy = self
        var data = try JSONEncoder().encode(copy)
        while data.count > Self.maxSerializedBytes, !copy.stored.isEmpty {
            copy.stored.removeFirst((copy.stored.count + 1) / 2)
            data = try JSONEncoder().encode(copy)
        }
        return data
    }

    /// The promises, oldest first. None while a lock is on.
    public func promises(locks: YapTapeLocks) -> [YapPromise] {
        locks.isOpen ? stored : []
    }

    // MARK: Listening

    /// Takes in what was said: closes what is done, opens what was promised. Hearing the same
    /// turns again changes nothing.
    ///
    /// - Parameters:
    ///   - turns: everyone's, so talk over a promise is noticed.
    ///   - durations: how long each recording is, once it is known.
    @discardableResult
    public mutating func ingest(
        _ turns: [YapPromiseTurn], durations: [String: Double] = [:], locks: YapTapeLocks
    ) -> Change {
        guard locks.isOpen else { return Change() }
        let sound = turns
            .filter { $0.spokenAt.timeIntervalSinceReferenceDate.isFinite && YapSourceTapeClip.isRecordingID($0.recordingID)
                && !forgottenRecordings.contains($0.recordingID) }
            .sorted { $0.spokenAt < $1.spokenAt }
        let names = Array(Set(sound.filter { !$0.isUser }.map(\.speaker)))
        var change = Change()
        for turn in sound where turn.isUser && !turn.isOverlapped {
            listen(to: turn, others: sound, names: names, duration: durations[turn.recordingID], change: &change)
        }
        trim()
        return change
    }

    /// Takes in something that was done without a word about it.
    @discardableResult
    public mutating func ingest(_ action: YapResolvedAction, locks: YapTapeLocks) -> Change {
        guard locks.isOpen, action.resolvedAt.timeIntervalSinceReferenceDate.isFinite else { return Change() }
        var change = Change()
        for sentence in YapPromiseFilter.sentences(in: action.text) where !sentence.isTakenBack {
            for done in YapPromiseCompletion.completions(inSentence: sentence.text, knownNames: []) {
                close(
                    by: done, at: action.resolvedAt,
                    evidence: YapPromiseEvidence(id: "action-" + Self.hash(action.id), source: nil), change: &change
                )
            }
        }
        return change
    }

    private mutating func listen(
        to turn: YapPromiseTurn, others: [YapPromiseTurn], names: [String], duration: Double?, change: inout Change
    ) {
        let ns = turn.text as NSString
        let words = YapTapeWords.timed(text: turn.text, span: turn.span, timings: turn.words)
        /// Where `length` UTF-16 units from `offset` are on the tape.
        func span(offset: Int, length: Int) -> YapTapeSpan? {
            let before = ns.substring(to: offset).split(whereSeparator: \.isWhitespace).count
            let count = max(1, ns.substring(with: NSRange(location: offset, length: length)).split(whereSeparator: \.isWhitespace).count)
            guard words.indices.contains(before) else { return nil }
            let last = min(before + count, words.count) - 1
            // A word can have no length of its own.
            return YapTapeSpan(
                startSeconds: words[before].startSeconds,
                endSeconds: max(words[last].endSeconds, words[before].startSeconds + 0.01)
            )
        }
        func date(of span: YapTapeSpan) -> Date {
            turn.spokenAt.addingTimeInterval(span.startSeconds - turn.span.startSeconds)
        }
        for sentence in YapPromiseFilter.sentences(in: turn.text) where !sentence.isTakenBack {
            for done in YapPromiseCompletion.completions(inSentence: sentence.text, knownNames: names) {
                guard let said = span(offset: sentence.utf16Offset + done.utf16Offset, length: done.utf16Length),
                      !isCrossTalk(said, in: turn, others: others) else { continue }
                let clip = YapSourceTapeClip(
                    recordingID: turn.recordingID, offset: said.startSeconds, anchoring: .start, totalDuration: duration)
                close(
                    by: done, at: date(of: said),
                    evidence: YapPromiseEvidence(id: Self.key(turn.recordingID, done.text), source: clip), change: &change
                )
            }
            for match in YapPromiseFilter.promises(inSentence: sentence.text, knownNames: names) {
                let length = (match.text as NSString).length
                guard let said = span(offset: sentence.utf16Offset + match.utf16Offset, length: length),
                      !isCrossTalk(said, in: turn, others: others),
                      let clip = YapSourceTapeClip(
                          recordingID: turn.recordingID, offset: said.startSeconds, anchoring: .start, totalDuration: duration)
                else { continue }
                let id = "promise-" + Self.key(turn.recordingID, match.text)
                guard !dismissed.contains(id), !stored.contains(where: { $0.id == id }) else { continue }
                stored.append(YapPromise(
                    id: id, text: match.line, recipient: match.recipient, deliverable: match.deliverable, due: match.due,
                    spokenAt: date(of: said), source: clip, state: .open,
                    verb: match.verb, deliverableWords: match.deliverableWords, rejectedEvidence: []
                ))
                change.opened.append(id)
            }
        }
    }

    private func isCrossTalk(_ said: YapTapeSpan, in turn: YapPromiseTurn, others: [YapPromiseTurn]) -> Bool {
        let limit = min(Self.crossTalkSeconds, said.durationSeconds * Self.crossTalkShare)
        return others.contains {
            !$0.isUser && $0.recordingID == turn.recordingID && $0.span.sharedSeconds(with: said) > limit
        }
    }

    // MARK: Closing

    private mutating func close(
        by done: YapPromiseCompletion, at date: Date, evidence: YapPromiseEvidence, change: inout Change
    ) {
        let candidates = stored.indices.compactMap { index -> (index: Int, score: Int)? in
            let promise = stored[index]
            guard promise.isOpen, promise.spokenAt < date, !promise.rejectedEvidence.contains(evidence.id),
                  let score = done.score(for: promise) else { return nil }
            return (index, score)
        }
        guard let best = candidates.map(\.score).max() else { return }
        let matched = candidates.filter { $0.score == best }.map(\.index)
        // "Sent the deck" with one promised to Alex and one to Sam: it does not say which.
        let first = stored[matched[0]]
        guard matched.allSatisfy({
            stored[$0].deliverableWords == first.deliverableWords
                && YapPromiseCompletion.isSamePerson(stored[$0].recipient, first.recipient)
        }) else { return }
        for index in matched {
            stored[index].state = .closed(closedAt: date, evidenceAnchor: evidence)
            change.closed.append(stored[index].id)
        }
    }

    /// It was not done after all. The promise is open again, and what closed it will not
    /// close it a second time.
    @discardableResult
    public mutating func undoClose(id: String) -> Bool {
        guard let index = stored.firstIndex(where: { $0.id == id }),
              case .closed(_, let evidence) = stored[index].state else { return false }
        stored[index].state = .open
        stored[index].rejectedEvidence.append(evidence.id)
        stored[index].rejectedEvidence = Array(stored[index].rejectedEvidence.suffix(YapPromise.maxRejectedEvidence))
        return true
    }

    // MARK: Letting Go

    // These work with a lock on too: a lock hides, it never keeps something from being deleted.

    /// Takes a promise off the list for good.
    public mutating func dismiss(id: String) {
        guard stored.contains(where: { $0.id == id }) else { return }
        stored.removeAll { $0.id == id }
        dismissed = Array((dismissed + [id]).suffix(Self.maxRemembered))
    }

    /// The recording was deleted: its promises go, and so does the audio of what closed others.
    /// A transcript of it that arrives late is not listened to.
    public mutating func forget(recordingID: String) {
        stored.removeAll { $0.source.recordingID == recordingID }
        for index in stored.indices {
            guard case .closed(let date, var evidence) = stored[index].state,
                  evidence.source?.recordingID == recordingID else { continue }
            evidence.source = nil
            stored[index].state = .closed(closedAt: date, evidenceAnchor: evidence)
        }
        guard YapSourceTapeClip.isRecordingID(recordingID), !forgottenRecordings.contains(recordingID) else { return }
        forgottenRecordings = Array((forgottenRecordings + [recordingID]).suffix(Self.maxRemembered))
    }

    private mutating func trim() {
        while stored.count > Self.maxPromises {
            stored.remove(at: stored.firstIndex { !$0.isOpen } ?? 0)
        }
    }

    private static func key(_ recordingID: String, _ text: String) -> String {
        hash(recordingID + "\u{1F}" + YapPromiseFilter.words(in: text).joined(separator: " "))
    }

    /// FNV-1a: the same in every launch, unlike `hashValue`.
    private static func hash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return String(hash, radix: 16)
    }
}

private extension YapPromiseFilter.Match {
    /// "I'll send the deck to Alex" as a line on a list: "Send the deck to Alex".
    var line: String {
        let task = text.range(of: verb.replacingOccurrences(of: " ", with: #"\s+"#), options: [.regularExpression, .caseInsensitive])
            .map { String(text[$0.lowerBound...]) } ?? text
        let clean = YapPromiseFilter.collapsed(task)
        let cut = clean.count > 120 ? String(clean.prefix(119)) + "…" : clean
        return cut.prefix(1).uppercased() + cut.dropFirst()
    }
}

// MARK: - "Just Sent It"

/// Something the user says is done.
struct YapPromiseCompletion: Equatable {
    /// `nil` for "done with", "finished": done, whatever it was.
    var verb: String?
    var object: YapPromiseFilter.Object
    /// "Sent it to Alex": the thing was named before.
    var pointsBack: Bool
    var text: String
    var utf16Offset: Int
    var utf16Length: Int

    /// How well this fits a promise. `nil` when it is about something else.
    func score(for promise: YapPromise) -> Int? {
        if let verb, !Self.isSameKind(verb, promise.verb) { return nil }
        let bothNamePerson = object.recipient != nil && promise.recipient != nil
        if bothNamePerson, !Self.isSamePerson(object.recipient, promise.recipient) { return nil }

        let promised = promise.deliverableWords, done = object.words
        if promised.isEmpty || done.isEmpty {
            // Nothing to compare but the person, so the person has to be named, and the
            // thing left open on both sides or pointed back at.
            guard bothNamePerson, promised.isEmpty || pointsBack else { return nil }
            return 1
        }
        let shared = promised.intersection(done)
        // "The pricing deck" is not "the sales deck", and Build 12 is not Build 11.
        guard !shared.isEmpty, promised.isSubset(of: done) || done.isSubset(of: promised) else { return nil }
        let number = promised.filter { $0.contains(where: \.isNumber) }
        guard number.isSubset(of: done) else { return nil }
        return shared.count * 2 + (bothNamePerson ? 1 : 0)
    }

    static func isSamePerson(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        let ignored = YapPromiseFilter.determiners
        return !Set(YapPromiseFilter.words(in: a)).subtracting(ignored)
            .isDisjoint(with: Set(YapPromiseFilter.words(in: b)).subtracting(ignored))
    }

    private static func isSameKind(_ a: String, _ b: String) -> Bool {
        a == b || kinds.contains { $0.contains(a) && $0.contains(b) }
    }

    /// Verbs that can stand for each other: a promise to send is kept by sharing.
    private static let kinds: [Set<String>] = [
        ["send", "send over", "share", "email", "forward", "deliver", "submit", "upload", "post", "hand over", "drop off",
         "message", "text", "ping", "give", "show", "return"],
        ["email", "message", "text", "ping", "call", "follow up", "reply", "reach out", "get back", "tell", "ask", "remind"],
        ["ship", "merge", "deploy", "publish", "push"],
        ["update", "fix", "add", "create", "prepare", "write", "draft", "finish", "set up", "clean up"],
        ["check", "review", "look into", "test", "confirm"],
        ["book", "schedule", "order", "pay", "buy", "pick up"],
    ]

    private static let past: [String: String] = [
        "sent": "send", "sent over": "send", "shared": "share", "emailed": "email", "forwarded": "forward", "shipped": "ship",
        "delivered": "deliver", "submitted": "submit", "uploaded": "upload", "merged": "merge", "deployed": "deploy",
        "published": "publish", "posted": "post", "returned": "return", "dropped off": "drop off", "handed over": "hand over",
        "checked": "check", "messaged": "message", "pinged": "ping", "texted": "text", "reviewed": "review",
        "updated": "update", "fixed": "fix", "scheduled": "schedule", "booked": "book", "called": "call",
        "talked to": "call", "spoke to": "call", "spoke with": "call", "talked with": "call", "followed up": "follow up",
        "looked into": "look into", "added": "add", "pushed": "push", "created": "create", "prepared": "prepare",
        "wrote": "write", "written": "write", "drafted": "draft", "replied": "reply", "confirmed": "confirm",
        "ordered": "order", "paid": "pay", "bought": "buy", "picked up": "pick up", "tested": "test",
        "cleaned up": "clean up", "reached out": "reach out", "got back": "get back", "told": "tell", "asked": "ask",
        "reminded": "remind", "showed": "show", "gave": "give", "brought": "bring", "met": "meet",
        "introduced": "introduce", "invited": "invite", "signed": "sign", "printed": "print",
    ]
    private static let finished = ["done with", "finished with", "finished", "completed", "wrapped up", "took care of", "handled", "sorted out"]

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants, and the tests run every one of them.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func anyOf(_ phrases: [String]) -> String {
        phrases.sorted { ($0.count, $0) > ($1.count, $1) }.map { $0.replacingOccurrences(of: " ", with: #"\s+"#) }.joined(separator: "|")
    }

    /// "I sent", "just sent", "I've already sent": said by the one who did it. "Sam sent"
    /// and "she just sent" are not.
    private static let activeRegex = regex(
        #"(?:^|[,;:]\s*|\b(?:and|so|okay|ok|yeah|yes|yep|alright|hey|well|i|we|i['’]ve|we['’]ve|i\s+have|we\s+have|i['’]m|i\s+am|we['’]re)\s+)"#
            + #"(?:(?:just|already|finally|also|now|actually|all|both|literally)\s+)*("#
            + anyOf(Array(past.keys) + finished) + #")(?![\p{L}'’])"#
    )
    /// "The invoice is done", "the deck has been sent to Alex".
    private static let passiveRegex = regex(
        #"((?:the|my|our|your|that|this)\s+[^,;:]{2,60}?)(?:\s+(?:is|are|was|were|has\s+been|have\s+been|just\s+got|got)|['’]s)\s+"#
            + #"(?:(?:just|already|finally|now|all)\s+)*("#
            + anyOf(Array(past.keys) + ["done", "finished", "completed", "wrapped up", "taken care of", "handled", "sorted"])
            + #")(?![\p{L}'’])"#
    )
    /// Before the verb, any of these means it did not happen, or not yet, or not for sure.
    private static let notDoneRegex = regex(
        #"n['’]t\b|\b(?:not|never|almost|nearly|half|partly|if|unless|until|till|once|when|whenever|after|before|as\s+soon\s+as|"#
            + #"will|i['’]ll|we['’]ll|going\s+to|gonna|need|needs|have\s+to|has\s+to|should|must|could|would|might|maybe|perhaps|want|wish|hope|"#
            + #"think|thought|guess|pretend|imagine|suppose|supposed|trying|about\s+to|forgot|said|says|told|asked|like|cannot|yet)\b"#
    )
    private static let firstPersonRegex = regex(#"\b(?:i|we|i['’](?:ve|m)|we['’](?:ve|re)|i\s+(?:have|am)|we\s+have)\s+(?:(?:just|already|finally|also|now|actually|all|both|literally)\s+)*$"#)
    private static let thirdPersonRegex = regex(#"\b(?:he|she|they|someone|somebody|everyone)\b"#)
    /// Anywhere in the sentence, any of these means it did not happen, went wrong, or is not
    /// known for sure. A promise that stays open costs a tap. One that is closed by mistake
    /// is a promise nobody keeps, so when in doubt nothing closes.
    private static let doubtRegex = regex(
        [
            // Not.
            #"n['’]t\b"#,
            #"\b(?:not|never|neither|nor|none|nobody|without|almost|cannot|unable|yet)\b"#,
            #"\b(?:did|have|has|had|was|were|is|are|do|does|wo|ca|could|would|should)nt\b"#,
            #"\S\s+(?:no|nope|nah)\b(?!\s+(?:problem|worries|rush|need))"#,
            // Not for sure.
            #"\b(?:maybe|perhaps|probably|possibly|presumably|supposedly|apparently|allegedly|hopefully|unsure|uncertain|doubt|kinda|sorta|might)\b"#,
            #"\bi\s+(?:think|thought|guess|believe|suppose|assume|hope|imagine|wish)\b"#,
            #"\b(?:pretty|fairly|almost|reasonably|kind\s+of|sort\s+of|half)\s+sure\b"#,
            #"\b(?:kind|sort)\s+of\b"#,
            #"\b(?:may|could|should|would|must)(?:\s+have|['’]ve)\b"#,
            #"\bas\s+far\s+as\s+i\b|\bif\s+i\s+(?:remember|recall)\b|\bor\s+(?:did|was|have|is)\s+(?:i|it|that)\b"#,
            // Taken back.
            #"\b(?:kidding|joking|i\s+lied|on\s+second\s+thought|my\s+mistake|by\s+(?:mistake|accident)|accidentally)\b"#,
            #"\bwrong\b"#,
            #"\b(?:scratch|strike|forget|ignore|disregard|cancel|take)\s+(?:that|it)\b"#,
            #",\s*(?:wait|hang\s+on|hold\s+on)\b|\bwait\s*(?:$|[,.!…])"#,
            // Went wrong.
            #"\b(?:fail(?:s|ed)?|bounc(?:e|es|ed|ing)|undeliver(?:ed|able)|reject(?:ed|s)|declined|blocked|crashed|errored|(?:got|with)\s+an\s+error|got\s+(?:lost|stuck)|cancell?ed|reverted|undone|undid|unsent|recalled|retracted|rolled\s+back|fell\s+through|timed\s+out|came\s+(?:right\s+)?back|went\s+to\s+(?:spam|junk)|it\s+broke|pending|still\s+\w+ing)\b"#,
        ].joined(separator: "|")
    )
    private static let clauseRegex = regex(#"\s*,?\s+(?:but|though|although|however)\s+"#)
    private static let pointsBackRegex = regex(#"^\s*(?:over\s+)?(?:it|that|this|them|those|these)\b"#)

    static func completions(inSentence sentence: String, knownNames: [String]) -> [YapPromiseCompletion] {
        let ns = sentence as NSString
        // Of the whole sentence: "I'm not sure, but I sent the deck" has the doubt in another
        // clause than the deed.
        guard YapPromiseFilter.isSpeech(sentence), !YapPromiseFilter.isQuestion(sentence),
              !YapPromiseFilter.matches(doubtRegex, sentence) else { return [] }
        var clauses: [NSRange] = []
        var start = 0
        for match in clauseRegex.matches(in: sentence, range: NSRange(location: 0, length: ns.length)) {
            clauses.append(NSRange(location: start, length: match.range.location - start))
            start = NSMaxRange(match.range)
        }
        clauses.append(NSRange(location: start, length: ns.length - start))
        return clauses.flatMap { clause in
            completions(inClause: ns.substring(with: clause), knownNames: knownNames).map { done in
                var moved = done
                moved.utf16Offset += clause.location
                return moved
            }
        }
    }

    private static func completions(inClause clause: String, knownNames: [String]) -> [YapPromiseCompletion] {
        let ns = clause as NSString
        let whole = NSRange(location: 0, length: ns.length)

        if let match = passiveRegex.firstMatch(in: clause, range: whole) {
            let verbRange = match.range(at: 2)
            guard !YapPromiseFilter.matches(notDoneRegex, ns.substring(to: verbRange.location)) else { return [] }
            let said = YapPromiseFilter.collapsed(ns.substring(with: verbRange)).lowercased()
            let thing = YapPromiseFilter.object(of: "", in: ns.substring(with: match.range(at: 1)), knownNames: [])
            var object = YapPromiseFilter.object(of: "", in: ns.substring(from: NSMaxRange(verbRange)), knownNames: knownNames)
            object.deliverable = thing.deliverable
            object.words = thing.words
            return [make(clause, from: match.range.location, verb: past[said], object: object, pointsBack: false)]
        }

        let matches = activeRegex.matches(in: clause, range: whole)
        return matches.enumerated().compactMap { index, match in
            let verbRange = match.range(at: 1)
            let before = ns.substring(to: verbRange.location)
            guard !YapPromiseFilter.matches(notDoneRegex, before),
                  YapPromiseFilter.matches(firstPersonRegex, before) || !namesSomeoneElse(before, knownNames: knownNames)
            else { return nil }
            let end = index + 1 < matches.count ? matches[index + 1].range.location : ns.length
            let body = ns.substring(with: NSRange(location: NSMaxRange(verbRange), length: end - NSMaxRange(verbRange)))
            let said = YapPromiseFilter.collapsed(ns.substring(with: verbRange)).lowercased()
            // "Talked to Alex": the person goes where the thing would.
            let object = YapPromiseFilter.object(of: past[said] ?? "", in: body, knownNames: knownNames)
            return make(
                clause, from: match.range.location, to: end, verb: past[said], object: object,
                pointsBack: YapPromiseFilter.matches(pointsBackRegex, body)
            )
        }
    }

    /// "Sam came by and sent the deck": the one who sent it is Sam.
    private static func namesSomeoneElse(_ before: String, knownNames: [String]) -> Bool {
        if YapPromiseFilter.matches(thirdPersonRegex, before) { return true }
        let said = Set(YapPromiseFilter.words(in: before))
        return knownNames.contains { !said.isDisjoint(with: YapPromiseFilter.words(in: $0)) }
    }

    private static func make(
        _ clause: String, from start: Int, to end: Int? = nil, verb: String?, object: YapPromiseFilter.Object, pointsBack: Bool
    ) -> YapPromiseCompletion {
        let ns = clause as NSString
        // The match can open with the comma or the space before the words.
        let range = NSRange(location: start, length: (end ?? ns.length) - start)
        let firstWord = ns.rangeOfCharacter(from: .alphanumerics, options: [], range: range)
        let from = firstWord.location == NSNotFound ? start : firstWord.location
        let text = ns.substring(with: NSRange(location: from, length: NSMaxRange(range) - from))
        return YapPromiseCompletion(
            verb: verb, object: object, pointsBack: pointsBack,
            text: text, utf16Offset: from, utf16Length: (text as NSString).length
        )
    }
}
