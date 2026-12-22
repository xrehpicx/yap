import Foundation
import XCTest
@testable import YapCore

/// A clip's release of the audio session is queued behind the audio engine. It must not switch
/// the session off under a clip that has begun since.
final class YapAudioSessionClaimsTests: XCTestCase, @unchecked Sendable {
    /// The app's one audio session, and what was asked of it in which order.
    private final class StandInAudio: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        private var active = false
        private var running = false

        func set(_ isActive: Bool, by clip: Int) {
            lock.lock()
            active = isActive
            events.append("\(isActive ? "on" : "off") \(clip)")
            lock.unlock()
        }

        var log: [String] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }

        var isActive: Bool {
            lock.lock()
            defer { lock.unlock() }
            return active
        }

        var isEngineRunning: Bool {
            get {
                lock.lock()
                defer { lock.unlock() }
                return running
            }
            set {
                lock.lock()
                running = newValue
                lock.unlock()
            }
        }
    }

    private let lane = YapEngineLane(label: "audio-session-claims-tests")
    private let camera = DispatchQueue(label: "audio-session-claims-tests.camera")
    private let claims = YapAudioSessionClaims()
    private let audio = StandInAudio()

    /// Holds the lane up, as an engine start does, until the semaphore is signalled.
    private func occupyLane() -> DispatchSemaphore {
        let free = DispatchSemaphore(value: 0)
        lane.enqueue { free.wait() }
        return free
    }

    private func activate(_ claim: YapAudioSessionClaims.Claim, clip: Int) throws {
        let audio = audio
        try claims.activate(claim, on: lane, isEngineRunning: { audio.isEngineRunning }) { audio.set(true, by: clip) }
    }

    private func release(_ claim: YapAudioSessionClaims.Claim, clip: Int) {
        let audio = audio
        claims.release(claim, on: lane, isEngineRunning: { audio.isEngineRunning }) { audio.set(false, by: clip) }
    }

    /// On the camera's queue, as in the app, and over when this returns.
    private func startClip(_ clip: Int) throws -> YapAudioSessionClaims.Claim {
        try camera.sync {
            let claim = claims.claim()
            try onAnotherThread { try self.activate(claim, clip: clip) }
            return claim
        }
    }

    /// `queue.sync` from the main thread runs on the main thread, where the lane is not waited for.
    private func onAnotherThread(_ work: @escaping () throws -> Void) throws {
        var result: Result<Void, Error> = .success(())
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            result = Result { try work() }
            done.signal()
        }
        done.wait()
        try result.get()
    }

    private func drainLane() async {
        await lane.value {}
    }

    // MARK: - One Clip After Another

    /// The reported case: the first clip's release is still queued when the second one begins.
    func testAQueuedReleaseDoesNotSwitchOffTheNextClipsSession() async throws {
        let first = try startClip(1)
        let free = occupyLane()
        release(first, clip: 1)

        let second = claims.claim()
        let started = expectation(description: "second clip has the session")
        camera.async {
            do { try self.activate(second, clip: 2) } catch { XCTFail("\(error)") }
            started.fulfill()
        }
        free.signal()
        await fulfillment(of: [started], timeout: 10)
        await drainLane()

        XCTAssertEqual(audio.log, ["on 1", "on 2"])
        XCTAssertTrue(audio.isActive)

        // And the second clip's own release still works.
        release(second, clip: 2)
        await drainLane()
        XCTAssertEqual(audio.log, ["on 1", "on 2", "off 2"])
        XCTAssertFalse(audio.isActive)
    }

    /// Released after the next clip has the session: the main thread was slow to pass it on.
    func testALateReleaseDoesNotSwitchOffTheNextClipsSession() async throws {
        let first = try startClip(1)
        _ = try startClip(2)
        release(first, clip: 1)
        await drainLane()
        XCTAssertEqual(audio.log, ["on 1", "on 2"])
        XCTAssertTrue(audio.isActive)
    }

    /// The release has looked and is switching the session off as the next clip begins. That
    /// clip switches it on afterwards, never in between.
    func testAReleaseUnderWayIsOverBeforeTheNextClipSwitchesOn() async throws {
        let first = try startClip(1)
        let audio = audio
        let isSwitchingOff = expectation(description: "past the check")
        let goOn = DispatchSemaphore(value: 0)
        claims.release(first, on: lane, isEngineRunning: { false }) {
            isSwitchingOff.fulfill()
            goOn.wait()
            audio.set(false, by: 1)
        }
        await fulfillment(of: [isSwitchingOff], timeout: 10)

        let second = claims.claim()
        let started = expectation(description: "second clip has the session")
        camera.async {
            do { try self.activate(second, clip: 2) } catch { XCTFail("\(error)") }
            started.fulfill()
        }
        goOn.signal()
        await fulfillment(of: [started], timeout: 10)
        XCTAssertEqual(audio.log, ["on 1", "off 1", "on 2"])
        XCTAssertTrue(audio.isActive)
    }

    func testAReleaseSwitchesTheSessionOffWhenNothingHasBegunSince() async throws {
        let first = try startClip(1)
        let free = occupyLane()
        release(first, clip: 1)
        XCTAssertTrue(audio.isActive, "It waits its turn")
        free.signal()
        await drainLane()
        XCTAssertEqual(audio.log, ["on 1", "off 1"])
        XCTAssertFalse(audio.isActive)
    }

    // MARK: - The Engine and Playback

    func testTheEngineKeepsTheSession() async throws {
        let first = try startClip(1)
        let free = occupyLane()
        release(first, clip: 1)
        audio.isEngineRunning = true
        free.signal()
        await drainLane()
        XCTAssertEqual(audio.log, ["on 1"])

        XCTAssertThrowsError(try startClip(2)) {
            XCTAssertEqual($0 as? YapAudioSessionClaims.Refusal, .engineIsRunning)
        }
        XCTAssertEqual(audio.log, ["on 1"])
    }

    /// Playback claims on the main thread, which does not wait for the lane.
    @MainActor
    func testAClaimWaitsForNothingAndCallsOffAQueuedRelease() async throws {
        let first = try startClip(1)
        let free = occupyLane()
        release(first, clip: 1)
        let playback = claims.claim()
        XCTAssertTrue(claims.isCurrent(playback))
        XCTAssertFalse(claims.isCurrent(first))
        free.signal()
        await drainLane()
        XCTAssertEqual(audio.log, ["on 1"])
    }

    /// Overtaken while it waited: were it switched on now, nobody would switch it off.
    func testAClaimThatWasOvertakenIsNotSwitchedOn() async throws {
        let first = claims.claim()
        let second = try startClip(2)
        XCTAssertThrowsError(try onAnotherThread { try self.activate(first, clip: 1) }) {
            XCTAssertEqual($0 as? YapAudioSessionClaims.Refusal, .superseded)
        }
        release(first, clip: 1)
        release(second, clip: 2)
        await drainLane()
        XCTAssertEqual(audio.log, ["on 2", "off 2"])
    }

    // MARK: - Playing a Meeting Back

    private struct Unavailable: Error {}

    /// As `YapMeetingPlayback` does it: claimed and switched on on the main thread.
    private func startPlayback(_ number: Int, fails: Bool = false) -> YapAudioSessionClaims.Claim {
        let (claim, mustWait) = claims.claim { _ in XCTFail("There is nothing to wait for") }
        XCTAssertFalse(mustWait)
        if !fails { audio.set(true, by: number) }
        return claim
    }

    /// Playback calls off the camera's release and then cannot have the session: its own
    /// release stands in for the one it called off.
    func testPlaybackThatFailsStillSwitchesOffWhatTheCameraLeftOn() async throws {
        let clip = try startClip(1)
        let free = occupyLane()
        release(clip, clip: 1)
        let playback = startPlayback(2, fails: true)
        release(playback, clip: 2)
        free.signal()
        await drainLane()
        XCTAssertEqual(audio.log, ["on 1", "off 2"])
        XCTAssertFalse(audio.isActive)
    }

    func testPlaybackThatFailsDoesNotSwitchOffAClipThatHasBegunSince() async throws {
        let playback = startPlayback(1, fails: true)
        let clip = try startClip(2)
        release(playback, clip: 1)
        await drainLane()
        XCTAssertEqual(audio.log, ["on 2"])
        release(clip, clip: 2)
        await drainLane()
        XCTAssertFalse(audio.isActive)
    }

    func testPausingPlaybackDoesNotSwitchOffAClipThatHasBegunSince() async throws {
        let playback = startPlayback(1)
        let clip = try startClip(2)
        release(playback, clip: 1)
        await drainLane()
        XCTAssertEqual(audio.log, ["on 1", "on 2"])
        XCTAssertTrue(audio.isActive)
        release(clip, clip: 2)
        await drainLane()
        XCTAssertEqual(audio.log, ["on 1", "on 2", "off 2"])
    }

    func testPausingPlaybackSwitchesTheSessionOffUnlessItIsPlayedAgain() async {
        let first = startPlayback(1)
        let free = occupyLane()
        release(first, clip: 1)
        let second = startPlayback(2)
        free.signal()
        await drainLane()
        XCTAssertEqual(audio.log, ["on 1", "on 2"])
        release(second, clip: 2)
        await drainLane()
        XCTAssertEqual(audio.log, ["on 1", "on 2", "off 2"])
    }

    /// Play is pressed in the middle of a switching off. It is told to wait, without being held
    /// up, and hears about it when that is over.
    func testPlaybackInTheMiddleOfASwitchingOffWaitsForItsEnd() async throws {
        let clip = try startClip(1)
        let audio = audio
        let isSwitchingOff = expectation(description: "past the check")
        let goOn = DispatchSemaphore(value: 0)
        claims.release(clip, on: lane, isEngineRunning: { false }) {
            isSwitchingOff.fulfill()
            goOn.wait()
            audio.set(false, by: 1)
        }
        await fulfillment(of: [isSwitchingOff], timeout: 10)

        let isOver = expectation(description: "the switching off is over")
        let (playback, mustWait) = claims.claim { claim in
            XCTAssertTrue(self.claims.isCurrent(claim))
            audio.set(true, by: 2)
            isOver.fulfill()
        }
        XCTAssertTrue(mustWait)
        XCTAssertEqual(audio.log, ["on 1"])
        goOn.signal()
        await fulfillment(of: [isOver], timeout: 10)
        XCTAssertEqual(audio.log, ["on 1", "off 1", "on 2"])

        release(playback, clip: 2)
        await drainLane()
        XCTAssertEqual(audio.log.last, "off 2")
        // And nobody has to wait for one that is over.
        _ = startPlayback(3)
    }

    // MARK: - Stress

    /// Clip after clip, each release passed on from another thread whenever it gets there.
    func testAClipKeepsItsSessionForAsLongAsItRuns() throws {
        let relay = DispatchQueue(label: "audio-session-claims-tests.relay", attributes: .concurrent)
        let relayed = DispatchGroup()
        for clip in 1...500 {
            let claim = try startClip(clip)
            XCTAssertTrue(audio.isActive, "clip \(clip)")
            if clip % 3 == 0 { usleep(50) }
            XCTAssertTrue(audio.isActive, "clip \(clip)")
            relay.async(group: relayed) { self.release(claim, clip: clip) }
        }
        relayed.wait()
        try onAnotherThread { self.lane.wait {} }
        XCTAssertFalse(audio.isActive, "The last clip's release counts")
        XCTAssertEqual(audio.log.last, "off 500")
    }

    // MARK: - The App

    private func code(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    private func assertInOrder(_ parts: [String], in text: String, file: StaticString = #filePath, line: UInt = #line) {
        var from = text.startIndex
        for part in parts {
            guard let found = text.range(of: part, range: from..<text.endIndex) else {
                return XCTFail("\(part) is missing or out of order", file: file, line: line)
            }
            from = found.upperBound
        }
    }

    func testTheAppSwitchesAClipsSessionOnAndOffByClaim() throws {
        let clips = try code("Yap/Services/YapClipRecorder.swift")
        assertInOrder([
            "private func addMicrophone(", "YapAudioSessionClaims.shared.claim()", "audioClaim = claim",
            "try activateAudioSession(claim) {", "setCategory(", "setActive(true", "} catch {", "releaseAudioSession()",
            "private func releaseAudioSession() {", "guard let claim = audioClaim", "self.deactivateAudioSession(claim)"
        ], in: clips)

        let camera = try code("Yap/Views/YapCameraCaptureView.swift")
        assertInOrder([
            "camera.clips.activateAudioSession = { [speech = model.speechService] in try speech.activateClipAudioSession($0, switchOn: $1) }",
            "camera.clips.deactivateAudioSession = { [speech = model.speechService] in speech.releaseAudioSession($0) }",
            "camera.start()"
        ], in: camera)

        let speech = try code("Yap/Services/YapSpeechService.swift")
        assertInOrder([
            "func activateClipSession(", "YapAudioSessionClaims.shared.activate(",
            "claim, on: lane, isEngineRunning: { self.engine.isRunning }",
            "func releaseSession(",
            "YapAudioSessionClaims.shared.release(claim, on: lane, isEngineRunning: { self.engine.isRunning })",
            "setActive(false"
        ], in: speech)

        let playback = try code("Yap/Services/YapMeetingAudio.swift")
        assertInOrder([
            "private func activateSession(atEar: Bool) -> Bool {", "YapAudioSessionClaims.shared.claim {",
            "audioSessionClaim = claim", "guard !mustWait else {", "return switchSessionOn(atEar: atEar)",
            "private func switchSessionOn(atEar: Bool) -> Bool {", "setActive(true", "} catch {", "releaseSession()",
            "private func releaseSession() {", "guard let claim = audioSessionClaim", "deactivateAudioSession(claim)"
        ], in: playback)
        XCTAssertFalse(playback.contains("setActive(false"), "Only by claim, on the audio queue")
        XCTAssertTrue(try code("Yap/Views/MeetingDetailView.swift").contains(
            "playback.deactivateAudioSession = { [speech = model.speechService] in speech.releaseAudioSession($0) }"
        ))
    }

    func testPreviewActivationRefusesWhenEngineIsRunningOrExclusiveClaimIsActive() async throws {
        let clip = try startClip(1)
        XCTAssertTrue(claims.hasActiveExclusiveOwner)
        XCTAssertNil(claims.claimPreview())

        release(clip, clip: 1)
        await drainLane()
        XCTAssertFalse(claims.hasActiveExclusiveOwner)

        audio.isEngineRunning = true
        let blocked = try XCTUnwrap(claims.claimPreview())
        let refused = expectation(description: "engine running refuses preview")
        let audio = audio
        claims.activatePreview(
            blocked,
            on: lane,
            isEngineRunning: { audio.isEngineRunning },
            switchOn: { audio.set(true, by: 99) },
            completion: { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(error as? YapAudioSessionClaims.Refusal, .engineIsRunning)
                } else {
                    XCTFail("Expected engineIsRunning refusal")
                }
                refused.fulfill()
            }
        )
        await fulfillment(of: [refused], timeout: 5)
        XCTAssertEqual(audio.log, ["on 1", "off 1"])

        audio.isEngineRunning = false
        let allowed = try XCTUnwrap(claims.claimPreview())
        let activated = expectation(description: "preview activates when idle")
        claims.activatePreview(
            allowed,
            on: lane,
            isEngineRunning: { audio.isEngineRunning },
            switchOn: { audio.set(true, by: 100) },
            completion: { result in
                if case .failure(let error) = result {
                    XCTFail("Unexpected preview failure: \(error)")
                }
                activated.fulfill()
            }
        )
        await fulfillment(of: [activated], timeout: 5)
        XCTAssertEqual(audio.log, ["on 1", "off 1", "on 100"])
        XCTAssertTrue(audio.isActive)
    }

    /// An in-flight `activatePreview` (already past `previewRefusal` and inside `switchOn`)
    /// must make a concurrent `claim(whenOff:)` wait until preview `switchOn` finishes, so
    /// meeting playback's `.playAndRecord` configuration runs strictly after preview `.playback`
    /// and is never overwritten by it.
    func testInFlightActivatePreviewMakesConcurrentClaimWhenOffWaitUntilSwitchOnCompletes() async throws {
        final class Trace: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []

            func append(_ event: String) {
                lock.lock()
                items.append(event)
                lock.unlock()
            }

            var events: [String] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }

        let trace = Trace()
        let preview = try XCTUnwrap(claims.claimPreview())
        let enteredPreviewSwitchOn = expectation(description: "preview entered switchOn")
        let unblockPreviewSwitchOn = DispatchSemaphore(value: 0)
        let previewCompleted = expectation(description: "preview activate completed")

        claims.activatePreview(
            preview,
            on: lane,
            isEngineRunning: { false },
            switchOn: {
                trace.append("preview:playback:start")
                enteredPreviewSwitchOn.fulfill()
                unblockPreviewSwitchOn.wait()
                trace.append("preview:playback:end")
            },
            completion: { _ in
                previewCompleted.fulfill()
            }
        )
        await fulfillment(of: [enteredPreviewSwitchOn], timeout: 5)

        // Meeting playback claims while preview's `switchOn` is actively running on `lane`.
        let exclusiveReady = expectation(description: "meeting whenOff fired after preview switchOn")
        let (meetingClaim, mustWait) = claims.claim { claim in
            XCTAssertTrue(self.claims.isCurrent(claim))
            trace.append("meeting:playAndRecord")
            exclusiveReady.fulfill()
        }
        XCTAssertTrue(mustWait, "claim(whenOff:) must wait while activatePreview is in flight")
        XCTAssertTrue(claims.hasActiveExclusiveOwner)
        // Exclusive configuration must not have run while preview switchOn is still blocked.
        XCTAssertEqual(trace.events, ["preview:playback:start"])

        // Unblock preview switchOn; meeting playback's configuration must run strictly after it.
        unblockPreviewSwitchOn.signal()
        await fulfillment(of: [previewCompleted, exclusiveReady], timeout: 5)
        XCTAssertEqual(
            trace.events,
            ["preview:playback:start", "preview:playback:end", "meeting:playAndRecord"]
        )

        // Releasing meeting playback clears exclusive ownership and leaves no stale wait state.
        release(meetingClaim, clip: 2)
        await drainLane()
        let (followUp, followUpMustWait) = claims.claim { _ in
            XCTFail("No preview activation or release is in flight")
        }
        XCTAssertFalse(followUpMustWait)
        release(followUp, clip: 3)
        await drainLane()
    }

    /// Even when `activatePreview` is queued behind other lane work (not yet inside `switchOn`)
    /// or throws an error, a concurrent `claim(whenOff:)` waits cleanly and is always woken once
    /// the lane finishes, without preview ever invoking `switchOn` after the exclusive claim.
    func testQueuedActivatePreviewRefusesAndWakesWaitingClaimWhenOff() async throws {
        let free = occupyLane()
        let preview = try XCTUnwrap(claims.claimPreview())
        let previewDone = expectation(description: "queued preview refused")
        let audio = audio
        claims.activatePreview(
            preview,
            on: lane,
            isEngineRunning: { false },
            switchOn: {
                audio.set(true, by: 77)
            },
            completion: { result in
                if case .failure(let error) = result {
                    XCTAssertEqual(error as? YapAudioSessionClaims.Refusal, .ownedByAnother)
                } else {
                    XCTFail("Expected ownedByAnother refusal")
                }
                previewDone.fulfill()
            }
        )

        let woke = expectation(description: "waiting exclusive claim woken")
        let (exclusive, mustWait) = claims.claim { claim in
            XCTAssertTrue(self.claims.isCurrent(claim))
            audio.set(true, by: 88)
            woke.fulfill()
        }
        XCTAssertTrue(mustWait)
        XCTAssertEqual(audio.log, [])

        free.signal()
        await fulfillment(of: [previewDone, woke], timeout: 5)
        XCTAssertEqual(audio.log, ["on 88"])

        release(exclusive, clip: 88)
        await drainLane()
        XCTAssertEqual(audio.log, ["on 88", "off 88"])
    }
}
