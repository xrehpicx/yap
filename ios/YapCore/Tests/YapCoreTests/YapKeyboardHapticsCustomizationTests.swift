import CoreGraphics
import XCTest
@testable import YapCore

/// How the keys and a swipe feel: each theme's own feel, the user's, what the switches leave of
/// either, and when a swipe is felt.
final class YapKeyboardHapticsCustomizationTests: XCTestCase {
    private func resolved(
        _ theme: YapKeyboardThemeID = .systemGlass, profile: YapKeyboardHapticProfile = .crisp,
        conditions: YapHapticConditions = YapHapticConditions(), _ change: (inout YapKeyboardPreferences) -> Void = { _ in }
    ) -> YapResolvedKeyboardHaptics {
        var preferences = YapKeyboardPreferences.default
        change(&preferences)
        return YapKeyboardTheme.resolvedHaptics(for: theme, preferences: preferences, profile: profile, conditions: conditions)
    }

    private let kinds: [YapKeyFeedbackKind] = [.character, .space, .delete, .modifier]

    // MARK: - Every Theme

    func testEveryThemeHasAFeelOfItsOwn() {
        for theme in YapKeyboardThemeID.allCases {
            let feel = YapKeyboardTheme.haptics(for: theme), name = theme.rawValue
            for value in [
                feel.click.intensity, feel.click.sharpness, feel.click.keyUpIntensity,
                feel.swipe.glideIntensity, feel.swipe.glideSharpness, feel.swipe.wordCommitIntensity
            ] {
                XCTAssertTrue((0...1).contains(value), name)
            }
            XCTAssertTrue(ClickHapticSpec.weightRange.contains(feel.click.modifierAccent), name)
            XCTAssertTrue(ClickHapticSpec.weightRange.contains(feel.click.spacebarWeight), name)
            // Something is felt of every one, and a swipe never outdoes its own word.
            XCTAssertGreaterThan(feel.click.intensity, 0.3, name)
            XCTAssertTrue(feel.swipe.enabled, name)
            XCTAssertNotEqual(feel.swipe.style, .off, name)
            XCTAssertGreaterThan(feel.swipe.wordCommitIntensity, feel.swipe.glideIntensity, name)
            XCTAssertLessThan(feel.swipe.glideIntensity, feel.click.intensity, name)
            // The key, then the swipe.
            XCTAssertEqual(feel.textureLabel.components(separatedBy: " · ").count, 2, name)
            XCTAssertTrue(feel.textureSummary.hasSuffix("."), name)
            // No preset is a theme by accident, or choosing Custom on it would say so.
            for preset in YapKeyboardHapticPreset.allCases { XCTAssertNotEqual(preset.click, feel.click, name) }
        }
        let feels = YapKeyboardThemeID.allCases.map(YapKeyboardTheme.haptics)
        XCTAssertEqual(Set(feels.map(\.click)).count, feels.count)
        XCTAssertEqual(Set(feels.map(\.swipe)).count, feels.count)
        XCTAssertEqual(Set(feels.map(\.textureLabel)).count, feels.count)
        XCTAssertEqual(Set(feels.map(\.textureSummary)).count, feels.count)
    }

    func testTheFeelGoesWithTheSurface() {
        func click(_ theme: YapKeyboardThemeID) -> ClickHapticSpec { YapKeyboardTheme.haptics(for: theme).click }
        let soft: [YapKeyboardThemeID] = [.editorialPaper, .matchaBotanical, .kyotoClay, .hhkbClassic]
        let sharp: [YapKeyboardThemeID] = [.glassBlank, .phantomGlass, .porcelainSculpt, .leicaNoctilux, .draftsmanMono]
        XCTAssertLessThan(soft.map { click($0).sharpness }.max()!, sharp.map { click($0).sharpness }.min()!)
        // Metal and keycaps are stronger than paper, leaves and glass.
        for strong in [YapKeyboardThemeID.bramsOrange, .graphiteBrass, .hhkbClassic] {
            for light in [YapKeyboardThemeID.editorialPaper, .matchaBotanical, .glassBlank] {
                XCTAssertGreaterThan(click(strong).intensity, click(light).intensity)
            }
        }
        // With no letters to look at, a key also says that it came up.
        for theme in YapKeyboardThemeID.allCases where YapKeyboardTheme.variant(theme, isDark: true).hidesLetterLegends {
            XCTAssertTrue(click(theme).keyUpEnabled, theme.rawValue)
        }
        XCTAssertTrue(click(.bramsOrange).keyUpEnabled)
    }

