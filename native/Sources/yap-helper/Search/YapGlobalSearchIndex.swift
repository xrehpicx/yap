import Foundation
import SQLite3

/// Everything on this Mac that can be searched, turn by turn, in one SQLite FTS5 database:
/// `Meetings/global-search.sqlite`.
///
/// It can always be made again from the files it was made from. One connection writes, on a
/// background queue; another only reads, on a queue of its own, so indexing never holds up typing.
/// A new query interrupts the one before it.
///
/// Nothing sealed is in it. Rows are deleted, and overwritten on disk, before sealing, forgetting or
/// deleting a session returns, and no result leaves here without a look at whether its session has
/// been sealed since. Nothing here ever opens the vault.
final class YapGlobalSearchIndex: @unchecked Sendable {
    static let shared = YapGlobalSearchIndex(
        databaseURL: MeetingStore.rootDirectory.appendingPathComponent(fileName),
        sessionsRoot: MeetingStore.rootDirectory)

    static let fileName = "global-search.sqlite"
    /// Test hook: the index that has the dictations of another history file. Always nil in the running app.
    nonisolated(unsafe) static var testHistory: (url: URL, index: YapGlobalSearchIndex)?

    /// The index with the dictations of the history at `url`, if there is one.
    static func holding(history url: URL) -> YapGlobalSearchIndex? {
        url == Paths.history ? shared : testHistory.flatMap { $0.url == url ? $0.index : nil }
    }

    static let schemaVersion: Int32 = 1
    /// Rows came or went. Posted on any thread, a few times a second at most.
    static let didChange = Notification.Name("yap.globalSearch.didChange")
    /// Something may not be shown any more. Posted at once, on whatever thread it happened on.
    static let didWithhold = Notification.Name("yap.globalSearch.didWithhold")
    /// Pictures were deleted, covered or locked. Posted with what they are called here, a `Set<String>` of
    /// `itemID`s. Any thread.
    static let didRemoveVisuals = Notification.Name("yap.globalSearch.didRemoveVisuals")
    /// The file was damaged and is empty now. Whoever fills it has to do so again.
    static let didStartOver = Notification.Name("yap.globalSearch.didStartOver")

    /// Who is asking. A new query interrupts the last one of the same lane and no other.
    enum Lane: Int, CaseIterable, Sendable { case overlay, ambient, sessions, makima }

    struct AmbientResults: Equatable, Sendable {
        var days: [YapSearchDay] = []
        var total = 0
    }

    let databaseURL: URL
    /// Where the sessions are. With it, a session whose folder is gone is not found either.
    private let sessionsRoot: URL?
    private let writer = DispatchQueue(label: "app.yap.search.writer", qos: .utility)
    private let reader = DispatchQueue(label: "app.yap.search.reader", qos: .userInteractive)
    private static let onWriter = DispatchSpecificKey<ObjectIdentifier>()

    /// Whether saving a session returns before it has been indexed. Only the app, which goes on
    /// running, sets it: a command that ends would lose what was still waiting.
    var writesInBackground: Bool {
        get { state.withLock { shared.writesInBackground } }
        set { state.withLock { shared.writesInBackground = newValue } }
    }

    // MARK: State

    private struct PendingSession {
        var doc: MeetingTranscriptDocument
        var directory: URL
        var revision: String
    }

    /// Behind `state`.
    private struct Shared {
        var writesInBackground = false
        /// Locked until the app says that it is not.
        var isVaultLocked = true
        var withheld: [String: Int] = [:]
        var withheldAmbient = 0
        /// Being deleted, or could not be: never found again until they are indexed anew.
        var forgotten: Set<String> = []
        /// Saved and not written to the index yet, newest only.
        var pending: [String: PendingSession] = [:]
        var generation = [Int](repeating: 0, count: Lane.allCases.count)
        var running: (lane: Lane, db: OpaquePointer)?
        var isOpen = false
        var isComplete = false
        var backfill = 0
        /// How often something was taken out for good.
        var removals = 0
        /// Goes up with every row that may not be shown as it was.
        var withdrawals = 0
        /// By `uid`, the last time that happened to it: a hit that was read before then says what it may
        /// not say any more. `leaving` while its row is being deleted, and for good when it could not be.
        /// `forgotten` is a cue or a loop that does not come back.
        var withdrawn: [String: Int] = [:]
        /// The last time every dictation went.
        var historyWithdrawn = 0
        var isStartingOver = false
        var announced: Double = 0
        var willAnnounce = false

        static let leaving = Int.max - 1, forgotten = Int.max

        /// The rows of `uids` are gone from the disk. What is read from here on is what may be shown.
        mutating func withdrew(_ uids: [String]) {
            withdrawals += 1
            for uid in uids where withdrawn[uid] != Self.forgotten { withdrawn[uid] = withdrawals }
        }
    }

    private let state = NSLock()
    private var shared = Shared()
    /// On `writer` only.
    private var writerDB: YapSearchDatabase?
    /// On `reader` only.
    private var readerDB: YapSearchDatabase?
    /// On `writer` only. What small sources held when they were last written.
    private var lastWritten: [String: [YapSearchItem]] = [:]
    /// On `writer` only: the lines of the history file that are indexed, by hash.
    private var historyLines: [Int: String] = [:]

    init(databaseURL: URL, sessionsRoot: URL? = nil) {
        self.databaseURL = databaseURL
        self.sessionsRoot = sessionsRoot
        writer.setSpecific(key: Self.onWriter, value: ObjectIdentifier(self))
    }

    deinit {
        readerDB?.close()
        writerDB?.close()
    }

    func close() {
        cancelQueries()
        reader.sync { readerDB?.close(); readerDB = nil }
        syncOnWriter {
            writerDB?.close()
            writerDB = nil
            lastWritten = [:]
            historyLines = [:]
            state.withLock { shared.isOpen = false }
        }
    }

    /// Whether every session has been read at least once. Before that a page that has another way
    /// to search uses it. Also false until the index has been opened, which this never waits for.
    var isComplete: Bool { state.withLock { shared.isComplete } }

    // MARK: - Opening

    @discardableResult
    private func open() -> Bool {
        if state.withLock({ shared.isOpen }) { return true }
        return syncOnWriter { openWriter() != nil }
    }

    private func syncOnWriter<T>(_ body: () -> T) -> T {
        DispatchQueue.getSpecific(key: Self.onWriter) == ObjectIdentifier(self) ? body() : writer.sync(execute: body)
    }

    private func openWriter() -> YapSearchDatabase? {
        if let writerDB { return writerDB }
        // A test that named no folder of its own never opens the real one.
        guard !TestDataGuard.refusesToTouch(databaseURL) else { return nil }
        _ = PrivateDirectory.secure(databaseURL.deletingLastPathComponent(), create: true)
        for attempt in 0..<2 {
            if attempt > 0 { removeFiles(of: databaseURL) }
            guard let db = YapSearchDatabase(writing: databaseURL) else { continue }
            guard prepare(db) else {
                db.close()
                continue
            }
            var url = databaseURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
            writerDB = db
            let complete = db.value("SELECT revision FROM source_revisions WHERE source_key = 'complete';") != nil
            state.withLock {
                shared.isOpen = true
                shared.isComplete = complete
            }
            if databaseURL.lastPathComponent == Self.fileName {
                // The index before this one: nobody would take a sealed session out of it any more.
                removeFiles(of: databaseURL.deletingLastPathComponent().appendingPathComponent("meetings.sqlite"))
            }
            return db
        }
        Log.info("search: could not open the index")
        return nil
    }

    private func removeFiles(of url: URL) {
        for suffix in ["", "-wal", "-shm", "-journal"] { unlink(url.path + suffix) }
    }

