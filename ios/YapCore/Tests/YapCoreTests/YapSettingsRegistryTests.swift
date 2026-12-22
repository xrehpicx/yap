import XCTest
@testable import YapCore

/// Sets, presets, and the registry that search, badges, resets and subtitles are read from.
final class YapSettingsRegistryTests: XCTestCase {
    private let registry = YapSettingsCatalog.registry
    private let defaults = YapSettingsState.defaults
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func state(
        deck: YapHardwareDeckStyle = .monolith,
        pack: YapSoundPack = .classic,
        theme: YapKeyboardThemeID = .systemGlass,
        tuning: YapSettingsTuning? = nil
    ) -> YapSettingsState {
        YapSettingsState(
            settings: YapSettings(hardwareDeckStyle: deck, soundPack: pack),
            keyboard: YapKeyboardPreferences(themeID: theme),
            tuning: tuning)
    }

    // MARK: - Sets

    func testEveryDeckHasACompanionMadeOfRealIDs() {
        XCTAssertEqual(YapHardwareSet.all.map(\.deck), YapHardwareDeckStyle.allCases)
        for set in YapHardwareSet.all {
            XCTAssertNotNil(YapSoundPack(rawValue: set.soundPackID))
            XCTAssertNotNil(YapKeyboardThemeID(rawValue: set.keyboardThemeID))
            XCTAssertTrue(YapKeyboardFeelPreset.choices.contains(set.feelPreset))
        }
        XCTAssertEqual(Set(YapHardwareSet.all.map(\.soundPackID)).count, 3)
        XCTAssertEqual(Set(YapHardwareSet.all.map(\.keyboardThemeID)).count, 3)
        XCTAssertEqual(Set(YapHardwareSet.all.map(\.feelPreset)).count, 3)
    }

    func testANewInstallFollowsTheDeckAndIsUnchanged() {
        XCTAssertTrue(defaults.overrides.isFollowingDeck)
        XCTAssertEqual(defaults.settings, YapSettings())
        XCTAssertEqual(defaults.keyboard, .default)
        XCTAssertEqual(defaults.feelPreset, .balanced)
        XCTAssertEqual(defaults.autocorrectPreset, .standard)
    }

    func testChangingTheDeckBringsItsCompanionsAlong() {
        for deck in YapHardwareDeckStyle.allCases {
            var state = defaults
            state.selectDeck(deck)
            let companion = YapHardwareSet.companion(for: deck)
            XCTAssertEqual(state.hardwareSet, companion)
            XCTAssertEqual(state.settings.soundPack, companion.soundPack)
            XCTAssertEqual(state.keyboard.themeID, companion.keyboardTheme)
            XCTAssertEqual(state.feelPreset, companion.feelPreset)
            XCTAssertTrue(state.overrides.isFollowingDeck)
        }
    }

    func testChangingOnePieceDetachesOnlyThatPiece() {
        let changes: [(YapSetPiece, (inout YapSettingsState) -> Void)] = [
            (.soundPack, { $0.selectSoundPack(.walnut) }),
            (.keyboardTheme, { $0.selectKeyboardTheme(.swissGrid) }),
            (.feel, { $0.selectFeel(.crisp) }),
            (.feel, { $0.feelTuning.keyPopScale = 1.25 })
        ]
        for (piece, change) in changes {
            var state = defaults
            change(&state)
            XCTAssertEqual(state.overrides.detachedPieces, [piece])

            let pinned = state.hardwareSet
            state.selectDeck(.alabaster)
            let companion = YapHardwareSet.companion(for: .alabaster)
            XCTAssertEqual(state.hardwareSet.soundPack, piece == .soundPack ? pinned.soundPack : companion.soundPack)
            XCTAssertEqual(
                state.hardwareSet.keyboardTheme, piece == .keyboardTheme ? pinned.keyboardTheme : companion.keyboardTheme)
            XCTAssertEqual(state.hardwareSet.feelPreset, piece == .feel ? pinned.feelPreset : companion.feelPreset)
        }
    }

    func testChoosingWhatTheDeckAlreadyHasStillPinsIt() {
        var state = defaults
        state.selectSoundPack(.classic)
        XCTAssertEqual(state.overrides.detachedPieces, [.soundPack])
        state.selectDeck(.teComposer)
        XCTAssertEqual(state.settings.soundPack, .classic)
    }

