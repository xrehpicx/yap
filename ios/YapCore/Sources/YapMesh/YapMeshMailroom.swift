import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// What went by lately, and never more than `limit` of it, however long a link lasts and whatever comes over it. The
/// older half goes when there is no more room. Nothing depends on what is forgotten: at worst it is said once more.
struct YapMeshRecent {
    static let limit = 1_000
    private var new: Set<Data> = []
    private var old: Set<Data> = []

    var count: Int { new.count + old.count }
    func contains(_ one: Data) -> Bool { new.contains(one) || old.contains(one) }

    /// Whether it was not there yet.
    @discardableResult
    mutating func insert(_ one: Data) -> Bool {
        guard !contains(one) else { return false }
        if new.count >= Self.limit / 2 { (old, new) = (new, []) }
        new.insert(one)
        return true
    }
}

/// One link, as the mailroom sees it. Gone with the link.
final class YapMeshExchange {
    /// Somebody's identity key, or one's own.
    let identity: Data
    let device: Data
    let kind: YapMeshTransportKind
    let isOwn: Bool

    fileprivate var offered: Set<Data> = []
    /// Rosters this side has told, by whose they are.
    fileprivate var told: [Data: Data] = [:]
    fileprivate var toldDelivered: Set<Data> = []
    fileprivate var hasOffered = false
    fileprivate var hasToldKnown = false
    /// Ops that came over this link since it was last said what is known here.
    fileprivate var arrived = 0
    fileprivate(set) var isOver = false

    // Groups, see YapMeshGossip.swift.

    /// The hash that was told last of each log.
    var tips: [Data: Data] = [:]
    /// What was said of how far this side is, and to what. Said once for each: not again to the same, and again as
    /// soon as the other side has something else.
    var knownTold = YapMeshRecent()

    func tells(_ known: YapMeshKnown, to theirs: Data) -> Bool {
        knownTold.insert(YapMesh.hash("told", YapMeshFrame.groupKnown([known]).data, theirs))
    }
    /// Ops of groups that went over this link lately, whichever way. None of them goes twice.
    var handed = YapMeshRecent()
    /// Sender keys of the other device, and those of this one that it was told.
    var keys: [Data: YapMeshSenderKey] = [:]
    var keysTold: Set<Data> = []
    var partings: Set<Data> = []
    var lackingTold: Set<Data> = []

    // Files, see YapMeshCourier.swift.

    /// The one that was asked for and is not all here yet.
    var asked: (message: Data, attachment: YapMeshAttachment, pieces: Set<Int>)?
    /// Those that the other side does not have, or not as they should be.
    var lacks: Set<Data> = []
    /// Those that were asked for and are not here either, and from which piece on.
    var owed: [Data: Int] = [:]

    /// The link has ended. What was asked for over it is asked of somebody else.
    func finish() {
        isOver = true
        asked = nil
    }

    init(peer: YapMeshPeer, kind: YapMeshTransportKind, me: Data) {
        identity = peer.identityKey
        device = peer.device
        self.kind = kind
        isOwn = peer.identityKey == me
    }
}

/// Where everything comes together: sealing, opening, putting in order, and carrying. Holds the store and
/// the keys, is used on one queue, and knows nothing of radios. Whoever calls it has asked the gate.
///
/// What is exchanged when two devices meet, the same from both sides:
///
///   offer      the ids of what this one holds for the other, or for devices the other is a way to
///   want       those of them that it does not have
///   envelope   each of those, then `done`
///   known      how far it has each chat the two share. Whatever is missing is sealed and offered, by
///              whoever has it: this is how a device that is new, or was away too long, catches up
final class YapMeshMailroom {
    enum Origin: Int64 {
        /// Came for another device of one's own.
        case inbound = 0
        /// Sealed here. Never dropped before it has arrived.
        case mine = 1
        /// Sealed by another device of one's own.
        case outbound = 2
    }

    struct Limits {
        var waiting = 10_000
        var carriedCount = 2_000
        var carriedBytes = 32 * 1_024 * 1_024
        var carriedTotal = 256 * 1_024 * 1_024
        var page = 200
        var refusals = 3
        var parked = 5_000
        /// Toward one person.
        var slips = 2_000
        /// Of envelopes that were never here, for the devices of one person.
        var tombstones = 4_000
        /// Of files that others sent.
        var cache = 512 * 1_024 * 1_024
        var pinned = 5
        /// Ops of groups that go at once.
        var posts = 200
        /// What is always left free on the disk.
        var reserve: Int64 = 500_000_000
    }

    private static let offerBytes = 1_024 * 1_024
    private static let slipLifetime: TimeInterval = 30 * 86_400

    let store: YapMeshStore
    let keys: YapperMeshKeys
    var limits = Limits()
    /// Privacy Lock, asked last before anything that was said or came is kept. Then nothing of it is.
    var isLocked: () -> Bool = { false }
    /// Bytes that are free where the files are. Nil when it cannot be told.
    var freeSpace: () -> Int64? = { nil }
    private(set) var roster: YapMeshRoster
    private(set) var contacts: [Data: YapperCard] = [:]
    /// Those of them who were met in person, by their identity keys.
    private(set) var met: Set<Data> = []
    /// Those in a group with this person who are no contacts of theirs. Only of groups they said yes to.
    private(set) var companions: [Data: YapperCard] = [:]
    let now: () -> Date
    var db: YapMeshDatabase { store.db }
    var me: Data { keys.card.identityKey }
    var privateLog: Data { YapMesh.privateLog(me) }
    /// Files that go once what was changed is kept.
    var doomed: Set<Data> = []
    /// Something was wiped: the log of the store is not to hold it any longer.
    var hasWiped = false
    /// Links that a file was asked for over.
    var asking: [YapMeshAsking] = []
    /// Messages of others that came with what is being taken in.
    var arrivals: [Data] = []
    private var agree: YapMeshRatchet.Agree { { [keys] in try YapMesh.bytes(keys.agree(with: $0)) } }

