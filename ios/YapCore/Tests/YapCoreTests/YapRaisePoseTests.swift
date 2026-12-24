import XCTest
@testable import YapCore

/// Raise to Talk and Flip to Pause: the poses, ported from Android's `PoseDetectorTest`, what
/// each may start, pause and carry on with, and that the app is wired to ask.
final class YapRaisePoseTests: XCTestCase {
    private typealias Event = YapRaisePoseEngine.Event

    // MARK: - The Poses, as on Android

    /// Holds poses one after the other, with a reading of gravity every 60 ms.
    private struct Phone {
        var engine = YapRaisePoseEngine()
        var time = 10_000
        var events: [YapRaisePoseEngine.Event] = []

        mutating func hold(_ x: Double, _ y: Double, _ z: Double, for duration: Int) {
            let end = time + duration
            while time < end {
                if let event = engine.gravity(x: x, y: y, z: z, at: time) { events.append(event) }
                time += 60
            }
        }

        mutating func looking(_ duration: Int = 1_000) { hold(0, 6.5, 7, for: duration) }
        mutating func atEar(_ duration: Int = 1_000) { hold(5, 8, 1, for: duration) }
        mutating func near(_ isNear: Bool) { engine.proximity(isNear: isNear, at: time) }
    }

    func testLiftingToTheEarRaisesAndLoweringEnds() {
        var phone = Phone()
        phone.near(false); phone.looking(); phone.atEar(200); phone.near(true); phone.atEar()
        XCTAssertEqual(phone.events, [.raised])
        XCTAssertTrue(phone.engine.isRaised)
        phone.near(false); phone.looking(600)
        XCTAssertEqual(phone.events, [.raised, .lowered])
        XCTAssertFalse(phone.engine.isRaised)
    }

    func testABriefFlickerOfTheSensorDoesNotEndIt() {
        var phone = Phone()
        phone.near(false); phone.looking(); phone.near(true); phone.atEar(600)
        phone.near(false); phone.atEar(120); phone.near(true); phone.atEar(600)
        XCTAssertEqual(phone.events, [.raised])
    }

    func testGoingIntoAPocketUpsideDownDoesNothing() {
        var phone = Phone()
        phone.near(false); phone.looking(); phone.near(true); phone.hold(1, -9.5, 1, for: 2_000)
        XCTAssertEqual(phone.events, [])
    }

    func testAlreadyCoveredInABagDoesNothing() {
        var phone = Phone()
        phone.near(true); phone.atEar(3_000)
        XCTAssertEqual(phone.events, [])
    }

    func testCoveringTheSensorWhileReadingDoesNothing() {
        var phone = Phone()
        phone.near(false); phone.looking(); phone.near(true); phone.looking(2_000)
        XCTAssertEqual(phone.events, [])
    }

    func testHoldingUprightLongAfterLookingDoesNothing() {
        var phone = Phone()
        phone.near(false); phone.looking(); phone.atEar(4_000); phone.near(true); phone.atEar(1_000)
        XCTAssertEqual(phone.events, [])
    }

    func testFlippingFaceDownThenUp() {
        var phone = Phone()
        phone.near(false); phone.looking(); phone.near(true); phone.hold(0, 0, -9.8, for: 1_000)
        phone.near(false); phone.hold(0, 0, 9.8, for: 1_000)
        XCTAssertEqual(phone.events, [.faceDown, .faceUp])
    }

    func testStartingFaceDownIsNotAFlip() {
        var phone = Phone()
        phone.near(true); phone.hold(0, 0, -9.8, for: 3_000)
        XCTAssertEqual(phone.events, [])
        XCTAssertEqual(phone.engine.isFaceDown, true)
    }

    // MARK: - The Edges

    /// Covered `gap` after the last look at the screen, and at the ear from then on.
    private func raises(coveredAfter gap: Int) -> Bool {
        var engine = YapRaisePoseEngine()
        engine.proximity(isNear: false, at: 0)
        _ = engine.gravity(x: 0, y: 6.5, z: 7, at: 1_000)
        engine.proximity(isNear: true, at: 1_000 + gap)
        return engine.gravity(x: 5, y: 8, z: 1, at: 1_000 + gap + 200) == .raised
    }

    func testTheLiftHasToHappenWithinItsWindow() {
        XCTAssertTrue(raises(coveredAfter: 0))
        XCTAssertTrue(raises(coveredAfter: 1_800))
        XCTAssertFalse(raises(coveredAfter: 1_801))
    }

    func testItHasToStayCoveredForAMomentAndReachTheEarInTime() {
        func event(after covered: Int) -> Event? {
            var engine = YapRaisePoseEngine()
            engine.proximity(isNear: false, at: 0)
            _ = engine.gravity(x: 0, y: 6.5, z: 7, at: 1_000)
            engine.proximity(isNear: true, at: 1_000)
            return engine.gravity(x: 5, y: 8, z: 1, at: 1_000 + covered)
        }
        XCTAssertNil(event(after: 199))
        XCTAssertEqual(event(after: 200), .raised)
        XCTAssertEqual(event(after: 1_800), .raised)
        XCTAssertNil(event(after: 1_801))
    }

    func testAnIPhoneLaidOnItsFaceIsNotRaised() {
        var phone = Phone()
        phone.near(false); phone.looking(); phone.near(true); phone.hold(0, 0, -9.8, for: 3_000)
        XCTAssertEqual(phone.events, [.faceDown])
    }

