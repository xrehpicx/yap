import CryptoKit
import XCTest

@testable import YapCore

/// Build 13, Pass E3: that the engines are reached from what the iPhone app has. The names begin
/// with the engine's own, so that `--filter PY2` and the others find them.
final class YapPassE3PY2TrustSeamsEcosystemWiringTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: Trust seams

    func testNoOnDeviceRewriteChangesAProtectedToken() async throws {
        for (said, answer) in [
            ("The code is 482910 and it expires at noon today.", "The code is 482901 and it expires at noon today."),
            ("Please open https://yap.app/docs/v2 and read it first.", "Please open https://yap.app/docs/v3 and read it first."),
            ("Send the notes to maya.lee@example.com before lunch please.", "Send the notes to maya.lea@example.com before lunch please."),
            ("We tested it on iOS 26.3 and it was fine there.", "We tested it on iOS 26.2 and it was fine there."),
            ("I will not approve the budget for the next quarter.", "I will approve the budget for the next quarter."),
        ] {
            let request = try XCTUnwrap(YapDictationRewriter.makeRequest(said, style: .standard))
            guard case .rejected = YapDictationRewriter.resolve(request: request, response: answer) else {
                XCTFail("Accepted: \(answer)")
                continue
            }
            XCTAssertNotNil(YapDictationRewriter.protectedTokenRejection(input: said, output: answer), said)
        }
        let request = try XCTUnwrap(YapDictationRewriter.makeRequest("so the build is ready and we can ship iOS 26.3 on friday"))
        XCTAssertEqual(
            YapDictationRewriter.resolve(request: request, response: "So the build is ready, and we can ship iOS 26.3 on Friday."),
            .accepted("So the build is ready, and we can ship iOS 26.3 on Friday."))
    }

    func testALogLineLeavesWithoutASecretAndWithItsErrorCode() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("e3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = YapDiagnosticLog(directory: folder)
        log.log(.app, "error", ["code": "NSURLErrorDomain:-1001", "ms": 412])
        // As an older Yap might have written it.
        let key = "sk-" + "abcDEF1234567890ghijKLMN"
        let file = try FileHandle(forWritingTo: log.fileURL)
        try file.seekToEnd()
        try file.write(contentsOf: Data("2026-12-22T09:00:00.000Z [sync] sent \(key)\n".utf8))
        try file.close()
        let lines = log.pendingBatch().lines
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasSuffix("error code=NSURLErrorDomain:-1001 ms=412"))
        XCTAssertFalse(lines[1].contains(key))
    }

    // MARK: PY2, lift to ear

    private func turn(_ text: String, _ at: Double, by speaker: String = "Alex", id: UUID = UUID()) -> YapTranscriptTurn {
        YapTranscriptTurn(id: id, speaker: speaker, text: text, timestamp: start.addingTimeInterval(at))
    }

    func testAPickedTurnIsHeardWhereItIsInTheAudioAndNotOnTheClock() throws {
        // Twenty seconds recorded, a pause of a hundred, twenty more.
        var timeline = YapMeetingAudioTimeline()
        timeline.append(seconds: 20, endingAt: start.addingTimeInterval(20))
        timeline.append(seconds: 20, endingAt: start.addingTimeInterval(140))
        let turns = [turn("Before the pause", 2), turn("After the pause", 125), turn("And then", 131)]
        let picked = try XCTUnwrap(YapSourceTapeSelection(turn: turns[1].id, of: turns, timeline: timeline))
        XCTAssertEqual(picked.segmentStart, 25, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(picked.segmentEnd), 31, accuracy: 0.001)
        XCTAssertNil(YapSourceTapeSelection(turn: UUID(), of: turns, timeline: timeline))
        XCTAssertNil(YapSourceTapeSelection(turn: turns[0].id, of: turns, timeline: YapMeetingAudioTimeline()))

        var engine = YapLiftToEarSourceTapeEngine()
        func input(_ ear: YapEarSensing, _ gate: YapPY2Gate = .open, at: Double) -> YapSourceTapeInput {
            YapSourceTapeInput(
                ear: ear, selection: picked, audioDuration: timeline.duration, route: YapAudioOutputRoute(ports: ["Speaker"]),
                gate: gate, isCallActive: false, isDictationActive: false, uptime: at)
        }
        XCTAssertEqual(engine.update(input(.away, at: 1)), .none)
        guard case .play(let window, _, .earpiece) = engine.update(input(.held, at: 2)) else { return XCTFail("Not played") }
        XCTAssertEqual(window.durationMilliseconds, 5_000)
        XCTAssertTrue((window.start...window.end).contains(25))
        let locked = YapPY2Gate(privacyLockEnabled: true, vaultLocked: false, privacyMuted: false)
        XCTAssertEqual(engine.update(input(.held, locked, at: 3)), .stop)
    }

    func testTheSensorIsOnForATapeOnlyWhileNothingIsRecorded() {
        func on(_ decision: YapScreenAwakeDecision = .released, playback: Bool = false, tape: Bool = false,
                recording: Bool = false, _ activity: YapAppActivity = .active) -> Bool {
            YapScreenAwakePolicy.usesSensor(
                decision: decision, isPlaybackAsking: playback, isTapeWaiting: tape, isRecording: recording, appActivity: activity)
        }
        XCTAssertFalse(on())
        XCTAssertTrue(on(tape: true))
        XCTAssertFalse(on(tape: true, recording: true))
        XCTAssertFalse(on(tape: true, .background))
        XCTAssertTrue(on(playback: true))
        XCTAssertTrue(on(.init(keepAwake: false, enableProximityDimming: true), recording: true))
    }

    func testOnlyAKnownSingleOutputIsPrivate() {
        XCTAssertEqual(YapAudioOutputRoute(ports: ["BluetoothA2DPOutput"], names: ["Raj’s AirPods Pro"]), .airPods)
        XCTAssertEqual(YapAudioOutputRoute(ports: ["Headphones"]), .wiredHeadphones)
        XCTAssertEqual(YapAudioOutputRoute(ports: ["CarAudio"]), .carAudio)
        for ports in [[], ["AirPlay"], ["Headphones", "Speaker"]] { XCTAssertEqual(YapAudioOutputRoute(ports: ports), .unknown) }
    }

    // MARK: PY2, whisper brief

    func testABriefIsMadeOfTheLibraryAndNothingUnderPrivacyLock() throws {
        let session = YapMeetingSession(title: "Launch", startedAt: start.addingTimeInterval(-86_400))
        var said = [turn("I will send the launch budget on Friday", -86_300, by: "Maya"), turn("Sounds good to me", -86_290)]
        for index in said.indices { said[index].sessionId = session.id }
        var library = YapMeetingLibrary.entries(
            sessions: [session], vibes: [], turns: said, now: start)
        XCTAssertEqual(library.count, 1)
        let history = YapWhisperPriorMeeting.history(from: library)
        XCTAssertEqual(history.first?.attendeeNames.contains("Maya"), true)
        library[0].isLocked = true
        XCTAssertEqual(YapWhisperPriorMeeting.history(from: library), [])

        let event = YapCalendarEventSnapshot(
            id: "e", title: "Launch review", startDate: start.addingTimeInterval(100), endDate: start.addingTimeInterval(1_900),
            attendeeNames: ["Maya Lee"])
        func decide(_ gate: YapPY2Gate) -> YapWhisperBriefDecision {
            YapPreMeetingWhisperBriefEngine().preview(
                events: [event], history: history,
                context: YapWhisperBriefContext(
                    route: .airPods, gate: gate, isCallActive: false, isDictationActive: false, focusAllowsBrief: true),
                now: start)
        }
        guard case .speak(let brief) = decide(.open) else { return XCTFail("No brief") }
        XCTAssertTrue(brief.text.contains("Maya"))
        XCTAssertEqual(decide(YapPY2Gate(privacyLockEnabled: true, vaultLocked: false, privacyMuted: false)), .refuse(.locked))
    }

    // MARK: PY2, receipts

    func testAPhotographedReceiptIsSplitByWhatWasSaidAndNeverSavedToPhotos() throws {
        let text = "Noodle House\nRamen 14.00\nCurry 12.00\nSubtotal 26.00\nTotal 26.00"
        let receipt = try XCTUnwrap(YapReceiptLineReader.receipt(ocrText: text, capturedAt: start, currencyHint: "USD", gate: .open))
        XCTAssertFalse(receipt.savedToPhotos)
        let turns = [turn("I got the ramen, Maya had the curry", 4, by: "You")]
        guard case .split(let split) = YapReceiptSpokenSplitEngine().split(receipt, turns: turns, gate: .open) else {
            return XCTFail("Not split")
        }
        XCTAssertFalse(split.savedToPhotos)
        XCTAssertEqual(split.shares.map(\.amountMinor).reduce(0, +), 2_600)
        XCTAssertTrue(split.shareText.contains("Maya"))
        XCTAssertEqual(
            YapReceiptSpokenSplitEngine().split(receipt, turns: [], gate: .open), .refused(.nothingSaid))

        let locked = YapPY2Gate(privacyLockEnabled: true, vaultLocked: false, privacyMuted: false)
        XCTAssertNil(YapReceiptLineReader.receipt(ocrText: text, capturedAt: start, currencyHint: "USD", gate: locked))
        XCTAssertEqual(YapReceiptSpokenSplitEngine().split(receipt, turns: turns, gate: locked), .refused(.locked))
        XCTAssertNil(YapReceiptLineReader.receipt(ocrText: "Buy milk\nCall Sam", capturedAt: start, currencyHint: "USD", gate: .open))
    }

    // MARK: Mac parity and E2EE

    private static func little(_ n: Int, _ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) })
    }

    private static func wav(bytes: Int) -> Data {
        let format = little(1, 2) + little(1, 2) + little(16_000, 4) + little(32_000, 4) + little(2, 2) + little(16, 2)
        return Data("RIFF".utf8) + little(bytes - 8, 4) + Data("WAVEfmt ".utf8) + little(16, 4) + format
            + Data("data".utf8) + little(bytes - 44, 4) + Data(repeating: 0xFF, count: bytes - 44)
    }

    /// Every byte 0xFF is all slashes in base64, the most a JSON encoder could swell it.
    func testAFullStudioClipFitsTheSealedEnvelopeToTheByte() throws {
        typealias E2EE = YapPhoneSyncE2EE
        let audio = try XCTUnwrap(YapParityAudio(data: Self.wav(bytes: YapParityAudio.maxBytes), format: .wav))
        XCTAssertNil(YapParityAudio(data: Self.wav(bytes: YapParityAudio.maxBytes + 2), format: .wav))
        let request = try YapMacParityClient.request(
            .isolateVoice, token: "t",
            body: YapIsolateVoiceRequest(
                requestId: UUID().uuidString, format: "wav", audioBase64: audio.data.base64EncodedString(), transcript: nil))
        XCTAssertGreaterThan(request.body.count, 32 * 1024 * 1024)
        XCTAssertGreaterThanOrEqual(E2EE.maxEnvelopeBytes, YapMacParityClient.maxAnswerBytes)

        let keys = E2EE.Keys(token: String(repeating: "ab", count: 32))
        let header = E2EE.Header(
            direction: .toMac, keys: keys, salt: E2EE.randomBytes(16), instance: Data(count: 16), sequence: 1, timestamp: 1)
        let context = E2EE.Context(method: "POST", target: request.path)
        let sealed = try E2EE.seal(E2EE.Frame(body: request.body), header: header, context: context, keys: keys)
        XCTAssertEqual(try E2EE.open(sealed, direction: .toMac, context: context, keys: keys).frame.body, request.body)

        // The edge itself: four bytes of status and header count go before a body with no headers.
        let most = E2EE.maxEnvelopeBytes - E2EE.tagBytes - E2EE.Header.bytes - 4
        XCTAssertNoThrow(try E2EE.seal(E2EE.Frame(body: Data(count: most)), header: header, context: context, keys: keys))
        XCTAssertThrowsError(try E2EE.seal(E2EE.Frame(body: Data(count: most + 1)), header: header, context: context, keys: keys))
    }

    func testAPaintedCoverIsAskedForWithoutAWordOfTheMeeting() throws {
        for style in YapMeetingCoverStyle.allCases {
            let request = YapMacCoverRequest(mood: nil, style: style, seed: 1)
            XCTAssertNotNil(request.abstractMotif, style.rawValue)
        }
        XCTAssertFalse(YapParityPrivateStore.savedToPhotos)
    }

    // MARK: Shortcuts, the latest meeting summary

    private func withStore(_ body: (YapSharedStore, UserDefaults, URL) throws -> Void) throws {
        let id = "e3-\(UUID().uuidString)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
        let meeting = YapMeetingSession(title: "Harbour plan", startedAt: start, endedAt: start.addingTimeInterval(600))
        store.saveMeetings([meeting])
        try body(store, defaults, folder)
    }

    func testMeetingSummaryShortcutNeedsPrivacyLockConfirmedOff() throws {
        try withStore { store, defaults, _ in
            func refusal() -> YapShortcutsRefusal? {
                do { XCTFail("Gave \(try YapGetLatestMeetingSummary().markdown(from: store).count) characters"); return nil }
                catch { return error as? YapShortcutsRefusal }
            }
            // No settings: `loadSettings` guesses that the lock is off, and that is not enough.
            XCTAssertFalse(store.loadSettings().privacyLockEnabled)
            XCTAssertFalse(store.isPrivacyLockConfirmedOff())
            XCTAssertEqual(refusal(), .privacyLocked)

            var settings = YapSettings()
            settings.privacyLockEnabled = true
            store.saveSettings(settings)
            XCTAssertEqual(refusal(), .privacyLocked)

            settings.privacyLockEnabled = false
            store.saveSettings(settings, explicitUnlock: true)
            XCTAssertTrue(store.isPrivacyLockConfirmedOff())
            XCTAssertTrue(try YapGetLatestMeetingSummary().markdown(from: store).contains("Harbour plan"))

            // One copy that cannot be read.
            defaults.set(Data("{".utf8), forKey: "yap.shared.settings.v1")
            XCTAssertFalse(store.isPrivacyLockConfirmedOff())
            XCTAssertEqual(refusal(), .privacyLocked)
        }
    }

    /// Asked before reading, after reading, and when the text is ready.
    func testMeetingSummaryShortcutIsRefusedWhenTheLockComesOnMeanwhile() throws {
        try withStore { store, _, _ in
            for lockedAt in 1...3 {
                var asked = 0
                XCTAssertThrowsError(try YapGetLatestMeetingSummary().markdown(from: store) {
                    asked += 1
                    return asked >= lockedAt
                }) { XCTAssertEqual($0 as? YapShortcutsRefusal, .privacyLocked) }
            }
            var asked = 0
            XCTAssertNoThrow(try YapGetLatestMeetingSummary().markdown(from: store) { asked += 1; return false })
            XCTAssertEqual(asked, 3)
        }
    }

    // MARK: Knock to Mark

    func testKnockListeningStopsUnlessThePageIsInFront() {
        for bits in 0..<32 {
            let on = (0..<5).map { bits & (1 << $0) != 0 }
            XCTAssertEqual(
                YapKnockListening.isAllowed(
                    isSwitchedOn: on[0], isRecording: on[1], isPaused: on[2], isPrivacyLocked: on[3], isSceneActive: on[4]),
                on == [true, true, false, false, true], "\(on)")
        }
    }

    // MARK: The app's side

    func testTheAppReachesEachEngine() throws {
        for (file, engine) in [
            ("Yap/Views/YapDeckStatusLight.swift", "YapHardwareStatusLEDEngine.indicator"),
            ("Yap/Views/YapAmbientDeckView.swift", "data.light(deck"),
            ("Yap/Views/YapLiveMeetingDeck.swift", "YapDeckStatusLight("),
            ("Yap/Views/YapMeetingsRecorderDeckView.swift", "YapDeckStatusLight("),
            ("Yap/Services/YapEarTape.swift", "YapLiftToEarSourceTapeEngine()"),
            ("Yap/Views/MeetingDetailView.swift", "earTape.pick("),
            ("Yap/Views/MeetingsTabView.swift", "YapWhisperBriefCard()"),
            ("Yap/Views/YapVisualMomentViews.swift", "YapReceiptSplitView(receipt:"),
            ("Yap/Views/LiveMeetingView.swift", "knocks.listen("),
            ("Yap/Services/YapDictationBridge.swift", "privacyShutter.acceptResponse("),
            ("Yap/Intents/YapActionButtonIntents.swift", "YapGetLatestMeetingSummary().markdown(from: .shared)"),
            ("Yap/Views/LiveMeetingView.swift", "isSceneActive: scenePhase == .active"),
            ("Yap/Views/LiveMeetingView.swift", ".onChange(of: listensForKnocks, initial: true)"),
        ] { XCTAssertTrue(try source(file).contains(engine), "\(file): \(engine)") }
        XCTAssertFalse(try source("Yap/Services/YapEarTape.swift").contains("isProximityMonitoringEnabled"))
        XCTAssertTrue(try source("Yap/Views/YapWhisperBriefCard.swift").contains("if model.settings.privacyLockEnabled {\n                EmptyView()"))
        for file in ["Views/YapReceiptSplitView", "Services/YapMacStudio", "Services/YapEarTape"] {
            XCTAssertFalse(try source("Yap/\(file).swift").contains("PHPhotoLibrary"), file)
        }
    }
}
