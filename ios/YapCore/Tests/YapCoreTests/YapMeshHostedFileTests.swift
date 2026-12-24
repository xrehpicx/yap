import CryptoKit
import XCTest
@testable import YapCore
@testable import YapMesh

/// Files of any size: where their sender keeps them, in pieces, from where they stopped, and never whole in memory.
final class YapMeshHostedFileTests: XCTestCase {
    private let piece = YapMeshBlob.maxPiece

    private struct Trio {
        let ada, ben, cat: YapMeshBench.Person
        let a, b, c: YapMeshBench.Device
        let group: Data
    }

    /// Ada, Ben and Cat in one group, all of whom know each other.
    private func trio() throws -> Trio {
        let clock = YapMeshBench.Clock(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), cat = try YapMeshBench.Person("Cat")
        let a = try YapMeshBench.Device(self, ada, [ben, cat], clock: clock), b = try YapMeshBench.Device(self, ben, [ada, cat], clock: clock)
        let c = try YapMeshBench.Device(self, cat, [ada, ben], clock: clock)
        let group = try a.room.makeGroup("Trip", with: [ben, cat].map(\.card.identityKey))
        try YapMeshBench.meet(a, b)
        try YapMeshBench.meet(a, c)
        for device in [b, c] { try device.room.joinGroup(group) }
        return Trio(ada: ada, ben: ben, cat: cat, a: a, b: b, c: c, group: group)
    }

    private func bytes(_ count: Int, _ seed: UInt64 = 1) -> Data {
        var generator = SeededGenerator(seed: seed), data = Data(capacity: count + 8)
        while data.count < count { withUnsafeBytes(of: generator.next()) { data.append(contentsOf: $0) } }
        return data.prefix(count).bytes
    }

    /// As the engine does it: sealed piece by piece first.
    @discardableResult
    private func host(_ file: Data, _ device: YapMeshBench.Device, to: Data, kind: YapMeshAttachment.Kind = .file, head: Int = 0) throws -> Data {
        let id = YapMesh.randomBytes(16), key = YapMesh.randomBytes(32)
        var attachment = YapMeshAttachment(
            id: id, kind: kind, mime: "application/pdf", bytes: file.count, digest: Data(), key: key,
            attribution: .init(owner: device.person.card.identityKey, source: .library, time: device.clock.now, device: .iPhone))
        (attachment.name, attachment.headBytes, attachment.maySave) = ("Plan.pdf", head, true)
        var hash = SHA256()
        for index in 0..<attachment.pieces {
            let sealed = try YapMeshBlob.seal(
                file.subdata(in: index * piece..<min((index + 1) * piece, file.count)), index, of: attachment.pieces, id: id, key: key)
            hash.update(data: sealed.suffix(16))
            try device.room.store.blobs.write(sealed, index, id, pieceBytes: piece, isLast: index == attachment.pieces - 1)
        }
        attachment.digest = Data(hash.finalize())
        return try device.room.send(hosted: attachment, caption: "", to: to, replyTo: nil)
    }

    private func media(_ device: YapMeshBench.Device, _ chat: Data, _ id: Data) throws -> YapMeshMedia? {
        try device.room.store.messages(chat, me: device.person.card.identityKey, limit: 1_000).first { $0.id == id }?.media
    }

    private func isPiece(_ frame: YapMeshFrame) -> Bool { if case .blob(_, _, let data) = frame { return !data.isEmpty } else { return false } }

    // MARK: Whose it is

