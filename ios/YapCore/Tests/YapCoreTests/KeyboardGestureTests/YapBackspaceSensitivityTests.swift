import CoreGraphics
import XCTest
@testable import YapCore

/// "Delete Swipe Sensitivity": how far the finger goes for each word.
final class YapBackspaceSensitivityTests: XCTestCase {
    private func options(_ sensitivity: Double) -> YapTouchGestureOptions {
        YapTouchGestureOptions(backspaceSweep: true, backspaceSwipeSensitivity: sensitivity)
    }

    /// How far left the finger is as each of the first four words goes, to the point.
    private func distances(_ sensitivity: Double) -> [CGFloat] {
        let rig = YapGestureRig(text: "one two three four five six seven", gestures: options(sensitivity))
        rig.down(1, key: .delete, time: 0)
        var found: [CGFloat] = []
        for left in 1...200 where found.count < 4 {
            let effects = rig.slide(1, key: .delete, byX: -CGFloat(left), time: 0.01 * Double(left))
            for _ in 0..<effects.sweepDeletes { found.append(CGFloat(left)) }
        }
        return found
    }

    func testAtOneItIsExactlyWhatItWas() {
        XCTAssertEqual(YapTouchArbiter.sweepThreshold, 14)
        XCTAssertEqual(YapTouchArbiter.sweepStep, 24)
        XCTAssertEqual(YapTouchArbiter.sweepHysteresis, 8)
        XCTAssertEqual(YapTouchGestureOptions.all.backspaceSwipeSensitivity, 1)
        let arbiter = YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: 390))
        XCTAssertEqual(arbiter.effectiveSweepThreshold, 14)
        XCTAssertEqual(arbiter.effectiveSweepStep, 24)
        XCTAssertEqual(arbiter.effectiveSweepHysteresis, 8)
        XCTAssertEqual(distances(1), [14, 38, 62, 86])
    }

    func testGentleGoesFurtherForEachWordAndSensitiveLessFar() {
        let gentle = distances(0.5), usual = distances(1), sensitive = distances(2)
        // 40 pt a word, 24 and 12.
        XCTAssertEqual(gentle, [24, 64, 104, 144])
        XCTAssertEqual(sensitive, [10, 22, 34, 46])
        for (index, distance) in usual.enumerated() {
            XCTAssertGreaterThan(gentle[index], distance)
            XCTAssertLessThan(sensitive[index], distance)
        }
        // Every step on the way there is one the finger can tell from the last.
        let steps = stride(from: 0.4, through: 2.0, by: 0.1).map { YapBackspaceSwipe.scaled(24, by: $0) }
        XCTAssertTrue(zip(steps, steps.dropFirst()).allSatisfy { $0 > $1 })
    }

    func testAWordComesBackAtEverySensitivityAndAFingerAtRestKeepsStill() {
        for sensitivity in [0.4, 0.5, 1, 1.5, 2] {
            let rig = YapGestureRig(text: "one two three", gestures: options(sensitivity))
            let threshold = rig.arbiter.effectiveSweepThreshold
            let slack = rig.arbiter.effectiveSweepHysteresis
            rig.down(1, key: .delete, time: 0)
            rig.slide(1, key: .delete, byX: -(threshold + 0.5), time: 0.1)
            XCTAssertEqual(rig.text, "one two ", "\(sensitivity)")
            // Trembling at the edge gives nothing back.
            XCTAssertEqual(rig.slide(1, key: .delete, byX: -(threshold - slack / 2), time: 0.2).sweepRestores, 0)
            XCTAssertEqual(rig.slide(1, key: .delete, byX: 0, time: 0.3).sweepRestores, 1)
            XCTAssertEqual(rig.text, "one two three", "\(sensitivity)")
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
