import Foundation
#if canImport(YapCore)
import YapCore
#endif

// What ops do to messages. Every device works it out from the ops it has, so it comes out the same whatever
// way and in whatever order they came:
//
//   edit, transcript    the last one of the author, by its place in the chat
//   reaction            the last one of each person
//   delete, revoke      win over everything, whenever they come. The words are wiped, the place stays
//   read, clear         two put together are the larger number of each device
//   private             the last one, by its place in the log that only one's own devices share
//
// Nothing of a message is left once it was deleted, taken back or expired: not in the store, not in its log,
// not in what still waits to be sent, and no file.
extension YapMeshMailroom {
    private enum Reached: Int64 {
        case read = 1
        case cleared = 2
    }

    // MARK: - What an op says

    /// Which message it is about.
    func target(_ op: YapMeshOp) -> Data? {
        guard [.edit, .transcript, .delete, .revoke, .reaction].contains(op.kind), !op.isStripped else { return nil }
        return op.body.prefix(YapMeshOp.idBytes).bytes
    }

    /// Throws when the body is not what the kind of op says. One without a body says nothing.
    func checkBody(_ op: YapMeshOp, by author: Data) throws {
        guard !op.isStripped else { return }
        switch op.kind {
        case .text: _ = try YapMeshText(body: op.body)
        case .media:
            // Nobody sends something as if it were somebody else's. One of a later Yap is shown as such.
            let media: YapMeshMediaBody
            do { media = try YapMeshMediaBody(body: op.body) } catch YapMesh.Failure.unsupportedVersion { return }
            guard media.attachment.attribution.owner == author else { throw YapMesh.Failure.notAuthentic }
        case .edit, .transcript, .delete, .revoke, .reaction: _ = try YapMeshAbout(body: op.body, op.kind)
        case .read: _ = try YapMeshReach(data: op.body)
        case .privateState: _ = try YapMeshPrivate(body: op.body)
        case .event: guard !op.body.isEmpty, op.body.count <= 64 else { throw YapMesh.Failure.malformed }
        case .manifest: guard try YapMeshManifest(data: op.body).admin == author else { throw YapMesh.Failure.notAuthentic }
        default: break
        }
    }

    // MARK: - A message

    /// Puts what a message says into its row, unless there is a reason not to.
    func show(_ op: YapMeshOp, by author: Data, isStruck: Bool = false) throws {
        let id = op.id, thread = try store.thread(of: op.conversation)
        var body = YapMeshDatabase.Value.null, reply = YapMeshDatabase.Value.null
        if !op.isStripped {
            if op.kind == .text {
                body = try db.seal(op.body, "messages", id)
                reply = try YapMeshText(body: op.body).replyTo.map { .blob($0) } ?? .null
            } else if op.kind == .event || op.kind == .manifest {
                body = try db.seal(op.body, "messages", id)
            } else if op.kind == .media, let media = try? YapMeshMediaBody(body: op.body) {
                body = try db.seal(op.body, "messages", id)
                reply = media.replyTo.map { .blob($0) } ?? .null
                let attachment = media.attachment
                // A file of one's own goes to all of one's devices, which pass it on. A very large one once it is asked for there.
                try db.run(
                    """
                    INSERT OR IGNORE INTO attachments (message, conversation, mine, kind, bytes, pieces, wanted, expires, opened, large, head)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?11, ?7, ?8, ?9, ?10)
                    """,
                    [.blob(id), .blob(thread), .int(author == me ? 1 : 0), .int(Int64(attachment.kind.rawValue)),
                     .int(Int64(attachment.bytes)), .int(Int64(attachment.pieces)), attachment.expires.map { .date($0) } ?? .null, .date(now()),
                     .int(attachment.isLarge ? 1 : 0), .int(Int64(attachment.headPieces)),
                     .int(author == me && attachment.bytes <= YapMeshAttachment.maxBytes ? 1 : 0)])
            }
        }
        let isRead = try author == me || reaches(.read, op.conversation, me).streams[op.stream] ?? 0 >= op.number
        let removed = op.isStripped ? op.content == .expired ? YapMeshRemoval.expired : .missing : nil
        // A line about the chat is not something to be read, but for the ones somebody has to know of.
        let isNew = try !isRead && !isStruck && removed == nil && (![.event, .manifest].contains(op.kind) || isTold(op))
        try db.run(
            "UPDATE messages SET body_sealed = ?2, reply_to = ?3, unread = ?4, removed = ?5 WHERE id = ?1",
            [.blob(id), body, reply, .int(isNew ? 1 : 0), .int(Int64(removed?.rawValue ?? 0))])
        if try store.value(thread, .hide, id) != nil
            || reaches(.cleared, op.conversation, me).streams[op.stream] ?? 0 >= op.number {
            try wipe(id, .hidden)
        } else if isNew {
            arrivals.append(id)
        }
        if op.kind == .event, !isStruck { try happen(op, by: author) }
        try catchUp(op, by: author)
        try expire(id)
    }

