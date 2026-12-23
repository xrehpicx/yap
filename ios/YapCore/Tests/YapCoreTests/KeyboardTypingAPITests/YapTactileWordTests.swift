import XCTest
@testable import YapCore

/// Three words for the fingertip, and who says them when the best one cannot.
@MainActor
final class YapTactileWordTests: XCTestCase {
    private final class Engine: YapTactileEngine {
        var onStop: (() -> Void)?
        var startsWith: Bool? = true
        var playFails = false
        private(set) var played: [[YapTactileNote]] = []
        private(set) var stops = 0
        private var waiting: (@MainActor (Bool) -> Void)?

        func start(_ completion: @escaping @MainActor (Bool) -> Void) {
            guard let startsWith else { return waiting = completion }
            completion(startsWith)
        }
        func answer(_ hasStarted: Bool) { waiting?(hasStarted); waiting = nil }
        func play(_ notes: [YapTactileNote]) throws {
            if playFails { throw CocoaError(.featureUnsupported) }
            played.append(notes)
        }
        func stop() { stops += 1 }
    }

    private var engines: [Engine] = []
    private var configure: (Engine) -> Void = { _ in }
    private var taps: [YapTactileTap] = []
    private var later: [(TimeInterval, @MainActor () -> Void)] = []

    private func speaker(supportsHaptics: Bool = true, hasEngine: Bool = true) -> YapTactileSpeaker {
        YapTactileSpeaker(
            supportsHaptics: supportsHaptics,
            makeEngine: {
                guard hasEngine else { return nil }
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
        let broken = speaker(hasEngine: false)
        broken.say(.fromPicture)
        runLater()
        XCTAssertEqual(taps, YapTactileWord.fromPicture.taps)
    }

    func testAnEngineThatDoesNotStartOrPlayGivesWayAtOnce() {
        for failure in [{ (engine: Engine) in engine.startsWith = false }, { $0.playFails = true }] {
            configure = failure
            taps = []
            engines = []
            let speaker = speaker()
            speaker.say(.committed)
            runLater()
            XCTAssertEqual(taps, YapTactileWord.committed.taps)
            XCTAssertFalse(speaker.holdsEngine)
            speaker.say(.committed)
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
        engines[0].answer(true)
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
    }
}
