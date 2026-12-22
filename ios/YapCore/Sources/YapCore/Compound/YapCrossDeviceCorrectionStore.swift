import Foundation

// Correct Once, Everywhere: a word picked in Second Hearing is remembered as a pair (what
// was heard, what was meant), used by itself from the second pick, and carried between the
// iPhone and its paired Mac.

/// Where a correction would be learned or used, as far as it matters for privacy.
public struct YapCorrectionGuard: Equatable, Sendable {
    public var isPrivacyLocked: Bool
    /// A password, code, card, phone or address field: any field nothing is learned from.
    public var isSensitiveField: Bool

    public init(isPrivacyLocked: Bool, isSensitiveField: Bool) {
        self.isPrivacyLocked = isPrivacyLocked
        self.isSensitiveField = isSensitiveField
    }

    public init(isPrivacyLocked: Bool, traits: YapTextFieldTraits) {
        self.init(isPrivacyLocked: isPrivacyLocked, isSensitiveField: !traits.policy.allowsLearning)
    }

    public var allowsCorrections: Bool { !isPrivacyLocked && !isSensitiveField }
}

/// One pair, or what is left of one that was forgotten.
///
/// A forgotten pair keeps its identifier, so that the other device forgets it too, and
/// neither of its words.
public struct YapCorrectionPair: Identifiable, Codable, Equatable, Sendable, YapRedactedDescription {
    /// Picks before a pair is applied without asking.
    public static let autoApplyHitCount = 2
    static let maxPhraseLength = 64
    /// As well as the length: one character can be any number of bytes.
    static let maxPhraseBytes = 512
    static let maxHitCount = 1_000_000
    /// The end of the year 9999.
    static let maxMilliseconds: Int64 = 253_402_300_799_000

    /// Derived from both words, so two devices that never met name a pair the same.
    public let id: String
    /// Lowercased, single-spaced.
    public let heard: String
    public let meant: String
    public let hitCount: Int
    /// Milliseconds since 1970: a whole number, so it is the same after any round trip.
    public let updatedAtMilliseconds: Int64
    public let isDeleted: Bool

    public var updatedAt: Date { Date(timeIntervalSince1970: Double(updatedAtMilliseconds) / 1_000) }
    public var isAutoApplied: Bool { !isDeleted && hitCount >= Self.autoApplyHitCount }
    var redactedSummary: String { "hits: \(hitCount), deleted: \(isDeleted)" }

    /// Short keys: this goes over the wire with every sync.
    private enum CodingKeys: String, CodingKey {
        case id = "i", heard = "h", meant = "m", hitCount = "n", updatedAtMilliseconds = "t", isDeleted = "d"
    }

    /// `nil` for anything that is not a correction worth keeping: an empty side, no
    /// difference, a paragraph, or something that looks like a code, an address or a link.
    init?(heard: String, meant: String, hitCount: Int = 1, updatedAtMilliseconds: Int64) {
        guard let pair = Self.normalized(heard: heard, meant: meant) else { return nil }
        self.id = Self.makeID(heard: pair.heard, meant: pair.meant)
        self.heard = pair.heard
        self.meant = pair.meant
        self.hitCount = min(max(1, hitCount), Self.maxHitCount)
        self.updatedAtMilliseconds = updatedAtMilliseconds
        self.isDeleted = false
    }

    /// What is left of a forgotten pair.
    init(tombstoneFor id: String, updatedAtMilliseconds: Int64) {
        self.id = id
        self.heard = ""
        self.meant = ""
        self.hitCount = 0
        self.updatedAtMilliseconds = updatedAtMilliseconds
        self.isDeleted = true
    }