    private func isTold(_ op: YapMeshOp) throws -> Bool {
        guard op.kind == .event else { return try store.logs(of: store.thread(of: op.conversation)).count <= 1 }
        return YapMeshHappening(body: op.body) == .screenshotTaken
    }

    /// What was said about a message before the message itself was here.
    private func catchUp(_ op: YapMeshOp, by author: Data) throws {
        guard try db.int("SELECT EXISTS (SELECT 1 FROM ops WHERE target = ?1)", [.blob(op.id)]) == 1 else { return }
        for kind in try db.all(
            """
            SELECT DISTINCT kind FROM ops WHERE target = ?1 AND kind IN (?2, ?3) AND thread = ?4 AND struck = 0 AND stripped = 0
                AND author_device IN (SELECT device FROM devices WHERE identity = ?5)
            """,
            [.blob(op.id), .int(Int64(YapMeshOpKind.delete.rawValue)), .int(Int64(YapMeshOpKind.revoke.rawValue)), .blob(store.thread(of: op.conversation)),
             .blob(author)], { YapMeshOpKind(rawValue: UInt8(clamping: $0.int(0))) }) where kind == .delete || op.kind == .media {
            arrivals.removeAll { $0 == op.id }
            try wipe(op.id, kind == .delete ? .deleted : .takenBack)
        }
        try workOut(op.id)
    }

    private struct Shown {
        let conversation, author: Data
        let kind: YapMeshOpKind
        let removed: YapMeshRemoval?
        let isMine, isWaiting: Bool
    }

    private func shown(_ id: Data) throws -> Shown? {
        try db.first("SELECT conversation, author, kind, removed, mine, state FROM messages WHERE id = ?1", [.blob(id)]) { row in
            Shown(
                conversation: row.blob(0), author: row.blob(1), kind: YapMeshOpKind(rawValue: UInt8(clamping: row.int(2))),
                removed: YapMeshRemoval(rawValue: Int(row.int(3))), isMine: row.int(4) == 1, isWaiting: row.int(5) == 0)
        }
    }

    // MARK: - What the quiet ones do

    func takeEffect(_ op: YapMeshOp, by author: Data, time: UInt64) throws {
        guard !op.isStripped else { return }
        let thread = try store.thread(of: op.conversation)
        switch op.kind {
        case .delete, .revoke:
            let target = try YapMeshAbout(body: op.body, op.kind).target
            guard let message = try shown(target), message.conversation == thread, message.author == author,
                  op.kind == .delete || message.kind == .media else { return }
            try wipe(target, op.kind == .delete ? .deleted : .takenBack)
        case .edit, .transcript, .reaction:
            let target = try YapMeshAbout(body: op.body, op.kind).target
            guard let message = try shown(target), message.conversation == thread else { return }
            // Late: the message is gone, and what was said of it goes as well.
            if let removed = message.removed, removed != .missing { return try strip(op.id, removed == .hidden ? .withheld : .gone) }
            try workOut(target)
        case .read:
            try take(YapMeshReach(data: op.body), .read, op.conversation, author)
            for (stream, number) in try YapMeshReach(data: op.body).streams {
                let base = UInt64(stream.epoch) << 32
                let which = "conversation = ?1 AND author_device = ?2 AND seq > ?3 AND seq <= ?4"
                let values: [YapMeshDatabase.Value] = [.blob(op.conversation), .blob(stream.device), .number(base), .number(base + UInt64(number))]
                if author == me {
                    try db.run("UPDATE messages SET unread = 0 WHERE unread = 1 AND \(which)", values)
                } else {
                    try db.run(
                        "UPDATE messages SET state = 3, state_at = ?5 WHERE mine = 1 AND state <> 3 AND \(which)",
                        values + [.number(op.hlc >> 16)])
                }
            }
        case .privateState: try takePrivate(YapMeshPrivate(body: op.body), op.id, time: time)
        default: break
        }
    }

