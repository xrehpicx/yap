import XCTest
@testable import YapCore

/// Picking a meeting up again, settling a platter, the earpiece, the Lock Screen and the
/// AirPods stem: everything `YapMeetingAudio.swift` asks YapCore about.
final class YapPlaybackThreadTests: XCTestCase {
    /// Turns at 0, 10, 22 and 40 seconds of a two minute meeting.
    private let turns = [(0.0, 9.0), (10, 20), (22, 38), (40, 52)].map {
        YapPlaybackTimeline.Turn(start: $0.0, end: $0.1, words: 20)
    }

    private func resume(_ position: Double, after pause: TimeInterval, duration: Double = 120) -> Double {
        YapPlaybackThread.resume(from: position, pausedFor: pause, turns: turns, duration: duration)
    }

    // MARK: Resume

    func testAShortPauseGoesBackToTheStartOfTheSentence() {
        XCTAssertEqual(resume(27.3, after: 0), 22)
        XCTAssertEqual(resume(27.3, after: 59.9), 22)
        XCTAssertEqual(resume(22, after: 10), 22, "already at the start of one")
        XCTAssertEqual(resume(22.4, after: 10), 22)
    }

    func testAMiddlingPauseHearsAtLeastAFewSecondsAgain() {
        XCTAssertEqual(resume(22.4, after: 60), 10)
        XCTAssertEqual(resume(30, after: 299), 22)
    }

    func testALongPauseGoesBackAWholeTurn() {
        XCTAssertEqual(resume(27.3, after: 300), 10)
        XCTAssertEqual(resume(45, after: 86_400), 22, "the next day")
        XCTAssertEqual(resume(4, after: 86_400), 0, "there is no turn before the first")
        // The turn before was said long before this one: the whole of this one, then.
        let apart = [0.0, 500].map { YapPlaybackTimeline.Turn(start: $0, end: $0 + 5, words: 9) }
        XCTAssertEqual(
            YapPlaybackThread.resume(from: 504, pausedFor: 900, turns: apart, duration: 600), 500
        )
    }

    func testALongerPauseNeverHearsLessAndNothingIsSkipped() {
        for position in stride(from: 0.0, through: 120, by: 0.7) {
            let places = [0.0, 30, 60, 200, 300, 86_400].map { resume(position, after: $0) }
            XCTAssertEqual(places, places.sorted(by: >), "at \(position)")
            XCTAssertTrue(places.allSatisfy { (0...position).contains($0) }, "at \(position)")
        }
    }

    func testASilenceAfterTheLastTurnIsPickedUpWhereItIs() {
        XCTAssertEqual(resume(110, after: 5), 110)
    }

    func testAMeetingWithoutATranscriptGoesBackAFewSeconds() {
        func blind(_ position: Double, _ pause: TimeInterval) -> Double {
            YapPlaybackThread.resume(from: position, pausedFor: pause, turns: [], duration: 100)
        }
        XCTAssertEqual(blind(50, 5), 47)
        XCTAssertEqual(blind(50, 100), 45)
        XCTAssertEqual(blind(50, 1000), 35)
        XCTAssertEqual(blind(1, 1000), 0)
    }

