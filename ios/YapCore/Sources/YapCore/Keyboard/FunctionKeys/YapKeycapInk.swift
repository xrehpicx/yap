import Foundation

// Turns a color and a finish into a keycap that can be read. It is the only place a styled key
// gets its legend, its pressed color and its line, and there is no way for the user to reach
// past it: whatever is picked in the color well, the legend on it is 4.5 to 1.

/// One function key as it is drawn.
public struct YapResolvedKeycap: Hashable, Sendable {
    public var fill: YapThemeColor
    public var pressedFill: YapThemeColor
    public var legend: YapThemeColor
    /// A line round the cap: an outline's own, or one given to a cap that would vanish into
    /// the tray.
    public var stroke: YapThemeColor?
    /// How wide that line is, in points.
    public var strokeWidth: Double
    /// Shift while on, and Caps Lock. The others never use it.
    public var active: YapKeycapFinish

    public init(
        fill: YapThemeColor, pressedFill: YapThemeColor, legend: YapThemeColor, stroke: YapThemeColor? = nil,
        strokeWidth: Double = 1, active: YapKeycapFinish
    ) {
        self.fill = fill
        self.pressedFill = pressedFill
        self.legend = legend
        self.stroke = stroke
        self.strokeWidth = strokeWidth
        self.active = active
    }
}

public enum YapKeycapInk {
    /// What `contrastDark` and `contrastLight` move a color toward.
    public static let near = YapThemeColor(0x0E0E10)
    public static let pale = YapThemeColor(0xFAF9F6)
    /// How wide an outline's line is, in points.
    public static let outlineWidth = 1.5

    // MARK: Legible

    /// What a legend on `fill` is read against: the shaded top of a PBT cap, or the fill.
    static func face(_ fill: YapThemeColor, _ surface: YapKeycapSurfaceStyle) -> YapThemeColor {
        surface == .pbtDish ? YapKeycapDishTop(fill: fill).underLegend : fill.opacity(1)
    }

    /// `hue` moved toward black or white, whichever is further from `face`, a fiftieth at a
    /// time and only as far as `ratio` takes. Black or white itself at the last step, which is
    /// at least 4.58 to 1 on anything.
    static func legible(_ hue: YapThemeColor, on face: YapThemeColor, ratio: Double) -> YapThemeColor {
        let away = YapThemeColor.strongest(on: face)
        let hue = hue.opacity(1)
        var ink = hue
        var step = 0
        while ink.contrast(against: face) < ratio, step < 50 {
            step += 1
            ink = hue.mixed(with: away, Double(step) / 50)
        }
        return ink
    }

    // MARK: The live microphone

    /// A key filled with Yap's orange, `#FF6B2C`, says that Yap is listening, and nothing else
    /// may say it. Whether `fill` could be taken for it.
    public static func looksLive(_ fill: YapThemeColor) -> Bool {
        let live = YapThemeColor(0xFF6B2C)
        let (red, green, blue) = (fill.red - live.red, fill.green - live.green, fill.blue - live.blue)
        return (red * red + green * green + blue * blue).squareRoot() <= 0.25
    }

    // MARK: A cap from a color

    /// - Parameters:
    ///   - seat: the theme's own cap for the key.
    ///   - variant: the theme the key is on, for its surface and its tray.
    static func keycap(
        _ color: YapThemeColor, finish: YapFunctionKeyFinish, seat: YapThemeColor, on variant: YapKeyboardThemeVariant,
        increaseContrast: Bool
    ) -> YapResolvedKeycap {
        let color = color.opacity(1)
        let tray = variant.trayBackdrop
        var fill: YapThemeColor
        let hue: YapThemeColor
        var line: YapThemeColor?
        switch finish {
        case .themeDefault, .accentFill:
            fill = color
            hue = color.mixed(with: .strongest(on: face(color, variant.surface)), 0.86)
        case .tintedGlass:
            fill = seat.opacity(1).mixed(with: color, variant.isDark ? 0.38 : 0.26)
            hue = color
        case .outline:
            fill = tray.mixed(with: color, 0.08)
            hue = color
            line = legible(color, on: fill, ratio: YapKeyboardLegibility.symbol)
        case .contrastDark:
            fill = color.mixed(with: near, 0.80)
            hue = color.lightened(0.25)
        case .contrastLight:
            fill = color.mixed(with: pale, 0.84)
            hue = color.darkened(0.20)
        }
        if increaseContrast { fill = cleared(fill, on: variant.surface) }
        let ground = face(fill, variant.surface)
        return settled(
            fill: fill, pressedFill: nil,
            legend: increaseContrast ? .strongest(on: ground) : legible(hue, on: ground, ratio: YapKeyboardLegibility.text),
            line: line, on: variant, increaseContrast: increaseContrast
        )
    }

    /// Another theme's cap on this keyboard, in its own legend where that still reads here.
    static func borrowed(
        _ cap: YapKeycapFinish, key: YapFunctionKey, seat: YapThemeColor, on variant: YapKeyboardThemeVariant,
        increaseContrast: Bool
    ) -> YapResolvedKeycap {
        // Return and Delete carry a symbol or a short word in large type.
        let ratio = key == .returnKey || key == .delete ? YapKeyboardLegibility.symbol : YapKeyboardLegibility.text
        guard !increaseContrast, cap.legend.contrast(against: face(cap.fill, variant.surface)) >= ratio else {
            return keycap(cap.fill, finish: .themeDefault, seat: seat, on: variant, increaseContrast: increaseContrast)
        }
        return settled(
            fill: cap.fill, pressedFill: cap.pressedFill, legend: cap.legend, line: nil, on: variant,
            increaseContrast: false
        )
    }

