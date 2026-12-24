import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

// What members of a group tell each other when they meet. Any of them may hand over what any of them wrote:
//
//   tips        one hash for each log the two share. The same hash is the same log, and all there is to say
//   groupKnown  for the others, how far this side has them
//   groupKey    the sender key for a log, sealed for this one device
//   post        an op that the other side lacks, sealed with that key
//   parting     "you are not in this group any more", from its admin
extension YapMeshMailroom {
    // MARK: - Who may have what

    /// Everything that is here of a group, for a device of one's own. For somebody else what they may read, by
    /// the latest manifest there is here.
    func sharedLogs(with exchange: YapMeshExchange) throws -> [YapMeshStore.Log] {
        try store.groupIDs().flatMap { group -> [YapMeshStore.Log] in
            let logs = try store.logs(of: group)
            if exchange.isOwn { return logs }
            guard let since = try store.chat(group)?.manifest?.member(exchange.identity)?.since else { return [] }
            return logs.filter { $0.epoch >= since }
        }
    }

    // MARK: - Told on every link

    func gossip(_ exchange: YapMeshExchange) throws -> [YapMeshFrame] {
        var frames: [YapMeshFrame] = [], tips: [YapMeshTip] = []
        for group in try store.groupIDs() {
            for frame in try partings(of: group, exchange) { frames.append(frame) }
        }
        let logs = try sharedLogs(with: exchange)
        for log in logs {
            let hash = YapMeshTip.hash(try store.heads(log.id).map(\.id))
            guard exchange.tips[log.id] != hash else { continue }
            exchange.tips[log.id] = hash
            tips.append(YapMeshTip(log: log.id, hash: hash))
        }
        for start in stride(from: 0, to: tips.count, by: YapMeshFrame.maxIDs) {
            frames.append(.tips(Array(tips[start..<min(start + YapMeshFrame.maxIDs, tips.count)])))
        }
        // Ops of which only the place is here: whoever handed them on had deleted the message for themselves.
        var lacking: [Data] = []
        for log in logs {
            lacking += try db.all(
                """
                SELECT id FROM ops WHERE conversation = ?1 AND stripped = 2 AND NOT EXISTS (
                    SELECT 1 FROM messages WHERE id IN (ops.id, ops.target) AND removed NOT IN (0, \(YapMeshRemoval.missing.rawValue)))
                """, [.blob(log.id)]) { $0.blob(0) }.filter { !exchange.lackingTold.contains($0) }
        }
        if !lacking.isEmpty {
            let asked = Array(lacking.prefix(YapMeshFrame.maxIDs))
            exchange.lackingTold.formUnion(asked)
            frames.append(.lacking(asked))
        }
        return frames
    }

    /// The other side has said what it has, by one hash for each log.
    func compare(_ tips: [YapMeshTip], _ exchange: YapMeshExchange) throws -> (frames: [YapMeshFrame], hasChanged: Bool) {
        let shared = Set(try sharedLogs(with: exchange).map(\.id))
        var known: [YapMeshKnown] = [], hasChanged = false
        for tip in tips {
            guard shared.contains(tip.log) else {
                // One that is new here. Whether it is taken is decided by its first op.
                let nothing = YapMeshKnown(conversation: tip.log, streams: [:])
                if try store.log(tip.log) == nil, exchange.tells(nothing, to: tip.hash) { known.append(nothing) }
                continue
            }
            if YapMeshTip.hash(try store.heads(tip.log).map(\.id)) == tip.hash {
                if !exchange.isOwn {
                    hasChanged = try setDelivered("log = ?1", [.blob(tip.log)], exchange.kind, now()) || hasChanged
                }
            } else {
                let mine = try store.known(tip.log)
                if exchange.tells(mine, to: tip.hash) { known.append(mine) }
            }
        }
        return (known.isEmpty ? [] : [.groupKnown(known)], hasChanged)
    }

