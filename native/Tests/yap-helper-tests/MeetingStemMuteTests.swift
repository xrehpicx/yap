import XCTest
@testable import yap_helper

/// A squeeze of an AirPods stem mutes the user's own mic track, and nothing else.
final class MeetingStemMuteTests: XCTestCase {
    /// macOS as `AVAudioApplication` is: it refuses to mute before there is a handler, and
    /// calls the handler for its own changes as for a squeeze.
    private final class FakeSystem: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable (Bool) -> Bool)?
        private var muted = false

        var isMuted: Bool { lock.withLock { muted } }
        var hasHandler: Bool { lock.withLock { handler != nil } }

        var system: MeetingStemMute.System {
            .init(
                setHandler: { new in self.lock.withLock { self.handler = new } },
                setMuted: { try self.set($0) }
            )
        }

        func set(_ on: Bool) throws {
            let (handler, changed) = lock.withLock { (self.handler, muted != on) }
            guard let handler else { throw NSError(domain: NSOSStatusErrorDomain, code: -50) }
            guard changed else { return }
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
        let stem = MeetingStemMute(system: fake.system)
        let gate = CollabSourceZeroGate() // Not armed: a meeting recorded alone.
        var shown: [Bool] = []
        stem.begin(gate: gate, onChange: { muted, _ in shown.append(muted) })
        stem.waitForSystem()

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
        let stem = MeetingStemMute(system: fake.system)
        var shown: [Bool] = []
        stem.setMuted(true)
        stem.waitForSystem()
        XCTAssertFalse(fake.isMuted, "nothing is being recorded")

        stem.begin(gate: CollabSourceZeroGate(), onChange: { muted, _ in shown.append(muted) })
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
            let stem = MeetingStemMute(system: fake.system, willSilence: { _ in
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
            let stem = MeetingStemMute(system: fake.system, willSilence: { _ in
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
        let stem = MeetingStemMute(system: fake.system, willSilence: { _ in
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
            let stem = MeetingStemMute(system: fake.system, willSilence: { _ in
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
}