    /// Ben has it, and Cat meets Ben. She has the message, and not one byte of the file.
    func testNobodyHandsOnWhatSomebodyElseSent() throws {
        let all = try trio(), file = bytes(2 * piece + 77), id = try host(file, all.a, to: all.group), photo = try all.a.share(bytes(9_000), to: all.ben)
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(try media(all.b, all.group, id)?.standing, .here)
        XCTAssertEqual(try all.b.file(id), file)
        XCTAssertEqual(try all.b.file(photo).count, 9_000)
        let said = try YapMeshBench.meet(all.b, all.c)
        XCTAssertFalse(said.contains(where: isPiece))
        XCTAssertFalse(said.contains { if case .pieceWant = $0 { return true } else { return false } }, "she does not even ask")
        XCTAssertEqual(try media(all.c, all.group, id)?.standing, .waiting)
        // Asked all the same, he gives nothing.
        let link = try all.b.room.begin(all.c.peer(), over: .lan)
        XCTAssertEqual(try all.b.room.handle(.pieceWant(id, [0]), link).frames, [.blob(id, 0, Data())])
        try YapMeshBench.meet(all.a, all.c)
        XCTAssertEqual(try all.c.file(id), file)
        let words = YapMeshWords.progress(
            .init(attachment: try XCTUnwrap(media(all.c, all.group, id)).attachment, caption: "", standing: .asks, transcript: nil, isPlayed: true),
            name: "Ada", isNear: false)
        XCTAssertEqual(words, "Available when Ada is nearby")
    }

    func testAMemberWhoCameLaterGetsNoFileFromBefore() throws {
        let all = try trio(), dan = try YapMeshBench.Person("Dan"), id = try host(bytes(500), all.a, to: all.group)
        all.a.room.setContacts([all.ben, all.cat, dan].map(\.card), met: Set([all.ben, all.cat, dan].map(\.card.identityKey)))
        let d = try YapMeshBench.Device(self, dan, [all.ada], clock: all.a.clock)
        try all.a.room.changeGroup(all.group, adding: [dan.card.identityKey])
        try YapMeshBench.meet(all.a, d)
        let link = try all.a.room.begin(d.peer(), over: .lan)
        XCTAssertEqual(try all.a.room.handle(.pieceWant(id, [0]), link).frames, [.blob(id, 0, Data())])
    }

    // MARK: From where it stopped

    func testItGoesOnWhereItStoppedAndNoPieceTwice() throws {
        let all = try trio(), file = bytes(11 * piece + 5), id = try host(file, all.a, to: all.group)
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(try media(all.b, all.group, id)?.standing, .asks, "a large one waits to be asked for")
        try all.b.room.want(id)
        var fetched = 0
        for limit in [14, 17, 22, 30, Int.max] {
            fetched += try YapMeshBench.meet(all.a, all.b, limit: limit).filter(isPiece).count
            try all.b.reopen()
        }
        XCTAssertEqual(try media(all.b, all.group, id)?.standing, .here)
        XCTAssertEqual(try all.b.file(id), file)
        XCTAssertEqual(fetched, 12, "twelve pieces, and none of them twice")
    }

    /// Any that is missing is fetched, wherever it is.
    func testAHoleIsFilledAndNothingElseIsFetched() throws {
        let all = try trio(), file = bytes(5 * piece), id = try host(file, all.a, to: all.group)
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(try all.b.file(id), file)
        let path = all.b.folder.appendingPathComponent("Blobs/\(id.hex)"), handle = try FileHandle(forUpdating: path)
        try handle.seek(toOffset: UInt64(2 * (piece + 16) + 40))
        try handle.write(contentsOf: Data(repeating: 0xA5, count: 32))
        try handle.close()
        XCTAssertMeshFailure(.notHere, try all.b.file(id))
        guard case .coming(let part)? = try media(all.b, all.group, id)?.standing else { return XCTFail("the rest of it is good") }
        XCTAssertEqual(part, 0.8, accuracy: 0.001)
        let said = try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(said.compactMap { frame -> [UInt32]? in if case .pieceWant(_, let pieces) = frame { return pieces } else { return nil } }, [[2]])
        XCTAssertEqual(try all.b.file(id), file)
    }

    func testPauseStopsItAndResumeGoesOn() throws {
        let all = try trio(), file = bytes(9 * piece), id = try host(file, all.a, to: all.group)
        try YapMeshBench.meet(all.a, all.b)
        try all.b.room.want(id)
        try YapMeshBench.meet(all.a, all.b, limit: 14)
        try all.b.room.pause(id)
        guard case .paused(let part)? = try media(all.b, all.group, id)?.standing else { return XCTFail("not paused") }
        XCTAssertGreaterThan(part, 0)
        XCTAssertLessThan(part, 1)
        XCTAssertFalse(try YapMeshBench.meet(all.a, all.b).contains(where: isPiece))
        try all.b.room.want(id)
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(try all.b.file(id), file)
        // Let go of to make room, the message stays and it can be had again.
        try all.b.room.letGo(id)
        XCTAssertEqual(all.b.files, [])
        XCTAssertEqual(try media(all.b, all.group, id)?.standing, .asks)
        try all.a.room.letGo(id)
        XCTAssertEqual(all.a.files.count, 1, "never one's own")
    }

