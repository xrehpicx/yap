import Foundation
import SQLite3
import YapCore

/// The index behind the search of everything: every line said during Ambient Listening and in
/// meetings, what photos say, and who was there, in one SQLite file with FTS5.
///
/// It is a copy. What is in it comes from Yap's own stores, and it can be thrown away and made
/// again. It is in the app's own container, not in the App Group, and no extension links this.
///
/// There are two connections, each on a queue of its own: writing never keeps typing waiting.
///
/// Privacy Lock: `isPrivacyLocked` is asked before anything is read and again before it is handed
/// over, and it has to say that the lock is on when it cannot tell. `setLocked` stops what is
/// running and closes both connections before it returns. While locked nothing is written either,
/// except that what is deleted is deleted.
public final class YapGlobalSearchEngine: @unchecked Sendable {
    /// Who is asking. A search takes the place of the one before it on the same channel only.
    public enum Channel: CaseIterable, Sendable {
        case timeline
        case everything
    }

    /// One search, from the key that was pressed until its answer.
    public struct Ticket: Equatable, Sendable {
        let channel: Channel
        let number: UInt64
    }

    /// `PRAGMA user_version`. A file with another one is thrown away and made again.
    static let schemaVersion: Int64 = 2
    /// How many rows are written before others get a turn.
    private static let rowsInOneGo = 250

    public let url: URL
    private let isPrivacyLocked: @Sendable () -> Bool
    private let reads = DispatchQueue(label: "app.yap.search.reader", qos: .userInteractive)
    private let writes = DispatchQueue(label: "app.yap.search.writer", qos: .utility)

    /// Something that was deleted, for as long as work from before that may still bring it back.
    private struct Purge {
        let number: UInt64
        let what: YapSearchForgotten
        var isDone = false
    }

    /// Under `lock`, which is only ever held for a moment.
    private struct State {
        var isLocked = false
        var isReady = false
        var reader: YapSearchDatabase?
        var writer: YapSearchDatabase?
        var tickets: [Channel: UInt64] = [:]
        var running: Channel?
        /// Moves with each purge, so that a search from before it is not believed.
        var purgeCount: UInt64 = 0
        var number: UInt64 = 0
        var latest: [YapSearchFamily: UInt64] = [:]
        var waiting: Set<UInt64> = []
        var purges: [Purge] = []
        var hasMissed = false
    }

    private let lock = NSLock()
    private var state = State()
    private var changed: (@Sendable () -> Void)?
    private var rebuilt: (@Sendable () -> Void)?

    /// - Parameter folder: made if it is not there. The app's own Application Support.
    public init(folder: URL, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        url = folder.appendingPathComponent("global-search.sqlite", isDirectory: false)
        self.isPrivacyLocked = isPrivacyLocked
    }

    deinit {
        state.reader?.close()
        state.writer?.close()
    }

    /// `changed`: a search may find something else now. `rebuilt`: the index was damaged and is
    /// empty, and everything has to be handed over again. Both come on a queue of the engine's.
    public func observe(changed: @escaping @Sendable () -> Void, rebuilt: @escaping @Sendable () -> Void) {
        lock.withLock {
            self.changed = changed
            self.rebuilt = rebuilt
        }
    }

    // MARK: - Privacy Lock

    /// When this returns with the lock on, nothing is being read, both files are closed and no page
    /// of them is in memory.
    public func setLocked(_ locked: Bool) {
        lock.withLock {
            state.isLocked = locked
            guard locked else { return }
            for channel in Channel.allCases { state.tickets[channel, default: 0] += 1 }
            state.reader?.interrupt()
            state.writer?.interrupt()
        }
        guard locked else { return }
        reads.sync { closeReader() }
        writes.sync { closeWriter() }
    }

    private var isShut: Bool { lock.withLock { state.isLocked } || isPrivacyLocked() }

    /// Something handed over could not be written, as happens while the iPhone is locked. It is to be
    /// handed over again. Says so once.
    public func takeMissed() -> Bool {
        lock.withLock {
            defer { state.hasMissed = false }
            return state.hasMissed
        }
    }