    init(store: YapMeshStore, keys: YapperMeshKeys, contacts: [YapperCard], met: Set<Data>, now: @escaping () -> Date) throws {
        self.store = store
        self.keys = keys
        self.now = now
        let entry = YapMeshRoster.Entry(certificate: keys.certificate, state: .inUse, since: YapMeshClock.hlc(now()))
        let me = keys.card.identityKey
        if let kept = try store.roster(of: me) {
            roster = try kept.merging([entry], keys: keys, now: now()) ?? kept
        } else {
            roster = try YapMeshRoster(entries: [entry], revision: YapMeshRoster.nextRevision(after: 0, now: now()), keys: keys)
        }
        setContacts(contacts, met: met)
        try change { try keep(roster) }
        try findCompanions()
        // Before anything of it is read: also what ran out while Privacy Lock was on.
        try expire()
        store.blobs.sweep(keeping: Set(try store.db.all("SELECT message FROM attachments WHERE have > 0") { $0.blob(0) }))
    }

    /// All of it, or none. What is on the disk besides the store follows once it is kept.
    @discardableResult
    func change<T>(_ body: () throws -> T) throws -> T {
        doomed = []
        hasWiped = false
        defer {
            doomed = []
            hasWiped = false
        }
        let value = try db.transaction(body)
        doomed.forEach(store.blobs.remove)
        if hasWiped { store.checkpoint() }
        return value
    }

    func setContacts(_ cards: [YapperCard], met: Set<Data>) {
        self.met = met
        contacts = Dictionary(cards.map { ($0.identityKey, $0) }) { a, b in a.revision >= b.revision ? a : b }
        contacts[me] = nil
        try? findCompanions()
    }

    func isContact(_ identity: Data) -> Bool { contacts[identity] != nil }
    /// Somebody there may be a link with.
    func isKnown(_ identity: Data) -> Bool { contacts[identity] != nil || companions[identity] != nil }

    func findCompanions() throws {
        var found: [Data: YapperCard] = [:]
        for id in try store.groupIDs() {
            guard let chat = try store.chat(id), let manifest = chat.manifest, !chat.isOver, try store.hasJoined(chat, me: me) else { continue }
            for member in manifest.members where member.card.identityKey != me && contacts[member.card.identityKey] == nil {
                found[member.card.identityKey] = member.card
            }
        }
        companions = found
    }

    /// Another device of one's own has taken this one off the list.
    var isRemoved: Bool { roster.entry(keys.deviceID)?.state != .inUse }

    func isRemoved(_ device: Data) -> Bool { ((try? store.device(device)) ?? nil)?.entry.state == .removed }

    // MARK: - Devices

    private func keep(_ roster: YapMeshRoster) throws {
        try store.save(roster)
        for entry in roster.entries { try learn(entry, of: roster.identityKey) }
    }

    /// Puts together what is known of a device and what is said of it now.
    func learn(_ entry: YapMeshRoster.Entry, of identity: Data) throws {
        let known = try store.device(entry.device)
        // A device id is random. Somebody else's is not taken over.
        if let known, known.identity != identity { return }
        let merged = known?.entry.merged(with: entry) ?? entry
        guard merged != known?.entry else { return }
        try store.save(merged, of: identity)
        guard merged.state == .removed else { return }
        // What it wrote after it was removed counts for nothing, also when it came before the news did.
        for (id, conversation, target) in try db.all(
            "SELECT id, thread, target FROM ops WHERE author_device = ?1 AND hlc > ?2 AND struck = 0",
            [.blob(entry.device), .number(merged.since)], { ($0.blob(0), $0.blob(1), $0.isNull(2) ? nil : $0.blob(2)) }) {
            try db.run("UPDATE ops SET struck = 1 WHERE id = ?1", [.blob(id)])
            try db.run("UPDATE messages SET hidden = 1 WHERE id = ?1", [.blob(id)])
            // What it deleted stays deleted: the words are gone.
            if let target { try workOut(target) }
            try store.refresh(conversation)
        }
        // And nothing more goes to it.
        try db.run("UPDATE envelopes SET bytes = NULL WHERE for_device = ?1", [.blob(entry.device)])
        try db.run("DELETE FROM sessions WHERE device = ?1", [.blob(entry.device)])
        // It had the keys of this one. From now on there are others.
        try db.run("DELETE FROM sender_keys")
    }

    /// A signed list of somebody's devices, from themselves or from another device of one's own.
    private func take(_ theirs: YapMeshRoster) throws {
        if theirs.identityKey == me {
            guard let merged = try roster.merging(theirs.entries, keys: keys, now: now()) else { return }
            try keep(merged)
            roster = merged
        } else if isKnown(theirs.identityKey) {
            let kept = try store.roster(of: theirs.identityKey)
            for entry in theirs.entries { try learn(entry, of: theirs.identityKey) }
            if theirs.revision > kept?.revision ?? 0 { try store.save(theirs) }
        }
    }

    /// Takes a device of one's own off the list.
    func removeDevice(_ device: Data) throws {
        guard let entry = roster.entry(device), entry.state == .inUse else { return }
        var removed = entry
        removed.state = .removed
        removed.since = YapMeshClock.hlc(now())
        let entries = roster.entries.map { $0.device == device ? removed : $0 }
        let next = try YapMeshRoster(
            entries: entries, revision: YapMeshRoster.nextRevision(after: roster.revision, now: now()), keys: keys)
        try change { try keep(next) }
        roster = next
    }

    /// Those that can be sealed to now.
    func reachable(_ identity: Data) throws -> [YapMeshStore.Device] {
        let now = now()
        return try store.devices(of: identity).filter {
            $0.id != keys.deviceID && $0.entry.state == .inUse
                && (try? $0.entry.certificate.verify(identityKey: identity, now: now)) != nil
        }
    }

    // MARK: - Writing