    /// The last op of a kind that is about a message, of one person or of whoever wrote the message.
    private func last(_ kind: YapMeshOpKind, about target: Data, by identity: Data) throws -> (about: YapMeshAbout, time: UInt64)? {
        try db.first(
            """
            SELECT id, t FROM ops WHERE target = ?1 AND kind = ?2 AND struck = 0 AND stripped = 0
                AND thread = (SELECT conversation FROM messages WHERE id = ?1)
                AND author_device IN (SELECT device FROM devices WHERE identity = ?3)
            ORDER BY t DESC, depth DESC, author_device DESC, seq DESC, id DESC LIMIT 1
            """, [.blob(target), .int(Int64(kind.rawValue)), .blob(identity)]) { ($0.blob(0), $0.number(1)) }.flatMap { id, time in
                try store.op(id).map { (try YapMeshAbout(body: $0.op.body, kind), time) }
            }
    }

    /// Its words, its transcript and its reactions, from all the ops about it.
    func workOut(_ target: Data) throws {
        guard let message = try shown(target), message.removed == nil else { return }
        if message.kind == .text, let (op, _) = try store.op(target), !op.isStripped {
            let first = try YapMeshText(body: op.body), edit = try last(.edit, about: target, by: message.author)
            try db.run(
                "UPDATE messages SET body_sealed = ?2, edited_t = ?3 WHERE id = ?1",
                [.blob(target), db.seal(YapMeshText(edit?.about.text ?? first.text, replyTo: first.replyTo).body, "messages", target),
                 edit.map { .number($0.time) } ?? .null])
        }
        if message.kind == .media, let transcript = try last(.transcript, about: target, by: message.author) {
            try db.run(
                "UPDATE attachments SET transcript_sealed = ?2, transcript_t = ?3 WHERE message = ?1",
                [.blob(target), db.seal(transcript.about.rest, "attachments", target), .number(transcript.time)])
        }
        try db.run("DELETE FROM reactions WHERE message = ?1", [.blob(target)])
        for identity in Set(try db.all(
            "SELECT DISTINCT identity FROM ops JOIN devices ON device = author_device WHERE target = ?1 AND kind = ?2",
            [.blob(target), .int(Int64(YapMeshOpKind.reaction.rawValue))], { $0.blob(0) })) {
            guard let reaction = try last(.reaction, about: target, by: identity), !reaction.about.rest.isEmpty else { continue }
            try db.run(
                "INSERT INTO reactions VALUES (?1, ?2, ?3, ?4)",
                [.blob(target), .blob(identity), db.seal(reaction.about.rest, "reactions", target + identity), .number(reaction.time)])
        }
    }

    // MARK: - Taking it out

