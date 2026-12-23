import XCTest

@testable import yap_helper

final class CollabRoomSpeakerSyncTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-room-speaker-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: Helpers

    private static let dims = 8
    private static let roomId = "room-1234"

    /// Unit basis vector.
    private func axis(_ i: Int) -> [Float] {
        var v = [Float](repeating: 0, count: Self.dims)
        v[i] = 1
        return v
    }

    /// A unit vector whose cosine with `axis(base)` is exactly `cosine`.
    private func near(_ base: Int, cosine: Float, via other: Int) -> [Float] {
        var v = [Float](repeating: 0, count: Self.dims)
        v[base] = cosine
        v[other] = (1 - cosine * cosine).squareRoot()
        return v
    }

    private func profile(_ name: String, _ embeddings: [[Float]], isSelf: Bool = false, linkedDeviceId: String? = nil) -> SpeakerVoiceprintStore.Entry {
        SpeakerVoiceprintStore.Entry(
            name: name,
            samples: embeddings.enumerated().map { i, e in
                SpeakerVoiceprintStore.VoiceSample(id: "\(name)-\(i)", label: "Meeting sample", embedding: e)
            },
            isSelf: isSelf, linkedDeviceId: linkedDeviceId)
    }

    private func speaker(_ id: String, _ name: String, isYou: Bool = false, deviceId: String? = nil) -> MeetingSpeaker {
        MeetingSpeaker(id: id, displayName: name, isYou: isYou, totalSpeakingSeconds: 10, turnCount: 2, wordCount: 20, deviceId: deviceId)
    }

    /// A finished two-Mac room transcript as seen on `localDeviceId`.
    private func roomDoc(localDeviceId: String, thirdPartyLabel: String = "Speaker 3") -> MeetingTranscriptDocument {
        let speakers = [
            speaker("ROOM_mac-a", "Ana", isYou: localDeviceId == "mac-a", deviceId: "mac-a"),
            speaker("ROOM_mac-b", "Ben", isYou: localDeviceId == "mac-b", deviceId: "mac-b"),
            speaker("S3", thirdPartyLabel),
        ]
        let segments = speakers.enumerated().map { i, s in
            MeetingSegment(speakerId: s.id, speakerLabel: s.displayName, start: Double(i), end: Double(i) + 1, text: "Hello \(i)")
        }
        let collab = MeetingCollabInfo(
            roomId: Self.roomId, hostDeviceId: "mac-a", hostEpoch: 1,
            participants: [
                CollabParticipantInfo(deviceId: "mac-a", displayName: "Ana", role: .host),
                CollabParticipantInfo(deviceId: "mac-b", displayName: "Ben", role: .peer),
            ],
            localDeviceId: localDeviceId, role: localDeviceId == "mac-a" ? .host : .peer)
        return MeetingTranscriptDocument(
            id: "session-\(localDeviceId)", title: "Room meeting", createdAt: "2026-12-09T10:00:00Z",
            speakers: speakers, segments: segments, collab: collab)
    }

    private func roomEmbeddings() -> [String: [Float]] {
        [
            "ROOM_mac-a": axis(4),
            "ROOM_mac-b": axis(5),
            "S3": near(0, cosine: 0.9, via: 6),
        ]
    }

    /// Writes a session folder (transcript + embeddings) under its own meetings root.
    private func makeSession(_ name: String, doc: MeetingTranscriptDocument, embeddings: [String: [Float]]) throws -> (dir: URL, root: URL) {
        let root = tempRoot.appendingPathComponent(name, isDirectory: true)
        let dir = root.appendingPathComponent(doc.id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: dir)
        MeetingStore.saveSpeakerEmbeddings(embeddings, in: dir)
        return (dir, root)
    }

    // MARK: Privacy

    func testPayloadOnlyContainsSpeakersWhoSpokeAndMatchedConfidently() throws {
        let entries = [
            profile("Pooja", [axis(0)]),
            profile("Doctor", [axis(1)]),
            profile("Mom", [axis(2)]),
            profile("Ana", [axis(3)], isSelf: true),
        ]
        let speakers = [
            speaker("ROOM_mac-a", "Ana", isYou: true, deviceId: "mac-a"),
            speaker("S2", "Speaker 2"),
            speaker("S3", "Speaker 3"),
        ]
        let embeddings: [String: [Float]] = [
            "ROOM_mac-a": axis(3),
            "S2": axis(7),  // a stranger nobody knows
            "S3": near(0, cosine: 0.9, via: 6),
        ]
        let cards = CollabRoomSpeakerSync.outboundCards(
            speakers: speakers, embeddings: embeddings, entries: entries, localDeviceId: "mac-a")

        XCTAssertEqual(cards.map(\.name), ["Pooja"])
        XCTAssertEqual(cards.first?.speakerId, "S3")

        let payload = try XCTUnwrap(CollabRoomSpeakerSyncPayload(
            roomId: Self.roomId, sourceDeviceId: "mac-a", sourceDisplayName: "Ana", cards: cards).sanitized())
        let wire = String(decoding: try CollabMessage.room(.roomSpeakerSync(payload)).encoded(), as: UTF8.self)
        for unrelated in ["Doctor", "Mom"] {
            XCTAssertFalse(wire.contains(unrelated), "\(unrelated) never spoke in this meeting and must not leave this Mac")
        }
        XCTAssertFalse(wire.contains("Meeting sample"), "Sample labels never travel")
        // No vector from an unrelated profile is shared either.
        for sample in payload.cards.flatMap(\.samples) {
            XCTAssertLessThan(SpeakerVoiceprintStore.cosine(sample.embedding, axis(1)), 0.5)
            XCTAssertLessThan(SpeakerVoiceprintStore.cosine(sample.embedding, axis(2)), 0.5)
            XCTAssertLessThan(SpeakerVoiceprintStore.cosine(sample.embedding, axis(3)), 0.5, "Your own Voice ID is never described")
        }
    }

    func testUnsureMatchIsNeverShared() {
        let entries = [profile("Pooja", [axis(0)])]
        let embeddings = ["S3": near(0, cosine: 0.58, via: 6)]
        let detailed = SpeakerVoiceprintStore.matchDetailed(embeddings: embeddings, against: entries, sensitivity: .balanced)
        XCTAssertNotNil(detailed.unsure["S3"], "0.58 is a `?` guess locally")

        let cards = CollabRoomSpeakerSync.outboundCards(
            speakers: [speaker("S3", "Pooja?")], embeddings: embeddings, entries: entries, localDeviceId: "mac-a")
        XCTAssertTrue(cards.isEmpty, "An unsure match must never be auto-synced")
    }

    // MARK: Third-Party Speaker Sync

    func testThirdPartySpeakerIsNamedAndLearnedOnTheOtherMac() throws {
        // Yapper A (Ana) knows Pooja; Yapper B (Ben) only has "Speaker 3".
        let a = try makeSession("a", doc: roomDoc(localDeviceId: "mac-a"), embeddings: roomEmbeddings())
        SpeakerVoiceprintStore.save([profile("Pooja", [axis(0)]), profile("Ana", [axis(4)], isSelf: true)], root: a.root)
        let b = try makeSession("b", doc: roomDoc(localDeviceId: "mac-b"), embeddings: roomEmbeddings())
        SpeakerVoiceprintStore.save([profile("Ben", [axis(5)], isSelf: true)], root: b.root)

        let sent = CollabRoomSpeakerSync.prepareLocal(
            sessionDir: a.dir, roomId: Self.roomId, localDeviceId: "mac-a", localDisplayName: "Ana",
            voiceprintRoot: a.root, autoSync: true)
        let payload = try XCTUnwrap(sent.payload)
        XCTAssertTrue(payload.cards.contains { $0.speakerId == "S3" && $0.name == "Pooja" })

        CollabRoomSpeakerSync.prepareLocal(
            sessionDir: b.dir, roomId: Self.roomId, localDeviceId: "mac-b", localDisplayName: "Ben",
            voiceprintRoot: b.root, autoSync: true)
        let outcome = CollabRoomSpeakerSync.receive(
            payload, sessionDir: b.dir, localDeviceId: "mac-b", voiceprintRoot: b.root, autoSync: true)
        guard case .applied(let result) = outcome else { return XCTFail("expected applied, got \(outcome)") }
        XCTAssertEqual(result.renamed, ["S3": "Pooja"])

        let docB = try XCTUnwrap(MeetingStore.loadTranscript(in: b.dir))
        XCTAssertEqual(docB.speakers.first { $0.id == "S3" }?.displayName, "Pooja")
        XCTAssertEqual(docB.speakerRenames["S3"], "Pooja")
        XCTAssertTrue(docB.segments.filter { $0.speakerId == "S3" }.allSatisfy { $0.speakerLabel == "Pooja" })

        // Somebody else's Mac changes no profile by itself: the voice waits for Ben to keep it.
        XCTAssertFalse(result.profilesHeld.isEmpty)
        XCTAssertNil(SpeakerVoiceprintStore.load(root: b.root).first { $0.name == "Pooja" })
        let ledger = SyncProvenanceLedger.forMeetings(b.root)
        let held = try XCTUnwrap(try ledger.history().first { $0.peer.id == "mac-a" && $0.items.contains { $0.key == "Pooja" } })
        XCTAssertEqual(held.trust, .otherPeer)
        XCTAssertEqual(held.status, .needsReview)
        try ledger.keep(held.syncId, items: nil, targets: .files(meetingsRoot: b.root))

        let storeB = SpeakerVoiceprintStore.load(root: b.root)
        let pooja = try XCTUnwrap(storeB.first { $0.name == "Pooja" })
        XCTAssertFalse(pooja.samples.isEmpty)
        XCTAssertTrue(pooja.samples.allSatisfy { $0.source == "collab-room" && $0.roomId == Self.roomId })
        XCTAssertGreaterThan(SpeakerVoiceprintStore.cosine(pooja.centroid, axis(0)), 0.85)

        // A's card about Ben (bound to Ben's Mac) is never applied on Ben's own Mac.
        XCTAssertNil(storeB.first { $0.linkedDeviceId == "mac-b" })
        let ben = try XCTUnwrap(storeB.first { $0.isSelfProfile })
        XCTAssertEqual(ben.samples.count, 1, "Ben's own Voice ID is untouched")

        // Applying the same payload again changes nothing.
        let again = CollabRoomSpeakerSync.receive(
            payload, sessionDir: b.dir, localDeviceId: "mac-b", voiceprintRoot: b.root, autoSync: true)
        XCTAssertEqual(again, .applied(CollabRoomSpeakerSync.ApplyResult()))
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: b.root), storeB)
    }

    func testPayloadArrivingBeforeFinalTranscriptAppliesOnceReady() throws {
        let b = try makeSession("b-early", doc: roomDoc(localDeviceId: "mac-b"), embeddings: roomEmbeddings())
        let card = RoomSpeakerShareCard(
            speakerId: "S3", name: "Pooja", linkedDeviceId: nil, modelVersion: SpeakerVoiceprintStore.currentModelVersion,
            samples: [RoomSpeakerSharedSample(id: "x", embedding: near(0, cosine: 0.9, via: 6))])
        let payload = CollabRoomSpeakerSyncPayload(roomId: Self.roomId, sourceDeviceId: "mac-a", sourceDisplayName: "Ana", cards: [card])

        XCTAssertEqual(
            CollabRoomSpeakerSync.receive(payload, sessionDir: b.dir, localDeviceId: "mac-b", voiceprintRoot: b.root, autoSync: true),
            .stored)
        XCTAssertEqual(MeetingStore.loadTranscript(in: b.dir)?.speakers.first { $0.id == "S3" }?.displayName, "Speaker 3")

        let prepared = CollabRoomSpeakerSync.prepareLocal(
            sessionDir: b.dir, roomId: Self.roomId, localDeviceId: "mac-b", localDisplayName: "Ben",
            voiceprintRoot: b.root, autoSync: true)
        XCTAssertTrue(prepared.transcriptChanged)
        XCTAssertEqual(MeetingStore.loadTranscript(in: b.dir)?.speakers.first { $0.id == "S3" }?.displayName, "Pooja")
    }

    // MARK: Local Rename Protection

    func testExplicitLocalRenameIsNeverOverwritten() throws {
        var doc = roomDoc(localDeviceId: "mac-b", thirdPartyLabel: "Priya")
        doc.speakerRenames["S3"] = "Priya"
        let b = try makeSession("b-renamed", doc: doc, embeddings: roomEmbeddings())
        try MeetingStore.appendManifestEvent(.speakerRenamed(speakerId: "S3", displayName: "Priya"), in: b.dir)
        CollabRoomSpeakerSync.prepareLocal(
            sessionDir: b.dir, roomId: Self.roomId, localDeviceId: "mac-b", localDisplayName: "Ben",
            voiceprintRoot: b.root, autoSync: true)

        let card = RoomSpeakerShareCard(
            speakerId: "S3", name: "Pooja", modelVersion: SpeakerVoiceprintStore.currentModelVersion,
            samples: [RoomSpeakerSharedSample(id: "x", embedding: near(0, cosine: 0.9, via: 6))])
        let payload = CollabRoomSpeakerSyncPayload(roomId: Self.roomId, sourceDeviceId: "mac-a", sourceDisplayName: "Ana", cards: [card])
        let outcome = CollabRoomSpeakerSync.receive(
            payload, sessionDir: b.dir, localDeviceId: "mac-b", voiceprintRoot: b.root, autoSync: true)
        guard case .applied(let result) = outcome else { return XCTFail("expected applied") }
        XCTAssertTrue(result.renamed.isEmpty)

        let after = try XCTUnwrap(MeetingStore.loadTranscript(in: b.dir))
        XCTAssertEqual(after.speakers.first { $0.id == "S3" }?.displayName, "Priya")
        XCTAssertEqual(after.speakerRenames["S3"], "Priya")
    }

    func testManifestProtectedSpeakerIsSkippedEvenWithPlaceholderName() {
        var doc: MeetingTranscriptDocument? = roomDoc(localDeviceId: "mac-b")
        var entries: [SpeakerVoiceprintStore.Entry] = []
        let card = RoomSpeakerShareCard(
            speakerId: "S3", name: "Pooja", modelVersion: SpeakerVoiceprintStore.currentModelVersion,
            samples: [RoomSpeakerSharedSample(id: "x", embedding: axis(0))])
        let payload = CollabRoomSpeakerSyncPayload(roomId: Self.roomId, sourceDeviceId: "mac-a", sourceDisplayName: "Ana", cards: [card])
        let result = CollabRoomSpeakerSync.apply(
            payload, to: &doc, entries: &entries, localDeviceId: "mac-b", protectedSpeakerIds: ["S3"])
        XCTAssertTrue(result.renamed.isEmpty)
        XCTAssertEqual(doc?.speakers.first { $0.id == "S3" }?.displayName, "Speaker 3")
    }

    // MARK: Device Binding

    func testRoomMacLinksToExistingProfileByVoiceAndMergesCloseMicSample() throws {
        var doc = roomDoc(localDeviceId: "mac-a")
        doc.collab?.participants[1] = CollabParticipantInfo(deviceId: "mac-mayank", displayName: "Mayank", role: .peer)
        let embeddings: [String: [Float]] = ["ROOM_mac-a": axis(4), "ROOM_mac-mayank": near(1, cosine: 0.85, via: 7)]
        let mayankCard = VoiceprintSyncCard(
            id: "mayank-profile", name: "Mayank", role: "Design", colorHex: nil, centroid: near(1, cosine: 0.9, via: 6),
            modelVersion: SpeakerVoiceprintStore.currentModelVersion, updatedAt: "2026-12-01T00:00:00Z")
        let ownVoice = profile("Ana", [axis(4)], isSelf: true)
        var entries = [profile("Mayank K", [axis(1)]), ownVoice]

        let changed = CollabRoomSpeakerSync.bindRoomDevices(
            doc: doc, embeddings: embeddings, roomVoiceCards: ["mac-mayank": mayankCard],
            into: &entries, localDeviceId: "mac-a", now: "2026-12-09T10:00:00Z")

        XCTAssertEqual(changed, ["Mayank K"], "Linked by voice, keeping the local spelling")
        XCTAssertEqual(entries.count, 2)
        let mayank = try XCTUnwrap(entries.first { $0.name == "Mayank K" })
        XCTAssertEqual(mayank.linkedDeviceId, "mac-mayank")
        XCTAssertEqual(mayank.linkedDeviceName, "Mayank")
        XCTAssertEqual(mayank.samples.count, 3, "Voice ID card + close-mic sample")
        XCTAssertTrue(mayank.samples.contains { $0.speakerId == "ROOM_mac-mayank" && $0.source == "collab-room" })
        XCTAssertEqual(mayank.role, "Design")
        XCTAssertEqual(entries.first { $0.isSelfProfile }, ownVoice, "Your Voice ID never changes")

        // Next room: the linked profile is found by device first, even under another name.
        var next = doc
        next.collab?.roomId = "room-5678"
        let nextChanged = CollabRoomSpeakerSync.bindRoomDevices(
            doc: next, embeddings: ["ROOM_mac-mayank": near(1, cosine: 0.8, via: 5)], roomVoiceCards: [:],
            into: &entries, localDeviceId: "mac-a", now: "2026-12-10T10:00:00Z")
        XCTAssertEqual(nextChanged, ["Mayank K"])
        XCTAssertEqual(entries.count, 2)
    }

    func testRoomMacLinksToSameNamedProfileWithoutVoiceprint() {
        var doc = roomDoc(localDeviceId: "mac-a")
        doc.collab?.participants[1] = CollabParticipantInfo(deviceId: "mac-mayank", displayName: "Mayank", role: .peer)
        var entries = [SpeakerVoiceprintStore.Entry(name: "mayank", role: "PM"), profile("Ana", [axis(4)], isSelf: true)]

        CollabRoomSpeakerSync.bindRoomDevices(
            doc: doc, embeddings: ["ROOM_mac-mayank": axis(1)], roomVoiceCards: [:],
            into: &entries, localDeviceId: "mac-a", now: "2026-12-09T10:00:00Z")

        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].linkedDeviceId, "mac-mayank")
        XCTAssertEqual(entries[0].samples.count, 1)
        XCTAssertEqual(entries[0].role, "PM")
    }

    func testRoomMacCreatesNewProfileWhenUnknown() {
        var doc = roomDoc(localDeviceId: "mac-a")
        doc.collab?.participants[1] = CollabParticipantInfo(deviceId: "mac-mayank", displayName: "Mayank", role: .peer)
        var entries = [profile("Ana", [axis(4)], isSelf: true)]
        CollabRoomSpeakerSync.bindRoomDevices(
            doc: doc, embeddings: ["ROOM_mac-mayank": axis(1)], roomVoiceCards: [:],
            into: &entries, localDeviceId: "mac-a", now: "2026-12-09T10:00:00Z")
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.last?.name, "Mayank")
        XCTAssertEqual(entries.last?.linkedDeviceId, "mac-mayank")
    }

    func testPeerCardThatSoundsLikeYouNeverTouchesYourVoiceID() {
        let ownVoice = profile("Ana", [axis(4)], isSelf: true)
        var entries = [ownVoice]
        var doc: MeetingTranscriptDocument? = roomDoc(localDeviceId: "mac-a")
        let cards = [
            // Claims to be "Ana" (same name as your Voice ID) with your voice.
            RoomSpeakerShareCard(
                speakerId: "S3", name: "Ana", modelVersion: SpeakerVoiceprintStore.currentModelVersion,
                samples: [RoomSpeakerSharedSample(id: "x", embedding: near(4, cosine: 0.95, via: 6))]),
            // Bound to this very Mac.
            RoomSpeakerShareCard(
                speakerId: "ROOM_mac-a", name: "Ana", linkedDeviceId: "mac-a",
                modelVersion: SpeakerVoiceprintStore.currentModelVersion,
                samples: [RoomSpeakerSharedSample(id: "y", embedding: axis(7))]),
        ]
        let payload = CollabRoomSpeakerSyncPayload(roomId: Self.roomId, sourceDeviceId: "mac-b", sourceDisplayName: "Ben", cards: cards)
        let result = CollabRoomSpeakerSync.apply(payload, to: &doc, entries: &entries, localDeviceId: "mac-a")
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(entries, [ownVoice])
    }

    func testMultiMicParticipantsUseDeviceBoundProfiles() {
        var doc = roomDoc(localDeviceId: "mac-a")
        doc.collab?.participants[1] = CollabParticipantInfo(deviceId: "mac-mayank", displayName: "Mayank", role: .peer)
        let layout = MeetingCollabSessionLayout(
            sessionID: "s", title: "t", createdAt: "", endedAt: nil, languageMode: .auto, collab: doc.collab!,
            roomTracks: [], systemTracks: [], exclusions: [], speakerRenames: [:], peerTimelines: [])
        var sharedByMayank = SpeakerVoiceprintStore.VoiceSample(label: "Shared", embedding: axis(2))
        sharedByMayank.syncedFrom = "Mayank"
        sharedByMayank.source = "collab-room"
        let entries = [
            profile("Mayank K", [axis(1)], linkedDeviceId: "mac-mayank"),
            profile("Mayank", [axis(3)], linkedDeviceId: "mac-other"),
            SpeakerVoiceprintStore.Entry(name: "Pooja", samples: [sharedByMayank]),
        ]
        let participants = layout.participants(voiceprintEntries: entries)
        let mayank = participants.first { $0.deviceId == "mac-mayank" }
        XCTAssertEqual(mayank?.voiceprints.count, 2, "centroid + sample of the linked profile only")
        XCTAssertTrue(mayank?.voiceprints.allSatisfy { SpeakerVoiceprintStore.cosine($0, axis(1)) > 0.99 } ?? false)
    }

    // MARK: Opt-Out

    func testOptOutIgnoresIncomingCardsAndSharesNothing() throws {
        let b = try makeSession("b-optout", doc: roomDoc(localDeviceId: "mac-b"), embeddings: roomEmbeddings())
        SpeakerVoiceprintStore.save([profile("Pooja", [axis(0)])], root: b.root)
        let before = SpeakerVoiceprintStore.load(root: b.root)

        let prepared = CollabRoomSpeakerSync.prepareLocal(
            sessionDir: b.dir, roomId: Self.roomId, localDeviceId: "mac-b", localDisplayName: "Ben",
            voiceprintRoot: b.root, autoSync: false)
        XCTAssertNil(prepared.payload)

        let card = RoomSpeakerShareCard(
            speakerId: "S3", name: "Someone", modelVersion: SpeakerVoiceprintStore.currentModelVersion,
            samples: [RoomSpeakerSharedSample(id: "x", embedding: axis(7))])
        let payload = CollabRoomSpeakerSyncPayload(roomId: Self.roomId, sourceDeviceId: "mac-a", sourceDisplayName: "Ana", cards: [card])
        XCTAssertEqual(
            CollabRoomSpeakerSync.receive(payload, sessionDir: b.dir, localDeviceId: "mac-b", voiceprintRoot: b.root, autoSync: false),
            .ignored)
        XCTAssertNil(CollabRoomSpeakerSyncState.load(in: b.dir))
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: b.root), before)
        XCTAssertEqual(MeetingStore.loadTranscript(in: b.dir)?.speakers.first { $0.id == "S3" }?.displayName, "Speaker 3")
    }

    func testConfigDefaultsAutoSyncOnAndDecodesLegacyConfig() throws {
        let legacy = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertTrue(legacy.collabAutoSyncRoomSpeakers)
        let off = try JSONDecoder().decode(Config.self, from: Data(#"{"collabAutoSyncRoomSpeakers": false}"#.utf8))
        XCTAssertFalse(off.collabAutoSyncRoomSpeakers)
    }

    // MARK: Merging

    func testMergeDedupesNearIdenticalAndEvictsSharedSamplesFirst() {
        var entry = profile("Pooja", (0..<SpeakerVoiceprintStore.maxSamplesPerProfile).map { i in
            near(0, cosine: 0.5 + Float(i) * 0.01, via: 1 + i % 7)
        })
        entry.samples[3].source = "collab-room"
        let firstLocal = entry.samples[0].id

        let duplicate = SpeakerVoiceprintStore.VoiceSample(id: "dup", label: "", embedding: entry.samples[5].embedding)
        XCTAssertEqual(CollabRoomSpeakerSync.mergeSamples([duplicate], into: &entry), 0)

        let fresh = SpeakerVoiceprintStore.VoiceSample(id: "fresh", label: "", embedding: axis(7), source: "collab-room")
        XCTAssertEqual(CollabRoomSpeakerSync.mergeSamples([fresh], into: &entry), 1)
        XCTAssertEqual(entry.samples.count, SpeakerVoiceprintStore.maxSamplesPerProfile)
        XCTAssertEqual(entry.samples.first?.id, firstLocal, "Locally recorded samples outlive shared ones")
        XCTAssertFalse(entry.samples.contains { $0.id == "Pooja-3" })

        let wrongDims = SpeakerVoiceprintStore.VoiceSample(id: "cam", label: "", embedding: [1, 0, 0])
        XCTAssertEqual(CollabRoomSpeakerSync.mergeSamples([wrongDims], into: &entry), 0)
    }

    // MARK: Codable & Wire

    func testLegacyVoiceprintsDecodeWithoutDeviceLinks() throws {
        let legacy = """
        [{"id":"p1","name":"Pooja","centroid":[1,0],"samples":[{"id":"s1","label":"Meeting sample","embedding":[1,0],"createdAt":"2025-01-01T00:00:00Z"}],"sampleCount":1,"updatedAt":"2025-01-01T00:00:00Z"}]
        """
        let entries = try JSONDecoder().decode([SpeakerVoiceprintStore.Entry].self, from: Data(legacy.utf8))
        XCTAssertEqual(entries.count, 1)
        XCTAssertNil(entries[0].linkedDeviceId)
        XCTAssertNil(entries[0].linkedDeviceName)
        XCTAssertNil(entries[0].samples[0].source)
        XCTAssertNil(entries[0].samples[0].roomId)

        let reencoded = String(decoding: try JSONEncoder().encode(entries), as: UTF8.self)
        XCTAssertFalse(reencoded.contains("linkedDeviceId"), "Unlinked profiles stay byte-compatible")

        var linked = entries[0]
        linked.linkedDeviceId = "mac-mayank"
        linked.linkedDeviceName = "Mayank"
        let roundTrip = try JSONDecoder().decode(SpeakerVoiceprintStore.Entry.self, from: JSONEncoder().encode(linked))
        XCTAssertEqual(roundTrip.linkedDeviceId, "mac-mayank")
        XCTAssertEqual(roundTrip.linkedDeviceName, "Mayank")
    }

    func testRoomSpeakerSyncWireRoundTripAndOlderPeersSkipUnknownRoomMessages() throws {
        let payload = CollabRoomSpeakerSyncPayload(
            roomId: Self.roomId, sourceDeviceId: "mac-a", sourceDisplayName: "Ana",
            cards: [RoomSpeakerShareCard(
                speakerId: "S3", name: "Pooja", role: "Eng", colorHex: "#e85a34", linkedDeviceId: nil,
                modelVersion: SpeakerVoiceprintStore.currentModelVersion,
                samples: [RoomSpeakerSharedSample(id: "a", embedding: axis(0))])])
        let message = CollabMessage.room(.roomSpeakerSync(payload))
        XCTAssertEqual(try CollabMessage.decode(message.encoded()), message)
        XCTAssertEqual(message.kind, "room.roomSpeakerSync")

        // What an older Mac sees: a room message case it doesn't know fails to decode, and
        // `CollabRoomLink` skips frames that fail to decode instead of dropping the link.
        let future = Data(#"{"room":{"_0":{"somethingNew":{"x":1}}}}"#.utf8)
        XCTAssertThrowsError(try CollabRoomWire.decode(type: CollabFrameType.control.rawValue, payload: future))
    }

    func testSanitizedPayloadDropsInvalidCards() {
        let payload = CollabRoomSpeakerSyncPayload(
            roomId: Self.roomId, sourceDeviceId: "MAC-A", sourceDisplayName: "Ana\n",
            cards: [
                RoomSpeakerShareCard(speakerId: "S1", name: "Speaker 1", modelVersion: "wespeaker-v1",
                                     samples: [RoomSpeakerSharedSample(id: "a", embedding: axis(0))]),
                RoomSpeakerShareCard(speakerId: "S2", name: "Pooja", modelVersion: "wespeaker-v1",
                                     samples: [RoomSpeakerSharedSample(id: "a", embedding: [.nan, 1])]),
                RoomSpeakerShareCard(speakerId: "S3", name: "Priya", modelVersion: "wespeaker-v1",
                                     samples: [RoomSpeakerSharedSample(id: "a", embedding: [3, 4])]),
            ]).sanitized()
        XCTAssertEqual(payload?.sourceDeviceId, "mac-a")
        XCTAssertEqual(payload?.sourceDisplayName, "Ana")
        XCTAssertEqual(payload?.cards.map(\.name), ["Priya"])
        XCTAssertEqual(payload?.cards.first?.samples.first?.embedding, [0.6, 0.8])
    }
}