    // MARK: - With the Theme, or Not

    func testPickingAThemeChangesTheFeelUntilTheUserHasTheirOwn() {
        for theme in YapKeyboardThemeID.allCases {
            let felt = resolved(theme) { $0.themeID = theme }
            let feel = YapKeyboardTheme.haptics(for: theme)
            XCTAssertEqual(felt.click, feel.click)
            XCTAssertEqual(felt.swipe, feel.swipe)
            XCTAssertEqual(felt.route, .coreHaptics)
        }
        let own = YapKeyboardHapticCustomization(
            followTheme: false, click: ClickHapticSpec(intensity: 0.2, sharpness: 0.9),
            swipe: SwipeHapticSpec(style: .grain, glideIntensity: 0.7, glideSharpness: 0.1)
        )
        for theme in YapKeyboardThemeID.allCases {
            let felt = resolved(theme) { $0.haptics = own }
            XCTAssertEqual(felt.click, own.click)
            XCTAssertEqual(felt.swipe, own.swipe)
        }
        var waiting = own
        waiting.followTheme = true
        XCTAssertEqual(resolved(.kyotoClay) { $0.haptics = waiting }.click, YapKeyboardTheme.haptics(for: .kyotoClay).click)
    }

    func testTheFirstSliderStartsFromTheTheme() {
        var haptics = YapKeyboardHapticCustomization.default
        haptics.swipe.enabled = false
        XCTAssertEqual(haptics.preset, .matchTheme, "the switch for swipes does not leave the theme")
        haptics.customize(from: .bramsOrange) { $0.click.sharpness = 0.1 }
        var expected = YapKeyboardTheme.haptics(for: .bramsOrange).click
        expected.sharpness = 0.1
        XCTAssertFalse(haptics.followTheme)
        XCTAssertEqual(haptics.click, expected)
        XCTAssertEqual(haptics.swipe, YapKeyboardTheme.haptics(for: .bramsOrange).swipe.switched(false))
        // The second one starts from the first.
        haptics.customize(from: .kyotoClay) { $0.click.intensity = 0.3 }
        XCTAssertEqual(haptics.click.sharpness, 0.1)
        XCTAssertEqual(haptics.preset, .custom)

        // To the theme and back, and nothing set by hand is lost.
        let own = haptics
        haptics.select(.matchTheme, on: .kyotoClay)
        XCTAssertEqual(haptics.click(on: .kyotoClay), YapKeyboardTheme.haptics(for: .kyotoClay).click)
        haptics.select(.custom, on: .kyotoClay)
        XCTAssertEqual(haptics, own)
    }

    func testPresetsAreWhatTheySayAndReadBackAsThemselves() {
        let named = YapKeyboardHapticPreset.allCases.filter { $0 != .matchTheme && $0 != .custom }
        XCTAssertEqual(named.count, 6)
        XCTAssertEqual(Set(named.map(\.click)).count, 6)
        XCTAssertEqual(Set(named.map(\.swipe)).count, 6)
        for preset in named {
            for isOn in [true, false] {
                var haptics = YapKeyboardHapticCustomization.default
                haptics.swipe.enabled = isOn
                haptics.select(preset, on: .blank)
                XCTAssertEqual(haptics.preset, preset)
                XCTAssertEqual(haptics.swipe.enabled, isOn, "a preset leaves the switch alone")
                // From a preset, Custom starts over from the theme.
                haptics.select(.custom, on: .blank)
                XCTAssertEqual(haptics.preset, .custom)
                XCTAssertEqual(haptics.click, YapKeyboardTheme.haptics(for: .blank).click)
                XCTAssertEqual(haptics.swipe.enabled, isOn)
            }
        }
        for preset in [YapKeyboardHapticPreset.matchTheme, .custom] {
            XCTAssertNil(preset.click)
            XCTAssertNil(preset.swipe)
        }
    }

    // MARK: - Switches

    func testTheMasterSwitchSilencesEverything() {
        for followsTheme in [true, false] {
            let felt = resolved(.bramsOrange) {
                $0.hapticFeedbackEnabled = false
                $0.haptics.followTheme = followsTheme
                $0.haptics.click.keyUpEnabled = true
            }
            XCTAssertEqual(felt.route, .silent)
            for kind in kinds {
                XCTAssertNil(felt.keyDown(kind))
                XCTAssertNil(felt.keyUp(kind))
            }
            XCTAssertFalse(felt.feelsSwipe || felt.feelsKeyUp || felt.feelsTrackpad)
            XCTAssertEqual(ticks(of: felt.swipe).count, 0)
        }
    }

