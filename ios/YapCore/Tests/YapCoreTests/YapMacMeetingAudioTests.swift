import XCTest
@testable import YapCore

/// A Mac's meeting listened to on the iPhone: what is taken from the Mac, what is kept, and what
/// either lock takes away. `PhoneSyncMeetingAudioTests` holds the Mac to its half.
final class YapMacMeetingAudioTests: XCTestCase {
    private let meeting = "0b7a3c52-6a1e-4c8e-9d1b-3f2a1c4d5e6f"
    private let soundA = String(repeating: "a", count: 32)
    private let soundB = String(repeating: "b", count: 32)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-mac-meetings-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: - Fixtures

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var isOn: Bool {
            get { lock.withLock { on } }
            set { lock.withLock { on = newValue } }
        }
    }

    private final class Wire: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [(path: String, body: Data)] = []
        private var responder: @Sendable (String, [String: Any]) throws -> YapHTTPResponse

        init(_ responder: @escaping @Sendable (String, [String: Any]) throws -> YapHTTPResponse) { self.responder = responder }

        func answer(_ responder: @escaping @Sendable (String, [String: Any]) throws -> YapHTTPResponse) {
            lock.withLock { self.responder = responder }
        }

        var paths: [String] { lock.withLock { log.map(\.path) } }
        var pieces: [Int] {
            lock.withLock { log }.compactMap { (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["piece"] as? Int }
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            let respond = lock.withLock {
                log.append((request.path, request.body))
                return responder
            }
            return try respond(request.path, (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:])
        }
    }

    private func recording(sound: String?, pieces: Int = 3, revision: String? = nil) -> YapMacMeetingRecording {
        YapMacMeetingRecording(
            id: meeting, revision: revision ?? sound ?? String(repeating: "c", count: 32), audioRevision: sound,
            duration: sound == nil ? 60 : Double(pieces) * 30, pieceCount: sound == nil ? 0 : pieces,
            turns: [.init(id: UUID(), speaker: "Ada", start: 1, end: 4, text: "The budget is final.")])
    }

    private func answer(_ recording: YapMacMeetingRecording) throws -> YapHTTPResponse {
        YapHTTPResponse(status: 200, body: try JSONEncoder().encode(recording))
    }

    private static func refusal(_ status: Int, _ code: String) -> YapHTTPResponse {
        YapHTTPResponse(status: status, body: Data(#"{"error":"no","code":"\#(code)"}"#.utf8))
    }

    private let mac = YapPairedMac(macName: "Mac Studio", token: "secret", lastHost: "192.168.1.2")

    private func api(_ wire: Wire, _ locked: Flag) -> YapMacMeetingAPI {
        YapMacMeetingAPI(transport: wire, versions: YapMacVersionCheck(gate: .lenient), isPrivacyLocked: { locked.isOn })
    }

    private func cache(_ locked: Flag, budget: Int = 1 << 20) -> YapMacMeetingCache {
        YapMacMeetingCache(root: root, budget: budget, isPrivacyLocked: { locked.isOn })
    }

    @MainActor
    private func makeStream(_ wire: Wire, _ locked: Flag, _ cache: YapMacMeetingCache) -> YapMacMeetingStream {
        let mac = mac
        return YapMacMeetingStream(api: api(wire, locked), cache: cache, isPrivacyLocked: { locked.isOn }, mac: { mac })
    }

    @MainActor
    private func until(_ what: String, _ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what, line: line)
    }

    // MARK: - What the Mac says

    func testWhatMakesNoSenseIsRefused() throws {
        func decode(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> YapMacMeetingRecording {
            var json: [String: Any] = [
                "version": 1, "id": meeting, "revision": soundA, "audioRevision": soundB, "duration": 65.0, "pieceSeconds": 30,
                "pieceCount": 3, "silences": [[10, 14], [3, 1], [60, 90], [1]],
                "turns": [
                    ["id": UUID().uuidString, "speaker": "Ada", "isYou": false, "start": 7, "end": 9, "text": "Second"],
                    ["id": UUID().uuidString, "speaker": "You", "isYou": true, "start": 1, "end": 2, "text": "First"],
                    ["id": "nonsense", "speaker": "You", "start": 1, "end": 2, "text": "No id"],
                    ["id": UUID().uuidString, "speaker": "You", "start": 900, "end": 901, "text": "After the end"]
                ]
            ]
            change(&json)
            return try JSONDecoder().decode(YapMacMeetingRecording.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let good = try decode()
        XCTAssertEqual(good.turns.map(\.text), ["First", "Second"])
        XCTAssertEqual(good.silences, [.init(start: 10, end: 14), .init(start: 60, end: 65)])
        XCTAssertEqual(good.piece(at: 0), 0)
        XCTAssertEqual(good.piece(at: 30), 1)
        XCTAssertEqual(good.piece(at: 64.9), 2)
        XCTAssertEqual(good.piece(at: .infinity), 0)
        XCTAssertEqual(good.endOfSilence(at: 11), 14)
        XCTAssertNil(good.endOfSilence(at: 14))
        XCTAssertEqual(try JSONDecoder().decode(YapMacMeetingRecording.self, from: JSONEncoder().encode(good)), good)

        for (key, value) in [
            ("id", "../../etc"), ("revision", "../x"), ("audioRevision", String(repeating: "A", count: 32)), ("duration", -1),
            ("duration", 1e12), ("pieceSeconds", 0), ("pieceCount", 4_000_000), ("pieceCount", -1), ("pieceCount", 0)
        ] as [(String, Any)] {
            XCTAssertThrowsError(try decode { $0[key] = value }, "\(key) \(value)")
        }
    }

    // MARK: - Asking

    func testAMacIsAskedInTheBodyAndItsRefusalsAreUnderstood() async throws {
        let locked = Flag()
        let recording = recording(sound: soundA)
        let body = try JSONEncoder().encode(recording)
        let wire = Wire { _, _ in YapHTTPResponse(status: 200, body: body) }
        let api = api(wire, locked)
        let told = try await api.recording(meeting, revision: nil, on: mac)
        XCTAssertEqual(told, recording)
        XCTAssertEqual(wire.paths, ["/v1/meetings/playback"], "the path names no meeting")

        for (response, expected) in [
            (Self.refusal(403, "vault_locked"), YapMacMeetingFailure.macLocked), (Self.refusal(403, "privacy_locked"), .macLocked),
            (Self.refusal(403, "something_new"), .macLocked), (Self.refusal(404, "gone"), .gone), (Self.refusal(409, "changed"), .changed),
            (YapHTTPResponse(status: 404, body: Data(#"{"error":"Not found"}"#.utf8)), .updateRequired(.mac)),
            (YapHTTPResponse(status: 503), .unreachable), (YapHTTPResponse(status: 500), .unreadable),
            (YapHTTPResponse(status: 200, body: Data("{}".utf8)), .unreadable), (YapHTTPResponse(status: 401), .unauthorized)
        ] {
            wire.answer { _, _ in response }
            do {
                _ = try await api.recording(meeting, revision: nil, on: mac)
                XCTFail("\(response.status) went through")
            } catch {
                XCTAssertEqual(error as? YapMacMeetingFailure, expected, "\(response.status)")
            }
        }
        wire.answer { _, _ in YapHTTPResponse(status: 304) }
        let same = try await api.recording(meeting, revision: soundA, on: mac)
        XCTAssertNil(same)
    }

    func testUnderPrivacyLockNothingIsAskedAndNoAnswerIsUsed() async throws {
        let locked = Flag()
        let body = try JSONEncoder().encode(recording(sound: soundA))
        // The lock comes on while the Mac answers.
        let wire = Wire { _, _ in
            locked.isOn = true
            return YapHTTPResponse(status: 200, body: body)
        }
        for asked in [1, 1] {
            do {
                _ = try await api(wire, locked).recording(meeting, revision: nil, on: mac)
                XCTFail("it was handed over")
            } catch {
                XCTAssertEqual(error as? YapMacMeetingFailure, .privacyLocked)
            }
            XCTAssertEqual(wire.paths.count, asked, "the second time nothing was sent")
        }
    }

    // MARK: - The cache

    func testTheCacheKeepsWithinItsBudgetAndTheOldestGoFirst() throws {
        let locked = Flag()
        let cache = cache(locked, budget: 3_500)
        let recording = recording(sound: soundA, pieces: 6)
        XCTAssertTrue(cache.keep(recording, cache.ticket))
        XCTAssertEqual(cache.recording(meeting.uppercased()), recording)
        for index in 0..<6 {
            let url = try XCTUnwrap(cache.keep(Data(count: 1_000), piece: index, of: recording, cache.ticket))
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1_000 + index))], ofItemAtPath: url.path)
        }
        XCTAssertNil(cache.piece(0, of: recording))
        XCTAssertNotNil(cache.piece(5, of: recording))
        XCTAssertFalse(cache.isWhole(recording))
        let size = try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".m4a") }.count
        XCTAssertLessThanOrEqual(size, 3)
        XCTAssertNil(cache.keep(Data(count: 1), piece: 6, of: recording, cache.ticket), "there is no such piece")

        // Another sound: none of the one before is left.
        XCTAssertTrue(cache.keep(self.recording(sound: soundB, pieces: 6), cache.ticket))
        XCTAssertNil(cache.piece(5, of: recording))
        cache.retain([])
        XCTAssertNil(cache.recording(meeting))
    }

    /// Pieces are told apart by where they are, and only files count.
    func testMakingRoomGoesByTheWholePathAndByFilesAlone() throws {
        // Written by one spelling of the folder and found by another, as under `/private/var`.
        let real = root.appendingPathComponent("real", isDirectory: true), link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let pieceName = "\(soundA)-0.m4a"
        try Data(count: 1).write(to: real.appendingPathComponent(pieceName))
        XCTAssertEqual(
            YapMacMeetingCache.plain(link.appendingPathComponent(pieceName)), YapMacMeetingCache.plain(real.appendingPathComponent(pieceName)))

        for folder in [root.appendingPathComponent("plain"), link.appendingPathComponent("cache")] {
            let cache = YapMacMeetingCache(root: folder, budget: 2_500, isPrivacyLocked: { false })
            let first = recording(sound: soundA)
            var second = first
            second.id = UUID().uuidString.lowercased()
            // Named like a piece, and older than all of them.
            let odd = folder.appendingPathComponent("odd.m4a", isDirectory: true)
            try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: true)
            let old = try XCTUnwrap(cache.keep(Data(count: 1_000), piece: 0, of: first, cache.ticket))
            XCTAssertNotNil(cache.keep(Data(count: 1_000), piece: 0, of: second, cache.ticket))
            for (age, url) in [odd, old].enumerated() {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(age))], ofItemAtPath: url.path)
            }
            XCTAssertNotNil(cache.piece(0, of: first), "within the budget")
            // The same name as the newest, in another meeting: it goes, and the newest stays.
            let next = second
            XCTAssertNotNil(cache.keep(Data(count: 2_000), piece: 0, of: next, cache.ticket))
            XCTAssertNil(cache.piece(0, of: first))
            XCTAssertNotNil(cache.piece(0, of: next))
            XCTAssertTrue(FileManager.default.fileExists(atPath: odd.path))
            // Larger than there is room for, and still never the one that was just kept.
            XCTAssertNotNil(cache.keep(Data(count: 3_000), piece: 1, of: next, cache.ticket))
            XCTAssertNil(cache.piece(0, of: next))
            XCTAssertNotNil(cache.piece(1, of: next))
        }
    }

    func testPrivacyLockEmptiesTheCacheAndNothingComesBackIntoIt() throws {
        let locked = Flag()
        let cache = cache(locked)
        let recording = recording(sound: soundA)
        cache.keep(recording, cache.ticket)
        XCTAssertNotNil(cache.keep(Data(count: 10), piece: 0, of: recording, cache.ticket))
        let asked = cache.ticket

        // Before anybody has been told, by what is saved alone.
        locked.isOn = true
        XCTAssertNil(cache.recording(meeting))
        XCTAssertNil(cache.piece(0, of: recording))
        XCTAssertNil(cache.keep(Data(count: 10), piece: 1, of: recording, cache.ticket))
        XCTAssertTrue(cache.wipe())
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        // Off again at once: what was asked for before is still not kept.
        locked.isOn = false
        XCTAssertNil(cache.keep(Data(count: 10), piece: 1, of: recording, asked))
        XCTAssertFalse(cache.keep(recording, asked))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertTrue(cache.keep(recording, cache.ticket))
    }

    // MARK: - Listening

    @MainActor
    func testPiecesAreFetchedOnlyOncePlayedAndALittleAhead() async throws {
        let locked = Flag(), cache = cache(locked)
        let recording = recording(sound: soundA, pieces: 9)
        let body = try JSONEncoder().encode(recording)
        let wire = Wire { path, _ in YapHTTPResponse(status: 200, body: path.hasSuffix("audio") ? Data(count: 100) : body) }
        let stream = makeStream(wire, locked, cache)
        stream.open(meeting)
        XCTAssertEqual(stream.status, .opening)
        try await until("opened") { stream.status == .streaming }
        XCTAssertEqual(wire.pieces, [], "opening a page is not listening to it")

        stream.want(from: 2)
        try await until("three are here") { stream.piece(4) != nil }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(wire.pieces, [2, 3, 4])
        stream.want(from: 3)
        try await until("one more") { stream.piece(5) != nil }
        XCTAssertEqual(wire.pieces, [2, 3, 4, 5])
        stream.rest()
        stream.close()
        XCTAssertNil(stream.recording)
    }

    @MainActor
    func testAWholeMeetingPlaysWithoutTheMac() async throws {
        let locked = Flag(), cache = cache(locked)
        let recording = recording(sound: soundA, pieces: 2)
        cache.keep(recording, cache.ticket)
        for index in 0..<2 { _ = cache.keep(Data(count: 10), piece: index, of: recording, cache.ticket) }
        let wire = Wire { _, _ in throw YapPeerSyncError.unreachable("gone") }
        let stream = makeStream(wire, locked, cache)
        stream.open(meeting)
        XCTAssertEqual(stream.recording, recording, "shown at once")
        try await until("saved") { stream.status == .saved }
        XCTAssertNotNil(stream.piece(1))

        cache.removePiece(1, of: recording)
        stream.retry()
        try await until("offline") { stream.status == .offline }
        XCTAssertNotNil(stream.recording, "its words stay")
        XCTAssertEqual(stream.status.line(mac: "Mac Studio", isPlaying: false, isWaiting: false, hasRecording: true), "Mac Studio is offline. Saved parts still play.")
        XCTAssertTrue(stream.status.canRetry)
    }

    @MainActor
    func testTheMacsOwnLockTakesEverythingAway() async throws {
        let locked = Flag(), cache = cache(locked)
        let recording = recording(sound: soundA, pieces: 2)
        let body = try JSONEncoder().encode(recording)
        let wire = Wire { path, _ in YapHTTPResponse(status: 200, body: path.hasSuffix("audio") ? Data(count: 100) : body) }
        let stream = makeStream(wire, locked, cache)
        stream.open(meeting)
        try await until("opened") { stream.recording != nil }
        stream.want(from: 0)
        try await until("saved") { stream.status == .saved }

        wire.answer { _, _ in Self.refusal(403, "vault_locked") }
        stream.retry()
        try await until("locked") { stream.status == .macLocked }
        XCTAssertNil(stream.recording)
        XCTAssertNil(stream.piece(0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertFalse(stream.status.canRetry)
    }

    @MainActor
    func testPrivacyLockStopsAnOpenStream() async throws {
        let locked = Flag(), cache = cache(locked)
        let body = try JSONEncoder().encode(recording(sound: soundA, pieces: 2))
        let wire = Wire { path, _ in
            if path.hasSuffix("audio") { locked.isOn = true }
            return YapHTTPResponse(status: 200, body: path.hasSuffix("audio") ? Data(count: 100) : body)
        }
        let stream = makeStream(wire, locked, cache)
        stream.open(meeting)
        try await until("opened") { stream.recording != nil }
        stream.want(from: 0)
        try await until("closed") { stream.recording == nil }
        XCTAssertEqual(stream.status, .idle)
        XCTAssertFalse(try FileManager.default.subpathsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".m4a") })
        let sent = wire.paths.count
        stream.open(meeting)
        XCTAssertNil(stream.recording)
        XCTAssertEqual(wire.paths.count, sent)
    }

    @MainActor
    func testAMeetingThatChangedIsAskedForAgainAndNotForever() async throws {
        let locked = Flag(), cache = cache(locked)
        let first = try JSONEncoder().encode(recording(sound: soundA)), second = try JSONEncoder().encode(recording(sound: soundB))
        let soundA = soundA
        let wire = Wire { path, body in
            guard path.hasSuffix("audio") else {
                return body["revision"] as? String == nil ? YapHTTPResponse(status: 200, body: first) : YapHTTPResponse(status: 200, body: second)
            }
            return body["revision"] as? String == soundA ? Self.refusal(409, "changed") : YapHTTPResponse(status: 200, body: Data(count: 10))
        }
        let stream = makeStream(wire, locked, cache)
        stream.open(meeting)
        try await until("opened") { stream.recording != nil }
        stream.want(from: 0)
        try await until("the new sound") { stream.recording?.audioRevision == self.soundB && stream.piece(0) != nil }

        wire.answer { path, _ in path.hasSuffix("audio") ? Self.refusal(409, "changed") : YapHTTPResponse(status: 304) }
        cache.removePiece(1, of: try XCTUnwrap(stream.recording))
        stream.retry()
        stream.want(from: 1)
        try await until("given up") { stream.status == .unreadable }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertLessThan(wire.paths.count, 30)
    }

    // MARK: - Tracks

    func testEverybodyHasATrackAndYouAreFirst() {
        let turns: [YapSpeakerTracks.Turn] = [
            .init(speaker: "Ada", start: 0, end: 10), .init(speaker: "You", start: 10, end: 12), .init(speaker: "ada ", start: 12.3, end: 14),
            .init(speaker: "Ada", start: 14.2, end: 20), .init(speaker: "Grace", start: 20, end: 21), .init(speaker: "Ada", start: 50, end: 900),
            .init(speaker: "Ada", start: .nan, end: 4)
        ]
        let tracks = YapSpeakerTracks(turns: turns, duration: 100)
        XCTAssertEqual(tracks.lanes.map(\.name), ["You", "Ada", "Grace"])
        XCTAssertEqual(tracks.lanes[1].spans, [.init(start: 0, end: 10), .init(start: 12.3, end: 20), .init(start: 50, end: 100)])
        XCTAssertTrue(tracks.lanes[1].isSpeaking(at: 15))
        XCTAssertFalse(tracks.lanes[1].isSpeaking(at: 30))
        XCTAssertFalse(tracks.lanes[0].isSpeaking(at: 0))
        XCTAssertEqual(tracks.fraction(at: 25), 0.25)
        XCTAssertEqual(tracks.seconds(at: 50, width: 200), 25)
        XCTAssertEqual(tracks.seconds(at: 900, width: 200), 100)
        XCTAssertEqual(YapSpeakerTracks(turns: [], duration: .nan).lanes, [])
    }

    func testAFullRoomSharesTheLastTrack() {
        let turns = ["Ada", "Bo", "Cy", "Di", "Ed", "You"].enumerated().map { index, name in
            YapSpeakerTracks.Turn(speaker: name, start: Double(index) * 20, end: Double(index) * 20 + Double(index + 1))
        }
        let tracks = YapSpeakerTracks(turns: turns, duration: 200)
        XCTAssertEqual(tracks.lanes.map(\.name), ["You", "Di", "Ed", "3 others"])
        XCTAssertEqual(tracks.lanes[3].spans.count, 3)
        XCTAssertTrue(tracks.lanes[3].isShared)
    }

    func testSpeeds() {
        XCTAssertEqual(YapPlaybackRate.all.map(YapPlaybackRate.label), ["1×", "1.25×", "1.5×", "2×"])
        XCTAssertEqual(YapPlaybackRate.valid(1.5), 1.5)
        XCTAssertEqual(YapPlaybackRate.valid(7), 1)
    }

    // MARK: - How the app does it

    func testSoundWithoutATranscriptHasAPlayer() throws {
        var entry = YapMeetingLibraryEntry(
            id: meeting, title: "Budget", startedAt: Date(), durationSeconds: 60, source: .mac, isAmbient: false, isLocked: false,
            isRecording: false, session: nil, vibes: nil, turns: [], speakers: [], speakerCount: 0, wordCount: 0, notes: "",
            brief: YapMeetingBrief(summary: nil, keyPoints: [], decisions: [], actions: [], questions: []))
        XCTAssertFalse(entry.canBePlayedBack(hasSound: false), "nothing to move through")
        XCTAssertTrue(entry.canBePlayedBack(hasSound: true))
        entry.isRecording = true
        XCTAssertFalse(entry.canBePlayedBack(hasSound: true))
        entry.isRecording = false
        entry.isLocked = true
        XCTAssertFalse(entry.canBePlayedBack(hasSound: true))
        entry.isLocked = false
        entry.turns = [YapTranscriptTurn(id: UUID(), speaker: "Ada", text: "Yes.", timestamp: Date(), source: .meeting, origin: .mac)]
        XCTAssertTrue(entry.canBePlayedBack(hasSound: false))
        // The page asks with the Mac's sound as well as this iPhone's.
        let page = try source("Yap/Views/MeetingDetailView.swift")
        XCTAssertTrue(page.contains(
            "!isPrivacyLocked && entry.canBePlayedBack(hasSound: hasAudio || macPage.hasSound(of: entry))"))
    }

    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    func testTheAppSealsWhatItAsksForAndWipesUnderTheLock() throws {
        let sync = try source("Yap/Services/YapSyncManager.swift")
        XCTAssertTrue(sync.contains("meetingTransport: YapSyncTransport = YapPhoneSyncE2EETransport.standard.requiringEncryption"))
        let locked = try XCTUnwrap(sync.range(of: "func setPrivacyLocked(_ isLocked: Bool) {"))
        XCTAssertTrue(sync[locked.upperBound...].prefix(500).contains("meetingCache.wipe()"))
        let forgotten = try XCTUnwrap(sync.range(of: "private func forgetMacVibes("))
        XCTAssertTrue(sync[forgotten.upperBound...].prefix(800).contains("meetingCache.wipe()"))
        let player = try source("Yap/Services/YapMeetingAudio.swift")
        XCTAssertEqual(player.components(separatedBy: "AVAudioPlayer(contentsOf:").count, 2, "one place makes players, all of them this one's")
        let piece = try XCTUnwrap(player.range(of: "private func playPiece() {"))
        XCTAssertTrue(player[piece.upperBound...].prefix(400).contains("!gate.isLocked, !store.loadPrivacyLockEnabled()"))
        // Nor does a piece that is ready begin, or one that plays go on, without asking.
        let asks = try XCTUnwrap(player.range(of: "private func unloadIfLocked() -> Bool {"))
        XCTAssertTrue(player[asks.upperBound...].prefix(200).contains("gate.isLocked || store.loadPrivacyLockEnabled()"))
        for (function, reach) in [("private func advance() {", 150), ("private func tickPiece(_ now: Date) {", 600), ("private func prepareNext(", 1_100)] {
            let body = try XCTUnwrap(player.range(of: function))
            XCTAssertTrue(player[body.upperBound...].prefix(reach).contains("unloadIfLocked()"), function)
        }
    }

    /// Nothing of it is in a target with less memory or fewer rights than the app.
    func testNoExtensionHasThePlayerOrTheTracks() throws {
        for folder in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture", "Shared"] {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(folder)
            for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                for name in ["YapMacMeeting", "YapSpeakerTrack"] { XCTAssertFalse(text.contains(name), file.lastPathComponent) }
            }
        }
        let project = try source("Yap.xcodeproj/project.pbxproj")
        XCTAssertEqual(project.components(separatedBy: "YapSpeakerTrackView.swift in Sources */,").count, 2, "in one target")
    }
}
