import XCTest
@testable import YapCore

/// A look of its own for each function key: that no color can be picked that leaves a key
/// unreadable, that none of them is ever taken for the live microphone, what another theme
/// lends, and how all of it is kept.
final class YapFunctionKeyCustomizationTests: XCTestCase {
    private typealias Theme = YapKeyboardTheme

    private var everyVariant: [YapKeyboardThemeVariant] {
        YapKeyboardThemeID.allCases.flatMap { [Theme.variant($0, isDark: false), Theme.variant($0, isDark: true)] }
    }

    /// The color cube in six steps, and the greys where black and white are as far.
    private let cube: [UInt32] = {
        let steps: [UInt32] = [0, 51, 102, 153, 204, 255]
        let colors = steps.flatMap { r in steps.flatMap { g in steps.map { b in r << 16 | g << 8 | b } } }
        return colors + (100...139).map { $0 << 16 | $0 << 8 | $0 }
    }()

    private func face(_ fill: YapThemeColor, _ variant: YapKeyboardThemeVariant) -> YapThemeColor {
        YapKeycapInk.face(fill, variant.surface)
    }

    private func isAtLeast(_ value: Double, _ floor: Double) -> Bool { value >= floor - 1e-9 }

    // MARK: - Which Key

    func testAKeyIsFoundByItsRole() {
        XCTAssertEqual(YapFunctionKey.allCases.map(\.title), ["Shift", "123", "Globe", "Microphone", "Space", "Return", "Delete"])
        XCTAssertEqual(YapFunctionKey(role: .layerToggle(target: .symbols)), .mode)
        XCTAssertEqual(YapFunctionKey(role: .return), .returnKey)
        XCTAssertNil(YapFunctionKey(role: .character))
        XCTAssertNil(YapFunctionKey(role: .blank))
        XCTAssertNil(YapFunctionKey(role: .blank, action: .escape), "a key of a row over the letters")
        XCTAssertEqual(YapFunctionKey(role: .blank, action: .emoji), .globe)
    }

    // MARK: - The Ink Engine

    /// No color, on no theme, in no finish, leaves a legend that cannot be read.
    func testNoColorCanMakeAKeyUnreadable() {
        var lowest = (legend: 99.0, pressed: 99.0, active: 99.0, apart: 99.0, increased: 99.0, line: 99.0)
        for variant in everyVariant {
            let seat = variant.modifier.fill
            for finish in YapFunctionKeyFinish.allCases where finish != .themeDefault {
                for hex in cube {
                    for increased in [false, true] {
                        let cap = YapKeycapInk.keycap(
                            YapThemeColor(hex), finish: finish, seat: seat, on: variant, increaseContrast: increased
                        )
                        let ground = face(cap.fill, variant)
                        let ratio = cap.legend.contrast(against: ground)
                        if increased {
                            lowest.increased = min(lowest.increased, ratio)
                        } else {
                            lowest.legend = min(lowest.legend, ratio)
                        }
                        lowest.pressed = min(lowest.pressed, cap.legend.contrast(against: face(cap.pressedFill, variant)))
                        lowest.active = min(
                            lowest.active, cap.active.legend.contrast(against: face(cap.active.fill, variant))
                        )
                        lowest.apart = min(lowest.apart, cap.active.fill.contrast(against: cap.fill))
                        if finish == .outline, let line = cap.stroke {
                            lowest.line = min(lowest.line, line.contrast(against: cap.fill))
                        }
                        if cap.pressedFill == cap.fill || cap.fill.alpha != 1 || cap.active.fill.alpha != 1 {
                            XCTFail("\(variant.themeID.rawValue) \(finish.rawValue) \(String(hex, radix: 16))")
                        }
                    }
                }
            }
        }
        XCTAssertTrue(isAtLeast(lowest.legend, 4.5), "\(lowest)")
        XCTAssertTrue(isAtLeast(lowest.pressed, 3), "\(lowest)")
        XCTAssertTrue(isAtLeast(lowest.active, 4.5), "\(lowest)")
        XCTAssertTrue(isAtLeast(lowest.apart, 1.9), "\(lowest)")
        XCTAssertTrue(isAtLeast(lowest.increased, 7), "\(lowest)")
        XCTAssertTrue(isAtLeast(lowest.line, 3), "\(lowest)")
    }

