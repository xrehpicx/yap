import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// The file: what is in it, and the questions that are asked of it. Ids, clocks and counters are in the
/// clear, so that they can be looked up. Words, names and keys are sealed once more with a key from the
/// Keychain: the protection of the file covers a locked iPhone, and not a Mac or a copy.
final class YapMeshStore {
    /// `PRAGMA user_version`. A file with another one is not opened, and left as it is.
    static let schemaVersion: Int64 = 1
    static let service = "com.yap-dictate.mesh"
    static let keyAccount = "db"

    let db: YapMeshDatabase

    // MARK: Opening

    /// `owner` is the identity key of whose chats these are.
    init(folder: YapMeshFolderProviding, secrets: YapperSecretStoring, owner: Data, now: Date) throws {
        let isNew = try !folder.exists()
        var key = try secrets.secret(Self.keyAccount)
        if key?.count != 32 {
            // Without its key the file says nothing, and it is not for Yap to decide that it can go.
            guard isNew, key == nil else { throw YapMesh.Failure.unreadable }
            let new = YapMesh.randomBytes(32)
            try secrets.save(new, Self.keyAccount)
            key = new
        }
        db = try YapMeshDatabase(url: folder.prepare(), key: SymmetricKey(data: key!))
        do { try check(owner: owner, now: now) } catch {
            db.close()
            throw error
        }
    }

    private func check(owner: Data, now: Date) throws {
        let version = try db.int("PRAGMA user_version")
        if version == 0 {
            try db.transaction {
                try db.execute(Self.schema)
                try setMeta("owner", owner)
                // Numbers begin here: seconds since 2020. A device that lost its chats and kept its keys
                // begins later, and does not use a number twice.
                var writer = YapMeshWriter()
                writer.number(UInt32(min(max(Int64(YapMesh.milliseconds(now) / 1_000) - 1_577_836_800, 1), 1 << 30 - 1)))
                try setMeta("epoch", writer.data)
            }
            return
        }
        guard version == Self.schemaVersion else { throw YapMesh.Failure.unsupportedVersion }
        guard let known = try meta("owner") else { throw YapMesh.Failure.unreadable }
        guard known == owner else { throw YapMesh.Failure.notYours }
    }

    func close() { db.close() }

    /// Writes what is in the log into the file, and empties the log.
    func checkpoint() { _ = try? db.all("PRAGMA wal_checkpoint(TRUNCATE)") { _ in } }