    /// Closes the file that is read, and with it the part of it that is mapped into memory: Yap goes to
    /// the background, the iPhone is being locked, or memory is short. A search that is running is
    /// finished first. The next one opens it again.
    ///
    /// The one that is written stays: Ambient Listening goes on behind a locked screen, and a file of
    /// this protection class cannot be opened there.
    public func releaseReader() {
        reads.sync { closeReader() }
    }

    /// For tests: a connection is open.
    var isOpen: Bool { lock.withLock { state.reader != nil || state.writer != nil } }
    var isReaderOpen: Bool { lock.withLock { state.reader != nil } }

    // MARK: - Searching

    /// Takes the place of the search before it on this channel, which stops in the middle.
    public func begin(_ channel: Channel) -> Ticket {
        lock.withLock {
            let number = (state.tickets[channel] ?? 0) + 1
            state.tickets[channel] = number
            if state.running == channel { state.reader?.interrupt() }
            return Ticket(channel: channel, number: number)
        }
    }

    public func search(_ request: YapSearchRequest, ticket: Ticket) async -> YapSearchResponse {
        await withCheckedContinuation { answer in
            let run: @Sendable () -> Void = { [self] in
                reads.async { [self] in answer.resume(returning: response(to: request, ticket: ticket)) }
            }
            if lock.withLock({ state.isReady }) { return run() }
            // The first search of a new install. The writer makes the file.
            writes.async { [self] in
                if !isShut { _ = try? openedWriter() }
                run()
            }
        }
    }

    private func isCurrent(_ ticket: Ticket) -> Bool {
        lock.withLock { state.tickets[ticket.channel] == ticket.number }
    }

    private func response(to request: YapSearchRequest, ticket: Ticket) -> YapSearchResponse {
        guard isCurrent(ticket) else { return .superseded }
        guard !isShut else {
            closeReader()
            return .locked
        }
        let before = lock.withLock { () -> UInt64 in
            state.running = ticket.channel
            return state.purgeCount
        }
        defer { lock.withLock { state.running = nil } }
        do {
            var results = try YapSearchQuery(database: try openedReader(), request: request).run()
            guard isCurrent(ticket), lock.withLock({ state.purgeCount == before }) else { return .superseded }
            // It may have come on while this was reading.
            guard !isShut else {
                closeReader()
                return .locked
            }
            let purges = lock.withLock { state.purges.filter { !$0.isDone } }
            for purge in purges { results = results.without(purge.what) }
            return .found(results)
        } catch let error as YapSearchDatabaseError {
            if error.isInterrupted { return .superseded }
            closeReader()
            if error.isCorrupt { writes.async { [self] in rebuild() } }
            return .unavailable
        } catch {
            return .unavailable
        }
    }

    // MARK: - Filling It

    /// Takes a family as it is now. Only the sources that are different are written, and in those
    /// only the rows that are. What is not there any more goes.
    ///
    /// - Parameter sources: worked out on the engine's queue, and not at all if the family is handed
    ///   over again before that.
    public func update(_ family: YapSearchFamily, _ sources: @escaping @Sendable () -> [YapSearchSource]) {
        let number: UInt64? = lock.withLock {
            guard !state.isLocked else { return nil }
            state.number += 1
            state.latest[family] = state.number
            state.waiting.insert(state.number)
            return state.number
        }
        guard let number else { return }
        writes.async { [self] in
            guard mayWrite(family, number) else { return stop(number) }
            do {
                let sources = sources()
                let known = try revisions(of: family)
                var steps: [Step] = []
                var wanted = Set<String>()
                for source in sources {
                    let key = "\(family.rawValue)/\(source.key)"
                    wanted.insert(key)
                    let revision = source.revision
                    if known[key] != revision { steps.append(.replace(key, revision, source.records)) }
                }
                steps = known.keys.filter { !wanted.contains($0) }.sorted().map(Step.remove) + steps
                carryOut(steps[...], family, number)
            } catch {
                failed(error)
                stop(number)
            }
        }
    }

