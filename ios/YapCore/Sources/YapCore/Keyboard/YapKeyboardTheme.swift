import Foundation

// The looks Yap Keyboard's letter keys can wear, as plain values: which themes there are,
// what each one's Light and Dark are made of, and the few rules that are about legends and
// not colors (Blank's missing letters, Analog Orange's corner numerals). Nothing here
// draws: the UIKit deck turns a `YapKeyboardThemeVariant` into layers, and Settings draws
// its swatches from the same values.

// MARK: - Which Theme

/// The themes Settings → Keyboard → Theme offers, in the order it lists them.
///
/// Stored by raw value in `YapKeyboardPreferences`. A value a build does not know, or none
/// at all, reads as `.systemGlass`.
public enum YapKeyboardThemeID: String, CaseIterable, Codable, Identifiable, Sendable {
    /// The system keyboard's own flat keys over its material. The default.
    case systemGlass
    /// The system's glass keys, thinner, with a fine edge and no letters on them.
    case glassBlank
    /// Glass Blank with no letter keys to look at: open glass, two dots to find home by, and
    /// the same glass buttons round it.
    case phantomGlass
    /// Cushioned porcelain keycaps with a cobalt Return.
    case porcelainSculpt
    /// Physical PBT caps in a black chassis, with a vermilion Space and Delete.
    case bramsOrange
    /// Keycaps with no letters on them, for people who do not look.
    case blank
    /// Putty and charcoal, with one signal-orange key.
    case atelierBraun
    /// The two-tone electrostatic deck: off-white letters, stone-grey modifiers.
    case hhkbClassic
    /// A camera body: black or chrome, hairline chamfers, a red Return.
    case leicaNoctilux
    /// Yap's own paper and ink, with its caret-orange Return.
    case editorialPaper
    /// Sage, matcha and cream.
    case matchaBotanical
    /// Frost and fjord blue.
    case nordicSlate
    /// Stoneware: sand, earth and a terracotta Return.
    case kyotoClay
    /// A drafting table: hairline caps and monospaced legends.
    case draftsmanMono
    /// Smoked graphite and brass.
    case graphiteBrass
    /// Black, white and one vermilion key.
    case swissGrid
    /// A pocket synthesizer milled from one block of aluminum, with four colored encoder caps.
    case fieldSynth
    /// The 1980 rhythm composer: a row of sixteen step buttons in red, orange, yellow and white.
    case drumMachine
    /// The first personal stereo: blue-anodized steel, brushed silver transport keys, one orange button.
    case cassetteBlue
    /// A folding instant camera: brushed chrome, tan leather panels, a red shutter button.
    case instantFilm
    /// A box of 35 mm film: signal yellow, black type, one red block.
    case yellowBox
    /// The 1989 handheld: a grey brick, navy print, two magenta buttons, a four-shade green screen.
    case pocketConsole
    /// An amber monochrome terminal: a beige case round a dark tube, every character lit from behind.
    case amberCRT
    /// An e-reader's page: grey paper, black ink, no light of its own.
    case ePaper
    /// The 1969 portable typewriter: a lipstick-red shell, black keys, two orange spool caps.
    case valentine
    /// A mid-century portable in seafoam enamel, the color of a 1950s kitchen.
    case seafoam
    /// Bead-blasted grade 5 titanium with one anodized part.
    case titanium
    /// A saddler's bench: vegetable-tanned hide beside dark bridle leather.
    case espressoLeather
    /// A two-drum stencil print: fluorescent pink and federal blue on uncoated stock, never quite in register.
    case risoPrint
    /// Japanese lacquerware: vermilion and black under a deep gloss, with gold leaf.
    case urushi
    /// A classroom slate in a wooden frame, with white, yellow and pink chalk.
    case chalkboard
    /// The 1923 exhibition poster: three primaries, black, cream paper and circles.
    case bauhaus
    /// A watch crystal over a blue dial: thick, tinted and cold.
    case smokedSapphire
    /// Glacier ice: nearly white, blue only where it is deep.
    case glacier
    /// The translucent purple shell of a late-1990s handheld.
    case atomicViolet
    /// A shelf of amber pharmacy bottles with cream paper labels and black caps.
    case apothecary

    public var id: String { rawValue }

    /// The theme a keyboard wears until the user picks another.
    public static let defaultTheme: YapKeyboardThemeID = .systemGlass

    /// Drawn on the system's own keyboard glass, with no tray of Yap's behind the keys.
    public var isGlass: Bool {
        switch self {
        case .systemGlass, .glassBlank, .phantomGlass: return true
        default: return false
        }
    }

    /// The name in Settings.
    public var displayName: String {
        switch self {
        case .systemGlass: return "System Glass"
        case .glassBlank: return "Glass Blank"
        case .phantomGlass: return "Phantom"
        case .porcelainSculpt: return "Porcelain"
        case .bramsOrange: return "Analog Orange"
        case .blank: return "Blank"
        case .atelierBraun: return "Atelier"
        case .hhkbClassic: return "Classic Topre"
        case .leicaNoctilux: return "Noctilux"
        case .editorialPaper: return "Editorial Paper"
        case .matchaBotanical: return "Botanical"
        case .nordicSlate: return "Nordic Slate"
        case .kyotoClay: return "Kyoto Clay"
        case .draftsmanMono: return "Blueprint"
        case .graphiteBrass: return "Obsidian Brass"
        case .swissGrid: return "Swiss Grid"
        case .fieldSynth: return "Field Synth"
        case .drumMachine: return "Drum Machine"
        case .cassetteBlue: return "Cassette"
        case .instantFilm: return "Instant Film"
        case .yellowBox: return "Yellow Box"
        case .pocketConsole: return "Pocket Console"
        case .amberCRT: return "Amber Terminal"
        case .ePaper: return "E-Paper"
        case .valentine: return "Valentine"
        case .seafoam: return "Seafoam"
        case .titanium: return "Titanium"
        case .espressoLeather: return "Espresso Leather"
        case .risoPrint: return "Riso Print"
        case .urushi: return "Urushi"
        case .chalkboard: return "Chalkboard"
        case .bauhaus: return "Bauhaus"
        case .smokedSapphire: return "Smoked Sapphire"
        case .glacier: return "Glacier"
        case .atomicViolet: return "Atomic Violet"
        case .apothecary: return "Apothecary"
        }
    }

    /// One line under the name.
    public var summary: String {
        switch self {
        case .systemGlass: return "The system’s own keys"
        case .glassBlank: return "Clear keys, no letters"
        case .phantomGlass: return "Glass, no letter keys"
        case .porcelainSculpt: return "Cushioned, cobalt Return"
        case .bramsOrange: return "Vermilion Space & Delete"
        case .blank: return "No letters at all"
        case .atelierBraun: return "Putty, charcoal, orange"
        case .hhkbClassic: return "Two-tone electrostatic"
        case .leicaNoctilux: return "Camera body, red Return"
        case .editorialPaper: return "Yap’s paper and ink"
        case .matchaBotanical: return "Sage, matcha and cream"
        case .nordicSlate: return "Frost and fjord blue"
        case .kyotoClay: return "Stoneware and terracotta"
        case .draftsmanMono: return "Hairlines, mono legends"
        case .graphiteBrass: return "Graphite, brass legends"
        case .swissGrid: return "Black, white, one red"
        case .fieldSynth: return "Aluminum, four encoders"
        case .drumMachine: return "Red, orange, yellow keys"
        case .cassetteBlue: return "Blue steel, hot orange"
        case .instantFilm: return "Tan leather, red shutter"
        case .yellowBox: return "Film-box yellow and red"
        case .pocketConsole: return "Brick body, green screen"
        case .amberCRT: return "Amber phosphor on glass"
        case .ePaper: return "Ink on paper, no glare"
        case .valentine: return "Lipstick red, black keys"
        case .seafoam: return "Mint enamel, coral key"
        case .titanium: return "Raw metal, anodized key"
        case .espressoLeather: return "Saddle tan and espresso"
        case .risoPrint: return "Two inks, off register"
        case .urushi: return "Lacquer, vermilion, gold"
        case .chalkboard: return "Slate green, chalk marks"
        case .bauhaus: return "Red, yellow, blue, round"
        case .smokedSapphire: return "Deep blue tinted glass"
        case .glacier: return "Ice-clear, cyan Return"
        case .atomicViolet: return "See-through purple shell"
        case .apothecary: return "Amber glass, paper label"
        }
    }
}

/// The groups the theme picker lists the themes in. Every theme is in exactly one.
public enum YapKeyboardThemeCollection: String, CaseIterable, Identifiable, Sendable {
    case glass, keycaps, studio, print, craft

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .glass: return "Glass"
        case .keycaps: return "Keycaps"
        case .studio: return "Studio"
        case .print: return "Print"
        case .craft: return "Craft"
        }
    }

    /// Beside the title.
    public var caption: String {
        switch self {
        case .glass: return "The system’s glass, and glass of its own"
        case .keycaps: return "Keyboards and typewriters"
        case .studio: return "Cameras, synthesizers and machines"
        case .print: return "Paper, ink and the classroom"
        case .craft: return "Metal, leather, clay and lacquer"
        }
    }

    /// In the order they are shown.
    public var themes: [YapKeyboardThemeID] {
        switch self {
        case .glass:
            return [.systemGlass, .glassBlank, .phantomGlass, .smokedSapphire, .glacier, .atomicViolet, .apothecary]
        case .keycaps:
            return [.porcelainSculpt, .bramsOrange, .blank, .atelierBraun, .hhkbClassic, .valentine, .seafoam]
        case .studio:
            return [
                .leicaNoctilux, .fieldSynth, .drumMachine, .cassetteBlue, .instantFilm, .yellowBox, .pocketConsole, .amberCRT
            ]
        case .print:
            return [.editorialPaper, .draftsmanMono, .swissGrid, .ePaper, .risoPrint, .chalkboard, .bauhaus]
        case .craft:
            return [.matchaBotanical, .nordicSlate, .kyotoClay, .graphiteBrass, .titanium, .espressoLeather, .urushi]
        }
    }
}

