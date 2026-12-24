import XCTest
@testable import YapCore

/// The three keyboard branches as one keyboard: the performance pass, Slide to Type with
/// its zero-read touch path, and the themes. Each has tests of its own; these hold what
/// only the three together can get wrong.
///
///   - The typing engine asks the host nothing for a letter (the gestures' fast path) and
///     no more than the performance pass allowed for anything else: one look, nothing
///     asked twice, nothing read back after an edit.
///   - A secure field keeps nothing of either branch's: no swiped word or swept text to
///     give back, no restored or accepted word, no text worked out from the last edit.
///   - The four settings the branches added sit side by side, and someone who saved
///     their preferences before any of them existed gets all four as they were meant.
///   - The trail of a gliding finger wears the theme's accent, and is seen on its keys.
///   - The cache the keycaps' symbols are kept in lets go of the one asked for longest
///     ago, holds no more than it was made for, and does neither by searching.
final class YapKeyboardUnifiedTests: XCTestCase {
    private func makeCoordinator(
        _ bridge: RecordingTextBridge, traits: YapTextFieldTraits = YapTextFieldTraits()
    ) -> YapTypingSessionCoordinator {
        let coordinator = YapTypingSessionCoordinator(
            bridge: bridge, spellChecker: MockSpellChecker(), traits: traits, now: 0
        )
        // As the keyboard runs it: the bar is worked out off the touch path.
        coordinator.quickTypeMode = .deferred
        return coordinator
    }

    // MARK: - Host Reads

    /// With the host calling back after every key, as a real text field does, the touch
    /// path asks it nothing at all, and what each callback asks stays inside the
    /// performance pass's budget: the document, the text before the cursor and the
    /// selection, once each, and never `hasText` or the text after the cursor while there
    /// is text before it.
    func testLettersAskNothingOnTheTouchPathAndThreeThingsInTheCallback() {
        let bridge = RecordingTextBridge()
        let coordinator = makeCoordinator(bridge)
        var now = 1.0
        coordinator.handleCharacter("h", now: now)
        coordinator.handleHostCallback(now: now + 0.004)

        for letter in "elloworldperformance" {
            now += 0.12
            bridge.reset()
            let result = coordinator.handleCharacter(String(letter), now: now)
            XCTAssertEqual(result.events, [.inserted])
            // What the session asks straight after the key: the bar's next request, the
            // hitbox model's previous character, Return.
            XCTAssertNotNil(coordinator.quickTypeRequest)
            XCTAssertEqual(coordinator.lastKnownCharacterBeforeCursor, letter)
            XCTAssertTrue(result.isReturnEnabled)
            XCTAssertEqual(bridge.calls, [.insert(String(letter))], "\(letter): the insert, and nothing asked")

            bridge.reset()
            coordinator.handleHostCallback(now: now + 0.004)
            XCTAssertNotNil(coordinator.quickTypeRequest)
            XCTAssertEqual(coordinator.lastKnownCharacterBeforeCursor, letter)
            XCTAssertEqual(bridge.reads.count, 3, "\(letter): \(bridge.reads)")
            XCTAssertEqual(Set(bridge.reads), [.documentIdentifier, .contextBefore, .selectedText], "\(letter)")
        }
        XCTAssertEqual(bridge.text, "Helloworldperformance")
    }