    func testAnInkKeepsTheHueOfItsColor() {
        let paper = Theme.variant(.editorialPaper, isDark: false)
        let cap = YapKeycapInk.keycap(
            YapThemeColor(0xE2432A), finish: .accentFill, seat: paper.delete.fill, on: paper, increaseContrast: false
        )
        XCTAssertEqual(cap.fill, YapThemeColor(0xE2432A))
        XCTAssertNotEqual(cap.legend, .black)
        XCTAssertNotEqual(cap.legend, .white)
        XCTAssertGreaterThan(cap.legend.red, cap.legend.blue)
        // With Increase Contrast on it is black or white, as every other legend is.
        let increased = YapKeycapInk.keycap(
            YapThemeColor(0xE2432A), finish: .accentFill, seat: paper.delete.fill, on: paper, increaseContrast: true
        )
        XCTAssertTrue(increased.legend == .black || increased.legend == .white)
    }

    func testACapNeverVanishesIntoTheTray() throws {
        let black = Theme.variant(.swissGrid, isDark: true)
        func delete(_ swatch: YapKeycapSwatch) throws -> YapResolvedKeycap {
            try XCTUnwrap(black.keycap(.delete, style: YapFunctionKeyStyle(color: .swatch(swatch)), increaseContrast: false))
        }
        XCTAssertNotNil(try delete(.obsidian).stroke, "near black on black has a line round it")
        XCTAssertNil(try delete(.vermilion).stroke)
    }

    func testTheSwatchesReadOnAFlatCapInTheirOwnHue() {
        XCTAssertEqual(YapKeycapSwatch.allCases.count, 12)
        XCTAssertEqual(Set(YapKeycapSwatch.allCases.map(\.title)).count, 12)
        for isDark in [false, true] {
            let flat = Theme.variant(.leicaNoctilux, isDark: isDark)
            XCTAssertEqual(Set(YapKeycapSwatch.allCases.map { $0.color(isDark: isDark) }).count, 12)
            for swatch in YapKeycapSwatch.allCases {
                let cap = flat.keycap(.delete, style: YapFunctionKeyStyle(color: .swatch(swatch)), increaseContrast: false)
                XCTAssertEqual(cap?.fill, swatch.color(isDark: isDark))
            }
        }
        // Smoked Glass is there to be seen through; a finish that was chosen stays.
        XCTAssertEqual(YapFunctionKeyStyle.matchTheme.picking(.smokedGlass).finish, .tintedGlass)
        XCTAssertEqual(YapFunctionKeyStyle(finish: .outline).picking(.smokedGlass).finish, .outline)
        XCTAssertEqual(YapFunctionKeyStyle.matchTheme.picking(.brass).finish, .themeDefault)
    }

    // MARK: - The Microphone

    /// A key filled with Yap's orange says that Yap is listening. Nothing at rest may.
    func testTheMicrophoneAtRestNeverLooksLive() throws {
        for variant in everyVariant {
            for finish in YapFunctionKeyFinish.allCases {
                let colors = cube.map { YapFunctionKeyColor.custom(hex: $0) } + YapKeycapSwatch.allCases.map { .swatch($0) }
                    + YapKeyboardThemeID.allCases.map { .borrowed($0) } + [.theme, .custom(hex: 0xFF6B2C)]
                for color in colors {
                    guard let cap = variant.keycap(
                        .mic, style: YapFunctionKeyStyle(color: color, finish: finish), increaseContrast: false
                    ) else { continue }
                    if YapKeycapInk.looksLive(cap.fill) {
                        XCTFail("\(variant.themeID.rawValue) \(finish.rawValue) \(color.storageValue)")
                    }
                }
            }
            let vermilion = YapFunctionKeyStyle(color: .swatch(.vermilion))
            let mic = try XCTUnwrap(variant.keycap(.mic, style: vermilion, increaseContrast: false))
            let color = YapKeycapSwatch.vermilion.color(isDark: variant.isDark)
            XCTAssertEqual(mic.fill, variant.trayBackdrop.mixed(with: color, 0.08), "an outline, on the tray's own color")
            XCTAssertNotNil(mic.stroke, variant.themeID.rawValue)
            XCTAssertEqual(mic.strokeWidth, YapKeycapInk.outlineWidth)
            // Only the microphone: on Delete it is a solid cap.
            let delete = try XCTUnwrap(variant.keycap(.delete, style: vermilion, increaseContrast: false))
            XCTAssertEqual(delete.fill, color)
        }
        XCTAssertTrue(YapKeycapInk.looksLive(YapThemeColor(0xFF6B2C)))
        XCTAssertFalse(YapKeycapInk.looksLive(YapKeycapSwatch.signalYellow.color(isDark: false)))
    }

