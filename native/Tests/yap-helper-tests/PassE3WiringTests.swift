import CryptoKit
import XCTest

@testable import yap_helper

/// Build 13, Pass E3: that the engines are reached from the paths people use, on this Mac.
final class PassE3WiringTests: XCTestCase {
    private typealias E2EE = PhoneSyncE2EE
    private var tmp: URL!

    override func setUpWithError() throws {
        // Resolved: the stores refuse a link anywhere on the way, and /var is one.
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
        let real = base.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + base.path) : base
        tmp = real.appendingPathComponent("e3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: tmp) }

    private final class Switches: @unchecked Sendable {
        var vault = false, muted = false, unlocked = true, secure = false
    }

    private func gate(_ s: Switches) -> DictationLearningGate {
        DictationLearningGate(
            vaultOn: { s.vault }, privacyMuted: { s.muted }, sessionUnlocked: { s.unlocked }, secureInput: { s.secure })
    }

    // MARK: Trust seams

    func testNoRewriteChangesAProtectedToken() {
        for (said, response) in [
            ("The code is 482910 and it expires at noon today.", "The code is 482901 and it expires at noon today."),
            ("Please open https://yap.app/docs/v2 and read it first.", "Please open https://yap.app/docs/v3 and read it first."),
            ("Send the notes to maya.lee@example.com before lunch please.", "Send the notes to maya.lea@example.com before lunch please."),
            ("The log is in /var/log/yap/helper.log on that machine.", "The log is in /var/logs/yap/helper.log on that machine."),
            ("We tested it on iOS 26.3 and it was fine there.", "We tested it on iOS 26.2 and it was fine there."),
            ("I will not approve the budget for the next quarter.", "I will approve the budget for the next quarter."),
        ] {
            XCTAssertEqual(DictationRewriter.guarded(response: response, for: said).text, said)
            XCTAssertNotNil(DictationRewriter.protectedTokenRejection(input: said, output: response), said)
        }
        let said = "so the build is ready and we can ship iOS 26.3 on friday"
        let clean = "So the build is ready, and we can ship iOS 26.3 on Friday."
        XCTAssertEqual(DictationRewriter.guarded(response: clean, for: said).text, clean)
    }

    func testDiagnosticsLoseSecretsAndKeepWhatFindsAFault() {
        let key = "sk-" + "abcDEF1234567890ghijKLMN"
        XCTAssertFalse(Log.scrubbed("request failed with \(key)").contains(key))
        XCTAssertFalse(Log.scrubbed("password: hunter2!x").contains("hunter2"))
        for line in [
            "[app] error code=NSURLErrorDomain:-1001", "[audio] engine.start rate=48000 frames=1024 code=561017449",
            "model parakeet-tdt-0.6b-v3-coreml loaded in 812 ms", "phone sync: compute/isolate-voice 200 in 1523ms",
        ] { XCTAssertEqual(Log.scrubbed(line), line) }
        let kept = PhoneSyncDiagnosticLog.render(["[sync] sent \(key)"], deviceName: "iPhone", now: Date())
        XCTAssertEqual(kept.count, 1)
        XCTAssertFalse(String(decoding: kept.data, as: UTF8.self).contains(key))
    }

    func testAnAnswerFromBeforeTheVaultCameOnIsNotHandedOver() {
        let shutter = PrivacyShutter(isPrivacyLocked: false)
        XCTAssertNil(shutter.acceptResponse(ticket: shutter.beginRequest(), value: 1), "Not read yet is locked")
        shutter.setVaultLocked(false)
        let ticket = shutter.beginRequest()
        XCTAssertEqual(shutter.acceptResponse(ticket: ticket, value: 1), 1)
        shutter.setVaultLocked(true)
        shutter.setVaultLocked(false)
        XCTAssertNil(shutter.acceptResponse(ticket: ticket, value: 1))
    }

    // MARK: Edit to learn

    func testACorrectionIsLearnedOnlyWhileNothingIsLocked() {
        let switches = Switches()
        let learning = DictationEditLearning(gate: gate(switches), directory: tmp)
        let said = "please open the yap core package now", sent = "please open the YapCore package now"
        let locks: [(Switches) -> Void] = [
            { $0.vault = true }, { $0.muted = true }, { $0.unlocked = false }, { $0.secure = true },
        ]
        for lock in locks {
            (switches.vault, switches.muted, switches.unlocked, switches.secure) = (false, false, true, false)
            lock(switches)
            XCTAssertEqual(learning.learn(dictated: said, committed: sent, bundleID: "com.apple.Notes"), 0)
        }
        (switches.vault, switches.muted, switches.unlocked, switches.secure) = (false, false, true, false)
        XCTAssertEqual(learning.learn(dictated: said, committed: sent, bundleID: "com.1password.1password"), 0)
        XCTAssertEqual(learning.vocabulary(bundleID: nil), [])

        XCTAssertEqual(learning.learn(dictated: said, committed: sent, bundleID: "com.apple.Notes"), 1)
        XCTAssertEqual(learning.vocabulary(bundleID: "com.apple.Notes"), ["YapCore"])
        switches.vault = true
        XCTAssertEqual(learning.vocabulary(bundleID: "com.apple.Notes"), [])
        learning.forget(heard: "yap core", meant: "YapCore")
        switches.vault = false
        XCTAssertEqual(learning.vocabulary(bundleID: nil), [])
    }

    func testDictationIsGroundedInTheOpenRepositoryUntilSomethingLocks() throws {
        let home = tmp.appendingPathComponent("home"), repo = home.appendingPathComponent("work/app")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: repo.appendingPathComponent(".git/HEAD"))
        let document = repo.appendingPathComponent("Sources/PhoneSyncServer.swift")
        try Data("final class PhoneSyncServer {}\n".utf8).write(to: document)

        XCTAssertEqual(GitBranchReader.workspace(of: document, home: home)?.openFiles, ["Sources/PhoneSyncServer.swift"])
        let switches = Switches()
        var screen = ScreenVocabulary(texts: [], always: [])
        screen.workspace = try XCTUnwrap(
            CodeWorkspaceGrounding.read(document: document, gate: gate(switches), bundleID: "com.apple.dt.Xcode", home: home))
        func written() -> String {
            Dictation.process(from: "restart the phone sync server class", format: false, screen: screen).text
        }
        XCTAssertEqual(written(), "restart the PhoneSyncServer class")
        switches.muted = true
        XCTAssertEqual(written(), "restart the phone sync server class")
        XCTAssertNil(CodeWorkspaceGrounding.read(document: document, gate: gate(switches), bundleID: nil, home: home))
    }