    /// Space, punctuation and Backspace look before they act, ask nothing twice, and ask
    /// nothing once the edit is in: what it left is worked out from what was just seen,
    /// not read back from a host that has had no time to show it. Letting a key go, and
    /// Shift, ask nothing either.
    func testEveryOtherKeyLooksOnceAndReadsNothingBackAfterItsEdit() {
        let bridge = RecordingTextBridge()
        let coordinator = makeCoordinator(bridge)
        var now = 1.0
        for letter in "hello" {
            now += 0.1
            coordinator.handleCharacter(String(letter), now: now)
            coordinator.handleHostCallback(now: now + 0.004)
        }

        func key(_ name: String, edits: Bool = true, _ action: () -> Void) {
            now += 0.1
            bridge.reset()
            action()
            _ = coordinator.quickTypeRequest
            _ = coordinator.lastKnownCharacterBeforeCursor
            _ = coordinator.isReturnEnabled
            XCTAssertEqual(Set(bridge.reads).count, bridge.reads.count, "\(name): asked twice, \(bridge.reads)")
            XCTAssertLessThanOrEqual(bridge.reads.count, 3, "\(name): \(bridge.reads)")
            XCTAssertFalse(bridge.reads.contains(.hasText), "\(name): text before the cursor is text")
            XCTAssertFalse(bridge.reads.contains(.contextAfter), name)
            if edits {
                XCTAssertFalse(bridge.readsBeforeFirstEdit.isEmpty, "\(name): looks before it acts")
                XCTAssertEqual(bridge.readsAfterLastEdit, [], "\(name): read back after its edit")
            }
            coordinator.handleHostCallback(now: now + 0.004)
        }

        key("space") { coordinator.handleSpace(now: now) }
        XCTAssertEqual(bridge.text, "Hello ")
        XCTAssertEqual(coordinator.lastKnownCharacterBeforeCursor, " ")
        key("backspace") {
            coordinator.handleBackspaceDown(now: now)
            coordinator.handleBackspaceUp(now: now + 0.03)
        }
        XCTAssertEqual(bridge.text, "Hello")
        XCTAssertEqual(coordinator.lastKnownCharacterBeforeCursor, "o")
        key("comma") { coordinator.handleCharacter(",", now: now) }
        XCTAssertEqual(bridge.text, "Hello,")
        XCTAssertEqual(coordinator.lastKnownCharacterBeforeCursor, ",")
        key("backspace again") {
            coordinator.handleBackspaceDown(now: now)
            coordinator.handleBackspaceUp(now: now + 0.03)
        }
        XCTAssertEqual(bridge.text, "Hello")
        XCTAssertEqual(coordinator.lastKnownCharacterBeforeCursor, "o")
        key("return") { coordinator.handleReturn(now: now) }
        XCTAssertEqual(bridge.text, "Hello\n")

        // Shift put on asks nothing; Shift let go again asks nothing either, after the
        // keyboard's own edit, because what that edit left is still in hand.
        coordinator.handleCharacter("s", now: now + 0.1)
        bridge.reset()
        coordinator.handleShiftTap(now: now + 0.2)
        XCTAssertEqual(coordinator.shiftState, .manualOnce)
        coordinator.handleShiftHoldBegan(now: now + 0.9)
        coordinator.handleShiftHoldEnded(now: now + 1.0)
        XCTAssertEqual(coordinator.shiftState, .off)
        XCTAssertEqual(bridge.calls, [])
    }

    /// The same sentence with every key looked at (a host callback after each) and with
    /// the host never calling back at all: the same text, Shift and events, on the letters'
    /// fast path, the projection after a delete and the staleness fallback alike.
    func testTheTextIsTheSameHoweverTheHostIsRead() {
        func run(callbacks: Bool) -> (String, YapShiftState, [YapTypingResult.Event]) {
            let bridge = RecordingTextBridge()
            let coordinator = makeCoordinator(bridge)
            coordinator.quickTypeMode = .inline
            var events: [YapTypingResult.Event] = []
            var now = 1.0
            // "<" is Backspace: a typo taken back, and a word retyped.
            for character in "hello teh worlx<d. i wentt< home" {
                now += 0.1
                let result: YapTypingResult
                switch character {
                case " ":
                    result = coordinator.handleSpace(now: now)
                case "<":
                    result = coordinator.handleBackspaceDown(now: now)
                    coordinator.handleBackspaceUp(now: now + 0.02)
                default:
                    result = coordinator.handleCharacter(String(character), now: now)
                }
                events += result.events
                if callbacks { coordinator.handleHostCallback(now: now + 0.005) }
            }
            return (bridge.text, coordinator.shiftState, events)
        }
        let withCallbacks = run(callbacks: true)
        let without = run(callbacks: false)
        XCTAssertEqual(withCallbacks.0, "Hello the world. I went home")
        XCTAssertEqual(without.0, withCallbacks.0)
        XCTAssertEqual(without.1, withCallbacks.1)
        XCTAssertEqual(without.2, withCallbacks.2)
        XCTAssertTrue(withCallbacks.2.contains(.autocorrected))
    }