    /// Hands over what the other side lacks, a page at a time, and asks for what this side lacks.
    func pass(_ known: [YapMeshKnown], _ exchange: YapMeshExchange) throws -> (frames: [YapMeshFrame], hasChanged: Bool) {
        let theirs = Dictionary(known.map { ($0.conversation, $0) }) { a, _ in a }
        var frames: [YapMeshFrame] = [], asks: [YapMeshKnown] = [], hasChanged = false, left = limits.posts
        // The latest first: it says who may read what was before.
        for log in try sharedLogs(with: exchange).sorted(by: { $0.epoch > $1.epoch }) {
            guard let known = theirs[log.id] else { continue }
            let mine = try store.known(log.id)
            if known.streams.contains(where: { $0.value > mine.streams[$0.key] ?? 0 }),
               exchange.tells(mine, to: YapMeshFrame.groupKnown([known]).data) { asks.append(mine) }
            var missing: [(place: YapMeshPlace, id: Data)] = []
            for (stream, count) in mine.streams {
                let has = min(known.streams[stream] ?? 0, count), base = UInt64(stream.epoch) << 32
                if !exchange.isOwn, has > 0, try store.device(stream.device)?.identity == me {
                    hasChanged = try setDelivered(
                        "log = ?1 AND author_device = ?2 AND seq > ?3 AND seq <= ?4",
                        [.blob(log.id), .blob(stream.device), .number(base), .number(base + UInt64(has))], exchange.kind, now()) || hasChanged
                }
                guard has < count else { continue }
                missing += try db.all(
                    "SELECT t, depth, author_device, seq, id FROM ops WHERE conversation = ?1 AND author_device = ?2 AND seq > ?3 ORDER BY seq",
                    [.blob(log.id), .blob(stream.device), .number(base + UInt64(has))]) { row in
                        let id = row.blob(4)
                        return (YapMeshPlace(time: row.number(0), depth: row.number(1), device: row.blob(2), seq: row.number(3), id: id), id)
                    }.filter { UInt32(truncatingIfNeeded: $0.0.seq >> 32) == stream.epoch }
            }
            let all = missing.filter { !exchange.handed.contains($0.id) }.sorted { $0.place < $1.place }, next = all.prefix(left).map(\.id)
            left -= next.count
            frames += try posts(next, log.id, exchange)
            // Once these are there, the other side says how far it is, and gets the next page.
            if next.count < all.count { frames.append(.groupKnown([mine])) }
        }
        return ((asks.isEmpty ? [] : [.groupKnown(asks)]) + frames, hasChanged)
    }

    /// Ops of a log, sealed with this device's key for it. The key goes first, once for each link.
    private func posts(_ ids: [Data], _ log: Data, _ exchange: YapMeshExchange) throws -> [YapMeshFrame] {
        guard !ids.isEmpty, let device = try store.device(exchange.device), device.entry.state == .inUse else { return [] }
        var frames: [YapMeshFrame] = [], key = try senderKey(log)
        for id in ids {
            guard let (op, author) = try store.op(id) else { continue }
            if key.isWornOut { key = YapMeshSenderKey(log: log, device: keys.deviceID) }
            if exchange.keysTold.insert(key.id).inserted { frames.append(.groupKey(try box(key.data, for: device))) }
            frames.append(.post(try key.seal(YapMeshContent(op: op, author: author, peer: nil).data).data))
            exchange.handed.insert(id)
        }
        try db.run("INSERT OR REPLACE INTO sender_keys VALUES (?1, ?2)", [.blob(log), db.seal(key.data, "sender_keys", log)])
        return frames
    }

    private func senderKey(_ log: Data) throws -> YapMeshSenderKey {
        try db.first("SELECT state_sealed FROM sender_keys WHERE log = ?1", [.blob(log)]) { $0.blob(0) }
            .map { try YapMeshSenderKey(data: db.open($0, "sender_keys", log)) } ?? YapMeshSenderKey(log: log, device: keys.deviceID)
    }

    /// Asked for by somebody of whom only the place of these is known.
    func repost(_ ids: [Data], _ exchange: YapMeshExchange) throws -> [YapMeshFrame] {
        let shared = Set(try sharedLogs(with: exchange).map(\.id))
        var byLog: [Data: [Data]] = [:]
        for id in ids.prefix(limits.page) {
            guard let (op, _) = try store.op(id), op.content != .withheld, shared.contains(op.conversation) else { continue }
            byLog[op.conversation, default: []].append(id)
        }
        return try byLog.flatMap { try posts($0.value, $0.key, exchange) }
    }

    // MARK: - A sender key, for one device

    private static let boxNonce = try! ChaChaPoly.Nonce(data: Data(count: 12))