    func testAPassingTurnIsNotAFlipAndHalfwayKeepsWhatItWas() {
        var phone = Phone()
        phone.looking(); phone.hold(0, 0, -9.8, for: 300); phone.looking()
        XCTAssertEqual(phone.events, [])
        phone.hold(0, 0, -9.8, for: 1_000); phone.hold(7, 0, -6.5, for: 2_000)
        XCTAssertEqual(phone.events, [.faceDown], "leaning, and not over yet")
    }

    /// Core Motion has gravity in g and the other way round, and time in seconds.
    func testAnIPhonesOwnReadingsMeanTheSame() {
        var engine = YapRaisePoseEngine()
        var time = 500_000.0
        var events: [Event] = []
        func hold(_ x: Double, _ y: Double, _ z: Double, _ seconds: Double) {
            let end = time + seconds
            while time < end {
                if let event = engine.deviceGravity(x: x, y: y, z: z, uptime: time) { events.append(event) }
                time += 0.06
            }
        }
        engine.proximity(isNear: false, uptime: time)
        hold(0, -0.66, -0.71, 1)
        engine.proximity(isNear: true, uptime: time)
        hold(-0.5, -0.82, -0.1, 1)
        XCTAssertEqual(events, [.raised])
        engine.proximity(isNear: false, uptime: time)
        hold(0, -0.66, -0.71, 1)
        hold(0, 0, 1, 1)
        hold(0, 0, -1, 1)
        XCTAssertEqual(events, [.raised, .lowered, .faceDown, .faceUp])
        // What the screen takes for face down is face down here too.
        XCTAssertGreaterThan(YapScreenAwakePolicy.faceDownGravityZ * 9.80665, -YapRaisePoseEngine.faceDownZ)
    }

    func testReadingsThatAreNotNumbersAreNotTaken() {
        var engine = YapRaisePoseEngine()
        XCTAssertNil(engine.deviceGravity(x: .nan, y: 0, z: 1, uptime: 1))
        XCTAssertNil(engine.deviceGravity(x: 0, y: 0, z: .infinity, uptime: 1))
        XCTAssertNil(engine.deviceGravity(x: 0, y: 0, z: 1, uptime: .infinity))
        engine.proximity(isNear: true, uptime: .nan)
        XCTAssertEqual(engine, YapRaisePoseEngine())
    }

    // MARK: - What a Raise May Do

    private func circumstances(
        microphone: Bool = true, call: Bool = false, locked: Bool = false, playing: Bool = false
    ) -> YapRaiseDictation.Circumstances {
        .init(isMicrophoneAllowed: microphone, isOnCall: call, isPrivacyLocked: locked, isAudioPlaying: playing)
    }

    func testARaiseFinishesOnlyTheDictationItStarted() {
        var raise = YapRaiseDictation()
        XCTAssertFalse(raise.lower(isOwnDictation: true), "nothing was started")

        XCTAssertTrue(raise.raise(isDictating: false, in: circumstances()))
        XCTAssertFalse(raise.raise(isDictating: true, in: circumstances()), "once")
        XCTAssertTrue(raise.lower(isOwnDictation: true))
        XCTAssertFalse(raise.lower(isOwnDictation: true))

        // One that was tapped is left alone, going up and coming down.
        XCTAssertFalse(raise.raise(isDictating: true, in: circumstances()))
        XCTAssertFalse(raise.lower(isOwnDictation: true))
        // So is one that took the place of the one that was raised.
        XCTAssertTrue(raise.raise(isDictating: false, in: circumstances()))
        raise.recordingEnded()
        XCTAssertFalse(raise.lower(isOwnDictation: true))
    }

    func testARaiseStartsNothingWhileLockedPlayingOrOnACall() {
        for microphone in [false, true] {
            for call in [false, true] {
                for locked in [false, true] {
                    for playing in [false, true] {
                        var raise = YapRaiseDictation()
                        let isAllowed = microphone && !call && !locked && !playing
                        XCTAssertEqual(raise.raise(
                            isDictating: false,
                            in: circumstances(microphone: microphone, call: call, locked: locked, playing: playing)
                        ), isAllowed)
                        XCTAssertEqual(raise.isRunning, isAllowed)
                        XCTAssertEqual(raise.awaitsSpeech, isAllowed)
                    }
                }
            }
        }
    }

    func testTheSilenceLimitEndsWithTheFirstWordAndWithTheRecording() {
        var raise = YapRaiseDictation()
        XCTAssertFalse(raise.awaitsSpeech)
        XCTAssertTrue(raise.raise(isDictating: false, in: circumstances()))
        XCTAssertTrue(raise.awaitsSpeech)
        raise.heardSpeech()
        XCTAssertFalse(raise.awaitsSpeech, "it is never thrown away for being silent again")
        XCTAssertTrue(raise.isRunning, "and lowering still finishes it")
        XCTAssertTrue(raise.lower(isOwnDictation: true))

        // Stopped by hand with nothing recognized yet: it is being read, and still "dictating".
        XCTAssertTrue(raise.raise(isDictating: false, in: circumstances()))
        raise.recordingEnded()
        XCTAssertFalse(raise.awaitsSpeech)
        XCTAssertFalse(raise.lower(isOwnDictation: true), "nor is there anything to finish or cancel")
        // Lowered.
        XCTAssertTrue(raise.raise(isDictating: false, in: circumstances()))
        XCTAssertTrue(raise.lower(isOwnDictation: true))
        XCTAssertFalse(raise.awaitsSpeech)
    }

