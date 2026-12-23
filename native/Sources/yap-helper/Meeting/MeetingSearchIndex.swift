import Foundation
import SQLite3

/// Rebuildable `libsqlite3` + FTS5 full-text search & listing cache (`Meetings/meetings.sqlite`).
///
/// The canonical source of truth remains each session folder (`transcript.json`, `summary.json`,
/// `notes.md`). If the database is missing or corrupt, it rebuilds cleanly from disk on demand,
/// keeping search and listing `< 10 ms` across thousands of meetings and ambient episodes.
final class MeetingSearchIndex: @unchecked Sendable {
    static let shared = MeetingSearchIndex(
        databaseURL: MeetingStore.rootDirectory.appendingPathComponent("meetings.sqlite"),
        semantics: YapSemanticSearchIndex(provider: YapAppleEmbeddings.shared),
        slides: AmbientLocalAttachmentStore.rootDirectory
    )

    let databaseURL: URL
    /// The same sessions by what they mean. In memory only, and it forgets a session the moment
    /// its words change or leave this index: sealed, forgotten or deleted.
    let semantics: YapSemanticSearchIndex?
    /// Where slides are kept. Their words are looked up there and are never in this database.
    let slides: URL?
    /// Posted by the index, on whatever thread it is on, when it forgot a session or its words.
    static let didForget = Notification.Name("yap.meetingSearchIndex.didForget")
    private let lock = NSLock()
    private var db: OpaquePointer?

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(databaseURL: URL, semantics: YapSemanticSearchIndex? = nil, slides: URL? = nil) {
        self.databaseURL = databaseURL
        self.semantics = semantics
        self.slides = slides
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
        lock.unlock()
    }

    private func openLocked() -> OpaquePointer? {
        if let db { return db }
        let parent = databaseURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(databaseURL.path, &handle, flags, nil) != SQLITE_OK {
            if let handle { sqlite3_close(handle) }
            // Corrupt file: unlink and recreate fresh.
            try? FileManager.default.removeItem(at: databaseURL)
            guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
                return nil
            }
            self.db = handle
        } else {
            self.db = handle
        }