    /// Takes the words, the picture, the transcript, the reactions and the file out of a message.
    func wipe(_ id: Data, _ reason: YapMeshRemoval) throws {
        guard let message = try shown(id) else { return }
        if [.event, .manifest].contains(message.kind) {
            // What the chat goes by is not forgotten when its line is deleted.
            try db.run("UPDATE messages SET hidden = 1, unread = 0 WHERE id = ?1", [.blob(id)])
            return try store.refresh(message.conversation)
        }
        if message.removed.map({ $0.weight < reason.weight }) ?? true {
            try db.run("UPDATE messages SET removed = ?2 WHERE id = ?1", [.blob(id), .int(Int64(reason.rawValue))])
        }
        if reason == .hidden { try db.run("UPDATE messages SET hidden = 1 WHERE id = ?1", [.blob(id)]) }
        try db.run(
            """
            UPDATE messages SET body_sealed = NULL, reply_to = NULL, edited_t = NULL, unread = 0,
                was = COALESCE((SELECT kind FROM attachments WHERE message = ?1), was) WHERE id = ?1
            """, [.blob(id)])
        try db.run("DELETE FROM reactions WHERE message = ?1", [.blob(id)])
        try db.run("DELETE FROM attachments WHERE message = ?1", [.blob(id)])
        doomed.insert(id)
        hasWiped = true
        // One's own that nobody has yet is still for them, though not for oneself any more. See `tidy`.
        if reason != .hidden || !message.isMine || !message.isWaiting {
            for op in try db.all("SELECT id FROM ops WHERE (id = ?1 OR target = ?1) AND kind NOT IN (5, 6) AND stripped <> 1", [.blob(id)], { $0.blob(0) }) {
                try strip(op, reason == .expired ? .expired : reason == .hidden ? .withheld : .gone)
            }
        }
        try store.refresh(message.conversation)
    }

    /// The op stays where it is, and what it said is gone, also from what still waits to be sent. Not when it
    /// only goes for oneself: what is sealed for others cannot be read here, and is theirs.
    private func strip(_ id: Data, _ content: YapMeshOp.Content) throws {
        guard let (op, _) = try store.op(id), !op.isStripped || op.content == .withheld && content != .withheld else { return }
        try db.run(
            "UPDATE ops SET signed_sealed = ?2, stripped = ?3 WHERE id = ?1",
            [.blob(id), db.seal(op.stripped(content).data, "ops", id), .int(Self.stripped(content))])
        hasWiped = true
        guard content != .withheld else { return }
        let waiting = try db.all(
            "SELECT DISTINCT for_device FROM envelopes WHERE op = ?1 AND origin = 1 AND bytes IS NOT NULL", [.blob(id)]) { $0.blob(0) }
        try db.run("UPDATE envelopes SET bytes = NULL WHERE op = ?1 AND origin = 1", [.blob(id)])
        for device in waiting { if let device = try store.device(device) { try reseal(id, to: device) } }
    }

    /// What was deleted for oneself before anybody had it, and has arrived since.
    func stripWhatHasArrived() throws {
        for id in try db.all(
            """
            SELECT ops.id FROM ops JOIN messages ON messages.id = ops.id OR messages.id = ops.target
            WHERE messages.removed = \(YapMeshRemoval.hidden.rawValue) AND messages.state <> 0 AND ops.stripped = 0 AND ops.kind NOT IN (5, 6)
            """, [], { $0.blob(0) }) { try strip(id, .withheld) }
    }

    /// Takes out what is over by now, and says when the next one is.
    @discardableResult
    func expire() throws -> Date? {
        let due = try db.all(
            "SELECT message FROM attachments WHERE expires IS NOT NULL AND expires <= ?1", [.date(now())]) { $0.blob(0) }
        if !due.isEmpty { try change { for id in due { try wipe(id, .expired) } } }
        return try db.first("SELECT MIN(expires) FROM attachments WHERE expires IS NOT NULL", []) { $0.isNull(0) ? nil : YapMesh.date($0.number(0)) } ?? nil
    }

    var isAnythingOver: Bool {
        get throws {
            try db.int(
                "SELECT EXISTS (SELECT 1 FROM attachments WHERE expires IS NOT NULL AND expires <= ?1)", [.date(now())]) == 1
        }
    }

    private func expire(_ id: Data) throws {
        guard try db.int(
            "SELECT COUNT(*) FROM attachments WHERE message = ?1 AND expires IS NOT NULL AND expires <= ?2", [.blob(id), .date(now())]) > 0
        else { return }
        arrivals.removeAll { $0 == id }
        try wipe(id, .expired)
    }

    // MARK: - Getting it back