    /// Lowered, the last word is still being waited for, for up to 300 ms, and `YapRaiseDictation`
    /// has let go already.
    func testPrivacyLockThrowsAwayARaiseThatWaitsForItsLastWord() {
        var raise = YapRaiseDictation()
        var raised = YapRaisedDictations()
        let id = UUID()
        XCTAssertTrue(raise.raise(isDictating: false, in: circumstances()))
        raised.started(id)
        XCTAssertTrue(raise.lower(isOwnDictation: true))
        raise.recordingEnded()
        XCTAssertFalse(raise.isRunning)
        XCTAssertFalse(raise.awaitsSpeech, "the silence timer has no say in it")

        XCTAssertEqual(raised.discardAll(), [id])
        XCTAssertFalse(raised.settle(id), "nothing of it is kept")
        XCTAssertEqual(raised, YapRaisedDictations(), "and nothing is left behind")
    }

    /// Whoever was reading it comes back with the words all the same.
    func testWordsThatComeInAfterTheLockAreNotKept() {
        var raised = YapRaisedDictations()
        let first = UUID(), second = UUID(), tapped = UUID()
        raised.started(first)
        raised.started(second)
        XCTAssertEqual(raised.discardAll(), [first, second], "the one before it is being cleaned up still")
        // The lock is off again by the time they are in. They were thrown away.
        XCTAssertEqual(raised.discardAll(), [])
        XCTAssertTrue(raised.settle(tapped), "the one that was tapped since is not a raise's")
        XCTAssertFalse(raised.settle(second))
        XCTAssertFalse(raised.settle(first))
    }

    func testPrivacyLockLeavesEverythingElseAlone() {
        var raised = YapRaisedDictations()
        XCTAssertEqual(raised.discardAll(), [])
        XCTAssertTrue(raised.settle(UUID()), "tapped")

        // Lowered with the lock off, however long it is read: kept, and then out of its reach.
        let id = UUID()
        raised.started(id)
        XCTAssertTrue(raised.settle(id))
        XCTAssertEqual(raised.discardAll(), [])
        XCTAssertEqual(raised, YapRaisedDictations())
    }

    // MARK: - What Is Playing

    @MainActor
    func testEveryPlayerIsAskedForAsLongAsItIsThere() {
        final class Player { var isPlaying = false }
        let playback = YapAudiblePlayback()
        XCTAssertFalse(playback.isPlaying)
        let meeting = Player()
        var summary: Player? = Player()
        playback.register(meeting) { [weak meeting] in meeting?.isPlaying == true }
        playback.register(summary!) { [weak summary] in summary?.isPlaying == true }
        XCTAssertFalse(playback.isPlaying)
        summary?.isPlaying = true
        XCTAssertTrue(playback.isPlaying)
        meeting.isPlaying = true
        summary?.isPlaying = false
        XCTAssertTrue(playback.isPlaying)
        meeting.isPlaying = false
        XCTAssertFalse(playback.isPlaying)

        // Let go of in the middle of playing: nothing is stuck on.
        weak var gone = summary
        playback.register(summary!) { true }
        XCTAssertTrue(playback.isPlaying)
        summary = nil
        XCTAssertNil(gone, "it is not held on to")
        XCTAssertFalse(playback.isPlaying)
    }

    /// Whatever plays something to be listened to says so. Buttons and keys that click do not.
    func testEveryPlayerInTheAppSaysWhenItPlays() throws {
        let clicks: Set<String> = ["Services/YapSoundEffects.swift", "Views/YapStudioVoiceView.swift"]
        // These are handed the player of a page that is on the list itself.
        let handedOne: Set<String> = ["Views/YapMomentViewer.swift"]
        let root = ios.appendingPathComponent("Yap")
        let files = try XCTUnwrap(FileManager.default.enumerator(atPath: root.path))
        var players: Set<String> = []
        while let file = files.nextObject() as? String {
            guard file.hasSuffix(".swift"), !clicks.contains(file), !handedOne.contains(file) else { continue }
            let text = try source("Yap/\(file)")
            guard ["AVAudioPlayer(", "AVPlayer(", "AVSpeechSynthesizer()", "AVQueuePlayer("].contains(where: text.contains)
            else { continue }
            players.insert(file)
            XCTAssertTrue(text.contains("YapAudiblePlayback.shared.register("), file)
        }
        XCTAssertEqual(players, [
            "Services/YapMeetingAudio.swift", "Services/YapEarTape.swift", "Services/YapSpeechService.swift",
            "Views/YapWhisperBriefCard.swift", "Services/YapClipPlayback.swift", "Services/YapChatVoiceService.swift",
            "Services/YapPeopleModel.swift", "Views/YapChatFileViews.swift", "Services/YapSpacesModel.swift"
        ])
        for file in handedOne {
            XCTAssertFalse(try source("Yap/\(file)").contains("AVPlayer("), file)
        }
        XCTAssertTrue(try function("private func raised() {", in: source("Yap/Services/YapRaiseToTalk.swift")).contains(
            "YapAudiblePlayback.shared.isPlaying || AVAudioSession.sharedInstance().isOtherAudioPlaying"))
    }

    // MARK: - What a Flip May Do

    private func situation(
        enabled: Bool = true, ambient: Bool = true, meeting: Bool = false, locked: Bool = false
    ) -> YapFlipPause.Situation {
        .init(isEnabled: enabled, isAmbientListening: ambient, isMeetingActive: meeting, isPrivacyLocked: locked)
    }

    func testAFlipPausesAndTheFlipBackCarriesOn() {
        var pause = YapFlipPause()
        XCTAssertNil(pause.update(event: nil, isFaceDown: true, in: situation()), "lying there is not a flip")
        XCTAssertEqual(pause.update(event: .faceDown, isFaceDown: true, in: situation()), true)
        XCTAssertNil(pause.update(event: nil, isFaceDown: true, in: situation()))
        XCTAssertEqual(pause.update(event: .faceUp, isFaceDown: false, in: situation()), false)
        XCTAssertNil(pause.update(event: .faceUp, isFaceDown: false, in: situation()), "there is nothing left to lift")
    }