    // MARK: - Nothing Kept in a Secure Field

    /// A field that turns secure under the keyboard keeps nothing of what either branch
    /// remembers: the swiped word and its alternates, the Undo pill of a Delete swipe,
    /// the words restored and accepted this session, and the text worked out from the
    /// last edit.
    func testAFieldThatTurnsSecureKeepsNothingOfEitherBranch() {
        let bridge = RecordingTextBridge()
        let coordinator = makeCoordinator(bridge)
        coordinator.quickTypeMode = .inline
        var now = 1.0

        // A correction taken back: "teh" is not corrected again this session.
        for letter in "teh" {
            now += 0.1
            coordinator.handleCharacter(String(letter), now: now)
            coordinator.handleHostCallback(now: now + 0.004)
        }
        coordinator.handleSpace(now: now + 0.1)
        coordinator.handleHostCallback(now: now + 0.11)
        coordinator.handleBackspaceDown(now: now + 0.2)
        coordinator.handleBackspaceUp(now: now + 0.22)
        coordinator.handleHostCallback(now: now + 0.23)
        XCTAssertTrue(coordinator.corrector.isSuppressed("teh"))
        now += 0.3

        // A swiped word, with its alternates kept for Backspace.
        coordinator.handleSpace(now: now)
        coordinator.handleHostCallback(now: now + 0.004)
        let glided = coordinator.handleGlide(candidates: ["there", "three", "these"], now: now + 0.1)
        XCTAssertEqual(glided.events, [.glideInserted])
        XCTAssertNil(coordinator.pinnedQuickType)
        XCTAssertTrue(coordinator.rememberedText.contains("three"))
        XCTAssertEqual(coordinator.lastKnownCharacterBeforeCursor, "e")

        // The same document, and the field is now a password field.
        let result = coordinator.handleTraitsChanged(YapTextFieldTraits(isSecureTextEntry: true), now: now + 0.5)
        XCTAssertEqual(result.events, [.wiped])
        XCTAssertEqual(coordinator.rememberedText, [])
        XCTAssertNil(coordinator.pinnedQuickType)
        XCTAssertNil(result.pinnedQuickType)
        XCTAssertNil(coordinator.lastKnownCharacterBeforeCursor)
        XCTAssertNil(coordinator.quickTypeRequest)
        XCTAssertNil(coordinator.previousWordHint)
        XCTAssertTrue(coordinator.shadowEngine.shadow.tail.isEmpty)
        XCTAssertTrue(coordinator.corrector.sessionSuppressed.isEmpty)
        XCTAssertFalse(coordinator.corrector.isSuppressed("teh"))

        // Typing there is typing, and still nothing is kept.
        for (index, letter) in "pw1".enumerated() {
            coordinator.handleCharacter(String(letter), now: now + 0.6 + Double(index) * 0.1)
        }
        coordinator.handleBackspaceDown(now: now + 1.0)
        coordinator.handleBackspaceUp(now: now + 1.02)
        XCTAssertTrue(bridge.text.hasSuffix("pw"))
        XCTAssertEqual(coordinator.rememberedText, [])
        XCTAssertNil(coordinator.lastKnownCharacterBeforeCursor)
        XCTAssertNil(coordinator.quickTypeRequest)
        XCTAssertTrue(coordinator.shadowEngine.shadow.tail.isEmpty)
        // No Delete swipe remembers a word there, and nothing is pinned to the bar.
        XCTAssertEqual(coordinator.handleBackspaceSweepBegan(now: now + 1.3).events, [.ignored])
        XCTAssertEqual(coordinator.handleBackspaceSweepDelete(now: now + 1.35).events, [.ignored])
        coordinator.handleBackspaceSweepEnded(now: now + 1.4)
        XCTAssertTrue(bridge.text.hasSuffix("pw"), "nothing was swept")
        XCTAssertEqual(coordinator.rememberedText, [])
        XCTAssertNil(coordinator.pinnedQuickType)

        // The keyboard going away leaves nothing either.
        coordinator.handleDisappear()
        XCTAssertEqual(coordinator.rememberedText, [])
        XCTAssertNil(coordinator.lastKnownCharacterBeforeCursor)
    }