    /// Both box keys and one made for this are in it: it opens for that device alone, and is from this one.
    private func boxKey(_ one: Data, _ two: Data, _ ephemeral: Data, from: Data, to: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: one + two), salt: Data(YapMesh.domain.utf8), info: YapMesh.label("group-key") + ephemeral + from + to,
            outputByteCount: 32)
    }

    private func box(_ plain: Data, for device: YapMeshStore.Device) throws -> Data {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey(), theirs = device.entry.certificate.boxPublicKey
        let opening = ephemeral.publicKey.rawRepresentation
        let key = try boxKey(
            YapMesh.agree(ephemeral, theirs), YapMesh.bytes(keys.agree(with: theirs)), opening, from: keys.deviceID, to: device.id)
        let box = try ChaChaPoly.seal(plain, using: key, nonce: Self.boxNonce)
        return opening + box.ciphertext + box.tag
    }

    func takeKey(_ data: Data, _ exchange: YapMeshExchange) throws {
        guard data.count > 48, exchange.keys.count < 1_000, let device = try store.device(exchange.device), device.entry.state == .inUse else { return }
        let opening = data.prefix(32).bytes
        let key = try boxKey(
            YapMesh.bytes(keys.agree(with: opening)), YapMesh.bytes(keys.agree(with: device.entry.certificate.boxPublicKey)), opening,
            from: device.id, to: keys.deviceID)
        guard let box = try? ChaChaPoly.SealedBox(nonce: Self.boxNonce, ciphertext: data.dropFirst(32).dropLast(16), tag: data.suffix(16)),
              let plain = try? ChaChaPoly.open(box, using: key), let sender = try? YapMeshSenderKey(data: plain), sender.device == exchange.device
        else { throw YapMesh.Failure.notAuthentic }
        exchange.keys[sender.id] = sender
    }

    // MARK: - An op of a group

    func takePost(_ data: Data, _ exchange: YapMeshExchange) throws -> (frames: [YapMeshFrame], hasChanged: Bool) {
        let post = try YapMeshPost(data: data)
        guard var key = exchange.keys[post.key] else { return ([.keyless(post.key)], false) }
        guard let plain = try? key.open(post) else {
            exchange.keys[post.key] = nil
            return ([.keyless(post.key)], false)
        }
        exchange.keys[post.key] = key
        let content = try YapMeshContent(data: plain)
        guard content.op.conversation == post.log else { throw YapMesh.Failure.notAuthentic }
        do {
            let hasChanged = try db.attempt { try settle(post: content, from: exchange.identity) }
            // Only now: before, it was no more than what the other side says it is.
            exchange.handed.insert(content.op.id)
            if hasChanged { try letGoOfLeavers() }
            return ([], hasChanged)
        } catch let failure as YapMesh.Failure where [.notAuthentic, .malformed, .notAContact].contains(failure) {
            // Whoever handed it on may not have looked. It is not kept, and the link is as good as before.
            return ([], false)
        }
    }

    private func settle(post content: YapMeshContent, from sealer: Data) throws -> Bool {
        guard try apply(post: content, from: sealer) else { return false }
        var ready = [content.op.id]
        while let id = ready.popLast() {
            for (waiting, sealed) in try db.all(
                "SELECT op_id, content_sealed FROM parked WHERE missing = ?1", [.blob(id)], { ($0.blob(0), $0.blob(1)) }) {
                let parked = try YapMeshParked(data: db.open(sealed, "parked", waiting))
                try db.run("DELETE FROM parked WHERE op_id = ?1", [.blob(waiting)])
                if (try? db.attempt { try apply(post: parked.content, from: parked.sealer) }) == true { ready.append(waiting) }
            }
        }
        try store.refresh(store.thread(of: content.op.conversation))
        return true
    }

    /// Whether it stands. `sealer` is who handed it over, which says nothing of who wrote it.
    private func apply(post content: YapMeshContent, from sealer: Data) throws -> Bool {
        let op = content.op
        if op.kind == .manifest { return try take(manifest: content, from: sealer) }
        guard let log = try store.log(op.conversation), let chat = try store.chat(log.group), op.kind.isOfAGroup,
              sealer == me || (chat.manifest?.member(sealer)).map({ $0.since <= log.epoch }) == true
        else { throw YapMesh.Failure.notAuthentic }
        if try store.hasOp(op.id) { return try restore(op, content.author) }
        guard let author = try store.manifest(log).members.map(\.card.identityKey).first(where: { YapMeshRoster.isAuthentic(content.author, $0) }),
              op.isSigned(by: content.author)
        else { throw YapMesh.Failure.notAuthentic }
        if try store.device(op.author) == nil {
            try learn(YapMeshRoster.Entry(certificate: content.author, state: .inUse, since: op.hlc), of: author)
        }
        guard try store.device(op.author)?.identity == author else { throw YapMesh.Failure.notAuthentic }
        try checkBody(op, by: author)
        guard let standing = try standing(of: content, from: sealer) else { return false }
        try insert(op, by: author, content.author, standing: standing, isCut: isCut(op.stream, op.number, author, in: log))
        if sealer == me { forgetOld(op) }
        return true
    }

    /// Written by somebody after the group went on without them.
    private func isCut(_ stream: YapMeshKnown.Stream, _ number: UInt32, _ author: Data, in log: YapMeshStore.Log) throws -> Bool {
        for next in try store.logs(of: log.group) where next.epoch == log.epoch + 1 {
            let manifest = try store.manifest(next)
            if manifest.before == log.id, manifest.member(author) == nil, number > manifest.cut.streams[stream] ?? 0 { return true }
        }
        return false
    }

    private func take(manifest content: YapMeshContent, from sealer: Data) throws -> Bool {
        let op = content.op
        guard try !store.hasOp(op.id) else { return false }
        guard !op.isStripped else { throw YapMesh.Failure.malformed }
        let manifest = try YapMeshManifest(data: op.body), chat = try store.chat(manifest.group), latest = chat?.manifest
        guard op.conversation == manifest.log, op.prev.isEmpty, op.depth == 1, op.number == 1,
              YapMeshRoster.isAuthentic(content.author, manifest.admin), op.isSigned(by: content.author)
        else { throw YapMesh.Failure.notAuthentic }
        // Only somebody this person knows can put them into a group.
        guard sealer == me || manifest.admin == me || chat != nil || isContact(manifest.admin) else { throw YapMesh.Failure.notAContact }
        if sealer != me {
            func mayRead(_ identity: Data) -> Bool {
                manifest.member(identity) != nil || (latest?.member(identity)).map { $0.since <= manifest.epoch } == true
            }
            guard mayRead(me), mayRead(sealer) else { throw YapMesh.Failure.notAuthentic }
        }
        if try store.device(op.author) == nil {
            try learn(YapMeshRoster.Entry(certificate: content.author, state: .inUse, since: op.hlc), of: manifest.admin)
        }
        guard let device = try store.device(op.author), device.identity == manifest.admin,
              device.entry.state == .inUse || op.hlc <= device.entry.since else { throw YapMesh.Failure.notAuthentic }
        try keep(manifest, op: op.id)
        try insert(op, by: manifest.admin, content.author, standing: [])
        try follow(manifest)
        if sealer == me { forgetOld(op) }
        return true
    }

    /// Before its op: that has to be told apart from one of a chat of two.
    private func keep(_ manifest: YapMeshManifest, op: Data) throws {
        let latest = try store.chat(manifest.group)?.manifest
        if latest.map({ ($0.epoch, $0.log.hex) < (manifest.epoch, manifest.log.hex) }) ?? true { try store.save(group: manifest) }
        try db.run(
            "INSERT OR REPLACE INTO logs VALUES (?1, ?2, ?3, ?4)",
            [.blob(manifest.log), .blob(manifest.group), .int(Int64(manifest.epoch)), .blob(op)])
    }

    /// What another manifest means for what is here already.
    private func follow(_ manifest: YapMeshManifest) throws {
        if let before = try store.log(manifest.before), before.group == manifest.group {
            let gone = try store.manifest(before).members.map(\.card.identityKey).filter { manifest.member($0) == nil }
            for (id, device, seq, target) in try db.all(
                "SELECT id, author_device, seq, target FROM ops WHERE conversation = ?1 AND struck = 0", [.blob(before.id)],
                { ($0.blob(0), $0.blob(1), $0.number(2), $0.isNull(3) ? nil : $0.blob(3)) }) {
                guard let author = try store.device(device)?.identity, gone.contains(author),
                      UInt32(truncatingIfNeeded: seq) > manifest.cut.streams[.init(device: device, epoch: UInt32(seq >> 32))] ?? 0 else { continue }
                try db.run("UPDATE ops SET struck = 1 WHERE id = ?1", [.blob(id)])
                try db.run("UPDATE messages SET hidden = 1 WHERE id = ?1", [.blob(id)])
                if let target { try workOut(target) }
            }
        }
        // Another epoch, other keys, also for what is still written into the one before.
        try db.run("DELETE FROM sender_keys WHERE log IN (SELECT id FROM logs WHERE grp = ?1)", [.blob(manifest.group)])
        try workOutScreenshots(manifest.group)
        try findCompanions()
        try store.refresh(manifest.group)
    }

    // MARK: - Being in it no more

    private static func partingKey(_ group: Data) -> String { "parting-\(group.hex)" }

    private func partings(of group: Data, _ exchange: YapMeshExchange) throws -> [YapMeshFrame] {
        guard !exchange.partings.contains(group), let manifest = try store.chat(group)?.manifest else { return [] }
        if exchange.isOwn {
            guard let kept = try store.meta(Self.partingKey(group)) else { return [] }
            exchange.partings.insert(group)
            return [.parting(kept)]
        }
        guard manifest.admin == me, manifest.member(exchange.identity) == nil, try store.names(in: group)[exchange.identity] != nil else { return [] }
        exchange.partings.insert(group)
        return [.parting(try YapMeshParting(manifest, for: exchange.identity, keys: keys).data)]
    }

    func takeParting(_ data: Data, _ exchange: YapMeshExchange) throws -> Bool {
        let parting = try YapMeshParting(data: data)
        guard parting.identity == me, let chat = try store.chat(parting.group), let manifest = chat.manifest, manifest.admin == parting.admin,
              parting.epoch > manifest.epoch, parting.epoch > chat.over, let device = try store.device(parting.device),
              device.identity == parting.admin, device.entry.state == .inUse, parting.isSigned(by: device.entry.certificate)
        else { return false }
        try store.setMeta(Self.partingKey(parting.group), data)
        try end(parting.group, at: parting.epoch)
        return true
    }

    private func end(_ group: Data, at epoch: UInt32) throws {
        try db.run("UPDATE conversations SET over = MAX(over, ?2) WHERE id = ?1", [.blob(group), .int(Int64(epoch))])
        try findCompanions()
    }

    // MARK: - Making and changing one

    /// Of those who can be put into a group: contacts who were met in person, whatever page or script asks.
    private func cards(_ identities: [Data]) throws -> [YapperCard] {
        try Set(identities).subtracting([me]).map {
            guard let card = contacts[$0] else { throw YapMesh.Failure.notAContact }
            guard met.contains($0) else { throw YapMesh.Failure.notMet }
            return card
        }
    }

    func makeGroup(_ name: String, with identities: [Data]) throws -> Data {
        guard !YapperName.name(name).isEmpty, !identities.isEmpty else { throw YapMesh.Failure.empty }
        guard Set(identities).union([me]).count <= YapMeshManifest.maxMembers else { throw YapMesh.Failure.tooManyMembers }
        let members = try ([keys.card] + cards(identities)).map { YapMeshMember(card: $0, since: 1) }
        let manifest = try YapMeshManifest(
            admin: me, salt: YapMesh.randomBytes(YapMeshManifest.saltBytes), epoch: 1, before: Data(count: 16), name: name, members: members)
        return try change {
            try begin(manifest)
            guard !isLocked() else { throw YapMesh.Failure.locked }
            return manifest.group
        }
    }

    /// In a transaction.
    private func begin(_ manifest: YapMeshManifest) throws {
        // The row of the log says in which chat its first op is shown, and the op's id is only known after it.
        try keep(manifest, op: Data(count: 16))
        let op = try add(.manifest, in: manifest.log, manifest.data)
        try db.run("UPDATE logs SET manifest = ?2 WHERE id = ?1", [.blob(manifest.log), .blob(op.id)])
        try follow(manifest)
    }

    /// The next epoch. Whoever is new begins there, unless the admin shares what was before.
    func changeGroup(_ group: Data, name: String? = nil, adding: [Data] = [], sharesHistory: Bool = false, removing: [Data] = []) throws {
        try change {
            try nextEpoch(group, name: name, adding: adding, sharesHistory: sharesHistory, removing: removing)
            guard !isLocked() else { throw YapMesh.Failure.locked }
        }
    }

    private func nextEpoch(_ group: Data, name: String?, adding: [Data], sharesHistory: Bool, removing: [Data]) throws {
        let chat = try chat(group)
        guard let latest = chat.manifest, latest.admin == me, !chat.isOver else { throw YapMesh.Failure.notInGroup }
        let epoch = latest.epoch + 1, gone = Set(removing).subtracting([me])
        var members = latest.members.filter { !gone.contains($0.card.identityKey) }.map {
            // Their card as it is now.
            YapMeshMember(card: contacts[$0.card.identityKey] ?? ($0.card.identityKey == me ? keys.card : $0.card), since: $0.since)
        }
        for card in try cards(adding) where !members.contains(where: { $0.card.identityKey == card.identityKey }) {
            members.append(YapMeshMember(card: card, since: sharesHistory ? 1 : epoch))
        }
        guard members.count <= YapMeshManifest.maxMembers else { throw YapMesh.Failure.tooManyMembers }
        let goneDevices = Set(try gone.flatMap { try store.devices(of: $0).map(\.id) })
        try begin(YapMeshManifest(
            admin: me, salt: latest.salt, epoch: epoch, before: latest.log, name: name ?? latest.name,
            allowsScreenshots: store.allowsScreenshots(group), members: members,
            cut: YapMeshReach(store.known(latest.log).streams.filter { goneDevices.contains($0.key.device) })))
    }

    /// Whoever is not the admin says so in the group, and the admin's device goes on without them. When the admin
    /// leaves, the group is over for everybody.
    func leaveGroup(_ group: Data) throws {
        try change {
            let chat = try chat(group)
            guard let manifest = chat.manifest, !chat.isOver else { throw YapMesh.Failure.notInGroup }
            if manifest.admin == me {
                try nextEpoch(group, name: nil, adding: [], sharesHistory: false, removing: manifest.members.map(\.card.identityKey))
                try end(group, at: manifest.epoch + 2)
            } else {
                _ = try add(.event, in: manifest.log, YapMeshHappening.left.body)
                try end(group, at: manifest.epoch + 1)
            }
            try store.refresh(group)
            guard !isLocked() else { throw YapMesh.Failure.locked }
        }
    }

    private func letGoOfLeavers() throws {
        for group in try store.groupIDs() {
            guard let chat = try store.chat(group), let manifest = chat.manifest, manifest.admin == me, !chat.isOver else { continue }
            let left = try happenings(manifest.log).filter { $0.what == .left && $0.author != me && manifest.member($0.author) != nil }.map(\.author)
            if !left.isEmpty { try nextEpoch(group, name: nil, adding: [], sharesHistory: false, removing: left) }
        }
    }

    // MARK: - Saying something in it

    /// In a transaction of its own.
    func say(_ kind: YapMeshOpKind, inGroup group: Data, body: () throws -> Data, kept: (Data) throws -> Void) throws -> Data {
        try change {
            let chat = try chat(group)
            guard let manifest = chat.manifest, !chat.isOver else { throw YapMesh.Failure.notInGroup }
            guard try db.int("SELECT COUNT(*) FROM messages WHERE conversation = ?1 AND mine = 1 AND state = 0", [.blob(group)]) < limits.waiting
            else { throw YapMesh.Failure.tooManyWaiting }
            try joinIfNeeded(chat)
            let id = try add(kind, in: manifest.log, body()).id
            try store.refresh(group)
            try kept(id)
            guard !isLocked() else { throw YapMesh.Failure.locked }
            return id
        }
    }

    /// Something that is about a chat, whichever kind of chat it is. In a transaction.
    func write(_ kind: YapMeshOpKind, into thread: Data, _ body: Data) throws {
        let chat = try chat(thread)
        guard let manifest = chat.manifest else {
            try write(kind, in: thread, body, with: chat.card)
            return
        }
        guard !chat.isOver else { throw YapMesh.Failure.notInGroup }
        _ = try add(kind, in: manifest.log, body)
    }

    private func joinIfNeeded(_ chat: YapMeshStore.Chat) throws {
        guard try !store.hasJoined(chat, me: me) else { return }
        try write(.privateState, in: privateLog, YapMeshPrivate(chat.id, .join, Data([1])).body, with: nil)
        try findCompanions()
    }

    /// From now on those in it who are no contacts can tell when this person is near, and bring what was said.
    func joinGroup(_ group: Data) throws {
        try change {
            try joinIfNeeded(chat(group))
            guard !isLocked() else { throw YapMesh.Failure.locked }
        }
    }

    /// Only one's own devices are told. Nobody in a group is told who has read what.
    func markGroupRead(_ group: Data) throws {
        let logs = try db.all(
            "SELECT DISTINCT log FROM messages WHERE conversation = ?1 AND unread = 1 AND hidden = 0", [.blob(group)]) { $0.blob(0) }
        try change {
            for log in logs {
                try write(.privateState, in: privateLog, YapMeshPrivate(group, .read, item: log, YapMeshReach(store.known(log).streams).data).body, with: nil)
            }
            try store.refresh(group)
            guard !isLocked() else { throw YapMesh.Failure.locked }
        }
    }

    // MARK: - Screenshots

    /// What was told in a log, the last one first.
    private func happenings(_ log: Data) throws -> [(what: YapMeshHappening, author: Data)] {
        try db.all(
            """
            SELECT id, (SELECT identity FROM devices WHERE device = author_device) FROM ops
            WHERE conversation = ?1 AND kind = \(YapMeshOpKind.event.rawValue) AND struck = 0 AND stripped = 0
            ORDER BY t DESC, depth DESC, author_device DESC, seq DESC, id DESC
            """, [.blob(log)]) { ($0.blob(0), $0.blob(1)) }.compactMap { id, author in
                try store.op(id).flatMap { YapMeshHappening(body: $0.op.body) }.map { ($0, author) }
            }
    }

    /// Between two people both have to allow them: each protects what they wrote. In a group it is for the admin
    /// to say.
    func workOutScreenshots(_ thread: Data) throws {
        guard let chat = try store.chat(thread) else { return }
        let said = try happenings(chat.manifest?.log ?? thread).filter { [.screenshotsAllowed, .screenshotsOff].contains($0.what) }
        func allows(_ identity: Data) -> Bool? { said.first { $0.author == identity }.map { $0.what == .screenshotsAllowed } }
        let shots: Int64
        if let manifest = chat.manifest { shots = allows(manifest.admin) ?? manifest.allowsScreenshots ? 3 : 0 } else {
            shots = (allows(me) == true ? 1 : 0) | (allows(chat.peer) == true ? 2 : 0)
        }
        try db.run("UPDATE conversations SET shots = ?2 WHERE id = ?1", [.blob(thread), .int(shots)])
    }

    /// An event has come, or was made here.
    func happen(_ op: YapMeshOp, by author: Data) throws {
        let thread = try store.thread(of: op.conversation)
        switch YapMeshHappening(body: op.body) {
        case .screenshotsAllowed, .screenshotsOff: try workOutScreenshots(thread)
        case .left where author == me:
            if let log = try store.log(op.conversation) { try end(log.group, at: log.epoch + 1) }
        default: break
        }
    }

    func tell(_ happening: YapMeshHappening, in thread: Data, with card: YapperCard?) throws {
        try change {
            if let card { try store.save(chat: thread, with: card) }
            try write(.event, into: thread, happening.body)
            try store.refresh(thread)
            guard !isLocked() else { throw YapMesh.Failure.locked }
        }
    }

    func allowScreenshots(_ isAllowed: Bool, in thread: Data, with card: YapperCard?) throws {
        if let manifest = try store.chat(thread)?.manifest, manifest.admin != me { throw YapMesh.Failure.notInGroup }
        guard try store.screenshots(thread).mine != isAllowed else { return }
        try tell(isAllowed ? .screenshotsAllowed : .screenshotsOff, in: thread, with: card)
    }

    /// Everybody in the chat is told, unless screenshots are allowed in it.
    func tellOfScreenshot(in thread: Data) throws {
        guard try store.chat(thread).map({ !$0.isOver }) == true, try !store.screenshots(thread).allowed else { return }
        try tell(.screenshotTaken, in: thread, with: nil)
    }
}