    func testATakeNeverWaitsForAWorkspaceAndALockForgetsIt() {
        let switches = Switches(), gate = gate(switches), cache = CodeWorkspaceCache()
        let document = URL(fileURLWithPath: "/work/app/PhoneSyncServer.swift")
        let index = CodeTokenIndex([CodeToken("PhoneSyncServer")])
        func ask(_ now: TimeInterval) -> CodeWorkspaceGrounding? {
            cache.grounding(document: document, gate: gate, bundleID: nil, now: now) { _, gate, _ in
                CodeWorkspaceGrounding(index: index, gate: gate)
            }
        }
        XCTAssertNil(ask(0), "Not read yet")
        cache.waitUntilIdle()
        XCTAssertNotNil(ask(1))
        XCTAssertNotNil(ask(500), "An old answer is used while a new one is read")
        cache.waitUntilIdle()
        switches.vault = true
        XCTAssertNil(cache.grounding(for: .current, gate: gate))
        switches.vault = false
        XCTAssertNil(ask(501))
        cache.waitUntilIdle()
    }

    func testTheGuardIsFastEnoughForKeyUp() {
        let said = "so the build is ready and we can ship iOS 26.3 on friday, see https://yap.app/docs for the notes"
        let clean = "So the build is ready, and we can ship iOS 26.3 on Friday. See https://yap.app/docs for the notes."
        _ = DictationRewriter.protectedTokenRejection(input: said, output: clean)
        // The best of several: a loaded Mac makes any one of them slow.
        let best = (0..<20).map { _ -> Double in
            let started = CFAbsoluteTimeGetCurrent()
            XCTAssertNil(DictationRewriter.protectedTokenRejection(input: said, output: clean))
            return CFAbsoluteTimeGetCurrent() - started
        }.min() ?? 1
        XCTAssertLessThan(best, 0.01)
    }

    // MARK: Overlap

    private func transcript() -> MeetingTranscriptDocument {
        var clash = MeetingSegment(id: "b", speakerId: "S1", speakerLabel: "Alex", start: 10, end: 13, text: "I will send the deck")
        clash.words = [MeetingWord(text: "I will send the deck", start: 10, end: 13, speakerId: "S1")]
        clash.words[0].markOverlap(with: ["S2"])
        return MeetingTranscriptDocument(
            id: "m", title: "Sync", createdAt: "2026-12-22T09:00:00Z",
            speakers: [MeetingSpeaker(id: "S1", displayName: "Alex"), MeetingSpeaker(id: "S2", displayName: "Maya")],
            segments: [
                MeetingSegment(id: "a", speakerId: "S1", speakerLabel: "Alex", start: 0, end: 3, text: "Let us begin."), clash,
            ])
    }

