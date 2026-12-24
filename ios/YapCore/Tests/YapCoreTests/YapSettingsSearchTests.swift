import XCTest
@testable import YapCore

/// What Settings shows and searches: that nothing real is missing from it, that every result
/// leads to a row that is there, and what the keyboard's presets change.
final class YapSettingsSearchTests: XCTestCase {
    private let shown = YapSettingsCatalog.shown
    private let defaults = YapSettingsState.defaults

    private func first(_ query: String) -> String? { shown.search(query: query).first?.id }

    // MARK: - Search

    func testSearchFindsTheKeySettings() {
        let expected = [
            "swipe trail color": "keyboard.trailColor",
            "swipe trail": "keyboard.trailColor",
            "glide colour": "keyboard.trailColor",
            "privacy lock": "privacy.lock",
            "face id": "privacy.lock",
            "keyboard preset": "keyboard.presets",
            "as typed": "keyboard.presets",
            "hardware set": "look.set",
            "hardware deck": "look.deck",
            "glass blank": "keyboard.theme",
            "top bar dictation": "keyboard.mode",
            "sound pack": "sound.pack",
            "ambient": "page.ambient",
            "vibes": "page.vibes",
            "keyboard": "page.keyboard",
            "mac compute": "mac.compute",
            "thin client": "mac.compute.streaming",
            "bottom dock": "keyboard.blendDock",
            "haptics": "keyboard.haptics",
            "theme haptics": "keyboard.hapticTexture",
            "match theme haptics": "keyboard.hapticTexture",
            "crisp glass": "keyboard.hapticTexture",
            "swipe haptic": "keyboard.swipeHaptics",
            "swipe haptics": "keyboard.swipeHaptics",
            "click haptic": "keyboard.clickHaptics",
            "haptic sharpness": "keyboard.hapticSharpness",
            "haptic strength": "keyboard.feel.haptic",
            "word commit": "keyboard.wordCommit",
            "cadence": "keyboard.swipeCadence",
            "whats new": "about.whatsNew",
            "reset keyboard settings": "keyboard.resetSettings"
        ]
        for (query, id) in expected { XCTAssertEqual(first(query), id, query) }
        XCTAssertEqual(Set(shown.search(query: "match deck", limit: 3).map(\.id)), ["sound.pack", "keyboard.theme", "look.set"])
        XCTAssertTrue(shown.search(query: "mac sync", limit: 3).contains { $0.id == "mac.autoSync" })
        for color in YapGlideTrailColor.presets where color != .themeAccent {
            XCTAssertTrue(shown.search(query: color.title).contains { $0.id == "keyboard.trailColor" }, color.title)
        }
    }

    /// Keyboard Studio is deep, and search is the short way in.
    func testSearchFindsTheStudio() throws {
        let expected = [
            "keyboard studio": "studio",
            "reed": "studio.reed",
            "colemak": "studio.letterLayout",
            "dvorak": "studio.letterLayout",
            "patina": "studio.patina",
            "thumb arc": "studio.thumbArc",
            "blank canvas": "studio.canvas",
            "darkroom": "studio.darkroom",
            "whisper dots": "studio.trailStyle",
            "key wake": "studio.trailStyle",
            "tone dial": "studio.toneDial",
            "proof strip": "studio.proofStrip"
        ]
        for (query, id) in expected { XCTAssertEqual(first(query), id, query) }
        // A shape of keycap, a trail, a line on the canvas and one on Space.
        let hairlines = Set(shown.search(query: "hairline").map(\.id))
        XCTAssertTrue(hairlines.isSuperset(of: ["studio.profile", "studio.trailStyle", "studio.canvas", "studio.spacebar"]))
        let arc = try XCTUnwrap(shown.search(query: "thumb arc").first)
        XCTAssertEqual(arc.location, "Keyboard · Ergonomics, Reed & Layouts")
    }

