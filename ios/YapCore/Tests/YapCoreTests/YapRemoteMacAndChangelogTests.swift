import XCTest
@testable import YapChangelog
@testable import YapCore

/// Build 8 (0.1.87): a paired Mac's session on this iPhone, streaming compute, this iPhone
/// as a thin client, and What's New.
final class YapRemoteMacAndChangelogTests: XCTestCase {

    // MARK: - Helpers

    private let studioID = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    private let bookID = UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!
    private let miniID = UUID(uuidString: "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC")!

    private let lanHost = "192.168.1.20"
    private let tailscaleHost = "mac-studio.tailnet.ts.net"

    /// Known by its Bonjour service, its address on the local network and its Tailscale name.
    private func studio(token: String = "studio-token") -> YapPairedMac {
        YapPairedMac(
            id: studioID,
            macName: "Mac Studio",
            token: token,
            bonjourServiceName: "Mac Studio",
            lastHost: lanHost,
            manualHost: tailscaleHost,
            pairedAt: Date(timeIntervalSince1970: 1_000)
        )
    }

    private func book(token: String = "book-token") -> YapPairedMac {
        YapPairedMac(
            id: bookID,
            macName: "MacBook Pro",
            token: token,
            lastHost: "192.168.1.30",
            pairedAt: Date(timeIntervalSince1970: 2_000)
        )
    }

    private func mini(token: String = "mini-token") -> YapPairedMac {
        YapPairedMac(
            id: miniID,
            macName: "Mac mini",
            token: token,
            lastHost: "192.168.1.40",
            pairedAt: Date(timeIntervalSince1970: 3_000)
        )
    }

    private func answer(_ status: Int, _ body: String) -> YapHTTPResponse {
        YapHTTPResponse(status: status, body: Data(body.utf8))
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func roundTrip<Value: Codable>(_ value: Value) throws -> Value {
        try JSONDecoder().decode(Value.self, from: try JSONEncoder().encode(value))
    }

    private func decode<Value: Decodable>(_ type: Value.Type, _ json: String) throws -> Value {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    private func makeDefaults() -> (UserDefaults, () -> Void) {
        let suiteName = "com.yap.tests.remote.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
    }

    /// Answers by host, and remembers every request it was sent.
    private final class RecordingTransport: YapSyncTransport, @unchecked Sendable {
        struct Sent: Equatable {
            var host: String
            var method: String
            var path: String
            var authorization: String?
            var body: Data
        }

        private let lock = NSLock()
        private var sent: [Sent] = []
        private let responder: @Sendable (String, YapHTTPRequest) throws -> YapHTTPResponse

        init(responder: @escaping @Sendable (String, YapHTTPRequest) throws -> YapHTTPResponse) {
            self.responder = responder
        }

        var requests: [Sent] {
            lock.lock()
            defer { lock.unlock() }
            return sent
        }

        var hosts: [String] { requests.map(\.host) }
        var paths: [String] { requests.map(\.path) }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            record(request, host: endpoint.name)
            return try responder(endpoint.name, request)
        }

        private func record(_ request: YapHTTPRequest, host: String) {
            lock.lock()
            defer { lock.unlock() }
            sent.append(Sent(
                host: host,
                method: request.method,
                path: request.path,
                authorization: request.headers["Authorization"],
                body: request.body
            ))
        }
    }

    private let meetingStatus = """
    {"macId":"studio-1","macName":"Mac Studio","mode":"meeting","isPaused":false,"startedAt":1766200000,\
    "markCount":2,"vaultLocked":false,"recentLine":"Let's ship it on Friday.","catchUpWindowMinutes":5,\
    "catchUpBullets":["Ship on Friday","Raj owns the build"],"updatedAt":1766200300.5}
    """

    private func status(
        _ mode: YapRemoteMacSessionMode,
        startedAt: Double? = nil,
        name: String = "Mac"
    ) -> YapRemoteMacStatus {
        YapRemoteMacStatus(macName: name, mode: mode, startedAt: mode.isActive ? (startedAt ?? 1_000) : nil)
    }

    private func assertThrows<Value>(
        _ expected: YapComputeFailure,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ work: () async throws -> Value
    ) async {
        do {
            _ = try await work()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? YapComputeFailure, expected, file: file, line: line)
        }
    }

    // MARK: - Remote Status

    func testRemoteStatusDecodesWhatAMacSends() throws {
        let status = try decode(YapRemoteMacStatus.self, meetingStatus)
        XCTAssertEqual(status.macId, "studio-1")
        XCTAssertEqual(status.macName, "Mac Studio")
        XCTAssertEqual(status.mode, .meeting)
        XCTAssertFalse(status.isPaused)
        XCTAssertEqual(status.startedAt, 1_766_200_000)
        XCTAssertEqual(status.markCount, 2)
        XCTAssertFalse(status.vaultLocked)
        XCTAssertEqual(status.recentLine, "Let's ship it on Friday.")
        XCTAssertEqual(status.catchUpWindowMinutes, 5)
        XCTAssertEqual(status.catchUpBullets, ["Ship on Friday", "Raj owns the build"])
        XCTAssertEqual(status.updatedAt, 1_766_200_300.5)
        XCTAssertTrue(status.hasActiveSession)
        XCTAssertEqual(status.title, "Meeting")
    }

    func testRemoteStatusRoundTrips() throws {
        let status = try decode(YapRemoteMacStatus.self, meetingStatus)
        XCTAssertEqual(try roundTrip(status), status)

        let paused = YapRemoteMacStatus(macId: "m", macName: "Mac mini", mode: .ambient, isPaused: true, startedAt: 12)
        XCTAssertEqual(try roundTrip(paused), paused)
        XCTAssertEqual(paused.title, "Ambient · Paused")

        let idle = YapRemoteMacStatus(macName: "Mac mini")
        XCTAssertEqual(try roundTrip(idle), idle)
        XCTAssertFalse(idle.hasActiveSession)
        XCTAssertNil(try object(JSONEncoder().encode(idle))["startedAt"])
    }