    func testWithoutRoomNothingIsBegun() throws {
        let all = try trio(), id = try host(bytes(3 * piece), all.a, to: all.group)
        all.b.room.freeSpace = { 500_000_000 + Int64(2 * YapMeshBlob.maxPiece) }
        XCTAssertFalse(try YapMeshBench.meet(all.a, all.b).contains(where: isPiece))
        XCTAssertEqual(try media(all.b, all.group, id)?.standing, .noRoom(Int64(3 * piece)))
        XCTAssertEqual(all.b.files, [])
        XCTAssertMeshFailure(.noRoom, try all.b.room.want(id))
        all.b.room.freeSpace = { .max }
        try all.b.room.want(id)
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(try media(all.b, all.group, id)?.standing, .here)
        XCTAssertGreaterThan(try XCTUnwrap(all.a.room.store.blobs.freeSpace()), 0)
    }

    func testAPieceThatWasChangedIsNotKept() throws {
        let all = try trio(), id = try host(bytes(2 * piece), all.a, to: all.group), path = all.a.folder.appendingPathComponent("Blobs/\(id.hex)")
        let handle = try FileHandle(forUpdating: path)
        try handle.seek(toOffset: UInt64(piece + 16 + 9))
        try handle.write(contentsOf: Data(repeating: 7, count: 9))
        try handle.close()
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertMeshFailure(.notHere, try all.b.file(id))
        XCTAssertEqual(try all.b.count("SELECT have FROM attachments"), 1)
    }

    /// The words of a meeting are there before its sound is asked for.
    func testTheBeginningComesByItself() throws {
        let all = try trio(), file = bytes(8 * piece), id = try host(file, all.a, to: all.group, kind: .meeting, head: piece + 10)
        let said = try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(said.filter(isPiece).count, 2)
        XCTAssertEqual(try all.b.room.head(of: id), file.prefix(piece + 10))
        XCTAssertMeshFailure(.notHere, try all.b.file(id))
        try all.b.room.want(id)
        XCTAssertEqual(try YapMeshBench.meet(all.a, all.b).filter(isPiece).count, 6)
        XCTAssertEqual(try all.b.file(id), file)
    }

    func testPiecesByTheirBits() {
        var pieces = YapMeshPieces(count: 20)
        XCTAssertEqual(pieces.missing(3, below: 20), [0, 1, 2])
        for index in 0..<17 where index != 11 { pieces[index] = true }
        XCTAssertEqual(pieces.missing(9, below: 20), [11, 17, 18, 19])
        XCTAssertEqual(pieces.missing(9, below: 18), [11, 17])
        XCTAssertEqual(YapMeshPieces(count: 20, bits: pieces.bits), pieces)
        XCTAssertEqual(YapMeshPieces.all(20).missing(1, below: 20), [])
        XCTAssertEqual(YapMeshPieces(count: 20, bits: Data([1])), YapMeshPieces(count: 20), "bits of something else say nothing")
    }

    /// Five gigabytes are said in eight bytes, and a small one as ever.
    func testAnAttachmentOfAnySizeIsRead() throws {
        var one = YapMeshAttachment(
            kind: .video, mime: "video/mp4", bytes: 5_000_000_000, digest: Data(count: 32), key: Data(count: 32),
            attribution: .init(owner: Data(count: 32), source: .camera, time: YapMeshBench.start, device: .iPhone))
        (one.name, one.headBytes, one.maySave) = ("Lake.mp4", 12, true)
        XCTAssertEqual(one.data.first, 2)
        XCTAssertEqual(try YapMeshAttachment(data: one.data), one)
        XCTAssertEqual(one.pieces, 4_769)
        var small = one
        small.kind = .photo
        small.bytes = 100
        (small.name, small.headBytes) = ("", 0)
        XCTAssertEqual(small.data.first, 1)
        XCTAssertEqual(try YapMeshAttachment(data: small.data).maySave, true)
        // A small one that says it is of the other kind is not two ways to write one thing.
        var data = one.data
        data[17] = YapMeshAttachment.Kind.photo.rawValue
        data.replaceSubrange(18..<26, with: [0, 0, 0, 0, 0, 0, 0, 9])
        XCTAssertThrowsError(try YapMeshAttachment(data: data))
    }

