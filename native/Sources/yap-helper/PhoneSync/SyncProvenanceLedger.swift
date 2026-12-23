import CryptoKit
import Foundation

// Where everything that came in from another device came from, and the way back.
//
// `ledger.jsonl` is only ever added to: a receipt for each sync that changed something, and a line
// for each decision about it. The words, names and voices themselves are kept apart, one private
// file per sync, for as long as they are needed: until a held change is decided, and thirty days
// for taking an applied one back. After that the ledger still says what happened, by hash.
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

        var isPerson: Bool { self == .person }
        var isRevertible: Bool { self != .dictation }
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
    case unsaved

    var errorDescription: String? {
        switch self {
        case .notFound(let what): "no \(what)"
        case .baseChanged(let item, let current):
            "\(item) is not what you looked at any more (its hash is \(current)); run show again"
        case .changedSince(let item): "\(item) was changed on this Mac since, so it was left as it is"
        case .expired(let id): "\(id) is older than 30 days and can no longer be taken back"
        case .nothingToDo(let why): why
        case .unsaved: "the sync ledger could not be written"
        }
    }
}

// MARK: - What a sync changes

/// The files a sync writes to. One place reads an item's current value and puts another in, for
/// receipts, for keeping and for reverting alike.
struct SyncLedgerTargets {
    var readConfig: () -> Config
    var writeConfig: (Config) -> Void
    var readLearned: () -> LearnedStore
    var writeLearned: (LearnedStore) -> Void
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

    /// The value there is now, or nil when there is none.
    func current(_ item: SyncLedgerItem) -> String? {
        guard let key = item.key else { return nil }
        switch item.kind {
        case .vocabulary: return readConfig().vocabulary.contains(key) ? key : nil
        case .replacement: return readConfig().replacements[key]
        case .snippet: return readConfig().snippets[key]
        case .correction: return readLearned().entry(id: key).flatMap(Self.text(of:))
        case .person: return person(item).flatMap(Self.text(of:))
        case .dictation: return nil
        }
    }

    /// A person is found by the profile the change is about, or by name when it would be a new one.
    private func person(_ item: SyncLedgerItem) -> SpeakerVoiceprintStore.Entry? {
        let entries = SpeakerVoiceprintStore.load(root: meetingsRoot)
        let known = [item.proposed, item.before].compactMap { $0 }
            .compactMap { Self.decode(SpeakerVoiceprintStore.Entry.self, $0)?.id }
        return entries.first { known.contains($0.id) }
            ?? entries.first { $0.name.caseInsensitiveCompare(item.key ?? "") == .orderedSame }
    }

    /// Puts `value` in, or takes the entry out when it is nil.
    func set(_ item: SyncLedgerItem, to value: String?) {
        guard let key = item.key else { return }
        switch item.kind {
        case .vocabulary:
            var config = readConfig()
            config.vocabulary.removeAll { $0 == key }
            if value != nil {
                config.vocabulary.insert(key, at: min(item.position ?? .max, config.vocabulary.count))
            }
            writeConfig(config)
        case .replacement:
            var config = readConfig()
            config.replacements[key] = value
            writeConfig(config)
        case .snippet:
            var config = readConfig()
            config.snippets[key] = value
            writeConfig(config)
        case .correction:
            var store = readLearned()
            let entry = value.flatMap { try? JSONDecoder.learned.decode(LearnedEntry.self, from: Data($0.utf8)) }
            if let index = store.entries.firstIndex(where: { $0.id == key }) {
                if let entry { store.entries[index] = entry } else { store.entries.remove(at: index) }
            } else if let entry {
                store.entries.insert(entry, at: min(item.position ?? .max, store.entries.count))
            }
            writeLearned(store)
        case .person:
            MeetingStore.withSpeakerReviewLock {
                var entries = SpeakerVoiceprintStore.load(root: meetingsRoot)
                let there = person(item).flatMap { found in entries.firstIndex { $0.id == found.id } }
                // The user's own Voice ID is never changed by a sync, nor by taking one back.
                if let there, entries[there].isSelfProfile { return }
                if let entry = value.flatMap({ Self.decode(SpeakerVoiceprintStore.Entry.self, $0) }) {
                    if let there { entries[there] = entry } else { entries.append(entry) }
                } else if let there {
                    entries.remove(at: there)
                }
                SpeakerVoiceprintStore.save(entries, root: meetingsRoot)
            }
        case .dictation: break
        }
    }

    /// Adds the voice samples of a held person to a profile that has changed since it was offered.
    /// Returns false when they do not fit it.
    func addSamples(of item: SyncLedgerItem) -> Bool {
        guard let proposed = item.proposed.flatMap({ Self.decode(SpeakerVoiceprintStore.Entry.self, $0) }) else { return false }
        return MeetingStore.withSpeakerReviewLock {
            var entries = SpeakerVoiceprintStore.load(root: meetingsRoot)
            guard let found = person(item), !found.isSelfProfile, let index = entries.firstIndex(where: { $0.id == found.id })
            else { return false }
            let known = Set(item.before.flatMap { Self.decode(SpeakerVoiceprintStore.Entry.self, $0) }?.samples.map(\.id) ?? [])
            guard CollabRoomSpeakerSync.mergeSamples(proposed.samples.filter { !known.contains($0.id) }, into: &entries[index]) > 0
            else { return false }
            SpeakerVoiceprintStore.save(entries, root: meetingsRoot)
            return true
        }
    }