    // MARK: - Settings

    func testTheFourNewSettingsSitSideBySide() throws {
        XCTAssertEqual(YapKeyboardPreferences.userConfigurableCount, 32, "21, two from each of two branches, the dock switch, the trail's color, two each of Build 15's and Build 16's and the one for follow-ups")
        let defaults = YapKeyboardPreferences.default
        XCTAssertTrue(defaults.glideTyping)
        XCTAssertTrue(defaults.gboardGestures)
        XCTAssertEqual(defaults.themeID, .systemGlass)
        XCTAssertEqual(defaults.themeAppearance, .automatic)

        // Exactly what Build 10 wrote: its 21 settings and the reset counter, no more.
        let build10 = """
        {"autoCapitalization":true,"autoCorrection":false,"checkSpelling":true,"predictiveTextBar":true,
         "enableCapsLock":true,"smartPunctuation":false,"periodShortcut":true,"adaptiveHitboxes":true,
         "keyboardClicks":false,"hapticFeedbackEnabled":true,"hapticKeyPress":true,"hapticModifiers":true,
         "hapticTrackpad":false,"keyPressCallouts":true,"spacebarTrackpad":false,"longPressAlternates":true,
         "slideChords":false,"defaultDeckMode":"abc","autoListenOnKeyboardOpen":false,"showToolbarExtras":true,
         "autoReturnToLetters":true,"dictionaryResetGeneration":3}
        """
        let old = try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data(build10.utf8))
        XCTAssertTrue(old.glideTyping)
        XCTAssertTrue(old.gboardGestures)
        XCTAssertEqual(old.themeID, .systemGlass)
        XCTAssertEqual(old.themeAppearance, .automatic)
        // And nothing they had chosen has moved.
        XCTAssertFalse(old.autoCorrection)
        XCTAssertFalse(old.spacebarTrackpad)
        XCTAssertEqual(old.defaultDeckMode, .abc)
        XCTAssertEqual(old.dictionaryResetGeneration, 3)

        // A theme a later build has and this one does not costs none of the others.
        let newer = try JSONDecoder().decode(
            YapKeyboardPreferences.self,
            from: Data(#"{"themeID":"aurora","themeAppearance":"dusk","glideTyping":false,"gboardGestures":false}"#.utf8)
        )
        XCTAssertEqual(newer.themeID, .systemGlass)
        XCTAssertEqual(newer.themeAppearance, .automatic)
        XCTAssertFalse(newer.glideTyping)
        XCTAssertFalse(newer.gboardGestures)

        // All four changed at once: saved, read back, and each in its own runtime field.
        var changed = YapKeyboardPreferences.default
        changed.glideTyping = false
        changed.gboardGestures = false
        changed.themeID = .blank
        changed.themeAppearance = .dark
        let back = try JSONDecoder().decode(YapKeyboardPreferences.self, from: JSONEncoder().encode(changed))
        XCTAssertEqual(back, changed)
        XCTAssertFalse(changed.isAtDefaults)
        let runtime = YapKeyboardRuntimeSettings(preferences: changed)
        XCTAssertFalse(runtime.glideTyping)
        XCTAssertFalse(runtime.gboardGestures)
        XCTAssertEqual(runtime.themeID, .blank)
        XCTAssertEqual(runtime.themeAppearance, .dark)
        XCTAssertEqual(
            Mirror(reflecting: runtime).children.count, YapKeyboardPreferences.userConfigurableCount + 2,
            "one field for each setting, the Customization Studio's one value and the one for how keys feel"
        )

        // A change of theme while the keyboard is up is a change to its settings and to
        // nothing else: the letters stay up, and nothing typed is forgotten.
        var themed = YapKeyboardPreferences.default
        themed.themeID = .porcelainSculpt
        let update = YapKeyboardPreferenceUpdate.resolve(from: .default, to: themed)
        XCTAssertEqual(update.settings.themeID, .porcelainSculpt)
        XCTAssertTrue(update.settings.glideTyping)
        XCTAssertNil(update.switchesToABC)
        XCTAssertFalse(update.forgetsLearning)

        // "Reset Keyboard Settings" puts all four back.
        let reset = changed.resettingSettings()
        XCTAssertTrue(reset.glideTyping)
        XCTAssertTrue(reset.gboardGestures)
        XCTAssertEqual(reset.themeID, .systemGlass)
        XCTAssertEqual(reset.themeAppearance, .automatic)
    }

