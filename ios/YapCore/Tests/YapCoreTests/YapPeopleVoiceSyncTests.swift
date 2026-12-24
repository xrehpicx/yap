import XCTest
@testable import YapCore

/// People & Voices in step with the user's own Mac: who comes over, who is deleted there, and what
/// Remember Voices and Privacy Lock leave of it.
@MainActor
final class YapPeopleVoiceSyncTests: XCTestCase {
    /// A Mac as `PhoneSyncVoiceprintLedger` has it: the same merge, and its user's own voice is only
    /// ever changed on the Mac.
    private final class FakeMac: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _records: [YapVoiceprintSyncRecord] = []
        private var _requests: [[YapVoiceprintSyncRecord]] = []
        /// One from before `isSelfProfile`.
        var isOld = false
        var status = 200
        /// Runs once the Mac has the request, before its answer is back.
        var onRequest: @Sendable () -> Void = {}

        var records: [YapVoiceprintSyncRecord] {
            get { lock.withLock { _records } }
            set { lock.withLock { _records = newValue } }
        }
        var requests: [[YapVoiceprintSyncRecord]] { lock.withLock { _requests } }
        var tombstones: [YapVoiceprintSyncRecord] { requests.flatMap { $0 }.filter(\.isDeleted) }
        var people: [YapVoiceprintSyncRecord] { records.filter { !$0.isDeleted } }

        private struct Request: Decodable {
            var records: [YapVoiceprintSyncRecord]
            var selfProfiles: Bool?
        }

        private struct Answer: Encodable {
            var records: [YapVoiceprintSyncRecord]
            var rejected = 0
            var serverTime = 1.0
            var selfProfiles: Bool?
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            XCTAssertEqual(request.path, "/v1/sync/voiceprints")
            guard status == 200 else { return YapHTTPResponse(status: status, body: Data(#"{"error":"Not found"}"#.utf8)) }
            let asked = try JSONDecoder().decode(Request.self, from: request.body)
            var sent = asked.records
            if isOld { for index in sent.indices { sent[index].isSelfProfile = nil } }
            let own = Set(records.filter { $0.isSelfProfile == true }.map(\.id))
            let body = lock.withLock { () -> Data? in
                _requests.append(asked.records)
                _records = YapVoiceprintMerge.merge(_records, sent.filter { !own.contains($0.id) })
                var said = _records
                if isOld { for index in said.indices { said[index].isSelfProfile = nil } }
                return try? JSONEncoder().encode(Answer(records: said, selfProfiles: isOld ? nil : asked.selfProfiles))
            }
            onRequest()
            return YapHTTPResponse(status: 200, body: try XCTUnwrap(body))
        }
    }

    private final class Lock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private var folder: URL!
    private var store: YapSharedStore!
    private var defaults: UserDefaults!
    private var suite = ""
    private var library: YapPeopleLibrary!
    private var journal: YapSyncJournal!
    private var lock = Lock()
    private var fake = FakeMac()
    private let mac = YapPairedMac(macName: "Raj’s Mac", token: "secret", lastHost: "10.0.0.2")
    private let now = Date(timeIntervalSince1970: 1_798_000_000)
    private let rajID = "6E0F5B0C-0000-4000-8000-000000000001", mayaID = "6E0F5B0C-0000-4000-8000-000000000002"

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-voice-sync-\(UUID().uuidString)", isDirectory: true)
        suite = "yap.voice-sync.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        store = YapSharedStore(
            customContainerURL: folder.appendingPathComponent("shared", isDirectory: true), customDefaults: defaults, enableDarwinNotifications: false
        )
        lock = Lock()
        fake = FakeMac()
        open()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    /// As when Yap is launched: everything comes from the files.
    private func open() {
        let lock = lock
        let voices = YapVoiceprintStore(directory: folder.appendingPathComponent("voices"))
        library = YapPeopleLibrary(
            store: store, voiceprints: voices, memory: YapPeopleStore(directory: folder.appendingPathComponent("people")), isLocked: { lock.isOn }
        )
        journal = YapSyncJournal(
            directory: folder.appendingPathComponent("sync"), store: store, voiceprints: voices, isLocked: { lock.isOn }
        )
    }

