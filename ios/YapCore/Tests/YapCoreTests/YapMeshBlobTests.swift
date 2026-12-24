import XCTest
@testable import YapCore
@testable import YapMesh

/// The files of attachments: piece by piece, from whoever has them, and never one that was changed.
final class YapMeshBlobTests: XCTestCase {
    private struct Three {
        let ada, ben: YapMeshBench.Person
        let phone, mac, theirs: YapMeshBench.Device
    }

    /// Ada with an iPhone and a Mac, and Ben with an iPhone.
    private func three() throws -> Three {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), clock = YapMeshBench.Clock()
        let three = Three(
            ada: ada, ben: ben, phone: try .init(self, ada, [ben], clock: clock), mac: try .init(self, ada, [ben], clock: clock, kind: .mac),
            theirs: try .init(self, ben, [ada], clock: clock))
        try YapMeshBench.meet(three.phone, three.mac)
        try YapMeshBench.meet(three.phone, three.theirs)
        try YapMeshBench.meet(three.mac, three.theirs)
        return three
    }

    private func file(_ count: Int, _ seed: UInt64 = 1) -> Data {
        var generator = SeededGenerator(seed: seed), data = Data(capacity: count + 8)
        while data.count < count { withUnsafeBytes(of: generator.next()) { data.append(contentsOf: $0) } }
        return data.prefix(count).bytes
    }

    private func isPiece(_ frame: YapMeshFrame) -> Bool {
        if case .blob(_, _, let data) = frame { return !data.isEmpty } else { return false }
    }

    func testEachPieceIsLookedAtAlone() throws {
        let plain = file(3 * YapMeshBlob.pieceBytes + 9), id = YapMesh.randomBytes(16), key = YapMesh.randomBytes(32)
        let sealed = try YapMeshBlob.seal(plain, id: id, key: key), owner = YapMesh.randomBytes(32)
        func attachment(_ id: Data, _ bytes: Int) -> YapMeshAttachment {
            YapMeshAttachment(
                id: id, kind: .photo, mime: "", bytes: bytes, digest: sealed.digest, key: key,
                attribution: .init(owner: owner, source: .camera, time: Date(), device: .iPhone))
        }
        let right = attachment(id, plain.count)
        XCTAssertEqual(sealed.pieces.map(\.count), [65_552, 65_552, 65_552, 25])
        // The last one first, and any without the others.
        XCTAssertEqual(try YapMeshBlob.open(sealed.pieces[3], 3, of: right), plain.suffix(9))
        XCTAssertEqual(try YapMeshBlob.open(sealed.pieces[1], 1, of: right), plain.subdata(in: 65_536..<131_072))
        var changed = sealed.pieces[1]
        changed[40_000] ^= 1
        for (piece, index, of) in [
            (changed, 1, right), (sealed.pieces[1], 2, right), (sealed.pieces[1].dropLast(), 1, right), (Data(), 1, right),
            (sealed.pieces[1], 1, attachment(YapMesh.randomBytes(16), plain.count)), (sealed.pieces[1], 9, right), (sealed.pieces[1], -1, right),
            // Cut short, and said to be all of it.
            (sealed.pieces[2], 2, attachment(id, 3 * YapMeshBlob.pieceBytes)),
        ] { XCTAssertMeshFailure(.notAuthentic, try YapMeshBlob.open(piece, index, of: of)) }
        XCTAssertEqual(YapMeshBlob.pieces(0), 0)
        XCTAssertEqual(YapMeshBlob.pieces(65_536), 1)
        XCTAssertEqual(YapMeshBlob.pieces(65_537), 2)
    }

    func testAPhotoArrivesWithItsWordsAndLiesOnTheDiskAsItTravelled() throws {
        let three = try three(), photo = Data("JPEG of a lighthouse".utf8) + file(700_000)
        let id = try three.phone.share(photo, to: three.ben, caption: "Look")
        let said = try YapMeshBench.meet(three.phone, three.theirs)
        XCTAssertEqual(said.filter(isPiece).count, 11)
        let message = try XCTUnwrap(three.theirs.messages(three.ada).last)
        XCTAssertEqual(message.media?.caption, "Look")
        XCTAssertEqual(message.media?.standing, .here)
        XCTAssertEqual(try three.theirs.file(id), photo)
        XCTAssertEqual(three.theirs.files, [id.hex])
        let url = three.theirs.folder.appendingPathComponent("Blobs/\(id.hex)")
        XCTAssertNil(try Data(contentsOf: url).range(of: Data("lighthouse".utf8)))
        XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: three.phone.folder.appendingPathComponent("Blobs/\(id.hex)")))
        func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        XCTAssertEqual(try mode(url), 0o600)
        XCTAssertEqual(try mode(url.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    /// The iPhone goes out of reach half way, and the Mac has it as well.
    func testATransferGoesOnFromAnotherDevice() throws {
        let three = try three(), photo = file(2_000_000)
        let id = try three.phone.share(photo, to: three.ben)
        try YapMeshBench.meet(three.phone, three.mac)
        XCTAssertEqual(try three.mac.file(id), photo, "one's own other device fetches it too")
        let first = try YapMeshBench.meet(three.phone, three.theirs, limit: 24).filter(isPiece).count
        XCTAssertGreaterThan(first, 5)
        XCTAssertMeshFailure(.notHere, try three.theirs.file(id))
        guard case .coming(let part)? = try three.theirs.messages(three.ada).last?.media?.standing else { return XCTFail("nothing of it is here") }
        XCTAssertGreaterThan(part, 0.1)
        // Yap is started again in between.
        try three.theirs.reopen()
        let rest = try YapMeshBench.meet(three.mac, three.theirs).filter(isPiece).count
        XCTAssertLessThanOrEqual(first + rest, YapMeshBlob.pieces(photo.count) + 1, "no piece is fetched twice, but for one that was on its way")
        XCTAssertEqual(try three.theirs.file(id), photo)
    }

    func testAPieceThatWasChangedIsRefusedAndHadFromSomebodyElse() throws {
        let three = try three(), photo = file(300_000)
        let id = try three.phone.share(photo, to: three.ben)
        try YapMeshBench.meet(three.phone, three.mac)
        let url = three.phone.folder.appendingPathComponent("Blobs/\(id.hex)")
        var bytes = try Data(contentsOf: url)
        bytes[70_000] ^= 1
        try bytes.write(to: url)
        try YapMeshBench.meet(three.phone, three.theirs)
        XCTAssertMeshFailure(.notHere, try three.theirs.file(id))
        XCTAssertEqual(try three.theirs.count("SELECT have FROM attachments"), 1, "what was right is kept")
        try YapMeshBench.meet(three.mac, three.theirs)
        XCTAssertEqual(try three.theirs.file(id), photo)
    }

    /// Whoever has the message has its key, and could seal another picture with it.
    func testAPictureThatTheSenderDidNotSignIsRefused() throws {
        let three = try three(), photo = file(100_000, 1), other = file(100_000, 2)
        let id = try three.phone.share(photo, to: three.ben)
        let attachment = try XCTUnwrap(three.phone.messages(three.ben).last?.media?.attachment)
        for (index, piece) in try YapMeshBlob.seal(other, id: attachment.id, key: attachment.key).pieces.enumerated() {
            try three.phone.room.store.blobs.write(piece, index, id, isLast: true)
        }
        try YapMeshBench.meet(three.phone, three.theirs)
        XCTAssertMeshFailure(.notHere, try three.theirs.file(id))
        XCTAssertEqual(three.theirs.files, [])
    }

    /// He asks the Mac before the Mac has it, and is told when it does.
    func testWhoAskedInVainIsTold() throws {
        let three = try three(), photo = file(90_000)
        let id = try three.phone.share(photo, to: three.ben)
        try YapMeshBench.meet(three.phone, three.mac, limit: 6, loses: { if case .blobWant = $0 { return true } else { return false } })
        let toMac = try three.theirs.room.begin(three.mac.peer(), over: .lan), toBen = try three.mac.room.begin(three.theirs.peer(), over: .lan)
        // Ben has the message by another way, and asks the Mac.
        try YapMeshBench.meet(three.phone, three.theirs, loses: { if case .blobWant = $0 { return true } else { return false } })
        let asks = try three.theirs.room.askForFiles(toMac)
        XCTAssertEqual(asks, [.blobWant(id, from: 0)])
        XCTAssertEqual(try three.mac.room.handle(asks[0], toBen).frames, [.blob(id, 0, Data())])
        XCTAssertEqual(try three.theirs.room.handle(.blob(id, 0, Data()), toMac).frames, [], "it is not asked for again at once")
        try YapMeshBench.meet(three.phone, three.mac)
        XCTAssertEqual(try three.mac.file(id), photo)
        let news = try three.mac.room.askForFiles(toBen)
        XCTAssertEqual(news, [.blobHave([id])])
        XCTAssertEqual(try three.theirs.room.handle(news[0], toMac).frames, [.blobWant(id, from: 0)])
    }

    func testWhatIsLargeWaitsToBeAskedFor() throws {
        let three = try three(), large = file(YapMeshAttachment.autoBytes + 1)
        let id = try three.phone.share(large, to: three.ben)
        XCTAssertTrue(try YapMeshBench.meet(three.phone, three.theirs).filter(isPiece).isEmpty)
        XCTAssertEqual(try three.theirs.messages(three.ada).last?.media?.standing, .asks)
        try YapMeshBench.meet(three.phone, three.mac)
        XCTAssertEqual(try three.mac.file(id), large, "one's own Mac takes it to pass it on")
        try three.theirs.room.want(id)
        XCTAssertEqual(try three.theirs.messages(three.ada).last?.media?.standing, .waiting)
        try YapMeshBench.meet(three.phone, three.theirs)
        XCTAssertEqual(try three.theirs.file(id), large)
        let voice = try three.phone.share(large, to: three.ben, kind: .voice)
        try YapMeshBench.meet(three.phone, three.theirs)
        XCTAssertEqual(try three.theirs.file(voice), large, "a voice note does not wait")
    }

    func testNothingLargeGoesOverBluetooth() throws {
        let three = try three()
        try three.phone.share(file(1_000), to: three.ben)
        let said = try YapMeshBench.meet(three.phone, three.theirs, kind: .bluetooth)
        XCTAssertFalse(said.contains { if case .blobWant = $0 { return true } else { return isPiece($0) } })
        XCTAssertEqual(try three.theirs.messages(three.ada).last?.media?.standing, .waiting)
    }

    func testTheOneNotOpenedForLongestGoesFirstAndNeverOnesOwn() throws {
        let three = try three()
        three.theirs.room.limits.cache = 250_000
        three.phone.room.limits.cache = 0
        var ids: [Data] = []
        for number in 0..<2 {
            ids.append(try three.phone.share(file(100_000, UInt64(number)), to: three.ben))
            three.phone.clock.advance(60)
            try YapMeshBench.meet(three.phone, three.theirs)
        }
        // The older one is looked at again, so the other one is the one to go.
        three.phone.clock.advance(60)
        _ = try three.theirs.file(ids[0])
        ids.append(try three.phone.share(file(100_000, 3), to: three.ben))
        let mine = try three.theirs.share(file(300_000, 4), to: three.ada)
        try YapMeshBench.meet(three.phone, three.theirs)
        XCTAssertEqual(Set(three.theirs.files), Set([ids[0], ids[2], mine].map(\.hex)))
        XCTAssertEqual(try three.theirs.messages(three.ada).map { $0.media?.standing }, [.here, .asks, .here, .here])
        XCTAssertEqual(three.phone.files.count, 4)
        // It is still shared, so it can be had again.
        try YapMeshBench.meet(three.phone, three.theirs)
        XCTAssertMeshFailure(.notHere, try three.theirs.file(ids[1]))
        three.theirs.room.limits.cache = 1_000_000
        try three.theirs.room.want(ids[1])
        try YapMeshBench.meet(three.phone, three.theirs)
        XCTAssertEqual(try three.theirs.file(ids[1]), file(100_000, 1))
    }

    func testAFileNobodyKnowsOfIsSweptAway() throws {
        let three = try three(), id = try three.phone.share(file(10), to: three.ben)
        let stray = three.phone.folder.appendingPathComponent("Blobs/\(YapMesh.randomBytes(16).hex)")
        try Data([1]).write(to: stray)
        try three.phone.reopen()
        XCTAssertEqual(three.phone.files, [id.hex])
        // And one that is gone behind Yap's back is fetched again.
        try YapMeshBench.meet(three.phone, three.theirs)
        try FileManager.default.removeItem(at: three.theirs.folder.appendingPathComponent("Blobs/\(id.hex)"))
        XCTAssertMeshFailure(.notHere, try three.theirs.file(id))
        try YapMeshBench.meet(three.phone, three.theirs)
        XCTAssertEqual(try three.theirs.file(id), file(10))
    }

    func testSomebodyElseGetsNoneOfIt() throws {
        let three = try three(), cat = try YapMeshBench.Person("Cat"), id = try three.phone.share(file(500), to: three.ben)
        three.phone.room.setContacts([three.ben.card, cat.card], met: [])
        let hers = try YapMeshBench.Device(self, cat, [three.ada], clock: three.phone.clock)
        let link = try three.phone.room.begin(hers.peer(), over: .lan)
        XCTAssertEqual(try three.phone.room.handle(.blobWant(id, from: 0), link).frames, [.blob(id, 0, Data())])
        XCTAssertEqual(try three.phone.room.handle(.blobWant(id, from: .max), link).frames.count, 1)
    }

    func testAWaveformIsThirtyBytes() throws {
        XCTAssertEqual(YapMeshWaveform.make([]).count, 48)
        XCTAssertEqual(YapMeshWaveform.make([0.5]).count, 48)
        let samples = (0..<48_000).map { Float(sin(Double($0) * 0.05)) * Float($0) / 48_000 }, bars = YapMeshWaveform.make(samples)
        XCTAssertEqual(bars.max(), YapMeshWaveform.steps)
        XCTAssertLessThan(bars[2], bars[40])
        XCTAssertEqual(YapMeshWaveform.pack(bars).count, 30)
        XCTAssertEqual(try YapMeshWaveform.unpack(YapMeshWaveform.pack(bars)), bars)
        XCTAssertThrowsError(try YapMeshWaveform.unpack(Data(count: 29)))
        XCTAssertLessThan(YapMeshWaveform.make(Array(repeating: 0.0001, count: 900)).max()!, 4, "next to silence stays low")
    }

    func testAnAttachmentThatIsNoneIsRefused() throws {
        for _ in 0..<2_000 { _ = try? YapMeshAttachment(data: Data([1]) + YapMesh.randomBytes(Int.random(in: 1...400))) }
        for _ in 0..<500 { _ = try? YapMeshMediaBody(body: YapMesh.randomBytes(Int.random(in: 1...400))) }
        let long = YapMeshAttachment.Transcript(lines: (0..<50).map { .init(voice: $0, text: String(repeating: "é", count: 3_000)) })
        let read = try YapMeshAttachment.Transcript(data: long.data)
        XCTAssertLessThanOrEqual(read.text.utf8.count, 24_050)
        XCTAssertEqual(read.lines.first?.voice, 0)
    }

    /// Cut short or changed on the disk. What is left of it does not stay there.
    func testADamagedFileIsRemovedAndFetchedWhole() throws {
        let three = try three(), plain = file(2 * YapMeshBlob.pieceBytes + 50), id = try three.phone.share(plain, to: three.ben)
        for isCut in [true, false] {
            try YapMeshBench.meet(three.phone, three.theirs)
            XCTAssertEqual(try three.theirs.file(id), plain)
            let path = three.theirs.folder.appendingPathComponent("Blobs/\(id.hex)"), handle = try FileHandle(forUpdating: path)
            if isCut { try handle.truncate(atOffset: UInt64(YapMeshBlob.sealedBytes + 10)) } else {
                try handle.seek(toOffset: UInt64(YapMeshBlob.sealedBytes + 10))
                try handle.write(contentsOf: Data(repeating: 0xA5, count: 32))
            }
            try handle.close()
            XCTAssertMeshFailure(.notHere, try three.theirs.file(id))
            XCTAssertEqual(three.theirs.files, [], "cut: \(isCut)")
        }
        try YapMeshBench.meet(three.phone, three.theirs)
        XCTAssertEqual(try three.theirs.file(id), plain)
    }
}