    static let schema = """
        CREATE TABLE meta (key TEXT PRIMARY KEY, sealed BLOB NOT NULL);
        CREATE TABLE conversations (
            id BLOB PRIMARY KEY, peer BLOB NOT NULL, card_sealed BLOB NOT NULL, last_sealed BLOB,
            sort_t INTEGER NOT NULL DEFAULT 0, unread INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX conversations_order ON conversations(sort_t DESC);
        CREATE TABLE ops (
            id BLOB PRIMARY KEY, conversation BLOB NOT NULL, author_device BLOB NOT NULL, seq INTEGER NOT NULL,
            hlc INTEGER NOT NULL, depth INTEGER NOT NULL, t INTEGER NOT NULL, kind INTEGER NOT NULL,
            signed_sealed BLOB NOT NULL, certificate BLOB NOT NULL, head INTEGER NOT NULL, struck INTEGER NOT NULL);
        CREATE UNIQUE INDEX ops_stream ON ops(conversation, author_device, seq);
        CREATE INDEX ops_order ON ops(conversation, t, depth, author_device, seq);
        CREATE INDEX ops_heads ON ops(conversation) WHERE head = 1;
        CREATE TABLE messages (
            id BLOB PRIMARY KEY, conversation BLOB NOT NULL, author BLOB NOT NULL, author_device BLOB NOT NULL,
            seq INTEGER NOT NULL, t INTEGER NOT NULL, depth INTEGER NOT NULL, mine INTEGER NOT NULL,
            kind INTEGER NOT NULL, body_sealed BLOB, reply_to BLOB, hidden INTEGER NOT NULL,
            state INTEGER NOT NULL DEFAULT 0, state_over INTEGER, state_at INTEGER);
        CREATE INDEX messages_thread ON messages(conversation, t, depth, author_device, seq);
        CREATE INDEX messages_waiting ON messages(conversation) WHERE mine = 1 AND state = 0;
        CREATE TABLE devices (
            device BLOB PRIMARY KEY, identity BLOB NOT NULL, certificate BLOB NOT NULL, state INTEGER NOT NULL,
            since INTEGER NOT NULL, last_link INTEGER);
        CREATE INDEX devices_of ON devices(identity);
        CREATE TABLE rosters (identity BLOB PRIMARY KEY, revision INTEGER NOT NULL, signed BLOB NOT NULL);
        CREATE TABLE sessions (
            id BLOB PRIMARY KEY, device BLOB NOT NULL, state_sealed BLOB NOT NULL, created INTEGER NOT NULL,
            archived INTEGER);
        CREATE INDEX sessions_of ON sessions(device);
        CREATE TABLE skipped_keys (
            session BLOB NOT NULL REFERENCES sessions(id) ON DELETE CASCADE, ratchet BLOB NOT NULL, n INTEGER NOT NULL,
            key_sealed BLOB NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (session, ratchet, n));
        CREATE TABLE envelopes (
            id BLOB PRIMARY KEY, for_device BLOB NOT NULL, session BLOB, source BLOB NOT NULL, bytes BLOB,
            origin INTEGER NOT NULL, expires INTEGER NOT NULL, op BLOB, added INTEGER NOT NULL,
            handed INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX envelopes_for ON envelopes(for_device, added);
        CREATE INDEX envelopes_op ON envelopes(op, for_device) WHERE op IS NOT NULL;
        CREATE TABLE refusals (op BLOB NOT NULL, device BLOB NOT NULL, count INTEGER NOT NULL, PRIMARY KEY (op, device));
        CREATE TABLE slips (
            id BLOB PRIMARY KEY, kind INTEGER NOT NULL, toward BLOB NOT NULL, signed BLOB NOT NULL, added INTEGER NOT NULL);
        CREATE INDEX slips_toward ON slips(toward, added);
        CREATE TABLE parked (
            op_id BLOB PRIMARY KEY, missing BLOB NOT NULL, content_sealed BLOB NOT NULL, added INTEGER NOT NULL);
        CREATE INDEX parked_missing ON parked(missing);
        PRAGMA user_version = 1;
        """

    // MARK: Small things

    func meta(_ key: String) throws -> Data? {
        try db.first("SELECT sealed FROM meta WHERE key = ?1", [.text(key)]) { $0.blob(0) }.map { try db.open($0, "meta", Data(key.utf8)) }
    }

    func setMeta(_ key: String, _ value: Data) throws {
        try db.run("INSERT OR REPLACE INTO meta VALUES (?1, ?2)", [.text(key), db.seal(value, "meta", Data(key.utf8))])
    }

    func epoch() throws -> UInt64 {
        guard let data = try meta("epoch") else { throw YapMesh.Failure.unreadable }
        var reader = YapMeshReader(data)
        let epoch: UInt32 = try reader.number()
        return UInt64(epoch) << 32
    }

    // MARK: Devices

    func roster(of identity: Data) throws -> YapMeshRoster? {
        try db.first("SELECT signed FROM rosters WHERE identity = ?1", [.blob(identity)]) { $0.blob(0) }.map { try YapMeshRoster(data: $0) }
    }

    /// As they were signed, by whose they are, without checking them again.
    func rosters() throws -> [(identity: Data, signed: Data)] {
        try db.all("SELECT identity, signed FROM rosters ORDER BY identity") { ($0.blob(0), $0.blob(1)) }
    }

    func save(_ roster: YapMeshRoster) throws {
        try db.run(
            "INSERT OR REPLACE INTO rosters VALUES (?1, ?2, ?3)",
            [.blob(roster.identityKey), .int(Int64(roster.revision)), .blob(roster.data)])
    }