    private func axis(_ i: Int, leaning j: Int = 0, by amount: Float = 0) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[j] = amount
        vector[i] = 1
        return YapVoiceprintSyncRecord.unit(vector)!
    }

    private func record(
        _ id: String, _ name: String, _ voice: [Float], samples: Int = 4, version: Int = 1, after: Double = 0, isSelf: Bool? = nil
    ) -> YapVoiceprintSyncRecord {
        YapVoiceprintSyncRecord(
            id: id, displayName: name, embedding: voice, sampleCount: samples, updatedAt: now.timeIntervalSince1970 - 9_000 + after,
            syncVersion: version, isSelfProfile: isSelf)
    }

    private var raj: YapVoiceprintSyncRecord { record(rajID, "Raj Sharma", axis(1), isSelf: true) }
    private var maya: YapVoiceprintSyncRecord { record(mayaID, "Maya", axis(2)) }

    @discardableResult
    private func sync(isCurrent: @MainActor () -> Bool = { true }) async throws -> YapPeopleVoiceSync.Outcome {
        let lock = lock
        return try await YapPeopleVoiceSync.run(
            with: mac, over: YapMacParityClient(transport: fake, versions: YapMacVersionCheck(gate: .lenient)) { lock.isOn },
            library: library, journal: journal, now: now, isCurrent: isCurrent
        )
    }

    private var contents: YapPeopleContents { library.contents(now: now) }
    private var voicesFile: URL { folder.appendingPathComponent("voices/\(YapVoiceprintStore.fileName)") }

    private func failure(_ work: () async throws -> Void) async -> YapMacParityExtraFailure? {
        do {
            try await work()
            return nil
        } catch {
            return error as? YapMacParityExtraFailure
        }
    }

    // MARK: The first sync

    func testVoicesOnTheMacAppearOnAFreshIPhone() async throws {
        fake.records = [raj, maya]
        let outcome = try await sync()
        XCTAssertTrue(outcome.optedIn)
        XCTAssertEqual(outcome.added, 2)
        XCTAssertTrue(contents.remembersVoices)
        XCTAssertEqual(contents.you?.name, "You")
        XCTAssertNotEqual(contents.you?.strength, YapVoiceStrength.none)
        XCTAssertEqual(contents.people.map(\.name), ["Maya"], "and nobody called Raj Sharma")
        // Both are known in the next meeting, also after Yap was closed.
        open()
        XCTAssertEqual(library.recognize(axis(1)), "You")
        XCTAssertEqual(library.recognize(axis(2)), "Maya")
        XCTAssertEqual(try journal.receipts(now: now).first?.count(.person), 2)
        // Nothing of it goes back.
        XCTAssertEqual(fake.requests, [[]])
        let before = try Data(contentsOf: voicesFile)
        let again = try await sync()
        XCTAssertFalse(again.changedPeople)
        XCTAssertEqual(fake.requests, [[], []])
        XCTAssertEqual(try Data(contentsOf: voicesFile), before)
        XCTAssertEqual(try journal.receipts(now: now).count, 1)
    }

    func testAMacWithNobodyDoesNotTurnRememberVoicesOn() async throws {
        for records in [[], [record(mayaID, "Speaker 2", axis(2))], [maya.deleted(at: now.timeIntervalSince1970)]] {
            fake.records = records
            let outcome = try await sync()
            XCTAssertEqual(outcome, .init())
            XCTAssertFalse(contents.remembersVoices)
            XCTAssertFalse(FileManager.default.fileExists(atPath: voicesFile.path))
        }
        // Nothing was said against it, so voices that are there later still come.
        fake.records = [maya]
        let outcome = try await sync()
        XCTAssertTrue(outcome.optedIn)
    }

    // MARK: Turned off, and on again