    // MARK: - The Glide Trail

    /// "Swipe Trail Color": saved as one word or as `#RRGGBB`, and the theme's own color for
    /// anyone whose preferences were saved before it, or by a build with a color this one
    /// does not know. Nothing else they chose is lost either way.
    func testTheTrailColorIsKeptAndOldPreferencesReadAsTheThemesOwn() throws {
        func decode(_ json: String) throws -> YapKeyboardPreferences {
            try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data(json.utf8))
        }
        let old = try decode(#"{"glideTyping":false,"themeID":"blank","blendWithBottomDock":false}"#)
        XCTAssertEqual(old.glideTrailColor, .themeAccent)
        XCTAssertEqual(old.themeID, .blank)
        XCTAssertFalse(old.glideTyping)
        for odd in ["\"plasma\"", "7", "null", "{}", "\"#12\""] {
            let read = try decode(#"{"autoCorrection":false,"glideTrailColor":\#(odd)}"#)
            XCTAssertEqual(read.glideTrailColor, .themeAccent, odd)
            XCTAssertFalse(read.autoCorrection, odd)
        }

        for color in YapGlideTrailColor.presets + [.custom(hex: 0x12AB9F)] {
            var preferences = YapKeyboardPreferences.default
            preferences.glideTrailColor = color
            let back = try JSONDecoder().decode(YapKeyboardPreferences.self, from: JSONEncoder().encode(preferences))
            XCTAssertEqual(back, preferences, color.title)
            XCTAssertEqual(preferences.isAtDefaults, color == .themeAccent, color.title)
            XCTAssertEqual(preferences.resettingSettings().glideTrailColor, .themeAccent)
            // It reaches a keyboard that is up as a change of settings and nothing else.
            let update = YapKeyboardPreferenceUpdate.resolve(from: .default, to: preferences)
            XCTAssertEqual(update.settings.glideTrailColor, color)
            XCTAssertNil(update.switchesToABC)
            XCTAssertFalse(update.forgetsLearning)
        }
    }

    /// Whatever color is picked, it is seen on the letter caps of every theme.
    func testEveryTrailColorIsSeenOnEveryThemesKeys() {
        let colors = YapGlideTrailColor.presets.dropFirst() + [.custom(hex: 0x000000), .custom(hex: 0xFFFFFF), .custom(hex: 0x808080)]
        for theme in YapKeyboardThemeID.allCases {
            for isDark in [false, true] {
                let variant = YapKeyboardTheme.variant(theme, isDark: isDark)
                let cap = variant.legendBackdrop(.alpha, increaseContrast: false)
                for color in colors {
                    let trail = YapGlideTrailPalette(
                        color: color, accent: variant.glideTrail(increaseContrast: false), cap: cap, isDark: isDark
                    )
                    for ink in trail.ramp {
                        XCTAssertGreaterThanOrEqual(
                            ink.contrast(against: cap.opacity(1)), YapKeyboardLegibility.symbol,
                            "\(color.title) on \(theme.rawValue) \(isDark ? "dark" : "light")"
                        )
                    }
                }
            }
        }
    }

    /// The trail of a gliding finger is the theme's accent, and is seen on the letter
    /// caps it is drawn over: 3 to 1 as it is seen there, its opacity counted, in every
    /// theme's Light and Dark, and 4.5 to 1 and opaque with Increase Contrast on.
    func testTheGlideTrailWearsTheThemesAccentAndIsSeenOnItsKeys() {
        var lowest = Double.infinity
        var deepened: [String] = []
        for theme in YapKeyboardThemeID.allCases where theme != .systemGlass {
            for isDark in [false, true] {
                for increaseContrast in [false, true] {
                    let name = "\(theme.rawValue) \(isDark ? "dark" : "light")\(increaseContrast ? " increased" : "")"
                    let variant = YapKeyboardTheme.variant(theme, isDark: isDark)
                    let trail = variant.glideTrail(increaseContrast: increaseContrast)
                    let cap = variant.legendBackdrop(.alpha, increaseContrast: increaseContrast)
                    let ratio = increaseContrast ? YapKeyboardLegibility.text : YapKeyboardLegibility.symbol
                    let seen = trail.compositedContrast(on: cap)
                    XCTAssertGreaterThanOrEqual(seen, ratio, name)
                    lowest = min(lowest, seen)
                    if increaseContrast {
                        XCTAssertEqual(trail.alpha, 1, name)
                    } else {
                        // Let through for the letters under it, where that still reads.
                        XCTAssertGreaterThanOrEqual(trail.alpha, YapKeyboardThemeVariant.glideTrailOpacity, name)
                        XCTAssertLessThanOrEqual(trail.alpha, 1, name)
                    }

                    // The accent itself wherever it can be seen as it is.
                    let accent = variant.accent.opacity(1)
                    if accent.contrast(against: cap) >= ratio {
                        XCTAssertEqual(trail.opacity(1), accent, name)
                    } else {
                        // Moved toward black or white, and no further than it takes: it
                        // is still nearer the accent than it is to either.
                        let away = YapThemeColor.strongest(on: cap)
                        XCTAssertNotEqual(trail.opacity(1), away, name)
                        XCTAssertGreaterThanOrEqual(trail.opacity(1).contrast(against: cap), ratio, name)
                        XCTAssertLessThan(trail.opacity(1).contrast(against: cap), ratio + 0.6, name)
                        if !increaseContrast { deepened.append(name) }
                    }
                }
            }
        }
        XCTAssertGreaterThanOrEqual(lowest, YapKeyboardLegibility.symbol)
        // Most themes show their accent untouched: the few that do not are the ones whose
        // accent is close to their letter caps, Analog Orange's vermilion on cream first.
        XCTAssertTrue(deepened.contains("bramsOrange light"), "\(deepened)")
        XCTAssertLessThanOrEqual(deepened.count, 10, "\(deepened)")
        print(String(format: "Glide trail: 35 themes in Light and Dark, lowest contrast on the letter cap %.2f to 1; ", lowest)
            + "accent moved toward black or white on \(deepened.count): \(deepened.joined(separator: ", "))")

        // System Glass keeps Yap's orange as it was measured over the system's own keys.
        for isDark in [false, true] {
            for increaseContrast in [false, true] {
                XCTAssertEqual(
                    YapKeyboardTheme.variant(.systemGlass, isDark: isDark).glideTrail(increaseContrast: increaseContrast),
                    YapThemeColor(0xFF6B2C, alpha: 0.72)
                )
            }
        }
        XCTAssertEqual(YapKeyboardThemeVariant.glideTrailOpacity, 0.72)
    }

    /// System Glass is drawn as the system's own keys measure, in the swatch as on the deck.
    func testSystemGlassIsTheMeasuredGlassWithThemesBesideIt() {
        for isDark in [false, true] {
            let glass = YapKeyboardTheme.variant(.systemGlass, isDark: isDark)
            XCTAssertEqual(glass.cornerRadius, 8.5)
            XCTAssertEqual(glass.surface, .flatGlass)
            XCTAssertNil(glass.tray, "the system's own material is the tray")
            XCTAssertFalse(glass.accentsPlainReturn)
            XCTAssertEqual(glass.functionLegendOpacity, 1)
        }
        // The dark keycap as it reads on the system's glass: RGB(68, 68, 68) on RGB(32, 32, 32).
        XCTAssertEqual(YapKeyboardTheme.variant(.systemGlass, isDark: true).alpha.fill, YapThemeColor(0x444444))
        XCTAssertEqual(YapKeyboardTheme.variant(.systemGlass, isDark: true).trayBackdrop, YapThemeColor(0x202020))
        XCTAssertEqual(32 + 0.16 * (255 - 32), 68, accuracy: 0.5)
        // Thirty-three themes of Yap's own beside it, every one with a tray and sculpted caps.
        let own = YapKeyboardThemeID.allCases.filter { !$0.isGlass }
        XCTAssertEqual(own.count, 33)
        for theme in own {
            for isDark in [false, true] {
                let variant = YapKeyboardTheme.variant(theme, isDark: isDark)
                XCTAssertNotNil(variant.tray, theme.rawValue)
                XCTAssertTrue(variant.surface.isSculpted, theme.rawValue)
            }
        }
    }

    // MARK: - The Recency Cache

    /// A value asked for again outlives one that was kept after it and never asked for:
    /// what goes is whatever was asked for longest ago, not whatever was kept first.
    func testTheRecencyCacheLetsGoOfWhatWasAskedForLongestAgo() {
        var cache = YapRecencyCache<String, Int>(capacity: 3)
        XCTAssertNil(cache.insert(1, forKey: "shift"))
        XCTAssertNil(cache.insert(2, forKey: "delete"))
        XCTAssertNil(cache.insert(3, forKey: "globe"))
        XCTAssertEqual(cache.keysOldestFirst, ["shift", "delete", "globe"])

        // The oldest is asked for: the newer "delete", never asked for, is now the one to go.
        XCTAssertEqual(cache.value(forKey: "shift"), 1)
        XCTAssertEqual(cache.keysOldestFirst, ["delete", "globe", "shift"])
        XCTAssertEqual(cache.insert(4, forKey: "mic"), "delete")
        XCTAssertTrue(cache.contains("shift"))
        XCTAssertFalse(cache.contains("delete"))
        XCTAssertNil(cache.value(forKey: "delete"))
        XCTAssertEqual(cache.keysOldestFirst, ["globe", "shift", "mic"])

        // Asking whether something is held changes nothing, nor does asking for the
        // newest, nor for something that is not held.
        XCTAssertTrue(cache.contains("globe"))
        XCTAssertEqual(cache.value(forKey: "mic"), 4)
        XCTAssertNil(cache.value(forKey: "return"))
        XCTAssertEqual(cache.keysOldestFirst, ["globe", "shift", "mic"])

        // One in the middle is asked for, then two are kept: the two never asked for go,
        // in the order they were last asked for.
        XCTAssertEqual(cache.value(forKey: "shift"), 1)
        XCTAssertEqual(cache.keysOldestFirst, ["globe", "mic", "shift"])
        XCTAssertEqual(cache.insert(5, forKey: "return"), "globe")
        XCTAssertEqual(cache.insert(6, forKey: "capslock"), "mic")
        XCTAssertEqual(cache.keysOldestFirst, ["shift", "return", "capslock"])

        // Keeping a new value for a key that is held replaces it, lets nothing go, and
        // counts as asking for it.
        XCTAssertNil(cache.insert(10, forKey: "shift"))
        XCTAssertEqual(cache.count, 3)
        XCTAssertEqual(cache.keysOldestFirst, ["return", "capslock", "shift"])
        XCTAssertEqual(cache.value(forKey: "shift"), 10)
        XCTAssertEqual(cache.insert(7, forKey: "globe"), "return")
        XCTAssertEqual(cache.value(forKey: "capslock"), 6)
        XCTAssertEqual(cache.value(forKey: "globe"), 7)
    }

    /// The cache never holds more than it was made for, however much is kept in it, and
    /// is empty and as good as new once everything is let go.
    func testTheRecencyCacheHoldsNoMoreThanItWasMadeFor() {
        var cache = YapRecencyCache<Int, String>(capacity: 32)
        XCTAssertEqual(cache.capacity, 32)
        XCTAssertTrue(cache.isEmpty)
        for key in 0..<32 {
            XCTAssertNil(cache.insert("\(key)", forKey: key), "there was room for \(key)")
            XCTAssertEqual(cache.count, key + 1)
        }
        // Full: each new value takes the place of the oldest, one for one.
        for key in 32..<500 {
            XCTAssertEqual(cache.insert("\(key)", forKey: key), key - 32)
            XCTAssertEqual(cache.count, 32)
        }
        XCTAssertEqual(cache.keysOldestFirst, Array(468..<500))
        for key in 468..<500 { XCTAssertEqual(cache.value(forKey: key), "\(key)") }
        XCTAssertFalse(cache.contains(467))

        cache.removeAll()
        XCTAssertTrue(cache.isEmpty)
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.keysOldestFirst, [])
        XCTAssertNil(cache.value(forKey: 499))
        XCTAssertNil(cache.insert("again", forKey: 499))
        XCTAssertEqual(cache.value(forKey: 499), "again")
        XCTAssertEqual(cache.keysOldestFirst, [499])

        // A cache made for nothing, or less, still holds one.
        for capacity in [0, -4, 1] {
            var one = YapRecencyCache<String, Int>(capacity: capacity)
            XCTAssertEqual(one.capacity, 1)
            XCTAssertNil(one.insert(1, forKey: "a"))
            XCTAssertEqual(one.value(forKey: "a"), 1)
            XCTAssertEqual(one.insert(2, forKey: "b"), "a")
            XCTAssertEqual(one.count, 1)
            XCTAssertEqual(one.keysOldestFirst, ["b"])
        }
    }

