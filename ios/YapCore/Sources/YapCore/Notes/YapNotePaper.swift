import Foundation

/// A colour as numbers, 0 to 1 in sRGB. YapCore draws nothing.
public struct YapNoteColor: Equatable, Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255
        )
    }

    /// How light it is to the eye, 0 to 1.
    public var luminance: Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast, 1 to 21.
    public func contrast(with other: YapNoteColor) -> Double {
        let one = luminance + 0.05, two = other.luminance + 0.05
        return max(one, two) / min(one, two)
    }

    /// This colour laid over `sheet`.
    public func over(_ sheet: YapNoteColor, opacity: Double) -> YapNoteColor {
        func mix(_ top: Double, _ bottom: Double) -> Double { top * opacity + bottom * (1 - opacity) }
        return YapNoteColor(red: mix(red, sheet.red), green: mix(green, sheet.green), blue: mix(blue, sheet.blue))
    }

    /// What reads best on it, of black and white.
    public var ink: YapNoteColor {
        let black = YapNoteColor(hex: 0x121212), white = YapNoteColor(hex: 0xFFFFFF)
        return contrast(with: black) >= contrast(with: white) ? black : white
    }
}

/// What a note is written on.
public struct YapNotePaper: Equatable, Sendable {
    /// How much of the accent is in the highlighter.
    public static let highlightOpacity = 0.34

    public var name: String
    public var sheet: YapNoteColor
    public var text: YapNoteColor
    /// List marks, ticked boxes and the tool that is on.
    public var accent: YapNoteColor
    /// The colour to pick it by.
    public var swatch: YapNoteColor

    /// The highlighter, as it looks on the sheet.
    public var highlight: YapNoteColor { accent.over(sheet, opacity: Self.highlightOpacity) }

    /// Papers that follow the theme.
    public static let themeCount = 4
    public static let count = themeCount + tints.count

    /// Paper number `index`: the first few follow the theme, the rest are always themselves.
    /// Any number is a paper, and goes round.
    public static func paper(_ index: Int, isDark: Bool, theme: YapNoteTheme = .yap) -> YapNotePaper {
        let place = ((index % count) + count) % count
        guard place >= themeCount else { return (isDark ? theme.dark : theme.light)[place] }
        return (isDark ? darkTints : lightTints)[place - themeCount]
    }

    /// Which paper is under a finger at `x` on a row of all of them, `width` across. Past either
    /// end it is the one at that end.
    public static func index(atX x: Double, width: Double) -> Int {
        guard width > 0, x.isFinite else { return 0 }
        return Int(min(max(x / width * Double(count), 0), Double(count - 1)))
    }

    // MARK: - The Fixed Ones

    /// Red, round by way of green and blue, to pink.
    private static let tints: [(name: String, tint: YapNoteTint)] = [
        ("Red", .init(hue: 20, chroma: 0.19)), ("Orange", .init(hue: 48, chroma: 0.17)),
        ("Gold", .init(hue: 88, chroma: 0.17)), ("Green", .init(hue: 142, chroma: 0.19)),
        ("Mint", .init(hue: 172, chroma: 0.14)), ("Lagoon", .init(hue: 208, chroma: 0.13)),
        ("Sky", .init(hue: 245, chroma: 0.16)), ("Blue", .init(hue: 266, chroma: 0.21)),
        ("Violet", .init(hue: 298, chroma: 0.21)), ("Magenta", .init(hue: 328, chroma: 0.22)),
        ("Pink", .init(hue: 357, chroma: 0.21)),
    ]

    private static let darkTints = tints.map { $0.tint.darkPaper($0.name) }
    private static let lightTints = tints.map { $0.tint.lightPaper($0.name) }
}

/// The four papers that go with a theme, by day and in the dark.
public struct YapNoteTheme: Equatable, Sendable {
    public var light: [YapNotePaper]
    public var dark: [YapNotePaper]

    /// - Parameters:
    ///   - light: the plain paper by day. The other three come from `tints`.
    ///   - dark: the plain paper in the dark.
    ///   - tints: the theme's own colour, its third and its second, with what to call them.
    public init(light: YapNotePaper, dark: YapNotePaper, tints: [(name: String, tint: YapNoteTint)]) {
        precondition(tints.count == YapNotePaper.themeCount - 1)
        self.light = [light] + tints.map { $0.tint.themePaper($0.name, isDark: false) }
        self.dark = [dark] + tints.map { $0.tint.themePaper($0.name, isDark: true) }
    }

