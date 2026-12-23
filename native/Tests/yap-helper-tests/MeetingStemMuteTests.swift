import XCTest
@testable import yap_helper

/// A squeeze of an AirPods stem mutes the user's own mic track, and nothing else.
final class MeetingStemMuteTests: XCTestCase {
    /// macOS as `AVAudioApplication` is: it refuses to mute before there is a handler, and
    /// calls the handler for what it is told as for a squeeze, also when that changes nothing.
    private final class FakeSystem: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable (Bool) -> Bool)?
        private var muted = false
        private let answers: Answers
        private var held: [Bool] = []

        /// When the handler is called for what `setMuted` was told. macOS 27 does it before
        /// `setMuted` returns, and promises nothing.
        enum Answers { case atOnce, whenLetGo, never }

        init(answers: Answers = .atOnce) {
            self.answers = answers
        }

        /// How often macOS was called at all, in any way.
        var calls: Int { lock.withLock { callCount } }
        private var callCount = 0
        /// What `setMuted` was told, in order.
        var told: [Bool] { lock.withLock { toldSoFar } }
        private var toldSoFar: [Bool] = []
        private func count() { lock.withLock { callCount += 1 } }

        var isMuted: Bool { lock.withLock { muted } }
        var hasHandler: Bool { lock.withLock { handler != nil } }

        var system: MeetingStemMute.System {
            .init(
                setHandler: { new in
                    self.count()
                    self.lock.withLock { self.handler = new }
                },
                setMuted: {
                    self.count()
                    let on = $0
                    self.lock.withLock { self.toldSoFar.append(on) }
                    try self.tell(on)
                },
                isMuted: {
                    self.count()
                    return self.isMuted
                }
            )
        }

        /// How often `setMuted` is still to be refused.
        var refusals: Int {
            get { lock.withLock { refusalsLeft } }
            set { lock.withLock { refusalsLeft = newValue } }
        }
        private var refusalsLeft = 0

        private func tell(_ on: Bool) throws {
            let isRefused = lock.withLock {
                guard refusalsLeft > 0 else { return false }
                refusalsLeft -= 1
                return true
            }
            if isRefused { throw NSError(domain: NSOSStatusErrorDomain, code: -50) }
            guard answers != .atOnce else { return try set(on) }
            try lock.withLock {
                guard handler != nil else { throw NSError(domain: NSOSStatusErrorDomain, code: -50) }
                muted = on
                if answers == .whenLetGo { held.append(on) }
            }
        }

        /// Gives one of the answers held back, on a thread of macOS's own.
        func letGo(_ index: Int = 0) {
            let (handler, answer) = lock.withLock { (self.handler, held.remove(at: index)) }
            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                _ = handler?(answer)
                done.signal()
            }
            done.wait()
        }

        /// Muted by something other than Yap, and Yap is not told.
        func muteFromOutside() { lock.withLock { muted = true } }

        var heldAnswers: Int { lock.withLock { held.count } }

        func set(_ on: Bool) throws {
            guard let handler = lock.withLock({ self.handler }) else {
                throw NSError(domain: NSOSStatusErrorDomain, code: -50)
            }
            lock.withLock { muted = on }
            XCTAssertTrue(handler(on))
        }
    }

    /// Up once for each time it is set.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var isUp = false

        func set() { lock.withLock { isUp = true } }
        func take() -> Bool {
            lock.withLock {
                defer { isUp = false }
                return isUp
            }
        }
    }

    private func settleMain() {
        let done = expectation(description: "main")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    func testASqueezeSilencesTheMicTrackAndKeepsCallAudio() throws {
        let fake = FakeSystem()
        let stem = MeetingStemMute(system: fake.system, mode: .privacyMute)
        let gate = CollabSourceZeroGate() // Not armed: a meeting recorded alone.
        var shown: [Bool] = []
        stem.begin(gate: gate, onChange: { muted, _ in shown.append(muted) })
        stem.waitForSystem()
        settleMain()
        shown = [] // It began unmuted.

        try fake.set(true)
        var mic: [Float] = [0.3, -0.2]
        var call: [Float] = [0.5, 0.1]
        XCTAssertTrue(gate.apply(&mic), "before the UI has heard of it")
        XCTAssertFalse(gate.applyRoomPause(&call))
        XCTAssertEqual(mic, [0, 0])
        XCTAssertEqual(call, [0.5, 0.1])
        settleMain()
        XCTAssertEqual(shown, [true])

        try fake.set(false)
        settleMain()
        XCTAssertEqual(shown, [true, false])
        XCTAssertFalse(gate.shouldZero(now: ProcessInfo.processInfo.systemUptime + 1))
    }

    func testMutingInYapReachesTheAirPodsAndTheEndLeavesNothingMuted() throws {
        let fake = FakeSystem()
        let stem = MeetingStemMute(system: fake.system, mode: .privacyMute)
        var shown: [Bool] = []
        stem.setMuted(true)
        stem.waitForSystem()
        XCTAssertFalse(fake.isMuted, "nothing is being recorded")

        stem.begin(gate: CollabSourceZeroGate(), onChange: { muted, _ in shown.append(muted) })
        stem.waitForSystem()
        settleMain()
        shown = []
        stem.setMuted(true)
        stem.waitForSystem()
        XCTAssertTrue(fake.isMuted)
        settleMain()
        XCTAssertEqual(shown, [true])

        stem.end()
        stem.waitForSystem()
        settleMain()
        XCTAssertFalse(fake.isMuted)
        XCTAssertFalse(fake.hasHandler)
        XCTAssertEqual(shown, [true], "the meeting that is over is told nothing more")

        var next: [Bool] = []
        stem.begin(gate: CollabSourceZeroGate(), onChange: { muted, _ in next.append(muted) })
        stem.waitForSystem()
        settleMain()
        next = []
        try fake.set(true)
        settleMain()
        XCTAssertEqual(next, [true])
        XCTAssertEqual(shown, [true])
        stem.end()
        stem.waitForSystem()
    }

    /// A squeeze during the first recording is held up after it was found to be that recording's
    /// and before it reaches the gate. By the time it goes on, the second recording is on.
    func testASqueezeHeldUpInOneRecordingNeverReachesTheNext() throws {
        for squeeze in [true, false] {
            let fake = FakeSystem()
            let gate = CollabSourceZeroGate()
            let heldUp = DispatchSemaphore(value: 0)
            let goOn = DispatchSemaphore(value: 0)
            let isHolding = Flag()
            let stem = MeetingStemMute(system: fake.system, mode: .privacyMute, willSilence: { _ in
                guard isHolding.take() else { return }
                heldUp.signal()
                goOn.wait()
            })
            var first: [Bool] = []
            var second: [Bool] = []
            stem.begin(gate: gate, onChange: { muted, _ in first.append(muted) })
            stem.waitForSystem()
            if !squeeze { try fake.set(true) }
            settleMain()
            first = []

            isHolding.set()
            let returned = expectation(description: "the squeeze has returned")
            Thread.detachNewThread {
                do { try fake.set(squeeze) } catch { XCTFail("\(error)") }
                returned.fulfill()
            }
            XCTAssertEqual(heldUp.wait(timeout: .now() + 30), .success)

            stem.end()
            stem.begin(gate: gate, onChange: { muted, _ in second.append(muted) })
            stem.waitForSystem()
            // The second recording is muted by its own user, or not: the opposite of the squeeze.
            if !squeeze { try fake.set(true) }
            settleMain()
            second = []

            goOn.signal()
            wait(for: [returned], timeout: 30)
            settleMain()
            let later = ProcessInfo.processInfo.systemUptime + 1
            XCTAssertEqual(gate.shouldZero(now: later), !squeeze, "the second recording's mic is as it was")
            XCTAssertEqual(first, [])
            XCTAssertEqual(second, [])

            // And its own squeezes still work.
            try fake.set(!fake.isMuted)
            XCTAssertEqual(gate.shouldZero(now: later), fake.isMuted)
            stem.end()
            stem.waitForSystem()
            XCTAssertFalse(gate.shouldZero(now: later))
        }
    }

    /// Two squeezes of one recording: the first is held up before it reaches the gate, and goes
    /// on once the second is through.
    func testASqueezeHeldUpBehindALaterOneOfTheSameRecordingIsDropped() throws {
        for heldUpMutes in [true, false] {
            let fake = FakeSystem()
            let gate = CollabSourceZeroGate()
            let heldUp = DispatchSemaphore(value: 0)
            let goOn = DispatchSemaphore(value: 0)
            let isHolding = Flag()
            let stem = MeetingStemMute(system: fake.system, mode: .privacyMute, willSilence: { _ in
                guard isHolding.take() else { return }
                heldUp.signal()
                goOn.wait()
            })
            var shown: [Bool] = []
            stem.begin(gate: gate, onChange: { muted, _ in shown.append(muted) })
            stem.waitForSystem()
            if !heldUpMutes { try fake.set(true) }
            settleMain()
            shown = []

            isHolding.set()
            let returned = expectation(description: "the first squeeze has returned")
            Thread.detachNewThread {
                do { try fake.set(heldUpMutes) } catch { XCTFail("\(error)") }
                returned.fulfill()
            }
            XCTAssertEqual(heldUp.wait(timeout: .now() + 30), .success)
            try fake.set(!heldUpMutes)
            settleMain()

            goOn.signal()
            wait(for: [returned], timeout: 30)
            settleMain()
            let later = ProcessInfo.processInfo.systemUptime + 1
            XCTAssertEqual(fake.isMuted, !heldUpMutes)
            XCTAssertEqual(gate.shouldZero(now: later), !heldUpMutes, "the mic is as the later squeeze left it")
            XCTAssertEqual(shown, [!heldUpMutes], "and so is what the UI and the room are told")
            stem.end()
            stem.waitForSystem()
        }
    }

    /// The Mute chip is pressed while a squeeze is held up.
    func testASqueezeHeldUpBehindTheMuteChipIsDropped() throws {
        let fake = FakeSystem()
        let gate = CollabSourceZeroGate()
        let heldUp = DispatchSemaphore(value: 0)
        let goOn = DispatchSemaphore(value: 0)
        let isHolding = Flag()
        let stem = MeetingStemMute(system: fake.system, mode: .privacyMute, willSilence: { _ in
            guard isHolding.take() else { return }
            heldUp.signal()
            goOn.wait()
        })
        var state = MeetingMuteState()
        state.begin(at: stem.begin(gate: gate, onChange: { _ = state.apply($0, at: $1) }))
        stem.waitForSystem()
        XCTAssertTrue(state.apply(true, at: try XCTUnwrap(stem.setMuted(true))))
        XCTAssertTrue(gate.shouldZero(), "at once")
        stem.waitForSystem()
        settleMain()

        isHolding.set()
        let returned = expectation(description: "the squeeze has returned")
        Thread.detachNewThread {
            do { try fake.set(false) } catch { XCTFail("\(error)") }
            returned.fulfill()
        }
        XCTAssertEqual(heldUp.wait(timeout: .now() + 30), .success)
        _ = state.apply(true, at: try XCTUnwrap(stem.setMuted(true)))
        stem.waitForSystem()
        goOn.signal()
        wait(for: [returned], timeout: 30)
        settleMain()
        XCTAssertTrue(fake.isMuted)
        XCTAssertTrue(gate.shouldZero(now: ProcessInfo.processInfo.systemUptime + 1))
        XCTAssertTrue(state.isMuted)
        stem.end()
        stem.waitForSystem()
    }

    /// macOS answers a press of the Mute chip with a call of its own. When that is held up, it
    /// does not undo the next press.
    func testTheAnswerToOnePressOfTheChipDoesNotUndoTheNext() throws {
        for first in [true, false] {
            let fake = FakeSystem()
            let gate = CollabSourceZeroGate()
            let heldUp = DispatchSemaphore(value: 0)
            let goOn = DispatchSemaphore(value: 0)
            let isHolding = Flag()
            let stem = MeetingStemMute(system: fake.system, mode: .privacyMute, willSilence: { _ in
                guard isHolding.take() else { return }
                heldUp.signal()
                goOn.wait()
            })
            var shown: [Bool] = []
            stem.begin(gate: gate, onChange: { muted, _ in shown.append(muted) })
            if !first { stem.setMuted(true) }
            stem.waitForSystem()
            settleMain()
            shown = []

            isHolding.set()
            XCTAssertNotNil(stem.setMuted(first))
            XCTAssertEqual(heldUp.wait(timeout: .now() + 30), .success)
            XCTAssertNotNil(stem.setMuted(!first))
            goOn.signal()
            stem.waitForSystem()
            settleMain()
            XCTAssertEqual(fake.isMuted, !first)
            XCTAssertEqual(gate.shouldZero(now: ProcessInfo.processInfo.systemUptime + 1), !first)
            XCTAssertEqual(shown, [!first], "the first press is never shown again")
            stem.end()
            stem.waitForSystem()
        }
    }

    private func wait(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func isSilenced(_ gate: CollabSourceZeroGate) -> Bool {
        gate.shouldZero(now: ProcessInfo.processInfo.systemUptime + 1)
    }

    /// The same when macOS answers long after `setMuted` has returned: the chip is pressed twice
    /// before the answer to the first press comes.
    func testAnAnswerThatComesAfterTheNextPressDoesNotUndoIt() throws {
        for first in [true, false] {
            for order in [[0, 0], [1, 0]] {
                let fake = FakeSystem(answers: .whenLetGo)
                let gate = CollabSourceZeroGate()
                let stem = MeetingStemMute(system: fake.system, mode: .privacyMute, checkDelay: 0.02)
                var state = MeetingMuteState()
                state.begin(at: stem.begin(gate: gate, onChange: { _ = state.apply($0, at: $1) }))
                stem.waitForSystem()
                if !first {
                    _ = state.apply(true, at: try XCTUnwrap(stem.setMuted(true)))
                    stem.waitForSystem()
                }
                while fake.heldAnswers > 0 { fake.letGo() }
                settleMain()

                for press in [first, !first] {
                    XCTAssertTrue(state.apply(press, at: try XCTUnwrap(stem.setMuted(press))))
                    stem.waitForSystem()
                }
                XCTAssertEqual(fake.heldAnswers, 2, "macOS was told both, and has answered neither")
                for index in order {
                    fake.letGo(index)
                    XCTAssertEqual(isSilenced(gate), !first, "the mic is as the second press left it")
                    settleMain()
                    XCTAssertEqual(state.isMuted, !first)
                    wait(0.2)
                    XCTAssertEqual(isSilenced(gate), !first, "and stays so")
                    XCTAssertEqual(state.isMuted, !first)
                }
                XCTAssertEqual(fake.isMuted, !first)

                // A squeeze is still a squeeze.
                try fake.set(first)
                settleMain()
                XCTAssertEqual(isSilenced(gate), first)
                XCTAssertEqual(state.isMuted, first)
                stem.end()
                stem.waitForSystem()
            }
        }
    }

    /// The end of a recording unmutes as well. The answer to that comes when the next one is on,
    /// and its user has pressed Mute.
    func testAnAnswerToTheRecordingBeforeDoesNotUndoAPressInThisOne() throws {
        let fake = FakeSystem(answers: .whenLetGo)
        let gate = CollabSourceZeroGate()
        let stem = MeetingStemMute(system: fake.system, mode: .privacyMute, checkDelay: 0.02)
        stem.begin(gate: gate, onChange: { _, _ in })
        stem.waitForSystem()
        stem.end()
        stem.waitForSystem()
        var state = MeetingMuteState()
        state.begin(at: stem.begin(gate: gate, onChange: { _ = state.apply($0, at: $1) }))
        stem.waitForSystem()
        _ = state.apply(true, at: try XCTUnwrap(stem.setMuted(true)))
        stem.waitForSystem()
        XCTAssertEqual(fake.heldAnswers, 4)
        while fake.heldAnswers > 0 {
            fake.letGo()
            XCTAssertTrue(isSilenced(gate))
            wait(0.2)
            XCTAssertTrue(isSilenced(gate))
            XCTAssertTrue(state.isMuted)
        }
        stem.end()
        stem.waitForSystem()
    }

    /// macOS never answers what it is told. A squeeze that looks like such an answer still
    /// counts, as soon as macOS has been asked.
    func testASqueezeThatLooksLikeAnAnswerIsNotLost() throws {
        let fake = FakeSystem(answers: .never)
        let gate = CollabSourceZeroGate()
        let stem = MeetingStemMute(system: fake.system, mode: .privacyMute, checkDelay: 0.02)
        var state = MeetingMuteState()
        state.begin(at: stem.begin(gate: gate, onChange: { _ = state.apply($0, at: $1) }))
        stem.waitForSystem()
        for press in [true, false] {
            _ = state.apply(press, at: try XCTUnwrap(stem.setMuted(press)))
            stem.waitForSystem()
        }
        for squeeze in [true, false, true, false] {
            try fake.set(squeeze)
            let deadline = Date().addingTimeInterval(20)
            while state.isMuted != squeeze, Date() < deadline { wait(0.01) }
            XCTAssertEqual(state.isMuted, squeeze)
            XCTAssertEqual(isSilenced(gate), squeeze)
        }
        stem.end()
        stem.waitForSystem()
    }

    /// `MeetingController`'s own check: two squeezes passed the gate in order, and the news of
    /// them reached the main thread the other way round.
    func testNewsThatComesInTheWrongOrderIsRefused() {
        var state = MeetingMuteState()
        XCTAssertFalse(state.apply(true, at: .init(generation: 1, sequence: 1)), "nothing is being recorded")
        state.begin(at: .init(generation: 1, sequence: 10))
        XCTAssertFalse(state.apply(true, at: .init(generation: 1, sequence: 9)))
        XCTAssertTrue(state.apply(true, at: .init(generation: 1, sequence: 12)))
        XCTAssertFalse(state.apply(false, at: .init(generation: 1, sequence: 11)))
        XCTAssertTrue(state.isMuted)
        // One that changes nothing is still the latest.
        XCTAssertFalse(state.apply(true, at: .init(generation: 1, sequence: 14)))
        XCTAssertFalse(state.apply(false, at: .init(generation: 1, sequence: 13)))
        XCTAssertTrue(state.isMuted)

        state.begin(at: .init(generation: 3, sequence: 16))
        XCTAssertFalse(state.isMuted)
        XCTAssertFalse(state.apply(true, at: .init(generation: 1, sequence: 17)), "of another recording")
        XCTAssertTrue(state.apply(true, at: .init(generation: 3, sequence: 17)))
        state.end()
        XCTAssertFalse(state.isMuted)
        XCTAssertFalse(state.apply(true, at: .init(generation: 3, sequence: 18)))
    }

    func testTheGateRefusesWhatIsOlderThanWhatItHas() {
        let gate = CollabSourceZeroGate()
        let owner = gate.claimMute(now: 0)
        XCTAssertTrue(gate.setMuted(true, owner: owner, sequence: 3, now: 1))
        XCTAssertFalse(gate.setMuted(false, owner: owner, sequence: 2, now: 1))
        XCTAssertTrue(gate.shouldZero(now: 2))
        XCTAssertTrue(gate.setMuted(false, owner: owner, sequence: 3, now: 2), "the same one again")
        XCTAssertFalse(gate.shouldZero(now: 3))
    }

    func testTheGateRefusesWhoeverHadItBefore() {
        let gate = CollabSourceZeroGate()
        let first = gate.claimMute(now: 0)
        XCTAssertTrue(gate.setMuted(true, owner: first, sequence: 5, now: 0))
        let second = gate.claimMute(now: 10)
        XCTAssertFalse(gate.shouldZero(now: 11), "a recording begins unmuted")
        XCTAssertFalse(gate.setMuted(true, owner: first, sequence: 6, now: 11))
        XCTAssertFalse(gate.shouldZero(now: 11))
        XCTAssertTrue(gate.setMuted(true, owner: second, sequence: 1, now: 11))
        gate.releaseMute(owner: first, now: 12)
        XCTAssertTrue(gate.shouldZero(now: 13), "the first has nothing to release any more")
        gate.releaseMute(owner: second, now: 14)
        XCTAssertFalse(gate.shouldZero(now: 15))
        XCTAssertFalse(gate.setMuted(true, owner: second, sequence: 2, now: 15), "nor after its end, with none begun since")
        XCTAssertFalse(gate.shouldZero(now: 15))
    }

    func testTheGateMutesAloneAndHoldsForWhatIsStillInTheRing() {
        let gate = CollabSourceZeroGate()
        gate.setDictating(true, now: 10)
        XCTAssertFalse(gate.shouldZero(now: 10), "a dictation only silences the mic in a room")
        gate.setDictating(false, now: 10)
        gate.setMuted(true, now: 20)
        XCTAssertTrue(gate.shouldZero(now: 20))
        XCTAssertFalse(gate.shouldZeroForRoomPause(now: 20))
        gate.setMuted(false, now: 30)
        XCTAssertTrue(gate.shouldZero(now: 30.1))
        XCTAssertFalse(gate.shouldZero(now: 30.2))
    }

    func testTheDeckSaysThatTheMicIsMuted() {
        var content = MeetingDeckContent()
        XCTAssertEqual(content.statusLabel, "Recording")
        content.isMicMuted = true
        XCTAssertEqual(content.statusLabel, "Mic Muted")
        XCTAssertTrue(content.spoken.contains("your microphone is muted"))
        content.isPaused = true
        XCTAssertEqual(content.statusLabel, "Paused")
    }

    // MARK: AirPods Stem Pinch in Settings

    func testStemPinchIsOffUntilItIsSwitchedOn() throws {
        XCTAssertFalse(Config().airPodsStemPinchEnabled)
        XCTAssertNil(Config().activeStemPinchMode)
        // A config from a build that had no such switch, and muted on every squeeze.
        let old = try JSONDecoder().decode(Config.self, from: Data(#"{"meetingAutoMicSwitch": true}"#.utf8))
        XCTAssertNil(old.activeStemPinchMode)
        for mode in AirPodsStemPinchMode.allCases {
            var config = Config()
            config.airPodsStemPinchMode = mode
            XCTAssertNil(config.activeStemPinchMode, "a choice is not a switch")
            config.airPodsStemPinchEnabled = true
            let back = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
            XCTAssertEqual(back.activeStemPinchMode, mode)
        }
        let newer = try JSONDecoder().decode(
            Config.self, from: Data(#"{"airPodsStemPinchEnabled": true, "airPodsStemPinchMode": "somethingNew"}"#.utf8))
        XCTAssertEqual(newer.activeStemPinchMode, .privacyMute)
    }

    /// Off, which is how it begins: macOS is not called once, and the Mute chip works all the same.
    func testWhileItIsOffMacOSIsNeverCalled() throws {
        let fake = FakeSystem()
        let gate = CollabSourceZeroGate()
        let stem = MeetingStemMute(system: fake.system)
        var state = MeetingMuteState()
        for _ in 0..<2 {
            state.begin(at: stem.begin(gate: gate, onChange: { _ = state.apply($0, at: $1) }))
            XCTAssertTrue(state.apply(true, at: try XCTUnwrap(stem.setMuted(true))))
            XCTAssertTrue(isSilenced(gate))
            XCTAssertTrue(state.apply(false, at: try XCTUnwrap(stem.setMuted(false))))
            XCTAssertFalse(isSilenced(gate))
            stem.setMuted(true)
            stem.end()
            XCTAssertFalse(isSilenced(gate))
        }
        stem.waitForSystem()
        XCTAssertEqual(fake.calls, 0)
        XCTAssertFalse(fake.hasHandler)
    }

    func testSwitchingItOffInAMeetingTakesTheHandlerAwayAndRecordsNobody() throws {
        let fake = FakeSystem()
        let gate = CollabSourceZeroGate()
        let stem = MeetingStemMute(system: fake.system, mode: .privacyMute)
        var state = MeetingMuteState()
        state.begin(at: stem.begin(gate: gate, onChange: { _ = state.apply($0, at: $1) }))
        stem.waitForSystem()
        try fake.set(true)
        settleMain()
        XCTAssertTrue(state.isMuted)

        stem.setMode(nil)
        stem.waitForSystem()
        settleMain()
        XCTAssertFalse(fake.hasHandler)
        XCTAssertFalse(fake.isMuted, "macOS is left as it was found")
        XCTAssertTrue(isSilenced(gate), "whoever muted themselves stays muted")
        XCTAssertTrue(state.isMuted)
        let calls = fake.calls
        XCTAssertTrue(state.apply(false, at: try XCTUnwrap(stem.setMuted(false))))
        XCTAssertFalse(isSilenced(gate))
        stem.end()
        stem.waitForSystem()
        XCTAssertEqual(fake.calls, calls)
    }

    func testSwitchingItOffLeavesAMuteThatIsNotYapsAlone() throws {
        for mode in AirPodsStemPinchMode.allCases {
            for wasMutedBefore in [false, true] {
                let fake = FakeSystem()
                let gate = CollabSourceZeroGate()
                let stem = MeetingStemMute(system: fake.system, mode: mode)
                stem.begin(gate: gate, onChange: { _, _ in })
                stem.waitForSystem()
                if wasMutedBefore {
                    // Yap has muted and unmuted: that one is over, and the next is not Yap's.
                    try fake.set(true)
                    if mode.mutes { try fake.set(false) }
                    stem.waitForSystem()
                    XCTAssertFalse(fake.isMuted)
                }
                fake.muteFromOutside()
                let told = fake.told
                stem.setMode(nil)
                stem.waitForSystem()
                XCTAssertFalse(fake.hasHandler)
                XCTAssertTrue(fake.isMuted)
                XCTAssertEqual(fake.told, told, "macOS is not told to unmute")
                let calls = fake.calls
                stem.end()
                stem.waitForSystem()
                XCTAssertTrue(fake.isMuted)
                XCTAssertEqual(fake.calls, calls)
            }
        }
    }

    /// Muted with the chip, or by a squeeze: lifted once, however macOS answers.
    func testSwitchingItOffLiftsYapsOwnMuteOnce() throws {
        for answers in [FakeSystem.Answers.atOnce, .whenLetGo, .never] {
            for isSqueezed in [false, true] {
                let fake = FakeSystem(answers: answers)
                let gate = CollabSourceZeroGate()
                let stem = MeetingStemMute(system: fake.system, mode: .privacyMute)
                stem.begin(gate: gate, onChange: { _, _ in })
                stem.waitForSystem()
                if isSqueezed { try fake.set(true) } else { XCTAssertNotNil(stem.setMuted(true)) }
                stem.waitForSystem()
                XCTAssertTrue(fake.isMuted)
                let told = fake.told
                stem.setMode(nil)
                stem.waitForSystem()
                XCTAssertEqual(fake.told, told + [false])
                XCTAssertFalse(fake.isMuted)
                XCTAssertFalse(fake.hasHandler)
                XCTAssertTrue(isSilenced(gate), "whoever muted themselves stays muted")
                stem.end()
                stem.waitForSystem()
                XCTAssertEqual(fake.told, told + [false])
            }
        }
    }

    func testSwitchingItOnInAMeetingTakesEffectInThatMeeting() throws {
        let fake = FakeSystem()
        let gate = CollabSourceZeroGate()
        let stem = MeetingStemMute(system: fake.system)
        var state = MeetingMuteState()
        state.begin(at: stem.begin(gate: gate, onChange: { _ = state.apply($0, at: $1) }))
        _ = state.apply(true, at: try XCTUnwrap(stem.setMuted(true)))
        stem.setMode(.privacyMute)
        stem.waitForSystem()
        settleMain()
        XCTAssertTrue(fake.hasHandler)
        XCTAssertTrue(fake.isMuted, "the AirPods learn that the mic is muted")
        XCTAssertTrue(state.isMuted)
        try fake.set(false)
        settleMain()
        XCTAssertFalse(state.isMuted)
        XCTAssertFalse(isSilenced(gate))
        stem.end()
        stem.waitForSystem()
        XCTAssertFalse(fake.hasHandler)
    }

    func testInMarkModeASqueezeMarksAndTheMicIsNeverSilenced() throws {
        for answers in [FakeSystem.Answers.atOnce, .never] {
            let fake = FakeSystem(answers: answers)
            let gate = CollabSourceZeroGate()
            let stem = MeetingStemMute(system: fake.system, mode: .markMoment)
            var marks = 0
            var shown: [Bool] = []
            stem.onMark = { marks += 1 }
            stem.begin(gate: gate, onChange: { muted, _ in shown.append(muted) })
            stem.waitForSystem()
            for count in 1...3 {
                try fake.set(true)
                XCTAssertFalse(gate.shouldZero(), "not for a moment")
                stem.waitForSystem()
                settleMain()
                XCTAssertEqual(marks, count)
                XCTAssertFalse(fake.isMuted, "and the AirPods are ready for the next squeeze")
            }
            // Muted with the chip, a squeeze still marks, and does not unmute.
            XCTAssertNotNil(stem.setMuted(true))
            try fake.set(true)
            stem.waitForSystem()
            settleMain()
            XCTAssertEqual(marks, 4)
            XCTAssertTrue(isSilenced(gate))
            XCTAssertFalse(fake.isMuted)
            XCTAssertEqual(shown.filter { $0 }, [])
            stem.end()
            stem.waitForSystem()
        }
    }

    func testTwoQuickSqueezesMarkAndLeaveTheMicAsItWas() throws {
        let fake = FakeSystem()
        let gate = CollabSourceZeroGate()
        var now: TimeInterval = 50
        let stem = MeetingStemMute(system: fake.system, mode: .privacyMuteAndDoublePinchMark, uptime: { now })
        var marks = 0
        stem.onMark = { marks += 1 }
        var state = MeetingMuteState()
        state.begin(at: stem.begin(gate: gate, onChange: { _ = state.apply($0, at: $1) }))
        stem.waitForSystem()
        settleMain()
        XCTAssertEqual(marks, 0, "what Yap tells macOS is not a squeeze")

        now += 5
        try fake.set(true)
        XCTAssertTrue(isSilenced(gate), "at once")
        now += 0.5
        try fake.set(false)
        settleMain()
        XCTAssertEqual(marks, 1)
        XCTAssertFalse(isSilenced(gate))
        XCTAssertFalse(state.isMuted)
        stem.end()
        stem.waitForSystem()
    }

    /// Two quick squeezes while muted: the mic is not heard between them, not for a moment, and
    /// macOS is told after each that it is still muted.
    func testTwoQuickSqueezesWhileMutedNeverOpenTheGate() throws {
        for answers in [FakeSystem.Answers.atOnce, .whenLetGo] {
            let fake = FakeSystem(answers: answers)
            let gate = CollabSourceZeroGate()
            var now: TimeInterval = 50
            let stem = MeetingStemMute(
                system: fake.system, mode: .privacyMuteAndDoublePinchMark, heldUnmuteDelay: 1, uptime: { now })
            var marks = 0
            var shown: [Bool] = []
            stem.onMark = { marks += 1 }
            stem.begin(gate: gate, onChange: { muted, _ in shown.append(muted) })
            stem.waitForSystem()
            while fake.heldAnswers > 0 { fake.letGo() }
            XCTAssertNotNil(stem.setMuted(true))
            stem.waitForSystem()
            while fake.heldAnswers > 0 { fake.letGo() }
            settleMain()
            shown = []

            for pair in 1...2 {
                now += 5
                for _ in 0..<2 {
                    try fake.set(false)
                    XCTAssertTrue(isSilenced(gate))
                    stem.waitForSystem()
                    XCTAssertTrue(fake.isMuted, "and the next squeeze is told as one again")
                    XCTAssertTrue(isSilenced(gate))
                    now += 0.4
                }
                settleMain()
                XCTAssertEqual(marks, pair)
                while fake.heldAnswers > 0 { fake.letGo() }
            }
            wait(1.5)
            XCTAssertTrue(isSilenced(gate), "nor once the wait is over")
            XCTAssertTrue(fake.isMuted)
            XCTAssertFalse(shown.contains(false))
            stem.end()
            stem.waitForSystem()
        }
    }

    /// macOS never answers, so each squeeze looks like the answer to a request to unmute that is
    /// still open: after on, off, on there are two of those, and after on there is one. The second
    /// squeeze comes before macOS has been asked about the first (0.1 s), or after it (0.4 s).
    func testTwoQuickSqueezesThatLookLikeAnswersMarkAndNeverOpenTheGate() throws {
        for presses in [[true, false, true], [true]] {
            for gap in [0.1, 0.4] {
                let fake = FakeSystem(answers: .never)
                let gate = CollabSourceZeroGate()
                var now: TimeInterval = 50
                let stem = MeetingStemMute(
                    system: fake.system, mode: .privacyMuteAndDoublePinchMark, uptime: { now })
                var marks = 0
                stem.onMark = { marks += 1 }
                var state = MeetingMuteState()
                state.begin(at: stem.begin(gate: gate, onChange: { _ = state.apply($0, at: $1) }))
                stem.waitForSystem()
                for press in presses {
                    _ = state.apply(press, at: try XCTUnwrap(stem.setMuted(press)))
                    stem.waitForSystem()
                }

                try fake.set(false)
                XCTAssertTrue(gate.isMuted)
                wait(gap)
                now += gap
                XCTAssertTrue(gate.isMuted)
                try fake.set(false)
                let end = Date().addingTimeInterval(2)
                while Date() < end {
                    guard gate.isMuted, state.isMuted else { break }
                    wait(0.01)
                }
                XCTAssertTrue(gate.isMuted, "\(presses), \(gap) s: the unmute that was waiting is dropped")
                XCTAssertTrue(state.isMuted)
                XCTAssertEqual(marks, 1, "\(presses), \(gap) s")
                XCTAssertTrue(fake.isMuted, "and macOS is told that it is still muted")

                // One squeeze still unmutes.
                now += 5
                try fake.set(false)
                let deadline = Date().addingTimeInterval(20)
                while state.isMuted, Date() < deadline { wait(0.01) }
                XCTAssertFalse(state.isMuted)
                XCTAssertFalse(gate.isMuted)
                XCTAssertEqual(marks, 1)
                stem.end()
                stem.waitForSystem()
            }
        }
    }

    /// macOS never answers and also refuses to be muted again after the first squeeze. The second
    /// one then mutes it, and looks like the answer to the chip.
    func testASecondSqueezeThatLooksLikeTheAnswerToTheChipKeepsTheMicMuted() throws {
        let fake = FakeSystem(answers: .never)
        let gate = CollabSourceZeroGate()
        let stem = MeetingStemMute(
            system: fake.system, mode: .privacyMuteAndDoublePinchMark, checkDelay: 0.02, heldUnmuteDelay: 1.5,
            uptime: { 1 })
        var marks = 0
        stem.onMark = { marks += 1 }
        stem.begin(gate: gate, onChange: { _, _ in })
        for press in [true, false, true] {
            XCTAssertNotNil(stem.setMuted(press))
            stem.waitForSystem()
        }
        fake.refusals = 1
        try fake.set(false)
        let deadline = Date().addingTimeInterval(20)
        while fake.refusals > 0, Date() < deadline { wait(0.01) }
        stem.waitForSystem()
        XCTAssertFalse(fake.isMuted)
        try fake.set(true)
        wait(2)
        XCTAssertEqual(marks, 1)
        XCTAssertTrue(gate.isMuted)
        XCTAssertTrue(fake.isMuted)
        stem.end()
        stem.waitForSystem()
    }

    /// The time of a pair runs from the squeeze itself, not from when macOS was asked about it.
    func testASecondSqueezeThatIsTooLateForAPairLeavesTheMicMuted() throws {
        let fake = FakeSystem(answers: .never)
        let gate = CollabSourceZeroGate()
        var now: TimeInterval = 50
        let stem = MeetingStemMute(
            system: fake.system, mode: .privacyMuteAndDoublePinchMark, checkDelay: 0.2, heldUnmuteDelay: 1.5,
            uptime: { now })
        var marks = 0
        stem.onMark = { marks += 1 }
        stem.begin(gate: gate, onChange: { _, _ in })
        for press in [true, false, true] {
            XCTAssertNotNil(stem.setMuted(press))
            stem.waitForSystem()
        }
        try fake.set(false)
        now += 0.3
        let deadline = Date().addingTimeInterval(20)
        while !fake.isMuted, Date() < deadline { wait(0.01) }
        now += 0.4
        try fake.set(false)
        wait(2)
        XCTAssertEqual(marks, 0)
        XCTAssertTrue(gate.isMuted)
        XCTAssertTrue(fake.isMuted)
        stem.end()
        stem.waitForSystem()
    }

    /// Why a request to unmute is not forgotten when the chip mutes again: its answer may still
    /// come, and would pass for a squeeze that is to unmute.
    func testLateAnswersAfterTheChipHasMutedAgainNeitherUnmuteNorMark() throws {
        let fake = FakeSystem(answers: .whenLetGo)
        let gate = CollabSourceZeroGate()
        let stem = MeetingStemMute(
            system: fake.system, mode: .privacyMuteAndDoublePinchMark, checkDelay: 0.02, heldUnmuteDelay: 0.1)
        var marks = 0
        stem.onMark = { marks += 1 }
        stem.begin(gate: gate, onChange: { _, _ in })
        stem.waitForSystem()
        for press in [true, false, true] {
            XCTAssertNotNil(stem.setMuted(press))
            stem.waitForSystem()
        }
        XCTAssertEqual(fake.heldAnswers, 4)
        while fake.heldAnswers > 0 {
            fake.letGo()
            wait(0.4)
            XCTAssertTrue(gate.isMuted)
        }
        XCTAssertEqual(marks, 0)
        XCTAssertTrue(fake.isMuted)
        stem.end()
        stem.waitForSystem()
    }

    func testOneSqueezeWhileMutedUnmutesOnceNoSecondOneCanCome() throws {
        // `.never`: macOS has not answered that the recording began unmuted, and the squeeze looks
        // like that answer.
        for answers in [FakeSystem.Answers.atOnce, .never] {
            let fake = FakeSystem(answers: answers)
            let gate = CollabSourceZeroGate()
            let stem = MeetingStemMute(
                system: fake.system, mode: .privacyMuteAndDoublePinchMark, checkDelay: 0.02, heldUnmuteDelay: 0.5)
            var marks = 0
            stem.onMark = { marks += 1 }
            var state = MeetingMuteState()
            state.begin(at: stem.begin(gate: gate, onChange: { _ = state.apply($0, at: $1) }))
            stem.waitForSystem()
            _ = state.apply(true, at: try XCTUnwrap(stem.setMuted(true)))
            stem.waitForSystem()

            let squeezed = ProcessInfo.processInfo.systemUptime
            try fake.set(false)
            while isSilenced(gate), ProcessInfo.processInfo.systemUptime < squeezed + 20 { wait(0.01) }
            XCTAssertFalse(isSilenced(gate))
            XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - squeezed, 0.5)
            stem.waitForSystem()
            settleMain()
            XCTAssertFalse(state.isMuted)
            XCTAssertFalse(fake.isMuted)
            XCTAssertEqual(marks, 0)
            stem.end()
            stem.waitForSystem()
        }
    }

    /// macOS refuses to be muted again after the first squeeze: the second one then mutes it, and
    /// is the second of the pair all the same.
    func testASecondSqueezeCountsWhateverItMakesOfTheSystemMute() throws {
        let fake = FakeSystem()
        let gate = CollabSourceZeroGate()
        let stem = MeetingStemMute(
            system: fake.system, mode: .privacyMuteAndDoublePinchMark, heldUnmuteDelay: 1, uptime: { 1 })
        var marks = 0
        stem.onMark = { marks += 1 }
        stem.begin(gate: gate, onChange: { _, _ in })
        XCTAssertNotNil(stem.setMuted(true))
        stem.waitForSystem()
        fake.refusals = 1
        try fake.set(false)
        stem.waitForSystem()
        XCTAssertFalse(fake.isMuted)
        try fake.set(true)
        wait(1.5)
        XCTAssertEqual(marks, 1)
        XCTAssertTrue(isSilenced(gate))
        XCTAssertTrue(fake.isMuted)
        stem.end()
        stem.waitForSystem()
    }

    /// Whatever ends the wait, nobody is unmuted by the squeeze that was waiting.
    func testAHeldUnmuteIsDroppedByWhateverComesInBetween() throws {
        let changes: [(MeetingStemMute) -> Void] = [
            { $0.setMode(nil) },
            { $0.setMode(.privacyMute) },
            { $0.setMode(.markMoment) },
            { $0.setMuted(false); $0.setMuted(true) },
        ]
        for change in changes {
            let fake = FakeSystem()
            let gate = CollabSourceZeroGate()
            let stem = MeetingStemMute(
                system: fake.system, mode: .privacyMuteAndDoublePinchMark, heldUnmuteDelay: 0.5)
            var shown: [Bool] = []
            stem.begin(gate: gate, onChange: { muted, _ in shown.append(muted) })
            XCTAssertNotNil(stem.setMuted(true))
            stem.waitForSystem()
            settleMain()
            shown = []
            try fake.set(false)
            change(stem)
            wait(0.9)
            XCTAssertTrue(isSilenced(gate))
            XCTAssertFalse(shown.contains(false))
            stem.end()
            stem.waitForSystem()
            XCTAssertFalse(fake.isMuted)
        }
    }

    /// Muted by a squeeze, then unmuted and muted again with the chip: a quick squeeze after that
    /// is not the second half of the first.
    func testTheMuteChipEndsAPair() throws {
        let fake = FakeSystem()
        let gate = CollabSourceZeroGate()
        let stem = MeetingStemMute(
            system: fake.system, mode: .privacyMuteAndDoublePinchMark, heldUnmuteDelay: 30, uptime: { 1 })
        stem.begin(gate: gate, onChange: { _, _ in })
        stem.waitForSystem()
        try fake.set(true)
        XCTAssertNotNil(stem.setMuted(false))
        XCTAssertNotNil(stem.setMuted(true))
        stem.waitForSystem()
        try fake.set(false)
        XCTAssertTrue(isSilenced(gate))
        stem.end()
        stem.waitForSystem()
    }

    /// macOS has told of a squeeze, and it is held up on its way to the gate while the setting is
    /// switched off, or to something else. It changes nothing when it goes on.
    func testASqueezeHeldUpWhileItIsSwitchedOffNeverReachesTheGate() throws {
        for next in [nil, AirPodsStemPinchMode.markMoment] {
            for squeeze in [false, true] {
                let fake = FakeSystem()
                let gate = CollabSourceZeroGate()
                let heldUp = DispatchSemaphore(value: 0)
                let goOn = DispatchSemaphore(value: 0)
                let isHolding = Flag()
                let stem = MeetingStemMute(
                    system: fake.system, mode: .privacyMute, checkDelay: 0.02,
                    willSilence: { _ in
                        guard isHolding.take() else { return }
                        heldUp.signal()
                        goOn.wait()
                    })
                var shown: [Bool] = []
                stem.begin(gate: gate, onChange: { muted, _ in shown.append(muted) })
                stem.waitForSystem()
                if !squeeze { try fake.set(true) }
                settleMain()
                shown = []

                isHolding.set()
                let returned = expectation(description: "the squeeze has returned")
                Thread.detachNewThread {
                    do { try fake.set(squeeze) } catch { XCTFail("\(error)") }
                    returned.fulfill()
                }
                XCTAssertEqual(heldUp.wait(timeout: .now() + 30), .success)
                stem.setMode(next)
                stem.waitForSystem()
                let calls = fake.calls
                goOn.signal()
                wait(for: [returned], timeout: 30)
                wait(0.2)
                XCTAssertEqual(isSilenced(gate), !squeeze, "the mic is as it was when it was switched")
                XCTAssertEqual(shown, [])
                XCTAssertEqual(fake.calls, calls, "and macOS is left alone")
                XCTAssertFalse(fake.isMuted, "a mute of the squeeze that Yap took is lifted")
                XCTAssertEqual(fake.hasHandler, next != nil)

                // The chip still works.
                XCTAssertNotNil(stem.setMuted(squeeze))
                XCTAssertEqual(isSilenced(gate), squeeze)
                stem.end()
                stem.waitForSystem()
            }
        }
    }

    func testTheGateRefusesWhatWasMadeBeforeASwitch() {
        let gate = CollabSourceZeroGate()
        let owner = gate.claimMute(now: 0)
        XCTAssertTrue(gate.setMuted(true, owner: owner, sequence: 3, now: 1))
        gate.refuseMutes(before: 9, owner: owner + 1)
        gate.refuseMutes(before: 5, owner: owner)
        XCTAssertTrue(gate.isMuted, "the mic stays as it is")
        XCTAssertFalse(gate.setMuted(false, owner: owner, sequence: 4, now: 2))
        XCTAssertTrue(gate.isMuted)
        gate.refuseMutes(before: 2, owner: owner)
        XCTAssertFalse(gate.setMuted(false, owner: owner, sequence: 4, now: 2), "it never goes back")
        XCTAssertTrue(gate.setMuted(false, owner: owner, sequence: 6, now: 2))
        XCTAssertFalse(gate.isMuted)
    }

    func testAMarkOfARecordingThatIsOverIsNotMade() throws {
        let fake = FakeSystem()
        let stem = MeetingStemMute(system: fake.system, mode: .markMoment)
        var marks = 0
        stem.onMark = { marks += 1 }
        stem.begin(gate: CollabSourceZeroGate(), onChange: { _, _ in })
        stem.waitForSystem()
        try fake.set(true)
        stem.end()
        stem.waitForSystem()
        settleMain()
        XCTAssertEqual(marks, 0)
        XCTAssertFalse(fake.isMuted)
    }

    /// Recording begins with an unacknowledged `false` request in flight (`.never` fake): a normal
    /// quick double-pinch from unmuted mutes on the first squeeze, then the second unmute matches
    /// the stale `false` request. After the delayed check confirms macOS is unmuted, it must mark
    /// the moment and return the mic to unmuted instead of dropping the mark.
    func testDoublePinchFromUnmutedMarksEvenWhenUnmuteMatchesUnacknowledgedRequest() throws {
        let fake = FakeSystem(answers: .never)
        let gate = CollabSourceZeroGate()
        var now: TimeInterval = 100
        let stem = MeetingStemMute(
            system: fake.system, mode: .privacyMuteAndDoublePinchMark,
            checkDelay: 0.05, heldUnmuteDelay: 0.4, uptime: { now })
        var marks = 0
        var shown: [Bool] = []
        stem.onMark = { marks += 1 }
        stem.begin(gate: gate, onChange: { muted, _ in shown.append(muted) })
        stem.waitForSystem()
        // First squeeze mutes the open mic and starts a double-pinch pair.
        try fake.set(true)
        XCTAssertTrue(isSilenced(gate))
        // Second squeeze 200ms later unmutes macOS and pops `begin`'s unacknowledged `false`.
        now += 0.2
        try fake.set(false)
        wait(0.15)
        settleMain()
        XCTAssertEqual(marks, 1, "second pinch must mark the moment")
        XCTAssertFalse(isSilenced(gate), "mic returns to unmuted as before the double-pinch")
        XCTAssertFalse(fake.isMuted)
        XCTAssertEqual(shown.last, false)
        stem.end()
        stem.waitForSystem()
    }
}
