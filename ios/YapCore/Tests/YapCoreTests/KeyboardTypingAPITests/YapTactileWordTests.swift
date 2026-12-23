import XCTest
@testable import YapCore

/// Three words for the fingertip, and who says them when the best one cannot.
@MainActor
final class YapTactileWordTests: XCTestCase {
    private final class Engine: YapTactileEngine {
        var onStop: (() -> Void)?
        var startsWith: YapTactileStart? = .started
        var playFails = false
        private(set) var played: [[YapTactileNote]] = []
        private(set) var stops = 0
        private var waiting: (@MainActor (YapTactileStart) -> Void)?

        func start(_ completion: @escaping @MainActor (YapTactileStart) -> Void) {
            guard let startsWith else { return waiting = completion }
            completion(startsWith)
        }
        func answer(_ start: YapTactileStart) { waiting?(start); waiting = nil }
        func play(_ notes: [YapTactileNote], onFailure: @escaping @MainActor () -> Void) {
            if playFails { onFailure() } else { played.append(notes) }
        }
        func stop() { stops += 1 }
    }

    private var engines: [Engine] = []
    private var mayBeFelt = true
    private var configure: (Engine) -> Void = { _ in }
    private var taps: [YapTactileTap] = []
    private var later: [(TimeInterval, @MainActor () -> Void)] = []

    private func speaker(supportsHaptics: Bool = true) -> YapTactileSpeaker {
        YapTactileSpeaker(
            supportsHaptics: supportsHaptics,
            mayBeFelt: { self.mayBeFelt },
            makeEngine: {
                let engine = Engine()
                self.configure(engine)
                self.engines.append(engine)
                return engine
            },
            tap: { self.taps.append($0) },
            after: { self.later.append(($0, $1)) }
        )
    }

    /// Time goes by: everything that waited is done, in its order.
    private func runLater() {
        while !later.isEmpty {
            let next = later.enumerated().min { $0.element.0 < $1.element.0 }!
            later.remove(at: next.offset)
            next.element.1()
        }
    }

    // MARK: - What they are

    func testTheThreeAreToldApart() {
        let committed = YapTactileWord.committed.notes, discarded = YapTactileWord.discarded.notes
        XCTAssertEqual(committed.count, 2)
        XCTAssertLessThan(committed[0].intensity, committed[1].intensity, "soft, then firm")
        XCTAssertEqual(discarded.count, 2)
        XCTAssertGreaterThan(discarded[0].intensity, discarded[1].intensity, "it falls")
        XCTAssertGreaterThan(discarded[0].sharpness, discarded[1].sharpness)
        let picture = YapTactileWord.fromPicture.notes
        XCTAssertTrue(picture.allSatisfy { $0.time == 0 && $0.sharpness < 0.1 }, "one round thud")
        XCTAssertEqual(YapTactileWord.fromPicture.taps.count, 1)
        XCTAssertNotEqual(YapTactileWord.fromPicture.taps[0].generator, .light, "a key is light")
        for word in YapTactileWord.allCases {
            XCTAssertEqual(word.notes.map(\.time).max(), word.taps.map(\.time).max(), "the same rhythm either way")
            for note in word.notes { XCTAssertTrue((0...1).contains(note.intensity) && (0...1).contains(note.sharpness)) }
            XCTAssertLessThan(word.length, 0.2)
        }
    }

    // MARK: - The ladder

    func testKeysOnlyEverClick() {
        for supportsHaptics in [true, false] {
            XCTAssertEqual(YapTactileLadder(supportsHaptics: supportsHaptics).rung(for: .key), .inputClick)
        }
        XCTAssertLessThan(YapTactileRung.inputClick, .feedbackGenerator)
        XCTAssertLessThan(YapTactileRung.feedbackGenerator, .coreHaptics)
    }