    func testEachSwitchIsItsOwn() {
        let keys = resolved(.bramsOrange) { $0.hapticKeyPress = false }
        XCTAssertNil(keys.keyDown(.character))
        XCTAssertNil(keys.keyDown(.space))
        XCTAssertNil(keys.keyUp(.character))
        XCTAssertNotNil(keys.keyDown(.delete))
        XCTAssertNotNil(keys.keyUp(.modifier))
        XCTAssertTrue(keys.feelsSwipe)

        let modifiers = resolved(.bramsOrange) { $0.hapticModifiers = false }
        XCTAssertNotNil(modifiers.keyDown(.character))
        XCTAssertNil(modifiers.keyDown(.modifier))
        XCTAssertNil(modifiers.keyDown(.delete))

        XCTAssertFalse(resolved { $0.hapticTrackpad = false }.feelsTrackpad)
        XCTAssertTrue(resolved().feelsTrackpad)

        for followsTheme in [true, false] {
            let swipe = resolved {
                $0.haptics.followTheme = followsTheme
                $0.haptics.swipe.enabled = false
            }
            XCTAssertFalse(swipe.feelsSwipe)
            XCTAssertEqual(ticks(of: swipe.swipe).count, 0)
            XCTAssertNotNil(swipe.keyDown(.character))
        }
        let nothing = resolved {
            $0.hapticKeyPress = false
            $0.hapticModifiers = false
            $0.haptics.swipe.enabled = false
        }
        XCTAssertEqual(nothing.route, .silent)
        XCTAssertTrue(nothing.feelsTrackpad)
    }

    func testHapticStrengthTurnsTheThemeUpOrDownAndLeavesWhatWasSetByHand() throws {
        let feel = YapKeyboardTheme.haptics(for: .nordicSlate)
        let whisper = resolved(.nordicSlate, profile: .whisper), firm = resolved(.nordicSlate, profile: .mechanical)
        XCTAssertLessThan(whisper.click.intensity, feel.click.intensity)
        XCTAssertGreaterThan(firm.click.intensity, feel.click.intensity)
        XCTAssertLessThan(whisper.swipe.wordCommitIntensity, firm.swipe.wordCommitIntensity)
        XCTAssertEqual(whisper.click.sharpness, feel.click.sharpness, "stone stays stone")
        for theme in YapKeyboardThemeID.allCases {
            XCTAssertLessThanOrEqual(try XCTUnwrap(resolved(theme, profile: .mechanical).keyDown(.modifier)).intensity, 1)
        }
        let own: (inout YapKeyboardPreferences) -> Void = { $0.haptics.followTheme = false }
        XCTAssertEqual(resolved(profile: .whisper, own), resolved(profile: .mechanical, own))
        XCTAssertEqual(resolved(profile: .off).route, .silent)
        XCTAssertEqual(resolved(profile: .off, own).route, .silent)
    }

