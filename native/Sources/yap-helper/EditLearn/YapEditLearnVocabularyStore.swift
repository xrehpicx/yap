import Foundation

// The corrections that were seen, and the ones that were confirmed.
//
// This file is the same in `ios/YapCore/Sources/YapCore/EditLearn` and in
// `native/Sources/yap-helper/EditLearn`. Change both: a test compares them.

/// A correction and how often it was made.
public struct YapEditLearnEntry: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// How often a plausible correction has to be made. One of high confidence counts at once.
    public static let confirmations = 2
    static let maximumSightings = 1_000

    public let heard: String
    public let meant: String
    public internal(set) var sightings: Int
    public internal(set) var isConfirmed: Bool
    /// All of `heard` is ordinary English: `meant` is a word to listen for, and `heard` is never
    /// replaced by itself.
    public internal(set) var isHeardCommon: Bool
    /// Seconds since 1970.
    public internal(set) var lastSeen: Int64

    /// Whether `heard` may be replaced by `meant` wherever it stands.
    public var isReplacement: Bool { isConfirmed && !isHeardCommon }

    public var description: String { "YapEditLearnEntry(sightings: \(sightings), confirmed: \(isConfirmed))" }
    public var debugDescription: String { description }

    private enum CodingKeys: String, CodingKey {
        case heard = "h", meant = "m", sightings = "n", isConfirmed = "c", isHeardCommon = "e", lastSeen = "t"
    }

    init(_ correction: YapEditCorrection, now: Int64) {
        heard = correction.heard
        meant = correction.meant
        sightings = 0
        isConfirmed = false
        isHeardCommon = correction.isHeardCommon
        lastSeen = now
    }

    /// Looked at as closely as a new one: the file may have been changed.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        heard = try c.decode(String.self, forKey: .heard)
        meant = try c.decode(String.self, forKey: .meant)
        sightings = try c.decode(Int.self, forKey: .sightings)
        isConfirmed = try c.decode(Bool.self, forKey: .isConfirmed)
        isHeardCommon = try c.decode(Bool.self, forKey: .isHeardCommon)
        lastSeen = try c.decode(Int64.self, forKey: .lastSeen)
        guard YapEditToLearnEngine.isAcceptable(heard: heard, meant: meant), heard == heard.lowercased(),
              (1...Self.maximumSightings).contains(sightings), lastSeen >= 0 else {
            throw DecodingError.dataCorruptedError(forKey: .heard, in: c, debugDescription: "Not a usable correction")
        }
    }

    mutating func see(_ correction: YapEditCorrection, now: Int64) {
        sightings = min(sightings + 1, Self.maximumSightings)
        isHeardCommon = isHeardCommon || correction.isHeardCommon
        isConfirmed = isConfirmed || correction.confidence == .high || sightings >= Self.confirmations
        lastSeen = max(lastSeen, now)
    }
}

/// What was learned from edits, for the app, the keyboard and the Mac app, each with a file of
/// its own. It only grows: a confirmed word is never dropped to make room, and nothing but
/// `forget` takes one away.
public final class YapEditLearnVocabularyStore: Sendable {
    static let fileName = "yap.edit-learn.v1.json"
    static let maximumEntries = 1_000
    static let maximumBytes = 1_024 * 1_024
    /// How long a correction that was made once is remembered.
    static let pendingLifetime: Int64 = 60 * 86_400
    private static let version = 1

