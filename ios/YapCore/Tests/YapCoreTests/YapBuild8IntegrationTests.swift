import XCTest
@testable import YapChangelog
@testable import YapCore

/// Build 8 (0.1.87), put together: what joins the four branches.
///
///   Keyboard     every setting on Settings → Keyboard reaches the keys, and stays saved
///   Live         a paired computer's session has a Live Activity of its own, next to this
///                iPhone's, that can be sent away for a session and never shows what was
///                said while Privacy Lock is on
///   Thin client  a stream to a paired Mac falls back to this iPhone with all of the audio
///                when the Mac is busy or gone, and the local speech model only waits while
///                a Mac that streams is really there
final class YapBuild8IntegrationTests: XCTestCase {

    // MARK: - Helpers

    private func makeStore() -> (YapSharedStore, UserDefaults, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild8Integration-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = "com.yap.tests.build8-integration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, defaults, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // YapCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // YapCore
            .deletingLastPathComponent() // ios
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The source without its comments.
    private func code(_ source: String) -> String {
        source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it.
    private func block(
        in code: String,
        from opening: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", file: file, line: line)
            return ""
        }
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex {
            switch code[index] {
            case "{": depth += 1
            case "}": depth -= 1
            default: break
            }
            if depth == 0 { break }
            index = code.index(after: index)
        }
        return String(code[start.lowerBound..<index])
    }

    private func stringLiterals(in code: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
        let range = NSRange(code.startIndex..., in: code)
        return regex.matches(in: code, range: range).compactMap { match in
            Range(match.range(at: 1), in: code).map { String(code[$0]) }
        }
    }

    /// Products and features of the platform's maker. App Store Connect turns a build down
    /// (ITMS-90626) when an intent, a control or a widget names one in what it exports.
    private static let forbiddenWords = [
        "Mac", "iPhone", "iPad", "Apple", "Siri", "Dynamic Island", "Lock Screen", "Home Screen",
        "StandBy", "iCloud", "Control Center", "Action Button", "Watch"
    ]

    /// The forbidden words in `text`, as whole words in any case: "Mac", not "machine".
    private func forbiddenWords(in text: String) -> [String] {
        Self.forbiddenWords.filter { word in
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: word) + "\\b"
            return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    private let studioID = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    private let bookID = UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!

    private func studio(streams: Bool? = true) -> YapPairedMac {
        YapPairedMac(
            id: studioID,
            macName: "Mac Studio",
            token: "studio-token",
            lastHost: "192.168.1.20",
            pairedAt: Date(timeIntervalSince1970: 1_000),
            capabilities: YapMacComputeCapabilities(enabled: true, macName: "Mac Studio", supportsStreaming: streams)
        )
    }

    private func status(
        mode: YapRemoteMacSessionMode = .meeting,
        startedAt: Double? = 1_766_200_000,
        isPaused: Bool = false,
        line: String? = "Let's ship the keyboard on Friday.",
        bullets: [String] = ["Ship on Friday", "Raj owns the build"],
        vaultLocked: Bool = false
    ) -> YapRemoteMacStatus {
        YapRemoteMacStatus(
            macId: "studio-1",
            macName: "Mac Studio",
            mode: mode,
            isPaused: isPaused,
            startedAt: startedAt,
            markCount: 3,
            vaultLocked: vaultLocked,
            recentLine: line,
            catchUpWindowMinutes: 5,
            catchUpBullets: bullets,
            updatedAt: (startedAt ?? 1_766_200_000) + 300
        )
    }

    private func session(
        _ macID: UUID? = nil,
        mode: YapRemoteMacSessionMode = .meeting,
        startedAt: Double? = 1_766_200_000,
        name: String = "Mac Studio"
    ) -> YapRemoteMacSession {
        YapRemoteMacSession(
            macID: macID ?? studioID,
            macName: name,
            status: status(mode: mode, startedAt: startedAt)
        )
    }

    // MARK: - Keyboard: All 32 Settings Reach the Keys

    /// One row per setting on Settings → Keyboard: how it is changed, and the one field of
    /// the keyboard's runtime settings that has to move with it, and with nothing else.
    private typealias Runtime = YapKeyboardRuntimeSettings
    private static let keyboardSettings: [(
        name: String,
        change: (inout YapKeyboardPreferences) -> Void,
        moved: [PartialKeyPath<YapKeyboardRuntimeSettings>]
    )] = [
        ("autoCapitalization", { $0.autoCapitalization = false }, [\Runtime.autoCapitalization]),
        ("autoCorrection", { $0.autoCorrection = false }, [\Runtime.autoCorrection]),
        ("checkSpelling", { $0.checkSpelling = false }, [\Runtime.checkSpelling]),
        ("predictiveTextBar", { $0.predictiveTextBar = false }, [\Runtime.predictiveBar]),
        ("enableCapsLock", { $0.enableCapsLock = false }, [\Runtime.enableCapsLock]),
        ("smartPunctuation", { $0.smartPunctuation = false }, [\Runtime.smartPunctuation]),
        ("periodShortcut", { $0.periodShortcut = false }, [\Runtime.doubleSpacePeriod]),
        ("adaptiveHitboxes", { $0.adaptiveHitboxes = false }, [\Runtime.adaptiveHitboxes]),
        ("useAmbientContextForPredictions", { $0.useAmbientContextForPredictions = false },
         [\Runtime.useAmbientContextForPredictions]),
        ("suggestsFollowUps", { $0.suggestsFollowUps = false }, [\Runtime.suggestsFollowUps]),
        ("keyboardClicks", { $0.keyboardClicks = false }, [\Runtime.keyboardClicks]),
        // The master switch has a field of its own: the three under it stay as they were.
        ("hapticFeedbackEnabled", { $0.hapticFeedbackEnabled = false }, [\Runtime.hapticFeedbackEnabled]),
        ("hapticKeyPress", { $0.hapticKeyPress = false }, [\Runtime.keyPressHaptics]),
        ("hapticModifiers", { $0.hapticModifiers = false }, [\Runtime.modifierHaptics]),
        ("hapticTrackpad", { $0.hapticTrackpad = false }, [\Runtime.trackpadHaptics]),
        ("keyPressCallouts", { $0.keyPressCallouts = false }, [\Runtime.keyCallouts]),
        ("spacebarTrackpad", { $0.spacebarTrackpad = false }, [\Runtime.spacebarTrackpad]),
        ("longPressAlternates", { $0.longPressAlternates = false }, [\Runtime.longPressAlternates]),
        ("slideChords", { $0.slideChords = false }, [\Runtime.slideChords]),
        ("glideTyping", { $0.glideTyping = false }, [\Runtime.glideTyping]),
        ("gboardGestures", { $0.gboardGestures = false }, [\Runtime.gboardGestures]),
        ("backspaceSwipeSensitivity", { $0.backspaceSwipeSensitivity = 1.6 }, [\Runtime.backspaceSwipeSensitivity]),
        ("holdSpaceLens", { $0.holdSpaceLens = false }, [\Runtime.holdSpaceLens]),
        ("dragAnimationStyle", { $0.dragAnimationStyle = .beads }, [\Runtime.dragAnimationStyle]),
        ("defaultDeckMode", { $0.defaultDeckMode = .voice }, [\Runtime.defaultToABC]),
        ("autoListenOnKeyboardOpen", { $0.autoListenOnKeyboardOpen = false }, [\Runtime.autoListenOnOpen]),
        ("showToolbarExtras", { $0.showToolbarExtras = false }, [\Runtime.showToolbarExtras]),
        ("autoReturnToLetters", { $0.autoReturnToLetters = false }, [\Runtime.autoReturnToLetters]),
        // The theme and whether it follows Light and Dark: two settings, two fields.
        ("themeID", { $0.themeID = .porcelainSculpt }, [\Runtime.themeID]),
        ("themeAppearance", { $0.themeAppearance = .dark }, [\Runtime.themeAppearance]),
        ("blendWithBottomDock", { $0.blendWithBottomDock = false }, [\Runtime.blendWithBottomDock]),
        ("glideTrailColor", { $0.glideTrailColor = .ocean }, [\Runtime.glideTrailColor])
    ]

    /// Every stored field of the runtime settings, 32 of them, to see which a change moved.
    private static let runtimeFields: [PartialKeyPath<YapKeyboardRuntimeSettings>] = [
        \Runtime.autoCapitalization, \Runtime.autoCorrection, \Runtime.checkSpelling, \Runtime.predictiveBar,
        \Runtime.enableCapsLock, \Runtime.smartPunctuation, \Runtime.doubleSpacePeriod, \Runtime.adaptiveHitboxes,
        \Runtime.useAmbientContextForPredictions, \Runtime.suggestsFollowUps, \Runtime.backspaceSwipeSensitivity,
        \Runtime.holdSpaceLens, \Runtime.dragAnimationStyle,
        \Runtime.keyboardClicks, \Runtime.hapticFeedbackEnabled, \Runtime.keyPressHaptics, \Runtime.modifierHaptics,
        \Runtime.trackpadHaptics, \Runtime.keyCallouts, \Runtime.spacebarTrackpad, \Runtime.longPressAlternates,
        \Runtime.slideChords, \Runtime.glideTyping, \Runtime.gboardGestures, \Runtime.autoReturnToLetters,
        \Runtime.defaultToABC, \Runtime.autoListenOnOpen, \Runtime.showToolbarExtras,
        \Runtime.themeID, \Runtime.themeAppearance, \Runtime.blendWithBottomDock, \Runtime.glideTrailColor
    ]

    /// The names of the fields `YapKeyboardRuntimeSettings` really stores, as the runtime
    /// reports them: a field added or dropped there shows up here without being listed.
    private static let storedRuntimeFieldNames = [
        "autoCapitalization", "autoCorrection", "checkSpelling", "predictiveBar", "enableCapsLock",
        "smartPunctuation", "doubleSpacePeriod", "adaptiveHitboxes", "useAmbientContextForPredictions", "suggestsFollowUps",
        "keyboardClicks", "hapticFeedbackEnabled",
        "keyPressHaptics", "modifierHaptics", "trackpadHaptics", "keyCallouts", "spacebarTrackpad",
        "longPressAlternates", "slideChords", "glideTyping", "gboardGestures", "backspaceSwipeSensitivity",
        "holdSpaceLens", "dragAnimationStyle", "autoReturnToLetters", "defaultToABC", "autoListenOnOpen", "showToolbarExtras", "themeID", "themeAppearance",
        "blendWithBottomDock", "glideTrailColor"
    ]

    private func moved(
        from before: YapKeyboardRuntimeSettings,
        to after: YapKeyboardRuntimeSettings
    ) -> Set<PartialKeyPath<YapKeyboardRuntimeSettings>> {
        Set(Self.runtimeFields.filter { field in
            // Switches, and the five choices that are not: the theme, its appearance, the
            // trail's color, how far a Delete swipe goes and what it looks like.
            (before[keyPath: field] as? AnyHashable) != (after[keyPath: field] as? AnyHashable)
        })
    }

    func testTheDefaultPreferencesAreTheKeyboardsOwnDefaults() {
        XCTAssertEqual(YapKeyboardRuntimeSettings(preferences: .default), .default)
        XCTAssertEqual(YapKeyboardRuntimeSettings(preferences: .default), YapKeyboardRuntimeSettings())
        // Native Keyboard is the default.
        XCTAssertTrue(YapKeyboardRuntimeSettings.default.defaultToABC)
    }

    func testEachOfThe32KeyboardSettingsMovesItsOwnRuntimeField() throws {
        XCTAssertEqual(Self.keyboardSettings.count, YapKeyboardPreferences.userConfigurableCount)
        XCTAssertEqual(Self.keyboardSettings.count, 32)
        XCTAssertEqual(Set(Self.keyboardSettings.map(\.name)).count, 32)

        // The names are the keys the preferences are saved under: none is missing here.
        let data = try JSONEncoder().encode(YapKeyboardPreferences.default)
        let keys = Set(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys)
        XCTAssertEqual(Set(Self.keyboardSettings.map(\.name)), keys.subtracting(["dictionaryResetGeneration", "dictionaryResetAt"]))

        let defaults = YapKeyboardRuntimeSettings(preferences: .default)
        for setting in Self.keyboardSettings {
            var preferences = YapKeyboardPreferences.default
            setting.change(&preferences)
            XCTAssertNotEqual(preferences, .default, setting.name)
            let runtime = YapKeyboardRuntimeSettings(preferences: preferences)
            XCTAssertEqual(moved(from: defaults, to: runtime), Set(setting.moved), setting.name)
        }

        // Between them the 32 settings reach every field the keyboard reads.
        XCTAssertEqual(Set(Self.keyboardSettings.flatMap(\.moved)), Set(Self.runtimeFields))
    }

    func testTheRuntimeSettingsStore32FieldsOneForEachSetting() {
        // What the struct stores, read off it and not off a list kept here: 32, no more, and
        // the Customization Studio's one value and the one for how keys feel after them.
        let fields = Mirror(reflecting: YapKeyboardRuntimeSettings.default).children.compactMap(\.label)
        XCTAssertEqual(fields.suffix(2), ["customization", "haptics"])
        let stored = Array(fields.dropLast(2))
        XCTAssertEqual(stored.count, 32)
        XCTAssertEqual(stored.count, YapKeyboardPreferences.userConfigurableCount)
        XCTAssertEqual(stored, Self.storedRuntimeFieldNames)
        XCTAssertEqual(Self.runtimeFields.count, 32)
        XCTAssertEqual(Set(Self.runtimeFields).count, 32)

        // One setting, one field: every row names exactly one, and no two the same.
        XCTAssertTrue(Self.keyboardSettings.allSatisfy { $0.moved.count == 1 })
        XCTAssertEqual(Set(Self.keyboardSettings.flatMap(\.moved)).count, 32)

        // And each on its own, from a start where every other setting is already changed:
        // putting one back moves its field back and leaves the other thirty-one where they are.
        var everyChange = YapKeyboardPreferences.default
        for setting in Self.keyboardSettings {
            setting.change(&everyChange)
        }
        let allChanged = YapKeyboardRuntimeSettings(preferences: everyChange)
        XCTAssertEqual(moved(from: .default, to: allChanged), Set(Self.runtimeFields))
        for (index, setting) in Self.keyboardSettings.enumerated() {
            var preferences = YapKeyboardPreferences.default
            for (other, change) in Self.keyboardSettings.enumerated() where other != index {
                change.change(&preferences)
            }
            let runtime = YapKeyboardRuntimeSettings(preferences: preferences)
            XCTAssertEqual(moved(from: allChanged, to: runtime), Set(setting.moved), setting.name)
        }
    }

    func testEverySettingChangedAtOnceChangesEveryRuntimeField() {
        var preferences = YapKeyboardPreferences.default
        for setting in Self.keyboardSettings {
            setting.change(&preferences)
        }
        XCTAssertEqual(
            YapKeyboardRuntimeSettings(preferences: preferences),
            YapKeyboardRuntimeSettings(
                autoCapitalization: false, autoCorrection: false, checkSpelling: false, predictiveBar: false,
                enableCapsLock: false, smartPunctuation: false, doubleSpacePeriod: false, adaptiveHitboxes: false,
                useAmbientContextForPredictions: false, suggestsFollowUps: false, keyboardClicks: false, hapticFeedbackEnabled: false, keyPressHaptics: false, modifierHaptics: false,
                trackpadHaptics: false, keyCallouts: false, spacebarTrackpad: false, longPressAlternates: false,
                slideChords: false, glideTyping: false, gboardGestures: false,
                backspaceSwipeSensitivity: 1.6, holdSpaceLens: false, dragAnimationStyle: .beads,
                autoReturnToLetters: false,
                defaultToABC: false, autoListenOnOpen: false, showToolbarExtras: false,
                themeID: .porcelainSculpt, themeAppearance: .dark, blendWithBottomDock: false,
                glideTrailColor: .ocean
            )
        )
    }

    func testTheHapticMasterSwitchSilencesEveryHapticAndKeepsEachChoice() throws {
        // Off, with all three under it on: nothing is felt, and each still says "on".
        var preferences = YapKeyboardPreferences.default
        preferences.hapticFeedbackEnabled = false
        var runtime = YapKeyboardRuntimeSettings(preferences: preferences)
        XCTAssertFalse(runtime.hapticFeedbackEnabled)
        XCTAssertFalse(runtime.effectiveKeyPressHaptics)
        XCTAssertFalse(runtime.effectiveModifierHaptics)
        XCTAssertFalse(runtime.effectiveTrackpadHaptics)
        XCTAssertTrue(runtime.keyPressHaptics, "what was chosen for letters is kept")
        XCTAssertTrue(runtime.modifierHaptics)
        XCTAssertTrue(runtime.trackpadHaptics)

        // Every mix of the three: the master switch off silences all of them and changes
        // none; back on, each is felt exactly when its own switch says so.
        for mix in 0..<8 {
            let (keys, modifiers, trackpad) = (mix & 1 != 0, mix & 2 != 0, mix & 4 != 0)
            preferences = YapKeyboardPreferences(
                hapticFeedbackEnabled: false, hapticKeyPress: keys, hapticModifiers: modifiers, hapticTrackpad: trackpad
            )
            runtime = YapKeyboardRuntimeSettings(preferences: preferences)
            XCTAssertEqual(
                [runtime.keyPressHaptics, runtime.modifierHaptics, runtime.trackpadHaptics],
                [keys, modifiers, trackpad],
                "mix \(mix): each choice is carried over as it was set"
            )
            XCTAssertEqual(
                [runtime.effectiveKeyPressHaptics, runtime.effectiveModifierHaptics, runtime.effectiveTrackpadHaptics],
                [false, false, false],
                "mix \(mix): nothing is felt"
            )
            // The keyboard feels what Settings says it does.
            XCTAssertEqual(runtime.effectiveKeyPressHaptics, preferences.effectiveKeyPressHaptics)
            XCTAssertEqual(runtime.effectiveModifierHaptics, preferences.effectiveModifierHaptics)
            XCTAssertEqual(runtime.effectiveTrackpadHaptics, preferences.effectiveTrackpadHaptics)

            preferences.hapticFeedbackEnabled = true
            runtime = YapKeyboardRuntimeSettings(preferences: preferences)
            XCTAssertTrue(runtime.hapticFeedbackEnabled)
            XCTAssertEqual(
                [runtime.effectiveKeyPressHaptics, runtime.effectiveModifierHaptics, runtime.effectiveTrackpadHaptics],
                [keys, modifiers, trackpad],
                "mix \(mix): back on, each as it was chosen"
            )
            XCTAssertEqual(runtime.effectiveKeyPressHaptics, preferences.effectiveKeyPressHaptics)
            XCTAssertEqual(runtime.effectiveModifierHaptics, preferences.effectiveModifierHaptics)
            XCTAssertEqual(runtime.effectiveTrackpadHaptics, preferences.effectiveTrackpadHaptics)
        }

        // The switch on a keyboard that is open: the settings it is handed say the same.
        var on = YapKeyboardPreferences.default
        on.hapticModifiers = false
        var off = on
        off.hapticFeedbackEnabled = false
        let update = YapKeyboardPreferenceUpdate.resolve(from: on, to: off)
        XCTAssertFalse(update.settings.effectiveKeyPressHaptics)
        XCTAssertFalse(update.settings.effectiveTrackpadHaptics)
        XCTAssertTrue(update.settings.keyPressHaptics)
        XCTAssertFalse(update.settings.modifierHaptics)

        // What is felt is asked through the three helpers and nowhere through a kind's own
        // switch, which no longer knows about the master switch.
        let feedback = code(try source("Shared/Keyboard/YapKeyboardFeedback.swift"))
        for own in ["settings.keyPressHaptics", "settings.modifierHaptics", "settings.trackpadHaptics"] {
            XCTAssertFalse(feedback.contains(own), "\(own) skips the master switch")
        }
        // A key press and a swipe are asked of what the three were resolved to, with the theme.
        XCTAssertTrue(feedback.contains("feel(felt.keyDown(kind)?.scaled(by: force * level))"))
        XCTAssertTrue(feedback.contains("let next = YapKeyboardTheme.resolvedHaptics("))
        XCTAssertTrue(feedback.contains("if settings.effectiveModifierHaptics { light.impactOccurred() }"))
        XCTAssertTrue(feedback.contains("if settings.effectiveTrackpadHaptics { medium.impactOccurred() }"))
        XCTAssertTrue(feedback.contains("guard settings.effectiveTrackpadHaptics, now - lastSelectionAt >= Self.selectionInterval else { return }"))
        XCTAssertTrue(feedback.contains("guard settings.effectiveModifierHaptics else { return }"))
        // Nothing else that is shipped reads a haptic off the runtime settings.
        for path in ["Shared/Keyboard", "YapKeyboard", "Yap/Views"] {
            let folder = ios.appendingPathComponent(path)
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "swift" {
                let text = code(try String(contentsOf: file, encoding: .utf8))
                for own in [".keyPressHaptics", ".modifierHaptics", ".trackpadHaptics"] {
                    XCTAssertFalse(text.contains(own), "\(file.lastPathComponent) reads \(own)")
                }
            }
        }
    }

    func testKeyboardSettingsThatWereSavedAreWhatTheKeyboardReads() {
        let (store, defaults, cleanUp) = makeStore()
        defer { cleanUp() }

        XCTAssertEqual(YapKeyboardRuntimeSettings(preferences: store.loadKeyboardPreferences()), .default)

        // One switch at a time, as Settings → Keyboard saves them.
        var expected = YapKeyboardPreferences.default
        for setting in Self.keyboardSettings {
            setting.change(&expected)
            let saved = store.updateKeyboardPreferences { setting.change(&$0) }
            XCTAssertEqual(saved, expected, setting.name)
            XCTAssertEqual(store.loadKeyboardPreferences(), expected, setting.name)
            XCTAssertEqual(
                YapKeyboardRuntimeSettings(preferences: store.loadKeyboardPreferences()),
                YapKeyboardRuntimeSettings(preferences: expected),
                setting.name
            )
        }

        // The keyboard extension is another process with a store of its own on the same
        // container: it reads what the app wrote.
        let extensionStore = YapSharedStore(
            customContainerURL: store.containerURL,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        XCTAssertEqual(extensionStore.loadKeyboardPreferences(), expected)
        let runtime = YapKeyboardRuntimeSettings(preferences: extensionStore.loadKeyboardPreferences())
        XCTAssertFalse(runtime.defaultToABC)
        XCTAssertFalse(runtime.autoCorrection)
        XCTAssertFalse(runtime.showToolbarExtras)

        // "Auto-Listen on Keyboard Open" is the setting older builds kept in `YapSettings`.
        XCTAssertFalse(extensionStore.loadSettings().autoListenOnKeyboardAppear)

        // "Reset Keyboard Settings": back to the defaults, for the keyboard too.
        store.resetKeyboardPreferences()
        XCTAssertEqual(YapKeyboardRuntimeSettings(preferences: extensionStore.loadKeyboardPreferences()), .default)
    }

    func testAKeyboardThatIsOpenTakesNewPreferencesWithoutLosingItsPlace() {
        let before = YapKeyboardPreferences.default

        // Built from them a moment ago: nothing to do.
        let first = YapKeyboardPreferenceUpdate.resolve(from: nil, to: before)
        XCTAssertEqual(first.settings, .default)
        XCTAssertNil(first.switchesToABC)
        XCTAssertFalse(first.forgetsLearning)

        // A switch that is not the deck: the settings follow, the deck stays where it is.
        var clicksOff = before
        clicksOff.keyboardClicks = false
        let quiet = YapKeyboardPreferenceUpdate.resolve(from: before, to: clicksOff)
        XCTAssertFalse(quiet.settings.keyboardClicks)
        XCTAssertNil(quiet.switchesToABC, "someone who is typing is not thrown back to the voice deck")
        XCTAssertFalse(quiet.forgetsLearning)

        // "Default Deck" changed: that deck comes up, once.
        var voice = clicksOff
        voice.defaultDeckMode = .voice
        XCTAssertEqual(YapKeyboardPreferenceUpdate.resolve(from: clicksOff, to: voice).switchesToABC, false)
        XCTAssertNil(YapKeyboardPreferenceUpdate.resolve(from: voice, to: voice).switchesToABC)
        var letters = voice
        letters.defaultDeckMode = .abc
        XCTAssertEqual(YapKeyboardPreferenceUpdate.resolve(from: voice, to: letters).switchesToABC, true)

        // "Reset Keyboard Dictionary": what was learned goes, the settings stay.
        let reset = voice.resettingDictionary(now: Date(timeIntervalSince1970: 1_766_000_000))
        let forgetting = YapKeyboardPreferenceUpdate.resolve(from: voice, to: reset)
        XCTAssertTrue(forgetting.forgetsLearning)
        XCTAssertEqual(forgetting.settings, YapKeyboardRuntimeSettings(preferences: voice))
        XCTAssertFalse(YapKeyboardPreferenceUpdate.resolve(from: reset, to: reset).forgetsLearning)
        // "Reset Keyboard Settings" keeps what was learned.
        XCTAssertFalse(YapKeyboardPreferenceUpdate.resolve(from: reset, to: reset.resettingSettings()).forgetsLearning)
    }

    func testTheKeyboardAndTheSandboxBothFollowTheSavedPreferences() throws {
        // Saving tells every process.
        let saving = code(try source("YapCore/Sources/YapCore/YapSharedStore+KeyboardPreferences.swift"))
        let save = block(in: saving, from: "func saveKeyboardPreferences(_ preferences: YapKeyboardPreferences) -> Bool {")
        XCTAssertTrue(save.contains("postIfNotifying(.keyboardPreferencesChanged)"))

        // The extension: built from them, told when they change, and reads them again
        // when it appears and as the field changes.
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        XCTAssertTrue(keyboard.contains("settings: YapKeyboardRuntimeSettings(preferences: viewModel.keyboardPreferences),"))
        XCTAssertFalse(keyboard.contains("settings: YapKeyboardRuntimeSettings(),"), "Apple's defaults, whatever Settings says")
        XCTAssertTrue(keyboard.contains("observe(.keyboardPreferencesChanged) { $0.reloadKeyboardPreferences() }"))
        // Built with the settings it has just read, so they are not decoded twice.
        XCTAssertTrue(keyboard.contains(
            "self.keyboardPreferences = store.loadKeyboardPreferences(fallbackSettings: loadedSettings)"
        ))
        let appear = block(in: keyboard, from: "func keyboardWillAppear() {")
        // Not a second time within a moment of being built: `launchFreshness`.
        XCTAssertTrue(appear.contains("reloadKeyboardPreferences(minimumInterval: Self.launchFreshness)"))
        let textChanged = block(in: keyboard, from: "override func textDidChange(_ textInput: UITextInput?) {")
        XCTAssertTrue(textChanged.contains("viewModel.reloadKeyboardPreferences(minimumInterval: Self.preferencesReloadInterval)"))
        let willAppear = block(in: keyboard, from: "override func viewWillAppear(_ animated: Bool) {")
        XCTAssertTrue(willAppear.contains("viewModel.keyboardWillAppear()"))
        let reload = block(in: keyboard, from: "func reloadKeyboardPreferences(minimumInterval: TimeInterval = 0) {")
        XCTAssertTrue(reload.contains("let loaded = store.loadKeyboardPreferences()"))
        XCTAssertTrue(reload.contains("onKeyboardPreferencesChanged?(previous)"))
        XCTAssertTrue(keyboard.contains("self.typing?.apply(self.viewModel.keyboardPreferences, replacing: previous)"))
        // Auto-listen is the keyboard preference now, not only the older setting.
        XCTAssertTrue(keyboard.contains("autoListenEnabled: keyboardPreferences.autoListenOnKeyboardOpen,"))

        // The sandbox in Settings → Keyboard: the same session, the same preferences.
        let sandbox = code(try source("Yap/Views/KeyboardSandboxView.swift"))
        XCTAssertTrue(sandbox.contains("settings: YapKeyboardRuntimeSettings(preferences: preferences),"))
        XCTAssertTrue(sandbox.contains("YapSharedStore.shared.loadKeyboardPreferences()"))
        let view = block(in: sandbox, from: "struct KeyboardSandboxView: View {")
        XCTAssertTrue(view.contains("sandbox.apply(model.keyboardPreferences)"))
        XCTAssertTrue(view.contains(".onChange(of: model.keyboardPreferences) { _, preferences in\n            sandbox.apply(preferences)"))
        // It is the UIKit key deck the extension uses, with the tab bar out of its way.
        XCTAssertTrue(view.contains("YapKeyboardSurfaceRepresentable(session: sandbox.session) {"))
        XCTAssertTrue(view.contains(".toolbar(.hidden, for: .tabBar)"))

        // The app's own copy follows the store as well, wherever it was saved from.
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        XCTAssertTrue(model.contains("observe(.keyboardPreferencesChanged) { $0.adoptStoredKeyboardPreferences() }"))

        // And the session does something with each change.
        let session = code(try source("Shared/Keyboard/YapKeyboardTypingSession.swift"))
        let apply = block(in: session, from: "public func apply(_ preferences: YapKeyboardPreferences, replacing previous: YapKeyboardPreferences?) {")
        XCTAssertTrue(apply.contains("YapKeyboardPreferenceUpdate.resolve(from: previous, to: preferences)"))
        XCTAssertTrue(apply.contains("settings = update.settings"))
        XCTAssertTrue(apply.contains("isDeckActive = showsLetters"))
        XCTAssertTrue(apply.contains("forgetLearning()"))
        // The Catch-Up and Snippets buttons are a setting too.
        let bar = code(try source("Shared/YapKeyboardView.swift"))
        XCTAssertTrue(bar.contains("if typing.settings.showToolbarExtras {"))
    }

    // MARK: - Live Activity Attributes: Old Activities Still Read

    private func decodeIdentity(_ json: String) throws -> YapLiveActivityIdentity {
        try JSONDecoder().decode(YapLiveActivityIdentity.self, from: Data(json.utf8))
    }

    func testAnActivityFromBeforeBuild8ReadsAsThisIPhonesOwn() throws {
        // All a Build 7 activity ever stored.
        let old = try decodeIdentity(#"{"launchId":"3F2504E0-4F89-11D3-9A0C-0305E82C3301"}"#)
        XCTAssertEqual(old.launchId, "3F2504E0-4F89-11D3-9A0C-0305E82C3301")
        XCTAssertFalse(old.isRemoteMac)
        XCTAssertNil(old.remoteMacId)
        XCTAssertNil(old.remoteMacName)
        XCTAssertNil(old.remoteSessionId)
        XCTAssertEqual(old.owner, .thisDevice)
        XCTAssertEqual(old, YapLiveActivityIdentity(launchId: "3F2504E0-4F89-11D3-9A0C-0305E82C3301"))

        // Nothing at all, or fields of the wrong kind: still an activity, still local.
        XCTAssertEqual(try decodeIdentity("{}"), YapLiveActivityIdentity(launchId: ""))
        let odd = try decodeIdentity(#"{"launchId":7,"isRemoteMac":"yes","remoteMacId":12,"remoteMacName":[],"remoteSessionId":null}"#)
        XCTAssertEqual(odd, YapLiveActivityIdentity(launchId: ""))
        XCTAssertFalse(odd.isRemoteMac)

        // And an older build reading a new local activity finds the one key it knows.
        let data = try JSONEncoder().encode(YapLiveActivityIdentity(launchId: "abc"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["launchId"] as? String, "abc")
        XCTAssertEqual(object["isRemoteMac"] as? Bool, false)
        XCTAssertNil(object["remoteMacId"])
        XCTAssertNil(object["remoteMacName"])
        XCTAssertNil(object["remoteSessionId"])
    }

    func testAPairedComputersActivitySaysWhichComputerAndWhichSession() throws {
        let remote = session()
        let identity = YapLiveActivityIdentity(launchId: "launch", session: remote)
        XCTAssertTrue(identity.isRemoteMac)
        XCTAssertEqual(identity.owner, .pairedComputer)
        XCTAssertEqual(identity.remoteMacId, studioID.uuidString)
        XCTAssertEqual(identity.remoteMacUUID, studioID)
        XCTAssertEqual(identity.remoteMacName, "Mac Studio")
        XCTAssertEqual(identity.remoteDisplayName, "Mac Studio")
        XCTAssertEqual(identity.remoteSessionId, remote.id)

        let read = try JSONDecoder().decode(YapLiveActivityIdentity.self, from: try JSONEncoder().encode(identity))
        XCTAssertEqual(read, identity)
        XCTAssertTrue(YapLiveActivityCoexistence.shows(read, session: remote))
        // Another session on the same computer is another activity.
        XCTAssertFalse(YapLiveActivityCoexistence.shows(read, session: session(startedAt: 1_766_209_999)))

        // A computer that gave no name still has a word to go by, and it is not a product's.
        let unnamed = YapLiveActivityIdentity(launchId: "l", isRemoteMac: true, remoteMacId: studioID.uuidString, remoteMacName: "  ")
        XCTAssertNil(unnamed.remoteMacName)
        XCTAssertEqual(unnamed.remoteDisplayName, "Computer")
        XCTAssertEqual(forbiddenWords(in: YapLiveActivityIdentity.fallbackComputerName), [])

        // This iPhone's own activity names no computer, whatever it is handed.
        let local = YapLiveActivityIdentity(launchId: "l", isRemoteMac: false, remoteMacId: "x", remoteMacName: "Mac Studio", remoteSessionId: "s")
        XCTAssertEqual(local, YapLiveActivityIdentity(launchId: "l"))
        XCTAssertFalse(YapLiveActivityCoexistence.shows(local, session: remote))

        // A very long name is held to what ActivityKit's 4 KB has room for.
        let long = YapLiveActivityIdentity(launchId: "l", isRemoteMac: true, remoteMacName: String(repeating: "Studio ", count: 80))
        XCTAssertLessThanOrEqual(try XCTUnwrap(long.remoteMacName).utf8.count, YapLiveActivityPayload.maximumNameBytes)
    }

    func testTheActivityAttributesCarryTheFourRemoteFieldsWithDefaults() throws {
        let shared = code(try source("Shared/YapLiveActivityAttributes.swift"))
        let attributes = block(in: shared, from: "struct YapLiveActivityAttributes: ActivityAttributes {")
        for field in [
            "var launchId: String",
            "var isRemoteMac: Bool = false",
            "var remoteMacId: String? = nil",
            "var remoteMacName: String? = nil",
            "var remoteSessionId: String? = nil"
        ] {
            XCTAssertTrue(attributes.contains(field), field)
        }
        // Read and written as the identity that is tested above, and in no other way.
        XCTAssertTrue(attributes.contains("init(from decoder: Decoder) throws {\n        self.init(try YapLiveActivityIdentity(from: decoder))"))
        XCTAssertTrue(attributes.contains("func encode(to encoder: Encoder) throws {\n        try identity.encode(to: encoder)"))
        // The content state is the one this iPhone's own sessions use.
        XCTAssertTrue(attributes.contains("typealias ContentState = YapLiveActivityContent"))
    }

    // MARK: - Two Activities at Once

    func testNeitherManagerEverEndsTheOthersActivity() {
        let localOld = YapLiveActivityIdentity(launchId: "old")
        let localNew = YapLiveActivityIdentity(launchId: "new")
        let remote = YapLiveActivityIdentity(launchId: "new", session: session())
        let remoteOther = YapLiveActivityIdentity(launchId: "new", session: session(bookID, mode: .ambient, name: "MacBook Pro"))
        let all: [(id: String, identity: YapLiveActivityIdentity)] = [
            ("local-old", localOld), ("local-new", localNew), ("remote", remote), ("remote-other", remoteOther)
        ]

        // This iPhone started a session: its own leftover goes, both computers' stay.
        XCTAssertEqual(
            YapLiveActivityCoexistence.activitiesToEnd(by: .thisDevice, keeping: "local-new", among: all),
            ["local-old"]
        )
        // This iPhone's session ended altogether: still only its own.
        XCTAssertEqual(
            YapLiveActivityCoexistence.activitiesToEnd(by: .thisDevice, keeping: nil, among: all),
            ["local-old", "local-new"]
        )
        // A computer's session took over from another's: this iPhone's are not touched.
        XCTAssertEqual(
            YapLiveActivityCoexistence.activitiesToEnd(by: .pairedComputer, keeping: "remote", among: all),
            ["remote-other"]
        )
        XCTAssertEqual(
            YapLiveActivityCoexistence.activitiesToEnd(by: .pairedComputer, keeping: nil, among: all),
            ["remote", "remote-other"]
        )
        // With only a computer's activity up, a local stop ends nothing.
        XCTAssertEqual(
            YapLiveActivityCoexistence.activitiesToEnd(by: .thisDevice, keeping: nil, among: [("remote", remote)]),
            [String]()
        )
    }

    func testTheManagersLookOnlyAtTheirOwnActivities() throws {
        let local = code(try source("Yap/Services/YapLiveActivityManager.swift"))
        let endOthers = block(in: local, from: "private func endOthers(keeping kept: Activity<YapLiveActivityAttributes>?) async {")
        XCTAssertTrue(endOthers.contains("by: .thisDevice,"))
        XCTAssertFalse(local.contains("for other in Activity<YapLiveActivityAttributes>.activities where other.id != kept?.id"))

        let service = code(try source("Yap/Services/YapRemoteMacSessionService.swift"))
        let remote = block(in: service, from: "final class YapRemoteMacLiveActivityManager {")
        XCTAssertTrue(remote.contains("Activity<YapLiveActivityAttributes>.activities.filter(\\.attributes.isRemoteMac)"))
        XCTAssertTrue(remote.contains("by: .pairedComputer,"))
        XCTAssertFalse(remote.contains("by: .thisDevice"))

        // A button pressed with no app model left clears this iPhone's activity only.
        let shared = code(try source("Shared/YapLiveActivityAttributes.swift"))
        let perform = block(in: shared, from: "func perform(_ action: YapLiveActivityAction) async {")
        XCTAssertTrue(perform.contains("for activity in Activity<YapLiveActivityAttributes>.activities where !activity.attributes.isRemoteMac {"))
    }

    func testAComputersActivityIsStartedUpdatedAndEndedByItself() {
        let meeting = session()
        let on = YapRemoteLiveMirrorPreference()

        // Nothing running, nothing shown.
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [], preference: on, shownSessionID: nil, activitiesAllowed: true),
            .none
        )
        // A session appears: started. Whether this iPhone has an activity of its own is
        // not asked, and there is no way to say it here.
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [meeting], preference: on, shownSessionID: nil, activitiesAllowed: true),
            .start(meeting)
        )
        // Its activity is up: kept up to date.
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [meeting], preference: on, shownSessionID: meeting.id, activitiesAllowed: true),
            .update(meeting)
        )
        // The computer stopped.
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [], preference: on, shownSessionID: meeting.id, activitiesAllowed: true),
            .end
        )
        // It started another: a new activity for the new session.
        let next = session(startedAt: 1_766_209_000)
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [next], preference: on, shownSessionID: meeting.id, activitiesAllowed: true),
            .start(next)
        )
        // Live Activities switched off for Yap in Settings.
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [meeting], preference: on, shownSessionID: nil, activitiesAllowed: false),
            .none
        )
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [meeting], preference: on, shownSessionID: meeting.id, activitiesAllowed: false),
            .end
        )

        // Two computers: the meeting is the one shown, the Ambient session is on its card.
        let ambient = session(bookID, mode: .ambient, name: "MacBook Pro")
        XCTAssertEqual(YapRemoteMacActivityPolicy.candidate(in: [ambient, meeting], preference: on), meeting)
        XCTAssertEqual(YapRemoteMacActivityPolicy.featured(in: [ambient, meeting]), meeting)
        XCTAssertEqual(YapRemoteMacActivityPolicy.featured(in: [ambient]), ambient)
        XCTAssertNil(YapRemoteMacActivityPolicy.featured(in: []))
    }

    // MARK: - Sent Away for One Session

    func testADismissedSessionStaysAwayUntilTheComputerStartsAnother() {
        let meeting = session()
        var preference = YapRemoteLiveMirrorPreference()
        XCTAssertEqual(YapRemoteMacMirrorState.resolve(session: meeting, preference: preference, activitiesAllowed: true), .mirrored)

        // The cross on the activity, or a swipe.
        preference.dismiss(macID: studioID.uuidString, sessionStartedAt: meeting.status.startedAt)
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [meeting], preference: preference, shownSessionID: meeting.id, activitiesAllowed: true),
            .end
        )
        // The computer goes on saying the session is running: it does not come back.
        for _ in 0..<3 {
            XCTAssertFalse(preference.note(meeting.status, macID: studioID.uuidString))
            XCTAssertEqual(
                YapRemoteMacActivityPolicy.step(sessions: [meeting], preference: preference, shownSessionID: nil, activitiesAllowed: true),
                .none
            )
        }
        let dismissed = YapRemoteMacMirrorState.resolve(session: meeting, preference: preference, activitiesAllowed: true)
        XCTAssertEqual(dismissed, .dismissed)
        XCTAssertTrue(dismissed.offersShow)
        // The card is still there: only the activity was sent away.
        XCTAssertEqual(YapRemoteMacActivityPolicy.featured(in: [meeting]), meeting)

        // Another computer's session is not affected by it.
        let other = session(bookID, mode: .ambient, name: "MacBook Pro")
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [meeting, other], preference: preference, shownSessionID: nil, activitiesAllowed: true),
            .start(other)
        )

        // A new session on the same computer is shown again.
        let next = session(startedAt: 1_766_209_000)
        XCTAssertTrue(preference.note(next.status, macID: studioID.uuidString))
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [next], preference: preference, shownSessionID: nil, activitiesAllowed: true),
            .start(next)
        )
    }

    func testShowLiveActivityOnTheCardBringsADismissedSessionBack() {
        let (store, defaults, cleanUp) = makeStore()
        defer { cleanUp() }
        let meeting = session()

        XCTAssertTrue(store.loadRemoteLiveMirrorPreference(defaults: defaults).isEnabled)
        store.dismissRemoteMacLiveActivity(macID: studioID, sessionStartedAt: meeting.status.startedAt, defaults: defaults)
        var stored = store.loadRemoteLiveMirrorPreference(defaults: defaults)
        XCTAssertEqual(YapRemoteMacMirrorState.resolve(session: meeting, preference: stored, activitiesAllowed: true), .dismissed)
        XCTAssertNil(YapRemoteMacActivityPolicy.candidate(in: [meeting], preference: stored))

        // The user taps "Show Live Activity".
        store.restoreRemoteMacLiveActivity(macID: studioID, defaults: defaults)
        stored = store.loadRemoteLiveMirrorPreference(defaults: defaults)
        XCTAssertEqual(YapRemoteMacMirrorState.resolve(session: meeting, preference: stored, activitiesAllowed: true), .mirrored)
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [meeting], preference: stored, shownSessionID: nil, activitiesAllowed: true),
            .start(meeting)
        )
        // Tapped again with nothing dismissed: nothing changes.
        var again = stored
        XCTAssertFalse(again.restore(macID: studioID.uuidString))
        XCTAssertEqual(again, stored)
    }

    func testTheSwitchInSettingsTakesEveryComputersActivityAway() {
        let (store, defaults, cleanUp) = makeStore()
        defer { cleanUp() }
        let meeting = session()

        store.setRemoteMacLiveActivityEnabled(false, defaults: defaults)
        let off = store.loadRemoteLiveMirrorPreference(defaults: defaults)
        XCTAssertFalse(off.isEnabled)
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [meeting], preference: off, shownSessionID: meeting.id, activitiesAllowed: true),
            .end
        )
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [meeting], preference: off, shownSessionID: nil, activitiesAllowed: true),
            .none
        )
        let state = YapRemoteMacMirrorState.resolve(session: meeting, preference: off, activitiesAllowed: true)
        XCTAssertEqual(state, .off)
        XCTAssertFalse(state.offersShow, "the switch is in Settings, not on the card")
        XCTAssertEqual(YapRemoteMacMirrorState.resolve(session: meeting, preference: off, activitiesAllowed: false), .unavailable)

        // Back on: shown, and nothing that was dismissed before stays dismissed.
        store.dismissRemoteMacLiveActivity(macID: studioID, sessionStartedAt: meeting.status.startedAt, defaults: defaults)
        store.setRemoteMacLiveActivityEnabled(true, defaults: defaults)
        let on = store.loadRemoteLiveMirrorPreference(defaults: defaults)
        XCTAssertEqual(
            YapRemoteMacActivityPolicy.step(sessions: [meeting], preference: on, shownSessionID: nil, activitiesAllowed: true),
            .start(meeting)
        )
    }

    // MARK: - Privacy Lock on a Computer's Activity

    private let secretWords = ["ship", "keyboard", "Friday", "Raj", "build"]

    private func assertNoWords(_ content: YapLiveActivityContent, file: StaticString = #filePath, line: UInt = #line) throws {
        let encoded = String(decoding: try JSONEncoder().encode(content), as: UTF8.self)
        for word in secretWords {
            XCTAssertFalse(encoded.localizedCaseInsensitiveContains(word), word, file: file, line: line)
        }
    }

    func testALockedComputersActivityCarriesNothingThatWasSaid() throws {
        let spoken = status()
        XCTAssertEqual(spoken.recentLine, "Let's ship the keyboard on Friday.")

        // The live line.
        let locked = try XCTUnwrap(YapLiveActivityContent.remoteMac(spoken, privacyLocked: true))
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.latestSnippet, YapLiveActivityLine.privacyLockText)
        XCTAssertNil(locked.latestSpeaker)
        XCTAssertEqual(locked.bodyText, YapLiveActivityLine.privacyLockText)
        XCTAssertEqual(locked.bookmarkCount, 0, "how much was marked is not for the Lock Screen either")
        XCTAssertNil(locked.shownBookmarkCount)
        XCTAssertEqual(locked.catchUpBullets, [])
        try assertNoWords(locked)
        // What it is and how long it has run are not words: they stay.
        XCTAssertEqual(locked.mode, .meeting)
        XCTAssertEqual(locked.startedAt, Date(timeIntervalSince1970: 1_766_200_000))

        // Catch-Up.
        let lockedCatchUp = try XCTUnwrap(YapLiveActivityContent.remoteMac(spoken, privacyLocked: true, showsCatchUp: true))
        XCTAssertTrue(lockedCatchUp.showingCatchUp)
        XCTAssertEqual(lockedCatchUp.catchUpBullets, [YapLiveActivityLine.privacyLockText])
        XCTAssertFalse(lockedCatchUp.showsCatchUpBullets)
        XCTAssertEqual(lockedCatchUp.catchUpNotice, YapLiveActivityLine.privacyLockText)
        try assertNoWords(lockedCatchUp)

        // A status that was already redacted on the way in, with the lock since switched
        // off: its words do not come back.
        let redacted = try XCTUnwrap(YapLiveActivityContent.remoteMac(spoken.redacted(), privacyLocked: false, showsCatchUp: true))
        XCTAssertTrue(redacted.isPrivacyLocked)
        try assertNoWords(redacted)

        // The computer's own vault is locked: the same.
        let vault = try XCTUnwrap(YapLiveActivityContent.remoteMac(status(vaultLocked: true), privacyLocked: false))
        XCTAssertTrue(vault.isPrivacyLocked)
        try assertNoWords(vault)
    }

    func testAnUnlockedComputersActivityShowsItsLineItsMarksAndItsCatchUp() throws {
        let content = try XCTUnwrap(YapLiveActivityContent.remoteMac(status(), privacyLocked: false))
        XCTAssertFalse(content.isPrivacyLocked)
        XCTAssertEqual(content.latestSnippet, "Let's ship the keyboard on Friday.")
        XCTAssertEqual(content.shownBookmarkCount, 3)
        XCTAssertFalse(content.showingCatchUp)
        XCTAssertTrue(content.isListening)
        XCTAssertTrue(content.showsLiveDot)
        XCTAssertNil(content.frozenElapsedText)

        let catchUp = try XCTUnwrap(YapLiveActivityContent.remoteMac(status(), privacyLocked: false, showsCatchUp: true))
        XCTAssertTrue(catchUp.showsCatchUpBullets)
        XCTAssertEqual(catchUp.catchUpBullets, ["Ship on Friday", "Raj owns the build"])
        XCTAssertEqual(catchUp.catchUpWindowMinutes, 5)

        // Nothing heard yet: one line saying so, not an empty space.
        let quiet = try XCTUnwrap(YapLiveActivityContent.remoteMac(
            status(mode: .ambient, bullets: []), privacyLocked: false, showsCatchUp: true, catchUpWindow: .tenMinutes
        ))
        XCTAssertEqual(quiet.mode, .ambient)
        XCTAssertEqual(quiet.catchUpNotice, YapLiveActivityCatchUp.emptyText(windowMinutes: 5))

        // Paused: the clock stands where the computer reported it.
        let paused = try XCTUnwrap(YapLiveActivityContent.remoteMac(status(isPaused: true), privacyLocked: false))
        XCTAssertTrue(paused.isPaused)
        XCTAssertTrue(paused.pausedByUser)
        XCTAssertFalse(paused.showsLiveDot)
        XCTAssertEqual(paused.frozenElapsed, 300)
        XCTAssertEqual(paused.titleText, "Meeting Paused")

        // Idle is nothing to show.
        XCTAssertNil(YapLiveActivityContent.remoteMac(status(mode: .idle, startedAt: nil), privacyLocked: false))

        // Whatever the computer says, the state fits ActivityKit.
        let long = status(line: String(repeating: "word ", count: 2_000), bullets: Array(repeating: String(repeating: "\"", count: 900), count: 9))
        let fitted = try XCTUnwrap(YapLiveActivityContent.remoteMac(long, privacyLocked: false, showsCatchUp: true))
        XCTAssertLessThanOrEqual(YapLiveActivityPayload.encodedSize(fitted), YapLiveActivityPayload.maximumBytes)
        XCTAssertLessThanOrEqual(fitted.catchUpBullets.count, YapLiveActivityCatchUp.maximumBullets)
    }

    func testTheCardOnTheAmbientTabHidesTheLineUnderPrivacyLock() {
        let meeting = session()
        XCTAssertEqual(meeting.previewLine(privacyLocked: false), "Let's ship the keyboard on Friday.")
        XCTAssertNil(meeting.previewLine(privacyLocked: true))
        var redacted = meeting
        redacted.status = meeting.status.redacted()
        XCTAssertNil(redacted.previewLine(privacyLocked: false))

        XCTAssertEqual(meeting.title, "Mac Studio · Recording Meeting")
        XCTAssertEqual(session(mode: .ambient).activityLabel, "Ambient Listening")
        // The clock runs from when the computer said the session began.
        XCTAssertEqual(meeting.elapsed(at: Date(timeIntervalSince1970: 1_766_200_090)), 90)
        var paused = meeting
        paused.status.isPaused = true
        XCTAssertEqual(paused.activityLabel, "Meeting Paused")
        XCTAssertEqual(paused.elapsed(at: Date(timeIntervalSince1970: 1_766_209_999)), 300, "it stands still while paused")
    }

    func testAPausedSessionsClockStandsWhereThePauseWasFirstSeen() throws {
        var clock = YapRemoteMacPauseClock()
        func answered(paused: Bool, at updatedAt: Double, startedAt: Double = 1_766_200_000) -> YapRemoteMacSession {
            var answer = session(startedAt: startedAt)
            answer.status.isPaused = paused
            answer.status.updatedAt = updatedAt
            return answer
        }
        let start = 1_766_200_000.0

        // Running: every answer is taken as it comes.
        XCTAssertEqual(clock.settle([answered(paused: false, at: start + 60)]).first?.status.updatedAt, start + 60)

        // Paused at 1:30. The computer goes on answering every two seconds, and each
        // answer has a later `updatedAt`: the clock stays at 1:30.
        var shown = clock.settle([answered(paused: true, at: start + 90)])
        XCTAssertEqual(shown.first?.elapsed(at: Date(timeIntervalSince1970: start + 500)), 90)
        for later in [92.0, 94, 180, 400] {
            shown = clock.settle([answered(paused: true, at: start + later)])
            XCTAssertEqual(shown.first?.status.updatedAt, start + 90)
            XCTAssertEqual(shown.first?.elapsed(at: Date(timeIntervalSince1970: start + later)), 90)
            let content = try XCTUnwrap(YapLiveActivityContent.remoteMac(try XCTUnwrap(shown.first).status, privacyLocked: false))
            XCTAssertEqual(content.frozenElapsed, 90)
        }
        // Nothing changes between those answers, so nothing is redrawn for them.
        XCTAssertEqual(clock.settle([answered(paused: true, at: start + 402)]), shown)

        // Resumed: the clock runs again, and a second pause is held where it is seen.
        XCTAssertEqual(clock.settle([answered(paused: false, at: start + 410)]).first?.status.updatedAt, start + 410)
        XCTAssertEqual(clock.settle([answered(paused: true, at: start + 600)]).first?.status.updatedAt, start + 600)
        XCTAssertEqual(clock.settle([answered(paused: true, at: start + 700)]).first?.status.updatedAt, start + 600)

        // Another session, on this computer or another, has a pause of its own.
        let next = answered(paused: true, at: start + 9_100, startedAt: start + 9_000)
        XCTAssertEqual(clock.settle([next]).first?.status.updatedAt, start + 9_100)
        // The session that is over is forgotten: a pause there is not carried into this one.
        XCTAssertEqual(clock.settle([]), [])
        XCTAssertEqual(clock.settle([answered(paused: true, at: start + 800)]).first?.status.updatedAt, start + 800)
    }

    func testAnAnswerThatShowsNothingNewIsNotAChange() {
        var first = session()
        first.status.updatedAt = 1_766_200_100
        var second = first
        second.status.updatedAt = 1_766_200_102
        // Running: only the computer's clock moved, and nothing drawn depends on it.
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.showsSame(as: second))

        // Anything that is drawn is a change.
        var line = second
        line.status.recentLine = "Something new was said."
        XCTAssertFalse(first.showsSame(as: line))
        var marked = second
        marked.status.markCount += 1
        XCTAssertFalse(first.showsSame(as: marked))
        var stale = second
        stale.isStale = true
        XCTAssertFalse(first.showsSame(as: stale))
        XCTAssertFalse(first.showsSame(as: session(startedAt: 1_766_209_000)))

        // Paused, the stamp is where the clock stands.
        var paused = first
        paused.status.isPaused = true
        var pausedLater = paused
        pausedLater.status.updatedAt = 1_766_200_150
        XCTAssertFalse(paused.showsSame(as: pausedLater))
        XCTAssertFalse(first.showsSame(as: paused))
    }

    // MARK: - Buttons Go to That Computer

    func testEachButtonIsOneActionOnTheComputer() {
        typealias Button = YapRemoteMacActivityButton
        XCTAssertEqual(Button.startMeeting.action, .startMeeting)
        XCTAssertEqual(Button.markMoment.action, .markMoment)
        XCTAssertEqual(Button.catchUp.action, .catchUp)
        XCTAssertEqual(Button.pause.action, .togglePause)
        XCTAssertEqual(Button.resume.action, .togglePause)
        XCTAssertEqual(Button.stop.action, .stopSession)
        // These two only change what this iPhone shows.
        XCTAssertNil(Button.liveLine.action)
        XCTAssertNil(Button.dismiss.action)
        // Every action the computer takes has a button, but for the one that starts a session
        // where there is none: a card and an activity are only there for a session. That
        // one is the Ambient deck's Listen key.
        XCTAssertEqual(
            Set(Button.allCases.compactMap(\.action)), Set(YapRemoteMacActionKind.allCases).subtracting([.startAmbient])
        )
        XCTAssertEqual(YapPairedMacState.standby.listenAction, .startAmbient)

        XCTAssertEqual(Button.row(for: .ambient, isPaused: false, showingCatchUp: false), [.catchUp, .startMeeting, .markMoment, .stop])
        XCTAssertEqual(Button.row(for: .meeting, isPaused: false, showingCatchUp: false), [.pause, .catchUp, .markMoment, .stop])
        XCTAssertEqual(Button.row(for: .meeting, isPaused: true, showingCatchUp: true), [.resume, .liveLine, .markMoment, .stop])
        XCTAssertEqual(Button.row(for: .idle, isPaused: false, showingCatchUp: false), [])

        // The same row from an activity's state, and the same one this iPhone's own
        // session of that kind shows.
        let meeting = YapLiveActivityContent.remoteMac(status(), privacyLocked: false)!
        XCTAssertEqual(Button.row(for: meeting), [.pause, .catchUp, .markMoment, .stop])
        XCTAssertEqual(Button.row(for: meeting).map(\.title), meeting.actions.map(\.buttonTitle))
        let ambient = YapLiveActivityContent.remoteMac(status(mode: .ambient), privacyLocked: false)!
        XCTAssertEqual(Button.row(for: ambient).map(\.title), ambient.actions.map(\.buttonTitle))

        for button in Button.allCases {
            XCTAssertFalse(button.title.isEmpty)
            XCTAssertFalse(button.symbolName.isEmpty)
            XCTAssertEqual(Button(rawValue: button.rawValue), button)
            // What VoiceOver says uses the computer's own name and no product's.
            XCTAssertEqual(forbiddenWords(in: button.accessibilityLabel(computerName: "Den")), [], button.rawValue)
        }
    }

    func testTheRemoteIntentStaysClosedAndReadsPrivacyLockFromTheStore() throws {
        let shared = code(try source("Shared/YapLiveActivityAttributes.swift"))
        let intent = block(in: shared, from: "struct YapRemoteSessionControlIntent: LiveActivityIntent {")
        XCTAssertTrue(intent.contains("static let openAppWhenRun: Bool = false"))
        XCTAssertTrue(intent.contains("static let isDiscoverable: Bool = false"))
        XCTAssertTrue(intent.contains("YapLiveActivityActionCenter.shared.performRemote(button, computerID: computer, sessionID: session)"))
        // One intent, told which button, which computer and which session.
        for parameter in ["var control: String", "var computer: String", "var session: String"] {
            XCTAssertTrue(intent.contains(parameter), parameter)
        }

        // Pause on a session that is already paused is not sent: the computer has one
        // action for both, and it would resume it.
        let perform = block(in: code(try source("Yap/Services/YapRemoteMacSessionService.swift")), from: "func perform(_ button: YapRemoteMacActivityButton, macID: UUID, sessionID: String) async {")
        XCTAssertTrue(perform.contains("known.status.isPaused == wantsPaused"))

        // The app carries it to that computer, with Privacy Lock as the store has it then.
        let service = code(try source("Yap/Services/YapRemoteMacSessionService.swift"))
        let send = block(in: service, from: "private func sendAction(")
        XCTAssertTrue(send.contains("try await api.sendRemoteAction("))
        XCTAssertTrue(send.contains("privacyLocked: store.loadPrivacyLockEnabled()"))
        // A button drawn for a session that is over is not sent to the next one.
        XCTAssertTrue(send.contains("known.id != sessionID"))
        let catchUp = block(in: service, from: "func catchUp(from macID: UUID, window: YapCatchUpWindow, isQuick: Bool = false) async -> YapCatchUpSummary? {")
        XCTAssertTrue(catchUp.contains("try await api.fetchRemoteStatus("))
        XCTAssertTrue(catchUp.contains("privacyLocked: store.loadPrivacyLockEnabled()"))
        XCTAssertTrue(service.contains("YapRemoteMacSessionPoller(api: api, privacyLocked: { store.loadPrivacyLockEnabled() })"))
        let state = block(in: service, from: "private func state(for session: YapRemoteMacSession) -> YapLiveActivityContent? {")
        XCTAssertTrue(state.contains("let locked = store.loadPrivacyLockEnabled()"))
        XCTAssertTrue(state.contains("YapLiveActivityContent.remoteMac("))

        // The widget draws the computer's activity apart from this iPhone's, with that
        // computer's symbol on it (and its name, on the Lock Screen), and its buttons are
        // that intent.
        let widget = code(try source("YapLiveActivity/YapLiveActivityWidget.swift"))
        XCTAssertTrue(widget.contains("if context.attributes.isRemoteMac {\n                    YapRemoteLockScreenView("))
        XCTAssertTrue(widget.contains("remote?.resolvedRemoteIconSymbolName(current: state.remoteIconSymbolName)"))
        XCTAssertTrue(widget.contains("YapRemoteBadge(symbolName: remoteSymbol, name: remote.remoteDisplayName, showsName: false)"))
        XCTAssertTrue(widget.contains("name: identity.remoteDisplayName"))
        let button = block(in: widget, from: "private struct YapRemoteButton<Label: View>: View {")
        XCTAssertTrue(button.contains("intent: YapRemoteSessionControlIntent("))
        XCTAssertTrue(button.contains("computer: identity.remoteMacId ?? \"\","))
        XCTAssertTrue(button.contains("session: identity.remoteSessionId ?? \"\""))
    }

    // MARK: - No Platform Trademarks in What Is Exported (ITMS-90626)

    func testTheForbiddenWordCheckKnowsEveryWordOnTheList() {
        XCTAssertEqual(forbiddenWords(in: "Runs on your Mac and your iPhone"), ["Mac", "iPhone"])
        XCTAssertEqual(forbiddenWords(in: "On the home screen, in standby, from icloud"), ["Home Screen", "StandBy", "iCloud"])
        XCTAssertEqual(forbiddenWords(in: "siri, the dynamic island, the lock screen"), ["Siri", "Dynamic Island", "Lock Screen"])
        XCTAssertEqual(forbiddenWords(in: "An Apple a day from Control Center on iPad with the Action Button and a Watch"),
                       ["iPad", "Apple", "Control Center", "Action Button", "Watch"])
        // Not names: a machine, a stopwatch, a paired computer.
        XCTAssertEqual(forbiddenWords(in: "A machine with a stopwatch beside your paired computer"), [])
    }

    /// What App Intents and WidgetKit export about a declaration: the literals on its
    /// title, description, parameters, summaries, display names and display representations.
    private func exportedLiterals(in block: String) -> [String] {
        let markers = [
            "static let title", "static let description", "IntentDescription(", "categoryName:", "@Parameter(",
            "Summary(", "typeDisplayRepresentation", "DisplayRepresentation", ".displayName(", ".description(",
            ".configurationDisplayName(", "shortTitle:", "phrases:", "Label("
        ]
        var literals: [String] = []
        let lines = block.components(separatedBy: .newlines)
        for (index, line) in lines.enumerated() where markers.contains(where: line.contains) {
            // A description is often on the line after its opening bracket.
            literals += stringLiterals(in: line)
            if stringLiterals(in: line).isEmpty, index + 1 < lines.count {
                literals += stringLiterals(in: lines[index + 1])
            }
        }
        return literals
    }

    func testNothingExportedNamesAProductOrFeatureOfThePlatform() throws {
        // Every file that declares an intent, an enum for one, a control or a widget.
        var files = [
            "Shared/YapLiveActivityAttributes.swift",
            "Shared/YapCameraCaptureIntent.swift",
            "Yap/Intents/YapActionButtonIntents.swift",
            "YapLiveActivity/YapLiveActivityWidget.swift",
            "YapLiveActivity/YapAmbientControl.swift",
            "YapLiveActivity/YapCameraControl.swift",
            "YapLiveActivity/YapDictateControl.swift",
            "YapLiveActivity/YapGhostControl.swift",
            "YapLiveActivity/YapMeetingControl.swift"
        ]
        let widgets = try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent("YapLiveActivity/Widgets").path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
        XCTAssertEqual(widgets.count, 10)
        files += widgets.map { "YapLiveActivity/Widgets/\($0)" }

        var checked = 0
        for file in files {
            let literals = exportedLiterals(in: code(try source(file)))
            for literal in literals {
                XCTAssertEqual(forbiddenWords(in: literal), [], "\(file): \"\(literal)\"")
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 60, "the check found next to nothing to check")

        // The new intent, whole: every literal in it.
        let shared = code(try source("Shared/YapLiveActivityAttributes.swift"))
        let remote = block(in: shared, from: "struct YapRemoteSessionControlIntent: LiveActivityIntent {")
        let said = stringLiterals(in: remote)
        XCTAssertEqual(said, [
            "Control Paired Computer Session",
            "Sends a control to the session Yap is running on your paired computer, or hides its Live Activity.",
            "Control", "Computer", "Session"
        ])
        for literal in said {
            XCTAssertEqual(forbiddenWords(in: literal), [], literal)
        }
        // Its name is exported too.
        XCTAssertEqual(forbiddenWords(in: "YapRemoteSessionControlIntent".replacingOccurrences(of: "Yap", with: "Yap ")), [])

        // What the computer's activity says in its own words: the name on it is the
        // user's, read at runtime, and nothing typed here is a product's.
        let widget = code(try source("YapLiveActivity/YapLiveActivityWidget.swift"))
        let start = try XCTUnwrap(widget.range(of: "private struct YapRemoteGlyph: View {"))
        let end = try XCTUnwrap(widget.range(of: "private struct YapLiveGlyph: View {"))
        let remoteViews = String(widget[start.lowerBound..<end.lowerBound])
        XCTAssertFalse(stringLiterals(in: remoteViews).isEmpty)
        for literal in stringLiterals(in: remoteViews) {
            XCTAssertEqual(forbiddenWords(in: literal), [], literal)
        }
        // And the words the buttons and the badge are given from YapCore.
        for button in YapRemoteMacActivityButton.allCases {
            XCTAssertEqual(forbiddenWords(in: button.title), [], button.rawValue)
        }
    }

    // MARK: - Quick Catch-Up Falls Back to the Computer

    func testQuickCatchUpAsksTheComputerOnlyWhenThisIPhoneIsNotListening() {
        let meeting = session()
        let ambient = session(bookID, mode: .ambient, name: "MacBook Pro")

        // Listening or recording here: this iPhone's own timeline, whatever the computers do.
        XCTAssertEqual(YapCatchUpSource.resolve(isListeningHere: true, isRecordingMeetingHere: false, remoteSessions: [meeting]), .thisDevice)
        XCTAssertEqual(YapCatchUpSource.resolve(isListeningHere: false, isRecordingMeetingHere: true, remoteSessions: [meeting]), .thisDevice)
        // Not listening, and no computer is either.
        XCTAssertEqual(YapCatchUpSource.resolve(isListeningHere: false, isRecordingMeetingHere: false, remoteSessions: []), .thisDevice)
        // Not listening, and a computer is: that computer.
        XCTAssertEqual(
            YapCatchUpSource.resolve(isListeningHere: false, isRecordingMeetingHere: false, remoteSessions: [meeting]),
            .pairedComputer(studioID)
        )
        // Two of them: the one recording a meeting.
        XCTAssertEqual(
            YapCatchUpSource.resolve(isListeningHere: false, isRecordingMeetingHere: false, remoteSessions: [ambient, meeting]),
            .pairedComputer(studioID)
        )
    }

    func testCatchUpFromAComputerIsLockedWithPrivacyLock() {
        let now = Date(timeIntervalSince1970: 1_766_200_400)
        let open = YapCatchUpSummary.fromPairedComputer(
            status(), computerName: "Mac Studio", window: .fiveMinutes, privacyLocked: false, now: now
        )
        XCTAssertEqual(open.bullets, ["Ship on Friday", "Raj owns the build"])
        XCTAssertEqual(open.headline, "Meeting on Mac Studio")
        XCTAssertEqual(open.engineDescription, "From Mac Studio")
        XCTAssertFalse(open.isPrivacyLocked)
        XCTAssertFalse(open.isEmpty)
        XCTAssertTrue(open.shareableText.contains("Ship on Friday"))

        let locked = YapCatchUpSummary.fromPairedComputer(
            status(), computerName: "Mac Studio", window: .fiveMinutes, privacyLocked: true, now: now
        )
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.bullets, [])
        XCTAssertFalse(locked.shareableText.contains("Friday"))

        // The computer's own vault is locked: it sent nothing, and nothing is shown.
        let vault = YapCatchUpSummary.fromPairedComputer(
            status(vaultLocked: true), computerName: "Mac Studio", window: .fiveMinutes, privacyLocked: false, now: now
        )
        XCTAssertTrue(vault.isPrivacyLocked)

        // While it is being asked: no words that were said, locked or not.
        let waiting = YapCatchUpSummary.waitingForPairedComputer(computerName: "Mac Studio", window: .tenMinutes, privacyLocked: false, now: now)
        XCTAssertEqual(waiting.headline, "Asking Mac Studio…")
        XCTAssertFalse(waiting.isEmpty)
        XCTAssertTrue(YapCatchUpSummary.waitingForPairedComputer(computerName: "Mac Studio", window: .tenMinutes, privacyLocked: true, now: now).isPrivacyLocked)
    }

    func testTheModelAsksTheComputerAndKeepsItsOwnSummaryWhenItCannot() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        let refresh = block(in: model, from: "func refreshCatchUp(keepsShown: Bool = false) {")
        // The computer is only asked while the sheet is up: this runs for every turn.
        XCTAssertTrue(refresh.contains("let source = isShowingCatchUpSheet ? catchUpSource : .thisDevice"))
        XCTAssertTrue(refresh.contains("if case .pairedComputer(let macID) = source {\n            refreshCatchUpFromMac(macID)\n            return"))
        let whose = block(in: model, from: "var catchUpSource: YapCatchUpSource {")
        XCTAssertTrue(whose.contains("isListeningHere: isAmbientListening,"))
        XCTAssertTrue(whose.contains("isRecordingMeetingHere: activeMeeting != nil,"))
        let fromMac = block(in: model, from: "private func refreshCatchUpFromMac(_ macID: UUID) {")
        // Nothing is asked for under the lock, and a computer that does not answer leaves
        // this iPhone's own summary on the sheet.
        let lockGuard = try XCTUnwrap(fromMac.range(of: "guard !locked else {"))
        let asking = try XCTUnwrap(fromMac.range(of: "await self.remoteMac.catchUp(from: macID, window: window)"))
        XCTAssertLessThan(lockGuard.lowerBound, asking.lowerBound)
        XCTAssertTrue(fromMac.contains("self.catchUpSummary = fetched ?? local"))
        // Asked for on a computer's card, it is that computer's, whoever else is listening.
        XCTAssertTrue(whose.contains("if let asked = catchUpMacOverride, remoteMac.sessions.contains(where: { $0.macID == asked }) {\n            return .pairedComputer(asked)"))
        XCTAssertTrue(model.contains("showCatchUp(fromMac: session.macID)"))

        // A Mac that was just paired is asked straight away. `@Published` announces the
        // new pairing before `sync` has it, so the observer goes by the value it is handed.
        let follow = block(in: model, from: "private func setupRemoteMacSessions() {")
        XCTAssertTrue(follow.contains(".sink { [weak self] ids in\n                self?.followRemoteMacSessions(isPaired: !ids.isEmpty)"))
        XCTAssertTrue(model.contains("if isPaired ?? sync.isPaired {\n            remoteMac.start()"))

        // The card is above the Ambient timeline and above the Meetings library, with its
        // controls.
        let tab = code(try source("Yap/Views/AmbientTabView.swift"))
        let page = block(in: tab, from: "private func timelinePage(scroller: ScrollViewProxy) -> some View {")
        let card = try XCTUnwrap(page.range(of: "YapRemoteMacSessionCard(session: remote)"))
        let scrubber = try XCTUnwrap(page.range(of: "AmbientDayScrubber("))
        XCTAssertLessThan(card.lowerBound, scrubber.lowerBound)
        XCTAssertTrue(code(try source("Yap/Views/MeetingsTabView.swift")).contains("YapRemoteMacSessionCard(session: remote)"))
        let banner = code(try source("Yap/Views/RemoteMacSessionBanner.swift"))
        let wrapped = block(in: banner, from: "struct YapRemoteMacSessionCard: View {")
        XCTAssertTrue(wrapped.contains("RemoteMacSessionBanner("))
        XCTAssertTrue(wrapped.contains("privacyLockEnabled: model.settings.privacyLockEnabled,"))
        XCTAssertTrue(wrapped.contains("onShowLiveActivity: model.canControlRemoteMac ? { model.showRemoteMacLiveActivity() } : nil"))
        XCTAssertTrue(banner.contains("YapRemoteMacActivityButton.row(for: session.status.mode, isPaused: isPaused, showingCatchUp: false)"))
        XCTAssertTrue(banner.contains("Label(\"Show Live Activity\", systemImage:"))
        XCTAssertTrue(banner.contains("Label(\"Hidden by Privacy Lock\", systemImage: \"lock.fill\")"))
    }

    // MARK: - Thin Client: When the Local Speech Model Waits

    private func ready(
        _ macID: UUID,
        streams: Bool = true,
        reachable: Bool = true,
        computeReady: Bool = true,
        busy: Bool = false,
        at checkedAt: Date
    ) -> YapThinClientMacReadiness {
        YapThinClientMacReadiness(
            macID: macID,
            isReachable: reachable,
            isComputeReady: computeReady,
            supportsStreaming: streams,
            isBusy: busy,
            checkedAt: checkedAt
        )
    }

    func testTheLocalModelOnlyWaitsWhileAStreamingMacIsReallyThere() {
        let now = Date(timeIntervalSince1970: 1_766_200_000)
        let macs = [studio()]
        let fresh = [studioID: ready(studioID, at: now.addingTimeInterval(-5))]

        // Active, reachable and advertising streams, with both switches on: skip.
        let plan = YapThinClientPlan.make(preference: YapComputePreference(), pairedMacs: macs, readiness: fresh, now: now)
        XCTAssertEqual(plan.streamingMacID, studioID)
        XCTAssertTrue(plan.streams)
        XCTAssertTrue(plan.skipsEagerLocalModelLoad)
        XCTAssertTrue(plan.decision.loadsLocalModelLazily, "still loaded on demand if the Mac lets go")

        // "Skip Eager iPhone Model Load" off: streamed, and the model loads as before.
        var eager = YapComputePreference()
        eager.skipEagerLocalModelLoad = false
        let eagerPlan = YapThinClientPlan.make(preference: eager, pairedMacs: macs, readiness: fresh, now: now)
        XCTAssertEqual(eagerPlan.streamingMacID, studioID)
        XCTAssertFalse(eagerPlan.skipsEagerLocalModelLoad)

        // "Thin-Client Streaming" off: nothing is streamed and nothing waits, though the
        // finished recording may still be offered to the Mac in one piece.
        var noStream = YapComputePreference()
        noStream.thinClientStreamingEnabled = false
        let noStreamPlan = YapThinClientPlan.make(preference: noStream, pairedMacs: macs, readiness: fresh, now: now)
        XCTAssertNil(noStreamPlan.streamingMacID)
        XCTAssertFalse(noStreamPlan.skipsEagerLocalModelLoad)
        XCTAssertEqual(noStreamPlan.decision.execution, .streamToMac(studioID))

        // This iPhone Only.
        let local = YapThinClientPlan.make(
            preference: YapComputePreference(mode: .thisDeviceOnly), pairedMacs: macs, readiness: fresh, now: now
        )
        XCTAssertFalse(local.streams)
        XCTAssertFalse(local.skipsEagerLocalModelLoad)
        XCTAssertEqual(local.decision.reason, .thisDeviceOnly)

        // Each thing that has to be true of the Mac, missing in turn: the model is loaded.
        let lacking: [(String, YapThinClientMacReadiness)] = [
            ("does not take streams", ready(studioID, streams: false, at: now)),
            ("out of reach", ready(studioID, reachable: false, at: now)),
            ("compute off or no speech model", ready(studioID, computeReady: false, at: now)),
            ("busy with its owner's dictation", ready(studioID, busy: true, at: now)),
            ("checked too long ago", ready(studioID, at: now.addingTimeInterval(-YapComputeTiming.knownRouteLifetime - 1)))
        ]
        for (why, readiness) in lacking {
            let plan = YapThinClientPlan.make(
                preference: YapComputePreference(), pairedMacs: macs, readiness: [studioID: readiness], now: now
            )
            XCTAssertNil(plan.streamingMacID, why)
            XCTAssertFalse(plan.skipsEagerLocalModelLoad, why)
        }
        // Never checked at all, and no Mac paired.
        XCTAssertFalse(YapThinClientPlan.make(preference: YapComputePreference(), pairedMacs: macs, readiness: [:], now: now).skipsEagerLocalModelLoad)
        XCTAssertFalse(YapThinClientPlan.make(preference: YapComputePreference(), pairedMacs: [], readiness: fresh, now: now).skipsEagerLocalModelLoad)

        // A plan cannot say "skip" without a Mac to stream to.
        XCTAssertFalse(YapThinClientPlan(decision: .onDevice(.noPairedMac), streamingMacID: nil, skipsEagerLocalModelLoad: true).skipsEagerLocalModelLoad)
        XCTAssertFalse(YapThinClientPlan.onDevice(.macFailed).skipsEagerLocalModelLoad)
    }

    func testWhatAMacSaysItCanDoIsReadFromItsCapabilities() throws {
        let body = #"{"enabled":true,"macName":"Mac Studio","asrReady":true,"supportsStreaming":true,"supportsRemoteSession":true}"#
        let capabilities = try JSONDecoder().decode(YapMacComputeCapabilities.self, from: Data(body.utf8))
        XCTAssertEqual(capabilities.supportsStreaming, true)
        XCTAssertEqual(capabilities.supportsRemoteSession, true)
        XCTAssertTrue(capabilities.canStream)
        // Kept with the paired Mac, so it is known between checks.
        let kept = try JSONDecoder().decode(YapMacComputeCapabilities.self, from: try JSONEncoder().encode(capabilities))
        XCTAssertEqual(kept, capabilities)

        // A Mac from before all this says nothing about either, and is taken not to.
        let old = try JSONDecoder().decode(YapMacComputeCapabilities.self, from: Data(#"{"enabled":true,"macName":"Mac mini"}"#.utf8))
        XCTAssertNil(old.supportsStreaming)
        XCTAssertNil(old.supportsRemoteSession)
        XCTAssertFalse(old.canStream)
        XCTAssertTrue(old.isUsable)

        // From the Compute screen's check to what the policy reads.
        let now = Date()
        let endpoint = YapSyncEndpoint(host: "192.168.1.20")
        let probes: [UUID: YapMacComputeProbeResult] = [
            studioID: YapMacComputeProbeResult(macID: studioID, macName: "Mac Studio", endpoint: endpoint, capabilities: capabilities, checkedAt: now),
            bookID: YapMacComputeProbeResult(macID: bookID, macName: "MacBook Pro", endpoint: endpoint, capabilities: old, checkedAt: now)
        ]
        let book = YapPairedMac(id: bookID, macName: "MacBook Pro", token: "book-token")
        let readiness = YapThinClientPlan.readiness(probes: probes, macs: [studio(), book])
        XCTAssertEqual(readiness[studioID]?.supportsStreaming, true)
        XCTAssertEqual(readiness[studioID]?.canCompute, true)
        XCTAssertEqual(readiness[bookID]?.supportsStreaming, false)
        // A Mac that was not checked is not in it, whatever it said last week.
        XCTAssertNil(YapThinClientPlan.readiness(probes: [:], macs: [studio()])[studioID])
    }

    func testAMacsOwnIdIsKeptFromPairingAndFromSync() throws {
        let pair = try JSONDecoder().decode(
            YapSyncPairResponse.self,
            from: Data(#"{"token":"t","macName":"Mac Studio","macId":"studio-1"}"#.utf8)
        )
        XCTAssertEqual(pair.macId, "studio-1")
        XCTAssertNil(try JSONDecoder().decode(YapSyncPairResponse.self, from: Data(#"{"token":"t"}"#.utf8)).macId)

        let sync = try JSONDecoder().decode(
            YapSyncResponse.self,
            from: Data(#"{"serverTime":10,"macName":"Mac Studio","macId":"studio-1"}"#.utf8)
        )
        XCTAssertEqual(sync.macId, "studio-1")
        XCTAssertNil(try JSONDecoder().decode(YapSyncResponse.self, from: Data(#"{"serverTime":10}"#.utf8)).macId)

        var mac = YapPairedMac(id: studioID, macName: "Mac Studio")
        XCTAssertNil(mac.remoteMacId)
        XCTAssertTrue(mac.noteRemoteMacId(" studio-1 "))
        XCTAssertEqual(mac.remoteMacId, "studio-1")
        XCTAssertFalse(mac.noteRemoteMacId("studio-1"))
        XCTAssertFalse(mac.noteRemoteMacId(nil), "a Mac that stops saying so keeps the id it gave")
        XCTAssertFalse(mac.noteRemoteMacId("  "))
        XCTAssertEqual(mac.remoteMacId, "studio-1")

        let read = try JSONDecoder().decode(YapPairedMac.self, from: try JSONEncoder().encode(mac))
        XCTAssertEqual(read.remoteMacId, "studio-1")
        // A pairing saved by Build 7 has none, and still reads.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder().encode(mac)) as? [String: Any])
        object["remoteMacId"] = nil
        let older = try JSONDecoder().decode(YapPairedMac.self, from: try JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.remoteMacId)
        XCTAssertEqual(older.id, studioID)

        // The sync manager is where both are kept.
        let manager = code(try source("Yap/Services/YapSyncManager.swift"))
        XCTAssertTrue(manager.contains("mac.noteRemoteMacId(response.macId)"))
        XCTAssertTrue(manager.contains("next.updatePairedMac(id: primary.id) { $0.noteRemoteMacId(response.macId) }"))
        XCTAssertTrue(manager.contains("readiness: YapThinClientPlan.readiness(probes: computeProbes, macs: macs)"))
    }

    // MARK: - Thin Client: A Stream and Its Fallback

    /// Stands in for the Mac: counts what it is sent and fails where it is told to.
    private actor FakeMac {
        var chunks: [YapComputeStreamChunkRequest] = []
        var finishes: [YapComputeStreamFinishRequest] = []
        var cancelled: [String] = []
        /// The piece (by `seq`) that is refused, and with what.
        private let failingSeq: Int?
        private let chunkError: Error?
        private let finishError: Error?

        init(failingSeq: Int? = nil, chunkError: Error? = nil, finishError: Error? = nil) {
            self.failingSeq = failingSeq
            self.chunkError = chunkError
            self.finishError = finishError
        }

        func take(_ chunk: YapComputeStreamChunkRequest) throws -> YapComputeStreamChunkResponse {
            if let chunkError, chunk.seq == failingSeq {
                throw chunkError
            }
            chunks.append(chunk)
            return YapComputeStreamChunkResponse(
                sessionId: chunk.sessionId, seq: chunk.seq, partialText: "heard \(chunks.count)"
            )
        }

        func finish(_ request: YapComputeStreamFinishRequest) throws -> YapComputeStreamFinishResponse {
            finishes.append(request)
            if let finishError { throw finishError }
            return YapComputeStreamFinishResponse(
                sessionId: request.sessionId,
                rawText: "ship the keyboard on friday",
                polishedText: request.applyPolish ? "Ship the keyboard on Friday." : nil,
                modelUsed: "Gemma"
            )
        }

        func cancel(_ sessionId: String) {
            cancelled.append(sessionId)
        }

        var sentSamples: Int {
            chunks.reduce(0) { $0 + ($1.audio?.count ?? 0) / 2 }
        }

        nonisolated var transport: YapThinClientStream.Transport {
            YapThinClientStream.Transport(
                sendChunk: { try await self.take($0) },
                finish: { try await self.finish($0) },
                cancel: { await self.cancel($0) }
            )
        }
    }

    /// `seconds` of a tone at 16 kHz, each sample its own value so order can be checked.
    private func audio(seconds: Double) -> [Float] {
        let count = Int(seconds * 16_000)
        return (0..<count).map { Float($0 % 2_000) / 4_000 - 0.25 }
    }

    func testADictationStreamsInPiecesAndComesBackAsText() async {
        let mac = FakeMac()
        let stream = YapThinClientStream(macID: studioID, mode: .dictation, sessionId: "dictation-1", transport: mac.transport)
        let spoken = audio(seconds: 3.4)

        // As it comes off the microphone, a quarter of a second at a time.
        for start in stride(from: 0, to: spoken.count, by: 4_000) {
            await stream.append(Array(spoken[start..<min(start + 4_000, spoken.count)]))
        }
        await stream.drain()
        let sentWhileTalking = await mac.chunks.count
        XCTAssertEqual(sentWhileTalking, 3, "three whole seconds went over while the user was still talking")
        let live = await stream.liveText
        XCTAssertEqual(live, "heard 3")
        let streamed = await stream.hasStreamed
        XCTAssertTrue(streamed)

        let outcome = await stream.finish(applyPolish: true)
        guard case .text(let answer) = outcome else {
            return XCTFail("\(outcome)")
        }
        XCTAssertEqual(answer.rawText, "ship the keyboard on friday")
        XCTAssertEqual(answer.finalText, "Ship the keyboard on Friday.")

        // Every sample went over, once and in order, as PCM16.
        let chunks = await mac.chunks
        XCTAssertEqual(chunks.map(\.seq), [0, 1, 2, 3])
        XCTAssertTrue(chunks.allSatisfy { $0.sessionId == "dictation-1" && $0.mode == .dictation && $0.format == "pcm16k" })
        let sent = await mac.sentSamples
        XCTAssertEqual(sent, spoken.count)
        let finishes = await mac.finishes
        XCTAssertEqual(finishes, [YapComputeStreamFinishRequest(sessionId: "dictation-1", mode: .dictation, applyPolish: true)])
        let cancelled = await mac.cancelled
        XCTAssertEqual(cancelled, [], "a stream that finished is not cancelled")
        let state = await stream.state
        XCTAssertEqual(state, .finished)
    }

    /// A Mac that holds on to the first piece until it is told to go on, as one from before
    /// 0.1.88 does while it previews the take.
    private actor StallingMac {
        private(set) var chunks: [YapComputeStreamChunkRequest] = []
        private(set) var finishes: [YapComputeStreamFinishRequest] = []
        private var gate: CheckedContinuation<Void, Never>?
        private var isOpen = false

        func take(_ chunk: YapComputeStreamChunkRequest) async -> YapComputeStreamChunkResponse {
            chunks.append(chunk)
            if !isOpen { await withCheckedContinuation { gate = $0 } }
            return YapComputeStreamChunkResponse(sessionId: chunk.sessionId, seq: chunk.seq, partialText: "")
        }

        func open() {
            isOpen = true
            gate?.resume()
            gate = nil
        }

        func finish(_ request: YapComputeStreamFinishRequest) -> YapComputeStreamFinishResponse {
            finishes.append(request)
            return YapComputeStreamFinishResponse(
                sessionId: request.sessionId, rawText: "all of it",
                timingsMs: YapComputeTimings(asr: 40, neural: 9, polish: 120, total: 180, wait: 3))
        }

        nonisolated var transport: YapThinClientStream.Transport {
            YapThinClientStream.Transport(
                sendChunk: { await self.take($0) }, finish: { await self.finish($0) }, cancel: { _ in })
        }
    }

    func testWhatWaitsAtStopGoesOverInFewRequestsAndIsNotPreviewed() async throws {
        let mac = StallingMac()
        let stream = YapThinClientStream(
            macID: studioID, sessionId: "long-1", maxDictationSeconds: 600, transport: mac.transport)
        let spoken = audio(seconds: 61.4)
        // A minute was said while the Mac was still at the first second.
        await stream.append(Array(spoken[..<(60 * 16_000)]))
        while await mac.chunks.isEmpty { await Task.yield() }
        let rest = Array(spoken[(60 * 16_000)...])
        async let finishing = stream.finish(appending: rest, applyPolish: true, within: 7.4)
        while await stream.state != .finishing { await Task.yield() }
        await mac.open()
        guard case .text(let answer) = await finishing else { return XCTFail("no text") }
        XCTAssertEqual(answer.rawText, "all of it")

        let chunks = await mac.chunks
        XCTAssertEqual(chunks.count, 4, "the one on its way, and 60.4 seconds in three")
        XCTAssertEqual(chunks.map(\.isSpeech), [true, false, false, false], "nobody watches the words any more")
        XCTAssertEqual(chunks.map(\.seq), [0, 1, 26, 51], "each by its first number, and they only go up")
        for chunk in chunks {
            let seconds = Double(try XCTUnwrap(chunk.audio).count) / 32_000
            XCTAssertLessThan(seconds, 30)
            XCTAssertLessThan(try YapRemoteMacAPI.encodedBody(chunk).count, 2 * 1024 * 1024)
        }
        XCTAssertEqual(
            chunks.reduce(into: Data()) { $0.append($1.audio ?? Data()) }, YapComputeAudio.pcm16(spoken),
            "every sample, once and in order")

        // The Mac hears how long this iPhone still waits, less what the audio took.
        let asked = await mac.finishes.first
        let budget = try XCTUnwrap(asked?.budgetMs)
        XCTAssertLessThanOrEqual(budget, 7_400)
        XCTAssertGreaterThan(budget, 3_000)
        let report = await stream.finishReport
        XCTAssertEqual(report.queuedPieces, 61)
        XCTAssertEqual(report.queuedSeconds, 60.4, accuracy: 0.01)
        XCTAssertEqual(report.sentPieces, 3)
        XCTAssertEqual(report.mac?.wait, 3)
        XCTAssertNotNil(report.finishMs)
        for (key, value) in report.logFields {
            XCTAssertTrue(value == nil || value is Int || value is Double, "\(key) could hold a word")
        }
    }

    func testAnAmbientStreamIsNeverMerged() async {
        // Its pieces are read as they come: one that says nobody spoke would lose its words.
        let mac = FakeMac()
        let stream = YapThinClientStream(macID: studioID, mode: .ambient, transport: mac.transport)
        await stream.append(audio(seconds: 9))
        _ = await stream.finish(applyPolish: false)
        let chunks = await mac.chunks
        XCTAssertEqual(chunks.map(\.seq), [0, 1, 2, 3, 4])
        XCTAssertTrue(chunks.allSatisfy(\.isSpeech))
    }

    func testAStreamGoesByWhatTheMacSaysItHolds() async throws {
        // One that says nothing holds a minute. What would not fit is not sent, and it is not
        // the Mac's failure.
        func capabilities(_ json: String) throws -> YapMacComputeCapabilities {
            try JSONDecoder().decode(YapMacComputeCapabilities.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try capabilities(#"{"enabled":true}"#).streamDictationLimit, 60)
        XCTAssertEqual(try capabilities(#"{"enabled":true,"maxStreamDictationSeconds":600}"#).streamDictationLimit, 600)
        for odd in ["0", "-4", "\"ten\"", "null"] {
            XCTAssertEqual(
                try capabilities(#"{"enabled":true,"maxStreamDictationSeconds":\#(odd)}"#).streamDictationLimit, 60, odd)
        }

        let old = FakeMac()
        let short = YapThinClientStream(macID: studioID, sessionId: "old", transport: old.transport)
        await short.append(audio(seconds: 60))
        await short.drain()
        var failure = await short.failure
        XCTAssertNil(failure, "a minute fits")
        await short.append(audio(seconds: 1))
        failure = await short.failure
        XCTAssertEqual(failure, .tooLong)
        let taken = await old.sentSamples
        XCTAssertEqual(taken, 60 * 16_000, "no piece it would refuse")
        guard case .fallBack(let samples, .tooLong) = await short.finish() else { return XCTFail("not handed back") }
        XCTAssertEqual(samples.count, 61 * 16_000)

        // Over the limit with the very last of it.
        let edge = YapThinClientStream(macID: studioID, sessionId: "edge", transport: FakeMac().transport)
        await edge.append(audio(seconds: 59.8))
        guard case .fallBack(let kept, .tooLong) = await edge.finish(appending: audio(seconds: 0.4)) else {
            return XCTFail("sent all the same")
        }
        XCTAssertEqual(kept.count, Int(60.2 * 16_000))

        let new = FakeMac()
        let long = YapThinClientStream(macID: studioID, sessionId: "new", maxDictationSeconds: 600, transport: new.transport)
        await long.append(audio(seconds: 180))
        guard case .text = await long.finish() else { return XCTFail("three minutes are streamed") }
        let all = await new.sentSamples
        XCTAssertEqual(all, 180 * 16_000)
    }

    // MARK: - Two Readers

    private actor Tally {
        private(set) var started: [String] = []
        private(set) var cancelled: [String] = []
        func start(_ name: String) { started.append(name) }
        func cancel(_ name: String) { cancelled.append(name) }
    }

    /// Answers with `text` after `seconds`, and notes when it was called off before that.
    private func reader(
        _ name: String, _ text: String?, after seconds: Double, _ tally: Tally
    ) -> @Sendable () async -> String? {
        {
            await tally.start(name)
            do {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            } catch {
                await tally.cancel(name)
                return "late words of \(name)"
            }
            return text
        }
    }

    private func race(
        delay: Double?, mac: (String?, Double), phone: (String?, Double)
    ) async -> (won: String, tally: Tally) {
        let tally = Tally()
        let winner = await YapHedgedRead.run(
            hedgeAfter: delay,
            primary: reader("mac", mac.0, after: mac.1, tally), backup: reader("phone", phone.0, after: phone.1, tally))
        // Whoever lost is told at once. Give it the moment that takes.
        try? await Task.sleep(nanoseconds: 100_000_000)
        switch winner {
        case .primary(let text): return ("mac:\(text)", tally)
        case .backup(let text): return ("phone:\(text)", tally)
        case .neither: return ("neither", tally)
        }
    }

    func testTheFirstToHaveTheWordsGivesThemAndTheOtherIsCalledOff() async {
        // The Mac is quick: this iPhone never begins.
        var result = await race(delay: 0.5, mac: ("a", 0.01), phone: ("b", 0))
        XCTAssertEqual(result.won, "mac:a")
        var started = await result.tally.started
        XCTAssertEqual(started, ["mac"])

        // The Mac takes a while: both read, and the slower one is stopped, whichever it is.
        result = await race(delay: 0.05, mac: ("a", 20), phone: ("b", 0.05))
        XCTAssertEqual(result.won, "phone:b")
        var cancelled = await result.tally.cancelled
        XCTAssertEqual(cancelled, ["mac"])
        result = await race(delay: 0.05, mac: ("a", 0.4), phone: ("b", 20))
        XCTAssertEqual(result.won, "mac:a")
        cancelled = await result.tally.cancelled
        XCTAssertEqual(cancelled, ["phone"])

        // The Mac comes to nothing: this iPhone begins then and not after the delay.
        let asked = Date()
        result = await race(delay: 10, mac: (nil, 0.01), phone: ("b", 0.01))
        XCTAssertEqual(result.won, "phone:b")
        XCTAssertLessThan(Date().timeIntervalSince(asked), 5)
        started = await result.tally.started
        XCTAssertEqual(started, ["mac", "phone"], "once")

        // This iPhone heard nothing: the Mac still has its time. And the other way around.
        result = await race(delay: 0.02, mac: ("a", 0.4), phone: (nil, 0.01))
        XCTAssertEqual(result.won, "mac:a")
        result = await race(delay: 0.02, mac: (nil, 0.2), phone: ("b", 0.5))
        XCTAssertEqual(result.won, "phone:b")
        started = await result.tally.started
        XCTAssertEqual(started, ["mac", "phone"], "not begun again when the Mac let go")
        result = await race(delay: 0.02, mac: (nil, 0.2), phone: (nil, 0.01))
        XCTAssertEqual(result.won, "neither")

        // Not to be read here unless the Mac fails: a slow Mac is waited for alone.
        result = await race(delay: nil, mac: ("a", 0.3), phone: ("b", 0))
        XCTAssertEqual(result.won, "mac:a")
        started = await result.tally.started
        XCTAssertEqual(started, ["mac"])
    }

    func testADictationThrownAwayStopsBothReaders() async {
        let tally = Tally()
        let mac = reader("mac", "a", after: 20, tally), phone = reader("phone", "b", after: 20, tally)
        let reading = Task { await YapHedgedRead.run(hedgeAfter: 0.01, primary: mac, backup: phone) }
        while await tally.started.count < 2 { try? await Task.sleep(nanoseconds: 5_000_000) }
        let asked = Date()
        reading.cancel()
        guard case .neither = await reading.value else { return XCTFail("it still gave words") }
        XCTAssertLessThan(Date().timeIntervalSince(asked), 5)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let cancelled = await tally.cancelled
        XCTAssertEqual(Set(cancelled), ["mac", "phone"])
    }

    func testAKeyboardDictationGetsTheTimeItsLengthTakes() {
        func deadline(_ seconds: Double, intent: Bool = false, keyboard: Bool = true, background: Bool = true) -> Double {
            YapComputeTiming.deadline(
                insideIntent: intent, forKeyboard: keyboard, inBackground: background, audioSeconds: seconds)
        }
        XCTAssertEqual(deadline(36.6), 6.464, accuracy: 0.001)
        XCTAssertEqual(deadline(88), 8.52, accuracy: 0.001)
        XCTAssertEqual(deadline(180), 9)
        XCTAssertEqual(deadline(0), 5)
        // An intent keeps Yap awake for twelve seconds, whatever was said.
        XCTAssertEqual(deadline(180, intent: true), 6)
        XCTAssertEqual(deadline(180, intent: true, keyboard: false), 6)
        XCTAssertEqual(deadline(180, keyboard: false), 6)
        XCTAssertEqual(deadline(180, keyboard: false, background: false), 12)
        XCTAssertLessThan(YapComputeTiming.hedgeDelay, deadline(0), "both have time")
        // A Mac that is not there costs a second, and the polish is not lost over that.
        XCTAssertGreaterThan(YapComputeTiming.missThatSkipsPolish, YapComputeTiming.reachTimeout)
        XCTAssertLessThan(YapComputeTiming.missThatSkipsPolish, YapComputeTiming.hedgeDelay)
        // Known again well before it is forgotten.
        XCTAssertLessThanOrEqual(YapComputeTiming.routeRefreshInterval * 2, YapComputeTiming.knownRouteLifetime)
    }

    func testABusyMacHandsTheWholeDictationBackToThisIPhone() async {
        // The Mac's owner starts dictating there after the first second: `503 busy`.
        let mac = FakeMac(failingSeq: 1, chunkError: YapComputeFailure.busy)
        let stream = YapThinClientStream(macID: studioID, mode: .dictation, sessionId: "dictation-2", transport: mac.transport)
        let spoken = audio(seconds: 4.3)

        // Two whole seconds: the first piece is taken, the second is refused.
        await stream.append(Array(spoken[..<35_200]))
        await stream.drain()
        let failure = await stream.failure
        XCTAssertEqual(failure, .busy)
        // The stream was cancelled on the Mac, once, by its id. Nobody waits for that.
        await stream.farewell?.value
        var cancelled = await mac.cancelled
        XCTAssertEqual(cancelled, ["dictation-2"])

        // The user goes on talking: nothing more is sent, and all of it is kept.
        await stream.append(Array(spoken[35_200...]))
        await stream.drain()
        let chunks = await mac.chunks
        XCTAssertEqual(chunks.map(\.seq), [0], "only the first second ever reached the Mac")

        let outcome = await stream.finish()
        guard case .fallBack(let samples, let why) = outcome else {
            return XCTFail("\(outcome)")
        }
        XCTAssertEqual(why, .busy)
        // Zero dropped audio: this iPhone's recognizer gets every sample, from the first.
        XCTAssertEqual(samples, spoken)
        let complete = await stream.isFallbackComplete
        XCTAssertTrue(complete)
        // Not asked to finish, and not cancelled a second time.
        let finishes = await mac.finishes
        XCTAssertEqual(finishes, [])
        cancelled = await mac.cancelled
        XCTAssertEqual(cancelled, ["dictation-2"])
        // A stream that was under way is not started over on another Mac.
        let streamed = await stream.hasStreamed
        XCTAssertTrue(streamed)
        XCTAssertEqual(
            YapThinClientOffloadPolicy.afterFailure(
                of: YapThinClientOffloadDecision(
                    execution: .streamToMac(studioID), shouldSkipEagerLocalModelLoad: true,
                    candidateMacIDs: [studioID, bookID], reason: .macReady
                ),
                streamed: streamed
            ),
            .onDevice(.macFailed)
        )
    }

    func testANetworkErrorFallsBackWithEverySample() async {
        // Walked out of Wi-Fi before the first piece arrived.
        let mac = FakeMac(failingSeq: 0, chunkError: YapPeerSyncError.unreachable("gone"))
        let stream = YapThinClientStream(macID: studioID, mode: .dictation, sessionId: "dictation-3", transport: mac.transport)
        let spoken = audio(seconds: 2.5)
        await stream.append(spoken)

        let outcome = await stream.finish()
        guard case .fallBack(let samples, let why) = outcome else {
            return XCTFail("\(outcome)")
        }
        XCTAssertEqual(why, .unreachable)
        XCTAssertEqual(samples, spoken)
        let streamed = await stream.hasStreamed
        XCTAssertFalse(streamed)
        let cancelled = await mac.cancelled
        XCTAssertEqual(cancelled, ["dictation-3"])
        let chunks = await mac.chunks
        XCTAssertEqual(chunks, [])

        // The same for a Mac that took the request and never answered.
        let slow = FakeMac(failingSeq: 0, chunkError: YapPeerSyncError.timedOut)
        let second = YapThinClientStream(macID: studioID, mode: .meeting, transport: slow.transport)
        await second.append(spoken)
        guard case .fallBack(let kept, .timeout) = await second.finish() else {
            return XCTFail("a timeout is a fallback")
        }
        XCTAssertEqual(kept, spoken)
    }

    func testAMacThatFailsAtTheVeryEndStillLosesNothing() async {
        let mac = FakeMac(finishError: YapComputeFailure.busy)
        let stream = YapThinClientStream(macID: studioID, mode: .ambient, sessionId: "utterance-1", transport: mac.transport)
        // One utterance, as the voice activity detector hands it over: whole.
        let utterance = audio(seconds: 5.2)
        await stream.append(utterance)

        let outcome = await stream.finish(applyPolish: false)
        guard case .fallBack(let samples, .busy) = outcome else {
            return XCTFail("\(outcome)")
        }
        XCTAssertEqual(samples, utterance)
        let sent = await mac.sentSamples
        XCTAssertEqual(sent, utterance.count, "it had all of it, and still let go")
        let finishes = await mac.finishes
        XCTAssertEqual(finishes.map(\.applyPolish), [false], "Ambient is recognized, not polished")
        XCTAssertEqual(finishes.map(\.mode), [.ambient])
        // Nobody waits for the Mac to hear of it, but this does.
        await stream.farewell?.value
        let cancelled = await mac.cancelled
        XCTAssertEqual(cancelled, ["utterance-1"])
        let state = await stream.state
        XCTAssertEqual(state, .failed(.busy))
    }

    func testCancellingADictationDropsItOnTheMac() async {
        let mac = FakeMac()
        let stream = YapThinClientStream(macID: studioID, sessionId: "dictation-4", transport: mac.transport)
        await stream.append(audio(seconds: 2))
        await stream.drain()
        await stream.cancel()
        // Cancel is told once, and nothing is sent or asked for afterwards.
        await stream.cancel()
        await stream.append(audio(seconds: 2))
        await stream.drain()
        let outcome = await stream.finish()
        XCTAssertEqual(outcome, .cancelled)
        await stream.farewell?.value
        let cancelled = await mac.cancelled
        XCTAssertEqual(cancelled, ["dictation-4"])
        let chunks = await mac.chunks
        XCTAssertEqual(chunks.count, 2)
        let finishes = await mac.finishes
        XCTAssertEqual(finishes, [])

        // Giving up from this side (it took too long) is a failure like the Mac's own.
        let slow = FakeMac()
        let abandoned = YapThinClientStream(macID: studioID, sessionId: "dictation-5", transport: slow.transport)
        let spoken = audio(seconds: 1.5)
        await abandoned.append(spoken)
        let kept = await abandoned.abandon(.timeout)
        XCTAssertEqual(kept, spoken)
        let failure = await abandoned.failure
        XCTAssertEqual(failure, .timeout)
        await abandoned.farewell?.value
        let dropped = await slow.cancelled
        XCTAssertEqual(dropped, ["dictation-5"])
    }

    /// Answers every request with one status and body, and remembers the paths.
    private final class CannedTransport: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [String] = []
        private let answer: @Sendable (YapHTTPRequest) throws -> YapHTTPResponse

        init(answer: @escaping @Sendable (YapHTTPRequest) throws -> YapHTTPResponse) {
            self.answer = answer
        }

        var paths: [String] {
            lock.lock()
            defer { lock.unlock() }
            return sent
        }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            record(request.path)
            return try answer(request)
        }

        private func record(_ path: String) {
            lock.lock()
            defer { lock.unlock() }
            sent.append(path)
        }
    }

    func testA503BusyOverHTTPCancelsTheStreamAndFallsBack() async {
        // The real requests against a Mac that answers what macOS 0.1.85 answers while
        // its owner dictates there.
        let transport = CannedTransport { request in
            if request.path == YapRemoteMacAPI.streamCancelPath {
                return YapHTTPResponse(status: 200, body: Data(#"{"ok":true}"#.utf8))
            }
            return YapHTTPResponse(status: 503, body: Data(#"{"error":"Mac is dictating","code":"busy"}"#.utf8))
        }
        let api = YapRemoteMacAPI(transport: transport)
        let stream = YapThinClientStream(
            macID: studioID,
            mode: .meeting,
            sessionId: "meeting-utterance",
            transport: .remoteMac(studio(), api: api)
        )
        let utterance = audio(seconds: 2.2)
        await stream.append(utterance)

        let outcome = await stream.finish(applyPolish: false)
        guard case .fallBack(let samples, let why) = outcome else {
            return XCTFail("\(outcome)")
        }
        XCTAssertEqual(why, .busy)
        XCTAssertEqual(samples, utterance)
        // A piece was tried, the stream was cancelled, and finish was never asked for.
        XCTAssertTrue(transport.paths.contains(YapRemoteMacAPI.streamChunkPath))
        XCTAssertEqual(transport.paths.last, YapRemoteMacAPI.streamCancelPath)
        XCTAssertFalse(transport.paths.contains(YapRemoteMacAPI.streamFinishPath))

        // And a Mac nobody can reach.
        let offline = YapRemoteMacAPI(transport: CannedTransport { _ in throw YapPeerSyncError.unreachable("offline") })
        let lost = YapThinClientStream(macID: studioID, transport: .remoteMac(studio(), api: offline))
        await lost.append(utterance)
        guard case .fallBack(let kept, .unreachable) = await lost.finish() else {
            return XCTFail("an unreachable Mac is a fallback")
        }
        XCTAssertEqual(kept, utterance)
    }

    // MARK: - Thin Client: What macOS 0.1.85 Really Answers for Ambient and Meetings

    /// A paired Mac on macOS 0.1.85, as `PhoneSyncCompute.swift` there answers a stream of
    /// Ambient Listening or a meeting, byte for byte in its field names and their nulls.
    ///
    /// Each piece is recognized as it arrives and answered with its own words
    /// (`PhoneSyncStreamSpeechChunk`: `sessionId`, `seq`, `text`, `durationSeconds`,
    /// `elapsedMs`); nothing is gathered, so `finish` (`PhoneSyncStreamFinishResponse`)
    /// says `rawText: ""`, `polishedText: null`, `modelUsed: null`, `audioSeconds: 0`.
    /// `busyAt` is where its owner starts dictating: `503` with `code: "busy"` from then on.
    private final class Mac0185: YapSyncTransport, @unchecked Sendable {
        enum Step: Equatable {
            case chunk(Int)
            case finish
        }

        private let lock = NSLock()
        private let pieces: [Int: String]
        private let busyAt: Step?
        private var sent: [String] = []
        private var taken: [YapComputeStreamChunkRequest] = []
        private var finished: [YapComputeStreamFinishRequest] = []
        private var dropped: [String] = []

        /// - Parameter pieces: what the recognizer makes of each piece, by its `seq`. A piece
        ///   that is not listed had nobody speaking in it: `text` is `""`.
        init(pieces: [Int: String], busyAt: Step? = nil) {
            self.pieces = pieces
            self.busyAt = busyAt
        }

        var paths: [String] { read { sent } }
        var chunks: [YapComputeStreamChunkRequest] { read { taken } }
        var finishes: [YapComputeStreamFinishRequest] { read { finished } }
        var cancelled: [String] { read { dropped } }

        private func read<Value>(_ body: () -> Value) -> Value {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        private static let busy = YapHTTPResponse(
            status: 503, body: Data(#"{"error":"Mac is busy dictating","code":"busy"}"#.utf8)
        )

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            lock.lock()
            defer { lock.unlock() }
            sent.append(request.path)
            switch request.path {
            case YapRemoteMacAPI.streamChunkPath:
                let chunk = try JSONDecoder().decode(YapComputeStreamChunkRequest.self, from: request.body)
                if busyAt == .chunk(chunk.seq) { return Self.busy }
                taken.append(chunk)
                let seconds = Double((chunk.audio?.count ?? 0) / 2) / 16_000
                let text = pieces[chunk.seq] ?? ""
                return YapHTTPResponse(status: 200, body: Data(
                    #"{"sessionId":"\#(chunk.sessionId)","seq":\#(chunk.seq),"text":"\#(text)","durationSeconds":\#(seconds),"elapsedMs":41}"#.utf8
                ))
            case YapRemoteMacAPI.streamFinishPath:
                let finish = try JSONDecoder().decode(YapComputeStreamFinishRequest.self, from: request.body)
                finished.append(finish)
                if busyAt == .finish { return Self.busy }
                return YapHTTPResponse(status: 200, body: Data(
                    #"{"sessionId":"\#(finish.sessionId)","rawText":"","polishedText":null,"modelUsed":null,"elapsedMs":2,"audioSeconds":0,"polishApplied":false}"#.utf8
                ))
            default:
                let cancel = try JSONDecoder().decode(YapComputeStreamCancelRequest.self, from: request.body)
                dropped.append(cancel.sessionId)
                return YapHTTPResponse(status: 200, body: Data(
                    #"{"sessionId":"\#(cancel.sessionId)","cancelled":true}"#.utf8
                ))
            }
        }
    }

    /// One utterance of 3.2 seconds, as the voice activity detector hands it over, through
    /// the real requests: two pieces (2 s and 1.2 s), then `finish`.
    private func streamUtterance(
        to mac: Mac0185,
        mode: YapComputeStreamMode,
        sessionId: String
    ) async -> (outcome: YapThinClientStream.Outcome, stream: YapThinClientStream, utterance: [Float]) {
        let stream = YapThinClientStream(
            macID: studioID,
            mode: mode,
            sessionId: sessionId,
            transport: .remoteMac(studio(), api: YapRemoteMacAPI(transport: mac))
        )
        let utterance = audio(seconds: 3.2)
        await stream.append(utterance)
        let outcome = await stream.finish(applyPolish: false)
        await stream.farewell?.value
        return (outcome, stream, utterance)
    }

    func testAmbientAndMeetingStreamsKeepTheWordsTheMacSentWithEachPiece() async {
        for mode in [YapComputeStreamMode.ambient, .meeting] {
            let mac = Mac0185(pieces: [0: "first part", 1: "second part"])
            let (outcome, stream, utterance) = await streamUtterance(to: mac, mode: mode, sessionId: "\(mode.rawValue)-utterance")

            // The Mac's words, not a fallback: this iPhone's recognizer is not asked.
            guard case .text(let answer) = outcome else {
                return XCTFail("\(mode): \(outcome)")
            }
            XCTAssertEqual(answer.rawText, "first part second part", "\(mode)")
            XCTAssertNil(answer.polishedText, "\(mode)")
            XCTAssertEqual(answer.finalText, "first part second part", "\(mode)")
            XCTAssertEqual(answer.sessionId, "\(mode.rawValue)-utterance")
            XCTAssertEqual(outcome.heardByMac, "first part second part", "\(mode): what the timeline gets")

            // It went over as two pieces in this mode, every sample once, and was finished
            // without polish. Nothing was cancelled: the Mac did all of it.
            XCTAssertEqual(mac.chunks.map(\.seq), [0, 1], "\(mode)")
            XCTAssertTrue(mac.chunks.allSatisfy { $0.mode == mode && $0.format == "pcm16k" && $0.sampleRate == 16_000 })
            XCTAssertEqual(mac.chunks.reduce(0) { $0 + ($1.audio?.count ?? 0) / 2 }, utterance.count)
            XCTAssertEqual(mac.finishes, [
                YapComputeStreamFinishRequest(sessionId: "\(mode.rawValue)-utterance", mode: mode, applyPolish: false)
            ])
            XCTAssertEqual(mac.paths, [
                YapRemoteMacAPI.streamChunkPath, YapRemoteMacAPI.streamChunkPath, YapRemoteMacAPI.streamFinishPath
            ], "\(mode)")
            XCTAssertEqual(mac.cancelled, [], "\(mode)")
            let state = await stream.state
            XCTAssertEqual(state, .finished, "\(mode)")
            let failure = await stream.failure
            XCTAssertNil(failure, "\(mode)")
            let kept = await stream.pieceTranscript
            XCTAssertEqual(kept, "first part second part", "\(mode)")
            let live = await stream.liveText
            XCTAssertEqual(live, "first part second part", "\(mode)")
        }
    }

    func testAPieceNobodySpokeInAddsNothingToWhatTheMacHeard() async {
        // Speech, then two seconds of nothing: the Mac answers the quiet piece with `""`.
        let trailing = Mac0185(pieces: [0: "first part"])
        let (afterSpeech, _, _) = await streamUtterance(to: trailing, mode: .ambient, sessionId: "quiet-end")
        XCTAssertEqual(afterSpeech.heardByMac, "first part")
        XCTAssertEqual(trailing.cancelled, [])

        // And the other way round: no stray space, and the words that came are kept.
        let leading = Mac0185(pieces: [1: "second part"])
        let (beforeSpeech, _, _) = await streamUtterance(to: leading, mode: .meeting, sessionId: "quiet-start")
        XCTAssertEqual(beforeSpeech.heardByMac, "second part")
    }

    func testAMacWithNoWordsAtAllHandsTheUtteranceToThisIPhone() async {
        // Every request answered `200`, and not a word in any of them.
        let mac = Mac0185(pieces: [:])
        let (outcome, stream, _) = await streamUtterance(to: mac, mode: .ambient, sessionId: "silent")
        guard case .text(let answer) = outcome else {
            return XCTFail("\(outcome)")
        }
        XCTAssertEqual(answer.rawText, "")
        // `nil` is "read it here": the utterance is not dropped on the Mac's say-so.
        XCTAssertNil(outcome.heardByMac)
        // The Mac did nothing wrong: it is not cancelled, and not held back afterwards.
        XCTAssertEqual(mac.cancelled, [])
        let failure = await stream.failure
        XCTAssertNil(failure)
    }

    // MARK: - The second read of an Ambient clip the Mac found nothing in

    private let traffic = YapSoundReading(
        sounds: [YapDetectedSound(tag: .traffic, confidence: 0.7)], mayHoldSpeech: false)

    func testTrafficTheMacFoundNoWordsInIsNotReadAgain() async {
        let mac = Mac0185(pieces: [:])
        let (outcome, _, _) = await streamUtterance(to: mac, mode: .ambient, sessionId: "road")
        XCTAssertEqual(outcome.hearing, .nothing)
        XCTAssertFalse(outcome.hearing.needsLocalRead(isMeeting: false, sounds: traffic))
        // Rain on the same road is still a road with nobody on it.
        let wet = YapSoundReading(sounds: traffic.sounds + [YapDetectedSound(tag: .weather, confidence: 0.5)], mayHoldSpeech: false)
        XCTAssertFalse(outcome.hearing.needsLocalRead(isMeeting: false, sounds: wet))
        // A meeting is always checked: words are why it is recorded.
        XCTAssertTrue(outcome.hearing.needsLocalRead(isMeeting: true, sounds: traffic))
    }

    func testAnEmptyAnswerIsStillCheckedHereWithoutTrafficOrWithAVoiceInIt() {
        let nothing = YapMacHearing.nothing
        // No tags at all, whether the tagger ruled speech out or is not in this build.
        XCTAssertTrue(nothing.needsLocalRead(isMeeting: false, sounds: YapSoundReading(sounds: [], mayHoldSpeech: false)))
        XCTAssertTrue(nothing.needsLocalRead(isMeeting: false, sounds: YapSoundReading()))
        for tag in YapSoundTag.allCases where tag != .traffic {
            let other = YapSoundReading(sounds: [YapDetectedSound(tag: tag, confidence: 0.9)], mayHoldSpeech: false)
            XCTAssertTrue(nothing.needsLocalRead(isMeeting: false, sounds: other), tag.rawValue)
        }
        // Traffic, and somebody may be talking over it.
        let talking = YapSoundReading(sounds: traffic.sounds, mayHoldSpeech: true)
        XCTAssertTrue(nothing.needsLocalRead(isMeeting: false, sounds: talking))
        // Traffic, and a sound only a person makes.
        for tag in [YapSoundTag.laughter, .cough, .crying, .crowd] {
            let person = YapSoundReading(sounds: traffic.sounds + [YapDetectedSound(tag: tag, confidence: 0.4)], mayHoldSpeech: false)
            XCTAssertTrue(nothing.needsLocalRead(isMeeting: false, sounds: person), tag.rawValue)
        }
    }

    func testAMacThatDidNotReadTheClipAlwaysLeavesItToThisIPhoneTrafficOrNot() async {
        for step in [Mac0185.Step.chunk(0), .chunk(1), .finish] {
            let mac = Mac0185(pieces: [:], busyAt: step)
            let (outcome, _, _) = await streamUtterance(to: mac, mode: .ambient, sessionId: "busy-road")
            XCTAssertEqual(outcome.hearing, .unread, "\(step)")
            XCTAssertTrue(outcome.hearing.needsLocalRead(isMeeting: false, sounds: traffic), "\(step)")
        }
        for failure in [YapComputeFailure.busy, .timeout, .badResponse] {
            let outcome = YapThinClientStream.Outcome.fallBack(samples: [], failure: failure)
            XCTAssertTrue(outcome.hearing.needsLocalRead(isMeeting: false, sounds: traffic), "\(failure)")
        }
        XCTAssertEqual(YapThinClientStream.Outcome.cancelled.hearing, .unread)
        // Words are words, whatever drove past.
        XCTAssertFalse(YapMacHearing.words("hello").needsLocalRead(isMeeting: false, sounds: traffic))
    }

    func testTheTaggerRulesSpeechOutOnlyWhenEverySpeechClassIsUnlikely() {
        let labels = ["Speech", "Male speech", "Whispering", "Car", "Silence"]
        XCTAssertFalse(YapSoundEventRules.mayHoldSpeech(probs: [0.05, 0.02, 0.01, 0.8, 0.1], labels: labels))
        XCTAssertTrue(YapSoundEventRules.mayHoldSpeech(probs: [0.25, 0.02, 0.01, 0.8, 0.1], labels: labels))
        XCTAssertTrue(YapSoundEventRules.mayHoldSpeech(probs: [0.05, 0.3, 0.01, 0.8, 0.1], labels: labels))
        XCTAssertTrue(YapSoundEventRules.mayHoldSpeech(probs: [0.05, 0.02, 0.4, 0.8, 0.1], labels: labels))
    }

    /// Only the two strongest tags of a window are kept, so loud traffic and rain push a third
    /// off the list. A person there still has to be heard.
    func testAPersonBehindLouderTrafficAndRainIsNeverTrafficAlone() {
        func reading(_ windows: [(third: String, prob: Float)]) -> YapSoundReading {
            let read = windows.map { window -> (sounds: [YapDetectedSound], mayHoldSpeech: Bool) in
                let labels = ["Speech", "Car", "Rain", window.third]
                let probs: [Float] = [0.02, 0.90, 0.80, window.prob]
                return (YapSoundEventRules.sounds(probs: probs, labels: labels),
                        YapSoundEventRules.mayHoldSpeech(probs: probs, labels: labels))
            }
            return YapSoundReading(
                sounds: YapSoundEventRules.merge(read.map(\.sounds)), mayHoldSpeech: read.contains(where: \.mayHoldSpeech))
        }
        let crowd = reading([("Crowd", 0.50)])
        XCTAssertEqual(crowd.sounds.map(\.tag), [.traffic, .weather], "the crowd is not among the tags shown")
        XCTAssertFalse(crowd.isTrafficAlone)
        XCTAssertTrue(YapMacHearing.nothing.needsLocalRead(isMeeting: false, sounds: crowd))

        for person in ["Male speech", "Conversation", "Shout", "Chatter", "Hubbub", "Children playing", "Laughter",
                       "Giggle", "Cheering", "Applause", "Cough", "Crying", "Sigh", "Singing", "Female singing",
                       "Rapping", "Humming", "Breathing"] {
            XCTAssertFalse(reading([(person, 0.35)]).isTrafficAlone, person)
        }
        // One window with somebody in it is enough, wherever it falls in the clip.
        XCTAssertFalse(reading([("Crowd", 0.01), ("Crowd", 0.50), ("Crowd", 0.01)]).isTrafficAlone)

        // Nobody there: still a road, and not read twice.
        XCTAssertTrue(reading([("Crowd", 0.05)]).isTrafficAlone)
        XCTAssertTrue(reading([("Truck", 0.50)]).isTrafficAlone)
    }

    /// Only traffic, weather and plain noise are known to say nothing about a person. Every
    /// other class counts as one, including those nobody listed.
    func testAnythingButTrafficAndWeatherIsNeverTrafficAlone() {
        func reading(_ heard: [(label: String, prob: Float)]) -> YapSoundReading {
            let labels = ["Speech"] + heard.map(\.label)
            let probs = [0.02] + heard.map(\.prob)
            return YapSoundReading(
                sounds: YapSoundEventRules.sounds(probs: probs, labels: labels),
                mayHoldSpeech: YapSoundEventRules.mayHoldSpeech(probs: probs, labels: labels))
        }
        let road: [(label: String, prob: Float)] = [("Traffic noise", 0.90)]
        let wetRoad = road + [("Rain", 0.80)]
        XCTAssertTrue(reading(road).isTrafficAlone)
        XCTAssertTrue(reading(wetRoad).isTrafficAlone)
        for harmless in ["Vehicle", "Motor vehicle (road)", "Engine", "Siren", "Vehicle horn", "Train", "Aircraft",
                         "Wind", "Thunder", "Water", "Silence", "White noise", "Static"] {
            XCTAssertTrue(reading(wetRoad + [(harmless, 0.35)]).isTrafficAlone, harmless)
        }

        for other in ["Hiccup", "Gargling", "Chewing", "Biting", "Burping", "Snoring", "Throat clearing", "Hands",
                      "Finger snapping", "Walk", "Beatboxing", "Vocal music", "Music", "Radio", "Television", "Dog",
                      "Door", "Bicycle", "Ice cream truck", "Smoke detector", "Inside", "Noise",
                      "A class no tagger has yet", ""] {
            XCTAssertFalse(reading(wetRoad + [(other, 0.35)]).isTrafficAlone, other)
            XCTAssertFalse(reading(wetRoad + [(other, 0.20)]).isTrafficAlone, "\(other), only just")
            XCTAssertTrue(reading(wetRoad + [(other, 0.19)]).isTrafficAlone, "\(other), too unlikely to count")
        }
    }

    func testProbabilitiesThatCannotBeTrustedNeverRuleSpeechOut() {
        let labels = ["Speech", "Male speech", "Car"]
        func skips(_ probs: [Float], _ labels: [String]) -> Bool {
            let reading = YapSoundReading(
                sounds: traffic.sounds, mayHoldSpeech: YapSoundEventRules.mayHoldSpeech(probs: probs, labels: labels))
            return !YapMacHearing.nothing.needsLocalRead(isMeeting: false, sounds: reading)
        }
        XCTAssertTrue(skips([0.05, 0, 1], labels), "a good answer still rules speech out")
        for bad in [Float.nan, .infinity, -.infinity, -0.1, 1.1] {
            XCTAssertFalse(skips([bad, 0.02, 0.8], labels), "\(bad) for speech")
            XCTAssertFalse(skips([0.05, bad, 0.8], labels), "\(bad) for a later speech class")
            XCTAssertFalse(skips([0.05, 0.02, bad], labels), "\(bad) for another class")
        }
        // Missing, too few, too many, and no speech class to look at.
        XCTAssertFalse(skips([], labels))
        XCTAssertFalse(skips([], []))
        XCTAssertFalse(skips([0.05, 0.02], labels))
        XCTAssertFalse(skips([0.05, 0.02, 0.8, 0.1], labels))
        XCTAssertFalse(skips([0.8], ["Car"]))
    }

    /// A Mac whose answer to a piece is the JSON `piece` makes of it, and whose `finish` is empty.
    private struct RawAnswers: YapSyncTransport {
        let piece: @Sendable (YapComputeStreamChunkRequest) -> String
        var finish: @Sendable (_ sessionId: String) -> String = { #"{"sessionId":"\#($0)","rawText":"","polishedText":null}"# }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            switch request.path {
            case YapRemoteMacAPI.streamChunkPath:
                let chunk = try JSONDecoder().decode(YapComputeStreamChunkRequest.self, from: request.body)
                return YapHTTPResponse(status: 200, body: Data(piece(chunk).utf8))
            case YapRemoteMacAPI.streamFinishPath:
                let body = try JSONDecoder().decode(YapComputeStreamFinishRequest.self, from: request.body)
                return YapHTTPResponse(status: 200, body: Data(finish(body.sessionId).utf8))
            default:
                return YapHTTPResponse(status: 200, body: Data("{}".utf8))
            }
        }
    }

    func testAMalformedAnswerNeverPassesForAMacThatHeardNothing() async {
        func hear(_ mac: RawAnswers) async -> (outcome: YapThinClientStream.Outcome, utterance: [Float]) {
            let stream = YapThinClientStream(
                macID: studioID, mode: .ambient, sessionId: "malformed",
                transport: .remoteMac(studio(), api: YapRemoteMacAPI(transport: mac)))
            let utterance = audio(seconds: 3.2)
            await stream.append(utterance)
            return (await stream.finish(applyPolish: false), utterance)
        }
        let quiet: @Sendable (YapComputeStreamChunkRequest) -> String = {
            #"{"sessionId":"\#($0.sessionId)","seq":\#($0.seq),"text":""}"#
        }
        let good = await hear(RawAnswers(piece: quiet))
        XCTAssertEqual(good.outcome.hearing, .nothing, "both pieces answered, and nobody spoke")
        XCTAssertFalse(good.outcome.hearing.needsLocalRead(isMeeting: false, sounds: traffic))

        // The second of the two pieces is the one answered badly; `finish` is empty and fine.
        let bad: [(String, @Sendable (YapComputeStreamChunkRequest) -> String)] = [
            ("text is a number", { #"{"sessionId":"\#($0.sessionId)","seq":\#($0.seq),"text":42}"# }),
            ("text is null", { #"{"sessionId":"\#($0.sessionId)","seq":\#($0.seq),"text":null}"# }),
            ("no text", { #"{"sessionId":"\#($0.sessionId)","seq":\#($0.seq)}"# }),
            ("another piece", { #"{"sessionId":"\#($0.sessionId)","seq":0,"text":""}"# }),
            ("another stream", { #"{"sessionId":"other","seq":\#($0.seq),"text":""}"# }),
            ("seq is text", { #"{"sessionId":"\#($0.sessionId)","seq":"1","text":""}"# }),
        ]
        var macs = bad.map { name, answer in
            (name, RawAnswers(piece: { $0.seq == 0 ? quiet($0) : answer($0) }))
        }
        // Words in the first piece do not make up for the ones missing from the second.
        macs.append(("words, then no text", RawAnswers(piece: {
            $0.seq == 0
                ? #"{"sessionId":"\#($0.sessionId)","seq":0,"text":"hello"}"#
                : #"{"sessionId":"\#($0.sessionId)","seq":\#($0.seq)}"#
        })))
        macs.append(("finish for another stream", RawAnswers(piece: quiet, finish: { _ in #"{"sessionId":"other","rawText":""}"# })))
        macs.append(("finish with unreadable text", RawAnswers(piece: quiet, finish: { #"{"sessionId":"\#($0)","rawText":42}"# })))
        for (name, mac) in macs {
            let (outcome, utterance) = await hear(mac)
            XCTAssertEqual(outcome, .fallBack(samples: utterance, failure: .badResponse), name)
            XCTAssertTrue(outcome.hearing.needsLocalRead(isMeeting: false, sounds: traffic), name)
        }
    }

    func testABusyMac0185StillCancelsAndFallsBackWhateverItHadAlreadySaid() async {
        // The Mac's owner starts dictating there after the first piece was answered.
        for mode in [YapComputeStreamMode.ambient, .meeting] {
            let mac = Mac0185(pieces: [0: "first part", 1: "second part"], busyAt: .chunk(1))
            let (outcome, stream, utterance) = await streamUtterance(to: mac, mode: mode, sessionId: "busy-piece")
            guard case .fallBack(let samples, let why) = outcome else {
                return XCTFail("\(mode): \(outcome)")
            }
            XCTAssertEqual(why, .busy, "\(mode)")
            // All of the audio, from the first sample: half a transcript is not kept.
            XCTAssertEqual(samples, utterance, "\(mode)")
            XCTAssertNil(outcome.heardByMac, "\(mode): the first piece's words are not passed off as the utterance")
            XCTAssertEqual(mac.chunks.map(\.seq), [0], "\(mode)")
            XCTAssertEqual(mac.finishes, [], "\(mode): a stream that failed is not finished")
            XCTAssertEqual(mac.cancelled, ["busy-piece"], "\(mode): cancelled on the Mac, once")
            XCTAssertEqual(mac.paths.last, YapRemoteMacAPI.streamCancelPath, "\(mode)")
            let state = await stream.state
            XCTAssertEqual(state, .failed(.busy), "\(mode)")
        }

        // Busy from the first piece: nothing was ever said.
        let atOnce = Mac0185(pieces: [0: "first part", 1: "second part"], busyAt: .chunk(0))
        let (refused, _, whole) = await streamUtterance(to: atOnce, mode: .ambient, sessionId: "busy-first")
        guard case .fallBack(let all, .busy) = refused else {
            return XCTFail("\(refused)")
        }
        XCTAssertEqual(all, whole)
        XCTAssertNil(refused.heardByMac)
        XCTAssertEqual(atOnce.chunks, [])
        XCTAssertEqual(atOnce.cancelled, ["busy-first"])

        // Busy at `finish`, with both pieces answered: still a fallback, for the whole of it.
        let atTheEnd = Mac0185(pieces: [0: "first part", 1: "second part"], busyAt: .finish)
        let (late, lateStream, spoken) = await streamUtterance(to: atTheEnd, mode: .meeting, sessionId: "busy-finish")
        guard case .fallBack(let everything, .busy) = late else {
            return XCTFail("\(late)")
        }
        XCTAssertEqual(everything, spoken)
        XCTAssertNil(late.heardByMac)
        XCTAssertEqual(atTheEnd.chunks.map(\.seq), [0, 1])
        XCTAssertEqual(atTheEnd.cancelled, ["busy-finish"])
        let heardBefore = await lateStream.pieceTranscript
        XCTAssertEqual(heardBefore, "first part second part", "it had the words, and they are not used")
    }

    func testADictationIsNeverPutTogetherFromItsPreviews() async {
        // A dictation's pieces are answered with a preview of the take so far, and its text
        // is `finish`'s alone. A Mac that reads the whole take and finds nothing has found
        // nothing: the previews are not handed over in its place.
        let quiet = YapThinClientStream.Transport(
            sendChunk: { YapComputeStreamChunkResponse(sessionId: $0.sessionId, seq: $0.seq, partialText: "ship the") },
            finish: { YapComputeStreamFinishResponse(sessionId: $0.sessionId, rawText: "") },
            cancel: { _ in }
        )
        let stream = YapThinClientStream(macID: studioID, mode: .dictation, sessionId: "dictation-6", transport: quiet)
        await stream.append(audio(seconds: 2.4))
        guard case .text(let answer) = await stream.finish() else {
            return XCTFail("a dictation that finished")
        }
        XCTAssertEqual(answer.rawText, "")
        let live = await stream.liveText
        XCTAssertEqual(live, "ship the", "the preview is still what is shown while talking")
        let pieces = await stream.pieceTranscript
        XCTAssertEqual(pieces, "")

        XCTAssertTrue(YapComputeStreamMode.dictation.gathers)
        XCTAssertFalse(YapComputeStreamMode.ambient.gathers)
        XCTAssertFalse(YapComputeStreamMode.meeting.gathers)

        // A `finish` that does carry text has the last word, in any mode.
        let own = YapThinClientStream.Transport(
            sendChunk: { YapComputeStreamChunkResponse(sessionId: $0.sessionId, seq: $0.seq, text: "piece \($0.seq)") },
            finish: { YapComputeStreamFinishResponse(sessionId: $0.sessionId, rawText: "the whole of it") },
            cancel: { _ in }
        )
        let meeting = YapThinClientStream(macID: studioID, mode: .meeting, transport: own)
        await meeting.append(audio(seconds: 3.2))
        let outcome = await meeting.finish(applyPolish: false)
        XCTAssertEqual(outcome.heardByMac, "the whole of it")
    }

    func testAQuietPieceInTheMiddleLeavesOneSpaceBetweenTheWords() async {
        // Three pieces, and nobody spoke in the second: the Mac answers it `text: ""`, and
        // the words on either side are joined by one space, in the order they were said.
        let mac = Mac0185(pieces: [0: "first part", 2: "third part"])
        let stream = YapThinClientStream(
            macID: studioID,
            mode: .ambient,
            sessionId: "quiet-middle",
            transport: .remoteMac(studio(), api: YapRemoteMacAPI(transport: mac))
        )
        await stream.append(audio(seconds: 5.5))
        let outcome = await stream.finish(applyPolish: false)
        XCTAssertEqual(mac.chunks.map(\.seq), [0, 1, 2])
        XCTAssertEqual(outcome.heardByMac, "first part third part")
    }

    func testWordsUnderAnotherPiecesNumberAreNeverTakenForThisPiece() async {
        func hear(
            _ answers: [Int: (seq: Int, text: String)], mode: YapComputeStreamMode, seconds: Double = 3.2, finish: String = ""
        ) async -> (outcome: YapThinClientStream.Outcome, stream: YapThinClientStream, utterance: [Float]) {
            let stream = YapThinClientStream(
                macID: studioID, mode: mode, sessionId: "misnumbered",
                transport: .remoteMac(studio(), api: YapRemoteMacAPI(transport: AnswersAs(answers: answers, finish: finish))))
            let utterance = audio(seconds: seconds)
            await stream.append(utterance)
            return (await stream.finish(applyPolish: false), stream, utterance)
        }
        for mode in [YapComputeStreamMode.ambient, .meeting] {
            // Piece 1 is answered as piece 0, with words that are not its own.
            let foreign = await hear([0: (0, ""), 1: (0, "foreign")], mode: mode)
            XCTAssertEqual(foreign.outcome, .fallBack(samples: foreign.utterance, failure: .badResponse), "\(mode)")
            XCTAssertNil(foreign.outcome.heardByMac, "\(mode)")
            XCTAssertTrue(foreign.outcome.hearing.needsLocalRead(isMeeting: mode == .meeting, sounds: traffic), "\(mode)")
            let live = await foreign.stream.liveText
            XCTAssertEqual(live, "", "\(mode): not shown either")

            // Piece 0 was read, and piece 1 got piece 0's answer again, or nothing under its
            // number: what was said in piece 1 is not known, so half a transcript is not kept.
            for replay in ["hello", ""] {
                let replayed = await hear([0: (0, "hello"), 1: (0, replay)], mode: mode)
                XCTAssertEqual(replayed.outcome, .fallBack(samples: replayed.utterance, failure: .badResponse), "\(mode)")
                let kept = await replayed.stream.pieceTranscript
                XCTAssertEqual(kept, "hello", "\(mode)")
            }

            // Every piece answered under another one's number.
            let shuffled = await hear(
                [0: (2, "third part"), 1: (0, "first part"), 2: (1, "second part")], mode: mode, seconds: 5.5)
            XCTAssertEqual(shuffled.outcome, .fallBack(samples: shuffled.utterance, failure: .badResponse), "\(mode)")
            let nothing = await shuffled.stream.pieceTranscript
            XCTAssertEqual(nothing, "", "\(mode)")

            // Words of the whole stream in `finish` still have the last word.
            let whole = await hear([0: (0, ""), 1: (0, "foreign")], mode: mode, finish: "the whole of it")
            XCTAssertEqual(whole.outcome.heardByMac, "the whole of it", "\(mode)")
        }
    }

    /// A Mac whose answer to a piece names a `seq`, and carries words, of its own choosing.
    private struct AnswersAs: YapSyncTransport {
        /// By the `seq` of the piece that was sent: the `seq` and `text` of the answer.
        let answers: [Int: (seq: Int, text: String)]
        var finish = ""

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            switch request.path {
            case YapRemoteMacAPI.streamChunkPath:
                let chunk = try JSONDecoder().decode(YapComputeStreamChunkRequest.self, from: request.body)
                let answer = answers[chunk.seq] ?? (seq: chunk.seq, text: "")
                return YapHTTPResponse(status: 200, body: Data(
                    #"{"sessionId":"\#(chunk.sessionId)","seq":\#(answer.seq),"text":"\#(answer.text)","durationSeconds":2,"elapsedMs":41}"#.utf8
                ))
            case YapRemoteMacAPI.streamFinishPath:
                let body = try JSONDecoder().decode(YapComputeStreamFinishRequest.self, from: request.body)
                return YapHTTPResponse(status: 200, body: Data(
                    #"{"sessionId":"\#(body.sessionId)","rawText":"\#(finish)","polishedText":null,"modelUsed":null,"elapsedMs":2,"audioSeconds":0,"polishApplied":false}"#.utf8
                ))
            default:
                let cancel = try JSONDecoder().decode(YapComputeStreamCancelRequest.self, from: request.body)
                return YapHTTPResponse(status: 200, body: Data(
                    #"{"sessionId":"\#(cancel.sessionId)","cancelled":true}"#.utf8
                ))
            }
        }
    }

    func testAMacThatJustLetGoIsLeftAloneForAMoment() {
        let now = Date(timeIntervalSince1970: 1_766_200_000)
        var backoff = YapThinClientBackoff()
        XCTAssertTrue(backoff.allows(macID: studioID, now: now))

        // Busy with its owner's dictation: not offered the next utterance straight away.
        backoff.noteFailure(.busy, macID: studioID, now: now)
        XCTAssertFalse(backoff.allows(macID: studioID, now: now.addingTimeInterval(1)))
        XCTAssertTrue(backoff.allows(macID: studioID, now: now.addingTimeInterval(YapThinClientBackoff.busyPause)))
        XCTAssertTrue(backoff.allows(macID: bookID, now: now), "another Mac is not held back by it")

        // Out of reach: a little longer.
        backoff.noteFailure(.unreachable, macID: studioID, now: now)
        XCTAssertFalse(backoff.allows(macID: studioID, now: now.addingTimeInterval(YapThinClientBackoff.busyPause)))
        XCTAssertTrue(backoff.allows(macID: studioID, now: now.addingTimeInterval(YapThinClientBackoff.pause)))

        // It answered again: straight back to it.
        backoff.noteFailure(.timeout, macID: studioID, now: now)
        backoff.noteSuccess(macID: studioID)
        XCTAssertTrue(backoff.allows(macID: studioID, now: now))
    }

    func testTheSpeechServiceStreamsAndFallsBackWithTheAudioItKept() throws {
        let speech = code(try source("Yap/Services/YapSpeechService.swift"))

        // A dictation: the stream is opened as the capture begins, and with "Skip Eager
        // iPhone Model Load" the local model is not started then.
        let start = block(in: speech, from: "func startDictation(")
        XCTAssertTrue(start.contains("let stream = usesPairedMac ? self.pairedMacCompute?.openStream(.dictation) : nil"))
        XCTAssertTrue(start.contains("let loadsLocalModelNow = !(stream?.skipsEagerLocalModelLoad ?? false)"))
        XCTAssertTrue(start.contains("if loadsLocalModelNow {\n                    self.startLocalRecognition(id: id, captureMode: captureMode)"))
        XCTAssertTrue(start.contains("self.beginDictationStream(stream, id: id, captureMode: captureMode)"))

        // The Mac lets go while the user talks: told, and the model is loaded on demand.
        let failed = block(in: speech, from: "private func dictationStreamFailed(")
        XCTAssertTrue(failed.contains("pairedMacCompute?.streamEnded(handle.macID, failure == .tooLong ? nil : failure)"))
        XCTAssertTrue(failed.contains("if handle.skipsEagerLocalModelLoad {\n            startLocalRecognition(id: id, captureMode: captureMode)"))

        // Stopped: the rest goes over and the Mac is asked; anything else is `nil`, and this
        // iPhone then reads the whole recording.
        let finish = block(in: speech, from: "private func finishDictationStream(")
        XCTAssertTrue(finish.contains("let rest = Array(samples.dropFirst(streamFedSamples))"))
        XCTAssertTrue(finish.contains("await stream.finish(appending: rest, applyPolish: true, within: deadline)"))
        XCTAssertTrue(finish.contains("_ = await stream.abandon(.timeout)"))
        XCTAssertTrue(finish.contains("guard !handle.fallsBackToDevice else { return nil }"))
        let offer = block(in: speech, from: "private func offerToPairedMac(")
        XCTAssertTrue(offer.contains("guard let reading = await onDevice(), reading.hasWords else { return nil }"))
        // The live words are part of a dictation. A Mac that is still reading all of it is not
        // beaten to it by those.
        XCTAssertTrue(offer.contains("guard reading.path != .liveTranscript else {"))
        XCTAssertEqual(offer.components(separatedBy: "YapHedgedRead.run(").count - 1, 1, "completed in one place")
        // Thrown away: the Mac drops it.
        let discard = block(in: speech, from: "private func discardActiveDictation() {")
        XCTAssertTrue(discard.contains("dropDictationStream()"))
        let drop = block(in: speech, from: "private func dropDictationStream() {")
        XCTAssertTrue(drop.contains("Task { await abandoned.stream.cancel() }"))

        // Ambient and meetings: each finished utterance is offered to the Mac first, and
        // the same utterance is read here when the Mac does not answer with text.
        let transcribe = block(in: speech, from: "private func transcribe(\n        _ utterance: YapUtterance,")
        let macFirst = try XCTUnwrap(transcribe.range(of: "await transcribeOnPairedMac(utterance, isMeeting: isMeeting)"))
        let local = try XCTUnwrap(transcribe.range(of: "await transcribeWithParakeet(utterance.samples"))
        XCTAssertLessThan(macFirst.lowerBound, local.lowerBound)
        XCTAssertTrue(transcribe.contains("return await YapUtteranceRecognizer.transcribe(utterance)"))
        let onMac = block(in: speech, from: "private func transcribeOnPairedMac(_ utterance: YapUtterance, isMeeting: Bool) async -> YapMacHearing {")
        XCTAssertTrue(onMac.contains("compute.openStream(isMeeting ? .meeting : .ambient)"))
        XCTAssertTrue(onMac.contains("return await stream.finish(applyPolish: false)"))
        XCTAssertTrue(onMac.contains("compute.streamEnded(handle.macID, failure)"))
        XCTAssertTrue(onMac.contains("return .unread"))
        // What the Mac heard is what its pieces said (`hearing`), not `finish`'s `rawText`,
        // which macOS 0.1.85 leaves empty for Ambient and meetings. With no word from the Mac
        // at all the same utterance is read here, unless it was traffic and nobody.
        XCTAssertTrue(onMac.contains("let heard = YapThinClientStream.Outcome.text(answer).hearing"))
        XCTAssertTrue(onMac.contains("return heard"))
        XCTAssertFalse(onMac.contains("answer.rawText"), "the Mac's words were thrown away here")
        XCTAssertTrue(transcribe.contains("if case .words(let heardByMac) = onMac {\n            return heardByMac\n        }"))
        let skip = try XCTUnwrap(transcribe.range(of: "guard onMac.needsLocalRead(isMeeting: isMeeting, sounds: sounds) else {"))
        XCTAssertLessThan(skip.lowerBound, local.lowerBound)
        // The sound tagger is waited for only when the Mac read the utterance and found nothing.
        XCTAssertTrue(transcribe.contains("if onMac == .nothing {\n            let sounds = await listening.value"))

        // The Ambient tab says where the audio goes from the moment listening starts, and
        // makes no claim about the connection that is not true of it: Yap Sync is not
        // encrypted on the local network.
        let begin = block(in: speech, from: "private func beginAmbientCapture(")
        XCTAssertTrue(begin.contains("noteAmbientStreamTarget(pairedMacCompute?.streamTargetName())"))
        XCTAssertTrue(onMac.contains("noteAmbientStreamTarget(handle.macName)"))
        let tab = code(try source("Yap/Views/AmbientTabView.swift"))
        let line = block(in: tab, from: "private var streamingLine: String? {")
        XCTAssertTrue(line.contains("Streaming live audio straight to \\(mac) over your own network."))
        XCTAssertFalse(line.localizedCaseInsensitiveContains("encrypted"))
        let transport = code(try source("YapCore/Sources/YapCore/YapPeerSync.swift"))
        XCTAssertTrue(transport.contains("let parameters = NWParameters.tcp\n"))
        XCTAssertTrue(transport.contains("NWConnection(to: target, using: parameters)"))

        // The sync manager decides from the two switches, and backs off a Mac that let go.
        let manager = code(try source("Yap/Services/YapSyncManager.swift"))
        let open = block(in: manager, from: "func openThinClientStream(mode: YapComputeStreamMode) -> YapThinClientStreamHandle? {")
        XCTAssertTrue(open.contains("guard let macID = plan.streamingMacID, thinClientBackoff.allows(macID: macID),"))
        // Ambient Listening and meetings are held back by the lock whatever is allowed, both as the
        // stream is opened and before every piece of it.
        XCTAssertTrue(open.contains("let plan = thinClientPlan(for: mode)"))
        XCTAssertTrue(open.contains("transport: .remoteMac(mac, api: api, maySend: { reader.gate.allows(mac, streaming: mode) })"))
        let plan = block(in: manager, from: "func thinClientPlan(for mode: YapComputeStreamMode) -> YapThinClientPlan {")
        XCTAssertTrue(plan.contains("pairedMacs.filter { gate.allows($0, streaming: mode) }"))
        XCTAssertTrue(block(in: manager, from: "func offloadDictation(").contains("gate: { reader.gate }"))
        XCTAssertTrue(block(in: manager, from: "func setPrivacyLocked(_ isLocked: Bool) {").contains("gateReader.tell(isLocked)"))
        let ended = block(in: manager, from: "func thinClientStreamEnded(macID: UUID, failure: YapComputeFailure?) {")
        XCTAssertTrue(ended.contains("thinClientBackoff.noteFailure(failure, macID: macID)"))
        // What a Mac can do is checked again while it keeps answering, so a dictation
        // started long after Yap was opened still knows whether that Mac takes a stream.
        let wiring = code(try source("Yap/Services/YapDictationBridge.swift"))
        XCTAssertTrue(wiring.contains("remoteMac.onRoundAnswered = { [weak self] in\n            self?.sync.refreshThinClientReadiness()"))
        // The formatting models wait with the speech model.
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        XCTAssertTrue(model.contains("if sync.skipsEagerLocalModelLoad {"))
        XCTAssertTrue(model.contains("sync.refreshThinClientReadiness()"))
    }

    // MARK: - The Build

    func testEveryTargetIsVersion0187Build12() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        func values(of key: String) -> [String] {
            project.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("\(key) = ") }
                .map { String($0.dropFirst(key.count + 3).dropLast()) }
        }
        // Yap, Yap Keyboard, the widget extension, the tests, since Build 9 the locked camera
        // extension, and the share extension, Debug and Release.
        XCTAssertEqual(values(of: "MARKETING_VERSION"), Array(repeating: "0.1.88", count: 12))
        XCTAssertEqual(values(of: "CURRENT_PROJECT_VERSION"), Array(repeating: "29", count: 12))
        XCTAssertEqual(YapChangelog.latest?.label, "0.1.88 (29)")

        // Each target by its name, Debug and Release: none is left a build behind.
        for target in ["Yap", "YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture", "YapCoreTests"] {
            let opening = "/* Build configuration list for PBXNativeTarget \"\(target)\" */ = {"
            let list = try XCTUnwrap(project.range(of: opening), target)
            let end = try XCTUnwrap(project.range(of: "};", range: list.upperBound..<project.endIndex), target)
            let ids = project[list.upperBound..<end.lowerBound].components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasSuffix("/* Debug */,") || $0.hasSuffix("/* Release */,") }
                .map { String($0.prefix(24)) }
            XCTAssertEqual(ids.count, 2, target)
            for id in ids {
                let start = try XCTUnwrap(
                    project.range(of: "\t\t\(id) /* Debug */ = {") ?? project.range(of: "\t\t\(id) /* Release */ = {"),
                    "\(target) \(id)"
                )
                let close = try XCTUnwrap(project.range(of: "\n\t\t};", range: start.upperBound..<project.endIndex))
                let settings = String(project[start.upperBound..<close.lowerBound])
                XCTAssertTrue(settings.contains("isa = XCBuildConfiguration;"), "\(target) \(id)")
                XCTAssertTrue(settings.contains("MARKETING_VERSION = 0.1.88;"), "\(target) \(id)")
                XCTAssertTrue(settings.contains("CURRENT_PROJECT_VERSION = 29;"), "\(target) \(id)")
            }
        }
        XCTAssertFalse(project.contains("CURRENT_PROJECT_VERSION = 8;"))
        XCTAssertFalse(project.contains("CURRENT_PROJECT_VERSION = 9;"))
        XCTAssertFalse(project.contains("CURRENT_PROJECT_VERSION = 10;"))
        XCTAssertFalse(project.contains("CURRENT_PROJECT_VERSION = 11;"))
    }

    func testEveryNewFileIsInTheTargetItBelongsTo() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")

        /// The source files of the target called `name`.
        func sources(of name: String) throws -> Set<String> {
            let target = try XCTUnwrap(project.range(of: "/* \(name) */ = {\n\t\t\tisa = PBXNativeTarget;"))
            let phases = project[target.upperBound...]
            let phaseLine = try XCTUnwrap(phases.range(of: " /* Sources */,"))
            let phaseID = phases[..<phaseLine.lowerBound].suffix(24)
            let phase = try XCTUnwrap(project.range(of: "\(phaseID) /* Sources */ = {"))
            let end = try XCTUnwrap(project[phase.upperBound...].range(of: ");"))
            let files = project[phase.upperBound..<end.lowerBound]
            return Set(files.components(separatedBy: .newlines).compactMap { line -> String? in
                guard let open = line.range(of: "/* "), let close = line.range(of: " in Sources */") else { return nil }
                return String(line[open.upperBound..<close.lowerBound])
            })
        }
        let app = try sources(of: "Yap")
        let keyboard = try sources(of: "YapKeyboard")
        let widgets = try sources(of: "YapLiveActivity")
        let tests = try sources(of: "YapCoreTests")

        // The key deck is in the app (for the sandbox) and the keyboard, and nowhere else.
        let deck = try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent("Shared/Keyboard").path)
            .filter { $0.hasSuffix(".swift") }
        XCTAssertEqual(deck.count, 39)
        for file in deck + ["YapKeyboardView.swift"] {
            XCTAssertTrue(app.contains(file), file)
            XCTAssertTrue(keyboard.contains(file), file)
            XCTAssertFalse(widgets.contains(file), file)
        }
        // The widgets are in the widget extension only.
        let widgetFiles = try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent("YapLiveActivity/Widgets").path)
            .filter { $0.hasSuffix(".swift") }
        for file in widgetFiles {
            XCTAssertTrue(widgets.contains(file), file)
            XCTAssertFalse(app.contains(file), file)
            XCTAssertFalse(keyboard.contains(file), file)
        }
        // The Live Activity's attributes and intents are shared by the app and the widgets.
        XCTAssertTrue(app.contains("YapLiveActivityAttributes.swift"))
        XCTAssertTrue(widgets.contains("YapLiveActivityAttributes.swift"))
        XCTAssertFalse(keyboard.contains("YapLiveActivityAttributes.swift"))

        // Everything in the app's own folders is in the app, and only there.
        for folder in ["Yap/Views", "Yap/Services", "Yap/Intents"] {
            let files = try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent(folder).path)
                .filter { $0.hasSuffix(".swift") }
            for file in files {
                XCTAssertTrue(app.contains(file), "\(folder)/\(file)")
                XCTAssertFalse(keyboard.contains(file), "\(folder)/\(file)")
                XCTAssertFalse(widgets.contains(file), "\(folder)/\(file)")
            }
        }
        for file in [
            "YapChangelogView.swift", "YapWidgetReloader.swift", "YapRemoteMacSessionService.swift",
            "RemoteMacSessionBanner.swift", "KeyboardSettingsView.swift", "KeyboardSandboxView.swift",
            "KeyboardThemePickerView.swift",
            "OnboardingFlowView.swift", "ShortcutsWidgetsGuideView.swift"
        ] {
            XCTAssertTrue(app.contains(file), file)
        }

        // Build 8's tests are in the test target too, which Swift Package Manager finds
        // by itself and Xcode does not.
        var build8Tests = [
            "YapBuild8SettingsTests.swift", "YapBuild8IntegrationTests.swift", "YapRemoteMacAndChangelogTests.swift"
        ]
        for folder in ["KeyboardLayoutTouchTests", "KeyboardTextCorrectorTests"] {
            build8Tests += try FileManager.default
                .contentsOfDirectory(atPath: ios.appendingPathComponent("YapCore/Tests/YapCoreTests/\(folder)").path)
                .filter { $0.hasSuffix(".swift") }
        }
        build8Tests += try FileManager.default
            .contentsOfDirectory(atPath: ios.appendingPathComponent("YapCore/Tests/YapCoreTests").path)
            .filter { $0.hasPrefix("YapWidget") && $0.hasSuffix(".swift") }
        XCTAssertEqual(build8Tests.count, 22)
        for file in build8Tests {
            XCTAssertTrue(tests.contains(file), file)
            XCTAssertFalse(app.contains(file), file)
        }
    }

    func testSettingsListsWhatThisBuildShips() throws {
        let settings = code(try source("Yap/Views/SettingsTabView.swift"))
        let about = block(in: settings, from: "private var aboutSection: some View {")
        XCTAssertTrue(about.contains("YapChangelogSettingsLink()"))
        let link = block(in: code(try source("Yap/Views/YapChangelogView.swift")), from: "struct YapChangelogSettingsLink: View {")
        XCTAssertTrue(link.contains("YapChangelogView(runningVersion: runningVersion, runningBuild: runningBuild, tracker: tracker)"))
        XCTAssertTrue(link.contains("showUnreadDot: hasUnread"))
        XCTAssertTrue(link.contains("hasUnread = tracker.hasUnread(runningVersion: runningVersion, build: runningBuild)"))

        // Meetings first, then Ambient, and the keyboard is a page of Settings, not a tab.
        // Dictation is the second half of the Meetings tab.
        let root = code(try source("Yap/Views/YapRootView.swift"))
        let tags = [".tag(YapTab.meetings)", ".tag(YapTab.ambient)", ".tag(YapTab.chats)", ".tag(YapTab.vibes)", ".tag(YapTab.settings)"]
        let positions = try tags.map { try XCTUnwrap(root.range(of: $0)).lowerBound }
        XCTAssertEqual(positions, positions.sorted())
        XCTAssertFalse(root.contains("YapTab.keyboard"))
        XCTAssertFalse(root.contains("YapTab.dictate"))
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        XCTAssertTrue(model.contains("case \"keyboard\":\n            openSettings(.keyboard)"))

        // The guide names every control, widget and shortcut by the name the system shows.
        let guide = code(try source("Yap/Views/ShortcutsWidgetsGuideView.swift"))
        func names(_ list: String) -> [String] {
            guard let start = guide.range(of: "static let \(list): [Entry] = ["),
                  let end = guide[start.upperBound...].range(of: "\n    ]") else {
                XCTFail("\(list) is missing")
                return []
            }
            return guide[start.upperBound..<end.lowerBound].components(separatedBy: "Entry(name: \"").dropFirst().compactMap {
                $0.components(separatedBy: "\"").first
            }
        }
        // Build 9 took "Yap" off the front of each: the system lists them under Yap already.
        XCTAssertEqual(names("controls"), ["Dictate", "Record Meeting", "Ambient", "Snap Whiteboard"])
        XCTAssertEqual(names("widgets"), [
            "Yap Launchpad", "Quick Catch-Up", "Recent Dictations", "Today\u{2019}s Vibe", "Voice Rhythm",
            "Visual Notes", "Compute & Sync"
        ])
        XCTAssertEqual(names("shortcuts"), [
            "Quick Dictate", "Dictate in App", "Catch Up", "Ambient Listening", "Record Meeting", "Snap Whiteboard",
            "Set Keyboard Profile", "Reset Keyboard Profile"
        ])

        // They are the ones the extension and the app really declare.
        let controlFiles = [
            "Dictate": "YapDictateControl", "Record Meeting": "YapMeetingControl",
            "Ambient": "YapAmbientControl", "Snap Whiteboard": "YapCameraControl"
        ]
        for control in names("controls") {
            let file = "YapLiveActivity/\(try XCTUnwrap(controlFiles[control], control)).swift"
            XCTAssertTrue(code(try source(file)).contains(".displayName(\"\(control)\")"), control)
        }
        let widgetFolder = ios.appendingPathComponent("YapLiveActivity/Widgets")
        let declared = try FileManager.default.contentsOfDirectory(atPath: widgetFolder.path)
            .filter { $0.hasSuffix(".swift") }
            .map { try String(contentsOf: widgetFolder.appendingPathComponent($0), encoding: .utf8) }
            .joined(separator: "\n")
        for widget in names("widgets") {
            let straight = widget.replacingOccurrences(of: "\u{2019}", with: "'")
            XCTAssertTrue(declared.contains(".configurationDisplayName(\"\(straight)\")"), widget)
        }
        let shortcuts = code(try source("Yap/Intents/YapActionButtonIntents.swift"))
        XCTAssertEqual(shortcuts.components(separatedBy: "AppShortcut(\n").count - 1, 8)
        let shared = code(try source("Shared/YapLiveActivityAttributes.swift"))
        XCTAssertTrue(shared.contains("static let title: LocalizedStringResource = \"Ambient Listening\""))
        XCTAssertTrue(shared.contains("static let title: LocalizedStringResource = \"Record Meeting\""))
    }
}