    /// What is changed in the Studio is counted, reset and brought back like any other setting.
    func testTheStudiosSettingsResetAndComeBack() throws {
        var state = defaults
        state.keyboard.customization.craft.profile = .pbtDish
        state.keyboard.customization.craft.legendStyle = .sidePrint
        state.keyboard.customization.layout.alphaLayout = .colemakDH
        state.keyboard.customization.layout.leftOfSpace = .emoji
        state.keyboard.customization.commandBar.move(.toneDial, to: 0)
        state.keyboard.customization.commandBar.set(.toneDial, isOn: true)
        state.keyboard.customization.fields.darkroom.isEnabled = true
        let changed = state
        XCTAssertEqual(shown.changedCount(for: .keyboard, in: state, comparedTo: defaults), 6)
        let undo = try XCTUnwrap(shown.reset(page: .keyboard, in: &state, to: defaults))
        XCTAssertEqual(state, defaults)
        XCTAssertTrue(undo.undo(in: &state))
        XCTAssertEqual(state, changed)
    }

    func testSearchReadsTheLineUnderTheTitle() throws {
        let trail = try XCTUnwrap(shown.search(query: "swipe trail color").first)
        XCTAssertEqual(trail.location, "Keyboard · Theme")
        let caps = try XCTUnwrap(shown.search(query: "caps lock").first)
        XCTAssertEqual(caps.location, "Keyboard › Fine-Tune · Typing & Autocorrect")
        XCTAssertEqual(shown.search(query: "keyboard").first?.location, "Settings")
        // By the heading alone, and by the heading with a word of the title.
        XCTAssertTrue(shown.search(query: "audio intelligence").contains { $0.id == "vibes.moods" })
        XCTAssertEqual(first("fine-tune caps"), "keyboard.capsLock")
    }

    /// A row in Settings that does nothing is worse than none. When the keyboard starts to read
    /// one of these, this fails, and the row can be shown.
    func testWhatTheKeyboardDoesNotReadIsNotShown() throws {
        for id in YapSettingsCatalog.notReadByTheKeyboard {
            XCTAssertNotNil(YapSettingsCatalog.registry.setting(id: id), id)
            XCTAssertNil(shown.setting(id: id), id)
            XCTAssertNil(YapSettingsCatalog.target(for: id), id)
        }
        for folder in ["Shared", "YapKeyboard"] {
            for file in try swiftFiles(in: folder) {
                let text = try String(contentsOf: file, encoding: .utf8)
                for name in ["loadSettingsTuning", "YapSettingsState(", "feelTuning", "autocorrectTuning", "glideTrailWidth"] {
                    XCTAssertFalse(text.contains(name), "\(file.lastPathComponent) reads \(name)")
                }
            }
        }
    }

    // MARK: - Nothing Missing

    /// Moves each saved value off its default, and looks for a row of Settings that noticed.
    func testEveryKeyboardPreferenceIsInTheCatalog() throws {
        let saved = try XCTUnwrap(try object(YapKeyboardPreferences.default))
        let other: [String: Any] = [
            "defaultDeckMode": YapKeyboardDeckMode.voice.rawValue,
            "themeID": YapKeyboardThemeID.glassBlank.rawValue,
            "themeAppearance": YapKeyboardThemeAppearance.dark.rawValue,
            "glideTrailColor": YapGlideTrailColor.ocean.storageValue,
            "backspaceSwipeSensitivity": 1.6,
            "dragAnimationStyle": YapDragAnimationStyle.beads.rawValue
        ]
        var checked = 0
        for (key, value) in saved where !key.hasPrefix("dictionaryReset") {
            var changed = saved
            changed[key] = try XCTUnwrap(other[key] ?? (value as? Bool).map { !$0 }, "\(key) needs a value to try")
            let keyboard = try JSONDecoder().decode(
                YapKeyboardPreferences.self, from: JSONSerialization.data(withJSONObject: changed))
            XCTAssertNotEqual(keyboard, .default, key)
            let state = YapSettingsState(settings: YapSettings(), keyboard: keyboard, tuning: nil)
            XCTAssertEqual(shown.changedCount(for: .keyboard, in: state, comparedTo: defaults), 1, key)
            checked += 1
        }
        XCTAssertEqual(checked, YapKeyboardPreferences.userConfigurableCount)
    }