    /// The value an earlier Yap saved with the settings' tuning, where the keyboard never looked.
    func testASavedHapticStrengthIsWhatTheKeysFeelLike() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-strength-\(UUID().uuidString)")
        let suite = folder.lastPathComponent
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
        XCTAssertEqual(store.loadHapticStrength(), .crisp, "nothing saved, and the theme is felt as it was made")
        let theme = YapKeyboardTheme.haptics(for: .nordicSlate).click.intensity
        // As it stands in the file of who has it. The first two are by the names they had once.
        for (word, share) in [("soft", 0.7), ("rigid", 1.2), ("whisper", 0.7), ("crisp", 1), ("mechanical", 1.2), ("off", 0)] {
            let saved = #"{"customFeel":{"hapticProfile":"\#(word)","keyPopScale":1.05,"soundLevelTrim":0},"overrides":{"feelOverride":"custom"}}"#
            try Data(saved.utf8).write(to: store.containerURL.appendingPathComponent("\(YapSharedStore.settingsTuningKey).json"))
            let felt = resolved(.nordicSlate, profile: store.loadHapticStrength())
            XCTAssertEqual(felt.click.intensity, theme * share, accuracy: 0.001, word)
            XCTAssertEqual(felt.route == .silent, word == "off", word)
        }
        // What Settings shows is what is felt, with every deck, chosen or brought along by it.
        for deck in YapHardwareDeckStyle.allCases {
            var state = YapSettingsState.defaults
            state.selectDeck(deck)
            for strength in [nil] + YapKeyboardHapticProfile.allCases.map(Optional.some) {
                if let strength { state.hapticStrength = strength }
                XCTAssertTrue(store.saveSettings(state.settings))
                XCTAssertTrue(store.saveSettingsTuning(state.tuning))
                XCTAssertEqual(store.loadHapticStrength(), state.hapticStrength, "\(deck)")
                if let strength { XCTAssertEqual(state.hapticStrength, strength) }
            }
            state.resetHapticStrength()
            XCTAssertFalse(state.isHapticStrengthChanged)
            XCTAssertTrue(state.overrides.isFollowingDeck, "\(deck)")
        }
    }

    func testLowPowerAndNoCoreHapticsFallBackToTheGenerators() throws {
        XCTAssertEqual(resolved(conditions: YapHapticConditions(supportsCoreHaptics: false)).route, .generators)
        let low = resolved(.leicaNoctilux, conditions: YapHapticConditions(isLowPowerMode: true))
        XCTAssertEqual(low.route, .generators)
        XCTAssertEqual(low.swipe.cadence, .sparse)
        let tap = try XCTUnwrap(low.keyDown(.character))
        XCTAssertEqual(tap.fallbackStyle, .rigid)
        XCTAssertGreaterThan(tap.fallbackIntensity, tap.intensity)
        XCTAssertLessThanOrEqual(tap.fallbackIntensity, 1)
        // Off is off, whatever the iPhone can do.
        XCTAssertEqual(resolved(conditions: YapHapticConditions(isLowPowerMode: true)) { $0.hapticFeedbackEnabled = false }.route, .silent)
    }

    // MARK: - Keys

    func testSpaceIsDeeperAndFunctionKeysStronger() throws {
        func felt(_ change: @escaping (inout ClickHapticSpec) -> Void = { _ in }) -> YapResolvedKeyboardHaptics {
            resolved {
                $0.haptics.followTheme = false
                $0.haptics.click = ClickHapticSpec(intensity: 0.5, sharpness: 0.6, modifierAccent: 1.2, spacebarWeight: 1.2)
                change(&$0.haptics.click)
            }
        }
        let letter = try XCTUnwrap(felt().keyDown(.character)), space = try XCTUnwrap(felt().keyDown(.space))
        XCTAssertEqual(letter, YapHapticTap(intensity: 0.5, sharpness: 0.6, fallbackStyle: .light))
        XCTAssertGreaterThan(space.intensity, letter.intensity)
        XCTAssertLessThan(space.sharpness, letter.sharpness)
        XCTAssertGreaterThan(try XCTUnwrap(felt().keyDown(.modifier)).intensity, letter.intensity)
        XCTAssertEqual(felt().keyDown(.delete), felt().keyDown(.modifier))
        // Heavier is deeper.
        let heavy = try XCTUnwrap(felt { $0.spacebarWeight = 1.5 }.keyDown(.space))
        XCTAssertGreaterThan(heavy.intensity, space.intensity)
        XCTAssertLessThan(heavy.sharpness, space.sharpness)

        XCTAssertNil(felt().keyUp(.character), "a release is asked for")
        let up = try XCTUnwrap(felt { $0.keyUpEnabled = true }.keyUp(.character))
        XCTAssertLessThan(up.intensity, letter.intensity)
        // Nothing is no tap, and not a very weak one.
        XCTAssertNil(felt { $0.intensity = 0 }.keyDown(.character))
        XCTAssertNil(YapHapticTap(intensity: .nan, sharpness: 0, fallbackStyle: .soft))
        XCTAssertNil(letter.scaled(by: 0))
        XCTAssertEqual(felt { $0.intensity = 1 }.keyDown(.modifier)?.intensity, 1)
    }

    func testAReleaseIsLeftOutBesideAnotherPress() {
        var gate = YapKeyUpHapticGate()
        XCTAssertTrue(gate.allowsKeyUp(at: 0))
        gate.keyWentDown(at: 1)
        XCTAssertFalse(gate.allowsKeyUp(at: 1.02))
        XCTAssertTrue(gate.allowsKeyUp(at: 1.08))
        gate.keyWentDown(at: 1.07)
        XCTAssertFalse(gate.allowsKeyUp(at: 1.08), "the other thumb has just come down")
    }

    func testOnlyAFingerThatPressedAKeyIsFeltLifting() {
        XCTAssertEqual(YapTouchRole.character.releaseFeedback, .character)
        XCTAssertEqual(YapTouchRole.spacebar(isTrackpad: false).releaseFeedback, .space)
        XCTAssertEqual(YapTouchRole.backspace.releaseFeedback, .delete)
        XCTAssertEqual(YapTouchRole.shiftChord.releaseFeedback, .modifier)
        XCTAssertEqual(YapTouchRole.action(YapKeyID("fn:return")).releaseFeedback, .modifier)
        for role in [YapTouchRole.glide, .spacebar(isTrackpad: true), .backspaceSweep, .alternatePicker, .action(.mic)] {
            XCTAssertNil(role.releaseFeedback, "\(role)")
        }
    }

    // MARK: - Saved

    func testPreferencesSavedBeforeThisReadAsTheThemes() throws {
        let old = try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data("""
        {"hapticFeedbackEnabled":true,"hapticKeyPress":false,"themeID":"kyotoClay","glideTyping":false,
         "customization":{"craft":{"patinaEnabled":true}},"dictionaryResetGeneration":2}
        """.utf8))
        XCTAssertEqual(old.haptics, .default)
        XCTAssertTrue(old.haptics.followTheme)
        XCTAssertTrue(old.haptics.swipe.enabled)
        // And nothing they had chosen has moved.
        XCTAssertFalse(old.hapticKeyPress)
        XCTAssertEqual(old.themeID, .kyotoClay)
        XCTAssertFalse(old.glideTyping)
        XCTAssertTrue(old.customization.craft.patinaEnabled)
        XCTAssertEqual(old.dictionaryResetGeneration, 2)
        // What nobody changed is not written.
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        XCTAssertNil(written["haptics"])
    }

    func testWhatIsSetIsKeptAndReset() throws {
        var preferences = YapKeyboardPreferences.default
        preferences.haptics.select(.typewriterSnap, on: .systemGlass)
        preferences.haptics.swipe.enabled = false
        let back = try JSONDecoder().decode(YapKeyboardPreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertEqual(back, preferences)
        XCTAssertEqual(YapKeyboardRuntimeSettings(preferences: back).haptics, preferences.haptics)
        XCTAssertFalse(back.isAtDefaults)
        XCTAssertEqual(back.resettingSettings().haptics, .default)

        var state = YapSettingsState.defaults
        state.keyboard.haptics = preferences.haptics
        let changed = state
        XCTAssertEqual(YapSettingsCatalog.shown.changedCount(for: .keyboard, in: state, comparedTo: .defaults), 1)
        let undo = try XCTUnwrap(YapSettingsCatalog.shown.reset(page: .keyboard, in: &state, to: .defaults))
        XCTAssertEqual(state, .defaults)
        XCTAssertTrue(undo.undo(in: &state))
        XCTAssertEqual(state, changed)
    }

    func testWhatIsOutOfRangeOrUnreadableCostsOnlyItself() throws {
        let read = try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data("""
        {"keyboardClicks":false,"haptics":{"followTheme":false,
          "click":{"intensity":7,"sharpness":-2,"keyUpEnabled":"yes","modifierAccent":9,"spacebarWeight":0,"fallbackStyle":"velcro"},
          "swipe":{"style":"rubber","glideIntensity":-1,"glideSharpness":0.4,"cadence":"frantic","wordCommitIntensity":3}}}
        """.utf8))
        XCTAssertFalse(read.keyboardClicks)
        XCTAssertFalse(read.haptics.followTheme)
        XCTAssertEqual(read.haptics.click, ClickHapticSpec(
            intensity: 1, sharpness: 0, keyUpEnabled: false, modifierAccent: 1.5, spacebarWeight: 0.5, fallbackStyle: .light))
        XCTAssertEqual(read.haptics.swipe, SwipeHapticSpec(
            style: .silky, glideIntensity: 0, glideSharpness: 0.4, cadence: .balanced, wordCommitIntensity: 1))
        let broken = try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data(#"{"haptics":[1],"slideChords":false}"#.utf8))
        XCTAssertEqual(broken.haptics, .default)
        XCTAssertFalse(broken.slideChords)

        // As it is changed, too.
        var click = ClickHapticSpec.default
        click.intensity = 4
        click.sharpness = .nan
        click.spacebarWeight = -3
        XCTAssertEqual(click.intensity, 1)
        XCTAssertEqual(click.sharpness, ClickHapticSpec.default.sharpness)
        XCTAssertEqual(click.spacebarWeight, 0.5)
    }

    // MARK: - Swipes

    private struct Tick { var time: TimeInterval; var point: CGPoint; var tap: YapHapticTap }

    /// A straight swipe over keys 33 points wide, sampled at 120 Hz.
    private func ticks(of spec: SwipeHapticSpec, speed: Double = 500, length: Double = 330) -> [Tick] {
        var ticker = YapSwipeHapticTicker(spec: spec)
        ticker.began(at: .zero, key: YapKeyID("k0"), time: 0, now: 0)
        var found: [Tick] = []
        for step in 1...max(1, Int(length / speed * 120)) {
            let time = Double(step) / 120, point = CGPoint(x: speed * time, y: 0)
            if let tap = ticker.moved(to: point, key: YapKeyID("k\(Int(point.x / 33))"), time: time, now: time) {
                found.append(Tick(time: time, point: point, tap: tap))
            }
        }
        return found
    }

    private func spec(_ style: YapSwipeHapticStyle, _ cadence: YapSwipeHapticCadence = .balanced) -> SwipeHapticSpec {
        SwipeHapticSpec(style: style, glideIntensity: 0.5, glideSharpness: 0.5, cadence: cadence, wordCommitIntensity: 0.8)
    }

    func testTicksNeverComeCloserThanTheCadence() {
        for style in YapSwipeHapticStyle.allCases {
            for cadence in YapSwipeHapticCadence.allCases {
                for speed in [80.0, 500, 1_500, 5_000] {
                    let found = ticks(of: spec(style, cadence), speed: speed, length: 1_200)
                    for (first, second) in zip(found, found.dropFirst()) {
                        XCTAssertGreaterThanOrEqual(second.time - first.time, cadence.minimumInterval - 1e-9, "\(style) \(speed)")
                        XCTAssertGreaterThanOrEqual(second.point.x - first.point.x, cadence.minimumTravel - 1e-9, "\(style) \(speed)")
                    }
                }
            }
        }
        XCTAssertGreaterThanOrEqual(YapSwipeHapticCadence.allCases.map(\.minimumInterval).min()!, 0.04)
        // Closer together is more of them, and none is so fast that it is a buzz.
        let counts = [YapSwipeHapticCadence.sparse, .balanced, .dense].map { ticks(of: spec(.grain, $0)).count }
        XCTAssertEqual(counts, counts.sorted())
        XCTAssertLessThan(counts[0], counts[2])
        XCTAssertGreaterThan(counts[0], 0)
    }

    func testAFastSwipeIsThinnerAndLighter() throws {
        let slow = ticks(of: spec(.grain, .dense), speed: 400, length: 400)
        let fast = ticks(of: spec(.grain, .dense), speed: 3_000, length: 3_000)
        // Both take a second.
        XCTAssertLessThan(fast.count, slow.count)
        XCTAssertLessThan(try XCTUnwrap(fast.last).tap.intensity, try XCTUnwrap(slow.last).tap.intensity)
    }

    func testEachStyleIsFeltWhereItSays() {
        XCTAssertEqual(ticks(of: spec(.off)).count, 0)
        XCTAssertEqual(ticks(of: spec(.commitOnly)).count, 0)
        XCTAssertEqual(ticks(of: spec(.silky)).count, 0, "nothing turns on a straight line")
        XCTAssertGreaterThan(ticks(of: spec(.grain)).count, 5)
        // On the keys: each tick is the first sample past an edge.
        let detents = ticks(of: spec(.detent), speed: 300)
        XCTAssertGreaterThan(detents.count, 5)
        for tick in detents { XCTAssertLessThan(tick.point.x.truncatingRemainder(dividingBy: 33), 3) }
    }

    /// Right, then down, then right again.
    private func corners(_ style: YapSwipeHapticStyle) -> [YapHapticTap] {
        var ticker = YapSwipeHapticTicker(spec: spec(style))
        ticker.began(at: .zero, key: nil, time: 0, now: 0)
        var point = CGPoint.zero, time = 0.0
        return [(1.0, 0.0), (0, 1), (1, 0)].flatMap { way in
            (0..<30).compactMap { _ -> YapHapticTap? in
                point.x += way.0 * 4
                point.y += way.1 * 4
                time += 1.0 / 120
                return ticker.moved(to: point, key: nil, time: time, now: time)
            }
        }
    }

    func testCornersAreFelt() throws {
        XCTAssertEqual(corners(.silky).count, 2)
        XCTAssertEqual(corners(.commitOnly).count, 0)
        let pulse = try XCTUnwrap(corners(.detent).first)
        XCTAssertGreaterThan(pulse.intensity, try XCTUnwrap(ticks(of: spec(.detent)).first).tap.intensity, "a turn outdoes a key")
    }

    func testAFingerThatTremblesOnAnEdgeIsNotFelt() {
        for style in YapSwipeHapticStyle.allCases {
            var ticker = YapSwipeHapticTicker(spec: spec(style, .dense))
            ticker.began(at: CGPoint(x: 33, y: 0), key: YapKeyID("a"), time: 0, now: 0)
            for step in 1...600 {
                let time = Double(step) / 120
                let isLeft = step.isMultiple(of: 2)
                XCTAssertNil(ticker.moved(
                    to: CGPoint(x: isLeft ? 31 : 35, y: 0), key: YapKeyID(isLeft ? "a" : "b"), time: time, now: time), "\(style)")
            }
        }
    }

    /// After a busy moment the system hands over what it kept, all in one go.
    func testPointsThatComeAtOnceAreOneTick() {
        var ticker = YapSwipeHapticTicker(spec: spec(.grain, .dense))
        ticker.began(at: .zero, key: nil, time: 0, now: 0)
        let taps = (1...60).compactMap { step -> YapHapticTap? in
            let time = Double(step) / 120
            return ticker.moved(to: CGPoint(x: Double(step) * 5, y: 0), key: nil, time: time, now: 0.5)
        }
        XCTAssertEqual(taps.count, 1)
    }

    func testAWordIsFeltOnceAndACancelledSwipeNotAtAll() {
        var ticker = YapSwipeHapticTicker(spec: spec(.silky))
        XCTAssertNil(ticker.committed(), "there was no swipe")
        ticker.began(at: .zero, key: nil, time: 0, now: 0)
        XCTAssertEqual(ticker.committed()?.intensity, 0.8)
        XCTAssertNil(ticker.committed())
        XCTAssertNil(ticker.moved(to: CGPoint(x: 300, y: 300), key: nil, time: 1, now: 1))

        ticker.began(at: .zero, key: nil, time: 2, now: 2)
        ticker.cancelled()
        XCTAssertFalse(ticker.isActive)
        XCTAssertNil(ticker.committed())

        // Each is felt however short the swipe, and only where something is to be felt.
        for style in YapSwipeHapticStyle.allCases {
            ticker = YapSwipeHapticTicker(spec: spec(style))
            ticker.began(at: .zero, key: nil, time: 0, now: 0)
            XCTAssertEqual(ticker.committed() == nil, style == .off, "\(style)")
        }
        ticker = YapSwipeHapticTicker(spec: spec(.grain).switched(false))
        ticker.began(at: .zero, key: nil, time: 0, now: 0)
        XCTAssertFalse(ticker.isActive)
        ticker = YapSwipeHapticTicker(spec: spec(.grain))
        ticker.began(at: CGPoint(x: CGFloat.nan, y: 0), key: nil, time: 0, now: 0)
        XCTAssertFalse(ticker.isActive)
    }

    func testAHomeKeyHoldsTheNextTickBack() {
        var ticker = YapSwipeHapticTicker(spec: spec(.grain, .dense))
        ticker.began(at: .zero, key: nil, time: 0, now: 0)
        ticker.gaveWay(at: 0.09)
        XCTAssertNil(ticker.moved(to: CGPoint(x: 30, y: 0), key: nil, time: 0.1, now: 0.1))
        XCTAssertNotNil(ticker.moved(to: CGPoint(x: 50, y: 0), key: nil, time: 0.2, now: 0.2))
    }

    // MARK: - Sources

    /// Haptics know which key came after which, for as long as a finger is down. None of it is
    /// written anywhere.
    func testNothingIsLoggedAndNothingElseIsImported() throws {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = ios.appendingPathComponent("YapCore/Sources/YapCore/Keyboard/Haptics")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertEqual(files.count, 4)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for line in source.split(separator: "\n") where line.hasPrefix("import ") {
                XCTAssertTrue(["import Foundation", "import CoreGraphics"].contains(line), file.lastPathComponent)
            }
        }
        let shared = ["YapKeyboardFeedback.swift", "YapCoreHapticsEngine.swift"].map { ios.appendingPathComponent("Shared/Keyboard/\($0)") }
        for file in files + shared {
            let source = try String(contentsOf: file, encoding: .utf8)
            for token in ["print(", "NSLog(", "os_log(", "Logger(", "yapLog(", "YapDiagnosticLog"] {
                XCTAssertFalse(source.contains(token), "\(file.lastPathComponent) \(token)")
            }
        }
    }
}