    func testCoreHapticsOnlyWhereItIsAndWhileItStarts() {
        var ladder = YapTactileLadder(supportsHaptics: false)
        XCTAssertEqual(ladder.rung(for: .word(.committed)), .feedbackGenerator)
        ladder.supportsHaptics = true
        XCTAssertEqual(ladder.rung(for: .word(.committed)), .coreHaptics)
        ladder.engineFailed()
        XCTAssertEqual(ladder.rung(for: .word(.committed)), .coreHaptics, "once is no pattern")
        ladder.engineFailed()
        XCTAssertEqual(ladder.rung(for: .word(.committed)), .feedbackGenerator)
        ladder.enginePlayed()
        XCTAssertEqual(ladder.rung(for: .word(.committed)), .coreHaptics)
    }

    // MARK: - Saying them

    func testAWordHasAnEngineOfItsOwnThatGoesAfterIt() {
        let speaker = speaker()
        XCTAssertFalse(speaker.holdsEngine, "none is made before the first word")
        speaker.say(.committed)
        XCTAssertEqual(engines.count, 1)
        XCTAssertEqual(engines[0].played, [YapTactileWord.committed.notes])
        XCTAssertTrue(speaker.holdsEngine)
        runLater()
        XCTAssertFalse(speaker.holdsEngine)
        XCTAssertEqual(engines[0].stops, 1)
        XCTAssertEqual(taps, [])
        speaker.say(.discarded)
        XCTAssertEqual(engines.count, 2)
    }

    func testWithoutCoreHapticsTheGeneratorsSayIt() {
        let plain = speaker(supportsHaptics: false)
        plain.say(.discarded)
        runLater()
        XCTAssertEqual(engines.count, 0)
        XCTAssertEqual(taps, YapTactileWord.discarded.taps)
        taps = []
        // An iPhone that has none says so when it is first asked, and is not asked again.
        configure = { $0.startsWith = .unsupported }
        let without = speaker()
        without.say(.fromPicture)
        runLater()
        XCTAssertEqual(taps, YapTactileWord.fromPicture.taps)
        without.say(.fromPicture)
        XCTAssertEqual(engines.count, 1)
    }

    /// Haptics off, or Reduce Motion on: no engine is made, nothing is felt, and a word that was
    /// being said is broken off.
    func testNothingIsSaidWhereNothingMayBeFelt() {
        mayBeFelt = false
        let speaker = speaker()
        for word in YapTactileWord.allCases { speaker.say(word) }
        runLater()
        XCTAssertEqual(engines.count, 0)
        XCTAssertEqual(taps, [])
        mayBeFelt = true
        speaker.say(.committed)
        XCTAssertTrue(speaker.holdsEngine)
        mayBeFelt = false
        speaker.say(.discarded)
        runLater()
        XCTAssertFalse(speaker.holdsEngine)
        XCTAssertEqual(engines.count, 1)
        XCTAssertEqual(taps, [])
    }

    /// They are turned down after the word was asked for and before it is felt.
    func testWhatWaitsIsNotSaidOnceNothingMayBeFelt() {
        // The engine starts too late for it.
        configure = { $0.startsWith = nil }
        for answer in [YapTactileStart.started, .failed, .unsupported] {
            mayBeFelt = true
            engines = []
            later = []
            let waiting = speaker()
            waiting.say(.committed)
            mayBeFelt = false
            engines[0].answer(answer)
            XCTAssertFalse(waiting.holdsEngine)
            runLater()
            XCTAssertEqual(engines[0].played, [])
            XCTAssertEqual(taps, [], "\(answer)")
        }
        // It never does, and the generators would have said it instead.
        mayBeFelt = true
        engines = []
        let late = speaker()
        late.say(.committed)
        mayBeFelt = false
        runLater()
        XCTAssertFalse(late.holdsEngine)
        XCTAssertEqual(taps, [])

        // Between the two beats of a word.
        mayBeFelt = true
        let plain = speaker(supportsHaptics: false)
        plain.say(.committed)
        XCTAssertEqual(taps.count, 1)
        mayBeFelt = false
        runLater()
        XCTAssertEqual(taps.count, 1)

        // Handed to an engine that has not got to it yet: the engine is told at once.
        mayBeFelt = true
        engines = []
        configure = { _ in }
        let playing = speaker()
        playing.say(.discarded)
        playing.settingsDidChange()
        XCTAssertTrue(playing.holdsEngine, "nothing was turned down")
        mayBeFelt = false
        playing.settingsDidChange()
        XCTAssertFalse(playing.holdsEngine)
        XCTAssertEqual(engines[0].stops, 1)
    }

