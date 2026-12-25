import SwiftUI
import XCTest
@testable import yap_helper

final class SpeakerSelfAssignmentTests: XCTestCase {
    typealias Store = SpeakerVoiceprintStore
    typealias Entry = Store.Entry
    typealias Sample = Store.VoiceSample
    typealias Plan = Store.SelfAssignment

    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var file: URL { Store.fileURL(root: root) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func unit(_ y: Float = 0) -> [Float] {
        [sqrt(1 - y * y), y] + Array(repeating: 0, count: 254)
    }

    private func clip(_ id: String, _ y: Float = 0, turn: String? = nil) -> Sample {
        var sample = Sample(id: id, label: "Clip " + id, meetingId: "session", speakerId: "s#t0", embedding: unit(y))
        sample.segmentID = turn
        return sample
    }

    private func save(_ profiles: [Entry]) throws -> [Entry] {
        try JSONEncoder().encode(profiles).write(to: file)
        return Store.load(root: root)
    }

    func testMergePreservesIdentityTurnsMetadataAndUnrelatedProfiles() throws {
        let first = clip("a", turn: "one")
        let me = Entry(name: "Alex", role: "Host", notes: "Mine", colorHex: "#224466", samples: [first], isSelf: true)
        var duplicate = first
        duplicate.id = "copy"
        let second = clip("b", 0.1, turn: "two")
        let third = clip("c", 0.2, turn: "three")
        let source = Entry(name: "Alec", notes: "Also mine", samples: [first, duplicate, second, third])
        let other = Entry(name: "Jo", notes: "Untouched", samples: [clip("j", 1)])
        let profiles = try save([source, other, me])
        let plan = try Plan(source: source, profiles: profiles)
        XCTAssertTrue(plan.confirmationMessage.contains("2 new samples"))
        XCTAssertTrue(plan.confirmationMessage.contains("Only me"))
        let owner = try Store.markAsMe(plan, root: root)
        let saved = Store.load(root: root)
        XCTAssertEqual(saved.filter(\.isSelfProfile), [owner])
        XCTAssertEqual(saved.filter { !$0.isSelfProfile }, [other])
        XCTAssertEqual(owner.id, me.id)
        XCTAssertEqual(owner.name, me.name)
        XCTAssertEqual(owner.role, me.role)
        XCTAssertEqual(owner.colorHex, me.colorHex)
        XCTAssertEqual(owner.notes, "Mine\n\nAlso mine")
        XCTAssertEqual(owner.samples, [first, second, third])
        XCTAssertEqual(owner.sampleCount, 3)
        XCTAssertEqual(owner.centroid, Store.recomputeCentroid(from: owner.samples))
        XCTAssertEqual(Store.match(embeddings: ["x": second.embedding], against: saved)["x"], "Alex")
        XCTAssertEqual(MakimaSpeaker(me).resolve(in: MakimaSpeaker.available(in: saved)), owner)
        XCTAssertNil(MakimaSpeaker(source).resolve(in: saved))
        XCTAssertEqual(VoiceprintSyncCard(entry: owner).centroid, owner.centroid)
        let bytes = try Data(contentsOf: file)
        XCTAssertEqual(try Store.markAsMe(plan, root: root), owner)
        let repeatPlan = try Plan(source: owner, profiles: saved)
        XCTAssertEqual(try Store.markAsMe(repeatPlan, root: root), owner)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testPromotionWithAndWithoutSamplesAndLegacyCentroid() throws {
        for entry in [Entry(name: "Kim"), Entry(name: "Kim", samples: [clip("voice")]),
                      Entry(name: "Kim", centroid: unit())] {
            let profiles = try save([entry])
            let source = try XCTUnwrap(profiles.first)
            let plan = try Plan(source: source, profiles: profiles)
            XCTAssertNil(plan.owner)
            let owner = try Store.markAsMe(plan, root: root)
            XCTAssertTrue(owner.isSelfProfile)
            XCTAssertEqual(owner.samples, source.samples)
            XCTAssertEqual(owner.id, entry.id)
            XCTAssertEqual(Store.load(root: root), [owner])
            XCTAssertNil(MakimaSpeaker(source).resolve(in: [owner]))
        }
    }

    func testInvalidSharedAndIncompatibleSamplesFailWithoutChanges() throws {
        var wrongModel = clip("wrong")
        wrongModel.modelVersion = "another-model"
        var shared = clip("shared")
        shared.syncedFrom = "Another Mac"
        let me = Entry(name: "Alex", samples: [clip("mine"), clip("mine2", 0.12)], isSelf: true)
        for sample in [wrongModel, shared, clip("mine", 0.3), clip("outlier", 1),
                       Sample(label: "invalid", embedding: Array(repeating: 0, count: 256)),
                       Sample(label: "wrong dimension", embedding: Array(unit().prefix(192)))] {
            let source = Entry(name: "Alec", samples: [sample])
            let profiles = try save([source, me])
            let bytes = try Data(contentsOf: file)
            XCTAssertThrowsError(try Plan(source: source, profiles: profiles))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testNoEvictionOrPruningAndNoAmbiguousMerge() throws {
        let source = Entry(name: "Alec", samples: [clip("new", 0.15)])
        let full = Entry(name: "Alex", samples: (0..<Store.maxSamplesPerProfile).map {
            clip("v\($0)", Float($0) / 100, turn: "t\($0)")
        }, isSelf: true)
        let thin = Entry(name: "Alex", samples: [clip("old", 1)], isSelf: true)
        let pair = Entry(name: "Pair", samples: [clip("1"), clip("2", 0.1)])
        for entries in [[source, full], [source, full, thin], [source, Entry(name: "ALEC")],
                        [source, Entry(id: source.id, name: "Other")], [pair, thin],
                        [Entry(name: "Speaker 2")], [Entry(name: "Remote Mac", linkedDeviceId: "peer")]] {
            let profiles = try save(entries)
            let bytes = try Data(contentsOf: file)
            XCTAssertThrowsError(try Plan(source: entries[0], profiles: profiles))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testStaleConfirmationMalformedFileAndHiddenOutlierAreNeverOverwritten() throws {
        let source = Entry(name: "Alec", samples: [clip("a"), clip("b", 0.1)])
        let plan = try Plan(source: source, profiles: save([source]))
        var renamed = source
        renamed.name = "Other"
        var poisoned = source
        poisoned.samples.append(clip("c", 1))
        for entries in [[renamed], [source, Entry(name: "Alex", isSelf: true)], [poisoned], []] {
            _ = try save(entries)
            let bytes = try Data(contentsOf: file)
            XCTAssertThrowsError(try Store.markAsMe(plan, root: root))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
        let malformed = Data("invalid".utf8)
        try malformed.write(to: file)
        XCTAssertThrowsError(try Store.markAsMe(plan, root: root))
        XCTAssertEqual(try Data(contentsOf: file), malformed)
    }

    private func document(_ id: String) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(id: id, title: "Test", createdAt: "", speakers: [
            .init(id: "s", displayName: "Speaker 1"), .init(id: "g", displayName: "Alec"),
            .init(id: "u", displayName: "Alec"), .init(id: "other", displayName: "Jo")
        ], segments: ["s", "g", "u", "other"].map {
            MeetingSegment(id: $0, speakerId: $0, speakerLabel: "Alec", start: 0, end: 2, text: "Hello")
        }, speakerRenames: ["s": "alec", "g": "Alec"], isAmbient: true)
    }

    func testSavedLabelsPreserveGuessesUnknownAndUnrelatedTurns() throws {
        var doc = document("session")
        doc.speakerSuggestions = ["g": .init(assumedName: "Alec", confidencePercent: 70, runnerUpName: "Alex")]
        doc.speakerMatchDecisions = ["u": .unknown]
        let dir = root.appendingPathComponent(doc.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: dir)
        XCTAssertEqual(try MeetingStore.updateSelfLabels(from: "Alec", to: "Alex", root: root), 0)
        let saved = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(saved.resolvedLabel(for: "s"), "Alex")
        XCTAssertTrue(saved.speakers[0].isYou)
        XCTAssertFalse(saved.speakers[1].isYou)
        XCTAssertEqual(saved.activeSuggestion(for: "g")?.assumedName, "Alex")
        XCTAssertNil(saved.activeSuggestion(for: "g")?.runnerUpName)
        XCTAssertTrue(saved.isMarkedUnknown("u"))
        XCTAssertEqual(saved.segments.map(\.speakerLabel), ["Alex", "Alex", "Alec", "Alec"])
        XCTAssertEqual(MeetingStore.readManifest(in: dir), [.speakerRenamed(speakerId: "s", displayName: "Alex")])
        XCTAssertEqual(try MeetingStore.updateSelfLabels(from: "Alec", to: "Alex", root: root), 0)
        XCTAssertEqual(MeetingStore.readManifest(in: dir).count, 1)
    }

    func testExclusionsVaultAndRoomAreProtected() throws {
        let dir = root.appendingPathComponent("session")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let source = Entry(name: "Alec", samples: [clip("a", turn: "s")])
        let plan = try Plan(source: source, profiles: save([source]))
        let bytes = try Data(contentsOf: file)
        var doc = document("session")
        doc.segments[0].excludedFromSpeakerID = "mixed"
        try MeetingStore.saveTranscript(doc, in: dir)
        XCTAssertThrowsError(try Store.markAsMe(plan, root: root))
        doc.segments[0].excludedFromSpeakerID = nil
        doc.segments[0].isPeerMutedRedaction = true
        try MeetingStore.saveTranscript(doc, in: dir)
        XCTAssertThrowsError(try Store.markAsMe(plan, root: root))
        doc.segments[0].isPeerMutedRedaction = nil
        doc.collab = .init(roomId: "r", hostDeviceId: "h", hostEpoch: 0, participants: [], localDeviceId: "h", role: .host)
        try MeetingStore.saveTranscript(doc, in: dir)
        XCTAssertThrowsError(try Store.markAsMe(plan, root: root))
        XCTAssertEqual(try MeetingStore.updateSelfLabels(from: "Alec", to: "Alex", root: root), 0)
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir), doc)
        doc.collab = nil
        try MeetingStore.saveTranscript(doc, in: dir)
        try Data().write(to: dir.appendingPathComponent(AmbientVault.envelopeFileName))
        XCTAssertThrowsError(try Store.markAsMe(plan, root: root))
        XCTAssertEqual(try MeetingStore.updateSelfLabels(from: "Alec", to: "Alex", root: root), 0)
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir), doc)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }
}

extension SpeakerSelfAssignmentTests {
    @MainActor
    func testStoreRefreshAndSavedLabelAfterPromotion() async throws {
        let source = Entry(name: "Alec", samples: [clip("a", turn: "s")])
        let profiles = try save([source])
        let dir = root.appendingPathComponent("session")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(document("session"), in: dir)
        let store = AppStore(config: Config(), state: DaemonState())
        store.setHistory([])
        store.setPreviewSpeakerProfiles(profiles)
        let plan = try Plan(source: source, profiles: profiles)
        var refreshCount = 0
        store.onSelfProfileChanged = { refreshCount += 1 }
        store.isRecordingVoiceSample = true
        XCTAssertFalse(store.canAssignSelfProfile)
        store.isRecordingVoiceSample = false
        let finished = expectation(description: "Saved profile and reloaded labels")
        store.markSpeakerAsMe(plan, root: root) { profile, notice in
            XCTAssertNil(notice)
            XCTAssertTrue(profile?.isSelfProfile == true)
            XCTAssertEqual(profile?.id, source.id)
            finished.fulfill()
        }
        XCTAssertFalse(store.canAssignSelfProfile)
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertTrue(store.canAssignSelfProfile)
        XCTAssertEqual(store.speakerProfiles, Store.load(root: root))
        XCTAssertEqual(store.selfVoiceProfile?.samples, source.samples)
        XCTAssertEqual(store.meetingsRevision, 1)
        XCTAssertEqual(refreshCount, 1)
        XCTAssertTrue(MeetingStore.loadTranscript(in: dir)?.speakers[0].isYou == true)
        XCTAssertFalse(MeetingStore.readManifest(in: dir).isEmpty)
    }

    @MainActor
    func testStoreRejectsStaleConfirmationWithoutChangingLabelsOrRefreshingVoiceCard() async throws {
        let source = Entry(name: "Alec")
        let profiles = try save([source])
        let plan = try Plan(source: source, profiles: profiles)
        let doc = document("session")
        let dir = root.appendingPathComponent(doc.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: dir)
        let store = AppStore(config: Config(), state: DaemonState())
        store.setHistory([])
        store.setPreviewSpeakerProfiles(profiles)
        store.onSelfProfileChanged = { XCTFail("Uncommitted profiles cannot refresh Voice ID") }
        let changed = try save([source, Entry(name: "Another owner", isSelf: true)])
        let finished = expectation(description: "Rejected stale approval")
        store.markSpeakerAsMe(plan, root: root) { profile, notice in
            XCTAssertNil(profile)
            XCTAssertNotNil(notice)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertTrue(store.canAssignSelfProfile)
        XCTAssertEqual(Store.load(root: root), changed)
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir), doc)
        XCTAssertTrue(MeetingStore.readManifest(in: dir).isEmpty)
    }
}

extension SpeakerSelfAssignmentTests {
    func testMergedSamplesCanStillBeExcludedByStableTurnID() throws {
        let own = clip("mine", turn: "other")
        let me = Entry(name: "Alex", samples: [own], isSelf: true)
        let source = Entry(name: "Alec", samples: [clip("corrected", 0.1, turn: "s")])
        let dir = root.appendingPathComponent("session")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(document("session"), in: dir)
        let plan = try Plan(source: source, profiles: save([me, source]))
        _ = try Store.markAsMe(plan, root: root)
        XCTAssertEqual(try MeetingStore.updateSelfLabels(from: source.name, to: me.name, root: root), 0)
        _ = try MeetingStore.excludeSpeakerTurns(.init(excluded: ["s"]), speakerID: "s", in: dir)
        let saved = try XCTUnwrap(Store.selfEntry(in: Store.load(root: root)))
        XCTAssertEqual(saved.id, me.id)
        XCTAssertEqual(saved.samples, [own])
        XCTAssertEqual(saved.centroid, own.embedding)
    }

