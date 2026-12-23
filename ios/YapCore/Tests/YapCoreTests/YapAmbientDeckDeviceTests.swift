import XCTest
@testable import YapCore

/// The Ambient deck on any device: how every paired Mac stands, which of its words may be
/// shown, what the deck's keys send it and what comes of that, and when the bars round the
/// deck are the deck's.
final class YapAmbientDeckDeviceTests: XCTestCase {
    private let studioID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let bookID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private let miniID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    private let now = Date(timeIntervalSince1970: 1_766_200_300)
    private let line = "Let's ship it on Friday."

    private func mac(_ id: UUID, _ name: String, token: String = "token", icon: String? = nil, host: String = "192.168.1.20") -> YapPairedMac {
        YapPairedMac(
            id: id, macName: name, token: token, lastHost: host,
            pairedAt: Date(timeIntervalSince1970: 1_000), iconSymbolName: icon
        )
    }

    private var macs: [YapPairedMac] {
        [mac(studioID, "Mac Studio", icon: "bolt.fill"), mac(bookID, "Raj’s MacBook Pro"), mac(miniID, "Mac mini")]
    }

    private func status(
        _ mode: YapRemoteMacSessionMode, paused: Bool = false, vault: Bool = false, updatedAt: Double = 1_766_200_300
    ) -> YapRemoteMacStatus {
        YapRemoteMacStatus(
            macName: "Mac", mode: mode, isPaused: paused, startedAt: mode.isActive ? 1_766_200_000 : nil, markCount: 2,
            vaultLocked: vault, recentLine: mode.isActive ? line : nil, updatedAt: updatedAt
        )
    }

    private func session(_ id: UUID, _ status: YapRemoteMacStatus, stale: Bool = false) -> YapRemoteMacSession {
        YapRemoteMacSession(macID: id, macName: "Mac", status: status, isStale: stale)
    }

    // MARK: - Which Device

    func testTheDeckFallsBackToThisIPhoneWhenItsMacIsGone() {
        let studio = YapAmbientDeckDevice.pairedMac(studioID)
        XCTAssertEqual(studio.resolved(among: [bookID, studioID]), studio)
        XCTAssertEqual(studio.resolved(among: [bookID]), .thisDevice)
        XCTAssertEqual(studio.resolved(among: []), .thisDevice)
        XCTAssertEqual(YapAmbientDeckDevice.thisDevice.resolved(among: [studioID]), .thisDevice)
        XCTAssertEqual(studio.macID, studioID)
        XCTAssertNil(YapAmbientDeckDevice.thisDevice.macID)
    }

    // MARK: - Every Mac, Not Only the First

    func testEveryPairedMacHasAStateOfItsOwn() {
        var board = YapPairedMacBoard()
        // Nothing asked yet: no claim is made about any of them.
        XCTAssertEqual(
            board.statuses(of: macs, sessions: [], privacyLocked: false).map(\.state), [.checking, .checking, .checking]
        )
        let meeting = session(bookID, status(.meeting))
        board.note(YapRemoteMacPollResult(sessions: [meeting], idleMacIDs: [studioID], failures: [miniID: .unreachable]), now: now)
        let all = board.statuses(of: macs, sessions: [meeting], privacyLocked: false) { $0.id == self.bookID ? .tailscale : .wifi }
        XCTAssertEqual(all.map(\.macID), [studioID, bookID, miniID], "in the order they were paired")
        XCTAssertEqual(all.map(\.state), [.standby, .meeting, .offline])
        XCTAssertEqual(all.map(\.stateLabel), ["Standby", "Recording", "Offline"])
        XCTAssertEqual(all.map(\.iconSymbolName), ["bolt.fill", "laptopcomputer", "macmini"])
        XCTAssertEqual(all.map(\.transport), [.wifi, .tailscale, .wifi])
        XCTAssertEqual(all[1].latestLine, line)
        XCTAssertEqual(all[1].elapsed(at: now), 300)
        XCTAssertNil(all[0].session)
        XCTAssertEqual(all[0].elapsed(at: now), 0)
        // One word for the pill, the whole name for the menu.
        XCTAssertEqual(all.map(\.shortName), ["Mac Studio", "MacBook Pro", "Mac mini"])
        XCTAssertEqual(all[1].name, "Raj’s MacBook Pro")
    }