    @discardableResult
    func send(_ text: String, to identity: Data, replyTo: Data? = nil) throws -> Data {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw YapMesh.Failure.empty }
        try check(text)
        return try say(.text, to: identity) { YapMeshText(text, replyTo: replyTo).body }
    }

    func check(_ text: String) throws {
        guard text.count <= YapMeshText.limit, text.utf8.count + YapMeshOp.idBytes <= YapMeshOp.maxBody else { throw YapMesh.Failure.tooLarge }
    }

    /// A message to somebody. `body` is only made once there is room for it.
    func say(_ kind: YapMeshOpKind, to identity: Data, body: () throws -> Data, kept: (Data) throws -> Void = { _ in }) throws -> Data {
        guard let card = contacts[identity] else {
            guard try store.chat(identity)?.manifest != nil else { throw YapMesh.Failure.notAContact }
            return try say(kind, inGroup: identity, body: body, kept: kept)
        }
        let conversation = YapMesh.conversation(me, identity)
        return try change {
            guard try db.int(
                "SELECT COUNT(*) FROM messages WHERE conversation = ?1 AND mine = 1 AND state = 0", [.blob(conversation)]
            ) < limits.waiting else { throw YapMesh.Failure.tooManyWaiting }
            try store.save(chat: conversation, with: card)
            let id = try write(kind, in: conversation, body(), with: card)
            try store.refresh(conversation)
            try kept(id)
            guard !isLocked() else { throw YapMesh.Failure.locked }
            return id
        }
    }

    /// An op of this device, kept and sealed for everybody it is for. In a transaction: the op, where it
    /// stands, and what each ratchet has become, all of it is kept or none.
    ///
    /// - Parameter peer: nil for what only one's own devices are told.
    @discardableResult
    func write(_ kind: YapMeshOpKind, in conversation: Data, _ body: Data, with peer: YapperCard?) throws -> Data {
        let op = try add(kind, in: conversation, body)
        for device in try (peer.map { try reachable($0.identityKey) } ?? []) + reachable(me) { try seal(op, keys.certificate, peer: peer, to: device) }
        return op.id
    }

    /// An op of this device in a log, sealed for nobody yet. What is for a group goes from hand to hand.
    func add(_ kind: YapMeshOpKind, in conversation: Data, _ body: Data) throws -> YapMeshOp {
        // One's own last op is always among them, or before one of them.
        let heads = try store.heads(conversation), own = heads.first { $0.device == keys.deviceID }
        let prev = ([own].compactMap { $0 } + heads.filter { $0.id != own?.id }).prefix(YapMeshOp.maxPrev).map(\.id)
        let standing = try prev.compactMap { try store.standing($0) }
        let latest = try db.int("SELECT MAX(t) FROM ops WHERE thread = ?1", [.blob(store.thread(of: conversation))])
        let epoch = try store.epoch()
        let number = try store.count(YapMeshKnown.Stream(device: keys.deviceID, epoch: UInt32(epoch >> 32)), in: conversation)
        let op = try YapMeshOp(
            kind: kind, conversation: conversation, seq: epoch + UInt64(number) + 1,
            hlc: YapMeshClock.next(after: latest > 0 ? UInt64(latest) : nil, now: now()),
            depth: YapMeshClock.depth(after: standing.map(\.depth)), prev: prev, body: body, keys: keys)
        try insert(op, by: me, keys.certificate, standing: standing)
        return op
    }

    /// Puts an op into an envelope for one device. In a transaction.
    func seal(_ op: YapMeshOp, _ author: YapperDeviceCert, peer: YapperCard?, to device: YapMeshStore.Device) throws {
        let now = now()
        let ends = YapMeshEnds(identity: me, device: keys.deviceID, otherIdentity: device.identity, otherDevice: device.id)
        var ratchet = try store.sendingRatchet(to: device.id)
            ?? YapMeshRatchet(ends: ends, theirBox: device.entry.certificate.boxPublicKey, agree: agree)
        let content = YapMeshContent(op: op, author: author, peer: device.identity == me ? peer : nil)
        let envelope = try YapMeshEnvelope.seal(
            content.data, with: &ratchet, ends: ends, certificate: keys.certificate, now: now)
        try store.save(ratchet, with: device.id, now: now)
        try keep(envelope, for: device.id, source: me, origin: .mine, op: op.id)
    }

    /// No longer than a month by this device's own clock, whatever the envelope says.
    private func keep(_ envelope: YapMeshEnvelope, for device: Data, source: Data, origin: Origin, op: Data? = nil) throws {
        let latest = YapMesh.milliseconds(now().addingTimeInterval(YapMeshEnvelope.lifetime))
        try db.run(
            """
            INSERT INTO envelopes (id, for_device, session, source, bytes, origin, expires, op, added)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
            """,
            [.blob(envelope.id), .blob(device), .blob(envelope.header.session), .blob(source), .blob(envelope.data),
             .int(origin.rawValue), .number(min(envelope.expires, latest)), op.map { .blob($0) } ?? .null, .date(now())])
    }

    // MARK: - The log

    /// As it stands in the store: 0 for one with its body, 2 for one that somebody else may still have.
    static func stripped(_ content: YapMeshOp.Content) -> Int64 {
        switch content {
        case .here: return 0
        case .gone, .expired: return 1
        case .withheld: return 2
        }
    }

    /// `t` is worked out here, from the op and from what it came after, and from nothing else.
    ///
    /// - Parameter isCut: written after its author was taken out of the group. It has its place, and says nothing.
    func insert(
        _ op: YapMeshOp, by author: Data, _ certificate: YapperDeviceCert, standing: [(time: UInt64, depth: UInt64)], isCut: Bool = false
    ) throws {
        let id = op.id, time = YapMeshClock.time(hlc: op.hlc, after: standing.map(\.time))
        let device = try store.device(op.author)?.entry
        let isStruck = isCut || (device.map { $0.state == .removed && op.hlc > $0.since } ?? false), thread = try store.thread(of: op.conversation)
        try db.run(
            "INSERT INTO ops VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, 1, ?11, ?12, ?13, ?14)",
            [.blob(id), .blob(op.conversation), .blob(op.author), .number(op.seq), .number(op.hlc), .number(op.depth),
             .number(time), .int(Int64(op.kind.rawValue)), db.seal(op.data, "ops", id), .blob(certificate.data),
             .int(isStruck ? 1 : 0), .int(Self.stripped(op.content)), target(op).map { .blob($0) } ?? .null, .blob(thread)])
        for prev in op.prev { try db.run("UPDATE ops SET head = 0 WHERE id = ?1", [.blob(prev)]) }
        if !op.kind.isQuiet {
            try db.run(
                """
                INSERT INTO messages (id, conversation, author, author_device, seq, t, depth, mine, kind, hidden, log)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
                """,
                [.blob(id), .blob(thread), .blob(author), .blob(op.author), .number(op.seq), .number(time),
                 .number(op.depth), .int(author == me ? 1 : 0), .int(Int64(op.kind.rawValue)), .int(isStruck ? 1 : 0), .blob(op.conversation)])
            try show(op, by: author, isStruck: isStruck)
        } else if !isStruck { try takeEffect(op, by: author, time: time) }
    }

    /// Whether `op` stands, or waits for what came before it. Throws when it is not what it says.
    ///
    /// - Parameter sealer: whose device sealed it, which need not be the one that wrote it.
    private func apply(_ content: YapMeshContent, from sealer: Data) throws -> Bool {
        let op = content.op
        if try store.hasOp(op.id) { return try restore(op, content.author) }
        let peer: YapperCard?
        if sealer == me {
            guard content.peer?.identityKey != me else { throw YapMesh.Failure.malformed }
            peer = content.peer
        } else {
            guard let card = contacts[sealer] else { throw YapMesh.Failure.notAContact }
            peer = card
        }
        // Without anybody else it is what only one's own devices tell each other.
        guard op.conversation == peer.map({ YapMesh.conversation(me, $0.identityKey) }) ?? privateLog,
              (op.kind == .privateState) == (peer == nil), op.kind != .manifest
        else { throw YapMesh.Failure.notAuthentic }
        guard let author = [peer?.identityKey, me].compactMap({ $0 }).first(where: { YapMeshRoster.isAuthentic(content.author, $0) }),
              op.isSigned(by: content.author)
        else { throw YapMesh.Failure.notAuthentic }
        // Of a device that is new here. Whether it was removed is for the roster to say.
        if try store.device(op.author) == nil {
            try learn(YapMeshRoster.Entry(certificate: content.author, state: .inUse, since: op.hlc), of: author)
        }
        try checkBody(op, by: author)

        guard let standing = try standing(of: content, from: sealer) else { return false }
        if let peer, try store.chat(op.conversation) == nil {
            try store.save(chat: op.conversation, with: contacts[peer.identityKey] ?? peer)
        }
        try insert(op, by: author, content.author, standing: standing)
        if sealer == me { forgetOld(op) }
        return true
    }

    /// Where an op stands. Nil when it waits for what came before it.
    func standing(of content: YapMeshContent, from sealer: Data) throws -> [(time: UInt64, depth: UInt64)]? {
        let op = content.op
        var standing: [(time: UInt64, depth: UInt64)] = []
        for prev in op.prev {
            guard let found = try store.standing(prev) else {
                try db.run(
                    "INSERT OR REPLACE INTO parked VALUES (?1, ?2, ?3, ?4)",
                    [.blob(op.id), .blob(prev), db.seal(YapMeshParked(content, sealer).data, "parked", op.id), .date(now())])
                // What is dropped here is sent again once it is said how far this device has the chat.
                try db.run(
                    "DELETE FROM parked WHERE rowid IN (SELECT rowid FROM parked ORDER BY added DESC, rowid DESC LIMIT -1 OFFSET ?1)",
                    [.int(Int64(limits.parked))])
                return nil
            }
            standing.append(found)
        }
        // A device writes after its own last op, so all of those are here by now. A number that was used
        // before is not used again.
        guard op.depth == YapMeshClock.depth(after: standing.map(\.depth)),
              try store.count(op.stream, in: op.conversation) == Int64(op.number) - 1
        else { throw YapMesh.Failure.notAuthentic }
        return standing
    }

    /// This device is catching up with another one of the same person, where it may have been seen long ago.
    func forgetOld(_ op: YapMeshOp) {
        if YapMeshClock.date(op.hlc) < now().addingTimeInterval(-600) { arrivals.removeAll { $0 == op.id } }
    }

    /// Applies an op and whatever was waiting for it. How many there were.
    private func settle(_ content: YapMeshContent, from sealer: Data) throws -> Int {
        guard try apply(content, from: sealer) else { return 0 }
        var count = 1, ready = [content.op.id]
        while let id = ready.popLast() {
            for (waiting, sealed) in try db.all(
                "SELECT op_id, content_sealed FROM parked WHERE missing = ?1", [.blob(id)], { ($0.blob(0), $0.blob(1)) }) {
                let parked = try YapMeshParked(data: db.open(sealed, "parked", waiting))
                guard try store.log(parked.content.op.conversation) == nil else { continue }
                try db.run("DELETE FROM parked WHERE op_id = ?1", [.blob(waiting)])
                // One that is not what it says is dropped, and what waits for it waits on.
                if (try? db.attempt { try apply(parked.content, from: parked.sealer) }) == true {
                    count += 1
                    ready.append(waiting)
                }
            }
        }
        try store.refresh(content.op.conversation)
        return count
    }

    // MARK: - A link

    /// The other side has shown who it is.
    func begin(_ peer: YapMeshPeer, over kind: YapMeshTransportKind) throws -> YapMeshExchange {
        let exchange = YapMeshExchange(peer: peer, kind: kind, me: me)
        try change {
            try take(peer.hello.roster)
            try db.run("UPDATE devices SET last_link = ?2 WHERE device = ?1", [.blob(peer.device), .date(now())])
        }
        return exchange
    }

    /// The other side has shown who it is, and is no contact: nothing of it is written down.
    func visit(_ peer: YapMeshPeer, over kind: YapMeshTransportKind) -> YapMeshExchange { YapMeshExchange(peer: peer, kind: kind, me: me) }

    /// Whatever there is to say now that has not been said over this link.
    func pump(_ exchange: YapMeshExchange) throws -> [YapMeshFrame] {
        guard !exchange.isOver else { return [] }
        var frames: [YapMeshFrame] = []
        for (identity, signed) in try exchange.isOwn ? store.rosters() : [(me, roster.data)]
        where exchange.told[identity] != signed && (identity == me || isKnown(identity)) {
            exchange.told[identity] = signed
            frames.append(.roster(signed))
        }
        if exchange.isOwn {
            let ids = try db.all(
                "SELECT id FROM messages WHERE mine = 1 AND state IN (1, 3) ORDER BY state_at DESC LIMIT \(YapMeshFrame.maxIDs)") { $0.blob(0) }
                .filter { !exchange.toldDelivered.contains($0) }
            if !ids.isEmpty {
                exchange.toldDelivered.formUnion(ids)
                frames.append(.delivered(ids))
            }
        }
        let ids = try held(for: exchange)
        if !ids.isEmpty || !exchange.hasOffered {
            exchange.hasOffered = true
            exchange.offered.formUnion(ids)
            frames.append(.offer(ids))
        }
        frames += try gossip(exchange)
        // What is said goes first, and then the files.
        frames += try askForFiles(exchange)
        return frames
    }

    /// Slips first, then envelopes, the oldest first, and no more at once than are quickly sent.
    private func held(for exchange: YapMeshExchange) throws -> [Data] {
        var ids: [Data] = []
        for id in try db.all(
            "SELECT id FROM slips WHERE toward = ?1 OR ?2 ORDER BY added, id",
            [.blob(exchange.identity), .int(exchange.isOwn ? 1 : 0)], { $0.blob(0) })
        where !exchange.offered.contains(id) && ids.count < YapMeshFrame.maxIDs / 2 { ids.append(id) }
        // To one's own device everything: it may meet somebody first. To a contact what is for their devices.
        var bytes = 0
        for (id, size) in try db.all(
            """
            SELECT id, LENGTH(bytes) FROM envelopes WHERE bytes IS NOT NULL AND expires > ?3 AND (?2
                OR for_device IN (SELECT device FROM devices WHERE identity = ?1 AND state = 1)) ORDER BY added, rowid
            """, [.blob(exchange.identity), .int(exchange.isOwn ? 1 : 0), .date(now())], { ($0.blob(0), Int($0.int(1))) })
        where !exchange.offered.contains(id) {
            guard ids.count < YapMeshFrame.maxIDs, bytes < Self.offerBytes else { break }
            ids.append(id)
            bytes += size
        }
        return ids
    }

    struct Answer {
        var frames: [YapMeshFrame] = []
        /// Something here is not as it was: the screen, and other links, may want to know.
        var hasChanged = false
        /// Messages of others that are new here.
        var arrived: [Data] = []
        var live: YapMeshLive?
    }

    /// Takes in one frame, all of it or nothing.
    func handle(_ frame: YapMeshFrame, _ exchange: YapMeshExchange) throws -> Answer {
        arrivals = []
        return try change {
            var answer = Answer()
            switch frame {
            case .roster(let data):
                let theirs = try YapMeshRoster(data: data)
                guard theirs.identityKey == exchange.identity || exchange.isOwn else { break }
                try take(theirs)
                answer.hasChanged = true
            case .offer(let ids):
                answer.frames = [.want(try ids.filter { try !has($0) })]
            case .want(let ids):
                for id in ids where exchange.offered.contains(id) { if let frame = try hand(id, exchange) { answer.frames.append(frame) } }
                answer.frames.append(.done)
                answer.hasChanged = !ids.isEmpty
            case .envelope(let from, let data):
                answer.hasChanged = try take(data, from: exchange.isOwn && from != YapMeshFrame.nobody ? from : exchange.identity, exchange)
            case .slip(let slip):
                answer.hasChanged = try take(slip, exchange)
            case .done:
                let isWaiting = try db.int("SELECT COUNT(*) FROM parked") > 0
                guard !exchange.hasToldKnown || (exchange.arrived > 0 && (isWaiting || exchange.arrived >= limits.page / 2)) else { break }
                exchange.hasToldKnown = true
                exchange.arrived = 0
                answer.frames = [.known(try shared(with: exchange).prefix(YapMeshFrame.maxKnownChats).map { try store.known($0) })]
                let missing = try missing(exchange)
                if !missing.isEmpty { answer.frames.append(.lacking(missing)) }
            case .known(let known):
                answer.hasChanged = try fill(known, exchange)
            case .delivered(let ids):
                guard exchange.isOwn else { break }
                for id in ids { answer.hasChanged = try setDelivered("id = ?1", [.blob(id)], exchange.kind, now()) || answer.hasChanged }
                exchange.toldDelivered.formUnion(ids)
            case .bye: exchange.isOver = true
            case .blobWant(let id, let from): answer.frames = try handOver(id, from: Int(from), exchange)
            case .blob(let id, let index, let piece): (answer.frames, answer.hasChanged) = try takePiece(piece, Int(index), of: id, exchange)
            case .blobHave(let ids):
                exchange.lacks.subtract(ids)
                answer.frames = try askForFiles(exchange)
            case .lacking(let ids):
                answer.hasChanged = try giveBack(ids, exchange)
                answer.frames = try repost(ids, exchange)
            case .live(let live): if !exchange.isOwn { answer.live = live }
            case .tips(let tips): (answer.frames, answer.hasChanged) = try compare(tips, exchange)
            case .groupKnown(let known): (answer.frames, answer.hasChanged) = try pass(known, exchange)
            case .groupKey(let data): try takeKey(data, exchange)
            case .post(let data): (answer.frames, answer.hasChanged) = try takePost(data, exchange)
            case .keyless(let id):
                exchange.keysTold.remove(id)
                exchange.handed = YapMeshRecent()
                exchange.tips = [:]
            case .parting(let data): answer.hasChanged = try takeParting(data, exchange)
            case .pieceWant(let id, let pieces): answer.frames = try handOver(id, pieces.map(Int.init), exchange)
            case .token, .aside, .unknown: break
            }
            guard !isLocked() else { throw YapMesh.Failure.locked }
            answer.arrived = arrivals
            return answer
        }
    }

    private func has(_ id: Data) throws -> Bool {
        try db.int("SELECT EXISTS (SELECT 1 FROM envelopes WHERE id = ?1) OR EXISTS (SELECT 1 FROM slips WHERE id = ?1)", [.blob(id)]) == 1
    }

    private func hand(_ id: Data, _ exchange: YapMeshExchange) throws -> YapMeshFrame? {
        if let slip = try db.first("SELECT kind, toward, signed FROM slips WHERE id = ?1", [.blob(id)], { row in
            YapMeshSlip.Kind(rawValue: UInt8(clamping: row.int(0))).map { YapMeshSlip(kind: $0, toward: row.blob(1), data: row.blob(2)) }
        }) { return slip.map { .slip($0) } }
        guard let (data, source, device) = try db.first(
            "SELECT bytes, source, for_device FROM envelopes WHERE id = ?1 AND bytes IS NOT NULL", [.blob(id)],
            { ($0.blob(0), $0.blob(1), $0.blob(2)) }) else { return nil }
        if exchange.isOwn, device != exchange.device { try db.run("UPDATE envelopes SET handed = 1 WHERE id = ?1", [.blob(id)]) }
        return .envelope(from: exchange.isOwn ? source : YapMeshFrame.nobody, data)
    }

    // MARK: - What the other side lacks

    func shared(with exchange: YapMeshExchange) throws -> [Data] {
        if exchange.isOwn { return try store.chatIDs() + [privateLog] }
        guard isContact(exchange.identity) else { return [] }
        // Also when there is none here yet: that is what a new device has to say.
        return [YapMesh.conversation(me, exchange.identity)]
    }

    private func fill(_ known: [YapMeshKnown], _ exchange: YapMeshExchange) throws -> Bool {
        guard let device = try reachable(exchange.identity).first(where: { $0.id == exchange.device }) else { return false }
        let theirs = Dictionary(known.map { ($0.conversation, $0) }) { a, _ in a }
        var hasChanged = false
        for conversation in try shared(with: exchange) {
            let chat = try store.chat(conversation)
            guard chat != nil || conversation == privateLog else { continue }
            // There was no more room in what the other side said: of this one nothing is known.
            if theirs[conversation] == nil, known.count >= YapMeshFrame.maxKnownChats { continue }
            var missing: [(place: YapMeshPlace, id: Data)] = []
            for (stream, count) in try store.known(conversation).streams {
                let has = theirs[conversation]?.streams[stream] ?? 0, base = UInt64(stream.epoch) << 32
                if !exchange.isOwn, has > 0, try store.device(stream.device)?.identity == me {
                    hasChanged = try setDelivered(
                        "conversation = ?1 AND author_device = ?2 AND seq > ?3 AND seq <= ?4",
                        [.blob(conversation), .blob(stream.device), .number(base), .number(base + UInt64(has))], exchange.kind, now())
                        || hasChanged
                }
                guard has < count else { continue }
                missing += try db.all(
                    """
                    SELECT t, depth, author_device, seq, id FROM ops
                    WHERE conversation = ?1 AND author_device = ?2 AND seq > ?3 AND seq <= ?4 AND NOT EXISTS (
                        SELECT 1 FROM envelopes WHERE op = ops.id AND for_device = ?5 AND bytes IS NOT NULL)
                    ORDER BY seq LIMIT \(limits.page)
                    """,
                    [.blob(conversation), .blob(stream.device), .number(base + UInt64(has)), .number(base + UInt64(count)),
                     .blob(device.id)]) { row in
                        let id = row.blob(4)
                        return (YapMeshPlace(time: row.number(0), depth: row.number(1), device: row.blob(2), seq: row.number(3), id: id), id)
                    }
            }
            for (_, id) in missing.sorted(by: { $0.place < $1.place }).prefix(limits.page) {
                guard let (op, author) = try store.op(id) else { continue }
                try seal(op, author, peer: chat?.card, to: device)
                hasChanged = true
            }
        }
        return hasChanged
    }

    // MARK: - An envelope

    private func take(_ data: Data, from source: Data, _ exchange: YapMeshExchange) throws -> Bool {
        let envelope = try YapMeshEnvelope(data: data), id = envelope.id
        guard try !has(id) else { return false }
        // What is for this device is opened, whatever the clocks of the two say.
        if envelope.isRouted(to: keys.deviceID) { return try open(envelope, id, from: source, exchange) }
        guard envelope.expires > YapMesh.milliseconds(now()) else { return false }
        // Only what is for one's own devices, or what one of them sent. Nobody else's post is taken.
        for device in try store.devices(of: me) where device.entry.state == .inUse && envelope.isRouted(to: device.id) {
            try carry(envelope, for: device.id, source: source, .inbound)
            return true
        }
        guard exchange.isOwn else { return false }
        for (device, state) in try db.all("SELECT device, state FROM devices WHERE identity <> ?1", [.blob(me)], { ($0.blob(0), $0.int(1)) })
        where state == 1 && envelope.isRouted(to: device) {
            try carry(envelope, for: device, source: source, .outbound)
            return true
        }
        return false
    }

    private func carry(_ envelope: YapMeshEnvelope, for device: Data, source: Data, _ origin: Origin) throws {
        try keep(envelope, for: device, source: source, origin: origin)
        // The oldest goes first, and never one that was sealed here. Its id stays, or it would come back.
        try trim("for_device = ?1", [.blob(device)], count: limits.carriedCount, bytes: limits.carriedBytes)
        try trim("?1 = ?1", [.int(1)], count: .max, bytes: limits.carriedTotal)
    }

    private func trim(_ which: String, _ values: [YapMeshDatabase.Value], count: Int, bytes: Int) throws {
        let carried = "origin <> 1 AND bytes IS NOT NULL AND \(which)"
        let (held, size) = try db.first("SELECT COUNT(*), SUM(LENGTH(bytes)) FROM envelopes WHERE \(carried)", values) {
            (Int($0.int(0)), Int($0.int(1)))
        } ?? (0, 0)
        guard held > count || size > bytes else { return }
        var left = (count: held, bytes: size)
        for (row, length) in try db.all(
            "SELECT rowid, LENGTH(bytes) FROM envelopes WHERE \(carried) ORDER BY added, rowid", values, { ($0.int(0), Int($0.int(1))) }) {
            guard left.count > count || left.bytes > bytes else { break }
            try db.run("UPDATE envelopes SET bytes = NULL WHERE rowid = ?1", [.int(row)])
            left = (left.count - 1, left.bytes - length)
        }
    }

    /// Kept without its bytes: it has been dealt with, and is not taken again.
    private func spend(_ envelope: YapMeshEnvelope, _ id: Data, source: Data) throws {
        try keep(envelope, for: keys.deviceID, source: source, origin: .inbound)
        // For longer than whoever sent it goes on offering it.
        try db.run(
            "UPDATE envelopes SET bytes = NULL, expires = ?2 WHERE id = ?1",
            [.blob(id), .date(now().addingTimeInterval(2 * YapMeshEnvelope.lifetime))])
    }

    /// As good as one that was never here: anybody can make as many of those as they like.
    private func refuse(_ envelope: YapMeshEnvelope, _ id: Data) throws {
        try spend(envelope, id, source: YapMeshFrame.nobody)
        try trimTombstones(of: me)
    }

    /// The oldest go. An envelope that comes after all is carried until it is too old, and nothing worse.
    private func trimTombstones(of identity: Data) throws {
        try db.run(
            """
            DELETE FROM envelopes WHERE rowid IN (
                SELECT rowid FROM envelopes WHERE source = ?1 AND bytes IS NULL
                    AND for_device IN (SELECT device FROM devices WHERE identity = ?2)
                ORDER BY added DESC, rowid DESC LIMIT -1 OFFSET ?3)
            """, [.blob(YapMeshFrame.nobody), .blob(identity), .int(Int64(limits.tombstones))])
    }

    private func open(_ envelope: YapMeshEnvelope, _ id: Data, from source: Data, _ exchange: YapMeshExchange) throws -> Bool {
        guard source == me || isContact(source) else { return false }
        let content: YapMeshContent
        do { content = try db.attempt { try unseal(envelope, from: source) } } catch let failure as YapMesh.Failure
            where [.notAuthentic, .malformed, .tooLarge, .closed].contains(failure) {
            // Whoever sealed it begins again. Nothing of it was kept but that it was here.
            try refuse(envelope, id)
            try keep(.reset, YapMeshReset(session: envelope.header.session, envelope: id, at: now(), keys: keys).data, toward: source)
            return true
        }
        do {
            let count = try db.attempt { try settle(content, from: source) }
            exchange.arrived += max(count, 1)
        } catch let failure as YapMesh.Failure where [.notAuthentic, .malformed].contains(failure) {
            // It was sealed by them, and is not what it says. Nobody is told that it arrived.
            try refuse(envelope, id)
            return false
        }
        try spend(envelope, id, source: source)
        try keep(.receipt, YapMeshReceipt(envelopes: [id], at: now(), keys: keys).data, toward: source)
        return true
    }

    /// What is in it. What became of the ratchet is kept in the same transaction as the op.
    private func unseal(_ envelope: YapMeshEnvelope, from source: Data) throws -> YapMeshContent {
        let session = envelope.header.session
        var ratchet: YapMeshRatchet, device: Data
        if let known = try store.ratchet(session) {
            (ratchet, device) = known
        } else {
            guard let opening = envelope.opening else { throw YapMesh.Failure.notAuthentic }
            // It has to hold now, and not only when this was sealed: it is renewed two months before it ends,
            // and nothing is on its way for longer than one. Whoever is refused seals again with the new one.
            do { try opening.certificate.verify(identityKey: source, now: now()) } catch { throw YapMesh.Failure.notAuthentic }
            guard opening.certificate.deviceID != keys.deviceID else { throw YapMesh.Failure.notAuthentic }
            device = opening.certificate.deviceID
            try learn(YapMeshRoster.Entry(certificate: opening.certificate, state: .inUse, since: YapMeshClock.hlc(now())), of: source)
            ratchet = try YapMeshRatchet(
                answering: YapMeshEnds(identity: source, device: device, otherIdentity: me, otherDevice: keys.deviceID),
                opening: opening.key, theirBox: opening.certificate.boxPublicKey, myBox: keys.certificate.boxPublicKey, agree: agree)
            guard ratchet.id == session else { throw YapMesh.Failure.notAuthentic }
        }
        guard let sender = try store.device(device), sender.identity == source, sender.entry.state == .inUse
        else { throw YapMesh.Failure.notAuthentic }
        let ends = YapMeshEnds(identity: source, device: device, otherIdentity: me, otherDevice: keys.deviceID)
        let opened = try ratchet.open(envelope.header, envelope.body, associated: envelope.associated(ends), agree: agree) {
            try store.skippedKey(session, $0, $1)
        }
        try store.save(ratchet, with: device, now: now())
        try store.settle(opened, session, now: now())
        return try YapMeshContent(data: YapMeshPadding.unpad(opened.plain))
    }

    // MARK: - Slips

    private func keep(_ kind: YapMeshSlip.Kind, _ data: Data, toward: Data) throws {
        let slip = YapMeshSlip(kind: kind, toward: toward, data: data)
        try db.run(
            "INSERT OR IGNORE INTO slips VALUES (?1, ?2, ?3, ?4, ?5)",
            [.blob(slip.id), .int(Int64(kind.rawValue)), .blob(toward), .blob(data), .date(now())])
        // The oldest go. What a receipt would have said comes out as well when two say how far they have a chat.
        try db.run(
            "DELETE FROM slips WHERE rowid IN (SELECT rowid FROM slips WHERE toward = ?1 ORDER BY added DESC, rowid DESC LIMIT -1 OFFSET ?2)",
            [.blob(toward), .int(Int64(limits.slips))])
    }

    private func take(_ slip: YapMeshSlip, _ exchange: YapMeshExchange) throws -> Bool {
        // For this person, or on its way from one of their own devices.
        guard slip.toward == me || exchange.isOwn, try !has(slip.id) else { return false }
        switch slip.kind {
        case .receipt:
            let receipt = try YapMeshReceipt(data: slip.data)
            guard let signer = try store.device(receipt.device), receipt.isSigned(by: signer.entry.certificate) else { return false }
            var isNew = false
            for id in receipt.envelopes {
                // The news may be here before the envelope. It is not to be carried any more then.
                try db.run(
                    "INSERT OR IGNORE INTO envelopes (id, for_device, source, origin, expires, added) VALUES (?1, ?2, ?3, 0, ?4, ?5)",
                    [.blob(id), .blob(receipt.device), .blob(YapMeshFrame.nobody),
                     .date(now().addingTimeInterval(2 * YapMeshEnvelope.lifetime)), .date(now())])
                isNew = try db.int("SELECT changes()") > 0 || isNew
                // Only of what was for that very device: nobody can have somebody else's dropped.
                guard let op = try db.first(
                    "SELECT op FROM envelopes WHERE id = ?1 AND for_device = ?2", [.blob(id), .blob(receipt.device)],
                    { $0.isNull(0) ? Data() : $0.blob(0) }) else { continue }
                try db.run("UPDATE envelopes SET bytes = NULL WHERE id = ?1", [.blob(id)])
                if !op.isEmpty, signer.identity != me {
                    _ = try setDelivered("id = ?1", [.blob(op)], exchange.kind, YapMesh.date(receipt.at))
                }
            }
            if isNew { try trimTombstones(of: signer.identity) }
        case .reset:
            let reset = try YapMeshReset(data: slip.data)
            guard let signer = try store.device(reset.device), reset.isSigned(by: signer.entry.certificate) else { return false }
            try begin(again: reset, signer)
        }
        try keep(slip.kind, slip.data, toward: slip.toward)
        return true
    }

    /// The other device could not open something: another session, and everything that is still on its way
    /// in the old one is sealed again.
    private func begin(again reset: YapMeshReset, _ device: YapMeshStore.Device) throws {
        let isMine = try db.int(
            "SELECT COUNT(*) FROM envelopes WHERE id = ?1 AND for_device = ?2 AND session = ?3 AND origin = 1",
            [.blob(reset.envelope), .blob(device.id), .blob(reset.session)]) == 1
        // One that is carried is of no use to anybody any more.
        try db.run(
            "UPDATE envelopes SET bytes = NULL WHERE id = ?1 AND for_device = ?2 AND origin <> 1", [.blob(reset.envelope), .blob(device.id)])
        guard isMine else { return }
        try db.run("UPDATE sessions SET archived = ?2 WHERE id = ?1 AND archived IS NULL", [.blob(reset.session), .date(now())])
        let ops = try db.all(
            """
            SELECT DISTINCT op FROM envelopes WHERE for_device = ?1 AND session = ?2 AND origin = 1 AND op IS NOT NULL
                AND (bytes IS NOT NULL OR id = ?3) ORDER BY added, rowid
            """, [.blob(device.id), .blob(reset.session), .blob(reset.envelope)]) { $0.blob(0) }
        try db.run("UPDATE envelopes SET bytes = NULL WHERE for_device = ?1 AND session = ?2", [.blob(device.id), .blob(reset.session)])
        for id in ops {
            // Another envelope of the same session was refused before this one, and all were sealed again then.
            guard try db.int(
                "SELECT COUNT(*) FROM envelopes WHERE op = ?1 AND for_device = ?2 AND bytes IS NOT NULL", [.blob(id), .blob(device.id)]
            ) == 0 else { continue }
            try db.run(
                "INSERT INTO refusals VALUES (?1, ?2, 1) ON CONFLICT(op, device) DO UPDATE SET count = count + 1", [.blob(id), .blob(device.id)])
            let count = try db.int("SELECT count FROM refusals WHERE op = ?1 AND device = ?2", [.blob(id), .blob(device.id)])
            if count > Int64(limits.refusals) {
                try db.run("UPDATE messages SET state = 2 WHERE id = ?1 AND mine = 1 AND state = 0", [.blob(id)])
            } else {
                try reseal(id, to: device)
            }
        }
    }

    func reseal(_ id: Data, to device: YapMeshStore.Device) throws {
        guard device.entry.state == .inUse, let (op, author) = try store.op(id) else { return }
        let chat = try store.chat(op.conversation)
        guard chat != nil || op.conversation == privateLog else { return }
        try seal(op, author, peer: chat?.card, to: device)
    }

    func setDelivered(
        _ which: String, _ values: [YapMeshDatabase.Value], _ kind: YapMeshTransportKind, _ at: Date
    ) throws -> Bool {
        let next = values.count + 1
        try db.run(
            "UPDATE messages SET state = 1, state_over = ?\(next), state_at = ?\(next + 1) WHERE mine = 1 AND state NOT IN (1, 3) AND \(which)",
            values + [.int(Int64(kind.rawValue)), .date(at)])
        return try db.int("SELECT changes()") > 0
    }

    // MARK: - Every now and then

    /// Lets go of what is of no use any more, and seals again what has waited for a month.
    func tidy() throws {
        let now = now(), slips = now.addingTimeInterval(-Self.slipLifetime)
        try change {
            try stripWhatHasArrived()
            let late = try db.all(
                "SELECT op, for_device FROM envelopes WHERE origin = 1 AND bytes IS NOT NULL AND op IS NOT NULL AND expires <= ?1",
                [.date(now)]) { ($0.blob(0), $0.blob(1)) }
            try db.run("DELETE FROM envelopes WHERE expires <= ?1", [.date(now)])
            for (op, device) in late { if let device = try store.device(device) { try reseal(op, to: device) } }
            try db.run("DELETE FROM slips WHERE added <= ?1", [.date(slips)])
            try db.run("DELETE FROM skipped_keys WHERE at <= ?1", [.date(now.addingTimeInterval(-YapMeshRatchet.skippedLifetime))])
            try db.run("DELETE FROM sessions WHERE archived <= ?1", [.date(slips)])
        }
    }
}

/// An op that came before what it was written after.
struct YapMeshParked {
    let content: YapMeshContent
    let sealer: Data

    init(_ content: YapMeshContent, _ sealer: Data) {
        self.content = content
        self.sealer = sealer
    }

    init(data: Data) throws {
        var reader = YapMeshReader(data)
        sealer = try reader.take(YapMesh.keyBytes)
        content = try YapMeshContent(data: reader.remaining())
    }

    var data: Data { sealer + content.data }
}
