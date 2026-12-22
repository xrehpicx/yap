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
        stem.begin(silence: { gate.setMuted($0) }, onChange: { shown.append($0) })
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

        stem.begin(silence: { _ in }, onChange: { shown.append($0) })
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
        stem.begin(silence: { _ in }, onChange: { next.append($0) })
        stem.waitForSystem()
        try fake.set(true)
        settleMain()
        XCTAssertEqual(next, [true])
        XCTAssertEqual(shown, [true])
        stem.end()
        stem.waitForSystem()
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
