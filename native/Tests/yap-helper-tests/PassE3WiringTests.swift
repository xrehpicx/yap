import CryptoKit
import Network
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

    private func observer(_ session: FakeFieldSession, callbackQueue: DispatchQueue) -> EditObserver {
        var timing = EditObserver.Timing()
        timing.baselineDelays = [0]
        (timing.poll, timing.settle) = (30, 30)
        return EditObserver(timing: timing, callbackQueue: callbackQueue) { _ in session }
    }

    /// Runs `work` and returns everything `Log.info` wrote meanwhile.
    private func capturingLog(_ work: () throws -> Void) throws -> String {
        let url = tmp.appendingPathComponent("stderr-\(UUID().uuidString.prefix(8)).txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let saved = dup(STDERR_FILENO), descriptor = open(url.path, O_WRONLY | O_APPEND)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        dup2(descriptor, STDERR_FILENO)
        close(descriptor)
        defer {
            dup2(saved, STDERR_FILENO)
            close(saved)
        }
        try work()
        // The log writes on its own queue, in order: once the marker is there, so is the rest.
        let marker = "log-marker-\(UUID().uuidString)"
        Log.info(marker)
        for _ in 0..<500 {
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            if text.contains(marker) { return text }
            usleep(10_000)
        }
        XCTFail("the log never caught up")
        return ""
    }

    /// One watched edit, from the paste to `learned.json`'s store, as the app runs it. `lock` is
    /// called once the edit is typed, and `late` when its result is waiting for the main thread.
    private func watchedEdit(
        counter: DictationLockCounter, switches: Switches, lock: () -> Void = {}, late: () -> Void = {}
    ) throws -> (reported: Bool, store: LearnedStore, words: [String], reads: Int) {
        var gate = gate(switches)
        gate.lockCount = { counter.count }
        let permit = try XCTUnwrap(gate.permit())
        let folder = tmp.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let learning = DictationEditLearning(gate: gate, directory: folder)
        let results = DispatchQueue(label: "test.edit-results")
        let session = FakeFieldSession(text: "please open the yap core package now")
        let observer = observer(session, callbackQueue: results)
        var reported = false, store = LearnedStore()
        observer.beginWatching(EditWatchRequest(
            pastedText: "please open the yap core package now", pid: 1, bundleID: "com.apple.Notes",
            mayLearn: { permit.isValid },
            onCommitted: { learning.learn(dictated: $0, committed: $1, bundleID: "com.apple.Notes", permit: permit) })
        ) {
            reported = true
            _ = LearnedEditRecord.apply($0, to: &store, userVocabulary: [], permit: permit)
        }
        let deadline = Date().addingTimeInterval(5)
        while !session.isObserving, Date() < deadline { usleep(2_000) }
        XCTAssertTrue(session.isObserving)
        session.text = "please open the YapCore package now"
        let before = session.readCount
        lock()
        results.suspend()
        observer.flush(reason: .nextTake)
        observer.waitUntilIdle()
        late()
        results.resume()
        results.sync {}
        XCTAssertFalse(observer.isWatching)
        XCTAssertTrue(session.stopped)
        // What was kept, asked with everything open again.
        (switches.vault, switches.muted, switches.unlocked, switches.secure) = (false, false, true, false)
        return (reported, store, learning.vocabulary(bundleID: nil), session.readCount - before)
    }

    func testEditObserverDropsAnEditWhenSomethingLocksBeforeItIsLearned() throws {
        let counter = DictationLockCounter(), switches = Switches()
        let open = try watchedEdit(counter: counter, switches: switches)
        XCTAssertTrue(open.reported)
        XCTAssertEqual(open.store.entries.map(\.intended), ["YapCore"])
        XCTAssertEqual(open.words, ["YapCore"])

        let locks: [(String, () -> Void)] = [
            ("vault", { switches.vault = true }), ("mute", { switches.muted = true }),
            ("screen", { switches.unlocked = false }), ("password", { switches.secure = true }),
            ("on and off again", { counter.noteLocked() }),
        ]
        for (name, lock) in locks {
            let dropped = try watchedEdit(counter: counter, switches: switches, lock: lock)
            XCTAssertFalse(dropped.reported, name)
            XCTAssertEqual(dropped.store, LearnedStore(), name)
            XCTAssertEqual(dropped.words, [], name)
            XCTAssertEqual(dropped.reads, 0, "\(name): the field is not read once something is locked")

            // The result is on its way to the main thread when the lock comes on.
            let late = try watchedEdit(counter: counter, switches: switches, late: lock)
            XCTAssertFalse(late.reported, name)
            XCTAssertEqual(late.store, LearnedStore(), name)
        }
    }

    func testNothingIsWatchedOrRecordedOnAVoidPermit() throws {
        let counter = DictationLockCounter(), switches = Switches()
        var gate = gate(switches)
        gate.lockCount = { counter.count }
        let permit = try XCTUnwrap(gate.permit())
        let correction = LearnedCorrection(wrong: "yap core", right: "YapCore", kind: .spelling)
        var outcome = EditOutcome()
        outcome.corrections = [correction]
        let result = EditWatchResult(outcome: outcome, bundleID: "com.apple.Notes", reason: .settled)
        var store = LearnedStore()
        switches.vault = true
        XCTAssertNil(gate.permit())
        XCTAssertNil(LearnedEditRecord.apply(result, to: &store, userVocabulary: [], permit: permit))
        counter.noteLocked()
        switches.vault = false
        XCTAssertNil(LearnedEditRecord.apply(result, to: &store, userVocabulary: [], permit: permit), "Unlocked again")
        XCTAssertEqual(store, LearnedStore())

        let session = FakeFieldSession(text: "please open the yap core package now")
        let observer = observer(session, callbackQueue: .global())
        observer.beginWatching(EditWatchRequest(
            pastedText: "please open the yap core package now", pid: 1, bundleID: "com.apple.Notes",
            mayLearn: { permit.isValid })) { _ in XCTFail("Reported") }
        observer.waitUntilIdle()
        XCTAssertFalse(observer.isWatching)
        XCTAssertEqual(session.readCount, 0)
        XCTAssertNotNil(LearnedEditRecord.apply(result, to: &store, userVocabulary: [], permit: try XCTUnwrap(gate.permit())))
    }

    /// The count moves at the click, so a mute taken straight off again is seen by a watch.
    func testAPrivacyMuteSwitchedOnAndOffVoidsAPermit() throws {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
            storage: .init(
                meetingsRoot: tmp, cuesURL: tmp.appendingPathComponent("cues.json"),
                loopsURL: tmp.appendingPathComponent("loops.json")))
        let gate = DictationLearningGate(
            vaultOn: { false }, privacyMuted: { controller.isPrivacyMutedOrAboutToBe }, sessionUnlocked: { true },
            secureInput: { false }, lockCount: { controller.privacyMuteCount })
        let permit = try XCTUnwrap(gate.permit())
        XCTAssertTrue(permit.isValid)
        controller.setPrivacyMuted(true)
        XCTAssertFalse(permit.isValid)
        controller.setPrivacyMuted(false)
        _ = controller.listeningNow()
        XCTAssertFalse(gate.isLocked)
        XCTAssertFalse(permit.isValid)
        XCTAssertEqual(gate.permit()?.isValid, true)
    }

    func testEditObserverLogsNoWordOfAnEdit() throws {
        let log = try capturingLog {
            let counter = DictationLockCounter(), switches = Switches()
            XCTAssertTrue(try watchedEdit(counter: counter, switches: switches).reported)
            _ = try watchedEdit(counter: counter, switches: switches, lock: { switches.vault = true })
        }
        XCTAssertTrue(log.contains("edit-learn: finalized reason=next-take"))
        XCTAssertTrue(log.contains("edit-learn: dropped (locked)"))
        for line in log.split(separator: "\n") where line.contains("edit-learn") {
            for word in ["YapCore", "yap core", "package", "→"] { XCTAssertFalse(line.contains(word), String(line)) }
        }
        // The app's own lines about a result are not run here.
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/yap-helper")
        for file in ["App.swift", "EditObserver.swift", "EditLearn/DictationEditLearning.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains("Log.info(") && line.contains("edit-learn") {
                for word in [".wrong", ".right", ".heard", ".intended"] { XCTAssertFalse(line.contains(word), "\(file): \(line)") }
            }
        }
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

    func testAMeetingsVoicesAreGivenAsLongAsTheIPhoneWaits() {
        func seconds(_ path: String) -> TimeInterval { YapPhoneSyncServer.responseTimeout(for: path) }
        XCTAssertEqual(seconds("/v1/compute/isolate-voice"), 600, "YapMacParityEndpoint.isolateVoice.timeout")
        for path in [
            PhoneSyncParityExtraRoute.coverArt.rawValue, PhoneSyncComputeRoute.transcribe, PhoneSyncComputeRoute.polish,
            PhoneSyncComputeRoute.meetingTitle, PhoneSyncComputeRoute.streamChunk, PhoneSyncComputeRoute.streamFinish,
            PhoneSyncRemoteRoute.status, PhoneSyncPairV2.finishPath,
        ] {
            XCTAssertEqual(seconds(path), 120, path)
        }
        for path in ["/v1/sync", "/v1/pair", "/v1/ping", "/v1/media", "/v1/compute/isolate-voice/", "/v1/compute/mood-ribbon"] {
            XCTAssertEqual(seconds(path), 30, path)
        }
    }

    /// Ten minutes is a long time to hold the slot for an iPhone that went away.
    func testAnIPhoneThatHangsUpStopsTheWorkOnItsMeetingsVoices() async throws {
        let began = expectation(description: "the work began")
        let stopped = expectation(description: "the work was stopped")
        var parity = PhoneSyncParityHost()
        parity.gate = { .open }
        parity.log = { _ in }
        parity.isolateVoice = { _ in
            began.fulfill()
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch {
                stopped.fulfill()
                throw error
            }
            throw PhoneSyncParityFailure.unavailable
        }
        let rig = try rig(parity: parity)
        let server = YapPhoneSyncServer(
            engine: rig.engine, preferredPort: 0, advertise: false, addresses: { PhoneSyncNetwork.Addresses() })
        server.start()
        defer { server.stop() }
        var bound: UInt16?
        for _ in 0..<400 where bound == nil {
            if server.status.isRunning { bound = server.status.port }
            if bound == nil { try await Task.sleep(nanoseconds: 15_000_000) }
        }
        let port = try XCTUnwrap(bound.flatMap(NWEndpoint.Port.init(rawValue:)), "server did not start: \(server.status)")

        let clip = Self.wav(bytes: PhoneSyncProtocol.maxBodyBytes)
        let body = Data(#"{"format":"wav","audioBase64":""#.utf8) + clip.base64EncodedData() + Data(#""}"#.utf8)
        let head = "POST \(PhoneSyncParityExtraRoute.isolateVoice.rawValue) HTTP/1.1\r\nHost: x\r\n"
            + "Authorization: Bearer \(rig.token)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        // As the iPhone sends it: the whole request, and its side left open.
        let caller = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        caller.start(queue: DispatchQueue(label: "yap.e3.caller"))
        caller.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in })
        await fulfillment(of: [began], timeout: 20)
        XCTAssertEqual(server.heldLargeBodies, 1)
        XCTAssertFalse(rig.engine.computeJobs.isIdle)

        caller.cancel()
        await fulfillment(of: [stopped], timeout: 20)
        for _ in 0..<400 where server.heldLargeBodies > 0 || !rig.engine.computeJobs.isIdle {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(server.heldLargeBodies, 0, "and there is room for the next one")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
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

    func testVoiceprintsSyncGoesThroughSealedEngineAndRespectsTheGate() async throws {
        // Gated by default (closed): returns 403 even for a paired iPhone.
        let closedRig = try rig(parity: PhoneSyncParityHost())
        let closed = try await ask(closedRig, .voiceprints, Data(#"{"records":[]}"#.utf8))
        XCTAssertEqual(closed.status, 403)

        // Unpaired caller gets 401 and the default small body limit.
        let stranger = PhoneSyncHTTPRequest(method: "POST", path: PhoneSyncParityExtraRoute.voiceprints.rawValue)
        XCTAssertEqual(closedRig.engine.bodyLimit(for: stranger), PhoneSyncProtocol.maxBodyBytes)
        XCTAssertEqual(closedRig.engine.refusalBeforeBody(for: stranger)?.status, 401)

        // Open gate: sealed request succeeds with 200 and gets the 4 MB route body limit.
        let meetingsRoot = tmp.appendingPathComponent("voiceprints-root", isDirectory: true)
        try FileManager.default.createDirectory(at: meetingsRoot, withIntermediateDirectories: true)
        var parity = PhoneSyncParityHost()
        parity.gate = { .open }
        parity.log = { _ in }
        parity.updateVoiceprints = { peer, merge in
            try PhoneSyncVoiceprintLedger(root: meetingsRoot).update(from: peer, merge)
        }
        let openRig = try rig(parity: parity)
        let paired = PhoneSyncHTTPRequest(
            method: "POST",
            path: PhoneSyncParityExtraRoute.voiceprints.rawValue,
            headers: ["authorization": "Bearer \(openRig.token)"]
        )
        XCTAssertEqual(openRig.engine.bodyLimit(for: paired), PhoneSyncParityExtraRoute.voiceprints.maxBodyBytes)
        XCTAssertEqual(PhoneSyncParityExtraRoute.voiceprints.maxBodyBytes, 4 * 1024 * 1024)

        let ok = try await ask(openRig, .voiceprints, Data(#"{"records":[],"selfProfiles":true}"#.utf8))
        XCTAssertEqual(ok.status, 200)
        let reply = try JSONDecoder().decode(PhoneSyncVoiceprintsResponse.self, from: ok.body)
        XCTAssertTrue(reply.records.isEmpty)
        XCTAssertEqual(reply.selfProfiles, true)
    }
}