    private enum Step {
        case remove(String)
        case replace(String, String, [YapSearchRecord])
    }

    private func mayWrite(_ family: YapSearchFamily, _ number: UInt64) -> Bool {
        lock.withLock { state.latest[family] == number } && !isShut
    }

    /// Some of the work, and the rest after whatever else is waiting for the queue.
    private func carryOut(_ steps: ArraySlice<Step>, _ family: YapSearchFamily, _ number: UInt64) {
        guard !steps.isEmpty, mayWrite(family, number) else { return stop(number) }
        var rows = 0
        var next = steps.startIndex
        do {
            let database = try openedWriter()
            let purges = lock.withLock { state.purges.filter { $0.number > number } }
            try transaction(database) {
                while next < steps.endIndex, rows < Self.rowsInOneGo {
                    switch steps[next] {
                    case .remove(let key):
                        try database.run("DELETE FROM search_items WHERE source_key = ?1", [.text(key)])
                        rows += database.changes
                        try database.run("DELETE FROM source_revisions WHERE source_key = ?1", [.text(key)])
                    case .replace(let key, let revision, let records):
                        let kept = purges.isEmpty ? records : records.filter { record in
                            !purges.contains { $0.what.covers(uid: record.uid, item: record.itemID, session: record.sessionID) }
                        }
                        try replace(key, with: kept, in: database)
                        rows += records.count
                        // Something was deleted since: what is handed over next is compared again.
                        if kept.count == records.count {
                            try database.run(
                                "INSERT INTO source_revisions(source_key, revision, updated_at) VALUES (?1, ?2, ?3) "
                                    + "ON CONFLICT(source_key) DO UPDATE SET revision = excluded.revision, updated_at = excluded.updated_at",
                                [.text(key), .text(revision), .real(Date().timeIntervalSince1970)])
                        }
                    }
                    next += 1
                }
            }
        } catch {
            failed(error)
            return stop(number)
        }
        lock.withLock { changed }?()
        let rest = steps[next...]
        writes.async { [self] in carryOut(rest, family, number) }
    }

    private func replace(_ key: String, with records: [YapSearchRecord], in database: YapSearchDatabase) throws {
        var known: [String: Int64] = [:]
        try database.run("SELECT uid, digest FROM search_items WHERE source_key = ?1", [.text(key)]) {
            known[$0.text(0)] = $0.int(1)
        }
        var seen = Set<String>()
        for record in records where seen.insert(record.uid).inserted {
            let digest = record.fingerprint
            if known[record.uid] == digest { continue }
            // Not `INSERT OR REPLACE`: that takes the old row away without its trigger, and its words
            // would go on being found.
            try database.run(
                """
                INSERT INTO search_items(uid, kind, source_key, session_id, item_id, day_key, timestamp_epoch,
                    offset_seconds, is_from_mac, speaker, title, subtitle, body, context, digest, captured_while_locked)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)
                ON CONFLICT(uid) DO UPDATE SET kind = excluded.kind, source_key = excluded.source_key,
                    session_id = excluded.session_id, item_id = excluded.item_id, day_key = excluded.day_key,
                    timestamp_epoch = excluded.timestamp_epoch, offset_seconds = excluded.offset_seconds,
                    is_from_mac = excluded.is_from_mac, speaker = excluded.speaker, title = excluded.title,
                    subtitle = excluded.subtitle, body = excluded.body, context = excluded.context,
                    digest = excluded.digest, captured_while_locked = excluded.captured_while_locked
                """,
                [
                    .text(record.uid), .int(Int64(record.kind.rawValue)), .text(key),
                    record.sessionID.map(YapSearchDatabase.Value.text) ?? .null, .text(record.itemID), .text(record.day),
                    .real(record.date.timeIntervalSince1970), .real(record.offsetSeconds), .int(record.isFromMac ? 1 : 0),
                    .text(YapSearchText.indexed(record.speaker)), .text(YapSearchText.indexed(record.title)),
                    .text(YapSearchText.indexed(record.subtitle)), .text(YapSearchText.indexed(record.body)),
                    .text(record.context), .int(digest), .int(record.capturedWhileLocked ? 1 : 0),
                ])
        }
        for uid in known.keys where !seen.contains(uid) {
            // By its source too: it may have moved to another day meanwhile.
            try database.run("DELETE FROM search_items WHERE uid = ?1 AND source_key = ?2", [.text(uid), .text(key)])
        }
    }