    /// Thousands of asks and keeps in an order of no pattern, checked at every step
    /// against the plain way of doing it: an array kept in order by searching it.
    func testTheRecencyCacheAgreesWithAnArrayKeptInOrder() {
        for capacity in [1, 2, 5, 32] {
            var cache = YapRecencyCache<Int, Int>(capacity: capacity)
            var plain: [(key: Int, value: Int)] = []
            // A fixed sequence, so a failure is the same failure every run.
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15 &+ UInt64(capacity)
            func next() -> Int {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int(state >> 33)
            }
            for step in 0..<4_000 {
                let key = next() % (capacity * 2 + 1)
                switch next() % 16 {
                case 0..<9:
                    let held = plain.firstIndex { $0.key == key }
                    let expected = held.map { plain[$0].value }
                    if let held { plain.append(plain.remove(at: held)) }
                    XCTAssertEqual(cache.value(forKey: key), expected, "capacity \(capacity), step \(step)")
                case 9..<15:
                    var expected: Int?
                    if let held = plain.firstIndex(where: { $0.key == key }) {
                        plain.remove(at: held)
                    } else if plain.count == capacity {
                        expected = plain.removeFirst().key
                    }
                    plain.append((key, step))
                    XCTAssertEqual(cache.insert(step, forKey: key), expected, "capacity \(capacity), step \(step)")
                default:
                    if next() % 40 == 0 {
                        plain.removeAll()
                        cache.removeAll()
                    }
                }
                XCTAssertLessThanOrEqual(cache.count, capacity)
                XCTAssertEqual(cache.keysOldestFirst, plain.map(\.key), "capacity \(capacity), step \(step)")
            }
        }
    }