    func testAnEngineThatDoesNotStartOrPlayGivesWayAtOnce() {
        for failure in [{ (engine: Engine) in engine.startsWith = .failed }, { $0.playFails = true }] {
            configure = failure
            taps = []
            engines = []
            let speaker = speaker()
            speaker.say(.committed)
            runLater()
            XCTAssertEqual(taps, YapTactileWord.committed.taps)
            XCTAssertFalse(speaker.holdsEngine)
            speaker.say(.committed)
            runLater()
            speaker.say(.committed)
            XCTAssertEqual(engines.count, YapTactileLadder.maximumFailures, "it is not asked for ever")
        }
    }

    func testAnEngineThatIsLateIsNotWaitedForAndDoesNotSayItTwice() {
        configure = { $0.startsWith = nil }
        let speaker = speaker()
        speaker.say(.committed)
        XCTAssertEqual(taps, [])
        runLater()
        XCTAssertEqual(taps, YapTactileWord.committed.taps)
        engines[0].answer(.started)
        XCTAssertEqual(engines[0].played, [])
        XCTAssertFalse(speaker.holdsEngine)
    }

    func testAnEngineTheSystemTookIsReplacedAndNothingOutlivesTheKeyboard() {
        let speaker = speaker()
        speaker.say(.committed)
        engines[0].onStop?()
        XCTAssertFalse(speaker.holdsEngine)
        speaker.say(.committed)
        XCTAssertEqual(engines.count, 2)
        XCTAssertEqual(engines[1].played.count, 1)
        speaker.rest()
        XCTAssertFalse(speaker.holdsEngine)
        XCTAssertEqual(engines[1].stops, 1)

        // The second beat of a word is not felt once the keyboard is gone.
        let plain = self.speaker(supportsHaptics: false)
        later = []
        plain.say(.committed)
        plain.rest()
        runLater()
        XCTAssertEqual(taps.count, 1)
    }

    /// `ios/Shared/Keyboard` is not in this package: what it may do is read off its source.
    func testTheKeyboardHasNoLastingEngineAndNoOtherWayToFeelAKey() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engine = try String(contentsOf: ios.appendingPathComponent("Shared/Keyboard/YapCoreHapticsEngine.swift"), encoding: .utf8)
        XCTAssertFalse(engine.contains("static let"), "no engine is kept for good")
        XCTAssertTrue(engine.contains("resetHandler") && engine.contains("stoppedHandler"))
        // Made and asked for on its own queue, never where a finger waits for it.
        let queued = try XCTUnwrap(engine.range(of: "queue.async { [self] in"))
        for call in ["capabilitiesForHardware()", "CHHapticEngine()", "engine.start {", ".makePlayer(", ".stop(completionHandler"] {
            XCTAssertGreaterThan(try XCTUnwrap(engine.range(of: call), call).lowerBound, queued.upperBound, call)
        }
        XCTAssertFalse(engine.contains("queue.sync"))
        let folder = ios.appendingPathComponent("Shared/Keyboard")
        for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) where file != "YapCoreHapticsEngine.swift" {
            let source = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(source.contains("import CoreHaptics"), file)
        }
        let feedback = try String(contentsOf: folder.appendingPathComponent("YapKeyboardFeedback.swift"), encoding: .utf8)
        let start = try XCTUnwrap(feedback.range(of: "public func keyDown("))
        let end = try XCTUnwrap(feedback.range(of: "func keyUp(", range: start.upperBound..<feedback.endIndex))
        XCTAssertFalse(feedback[start.lowerBound..<end.lowerBound].contains("speaker"), "a key press never waits for an engine")
        XCTAssertTrue(feedback.contains("UIDevice.current.playInputClick()"))
        XCTAssertTrue(feedback.contains("UIAccessibility.isReduceMotionEnabled"))
    }
}