    private func revisions(of family: YapSearchFamily) throws -> [String: String] {
        var known: [String: String] = [:]
        // "0" comes right after "/".
        try openedWriter().run(
            "SELECT source_key, revision FROM source_revisions WHERE source_key >= ?1 AND source_key < ?2",
            [.text("\(family.rawValue)/"), .text("\(family.rawValue)0")]) { known[$0.text(0)] = $0.text(1) }
        return known
    }

    /// On `writes`. The work is done or given up. When that is because of Privacy Lock, which only the
    /// saved settings may know of yet, neither file stays open, and it is to be handed over again.
    private func stop(_ number: UInt64) {
        if isShut {
            lock.withLock { state.hasMissed = true }
            closeWriter()
            reads.async { [self] in closeReader() }
        }
        finish(number)
    }

    private func finish(_ number: UInt64) {
        lock.withLock {
            state.waiting.remove(number)
            forgetDonePurges()
        }
    }

    /// Under `lock`. A purge is needed until nothing from before it is still waiting to be written.
    private func forgetDonePurges() {
        let oldest = state.waiting.min() ?? .max
        state.purges.removeAll { $0.isDone && $0.number < oldest }
    }

    // MARK: - Forgetting

    /// Takes rows out. When this returns none of them is found any more, and with `waits` they are out
    /// of the file as well.
    ///
    /// It works under Privacy Lock too. Deleting shows nothing to anybody.
    public func purge(_ what: YapSearchForgotten, waits: Bool = true) {
        guard !what.isEmpty else { return }
        let number = lock.withLock { () -> UInt64 in
            state.number += 1
            state.purgeCount += 1
            state.purges.append(Purge(number: state.number, what: what))
            state.reader?.interrupt()
            return state.number
        }
        let work: @Sendable () -> Void = { [self] in
            // Nothing was ever indexed, so there is nothing to take out.
            if FileManager.default.fileExists(atPath: url.path) {
                var isGone = false
                for _ in 0..<3 where !isGone {
                    // Privacy Lock coming on interrupts it. It is deleted all the same.
                    isGone = (try? delete(what)) != nil
                }
                // It cannot be taken out, so the whole index goes: it can be made again.
                if !isGone { rebuild() }
                if isShut { closeWriter() }
            }
            lock.withLock {
                if let index = state.purges.firstIndex(where: { $0.number == number }) { state.purges[index].isDone = true }
                forgetDonePurges()
            }
            lock.withLock { changed }?()
        }
        if waits { writes.sync(execute: work) } else { writes.async(execute: work) }
        // What it said is still in the log until that is emptied. That can wait a moment.
        writes.async { [self] in
            guard !isShut, let database = lock.withLock({ state.writer }) else { return }
            try? database.execute("PRAGMA incremental_vacuum(64); PRAGMA wal_checkpoint(TRUNCATE);")
        }
    }

    private func delete(_ what: YapSearchForgotten) throws {
        let database = try openedWriter()
        try transaction(database) {
            if what.isEverything {
                try database.execute("DELETE FROM search_items; DELETE FROM source_revisions;")
                return
            }
            for (column, values) in [("uid", what.uids), ("item_id", what.items), ("session_id", what.sessions)] {
                for value in values {
                    // Compared again when it is next handed over, whatever is left of it.
                    try database.run(
                        "DELETE FROM source_revisions WHERE source_key IN (SELECT source_key FROM search_items WHERE \(column) = ?1)",
                        [.text(value)])
                    try database.run("DELETE FROM search_items WHERE \(column) = ?1", [.text(value)])
                }
            }
        }
    }

