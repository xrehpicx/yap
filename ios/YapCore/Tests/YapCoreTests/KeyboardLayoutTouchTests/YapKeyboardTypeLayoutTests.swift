import CoreGraphics
import XCTest
@testable import YapCore

/// Build 8 (0.1.87), Track A1: which keys each kind of field gets, and what Return says.
final class YapKeyboardTypeLayoutTests: XCTestCase {
    private func layout(
        _ type: YapKeyboardType, width: CGFloat = 390, layer: YapKeyboardLayer? = nil,
        globe: Bool = false, mic: Bool = false, separator: String = "."
    ) -> YapKeyLayoutSnapshot {
        YapKeyLayoutEngine.layout(YapKeyLayoutRequest(
            availableWidth: width, keyboardType: type, layer: layer,
            showsGlobe: globe, showsMic: mic, decimalSeparator: separator
        ))
    }

    private func bottomRow(_ snapshot: YapKeyLayoutSnapshot) -> [YapKeyID] {
        snapshot.rows.last ?? []
    }

    // MARK: - Raw values

    func testKeyboardTypesMirrorUIKit() {
        // UIKeyboardType's raw values, so the extension converts with one initializer.
        let expected: [(YapKeyboardType, Int)] = [
            (.default, 0), (.asciiCapable, 1), (.numbersAndPunctuation, 2), (.URL, 3), (.numberPad, 4),
            (.phonePad, 5), (.namePhonePad, 6), (.emailAddress, 7), (.decimalPad, 8), (.twitter, 9),
            (.webSearch, 10), (.asciiCapableNumberPad, 11)
        ]
        XCTAssertEqual(YapKeyboardType.allCases.count, 12)
        for (type, raw) in expected {
            XCTAssertEqual(type.rawValue, raw)
            XCTAssertEqual(YapKeyboardType(uiKeyboardTypeRawValue: raw), type)
        }
        XCTAssertEqual(YapKeyboardType(uiKeyboardTypeRawValue: 99), .default)
    }

    func testReturnKeyTypesAndAppearanceMirrorUIKit() {
        let expected: [(YapReturnKeyType, Int)] = [
            (.default, 0), (.go, 1), (.google, 2), (.join, 3), (.next, 4), (.route, 5), (.search, 6),
            (.send, 7), (.yahoo, 8), (.done, 9), (.emergencyCall, 10), (.continue, 11)
        ]
        XCTAssertEqual(YapReturnKeyType.allCases.count, 12)
        for (type, raw) in expected {
            XCTAssertEqual(type.rawValue, raw)
            XCTAssertEqual(YapReturnKeyType(uiReturnKeyTypeRawValue: raw), type)
        }
        XCTAssertEqual(YapReturnKeyType(uiReturnKeyTypeRawValue: -1), .default)

        XCTAssertEqual(YapKeyboardAppearanceMode(uiKeyboardAppearanceRawValue: 0), .default)
        XCTAssertEqual(YapKeyboardAppearanceMode(uiKeyboardAppearanceRawValue: 1), .dark)
        XCTAssertEqual(YapKeyboardAppearanceMode(uiKeyboardAppearanceRawValue: 2), .light)
        XCTAssertEqual(YapKeyboardAppearanceMode(uiKeyboardAppearanceRawValue: 7), .default)
    }

    func testTheFieldsOwnAppearanceBeatsTheAppsColourScheme() {
        XCTAssertTrue(YapKeyboardAppearanceMode.dark.isDark(fallbackIsDark: false))
        XCTAssertFalse(YapKeyboardAppearanceMode.light.isDark(fallbackIsDark: true))
        XCTAssertTrue(YapKeyboardAppearanceMode.default.isDark(fallbackIsDark: true))
        XCTAssertFalse(YapKeyboardAppearanceMode.default.isDark(fallbackIsDark: false))
    }

    // MARK: - Return key