    struct Device {
        let identity: Data
        let entry: YapMeshRoster.Entry
        var id: Data { entry.device }
    }

    private static func device(_ row: YapMeshDatabase.Row) throws -> Device {
        Device(
            identity: row.blob(0),
            entry: YapMeshRoster.Entry(
                certificate: try YapperDeviceCert(data: row.blob(1)),
                state: YapMeshRoster.State(rawValue: UInt8(clamping: row.int(2))) ?? .removed, since: row.number(3)))
    }

    func device(_ id: Data) throws -> Device? {
        try db.first("SELECT identity, certificate, state, since FROM devices WHERE device = ?1", [.blob(id)], Self.device)
    }

    func devices(of identity: Data) throws -> [Device] {
        try db.all(
            "SELECT identity, certificate, state, since FROM devices WHERE identity = ?1 ORDER BY device", [.blob(identity)], Self.device)
    }

    func save(_ entry: YapMeshRoster.Entry, of identity: Data) throws {
        try db.run(
            """
            INSERT INTO devices (device, identity, certificate, state, since) VALUES (?1, ?2, ?3, ?4, ?5)
            ON CONFLICT(device) DO UPDATE SET certificate = ?3, state = ?4, since = ?5 WHERE identity = ?2
            """,
            [.blob(entry.device), .blob(identity), .blob(entry.certificate.data), .int(Int64(entry.state.rawValue)), .number(entry.since)])
    }

    // MARK: Sessions

    func ratchet(_ id: Data) throws -> (ratchet: YapMeshRatchet, device: Data)? {
        try db.first("SELECT state_sealed, device FROM sessions WHERE id = ?1", [.blob(id)]) { ($0.blob(0), $0.blob(1)) }.map {
            (try YapMeshRatchet(data: db.open($0.0, "sessions", id)), $0.1)
        }
    }

    /// The one to send with. Two devices that began at once both end up with the same.
    func sendingRatchet(to device: Data) throws -> YapMeshRatchet? {
        for id in try db.all(
            "SELECT id FROM sessions WHERE device = ?1 AND archived IS NULL ORDER BY id", [.blob(device)], { $0.blob(0) }) {
            if let found = try ratchet(id)?.ratchet, found.canSend { return found }
        }
        return nil
    }

    func save(_ ratchet: YapMeshRatchet, with device: Data, now: Date) throws {
        try db.run(
            """
            INSERT INTO sessions (id, device, state_sealed, created) VALUES (?1, ?2, ?3, ?4)
            ON CONFLICT(id) DO UPDATE SET state_sealed = ?3
            """,
            [.blob(ratchet.id), .blob(device), db.seal(ratchet.data, "sessions", ratchet.id), .date(now)])
    }

    func skippedKey(_ session: Data, _ ratchet: Data, _ number: UInt32) throws -> Data? {
        try db.first(
            "SELECT key_sealed FROM skipped_keys WHERE session = ?1 AND ratchet = ?2 AND n = ?3",
            [.blob(session), .blob(ratchet), .int(Int64(number))]) { $0.blob(0) }
            .map { try db.open($0, "skipped_keys", Self.place(session, ratchet, number)) }
    }

    /// Which key it is, down to its number: no two can change places.
    private static func place(_ session: Data, _ ratchet: Data, _ number: UInt32) -> Data {
        var writer = YapMeshWriter()
        writer.raw(session)
        writer.raw(ratchet)
        writer.number(number)
        return writer.data
    }

    func settle(_ opened: YapMeshRatchet.Opened, _ session: Data, now: Date) throws {
        if let used = opened.used {
            try db.run(
                "DELETE FROM skipped_keys WHERE session = ?1 AND ratchet = ?2 AND n = ?3",
                [.blob(session), .blob(used.ratchet), .int(Int64(used.number))])
        }
        guard !opened.skipped.isEmpty else { return }
        for key in opened.skipped {
            try db.run(
                "INSERT OR REPLACE INTO skipped_keys VALUES (?1, ?2, ?3, ?4, ?5)",
                [.blob(session), .blob(key.ratchet), .int(Int64(key.number)),
                 db.seal(key.key, "skipped_keys", Self.place(session, key.ratchet, key.number)), .date(now)])
        }
        try db.run(
            """
            DELETE FROM skipped_keys WHERE rowid IN (
                SELECT rowid FROM skipped_keys WHERE session = ?1 ORDER BY at DESC, rowid DESC LIMIT -1 OFFSET \(YapMeshRatchet.maxSkipped))
            """, [.blob(session)])
    }

