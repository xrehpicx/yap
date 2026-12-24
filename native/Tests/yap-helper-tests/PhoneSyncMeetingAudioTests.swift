import AVFoundation
import XCTest

@testable import yap_helper

/// A saved meeting listened to on an iPhone, from the Mac's side: what is said about it, what each
/// piece of its sound has in it, and everything that keeps it here.
final class PhoneSyncMeetingAudioTests: XCTestCase {
    private typealias E2EE = PhoneSyncE2EE

    private var root: URL!
    private var tmp: URL!
    private let connection = PhoneSyncConnectionInfo(localHost: "192.168.1.2", port: 48391)
    private let meeting = "0b7a3c52-6a1e-4c8e-9d1b-3f2a1c4d5e6f"

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-meeting-stream-\(UUID().uuidString.prefix(8))", isDirectory: true)
        root = tmp.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    // MARK: - Fixtures

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var state = PhoneSyncMeetingAudioGate.open
        private var closesAfter: Int?
        private(set) var asked = 0

        func set(_ gate: PhoneSyncMeetingAudioGate) { lock.withLock { state = gate } }
        /// Open for the next `count` questions, and closed after them.
        func close(after count: Int) { lock.withLock { closesAfter = count } }
        func ask() -> PhoneSyncMeetingAudioGate {
            lock.withLock {
                asked += 1
                if let left = closesAfter {
                    if left == 0 { return PhoneSyncMeetingAudioGate() }
                    closesAfter = left - 1
                }
                return state
            }
        }
    }

    /// Something that happens once, while an answer is being made.
    private final class Meanwhile: @unchecked Sendable {
        private let lock = NSLock()
        private var next: (@Sendable () -> Void)?

        func happens(_ what: @escaping @Sendable () -> Void) { lock.withLock { next = what } }
        func now() {
            let what = lock.withLock { () -> (@Sendable () -> Void)? in
                defer { next = nil }
                return next
            }
            what?()
        }
    }

    private struct Rig {
        var engine: PhoneSyncEngine
        var gate: Gate
        var meanwhile: Meanwhile
        var token: String
        var keys: PhoneSyncE2EE.Keys { PhoneSyncE2EE.Keys(token: token) }
    }

    private func makeRig() throws -> Rig {
        let gate = Gate(), meanwhile = Meanwhile()
        var host = PhoneSyncEngine.Host(readConfig: { Config() }, applyConfig: { _ in })
        host.historyURL = tmp.appendingPathComponent("history.jsonl")
        host.meetingAudio = PhoneSyncMeetingAudioHost(meetingsRoot: root, gate: { gate.ask() }, made: { meanwhile.now() })
        let engine = PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: tmp.appendingPathComponent("devices.json")),
            stateURL: tmp.appendingPathComponent("state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: tmp.appendingPathComponent("iphone.log")),
            telemetry: PhoneResourceTelemetryStore(root: tmp.appendingPathComponent("telemetry")))
        return Rig(engine: engine, gate: gate, meanwhile: meanwhile, token: try engine.devices.pair(deviceId: "IPHONE-1", deviceName: "iPhone"))
    }

    /// Asks as an iPhone does, and opens the answer.
    private func ask(
        _ rig: Rig, _ path: String = PhoneSyncMeetingAudio.playbackPath, id: String? = nil, revision: String? = nil,
        piece: Int? = nil, method: String = "POST"
    ) async throws -> E2EE.Frame {
        let body = try JSONEncoder().encode(PhoneSyncMeetingAudioRequest(meetingId: id ?? meeting, revision: revision, piece: piece))
        let header = E2EE.Header(
            direction: .toMac, keys: rig.keys, instance: rig.engine.sealedWindow.instance, sequence: 1,
            timestamp: E2EE.milliseconds(Date()))
        var context = E2EE.Context(method: method, target: path)
        let sealed = try E2EE.seal(E2EE.Frame(body: body), header: header, context: context, keys: rig.keys)
        context.requestSalt = header.salt
        let request = PhoneSyncHTTPRequest(
            method: method, path: path, headers: ["authorization": E2EE.Header.authorization(sealed.header)], body: sealed.body)
        XCTAssertNil(rig.engine.refusalBeforeBody(for: request))
        let answer = await rig.engine.respond(to: request, connection: connection)
        XCTAssertEqual(answer.status, 200, "sealed, whatever is in it")
        return try E2EE.open(E2EE.envelope(inAnswer: answer.body), direction: .toPhone, context: context, keys: rig.keys).frame
    }

    private func playback(_ rig: Rig) async throws -> PhoneSyncMeetingPlayback {
        let frame = try await ask(rig)
        XCTAssertEqual(frame.status, 200)
        return try JSONDecoder().decode(PhoneSyncMeetingPlayback.self, from: frame.body)
    }

    private func code(_ frame: E2EE.Frame) -> String? {
        (try? JSONSerialization.jsonObject(with: frame.body) as? [String: Any])?["code"] as? String
    }

    /// A finished meeting with `seconds` of a tone, all of it loud.
    @discardableResult
    private func record(
        _ id: String? = nil, seconds: Double = 70, sound: Bool = true, _ change: (inout MeetingTranscriptDocument) -> Void = { _ in }
    ) throws -> URL {
        let session = root.appendingPathComponent(id ?? meeting, isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        var doc = MeetingTranscriptDocument(
            id: id ?? meeting, title: "Budget", createdAt: "2026-12-01T10:00:00Z",
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "Mayank", isYou: true), MeetingSpeaker(id: "S1", displayName: "Ada"),
            ],
            segments: [
                MeetingSegment(id: "a", speakerId: "YOU", start: 1, end: 6, text: "Shall we start?"),
                MeetingSegment(id: "b", speakerId: "S1", start: 7, end: 20, text: "The budget is final."),
                MeetingSegment(id: "c", speakerId: "S1", start: 45, end: 52, text: "Friday then."),
            ])
        doc.metrics.durationSeconds = seconds
        doc.excludedAudioSpans = []
        change(&doc)
        if sound {
            let samples = (0..<Int(seconds * 16_000)).map { Float(sin(2 * .pi * 440 * Double($0) / 16_000) * 0.5) }
            XCTAssertTrue(MeetingStorageTier.writeCompactAAC(samples16k: samples, to: session.appendingPathComponent("audio.m4a")))
        }
        try MeetingStore.saveTranscript(doc, in: session)
        return session
    }

    private func decoded(_ data: Data) throws -> [Float] {
        let url = tmp.appendingPathComponent("\(UUID().uuidString).m4a")
        try data.write(to: url)
        return try MeetingStorageTier.decodeAudioFileTo16kMono(at: url)
    }

    private func loudness(_ samples: [Float], _ from: Double, _ to: Double) -> Float {
        let part = samples[Int(from * 16_000)..<min(samples.count, Int(to * 16_000))]
        return (part.reduce(0) { $0 + $1 * $1 } / Float(max(1, part.count))).squareRoot()
    }

    // MARK: - Listening

    func testAMeetingIsDescribedAndSentInPiecesThatAddUpToIt() async throws {
        try record()
        let rig = try makeRig()
        let playback = try await playback(rig)
        XCTAssertEqual(playback.turns.map(\.speaker), ["You", "Ada", "Ada"], "you are You on every device")
        XCTAssertEqual(playback.turns.map(\.start), [1, 7, 45])
        XCTAssertEqual(playback.turns.map(\.text), ["Shall we start?", "The budget is final.", "Friday then."])
        XCTAssertTrue(playback.turns.allSatisfy { UUID(uuidString: $0.id) != nil })
        XCTAssertEqual(playback.duration, 70, accuracy: 0.3)
        XCTAssertEqual(playback.pieceCount, 3)
        XCTAssertEqual(playback.silences, [])
        let revision = try XCTUnwrap(playback.audioRevision)

        var total = 0
        for index in 0..<3 {
            let frame = try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: revision, piece: index)
            XCTAssertEqual(frame.status, 200)
            XCTAssertEqual(frame.headers["content-type"], "audio/mp4")
            XCTAssertLessThan(frame.body.count, 250_000, "a piece is small")
            let samples = try decoded(frame.body)
            total += samples.count
            XCTAssertGreaterThan(loudness(samples, 1, 5), 0.2)
        }
        XCTAssertEqual(Double(total) / 16_000, playback.duration, accuracy: 0.4)

        // Known already: nothing is sent again.
        let same = try await ask(rig, revision: playback.revision)
        XCTAssertEqual(same.status, 304)
        XCTAssertTrue(same.body.isEmpty)
        let past = try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: revision, piece: 3)
        XCTAssertEqual(past.status, 404)
        let before = try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: revision, piece: -1)
        XCTAssertEqual(before.status, 404)
    }

    func testWhatWasNotForTheRecordingIsSilentAndNotWrittenDown() async throws {
        try record {
            $0.excludedAudioSpans = [[10, 14]]
            $0.segments.append(.peerMutedPlaceholder(peerName: "Grace", start: 30, end: 34))
            $0.segments.append(MeetingSegment(id: "d", speakerId: "S1", start: 60, end: 62, text: "Unfinished", isProvisional: true))
        }
        let rig = try makeRig()
        let playback = try await playback(rig)
        // The second turn reaches into what was dictated: nobody can say which of its words were.
        XCTAssertFalse(playback.turns.contains { $0.text.contains("budget") })
        XCTAssertFalse("\(playback)".contains("Grace"))
        XCTAssertFalse("\(playback)".contains("Unfinished"))
        XCTAssertEqual(playback.silences, [[10, 14], [30, 34]])

        let revision = try XCTUnwrap(playback.audioRevision)
        let first = try decoded(try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: revision, piece: 0).body)
        XCTAssertGreaterThan(loudness(first, 5, 9), 0.2)
        XCTAssertLessThan(loudness(first, 10.2, 13.8), 0.001)
        XCTAssertGreaterThan(loudness(first, 15, 20), 0.2)
        let second = try decoded(try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: revision, piece: 1).body)
        XCTAssertLessThan(loudness(second, 0.2, 3.8), 0.001)
        XCTAssertGreaterThan(loudness(second, 5, 9), 0.2)
    }

    /// Nobody can say what is in the sound of such a recording: its words are shown, and no sound is.
    func testWithoutCertaintyThereIsNoSound() async throws {
        try record { $0.excludedAudioSpans = nil }
        let rig = try makeRig()
        let playback = try await playback(rig)
        XCTAssertNil(playback.audioRevision)
        XCTAssertEqual(playback.pieceCount, 0)
        XCTAssertEqual(playback.turns.count, 3)
        let piece = try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: String(repeating: "0", count: 32), piece: 0)
        XCTAssertEqual(piece.status, 409)
    }

    // MARK: - Locks

    func testNothingIsSaidWhileThisMacIsLocked() async throws {
        try record()
        let rig = try makeRig()
        let revision = try await playback(rig).audioRevision
        for (gate, expected) in [
            (PhoneSyncMeetingAudioGate(vaultLocked: true, privacyLocked: false), "vault_locked"),
            (PhoneSyncMeetingAudioGate(vaultLocked: false, privacyLocked: true), "privacy_locked"),
        ] {
            rig.gate.set(gate)
            for path in [PhoneSyncMeetingAudio.playbackPath, PhoneSyncMeetingAudio.audioPath] {
                let frame = try await ask(rig, path, revision: revision, piece: 0)
                XCTAssertEqual(frame.status, 403)
                XCTAssertEqual(code(frame), expected)
            }
        }
        rig.gate.set(.open)
        // Locked while the piece was being made: it stays here.
        rig.gate.close(after: 1)
        let late = try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: revision, piece: 0)
        XCTAssertEqual(late.status, 403)
        XCTAssertEqual(PhoneSyncMeetingAudioGate(), PhoneSyncMeetingAudioGate(vaultLocked: true, privacyLocked: true), "shut until told")
        let unwired = await PhoneSyncMeetingAudioHost().gate()
        XCTAssertNotNil(unwired.refusal)
    }

    func testOnlyASealedRequestFromAPairedIPhoneIsAnswered() async throws {
        try record()
        let rig = try makeRig()
        let body = try JSONEncoder().encode(PhoneSyncMeetingAudioRequest(meetingId: meeting))
        for path in [PhoneSyncMeetingAudio.playbackPath, PhoneSyncMeetingAudio.audioPath] {
            XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(path))
            let stranger = PhoneSyncHTTPRequest(method: "POST", path: path, body: body)
            XCTAssertEqual(rig.engine.refusalBeforeBody(for: stranger)?.status, 401)
            let refused = await rig.engine.respond(to: stranger, connection: connection)
            XCTAssertEqual(refused.status, 401)
            // Paired, and in the clear.
            let plain = await rig.engine.respond(
                to: PhoneSyncHTTPRequest(method: "POST", path: path, headers: ["authorization": "Bearer \(rig.token)"], body: body),
                connection: connection)
            XCTAssertEqual(plain.status, 426)
            XCTAssertNil(plain.body.range(of: Data("budget".utf8)))
        }
        XCTAssertEqual(rig.gate.asked, 0, "nothing was looked at")
        XCTAssertEqual(
            YapPhoneSyncServer.responseTimeout(for: PhoneSyncMeetingAudio.playbackPath), YapPhoneSyncServer.computeResponseTimeout)
        let get = try await ask(rig, method: "GET")
        XCTAssertEqual(get.status, 405)
    }

    // MARK: - What is not a meeting to listen to

    func testOnlyFinishedMeetingsAreFound() async throws {
        let ids = (0..<6).map { _ in UUID().uuidString.lowercased() }
        try record(ids[0], seconds: 5) { $0.isAmbient = true }
        try record(ids[1], seconds: 5) { $0.status = .recording }
        try AmbientVault.sealSession(in: try record(ids[2], seconds: 5), backend: SoftwareVaultBackend(), forgettingVoices: false)
        try Data("{}".utf8).write(to: try record(ids[3], seconds: 5).appendingPathComponent("vault.json"))
        let outside = tmp.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.moveItem(at: try record(ids[4], seconds: 5), to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(ids[4]), withDestinationURL: outside)
        let rig = try makeRig()
        for id in ids {
            let frame = try await ask(rig, id: id)
            XCTAssertEqual(frame.status, 404, id)
            XCTAssertEqual(code(frame), "gone")
        }
        for id in ["", "..", "../outside", "/etc/passwd", ids[0] + "/", "\(meeting)\u{0}"] {
            let frame = try await ask(rig, id: id)
            XCTAssertEqual(frame.status, 400, id)
        }
    }

    /// Resumed, its files go on saying that it is finished until it ends. Nothing of it is sent meanwhile,
    /// known already or not.
    func testAMeetingThatIsBeingRecordedAgainIsNotSent() async throws {
        let session = try record(seconds: 40)
        let rig = try makeRig(), fresh = try makeRig()
        let revision = try await playback(rig).audioRevision
        let before = try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: revision, piece: 0)
        XCTAssertEqual(before.status, 200)

        let lock = try XCTUnwrap(MeetingStore.acquireSessionLock(in: session))
        XCTAssertEqual(MeetingStore.loadSummary(in: session)?.status, .completed, "as `resume` leaves it")
        func assertNothingIsSent(line: UInt = #line) async throws {
            for rig in [rig, fresh] {
                for path in [PhoneSyncMeetingAudio.playbackPath, PhoneSyncMeetingAudio.audioPath] {
                    let frame = try await ask(rig, path, revision: revision, piece: 0)
                    XCTAssertEqual(frame.status, 404, path, line: line)
                    XCTAssertEqual(code(frame), "gone", path, line: line)
                }
            }
        }
        try await assertNothingIsSent()
        // With the old sound deleted none is put together from what is being recorded.
        let sound = session.appendingPathComponent("audio.m4a"), kept = tmp.appendingPathComponent("kept.m4a")
        try FileManager.default.moveItem(at: sound, to: kept)
        try await assertNothingIsSent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sound.path))
        try FileManager.default.moveItem(at: kept, to: sound)

        lock.release()
        let again = try await playback(rig)
        XCTAssertEqual(again.pieceCount, 2)
        let after = try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: again.audioRevision, piece: 0)
        XCTAssertEqual(after.status, 200)
    }

    /// Resumed while an answer was being made, before any of its files changed: it stays here.
    func testAMeetingResumedWhileItIsReadIsNotSent() async throws {
        let session = try record(seconds: 40)
        let rig = try makeRig()
        final class Held: @unchecked Sendable { var lock: SessionFolder.Lock? }
        let held = Held()
        let resume: @Sendable () -> Void = { held.lock = MeetingStore.acquireSessionLock(in: session) }

        rig.meanwhile.happens(resume)
        let described = try await ask(rig)
        XCTAssertNotNil(held.lock)
        XCTAssertEqual(described.status, 404)
        XCTAssertEqual(code(described), "gone")
        held.lock?.release()

        let revision = try await playback(rig).audioRevision
        rig.meanwhile.happens(resume)
        let piece = try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: revision, piece: 0)
        XCTAssertEqual(piece.status, 404)
        XCTAssertEqual(code(piece), "gone")
        held.lock?.release()
    }

    /// Something was muted after the transcript was read: what was read is neither sent nor kept.
    func testAMeetingMutedWhileItIsReadIsReadAgain() async throws {
        let session = try record(seconds: 40)
        let rig = try makeRig()
        rig.meanwhile.happens {
            guard var doc = MeetingStore.loadTranscript(in: session) else { return }
            doc.excludedAudioSpans = [[2, 4]]
            try? MeetingStore.saveTranscript(doc, in: session)
        }
        let frame = try await ask(rig)
        XCTAssertEqual(frame.status, 409)
        XCTAssertEqual(code(frame), "changed")
        let silences = try await playback(rig).silences
        XCTAssertEqual(silences, [[2, 4]])
    }

    func testASummaryThatIsALinkIsNotFollowed() async throws {
        let session = try record(seconds: 5)
        let summary = session.appendingPathComponent("summary.json"), outside = tmp.appendingPathComponent("summary.json")
        try FileManager.default.moveItem(at: summary, to: outside)
        try FileManager.default.createSymbolicLink(at: summary, withDestinationURL: outside)
        XCTAssertNotNil(MeetingStore.loadSummary(in: session))
        let frame = try await ask(try makeRig())
        XCTAssertEqual(frame.status, 404)
    }

    /// Sealed, muted or recorded over between two pieces: the next one is not of what was asked for.
    func testAMeetingThatChangesIsNotGoneOnWith() async throws {
        let session = try record()
        let rig = try makeRig()
        let before = try await playback(rig)
        try await Task.sleep(nanoseconds: 20_000_000)
        var doc = try XCTUnwrap(MeetingStore.loadTranscript(in: session))
        doc.excludedAudioSpans = [[2, 4]]
        try MeetingStore.saveTranscript(doc, in: session)
        let stale = try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: before.audioRevision, piece: 0)
        XCTAssertEqual(stale.status, 409)
        XCTAssertEqual(code(stale), "changed")
        let after = try await playback(rig)
        XCTAssertNotEqual(after.audioRevision, before.audioRevision)
        XCTAssertNotEqual(after.revision, before.revision)

        try AmbientVault.sealSession(in: session, backend: SoftwareVaultBackend(), forgettingVoices: false)
        let sealed = try await ask(rig, PhoneSyncMeetingAudio.audioPath, revision: after.audioRevision, piece: 0)
        XCTAssertEqual(sealed.status, 404)
    }

    // MARK: - Small things

    func testSilencesAreJoinedAndExact() {
        XCTAssertEqual(PhoneSyncMeetingAudio.sampleRate, 16_000)
        XCTAssertEqual(
            PhoneSyncMeetingAudioHandler.silences([5...6, -1...2, 6.1...8, 95...200, 50...50.01], duration: 100), [[0, 2], [5, 8], [95, 100]])
        var samples = [Float](repeating: 1, count: 16_000)
        PhoneSyncMeetingAudioHandler.silence([29...30.25, 30.5...30.75, 40...50], in: &samples, from: 30)
        XCTAssertEqual(samples.filter { $0 == 0 }.count, 8_000)
        XCTAssertEqual(samples[3_999], 0)
        XCTAssertEqual(samples[4_000], 1)
        XCTAssertEqual(samples[8_000], 0)
        XCTAssertEqual(samples[12_000], 1)
    }

    @MainActor
    func testThePlayersSpeeds() {
        let player = MeetingAudioPlayer()
        player.setPlaybackRate(1.25)
        XCTAssertEqual(player.playbackRate, 1.25)
        player.setPlaybackRate(9)
        XCTAssertEqual(player.playbackRate, 1.25)
        player.cyclePlaybackRate()
        XCTAssertEqual(player.playbackRate, 1.5)
        XCTAssertEqual(MeetingAudioPlayer.supportedRates.map(MeetingMultitrackTimeline.rateLabel), ["1×", "1.25×", "1.5×", "2×"])
    }
}