    func testEverySwitchInSettingsIsInTheCatalog() throws {
        // Not rows of Settings: what is running or paired just now, and the older copy of a
        // keyboard preference. And the four in `YapSettingsCatalog.notBuiltYet`.
        let elsewhere: Set = [
            "ambientListeningEnabled", "macCompanionConnected", "autoListenOnKeyboardAppear",
            "glimpseEnabled", "snapContextEnabled", "snapPasteEnabled", "dayChordEnabled"
        ]
        let saved = try XCTUnwrap(try object(YapSettings()))
        func check(_ changed: [String: Any], _ name: String) throws {
            let settings = try JSONDecoder().decode(
                YapSettings.self, from: JSONSerialization.data(withJSONObject: changed))
            let state = YapSettingsState(settings: settings, keyboard: .default, tuning: nil)
            XCTAssertTrue(shown.settings.contains { !$0.hasSameValue(in: state, and: defaults) }, name)
        }
        for (key, value) in saved where !elsewhere.contains(key) {
            var changed = saved
            if CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(), let flag = value as? Bool {
                changed[key] = !flag
                try check(changed, key)
            } else if key == "formatting" || key == "ambientAlerts", let group = value as? [String: Any] {
                for (name, value) in group where CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() {
                    guard let flag = value as? Bool else { continue }
                    var part = group
                    part[name] = !flag
                    changed[key] = part
                    try check(changed, "\(key).\(name)")
                }
            }
        }
    }

    // MARK: - Every Result Leads Somewhere

    func testEveryRowHasATargetThatIsThere() throws {
        let ids = shown.settings.map(\.id) + shown.destinations.map(\.id)
        XCTAssertEqual(Set(ids), Set(YapSettingsCatalog.targets.keys))

        let files: [YapSettingsScreen: String] = [
            .hub: "SettingsTabView", .keyboard: "KeyboardSettingsView", .keyboardHaptics: "KeyboardHapticsCustomizerView", .dictation: "DictationSettingsView",
            .ambient: "AmbientSettingsView", .alerts: "SettingsDetailViews", .vibes: "VibesSettingsView",
            .compute: "ComputeSettingsView", .privacy: "PrivacySettingsView", .privacyLock: "YapPrivacyLockDetailView",
            .silentTyping: "YapSilentTypingSettingsView", .keyboardStudio: "YapKeyboardStudioView", .studioKeycaps: "YapStudioCraftView", .studioCanvas: "YapStudioCraftView",
            .studioErgonomics: "YapStudioDeckView", .studioCommandBar: "YapStudioDeckView", .studioVoice: "YapStudioVoiceView"
        ]
        for id in ids {
            let target = try XCTUnwrap(YapSettingsCatalog.target(for: id), id)
            guard let row = target.row else { continue }
            var page = try source("Yap/Views/\(try XCTUnwrap(files[target.screen], id)).swift")
            if page.contains("YapGhostSettingsSection(") { page += try source("Yap/Views/YapGhostViews.swift") }
            XCTAssertTrue(page.contains(".yapSettingsPage()"), "\(target.screen)")
            let prefix = "keyboard_pref_"
            let isToggle = row.hasPrefix(prefix) && page.contains("id: \"\(row.dropFirst(prefix.count))\"")
            XCTAssertTrue(isToggle || page.contains(".yapSettingRow(\"\(row)\")"), "\(id) → \(row)")
        }
    }

