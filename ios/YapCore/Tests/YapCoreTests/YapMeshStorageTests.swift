import CryptoKit
import SQLite3
import XCTest
@testable import YapCore
@testable import YapMesh

/// What is on the disk, and who could read it.
final class YapMeshStorageTests: XCTestCase {
    private let secret = "the owl flies at midnight"

    private func pair() throws -> (YapMeshBench.Device, YapMeshBench.Device) {
        let ada = try YapMeshBench.Person("Adalovelace"), ben = try YapMeshBench.Person("Benfranklin")
        let a = try YapMeshBench.Device(self, ada, [ben]), b = try YapMeshBench.Device(self, ben, [ada])
        try YapMeshBench.meet(a, b)
        try a.say(secret, to: ben)
        try b.say("\(secret) too", to: ada)
        try YapMeshBench.meet(a, b)
        try a.say("\(secret) again", to: ben)
        return (a, b)
    }

    private func files(_ folder: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            files[name] = try Data(contentsOf: folder.appendingPathComponent(name))
        }
        return files
    }

    private func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    func testOnlyThisUserCanOpenIt() throws {
        let (a, _) = try pair()
        XCTAssertEqual(try mode(a.folder), 0o700)
        let names = try FileManager.default.contentsOfDirectory(atPath: a.folder.path).sorted()
        XCTAssertEqual(names, ["mesh.db", "mesh.db-shm", "mesh.db-wal"])
        for name in names { XCTAssertEqual(try mode(a.folder.appendingPathComponent(name)), 0o600, name) }
        // A folder that somebody opened up is closed again.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: a.folder.path)
        try a.reopen()
        XCTAssertEqual(try mode(a.folder), 0o700)
    }

    func testItIsNotInABackup() throws {
        let (a, _) = try pair()
        XCTAssertEqual(try a.folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    /// A Mac's disk need not keep the class, so what is asked for is looked at in the source as well.
    func testItIsProtectedWhileTheIPhoneIsLocked() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapMesh")
        let folder = try String(contentsOf: sources.appendingPathComponent("YapMeshFolder.swift"), encoding: .utf8)
        XCTAssertTrue(folder.contains(".protectionKey: FileProtectionType.completeUnlessOpen"))
        XCTAssertTrue(folder.contains("protection: .unlessOpen"))
        let database = try String(contentsOf: sources.appendingPathComponent("YapMeshDatabase.swift"), encoding: .utf8)
        XCTAssertTrue(database.contains("SQLITE_OPEN_FILEPROTECTION_COMPLETEUNLESSOPEN"))
        XCTAssertTrue(database.contains("SQLITE_OPEN_NOFOLLOW"))
    }

    func testTheSettingsOfTheFile() throws {
        let (a, _) = try pair()
        let db = a.room.store.db
        XCTAssertEqual(try db.first("PRAGMA journal_mode") { $0.text(0) }, "wal")
        for (name, value) in [("secure_delete", 1), ("auto_vacuum", 2), ("foreign_keys", 1), ("synchronous", 1), ("temp_store", 2), ("user_version", 3)] {
            XCTAssertEqual(try db.int("PRAGMA \(name)"), Int64(value), name)
        }
    }

    func testNoWordNoNameAndNoKeyIsInTheClear() throws {
        let (a, _) = try pair()
        let key = try XCTUnwrap(a.secrets.secret(YapMeshStore.keyAccount))
        let sessions = try a.room.store.db.all("SELECT id FROM sessions") { $0.blob(0) }
        XCTAssertFalse(sessions.isEmpty)
        // The state of a session is a list of keys: none of its 32 byte pieces may turn up.
        var needles = [Data("owl flies".utf8), Data("Benfranklin".utf8), Data("Adalovelace".utf8), key]
        for id in sessions {
            let state = try XCTUnwrap(a.room.store.ratchet(id)).ratchet.data
            needles.append(state.subdata(in: 9..<41))
            needles.append(state.suffix(44).prefix(32).bytes)
        }
        for (name, data) in try files(a.folder) {
            for (index, needle) in needles.enumerated() { XCTAssertNil(data.range(of: needle), "\(name), needle \(index)") }
        }
        // Not that they are looked for in the wrong place: an id is in the clear, and found.
        let id = try XCTUnwrap(a.order(b(a)).first?.id)
        XCTAssertTrue(try files(a.folder).values.contains { $0.range(of: id) != nil })
        for column in ["signed_sealed FROM ops", "body_sealed FROM messages", "card_sealed FROM conversations", "state_sealed FROM sessions", "sealed FROM meta"] {
            for value in try a.room.store.db.all("SELECT \(column)", [], { $0.blob(0) }) {
                XCTAssertGreaterThanOrEqual(value.count, 28, column)
                XCTAssertNil(value.range(of: Data("owl".utf8)), column)
            }
        }
    }

    /// The only one there is a chat with.
    private func b(_ a: YapMeshBench.Device) -> YapMeshBench.Person { a.others[0] }

    /// What is deleted is gone from the file, from its log, and from the pages it leaves free.
    func testWhatIsDeletedIsGone() throws {
        let (a, _) = try pair()
        let db = a.room.store.db
        let sealed = try db.all("SELECT body_sealed FROM messages") { $0.blob(0) } + db.all("SELECT signed_sealed FROM ops") { $0.blob(0) }
        XCTAssertEqual(sealed.count, 6)
        a.room.store.checkpoint()
        XCTAssertTrue(try files(a.folder).values.contains { $0.range(of: sealed[0]) != nil })
        try db.transaction { for table in ["messages", "ops", "envelopes"] { try db.run("DELETE FROM \(table)") } }
        a.room.store.checkpoint()
        for (name, data) in try files(a.folder) { for piece in sealed { XCTAssertNil(data.range(of: piece), name) } }
    }

    func testASealedColumnCannotBePutElsewhere() throws {
        let (a, _) = try pair()
        let db = a.room.store.db, one = Data([1]), other = Data([2])
        guard case .blob(let sealed) = try db.seal(Data("x".utf8), "messages", one) else { return XCTFail("not sealed") }
        XCTAssertEqual(try db.open(sealed, "messages", one), Data("x".utf8))
        XCTAssertMeshFailure(.unreadable, try db.open(sealed, "messages", other))
        XCTAssertMeshFailure(.unreadable, try db.open(sealed, "ops", one))
    }

    // MARK: Opening it

    private func open(_ a: YapMeshBench.Device, _ secrets: YapperSecretStoring? = nil, owner: Data? = nil) throws -> YapMeshStore {
        try YapMeshStore(
            folder: YapMeshFolder(directory: a.folder), secrets: secrets ?? a.secrets, owner: owner ?? a.person.card.identityKey, now: a.clock.now)
    }

    func testWithoutItsKeyItIsLeftAsItIs() throws {
        let (a, _) = try pair()
        a.room.store.close()
        let before = try files(a.folder)["mesh.db"], empty = YapperMemorySecrets()
        XCTAssertMeshFailure(.unreadable, try open(a, empty))
        XCTAssertNil(try empty.secret(YapMeshStore.keyAccount), "and no new key is made for it")
        let wrong = YapperMemorySecrets()
        try wrong.save(Data(count: 32), YapMeshStore.keyAccount)
        XCTAssertMeshFailure(.unreadable, try open(a, wrong))
        XCTAssertMeshFailure(.notYours, try open(a, owner: YapMeshBench.Person("Cat").card.identityKey))
        // But for the first hundred bytes, where SQLite counts how often it was opened to be written.
        XCTAssertEqual(try files(a.folder)["mesh.db"]?.dropFirst(100), before?.dropFirst(100))
        try a.reopen()
        XCTAssertEqual(try a.messages(b(a)).count, 3)
    }

    func testAFileOfAnotherVersionIsNotOpened() throws {
        let (a, _) = try pair()
        try a.room.store.db.execute("PRAGMA user_version = 4")
        a.room.store.close()
        XCTAssertMeshFailure(.unsupportedVersion, try open(a))
    }

    func testALinkInItsPlaceIsNotFollowed() throws {
        let (a, _) = try pair(), elsewhere = YapMeshBench.folder(self)
        a.room.store.close()
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let target = elsewhere.appendingPathComponent("other.db")
        try Data().write(to: target)
        try YapMeshFolder(directory: a.folder).remove()
        try FileManager.default.createSymbolicLink(at: a.folder.appendingPathComponent("mesh.db"), withDestinationURL: target)
        XCTAssertThrowsError(try open(a))
        XCTAssertEqual(try Data(contentsOf: target), Data())
        let link = elsewhere.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try YapMeshFolder(directory: link).prepare())
    }

    /// A message and what its ratchets have become are kept together, or neither is.
    func testAFailureInTheMiddleLeavesNothingBehind() throws {
        let (a, other) = try pair()
        let before = try a.order(b(a))
        let states = try a.room.store.db.all("SELECT state_sealed FROM sessions ORDER BY id") { $0.blob(0) }
        try a.room.store.db.execute("CREATE TRIGGER broken BEFORE INSERT ON envelopes BEGIN SELECT RAISE(FAIL, 'full'); END")
        XCTAssertThrowsError(try a.say("lost?", to: other.person))
        XCTAssertEqual(try a.order(b(a)), before)
        XCTAssertEqual(try a.room.store.db.all("SELECT state_sealed FROM sessions ORDER BY id") { $0.blob(0) }, states)
        try a.room.store.db.execute("DROP TRIGGER broken")
        try a.reopen()
        try a.say("not lost", to: other.person)
        try YapMeshBench.meet(a, other)
        XCTAssertEqual(try other.texts(a.person).last, "not lost")
    }

    func testNoRoomToSaveMeansThatItIsNotAcknowledged() throws {
        let (a, other) = try pair()
        try other.room.store.db.execute("CREATE TRIGGER broken BEFORE INSERT ON ops BEGIN SELECT RAISE(FAIL, 'full'); END")
        XCTAssertThrowsError(try YapMeshBench.meet(a, other))
        try other.room.store.db.execute("DROP TRIGGER broken")
        XCTAssertFalse(try a.messages(other.person).last?.isDelivered ?? true)
        try YapMeshBench.meet(a, other)
        XCTAssertEqual(try other.texts(a.person).last, "\(secret) again")
        XCTAssertTrue(try a.messages(other.person).last?.isDelivered ?? false)
    }

    func testDeletingAllOfItTakesTheKeyToo() async throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let yap = try YapMeshBench.Yap(self, ada, [ben], YapMeshLoopbackTransport(room: .init()))
        yap.engine.unlock()
        try await yap.engine.send("x", to: ben.card)
        let old = try yap.secrets.secret(YapMeshStore.keyAccount)
        try yap.engine.erase()
        try await eventually("a new one") { try await yap.texts(ben) == [] }
        XCTAssertNotEqual(try yap.secrets.secret(YapMeshStore.keyAccount), old)
    }

    func testNothingThatHoldsAKeyOrAMessagePrintsIt() throws {
        let (a, _) = try pair()
        let message = try a.messages(b(a))[0]
        let conversation = try a.room.store.conversations(me: a.person.card.identityKey)[0]
        for value in [message, conversation, a.keys, YapMeshPeople(keys: a.keys, contacts: [], met: [])] as [Any] {
            let text = "\(value) \(String(reflecting: value)) \(Mirror(reflecting: value).children.count)"
            XCTAssertTrue(text.contains("redacted"), text)
            XCTAssertFalse(text.contains("owl") || text.contains("Benfranklin"), text)
        }
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapMesh")
        for name in try FileManager.default.contentsOfDirectory(atPath: sources.path) {
            let source = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            for call in ["print(", "NSLog(", "os_log(", "Logger(", "yapLog("] { XCTAssertFalse(source.contains(call), "\(name): \(call)") }
        }
    }

    /// Two keys of one chain, each in the row of the other.
    func testKeysThatAreKeptCannotChangePlaces() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben]), b = try YapMeshBench.Device(self, ben, [ada])
        try YapMeshBench.meet(a, b)
        for number in 0..<3 { try a.say("\(number)", to: ben) }
        let last = try XCTUnwrap(a.room.store.db.all("SELECT bytes FROM envelopes WHERE op IS NOT NULL ORDER BY rowid") { $0.blob(0) }.last)
        _ = try b.room.handle(.envelope(from: YapMeshFrame.nobody, last), b.room.begin(a.peer(), over: .lan))
        let db = b.room.store.db
        let rows = try db.all("SELECT session, ratchet, n, key_sealed FROM skipped_keys ORDER BY n") { ($0.blob(0), $0.blob(1), $0.int(2), $0.blob(3)) }
        XCTAssertEqual(rows.map(\.2), [0, 1])
        for row in rows { XCTAssertEqual(try b.room.store.skippedKey(row.0, row.1, UInt32(row.2))?.count, 32) }
        for (row, other) in [(rows[0], rows[1]), (rows[1], rows[0])] {
            try db.run("UPDATE skipped_keys SET key_sealed = ?1 WHERE n = ?2", [.blob(other.3), .int(row.2)])
        }
        for row in rows { XCTAssertMeshFailure(.unreadable, try b.room.store.skippedKey(row.0, row.1, UInt32(row.2))) }
    }
}
