import Foundation

/// What became of "what I was saying when I saved it" for one shared item. Kept once and for all:
/// an item that has one of these is not looked at again.
public struct YapShareRationaleRecord: Identifiable, Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        /// The words are in `rationale`.
        case quoted
        /// Nothing was said around it, or nothing that may be quoted.
        case silent
        /// Privacy Lock was on, or could not be ruled out, as it was saved or at any time from then
        /// until it was decided about. It stays that way when the lock goes off.
        case refused
    }

    /// `YapShareInboxItem.id`.
    public let id: UUID
    public let outcome: Outcome
    public let rationale: YapSavedItem.Rationale?
    /// The turns that were near enough to be quoted. When one is deleted, so is the quote.
    public let turnIDs: [UUID]

    /// Only `quoted` has words.
    init(id: UUID, outcome: Outcome, rationale: YapSavedItem.Rationale? = nil, turnIDs: [UUID] = []) {
        self.id = id
        self.outcome = outcome == .quoted && rationale == nil ? .silent : outcome
        self.rationale = outcome == .quoted ? rationale : nil
        self.turnIDs = self.rationale == nil ? [] : turnIDs
    }

    /// `nil` when nothing was said that may be quoted.
    public init(id: UUID, rationale: YapSavedItem.Rationale?, turnIDs: [UUID] = []) {
        self.init(id: id, outcome: rationale == nil ? .silent : .quoted, rationale: rationale, turnIDs: turnIDs)
    }

    public static func refused(id: UUID) -> YapShareRationaleRecord {
        YapShareRationaleRecord(id: id, outcome: .refused)
    }

    private enum CodingKeys: String, CodingKey {
        case id, outcome, rationale, turnIDs
    }

    /// An outcome this Yap does not know is a refusal.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            outcome: (try? c.decode(Outcome.self, forKey: .outcome)) ?? .refused,
            rationale: (try? c.decodeIfPresent(YapSavedItem.Rationale.self, forKey: .rationale)) ?? nil,
            turnIDs: (try? c.decodeIfPresent([UUID].self, forKey: .turnIDs)) ?? []
        )
    }
}

extension YapShareRationaleRecord: YapPrivateDescription {}

/// Keeps those records beside the shared items: `ShareInbox/rationales/<id>.json`, one file an
/// item, each written in one step.
///
/// The share sheet writes a refusal and Yap everything else, in two processes. A refusal is never
/// written over, so it does not matter which of them comes first. As in `YapShareInboxStore`, a
/// link in place of a folder or a file is not followed.
public final class YapShareRationaleStore: @unchecked Sendable {
    /// `ShareInbox/rationales`.
    public let directory: URL
    private let inboxDirectory: URL
    private let lock = NSLock()

    public init(inbox: YapShareInboxStore) {
        inboxDirectory = inbox.directory
        directory = inbox.directory.appendingPathComponent("rationales", isDirectory: true)
    }

    // MARK: - Reading

    /// `nil` when nothing has been decided about the item yet. A file that is there and cannot be
    /// made out is a refusal: it may be one.
    public func load(id: UUID) -> YapShareRationaleRecord? {
        lock.withLock { read(id) }
    }

    // MARK: - Writing

    /// Keeps `record`, unless the item was refused one. Returns what is kept now.
    @discardableResult
    public func save(_ record: YapShareRationaleRecord) throws -> YapShareRationaleRecord {
        try withExclusiveAccess {
            if record.outcome != .refused, let kept = read(record.id), kept.outcome == .refused { return kept }
            let url = url(for: record.id)
            guard YapShareFolder.isFree(url, orA: S_IFREG) else { throw POSIXError(.EEXIST) }
            try JSONEncoder().encode(record).write(
                to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            return record
        }
    }

    /// The item never gets one, whatever was said and whenever the lock goes off.
    public func refuse(id: UUID) throws {
        try save(.refused(id: id))
    }

    /// What was quoted from any of these turns goes with them. Returns whether anything did.
    @discardableResult
    public func forget(turns: [UUID]) throws -> Bool {
        guard !turns.isEmpty, FileManager.default.fileExists(atPath: directory.path) else { return false }
        let gone = Set(turns)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        var forgot = false
        for id in names.compactMap({ $0.hasSuffix(".json") ? UUID(uuidString: String($0.dropLast(5))) : nil }) {
            guard let record = load(id: id), !gone.isDisjoint(with: record.turnIDs) else { continue }
            try save(YapShareRationaleRecord(id: id, outcome: .silent))
            forgot = true
        }
        return forgot
    }

    /// Deletes the record of an item that was deleted.
    public func remove(id: UUID) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try withExclusiveAccess { try removeFile(at: url(for: id)) }
    }

    /// Deletes the records of every item but `ids`.
    func prune(keeping ids: Set<UUID>) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try withExclusiveAccess {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            for name in names where name.hasSuffix(".json") {
                if let id = UUID(uuidString: String(name.dropLast(5))), ids.contains(id) { continue }
                try removeFile(at: directory.appendingPathComponent(name, isDirectory: false))
            }
        }
    }

    // MARK: - Private

    private func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            try YapShareFolder.withLock(in: directory, preparing: {
                try YapShareFolder.make(inboxDirectory)
                try YapShareFolder.make(directory)
            }, body)
        }
    }

    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    /// A link goes itself, and not what it leads to.
    private func removeFile(at url: URL) throws {
        guard unlink(url.path) != 0, errno != ENOENT else { return }
        throw YapShareFolder.lastPOSIXError()
    }

    private func read(_ id: UUID) -> YapShareRationaleRecord? {
        let url = url(for: id)
        guard YapShareFolder.isFree(inboxDirectory, orA: S_IFDIR), YapShareFolder.isFree(directory, orA: S_IFDIR),
              YapShareFolder.isFree(url, orA: S_IFREG) else { return .refused(id: id) }
        var info = stat()
        if lstat(url.path, &info) != 0 { return errno == ENOENT ? nil : .refused(id: id) }
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(YapShareRationaleRecord.self, from: data),
              record.id == id else { return .refused(id: id) }
        return record
    }
}