    func testCrossTalkReachesChaptersAndMomentsAndNobodyIsQuotedAlone() async {
        let doc = transcript()
        let chapters = AmbientTimelineStore.chapters(for: doc, sessionStart: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters[0].speakers, ["Alex", "Maya"])
        XCTAssertEqual(chapters[0].overlaps, [OverlapSpan(start: 10, end: 13, speakerIds: ["S1", "S2"])])
        XCTAssertEqual(chapters[0].overlapSummary, "1 moment of cross-talk")

        let named = doc.namingEveryoneInOverlaps()
        XCTAssertEqual(named.segments.map(\.speakerLabel), ["Alex", "Alex & Maya"])
        XCTAssertEqual(named.resolvedLabel(for: named.segments[1].speakerId), "Alex & Maya")
        XCTAssertEqual(doc.voices(from: 9, to: 14), ["Alex", "Maya"])

        let mark = MeetingMoment(timestampSeconds: 11, windowStart: 9, windowEnd: 14)
        let upgraded = await MeetingMomentSummarizer.upgradeFromFinalTranscript([mark], doc: doc) { _ in nil }
        XCTAssertEqual(upgraded[0].speakerNames, ["Alex", "Maya"])
        XCTAssertTrue(upgraded[0].sourceQuote?.contains("Alex & Maya: I will send the deck") == true)
        // A promise in cross-talk is nobody's.
        XCTAssertEqual(doc.excludingOverlappedSpans().segments.map(\.id), ["a"])
    }

    // MARK: Status light

    func testDecksLightWhatIsGoingOn() {
        func ambient(_ status: AmbientDeckContent.Status, vault: Bool = false) -> HardwareLEDIndicator {
            var content = AmbientDeckContent(status: status)
            content.vaultLocked = vault
            return HardwareStatusLEDEngine.indicator(content.ledInput)
        }
        XCTAssertEqual(ambient(.listening).state, .ambientListening)
        XCTAssertEqual(ambient(.listening, vault: true).state, .ambientListening, "A live microphone is never hidden")
        XCTAssertEqual(ambient(.muted).state, .privacyMuted)
        XCTAssertEqual(ambient(.meeting).state, .recording)
        XCTAssertEqual(ambient(.off).pattern, .off)
        XCTAssertEqual(ambient(.off, vault: true).state, .locked)
        var meeting = MeetingDeckContent()
        XCTAssertEqual(HardwareStatusLEDEngine.indicator(meeting.ledInput).state, .recording)
        meeting.isPaused = true
        XCTAssertEqual(HardwareStatusLEDEngine.indicator(meeting.ledInput).state, .microphoneMuted)
        XCTAssertEqual(DeckStatusLight.indicator(MeetingDeckContent().ledInput, reducesMotion: true).pattern, .solid)
    }

    // MARK: A full studio clip, sealed

