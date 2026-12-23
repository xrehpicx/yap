import CoreGraphics
import XCTest
@testable import YapCore

/// "Delete Swipe Sensitivity": how far the finger goes for each character and each word.
final class YapBackspaceSensitivityTests: XCTestCase {
    private func options(_ sensitivity: Double) -> YapTouchGestureOptions {
        YapTouchGestureOptions(backspaceSweep: true, backspaceSwipeSensitivity: sensitivity)
    }

    /// How far left the finger is as each of the first four characters goes, or each of the
    /// first four words, to the point.
    private func distances(_ sensitivity: Double, pointsPerSecond: Double = 100) -> [CGFloat] {
        let rig = YapGestureRig(text: "one two three four five six seven", gestures: options(sensitivity))
        rig.down(1, key: .delete, time: 0)
        let unit: YapDeleteScrubEngine.Unit = pointsPerSecond > 650 ? .word : .character
        var found: [CGFloat] = []
        for left in 1...260 where found.count < 4 {
            let effects = rig.slide(1, key: .delete, byX: -CGFloat(left), time: Double(left) / pointsPerSecond)
            for case .backspaceSweepDelete(_, unit) in effects { found.append(CGFloat(left)) }
        }
        return found
    }

    func testAtOneTheDistancesAreYapForAndroids() {
        XCTAssertEqual(YapTouchArbiter.sweepThreshold, 14)
        XCTAssertEqual(YapDeleteScrubEngine.characterStep, 9)
        XCTAssertEqual(YapDeleteScrubEngine.wordStep, 30)
        XCTAssertEqual(YapTouchGestureOptions.all.backspaceSwipeSensitivity, 1)
        XCTAssertEqual(YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: 390)).effectiveSweepThreshold, 14)
        // A little over half a step for the first, and a whole one for each after it.
        XCTAssertEqual(distances(1), [20, 29, 38, 47])
        let words = distances(1, pointsPerSecond: 1_000)
        XCTAssertEqual(zip(words.dropFirst(2), words.dropFirst()).map { $0 - $1 }, [30, 30])
    }

    func testGentleGoesFurtherForEachAndSensitiveLessFar() {
        // 15 pt a character, 9 and 4.5.
        XCTAssertEqual(distances(0.5), [34, 49, 64, 79])
        XCTAssertEqual(distances(2), [13, 18, 22, 27])
        for speed in [100.0, 1_000] {
            let gentle = distances(0.5, pointsPerSecond: speed), usual = distances(1, pointsPerSecond: speed)
            let sensitive = distances(2, pointsPerSecond: speed)
            XCTAssertEqual([gentle, usual, sensitive].map(\.count), [4, 4, 4])
            XCTAssertTrue(zip(gentle.dropFirst(), usual.dropFirst()).allSatisfy { $0 > $1 }, "\(speed)")
            XCTAssertTrue(zip(usual.dropFirst(), sensitive.dropFirst()).allSatisfy { $0 > $1 }, "\(speed)")
        }
        // Every step of the slider moves it the same way.
        let steps = stride(from: 0.4, through: 2.0, by: 0.1).map { YapBackspaceSwipe.scaled(24, by: $0) }
        XCTAssertTrue(zip(steps, steps.dropFirst()).allSatisfy { $0 > $1 })
    }

    func testACharacterComesBackAtEverySensitivityAndAFingerAtRestKeepsStill() {
        for sensitivity in [0.4, 0.5, 1, 1.5, 2] {
            let rig = YapGestureRig(text: "one two three", gestures: options(sensitivity))
            let step = YapBackspaceSwipe.scaled(YapDeleteScrubEngine.characterStep, by: sensitivity)
            let on = -(rig.arbiter.effectiveSweepThreshold + step)
            rig.down(1, key: .delete, time: 0)
            rig.slide(1, key: .delete, byX: on, time: 0.5)
            XCTAssertEqual(rig.text, "one two thr", "\(sensitivity)")
            // Trembling gives nothing back.
            XCTAssertEqual(rig.slide(1, key: .delete, byX: on + step / 2, time: 0.6).sweepRestores, 0)
            XCTAssertEqual(rig.slide(1, key: .delete, byX: on + step, time: 0.7).sweepRestores, 1)
            XCTAssertEqual(rig.text, "one two thre", "\(sensitivity)")
        }
    }

    func testAnOrdinaryTapIsNoSwipeHoweverSensitive() {
        let rig = YapGestureRig(text: "one two", gestures: options(2))
        rig.down(1, key: .delete, time: 0)
        rig.slide(1, key: .delete, byX: -9, time: 0.05)
        rig.up(1, time: 0.1)
        XCTAssertEqual(rig.text, "one tw")
    }

    func testOutOfRangeIsBroughtIn() throws {
        for (given, kept) in [(0.1, 0.4), (9, 2), (-1, 0.4), (.nan, 1), (.infinity, 1), (0.7, 0.7)] as [(Double, Double)] {
            XCTAssertEqual(options(given).backspaceSwipeSensitivity, kept)
            var changed = YapTouchGestureOptions.all
            changed.backspaceSwipeSensitivity = given
            XCTAssertEqual(changed.backspaceSwipeSensitivity, kept)
            XCTAssertEqual(YapKeyboardPreferences(backspaceSwipeSensitivity: given).backspaceSwipeSensitivity, kept)
            var preferences = YapKeyboardPreferences.default
            preferences.backspaceSwipeSensitivity = given
            XCTAssertEqual(preferences.backspaceSwipeSensitivity, kept)
            XCTAssertEqual(YapKeyboardRuntimeSettings(preferences: preferences).backspaceSwipeSensitivity, kept)
            XCTAssertEqual(YapKeyboardRuntimeSettings(backspaceSwipeSensitivity: given).backspaceSwipeSensitivity, kept)
        }
        func decode(_ json: String) throws -> YapKeyboardPreferences {
            try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode(#"{"backspaceSwipeSensitivity":50}"#).backspaceSwipeSensitivity, 2)
        XCTAssertEqual(try decode(#"{"backspaceSwipeSensitivity":"far"}"#).backspaceSwipeSensitivity, 1)
        XCTAssertEqual(try decode("{}").backspaceSwipeSensitivity, 1)
        XCTAssertTrue(try decode("{}").useAmbientContextForPredictions)
        XCTAssertFalse(try decode(#"{"useAmbientContextForPredictions":false}"#).useAmbientContextForPredictions)

        let changed = YapKeyboardPreferences(useAmbientContextForPredictions: false, backspaceSwipeSensitivity: 0.6)
        XCTAssertFalse(changed.isAtDefaults)
        XCTAssertEqual(try JSONDecoder().decode(YapKeyboardPreferences.self, from: JSONEncoder().encode(changed)), changed)
        XCTAssertEqual(changed.resettingSettings(), .default)
    }

    func testBothSettingsAreFoundInSettings() {
        for (query, id) in [("backspace", "keyboard.backspaceSensitivity"), ("swipe delete sensitivity", "keyboard.backspaceSensitivity"),
                            ("ambient context", "keyboard.ambientPredictions")] {
            XCTAssertTrue(YapSettingsCatalog.shown.search(query: query).contains { $0.id == id }, query)
            XCTAssertEqual(YapSettingsCatalog.target(for: id)?.screen, .keyboard)
        }
    }

    // MARK: Reed

    /// How many words a slide this long takes on Reed.
    private func reedWords(_ sensitivity: Double, left: CGFloat) throws -> Int {
        let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
        let layout = try XCTUnwrap(YapReedLayoutEngine.layout(snapshot))
        var arbiter = YapReedGestureArbiter(layout: layout, snapshot: snapshot)
        arbiter.backspaceSwipeSensitivity = sensitivity
        let start = CGPoint(x: 360, y: layout.barFrame.maxY + 30)
        _ = arbiter.touchBegan(1, at: start, time: 0)
        var words = 0
        for step in stride(from: CGFloat(2), through: left, by: 2) {
            let effects = arbiter.touchMoved(1, to: CGPoint(x: start.x - step, y: start.y), time: 0.002 * Double(step))
            words += effects.filter { $0 == .sweepDelete }.count
        }
        return words
    }

    func testReedScalesItsStepAndKeepsItsFlick() throws {
        XCTAssertEqual(YapReedGestureArbiter.sweepStep, 40)
        for sensitivity in [0.5, 1, 2] {
            XCTAssertEqual(try reedWords(sensitivity, left: 22), 0, "\(sensitivity)")
            XCTAssertEqual(try reedWords(sensitivity, left: 24), 1, "\(sensitivity)")
        }
        // 24 for the first, and then 40 each; 20 at 2, and two thirds of a 100 at a half.
        XCTAssertEqual(try reedWords(1, left: 64), 2)
        XCTAssertEqual(try reedWords(1, left: 144), 4)
        XCTAssertEqual(try reedWords(2, left: 64), 3)
        XCTAssertEqual(try reedWords(2, left: 144), 7)
        XCTAssertEqual(try reedWords(0.5, left: 64), 1)
        XCTAssertEqual(try reedWords(0.5, left: 144), 2)
    }
}