    private func prepare(_ db: YapSearchDatabase) -> Bool {
        guard db.run("""
            PRAGMA auto_vacuum = INCREMENTAL;
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA temp_store = MEMORY;
            PRAGMA cache_size = -4000;
            PRAGMA wal_autocheckpoint = 500;
            PRAGMA secure_delete = ON;
            PRAGMA foreign_keys = OFF;
            """)
        else { return false }
        let version = db.value("PRAGMA user_version;") ?? "0"
        let tables = db.value("SELECT count(*) FROM sqlite_master;") ?? "0"
        guard version == "\(Self.schemaVersion)" || (version == "0" && tables == "0") else { return false }
        if version == "0", !db.run(Self.schema) { return false }
        // Deleting a row takes its words out of the index too, instead of marking them deleted.
        // From SQLite 3.42. Before that `erase` writes the whole index anew.
        db.erasesDeletedWords = db.value("SELECT v FROM search_fts_config WHERE k = 'secure-delete';") == "1"
            || db.run("INSERT INTO search_fts(search_fts, rank) VALUES ('secure-delete', 1);")
        return true
    }

    /// `categories` keeps the vowel signs of Devanagari in their words. Without it every sign ends one.
    private static let schema = """
        BEGIN IMMEDIATE;
        CREATE TABLE IF NOT EXISTS search_items (
            rowid           INTEGER PRIMARY KEY AUTOINCREMENT,
            uid             TEXT NOT NULL UNIQUE,
            kind            INTEGER NOT NULL,
            is_ambient      INTEGER NOT NULL DEFAULT 0,
            source_key      TEXT NOT NULL,
            session_id      TEXT,
            item_id         TEXT NOT NULL,
            day_key         TEXT NOT NULL,
            timestamp_epoch REAL NOT NULL,
            offset_seconds  REAL NOT NULL DEFAULT 0,
            speaker         TEXT NOT NULL DEFAULT '',
            title           TEXT NOT NULL DEFAULT '',
            subtitle        TEXT NOT NULL DEFAULT '',
            context         TEXT NOT NULL DEFAULT '',
            body            TEXT NOT NULL DEFAULT ''
        );
        CREATE INDEX IF NOT EXISTS idx_search_items_source  ON search_items(source_key);
        CREATE INDEX IF NOT EXISTS idx_search_items_session ON search_items(session_id) WHERE session_id IS NOT NULL;
        CREATE INDEX IF NOT EXISTS idx_search_items_kind_ts ON search_items(kind, timestamp_epoch DESC);
        CREATE INDEX IF NOT EXISTS idx_search_items_day     ON search_items(day_key, timestamp_epoch DESC);
        CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts5(
            title, speaker, body, subtitle,
            content = 'search_items', content_rowid = 'rowid',
            tokenize = "unicode61 remove_diacritics 2 categories 'L* N* Co Mn Mc'",
            prefix = '2 3'
        );
        CREATE TRIGGER IF NOT EXISTS search_items_ai AFTER INSERT ON search_items BEGIN
            INSERT INTO search_fts(rowid, title, speaker, body, subtitle)
            VALUES (new.rowid, new.title, new.speaker, new.body, new.subtitle);
        END;
        CREATE TRIGGER IF NOT EXISTS search_items_ad AFTER DELETE ON search_items BEGIN
            INSERT INTO search_fts(search_fts, rowid, title, speaker, body, subtitle)
            VALUES ('delete', old.rowid, old.title, old.speaker, old.body, old.subtitle);
        END;
        CREATE TRIGGER IF NOT EXISTS search_items_au AFTER UPDATE ON search_items BEGIN
            INSERT INTO search_fts(search_fts, rowid, title, speaker, body, subtitle)
            VALUES ('delete', old.rowid, old.title, old.speaker, old.body, old.subtitle);
            INSERT INTO search_fts(rowid, title, speaker, body, subtitle)
            VALUES (new.rowid, new.title, new.speaker, new.body, new.subtitle);
        END;
        CREATE TABLE IF NOT EXISTS source_revisions (
            source_key TEXT PRIMARY KEY,
            revision   TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        PRAGMA user_version = \(schemaVersion);
        COMMIT;
        """

    /// The file is damaged. It goes, and the sessions are read again the next time they are listed.
    private func startOver() {
        Log.info("search: the index was damaged and is made again")
        writerDB?.close()
        writerDB = nil
        lastWritten = [:]
        historyLines = [:]
        state.withLock {
            shared.isOpen = false
            shared.isComplete = false
        }
        cancelQueries()
        reader.sync { readerDB?.close(); readerDB = nil }
        removeFiles(of: databaseURL)
        _ = openWriter()
        state.withLock { shared.isStartingOver = false }
        NotificationCenter.default.post(name: Self.didStartOver, object: self)
    }

    // MARK: - Writing

    /// Runs `body` in one transaction, or as a part of the one that is open.
    @discardableResult
    private func write(_ db: YapSearchDatabase, _ body: () -> Bool) -> Bool {
        if db.isInTransaction { return body() }
        guard db.run("BEGIN IMMEDIATE;") else {
            if db.isDamaged { startOver() }
            return false
        }
        if body(), db.run("COMMIT;") {
            if db.hasDeleted { erase(in: db) }
            return true
        }
        db.run("ROLLBACK;")
        db.hasDeleted = false
        if db.isDamaged { startOver() }
        return false
    }

    /// Makes `source` hold exactly `items`. Only what is different is written.
    private func replace(_ source: String, with items: [YapSearchItem], revision: String?, in db: YapSearchDatabase) -> Bool {
        let changed = write(db) {
            var existing: [String: (rowid: Int64, item: YapSearchItem)] = [:]
            guard db.query("""
                SELECT rowid, uid, kind, is_ambient, session_id, item_id, day_key, timestamp_epoch, offset_seconds,
                       speaker, title, subtitle, context, body
                FROM search_items WHERE source_key = ?;
                """, [.text(source)], row: { row in
                    guard let kind = YapSearchKind(rawValue: row.int(2)) else { return true }
                    existing[row.text(1)] = (row.int64(0), YapSearchItem(
                        uid: row.text(1), kind: kind, isAmbient: row.int(3) != 0, sessionID: row.optionalText(4),
                        itemID: row.text(5), dayKey: row.text(6), timestamp: row.double(7), offset: row.double(8),
                        speaker: row.text(9), title: row.text(10), subtitle: row.text(11), context: row.text(12),
                        body: row.text(13)))
                    return true
                })
            else { return false }
            for item in items {
                let old = existing.removeValue(forKey: item.uid)?.item
                if old == item { continue }
                if old != nil { db.hasDeleted = true }
                guard put(item, source: source, in: db) else { return false }
            }
            if !existing.isEmpty { db.hasDeleted = true }
            for gone in existing.values {
                guard db.execute("DELETE FROM search_items WHERE rowid = ?;", [.int(gone.rowid)]) else { return false }
            }
            guard let revision else { return true }
            return setRevision(revision, of: source, in: db)
        }
        if changed { announce() }
        return changed
    }

    private func put(_ item: YapSearchItem, source: String, in db: YapSearchDatabase) -> Bool {
        db.execute("""
            INSERT INTO search_items (uid, kind, is_ambient, source_key, session_id, item_id, day_key, timestamp_epoch,
                                      offset_seconds, speaker, title, subtitle, context, body)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(uid) DO UPDATE SET
                kind = excluded.kind, is_ambient = excluded.is_ambient, source_key = excluded.source_key,
                session_id = excluded.session_id, item_id = excluded.item_id, day_key = excluded.day_key,
                timestamp_epoch = excluded.timestamp_epoch, offset_seconds = excluded.offset_seconds,
                speaker = excluded.speaker, title = excluded.title, subtitle = excluded.subtitle,
                context = excluded.context, body = excluded.body;
            """, [
                .text(item.uid), .int(Int64(item.kind.rawValue)), .int(item.isAmbient ? 1 : 0), .text(source),
                item.sessionID.map(YapSearchDatabase.Value.text) ?? .null, .text(item.itemID), .text(item.dayKey),
                .double(item.timestamp), .double(item.offset), .text(item.speaker), .text(item.title),
                .text(item.subtitle), .text(item.context), .text(item.body),
            ])
    }

