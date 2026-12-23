import XCTest
@testable import YapCore

/// AirPods Stem Pinch: off until it is switched on, and what each of its modes does with a
/// squeeze. And the microphones the live mic picker lists.
final class YapStemPinchTests: XCTestCase {
    private typealias Response = YapStemMute.Response

    // MARK: Setting

    func testStemPinchIsOffUntilItIsSwitchedOn() throws {
        XCTAssertFalse(YapAirPodsStemPinchConfig().isEnabled)
        XCTAssertNil(YapAirPodsStemPinchConfig().activeMode)
        XCTAssertFalse(YapSettings().airPodsStemPinchEnabled)
        XCTAssertNil(YapSettings().airPodsStemPinch.activeMode)
        XCTAssertNil(YapStemMute().mode)

        // Settings from a build that had no such switch, and muted on every squeeze.
        var object = try saved(YapSettings())
        object["airPodsStemPinchEnabled"] = nil
        object["airPodsStemPinchMode"] = nil
        let old = try settings(object)
        XCTAssertFalse(old.airPodsStemPinchEnabled)
        XCTAssertEqual(old, YapSettings())
        XCTAssertTrue(YapAirPodsStemPinchConfig.explanation.hasPrefix("Off by default."))
    }

    func testTheChoiceIsKeptWhileItIsOffAndSurvivesASave() throws {
        for mode in YapAirPodsStemPinchMode.allCases {
            var chosen = YapSettings()
            chosen.airPodsStemPinchMode = mode
            chosen.airPodsStemPinchEnabled = true
            XCTAssertEqual(chosen.airPodsStemPinch.activeMode, mode)
            var back = try settings(saved(chosen))
            XCTAssertEqual(back, chosen)
            back.airPodsStemPinchEnabled = false
            XCTAssertNil(back.airPodsStemPinch.activeMode)
            XCTAssertEqual(back.airPodsStemPinchMode, mode)
        }
        // A mode of a newer build costs the mode, and not the rest of the settings.
        var object = try saved(YapSettings(keepMeetingAudio: false, airPodsStemPinchEnabled: true))
        object["airPodsStemPinchMode"] = "somethingNew"
        let read = try settings(object)
        XCTAssertEqual(read.airPodsStemPinchMode, .privacyMute)
        XCTAssertTrue(read.airPodsStemPinchEnabled)
        XCTAssertFalse(read.keepMeetingAudio)
    }

    // MARK: Off

    func testOffWantsNothingMutedAndAnswersNoSqueeze() {
        var stem = YapStemMute()
        stem.isRecording = true
        for paused in [false, true] {
            stem.isPaused = paused
            XCTAssertFalse(stem.wantsInputMuted, "the app's input mute is left alone")
            XCTAssertEqual(stem.squeeze(inputMuted: true, at: 1), Response())
            XCTAssertEqual(stem.squeeze(inputMuted: false, at: 1.1), Response())
            XCTAssertFalse(stem.pause(afterDictationWithInputMuted: true))
        }
    }

    // MARK: Mute