    func testMatchDeckReattachesOnePieceOrAll() {
        var state = defaults
        state.selectDeck(.teComposer)
        state.selectSoundPack(.walnut)
        state.selectKeyboardTheme(.blank)
        state.feelTuning.soundLevelTrim = -9

        state.selectSoundPack(nil)
        XCTAssertEqual(state.settings.soundPack, .detent)
        XCTAssertEqual(state.overrides.detachedPieces, [.keyboardTheme, .feel])

        state.matchDeck()
        XCTAssertTrue(state.overrides.isFollowingDeck)
        XCTAssertEqual(state.hardwareSet, .companion(for: .teComposer))
        XCTAssertEqual(state.keyboard.themeID, .bramsOrange)
        XCTAssertEqual(state.feelTuning, YapKeyboardFeelPreset.crisp.tuning)

        var overrides = YapSetOverrides(soundPackOverride: "walnut", keyboardThemeOverride: "blank", feelOverride: .soft)
        for piece in YapSetPiece.allCases {
            overrides.matchDeck(piece)
            XCTAssertTrue(overrides.isFollowingDeck(piece))
        }
        XCTAssertEqual(overrides, .none)
    }

    // MARK: - Migration

    func testMigrationNeverChangesWhatIsInEffect() {
        for deck in YapHardwareDeckStyle.allCases {
            for pack in YapSoundPack.allCases {
                for theme in YapKeyboardThemeID.allCases {
                    let migrated = state(deck: deck, pack: pack, theme: theme)
                    XCTAssertEqual(migrated.settings, YapSettings(hardwareDeckStyle: deck, soundPack: pack))
                    XCTAssertEqual(migrated.keyboard, YapKeyboardPreferences(themeID: theme))
                    XCTAssertEqual(migrated.feelTuning, .balanced)
                }
            }
        }
    }

    func testMigrationPinsWhatDiffersAndFollowsWhatMatches() {
        let migrated = state(deck: .teComposer, pack: .detent, theme: .kyotoClay)
        XCTAssertNil(migrated.overrides.soundPackOverride)
        XCTAssertEqual(migrated.overrides.keyboardThemeOverride, "kyotoClay")
        XCTAssertEqual(migrated.overrides.feelOverride, .balanced)
    }

    func testMigrationRunsOnceAndSavedOverridesWin() {
        let saved = YapSetOverrides(soundPackOverride: "walnut")
        XCTAssertEqual(
            YapSetOverrides.migrating(
                saved: saved, settings: YapSettings(soundPack: .shutter), keyboard: YapKeyboardPreferences(themeID: .blank)),
            saved)

        var state = defaults
        state.selectDeck(.alabaster)
        state.selectSoundPack(.walnut)
        state.feelTuning.keyPopScale = 1.2
        let again = YapSettingsState(settings: state.settings, keyboard: state.keyboard, tuning: state.tuning)
        XCTAssertEqual(again, state)
    }

    func testAPackChosenOutsideTheSetIsKept() {
        let loaded = state(pack: .shutter, theme: .nordicSlate, tuning: YapSettingsTuning())
        XCTAssertEqual(loaded.settings.soundPack, .shutter)
        XCTAssertEqual(loaded.overrides.soundPackOverride, "shutter")
        XCTAssertEqual(loaded.keyboard.themeID, .nordicSlate)
    }

    func testAnOverrideFromANewerBuildIsKeptAndTheDeckIsUsedMeanwhile() throws {
        let overrides = YapSetOverrides(soundPackOverride: "from-the-future", keyboardThemeOverride: "alsoNew")
        var loaded = state(deck: .alabaster, tuning: YapSettingsTuning(overrides: overrides))
        XCTAssertEqual(loaded.hardwareSet, .companion(for: .alabaster))
        XCTAssertEqual(loaded.overrides, overrides)
        XCTAssertEqual(loaded.overrides.detachedPieces, [.soundPack, .keyboardTheme])

        // A reset and its Undo put the same unknown ID back.
        let undo = registry.reset(id: "sound.pack", in: &loaded, to: defaults, at: start)
        let session = try XCTUnwrap(undo)
        XCTAssertTrue(session.undo(in: &loaded, at: start))
        XCTAssertEqual(loaded.overrides, overrides)
    }