    /// Ops of which only the place came: whoever passed them on had deleted the message for themselves.
    func missing(_ exchange: YapMeshExchange) throws -> [Data] {
        var ids: [Data] = []
        for chat in try shared(with: exchange) where ids.count < YapMeshFrame.maxIDs {
            ids += try db.all(
                """
                SELECT id FROM ops WHERE conversation = ?1 AND stripped = 2 AND NOT EXISTS (
                    SELECT 1 FROM messages WHERE id IN (ops.id, ops.target) AND removed NOT IN (0, \(YapMeshRemoval.missing.rawValue)))
                ORDER BY t DESC LIMIT ?2
                """, [.blob(chat), .int(Int64(YapMeshFrame.maxIDs - ids.count))]) { $0.blob(0) }
        }
        return ids
    }

    /// The other side asks for what ops said. Sealed once more, or that it is gone for everybody.
    func giveBack(_ ids: [Data], _ exchange: YapMeshExchange) throws -> Bool {
        guard let device = try reachable(exchange.identity).first(where: { $0.id == exchange.device }) else { return false }
        let chats = Set(try shared(with: exchange))
        var hasChanged = false
        for id in ids.prefix(limits.page) {
            guard let (op, _) = try store.op(id), op.content != .withheld, chats.contains(op.conversation) else { continue }
            try db.run("UPDATE envelopes SET bytes = NULL WHERE op = ?1 AND for_device = ?2 AND origin = 1", [.blob(id), .blob(device.id)])
            try reseal(id, to: device)
            hasChanged = true
        }
        return hasChanged
    }

    /// An op that is here already comes once more. If only its place is known, and nobody has deleted what it
    /// is about, it is taken in after all.
    func restore(_ op: YapMeshOp, _ certificate: YapperDeviceCert) throws -> Bool {
        guard op.content != .withheld, let known = try store.op(op.id), known.op.content == .withheld,
              let device = try store.device(op.author) else { return false }
        guard op.isSigned(by: known.certificate) else { throw YapMesh.Failure.notAuthentic }
        let about = op.kind.isQuiet ? target(op) : op.id
        try checkBody(op, by: device.identity)
        if let removed = try about.flatMap({ try shown($0) })?.removed, removed != .missing {
            // The message is gone. What it was about is enough to know, so that it is not asked for once more.
            try db.run("UPDATE ops SET target = ?2 WHERE id = ?1 AND id <> ?2", [.blob(op.id), .blob(about ?? op.id)])
            return false
        }
        try db.run(
            "UPDATE ops SET signed_sealed = ?2, stripped = ?3, target = ?4 WHERE id = ?1",
            [.blob(op.id), db.seal(op.data, "ops", op.id), .int(Self.stripped(op.content)), target(op).map { .blob($0) } ?? .null])
        if op.kind.isQuiet {
            guard let time = try store.standing(op.id)?.time else { return false }
            try takeEffect(op, by: device.identity, time: time)
        } else {
            try show(op, by: device.identity)
            forgetOld(op)
        }
        return true
    }

    // MARK: - How far

    private func reaches(_ kind: Reached, _ conversation: Data, _ identity: Data) throws -> YapMeshReach {
        YapMeshReach(Dictionary(try db.all(
            "SELECT device, epoch, number FROM reaches WHERE kind = ?1 AND conversation = ?2 AND identity = ?3",
            [.int(kind.rawValue), .blob(conversation), .blob(identity)]) { row in
                (YapMeshKnown.Stream(device: row.blob(0), epoch: UInt32(clamping: row.int(1))), UInt32(clamping: row.int(2)))
            }) { max($0, $1) })
    }

    private func take(_ reach: YapMeshReach, _ kind: Reached, _ conversation: Data, _ identity: Data) throws {
        for (stream, number) in reach.streams {
            try db.run(
                """
                INSERT INTO reaches VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                ON CONFLICT(kind, conversation, identity, device, epoch) DO UPDATE SET number = MAX(number, ?6)
                """,
                [.int(kind.rawValue), .blob(conversation), .blob(identity), .blob(stream.device), .int(Int64(stream.epoch)), .int(Int64(number))])
        }
    }