    func testASqueezeMutesAndASecondOneUnmutes() {
        var stem = YapStemMute(mode: .privacyMute)
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 0), Response(), "nothing is being recorded")
        stem.isRecording = true
        XCTAssertFalse(stem.wantsInputMuted)
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 1), Response(pause: true))
        stem.isPaused = true
        XCTAssertTrue(stem.wantsInputMuted)
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 1), Response(), "Yap's own mute coming back")
        XCTAssertEqual(stem.squeeze(inputMuted: false, at: 1.2), Response(pause: false), "however quick, never a mark")
    }

    func testADictationDuringAMutedMeetingIsHeard() {
        var stem = YapStemMute(mode: .privacyMute)
        stem.isRecording = true
        stem.isPaused = true
        stem.isDictating = true
        XCTAssertFalse(stem.wantsInputMuted)
        XCTAssertEqual(stem.squeeze(inputMuted: false, at: 1), Response(), "lifting the mute does not resume the meeting")
        XCTAssertFalse(stem.pause(afterDictationWithInputMuted: false))
        stem.isDictating = false
        XCTAssertTrue(stem.wantsInputMuted)

        stem.isPaused = false
        XCTAssertTrue(stem.pause(afterDictationWithInputMuted: true), "squeezed while dictating")
        stem.isRecording = false
        XCTAssertFalse(stem.wantsInputMuted)
        XCTAssertFalse(stem.pause(afterDictationWithInputMuted: true))
    }

    // MARK: Mark

    func testInMarkModeASqueezeMarksAndNothingIsEverMuted() {
        var stem = YapStemMute(mode: .markMoment)
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 0), Response(), "nothing is being recorded")
        stem.isRecording = true
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 1), Response(marks: true))
        XCTAssertFalse(stem.wantsInputMuted)
        XCTAssertEqual(stem.squeeze(inputMuted: false, at: 1.1), Response(), "Yap lifting the mute again")
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 1.3), Response(marks: true), "one each")

        stem.isPaused = true
        XCTAssertFalse(stem.wantsInputMuted, "Pause holds the capture, and the squeeze stays a mark")
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 9), Response(marks: true))
        stem.isDictating = true
        XCTAssertFalse(stem.wantsInputMuted)
        XCTAssertFalse(stem.pause(afterDictationWithInputMuted: true))
    }

    // MARK: Mute, Twice to Mark

    /// A squeeze as the app has it: what it asks for is done, and the input mute put back.
    private func squeeze(_ stem: inout YapStemMute, at time: TimeInterval) -> Response {
        let response = stem.squeeze(inputMuted: !stem.isPaused, at: time)
        if let pause = response.pause { stem.isPaused = pause }
        return response
    }

    private func doublePinching(paused: Bool) -> YapStemMute {
        var stem = YapStemMute(mode: .privacyMuteAndDoublePinchMark)
        stem.isRecording = true
        stem.isPaused = paused
        return stem
    }

    func testTwoQuickSqueezesMarkAndGoOnRecording() {
        var stem = doublePinching(paused: false)
        XCTAssertEqual(squeeze(&stem, at: 10), Response(pause: true), "muting waits for nothing")
        XCTAssertEqual(squeeze(&stem, at: 10.5), Response(pause: false, marks: true))
        XCTAssertFalse(stem.isPaused)
        // A third is not half of another pair with the second.
        XCTAssertEqual(squeeze(&stem, at: 10.9), Response(pause: true))
        // And a slow one is a squeeze of its own, which waits.
        XCTAssertEqual(squeeze(&stem, at: 12), Response())
        XCTAssertTrue(stem.isUnmuteHeld)
    }

    /// Nobody who is muted is heard between two squeezes: the first one asks for nothing.
    func testTwoQuickSqueezesWhileMutedNeverUnmute() {
        var stem = doublePinching(paused: true)
        for time in [10.0, 20] {
            XCTAssertEqual(squeeze(&stem, at: time), Response())
            XCTAssertTrue(stem.isUnmuteHeld)
            XCTAssertTrue(stem.wantsInputMuted, "iOS is told to mute again")
            XCTAssertEqual(stem.squeeze(inputMuted: true, at: time + 0.1), Response(), "which comes back as a notice")
            XCTAssertTrue(stem.isUnmuteHeld)
            XCTAssertEqual(squeeze(&stem, at: time + 0.5), Response(marks: true))
            XCTAssertFalse(stem.isUnmuteHeld)
            XCTAssertTrue(stem.isPaused)
            XCTAssertFalse(stem.releaseHeldUnmute(), "nothing is left to unmute")
        }
    }

    func testOneSqueezeWhileMutedUnmutesOnceAPairsTimeIsUp() {
        var stem = doublePinching(paused: true)
        XCTAssertFalse(stem.releaseHeldUnmute())
        XCTAssertEqual(squeeze(&stem, at: 10), Response())
        XCTAssertTrue(stem.releaseHeldUnmute())
        stem.isPaused = false
        XCTAssertFalse(stem.releaseHeldUnmute(), "once")
        XCTAssertEqual(squeeze(&stem, at: 10.3), Response(pause: true), "no half of a pair is left of it")

        // Whoever was to release it was late, and the user has squeezed again to mute.
        stem = doublePinching(paused: true)
        XCTAssertEqual(squeeze(&stem, at: 10), Response())
        XCTAssertEqual(squeeze(&stem, at: 11), Response())
        XCTAssertFalse(stem.releaseHeldUnmute())
    }

    func testAHeldUnmuteIsDroppedByWhateverComesInBetween() {
        let changes: [(String, (inout YapStemMute) -> Void)] = [
            ("switched off", { $0.mode = nil }),
            ("another mode", { $0.mode = .privacyMute }),
            ("the meeting ends", { $0.isRecording = false }),
            ("Resume and Pause are pressed", { $0.isPaused = false; $0.isPaused = true }),
            ("a dictation", { $0.isDictating = true }),
            ("Privacy Lock", { $0.isPrivacyLocked = true })
        ]
        for (name, change) in changes {
            var stem = doublePinching(paused: true)
            XCTAssertEqual(squeeze(&stem, at: 10), Response())
            change(&stem)
            XCTAssertFalse(stem.isUnmuteHeld, name)
            XCTAssertFalse(stem.releaseHeldUnmute(), name)
        }
    }

    /// Muted by a squeeze, then resumed and paused with the button: a quick squeeze after that
    /// does not undo the button.
    func testThePauseButtonEndsAPair() {
        var stem = doublePinching(paused: false)
        XCTAssertEqual(squeeze(&stem, at: 10), Response(pause: true))
        stem.isPaused = false
        stem.isPaused = true
        XCTAssertEqual(squeeze(&stem, at: 10.5), Response())
        XCTAssertTrue(stem.isUnmuteHeld)
    }

    func testAPairDoesNotSpanTwoMeetingsOrTwoModes() {
        var stem = YapStemMute(mode: .privacyMuteAndDoublePinchMark)
        stem.isRecording = true
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 1), Response(pause: true))
        stem.isRecording = false
        stem.isRecording = true
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 1.2), Response(pause: true))
        stem.mode = .privacyMute
        stem.mode = .privacyMuteAndDoublePinchMark
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 1.4), Response(pause: true))
    }

    // MARK: Privacy Lock

    func testWhilePrivacyLockIsOnNoSqueezeIsAnswered() {
        for mode in YapAirPodsStemPinchMode.allCases {
            for paused in [false, true] {
                var stem = YapStemMute(mode: mode)
                stem.isRecording = true
                stem.isPaused = paused
                let wanted = stem.wantsInputMuted
                stem.isPrivacyLocked = true
                for muted in [true, false, true, false] {
                    XCTAssertEqual(stem.squeeze(inputMuted: muted, at: 1), Response())
                    XCTAssertFalse(stem.pause(afterDictationWithInputMuted: muted))
                }
                XCTAssertEqual(stem.wantsInputMuted, wanted, "the lock itself neither mutes nor unmutes")
                stem.isPrivacyLocked = false
                let next = stem.squeeze(inputMuted: !wanted, at: 1)
                XCTAssertTrue(next != Response() || stem.isUnmuteHeld, "and the next one counts")
            }
        }
    }

    func testAPairDoesNotSpanPrivacyLock() {
        var stem = YapStemMute(mode: .privacyMuteAndDoublePinchMark)
        stem.isRecording = true
        XCTAssertEqual(stem.squeeze(inputMuted: true, at: 1), Response(pause: true))
        stem.isPaused = true
        stem.isPrivacyLocked = true
        stem.isPrivacyLocked = false
        XCTAssertEqual(stem.squeeze(inputMuted: false, at: 1.2), Response(), "the first of its own pair")
        XCTAssertTrue(stem.isUnmuteHeld)
    }

    /// The app hands every change of the lock to the stem, and asks once more before it acts.
    func testTheAppGatesTheStemOnPrivacyLock() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let model = try String(
            contentsOf: ios.appendingPathComponent("Yap/Services/YapDictationBridge.swift"), encoding: .utf8)
        for callback in ["meetingStem.onPauseChange = {", "meetingStem.onMark = {"] {
            let body = try XCTUnwrap(model.components(separatedBy: callback).dropFirst().first)
            XCTAssertTrue(body.prefix(140).contains("guard let self, !self.settings.privacyLockEnabled else { return }"), callback)
        }
        let lock = try XCTUnwrap(model.range(of: "$settings.map(\\.privacyLockEnabled)"))
        let mode = try XCTUnwrap(model.range(of: "$settings.map(\\.airPodsStemPinch.activeMode)"))
        XCTAssertTrue(model[lock.upperBound..<mode.lowerBound].contains("meetingStem.setPrivacyLocked(locked)"))
    }

    func testStemPinchDetectorTellsAPairFromTwoSqueezes() {
        var detector = YapStemPinchDetector()
        XCTAssertFalse(detector.pinch(at: 5))
        XCTAssertTrue(detector.pinch(at: 5 + YapStemPinchDetector.doublePinchWindow))
        XCTAssertFalse(detector.pinch(at: 5.7))
        XCTAssertFalse(detector.pinch(at: 6.4), "too slow, and the first of the next")
        XCTAssertTrue(detector.pinch(at: 6.5))
        XCTAssertFalse(detector.pinch(at: 7))
        detector.reset()
        XCTAssertFalse(detector.pinch(at: 7.1))
        XCTAssertFalse(detector.pinch(at: 3), "a clock that went backwards")
    }

    // MARK: Live Activity

    func testTheLiveActivitySaysThatTheMicIsMuted() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        func content(muted: Bool, paused: Bool) -> YapLiveActivityContent {
            YapLiveActivityContent(YapLiveSessionSnapshot(
                mode: .meeting, startedAt: now, isPaused: paused, isListening: !paused,
                pausedByUser: paused, isMicMuted: muted))
        }
        let muted = content(muted: true, paused: true)
        XCTAssertEqual(muted.titleText, "Mic Muted")
        XCTAssertFalse(muted.showsLiveDot)
        XCTAssertEqual(try JSONDecoder().decode(YapLiveActivityContent.self, from: JSONEncoder().encode(muted)), muted)
        XCTAssertEqual(content(muted: false, paused: true).titleText, "Meeting Paused")
        XCTAssertFalse(content(muted: true, paused: false).isMicMuted, "it is taking audio in")

        // A state stored by the build before.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(muted)) as? [String: Any])
        object["isMicMuted"] = nil
        let old = try JSONDecoder().decode(
            YapLiveActivityContent.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(old.titleText, "Meeting Paused")
    }

    // MARK: Microphones

    func testTheMicrophonesArePutInOrderEachOnce() {
        let list = YapLiveMicInput.ordered([
            .init(id: "c", name: "Scarlett 2i2", portType: "USBAudio"),
            .init(id: "b", name: "Sam’s AirPods Pro", portType: "BluetoothHFP"),
            .init(id: "a", name: "iPhone Microphone", portType: "MicrophoneBuiltIn"),
            .init(id: "b", name: "Sam’s AirPods Pro", portType: "BluetoothHFP"),
            .init(id: "d", name: " ", portType: "Something New")
        ])
        XCTAssertEqual(list.map(\.id), ["a", "d", "b", "c"])
        XCTAssertEqual(list.map(\.kind), [.builtIn, .other, .bluetooth, .wired])
        XCTAssertEqual(list.map(\.symbolName), ["iphone", "mic", "airpodspro", "cable.connector"])
        XCTAssertEqual(list[1].displayName, "External")
        XCTAssertEqual(YapLiveMicInput(id: "m", name: "AirPods Max", portType: "BluetoothHFP").symbolName, "airpodsmax")
        XCTAssertEqual(YapLiveMicInput(id: "h", name: "WH-1000XM5", portType: "BluetoothHFP").symbolName, "headphones")
    }

    // MARK: Wiring

    /// Off, nothing in the app may ask iOS for the squeeze: everything goes through the mode.
    func testTheAppGatesTheStemOnTheSetting() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(bridge.contains("$settings.map(\\.airPodsStemPinch.activeMode)"))
        let audio = try source("Yap/Services/YapMeetingAudio.swift")
        XCTAssertTrue(audio.contains("private var state = YapStemMute()"), "off until it is told otherwise")
        XCTAssertTrue(audio.contains("guard state.mode != nil, observers.isEmpty else { return }"))
        // The picker's framework stays in the app. Everything in Shared is in the keyboard too.
        for folder in ["Shared", "YapKeyboard", "YapLiveActivity", "YapCore/Sources"] {
            let root = ios.appendingPathComponent(folder)
            for case let file as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
            where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                XCTAssertFalse(text.contains("import AVKit"), file.lastPathComponent)
                XCTAssertFalse(text.contains("AVAudioApplication.shared.setInputMuted"), file.lastPathComponent)
            }
        }
    }

    // MARK: Helpers

    private func saved(_ settings: YapSettings) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
    }

    private func settings(_ object: [String: Any]) throws -> YapSettings {
        try JSONDecoder().decode(YapSettings.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }
}