// MARK: - The Engine for Typing

@MainActor
final class YapTypingHapticPlayerTests: XCTestCase {
    private final class Engine: YapTactileEngine {
        var onStop: (() -> Void)?
        var answer: ((YapTactileStart) -> Void)?
        var played: [[YapTactileNote]] = []
        var fail: (() -> Void)?
        var stops = 0

        func start(_ completion: @escaping @MainActor (YapTactileStart) -> Void) { answer = completion }
        func play(_ notes: [YapTactileNote], onFailure: @escaping @MainActor () -> Void) {
            played.append(notes)
            fail = onFailure
        }
        func stop() { stops += 1 }
    }

    private var engines: [Engine] = []
    private var fallen: [YapHapticTap] = []
    private var clock: TimeInterval = 0
    private var later: [(at: TimeInterval, work: @MainActor () -> Void)] = []
    private let tap = YapHapticTap(intensity: 0.5, sharpness: 0.4, fallbackStyle: .light)!

    private func player() -> YapTypingHapticPlayer {
        YapTypingHapticPlayer(
            makeEngine: {
                self.engines.append(Engine())
                return self.engines[self.engines.count - 1]
            },
            fallback: { self.fallen.append($0) },
            now: { self.clock },
            after: { self.later.append((self.clock + $0, $1)) }
        )
    }

