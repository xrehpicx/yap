import XCTest
@testable import YapCore

/// Yap Keyboard's preferences in the shared store, and the settings added with them.
final class YapBuild8SettingsTests: XCTestCase {

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild8Settings-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = "com.yap.tests.build8-settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private func json(_ text: String) -> Data {
        Data(text.utf8)
    }

    // MARK: - Keyboard Preferences: The Model

    func testKeyboardPreferencesDefaultToTheSystemKeyboardsBehavior() {
        let prefs = YapKeyboardPreferences.default
        XCTAssertEqual(prefs, YapKeyboardPreferences())
        for isOn in [
            prefs.autoCapitalization, prefs.autoCorrection, prefs.checkSpelling, prefs.predictiveTextBar,
            prefs.enableCapsLock, prefs.smartPunctuation, prefs.periodShortcut, prefs.adaptiveHitboxes,
            prefs.keyboardClicks, prefs.hapticFeedbackEnabled, prefs.hapticKeyPress, prefs.hapticModifiers,
            prefs.hapticTrackpad, prefs.keyPressCallouts, prefs.spacebarTrackpad, prefs.longPressAlternates,
            prefs.slideChords, prefs.glideTyping, prefs.gboardGestures, prefs.showToolbarExtras,
            prefs.autoReturnToLetters, prefs.blendWithBottomDock, prefs.useAmbientContextForPredictions,
            prefs.suggestsFollowUps, prefs.holdSpaceLens
        ] {
            XCTAssertTrue(isOn)
        }
        XCTAssertEqual(prefs.defaultDeckMode, .abc)
        XCTAssertEqual(prefs.themeID, .systemGlass)
        XCTAssertEqual(prefs.themeAppearance, .automatic)
        XCTAssertEqual(prefs.glideTrailColor, .themeAccent)
        XCTAssertEqual(prefs.backspaceSwipeSensitivity, 1)
        XCTAssertNil(prefs.dragAnimationStyle, "it goes by the theme")
        XCTAssertEqual(
            prefs.autoListenOnKeyboardOpen, YapSettings().autoListenOnKeyboardAppear,
            "the same default as the setting it took over from"
        )
        XCTAssertEqual(prefs.dictionaryResetGeneration, 0)
        XCTAssertNil(prefs.dictionaryResetAt)
        XCTAssertTrue(prefs.isAtDefaults)
    }

    /// Every setting is its own key on disk: a field that is added, renamed or dropped by
    /// mistake shows up here.
    func testKeyboardPreferencesEncodeEverySetting() throws {
        let data = try JSONEncoder().encode(YapKeyboardPreferences.default)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let settings: Set<String> = [
            "autoCapitalization", "autoCorrection", "checkSpelling", "predictiveTextBar", "enableCapsLock",
            "smartPunctuation", "periodShortcut", "adaptiveHitboxes", "useAmbientContextForPredictions", "suggestsFollowUps",
            "keyboardClicks", "hapticFeedbackEnabled", "hapticKeyPress", "hapticModifiers", "hapticTrackpad",
            "keyPressCallouts", "spacebarTrackpad", "longPressAlternates", "slideChords",
            "glideTyping", "gboardGestures", "backspaceSwipeSensitivity", "holdSpaceLens", "dragAnimationStyle",
            "defaultDeckMode", "autoListenOnKeyboardOpen", "showToolbarExtras", "autoReturnToLetters",
            "themeID", "themeAppearance", "blendWithBottomDock", "glideTrailColor"
        ]
        XCTAssertEqual(settings.count, YapKeyboardPreferences.userConfigurableCount)
        XCTAssertEqual(Set(object.keys), settings.union(["dictionaryResetGeneration"]), "a nil date is left out")
        XCTAssertEqual(object["defaultDeckMode"] as? String, "abc")
        XCTAssertEqual(object["themeID"] as? String, "systemGlass")
        XCTAssertEqual(object["themeAppearance"] as? String, "automatic")
    }

    func testKeyboardPreferencesRoundTripWithEverySettingChanged() throws {
        let changed = YapKeyboardPreferences(
            autoCapitalization: false, autoCorrection: false, checkSpelling: false, predictiveTextBar: false,
            enableCapsLock: false, smartPunctuation: false, periodShortcut: false, adaptiveHitboxes: false,
            useAmbientContextForPredictions: false, suggestsFollowUps: false,
            keyboardClicks: false, hapticFeedbackEnabled: false, hapticKeyPress: false, hapticModifiers: false,
            hapticTrackpad: false, keyPressCallouts: false, spacebarTrackpad: false, longPressAlternates: false,
            slideChords: false, glideTyping: false, gboardGestures: false,
            backspaceSwipeSensitivity: 0.7, holdSpaceLens: false, dragAnimationStyle: .frost, defaultDeckMode: .voice,
            autoListenOnKeyboardOpen: false, showToolbarExtras: false,
            autoReturnToLetters: false, themeID: .bramsOrange, themeAppearance: .light, blendWithBottomDock: false,
            dictionaryResetGeneration: 4, dictionaryResetAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertFalse(changed.isAtDefaults)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(YapKeyboardPreferences.self, from: encoder.encode(changed)), changed)
    }

    func testKeyboardPreferencesDecodeTolerantly() throws {
        let decoder = JSONDecoder()
        // Nothing saved in it: every default.
        XCTAssertEqual(try decoder.decode(YapKeyboardPreferences.self, from: json("{}")), .default)
        // Saved by a build that knew fewer settings: what is there is kept, the rest default.
        let older = try decoder.decode(
            YapKeyboardPreferences.self,
            from: json(#"{"autoCorrection":false,"defaultDeckMode":"abc","keyboardClicks":false}"#)
        )
        var expected = YapKeyboardPreferences.default
        expected.autoCorrection = false
        expected.defaultDeckMode = .abc
        expected.keyboardClicks = false
        XCTAssertEqual(older, expected)
        // Saved by a later build: keys this one does not know are ignored, and a deck it
        // does not know reads as the default one.
        let newer = try decoder.decode(
            YapKeyboardPreferences.self,
            from: json(#"{"swipeTyping":true,"defaultDeckMode":"emoji","slideChords":false}"#)
        )
        XCTAssertEqual(newer.defaultDeckMode, .abc)
        XCTAssertFalse(newer.slideChords)
        XCTAssertTrue(newer.autoCorrection)
        // A value of the wrong kind costs that one setting, not the others.
        let odd = try decoder.decode(
            YapKeyboardPreferences.self,
            from: json(#"{"autoCapitalization":"no","periodShortcut":false,"dictionaryResetGeneration":"3","dictionaryResetAt":"soon"}"#)
        )
        XCTAssertTrue(odd.autoCapitalization)
        XCTAssertFalse(odd.periodShortcut)
        XCTAssertEqual(odd.dictionaryResetGeneration, 0)
        XCTAssertNil(odd.dictionaryResetAt)
        // A generation that went negative somehow is not taken as it is.
        XCTAssertEqual(
            try decoder.decode(YapKeyboardPreferences.self, from: json(#"{"dictionaryResetGeneration":-2}"#)).dictionaryResetGeneration,
            0
        )
        // Not an object at all.
        XCTAssertEqual(try decoder.decode(YapKeyboardPreferences.self, from: json("[1,2]")), .default)
    }

    func testTheHapticMasterSwitchGatesEachHaptic() {
        var prefs = YapKeyboardPreferences.default
        XCTAssertTrue(prefs.effectiveKeyPressHaptics)
        XCTAssertTrue(prefs.effectiveModifierHaptics)
        XCTAssertTrue(prefs.effectiveTrackpadHaptics)
        XCTAssertTrue(prefs.hasAnyHaptics)

        prefs.hapticModifiers = false
        XCTAssertTrue(prefs.effectiveKeyPressHaptics)
        XCTAssertFalse(prefs.effectiveModifierHaptics)
        XCTAssertTrue(prefs.hasAnyHaptics)

        prefs.hapticFeedbackEnabled = false
        XCTAssertFalse(prefs.effectiveKeyPressHaptics)
        XCTAssertFalse(prefs.effectiveModifierHaptics)
        XCTAssertFalse(prefs.effectiveTrackpadHaptics)
        XCTAssertFalse(prefs.hasAnyHaptics)
        XCTAssertTrue(prefs.hapticKeyPress, "the choices under the master switch are kept for when it comes back on")

        prefs.hapticFeedbackEnabled = true
        prefs.hapticKeyPress = false
        prefs.hapticTrackpad = false
        XCTAssertFalse(prefs.hasAnyHaptics)
    }

    func testDeckModesAreNamedForThePicker() {
        XCTAssertEqual(YapKeyboardDeckMode.allCases, [.abc, .voice])
        // Native Keyboard is the default and out of beta.
        XCTAssertEqual(YapKeyboardDeckMode.voice.displayTitle, "Voice-Only")
        XCTAssertEqual(YapKeyboardDeckMode.abc.displayTitle, "Native Keyboard")
        XCTAssertEqual(YapKeyboardDeckMode.abc.id, "abc")
    }

    // MARK: - Keyboard Preferences: The Shared Store

    func testKeyboardPreferencesAreSavedInTheSharedContainerAndReadByAnotherProcess() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        XCTAssertEqual(store.loadKeyboardPreferences(), .default)

        var prefs = YapKeyboardPreferences.default
        prefs.adaptiveHitboxes = false
        prefs.defaultDeckMode = .abc
        prefs.hapticTrackpad = false
        XCTAssertTrue(store.saveKeyboardPreferences(prefs))
        XCTAssertEqual(store.loadKeyboardPreferences(), prefs)

        // Its own file, beside the others.
        let file = store.containerURL.appendingPathComponent("yap.shared.keyboardPreferences.v1.json")
        XCTAssertEqual(YapSharedStore.keyboardPreferencesKey, "yap.shared.keyboardPreferences.v1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        // The keyboard extension is another store on the same container.
        let keyboard = YapSharedStore(
            customContainerURL: store.containerURL,
            customDefaults: UserDefaults(suiteName: "com.yap.tests.build8-other.\(UUID().uuidString)"),
            enableDarwinNotifications: false
        )
        XCTAssertEqual(keyboard.loadKeyboardPreferences(), prefs)

        // A file that cannot be read is the defaults, not a crash.
        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(store.loadKeyboardPreferences(), .default)
    }

    func testTheDarwinNotificationForKeyboardPreferencesHasItsOwnName() {
        XCTAssertEqual(
            YapDarwinNotification.keyboardPreferencesChanged.rawValue,
            "com.yap-dictate.ios.darwin.keyboardPreferencesChanged"
        )
        XCTAssertTrue(YapDarwinNotification.allCases.contains(.keyboardPreferencesChanged))
        XCTAssertEqual(
            Set(YapDarwinNotification.allCases.map(\.rawValue)).count, YapDarwinNotification.allCases.count,
            "no two notifications share a name"
        )
    }

    /// Before the preferences existed the keyboard read "Listen When Keyboard Appears" from
    /// `YapSettings`, and the keyboard extension still does. The two must never disagree.
    func testAutoListenStaysInStepWithTheSettingTheKeyboardReads() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }

        // Someone who had turned it off updates: with nothing saved yet, it is still off.
        var settings = store.loadSettings()
        XCTAssertTrue(settings.autoListenOnKeyboardAppear)
        settings.autoListenOnKeyboardAppear = false
        store.saveSettings(settings)
        XCTAssertFalse(store.loadKeyboardPreferences().autoListenOnKeyboardOpen)

        // Changing something else keeps it off, in both places.
        store.updateKeyboardPreferences { $0.keyboardClicks = false }
        XCTAssertFalse(store.loadKeyboardPreferences().autoListenOnKeyboardOpen)
        XCTAssertFalse(store.loadSettings().autoListenOnKeyboardAppear)

        // Turning it on in the preferences turns it on for the keyboard.
        store.updateKeyboardPreferences { $0.autoListenOnKeyboardOpen = true }
        XCTAssertTrue(store.loadSettings().autoListenOnKeyboardAppear)
        XCTAssertFalse(store.loadKeyboardPreferences().keyboardClicks)

        // And off again. The rest of the settings are not disturbed by the write-through.
        var withWords = store.loadSettings()
        withWords.autoCopyDictations = true
        store.saveSettings(withWords)
        store.updateKeyboardPreferences { $0.autoListenOnKeyboardOpen = false }
        XCTAssertFalse(store.loadSettings().autoListenOnKeyboardAppear)
        XCTAssertTrue(store.loadSettings().autoCopyDictations)
    }

    func testUpdatingWithNoChangeWritesNothing() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let file = store.containerURL.appendingPathComponent("\(YapSharedStore.keyboardPreferencesKey).json")

        XCTAssertEqual(store.updateKeyboardPreferences { _ in }, .default)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        let saved = store.updateKeyboardPreferences { $0.slideChords = false }
        XCTAssertFalse(saved.slideChords)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(store.loadKeyboardPreferences(), saved)
    }

    func testResettingTheKeyboardDictionaryMovesTheGenerationOnAndKeepsEverySetting() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        store.updateKeyboardPreferences {
            $0.autoCorrection = false
            $0.defaultDeckMode = .abc
        }

        let first = store.resetKeyboardLearning(now: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(first.dictionaryResetGeneration, 1)
        XCTAssertEqual(first.dictionaryResetAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertFalse(first.autoCorrection, "the settings are not what was reset")
        XCTAssertEqual(first.defaultDeckMode, .abc)
        XCTAssertEqual(store.loadKeyboardPreferences(), first)

        // Each one is a new generation, so a keyboard that missed one still sees it is behind.
        let second = store.resetKeyboardLearning(now: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(second.dictionaryResetGeneration, 2)
        XCTAssertEqual(second.dictionaryResetAt, Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(store.loadKeyboardPreferences().dictionaryResetGeneration, 2)

        // The date survives the trip through the store's file.
        XCTAssertEqual(store.loadKeyboardPreferences().dictionaryResetAt, Date(timeIntervalSince1970: 2_000))
    }

    func testResettingKeyboardSettingsLeavesWhatTheKeyboardHasLearned() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        store.updateKeyboardPreferences {
            $0.periodShortcut = false
            $0.hapticFeedbackEnabled = false
            $0.autoListenOnKeyboardOpen = false
        }
        store.resetKeyboardLearning(now: Date(timeIntervalSince1970: 3_000))
        XCTAssertFalse(store.loadKeyboardPreferences().isAtDefaults)

        let reset = store.resetKeyboardPreferences()
        XCTAssertTrue(reset.isAtDefaults)
        XCTAssertTrue(reset.periodShortcut)
        XCTAssertTrue(reset.hapticFeedbackEnabled)
        XCTAssertEqual(reset.dictionaryResetGeneration, 1, "a reset of the settings does not ask the keyboard to forget again, or to un-forget")
        XCTAssertEqual(reset.dictionaryResetAt, Date(timeIntervalSince1970: 3_000))
        XCTAssertEqual(store.loadKeyboardPreferences(), reset)
        XCTAssertEqual(
            store.loadSettings().autoListenOnKeyboardAppear, YapKeyboardPreferences.default.autoListenOnKeyboardOpen,
            "the keyboard's own copy goes back to the default with it"
        )
    }

    // MARK: - Settings Added in 0.1.87

    func testNewSettingsHaveTheirDefaults() {
        let settings = YapSettings()
        XCTAssertFalse(settings.autoStartAmbientOnLaunch)
        XCTAssertTrue(settings.autoResumeAmbientAfterInterruption)
        XCTAssertTrue(settings.mirrorMacLiveActivity)
        XCTAssertTrue(settings.useRealPhotoDayCovers)
        XCTAssertTrue(settings.visualCaptureAutoOCR)
        XCTAssertTrue(settings.syncVisualMediaToMac)
        XCTAssertFalse(settings.saveSnapsToPhotos)
        XCTAssertTrue(settings.soundTaggingEnabled)
        XCTAssertTrue(settings.moodAnalysisEnabled)
    }

    /// Settings saved by 0.1.84 have none of the new keys. Everything the user had set
    /// is kept, and the new settings read as their defaults.
    func testSettingsSavedByAnEarlierBuildKeepWhatWasSetAndGainTheNewDefaults() throws {
        let saved = json(#"""
        {
          "privacyLockEnabled": true,
          "autoCopyDictations": true,
          "bridgeKeepWarmMinutes": 15,
          "defaultCatchUpWindow": 5,
          "autoListenOnKeyboardAppear": false,
          "vocabulary": [],
          "snippets": []
        }
        """#)
        let settings = try JSONDecoder().decode(YapSettings.self, from: saved)
        XCTAssertTrue(settings.privacyLockEnabled)
        XCTAssertTrue(settings.autoCopyDictations)
        XCTAssertEqual(settings.bridgeKeepWarmMinutes, 15)
        XCTAssertEqual(settings.defaultCatchUpWindow, .fiveMinutes)
        XCTAssertFalse(settings.autoListenOnKeyboardAppear)
        XCTAssertTrue(settings.vocabulary.isEmpty, "an emptied vocabulary is not refilled with the seeds")

        let fresh = YapSettings()
        XCTAssertEqual(settings.autoStartAmbientOnLaunch, fresh.autoStartAmbientOnLaunch)
        XCTAssertEqual(settings.autoResumeAmbientAfterInterruption, fresh.autoResumeAmbientAfterInterruption)
        XCTAssertEqual(settings.mirrorMacLiveActivity, fresh.mirrorMacLiveActivity)
        XCTAssertEqual(settings.useRealPhotoDayCovers, fresh.useRealPhotoDayCovers)
        XCTAssertEqual(settings.visualCaptureAutoOCR, fresh.visualCaptureAutoOCR)
        XCTAssertEqual(settings.syncVisualMediaToMac, fresh.syncVisualMediaToMac)
        XCTAssertEqual(settings.saveSnapsToPhotos, fresh.saveSnapsToPhotos)
        XCTAssertEqual(settings.soundTaggingEnabled, fresh.soundTaggingEnabled)
        XCTAssertEqual(settings.moodAnalysisEnabled, fresh.moodAnalysisEnabled)
    }

    func testNewSettingsRoundTripAndTolerateValuesOfTheWrongKind() throws {
        var settings = YapSettings()
        settings.autoStartAmbientOnLaunch = true
        settings.autoResumeAmbientAfterInterruption = false
        settings.mirrorMacLiveActivity = false
        settings.useRealPhotoDayCovers = false
        settings.visualCaptureAutoOCR = false
        settings.syncVisualMediaToMac = false
        settings.saveSnapsToPhotos = true
        settings.soundTaggingEnabled = false
        settings.moodAnalysisEnabled = false
        XCTAssertEqual(try JSONDecoder().decode(YapSettings.self, from: JSONEncoder().encode(settings)), settings)

        // One new key of the wrong kind falls back by itself; the rest of the settings,
        // old and new, are read as saved.
        let odd = try JSONDecoder().decode(YapSettings.self, from: json(#"""
        {"autoCopyDictations": true, "saveSnapsToPhotos": "yes", "moodAnalysisEnabled": false, "mirrorMacLiveActivity": 0}
        """#))
        XCTAssertTrue(odd.autoCopyDictations)
        XCTAssertFalse(odd.saveSnapsToPhotos)
        XCTAssertFalse(odd.moodAnalysisEnabled)
        XCTAssertTrue(odd.mirrorMacLiveActivity)
    }

    func testNewSettingsSurviveTheSharedStore() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        var settings = store.loadSettings()
        settings.autoStartAmbientOnLaunch = true
        settings.saveSnapsToPhotos = true
        settings.soundTaggingEnabled = false
        store.saveSettings(settings)
        XCTAssertEqual(store.loadSettings(), settings)
    }

    // MARK: - Compute Preference Added in 0.1.87

    func testComputePreferenceStreamingDefaultsAndTolerantDecoding() throws {
        let fresh = YapComputePreference()
        XCTAssertTrue(fresh.thinClientStreamingEnabled)
        XCTAssertTrue(fresh.skipEagerLocalModelLoad)

        // Saved by 0.1.84: the mode, order and offer are kept; the new two default.
        let id = UUID()
        let saved = json(#"""
        {"mode":{"kind":"thisDeviceOnly"},"fallbackToDeviceIfUnavailable":false,"macPriorityOrder":["\#(id.uuidString)"],"macComputeOfferPending":true}
        """#)
        let older = try JSONDecoder().decode(YapComputePreference.self, from: saved)
        var expected = YapComputePreference(
            mode: older.mode, fallbackToDeviceIfUnavailable: false, macPriorityOrder: [id], macComputeOfferPending: true
        )
        XCTAssertEqual(older, expected)
        XCTAssertTrue(older.thinClientStreamingEnabled)
        XCTAssertTrue(older.skipEagerLocalModelLoad)

        // Round trip with both off.
        expected.thinClientStreamingEnabled = false
        expected.skipEagerLocalModelLoad = false
        XCTAssertEqual(try JSONDecoder().decode(YapComputePreference.self, from: JSONEncoder().encode(expected)), expected)

        // Of the wrong kind: the defaults, and nothing else is lost.
        let odd = try JSONDecoder().decode(
            YapComputePreference.self,
            from: json(#"{"fallbackToDeviceIfUnavailable":false,"thinClientStreamingEnabled":"on","skipEagerLocalModelLoad":3}"#)
        )
        XCTAssertFalse(odd.fallbackToDeviceIfUnavailable)
        XCTAssertTrue(odd.thinClientStreamingEnabled)
        XCTAssertTrue(odd.skipEagerLocalModelLoad)
    }

    /// The streaming switch never overrides the mode: on This iPhone Only no audio may go
    /// to a Mac, whatever the switch says.
    func testStreamingIsOnlyEverAllowedWhereTheModeAllowsAMac() {
        var preference = YapComputePreference(mode: .automatic)
        XCTAssertTrue(preference.allowsThinClientStreaming)
        XCTAssertTrue(preference.skipsEagerLocalModelLoad)

        preference.mode = .specificMac(UUID())
        XCTAssertTrue(preference.allowsThinClientStreaming)

        preference.mode = .thisDeviceOnly
        XCTAssertTrue(preference.thinClientStreamingEnabled, "the switch itself is left as it was")
        XCTAssertFalse(preference.allowsThinClientStreaming)
        XCTAssertFalse(preference.skipsEagerLocalModelLoad, "this iPhone is doing the work, so its models are loaded")

        preference.mode = .automatic
        preference.thinClientStreamingEnabled = false
        XCTAssertFalse(preference.allowsThinClientStreaming)
        XCTAssertFalse(preference.skipsEagerLocalModelLoad)

        preference.thinClientStreamingEnabled = true
        preference.skipEagerLocalModelLoad = false
        XCTAssertTrue(preference.allowsThinClientStreaming)
        XCTAssertFalse(preference.skipsEagerLocalModelLoad)
    }

    func testComputePreferenceStreamingSurvivesTheSharedStoreAndPruning() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        var preference = store.loadComputePreference()
        preference.thinClientStreamingEnabled = false
        preference.skipEagerLocalModelLoad = false
        store.saveComputePreference(preference)
        XCTAssertEqual(store.loadComputePreference(), preference)

        var pruned = store.loadComputePreference()
        pruned.prune(to: [])
        pruned.choose(.thisDeviceOnly)
        XCTAssertFalse(pruned.thinClientStreamingEnabled, "choosing a mode does not turn streaming back on")
        XCTAssertFalse(pruned.skipEagerLocalModelLoad)
    }

    // MARK: - Auto-Start on App Open

    /// The switch is asked at launch, or once the setup guide is off the screen. Whichever
    /// comes first is the one look there is.
    func testAmbientAutoStartsOncePerLaunch() {
        var autoStart = YapAmbientAutoStart()
        XCTAssertFalse(autoStart.wasConsidered)
        XCTAssertTrue(autoStart.consider(
            isEnabled: true, isAmbientListening: false, isMeetingActive: false, isMicrophoneOrScreenTaken: false
        ))
        XCTAssertTrue(autoStart.wasConsidered)
        // Asked again, after the guide is dismissed or by a second scene: nothing more.
        XCTAssertFalse(autoStart.consider(
            isEnabled: true, isAmbientListening: false, isMeetingActive: false, isMicrophoneOrScreenTaken: false
        ))
    }

    func testAmbientAutoStartNeverStartsWhatIsAlreadyOn() {
        var listening = YapAmbientAutoStart()
        XCTAssertFalse(listening.consider(
            isEnabled: true, isAmbientListening: true, isMeetingActive: false, isMicrophoneOrScreenTaken: false
        ))
        var meeting = YapAmbientAutoStart()
        XCTAssertFalse(meeting.consider(
            isEnabled: true, isAmbientListening: false, isMeetingActive: true, isMicrophoneOrScreenTaken: false
        ))
        var dictating = YapAmbientAutoStart()
        XCTAssertFalse(dictating.consider(
            isEnabled: true, isAmbientListening: false, isMeetingActive: false, isMicrophoneOrScreenTaken: true
        ))
        // The look was used up each time: Ambient does not come on a while into using Yap.
        for var used in [listening, meeting, dictating] {
            XCTAssertTrue(used.wasConsidered)
            XCTAssertFalse(used.consider(
                isEnabled: true, isAmbientListening: false, isMeetingActive: false, isMicrophoneOrScreenTaken: false
            ))
        }
    }

    /// With the switch off nothing is used up, so turning it on during the setup guide
    /// still counts when the guide is dismissed.
    func testAmbientAutoStartWaitsForTheSwitch() {
        var autoStart = YapAmbientAutoStart()
        XCTAssertFalse(autoStart.consider(
            isEnabled: false, isAmbientListening: false, isMeetingActive: false, isMicrophoneOrScreenTaken: false
        ))
        XCTAssertFalse(autoStart.wasConsidered)
        XCTAssertTrue(autoStart.consider(
            isEnabled: true, isAmbientListening: false, isMeetingActive: false, isMicrophoneOrScreenTaken: false
        ))
    }

    // MARK: - Resume After Calls & Interruptions

    private func afterInterruption(
        autoResume: Bool,
        ambient: Bool = true,
        meeting: Bool = false,
        bridge: Bool = false,
        systemAllowsResume: Bool = true
    ) -> YapAmbientResumePolicy.Decision {
        YapAmbientResumePolicy.afterInterruption(
            autoResume: autoResume,
            isAmbientListening: ambient,
            isMeetingActive: meeting,
            keepsBridgeWarm: bridge,
            systemAllowsResume: systemAllowsResume
        )
    }

    func testAmbientIsPickedUpAgainAfterACallWhenTheSwitchIsOn() {
        XCTAssertEqual(
            afterInterruption(autoResume: true),
            .init(endsAmbientListening: false, revivesEngine: true)
        )
        // The default.
        XCTAssertEqual(
            afterInterruption(autoResume: YapSettings().autoResumeAmbientAfterInterruption),
            .init(endsAmbientListening: false, revivesEngine: true)
        )
    }

    func testAmbientEndsAfterACallWhenTheSwitchIsOff() {
        // Not left paused, and the microphone is not brought back for it.
        XCTAssertEqual(
            afterInterruption(autoResume: false),
            .init(endsAmbientListening: true, revivesEngine: false)
        )
    }

    /// iOS does not always allow the audio to resume. Nothing is started then, and with
    /// the switch off Ambient Listening still ends: coming back to Yap must not start it.
    func testWhenIOSDoesNotAllowResumingNothingIsStarted() {
        XCTAssertEqual(
            afterInterruption(autoResume: true, systemAllowsResume: false),
            .init(endsAmbientListening: false, revivesEngine: false)
        )
        XCTAssertEqual(
            afterInterruption(autoResume: false, systemAllowsResume: false),
            .init(endsAmbientListening: true, revivesEngine: false)
        )
    }

    /// The switch is about Ambient Listening. A meeting being recorded carries on after
    /// the call, and so does the keyboard's voice bridge.
    func testAMeetingAndTheVoiceBridgeCarryOnWithTheSwitchOff() {
        XCTAssertEqual(
            afterInterruption(autoResume: false, ambient: true, meeting: true),
            .init(endsAmbientListening: true, revivesEngine: true),
            "Ambient underneath the meeting ends; the meeting gets its microphone back"
        )
        XCTAssertEqual(
            afterInterruption(autoResume: false, ambient: false, meeting: true),
            .init(endsAmbientListening: false, revivesEngine: true)
        )
        XCTAssertEqual(
            afterInterruption(autoResume: false, ambient: true, bridge: true),
            .init(endsAmbientListening: true, revivesEngine: true)
        )
        XCTAssertEqual(
            afterInterruption(autoResume: false, ambient: false, bridge: true),
            .init(endsAmbientListening: false, revivesEngine: true)
        )
    }

    func testNothingIsEndedOrStartedWhenNothingWasRunning() {
        for autoResume in [true, false] {
            XCTAssertEqual(
                afterInterruption(autoResume: autoResume, ambient: false),
                .init(endsAmbientListening: false, revivesEngine: false)
            )
        }
    }

    /// While an interruption is unanswered the capture takes nothing in, whatever brings
    /// the microphone back; answered, it does again.
    func testAnInterruptedCaptureTakesNothingInUntilItIsAnswered() {
        var gate = YapCaptureGate()
        gate.begin()
        XCTAssertTrue(gate.admitsAudio)
        XCTAssertTrue(gate.setPaused(true, reason: .interruption))
        XCTAssertFalse(gate.admitsAudio)
        // A dictation during the call comes and goes; the capture is still held.
        gate.setPaused(true, reason: .dictation)
        gate.setPaused(false, reason: .dictation)
        XCTAssertFalse(gate.admitsAudio)
        XCTAssertTrue(gate.setPaused(false, reason: .interruption))
        XCTAssertTrue(gate.admitsAudio)
        // Ended instead: there is nothing left to lift.
        gate.setPaused(true, reason: .interruption)
        gate.end()
        XCTAssertFalse(gate.setPaused(false, reason: .interruption))
        XCTAssertFalse(gate.admitsAudio)
    }

    // MARK: - Whose Interruption Is Over

    /// What the speech service does when it hears an interruption is over, with the
    /// app's answer to it: `YapSpeechService.answerInterruption` and
    /// `YapAppModel.microphoneCameBack`. Returns whether Ambient Listening was ended.
    private func interruptionIsOver(
        _ interruptions: inout YapAmbientInterruptions,
        autoResume: Bool,
        isAmbientListening: Bool = true
    ) -> Bool {
        guard interruptions.interruptionEnded() else { return false }
        let ends = afterInterruption(autoResume: autoResume, ambient: isAmbientListening).endsAmbientListening
        if ends {
            interruptions.captureEnded()
        }
        return ends
    }

    func testAnInterruptionOfTheRunningCaptureIsAnsweredOnce() {
        var interruptions = YapAmbientInterruptions()
        XCTAssertNil(interruptions.currentCapture)
        XCTAssertFalse(interruptions.isCurrentCaptureInterrupted)

        let capture = interruptions.captureBegan()
        XCTAssertEqual(interruptions.currentCapture, capture)
        XCTAssertNil(interruptions.interruptedCapture)

        XCTAssertTrue(interruptions.interruptionBegan())
        XCTAssertEqual(interruptions.interruptedCapture, capture)
        XCTAssertTrue(interruptions.isCurrentCaptureInterrupted)

        XCTAssertTrue(interruptions.interruptionEnded(), "the first notice is the answer")
        XCTAssertNil(interruptions.interruptedCapture)
        XCTAssertFalse(interruptions.isCurrentCaptureInterrupted)
        XCTAssertFalse(interruptions.interruptionEnded(), "a second notice has nothing left to answer")
        XCTAssertEqual(interruptions.currentCapture, capture, "the capture itself is not touched")
    }

    func testTheRuleIsAnOutstandingInterruptionOfTheCurrentCapture() {
        XCTAssertFalse(YapAmbientInterruptions.isOutstanding(interrupted: nil, current: nil))
        XCTAssertFalse(YapAmbientInterruptions.isOutstanding(interrupted: nil, current: 2))
        XCTAssertFalse(YapAmbientInterruptions.isOutstanding(interrupted: 1, current: nil))
        XCTAssertFalse(YapAmbientInterruptions.isOutstanding(interrupted: 1, current: 2))
        XCTAssertTrue(YapAmbientInterruptions.isOutstanding(interrupted: 2, current: 2))
    }

    func testEveryCaptureHasATokenOfItsOwn() {
        var interruptions = YapAmbientInterruptions()
        var seen = Set<YapAmbientInterruptions.CaptureToken>()
        for _ in 0..<50 {
            XCTAssertTrue(seen.insert(interruptions.captureBegan()).inserted)
            interruptions.captureEnded()
        }
    }

    func testWithNoCaptureRunningAnInterruptionHoldsNothing() {
        var interruptions = YapAmbientInterruptions()
        XCTAssertFalse(interruptions.interruptionBegan())
        XCTAssertNil(interruptions.interruptedCapture)
        XCTAssertFalse(interruptions.interruptionEnded())

        // Started after the call began: the call ending is not about this capture.
        interruptions.captureBegan()
        XCTAssertFalse(interruptionIsOver(&interruptions, autoResume: false))
        XCTAssertNotNil(interruptions.currentCapture)
    }

    /// The finding: a call interrupts Ambient Listening and iOS is slow to say it is over.
    /// Yap comes back to the foreground and answers it there; with "Resume After Calls &
    /// Interruptions" off that ends Ambient Listening. The user starts it again. Then the
    /// notice from iOS arrives. It used to be answered a second time, and ended the session
    /// that had just been started.
    func testAStaleEndedNoticeDoesNotStopAReplacementSession() {
        var interruptions = YapAmbientInterruptions()
        let interrupted = interruptions.captureBegan()
        XCTAssertTrue(interruptions.interruptionBegan())

        // Back in the foreground: answered there, as the call ending would be.
        XCTAssertTrue(interruptionIsOver(&interruptions, autoResume: false), "the interrupted session ends")
        XCTAssertNil(interruptions.currentCapture)

        // The user starts Ambient Listening again.
        let replacement = interruptions.captureBegan()
        XCTAssertNotEqual(replacement, interrupted)
        XCTAssertFalse(interruptions.isCurrentCaptureInterrupted)

        // iOS says, late, that the interruption is over.
        XCTAssertFalse(interruptionIsOver(&interruptions, autoResume: false), "the new session is not ended")
        XCTAssertEqual(interruptions.currentCapture, replacement)
        // And again, for good measure: iOS can repeat itself.
        XCTAssertFalse(interruptionIsOver(&interruptions, autoResume: false))
        XCTAssertEqual(interruptions.currentCapture, replacement)
    }

    /// The same when the session was stopped by hand during the call and started again,
    /// with nothing having answered the interruption in between.
    func testAnInterruptionOfAStoppedCaptureIsNotTheNextOnes() {
        var interruptions = YapAmbientInterruptions()
        interruptions.captureBegan()
        XCTAssertTrue(interruptions.interruptionBegan())
        interruptions.captureEnded()
        XCTAssertNil(interruptions.interruptedCapture, "stopping the capture drops what held it")

        let replacement = interruptions.captureBegan()
        XCTAssertFalse(interruptions.isCurrentCaptureInterrupted)
        XCTAssertFalse(interruptionIsOver(&interruptions, autoResume: false))
        XCTAssertEqual(interruptions.currentCapture, replacement)
    }

    /// The session carried on after the call (the switch was on, and the foreground or a
    /// change of audio route answered the interruption). The switch is turned off later.
    /// The late notice must not end a session that nothing is interrupting.
    func testAStaleEndedNoticeDoesNotStopASessionThatWasResumed() {
        var interruptions = YapAmbientInterruptions()
        let capture = interruptions.captureBegan()
        XCTAssertTrue(interruptions.interruptionBegan())
        XCTAssertFalse(interruptionIsOver(&interruptions, autoResume: true), "picked up again")
        XCTAssertEqual(interruptions.currentCapture, capture)

        XCTAssertFalse(interruptionIsOver(&interruptions, autoResume: false))
        XCTAssertEqual(interruptions.currentCapture, capture)
    }

    /// An interruption of the session that is running now is still answered: the switch
    /// has lost nothing.
    func testAnInterruptionOfTheReplacementSessionStillEndsIt() {
        var interruptions = YapAmbientInterruptions()
        interruptions.captureBegan()
        XCTAssertTrue(interruptions.interruptionBegan())
        XCTAssertTrue(interruptionIsOver(&interruptions, autoResume: false))

        interruptions.captureBegan()
        XCTAssertFalse(interruptionIsOver(&interruptions, autoResume: false), "the stale notice")
        XCTAssertTrue(interruptions.interruptionBegan(), "a second call")
        XCTAssertTrue(interruptionIsOver(&interruptions, autoResume: false))
        XCTAssertNil(interruptions.currentCapture)
    }

    // MARK: - What the Resume Switch Says

    /// The switch is about calls and other interruptions by iOS. It says nothing of
    /// dictating: Ambient Listening always carries on after a dictation.
    func testTheResumeSwitchSaysWhatItDoes() {
        XCTAssertEqual(YapAmbientResumePolicy.settingTitle, "Resume After Calls & Interruptions")
        XCTAssertEqual(
            YapAmbientResumePolicy.settingExplanation,
            "Automatically resume Ambient Listening after phone calls or audio interruptions. "
                + "When off, Ambient Listening ends and saves your session when interrupted."
        )
        for copy in [YapAmbientResumePolicy.settingTitle, YapAmbientResumePolicy.settingExplanation] {
            XCTAssertFalse(copy.localizedCaseInsensitiveContains("dictat"), copy)
        }
    }

    // MARK: - Real-Photo Day Covers

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private let coverNow = Date(timeIntervalSince1970: 1_800_000_000)
    private let teal = YapVibesPalette(
        dominant: YapVibesRGBColor(r: 0.1, g: 0.6, b: 0.6),
        secondary: YapVibesRGBColor(r: 0.0, g: 0.3, b: 0.4),
        accent: YapVibesRGBColor(r: 0.5, g: 0.9, b: 0.9)
    )
    private let macPalette = YapVibesPalette(
        dominant: YapVibesRGBColor(r: 0.8, g: 0.2, b: 0.2),
        secondary: YapVibesRGBColor(r: 0.4, g: 0.1, b: 0.1),
        accent: YapVibesRGBColor(r: 1, g: 0.6, b: 0.6)
    )

    private func coverMoment(
        _ kind: YapVisualMomentKind,
        daysAgo: Int = 0,
        caption: String? = nil,
        ocr: String? = nil,
        receipt: YapMediaReceipt? = nil
    ) -> YapVisualMoment {
        let takenAt = coverNow.addingTimeInterval(-Double(daysAgo) * 86_400 - 600)
        var moment = YapVisualMoment(
            capturedAt: takenAt,
            kind: kind,
            // The day on this iPhone, which is in UTC here wherever the tests are run.
            dateKey: YapVibesDates.dayKey(for: takenAt, calendar: utc),
            caption: caption,
            ocrText: ocr,
            useAsDayCover: true,
            dominantPalette: teal
        )
        moment.macReceipt = receipt
        return moment
    }

    private func dayKey(daysAgo: Int) -> String {
        YapVibesDates.dayKey(for: coverNow.addingTimeInterval(-Double(daysAgo) * 86_400), calendar: utc)
    }

    private func covers(
        mac: YapVibesSnapshot?,
        moments: [YapVisualMoment],
        useRealPhotoDayCovers: Bool,
        privacyLockEnabled: Bool = false
    ) -> YapVibesSnapshot {
        YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], visualMoments: moments,
            privacyLockEnabled: privacyLockEnabled,
            useRealPhotoDayCovers: useRealPhotoDayCovers,
            now: coverNow, calendar: utc
        )
    }

    /// The default leaves everything as it was: the switch is on, and the photo is the cover.
    func testAPhotoIsTheCoverWhileRealPhotoDayCoversIsOn() throws {
        let photo = coverMoment(.dayCover, caption: "Team lunch")
        let asBefore = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: [], dictations: [], visualMoments: [photo],
            privacyLockEnabled: false, now: coverNow, calendar: utc
        )
        let on = covers(mac: nil, moments: [photo], useRealPhotoDayCovers: true)
        XCTAssertEqual(on, asBefore)
        let day = try XCTUnwrap(on.days.first)
        XCTAssertEqual(day.localCoverFilename, photo.imageFilename)
        XCTAssertEqual(day.palette, teal)
        XCTAssertEqual(day.caption, "Team lunch")
    }

    /// Off, the photo is not a cover: the day keeps what the Mac painted for it, its
    /// colors and its caption, and names no file on this iPhone.
    func testWithRealPhotoDayCoversOffADayKeepsTheMacsPaintedCover() throws {
        let painted = String(repeating: "ab", count: 16)
        let mac = YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(coverNow), macName: "Studio", timeZone: "UTC",
            days: [YapVibesDay(
                date: dayKey(daysAgo: 0), title: "Today", caption: "Painted by the Mac", turnCount: 12,
                palette: macPalette, artworkId: painted, artworkEtag: "v1", artworkSource: "home"
            )]
        )
        let photo = coverMoment(.dayCover, caption: "Team lunch")

        let off = covers(mac: mac, moments: [photo], useRealPhotoDayCovers: false)
        let day = try XCTUnwrap(off.days.first)
        XCTAssertNil(day.localCoverFilename)
        XCTAssertEqual(day.artworkId, painted)
        XCTAssertEqual(day.artworkEtag, "v1")
        XCTAssertEqual(day.palette, macPalette, "the Mac's colors, not the photo's")
        XCTAssertEqual(day.caption, "Painted by the Mac")
        XCTAssertEqual(day.turnCount, 12)

        // On, the same day shows the photo.
        let on = covers(mac: mac, moments: [photo], useRealPhotoDayCovers: true)
        XCTAssertEqual(on.days.first?.localCoverFilename, photo.imageFilename)
        XCTAssertEqual(on.days.first?.palette, teal)
    }

    /// With no Mac there is no painted cover: a day that has only a photo is not made for
    /// it, and one that is there already shows its own colors.
    func testWithRealPhotoDayCoversOffAPhotoMakesNoDayOfItsOwn() {
        let photo = coverMoment(.dayCover, caption: "Team lunch")
        let off = covers(mac: nil, moments: [photo], useRealPhotoDayCovers: false)
        XCTAssertTrue(off.days.isEmpty)
        XCTAssertEqual(off, covers(mac: nil, moments: [], useRealPhotoDayCovers: false))
        XCTAssertFalse(covers(mac: nil, moments: [photo], useRealPhotoDayCovers: true).days.isEmpty)
    }

    /// Sent to the Mac, the photo became the Mac's cover of that day, and the Mac names it
    /// like any painted one. Off, that copy is not shown either.
    func testWithRealPhotoDayCoversOffTheMacsCopyOfThePhotoIsLeftOutToo() throws {
        let photoArt = String(repeating: "cd", count: 16)
        let painted = String(repeating: "ab", count: 16)
        let mac = YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(coverNow), macName: "Studio", timeZone: "UTC",
            days: [
                YapVibesDay(
                    date: dayKey(daysAgo: 0), title: "Today", caption: "A photo from your iPhone.", turnCount: 9,
                    palette: macPalette, artworkId: photoArt, artworkEtag: "e-9", artworkSource: "home"
                ),
                YapVibesDay(
                    date: dayKey(daysAgo: 1), title: "Yesterday", caption: "Painted by the Mac",
                    palette: macPalette, artworkId: painted, artworkEtag: "v1", artworkSource: "home"
                ),
            ]
        )
        let photo = coverMoment(.dayCover, receipt: YapMediaReceipt(
            attachedTo: "day", artworkId: photoArt, artworkEtag: "e-9", dayCoverUpdated: true
        ))

        let off = covers(mac: mac, moments: [photo], useRealPhotoDayCovers: false)
        let today = try XCTUnwrap(off.days.first { $0.date == dayKey(daysAgo: 0) })
        XCTAssertNil(today.localCoverFilename)
        XCTAssertNil(today.artworkId)
        XCTAssertNil(today.artworkEtag)
        XCTAssertNil(today.artworkSource)
        XCTAssertNil(today.caption)
        // The day is still there, drawn in the colors it came with.
        XCTAssertEqual(today.title, "Today")
        XCTAssertEqual(today.turnCount, 9)
        XCTAssertEqual(today.palette, macPalette)
        XCTAssertFalse(off.artworkToPrefetch().contains { $0.id == photoArt })
        // A day the Mac painted is left alone.
        let yesterday = try XCTUnwrap(off.days.first { $0.date == dayKey(daysAgo: 1) })
        XCTAssertEqual(yesterday.artworkId, painted)
        XCTAssertEqual(yesterday.caption, "Painted by the Mac")

        // A photo that is the cover no longer on this iPhone is still what the Mac shows
        // for as long as the Mac names that version of the cover: it is the photo.
        var former = photo
        former.useAsDayCover = false
        former.kind = .ambientPhoto
        let afterwards = covers(mac: mac, moments: [former], useRealPhotoDayCovers: false)
        XCTAssertNil(afterwards.days.first { $0.date == dayKey(daysAgo: 0) }?.artworkId)
        // Once the Mac has painted that day again, the photo says nothing about its cover.
        var repainted = mac
        repainted.days[0].artworkEtag = "e-10"
        repainted.days[0].caption = "Painted by the Mac"
        let paintedAgain = covers(mac: repainted, moments: [former], useRealPhotoDayCovers: false)
        XCTAssertEqual(paintedAgain.days.first { $0.date == dayKey(daysAgo: 0) }?.artworkId, photoArt)
        XCTAssertEqual(paintedAgain.days.first { $0.date == dayKey(daysAgo: 0) }?.caption, "Painted by the Mac")

        // On, the Mac's copy is named as before.
        let on = covers(mac: mac, moments: [photo], useRealPhotoDayCovers: true)
        XCTAssertEqual(on.days.first { $0.date == dayKey(daysAgo: 0) }?.artworkId, photoArt)
    }

    // MARK: The Mac's Copy of a Photo, by Version

    /// The Mac's name for a day's cover: the same whatever is on it.
    private let todaysArt = String(repeating: "cd", count: 16)

    /// The Mac's Vibes with today's cover in the version `etag`.
    private func macToday(etag: String, caption: String) -> YapVibesSnapshot {
        YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(coverNow), macName: "Studio", timeZone: "UTC",
            days: [YapVibesDay(
                date: dayKey(daysAgo: 0), title: "Today", caption: caption, turnCount: 9,
                palette: macPalette, artworkId: todaysArt, artworkEtag: etag, artworkSource: "home"
            )]
        )
    }

    /// Vibes as the app builds it, from what the store has (`YapVibesModel.rebuild`).
    private func vibes(
        mac: YapVibesSnapshot,
        store: YapSharedStore,
        useRealPhotoDayCovers: Bool,
        privacyLockEnabled: Bool = false
    ) -> YapVibesSnapshot {
        YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], visualMoments: store.loadVisualMoments(),
            privateCoverArtworkIDs: privacyLockEnabled ? store.privateCoverArtworkIDs() : [],
            privateCoverDays: privacyLockEnabled ? store.privateCoverDays() : [],
            photoCoverVersions: useRealPhotoDayCovers ? [] : store.photoCoverVersions(),
            privacyLockEnabled: privacyLockEnabled,
            useRealPhotoDayCovers: useRealPhotoDayCovers,
            now: coverNow, calendar: utc
        )
    }

    /// A cover photo that went to the Mac, which made it today's cover as version `etag`.
    @discardableResult
    private func sendCover(
        _ kind: YapVisualMomentKind = .dayCover,
        caption: String? = "Team lunch",
        ocr: String? = nil,
        etag: String = "photo-1",
        to store: YapSharedStore
    ) -> YapVisualMoment {
        let photo = coverMoment(kind, caption: caption, ocr: ocr)
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: Data(repeating: 0x5A, count: 8)))
        store.markVisualMomentSynced(photo, receipt: YapMediaReceipt(
            attachedTo: "day", artworkId: todaysArt, artworkEtag: etag, dayCoverUpdated: true
        ))
        return photo
    }

    private func assertNoCover(_ snapshot: YapVibesSnapshot, _ message: String, line: UInt = #line) throws {
        let today = try XCTUnwrap(snapshot.days.first { $0.date == dayKey(daysAgo: 0) }, line: line)
        XCTAssertNil(today.localCoverFilename, message, line: line)
        XCTAssertNil(today.artworkId, message, line: line)
        XCTAssertNil(today.artworkEtag, message, line: line)
        XCTAssertNil(today.artworkSource, message, line: line)
        XCTAssertNil(today.caption, message, line: line)
        XCTAssertFalse(snapshot.artworkToPrefetch().contains { $0.id == todaysArt }, message, line: line)
        // The day is still there, in the colors it came with.
        XCTAssertEqual(today.turnCount, 9, line: line)
        XCTAssertEqual(today.palette, macPalette, line: line)
    }

    /// The first probe. The photo is deleted on this iPhone; the Mac keeps its copy and
    /// goes on showing it as the day's cover. Nothing was left here that knew it for a
    /// photo, and the copy and its caption came back.
    func testDeletingThePhotoStillHidesTheMacsCopyWithRealPhotoDayCoversOff() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let mac = macToday(etag: "photo-1", caption: "Team lunch")
        let photo = sendCover(to: store)
        try assertNoCover(vibes(mac: mac, store: store, useRealPhotoDayCovers: false), "with the photo here")

        store.deleteVisualMoment(id: photo.id)
        XCTAssertTrue(store.loadVisualMoments().isEmpty)
        XCTAssertEqual(
            store.photoCoverVersions(),
            [YapPhotoCoverVersion(artworkId: todaysArt, artworkEtag: "photo-1")]
        )
        try assertNoCover(vibes(mac: mac, store: store, useRealPhotoDayCovers: false), "with the photo deleted")

        // On, the Mac's copy is the cover, as it always was.
        let on = vibes(mac: mac, store: store, useRealPhotoDayCovers: true)
        XCTAssertEqual(on.days.first?.artworkId, todaysArt)
        XCTAssertEqual(on.days.first?.caption, "Team lunch")
    }

    /// However the photo goes, the Mac's copy is still known: cleared with all the others,
    /// removed to make room, or with what the Mac said about it dropped.
    func testTheMacsCopyIsKnownHoweverThePhotoGoes() throws {
        let mac = macToday(etag: "photo-1", caption: "Team lunch")
        let ways: [(String, (YapSharedStore) -> Void)] = [
            ("cleared", { $0.clearVisualMoments() }),
            ("pruned", { $0.pruneVisualMoments(maxCount: 0) }),
            ("another Mac became the primary", { $0.resetVisualMomentSync() }),
            ("unpaired", { $0.forgetMacVibes() }),
        ]
        for (name, remove) in ways {
            let (store, cleanup) = makeStore()
            defer { cleanup() }
            sendCover(to: store)
            remove(store)
            XCTAssertTrue(store.loadVisualMoments().allSatisfy { $0.macReceipt == nil }, name)
            XCTAssertEqual(
                store.photoCoverVersions(),
                [YapPhotoCoverVersion(artworkId: todaysArt, artworkEtag: "photo-1")],
                name
            )
            // The photo, where it is still here, is no cover of its own with the switch off.
            try assertNoCover(vibes(mac: mac, store: store, useRealPhotoDayCovers: false), name)
        }
    }

    /// The answer for a photo that was deleted while it was on its way is kept too.
    func testAnAnswerForAPhotoDeletedMeanwhileIsStillWrittenDown() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let photo = coverMoment(.dayCover, caption: "Team lunch")
        XCTAssertTrue(store.addVisualMoment(photo, jpegData: Data(repeating: 0x5A, count: 8)))
        store.deleteVisualMoment(id: photo.id)
        XCTAssertTrue(store.photoCoverVersions().isEmpty)

        store.markVisualMomentSynced(photo, receipt: YapMediaReceipt(
            attachedTo: "day", artworkId: todaysArt, artworkEtag: "photo-1", dayCoverUpdated: true
        ))
        try assertNoCover(
            vibes(mac: macToday(etag: "photo-1", caption: "Team lunch"), store: store, useRealPhotoDayCovers: false),
            "answered after the photo was deleted"
        )
    }

    /// The second probe. The Mac paints the day again: the cover has the same name and a
    /// new version, with a caption of its own. It was taken for the photo by its name, and
    /// the painted cover and its caption were left out.
    func testADayPaintedAgainOnTheMacIsShownWithRealPhotoDayCoversOff() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let photo = sendCover(to: store)
        try assertNoCover(
            vibes(mac: macToday(etag: "photo-1", caption: "Team lunch"), store: store, useRealPhotoDayCovers: false),
            "the Mac's copy of the photo"
        )

        let repainted = macToday(etag: "painted-2", caption: "A quiet afternoon in blue")
        func assertPainted(_ snapshot: YapVibesSnapshot, _ message: String) throws {
            let today = try XCTUnwrap(snapshot.days.first { $0.date == dayKey(daysAgo: 0) })
            XCTAssertNil(today.localCoverFilename, message)
            XCTAssertEqual(today.artworkId, todaysArt, message)
            XCTAssertEqual(today.artworkEtag, "painted-2", message)
            XCTAssertEqual(today.artworkSource, "home", message)
            XCTAssertEqual(today.caption, "A quiet afternoon in blue", message)
            XCTAssertEqual(today.palette, macPalette, message)
            XCTAssertEqual(
                snapshot.artworkToPrefetch().first { $0.id == todaysArt }?.etag, "painted-2", message
            )
        }
        // With the photo still here, and still marked as the day's cover.
        try assertPainted(vibes(mac: repainted, store: store, useRealPhotoDayCovers: false), "photo kept")
        // And with it deleted.
        store.deleteVisualMoment(id: photo.id)
        try assertPainted(vibes(mac: repainted, store: store, useRealPhotoDayCovers: false), "photo deleted")
        // The version that was the photo is still the photo, should the Mac go back to it.
        try assertNoCover(
            vibes(mac: macToday(etag: "photo-1", caption: "Team lunch"), store: store, useRealPhotoDayCovers: false),
            "the photo's version again"
        )
    }

    /// The builder alone, as the probes drove it: the Mac's cover is the photo's copy by
    /// name and version together.
    func testTheMacsCopyIsToldFromAPaintedCoverByItsVersion() throws {
        let photoVersion: Set = [YapPhotoCoverVersion(artworkId: todaysArt, artworkEtag: "photo-1")]
        func today(_ etag: String, _ versions: Set<YapPhotoCoverVersion>, moments: [YapVisualMoment] = []) -> YapVibesDay? {
            YapLocalVibesBuilder.snapshot(
                mac: macToday(etag: etag, caption: "Line"), turns: [], dictations: [], visualMoments: moments,
                photoCoverVersions: versions, privacyLockEnabled: false, useRealPhotoDayCovers: false,
                now: coverNow, calendar: utc
            ).days.first
        }
        XCTAssertNil(today("photo-1", photoVersion)?.artworkId, "the remembered version, no photo here")
        XCTAssertEqual(today("painted-2", photoVersion)?.artworkId, todaysArt, "another version of the same day")
        XCTAssertEqual(today("painted-2", photoVersion)?.caption, "Line")
        XCTAssertEqual(today("photo-1", [])?.artworkId, todaysArt, "nothing known about it")
        // The same name on another day's version is not this one.
        let other: Set = [YapPhotoCoverVersion(artworkId: String(repeating: "ab", count: 16), artworkEtag: "photo-1")]
        XCTAssertEqual(today("photo-1", other)?.artworkId, todaysArt)

        // A photo the Mac never gave a version for is known by its name while it is the
        // cover, as before.
        let unversioned = coverMoment(.dayCover, receipt: YapMediaReceipt(
            attachedTo: "day", artworkId: todaysArt, dayCoverUpdated: true
        ))
        XCTAssertNil(YapPhotoCoverVersion(receipt: unversioned.macReceipt))
        XCTAssertNil(today("anything", [], moments: [unversioned])?.artworkId)
    }

    func testAPhotoCoverVersionNeedsACoverAndItsVersion() {
        XCTAssertNil(YapPhotoCoverVersion(receipt: nil))
        XCTAssertNil(YapPhotoCoverVersion(receipt: YapMediaReceipt(attachedTo: "meeting")))
        // Named, but the Mac did not make it the cover.
        XCTAssertNil(YapPhotoCoverVersion(receipt: YapMediaReceipt(artworkId: todaysArt, artworkEtag: "v1")))
        XCTAssertNil(YapPhotoCoverVersion(receipt: YapMediaReceipt(artworkId: todaysArt, dayCoverUpdated: true)))
        XCTAssertNil(YapPhotoCoverVersion(receipt: YapMediaReceipt(
            artworkId: todaysArt, artworkEtag: "not \"safe\"", dayCoverUpdated: true
        )))
        XCTAssertEqual(
            YapPhotoCoverVersion(receipt: YapMediaReceipt(artworkId: todaysArt, artworkEtag: "v1", dayCoverUpdated: true)),
            YapPhotoCoverVersion(artworkId: todaysArt, artworkEtag: "v1")
        )
    }

    /// The same photo sent again after a change is a new version on the Mac. Both are the
    /// photo. The list is kept short, the newest last.
    func testEveryVersionOfThePhotoIsRememberedUpToALimit() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let photo = sendCover(etag: "photo-1", to: store)
        store.markVisualMomentSynced(photo, receipt: YapMediaReceipt(
            attachedTo: "day", artworkId: todaysArt, artworkEtag: "photo-2", dayCoverUpdated: true
        ))
        store.deleteVisualMoment(id: photo.id)
        for etag in ["photo-1", "photo-2"] {
            try assertNoCover(
                vibes(mac: macToday(etag: etag, caption: "Team lunch"), store: store, useRealPhotoDayCovers: false),
                etag
            )
        }

        for index in 0..<(YapSharedStore.photoCoverVersionLimit + 10) {
            store.markVisualMomentSynced(photo, receipt: YapMediaReceipt(
                attachedTo: "day", artworkId: todaysArt, artworkEtag: "later-\(index)", dayCoverUpdated: true
            ))
        }
        let kept = store.photoCoverVersions()
        XCTAssertEqual(kept.count, YapSharedStore.photoCoverVersionLimit)
        XCTAssertFalse(kept.contains(YapPhotoCoverVersion(artworkId: todaysArt, artworkEtag: "photo-1")))
        XCTAssertTrue(kept.contains(YapPhotoCoverVersion(
            artworkId: todaysArt, artworkEtag: "later-\(YapSharedStore.photoCoverVersionLimit + 9)"
        )))
    }

    /// Privacy Lock comes first, whichever way the switch is and whichever version the
    /// Mac shows: a private photo's day shows no cover from the Mac at all, the painted
    /// one that replaced it included, with the photo here or deleted.
    func testPrivacyLockStillHidesEveryVersionOfAPrivateCoversDay() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let board = sendCover(.whiteboard, caption: "Keep quiet", ocr: "Layoff plan", to: store)
        XCTAssertTrue(board.isHiddenByPrivacyLock)

        func assertHidden(_ message: String) throws {
            for etag in ["photo-1", "painted-2"] {
                for useRealPhotoDayCovers in [false, true] {
                    let locked = vibes(
                        mac: macToday(etag: etag, caption: "Layoff plan"), store: store,
                        useRealPhotoDayCovers: useRealPhotoDayCovers, privacyLockEnabled: true
                    )
                    let today = try XCTUnwrap(locked.days.first { $0.date == dayKey(daysAgo: 0) })
                    XCTAssertNil(today.artworkId, "\(message), \(etag), covers \(useRealPhotoDayCovers)")
                    XCTAssertNil(today.caption, "\(message), \(etag), covers \(useRealPhotoDayCovers)")
                    XCTAssertNil(today.localCoverFilename, "\(message), \(etag), covers \(useRealPhotoDayCovers)")
                }
            }
        }
        try assertHidden("photo here")
        store.deleteVisualMoment(id: board.id)
        try assertHidden("photo deleted")

        // Unlocked, the switch off: the photo's version is out, the painted one is shown.
        try assertNoCover(
            vibes(mac: macToday(etag: "photo-1", caption: "Layoff plan"), store: store, useRealPhotoDayCovers: false),
            "unlocked"
        )
        let painted = vibes(
            mac: macToday(etag: "painted-2", caption: "Painted by the Mac"), store: store, useRealPhotoDayCovers: false
        )
        XCTAssertEqual(painted.days.first?.artworkId, todaysArt)
        XCTAssertEqual(painted.days.first?.caption, "Painted by the Mac")
    }

    // MARK: What the Cover Controls Say

    /// With the switch off a photo can still be chosen as a cover, and every control that
    /// offers it says that Vibes will not show it, and where to change that.
    func testTheCoverControlsSayWhenPhotoCoversAreOff() {
        XCTAssertEqual(YapPhotoCoverCopy.offNote, "Photo covers are off in Settings")
        XCTAssertTrue(YapPhotoCoverCopy.offExplanation.contains("Real-Photo Day Covers is off"))
        XCTAssertTrue(YapPhotoCoverCopy.offExplanation.contains("Settings → Vibes & Visual Capture"))

        XCTAssertEqual(YapPhotoCoverCopy.mark(useRealPhotoDayCovers: true), "Vibes Cover")
        XCTAssertEqual(YapPhotoCoverCopy.mark(useRealPhotoDayCovers: false), "Cover Hidden")
        XCTAssertEqual(YapPhotoCoverCopy.markAccessibilityLabel(useRealPhotoDayCovers: true), "Vibes cover")
        XCTAssertTrue(
            YapPhotoCoverCopy.markAccessibilityLabel(useRealPhotoDayCovers: false).contains(YapPhotoCoverCopy.offNote)
        )

        XCTAssertEqual(
            YapPhotoCoverCopy.detailFooter(day: "Monday, June 1", useRealPhotoDayCovers: true),
            "Shows this photo as the album art for Monday, June 1 in Vibes."
        )
        let off = YapPhotoCoverCopy.detailFooter(day: "Monday, June 1", useRealPhotoDayCovers: false)
        XCTAssertEqual(off, YapPhotoCoverCopy.offExplanation)
        XCTAssertFalse(off.contains("Shows this photo"), "nothing is promised that will not be seen")

        XCTAssertEqual(YapPhotoCoverCopy.cameraHint(useRealPhotoDayCovers: true), "Becomes today's cover in Vibes")
        let hint = YapPhotoCoverCopy.cameraHint(useRealPhotoDayCovers: false)
        XCTAssertTrue(hint.contains(YapPhotoCoverCopy.offNote))
        XCTAssertFalse(hint.contains("Becomes"))

        // A swipe has a title and nothing else: it is offered where the title holds.
        XCTAssertTrue(YapPhotoCoverCopy.offersSwipe(isCover: false, useRealPhotoDayCovers: true))
        XCTAssertFalse(YapPhotoCoverCopy.offersSwipe(isCover: false, useRealPhotoDayCovers: false))
        // Taking a cover away is always offered.
        XCTAssertTrue(YapPhotoCoverCopy.offersSwipe(isCover: true, useRealPhotoDayCovers: false))
        XCTAssertTrue(YapPhotoCoverCopy.offersSwipe(isCover: true, useRealPhotoDayCovers: true))
    }

    /// Privacy Lock hides the same things whichever way the switch is: the Mac's copy of
    /// a private photo, by its artwork and by its day, and what was said about it.
    func testPrivacyLockHidesTheSameCoversWithRealPhotoDayCoversOff() throws {
        let boardArt = String(repeating: "ef", count: 16)
        let painted = String(repeating: "ab", count: 16)
        let goneArt = String(repeating: "12", count: 16)
        let mac = YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(coverNow), macName: "Studio", timeZone: "UTC",
            days: [
                YapVibesDay(
                    date: dayKey(daysAgo: 0), title: "Today", caption: "Layoff plan",
                    palette: macPalette, artworkId: boardArt, artworkEtag: "e-1", artworkSource: "home"
                ),
                YapVibesDay(
                    date: dayKey(daysAgo: 1), title: "Yesterday", caption: "Painted by the Mac",
                    palette: macPalette, artworkId: painted, artworkEtag: "v1", artworkSource: "home"
                ),
                // A private photo that is no longer on this iPhone.
                YapVibesDay(
                    date: dayKey(daysAgo: 2), title: "Before", caption: "Salaries",
                    palette: macPalette, artworkId: goneArt, artworkEtag: "v2", artworkSource: "home"
                ),
            ]
        )
        let board = coverMoment(.whiteboard, caption: "Keep quiet", ocr: "Layoff plan", receipt: YapMediaReceipt(
            attachedTo: "meeting", artworkId: boardArt, artworkEtag: "e-1", dayCoverUpdated: true
        ))
        XCTAssertTrue(board.isHiddenByPrivacyLock)

        func locked(_ useRealPhotoDayCovers: Bool) -> YapVibesSnapshot {
            YapLocalVibesBuilder.snapshot(
                mac: mac, turns: [], dictations: [], visualMoments: [board],
                privateCoverArtworkIDs: [goneArt],
                privacyLockEnabled: true,
                useRealPhotoDayCovers: useRealPhotoDayCovers,
                now: coverNow, calendar: utc
            )
        }
        for snapshot in [locked(false), locked(true)] {
            let today = try XCTUnwrap(snapshot.days.first { $0.date == dayKey(daysAgo: 0) })
            XCTAssertNil(today.localCoverFilename)
            XCTAssertNil(today.artworkId)
            XCTAssertNil(today.caption)
            let before = try XCTUnwrap(snapshot.days.first { $0.date == dayKey(daysAgo: 2) })
            XCTAssertNil(before.artworkId)
            XCTAssertNil(before.caption)
            let yesterday = try XCTUnwrap(snapshot.days.first { $0.date == dayKey(daysAgo: 1) })
            XCTAssertEqual(yesterday.artworkId, painted)
            XCTAssertTrue(snapshot.ambientLocked)
        }
        // The one difference the switch makes under the lock: the photo's colors.
        XCTAssertEqual(locked(true).days.first { $0.date == dayKey(daysAgo: 0) }?.palette, teal)
        XCTAssertEqual(locked(false).days.first { $0.date == dayKey(daysAgo: 0) }?.palette, macPalette)
    }

    /// A picture taken to be a cover is the one photo Privacy Lock leaves on a day. With
    /// the switch off it is not shown, locked or not.
    func testAPlainCoverTheLockAllowsIsStillLeftOutWithTheSwitchOff() {
        let view = coverMoment(.dayCover, caption: "Do not show")
        XCTAssertFalse(view.isHiddenByPrivacyLock)
        let lockedOn = covers(mac: nil, moments: [view], useRealPhotoDayCovers: true, privacyLockEnabled: true)
        XCTAssertEqual(lockedOn.days.first?.localCoverFilename, view.imageFilename)
        XCTAssertNil(lockedOn.days.first?.caption)

        for locked in [true, false] {
            let off = covers(mac: nil, moments: [view], useRealPhotoDayCovers: false, privacyLockEnabled: locked)
            XCTAssertTrue(off.days.allSatisfy { $0.localCoverFilename == nil })
        }
    }

    /// A day the Mac has heard of a private cover for is hidden under the lock even when
    /// the Mac has not answered yet, with the switch off as with it on.
    func testADayAPrivateCoverWasSentForStaysHiddenWithTheSwitchOff() throws {
        let unanswered = String(repeating: "34", count: 16)
        let mac = YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(coverNow), macName: "Studio", timeZone: "UTC",
            days: [YapVibesDay(
                date: dayKey(daysAgo: 0), title: "Today", caption: "Board notes",
                palette: macPalette, artworkId: unanswered, artworkEtag: "v1", artworkSource: "home"
            )]
        )
        let board = coverMoment(.whiteboard, ocr: "Board notes")
        let snapshot = YapLocalVibesBuilder.snapshot(
            mac: mac, turns: [], dictations: [], visualMoments: [],
            privateCoverDays: [YapPrivateCoverDay(moment: board)],
            privacyLockEnabled: true,
            useRealPhotoDayCovers: false,
            now: coverNow, calendar: utc
        )
        let day = try XCTUnwrap(snapshot.days.first)
        XCTAssertNil(day.artworkId)
        XCTAssertNil(day.caption)
        XCTAssertNil(day.localCoverFilename)
    }

    // MARK: - Save Snaps to Photos

    func testAPhotoIsSavedToPhotosOnlyWithTheSwitchOnAndTheLockOff() {
        XCTAssertNil(YapPhotosSavePolicy.refusal(saveSnapsToPhotos: true, privacyLockEnabled: false))
        XCTAssertEqual(YapPhotosSavePolicy.refusal(saveSnapsToPhotos: false, privacyLockEnabled: false), .settingOff)
        XCTAssertEqual(YapPhotosSavePolicy.refusal(saveSnapsToPhotos: true, privacyLockEnabled: true), .privacyLock)
        XCTAssertEqual(YapPhotosSavePolicy.refusal(saveSnapsToPhotos: false, privacyLockEnabled: true), .privacyLock)
        // Off by default: nothing leaves Yap unasked.
        XCTAssertEqual(YapPhotosSavePolicy.refusal(for: YapSettings()), .settingOff)
        XCTAssertEqual(
            Set(YapPhotosSavePolicy.Refusal.allCases.map(\.rawValue)),
            ["setting_off", "privacy_lock", "cancelled", "hold_not_saved"]
        )
    }

    /// The settings a save is asked against, changed from the test as the user would.
    private final class LiveSettings: @unchecked Sendable {
        private let lock = NSLock()
        private var settings: YapSettings

        init(saveSnapsToPhotos: Bool = true, privacyLockEnabled: Bool = false) {
            settings = YapSettings(privacyLockEnabled: privacyLockEnabled, saveSnapsToPhotos: saveSnapsToPhotos)
        }

        var value: YapSettings {
            lock.lock()
            defer { lock.unlock() }
            return settings
        }

        func change(_ edit: (inout YapSettings) -> Void) {
            lock.lock()
            edit(&settings)
            lock.unlock()
        }
    }

    func testNoSaveToPhotosBeginsUnderPrivacyLockOrWithTheSwitchOff() {
        let locked = LiveSettings(privacyLockEnabled: true)
        XCTAssertNil(YapPhotoSaveGate(settings: { locked.value }).begin())
        let off = LiveSettings(saveSnapsToPhotos: false)
        XCTAssertNil(YapPhotoSaveGate(settings: { off.value }).begin())

        let on = LiveSettings()
        let gate = YapPhotoSaveGate(settings: { on.value })
        XCTAssertNotNil(gate.begin())
        XCTAssertEqual(gate.pendingCount, 1)
    }

    /// Privacy Lock comes on while iOS is asking for permission, or while the Photos
    /// library has the change: the save is asked again at each step and told no.
    func testPrivacyLockTurnedOnMidSaveStopsItAtItsNextStep() throws {
        let settings = LiveSettings()
        let gate = YapPhotoSaveGate(settings: { settings.value })
        let ticket = try XCTUnwrap(gate.begin())
        XCTAssertNil(gate.refusal(for: ticket), "before the permission prompt")

        settings.change { $0.privacyLockEnabled = true }
        // The setting alone stops it, before anything has been told to cancel.
        XCTAssertEqual(gate.refusal(for: ticket), .privacyLock, "before the change is handed over")
        XCTAssertEqual(gate.refusal(for: ticket), .privacyLock, "inside the change block")
    }

    /// Called off when the lock came on, a save stays called off: the lock being turned
    /// off again before its next step does not let it through.
    func testASaveCalledOffByPrivacyLockStaysCalledOff() throws {
        let settings = LiveSettings()
        let gate = YapPhotoSaveGate(settings: { settings.value })
        let first = try XCTUnwrap(gate.begin())
        let second = try XCTUnwrap(gate.begin())
        XCTAssertEqual(gate.pendingCount, 2)

        settings.change { $0.privacyLockEnabled = true }
        XCTAssertEqual(gate.cancelAll(), 2)
        XCTAssertEqual(gate.pendingCount, 0)
        XCTAssertEqual(gate.cancelAll(), 0)

        settings.change { $0.privacyLockEnabled = false }
        XCTAssertEqual(gate.refusal(for: first), .cancelled)
        XCTAssertEqual(gate.refusal(for: second), .cancelled)

        // A photo taken after the lock is off again is saved like any other.
        let later = try XCTUnwrap(gate.begin())
        XCTAssertNil(gate.refusal(for: later))
        gate.finish(later)
        XCTAssertEqual(gate.pendingCount, 0)
        XCTAssertEqual(gate.refusal(for: later), .cancelled, "a finished save has no further step")
    }

    func testTurningSaveSnapsOffMidSaveStopsItToo() throws {
        let settings = LiveSettings()
        let gate = YapPhotoSaveGate(settings: { settings.value })
        let ticket = try XCTUnwrap(gate.begin())
        settings.change { $0.saveSnapsToPhotos = false }
        XCTAssertEqual(gate.refusal(for: ticket), .settingOff)
    }

    /// The gate reads the settings as they are saved, so a lock set from Yap Keyboard, in
    /// another process, stops a save here before the app has taken the change over.
    func testTheGateFollowsSettingsSavedInTheSharedStore() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        var settings = store.loadSettings()
        settings.saveSnapsToPhotos = true
        store.saveSettings(settings)

        let gate = YapPhotoSaveGate(settings: { store.loadSettings() })
        let ticket = try XCTUnwrap(gate.begin())
        XCTAssertNil(gate.refusal(for: ticket))

        settings.privacyLockEnabled = true
        store.saveSettings(settings)
        XCTAssertEqual(gate.refusal(for: ticket), .privacyLock)
        XCTAssertNil(gate.begin())
    }

    /// The Photos library runs its change block on a queue of its own, while the main
    /// thread may be turning the lock on.
    func testTheGateIsAskedFromManyThreadsAtOnce() {
        let settings = LiveSettings()
        let gate = YapPhotoSaveGate(settings: { settings.value })
        let tickets = (0..<64).compactMap { _ in gate.begin() }
        XCTAssertEqual(tickets.count, 64)
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            if index == 32 {
                settings.change { $0.privacyLockEnabled = true }
                gate.cancelAll()
            }
            _ = gate.refusal(for: tickets[index])
            gate.finish(tickets[index])
        }
        XCTAssertEqual(gate.pendingCount, 0)
        XCTAssertTrue(tickets.allSatisfy { gate.refusal(for: $0) == .cancelled })
        XCTAssertNil(gate.begin())
    }

    // MARK: Asking and Saving Are One Step

    /// The request to the Photos library, as the tests see it: how often it was made.
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var problems: [String] = []

        func made() {
            lock.lock()
            count += 1
            lock.unlock()
        }

        func problem(_ text: String) {
            lock.lock()
            problems.append(text)
            lock.unlock()
        }

        var madeCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        var found: [String] {
            lock.lock()
            defer { lock.unlock() }
            return problems
        }
    }

    func testAnAllowedSaveMakesItsRequestOnce() throws {
        let settings = LiveSettings()
        let gate = YapPhotoSaveGate(settings: { settings.value })
        let ticket = try XCTUnwrap(gate.begin())
        let requests = Requests()

        XCTAssertNil(gate.performIfAuthorized(ticket) { requests.made() })
        XCTAssertEqual(requests.madeCount, 1)
        XCTAssertEqual(gate.pendingCount, 0, "the ticket is used up")
        XCTAssertEqual(gate.performIfAuthorized(ticket) { requests.made() }, .cancelled)
        XCTAssertEqual(requests.madeCount, 1, "a save makes one request")
    }

    func testNoRequestIsMadeUnderPrivacyLockOrWithTheSwitchOff() throws {
        let requests = Requests()
        let settings = LiveSettings()
        let gate = YapPhotoSaveGate(settings: { settings.value })

        let lockedByTheSwitch = try XCTUnwrap(gate.begin())
        XCTAssertEqual(gate.setPrivacyLock(true) { settings.change { $0.privacyLockEnabled = true } }, 1)
        XCTAssertEqual(gate.performIfAuthorized(lockedByTheSwitch) { requests.made() }, .cancelled)
        XCTAssertNil(gate.begin())
        gate.setPrivacyLock(false) { settings.change { $0.privacyLockEnabled = false } }

        // Locked in the saved settings only, as Yap Keyboard, another process, would do it.
        let lockedOnDisk = try XCTUnwrap(gate.begin())
        settings.change { $0.privacyLockEnabled = true }
        XCTAssertEqual(gate.performIfAuthorized(lockedOnDisk) { requests.made() }, .privacyLock)
        XCTAssertEqual(gate.pendingCount, 1, "refused, not used up: it is called off when the lock is taken over")
        settings.change { $0.privacyLockEnabled = false }

        let switchedOff = try XCTUnwrap(gate.begin())
        settings.change { $0.saveSnapsToPhotos = false }
        XCTAssertEqual(gate.performIfAuthorized(switchedOff) { requests.made() }, .settingOff)

        XCTAssertEqual(requests.madeCount, 0)
    }

    /// The gate goes by what it was told as well as by the settings on disk. A write from
    /// somewhere else that puts the lock back to off there does not open it.
    func testTheGateStaysShutWhenTheSavedSettingsAreOverwritten() throws {
        let settings = LiveSettings()
        let gate = YapPhotoSaveGate(settings: { settings.value })
        gate.setPrivacyLock(true) { settings.change { $0.privacyLockEnabled = true } }

        // Settings read before the lock came on, saved after it.
        settings.change { $0.privacyLockEnabled = false }
        XCTAssertNil(gate.begin())

        gate.setPrivacyLock(false) { settings.change { $0.privacyLockEnabled = false } }
        let ticket = try XCTUnwrap(gate.begin())
        XCTAssertNil(gate.refusal(for: ticket))
    }

    /// A gate made while Privacy Lock is on starts out shut.
    func testAGateMadeUnderPrivacyLockStartsShut() {
        let settings = LiveSettings(privacyLockEnabled: true)
        let gate = YapPhotoSaveGate(settings: { settings.value })
        settings.change { $0.privacyLockEnabled = false }
        XCTAssertNil(gate.begin(), "what the gate was told holds until it is told otherwise")
        gate.setPrivacyLock(false)
        XCTAssertNotNil(gate.begin())
    }

    /// The ticket is handed out as the shutter is pressed, before the photo is prepared.
    /// Privacy Lock coming on while that goes on calls the save off, and the lock being
    /// off again by the time the photo is ready does not bring it back.
    func testPrivacyLockDuringPreparationCallsTheSaveOffForGood() throws {
        let settings = LiveSettings()
        let gate = YapPhotoSaveGate(settings: { settings.value })
        let requests = Requests()

        // The shutter.
        let ticket = try XCTUnwrap(gate.begin())
        // The photo is being prepared: the lock goes on and off again.
        XCTAssertEqual(gate.setPrivacyLock(true) { settings.change { $0.privacyLockEnabled = true } }, 1)
        XCTAssertEqual(gate.setPrivacyLock(false) { settings.change { $0.privacyLockEnabled = false } }, 0)
        // The photo is ready.
        XCTAssertNil(YapPhotosSavePolicy.refusal(for: settings.value), "the settings alone would allow it")
        XCTAssertEqual(gate.refusal(for: ticket), .cancelled)
        XCTAssertEqual(gate.performIfAuthorized(ticket) { requests.made() }, .cancelled)
        XCTAssertEqual(requests.madeCount, 0)

        // With the lock on at the shutter there is no ticket at all.
        gate.setPrivacyLock(true) { settings.change { $0.privacyLockEnabled = true } }
        XCTAssertNil(gate.begin())
    }

    /// The finding, at every place the switch can be thrown between two steps of a save:
    /// on, off, and on again. The save was asked while the lock was off, was called off
    /// in between, and must not make its request.
    func testOnOffOnBetweenTheStepsOfASaveMakesNoRequest() throws {
        for stopsAfterOff in [false, true] {
            let settings = LiveSettings()
            let gate = YapPhotoSaveGate(settings: { settings.value })
            let requests = Requests()
            let ticket = try XCTUnwrap(gate.begin())
            XCTAssertNil(gate.refusal(for: ticket), "before the change is handed over")

            gate.setPrivacyLock(true) { settings.change { $0.privacyLockEnabled = true } }
            gate.setPrivacyLock(false) { settings.change { $0.privacyLockEnabled = false } }
            if !stopsAfterOff {
                gate.setPrivacyLock(true) { settings.change { $0.privacyLockEnabled = true } }
            }

            XCTAssertEqual(gate.pendingCount, 0)
            XCTAssertEqual(gate.performIfAuthorized(ticket) { requests.made() }, .cancelled)
            XCTAssertEqual(requests.madeCount, 0)
        }
    }

    /// The finding itself. The save is inside the Photos library's change block and asks
    /// the gate. In the very moment it is being answered, the switch is thrown on another
    /// thread: on, off, on.
    ///
    /// The gate used to let go of its lock between finding the ticket and reading the
    /// settings. All three throws fitted in there: the ticket was called off, the settings
    /// said "off" again when they were read, the request was made, and the lock was on with
    /// no save under way. Here the moment is held open for the throws to get in, and they
    /// cannot: they wait for the gate, and happen after the request, as a whole.
    func testOnOffOnWhileTheSaveIsBeingAnsweredCannotGetInBetween() throws {
        let settings = LiveSettings()
        let gateBox = GateBox()
        let requests = Requests()
        let throwsDone = DispatchSemaphore(value: 0)
        let steps = Counter()
        let armed = Counter()

        let gate = YapPhotoSaveGate(settings: {
            // Armed for the one read made while the save is being answered.
            if armed.takeIfSet(), let gate = gateBox.gate {
                Thread.detachNewThread {
                    gate.setPrivacyLock(true) {
                        settings.change { $0.privacyLockEnabled = true }
                        steps.add()
                    }
                    gate.setPrivacyLock(false) {
                        settings.change { $0.privacyLockEnabled = false }
                        steps.add()
                    }
                    gate.setPrivacyLock(true) {
                        settings.change { $0.privacyLockEnabled = true }
                        steps.add()
                    }
                    throwsDone.signal()
                }
                // Room for all three, were anything to let them in.
                _ = throwsDone.wait(timeout: .now() + 0.25)
            }
            return settings.value
        })
        gateBox.gate = gate
        let ticket = try XCTUnwrap(gate.begin())

        armed.set()
        let refusal = gate.performIfAuthorized(ticket) {
            requests.made()
            // The request is made with the lock off and none of the throws begun.
            if settings.value.privacyLockEnabled { requests.problem("requested with Privacy Lock on") }
            if steps.value != 0 { requests.problem("requested after \(steps.value) throws of the switch") }
        }
        XCTAssertNil(refusal, "allowed: the lock was off when it was asked, and still is")
        XCTAssertEqual(requests.madeCount, 1)
        XCTAssertEqual(requests.found, [])

        // The throws happen now, all of them, after the request.
        if steps.value < 3 {
            XCTAssertEqual(throwsDone.wait(timeout: .now() + 5), .success)
        }
        XCTAssertEqual(steps.value, 3)
        XCTAssertTrue(settings.value.privacyLockEnabled)
        XCTAssertEqual(gate.performIfAuthorized(ticket) { requests.made() }, .cancelled)
        XCTAssertNil(gate.begin())
        XCTAssertEqual(requests.madeCount, 1)
    }

    /// The same race left to chance, many times over: a save making its request while the
    /// switch is thrown on, off and on from another thread. Whichever way it falls, a
    /// request is only ever made before the first throw, with the lock off.
    func testOnOffOnRacingASaveNeverRequestsUnderPrivacyLock() throws {
        let requested = Counter()
        let refused = Counter()
        let problems = Requests()
        let rounds = 4_000

        DispatchQueue.concurrentPerform(iterations: rounds) { _ in
            let settings = LiveSettings()
            let gate = YapPhotoSaveGate(settings: { settings.value })
            guard let ticket = gate.begin() else {
                problems.problem("no ticket")
                return
            }
            // Written inside the gate, read inside the gate: no lock of its own needed.
            let throwsBegun = Counter()
            let group = DispatchGroup()
            let start = DispatchSemaphore(value: 0)

            DispatchQueue.global().async(group: group) {
                start.wait()
                for enabled in [true, false, true] {
                    gate.setPrivacyLock(enabled) {
                        throwsBegun.add()
                        settings.change { $0.privacyLockEnabled = enabled }
                    }
                }
            }
            DispatchQueue.global().async(group: group) {
                start.wait()
                // The early look a save takes before it hands the change over.
                _ = gate.refusal(for: ticket)
                let refusal = gate.performIfAuthorized(ticket) {
                    requested.add()
                    if throwsBegun.value != 0 {
                        problems.problem("requested after \(throwsBegun.value) throws")
                    }
                    if settings.value.privacyLockEnabled {
                        problems.problem("requested with Privacy Lock on")
                    }
                }
                if let refusal {
                    refused.add()
                    if throwsBegun.value == 0 {
                        problems.problem("refused (\(refusal.rawValue)) with the lock never on")
                    }
                }
            }
            start.signal()
            start.signal()
            group.wait()

            if gate.pendingCount != 0 { problems.problem("a save left under way") }
            if gate.begin() != nil { problems.problem("a ticket under Privacy Lock") }
        }

        XCTAssertEqual(problems.found, [])
        XCTAssertEqual(requested.value + refused.value, rounds)
    }

    /// Turning the lock on writes the setting and calls the saves off as one step: a save
    /// that asks while the setting is being written waits, and is then told no.
    func testTurningPrivacyLockOnWritesAndCallsOffInOneStep() throws {
        let settings = LiveSettings()
        let gate = YapPhotoSaveGate(settings: { settings.value })
        let requests = Requests()
        let ticket = try XCTUnwrap(gate.begin())
        let asked = DispatchSemaphore(value: 0)
        let answered = DispatchSemaphore(value: 0)
        let answer = RefusalBox()

        let cancelled = gate.setPrivacyLock(true) {
            // The setting is not written yet; the saves are called off already.
            DispatchQueue.global().async {
                asked.signal()
                answer.value = gate.performIfAuthorized(ticket) { requests.made() }
                answered.signal()
            }
            asked.wait()
            // Room for the save to get through, were the gate open while this is written.
            Thread.sleep(forTimeInterval: 0.05)
            XCTAssertEqual(requests.madeCount, 0)
            settings.change { $0.privacyLockEnabled = true }
        }
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(answered.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(answer.value, .cancelled)
        XCTAssertEqual(requests.madeCount, 0)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func add() {
            lock.lock()
            count += 1
            lock.unlock()
        }

        func set() {
            lock.lock()
            count = 1
            lock.unlock()
        }

        /// `true` once after `set`.
        func takeIfSet() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard count > 0 else { return false }
            count = 0
            return true
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    private final class GateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var held: YapPhotoSaveGate?

        var gate: YapPhotoSaveGate? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return held
            }
            set {
                lock.lock()
                held = newValue
                lock.unlock()
            }
        }
    }

    private final class RefusalBox: @unchecked Sendable {
        private let lock = NSLock()
        private var held: YapPhotosSavePolicy.Refusal?

        var value: YapPhotosSavePolicy.Refusal? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return held
            }
            set {
                lock.lock()
                held = newValue
                lock.unlock()
            }
        }
    }
}