    private static func little(_ n: Int, _ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) })
    }

    /// A 16-bit mono recording of exactly `bytes`.
    private static func wav(bytes: Int) -> Data {
        let samples = bytes - 44
        let format = little(1, 2) + little(1, 2) + little(16_000, 4) + little(32_000, 4) + little(2, 2) + little(16, 2)
        return Data("RIFF".utf8) + little(bytes - 8, 4) + Data("WAVEfmt ".utf8) + little(16, 4) + format
            + Data("data".utf8) + little(samples, 4) + Data(repeating: 0xFF, count: samples)
    }

    private func rig(
        parity: PhoneSyncParityHost
    ) throws -> (engine: PhoneSyncEngine, keys: E2EE.Keys, now: Date, token: String) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var host = PhoneSyncEngine.Host(readConfig: { Config() }, applyConfig: { _ in })
        host.historyURL = tmp.appendingPathComponent("history.jsonl")
        host.now = { now }
        host.parity = parity
        let engine = PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: tmp.appendingPathComponent("devices.json")),
            stateURL: tmp.appendingPathComponent("state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: tmp.appendingPathComponent("iphone.log")),
            telemetry: PhoneResourceTelemetryStore(root: tmp.appendingPathComponent("telemetry")))
        let token = try engine.devices.pair(deviceId: "IPHONE-1", deviceName: "iPhone")
        return (engine, E2EE.Keys(token: token), now, token)
    }

    private func ask(
        _ rig: (engine: PhoneSyncEngine, keys: E2EE.Keys, now: Date, token: String),
        _ route: PhoneSyncParityExtraRoute, _ body: Data
    ) async throws -> E2EE.Frame {
        let header = E2EE.Header(
            direction: .toMac, keys: rig.keys, salt: E2EE.randomBytes(16), instance: rig.engine.sealedWindow.instance,
            sequence: 1, timestamp: E2EE.milliseconds(rig.now))
        var context = E2EE.Context(method: "POST", target: route.rawValue)
        let sealed = try E2EE.seal(
            E2EE.Frame(headers: ["content-type": "application/json"], body: body), header: header, context: context, keys: rig.keys)
        context.requestSalt = header.salt
        let request = PhoneSyncHTTPRequest(
            method: "POST", path: route.rawValue, headers: ["authorization": E2EE.Header.authorization(sealed.header)],
            body: sealed.body)
        XCTAssertNil(rig.engine.refusalBeforeBody(for: request))
        XCTAssertLessThanOrEqual(request.body.count, rig.engine.bodyLimit(for: request), "The socket would refuse it")
        let answer = await rig.engine.respond(
            to: request, connection: PhoneSyncConnectionInfo(localHost: nil, port: 48391, tailscaleHost: nil))
        XCTAssertEqual(answer.status, 200)
        return try E2EE.open(E2EE.envelope(inAnswer: answer.body), direction: .toPhone, context: context, keys: rig.keys).frame
    }

    func testAFullStudioClipGoesThroughSealedBothWays() async throws {
        let limit = PhoneSyncParityAudio.maxBytes
        XCTAssertEqual(limit, 25 * 1024 * 1024)
        XCTAssertGreaterThan(PhoneSyncParityAudio.maxBase64Length, 32 * 1024 * 1024, "Why 32 MiB was not enough")
        XCTAssertLessThan(
            PhoneSyncParityExtraRoute.isolateVoice.maxBodyBytes + 4096 + E2EE.Header.bytes + E2EE.tagBytes, E2EE.maxEnvelopeBytes)

        let clip = Self.wav(bytes: limit)
        XCTAssertEqual(clip.count, limit)
        var parity = PhoneSyncParityHost()
        parity.gate = { .open }
        parity.log = { _ in }
        parity.transcribe = { _ in "hello" }
        // As large on the way back as it can be.
        parity.isolateVoice = { audio in
            PhoneSyncIsolatedVoice(
                audio: audio.data, format: .wav, samples: [0], audioSeconds: 1, snrBeforeDb: 5, snrAfterDb: 20)
        }
        let rig = try rig(parity: parity)
        func body(_ data: Data) -> Data { Data(#"{"format":"wav","audioBase64":""#.utf8) + data.base64EncodedData() + Data(#""}"#.utf8) }

        let frame = try await ask(rig, .isolateVoice, body(clip))
        XCTAssertEqual(frame.status, 200)
        let answer = try JSONDecoder().decode(PhoneSyncIsolateVoiceResponse.self, from: frame.body)
        XCTAssertEqual(Data(base64Encoded: answer.audioBase64), clip)

        // One frame more is the route's own "too large", not an envelope that does not open.
        let over = try await ask(rig, .isolateVoice, body(Self.wav(bytes: limit + 2)))
        XCTAssertEqual(over.status, 413)
    }

    func testOnlyWhatAnIPhoneUsesIsServedAndOnlyThroughTheGate() async throws {
        let rig = try rig(parity: PhoneSyncParityHost())
        let closed = try await ask(rig, .isolateVoice, Data("{}".utf8))
        XCTAssertEqual(closed.status, 403)
        for route in PhoneSyncParityExtraRoute.allCases where !PhoneSyncParityExtraRoute.served.contains(route) {
            let missing = try await ask(rig, route, Data("{}".utf8))
            XCTAssertEqual(missing.status, 404, route.rawValue)
        }
        // Nobody unpaired gets to send more than the small limit.
        let stranger = PhoneSyncHTTPRequest(method: "POST", path: PhoneSyncParityExtraRoute.isolateVoice.rawValue)
        XCTAssertEqual(rig.engine.bodyLimit(for: stranger), PhoneSyncProtocol.maxBodyBytes)
        XCTAssertEqual(rig.engine.refusalBeforeBody(for: stranger)?.status, 401)
    }
}
