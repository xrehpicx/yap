import XCTest
@testable import YapCore

/// The seven compound power-ups: what each does, and what each must never do.
final class YapCompoundPowerUpsTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let open = YapCorrectionGuard(isPrivacyLocked: false, isSensitiveField: false)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-compound-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func directory(_ name: String) -> URL { root.appendingPathComponent(name, isDirectory: true) }
    private func after(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

    /// Over the wire and back, as the two devices see it.
    private func sent(_ delta: YapCorrectionSyncDelta) throws -> YapCorrectionSyncDelta {
        try JSONDecoder().decode(YapCorrectionSyncDelta.self, from: JSONEncoder().encode(delta))
    }

    private func sync(_ a: YapCrossDeviceCorrectionStore, to b: YapCrossDeviceCorrectionStore, at date: Date) throws {
        let delta = try sent(XCTUnwrap(a.makeDelta(since: nil, isPrivacyLocked: false)))
        XCTAssertNotEqual(b.merge(delta, isPrivacyLocked: false, now: date), .deferred)
    }

    // MARK: - 1. Correct Once, Everywhere

    func testPairIsAppliedFromTheSecondPickOnly() {
        let store = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        XCTAssertEqual(store.recordPick(heard: "Broad", meant: "prod", guard: open, now: now)?.hitCount, 1)
        XCTAssertEqual(store.apply(to: "push it to broad", guard: open), "push it to broad")
        XCTAssertEqual(store.recordPick(heard: "broad", meant: "prod", guard: open, now: after(5))?.hitCount, 2)
        XCTAssertEqual(store.apply(to: "push it to broad", guard: open), "push it to prod")
        // Another instance, as after a relaunch or in the keyboard.
        let other = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        XCTAssertEqual(other.apply(to: "Broad is down", guard: open), "Prod is down")
    }

    private func pair(_ heard: String, _ meant: String, hits: Int = 2, at stamp: Int64 = 1) throws -> YapCorrectionPair {
        try XCTUnwrap(YapCorrectionPair(heard: heard, meant: meant, hitCount: hits, updatedAtMilliseconds: stamp))
    }

    func testApplyTouchesWholeWordsOnly() throws {
        let pairs = [try pair("cloud", "Claude"), try pair("don", "Dawn")]
        func apply(_ text: String) -> String { YapCrossDeviceCorrectionStore.apply(pairs, to: text) }
        XCTAssertEqual(apply("ask cloud, then cloud's logs. Cloud!"), "ask Claude, then Claude's logs. Claude!")
        for untouched in [
            "cloudy clouds", "see cloud.example.com", "at my.cloud now", "me@cloud.io", "https://x.io/cloud",
            "don't and don’t", "cloud_id",
        ] {
            XCTAssertEqual(apply(untouched), untouched)
        }
    }

    func testApplyIsOnePassLongestFirstAndResolvesConflicts() throws {
        let swap = [try pair("left", "right"), try pair("right", "left")]
        XCTAssertEqual(YapCrossDeviceCorrectionStore.apply(swap, to: "left right"), "right left")

        let nested = [try pair("fluid", "flute"), try pair("fluid audio", "FluidAudio")]
        XCTAssertEqual(
            YapCrossDeviceCorrectionStore.apply(nested, to: "fluid  audio and fluid"), "FluidAudio and flute"
        )

        let rivals = [try pair("cloud", "clout", hits: 2, at: 9), try pair("cloud", "Claude", hits: 5, at: 1)]
        for order in [rivals, rivals.reversed()] {
            XCTAssertEqual(YapCrossDeviceCorrectionStore.apply(order, to: "cloud"), "Claude")
        }

        let special = [try pair("see sharp", "C# $1 \\0")]
        XCTAssertEqual(YapCrossDeviceCorrectionStore.apply(special, to: "I write see sharp"), "I write C# $1 \\0")
    }

    func testNothingIsLearnedAppliedOrShownWhereItShouldNotBe() {
        let store = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        let locked = YapCorrectionGuard(isPrivacyLocked: true, isSensitiveField: false)
        let password = YapCorrectionGuard(
            isPrivacyLocked: false, traits: YapTextFieldTraits(isSecureTextEntry: true)
        )
        let email = YapCorrectionGuard(
            isPrivacyLocked: false, traits: YapTextFieldTraits(keyboardKind: .emailAddress)
        )
        XCTAssertTrue(YapCorrectionGuard(isPrivacyLocked: false, traits: YapTextFieldTraits()).allowsCorrections)
        for privacy in [locked, password, email] {
            XCTAssertNil(store.recordPick(heard: "broad", meant: "prod", guard: privacy, now: now))
        }
        XCTAssertTrue(store.pairs(isPrivacyLocked: false).isEmpty)

        store.recordPick(heard: "broad", meant: "prod", guard: open, now: now)
        store.recordPick(heard: "broad", meant: "prod", guard: open, now: now)
        for privacy in [locked, password, email] {
            XCTAssertEqual(store.apply(to: "broad", guard: privacy), "broad")
        }
        XCTAssertTrue(store.pairs(isPrivacyLocked: true).isEmpty)
        XCTAssertNil(store.makeDelta(since: nil, isPrivacyLocked: true))
    }

    func testThingsThatAreNotCorrectionsAreNotKept() {
        let store = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        let long = String(repeating: "word ", count: 30)
        for (heard, meant) in [
            ("", "prod"), ("broad", "  "), ("prod", "prod"), ("my code", "482913"), ("me", "me@example.com"),
            ("link", "https://example.com"), (long, "short"), ("4 1 2 8 9", "card"),
        ] {
            XCTAssertNil(store.recordPick(heard: heard, meant: meant, guard: open, now: now))
        }
        XCTAssertNotNil(store.recordPick(heard: "github", meant: "GitHub", guard: open, now: now))
    }

    func testMacAndPhoneConvergeWhateverTheOrder() throws {
        let phone = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        let mac = YapCrossDeviceCorrectionStore(directory: directory("mac"))
        phone.recordPick(heard: "broad", meant: "prod", guard: open, now: now)
        phone.recordPick(heard: "broad", meant: "prod", guard: open, now: after(1))
        phone.recordPick(heard: "clawd", meant: "Claude", guard: open, now: after(2))
        mac.recordPick(heard: "broad", meant: "prod", guard: open, now: after(3))
        mac.recordPick(heard: "super base", meant: "Supabase", guard: open, now: after(4))

        let fromPhone = try sent(XCTUnwrap(phone.makeDelta(since: nil, isPrivacyLocked: false)))
        let fromMac = try sent(XCTUnwrap(mac.makeDelta(since: nil, isPrivacyLocked: false)))
        XCTAssertEqual(mac.merge(fromPhone, isPrivacyLocked: false, now: after(5)), .merged(changed: 1))
        XCTAssertEqual(phone.merge(fromMac, isPrivacyLocked: false, now: after(5)), .merged(changed: 2))
        XCTAssertEqual(phone.pairs(isPrivacyLocked: false), mac.pairs(isPrivacyLocked: false))
        XCTAssertEqual(phone.pairs(isPrivacyLocked: false).count, 3)
        // The same deltas again change nothing.
        XCTAssertEqual(mac.merge(fromPhone, isPrivacyLocked: false, now: after(6)), .merged(changed: 0))
        XCTAssertEqual(phone.merge(fromMac, isPrivacyLocked: false, now: after(6)), .merged(changed: 0))
    }

    func testPairPickedTwiceOnThePhoneWorksOnTheMac() throws {
        let phone = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        let mac = YapCrossDeviceCorrectionStore(directory: directory("mac"))
        phone.recordPick(heard: "broad", meant: "prod", guard: open, now: now)
        try sync(phone, to: mac, at: now)
        XCTAssertEqual(mac.apply(to: "broad", guard: open), "broad")
        // The second pick may be on the other device.
        mac.recordPick(heard: "broad", meant: "prod", guard: open, now: after(1))
        XCTAssertEqual(mac.apply(to: "broad", guard: open), "prod")
        try sync(mac, to: phone, at: after(2))
        XCTAssertEqual(phone.apply(to: "broad", guard: open), "prod")
    }

    func testForgettingReachesTheOtherDeviceAndLeavesNoWords() throws {
        let phone = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        let mac = YapCrossDeviceCorrectionStore(directory: directory("mac"))
        phone.recordPick(heard: "zebrafish", meant: "Zed", guard: open, now: now)
        let id = try XCTUnwrap(phone.recordPick(heard: "zebrafish", meant: "Zed", guard: open, now: now)).id
        try sync(phone, to: mac, at: now)
        let old = try XCTUnwrap(mac.makeDelta(since: nil, isPrivacyLocked: false))

        XCTAssertTrue(phone.forget(id: id, now: after(10)))
        XCTAssertFalse(phone.forget(id: id, now: after(11)))
        let file = directory("phone").appendingPathComponent(YapCrossDeviceCorrectionStore.fileName)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).lowercased().contains("zebrafish"))

        // The Mac's older copy does not bring it back, and the removal goes through.
        XCTAssertEqual(phone.merge(old, isPrivacyLocked: false, now: after(12)), .merged(changed: 0))
        try sync(phone, to: mac, at: after(12))
        XCTAssertTrue(mac.pairs(isPrivacyLocked: false).isEmpty)
        XCTAssertEqual(mac.apply(to: "zebrafish", guard: open), "zebrafish")

        // Picked again later, it starts from one.
        XCTAssertEqual(mac.recordPick(heard: "zebrafish", meant: "Zed", guard: open, now: after(20))?.hitCount, 1)
        try sync(mac, to: phone, at: after(21))
        XCTAssertEqual(phone.pairs(isPrivacyLocked: false).map(\.hitCount), [1])
    }

    func testRemovalWinsATieAndAChangeAlwaysBeatsWhatItReplaces() throws {
        let live = try pair("broad", "prod", hits: 9, at: 100)
        let gone = YapCorrectionPair(tombstoneFor: live.id, updatedAtMilliseconds: 100)
        XCTAssertTrue(gone.wins(over: live))
        XCTAssertFalse(live.wins(over: gone))
        XCTAssertFalse(live.wins(over: live))

        // Learned from a Mac whose clock is an hour ahead, forgotten here "before" that.
        let phone = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        let mac = YapCrossDeviceCorrectionStore(directory: directory("mac"))
        mac.recordPick(heard: "broad", meant: "prod", guard: open, now: after(3_600))
        try sync(mac, to: phone, at: now)
        XCTAssertTrue(phone.forget(id: live.id, now: now))
        try sync(phone, to: mac, at: after(3_600))
        XCTAssertTrue(mac.pairs(isPrivacyLocked: false).isEmpty)
    }

    func testDeltaHoldsOnlyWhatIsNewAndSurvivesAReset() throws {
        let phone = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        phone.recordPick(heard: "broad", meant: "prod", guard: open, now: now)
        let first = try XCTUnwrap(phone.makeDelta(since: nil, isPrivacyLocked: false))
        XCTAssertEqual(first.pairs.count, 1)
        XCTAssertTrue(try XCTUnwrap(phone.makeDelta(since: first.cursor, isPrivacyLocked: false)).isEmpty)
        // A change made with an earlier clock is still new.
        phone.recordPick(heard: "clawd", meant: "Claude", guard: open, now: after(-900))
        let second = try XCTUnwrap(phone.makeDelta(since: first.cursor, isPrivacyLocked: false))
        XCTAssertEqual(second.pairs.map(\.meant), ["Claude"])

        // The store is lost: the peer's cursor belongs to another one, so all of it goes.
        try FileManager.default.removeItem(at: directory("phone"))
        phone.recordPick(heard: "broad", meant: "prod", guard: open, now: now)
        XCTAssertEqual(try XCTUnwrap(phone.makeDelta(since: second.cursor, isPrivacyLocked: false)).pairs.count, 1)
    }

    func testAnEmptyStoreKeepsItsIdentifier() throws {
        let store = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        let first = try XCTUnwrap(store.makeDelta(since: nil, isPrivacyLocked: false))
        XCTAssertEqual(store.makeDelta(since: nil, isPrivacyLocked: false)?.cursor, first.cursor)
    }

    func testMergeWaitsForPrivacyLockAndRefusesNonsense() throws {
        let phone = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        let cursor = YapCorrectionSyncCursor(storeID: UUID(), revision: 1)
        let good = YapCorrectionSyncDelta(pairs: [try pair("broad", "prod", at: 1_800_000_000_000)], cursor: cursor)
        XCTAssertEqual(phone.merge(good, isPrivacyLocked: true, now: now), .deferred)
        XCTAssertTrue(phone.pairs(isPrivacyLocked: false).isEmpty)

        let fromTheFuture = YapCorrectionSyncDelta(
            pairs: [try pair("broad", "prod", at: 1_900_000_000_000)], cursor: cursor
        )
        XCTAssertEqual(phone.merge(fromTheFuture, isPrivacyLocked: false, now: now), .merged(changed: 0))

        // One bad entry is dropped, and the good one beside it is not.
        let id = try pair("broad", "prod").id
        let json = """
        {"c":{"storeID":"\(UUID().uuidString)","revision":3},"p":[
        {"i":"\(id)","h":"broad","m":"something else","n":2,"t":5},
        {"i":"nope","d":true,"t":5},{"i":"\(id)","d":true,"t":9223372036854775807},
        {"i":"\(id)","h":"broad","m":"prod","n":-4,"t":1800000000000}]}
        """
        let decoded = try JSONDecoder().decode(YapCorrectionSyncDelta.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.pairs.map(\.hitCount), [1])
    }

    func testForgetAll() throws {
        let store = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        store.recordPick(heard: "broad", meant: "prod", guard: open, now: now)
        store.recordPick(heard: "clawd", meant: "Claude", guard: open, now: now)
        XCTAssertTrue(store.forgetAll(now: after(1)))
        XCTAssertTrue(store.pairs(isPrivacyLocked: false).isEmpty)
        let delta = try XCTUnwrap(store.makeDelta(since: nil, isPrivacyLocked: false))
        XCTAssertEqual(delta.pairs.map(\.isDeleted), [true, true])
    }

    func testPicksFromSeveralStoresAtOnceAreAllCounted() {
        let stores = (0..<4).map { _ in YapCrossDeviceCorrectionStore(directory: directory("phone")) }
        DispatchQueue.concurrentPerform(iterations: 24) { index in
            // A busy machine may time a pick out; the caller is told, and tries again here.
            while stores[index % 4].recordPick(heard: "broad", meant: "prod", guard: open, now: now) == nil {}
        }
        XCTAssertEqual(stores[0].pairs(isPrivacyLocked: false).map(\.hitCount), [24])
    }

    func testAnUnreadableFileIsNotWrittenOver() throws {
        let store = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        // A folder where the file should be: there, and not readable as a file.
        let url = directory("phone").appendingPathComponent(YapCrossDeviceCorrectionStore.fileName)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        XCTAssertNil(store.recordPick(heard: "broad", meant: "prod", guard: open, now: now))
        XCTAssertNil(store.makeDelta(since: nil, isPrivacyLocked: false))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    // MARK: Limits

    /// A delta as a peer would send it, written by hand so that it can break the rules.
    private func rawDelta(_ pairs: [String], revision: Int = 1) -> Data {
        Data(#"{"c":{"storeID":"\#(UUID().uuidString)","revision":\#(revision)},"p":[\#(pairs.joined(separator: ","))]}"#.utf8)
    }

    private func tombstones(_ count: Int) -> [YapCorrectionPair] {
        (0..<count).map {
            YapCorrectionPair(
                tombstoneFor: String(format: "%032x", $0), updatedAtMilliseconds: 1_800_000_000_000
            )
        }
    }

    func testADeltaWithTooManyPairsIsRejectedWhole() throws {
        let limit = YapCorrectionSyncDelta.maxPairs
        let store = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        store.recordPick(heard: "broad", meant: "prod", guard: open, now: now)
        let before = store.pairs(isPrivacyLocked: false)
        let cursor = YapCorrectionSyncCursor(storeID: UUID(), revision: 1)

        let oversized = YapCorrectionSyncDelta(pairs: tombstones(limit + 1), cursor: cursor)
        XCTAssertEqual(store.merge(oversized, isPrivacyLocked: false, now: now), .rejected)
        XCTAssertEqual(store.pairs(isPrivacyLocked: false), before)

        let encoded = try JSONEncoder().encode(oversized)
        XCTAssertThrowsError(try JSONDecoder().decode(YapCorrectionSyncDelta.self, from: encoded)) {
            XCTAssertTrue($0 is YapCorrectionSyncDelta.OversizedError)
        }
        // Pairs that make no sense count towards the limit too.
        XCTAssertThrowsError(try YapCorrectionSyncDelta.decoded(
            from: rawDelta([String](repeating: "{}", count: limit + 1))
        ))
        XCTAssertTrue(try YapCorrectionSyncDelta.decoded(from: rawDelta(["{}", "{}"])).isEmpty)

        // Exactly the limit is a whole store, and goes through.
        let full = try sent(YapCorrectionSyncDelta(pairs: tombstones(limit), cursor: cursor))
        XCTAssertEqual(full.pairs.count, limit)
        XCTAssertEqual(
            YapCrossDeviceCorrectionStore(directory: directory("mac")).merge(full, isPrivacyLocked: false, now: now),
            .merged(changed: limit)
        )
    }

    func testADeltaTooLargeInBytesIsNotParsed() {
        let data = Data(repeating: UInt8(ascii: " "), count: YapCorrectionSyncDelta.maxEncodedBytes + 1)
        XCTAssertThrowsError(try YapCorrectionSyncDelta.decoded(from: data)) {
            XCTAssertTrue($0 is YapCorrectionSyncDelta.OversizedError)
        }
    }

    func testAnOverlongWordFromAPeerIsLeftOut() throws {
        // Both are one word: a long one, and one letter under very many accents.
        for word in [String(repeating: "a", count: 100_000), "a" + String(repeating: "\u{0301}", count: 100_000)] {
            let id = YapCorrectionPair.makeID(heard: word, meant: "prod")
            let good = try pair("broad", "prod")
            let delta = try YapCorrectionSyncDelta.decoded(from: rawDelta([
                #"{"i":"\#(id)","h":"\#(word)","m":"prod","n":2,"t":5}"#,
                #"{"i":"\#(good.id)","h":"broad","m":"prod","n":2,"t":5}"#,
            ]))
            XCTAssertEqual(delta.pairs.map(\.id), [good.id])
            XCTAssertNil(YapCorrectionPair(heard: word, meant: "prod", updatedAtMilliseconds: 1))
            XCTAssertNil(YapCorrectionPair(heard: "broad", meant: word, updatedAtMilliseconds: 1))
        }
    }

    func testAFullStoreOfTheLongestWordsStillFits() throws {
        // "/" is written as two bytes, and is the most a word can be made of.
        let slashes = String(repeating: "/", count: YapCorrectionPair.maxPhraseLength - 5)
        let delta = YapCorrectionSyncDelta(
            pairs: try (0..<YapCorrectionSyncDelta.maxPairs).map { index in
                let letters = String(index, radix: 26).map { String(UnicodeScalar(97 + Int(String($0), radix: 26)!)!) }
                return try pair("h" + letters.joined() + slashes, "m" + slashes, at: 1_800_000_000_000)
            },
            cursor: YapCorrectionSyncCursor(storeID: UUID(), revision: 1)
        )
        let store = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        XCTAssertEqual(
            store.merge(delta, isPrivacyLocked: false, now: now), .merged(changed: YapCorrectionSyncDelta.maxPairs)
        )
        let all = try XCTUnwrap(store.makeDelta(since: nil, isPrivacyLocked: false))
        XCTAssertEqual(all.pairs.count, YapCorrectionSyncDelta.maxPairs)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(all).count, YapCorrectionSyncDelta.maxEncodedBytes)
    }

    func testARevisionOutOfRangeNeverCrashes() throws {
        let file = directory("phone").appendingPathComponent(YapCrossDeviceCorrectionStore.fileName)
        let store = YapCrossDeviceCorrectionStore(directory: directory("phone"))
        let good = try pair("broad", "prod", at: 1_800_000_000_000)
        let largest = YapCrossDeviceCorrectionStore.maxRevision
        for revision in ["9223372036854775807", "9223372036854775808", "\(largest + 1)", "-1", "-9223372036854775808"] {
            try FileManager.default.createDirectory(at: directory("phone"), withIntermediateDirectories: true)
            let crafted = """
            {"storeID":"\(UUID().uuidString)","revision":\(revision),"records":[
            {"pair":{"i":"\(good.id)","h":"broad","m":"prod","n":2,"t":5},"revision":1}]}
            """
            let writes: [() -> Bool] = [
                { store.recordPick(heard: "clawd", meant: "Claude", guard: self.open, now: self.now)?.hitCount == 1 },
                { store.forgetAll(now: self.now) },
                { store.makeDelta(since: nil, isPrivacyLocked: false)?.cursor.revision == 0 },
                {
                    let cursor = YapCorrectionSyncCursor(storeID: UUID(), revision: .max)
                    let delta = YapCorrectionSyncDelta(pairs: [good], cursor: cursor)
                    return store.merge(delta, isPrivacyLocked: false, now: self.now) == .merged(changed: 1)
                },
            ]
            for write in writes {
                try Data(crafted.utf8).write(to: file)
                XCTAssertTrue(store.pairs(isPrivacyLocked: false).isEmpty, revision)
                XCTAssertTrue(write(), revision)
            }
            // The store works again, and counts from the start.
            XCTAssertEqual(store.makeDelta(since: nil, isPrivacyLocked: false)?.cursor.revision, 1, revision)
        }

        // The largest that is believed has room for more, and a record that claims to be
        // newer than its own store is left out.
        try Data("""
        {"storeID":"\(UUID().uuidString)","revision":\(largest),"records":[
        {"pair":{"i":"\(good.id)","h":"broad","m":"prod","n":2,"t":5},"revision":9223372036854775807}]}
        """.utf8).write(to: file)
        XCTAssertTrue(store.pairs(isPrivacyLocked: false).isEmpty)
        XCTAssertNotNil(store.recordPick(heard: "clawd", meant: "Claude", guard: open, now: now))
    }

    // MARK: - 2. In Your Own Hand

    private let chat = YapOwnHandFieldStyle(register: .chat)

    private func write(
        _ text: String, after context: String? = "yeah im omw", style: YapOwnHandFieldStyle? = nil,
        mode: YapOwnHandMode = .default, profile: YapChatStyleProfile? = nil, names: Set<String> = []
    ) -> String {
        YapInYourOwnHandFormatter.format(
            text, contextBefore: context, style: style ?? chat, mode: mode, profile: profile, properNames: names
        )
    }

    func testCasualFieldGetsACasualDictation() {
        XCTAssertEqual(YapOwnHandMode.default, .matchMyTyping)
        XCTAssertEqual(write("Sounds good."), "sounds good")
        XCTAssertEqual(write("That works. See you there!"), "that works. see you there!")
        XCTAssertEqual(write("Are you coming?"), "are you coming?")
    }

    func testNamesAcronymsAndIKeepTheirCapitals() {
        XCTAssertEqual(write("I think so. I'm late. I’ll run."), "I think so. I'm late. I’ll run")
        XCTAssertEqual(write("NASA called. OK then."), "NASA called. OK then")
        XCTAssertEqual(write("Priya is here. Tell Priya."), "Priya is here. tell Priya")
        XCTAssertEqual(write("GitHub is down."), "GitHub is down")
        XCTAssertEqual(write("Monday works."), "Monday works")
        XCTAssertEqual(write("Will is here. Will you come?"), "Will is here. will you come?")
        XCTAssertEqual(write("Mark's coming."), "Mark's coming")
        XCTAssertEqual(write("New York is fun. New shoes!"), "New York is fun. new shoes!")
        XCTAssertEqual(write("Sunny is late.", names: ["Sunny"]), "Sunny is late")
        XCTAssertEqual(write("Ask Dr. Good about it."), "ask Dr. Good about it")
    }

    func testOnlyAPlainClosingPeriodGoes() {
        XCTAssertEqual(write("Well..."), "well...")
        XCTAssertEqual(write("See you at 5 p.m."), "see you at 5 p.m.")
        XCTAssertEqual(write("Bring chips, etc."), "bring chips, etc.")
        XCTAssertEqual(write("It costs 3.5."), "it costs 3.5")
        XCTAssertEqual(write("Look at example.com."), "look at example.com")
        XCTAssertEqual(write("."), ".")
        XCTAssertEqual(write(""), "")
    }

    func testTidyFieldStaysTidy() {
        let relaxedByKind = YapOwnHandFieldStyle(
            register: .chat, prefersRelaxedCaps: true, prefersNoTrailingPeriod: true
        )
        XCTAssertEqual(write("Sounds good.", after: "Hello there. I am on my way.", style: relaxedByKind), "Sounds good.")
        // Capitals and no periods, line after line.
        XCTAssertEqual(write("Sounds good.", after: "On my way\nBe there soon\n"), "Sounds good")
    }

    func testFormalSensitiveAndAsSpokenAreLeftAlone() {
        let mail = YapOwnHandFieldStyle(register: .formal, prefersRelaxedCaps: true, prefersNoTrailingPeriod: true)
        XCTAssertEqual(write("Sounds good.", style: mail), "Sounds good.")
        let secret = YapOwnHandFieldStyle(register: .chat, prefersRelaxedCaps: true, isSensitive: true)
        XCTAssertEqual(write("Sounds good.", style: secret), "Sounds good.")
        let odd = "Sounds  good. YES , Fine."
        XCTAssertEqual(write(odd, mode: .asSpoken), odd)
    }

    func testEmptyFieldUsesTheProfileThenTheKindOfField() {
        var casual = YapChatStyleProfile()
        for _ in 0..<4 { casual.observe(typedMessage: "on my way", style: chat, isPrivacyLocked: false) }
        XCTAssertNil(casual.prefersRelaxedCaps)
        XCTAssertEqual(write("Sounds good.", after: nil, profile: casual), "Sounds good.")
        casual.observe(typedMessage: "see you", style: chat, isPrivacyLocked: false)
        XCTAssertEqual(write("Sounds good.", after: nil, profile: casual), "sounds good")
        XCTAssertEqual(write("Sounds good.", after: "", style: YapOwnHandFieldStyle(), profile: casual), "Sounds good.")

        let relaxedByKind = YapOwnHandFieldStyle(
            register: .chat, prefersRelaxedCaps: true, prefersNoTrailingPeriod: true
        )
        XCTAssertEqual(write("Sounds good.", after: "", style: relaxedByKind), "sounds good")
        var tidy = YapChatStyleProfile()
        for _ in 0..<5 { tidy.observe(typedMessage: "On my way.", style: chat, isPrivacyLocked: false) }
        XCTAssertEqual(write("Sounds good.", after: "", style: relaxedByKind, profile: tidy), "Sounds good.")
    }

    func testProfileLearnsOnlyWhereItMayAndKeepsNoWords() throws {
        var profile = YapChatStyleProfile()
        profile.observe(typedMessage: "zebrafish later", style: chat, isPrivacyLocked: true)
        profile.observe(typedMessage: "zebrafish later", style: YapOwnHandFieldStyle(register: .formal), isPrivacyLocked: false)
        profile.observe(
            typedMessage: "zebrafish later", style: YapOwnHandFieldStyle(register: .chat, isSensitive: true),
            isPrivacyLocked: false
        )
        XCTAssertEqual(profile, YapChatStyleProfile())
        for _ in 0..<200 { profile.observe(typedMessage: "zebrafish later", style: chat, isPrivacyLocked: false) }
        XCTAssertLessThanOrEqual(profile.relaxedStarts, YapChatStyleProfile.cap)
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(profile), encoding: .utf8))
        XCTAssertFalse(json.contains("zebra"))
    }

    func testANameUsedMidSentenceIsKeptWhereverItIs() {
        let chat = YapOwnHandFieldStyle(register: .chat, prefersRelaxedCaps: true)
        func casual(_ text: String) -> String {
            YapInYourOwnHandFormatter.format(text, contextBefore: nil, style: chat)
        }
        XCTAssertEqual(casual("Bill tomorrow. Yeah ask Bill"), "Bill tomorrow. yeah ask Bill")
        XCTAssertEqual(casual("Yeah ask (Bill). Bill tomorrow"), "yeah ask (Bill). Bill tomorrow")
        XCTAssertEqual(casual("Bill tomorrow. Bill later"), "bill tomorrow. bill later")
        XCTAssertEqual(casual("Bill tomorrow. Ask Billy"), "bill tomorrow. ask Billy")
        XCTAssertEqual(casual("Café… Sounds good! 👋🏽 Sounds good"), "Café… sounds good! 👋🏽 sounds good")
        XCTAssertEqual(casual("Sounds good at 5 p.m. Tomorrow"), "sounds good at 5 p.m. Tomorrow")
    }

    /// Eight times the text takes about eight times as long. Were it rescanned for every
    /// sentence it would take sixty-four times, so the limit leaves room for a busy Mac.
    func testLongDictationsAreFormattedInLinearTime() {
        let chat = YapOwnHandFieldStyle(register: .chat, prefersRelaxedCaps: true)
        for (phrase, relaxed) in [
            ("Will tomorrow. ", "will tomorrow. "), ("Will tomorrow, é. ", "will tomorrow, é. "), ("a.", "a."),
        ] {
            func quickest(_ count: Int) -> TimeInterval {
                let text = String(repeating: phrase, count: count)
                return (0..<3).map { _ in
                    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    let output = YapInYourOwnHandFormatter.format(text, contextBefore: nil, style: chat)
                    let end = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    XCTAssertTrue(output == String(repeating: relaxed, count: count))
                    return Double(end - start)
                }.min()!
            }
            _ = quickest(10)
            let short = quickest(500)
            let long = quickest(4_000)
            XCTAssertLessThan(long / short, 24, phrase)
        }
    }

    func testRowsOfFlagsAreFormattedInLinearTime() {
        let chat = YapOwnHandFieldStyle(register: .chat, prefersRelaxedCaps: true, prefersNoTrailingPeriod: true)
        let shapes: [(String, (Int) -> String)] = [
            ("one row", { String(repeating: "🇮🇳", count: $0) + ". " }),
            ("one row, then many periods", { String(repeating: "🇮🇳", count: $0) + String(repeating: ". ", count: $0) }),
            ("a period in every gap", { String(repeating: "🇮🇳.", count: $0) + " " }),
            ("marks on one letter", { "e" + String(repeating: "\u{301}", count: $0) + ". " }),
        ]
        for (name, shape) in shapes {
            func quickest(_ count: Int) -> TimeInterval {
                let text = shape(count)
                return (0..<5).map { _ in
                    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    _ = YapInYourOwnHandFormatter.format(text, contextBefore: text, style: chat)
                    return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
                }.min()!
            }
            _ = quickest(10)
            XCTAssertLessThan(quickest(4_800) / quickest(600), 24, name)
        }
    }

    func testAbbreviationsStillCarryASentenceOn() {
        for text in ["Sure, e.g. Tomorrow works", "Ask Dr. Will tomorrow", "Yes, at 5 p.m. Tomorrow"] {
            let output = YapInYourOwnHandFormatter.format(
                text, contextBefore: nil, style: YapOwnHandFieldStyle(register: .chat, prefersRelaxedCaps: true)
            )
            XCTAssertEqual(output.dropFirst(), text.dropFirst())
        }
    }

    func testADamagedProfileNeverCrashes() throws {
        let chat = YapOwnHandFieldStyle(register: .chat)
        func profile(_ relaxed: Int, _ capital: Int, _ open: Int, _ period: Int) throws -> YapChatStyleProfile {
            try JSONDecoder().decode(YapChatStyleProfile.self, from: Data("""
            {"relaxedStarts":\(relaxed),"capitalStarts":\(capital),"openEndings":\(open),"periodEndings":\(period)}
            """.utf8))
        }
        func format(_ profile: YapChatStyleProfile) -> String {
            YapInYourOwnHandFormatter.format("Sounds good.", contextBefore: nil, style: chat, profile: profile)
        }
        XCTAssertEqual(format(try profile(.max, 1, 0, 0)), "sounds good.")
        XCTAssertEqual(format(try profile(1, .max, .max, 1)), "Sounds good")
        for (yes, no) in [(Int.max, Int.max), (.min, .min), (.min, -1), (.min, .max), (.max, .min)] {
            var damaged = try profile(yes, no, no, yes)
            _ = format(damaged)
            damaged.observe(typedMessage: "yeah omw", style: chat, isPrivacyLocked: false)
            for count in [damaged.relaxedStarts, damaged.capitalStarts, damaged.openEndings, damaged.periodEndings] {
                XCTAssertTrue((0...YapChatStyleProfile.cap).contains(count), "\(count)")
            }
        }
        // One that is not damaged is read as it was saved.
        let sound = try profile(41, 3, 0, 60)
        XCTAssertEqual(try JSONDecoder().decode(YapChatStyleProfile.self, from: JSONEncoder().encode(sound)), sound)
        XCTAssertEqual(
            [sound.relaxedStarts, sound.capitalStarts, sound.openEndings, sound.periodEndings], [41, 3, 0, 60]
        )
    }

    // MARK: - 3. The Phone Is the Mac's Mic

    private func intent(_ text: String = "a better sentence", over selection: String = "old text") -> YapPhoneMacMicIntent {
        YapPhoneMacMicIntent(
            replacementText: text,
            expectedFrontmostAppBundleID: "com.apple.TextEdit",
            expectedSelectionHash: YapPhoneMacMicIntent.selectionHash(of: selection),
            capturedAt: now
        )
    }

    private func evaluate(
        _ intent: YapPhoneMacMicIntent, app: String? = "com.apple.TextEdit", selection: String? = "old text",
        after seconds: TimeInterval = 5
    ) -> YapMacSelectionReplaceDecision {
        YapMacSelectionReplaceGuard.evaluate(
            intent: intent, currentBundleID: app, currentSelection: selection, now: after(seconds)
        )
    }

    func testReplacesOnlyWhatWasSelectedInTheSameAppInTime() {
        XCTAssertEqual(evaluate(intent()), .replaceDirectly)
        XCTAssertEqual(evaluate(intent(), after: 60), .replaceDirectly)
        XCTAssertEqual(evaluate(intent(), after: 60.1), .fallbackToClipboard(reason: .expired))
        XCTAssertEqual(evaluate(intent(), after: -30), .fallbackToClipboard(reason: .expired))
        XCTAssertEqual(evaluate(intent(), app: "com.apple.mail"), .fallbackToClipboard(reason: .appChanged))
        XCTAssertEqual(evaluate(intent(), app: nil), .fallbackToClipboard(reason: .appChanged))
        XCTAssertEqual(evaluate(intent(), selection: "old text "), .fallbackToClipboard(reason: .selectionChanged))
        XCTAssertEqual(evaluate(intent(), selection: nil), .fallbackToClipboard(reason: .noSelection))
        XCTAssertEqual(evaluate(intent(over: ""), selection: ""), .fallbackToClipboard(reason: .noSelection))
        XCTAssertEqual(evaluate(intent(" \n")), .fallbackToClipboard(reason: .emptyReplacement))
        var broken = intent()
        broken.capturedAt = Date(timeIntervalSince1970: .nan)
        XCTAssertEqual(evaluate(broken), .fallbackToClipboard(reason: .expired))
        broken = intent()
        broken.expectedFrontmostAppBundleID = ""
        XCTAssertEqual(evaluate(broken, app: ""), .fallbackToClipboard(reason: .appChanged))
    }

    func testIntentAndDecisionSurviveTheWire() throws {
        let original = intent()
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(YapPhoneMacMicIntent.self, from: data), original)
        XCTAssertFalse(try XCTUnwrap(String(data: data, encoding: .utf8)).contains("old text"))
        for decision in [YapMacSelectionReplaceDecision.replaceDirectly]
            + YapMacSelectionFallbackReason.allCases.map({ .fallbackToClipboard(reason: $0) }) {
            let copy = try JSONDecoder().decode(
                YapMacSelectionReplaceDecision.self, from: JSONEncoder().encode(decision)
            )
            XCTAssertEqual(copy, decision)
        }
    }

    /// The published SHA-256 vectors, and lengths around the padding's edges.
    func testHashIsSHA256() {
        XCTAssertEqual(
            YapCompoundHash.sha256Hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            YapCompoundHash.sha256Hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(
            YapCompoundHash.sha256Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )
        XCTAssertEqual(
            YapCompoundHash.sha256Hex(String(repeating: "a", count: 1_000)),
            "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3"
        )
    }

    // MARK: - 4. Unsure Release

    private let unsure = [
        YapTakeConfidenceToken(text: "to", confidence: 0.98),
        YapTakeConfidenceToken(text: "broad", confidence: 0.4, alternatives: [
            YapTakeAlternative(text: "Broad,", confidence: 0.39),
            YapTakeAlternative(text: "bread", confidence: 0.2),
            YapTakeAlternative(text: "prod", confidence: 0.35),
        ]),
    ]
    private let quiet = YapUnsureReleaseHistory(tells: Array(repeating: false, count: 19))

    func testUnsureTakeGetsTheTellAndItsRunnerUp() {
        let decision = YapUnsureReleasePolicy.evaluate(tokens: unsure, history: quiet)
        XCTAssertEqual(decision, .nearMissTell(tokenIndex: 1, runnerUp: "prod"))
        XCTAssertEqual(decision.centerCandidate, "prod")
        XCTAssertEqual(
            YapUnsureReleasePolicy.evaluate(tokens: unsure, history: quiet, isSuppressed: true), .releaseTick
        )
    }

    func testOrdinaryTakesGetTheTick() {
        func decision(_ confidence: Double, _ alternatives: [YapTakeAlternative]) -> YapUnsureReleaseDecision {
            YapUnsureReleasePolicy.evaluate(
                tokens: [YapTakeConfidenceToken(text: "broad", confidence: confidence, alternatives: alternatives)],
                history: quiet
            )
        }
        XCTAssertEqual(decision(0.45, [YapTakeAlternative(text: "prod", confidence: 0.44)]), .releaseTick)
        XCTAssertEqual(decision(0.3, []), .releaseTick)
        XCTAssertEqual(decision(0.4, [YapTakeAlternative(text: "prod", confidence: 0.16)]), .releaseTick)
        XCTAssertEqual(decision(0.2, [YapTakeAlternative(text: "prod", confidence: 0.1)]), .releaseTick)
        XCTAssertEqual(decision(.nan, [YapTakeAlternative(text: "prod", confidence: 0.3)]), .releaseTick)
        XCTAssertEqual(YapUnsureReleasePolicy.evaluate(tokens: [], history: quiet), .releaseTick)
    }

    func testTellsStayUnderTenPercentEvenWhenEveryTakeIsUnsure() {
        var history = YapUnsureReleaseHistory()
        var tells: [Bool] = []
        for _ in 0..<500 {
            tells.append(YapUnsureReleasePolicy.finishTake(tokens: unsure, history: &history).isTell)
            let window = tells.suffix(YapUnsureReleaseHistory.window)
            XCTAssertLessThan(window.filter { $0 }.count * 10, max(window.count, 1))
            XCTAssertLessThanOrEqual(tells.suffix(10).filter { $0 }.count, 1)
        }
        XCTAssertEqual(tells.firstIndex(of: true), 10)
        XCTAssertEqual(tells.filter { $0 }.count, 25)
    }

    func testHistoryIsBoundedAndSurvivesARelaunch() throws {
        let long = YapUnsureReleaseHistory(tells: Array(repeating: true, count: 400))
        XCTAssertEqual(long.tells.count, YapUnsureReleaseHistory.window - 1)
        XCTAssertEqual(
            try JSONDecoder().decode(YapUnsureReleaseHistory.self, from: JSONEncoder().encode(long)), long
        )
    }

    // MARK: - 5. Notes That Remember When

    func testNewLineIsStampedWithTheUtteranceBeingSaid() throws {
        var notes = YapTimestampedNoteEngine()
        let line = try XCTUnwrap(notes.addLine("Ship Friday", at: 47.3, utteranceStarts: [50, 12, 41.5], now: now))
        XCTAssertEqual(line.snappedOffsetSeconds, 41.5)
        XCTAssertEqual(notes.seekOffset(forLine: line.id), 41.5)
        XCTAssertNil(notes.seekOffset(forLine: UUID()))
        XCTAssertNil(notes.addLine("  ", at: 48, utteranceStarts: [], now: now))
        // Nobody has spoken for a while, or at all yet.
        XCTAssertEqual(YapTimestampedNoteEngine.snappedOffset(for: 100, utteranceStarts: [12]), 100)
        XCTAssertEqual(YapTimestampedNoteEngine.snappedOffset(for: 3, utteranceStarts: [5]), 3)
        XCTAssertEqual(YapTimestampedNoteEngine.snappedOffset(for: .nan, utteranceStarts: [.nan]), 0)
        XCTAssertTrue(notes.removeLine(id: line.id))
        XCTAssertTrue(notes.lines.isEmpty)
    }

    func testEditingKeepsEachLinesMoment() {
        var notes = YapTimestampedNoteEngine()
        notes.update(fromEditorText: "Budget", at: 10, utteranceStarts: [9], now: now)
        notes.update(fromEditorText: "Budget\n\nHiring", at: 30, utteranceStarts: [28], now: now)
        let ids = notes.lines.map(\.id)
        notes.update(fromEditorText: "Budget\n\nHiring two people", at: 40, utteranceStarts: [39], now: now)
        XCTAssertEqual(notes.lines.map(\.id), ids)
        XCTAssertEqual(notes.lines.map(\.snappedOffsetSeconds), [9, 28])
        // A line put in between gets its own moment and moves nobody else's.
        notes.update(fromEditorText: "Budget\nRisks\nHiring two people", at: 50, utteranceStarts: [48], now: now)
        XCTAssertEqual(notes.plainText, "Budget\nRisks\nHiring two people")
        XCTAssertEqual(notes.lines.map(\.snappedOffsetSeconds), [9, 48, 28])
        XCTAssertEqual(notes.marks, [9, 28, 48])
        notes.update(fromEditorText: "Hiring two people", at: 60, utteranceStarts: [], now: now)
        XCTAssertEqual(notes.lines.map(\.id), [ids[1]])
    }

    func testAirPodsNextAndPrevious() {
        let lines = [30, 10, 10, 60].map {
            YapTimestampedNoteLine(text: "note", snappedOffsetSeconds: $0, createdAt: now)
        }
        func next(_ position: Double) -> Double? { YapTimestampedNoteEngine.nextMark(after: position, in: lines) }
        func previous(_ position: Double) -> Double? { YapTimestampedNoteEngine.previousMark(before: position, in: lines) }
        XCTAssertEqual(next(0), 10)
        XCTAssertEqual(next(10), 30)
        XCTAssertEqual(next(9.9), 30, "The player is at the mark it was sent to")
        XCTAssertNil(next(60))
        XCTAssertEqual(previous(35), 30, "More than 3 s in: start the current mark again")
        XCTAssertEqual(previous(33), 10, "Exactly 3 s in: the one before")
        XCTAssertEqual(previous(29.9), 10)
        XCTAssertEqual(previous(11), 10, "The first mark starts over")
        XCTAssertNil(previous(5))
        XCTAssertNil(YapTimestampedNoteEngine.nextMark(after: 0, in: []))
        XCTAssertNil(YapTimestampedNoteEngine.previousMark(before: 9, in: []))
    }

    func testNotesSurviveSaving() throws {
        var notes = YapTimestampedNoteEngine()
        notes.addLine("Ship Friday", at: 12, utteranceStarts: [11.25], now: now)
        let copy = try JSONDecoder().decode(YapTimestampedNoteEngine.self, from: JSONEncoder().encode(notes))
        XCTAssertEqual(copy, notes)
    }

    // MARK: - 6. Quote the Room

    private func quoteFile(_ name: String = "group") -> URL {
        directory(name).appendingPathComponent(YapQuoteTheRoomBuffer.fileName)
    }

    func testQuoteIsHandedOverOnce() {
        let app = YapQuoteTheRoomBuffer(directory: directory("group"))
        let keyboard = YapQuoteTheRoomBuffer(directory: directory("group"))
        XCTAssertTrue(app.mark(text: " We ship Friday. ", speaker: "Maya", isPrivacyLocked: false, now: now))
        XCTAssertTrue(keyboard.hasChip(now: after(59), isPrivacyLocked: false))
        let chip = keyboard.consumeChip(now: after(60), isPrivacyLocked: false)
        XCTAssertEqual(chip, YapQuoteChip(text: "We ship Friday.", speaker: "Maya", markedAt: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: quoteFile().path))
        XCTAssertNil(keyboard.consumeChip(now: after(60), isPrivacyLocked: false))
        XCTAssertNil(app.consumeChip(now: after(60), isPrivacyLocked: false))
    }

    func testExpiredQuoteIsDeletedWhoeverLooks() {
        let buffer = YapQuoteTheRoomBuffer(directory: directory("group"))
        for look in [
            { buffer.consumeChip(now: self.after(60.5), isPrivacyLocked: false) != nil },
            { buffer.hasChip(now: self.after(61), isPrivacyLocked: false) },
            { buffer.hasChip(now: self.after(-120), isPrivacyLocked: false) },
        ] {
            XCTAssertTrue(buffer.mark(text: "We ship Friday.", speaker: nil, isPrivacyLocked: false, now: now))
            XCTAssertFalse(look())
            XCTAssertFalse(FileManager.default.fileExists(atPath: quoteFile().path))
        }
    }

    func testPrivacyLockClearsTheQuoteForGood() {
        let buffer = YapQuoteTheRoomBuffer(directory: directory("group"))
        for look in [
            { buffer.consumeChip(now: self.now, isPrivacyLocked: true) != nil },
            { buffer.hasChip(now: self.now, isPrivacyLocked: true) },
            { buffer.mark(text: "Another", speaker: nil, isPrivacyLocked: true, now: self.now) },
        ] {
            XCTAssertTrue(buffer.mark(text: "We ship Friday.", speaker: nil, isPrivacyLocked: false, now: now))
            XCTAssertFalse(look())
            XCTAssertFalse(FileManager.default.fileExists(atPath: quoteFile().path))
            XCTAssertNil(buffer.consumeChip(now: now, isPrivacyLocked: false))
        }
    }

    func testALongerLifeInTheFileIsNotBelieved() {
        let chip = YapQuoteChip(text: "x", speaker: nil, markedAt: now, ttlSeconds: 86_400)
        XCTAssertTrue(chip.isFresh(at: after(60)))
        XCTAssertFalse(chip.isFresh(at: after(61)))
    }

    func testOnlyOneOfManyGetsTheQuote() {
        let directory = directory("group")
        let lock = NSLock()
        for _ in 0..<10 {
            XCTAssertTrue(YapQuoteTheRoomBuffer(directory: directory)
                .mark(text: "We ship Friday.", speaker: nil, isPrivacyLocked: false, now: now))
            var winners = 0
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                let chip = YapQuoteTheRoomBuffer(directory: directory).consumeChip(now: now, isPrivacyLocked: false)
                lock.lock()
                if chip != nil { winners += 1 }
                lock.unlock()
            }
            XCTAssertEqual(winners, 1)
        }
    }

    func testAnOversizedQuoteIsCutToItsLimit() throws {
        let buffer = YapQuoteTheRoomBuffer(directory: directory("group"))
        for text in [String(repeating: "word ", count: 200_000), String(repeating: "👩‍👩‍👧‍👦", count: 50_000)] {
            XCTAssertTrue(buffer.mark(text: text, speaker: text, isPrivacyLocked: false, now: now))
            let size = try XCTUnwrap(
                FileManager.default.attributesOfItem(atPath: quoteFile().path)[.size] as? Int
            )
            XCTAssertLessThanOrEqual(size, YapQuoteTheRoomBuffer.maxFileBytes)
            let chip = try XCTUnwrap(buffer.consumeChip(now: now, isPrivacyLocked: false))
            XCTAssertLessThanOrEqual(chip.text.utf8.count, YapQuoteChip.maxTextBytes)
            XCTAssertGreaterThan(chip.text.utf8.count, YapQuoteChip.maxTextBytes - 40)
            XCTAssertLessThanOrEqual(try XCTUnwrap(chip.speaker).utf8.count, YapQuoteChip.maxSpeakerBytes)
            // Only whole characters, and it says that there was more.
            XCTAssertTrue(chip.text.hasSuffix("…"))
            XCTAssertTrue(text.hasPrefix(chip.text.dropLast()))
        }

        let atTheLimit = String(repeating: "a", count: YapQuoteChip.maxTextBytes)
        XCTAssertTrue(buffer.mark(text: atTheLimit, speaker: nil, isPrivacyLocked: false, now: now))
        XCTAssertEqual(buffer.consumeChip(now: now, isPrivacyLocked: false)?.text, atTheLimit)

        // Every byte escaped still fits the file.
        let controls = "a" + String(repeating: "\u{1}", count: YapQuoteChip.maxTextBytes - 2) + "a"
        XCTAssertTrue(buffer.mark(text: controls, speaker: nil, isPrivacyLocked: false, now: now))
        XCTAssertEqual(buffer.consumeChip(now: now, isPrivacyLocked: false)?.text, controls)

        // One character that alone is over the limit leaves nothing, not even the last quote.
        XCTAssertTrue(buffer.mark(text: "We ship Friday.", speaker: nil, isPrivacyLocked: false, now: now))
        let accents = "a" + String(repeating: "\u{0301}", count: 100_000)
        XCTAssertFalse(buffer.mark(text: accents, speaker: nil, isPrivacyLocked: false, now: now))
        XCTAssertNil(buffer.consumeChip(now: now, isPrivacyLocked: false))
    }

    func testAnOversizedQuoteFileIsDeletedAndNotOffered() throws {
        let buffer = YapQuoteTheRoomBuffer(directory: directory("group"))
        try FileManager.default.createDirectory(at: directory("group"), withIntermediateDirectories: true)
        for count in [YapQuoteChip.maxTextBytes + 1, YapQuoteTheRoomBuffer.maxFileBytes * 4] {
            let chip = YapQuoteChip(text: String(repeating: "a", count: count), speaker: nil, markedAt: now)
            for look in [
                { buffer.hasChip(now: self.now, isPrivacyLocked: false) },
                { buffer.consumeChip(now: self.now, isPrivacyLocked: false) != nil },
            ] {
                try JSONEncoder().encode(chip).write(to: quoteFile())
                XCTAssertFalse(look())
                XCTAssertFalse(FileManager.default.fileExists(atPath: quoteFile().path))
            }
        }
    }

    /// Holds the file as another process would, runs `body` on another thread, and lets go
    /// once `meanwhile` is done.
    private func whileLocked(
        _ name: String, in folder: URL, _ body: @escaping () -> Void, meanwhile: () -> Void
    ) {
        let done = expectation(description: "body")
        XCTAssertNotNil(YapCompoundFile(directory: folder, name: name, maxBytes: 1).withLock { () -> Void in
            DispatchQueue.global(qos: .userInitiated).async {
                body()
                done.fulfill()
            }
            meanwhile()
        })
        wait(for: [done], timeout: 30)
    }

    func testClearWaitsForTheLock() {
        let folder = directory("group")
        let buffer = YapQuoteTheRoomBuffer(directory: folder)
        XCTAssertTrue(buffer.mark(text: "We ship Friday.", speaker: nil, isPrivacyLocked: false, now: now))
        whileLocked(YapQuoteTheRoomBuffer.fileName, in: folder, { buffer.clear() }) {
            usleep(100_000)
            XCTAssertTrue(FileManager.default.fileExists(atPath: self.quoteFile().path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: quoteFile().path))

        // It cannot be kept waiting for ever, and the words go even then.
        XCTAssertTrue(buffer.mark(text: "We ship Friday.", speaker: nil, isPrivacyLocked: false, now: now))
        _ = YapCompoundFile(directory: folder, name: YapQuoteTheRoomBuffer.fileName, maxBytes: 1).withLock { () -> Void in
            XCTAssertFalse(buffer.clear())
            XCTAssertFalse(FileManager.default.fileExists(atPath: self.quoteFile().path))
        }
    }

    func testPrivacyLockSwitchedOnWhileACallWaitsStillCounts() {
        final class Setting: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isOn: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let folder = directory("group")
        let buffer = YapQuoteTheRoomBuffer(directory: folder)
        let calls: [(Setting) -> Bool] = [
            { buffer.mark(text: "Another", speaker: nil, isPrivacyLocked: $0.isOn, now: self.now) },
            { buffer.hasChip(now: self.now, isPrivacyLocked: $0.isOn) },
            { buffer.consumeChip(now: self.now, isPrivacyLocked: $0.isOn) != nil },
        ]
        for call in calls {
            let privacy = Setting()
            XCTAssertTrue(buffer.mark(text: "We ship Friday.", speaker: nil, isPrivacyLocked: false, now: now))
            whileLocked(YapQuoteTheRoomBuffer.fileName, in: folder, { XCTAssertFalse(call(privacy)) }) {
                usleep(50_000)
                privacy.isOn = true
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: quoteFile().path))
        }
    }

    // MARK: - 7. Shared Posture

    func testALatePublishNeverReplacesANewerPosture() {
        let app = YapSharedPostureStore(directory: directory("group"))
        let other = YapSharedPostureStore(directory: directory("group"))
        XCTAssertTrue(app.publish(.walking, now: after(10)))
        for late in [9.9, 0, -3_600, -864_000] { XCTAssertFalse(other.publish(.flat, now: after(late))) }
        XCTAssertFalse(other.publish(.walking, now: after(9)))
        XCTAssertEqual(app.currentPosture(now: after(10)), .walking)
        XCTAssertEqual(app.currentPosture(now: after(25)), .walking)
        XCTAssertTrue(other.publish(.flat, now: after(10.1)))
        XCTAssertEqual(app.currentPosture(now: after(11)), .flat)
    }

    func testALatePublishDoesNotUndoAClear() {
        let app = YapSharedPostureStore(directory: directory("group"))
        let other = YapSharedPostureStore(directory: directory("group"))
        app.publish(.walking, now: now)
        XCTAssertTrue(app.clear(now: after(5)))
        for late in [5, 4.9, 0, -3_600] {
            XCTAssertFalse(other.publish(.walking, now: after(late)))
            XCTAssertEqual(app.currentPosture(now: after(5)), .held)
        }
        XCTAssertTrue(other.publish(.walking, now: after(5.1)))
        XCTAssertEqual(app.currentPosture(now: after(6)), .walking)

        // A clear that comes late clears what it finds, and nothing from before that returns.
        XCTAssertTrue(app.clear(now: after(2)))
        XCTAssertFalse(other.publish(.walking, now: after(5)))
        XCTAssertEqual(app.currentPosture(now: after(6)), .held)
    }

    func testTheNewestPostureStandsHoweverManyPublishAtOnce() {
        let folder = directory("group")
        for _ in 0..<5 {
            DispatchQueue.concurrentPerform(iterations: 16) { index in
                YapSharedPostureStore(directory: folder)
                    .publish(index == 15 ? .walking : .flat, now: after(Double(index) / 10))
            }
            XCTAssertEqual(YapSharedPostureStore(directory: folder).currentPosture(now: after(2)), .walking)
            XCTAssertTrue(YapSharedPostureStore(directory: folder).clear(now: after(-1)))
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func testPublishAndClearWaitForTheLock() {
        let folder = directory("group")
        let store = YapSharedPostureStore(directory: folder)
        whileLocked(YapSharedPostureStore.fileName, in: folder, { store.publish(.walking, now: self.now) }) {
            usleep(100_000)
            XCTAssertEqual(store.currentPosture(now: now), .held)
        }
        XCTAssertEqual(store.currentPosture(now: now), .walking)
        whileLocked(YapSharedPostureStore.fileName, in: folder, { store.clear(now: self.now) }) {
            usleep(100_000)
            XCTAssertEqual(store.currentPosture(now: now), .walking)
        }
        XCTAssertEqual(store.currentPosture(now: now), .held)
    }

    func testAClockSetBackDoesNotKeepPosturesOutForLong() throws {
        let store = YapSharedPostureStore(directory: directory("group"))
        XCTAssertTrue(store.publish(.flat, now: after(3_600)))
        XCTAssertFalse(store.publish(.walking, now: now))
        // The same file, saved longer ago than a posture lasts.
        let url = directory("group").appendingPathComponent(YapSharedPostureStore.fileName)
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        saved["uptime"] = ProcessInfo.processInfo.systemUptime - 16
        try JSONSerialization.data(withJSONObject: saved).write(to: url)
        XCTAssertTrue(store.publish(.walking, now: now))
        XCTAssertEqual(store.currentPosture(now: now), .walking)
    }

    func testWalkingRaisesHapticsAndPatienceUntilItExpires() {
        let app = YapSharedPostureStore(directory: directory("group"))
        let keyboard = YapSharedPostureStore(directory: directory("group"))
        XCTAssertEqual(keyboard.currentPosture(now: now), .held)
        XCTAssertTrue(app.publish(.walking, now: now))
        let walking = keyboard.currentPosture(now: after(15))
        XCTAssertEqual(walking, .walking)
        XCTAssertEqual(walking.hapticBoostMultiplier, 1.15)
        XCTAssertEqual(walking.dictationEndpointingMultiplier, 1.35)
        for stale in [keyboard.currentPosture(now: after(15.1)), keyboard.currentPosture(now: after(-60))] {
            XCTAssertEqual(stale, .held)
            XCTAssertEqual(stale.hapticBoostMultiplier, 1.0)
            XCTAssertEqual(stale.dictationEndpointingMultiplier, 1.0)
        }
        XCTAssertTrue(app.publish(.flat, now: after(1)))
        XCTAssertEqual(keyboard.currentPosture(now: after(1)), .flat)
        XCTAssertEqual(YapSharedPosture.flat.hapticBoostMultiplier, 1.0)
        XCTAssertTrue(app.clear())
        XCTAssertEqual(keyboard.currentPosture(now: after(1)), .held)
    }

    func testSamePostureIsRefreshedBeforeItExpires() {
        let store = YapSharedPostureStore(directory: directory("group"))
        for second in 0...40 { store.publish(.walking, now: after(Double(second))) }
        XCTAssertEqual(store.currentPosture(now: after(50)), .walking)
        XCTAssertEqual(store.currentPosture(now: after(56)), .held)
    }

    func testPostureThatCannotBeReadIsHeld() throws {
        let store = YapSharedPostureStore(directory: directory("group"))
        store.publish(.walking, now: now)
        let url = directory("group").appendingPathComponent(YapSharedPostureStore.fileName)
        try Data(#"{"signal":{"posture":"running","updatedAt":821692800,"ttlSeconds":15},"uptime":0}"#.utf8).write(to: url)
        XCTAssertEqual(store.currentPosture(now: now), .held)
        let greedy = YapSharedPostureSignal(posture: .walking, updatedAt: now, ttlSeconds: 9_999)
        XCTAssertEqual(greedy.hapticBoostMultiplier(at: after(15)), 1.15)
        XCTAssertEqual(greedy.dictationEndpointingMultiplier(at: after(16)), 1.0)
    }

    // MARK: - All Of Them

    func testPrintingNeverShowsWords() throws {
        let secret = "zebrafish"
        let values: [Any] = [
            try pair(secret, "Zed"),
            YapCorrectionSyncDelta(
                pairs: [try pair(secret, "Zed")], cursor: YapCorrectionSyncCursor(storeID: UUID(), revision: 1)
            ),
            intent(secret),
            YapTakeAlternative(text: secret, confidence: 0.4),
            YapTakeConfidenceToken(text: secret, confidence: 0.4),
            YapUnsureReleaseDecision.nearMissTell(tokenIndex: 0, runnerUp: secret),
            YapTimestampedNoteLine(text: secret, snappedOffsetSeconds: 1, createdAt: now),
            YapQuoteChip(text: secret, speaker: secret, markedAt: now),
        ]
        for value in values {
            XCTAssertFalse("\(value) \(String(reflecting: value))".contains(secret))
        }
        XCTAssertFalse("\(values)".contains(secret))
    }

    func testFilesAreProtectedUntilTheFirstUnlock() throws {
        let folder = directory("group")
        YapCrossDeviceCorrectionStore(directory: folder)
            .recordPick(heard: "broad", meant: "prod", guard: open, now: now)
        YapQuoteTheRoomBuffer(directory: folder)
            .mark(text: "We ship Friday.", speaker: nil, isPrivacyLocked: false, now: now)
        YapSharedPostureStore(directory: folder).publish(.walking, now: now)
        for name in [
            YapCrossDeviceCorrectionStore.fileName, YapQuoteTheRoomBuffer.fileName, YapSharedPostureStore.fileName,
        ] {
            let path = folder.appendingPathComponent(name).path
            let found = try FileManager.default.attributesOfItem(atPath: path)[.protectionKey] as? FileProtectionType
            try XCTSkipIf(found == nil, "this Mac's disk has no protection classes")
            XCTAssertEqual(found, .completeUntilFirstUserAuthentication, name)
        }
        // That is also a Mac's default class, so what the write asks for is checked as well.
        XCTAssertEqual(YapCompoundFile.protectionClass, 3)
    }

    // MARK: Links

    private func link(_ url: URL, to target: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
    }

    private func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    /// Everything the three stores do, in `folder`, none of which may work there.
    private func assertNothingWorks(in folder: URL, file: StaticString = #filePath, line: UInt = #line) {
        let quotes = YapQuoteTheRoomBuffer(directory: folder)
        XCTAssertFalse(quotes.hasChip(now: now, isPrivacyLocked: false), file: file, line: line)
        XCTAssertNil(quotes.consumeChip(now: now, isPrivacyLocked: false), file: file, line: line)
        XCTAssertFalse(quotes.mark(text: "Planted", speaker: nil, isPrivacyLocked: false, now: now), file: file, line: line)
        XCTAssertNil(quotes.consumeChip(now: now, isPrivacyLocked: true), file: file, line: line)
        XCTAssertFalse(quotes.clear(), file: file, line: line)

        let posture = YapSharedPostureStore(directory: folder)
        XCTAssertEqual(posture.currentPosture(now: now), .held, file: file, line: line)
        XCTAssertFalse(posture.publish(.flat, now: after(1)), file: file, line: line)
        XCTAssertFalse(posture.clear(now: after(1)), file: file, line: line)

        let store = YapCrossDeviceCorrectionStore(directory: folder)
        XCTAssertEqual(store.apply(to: "push to broad", guard: open), "push to broad", file: file, line: line)
        XCTAssertNil(store.recordPick(heard: "broad", meant: "prod", guard: open, now: now), file: file, line: line)
        XCTAssertNil(store.makeDelta(since: nil, isPrivacyLocked: false), file: file, line: line)
        XCTAssertFalse(store.forgetAll(now: now), file: file, line: line)
    }

    /// A folder with something in each store.
    private func filled(_ name: String) throws -> (folder: URL, contents: [String: Data]) {
        let folder = directory(name)
        XCTAssertTrue(YapQuoteTheRoomBuffer(directory: folder)
            .mark(text: "We ship Friday.", speaker: nil, isPrivacyLocked: false, now: now))
        XCTAssertTrue(YapSharedPostureStore(directory: folder).publish(.walking, now: now))
        let store = YapCrossDeviceCorrectionStore(directory: folder)
        for second in 0..<2 { store.recordPick(heard: "broad", meant: "prod", guard: open, now: after(Double(second))) }
        return (folder, try contents(of: folder))
    }

    private func contents(of folder: URL) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: names(in: folder).map {
            ($0, try Data(contentsOf: folder.appendingPathComponent($0)))
        })
    }

    func testALinkedFolderIsRefused() throws {
        let (real, before) = try filled("real")
        XCTAssertEqual(before.count, 6)
        let link = directory("link")
        try self.link(link, to: real)
        assertNothingWorks(in: link)
        XCTAssertEqual(try contents(of: real), before)

        // Further up, with the folder itself a real one, or not there yet.
        let inner = try filled("outer/inner")
        try self.link(directory("alias"), to: directory("outer"))
        assertNothingWorks(in: directory("alias/inner"))
        assertNothingWorks(in: directory("alias/new"))
        XCTAssertEqual(try contents(of: inner.folder), inner.contents)
        XCTAssertEqual(names(in: directory("outer")), ["inner"])
    }

    func testALinkedFolderThatLeadsNowhereIsRefused() throws {
        let nowhere = directory("nowhere")
        try link(directory("link"), to: nowhere)
        assertNothingWorks(in: directory("link"))
        assertNothingWorks(in: directory("link/inner"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nowhere.path))
        XCTAssertTrue(isLink(directory("link")))
    }

    func testALinkedFileIsNotFollowed() throws {
        let (real, before) = try filled("real")
        for isDangling in [false, true] {
            let folder = directory("group-\(isDangling)")
            func plant(_ name: String) throws -> URL {
                let url = folder.appendingPathComponent(name)
                try link(url, to: isDangling ? directory("nowhere") : real.appendingPathComponent(name))
                return url
            }

            // The quote: a link is deleted, and never what it leads to.
            let quotes = YapQuoteTheRoomBuffer(directory: folder)
            let uses: [(String, () -> Bool, Bool)] = [
                ("hasChip", { quotes.hasChip(now: self.now, isPrivacyLocked: false) }, false),
                ("consumeChip", { quotes.consumeChip(now: self.now, isPrivacyLocked: false) != nil }, false),
                ("mark", { quotes.mark(text: "New", speaker: nil, isPrivacyLocked: false, now: self.now) }, false),
                ("clear", { quotes.clear() }, true),
            ]
            for (name, use, expected) in uses {
                let url = try plant(YapQuoteTheRoomBuffer.fileName)
                XCTAssertEqual(use(), expected, name)
                if name == "hasChip" { try FileManager.default.removeItem(at: url) }
                XCTAssertFalse(isLink(url), name)
                XCTAssertEqual(try contents(of: real), before, name)
            }

            let postureURL = try plant(YapSharedPostureStore.fileName)
            let posture = YapSharedPostureStore(directory: folder)
            XCTAssertEqual(posture.currentPosture(now: now), .held)
            XCTAssertFalse(posture.publish(.flat, now: after(1)))
            XCTAssertFalse(posture.clear(now: after(1)))
            XCTAssertTrue(isLink(postureURL))

            let storeURL = try plant(YapCrossDeviceCorrectionStore.fileName)
            let store = YapCrossDeviceCorrectionStore(directory: folder)
            XCTAssertEqual(store.apply(to: "push to broad", guard: open), "push to broad")
            XCTAssertNil(store.recordPick(heard: "broad", meant: "prod", guard: open, now: now))
            XCTAssertNil(store.makeDelta(since: nil, isPrivacyLocked: false))
            XCTAssertFalse(store.forgetAll(now: now))
            XCTAssertTrue(isLink(storeURL))

            XCTAssertEqual(try contents(of: real), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory("nowhere").path))
        }
    }

    func testALinkedLockIsRefused() throws {
        for isDangling in [false, true] {
            let folder = directory("group-\(isDangling)")
            let target = directory("target-\(isDangling)")
            if !isDangling {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try Data("theirs".utf8).write(to: target)
            }
            for name in [
                YapQuoteTheRoomBuffer.fileName, YapSharedPostureStore.fileName, YapCrossDeviceCorrectionStore.fileName,
            ] {
                try link(folder.appendingPathComponent(name + ".lock"), to: target)
            }
            assertNothingWorks(in: folder)
            XCTAssertEqual(try? Data(contentsOf: target), isDangling ? nil : Data("theirs".utf8))
            XCTAssertFalse(names(in: folder).contains { !$0.hasSuffix(".lock") })
        }
    }

    func testALinkWhereAWriteIsPreparedIsNotWrittenThrough() throws {
        let folder = directory("group")
        let buffer = YapQuoteTheRoomBuffer(directory: folder)
        let prepared = folder.appendingPathComponent(YapQuoteTheRoomBuffer.fileName + ".tmp")
        let target = directory("target")
        for isDangling in [true, false] {
            if !isDangling { try Data("theirs".utf8).write(to: target) }
            try link(prepared, to: target)
            XCTAssertTrue(buffer.mark(text: "We ship Friday.", speaker: nil, isPrivacyLocked: false, now: now))
            XCTAssertFalse(isLink(prepared))
            XCTAssertFalse(isLink(quoteFile()))
            XCTAssertEqual(try? Data(contentsOf: target), isDangling ? nil : Data("theirs".utf8))
        }
        // What a write cut short left behind goes with the quote.
        try Data("We ship".utf8).write(to: prepared)
        XCTAssertTrue(buffer.clear())
        XCTAssertEqual(names(in: folder), [YapQuoteTheRoomBuffer.fileName + ".lock"])
    }
}