    /// Takes nothing on trust: a pair from another device goes through the same checks as
    /// one made here, and is named by its own words.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let stamp = try c.decode(Int64.self, forKey: .updatedAtMilliseconds)
        guard (0...Self.maxMilliseconds).contains(stamp) else {
            throw DecodingError.dataCorruptedError(
                forKey: .updatedAtMilliseconds, in: c, debugDescription: "Not a date"
            )
        }
        if try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false {
            guard id.count == 32, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "Not a pair identifier")
            }
            self.init(tombstoneFor: id.lowercased(), updatedAtMilliseconds: stamp)
            return
        }
        guard let pair = YapCorrectionPair(
            heard: try c.decode(String.self, forKey: .heard),
            meant: try c.decode(String.self, forKey: .meant),
            hitCount: try c.decode(Int.self, forKey: .hitCount),
            updatedAtMilliseconds: stamp
        ), pair.id == id else {
            throw DecodingError.dataCorruptedError(forKey: .heard, in: c, debugDescription: "Not a usable pair")
        }
        self = pair
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(updatedAtMilliseconds, forKey: .updatedAtMilliseconds)
        if isDeleted {
            try c.encode(true, forKey: .isDeleted)
        } else {
            try c.encode(heard, forKey: .heard)
            try c.encode(meant, forKey: .meant)
            try c.encode(hitCount, forKey: .hitCount)
        }
    }

    static func makeID(heard: String, meant: String) -> String {
        String(YapCompoundHash.sha256Hex("yap.correction.v1\u{1F}\(heard)\u{1F}\(meant)").prefix(32))
    }

    static func normalized(heard: String, meant: String) -> (heard: String, meant: String)? {
        // Before any work is done on either.
        guard heard.utf8.count <= maxPhraseBytes, meant.utf8.count <= maxPhraseBytes else { return nil }
        func clean(_ text: String) -> String {
            text.precomposedStringWithCanonicalMapping
                .replacingOccurrences(of: "’", with: "'")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let original = clean(heard)
        let meant = clean(meant)
        guard original != meant else { return nil }
        let folded = original.lowercased()
        for side in [folded, meant] {
            guard side.utf8.count <= maxPhraseBytes, side.count <= maxPhraseLength, side.contains(where: \.isLetter),
                  side.filter(\.isNumber).count < 4,
                  !side.contains("@"), !side.contains("://"),
                  side.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        }
        return (folded, meant)
    }

    /// Which of two versions of the same pair stands. The later one; at the same instant a
    /// removal, then the one with more picks. The order the two arrive in never matters.
    func wins(over other: YapCorrectionPair) -> Bool {
        if updatedAtMilliseconds != other.updatedAtMilliseconds {
            return updatedAtMilliseconds > other.updatedAtMilliseconds
        }
        if isDeleted != other.isDeleted { return isDeleted }
        return hitCount > other.hitCount
    }
}

/// How far a peer has read this store. Kept by whoever sends, once the other side has the
/// delta. It counts changes and not time, so two clocks that disagree lose nothing.
public struct YapCorrectionSyncCursor: Codable, Equatable, Sendable {
    public var storeID: UUID
    public var revision: Int

    public init(storeID: UUID, revision: Int) {
        self.storeID = storeID
        self.revision = revision
    }
}

/// What changed since a peer last heard, tombstones included.
///
/// Read one that came over the network with `decoded(from:)`, which looks at its size first.
public struct YapCorrectionSyncDelta: Codable, Equatable, Sendable, YapRedactedDescription {
    /// As many as a store holds, so a whole store always fits.
    public static let maxPairs = 2_000
    /// Room for `maxPairs` pairs with both words at their limit and every byte escaped.
    public static let maxEncodedBytes = maxPairs * 2_400 + 1_024

    public struct OversizedError: Error, Equatable, Sendable {
        public init() {}
    }

    public var pairs: [YapCorrectionPair]
    /// Pass this to the next `makeDelta(since:)` once the peer has merged this one.
    public var cursor: YapCorrectionSyncCursor

    public var isEmpty: Bool { pairs.isEmpty }
    var redactedSummary: String { "pairs: \(pairs.count), revision: \(cursor.revision)" }

    private enum CodingKeys: String, CodingKey { case pairs = "p", cursor = "c" }

    public init(pairs: [YapCorrectionPair], cursor: YapCorrectionSyncCursor) {
        self.pairs = pairs
        self.cursor = cursor
    }

    /// A peer's delta. Throws `OversizedError` without parsing anything when there is more
    /// of it than any store sends.
    public static func decoded(from data: Data) throws -> YapCorrectionSyncDelta {
        guard data.count <= maxEncodedBytes else { throw OversizedError() }
        return try JSONDecoder().decode(YapCorrectionSyncDelta.self, from: data)
    }

    /// One pair that makes no sense is left out; the rest still arrive. With more than
    /// `maxPairs` of them, none do.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var list = try c.nestedUnkeyedContainer(forKey: .pairs)
        pairs = []
        var read = 0
        while !list.isAtEnd {
            guard read < Self.maxPairs, (list.count ?? 0) <= Self.maxPairs else { throw OversizedError() }
            if let pair = try list.decode(YapLossyPair.self).pair { pairs.append(pair) }
            read += 1
        }
        cursor = try c.decode(YapCorrectionSyncCursor.self, forKey: .cursor)
    }
}