    // MARK: - Only for oneself

    private func takePrivate(_ state: YapMeshPrivate, _ op: Data, time: UInt64) throws {
        guard let key = state.key else { return }
        switch key {
        case .clear:
            let reach = try YapMeshReach(data: state.value), log = state.item == YapMeshPrivate.nothing ? state.chat : state.item
            try take(reach, .cleared, log, me)
            for (stream, number) in reach.streams {
                let base = UInt64(stream.epoch) << 32
                for id in try db.all(
                    "SELECT id FROM messages WHERE log = ?1 AND author_device = ?2 AND seq > ?3 AND seq <= ?4 AND hidden = 0",
                    [.blob(log), .blob(stream.device), .number(base), .number(base + UInt64(number))], { $0.blob(0) }) { try wipe(id, .hidden) }
            }
        case .read:
            let reach = try YapMeshReach(data: state.value)
            try take(reach, .read, state.item, me)
            for (stream, number) in reach.streams {
                let base = UInt64(stream.epoch) << 32
                try db.run(
                    "UPDATE messages SET unread = 0 WHERE unread = 1 AND log = ?1 AND author_device = ?2 AND seq > ?3 AND seq <= ?4",
                    [.blob(state.item), .blob(stream.device), .number(base), .number(base + UInt64(number))])
            }
            try store.refresh(state.chat)
        case .join:
            if let known = try store.value(state.chat, key), (time, op.hex) <= (known.time, known.op.hex) { return }
            try store.save(state.value, state.chat, key, time: time, op: op)
            try findCompanions()
        case .hide:
            try store.save(Data([1]), state.chat, key, state.item, time: time, op: op)
            if try shown(state.item)?.conversation == state.chat { try wipe(state.item, .hidden) }
        case .pin, .mute, .draft:
            if let known = try store.value(state.chat, key) {
                let isNewer = (time, op.hex) > (known.time, known.op.hex)
                // A draft of before is of no use to anybody, and holds words.
                if key == .draft { try strip(isNewer ? known.op : op, .gone) }
                guard isNewer else { return }
            }
            try store.save(state.value, state.chat, key, time: time, op: op)
        }
    }

    // MARK: - Doing it

    func chat(_ conversation: Data) throws -> YapMeshStore.Chat {
        guard let chat = try store.chat(conversation) else { throw YapMesh.Failure.gone }
        return chat
    }

    /// Something about a message that is there.
    private func tell(_ kind: YapMeshOpKind, about id: Data, _ rest: Data = Data(), onlyMine: Bool) throws {
        try change {
            guard let message = try shown(id), message.removed == nil, !onlyMine || message.isMine else { throw YapMesh.Failure.gone }
            try write(kind, into: message.conversation, YapMeshAbout(id, rest).body)
            try store.refresh(message.conversation)
            guard !isLocked() else { throw YapMesh.Failure.locked }
        }
    }