    func testBrokenNumbersNeverLeaveTheMeeting() {
        for bad in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(resume(bad, after: 5), 0)
            XCTAssertEqual(resume(27, after: 5, duration: bad), 0)
            XCTAssertTrue((0...120).contains(resume(27, after: bad)))
            let broken = [YapPlaybackTimeline.Turn(start: bad, end: bad, words: 1)]
            let place = YapPlaybackThread.resume(from: 27, pausedFor: 400, turns: broken, duration: 120)
            XCTAssertTrue((0...27).contains(place))
        }
        XCTAssertEqual(resume(27, after: 5, duration: 0), 0)
        XCTAssertEqual(resume(27, after: 5, duration: -4), 0)
        XCTAssertEqual(resume(-8, after: 5), 0)
        XCTAssertEqual(resume(500, after: 0, duration: 45), 40, "past the end is the end")
        XCTAssertEqual(resume(27.3, after: -3600), 22, "the clock was put back")
    }

    func testTheQuietBetweenTwoWordsIsFound() throws {
        let rate = 16_000.0
        let samples = (0..<Int(rate * 3)).map { index -> Float in
            let time = Double(index) / rate
            return (1.4...1.6).contains(time) ? 0 : Float(sin(time * 2 * .pi * 200)) * 0.3
        }
        let quiet = try XCTUnwrap(YapPlaybackThread.quietPoint(in: samples, sampleRate: rate))
        XCTAssertEqual(quiet, 1.5, accuracy: 0.06)
        XCTAssertNil(YapPlaybackThread.quietPoint(in: [], sampleRate: rate))
        XCTAssertNil(YapPlaybackThread.quietPoint(in: samples, sampleRate: .nan))
        XCTAssertNil(YapPlaybackThread.quietPoint(in: samples, sampleRate: 0))
        XCTAssertNotNil(YapPlaybackThread.quietPoint(in: Array(repeating: .nan, count: 16_000), sampleRate: rate))
    }

    // MARK: Platter

    func testAReleasedPlatterSettlesOnATurnThatIsNear() {
        XCTAssertEqual(YapPlaybackThread.snapThreshold, 0.7)
        func settle(_ seconds: Double) -> Double {
            YapPlaybackThread.settle(seconds, starts: [0, 10, 11, 40], duration: 120)
        }
        XCTAssertEqual(settle(39.31), 40)
        XCTAssertEqual(settle(40.69), 40)
        XCTAssertEqual(settle(39.29), 39.29, "too far: exactly where it was let go of")
        XCTAssertEqual(settle(40.71), 40.71)
        XCTAssertEqual(settle(10.6), 11, "the nearer of two")
        XCTAssertEqual(settle(500), 120)
        XCTAssertEqual(settle(-5), 0)
    }

    func testSettlingSurvivesBrokenNumbers() {
        for bad in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(YapPlaybackThread.settle(bad, starts: [1], duration: 10), 0)
            XCTAssertEqual(YapPlaybackThread.settle(5, starts: [1], duration: bad), 0)
            XCTAssertEqual(YapPlaybackThread.settle(5, starts: [bad], duration: 10), 5)
            XCTAssertEqual(YapPlaybackThread.settle(5, starts: [5.1], duration: 10, threshold: bad), 5)
        }
        XCTAssertEqual(YapPlaybackThread.settle(5, starts: [5], duration: 0), 0)
        XCTAssertEqual(YapPlaybackThread.settle(9.8, starts: [10.2], duration: 10), 9.8, "a turn past the end")
    }

    func testThePlatterOnlySettlesOnceItIsLetGoOf() throws {
        let deck = try source("Yap/Views/YapPlaybackDeckView.swift")
        XCTAssertTrue(deck.contains("""
                if isDragging {
                    playback.scrub(to: seconds)
                } else {
                    playback.release(at: seconds)
        """))
        let player = try source("Yap/Services/YapMeetingAudio.swift")
        XCTAssertEqual(player.components(separatedBy: "YapPlaybackThread.settle(").count - 1, 1)
    }

    // MARK: Places

    func testAPlaceIsKeptBetweenLaunchesAndGoesWithItsMeeting() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = "yap-thread-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        func store() -> YapSharedStore {
            YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)
        }
        let meeting = UUID(), other = UUID()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        store().notePlaybackPlace(meeting: meeting, position: 61.5, duration: 300, at: date)
        store().notePlaybackPlace(meeting: other, position: 9, duration: 300, at: date)
        XCTAssertEqual(
            store().playbackPlace(for: meeting), .init(meeting: meeting, position: 61.5, pausedAt: date)
        )
        store().notePlaybackPlace(meeting: meeting, position: 299.8, duration: 300, at: date)
        XCTAssertNil(store().playbackPlace(for: meeting), "heard to the end")
        XCTAssertNotNil(store().playbackPlace(for: other))
        store().forgetPlaybackPlace(of: other)
        XCTAssertNil(store().playbackPlace(for: other))
        store().notePlaybackPlace(meeting: meeting, position: 5, duration: 300, at: date)
        store().forgetPlaybackPlaces()
        XCTAssertNil(store().playbackPlace(for: meeting))
    }

    func testOnlySoManyPlacesAreKept() {
        var places = YapPlaybackPlaces()
        let meetings = (0..<(YapPlaybackPlaces.limit + 20)).map { _ in UUID() }
        for meeting in meetings {
            places.note(meeting: meeting, position: 30, duration: 60, at: Date())
        }
        XCTAssertEqual(places.places.count, YapPlaybackPlaces.limit)
        XCTAssertNil(places.place(for: meetings[19]))
        XCTAssertNotNil(places.place(for: meetings[20]))
        for bad in [Double.nan, .infinity, -1, 0] {
            places.note(meeting: meetings[50], position: bad, duration: 60, at: Date())
            XCTAssertNil(places.place(for: meetings[50]))
        }
    }

    func testDeletingAMeetingForgetsItsPlaceAfterItsPlayerHasLetGo() throws {
        let model = try source("Yap/Services/YapDictationBridge.swift")
        for forgets in ["store.forgetPlaybackPlace(of: uuid)", "store.forgetPlaybackPlaces()"] {
            let forgotten = try XCTUnwrap(model.range(of: forgets), forgets)
            XCTAssertTrue(model[..<forgotten.lowerBound].suffix(1200).contains("YapMeetingPlaybackGate.shared.unloadAll()"), forgets)
        }
    }

    // MARK: Ear

    func testTheSensorIsOnlyOnWhileAMeetingPlaysOutOfTheIPhoneItself() {
        func watches(
            _ outputs: [String], isPlaying: Bool = true, hasAudio: Bool = true, owns: Bool = true, mic: Bool = false
        ) -> Bool {
            YapPlaybackEar.watchesProximity(
                isPlaying: isPlaying, hasAudio: hasAudio, ownsSession: owns, isMicrophoneInUse: mic, outputs: outputs
            )
        }
        XCTAssertTrue(watches(["Speaker"]))
        XCTAssertTrue(watches(["Receiver"]))
        for outputs in [["Headphones"], ["BluetoothA2DPOutput"], ["BluetoothHFP"], ["CarAudio"], ["Speaker", "AirPlay"], []] {
            XCTAssertFalse(watches(outputs), "\(outputs)")
        }
        XCTAssertFalse(watches(["Speaker"], isPlaying: false))
        XCTAssertFalse(watches(["Speaker"], hasAudio: false))
        XCTAssertFalse(watches(["Speaker"], owns: false))
        XCTAssertFalse(watches(["Speaker"], mic: true), "Yap is recording")
        for outputs in [["Receiver"], ["Headphones"], ["BluetoothA2DPOutput"], ["BluetoothHFP"], ["BluetoothLE"]] {
            XCTAssertTrue(YapPlaybackEar.isPrivate(outputs: outputs), "\(outputs)")
        }
        for outputs in [["Speaker"], ["Receiver", "Speaker"], ["AirPlay"], ["CarAudio"], []] {
            XCTAssertFalse(YapPlaybackEar.isPrivate(outputs: outputs), "\(outputs)")
        }
    }

    // MARK: Now Playing

    func testTheLockScreenShowsNothingWhilePrivacyLockIsOn() throws {
        func card(locked: Bool, audio: Bool = true, playing: Bool = true, at position: Double = 30, of duration: Double = 60) -> YapNowPlaying? {
            YapNowPlaying(isLocked: locked, hasAudio: audio, isPlaying: playing, position: position, duration: duration)
        }
        XCTAssertNil(card(locked: true))
        XCTAssertNil(card(locked: true, playing: false))
        XCTAssertFalse(YapNowPlaying.accepts(isLocked: true, hasAudio: true))
        XCTAssertTrue(YapNowPlaying.accepts(isLocked: false, hasAudio: true))
        XCTAssertNil(card(locked: false, audio: false))
        for bad in [Double.nan, .infinity, 0, -1] {
            XCTAssertNil(card(locked: false, of: bad))
        }

        let shown = try XCTUnwrap(card(locked: false))
        XCTAssertEqual(shown.elapsed, 30)
        XCTAssertEqual(shown.rate, 1)
        XCTAssertEqual(card(locked: false, playing: false)?.rate, 0)
        XCTAssertEqual(card(locked: false, at: .nan)?.elapsed, 0)
        XCTAssertEqual(card(locked: false, at: 99)?.elapsed, 60)
        // Not the meeting's own title, locked or not.
        XCTAssertEqual(YapNowPlaying.title, "Yap Meeting")
        let player = try source("Yap/Services/YapMeetingAudio.swift")
        XCTAssertTrue(player.contains("MPMediaItemPropertyTitle: YapNowPlaying.title,"))
        XCTAssertTrue(player.contains("guard player.acceptsRemoteCommands else {"))
    }

    // MARK: Stem

    func testASqueezePausesTheMeetingAndASecondOneResumesIt() {
        var stem = YapStemMute()
        XCTAssertNil(stem.pause(forInputMuted: true), "nothing is being recorded")
        stem.isRecording = true
        XCTAssertFalse(stem.wantsInputMuted)
        XCTAssertEqual(stem.pause(forInputMuted: true), true)
        stem.isPaused = true
        XCTAssertTrue(stem.wantsInputMuted)
        XCTAssertNil(stem.pause(forInputMuted: true), "Yap's own mute coming back")
        XCTAssertEqual(stem.pause(forInputMuted: false), false)
    }

    func testADictationDuringAPausedMeetingIsHeard() {
        var stem = YapStemMute()
        stem.isRecording = true
        stem.isPaused = true
        stem.isDictating = true
        XCTAssertFalse(stem.wantsInputMuted)
        XCTAssertNil(stem.pause(forInputMuted: false), "lifting the mute does not resume the meeting")
        XCTAssertFalse(stem.pause(afterDictationWithInputMuted: false))
        stem.isDictating = false
        XCTAssertTrue(stem.wantsInputMuted)

        stem.isPaused = false
        XCTAssertTrue(stem.pause(afterDictationWithInputMuted: true), "squeezed while dictating")
        stem.isRecording = false
        XCTAssertFalse(stem.wantsInputMuted)
        XCTAssertFalse(stem.pause(afterDictationWithInputMuted: true))
    }

    // MARK: Helpers

    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }
}