    func testAFlipPauseIsNeverLeftBehind() {
        var pause = YapFlipPause()
        for off in [situation(enabled: false), situation(ambient: false)] {
            XCTAssertNil(pause.update(event: .faceDown, isFaceDown: true, in: off))
            XCTAssertEqual(pause.update(event: .faceDown, isFaceDown: true, in: situation()), true)
            // Switched off, or Ambient Listening ended, while it lies there.
            XCTAssertEqual(pause.update(event: nil, isFaceDown: nil, in: off), false)
        }
        // The flip back itself was missed.
        XCTAssertEqual(pause.update(event: .faceDown, isFaceDown: true, in: situation()), true)
        XCTAssertEqual(pause.update(event: nil, isFaceDown: false, in: situation()), false)
    }

    func testWithPrivacyLockOnTheFlipBackCarriesNothingOn() {
        var pause = YapFlipPause()
        XCTAssertEqual(pause.update(event: .faceDown, isFaceDown: true, in: situation()), true)
        // The lock comes on, the iPhone is turned back, and turned again.
        XCTAssertNil(pause.update(event: nil, isFaceDown: true, in: situation(locked: true)))
        XCTAssertNil(pause.update(event: .faceUp, isFaceDown: false, in: situation(locked: true)))
        XCTAssertNil(pause.update(event: .faceDown, isFaceDown: true, in: situation(locked: true)))
        XCTAssertNil(pause.update(event: .faceUp, isFaceDown: false, in: situation(locked: true)))
        XCTAssertNil(pause.update(event: nil, isFaceDown: nil, in: situation(enabled: false, locked: true)), "nor does the switch")
        XCTAssertTrue(pause.isPaused)
        // Off again, the right way up: it carries on. Face down, it waits for the flip.
        var faceDown = pause
        XCTAssertEqual(pause.update(event: nil, isFaceDown: false, in: situation()), false)
        XCTAssertNil(faceDown.update(event: nil, isFaceDown: true, in: situation()))
        XCTAssertEqual(faceDown.update(event: .faceUp, isFaceDown: false, in: situation()), false)
        // A flip still pauses with the lock on, and ends with Ambient Listening itself.
        XCTAssertEqual(pause.update(event: .faceDown, isFaceDown: true, in: situation(locked: true)), true)
        XCTAssertEqual(pause.update(event: nil, isFaceDown: true, in: situation(ambient: false, locked: true)), false)
    }

    func testAFlipIsWatchedForWhileAmbientListeningIsOn() {
        for enabled in [false, true] {
            for ambient in [false, true] {
                for meeting in [false, true] {
                    for locked in [false, true] {
                        XCTAssertEqual(
                            situation(enabled: enabled, ambient: ambient, meeting: meeting, locked: locked).isWatching,
                            enabled && ambient)
                    }
                }
            }
        }
    }

    /// A capture as the app's box has it: the core, and who holds it.
    private struct Capture {
        var core = YapAmbientCaptureCore()
        var holds = YapAmbientHolds()

        mutating func begin(_ reasons: Set<YapRecordingPauseReason> = []) {
            core.begin(pausedFor: holds.begin(pausedFor: reasons))
        }
        mutating func flip(_ isDown: Bool) { _ = core.setPaused(holds.set(isDown, byFlip: true), reason: .user) }
        mutating func user(_ isPaused: Bool) { _ = core.setPaused(holds.set(isPaused, byFlip: false), reason: .user) }
        mutating func other(_ isPaused: Bool, _ reason: YapRecordingPauseReason) {
            _ = core.setPaused(isPaused, reason: reason)
        }
        mutating func meeting(_ isActive: Bool) {
            _ = core.setMeeting(isActive ? UUID() : nil)
            _ = core.setPaused(holds.setMeeting(isActive: isActive), reason: .user)
        }
    }

    func testTurningItBackOverLiftsNoPauseButItsOwn() {
        var capture = Capture()
        capture.begin()
        capture.flip(true)
        XCTAssertFalse(capture.core.admitsAudio)
        capture.flip(false)
        XCTAssertTrue(capture.core.admitsAudio)

        // The Pause button's, whichever came first.
        capture.user(true); capture.flip(true); capture.flip(false)
        XCTAssertFalse(capture.core.admitsAudio)
        capture.flip(true); capture.user(false)
        XCTAssertFalse(capture.core.admitsAudio, "still face down")
        capture.flip(false)
        XCTAssertTrue(capture.core.admitsAudio)

        // A dictation's and a call's.
        for reason in [YapRecordingPauseReason.dictation, .interruption] {
            capture.other(true, reason); capture.flip(true); capture.flip(false)
            XCTAssertFalse(capture.core.admitsAudio, "\(reason)")
            capture.flip(true); capture.other(false, reason)
            XCTAssertFalse(capture.core.admitsAudio, "\(reason)")
            capture.flip(false)
            XCTAssertTrue(capture.core.admitsAudio, "\(reason)")
        }
    }

    /// The capture with the flip rules in front of it, as the app has them, and audio coming in.
    private struct Desk {
        var capture = Capture()
        var pause = YapFlipPause()
        var isFaceDown = false
        var isLocked = false

        init() { capture.begin() }

        /// Turned over, or how things stand looked at again.
        mutating func turn(faceDown: Bool? = nil) {
            var event: YapRaisePoseEngine.Event?
            if let faceDown, faceDown != isFaceDown {
                isFaceDown = faceDown
                event = faceDown ? .faceDown : .faceUp
            }
            let situation = YapFlipPause.Situation(
                isEnabled: true, isAmbientListening: true, isMeetingActive: false, isPrivacyLocked: isLocked)
            if let isPaused = pause.update(event: event, isFaceDown: isFaceDown, in: situation) {
                capture.flip(isPaused)
            }
        }