    func testAStatusSaysWhichOfTheSixStatesItIs() {
        XCTAssertEqual(YapPairedMacState(session: status(.idle)), .standby)
        XCTAssertEqual(YapPairedMacState(session: status(.ambient)), .listening)
        XCTAssertEqual(YapPairedMacState(session: status(.ambient, paused: true)), .paused)
        XCTAssertEqual(YapPairedMacState(session: status(.meeting)), .meeting)
        XCTAssertEqual(YapPairedMacState(session: status(.meeting, paused: true)), .meetingPaused)
        XCTAssertEqual(YapPairedMacState.allCases.filter(\.isLive), [.listening, .meeting])
        XCTAssertEqual(YapPairedMacState.allCases.filter { !$0.isReachable }, [.checking, .offline])
    }

    func testTwoSessionsAtOnceAreBothKept() async {
        // Through the real poller: both Macs are asked, and both are listed.
        let answers = [studioID: status(.ambient), bookID: status(.meeting, paused: true)]
        let poller = YapRemoteMacSessionPoller { mac in
            guard let answer = answers[mac.id] else { throw YapComputeFailure.timeout }
            return answer
        }
        let result = await poller.poll(macs: macs, preference: YapRemoteLiveMirrorPreference(), now: now)
        var board = YapPairedMacBoard()
        board.note(result, now: now)
        let all = board.statuses(of: macs, sessions: result.sessions, privacyLocked: false)
        XCTAssertEqual(all.map(\.state), [.listening, .meetingPaused, .offline])
        XCTAssertEqual(all[2].failure, .timeout)
    }

    func testOneMissedAnswerIsNotAMacGoneOffline() {
        var board = YapPairedMacBoard(grace: 20)
        func state() -> YapPairedMacState { board.statuses(of: [macs[0]], sessions: [], privacyLocked: false)[0].state }
        let missed = YapRemoteMacPollResult(failures: [studioID: .unreachable])
        board.note(YapRemoteMacPollResult(idleMacIDs: [studioID]), now: now)
        board.note(missed, now: now.addingTimeInterval(5))
        XCTAssertEqual(state(), .standby)
        board.note(missed, now: now.addingTimeInterval(21))
        XCTAssertEqual(state(), .offline)
        // It answers a control between two rounds: it is back.
        board.noteAnswer(from: studioID, now: now.addingTimeInterval(22))
        XCTAssertEqual(state(), .standby)
        // A token it refuses is not a lost answer.
        board.note(YapRemoteMacPollResult(failures: [studioID: .unauthorized]), now: now.addingTimeInterval(23))
        XCTAssertEqual(state(), .offline)
    }

    func testAMacThatCannotBeControlledSaysWhy() {
        var board = YapPairedMacBoard()
        board.note(YapRemoteMacPollResult(failures: [studioID: .unsupported]), now: now)
        let old = board.statuses(of: [macs[0]], sessions: [], privacyLocked: false)[0]
        XCTAssertEqual(old.stateLabel, "Needs Update")
        XCTAssertEqual(old.placeholder, "Update Yap on Mac Studio first")
        let unpaired = board.statuses(of: [mac(bookID, "MacBook Pro", token: "")], sessions: [], privacyLocked: false)[0]
        XCTAssertEqual(unpaired.state, .offline)
        XCTAssertEqual(unpaired.stateLabel, "Not Paired")
    }

    func testAClockTickIsNotAChange() {
        let board = YapPairedMacBoard()
        func one(_ status: YapRemoteMacStatus) -> YapPairedMacLiveStatus {
            board.statuses(of: [macs[0]], sessions: [session(studioID, status)], privacyLocked: false)[0]
        }
        XCTAssertTrue(one(status(.meeting)).showsSame(as: one(status(.meeting, updatedAt: 1_766_200_309))))
        XCTAssertFalse(one(status(.meeting)).showsSame(as: one(status(.meeting, paused: true))))
        XCTAssertFalse(one(status(.meeting)).showsSame(as: board.statuses(of: [macs[0]], sessions: [], privacyLocked: false)[0]))
    }

    // MARK: - Nothing That Was Said

