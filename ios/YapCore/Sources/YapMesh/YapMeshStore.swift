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
    static let schemaVersion: Int64 = 3
    static let service = "com.yap-dictate.mesh"
    static let keyAccount = "db"

    let db: YapMeshDatabase
    let blobs: YapMeshBlobs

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
        blobs = YapMeshBlobs(folder: folder)
        db = try YapMeshDatabase(url: folder.prepare(), key: SymmetricKey(data: key!))
        do { try check(owner: owner, now: now) } catch {
            db.close()
            throw error
        }
    }

    private func check(owner: Data, now: Date) throws {
        let version = try db.int("PRAGMA user_version")
        if version < 2 {
            try db.transaction {
                // Version 1 was only ever made by a Yap that was started to rehearse Chats, and what it
                // signed cannot be read any more.
                for table in try db.all("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY rowid DESC", [], {
                    $0.text(0)
                }) { try db.execute("DROP TABLE \"\(table)\"") }
                try db.execute(Self.schema)
                try db.execute(Self.groups)
                try setMeta("owner", owner)
                // Numbers begin here: seconds since 2020. A device that lost its chats and kept its keys
                // begins later, and does not use a number twice.
                var writer = YapMeshWriter()
                writer.number(UInt32(min(max(Int64(YapMesh.milliseconds(now) / 1_000) - 1_577_836_800, 1), 1 << 30 - 1)))
                try setMeta("epoch", writer.data)
            }
            return
        }
        guard version <= Self.schemaVersion else { throw YapMesh.Failure.unsupportedVersion }
        guard let known = try meta("owner") else { throw YapMesh.Failure.unreadable }
        guard known == owner else { throw YapMesh.Failure.notYours }
        // The chats of a Yap from before there were groups go on as they are.
        if version == 2 { try db.transaction { try db.execute(Self.groups) } }
    }

    func close() { db.close() }

    /// Writes what is in the log into the file, and empties the log.
    func checkpoint() { _ = try? db.all("PRAGMA wal_checkpoint(TRUNCATE)") { _ in } }

    static let schema = """
        CREATE TABLE meta (key TEXT PRIMARY KEY, sealed BLOB NOT NULL);
        CREATE TABLE conversations (
            id BLOB PRIMARY KEY, peer BLOB NOT NULL, card_sealed BLOB NOT NULL, last BLOB,
            sort_t INTEGER NOT NULL DEFAULT 0, unread INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX conversations_order ON conversations(sort_t DESC);
        CREATE TABLE ops (
            id BLOB PRIMARY KEY, conversation BLOB NOT NULL, author_device BLOB NOT NULL, seq INTEGER NOT NULL,
            hlc INTEGER NOT NULL, depth INTEGER NOT NULL, t INTEGER NOT NULL, kind INTEGER NOT NULL,
            signed_sealed BLOB NOT NULL, certificate BLOB NOT NULL, head INTEGER NOT NULL, struck INTEGER NOT NULL,
            stripped INTEGER NOT NULL, target BLOB);
        CREATE UNIQUE INDEX ops_stream ON ops(conversation, author_device, seq);
        CREATE INDEX ops_order ON ops(conversation, t, depth, author_device, seq);
        CREATE INDEX ops_heads ON ops(conversation) WHERE head = 1;
        CREATE INDEX ops_withheld ON ops(conversation) WHERE stripped = 2;
        CREATE INDEX ops_target ON ops(target, kind) WHERE target IS NOT NULL;
        CREATE TABLE messages (
            id BLOB PRIMARY KEY, conversation BLOB NOT NULL, author BLOB NOT NULL, author_device BLOB NOT NULL,
            seq INTEGER NOT NULL, t INTEGER NOT NULL, depth INTEGER NOT NULL, mine INTEGER NOT NULL,
            kind INTEGER NOT NULL, body_sealed BLOB, reply_to BLOB, hidden INTEGER NOT NULL,
            state INTEGER NOT NULL DEFAULT 0, state_over INTEGER, state_at INTEGER, unread INTEGER NOT NULL DEFAULT 0,
            removed INTEGER NOT NULL DEFAULT 0, was INTEGER, edited_t INTEGER);
        CREATE INDEX messages_thread ON messages(conversation, t, depth, author_device, seq);
        CREATE INDEX messages_waiting ON messages(conversation) WHERE mine = 1 AND state = 0;
        CREATE INDEX messages_unread ON messages(conversation) WHERE unread = 1;
        CREATE TABLE attachments (
            message BLOB PRIMARY KEY, conversation BLOB NOT NULL, mine INTEGER NOT NULL, kind INTEGER NOT NULL,
            bytes INTEGER NOT NULL, pieces INTEGER NOT NULL, have INTEGER NOT NULL DEFAULT 0, wanted INTEGER NOT NULL DEFAULT 0,
            expires INTEGER, transcript_sealed BLOB, transcript_t INTEGER NOT NULL DEFAULT 0, played INTEGER NOT NULL DEFAULT 0,
            opened INTEGER NOT NULL);
        CREATE INDEX attachments_expires ON attachments(expires) WHERE expires IS NOT NULL;
        CREATE INDEX attachments_open ON attachments(message) WHERE have < pieces;
        CREATE TABLE reactions (
            message BLOB NOT NULL, identity BLOB NOT NULL, emoji_sealed BLOB NOT NULL, t INTEGER NOT NULL,
            PRIMARY KEY (message, identity));
        CREATE TABLE reaches (
            kind INTEGER NOT NULL, conversation BLOB NOT NULL, identity BLOB NOT NULL, device BLOB NOT NULL, epoch INTEGER NOT NULL,
            number INTEGER NOT NULL, PRIMARY KEY (kind, conversation, identity, device, epoch));
        CREATE TABLE privates (
            chat BLOB NOT NULL, key INTEGER NOT NULL, item BLOB NOT NULL, value_sealed BLOB NOT NULL, t INTEGER NOT NULL,
            op BLOB NOT NULL, PRIMARY KEY (chat, key, item));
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
        PRAGMA user_version = 2;
        """

    /// What came with groups and with files of any size, on top of version 2.
    ///
    ///   ops.thread      which chat an op is shown in. A group has a log for each epoch, and one thread
    ///   messages.log    the other way round: numbers of a device count within a log
    static let groups = """
        ALTER TABLE ops ADD COLUMN thread BLOB;
        UPDATE ops SET thread = conversation;
        ALTER TABLE messages ADD COLUMN log BLOB;
        UPDATE messages SET log = conversation;
        CREATE INDEX messages_log ON messages(log, author_device, seq);
        ALTER TABLE conversations ADD COLUMN grp INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE conversations ADD COLUMN shots INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE conversations ADD COLUMN over INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE attachments ADD COLUMN large INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE attachments ADD COLUMN head INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE attachments ADD COLUMN bits BLOB;
        CREATE TABLE logs (id BLOB PRIMARY KEY, grp BLOB NOT NULL, epoch INTEGER NOT NULL, manifest BLOB NOT NULL);
        CREATE INDEX logs_of ON logs(grp, epoch);
        CREATE TABLE sender_keys (log BLOB PRIMARY KEY, state_sealed BLOB NOT NULL);
        PRAGMA user_version = 3;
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
        /// The identity key of the other person, or the id of a group.
        let peer: Data
        let card: YapperCard?
        /// The latest there is of a group.
        let manifest: YapMeshManifest?
        /// The first epoch this person is not in any more. Zero for none.
        let over: UInt32
        var isOver: Bool { manifest.map { over > $0.epoch } ?? false }
        var title: String { manifest?.name ?? card?.name ?? "" }
    }

    func chat(_ id: Data) throws -> Chat? {
        try db.first("SELECT peer, card_sealed, grp, over FROM conversations WHERE id = ?1", [.blob(id)]) {
            ($0.blob(0), $0.blob(1), $0.int(2) == 1, UInt32(clamping: $0.int(3)))
        }.map { peer, sealed, isGroup, over in
            let data = try db.open(sealed, "conversations", id)
            return Chat(
                id: id, peer: peer, card: isGroup ? nil : try YapperCard(data: data), manifest: isGroup ? try YapMeshManifest(data: data) : nil,
                over: over)
        }
    }

    /// Chats of two.
    func chatIDs() throws -> [Data] { try db.all("SELECT id FROM conversations WHERE grp = 0 ORDER BY id") { $0.blob(0) } }
    func groupIDs() throws -> [Data] { try db.all("SELECT id FROM conversations WHERE grp = 1 ORDER BY id") { $0.blob(0) } }

    func save(group manifest: YapMeshManifest) throws {
        try db.run(
            """
            INSERT INTO conversations (id, peer, card_sealed, grp) VALUES (?1, ?1, ?2, 1)
            ON CONFLICT(id) DO UPDATE SET card_sealed = ?2
            """, [.blob(manifest.group), db.seal(manifest.data, "conversations", manifest.group)])
    }

    struct Log {
        let id: Data
        let group: Data
        let epoch: UInt32
        /// The op with who is in it.
        let manifest: Data
    }

    private static func log(_ row: YapMeshDatabase.Row) -> Log {
        Log(id: row.blob(0), group: row.blob(1), epoch: UInt32(clamping: row.int(2)), manifest: row.blob(3))
    }

    func log(_ id: Data) throws -> Log? { try db.first("SELECT id, grp, epoch, manifest FROM logs WHERE id = ?1", [.blob(id)], Self.log) }
    /// Of one group, the latest first.
    func logs(of group: Data) throws -> [Log] {
        try db.all("SELECT id, grp, epoch, manifest FROM logs WHERE grp = ?1 ORDER BY epoch DESC, id DESC", [.blob(group)], Self.log)
    }

    func manifest(_ log: Log) throws -> YapMeshManifest {
        guard let (op, _) = try op(log.manifest), !op.isStripped else { throw YapMesh.Failure.unreadable }
        return try YapMeshManifest(data: op.body)
    }

    /// Which chat something that was written into a log is shown in.
    func thread(of log: Data) throws -> Data { try self.log(log)?.group ?? log }

    /// Everybody who ever was in a group, by identity key.
    func names(in group: Data) throws -> [Data: String] {
        var names: [Data: String] = [:]
        for log in try logs(of: group).reversed() { for member in try manifest(log).members { names[member.card.identityKey] = member.name } }
        return names
    }

    func save(chat id: Data, with card: YapperCard) throws {
        try db.run(
            """
            INSERT INTO conversations (id, peer, card_sealed) VALUES (?1, ?2, ?3)
            ON CONFLICT(id) DO UPDATE SET card_sealed = ?3
            """, [.blob(id), .blob(card.identityKey), db.seal(card.data, "conversations", id)])
    }

    /// The last line of the list and how much is unread, worked out from the messages.
    func refresh(_ conversation: Data) throws {
        let last = try db.first(
            """
            SELECT id, t FROM messages WHERE conversation = ?1 AND hidden = 0
            ORDER BY t DESC, depth DESC, author_device DESC, seq DESC, id DESC LIMIT 1
            """, [.blob(conversation)]) { ($0.blob(0), $0.int(1)) }
        try db.run(
            """
            UPDATE conversations SET last = ?2, sort_t = ?3,
                unread = (SELECT COUNT(*) FROM messages WHERE conversation = ?1 AND unread = 1 AND hidden = 0) WHERE id = ?1
            """, [.blob(conversation), last.map { .blob($0.0) } ?? .null, .int(last?.1 ?? 0)])
    }

    /// Those with something in them, the pinned ones first. `me` is whose chats these are.
    func conversations(me: Data) throws -> [YapMeshConversation] {
        var pinned: Set<Data> = [], muted: Set<Data> = [], drafts: [Data: String] = [:]
        for (chat, key, value) in try privates([.pin, .mute, .draft]) {
            switch key {
            case .pin: if value.first == 1 { pinned.insert(chat) }
            case .mute: if value.first == 1 { muted.insert(chat) }
            default: if !value.isEmpty { drafts[chat] = String(decoding: value, as: UTF8.self) }
            }
        }
        return try db.all(
            "SELECT id, last, sort_t, unread, shots FROM conversations WHERE last IS NOT NULL ORDER BY sort_t DESC, id") { row in
                (row.blob(0), row.blob(1), row.number(2), Int(row.int(3)), row.int(4))
            }.compactMap { id, last, time, unread, shots -> YapMeshConversation? in
                guard let chat = try chat(id) else { return nil }
                let group = try chat.manifest.map { try self.group($0, chat, me: me) }
                return YapMeshConversation(
                    id: id, peer: group?.key ?? YapperID.id(of: chat.peer), title: chat.title,
                    address: chat.card.map { .person($0) } ?? .group(id), group: group, allowsScreenshots: shots == 3,
                    iAllowScreenshots: shots & 1 == 1,
                    lastMessage: try message(last, me: me), unreadCount: unread, sortTime: time, isPinned: pinned.contains(id),
                    isMuted: muted.contains(id), draft: drafts[id] ?? "")
            }.sorted { $0.isPinned && !$1.isPinned }
    }

    func group(_ manifest: YapMeshManifest, _ chat: Chat, me: Data) throws -> YapMeshGroup {
        YapMeshGroup(
            id: chat.id, name: manifest.name, epoch: Int(manifest.epoch), admin: YapperID.id(of: manifest.admin), isAdmin: manifest.admin == me,
            members: manifest.members, hasJoined: try hasJoined(chat, me: me), isOver: chat.isOver)
    }

    func hasJoined(_ chat: Chat, me: Data) throws -> Bool { try chat.manifest?.admin == me || value(chat.id, .join)?.value.first == 1 }
    /// Whether they are allowed in a chat, and whether this person has said so. A chat there is none of allows none.
    func screenshots(_ chat: Data) throws -> (allowed: Bool, mine: Bool) {
        let shots = try db.int("SELECT shots FROM conversations WHERE id = ?1", [.blob(chat)])
        return (shots == 3, shots & 1 == 1)
    }
    func allowsScreenshots(_ chat: Data) throws -> Bool { try screenshots(chat).allowed }

    // MARK: What is only for oneself

    private static func place(_ chat: Data, _ key: YapMeshPrivate.Key, _ item: Data) -> Data { chat + [key.rawValue] + item }

    func privates(_ keys: [YapMeshPrivate.Key]) throws -> [(chat: Data, key: YapMeshPrivate.Key, value: Data)] {
        try db.all(
            "SELECT chat, key, item, value_sealed FROM privates WHERE key IN (\(keys.map { String($0.rawValue) }.joined(separator: ",")))") {
                ($0.blob(0), YapMeshPrivate.Key(rawValue: UInt8(clamping: $0.int(1))), $0.blob(2), $0.blob(3))
            }.compactMap { chat, key, item, sealed in
                guard let key else { return nil }
                return (chat, key, try db.open(sealed, "privates", Self.place(chat, key, item)))
            }
    }

    func value(_ chat: Data, _ key: YapMeshPrivate.Key, _ item: Data = YapMeshPrivate.nothing) throws -> (value: Data, time: UInt64, op: Data)? {
        try db.first("SELECT value_sealed, t, op FROM privates WHERE chat = ?1 AND key = ?2 AND item = ?3", [.blob(chat), .int(Int64(key.rawValue)), .blob(item)]) {
            ($0.blob(0), $0.number(1), $0.blob(2))
        }.map { (try db.open($0.0, "privates", Self.place(chat, key, item)), $0.1, $0.2) }
    }

    func save(_ value: Data, _ chat: Data, _ key: YapMeshPrivate.Key, _ item: Data = YapMeshPrivate.nothing, time: UInt64, op: Data) throws {
        try db.run(
            "INSERT OR REPLACE INTO privates VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            [.blob(chat), .int(Int64(key.rawValue)), .blob(item), db.seal(value, "privates", Self.place(chat, key, item)), .number(time), .blob(op)])
    }

    // MARK: Messages

    private static let columns = """
        id, author, author_device, t, mine, kind, body_sealed, reply_to, state, state_over, state_at,
        EXISTS (SELECT 1 FROM envelopes WHERE op = messages.id AND handed = 1), unread, removed, was, edited_t, conversation
        """

    private struct Raw {
        var id, author, device: Data
        var time: UInt64
        var isMine: Bool
        var kind: Int64
        var sealed, replyTo: Data?
        var state: YapMeshDeliveryState
        var isUnread: Bool
        var removed: YapMeshRemoval?
        var was: YapMeshAttachment.Kind?
        var editedAt: Date?
        var conversation: Data

        init(_ row: YapMeshDatabase.Row) {
            id = row.blob(0)
            author = row.blob(1)
            device = row.blob(2)
            time = row.number(3)
            isMine = row.int(4) == 1
            kind = row.int(5)
            sealed = row.isNull(6) ? nil : row.blob(6)
            replyTo = row.isNull(7) ? nil : row.blob(7)
            switch row.int(8) {
            case 1:
                state = .delivered(over: YapMeshTransportKind(rawValue: Int(row.int(9))) ?? .lan, at: YapMesh.date(row.number(10)))
            case 2: state = .notSent(.refused)
            case 3: state = .read(at: YapMesh.date(row.number(10)))
            default: state = .waiting(on: row.int(11) == 1 ? .ownDevice : .here)
            }
            isUnread = row.int(12) == 1
            removed = YapMeshRemoval(rawValue: Int(row.int(13)))
            was = row.isNull(14) ? nil : YapMeshAttachment.Kind(rawValue: UInt8(clamping: row.int(14)))
            editedAt = row.isNull(15) ? nil : YapMeshClock.date(row.number(15))
            conversation = row.blob(16)
        }
    }

    private func body(_ raw: Raw) throws -> YapMeshMessage.Body {
        if let removed = raw.removed { return .removed(removed, raw.was) }
        guard let sealed = raw.sealed else { return .unsupported }
        let plain = try db.open(sealed, "messages", raw.id)
        switch raw.kind {
        case Int64(YapMeshOpKind.text.rawValue): return .text(try YapMeshText(body: plain).text)
        case Int64(YapMeshOpKind.media.rawValue):
            guard let media = try? YapMeshMediaBody(body: plain), let standing = try standing(of: raw.id) else { return .unsupported }
            return .media(YapMeshMedia(
                attachment: media.attachment, caption: media.caption, standing: standing.standing,
                transcript: standing.transcript ?? media.attachment.transcript, isPlayed: standing.isPlayed || raw.isMine))
        case Int64(YapMeshOpKind.event.rawValue):
            switch YapMeshHappening(body: plain) {
            case .screenshotsAllowed: return .event(.screenshotsAllowed)
            case .screenshotsOff: return .event(.screenshotsOff)
            case .screenshotTaken: return .event(.screenshotTaken)
            case .left: return .event(.left)
            case nil: return .unsupported
            }
        case Int64(YapMeshOpKind.manifest.rawValue): return .event(try event(YapMeshManifest(data: plain), isMine: raw.isMine))
        default: return .unsupported
        }
    }

    /// What the admin did, told by what it was before.
    private func event(_ manifest: YapMeshManifest, isMine: Bool) throws -> YapMeshEvent {
        guard manifest.epoch > 1 else { return isMine ? .groupMade(manifest.name) : .groupJoined(manifest.name) }
        guard let log = try log(manifest.before) else { return .groupJoined(manifest.name) }
        let before = try self.manifest(log)
        let gone = before.members.filter { manifest.member($0.card.identityKey) == nil }
        let new = manifest.members.filter { before.member($0.card.identityKey) == nil }
        if manifest.members.count == 1, !gone.isEmpty { return .groupEnded }
        if !gone.isEmpty { return .groupRemoved(gone.map(\.name)) }
        if !new.isEmpty { return .groupAdded(new.map(\.name), sharesHistory: new.allSatisfy { $0.since == 1 }) }
        return .groupRenamed(manifest.name)
    }

    private func standing(of message: Data) throws -> (standing: YapMeshMedia.Standing, transcript: YapMeshAttachment.Transcript?, isPlayed: Bool)? {
        try db.first(
            "SELECT bytes, pieces, have, wanted, kind, transcript_sealed, played FROM attachments WHERE message = ?1", [.blob(message)]) { row in
                (row.int(0), row.int(1), row.int(2), row.int(3), row.int(4), row.isNull(5) ? nil : row.blob(5), row.int(6) == 1)
            }.map { bytes, pieces, have, wanted, kind, sealed, isPlayed in
                let standing: YapMeshMedia.Standing
                if have >= pieces { standing = .here } else if wanted == YapMeshMailroom.pausedMark {
                    standing = .paused(Double(have) / Double(pieces))
                } else if wanted == YapMeshMailroom.noRoomMark {
                    standing = .noRoom(bytes * (pieces - have) / pieces)
                } else if !YapMeshMailroom.isFetched(bytes: Int(bytes), kind: kind, wanted: wanted) {
                    standing = .asks
                } else { standing = have > 0 ? .coming(Double(have) / Double(pieces)) : .waiting }
                return (standing, try sealed.map { try .init(data: db.open($0, "attachments", message)) }, isPlayed)
            }
    }

    /// `names`: of those in a group.
    private func message(_ raw: Raw, me: Data, names: [Data: String]) throws -> YapMeshMessage {
        var message = YapMeshMessage(
            id: raw.id, conversation: raw.conversation, author: YapperID.id(of: raw.author), authorDevice: raw.device, isMine: raw.isMine,
            time: raw.time, body: try body(raw), quote: nil, state: raw.isMine ? raw.state : nil, editedAt: raw.editedAt,
            reactions: [], isUnread: raw.isUnread)
        if raw.removed == nil {
            message.reactions = try db.all(
                "SELECT identity, emoji_sealed FROM reactions WHERE message = ?1 ORDER BY t, identity", [.blob(raw.id)]) { ($0.blob(0), $0.blob(1)) }
                .map { YapMeshReaction(
                    author: YapperID.id(of: $0.0), isMine: $0.0 == me,
                    emoji: String(decoding: try db.open($0.1, "reactions", raw.id + $0.0), as: UTF8.self)) }
            if let reply = raw.replyTo {
                let quoted = try db.first("SELECT \(Self.columns) FROM messages WHERE id = ?1 AND conversation = ?2 AND hidden = 0", [.blob(reply), .blob(raw.conversation)], Raw.init)
                message.quote = YapMeshQuote(
                    id: reply, isMine: quoted?.isMine == true, authorName: quoted.flatMap { names[$0.author] } ?? "", body: try quoted.map { try body($0) })
            }
        }
        message.authorName = names[raw.author] ?? ""
        return message
    }

    func message(_ id: Data, me: Data) throws -> YapMeshMessage? {
        try db.first("SELECT \(Self.columns) FROM messages WHERE id = ?1 AND hidden = 0", [.blob(id)], Raw.init).map {
            try message($0, me: me, names: names(in: $0.conversation))
        }
    }

    /// The last `limit` of a chat, the oldest first.
    func messages(_ conversation: Data, me: Data, limit: Int, onlyMedia: Bool = false) throws -> [YapMeshMessage] {
        let names = try names(in: conversation)
        return try db.all(
            """
            SELECT \(Self.columns) FROM messages WHERE conversation = ?1 AND hidden = 0
                \(onlyMedia ? "AND kind = \(YapMeshOpKind.media.rawValue) AND removed = 0" : "")
            ORDER BY t DESC, depth DESC, author_device DESC, seq DESC, id DESC LIMIT ?2
            """, [.blob(conversation), .int(Int64(limit))], Raw.init).reversed().map { try message($0, me: me, names: names) }
    }

    /// Devices of somebody that are in use, and when each last had a link to this one.
    func deviceList(of identity: Data) throws -> [YapMeshDevice] {
        try db.all("SELECT device, certificate, last_link FROM devices WHERE identity = ?1 AND state = 1 ORDER BY last_link DESC, device", [.blob(identity)]) { row in
            YapMeshDevice(
                id: row.blob(0), kind: try YapperDeviceCert(data: row.blob(1)).kind, lastLink: row.isNull(2) ? nil : YapMesh.date(row.number(2)))
        }
    }
}