        /// Whether a tenth of a second from the microphone is taken in.
        mutating func hears() -> Bool {
            let before = capture.core.ingestedSampleCount
            _ = capture.core.append([Float](repeating: 0.2, count: 1_600))
            return capture.core.ingestedSampleCount > before
        }
    }

    func testADictationFaceDownLeavesAmbientListeningPaused() {
        var desk = Desk()
        XCTAssertTrue(desk.hears())
        desk.turn(faceDown: true)
        XCTAssertFalse(desk.hears())
        // One after the other: the first must not use the hold up.
        for _ in 0..<2 {
            desk.capture.other(true, .dictation)
            XCTAssertFalse(desk.hears())
            desk.capture.other(false, .dictation)
            XCTAssertFalse(desk.hears(), "the dictation is over, and the iPhone still lies face down")
            desk.turn()
            XCTAssertFalse(desk.hears())
        }
        desk.turn(faceDown: false)
        XCTAssertTrue(desk.hears())

        // Put down in the middle of one.
        desk.capture.other(true, .dictation)
        desk.turn(faceDown: true)
        desk.capture.other(false, .dictation)
        XCTAssertFalse(desk.hears())
        desk.turn(faceDown: false)
        XCTAssertTrue(desk.hears())

        // The microphone came up again during one.
        desk.turn(faceDown: true)
        desk.capture.begin([.dictation])
        desk.capture.other(false, .dictation)
        XCTAssertFalse(desk.hears())
    }

    func testAnInterruptionFaceDownLeavesAmbientListeningPaused() {
        var desk = Desk()
        desk.turn(faceDown: true)
        desk.capture.other(true, .interruption)
        XCTAssertFalse(desk.hears())
        desk.capture.other(false, .interruption)
        XCTAssertFalse(desk.hears(), "the call is over, and the iPhone still lies face down")
        desk.turn(faceDown: false)
        XCTAssertTrue(desk.hears())

        // With Privacy Lock on, turning it back is not enough.
        desk.turn(faceDown: true)
        desk.isLocked = true
        desk.capture.other(true, .interruption)
        desk.capture.other(false, .interruption)
        XCTAssertFalse(desk.hears())
        desk.turn(faceDown: false)
        XCTAssertFalse(desk.hears(), "locked")
        desk.isLocked = false
        desk.turn()
        XCTAssertTrue(desk.hears())
    }

    /// Whichever is over last, and in whatever order they came: one that is left holds.
    func testAmbientListeningHearsOnlyOnceNothingHoldsIt() {
        let holds: [(inout Capture, Bool) -> Void] = [
            { $0.user($1) }, { $0.flip($1) }, { $0.other($1, .dictation) }, { $0.other($1, .interruption) },
        ]
        func orders(_ items: [Int]) -> [[Int]] {
            items.isEmpty ? [[]] : items.flatMap { item in orders(items.filter { $0 != item }).map { [item] + $0 } }
        }
        for order in orders(Array(holds.indices)) {
            var capture = Capture()
            capture.begin()
            holds.forEach { $0(&capture, true) }
            for (lifted, index) in order.enumerated() {
                XCTAssertFalse(capture.core.admitsAudio, "\(order), \(lifted) lifted")
                holds[index](&capture, false)
            }
            XCTAssertTrue(capture.core.admitsAudio, "\(order)")
        }
    }

    func testAFlipBeforeTheMicrophoneIsUpHoldsFromTheFirstBuffer() {
        var capture = Capture()
        capture.flip(true)
        capture.begin()
        XCTAssertFalse(capture.core.admitsAudio)
        capture.flip(false)
        XCTAssertTrue(capture.core.admitsAudio)
        // And one that began paused by its button stays so.
        capture.begin([.user])
        capture.flip(true); capture.flip(false)
        XCTAssertFalse(capture.core.admitsAudio)
    }

    func testAMeetingIsRecordedFaceDown() {
        var capture = Capture()
        capture.begin()
        capture.flip(true)
        capture.meeting(true)
        XCTAssertTrue(capture.core.admitsAudio, "from its first word")
        capture.flip(false); capture.flip(true)
        XCTAssertTrue(capture.core.admitsAudio, "however it is turned")
        capture.user(true)
        capture.flip(false)
        XCTAssertFalse(capture.core.admitsAudio, "its own Pause is not the flip's to lift")
    }

    func testAmbientListeningComesBackPausedWhenTheIPhoneStillLiesFaceDown() {
        var capture = Capture()
        capture.begin()
        capture.flip(true)
        capture.meeting(true)
        // Its own Pause is let go of first, as the app does, and that is still the meeting's.
        capture.user(true); capture.user(false)
        capture.meeting(false)
        XCTAssertFalse(capture.core.admitsAudio, "from the first buffer that is not the meeting's")
        capture.flip(false)
        XCTAssertTrue(capture.core.admitsAudio)

        // Turned back during the meeting: Ambient Listening hears again.
        capture.flip(true); capture.meeting(true); capture.flip(false); capture.meeting(false)
        XCTAssertTrue(capture.core.admitsAudio)

        // The microphone came up again in the middle of it.
        capture.flip(true); capture.meeting(true); capture.begin()
        XCTAssertTrue(capture.core.admitsAudio)
        capture.meeting(false)
        XCTAssertFalse(capture.core.admitsAudio)
    }