private struct YapLossyPair: Decodable {
    let pair: YapCorrectionPair?
    init(from decoder: Decoder) throws { pair = try? YapCorrectionPair(from: decoder) }
}

public enum YapCorrectionMergeResult: Equatable, Sendable {
    /// How many pairs changed here. Zero when the same delta arrives twice.
    case merged(changed: Int)
    /// Nothing was taken: Privacy Lock is on, or the file could not be read or written. The
    /// sender keeps its old cursor and sends the delta again.
    case deferred
    /// Nothing was taken, and nothing will be: the delta holds more than any store sends.
    /// Sending it again does not help.
    case rejected
}

public final class YapCrossDeviceCorrectionStore: @unchecked Sendable {
    static let fileName = "yap.compound.corrections.v1.json"
    /// How long a removal is remembered. A device away for longer can bring a pair back.
    static let tombstoneLifetimeMilliseconds: Int64 = 180 * 86_400_000
    /// A stamp further ahead than this is a broken clock, and would win for ever.
    static let maxClockLeadMilliseconds: Int64 = 86_400_000
    static let maxPairs = YapCorrectionSyncDelta.maxPairs
    /// A saved revision above this was never counted up to. What is left above it is far more
    /// than one change can use, so counting on from a saved one cannot overflow.
    static let maxRevision = Int.max - 1_000_000

    private struct Record: Codable {
        var pair: YapCorrectionPair
        var revision: Int
    }

    private struct LossyRecord: Decodable {
        let record: Record?
        init(from decoder: Decoder) throws { record = try? Record(from: decoder) }
    }

    private struct State: Codable {
        var storeID = UUID()
        var revision = 0
        var records: [String: Record] = [:]

        private enum CodingKeys: String, CodingKey { case storeID, revision, records }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            storeID = try c.decode(UUID.self, forKey: .storeID)
            revision = try c.decode(Int.self, forKey: .revision)
            guard revision >= 0, revision <= YapCrossDeviceCorrectionStore.maxRevision else {
                throw DecodingError.dataCorruptedError(forKey: .revision, in: c, debugDescription: "Out of range")
            }
            let saved = try c.decode([LossyRecord].self, forKey: .records)
            guard saved.count <= YapCrossDeviceCorrectionStore.maxPairs else {
                throw DecodingError.dataCorruptedError(forKey: .records, in: c, debugDescription: "Too many")
            }
            for case let record? in saved.map(\.record) where record.revision > 0 && record.revision <= revision {
                records[record.pair.id] = record
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(storeID, forKey: .storeID)
            try c.encode(revision, forKey: .revision)
            try c.encode(records.values.sorted { $0.pair.id < $1.pair.id }, forKey: .records)
        }

        mutating func put(_ pair: YapCorrectionPair) {
            revision += 1
            records[pair.id] = Record(pair: pair, revision: revision)
        }
    }

    private let file: YapCompoundFile

    /// - Parameter directory: the App Group container, `YapSharedStore.containerURL`.
    public init(directory: URL) {
        file = YapCompoundFile(directory: directory, name: Self.fileName, maxBytes: YapCorrectionSyncDelta.maxEncodedBytes)
    }

    // MARK: - Learning

    /// The user picked `meant` where `heard` was written. Returns the pair as it now is, or
    /// `nil` when nothing was kept: a guarded field, Privacy Lock, or no real correction.
    @discardableResult
    public func recordPick(
        heard: String, meant: String, guard privacy: YapCorrectionGuard, now: Date = Date()
    ) -> YapCorrectionPair? {
        guard privacy.allowsCorrections,
              let fresh = YapCorrectionPair(heard: heard, meant: meant, updatedAtMilliseconds: Self.milliseconds(now))
        else { return nil }
        return change(now: now) { state in
            let known = state.records[fresh.id]?.pair
            guard let pair = YapCorrectionPair(
                heard: fresh.heard,
                meant: fresh.meant,
                // A pair that was forgotten starts over.
                hitCount: known.map { $0.isDeleted ? 1 : $0.hitCount + 1 } ?? 1,
                updatedAtMilliseconds: Self.stamp(now, after: known)
            ) else { return nil }
            state.put(pair)
            return pair
        } ?? nil
    }