public extension YapKeyboardThemeID {
    var collection: YapKeyboardThemeCollection {
        switch self {
        case .systemGlass, .glassBlank, .phantomGlass, .smokedSapphire, .glacier, .atomicViolet, .apothecary:
            return .glass
        case .porcelainSculpt, .bramsOrange, .blank, .atelierBraun, .hhkbClassic, .valentine, .seafoam:
            return .keycaps
        case .leicaNoctilux, .fieldSynth, .drumMachine, .cassetteBlue, .instantFilm, .yellowBox, .pocketConsole, .amberCRT:
            return .studio
        case .editorialPaper, .draftsmanMono, .swissGrid, .ePaper, .risoPrint, .chalkboard, .bauhaus:
            return .print
        case .matchaBotanical, .nordicSlate, .kyotoClay, .graphiteBrass, .titanium, .espressoLeather, .urushi:
            return .craft
        }
    }
}

/// Whether a theme follows the field and the system between its Light and its Dark, or is
/// held to one of them.
public enum YapKeyboardThemeAppearance: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Light or dark as the field asks, and as the system is when the field says nothing.
    case automatic
    case light
    case dark

    public var id: String { rawValue }

    public static let defaultAppearance: YapKeyboardThemeAppearance = .automatic

    /// The name on the segmented control.
    public var shortTitle: String {
        switch self {
        case .automatic: return "Auto"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    /// Whether the keyboard is drawn dark.
    ///
    /// - Parameters:
    ///   - field: the field's `keyboardAppearance`. It decides in `.automatic` and is
    ///     overruled by `.light` and `.dark`: a theme held to one of them stays there.
    ///   - fallbackIsDark: the system's own scheme, for a field that says nothing.
    public func isDark(field: YapKeyboardAppearanceMode, fallbackIsDark: Bool) -> Bool {
        switch self {
        case .automatic: return field.isDark(fallbackIsDark: fallbackIsDark)
        case .light: return false
        case .dark: return true
        }
    }
}

// MARK: - Colors

/// A color as four numbers, so a theme can be compared, hashed and tested with no UIKit.
public struct YapThemeColor: Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// `0xRRGGBB`.
    public init(_ hex: UInt32, alpha: Double = 1) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    public static let white = YapThemeColor(0xFFFFFF)
    public static let black = YapThemeColor(0x000000)

    public func opacity(_ alpha: Double) -> YapThemeColor {
        YapThemeColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// This color with `amount` of `other` stirred in, 0 to 1. Alpha stays this color's.
    public func mixed(with other: YapThemeColor, _ amount: Double) -> YapThemeColor {
        let t = min(max(amount, 0), 1)
        return YapThemeColor(
            red: red + (other.red - red) * t,
            green: green + (other.green - green) * t,
            blue: blue + (other.blue - blue) * t,
            alpha: alpha
        )
    }

    public func lightened(_ amount: Double) -> YapThemeColor { mixed(with: .white, amount) }
    public func darkened(_ amount: Double) -> YapThemeColor { mixed(with: .black, amount) }

    /// WCAG relative luminance, 0 (black) to 1 (white). Alpha is not counted.
    public var luminance: Double {
        func channel(_ value: Double) -> Double {
            value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
    }

    /// WCAG contrast ratio against `other`, 1 to 21.
    public func contrast(against other: YapThemeColor) -> Double {
        let lighter = max(luminance, other.luminance)
        let darker = min(luminance, other.luminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// What the eye gets when this color is laid over `backdrop` at its own alpha. Opaque.
    public func composited(over backdrop: YapThemeColor) -> YapThemeColor {
        let a = min(max(alpha, 0), 1)
        return YapThemeColor(
            red: red * a + backdrop.red * (1 - a),
            green: green * a + backdrop.green * (1 - a),
            blue: blue * a + backdrop.blue * (1 - a)
        )
    }

    /// The contrast of this color as it is seen on `backdrop`: its alpha counted, which
    /// `contrast(against:)` does not do. A legend at a third of its strength is judged as
    /// the faint color it comes out as, not as the ink it was mixed from.
    public func compositedContrast(on backdrop: YapThemeColor) -> Double {
        let ground = backdrop.opacity(1)
        return composited(over: ground).contrast(against: ground)
    }

    /// Black or white, whichever stands further from `backdrop`: what Increase Contrast
    /// prints everything in. Never less than 4.58 to 1, whatever the backdrop.
    public static func strongest(on backdrop: YapThemeColor) -> YapThemeColor {
        backdrop.contrast(against: .black) >= backdrop.contrast(against: .white) ? .black : .white
    }

    /// This color at `opacity`, or as much stronger as it takes to reach `ratio` on
    /// `backdrop`: quiet where quiet is still legible, and no quieter than that.
    ///
    /// One opacity cannot serve every theme. At 72% the ink of a QuickType candidate is
    /// 10.5 to 1 on Swiss Grid's black tray and 3.2 to 1 on Blank's chalk one. Full
    /// strength is the most there is to give: a color that falls short of `ratio` even
    /// then comes back opaque.
    public func quieted(to opacity: Double, on backdrop: YapThemeColor, keeping ratio: Double) -> YapThemeColor {
        let preferred = min(max(opacity, 0), 1)
        func reads(_ alpha: Double) -> Bool {
            self.opacity(alpha).compositedContrast(on: backdrop) >= ratio
        }
        if reads(preferred) { return self.opacity(preferred) }
        guard reads(1) else { return self.opacity(1) }
        var low = preferred
        var high = 1.0
        for _ in 0..<20 {
            let middle = (low + high) / 2
            if reads(middle) { high = middle } else { low = middle }
        }
        // Up to the next hundredth: a whole number to read in a test, and a hair to spare.
        let rounded = min((high * 100).rounded(.up) / 100, 1)
        return self.opacity(reads(rounded) ? rounded : 1)
    }
}

/// How legible what is printed on the keyboard has to be, as WCAG contrast ratios of the
/// color as it is seen: laid over what is behind it, its opacity counted.
public enum YapKeyboardLegibility {
    /// Words: QuickType candidates, captions, the status in the bar.
    public static let text = 4.5
    /// Symbols and marks: the glyphs on the function keys, Blank's homing dashes.
    public static let symbol = 3.0
    /// Words with Increase Contrast on, where the backdrop is a tray or a letter cap.
    public static let increasedText = 7.0
}

/// One kind of keycap: what it is filled with, at rest and under a finger, and the color
/// of what is printed on it.
public struct YapKeycapFinish: Hashable, Sendable {
    public var fill: YapThemeColor
    public var pressedFill: YapThemeColor
    public var legend: YapThemeColor

    public init(fill: YapThemeColor, pressedFill: YapThemeColor? = nil, legend: YapThemeColor) {
        self.fill = fill
        // A pressed cap moves toward its legend: darker on a light cap, lighter on a dark one.
        self.pressedFill = pressedFill ?? (fill.luminance > 0.32 ? fill.darkened(0.13) : fill.lightened(0.14))
        self.legend = legend
    }

    public init(_ fill: UInt32, legend: UInt32) {
        self.init(fill: YapThemeColor(fill), legend: YapThemeColor(legend))
    }

    /// What is printed on the cap: the theme's own color, or with Increase Contrast on,
    /// black or white, whichever is further from the cap.
    public func legend(increaseContrast: Bool) -> YapThemeColor {
        increaseContrast ? .strongest(on: fill) : legend
    }

    /// A caption on the cap, such as "space" or "Tap to finish": a step quieter than the
    /// legend where that still reads as text, and at full strength with Increase Contrast.
    public func caption(increaseContrast: Bool) -> YapThemeColor {
        let ink = legend(increaseContrast: increaseContrast)
        guard !increaseContrast else { return ink }
        return ink.quieted(to: 0.66, on: fill, keeping: YapKeyboardLegibility.text)
    }

    /// The cap with its fill moved `amount` of the way from its ink, 0 to 1: darker under
    /// a light legend, lighter under a dark one. Black or white on it only gains.
    public func deepened(_ amount: Double) -> YapKeycapFinish {
        guard amount > 0 else { return self }
        let away: YapThemeColor = YapThemeColor.strongest(on: fill) == .white ? .black : .white
        return YapKeycapFinish(
            fill: fill.mixed(with: away, amount), pressedFill: pressedFill.mixed(with: away, amount), legend: legend
        )
    }
}

// MARK: - How a Keycap Is Made

/// How a theme's keycaps are built up.
public enum YapKeycapSurfaceStyle: String, CaseIterable, Sendable {
    /// One flat translucent fill over the system's material: the system keyboard's own.
    case flatGlass
    /// A cushion: a raised rim, a soft dish inside it and a crisp lip underneath.
    case sculptedBevel
    /// A physical keycap seen from above: side walls round a flat top, deepest at the front.
    case pbtDish
    /// A flat cap with a hairline round it and a thin chamfer of light along the top.
    case hairline
    /// A milled metal key: a cut edge, a top that is very slightly scooped, no lip.
    case machinedMetal
    /// A dome under deep gloss: lacquer, enamel, glossy plastic. A window of light near the top.
    case lacquerGloss
    /// A pane of tinted glass that what is behind it shows through.
    case glassPane

    /// Drawn once into a small stretchable image, not as a layer's own fill.
    public var isSculpted: Bool {
        self != .flatGlass
    }
}

/// The flat top of a PBT keycap at rest, which is not one color. Lit from above, it runs
/// from lighter than its fill along the far edge to a little darker along the near one,
/// and on a dark cap all of it but the near edge is lighter than the fill: 0x242426 is
/// 0x282829 where a symbol sits. A legend is read against that, not against the fill.
///
/// The keycap's image is drawn from this, so what is measured here is what is on screen.
public struct YapKeycapDishTop: Hashable, Sendable {
    /// Along the far edge.
    public var upper: YapThemeColor
    /// Along the near edge.
    public var lower: YapThemeColor

    public init(fill: YapThemeColor) {
        let pale = Self.isPale(fill)
        upper = fill.lightened(pale ? 0.3 : 0.05)
        lower = fill.darkened(pale ? 0.02 : 0.05)
    }

    /// Near white: a porcelain or chalk cap, whose rim can only get brighter by a little
    /// and whose shading has to come from grey.
    public static func isPale(_ color: YapThemeColor) -> Bool {
        color.luminance > 0.66
    }

    /// How far down the top its middle band lies, 0 to 1. The image stretches there, so
    /// on a key of any height this is the color under a symbol, and under Blank's dash.
    public static let legendDepth = 0.58

    /// The color `depth` of the way down the top, 0 at the far edge and 1 at the near one.
    public func color(at depth: Double) -> YapThemeColor {
        upper.mixed(with: lower, depth)
    }

    /// What a symbol in the middle of the key is printed on.
    public var underLegend: YapThemeColor {
        color(at: Self.legendDepth)
    }
}

/// The glass of `YapKeycapSurfaceStyle.glassPane`.
public enum YapKeycapGlassPane {
    /// How much of a pane is its own color. The rest is what is behind it.
    public static let opacity = 0.84
}

/// The typeface the legends are set in. Every one of them is on every iPhone.
public enum YapKeycapLegendDesign: String, CaseIterable, Sendable {
    case system
    case monospaced
    /// The system's own rounded and serif designs.
    case rounded
    case serif
    /// DIN Condensed Bold.
    case condensed
    /// American Typewriter.
    case typewriter
}

/// What marks the two home keys of a theme that prints no letters.
public enum YapHomingMarkShape: String, Sendable {
    /// A short dash low on the cap, where a real one has its ridge.
    case dash
    /// The same, finer: a hairline on glass.
    case hairline
    /// A dot in the middle of where the key would be.
    case dot
}

/// The four kinds of keycap a theme draws differently, plus Shift while it is on.
public enum YapKeycapRoleStyle: String, CaseIterable, Sendable {
    /// Letters, numbers and punctuation.
    case alpha
    /// Shift, 123, Globe, the microphone, and a plain Return on a theme that does not
    /// accent it.
    case modifier
    /// Return, where the theme accents it or the field has named it (Go, Search, Send).
    case action
    case space
    case delete
    /// Shift while it is on, and Caps Lock.
    case activeModifier
}

// MARK: - One Theme, Light or Dark

/// Everything about one theme in one of its two appearances.
public struct YapKeyboardThemeVariant: Hashable, Sendable {
    public var themeID: YapKeyboardThemeID
    public var isDark: Bool
    public var surface: YapKeycapSurfaceStyle

    /// What the keys sit in. Nil on the glass themes, which sit on the system's own material.
    public var tray: YapThemeColor?
    /// Text and icons drawn straight on the tray: the QuickType bar, the voice keyboard's
    /// captions.
    public var trayInk: YapThemeColor

    public var alpha: YapKeycapFinish
    public var modifier: YapKeycapFinish
    public var action: YapKeycapFinish
    public var space: YapKeycapFinish
    public var delete: YapKeycapFinish
    public var activeModifier: YapKeycapFinish

    /// A plain Return is the accent too, not only Go and Search.
    public var accentsPlainReturn: Bool
    /// The line round a hairline cap.
    public var stroke: YapThemeColor?
    /// The one color that is not a neutral: the selected alternate, Shift's lamp.
    public var accent: YapThemeColor

    public var legendDesign: YapKeycapLegendDesign
    /// Legends a step heavier than the system's regular.
    public var usesMediumLegends: Bool
    public var cornerRadius: Double

    /// Letters are printed as capitals whatever Shift is doing, as on a real keycap. Shift
    /// itself still shows its state.
    public var printsCapitals: Bool
    /// Letter keys carry no legend at all.
    public var hidesLetterLegends: Bool
    /// The letter keys have no caps: one is only seen while a finger is on it. Space, Return,
    /// Delete, Shift and the rest keep theirs. With Increase Contrast on, every key has an
    /// outline all the same.
    public var hidesKeycaps: Bool
    public var homingMarkShape: YapHomingMarkShape
    /// The letters that carry a homing mark instead.
    public var homingKeys: [String]
    /// How strongly the symbols on Shift, Delete, 123, Return, Globe and the microphone
    /// are printed, 0 to 1. Blank whispers them, and a whisper is still read: what comes
    /// out on the cap is `YapKeyboardLegibility.symbol` to 1 or better.
    public var functionLegendOpacity: Double
    /// How far every cap's fill moves away from its ink with Increase Contrast on, 0 to 1.
    /// White on Blank's obsidian letter cap is 14.7 to 1 as the cap is drawn, and white
    /// is all the ink there is: the cap has to give the rest.
    public var increasedContrastDepth: Double
    /// The top letter row carries `1` to `0` in its corners.
    public var showsTopRowNumerals: Bool
    /// Shift carries a small lamp that lights while it is on.
    public var showsShiftLamp: Bool
    /// The function keys the theme sets apart from `modifier`: only Shift, 123, Globe and the
    /// microphone. Space, Return and Delete have a role each.
    public var keyFinishes: [YapFunctionKey: YapKeycapFinish] = [:]
    /// A second ink that shows past the lower right edge of every cap, as in a print that is
    /// out of register.
    public var plate: YapThemeColor?

    /// The finish of one kind of keycap.
    public func finish(_ role: YapKeycapRoleStyle) -> YapKeycapFinish {
        switch role {
        case .alpha: return alpha
        case .modifier: return modifier
        case .action: return action
        case .space: return space
        case .delete: return delete
        case .activeModifier: return activeModifier
        }
    }

    /// The theme's cap for one function key: its own, or its kind's.
    public func finish(for key: YapFunctionKey) -> YapKeycapFinish {
        keyFinishes[key] ?? finish(key.role)
    }

    /// The finish of one kind of keycap as it is drawn: the theme's own, or with Increase
    /// Contrast on, the same cap `increasedContrastDepth` further from its ink.
    public func finish(_ role: YapKeycapRoleStyle, increaseContrast: Bool) -> YapKeycapFinish {
        increaseContrast ? finish(role).deepened(increasedContrastDepth) : finish(role)
    }

    /// What a symbol on a cap of `role` is read against: the cap's fill, or on a PBT cap
    /// the band of its shaded top that the symbol sits on.
    public func legendBackdrop(_ role: YapKeycapRoleStyle, increaseContrast: Bool) -> YapThemeColor {
        let fill = finish(role, increaseContrast: increaseContrast).fill
        return surface == .pbtDish ? YapKeycapDishTop(fill: fill).underLegend : fill
    }

    /// The tray reads as dark, whatever the variant is called: text on it is light, and
    /// the bar's controls are drawn for a dark scheme. Analog Orange's Light sits in a
    /// black chassis.
    public var trayIsDark: Bool {
        guard let tray else { return isDark }
        return tray.luminance < 0.24
    }

    /// What is painted between the system's keyboard glass and the keys.
    ///
    /// The strip under every keyboard, with Globe and the microphone in it, is the system's
    /// and cannot be painted: whatever Yap lays behind its keys ends right above it. So a
    /// tray is not a slab that stops there, unless the user has asked for one: it has faded
    /// away by the bottom edge.
    /// Over glass of its own kind, light on light or dark on dark, it is no more than a tint
    /// to begin with. Over glass of the other kind the bar's lettering needs all of the tray
    /// under it, and the tray is opaque from there down to the last row of keys, whose caps
    /// carry their own legends over the fade.
    ///
    /// It goes by the tray and not by the variant's name: Analog Orange's Light sits in a
    /// black chassis, which is a dark tray on a light field.
    ///
    /// - Parameters:
    ///   - hostIsDark: the glass behind the keyboard is dark.
    ///   - solid: less transparency or more contrast was asked for.
    ///   - blendsWithDock: "Blend with Bottom Dock" is on. Off, a theme's tray is all of its
    ///     color, whatever the glass, and ends in a crisp edge at the system's strip. The
    ///     glass themes have no tray to show, on glass of their own kind.
    public func trayTreatment(
        hostIsDark: Bool, solid: Bool, blendsWithDock: Bool = true
    ) -> YapKeyboardTrayTreatment {
        guard let tray else {
            // A glass theme held to the appearance the glass is not in brings its own.
            guard isDark != hostIsDark else { return .none }
            let foot = hidesKeycaps ? YapKeyboardTrayTreatment.bareFoot : YapKeyboardTrayTreatment.bottomFeather
            return .plate(trayBackdrop, foot: blendsWithDock ? foot : 0)
        }
        guard blendsWithDock else { return .plate(tray.opacity(1), foot: 0) }
        if solid || trayIsDark != hostIsDark {
            return .plate(tray.opacity(1), foot: YapKeyboardTrayTreatment.bottomFeather)
        }
        return .veil(tray.opacity(YapKeyboardTrayTreatment.veilStrength))
    }

    /// What a key stands on, as it is seen: the tray's tint over the system's glass of its
    /// own kind, or the tray itself where that is a plate.
    public func seenBackdrop(hostIsDark: Bool, solid: Bool, blendsWithDock: Bool = true) -> YapThemeColor {
        switch trayTreatment(hostIsDark: hostIsDark, solid: solid, blendsWithDock: blendsWithDock) {
        case .none: return Self.systemBackdrop(isDark: hostIsDark)
        case .veil(let tint): return tint.composited(over: Self.systemBackdrop(isDark: hostIsDark))
        case .plate(let color, _): return color
        }
    }

    /// A cap of `role` as it is seen: a glass pane over what is behind the keyboard, and any
    /// other cap, or a pane that is to be solid, as it is.
    public func seenCap(_ role: YapKeycapRoleStyle, hostIsDark: Bool, solid: Bool) -> YapThemeColor {
        let fill = finish(role).fill
        guard surface == .glassPane, !solid else { return fill.opacity(1) }
        return fill.opacity(YapKeycapGlassPane.opacity)
            .composited(over: seenBackdrop(hostIsDark: hostIsDark, solid: false))
    }

    /// The same theme with its tray as it is seen, for what is written straight on it: the
    /// bar and the voice keyboard's captions. Quiet text is then as quiet as it can be on
    /// what is really behind it.
    public func seated(hostIsDark: Bool, solid: Bool, blendsWithDock: Bool = true) -> YapKeyboardThemeVariant {
        guard tray != nil else { return self }
        var seated = self
        seated.tray = seenBackdrop(hostIsDark: hostIsDark, solid: solid, blendsWithDock: blendsWithDock)
        return seated
    }

    /// The system's keyboard glass over a plain page, as it measures on iOS 27.
    public static func systemBackdrop(isDark: Bool) -> YapThemeColor {
        YapThemeColor(isDark ? 0x202020 : 0xE2E3E8)
    }

    // MARK: Legends

    /// Whether a typing key's legend is printed.
    ///
    /// Only the blank themes leave any out, and only the letters: numbers, punctuation and the keys
    /// of the `123` and `#+=` layers keep theirs, so a password can still be typed.
    public func showsLegend(forCharacterLabel label: String) -> Bool {
        guard hidesLetterLegends else { return true }
        return !(label.count == 1 && label.first?.isLetter == true)
    }

    /// Whether pressing the key for `label` raises a bubble with it. On the two blank glass
    /// themes the glass lights up under the finger instead: a letter that jumps out at
    /// every press is not a keyboard with no letters on it.
    public func showsCallout(forLabel label: String) -> Bool {
        !themeID.isGlass || showsLegend(forCharacterLabel: label)
    }

    /// Whether the key that types `output` carries a homing mark.
    public func isHomingKey(output: String?) -> Bool {
        guard let output else { return false }
        return homingKeys.contains(output.lowercased())
    }

    /// The numeral in the corner of the key that types `output`: `q` is `1`, `p` is `0`.
    /// Nil for every other key, and on a theme without them.
    public func cornerNumeral(forOutput output: String?) -> String? {
        guard showsTopRowNumerals, let output else { return nil }
        return YapKeyboardTheme.topRowNumerals[output.lowercased()]
    }

    /// The legend a letter key prints for `label`, the layout's own.
    public func printedLegend(for label: String) -> String {
        guard printsCapitals, label.count == 1, label.first?.isLetter == true else { return label }
        return label.uppercased()
    }

    /// How strongly a function key's symbol is printed. Full strength with Increase
    /// Contrast on, whatever the theme asks for.
    public func functionLegendOpacity(increaseContrast: Bool) -> Double {
        increaseContrast ? 1 : functionLegendOpacity
    }

    /// The symbol on a function key as it is printed, opacity and all: Shift at rest,
    /// 123, Globe, the microphone and a plain Return for `.modifier`, Delete for `.delete`.
    /// The other kinds of cap are never whispered and print their legend as it is.
    public func functionLegend(_ role: YapKeycapRoleStyle, increaseContrast: Bool) -> YapThemeColor {
        let ink = finish(role).legend(increaseContrast: increaseContrast)
        guard role == .modifier || role == .delete else { return ink }
        return ink.opacity(functionLegendOpacity(increaseContrast: increaseContrast))
    }

    /// Blank's dash on F and J as it is drawn: the letter cap's ink, as quiet as the
    /// symbols on the function keys and no quieter. It is all there is to find the home
    /// row by.
    public func homingMark(increaseContrast: Bool) -> YapThemeColor {
        alpha.legend(increaseContrast: increaseContrast)
            .opacity(functionLegendOpacity(increaseContrast: increaseContrast))
    }

    /// The numeral in the corner of a top-row key as it is printed: the letter cap's ink
    /// at 72%, or as much more of it as it takes to stay 3 to 1 on the cap.
    public func cornerNumeralLegend(increaseContrast: Bool) -> YapThemeColor {
        let ink = alpha.legend(increaseContrast: increaseContrast)
        guard !increaseContrast else { return ink }
        return ink.quieted(to: 0.72, on: alpha.fill, keeping: YapKeyboardLegibility.symbol)
    }

    // MARK: Glide Trail

    /// How much of itself the trail of a gliding finger shows, where that is enough to
    /// see it: the letters under it stay readable through the rest.
    public static let glideTrailOpacity = 0.72

    /// The trail a finger leaves as it glides from letter to letter: the theme's accent,
    /// so the one color that is not a neutral is the one that follows the finger.
    ///
    /// It is drawn over the letter caps, and has to be seen there: 3 to 1 against the cap
    /// as it is drawn, its opacity counted, in Light and in Dark. An accent too close to
    /// the caps (Analog Orange's vermilion on its cream ones) is moved toward black or
    /// white, whichever is further from the cap, only as far as it takes, so it keeps its
    /// hue. With Increase Contrast on it is opaque and 4.5 to 1.
    ///
    /// System Glass keeps Yap's own orange, `#FF6B2C`, as it was measured over the
    /// system's keys: its accent is the system's blue, which is Return's and not Yap's.
    public func glideTrail(increaseContrast: Bool) -> YapThemeColor {
        guard themeID != .systemGlass else {
            return YapThemeColor(0xFF6B2C, alpha: Self.glideTrailOpacity)
        }
        let cap = legendBackdrop(.alpha, increaseContrast: increaseContrast).opacity(1)
        let ratio = increaseContrast ? YapKeyboardLegibility.text : YapKeyboardLegibility.symbol
        let ink = YapKeycapInk.legible(accent, on: cap, ratio: ratio)
        guard !increaseContrast else { return ink }
        return ink.quieted(to: Self.glideTrailOpacity, on: cap, keeping: ratio)
    }

    // MARK: On the Tray

    /// What the bar and the voice keyboard are written on: the theme's tray, or for
    /// a glass theme, which has none, the system keyboard's backdrop without its material.
    public var trayBackdrop: YapThemeColor {
        tray?.opacity(1) ?? Self.systemBackdrop(isDark: isDark)
    }

    /// Text on the tray: the theme's ink, or black or white with Increase Contrast on.
    public func trayLabel(increaseContrast: Bool) -> YapThemeColor {
        increaseContrast ? .strongest(on: trayBackdrop) : trayInk
    }

    /// The quieter text on the tray: the status in the bar, a placeholder, "Release to
    /// insert". As quiet as 64% where that still reads as text.
    public func traySecondaryLabel(increaseContrast: Bool) -> YapThemeColor {
        let ink = trayLabel(increaseContrast: increaseContrast)
        guard !increaseContrast else { return ink }
        return ink.quieted(to: 0.64, on: trayBackdrop, keeping: YapKeyboardLegibility.text)
    }

    /// A QuickType candidate that is not the one about to be applied: a step quieter than
    /// a label, as the system's are, and still text.
    public func candidateLabel(increaseContrast: Bool) -> YapThemeColor {
        let ink = trayLabel(increaseContrast: increaseContrast)
        guard !increaseContrast else { return ink }
        return ink.quieted(to: 0.72, on: trayBackdrop, keeping: YapKeyboardLegibility.text)
    }

    /// The hairlines between QuickType candidates and round the status pill. Decoration
    /// at 16% of the ink, and a line that can be seen with Increase Contrast on.
    public func trayDivider(increaseContrast: Bool) -> YapThemeColor {
        let ink = trayLabel(increaseContrast: increaseContrast)
        guard increaseContrast else { return ink.opacity(0.16) }
        return ink.quieted(to: 0.5, on: trayBackdrop, keeping: YapKeyboardLegibility.symbol)
    }
}

// MARK: - Behind the Keys

/// What the keyboard paints behind its keys (`YapKeyboardThemeVariant.trayTreatment`).
public enum YapKeyboardTrayTreatment: Hashable, Sendable {
    /// Nothing: the system's glass runs behind the keys and on under the strip below them.
    case none
    /// A tint of the glass that has faded to nothing at the top edge and the bottom one.
    case veil(YapThemeColor)
    /// The tray itself, opaque behind everything that is written on it, and faded out behind
    /// the last row of keys, over its last `foot` points. With no foot it is whole right down
    /// to the bottom edge.
    case plate(YapThemeColor, foot: Double)

    /// How much of the tray's color a veil has where it is strongest.
    public static let veilStrength = 0.34
    /// How far above the system's strip the fade begins: inside the last row of keys.
    public static let bottomFeather = 32.0
    /// The same where the last row has no caps, and its symbols are written on the tray: the
    /// fade is all under them.
    public static let bareFoot = 12.0
    /// And how far under the top edge a veil is at its full strength. The system's glass
    /// begins above Yap's first pixel.
    public static let topFeather = 18.0
    /// A plate's is shorter: it is whole again before the first line of text in the bar.
    public static let plateTopFeather = 14.0

    /// What is painted, at its full strength. `nil` for nothing.
    public var color: YapThemeColor? {
        switch self {
        case .none: return nil
        case .veil(let tint): return tint
        case .plate(let color, _): return color
        }
    }

    /// One stop of the gradient: where it is, 0 at the top edge and 1 at the bottom, and
    /// how much of the color is there.
    public struct Stop: Equatable, Sendable {
        public var location: Double
        public var strength: Double
    }

    /// The gradient of a tray `height` points tall. It eases in and out: a straight ramp
    /// shows a faint line where it starts, which is the line it is there to be rid of.
    public func stops(height: Double) -> [Stop] {
        guard color != nil, height > 0, height.isFinite else { return [] }
        let topReach: Double
        let foot: Double
        if case .plate(_, let bare) = self {
            (topReach, foot) = (Self.plateTopFeather, bare)
        } else {
            (topReach, foot) = (Self.topFeather, Self.bottomFeather)
        }
        // On a keyboard too short for both, the two meet in the middle.
        let scale = min(1, height / (topReach + foot))
        let top = topReach * scale / height
        let bottom = foot * scale / height
        let steps = 6
        let ramp = (0...steps).map { step -> (Double, Double) in
            let t = Double(step) / Double(steps)
            return (t, t * t * (3 - 2 * t))
        }
        let rise = ramp.map { Stop(location: $0.0 * top, strength: $0.1) }
        guard foot > 0 else { return rise + [Stop(location: 1, strength: 1)] }
        let fall = ramp.reversed().map { Stop(location: 1 - $0.0 * bottom, strength: $0.1) }
        return rise + fall
    }
}

// MARK: - The Themes

/// The thirty-six themes, each in Light and in Dark.
public enum YapKeyboardTheme {
    /// The top letter row of a QWERTY deck, and the numeral over each letter.
    public static let topRowNumerals: [String: String] = [
        "q": "1", "w": "2", "e": "3", "r": "4", "t": "5",
        "y": "6", "u": "7", "i": "8", "o": "9", "p": "0"
    ]

    /// `id` as it is drawn in Light or in Dark.
    public static func variant(_ id: YapKeyboardThemeID, isDark: Bool) -> YapKeyboardThemeVariant {
        isDark ? dark(id) : light(id)
    }

    /// `id` as the keyboard draws it now.
    public static func variant(
        _ id: YapKeyboardThemeID,
        appearance: YapKeyboardThemeAppearance,
        field: YapKeyboardAppearanceMode = .default,
        fallbackIsDark: Bool
    ) -> YapKeyboardThemeVariant {
        variant(id, isDark: appearance.isDark(field: field, fallbackIsDark: fallbackIsDark))
    }

    // MARK: Building

    private static func make(
        _ id: YapKeyboardThemeID,
        isDark: Bool,
        surface: YapKeycapSurfaceStyle,
        tray: UInt32?,
        trayInk: UInt32,
        alpha: YapKeycapFinish,
        modifier: YapKeycapFinish,
        action: YapKeycapFinish,
        space: YapKeycapFinish? = nil,
        delete: YapKeycapFinish? = nil,
        accentsPlainReturn: Bool = true,
        stroke: YapThemeColor? = nil,
        accent: UInt32? = nil,
        legendDesign: YapKeycapLegendDesign = .system,
        usesMediumLegends: Bool = false,
        cornerRadius: Double = 7,
        printsCapitals: Bool = false,
        hidesLetterLegends: Bool = false,
        hidesKeycaps: Bool = false,
        homingMarkShape: YapHomingMarkShape = .dash,
        homingKeys: [String] = [],
        functionLegendOpacity: Double = 1,
        increasedContrastDepth: Double = 0,
        showsTopRowNumerals: Bool = false,
        showsShiftLamp: Bool = false,
        keyFinishes: [YapFunctionKey: YapKeycapFinish] = [:],
        plate: YapThemeColor? = nil
    ) -> YapKeyboardThemeVariant {
        YapKeyboardThemeVariant(
            themeID: id,
            isDark: isDark,
            surface: surface,
            tray: tray.map { YapThemeColor($0) },
            trayInk: YapThemeColor(trayInk),
            alpha: alpha,
            modifier: modifier,
            action: action,
            space: space ?? alpha,
            delete: delete ?? modifier,
            activeModifier: activeModifier(alpha: alpha, modifier: modifier),
            accentsPlainReturn: accentsPlainReturn,
            stroke: stroke,
            accent: accent.map { YapThemeColor($0) } ?? action.fill,
            legendDesign: legendDesign,
            usesMediumLegends: usesMediumLegends,
            cornerRadius: cornerRadius,
            printsCapitals: printsCapitals,
            hidesLetterLegends: hidesLetterLegends,
            hidesKeycaps: hidesKeycaps,
            homingMarkShape: homingMarkShape,
            homingKeys: homingKeys,
            functionLegendOpacity: functionLegendOpacity,
            increasedContrastDepth: increasedContrastDepth,
            showsTopRowNumerals: showsTopRowNumerals,
            showsShiftLamp: showsShiftLamp,
            keyFinishes: keyFinishes,
            plate: plate
        )
    }

    /// Shift while it is on: the letter cap's two colors, whichever way round stands out
    /// more from Shift at rest. Where the modifiers are dark it is a letter cap; where
    /// they are the letters' own color it is the letter cap turned inside out.
    private static func activeModifier(alpha: YapKeycapFinish, modifier: YapKeycapFinish) -> YapKeycapFinish {
        let paper = alpha.fill.opacity(1)
        let ink = alpha.legend.opacity(1)
        let inkStandsOut = ink.contrast(against: modifier.fill) > paper.contrast(against: modifier.fill)
        return inkStandsOut
            ? YapKeycapFinish(fill: ink, pressedFill: ink, legend: paper)
            : YapKeycapFinish(fill: paper, pressedFill: paper, legend: ink)
    }

    private static func cap(_ fill: UInt32, _ legend: UInt32) -> YapKeycapFinish {
        YapKeycapFinish(fill, legend: legend)
    }

    private static func line(_ hex: UInt32, _ alpha: Double) -> YapThemeColor {
        YapThemeColor(hex, alpha: alpha)
    }

    // MARK: Light

    private static func light(_ id: YapKeyboardThemeID) -> YapKeyboardThemeVariant {
        switch id {
        case .systemGlass:
            // The deck resolves these itself, for the system it runs on. These are what a
            // swatch shows.
            return make(
                id, isDark: false, surface: .flatGlass, tray: nil, trayInk: 0x000000,
                alpha: cap(0xFFFFFF, 0x000000), modifier: cap(0xFFFFFF, 0x000000),
                action: cap(0x007AFF, 0xFFFFFF), accentsPlainReturn: false,
                // As the system's own keycap measures on iOS 27, and as the deck draws it.
                cornerRadius: 8.5
            )
        case .glassBlank:
            // As these keys come out over the glass. The deck lets the glass through them
            // (`YapKeyboardSurfacePalette.BlankGlassFill`), and more of it than System Glass.
            return make(
                id, isDark: false, surface: .flatGlass, tray: nil, trayInk: 0x000000,
                alpha: cap(0xF4F4F6, 0x000000), modifier: cap(0xF4F4F6, 0x000000),
                action: cap(0x007AFF, 0xFFFFFF), accentsPlainReturn: false, accent: 0xFF6B2C,
                cornerRadius: 8.5, hidesLetterLegends: true, homingMarkShape: .hairline,
                homingKeys: ["f", "j"], functionLegendOpacity: 0.82
            )
        case .phantomGlass:
            // A letter key has no cap: what it prints is read against the glass itself. Every
            // other key is Glass Blank's, to the number.
            return make(
                id, isDark: false, surface: .flatGlass, tray: nil, trayInk: 0x000000,
                alpha: YapKeycapFinish(fill: YapThemeColor(0xE2E3E8), pressedFill: YapThemeColor(0xFBFBFC), legend: .black),
                modifier: cap(0xF4F4F6, 0x000000), action: cap(0x007AFF, 0xFFFFFF), space: cap(0xF4F4F6, 0x000000),
                accentsPlainReturn: false, accent: 0xFF6B2C, cornerRadius: 8.5,
                hidesLetterLegends: true, hidesKeycaps: true, homingMarkShape: .dot,
                homingKeys: ["f", "j"], functionLegendOpacity: 0.82
            )
        case .porcelainSculpt:
            return make(
                id, isDark: false, surface: .sculptedBevel, tray: 0xDDE1E6, trayInk: 0x2E3238,
                alpha: cap(0xFAFBFC, 0x3A3D43), modifier: cap(0xF4F5F7, 0x4E535B),
                action: cap(0x1F82F2, 0xFFFFFF), cornerRadius: 8
            )
        case .bramsOrange:
            return make(
                id, isDark: false, surface: .pbtDish, tray: 0x161617, trayInk: 0xECEBE7,
                alpha: cap(0xEDECE8, 0x5C5C5E), modifier: cap(0x3A3A3D, 0xF2F1EE),
                action: cap(0xF0792B, 0x471B03),
                space: cap(0xF0792B, 0x471B03), delete: cap(0xF0792B, 0x471B03),
                accentsPlainReturn: false, accent: 0xF0792B, cornerRadius: 7.5,
                printsCapitals: true, showsTopRowNumerals: true, showsShiftLamp: true
            )
        case .blank:
            return make(
                id, isDark: false, surface: .pbtDish, tray: 0xD6D1C7, trayInk: 0x4F4A41,
                alpha: cap(0xEFEBE2, 0x5A554B), modifier: cap(0xE3DED3, 0x5A554B),
                action: cap(0x6B665B, 0xF4F1EA), accentsPlainReturn: false, cornerRadius: 7.5,
                // Quiet, and still read: 3.7 to 1 on the cap as it is drawn. At 0.35 it
                // was 1.65.
                hidesLetterLegends: true, homingKeys: ["f", "j"], functionLegendOpacity: 0.8
            )
        case .atelierBraun:
            return make(
                id, isDark: false, surface: .sculptedBevel, tray: 0xCEC8BC, trayInk: 0x2B2A27,
                alpha: cap(0xEEE9DE, 0x2B2A27), modifier: cap(0x6A665E, 0xF6F2E8),
                action: cap(0xE8651A, 0x2A1203), usesMediumLegends: true, cornerRadius: 6.5,
                printsCapitals: true
            )
        case .hhkbClassic:
            return make(
                id, isDark: false, surface: .pbtDish, tray: 0xCBC8C0, trayInk: 0x3B3A37,
                alpha: cap(0xEBE7DC, 0x3B3A37), modifier: cap(0xA9ABA9, 0x2A2B2C),
                action: cap(0x5C5F60, 0xF2F1EC), accentsPlainReturn: false, cornerRadius: 6.5,
                printsCapitals: true
            )
        case .leicaNoctilux:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xC8CBCF, trayInk: 0x17181A,
                alpha: cap(0xEAECEF, 0x17181A), modifier: cap(0xD6D9DD, 0x17181A),
                action: cap(0xE2001A, 0xFFFFFF), stroke: line(0x8E939A, 0.75), cornerRadius: 6
            )
        case .editorialPaper:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xF1ECE2, trayInk: 0x2A2622,
                alpha: cap(0xFBF8F1, 0x2A2622), modifier: cap(0xECE6DA, 0x2A2622),
                action: cap(0xFF6B2C, 0x2A1608), stroke: line(0x2A2622, 0.24), accent: 0xFF6B2C
            )
        case .matchaBotanical:
            return make(
                id, isDark: false, surface: .sculptedBevel, tray: 0xD3D9C9, trayInk: 0x2F4A3A,
                alpha: cap(0xF4F0E3, 0x2F4A3A), modifier: cap(0xB9C7A9, 0x25402F),
                action: cap(0x4F7050, 0xF8F5EA)
            )
        case .nordicSlate:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xD3DAE2, trayInk: 0x1F3044,
                alpha: cap(0xF5F8FB, 0x1F3044), modifier: cap(0xC3D0DD, 0x1F3044),
                action: cap(0x3F6688, 0xFFFFFF), stroke: line(0x1F3044, 0.16)
            )
        case .kyotoClay:
            return make(
                id, isDark: false, surface: .sculptedBevel, tray: 0xD7CAB8, trayInk: 0x4A3A2E,
                alpha: cap(0xEFE6D8, 0x4A3A2E), modifier: cap(0xCDBBA3, 0x43342A),
                action: cap(0xB5532F, 0xFFF4E8), cornerRadius: 8
            )
        case .draftsmanMono:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xDFE3E6, trayInk: 0x1B4AA8,
                alpha: cap(0xF4F5F1, 0x1B4AA8), modifier: cap(0xE6EAEE, 0x1B4AA8),
                action: cap(0x1B4AA8, 0xF4F5F1), stroke: line(0x1B4AA8, 0.46),
                legendDesign: .monospaced, cornerRadius: 4
            )
        case .graphiteBrass:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xD8CFBF, trayInk: 0x5A431D,
                alpha: cap(0xF1EADC, 0x6B5126), modifier: cap(0xBFA777, 0x3B2B10),
                action: cap(0x8A6B34, 0xFBF5E8), stroke: line(0x8A6B34, 0.42)
            )
        case .swissGrid:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xF1F1F1, trayInk: 0x0A0A0A,
                alpha: cap(0xFFFFFF, 0x0A0A0A), modifier: cap(0x0A0A0A, 0xFFFFFF),
                action: cap(0xE63312, 0xFFFFFF), stroke: line(0x0A0A0A, 1),
                usesMediumLegends: true, cornerRadius: 3
            )
        case .fieldSynth:
            return make(
                id, isDark: false, surface: .machinedMetal, tray: 0xC9CCCF, trayInk: 0x1C1F22,
                alpha: cap(0xF2F3F3, 0x23262A), modifier: cap(0xDCDFE1, 0x23262A),
                action: cap(0xF05A28, 0x2A0E03),
                accent: 0x1F6FD0, cornerRadius: 5,
                keyFinishes: [
                    .shift: cap(0x3D8FE6, 0x051B36), .mode: cap(0xC8A23A, 0x2A1F04),
                    .globe: cap(0x8E9499, 0x111316)
                ]
            )
        case .drumMachine:
            return make(
                id, isDark: false, surface: .pbtDish, tray: 0xBDB7A8, trayInk: 0x25241F,
                alpha: cap(0x3B3B37, 0xF3EBD6), modifier: cap(0x262623, 0xE9A23B),
                action: cap(0xF1ECDD, 0x2A2A26), delete: cap(0xD0382A, 0xFFFFFF),
                accent: 0xEE8322, legendDesign: .condensed, cornerRadius: 4, printsCapitals: true,
                showsShiftLamp: true,
                keyFinishes: [
                    .shift: cap(0xD0382A, 0xFFFFFF), .mode: cap(0xEE8322, 0x2A1300),
                    .globe: cap(0xF2C736, 0x2B2000), .mic: cap(0xF2C736, 0x2B2000)
                ]
            )
        case .cassetteBlue:
            return make(
                id, isDark: false, surface: .machinedMetal, tray: 0x2B4C8C, trayInk: 0xEEF1F5,
                alpha: cap(0xD3D7DC, 0x1B2433), modifier: cap(0xAEB4BC, 0x141B27),
                action: cap(0xF26A1B, 0x2A0F00),
                accent: 0x2B4C8C, usesMediumLegends: true, cornerRadius: 5, printsCapitals: true
            )
        case .instantFilm:
            return make(
                id, isDark: false, surface: .sculptedBevel, tray: 0xC9CBCD, trayInk: 0x1C1C1D,
                alpha: cap(0xC69A6E, 0x2A1A0C), modifier: cap(0x232323, 0xEDEDED),
                action: cap(0xD6281E, 0xFFFFFF),
                accent: 0x8A1A12, cornerRadius: 7
            )
        case .yellowBox:
            return make(
                id, isDark: false, surface: .lacquerGloss, tray: 0xC9C7C1, trayInk: 0x1C1A14,
                alpha: cap(0xF7B500, 0x1A1400), modifier: cap(0x1E1E20, 0xFFC629),
                action: cap(0xD4242B, 0xFFFFFF),
                accent: 0xB3151C, usesMediumLegends: true, cornerRadius: 7, printsCapitals: true
            )
        case .pocketConsole:
            return make(
                id, isDark: false, surface: .sculptedBevel, tray: 0xC6C4BC, trayInk: 0x2B2F86,
                alpha: cap(0xDCDAD2, 0x2B2F86), modifier: cap(0x55565C, 0xE9E8E2),
                action: cap(0x9B1B5A, 0xFFFFFF), delete: cap(0x9B1B5A, 0xFFFFFF),
                accent: 0x306230, legendDesign: .rounded, usesMediumLegends: true, cornerRadius: 10,
                printsCapitals: true
            )
        case .amberCRT:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xD4CFC2, trayInk: 0x2B261C,
                alpha: cap(0x2A1D08, 0xFFB000), modifier: cap(0x1C1305, 0xE09A00),
                action: cap(0xFFB000, 0x1F1400),
                stroke: line(0xFFB000, 0.45), legendDesign: .monospaced, cornerRadius: 3, printsCapitals: true
            )
        case .ePaper:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xDEDDD6, trayInk: 0x262626,
                alpha: cap(0xE6E5DF, 0x1F1F1F), modifier: cap(0xCFCEC8, 0x1A1A1A),
                action: cap(0x2B2B2B, 0xEDECE7),
                stroke: line(0x262626, 0.22), legendDesign: .serif, cornerRadius: 6
            )
        case .valentine:
            return make(
                id, isDark: false, surface: .lacquerGloss, tray: 0xAA1520, trayInk: 0xFBF3EC,
                alpha: cap(0x26262A, 0xF4F2EC), modifier: cap(0x18181B, 0xD9D7D1),
                action: cap(0xF57C1F, 0x2A1000),
                legendDesign: .typewriter, cornerRadius: 9, printsCapitals: true
            )
        case .seafoam:
            return make(
                id, isDark: false, surface: .pbtDish, tray: 0x9CCDBD, trayInk: 0x12392F,
                alpha: cap(0xDDEEE4, 0x1D4A3E), modifier: cap(0x6FA896, 0x0B2A22),
                action: cap(0xE5594B, 0x3A0B05),
                accent: 0xD94A3C, legendDesign: .rounded, cornerRadius: 8
            )
        case .titanium:
            return make(
                id, isDark: false, surface: .machinedMetal, tray: 0xA9A69E, trayInk: 0x151514,
                alpha: cap(0xCFCCC4, 0x1A1A19), modifier: cap(0x8D8A83, 0x0D0D0C),
                action: cap(0x5746D6, 0xFFFFFF),
                legendDesign: .condensed, cornerRadius: 4, printsCapitals: true
            )
        case .espressoLeather:
            return make(
                id, isDark: false, surface: .sculptedBevel, tray: 0xD8B48C, trayInk: 0x2E1B0E,
                alpha: cap(0x5A3A24, 0xF3E4CC), modifier: cap(0x3E2717, 0xEBD9BE),
                action: cap(0xD9A066, 0x2A1408),
                legendDesign: .serif, cornerRadius: 8
            )
        case .risoPrint:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xEFE8D9, trayInk: 0x24348F,
                alpha: cap(0xFAF6EC, 0x24348F), modifier: cap(0xFFC2DE, 0x24348F),
                action: cap(0xFF48B0, 0x1A1F5C),
                stroke: line(0x24348F, 0.55), accent: 0x0078BF, usesMediumLegends: true, cornerRadius: 3,
                plate: line(0x0078BF, 0.90)
            )
        case .urushi:
            return make(
                id, isDark: false, surface: .lacquerGloss, tray: 0xE6D8BC, trayInk: 0x2A1A10,
                alpha: cap(0xA8231A, 0xF8E3A8), modifier: cap(0x1E191A, 0xE6C877),
                action: cap(0xD8B25C, 0x1F1508),
                legendDesign: .serif, cornerRadius: 8
            )
        case .chalkboard:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xD9C49F, trayInk: 0x2A1D0C,
                alpha: cap(0x2F5B48, 0xF4F3EA), modifier: cap(0x244636, 0xF0EEDF),
                action: cap(0xF2DC7A, 0x1E2A1E), delete: cap(0xF3A9B8, 0x2A1016),
                stroke: line(0xF4F3EA, 0.50), legendDesign: .rounded, cornerRadius: 5
            )
        case .bauhaus:
            return make(
                id, isDark: false, surface: .hairline, tray: 0xDDD7C8, trayInk: 0x141414,
                alpha: cap(0xF5F1E6, 0x141414), modifier: cap(0x161616, 0xF5F1E6),
                action: cap(0xD22B20, 0xFFFFFF), space: cap(0xF2C100, 0x141414), delete: cap(0x1F4FA3, 0xFFFFFF),
                stroke: line(0x141414, 1), accent: 0x1F4FA3, usesMediumLegends: true, cornerRadius: 12
            )
        case .smokedSapphire:
            return make(
                id, isDark: false, surface: .glassPane, tray: 0xB4C1DC, trayInk: 0x0F2452,
                alpha: cap(0xDCE5F6, 0x10295F), modifier: cap(0xA7B8DC, 0x0F2452),
                action: cap(0x1F4FD8, 0xFFFFFF),
                stroke: line(0xFFFFFF, 0.70), cornerRadius: 8.5
            )
        case .glacier:
            return make(
                id, isDark: false, surface: .glassPane, tray: 0xD9EEF4, trayInk: 0x0E3A4A,
                alpha: cap(0xF4FCFE, 0x0E3A4A), modifier: cap(0xC6E6EF, 0x0E3A4A),
                action: cap(0x18A5C9, 0x021F29),
                stroke: line(0xFFFFFF, 0.85), accent: 0x0E86A8, cornerRadius: 10
            )
        case .atomicViolet:
            return make(
                id, isDark: false, surface: .glassPane, tray: 0xD9CDF2, trayInk: 0x2C1466,
                alpha: cap(0xEEE7FB, 0x341A78), modifier: cap(0xC9B6F0, 0x2A1263),
                action: cap(0x7B3FE4, 0xFFFFFF),
                stroke: line(0xFFFFFF, 0.70), accent: 0x6A2FD0, legendDesign: .rounded,
                usesMediumLegends: true, cornerRadius: 9
            )
        case .apothecary:
            return make(
                id, isDark: false, surface: .glassPane, tray: 0xE9DFC9, trayInk: 0x2E1D0C,
                alpha: cap(0xD08A3A, 0x2A1505), modifier: cap(0xF3EAD6, 0x1F1A14),
                action: cap(0x231C16, 0xF0E4CB),
                stroke: line(0xFFF3DC, 0.60), accent: 0x4A2505, legendDesign: .serif, cornerRadius: 6,
                printsCapitals: true
            )
        }
    }

    // MARK: Dark

    private static func dark(_ id: YapKeyboardThemeID) -> YapKeyboardThemeVariant {
        switch id {
        case .systemGlass:
            return make(
                id, isDark: true, surface: .flatGlass, tray: nil, trayInk: 0xFFFFFF,
                alpha: cap(0x444444, 0xFFFFFF), modifier: cap(0x444444, 0xFFFFFF),
                action: cap(0x0A84FF, 0xFFFFFF), accentsPlainReturn: false,
                cornerRadius: 8.5
            )
        case .glassBlank:
            return make(
                id, isDark: true, surface: .flatGlass, tray: nil, trayInk: 0xFFFFFF,
                alpha: cap(0x3B3B3B, 0xFFFFFF), modifier: cap(0x3B3B3B, 0xFFFFFF),
                action: cap(0x0A84FF, 0xFFFFFF), accentsPlainReturn: false, accent: 0xFF6B2C,
                cornerRadius: 8.5, hidesLetterLegends: true, homingMarkShape: .hairline,
                homingKeys: ["f", "j"], functionLegendOpacity: 0.82
            )
        case .phantomGlass:
            return make(
                id, isDark: true, surface: .flatGlass, tray: nil, trayInk: 0xFFFFFF,
                alpha: YapKeycapFinish(fill: YapThemeColor(0x202020), pressedFill: YapThemeColor(0x595959), legend: .white),
                modifier: cap(0x3B3B3B, 0xFFFFFF), action: cap(0x0A84FF, 0xFFFFFF), space: cap(0x3B3B3B, 0xFFFFFF),
                accentsPlainReturn: false, accent: 0xFF6B2C, cornerRadius: 8.5,
                hidesLetterLegends: true, hidesKeycaps: true, homingMarkShape: .dot,
                homingKeys: ["f", "j"], functionLegendOpacity: 0.82
            )
        case .porcelainSculpt:
            return make(
                id, isDark: true, surface: .sculptedBevel, tray: 0x111316, trayInk: 0xE8EBF0,
                alpha: cap(0x2B2E34, 0xE8EBF0), modifier: cap(0x22252A, 0xC5CAD3),
                action: cap(0x2A6FE8, 0xFFFFFF), cornerRadius: 8
            )
        case .bramsOrange:
            return make(
                id, isDark: true, surface: .pbtDish, tray: 0x070708, trayInk: 0xE6E4DF,
                alpha: cap(0x3C3D41, 0xE6E4DF), modifier: cap(0x1D1E20, 0xCFCFCF),
                action: cap(0xD9591C, 0x2B0E00),
                space: cap(0xD9591C, 0x2B0E00), delete: cap(0xD9591C, 0x2B0E00),
                accentsPlainReturn: false, accent: 0xD9591C, cornerRadius: 7.5,
                printsCapitals: true, showsTopRowNumerals: true, showsShiftLamp: true
            )
        case .blank:
            return make(
                id, isDark: true, surface: .pbtDish, tray: 0x0A0A0B, trayInk: 0xB9B6AE,
                alpha: cap(0x242426, 0xB9B6AE), modifier: cap(0x1B1B1D, 0xB9B6AE),
                action: cap(0xB9B6AE, 0x1A1A1C), accentsPlainReturn: false, cornerRadius: 7.5,
                // The same whisper on obsidian, where less of the ink goes further. The top
                // of a dark cap is drawn lighter than its fill, so 0.56 came out at 3.3 on
                // F and J; 0.62 is 3.7 there and 4.0 on the function keys. White on that
                // top is 14.7, so with Increase Contrast the caps go a fifth darker: 16.
                hidesLetterLegends: true, homingKeys: ["f", "j"], functionLegendOpacity: 0.62,
                increasedContrastDepth: 0.2
            )
        case .atelierBraun:
            return make(
                id, isDark: true, surface: .sculptedBevel, tray: 0x141312, trayInk: 0xEDE8DD,
                alpha: cap(0x2F2D2A, 0xEDE8DD), modifier: cap(0x47443F, 0xEDE8DD),
                action: cap(0xE8651A, 0x1F0D02), usesMediumLegends: true, cornerRadius: 6.5,
                printsCapitals: true
            )
        case .hhkbClassic:
            return make(
                id, isDark: true, surface: .pbtDish, tray: 0x0E0F11, trayInk: 0xB8B8B4,
                alpha: cap(0x303134, 0xC2C2BE), modifier: cap(0x1F2226, 0xA9ADB3),
                action: cap(0x4A5058, 0xEDEDED), accentsPlainReturn: false, cornerRadius: 6.5,
                printsCapitals: true
            )
        case .leicaNoctilux:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x0A0A0B, trayInk: 0xF0F0F0,
                alpha: cap(0x1D1E20, 0xF0F0F0), modifier: cap(0x141516, 0xD0D0D0),
                action: cap(0xE2001A, 0xFFFFFF), stroke: line(0x4A4C50, 0.9), cornerRadius: 6
            )
        case .editorialPaper:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x161412, trayInk: 0xEFE9DD,
                alpha: cap(0x27241F, 0xEFE9DD), modifier: cap(0x1D1B18, 0xD9D2C5),
                action: cap(0xFF6B2C, 0x1F0F04), stroke: line(0xEFE9DD, 0.2), accent: 0xFF6B2C
            )
        case .matchaBotanical:
            return make(
                id, isDark: true, surface: .sculptedBevel, tray: 0x111916, trayInk: 0xEFE8D6,
                alpha: cap(0x26342F, 0xEFE8D6), modifier: cap(0x35493C, 0xEFE8D6),
                action: cap(0xA9C08F, 0x17241C)
            )
        case .nordicSlate:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x0D131A, trayInk: 0xEAF2F8,
                alpha: cap(0x2A3643, 0xEAF2F8), modifier: cap(0x1B2530, 0xC9D6E2),
                action: cap(0x8FB4D6, 0x0E1A26), stroke: line(0xEAF2F8, 0.13)
            )
        case .kyotoClay:
            return make(
                id, isDark: true, surface: .sculptedBevel, tray: 0x16110E, trayInk: 0xEBDFCF,
                alpha: cap(0x332923, 0xEBDFCF), modifier: cap(0x46372D, 0xEBDFCF),
                action: cap(0xC8623A, 0x1E0D05), cornerRadius: 8
            )
        case .draftsmanMono:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x11161B, trayInk: 0xF0DFB8,
                alpha: cap(0x1E262E, 0xF0DFB8), modifier: cap(0x161F26, 0xD9C79E),
                action: cap(0xE9B45A, 0x1A1408), stroke: line(0xF0DFB8, 0.32),
                legendDesign: .monospaced, cornerRadius: 4
            )
        case .graphiteBrass:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x0C0C0D, trayInk: 0xD8BE8A,
                alpha: cap(0x222325, 0xD8BE8A), modifier: cap(0x18181A, 0xC4A66B),
                action: cap(0xC9A35E, 0x17130A), stroke: line(0xC4A66B, 0.4)
            )
        case .swissGrid:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x000000, trayInk: 0xFFFFFF,
                alpha: cap(0x141414, 0xFFFFFF), modifier: cap(0x2C2C2C, 0xFFFFFF),
                action: cap(0xE63312, 0xFFFFFF), stroke: line(0xFFFFFF, 0.55),
                usesMediumLegends: true, cornerRadius: 3
            )
        case .fieldSynth:
            return make(
                id, isDark: true, surface: .machinedMetal, tray: 0x0B0C0D, trayInk: 0xE4E7E9,
                alpha: cap(0x26282B, 0xE9EBEC), modifier: cap(0x191B1D, 0xC9CDD0),
                action: cap(0xF05A28, 0x2A0E03),
                accent: 0x4C9BF0, cornerRadius: 5,
                keyFinishes: [
                    .shift: cap(0x3586DE, 0x04162D), .mode: cap(0xC29B35, 0x241A03),
                    .globe: cap(0x7E848A, 0x0D0F11)
                ]
            )
        case .drumMachine:
            return make(
                id, isDark: true, surface: .pbtDish, tray: 0x0B0B0A, trayInk: 0xEADFC4,
                alpha: cap(0x242521, 0xEDE4CE), modifier: cap(0x161614, 0xDF9A38),
                action: cap(0xE6E0D0, 0x22221F), delete: cap(0xC93527, 0xFFFFFF),
                accent: 0xEE8322, legendDesign: .condensed, cornerRadius: 4, printsCapitals: true,
                showsShiftLamp: true,
                keyFinishes: [
                    .shift: cap(0xC93527, 0xFFFFFF), .mode: cap(0xE67D1F, 0x2A1300),
                    .globe: cap(0xEBC033, 0x2B2000), .mic: cap(0xEBC033, 0x2B2000)
                ]
            )
        case .cassetteBlue:
            return make(
                id, isDark: true, surface: .machinedMetal, tray: 0x070C18, trayInk: 0xDCE3EE,
                alpha: cap(0x1F2A40, 0xE3E8F0), modifier: cap(0x141C2C, 0xB9C3D3),
                action: cap(0xF26A1B, 0x260D00),
                usesMediumLegends: true, cornerRadius: 5, printsCapitals: true
            )
        case .instantFilm:
            return make(
                id, isDark: true, surface: .sculptedBevel, tray: 0x0B0B0C, trayInk: 0xE9E4DC,
                alpha: cap(0x3A2A1E, 0xEBD9C2), modifier: cap(0xA6AAB0, 0x151617),
                action: cap(0xD6281E, 0xFFFFFF),
                accent: 0xF0503F, cornerRadius: 7
            )
        case .yellowBox:
            return make(
                id, isDark: true, surface: .lacquerGloss, tray: 0x0A0903, trayInk: 0xFFC629,
                alpha: cap(0x25231C, 0xFFC629), modifier: cap(0x171611, 0xE0AC1F),
                action: cap(0xE0343A, 0xFFFFFF),
                accent: 0xFFC629, usesMediumLegends: true, cornerRadius: 7, printsCapitals: true
            )
        case .pocketConsole:
            return make(
                id, isDark: true, surface: .sculptedBevel, tray: 0x0B0E08, trayInk: 0x9BBC0F,
                alpha: cap(0x1C2414, 0x9BBC0F), modifier: cap(0x121709, 0x8BAC0F),
                action: cap(0xB32468, 0xFFFFFF), delete: cap(0xB32468, 0xFFFFFF),
                accent: 0x9BBC0F, legendDesign: .rounded, usesMediumLegends: true, cornerRadius: 10,
                printsCapitals: true
            )
        case .amberCRT:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x070502, trayInk: 0xFFB000,
                alpha: cap(0x1A1206, 0xFFBE2E), modifier: cap(0x100B03, 0xD99A1A),
                action: cap(0xFFB000, 0x1F1400),
                stroke: line(0xFFB000, 0.32), legendDesign: .monospaced, cornerRadius: 3, printsCapitals: true
            )
        case .ePaper:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x0E0E0E, trayInk: 0xD9D8D2,
                alpha: cap(0x1B1B1B, 0xDAD9D3), modifier: cap(0x2A2A2A, 0xDAD9D3),
                action: cap(0xDAD9D3, 0x161616),
                stroke: line(0xD9D8D2, 0.18), legendDesign: .serif, cornerRadius: 6
            )
        case .valentine:
            return make(
                id, isDark: true, surface: .lacquerGloss, tray: 0x1C0407, trayInk: 0xF0E3DC,
                alpha: cap(0x1A1A1D, 0xE6E3DC), modifier: cap(0x9A121C, 0xFFF1EA),
                action: cap(0xE8741A, 0x241000),
                legendDesign: .typewriter, cornerRadius: 9, printsCapitals: true
            )
        case .seafoam:
            return make(
                id, isDark: true, surface: .pbtDish, tray: 0x08130F, trayInk: 0xCFEBDD,
                alpha: cap(0x1D3A32, 0xD5F0E2), modifier: cap(0x12261F, 0xA9D3C2),
                action: cap(0xEE6A5C, 0x2B0703),
                legendDesign: .rounded, cornerRadius: 8
            )
        case .titanium:
            return make(
                id, isDark: true, surface: .machinedMetal, tray: 0x0D0D0C, trayInk: 0xDDDAD2,
                alpha: cap(0x2E2D2A, 0xE2DFD7), modifier: cap(0x1E1D1B, 0xBDBAB2),
                action: cap(0x8E7BFF, 0x0B0633),
                legendDesign: .condensed, cornerRadius: 4, printsCapitals: true
            )
        case .espressoLeather:
            return make(
                id, isDark: true, surface: .sculptedBevel, tray: 0x0F0A07, trayInk: 0xE9D8BD,
                alpha: cap(0x2E1F15, 0xEAD9BF), modifier: cap(0x1F150E, 0xCDBCA2),
                action: cap(0xD9B98A, 0x2A1A0C),
                legendDesign: .serif, cornerRadius: 8
            )
        case .risoPrint:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x0C0B1C, trayInk: 0xFF8ACB,
                alpha: cap(0x1D1B3A, 0xFF9AD2), modifier: cap(0x14132B, 0x8FB8FF),
                action: cap(0xFF48B0, 0x1A1F5C),
                stroke: line(0xFF8ACB, 0.40), accent: 0x4FA8FF, usesMediumLegends: true, cornerRadius: 3,
                plate: line(0xFF48B0, 0.85)
            )
        case .urushi:
            return make(
                id, isDark: true, surface: .lacquerGloss, tray: 0x070506, trayInk: 0xE3CB8E,
                alpha: cap(0x1D1718, 0xE9CF8C), modifier: cap(0x7A1710, 0xF3D991),
                action: cap(0xD8B25C, 0x1F1508),
                accent: 0xE0452F, legendDesign: .serif, cornerRadius: 8
            )
        case .chalkboard:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x0A0D0C, trayInk: 0xE9EAE2,
                alpha: cap(0x202725, 0xECEDE5), modifier: cap(0x161B1A, 0xC9CBC2),
                action: cap(0xF2DC7A, 0x1E1E12), delete: cap(0xF3A9B8, 0x2A1016),
                stroke: line(0xECEDE5, 0.28), accent: 0x9CCBEF, legendDesign: .rounded, cornerRadius: 5
            )
        case .bauhaus:
            return make(
                id, isDark: true, surface: .hairline, tray: 0x0A0A0A, trayInk: 0xF2EEE3,
                alpha: cap(0x1F1F1F, 0xF2EEE3), modifier: cap(0x333333, 0xF2EEE3),
                action: cap(0xDA3A2E, 0xFFFFFF), space: cap(0xF2C100, 0x141414), delete: cap(0x2C62C4, 0xFFFFFF),
                stroke: line(0xF2EEE3, 0.50), accent: 0xF2C100, usesMediumLegends: true, cornerRadius: 12
            )
        case .smokedSapphire:
            return make(
                id, isDark: true, surface: .glassPane, tray: 0x050A1C, trayInk: 0xDCE6FF,
                alpha: cap(0x162A5E, 0xE4ECFF), modifier: cap(0x0E1C42, 0xB9C9F2),
                action: cap(0x4D7CFF, 0x040E2E),
                stroke: line(0x8FB0FF, 0.30), accent: 0x6E96FF, cornerRadius: 8.5
            )
        case .glacier:
            return make(
                id, isDark: true, surface: .glassPane, tray: 0x061014, trayInk: 0xD9F3FA,
                alpha: cap(0x14323B, 0xE3F8FD), modifier: cap(0x0D2229, 0xBFE3EC),
                action: cap(0x5CD3EE, 0x032530),
                stroke: line(0xBFEFFF, 0.26), cornerRadius: 10
            )
        case .atomicViolet:
            return make(
                id, isDark: true, surface: .glassPane, tray: 0x0D0720, trayInk: 0xE4D9FF,
                alpha: cap(0x2A1A57, 0xEADFFF), modifier: cap(0x1B103B, 0xC9B8F2),
                action: cap(0xB18CFF, 0x1A0B45),
                stroke: line(0xC9A8FF, 0.30), legendDesign: .rounded, usesMediumLegends: true, cornerRadius: 9
            )
        case .apothecary:
            return make(
                id, isDark: true, surface: .glassPane, tray: 0x0C0703, trayInk: 0xF0E0C0,
                alpha: cap(0x4A2A0E, 0xFFE2AE), modifier: cap(0x24170B, 0xE6CFA4),
                action: cap(0xF0E4CB, 0x231C16),
                stroke: line(0xFFC978, 0.26), accent: 0xFFB347, legendDesign: .serif, cornerRadius: 6,
                printsCapitals: true
            )
        }
    }
}