    // MARK: - Borrowing

    func testAThemeLendsItsCapForTheSameKey() throws {
        func borrow(
            _ key: YapFunctionKey, from lender: YapKeyboardThemeID, on theme: YapKeyboardThemeID, isDark: Bool = false
        ) -> YapResolvedKeycap? {
            Theme.variant(theme, isDark: isDark).keycap(
                key, style: YapFunctionKeyStyle(color: .borrowed(lender)), increaseContrast: false
            )
        }
        let red = try XCTUnwrap(borrow(.returnKey, from: .leicaNoctilux, on: .porcelainSculpt))
        XCTAssertEqual(red.fill, YapThemeColor(0xE2001A))
        XCTAssertGreaterThanOrEqual(red.legend.contrast(against: red.fill), 3)
        XCTAssertEqual(try XCTUnwrap(borrow(.delete, from: .bramsOrange, on: .porcelainSculpt)).fill, YapThemeColor(0xF0792B))
        XCTAssertEqual(
            try XCTUnwrap(borrow(.delete, from: .bramsOrange, on: .porcelainSculpt, isDark: true)).fill, YapThemeColor(0xD9591C)
        )
        XCTAssertEqual(
            try XCTUnwrap(borrow(.space, from: .graphiteBrass, on: .porcelainSculpt)).fill,
            Theme.variant(.graphiteBrass, isDark: false).alpha.fill, "its Space is its letter cap"
        )
        // From itself it is its own: nothing for the deck to draw apart.
        XCTAssertNil(borrow(.returnKey, from: .nordicSlate, on: .nordicSlate))
        // Every lender on every theme can be read.
        for variant in everyVariant {
            for key in YapFunctionKey.allCases {
                for lender in YapKeyboardThemeID.allCases where lender != variant.themeID {
                    for increased in [false, true] {
                        let cap = try XCTUnwrap(variant.keycap(
                            key, style: YapFunctionKeyStyle(color: .borrowed(lender)), increaseContrast: increased
                        ))
                        let floor = increased ? 7 : key == .returnKey || key == .delete ? 3 : 4.5
                        let ratio = cap.legend.contrast(against: face(cap.fill, variant))
                        if !isAtLeast(ratio, floor) {
                            XCTFail("\(key) from \(lender.rawValue) on \(variant.themeID.rawValue): \(ratio)")
                        }
                    }
                }
            }
        }
    }

    func testTheThemesOwnKeysAreItsOwn() throws {
        for variant in everyVariant {
            for key in YapFunctionKey.allCases {
                let cap = variant.keycap(key, style: .matchTheme, increaseContrast: false)
                XCTAssertEqual(cap?.fill, variant.keyFinishes[key]?.fill, "\(variant.themeID.rawValue) \(key)")
                XCTAssertEqual(cap?.legend, variant.keyFinishes[key]?.legend)
                if let cap { XCTAssertEqual(cap.active, variant.activeModifier, "Shift while on stays the theme's") }
            }
        }
        // Fill with no color chosen is the accent, where the theme's cap is a plain one.
        let porcelain = Theme.variant(.porcelainSculpt, isDark: false)
        let fill = YapFunctionKeyStyle(finish: .accentFill)
        XCTAssertEqual(porcelain.keycap(.delete, style: fill, increaseContrast: false)?.fill, porcelain.accent)
        let orange = Theme.variant(.bramsOrange, isDark: false)
        XCTAssertEqual(orange.keycap(.delete, style: fill, increaseContrast: false)?.fill, orange.delete.fill)
    }