    func edit(_ id: Data, _ text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw YapMesh.Failure.empty }
        try check(text)
        guard try shown(id)?.kind == .text else { throw YapMesh.Failure.gone }
        try tell(.edit, about: id, Data(text.utf8), onlyMine: true)
    }

    /// For everybody.
    func delete(_ id: Data) throws { try tell(try shown(id)?.kind == .media ? .revoke : .delete, about: id, onlyMine: true) }

    func react(_ id: Data, _ emoji: String?) throws {
        let rest = Data((emoji ?? "").utf8)
        _ = try YapMeshAbout(body: id + rest, .reaction)
        try tell(.reaction, about: id, rest, onlyMine: false)
    }

    /// Of something this person sent.
    func add(_ transcript: YapMeshAttachment.Transcript, to id: Data) throws {
        guard try shown(id)?.kind == .media else { throw YapMesh.Failure.gone }
        try tell(.transcript, about: id, transcript.data, onlyMine: true)
    }

    /// Made here, of something that somebody else sent. Nobody is told.
    func keep(_ transcript: YapMeshAttachment.Transcript, of id: Data) throws {
        try change {
            guard try shown(id)?.removed == nil else { throw YapMesh.Failure.gone }
            try db.run(
                "UPDATE attachments SET transcript_sealed = ?2 WHERE message = ?1 AND transcript_t = 0",
                [.blob(id), db.seal(transcript.data, "attachments", id)])
            guard !isLocked() else { throw YapMesh.Failure.locked }
        }
    }

    /// All there is now. Whoever wrote it is told, once for all that is new.
    func markRead(_ conversation: Data) throws {
        guard try db.int("SELECT EXISTS (SELECT 1 FROM messages WHERE conversation = ?1 AND unread = 1 AND hidden = 0)", [.blob(conversation)]) == 1
        else { return }
        if try chat(conversation).manifest != nil { return try markGroupRead(conversation) }
        try change {
            let chat = try chat(conversation)
            let theirs = Set(try store.devices(of: chat.peer).map(\.id))
            let reach = YapMeshReach(try store.known(conversation).streams.filter { theirs.contains($0.key.device) })
            try write(.read, in: conversation, reach.data, with: chat.card)
            try store.refresh(conversation)
            guard !isLocked() else { throw YapMesh.Failure.locked }
        }
    }

    // MARK: Told to one's own devices

    func tellMyself(_ state: YapMeshPrivate) throws {
        try change {
            try write(.privateState, in: privateLog, state.body, with: nil)
            try store.refresh(state.chat)
            guard !isLocked() else { throw YapMesh.Failure.locked }
        }
    }

    func setPinned(_ conversation: Data, _ isPinned: Bool) throws {
        let pinned = try store.privates([.pin]).filter { $0.value.first == 1 && $0.chat != conversation }.count
        guard !isPinned || pinned < limits.pinned else { throw YapMesh.Failure.tooManyPinned }
        try tellMyself(YapMeshPrivate(conversation, .pin, Data([isPinned ? 1 : 0])))
    }

    func setMuted(_ conversation: Data, _ isMuted: Bool) throws {
        try tellMyself(YapMeshPrivate(conversation, .mute, Data([isMuted ? 1 : 0])))
    }

    func hide(_ id: Data) throws {
        guard let message = try shown(id) else { throw YapMesh.Failure.gone }
        try tellMyself(YapMeshPrivate(message.conversation, .hide, item: id, Data([1])))
    }

    /// Everything that is in it now, for oneself. It comes back with the next message.
    func clear(_ conversation: Data) throws {
        if try store.chat(conversation)?.manifest != nil {
            for log in try store.logs(of: conversation) {
                try tellMyself(YapMeshPrivate(conversation, .clear, item: log.id, YapMeshReach(store.known(log.id).streams).data))
            }
        } else { try tellMyself(YapMeshPrivate(conversation, .clear, YapMeshReach(store.known(conversation).streams).data)) }
        if try store.value(conversation, .draft)?.value.isEmpty == false {
            try keepDraft("", in: conversation)
            try tellDraft(conversation)
        }
    }

    func draft(_ conversation: Data) throws -> String { String(decoding: try store.value(conversation, .draft)?.value ?? Data(), as: UTF8.self) }

    /// As it is typed. Only here, until `tellDraft`.
    func keepDraft(_ text: String, in conversation: Data) throws {
        try change {
            let known = try store.value(conversation, .draft)
            try store.save(Data(text.prefix(YapMeshText.limit).utf8), conversation, .draft, time: known?.time ?? 0, op: known?.op ?? YapMeshPrivate.nothing)
            hasWiped = true
            guard !isLocked() else { throw YapMesh.Failure.locked }
        }
    }

    /// The person has gone somewhere else: their other devices get the draft, if it is another one.
    func tellDraft(_ conversation: Data) throws {
        guard let draft = try store.value(conversation, .draft) else { return }
        let told = try store.op(draft.op).map { $0.op.isStripped ? Data() : try YapMeshPrivate(body: $0.op.body).value } ?? Data()
        guard told != draft.value, draft.value.count <= YapMeshOp.maxBody - 64 else { return }
        try tellMyself(YapMeshPrivate(conversation, .draft, draft.value))
    }
}