    // MARK: - The File

    /// On `reads`.
    private func openedReader() throws -> YapSearchDatabase {
        if let open = lock.withLock({ state.reader }) { return open }
        guard lock.withLock({ state.isReady }) else { throw YapSearchDatabaseError(code: SQLITE_CANTOPEN) }
        var flags = SQLITE_OPEN_READONLY
        #if os(iOS)
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNLESSOPEN
        #endif
        let database = try YapSearchDatabase(url: url, flags: flags)
        try database.execute(
            """
            PRAGMA query_only = ON; PRAGMA busy_timeout = 250; PRAGMA temp_store = MEMORY;
            PRAGMA cache_size = -4000; PRAGMA mmap_size = 16777216;
            """)
        // Locked since: it is not to be found open by `setLocked`, which is waiting for this queue.
        lock.withLock { state.reader = database }
        return database
    }

    /// On `reads`.
    private func closeReader() {
        lock.withLock { () -> YapSearchDatabase? in
            defer { state.reader = nil }
            return state.reader
        }?.close()
    }

    /// On `writes`.
    private func closeWriter() {
        lock.withLock { () -> YapSearchDatabase? in
            defer { state.writer = nil }
            return state.writer
        }?.close()
    }

    /// On `writes`. Makes the file when it is not there, and again when it is damaged or from
    /// another version of Yap.
    private func openedWriter() throws -> YapSearchDatabase {
        if let open = lock.withLock({ state.writer }) { return open }
        try prepareFolder()
        let database: YapSearchDatabase
        do {
            database = try makeWriter()
        } catch let error as YapSearchDatabaseError where error.isCorrupt {
            removeFiles()
            database = try makeWriter()
            lock.withLock { rebuilt }?()
        }
        protectFiles()
        lock.withLock {
            state.writer = database
            state.isReady = true
        }
        return database
    }

    private func makeWriter() throws -> YapSearchDatabase {
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        #if os(iOS)
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNLESSOPEN
        #endif
        let database = try YapSearchDatabase(url: url, flags: flags)
        // The page size and `auto_vacuum` only take on a file with nothing in it yet.
        try database.execute(
            """
            PRAGMA busy_timeout = 2000; PRAGMA auto_vacuum = INCREMENTAL; PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL; PRAGMA temp_store = MEMORY; PRAGMA cache_size = -4000;
            PRAGMA wal_autocheckpoint = 500; PRAGMA foreign_keys = OFF; PRAGMA secure_delete = ON;
            """)
        let version = try database.int("PRAGMA user_version")
        if version == Self.schemaVersion { return database }
        guard version == 0 else {
            database.close()
            throw YapSearchDatabaseError(code: SQLITE_NOTADB)
        }
        try transaction(database) { try database.execute(Self.schema) }
        // A word that was deleted goes from FTS5's own tables too. iOS 17 may not know this yet.
        try? database.execute("INSERT INTO search_fts(search_fts, rank) VALUES ('secure-delete', 1)")
        return database
    }