    func testHowTheIPhoneLiesIsKeptThroughAMeeting() {
        let ambient = situation(), meeting = situation(meeting: true)
        var pause = YapFlipPause()
        // Down before it, and still when it is over.
        XCTAssertEqual(pause.update(event: .faceDown, isFaceDown: true, in: ambient), true)
        XCTAssertNil(pause.update(event: nil, isFaceDown: true, in: meeting))
        XCTAssertNil(pause.update(event: nil, isFaceDown: true, in: ambient))
        XCTAssertEqual(pause.update(event: .faceUp, isFaceDown: false, in: ambient), false)
        // Put down during it; and lying there since before anybody looked.
        for event in [Event.faceDown, nil] {
            XCTAssertEqual(pause.update(event: event, isFaceDown: true, in: meeting), true)
            XCTAssertNil(pause.update(event: nil, isFaceDown: true, in: ambient))
            XCTAssertEqual(pause.update(event: .faceUp, isFaceDown: false, in: ambient), false)
        }
        // Picked up before it is over: Ambient Listening was never paused by that, lock or not.
        for locked in [false, true] {
            let meeting = situation(meeting: true, locked: locked)
            XCTAssertEqual(pause.update(event: .faceDown, isFaceDown: true, in: meeting), true)
            XCTAssertEqual(pause.update(event: .faceUp, isFaceDown: false, in: meeting), false)
        }
        // One that did pause it is not lifted in a meeting either while the lock is on.
        XCTAssertEqual(pause.update(event: .faceDown, isFaceDown: true, in: ambient), true)
        XCTAssertNil(pause.update(event: .faceUp, isFaceDown: false, in: situation(meeting: true, locked: true)))
        XCTAssertNil(pause.update(event: nil, isFaceDown: false, in: situation(locked: true)))
        XCTAssertEqual(pause.update(event: nil, isFaceDown: false, in: ambient), false)
    }

    /// A paired Mac reads these, and knows no others.
    func testNoReasonToPauseWasAdded() {
        XCTAssertEqual(
            Set(YapRecordingPauseReason.allCases.map(\.rawValue)), ["user", "dictation", "interruption", "lidClosed"])
    }

    // MARK: - The Sensors

    func testTheSensorsAreReadOnlyForWhoIsServed() {
        for activity in YapAppActivity.allCases {
            for isClaimed in [false, true] {
                XCTAssertEqual(
                    YapScreenAwakePolicy.serves(.raise, isClaimed: isClaimed, appActivity: activity),
                    activity == .active && !isClaimed)
                XCTAssertTrue(YapScreenAwakePolicy.serves(.flip, isClaimed: isClaimed, appActivity: activity))
            }
        }
        func interval(_ readsForScreen: Bool, _ watches: [YapPoseWatch]) -> TimeInterval? {
            YapScreenAwakePolicy.motionInterval(readsForScreen: readsForScreen, serving: watches)
        }
        XCTAssertNil(interval(false, []))
        XCTAssertEqual(interval(true, []), 0.5, "as it always was")
        XCTAssertEqual(interval(true, [.flip]), 0.2)
        XCTAssertEqual(interval(false, [.flip, .raise]), 0.06)
    }

    /// A flip is watched for in a meeting too, and the meeting's screen is not to notice: how long
    /// the iPhone has been steady is counted in readings.
    func testTheScreenHasTwoReadingsASecondWhoeverElseAsks() {
        for interval in [YapPoseWatch.flip.interval, YapPoseWatch.raise.interval, 0.5] {
            var last: TimeInterval?
            var count = 0
            for step in 0..<Int((60 / interval).rounded()) {
                guard let taken = YapScreenAwakePolicy.screenReading(at: 1_000 + Double(step) * interval, last: last)
                else { continue }
                last = taken
                count += 1
            }
            XCTAssertEqual(Double(count), 120, accuracy: 1, "\(interval)")
        }
        // After a gap it starts over, and does not catch up on what was missed.
        XCTAssertEqual(YapScreenAwakePolicy.screenReading(at: 50, last: 10), 50)
        XCTAssertNil(YapScreenAwakePolicy.screenReading(at: 50.2, last: 50))
    }

    func testLiftingToHearAMeetingDoesNotDictate() throws {
        let coordinator = try source("Yap/Services/YapScreenAwakeCoordinator.swift")
        XCTAssertTrue(try function("private func isServed(", in: coordinator)
            .contains("!claims.isEmpty || isPlaybackAsking || !earWaits.isEmpty"))
    }

    func testTheProximitySensorIsOnForARaiseAndNotForAFlip() {
        func isOn(raise: Bool) -> Bool {
            YapScreenAwakePolicy.usesSensor(
                decision: .released, isPlaybackAsking: false, isTapeWaiting: false, isRecording: false,
                appActivity: .active, isRaiseServed: raise)
        }
        XCTAssertTrue(isOn(raise: true))
        XCTAssertFalse(isOn(raise: false))
    }

    // MARK: - The Switches

    func testBothAreOffUntilSwitchedOn() throws {
        XCTAssertFalse(YapSettings().raiseToTalk)
        XCTAssertFalse(YapSettings().flipToPauseAmbient)
        // Saved by an earlier build, or not readable: off, and nothing else is lost.
        for json in [#"{"autoCopyDictations": true}"#,
                     #"{"autoCopyDictations": true, "raiseToTalk": "yes", "flipToPauseAmbient": 3}"#] {
            let settings = try JSONDecoder().decode(YapSettings.self, from: Data(json.utf8))
            XCTAssertFalse(settings.raiseToTalk)
            XCTAssertFalse(settings.flipToPauseAmbient)
            XCTAssertTrue(settings.autoCopyDictations)
        }
        var settings = YapSettings()
        settings.raiseToTalk = true
        settings.flipToPauseAmbient = true
        XCTAssertEqual(try JSONDecoder().decode(YapSettings.self, from: JSONEncoder().encode(settings)), settings)
    }