    /// Forgets a pair here, and on the other device with the next sync. Works with Privacy
    /// Lock on: it only takes words away.
    @discardableResult
    public func forget(id: String, now: Date = Date()) -> Bool {
        change(now: now) { state in
            guard let known = state.records[id]?.pair, !known.isDeleted else { return false }
            state.put(YapCorrectionPair(tombstoneFor: id, updatedAtMilliseconds: Self.stamp(now, after: known)))
            return true
        } ?? false
    }

    @discardableResult
    public func forgetAll(now: Date = Date()) -> Bool {
        change(now: now) { state in
            for known in state.records.values.map(\.pair).sorted(by: { $0.id < $1.id }) where !known.isDeleted {
                state.put(YapCorrectionPair(
                    tombstoneFor: known.id, updatedAtMilliseconds: Self.stamp(now, after: known)
                ))
            }
            return true
        } ?? false
    }

    /// The pairs for a list in Settings, newest first. None with Privacy Lock on.
    public func pairs(isPrivacyLocked: Bool) -> [YapCorrectionPair] {
        guard !isPrivacyLocked else { return [] }
        return livePairs().sorted {
            $0.updatedAtMilliseconds != $1.updatedAtMilliseconds
                ? $0.updatedAtMilliseconds > $1.updatedAtMilliseconds : $0.id < $1.id
        }
    }

    // MARK: - Applying

    /// `text` with every pair picked at least twice put in. Unchanged in a sensitive field
    /// and with Privacy Lock on.
    public func apply(to text: String, guard privacy: YapCorrectionGuard) -> String {
        guard privacy.allowsCorrections, !text.isEmpty else { return text }
        return Self.apply(livePairs(), to: text)
    }

    /// Whole words only, in one pass: what a pair wrote is never corrected again, so "a → b"
    /// and "b → a" cannot chase each other.
    public static func apply(_ pairs: [YapCorrectionPair], to text: String) -> String {
        let folded = foldedForSearch(text)
        var chosen: [String: YapCorrectionPair] = [:]
        for pair in pairs where pair.isAutoApplied && folded.contains(pair.heard) {
            guard let rival = chosen[pair.heard] else {
                chosen[pair.heard] = pair
                continue
            }
            // Two meanings for one word: the one picked more, then the one picked last.
            let isBetter = (pair.hitCount, pair.updatedAtMilliseconds, pair.id)
                > (rival.hitCount, rival.updatedAtMilliseconds, rival.id)
            if isBetter { chosen[pair.heard] = pair }
        }
        guard !chosen.isEmpty else { return text }

        // Longest first, so "fluid audio" is tried before "fluid".
        let phrases = chosen.keys.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
        let choices = phrases.map { phrase in
            NSRegularExpression.escapedPattern(for: phrase)
                .replacingOccurrences(of: "'", with: "['’]")
                .replacingOccurrences(of: " ", with: #"\s+"#)
        }
        // Not inside a word, a link or an address, and not the "don" of "don't"; "cloud's"
        // is fine.
        let pattern = #"(?<![\p{L}\p{M}\p{N}_@/]|[\p{L}\p{N}][.'’])(?:"# + choices.joined(separator: "|")
            + #")(?![\p{L}\p{M}\p{N}_@]|[./][\p{L}\p{N}]|['’](?!s(?!\p{L}))\p{L})"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return text }

        var output = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let source = Range(match.range, in: text), let target = Range(match.range, in: output) else { continue }
            let surface = String(text[source])
            guard let pair = chosen[foldedForSearch(surface)] else { continue }
            output.replaceSubrange(target, with: matchingCase(of: surface, in: pair.meant))
        }
        return output
    }