    func testShiftWhileOnIsToldFromShiftAtRest() throws {
        for variant in everyVariant {
            for finish in YapFunctionKeyFinish.allCases {
                for swatch in YapKeycapSwatch.allCases {
                    let cap = try XCTUnwrap(variant.keycap(
                        .shift, style: YapFunctionKeyStyle(color: .swatch(swatch), finish: finish), increaseContrast: false
                    ))
                    let name = "\(variant.themeID.rawValue) \(finish.rawValue) \(swatch.rawValue)"
                    XCTAssertGreaterThanOrEqual(cap.active.fill.contrast(against: cap.fill), 1.9, name)
                    XCTAssertTrue(isAtLeast(cap.active.legend.contrast(against: face(cap.active.fill, variant)), 4.5), name)
                }
            }
        }
    }

    // MARK: - Storage

    private func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func craft(_ text: String) throws -> YapKeycapCraftConfig {
        try JSONDecoder().decode(YapKeycapCraftConfig.self, from: Data(text.utf8))
    }

    func testEveryColorAndFinishRoundTripsAndOneUnreadableCostsOnlyItself() throws {
        let colors: [YapFunctionKeyColor] = [.theme, .custom(hex: 0x0A0B0C)]
            + YapKeyboardThemeID.allCases.map { .borrowed($0) } + YapKeycapSwatch.allCases.map { .swatch($0) }
        for color in colors {
            XCTAssertEqual(YapFunctionKeyColor(storageValue: color.storageValue), color)
            for finish in YapFunctionKeyFinish.allCases {
                let style = YapFunctionKeyStyle(color: color, finish: finish)
                let all = YapFunctionKeyCustomization(Dictionary(uniqueKeysWithValues: YapFunctionKey.allCases.map { ($0, style) }))
                XCTAssertEqual(try JSONDecoder().decode(YapFunctionKeyCustomization.self, from: Data(json(all).utf8)), all)
            }
        }
        let some = YapFunctionKeyCustomization([
            .delete: YapFunctionKeyStyle(color: .swatch(.vermilion)),
            .space: YapFunctionKeyStyle(color: .custom(hex: 0xC9A35E), finish: .tintedGlass)
        ])
        XCTAssertEqual(
            try json(some),
            ##"{"delete":{"color":"swatch:vermilion","finish":"themeDefault"},"space":{"color":"#C9A35E","finish":"tintedGlass"}}"##
        )
        // A keyboard nobody styled saves nothing about it.
        XCTAssertFalse(try json(YapKeycapCraftConfig.default).contains("functionKeys"))
        XCTAssertEqual(try craft(json(YapKeycapCraftConfig.default)), .default)

        let later = try craft(##"{"functionKeys":{"delete":{"color":"swatch:plasma"},"hyper":{"color":"#FF0000"}}}"##)
        XCTAssertTrue(later.functionKeys.isDefault)
        let odd = try craft(##"{"functionKeys":{"delete":{"color":"#FF0000","finish":"velvet"},"shift":7,"space":{"finish":"outline"}}}"##)
        XCTAssertEqual(odd.functionKeys[.delete], YapFunctionKeyStyle(color: .custom(hex: 0xFF0000)))
        XCTAssertEqual(odd.functionKeys[.space], YapFunctionKeyStyle(finish: .outline))
        XCTAssertEqual(odd.functionKeys.customizedKeys, [.space, .delete])
    }

    func testTheThreeAccentsMoveOver() throws {
        let old = try craft(##"{"accents":{"action":"#FF5A1F","delete":"#112233"}}"##)
        XCTAssertEqual(old.functionKeys[.returnKey], YapFunctionKeyStyle(color: .custom(hex: 0xFF5A1F)))
        XCTAssertEqual(old.functionKeys[.delete], YapFunctionKeyStyle(color: .custom(hex: 0x112233)))
        XCTAssertTrue(old.functionKeys[.space].isMatchTheme)
        XCTAssertEqual(old.accents, YapEditionAccents())
        let again = try json(old)
        XCTAssertTrue(again.contains("functionKeys"))
        XCTAssertEqual(try craft(again), old)
        // The key is the color it was, on the theme it was on.
        let paper = Theme.variant(.editorialPaper, isDark: false)
        XCTAssertEqual(
            paper.keycap(.returnKey, style: old.functionKeys[.returnKey], increaseContrast: false)?.fill, YapThemeColor(0xFF5A1F)
        )
        // Data that has both is read as it is.
        let both = try craft(##"{"accents":{"action":"#FF5A1F"},"functionKeys":{"delete":{"color":"swatch:mint"}}}"##)
        XCTAssertEqual(both.accents.action, YapAccentTint(0xFF5A1F))
        XCTAssertTrue(both.functionKeys[.returnKey].isMatchTheme)
    }

    func testResettingOneKeyLeavesTheOthersAndResettingAllIsTheDefault() {
        let brass = YapFunctionKeyStyle(color: .swatch(.brass))
        var keys = YapFunctionKeyCustomization(Dictionary(uniqueKeysWithValues: YapFunctionKey.allCases.map { ($0, brass) }))
        XCTAssertEqual(keys.customizedKeys, YapFunctionKey.allCases)
        keys.reset(.delete)
        XCTAssertEqual(keys.customizedKeys, YapFunctionKey.allCases.filter { $0 != .delete })
        keys[.shift] = .matchTheme
        XCTAssertFalse(keys.customizedKeys.contains(.shift), "a key that matches the theme is not kept")
        var prefs = YapKeyboardPreferences.default
        prefs.customization.craft.functionKeys = keys
        XCTAssertFalse(prefs.isAtDefaults)
        XCTAssertTrue(prefs.resettingSettings().customization.craft.functionKeys.isDefault)
        XCTAssertTrue(prefs.customization.resettingStudio.craft.functionKeys.isDefault)
        keys.resetAll()
        XCTAssertEqual(keys, .default)
    }

    // MARK: - On the Deck

    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The hosted tests put it to the real renderer. This holds the wiring in place where they
    /// do not run.
    func testStyledKeysAreWarmedAndTheLiveMicrophoneIsYapsOwn() throws {
        let renderer = try source("Shared/Keyboard/YapKeycapRenderer.swift")
        XCTAssertTrue(renderer.contains("guard let own = palette.keycaps[key] else { continue }"), "drawn before it is needed")
        XCTAssertTrue(renderer.contains("glyphColor = YapKeyboardVoiceAccent.glyph\n            own = nil"))
        XCTAssertTrue(renderer.contains("own?.isCustom != true"), "a styled key is not whispered")
        let palette = try source("Shared/Keyboard/YapKeyboardSurfacePalette.swift")
        XCTAssertTrue(palette.contains("theme.keycap(key, style: style, increaseContrast: contrast)"))
        // The voice keyboard asks the same place.
        let view = try source("Shared/YapKeyboardView.swift")
        XCTAssertTrue(view.contains("variant.keycap(key, style: craft.functionKeys[key], increaseContrast: increaseContrast)"))
        XCTAssertTrue(view.contains("mic.isAccentFilled ? YapTheme.accent : (isVoiceDown"))
        let hosted = try source("YapKeyboardTests/YapKeyboardHostedLayoutTests.swift")
        XCTAssertTrue(hosted.contains("func testSevenStyledKeysAreWarmedAndHoldAtMostTwentyFourImages() throws {"))
        XCTAssertTrue(hosted.contains("func testStylingOneKeyWhileUpDrawsNoLetterCapAgain() throws {"))
    }
}
