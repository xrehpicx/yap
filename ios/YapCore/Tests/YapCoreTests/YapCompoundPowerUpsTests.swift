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

    // MARK: - 7. Shared Posture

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
        try Data(#"{"posture":"running","updatedAt":0,"ttlSeconds":15}"#.utf8).write(to: url)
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
        XCTAssertEqual(
            YapCompoundFile.writeOptions, [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }
}
