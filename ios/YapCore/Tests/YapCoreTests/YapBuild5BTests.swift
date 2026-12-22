import XCTest
@testable import YapCore

/// Build 5 Part B (0.1.84): learned corrections synced with the Mac, and Vibes.
final class YapBuild5BTests: XCTestCase {

    // MARK: - Helpers

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild5BTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = "com.yap.tests.build5b.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private final class MockTransport: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [YapHTTPRequest] = []
        private let responder: @Sendable (YapHTTPRequest) throws -> YapHTTPResponse

        init(responder: @escaping @Sendable (YapHTTPRequest) throws -> YapHTTPResponse) {
            self.responder = responder
        }

        var requests: [YapHTTPRequest] {
            lock.lock()
            defer { lock.unlock() }
            return seen
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            lock.lock()
            seen.append(request)
            lock.unlock()
            return try responder(request)
        }
    }

    private func utc() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func date(_ iso: String) -> Date {
        YapVibesDates.date(fromISO: iso)!
    }

    private func wire(
        id: String = "",
        _ heard: String,
        _ intended: String,
        kind: String? = "term",
        confidence: Double? = 0.9,
        before: [String]? = nil,
        after: [String]? = nil,
        at updatedAt: Double = 1_800_000_000,
        deleted: Bool = false
    ) -> YapSyncLearnedCorrection {
        YapSyncLearnedCorrection(
            id: id, heard: heard, intended: intended, kind: deleted ? nil : kind,
            confidence: deleted ? nil : confidence, count: deleted ? nil : 2,
            contextBefore: before, contextAfter: after, updatedAt: updatedAt, deleted: deleted
        )
    }

    // MARK: - Learned corrections on the wire

    func testLearnedCorrectionDecodesTheMacsEntryAndAnOlderStoredOne() throws {
        let mac = #"""
        [
          {"id":"5E1C0000-0000-4000-8000-000000000001","heard":"cloud","intended":"Claude","kind":"termFromWord",
           "confidence":0.5,"count":2,"contextBefore":["ask"],"contextAfter":["code"],
           "updatedAt":1800000000.0,"deleted":false},
          {"id":"5E1C0000-0000-4000-8000-000000000002","heard":"clawd","intended":"Claude",
           "updatedAt":1800000050.0,"deleted":true},
          {"heard":"x","intended":"y","kind":"somethingNew","confidence":"high","count":"two"}
        ]
        """#
        let entries = try JSONDecoder().decode([YapSyncLearnedCorrection].self, from: Data(mac.utf8))
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].kind, "termFromWord")
        XCTAssertEqual(entries[0].contextBefore, ["ask"])
        XCTAssertEqual(entries[0].contextAfter, ["code"])
        XCTAssertEqual(entries[0].count, 2)
        XCTAssertEqual(entries[0].updatedAt, 1_800_000_000)
        XCTAssertTrue(entries[1].deleted)
        XCTAssertNil(entries[1].kind)
        XCTAssertNil(entries[1].confidence)
        // A field of the wrong type costs that field only.
        XCTAssertNil(entries[2].confidence)
        XCTAssertNil(entries[2].count)
        XCTAssertEqual(entries[2].updatedAt, 0)

        // A removal goes out without kind, confidence or count, as the Mac sends one.
        let removal = try JSONEncoder().encode(entries[1])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: removal) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "heard", "intended", "updatedAt", "deleted"])

        // What Build 5A stored: no id, kind, count or context, and an ISO date.
        let stored = #"[{"heard":"broad","intended":"prod","confidence":0.9,"updatedAt":"2026-12-01T10:00:00Z","deleted":false}]"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let old = try decoder.decode([YapLearnedCorrection].self, from: Data(stored.utf8))
        XCTAssertEqual(old[0].id, "broad→prod")
        XCTAssertNil(old[0].kind)
        XCTAssertNil(old[0].syncID)
        XCTAssertFalse(old[0].forgottenHere)
        XCTAssertEqual(old[0].updatedAt, date("2026-12-01T10:00:00Z"))
        XCTAssertFalse(old[0].isContextual)
        XCTAssertEqual(old[0].applyConfidence, YapLearnedCorrection.autoApplyConfidence)

        // A kind from a newer Mac is treated as the most careful one.
        XCTAssertEqual(YapLearnedKind(wire: "somethingNew"), .confusion)
        XCTAssertNil(YapLearnedKind(wire: nil))
        XCTAssertEqual(YapLearnedKind.termFromWord.displayLabel, "Contextual")
        XCTAssertEqual(YapLearnedKind.confusion.displayLabel, "Contextual")
        XCTAssertEqual(YapLearnedKind.spelling.displayLabel, "Spelling")
        XCTAssertEqual(YapLearnedKind.term.displayLabel, "Term")
    }

    func testLearnedCorrectionRoundTripsEveryFieldThroughTheStore() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let correction = YapLearnedCorrection(
            heard: "cloud", intended: "Claude", confidence: 0.5,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            kind: .termFromWord, count: 2, contextBefore: ["ask"], contextAfter: ["code"],
            syncID: "5E1C0000-0000-4000-8000-000000000001"
        )
        store.saveLearnedCorrections([correction])
        XCTAssertEqual(store.loadLearnedCorrections(), [correction])
    }

    func testSyncPayloadAlwaysCarriesTheLearnedCorrectionsKeyAndTheResponseMayOmitIt() throws {
        let payload = YapSyncMerger.makePayload(
            deviceId: "dev", deviceName: "iPhone", since: 0, snapshot: YapSyncSnapshot()
        )
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        // An empty list tells the Mac this build syncs corrections.
        XCTAssertEqual((body["learnedCorrections"] as? [Any])?.count, 0)

        let none = try JSONDecoder().decode(
            YapSyncResponse.self, from: Data(#"{"serverTime":5,"macName":"Mac"}"#.utf8)
        )
        XCTAssertNil(none.learnedCorrections)
        let empty = try JSONDecoder().decode(
            YapSyncResponse.self, from: Data(#"{"serverTime":5,"macName":"Mac","learnedCorrections":[]}"#.utf8)
        )
        XCTAssertEqual(empty.learnedCorrections, [])
        // One entry that is not an object is dropped on its own.
        let mixed = try JSONDecoder().decode(
            YapSyncResponse.self,
            from: Data(#"{"serverTime":5,"macName":"Mac","learnedCorrections":[7,{"id":"a","heard":"h","intended":"i","updatedAt":1}]}"#.utf8)
        )
        XCTAssertEqual(mixed.learnedCorrections?.map(\.id), ["a"])

        // A Mac that does not sync corrections leaves the local list alone.
        let local = [YapLearnedCorrection(heard: "broad", intended: "prod")]
        let merged = YapSyncMerger.merge(local: YapSyncSnapshot(learned: local), remote: none)
        XCTAssertEqual(merged.learned, local)
    }

    // MARK: - Last write wins, tombstones

    func testLearnedCorrectionsMergeLastWriterWinsByUpdatedAt() {
        let local = [
            YapLearnedCorrection(
                heard: "broad", intended: "prod", confidence: 0.6, updatedAt: Date(timeIntervalSince1970: 200),
                kind: .confusion, syncID: "id-1"
            ),
            YapLearnedCorrection(
                heard: "tale", intended: "tail", confidence: 0.6, updatedAt: Date(timeIntervalSince1970: 200),
                kind: .confusion, syncID: "id-2"
            ),
        ]
        let merged = YapLearnedCorrections.merge(local: local, remote: [
            wire(id: "id-1", "broad", "prod", kind: "confusion", confidence: 0.9, at: 300),
            wire(id: "id-2", "tale", "tail", kind: "confusion", confidence: 0.1, at: 100),
            wire(id: "id-3", "clawd", "Claude", kind: "term", confidence: 0.8, at: 150),
        ])
        XCTAssertEqual(merged.count, 3)
        // Newer on the Mac: taken.
        XCTAssertEqual(merged[0].confidence, 0.9)
        XCTAssertEqual(merged[0].updatedAt, Date(timeIntervalSince1970: 300))
        // Older on the Mac: the local one stays.
        XCTAssertEqual(merged[1].confidence, 0.6)
        // New from the Mac.
        XCTAssertEqual(merged[2].id, "clawd→Claude")
        XCTAssertEqual(merged[2].kind, .term)
        XCTAssertEqual(merged[2].syncID, "id-3")

        // The same response again changes nothing.
        let again = YapLearnedCorrections.merge(local: merged, remote: [
            wire(id: "id-1", "broad", "prod", kind: "confusion", confidence: 0.9, at: 300),
            wire(id: "id-2", "tale", "tail", kind: "confusion", confidence: 0.1, at: 100),
            wire(id: "id-3", "clawd", "Claude", kind: "term", confidence: 0.8, at: 150),
        ])
        XCTAssertEqual(again, merged)

        // The Mac's confidence moves without a new stamp, so an entry of the same age is taken.
        let moved = YapLearnedCorrections.merge(local: merged, remote: [
            wire(id: "id-3", "clawd", "Claude", kind: "term", confidence: 0.95, at: 150),
        ])
        XCTAssertEqual(moved[2].confidence, 0.95)

        // The same identifier twice in one response: the newer counts, whatever the order.
        let twice = YapLearnedCorrections.merge(local: [], remote: [
            wire(id: "id-9", "kube", "Kube", kind: "spelling", confidence: 0.9, at: 500),
            wire(id: "id-9", "kube", "Kube", kind: "spelling", confidence: 0.2, at: 400),
        ])
        XCTAssertEqual(twice.map(\.confidence), [0.9])
    }

    func testADeletionFromTheMacLeavesATombstoneThatDoesNotResurrect() {
        let local = [
            YapLearnedCorrection(
                heard: "clawd", intended: "Claude", confidence: 0.9, updatedAt: Date(timeIntervalSince1970: 100),
                kind: .term, syncID: "id-1"
            ),
        ]
        let merged = YapLearnedCorrections.merge(local: local, remote: [
            wire(id: "id-1", "clawd", "Claude", at: 200, deleted: true),
            // Removed on the Mac before this iPhone ever had it.
            wire(id: "id-2", "kube", "Kube", at: 200, deleted: true),
        ])
        XCTAssertEqual(merged.count, 2)
        XCTAssertTrue(merged.allSatisfy(\.deleted))
        XCTAssertTrue(merged.allSatisfy { !$0.isUsable })
        // A tombstone that came from the Mac is never sent back: that would mute it there.
        XCTAssertTrue(merged.allSatisfy { !$0.forgottenHere })
        XCTAssertTrue(YapLearnedCorrections.outbound(merged).isEmpty)
        XCTAssertEqual(YapLearnedCorrections.apply(merged, to: "Ask clawd about kube.").text, "Ask clawd about kube.")

        // An older live copy from the Mac does not bring either back.
        let stale = YapLearnedCorrections.merge(local: merged, remote: [
            wire(id: "id-1", "clawd", "Claude", kind: "term", confidence: 0.9, at: 150),
            wire(id: "id-2", "kube", "Kube", kind: "spelling", confidence: 0.9, at: 200),
        ])
        XCTAssertTrue(stale.allSatisfy(\.deleted))

        // The user adding it back on the Mac later does.
        let back = YapLearnedCorrections.merge(local: merged, remote: [
            wire(id: "id-1", "clawd", "Claude", kind: "term", confidence: 0.9, at: 900),
        ])
        XCTAssertFalse(back[0].deleted)
        XCTAssertTrue(back[1].deleted)

        // An older deletion does not remove a newer local entry.
        let newer = [
            YapLearnedCorrection(
                heard: "clawd", intended: "Claude", updatedAt: Date(timeIntervalSince1970: 500), kind: .term, syncID: "id-1"
            ),
        ]
        let kept = YapLearnedCorrections.merge(local: newer, remote: [wire(id: "id-1", "clawd", "Claude", at: 400, deleted: true)])
        XCTAssertFalse(kept[0].deleted)
    }

    func testOnlyAForgetOnThisIPhoneSendsDeletedTrue() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        store.saveLearnedCorrections(YapLearnedCorrections.merge(local: [], remote: [
            wire(id: "id-1", "clawd", "Claude", kind: "term", confidence: 0.9, at: 1_800_000_000),
            wire(id: "id-2", "super base", "Supabase", kind: "spelling", confidence: 0.9, at: 1_800_000_000),
        ]))
        // Nothing the Mac sent is sent back.
        XCTAssertTrue(YapLearnedCorrections.outbound(store.loadLearnedCorrections()).isEmpty)
        XCTAssertEqual(store.loadActiveLearnedCorrections().count, 2)

        // The iPhone's clock is behind the Mac's: the removal is still the newer of the two.
        XCTAssertTrue(store.forgetLearnedCorrection(id: "clawd→Claude", now: Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertFalse(store.forgetLearnedCorrection(id: "clawd→Claude"))
        XCTAssertFalse(store.forgetLearnedCorrection(id: "nothing→here"))
        XCTAssertEqual(store.loadActiveLearnedCorrections().map(\.id), ["super base→Supabase"])

        let payload = YapSyncMerger.makePayload(
            deviceId: "dev", deviceName: "iPhone", since: 0,
            snapshot: YapSyncSnapshot(learned: store.loadLearnedCorrections())
        )
        let sent = try XCTUnwrap(payload.learnedCorrections)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].id, "id-1")
        XCTAssertTrue(sent[0].deleted)
        XCTAssertEqual(sent[0].updatedAt, 1_800_000_001)
        XCTAssertNil(sent[0].kind)
        XCTAssertNil(sent[0].confidence)

        // The Mac still lists it as live from before the removal reached it: it stays forgotten.
        let early = YapLearnedCorrections.merge(local: store.loadLearnedCorrections(), remote: [
            wire(id: "id-1", "clawd", "Claude", kind: "term", confidence: 0.9, at: 1_800_000_000),
        ])
        XCTAssertTrue(early.first { $0.syncID == "id-1" }?.deleted ?? false)
        XCTAssertEqual(YapLearnedCorrections.outbound(early).count, 1)

        // The Mac confirms the removal: there is nothing left to send.
        let confirmed = YapLearnedCorrections.merge(local: store.loadLearnedCorrections(), remote: [
            wire(id: "id-1", "clawd", "Claude", at: 1_800_000_001, deleted: true),
        ])
        XCTAssertTrue(confirmed.first { $0.syncID == "id-1" }?.deleted ?? false)
        XCTAssertTrue(YapLearnedCorrections.outbound(confirmed).isEmpty)
    }

    func testACorrectionOnlyThisIPhoneHasGoesOutUnderTheIdTheMacWouldDerive() {
        let own = YapLearnedCorrection(heard: "Broad", intended: "prod", confidence: 0.9, kind: .confusion)
        let sent = YapLearnedCorrections.outbound([own])
        XCTAssertEqual(sent.count, 1)
        XCTAssertFalse(sent[0].deleted)
        XCTAssertEqual(sent[0].id, YapLearnedCorrection.stableSyncID(forKey: "broad→prod"))
        XCTAssertNotNil(UUID(uuidString: sent[0].id))
        // The same pair, the same identifier, every time and on every device.
        XCTAssertEqual(
            YapLearnedCorrection.stableSyncID(forKey: "broad→prod"),
            YapLearnedCorrection.stableSyncID(forKey: "broad→prod")
        )
        XCTAssertNotEqual(
            YapLearnedCorrection.stableSyncID(forKey: "broad→prod"),
            YapLearnedCorrection.stableSyncID(forKey: "broad→prom")
        )
        // The Mac answers under that identifier and the two become one entry.
        let merged = YapLearnedCorrections.merge(local: [own], remote: [
            wire(id: sent[0].id, "broad", "prod", kind: "confusion", confidence: 0.7, at: 4_000_000_000),
        ])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].syncID, sent[0].id)
        XCTAssertTrue(YapLearnedCorrections.outbound(merged).isEmpty)
    }

    // MARK: - Kinds

    func testASpellingThatOnlyChangesCapitalsIsApplied() {
        let learned = [YapLearnedCorrection(heard: "github", intended: "GitHub", confidence: 0.9, kind: .spelling)]
        let outcome = YapLearnedCorrections.apply(learned, to: "Push it to github. Github is up, GitHub said so.")
        XCTAssertEqual(outcome.text, "Push it to GitHub. GitHub is up, GitHub said so.")
        // The one already written that way is not counted as a correction.
        XCTAssertEqual(outcome.appliedCount, 2)
        XCTAssertFalse(YapLearnedCorrection(heard: "same", intended: "same").isUsable)
    }

    func testSpellingAndTermCorrectionsApplyEverywhere() {
        let learned = [
            YapLearnedCorrection(heard: "super base", intended: "Supabase", confidence: 0.6, kind: .spelling),
            YapLearnedCorrection(heard: "clawd", intended: "Claude", confidence: 0.75, kind: .term),
        ]
        let outcome = YapLearnedCorrections.apply(learned, to: "Move super base behind clawd. The weather is nice.")
        XCTAssertEqual(outcome.text, "Move Supabase behind Claude. The weather is nice.")
        XCTAssertEqual(outcome.appliedCount, 2)
        XCTAssertTrue(outcome.hints.isEmpty)

        // One the Mac is still gathering sightings for is only a hint.
        let pending = [YapLearnedCorrection(heard: "clawd", intended: "Claude", confidence: 0.4, kind: .term)]
        let waiting = YapLearnedCorrections.apply(pending, to: "Ask clawd to review it.")
        XCTAssertEqual(waiting.text, "Ask clawd to review it.")
        XCTAssertEqual(waiting.hints, [YapLearnedHint(heard: "clawd", intended: "Claude")])
    }

    func testContextualCorrectionsOnlyApplyWhereTheContextMatches() {
        let cloud = YapLearnedCorrection(
            heard: "cloud", intended: "Claude", confidence: 0.9, kind: .termFromWord,
            contextBefore: ["ask"], contextAfter: ["code"]
        )
        // Seen after "ask": applied.
        XCTAssertEqual(
            YapLearnedCorrections.apply([cloud], to: "Can you ask cloud to review the PR?").text,
            "Can you ask Claude to review the PR?"
        )
        // Seen before "code": applied.
        XCTAssertEqual(
            YapLearnedCorrections.apply([cloud], to: "Open cloud code and run the tests.").text,
            "Open Claude code and run the tests."
        )
        // A stop-word in between does not hide the context word.
        XCTAssertEqual(
            YapLearnedCorrections.apply([cloud], to: "I will ask the cloud about it.").text,
            "I will ask the Claude about it."
        )

        // The weather: left alone, and not even hinted. An everyday word is only ever turned
        // into a name by its context, never by a nudge to the language model.
        let weather = YapLearnedCorrections.apply([cloud], to: "There is a dark cloud over the hills today.")
        XCTAssertEqual(weather.text, "There is a dark cloud over the hills today.")
        XCTAssertEqual(weather.appliedCount, 0)
        XCTAssertTrue(weather.hints.isEmpty)

        // Each occurrence is decided on its own.
        let both = YapLearnedCorrections.apply([cloud], to: "Ask cloud whether that cloud means rain.")
        XCTAssertEqual(both.text, "Ask Claude whether that cloud means rain.")
        XCTAssertEqual(both.appliedCount, 1)
        XCTAssertTrue(both.hints.isEmpty)

        // Two everyday words that sound alike: applied in context, a contextual hint out of it.
        let broad = YapLearnedCorrection(
            heard: "broad", intended: "prod", confidence: 0.78, kind: .confusion,
            contextBefore: ["deploy", "push"], contextAfter: ["today"]
        )
        XCTAssertEqual(
            YapLearnedCorrections.apply([broad], to: "Please deploy it to broad after lunch.").text,
            "Please deploy it to prod after lunch."
        )
        let elsewhere = YapLearnedCorrections.apply([broad], to: "That is a broad statement to make.")
        XCTAssertEqual(elsewhere.text, "That is a broad statement to make.")
        XCTAssertEqual(
            elsewhere.hints, [YapLearnedHint(heard: "broad", intended: "prod", context: ["deploy", "push", "today"])]
        )

        // Too far away to count as context.
        let far = YapLearnedCorrections.apply(
            [cloud], to: "Ask me about the big grey rain bearing cloud tomorrow."
        )
        XCTAssertEqual(far.appliedCount, 0)

        // Without any context words a contextual correction is never applied outright.
        let bare = YapLearnedCorrection(heard: "broad", intended: "prod", confidence: 0.99, kind: .confusion)
        let outcome = YapLearnedCorrections.apply([bare], to: "Ship it to broad now.")
        XCTAssertEqual(outcome.text, "Ship it to broad now.")
        XCTAssertEqual(outcome.hints, [YapLearnedHint(heard: "broad", intended: "prod")])

        // A stop-word only changes between both of the neighbours it was fixed between.
        let org = YapLearnedCorrection(
            heard: "or", intended: "org", confidence: 0.9, kind: .termFromWord,
            contextBefore: ["yap"], contextAfter: ["chart"]
        )
        XCTAssertEqual(YapLearnedCorrections.apply([org], to: "Open the yap or chart.").text, "Open the yap org chart.")
        let oneSide = YapLearnedCorrections.apply([org], to: "Is it yap or something else?")
        XCTAssertEqual(oneSide.text, "Is it yap or something else?")
        XCTAssertEqual(oneSide.appliedCount, 0)
    }

    func testContextualCorrectionsReachStageFiveAsContextualHints() async {
        let cloud = YapLearnedCorrection(
            heard: "cloud", intended: "Claude", confidence: 0.9, kind: .termFromWord,
            contextBefore: ["ask"], contextAfter: ["code"]
        )
        let broad = YapLearnedCorrection(
            heard: "broad", intended: "prod", confidence: 0.78, kind: .confusion,
            contextBefore: ["deploy", "push"], contextAfter: ["today"]
        )
        let options = YapDictationOptions(learned: [cloud, broad])
        let seen = SystemPrompts()

        // "cloud" with no context: Stage 4 leaves it, and Stage 5 hears nothing about it.
        // If the model turns it into "Claude" anyway, the validator throws the polish away.
        let weather = await YapDictationPipeline.run(
            "there is a dark cloud over the hills this morning",
            options: options,
            stages: YapDictationStages(rewrite: { request in
                seen.add(request.system)
                return .text("There is a dark Claude over the hills this morning.")
            })
        )
        XCTAssertEqual(weather.text, "There is a dark cloud over the hills this morning.")
        XCTAssertEqual(weather.learnedApplied, 0)
        XCTAssertEqual(weather.hintCount, 0)
        XCTAssertNotEqual(weather.rewrite, .accepted)
        XCTAssertFalse(seen.items.last?.contains("often says") ?? true)

        // "broad" with no context: Stage 5 is told what it is usually near, and may swap it.
        let hinted = await YapDictationPipeline.run(
            "can you send the fix over to broad before the demo",
            options: options,
            stages: YapDictationStages(rewrite: { request in
                seen.add(request.system)
                return .text("Can you send the fix over to prod before the demo?")
            })
        )
        XCTAssertEqual(hinted.learnedApplied, 0)
        XCTAssertEqual(hinted.hintCount, 1)
        XCTAssertEqual(hinted.rewrite, .accepted)
        XCTAssertEqual(hinted.text, "Can you send the fix over to prod before the demo?")
        let prompt = seen.items.last ?? ""
        XCTAssertTrue(prompt.contains(
            "often says “broad” when they mean “prod”, usually near words like “deploy”, “push”, “today”"
        ))
        XCTAssertTrue(prompt.contains("use prod only if it fits the sentence"))
        XCTAssertFalse(prompt.contains("Claude"))

        // The context is there: Stage 4 applies it and Stage 5 gets no hint about it.
        let asked = await YapDictationPipeline.run(
            "can you ask cloud to review the pull request",
            options: options,
            stages: YapDictationStages(rewrite: { request in
                seen.add(request.system)
                return .text("Can you ask Claude to review the pull request?")
            })
        )
        XCTAssertEqual(asked.learnedApplied, 1)
        XCTAssertEqual(asked.hintCount, 0)
        XCTAssertTrue(asked.text.contains("Claude"))
        XCTAssertFalse(seen.items.last?.contains("often says") ?? true)

        // A hint without context reads as it did before.
        let plain = YapDictationRewriter.makeRequest(
            "can you push the fix to broad before the demo",
            hints: [YapLearnedHint(heard: "broad", intended: "prod")]
        )
        XCTAssertTrue(plain?.system.contains("often says “broad” when they mean “prod”; use prod only") ?? false)
    }

    // MARK: - Vibes on the wire

    private static let vibesFixture = #"""
    {
      "version": 1,
      "generatedAt": "2027-01-15T08:00:00Z",
      "macName": "Raj’s MacBook Pro",
      "timeZone": "Asia/Kolkata",
      "ambientLocked": false,
      "isPartial": true,
      "persona": {
        "title": "Rapid-Fire Builder",
        "summary": "Crisp bursts with zero panic.",
        "generatedAt": "2027-01-14T20:00:00Z",
        "caption": "Fast, calm, precise",
        "palette": {
          "dominant": { "hex": "#3366CC", "r": 0.2, "g": 0.4, "b": 0.8 },
          "secondary": { "hex": "#112244", "r": 0.0667, "g": 0.1333, "b": 0.2667 },
          "accent": { "hex": "#FFCC66", "r": 1.0, "g": 0.8, "b": 0.4 }
        },
        "artworkId": "0123456789abcdef0123456789abcdef",
        "artworkEtag": "fedcba9876543210fedcba9876543210"
      },
      "days": [
        {
          "date": "2027-01-15",
          "title": "Friday, Jan 15",
          "caption": "A bright, quick morning",
          "dominantMood": "happy", "dominantMoodLabel": "Upbeat", "chillScore": 73,
          "moods": [
            { "mood": "happy", "label": "Upbeat", "count": 4, "fraction": 0.952 },
            { "mood": "neutral", "label": "Calm", "count": 1, "fraction": 0.048 }
          ],
          "conversationMoods": [ { "mood": "happy", "label": "Upbeat", "count": 3, "fraction": 1.0 } ],
          "topSounds": [ { "label": "Laughter", "category": "reaction", "count": 2 } ],
          "speakingMinutes": 0.6, "listeningMinutes": 0.4,
          "turnCount": 5, "dictationCount": 4, "meetingCount": 1, "ambientCount": 0,
          "lockedCount": 0, "wordCount": 49,
          "archetype": { "title": "Upbeat Catalyst", "summary": "Warm, high-momentum energy." },
          "palette": {
            "dominant": { "hex": "#CC3366", "r": 0.8, "g": 0.2, "b": 0.4 },
            "secondary": { "hex": "#331122", "r": 0.2, "g": 0.0667, "b": 0.1333 },
            "accent": { "hex": "#FFAACC", "r": 1.0, "g": 0.6667, "b": 0.8 }
          },
          "artworkId": "11111111111111111111111111111111",
          "artworkEtag": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "artworkSource": "home"
        },
        {
          "date": "2027-01-14",
          "title": "Thursday, Jan 14",
          "moods": [], "conversationMoods": [], "topSounds": [],
          "speakingMinutes": 0, "listeningMinutes": 0,
          "turnCount": 0, "dictationCount": 0, "meetingCount": 0, "ambientCount": 1,
          "lockedCount": 1, "wordCount": 0
        }
      ],
      "meetings": [
        {
          "id": "m-1", "title": "Sprint planning",
          "createdAt": "2027-01-15T07:00:00Z",
          "date": "2027-01-15",
          "durationSeconds": 50, "isAmbient": false, "isLocked": false,
          "dominantMood": "happy", "dominantMoodLabel": "Upbeat", "chillScore": 61,
          "moods": [ { "mood": "happy", "label": "Upbeat", "count": 3, "fraction": 1.0 } ],
          "moodTimeline": [ { "t": 0, "mood": "happy" }, { "t": 20.5, "mood": "neutral" } ],
          "sounds": [ { "label": "Laughter", "category": "reaction", "count": 2 } ],
          "speakerCount": 2, "turnCount": 5, "wordCount": 26,
          "speakingSeconds": 16, "listeningSeconds": 24,
          "summary": "Agreed the sprint scope.",
          "highlights": [ "Ship the keyboard first." ],
          "caption": "Quick and bright",
          "palette": {
            "dominant": { "hex": "#22AA88", "r": 0.1333, "g": 0.6667, "b": 0.5333 },
            "secondary": { "hex": "#114433", "r": 0.0667, "g": 0.2667, "b": 0.2 },
            "accent": { "hex": "#AAFFEE", "r": 0.6667, "g": 1.0, "b": 0.9333 }
          },
          "artworkId": "22222222222222222222222222222222",
          "artworkEtag": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        },
        {
          "id": "m-2", "title": "Locked moment",
          "createdAt": "2027-01-14T18:30:00Z",
          "date": "2027-01-14",
          "durationSeconds": 120, "isAmbient": true, "isLocked": true,
          "moods": [], "moodTimeline": [], "sounds": [],
          "speakerCount": 0, "turnCount": 0, "wordCount": 0,
          "speakingSeconds": 0, "listeningSeconds": 0,
          "highlights": []
        }
      ],
      "trends": {
        "last7Days": {
          "days": 7, "activeDays": 2,
          "chillScore": 78, "chillChange": -3,
          "dominantMood": "happy", "dominantMoodLabel": "Upbeat",
          "moods": [ { "mood": "happy", "label": "Upbeat", "count": 5, "fraction": 0.7 },
                     { "mood": "neutral", "label": "Calm", "count": 2, "fraction": 0.3 } ],
          "topSounds": [ { "label": "Laughter", "category": "reaction", "count": 2 } ],
          "speakingMinutes": 0.8, "listeningMinutes": 0.5,
          "turnCount": 7, "dictationCount": 4, "meetingCount": 1, "ambientCount": 1, "wordCount": 60,
          "archetype": { "title": "Upbeat Catalyst", "summary": "You lift every call." }
        },
        "last30Days": {
          "days": 30, "activeDays": 2, "chillScore": 78,
          "dominantMood": "happy", "dominantMoodLabel": "Upbeat",
          "moods": [], "topSounds": [],
          "speakingMinutes": 0.8, "listeningMinutes": 0.5,
          "turnCount": 7, "dictationCount": 4, "meetingCount": 1, "ambientCount": 1, "wordCount": 60
        },
        "daily": [
          { "date": "2027-01-13", "sampleCount": 0, "speakingMinutes": 0 },
          { "date": "2027-01-14", "sampleCount": 0, "speakingMinutes": 0 },
          { "date": "2027-01-15", "sampleCount": 5, "speakingMinutes": 0.6, "chillScore": 73, "dominantMood": "happy" }
        ]
      }
    }
    """#

    private func fixture() throws -> YapVibesSnapshot {
        try JSONDecoder().decode(YapVibesSnapshot.self, from: Data(Self.vibesFixture.utf8))
    }

    func testVibesManifestDecodesEveryPart() throws {
        let vibes = try fixture()
        XCTAssertEqual(vibes.version, 1)
        XCTAssertEqual(vibes.macName, "Raj’s MacBook Pro")
        XCTAssertEqual(vibes.timeZone, "Asia/Kolkata")
        XCTAssertFalse(vibes.ambientLocked)
        XCTAssertTrue(vibes.isPartial)
        XCTAssertTrue(vibes.hasMacData)
        XCTAssertEqual(vibes.generatedDate, date("2027-01-15T08:00:00Z"))

        let persona = try XCTUnwrap(vibes.persona)
        XCTAssertEqual(persona.title, "Rapid-Fire Builder")
        XCTAssertEqual(persona.caption, "Fast, calm, precise")
        XCTAssertEqual(persona.palette?.dominant.hex, "#3366CC")
        XCTAssertEqual(persona.palette?.dominant.b, 0.8)
        XCTAssertEqual(persona.palette?.accent.hex, "#FFCC66")
        XCTAssertEqual(persona.artworkId, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(persona.artworkEtag, "fedcba9876543210fedcba9876543210")

        XCTAssertEqual(vibes.days.count, 2)
        let day = vibes.days[0]
        XCTAssertEqual(day.date, "2027-01-15")
        XCTAssertEqual(day.title, "Friday, Jan 15")
        XCTAssertEqual(day.vibeMood, .happy)
        XCTAssertEqual(day.dominantMoodLabel, "Upbeat")
        XCTAssertEqual(day.chillScore, 73)
        XCTAssertEqual(day.moods.map(\.mood), ["happy", "neutral"])
        XCTAssertEqual(day.moods[0].fraction, 0.952)
        XCTAssertEqual(day.conversationMoods.count, 1)
        XCTAssertEqual(day.topSounds, [YapVibesSoundTag(label: "Laughter", category: "reaction", count: 2)])
        XCTAssertEqual(day.speakingMinutes, 0.6)
        XCTAssertEqual(day.listeningMinutes, 0.4)
        XCTAssertEqual([day.turnCount, day.dictationCount, day.meetingCount, day.ambientCount, day.wordCount], [5, 4, 1, 0, 49])
        XCTAssertEqual(day.archetype?.title, "Upbeat Catalyst")
        XCTAssertEqual(day.palette?.secondary.hex, "#331122")
        XCTAssertEqual(day.artworkId, "11111111111111111111111111111111")
        XCTAssertEqual(day.artworkEtag, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        XCTAssertEqual(day.artworkSource, "home")
        // A day with only a locked moment in it.
        XCTAssertEqual(vibes.days[1].lockedCount, 1)
        XCTAssertNil(vibes.days[1].chillScore)
        XCTAssertNil(vibes.days[1].artworkId)

        XCTAssertEqual(vibes.meetings.count, 2)
        let meeting = vibes.meetings[0]
        XCTAssertEqual(meeting.title, "Sprint planning")
        XCTAssertEqual(meeting.createdDate, date("2027-01-15T07:00:00Z"))
        XCTAssertEqual(meeting.durationSeconds, 50)
        XCTAssertEqual(meeting.moodTimeline, [
            YapVibesMoodSample(t: 0, mood: "happy"), YapVibesMoodSample(t: 20.5, mood: "neutral"),
        ])
        XCTAssertEqual(meeting.sounds.first?.label, "Laughter")
        XCTAssertEqual([meeting.speakerCount, meeting.turnCount, meeting.wordCount], [2, 5, 26])
        XCTAssertEqual(meeting.speakingSeconds, 16)
        XCTAssertEqual(meeting.listeningSeconds, 24)
        XCTAssertEqual(meeting.summary, "Agreed the sprint scope.")
        XCTAssertEqual(meeting.highlights, ["Ship the keyboard first."])
        XCTAssertEqual(meeting.artworkId, "22222222222222222222222222222222")
        XCTAssertEqual(vibes.meetings(onDay: "2027-01-15").map(\.id), ["m-1"])

        let locked = vibes.meetings[1]
        XCTAssertTrue(locked.isLocked)
        XCTAssertTrue(locked.isAmbient)
        XCTAssertEqual(locked.title, YapVibesMeeting.lockedTitle)
        XCTAssertNil(locked.summary)
        XCTAssertNil(locked.artworkId)
        XCTAssertNil(locked.palette)

        let week = vibes.trends.last7Days
        XCTAssertEqual(week.days, 7)
        XCTAssertEqual(week.activeDays, 2)
        XCTAssertEqual(week.chillScore, 78)
        XCTAssertEqual(week.chillChange, -3)
        XCTAssertEqual(week.vibeMood, .happy)
        XCTAssertEqual(week.archetype?.title, "Upbeat Catalyst")
        XCTAssertEqual(week.topSounds.count, 1)
        XCTAssertEqual(vibes.trends.last30Days.days, 30)
        XCTAssertNil(vibes.trends.last30Days.chillChange)
        XCTAssertEqual(vibes.trends.daily.count, 3)
        XCTAssertNil(vibes.trends.daily[0].chillScore)
        XCTAssertEqual(vibes.trends.daily[2].chillScore, 73)
        XCTAssertEqual(vibes.trends.daily[2].vibeMood, .happy)
        XCTAssertEqual(vibes.trends.daily[2].sampleCount, 5)

        // Persona first, then days, then unlocked meetings, each id once.
        XCTAssertEqual(vibes.artworkToPrefetch().map(\.id), [
            "0123456789abcdef0123456789abcdef",
            "11111111111111111111111111111111",
            "22222222222222222222222222222222",
        ])
        XCTAssertEqual(vibes.artworkToPrefetch().first?.etag, "fedcba9876543210fedcba9876543210")

        // The store keeps it between launches.
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        XCTAssertNil(store.loadVibesSnapshot())
        store.saveVibesSnapshot(vibes)
        XCTAssertEqual(store.loadVibesSnapshot(), vibes)
        store.clearVibesSnapshot()
        XCTAssertNil(store.loadVibesSnapshot())
    }

    func testVibesDecodingForgivesWhatItDoesNotKnow() throws {
        let sparse = #"""
        {
          "generatedAt": "2027-01-15T08:00:00Z",
          "futureField": { "anything": [1, 2, 3] },
          "persona": { "title": "Solo", "artworkId": "../../etc/passwd", "palette": { "dominant": { "hex": "#FF0000" } } },
          "days": [ { "title": "no date" }, { "date": "2027-01-15", "chillScore": 73.0, "moods": [ { "label": "no mood" }, { "mood": "sad" } ] } ],
          "meetings": [ "nope", { "id": "m", "isLocked": true } ]
        }
        """#
        let vibes = try JSONDecoder().decode(YapVibesSnapshot.self, from: Data(sparse.utf8))
        XCTAssertEqual(vibes.macName, "Mac")
        XCTAssertFalse(vibes.isPartial)
        // A persona whose artwork id is not 32 lowercase hex characters has no artwork.
        XCTAssertNil(vibes.persona?.artworkId)
        XCTAssertEqual(vibes.persona?.palette?.dominant.r, 1)
        XCTAssertEqual(vibes.persona?.palette?.accent.hex, "#FF0000")
        // The day without a date is dropped on its own.
        XCTAssertEqual(vibes.days.map(\.date), ["2027-01-15"])
        XCTAssertEqual(vibes.days[0].title, "2027-01-15")
        XCTAssertEqual(vibes.days[0].chillScore, 73)
        XCTAssertEqual(vibes.days[0].moods.map(\.label), ["Reflective"])
        XCTAssertEqual(vibes.meetings.map(\.title), [YapVibesMeeting.lockedTitle])
        XCTAssertEqual(vibes.trends.last7Days.days, 7)
        XCTAssertEqual(vibes.trends.last30Days.days, 30)
        XCTAssertTrue(vibes.trends.last7Days.isEmpty)
        XCTAssertTrue(vibes.trends.daily.isEmpty)

        XCTAssertNil(YapVibesRGBColor(hex: "red"))
        XCTAssertEqual(YapVibesRGBColor(hex: "3366cc")?.hex, "#3366CC")
        XCTAssertEqual(YapVibeMood(.tense), .angry)
        XCTAssertEqual(YapVibeMood(.focused), .neutral)
        XCTAssertEqual(YapVibeMood(.energetic).label, "Excited")
    }

    // MARK: - Vibes and cover art requests

    func testVibesAndArtworkRequests() async throws {
        let id = "0123456789abcdef0123456789abcdef"
        let etag = "fedcba9876543210fedcba9876543210"
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let body = Data(Self.vibesFixture.utf8)
        let transport = MockTransport { request in
            switch request.path {
            case "/v1/vibes":
                return YapHTTPResponse(status: 200, body: body)
            case "/v1/artwork/\(id)":
                if request.headers["If-None-Match"] == "\"\(etag)\"" {
                    return YapHTTPResponse(status: 304, headers: ["etag": "\"\(etag)\""])
                }
                return YapHTTPResponse(status: 200, headers: ["etag": "\"\(etag)\""], body: png)
            default:
                return YapHTTPResponse(status: 404, body: Data(#"{"error":"Not found"}"#.utf8))
            }
        }
        let client = YapPeerSyncClient(transport: transport)
        let endpoint = YapSyncEndpoint(host: "mac.local")

        let vibes = try await client.vibes(endpoint, token: "tok")
        XCTAssertEqual(vibes.days.count, 2)

        let first = try await client.artwork(endpoint, token: "tok", id: id)
        XCTAssertEqual(first, .image(png, etag: etag))
        let second = try await client.artwork(endpoint, token: "tok", id: id, cachedEtag: etag)
        XCTAssertEqual(second, .notModified)

        let requests = transport.requests
        XCTAssertEqual(requests.map(\.method), ["GET", "GET", "GET"])
        XCTAssertTrue(requests.allSatisfy { $0.headers["Authorization"] == "Bearer tok" })
        // Yap Sync requests never carry an Origin.
        XCTAssertTrue(requests.allSatisfy { $0.headers["Origin"] == nil })
        XCTAssertNil(requests[1].headers["If-None-Match"])
        XCTAssertEqual(requests[2].headers["If-None-Match"], "\"\(etag)\"")

        let serialized = String(decoding: requests[2].serialized(hostHeader: "mac.local:48391"), as: UTF8.self)
        XCTAssertTrue(serialized.hasPrefix("GET /v1/artwork/\(id) HTTP/1.1\r\n"))
        XCTAssertTrue(serialized.contains("If-None-Match: \"\(etag)\"\r\n"))
        XCTAssertTrue(serialized.contains("Accept: image/*\r\n"))
        XCTAssertFalse(serialized.contains("Origin"))
        XCTAssertFalse(serialized.contains("Content-Length"))
        // Every other request still asks for JSON.
        XCTAssertTrue(
            String(decoding: requests[0].serialized(hostHeader: "mac.local:48391"), as: UTF8.self)
                .contains("Accept: application/json\r\n")
        )

        // An id that is not 32 lowercase hex characters never becomes a path.
        for bad in ["", "abc", "0123456789ABCDEF0123456789ABCDEF", "../../../../../etc/passwd/aaaaaaaaa", "0123456789abcdef0123456789abcde/"] {
            XCTAssertFalse(YapArtwork.isValidID(bad), bad)
            XCTAssertNil(YapPeerSyncClient.artworkHTTPRequest(token: "tok", id: bad, cachedEtag: nil), bad)
            do {
                _ = try await client.artwork(endpoint, token: "tok", id: bad)
                XCTFail("expected \(bad) to be refused")
            } catch {
                XCTAssertEqual(error as? YapPeerSyncError, .badResponse)
            }
        }
        XCTAssertEqual(transport.requests.count, 3)

        // A validator that could break out of the header is not sent.
        let unsafe = YapPeerSyncClient.artworkHTTPRequest(token: "tok", id: id, cachedEtag: "a\"\r\nX: y")
        XCTAssertNil(unsafe?.headers["If-None-Match"])
        XCTAssertEqual(YapArtwork.etag(fromHeader: "W/\"abc\""), "abc")
        XCTAssertEqual(YapArtwork.etag(fromHeader: "abc"), "abc")
        XCTAssertNil(YapArtwork.etag(fromHeader: "\"\""))
        XCTAssertNil(YapArtwork.etag(fromHeader: nil))

        // A revoked pairing surfaces as such.
        let revoked = YapPeerSyncClient(transport: MockTransport { _ in YapHTTPResponse(status: 401) })
        do {
            _ = try await revoked.vibes(endpoint, token: "tok")
            XCTFail("expected 401")
        } catch {
            XCTAssertEqual(error as? YapPeerSyncError, .unauthorized)
        }
    }

    func testANotModifiedAnswerIsCompleteWithoutALengthOrAClosedConnection() {
        // Exactly what Yap for Mac sends for a cover that has not changed.
        let raw = "HTTP/1.1 304 Not Modified\r\nCache-Control: private, max-age=3600\r\n"
            + "X-Content-Type-Options: nosniff\r\nETag: \"fedcba9876543210fedcba9876543210\"\r\nConnection: close\r\n\r\n"
        let response = YapHTTPResponseParser.parse(Data(raw.utf8), isComplete: false)
        XCTAssertEqual(response?.status, 304)
        XCTAssertEqual(response?.body, Data())
        XCTAssertEqual(YapArtwork.etag(fromHeader: response?.headers["etag"]), "fedcba9876543210fedcba9876543210")
        // A 200 without a length still waits for the connection to close.
        XCTAssertNil(YapHTTPResponseParser.parse(Data("HTTP/1.1 200 OK\r\n\r\nabc".utf8), isComplete: false))
    }

    // MARK: - Local Vibes

    private func turn(
        _ speaker: String,
        _ text: String,
        at iso: String,
        source: YapTurnSource = .meeting,
        session: UUID? = nil,
        sounds: [YapSoundTag] = [],
        mood: YapMoodTag? = nil,
        origin: YapTurnOrigin? = nil
    ) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: speaker, text: text, timestamp: date(iso), source: source, sessionId: session,
            soundTags: sounds, moodTag: mood, moodConfidence: mood == nil ? nil : 0.7, origin: origin
        )
    }

    func testLocalVibesAreBuiltFromTheIPhonesOwnTurnsAndDictations() {
        let session = UUID()
        let turns = [
            turn("You", "Let's lock the scope for Friday.", at: "2027-01-15T07:00:00Z", session: session, sounds: [.decision], mood: .focused),
            turn("Maya", "Love it, that works for everyone.", at: "2027-01-15T07:00:20Z", session: session, sounds: [.laughter], mood: .upbeat),
            turn("You", "Awesome, I can't wait to ship this.", at: "2027-01-15T07:00:40Z", session: session, sounds: [.laughter, .actionItem], mood: .energetic),
            // An Ambient moment the day before, with no session id.
            turn("Speaker", "The doorbell rang twice.", at: "2027-01-14T18:00:00Z", source: .ambient, sounds: [.doorbell], mood: .calm),
            turn("Speaker", "Nobody was there.", at: "2027-01-14T18:01:00Z", source: .ambient),
            // Twenty minutes later: a second moment.
            turn("Speaker", "Music is playing next door.", at: "2027-01-14T18:21:00Z", source: .ambient, sounds: [.music]),
            // Older than the 30 days Vibes covers.
            turn("Speaker", "Long ago.", at: "2026-11-01T10:00:00Z", source: .ambient, mood: .calm),
        ]
        let dictations = [
            YapDictationItem(rawText: "one two three four five", formattedText: "One two three four five.", createdAt: date("2027-01-15T06:00:00Z"), durationSeconds: 12),
            YapDictationItem(rawText: "ten words", formattedText: "Ten words here now.", createdAt: date("2027-01-15T06:30:00Z")),
        ]
        let vibes = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: turns, dictations: dictations,
            sessions: [YapMeetingSession(id: session, title: "Sprint planning")],
            privacyLockEnabled: false, now: date("2027-01-15T09:00:00Z"), calendar: utc()
        )

        XCTAssertFalse(vibes.hasMacData)
        XCTAssertNil(vibes.persona)
        XCTAssertFalse(vibes.ambientLocked)
        XCTAssertEqual(vibes.days.map(\.date), ["2027-01-15", "2027-01-14"])

        let today = vibes.days[0]
        XCTAssertEqual(today.title, "Friday, Jan 15")
        XCTAssertEqual(today.turnCount, 3)
        XCTAssertEqual(today.dictationCount, 2)
        XCTAssertEqual(today.meetingCount, 1)
        XCTAssertEqual(today.ambientCount, 0)
        // Your own voice: focused (calm) and energetic (excited).
        XCTAssertEqual(Set(today.moods.map(\.mood)), ["neutral", "surprised"])
        XCTAssertEqual(today.conversationMoods.reduce(0) { $0 + $1.count }, 3)
        // (1.0 + 0.45) / 2
        XCTAssertEqual(today.chillScore, 73)
        XCTAssertEqual(today.topSounds, [YapVibesSoundTag(label: "Laughter", category: "reaction", count: 2)])
        XCTAssertGreaterThan(today.speakingMinutes, 0.2)
        XCTAssertNotNil(today.palette)
        XCTAssertNil(today.artworkId)

        let yesterday = vibes.days[1]
        XCTAssertEqual(yesterday.ambientCount, 2)
        XCTAssertEqual(yesterday.turnCount, 3)
        XCTAssertEqual(Set(yesterday.topSounds.map(\.label)), ["Doorbell", "Music"])
        XCTAssertEqual(yesterday.vibeMood, .neutral)

        XCTAssertEqual(vibes.meetings.count, 3)
        let meeting = vibes.meetings[0]
        XCTAssertEqual(meeting.title, "Sprint planning")
        XCTAssertFalse(meeting.isAmbient)
        XCTAssertFalse(meeting.isLocked)
        XCTAssertEqual(meeting.turnCount, 3)
        XCTAssertEqual(meeting.speakerCount, 2)
        XCTAssertEqual(meeting.moodTimeline.map(\.mood), ["neutral", "happy", "surprised"])
        XCTAssertEqual(meeting.moodTimeline.map(\.t), [0, 20, 40])
        XCTAssertEqual(meeting.highlights, ["Let's lock the scope for Friday.", "Awesome, I can't wait to ship this."])
        XCTAssertEqual(meeting.date, "2027-01-15")
        XCTAssertGreaterThanOrEqual(meeting.durationSeconds, 40)
        // "You" spoke two of the three turns; the third was listened to.
        XCTAssertGreaterThan(meeting.speakingSeconds, meeting.listeningSeconds)
        XCTAssertGreaterThan(meeting.listeningSeconds, 0)
        XCTAssertEqual(vibes.meetings[1].title, "Ambient Moment")
        XCTAssertTrue(vibes.meetings[1].isAmbient)
        XCTAssertEqual(vibes.meetings[1].turnCount, 1)
        XCTAssertEqual(vibes.meetings[2].turnCount, 2)

        let week = vibes.trends.last7Days
        XCTAssertEqual(week.activeDays, 2)
        XCTAssertEqual(week.turnCount, 6)
        XCTAssertEqual(week.dictationCount, 2)
        XCTAssertEqual(week.meetingCount, 1)
        XCTAssertEqual(week.ambientCount, 2)
        XCTAssertEqual(week.chillScore, 73)
        XCTAssertEqual(vibes.trends.daily.count, 30)
        XCTAssertEqual(vibes.trends.daily.last?.date, "2027-01-15")
        XCTAssertEqual(vibes.trends.daily.last?.chillScore, 73)
        XCTAssertEqual(vibes.trends.daily.first?.sampleCount, 0)

        // Nothing at all: an empty page, not a crash.
        let empty = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: [], dictations: [], privacyLockEnabled: false,
            now: date("2027-01-15T09:00:00Z"), calendar: utc()
        )
        XCTAssertTrue(empty.isEmpty)
        XCTAssertNil(empty.trends.last7Days.chillScore)
        XCTAssertTrue(empty.trends.last7Days.isEmpty)
    }

    func testLocalTurnsAndNewDictationsFoldIntoTheMacSnapshot() throws {
        let mac = try fixture()
        let session = UUID()
        let turns = [
            // Heard on this iPhone on a day the Mac also has.
            turn("You", "That is fantastic news.", at: "2027-01-15T09:30:00Z", source: .ambient, session: session, sounds: [.applause], mood: .calm),
            turn("Maya", "Really happy with it.", at: "2027-01-15T09:30:30Z", source: .ambient, session: session, sounds: [.laughter], mood: .upbeat),
            // A day the Mac has nothing for.
            turn("Speaker", "Quiet evening.", at: "2027-01-12T15:00:00Z", source: .ambient, mood: .reflective),
            // Sent by the Mac: already counted there.
            turn("Speaker", "From the Mac.", at: "2027-01-15T07:10:00Z", session: UUID(), mood: .tense, origin: .mac),
        ]
        let dictations = [
            // Made before the Mac's snapshot: synced and counted there.
            YapDictationItem(rawText: "old", formattedText: "Already on the Mac.", createdAt: date("2027-01-15T07:30:00Z")),
            // Made after it: not on the Mac yet.
            YapDictationItem(rawText: "new", formattedText: "Not on the Mac yet today.", createdAt: date("2027-01-15T08:30:00Z")),
            // Came from the Mac.
            YapDictationItem(rawText: "mac", formattedText: "Dictated on the Mac.", createdAt: date("2027-01-15T08:45:00Z"), source: .mac),
        ]
        let vibes = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: turns, dictations: dictations, privacyLockEnabled: false,
            now: date("2027-01-15T10:00:00Z"), calendar: utc()
        )

        // The Mac's persona, covers, palettes, captions and archetypes are kept.
        XCTAssertEqual(vibes.macName, "Raj’s MacBook Pro")
        XCTAssertEqual(vibes.persona, mac.persona)
        XCTAssertEqual(vibes.generatedAt, mac.generatedAt)
        XCTAssertTrue(vibes.isPartial)
        XCTAssertEqual(vibes.days.map(\.date), ["2027-01-15", "2027-01-14", "2027-01-12"])
        let today = vibes.days[0]
        XCTAssertEqual(today.title, "Friday, Jan 15")
        XCTAssertEqual(today.caption, "A bright, quick morning")
        XCTAssertEqual(today.artworkId, "11111111111111111111111111111111")
        XCTAssertEqual(today.artworkEtag, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        XCTAssertEqual(today.palette, mac.days[0].palette)
        XCTAssertEqual(today.archetype?.title, "Upbeat Catalyst")

        // What the iPhone adds: two turns, one moment, one dictation. Not the Mac's own.
        XCTAssertEqual(today.turnCount, 5 + 2)
        XCTAssertEqual(today.dictationCount, 4 + 1)
        XCTAssertEqual(today.ambientCount, 0 + 1)
        XCTAssertEqual(today.meetingCount, 1)
        XCTAssertEqual(today.wordCount, 49 + 4 + 4 + 6)
        XCTAssertEqual(today.topSounds.first, YapVibesSoundTag(label: "Laughter", category: "reaction", count: 3))
        XCTAssertTrue(today.topSounds.contains(YapVibesSoundTag(label: "Applause", category: "reaction", count: 1)))
        XCTAssertEqual(today.conversationMoods.reduce(0) { $0 + $1.count }, 3 + 2)
        // Your voice: the Mac's five tags plus one calm turn here.
        XCTAssertEqual(today.moods.reduce(0) { $0 + $1.count }, 5 + 1)
        XCTAssertEqual(today.vibeMood, .happy)
        // The Mac's 73 over five tags, moved by one calm turn: (73 × 5 + 100) / 6.
        XCTAssertEqual(today.chillScore, 78)
        XCTAssertGreaterThan(today.speakingMinutes, 0.6)

        // A day only the iPhone has gets a palette of its own, and no cover.
        let quiet = vibes.days[2]
        XCTAssertEqual(quiet.title, "Tuesday, Jan 12")
        XCTAssertEqual(quiet.vibeMood, .sad)
        XCTAssertEqual(quiet.chillScore, 65)
        XCTAssertNotNil(quiet.palette)
        XCTAssertNil(quiet.artworkId)
        // The Mac's day the iPhone has nothing for is untouched.
        XCTAssertEqual(vibes.days[1], mac.days[1])

        // Meetings: the Mac's and the iPhone's, newest first, the Mac's untouched.
        XCTAssertEqual(vibes.meetings.map(\.id), [
            "iphone-\(session.uuidString.lowercased())", "m-1", "m-2", vibes.meetings[3].id,
        ])
        XCTAssertEqual(vibes.meetings[1], mac.meetings[0])
        XCTAssertTrue(vibes.meetings[2].isLocked)
        XCTAssertTrue(vibes.meetings[0].isAmbient)
        XCTAssertEqual(vibes.meetings[0].sounds.map(\.label).sorted(), ["Applause", "Laughter"])

        // Trends: the Mac's numbers plus the iPhone's.
        let week = vibes.trends.last7Days
        XCTAssertEqual(week.turnCount, 7 + 3)
        XCTAssertEqual(week.dictationCount, 4 + 1)
        XCTAssertEqual(week.ambientCount, 1 + 2)
        XCTAssertEqual(week.meetingCount, 1)
        XCTAssertEqual(week.activeDays, 3)
        XCTAssertEqual(week.archetype?.title, "Upbeat Catalyst")
        // The Mac's 78 over seven tags, moved by the same calm turn: (78 × 7 + 100) / 8.
        XCTAssertEqual(week.chillScore, 81)
        XCTAssertEqual(week.chillChange, 81 - (78 - -3))
        XCTAssertEqual(week.topSounds.first?.count, 3)
        XCTAssertEqual(vibes.trends.daily.count, 30)
        XCTAssertEqual(vibes.trends.daily.last?.date, "2027-01-15")
        XCTAssertEqual(vibes.trends.daily.last?.sampleCount, 5 + 2)
        XCTAssertEqual(vibes.trends.daily.first { $0.date == "2027-01-12" }?.chillScore, 65)

        // With nothing local the Mac's Vibes come through as they are.
        let untouched = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], privacyLockEnabled: false,
            now: date("2027-01-15T10:00:00Z"), calendar: utc()
        )
        XCTAssertEqual(untouched.days, mac.days)
        XCTAssertEqual(untouched.meetings, mac.meetings)
        XCTAssertEqual(untouched.trends.last7Days, mac.trends.last7Days)
        XCTAssertEqual(untouched.trends.last30Days, mac.trends.last30Days)
        XCTAssertEqual(untouched.persona, mac.persona)
    }

    func testPrivacyLockRedactsSummariesAndLocksLocalAmbientMoments() throws {
        let mac = try fixture()
        let meetingId = UUID()
        let turns = [
            turn("You", "We decided to ship on Friday.", at: "2027-01-15T09:00:00Z", session: meetingId, sounds: [.decision], mood: .focused),
            turn("Speaker", "A private thing said at home.", at: "2027-01-15T09:30:00Z", source: .ambient, sounds: [.laughter], mood: .upbeat),
            turn("Speaker", "More of the same.", at: "2027-01-15T09:30:20Z", source: .ambient, sounds: [.crying], mood: .tense),
        ]
        let locked = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: turns, dictations: [],
            sessions: [YapMeetingSession(id: meetingId, title: "Standup")],
            privacyLockEnabled: true, now: date("2027-01-15T10:00:00Z"), calendar: utc()
        )
        let open = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: turns, dictations: [],
            sessions: [YapMeetingSession(id: meetingId, title: "Standup")],
            privacyLockEnabled: false, now: date("2027-01-15T10:00:00Z"), calendar: utc()
        )
        XCTAssertTrue(locked.ambientLocked)
        XCTAssertFalse(open.ambientLocked)

        // No meeting, the Mac's or the iPhone's, keeps a word of what was said.
        XCTAssertTrue(locked.meetings.allSatisfy { $0.summary == nil && $0.highlights.isEmpty })
        XCTAssertEqual(open.meetings.first { $0.id == "m-1" }?.summary, "Agreed the sprint scope.")
        XCTAssertFalse(open.meetings.first { $0.title == "Standup" }?.highlights.isEmpty ?? true)

        // The local Ambient moment is a locked moment: no title, moods, sounds or cover.
        let ambient = try XCTUnwrap(locked.meetings.first { $0.isAmbient && $0.id.hasPrefix("iphone-") })
        XCTAssertTrue(ambient.isLocked)
        XCTAssertEqual(ambient.title, YapVibesMeeting.lockedTitle)
        XCTAssertTrue(ambient.moods.isEmpty)
        XCTAssertTrue(ambient.moodTimeline.isEmpty)
        XCTAssertTrue(ambient.sounds.isEmpty)
        XCTAssertNil(ambient.dominantMood)
        XCTAssertNil(ambient.chillScore)
        XCTAssertNil(ambient.palette)
        XCTAssertEqual(ambient.turnCount, 0)
        XCTAssertEqual(ambient.wordCount, 0)
        XCTAssertFalse(open.meetings.first { $0.isAmbient && $0.id.hasPrefix("iphone-") }?.isLocked ?? true)

        // Its turns are counted nowhere, only that one moment is locked.
        let today = locked.days[0]
        XCTAssertEqual(today.lockedCount, 1)
        XCTAssertEqual(today.ambientCount, 0)
        XCTAssertEqual(today.turnCount, 5 + 1)
        XCTAssertFalse(today.topSounds.contains { $0.label == "Crying" })
        XCTAssertEqual(today.topSounds.first?.count, 2)
        XCTAssertEqual(open.days[0].turnCount, 5 + 3)
        XCTAssertTrue(open.days[0].topSounds.contains { $0.label == "Crying" })
        XCTAssertEqual(locked.trends.last7Days.turnCount, 7 + 1)
        XCTAssertFalse(locked.trends.last7Days.topSounds.contains { $0.label == "Crying" })

        // The recorded meeting keeps its moods and loses its words.
        let standup = try XCTUnwrap(locked.meetings.first { $0.id == "iphone-\(meetingId.uuidString.lowercased())" })
        XCTAssertTrue(YapMeetingTitle.isPlaceholder(standup.title), "it goes by when it was")
        XCTAssertFalse(standup.isLocked)
        XCTAssertEqual(standup.vibeMood, .neutral)
        XCTAssertTrue(standup.highlights.isEmpty)

        // Nothing that was said is anywhere in the locked snapshot.
        let encoded = String(decoding: try JSONEncoder().encode(locked), as: UTF8.self)
        for said in ["private thing", "More of the same", "ship on Friday", "Agreed the sprint scope", "Ship the keyboard first"] {
            XCTAssertFalse(encoded.contains(said), said)
        }

        // On its own too: an iPhone without a Mac locks its Ambient moments the same way.
        let alone = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: turns, dictations: [], privacyLockEnabled: true,
            now: date("2027-01-15T10:00:00Z"), calendar: utc()
        )
        XCTAssertEqual(alone.days[0].lockedCount, 1)
        XCTAssertEqual(alone.days[0].turnCount, 1)
        XCTAssertEqual(alone.meetings.filter(\.isLocked).count, 1)
    }

    func testMoodPalettesAreStableAndDifferByMood() {
        let calm = YapLocalVibesBuilder.palette(for: .neutral, seed: "2027-01-15")
        XCTAssertEqual(calm, YapLocalVibesBuilder.palette(for: .neutral, seed: "2027-01-15"))
        XCTAssertNotEqual(calm, YapLocalVibesBuilder.palette(for: .neutral, seed: "2027-01-14"))
        XCTAssertNotEqual(calm.dominant, YapLocalVibesBuilder.palette(for: .angry, seed: "2027-01-15").dominant)
        XCTAssertEqual(calm.dominant.hex.count, 7)
        // No mood: close to grey.
        let none = YapLocalVibesBuilder.palette(for: nil, seed: "x").dominant
        XCTAssertLessThan(max(none.r, none.g, none.b) - min(none.r, none.g, none.b), 0.15)
    }

    func testTurnsFromTheMacAreMarkedAndOlderTurnsStillDecode() throws {
        let wire = YapSyncAmbientTurn(id: UUID().uuidString, speaker: "Maya", text: "Hi.", timestamp: 100, source: "meeting")
        XCTAssertEqual(wire.localTurn.origin, .mac)
        XCTAssertNil(YapTranscriptTurn(speaker: "You", text: "Hi.").origin)

        let old = #"{"id":"\#(UUID().uuidString)","speaker":"You","text":"Hi.","timestamp":0,"source":"ambient","soundTags":[]}"#
        let decoded = try JSONDecoder().decode(YapTranscriptTurn.self, from: Data(old.utf8))
        XCTAssertNil(decoded.origin)
        let future = #"{"id":"\#(UUID().uuidString)","speaker":"You","text":"Hi.","timestamp":0,"origin":"watch"}"#
        XCTAssertNil(try JSONDecoder().decode(YapTranscriptTurn.self, from: Data(future.utf8)).origin)
    }
}

private final class SystemPrompts: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func add(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var items: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