    func testAFileIsCalledByItsNameAndNothingMore() {
        XCTAssertEqual(YapMeshWords.fileName("../../etc/passwd"), "passwd")
        XCTAssertEqual(YapMeshWords.fileName("C:\\Temp\\Plan.pdf"), "Plan.pdf")
        XCTAssertEqual(YapMeshWords.fileName(".hidden"), "hidden")
        XCTAssertEqual(YapMeshWords.fileName("in\u{202E}fdp.exe"), "infdp.exe", "nothing turns the end of it round")
        XCTAssertEqual(YapMeshWords.fileName(String(repeating: "a", count: 400) + ".pdf"), String(repeating: "a", count: 60) + ".pdf")
        XCTAssertEqual(YapMeshWords.fileName(".."), "")
    }

    // MARK: Whole engines

    private func pair() throws -> (YapMeshBench.Yap, YapMeshBench.Yap) {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Yap(self, ada, [ben], YapMeshLoopbackTransport(room: room))
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room))
        a.engine.unlock()
        b.engine.unlock()
        return (a, b)
    }

    private func write(_ count: Int) throws -> URL {
        let folder = YapMeshBench.folder(self)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("film.mov")
        try bytes(count).write(to: url)
        return url
    }

    private static func footprint() -> Int64 {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }

    /// 200 MB from one engine to another, and out into a file again, without 200 MB of memory.
    func testALargeFileGoesThroughWithLittleMemory() async throws {
        let (a, b) = try pair(), url = try write(8), size = (ProcessInfo.processInfo.environment["YAP_MESH_MB"].flatMap { Int($0) } ?? 200) * 1_024 * 1_024 + 3
        // Zeros take no room of their own in the file, and are as long as anything else.
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
        var outgoing = YapMeshOutgoing(kind: .video, file: Data(), mime: "video/quicktime", source: .camera, time: Date())
        (outgoing.url, outgoing.name, outgoing.maySave) = (url, "film.mov", true)
        final class Most: @unchecked Sendable {
            let lock = NSLock()
            var value: Int64 = 0
            func see(_ now: Int64) { lock.withLock { value = max(value, now) } }
        }
        let most = Most(), before = Self.footprint()
        let watch = Task.detached { while !Task.isCancelled { most.see(Self.footprint()); try? await Task.sleep(nanoseconds: 5_000_000) } }
        let id = try await a.engine.send(outgoing, to: .person(b.person.card))
        let sealed = most.lock.withLock { most.value } - before
        try await eventually("the message") { try await b.messages(a.person).count == 1 }
        try await b.engine.fetch(id)
        try await eventually("all of it", within: 120) { try await b.messages(a.person).last?.media?.standing == .here }
        let moved = most.lock.withLock { most.value } - before
        let out = url.deletingLastPathComponent().appendingPathComponent("out.mov")
        try await b.engine.open(id, into: out)
        watch.cancel()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int, size)
        XCTAssertLessThan(most.value - before, 90 * 1_024 * 1_024, "\(sealed) to seal, \(moved) on its way")
        do {
            _ = try await b.engine.file(of: id)
            XCTFail("one so large is never read into memory")
        } catch { XCTAssertEqual(error as? YapMesh.Failure, .tooLarge) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the original is left where it is")
    }

    func testTheLockStopsAFileOnItsWayOutAndLeavesNothing() async throws {
        let (a, b) = try pair(), url = try write(6 * piece), saved = a.isSavedLocked
        var outgoing = YapMeshOutgoing(kind: .file, file: Data(), mime: "", source: .library, time: Date())
        outgoing.url = url
        do {
            _ = try await a.engine.send(outgoing, to: .person(b.person.card)) { if $0 > 0.4 { saved.isOn = true } }
            XCTFail("sent under the lock")
        } catch { XCTAssertEqual(error as? YapMesh.Failure, .locked) }
        a.engine.lock()
        saved.isOn = false
        a.engine.unlock()
        let sent = try await a.messages(b.person)
        XCTAssertEqual(sent, [])
        let left = try FileManager.default.contentsOfDirectory(atPath: a.folder.appendingPathComponent("Blobs").path)
        XCTAssertEqual(left, [], "swept away once it is opened again")
        // On its way out of the chat, for somebody to look at.
        let id = try await a.engine.send(outgoing, to: .person(b.person.card)), out = url.deletingLastPathComponent().appendingPathComponent("out")
        saved.isOn = true
        do {
            try await a.engine.open(id, into: out)
            XCTFail("opened under the lock")
        } catch { XCTAssertEqual(error as? YapMesh.Failure, .locked) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
    }

    /// A group over real engines, with somebody in it who is no contact.
    func testAGroupOverWholeEngines() async throws {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), cat = try YapMeshBench.Person("Cat")
        let a = try YapMeshBench.Yap(self, ada, [ben, cat], YapMeshLoopbackTransport(room: room))
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room))
        let c = try YapMeshBench.Yap(self, cat, [ada], YapMeshLoopbackTransport(room: room))
        for yap in [a, b, c] { yap.engine.unlock() }
        let group = try await a.engine.makeGroup("Trip", with: [ben.card, cat.card])
        func texts(_ yap: YapMeshBench.Yap) async throws -> [String] {
            try await yap.engine.messages(in: .group(group), limit: 100).compactMap { if case .text(let text) = $0.body { return text } else { return nil } }
        }
        for yap in [b, c] {
            try await eventually("in it") { try await yap.engine.conversations().contains { $0.id == group } }
            try await yap.engine.joinGroup(group)
        }
        // Ada is gone, and the two find each other.
        a.engine.lock()
        try await eventually("Ben and Cat", within: 40) { b.status.linked.contains(cat.card.yapperID) }
        try await b.engine.send("without Ada", to: .group(group))
        try await eventually("with Cat") { try await texts(c) == ["without Ada"] }
        b.engine.lock()
        a.engine.unlock()
        try await eventually("from Cat, who did not write it", within: 40) { try await texts(a) == ["without Ada"] }
        let alone = try? await c.engine.send("psst", to: ben.card)
        XCTAssertNil(alone)
    }

    /// To a contact and to a group: two messages, and one file on the disk.
    func testTheSameFileToSeveralIsSealedOnce() async throws {
        let (a, b) = try pair(), url = try write(3 * piece + 5), group = try await a.engine.makeGroup("Two", with: [b.person.card])
        var outgoing = YapMeshOutgoing(kind: .video, file: Data(), mime: "video/mp4", source: .camera, time: Date())
        outgoing.url = url
        let to: [YapMeshAddress] = [.person(b.person.card), .group(group)]
        let sent = try await a.engine.send(outgoing, toEach: to)
        XCTAssertEqual(Set(sent.keys), Set(to.map(\.key)))
        let folder = a.folder.appendingPathComponent("Blobs"), names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(Set(names), Set(sent.values.map(\.hex)))
        for name in names {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)[.posixPermissions] as? Int, 0o600)
        }
        for id in sent.values {
            let out = url.deletingLastPathComponent().appendingPathComponent(id.hex)
            try await a.engine.open(id, into: out)
            XCTAssertEqual(try Data(contentsOf: out), try Data(contentsOf: url))
        }
        // One taken back leaves the other.
        try await a.engine.delete(XCTUnwrap(sent[to[0].key]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [try XCTUnwrap(sent[to[1].key]).hex])
        // Somebody who is no contact any more: the others get theirs.
        let stranger = try YapMeshBench.Person("Eve")
        let some = try await a.engine.send(outgoing, toEach: [.person(stranger.card), .person(b.person.card)])
        XCTAssertEqual(Array(some.keys), [b.person.card.yapperID])
    }

    // MARK: A meeting

    func testAMeetingArrivesWithItsNotesWordsAndSound() async throws {
        let (a, b) = try pair(), sound = try write(2 * piece + 9), start = Date(timeIntervalSince1970: 1_790_000_000)
        let meeting = YapMeshMeeting(
            title: "Trip planning", startedAt: start, duration: 1_800, notes: "Take the lake road.",
            lines: [
                .init(speaker: "You", text: "Shall we take the lake road?", time: start + 4, isMe: true),
                .init(speaker: "Arjun", text: "Only if we stop.", time: start + 9, isMe: false)
            ], stretches: [.init(start: start, offset: 0, duration: 1_800)]).named("Ada")
        let folder = sound.deletingLastPathComponent(), outgoing = try meeting.outgoing(audio: sound, in: folder)
        let id = try await a.engine.send(outgoing, to: .person(b.person.card))
        try FileManager.default.removeItem(at: XCTUnwrap(outgoing.url))
        try await eventually("its words") { (try? await b.engine.head(of: id)) != nil }
        let read = try YapMeshMeeting(head: await b.engine.head(of: id))
        XCTAssertEqual(read.lines.map(\.speaker), ["Ada", "Arjun"], "nobody else is You")
        XCTAssertEqual(read.notes, "Take the lake road.")
        XCTAssertEqual(read.audioBytes, 2 * piece + 9)
        XCTAssertEqual(read.startedAt, start)
        try await b.engine.fetch(id)
        try await eventually("all of it") { try await b.messages(a.person).last?.media?.standing == .here }
        let whole = folder.appendingPathComponent("whole"), heard = folder.appendingPathComponent("heard.m4a")
        try await b.engine.open(id, into: whole)
        try YapMeshMeeting.audio(from: whole, to: heard)
        XCTAssertEqual(try Data(contentsOf: heard), try Data(contentsOf: sound))
        // Without its sound it is small, and says nothing of where the sound was.
        let words = try meeting.outgoing(audio: nil, in: folder)
        let alone = try YapMeshMeeting(head: Data(contentsOf: XCTUnwrap(words.url)))
        XCTAssertFalse(alone.hasAudio)
        XCTAssertEqual(alone.stretches, [])
        for _ in 0..<300 { XCTAssertThrowsError(try YapMeshMeeting(head: Data("YAPM".utf8) + [1] + YapMesh.randomBytes(Int.random(in: 0...90)))) }
    }

    // MARK: From before

    /// Chats of version 2 are there after the update, in their order, and go on.
    func testChatsFromBeforeThereWereGroupsAreKept() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben]), b = try YapMeshBench.Device(self, ben, [ada])
        try YapMeshBench.meet(a, b)
        try a.say("one", to: ben)
        let photo = try a.share(bytes(3_000), to: ben)
        try YapMeshBench.meet(a, b)
        // As version 2 had it.
        try b.room.store.db.execute(
            """
            DROP TABLE logs; DROP TABLE sender_keys; DROP INDEX messages_log;
            ALTER TABLE ops DROP COLUMN thread; ALTER TABLE messages DROP COLUMN log;
            ALTER TABLE conversations DROP COLUMN grp; ALTER TABLE conversations DROP COLUMN shots; ALTER TABLE conversations DROP COLUMN over;
            ALTER TABLE attachments DROP COLUMN large; ALTER TABLE attachments DROP COLUMN head; ALTER TABLE attachments DROP COLUMN bits;
            PRAGMA user_version = 2;
            """)
        try b.reopen()
        XCTAssertEqual(try b.count("PRAGMA user_version"), 3)
        XCTAssertEqual(try b.texts(ada), ["one", "?"])
        XCTAssertEqual(try b.file(photo), bytes(3_000))
        try b.say("two", to: ada)
        try b.room.react(photo, "👍")
        try YapMeshBench.meet(a, b)
        XCTAssertEqual(try a.texts(ben), ["one", "?", "two"])
        XCTAssertEqual(try a.messages(ben)[1].reactions.count, 1)
    }
}