    /// Takes the samples a sync brought out of a profile that has been changed since. Returns false
    /// when none of them is left in it.
    func removeSamples(of item: SyncLedgerItem) -> Bool {
        guard let proposed = item.proposed.flatMap({ Self.decode(SpeakerVoiceprintStore.Entry.self, $0) }) else { return false }
        let known = Set(item.before.flatMap { Self.decode(SpeakerVoiceprintStore.Entry.self, $0) }?.samples.map(\.id) ?? [])
        let brought = Set(proposed.samples.map(\.id)).subtracting(known)
        return MeetingStore.withSpeakerReviewLock {
            var entries = SpeakerVoiceprintStore.load(root: meetingsRoot)
            guard let found = person(item), !found.isSelfProfile, let index = entries.firstIndex(where: { $0.id == found.id }),
                  entries[index].samples.contains(where: { brought.contains($0.id) })
            else { return false }
            entries[index].samples.removeAll { brought.contains($0.id) }
            entries[index].centroid = SpeakerVoiceprintStore.recomputeCentroid(from: entries[index].samples)
            entries[index].sampleCount = entries[index].samples.count
            SpeakerVoiceprintStore.save(entries, root: meetingsRoot)
            return true
        }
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
        }

        var version = 1
        var at: Date
        var receipt: SyncReceipt?
        var decision: Decision?
    }

    /// The part of an item that is not for the ledger itself.
    private struct Content: Codable {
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

    private func append(_ line: Line, in folder: Int32) throws {
        var data = try Self.encoder.encode(line)
        data.append(0x0A)
        let file = openat(folder, Self.fileName, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw SyncLedgerError.unsaved }
        defer { close(file) }
        fchmod(file, 0o600)
        guard data.withUnsafeBytes({ Darwin.write(file, $0.baseAddress, $0.count) }) == data.count, fsync(file) == 0
        else { throw SyncLedgerError.unsaved }
    }

    private static func contentName(_ syncId: String) -> String { "\(syncId).json" }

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
        for raw in data.split(separator: 0x0A) {
            // A line a crash cut short is not a decision.
            guard let line = try? Self.decoder.decode(Line.self, from: Data(raw)) else { continue }
            if let receipt = line.receipt, index[receipt.syncId] == nil {
                index[receipt.syncId] = receipts.count
                receipts.append(receipt)
            } else if let decision = line.decision, let at = index[decision.syncId] {
                receipts[at].operationIds.append(decision.operationId)
                for i in receipts[at].items.indices where decision.itemIds.contains(receipts[at].items[i].id) {
                    switch decision.action {
                    case .keep, .revert:
                        receipts[at].items[i].status = decision.action == .keep ? .added : .reverted
                        receipts[at].items[i].recommendation = nil
                    case .recommendKeep, .recommendRevert:
                        receipts[at].items[i].recommendation = .init(
                            keep: decision.action == .recommendKeep, agent: decision.agent ?? "agent",
                            at: ISO8601DateFormatter().string(from: line.at), reason: decision.reason)
                    }
                }
            }
        }
        return receipts
    }

    private func isExpired(_ receipt: SyncReceipt) -> Bool {
        now().timeIntervalSince(receipt.at) > Self.revertWindow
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
    /// receipt cannot be taken back.
    ///
    /// - Parameters:
    ///   - accepted: the user picked these items by hand. Without it, people and words from another
    ///     person's Mac are held.
    ///   - patience: how long to wait for another process that is using the ledger.
    ///   - removingExpired: false leaves `removeExpiredContent` to the caller, who is in a hurry.
    @discardableResult
    func record(
        peer: SyncPeer, items: [SyncLedgerItem], direction: SyncReceipt.Direction = .inbound,
        protocolVersion: String, accepted: Bool = false, receivedItemIds: [String]? = nil,
        deviceId: String = PhoneSyncNetwork.macID, deviceName: String = PhoneSyncNetwork.macName,
        patience: TimeInterval = 10, removingExpired: Bool = true
    ) throws -> SyncReceipt? {
        guard !items.isEmpty else { return nil }
        return try locked(patience: patience) { folder in
            let held = peer.trust == .otherPeer && !accepted
            var fresh = items
            if held {
                let known = try replay(in: folder)
                let offered = Set(known.filter { $0.peer.id == peer.id }.flatMap(\.items).map { "\($0.id)|\($0.sourceHash)" })
                fresh.removeAll { offered.contains("\($0.id)|\($0.sourceHash)") }
                for i in fresh.indices { fresh[i].status = .needsReview }
            }
            guard !fresh.isEmpty else { return nil }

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
            do {
                try append(Line(at: receipt.at, receipt: bare), in: folder)
            } catch {
                _ = NoFollowFile.remove(Self.contentName(receipt.syncId), in: folder)
                throw error
            }
            if removingExpired { try? removeExpired(in: folder) }
            return receipt
        }
    }

    /// Clears the words, names and voices of syncs that can no longer be taken back.
    func removeExpiredContent() {
        try? locked { try removeExpired(in: $0) }
    }

    private func removeExpired(in folder: Int32) throws {
        for old in try replay(in: folder) where isExpired(old) && old.status != .needsReview {
            _ = NoFollowFile.remove(Self.contentName(old.syncId), in: folder)
        }
    }

    // MARK: Reading

    /// Every sync that changed something, newest first.
    func history() throws -> [SyncReceipt] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try locked { folder in try replay(in: folder).reversed().map { filled($0, in: folder) } }
    }

    func show(_ syncId: String) throws -> SyncReceipt {
        let found = try history()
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
    @discardableResult
    func revert(
        _ syncId: String, items: [String]?, by agent: String? = nil, expectedBase: String? = nil, reason: String? = nil,
        targets: SyncLedgerTargets
    ) throws -> Outcome {
        try decide(
            syncId, items: items, keep: false, agent: agent, expectedBase: expectedBase, reason: reason,
            applyingProfiles: true, targets: targets)
    }

    private func decide(
        _ syncId: String, items: [String]?, keep: Bool, agent: String?, expectedBase: String?, reason: String?,
        applyingProfiles: Bool, targets: SyncLedgerTargets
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
                items?.contains(item.id) ?? (item.kind.isRevertible && item.status != (keep ? .added : .reverted))
            }
            guard !picked.isEmpty else { throw SyncLedgerError.nothingToDo("nothing in \(id) is left to \(keep ? "keep" : "revert")") }
            if let expectedBase {
                // Checked for all of them before anything is touched.
                for item in picked where Self.hash(targets.current(item)) != expectedBase {
                    throw SyncLedgerError.baseChanged(item: item.id, current: Self.hash(targets.current(item)))
                }
            }

            let operationId = "syncop-\(UUID().uuidString.prefix(12).lowercased())"
            var outcome = Outcome(operationId: operationId, syncId: id, receipt: receipt)
            var before: [(item: SyncLedgerItem, value: String?)] = []
            for item in picked {
                let value = targets.current(item)
                if !item.kind.isRevertible {
                    outcome.skipped[item.id] = "a dictation is kept in history, and is deleted there"
                } else if item.status == (keep ? .added : .reverted) {
                    outcome.skipped[item.id] = keep ? "already kept" : "already reverted"
                } else if agent != nil, item.kind.isPerson {
                    outcome.awaitingUser.append(item.id)
                } else if item.kind.isPerson, !applyingProfiles {
                    outcome.skipped[item.id] = "a person's voice is taken only with --apply-profiles"
                } else if let why = apply(item, keep: keep, isExpired: isExpired(receipt), targets: targets) {
                    outcome.skipped[item.id] = why.errorDescription
                } else {
                    outcome.applied.append(item.id)
                    before.append((item, value))
                }
            }
            let actions: [([String], Line.Action)] = [
                (outcome.applied, keep ? .keep : .revert), (outcome.awaitingUser, keep ? .recommendKeep : .recommendRevert),
            ]
            do {
                for (ids, action) in actions where !ids.isEmpty {
                    try append(Line(at: now(), decision: .init(
                        operationId: operationId, syncId: id, itemIds: ids, action: action, agent: agent, reason: reason,
                        undoes: action == .revert ? receipt.operationIds.last ?? id : nil)), in: folder)
                }
            } catch {
                // A decision that is not in the ledger must not stand either.
                for (item, value) in before.reversed() where targets.current(item) != value { targets.set(item, to: value) }
                throw error
            }
            if let after = try replay(in: folder).first(where: { $0.syncId == id }) {
                outcome.receipt = filled(after, in: folder)
            }
            return outcome
        }
    }

    /// Nil when it was done. Never overwrites something the user changed since.
    private func apply(_ item: SyncLedgerItem, keep: Bool, isExpired: Bool, targets: SyncLedgerTargets) -> SyncLedgerError? {
        // Turning down something that never took effect changes nothing here.
        if !keep, item.status == .needsReview { return nil }
        guard item.key != nil, !isExpired || item.status == .needsReview else { return .expired(item.id) }
        let (from, to) = keep ? (item.before, item.proposed) : (item.proposed, item.before)
        let current = targets.current(item)
        if current == to { return nil }
        if current == from {
            targets.set(item, to: to)
            return targets.current(item) == to ? nil : .changedSince(item.id)
        }
        // A profile gathers samples all the time. Only the ones this sync brought are its business.
        if item.kind.isPerson, current != nil {
            if keep ? targets.addSamples(of: item) : targets.removeSamples(of: item) { return nil }
        }
        return .changedSince(item.id)
    }
}