    /// Yap's own: its card, the caret orange, ochre, and the warm grey of its paper.
    public static let yap = YapNoteTheme(
        light: YapNotePaper(
            name: "Plain", sheet: .init(hex: 0xFEFEFE), text: .init(hex: 0x121212), accent: .init(hex: 0xB23A0C),
            swatch: .init(hex: 0xFEFEFE)
        ),
        dark: YapNotePaper(
            name: "Plain", sheet: .init(hex: 0x1D1D1F), text: .init(hex: 0xF5F5F5), accent: .init(hex: 0xFF5A1F),
            swatch: .init(hex: 0xFF5A1F)
        ),
        tints: [
            ("Caret Orange", .init(hue: 40, chroma: 0.17)), ("Ochre", .init(hue: 80, chroma: 0.11)),
            ("Stone", .init(hue: 85, chroma: 0.03)),
        ]
    )
}

/// A colour by its hue (degrees in OKLCH) and strength. How light it is depends on where it is
/// used.
public struct YapNoteTint: Equatable, Sendable {
    public var hue: Double
    public var chroma: Double

    public init(hue: Double, chroma: Double) {
        self.hue = hue
        self.chroma = chroma
    }

    /// Quieter than the fixed ones: it sits beside the rest of the theme.
    func themePaper(_ name: String, isDark: Bool) -> YapNotePaper {
        let accent = Self.oklch(isDark ? 0.77 : 0.48, chroma, hue)
        let sheet = isDark ? Self.oklch(0.34, chroma * 0.55, hue) : Self.oklch(0.91, chroma * 0.35, hue)
        return YapNotePaper(
            name: name, sheet: sheet,
            text: isDark ? Self.oklch(0.95, chroma * 0.2, hue) : Self.oklch(0.25, chroma * 0.5, hue),
            accent: accent, swatch: isDark ? accent : Self.oklch(0.83, chroma * 0.7, hue)
        )
    }

    func darkPaper(_ name: String) -> YapNotePaper {
        let bright = Self.oklch(vivid, chroma, hue)
        return YapNotePaper(
            name: name, sheet: deep, text: Self.oklch(0.97, chroma * 0.2, hue), accent: bright, swatch: bright
        )
    }

    func lightPaper(_ name: String) -> YapNotePaper {
        YapNotePaper(
            name: name, sheet: Self.oklch(0.86, chroma * 0.8, hue), text: Self.oklch(0.24, chroma * 0.4, hue),
            accent: Self.oklch(0.47, chroma, hue), swatch: Self.oklch(0.77, chroma, hue)
        )
    }

    /// How light it is at its most vivid on a dark screen. Every hue has its own: yellow has to
    /// be bright, while a red that bright is only salmon.
    var vivid: Double {
        var best = (light: 0.68, score: -Double.infinity)
        for step in stride(from: 68, through: 88, by: 2) {
            let light = Double(step) / 100
            // Between equals, the lighter one is easier to read.
            let score = Self.fitted(light, chroma, hue) + light * 0.02
            if score > best.score { best = (light, score) }
        }
        return best.light
    }

    /// The colour in its deep form, for large areas with light text. Orange and yellow only get
    /// muddy when they are darkened, so they go by way of burnt gold, and lime by way of green.
    var deep: YapNoteColor {
        switch hue {
        case 40...112: return Self.oklch(0.52, chroma, 50 + (hue - 50) * 0.35)
        case 112...138: return Self.oklch(0.47, chroma, 142)
        default: return Self.oklch(0.44, chroma * 0.9, hue)
        }
    }

    // MARK: - OKLCH

    /// OKLCH to sRGB, easing off the strength until the colour fits the screen.
    static func oklch(_ light: Double, _ chroma: Double, _ hue: Double) -> YapNoteColor {
        func gamma(_ value: Double) -> Double {
            let value = min(max(value, 0), 1)
            return min(max(value <= 0.0031308 ? 12.92 * value : 1.055 * pow(value, 1 / 2.4) - 0.055, 0), 1)
        }
        let parts = linear(light, fitted(light, chroma, hue), hue)
        return YapNoteColor(red: gamma(parts[0]), green: gamma(parts[1]), blue: gamma(parts[2]))
    }

    private static func fitted(_ light: Double, _ chroma: Double, _ hue: Double) -> Double {
        var chroma = chroma
        while chroma > 0, !linear(light, chroma, hue).allSatisfy((-0.0005...1.0005).contains) {
            chroma = max(chroma - 0.004, 0)
        }
        return chroma
    }

    /// Red, green and blue as light, before the screen's gamma.
    private static func linear(_ light: Double, _ chroma: Double, _ hue: Double) -> [Double] {
        let angle = hue * .pi / 180
        let a = chroma * cos(angle), b = chroma * sin(angle)
        let l = pow(light + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(light - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(light - 0.0894841775 * a - 1.2914855480 * b, 3)
        return [
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
        ]
    }
}
