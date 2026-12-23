import AppKit
import Foundation
import SwiftUI
import XCTest

@testable import yap_helper

/// What a sealed Ambient conversation leaves outside the vault about whose voices were in it, and who
/// may share voices with a nearby Mac while People & Voices is locked.
final class AmbientVoiceTracesTests: XCTestCase {
    private typealias Store = SpeakerVoiceprintStore
    private var tmp: URL!
    private var root: URL { tmp.appendingPathComponent("Meetings", isDirectory: true) }
    private let backend = SoftwareVaultBackend()

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yap-traces-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func axis(_ i: Int, leaning j: Int? = nil) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        v[i] = 1
        if let j { v[j] = 0.4 }
        return Store.normalize(v)
    }

    /// Each speaker says twenty clean seconds.
    private func session(_ id: String, _ voices: [String: [Float]], isAmbient: Bool, title: String = "Doctor’s visit") throws -> URL {
        var clock = 0.0
        var segments: [MeetingSegment] = []
        for speaker in voices.keys.sorted() {
            for n in 0..<2 {
                let word = MeetingWord(text: "xylophone", start: clock, end: clock + 10, speakerId: speaker)
                segments.append(MeetingSegment(
                    id: "\(speaker)-\(n)", speakerId: speaker, speakerLabel: speaker, start: clock, end: clock + 10, text: "xylophone", words: [word]))
                clock += 11
            }
        }
        var doc = MeetingTranscriptDocument(
            id: id, title: title, createdAt: "2026-12-22T10:00:00Z", captureMode: .singleMic,
            speakers: voices.keys.sorted().enumerated().map { n, speaker in
                MeetingSpeaker(
                    id: speaker, displayName: "Speaker \(n + 1)", isYou: false, totalSpeakingSeconds: 20, turnCount: 2, embedding: voices[speaker])
            }, segments: segments)
        doc.isAmbient = isAmbient
        try MeetingStore.createSession(id: id, title: title, captureMode: .singleMic, languageMode: .auto, root: root)
        let dir = MeetingStore.sessionDirectory(id: id, root: root)
        try MeetingStore.saveTranscript(doc, in: dir)
        return dir
    }

    private var sort: SpeakerSort { SpeakerSort(root: root) }
    private func person(_ name: String) -> Store.Entry? { Store.load(root: root).first { $0.name == name } }

    /// Every file under the folder of meetings that is not in `dir`, and the ledger, as text.
    private func outside(_ dir: URL) throws -> [String: String] {
        var out: [String: String] = [:]
        let files = try XCTUnwrap(FileManager.default.enumerator(at: tmp, includingPropertiesForKeys: nil))
        let sealed = dir.resolvingSymlinksInPath().path + "/"
        for case let file as URL in files where !file.resolvingSymlinksInPath().path.hasPrefix(sealed) {
            guard let data = try? Data(contentsOf: file) else { continue }
            out[file.lastPathComponent] = String(decoding: data, as: UTF8.self)
        }
        return out
    }

    // MARK: Sealing

    func testSealingTakesWhatWasLearnedFromTheConversationWithIt() throws {
        let dir = try session("amb-1", ["S1": axis(1), "S2": axis(2), "S3": axis(3)], isAmbient: true)
        _ = try session("call-1", ["S1": axis(1, leaning: 5)], isAmbient: false, title: "Budget")
        // Priya is known from a call as well, Zoe from here alone, and Quentin by name only.
        _ = try sort.assign("call-1:S1", to: "Priya", by: .user, enrollingVoice: true)
        _ = try sort.assign("amb-1:S1", to: "Priya", by: .user, enrollingVoice: true)
        _ = try sort.assign("amb-1:S2", to: "Zoe", by: .user, enrollingVoice: true)
        _ = try sort.assign("amb-1:S3", to: "Quentin", by: .user, creatingProfile: true)
        XCTAssertEqual(person("Priya")?.samples.map(\.fromAmbient), [nil, true])
        XCTAssertEqual(person("Quentin")?.ambientSessionId, "amb-1")
        let zoe = try XCTUnwrap(person("Zoe"))
        PeopleVoicesStore(root: root).note(profileId: zoe.id, wasRight: true, voice: "amb-1:S2")
        PeopleVoicesStore(root: root).note(profileId: zoe.id, wasRight: true, voice: "call-1:S1")
        // How they talk, and what an iPhone has been told of them.
        var habits = SpeakerAdaptationProfile(id: try XCTUnwrap(person("Priya")).id, name: "Priya")
        var heard = SpeakerAdaptationProfile.Observation(sessionId: "amb-1", at: "2026-12-22T10:00:00Z", cleanSeconds: 20, words: 2)
        heard.terms = [.init(text: "xylophone", count: 3, heardConfidence: 1)]
        habits.observe(heard)
        try JSONEncoder().encode([habits]).write(to: root.appendingPathComponent(SpeakerAdaptationStore.fileName))
        _ = try PhoneSyncVoiceprintLedger(root: root).update(from: "iPhone") { $0 }
        XCTAssertTrue(try outside(dir)[PhoneSyncVoiceprintLedger.fileName]?.contains("Zoe") == true)

        try AmbientVault.sealSession(in: dir, backend: backend)
        XCTAssertNil(person("Zoe"))
        XCTAssertNil(person("Quentin"))
        let priya = try XCTUnwrap(person("Priya"))
        XCTAssertEqual(priya.samples.map(\.meetingId), ["call-1"])
        XCTAssertEqual(priya.centroid, priya.samples[0].embedding, "nothing of the other voice is left in the average")
        XCTAssertEqual(Array(PeopleVoicesStore(root: root).load().answers.keys), [])
        for (name, text) in try outside(dir) {
            for trace in ["Doctor", "amb-1", "Zoe", "Quentin", "xylophone"] where name != "transcript.json" && name != "live.jsonl" {
                // The call has the same made-up word in it.
                if trace == "xylophone", !name.hasPrefix("speaker-adaptation") { continue }
                XCTAssertFalse(text.contains(trace), "\(trace) in \(name)")
            }
        }
        // Nor does an answer in the call bring a voice back.
        XCTAssertFalse(try outside(dir)[SpeakerOperationJournal.fileName]?.contains("amb-1") == true)
    }

    /// The profile was learned, synced and sealed within one second, and dates count seconds.
    func testTheIPhonesCopyChangesThoughTheDateDoesNot() throws {
        let stamp = "2026-12-22T10:00:00Z"
        let ambient = Store.VoiceSample(label: "Doctor’s visit", meetingId: "amb-1", speakerId: "S1", embedding: axis(1), fromAmbient: true)
        let call = Store.VoiceSample(label: "Budget", meetingId: "call-1", speakerId: "S1", embedding: axis(1, leaning: 5))
        let entry = Store.Entry(id: "p", name: "Priya", samples: [call], updatedAt: stamp).keeping([call, ambient], stamp: stamp)
        try Store.saveThrowing([entry], root: root)
        let ledger = PhoneSyncVoiceprintLedger(root: root)
        let file = root.appendingPathComponent(PhoneSyncVoiceprintLedger.fileName)
        for isFromAnEarlierYap in [false, true] {
            try Store.saveThrowing([entry], root: root)
            try? FileManager.default.removeItem(at: file)
            let before = try XCTUnwrap(ledger.update(from: "iPhone") { $0 }.first)
            XCTAssertEqual(try ledger.update(from: "iPhone") { $0 }.first, before, "nothing changed")
            if isFromAnEarlierYap {
                var items = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
                items[0]["profileDigest"] = nil
                try JSONSerialization.data(withJSONObject: items).write(to: file)
                XCTAssertEqual(try ledger.update(from: "iPhone") { $0 }.first, before)
            }
            try Store.saveThrowing([entry.withoutSamples(from: ["amb-1"], stamp: stamp)], root: root)
            try ledger.refresh()
            let item = try XCTUnwrap(JSONDecoder().decode([PhoneSyncVoiceprintLedger.Item].self, from: Data(contentsOf: file)).first)
            XCTAssertEqual(item.profileUpdatedAt, stamp)
            XCTAssertEqual(item.record.embedding, call.embedding)
            XCTAssertNotEqual(item.record.embedding, before.embedding)
            // So it wins over what the iPhone has, whichever way round they meet.
            XCTAssertEqual(item.record.syncVersion, before.syncVersion + 1)
            XCTAssertEqual(YapVoiceprintMerge.merge(before, item.record), item.record)
        }
    }

    /// An iPhone's voice joins samples that are here: the profile is then not what was agreed, and
    /// that is no change made on this Mac.
    func testAVoiceMixedWithAnIPhonesIsNotNewsAtEverySync() throws {
        try Store.saveThrowing([Store.Entry(id: "p", name: "Priya", samples: [.init(label: "Budget", embedding: axis(1))], updatedAt: "2026-12-22T10:00:00Z")], root: root)
        let ledger = PhoneSyncVoiceprintLedger(root: root)
        var theirs = try XCTUnwrap(ledger.update(from: "iPhone") { $0 }.first)
        (theirs.embedding, theirs.syncVersion) = (axis(1, leaning: 5), 7)
        let agreed = try ledger.update(from: "iPhone") { YapVoiceprintMerge.merge($0, [theirs]) }
        XCTAssertEqual(person("Priya")?.samples.count, 2)
        for _ in 0..<2 { XCTAssertEqual(try ledger.update(from: "iPhone") { $0 }, agreed) }
    }

    func testASampleFromBeforeItWasNotedGoesToo() throws {
        let dir = try session("amb-1", ["S1": axis(1)], isAmbient: true)
        // As an older Yap wrote it.
        try Store.saveThrowing([
            Store.Entry(name: "Zoe", samples: [.init(label: "Doctor’s visit", meetingId: "amb-1", speakerId: "S1", embedding: axis(1))]),
            Store.Entry(name: "Ana", notes: "Runs design", samples: [.init(label: "Doctor’s visit", meetingId: "amb-1", speakerId: "S2", embedding: axis(2))]),
        ], root: root)
        _ = try AmbientVault.encryptAllPlaintextAmbientSessions(root: root, backend: backend)
        XCTAssertTrue(AmbientVault.isSessionEncrypted(in: dir))
        let left = Store.load(root: root)
        // What the user wrote about somebody is theirs, and stays.
        XCTAssertEqual(left.map(\.name), ["Ana"])
        XCTAssertEqual(left[0].notes, "Runs design")
        XCTAssertFalse(left[0].hasVoiceprint)
    }

    func testWhatCouldNotBeForgottenIsForgottenLaterAndNotShownMeanwhile() throws {
        let dir = try session("amb-1", ["S1": axis(1)], isAmbient: true)
        _ = try session("call-1", ["S1": axis(1)], isAmbient: false, title: "Budget")
        _ = try sort.assign("amb-1:S1", to: "Zoe", by: .user, enrollingVoice: true)
        let voices = try Data(contentsOf: Store.fileURL(root: root))
        try AmbientVault.sealSession(in: dir, backend: backend)
        XCTAssertNil(person("Zoe"))
        // Yap ended before it got to that.
        try voices.write(to: Store.fileURL(root: root))
        let desk = QuickSortDesk(root: root)
        XCTAssertNil(desk.load(includingAmbient: false).people.first)
        XCTAssertEqual(desk.load(includingAmbient: true).people.first?.entry.samples, [])
        XCTAssertNil(desk.load(includingAmbient: true).cards.first?.suggestion)
        XCTAssertTrue(AmbientVoiceTraces.sweep(root: root))
        XCTAssertNil(person("Zoe"))
    }

    func testCopiesKeptForUndoInAnotherMeetingAndOfDeletedConversationsGoToo() throws {
        let dir = try session("amb-1", ["S1": axis(1)], isAmbient: true)
        let call = try session("call-1", ["S1": axis(1, leaning: 5)], isAmbient: false, title: "Budget")
        let done = try sort.assign("call-1:S1", to: "Priya", by: .user, enrollingVoice: true)
        // As an older Yap wrote it, when the Ambient voice made room for the one from the call.
        var operation = done
        let sample = Store.VoiceSample(label: "Doctor’s visit", meetingId: "amb-1", speakerId: "S1", embedding: axis(1))
        operation.inverse?.displacedVoices = [.init(index: 0, sample: sample, replacedBy: nil)]
        SpeakerOperationJournal.erase(in: call)
        try SpeakerOperationJournal.append(operation, in: call)
        try AmbientVault.sealSession(in: dir, backend: backend)
        let journal = SpeakerOperationJournal.load(in: call)
        XCTAssertEqual(journal.map(\.operationId), [done.operationId])
        XCTAssertEqual(journal[0].inverse?.displacedVoices, [])
        XCTAssertEqual(journal[0].inverse?.transcript, done.inverse?.transcript)
        XCTAssertFalse(try outside(dir)[SpeakerOperationJournal.fileName]?.contains("Doctor") == true)
        _ = try sort.undo(done.operationId, by: .user)
        XCTAssertNil(person("Priya"))

        let old = try session("amb-2", ["S1": axis(3)], isAmbient: true)
        _ = try sort.assign("amb-2:S1", to: "Zoe", by: .user, enrollingVoice: true)
        try FileManager.default.removeItem(at: old)
        AmbientVoiceTraces.sweep(root: root)
        XCTAssertNotNil(person("Zoe"), "with the vault off, she is still known")
        AmbientVoiceTraces.sweep(root: root, includingDeleted: true)
        XCTAssertNil(person("Zoe"))
    }

    func testNothingIsLearnedFromASealedConversation() throws {
        let dir = try session("amb-1", ["S1": axis(1)], isAmbient: true)
        try AmbientVault.sealSession(in: dir, backend: backend)
        Store.enroll(name: "Zoe", embedding: axis(1), sourceLabel: "Doctor’s visit", meetingId: "amb-1", speakerId: "S1", root: root)
        Store.upsertSelfSample(name: "Raj", embedding: axis(1), label: "Doctor’s visit", meetingId: "amb-1", speakerId: "S1", root: root)
        XCTAssertEqual(Store.enrollTurnSamples(name: "Zoe", embeddings: [axis(1)], meetingId: "amb-1", speakerId: "S1", root: root), 0)
        for voice in [axis(1), nil] {
            MeetingStore.enrollRenamedSpeakerVoiceprint(
                name: "Zoe", embedding: voice, markAsSelf: false, sourceLabel: "Doctor’s visit", meetingId: "amb-1", speakerId: "S1", root: root)
        }
        XCTAssertTrue(Store.load(root: root).isEmpty)
    }

    // MARK: Sync History

    func testSyncHistoryKeepsNoCopyOfASealedVoiceAndCanStillTakeAChangeBack() throws {
        let dir = try session("amb-1", ["S1": axis(1), "S2": axis(2)], isAmbient: true)
        _ = try session("call-1", ["S1": axis(1, leaning: 5)], isAmbient: false, title: "Budget")
        _ = try sort.assign("call-1:S1", to: "Priya", by: .user, enrollingVoice: true)
        _ = try sort.assign("amb-1:S1", to: "Priya", by: .user, enrollingVoice: true)
        _ = try sort.assign("amb-1:S2", to: "Zoe", by: .user, enrollingVoice: true)
        let ledger = SyncProvenanceLedger.forMeetings(root), targets = SyncLedgerTargets.files(meetingsRoot: root)
        func card(_ name: String, _ voice: [Float]) -> VoiceprintSyncCard {
            VoiceprintSyncCard(
                id: "card-\(name)", name: name, role: nil, colorHex: nil, centroid: voice, modelVersion: Store.currentModelVersion, updatedAt: "")
        }
        let result = VoiceprintSyncEngine.receive(
            [card("Priya", axis(1, leaning: 7))], from: SyncPeer(id: "mac", name: "Ana’s Mac", kind: .mac), accepted: true, root: root)
        XCTAssertEqual(result.samplesAdded, ["Priya"])
        // Zoe is in no receipt but as what a sync took away.
        let entries = Store.load(root: root)
        try ledger.record(
            peer: SyncPeer(id: "phone", name: "iPhone", kind: .iPhone),
            items: SyncLedgerDiff.people(from: entries, to: entries.filter { $0.name != "Zoe" }), protocolVersion: "1", deviceId: "me", deviceName: "Mac")
        let kept = ledger.directory
        func copies() throws -> String {
            try FileManager.default.contentsOfDirectory(at: kept, includingPropertiesForKeys: nil).compactMap { try? String(contentsOf: $0, encoding: .utf8) }
                .joined()
        }
        XCTAssertTrue(try copies().contains("Doctor") && copies().contains("Zoe"))

        try AmbientVault.sealSession(in: dir, backend: backend)
        let left = try copies()
        for trace in ["Doctor", "amb-1", "Zoe"] { XCTAssertFalse(left.contains(trace), trace) }
        XCTAssertEqual(person("Priya")?.samples.count, 2)

        // What the sync brought is still what it was, and goes back out by itself.
        let receipt = try XCTUnwrap(try ledger.history().first { $0.peer.id == "mac" })
        XCTAssertEqual(ledger.editedSince(receipt, targets: targets), [])
        XCTAssertEqual(try ledger.revert(receipt.syncId, items: nil, targets: targets).applied.count, 1)
        XCTAssertEqual(person("Priya")?.samples.map(\.meetingId), ["call-1"])
    }

    func testSealingDeletesCopiesNoReceiptSpeaksOf() throws {
        let dir = try session("amb-1", ["S1": axis(1)], isAmbient: true)
        _ = try sort.assign("amb-1:S1", to: "Zoe", by: .user, enrollingVoice: true)
        let folder = SyncProvenanceLedger.forMeetings(root).directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Yap ended after the copy was written and before its receipt was.
        let copy = folder.appendingPathComponent("sync-\(UUID().uuidString.lowercased()).json")
        try Data(contentsOf: Store.fileURL(root: root)).write(to: copy)
        XCTAssertTrue(try String(contentsOf: copy, encoding: .utf8).contains("Zoe"))
        // While it cannot be deleted that is said, and it is tried again.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        try AmbientVault.sealSession(in: dir, backend: backend)
        XCTAssertFalse(AmbientVoiceTraces.sweep(root: root))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertTrue(AmbientVoiceTraces.sweep(root: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    // MARK: People & Voices, and Sharing

    func testWithTheVaultOnNothingFromAmbientIsShownOrShared() async throws {
        _ = try session("amb-1", ["S1": axis(1), "S2": axis(2)], isAmbient: true)
        _ = try session("call-1", ["S1": axis(1, leaning: 5)], isAmbient: false, title: "Budget")
        _ = try sort.assign("call-1:S1", to: "Priya", by: .user, enrollingVoice: true)
        _ = try sort.assign("amb-1:S1", to: "Priya", by: .user, enrollingVoice: true)
        _ = try sort.assign("amb-1:S2", to: "Zoe", by: .user, enrollingVoice: true)
        let desk = QuickSortDesk(root: root)
        XCTAssertEqual(Set(desk.load(includingAmbient: true).people.map(\.name)), ["Priya", "Zoe"])
        // Not sealed yet, and left alone all the same.
        let people = desk.load(includingAmbient: false).people
        XCTAssertEqual(people.map(\.name), ["Priya"])
        XCTAssertEqual(people[0].entry.samples.map(\.meetingId), ["call-1"])
        XCTAssertFalse("\(people)".contains("Doctor"))

        XCTAssertEqual(Set(AmbientVoiceTraces.shareable(root: root, isVaultOn: false).map(\.name)), ["Priya", "Zoe"])
        let shared = AmbientVoiceTraces.shareable(root: root, isVaultOn: true)
        XCTAssertEqual(shared.map(\.name), ["Priya"])
        XCTAssertEqual(shared[0].centroid, people[0].entry.samples[0].embedding)
    }

    private func review() -> VoiceprintSyncReview {
        let card = VoiceprintSyncCard(
            id: "c", name: "Priya", role: nil, colorHex: nil, centroid: axis(1), modelVersion: Store.currentModelVersion, updatedAt: "")
        return VoiceprintSyncReview(
            peerName: "Ana’s Mac", peerTrusted: true, incoming: VoiceprintSyncEngine.diff(remote: [card], local: []), outgoing: [card], selfProfileId: nil)
    }

    func testVoicesAreSharedOnlyWhileThePageIsOpen() {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false)
        gate.authenticate = { $0(true) }
        let selection = VoiceprintSyncSelection()
        var answers: [VoiceprintSyncSelection.Choice?] = []
        let ids: Set<String> = ["c"]
        // Until somebody says that it is open, it is not.
        selection.ask(review()) { answers.append($0) }
        XCTAssertEqual(answers.count, 1)
        XCTAssertNil(answers[0])

        selection.isShut = { gate.isShut }
        selection.ask(review()) { answers.append($0) }
        XCTAssertTrue(selection.choose(pullIds: ids, pushIds: ids))
        XCTAssertEqual(answers.last??.pull.map(\.name), ["Priya"])
        XCTAssertEqual(answers.last??.push.map(\.name), ["Priya"])
        XCTAssertFalse(selection.choose(pullIds: ids, pushIds: ids), "once")

        // Any of them, between the list being shown and "Sync".
        for shut in [{ gate.setVaultOn(true) }, { gate.setScreenLocked(true) }, { gate.setUserAway(true) }] {
            gate.setScreenLocked(false)
            gate.setUserAway(false)
            gate.setVaultOn(false)
            selection.ask(review()) { answers.append($0) }
            shut()
            XCTAssertFalse(selection.choose(pullIds: ids, pushIds: ids))
            XCTAssertNil(answers.last as? VoiceprintSyncSelection.Choice)
            XCTAssertFalse(selection.isWaiting)
        }
        XCTAssertEqual(answers.count, 5)
    }

    @MainActor
    func testTheServiceTakesNothingAndLeavesTheListWhenItIsShut() {
        let store = AppStore(config: Config(), state: DaemonState())
        let service = CollabService(directory: tmp.appendingPathComponent("collab"))
        service.attach(store: store)
        defer { service.shutdown() }
        // Nobody has told it that the page is open.
        service.startVoiceprintSync(peerId: "x")
        XCTAssertEqual(store.voiceprintSyncPhase, .idle)
        store.voiceprintSyncPhase = .review(review())
        service.applyVoiceprintSync(pullIds: ["c"], pushIds: ["c"])
        XCTAssertEqual(store.voiceprintSyncPhase, .idle)
    }

    @MainActor
    func testTheSheetClosesItsListWhenTheVaultShutsAgain() async throws {
        let store = AppStore(config: Config(), state: DaemonState())
        let gate = store.peopleVoices.gate
        gate.setScreenLocked(false)
        gate.setUserAway(false)
        gate.authenticate = { $0(true) }
        gate.setVaultOn(true)
        gate.unlock()
        XCTAssertFalse(gate.isShut)
        store.voiceprintSyncPhase = .review(review())
        var cancelled = 0
        store.onCancelVoiceprintSync = {
            cancelled += 1
            store.voiceprintSyncPhase = .idle
        }
        let host = NSHostingView(rootView: VoiceprintSyncSheet(store: store) {})
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 470), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(cancelled, 0)
        gate.leave()
        XCTAssertTrue(gate.isShut)
        for _ in 0..<100 where cancelled == 0 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(store.voiceprintSyncPhase, .idle)
    }

    private func connected() async throws -> (host: CollabSecureChannel, joiner: CollabSecureChannel) {
        let (hostTransport, joinerTransport) = InMemoryCollabTransport.makePair()
        async let hosting = CollabSecureChannel.establish(role: .responder, transport: hostTransport, staticKey: CollabIdentity.generate().staticKey)
        let joiner = try await CollabSecureChannel.establish(role: .initiator, transport: joinerTransport, staticKey: CollabIdentity.generate().staticKey)
        return (try await hosting, joiner)
    }

    /// The vault shuts while another Mac is connected: neither what it asks for nor what it sends
    /// gets through any more, though nobody has locked the screen.
    @MainActor
    func testEveryRequestOnAnOpenConnectionIsAskedOfTheVaultAnew() async throws {
        Store.enroll(name: "Priya", embedding: axis(1), root: root)
        let root = root, card = review().outgoing[0]
        for sends in [false, true] {
            let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false)
            gate.authenticate = { $0(true) }
            gate.setVaultOn(true)
            gate.unlock()
            let (host, joiner) = try await connected()
            let serving = Task {
                try await VoiceprintSyncEngine.serve(channel: host, peerName: "Ana’s Mac", root: root, isShut: { await MainActor.run { gate.isShut } })
            }
            let cards = try await VoiceprintSyncEngine.fetchRemoteCards(channel: joiner)
            XCTAssertEqual(cards.map(\.name), ["Priya"])
            gate.leave()
            XCTAssertFalse(gate.isScreenLocked || gate.isUserAway)
            do {
                if sends { _ = try await VoiceprintSyncEngine.push([card], channel: joiner) } else { _ = try await VoiceprintSyncEngine.fetchRemoteCards(channel: joiner) }
                XCTFail("a locked Mac answered")
            } catch {}
            let result = await serving.result
            XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? CollabError, .denied("People & Voices is locked.")) }
        }
        XCTAssertEqual(try SyncProvenanceLedger.forMeetings(root).history().count, 0, "not even held")
    }

    func testVoicesReadWhileTheVaultShutsDoNotLeave() async throws {
        Store.enroll(name: "Priya", embedding: axis(1), root: root)
        final class Answers: @unchecked Sendable {
            private let lock = NSLock()
            private var asked = 0
            func next() -> Bool { lock.withLock { asked += 1; return asked > 1 } }
        }
        let (host, joiner) = try await connected(), root = root, answers = Answers()
        let serving = Task { try await VoiceprintSyncEngine.serve(channel: host, peerName: "Ana’s Mac", root: root, isShut: { answers.next() }) }
        do {
            _ = try await VoiceprintSyncEngine.fetchRemoteCards(channel: joiner)
            XCTFail("voices left")
        } catch {}
        let result = await serving.result
        XCTAssertThrowsError(try result.get())
    }

    func testNoAnswerLeavesWhenTheVaultShutsWhileVoicesAreTaken() async throws {
        let (host, joiner) = try await connected(), root = root, card = review().outgoing[0]
        let ledger = SyncProvenanceLedger.forMeetings(root), told = expectation(description: "told")
        told.isInverted = true
        // Shut from the moment the cards are in the ledger, and so not yet when they arrive.
        let serving = Task {
            try await VoiceprintSyncEngine.serve(
                channel: host, peerName: "Ana’s Mac", root: root, idleTimeout: 5, isShut: { (try? ledger.history().isEmpty) == false }
            ) { _ in told.fulfill() }
        }
        do {
            let answer = try await VoiceprintSyncEngine.push([card], channel: joiner)
            XCTFail("a locked Mac answered \(answer)")
        } catch {}
        let result = await serving.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? CollabError, .denied("People & Voices is locked.")) }
        XCTAssertEqual(try ledger.history().map(\.status), [.needsReview], "it shut after they were taken")
        await fulfillment(of: [told], timeout: 0.1)
    }

    @MainActor
    func testRelockingClosesBothSidesAtOnceAndLeavesOtherConnectionsAlone() async throws {
        final class Line: CollabTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var closed = false
            var isClosed: Bool { lock.withLock { closed } }
            let inner: CollabTransport
            init(_ inner: CollabTransport) { self.inner = inner }
            func send(_ data: Data) async throws { try await inner.send(data) }
            func receive() async throws -> Data { try await inner.receive() }
            func close() {
                lock.withLock { closed = true }
                inner.close()
            }
        }
        func inbound() async throws -> (Line, CollabSecureChannel) {
            let (a, b) = InMemoryCollabTransport.makePair()
            let line = Line(a)
            async let hosting = CollabSecureChannel.establish(role: .responder, transport: line, staticKey: CollabIdentity.generate().staticKey)
            _ = try await CollabSecureChannel.establish(role: .initiator, transport: b, staticKey: CollabIdentity.generate().staticKey)
            return (line, try await hosting)
        }
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false)
        gate.authenticate = { $0(true) }
        gate.setVaultOn(true)
        gate.unlock()
        let service = CollabService(directory: tmp.appendingPathComponent("collab"))
        service.voiceSharing.isShut = { gate.isShut }
        gate.watch { if $0 { service.cancelVoiceprintSync() } }
        let (voices, voiceChannel) = try await inbound(), (room, roomChannel) = try await inbound()
        let joining = Line(InMemoryCollabTransport.makePair().0)
        service.hostChannels = ["voices": voiceChannel, "room": roomChannel]
        XCTAssertTrue(service.admitVoiceHost("voices"))
        service.syncTransport = joining
        gate.leave()
        // Right away, without waiting for a task to run.
        XCTAssertTrue(voices.isClosed)
        XCTAssertTrue(joining.isClosed)
        XCTAssertFalse(room.isClosed)
        XCTAssertTrue(service.voiceHosts.isEmpty)
        XCTAssertNil(service.syncTransport)
        XCTAssertFalse(service.admitVoiceHost("late"), "nor is another one let in")
        XCTAssertTrue(service.voiceHosts.isEmpty)
    }

    /// The parts of the app that hold it together.
    func testTheAppTellsTheServiceAndTheHubClosesTheSheet() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/yap-helper")
        func source(_ path: String) throws -> String { try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8) }
        let app = try source("App.swift")
        for line in [
            "collab.voiceSharing.isShut = { gate.isShut }", "gate.watch { [weak self] isShut in if isShut { self?.collab.cancelVoiceprintSync() } }",
            "AmbientVoiceTraces.sweep(includingDeleted: isVaultOn)", "SyncProvenanceLedger().removeExpiredContent()",
        ] { XCTAssertTrue(app.contains(line), line) }
        let hub = try source("People/PeopleHubView.swift")
        let shut = try XCTUnwrap(hub.range(of: ".onChange(of: gate.isShut)"))
        XCTAssertTrue(hub[shut.upperBound...].prefix(400).contains("showsNearbySync = false"))
        // Taking and sending each ask right before they do it.
        let service = try source("Meeting/Collab/CollabService.swift")
        XCTAssertEqual(service.components(separatedBy: "try await self.checkSharingIsOpen()").count, 4)
        XCTAssertTrue(service.contains("isShut: { [weak self] in await MainActor.run { self?.voiceSharing.isShut() ?? true } }"))
        let admitted = try XCTUnwrap(service.range(of: "self.admitVoiceHost(requestId)"))
        let pairing = try XCTUnwrap(service.range(of: "self.requestApproval(id: requestId)", options: .backwards))
        XCTAssertLessThan(admitted.lowerBound, pairing.lowerBound, "nobody is asked while it is locked")
    }
}
