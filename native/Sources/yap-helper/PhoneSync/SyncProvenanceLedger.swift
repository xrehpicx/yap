import CryptoKit
import Foundation

// Where everything that came in from another device came from, and the way back.
//
// `ledger.jsonl` is added to: a receipt for each sync that changed something, and a line for each
// decision about it. The words, names and voices themselves are kept apart, one private file per
// sync. After thirty days all of it is gone, the receipt, its decisions and its file, whether it was
// applied, reverted or still held. What was held had not taken effect; if it is offered again after
// that, it is asked about anew.
//
// A paired iPhone is the user's own (`ownDevice`): what it changes is applied, and can be reverted.
// Another person's Mac is not (`otherPeer`): a person or a word it sends waits for the user.

enum SyncTrustTier: String, Codable, Sendable { case ownDevice, otherPeer }

struct SyncPeer: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case iPhone, mac }
    var id: String
    var name: String
    var kind: Kind

    /// Only a device paired with this Mac is the user's own. There is no telling a second Mac of
    /// theirs from somebody else's.
    var trust: SyncTrustTier { kind == .iPhone ? .ownDevice : .otherPeer }
}

struct SyncLedgerItem: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case vocabulary, replacement, snippet, correction, person
        /// Received and kept in history. Listed, never reverted from here.
        case dictation
        /// A photo of a moment. Listed too, and deleted where it is shown.
        case moment

        var isPerson: Bool { self == .person }
        var isRevertible: Bool { self != .dictation && self != .moment }
    }

    enum Change: String, Codable, Sendable { case add, update, remove }

    enum Status: String, Codable, Sendable { case added, needsReview, reverted }

    /// What an agent would do. The user still decides.
    struct Recommendation: Codable, Equatable, Sendable {
        var keep: Bool
        var agent: String
        var at: String
        var reason: String?
    }

    var id: String
    var kind: Kind
    var change: Change
    var status: Status
    /// The entry's identifier on the device it came from, when it has one.
    var sourceId: String? = nil
    /// SHA-256 of what arrived, and of what was here before.
    var sourceHash: String
    var baseHash: String
    var recommendation: Recommendation? = nil
    /// An operation that was to change this and never said it was done, as after a crash. Whether
    /// it did has to be looked up; `status` is from before it.
    var interruptedBy: String? = nil

    // Kept in the sync's own file, and gone once it expires.
    /// The word, the trigger, or the person's name.
    var key: String? = nil
    var before: String? = nil
    var proposed: String? = nil
    /// Where a removed word stood in the list.
    var position: Int? = nil
}

struct SyncReceipt: Codable, Equatable, Identifiable, Sendable {
    enum Direction: String, Codable, Sendable { case inbound, outbound, bidirectional }

    var syncId: String
    var at: Date
    var peer: SyncPeer
    var trust: SyncTrustTier
    /// This Mac.
    var deviceId: String
    var deviceName: String
    var direction: Direction
    var protocolVersion: String
    var receivedItemIds: [String]
    var items: [SyncLedgerItem]
    /// The operations that decided about it, oldest first.
    var operationIds: [String] = []

    var id: String { syncId }

    /// What the whole sync still needs.
    var status: SyncLedgerItem.Status {
        if items.contains(where: { $0.status == .needsReview }) { return .needsReview }
        let revertible = items.filter(\.kind.isRevertible)
        return !revertible.isEmpty && revertible.allSatisfy { $0.status == .reverted } ? .reverted : .added
    }
}

enum SyncLedgerError: LocalizedError, Equatable {
    case notFound(String)
    case baseChanged(item: String, current: String)
    case changedSince(String)
    case expired(String)
    case nothingToDo(String)
    case notApplied(String)
    case notPutBack([String])
    case unreadableVoices
    case unsaved
    case leftovers

    var errorDescription: String? {
        switch self {
        case .notFound(let what): "no \(what)"
        case .baseChanged(let item, let current):
            "\(item) is not what you looked at any more (its hash is \(current)); run show again"
        case .changedSince(let item): "\(item) was changed on this Mac since, so it was left as it is"
        case .expired(let id): "\(id) is older than 30 days and can no longer be taken back"
        case .nothingToDo(let why): why
        case .notApplied(let item): "\(item) could not be saved, so nothing was changed"
        case .notPutBack(let items):
            "it could not be done in full, and \(items.joined(separator: ", ")) could not be put back either; decide about it again"
        case .unreadableVoices: "the Voice IDs on this Mac cannot be read, so nothing was changed"
        case .unsaved: "the sync ledger could not be written"
        case .leftovers: "old copies in Sync History could not be deleted, so it stays closed until they can be"
        }
    }
}

// MARK: - What a sync changes

/// The files a sync writes to. One place reads an item's current value and puts another in, for
/// receipts, for keeping and for reverting alike.
struct SyncLedgerTargets {
    var readConfig: () -> Config
    var writeConfig: (Config) throws -> Void
    var readLearned: () -> LearnedStore
    var writeLearned: (LearnedStore) throws -> Void
    var meetingsRoot: URL

    /// The files themselves, for a command that runs beside the app.
    static func files(
        config: URL = Paths.config, learned: URL = LearnedStore.fileURL, meetingsRoot: URL = MeetingStore.rootDirectory
    ) -> SyncLedgerTargets {
        SyncLedgerTargets(
            readConfig: { Config.load(from: config) }, writeConfig: { $0.save(to: config) },
            readLearned: { LearnedStore.load(from: learned) }, writeLearned: { $0.save(to: learned) },
            meetingsRoot: meetingsRoot)
    }

