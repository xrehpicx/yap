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
        stem.begin(gate: gate, onChange: { shown.append($0) })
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

        stem.begin(gate: CollabSourceZeroGate(), onChange: { shown.append($0) })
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
        stem.begin(gate: CollabSourceZeroGate(), onChange: { next.append($0) })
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
            stem.begin(gate: gate, onChange: { first.append($0) })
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
            stem.begin(gate: gate, onChange: { second.append($0) })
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

    func testTheGateRefusesWhoeverHadItBefore() {
        let gate = CollabSourceZeroGate()
        let first = gate.claimMute(now: 0)
        XCTAssertTrue(gate.setMuted(true, owner: first, now: 0))
        let second = gate.claimMute(now: 10)
        XCTAssertFalse(gate.shouldZero(now: 11), "a recording begins unmuted")
        XCTAssertFalse(gate.setMuted(true, owner: first, now: 11))
        XCTAssertFalse(gate.shouldZero(now: 11))
        XCTAssertTrue(gate.setMuted(true, owner: second, now: 11))
        gate.releaseMute(owner: first, now: 12)
        XCTAssertTrue(gate.shouldZero(now: 13), "the first has nothing to release any more")
        gate.releaseMute(owner: second, now: 14)
        XCTAssertFalse(gate.shouldZero(now: 15))
        XCTAssertFalse(gate.setMuted(true, owner: second, now: 15), "nor after its end, with none begun since")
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