    private func advance(to time: TimeInterval) {
        while let next = later.filter({ $0.at <= time }).min(by: { $0.at < $1.at }) {
            later.remove(at: later.firstIndex { $0.at == next.at }!)
            clock = next.at
            next.work()
        }
        clock = time
    }

    func testAKeyNeverWaitsForAnEngine() {
        let player = player()
        player.play(tap)
        XCTAssertEqual(fallen, [tap])
        XCTAssertEqual(engines.count, 1, "it is asked for with the first key")
        player.play(tap)
        XCTAssertEqual(fallen.count, 2)
        XCTAssertEqual(engines.count, 1)
        engines[0].answer?(.started)
        player.play(tap)
        XCTAssertEqual(fallen.count, 2, "each is played once")
        XCTAssertEqual(engines[0].played, [[tap.note]])
    }

    func testAnEngineGoesWhenNobodyTypes() {
        let player = player()
        player.wake()
        engines[0].answer?(.started)
        advance(to: 6)
        player.play(tap)
        advance(to: 15)
        XCTAssertTrue(player.holdsEngine, "nine seconds after a key")
        XCTAssertEqual(later.count, 1, "one look at a time")
        advance(to: 17)
        XCTAssertFalse(player.holdsEngine)
        XCTAssertEqual(engines[0].stops, 1)
        player.play(tap)
        XCTAssertEqual(engines.count, 2)
        player.rest()
        XCTAssertFalse(player.holdsEngine)
        // One that answers after it was let go of is stopped, and not used.
        engines[1].answer?(.started)
        XCTAssertFalse(player.holdsEngine)
        XCTAssertGreaterThan(engines[1].stops, 0)
    }

    func testNoCoreHapticsIsAskedOnce() {
        let player = player()
        player.wake()
        engines[0].answer?(.unsupported)
        XCTAssertFalse(player.supportsHaptics)
        for _ in 0..<5 { player.play(tap) }
        XCTAssertEqual(engines.count, 1)
        XCTAssertEqual(fallen.count, 5)
    }

    func testAnEngineThatFailsIsGivenUpOn() {
        let player = player()
        player.wake()
        engines[0].answer?(.started)
        player.play(tap)
        engines[0].fail?()
        XCTAssertEqual(fallen, [tap], "it is felt all the same")
        XCTAssertFalse(player.holdsEngine)
        engines[0].fail?()
        XCTAssertEqual(fallen.count, 1)
        player.play(tap)
        engines[1].answer?(.failed)
        player.play(tap)
        XCTAssertEqual(engines.count, 2)
        // The keyboard comes up again: it may have been a bad moment.
        player.rest()
        player.wake()
        XCTAssertEqual(engines.count, 3)
        // Taken away by the system, it is asked for again.
        engines[2].answer?(.started)
        engines[2].onStop?()
        XCTAssertFalse(player.holdsEngine)
        player.play(tap)
        XCTAssertEqual(engines.count, 4)
    }
}