        let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS sessions (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            created_at TEXT NOT NULL,
            duration_seconds REAL NOT NULL,
            speaker_names TEXT NOT NULL,
            sound_labels TEXT NOT NULL,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            is_ambient INTEGER NOT NULL DEFAULT 0,
            mtime REAL NOT NULL DEFAULT 0
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS sessions_fts USING fts5(
            id UNINDEXED,
            title,
            speaker_names,
            sound_labels,
            body,
            tokenize = 'unicode61'
        );
        """
        if sqlite3_exec(self.db, schema, nil, nil, nil) != SQLITE_OK {
            sqlite3_close(self.db)
            self.db = nil
            try? FileManager.default.removeItem(at: databaseURL)
            return nil
        }
        return self.db
    }

    /// The words each session was last saved with here, as a hash. A page has them only once the
    /// library has been read again.
    private var saved: [String: Int] = [:]

    /// Whether `record` still has the words from before the last time its session was saved.
    func isBehind(_ record: MeetingSessionRecord) -> Bool {
        lock.lock()
        let version = saved[record.id]
        lock.unlock()
        return version != nil && version != MeetingSemanticSearch.text(of: record).hashValue
    }

    /// The words of a session changed to `record`'s, or it went.
    private func forget(_ id: String, now record: MeetingSessionRecord? = nil) {
        let version = record.map { MeetingSemanticSearch.text(of: $0).hashValue }
        lock.lock()
        saved[id] = version
        lock.unlock()
        semantics?.evict([id])
        NotificationCenter.default.post(name: Self.didForget, object: self)
    }

    func upsert(_ record: MeetingSessionRecord, mtime: Double = Date().timeIntervalSince1970) {
        forget(record.id, now: record)
        lock.lock()
        defer { lock.unlock() }
        guard let db = openLocked() else { return }

        let speakers = record.speakerNames.joined(separator: " ")
        let sounds = record.soundLabels.joined(separator: " ")
        let body = record.searchIndexText.isEmpty ? record.previewText : record.searchIndexText

        var stmt: OpaquePointer?
        let sql = """
        INSERT OR REPLACE INTO sessions
        (id, title, created_at, duration_seconds, speaker_names, sound_labels, is_pinned, is_ambient, mtime)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, record.id, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 2, record.title, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 3, record.createdAt, -1, Self.sqliteTransient)
            sqlite3_bind_double(stmt, 4, record.durationSeconds)
            sqlite3_bind_text(stmt, 5, speakers, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 6, sounds, -1, Self.sqliteTransient)
            sqlite3_bind_int(stmt, 7, record.isPinned ? 1 : 0)
            sqlite3_bind_int(stmt, 8, record.isAmbient ? 1 : 0)
            sqlite3_bind_double(stmt, 9, mtime)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)

        // Replace FTS5 row cleanly.
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM sessions_fts WHERE id = ?;", -1, &delStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(delStmt, 1, record.id, -1, Self.sqliteTransient)
            sqlite3_step(delStmt)
        }
        sqlite3_finalize(delStmt)

        var insStmt: OpaquePointer?
        let ftsSQL = "INSERT INTO sessions_fts (id, title, speaker_names, sound_labels, body) VALUES (?, ?, ?, ?, ?);"
        if sqlite3_prepare_v2(db, ftsSQL, -1, &insStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(insStmt, 1, record.id, -1, Self.sqliteTransient)
            sqlite3_bind_text(insStmt, 2, record.title, -1, Self.sqliteTransient)
            sqlite3_bind_text(insStmt, 3, speakers, -1, Self.sqliteTransient)
            sqlite3_bind_text(insStmt, 4, sounds, -1, Self.sqliteTransient)
            sqlite3_bind_text(insStmt, 5, body, -1, Self.sqliteTransient)
            sqlite3_step(insStmt)
        }
        sqlite3_finalize(insStmt)
    }

    func remove(id: String) {
        forget(id)
        // It leaves when it is deleted, with its slides, and when it is sealed: then they are as well.
        if let slides {
            DispatchQueue.global(qos: .utility).async { AmbientLocalAttachmentStore.sealSlides(root: slides) }
        }
        lock.lock()
        defer { lock.unlock() }
        guard let db = openLocked() else { return }

        for sql in ["DELETE FROM sessions WHERE id = ?;", "DELETE FROM sessions_fts WHERE id = ?;"] {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, id, -1, Self.sqliteTransient)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    /// Synchronizes the FTS5 index with `records` (adds/updates new sessions and prunes removed IDs).
    func sync(records: [MeetingSessionRecord]) {
        let validIds = Set(records.map(\.id))
        lock.lock()
        let existingIds: Set<String>
        if let db = openLocked() {
            var ids: Set<String> = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT id FROM sessions;", -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let cStr = sqlite3_column_text(stmt, 0) {
                        ids.insert(String(cString: cStr))
                    }
                }
            }
            sqlite3_finalize(stmt)
            existingIds = ids
        } else {
            existingIds = []
        }
        lock.unlock()

        for stale in existingIds where !validIds.contains(stale) {
            remove(id: stale)
        }
        for rec in records {
            upsert(rec)
        }
    }

    /// The sessions with a slide that has every word of `query` on it, newest slide first. Apart from
    /// `search`, whose readers look for the words in the record itself, where a slide's never are.
    func sessions(withSlidesSaying query: String) -> [String] {
        guard let slides else { return [] }
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return AmbientLocalAttachmentStore.sessions(withSlidesSaying: terms, root: slides)
    }

    /// Full-text prefix-aware FTS5 search across title, speaker names, sound labels, transcript,
    /// and notes. Returns matching session IDs ordered newest-first.
    func search(query: String, limit: Int = 200) -> [String] {
        let terms = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map { raw -> String in
                let cleaned = raw.filter { $0.isLetter || $0.isNumber }
                return cleaned.isEmpty ? "" : "\"\(cleaned)\"*"
            }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }
        let matchExpr = terms.joined(separator: " AND ")

        lock.lock()
        defer { lock.unlock() }
        guard let db = openLocked() else { return [] }

        let sql = """
        SELECT s.id
        FROM sessions_fts f
        JOIN sessions s ON s.id = f.id
        WHERE sessions_fts MATCH ?
        ORDER BY s.created_at DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        var results: [String] = []
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, matchExpr, -1, Self.sqliteTransient)
            sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 0) {
                    results.append(String(cString: cStr))
                }
            }
        }
        sqlite3_finalize(stmt)
        return results
    }
}