    func testPrivacyLockAndTheMacsVaultHideEveryWord() throws {
        let board = YapPairedMacBoard()
        for (locked, vault) in [(true, false), (false, true), (true, true)] {
            let said = session(studioID, status(.meeting, vault: vault))
            let shown = board.statuses(of: [macs[0]], sessions: [said], privacyLocked: locked)[0]
            XCTAssertTrue(shown.hidesWords)
            XCTAssertNil(shown.latestLine)
            // Not only not shown: it is not in what is handed on.
            XCTAssertNil(shown.session?.status.recentLine)
            XCTAssertFalse("\(shown)".contains("Friday"))
            // What it is doing, for how long, and its controls stay.
            XCTAssertEqual(shown.state, .meeting)
            XCTAssertEqual(shown.elapsed(at: now), 300)
            XCTAssertEqual(shown.placeholder, locked ? "Hidden by Privacy Lock" : "Locked on Mac Studio")
        }
        let open = board.statuses(of: [macs[0]], sessions: [session(studioID, status(.meeting))], privacyLocked: false)[0]
        XCTAssertFalse(open.hidesWords)
        XCTAssertEqual(open.latestLine, line)
    }

    func testCatchUpIsNeverAskedForUnderALock() throws {
        let model = try source("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(model.contains("guard mac.state.canCatchUp, !mac.hidesWords, !settings.privacyLockEnabled else { return }"))
        let deck = try source("Yap/Views/YapAmbientDeckView.swift")
        XCTAssertTrue(deck.contains("isEnabled: isFree && state.canCatchUp && !mac.hidesWords,"))
        let service = try source("Yap/Services/YapRemoteMacSessionService.swift")
        XCTAssertTrue(service.contains("known.status.vaultLocked {\n            return .fromPairedComputer("))
        XCTAssertTrue(service.contains("if !hidesWords(of: macID), await sendAction(.catchUp"))
    }

    // MARK: - The Keys

    func testWhatTheDecksKeysSendInEachState() {
        let expected: [(YapPairedMacState, YapRemoteMacActionKind?, String, YapRemoteMacActionKind?, String)] = [
            (.checking, nil, "Listen", nil, "Record"),
            (.offline, nil, "Listen", nil, "Record"),
            (.standby, .startAmbient, "Listen", .startMeeting, "Record"),
            (.listening, .stopSession, "Stop", .startMeeting, "Record"),
            (.paused, .togglePause, "Resume", .startMeeting, "Record"),
            (.meeting, .stopSession, "Stop", .togglePause, "Pause"),
            (.meetingPaused, .stopSession, "Stop", .togglePause, "Resume"),
        ]
        XCTAssertEqual(Set(expected.map(\.0)), Set(YapPairedMacState.allCases))
        for (state, listen, listenTitle, record, recordTitle) in expected {
            XCTAssertEqual(state.listenAction, listen, state.rawValue)
            XCTAssertEqual(state.listenTitle, listenTitle, state.rawValue)
            XCTAssertEqual(state.recordAction, record, state.rawValue)
            XCTAssertEqual(state.recordTitle, recordTitle, state.rawValue)
        }
        XCTAssertEqual(YapPairedMacState.allCases.filter(\.canMark), [.listening, .meeting])
        XCTAssertEqual(YapPairedMacState.allCases.filter(\.canCatchUp), [.listening, .paused, .meeting, .meetingPaused])
    }

    func testAKeyDrawnForAnotherStateIsNotSent() {
        // Paused from its own menu a moment ago: "Pause" would resume it.
        XCTAssertFalse(YapPairedMacState.meetingPaused.stillMeans(.togglePause, drawnFor: .meeting))
        XCTAssertTrue(YapPairedMacState.meeting.stillMeans(.togglePause, drawnFor: .meeting))
        // Stop was for Ambient Listening; a meeting has begun since.
        XCTAssertFalse(YapPairedMacState.meeting.stillMeans(.stopSession, drawnFor: .listening))
        XCTAssertFalse(YapPairedMacState.standby.stillMeans(.stopSession, drawnFor: .listening))
        XCTAssertTrue(YapPairedMacState.paused.stillMeans(.stopSession, drawnFor: .listening))
        XCTAssertFalse(YapPairedMacState.listening.stillMeans(.startAmbient, drawnFor: .standby))
        XCTAssertTrue(YapPairedMacState.standby.stillMeans(.startAmbient, drawnFor: .standby))
        XCTAssertFalse(YapPairedMacState.meeting.stillMeans(.startMeeting, drawnFor: .standby))
        XCTAssertTrue(YapPairedMacState.listening.stillMeans(.startMeeting, drawnFor: .listening))
    }

    // MARK: - startAmbient

    private final class Transport: YapSyncTransport, @unchecked Sendable {
        let status: Int
        let body: String
        private let lock = NSLock()
        private var bodies: [Data] = []
        init(_ status: Int, _ body: String) { self.status = status; self.body = body }
        var sent: [Data] { lock.lock(); defer { lock.unlock() }; return bodies }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            record(request.body)
            return YapHTTPResponse(status: status, body: Data(body.utf8))
        }

        private func record(_ data: Data) { lock.lock(); bodies.append(data); lock.unlock() }
    }