    // MARK: Ops

    func hasOp(_ id: Data) throws -> Bool { try db.int("SELECT COUNT(*) FROM ops WHERE id = ?1", [.blob(id)]) > 0 }

    /// `t` and depth of an op that is here.
    func standing(_ id: Data) throws -> (time: UInt64, depth: UInt64)? {
        try db.first("SELECT t, depth FROM ops WHERE id = ?1", [.blob(id)]) { ($0.number(0), $0.number(1)) }
    }

    func op(_ id: Data) throws -> (op: YapMeshOp, certificate: YapperDeviceCert)? {
        try db.first("SELECT signed_sealed, certificate FROM ops WHERE id = ?1", [.blob(id)]) { ($0.blob(0), $0.blob(1)) }.map {
            (try YapMeshOp(data: db.open($0.0, "ops", id)), try YapperDeviceCert(data: $0.1))
        }
    }

    /// How many there are of one beginning of a device's numbers.
    func count(_ stream: YapMeshKnown.Stream, in conversation: Data) throws -> Int64 {
        let base = UInt64(stream.epoch) << 32
        return try db.int(
            "SELECT COUNT(*) FROM ops WHERE conversation = ?1 AND author_device = ?2 AND seq > ?3 AND seq <= ?4",
            [.blob(conversation), .blob(stream.device), .number(base), .number(base + UInt64(UInt32.max))])
    }

    /// Those that nothing has been written after yet, the latest first.
    func heads(_ conversation: Data) throws -> [(id: Data, device: Data)] {
        try db.all(
            "SELECT id, author_device FROM ops WHERE conversation = ?1 AND head = 1 ORDER BY t DESC, depth DESC, id",
            [.blob(conversation)]) { ($0.blob(0), $0.blob(1)) }
    }

    /// Every op of a chat in its order, for the tests that compare two devices.
    func order(_ conversation: Data) throws -> [YapMeshPlace] {
        try db.all(
            "SELECT t, depth, author_device, seq, id FROM ops WHERE conversation = ?1 ORDER BY t, depth, author_device, seq, id",
            [.blob(conversation)]) {
                YapMeshPlace(time: $0.number(0), depth: $0.number(1), device: $0.blob(2), seq: $0.number(3), id: $0.blob(4))
            }
    }

    /// An op stands on what came before it, one of the same device among them, so what is here of a device
    /// has no gaps.
    func known(_ conversation: Data) throws -> YapMeshKnown {
        var known = YapMeshKnown(conversation: conversation, streams: [:])
        for (stream, count) in try db.all(
            "SELECT author_device, seq >> 32, COUNT(*) FROM ops WHERE conversation = ?1 GROUP BY 1, 2", [.blob(conversation)], {
                (YapMeshKnown.Stream(device: $0.blob(0), epoch: UInt32(clamping: $0.int(1))), UInt32(clamping: $0.int(2)))
            }) { known.streams[stream] = count }
        return known
    }

    // MARK: Chats

    struct Chat {
        let id: Data
        let peer: Data
        let card: YapperCard
    }

    func chat(_ id: Data) throws -> Chat? {
        try db.first("SELECT peer, card_sealed FROM conversations WHERE id = ?1", [.blob(id)]) { ($0.blob(0), $0.blob(1)) }.map {
            Chat(id: id, peer: $0.0, card: try YapperCard(data: db.open($0.1, "conversations", id)))
        }
    }

    func chatIDs() throws -> [Data] { try db.all("SELECT id FROM conversations ORDER BY id") { $0.blob(0) } }