    func testDeduplicatesAggregateAndPreservesUnrelatedLegacyRecord() throws {
        let first = Sample(label: "Meeting", meetingId: "m", speakerId: "a", embedding: unit())
        var duplicate = first
        duplicate.id = "copy"
        let source = Entry(name: "Alec", samples: [duplicate])
        let me = Entry(name: "Alex", samples: [first], isSelf: true)
        let untouched: [String: Any] = ["name": "Jo", "centroid": [0, 1], "sampleCount": 17, "legacy": true]
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode([me, source])) as? [[String: Any]])
        raw.append(untouched)
        try JSONSerialization.data(withJSONObject: raw).write(to: file)
        let plan = try Plan(source: source, profiles: Store.load(root: root))
        let saved = try Store.markAsMe(plan, root: root)
        XCTAssertEqual(saved.samples, [first])
        let after = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        XCTAssertEqual(after.last as NSDictionary?, untouched as NSDictionary)
        duplicate.embedding = unit(0.1)
        let conflicting = Entry(name: source.name, samples: [duplicate])
        XCTAssertThrowsError(try Plan(source: conflicting, profiles: [me, conflicting]))
    }

    @MainActor
    func testSessionFailureReportsPartialSuccessAfterDurableMerge() async throws {
        let source = Entry(name: "Alec", samples: [clip("a")])
        let profiles = try save([source, Entry(name: "Alex", isSelf: true)])
        let dir = root.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let corrupt = dir.appendingPathComponent("transcript.json")
        let bytes = Data("corrupt".utf8)
        try bytes.write(to: corrupt)
        let store = AppStore(config: Config(), state: DaemonState())
        store.setHistory([])
        store.setPreviewSpeakerProfiles(profiles)
        let finished = expectation(description: "Reported incomplete label updates")
        let plan = try Plan(source: source, profiles: profiles)
        store.markSpeakerAsMe(plan, root: root) { profile, notice in
            XCTAssertNotNil(notice)
            XCTAssertEqual(profile?.samples, source.samples)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(store.speakerProfiles, Store.load(root: root))
        XCTAssertEqual(store.speakerProfiles.count, 1)
        XCTAssertEqual(try Data(contentsOf: corrupt), bytes)
    }
}