    private func outcome(_ transport: Transport, _ action: YapRemoteMacActionKind = .startAmbient) async -> YapRemoteMacActionOutcome {
        do {
            return YapRemoteMacActionOutcome(answer: try await YapRemoteMacAPI(transport: transport).sendRemoteAction(action, to: macs[0]))
        } catch {
            return YapRemoteMacActionOutcome(failure: YapMacComputeAPI.failure(for: error), of: action)
        }
    }

    func testStartAmbientIsSentAsTheMacReadsIt() async throws {
        let transport = Transport(200, #"{"ok":true,"message":"Ambient started.","status":{"mode":"ambient","startedAt":9}}"#)
        let done = await outcome(transport)
        XCTAssertEqual(done, .done)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(transport.sent.first)) as? [String: Any])
        XCTAssertEqual(body as? [String: String], ["action": "startAmbient"], "and no window with it")
        XCTAssertNil(done.toast(for: .startAmbient, macName: "Mac Studio"), "the deck shows it")
    }

    func testAnOlderMacIsAShortToastAndNotAnError() async {
        // What a Mac from before `startAmbient` answers (`PhoneSyncRemote.swift`), and one
        // from before all of it.
        for old in [Transport(400, #"{"error":"Unknown action"}"#), Transport(404, #"{"error":"Not found"}"#)] {
            let result = await outcome(old)
            XCTAssertEqual(result, .unsupported)
            XCTAssertEqual(result.toast(for: .startAmbient, macName: "MacBook Pro"), "Update Yap on MacBook Pro first")
        }
        // A 400 to an action it has always had is something else.
        let odd = await outcome(Transport(400, "{}"), .markMoment)
        XCTAssertEqual(odd, .failed(.server(400)))
    }

    func testWhatAToastSays() async {
        let declined = await outcome(Transport(200, #"{"ok":false,"message":"Microphone access is off."}"#))
        XCTAssertEqual(declined.toast(for: .startAmbient, macName: "Mac mini"), "Microphone access is off.")
        let long = YapRemoteMacActionOutcome.declined(String(repeating: "word ", count: 30))
        XCTAssertEqual(long.toast(for: .startAmbient, macName: "Mac mini"), "Mac mini couldn’t do that")
        XCTAssertEqual(YapRemoteMacActionOutcome.done.toast(for: .markMoment, macName: "Mac"), "Moment Marked")
        XCTAssertNil(YapRemoteMacActionOutcome.alreadySo.toast(for: .togglePause, macName: "Mac"))
        for failure in [YapComputeFailure.unreachable, .timeout, .busy, .unauthorized, .badResponse, .server(500)] {
            let toast = YapRemoteMacActionOutcome.failed(failure).toast(for: .startMeeting, macName: "Mac Studio")
            XCTAssertLessThanOrEqual(toast?.count ?? 99, YapRemoteMacActionOutcome.longestReason, "\(failure)")
        }
    }

    // MARK: - Between a Control and the Next Round

    /// What a Mac says when it is asked, what this iPhone's Privacy Lock is, and something to
    /// do while the Mac is still answering.
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var storedAnswer: Result<YapRemoteMacStatus, YapComputeFailure>
        private var storedLocked = false
        private var storedMeanwhile: (@Sendable () async -> Void)?
        init(_ answer: Result<YapRemoteMacStatus, YapComputeFailure>) { storedAnswer = answer }

        var answer: Result<YapRemoteMacStatus, YapComputeFailure> {
            get { lock.withLock { storedAnswer } }
            set { lock.withLock { storedAnswer = newValue } }
        }
        var isLocked: Bool {
            get { lock.withLock { storedLocked } }
            set { lock.withLock { storedLocked = newValue } }
        }
        var meanwhile: (@Sendable () async -> Void)? {
            get { lock.withLock { storedMeanwhile } }
            set { lock.withLock { storedMeanwhile = newValue } }
        }
    }

    private func poller(_ asked: Asked) -> YapRemoteMacSessionPoller {
        YapRemoteMacSessionPoller(grace: 20, privacyLocked: { asked.isLocked }) { _ in
            let answer = asked.answer
            await asked.meanwhile?()
            return try answer.get()
        }
    }

    private func round(_ poller: YapRemoteMacSessionPoller, after seconds: TimeInterval) async -> YapRemoteMacPollResult {
        await poller.poll(macs: [macs[0]], preference: YapRemoteLiveMirrorPreference(), now: now.addingTimeInterval(seconds))
    }

    func testAStartedSessionOutlivesTheRoundThatTimesOutAfterIt() async {
        let asked = Asked(.success(status(.idle)))
        let poller = poller(asked)
        var board = YapPairedMacBoard()
        func state(_ result: YapRemoteMacPollResult, after seconds: TimeInterval) -> YapPairedMacState {
            board.note(result, now: now.addingTimeInterval(seconds))
            return board.statuses(of: [macs[0]], sessions: result.sessions, privacyLocked: false)[0].state
        }
        let before = await round(poller, after: 0)
        XCTAssertEqual(state(before, after: 0), .standby)

        // Listen: the Mac says it is listening, and then misses the next round.
        await poller.note(session(studioID, status(.ambient)), generation: poller.beginControl(), at: now.addingTimeInterval(1))
        board.noteAnswer(from: studioID, now: now.addingTimeInterval(1))
        asked.answer = .failure(.timeout)
        let missed = await round(poller, after: 2)
        XCTAssertEqual(state(missed, after: 2), .listening, "one lost answer is not a Mac that stopped")
        XCTAssertEqual(missed.sessions.first?.isStale, true)
        // For the grace, counted from the control's answer, and no longer.
        let last = await round(poller, after: 21)
        XCTAssertEqual(state(last, after: 21), .listening)
        let over = await round(poller, after: 22)
        XCTAssertEqual(state(over, after: 22), .offline)
    }

    func testAStoppedSessionDoesNotComeBackWithARoundThatTimesOut() async {
        let asked = Asked(.success(status(.ambient)))
        let poller = poller(asked)
        let before = await round(poller, after: 0)
        XCTAssertEqual(before.sessions.count, 1)
        await poller.note(session(studioID, status(.idle)), generation: poller.beginControl(), at: now.addingTimeInterval(1))
        asked.answer = .failure(.timeout)
        let missed = await round(poller, after: 2)
        XCTAssertTrue(missed.sessions.isEmpty)
    }

    func testARoundAlreadyUnderWayDoesNotUndoAControl() async {
        // The round asked while nothing was running, and is answered after Listen was.
        let asked = Asked(.success(status(.idle)))
        let poller = poller(asked)
        let started = session(studioID, status(.ambient))
        asked.meanwhile = { [now] in await poller.note(started, generation: poller.beginControl(), at: now.addingTimeInterval(1)) }
        let crossed = await round(poller, after: 0)
        XCTAssertEqual(crossed.sessions.map(\.status.mode), [.ambient])
        XCTAssertTrue(crossed.idleMacIDs.isEmpty)
        // Nor does it take away what the next round falls back on.
        asked.meanwhile = nil
        asked.answer = .failure(.timeout)
        let missed = await round(poller, after: 2)
        XCTAssertEqual(missed.sessions.map(\.status.mode), [.ambient])
        // A round that began after the control is believed.
        asked.answer = .success(status(.idle))
        let ended = await round(poller, after: 4)
        XCTAssertTrue(ended.sessions.isEmpty)
        XCTAssertEqual(ended.idleMacIDs, [studioID])
    }

    func testALockThatComesOnWhileAMacAnswersTakesItsWords() async {
        let asked = Asked(.success(status(.idle)))
        let poller = poller(asked)
        // Sent unlocked, so the answer was read with its line in it. The lock is on by the
        // time it is taken in, and off again before the next round, which times out.
        asked.isLocked = true
        await poller.note(session(studioID, status(.ambient)), generation: poller.beginControl(), at: now)
        asked.isLocked = false
        asked.answer = .failure(.timeout)
        let control = await round(poller, after: 2)
        XCTAssertEqual(control.sessions.first?.status.mode, .ambient)
        XCTAssertNil(control.sessions.first?.status.recentLine)

        // The same for a round.
        asked.answer = .success(status(.ambient))
        asked.meanwhile = { asked.isLocked = true }
        let polled = await round(poller, after: 4)
        XCTAssertEqual(polled.sessions.first?.status.mode, .ambient)
        XCTAssertNil(polled.sessions.first?.status.recentLine)
    }

    func testALockTurnedOnAndOffBetweenRoundsTakesTheWordsKept() async {
        let asked = Asked(.success(status(.ambient)))
        let poller = poller(asked)
        let open = await round(poller, after: 0)
        XCTAssertEqual(open.sessions.first?.status.recentLine, line)
        await poller.forgetWords()
        asked.answer = .failure(.timeout)
        let missed = await round(poller, after: 2)
        XCTAssertEqual(missed.sessions.first?.status.mode, .ambient)
        XCTAssertNil(missed.sessions.first?.status.recentLine)
    }

    /// Things that happened, for two Macs to wait on each other.
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: Set<String> = []
        func add(_ event: String) { lock.withLock { _ = seen.insert(event) } }
        func has(_ event: String) -> Bool { lock.withLock { seen.contains(event) } }
        /// Gives up after `seconds`: a poller that never does the thing fails on what it kept.
        func wait(for event: String, seconds: Double = 30) async {
            let end = Date().addingTimeInterval(seconds)
            while !has(event), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
        }
    }

    func testAMacThatAnswersUnderTheLockKeepsNoWordsWhenAnotherAnswersAfterIt() async {
        // Both are asked with the lock off. The Studio answers with it on, and the MacBook
        // holds the round open until it is off again.
        let events = Events()
        let poller = YapRemoteMacSessionPoller(grace: 20, privacyLocked: {
            let locked = events.has("locked") && !events.has("unlocked")
            if locked { events.add("read under the lock") }
            return locked
        }) { [studioID, line] mac in
            if mac.id == studioID {
                await events.wait(for: "MacBook asked")
                events.add("locked")
            } else {
                events.add("MacBook asked")
                await events.wait(for: "unlocked")
            }
            return YapRemoteMacStatus(macName: mac.macName, mode: .ambient, startedAt: 1_766_200_000, recentLine: line)
        }
        let both = Array(macs.prefix(2))
        async let round = poller.poll(macs: both, preference: YapRemoteLiveMirrorPreference(), now: now)
        await events.wait(for: "read under the lock", seconds: 5)
        events.add("unlocked")
        let result = await round
        XCTAssertEqual(result.sessions.map(\.macID), [studioID, bookID])
        XCTAssertNil(result.sessions.first?.status.recentLine, "it answered under the lock")
        XCTAssertEqual(result.sessions.last?.status.recentLine, line, "asked and answered with the lock off")
    }

    func testALockThatIsOnForPartOfARoundTakesTheWordsKeptFromBefore() async {
        let asked = Asked(.success(status(.ambient)))
        let poller = poller(asked)
        let open = await round(poller, after: 0)
        XCTAssertEqual(open.sessions.first?.status.recentLine, line)
        // On when the Mac is asked, off by the time it has failed to answer.
        asked.isLocked = true
        asked.answer = .failure(.timeout)
        asked.meanwhile = { asked.isLocked = false }
        let missed = await round(poller, after: 2)
        XCTAssertEqual(missed.sessions.first?.isStale, true)
        XCTAssertNil(missed.sessions.first?.status.recentLine)
    }

    func testALateAnswerToAnEarlierControlDoesNotUndoALaterOne() async {
        let asked = Asked(.failure(.timeout))
        let poller = poller(asked)
        let listen = poller.beginControl()
        let stop = poller.beginControl()
        XCTAssertLessThan(listen, stop)
        // Stop is answered first, and then the Listen that was pressed before it.
        let stopped = await poller.note(session(studioID, status(.idle)), generation: stop, at: now)
        XCTAssertNotNil(stopped)
        let late = await poller.note(session(studioID, status(.ambient)), generation: listen, at: now.addingTimeInterval(1))
        XCTAssertNil(late)
        let missed = await round(poller, after: 2)
        XCTAssertTrue(missed.sessions.isEmpty, "the session that was stopped is not back")
        // Another Mac's controls are its own.
        let other = await poller.note(session(bookID, status(.ambient)), generation: listen, at: now)
        XCTAssertNotNil(other)
        // And the next Listen counts.
        let again = await poller.note(
            session(studioID, status(.ambient)), generation: poller.beginControl(), at: now.addingTimeInterval(3)
        )
        XCTAssertNotNil(again)
        let kept = await round(poller, after: 4)
        XCTAssertEqual(kept.sessions.map(\.status.mode), [.ambient])
    }

    /// That the service does all this is tested on it (`ios/YapRemoteMacTests`), on a
    /// simulator. This holds the lines that matter where every run of the tests sees them.
    func testTheServiceTellsThePollerAndReadsTheLockLast() throws {
        let service = try source("Yap/Services/YapRemoteMacSessionService.swift")
        XCTAssertTrue(service.contains("let kept = await poller.note(session, generation: generation)"))
        // Both ways a control is sent take its number before the request is made.
        XCTAssertEqual(service.components(separatedBy: "let generation = poller.beginControl()\n        do {").count - 1, 2)
        XCTAssertTrue(service.contains("replaceSessions(with: pauseClock.settle(withoutHiddenWords(next)))"))
        XCTAssertTrue(service.contains("let found = pauseClock.settle(withoutHiddenWords(answered))"))
        XCTAssertTrue(service.contains("Task { [poller] in await poller.forgetWords() }"))
    }

    // MARK: - The Bars

    func testTheBarsAreTheDecksOnlyWhileItIsAgainstThem() {
        func edges(_ offset: Double) -> YapDeckEdges {
            YapDeckEdges(offset: offset, viewport: 674, deckHeight: 674, lip: 24)
        }
        XCTAssertEqual(edges(0), YapDeckEdges(coversTop: true, coversBottom: true))
        XCTAssertEqual(edges(-120), YapDeckEdges(coversTop: true, coversBottom: true), "pulled down")
        // Its foot has come up off the tab bar.
        XCTAssertEqual(edges(40), YapDeckEdges(coversTop: true, coversBottom: false))
        XCTAssertEqual(edges(600), YapDeckEdges(coversTop: true, coversBottom: false))
        // It is gone.
        XCTAssertEqual(edges(700), YapDeckEdges(coversTop: false, coversBottom: false))
        XCTAssertEqual(edges(9_000), YapDeckEdges(coversTop: false, coversBottom: false))
        // Each bar changes hands once in a whole scroll down, however fine the steps.
        let all = stride(from: -200.0, through: 3_000, by: 0.5).map(edges)
        XCTAssertEqual(zip(all, all.dropFirst()).filter { $0 != $1 }.count, 2)
        // A deck taller than the page (iPhone SE) holds the tab bar until its foot is in.
        XCTAssertTrue(YapDeckEdges(offset: 60, viewport: 400, deckHeight: 470, lip: 24).coversBottom)
        // Not measured yet is a page that has just opened.
        XCTAssertEqual(YapDeckEdges(offset: 0, viewport: 674, deckHeight: 0), YapDeckEdges())
        XCTAssertEqual(YapDeckEdges(offset: .nan, viewport: 674, deckHeight: 674), YapDeckEdges())
    }

    func testNoScrollOffsetIsKeptInTheViews() throws {
        let kit = try source("Yap/Views/YapDeckKit.swift")
        XCTAssertTrue(kit.contains("content.onScrollGeometryChange(for: YapDeckEdges.self)"))
        XCTAssertTrue(kit.contains("@State private var edges = YapDeckEdges()"))
        let tab = try source("Yap/Views/AmbientTabView.swift")
        XCTAssertTrue(tab.contains(".yapDeckScrollBars(deck,"))
        XCTAssertFalse(tab.contains(".yapDeckBars(deck)"))
        XCTAssertFalse(tab.contains("contentOffset"))
        XCTAssertTrue(tab.contains("remote.macID != model.ambientDeckDevice.macID"), "no card for the Mac on the deck")
    }

    // MARK: - Console, Journal, Dock

    /// The console is a few lines high: the navigation bar is the housing's until it has gone
    /// by, and the tab bar would never be, which is why the page with a dock holds it.
    func testAShortConsoleHoldsTheTopBarUntilItHasGoneBy() {
        func edges(_ offset: Double) -> YapDeckEdges {
            YapDeckEdges(offset: offset, viewport: 674, deckHeight: 114, lip: 24)
        }
        XCTAssertEqual(edges(0), YapDeckEdges(coversTop: true, coversBottom: false))
        XCTAssertEqual(edges(120), YapDeckEdges(coversTop: true, coversBottom: false))
        XCTAssertEqual(edges(130), YapDeckEdges(coversTop: false, coversBottom: false))
    }

    func testTheAmbientTabIsAConsoleAJournalAndADock() throws {
        let tab = try source("Yap/Views/AmbientTabView.swift")
        XCTAssertTrue(tab.contains("deckHeight: deckHeight, holdsTabBar: true)"))
        // The dock is inside the bars: the housing goes on from it under the tab bar.
        let dock = try XCTUnwrap(tab.range(of: ".safeAreaInset(edge: .bottom, spacing: 0) { dock }"))
        let bars = try XCTUnwrap(tab.range(of: ".yapDeckScrollBars(deck,"))
        XCTAssertLessThan(dock.lowerBound, bars.lowerBound)
        // Nothing makes the console as tall as the screen: the day begins under it.
        let deck = try source("Yap/Views/YapAmbientDeckView.swift")
        XCTAssertFalse(tab.contains("viewportHeight"))
        XCTAssertFalse(deck.contains("viewportHeight"))
        for id in [
            "ambient_search_button", "ambient_search_field", "ambient_status_message", "ambient_lock_banner",
            "ambient_privacy_lock_toggle", "ambient_open_settings", "ambient_more_menu", "ambient_rail",
        ] {
            XCTAssertTrue(tab.contains("\"\(id)\""), id)
        }
        for id in [
            "ambient_deck", "ambient_deck_status", "ambient_deck_clock", "ambient_deck_counts", "ambient_deck_live_line",
            "ambient_deck_visual", "ambient_deck_link", "ambient_route", "ambient_device_switcher", "ambient_dock",
            "ambient_toggle_button", "ambient_open_meeting_button", "ambient_mac_toggle_button", "ambient_mark_moment_button",
            "ambient_snap_button", "ambient_open_catchup_button", "ambient_rec_meeting_button",
        ] {
            XCTAssertTrue(deck.contains("\"\(id)\""), id)
        }
        let rows = try source("Yap/Views/AmbientTimelineRows.swift")
        for id in ["ambient_row_bookmark", "ambient_visual_sync", "ambient_meeting_row", "ambient_meeting_open", "ambient_quiet_row"] {
            XCTAssertTrue(rows.contains("\"\(id)\""), id)
        }
    }

    /// Why nothing is being heard was only said on a pane with no lines on it, and there
    /// nearly always were some.
    func testAPausedConsoleSaysWhyWhateverElseIsOnIt() throws {
        let deck = try source("Yap/Views/YapAmbientDeckView.swift")
        XCTAssertTrue(deck.contains("\"Paused · the microphone is in use elsewhere\""))
        let start = try XCTUnwrap(deck.range(of: "private var conversation: some View {"))
        let end = try XCTUnwrap(deck[start.upperBound...].range(of: "private var turns: some View {"))
        let pane = deck[start.upperBound..<end.lowerBound]
        let reason = try XCTUnwrap(pane.range(of: "pauseLine"))
        let lines = try XCTUnwrap(pane.range(of: "if data.lines.isEmpty {"))
        XCTAssertLessThan(reason.lowerBound, lines.lowerBound)
        // One view hears the meter: five readings a second redraw a strip, not the console.
        XCTAssertEqual(deck.components(separatedBy: "@ObservedObject private var meter").count - 1, 1)
        XCTAssertFalse(deck.contains("repeatForever"))
    }

    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }
}