    /// A value that is held costs the same to ask for however many are: a full cache of
    /// 4,096 is asked for its oldest value a hundred thousand times, each of which moves
    /// it past every other. Searching for it would be hundreds of millions of steps.
    func testAskingAFullRecencyCacheIsNoSlowerThanAskingASmallOne() {
        func seconds(capacity: Int) -> Double {
            var cache = YapRecencyCache<Int, Int>(capacity: capacity)
            for key in 0..<capacity { cache.insert(key, forKey: key) }
            var sum = 0
            let start = Date()
            for ask in 0..<100_000 {
                // Always the oldest: the far end of an array kept in order.
                sum &+= cache.value(forKey: ask % capacity) ?? -1
            }
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertEqual(cache.count, capacity)
            XCTAssertGreaterThanOrEqual(sum, 0)
            return elapsed
        }
        let small = (0..<5).map { _ in seconds(capacity: 8) }.min()!
        let large = (0..<5).map { _ in seconds(capacity: 4_096) }.min()!
        print(String(
            format: "Recency cache: 100,000 asks of the oldest value, %.2f ms held among 8, %.2f ms among 4,096",
            small * 1_000, large * 1_000
        ))
        // Five hundred times the values and the same work for each ask. An ask that
        // searched would be hundreds of times slower; the allowance is for a larger
        // table missing the processor's cache, and for a busy machine.
        XCTAssertLessThan(large, max(small * 12, 0.05))
    }
}