    func testTuningSurvivesSavingAndUnreadableValues() throws {
        var state = defaults
        state.selectKeyboardTheme(.leicaNoctilux)
        state.feelTuning.hapticProfile = .rigid
        state.autocorrectTuning.glideSensitivity = 0.8
        state.glideTrailWidth = 1.5
        let data = try JSONEncoder().encode(state.tuning)
        XCTAssertEqual(try JSONDecoder().decode(YapSettingsTuning.self, from: data), state.tuning)

        let damaged = Data(
            #"{"overrides":{"soundPackOverride":"walnut","feelOverride":"springy","keyboardThemeOverride":7},"autocorrectBase":"wild","glideSensitivity":0.8}"#.utf8)
        let read = try JSONDecoder().decode(YapSettingsTuning.self, from: damaged)
        XCTAssertEqual(read.overrides, YapSetOverrides(soundPackOverride: "walnut"))
        XCTAssertEqual(read.autocorrectBase, .standard)
        XCTAssertEqual(read.glideSensitivity, 0.8)
        XCTAssertEqual(try JSONDecoder().decode(YapSettingsTuning.self, from: Data("[]".utf8)), YapSettingsTuning())

        // Custom with nothing to go with it.
        let hollow = self.state(tuning: YapSettingsTuning(overrides: YapSetOverrides(feelOverride: .custom)))
        XCTAssertTrue(hollow.overrides.isFollowingDeck)
    }

    // MARK: - Feel

    func testFeelPresetsResolveToThemselvesAndDifferInEveryValue() throws {
        let tunings = try YapKeyboardFeelPreset.choices.map { try XCTUnwrap($0.tuning) }
        for (preset, tuning) in zip(YapKeyboardFeelPreset.choices, tunings) {
            XCTAssertEqual(YapKeyboardFeelPreset.resolvedPreset(from: tuning), preset)
        }
        XCTAssertEqual(Set(tunings.map(\.hapticProfile)).count, 3)
        XCTAssertEqual(Set(tunings.map(\.soundLevelTrim)).count, 3)
        XCTAssertEqual(Set(tunings.map(\.keyPopScale)).count, 3)
        XCTAssertNil(YapKeyboardFeelPreset.custom.tuning)
        XCTAssertFalse(YapKeyboardFeelPreset.choices.contains(.custom))
    }

    func testAnyFeelValueOffThePresetIsCustom() throws {
        for preset in YapKeyboardFeelPreset.choices {
            let tuning = try XCTUnwrap(preset.tuning)
            for haptic in YapKeyboardHapticProfile.allCases where haptic != tuning.hapticProfile {
                var changed = tuning
                changed.hapticProfile = haptic
                XCTAssertEqual(YapKeyboardFeelPreset.resolvedPreset(from: changed), .custom)
            }
            var trimmed = tuning
            trimmed.soundLevelTrim += 0.5
            XCTAssertEqual(YapKeyboardFeelPreset.resolvedPreset(from: trimmed), .custom)
            var popped = tuning
            popped.keyPopScale += 0.01
            XCTAssertEqual(YapKeyboardFeelPreset.resolvedPreset(from: popped), .custom)
        }
    }

    func testMovingAFeelValueBackFollowsTheDeckAgain() {
        var state = defaults
        state.feelTuning.keyPopScale = 1.2
        XCTAssertEqual(state.feelPreset, .custom)
        XCTAssertEqual(state.overrides.feelOverride, .custom)
        state.feelTuning.keyPopScale = 1.000_1  // as close as a slider gets
        XCTAssertEqual(state.feelPreset, .balanced)
        XCTAssertTrue(state.overrides.isFollowingDeck)
        XCTAssertEqual(state, defaults)
    }

    func testFineTuningOntoAnotherPresetIsThatPreset() throws {
        var state = defaults
        state.feelTuning = try XCTUnwrap(YapKeyboardFeelPreset.soft.tuning)
        XCTAssertEqual(state.overrides.feelOverride, .soft)
        XCTAssertEqual(registry.changedCount(for: .keyboard, tier: .fineTune, in: state, comparedTo: defaults), 0)
    }

    func testTuningValuesStayInRange() {
        var feel = YapKeyboardFeelTuning(hapticProfile: .light, soundLevelTrim: .nan, keyPopScale: 99)
        XCTAssertEqual(feel.soundLevelTrim, 0)
        XCTAssertEqual(feel.keyPopScale, 1.3)
        feel.soundLevelTrim = -.greatestFiniteMagnitude
        XCTAssertEqual(feel.soundLevelTrim, -12)
        var correct = YapAutocorrectTuning.standard
        correct.aggressiveness = .infinity
        XCTAssertEqual(correct.aggressiveness, 0.5)
        correct.glideSensitivity = 4
        XCTAssertEqual(correct.glideSensitivity, 1)
    }

    // MARK: - Saved Tuning Values

    /// A value, and what it becomes where 0 to 1 is allowed and as a trail width.
    private static let outOfRange: [(raw: Double, unit: Double, width: Double)] = [
        (.nan, 0.5, 1),
        (.infinity, 0.5, 1),
        (-.infinity, 0.5, 1),
        (-3, 0, 0.5),
        (-Double.greatestFiniteMagnitude, 0, 0.5),
        (42, 1, 2),
        (.greatestFiniteMagnitude, 1, 2),
    ]

    private func assertTuning(
        _ tuning: YapSettingsTuning, unit: Double, width: Double, _ message: String, line: UInt = #line
    ) {
        XCTAssertEqual(tuning.autocorrectAggressiveness, unit, message, line: line)
        XCTAssertEqual(tuning.glideSensitivity, unit, message, line: line)
        XCTAssertEqual(tuning.glideTrailWidth, width, message, line: line)
        // JSON has no NaN or infinity: one that got this far could not be saved at all.
        XCTAssertNoThrow(try JSONEncoder().encode(tuning), message, line: line)
    }

    func testSavedTuningIsNormalizedWhenMade() {
        for (raw, unit, width) in Self.outOfRange {
            let tuning = YapSettingsTuning(
                autocorrectAggressiveness: raw, glideSensitivity: raw, glideTrailWidth: raw)
            assertTuning(tuning, unit: unit, width: width, "\(raw)")
        }
        let valid = YapSettingsTuning(
            autocorrectAggressiveness: 0.25, glideSensitivity: 0.75, glideTrailWidth: 1.5)
        XCTAssertEqual(valid.autocorrectAggressiveness, 0.25)
        XCTAssertEqual(valid.glideSensitivity, 0.75)
        XCTAssertEqual(valid.glideTrailWidth, 1.5)
    }

    func testSavedTuningIsNormalizedWhenChanged() {
        for (raw, unit, width) in Self.outOfRange {
            var tuning = YapSettingsTuning(
                autocorrectAggressiveness: 0.25, glideSensitivity: 0.75, glideTrailWidth: 1.5)
            tuning.autocorrectAggressiveness = raw
            tuning.glideSensitivity = raw
            tuning.glideTrailWidth = raw
            assertTuning(tuning, unit: unit, width: width, "\(raw)")
        }
    }

    func testSavedTuningIsNormalizedWhenRead() throws {
        // The one way JSON can carry a value that is not finite.
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        func json(_ raw: String) -> Data {
            Data(#"{"autocorrectAggressiveness":\#(raw),"glideSensitivity":\#(raw),"glideTrailWidth":\#(raw)}"#.utf8)
        }
        for (raw, unit, width) in Self.outOfRange {
            let text = raw.isFinite ? "\(raw)" : "\"\(raw)\""
            let tuning = try decoder.decode(YapSettingsTuning.self, from: json(text))
            assertTuning(tuning, unit: unit, width: width, text)
        }
        // And as the app reads it, where those are not numbers at all.
        for text in [#""nan""#, #""inf""#, #""-inf""#, "null"] {
            let tuning = try JSONDecoder().decode(YapSettingsTuning.self, from: json(text))
            assertTuning(tuning, unit: 0.5, width: 1, text)
        }
    }

    // MARK: - Autocorrect

    func testAutocorrectPresetsResolveAndDiverge() throws {
        for preset in YapAutocorrectPreset.choices {
            let tuning = try XCTUnwrap(preset.tuning)
            XCTAssertEqual(YapAutocorrectPreset.resolvedPreset(from: tuning), preset)
            let changes: [(inout YapAutocorrectTuning) -> Void] = [
                { $0.aggressiveness += 0.1 },
                { $0.autoCapitalization.toggle() },
                { $0.glideSensitivity -= 0.1 }
            ]
            for change in changes {
                var changed = tuning
                change(&changed)
                XCTAssertEqual(YapAutocorrectPreset.resolvedPreset(from: changed), .custom)
            }
            var period = tuning
            period.doubleSpacePeriod.toggle()
            XCTAssertEqual(YapAutocorrectPreset.resolvedPreset(from: period), .custom)
        }
        XCTAssertNil(YapAutocorrectPreset.custom.tuning)
    }

    func testStandardIsWhatTheKeyboardDoesToday() {
        XCTAssertEqual(YapAutocorrectTuning.standard.autoApplyScore, YapKeyboardEditDistance.autoApplyScore, accuracy: 1e-9)
        XCTAssertEqual(
            YapAutocorrectPreset.gentle.tuning?.autoApplyScore ?? 0,
            YapKeyboardEditDistance.conservativeAutoApplyScore, accuracy: 1e-9)
        XCTAssertEqual(YapAutocorrectTuning.standard.autoCapitalization, YapKeyboardPreferences.default.autoCapitalization)
        XCTAssertEqual(YapAutocorrectTuning.standard.doubleSpacePeriod, YapKeyboardPreferences.default.periodShortcut)
    }

    func testChoosingAnAutocorrectPresetSetsTheKeyboardsOwnSettings() {
        var state = defaults
        state.selectAutocorrect(.gentle)
        XCTAssertFalse(state.keyboard.periodShortcut)
        XCTAssertEqual(state.autocorrectPreset, .gentle)
        state.keyboard.autoCapitalization = false
        XCTAssertEqual(state.autocorrectPreset, .custom)
        XCTAssertEqual(state.chosenAutocorrect, .gentle)
        let before = state
        state.selectAutocorrect(.custom)
        state.selectFeel(.custom)
        XCTAssertEqual(state, before)
    }

    // MARK: - Pages and Breadcrumbs

    func testPagesAndPanes() {
        XCTAssertEqual(YapSettingsPage.allCases.count, 10)
        XCTAssertEqual(YapMacSettingsPane.allCases.count, 7)
        XCTAssertEqual(Set(YapSettingsPage.allCases.map(\.macPane)), Set(YapMacSettingsPane.allCases))
        for page in YapSettingsPage.allCases {
            XCTAssertTrue(
                registry.settings.contains { $0.page == page } || registry.destinations.contains { $0.page == page },
                "\(page) has nothing on it")
        }
    }

    func testIDsAreUnique() {
        let ids = registry.settings.map(\.id) + registry.destinations.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testBreadcrumbs() {
        XCTAssertEqual(registry.setting(id: "keyboard.feel")?.breadcrumb, "Keyboard › Keyboard Feel")
        XCTAssertEqual(registry.setting(id: "keyboard.trailWidth")?.breadcrumb, "Keyboard › Fine-Tune › Trail Width")
        XCTAssertEqual(registry.search(query: "trail width").first?.breadcrumb, "Keyboard › Fine-Tune › Trail Width")
    }

    // MARK: - Search

    func testSynonymsFindTheFeel() {
        for word in ["taptic", "TAPTIC", "  Táptic ", "tapt", "vibration", "buzz", "haptics"] {
            let first = registry.search(query: word).first
            XCTAssertEqual(first?.id, "keyboard.feel", word)
            XCTAssertEqual(first?.page, .keyboard)
            XCTAssertEqual(first?.tier, .primary)
            XCTAssertEqual(first?.kind, .setting)
        }
    }

    func testSearchRanking() {
        XCTAssertEqual(registry.search(query: "autocorrect").first?.id, "keyboard.autocorrect")
        XCTAssertEqual(registry.search(query: "autocorrection").first?.id, "keyboard.autocorrection")
        XCTAssertEqual(registry.search(query: "sound pack").first?.id, "sound.pack")
        XCTAssertEqual(registry.search(query: "detent").first?.id, "sound.pack")
        XCTAssertEqual(registry.search(query: "noctilux").first?.id, "keyboard.theme")
        XCTAssertEqual(registry.search(query: "alabaster").first?.id, "look.deck")
        XCTAssertEqual(registry.search(query: "double space").first?.id, "keyboard.periodShortcut")
        XCTAssertEqual(registry.search(query: "clicks").first?.id, "keyboard.clicks")
        XCTAssertEqual(registry.search(query: "haptic str").first?.id, "keyboard.feel.haptic")
        XCTAssertEqual(registry.search(query: "widget").first?.page, .shortcutsAndWidgets)

        let scores = registry.search(query: "key").map(\.score)
        XCTAssertGreaterThan(scores.count, 3)
        XCTAssertEqual(scores, scores.sorted(by: >))
        XCTAssertEqual(registry.search(query: "key", limit: 2).count, 2)
        XCTAssertEqual(registry.search(query: "key"), registry.search(query: "key"))
    }

    func testEveryWordHasToBeFound() {
        XCTAssertTrue(registry.search(query: "taptic zebra").isEmpty)
        XCTAssertTrue(registry.search(query: "").isEmpty)
        XCTAssertTrue(registry.search(query: " · “” ").isEmpty)
        XCTAssertEqual(registry.search(query: "keyboard buzz").first?.id, "keyboard.feel")
    }

    func testEveryRowIsFoundByItsOwnTitle() {
        for setting in registry.settings {
            XCTAssertTrue(registry.search(query: setting.title).contains { $0.id == setting.id }, setting.id)
        }
        for row in registry.destinations {
            XCTAssertTrue(registry.search(query: row.title).contains { $0.id == row.id }, row.id)
        }
    }

    // MARK: - N Changed

    func testNothingIsChangedToBeginWith() {
        for page in YapSettingsPage.allCases {
            XCTAssertEqual(registry.changedCount(for: page, in: defaults, comparedTo: defaults), 0)
        }
        XCTAssertFalse(registry.hasCustomizations(in: defaults, comparedTo: defaults))
        XCTAssertEqual(registry.fineTuneLabel(for: .keyboard, in: defaults, comparedTo: defaults), "Fine-Tune")
    }

    func testFineTuneCountsWhatWasFineTuned() {
        var state = defaults
        // A preset is one choice, not one for each value it sets.
        state.selectFeel(.crisp)
        state.selectAutocorrect(.gentle)
        XCTAssertEqual(registry.changedCount(for: .keyboard, tier: .fineTune, in: state, comparedTo: defaults), 0)
        XCTAssertEqual(registry.changedCount(for: .keyboard, tier: .primary, in: state, comparedTo: defaults), 2)

        state.feelTuning.keyPopScale = 1.25
        state.keyboard.adaptiveHitboxes = false
        XCTAssertEqual(registry.fineTuneLabel(for: .keyboard, in: state, comparedTo: defaults), "Fine-Tune · 2 changed")
        XCTAssertEqual(registry.changedCount(for: .keyboard, in: state, comparedTo: defaults), 4)
        XCTAssertTrue(registry.hasCustomizations(for: .keyboard, tier: .fineTune, in: state, comparedTo: defaults))
        XCTAssertFalse(registry.hasCustomizations(for: .vibes, in: state, comparedTo: defaults))
    }

    func testTheDeckIsOneChange() {
        var state = defaults
        state.selectDeck(.alabaster)
        let changed = YapSettingsPage.allCases.flatMap {
            registry.modifiedSettings(for: $0, in: state, comparedTo: defaults).map(\.id)
        }
        XCTAssertEqual(changed, ["look.deck"])
    }

    // MARK: - Subtitles

    func testSubtitles() {
        XCTAssertEqual(registry.pageSubtitle(for: .lookAndFeel, in: defaults), "Monolith Disc")
        XCTAssertEqual(registry.pageSubtitle(for: .sound, in: defaults), "Classic")
        XCTAssertEqual(registry.pageSubtitle(for: .keyboard, in: defaults), "System Glass · Balanced · Standard Autocorrect")
        XCTAssertEqual(registry.pageSubtitle(for: .vibes, in: defaults), "Moods · Sounds · Photo Covers")
        XCTAssertNil(registry.pageSubtitle(for: .shortcutsAndWidgets, in: defaults))

        var state = defaults
        state.settings.soundEffectsEnabled = false
        state.keyboard.autoCorrection = false
        state.feelTuning.soundLevelTrim = 3
        XCTAssertEqual(registry.pageSubtitle(for: .sound, in: state), "Off")
        XCTAssertEqual(registry.pageSubtitle(for: .keyboard, in: state), "System Glass · Custom · Autocorrect Off")
    }

    func testSubtitlesKeepTheirOrderAndNeverPassThreeParts() {
        var state = defaults
        state.settings.autoCopyDictations = true
        XCTAssertEqual(registry.pageSubtitle(for: .dictation, in: state), "Auto-Copy · Neural Formatting · AI Polish")
        state.settings.smartRewriteEnabled = false
        state.settings.smartRewriteEnabled = true  // changed last, still last
        XCTAssertEqual(registry.pageSubtitle(for: .dictation, in: state), "Auto-Copy · Neural Formatting · AI Polish")
        XCTAssertEqual(registry.pageSubtitle(for: .dictation, in: state, maxParts: 2), "Auto-Copy · Neural Formatting")
        XCTAssertNil(registry.pageSubtitle(for: .dictation, in: state, maxParts: 0))

        let many = YapSettingsRegistry<Int>(settings: (0..<6).map { n in
            YapSetting<Int, Int>(
                id: "n.\(n)", title: "\(n)", page: .sound, get: { $0 }, set: { $0 = $1 },
                summary: { $0 == n ? nil : "p\(n)" }).erased()
        })
        XCTAssertEqual(many.pageSubtitle(for: .sound, in: 9), "p0 · p1 · p2")
        XCTAssertEqual(many.pageSubtitle(for: .sound, in: 1), "p0 · p2 · p3")
    }

    func testSubtitlesDoNotTellWhatIsPrivate() {
        var state = defaults
        state.settings.ambientAlerts.mentionAlertsEnabled = true
        state.settings.ambientAlerts.watchWords = "SecretName"
        state.settings.macCompanionHost = "secret-host"
        for page in YapSettingsPage.allCases {
            XCTAssertFalse(registry.pageSubtitle(for: page, in: state)?.lowercased().contains("secret") ?? false)
        }
    }

    // MARK: - Reset and Undo

    /// Every setting on every page, moved off its default.
    private func everythingChanged() -> YapSettingsState {
        var state = defaults
        state.selectDeck(.teComposer)
        state.selectSoundPack(.walnut)
        state.selectKeyboardTheme(.blank)
        state.selectFeel(.soft)
        state.feelTuning.keyPopScale = 1
        state.selectAutocorrect(.gentle)
        state.autocorrectTuning.aggressiveness = 0.9
        state.keyboard.autoCapitalization = false
        state.glideTrailWidth = 2
        state.keyboard.themeAppearance = .dark
        state.keyboard.defaultDeckMode = .abc
        state.keyboard.keyboardClicks = false
        state.settings.soundEffectsEnabled = false
        state.settings.bridgeKeepWarmMinutes = 30
        state.settings.moodAnalysisEnabled = false
        state.settings.autoSyncEnabled = false
        state.settings.defaultCatchUpWindow = .fiveMinutes
        state.settings.syncDiagnosticLogsToMac = false
        state.settings.autoCopyDictations = true
        return state
    }

    func testResettingEachPageClearsItsBadgeAndUndoPutsItBackExactly() throws {
        let changed = everythingChanged()
        for page in YapSettingsPage.allCases where page != .shortcutsAndWidgets && page != .about {
            var state = changed
            let undo = try XCTUnwrap(registry.reset(page: page, in: &state, to: defaults, at: start), "\(page)")
            XCTAssertEqual(registry.changedCount(for: page, in: state, comparedTo: defaults), 0, "\(page)")
            XCTAssertTrue(undo.undo(in: &state, at: start.addingTimeInterval(5)))
            XCTAssertEqual(state, changed, "\(page)")
        }
        var untouched = changed
        XCTAssertNil(registry.reset(page: .shortcutsAndWidgets, in: &untouched, to: defaults))
        XCTAssertEqual(untouched, changed)
    }

    func testResettingEachRowAndUndoingIt() throws {
        let changed = everythingChanged()
        for setting in registry.settings where setting.isModified(in: changed, comparedTo: defaults) {
            var state = changed
            let undo = try XCTUnwrap(registry.reset(id: setting.id, in: &state, to: defaults, at: start), setting.id)
            XCTAssertFalse(setting.isModified(in: state, comparedTo: defaults), setting.id)
            XCTAssertTrue(undo.restoredIDs.contains(setting.id))
            XCTAssertTrue(undo.undo(in: &state, at: start))
            XCTAssertEqual(state, changed, setting.id)
        }
    }

    func testResettingFineTuneKeepsThePreset() throws {
        var state = defaults
        state.selectFeel(.crisp)
        state.feelTuning.hapticProfile = .soft
        state.keyboard.enableCapsLock = false
        XCTAssertNotNil(registry.reset(page: .keyboard, tier: .fineTune, in: &state, to: defaults))
        XCTAssertEqual(state.feelPreset, .crisp)
        XCTAssertTrue(state.keyboard.enableCapsLock)
        XCTAssertEqual(registry.fineTuneLabel(for: .keyboard, in: state, comparedTo: defaults), "Fine-Tune")
    }

    func testUndoLastsSixSecondsAndWorksOnce() throws {
        var state = defaults
        state.keyboard.keyboardClicks = false
        let changed = state
        let undo = try XCTUnwrap(registry.reset(id: "keyboard.clicks", in: &state, to: defaults, at: start))
        XCTAssertTrue(undo.canUndo(at: start))
        XCTAssertTrue(undo.canUndo(at: start.addingTimeInterval(5.9)))
        // Set back within the six seconds, the offer still stands.
        XCTAssertTrue(undo.undo(in: &state, at: start.addingTimeInterval(3)))
        XCTAssertEqual(state, changed)

        state.keyboard.keyboardClicks = true
        XCTAssertFalse(undo.canUndo(at: start.addingTimeInterval(4)))
        XCTAssertFalse(undo.undo(in: &state, at: start.addingTimeInterval(4)))
        XCTAssertTrue(state.keyboard.keyboardClicks)
    }

    func testAClockSetBackNeverRevivesAnExpiredUndo() throws {
        var changed = defaults
        changed.keyboard.keyboardClicks = false
        // Too late, much too late, and before the reset happened at all.
        for lapse in [6, 6.1, 86_400, -0.1, -86_400] {
            for askedByUndoing in [false, true] {
                let message = "\(lapse), \(askedByUndoing)"
                var state = changed
                let undo = try XCTUnwrap(registry.reset(id: "keyboard.clicks", in: &state, to: defaults, at: start))
                XCTAssertFalse(undo.isExpired, message)
                let lapsed = start.addingTimeInterval(lapse)
                if askedByUndoing {
                    XCTAssertFalse(undo.undo(in: &state, at: lapsed), message)
                } else {
                    XCTAssertFalse(undo.canUndo(at: lapsed), message)
                }
                XCTAssertTrue(undo.isExpired, message)

                for later in [0, 3, 5.9] {
                    XCTAssertFalse(undo.canUndo(at: start.addingTimeInterval(later)), message)
                    XCTAssertFalse(undo.undo(in: &state, at: start.addingTimeInterval(later)), message)
                }
                XCTAssertFalse(undo.isUsed, message)
                XCTAssertEqual(state, defaults, message)
            }
        }
    }

    func testAnUndoPassedAroundStillWorksOnlyOnce() throws {
        var state = defaults
        state.keyboard.keyboardClicks = false
        let undo = try XCTUnwrap(registry.reset(id: "keyboard.clicks", in: &state, to: defaults, at: start))
        let toast = undo
        let held = [undo]

        XCTAssertTrue(toast.undo(in: &state, at: start.addingTimeInterval(1)))
        XCTAssertFalse(state.keyboard.keyboardClicks)

        state.keyboard.keyboardClicks = true
        for other in [undo, held[0]] {
            XCTAssertTrue(other.isUsed)
            XCTAssertFalse(other.canUndo(at: start.addingTimeInterval(2)))
            XCTAssertFalse(other.undo(in: &state, at: start.addingTimeInterval(2)))
        }
        XCTAssertTrue(state.keyboard.keyboardClicks)
    }

    func testRowsThatProtectTheUserCannotBeResetOnTheirOwn() {
        let protected = registry.settings.filter { !$0.resetsWithSection }.map(\.id)
        XCTAssertEqual(Set(protected), ["privacy.lock", "meetings.keepAudio"])

        var state = defaults
        state.settings.privacyLockEnabled.toggle()
        state.settings.keepMeetingAudio.toggle()
        let changed = state
        for id in protected {
            XCTAssertEqual(registry.setting(id: id)?.isModified(in: state, comparedTo: defaults), true, id)
            XCTAssertNil(registry.reset(id: id, in: &state, to: defaults, at: start), id)
            XCTAssertEqual(state, changed, id)
        }
    }

    func testNothingToResetOffersNoUndo() {
        var state = defaults
        XCTAssertNil(registry.reset(page: .keyboard, in: &state, to: defaults))
        XCTAssertNil(registry.reset(id: "keyboard.clicks", in: &state, to: defaults))
        XCTAssertNil(registry.reset(id: "no.such.setting", in: &state, to: defaults))
        XCTAssertEqual(state, defaults)
    }

    func testUndoLeavesEverythingElseThatHappenedMeanwhile() throws {
        var state = defaults
        state.selectFeel(.soft)
        state.keyboard.keyboardClicks = false
        let undo = try XCTUnwrap(registry.reset(page: .keyboard, in: &state, to: defaults, at: start))

        // While the toast is up: the dictionary is reset, a sync adds a word, a Mac is paired and
        // another setting changes.
        state.keyboard = state.keyboard.resettingDictionary(now: start)
        state.settings.vocabulary.append(YapVocabularyEntry(spokenForm: "yap", replacement: "Yap"))
        state.settings.macCompanionHost = "studio"
        state.settings.macCompanionConnected = true
        state.settings.ambientAlerts.watchWords = "Sam"
        state.settings.autoCopyDictations = true
        var expected = state
        expected.selectFeel(.soft)
        expected.keyboard.keyboardClicks = false

        XCTAssertTrue(undo.undo(in: &state, at: start.addingTimeInterval(2)))
        XCTAssertEqual(state, expected)
        XCTAssertEqual(state.keyboard.dictionaryResetGeneration, 1)
    }

    func testResetsReachNothingDestructive() {
        var state = everythingChanged()
        state.keyboard = state.keyboard.resettingDictionary(now: start)
        state.settings.vocabulary = []
        state.settings.snippets = []
        state.settings.macCompanionHost = "studio"
        state.settings.macCompanionConnected = true
        state.settings.ambientAlerts.watchWords = "Sam"
        state.settings.privacyLockEnabled = true
        state.settings.keepMeetingAudio = false
        for page in YapSettingsPage.allCases {
            _ = registry.reset(page: page, in: &state, to: defaults)
        }
        XCTAssertFalse(registry.hasCustomizations(in: state, comparedTo: defaults))

        var expected = defaults
        expected.keyboard = expected.keyboard.resettingDictionary(now: start)
        expected.settings.vocabulary = []
        expected.settings.snippets = []
        expected.settings.macCompanionHost = "studio"
        expected.settings.macCompanionConnected = true
        expected.settings.ambientAlerts.watchWords = "Sam"
        expected.settings.privacyLockEnabled = true
        expected.settings.keepMeetingAudio = false
        XCTAssertEqual(state, expected)

        for query in ["reset dictionary", "unpair", "clear history", "delete recordings"] {
            XCTAssertEqual(registry.search(query: query).first?.kind, .destructive, query)
        }
        for row in registry.destinations {
            XCTAssertNil(registry.setting(id: row.id))
        }
    }

    // MARK: - The Files Themselves

    func testSettingsCoreImportsFoundationOnly() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/SettingsCore")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let imports = try String(contentsOf: file, encoding: .utf8)
                .split(separator: "\n").filter { $0.contains("import ") && !$0.hasPrefix("//") && !$0.contains("///") }
            XCTAssertEqual(imports, ["import Foundation"], file.lastPathComponent)
        }
    }
}