    func testBothAreFoundInSettings() {
        XCTAssertEqual(YapSettingsCatalog.shown.search(query: "raise to talk").first?.id, "dictation.raiseToTalk")
        XCTAssertEqual(YapSettingsCatalog.shown.search(query: "flip to pause").first?.id, "ambient.flipToPause")
    }

    // MARK: - The App

    private var ios: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../..").standardizedFileURL
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The body of the function that starts with `opening`.
    private func function(_ opening: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: opening), opening)
        let end = try XCTUnwrap(text.range(of: "\n    }\n", range: start.upperBound..<text.endIndex), opening)
        return String(text[start.lowerBound..<end.lowerBound])
    }

    /// Whatever stands between a tap and a dictation stands between a raise and one, and more.
    func testARaiseGoesThroughWhatATapGoesThrough() throws {
        let page = try source("Yap/Views/DictateTabView.swift")
        XCTAssertTrue(page.contains("start: toggleHandsFree\n"))
        XCTAssertTrue(try function("private func orbTapped() {", in: page).contains("        toggleHandsFree()"))
        XCTAssertTrue(try function("private func toggleHandsFree() {", in: page).contains("model.toggleDictation(source: .app)"))
        XCTAssertEqual(page.components(separatedBy: "model.toggleDictation(").count - 1, 1)

        let raise = try source("Yap/Services/YapRaiseToTalk.swift")
        for way in ["startDictation(", "toggleDictation(", "touchDownUptime"] {
            XCTAssertFalse(raise.contains(way), way)
        }
        XCTAssertTrue(raise.contains("model.settings.raiseToTalk && isOnScreen && isUncovered && scenePhase == .active"))
        XCTAssertTrue(raise.contains("model.activeMeeting == nil"))
    }

    /// The page is told of the lock a frame late, or not at all with the screen off at the ear.
    func testPrivacyLockEndsARaiseAtOnceAndSwitchesItsSensorsOff() throws {
        let raise = try source("Yap/Services/YapRaiseToTalk.swift")
        XCTAssertTrue(raise.contains("private var isLocked = true"))
        XCTAssertTrue(raise.contains("lock = model.$settings.map(\\.privacyLockEnabled).removeDuplicates().sink {"))
        let changed = try function("private func lockChanged(", in: raise)
        XCTAssertTrue(changed.contains("if isLocked, dictation.isRunning { ended() }\n        settle()"))
        XCTAssertTrue(try function("private func settle() {", in: raise).contains("isAsked && !isLocked &&"))
        XCTAssertTrue(try function("private func raised() {", in: raise)
            .contains("isPrivacyLocked: isLocked || model.settings.privacyLockEnabled"))
        XCTAssertFalse(raise.contains("setPrivacyLock"))
    }

    /// From the lift to the last thing that is done with its words, in the model and not on a page
    /// that may be gone.
    func testPrivacyLockThrowsAwayWhatARaiseRecordedWhereverItHasGotTo() throws {
        let raise = try source("Yap/Services/YapRaiseToTalk.swift")
        let raised = try function("private func raised() {", in: raise)
        let start = try XCTUnwrap(raised.range(of: "        start()\n"))
        XCTAssertNotNil(raised.range(of: "model.dictationWasRaised()", range: start.upperBound..<raised.endIndex))

        let model = try source("Yap/Services/YapDictationBridge.swift")
        // Every way the lock comes on ends here.
        let effects = try function("private func applyPrivacyLockEffects(", in: model)
        XCTAssertTrue(effects.contains("\n        if settings.privacyLockEnabled { discardRaisedDictations() }\n"))
        XCTAssertFalse(effects.contains("await "), "it is all one turn")
        let discard = try function("private func discardRaisedDictations() {", in: model)
        // Recorded, its last word waited for, or read: the recognizer's answer finds nobody.
        XCTAssertTrue(discard.contains("if let context, raised.contains(context.id) {\n            cancelDictation()"))
        // Cleaned up.
        XCTAssertTrue(discard.contains("discardFinishingDictation { raised.contains($0.id) }"))
        XCTAssertFalse(discard.contains("stopDictation"))

        // Asked before anything of it is written down, shown or copied, and there is no way past.
        let deliver = try function("private func deliverDictation(", in: model)
        let asked = try XCTUnwrap(deliver.range(of: "guard raisedDictations.settle(context.id) else { return }"))
        for kept in ["yapLog(", "currentRawText =", "store.appendDictation(", "copyAutomatically(", "requestAutoSync("] {
            let place = try XCTUnwrap(deliver.range(of: kept), kept)
            XCTAssertLessThan(asked.lowerBound, place.lowerBound, kept)
        }
        let finish = try function("private func finishDictation(", in: model)
        for kept in ["appendDictation(", "copyAutomatically("] { XCTAssertFalse(finish.contains(kept), kept) }

        // However else it ends, it is let go of: nothing is known of it for good.
        for opening in [
            "    func startDictation(\n", "    func cancelDictation() {",
            "private func failDictation(", "private func discardFinishingDictation(",
        ] {
            XCTAssertTrue(try function(opening, in: model).contains("raisedDictations.settle("), opening)
        }

        let service = try source("Yap/Services/YapSpeechService.swift")
        XCTAssertTrue(try function("    func stopDictation(reason:", in: service)
            .contains("guard self.active?.id == id else { return }"))
        XCTAssertTrue(try function("    private func complete(\n", in: service)
            .contains("guard let dictation = active, dictation.id == id else { return }"))
    }

    func testTheSilenceTimerIsCancelledAndNotOnlyIgnored() throws {
        let raise = try source("Yap/Services/YapRaiseToTalk.swift")
        XCTAssertTrue(raise.contains("case .heardSpeech: self?.heardSpeech()"))
        XCTAssertTrue(raise.contains("case .recordingEnded: self?.ended()"))
        for opening in ["private func heardSpeech() {", "private func ended() {"] {
            XCTAssertTrue(try function(opening, in: raise).contains("stopSilenceTimer()"), opening)
        }
        for opening in ["private func lowered() {", "private func discardIfSilent() {"] {
            XCTAssertTrue(try function(opening, in: raise).contains("ended()"), opening)
        }
        XCTAssertTrue(try function("private func stopSilenceTimer() {", in: raise).contains("silence?.cancel()"))

        // Said the moment it is stopped, by whomever, before anything is read.
        let model = try source("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(model.contains("onFinishing: { [weak self] in\n                self?.dictationMoments.send(.recordingEnded)"))
        XCTAssertTrue(model.contains("onSpeechHeard: { [weak self] in\n                self?.dictationMoments.send(.heardSpeech)"))
        let service = try source("Yap/Services/YapSpeechService.swift")
        let stop = try function("func stopDictation(reason:", in: service)
        let said = try XCTUnwrap(stop.range(of: "dictation.onFinishing?()"))
        let read = try XCTUnwrap(stop.range(of: "holdOpenForLastWord"))
        XCTAssertLessThan(said.lowerBound, read.lowerBound)
        XCTAssertTrue(try function("private func levelTick() {", in: service).contains("dictation.onSpeechHeard?()"))
    }

    func testAFlipAsksHowThingsStandAndLiftsNothingElse() throws {
        let model = try source("Yap/Services/YapDictationBridge.swift")
        let flip = try function("private func setupFlipToPause() {", in: model)
        for other in ["setPrivacyLock", "setAmbientCaptureHeld", "setMeetingPaused", "toggleAmbientListening"] {
            XCTAssertFalse(flip.contains(other), other)
        }
        XCTAssertTrue(flip.contains("$settings.map(\\.privacyLockEnabled)"))
        XCTAssertTrue(model.contains("isPrivacyLocked: self?.settings.privacyLockEnabled != false"))
    }

    /// `YapScreenAwakeCoordinator` is there for as long as Yap is: whoever is let go of has to
    /// leave it.
    func testBothWatchersStopTheSensorsWhenTheyAreLetGoOf() throws {
        let parts = try source("Yap/Services/YapRaiseToTalk.swift").components(separatedBy: "// MARK: - Flip to Pause")
        XCTAssertEqual(parts.count, 2)
        for part in parts {
            XCTAssertTrue(try function("    deinit {", in: part)
                .contains("YapScreenAwakeCoordinator.shared.stopWatchingPose(id)"))
        }
    }

    func testTheCaptureKeepsTheTwoHoldsApart() throws {
        let box = try source("Yap/Services/YapAmbientCapture.swift")
        XCTAssertTrue(box.contains("core.begin(pausedFor: holds.begin(pausedFor: reasons))"))
        XCTAssertTrue(try function("func setFlipPaused(", in: box).contains("byFlip: true"))
        XCTAssertTrue(try function("func setPaused(", in: box).contains("byFlip: false"))
        XCTAssertTrue(try function("func setMeeting(", in: box).contains("holds.setMeeting(isActive: id != nil)"))
        // `Capture` above does the same: a dictation's or a call's pause goes to the core under
        // its own name, and leaves `.user` as it is.
        let shared = try function("private func setPaused(", in: box)
        XCTAssertTrue(shared.contains("let isPaused = reason == .user ? holds.set(paused, byFlip: byFlip) : paused"))
        XCTAssertTrue(shared.contains("core.setPaused(isPaused, reason: reason)"))
    }

    /// One reader of motion for this, in the app and in no extension.
    func testMotionStaysInTheAppAndWithItsOwner() throws {
        XCTAssertFalse(try source("Yap/Services/YapRaiseToTalk.swift").contains("CoreMotion"))
        XCTAssertFalse(try source("Yap/Services/YapRaiseToTalk.swift").contains("CMMotionManager"))
        for folder in ["YapKeyboard", "YapLiveActivity", "YapLockedCameraCapture", "Shared", "YapCore/Sources"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(atPath: ios.appendingPathComponent(folder).path))
            while let file = files.nextObject() as? String {
                guard file.hasSuffix(".swift") else { continue }
                XCTAssertFalse(try source("\(folder)/\(file)").contains("import CoreMotion"), "\(folder)/\(file)")
            }
        }
        let engine = try source("YapCore/Sources/YapCore/YapRaisePoseEngine.swift")
        XCTAssertEqual(engine.components(separatedBy: "\n").filter { $0.hasPrefix("import ") }, ["import Foundation"])

        // Built once, by the app: a build file and a place in one list of sources.
        let project = try source("Yap.xcodeproj/project.pbxproj")
        XCTAssertEqual(project.components(separatedBy: "/* YapRaiseToTalk.swift in Sources */").count - 1, 2)
        let phase = try XCTUnwrap(project.range(of: "8682261519D15BD64A9E5D31 /* Sources */ = {"))
        let end = try XCTUnwrap(project.range(of: "\n\t\t};", range: phase.upperBound..<project.endIndex))
        XCTAssertTrue(project[phase.upperBound..<end.lowerBound].contains("YapRaiseToTalk.swift in Sources"))
    }
}