    /// With Increase Contrast on: `fill` as far from black or white as it takes for the other
    /// one to be 7 to 1 on it.
    private static func cleared(_ fill: YapThemeColor, on surface: YapKeycapSurfaceStyle) -> YapThemeColor {
        let ink = YapThemeColor.strongest(on: face(fill, surface))
        let away: YapThemeColor = ink == .white ? .black : .white
        var moved = fill
        var step = 0
        while ink.contrast(against: face(moved, surface)) < YapKeyboardLegibility.increasedText, step < 12 {
            step += 1
            moved = fill.mixed(with: away, Double(step) * 0.05)
        }
        return moved
    }

    /// What follows from a fill and its legend: the cap under a finger, a line round one that
    /// would be lost in the tray, and Shift while it is on.
    private static func settled(
        fill: YapThemeColor, pressedFill: YapThemeColor?, legend: YapThemeColor, line: YapThemeColor?,
        on variant: YapKeyboardThemeVariant, increaseContrast: Bool
    ) -> YapResolvedKeycap {
        let surface = variant.surface
        var pressed = pressedFill ?? YapKeycapFinish(fill: fill, legend: legend).pressedFill
        if legend.contrast(against: face(pressed, surface)) < YapKeyboardLegibility.symbol {
            // Toward the legend would cost it: the cap goes the other way under a finger.
            pressed = fill.luminance > 0.32 ? fill.lightened(0.14) : fill.darkened(0.13)
        }
        let vanishes = line == nil && fill.contrast(against: variant.trayBackdrop) < 1.15
        // The same two colors the other way round.
        let lit = legend.opacity(1)
        let litGround = face(lit, surface)
        let active = YapKeycapFinish(
            fill: lit, pressedFill: lit,
            legend: increaseContrast
                ? .strongest(on: litGround) : legible(fill, on: litGround, ratio: YapKeyboardLegibility.text)
        )
        return YapResolvedKeycap(
            fill: fill, pressedFill: pressed, legend: legend,
            stroke: line ?? (vanishes ? legend.opacity(0.32) : nil),
            strokeWidth: line == nil ? 1 : outlineWidth, active: active
        )
    }
}

// MARK: - A Key on a Theme

public extension YapKeyboardThemeVariant {
    /// The key as it is drawn with `style`. `nil` where it is the theme's own cap and the theme
    /// has no finish of its own for it: the deck then draws the key's role, as it always has.
    func keycap(_ key: YapFunctionKey, style: YapFunctionKeyStyle, increaseContrast: Bool) -> YapResolvedKeycap? {
        let own = finish(for: key)
        let color: YapThemeColor
        switch style.color {
        case .theme, .borrowed(themeID):
            guard style.finish != .themeDefault else {
                guard let mine = keyFinishes[key] else { return nil }
                return YapResolvedKeycap(
                    fill: mine.fill, pressedFill: mine.pressedFill,
                    legend: mine.legend(increaseContrast: increaseContrast),
                    active: YapKeycapFinish(
                        fill: activeModifier.fill, pressedFill: activeModifier.pressedFill,
                        legend: activeModifier.legend(increaseContrast: increaseContrast)
                    )
                )
            }
            // A plain cap has no color to make anything of: the theme's one accent has.
            color = own.fill == modifier.fill || own.fill == alpha.fill ? accent : own.fill
        case .borrowed(let lender):
            let lent = YapKeyboardTheme.variant(lender, isDark: isDark).finish(for: key)
            if style.finish == .themeDefault {
                let cap = YapKeycapInk.borrowed(lent, key: key, seat: own.fill, on: self, increaseContrast: increaseContrast)
                return notLive(cap, key: key, color: lent.fill, seat: own.fill, increaseContrast: increaseContrast)
            }
            color = lent.fill
        case .swatch(let swatch): color = swatch.color(isDark: isDark)
        case .custom(let hex): color = YapThemeColor(hex & 0xFF_FFFF)
        }
        let cap = YapKeycapInk.keycap(color, finish: style.finish, seat: own.fill, on: self, increaseContrast: increaseContrast)
        return notLive(cap, key: key, color: color, seat: own.fill, increaseContrast: increaseContrast)
    }

    /// The microphone at rest never looks as it does while Yap listens. The color that was
    /// chosen is on it all the same, as a line and a symbol.
    private func notLive(
        _ cap: YapResolvedKeycap, key: YapFunctionKey, color: YapThemeColor, seat: YapThemeColor, increaseContrast: Bool
    ) -> YapResolvedKeycap {
        guard key == .mic, YapKeycapInk.looksLive(cap.fill) || YapKeycapInk.looksLive(cap.pressedFill) else { return cap }
        return YapKeycapInk.keycap(color, finish: .outline, seat: seat, on: self, increaseContrast: increaseContrast)
    }
}