    func testEveryPageWithARouteIsOneTheAppKnows() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        let start = try XCTUnwrap(bridge.range(of: "enum YapSettingsRoute: String, Hashable, CaseIterable {"))
        let end = try XCTUnwrap(bridge[start.upperBound...].range(of: "var path:"))
        let cases = bridge[start.upperBound..<end.lowerBound].split(separator: "\n").compactMap { line -> String? in
            let words = line.trimmingCharacters(in: .whitespaces)
            guard words.hasPrefix("case ") else { return nil }
            return words.split(separator: "\"").dropFirst().first.map(String.init) ?? String(words.dropFirst(5))
        }
        XCTAssertEqual(Set(cases), Set(YapSettingsScreen.allCases.filter(\.hasRoute).map(\.rawValue)))
        // Each of the others is opened by the hub itself.
        let hub = try source("Yap/Views/SettingsTabView.swift")
        for screen in YapSettingsScreen.allCases where !screen.hasRoute {
            XCTAssertTrue(hub.contains("case .\(screen):") || hub.contains("target.screen == .\(screen)"), "\(screen)")
        }
    }

    func testFineTuneIsWhereTheCatalogSaysItIs() throws {
        let files: [YapSettingsPage: String] = [
            .keyboard: "KeyboardSettingsView", .dictation: "DictationSettingsView", .ambientAndMeetings: "AmbientSettingsView"
        ]
        for page in YapSettingsPage.allCases {
            let rows = shown.settings(on: page, tier: .fineTune).compactMap { YapSettingsCatalog.target(for: $0.id)?.row }
            guard let file = files[page] else {
                XCTAssertTrue(rows.isEmpty, "\(page)")
                continue
            }
            let text = try source("Yap/Views/\(file).swift")
            let start = try XCTUnwrap(text.range(of: "YapFineTuneSection(page: .\(page)) {"))
            let end = try XCTUnwrap(text[start.upperBound...].range(of: "} footer: {"))
            let section = text[start.upperBound..<end.lowerBound]
            func isIn(_ part: some StringProtocol, _ row: String) -> Bool {
                part.contains("(\"\(row)\")") || part.contains("id: \"\(row.replacingOccurrences(of: "keyboard_pref_", with: ""))\"")
            }
            for row in rows {
                XCTAssertTrue(isIn(section, row), row)
                XCTAssertEqual(YapSettingsCatalog.fineTunePage(ofRow: row), page, row)
            }
            for setting in shown.settings(on: page, tier: .primary) {
                guard let row = YapSettingsCatalog.target(for: setting.id)?.row else { continue }
                XCTAssertFalse(isIn(section, row), row)
                XCTAssertNil(YapSettingsCatalog.fineTunePage(ofRow: row), row)
            }
        }
    }

    // MARK: - Switches

    func testOnlySwitchesAreSwitches() throws {
        for id in ["privacy.lock", "keyboard.clicks", "ambient.mentionAlerts", "vibes.moods"] {
            let setting = try XCTUnwrap(shown.setting(id: id))
            XCTAssertTrue(setting.isSwitch, id)
            var state = defaults
            let before = try XCTUnwrap(setting.isOn(in: state))
            setting.setOn(!before, in: &state)
            XCTAssertEqual(setting.isOn(in: state), !before, id)
            setting.setOn(before, in: &state)
            XCTAssertEqual(state, defaults, id)
        }
        for id in ["look.deck", "keyboard.theme", "keyboard.trailColor", "dictation.keepWarm"] {
            let setting = try XCTUnwrap(shown.setting(id: id))
            XCTAssertFalse(setting.isSwitch, id)
            XCTAssertNil(setting.isOn(in: defaults))
            var state = defaults
            setting.setOn(true, in: &state)
            XCTAssertEqual(state, defaults, id)
        }
    }

    // MARK: - Keyboard Presets

    /// Nothing on it is at its default.
    private var personalized: YapKeyboardPreferences {
        var prefs = YapKeyboardPreferences(
            checkSpelling: false, enableCapsLock: false, hapticKeyPress: false, glideTyping: false,
            defaultDeckMode: .abc, themeID: .glassBlank, themeAppearance: .dark, blendWithBottomDock: false,
            glideTrailColor: .custom(hex: 0x12AB34))
        prefs = prefs.resettingDictionary(now: Date(timeIntervalSince1970: 1_800_000_000))
        return prefs
    }

    func testAPresetIsActiveOnceAppliedAndCustomWhenASwitchMoves() {
        XCTAssertEqual(YapKeyboardPreset.active(in: .default), .standard)
        for preset in YapKeyboardPreset.allCases {
            for path in YapKeyboardPreset.governed {
                var prefs = personalized
                preset.apply(to: &prefs)
                XCTAssertEqual(YapKeyboardPreset.active(in: prefs), preset)
                prefs[keyPath: path].toggle()
                XCTAssertNotEqual(YapKeyboardPreset.active(in: prefs), preset)
                prefs[keyPath: path].toggle()
                XCTAssertEqual(YapKeyboardPreset.active(in: prefs), preset)
            }
        }
        var mixed = YapKeyboardPreferences.default
        mixed.autoCorrection = false
        XCTAssertNil(YapKeyboardPreset.active(in: mixed))
    }

    func testAPresetLeavesEverythingElseAlone() {
        for preset in YapKeyboardPreset.allCases {
            var prefs = personalized
            preset.apply(to: &prefs)
            XCTAssertEqual(prefs.glideTrailColor, .custom(hex: 0x12AB34))
            XCTAssertEqual(prefs.themeID, .glassBlank)
            // Put its own switches back, and nothing is different.
            for path in YapKeyboardPreset.governed { prefs[keyPath: path] = personalized[keyPath: path] }
            XCTAssertEqual(prefs, personalized, "\(preset)")
        }
        // Through all of them and back is where it started.
        var prefs = personalized
        for preset in YapKeyboardPreset.allCases + [.standard] { preset.apply(to: &prefs) }
        XCTAssertEqual(prefs, personalized)
    }

    // MARK: - Hardware Sets, Saved

    func testTheSetSurvivesARelaunch() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = YapSharedStore(customContainerURL: folder)
        XCTAssertNil(store.loadSettingsTuning())

        var state = defaults
        state.keyboard.glideTrailColor = .ocean
        state.settings.privacyLockEnabled = true
        state.selectSoundPack(.walnut)
        state.selectDeck(.alabaster)
        XCTAssertTrue(store.saveSettingsTuning(state.tuning))

        let next = YapSettingsState(settings: state.settings, keyboard: state.keyboard, tuning: store.loadSettingsTuning())
        XCTAssertEqual(next, state)
        XCTAssertEqual(next.overrides.detachedPieces, [.soundPack])
        XCTAssertEqual(next.keyboard.themeID, YapHardwareSet.companion(for: .alabaster).keyboardTheme)
        XCTAssertEqual(next.keyboard.glideTrailColor, .ocean)
        XCTAssertTrue(next.settings.privacyLockEnabled)
    }

    /// Each of the packs can be found, chosen apart from any deck, kept, and let go again.
    func testEverySoundPackWorksWithEveryDeck() throws {
        XCTAssertEqual(YapSoundPack.allCases.count, 12)
        for pack in YapSoundPack.allCases {
            XCTAssertTrue(shown.search(query: pack.displayName).contains { $0.id == "sound.pack" }, pack.displayName)
            for deck in YapHardwareDeckStyle.allCases {
                var state = defaults
                state.keyboard.glideTrailColor = .ocean
                state.settings.soundEffectsEnabled = false
                state.selectDeck(deck)
                let matched = state

                state.selectSoundPack(pack)
                XCTAssertFalse(state.overrides.isFollowingDeck(.soundPack))
                for other in YapHardwareDeckStyle.allCases {
                    state.selectDeck(other)
                    XCTAssertEqual(state.settings.soundPack, pack)
                    XCTAssertEqual(state.keyboard.themeID, YapHardwareSet.companion(for: other).keyboardTheme)
                }
                state.selectDeck(deck)
                let saved = try JSONDecoder().decode(YapSettingsTuning.self, from: JSONEncoder().encode(state.tuning))
                XCTAssertEqual(YapSettingsState(settings: state.settings, keyboard: state.keyboard, tuning: saved), state)

                state.selectSoundPack(nil)
                XCTAssertEqual(state.settings.soundPack, YapHardwareSet.companion(for: deck).soundPack)
                XCTAssertEqual(state, matched, "\(pack) with \(deck)")
            }
        }
    }

    // MARK: - Files

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    private func swiftFiles(in folder: String) throws -> [URL] {
        let url = ios.appendingPathComponent(folder)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty, folder)
        return files
    }

    private func object<Value: Encodable>(_ value: Value) throws -> [String: Any]? {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any]
    }
}