    func testTurnedOffNothingIsAskedSentOrDeleted() async throws {
        fake.records = [raj, maya]
        try await sync()
        let asked = fake.requests.count
        try library.setRemembersVoices(false)
        for _ in 0..<2 {
            let outcome = try await sync()
            XCTAssertEqual(outcome, .init())
            open()
        }
        XCTAssertFalse(contents.remembersVoices)
        XCTAssertTrue(contents.people.isEmpty)
        XCTAssertEqual(fake.requests.count, asked, "the Mac is not even asked")
        XCTAssertEqual(fake.records, [raj, maya])
        XCTAssertFalse(try String(contentsOf: voicesFile, encoding: .utf8).contains("Maya"))

        // Turned on again, they come back, and still nothing was ever deleted.
        try library.setRemembersVoices(true)
        try await sync()
        XCTAssertNotNil(contents.you)
        XCTAssertEqual(contents.people.map(\.name), ["Maya"])
        XCTAssertTrue(fake.tombstones.isEmpty)
        XCTAssertEqual(fake.records, [raj, maya])
    }

    func testTurnedOffBeforeTheFirstSyncStaysOff() async throws {
        fake.records = [raj, maya]
        try library.setRemembersVoices(true)
        try library.setRemembersVoices(false)
        try await sync()
        XCTAssertTrue(fake.requests.isEmpty)
        XCTAssertFalse(contents.remembersVoices)
        // So does one that was turned off in an earlier Yap, which did not write down by whom.
        try Data(#"{"optedIn":false,"profiles":[],"deleted":[],"format":2}"#.utf8).write(to: voicesFile)
        open()
        try await sync()
        XCTAssertTrue(fake.requests.isEmpty)
    }

    func testTurnedOffWhileTheMacAnswers() async throws {
        fake.records = [maya]
        try library.setRemembersVoices(true)
        nonisolated(unsafe) let library = library!
        fake.onRequest = { try? library.setRemembersVoices(false) }
        try await sync()
        XCTAssertFalse(contents.remembersVoices)
        XCTAssertTrue(contents.people.isEmpty)
        XCTAssertEqual(fake.records, [maya])
    }

    // MARK: Deleting

    func testOnlySomebodyForgottenOneByOneIsDeletedOnTheMac() async throws {
        fake.records = [raj, maya, record("ben", "Ben", axis(3))]
        try await sync()
        let person = try XCTUnwrap(contents.people.first { $0.name == "Maya" })
        let ids = library.voiceIDs(of: person)
        try library.forget(person)
        try journal.forgetPeople(ids)
        XCTAssertFalse(try String(contentsOf: folder.appendingPathComponent("sync/\(YapSyncJournal.fileName)"), encoding: .utf8).contains("Maya"))
        let outcome = try await sync()
        XCTAssertEqual(outcome.deleted, 1)
        XCTAssertEqual(fake.tombstones.map(\.id), [mayaID])
        XCTAssertTrue(fake.tombstones.allSatisfy { $0.embedding.isEmpty && $0.displayName.isEmpty })
        XCTAssertEqual(Set(fake.people.map(\.displayName)), ["Raj Sharma", "Ben"])
        // Said once, and she does not come back.
        try await sync()
        XCTAssertEqual(fake.tombstones.count, 1)
        XCTAssertEqual(contents.people.map(\.name), ["Ben"])

        // An id that is not a UUID is another one here, and is deleted under its own.
        try library.forget(try XCTUnwrap(contents.people.first))
        try await sync()
        XCTAssertEqual(fake.tombstones.map(\.id), [mayaID, "ben"])
        // Nor is the Mac's user's own voice ever deleted there.
        try library.forget(try XCTUnwrap(contents.you))
        try await sync()
        XCTAssertEqual(fake.tombstones.count, 2)
        XCTAssertEqual(fake.people, [raj])
        XCTAssertNil(contents.you)
    }

    func testSomebodyDeletedOnTheMacGoesHereAndCanBeTakenBack() async throws {
        fake.records = [raj, maya]
        try await sync()
        fake.records = [raj, maya.deleted(at: now.timeIntervalSince1970)]
        let outcome = try await sync()
        XCTAssertEqual(outcome.removed, 1)
        XCTAssertTrue(contents.people.isEmpty)
        let receipt = try XCTUnwrap(journal.receipts(now: now).first)
        XCTAssertEqual(receipt.items.map(\.change), [.remove])
        try journal.revert(receipt.id, items: Set(receipt.items.map(\.id)), now: now)
        XCTAssertEqual(contents.people.map(\.name), ["Maya"])
        // It stays that way, and is not put back on the Mac.
        try await sync()
        XCTAssertEqual(contents.people.map(\.name), ["Maya"])
        XCTAssertEqual(fake.people, [raj])
    }

    func testAPersonTakenBackInSyncHistoryStaysOutAndOnTheMac() async throws {
        fake.records = [raj, maya]
        try await sync()
        let receipt = try XCTUnwrap(journal.receipts(now: now).first)
        try journal.revert(receipt.id, items: ["person-\(mayaID)"], now: now)
        fake.records = [raj, record(mayaID, "Maya", axis(2), samples: 5, version: 2, after: 60)]
        try await sync()
        XCTAssertTrue(contents.people.isEmpty)
        XCTAssertTrue(fake.tombstones.isEmpty)
        XCTAssertEqual(fake.people.count, 2)
    }

    func testANameTakenBackAfterASyncStaysTakenBack() async throws {
        try library.setRemembersVoices(true)
        let made = try library.voiceprints.confirm(name: "Maya", embedding: axis(2), now: now).profile
        try await sync()
        XCTAssertTrue(try library.voiceprints.restore(nil, insteadOf: made, now: now))
        // The Mac learned more of her meanwhile.
        fake.records = fake.records.map { old in
            var new = old
            (new.syncVersion, new.sampleCount) = (old.syncVersion + 1, 3)
            return new
        }
        try await sync()
        XCTAssertTrue(contents.people.isEmpty)
        XCTAssertTrue(fake.tombstones.isEmpty, "she was not deleted by name")
        XCTAssertEqual(fake.people.count, 1)
    }

    // MARK: Both ways

    func testWhatIsLearnedHereReachesTheMacAndDoesNotGoRoundAndRound() async throws {
        fake.records = [maya]
        try await sync()
        try library.voiceprints.confirm(name: "Maya", embedding: axis(2, leaning: 5, by: 0.3), now: now)
        try library.voiceprints.confirm(name: "Ben", embedding: axis(3), now: now)
        try await sync()
        XCTAssertEqual(fake.people.map(\.displayName).sorted(), ["Ben", "Maya"])
        let sent = try XCTUnwrap(fake.people.first { $0.id == mayaID })
        XCTAssertEqual(sent.syncVersion, 2)
        XCTAssertEqual(sent.sampleCount, 5)
        let people = contents.people, records = fake.records
        for _ in 0..<3 {
            open()
            try await sync()
        }
        XCTAssertEqual(contents.people, people)
        XCTAssertEqual(fake.records, records)
        XCTAssertTrue(fake.requests.suffix(3).allSatisfy(\.isEmpty))

        // Renamed there.
        fake.records = fake.records.map { old in
            guard old.id == mayaID else { return old }
            var new = old
            new.displayName = "Maya K"
            new.syncVersion += 1
            new.updatedAt += 60
            return new
        }
        try await sync()
        XCTAssertEqual(contents.people.map(\.name).sorted(), ["Ben", "Maya K"])
        XCTAssertTrue(fake.requests.last?.isEmpty == true)
    }

    func testSomebodyBothKnowIsOnePerson() async throws {
        try library.setRemembersVoices(true)
        try library.voiceprints.confirm(name: "Maya", embedding: axis(2, leaning: 5, by: 0.2), now: now)
        fake.records = [maya]
        try await sync()
        XCTAssertEqual(contents.people.map(\.name), ["Maya"])
        XCTAssertEqual(fake.people.map(\.id), [mayaID], "not a second Maya")
        try await sync()
        XCTAssertTrue(fake.requests.last?.isEmpty == true)
        // Forgotten, she is forgotten on both.
        try library.forget(contents.people[0])
        try await sync()
        XCTAssertTrue(fake.people.isEmpty)
        XCTAssertTrue(contents.people.isEmpty)
    }

    func testPeopleMadeOneHereSurviveOneOfThemGoingOnTheMac() async throws {
        let other = record(rajID, "M.", axis(4))
        fake.records = [maya, other]
        try await sync()
        let kept = try XCTUnwrap(contents.people.first { $0.name == "Maya" })
        try library.merge(try XCTUnwrap(contents.people.first { $0.name == "M." }), into: kept)
        try await sync()
        XCTAssertTrue(fake.tombstones.isEmpty)
        fake.records = fake.records.map { $0.id == rajID ? $0.deleted(at: now.timeIntervalSince1970) : $0 }
        try await sync()
        XCTAssertEqual(contents.people.map(\.name), ["Maya"])
        XCTAssertEqual(library.recognize(axis(2)), "Maya")
        XCTAssertNil(library.recognize(axis(4)))
    }

    // MARK: You

    func testYouRecordedHereGoToAMacThatHasNoVoiceOfItsUser() async throws {
        _ = try library.boost(axis(1), speechSeconds: 10, now: now)
        // One from before it knew what that is would make somebody called "You" of it.
        fake.isOld = true
        try await sync()
        XCTAssertTrue(fake.people.isEmpty)
        fake.isOld = false
        try await sync()
        XCTAssertEqual(fake.people.map(\.isSelfProfile), [true])
        XCTAssertEqual(fake.people.map(\.displayName), ["You"])
        try await sync()
        XCTAssertEqual(fake.people.count, 1)
        XCTAssertNotNil(contents.you)
        XCTAssertTrue(contents.people.isEmpty)
    }

    func testTheMacsOwnVoiceIsNeverChangedFromHere() async throws {
        _ = try library.boost(axis(1, leaning: 6, by: 0.2), speechSeconds: 10, now: now)
        fake.records = [raj]
        try await sync()
        XCTAssertEqual(contents.people, [])
        XCTAssertEqual(contents.you?.strength, YapVoiceStrength(samples: 5), "both count")
        _ = try library.boost(axis(1), speechSeconds: 10, now: now.addingTimeInterval(60))
        try await sync()
        XCTAssertEqual(fake.records, [raj])
        // Deleted there, what was recorded here is still the user's, and is not put back.
        fake.records = [raj.deleted(at: now.timeIntervalSince1970)]
        try await sync()
        try await sync()
        XCTAssertEqual(contents.you?.strength, YapVoiceStrength(samples: 2))
        XCTAssertTrue(fake.people.isEmpty)
    }

    func testAnotherVoiceIsNotMixedIntoYou() async throws {
        _ = try library.boost(axis(7), speechSeconds: 10, now: now)
        fake.records = [raj]
        try await sync()
        XCTAssertEqual(library.recognize(axis(7)), "You")
        XCTAssertNil(library.recognize(axis(1)))
        XCTAssertEqual(fake.records, [raj])
    }

    func testAnOlderMacThatLearnsToSayWhoItsUserIs() async throws {
        fake.isOld = true
        fake.records = [raj]
        try await sync()
        XCTAssertNil(contents.you)
        XCTAssertEqual(contents.people.map(\.name), ["Raj Sharma"])
        fake.isOld = false
        var said = raj
        said.syncVersion = 2
        fake.records = [said]
        try await sync()
        XCTAssertNotNil(contents.you)
        XCTAssertTrue(contents.people.isEmpty)
        XCTAssertEqual(library.recognize(axis(1)), "You")
    }

    // MARK: Failing closed

    func testPrivacyLockSendsAndWritesNothing() async throws {
        fake.records = [raj, maya]
        lock.isOn = true
        let before = await failure { try await self.sync() }
        XCTAssertEqual(before, .privacyLocked)
        XCTAssertTrue(fake.requests.isEmpty)
        // It comes on while the Mac answers.
        lock.isOn = false
        let lock = lock
        fake.onRequest = { lock.isOn = true }
        let during = await failure { try await self.sync() }
        XCTAssertEqual(during, .privacyLocked)
        for part in ["voices", "people", "sync"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(part).path), part)
        }
        fake.onRequest = {}
        lock.isOn = false
        XCTAssertFalse(contents.remembersVoices)
        try await sync()
        XCTAssertEqual(contents.people.map(\.name), ["Maya"])
    }

    func testSettingsThatCannotBeReadCountAsLocked() async throws {
        fake.records = [maya]
        XCTAssertTrue(store.saveSettings(YapSettings()))
        let settings = try XCTUnwrap(FileManager.default.enumerator(at: folder.appendingPathComponent("shared"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.first { $0.lastPathComponent.contains("settings") && $0.pathExtension == "json" })
        try Data("broken".utf8).write(to: settings)
        defaults.removePersistentDomain(forName: suite)
        let store = store!
        XCTAssertTrue(store.loadPrivacyLockEnabled())
        let client = YapMacParityClient(transport: fake, versions: YapMacVersionCheck(gate: .lenient)) { store.loadPrivacyLockEnabled() }
        let failure = await failure { _ = try await YapPeopleVoiceSync.run(with: self.mac, over: client, library: self.library, journal: self.journal) }
        XCTAssertEqual(failure, .privacyLocked)
        XCTAssertTrue(fake.requests.isEmpty)
    }

    func testAnOlderMacOrAnotherOneChangesNothing() async throws {
        fake.status = 404
        let old = await failure { try await self.sync() }
        XCTAssertEqual(old, .unsupported)
        fake.status = 200
        fake.records = [maya]
        do {
            try await sync(isCurrent: { false })
            XCTFail("it is no longer the Mac to sync with")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: voicesFile.path))
    }

    func testVoicesThatCannotBeReadAreNotTakenForNone() async throws {
        fake.records = [maya]
        try await sync()
        try Data("broken".utf8).write(to: voicesFile)
        open()
        let asked = fake.requests.count
        try await sync()
        XCTAssertEqual(fake.requests.count, asked)
        XCTAssertEqual(try Data(contentsOf: voicesFile), Data("broken".utf8))
    }

    func testNothingIsChangedWithoutAReceipt() async throws {
        fake.records = [maya]
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("sync/\(YapSyncJournal.fileName)"), withIntermediateDirectories: true)
        do {
            try await sync()
            XCTFail("the receipt could not be written")
        } catch {}
        XCTAssertFalse(contents.remembersVoices)
    }

    // MARK: The record

    /// The Mac's tests hold the same.
    func testWhoseVoiceIsTheUsersOwnGoesBothWays() throws {
        let old = #"{"id":"a","displayName":"Raj","embedding":[],"sampleCount":0,"updatedAt":1,"syncVersion":1,"isDeleted":true}"#
        XCTAssertNil(try JSONDecoder().decode(YapVoiceprintSyncRecord.self, from: Data(old.utf8)).isSelfProfile)
        let json = String(decoding: try JSONEncoder().encode(maya), as: UTF8.self)
        XCTAssertFalse(json.contains("isSelfProfile"), "an older Yap is sent what it knows")
        XCTAssertEqual(try JSONDecoder().decode(YapVoiceprintSyncRecord.self, from: JSONEncoder().encode(raj)), raj)
        XCTAssertEqual(raj.validated()?.isSelfProfile, true)
        XCTAssertEqual(raj.deleted().isSelfProfile, true)
        var plain = raj
        plain.isSelfProfile = false
        XCTAssertNil(plain.validated()?.isSelfProfile)
        for (a, b) in [(raj, plain), (plain, raj)] { XCTAssertEqual(YapVoiceprintMerge.merge(a, b).isSelfProfile, true) }
    }
}