    /// The form `heard` is kept in.
    private static func foldedForSearch(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// "Broad" → "Prod". A word with capitals of its own ("iPhone") stays as it was picked.
    private static func matchingCase(of surface: String, in meant: String) -> String {
        guard surface.first?.isUppercase == true, !meant.contains(where: \.isUppercase),
              let head = meant.first else { return meant }
        return head.uppercased() + meant.dropFirst()
    }

    // MARK: - Sync

    /// What the peer has not had yet; everything when `cursor` is `nil` or from another
    /// store. `nil` with Privacy Lock on, or when the file cannot be read.
    public func makeDelta(since cursor: YapCorrectionSyncCursor?, isPrivacyLocked: Bool) -> YapCorrectionSyncDelta? {
        guard !isPrivacyLocked else { return nil }
        // Through `change`, so a store that has never been written gets its identifier saved.
        return change { state in
            let known = cursor?.storeID == state.storeID ? cursor?.revision ?? 0 : 0
            let since = known <= state.revision ? known : 0
            return YapCorrectionSyncDelta(
                pairs: state.records.values.filter { $0.revision > since }
                    .sorted { $0.revision < $1.revision }.map(\.pair),
                cursor: YapCorrectionSyncCursor(storeID: state.storeID, revision: state.revision)
            )
        }
    }

    /// Takes a peer's delta in. The later change to a pair stands, whichever side it was
    /// made on and whatever order the deltas come in.
    @discardableResult
    public func merge(
        _ delta: YapCorrectionSyncDelta, isPrivacyLocked: Bool, now: Date = Date()
    ) -> YapCorrectionMergeResult {
        guard !isPrivacyLocked else { return .deferred }
        guard delta.pairs.count <= YapCorrectionSyncDelta.maxPairs else { return .rejected }
        let nowStamp = Self.milliseconds(now)
        let changed = change(now: now) { state -> Int in
            var changed = 0
            for pair in delta.pairs {
                guard pair.updatedAtMilliseconds >= 0,
                      pair.updatedAtMilliseconds <= nowStamp + Self.maxClockLeadMilliseconds,
                      !Self.isExpiredTombstone(pair, now: nowStamp) else { continue }
                if let known = state.records[pair.id]?.pair, !pair.wins(over: known) { continue }
                state.put(pair)
                changed += 1
            }
            return changed
        }
        return changed.map { .merged(changed: $0) } ?? .deferred
    }

    // MARK: - File

    private func livePairs() -> [YapCorrectionPair] {
        guard case .data(let data) = file.read(),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return [] }
        return state.records.values.map(\.pair).filter { !$0.isDeleted }
    }

    /// Reads, changes and saves with every other process kept out. `nil` when it could not
    /// be done; nothing has changed then.
    private func change<T>(now: Date? = nil, _ body: (inout State) -> T) -> T? {
        file.withLock { () -> T? in
            var state: State
            var isNew = false
            switch file.read() {
            case .unreadable:
                return nil
            case .data(let data):
                if let saved = try? JSONDecoder().decode(State.self, from: data) {
                    state = saved
                } else {
                    // Damaged. A new identifier makes every peer send all it has.
                    state = State()
                    isNew = true
                }
            case .missing, .oversized:
                state = State()
                isNew = true
            }
            let before = state.revision
            let result = body(&state)
            guard isNew || state.revision != before else { return result }
            if let now { Self.prune(&state, now: Self.milliseconds(now)) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            guard let data = try? encoder.encode(state), file.write(data) else { return nil }
            return result
        } ?? nil
    }

    private static func prune(_ state: inout State, now: Int64) {
        state.records = state.records.filter { !isExpiredTombstone($0.value.pair, now: now) }
        let excess = state.records.count - maxPairs
        guard excess > 0 else { return }
        // Pairs that are not in use yet go first, then the oldest. Tombstones go last.
        func rank(_ pair: YapCorrectionPair) -> Int { pair.isDeleted ? 2 : pair.isAutoApplied ? 1 : 0 }
        let order = state.records.values.map(\.pair).sorted {
            (rank($0), $0.updatedAtMilliseconds, $0.id) < (rank($1), $1.updatedAtMilliseconds, $1.id)
        }
        for pair in order.prefix(excess) { state.records[pair.id] = nil }
    }

    private static func isExpiredTombstone(_ pair: YapCorrectionPair, now: Int64) -> Bool {
        pair.isDeleted && pair.updatedAtMilliseconds < now - tombstoneLifetimeMilliseconds
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        let value = (date.timeIntervalSince1970 * 1_000).rounded(.down)
        return value.isFinite ? Int64(min(max(0, value), Double(YapCorrectionPair.maxMilliseconds))) : 0
    }

    /// Now, or just after the version it replaces when that came from a clock ahead of ours.
    private static func stamp(_ now: Date, after known: YapCorrectionPair?) -> Int64 {
        max(milliseconds(now), (known?.updatedAtMilliseconds ?? -1) + 1)
    }
}