    private func prepareFolder() throws {
        var folder = url.deletingLastPathComponent()
        // What SQLite puts beside the file takes the folder's class.
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: folder.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    private var files: [URL] { ["", "-wal", "-shm"].map { URL(fileURLWithPath: url.path + $0) } }

    private func protectFiles() {
        for file in files where FileManager.default.fileExists(atPath: file.path) {
            var file = file
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: file.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? file.setResourceValues(values)
        }
    }

    private func removeFiles() {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    /// On `writes`.
    private func failed(_ error: Error) {
        guard let error = error as? YapSearchDatabaseError, !error.isInterrupted else { return }
        if error.isCorrupt { return rebuild() }
        lock.withLock { state.hasMissed = true }
    }

    /// On `writes`. The file is damaged: an empty one in its place, and everything once more.
    private func rebuild() {
        reads.sync { closeReader() }
        closeWriter()
        lock.withLock { state.isReady = false }
        removeFiles()
        guard !isShut, (try? openedWriter()) != nil else { return }
        lock.withLock { rebuilt }?()
    }

    private func transaction(_ database: YapSearchDatabase, _ body: () throws -> Void) throws {
        try database.execute("BEGIN IMMEDIATE")
        do {
            try body()
            try database.execute("COMMIT")
        } catch {
            // After an interruption SQLite has taken it back already.
            try? database.execute("ROLLBACK")
            throw error
        }
    }

    /// For tests: until everything handed over so far is written.
    func settle() {
        repeat { writes.sync {} } while !lock.withLock { state.waiting.isEmpty }
    }

    /// `context` and `digest` are not searched: the first is only shown, the second says whether a
    /// row is still as it was. `M*` keeps the vowel signs of Hindi and its neighbours in their words.
    private static let schema = """
        CREATE TABLE search_items (
            rowid INTEGER PRIMARY KEY AUTOINCREMENT,
            uid TEXT NOT NULL UNIQUE,
            kind INTEGER NOT NULL,
            source_key TEXT NOT NULL,
            session_id TEXT,
            item_id TEXT NOT NULL,
            day_key TEXT NOT NULL,
            timestamp_epoch REAL NOT NULL,
            offset_seconds REAL NOT NULL DEFAULT 0,
            is_from_mac INTEGER NOT NULL DEFAULT 0,
            speaker TEXT NOT NULL DEFAULT '',
            title TEXT NOT NULL DEFAULT '',
            subtitle TEXT NOT NULL DEFAULT '',
            body TEXT NOT NULL DEFAULT '',
            context TEXT NOT NULL DEFAULT '',
            digest INTEGER NOT NULL DEFAULT 0,
            captured_while_locked INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX idx_search_items_source ON search_items(source_key);
        CREATE INDEX idx_search_items_session ON search_items(session_id) WHERE session_id IS NOT NULL;
        CREATE INDEX idx_search_items_item ON search_items(item_id);
        CREATE INDEX idx_search_items_kind_ts ON search_items(kind, timestamp_epoch DESC);
        CREATE INDEX idx_search_items_locked ON search_items(timestamp_epoch DESC) WHERE captured_while_locked = 1;
        CREATE INDEX idx_search_items_day ON search_items(day_key, timestamp_epoch DESC);
        CREATE VIRTUAL TABLE search_fts USING fts5(
            title, speaker, body, subtitle,
            content = 'search_items', content_rowid = 'rowid',
            tokenize = "unicode61 remove_diacritics 2 categories 'L* N* M* Co'",
            prefix = '2 3'
        );
        CREATE TRIGGER search_items_ai AFTER INSERT ON search_items BEGIN
            INSERT INTO search_fts(rowid, title, speaker, body, subtitle)
            VALUES (new.rowid, new.title, new.speaker, new.body, new.subtitle);
        END;
        CREATE TRIGGER search_items_ad AFTER DELETE ON search_items BEGIN
            INSERT INTO search_fts(search_fts, rowid, title, speaker, body, subtitle)
            VALUES ('delete', old.rowid, old.title, old.speaker, old.body, old.subtitle);
        END;
        CREATE TRIGGER search_items_au AFTER UPDATE ON search_items BEGIN
            INSERT INTO search_fts(search_fts, rowid, title, speaker, body, subtitle)
            VALUES ('delete', old.rowid, old.title, old.speaker, old.body, old.subtitle);
            INSERT INTO search_fts(rowid, title, speaker, body, subtitle)
            VALUES (new.rowid, new.title, new.speaker, new.body, new.subtitle);
        END;
        CREATE TABLE source_revisions (
            source_key TEXT PRIMARY KEY,
            revision TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        PRAGMA user_version = 2;
        """
}