    private struct State: Codable, Equatable {
        var version = YapEditLearnVocabularyStore.version
        var entries: [YapEditLearnEntry] = []

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(Int.self, forKey: .version)
            guard version == YapEditLearnVocabularyStore.version else { return }
            // One that makes no sense is left out; the rest are kept. No more are read than are
            // ever written.
            var list = try c.nestedUnkeyedContainer(forKey: .entries), count = 0
            while !list.isAtEnd, count < YapEditLearnVocabularyStore.maximumEntries {
                if let entry = try list.decode(Lossy.self).entry { entries.append(entry) }
                count += 1
            }
        }
    }

    private struct Lossy: Decodable {
        let entry: YapEditLearnEntry?
        init(from decoder: Decoder) throws { entry = try? YapEditLearnEntry(from: decoder) }
    }

    private let file: YapEditLearnFile

    /// - Parameter directory: the App Group container on iOS, Application Support on the Mac.
    public convenience init(directory: URL) { self.init(directory: directory, lockTimeout: 0.5) }

    init(directory: URL, lockTimeout: TimeInterval) {
        file = YapEditLearnFile(
            directory: directory, name: Self.fileName, maximumBytes: Self.maximumBytes, lockTimeout: lockTimeout
        )
    }

    // MARK: Learning

    /// Notes some corrections. Returns the ones this confirmed.
    ///
    /// - Parameter gate: asked before anything is done, and again once the lock is held, because
    ///   Privacy Lock may have been switched on while this waited.
    @discardableResult
    public func record(
        _ corrections: [YapEditCorrection], gate: @autoclosure () -> YapEditLearnGate, now: Date = Date()
    ) throws -> [YapEditLearnEntry] {
        guard gate().isOpen, !corrections.isEmpty else { return [] }
        let now = Self.seconds(now)
        return try file.withLock(creating: true) { folder in
            guard gate().isOpen else { return [] }
            let before = try load(folder)
            var state = before, confirmed: [YapEditLearnEntry] = []
            state.entries.removeAll { !$0.isConfirmed && $0.lastSeen < now - Self.pendingLifetime }
            for correction in corrections.prefix(YapEditToLearnEngine.maximumCorrections) {
                guard YapEditToLearnEngine.isAcceptable(heard: correction.heard, meant: correction.meant),
                      let index = Self.place(for: correction, in: &state.entries, now: now) else { continue }
                let wasConfirmed = state.entries[index].isConfirmed
                state.entries[index].see(correction, now: now)
                if !wasConfirmed, state.entries[index].isConfirmed { confirmed.append(state.entries[index]) }
            }
            if state != before { try save(state, in: folder) }
            return confirmed
        } ?? []
    }

    /// `nil` when every place is taken by a confirmed word.
    private static func place(
        for correction: YapEditCorrection, in entries: inout [YapEditLearnEntry], now: Int64
    ) -> Int? {
        if let known = entries.firstIndex(where: { $0.heard == correction.heard && $0.meant == correction.meant }) {
            return known
        }
        if entries.count >= maximumEntries {
            guard let oldest = entries.indices.filter({ !entries[$0].isConfirmed })
                .min(by: { entries[$0].lastSeen < entries[$1].lastSeen }) else { return nil }
            entries.remove(at: oldest)
        }
        entries.append(YapEditLearnEntry(correction, now: now))
        return entries.count - 1
    }

    // MARK: Using

    /// The confirmed corrections, one for each `heard`: the one made most often, then last.
    /// Empty while anything is locked.
    public func confirmed(gate: @autoclosure () -> YapEditLearnGate) throws -> [YapEditLearnEntry] {
        guard gate().isOpen else { return [] }
        let entries = try file.withLock(creating: false) { try load($0).entries } ?? []
        guard gate().isOpen else { return [] }
        var best: [String: YapEditLearnEntry] = [:]
        for entry in entries where entry.isConfirmed {
            if let rival = best[entry.heard],
               (rival.sightings, rival.lastSeen, rival.meant) >= (entry.sightings, entry.lastSeen, entry.meant) { continue }
            best[entry.heard] = entry
        }
        return best.values.sorted { ($1.lastSeen, $0.heard) < ($0.lastSeen, $1.heard) }
    }

    /// The words to listen for, the latest first. Empty while anything is locked.
    public func vocabulary(gate: @autoclosure () -> YapEditLearnGate) throws -> [String] {
        var seen = Set<String>()
        return try confirmed(gate: gate()).map(\.meant).filter { seen.insert($0).inserted }
    }

    // MARK: Forgetting

    /// Works while locked: it only takes words away. Returns whether there was one.
    @discardableResult
    public func forget(heard: String, meant: String) throws -> Bool {
        try file.withLock(creating: false) { folder in
            var state = try load(folder)
            let count = state.entries.count
            state.entries.removeAll { $0.heard == heard.lowercased() && $0.meant == meant }
            guard state.entries.count < count else { return false }
            try save(state, in: folder)
            return true
        } ?? false
    }

    public func forgetAll() throws {
        _ = try file.withLock(creating: false) { folder in
            try save(State(), in: folder)
            try folder.removeSetAside()
        }
    }

    // MARK: The file

    private func load(_ folder: YapEditLearnFile.Folder) throws -> State {
        let data: Data?
        do { data = try folder.read() } catch YapEditLearnStorageError.tooLarge {
            // Yap writes none that large.
            try folder.setAside()
            return State()
        }
        guard let data else { return State() }
        guard let state = try? JSONDecoder().decode(State.self, from: data) else {
            try folder.setAside()
            return State()
        }
        guard state.version == Self.version else { throw YapEditLearnStorageError.tooNew }
        return state
    }

    private func save(_ state: State, in folder: YapEditLearnFile.Folder) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state) else { throw YapEditLearnStorageError.unavailable }
        try folder.write(data)
    }

    private static func seconds(_ date: Date) -> Int64 {
        let value = date.timeIntervalSince1970
        // The end of the year 9999.
        return value.isFinite ? Int64(min(max(0, value), 253_402_300_799)) : 0
    }
}