    func testReturnKeyLabelsAndFills() {
        let expected: [(YapReturnKeyType, String, YapReturnKeyFill)] = [
            (.default, "return", .functionKey),
            (.go, "Go", .systemBlue),
            (.google, "Search", .systemBlue),
            (.join, "Join", .systemBlue),
            (.next, "Next", .functionKey),
            (.route, "Route", .systemBlue),
            (.search, "Search", .systemBlue),
            (.send, "Send", .systemBlue),
            (.done, "Done", .systemBlue),
            (.yahoo, "Search", .systemBlue),
            (.continue, "Continue", .systemBlue),
            (.emergencyCall, "Emergency Call", .functionKey)
        ]
        XCTAssertEqual(expected.count, YapReturnKeyType.allCases.count)
        for (type, label, fill) in expected {
            let state = YapReturnKeyState(type: type, isEnabled: true, compact: false)
            XCTAssertEqual(state.label, label, "\(type)")
            XCTAssertEqual(state.fill, fill, "\(type)")
            XCTAssertEqual(type.fill, fill, "\(type)")
            XCTAssertEqual(state.labelOpacity, 1)
            XCTAssertTrue(state.isEnabled)
        }
    }

    func testURLAndWebSearchFieldsNameTheirDefaultReturn() {
        for width in yapPortraitWidths {
            let url = layout(.URL, width: width)
            XCTAssertEqual(url.returnKey.label, "Go", "\(width)")
            XCTAssertEqual(url.returnKey.fill, .systemBlue, "\(width)")
            XCTAssertEqual(url.returnKey.type, .go, "\(width)")
            XCTAssertEqual(url.required(.return).label, "Go", "\(width)")
            XCTAssertTrue(url.required(.return).isEnabled)

            let search = layout(.webSearch, width: width)
            XCTAssertEqual(search.returnKey.label, "Search", "\(width)")
            XCTAssertEqual(search.returnKey.fill, .systemBlue, "\(width)")
            XCTAssertEqual(search.returnKey.type, .search, "\(width)")
            XCTAssertEqual(search.required(.return).label, "Search", "\(width)")
        }
        XCTAssertEqual(YapKeyLayoutEngine.layout(yapLandscapeRequests[0].with(.URL)).returnKey.label, "Go")
        XCTAssertEqual(YapKeyLayoutEngine.layout(yapLandscapeRequests[0].with(.webSearch)).returnKey.label, "Search")

        // Every other kind of field keeps the plain "return".
        for type in YapKeyboardType.allCases where type != .URL && type != .webSearch {
            XCTAssertEqual(type.defaultReturnKeyType, .default, "\(type)")
            XCTAssertEqual(YapReturnKeyType.default.resolved(for: type), .default, "\(type)")
            let state = YapReturnKeyState(type: .default, keyboardType: type)
            XCTAssertEqual(state.label, "return", "\(type)")
            XCTAssertEqual(state.fill, .functionKey, "\(type)")
            if !type.isKeypad {
                XCTAssertEqual(layout(type).required(.return).label, "return", "\(type)")
            }
        }

        // Whatever the field asks for outright still wins, in both.
        for keyboardType in [YapKeyboardType.URL, .webSearch] {
            for type in YapReturnKeyType.allCases where type != .default {
                let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(
                    availableWidth: 390, keyboardType: keyboardType, returnKeyType: type
                ))
                XCTAssertEqual(snapshot.returnKey.type, type, "\(keyboardType) \(type)")
                XCTAssertEqual(snapshot.returnKey.label, type.label(compact: false), "\(keyboardType) \(type)")
                XCTAssertEqual(snapshot.returnKey.fill, type.fill, "\(keyboardType) \(type)")
                XCTAssertEqual(type.resolved(for: keyboardType), type)
            }
        }
        XCTAssertEqual(YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, keyboardType: .URL, returnKeyType: .done)).returnKey.label, "Done")
        XCTAssertEqual(YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, keyboardType: .webSearch, returnKeyType: .go)).returnKey.label, "Go")
        XCTAssertEqual(YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, keyboardType: .URL, returnKeyType: .next)).returnKey.fill, .functionKey)

        // Disabled, it keeps its name and loses its blue like any other.
        let disabled = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, keyboardType: .URL, returnKeyEnabled: false))
        XCTAssertEqual(disabled.returnKey.label, "Go")
        XCTAssertEqual(disabled.returnKey.fill, .functionKey)
        XCTAssertEqual(disabled.returnKey.labelOpacity, 0.35)
        XCTAssertFalse(disabled.required(.return).isEnabled)

        // The same through the host's resolver.
        let resolved = YapReturnKeyState.resolve(
            type: .default, keyboardType: .webSearch, enablesReturnKeyAutomatically: true,
            shadowHasText: true, proxyHasText: false, compact: true
        )
        XCTAssertEqual(resolved.label, "Search")
        XCTAssertEqual(resolved.fill, .systemBlue)
        XCTAssertEqual(YapReturnKeyState.resolve(
            type: .default, enablesReturnKeyAutomatically: false, shadowHasText: false, proxyHasText: false, compact: false
        ).label, "return")
    }

    func testEmergencyCallIsShortenedOnACompactDeck() {
        XCTAssertEqual(YapReturnKeyType.emergencyCall.label(compact: true), "Call")
        XCTAssertEqual(YapReturnKeyType.emergencyCall.label(compact: false), "Emergency Call")
        // Nothing else changes with width.
        for type in YapReturnKeyType.allCases where type != .emergencyCall {
            XCTAssertEqual(type.label(compact: true), type.label(compact: false))
        }

        func label(_ width: CGFloat) -> String {
            let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: width, returnKeyType: .emergencyCall))
            XCTAssertEqual(snapshot.required(.return).label, snapshot.returnKey.label)
            XCTAssertEqual(snapshot.returnKey.fill, .functionKey)
            return snapshot.returnKey.label
        }
        XCTAssertEqual(label(320), "Call")
        XCTAssertEqual(label(375), "Call")
        XCTAssertEqual(label(390), "Emergency Call")
        XCTAssertEqual(label(430), "Emergency Call")
    }

    func testADisabledReturnLosesItsBlueAndFades() {
        for type in YapReturnKeyType.allCases {
            let state = YapReturnKeyState(type: type, isEnabled: false, compact: false)
            XCTAssertFalse(state.isEnabled)
            XCTAssertEqual(state.fill, .functionKey, "\(type)")
            XCTAssertEqual(state.labelOpacity, 0.35)
            XCTAssertEqual(state.label, type.label(compact: false))
        }
        let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, returnKeyType: .send, returnKeyEnabled: false))
        XCTAssertFalse(snapshot.required(.return).isEnabled)
        XCTAssertEqual(snapshot.required(.return).label, "Send")
        XCTAssertEqual(snapshot.returnKey.fill, .functionKey)

        let enabled = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390, returnKeyType: .send))
        XCTAssertTrue(enabled.required(.return).isEnabled)
        XCTAssertEqual(enabled.returnKey.fill, .systemBlue)
        // Enabling and disabling moves nothing.
        XCTAssertEqual(enabled.keys.map(\.visualFrame), snapshot.keys.map(\.visualFrame))
        XCTAssertTrue(enabled.request.hasSameGeometry(as: snapshot.request))
    }

    func testReturnIsDisabledOnlyWhenAskedAndTheFieldIsEmpty() {
        XCTAssertTrue(YapReturnKeyState.isEnabled(enablesReturnKeyAutomatically: false, hasText: false))
        XCTAssertTrue(YapReturnKeyState.isEnabled(enablesReturnKeyAutomatically: false, hasText: true))
        XCTAssertTrue(YapReturnKeyState.isEnabled(enablesReturnKeyAutomatically: true, hasText: true))
        XCTAssertFalse(YapReturnKeyState.isEnabled(enablesReturnKeyAutomatically: true, hasText: false))

        // The shadow and the host proxy must both say empty.
        func resolved(shadow: Bool, proxy: Bool) -> Bool {
            YapReturnKeyState.resolve(
                type: .search, enablesReturnKeyAutomatically: true,
                shadowHasText: shadow, proxyHasText: proxy, compact: false
            ).isEnabled
        }
        XCTAssertFalse(resolved(shadow: false, proxy: false))
        XCTAssertTrue(resolved(shadow: true, proxy: false))
        XCTAssertTrue(resolved(shadow: false, proxy: true))
        XCTAssertTrue(resolved(shadow: true, proxy: true))
    }

    // MARK: - Layers

    func testTheLettersLayer() {
        let snapshot = layout(.default)
        XCTAssertEqual(snapshot.layer, .letters)
        XCTAssertEqual(snapshot.rows[2].first, .shift)
        XCTAssertEqual(snapshot.rows[2].last, .delete)
        XCTAssertEqual(bottomRow(snapshot), [.layerToggle, .space, .return])
        XCTAssertEqual(snapshot.required(.layerToggle).label, "123")
        XCTAssertEqual(snapshot.required(.layerToggle).role, .layerToggle(target: .numbers))
        XCTAssertEqual(snapshot.required(.space).output, " ")
        XCTAssertEqual(snapshot.required(.return).output, "\n")
        XCTAssertEqual(snapshot.typing("q").shiftedLabel, "Q")
        XCTAssertEqual(layout(.asciiCapable).rows, snapshot.rows)
    }

    func testTheNumbersLayerHasTheSymbolsKeyOnItsThirdRow() {
        let snapshot = layout(.default, layer: .numbers)
        XCTAssertEqual(snapshot.keys(inRow: 0).compactMap(\.output).joined(), "1234567890")
        XCTAssertEqual(snapshot.keys(inRow: 1).compactMap(\.output).joined(), "-/:;()$&@\"")
        XCTAssertEqual(snapshot.keys(inRow: 2).compactMap(\.output).joined(), ".,?!'")
        XCTAssertEqual(snapshot.rows[2].first, .symbolToggle)
        XCTAssertEqual(snapshot.required(.symbolToggle).label, "#+=")
        XCTAssertEqual(snapshot.required(.symbolToggle).role, .layerToggle(target: .symbols))
        XCTAssertEqual(snapshot.rows[2].last, .delete)
        XCTAssertEqual(snapshot.required(.layerToggle).label, "ABC")
        XCTAssertEqual(snapshot.required(.layerToggle).role, .layerToggle(target: .letters))
        XCTAssertNil(snapshot.key(.shift))
        // Digits and punctuation have no shifted form.
        XCTAssertNil(snapshot.typing("1").shiftedLabel)
    }

    func testTheSymbolsLayer() {
        let snapshot = layout(.default, layer: .symbols)
        XCTAssertEqual(snapshot.keys(inRow: 0).compactMap(\.output).joined(), "[]{}#%^*+=")
        XCTAssertEqual(snapshot.keys(inRow: 1).compactMap(\.output).joined(), "_\\|~<>€£¥•")
        XCTAssertEqual(snapshot.keys(inRow: 2).compactMap(\.output).joined(), ".,?!'")
        XCTAssertEqual(snapshot.required(.symbolToggle).label, "123")
        XCTAssertEqual(snapshot.required(.symbolToggle).role, .layerToggle(target: .numbers))
        XCTAssertEqual(snapshot.required(.layerToggle).label, "ABC")
    }

    func testTheThirdRowOfNumbersSharesTheSpanOfSevenLetters() {
        let letters = layout(.default)
        let numbers = layout(.default, layer: .numbers)
        XCTAssertEqual(numbers.typing(".").visualFrame.minX, letters.typing("z").visualFrame.minX, accuracy: 0.001)
        XCTAssertEqual(numbers.typing("'").visualFrame.maxX, letters.typing("m").visualFrame.maxX, accuracy: 0.001)
        XCTAssertEqual(numbers.required(.symbolToggle).visualFrame, letters.required(.shift).visualFrame)
        XCTAssertEqual(numbers.required(.delete).visualFrame, letters.required(.delete).visualFrame)
    }

    // MARK: - Bottom rows by field type

    func testGlobeAndMicAppearOnlyWhenAskedFor() {
        let plain = layout(.default)
        XCTAssertNil(plain.key(.globe))
        XCTAssertNil(plain.key(.mic))

        let globe = layout(.default, globe: true)
        XCTAssertEqual(bottomRow(globe), [.layerToggle, .globe, .space, .return])
        let both = layout(.default, globe: true, mic: true)
        XCTAssertEqual(bottomRow(both), [.layerToggle, .globe, .mic, .space, .return])
        XCTAssertEqual(bottomRow(layout(.default, mic: true)), [.layerToggle, .mic, .space, .return])

        // `123` is the same key in all of them, and Space has what the others leave.
        for other in [globe, both] {
            XCTAssertEqual(other.required(.layerToggle).visualFrame, plain.required(.layerToggle).visualFrame)
            XCTAssertEqual(other.required(.return).visualFrame, plain.required(.return).visualFrame)
        }
        let spaces = [plain, globe, both].map { $0.required(.space).visualFrame.width }
        XCTAssertGreaterThan(spaces[0], spaces[1])
        XCTAssertGreaterThan(spaces[1], spaces[2])
        // On Yap's own keyboard, with neither: wider than six letters.
        let unit = plain.required(.character("q")).visualFrame.width
        XCTAssertGreaterThan(spaces[0], 6 * unit)
        XCTAssertGreaterThan(spaces[0], 0.5 * plain.size.width)
        XCTAssertEqual(globe.required(.globe).role, .globe)
        XCTAssertEqual(both.required(.mic).role, .mic)
    }

    func testURLFieldsHaveDotSlashDotComAndNoSpace() {
        for width in yapPortraitWidths {
            let snapshot = layout(.URL, width: width)
            XCTAssertEqual(snapshot.layer, .letters)
            XCTAssertEqual(bottomRow(snapshot), [.layerToggle, .bottomRow("."), .bottomRow("/"), .bottomRow(".com"), .return], "\(width)")
            XCTAssertNil(snapshot.key(.space))
            XCTAssertNil(snapshot.key(role: .space))
            XCTAssertEqual(snapshot.required(.bottomRow(".com")).output, ".com")
            XCTAssertEqual(snapshot.required(.bottomRow(".com")).alternates, [".com", ".net", ".org", ".edu", ".us"])
            XCTAssertEqual(snapshot.required(.bottomRow("/")).output, "/")
            XCTAssertEqual(snapshot.required(.bottomRow(".")).output, ".")
        }
        XCTAssertFalse(YapKeyboardType.URL.hasSpaceKey)
        // A Globe fits; a Mic is never offered here.
        XCTAssertEqual(
            bottomRow(layout(.URL, globe: true, mic: true)),
            [.layerToggle, .globe, .bottomRow("."), .bottomRow("/"), .bottomRow(".com"), .return]
        )
        // The numbers layer of a URL field has no Space either.
        XCTAssertNil(layout(.URL, layer: .numbers).key(.space))
    }

    func testEmailFieldsKeepACompactSpaceBesideAtAndDot() {
        for width in yapPortraitWidths {
            let snapshot = layout(.emailAddress, width: width)
            XCTAssertEqual(bottomRow(snapshot), [.layerToggle, .space, .bottomRow("@"), .bottomRow("."), .return], "\(width)")
            let space = snapshot.required(.space).visualFrame.width
            XCTAssertLessThan(space, layout(.default, width: width).required(.space).visualFrame.width)
            XCTAssertGreaterThan(space, snapshot.required(.bottomRow("@")).visualFrame.width)
            XCTAssertEqual(snapshot.required(.bottomRow("@")).output, "@")
            XCTAssertEqual(snapshot.required(.bottomRow(".")).alternates, [".", ".com", ".net", ".org", ".edu", ".us"])
        }
        XCTAssertTrue(YapKeyboardType.emailAddress.hasSpaceKey)
        XCTAssertNil(layout(.emailAddress, mic: true).key(.mic))
    }

    func testWebSearchFieldsHaveADotBesideSpace() {
        let snapshot = layout(.webSearch)
        XCTAssertEqual(bottomRow(snapshot), [.layerToggle, .space, .bottomRow("."), .return])
        XCTAssertEqual(
            bottomRow(layout(.webSearch, globe: true, mic: true)),
            [.layerToggle, .globe, .mic, .space, .bottomRow("."), .return]
        )
    }

    func testTwitterFieldsKeepWideSpaceWithCompactAtAndHashAlternate() {
        for width in yapPortraitWidths {
            let snapshot = layout(.twitter, width: width)
            let plain = layout(.default, width: width)
            XCTAssertEqual(bottomRow(snapshot), [.layerToggle, .space, .bottomRow("@"), .return], "\(width)")
            let at = snapshot.required(.bottomRow("@"))
            XCTAssertEqual(at.output, "@")
            XCTAssertEqual(at.alternates, ["@", "#"])
            let space = snapshot.required(.space)
            let plainSpace = plain.required(.space)
            // Social comment fields (Instagram, X, Threads) keep Space within 90% of default
            // width and well past screen centre so right-thumb taps never miss onto `@`.
            XCTAssertGreaterThan(space.visualFrame.width, plainSpace.visualFrame.width * 0.9, "\(width)")
            XCTAssertGreaterThan(space.visualFrame.maxX, width * 0.68, "\(width)")
            XCTAssertGreaterThan(at.visualFrame.minX, width * 0.70, "\(width)")
            // `@` yields 60% of the gutter beside Space to Space.
            let gutter = at.visualFrame.minX - space.visualFrame.maxX
            XCTAssertEqual(space.hitFrame.maxX - space.visualFrame.maxX, gutter * 0.6, accuracy: 0.001, "\(width)")
        }
        XCTAssertNil(layout(.twitter, mic: true).key(.mic))
    }

    func testNumbersAndPunctuationOpensOnNumbers() {
        let snapshot = layout(.numbersAndPunctuation)
        XCTAssertEqual(YapKeyboardType.numbersAndPunctuation.initialLayer, .numbers)
        XCTAssertEqual(snapshot.layer, .numbers)
        XCTAssertEqual(snapshot.keys(inRow: 0).compactMap(\.output).joined(), "1234567890")
        XCTAssertEqual(snapshot.required(.layerToggle).label, "ABC")
        XCTAssertEqual(snapshot.required(.symbolToggle).label, "#+=")
        XCTAssertEqual(bottomRow(snapshot), [.layerToggle, .space, .return])
        // Letters are a tap away, and Space, Return and an apostrophe go back to them as
        // in any other field: only the layer the field opens on is different.
        XCTAssertEqual(layout(.numbersAndPunctuation, layer: .letters).layer, .letters)
        XCTAssertTrue(YapKeyboardType.numbersAndPunctuation.returnsToLettersAutomatically)
        XCTAssertTrue(YapKeyboardType.default.returnsToLettersAutomatically)
        for type in YapKeyboardType.allCases {
            XCTAssertEqual(type.returnsToLettersAutomatically, !type.isKeypad, "\(type)")
            XCTAssertEqual(type.returnsToLettersAutomatically, type.availableLayers.contains(.letters), "\(type)")
        }
    }

    // MARK: - Keypads

    func testNumberPadsAreThreeByFour() {
        for type in [YapKeyboardType.numberPad, .asciiCapableNumberPad] {
            for width in yapPortraitWidths {
                let snapshot = layout(type, width: width)
                XCTAssertEqual(snapshot.layer, .numberPad)
                XCTAssertEqual(snapshot.rows.map(\.count), [3, 3, 3, 3])
                XCTAssertEqual(snapshot.keys(inRow: 0).compactMap(\.output), ["1", "2", "3"])
                XCTAssertEqual(snapshot.keys(inRow: 1).compactMap(\.output), ["4", "5", "6"])
                XCTAssertEqual(snapshot.keys(inRow: 2).compactMap(\.output), ["7", "8", "9"])
                XCTAssertEqual(bottomRow(snapshot), [.blank, .character("0"), .delete])
                XCTAssertFalse(snapshot.required(.blank).isEnabled)
                XCTAssertEqual(snapshot.required(.blank).role, .blank)
                XCTAssertNil(snapshot.key(.return))
                XCTAssertNil(snapshot.key(.space))
                XCTAssertNil(snapshot.key(.layerToggle))
                XCTAssertEqual(snapshot.typing("2").secondaryLabel, "ABC")
                XCTAssertEqual(snapshot.typing("9").secondaryLabel, "WXYZ")
                XCTAssertNil(snapshot.typing("1").secondaryLabel)
                // Three equal columns.
                let widths = snapshot.keys.map(\.visualFrame.width)
                XCTAssertEqual(widths.max()!, widths.min()!, accuracy: 0.001)
            }
            // The corner holds the Globe when the host asks for one.
            XCTAssertEqual(bottomRow(layout(type, globe: true)), [.globe, .character("0"), .delete])
            // A number pad has one layer whatever is asked for.
            XCTAssertEqual(layout(type, layer: .letters).layer, .numberPad)
            XCTAssertEqual(type.availableLayers, [.numberPad])
        }
    }

    func testTheDecimalPadUsesTheLocalesSeparator() {
        let dot = layout(.decimalPad)
        XCTAssertEqual(bottomRow(dot), [.character("."), .character("0"), .delete])
        XCTAssertEqual(dot.typing(".").label, ".")

        let comma = layout(.decimalPad, separator: ",")
        XCTAssertEqual(bottomRow(comma), [.character(","), .character("0"), .delete])
        XCTAssertEqual(comma.typing(",").output, ",")
        XCTAssertNil(comma.key(typing: "."))

        let arabic = layout(.decimalPad, separator: "٫")
        XCTAssertEqual(arabic.keys(inRow: 3).first?.output, "٫")
        // No separator given is a dot, never an empty key.
        XCTAssertEqual(layout(.decimalPad, separator: "").keys(inRow: 3).first?.output, ".")
        XCTAssertEqual(YapKeyLayoutEngine.decimalSeparator(for: Locale(identifier: "en_US")), ".")
        XCTAssertEqual(YapKeyLayoutEngine.decimalSeparator(for: Locale(identifier: "de_DE")), ",")
        XCTAssertEqual(
            layout(.decimalPad, separator: YapKeyLayoutEngine.decimalSeparator(for: Locale(identifier: "fr_FR"))).keys(inRow: 3).first?.output,
            ","
        )
        // The separator key stays put even when a Globe is wanted.
        XCTAssertEqual(bottomRow(layout(.decimalPad, globe: true)), [.character("."), .character("0"), .delete])
    }

    func testThePhonePadIsADefensiveKeypad() {
        let snapshot = layout(.phonePad)
        XCTAssertEqual(snapshot.layer, .numberPad)
        XCTAssertEqual(snapshot.rows.map(\.count), [3, 3, 3, 3])
        let corner = snapshot.keys(inRow: 3)[0]
        XCTAssertEqual(corner.output, "+")
        XCTAssertEqual(corner.label, "+*#")
        XCTAssertEqual(corner.alternates, ["+", "*", "#", ",", ";"])
        XCTAssertEqual(snapshot.keys(inRow: 3).map(\.id), [.character("+"), .character("0"), .delete])
    }

    func testTheNamePhonePadFallsBackToLetters() {
        let snapshot = layout(.namePhonePad)
        XCTAssertEqual(snapshot.layer, .letters)
        XCTAssertEqual(snapshot.keys(inRow: 0).compactMap(\.output).joined(), "qwertyuiop")
        XCTAssertEqual(bottomRow(snapshot), [.layerToggle, .space, .return])
        XCTAssertFalse(YapKeyboardType.namePhonePad.isKeypad)
        XCTAssertFalse(YapKeyboardType.namePhonePad.allowsAdaptiveHitboxes)
    }

    func testEveryTypeHasUniqueKeyIDsOnEveryLayer() {
        for type in YapKeyboardType.allCases {
            for layer in type.availableLayers {
                for extras in [false, true] {
                    let snapshot = layout(type, layer: layer, globe: extras, mic: extras)
                    XCTAssertEqual(Set(snapshot.keys.map(\.id)).count, snapshot.keys.count, "\(type) \(layer)")
                    XCTAssertEqual(snapshot.rows.count, 4, "\(type) \(layer)")
                    for key in snapshot.keys {
                        XCTAssertEqual(snapshot.key(key.id), key)
                    }
                }
            }
        }
    }

    func testKeyboardTypePolicy() {
        let adaptive: Set<YapKeyboardType> = [.default, .asciiCapable, .webSearch, .twitter]
        let mic: Set<YapKeyboardType> = [.default, .asciiCapable, .webSearch]
        for type in YapKeyboardType.allCases {
            XCTAssertEqual(type.allowsAdaptiveHitboxes, adaptive.contains(type), "\(type)")
            XCTAssertEqual(type.allowsMicKey, mic.contains(type), "\(type)")
            XCTAssertEqual(type.resolvedLayer(nil), type.initialLayer)
            XCTAssertTrue(type.availableLayers.contains(type.initialLayer))
        }
        XCTAssertEqual(YapKeyboardType.default.resolvedLayer(.numberPad), .letters)
        XCTAssertEqual(YapKeyboardType.default.resolvedLayer(.symbols), .symbols)
    }
}
