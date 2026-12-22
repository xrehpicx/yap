import XCTest
@testable import YapCore

final class YapSeamlessMagicTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let open = YapSessionMigrationAuthorization(isPairedPeer: true, privacy: .unlocked)

    // MARK: - Fixtures

    private func position(_ id: String = "s1", elapsed: Double = 100) -> YapLiveSessionPosition {
        YapLiveSessionPosition(
            sessionID: id, mode: .meeting, elapsedSeconds: elapsed, lastUtteranceEndOffset: elapsed - 2, sequenceCursor: 7
        )
    }

    private func token(from engine: inout YapSessionMigrationEngine, elapsed: Double = 100, at date: Date? = nil) throws -> YapLiveSessionMigrationToken {
        try engine.issue(position(elapsed: elapsed), trigger: .manualTransfer, authorization: open, now: date ?? t0).get()
    }

    private func turn(_ id: String, _ start: Double, _ end: Double, _ text: String, sequence: Int = 0) -> YapMigratedTurn {
        YapMigratedTurn(id: id, sequence: sequence, start: start, end: end, text: text)
    }

    private func refusal<T>(_ result: Result<T, YapSessionMigrationRefusal>) -> YapSessionMigrationRefusal? {
        if case .failure(let refusal) = result { return refusal }
        return nil
    }

    // MARK: - Wire format (the same JSON is read by SeamlessMagicTests in native)

    static let tokenJSON = #"{"elapsedSeconds":100.5,"expiresAt":1800000045,"issuedAt":1800000000,"lastUtteranceEndOffset":98,"mode":"ambient","originDeviceID":"mac","sequenceCursor":7,"sessionID":"s1","tokenID":"t1","trigger":"macLidClosing"}"#
    static let receiptJSON = #"{"continuationOffset":102.5,"destinationDeviceID":"phone","sessionID":"s1","tokenID":"t1"}"#
    static let whisperJSON = #"{"direction":"macToAirPods","issuedAt":1800000000,"message":"Tea is ready","preferredEngine":"caramel","priority":"gentle","ttlSeconds":20,"whisperID":"w1"}"#
    static let roomJSON = #"{"clockOffsetMs":250.5,"farFieldPhoneDeviceID":"phone","primaryMacDeviceID":"mac","roomSessionID":"r1","rttMs":8,"sampleRate":16000}"#
    static let jobJSON = #"{"dayKey":"2026-12-21","dependsOn":["voiceIsolation|a|c1"],"id":"fullDiarization|a|c1","inputChecksum":"c1","priority":1,"recordingIDs":["a"],"task":"fullDiarization"}"#

    private func assertRoundTrip<T: Codable & Equatable>(_ json: String, as type: T.Type, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        let value = try JSONDecoder().decode(type, from: Data(json.utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        XCTAssertEqual(String(decoding: try encoder.encode(value), as: UTF8.self), json, file: file, line: line)
        return value
    }

    func testWireFormatMatchesTheMac() throws {
        XCTAssertTrue(try assertRoundTrip(Self.tokenJSON, as: YapLiveSessionMigrationToken.self).isWellFormed)
        _ = try assertRoundTrip(Self.receiptJSON, as: YapSessionMigrationReceipt.self)
        _ = try assertRoundTrip(Self.whisperJSON, as: YapIntercomWhisper.self)
        XCTAssertTrue(try assertRoundTrip(Self.roomJSON, as: YapDualMicRoomSession.self).isWellFormed)
        XCTAssertTrue(try assertRoundTrip(Self.jobJSON, as: YapMasteringJob.self).isWellFormed)
        XCTAssertEqual(YapOvernightMasteringPlanner.dayChecksum(["a": "c1", "b": "c2"]), "2425e1a3f6edbfdf")
    }

    // MARK: - Handoff

    func testHandoffContinuesTheSameSession() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac"), phone = YapSessionMigrationEngine(deviceID: "phone")
        let token = try token(from: &mac)
        XCTAssertEqual(token.expiresAt - token.issuedAt, 45)
        XCTAssertEqual(mac.originState(sessionID: "s1", elapsedSeconds: 101, now: t0 + 1), .awaitingDestination)

        let continuation = try phone.accept(token, liveSessionID: nil, authorization: open, now: t0 + 3).get()
        XCTAssertEqual(continuation.sessionID, "s1")
        XCTAssertEqual(continuation.continuationOffset, 103)
        XCTAssertEqual(continuation.nextSequence, 7)

        XCTAssertEqual(mac.confirm(continuation.receipt), .release(stopOffset: 107))
        XCTAssertEqual(mac.confirm(continuation.receipt), .release(stopOffset: 107))
        XCTAssertEqual(mac.originState(sessionID: "s1", elapsedSeconds: 105, now: t0 + 5), .overlapping(untilOffset: 107))
        XCTAssertEqual(mac.originState(sessionID: "s1", elapsedSeconds: 107, now: t0 + 7), .released)
    }

    func testHandoffWorksBackTheOtherWay() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac"), phone = YapSessionMigrationEngine(deviceID: "phone")
        let out = try token(from: &mac)
        _ = mac.confirm(try phone.accept(out, liveSessionID: nil, authorization: open, now: t0 + 1).get().receipt)
        let back = try token(from: &phone, elapsed: 200, at: t0 + 100)
        let continuation = try mac.accept(back, liveSessionID: nil, authorization: open, now: t0 + 101).get()
        XCTAssertEqual(continuation.sessionID, "s1")
        XCTAssertEqual(mac.originState(sessionID: "s1", elapsedSeconds: 201, now: t0 + 101), .notMigrating)
        // The first token is of no use any more, on either device.
        XCTAssertEqual(refusal(phone.accept(out, liveSessionID: nil, authorization: open, now: t0 + 2)), .alreadyConsumed)
        XCTAssertNoThrow(try token(from: &mac, elapsed: 300, at: t0 + 200))
    }

    func testTokenExpiresAfter45Seconds() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac"), phone = YapSessionMigrationEngine(deviceID: "phone")
        var token = try token(from: &mac)
        XCTAssertEqual(refusal(phone.accept(token, liveSessionID: nil, authorization: open, now: t0 + 45.1)), .expired)
        token.expiresAt = token.issuedAt + 3600
        XCTAssertEqual(refusal(phone.accept(token, liveSessionID: nil, authorization: open, now: t0 + 46)), .expired)
        XCTAssertEqual(refusal(phone.accept(token, liveSessionID: nil, authorization: open, now: t0 - 6)), .clockMismatch)
        // Measured against the origin's clock when the difference is known.
        XCTAssertNotNil(try? phone.accept(token, liveSessionID: nil, authorization: open, now: t0 + 75, clockOffsetSeconds: 30).get())
        XCTAssertEqual(mac.originState(sessionID: "s1", elapsedSeconds: 146, now: t0 + 46), .keepsRecording)
    }

    func testClockOffsetCannotBringAUsedTokenBack() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac"), phone = YapSessionMigrationEngine(deviceID: "phone")
        let used = try token(from: &mac)
        XCTAssertNotNil(try? phone.accept(used, liveSessionID: nil, authorization: open, now: t0).get())
        // Forward: a token for another session, "issued" 700 s on, to age the first one out.
        var forward = used
        forward.tokenID = "forward"
        forward.sessionID = "s2"
        forward.issuedAt += 700
        forward.expiresAt += 700
        XCTAssertEqual(refusal(phone.accept(forward, liveSessionID: nil, authorization: open, now: t0 + 1, clockOffsetSeconds: -699)), .clockMismatch)
        // Backward: the first one again.
        for offset in [0, 2, 30, 699.0] {
            XCTAssertEqual(refusal(phone.accept(used, liveSessionID: nil, authorization: open, now: t0 + 2, clockOffsetSeconds: offset)), .alreadyConsumed)
        }
    }

    func testClockOffsetIsBounded() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac")
        let token = try token(from: &mac)
        for (offset, expected) in [
            (30.1, YapSessionMigrationRefusal.clockMismatch), (-30.1, .clockMismatch), (1e300, .clockMismatch),
            (.nan, .malformed), (.infinity, .malformed), (-.infinity, .malformed),
        ] {
            var phone = YapSessionMigrationEngine(deviceID: "phone")
            // The time this offset would make the token good at, where there is one.
            let now = abs(offset) < 100 ? t0 + offset : t0
            XCTAssertEqual(refusal(phone.accept(token, liveSessionID: nil, authorization: open, now: now, clockOffsetSeconds: offset)), expected)
        }
        for offset in [30.0, -30] {
            var phone = YapSessionMigrationEngine(deviceID: "phone")
            XCTAssertNotNil(try? phone.accept(token, liveSessionID: nil, authorization: open, now: t0 + offset, clockOffsetSeconds: offset).get())
        }
    }

    func testUsedTokensAreForgottenByTheLocalClock() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac"), phone = YapSessionMigrationEngine(deviceID: "phone")
        let used = try token(from: &mac)
        _ = try phone.accept(used, liveSessionID: nil, authorization: open, now: t0 + 30, clockOffsetSeconds: 30).get()
        func other(_ id: String, issuedAt: Double) -> YapLiveSessionMigrationToken {
            var token = used
            token.tokenID = id
            token.sessionID = id
            token.issuedAt = used.issuedAt + issuedAt
            token.expiresAt = token.issuedAt + 45
            return token
        }
        // 580 s later here, though 640 s by the clocks the other device claims.
        _ = try phone.accept(other("s2", issuedAt: 640), liveSessionID: nil, authorization: open, now: t0 + 610, clockOffsetSeconds: -30).get()
        XCTAssertEqual(refusal(phone.accept(used, liveSessionID: nil, authorization: open, now: t0 + 30, clockOffsetSeconds: 30)), .alreadyConsumed)
        // 601 s later here: long since expired, and no longer kept.
        _ = try phone.accept(other("s3", issuedAt: 631), liveSessionID: nil, authorization: open, now: t0 + 631).get()
        XCTAssertNil(phone.receipt(forTokenID: used.tokenID))
        XCTAssertEqual(refusal(phone.accept(used, liveSessionID: nil, authorization: open, now: t0 + 631, clockOffsetSeconds: 30)), .expired)
    }

    func testTokenWorksOnceAlsoAfterARestart() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac"), phone = YapSessionMigrationEngine(deviceID: "phone")
        let token = try token(from: &mac)
        let receipt = try phone.accept(token, liveSessionID: nil, authorization: open, now: t0 + 1).get().receipt
        var restored = try JSONDecoder().decode(YapSessionMigrationEngine.self, from: JSONEncoder().encode(phone))
        XCTAssertEqual(refusal(restored.accept(token, liveSessionID: nil, authorization: open, now: t0 + 2)), .alreadyConsumed)
        XCTAssertEqual(restored, phone)
        XCTAssertEqual(restored.receipt(forTokenID: token.tokenID), receipt)
    }

    func testRefusedTokenIsNotUsedUp() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac"), phone = YapSessionMigrationEngine(deviceID: "phone")
        let token = try token(from: &mac)
        XCTAssertEqual(refusal(phone.accept(token, liveSessionID: "other", authorization: open, now: t0)), .sessionAlreadyLive)
        XCTAssertEqual(refusal(mac.accept(token, liveSessionID: nil, authorization: open, now: t0)), .sameDevice)
        XCTAssertNotNil(try? phone.accept(token, liveSessionID: nil, authorization: open, now: t0).get())
    }

    func testLocksAndUnpairedDevicesBlockHandoff() throws {
        let privacyLock = YapSeamlessPrivacyState(privacyLockEnabled: true, vaultLocked: false)
        let vault = YapSeamlessPrivacyState(privacyLockEnabled: false, vaultLocked: true)
        var mac = YapSessionMigrationEngine(deviceID: "mac"), phone = YapSessionMigrationEngine(deviceID: "phone")
        let token = try token(from: &mac)
        for lock in [privacyLock, vault, .locked] {
            var fresh = YapSessionMigrationEngine(deviceID: "mac")
            let blocked = YapSessionMigrationAuthorization(isPairedPeer: true, privacy: lock)
            XCTAssertEqual(refusal(fresh.issue(position(), trigger: .airPodsRouteSwitched, authorization: blocked, now: t0)), .privacyLocked)
            XCTAssertEqual(refusal(phone.accept(token, liveSessionID: nil, authorization: blocked, now: t0)), .privacyLocked)
        }
        let stranger = YapSessionMigrationAuthorization(isPairedPeer: false, privacy: .unlocked, userAuthenticated: true)
        XCTAssertEqual(refusal(phone.accept(token, liveSessionID: nil, authorization: stranger, now: t0)), .unpairedDevice)
        let unlockedByUser = YapSessionMigrationAuthorization(isPairedPeer: true, privacy: .locked, userAuthenticated: true)
        XCTAssertNotNil(try? phone.accept(token, liveSessionID: nil, authorization: unlockedByUser, now: t0).get())
    }

    func testSeveralTriggersMakeOneToken() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac")
        let first = try mac.issue(position(), trigger: .airPodsRouteSwitched, authorization: open, now: t0).get()
        let second = try mac.issue(position(elapsed: 102), trigger: .macLidClosing, authorization: open, now: t0 + 2).get()
        XCTAssertEqual(first, second)
    }

    func testReceiptForATokenThatRanOutStillCounts() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac"), phone = YapSessionMigrationEngine(deviceID: "phone")
        let first = try token(from: &mac)
        let receipt = try phone.accept(first, liveSessionID: nil, authorization: open, now: t0 + 44).get().receipt
        let second = try token(from: &mac, elapsed: 150, at: t0 + 50)
        XCTAssertNotEqual(first.tokenID, second.tokenID)
        XCTAssertEqual(mac.confirm(receipt), .release(stopOffset: 148))
    }

    func testOnlyOneDeviceGetsTheSession() throws {
        var mac = YapSessionMigrationEngine(deviceID: "mac"), phone = YapSessionMigrationEngine(deviceID: "phone")
        var tablet = YapSessionMigrationEngine(deviceID: "tablet")
        let token = try token(from: &mac)
        _ = mac.confirm(try phone.accept(token, liveSessionID: nil, authorization: open, now: t0 + 1).get().receipt)
        let late = try tablet.accept(token, liveSessionID: nil, authorization: open, now: t0 + 2).get().receipt
        XCTAssertEqual(mac.confirm(late), .claimedByAnotherDevice)
        var forged = late
        forged.tokenID = "nope"
        XCTAssertEqual(mac.confirm(forged), .unknownToken)
    }

    func testMalformedTokensAreRefused() throws {
        var phone = YapSessionMigrationEngine(deviceID: "phone")
        var mac = YapSessionMigrationEngine(deviceID: "mac")
        let good = try token(from: &mac)
        let edits: [(inout YapLiveSessionMigrationToken) -> Void] = [
            { $0.sessionID = "" }, { $0.tokenID = "a\nb" }, { $0.elapsedSeconds = .nan }, { $0.elapsedSeconds = -1 },
            { $0.sequenceCursor = -1 }, { $0.sequenceCursor = .max }, { $0.lastUtteranceEndOffset = 500 }, { $0.expiresAt = $0.issuedAt },
        ]
        for edit in edits {
            var bad = good
            edit(&bad)
            XCTAssertEqual(refusal(phone.accept(bad, liveSessionID: nil, authorization: open, now: t0)), .malformed)
        }
    }

    // MARK: - Stitching

    private func stitch(_ origin: [YapMigratedTurn], _ added: [YapMigratedTurn], at offset: Double = 100, through: Double = 104) throws -> YapMigratedSession {
        try XCTUnwrap(YapSessionMigrationEngine.stitch(
            YapMigratedSession(sessionID: "s1", turns: origin, capturedThrough: through),
            with: YapSessionContinuationRecording(sessionID: "s1", continuationOffset: offset, turns: added, capturedThrough: 130)
        ))
    }

    func testStitchMakesOneTurnOfWhatBothHeard() throws {
        let origin = [turn("a", 90, 95, "Good morning everyone", sequence: 5), turn("b", 98, 104, "let us look at the budget for next", sequence: 6)]
        let added = [turn("x", 100, 107, "At the budget, for next year please"), turn("y", 110, 112, "Sounds good")]
        let result = try stitch(origin, added)
        XCTAssertEqual(result.sessionID, "s1")
        XCTAssertEqual(result.turns.map(\.id), ["a", "b", "y"])
        XCTAssertEqual(result.turns[1].text, "let us look at the budget for next year please")
        XCTAssertEqual(result.turns[1].end, 107)
        XCTAssertEqual(result.turns.map(\.sequence), [5, 6, 7])
        XCTAssertEqual(result.gapSeconds, 0)

        let again = try XCTUnwrap(YapSessionMigrationEngine.stitch(result, with: YapSessionContinuationRecording(
            sessionID: "s1", continuationOffset: 100, turns: added, capturedThrough: 130
        )))
        XCTAssertEqual(again, result)
    }

    func testStitchKeepsDifferentSpeechApart() throws {
        let crossTalk = try stitch(
            [turn("a", 99, 103, "I think we should ship it on Friday")],
            [turn("x", 100, 103, "no wait, the tests are still red")]
        )
        XCTAssertEqual(crossTalk.turns.count, 2)
        // The same words after the overlap were said twice.
        let repeated = try stitch([turn("a", 99, 103.9, "sounds good to me")], [turn("x", 105, 107, "sounds good to me")])
        XCTAssertEqual(repeated.turns.count, 2)
    }

    func testStitchFoldsSeveralTurnsIntoOne() throws {
        let result = try stitch(
            [turn("a", 100, 101.8, "first we eat"), turn("b", 102, 104, "then we walk")],
            [turn("x", 100, 104, "first we eat then we walk")]
        )
        XCTAssertEqual(result.turns.map(\.text), ["first we eat then we walk"])
        XCTAssertEqual(result.turns.count, 1)
    }

    func testStitchHandlesTextWithoutSpaces() throws {
        let result = try stitch([turn("a", 100, 103, "今天天气很")], [turn("x", 100, 104, "今天天气很好")])
        XCTAssertEqual(result.turns.map(\.text), ["今天天气很好"])
    }

    func testStitchLeavesTurnsFromOutsideTheOverlapAlone() throws {
        let words = "sounds good to me"
        // Begins a minute before the handoff, and ends within the overlap.
        let early = try stitch([turn("a", 40, 103, words)], [turn("x", 40, 103, words)])
        XCTAssertEqual(early.turns.map(\.id), ["a", "x"])
        XCTAssertEqual(early.absorbedTurnIDs, [])
        // Over before the handoff.
        XCTAssertEqual(try stitch([turn("a", 40, 101, words)], [turn("x", 40, 42, words)]).turns.count, 2)
        // The edges: 0.35 s is how far the two devices may disagree.
        for (start, count) in [(99.6, 2), (99.7, 1), (100, 1), (103.9, 1), (104, 2)] {
            let result = try stitch([turn("a", start, 106, words)], [turn("x", start, 106, words)], through: 106)
            XCTAssertEqual(result.turns.count, count, "from \(start)")
        }
        // The origin's turn may begin long before.
        XCTAssertEqual(try stitch([turn("a", 40, 104, words)], [turn("x", 100, 104, words)]).turns.count, 1)
    }

    func testStitchRefusesTimesThatMakeNoSense() {
        func stitched(offset: Double = 100, through: Double = 130, originThrough: Double = 104, originTurn: Double = 99, turnStart: Double = 100, turnEnd: Double = 103) -> YapMigratedSession? {
            var origin = turn("a", 99, 103, "one two"), added = turn("x", 100, 103, "one two")
            // Set one by one, as decoding does: `init` would put the end after the start.
            origin.start = originTurn
            added.start = turnStart
            added.end = turnEnd
            return YapSessionMigrationEngine.stitch(
                YapMigratedSession(sessionID: "s1", turns: [origin], capturedThrough: originThrough),
                with: YapSessionContinuationRecording(sessionID: "s1", continuationOffset: offset, turns: [added], capturedThrough: through)
            )
        }
        XCTAssertNotNil(stitched())
        XCTAssertNil(stitched(offset: -1))
        for bad in [Double.nan, .infinity, -.infinity, 1e300] {
            XCTAssertNil(stitched(offset: bad))
            XCTAssertNil(stitched(through: bad))
            XCTAssertNil(stitched(originThrough: bad))
            XCTAssertNil(stitched(originTurn: bad))
            XCTAssertNil(stitched(turnStart: bad))
            XCTAssertNil(stitched(turnEnd: bad))
        }
    }

    /// Decoded, as a turn from the other device is: `init` would put the end after the start.
    private func decodedTurn(_ id: String, start: Double, end: Double, sequence: Int = 0) throws -> YapMigratedTurn {
        let json = #"{"id":"\#(id)","sequence":\#(sequence),"start":\#(start),"end":\#(end),"text":"one two"}"#
        return try JSONDecoder().decode(YapMigratedTurn.self, from: Data(json.utf8))
    }

    private func stitchedDecoded(_ origin: [YapMigratedTurn], _ added: [YapMigratedTurn]) -> YapMigratedSession? {
        YapSessionMigrationEngine.stitch(
            YapMigratedSession(sessionID: "s1", turns: origin, capturedThrough: 104),
            with: YapSessionContinuationRecording(sessionID: "s1", continuationOffset: 100, turns: added, capturedThrough: 130)
        )
    }

    func testStitchRefusesNegativeAndBackwardTurns() throws {
        let good = try decodedTurn("a", start: 0, end: 0)
        XCTAssertNotNil(stitchedDecoded([good], [try decodedTurn("x", start: 110, end: 110)]))
        for (start, end) in [(-1.0, 3.0), (-3, -1), (-0.001, 0), (5, -1), (103, 100), (110, 109.999)] {
            let bad = try decodedTurn("x", start: start, end: end)
            XCTAssertNil(stitchedDecoded([good], [bad]), "\(start) to \(end), from the destination")
            XCTAssertNil(stitchedDecoded([bad], [good]), "\(start) to \(end), from the origin")
        }
    }

    func testStitchRefusesNegativeSequences() throws {
        let good = try decodedTurn("a", start: 1, end: 2)
        for sequence in [-1, Int.min] {
            let bad = try decodedTurn("x", start: 110, end: 112, sequence: sequence)
            XCTAssertNil(stitchedDecoded([good], [bad]))
            XCTAssertNil(stitchedDecoded([bad], [good]))
        }
    }

    func testStitchDoesNotOverflowTheSequence() throws {
        let good = try decodedTurn("a", start: 110, end: 112)
        for sequence in [Int.max, Int.max - 1, Int.max - 999_999] {
            let bad = try decodedTurn("x", start: 1, end: 2, sequence: sequence)
            XCTAssertNil(stitchedDecoded([bad], [good]))
            XCTAssertNil(stitchedDecoded([good], [bad]))
        }
        let highest = Int.max - 1_000_000
        let result = try XCTUnwrap(stitchedDecoded([try decodedTurn("x", start: 1, end: 2, sequence: highest - 1)], [good]))
        XCTAssertEqual(result.turns.map(\.sequence), [highest - 1, highest])
        // What comes out can go in again, so numbering past the limit is refused as well.
        XCTAssertEqual(stitchedDecoded(result.turns, [good])?.turns, result.turns)
        XCTAssertNil(stitchedDecoded([try decodedTurn("x", start: 1, end: 2, sequence: highest)], [good]))
    }

    func testStitchReportsAGapAndRefusesAnotherSession() throws {
        let result = try stitch([turn("a", 90, 95, "one two")], [turn("x", 101, 103, "three four")], through: 97)
        XCTAssertEqual(result.gapSeconds, 3)
        XCTAssertEqual(result.turns.count, 2)
        XCTAssertNil(YapSessionMigrationEngine.stitch(result, with: YapSessionContinuationRecording(
            sessionID: "s2", continuationOffset: 100, turns: [], capturedThrough: 130
        )))
    }

    func testTrimmingDropsWhatTheOriginRecordedTooLong() {
        let session = YapMigratedSession(
            sessionID: "s1", turns: [turn("a", 100, 105, "one"), turn("b", 104, 108, "two")], capturedThrough: 110
        ).trimmed(toStopOffset: 104)
        XCTAssertEqual(session.turns.map(\.id), ["a"])
        XCTAssertEqual(session.capturedThrough, 104)
    }

    // MARK: - Overnight mastering

    private let good = YapMasteringConditions(
        isPluggedIn: true, isOnWiFi: true, isPairedMacReachable: true, batteryLevel: 0.35, thermalStateNominal: true
    )

    private func recording(_ id: String, day: String = "2026-12-21", at start: Double = 0, checksum: String = "c", inProgress: Bool = false) -> YapMasteringRecording {
        YapMasteringRecording(id: id, dayKey: day, startedAt: start, durationSeconds: 60, audioChecksum: checksum, isInProgress: inProgress)
    }

    private func manifest(_ recordings: [YapMasteringRecording], _ ledger: YapMasteringLedger = .init()) -> YapMasteringManifest? {
        YapOvernightMasteringPlanner.manifest(recordings: recordings, ledger: ledger, originDeviceID: "phone", now: t0)
    }

    func testEligibilityNeedsEveryCondition() {
        XCTAssertTrue(YapOvernightMasteringPlanner.isEligible(good))
        let cases: [(YapMasteringBlocker, (inout YapMasteringConditions) -> Void)] = [
            (.notPluggedIn, { $0.isPluggedIn = false }), (.notOnWiFi, { $0.isOnWiFi = false }),
            (.macUnreachable, { $0.isPairedMacReachable = false }), (.batteryLow, { $0.batteryLevel = 0.349 }),
            (.batteryLow, { $0.batteryLevel = -1 }), (.batteryLow, { $0.batteryLevel = .nan }),
            (.tooWarm, { $0.thermalStateNominal = false }),
        ]
        for (blocker, edit) in cases {
            var conditions = good
            edit(&conditions)
            XCTAssertEqual(YapOvernightMasteringPlanner.blockers(conditions), [blocker])
        }
    }

    func testQuietHoursRunPastMidnight() {
        let night = YapMasteringQuietHours(startMinute: 22 * 60, endMinute: 6 * 60)
        XCTAssertTrue(night.contains(minuteOfDay: 23 * 60))
        XCTAssertTrue(night.contains(minuteOfDay: 0))
        XCTAssertFalse(night.contains(minuteOfDay: 6 * 60))
        XCTAssertFalse(night.contains(minuteOfDay: 12 * 60))
        XCTAssertTrue(YapMasteringQuietHours(startMinute: 60, endMinute: 60).contains(minuteOfDay: 700))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        // 08:00 UTC.
        XCTAssertEqual(YapOvernightMasteringPlanner.blockers(good, quietHours: night, now: t0, calendar: utc), [.outsideQuietHours])
    }

    func testManifestOrdersJobsAndTheirPrerequisites() throws {
        let manifest = try XCTUnwrap(manifest([
            recording("old", day: "2026-12-20"), recording("b", at: 2), recording("a", at: 1), recording("a", at: 1),
        ]))
        XCTAssertEqual(manifest.jobs.prefix(8).map(\.task), [
            .voiceIsolation, .voiceIsolation, .fullDiarization, .fullDiarization, .moodRibbon, .moodRibbon, .fluxDayCover, .mlxDailyDigest,
        ])
        XCTAssertEqual(manifest.jobs.count, 13)
        XCTAssertEqual(manifest.jobs.map(\.priority), Array(0..<13))
        XCTAssertEqual(manifest.jobs[0].recordingIDs, ["a"])
        XCTAssertEqual(manifest.jobs[6].recordingIDs, ["a", "b"])
        XCTAssertTrue(manifest.jobs.allSatisfy(\.isWellFormed))
        var seen = Set<String>()
        for job in manifest.jobs {
            XCTAssertTrue(seen.isSuperset(of: job.dependsOn))
            seen.insert(job.id)
        }
    }

    func testFinishedJobsDoNotRunAgain() throws {
        var ledger = YapMasteringLedger()
        let recordings = [recording("a")]
        let first = try XCTUnwrap(manifest(recordings))
        XCTAssertEqual(first.manifestID, manifest(recordings.reversed())?.manifestID)
        for job in first.jobs {
            let done = YapMasteringCompletion(jobID: job.id, inputChecksum: job.inputChecksum, outputChecksum: "o", completedAt: 1)
            XCTAssertEqual(ledger.record(done, for: job, receivedChecksum: "damaged"), .checksumMismatch)
            XCTAssertFalse(ledger.isCompleted(job.id))
            XCTAssertEqual(ledger.record(done, for: job, receivedChecksum: "o"), .recorded)
            XCTAssertEqual(ledger.record(done, for: job, receivedChecksum: "o"), .alreadyCompleted)
        }
        let restored = try JSONDecoder().decode(YapMasteringLedger.self, from: JSONEncoder().encode(ledger))
        XCTAssertNil(manifest(recordings, restored))
        XCTAssertEqual(manifest([recording("a", checksum: "cut")], restored)?.jobs.count, 5)
        // A new recording that day: its own three jobs, and the day's two again.
        XCTAssertEqual(manifest(recordings + [recording("b")], restored)?.jobs.count, 5)
        XCTAssertEqual(ledger.record(
            YapMasteringCompletion(jobID: "x", inputChecksum: "c", outputChecksum: "o", completedAt: 1), for: first.jobs[0], receivedChecksum: "o"
        ), .wrongInput)
    }

    func testADayStillUnderWayGetsNoCoverOrDigest() throws {
        let manifest = try XCTUnwrap(manifest([recording("a"), recording("b", inProgress: true)]))
        XCTAssertEqual(manifest.jobs.map(\.task), [.voiceIsolation, .fullDiarization, .moodRibbon])
    }

    func testSyncBackKeepsWhatTheUserWrote() {
        func mark(_ id: String, _ offset: Double, _ label: String, edited: Bool = false) -> YapMasteringMark {
            YapMasteringMark(id: id, offsetSeconds: offset, label: label, isUserEdited: edited)
        }
        let current = YapMasteredRecordingDetails(
            recordingID: "a", title: "Mine", isTitleUserEdited: true,
            marks: [mark("m1", 5, "Mine", edited: true), mark("m2", 9, "auto")], deletedMarkIDs: ["m3"]
        )
        let mastered = YapMasteredRecordingDetails(
            recordingID: "a", title: "Better", isTitleUserEdited: false,
            marks: [mark("m1", 5, "Mac"), mark("m3", 1, "back again"), mark("m4", 2, "new")]
        )
        let merged = YapOvernightMasteringPlanner.merge(mastered: mastered, into: current)
        XCTAssertEqual(merged.title, "Mine")
        XCTAssertEqual(merged.marks.map(\.label), ["new", "Mine", "auto"])
        XCTAssertEqual(YapOvernightMasteringPlanner.merge(mastered: mastered, into: merged), merged)

        var untouched = current
        untouched.isTitleUserEdited = false
        XCTAssertEqual(YapOvernightMasteringPlanner.merge(mastered: mastered, into: untouched).title, "Better")
    }

    // MARK: - Dual mic

    private func room(rtt: Double = 8, offset: Double = 0) -> YapDualMicRoomSession {
        YapDualMicRoomSession(
            roomSessionID: "r", primaryMacDeviceID: "mac", farFieldPhoneDeviceID: "phone",
            clockOffsetMs: offset, rttMs: rtt, sampleRate: 16_000
        )
    }

    private func probe(at mac: Double, offset: Double, rtt: Double = 6, skew: Double = 0) -> YapDualMicClockProbe {
        let arrival = mac + rtt / 2 + skew
        return YapDualMicClockProbe(macSentMs: mac, phoneReceivedMs: arrival + offset, phoneSentMs: arrival + offset + 1, macReceivedMs: mac + rtt + 1)
    }

    private func speech(_ start: Double, _ end: Double, rms: Double, noise: Double = 0.01, clipped: Double = 0) -> YapDualMicUtterance {
        YapDualMicUtterance(startMs: start, endMs: end, rms: rms, noiseFloor: noise, clippedFraction: clipped)
    }

    func testClockFollowsDrift() throws {
        // 40 ppm: 144 ms in an hour.
        let probes = stride(from: 0.0, through: 3_600_000, by: 60_000).map { probe(at: $0, offset: 5_000 + $0 * 40e-6) }
        let clock = try XCTUnwrap(YapDualMicClock(probes: probes + [probe(at: 1_000, offset: 5_000, rtt: 400, skew: 150)]))
        XCTAssertEqual(clock.driftPpm, 40, accuracy: 0.5)
        XCTAssertEqual(clock.macMs(forPhoneMs: 3_600_000 + 5_144), 3_600_000, accuracy: 0.5)
        XCTAssertEqual(clock.macMs(forPhoneMs: clock.phoneMs(forMacMs: 1_234_567)), 1_234_567, accuracy: 1e-6)
    }

    func testClockIgnoresDriftItCannotKnow() throws {
        let short = try XCTUnwrap(YapDualMicClock(probes: [probe(at: 0, offset: 10), probe(at: 100, offset: 12), probe(at: 200, offset: 14)]))
        XCTAssertEqual(short.driftPpm, 0)
        XCTAssertEqual(YapDualMicClock(referenceMacMs: 0, offsetMs: 0, driftPpm: 9_000, rttMs: 1)?.driftPpm, 200)
        XCTAssertNil(YapDualMicClock(probes: [YapDualMicClockProbe(macSentMs: 10, phoneReceivedMs: 0, phoneSentMs: 50, macReceivedMs: 11)]))
    }

    func testClockRefusesValuesThatAreNoNumbers() {
        XCTAssertNotNil(YapDualMicClock(referenceMacMs: 0, offsetMs: 0, rttMs: 0))
        XCTAssertNil(YapDualMicClock(referenceMacMs: 0, offsetMs: 0, rttMs: -1))
        for bad in [Double.nan, .infinity, -.infinity] {
            XCTAssertNil(YapDualMicClock(referenceMacMs: bad, offsetMs: 0, rttMs: 1))
            XCTAssertNil(YapDualMicClock(referenceMacMs: 0, offsetMs: bad, rttMs: 1))
            XCTAssertNil(YapDualMicClock(referenceMacMs: 0, offsetMs: 0, driftPpm: bad, rttMs: 1))
            XCTAssertNil(YapDualMicClock(referenceMacMs: 0, offsetMs: 0, rttMs: bad))
            XCTAssertNil(YapDualMicCaptureCoordinator(session: room(), referenceMacMs: bad))
            XCTAssertNil(YapDualMicCaptureCoordinator(session: room(rtt: bad)))
            XCTAssertNil(YapDualMicCaptureCoordinator(session: room(offset: bad)))
            XCTAssertNil(YapDualMicClock(probes: [probe(at: bad, offset: 0)]))
        }
    }

    func testClippedShareHasToBeAShare() throws {
        let coordinator = try XCTUnwrap(YapDualMicCaptureCoordinator(session: room()))
        XCTAssertEqual(speech(0, 1_000, rms: 0.2, clipped: 7).clippedFraction, 1)
        XCTAssertEqual(speech(0, 1_000, rms: 0.2, clipped: -7).clippedFraction, 0)
        let quiet = speech(0, 1_000, rms: 0.05)
        for bad in [Double.nan, .infinity, -.infinity] {
            let broken = speech(0, 1_000, rms: 0.2, clipped: bad)
            XCTAssertEqual(coordinator.dominantChannel(mac: quiet, phone: broken), .primaryNear)
            XCTAssertNil(coordinator.dominantChannel(mac: broken, phone: nil))
            XCTAssertEqual(coordinator.assignments(mac: [broken], phone: [broken]), [])
        }
    }

    func testOnlyTheLatestProbesCount() throws {
        let recent = (0..<128).map { probe(at: 1_000_000 + Double($0) * 1_000, offset: 300) }
        // Quicker, so they would win if they were looked at.
        let old = (0..<200_000).map { probe(at: Double($0), offset: 9_000, rtt: 0) }
        var flooded = try XCTUnwrap(YapDualMicCaptureCoordinator(session: room())), fresh = flooded
        XCTAssertTrue(flooded.updateClock(probes: old + recent))
        XCTAssertTrue(fresh.updateClock(probes: recent))
        XCTAssertEqual(flooded.session.clockOffsetMs, 300, accuracy: 1e-6)
        // Nothing of the others is left behind either.
        XCTAssertEqual(flooded, fresh)
        XCTAssertTrue(flooded.updateClock(probes: Array(old.suffix(1)) + recent.dropFirst()))
        XCTAssertEqual(flooded.session.clockOffsetMs, 9_000, accuracy: 1e-6)
    }

    func testSamplesLineUpAcrossDevices() throws {
        var coordinator = try XCTUnwrap(YapDualMicCaptureCoordinator(session: room(offset: 250)))
        XCTAssertEqual(coordinator.macSampleIndex(forPhoneSample: 1_600, phoneStartMs: 1_250, macStartMs: 900), 3_200, accuracy: 1e-6)
        XCTAssertTrue(coordinator.updateClock(probes: [probe(at: 0, offset: 300)]))
        XCTAssertEqual(coordinator.session.clockOffsetMs, 300, accuracy: 1e-9)
        XCTAssertFalse(coordinator.updateClock(probes: []))
        var bad = room()
        bad.farFieldPhoneDeviceID = "mac"
        XCTAssertNil(YapDualMicCaptureCoordinator(session: bad))
    }

    func testClearerMicrophoneWins() throws {
        let coordinator = try XCTUnwrap(YapDualMicCaptureCoordinator(session: room()))
        let near = speech(0, 1_000, rms: 0.2), far = speech(0, 1_000, rms: 0.05)
        XCTAssertEqual(coordinator.dominantChannel(mac: near, phone: far), .primaryNear)
        XCTAssertEqual(coordinator.dominantChannel(mac: far, phone: near), .farFieldPhone)
        XCTAssertEqual(coordinator.dominantChannel(mac: near, phone: near), .blended)
        XCTAssertEqual(coordinator.dominantChannel(mac: nil, phone: far), .farFieldPhone)
        XCTAssertNil(coordinator.dominantChannel(mac: nil, phone: nil))
        // Louder only because the whole recording is louder.
        XCTAssertEqual(coordinator.dominantChannel(mac: speech(0, 1_000, rms: 0.4, noise: 0.05), phone: far), .primaryNear)
        XCTAssertEqual(coordinator.dominantChannel(mac: speech(0, 1_000, rms: 0.4, noise: 0.2), phone: far), .farFieldPhone)
        XCTAssertEqual(coordinator.dominantChannel(mac: speech(0, 1_000, rms: 0.2, clipped: 0.1), phone: near), .farFieldPhone)
        let slow = try XCTUnwrap(YapDualMicCaptureCoordinator(session: room(rtt: 80)))
        XCTAssertNotEqual(slow.dominantChannel(mac: near, phone: near), .blended)
    }

    func testChannelDoesNotFlicker() throws {
        let coordinator = try XCTUnwrap(YapDualMicCaptureCoordinator(session: room()))
        // 3.5 dB clearer on the iPhone.
        let mac = speech(0, 1_000, rms: 0.1), phone = speech(0, 1_000, rms: 0.1496)
        XCTAssertEqual(coordinator.dominantChannel(mac: mac, phone: phone), .farFieldPhone)
        XCTAssertEqual(coordinator.dominantChannel(mac: mac, phone: phone, previous: .primaryNear), .blended)
        XCTAssertEqual(coordinator.dominantChannel(mac: mac, phone: phone, previous: .farFieldPhone), .farFieldPhone)
    }

    func testNothingIsTranscribedTwice() throws {
        let coordinator = try XCTUnwrap(YapDualMicCaptureCoordinator(session: room(offset: 500)))
        let assignments = coordinator.assignments(
            mac: [speech(0, 2_000, rms: 0.3), speech(3_000, 5_000, rms: 0.03), speech(9_000, 10_000, rms: 0.3)],
            phone: [speech(550, 2_450, rms: 0.05), speech(3_500, 4_400, rms: 0.3), speech(4_600, 5_600, rms: 0.3),
                    speech(7_500, 8_500, rms: 0.2), speech(10_300, 12_500, rms: 0.3)]
        )
        XCTAssertEqual(assignments.map(\.channel), [.primaryNear, .farFieldPhone, .farFieldPhone, .primaryNear, .farFieldPhone])
        XCTAssertEqual(assignments.map(\.startMs), [0, 3_000, 7_000, 9_000, 10_000])
        XCTAssertEqual(assignments.map(\.endMs), [2_000, 5_100, 8_000, 10_000, 12_000])
        for (earlier, later) in zip(assignments, assignments.dropFirst()) {
            XCTAssertLessThanOrEqual(earlier.endMs, later.startMs)
        }
    }

    // MARK: - Intercom

    private func whisper(_ direction: YapIntercomDirection = .macToAirPods, id: String = "w", ttl: Int = 20, saying message: String = "secret words") -> YapIntercomWhisper {
        YapIntercomWhisper(whisperID: id, direction: direction, message: message, ttlSeconds: ttl, issuedAt: t0.timeIntervalSince1970)
    }

    private func context(
        _ route: YapIntercomRoute = .airPods, worn: Bool = true, call: Bool = false, privacy: YapSeamlessPrivacyState = .unlocked
    ) -> YapIntercomContext {
        YapIntercomContext(route: route, isActivelyWorn: worn, isCallActive: call, privacy: privacy)
    }

    private func refusal(_ result: Result<YapIntercomWhisper, YapIntercomRefusal>) -> YapIntercomRefusal? {
        if case .failure(let refusal) = result { return refusal }
        return nil
    }

    func testWhisperLimitsHoldHoweverItIsMade() throws {
        XCTAssertEqual(whisper(saying: String(repeating: "a", count: 500)).message.count, 240)
        XCTAssertEqual(whisper(saying: " a\n\n b\u{0000}c ").message, "a b c")
        XCTAssertEqual(whisper(ttl: 1).ttlSeconds, 5)
        XCTAssertEqual(whisper(ttl: 999).ttlSeconds, 60)
        XCTAssertLessThanOrEqual(whisper(saying: "e" + String(repeating: "\u{0301}", count: 9_000)).message.unicodeScalars.count, 960)

        let long = String(repeating: "b", count: 300)
        let json = Self.whisperJSON.replacingOccurrences(of: "Tea is ready", with: long).replacingOccurrences(of: ":20,", with: ":9000,")
        let decoded = try YapIntercomWhisperCodec.decode(Data(json.utf8))
        XCTAssertEqual(decoded.message.count, 240)
        XCTAssertEqual(decoded.ttlSeconds, 60)
    }

    func testCodecRefusesWhatItCannotUse() throws {
        let sent = whisper()
        XCTAssertEqual(try YapIntercomWhisperCodec.decode(YapIntercomWhisperCodec.encode(sent, privacy: .unlocked)), sent)
        XCTAssertThrowsError(try YapIntercomWhisperCodec.encode(sent, privacy: .locked)) {
            XCTAssertEqual($0 as? YapIntercomRefusal, .privacyLocked)
        }
        XCTAssertThrowsError(try YapIntercomWhisperCodec.encode(whisper(saying: " \n "), privacy: .unlocked))
        XCTAssertThrowsError(try YapIntercomWhisperCodec.decode(Data(repeating: 32, count: 20_000))) {
            XCTAssertEqual($0 as? YapIntercomWhisperCodec.Failure, .tooLarge)
        }
        XCTAssertThrowsError(try YapIntercomWhisperCodec.decode(Data(#"{"message":"secret words"}"#.utf8))) {
            XCTAssertFalse("\($0)".contains("secret"))
        }
    }

    func testMacToAirPodsNeverUsesALoudspeaker() {
        for route in YapIntercomRoute.allCases {
            var gate = YapIntercomWhisperGate()
            let isHeadphones = [.airPods, .bluetoothHeadphones, .wiredHeadphones].contains(route)
            XCTAssertEqual(refusal(gate.admit(whisper(), context: context(route), now: t0)), isHeadphones ? nil : .routeNotPrivate)
            var other = YapIntercomWhisperGate()
            XCTAssertNotNil(refusal(other.admit(whisper(), context: context(route, worn: false), now: t0)))
        }
        var gate = YapIntercomWhisperGate()
        XCTAssertNil(refusal(gate.admit(whisper(.phoneToMacSpeaker), context: context(.builtInSpeaker, worn: false), now: t0)))
    }

    func testCallsAndLocksStopWhispersBothWays() {
        for direction in YapIntercomDirection.allCases {
            var gate = YapIntercomWhisperGate()
            XCTAssertEqual(refusal(gate.admit(whisper(direction), context: context(call: true), now: t0)), .callActive)
            for lock in [YapSeamlessPrivacyState(privacyLockEnabled: true, vaultLocked: false), .init(privacyLockEnabled: false, vaultLocked: true)] {
                XCTAssertEqual(refusal(gate.admit(whisper(direction), context: context(privacy: lock), now: t0)), .privacyLocked)
                XCTAssertEqual(YapIntercomWhisperGate.refusal(for: direction, context: context(privacy: lock)), .privacyLocked)
            }
        }
    }

    func testWhisperIsSpokenOnceAndInTime() {
        var gate = YapIntercomWhisperGate()
        XCTAssertEqual(refusal(gate.admit(whisper(), context: context(worn: false), now: t0)), .headphonesNotWorn)
        XCTAssertNil(refusal(gate.admit(whisper(), context: context(), now: t0 + 1)))
        XCTAssertEqual(refusal(gate.admit(whisper(id: "W"), context: context(), now: t0 + 2)), .duplicate)
        XCTAssertEqual(refusal(gate.admit(whisper(id: "late"), context: context(), now: t0 + 21)), .expired)
        XCTAssertEqual(refusal(gate.admit(whisper(id: "early"), context: context(), now: t0 - 6)), .clockMismatch)
    }

    func testDescriptionsDoNotShowWhatWasSaid() throws {
        var gate = YapIntercomWhisperGate()
        let turn = turn("a", 0, 1, "secret words")
        let session = YapMigratedSession(sessionID: "s", turns: [turn], capturedThrough: 1)
        for value: Any in [whisper(), gate.admit(whisper(), context: context(), now: t0), gate, turn, session] {
            var dumped = ""
            dump(value, to: &dumped)
            for text in ["\(value)", String(reflecting: value), dumped] {
                XCTAssertFalse(text.contains("secret"), text)
            }
        }
    }
}