    private static func encode<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ text: String) -> T? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(type, from: Data(text.utf8))
    }

    /// As it reads once it has been saved, so what a sync proposes and what is later found in the
    /// file can be compared letter for letter.
    static func text(of entry: SpeakerVoiceprintStore.Entry) -> String? {
        encode(entry).flatMap { decode(SpeakerVoiceprintStore.Entry.self, $0) }.flatMap(encode)
    }

    static func text(of entry: LearnedEntry) -> String? {
        (try? JSONEncoder.learned.encode(entry)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The value there is now, or nil when there is none. Throws when the Voice IDs cannot be read,
    /// which is not the same as nobody being in them.
    func current(_ item: SyncLedgerItem) throws -> String? {
        guard let key = item.key else { return nil }
        switch item.kind {
        case .vocabulary: return readConfig().vocabulary.contains(key) ? key : nil
        case .replacement: return readConfig().replacements[key]
        case .snippet: return readConfig().snippets[key]
        case .correction: return readLearned().entry(id: key).flatMap(Self.text(of:))
        case .person: return try person(item).flatMap(Self.text(of:))
        case .dictation, .moment: return nil
        }
    }

    /// Whether `value` is certainly what is there now.
    func holds(_ value: String?, _ item: SyncLedgerItem) -> Bool {
        do { return try current(item) == value } catch { return false }
    }

    /// Everybody with a Voice ID. Throws when that cannot be told.
    @discardableResult
    func readVoices() throws -> [SpeakerVoiceprintStore.Entry] {
        do {
            return try SpeakerVoiceprintStore.loadThrowing(root: meetingsRoot)
        } catch {
            throw SyncLedgerError.unreadableVoices
        }
    }

    /// A person is found by the profile the change is about, or by name when it would be a new one.
    private func person(_ item: SyncLedgerItem) throws -> SpeakerVoiceprintStore.Entry? {
        let entries = try readVoices()
        let known = [item.proposed, item.before].compactMap { $0 }
            .compactMap { Self.decode(SpeakerVoiceprintStore.Entry.self, $0)?.id }
        return entries.first { known.contains($0.id) }
            ?? entries.first { $0.name.caseInsensitiveCompare(item.key ?? "") == .orderedSame }
    }

    /// `item` with the place its entry has in the list now, so it can be put back there.
    func placed(_ item: SyncLedgerItem) -> SyncLedgerItem {
        var item = item
        switch item.kind {
        case .vocabulary: item.position = readConfig().vocabulary.firstIndex { $0 == item.key } ?? item.position
        case .correction: item.position = readLearned().entries.firstIndex { $0.id == item.key } ?? item.position
        case .replacement, .snippet, .person, .dictation, .moment: break
        }
        return item
    }

    /// Puts `value` in, or takes the entry out when it is nil. Not every file says when it could not
    /// be written, so the caller looks at `current` afterwards.
    func set(_ item: SyncLedgerItem, to value: String?) throws {
        guard let key = item.key else { return }
        switch item.kind {
        case .vocabulary:
            var config = readConfig()
            config.vocabulary.removeAll { $0 == key }
            if value != nil {
                config.vocabulary.insert(key, at: min(item.position ?? .max, config.vocabulary.count))
            }
            try writeConfig(config)
        case .replacement:
            var config = readConfig()
            config.replacements[key] = value
            try writeConfig(config)
        case .snippet:
            var config = readConfig()
            config.snippets[key] = value
            try writeConfig(config)
        case .correction:
            var store = readLearned()
            let entry = value.flatMap { try? JSONDecoder.learned.decode(LearnedEntry.self, from: Data($0.utf8)) }
            if let index = store.entries.firstIndex(where: { $0.id == key }) {
                if let entry { store.entries[index] = entry } else { store.entries.remove(at: index) }
            } else if let entry {
                store.entries.insert(entry, at: min(item.position ?? .max, store.entries.count))
            }
            try writeLearned(store)
        case .person:
            try MeetingStore.withSpeakerReviewLock {
                var entries = try SpeakerVoiceprintStore.loadThrowing(root: meetingsRoot)
                let there = try person(item).flatMap { found in entries.firstIndex { $0.id == found.id } }
                // The user's own Voice ID is never changed by a sync, nor by taking one back.
                if let there, entries[there].isSelfProfile { throw SyncLedgerError.changedSince(item.id) }
                if let entry = value.flatMap({ Self.decode(SpeakerVoiceprintStore.Entry.self, $0) }) {
                    if let there { entries[there] = entry } else { entries.append(entry) }
                } else if let there {
                    entries.remove(at: there)
                }
                try SpeakerVoiceprintStore.saveThrowing(entries, root: meetingsRoot)
            }
        case .dictation, .moment: break
        }
    }

    /// Whether this is about the profile of the user of this Mac.
    func isOwnVoice(_ item: SyncLedgerItem) throws -> Bool { try item.kind.isPerson && person(item)?.isSelfProfile == true }

    /// A profile as it was kept, without what these conversations taught. Nil when nothing but a name
    /// is left of it, or it is not a profile.
    static func person(_ text: String?, without sessions: Set<String>, stamp: String) -> String? {
        guard let text, let entry = decode(SpeakerVoiceprintStore.Entry.self, text) else { return nil }
        let isNamedThere = entry.ambientSessionId.map(sessions.contains) == true
        guard entry.hasSamples(from: sessions) || isNamedThere else { return text }
        var left = entry.withoutSamples(from: sessions, stamp: stamp)
        if isNamedThere { left.ambientSessionId = nil }
        return left.isBare ? nil : Self.text(of: left)
    }

    /// The samples a sync brought for a person.
    private func brought(_ item: SyncLedgerItem) -> [SpeakerVoiceprintStore.VoiceSample] {
        let known = Set(item.before.flatMap { Self.decode(SpeakerVoiceprintStore.Entry.self, $0) }?.samples.map(\.id) ?? [])
        return (item.proposed.flatMap { Self.decode(SpeakerVoiceprintStore.Entry.self, $0) }?.samples ?? [])
            .filter { !known.contains($0.id) }
    }

    func hasSamples(of item: SyncLedgerItem) throws -> Bool {
        let brought = Set(brought(item).map(\.id))
        return try person(item)?.samples.contains { brought.contains($0.id) } == true
    }

    /// A profile that has changed since it was offered, with the voice samples of a held person
    /// added. Nil when they do not fit it.
    func addingSamples(of item: SyncLedgerItem) throws -> String? {
        guard var entry = try person(item), CollabRoomSpeakerSync.mergeSamples(brought(item), into: &entry) > 0,
              let saved = SpeakerVoiceprintStore.asSaved([entry]).first
        else { return nil }
        let brought = Set(brought(item).map(\.id))
        return saved.samples.contains { brought.contains($0.id) } ? Self.text(of: saved) : nil
    }

    /// A profile that has been changed since, without the samples a sync brought. Nil when none of
    /// them is left in it.
    func removingSamples(of item: SyncLedgerItem) throws -> String? {
        guard var entry = try person(item), try hasSamples(of: item) else { return nil }
        let brought = Set(brought(item).map(\.id))
        entry.samples.removeAll { brought.contains($0.id) }
        entry.centroid = SpeakerVoiceprintStore.recomputeCentroid(from: entry.samples)
        entry.sampleCount = entry.samples.count
        return Self.text(of: entry)
    }
}

/// Works out what a sync changed by comparing what was here before with what is here after.
enum SyncLedgerDiff {
    /// Identifier and hash of an entry as it arrived, by the name it has here.
    typealias Sources = [String: (id: String, hash: String)]

    private static func item(
        _ kind: SyncLedgerItem.Kind, _ key: String, before: String?, after: String?, position: Int? = nil,
        source: (id: String, hash: String)?
    ) -> SyncLedgerItem {
        SyncLedgerItem(
            id: "\(kind.rawValue)-\(SyncProvenanceLedger.hash(key).prefix(12))", kind: kind,
            change: before == nil ? .add : (after == nil ? .remove : .update), status: .added, sourceId: source?.id,
            sourceHash: source?.hash ?? SyncProvenanceLedger.hash(after), baseHash: SyncProvenanceLedger.hash(before),
            key: key, before: before, proposed: after, position: position)
    }

    static func config(from old: Config, to new: Config, vocabulary: Sources = [:], snippets: Sources = [:]) -> [SyncLedgerItem] {
        var out: [SyncLedgerItem] = []
        for (position, word) in old.vocabulary.enumerated() where !new.vocabulary.contains(word) {
            out.append(item(.vocabulary, word, before: word, after: nil, position: position, source: vocabulary["t:" + word]))
        }
        for word in new.vocabulary where !old.vocabulary.contains(word) {
            out.append(item(.vocabulary, word, before: nil, after: word, source: vocabulary["t:" + word]))
        }
        for key in Set(old.replacements.keys).union(new.replacements.keys).sorted()
        where old.replacements[key] != new.replacements[key] {
            out.append(item(.replacement, key, before: old.replacements[key], after: new.replacements[key], source: vocabulary["r:" + key]))
        }
        for key in Set(old.snippets.keys).union(new.snippets.keys).sorted() where old.snippets[key] != new.snippets[key] {
            out.append(item(.snippet, key, before: old.snippets[key], after: new.snippets[key], source: snippets[key]))
        }
        return out
    }

    static func learned(from old: LearnedStore, to new: LearnedStore, sources: Sources = [:]) -> [SyncLedgerItem] {
        Set(old.entries.map(\.id)).union(new.entries.map(\.id)).sorted().compactMap { id in
            guard old.entry(id: id) != new.entry(id: id) else { return nil }
            return item(
                .correction, id, before: old.entry(id: id).flatMap(SyncLedgerTargets.text(of:)),
                after: new.entry(id: id).flatMap(SyncLedgerTargets.text(of:)),
                position: old.entries.firstIndex { $0.id == id }, source: sources[id])
        }
    }

    static func people(
        from old: [SpeakerVoiceprintStore.Entry], to new: [SpeakerVoiceprintStore.Entry]
    ) -> [SyncLedgerItem] {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let after = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return Set(before.keys).union(after.keys).sorted().compactMap { id in
            guard before[id] != after[id], let entry = after[id] ?? before[id] else { return nil }
            // The same offer made twice has to look the same twice, though a new profile gets a new
            // id and a new date each time.
            let had = Set(before[id]?.samples.map(\.id) ?? [])
            let brought = (after[id]?.samples ?? []).filter { !had.contains($0.id) }
            let offer = ([entry.name.lowercased(), entry.linkedDeviceId ?? "", after[id] == nil ? "removed" : ""]
                + brought.map { $0.embedding.map { String($0) }.joined(separator: ",") }).joined(separator: "|")
            var made = item(
                .person, entry.name, before: before[id].flatMap(SyncLedgerTargets.text(of:)),
                after: after[id].flatMap(SyncLedgerTargets.text(of:)), source: (id, SyncProvenanceLedger.hash(offer)))
            made.id = "person-\(SyncProvenanceLedger.hash(before[id] == nil ? entry.name.lowercased() : id).prefix(12))"
            return made
        }
    }

    static func dictations(_ entries: [HistoryEntry]) -> [SyncLedgerItem] {
        entries.compactMap { entry in
            guard let id = entry.syncId else { return nil }
            return SyncLedgerItem(
                id: "dictation-\(SyncProvenanceLedger.hash(id).prefix(12))", kind: .dictation, change: .add, status: .added,
                sourceId: id, sourceHash: SyncProvenanceLedger.hash(entry.text), baseHash: SyncProvenanceLedger.hash(nil))
        }
    }

    /// A photo that arrived. Its id and nothing about it: a caption or its text may be of a
    /// conversation that is sealed later.
    static func moment(id: String) -> SyncLedgerItem {
        SyncLedgerItem(
            id: "moment-\(SyncProvenanceLedger.hash(id).prefix(12))", kind: .moment, change: .add, status: .added,
            sourceId: id, sourceHash: SyncProvenanceLedger.hash(id), baseHash: SyncProvenanceLedger.hash(nil))
    }
}

// MARK: - Ledger

final class SyncProvenanceLedger: @unchecked Sendable {
    static let revertWindow: TimeInterval = 30 * 24 * 3600
    static let fileName = "ledger.jsonl"
    static let lockName = "ledger.lock"
    private static let maxFileBytes = 64 * 1024 * 1024

    static let defaultDirectory = Paths.support.appendingPathComponent("sync-ledger", isDirectory: true)

    let directory: URL
    private let now: () -> Date

    init(directory: URL = SyncProvenanceLedger.defaultDirectory, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
    }

    /// The ledger that goes with a folder of meetings: the app's own for the real one, and one inside
    /// the folder (hidden, so it is not taken for a meeting) for any other.
    static func forMeetings(_ root: URL) -> SyncProvenanceLedger {
        root.standardizedFileURL == MeetingStore.rootDirectory.standardizedFileURL
            ? SyncProvenanceLedger()
            : SyncProvenanceLedger(directory: root.appendingPathComponent(".sync-ledger", isDirectory: true))
    }

    static func hash(_ text: String?) -> String {
        guard let text else { return "none" }
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Lines

    private struct Line: Codable {
        enum Action: String, Codable { case keep, revert, recommendKeep, recommendRevert }

        struct Decision: Codable {
            var operationId: String
            var syncId: String
            var itemIds: [String]
            var action: Action
            var agent: String?
            var reason: String?
            /// The operation, or the sync itself, that this takes back.
            var undoes: String?
            /// Written before anything is changed, and good for nothing until a `Closing` says the
            /// change was made.
            var isIntent: Bool?
        }

        struct Closing: Codable {
            var operationId: String
            /// False: everything was put back as it was.
            var isDone: Bool
        }

        var version = 1
        var at: Date
        var receipt: SyncReceipt?
        var decision: Decision?
        var closing: Closing?
    }

    /// The part of an item that is not for the ledger itself.
    private struct Content: Codable, Equatable {
        var key: String?
        var before: String?
        var proposed: String?
        var position: Int?
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    private func locked<T>(patience: TimeInterval = 10, _ body: (Int32) throws -> T) throws -> T {
        guard !TestDataGuard.refusesToTouch(directory), let folder = NoFollowFile.openFolder(directory.path, create: true)
        else { throw SyncLedgerError.unsaved }
        defer { close(folder) }
        guard let result = NoFollowFile.withLock(Self.lockName, in: folder, patience: patience, { Result { try body(folder) } })
        else { throw SyncLedgerError.unsaved }
        return try result.get()
    }

    /// Adds `lines` in one write: all of them, or none and an error. Returns how long the ledger was.
    @discardableResult
    private func append(_ lines: [Line], in folder: Int32) throws -> off_t {
        let file = openat(folder, Self.fileName, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw SyncLedgerError.unsaved }
        defer { close(file) }
        fchmod(file, 0o600)
        let size = lseek(file, 0, SEEK_END)
        guard size >= 0 else { throw SyncLedgerError.unsaved }
        var data = Data()
        // A crash may have cut the last line short. What comes now must not become part of it.
        var last = UInt8(0x0A)
        if size > 0, pread(file, &last, 1, size - 1) != 1 { throw SyncLedgerError.unsaved }
        if last != 0x0A { data.append(0x0A) }
        for line in lines { data += try Self.encoder.encode(line) + Data([0x0A]) }
        guard data.withUnsafeBytes({ Darwin.write(file, $0.baseAddress, $0.count) }) == data.count, fsync(file) == 0 else {
            ftruncate(file, size)
            throw SyncLedgerError.unsaved
        }
        return size
    }

    /// Takes back what was appended since the ledger was `size` long.
    private func cutBack(to size: off_t, in folder: Int32) -> Bool {
        let file = openat(folder, Self.fileName, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        return ftruncate(file, size) == 0 && fsync(file) == 0
    }

    private static func contentName(_ syncId: String) -> String { "\(syncId).json" }

    /// Deletes what is kept for no sync of `receipts`: Yap ended between writing it and its line, or
    /// the line is gone or cannot be read. Nothing would ever say that it is too old, or whose voice
    /// is in it. So does what a crash left half written.
    private func removeOrphans(keeping receipts: [SyncReceipt], in folder: Int32) throws {
        guard let names = NoFollowFile.names(in: folder) else { throw SyncLedgerError.leftovers }
        let kept = Set(receipts.map { Self.contentName($0.syncId) })
        var isDone = true
        for name in names where !kept.contains(name) && Self.isContent(name) {
            if !NoFollowFile.remove(name, in: folder) { isDone = false }
        }
        guard isDone else { throw SyncLedgerError.leftovers }
    }

    /// Named by `contentName`, or by `NoFollowFile` while it is written. The caller has the lock, so
    /// nobody is writing one now.
    private static func isContent(_ name: String) -> Bool {
        (name.hasPrefix("sync-") && name.hasSuffix(".json")) || (name.hasPrefix(".sync-") && name.hasSuffix(".json.tmp"))
    }

    private func content(of syncId: String, in folder: Int32) -> [String: Content] {
        guard case .data(let data) = NoFollowFile.read(Self.contentName(syncId), in: folder, maxBytes: Self.maxFileBytes)
        else { return [:] }
        return (try? Self.decoder.decode([String: Content].self, from: data)) ?? [:]
    }

    /// Every sync as the lines so far leave it, oldest first.
    private func replay(in folder: Int32) throws -> [SyncReceipt] {
        let data: Data
        switch NoFollowFile.read(Self.fileName, in: folder, maxBytes: Self.maxFileBytes) {
        case .data(let found): data = found
        case .missing: return []
        case .refused, .failed: throw SyncLedgerError.unsaved
        }
        var receipts: [SyncReceipt] = []
        var index: [String: Int] = [:]
        var intents: [String: [(at: Date, decision: Line.Decision)]] = [:]
        /// The operations that were begun on an item and not finished, by sync and item.
        var unfinished: [[String]: [String]] = [:]

        func settle(_ decision: Line.Decision, at date: Date) {
            guard let at = index[decision.syncId] else { return }
            if receipts[at].operationIds.last != decision.operationId { receipts[at].operationIds.append(decision.operationId) }
            for i in receipts[at].items.indices where decision.itemIds.contains(receipts[at].items[i].id) {
                switch decision.action {
                case .keep, .revert:
                    receipts[at].items[i].status = decision.action == .keep ? .added : .reverted
                    receipts[at].items[i].recommendation = nil
                    receipts[at].items[i].interruptedBy = nil
                    unfinished[[decision.syncId, receipts[at].items[i].id]] = nil
                case .recommendKeep, .recommendRevert:
                    receipts[at].items[i].recommendation = .init(
                        keep: decision.action == .recommendKeep, agent: decision.agent ?? "agent",
                        at: ISO8601DateFormatter().string(from: date), reason: decision.reason)
                }
            }
        }
        /// Marks what an intent is about as being changed by it, or no longer. One that was put back
        /// says nothing about an earlier one that was cut short: that still has to be looked up.
        func mark(_ decision: Line.Decision, _ isOpen: Bool) {
            guard decision.action == .keep || decision.action == .revert, let at = index[decision.syncId] else { return }
            for i in receipts[at].items.indices where decision.itemIds.contains(receipts[at].items[i].id) {
                var open = unfinished[[decision.syncId, receipts[at].items[i].id]] ?? []
                open.removeAll { $0 == decision.operationId }
                if isOpen { open.append(decision.operationId) }
                unfinished[[decision.syncId, receipts[at].items[i].id]] = open
                receipts[at].items[i].interruptedBy = open.last
            }
        }

        for raw in data.split(separator: 0x0A) {
            // A line a crash cut short is not a decision.
            guard let line = try? Self.decoder.decode(Line.self, from: Data(raw)) else { continue }
            if let receipt = line.receipt, index[receipt.syncId] == nil {
                index[receipt.syncId] = receipts.count
                receipts.append(receipt)
            } else if let decision = line.decision {
                if decision.isIntent == true {
                    intents[decision.operationId, default: []].append((line.at, decision))
                    mark(decision, true)
                } else {
                    settle(decision, at: line.at)
                }
            } else if let closing = line.closing, let decisions = intents.removeValue(forKey: closing.operationId) {
                for (at, decision) in decisions {
                    if closing.isDone { settle(decision, at: at) } else { mark(decision, false) }
                }
            }
        }
        return receipts
    }

    private func isExpired(_ receipt: SyncReceipt) -> Bool {
        now().timeIntervalSince(receipt.at) > Self.revertWindow
    }

    /// The syncs of the last thirty days, oldest first. Older ones are taken out of the ledger on
    /// the way, with what is kept for no sync at all.
    ///
    /// Throws while any such copy cannot be deleted: the ledger is not used on top of private things
    /// nobody knows are there. Every use tries again.
    private func recent(in folder: Int32) throws -> [SyncReceipt] {
        let all = try replay(in: folder), recent = all.filter { !isExpired($0) }
        // When this fails, a copy it did not get to is kept for none of `recent`, and is told of below.
        // Lines alone that stay have nothing in them of what was synced, and are not returned.
        if recent.count != all.count { try? drop(Set(all.filter(isExpired).map(\.syncId)), in: folder) }
        try removeOrphans(keeping: recent, in: folder)
        return recent
    }

    /// Writes the ledger again without these syncs, and deletes what was kept for them.
    private func drop(_ syncIds: Set<String>, in folder: Int32) throws {
        guard case .data(let data) = NoFollowFile.read(Self.fileName, in: folder, maxBytes: Self.maxFileBytes) else { throw SyncLedgerError.unsaved }
        var kept = Data(), operations = Set<String>()
        for raw in data.split(separator: 0x0A) {
            // One that a crash cut short says nothing, and goes too.
            guard let line = try? Self.decoder.decode(Line.self, from: Data(raw)) else { continue }
            if let id = line.receipt?.syncId ?? line.decision?.syncId, syncIds.contains(id) {
                if let operation = line.decision?.operationId { operations.insert(operation) }
                continue
            }
            if let closing = line.closing, operations.contains(closing.operationId) { continue }
            kept += Data(raw) + Data([0x0A])
        }
        // What was in them first: without its line, nothing would say that a file is too old.
        for id in syncIds where !NoFollowFile.remove(Self.contentName(id), in: folder) { throw SyncLedgerError.unsaved }
        guard NoFollowFile.replace(Self.fileName, in: folder, with: kept) else { throw SyncLedgerError.unsaved }
    }

    /// Takes what these conversations taught out of the voices kept for taking a change back: they
    /// are sealed, and this is not. `stamp` is the date the profiles themselves were given for it.
    func forgetVoices(of sessions: Set<String>, stamp: String) throws {
        guard !sessions.isEmpty, FileManager.default.fileExists(atPath: directory.path) else { return }
        try locked { folder in
            // One copy that cannot be deleted is no reason to leave voices in the others.
            let cleaning = Result { try removeExpired(in: folder) }
            for receipt in try replay(in: folder) where !isExpired(receipt) && receipt.items.contains(where: \.kind.isPerson) {
                let before = content(of: receipt.syncId, in: folder)
                var after = before
                for item in receipt.items where item.kind.isPerson {
                    guard var part = after[item.id] else { continue }
                    part.before = SyncLedgerTargets.person(part.before, without: sessions, stamp: stamp)
                    part.proposed = SyncLedgerTargets.person(part.proposed, without: sessions, stamp: stamp)
                    // Not even who it was about.
                    after[item.id] = part.before == nil && part.proposed == nil ? nil : part
                }
                guard after != before else { continue }
                guard NoFollowFile.replace(Self.contentName(receipt.syncId), in: folder, with: try Self.encoder.encode(after))
                else { throw SyncLedgerError.unsaved }
            }
            try cleaning.get()
        }
    }

    private func filled(_ receipt: SyncReceipt, in folder: Int32) -> SyncReceipt {
        let content = content(of: receipt.syncId, in: folder)
        var out = receipt
        for i in out.items.indices {
            guard let part = content[out.items[i].id] else { continue }
            out.items[i].key = part.key
            out.items[i].before = part.before
            out.items[i].proposed = part.proposed
            out.items[i].position = part.position
        }
        return out
    }

    // MARK: Recording

    /// Writes a receipt for what a peer sent. Returns nil when there is nothing to write: a sync
    /// that changed nothing is not news, and neither is a held change that was offered before.
    ///
    /// Call it before the change is made, and do not make the change when it throws: what has no
    /// receipt cannot be taken back. It throws before anything is written while an old copy cannot be
    /// deleted.
    ///
    /// - Parameters:
    ///   - accepted: the user picked these items by hand. Without it, people and words from another
    ///     person's Mac are held.
    ///   - patience: how long to wait for another process that is using the ledger.
    ///   - applying: makes the change, once the receipt is written. Also called when there is nothing
    ///     to write one for. When it throws, the receipt goes too.
    @discardableResult
    func record(
        peer: SyncPeer, items: [SyncLedgerItem], direction: SyncReceipt.Direction = .inbound,
        protocolVersion: String, accepted: Bool = false, receivedItemIds: [String]? = nil,
        deviceId: String = PhoneSyncNetwork.macID, deviceName: String = PhoneSyncNetwork.macName,
        patience: TimeInterval = 10, applying: () throws -> Void = {}
    ) throws -> SyncReceipt? {
        guard !items.isEmpty else {
            try applying()
            return nil
        }
        return try locked(patience: patience) { folder in
            let held = peer.trust == .otherPeer && !accepted
            var fresh = items
            let known = try recent(in: folder)
            if held {
                let offered = Set(known.filter { $0.peer.id == peer.id }.flatMap(\.items).map { "\($0.id)|\($0.sourceHash)" })
                fresh.removeAll { offered.contains("\($0.id)|\($0.sourceHash)") }
                for i in fresh.indices { fresh[i].status = .needsReview }
            }
            guard !fresh.isEmpty else {
                try applying()
                return nil
            }

            let receipt = SyncReceipt(
                syncId: "sync-\(UUID().uuidString.lowercased())", at: now(), peer: peer, trust: peer.trust,
                deviceId: deviceId, deviceName: deviceName, direction: direction, protocolVersion: protocolVersion,
                receivedItemIds: receivedItemIds ?? fresh.map { $0.sourceId ?? $0.id }, items: fresh)
            let content = Dictionary(fresh.filter { $0.key != nil }.map {
                ($0.id, Content(key: $0.key, before: $0.before, proposed: $0.proposed, position: $0.position))
            }, uniquingKeysWith: { a, _ in a })
            if !content.isEmpty {
                guard NoFollowFile.replace(Self.contentName(receipt.syncId), in: folder, with: try Self.encoder.encode(content))
                else { throw SyncLedgerError.unsaved }
            }
            var bare = receipt
            for i in bare.items.indices {
                (bare.items[i].key, bare.items[i].before) = (nil, nil)
                (bare.items[i].proposed, bare.items[i].position) = (nil, nil)
            }
            var size: off_t?
            do {
                size = try append([Line(at: receipt.at, receipt: bare)], in: folder)
                try applying()
            } catch {
                // Nothing was changed, so nothing is told. A receipt that stays all the same keeps
                // its content, and can be reverted.
                if size.map({ cutBack(to: $0, in: folder) }) ?? true {
                    _ = NoFollowFile.remove(Self.contentName(receipt.syncId), in: folder)
                }
                throw error
            }
            return receipt
        }
    }

    /// Deletes everything about syncs older than thirty days. Also done whenever the ledger is
    /// written or read.
    ///
    /// - Returns: false when something is left. It is then tried again at the next sync, whenever
    ///   Sync History is opened, and every few hours.
    @discardableResult
    func removeExpiredContent() -> Bool {
        do {
            try requireNoLeftovers()
            return true
        } catch {
            Log.info("sync history: old copies are still to be deleted (\(error.localizedDescription))")
            return false
        }
    }

    /// The same, for a caller that must not go on while something is left.
    func requireNoLeftovers() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try locked { try removeExpired(in: $0) }
    }

    private func removeExpired(in folder: Int32) throws { _ = try recent(in: folder) }

    // MARK: Reading

    /// Every sync of the last thirty days that changed something, newest first.
    func history() throws -> [SyncReceipt] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try locked { folder in try recent(in: folder).reversed().map { filled($0, in: folder) } }
    }

    func show(_ syncId: String) throws -> SyncReceipt {
        guard FileManager.default.fileExists(atPath: directory.path) else { throw SyncLedgerError.notFound("sync \"\(syncId)\"") }
        let found = try locked { folder in
            let all = try replay(in: folder)
            // Said while there is still something to say it by.
            let isGone = all.contains { $0.syncId == syncId && isExpired($0) }
            let recent = try recent(in: folder)
            if isGone { throw SyncLedgerError.expired(syncId) }
            return recent.reversed().map { filled($0, in: folder) }
        }
        if let exact = found.first(where: { $0.syncId == syncId }) { return exact }
        let matches = found.filter { !syncId.isEmpty && ($0.syncId.hasPrefix(syncId) || $0.syncId.hasPrefix("sync-" + syncId)) }
        guard matches.count == 1 else { throw SyncLedgerError.notFound("sync \"\(syncId)\"") }
        return matches[0]
    }

    // MARK: Deciding

    struct Outcome: Codable, Equatable, Sendable {
        var operationId: String
        var syncId: String
        /// Items this changed on this Mac.
        var applied: [String] = []
        /// People an agent has an opinion on. They wait for the user as before.
        var awaitingUser: [String] = []
        /// Items left alone, and why.
        var skipped: [String: String] = [:]
        var receipt: SyncReceipt
    }

    /// Keeps held items, or brings back reverted ones.
    ///
    /// - Parameter applyingProfiles: false leaves people alone, and says so: their voices are taken
    ///   only when the user asked for just that.
    @discardableResult
    func keep(
        _ syncId: String, items: [String]?, by agent: String? = nil, expectedBase: String? = nil, reason: String? = nil,
        applyingProfiles: Bool = true, targets: SyncLedgerTargets
    ) throws -> Outcome {
        try decide(
            syncId, items: items, keep: true, agent: agent, expectedBase: expectedBase, reason: reason,
            applyingProfiles: applyingProfiles, targets: targets)
    }

    /// Turns held items down, or takes applied ones back to what was there before.
    ///
    /// - Parameter overwritingEdits: also what was changed on this Mac since the sync, which is
    ///   otherwise left as it is. Only for a user who was asked: never for an agent.
    @discardableResult
    func revert(
        _ syncId: String, items: [String]?, by agent: String? = nil, expectedBase: String? = nil, reason: String? = nil,
        overwritingEdits: Bool = false, targets: SyncLedgerTargets
    ) throws -> Outcome {
        try decide(
            syncId, items: items, keep: false, agent: agent, expectedBase: expectedBase, reason: reason,
            applyingProfiles: true, overwritingEdits: overwritingEdits && agent == nil, targets: targets)
    }

    /// Whether what a sync brought can still be taken back.
    func canRevert(_ receipt: SyncReceipt) -> Bool { !isExpired(receipt) }

    /// The applied items of `receipt` that were changed on this Mac since: what has to be asked
    /// about before they are taken back. The user's own voice is not among them, and is never
    /// taken back at all.
    func editedSince(_ receipt: SyncReceipt, targets: SyncLedgerTargets) -> Set<String> {
        Set(receipt.items.filter { item in
            guard item.kind.isRevertible, item.status == .added, (try? targets.isOwnVoice(item)) == false else { return false }
            do {
                _ = try change(item, keep: false, isExpired: isExpired(receipt), targets: targets)
                return false
            } catch SyncLedgerError.changedSince {
                return true
            } catch {
                return false
            }
        }.map(\.id))
    }

    private func decide(
        _ syncId: String, items: [String]?, keep: Bool, agent: String?, expectedBase: String?, reason: String?,
        applyingProfiles: Bool, overwritingEdits: Bool = false, targets: SyncLedgerTargets
    ) throws -> Outcome {
        let id = try show(syncId).syncId
        return try locked { folder in
            guard let bare = try replay(in: folder).first(where: { $0.syncId == id }) else {
                throw SyncLedgerError.notFound("sync \"\(syncId)\"")
            }
            let receipt = filled(bare, in: folder)
            let known = Set(receipt.items.map(\.id))
            if let missing = items?.first(where: { !known.contains($0) }) {
                throw SyncLedgerError.notFound("item \"\(missing)\" in \(id)")
            }
            let picked = receipt.items.filter { item in
                items?.contains(item.id) ?? (item.kind.isRevertible && !isSettled(item, keep: keep))
            }
            guard !picked.isEmpty else { throw SyncLedgerError.nothingToDo("nothing in \(id) is left to \(keep ? "keep" : "revert")") }
            // Nothing is decided about a person, not even noted or turned down, while nobody can tell
            // who is in the Voice IDs.
            if picked.contains(where: \.kind.isPerson) { try targets.readVoices() }
            if let expectedBase {
                // Checked for all of them before anything is touched.
                for item in picked {
                    let current = Self.hash(try targets.current(item))
                    guard current == expectedBase else { throw SyncLedgerError.baseChanged(item: item.id, current: current) }
                }
            }

            let operationId = "syncop-\(UUID().uuidString.prefix(12).lowercased())"
            var outcome = Outcome(operationId: operationId, syncId: id, receipt: receipt)
            var changes: [Change] = []
            for item in picked {
                if !item.kind.isRevertible {
                    outcome.skipped[item.id] = item.kind == .moment
                            ? "a photo is deleted where it is shown"
                            : "a dictation is kept in history, and is deleted there"
                } else if isSettled(item, keep: keep) {
                    outcome.skipped[item.id] = keep ? "already kept" : "already reverted"
                } else if agent != nil, item.kind.isPerson {
                    outcome.awaitingUser.append(item.id)
                } else if item.kind.isPerson, !applyingProfiles {
                    outcome.skipped[item.id] = "a person's voice is taken only with --apply-profiles"
                } else {
                    do {
                        if let change = try change(
                            item, keep: keep, isExpired: isExpired(receipt), overwritingEdits: overwritingEdits, targets: targets) {
                            changes.append(change)
                        }
                        outcome.applied.append(item.id)
                    } catch SyncLedgerError.unreadableVoices {
                        throw SyncLedgerError.unreadableVoices
                    } catch {
                        outcome.skipped[item.id] = error.localizedDescription
                    }
                }
            }
            let actions: [([String], Line.Action)] = [
                (outcome.applied, keep ? .keep : .revert), (outcome.awaitingUser, keep ? .recommendKeep : .recommendRevert),
            ].filter { !$0.0.isEmpty }
            guard !actions.isEmpty else { return outcome }

            // What is going to be done, then the doing, then that it was done. Whenever this stops,
            // the ledger tells of every change that may have been made, and of none as made that was not.
            try append(actions.map { ids, action in
                Line(at: now(), decision: .init(
                    operationId: operationId, syncId: id, itemIds: ids, action: action, agent: agent, reason: reason,
                    undoes: action == .revert ? receipt.operationIds.last ?? id : nil, isIntent: true))
            }, in: folder)
            var begun: [Change] = []
            do {
                for var change in changes {
                    guard try targets.current(change.item) == change.from else { throw SyncLedgerError.changedSince(change.item.id) }
                    let wanted = change.item
                    change.item = targets.placed(change.item)
                    begun.append(change)
                    try targets.set(wanted, to: change.to)
                    guard try targets.current(wanted) == change.to else { throw SyncLedgerError.notApplied(wanted.id) }
                }
                try append([Line(at: now(), closing: .init(operationId: operationId, isDone: true))], in: folder)
            } catch {
                for change in begun.reversed() where !targets.holds(change.from, change.item) {
                    try? targets.set(change.item, to: change.from)
                }
                let stuck = begun.filter { !targets.holds($0.from, $0.item) }.map(\.item.id)
                // The intent is then left open, and those items are shown as interrupted.
                guard stuck.isEmpty else { throw SyncLedgerError.notPutBack(stuck) }
                _ = try? append([Line(at: now(), closing: .init(operationId: operationId, isDone: false))], in: folder)
                throw error
            }
            if let after = try replay(in: folder).first(where: { $0.syncId == id }) {
                outcome.receipt = filled(after, in: folder)
            }
            return outcome
        }
    }

    private struct Change {
        var item: SyncLedgerItem
        var from: String?
        var to: String?
    }

    /// Whether it already is what is asked for, as far as the ledger can tell.
    private func isSettled(_ item: SyncLedgerItem, keep: Bool) -> Bool {
        item.interruptedBy == nil && item.status == (keep ? .added : .reverted)
    }

    /// What has to be written for `item`, or nil when it is that way already. Changes nothing.
    /// Throws rather than overwrite something the user changed since.
    private func change(
        _ item: SyncLedgerItem, keep: Bool, isExpired: Bool, overwritingEdits: Bool = false, targets: SyncLedgerTargets
    ) throws -> Change? {
        let isHeld = item.status == .needsReview
        // Turning down something that never took effect changes nothing here.
        if !keep, isHeld, item.interruptedBy == nil { return nil }
        guard item.key != nil, !isExpired || isHeld else { throw SyncLedgerError.expired(item.id) }
        let (from, to) = keep ? (item.before, item.proposed) : (item.proposed, item.before)
        let current = try targets.current(item)
        if current == to { return nil }
        // The user's own Voice ID, also when it became that only since.
        guard try !targets.isOwnVoice(item) else { throw SyncLedgerError.changedSince(item.id) }
        if current == from { return Change(item: item, from: current, to: to) }
        // A profile gathers samples all the time. Only the ones this sync brought are its business.
        if item.kind.isPerson, current != nil {
            if let changed = try keep ? targets.addingSamples(of: item) : targets.removingSamples(of: item) {
                return Change(item: item, from: current, to: changed)
            }
            if item.interruptedBy != nil, try targets.hasSamples(of: item) == keep { return nil }
        }
        // Held, and the user has made something else of it since: turning it down leaves that alone.
        if !keep, isHeld { return nil }
        if overwritingEdits, !keep { return Change(item: item, from: current, to: to) }
        throw SyncLedgerError.changedSince(item.id)
    }
}
