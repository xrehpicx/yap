import XCTest
@testable import YapCore

/// Yap Keyboard's themes: which there are, that every one has a Light and a Dark of its
/// own, how a theme is saved and read back, how Auto, Light and Dark resolve, and the two
/// themes whose rules are about legends: Blank and Analog Orange.
///
/// Legibility is measured as the eye gets it: a legend printed at part strength is laid
/// over its cap first, and the contrast is that of the color that comes out.
///
/// The UIKit side (the keycap images, the deck, the picker) cannot run on the Mac, so its
/// wiring is read from the source, as the other keyboard tests do.
final class YapKeyboardThemeTests: XCTestCase {
    private typealias Theme = YapKeyboardTheme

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

    private func count(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    /// The files an Xcode target compiles, by name.
    private func sources(ofTarget name: String) throws -> Set<String> {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        let target = try XCTUnwrap(project.range(of: "/* \(name) */ = {\n\t\t\tisa = PBXNativeTarget;"), name)
        let phases = project[target.upperBound...]
        let phaseLine = try XCTUnwrap(phases.range(of: " /* Sources */,"))
        let phaseID = phases[..<phaseLine.lowerBound].suffix(24)
        let phase = try XCTUnwrap(project.range(of: "\(phaseID) /* Sources */ = {"))
        let end = try XCTUnwrap(project[phase.upperBound...].range(of: ");"))
        return Set(project[phase.upperBound..<end.lowerBound].components(separatedBy: .newlines).compactMap { line in
            guard let open = line.range(of: "/* "), let close = line.range(of: " in Sources */") else { return nil }
            return String(line[open.upperBound..<close.lowerBound])
        })
    }

    private func json(_ text: String) -> Data {
        Data(text.utf8)
    }

    private var everyVariant: [YapKeyboardThemeVariant] {
        YapKeyboardThemeID.allCases.flatMap { [Theme.variant($0, isDark: false), Theme.variant($0, isDark: true)] }
    }

    /// The colors that make a variant what it is, for telling two apart.
    private func signature(_ variant: YapKeyboardThemeVariant) -> [YapThemeColor?] {
        [
            variant.tray, variant.trayInk,
            variant.alpha.fill, variant.alpha.legend,
            variant.modifier.fill, variant.modifier.legend,
            variant.action.fill, variant.action.legend,
            variant.space.fill, variant.delete.fill
        ]
    }

    // MARK: - The Thirty-Six

    func testThereAreThirtySixThemesTheOlderSixteenFirst() {
        XCTAssertEqual(YapKeyboardThemeID.allCases, [
            .systemGlass, .glassBlank, .phantomGlass, .porcelainSculpt, .bramsOrange, .blank, .atelierBraun, .hhkbClassic, .leicaNoctilux,
            .editorialPaper, .matchaBotanical, .nordicSlate, .kyotoClay, .draftsmanMono, .graphiteBrass, .swissGrid,
            .fieldSynth, .drumMachine, .cassetteBlue, .instantFilm, .yellowBox, .pocketConsole, .amberCRT, .ePaper,
            .valentine, .seafoam, .titanium, .espressoLeather, .risoPrint, .urushi, .chalkboard, .bauhaus,
            .smokedSapphire, .glacier, .atomicViolet, .apothecary
        ])
        XCTAssertEqual(YapKeyboardThemeID.allCases.count, 36)
        XCTAssertEqual(YapKeyboardThemeID.defaultTheme, .systemGlass)
        XCTAssertEqual(YapKeyboardThemeID.allCases.first, .systemGlass, "the default leads the list")

        // The raw values are what is saved: none may change.
        XCTAssertEqual(YapKeyboardThemeID.allCases.map(\.rawValue), [
            "systemGlass", "glassBlank", "phantomGlass", "porcelainSculpt", "bramsOrange", "blank", "atelierBraun", "hhkbClassic", "leicaNoctilux",
            "editorialPaper", "matchaBotanical", "nordicSlate", "kyotoClay", "draftsmanMono", "graphiteBrass", "swissGrid",
            "fieldSynth", "drumMachine", "cassetteBlue", "instantFilm", "yellowBox", "pocketConsole", "amberCRT",
            "ePaper", "valentine", "seafoam", "titanium", "espressoLeather", "risoPrint", "urushi",
            "chalkboard", "bauhaus", "smokedSapphire", "glacier", "atomicViolet", "apothecary"
        ])
        for theme in YapKeyboardThemeID.allCases {
            XCTAssertEqual(theme.id, theme.rawValue)
        }
    }

    func testEveryThemeIsNamedForThePicker() {
        XCTAssertEqual(YapKeyboardThemeID.allCases.map(\.displayName), [
            "System Glass", "Glass Blank", "Phantom", "Porcelain", "Analog Orange", "Blank", "Atelier", "Classic Topre", "Noctilux",
            "Editorial Paper", "Botanical", "Nordic Slate", "Kyoto Clay", "Blueprint", "Obsidian Brass", "Swiss Grid",
            "Field Synth", "Drum Machine", "Cassette", "Instant Film", "Yellow Box", "Pocket Console", "Amber Terminal",
            "E-Paper", "Valentine", "Seafoam", "Titanium", "Espresso Leather", "Riso Print", "Urushi",
            "Chalkboard", "Bauhaus", "Smoked Sapphire", "Glacier", "Atomic Violet", "Apothecary"
        ])
        XCTAssertEqual(Set(YapKeyboardThemeID.allCases.map(\.displayName)).count, 36)
        XCTAssertEqual(Set(YapKeyboardThemeID.allCases.map(\.summary)).count, 36)
        for theme in YapKeyboardThemeID.allCases {
            XCTAssertFalse(theme.summary.isEmpty, theme.rawValue)
            // One line under the name on a card half a phone wide.
            XCTAssertLessThanOrEqual(theme.summary.count, 24, theme.rawValue)
            XCTAssertFalse(theme.summary.hasSuffix("."), theme.rawValue)
        }
    }

    // MARK: - A Light and a Dark, Each Its Own

    func testEveryThemeHasItsOwnLightAndDark() {
        for theme in YapKeyboardThemeID.allCases {
            let light = Theme.variant(theme, isDark: false)
            let dark = Theme.variant(theme, isDark: true)
            XCTAssertEqual(light.themeID, theme)
            XCTAssertEqual(dark.themeID, theme)
            XCTAssertFalse(light.isDark, theme.rawValue)
            XCTAssertTrue(dark.isDark, theme.rawValue)

            // Not one palette under two names: the caps, their legends and the tray differ.
            XCTAssertNotEqual(light.alpha.fill, dark.alpha.fill, theme.rawValue)
            XCTAssertNotEqual(light.alpha.legend, dark.alpha.legend, theme.rawValue)
            XCTAssertNotEqual(light.modifier.fill, dark.modifier.fill, theme.rawValue)
            XCTAssertNotEqual(signature(light), signature(dark), theme.rawValue)
            if !theme.isGlass {
                XCTAssertNotEqual(light.tray, dark.tray, theme.rawValue)
            }

            // And the Dark is the darker of the two, where it counts: the letter caps and
            // what they sit in.
            XCTAssertGreaterThan(light.alpha.fill.luminance, dark.alpha.fill.luminance, theme.rawValue)
            XCTAssertLessThan(dark.alpha.fill.luminance, 0.08, "\(theme.rawValue) dark letter caps are dark")
            if let lightTray = light.tray, let darkTray = dark.tray {
                XCTAssertGreaterThan(lightTray.luminance, darkTray.luminance, theme.rawValue)
                XCTAssertLessThan(darkTray.luminance, 0.02, "\(theme.rawValue) dark tray is near black")
            }
            // The same build in both: only colors change between a theme's two appearances.
            XCTAssertEqual(light.surface, dark.surface, theme.rawValue)
            XCTAssertEqual(light.cornerRadius, dark.cornerRadius, theme.rawValue)
            XCTAssertEqual(light.legendDesign, dark.legendDesign, theme.rawValue)
            XCTAssertEqual(light.hidesLetterLegends, dark.hidesLetterLegends, theme.rawValue)
            XCTAssertEqual(light.showsTopRowNumerals, dark.showsTopRowNumerals, theme.rawValue)
            XCTAssertEqual(light.accentsPlainReturn, dark.accentsPlainReturn, theme.rawValue)
        }
    }

    func testNoTwoThemesShareAPalette() {
        for isDark in [false, true] {
            let signatures = YapKeyboardThemeID.allCases.map { signature(Theme.variant($0, isDark: isDark)) }
            XCTAssertEqual(Set(signatures).count, 36, isDark ? "dark" : "light")
            // Not even the letter cap and its tray together.
            let pairs = YapKeyboardThemeID.allCases.map { theme -> [YapThemeColor?] in
                let variant = Theme.variant(theme, isDark: isDark)
                return [variant.alpha.fill, variant.tray]
            }
            XCTAssertEqual(Set(pairs).count, 36, isDark ? "dark" : "light")
        }
        // Seventy-two variants, seventy-two palettes.
        XCTAssertEqual(Set(everyVariant.map { signature($0) }).count, 72)
        XCTAssertEqual(Set(everyVariant).count, 72)
    }

    func testEveryLegendIsLegibleOnItsCap() {
        for variant in everyVariant {
            let name = "\(variant.themeID.rawValue) \(variant.isDark ? "dark" : "light")"
            // Letters and the words on 123 and Return: body text, 4.5 to 1.
            XCTAssertGreaterThanOrEqual(variant.alpha.legend.contrast(against: variant.alpha.fill), 4.5, name)
            XCTAssertGreaterThanOrEqual(variant.modifier.legend.contrast(against: variant.modifier.fill), 4.5, name)
            // The accent keys carry a symbol or a short word in large type: 3 to 1.
            for role in [YapKeycapRoleStyle.action, .space, .delete, .activeModifier] {
                let finish = variant.finish(role)
                XCTAssertGreaterThanOrEqual(finish.legend.contrast(against: finish.fill), 3, "\(name) \(role.rawValue)")
            }
            // What is written on the tray itself: the QuickType bar.
            if let tray = variant.tray {
                XCTAssertGreaterThanOrEqual(variant.trayInk.contrast(against: tray), 4.5, name)
                // And a cap can be told from the tray it sits in.
                XCTAssertNotEqual(variant.alpha.fill, tray, name)
            }
            // A pressed cap is a different color from one at rest.
            for role in [YapKeycapRoleStyle.alpha, .modifier, .action, .space, .delete] {
                XCTAssertNotEqual(variant.finish(role).pressedFill, variant.finish(role).fill, "\(name) \(role.rawValue)")
            }
            // Shift while on is told from Shift at rest.
            XCTAssertNotEqual(variant.activeModifier.fill, variant.modifier.fill, name)
            XCTAssertGreaterThanOrEqual(variant.activeModifier.fill.contrast(against: variant.modifier.fill), 1.9, name)
        }
    }

    // MARK: - Legible As Printed

    /// The face of a cap is not one flat color: a keycap's top is lit from above and a
    /// cushion's dish is in shade. A legend has to read on all of it.
    private func faces(of finish: YapKeycapFinish) -> [YapThemeColor] {
        [
            finish.fill,
            finish.fill.darkened(0.05),
            finish.fill.lightened(0.05),
            finish.fill.mixed(with: finish.legend, 0.06)
        ]
    }

    func testTheSymbolsOnTheFunctionKeysAreLegibleAsTheyArePrinted() {
        for variant in everyVariant {
            let name = "\(variant.themeID.rawValue) \(variant.isDark ? "dark" : "light")"
            // Delete, Shift at rest, 123, a plain Return, Globe and the microphone: the
            // symbol at the strength the theme prints it, over the cap it is printed on.
            for role in [YapKeycapRoleStyle.modifier, .delete] {
                let finish = variant.finish(role)
                let printed = variant.functionLegend(role, increaseContrast: false)
                XCTAssertEqual(printed.alpha, variant.functionLegendOpacity, "\(name) \(role.rawValue)")
                for face in faces(of: finish) {
                    XCTAssertGreaterThanOrEqual(
                        printed.compositedContrast(on: face), YapKeyboardLegibility.symbol,
                        "\(name) \(role.rawValue)"
                    )
                }
                // Increase Contrast: black or white at full strength, 4.5 to 1 at the least.
                let increased = variant.functionLegend(role, increaseContrast: true)
                XCTAssertEqual(increased.alpha, 1, "\(name) \(role.rawValue)")
                XCTAssertTrue(increased == .black || increased == .white, "\(name) \(role.rawValue)")
                XCTAssertGreaterThanOrEqual(
                    increased.compositedContrast(on: finish.fill), YapKeyboardLegibility.text,
                    "\(name) \(role.rawValue)"
                )
                XCTAssertGreaterThanOrEqual(
                    increased.compositedContrast(on: finish.fill), printed.compositedContrast(on: finish.fill),
                    "\(name) \(role.rawValue): more contrast, never less"
                )
            }
            // A key that is saying something is never whispered: Shift while it is on, and
            // Return as the accent.
            for role in [YapKeycapRoleStyle.alpha, .action, .space, .activeModifier] {
                XCTAssertEqual(variant.functionLegend(role, increaseContrast: false), variant.finish(role).legend, name)
            }
            // With Increase Contrast every legend is 4.5 to 1 on its cap, the accents too.
            for role in YapKeycapRoleStyle.allCases {
                let finish = variant.finish(role)
                XCTAssertGreaterThanOrEqual(
                    finish.legend(increaseContrast: true).contrast(against: finish.fill),
                    YapKeyboardLegibility.text, "\(name) \(role.rawValue)"
                )
                XCTAssertEqual(finish.legend(increaseContrast: false), finish.legend, "\(name) \(role.rawValue)")
            }
        }
    }

    func testBlanksFunctionKeysAndHomeKeysCanBeRead() {
        // What Round 1 measured, the alpha counted: 35% of the ink on the cap.
        let was = [false: 1.65, true: 2.18]
        for isDark in [false, true] {
            let name = "blank \(isDark ? "dark" : "light")"
            let blank = Theme.variant(.blank, isDark: isDark)
            let modifier = blank.modifier
            XCTAssertEqual(
                modifier.legend.opacity(0.35).compositedContrast(on: modifier.fill), was[isDark] ?? 0, accuracy: 0.01
            )
            XCTAssertEqual(blank.surface, .pbtDish, name)
            XCTAssertEqual(blank.delete, blank.modifier, "Delete is one more function cap")

            // Read against the cap as it is drawn, not the fill it was asked for: the top
            // of a PBT cap is shaded, and a dark one comes out lighter than its fill.
            for role in [YapKeycapRoleStyle.modifier, .delete] {
                let face = blank.legendBackdrop(role, increaseContrast: false)
                let printed = blank.functionLegend(role, increaseContrast: false)
                XCTAssertGreaterThanOrEqual(printed.compositedContrast(on: face), 3.5, "\(name) \(role.rawValue)")
                XCTAssertLessThanOrEqual(
                    printed.compositedContrast(on: face), 4.1, "\(name) \(role.rawValue): no louder than it has to be"
                )
                XCTAssertLessThan(printed.alpha, 0.85, "\(name) \(role.rawValue): still a whisper")
                // Increase Contrast: black on chalk, white on obsidian.
                let increased = blank.functionLegend(role, increaseContrast: true)
                XCTAssertEqual(increased, isDark ? .white : .black, name)
                XCTAssertGreaterThanOrEqual(
                    increased.compositedContrast(on: blank.legendBackdrop(role, increaseContrast: true)), 15,
                    "\(name) \(role.rawValue)"
                )
            }

            // The dash on F and J is all there is to find the home row by: as quiet as the
            // symbols, and as legible. Round 2 measured Dark's at 3.34 on the cap as drawn
            // and 14.91 with Increase Contrast on.
            let mark = blank.homingMark(increaseContrast: false)
            XCTAssertEqual(mark.alpha, blank.functionLegendOpacity)
            XCTAssertEqual(mark.opacity(1), blank.alpha.legend)
            let face = blank.legendBackdrop(.alpha, increaseContrast: false)
            XCTAssertGreaterThanOrEqual(mark.compositedContrast(on: face), 3.5, name)
            // Anywhere on the top of the cap, its lightest edge too, it is a mark.
            let top = YapKeycapDishTop(fill: blank.alpha.fill)
            for shade in [top.upper, top.lower] + faces(of: blank.alpha) {
                XCTAssertGreaterThanOrEqual(mark.compositedContrast(on: shade), YapKeyboardLegibility.symbol, name)
            }
            let increasedMark = blank.homingMark(increaseContrast: true)
            XCTAssertEqual(increasedMark, isDark ? .white : .black)
            XCTAssertGreaterThanOrEqual(
                increasedMark.compositedContrast(on: blank.legendBackdrop(.alpha, increaseContrast: true)), 15, name
            )

            // The letter keys are as blank as they were.
            XCTAssertTrue(blank.hidesLetterLegends)
            XCTAssertFalse(blank.showsLegend(forCharacterLabel: "a"))
        }

        // The two numbers Round 2 asked for on Dark's home keys, with room to spare.
        let dark = Theme.variant(.blank, isDark: true)
        XCTAssertEqual(dark.functionLegendOpacity, 0.62)
        XCTAssertGreaterThanOrEqual(
            dark.homingMark(increaseContrast: false)
                .compositedContrast(on: dark.legendBackdrop(.alpha, increaseContrast: false)), 3.6
        )
        XCTAssertGreaterThanOrEqual(
            YapThemeColor.white.contrast(against: dark.legendBackdrop(.alpha, increaseContrast: true)), 15.5
        )
        // And what it was: 0.56 on the same top, and white on a cap no darker than its fill.
        XCTAssertEqual(
            dark.alpha.legend.opacity(0.56)
                .compositedContrast(on: dark.legendBackdrop(.alpha, increaseContrast: false)),
            3.34, accuracy: 0.05
        )
        XCTAssertLessThan(YapThemeColor.white.contrast(against: YapKeycapDishTop(fill: dark.alpha.fill).underLegend), 15)
    }

    func testAPBTCapsTopIsShadedAndADarkOneIsLighterThanItsFill() {
        let obsidian = YapThemeColor(0x242426)
        let top = YapKeycapDishTop(fill: obsidian)
        XCTAssertEqual(top.upper, obsidian.lightened(0.05))
        XCTAssertEqual(top.lower, obsidian.darkened(0.05))
        XCTAssertEqual(top.color(at: 0), top.upper)
        XCTAssertEqual(top.color(at: 1), top.lower)
        XCTAssertGreaterThan(top.underLegend.luminance, obsidian.luminance)
        // A chalk cap catches more light along its far edge.
        let chalk = YapThemeColor(0xEFEBE2)
        XCTAssertTrue(YapKeycapDishTop.isPale(chalk))
        XCTAssertFalse(YapKeycapDishTop.isPale(obsidian))
        XCTAssertEqual(YapKeycapDishTop(fill: chalk).upper, chalk.lightened(0.3))
        XCTAssertEqual(YapKeycapDishTop(fill: chalk).lower, chalk.darkened(0.02))
        // Only a PBT cap is read against that; the others against their fill.
        let porcelain = Theme.variant(.porcelainSculpt, isDark: true)
        XCTAssertEqual(porcelain.legendBackdrop(.alpha, increaseContrast: false), porcelain.alpha.fill)
    }

    func testIncreaseContrastMovesACapAwayFromItsInkOnlyWhereAThemeAsks() {
        for variant in everyVariant {
            let name = "\(variant.themeID.rawValue) \(variant.isDark ? "dark" : "light")"
            for role in YapKeycapRoleStyle.allCases {
                let finish = variant.finish(role)
                XCTAssertEqual(variant.finish(role, increaseContrast: false), finish, name)
                let increased = variant.finish(role, increaseContrast: true)
                if variant.increasedContrastDepth == 0 {
                    XCTAssertEqual(increased, finish, name)
                    continue
                }
                // Further from black or white, whichever it is printed in, and never nearer.
                let ink = finish.legend(increaseContrast: true)
                XCTAssertEqual(increased.legend(increaseContrast: true), ink, "\(name) \(role.rawValue)")
                XCTAssertGreaterThan(
                    ink.contrast(against: increased.fill), ink.contrast(against: finish.fill), "\(name) \(role.rawValue)"
                )
                XCTAssertGreaterThanOrEqual(
                    ink.contrast(against: increased.pressedFill), ink.contrast(against: finish.pressedFill),
                    "\(name) \(role.rawValue)"
                )
                XCTAssertEqual(increased.legend, finish.legend)
            }
        }
        // Blank's Dark is the one that asks: white is all the ink there is.
        let asking = everyVariant.filter { $0.increasedContrastDepth > 0 }
        XCTAssertEqual(asking.map(\.themeID), [.blank])
        XCTAssertEqual(asking.map(\.isDark), [true])
        let dark = Theme.variant(.blank, isDark: true)
        XCTAssertEqual(dark.finish(.alpha, increaseContrast: true).fill, dark.alpha.fill.darkened(0.2))
        // Its Return is a pale cap with black on it, and goes the other way.
        XCTAssertEqual(dark.finish(.action, increaseContrast: true).fill, dark.action.fill.lightened(0.2))
        // The letter cap is still not the function cap, and neither is the tray.
        let alpha = dark.finish(.alpha, increaseContrast: true).fill
        let modifier = dark.finish(.modifier, increaseContrast: true).fill
        XCTAssertGreaterThan(alpha.luminance, modifier.luminance)
        XCTAssertGreaterThan(modifier.luminance, try XCTUnwrap(dark.tray).luminance)
    }

    func testWhatIsWrittenOnTheBarAndTheVoiceKeyboardIsLegible() {
        for variant in everyVariant where !variant.themeID.isGlass {
            let name = "\(variant.themeID.rawValue) \(variant.isDark ? "dark" : "light")"
            let tray = variant.trayBackdrop
            XCTAssertEqual(tray, variant.tray, name)

            // On the tray: the bar's text, its status and placeholders, and the QuickType
            // candidates. Words, so 4.5 to 1 as they come out on the tray.
            let label = variant.trayLabel(increaseContrast: false)
            let secondary = variant.traySecondaryLabel(increaseContrast: false)
            let candidate = variant.candidateLabel(increaseContrast: false)
            XCTAssertEqual(label, variant.trayInk, name)
            for (what, ink) in [("label", label), ("secondary", secondary), ("candidate", candidate)] {
                XCTAssertGreaterThanOrEqual(
                    ink.compositedContrast(on: tray), YapKeyboardLegibility.text, "\(name) \(what)"
                )
                XCTAssertEqual(ink.opacity(1), variant.trayInk, "\(name) \(what): the theme's own ink")
            }
            // Quieter than the label where there is room to be, and never the other way.
            XCTAssertGreaterThanOrEqual(secondary.alpha, 0.64, name)
            XCTAssertGreaterThanOrEqual(candidate.alpha, 0.72, name)
            XCTAssertLessThanOrEqual(secondary.alpha, candidate.alpha, name)
            XCTAssertLessThanOrEqual(candidate.alpha, 1, name)
            // The candidate that will be applied sits on a letter cap, in its legend.
            XCTAssertGreaterThanOrEqual(variant.alpha.legend.contrast(against: variant.alpha.fill), YapKeyboardLegibility.text, name)

            // On the voice keyboard's keys: the pad's captions and the word on Space.
            for (what, finish) in [("pad", variant.alpha), ("space", variant.space)] {
                let caption = finish.caption(increaseContrast: false)
                XCTAssertGreaterThanOrEqual(
                    caption.compositedContrast(on: finish.fill), YapKeyboardLegibility.text, "\(name) \(what)"
                )
                XCTAssertGreaterThanOrEqual(caption.alpha, 0.66, "\(name) \(what)")
                XCTAssertEqual(caption.opacity(1), finish.legend, "\(name) \(what)")
            }
            // The symbols on Delete and Return: 3 to 1, as on the letter keyboard.
            for finish in [variant.modifier, variant.delete, variant.action] {
                XCTAssertGreaterThanOrEqual(
                    finish.legend.contrast(against: finish.fill), YapKeyboardLegibility.symbol, name
                )
            }
            // The hairlines are decoration until contrast is asked for.
            XCTAssertEqual(variant.trayDivider(increaseContrast: false), variant.trayInk.opacity(0.16), name)
        }
    }

    func testIncreaseContrastPrintsTheBarAndTheVoiceKeyboardInBlackOrWhite() {
        for variant in everyVariant where !variant.themeID.isGlass {
            let name = "\(variant.themeID.rawValue) \(variant.isDark ? "dark" : "light")"
            let tray = variant.trayBackdrop
            let strongest: YapThemeColor = variant.trayIsDark ? .white : .black
            // Everything written on the tray, at full strength.
            let inks: [(String, YapThemeColor, YapThemeColor)] = [
                ("label", variant.trayLabel(increaseContrast: true), variant.trayLabel(increaseContrast: false)),
                ("secondary", variant.traySecondaryLabel(increaseContrast: true), variant.traySecondaryLabel(increaseContrast: false)),
                ("candidate", variant.candidateLabel(increaseContrast: true), variant.candidateLabel(increaseContrast: false))
            ]
            for (what, increased, usual) in inks {
                XCTAssertEqual(increased, strongest, "\(name) \(what)")
                XCTAssertGreaterThanOrEqual(
                    increased.compositedContrast(on: tray), YapKeyboardLegibility.increasedText, "\(name) \(what)"
                )
                // More than it was, for everything that was quieted. A label is the ink
                // itself, which on Swiss Grid's black tray is white already.
                if what == "label" {
                    XCTAssertGreaterThanOrEqual(
                        increased.compositedContrast(on: tray), usual.compositedContrast(on: tray), "\(name) \(what)"
                    )
                } else {
                    XCTAssertGreaterThan(
                        increased.compositedContrast(on: tray), usual.compositedContrast(on: tray), "\(name) \(what)"
                    )
                }
            }
            // The captions on the letter caps: as strong as the legend, which is black or white.
            let caption = variant.alpha.caption(increaseContrast: true)
            XCTAssertEqual(caption, variant.alpha.legend(increaseContrast: true), name)
            XCTAssertEqual(caption.alpha, 1, name)
            XCTAssertGreaterThanOrEqual(
                caption.compositedContrast(on: variant.alpha.fill), YapKeyboardLegibility.increasedText, name
            )
            XCTAssertGreaterThan(
                caption.compositedContrast(on: variant.alpha.fill),
                variant.alpha.caption(increaseContrast: false).compositedContrast(on: variant.alpha.fill), name
            )
            // The caps of a color of their own: 4.5 to 1 at the least, whatever the color.
            for finish in [variant.modifier, variant.space, variant.delete, variant.action] {
                XCTAssertGreaterThanOrEqual(
                    finish.caption(increaseContrast: true).compositedContrast(on: finish.fill),
                    YapKeyboardLegibility.text, name
                )
                XCTAssertGreaterThanOrEqual(
                    finish.legend(increaseContrast: true).contrast(against: finish.fill),
                    finish.legend.contrast(against: finish.fill), name
                )
            }
            // And the hairlines are lines that can be seen.
            let divider = variant.trayDivider(increaseContrast: true)
            XCTAssertGreaterThanOrEqual(divider.compositedContrast(on: tray), YapKeyboardLegibility.symbol, name)
            XCTAssertGreaterThanOrEqual(divider.alpha, 0.5, name)
        }
    }

    func testTheTwoSurfacesRoundOneMeasuredNowRead() {
        // QuickType on Blank's Light: 72% of the ink on its chalk tray was 3.24 to 1.
        let blank = Theme.variant(.blank, isDark: false)
        XCTAssertEqual(blank.trayInk.opacity(0.72).compositedContrast(on: blank.trayBackdrop), 3.24, accuracy: 0.01)
        let candidate = blank.candidateLabel(increaseContrast: false)
        XCTAssertGreaterThanOrEqual(candidate.compositedContrast(on: blank.trayBackdrop), 4.5)
        XCTAssertEqual(candidate.alpha, 0.89, accuracy: 0.011, "as much of the ink as it takes, and no more")

        // The voice keyboard's captions on Analog Orange's Light: 66% of the legend on a
        // chalk cap was 2.81 to 1.
        let orange = Theme.variant(.bramsOrange, isDark: false)
        XCTAssertEqual(orange.alpha.legend.opacity(0.66).compositedContrast(on: orange.alpha.fill), 2.81, accuracy: 0.01)
        let caption = orange.alpha.caption(increaseContrast: false)
        XCTAssertGreaterThanOrEqual(caption.compositedContrast(on: orange.alpha.fill), 4.5)
        XCTAssertEqual(caption.alpha, 0.90, accuracy: 0.011)
        // "space" on the vermilion bar.
        XCTAssertGreaterThanOrEqual(orange.space.caption(increaseContrast: false).compositedContrast(on: orange.space.fill), 4.5)

        // A theme with contrast to spare keeps the quiet it asked for.
        let swiss = Theme.variant(.swissGrid, isDark: true)
        XCTAssertEqual(swiss.candidateLabel(increaseContrast: false), swiss.trayInk.opacity(0.72))
        XCTAssertEqual(swiss.traySecondaryLabel(increaseContrast: false), swiss.trayInk.opacity(0.64))
        XCTAssertEqual(swiss.alpha.caption(increaseContrast: false), swiss.alpha.legend.opacity(0.66))
    }

    func testAColorIsMeasuredAsItIsSeen() {
        let paper = YapThemeColor(0xEEEEEE)
        let ink = YapThemeColor(0x222222)
        // Laid over at its own alpha: nothing of it at 0, all of it at 1, half way at a half.
        XCTAssertEqual(ink.opacity(0).composited(over: paper), paper)
        XCTAssertEqual(ink.opacity(1).composited(over: paper), ink)
        let half = ink.opacity(0.5).composited(over: paper)
        XCTAssertEqual(half.red, (0x22 + 0xEE) / 2.0 / 255, accuracy: 0.0001)
        XCTAssertEqual(half.alpha, 1, "what the eye gets is opaque")
        // `contrast(against:)` does not count alpha; this does.
        XCTAssertEqual(ink.opacity(0.3).contrast(against: paper), ink.contrast(against: paper), accuracy: 0.0001)
        XCTAssertEqual(ink.opacity(1).compositedContrast(on: paper), ink.contrast(against: paper), accuracy: 0.0001)
        XCTAssertEqual(ink.opacity(0).compositedContrast(on: paper), 1, accuracy: 0.0001)
        XCTAssertLessThan(ink.opacity(0.3).compositedContrast(on: paper), ink.opacity(0.6).compositedContrast(on: paper))
        XCTAssertLessThan(ink.opacity(0.6).compositedContrast(on: paper), ink.contrast(against: paper))

        // Black or white, whichever is further: 4.58 to 1 at the very worst.
        XCTAssertEqual(YapThemeColor.strongest(on: paper), .black)
        XCTAssertEqual(YapThemeColor.strongest(on: ink), .white)
        for value in stride(from: 0, through: 255, by: 5) {
            let grey = YapThemeColor(red: Double(value) / 255, green: Double(value) / 255, blue: Double(value) / 255)
            XCTAssertGreaterThanOrEqual(YapThemeColor.strongest(on: grey).contrast(against: grey), 4.58, "\(value)")
        }

        // Quieted: the opacity asked for where that reads, more where it does not, and
        // full strength where even that falls short.
        XCTAssertEqual(ink.quieted(to: 0.7, on: paper, keeping: 4.5), ink.opacity(0.7))
        let raised = ink.quieted(to: 0.3, on: paper, keeping: 4.5)
        XCTAssertGreaterThan(raised.alpha, 0.3)
        XCTAssertLessThan(raised.alpha, 0.7)
        XCTAssertGreaterThanOrEqual(raised.compositedContrast(on: paper), 4.5)
        XCTAssertLessThan(raised.opacity(raised.alpha - 0.02).compositedContrast(on: paper), 4.5, "no stronger than it takes")
        XCTAssertEqual(raised.alpha, (raised.alpha * 100).rounded() / 100, accuracy: 0.000001, "a whole hundredth")
        let faint = YapThemeColor(0xCCCCCC)
        XCTAssertEqual(faint.quieted(to: 0.5, on: paper, keeping: 4.5), faint.opacity(1))
        XCTAssertEqual(YapKeyboardLegibility.text, 4.5)
        XCTAssertEqual(YapKeyboardLegibility.symbol, 3.0)
    }

    func testSystemGlassLeavesTheSystemsMaterialAlone() {
        for isDark in [false, true] {
            let glass = Theme.variant(.systemGlass, isDark: isDark)
            XCTAssertEqual(glass.surface, .flatGlass)
            XCTAssertFalse(glass.surface.isSculpted)
            XCTAssertNil(glass.tray, "no tint over the system's keyboard material")
            XCTAssertEqual(glass.trayTreatment(hostIsDark: isDark, solid: false), .none)
            XCTAssertEqual(glass.trayTreatment(hostIsDark: isDark, solid: true), .none)
            XCTAssertNil(glass.stroke)
            XCTAssertFalse(glass.accentsPlainReturn, "a plain Return is a plain key, as on the system keyboard")
            XCTAssertEqual(glass.alpha.fill, glass.modifier.fill, "one flat fill for every key")
            XCTAssertEqual(glass.space, glass.alpha)
            XCTAssertEqual(glass.delete, glass.modifier)
            XCTAssertEqual(glass.legendDesign, .system)
            XCTAssertFalse(glass.printsCapitals)
            XCTAssertEqual(glass.trayIsDark, isDark)
        }
        // Every theme but the glass ones draws its caps once, as images.
        for theme in YapKeyboardThemeID.allCases where !theme.isGlass {
            for isDark in [false, true] {
                let variant = Theme.variant(theme, isDark: isDark)
                XCTAssertTrue(variant.surface.isSculpted, theme.rawValue)
                XCTAssertNotNil(variant.tray, theme.rawValue)
            }
        }
    }

    func testEachThemeIsBuiltTheWayItIsDescribed() {
        func surface(_ theme: YapKeyboardThemeID) -> YapKeycapSurfaceStyle {
            XCTAssertEqual(Theme.variant(theme, isDark: false).surface, Theme.variant(theme, isDark: true).surface)
            return Theme.variant(theme, isDark: false).surface
        }
        // Cushions with a dish and a lip.
        XCTAssertEqual(surface(.porcelainSculpt), .sculptedBevel)
        XCTAssertEqual(surface(.atelierBraun), .sculptedBevel)
        XCTAssertEqual(surface(.matchaBotanical), .sculptedBevel)
        XCTAssertEqual(surface(.kyotoClay), .sculptedBevel)
        // Physical keycaps with walls.
        XCTAssertEqual(surface(.bramsOrange), .pbtDish)
        XCTAssertEqual(surface(.blank), .pbtDish)
        XCTAssertEqual(surface(.hhkbClassic), .pbtDish)
        // Flat caps with a line round them.
        for theme in [YapKeyboardThemeID.leicaNoctilux, .editorialPaper, .nordicSlate, .draftsmanMono, .graphiteBrass, .swissGrid] {
            XCTAssertEqual(surface(theme), .hairline, theme.rawValue)
            XCTAssertNotNil(Theme.variant(theme, isDark: false).stroke, theme.rawValue)
            XCTAssertNotNil(Theme.variant(theme, isDark: true).stroke, theme.rawValue)
        }
        XCTAssertEqual(
            Set(YapKeycapSurfaceStyle.allCases.filter(\.isSculpted)),
            [.sculptedBevel, .pbtDish, .hairline, .machinedMetal, .lacquerGloss, .glassPane]
        )
        // Of the twenty, each on the kind of key it was drawn for.
        let made: [YapKeycapSurfaceStyle: [YapKeyboardThemeID]] = [
            .machinedMetal: [.fieldSynth, .cassetteBlue, .titanium],
            .lacquerGloss: [.yellowBox, .valentine, .urushi],
            .glassPane: [.smokedSapphire, .glacier, .atomicViolet, .apothecary],
            .pbtDish: [.drumMachine, .seafoam],
            .sculptedBevel: [.instantFilm, .pocketConsole, .espressoLeather],
            .hairline: [.amberCRT, .ePaper, .risoPrint, .chalkboard, .bauhaus]
        ]
        XCTAssertEqual(made.values.map(\.count).reduce(0, +), 20)
        for (style, themes) in made {
            for theme in themes { XCTAssertEqual(surface(theme), style, theme.rawValue) }
        }

        // The face each is set in. Blueprint and Amber Terminal alone are monospaced.
        let faces: [YapKeyboardThemeID: YapKeycapLegendDesign] = [
            .draftsmanMono: .monospaced, .amberCRT: .monospaced,
            .pocketConsole: .rounded, .seafoam: .rounded, .chalkboard: .rounded, .atomicViolet: .rounded,
            .ePaper: .serif, .espressoLeather: .serif, .urushi: .serif, .apothecary: .serif,
            .drumMachine: .condensed, .titanium: .condensed, .valentine: .typewriter
        ]
        for theme in YapKeyboardThemeID.allCases {
            XCTAssertEqual(Theme.variant(theme, isDark: true).legendDesign, faces[theme] ?? .system, theme.rawValue)
        }
        // A second ink on one theme alone, and a lamp on Shift on two.
        XCTAssertEqual(Set(everyVariant.filter { $0.plate != nil }.map(\.themeID)), [.risoPrint])
        XCTAssertEqual(Set(everyVariant.filter(\.showsShiftLamp).map(\.themeID)), [.bramsOrange, .drumMachine])

        // Porcelain: white caps on a silver tray, a blue Return on every field.
        let porcelain = Theme.variant(.porcelainSculpt, isDark: false)
        XCTAssertGreaterThan(porcelain.alpha.fill.luminance, 0.9)
        XCTAssertGreaterThan(porcelain.action.fill.blue, porcelain.action.fill.red + 0.4)
        XCTAssertTrue(porcelain.accentsPlainReturn)
        XCTAssertGreaterThan(Theme.variant(.porcelainSculpt, isDark: true).action.fill.blue, 0.8)

        // The two-tone deck: the modifiers are a different color from the letters, and
        // darker in both appearances.
        for isDark in [false, true] {
            let topre = Theme.variant(.hhkbClassic, isDark: isDark)
            XCTAssertLessThan(topre.modifier.fill.luminance, topre.alpha.fill.luminance)
        }
        // Noctilux, Editorial Paper and Swiss Grid keep one accent in both appearances.
        XCTAssertEqual(Theme.variant(.leicaNoctilux, isDark: false).action.fill, YapThemeColor(0xE2001A))
        XCTAssertEqual(Theme.variant(.leicaNoctilux, isDark: true).action.fill, YapThemeColor(0xE2001A))
        XCTAssertEqual(Theme.variant(.editorialPaper, isDark: false).action.fill, YapThemeColor(0xFF6B2C), "Yap's caret orange")
        XCTAssertEqual(Theme.variant(.editorialPaper, isDark: true).action.fill, YapThemeColor(0xFF6B2C))
        XCTAssertEqual(Theme.variant(.swissGrid, isDark: false).action.fill, Theme.variant(.swissGrid, isDark: true).action.fill)
    }

    // MARK: - Auto, Light, Dark

    func testTheAppearanceIsAutomaticUntilItIsSet() {
        XCTAssertEqual(YapKeyboardThemeAppearance.allCases, [.automatic, .light, .dark])
        XCTAssertEqual(YapKeyboardThemeAppearance.defaultAppearance, .automatic)
        XCTAssertEqual(YapKeyboardThemeAppearance.allCases.map(\.shortTitle), ["Auto", "Light", "Dark"])
        XCTAssertEqual(YapKeyboardThemeAppearance.allCases.map(\.rawValue), ["automatic", "light", "dark"])
    }

    func testAutomaticFollowsTheFieldAndThenTheSystem() {
        let auto = YapKeyboardThemeAppearance.automatic
        // A field that says nothing: the system decides.
        XCTAssertFalse(auto.isDark(field: .default, fallbackIsDark: false))
        XCTAssertTrue(auto.isDark(field: .default, fallbackIsDark: true))
        // A field that asks: it wins over the system, as it does for the system keyboard.
        XCTAssertTrue(auto.isDark(field: .dark, fallbackIsDark: false))
        XCTAssertFalse(auto.isDark(field: .light, fallbackIsDark: true))
    }

    func testLightAndDarkHoldTheThemeWhateverTheFieldAndTheSystemSay() {
        for field in YapKeyboardAppearanceMode.allCases {
            for systemIsDark in [false, true] {
                XCTAssertFalse(YapKeyboardThemeAppearance.light.isDark(field: field, fallbackIsDark: systemIsDark))
                XCTAssertTrue(YapKeyboardThemeAppearance.dark.isDark(field: field, fallbackIsDark: systemIsDark))
            }
        }
    }

    func testTheVariantDrawnIsTheOneTheAppearanceResolvesTo() {
        for theme in YapKeyboardThemeID.allCases {
            let light = Theme.variant(theme, isDark: false)
            let dark = Theme.variant(theme, isDark: true)
            XCTAssertEqual(Theme.variant(theme, appearance: .automatic, fallbackIsDark: false), light)
            XCTAssertEqual(Theme.variant(theme, appearance: .automatic, fallbackIsDark: true), dark)
            XCTAssertEqual(Theme.variant(theme, appearance: .automatic, field: .dark, fallbackIsDark: false), dark)
            XCTAssertEqual(Theme.variant(theme, appearance: .automatic, field: .light, fallbackIsDark: true), light)
            XCTAssertEqual(Theme.variant(theme, appearance: .light, field: .dark, fallbackIsDark: true), light)
            XCTAssertEqual(Theme.variant(theme, appearance: .dark, field: .light, fallbackIsDark: false), dark)

            // The keyboard asks its runtime settings, which answer the same.
            var settings = YapKeyboardRuntimeSettings(themeID: theme)
            XCTAssertEqual(settings.themeVariant(field: .default, fallbackIsDark: true), dark)
            XCTAssertEqual(settings.themeVariant(field: .light, fallbackIsDark: true), light)
            settings.themeAppearance = .light
            XCTAssertEqual(settings.themeVariant(field: .dark, fallbackIsDark: true), light)
            settings.themeAppearance = .dark
            XCTAssertEqual(settings.themeVariant(field: .light, fallbackIsDark: false), dark)
        }
    }

    // MARK: - Saved and Read Back

    func testPreferencesSavedBeforeThemesReadAsSystemGlass() throws {
        let decoder = JSONDecoder()
        // Nothing at all.
        let empty = try decoder.decode(YapKeyboardPreferences.self, from: json("{}"))
        XCTAssertEqual(empty.themeID, .systemGlass)
        XCTAssertEqual(empty.themeAppearance, .automatic)
        XCTAssertEqual(empty, .default)

        // Every setting a build before themes saved, each one changed. All of it is kept,
        // and the theme is the default one.
        let build10 = #"""
        {"autoCapitalization":false,"autoCorrection":false,"checkSpelling":false,"predictiveTextBar":false,
         "enableCapsLock":false,"smartPunctuation":false,"periodShortcut":false,"adaptiveHitboxes":false,
         "keyboardClicks":false,"hapticFeedbackEnabled":false,"hapticKeyPress":false,"hapticModifiers":false,
         "hapticTrackpad":false,"keyPressCallouts":false,"spacebarTrackpad":false,"longPressAlternates":false,
         "slideChords":false,"defaultDeckMode":"abc","autoListenOnKeyboardOpen":false,"showToolbarExtras":false,
         "autoReturnToLetters":false,"dictionaryResetGeneration":3}
        """#
        let older = try decoder.decode(YapKeyboardPreferences.self, from: json(build10))
        XCTAssertEqual(older.themeID, .systemGlass)
        XCTAssertEqual(older.themeAppearance, .automatic)
        XCTAssertEqual(older.defaultDeckMode, .abc)
        XCTAssertFalse(older.autoCorrection)
        XCTAssertFalse(older.slideChords)
        XCTAssertEqual(older.dictionaryResetGeneration, 3)
        XCTAssertEqual(
            YapKeyboardRuntimeSettings(preferences: older).themeID, .systemGlass,
            "and so is the keyboard it reaches"
        )
    }

    func testAThemeThisBuildDoesNotKnowReadsAsSystemGlass() throws {
        let decoder = JSONDecoder()
        // A later build's theme, and a later build's appearance: each falls back by itself
        // and costs nothing else.
        let newer = try decoder.decode(
            YapKeyboardPreferences.self,
            from: json(#"{"themeID":"holographicNeon","themeAppearance":"sunset","autoCorrection":false}"#)
        )
        XCTAssertEqual(newer.themeID, .systemGlass)
        XCTAssertEqual(newer.themeAppearance, .automatic)
        XCTAssertFalse(newer.autoCorrection)

        let half = try decoder.decode(
            YapKeyboardPreferences.self, from: json(#"{"themeID":"blank","themeAppearance":"sunset"}"#)
        )
        XCTAssertEqual(half.themeID, .blank)
        XCTAssertEqual(half.themeAppearance, .automatic)

        // Values of the wrong kind.
        let odd = try decoder.decode(
            YapKeyboardPreferences.self, from: json(#"{"themeID":7,"themeAppearance":true,"keyboardClicks":false}"#)
        )
        XCTAssertEqual(odd.themeID, .systemGlass)
        XCTAssertEqual(odd.themeAppearance, .automatic)
        XCTAssertFalse(odd.keyboardClicks)
    }

    func testEveryThemeAndAppearanceRoundTrips() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for theme in YapKeyboardThemeID.allCases {
            for appearance in YapKeyboardThemeAppearance.allCases {
                var preferences = YapKeyboardPreferences.default
                preferences.themeID = theme
                preferences.themeAppearance = appearance
                let data = try encoder.encode(preferences)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(object["themeID"] as? String, theme.rawValue)
                XCTAssertEqual(object["themeAppearance"] as? String, appearance.rawValue)
                XCTAssertEqual(try decoder.decode(YapKeyboardPreferences.self, from: data), preferences)

                let runtime = YapKeyboardRuntimeSettings(preferences: preferences)
                XCTAssertEqual(runtime.themeID, theme)
                XCTAssertEqual(runtime.themeAppearance, appearance)
            }
        }
    }

    func testTheThemeIsASettingLikeTheOthers() {
        var preferences = YapKeyboardPreferences.default
        XCTAssertTrue(preferences.isAtDefaults)
        preferences.themeID = .kyotoClay
        XCTAssertFalse(preferences.isAtDefaults)
        preferences.themeID = .systemGlass
        preferences.themeAppearance = .dark
        XCTAssertFalse(preferences.isAtDefaults)

        // "Reset Keyboard Settings" puts both back; "Reset Keyboard Dictionary" leaves them.
        preferences.themeID = .swissGrid
        XCTAssertEqual(preferences.resettingSettings().themeID, .systemGlass)
        XCTAssertEqual(preferences.resettingSettings().themeAppearance, .automatic)
        XCTAssertEqual(preferences.resettingDictionary().themeID, .swissGrid)
        XCTAssertEqual(preferences.resettingDictionary().themeAppearance, .dark)

        // A new theme reaches a keyboard that is up as a change of settings, and neither
        // moves the deck nor makes it forget what it learned.
        var next = preferences
        next.themeID = .blank
        let update = YapKeyboardPreferenceUpdate.resolve(from: preferences, to: next)
        XCTAssertEqual(update.settings.themeID, .blank)
        XCTAssertNil(update.switchesToABC)
        XCTAssertFalse(update.forgetsLearning)
        XCTAssertNotEqual(update.settings, YapKeyboardRuntimeSettings(preferences: preferences))
    }

    func testTheThemeIsSavedInTheSharedStoreForTheKeyboardToRead() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-theme-tests-\(UUID().uuidString)", isDirectory: true)
        let suite = "com.yap-dictate.tests.themes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }
        // The app writes it.
        let app = YapSharedStore(customContainerURL: folder, customDefaults: defaults)
        XCTAssertEqual(app.loadKeyboardPreferences().themeID, .systemGlass)
        let saved = app.updateKeyboardPreferences {
            $0.themeID = .bramsOrange
            $0.themeAppearance = .dark
        }
        XCTAssertEqual(saved.themeID, .bramsOrange)

        // The keyboard, another process on the same container, reads it.
        let keyboard = YapSharedStore(customContainerURL: folder, customDefaults: defaults)
        let loaded = keyboard.loadKeyboardPreferences()
        XCTAssertEqual(loaded.themeID, .bramsOrange)
        XCTAssertEqual(loaded.themeAppearance, .dark)
        XCTAssertEqual(
            YapKeyboardRuntimeSettings(preferences: loaded).themeVariant(field: .light, fallbackIsDark: false),
            Theme.variant(.bramsOrange, isDark: true)
        )
    }

    // MARK: - Blank

    func testBlankPrintsNoLettersAndKeepsEverythingElse() {
        for isDark in [false, true] {
            let blank = Theme.variant(.blank, isDark: isDark)
            XCTAssertTrue(blank.hidesLetterLegends)
            // Every letter of the deck, in either case, and the accented ones a long press
            // can put on a keycap.
            for letter in "abcdefghijklmnopqrstuvwxyz" {
                XCTAssertFalse(blank.showsLegend(forCharacterLabel: String(letter)), String(letter))
                XCTAssertFalse(blank.showsLegend(forCharacterLabel: String(letter).uppercased()), String(letter))
            }
            XCTAssertFalse(blank.showsLegend(forCharacterLabel: "é"))

            // The 123 and #+= layers, and the bottom row's punctuation: all still printed,
            // so a number, a symbol or a password can be typed by looking.
            for legend in ["1", "2", "0", "-", "/", ":", ";", "(", ")", "$", "&", "@", "\"", ".", ",", "?", "!", "'",
                           "[", "]", "{", "}", "#", "%", "^", "*", "+", "=", "_", "\\", "|", "~", "<", ">", "€", "£", "¥", "•"] {
                XCTAssertTrue(blank.showsLegend(forCharacterLabel: legend), legend)
            }
            // And a key that types more than one character is not a letter key.
            XCTAssertTrue(blank.showsLegend(forCharacterLabel: ".com"))
            XCTAssertTrue(blank.showsLegend(forCharacterLabel: "ABC"))
        }
    }

    func testBlankMarksTheTwoHomeKeys() {
        for isDark in [false, true] {
            let blank = Theme.variant(.blank, isDark: isDark)
            XCTAssertEqual(blank.homingKeys, ["f", "j"])
            XCTAssertTrue(blank.isHomingKey(output: "f"))
            XCTAssertTrue(blank.isHomingKey(output: "j"))
            XCTAssertTrue(blank.isHomingKey(output: "F"), "whatever Shift is doing")
            XCTAssertTrue(blank.isHomingKey(output: "J"))
            for letter in "abcdeghiklmnopqrstuvwxyz" {
                XCTAssertFalse(blank.isHomingKey(output: String(letter)), String(letter))
            }
            XCTAssertFalse(blank.isHomingKey(output: nil))
            XCTAssertFalse(blank.isHomingKey(output: "4"))
        }
        // No theme but the three blank ones hides a letter or marks a key.
        for variant in everyVariant where ![.blank, .glassBlank, .phantomGlass].contains(variant.themeID) {
            XCTAssertFalse(variant.hidesLetterLegends, variant.themeID.rawValue)
            XCTAssertTrue(variant.homingKeys.isEmpty, variant.themeID.rawValue)
            XCTAssertFalse(variant.isHomingKey(output: "f"), variant.themeID.rawValue)
            XCTAssertTrue(variant.showsLegend(forCharacterLabel: "a"), variant.themeID.rawValue)
            XCTAssertEqual(variant.functionLegendOpacity, 1, variant.themeID.rawValue)
        }
    }

    func testBlankWhispersItsFunctionKeysAndSpeaksUpForIncreaseContrast() {
        for isDark in [false, true] {
            let blank = Theme.variant(.blank, isDark: isDark)
            let whisper = isDark ? 0.62 : 0.8
            XCTAssertEqual(blank.functionLegendOpacity, whisper)
            XCTAssertEqual(blank.functionLegendOpacity(increaseContrast: false), whisper)
            XCTAssertEqual(blank.functionLegendOpacity(increaseContrast: true), 1)
            // Still a whisper: quieter than the numbers and symbols, which print in full.
            let modifier = blank.modifier
            XCTAssertLessThan(
                blank.functionLegend(.modifier, increaseContrast: false).compositedContrast(on: modifier.fill),
                modifier.legend.contrast(against: modifier.fill) - 1.5
            )
            // Quiet in color too: nothing on the deck is an accent, Return included.
            XCTAssertFalse(blank.accentsPlainReturn)
            XCTAssertEqual(blank.space, blank.alpha, "Space is one more blank cap")
            XCTAssertFalse(blank.showsTopRowNumerals)
            XCTAssertFalse(blank.printsCapitals)
        }
        XCTAssertGreaterThan(Theme.variant(.blank, isDark: false).alpha.fill.luminance, 0.75, "chalk")
        XCTAssertLessThan(Theme.variant(.blank, isDark: true).alpha.fill.luminance, 0.03, "obsidian")
    }

    // MARK: - Analog Orange

    func testAnalogOrangeNumbersTheTopRowOneToZero() {
        let topRow = ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p"]
        for isDark in [false, true] {
            let orange = Theme.variant(.bramsOrange, isDark: isDark)
            XCTAssertTrue(orange.showsTopRowNumerals)
            XCTAssertEqual(
                topRow.map { orange.cornerNumeral(forOutput: $0) },
                ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"]
            )
            // The same key with Shift on.
            XCTAssertEqual(orange.cornerNumeral(forOutput: "Q"), "1")
            XCTAssertEqual(orange.cornerNumeral(forOutput: "P"), "0")
            // No other key has one.
            for letter in "asdfghjklzxcvbnm" {
                XCTAssertNil(orange.cornerNumeral(forOutput: String(letter)), String(letter))
            }
            for other in ["1", ".", ",", " ", ".com", ""] {
                XCTAssertNil(orange.cornerNumeral(forOutput: other), other)
            }
            XCTAssertNil(orange.cornerNumeral(forOutput: nil))
        }
        XCTAssertEqual(Theme.topRowNumerals.count, 10)

        // Subtle, and read all the same: 72% of the letter's ink, 3 to 1 on the cap as it
        // comes out, and black or white with Increase Contrast on.
        for isDark in [false, true] {
            let orange = Theme.variant(.bramsOrange, isDark: isDark)
            let numeral = orange.cornerNumeralLegend(increaseContrast: false)
            XCTAssertEqual(numeral, orange.alpha.legend.opacity(0.72))
            XCTAssertGreaterThanOrEqual(numeral.compositedContrast(on: orange.alpha.fill), YapKeyboardLegibility.symbol)
            XCTAssertLessThan(
                numeral.compositedContrast(on: orange.alpha.fill), orange.alpha.legend.contrast(against: orange.alpha.fill),
                "quieter than the letter it sits over"
            )
            let increased = orange.cornerNumeralLegend(increaseContrast: true)
            XCTAssertEqual(increased, isDark ? .white : .black)
            XCTAssertGreaterThanOrEqual(increased.compositedContrast(on: orange.alpha.fill), YapKeyboardLegibility.increasedText)
        }
        XCTAssertEqual(Set(Theme.topRowNumerals.values), Set(["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"]))

        // No other theme prints them.
        for variant in everyVariant where variant.themeID != .bramsOrange {
            XCTAssertFalse(variant.showsTopRowNumerals, variant.themeID.rawValue)
            XCTAssertNil(variant.cornerNumeral(forOutput: "q"), variant.themeID.rawValue)
            // The drum machine's Shift is a step button, and has its lamp.
            XCTAssertEqual(variant.showsShiftLamp, variant.themeID == .drumMachine, variant.themeID.rawValue)
        }
    }

    func testAnalogOrangeIsOrangeOnSpaceAndDeleteAndDarkOnItsModifiers() {
        for isDark in [false, true] {
            let orange = Theme.variant(.bramsOrange, isDark: isDark)
            // Space and Delete are the same vermilion, and nothing like a letter cap.
            XCTAssertEqual(orange.space.fill, orange.delete.fill)
            XCTAssertNotEqual(orange.space.fill, orange.alpha.fill)
            XCTAssertNotEqual(orange.delete.fill, orange.modifier.fill)
            let vermilion = orange.space.fill
            XCTAssertGreaterThan(vermilion.red, 0.8)
            XCTAssertGreaterThan(vermilion.red, vermilion.green + 0.35)
            XCTAssertGreaterThan(vermilion.green, vermilion.blue + 0.15)
            XCTAssertEqual(orange.accent, vermilion)

            // Shift, 123 and Return are dark caps beside the letters, in a chassis darker still.
            XCTAssertLessThan(orange.modifier.fill.luminance, orange.alpha.fill.luminance)
            XCTAssertLessThan(orange.modifier.fill.luminance, 0.05)
            XCTAssertFalse(orange.accentsPlainReturn, "Return is a dark modifier, as on the reference")
            let tray = try? XCTUnwrap(orange.tray)
            XCTAssertLessThan(tray?.luminance ?? 1, orange.modifier.fill.luminance)
            XCTAssertTrue(orange.trayIsDark, "a black chassis in Light as well: the bar over it is drawn for dark")

            // Printed like a keycap: capitals, with a lamp on Shift.
            XCTAssertTrue(orange.printsCapitals)
            XCTAssertEqual(orange.printedLegend(for: "q"), "Q")
            XCTAssertEqual(orange.printedLegend(for: "Q"), "Q")
            XCTAssertEqual(orange.printedLegend(for: "."), ".")
            XCTAssertEqual(orange.printedLegend(for: ".com"), ".com")
            XCTAssertTrue(orange.showsShiftLamp)
            XCTAssertEqual(orange.surface, .pbtDish)
        }
        // Light is chalk letter caps; Dark is graphite ones.
        XCTAssertGreaterThan(Theme.variant(.bramsOrange, isDark: false).alpha.fill.luminance, 0.8)
        XCTAssertLessThan(Theme.variant(.bramsOrange, isDark: true).alpha.fill.luminance, 0.06)
        // A theme that does not print capitals leaves a letter as the layout gives it.
        XCTAssertEqual(Theme.variant(.porcelainSculpt, isDark: false).printedLegend(for: "q"), "q")
    }

    // MARK: - The Tray

    func testTheTrayIsATintOnGlassOfItsOwnKindAndWholeOtherwise() throws {
        for variant in everyVariant where !variant.themeID.isGlass {
            let name = variant.themeID.rawValue
            let tray = try XCTUnwrap(variant.tray)
            XCTAssertEqual(tray.alpha, 1, name)
            // Light on light, dark on dark: no more than a tint of the system's glass.
            guard case .veil(let tint) = variant.trayTreatment(hostIsDark: variant.trayIsDark, solid: false) else {
                return XCTFail("\(name): a tray over its own kind of glass is a tint")
            }
            XCTAssertEqual(tint.opacity(1), tray, name)
            XCTAssertLessThanOrEqual(tint.alpha, 0.35, "\(name): not the 94% slab that ended in a line")
            // Over the other kind, and for less transparency or more contrast: all of it.
            let whole = YapKeyboardTrayTreatment.plate(tray, foot: YapKeyboardTrayTreatment.bottomFeather)
            XCTAssertEqual(variant.trayTreatment(hostIsDark: !variant.trayIsDark, solid: false), whole, name)
            XCTAssertEqual(variant.trayTreatment(hostIsDark: variant.trayIsDark, solid: true), whole, name)
            XCTAssertEqual(variant.trayTreatment(hostIsDark: !variant.trayIsDark, solid: true), whole, name)
            XCTAssertEqual(variant.seenBackdrop(hostIsDark: !variant.trayIsDark, solid: false), tray, name)
        }
        // The tray decides how the bar over it is drawn, not the variant's name.
        // Three bodies are dark in Light too: a black chassis, blue steel and a red shell.
        let darkBodies: Set<YapKeyboardThemeID> = [.bramsOrange, .cassetteBlue, .valentine]
        for variant in everyVariant where !variant.themeID.isGlass {
            XCTAssertEqual(
                variant.trayIsDark, variant.isDark || darkBodies.contains(variant.themeID), variant.themeID.rawValue
            )
        }
    }

    /// The strip under every keyboard is the system's. Nothing of a tray may be left where
    /// it begins, whatever the theme, the glass and the settings.
    func testNoTrayEndsInALineAboveTheSystemsStrip() {
        for variant in everyVariant {
            for hostIsDark in [false, true] {
                for solid in [false, true] {
                    let name = "\(variant.themeID.rawValue) \(variant.isDark) on \(hostIsDark), solid \(solid)"
                    let treatment = variant.trayTreatment(hostIsDark: hostIsDark, solid: solid)
                    // The keyboard at each of its heights: letters, voice, landscape.
                    for height in [236.0, 252, 162, 30] {
                        let stops = treatment.stops(height: height)
                        guard treatment != .none else {
                            XCTAssertTrue(stops.isEmpty, name)
                            continue
                        }
                        XCTAssertEqual(stops.first?.location ?? -1, 0, accuracy: 0.0001, name)
                        XCTAssertEqual(stops.last?.location ?? -1, 1, accuracy: 0.0001, name)
                        XCTAssertEqual(stops.first?.strength, 0, name)
                        XCTAssertEqual(stops.last?.strength, 0, "\(name): nothing left at the bottom edge")
                        XCTAssertEqual(stops.map(\.location), stops.map(\.location).sorted(), name)
                        XCTAssertEqual(stops.map(\.strength).max(), 1, name)
                        // Eased at both ends: no step of the fade is a jump the eye finds.
                        for (a, b) in zip(stops, stops.dropFirst()) {
                            XCTAssertLessThan(abs(a.strength - b.strength), 0.3, name)
                        }
                    }
                }
            }
        }
        XCTAssertTrue(YapKeyboardTrayTreatment.veil(.black).stops(height: 0).isEmpty)
        XCTAssertTrue((24...32).contains(YapKeyboardTrayTreatment.bottomFeather))
        // The bar's text is centred 21 pt down: a plate is whole before it begins.
        XCTAssertLessThanOrEqual(YapKeyboardTrayTreatment.plateTopFeather, 14)
    }

    /// "Blend with Bottom Dock" is on until it is switched off, and is kept like the theme.
    func testBlendWithBottomDockIsOnByDefaultAndRoundTrips() throws {
        XCTAssertTrue(YapKeyboardPreferences.default.blendWithBottomDock)
        XCTAssertTrue(YapKeyboardRuntimeSettings.default.blendWithBottomDock)
        let decoder = JSONDecoder()
        // Saved before there was a switch, or with something in it that is not one.
        for saved in ["{}", #"{"themeID":"nordicSlate"}"#, #"{"blendWithBottomDock":"no"}"#] {
            XCTAssertTrue(try decoder.decode(YapKeyboardPreferences.self, from: json(saved)).blendWithBottomDock, saved)
        }

        // Switched off in the app, read by the keyboard in its own process.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-dock-tests-\(UUID().uuidString)", isDirectory: true)
        let suite = "com.yap-dictate.tests.dock.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }
        let app = YapSharedStore(customContainerURL: folder, customDefaults: defaults)
        let keyboard = YapSharedStore(customContainerURL: folder, customDefaults: defaults)
        XCTAssertTrue(keyboard.loadKeyboardPreferences().blendWithBottomDock)
        for isOn in [false, true] {
            app.updateKeyboardPreferences { $0.blendWithBottomDock = isOn }
            let loaded = keyboard.loadKeyboardPreferences()
            XCTAssertEqual(loaded.blendWithBottomDock, isOn)
            XCTAssertEqual(YapKeyboardRuntimeSettings(preferences: loaded).blendWithBottomDock, isOn)
            XCTAssertEqual(loaded.isAtDefaults, isOn)
            XCTAssertTrue(loaded.resettingSettings().blendWithBottomDock)
        }
    }

    /// Off, a theme's background is all of its color, down to a crisp edge at the bottom.
    /// On, it is what it is without the switch.
    func testBlendWithBottomDockOffPaintsTheWholeBackgroundToTheEdge() {
        for variant in everyVariant {
            for hostIsDark in [false, true] {
                for solid in [false, true] {
                    let name = "\(variant.themeID.rawValue) \(variant.isDark) on \(hostIsDark), solid \(solid)"
                    let blended = variant.trayTreatment(hostIsDark: hostIsDark, solid: solid, blendsWithDock: true)
                    XCTAssertEqual(blended, variant.trayTreatment(hostIsDark: hostIsDark, solid: solid), name)

                    let crisp = variant.trayTreatment(hostIsDark: hostIsDark, solid: solid, blendsWithDock: false)
                    guard variant.tray != nil || variant.isDark != hostIsDark else {
                        XCTAssertEqual(crisp, .none, "\(name): the system's own glass has no background to show")
                        continue
                    }
                    XCTAssertEqual(crisp, .plate(variant.trayBackdrop, foot: 0), name)
                    XCTAssertEqual(crisp.color?.alpha, 1, name)
                    XCTAssertEqual(
                        variant.seenBackdrop(hostIsDark: hostIsDark, solid: solid, blendsWithDock: false),
                        variant.trayBackdrop, name
                    )
                    for height in [236.0, 252, 162, 30, 10] {
                        let stops = crisp.stops(height: height)
                        // Whole from under the top edge's fade to the very last point.
                        XCTAssertEqual(stops.first?.strength, 0, name)
                        XCTAssertEqual(stops.last, .init(location: 1, strength: 1), name)
                        XCTAssertEqual(stops.map(\.location), stops.map(\.location).sorted(), name)
                        XCTAssertEqual(stops.map(\.strength), stops.map(\.strength).sorted(), "\(name): it never fades again")
                    }
                    // The bar over it is measured on that color, and still reads.
                    let seated = variant.seated(hostIsDark: hostIsDark, solid: solid, blendsWithDock: false)
                    for ink in [
                        seated.trayLabel(increaseContrast: false),
                        seated.traySecondaryLabel(increaseContrast: false),
                        seated.candidateLabel(increaseContrast: false)
                    ] where !variant.themeID.isGlass {
                        XCTAssertGreaterThanOrEqual(
                            ink.compositedContrast(on: variant.trayBackdrop), YapKeyboardLegibility.text, name
                        )
                    }
                }
            }
        }
    }

    /// The switch sits under the theme in Settings, and the keys, the bar and the picker's
    /// preview all go by it.
    func testBlendWithBottomDockIsWiredFromSettingsToTheKeyboard() throws {
        let settings = code(try source("Yap/Views/KeyboardSettingsView.swift"))
        let section = try XCTUnwrap(settings.range(of: "private var themeSection: some View {"))
        let end = try XCTUnwrap(settings[section.upperBound...].range(of: "\n    }\n"))
        // The name, what it does, and the setting it is.
        let row = settings[section.upperBound..<end.lowerBound]
        XCTAssertTrue(row.contains("\"Blend with Bottom Dock\", "))
        XCTAssertTrue(row.contains("\\.blendWithBottomDock, id: \"blend_dock\""))
        let deck = code(try source("Shared/Keyboard/YapKeyDeckSurfaceView.swift"))
        XCTAssertEqual(count(of: "blendsWithDock: session.settings.blendWithBottomDock", in: deck), 2)
        let view = code(try source("Shared/YapKeyboardView.swift"))
        XCTAssertTrue(view.contains("blendsWithDock: typing.settings.blendWithBottomDock"))
        let picker = code(try source("Yap/Views/KeyboardThemePickerView.swift"))
        XCTAssertEqual(count(of: "blendsWithDock: prefs.blendWithBottomDock", in: picker), 2)
    }

    /// What is written on the bar is measured on what is seen behind it: the tray's tint
    /// over the glass, not the tray alone.
    func testTheBarReadsOverEveryGlass() {
        for variant in everyVariant {
            for hostIsDark in [false, true] {
                for increase in [false, true] {
                    let name = "\(variant.themeID.rawValue) \(variant.isDark) on \(hostIsDark), contrast \(increase)"
                    let seated = variant.seated(hostIsDark: hostIsDark, solid: increase)
                    let behind = variant.seenBackdrop(hostIsDark: hostIsDark, solid: increase)
                    if !variant.themeID.isGlass { XCTAssertEqual(seated.trayBackdrop, behind, name) }
                    XCTAssertEqual(seated.trayIsDark, variant.trayIsDark, name)
                    for ink in [
                        seated.trayLabel(increaseContrast: increase),
                        seated.traySecondaryLabel(increaseContrast: increase),
                        seated.candidateLabel(increaseContrast: increase)
                    ] {
                        XCTAssertGreaterThanOrEqual(
                            ink.compositedContrast(on: behind), increase ? YapKeyboardLegibility.increasedText : YapKeyboardLegibility.text, name
                        )
                    }
                }
            }
        }
    }

    // MARK: - Glass Blank and Phantom

    func testTheTwoBlankGlassThemesPrintNoLettersAndEverythingElse() {
        let layers: [YapKeyboardLayer] = [.numbers, .symbols]
        for theme in [YapKeyboardThemeID.glassBlank, .phantomGlass] {
            XCTAssertTrue(theme.isGlass)
            for isDark in [false, true] {
                let variant = Theme.variant(theme, isDark: isDark)
                let name = "\(theme.rawValue) \(isDark)"
                XCTAssertEqual(variant.surface, .flatGlass, name)
                XCTAssertNil(variant.tray, name)
                XCTAssertEqual(variant.trayTreatment(hostIsDark: isDark, solid: false), .none, "\(name): the system's own glass")
                XCTAssertTrue(variant.hidesLetterLegends, name)
                // Every letter of the real layout is blank, Shift or no Shift.
                let letters = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 402, showsMic: true))
                    .keys.filter { $0.role == .character }
                XCTAssertEqual(letters.count, 26, name)
                for key in letters {
                    for shifted in [false, true] {
                        let label = key.label(shifted: shifted)
                        XCTAssertFalse(variant.showsLegend(forCharacterLabel: label), "\(name) \(label)")
                        // And none jumps out in a bubble either: the glass lights up instead.
                        XCTAssertFalse(variant.showsCallout(forLabel: label), "\(name) \(label)")
                    }
                }
                // Home is found by two marks and no more.
                XCTAssertEqual(letters.filter { variant.isHomingKey(output: $0.output) }.compactMap(\.output), ["f", "j"], name)
                // Every key of 123 and #+= is printed, so a password can be typed.
                for layer in layers {
                    let keys = YapKeyLayoutEngine.layout(
                        YapKeyLayoutRequest(availableWidth: 402, layer: layer, showsMic: true)
                    ).keys.filter { $0.role == .character }
                    XCTAssertGreaterThanOrEqual(keys.count, 25, name)
                    for key in keys {
                        let label = key.label(shifted: false)
                        XCTAssertTrue(variant.showsLegend(forCharacterLabel: label), "\(name) \(label)")
                        XCTAssertTrue(variant.showsCallout(forLabel: label), "\(name) \(label)")
                    }
                }
            }
        }
        // Every other theme still raises its bubbles, Blank included.
        XCTAssertTrue(Theme.variant(.blank, isDark: true).showsCallout(forLabel: "a"))
        XCTAssertTrue(Theme.variant(.systemGlass, isDark: true).showsCallout(forLabel: "a"))
    }

    func testOnlyPhantomHasNoLetterCapsAndItsMarksReadOnBareGlass() {
        XCTAssertEqual(Set(everyVariant.filter(\.hidesKeycaps).map(\.themeID)), [.phantomGlass])
        for isDark in [false, true] {
            let phantom = Theme.variant(.phantomGlass, isDark: isDark)
            let glass = YapKeyboardThemeVariant.systemBackdrop(isDark: isDark)
            XCTAssertEqual(phantom.homingMarkShape, .dot)
            XCTAssertEqual(Theme.variant(.glassBlank, isDark: isDark).homingMarkShape, .hairline)
            XCTAssertEqual(Theme.variant(.blank, isDark: isDark).homingMarkShape, .dash)
            // A letter has no cap: what its finish calls its fill is the glass itself.
            XCTAssertEqual(phantom.alpha.fill, glass)
            XCTAssertGreaterThanOrEqual(phantom.alpha.legend.contrast(against: glass), 7)
            XCTAssertGreaterThanOrEqual(
                phantom.homingMark(increaseContrast: false).compositedContrast(on: glass), YapKeyboardLegibility.symbol
            )
            // Every other key is Glass Blank's.
            let blank = Theme.variant(.glassBlank, isDark: isDark)
            for role in YapKeycapRoleStyle.allCases where role != .alpha && role != .activeModifier {
                XCTAssertEqual(phantom.finish(role), blank.finish(role), "\(role)")
                XCTAssertEqual(
                    phantom.functionLegend(role, increaseContrast: false), blank.functionLegend(role, increaseContrast: false)
                )
            }
            XCTAssertEqual(phantom.cornerRadius, blank.cornerRadius)
            // Held against the glass it brings its own, and that fades out under its symbols.
            XCTAssertEqual(
                phantom.trayTreatment(hostIsDark: !isDark, solid: false),
                .plate(glass, foot: YapKeyboardTrayTreatment.bareFoot)
            )
        }
    }

    func testTheBlankGlassThemesAreWiredOnTheDeck() throws {
        let palette = code(try source("Shared/Keyboard/YapKeyboardSurfacePalette.swift"))
        // Clear glass has no line round it. Increase Contrast leaves the system palette's
        // outline on every key, Phantom's too.
        XCTAssertTrue(palette.contains("if !contrast { palette.keyStroke = nil }"))
        let deck = code(try source("Shared/Keyboard/YapKeyDeckSurfaceView.swift"))
        XCTAssertTrue(deck.contains("if settings.keyCallouts, palette.theme.showsCallout(forLabel: label) {"))
        // Nothing is animated as a finger lands; the light goes out when it lifts.
        let renderer = code(try source("Shared/Keyboard/YapKeycapRenderer.swift"))
        XCTAssertTrue(renderer.contains("cap.removeAnimation(forKey: Self.releaseKey)\n        guard !isPressed else { return }"))
        // The sandbox lays the same tray over the glass's own color.
        let sandbox = code(try source("Yap/Views/KeyboardSandboxView.swift"))
        XCTAssertTrue(sandbox.contains("YapKeyboardThemeVariant.systemBackdrop("))
        XCTAssertFalse(sandbox.contains("palette.backdrop"))
        XCTAssertTrue(code(try source("Shared/Keyboard/YapKeyboardSurfaceController.swift"))
            .contains("chrome: AnyView(chrome), isOverSystemBackdrop: true)"))
    }

    // MARK: - Colors

    func testThemeColorsMixAndMeasure() {
        XCTAssertEqual(YapThemeColor(0xFF6B2C), YapThemeColor(red: 1, green: 107.0 / 255, blue: 44.0 / 255))
        XCTAssertEqual(YapThemeColor(0x000000), .black)
        XCTAssertEqual(YapThemeColor(0xFFFFFF), .white)
        XCTAssertEqual(YapThemeColor.white.luminance, 1, accuracy: 0.0001)
        XCTAssertEqual(YapThemeColor.black.luminance, 0, accuracy: 0.0001)
        XCTAssertEqual(YapThemeColor.white.contrast(against: .black), 21, accuracy: 0.001)
        XCTAssertEqual(YapThemeColor.black.contrast(against: .white), 21, accuracy: 0.001)
        XCTAssertEqual(YapThemeColor(0x777777).contrast(against: YapThemeColor(0x777777)), 1, accuracy: 0.0001)

        let grey = YapThemeColor(0x808080)
        XCTAssertEqual(grey.mixed(with: .white, 0), grey)
        XCTAssertEqual(grey.mixed(with: .white, 1), .white)
        XCTAssertEqual(grey.mixed(with: .white, 5), .white, "clamped")
        XCTAssertGreaterThan(grey.lightened(0.2).luminance, grey.luminance)
        XCTAssertLessThan(grey.darkened(0.2).luminance, grey.luminance)
        XCTAssertEqual(grey.opacity(0.5).alpha, 0.5)
        XCTAssertEqual(grey.opacity(0.5).mixed(with: .black, 0.5).alpha, 0.5, "mixing keeps the alpha")

        // A pressed cap moves toward its legend when no pressed color is given.
        let lightCap = YapKeycapFinish(0xF0F0F0, legend: 0x111111)
        XCTAssertLessThan(lightCap.pressedFill.luminance, lightCap.fill.luminance)
        let darkCap = YapKeycapFinish(0x202020, legend: 0xEEEEEE)
        XCTAssertGreaterThan(darkCap.pressedFill.luminance, darkCap.fill.luminance)
    }

    // MARK: - What the Twenty Brought

    func testEveryThemeIsInExactlyOneCollection() {
        let lists = YapKeyboardThemeCollection.allCases.map(\.themes)
        XCTAssertEqual(YapKeyboardThemeCollection.allCases.map(\.title), ["Glass", "Keycaps", "Studio", "Print", "Craft"])
        XCTAssertEqual(lists, [
            [.systemGlass, .glassBlank, .phantomGlass, .smokedSapphire, .glacier, .atomicViolet, .apothecary],
            [.porcelainSculpt, .bramsOrange, .blank, .atelierBraun, .hhkbClassic, .valentine, .seafoam],
            [.leicaNoctilux, .fieldSynth, .drumMachine, .cassetteBlue, .instantFilm, .yellowBox, .pocketConsole, .amberCRT],
            [.editorialPaper, .draftsmanMono, .swissGrid, .ePaper, .risoPrint, .chalkboard, .bauhaus],
            [.matchaBotanical, .nordicSlate, .kyotoClay, .graphiteBrass, .titanium, .espressoLeather, .urushi]
        ])
        let listed = lists.flatMap { $0 }
        XCTAssertEqual(listed.count, 36)
        XCTAssertEqual(Set(listed), Set(YapKeyboardThemeID.allCases))
        for collection in YapKeyboardThemeCollection.allCases {
            for theme in collection.themes { XCTAssertEqual(theme.collection, collection, theme.rawValue) }
            XCTAssertFalse(collection.caption.isEmpty || collection.caption.hasSuffix("."))
        }
    }

    /// A pane is read against its color with what is behind it showing through.
    func testAGlassPaneReadsAsItIsSeen() {
        let panes = everyVariant.filter { $0.surface == .glassPane }
        XCTAssertEqual(Set(panes.map(\.themeID)), [.smokedSapphire, .glacier, .atomicViolet, .apothecary])
        XCTAssertEqual(YapKeycapGlassPane.opacity, 0.84)
        for variant in panes {
            for hostIsDark in [false, true] {
                let name = "\(variant.themeID.rawValue) \(variant.isDark ? "dark" : "light") on \(hostIsDark ? "dark" : "light")"
                let behind = variant.seenBackdrop(hostIsDark: hostIsDark, solid: false)
                for role in [YapKeycapRoleStyle.alpha, .modifier, .space, .action, .delete] {
                    let finish = variant.finish(role)
                    let seen = variant.seenCap(role, hostIsDark: hostIsDark, solid: false)
                    let ratio = role == .action || role == .delete ? YapKeyboardLegibility.symbol : YapKeyboardLegibility.text
                    XCTAssertEqual(seen.alpha, 1, name)
                    XCTAssertNotEqual(seen, finish.fill, "\(name) \(role.rawValue): something shows through")
                    XCTAssertGreaterThanOrEqual(finish.legend.contrast(against: seen), ratio, "\(name) \(role.rawValue)")
                    let pressed = finish.pressedFill.opacity(YapKeycapGlassPane.opacity).composited(over: behind)
                    XCTAssertGreaterThanOrEqual(finish.legend.contrast(against: pressed), 3, "\(name) \(role.rawValue) pressed")
                    XCTAssertEqual(variant.seenCap(role, hostIsDark: hostIsDark, solid: true), finish.fill, name)
                }
            }
        }
    }

    /// A key a theme sets apart is held to what every function key is held to.
    func testAKeysOwnFinishReadsAndIsOnlyOnTheFourSmallKeys() {
        let apart = everyVariant.filter { !$0.keyFinishes.isEmpty }
        XCTAssertEqual(Set(apart.map(\.themeID)), [.fieldSynth, .drumMachine])
        for variant in apart {
            let name = "\(variant.themeID.rawValue) \(variant.isDark ? "dark" : "light")"
            XCTAssertTrue(Set(variant.keyFinishes.keys).isSubset(of: [.shift, .mode, .globe, .mic]), name)
            XCTAssertEqual(
                Set(variant.keyFinishes.keys),
                Set(Theme.variant(variant.themeID, isDark: !variant.isDark).keyFinishes.keys), "the same keys in both"
            )
            for (key, finish) in variant.keyFinishes {
                XCTAssertEqual(variant.finish(for: key), finish)
                XCTAssertGreaterThanOrEqual(finish.legend.contrast(against: finish.fill), 4.5, "\(name) \(key)")
                for face in faces(of: finish) {
                    XCTAssertGreaterThanOrEqual(finish.legend.contrast(against: face), 3, "\(name) \(key)")
                }
            }
            if let shift = variant.keyFinishes[.shift] {
                XCTAssertGreaterThanOrEqual(variant.activeModifier.fill.contrast(against: shift.fill), 1.9, name)
            }
            for key in YapFunctionKey.allCases where variant.keyFinishes[key] == nil {
                XCTAssertEqual(variant.finish(for: key), variant.finish(key.role), name)
            }
        }
    }

    // MARK: - The Deck Draws It

    func testThePaletteIsResolvedForTheThemeAndItsAppearance() throws {
        let palette = code(try source("Shared/Keyboard/YapKeyboardSurfacePalette.swift"))
        XCTAssertTrue(palette.contains("theme: YapKeyboardThemeID = .systemGlass,"))
        XCTAssertTrue(palette.contains("themeAppearance: YapKeyboardThemeAppearance = .automatic"))
        XCTAssertTrue(palette.contains("let dark = themeAppearance.isDark(field: appearance, fallbackIsDark: fallbackIsDark)"))
        // System Glass is the palette the keyboard had before themes, untouched.
        XCTAssertTrue(palette.contains("guard theme != .systemGlass else { return system }"))
        // Accessibility: an opaque tray, a line round every cap and legends at full strength.
        XCTAssertTrue(palette.contains("let solid = accessibility.reduceTransparency || contrast"))
        XCTAssertEqual(count(of: "palette.tray = variant.trayTreatment(hostIsDark: hostIsDark, solid: solid, blendsWithDock: blendsWithDock)", in: palette), 2)
        XCTAssertTrue(palette.contains("variant.functionLegendOpacity(increaseContrast: contrast)"))
        // Every legend and Blank's home marks come from the theme, where they are measured.
        XCTAssertTrue(palette.contains("UIColor(finish.legend(increaseContrast: contrast))"))
        XCTAssertTrue(palette.contains("palette.homingMarkFill = UIColor(variant.homingMark(increaseContrast: contrast))"))
        XCTAssertTrue(palette.contains("palette.cornerNumeralLabel = UIColor(variant.cornerNumeralLegend(increaseContrast: contrast))"))
        XCTAssertTrue(palette.contains("palette.keyStroke = variant.trayIsDark ? UIColor(white: 1, alpha: 0.7) : UIColor(white: 0, alpha: 0.7)"))
        // No themed plate is glass: a callout is a keycap of the theme's own.
        XCTAssertTrue(palette.contains("palette.usesGlassPlates = false"))

        // The deck hands the session's theme to it, both times it resolves one.
        let deck = code(try source("Shared/Keyboard/YapKeyDeckSurfaceView.swift"))
        XCTAssertEqual(count(of: "theme: session.settings.themeID,", in: deck), 2)
        XCTAssertEqual(count(of: "themeAppearance: session.settings.themeAppearance", in: deck), 2)
        XCTAssertTrue(deck.contains("onPaletteChange?(resolved)"))
        // And a change of settings, the theme among them, reaches the deck as a field change.
        let session = code(try source("Shared/Keyboard/YapKeyboardTypingSession.swift"))
        XCTAssertTrue(session.contains("onFieldChange?(false)"))

        // The tray is painted behind the bar, the voice keyboard and the keys alike.
        let surface = code(try source("Shared/Keyboard/YapKeyboardSurfaceController.swift"))
        XCTAssertTrue(surface.contains("deck.onPaletteChange = { [weak self] palette in self?.paintTray(palette) }"))
        XCTAssertTrue(surface.contains("tray.treatment = palette.tray"))
        XCTAssertFalse(surface.contains("palette.tray.color"), "nothing solid that ends at the system's strip")

        // The SwiftUI bar and voice keyboard take their colors from the same theme.
        let view = code(try source("Shared/YapKeyboardView.swift"))
        XCTAssertTrue(view.contains("hostIsDark: glassIsDark, solid: asksForSolid, blendsWithDock: typing.settings.blendWithBottomDock"))
        XCTAssertTrue(view.contains("increaseContrast: colorSchemeContrast == .increased,"))
        // System Glass alone is let through to the system's glass, as the letter keys are.
        XCTAssertTrue(view.contains("translucent: sitsOnSystemGlass"))
        XCTAssertTrue(view.contains(
            "return resolve(variant.isDark ? .dark : .light, translucent: translucent && !increaseContrast)"
        ))
        XCTAssertTrue(view.contains("@Environment(\\.colorSchemeContrast) private var colorSchemeContrast"))
        XCTAssertTrue(view.contains("typing.settings.themeVariant(field: typing.field.appearance, fallbackIsDark: colorScheme == .dark)"))
        XCTAssertTrue(view.contains("themeVariant.trayIsDark ? .dark : .light"))
        // The voice-only keyboard's Space, Delete and Return wear the theme's own caps
        // where it sets them apart: Analog Orange's vermilion, Porcelain's cobalt.
        XCTAssertTrue(view.contains("? nil : YapKeycapTone(cap(.space), increaseContrast: increaseContrast),"))
        XCTAssertTrue(view.contains("? nil : YapKeycapTone(cap(.delete), increaseContrast: increaseContrast),"))
        XCTAssertTrue(view.contains("? YapKeycapTone(cap(.action), increaseContrast: increaseContrast) : nil,"))
        XCTAssertTrue(view.contains("palette: palette, tone: palette.spaceTone, insets: cellInsets,"))
        XCTAssertTrue(view.contains("tone: palette.deleteTone,"))
        XCTAssertTrue(view.contains("palette: palette, isFunction: true, tone: palette.returnTone, insets: cellInsets,"))
        // System Glass is the system's own look, as it was before there were themes.
        XCTAssertTrue(view.contains("guard !variant.themeID.isGlass, let tray = variant.tray else {"))

        // Nothing written on a themed bar or voice keyboard is at an opacity of the
        // view's own: each color is the theme's, measured on what is behind it.
        let themed = try XCTUnwrap(view.range(of: "_ variant: YapKeyboardThemeVariant, increaseContrast: Bool = false"))
        let themedEnd = try XCTUnwrap(view[themed.upperBound...].range(of: "\n    }\n"))
        let resolve = String(view[themed.upperBound..<themedEnd.lowerBound])
        for line in [
            "label: color(variant.trayLabel(increaseContrast: increaseContrast)),",
            "secondaryLabel: color(variant.traySecondaryLabel(increaseContrast: increaseContrast)),",
            "keySecondaryLabel: color(alpha.caption(increaseContrast: increaseContrast)),",
            "functionKeyLabel: color(modifier.legend(increaseContrast: increaseContrast)),",
            "divider: color(variant.trayDivider(increaseContrast: increaseContrast)),",
            "candidateLabel: color(variant.candidateLabel(increaseContrast: increaseContrast)),",
            "let keyInk = color(alpha.legend(increaseContrast: increaseContrast))",
            // The caps are the ones the letter keyboard draws, Increase Contrast and all.
            "variant.finish(role, increaseContrast: increaseContrast)",
            "key: color(alpha.fill),",
            "functionKey: color(modifier.fill),"
        ] {
            XCTAssertTrue(resolve.contains(line), line)
        }
        XCTAssertFalse(resolve.contains("ink.opacity("))
        XCTAssertEqual(count(of: ".opacity(", in: resolve), 1, "the shadow under a key, and nothing that is read")
        XCTAssertTrue(view.contains("caption = Color(uiColor: UIColor(finish.caption(increaseContrast: increaseContrast)))"))
        XCTAssertTrue(view.contains(".foregroundStyle(palette.spaceTone?.caption ?? palette.keySecondaryLabel)"))
        XCTAssertFalse(view.contains("spaceTone?.label.opacity("))
    }

    func testASculptedKeyIsOneStretchedImageAndAPressSwapsIt() throws {
        let renderer = code(try source("Shared/Keyboard/YapKeycapRenderer.swift"))
        // The cap is still a layer that never animates.
        XCTAssertTrue(renderer.contains("final class YapStaticLayer: CALayer {"))
        XCTAssertTrue(renderer.contains("let cap = YapStaticLayer()"))
        // Its image comes from the cache and stretches by its middle.
        // Set only when it is not the image the layer already shows: a key that has not
        // changed costs Core Animation nothing on a theme either.
        XCTAssertTrue(renderer.contains("let shown = slot.isPressed ? sculpted.pressed.image : sculpted.rest.image"))
        XCTAssertTrue(renderer.contains("if slot.capAppliedImage !== shown {"))
        XCTAssertTrue(renderer.contains("cap.contents = shown"))
        XCTAssertTrue(renderer.contains("cap.contentsCenter = sculpted.rest.center"))
        XCTAssertTrue(renderer.contains("cap.contentsScale = state.displayScale"))
        XCTAssertTrue(renderer.contains("YapKeycapSculptor.shared.image(for: specs.rest)"))
        XCTAssertTrue(renderer.contains("YapKeycapSculptor.shared.image(for: specs.pressed)"))
        // A sculpted cap has no shadow, border or mask of its own for the compositor.
        let sculptedBranch = try XCTUnwrap(renderer.range(of: "if let sculpted {"))
        let flatBranch = try XCTUnwrap(renderer.range(of: "} else {\n            slot.image = nil"))
        let sculpted = String(renderer[sculptedBranch.upperBound..<flatBranch.lowerBound])
        XCTAssertTrue(sculpted.contains("cap.shadowOpacity = 0"))
        XCTAssertTrue(sculpted.contains("cap.shadowPath = nil"))
        XCTAssertTrue(sculpted.contains("cap.borderWidth = 0"))
        XCTAssertFalse(sculpted.contains("CGPath("))
        XCTAssertFalse(renderer.contains("shouldRasterize"))
        XCTAssertFalse(renderer.contains("masksToBounds = true"))
        XCTAssertFalse(renderer.contains("CAGradientLayer"))
        XCTAssertFalse(renderer.contains("CAShapeLayer"))

        // A press touches one layer: its contents on a themed deck, its fill on a flat one.
        let press = try XCTUnwrap(renderer.range(of: "func setPressed(_ pressed: Bool, keyID: YapKeyID) {"))
        let pressEnd = try XCTUnwrap(renderer[press.upperBound...].range(of: "\n    }\n"))
        let pressed = String(renderer[press.upperBound..<pressEnd.lowerBound])
        XCTAssertTrue(pressed.contains("slot.cap.contents = pressed ? (slot.pressedImage ?? image) : image"))
        XCTAssertTrue(pressed.contains("slot.cap.backgroundColor = (pressed ? slot.pressedFill : slot.fill).cgColor"))
        XCTAssertFalse(pressed.contains("YapKeycapSculptor"), "nothing is drawn or looked up on a press")
        XCTAssertFalse(pressed.contains("render("))

        // Blank's letters and marks, and Analog Orange's numerals, are the theme's to say.
        XCTAssertTrue(renderer.contains("if theme.showsLegend(forCharacterLabel: label) {"))
        XCTAssertTrue(renderer.contains("isHoming = theme.isHomingKey(output: key.output)"))
        XCTAssertTrue(renderer.contains("numeral = theme.cornerNumeral(forOutput: key.output)"))
        XCTAssertTrue(renderer.contains("label = theme.printedLegend(for: label)"))
        XCTAssertTrue(renderer.contains("opacity *= palette.functionLegendOpacity"))
        XCTAssertTrue(renderer.contains("mark.backgroundColor = state.palette.homingMarkFill.cgColor"))
        XCTAssertTrue(renderer.contains("corner.foregroundColor = state.palette.cornerNumeralLabel.cgColor"))
        // No opacity a legend is printed at is the renderer's own to pick.
        XCTAssertFalse(renderer.contains("withAlphaComponent(state.palette.accessibility.increaseContrast"))
        XCTAssertTrue(renderer.contains("showLamp(theme.showsShiftLamp && key.role == .shift, isLit: isShiftOn"))
    }

    func testEveryCapAKeyCanTurnIntoIsDrawnBeforeItIsNeeded() throws {
        let renderer = code(try source("Shared/Keyboard/YapKeycapRenderer.swift"))
        // Each redraw starts by warming, and warming only draws what is not held yet.
        let render = try XCTUnwrap(renderer.range(of: "func render(_ snapshot: YapKeyLayoutSnapshot, state: YapKeycapRenderState) {"))
        let renderEnd = try XCTUnwrap(renderer[render.upperBound...].range(of: "\n    }\n"))
        let body = String(renderer[render.upperBound..<renderEnd.lowerBound])
        let warms = try XCTUnwrap(body.range(of: "warm(for: snapshot, state: state)"))
        let configures = try XCTUnwrap(body.range(of: "configure(slots[index], key: key, snapshot: snapshot, state: state)"))
        XCTAssertLessThan(warms.lowerBound, configures.lowerBound, "before the first key is drawn")
        XCTAssertTrue(renderer.contains("var prewarms = true"))

        // What is warmed: every kind of cap, Shift while it is on among them, Return as
        // the accent and as a plain key, and the microphone while it is live.
        XCTAssertEqual(
            Set(YapKeycapRoleStyle.allCases), [.alpha, .modifier, .action, .space, .delete, .activeModifier],
            "a new kind of cap has to be warmed as well"
        )
        XCTAssertTrue(renderer.contains("var fills = YapKeycapRoleStyle.allCases.map { role -> (UIColor, UIColor) in"))
        XCTAssertTrue(renderer.contains("fills.append((YapKeyboardVoiceAccent.fill, YapKeyboardVoiceAccent.pressedFill))"))
        XCTAssertTrue(renderer.contains("for spec in [pair.rest, pair.pressed] where !specs.contains(spec) {"))
        XCTAssertTrue(renderer.contains("warmedCaps = Self.reachableCapSpecs(palette: state.palette, displayScale: state.displayScale)"))
        XCTAssertTrue(renderer.contains("YapKeycapSculptor.shared.warm(warmedCaps)"))
        // A key asks for its image with the very spec that was warmed.
        XCTAssertEqual(count(of: "YapKeycapImageSpec(", in: renderer), 1)
        XCTAssertEqual(count(of: "Self.capSpecs(", in: renderer), 1)
        XCTAssertTrue(renderer.contains("let pair = capSpecs(fill: fill, pressedFill: pressedFill, palette: palette, displayScale: displayScale)"))
        // And the symbols Shift and the microphone turn into.
        XCTAssertTrue(renderer.contains("case .shift: names = Self.shiftSymbols"))
        XCTAssertTrue(renderer.contains("case .mic: names = Self.micSymbols"))
        XCTAssertTrue(renderer.contains("for state in YapShiftState.allCases {"))
        XCTAssertEqual(Set(YapShiftState.allCases.map(\.symbolName)), ["shift", "shift.fill", "capslock.fill"])

        let sculptor = code(try source("Shared/Keyboard/YapKeycapSculptor.swift"))
        XCTAssertTrue(sculptor.contains("func warm(_ specs: [YapKeycapImageSpec]) {"))
        XCTAssertTrue(sculptor.contains("private(set) var drawCount = 0"))
        XCTAssertEqual(count(of: "drawCount += 1", in: sculptor), 2, "counted wherever an image is drawn")
        XCTAssertEqual(count(of: "Self.draw(spec)", in: sculptor), 2)
        // Warming never pushes out what it is warming.
        XCTAssertTrue(sculptor.contains("if images.count + missing.count > capacity {"))
        XCTAssertTrue(sculptor.contains("images = images.filter { wanted.contains($0.key) }"))
        // A memory warning keeps the theme that is up and lets the rest go.
        XCTAssertTrue(sculptor.contains("func purge(keeping specs: [YapKeycapImageSpec] = []) {"))
        XCTAssertTrue(renderer.contains("YapKeycapSculptor.shared.purge(keeping: warmedCaps)"))

        // The picker's swatches are not typed on, and there are fourteen on a page.
        let picker = code(try source("Yap/Views/KeyboardThemePickerView.swift"))
        XCTAssertTrue(picker.contains("renderer.prewarms = style == .keyboard"))

        // The hosted tests put it to the real renderer and the real controller.
        let hosted = code(try source("YapKeyboardTests/YapKeyboardHostedLayoutTests.swift"))
        XCTAssertTrue(hosted.contains("func testOnceAThemeIsUpShiftAndEveryOtherKeyDrawNothingNew() throws {"))
        XCTAssertTrue(hosted.contains("func testWithoutWarmingTheFirstShiftDrawsItsCap() throws {"))
        XCTAssertTrue(hosted.contains("func testTheRealKeyboardWarmsEveryCapWhenAThemeGoesUp() throws {"))
        XCTAssertTrue(hosted.contains("func testBlanksSymbolsReadOnTheCapAsItIsDrawn() throws {"))
    }

    func testKeycapImagesAreDrawnOnceAndKeptSmall() throws {
        let sculptor = code(try source("Shared/Keyboard/YapKeycapSculptor.swift"))
        // One image per kind of cap, pressed or not, whatever key asks for it.
        XCTAssertTrue(sculptor.contains("struct YapKeycapImageSpec: Hashable {"))
        for field in [
            "var style: YapKeycapSurfaceStyle", "var fill: YapThemeColor", "var plate: YapThemeColor?", "var isPressed: Bool",
            "var scale: CGFloat"
        ] {
            XCTAssertTrue(sculptor.contains(field), field)
        }
        XCTAssertTrue(sculptor.contains("if let cached = images[spec] { return cached }"))
        XCTAssertTrue(sculptor.contains("images[spec] = drawn"))
        // Small: 13 pt of cap at each edge and 2 pt of stretch, plus room for the shadow.
        XCTAssertTrue(sculptor.contains("static let capInset: CGFloat = 13"))
        XCTAssertTrue(sculptor.contains("static let stretch: CGFloat = 2"))
        XCTAssertTrue(sculptor.contains("static let bleed = UIEdgeInsets(top: 1, left: 2, bottom: 4, right: 2)"))
        // The keyboard extension keeps few of them, and lets them go when memory is short.
        XCTAssertTrue(sculptor.contains("private let capacity = YapKeyboardHost.isAppExtension ? 28 : 640"))
        XCTAssertTrue(sculptor.contains("if images.count >= capacity { images.removeAll(keepingCapacity: true) }"))
        let renderer = code(try source("Shared/Keyboard/YapKeycapRenderer.swift"))
        XCTAssertTrue(renderer.contains("YapKeycapSculptor.shared.purge(keeping: warmedCaps)"))
        // Drawn with Core Graphics and nothing heavier.
        for banned in ["import SwiftUI", "import CoreImage", "import Metal", "import SpriteKit", "CIFilter", "UIVisualEffectView", "UIGlassEffect"] {
            XCTAssertFalse(sculptor.contains(banned), banned)
        }
        XCTAssertEqual(
            sculptor.components(separatedBy: .newlines).filter { $0.hasPrefix("import ") },
            ["import UIKit", "import YapCore"]
        )
    }

    // MARK: - Settings

    func testThePickerIsInTheAppAndTheKeycapsAreInBoth() throws {
        let app = try sources(ofTarget: "Yap")
        let keyboard = try sources(ofTarget: "YapKeyboard")
        let widgets = try sources(ofTarget: "YapLiveActivity")
        let camera = try sources(ofTarget: "YapLockedCameraCapture")
        let tests = try sources(ofTarget: "YapCoreTests")

        // The picker is a page of the app. No extension compiles it.
        XCTAssertTrue(app.contains("KeyboardThemePickerView.swift"))
        for (name, target) in [("YapKeyboard", keyboard), ("YapLiveActivity", widgets), ("YapLockedCameraCapture", camera)] {
            XCTAssertFalse(target.contains("KeyboardThemePickerView.swift"), name)
        }
        // The keycap images are the keyboard's, and the app's for the sandbox and the picker.
        XCTAssertTrue(app.contains("YapKeycapSculptor.swift"))
        XCTAssertTrue(keyboard.contains("YapKeycapSculptor.swift"))
        XCTAssertFalse(widgets.contains("YapKeycapSculptor.swift"))
        XCTAssertFalse(camera.contains("YapKeycapSculptor.swift"))
        XCTAssertTrue(tests.contains("YapKeyboardThemeTests.swift"))

        let project = try source("Yap.xcodeproj/project.pbxproj")
        XCTAssertEqual(count(of: "/* KeyboardThemePickerView.swift in Sources */,", in: project), 1)
        XCTAssertEqual(count(of: "/* YapKeycapSculptor.swift in Sources */,", in: project), 2)
        XCTAssertEqual(count(of: "/* YapKeyboardThemeTests.swift in Sources */,", in: project), 1)
        XCTAssertTrue(project.contains("path = \"Yap/Views/KeyboardThemePickerView.swift\";"))
        XCTAssertTrue(project.contains("path = \"Shared/Keyboard/YapKeycapSculptor.swift\";"))
        // The hosted keyboard tests compile the keyboard's sources by name, and put the
        // real controller in a theme: its tray, and every key drawn from a few images.
        XCTAssertTrue(try source("YapKeyboardTests/run-on-simulator.sh").contains("  Shared/Keyboard/YapKeycapSculptor.swift\n"))
        let hosted = code(try source("YapKeyboardTests/YapKeyboardHostedLayoutTests.swift"))
        XCTAssertTrue(hosted.contains("func testAThemedKeyboardPaintsItsTrayAndDrawsEveryKeyFromAFewImages() throws {"))
        XCTAssertTrue(hosted.contains("func testChangingTheThemeWhileUpRedrawsTheKeysAndTheTray() throws {"))
    }

    func testSettingsOpensThePickerAndThePickerSavesAtOnce() throws {
        // A "Theme" row in Settings → Keyboard, with the theme's name and a chip of its colors.
        let settings = code(try source("Yap/Views/KeyboardSettingsView.swift"))
        XCTAssertTrue(settings.contains("NavigationLink(value: YapSettingsRoute.keyboardThemes) {"))
        XCTAssertTrue(settings.contains("Text(prefs.themeID.displayName)"))
        XCTAssertTrue(settings.contains("KeyboardThemeChip(variant: YapKeyboardTheme.variant("))
        XCTAssertTrue(settings.contains(".accessibilityIdentifier(\"keyboard_theme_row\")"))
        let bridge = code(try source("Yap/Services/YapDictationBridge.swift"))
        XCTAssertTrue(bridge.contains("case keyboardThemes = \"keyboard-themes\""))
        XCTAssertTrue(bridge.contains("case .keyboardSandbox, .keyboardThemes: return [.keyboard, self]"))
        let hub = code(try source("Yap/Views/SettingsTabView.swift"))
        XCTAssertTrue(hub.contains("case .keyboardThemes:\n            KeyboardThemePickerView()"))

        let picker = code(try source("Yap/Views/KeyboardThemePickerView.swift"))
        // Auto | Light | Dark, saved like any other keyboard setting.
        XCTAssertTrue(picker.contains("Picker(\"Appearance\", selection: model.keyboardBinding(\\.themeAppearance)) {"))
        XCTAssertTrue(picker.contains("ForEach(YapKeyboardThemeAppearance.allCases) { appearance in"))
        XCTAssertTrue(picker.contains(".pickerStyle(.segmented)"))
        // Every theme, two to a row, by collection: all five, or the one that was picked.
        XCTAssertTrue(picker.contains("ForEach(YapKeyboardThemeCollection.allCases) { collection in"))
        XCTAssertEqual(count(of: "ForEach(collection.themes) { theme in card(theme) }", in: picker), 2)
        XCTAssertTrue(picker.contains(".accessibilityIdentifier(\"keyboard_theme_collection_\\(shown?.rawValue ?? \"all\")\")"))
        // A card always shows the theme as it comes; only the preview wears the user's keys.
        XCTAssertEqual(count(of: ".styling(prefs.customization.craft.functionKeys", in: picker), 1)
        XCTAssertTrue(picker.contains("model.updateKeyboardPreferences { change(&$0.customization.craft.functionKeys) }"))
        // The strips that go sideways are not smudged at their ends.
        XCTAssertEqual(
            count(of: "ScrollView(.horizontal", in: picker), count(of: ".yapWithoutScrollEdgeEffect()", in: picker)
        )
        XCTAssertEqual(count(of: "GridItem(.flexible(), spacing: 12)", in: picker), 2)
        // A tap saves to the shared store through the model, which tells the keyboard.
        XCTAssertTrue(picker.contains("model.updateKeyboardPreferences { $0.themeID = theme }"))
        XCTAssertTrue(bridge.contains("store.saveKeyboardPreferences(next)"))
        // The preview and the swatches are the keyboard's own renderer and palette.
        XCTAssertTrue(picker.contains("private let renderer = YapKeycapRenderer()"))
        XCTAssertTrue(picker.contains("YapKeyboardSurfacePalette.resolve("))
        XCTAssertTrue(picker.contains("renderer.render(snapshot, state: YapKeycapRenderState("))
        XCTAssertTrue(picker.contains("KeyboardThemeDeck(theme: prefs.themeID, isDark: showsDark, blendsWithDock: prefs.blendWithBottomDock, style: .keyboard)"))
        XCTAssertTrue(picker.contains("KeyboardThemeDeck(theme: theme, isDark: showsDark, blendsWithDock: prefs.blendWithBottomDock, style: .swatch)"))
        XCTAssertTrue(picker.contains(".accessibilityValue(\"Haptics: \\(texture)\")"))
        XCTAssertTrue(settings.contains("There are thirty-six, each"))
        // The swatch shows the home keys (Blank's marks) and the top row (the numerals).
        XCTAssertTrue(picker.contains("letters(\"qwerty\", in: 0, from: 0)"))
        XCTAssertTrue(picker.contains("letters(\"fghj\", in: 1, from: 1)"))

        // The sandbox paints the system's glass under the theme, and takes a new theme as its switches do.
        let sandbox = code(try source("Yap/Views/KeyboardSandboxView.swift"))
        XCTAssertTrue(sandbox.contains("isDark: sandbox.appearance.isDark(fallbackIsDark: colorScheme == .dark)"))
        XCTAssertTrue(sandbox.contains(".onChange(of: model.keyboardPreferences) { _, preferences in"))
    }
}