    func testRemoteStatusSurvivesMissingAndMalformedFields() throws {
        let bare = try decode(YapRemoteMacStatus.self, "{}")
        XCTAssertEqual(bare.mode, .idle)
        XCTAssertEqual(bare.macName, "")
        XCTAssertEqual(bare.markCount, 0)
        XCTAssertEqual(bare.catchUpBullets, [])
        XCTAssertNil(bare.recentLine)

        // A mode from a newer Mac, a count that is not a number, a blank line.
        let odd = try decode(
            YapRemoteMacStatus.self,
            #"{"macName":"Mac","mode":"karaoke","markCount":"three","recentLine":"   ","catchUpBullets":["  one ",""]}"#
        )
        XCTAssertEqual(odd.mode, .idle)
        XCTAssertEqual(odd.markCount, 0)
        XCTAssertNil(odd.recentLine)
        XCTAssertEqual(odd.catchUpBullets, ["one"])

        XCTAssertEqual(try decode(YapRemoteMacSessionMode.self, #""AMBIENT""#), .ambient)
        XCTAssertEqual(Set(YapRemoteMacSessionMode.allCases.map(\.rawValue)), ["idle", "ambient", "meeting"])
    }

    func testALockedVaultKeepsNoWords() throws {
        // Even a Mac that sent them by mistake.
        let locked = try decode(
            YapRemoteMacStatus.self,
            #"{"macName":"Mac","mode":"ambient","startedAt":5,"markCount":3,"vaultLocked":true,"# +
                #""recentLine":"the secret plan","catchUpWindowMinutes":10,"catchUpBullets":["secret one","secret two"]}"#
        )
        XCTAssertTrue(locked.vaultLocked)
        XCTAssertNil(locked.recentLine)
        XCTAssertEqual(locked.catchUpBullets, [])
        // What is not a word stays.
        XCTAssertEqual(locked.mode, .ambient)
        XCTAssertEqual(locked.markCount, 3)
        XCTAssertEqual(locked.startedAt, 5)

        let built = YapRemoteMacStatus(macName: "Mac", mode: .meeting, vaultLocked: true, recentLine: "secret", catchUpBullets: ["secret"])
        XCTAssertNil(built.recentLine)
        XCTAssertEqual(built.catchUpBullets, [])

        // Nor does one written onto a locked status afterwards leave this iPhone.
        var edited = built
        edited.recentLine = "secret"
        edited.catchUpBullets = ["secret"]
        let encoded = String(decoding: try JSONEncoder().encode(edited), as: UTF8.self)
        XCTAssertFalse(encoded.contains("secret"))
        XCTAssertTrue(edited.hidesWords(privacyLocked: false))
        XCTAssertNil(edited.presented(privacyLocked: false).recentLine)
    }

    func testPrivacyLockHidesWordsAndKeepsTheRest() throws {
        let status = try decode(YapRemoteMacStatus.self, meetingStatus)
        XCTAssertEqual(status.presented(privacyLocked: false), status)

        let hidden = status.presented(privacyLocked: true)
        XCTAssertNil(hidden.recentLine)
        XCTAssertEqual(hidden.catchUpBullets, [])
        XCTAssertEqual(hidden.mode, .meeting)
        XCTAssertEqual(hidden.markCount, 2)
        XCTAssertEqual(hidden.startedAt, status.startedAt)
        XCTAssertEqual(hidden.macName, "Mac Studio")
    }

    // MARK: - Remote Status Under Privacy Lock

    /// A meeting whose every word would be a leak.
    private let secretStatus = """
    {"macId":"studio-1","macName":"Mac Studio","mode":"meeting","isPaused":true,"startedAt":1766200000,\
    "markCount":4,"vaultLocked":false,"recentLine":"The merger closes on the ninth.","catchUpWindowMinutes":10,\
    "catchUpBullets":["Merger closes on the ninth","Layoffs follow in March"],"updatedAt":1766200300.5}
    """

    private let secretWords = ["merger", "closes", "ninth", "layoffs", "march"]

    /// None of the words of `secretStatus` is anywhere in these bytes.
    private func assertNoSecretWords(in data: Data, file: StaticString = #filePath, line: UInt = #line) {
        let text = String(decoding: data, as: UTF8.self).lowercased()
        for word in secretWords {
            XCTAssertFalse(text.contains(word), "\"\(word)\" is in: \(text)", file: file, line: line)
        }
    }

    /// Nor in this status: not in its fields, not in anything else it holds, and not in
    /// what it is written as, with Privacy Lock on or off by then.
    private func assertNoSecretWords(in status: YapRemoteMacStatus?, file: StaticString = #filePath, line: UInt = #line) throws {
        let status = try XCTUnwrap(status, file: file, line: line)
        XCTAssertTrue(status.isPrivacyRedacted, file: file, line: line)
        XCTAssertNil(status.recentLine, file: file, line: line)
        XCTAssertEqual(status.catchUpBullets, [], file: file, line: line)
        assertNoSecretWords(in: Data(String(reflecting: status).utf8), file: file, line: line)
        assertNoSecretWords(in: try JSONEncoder().encode(status), file: file, line: line)
        assertNoSecretWords(in: try status.encode(privacyLocked: false), file: file, line: line)
        assertNoSecretWords(in: try status.encode(privacyLocked: true), file: file, line: line)
    }

    func testAStatusRedactedForPrivacyLockStaysRedacted() throws {
        let status = try decode(YapRemoteMacStatus.self, secretStatus)
        XCTAssertFalse(status.isPrivacyRedacted)
        XCTAssertFalse(status.hidesWords(privacyLocked: false))
        // A status with its words is written as a Mac writes it: no mark in it.
        XCTAssertNil(try object(JSONEncoder().encode(status))["privacyRedacted"])
        XCTAssertEqual(status.presented(privacyLocked: false), status)

        let hidden = status.presented(privacyLocked: true)
        try assertNoSecretWords(in: hidden)
        XCTAssertEqual(hidden, status.redacted())
        XCTAssertNotEqual(hidden, status)
        // The Mac's vault is the Mac's business: Privacy Lock does not claim it was locked.
        XCTAssertFalse(hidden.vaultLocked)
        // It hides its words whatever Privacy Lock is by now.
        XCTAssertTrue(hidden.hidesWords(privacyLocked: false))
        try assertNoSecretWords(in: hidden.presented(privacyLocked: false))

        // Kept with an ordinary encoder and read back with an ordinary decoder, as a cache
        // or a Live Activity's state would: still redacted, still wordless.
        let kept = try JSONEncoder().encode(hidden)
        XCTAssertEqual(try object(kept)["privacyRedacted"] as? Bool, true)
        let reread = try JSONDecoder().decode(YapRemoteMacStatus.self, from: kept)
        XCTAssertEqual(reread, hidden)
        try assertNoSecretWords(in: reread)
        try assertNoSecretWords(in: try roundTrip(try roundTrip(reread)))

        // Words written onto it afterwards do not stay, and do not leave.
        var edited = hidden
        edited.recentLine = "The merger closes on the ninth."
        edited.catchUpBullets = ["Layoffs follow in March"]
        try assertNoSecretWords(in: edited)
        XCTAssertEqual(edited, hidden)

        // A stored status that carries the mark and words all the same, from a file that
        // was put together by hand or by a build that got it wrong: the words are not read.
        var tampered = try object(Data(secretStatus.utf8))
        tampered["privacyRedacted"] = true
        let forged = try JSONDecoder().decode(YapRemoteMacStatus.self, from: JSONSerialization.data(withJSONObject: tampered))
        try assertNoSecretWords(in: forged)
        XCTAssertEqual(forged, hidden)

        // Built as redacted, it never has any.
        let built = YapRemoteMacStatus(
            macName: "Mac",
            mode: .meeting,
            isPrivacyRedacted: true,
            recentLine: "The merger closes on the ninth.",
            catchUpBullets: ["Layoffs follow in March"]
        )
        try assertNoSecretWords(in: built)

        // What is not a word is all still there.
        XCTAssertEqual(reread.macId, "studio-1")
        XCTAssertEqual(reread.macName, "Mac Studio")
        XCTAssertEqual(reread.mode, .meeting)
        XCTAssertTrue(reread.isPaused)
        XCTAssertEqual(reread.startedAt, 1_766_200_000)
        XCTAssertEqual(reread.markCount, 4)
        XCTAssertEqual(reread.catchUpWindowMinutes, 10)
        XCTAssertEqual(reread.updatedAt, 1_766_200_300.5)
        XCTAssertEqual(reread.title, "Meeting · Paused")
    }

    func testALockedVaultStillKeepsNoWordsOnceLockedLater() {
        // The vault is locked on a status that had words: they go with it.
        var status = YapRemoteMacStatus(macName: "Mac", mode: .ambient, recentLine: "the secret plan", catchUpBullets: ["secret one"])
        XCTAssertEqual(status.recentLine, "the secret plan")
        status.vaultLocked = true
        XCTAssertNil(status.recentLine)
        XCTAssertEqual(status.catchUpBullets, [])
        XCTAssertFalse(status.isPrivacyRedacted)
    }

    func testEncodingUnderPrivacyLockWritesNoWords() throws {
        let status = try decode(YapRemoteMacStatus.self, secretStatus)

        // The status itself still has its words: it is the writing that leaves them out.
        let locked = try status.encode(privacyLocked: true)
        XCTAssertEqual(status.recentLine, "The merger closes on the ninth.")
        assertNoSecretWords(in: locked)
        let written = try object(locked)
        XCTAssertNil(written["recentLine"])
        XCTAssertEqual(written["catchUpBullets"] as? [String], [])
        XCTAssertEqual(written["privacyRedacted"] as? Bool, true)
        XCTAssertEqual(written["mode"] as? String, "meeting")
        XCTAssertEqual(written["markCount"] as? Int, 4)
        XCTAssertEqual(written["startedAt"] as? Double, 1_766_200_000)
        XCTAssertEqual(written["macName"] as? String, "Mac Studio")
        XCTAssertEqual(written["vaultLocked"] as? Bool, false)

        // Read back with Privacy Lock off again, it is what `presented(privacyLocked: true)` gives.
        let reread = try YapRemoteMacStatus.decode(from: locked, privacyLocked: false)
        XCTAssertEqual(reread, status.presented(privacyLocked: true))
        try assertNoSecretWords(in: reread)

        // Without the lock it is the status, word for word.
        let open = try status.encode(privacyLocked: false)
        XCTAssertEqual(try YapRemoteMacStatus.decode(from: open, privacyLocked: false), status)
        XCTAssertEqual(try object(open)["recentLine"] as? String, "The merger closes on the ninth.")
        XCTAssertNil(try object(open)["privacyRedacted"])

        // A status inside something else is written the same way by a coder that is told.
        let encoder = JSONEncoder()
        encoder.userInfo[YapRemoteMacStatus.privacyLockedUserInfoKey] = true
        let answer = YapRemoteMacActionResponse(ok: true, message: "Marked", status: status)
        let nested = try encoder.encode(answer)
        assertNoSecretWords(in: nested)
        XCTAssertEqual(try object(nested)["message"] as? String, "Marked")
        assertNoSecretWords(in: try encoder.encode(["studio": status, "book": status]))
        assertNoSecretWords(in: try encoder.encode([status, status]))
    }

    func testDecodingUnderPrivacyLockReadsNoWords() throws {
        let bytes = Data(secretStatus.utf8)

        let locked = try YapRemoteMacStatus.decode(from: bytes, privacyLocked: true)
        try assertNoSecretWords(in: locked)
        XCTAssertFalse(locked.vaultLocked)
        XCTAssertEqual(locked.mode, .meeting)
        XCTAssertTrue(locked.isPaused)
        XCTAssertEqual(locked.markCount, 4)
        XCTAssertEqual(locked.startedAt, 1_766_200_000)
        XCTAssertEqual(locked.catchUpWindowMinutes, 10)
        XCTAssertEqual(locked.macName, "Mac Studio")
        XCTAssertEqual(locked, try decode(YapRemoteMacStatus.self, secretStatus).presented(privacyLocked: true))

        // Privacy Lock off: exactly what an ordinary decoder reads.
        let open = try YapRemoteMacStatus.decode(from: bytes, privacyLocked: false)
        XCTAssertEqual(open, try decode(YapRemoteMacStatus.self, secretStatus))
        XCTAssertEqual(open.catchUpBullets, ["Merger closes on the ninth", "Layoffs follow in March"])
        XCTAssertFalse(open.isPrivacyRedacted)

        // What was kept under the lock does not get its words back when it is read without.
        let kept = try locked.encode(privacyLocked: false)
        try assertNoSecretWords(in: try YapRemoteMacStatus.decode(from: kept, privacyLocked: false))

        // An answer to an action carries a status too.
        let answer = Data(#"{"ok":true,"message":"Paused","status":\#(secretStatus)}"#.utf8)
        let lockedAnswer = try YapRemoteMacActionResponse.decode(from: answer, privacyLocked: true)
        XCTAssertTrue(lockedAnswer.ok)
        XCTAssertEqual(lockedAnswer.message, "Paused")
        try assertNoSecretWords(in: lockedAnswer.status)
        XCTAssertEqual(lockedAnswer.status?.markCount, 4)
        let openAnswer = try YapRemoteMacActionResponse.decode(from: answer, privacyLocked: false)
        XCTAssertEqual(openAnswer.status?.recentLine, "The merger closes on the ninth.")

        // What is not a status is not one under the lock either.
        XCTAssertThrowsError(try YapRemoteMacStatus.decode(from: Data("[]".utf8), privacyLocked: true))
        XCTAssertThrowsError(try YapRemoteMacActionResponse.decode(from: bytes, privacyLocked: true))
    }

    // MARK: - Remote Actions

    func testActionKindsAreSpelledAsTheMacReadsThem() {
        XCTAssertEqual(
            YapRemoteMacActionKind.allCases.map(\.rawValue),
            ["startMeeting", "startAmbient", "stopSession", "togglePause", "markMoment", "catchUp"]
        )
        for kind in YapRemoteMacActionKind.allCases {
            XCTAssertFalse(kind.title.isEmpty)
            XCTAssertFalse(kind.symbolName.isEmpty)
        }
    }

    func testActionRequestRoundTrips() throws {
        let mark = YapRemoteMacActionRequest(action: .markMoment)
        XCTAssertEqual(try roundTrip(mark), mark)
        let markBody = try object(JSONEncoder().encode(mark))
        XCTAssertEqual(markBody["action"] as? String, "markMoment")
        XCTAssertNil(markBody["windowMinutes"])

        let catchUp = YapRemoteMacActionRequest(action: .catchUp, windowMinutes: 15)
        XCTAssertEqual(try roundTrip(catchUp), catchUp)
        XCTAssertEqual(try object(JSONEncoder().encode(catchUp))["windowMinutes"] as? Int, 15)
    }

    func testActionResponseRoundTrips() throws {
        let response = YapRemoteMacActionResponse(
            ok: true,
            message: "Meeting started",
            status: YapRemoteMacStatus(macName: "Mac Studio", mode: .meeting, startedAt: 44)
        )
        XCTAssertEqual(try roundTrip(response), response)

        let refused = try decode(YapRemoteMacActionResponse.self, #"{"ok":false,"message":"No meeting is running"}"#)
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.message, "No meeting is running")
        XCTAssertNil(refused.status)

        // Without `ok` there is no telling whether it was done.
        XCTAssertThrowsError(try decode(YapRemoteMacActionResponse.self, #"{"message":"hm"}"#))
    }

    // MARK: - Streaming Compute Models

    func testStreamChunkRequestRoundTrips() throws {
        let audio = Data([0x01, 0x02, 0x03, 0x04])
        let chunk = YapComputeStreamChunkRequest(
            sessionId: "s-1",
            seq: 3,
            mode: .meeting,
            audioBase64: audio.base64EncodedString(),
            isSpeech: false
        )
        XCTAssertEqual(try roundTrip(chunk), chunk)
        XCTAssertEqual(chunk.audio, audio)

        let body = try object(JSONEncoder().encode(chunk))
        XCTAssertEqual(Set(body.keys), ["sessionId", "seq", "mode", "format", "sampleRate", "audioBase64", "isSpeech"])
        XCTAssertEqual(body["sessionId"] as? String, "s-1")
        XCTAssertEqual(body["seq"] as? Int, 3)
        XCTAssertEqual(body["mode"] as? String, "meeting")
        XCTAssertEqual(body["format"] as? String, "pcm16k")
        XCTAssertEqual(body["sampleRate"] as? Int, 16_000)
        XCTAssertEqual(body["isSpeech"] as? Bool, false)

        XCTAssertEqual(YapComputeStreamMode.allCases.map(\.rawValue), ["dictation", "ambient", "meeting"])
    }

    func testStreamChunkResponseRoundTrips() throws {
        let response = try decode(
            YapComputeStreamChunkResponse.self,
            #"{"sessionId":"s-1","seq":3,"partialText":"on fri","text":"Ship it","acceptedBytes":32000,"# +
                #""bufferedSeconds":0.4,"durationSeconds":4.0,"elapsedMs":61.6}"#
        )
        XCTAssertEqual(response.sessionId, "s-1")
        XCTAssertEqual(response.seq, 3)
        XCTAssertEqual(response.partialText, "on fri")
        XCTAssertEqual(response.text, "Ship it")
        XCTAssertEqual(response.acceptedBytes, 32_000)
        XCTAssertEqual(response.bufferedSeconds, 0.4)
        XCTAssertEqual(response.durationSeconds, 4.0)
        // A Mac that sends fractions is rounded.
        XCTAssertEqual(response.elapsedMs, 62)
        XCTAssertEqual(response.liveText, "Ship it on fri")
        XCTAssertEqual(try roundTrip(response), response)

        // Only the piece it answers is required.
        let bare = try decode(YapComputeStreamChunkResponse.self, #"{"sessionId":"s-1","seq":0}"#)
        XCTAssertNil(bare.partialText)
        XCTAssertEqual(bare.acceptedBytes, 0)
        XCTAssertEqual(bare.liveText, "")
        XCTAssertThrowsError(try decode(YapComputeStreamChunkResponse.self, #"{"text":"hello"}"#))
        // Words that cannot be read are not "no words".
        for text in ["42", "true", "[]", "{}"] {
            XCTAssertThrowsError(
                try decode(YapComputeStreamChunkResponse.self, #"{"sessionId":"s-1","seq":0,"text":\#(text)}"#), text)
        }
        XCTAssertNil(try decode(YapComputeStreamChunkResponse.self, #"{"sessionId":"s-1","seq":0,"text":null}"#).text)
    }

    func testStreamFinishRoundTrips() throws {
        let request = YapComputeStreamFinishRequest(sessionId: "s-1", mode: .dictation, applyPolish: true, language: "en-IN")
        XCTAssertEqual(try roundTrip(request), request)
        let body = try object(JSONEncoder().encode(request))
        XCTAssertEqual(body["applyPolish"] as? Bool, true)
        XCTAssertEqual(body["language"] as? String, "en-IN")
        XCTAssertNil(try object(JSONEncoder().encode(YapComputeStreamFinishRequest(sessionId: "s")))["language"])

        let polished = try decode(
            YapComputeStreamFinishResponse.self,
            #"{"sessionId":"s-1","rawText":"um ship it friday","polishedText":"Ship it on Friday.","# +
                #""modelUsed":"Gemma 4 E2B (MLX)","elapsedMs":412}"#
        )
        XCTAssertEqual(polished.rawText, "um ship it friday")
        XCTAssertEqual(polished.polishedText, "Ship it on Friday.")
        XCTAssertEqual(polished.modelUsed, "Gemma 4 E2B (MLX)")
        XCTAssertEqual(polished.elapsedMs, 412)
        XCTAssertTrue(polished.polishApplied)
        XCTAssertEqual(polished.finalText, "Ship it on Friday.")
        XCTAssertEqual(try roundTrip(polished), polished)

        // No polish, or an empty one: what was heard is the text.
        let raw = try decode(YapComputeStreamFinishResponse.self, #"{"sessionId":"s-1","rawText":"ship it","polishedText":" "}"#)
        XCTAssertFalse(raw.polishApplied)
        XCTAssertEqual(raw.finalText, "ship it")

        // An answer with no text at all is not an answer.
        XCTAssertThrowsError(try decode(YapComputeStreamFinishResponse.self, #"{"sessionId":"s-1","modelUsed":"x"}"#))
        // Nor is one whose text cannot be read, unless the words that were heard are beside it.
        XCTAssertThrowsError(try decode(YapComputeStreamFinishResponse.self, #"{"sessionId":"s-1","rawText":42}"#))
        XCTAssertThrowsError(
            try decode(YapComputeStreamFinishResponse.self, #"{"sessionId":"s-1","rawText":"","polishedText":42}"#))
        XCTAssertThrowsError(try decode(YapComputeStreamFinishResponse.self, #"{"sessionId":7,"rawText":""}"#))
        let heard = try decode(
            YapComputeStreamFinishResponse.self, #"{"sessionId":"s-1","rawText":"ship it","polishedText":42}"#)
        XCTAssertEqual(heard.finalText, "ship it")
    }

    func testStreamCancelAndCapabilitiesRoundTrip() throws {
        let cancel = YapComputeStreamCancelRequest(sessionId: "s-9")
        XCTAssertEqual(try roundTrip(cancel), cancel)
        XCTAssertEqual(try object(JSONEncoder().encode(cancel))["sessionId"] as? String, "s-9")

        // Read from the answer `YapMacComputeCapabilities` is read from.
        let body = #"{"enabled":true,"macName":"Mac Studio","asrReady":true,"supportsStreaming":true}"#
        XCTAssertTrue(try decode(YapComputeStreamCapabilities.self, body).supportsStreaming)
        XCTAssertTrue(try decode(YapMacComputeCapabilities.self, body).isUsable)
        // A Mac from before streams does not say, and does not stream.
        XCTAssertFalse(try decode(YapComputeStreamCapabilities.self, #"{"enabled":true}"#).supportsStreaming)
        XCTAssertEqual(try roundTrip(YapComputeStreamCapabilities(supportsStreaming: true)).supportsStreaming, true)
    }

    // MARK: - The API: Authorization, Paths and Queries

    func testFetchRemoteStatusSendsTheBearerTokenAndItsQuery() async throws {
        let body = meetingStatus
        let transport = RecordingTransport { _, _ in YapHTTPResponse(status: 200, body: Data(body.utf8)) }
        let api = YapRemoteMacAPI(transport: transport)

        let status = try await api.fetchRemoteStatus(from: studio())
        XCTAssertEqual(status.mode, .meeting)
        XCTAssertEqual(status.recentLine, "Let's ship it on Friday.")

        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.path, "/v1/remote/status?windowMinutes=5&includeCatchUp=false")
        XCTAssertEqual(sent.authorization, "Bearer studio-token")
        XCTAssertTrue(sent.body.isEmpty)
        // The Bonjour service is where a Mac on this network is looked for first.
        XCTAssertEqual(sent.host, "Mac Studio")
    }

    func testFetchRemoteStatusAsksForCatchUpAndKeepsTheWindowSensible() async throws {
        let transport = RecordingTransport { _, _ in YapHTTPResponse(status: 200, body: Data(#"{"mode":"idle"}"#.utf8)) }
        let api = YapRemoteMacAPI(transport: transport)

        _ = try await api.fetchRemoteStatus(from: studio(), windowMinutes: 15, includeCatchUp: true)
        _ = try await api.fetchRemoteStatus(from: studio(), windowMinutes: 0)
        _ = try await api.fetchRemoteStatus(from: studio(), windowMinutes: 9_999, includeCatchUp: true)
        XCTAssertEqual(transport.paths, [
            "/v1/remote/status?windowMinutes=15&includeCatchUp=true",
            "/v1/remote/status?windowMinutes=1&includeCatchUp=false",
            "/v1/remote/status?windowMinutes=120&includeCatchUp=true"
        ])
    }

    func testAStatusWithoutANameIsTheMacThatWasAsked() async throws {
        let transport = RecordingTransport { _, _ in YapHTTPResponse(status: 200, body: Data(#"{"mode":"ambient","startedAt":7}"#.utf8)) }
        let status = try await YapRemoteMacAPI(transport: transport).fetchRemoteStatus(from: studio())
        XCTAssertEqual(status.macName, "Mac Studio")
        XCTAssertEqual(status.macId, studioID.uuidString)
        XCTAssertEqual(status.mode, .ambient)
    }

    // MARK: - The API: Privacy Lock

    func testFetchRemoteStatusUnderPrivacyLockBringsBackNoWords() async throws {
        let body = secretStatus
        let transport = RecordingTransport { _, _ in YapHTTPResponse(status: 200, body: Data(body.utf8)) }
        let api = YapRemoteMacAPI(transport: transport)

        let locked = try await api.fetchRemoteStatus(from: studio(), windowMinutes: 10, includeCatchUp: true, privacyLocked: true)
        try assertNoSecretWords(in: locked)
        // The session itself is still there to show.
        XCTAssertEqual(locked.mode, .meeting)
        XCTAssertTrue(locked.isPaused)
        XCTAssertEqual(locked.markCount, 4)
        XCTAssertEqual(locked.startedAt, 1_766_200_000)
        XCTAssertEqual(locked.macName, "Mac Studio")
        XCTAssertEqual(locked.title, "Meeting · Paused")
        // And it stays wordless on its way into a cache and out of it.
        try assertNoSecretWords(in: try roundTrip(locked))
        try assertNoSecretWords(in: locked.presented(privacyLocked: false))
        // Catch-Up nobody may read was not asked for.
        XCTAssertEqual(transport.paths, ["/v1/remote/status?windowMinutes=10&includeCatchUp=false"])

        // A Mac that leaves out its name is filled in, and the words stay out.
        let nameless = RecordingTransport { _, _ in
            YapHTTPResponse(status: 200, body: Data(#"{"mode":"ambient","startedAt":7,"recentLine":"The merger closes on the ninth."}"#.utf8))
        }
        let filled = try await YapRemoteMacAPI(transport: nameless).fetchRemoteStatus(from: studio(), privacyLocked: true)
        try assertNoSecretWords(in: filled)
        XCTAssertEqual(filled.macName, "Mac Studio")
        XCTAssertEqual(filled.macId, studioID.uuidString)

        // Privacy Lock off, and by default: the words, and Catch-Up when it is asked for.
        let open = try await api.fetchRemoteStatus(from: studio(), windowMinutes: 10, includeCatchUp: true, privacyLocked: false)
        XCTAssertFalse(open.isPrivacyRedacted)
        XCTAssertEqual(open.recentLine, "The merger closes on the ninth.")
        XCTAssertEqual(open.catchUpBullets, ["Merger closes on the ninth", "Layoffs follow in March"])
        let byDefault = try await api.fetchRemoteStatus(from: studio(), windowMinutes: 10, includeCatchUp: true)
        XCTAssertEqual(byDefault, open)
        XCTAssertEqual(transport.paths.suffix(2), [
            "/v1/remote/status?windowMinutes=10&includeCatchUp=true",
            "/v1/remote/status?windowMinutes=10&includeCatchUp=true"
        ])

        // What goes wrong goes wrong the same way under the lock.
        let off = RecordingTransport { _, _ in YapHTTPResponse(status: 403, body: Data(#"{"code":"disabled"}"#.utf8)) }
        let offAPI = YapRemoteMacAPI(transport: off)
        await assertThrows(.disabled) { try await offAPI.fetchRemoteStatus(from: self.studio(), privacyLocked: true) }
        let garbled = RecordingTransport { _, _ in YapHTTPResponse(status: 200, body: Data("not json".utf8)) }
        let garbledAPI = YapRemoteMacAPI(transport: garbled)
        await assertThrows(.badResponse) { try await garbledAPI.fetchRemoteStatus(from: self.studio(), privacyLocked: true) }
    }

    func testSendRemoteActionUnderPrivacyLockBringsBackNoWords() async throws {
        let body = #"{"ok":true,"message":"Here is your Catch-Up","status":\#(secretStatus)}"#
        let transport = RecordingTransport { _, _ in YapHTTPResponse(status: 200, body: Data(body.utf8)) }
        let api = YapRemoteMacAPI(transport: transport)

        let locked = try await api.sendRemoteAction(.catchUp, windowMinutes: 10, to: studio(), privacyLocked: true)
        XCTAssertTrue(locked.ok)
        XCTAssertEqual(locked.message, "Here is your Catch-Up")
        try assertNoSecretWords(in: locked.status)
        XCTAssertEqual(locked.status?.mode, .meeting)
        XCTAssertEqual(locked.status?.markCount, 4)
        assertNoSecretWords(in: try JSONEncoder().encode(locked))
        // The Mac was still told what to do.
        XCTAssertEqual(try object(transport.requests[0].body)["action"] as? String, "catchUp")
        XCTAssertEqual(try object(transport.requests[0].body)["windowMinutes"] as? Int, 10)

        // A refusal that brings a status along is read the same way.
        let refusal = #"{"ok":false,"message":"A meeting is already running","status":\#(secretStatus)}"#
        let conflict = RecordingTransport { _, _ in YapHTTPResponse(status: 409, body: Data(refusal.utf8)) }
        let refused = try await YapRemoteMacAPI(transport: conflict).sendRemoteAction(.startMeeting, to: studio(), privacyLocked: true)
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.message, "A meeting is already running")
        try assertNoSecretWords(in: refused.status)

        // Privacy Lock off, and by default: the words.
        let open = try await api.sendRemoteAction(.catchUp, windowMinutes: 10, to: studio())
        XCTAssertEqual(open.status?.isPrivacyRedacted, false)
        XCTAssertEqual(open.status?.catchUpBullets, ["Merger closes on the ninth", "Layoffs follow in March"])
    }

    // MARK: - The API: Local Network First, Then Tailscale

    func testFallsBackFromTheLocalNetworkToTailscale() async throws {
        let tailscale = tailscaleHost
        let body = meetingStatus
        // Away from home: neither the Bonjour service nor the local address is there.
        let transport = RecordingTransport { host, _ in
            guard host == tailscale else { throw YapPeerSyncError.unreachable("no route to \(host)") }
            return YapHTTPResponse(status: 200, body: Data(body.utf8))
        }
        let api = YapRemoteMacAPI(transport: transport)

        let status = try await api.fetchRemoteStatus(from: studio())
        XCTAssertEqual(status.mode, .meeting)
        XCTAssertEqual(transport.hosts, ["Mac Studio", lanHost, tailscaleHost])
        XCTAssertEqual(api.lastReachedEndpoint(for: studioID)?.name, tailscaleHost)
        XCTAssertEqual(api.lastTransport(for: studio()), .tailscale)

        // The address that answered is asked first from then on.
        _ = try await api.fetchRemoteStatus(from: studio())
        XCTAssertEqual(transport.hosts, ["Mac Studio", lanHost, tailscaleHost, tailscaleHost])
    }

    func testTheLastWorkingAddressIsTriedFirst() async throws {
        var mac = studio()
        mac.lastWorkingEndpoint = YapSyncEndpoint(host: tailscaleHost)
        let transport = RecordingTransport { _, _ in YapHTTPResponse(status: 200, body: Data(#"{"mode":"idle"}"#.utf8)) }
        _ = try await YapRemoteMacAPI(transport: transport).fetchRemoteStatus(from: mac)
        XCTAssertEqual(transport.hosts, [tailscaleHost])
    }

    func testAnAddressThatWentAwayIsForgotten() async throws {
        let home = LockedFlag(true)
        let lan = lanHost
        let transport = RecordingTransport { host, _ in
            let reachable = home.value ? (host == "Mac Studio") : (host == lan)
            guard reachable else { throw YapPeerSyncError.unreachable("gone") }
            return YapHTTPResponse(status: 200, body: Data(#"{"mode":"idle"}"#.utf8))
        }
        let api = YapRemoteMacAPI(transport: transport)
        _ = try await api.fetchRemoteStatus(from: studio())
        XCTAssertEqual(api.lastTransport(for: studio()), .wifi)

        home.value = false
        _ = try await api.fetchRemoteStatus(from: studio())
        XCTAssertEqual(api.lastReachedEndpoint(for: studioID)?.name, lanHost)
    }

    func testAMacOutOfReachEverywhereIsUnreachable() async {
        let transport = RecordingTransport { _, _ in throw YapPeerSyncError.unreachable("nobody home") }
        let api = YapRemoteMacAPI(transport: transport)
        await assertThrows(.unreachable) { try await api.fetchRemoteStatus(from: self.studio()) }
        XCTAssertEqual(transport.hosts, ["Mac Studio", lanHost, tailscaleHost])
        XCTAssertNil(api.lastReachedEndpoint(for: studioID))
    }

    func testARequestThatWasTakenIsNeverSentToAnotherAddress() async {
        // The local address took the request and went quiet. A second "pause" over
        // Tailscale would resume.
        let transport = RecordingTransport { _, _ in throw YapPeerSyncError.timedOut }
        let api = YapRemoteMacAPI(transport: transport)
        await assertThrows(.timeout) { try await api.sendRemoteAction(.togglePause, to: self.studio()) }
        XCTAssertEqual(transport.requests.count, 1)

        // Nor is an answer that says no followed by a second try.
        let busy = RecordingTransport { _, _ in
            YapHTTPResponse(status: 503, body: Data(#"{"code":"busy"}"#.utf8))
        }
        let busyAPI = YapRemoteMacAPI(transport: busy)
        await assertThrows(.busy) { try await busyAPI.fetchRemoteStatus(from: self.studio()) }
        XCTAssertEqual(busy.requests.count, 1)
        // It answered, even if only to say no: the address is good.
        XCTAssertEqual(busyAPI.lastReachedEndpoint(for: studioID)?.name, "Mac Studio")
    }

    // MARK: - The API: What Goes Wrong

    func testFailuresReadAsTheyDoForCompute() async {
        let cases: [(Int, String, YapComputeFailure)] = [
            (401, "{}", .unauthorized),
            (403, #"{"code":"disabled"}"#, .disabled),
            (404, "{}", .unsupported),
            (503, #"{"code":"busy"}"#, .busy),
            (503, #"{"code":"unavailable"}"#, .unavailable),
            (504, "{}", .timeout),
            (500, "{}", .server(500)),
            (200, "not json", .badResponse)
        ]
        for (code, body, expected) in cases {
            let transport = RecordingTransport { _, _ in YapHTTPResponse(status: code, body: Data(body.utf8)) }
            let api = YapRemoteMacAPI(transport: transport)
            await assertThrows(expected) { try await api.fetchRemoteStatus(from: self.studio()) }
            await assertThrows(expected) {
                try await api.sendStreamChunk(YapComputeStreamChunkRequest(sessionId: "s", seq: 0, audioBase64: ""), to: self.studio())
            }
            await assertThrows(expected) {
                try await api.finishStream(YapComputeStreamFinishRequest(sessionId: "s"), on: self.studio())
            }
        }
    }

    func testAMacWithoutATokenIsNotAsked() async {
        let transport = RecordingTransport { _, _ in YapHTTPResponse(status: 200, body: Data("{}".utf8)) }
        let api = YapRemoteMacAPI(transport: transport)
        await assertThrows(.unauthorized) { try await api.fetchRemoteStatus(from: self.studio(token: "")) }
        await assertThrows(.unauthorized) { try await api.sendRemoteAction(.stopSession, to: self.studio(token: "")) }
        XCTAssertTrue(transport.requests.isEmpty)

        // And one with no address is out of reach.
        let nowhere = YapPairedMac(id: miniID, macName: "Mac mini", token: "t")
        await assertThrows(.unreachable) { try await api.fetchRemoteStatus(from: nowhere) }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    // MARK: - The API: Actions

    func testSendRemoteActionPostsTheAction() async throws {
        let transport = RecordingTransport { _, _ in
            YapHTTPResponse(status: 200, body: Data(#"{"ok":true,"message":"Marked","status":{"mode":"meeting","startedAt":9,"markCount":3}}"#.utf8))
        }
        let api = YapRemoteMacAPI(transport: transport)

        let response = try await api.sendRemoteAction(.markMoment, to: studio())
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.message, "Marked")
        XCTAssertEqual(response.status?.markCount, 3)
        XCTAssertEqual(response.status?.macName, "Mac Studio")

        let sent = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.path, "/v1/remote/action")
        XCTAssertEqual(sent.authorization, "Bearer studio-token")
        let body = try object(sent.body)
        XCTAssertEqual(body["action"] as? String, "markMoment")
        // A window means nothing to a mark, even when one is passed.
        XCTAssertNil(body["windowMinutes"])
        _ = try await api.sendRemoteAction(.stopSession, windowMinutes: 10, to: studio())
        XCTAssertNil(try object(transport.requests[1].body)["windowMinutes"])
    }

    func testCatchUpCarriesItsWindow() async throws {
        let transport = RecordingTransport { _, _ in
            YapHTTPResponse(status: 200, body: Data(#"{"ok":true,"status":{"mode":"ambient","catchUpWindowMinutes":10,"catchUpBullets":["One","Two"]}}"#.utf8))
        }
        let api = YapRemoteMacAPI(transport: transport)

        let response = try await api.sendRemoteAction(.catchUp, windowMinutes: 10, to: studio())
        XCTAssertEqual(response.status?.catchUpBullets, ["One", "Two"])
        XCTAssertEqual(try object(transport.requests[0].body)["windowMinutes"] as? Int, 10)

        // Five minutes when none is given.
        _ = try await api.sendRemoteAction(.catchUp, to: studio())
        XCTAssertEqual(try object(transport.requests[1].body)["windowMinutes"] as? Int, 5)
        XCTAssertEqual(try object(transport.requests[1].body)["action"] as? String, "catchUp")
    }

    func testARefusalWithAReasonIsAnAnswer() async throws {
        let said = RecordingTransport { _, _ in
            YapHTTPResponse(status: 200, body: Data(#"{"ok":false,"message":"No meeting is running"}"#.utf8))
        }
        let quiet = try await YapRemoteMacAPI(transport: said).sendRemoteAction(.stopSession, to: studio())
        XCTAssertFalse(quiet.ok)
        XCTAssertEqual(quiet.message, "No meeting is running")

        // The same under a status of its own.
        let conflict = RecordingTransport { _, _ in
            YapHTTPResponse(status: 409, body: Data(#"{"ok":false,"message":"A meeting is already running"}"#.utf8))
        }
        let refused = try await YapRemoteMacAPI(transport: conflict).sendRemoteAction(.startMeeting, to: studio())
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.message, "A meeting is already running")

        // A status with nothing to read in it is a failure.
        let broken = RecordingTransport { _, _ in YapHTTPResponse(status: 409, body: Data()) }
        let brokenAPI = YapRemoteMacAPI(transport: broken)
        await assertThrows(.server(409)) { try await brokenAPI.sendRemoteAction(.startMeeting, to: self.studio()) }
    }

    // MARK: - The API: Streams

    func testAStreamIsSentPieceByPieceFinishedAndCancelled() async throws {
        let transport = RecordingTransport { _, request in
            switch request.path {
            case "/v1/compute/stream/chunk":
                let chunk = try JSONDecoder().decode(YapComputeStreamChunkRequest.self, from: request.body)
                let reply = YapComputeStreamChunkResponse(
                    sessionId: chunk.sessionId,
                    seq: chunk.seq,
                    partialText: "piece \(chunk.seq)",
                    acceptedBytes: chunk.audio?.count ?? 0
                )
                return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(reply))
            case "/v1/compute/stream/finish":
                return YapHTTPResponse(status: 200, body: Data(#"{"rawText":"ship it","polishedText":"Ship it.","modelUsed":"Gemma"}"#.utf8))
            case "/v1/compute/stream/cancel":
                return YapHTTPResponse(status: 200, body: Data(#"{"ok":true}"#.utf8))
            default:
                return YapHTTPResponse(status: 404)
            }
        }
        let api = YapRemoteMacAPI(transport: transport)
        var chunker = YapAudioStreamChunker(sessionId: "dictation-1")

        for chunk in chunker.append([Float](repeating: 0.25, count: 32_000)) {
            let reply = try await api.sendStreamChunk(chunk, to: studio())
            XCTAssertEqual(reply.seq, chunk.seq)
            XCTAssertEqual(reply.sessionId, "dictation-1")
            XCTAssertEqual(reply.acceptedBytes, 32_000)
            XCTAssertEqual(reply.partialText, "piece \(chunk.seq)")
        }
        let finished = try await api.finishStream(
            YapComputeStreamFinishRequest(sessionId: "dictation-1", applyPolish: true),
            on: studio()
        )
        XCTAssertEqual(finished.finalText, "Ship it.")
        // A Mac that leaves the id out is answering the stream it was asked about.
        XCTAssertEqual(finished.sessionId, "dictation-1")
        await api.cancelStream(sessionId: "dictation-1", on: studio())

        XCTAssertEqual(transport.paths, [
            "/v1/compute/stream/chunk",
            "/v1/compute/stream/chunk",
            "/v1/compute/stream/finish",
            "/v1/compute/stream/cancel"
        ])
        XCTAssertTrue(transport.requests.allSatisfy { $0.method == "POST" && $0.authorization == "Bearer studio-token" })
        XCTAssertEqual(try object(transport.requests[2].body)["applyPolish"] as? Bool, true)
        XCTAssertEqual(try object(transport.requests[3].body)["sessionId"] as? String, "dictation-1")
    }

    func testCancellingAStreamNeverFails() async {
        let transport = RecordingTransport { _, _ in throw YapPeerSyncError.unreachable("gone") }
        let api = YapRemoteMacAPI(transport: transport)
        await api.cancelStream(sessionId: "s", on: studio())
        await api.cancelStream(sessionId: "s", on: studio(token: ""))
        XCTAssertEqual(transport.requests.count, 3)
    }

    func testThinClientReadinessIsReadFromCapabilities() async {
        func readiness(_ status: Int, _ body: String) async -> YapThinClientMacReadiness {
            let transport = RecordingTransport { _, request in
                XCTAssertEqual(request.path, "/v1/compute/capabilities")
                return YapHTTPResponse(status: status, body: Data(body.utf8))
            }
            return await YapRemoteMacAPI(transport: transport).fetchThinClientReadiness(of: studio())
        }

        let streams = await readiness(200, #"{"enabled":true,"macName":"Mac Studio","asrReady":true,"supportsStreaming":true}"#)
        XCTAssertTrue(streams.isReachable)
        XCTAssertTrue(streams.isComputeReady)
        XCTAssertTrue(streams.supportsStreaming)
        XCTAssertTrue(streams.canCompute)

        let older = await readiness(200, #"{"enabled":true,"macName":"Mac Studio","asrReady":true}"#)
        XCTAssertTrue(older.canCompute)
        XCTAssertFalse(older.supportsStreaming)

        let busy = await readiness(200, #"{"enabled":true,"macName":"Mac Studio","asrReady":true,"supportsStreaming":true,"busy":true}"#)
        XCTAssertTrue(busy.isBusy)
        XCTAssertFalse(busy.canCompute)

        let off = await readiness(403, #"{"code":"disabled"}"#)
        XCTAssertTrue(off.isReachable)
        XCTAssertFalse(off.canCompute)

        let gone = RecordingTransport { _, _ in throw YapPeerSyncError.unreachable("gone") }
        let unreachable = await YapRemoteMacAPI(transport: gone).fetchThinClientReadiness(of: studio())
        XCTAssertFalse(unreachable.isReachable)
        XCTAssertFalse(unreachable.canCompute)
    }

    // MARK: - Showing a Mac's Session: the Switch and Dismissals

    func testTheMirrorIsOnUntilSwitchedOff() {
        let (defaults, cleanUp) = makeDefaults()
        defer { cleanUp() }

        XCTAssertEqual(YapRemoteLiveMirrorPreference.enabledKey, "yap.remoteMacLiveActivityEnabled")
        // Never written: on.
        XCTAssertNil(defaults.object(forKey: "yap.remoteMacLiveActivityEnabled"))
        var preference = YapRemoteLiveMirrorPreference.load(from: defaults)
        XCTAssertTrue(preference.isEnabled)
        XCTAssertTrue(preference.shouldMirror(macID: "mac", sessionStartedAt: 100))

        preference.setEnabled(false)
        preference.save(to: defaults)
        XCTAssertEqual(defaults.object(forKey: "yap.remoteMacLiveActivityEnabled") as? Bool, false)
        let reloaded = YapRemoteLiveMirrorPreference.load(from: defaults)
        XCTAssertFalse(reloaded.isEnabled)
        XCTAssertFalse(reloaded.shouldMirror(macID: "mac", sessionStartedAt: 100))
        XCTAssertFalse(reloaded.shouldMirror(macID: studioID, status: status(.meeting)))
    }

    func testADismissedSessionStaysDismissedUntilTheNextOneStarts() {
        let mac = studioID.uuidString
        let sessionA: Double = 1_766_200_000
        let sessionB: Double = 1_766_203_600
        var preference = YapRemoteLiveMirrorPreference()

        XCTAssertTrue(preference.shouldMirror(macID: mac, sessionStartedAt: sessionA))
        preference.dismiss(macID: mac, sessionStartedAt: sessionA)
        XCTAssertEqual(preference.dismissedSessionStartedAtByMac, [mac: sessionA])

        // Session A is still running on the Mac: every status says so, and none brings it back.
        XCTAssertFalse(preference.shouldMirror(macID: mac, sessionStartedAt: sessionA))
        XCTAssertFalse(preference.shouldMirror(macID: mac, sessionStartedAt: sessionA + 0.4))
        XCTAssertFalse(preference.note(status(.meeting, startedAt: sessionA), macID: mac))
        XCTAssertFalse(preference.shouldMirror(macID: studioID, status: status(.meeting, startedAt: sessionA)))
        // Pausing it is not ending it.
        var paused = status(.meeting, startedAt: sessionA)
        paused.isPaused = true
        XCTAssertFalse(preference.note(paused, macID: mac))
        XCTAssertFalse(preference.shouldMirror(macID: studioID, status: paused))

        // Another Mac was never dismissed.
        XCTAssertTrue(preference.shouldMirror(macID: bookID.uuidString, sessionStartedAt: sessionA))

        // Session B starts on the same Mac: it is shown, and the old dismissal is gone.
        XCTAssertTrue(preference.shouldMirror(macID: mac, sessionStartedAt: sessionB))
        XCTAssertTrue(preference.note(status(.meeting, startedAt: sessionB), macID: mac))
        XCTAssertEqual(preference.dismissedSessionStartedAtByMac, [:])
        XCTAssertTrue(preference.shouldMirror(macID: studioID, status: status(.meeting, startedAt: sessionB)))
    }

    func testTwoStartsAreOneSessionOnlyWhenLessThanASecondApart() {
        let mac = studioID.uuidString
        XCTAssertEqual(YapRemoteLiveMirrorPreference.sameSessionTolerance, 1.0)

        // A start as a Mac reports it today, and a small one where every sum below is exact.
        for dismissedAt in [1_766_200_000.0, 4_096.0] {
            // A Mac whose clock ran ahead reports the start later; one that ran behind, earlier.
            for direction in [1.0, -1.0] {
                var preference = YapRemoteLiveMirrorPreference()
                preference.dismiss(macID: mac, sessionStartedAt: dismissedAt)

                // 0.99 s apart: the same session, still dismissed.
                let inside = dismissedAt + direction * 0.99
                XCTAssertLessThan(abs(inside - dismissedAt), 1.0)
                XCTAssertTrue(preference.isDismissed(macID: mac, sessionStartedAt: inside))
                XCTAssertFalse(preference.shouldMirror(macID: mac, sessionStartedAt: inside))
                XCTAssertFalse(preference.shouldMirror(macID: studioID, status: status(.meeting, startedAt: inside)))

                // Exactly 1.0 s apart: "less than" a second it is not. A different session.
                let boundary = dismissedAt + direction * 1.0
                XCTAssertEqual(abs(boundary - dismissedAt), 1.0)
                XCTAssertFalse(preference.isDismissed(macID: mac, sessionStartedAt: boundary))
                XCTAssertTrue(preference.shouldMirror(macID: mac, sessionStartedAt: boundary))
                XCTAssertTrue(preference.shouldMirror(macID: studioID, status: status(.meeting, startedAt: boundary)))

                // 1.01 s apart: a different session.
                let outside = dismissedAt + direction * 1.01
                XCTAssertGreaterThan(abs(outside - dismissedAt), 1.0)
                XCTAssertFalse(preference.isDismissed(macID: mac, sessionStartedAt: outside))
                XCTAssertTrue(preference.shouldMirror(macID: mac, sessionStartedAt: outside))
                XCTAssertTrue(preference.shouldMirror(macID: studioID, status: status(.meeting, startedAt: outside)))

                // Asking changed nothing.
                XCTAssertEqual(preference.dismissedSessionStartedAtByMac, [mac: dismissedAt])
            }
        }

        // The last start there is before a second is up, and the first after it: 2⁻³⁰ s
        // to either side of the line, sums a `Double` holds exactly.
        let sliver = 1.0 / Double(1 << 30)
        var preference = YapRemoteLiveMirrorPreference()
        preference.dismiss(macID: mac, sessionStartedAt: 4_096)
        for direction in [1.0, -1.0] {
            XCTAssertEqual(abs((4_096 + direction * (1 - sliver)) - 4_096), 1 - sliver)
            XCTAssertTrue(preference.isDismissed(macID: mac, sessionStartedAt: 4_096 + direction * (1 - sliver)))
            XCTAssertFalse(preference.isDismissed(macID: mac, sessionStartedAt: 4_096 + direction * (1 + sliver)))
        }
    }

    func testAStatusExactlyASecondOffEndsTheDismissalAndOneJustInsideKeepsIt() {
        let mac = studioID.uuidString
        let dismissedAt: Double = 1_766_200_000

        for direction in [1.0, -1.0] {
            // 0.99 s: the dismissal stands, and what was written for it is not moved.
            var kept = YapRemoteLiveMirrorPreference()
            kept.dismiss(macID: mac, sessionStartedAt: dismissedAt)
            XCTAssertFalse(kept.note(status(.meeting, startedAt: dismissedAt + direction * 0.99), macID: mac))
            XCTAssertEqual(kept.dismissedSessionStartedAtByMac, [mac: dismissedAt])

            // 1.0 s and 1.01 s: another session is running, and the dismissal is over.
            for delta in [1.0, 1.01] {
                var ended = YapRemoteLiveMirrorPreference()
                ended.dismiss(macID: mac, sessionStartedAt: dismissedAt)
                XCTAssertTrue(ended.note(status(.meeting, startedAt: dismissedAt + direction * delta), macID: mac), "\(direction * delta)")
                XCTAssertEqual(ended.dismissedSessionStartedAtByMac, [:], "\(direction * delta)")
            }
        }

        // The same from what the Macs answered to what is shown.
        var preference = YapRemoteLiveMirrorPreference()
        preference.dismiss(macID: mac, sessionStartedAt: dismissedAt)
        func select(_ delta: Double) -> YapRemoteMacPollResult {
            let session = YapRemoteMacSession(
                macID: studioID,
                macName: "Mac Studio",
                status: status(.meeting, startedAt: dismissedAt + delta)
            )
            return YapRemoteMacSessionSelector.select([.answered(session)], preference: preference)
        }
        for delta in [0.99, -0.99] {
            let result = select(delta)
            XCTAssertEqual(result.sessions.count, 1, "\(delta)")
            XCTAssertNil(result.mirrored, "\(delta)")
            XCTAssertFalse(result.preferenceChanged, "\(delta)")
            XCTAssertEqual(result.preference, preference, "\(delta)")
        }
        for delta in [1.0, -1.0, 1.01, -1.01] {
            let result = select(delta)
            XCTAssertEqual(result.mirrored?.macID, studioID, "\(delta)")
            XCTAssertTrue(result.preferenceChanged, "\(delta)")
            XCTAssertEqual(result.preference.dismissedSessionStartedAtByMac, [:], "\(delta)")
        }
    }

    func testTheEndOfASessionEndsItsDismissal() {
        let mac = studioID.uuidString
        var preference = YapRemoteLiveMirrorPreference()
        preference.dismiss(macID: mac, sessionStartedAt: 500)

        XCTAssertTrue(preference.note(status(.idle), macID: mac))
        XCTAssertEqual(preference.dismissedSessionStartedAtByMac, [:])
        XCTAssertFalse(preference.note(status(.idle), macID: mac))
        // Whatever starts next is shown, even at the very same second on a Mac whose clock
        // was set back.
        XCTAssertTrue(preference.shouldMirror(macID: mac, sessionStartedAt: 500))
    }

    func testADismissalWithoutAStartTimeLastsUntilIdle() {
        let mac = studioID.uuidString
        var preference = YapRemoteLiveMirrorPreference()
        preference.dismiss(macID: mac, sessionStartedAt: nil)

        XCTAssertFalse(preference.shouldMirror(macID: mac, sessionStartedAt: nil))
        XCTAssertFalse(preference.shouldMirror(macID: mac, sessionStartedAt: 900))
        XCTAssertFalse(preference.note(YapRemoteMacStatus(macName: "Mac", mode: .ambient), macID: mac))

        XCTAssertTrue(preference.note(status(.idle), macID: mac))
        XCTAssertTrue(preference.shouldMirror(macID: mac, sessionStartedAt: nil))
    }

    func testSwitchingTheMirrorBackOnShowsWhatIsRunning() {
        var preference = YapRemoteLiveMirrorPreference()
        preference.dismiss(macID: "mac", sessionStartedAt: 10)

        // Off and on again is asking to see it.
        preference.setEnabled(false)
        XCTAssertEqual(preference.dismissedSessionStartedAtByMac.count, 1)
        preference.setEnabled(true)
        XCTAssertTrue(preference.shouldMirror(macID: "mac", sessionStartedAt: 10))

        // Setting it to what it already is changes nothing.
        preference.dismiss(macID: "mac", sessionStartedAt: 10)
        preference.setEnabled(true)
        XCTAssertFalse(preference.shouldMirror(macID: "mac", sessionStartedAt: 10))
    }

    func testDismissalsArePersistedAndPrunedToPairedMacs() throws {
        let (defaults, cleanUp) = makeDefaults()
        defer { cleanUp() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapRemoteTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)

        XCTAssertTrue(store.loadRemoteLiveMirrorPreference(defaults: defaults).isEnabled)
        store.dismissRemoteMacLiveActivity(macID: studioID, sessionStartedAt: 1_766_200_000.25, defaults: defaults)
        store.dismissRemoteMacLiveActivity(macID: bookID, sessionStartedAt: nil, defaults: defaults)

        var loaded = store.loadRemoteLiveMirrorPreference(defaults: defaults)
        XCTAssertEqual(loaded.dismissedSessionStartedAtByMac, [
            studioID.uuidString: 1_766_200_000.25,
            bookID.uuidString: YapRemoteLiveMirrorPreference.unknownSessionStart
        ])
        XCTAssertFalse(loaded.shouldMirror(macID: studioID, status: status(.meeting, startedAt: 1_766_200_000.25)))
        XCTAssertNotNil(defaults.dictionary(forKey: "yap.remoteMacLiveActivityDismissedSessions"))

        // The MacBook was unpaired.
        XCTAssertTrue(loaded.prune(to: [studio()]))
        XCTAssertEqual(Array(loaded.dismissedSessionStartedAtByMac.keys), [studioID.uuidString])
        XCTAssertFalse(loaded.prune(to: [studio()]))

        store.setRemoteMacLiveActivityEnabled(false, defaults: defaults)
        XCTAssertFalse(store.loadRemoteLiveMirrorPreference(defaults: defaults).isEnabled)
        store.setRemoteMacLiveActivityEnabled(true, defaults: defaults)
        let back = store.loadRemoteLiveMirrorPreference(defaults: defaults)
        XCTAssertTrue(back.isEnabled)
        XCTAssertEqual(back.dismissedSessionStartedAtByMac, [:])
        XCTAssertNil(defaults.dictionary(forKey: "yap.remoteMacLiveActivityDismissedSessions"))

        XCTAssertEqual(try roundTrip(loaded), loaded)
        XCTAssertTrue(try decode(YapRemoteLiveMirrorPreference.self, "{}").isEnabled)
    }

    // MARK: - Finding the Mac With a Session

    /// What each Mac answers, changeable between rounds.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [UUID: Result<YapRemoteMacStatus, YapComputeFailure>] = [:]
        private var asked: [UUID] = []

        func set(_ id: UUID, _ answer: Result<YapRemoteMacStatus, YapComputeFailure>) {
            lock.lock()
            answers[id] = answer
            lock.unlock()
        }

        var askedIDs: [UUID] {
            lock.lock()
            defer { lock.unlock() }
            return asked
        }

        func fetch(_ mac: YapPairedMac) throws -> YapRemoteMacStatus {
            lock.lock()
            asked.append(mac.id)
            let answer = answers[mac.id] ?? .failure(.unreachable)
            lock.unlock()
            return try answer.get()
        }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool

        init(_ value: Bool) { stored = value }

        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    private func poller(_ script: Script, grace: TimeInterval = 20) -> YapRemoteMacSessionPoller {
        YapRemoteMacSessionPoller(grace: grace) { mac in try script.fetch(mac) }
    }

    func testThePollerFindsTheMacWithASession() async {
        let script = Script()
        script.set(studioID, .success(status(.idle, name: "Mac Studio")))
        script.set(bookID, .success(status(.meeting, startedAt: 700, name: "MacBook Pro")))
        script.set(miniID, .failure(.unreachable))

        let result = await poller(script).poll(
            macs: [studio(), book(), mini()],
            preference: YapRemoteLiveMirrorPreference()
        )
        XCTAssertEqual(Set(script.askedIDs), [studioID, bookID, miniID])
        XCTAssertEqual(result.sessions.map(\.macID), [bookID])
        XCTAssertEqual(result.mirrored?.macID, bookID)
        XCTAssertEqual(result.mirrored?.macName, "MacBook Pro")
        XCTAssertEqual(result.mirrored?.status.mode, .meeting)
        XCTAssertEqual(result.mirrored?.isStale, false)
        XCTAssertEqual(result.idleMacIDs, [studioID])
        XCTAssertEqual(result.failures, [miniID: .unreachable])
        XCTAssertTrue(result.hasActiveSession)
        XCTAssertFalse(result.preferenceChanged)
    }

    func testThePollerAsksMacsInPriorityOrderAndOnlyThoseWithAToken() async {
        let targets = YapRemoteMacSessionPoller.targets(
            [studio(), book(token: ""), mini()],
            priority: [miniID, bookID, studioID]
        )
        XCTAssertEqual(targets.map(\.id), [miniID, studioID])
        // Without a priority: in the order they were paired. Compute being off plays no part.
        var quiet = studio()
        quiet.computeEnabled = false
        XCTAssertEqual(YapRemoteMacSessionPoller.targets([mini(), quiet, book()], priority: []).map(\.id), [studioID, bookID, miniID])

        let script = Script()
        script.set(studioID, .success(status(.ambient, startedAt: 1, name: "Mac Studio")))
        script.set(miniID, .success(status(.ambient, startedAt: 2, name: "Mac mini")))
        let result = await poller(script).poll(
            macs: [studio(), book(token: ""), mini()],
            priority: [miniID, bookID, studioID],
            preference: YapRemoteLiveMirrorPreference()
        )
        XCTAssertFalse(script.askedIDs.contains(bookID))
        // Two Macs listening: both are found, the one that is asked first is shown.
        XCTAssertEqual(result.sessions.map(\.macID), [miniID, studioID])
        XCTAssertEqual(result.mirrored?.macID, miniID)
        XCTAssertEqual(result.mirrorCandidates.map(\.macID), [miniID, studioID])
    }

    func testAMeetingIsShownBeforeAmbientOnAnotherMac() async {
        let script = Script()
        script.set(studioID, .success(status(.ambient, startedAt: 1, name: "Mac Studio")))
        script.set(bookID, .success(status(.meeting, startedAt: 2, name: "MacBook Pro")))
        let result = await poller(script).poll(macs: [studio(), book()], preference: YapRemoteLiveMirrorPreference())
        XCTAssertEqual(result.sessions.map(\.macID), [studioID, bookID])
        XCTAssertEqual(result.mirrorCandidates.map(\.macID), [bookID, studioID])
        XCTAssertEqual(result.mirrored?.status.mode, .meeting)
    }

    func testThePollerRespectsTheSwitchAndADismissedSession() async {
        let script = Script()
        script.set(studioID, .success(status(.meeting, startedAt: 700, name: "Mac Studio")))
        let poller = poller(script)

        // Switched off: the session is known, and nothing is shown.
        let off = await poller.poll(macs: [studio()], preference: YapRemoteLiveMirrorPreference(isEnabled: false))
        XCTAssertEqual(off.sessions.map(\.macID), [studioID])
        XCTAssertNil(off.mirrored)

        // Dismissed: the same.
        var preference = YapRemoteLiveMirrorPreference()
        preference.dismiss(macID: studioID.uuidString, sessionStartedAt: 700)
        let dismissed = await poller.poll(macs: [studio()], preference: preference)
        XCTAssertEqual(dismissed.sessions.count, 1)
        XCTAssertNil(dismissed.mirrored)
        XCTAssertFalse(dismissed.preferenceChanged)
        XCTAssertEqual(dismissed.preference, preference)

        // A Mac that does not answer has not ended anything: the dismissal stands.
        script.set(studioID, .failure(.unreachable))
        let silent = await poller.poll(macs: [studio()], preference: preference)
        XCTAssertNil(silent.mirrored)
        XCTAssertFalse(silent.preferenceChanged)
        XCTAssertEqual(silent.preference.dismissedSessionStartedAtByMac.count, 1)

        // The Mac starts another meeting: shown, and the dismissal is dropped.
        script.set(studioID, .success(status(.meeting, startedAt: 4_300, name: "Mac Studio")))
        let next = await poller.poll(macs: [studio()], preference: preference)
        XCTAssertEqual(next.mirrored?.status.startedAt, 4_300)
        XCTAssertTrue(next.preferenceChanged)
        XCTAssertEqual(next.preference.dismissedSessionStartedAtByMac, [:])
    }

    func testADismissedMacDoesNotHideAnother() async {
        let script = Script()
        script.set(studioID, .success(status(.meeting, startedAt: 10, name: "Mac Studio")))
        script.set(bookID, .success(status(.ambient, startedAt: 20, name: "MacBook Pro")))
        var preference = YapRemoteLiveMirrorPreference()
        preference.dismiss(macID: studioID.uuidString, sessionStartedAt: 10)
        // A dismissal for a Mac that is no longer paired is cleared away.
        preference.dismiss(macID: miniID.uuidString, sessionStartedAt: 30)

        let result = await poller(script).poll(macs: [studio(), book()], preference: preference)
        XCTAssertEqual(result.mirrored?.macID, bookID)
        XCTAssertTrue(result.preferenceChanged)
        XCTAssertEqual(Array(result.preference.dismissedSessionStartedAtByMac.keys), [studioID.uuidString])
    }

    func testOneMissedAnswerDoesNotEndASession() async {
        let script = Script()
        script.set(studioID, .success(status(.meeting, startedAt: 700, name: "Mac Studio")))
        let poller = poller(script, grace: 20)
        let start = Date(timeIntervalSince1970: 10_000)
        let preference = YapRemoteLiveMirrorPreference()

        let first = await poller.poll(macs: [studio()], preference: preference, now: start)
        XCTAssertEqual(first.mirrored?.isStale, false)

        // The Mac goes quiet. What it said a moment ago still stands.
        script.set(studioID, .failure(.timeout))
        let soon = await poller.poll(macs: [studio()], preference: preference, now: start.addingTimeInterval(5))
        XCTAssertEqual(soon.mirrored?.macID, studioID)
        XCTAssertEqual(soon.mirrored?.isStale, true)
        XCTAssertEqual(soon.failures, [studioID: .timeout])

        // Still quiet after the grace: the session is let go.
        let later = await poller.poll(macs: [studio()], preference: preference, now: start.addingTimeInterval(21))
        XCTAssertNil(later.mirrored)
        XCTAssertTrue(later.sessions.isEmpty)
        // And it does not come back by itself.
        let after = await poller.poll(macs: [studio()], preference: preference, now: start.addingTimeInterval(22))
        XCTAssertTrue(after.sessions.isEmpty)
    }

    func testThePollerKeepsNoWordsUnderPrivacyLock() async throws {
        let withWords = try decode(YapRemoteMacStatus.self, secretStatus)
        let script = Script()
        script.set(studioID, .success(withWords))
        let privacyLock = LockedFlag(false)
        let poller = YapRemoteMacSessionPoller(grace: 20, privacyLocked: { privacyLock.value }) { mac in
            try script.fetch(mac)
        }
        let start = Date(timeIntervalSince1970: 10_000)
        let preference = YapRemoteLiveMirrorPreference()

        // Privacy Lock off: the latest line is there to show.
        let open = await poller.poll(macs: [studio()], preference: preference, now: start)
        XCTAssertEqual(open.mirrored?.status.recentLine, "The merger closes on the ninth.")
        XCTAssertEqual(open.mirrored?.status.isPrivacyRedacted, false)

        // It comes on, and the Mac misses a round. What is remembered of the session is
        // shown without the words it was remembered with.
        privacyLock.value = true
        script.set(studioID, .failure(.timeout))
        let remembered = await poller.poll(macs: [studio()], preference: preference, now: start.addingTimeInterval(2))
        XCTAssertEqual(remembered.mirrored?.isStale, true)
        XCTAssertEqual(remembered.mirrored?.status.mode, .meeting)
        XCTAssertEqual(remembered.mirrored?.status.markCount, 4)
        try assertNoSecretWords(in: remembered.mirrored?.status)

        // And they are gone from what the poller keeps: with the lock off again and the
        // Mac still quiet, there is nothing to bring back.
        privacyLock.value = false
        let stillQuiet = await poller.poll(macs: [studio()], preference: preference, now: start.addingTimeInterval(4))
        XCTAssertEqual(stillQuiet.mirrored?.isStale, true)
        try assertNoSecretWords(in: stillQuiet.mirrored?.status)

        // A fetch that knows nothing of Privacy Lock and answers with words: under the
        // lock, none of them is in the result.
        privacyLock.value = true
        script.set(studioID, .success(withWords))
        let answered = await poller.poll(macs: [studio()], preference: preference, now: start.addingTimeInterval(6))
        XCTAssertEqual(answered.sessions.count, 1)
        XCTAssertEqual(answered.mirrored?.isStale, false)
        for session in answered.sessions + answered.mirrorCandidates {
            try assertNoSecretWords(in: session.status)
        }

        // Only asking the Mac again with the lock off brings words back.
        privacyLock.value = false
        let reopened = await poller.poll(macs: [studio()], preference: preference, now: start.addingTimeInterval(8))
        XCTAssertEqual(reopened.mirrored?.status.recentLine, "The merger closes on the ninth.")
    }

    func testThePollerAsksItsAPIUnderPrivacyLock() async throws {
        let body = secretStatus
        let transport = RecordingTransport { _, _ in YapHTTPResponse(status: 200, body: Data(body.utf8)) }
        let privacyLock = LockedFlag(true)
        let poller = YapRemoteMacSessionPoller(
            api: YapRemoteMacAPI(transport: transport),
            windowMinutes: 10,
            includeCatchUp: true,
            privacyLocked: { privacyLock.value }
        )
        let preference = YapRemoteLiveMirrorPreference()

        let locked = await poller.poll(macs: [studio()], preference: preference)
        XCTAssertEqual(locked.mirrored?.status.mode, .meeting)
        try assertNoSecretWords(in: locked.mirrored?.status)
        XCTAssertEqual(transport.paths, ["/v1/remote/status?windowMinutes=10&includeCatchUp=false"])

        // The lock is read every round, not once when the poller was made.
        privacyLock.value = false
        let open = await poller.poll(macs: [studio()], preference: preference)
        XCTAssertEqual(open.mirrored?.status.catchUpBullets, ["Merger closes on the ninth", "Layoffs follow in March"])
        XCTAssertEqual(transport.paths.last, "/v1/remote/status?windowMinutes=10&includeCatchUp=true")
    }

    func testARefusedTokenEndsTheSessionAtOnce() async {
        let script = Script()
        script.set(studioID, .success(status(.meeting, startedAt: 700, name: "Mac Studio")))
        let poller = poller(script)
        let start = Date(timeIntervalSince1970: 10_000)
        _ = await poller.poll(macs: [studio()], preference: YapRemoteLiveMirrorPreference(), now: start)

        script.set(studioID, .failure(.unauthorized))
        let refused = await poller.poll(macs: [studio()], preference: YapRemoteLiveMirrorPreference(), now: start.addingTimeInterval(1))
        XCTAssertTrue(refused.sessions.isEmpty)
        XCTAssertEqual(refused.failures, [studioID: .unauthorized])

        XCTAssertTrue(YapRemoteMacSessionSelector.isPassing(.unreachable))
        XCTAssertTrue(YapRemoteMacSessionSelector.isPassing(.busy))
        XCTAssertFalse(YapRemoteMacSessionSelector.isPassing(.unsupported))
    }

    func testAnUnpairedMacIsForgottenAndPollIntervalsFollowTheSession() async {
        let script = Script()
        script.set(studioID, .success(status(.meeting, startedAt: 700, name: "Mac Studio")))
        let poller = poller(script)
        let start = Date(timeIntervalSince1970: 10_000)
        _ = await poller.poll(macs: [studio()], preference: YapRemoteLiveMirrorPreference(), now: start)

        // Unpaired, paired again, and not answering: nothing of the old session is left.
        _ = await poller.poll(macs: [], preference: YapRemoteLiveMirrorPreference(), now: start.addingTimeInterval(1))
        script.set(studioID, .failure(.unreachable))
        let again = await poller.poll(macs: [studio()], preference: YapRemoteLiveMirrorPreference(), now: start.addingTimeInterval(2))
        XCTAssertTrue(again.sessions.isEmpty)

        XCTAssertLessThan(
            YapRemoteMacTiming.pollInterval(hasActiveSession: true),
            YapRemoteMacTiming.pollInterval(hasActiveSession: false)
        )
        let session = YapRemoteMacSession(macID: studioID, macName: "Mac Studio", status: status(.meeting, startedAt: 700))
        let other = YapRemoteMacSession(macID: studioID, macName: "Mac Studio", status: status(.meeting, startedAt: 900))
        XCTAssertNotEqual(session.id, other.id)
    }

    // MARK: - This iPhone as a Thin Client

    private let now = Date(timeIntervalSince1970: 50_000)

    private func ready(_ id: UUID, streams: Bool = true, busy: Bool = false, age: TimeInterval = 5) -> YapThinClientMacReadiness {
        YapThinClientMacReadiness(
            macID: id,
            isReachable: true,
            isComputeReady: true,
            supportsStreaming: streams,
            isBusy: busy,
            checkedAt: now.addingTimeInterval(-age)
        )
    }

    private func decide(
        _ mode: YapComputeMode,
        macs: [YapPairedMac],
        readiness: [YapThinClientMacReadiness],
        fallback: Bool = true,
        priority: [UUID] = []
    ) -> YapThinClientOffloadDecision {
        YapThinClientOffloadPolicy.decide(
            preference: YapComputePreference(mode: mode, fallbackToDeviceIfUnavailable: fallback, macPriorityOrder: priority),
            pairedMacs: macs,
            readiness: Dictionary(uniqueKeysWithValues: readiness.map { ($0.macID, $0) }),
            now: now
        )
    }

    func testThisIPhoneOnlyAlwaysRunsHere() {
        // Even with a Mac in reach that streams.
        let decision = decide(.thisDeviceOnly, macs: [studio()], readiness: [ready(studioID)])
        XCTAssertEqual(decision.execution, .onDevice)
        XCTAssertFalse(decision.shouldSkipEagerLocalModelLoad)
        XCTAssertFalse(decision.prefersStreamingToMac)
        XCTAssertTrue(decision.runsOnDevice)
        XCTAssertEqual(decision.reason, .thisDeviceOnly)
        XCTAssertTrue(decision.candidateMacIDs.isEmpty)
    }

    func testNoPairedMacAlwaysRunsHere() {
        for mode in [YapComputeMode.automatic, .specificMac(studioID), .thisDeviceOnly] {
            let decision = decide(mode, macs: [], readiness: [ready(studioID)])
            XCTAssertEqual(decision.execution, .onDevice)
            XCTAssertFalse(decision.shouldSkipEagerLocalModelLoad)
        }
        XCTAssertEqual(decide(.automatic, macs: [], readiness: []).reason, .noPairedMac)
    }

    func testAutomaticStreamsToAReachableMacAndSkipsTheLocalModel() {
        let decision = decide(.automatic, macs: [studio()], readiness: [ready(studioID)])
        XCTAssertEqual(decision.execution, .streamToMac(studioID))
        XCTAssertTrue(decision.shouldSkipEagerLocalModelLoad)
        XCTAssertTrue(decision.prefersStreamingToMac)
        XCTAssertTrue(decision.fallsBackToDevice)
        XCTAssertTrue(decision.loadsLocalModelLazily)
        XCTAssertFalse(decision.runsOnDevice)
        XCTAssertEqual(decision.reason, .macReady)
        XCTAssertEqual(decision.execution.macID, studioID)
    }

    func testAMacThatDoesNotStreamStillSparesTheLocalModel() {
        // Compute is ready there: the whole recording goes over once the user stops.
        let decision = decide(.automatic, macs: [studio()], readiness: [ready(studioID, streams: false)])
        XCTAssertEqual(decision.execution, .offloadToMac(studioID))
        XCTAssertTrue(decision.shouldSkipEagerLocalModelLoad)
        XCTAssertFalse(decision.prefersStreamingToMac)
        XCTAssertTrue(decision.loadsLocalModelLazily)
    }

    func testAutomaticRunsHereWhenNoMacCanBeCountedOn() {
        let unreachable = YapThinClientMacReadiness(macID: studioID, isReachable: false, checkedAt: now)
        let notReady = YapThinClientMacReadiness(macID: studioID, isReachable: true, isComputeReady: false, supportsStreaming: true, checkedAt: now)
        let cases: [([YapThinClientMacReadiness], YapThinClientOffloadDecision.Reason)] = [
            ([], .noReachableMac),                                  // never checked
            ([unreachable], .noReachableMac),
            ([ready(studioID, age: 600)], .noReachableMac),         // checked long ago
            ([ready(studioID, age: -60)], .noReachableMac),         // a check from the future
            ([notReady], .macNotReady),                             // compute off, or no speech model
            ([ready(studioID, busy: true)], .macNotReady)
        ]
        for (readiness, reason) in cases {
            let decision = decide(.automatic, macs: [studio()], readiness: readiness)
            XCTAssertEqual(decision.execution, .onDevice, "\(reason)")
            // Nothing else will hear it: the model is warmed up as it always was.
            XCTAssertFalse(decision.shouldSkipEagerLocalModelLoad, "\(reason)")
            XCTAssertFalse(decision.loadsLocalModelLazily)
            XCTAssertEqual(decision.reason, reason)
        }
    }

    func testAutomaticFollowsPriorityAndPrefersAMacThatStreams() {
        // Both stream: the one named first.
        let both = decide(
            .automatic,
            macs: [studio(), book()],
            readiness: [ready(studioID), ready(bookID)],
            priority: [bookID, studioID]
        )
        XCTAssertEqual(both.execution, .streamToMac(bookID))
        XCTAssertEqual(both.candidateMacIDs, [bookID, studioID])

        // The first cannot stream: the second is streamed to, the first kept in reserve.
        let mixed = decide(
            .automatic,
            macs: [studio(), book()],
            readiness: [ready(studioID, streams: false), ready(bookID)],
            priority: [studioID, bookID]
        )
        XCTAssertEqual(mixed.execution, .streamToMac(bookID))
        XCTAssertEqual(mixed.candidateMacIDs, [bookID, studioID])

        // The first is out of reach: the second.
        let away = decide(.automatic, macs: [studio(), book()], readiness: [ready(bookID)], priority: [studioID, bookID])
        XCTAssertEqual(away.execution, .streamToMac(bookID))
    }

    func testAMacSwitchedOffForComputeIsNotUsed() {
        var off = studio()
        off.computeEnabled = false
        let switchedOff = decide(.automatic, macs: [off], readiness: [ready(studioID)])
        XCTAssertEqual(switchedOff.execution, .onDevice)
        XCTAssertFalse(switchedOff.shouldSkipEagerLocalModelLoad)
        XCTAssertEqual(switchedOff.reason, .noMacForCompute)

        let noToken = decide(.automatic, macs: [studio(token: "")], readiness: [ready(studioID)])
        XCTAssertEqual(noToken.execution, .onDevice)
        XCTAssertEqual(noToken.reason, .noMacForCompute)
    }

    func testASpecificMacIsTheOnlyOneAsked() {
        let chosen = decide(.specificMac(bookID), macs: [studio(), book()], readiness: [ready(studioID), ready(bookID)])
        XCTAssertEqual(chosen.execution, .streamToMac(bookID))
        XCTAssertEqual(chosen.candidateMacIDs, [bookID])
        XCTAssertTrue(chosen.shouldSkipEagerLocalModelLoad)

        // It is out of reach, and the other one is not a stand-in for it.
        let away = decide(.specificMac(bookID), macs: [studio(), book()], readiness: [ready(studioID)])
        XCTAssertEqual(away.execution, .onDevice)
        XCTAssertFalse(away.shouldSkipEagerLocalModelLoad)
        XCTAssertEqual(away.reason, .noReachableMac)

        // A Mac that is no longer paired leaves nothing waiting on it.
        let gone = decide(.specificMac(miniID), macs: [studio()], readiness: [ready(studioID)])
        XCTAssertEqual(gone.execution, .onDevice)
        XCTAssertEqual(gone.reason, .noMacForCompute)
    }

    func testASpecificMacWithoutFallbackNeverRunsHere() {
        let reachable = decide(.specificMac(studioID), macs: [studio()], readiness: [ready(studioID)], fallback: false)
        XCTAssertEqual(reachable.execution, .streamToMac(studioID))
        XCTAssertFalse(reachable.fallsBackToDevice)
        XCTAssertTrue(reachable.shouldSkipEagerLocalModelLoad)
        XCTAssertFalse(reachable.loadsLocalModelLazily)

        let away = decide(.specificMac(studioID), macs: [studio()], readiness: [], fallback: false)
        XCTAssertEqual(away.execution, .unavailable(studioID))
        XCTAssertFalse(away.runsOnDevice)
        XCTAssertNil(away.execution.macID)
        // Nothing will run here, so nothing is warmed up.
        XCTAssertTrue(away.shouldSkipEagerLocalModelLoad)
        XCTAssertFalse(away.loadsLocalModelLazily)
    }

    func testAMacThatFailsHandsTheDictationToThisIPhone() {
        let streaming = decide(.automatic, macs: [studio()], readiness: [ready(studioID)])

        // The Mac dropped out in the middle of a sentence: this iPhone loads its recognizer
        // now and reads what the chunker kept.
        let fallback = YapThinClientOffloadPolicy.afterFailure(of: streaming, streamed: true)
        XCTAssertEqual(fallback.execution, .onDevice)
        XCTAssertFalse(fallback.shouldSkipEagerLocalModelLoad)
        XCTAssertEqual(fallback.reason, .macFailed)

        // Something that already runs here has nothing to fall back from.
        XCTAssertEqual(YapThinClientOffloadPolicy.afterFailure(of: fallback, streamed: false), fallback)
    }

    func testAFailureBeforeAnyAudioTriesTheNextMac() {
        let readiness = [ready(studioID), ready(bookID, streams: false)]
        let first = decide(.automatic, macs: [studio(), book()], readiness: readiness, priority: [studioID, bookID])
        XCTAssertEqual(first.execution, .streamToMac(studioID))
        let known = Dictionary(uniqueKeysWithValues: readiness.map { ($0.macID, $0) })

        // The first never took a piece: the second gets the dictation.
        let next = YapThinClientOffloadPolicy.afterFailure(of: first, streamed: false, readiness: known)
        XCTAssertEqual(next.execution, .offloadToMac(bookID))
        XCTAssertTrue(next.shouldSkipEagerLocalModelLoad)
        XCTAssertEqual(next.candidateMacIDs, [bookID])

        // And after the last one, this iPhone.
        XCTAssertEqual(YapThinClientOffloadPolicy.afterFailure(of: next, streamed: false, readiness: known).execution, .onDevice)

        // A stream that was under way is not started over on a Mac that heard none of it.
        XCTAssertEqual(YapThinClientOffloadPolicy.afterFailure(of: first, streamed: true, readiness: known).execution, .onDevice)

        // Without "Fall back to this iPhone" there is nowhere left.
        let strict = decide(.specificMac(studioID), macs: [studio()], readiness: [ready(studioID)], fallback: false)
        let stuck = YapThinClientOffloadPolicy.afterFailure(of: strict, streamed: true)
        XCTAssertEqual(stuck.execution, .unavailable(studioID))
        XCTAssertEqual(stuck.reason, .macFailed)
    }

    func testReadinessComesFromACheckOfTheMac() {
        let probe = YapMacComputeProbeResult(
            macID: studioID,
            macName: "Mac Studio",
            endpoint: YapSyncEndpoint(host: lanHost),
            transport: .wifi,
            capabilities: YapMacComputeCapabilities(enabled: true, macName: "Mac Studio"),
            checkedAt: now
        )
        let readiness = YapThinClientMacReadiness(probe: probe, supportsStreaming: true)
        XCTAssertTrue(readiness.canCompute)
        XCTAssertTrue(readiness.supportsStreaming)
        XCTAssertTrue(readiness.isFresh(now: now.addingTimeInterval(30)))
        XCTAssertFalse(readiness.isFresh(now: now.addingTimeInterval(YapComputeTiming.knownRouteLifetime + 1)))

        let offline = YapThinClientMacReadiness(
            probe: YapMacComputeProbeResult(macID: studioID, macName: "Mac Studio", failure: .unreachable, checkedAt: now),
            supportsStreaming: true
        )
        XCTAssertFalse(offline.canCompute)
    }

    // MARK: - Cutting Audio Into a Stream

    /// A sound that is different at every sample, so nothing can be lost or swapped unseen.
    private func audio(_ count: Int, from start: Int = 0) -> [Float] {
        (start..<(start + count)).map { Float(($0 * 37) % 2_000) / 1_000 - 1 }
    }

    func testADictationIsCutIntoOneSecondPieces() throws {
        var chunker = YapAudioStreamChunker(sessionId: "s-1", mode: .dictation)
        XCTAssertEqual(chunker.configuration.samplesPerChunk, 16_000)
        let samples = audio(40_000)   // 2.5 s

        // As it comes off the microphone: uneven buffers.
        var chunks: [YapComputeStreamChunkRequest] = []
        var offset = 0
        for size in [4_800, 1_600, 9_700, 15_900, 8_000] {
            chunks += chunker.append(Array(samples[offset..<(offset + size)]))
            offset += size
        }
        XCTAssertEqual(offset, 40_000)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunker.pendingSampleCount, 8_000)
        XCTAssertEqual(chunker.capturedSeconds, 2.5)

        let last = try XCTUnwrap(chunker.finish())
        chunks.append(last)
        XCTAssertNil(chunker.finish())
        XCTAssertEqual(chunker.pendingSampleCount, 0)

        XCTAssertEqual(chunks.map(\.seq), [0, 1, 2])
        XCTAssertEqual(chunker.nextSeq, 3)
        XCTAssertTrue(chunks.allSatisfy { $0.sessionId == "s-1" && $0.mode == .dictation })
        XCTAssertTrue(chunks.allSatisfy { $0.format == "pcm16k" && $0.sampleRate == 16_000 && $0.isSpeech })
        // A second of 16-bit audio is 32 000 bytes; the last piece is the half second left.
        XCTAssertEqual(chunks.map { $0.audio?.count }, [32_000, 32_000, 16_000])

        // Put back together, the pieces are the recording: nothing missing, nothing twice.
        let sent = chunks.compactMap(\.audio).reduce(Data(), +)
        XCTAssertEqual(sent, YapComputeAudio.pcm16(samples))
    }

    func testAPieceNeverWeighsMoreThan128KB() throws {
        // Asked for ten seconds a piece: the limit decides.
        let configuration = YapAudioStreamChunker.Configuration(chunkSeconds: 10)
        XCTAssertEqual(configuration.maxChunkBytes, 131_072)
        XCTAssertEqual(configuration.samplesPerChunk, 48_960)
        var chunker = YapAudioStreamChunker(sessionId: UUID().uuidString, mode: .meeting, configuration: configuration)

        var chunks = chunker.append(audio(160_000))
        if let rest = chunker.finish() { chunks.append(rest) }
        XCTAssertEqual(chunks.count, 4)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.audioBase64.utf8.count, 128 * 1024)
            // The whole request, as it goes to the Mac.
            let request = try YapRemoteMacAPI.streamChunkRequest(token: "t", body: chunk)
            XCTAssertLessThanOrEqual(request.body.count, 128 * 1024)
            XCTAssertEqual(try JSONDecoder().decode(YapComputeStreamChunkRequest.self, from: request.body), chunk)
        }
        XCTAssertEqual(chunks[0].audioBase64.utf8.count, 130_560)
        XCTAssertEqual(chunks.map(\.seq), [0, 1, 2, 3])

        // The standard pieces are far inside it.
        for mode in YapComputeStreamMode.allCases {
            let standard = YapAudioStreamChunker.Configuration.standard(for: mode)
            XCTAssertLessThanOrEqual(standard.samplesPerChunk, standard.maxSamplesPerChunk)
        }
        XCTAssertEqual(YapAudioStreamChunker.Configuration.standard(for: .dictation).chunkSeconds, 1.0)
        XCTAssertEqual(YapAudioStreamChunker.Configuration.standard(for: .meeting).samplesPerChunk, 32_000)

        // A limit of nothing still makes progress, a sample at a time.
        let tiny = YapAudioStreamChunker.Configuration(maxChunkBytes: 0)
        XCTAssertGreaterThanOrEqual(tiny.samplesPerChunk, 1)
    }

    /// Feeds `samples` in uneven buffers, as a microphone would, and returns every piece.
    private func pieces(
        of samples: [Float],
        from chunker: inout YapAudioStreamChunker,
        buffer: Int = 257
    ) -> [YapComputeStreamChunkRequest] {
        var chunks: [YapComputeStreamChunkRequest] = []
        var offset = 0
        var round = 0
        while offset < samples.count {
            let size = min(buffer + round % 7, samples.count - offset)
            // Silence now and then: `false` is a byte longer than `true` on the wire.
            chunks += chunker.append(Array(samples[offset..<(offset + size)]), isSpeech: round % 3 != 0)
            offset += size
            round += 1
        }
        if let rest = chunker.finish() { chunks.append(rest) }
        return chunks
    }

    /// The whole request of every piece is inside `limit`, weighs exactly what the chunker
    /// counted, and reads back as the piece it was made from.
    private func assertEveryRequestFits(
        _ chunks: [YapComputeStreamChunkRequest],
        of chunker: YapAudioStreamChunker,
        limit: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(chunker.configuration.maxChunkBytes, limit, file: file, line: line)
        for chunk in chunks {
            let body = try YapRemoteMacAPI.streamChunkRequest(token: "t", body: chunk).body
            XCTAssertLessThanOrEqual(body.count, limit, "piece \(chunk.seq)", file: file, line: line)
            // The envelope was measured with the longest sequence number (19 digits) and
            // `false`; this piece's own are shorter by that much, and the rest is its audio.
            let spared = (19 - String(chunk.seq).utf8.count) + (chunk.isSpeech ? 1 : 0)
            XCTAssertEqual(
                body.count,
                chunker.requestEnvelopeBytes - spared + chunk.audioBase64.utf8.count,
                "piece \(chunk.seq)",
                file: file,
                line: line
            )
            XCTAssertEqual(try JSONDecoder().decode(YapComputeStreamChunkRequest.self, from: body), chunk, file: file, line: line)
        }
    }

    func testAPieceWithALongSessionIdStaysInsideASmallLimit() throws {
        // An id twenty times the length of one of Yap's own, under the smallest limit there is.
        let sessionId = String(repeating: "s", count: 720)
        let configuration = YapAudioStreamChunker.Configuration(chunkSeconds: 1, maxChunkBytes: 1_024)
        XCTAssertEqual(configuration.maxChunkBytes, 1_024)
        var chunker = YapAudioStreamChunker(sessionId: sessionId, mode: .dictation, configuration: configuration)

        // The fields alone are most of the limit, and far more than the room usually left for them.
        XCTAssertEqual(
            chunker.requestEnvelopeBytes,
            #"{"sessionId":"","seq":9223372036854775807,"mode":"dictation","format":"pcm16k","sampleRate":16000,"audioBase64":"","isSpeech":false}"#.utf8.count + 720
        )
        XCTAssertEqual(chunker.requestEnvelopeBytes, 852)
        XCTAssertGreaterThan(chunker.requestEnvelopeBytes, YapAudioStreamChunker.Configuration.envelopeBytes)
        XCTAssertTrue(chunker.fitsMaxChunkBytes)
        // 172 bytes are left: 43 groups of four Base64 characters, 129 bytes of audio, 64 samples.
        XCTAssertEqual(chunker.samplesPerChunk, 64)
        // Counting only the usual 512 would have let 192 through, and every request over the limit.
        XCTAssertEqual(configuration.samplesPerChunk, 192)
        XCTAssertEqual(configuration.samplesPerChunk(envelopeBytes: chunker.requestEnvelopeBytes), 64)

        // Enough pieces for the sequence number to grow from one digit to four.
        let samples = audio(64 * 1_100 + 31)
        let chunks = pieces(of: samples, from: &chunker)
        XCTAssertEqual(chunks.count, 1_101)
        XCTAssertEqual(chunks.map(\.seq), Array(0..<1_101))
        XCTAssertTrue(chunks.contains { $0.isSpeech } && chunks.contains { !$0.isSpeech })
        try assertEveryRequestFits(chunks, of: chunker, limit: 1_024)
        // A full piece is as large as the limit allows. Under the longest sequence number
        // its 64 samples (172 characters) fill the limit to the byte, and a 65th (176)
        // would be over it.
        XCTAssertEqual(chunker.requestEnvelopeBytes + 172, 1_024)
        let fullest = try XCTUnwrap(chunks.map { try YapRemoteMacAPI.streamChunkRequest(token: "t", body: $0).body.count }.max())
        // Here the numbers have four digits of the nineteen, so the heaviest is fifteen under.
        XCTAssertEqual(fullest, 1_024 - 15)
        // Nothing was lost to make them fit.
        XCTAssertEqual(chunks.compactMap(\.audio).reduce(Data(), +), YapComputeAudio.pcm16(samples))
        XCTAssertEqual(chunks.dropLast().map { $0.audio?.count }, Array(repeating: 128, count: 1_100))
        XCTAssertEqual(chunks.last?.audio?.count, 62)
    }

    func testAnIdThatNeedsEscapingIsWeighedAsItIsSent() throws {
        // Quotes, backslashes, a line break, a slash, and letters of more than one byte:
        // what JSON makes of them is longer than the id, and that is what counts.
        let sessionId = String(repeating: "\"séance\" \\ a/b\n🎙️ ", count: 40)
        let configuration = YapAudioStreamChunker.Configuration(chunkSeconds: 0.25, maxChunkBytes: 2_048)
        for mode in YapComputeStreamMode.allCases {
            var chunker = YapAudioStreamChunker(sessionId: sessionId, mode: mode, configuration: configuration)
            XCTAssertGreaterThan(chunker.requestEnvelopeBytes, sessionId.utf8.count + 100)
            XCTAssertLessThan(chunker.requestEnvelopeBytes, 2_048)
            XCTAssertTrue(chunker.fitsMaxChunkBytes)
            XCTAssertLessThan(chunker.samplesPerChunk, 4_000)

            let samples = audio(chunker.samplesPerChunk * 120 + 5)
            let chunks = pieces(of: samples, from: &chunker, buffer: 61)
            XCTAssertEqual(chunks.count, 121)
            try assertEveryRequestFits(chunks, of: chunker, limit: 2_048)
            XCTAssertTrue(chunks.allSatisfy { $0.sessionId == sessionId && $0.mode == mode })
            XCTAssertEqual(chunks.compactMap(\.audio).reduce(Data(), +), YapComputeAudio.pcm16(samples))
        }
    }

    func testALimitTooSmallToBeUsefulIsRaisedToTheMinimum() throws {
        typealias Configuration = YapAudioStreamChunker.Configuration
        XCTAssertEqual(Configuration.minimumMaxChunkBytes, 1_024)
        XCTAssertEqual(Configuration.minimumMaxChunkBytes, 2 * Configuration.envelopeBytes)

        for asked in [Int.min, -1, 0, 1, 100, 512, 1_023] {
            XCTAssertEqual(Configuration(maxChunkBytes: asked).maxChunkBytes, 1_024, "\(asked)")
        }
        XCTAssertEqual(Configuration(maxChunkBytes: 1_024).maxChunkBytes, 1_024)
        XCTAssertEqual(Configuration(maxChunkBytes: 1_025).maxChunkBytes, 1_025)
        // Set afterwards, it is raised all the same.
        var configuration = Configuration()
        configuration.maxChunkBytes = 7
        XCTAssertEqual(configuration.maxChunkBytes, 1_024)
        configuration.maxChunkBytes = 4_096
        XCTAssertEqual(configuration.maxChunkBytes, 4_096)

        // At the minimum, a stream under one of Yap's own ids has 512 bytes for its fields,
        // which weigh far less, and 512 for sound: 192 samples a piece.
        let tiny = Configuration(chunkSeconds: 1, maxChunkBytes: 0)
        var chunker = YapAudioStreamChunker(sessionId: UUID().uuidString, mode: .meeting, configuration: tiny)
        XCTAssertLessThan(chunker.requestEnvelopeBytes, Configuration.envelopeBytes)
        XCTAssertTrue(chunker.fitsMaxChunkBytes)
        XCTAssertEqual(chunker.samplesPerChunk, 192)
        XCTAssertEqual(chunker.samplesPerChunk, tiny.samplesPerChunk)
        let samples = audio(192 * 12 + 7)
        let chunks = pieces(of: samples, from: &chunker)
        XCTAssertEqual(chunks.count, 13)
        try assertEveryRequestFits(chunks, of: chunker, limit: 1_024)
        XCTAssertEqual(chunks.compactMap(\.audio).reduce(Data(), +), YapComputeAudio.pcm16(samples))

        // The standard streams are sized as they always were: their own fields are well
        // inside the room left for them.
        for mode in YapComputeStreamMode.allCases {
            let standard = YapAudioStreamChunker(sessionId: UUID().uuidString, mode: mode)
            XCTAssertLessThan(standard.requestEnvelopeBytes, Configuration.envelopeBytes)
            XCTAssertEqual(standard.samplesPerChunk, standard.configuration.samplesPerChunk)
            XCTAssertTrue(standard.fitsMaxChunkBytes)
        }
    }

    func testAnIdLongerThanTheLimitStillMovesAndSaysItDoesNotFit() throws {
        // Where the limit can be kept, it is: these fields leave room for exactly one sample.
        let configuration = YapAudioStreamChunker.Configuration(chunkSeconds: 1, maxChunkBytes: 1_024)
        let bare = YapAudioStreamChunker.requestEnvelopeBytes(sessionId: "", mode: .dictation, sampleRate: 16_000)
        XCTAssertEqual(bare, 132)
        var snug = YapAudioStreamChunker(
            sessionId: String(repeating: "s", count: 1_024 - bare - 4),
            configuration: configuration
        )
        XCTAssertEqual(snug.requestEnvelopeBytes, 1_020)
        XCTAssertTrue(snug.fitsMaxChunkBytes)
        XCTAssertEqual(snug.samplesPerChunk, 1)
        let few = audio(12)
        let snugChunks = pieces(of: few, from: &snug, buffer: 5)
        XCTAssertEqual(snugChunks.count, 12)
        try assertEveryRequestFits(snugChunks, of: snug, limit: 1_024)

        // One byte more and there is no room for any: nothing can make such a piece fit.
        var over = YapAudioStreamChunker(
            sessionId: String(repeating: "s", count: 1_024 - bare - 3),
            configuration: configuration
        )
        XCTAssertFalse(over.fitsMaxChunkBytes)
        XCTAssertEqual(over.samplesPerChunk, 1)
        // The audio is not held back for it: a sample a piece, all of it, in order.
        let overChunks = pieces(of: few, from: &over, buffer: 5)
        XCTAssertEqual(overChunks.map(\.seq), Array(0..<12))
        XCTAssertEqual(overChunks.compactMap(\.audio).reduce(Data(), +), YapComputeAudio.pcm16(few))
        XCTAssertEqual(over.fallbackSamples, few)

        var absurd = YapAudioStreamChunker(sessionId: String(repeating: "s", count: 5_000), configuration: configuration)
        XCTAssertFalse(absurd.fitsMaxChunkBytes)
        XCTAssertEqual(pieces(of: few, from: &absurd, buffer: 5).count, 12)
    }

    // MARK: - 16-Bit PCM, Byte by Byte

    /// What each sample has to be on the wire, worked out by hand: a signed 16-bit number
    /// of 32 767 to the unit, low byte first.
    private let pcmCases: [(sample: Float, bytes: [UInt8], value: Int16)] = [
        (-1.0, [0x01, 0x80], -32_767),
        (0.0, [0x00, 0x00], 0),
        (1.0, [0xFF, 0x7F], 32_767),
        // Louder than full scale is full scale.
        (-2.5, [0x01, 0x80], -32_767),
        (2.5, [0xFF, 0x7F], 32_767),
        // What is not a number, and what has no end, is silence and not a bang.
        (.nan, [0x00, 0x00], 0),
        (.infinity, [0x00, 0x00], 0),
        (-.infinity, [0x00, 0x00], 0),
        // Halfway rounds away from nought: 16 383.5 becomes 16 384.
        (0.5, [0x00, 0x40], 16_384),
        (-0.5, [0x00, 0xC0], -16_384),
        // The two bytes are told apart: 0x0102 is 258, low byte 0x02 first.
        (258.0 / 32_767.0, [0x02, 0x01], 258),
        (-258.0 / 32_767.0, [0xFE, 0xFE], -258),
        (1.0 / 32_767.0, [0x01, 0x00], 1),
        (-1.0 / 32_767.0, [0xFF, 0xFF], -1),
        (-0.0, [0x00, 0x00], 0),
        (.leastNonzeroMagnitude, [0x00, 0x00], 0),
        (.greatestFiniteMagnitude, [0xFF, 0x7F], 32_767),
        (-.greatestFiniteMagnitude, [0x01, 0x80], -32_767)
    ]

    /// Reads 16-bit little-endian PCM the way a Mac does, with nothing of `YapComputeAudio` in it.
    private func int16s(littleEndian bytes: [UInt8]) -> [Int16] {
        stride(from: 0, to: bytes.count - 1, by: 2).map { index in
            Int16(bitPattern: UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8))
        }
    }

    func testPCM16IsSignedSixteenBitLowByteFirst() {
        for (sample, bytes, value) in pcmCases {
            XCTAssertEqual([UInt8](YapComputeAudio.pcm16([sample])), bytes, "\(sample)")
            XCTAssertEqual(int16s(littleEndian: [UInt8](YapComputeAudio.pcm16([sample]))), [value], "\(sample)")
        }
        // Together, in order, two bytes a sample and nothing around them.
        let all = [UInt8](YapComputeAudio.pcm16(pcmCases.map(\.sample)))
        XCTAssertEqual(all, pcmCases.flatMap(\.bytes))
        XCTAssertEqual(all.count, pcmCases.count * 2)
        XCTAssertEqual(int16s(littleEndian: all), pcmCases.map(\.value))
        XCTAssertEqual([UInt8](YapComputeAudio.pcm16([])), [])
        // The lowest number sixteen bits hold is never sent: the scale is the same both ways.
        XCTAssertFalse(int16s(littleEndian: all).contains(.min))
    }

    func testAPieceCarriesThoseBytesInBase64() throws {
        // Three samples a piece, so a piece is six bytes and eight characters, cut mid-stream.
        var chunker = YapAudioStreamChunker(sessionId: "s-pcm", configuration: .init(chunkSeconds: 3.0 / 16_000))
        XCTAssertEqual(chunker.samplesPerChunk, 3)

        var chunks = chunker.append([-1.0, 0.0, 1.0, -2.5])
        chunks += chunker.append([2.5, .nan, .infinity])
        chunks += chunker.append([-.infinity])
        if let rest = chunker.finish() { chunks.append(rest) }
        XCTAssertEqual(chunks.map(\.seq), [0, 1, 2])

        // 01 80 00 00 FF 7F · 01 80 FF 7F 00 00 · 00 00 00 00, encoded by hand.
        XCTAssertEqual(chunks.map(\.audioBase64), ["AYAAAP9/", "AYD/fwAA", "AAAAAA=="])
        XCTAssertEqual(chunks.map { $0.audio.map { [UInt8]($0) } }, [
            [0x01, 0x80, 0x00, 0x00, 0xFF, 0x7F],
            [0x01, 0x80, 0xFF, 0x7F, 0x00, 0x00],
            [0x00, 0x00, 0x00, 0x00]
        ])
        let heard = try chunks.flatMap { int16s(littleEndian: [UInt8](try XCTUnwrap($0.audio))) }
        XCTAssertEqual(heard, [-32_767, 0, 32_767, -32_767, 32_767, 0, 0, 0])

        // And they reach the Mac as they are: the slash of Base64 is not escaped on the way.
        let body = try YapRemoteMacAPI.streamChunkRequest(token: "t", body: chunks[0]).body
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains(#""audioBase64":"AYAAAP9/""#))
        let received = try XCTUnwrap(try JSONDecoder().decode(YapComputeStreamChunkRequest.self, from: body).audio)
        XCTAssertEqual([UInt8](received), [0x01, 0x80, 0x00, 0x00, 0xFF, 0x7F])

        // Every case, through the chunker, a sample at a time and all at once.
        for (sample, bytes, _) in pcmCases {
            var single = YapAudioStreamChunker(sessionId: "s-pcm")
            XCTAssertEqual(single.append([sample]), [])
            XCTAssertEqual(single.finish()?.audio.map { [UInt8]($0) }, bytes, "\(sample)")
        }
        var whole = YapAudioStreamChunker(sessionId: "s-pcm")
        _ = whole.append(pcmCases.map(\.sample))
        XCTAssertEqual(whole.finish()?.audio.map { [UInt8]($0) }, pcmCases.flatMap(\.bytes))
    }

    func testSequenceNumbersOnlyGoUp() {
        var chunker = YapAudioStreamChunker(sessionId: "s", configuration: .init(chunkSeconds: 0.1))
        var seqs: [Int] = []
        for round in 0..<50 {
            seqs += chunker.append(audio(700 + round * 13)).map(\.seq)
        }
        if let rest = chunker.finish() { seqs.append(rest.seq) }
        XCTAssertFalse(seqs.isEmpty)
        XCTAssertEqual(seqs, Array(0..<seqs.count))
        XCTAssertEqual(chunker.nextSeq, seqs.count)
        XCTAssertEqual(chunker.append([]), [])
    }

    func testAPieceIsSpeechWhenAnyOfItWas() {
        var chunker = YapAudioStreamChunker(sessionId: "s")
        // A second of silence, then a second that is silence with a word in the middle.
        var chunks = chunker.append(audio(16_000), isSpeech: false)
        chunks += chunker.append(audio(6_000), isSpeech: false)
        chunks += chunker.append(audio(4_000), isSpeech: true)
        chunks += chunker.append(audio(6_000), isSpeech: false)
        // And silence again.
        chunks += chunker.append(audio(16_000), isSpeech: false)
        XCTAssertEqual(chunks.map(\.isSpeech), [false, true, false])
    }

    func testEverythingSaidIsKeptForThisIPhone() throws {
        var chunker = YapAudioStreamChunker(sessionId: "s-1")
        let samples = audio(16_000 * 7 + 3_210)

        // The Mac takes three pieces and then is gone, in the middle of a sentence.
        var sent: [YapComputeStreamChunkRequest] = []
        var offset = 0
        while offset < samples.count {
            let size = min(1_024, samples.count - offset)
            let chunks = chunker.append(Array(samples[offset..<(offset + size)]))
            if sent.count < 3 { sent += chunks }
            offset += size
        }
        XCTAssertGreaterThanOrEqual(sent.count, 3)

        // This iPhone has the dictation from its first sample, pieces sent or not.
        XCTAssertTrue(chunker.isFallbackComplete)
        XCTAssertEqual(chunker.droppedFallbackSampleCount, 0)
        XCTAssertEqual(chunker.fallbackSamples, samples)
        XCTAssertEqual(chunker.totalSampleCount, samples.count)
        XCTAssertEqual(chunker.fallbackSeconds, Double(samples.count) / 16_000, accuracy: 0.000_1)

        // And the two fit: with fallback allowed, the policy hands over to this iPhone.
        let decision = YapThinClientOffloadDecision(
            execution: .streamToMac(studioID),
            shouldSkipEagerLocalModelLoad: true,
            candidateMacIDs: [studioID],
            reason: .macReady
        )
        XCTAssertEqual(YapThinClientOffloadPolicy.afterFailure(of: decision, streamed: true).execution, .onDevice)
    }

    func testWhatIsKeptForThisIPhoneIsBounded() {
        // Two seconds are kept.
        var chunker = YapAudioStreamChunker(
            sessionId: "s",
            mode: .ambient,
            configuration: .init(chunkSeconds: 1, maxFallbackSeconds: 2)
        )
        let samples = audio(16_000 * 30)
        var offset = 0
        var pieces = 0
        while offset < samples.count {
            pieces += chunker.append(Array(samples[offset..<(offset + 1_600)])).count
            offset += 1_600
            XCTAssertLessThanOrEqual(chunker.fallbackSamples.count, 32_000)
        }
        // Everything was still sent.
        XCTAssertEqual(pieces, 30)
        // What is left is the latest two seconds, in order.
        XCTAssertEqual(chunker.fallbackSamples, Array(samples.suffix(32_000)))
        XCTAssertFalse(chunker.isFallbackComplete)
        XCTAssertEqual(chunker.droppedFallbackSampleCount, samples.count - 32_000)
        XCTAssertEqual(chunker.fallbackSeconds, 2)

        // A session that runs for hours keeps less than a dictation does.
        XCTAssertLessThan(
            YapAudioStreamChunker.Configuration.standard(for: .meeting).maxFallbackSeconds,
            YapAudioStreamChunker.Configuration.standard(for: .dictation).maxFallbackSeconds
        )

        // Keeping nothing is allowed too.
        var none = YapAudioStreamChunker(configuration: .init(maxFallbackSeconds: 0))
        _ = none.append(audio(1_000))
        XCTAssertEqual(none.fallbackSamples, [])
        XCTAssertFalse(none.isFallbackComplete)
    }

    // MARK: - What's New

    func testTheHistoryRunsFromBuild31BackToBuild1() throws {
        let entries = YapChangelog.entries
        // Builds 25 through 31 are 0.1.88; Builds 8 through 24 are 0.1.87.
        XCTAssertEqual(entries.map(\.version), ["0.1.88", "0.1.88", "0.1.88", "0.1.88", "0.1.88", "0.1.88", "0.1.88", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.87", "0.1.86", "0.1.85", "0.1.84", "0.1.83", "0.1.82", "0.1.81", "0.1.80"])
        XCTAssertEqual(entries.map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1])
        XCTAssertEqual(entries.first?.label, "0.1.88 (31)")
        XCTAssertEqual(YapChangelog.latest, entries.first)
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)

        // Newest first, by version and by day.
        XCTAssertEqual(YapChangelog.sorted(entries.shuffled()), entries)
        for (newer, older) in zip(entries, entries.dropFirst()) {
            XCTAssertGreaterThan(newer.marker, older.marker)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(newer.day), try XCTUnwrap(older.day))
        }

        for entry in entries {
            XCTAssertFalse(entry.headline.isEmpty, entry.label)
            XCTAssertFalse(entry.highlights.isEmpty, entry.label)
            XCTAssertNotNil(entry.day, entry.label)
            XCTAssertEqual(Set(entry.highlights.map(\.id)).count, entry.highlights.count, entry.label)
            for highlight in entry.highlights {
                XCTAssertFalse(highlight.title.isEmpty)
                XCTAssertTrue(highlight.detail.hasSuffix("."), highlight.title)
                XCTAssertFalse(highlight.category.symbolName.isEmpty)
            }
        }
        for category in YapChangelogCategory.allCases {
            XCTAssertFalse(category.title.isEmpty)
            XCTAssertFalse(category.symbolName.isEmpty)
        }
    }

    func testBuild16NamesWhatItBrought() throws {
        let build16 = try XCTUnwrap(YapChangelog.entries.first { $0.build == 16 })
        XCTAssertEqual(build16.label, "0.1.87 (16)")
        XCTAssertEqual(build16.date, "2026-12-23")
        XCTAssertEqual(build16.highlights.map(\.title), [
            "Hold-Space Canvas and Drag Animations",
            "Redesigned Mobile Ambient Mode",
            "Experimental Silent Lip-Reading",
            "Keyboard Polish and Memory Hardening"
        ])
        XCTAssertEqual(YapChangelog.current(version: "0.1.87", build: "16"), build16)
    }

    func testBuild15NamesWhatItBrought() throws {
        let build15 = try XCTUnwrap(YapChangelog.entries.first { $0.build == 15 })
        XCTAssertEqual(build15.label, "0.1.87 (15)")
        XCTAssertEqual(build15.date, "2026-12-22")
        XCTAssertEqual(build15.highlights.map(\.title), [
            "Full-Sentence Prediction",
            "Next Words Right After a Swipe",
            "Alternates on Every Letter",
            "Delete Swipe Sensitivity",
            "A Learning Indicator That Explains Itself"
        ])
        XCTAssertEqual(YapChangelog.current(version: "0.1.87", build: "15"), build15)
    }

    func testBuild12NamesWhatItBrought() throws {
        let build12 = try XCTUnwrap(YapChangelog.entries.first { $0.build == 12 })
        XCTAssertEqual(build12.label, "0.1.87 (12)")
        XCTAssertEqual(build12.date, "2026-12-21")
        XCTAssertEqual(build12.highlights.map(\.title), [
            "Meetings First and Hardware Recorder Deck",
            "Paired Mac Control From Ambient",
            "Glass Blank Keyboard and Dock Blending",
            "Seven Synthesized Sound Packs",
            "Faster, Cleaner Mac-Assisted Dictation"
        ])
        XCTAssertEqual(
            build12.highlights.map(\.category),
            [.meetings, .mac, .keyboard, .design, .compute]
        )
    }

    func testBuild11NamesWhatItBrought() throws {
        let build11 = try XCTUnwrap(YapChangelog.entries.first { $0.build == 11 })
        XCTAssertEqual(build11.label, "0.1.87 (11)")
        XCTAssertEqual(build11.date, "2026-12-21")
        XCTAssertEqual(build11.highlights.map(\.title), [
            "Hardware Decks in Three Styles",
            "Meeting Audio Kept by Default",
            "Camera Video, Rotary Lens Dial and Undo",
            "Yap Keyboard: Slide to Type, Glass and Themes",
            "Smoother Resume, Dynamic Island and Paired Devices"
        ])
        XCTAssertEqual(
            build11.highlights.map(\.category),
            [.design, .meetings, .capture, .keyboard, .app]
        )
        let audioDetail = try XCTUnwrap(build11.highlights.first { $0.title == "Meeting Audio Kept by Default" }).detail
        XCTAssertTrue(audioDetail.contains("Keep Meeting Audio"))
        XCTAssertTrue(audioDetail.contains("by default"))
    }

    func testBuild10NamesWhatItBrought() throws {
        let build10 = try XCTUnwrap(YapChangelog.entries.first { $0.build == 10 })
        XCTAssertEqual(build10.label, "0.1.87 (10)")
        XCTAssertEqual(build10.date, "2026-12-21")
        // What the four Build 10 branches brought, once they were put together.
        XCTAssertEqual(build10.highlights.map(\.title), [
            "Yap Keyboard at Full Width",
            "Speakers Told Apart on iPhone",
            "A Cover for Every Meeting",
            "A Meeting Page at Home on iPhone",
            "Dynamic Island, Inside Its Edges",
            "Today\u{2019}s Vibe on Clear and Tinted Home Screens"
        ])
        XCTAssertEqual(
            build10.highlights.map(\.category),
            [.keyboard, .meetings, .meetings, .design, .liveActivity, .vibes]
        )
        func detail(_ title: String) throws -> String {
            try XCTUnwrap(build10.highlights.first { $0.title == title }).detail
        }
        for word in ["no width", "Voice-Only", "Native Keyboard", "width of the screen"] {
            XCTAssertTrue(try detail("Yap Keyboard at Full Width").contains(word), word)
        }
        // The labels a turn is given, the pack by the name Settings has for it, and what
        // is used without it.
        for word in ["Speaker 1, Speaker 2", "on the device", "Speaker Separation", "pitch", "Rename"] {
            XCTAssertTrue(try detail("Speakers Told Apart on iPhone").contains(word), word)
        }
        XCTAssertEqual(YapModelComponent.speakers.displayName, "Speaker Separation")
        XCTAssertEqual([0, 1].map(YapSpeakerLabel.generated), ["Speaker 1", "Speaker 2"])
        for word in ["composed on this iPhone", "New Cover", "photo"] {
            XCTAssertTrue(try detail("A Cover for Every Meeting").contains(word), word)
        }
        // The three parts of the page, as its segmented control names them.
        for word in ["mood ribbon", "Brief", "Transcript", "Moments & Notes"] {
            XCTAssertTrue(try detail("A Meeting Page at Home on iPhone").contains(word), word)
        }
        for word in ["expanded Dynamic Island", "Quick Catch-Up", "buttons", "paired computer"] {
            XCTAssertTrue(try detail("Dynamic Island, Inside Its Edges").contains(word), word)
        }
        for word in ["Today\u{2019}s Vibe", "clear or tinted Home Screen", "white square"] {
            XCTAssertTrue(try detail("Today\u{2019}s Vibe on Clear and Tinted Home Screens").contains(word), word)
        }
    }

    func testBuild9NamesWhatItBrought() throws {
        let build9 = try XCTUnwrap(YapChangelog.entries.first { $0.build == 9 })
        XCTAssertEqual(build9.label, "0.1.87 (9)")
        // What the two Build 9 branches brought, once they were put together.
        XCTAssertEqual(build9.highlights.map(\.title), [
            "Meetings and Ambient, Redesigned",
            "A New Tab Bar",
            "Live Meeting Workspace",
            "Yap Keyboard Stays Put",
            "Voice-Only and Native Keyboard",
            "Camera on the Lock Screen",
            "Cleaner Shortcut and Control Names"
        ])
        XCTAssertEqual(
            build9.highlights.map(\.category),
            [.design, .app, .meetings, .keyboard, .keyboard, .capture, .shortcuts]
        )
        func detail(_ title: String) throws -> String {
            try XCTUnwrap(build9.highlights.first { $0.title == title }).detail
        }
        for word in ["sleeve", "mood ribbon", "time rail", "day scrubber", "Catch-Up"] {
            XCTAssertTrue(try detail("Meetings and Ambient, Redesigned").contains(word), word)
        }
        XCTAssertTrue(try detail("A New Tab Bar").hasPrefix("Ambient, Meetings, Vibes and Settings."))
        XCTAssertTrue(try detail("A New Tab Bar").contains("Meetings and Dictation"))
        XCTAssertTrue(try detail("Yap Keyboard Stays Put").contains("bounces back"))
        for word in ["Voice-Only", "default", "Native Keyboard (Beta)", "hold-to-talk", "Live Keyboard", "Preview"] {
            XCTAssertTrue(try detail("Voice-Only and Native Keyboard").contains(word), word)
        }
        XCTAssertTrue(try detail("Camera on the Lock Screen").contains("Settings \u{2192} Camera \u{2192} Camera Control"))
        // The names the system shows, as the controls and shortcuts have them.
        for name in ["Dictate", "Record Meeting", "Ambient", "Snap Whiteboard"] {
            XCTAssertTrue(try detail("Cleaner Shortcut and Control Names").contains(name), name)
        }
    }

    func testBuild8NamesWhatItBrought() throws {
        let build8 = try XCTUnwrap(YapChangelog.entries.first { $0.build == 8 })
        // Everything the four Build 8 branches brought, once they were put together.
        XCTAssertEqual(build8.highlights.map(\.title), [
            "Native ABC Keyboard",
            "Keyboard Settings",
            "Ambient First",
            "Seven Widgets",
            "Ambient and Meeting Shortcuts",
            "Your Mac\u{2019}s Sessions, Live",
            "Catch-Up From Your Mac",
            "Streaming to Your Mac",
            "What\u{2019}s New"
        ])
        XCTAssertEqual(
            build8.highlights.map(\.category),
            [.keyboard, .keyboard, .design, .app, .shortcuts, .liveActivity, .mac, .compute, .app]
        )
        let shortcuts = try XCTUnwrap(build8.highlights.first { $0.category == .shortcuts })
        XCTAssertTrue(shortcuts.detail.contains("Lock Screen"))
        XCTAssertTrue(shortcuts.detail.contains("Yap Ambient"))
        // Every widget is named, by the name the gallery has for it.
        let widgets = try XCTUnwrap(build8.highlights.first { $0.title == "Seven Widgets" })
        for name in ["Launchpad", "Quick Catch-Up", "Recent Dictations", "Today\u{2019}s Vibe", "Voice Rhythm", "Visual Notes", "Compute & Sync"] {
            XCTAssertTrue(widgets.detail.contains(name), name)
        }
    }

    func testChangelogDaysAreRealDays() {
        let entry = YapChangelogEntry(version: "1.0", build: 1, date: "2026-12-20", headline: "", highlights: [])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let day = entry.day.map { calendar.dateComponents([.year, .month, .day], from: $0) }
        XCTAssertEqual(day, DateComponents(year: 2026, month: 12, day: 20))

        for bad in ["", "December 20", "2026-12", "2026-02-31", "2026-13-01"] {
            var broken = entry
            broken.date = bad
            XCTAssertNil(broken.day, bad)
        }
    }

    func testVersionsArePutInOrderByNumber() throws {
        func version(_ label: String) throws -> YapChangelogVersion {
            try XCTUnwrap(YapChangelogVersion(label: label))
        }
        // By number, not by letter.
        XCTAssertLessThan(try version("0.1.9 (3)"), try version("0.1.10 (1)"))
        XCTAssertLessThan(try version("0.1.87 (8)"), try version("0.2 (1)"))
        XCTAssertLessThan(try version("0.1.87 (8)"), try version("0.1.87 (9)"))
        XCTAssertLessThan(try version("0.1.87 (9)"), try version("0.1.87 (10)"))
        XCTAssertLessThan(try version("0.1.87 (10)"), try version("0.1.87 (11)"))
        XCTAssertLessThan(try version("0.1.87 (11)"), try version("0.1.87 (12)"))
        XCTAssertEqual(try version("0.1.87 (8)"), try version("0.1.87.0 (8)"))
        XCTAssertEqual(try version("0.1.87 (8)").hashValue, try version("0.1.87.0 (8)").hashValue)

        XCTAssertEqual(try version(" 0.1.87 (8) ").label, "0.1.87 (8)")
        XCTAssertEqual(try version("0.1.87").label, "0.1.87")
        XCTAssertNil(try version("0.1.87").build)
        XCTAssertEqual(try version("0.1.87 (8) beta").build, 8)
        XCTAssertNil(YapChangelogVersion(label: "—"))
        XCTAssertNil(YapChangelogVersion(label: ""))

        // A version alone stands for every build of it.
        XCTAssertTrue(try version("0.1.87").matches(try version("0.1.87 (8)")))
        XCTAssertFalse(try version("0.1.87 (7)").matches(try version("0.1.87 (8)")))
        XCTAssertFalse(try version("0.1.86").matches(try version("0.1.87 (8)")))
    }

    func testTheRunningBuildIsFoundInTheHistory() {
        XCTAssertEqual(YapChangelog.current(version: "0.1.87", build: "12")?.label, "0.1.87 (12)")
        XCTAssertEqual(YapChangelog.current(version: "0.1.87", build: "11")?.label, "0.1.87 (11)")
        XCTAssertEqual(YapChangelog.current(version: "0.1.87", build: "10")?.label, "0.1.87 (10)")
        // Six builds share 0.1.87: each is found by its own number.
        XCTAssertEqual(YapChangelog.current(version: "0.1.87", build: "9")?.label, "0.1.87 (9)")
        XCTAssertEqual(YapChangelog.current(version: "0.1.87", build: "8")?.label, "0.1.87 (8)")
        XCTAssertEqual(YapChangelog.current(version: "0.1.84", build: "5")?.label, "0.1.84 (5)")
        XCTAssertEqual(YapChangelog.current(version: "0.1.86")?.label, "0.1.86 (7)")
        // The same version built again under a higher number is still that version, at
        // its newest.
        XCTAssertEqual(YapChangelog.current(version: "0.1.87", build: "14")?.label, "0.1.87 (14)")
        XCTAssertEqual(YapChangelog.current(version: "0.1.87")?.label, "0.1.87 (24)")
        // A build the history does not have, and one that cannot be read, have no entry.
        XCTAssertNil(YapChangelog.current(version: "0.1.99", build: "20"))
        XCTAssertNil(YapChangelog.current(version: "—", build: "—"))
        XCTAssertNil(YapChangelog.current(version: nil))

        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.85 (6)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10, 9, 8, 7])
        XCTAssertEqual(YapChangelog.entries(newerThan: nil).count, 31)
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (8)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10, 9])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (9)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (10)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (11)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (12)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (13)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (15)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (16)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (17)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (18)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (20)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (21)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (22)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (23)")).map(\.build), [31, 30, 29, 28, 27, 26, 25, 24])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.87 (24)")).map(\.build), [31, 30, 29, 28, 27, 26, 25])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.88 (25)")).map(\.build), [31, 30, 29, 28, 27, 26])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.88 (26)")).map(\.build), [31, 30, 29, 28, 27])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.88 (27)")).map(\.build), [31, 30, 29, 28])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.88 (28)")).map(\.build), [31, 30, 29])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.88 (29)")).map(\.build), [31, 30])
        XCTAssertEqual(YapChangelog.entries(newerThan: YapChangelogVersion(label: "0.1.88 (30)")).map(\.build), [31])
    }

    func testSearchFiltersBuildsAndTheirChanges() throws {
        XCTAssertEqual(YapChangelog.search(""), YapChangelog.entries)
        XCTAssertEqual(YapChangelog.search("   "), YapChangelog.entries)

        // A word from one change: its build, with that change only.
        let streaming = YapChangelog.search("streaming")
        XCTAssertEqual(streaming.map(\.label), ["0.1.87 (8)"])
        XCTAssertEqual(streaming.first?.highlights.map(\.title), ["Streaming to Your Mac"])

        // A version or a build: that build with everything in it.
        let build7 = try XCTUnwrap(YapChangelog.entries.first { $0.build == 7 })
        XCTAssertEqual(YapChangelog.search("0.1.86"), [build7])
        XCTAssertEqual(YapChangelog.search("build 7"), [build7])
        XCTAssertEqual(YapChangelog.search("0.1.86 (7)"), [build7])
        XCTAssertEqual(YapChangelog.search("v0.1.86"), [build7])
        XCTAssertEqual(YapChangelog.search("0.1.8").count, 31)
        // Seventeen builds of one version: the version finds them all, a build its own.
        XCTAssertEqual(YapChangelog.search("0.1.87").map(\.build), [24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10, 9, 8])
        XCTAssertEqual(YapChangelog.search("build 9").map(\.label), ["0.1.87 (9)"])
        XCTAssertEqual(YapChangelog.search("0.1.87 (9)").map(\.build), [9])
        // "build 1" is build 1 and not build 10, 11, 12, 13, 14 or 15.
        XCTAssertEqual(YapChangelog.search("build 14").map(\.build), [14])
        XCTAssertEqual(YapChangelog.search("build 13").map(\.build), [13])
        XCTAssertEqual(YapChangelog.search("build 12").map(\.label), ["0.1.87 (12)"])
        XCTAssertEqual(YapChangelog.search("build 11").map(\.label), ["0.1.87 (11)"])
        XCTAssertEqual(YapChangelog.search("build 10").map(\.label), ["0.1.87 (10)"])
        XCTAssertEqual(YapChangelog.search("build 1").map(\.build), [1])
        XCTAssertEqual(YapChangelog.search("0.1.87 (12)").map(\.build), [12])
        XCTAssertEqual(YapChangelog.search("0.1.87 (11)").map(\.build), [11])
        XCTAssertEqual(YapChangelog.search("0.1.87 (10)").map(\.build), [10])
        XCTAssertEqual(YapChangelog.search("tinted").first?.highlights.map(\.title), ["Today\u{2019}s Vibe on Clear and Tinted Home Screens"])
        XCTAssertEqual(YapChangelog.search("speaker separation").map(\.build), [10])
        XCTAssertEqual(YapChangelog.search("lock screen camera").first?.highlights.map(\.title), ["Camera on the Lock Screen"])
        // A version beside a word: that build, with the change that has the word.
        XCTAssertEqual(YapChangelog.search("0.1.86 photos").first?.highlights.map(\.title), ["Photos"])
        XCTAssertEqual(YapChangelog.search("0.1.86 photos").count, 1)
        // Words only its headline has: the build, whole.
        XCTAssertEqual(YapChangelog.search("comes to iphone").map(\.build), [1])
        XCTAssertEqual(YapChangelog.search("comes to iphone").first?.highlights.count, 4)

        // Any case, any accents, any order, every word.
        XCTAssertEqual(YapChangelog.search("STREAMING"), streaming)
        XCTAssertEqual(YapChangelog.search("strëaming"), streaming)
        let paste = YapChangelog.search("paste mac")
        XCTAssertEqual(paste.map(\.build), [7, 6, 2])
        XCTAssertEqual(paste.first?.highlights.map(\.title), ["Several Macs"])
        XCTAssertEqual(paste.last?.highlights.map(\.title), ["Mac Sync and Auto-Paste"])
        XCTAssertEqual(YapChangelog.search("paste zebra"), [])

        // The name of a kind of change.
        XCTAssertTrue(YapChangelog.search("privacy").contains { $0.highlights.contains { $0.category == .privacy } })
        // Either apostrophe.
        XCTAssertEqual(YapChangelog.search("what's new").first?.label, "0.1.87 (8)")
        XCTAssertEqual(YapChangelog.search("what\u{2019}s new").first?.label, "0.1.87 (8)")

        // Several builds, each with only what matches, still newest first.
        let vibes = YapChangelog.search("vibes")
        XCTAssertGreaterThan(vibes.count, 1)
        XCTAssertEqual(vibes, YapChangelog.sorted(vibes))
        XCTAssertTrue(vibes.allSatisfy { !$0.highlights.isEmpty })

        XCTAssertEqual(YapChangelog.search("zzzz"), [])
        XCTAssertEqual(YapChangelog.search("vibes", in: []), [])
    }

    func testEverythingIsUnreadUntilWhatsNewIsOpened() {
        let (defaults, cleanUp) = makeDefaults()
        defer { cleanUp() }
        let tracker = YapChangelogTracker(defaults: defaults)

        XCTAssertEqual(YapChangelogTracker.lastSeenKey, "yap.lastSeenChangelogVersion")
        XCTAssertNil(tracker.lastSeenChangelogVersion)
        XCTAssertTrue(tracker.hasUnread(runningVersion: "0.1.87", build: "14"))
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "14").count, 14)

        tracker.markSeen(runningVersion: "0.1.87", build: "14")
        XCTAssertEqual(tracker.lastSeenChangelogVersion, "0.1.87 (14)")
        XCTAssertEqual(defaults.string(forKey: "yap.lastSeenChangelogVersion"), "0.1.87 (14)")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "14"))
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "14"), [])

        // It is kept: another tracker on the same defaults reads the same.
        XCTAssertFalse(YapChangelogTracker(defaults: defaults).hasUnread(runningVersion: "0.1.87", build: "14"))

        tracker.reset()
        XCTAssertNil(tracker.lastSeenChangelogVersion)
        XCTAssertTrue(tracker.hasUnread(runningVersion: "0.1.87", build: "14"))
    }

    func testANewBuildIsUnreadUntilItIsOpened() {
        let (defaults, cleanUp) = makeDefaults()
        defer { cleanUp() }
        let tracker = YapChangelogTracker(defaults: defaults)

        // Build 7 was read.
        tracker.markSeen(runningVersion: "0.1.86", build: "7")
        XCTAssertEqual(tracker.lastSeenChangelogVersion, "0.1.86 (7)")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.86", build: "7"))

        // Build 8 is installed: its entry, and only its entry, is unread.
        XCTAssertTrue(tracker.hasUnread(runningVersion: "0.1.87", build: "8"))
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "8").map(\.label), ["0.1.87 (8)"])

        tracker.markSeen(runningVersion: "0.1.87", build: "8")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "8"))

        // Build 9 is the same version under a higher number: its entry alone is unread.
        XCTAssertTrue(tracker.hasUnread(runningVersion: "0.1.87", build: "9"))
        // Build 10's entry is in the history too, and build 9 does not announce it.
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "9").map(\.label), ["0.1.87 (9)"])
        tracker.markSeen(runningVersion: "0.1.87", build: "9")
        XCTAssertEqual(tracker.lastSeenChangelogVersion, "0.1.87 (9)")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "9"))

        // Build 10, the third of this version: 10 comes after 9, and its entry alone is unread.
        XCTAssertTrue(tracker.hasUnread(runningVersion: "0.1.87", build: "10"))
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "10").map(\.label), ["0.1.87 (10)"])
        tracker.markSeen(runningVersion: "0.1.87", build: "10")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "10"))

        // Build 11, the fourth of this version: 11 comes after 10, and its entry alone is unread.
        XCTAssertTrue(tracker.hasUnread(runningVersion: "0.1.87", build: "11"))
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "11").map(\.label), ["0.1.87 (11)"])
        tracker.markSeen(runningVersion: "0.1.87", build: "11")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "11"))

        // Build 12, the fifth of this version: 12 comes after 11, and its entry alone is unread.
        XCTAssertTrue(tracker.hasUnread(runningVersion: "0.1.87", build: "12"))
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "12").map(\.label), ["0.1.87 (12)"])
        tracker.markSeen(runningVersion: "0.1.87", build: "12")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "12"))

        // Build 13 adds only its own unread entry; older installed builds do not announce it.
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "12"), [])
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "13").map(\.build), [13])
        tracker.markSeen(runningVersion: "0.1.87", build: "13")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "13"))

        // Build 14 adds only its own unread entry; build 13 does not announce it.
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "13"), [])
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "14").map(\.build), [14])
        tracker.markSeen(runningVersion: "0.1.87", build: "14")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "14"))

        // Build 15 adds only its own unread entry; build 14 does not announce it.
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "14"), [])
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "15").map(\.build), [15])
        tracker.markSeen(runningVersion: "0.1.87", build: "15")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "15"))

        // Build 16 adds only its own unread entry; build 15 does not announce it.
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "15"), [])
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "16").map(\.build), [16])
        tracker.markSeen(runningVersion: "0.1.87", build: "16")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "16"))

        // Build 17 adds only its own unread entry; build 16 does not announce it.
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "16"), [])
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "17").map(\.build), [17])
        tracker.markSeen(runningVersion: "0.1.87", build: "17")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "17"))

        // Build 18 adds only its own unread entry; build 17 does not announce it.
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "17"), [])
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "18").map(\.build), [18])
        tracker.markSeen(runningVersion: "0.1.87", build: "18")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "18"))

        // Build 19 adds only its own unread entry; build 18 does not announce it.
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "18"), [])
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87", build: "19").map(\.build), [19])
        tracker.markSeen(runningVersion: "0.1.87", build: "19")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.87", build: "19"))

        // Back on build 7: nothing to read, and the mark does not move back.
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.86", build: "7"))
        tracker.markSeen(runningVersion: "0.1.86", build: "7")
        XCTAssertEqual(tracker.lastSeenChangelogVersion, "0.1.87 (19)")
    }

    func testAnOlderBuildNeverAnnouncesANewerOne() {
        let (defaults, cleanUp) = makeDefaults()
        defer { cleanUp() }
        let tracker = YapChangelogTracker(defaults: defaults)

        // Running build 5 with nothing read: builds 1 to 5, not 6 to 19.
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.84", build: "5").map(\.build), [5, 4, 3, 2, 1])
        tracker.markSeen(runningVersion: "0.1.84", build: "5")
        XCTAssertEqual(tracker.lastSeenChangelogVersion, "0.1.84 (5)")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.84", build: "5"))

        // A build after the last entry has read everything once the newest entry is read.
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.100", build: "31").map(\.build), [31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6])
        tracker.markSeen(runningVersion: "0.1.100", build: "31")
        XCTAssertEqual(tracker.lastSeenChangelogVersion, "0.1.88 (31)")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "0.1.100", build: "31"))
    }

    func testTheTrackerCopesWithWhatItCannotRead() {
        let (defaults, cleanUp) = makeDefaults()
        defer { cleanUp() }
        let tracker = YapChangelogTracker(defaults: defaults)

        // Something else wrote under the key: taken as nothing read.
        defaults.set("latest", forKey: YapChangelogTracker.lastSeenKey)
        XCTAssertNil(tracker.lastSeenChangelogVersion)
        XCTAssertTrue(tracker.hasUnread(runningVersion: "0.1.87", build: "8"))

        // A running version that cannot be read is taken to be the newest there is.
        tracker.markSeen(runningVersion: nil)
        XCTAssertEqual(tracker.lastSeenChangelogVersion, "0.1.88 (31)")
        XCTAssertFalse(tracker.hasUnread(runningVersion: "—", build: "—"))

        // A version without its build stands for every build of it.
        tracker.reset()
        tracker.markSeen(runningVersion: "0.1.86")
        XCTAssertEqual(tracker.lastSeenChangelogVersion, "0.1.86 (7)")
        XCTAssertEqual(tracker.unreadEntries(runningVersion: "0.1.87").map(\.build), [24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10, 9, 8])

        // A history of nothing has nothing unread.
        let empty = YapChangelogTracker(defaults: defaults, entries: [])
        empty.reset()
        XCTAssertFalse(empty.hasUnread(runningVersion: "0.1.87", build: "8"))
        empty.markSeen(runningVersion: "0.1.87", build: "8")
        XCTAssertNil(empty.lastSeenChangelogVersion)
    }
}