    private func setRevision(_ revision: String, of source: String, in db: YapSearchDatabase) -> Bool {
        db.execute(
            "INSERT OR REPLACE INTO source_revisions (source_key, revision, updated_at) VALUES (?, ?, ?);",
            [.text(source), .text(revision), .double(Date().timeIntervalSince1970)])
    }

    /// Tells the pages, a few times a second at most while much is being written.
    private func announce(now: Bool = false) {
        let wait: Double? = state.withLock {
            let time = ProcessInfo.processInfo.systemUptime
            if now || time - shared.announced >= 0.3 {
                shared.announced = time
                return 0
            }
            guard !shared.willAnnounce else { return nil }
            shared.willAnnounce = true
            return 0.3 - (time - shared.announced)
        }
        guard let wait else { return }
        if wait == 0 { return NotificationCenter.default.post(name: Self.didChange, object: self) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.state.withLock {
                self.shared.willAnnounce = false
                self.shared.announced = ProcessInfo.processInfo.systemUptime
            }
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    // MARK: - Sessions

    /// What the files a session is indexed from look like. Another one means it is read again.
    static func revision(of directory: URL) -> String? {
        var parts: [String] = []
        for name in ["transcript.json", "moments.json", "notes.md"] {
            var info = stat()
            guard lstat(directory.appendingPathComponent(name).path, &info) == 0 else {
                if name == "transcript.json" { return nil }
                parts.append("-")
                continue
            }
            parts.append("\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec):\(info.st_size)")
        }
        return parts.joined(separator: "|")
    }

    /// A session was saved: `doc` is what is in `directory` now. Turns that are the same are left alone.
    func upsertSession(_ doc: MeetingTranscriptDocument, in directory: URL) {
        let pending = PendingSession(doc: doc, directory: directory, revision: Self.revision(of: directory) ?? "")
        let (background, isWaiting) = state.withLock {
            // Turns that are not in `doc` any more are not found from here on (`allows`).
            let isWaiting = shared.pending.updateValue(pending, forKey: doc.id) != nil
            return (shared.writesInBackground, isWaiting)
        }
        if background {
            // One that waits takes the newest, whichever save it was for.
            if !isWaiting { writer.async { self.writePending(doc.id) } }
        } else {
            syncOnWriter { writePending(doc.id) }
        }
    }

    private func writePending(_ id: String) {
        guard let pending = state.withLock({ shared.pending[id] }) else { return }
        defer {
            state.withLock {
                // Saved again meanwhile: that one has not been written, and nobody else is coming for it.
                if shared.pending[id]?.revision == pending.revision { shared.pending[id] = nil }
                else if shared.pending[id] != nil { writer.async { self.writePending(id) } }
            }
        }
        guard let db = openWriter() else { return }
        _ = index(pending.doc, id: id, directory: pending.directory, revision: pending.revision, in: db)
    }

    private func index(
        _ doc: MeetingTranscriptDocument, id: String, directory: URL, revision: String, in db: YapSearchDatabase
    ) -> Bool {
        // Looked at here, in line with the purge that follows every seal: sealed before this it is not
        // written, and sealed after it the purge is still to come.
        guard !AmbientVault.isSessionEncrypted(in: directory) else { return purge([id], in: db) }
        let items = YapSearchItems.session(
            doc, id: id, notes: MeetingStore.loadNotes(in: directory), moments: MeetingStore.loadMoments(in: directory))
        let done = replace(YapSearchItems.sessionSource(id), with: items, revision: revision, in: db)
        if done { state.withLock { _ = shared.forgotten.remove(id) } }
        return done
    }

    /// Only a session's record is at hand. Written before this returns.
    func upsertSession(_ record: MeetingSessionRecord, body: String) {
        syncOnWriter {
            guard let db = openWriter() else { return }
            let directory = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
            guard !record.isEncrypted, !AmbientVault.isSessionEncrypted(in: directory) else {
                _ = purge([record.id], in: db)
                return
            }
            if replace(
                YapSearchItems.sessionSource(record.id), with: YapSearchItems.session(record, body: body),
                revision: "record", in: db)
            { state.withLock { _ = shared.forgotten.remove(record.id) } }
        }
    }

    /// Takes sessions out for good, with everything that was seen, heard or saved in them. They are not
    /// found from the first line of this on, and are off the disk when it returns.
    func removeSessionSync(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        state.withLock {
            shared.forgotten.formUnion(ids)
            shared.removals += 1
            for id in ids { shared.pending[id] = nil }
        }
        cancelQueries()
        NotificationCenter.default.post(name: Self.didWithhold, object: self)
        syncOnWriter {
            // One that could not be deleted stays among the forgotten.
            guard let db = openWriter(), purge(ids, in: db) else { return }
            state.withLock { shared.forgotten.subtract(ids) }
        }
    }

    func removeSessionSync(id: String) { removeSessionSync(ids: [id]) }

    private func purge(_ ids: Set<String>, in db: YapSearchDatabase) -> Bool {
        var removed = 0
        let done = write(db) {
            for id in ids {
                // What was heard or taken meanwhile and names no moment goes with this one.
                var span: ClosedRange<Double>?
                guard db.query(
                    "SELECT min(timestamp_epoch), max(timestamp_epoch) FROM search_items WHERE session_id = ? AND is_ambient = 1 AND kind <> 3;",
                    [.text(id)], row: { row in
                        if !row.isNull(0) { span = row.double(0)...max(row.double(0), row.double(1)) }
                        return true
                    }),
                    db.execute(
                        "DELETE FROM search_items WHERE session_id = ? OR source_key = ?;",
                        [.text(id), .text(YapSearchItems.sessionSource(id))])
                else { return false }
                removed += db.changes
                if let span {
                    guard db.execute("""
                        DELETE FROM search_items
                        WHERE session_id IS NULL AND is_ambient = 1 AND timestamp_epoch BETWEEN ? AND ?;
                        """, [
                            .double(span.lowerBound - AmbientTimelineStore.photoSlackSeconds),
                            .double(span.upperBound + AmbientTimelineStore.photoSlackSeconds),
                        ])
                    else { return false }
                    removed += db.changes
                }
                guard db.execute(
                    "DELETE FROM source_revisions WHERE source_key = ?;", [.text(YapSearchItems.sessionSource(id))])
                else { return false }
            }
            if removed > 0 { db.hasDeleted = true }
            return true
        }
        guard done else { return false }
        if removed > 0 {
            lastWritten = [:]
            announce(now: true)
        }
        return true
    }

    /// What was deleted leaves the files too: the log it was written to, and the pages it was on.
    private func erase(in db: YapSearchDatabase) {
        db.hasDeleted = false
        if !db.erasesDeletedWords { db.run("INSERT INTO search_fts(search_fts) VALUES ('optimize');") }
        db.run("PRAGMA incremental_vacuum(64);")
        db.run("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    /// Reads again the sessions that changed on disk since they were indexed, and takes out the ones
    /// that are gone or sealed. With nothing changed it only looks at the files' dates.
    func reconcile(_ records: [MeetingSessionRecord], completion: (@Sendable () -> Void)? = nil) {
        let run = state.withLock { () -> Int in
            shared.backfill += 1
            return shared.backfill
        }
        writer.async { [self] in
            guard let db = openWriter() else { completion?(); return }
            var known: [String: String] = [:]
            db.query("SELECT source_key, revision FROM source_revisions WHERE source_key LIKE 'session:%';", [], row: { row in
                known[String(row.text(0).dropFirst("session:".count))] = row.text(1)
                return true
            })
            let listed = Set(records.map(\.id))
            var gone = Set<String>()
            for id in known.keys where !listed.contains(id) {
                // One that was made since the list was read is there, and stays. Not when it is sealed:
                // the list may be a part of them all, and nobody else may ever ask about this one.
                if let directory = sessionsRoot?.appendingPathComponent(id, isDirectory: true),
                   Self.isThere(directory), !AmbientVault.isSessionEncrypted(in: directory)
                { continue }
                gone.insert(id)
            }
            var stale: [(record: MeetingSessionRecord, revision: String)] = []
            for record in records {
                let directory = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
                // Deleted since the list was read, or sealed.
                if !Self.isThere(directory) || record.isEncrypted || AmbientVault.isSessionEncrypted(in: directory) {
                    if known[record.id] != nil { gone.insert(record.id) }
                    continue
                }
                let revision = Self.revision(of: directory) ?? "record:\(record.title.count):\(record.status.rawValue)"
                if known[record.id] != revision { stale.append((record, revision)) }
            }
            if !gone.isEmpty { _ = purge(gone, in: db) }
            backfill(stale[...], run: run, completion: completion)
        }
    }

    private static func isThere(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// Up to 25 sessions, or a twentieth of a second, in one transaction. Then whoever waits to seal
    /// or forget something comes first.
    private func backfill(
        _ stale: ArraySlice<(record: MeetingSessionRecord, revision: String)>, run: Int, completion: (@Sendable () -> Void)?
    ) {
        // A newer list has them as well.
        guard state.withLock({ shared.backfill == run }), let db = openWriter() else { completion?(); return }
        let until = ProcessInfo.processInfo.systemUptime + 0.05
        var rest = stale
        var count = 0
        write(db) {
            while let next = rest.first, count < 25, ProcessInfo.processInfo.systemUptime < until {
                rest.removeFirst()
                count += 1
                autoreleasepool { indexFromDisk(next.record, revision: next.revision, in: db) }
            }
            return true
        }
        guard rest.isEmpty else {
            let left = rest
            writer.async { self.backfill(left, run: run, completion: completion) }
            return
        }
        if !state.withLock({ shared.isComplete }), let db = openWriter(), setRevision("1", of: "complete", in: db) {
            state.withLock { shared.isComplete = true }
            announce(now: true)
        }
        completion?()
    }

    private func indexFromDisk(_ record: MeetingSessionRecord, revision: String, in db: YapSearchDatabase) {
        // Saved since the list was read, and on its way here with what it says now.
        guard state.withLock({ shared.pending[record.id] == nil }) else { return }
        let directory = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
        if let doc = MeetingStore.loadTranscript(in: directory) {
            _ = index(doc, id: record.id, directory: directory, revision: revision, in: db)
        } else if record.status != .recording, Self.isThere(directory), !AmbientVault.isSessionEncrypted(in: directory) {
            // Cut short, with no transcript yet: found by its title and notes.
            _ = replace(
                YapSearchItems.sessionSource(record.id),
                with: YapSearchItems.session(record, body: MeetingStore.loadNotes(in: directory)), revision: revision, in: db)
        }
    }

    // MARK: - Everything else

    /// Makes one of the small sources hold what `items` returns, which is called in the background
    /// and told which sessions are sealed or gone.
    func update(_ source: String, items: @escaping @Sendable (_ isClosed: @escaping (String) -> Bool) -> [YapSearchItem]) {
        let removals = state.withLock { shared.removals }
        let work = { [self] in
            // Read before something was forgotten. The pages read it again after that, and come back.
            guard state.withLock({ shared.removals == removals }), let db = openWriter() else { return }
            var closed: [String: Bool] = [:]
            var next = items { id in
                if let known = closed[id] { return known }
                let isClosed = self.isSealed(id) || self.isGone(id)
                closed[id] = isClosed
                return isClosed
            }
            let withdrawn = state.withLock { shared.withdrawn }
            // Whoever asks may not have heard yet that one of these was forgotten.
            next.removeAll { withdrawn[$0.uid] == Shared.forgotten }
            guard lastWritten[source] != next else { return }
            if replace(source, with: next, revision: nil, in: db) { lastWritten[source] = next }
        }
        if writesInBackground { writer.async(execute: work) } else { syncOnWriter(work) }
    }

    /// Reads what changed in the history file. Only lines that are not indexed yet are decoded.
    func historyChanged(at url: URL = Paths.history) {
        let work = { [self] in
            guard let db = openWriter() else { return }
            var info = stat()
            let revision = lstat(url.path, &info) == 0
                ? "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)" : "none"
            guard db.value("SELECT revision FROM source_revisions WHERE source_key = 'history';") != revision else { return }
            let data = (try? Data(contentsOf: url)) ?? Data()
            let decoder = JSONDecoder()
            var lines: [Int: String] = [:]
            var fresh: [YapSearchItem] = []
            for line in data.split(separator: 0x0A) {
                let hash = line.hashValue
                if let known = historyLines[hash] { lines[hash] = known; continue }
                guard let entry = try? decoder.decode(HistoryEntry.self, from: line) else { continue }
                lines[hash] = YapSearchItems.dictationUID(entry)
                if let item = YapSearchItems.dictation(entry) { fresh.append(item) }
            }
            let done: Bool
            if historyLines.isEmpty {
                var newest: [String: YapSearchItem] = [:]
                for item in fresh { newest[item.uid] = item }
                done = replace(YapSearchItems.history, with: Array(newest.values), revision: revision, in: db)
            } else {
                // A line that was only tagged is a new line with the same dictation.
                let gone = Set(historyLines.values).subtracting(lines.values)
                done = write(db) {
                    // A line that says something else now took the place of what it said, which is still
                    // in the log until that is cut.
                    db.hasDeleted = historyLines.keys.contains { lines[$0] == nil }
                    return gone.allSatisfy { db.execute("DELETE FROM search_items WHERE uid = ?;", [.text($0)]) }
                        && fresh.allSatisfy { put($0, source: YapSearchItems.history, in: db) }
                        && setRevision(revision, of: YapSearchItems.history, in: db)
                }
            }
            if done {
                historyLines = lines
                announce()
            }
        }
        if writesInBackground { writer.async(execute: work) } else { syncOnWriter(work) }
    }

    /// Pictures were deleted, covered or locked, by the names of their files. Gone when this returns.
    func removeVisualsSync(ids: [String]) {
        guard !ids.isEmpty else { return }
        let items = Set(ids.flatMap { ["p-\($0)", "a-\($0)"] }), uids = items.map { "vis:\($0)" }
        state.withLock {
            shared.removals += 1
            for uid in uids { shared.withdrawn[uid] = Shared.leaving }
        }
        cancelQueries()
        delete(uids, of: [YapSearchItems.photos, YapSearchItems.attachments])
        announce(now: true)
        NotificationCenter.default.post(name: Self.didWithhold, object: self)
        NotificationCenter.default.post(name: Self.didRemoveVisuals, object: items)
    }

    /// Cues and open loops that were forgotten for when they were, whether or not they name a session.
    /// Not found from the first line of this on, off the disk when it returns, and not taken in again.
    func removeForgottenSync(cues: Set<String>, loops: Set<String>) {
        let uids = cues.map(YapSearchItems.cueUID) + loops.map(YapSearchItems.loopUID)
        guard !uids.isEmpty else { return }
        state.withLock {
            shared.removals += 1
            for uid in uids { shared.withdrawn[uid] = Shared.forgotten }
        }
        withdrew()
        delete(uids, of: [YapSearchItems.cues, YapSearchItems.loops])
        announce(now: true)
    }

    private func delete(_ uids: [String], of sources: [String]) {
        syncOnWriter {
            guard let db = openWriter() else { return }
            let done = write(db) {
                for uid in uids {
                    guard db.execute("DELETE FROM search_items WHERE uid = ?;", [.text(uid)]) else { return false }
                    if db.changes > 0 { db.hasDeleted = true }
                }
                return true
            }
            for source in sources { lastWritten[source] = nil }
            if done { state.withLock { shared.withdrew(uids) } }
        }
    }

    /// One dictation, or all of them, was deleted. Gone when this returns.
    func removeDictationsSync(_ entry: HistoryEntry?) {
        state.withLock {
            if let entry { shared.withdrawn[YapSearchItems.dictationUID(entry)] = Shared.leaving }
            else { shared.historyWithdrawn = Shared.leaving }
        }
        cancelQueries()
        syncOnWriter {
            guard let db = openWriter() else { return }
            let done = write(db) {
                db.hasDeleted = true
                let deleted = if let entry {
                    db.execute("DELETE FROM search_items WHERE uid = ?;", [.text(YapSearchItems.dictationUID(entry))])
                } else {
                    db.execute("DELETE FROM search_items WHERE source_key = 'history';", [])
                }
                return deleted && db.execute("DELETE FROM source_revisions WHERE source_key = 'history';", [])
            }
            historyLines = [:]
            guard done else { return }
            state.withLock {
                shared.withdrew(entry.map { [YapSearchItems.dictationUID($0)] } ?? [])
                if entry == nil { shared.historyWithdrawn = shared.withdrawals }
            }
        }
        announce(now: true)
        NotificationCenter.default.post(name: Self.didWithhold, object: self)
    }

    // MARK: - What may be shown

    /// Whether the Ambient Vault is on. While it is, no picture, cue or loop of Ambient's is found, and
    /// nobody Yap knows by voice: the page about them is shut then too. The switch alone decides, as it
    /// does for the voices: whether this Mac can open a vault says nothing about what is asked of it.
    func setVaultLocked(_ locked: Bool) {
        let changed = state.withLock {
            defer { shared.isVaultLocked = locked }
            return shared.isVaultLocked != locked
        }
        if changed, locked { withdrew() }
    }

    /// `ids`, or everything of Ambient's when nil, is being sealed or forgotten: not found until
    /// `release` is called with the same.
    func withhold(_ ids: Set<String>?) {
        state.withLock {
            guard let ids else { shared.withheldAmbient += 1; return }
            for id in ids { shared.withheld[id, default: 0] += 1 }
        }
        withdrew()
    }

    func release(_ ids: Set<String>?) {
        state.withLock {
            guard let ids else { shared.withheldAmbient = max(0, shared.withheldAmbient - 1); return }
            for id in ids {
                let left = (shared.withheld[id] ?? 0) - 1
                shared.withheld[id] = left > 0 ? left : nil
            }
        }
    }

    private func withdrew() {
        cancelQueries()
        NotificationCenter.default.post(name: Self.didWithhold, object: self)
    }

    /// Whether the folder of session `id` is sealed. In doubt it is.
    private func isSealed(_ id: String) -> Bool {
        guard !id.isEmpty, id != ".", id != "..", !id.contains("/") else { return true }
        let root = sessionsRoot ?? databaseURL.deletingLastPathComponent()
        return AmbientVault.isSessionEncrypted(in: root.appendingPathComponent(id, isDirectory: true))
    }

    private func isGone(_ id: String) -> Bool {
        sessionsRoot.map { !Self.isThere($0.appendingPathComponent(id, isDirectory: true)) } ?? false
    }

    /// `hits` without what may not be shown right now: asked again for results that are on screen when
    /// something was sealed, forgotten or edited.
    func readable(_ hits: [YapSearchHit]) -> [YapSearchHit] {
        let now = state.withLock { shared }
        var folders: [String: (isSealed: Bool, isGone: Bool)] = [:]
        var sealed = Set<String>()
        let kept = hits.filter { hit in
            if now.isVaultLocked, hit.kind == .person || (hit.isAmbient && (hit.kind == .visual || hit.kind == .bookmark)) {
                return false
            }
            if hit.isAmbient, now.withheldAmbient > 0 { return false }
            if let last = now.withdrawn[hit.uid], hit.asOf < last { return false }
            if hit.kind == .dictation, hit.asOf < now.historyWithdrawn { return false }
            guard let id = hit.sessionID else { return true }
            guard now.withheld[id] == nil, !now.forgotten.contains(id) else { return false }
            let folder = folders[id] ?? (isSealed(id), isGone(id))
            folders[id] = folder
            if folder.isSealed {
                sealed.insert(id)
                return false
            }
            if folder.isGone, hit.kind != .visual { return false }
            guard hit.kind.isTurn, let doc = now.pending[id]?.doc else { return true }
            // Saved just now, and not written here yet: the turn may have been cut or muted.
            return doc.segments.contains {
                $0.id == hit.itemID && YapSearchItems.isSearchable($0, in: doc) && YapSearchItems.clean($0.text) == hit.turnText
            }
        }
        // Sealed by another process: its rows go as well.
        if !sealed.isEmpty { writer.async { if let db = self.openWriter() { _ = self.purge(sealed, in: db) } } }
        return kept
    }

    // MARK: - Asking

    /// Interrupts whatever is being looked for. Its answer is nil.
    func cancelQueries() {
        state.withLock {
            for lane in Lane.allCases { shared.generation[lane.rawValue] += 1 }
            if let running = shared.running { sqlite3_interrupt(running.db) }
        }
    }

    /// Makes this the newest query of its lane. Whoever asks from a task calls it at the keystroke itself
    /// and hands the ticket over: tasks may start in another order than they were made in, and the one
    /// before would then take the place of the last.
    func enter(_ lane: Lane) -> Int {
        state.withLock {
            shared.generation[lane.rawValue] += 1
            if let running = shared.running, running.lane == lane { sqlite3_interrupt(running.db) }
            return shared.generation[lane.rawValue]
        }
    }

    private func isCurrent(_ lane: Lane, _ ticket: Int) -> Bool {
        state.withLock { shared.generation[lane.rawValue] == ticket }
    }

    /// On `reader`. Nil when a newer query came, or when something was withheld meanwhile.
    private func answer<T>(_ lane: Lane, _ ticket: Int, _ body: (YapSearchDatabase) -> T?) -> T? {
        guard isCurrent(lane, ticket) else { return nil }
        let result = read { db -> T? in
            let started = state.withLock { () -> Bool in
                guard shared.generation[lane.rawValue] == ticket else { return false }
                shared.running = (lane, db.handle)
                return true
            }
            guard started else { return nil }
            defer { state.withLock { shared.running = nil } }
            return body(db)
        }
        return isCurrent(lane, ticket) ? result : nil
    }

    /// On `reader`. When the file turns out to be damaged the answer is nil, and the file is made again:
    /// once, however many ask meanwhile.
    private func read<T>(_ body: (YapSearchDatabase) -> T?) -> T? {
        if readerDB == nil { readerDB = YapSearchDatabase(reading: databaseURL) }
        guard let db = readerDB else { return nil }
        let result = body(db)
        guard db.isDamaged else { return result }
        db.close()
        readerDB = nil
        let isFirst = state.withLock { () -> Bool in
            defer { shared.isStartingOver = true }
            return !shared.isStartingOver
        }
        if isFirst { writer.async { self.startOver() } }
        return nil
    }

    private func ask<T: Sendable>(
        _ lane: Lane, _ ticket: Int?, _ body: @escaping @Sendable (YapSearchDatabase) -> T?
    ) async -> T? {
        let ticket = ticket ?? enter(lane)
        return await withCheckedContinuation { continuation in
            // The first query of a launch opens the database, and not on the thread that types.
            let run = { [self] in reader.async { continuation.resume(returning: self.answer(lane, ticket, body)) } }
            if state.withLock({ shared.isOpen }) { run() } else {
                writer.async {
                    _ = self.openWriter()
                    run()
                }
            }
        }
    }

    private func askNow<T>(_ lane: Lane, _ body: (YapSearchDatabase) -> T?) -> T? {
        guard open() else { return nil }
        let ticket = enter(lane)
        return reader.sync { answer(lane, ticket, body) }
    }

    /// What ⌘K shows. Under All, the best few of each kind; nil when a newer query took over.
    func search(
        _ text: String, scope: YapSearchScope = .all, perSection: Int = 5, limit: Int = 60, now: Date = Date(),
        ticket: Int? = nil
    ) async -> [YapSearchSection]? {
        guard let query = YapFTSQueryBuilder(text) else { return [] }
        return await ask(.overlay, ticket) { self.sections(query, scope: scope, perSection: perSection, limit: limit, now: now, in: $0) }
    }

    /// The same, on the thread that asks.
    func searchNow(
        _ text: String, scope: YapSearchScope = .all, perSection: Int = 5, limit: Int = 60, now: Date = Date()
    ) -> [YapSearchSection] {
        guard let query = YapFTSQueryBuilder(text) else { return [] }
        return askNow(.overlay) { sections(query, scope: scope, perSection: perSection, limit: limit, now: now, in: $0) } ?? []
    }

    /// What was said, seen and saved in Ambient on any day, newest first. `during` is when a place or an
    /// app in the query was, and what is left of the query without it (`AmbientTraceCoalescer.search`).
    func searchAmbient(
        _ text: String, during: (spans: [ClosedRange<Double>], rest: String)? = nil, limit: Int = 150,
        calendar: Calendar = .current, ticket: Int? = nil
    ) async -> AmbientResults? {
        let query = YapFTSQueryBuilder(text)
        guard query != nil || during != nil else { return AmbientResults() }
        return await ask(.ambient, ticket) { self.ambient(query, during: during, limit: limit, calendar: calendar, in: $0) }
    }

    func searchAmbientNow(
        _ text: String, during: (spans: [ClosedRange<Double>], rest: String)? = nil, limit: Int = 150,
        calendar: Calendar = .current
    ) -> AmbientResults {
        let query = YapFTSQueryBuilder(text)
        return askNow(.ambient) { ambient(query, during: during, limit: limit, calendar: calendar, in: $0) } ?? AmbientResults()
    }

    /// The sessions with every word of `text` somewhere in them, newest first.
    func sessionIDs(matching text: String, limit: Int) -> [String] {
        guard let query = YapFTSQueryBuilder(text), open() else { return [] }
        // Not in a lane: several of these are asked for at once, and each is wanted.
        return reader.sync { read { ids(query, limit: limit, in: $0) } } ?? []
    }

    /// `rule` holds for every row that says a session has a word, and for the session itself.
    private static func sessionsSQL(_ query: YapFTSQueryBuilder, rule: String) -> String {
        let one = """
            SELECT i.session_id FROM search_fts JOIN search_items i ON i.rowid = search_fts.rowid
            WHERE search_fts MATCH ? AND i.source_key >= 'session:' AND i.source_key < 'session;'\(rule)
            """
        return """
            SELECT i.session_id FROM search_items i
            WHERE i.kind = 2\(rule) AND i.session_id IN (\(query.clauses.map { _ in one }.joined(separator: " INTERSECT ")))
            ORDER BY i.timestamp_epoch DESC LIMIT ?;
            """
    }

    private func ids(_ query: YapFTSQueryBuilder, limit: Int, in db: YapSearchDatabase) -> [String]? {
        // An identifier does not say what it was found by. When the vault was locked, or Ambient withheld,
        // while this was being looked for, it is looked for again.
        for _ in 0..<3 {
            let rule = allowed()
            var found: [String] = []
            guard db.query(
                Self.sessionsSQL(query, rule: rule),
                query.clauses.map(YapSearchDatabase.Value.text) + [.int(Int64(max(1, limit)))],
                // Each number of words is a statement of its own: only the ones that are typed are kept.
                keep: query.clauses.count <= 4,
                row: { row in
                    found.append(row.text(0))
                    return true
                })
            else { return nil }
            guard rule == allowed() else { continue }
            let now = state.withLock { shared }
            return found.filter {
                now.withheld[$0] == nil && !now.forgotten.contains($0) && !isSealed($0) && !isGone($0)
            }
        }
        return nil
    }

    // MARK: On the reader

    private struct Match {
        var rowid: Int64
        var kind: YapSearchKind
        var isAmbient: Bool
        var timestamp: Double
        var score = 0.0
    }

    /// With more than this it is a word that is nearly everywhere, and how often it is said in a turn
    /// tells nothing. Then the newest come first, and SQLite picks them: only what may be shown is read.
    private static let rankedMatches = 1_500

    private func condition(_ scope: YapSearchScope) -> String {
        let kinds: String = switch scope {
        case .all: ""
        case .ambient: " AND i.is_ambient = 1"
        case .meetings: " AND i.is_ambient = 0 AND i.kind IN (1, 2, 4)"
        case .visuals: " AND i.kind = 3"
        case .dictations: " AND i.kind = 5"
        case .people: " AND i.kind = 7"
        }
        return kinds + allowed()
    }

    /// What `match` finds in `scope`: the newest `limit`, or all of it in no order.
    private func matches(
        _ match: String, scope: YapSearchScope, spans: [ClosedRange<Double>]? = nil, newest limit: Int? = nil,
        in db: YapSearchDatabase
    ) -> [Match]? {
        collect("""
            SELECT i.rowid, i.kind, i.is_ambient, i.timestamp_epoch
            FROM search_fts JOIN search_items i ON i.rowid = search_fts.rowid
            WHERE search_fts MATCH ?\(condition(scope))\(Self.within(spans))\(limit.map { " ORDER BY i.timestamp_epoch DESC LIMIT \($0)" } ?? "");
            """, [.text(match)], keep: spans == nil, in: db)
    }

    /// How many there are of each kind.
    private func counts(_ match: String, scope: YapSearchScope, in db: YapSearchDatabase) -> [YapSearchScope: Int]? {
        var totals: [YapSearchScope: Int] = [:]
        let done = db.query("""
            SELECT i.kind, i.is_ambient, count(*) FROM search_fts JOIN search_items i ON i.rowid = search_fts.rowid
            WHERE search_fts MATCH ?\(condition(scope)) GROUP BY i.kind, i.is_ambient;
            """, [.text(match)]) { row in
            if let kind = YapSearchKind(rawValue: row.int(0)) {
                totals[.section(of: kind, isAmbient: row.int(1) != 0), default: 0] += row.int(2)
            }
            return true
        }
        return done ? totals : nil
    }

    /// Whether more is found than is worth ranking. Stops counting there.
    private func isBroad(_ match: String, in db: YapSearchDatabase) -> Bool? {
        var count = 0
        let done = db.query(
            "SELECT count(*) FROM (SELECT 1 FROM search_fts WHERE search_fts MATCH ? LIMIT \(Self.rankedMatches + 1));", [.text(match)]) {
            count = $0.int(0)
            return true
        }
        return done ? count > Self.rankedMatches : nil
    }

    private func collect(
        _ sql: String, _ values: [YapSearchDatabase.Value], keep: Bool, in db: YapSearchDatabase
    ) -> [Match]? {
        var found: [Match] = []
        let done = db.query(sql, values, keep: keep) { row in
            guard let kind = YapSearchKind(rawValue: row.int(1)) else { return true }
            found.append(Match(rowid: row.int64(0), kind: kind, isAmbient: row.int(2) != 0, timestamp: row.double(3)))
            return true
        }
        return done ? found : nil
    }

    /// What `readable` turns away anyway, left out before it is counted.
    private func allowed() -> String {
        let now = state.withLock { shared }
        return (now.isVaultLocked ? " AND i.kind <> 7 AND NOT (i.is_ambient = 1 AND i.kind IN (3, 4))" : "")
            + (now.withheldAmbient > 0 ? " AND i.is_ambient = 0" : "")
    }

    private static func within(_ spans: [ClosedRange<Double>]?) -> String {
        guard let spans else { return "" }
        // One that has no end is written as one that ends long after everything: `inf` is no number to SQLite.
        func number(_ bound: Double) -> Double { min(max(bound, -1e12), 1e12) }
        let each = spans.filter { !$0.lowerBound.isNaN && !$0.upperBound.isNaN }.prefix(200).map {
            "i.timestamp_epoch BETWEEN \(number($0.lowerBound)) AND \(number($0.upperBound))"
        }
        return " AND (\(each.isEmpty ? "0" : each.joined(separator: " OR ")))"
    }

    private func sections(
        _ query: YapFTSQueryBuilder, scope: YapSearchScope, perSection: Int, limit: Int, now: Date, in db: YapSearchDatabase
    ) -> [YapSearchSection]? {
        guard let isEverywhere = isBroad(query.match, in: db) else { return nil }
        // A few more than are shown, for those that turn out to be sealed.
        let shown = scope == .all ? perSection : limit
        let scopes = scope == .all ? YapSearchScope.allCases.filter { $0 != .all } : [scope]
        // What is looked for under one scope is all of it, and under All each has its own.
        func section(_ match: Match) -> YapSearchScope {
            scope == .all ? .section(of: match.kind, isAmbient: match.isAmbient) : scope
        }
        var found: [Match] = []
        var totals: [YapSearchScope: Int] = [:]
        var ranks: [Int64: Double] = [:]
        // What is called that comes before what was said in it.
        guard let titled = matches(
            "{title} : (\(query.clauses.joined(separator: " ")))", scope: scope, newest: 100, in: db)
        else { return nil }
        if isEverywhere {
            // The newest of everything, what has it in its title, and the newest of the kinds that are
            // not among them.
            guard let every = counts(query.match, scope: scope, in: db),
                  let newest = matches(query.match, scope: scope, newest: max(200, shown + 10), in: db)
            else { return nil }
            totals = scope == .all ? every : [scope: every.values.reduce(0, +)]
            var seen = Set<Int64>()
            found = (newest + titled).filter { seen.insert($0.rowid).inserted }
            for (one, count) in totals where scope == .all && found.lazy.filter({ section($0) == one }).count < min(count, shown + 10) {
                guard let more = matches(query.match, scope: one, newest: shown + 10, in: db) else { return nil }
                found += more.filter { section($0) == one && seen.insert($0.rowid).inserted }
            }
        } else {
            guard let all = matches(query.match, scope: scope, in: db) else { return nil }
            guard !all.isEmpty else { return apart(query, scope: scope, limit: limit, in: db) }
            guard db.query(
                "SELECT rowid, bm25(search_fts, 3.0, 2.0, 1.0, 0.5) FROM search_fts WHERE search_fts MATCH ?;", [.text(query.match)],
                row: { row in
                    ranks[row.int64(0)] = row.double(1)
                    return true
                }) else { return nil }
            found = all
            for one in all { totals[section(one), default: 0] += 1 }
        }
        for one in titled { ranks[one.rowid, default: 0] -= 4 }
        for i in found.indices {
            let weeks = max(0, now.timeIntervalSince1970 - found[i].timestamp) / 604_800
            found[i].score = (ranks[found[i].rowid] ?? 0) - 1.5 / (1 + weeks)
        }
        found.sort { $0.score != $1.score ? $0.score < $1.score : $0.timestamp > $1.timestamp }

        let groups = Dictionary(grouping: found, by: section)
        let chosen = scopes.compactMap { one in groups[one].map { (scope: one, all: $0.prefix(shown + 10)) } }
        guard let hits = hydrate(chosen.flatMap { $0.all.map(\.rowid) }, match: query.match, in: db) else { return nil }
        let shownHits = Dictionary(readable(Array(hits.values)).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        return chosen.compactMap { group in
            let kept = group.all.compactMap { hits[$0.rowid].flatMap { shownHits[$0.uid] } }
            guard !kept.isEmpty else { return nil }
            return YapSearchSection(
                scope: group.scope, hits: Array(kept.prefix(shown)), total: (totals[group.scope] ?? kept.count) - (group.all.count - kept.count))
        }
    }

    /// No turn and no title has all the words, but these sessions do, some here and some there.
    private func apart(
        _ query: YapFTSQueryBuilder, scope: YapSearchScope, limit: Int, in db: YapSearchDatabase
    ) -> [YapSearchSection]? {
        guard query.clauses.count > 1, [.all, .ambient, .meetings].contains(scope) else { return [] }
        guard let sessions = ids(query, limit: limit, in: db) else { return nil }
        guard !sessions.isEmpty else { return [] }
        let holes = sessions.map { _ in "?" }.joined(separator: ",")
        guard let rows = collect(
            "SELECT i.rowid, i.kind, i.is_ambient, i.timestamp_epoch FROM search_items i WHERE i.uid IN (\(holes))\(allowed()) ORDER BY i.timestamp_epoch DESC;",
            sessions.map { .text("mm:\($0)") }, keep: false, in: db),
            let hits = hydrate(rows.map(\.rowid), match: nil, in: db)
        else { return nil }
        let shown = readable(rows.compactMap { hits[$0.rowid] })
        return [YapSearchScope.ambient, .meetings].filter { scope == .all || scope == $0 }.compactMap { one in
            let own = shown.filter { $0.scope == one }
            return own.isEmpty ? nil : YapSearchSection(scope: one, hits: own, total: own.count)
        }
    }

    private func ambient(
        _ query: YapFTSQueryBuilder?, during: (spans: [ClosedRange<Double>], rest: String)?, limit: Int, calendar: Calendar,
        in db: YapSearchDatabase
    ) -> AmbientResults? {
        var found: [Match] = []
        var expression: [Int64: String?] = [:]
        var total = 0
        func take(_ matches: [Match], _ match: String?) {
            for one in matches {
                expression[one.rowid] = .some(match)
                found.append(one)
            }
        }
        if let query {
            guard let newest = matches(query.match, scope: .ambient, newest: limit, in: db) else { return nil }
            take(newest, query.match)
            total = newest.count
            if total == limit {
                guard let every = counts(query.match, scope: .ambient, in: db) else { return nil }
                total = every.values.reduce(0, +)
            }
        }
        if let during {
            if let rest = YapFTSQueryBuilder(during.rest) {
                guard let there = matches(rest.match, scope: .ambient, spans: during.spans, in: db) else { return nil }
                let more = there.filter { expression[$0.rowid] == nil }
                total += more.count
                take(more, rest.match)
            } else {
                guard let there = collect("""
                    SELECT i.rowid, i.kind, i.is_ambient, i.timestamp_epoch FROM search_items i
                    WHERE i.kind = 0\(allowed())\(Self.within(during.spans)) ORDER BY i.timestamp_epoch DESC LIMIT \(limit);
                    """, [], keep: false, in: db)
                else { return nil }
                let more = there.filter { expression[$0.rowid] == nil }
                total += more.count
                take(more, nil)
            }
        }
        if found.isEmpty, let query {
            guard let some = apart(query, scope: .ambient, limit: limit, in: db) else { return nil }
            let hits = some.flatMap(\.hits)
            return AmbientResults(days: Self.days(hits, calendar: calendar), total: hits.count)
        }
        found.sort { $0.timestamp != $1.timestamp ? $0.timestamp > $1.timestamp : $0.rowid > $1.rowid }
        let chosen = found.prefix(limit)
        var hits: [Int64: YapSearchHit] = [:]
        for (match, rows) in Dictionary(grouping: chosen, by: { expression[$0.rowid] ?? nil }) {
            guard let some = hydrate(rows.map(\.rowid), match: match, in: db) else { return nil }
            hits.merge(some) { a, _ in a }
        }
        let shown = readable(chosen.compactMap { hits[$0.rowid] })
        return AmbientResults(
            days: Self.days(shown, calendar: calendar), total: total - (chosen.count - shown.count))
    }

    /// `hits`, newest first, by the days as this Mac counts them now, wherever it was when they were heard.
    private static func days(_ hits: [YapSearchHit], calendar: Calendar) -> [YapSearchDay] {
        var days: [YapSearchDay] = []
        for hit in hits {
            let day = calendar.startOfDay(for: hit.date)
            if days.last?.day == day { days[days.count - 1].hits.append(hit) } else { days.append(YapSearchDay(day: day, hits: [hit])) }
        }
        return days
    }

    /// The rows to show, with what matched marked. Only these get a snippet: it reads the whole text.
    private func hydrate(_ rowids: [Int64], match: String?, in db: YapSearchDatabase) -> [Int64: YapSearchHit]? {
        guard !rowids.isEmpty else { return [:] }
        // Before the rows are read: one that is withdrawn from here on is turned away.
        let asOf = state.withLock { shared.withdrawals }
        let list = rowids.map(String.init).joined(separator: ",")
        let columns = "i.rowid, i.uid, i.kind, i.is_ambient, i.session_id, i.item_id, i.day_key, i.timestamp_epoch, i.offset_seconds, i.speaker, i.title, i.subtitle, i.context"
        let turn = "CASE WHEN i.kind < 2 THEN i.body ELSE '' END"
        let sql = match == nil
            ? "SELECT \(columns), substr(i.body, 1, 160), i.title, i.speaker, \(turn) FROM search_items i WHERE i.rowid IN (\(list));"
            : """
            SELECT \(columns), snippet(search_fts, 2, char(2), char(3), '…', 16), snippet(search_fts, 0, char(2), char(3), '…', 12),
                   snippet(search_fts, 1, char(2), char(3), '…', 8), \(turn)
            FROM search_fts JOIN search_items i ON i.rowid = search_fts.rowid
            WHERE search_fts MATCH ? AND +search_fts.rowid IN (\(list));
            """
        var hits: [Int64: YapSearchHit] = [:]
        guard db.query(sql, match.map { [.text($0)] } ?? [], keep: false, row: { row in
            guard let kind = YapSearchKind(rawValue: row.int(2)) else { return true }
            hits[row.int64(0)] = YapSearchHit(
                uid: row.text(1), kind: kind, isAmbient: row.int(3) != 0, sessionID: row.optionalText(4),
                itemID: row.text(5), dayKey: row.text(6), timestamp: row.double(7), offset: row.double(8),
                speaker: row.text(9), title: row.text(10), subtitle: row.text(11), context: row.text(12),
                bodySnippet: row.text(13), titleSnippet: row.text(14), speakerSnippet: row.text(15), turnText: row.text(16),
                asOf: asOf)
            return true
        }) else { return nil }
        return hits
    }

    // MARK: - For Makima

    /// Whole rows, the newest first: turns, what was noted of a session, pictures and marks. Nil when something was
    /// withheld meanwhile. `rule` is one more condition, with its `values`.
    func makimaHits(
        _ rule: String, _ values: [YapSearchDatabase.Value], _ spans: [ClosedRange<Double>]?, limit: Int
    ) async -> [YapSearchHit]? {
        await ask(.makima, nil) { [self] db in
            let asOf = state.withLock { shared.withdrawals }
            var hits: [YapSearchHit] = []
            guard db.query("""
                SELECT i.uid, i.kind, i.is_ambient, i.session_id, i.item_id, i.day_key, i.timestamp_epoch, i.offset_seconds, i.speaker, i.title,
                       i.subtitle, i.context, i.body
                FROM search_items i WHERE i.kind IN (0, 1, 2, 3, 4, 5, 7)\(rule)\(allowed())\(Self.within(spans))
                ORDER BY i.timestamp_epoch DESC LIMIT \(limit);
                """, values, keep: false, row: { row in
                    guard let kind = YapSearchKind(rawValue: row.int(1)) else { return true }
                    hits.append(YapSearchHit(
                        uid: row.text(0), kind: kind, isAmbient: row.int(2) != 0, sessionID: row.optionalText(3), itemID: row.text(4),
                        dayKey: row.text(5), timestamp: row.double(6), offset: row.double(7), speaker: row.text(8), title: row.text(9),
                        subtitle: row.text(10), context: row.text(11), bodySnippet: row.text(12), titleSnippet: "", speakerSnippet: "",
                        turnText: kind.isTurn ? row.text(12) : "", asOf: asOf))
                    return true
                }) else { return nil }
            return readable(hits)
        }
    }

    // MARK: - For tests

    /// How many rows there are, of one session or in all, on the disk itself.
    func rowCount(session: String? = nil) -> Int {
        syncOnWriter {
            guard let db = openWriter() else { return 0 }
            var count = 0
            db.query(
                "SELECT count(*) FROM search_items WHERE ?1 = '' OR session_id = ?1;", [.text(session ?? "")],
                row: { count = $0.int(0); return true })
            return count
        }
    }

    /// Puts `items` in as `source`, as `update` does.
    func write(_ items: [YapSearchItem], as source: String) { update(source) { _ in items } }

    /// Returns once everything that was asked for before has been written.
    func waitForWrites() { writer.sync {} }

    /// How many statements the connection that reads holds on to.
    var keptStatements: Int { reader.sync { readerDB?.keptStatements ?? 0 } }

    func pragma(_ name: String) -> String? { syncOnWriter { openWriter()?.value("PRAGMA \(name);") } }
}

// MARK: - SQLite

/// One connection, used on one queue. Statements are kept between queries.
final class YapSearchDatabase {
    enum Value {
        case text(String)
        case int(Int64)
        case double(Double)
        case null
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }
        func int64(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
        func optionalText(_ column: Int32) -> String? { sqlite3_column_text(statement, column).map { String(cString: $0) } }
        func text(_ column: Int32) -> String { optionalText(column) ?? "" }
    }

    let handle: OpaquePointer
    var erasesDeletedWords = false
    /// Rows were deleted in the transaction that is open.
    var hasDeleted = false
    private(set) var isDamaged = false
    private var statements: [String: OpaquePointer] = [:]
    var keptStatements: Int { statements.count }
    private var isClosed = false
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Only this user can read the file, from the moment it is there. SQLite gives its log and its
    /// shared memory the same permissions.
    init?(writing url: URL) {
        let descriptor = Darwin.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        fchmod(descriptor, 0o600)
        Darwin.close(descriptor)
        guard let handle = Self.open(url, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX) else { return nil }
        self.handle = handle
        sqlite3_busy_timeout(handle, 2_000)
    }

    init?(reading url: URL) {
        guard let handle = Self.open(url, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX) else { return nil }
        self.handle = handle
        sqlite3_busy_timeout(handle, 250)
        run("PRAGMA query_only = ON; PRAGMA temp_store = MEMORY; PRAGMA cache_size = -4000; PRAGMA mmap_size = 33554432;")
    }

    private static func open(_ url: URL, _ flags: Int32) -> OpaquePointer? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            return nil
        }
        return handle
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        statements.values.forEach { sqlite3_finalize($0) }
        statements = [:]
        sqlite3_close_v2(handle)
    }

    var isInTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }
    /// Rows the last statement changed, without those its triggers did.
    var changes: Int { Int(sqlite3_changes(handle)) }

    private func note(_ code: Int32) {
        if [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF) { isDamaged = true }
    }

    /// Statements without values.
    @discardableResult
    func run(_ sql: String) -> Bool {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        note(code)
        return code == SQLITE_OK
    }

    func value(_ sql: String) -> String? {
        var value: String?
        query(sql, [], keep: false, row: { value = $0.optionalText(0); return false })
        return value
    }

    func execute(_ sql: String, _ values: [Value]) -> Bool { query(sql, values, row: { _ in true }) }

    /// Calls `row` for each row until it returns false. False when the query failed or was interrupted.
    @discardableResult
    func query(_ sql: String, _ values: [Value], keep: Bool = true, row: (Row) -> Bool) -> Bool {
        let statement: OpaquePointer
        if let known = statements[sql] { statement = known } else {
            var prepared: OpaquePointer?
            let code = sqlite3_prepare_v3(handle, sql, -1, keep ? UInt32(SQLITE_PREPARE_PERSISTENT) : 0, &prepared, nil)
            note(code)
            guard code == SQLITE_OK, let prepared else {
                sqlite3_finalize(prepared)
                return false
            }
            statement = prepared
            if keep { statements[sql] = prepared }
        }
        defer {
            if keep {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            } else {
                sqlite3_finalize(statement)
            }
        }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .text(let text): sqlite3_bind_text(statement, position, text, -1, Self.transient)
            case .int(let number): sqlite3_bind_int64(statement, position, number)
            case .double(let number): sqlite3_bind_double(statement, position, number)
            case .null: sqlite3_bind_null(statement, position)
            }
        }
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return true }
            guard code == SQLITE_ROW else {
                note(code)
                return false
            }
            if !row(Row(statement: statement)) { return true }
        }
    }
}