    func save(chat id: Data, with card: YapperCard) throws {
        try db.run(
            """
            INSERT INTO conversations (id, peer, card_sealed) VALUES (?1, ?2, ?3)
            ON CONFLICT(id) DO UPDATE SET card_sealed = ?3
            """, [.blob(id), .blob(card.identityKey), db.seal(card.data, "conversations", id)])
    }

    /// The last line of the list, worked out from the messages.
    func refresh(_ conversation: Data) throws {
        let last = try db.first(
            """
            SELECT id, mine, kind, body_sealed, t FROM messages WHERE conversation = ?1 AND hidden = 0
            ORDER BY t DESC, depth DESC, author_device DESC, seq DESC LIMIT 1
            """, [.blob(conversation)]) { ($0.blob(0), $0.int(1), $0.int(2), $0.isNull(3) ? nil : $0.blob(3), $0.int(4)) }
        var preview = YapMeshDatabase.Value.null
        if let last {
            var plain = Data([UInt8(last.1)])
            if last.2 == Int64(YapMeshOpKind.text.rawValue), let sealed = last.3 {
                let text = try YapMeshText(body: db.open(sealed, "messages", last.0)).text
                plain += Data(text.prefix(120).utf8)
            }
            preview = try db.seal(plain, "last", conversation)
        }
        try db.run(
            "UPDATE conversations SET last_sealed = ?2, sort_t = ?3 WHERE id = ?1", [.blob(conversation), preview, .int(last?.4 ?? 0)])
    }

    func conversations() throws -> [YapMeshConversation] {
        try db.all(
            "SELECT id, peer, card_sealed, last_sealed, sort_t, unread FROM conversations ORDER BY sort_t DESC, id") { row in
                (row.blob(0), row.blob(1), row.blob(2), row.isNull(3) ? nil : row.blob(3), row.number(4), Int(row.int(5)))
            }.map { id, peer, card, last, time, unread in
                let preview = try last.map { try db.open($0, "last", id) }
                return YapMeshConversation(
                    id: id, peer: YapperID.id(of: peer), title: try YapperCard(data: db.open(card, "conversations", id)).name,
                    lastMessage: preview.map {
                        YapMeshMessagePreview(isMine: $0.first == 1, text: String(decoding: $0.dropFirst(), as: UTF8.self))
                    },
                    unreadCount: unread, sortTime: time)
            }
    }

    /// The last `limit` of a chat, the oldest first.
    func messages(_ conversation: Data, limit: Int) throws -> [YapMeshMessage] {
        try db.all(
            """
            SELECT id, author, author_device, t, mine, kind, body_sealed, reply_to, state, state_over, state_at,
                EXISTS (SELECT 1 FROM envelopes WHERE op = messages.id AND handed = 1)
            FROM messages WHERE conversation = ?1 AND hidden = 0
            ORDER BY t DESC, depth DESC, author_device DESC, seq DESC, id DESC LIMIT ?2
            """, [.blob(conversation), .int(Int64(limit))]) { row in
                let id = row.blob(0), isMine = row.int(4) == 1
                var body = YapMeshMessage.Body.unsupported
                if row.int(5) == Int64(YapMeshOpKind.text.rawValue) {
                    body = .text(try YapMeshText(body: db.open(row.blob(6), "messages", id)).text)
                }
                let state: YapMeshDeliveryState
                switch row.int(8) {
                case 1:
                    state = .delivered(
                        over: YapMeshTransportKind(rawValue: Int(row.int(9))) ?? .lan, at: YapMesh.date(row.number(10)))
                case 2: state = .notSent(.refused)
                default: state = .waiting(on: row.int(11) == 1 ? .ownDevice : .here)
                }
                return YapMeshMessage(
                    id: id, conversation: conversation, author: YapperID.id(of: row.blob(1)), authorDevice: row.blob(2), isMine: isMine,
                    time: row.number(3), body: body, replyTo: row.isNull(7) ? nil : row.blob(7), state: isMine ? state : nil)
            }.reversed()
    }
}
