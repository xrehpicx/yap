import XCTest
@testable import YapCore

/// "Slide to Type" and "Spacebar Slide & Swipe Delete": the two settings added with the
/// gestures, and what someone who saved their preferences before they existed gets.
final class YapKeyboardGesturePreferencesTests: XCTestCase {
    private func decode(_ json: String) throws -> YapKeyboardPreferences {
        try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data(json.utf8))
    }

    func testBothAreOnByDefault() {
        XCTAssertTrue(YapKeyboardPreferences.default.glideTyping)
        XCTAssertTrue(YapKeyboardPreferences.default.gboardGestures)
        XCTAssertTrue(YapKeyboardRuntimeSettings.default.glideTyping)
        XCTAssertTrue(YapKeyboardRuntimeSettings.default.gboardGestures)
        // The 21 of Build 10, these two, the theme, its appearance and its dock switch, the
        // color of the trail, how far a Delete swipe goes, and Ambient in the predictions.
        XCTAssertEqual(YapKeyboardPreferences.userConfigurableCount, 29)
    }

    func testPreferencesSavedBeforeTheGesturesExistedHaveBothOn() throws {
        // Exactly what Build 10 wrote: its 21 settings and the reset counter, no more.
        let build10 = """
        {"autoCapitalization":true,"autoCorrection":false,"checkSpelling":true,"predictiveTextBar":true,
         "enableCapsLock":true,"smartPunctuation":false,"periodShortcut":true,"adaptiveHitboxes":true,
         "keyboardClicks":false,"hapticFeedbackEnabled":true,"hapticKeyPress":true,"hapticModifiers":true,
         "hapticTrackpad":false,"keyPressCallouts":true,"spacebarTrackpad":false,"longPressAlternates":true,
         "slideChords":false,"defaultDeckMode":"abc","autoListenOnKeyboardOpen":false,"showToolbarExtras":true,
         "autoReturnToLetters":true,"dictionaryResetGeneration":3}
        """
        let old = try decode(build10)
        XCTAssertTrue(old.glideTyping)
        XCTAssertTrue(old.gboardGestures)
        // And nothing they had chosen has moved.
        XCTAssertFalse(old.autoCorrection)
        XCTAssertFalse(old.smartPunctuation)
        XCTAssertFalse(old.keyboardClicks)
        XCTAssertFalse(old.hapticTrackpad)
        XCTAssertFalse(old.spacebarTrackpad)
        XCTAssertFalse(old.slideChords)
        XCTAssertEqual(old.defaultDeckMode, .abc)
        XCTAssertFalse(old.autoListenOnKeyboardOpen)
        XCTAssertEqual(old.dictionaryResetGeneration, 3)

        XCTAssertTrue(try decode("{}").glideTyping)
        XCTAssertTrue(try decode("{}").gboardGestures)
        // A value that cannot be read is the default too, and costs no other setting.
        let odd = try decode(#"{"glideTyping":"yes","gboardGestures":null,"slideChords":false}"#)
        XCTAssertTrue(odd.glideTyping)
        XCTAssertTrue(odd.gboardGestures)
        XCTAssertFalse(odd.slideChords)
    }

    func testEachIsSavedAndReadBackAsItWasSet() throws {
        var preferences = YapKeyboardPreferences.default
        preferences.glideTyping = false
        var data = try JSONEncoder().encode(preferences)
        var back = try JSONDecoder().decode(YapKeyboardPreferences.self, from: data)
        XCTAssertFalse(back.glideTyping)
        XCTAssertTrue(back.gboardGestures)
        XCTAssertEqual(back, preferences)
        XCTAssertFalse(preferences.isAtDefaults)

        preferences = .default
        preferences.gboardGestures = false
        data = try JSONEncoder().encode(preferences)
        back = try JSONDecoder().decode(YapKeyboardPreferences.self, from: data)
        XCTAssertTrue(back.glideTyping)
        XCTAssertFalse(back.gboardGestures)
        XCTAssertFalse(preferences.isAtDefaults)
        XCTAssertTrue(preferences.resettingSettings().gboardGestures, "Reset Keyboard Settings switches it back on")

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["glideTyping"] as? Bool, true)
        XCTAssertEqual(object["gboardGestures"] as? Bool, false)
    }

    func testEachReachesTheKeyboardAsItsOwnSwitch() {
        var preferences = YapKeyboardPreferences.default
        preferences.glideTyping = false
        var runtime = YapKeyboardRuntimeSettings(preferences: preferences)
        XCTAssertFalse(runtime.glideTyping)
        XCTAssertTrue(runtime.gboardGestures)
        XCTAssertTrue(runtime.spacebarTrackpad, "the trackpad has a switch of its own")

        preferences = .default
        preferences.gboardGestures = false
        runtime = YapKeyboardRuntimeSettings(preferences: preferences)
        XCTAssertTrue(runtime.glideTyping)
        XCTAssertFalse(runtime.gboardGestures)
        XCTAssertTrue(runtime.spacebarTrackpad)

        // A change made in Settings while the keyboard is up is a change to its settings.
        let update = YapKeyboardPreferenceUpdate.resolve(from: .default, to: preferences)
        XCTAssertFalse(update.settings.gboardGestures)
        XCTAssertNil(update.switchesToABC)
        XCTAssertFalse(update.forgetsLearning)
    }

    func testTheArbiterLooksForNoGestureUntilItIsToldTo() {
        let arbiter = YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: 390))
        XCTAssertEqual(arbiter.gestures, .none)
        XCTAssertEqual(YapTouchGestureOptions.all, YapTouchGestureOptions(glide: true, spaceSlide: true, backspaceSweep: true))
    }
}
