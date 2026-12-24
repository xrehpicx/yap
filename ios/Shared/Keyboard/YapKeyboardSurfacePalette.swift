import UIKit
import YapCore

/// Which process the keyboard's code is running in.
public enum YapKeyboardHost {
    /// True in `YapKeyboard.appex`, false in the Yap app's sandbox. An extension has a
    /// fraction of an app's memory, so a few things are done more cheaply there.
    public static let isAppExtension: Bool = Bundle.main.bundleURL.pathExtension == "appex"

    /// Yap's shared store in Yap and in its keyboard, and none in any other process: a test
    /// never reads the choices of a Yap that is installed beside it.
    static var sharedStore: YapSharedStore? {
        Bundle.main.bundleIdentifier?.hasPrefix("com.yap-dictate.ios") == true ? .shared : nil
    }
}

/// The one accent on the keys: Yap's orange `#FF6B2C`, and only for what is live. A Mic
/// key that is listening is filled with it; nothing else on the deck ever is.
public enum YapKeyboardVoiceAccent {
    public static let fill = UIColor(red: 1.0, green: 0.420, blue: 0.173, alpha: 1)
    public static let pressedFill = UIColor(red: 0.90, green: 0.36, blue: 0.13, alpha: 1)
    /// The glyph on the accent.
    public static let glyph = UIColor.white
}


/// The accessibility settings the key deck draws differently for. A plain value so a
/// palette can be resolved for any combination, not only the one the device is in.
public struct YapKeyboardAccessibility: Equatable, Sendable {
    public var reduceTransparency: Bool
    public var increaseContrast: Bool
    public var boldText: Bool
    public var reduceMotion: Bool

    public init(
        reduceTransparency: Bool = false,
        increaseContrast: Bool = false,
        boldText: Bool = false,
        reduceMotion: Bool = false
    ) {
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
        self.boldText = boldText
        self.reduceMotion = reduceMotion
    }

    /// What the device is set to right now.
    @MainActor
    public static var current: YapKeyboardAccessibility {
        YapKeyboardAccessibility(
            reduceTransparency: UIAccessibility.isReduceTransparencyEnabled,
            increaseContrast: UIAccessibility.isDarkerSystemColorsEnabled,
            boldText: UIAccessibility.isBoldTextEnabled,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
    }
}

/// Every color and radius the UIKit key deck and its callouts draw with.
///
/// Light or dark comes from the field first: `keyboardAppearance` of `.dark` or `.light`
/// wins over the app's color scheme, which only decides for `.default`. On iOS 26 and later
/// the system keyboard draws every key in one flat fill with no drop shadow; earlier
/// systems use lighter character keys, darker function keys and a 1 px bottom shadow.
public struct YapKeyboardSurfacePalette: Equatable {
    /// The radius of a keycap on iOS 26 and later.
    ///
    /// Measured against the system keyboard on an iPhone 16 Pro on iOS 27, the two
    /// keyboards photographed one after the other: with 7 pt here the system's corner was
    /// the rounder at every row of pixels through the curve, by about a quarter, which
    /// puts it at 8 to 8.5 pt. Keycaps are drawn with a continuous corner curve.
    public static let glassEraKeycapCornerRadius: CGFloat = 8.5

    /// What the keyboard's root is filled with in the extension: nothing the eye or a
    /// screenshot can see, and not nothing.
    ///
    /// A keyboard extension is not sent a touch that lands where it has drawn nothing at
    /// all. With a clear root, a tap in the gap between two keycaps, or between two rows,
    /// never reached the keyboard: the key was not typed, and no code of Yap's ran to
    /// know it. An alpha of one part in a thousand is under half a step of an 8-bit
    /// channel, so it changes no pixel, and it is enough for the touch to be delivered.
    public static let touchCatchingClear = UIColor(white: 0, alpha: 0.001)

    /// The keys over the system's keyboard glass, as the system keyboard fills its own.
    ///
    /// On an iPhone 16 Pro on iOS 27 in Dark Mode the glass sheet under the keys reads
    /// `RGB(32, 32, 32)` and a system keycap on it `RGB(68, 68, 68)`: white at 16%
    /// (`32 + 0.16 × 223 = 67.7`). Yap's keys, at 24%, read 86 there and stood out as
    /// brighter and more solid than the system's. In Light Mode the keys are white let
    /// through a little, so the glass still tints them.
    public enum GlassKeyFill {
        public static let dark = UIColor(white: 1, alpha: 0.16)
        public static let darkPressed = UIColor(white: 1, alpha: 0.30)
        public static let light = UIColor(white: 1, alpha: 0.78)
        public static let lightPressed = UIColor(white: 0.76, alpha: 0.72)
    }

    /// The keys of the two blank glass themes. Thinner than the system's own, since there is
    /// nothing printed on them to be read, and with no line round them: the glass itself says
    /// where each one is. A press brightens the glass in Light as well as in Dark, where the system's goes grey.
    public enum BlankGlassFill {
        public static let dark = UIColor(white: 1, alpha: 0.12)
        public static let light = UIColor(white: 1, alpha: 0.56)
        /// The glass under a finger: a glow on Glass Blank, all there is to see of a letter on
        /// Phantom.
        public static let darkPressed = UIColor(white: 1, alpha: 0.32)
        public static let lightPressed = UIColor(white: 1, alpha: 0.94)
    }

    public var isDark: Bool
    /// iOS 26 or later: one flat fill, corners that read as 8.5 pt, no key shadow.
    public var isGlassEra: Bool
    public var accessibility: YapKeyboardAccessibility

    /// What a picture of the keyboard is painted on: the system's keyboard glass with this
    /// theme's tray on it, as one opaque color. The keyboard itself paints `tray`.
    public var sandboxBackdrop: UIColor

    public var keyFill: UIColor
    public var keyPressedFill: UIColor
    public var functionFill: UIColor
    public var functionPressedFill: UIColor
    /// Shift while it is on, and Caps Lock: a white keycap with a dark glyph in both modes.
    public var activeModifierFill: UIColor
    public var activeModifierGlyph: UIColor
    /// Return when it is Go, Search, Send and the like.
    public var actionFill: UIColor
    public var actionPressedFill: UIColor
    public var actionLabel: UIColor

    public var label: UIColor
    public var secondaryLabel: UIColor
    /// A hairline around every keycap, for Increase Contrast. Nil otherwise.
    public var keyStroke: UIColor?
    /// Opacity of the 1 px shadow under a keycap. Zero on iOS 26 and later.
    public var keyShadowOpacity: Float
    public var cornerRadius: CGFloat

    /// Callout bubble and alternate row: the solid fill, the tint laid over glass, the
    /// hairline round them and how dark their shadow is.
    public var plateFill: UIColor
    public var plateGlassTint: UIColor
    public var plateStroke: UIColor
    public var plateShadowOpacity: Float
    /// Whether the bubble and the row sit on the system glass material.
    public var usesGlassPlates: Bool
    public var selectionFill: UIColor
    public var selectionLabel: UIColor

    public var fontWeight: UIFont.Weight

    // MARK: Theme

    /// The theme this palette was resolved for, in its Light or its Dark. System Glass
    /// unless the user picked another in Settings → Keyboard → Theme.
    public var theme = YapKeyboardTheme.variant(.systemGlass, isDark: false)
    /// How a keycap is built: one flat fill, or a small stretchable image drawn once.
    public var surfaceStyle = YapKeycapSurfaceStyle.flatGlass
    /// Painted behind the keys: nothing on the glass themes, a tint that fades out before
    /// the system's strip under the keyboard, or the tray itself fading out there.
    public var tray = YapKeyboardTrayTreatment.none
    /// The legend on Shift, 123, Globe, the microphone and a plain Return.
    public var functionLabel = UIColor.label
    public var spaceFill = UIColor.clear
    public var spacePressedFill = UIColor.clear
    public var deleteFill = UIColor.clear
    public var deletePressedFill = UIColor.clear
    public var deleteLabel = UIColor.label
    /// A plain Return is drawn as the action key, not only Go, Search and Send.
    public var accentsPlainReturn = false
    /// How strongly the symbols on the function keys are printed. Blank whispers them,
    /// at no less than 3 to 1 on the cap, and not at all with Increase Contrast on.
    public var functionLegendOpacity: Float = 1
    /// Blank's dash on F and J, as quiet as those symbols and no quieter.
    public var homingMarkFill = UIColor.clear
    /// How wide `keyStroke` is drawn.
    public var keyStrokeWidth: CGFloat = 1
    /// The letter keys have no caps: one shows only while it is pressed.
    public var hidesKeycaps = false
    /// How long a released key takes to go out. Zero is at once, as on the system's.
    public var releaseFade: TimeInterval = 0
    /// The trail glows a little: on open glass there are no keys for it to stand out from.
    public var glideTrailGlows = false
    /// Analog Orange's numerals in the corners of the top row.
    public var cornerNumeralLabel = UIColor.clear
    /// Shift's lamp, lit and unlit. Only Analog Orange has one.
    public var lampOnFill = UIColor.clear
    public var lampOffFill = UIColor.clear
    /// The trail a gliding finger leaves over the keys. Yap's orange on System Glass; on
    /// a theme, the theme's own accent, as deep as it takes to be seen on its letter caps.
    ///
    /// Or the color picked under "Swipe Trail Color", which for a gradient is its color
    /// under the finger.
    public var glideTrailFill = YapKeyboardSurfacePalette.systemGlideTrail
    /// The colors of a trail that has more than one, and what each place along it takes
    /// its own from. `nil` for a trail of one color: `glideTrailFill`.
    public var glideTrailGradient: GlideTrailGradient?
    /// The trail's shape and width, and the color as it was picked. What it is filled with is
    /// `glideTrailFill` or `glideTrailGradient`: the same color, seen on these keys.
    public var glideTrailStyle = YapGlideTrailStyle.default

    /// What the Customization Studio chose of how the keycaps are made. The shape, the colors
    /// and the corners are in the palette already; the legends, the callouts and what lies on
    /// a cap are drawn from here.
    public var craft = YapKeycapCraftConfig.default

    /// The function keys that are not drawn as their role: a theme's own finishes and the
    /// user's. Empty for a theme without any on a keyboard nobody styled.
    public var keycaps: [YapFunctionKey: Keycap] = [:]

    /// One function key in a cap of its own.
    public struct Keycap: Equatable {
        public var rest: Finish
        /// While it is on. Shift only.
        public var active: Finish?
        /// In place of `keyStroke`, and its width. Zero is as wide as that one.
        public var stroke: UIColor?
        public var strokeWidth: CGFloat
        /// The user's own: printed at full strength.
        public var isCustom: Bool
    }

    public struct GlideTrailGradient: Equatable {
        public var palette: YapGlideTrailPalette
        /// `palette.ramp`, ready to fill with.
        public var fills: [UIColor]
    }

    /// The trail on System Glass: Yap's orange, `#FF6B2C`, let through enough for the
    /// keys to show.
    public static let systemGlideTrail = YapKeyboardVoiceAccent.fill.withAlphaComponent(
        CGFloat(YapKeyboardThemeVariant.glideTrailOpacity)
    )

    /// One kind of keycap as it is drawn: its fill at rest and pressed, and its legend.
    public struct Finish: Equatable {
        public var fill: UIColor
        public var pressedFill: UIColor
        public var label: UIColor
    }

    public func finish(_ role: YapKeycapRoleStyle) -> Finish {
        switch role {
        case .alpha: return Finish(fill: keyFill, pressedFill: keyPressedFill, label: label)
        case .modifier: return Finish(fill: functionFill, pressedFill: functionPressedFill, label: functionLabel)
        case .action: return Finish(fill: actionFill, pressedFill: actionPressedFill, label: actionLabel)
        case .space: return Finish(fill: spaceFill, pressedFill: spacePressedFill, label: secondaryLabel)
        case .delete: return Finish(fill: deleteFill, pressedFill: deletePressedFill, label: deleteLabel)
        case .activeModifier:
            return Finish(fill: activeModifierFill, pressedFill: activeModifierFill, label: activeModifierGlyph)
        }
    }

    /// The font a legend is set in: the system's, or the face the theme asks for. Monospaced
    /// is a little smaller, because every glyph there is as wide as an `m`, and so is the
    /// typewriter's, which is drawn wide.
    public func legendFont(ofSize pointSize: CGFloat, weight: UIFont.Weight? = nil) -> UIFont {
        if let pack = craft.legendFont, let font = Self.font(of: pack, size: pointSize, weight: weight ?? fontWeight) { return font }
        switch theme.legendDesign {
        case .system:
            return UIFont.systemFont(ofSize: pointSize, weight: weight ?? fontWeight)
        case .monospaced:
            return UIFont.monospacedSystemFont(ofSize: (pointSize * 0.86 * 2).rounded() / 2, weight: weight ?? fontWeight)
        case .rounded, .serif, .condensed, .typewriter:
            let weight = weight ?? fontWeight
            return Self.font(of: theme.legendDesign, size: pointSize, weight: weight)
                ?? UIFont.systemFont(ofSize: pointSize, weight: weight)
        }
    }

    /// The faces a theme can ask for beside the system's plain and monospaced ones. All of them
    /// are on every iPhone.
    private static func font(of design: YapKeycapLegendDesign, size: CGFloat, weight: UIFont.Weight) -> UIFont? {
        switch design {
        case .system, .monospaced: return nil
        case .rounded: return font(of: YapLegendFontPack.rounded, size: size, weight: weight)
        case .serif: return font(of: YapLegendFontPack.serif, size: size, weight: weight)
        case .condensed: return font(of: YapLegendFontPack.condensedDIN, size: size, weight: weight)
        case .typewriter:
            let isHeavy = weight.rawValue >= UIFont.Weight.medium.rawValue
            return UIFont(
                name: isHeavy ? "AmericanTypewriter-Semibold" : "AmericanTypewriter", size: (size * 0.92 * 2).rounded() / 2
            )
        }
    }

    /// How far a legend in `font` is moved down to sit in the middle of its key. DIN Condensed
    /// is all capitals and hangs from the top of its line box: centred by that box, it is 4 pt
    /// too high on a letter key. The others sit where they measure.
    static func legendDrop(of font: UIFont) -> CGFloat {
        guard font.fontName.hasPrefix("DINCondensed") else { return 0 }
        return font.lineHeight / 2 - (font.ascender - font.capHeight / 2)
    }

    /// The faces the Studio offers. `nil` for the two that are a theme's own to set.
    private static func font(of pack: YapLegendFontPack, size: CGFloat, weight: UIFont.Weight) -> UIFont? {
        let design: UIFontDescriptor.SystemDesign
        switch pack {
        case .system, .monospaced: return nil
        case .condensedDIN: return pack.fontName.flatMap { UIFont(name: $0, size: size * CGFloat(pack.sizeFactor)) }
        case .rounded: design = .rounded
        case .serif: design = .serif
        }
        let plain = UIFont.systemFont(ofSize: size, weight: weight)
        return plain.fontDescriptor.withDesign(design).map { UIFont(descriptor: $0, size: size) }
    }

    private static func gray(_ value: CGFloat, alpha: CGFloat = 1) -> UIColor {
        UIColor(red: value / 255, green: value / 255, blue: value / 255, alpha: alpha)
    }

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, alpha: CGFloat = 1) -> UIColor {
        UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: alpha)
    }

    /// Whether this system draws the flat iOS 26 keyboard.
    public static var runsGlassEra: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// - Parameters:
    ///   - appearance: the field's `keyboardAppearance`.
    ///   - fallbackIsDark: the app's own color scheme, used only for `.default`.
    ///   - overSystemBackdrop: true in the extension, where the keys sit on the system's
    ///     keyboard material; false in the sandbox, which paints `sandboxBackdrop`.
    ///   - theme: the look chosen in Settings → Keyboard → Theme.
    ///   - themeAppearance: `.automatic` follows `appearance`; `.light` and `.dark` hold
    ///     the theme there whatever the field and the system say.
    ///   - blendsWithDock: "Blend with Bottom Dock": the tray fades out above the system's
    ///     strip under the keyboard, or ends there in a crisp edge.
    ///   - glideTrailColor: "Swipe Trail Color".
    ///   - glideTrailStyle: the trail's shape, width and physics. Its color is `glideTrailColor`.
    ///   - craft: the Customization Studio's keycaps. A colorway of its own goes before `theme`;
    ///     without one the theme is what it says.
    ///   - isSafelit: the Darkroom Safelight is on: everything in one deep red.
    public static func resolve(
        appearance: YapKeyboardAppearanceMode,
        fallbackIsDark: Bool,
        overSystemBackdrop: Bool,
        accessibility: YapKeyboardAccessibility,
        isGlassEra: Bool = YapKeyboardSurfacePalette.runsGlassEra,
        theme: YapKeyboardThemeID = .systemGlass,
        themeAppearance: YapKeyboardThemeAppearance = .automatic,
        blendsWithDock: Bool = true,
        glideTrailColor: YapGlideTrailColor = .themeAccent,
        glideTrailStyle: YapGlideTrailStyle = .default,
        craft: YapKeycapCraftConfig = .default,
        isSafelit: Bool = false
    ) -> YapKeyboardSurfacePalette {
        var palette = resolveTheme(
            appearance: appearance, fallbackIsDark: fallbackIsDark, overSystemBackdrop: overSystemBackdrop,
            accessibility: accessibility, isGlassEra: isGlassEra, theme: craft.colorway ?? theme,
            themeAppearance: themeAppearance, blendsWithDock: blendsWithDock, craft: craft
        )
        palette.dress(
            in: craft, hostIsDark: appearance.isDark(fallbackIsDark: fallbackIsDark), blendsWithDock: blendsWithDock
        )
        palette.capFunctionKeys(craft.functionKeys)
        palette.glideTrailStyle = glideTrailStyle
        palette.colorTrail(glideTrailColor)
        return isSafelit ? palette.safelit : palette
    }

    /// Works out the function keys that have a cap of their own. A key the user styled is
    /// opaque on every theme: its legend was measured on the color as it is drawn, with
    /// nothing showing through.
    private mutating func capFunctionKeys(_ functionKeys: YapFunctionKeyCustomization) {
        let contrast = accessibility.increaseContrast
        for key in YapFunctionKey.allCases {
            let style = functionKeys[key]
            guard let cap = theme.keycap(key, style: style, increaseContrast: contrast) else { continue }
            let isOutline = cap.strokeWidth > 1
            // With Increase Contrast on there is a stronger line round every cap already.
            let line = contrast && !isOutline ? nil : cap.stroke
            keycaps[key] = Keycap(
                rest: Finish(
                    fill: UIColor(cap.fill), pressedFill: UIColor(cap.pressedFill), label: UIColor(cap.legend)
                ),
                active: key == .shift
                    ? Finish(
                        fill: UIColor(cap.active.fill), pressedFill: UIColor(cap.active.pressedFill),
                        label: UIColor(cap.active.legend)
                    ) : nil,
                stroke: line.map { UIColor($0) }, strokeWidth: isOutline ? CGFloat(cap.strokeWidth) : 0,
                isCustom: !style.isMatchTheme
            )
        }
    }

    /// Gives the trail the color the user picked, moved toward black or white only as far
    /// as it takes to be seen on this theme's letter caps. The theme's own is left as it is.
    private mutating func colorTrail(_ color: YapGlideTrailColor) {
        glideTrailStyle.color = color
        guard color != .themeAccent else { return }
        let contrast = accessibility.increaseContrast
        let trail = YapGlideTrailPalette(
            color: color,
            accent: theme.glideTrail(increaseContrast: contrast),
            cap: theme.legendBackdrop(.alpha, increaseContrast: contrast),
            isDark: isDark
        )
        let fills = trail.ramp.map { UIColor($0) }
        guard let last = fills.last else { return }
        glideTrailFill = last
        glideTrailGradient = fills.count > 1 ? GlideTrailGradient(palette: trail, fills: fills) : nil
    }

    private static func resolveTheme(
        appearance: YapKeyboardAppearanceMode,
        fallbackIsDark: Bool,
        overSystemBackdrop: Bool,
        accessibility: YapKeyboardAccessibility,
        isGlassEra: Bool,
        theme: YapKeyboardThemeID,
        themeAppearance: YapKeyboardThemeAppearance,
        blendsWithDock: Bool,
        craft: YapKeycapCraftConfig
    ) -> YapKeyboardSurfacePalette {
        let dark = themeAppearance.isDark(field: appearance, fallbackIsDark: fallbackIsDark)
        // Held to the appearance the material behind is not in: dark keys on a light
        // material, or the other way round.
        let isHeldAgainstBackdrop = dark != appearance.isDark(fallbackIsDark: fallbackIsDark)
        let system = systemGlass(
            dark: dark,
            overSystemBackdrop: overSystemBackdrop,
            isHeldAgainstBackdrop: isHeldAgainstBackdrop,
            blendsWithDock: blendsWithDock,
            accessibility: accessibility,
            isGlassEra: isGlassEra
        )
        let variant = craft.applied(to: YapKeyboardTheme.variant(theme, isDark: dark))
        func solid() -> YapKeyboardSurfacePalette {
            themed(
                variant,
                from: system,
                hostIsDark: appearance.isDark(fallbackIsDark: fallbackIsDark),
                blendsWithDock: blendsWithDock,
                accessibility: accessibility
            )
        }
        // A keycap with walls or a line round it is not glass: it is cut from the solid caps
        // the theme has for a swatch, and stands on the system's glass as a key would.
        if theme.isGlass, variant.surface.isSculpted { return solid() }
        guard theme != .systemGlass else { return system }
        guard !theme.isGlass else {
            return blankGlass(
                variant,
                from: system,
                hostIsDark: appearance.isDark(fallbackIsDark: fallbackIsDark),
                blendsWithDock: blendsWithDock,
                accessibility: accessibility
            )
        }
        return solid()
    }

    /// The system keyboard's own look, for the system this runs on.
    private static func systemGlass(
        dark: Bool,
        overSystemBackdrop: Bool,
        isHeldAgainstBackdrop: Bool,
        blendsWithDock: Bool,
        accessibility: YapKeyboardAccessibility,
        isGlassEra: Bool
    ) -> YapKeyboardSurfacePalette {
        var palette = systemFills(
            dark: dark,
            // Translucent fills only make sense over the system material, and not when the
            // user has asked for less transparency or more contrast, nor when the material
            // is the other appearance's: white let through at 16% is no dark key on it.
            translucent: overSystemBackdrop && !isHeldAgainstBackdrop
                && !accessibility.reduceTransparency && !accessibility.increaseContrast,
            accessibility: accessibility,
            isGlassEra: isGlassEra
        )
        palette.theme = YapKeyboardTheme.variant(.systemGlass, isDark: dark)
        palette.surfaceStyle = .flatGlass
        palette.functionLabel = palette.label
        palette.spaceFill = palette.keyFill
        palette.spacePressedFill = palette.keyPressedFill
        palette.deleteFill = palette.functionFill
        palette.deletePressedFill = palette.functionPressedFill
        palette.deleteLabel = palette.label
        palette.glideTrailFill = systemGlideTrail
        // The material is the other appearance's, so the keyboard brings its own.
        palette.tray = palette.theme.trayTreatment(
            hostIsDark: isHeldAgainstBackdrop ? !dark : dark,
            solid: accessibility.reduceTransparency || accessibility.increaseContrast,
            blendsWithDock: blendsWithDock
        )
        return palette
    }

    /// Glass Blank and Phantom: the system's glass, bars, callouts and all, with keys of
    /// their own. The two differ in the letter keys and nowhere else: Phantom has none to see.
    private static func blankGlass(
        _ variant: YapKeyboardThemeVariant,
        from system: YapKeyboardSurfacePalette,
        hostIsDark: Bool,
        blendsWithDock: Bool,
        accessibility: YapKeyboardAccessibility
    ) -> YapKeyboardSurfacePalette {
        let contrast = accessibility.increaseContrast
        let dark = variant.isDark
        let glass = BlankGlassFill.self
        var palette = system
        palette.theme = variant
        palette.keyShadowOpacity = 0
        palette.cornerRadius = CGFloat(variant.cornerRadius)
        palette.functionLegendOpacity = Float(variant.functionLegendOpacity(increaseContrast: contrast))
        palette.homingMarkFill = UIColor(variant.homingMark(increaseContrast: contrast))
        palette.glideTrailFill = UIColor(variant.glideTrail(increaseContrast: contrast))
        palette.releaseFade = accessibility.reduceMotion ? 0 : 0.18

        // Let through, except for someone who has asked for less of that, or for more
        // contrast. The same fills in the sandbox, which has the glass's color behind it.
        let solid = accessibility.reduceTransparency || contrast
        palette.tray = variant.trayTreatment(hostIsDark: hostIsDark, solid: solid, blendsWithDock: blendsWithDock)
        let pressed = solid ? UIColor(variant.modifier.pressedFill) : (dark ? glass.darkPressed : glass.lightPressed)
        let rest = solid ? UIColor(variant.modifier.fill) : (dark ? glass.dark : glass.light)
        // Clear white, not clear black: a released key fades to it without going grey.
        palette.keyFill = variant.hidesKeycaps ? UIColor(white: 1, alpha: 0) : rest
        palette.keyPressedFill = solid ? UIColor(variant.alpha.pressedFill) : pressed
        palette.functionFill = rest
        palette.functionPressedFill = pressed
        palette.spaceFill = rest
        palette.spacePressedFill = pressed
        palette.deleteFill = rest
        palette.deletePressedFill = pressed

        // Clear glass has no line round it. Increase Contrast draws the outline the system
        // palette has for it round every key, and that is the one time Phantom has letter keys to see.
        if !contrast { palette.keyStroke = nil }
        palette.hidesKeycaps = variant.hidesKeycaps
        palette.glideTrailGlows = variant.hidesKeycaps
        return palette
    }

    /// A theme of Yap's own over the system palette it replaces.
    private static func themed(
        _ variant: YapKeyboardThemeVariant,
        from system: YapKeyboardSurfacePalette,
        hostIsDark: Bool,
        blendsWithDock: Bool,
        accessibility: YapKeyboardAccessibility
    ) -> YapKeyboardSurfacePalette {
        let contrast = accessibility.increaseContrast
        let solid = accessibility.reduceTransparency || contrast
        // With Increase Contrast on, every legend is black or white, whichever is further
        // from its cap, and every cap has a line round it.
        func legend(_ finish: YapKeycapFinish) -> UIColor {
            UIColor(finish.legend(increaseContrast: contrast))
        }
        // And a theme may move its caps further from that ink: Blank's Dark does.
        func cap(_ role: YapKeycapRoleStyle) -> YapKeycapFinish {
            variant.finish(role, increaseContrast: contrast)
        }
        let alpha = cap(.alpha)
        let modifier = cap(.modifier)
        let action = cap(.action)
        let space = cap(.space)
        let delete = cap(.delete)
        let activeModifier = cap(.activeModifier)
        // A pane of glass is let through, but for someone who has asked for less of that.
        let isPane = variant.surface == .glassPane && !solid
        func fill(_ color: YapThemeColor) -> UIColor {
            UIColor(isPane ? color.opacity(YapKeycapGlassPane.opacity) : color)
        }
        var palette = system
        palette.theme = variant
        palette.isDark = variant.isDark
        palette.surfaceStyle = variant.surface
        palette.sandboxBackdrop = UIColor(variant.seenBackdrop(hostIsDark: hostIsDark, solid: solid, blendsWithDock: blendsWithDock))
        palette.tray = variant.trayTreatment(hostIsDark: hostIsDark, solid: solid, blendsWithDock: blendsWithDock)

        palette.keyFill = fill(alpha.fill)
        palette.keyPressedFill = fill(alpha.pressedFill)
        palette.label = legend(alpha)
        palette.secondaryLabel = palette.label.withAlphaComponent(contrast ? 1 : 0.62)
        palette.functionFill = fill(modifier.fill)
        palette.functionPressedFill = fill(modifier.pressedFill)
        palette.functionLabel = legend(modifier)
        palette.activeModifierFill = fill(activeModifier.fill)
        palette.activeModifierGlyph = legend(activeModifier)
        palette.actionFill = fill(action.fill)
        palette.actionPressedFill = fill(action.pressedFill)
        palette.actionLabel = legend(action)
        palette.spaceFill = fill(space.fill)
        palette.spacePressedFill = fill(space.pressedFill)
        palette.deleteFill = fill(delete.fill)
        palette.deletePressedFill = fill(delete.pressedFill)
        palette.deleteLabel = legend(delete)
        palette.accentsPlainReturn = variant.accentsPlainReturn
        palette.functionLegendOpacity = Float(variant.functionLegendOpacity(increaseContrast: contrast))
        palette.homingMarkFill = UIColor(variant.homingMark(increaseContrast: contrast))
        palette.cornerNumeralLabel = UIColor(variant.cornerNumeralLegend(increaseContrast: contrast))
        palette.lampOnFill = UIColor(variant.accent)
        palette.lampOffFill = UIColor(white: 0, alpha: 0.42)
        palette.glideTrailFill = UIColor(variant.glideTrail(increaseContrast: contrast))

        if contrast {
            palette.keyStroke = variant.trayIsDark ? UIColor(white: 1, alpha: 0.7) : UIColor(white: 0, alpha: 0.7)
        } else {
            palette.keyStroke = variant.stroke.map { UIColor($0) }
        }
        // The bevel, the walls and the lip are in the keycap's image; no layer shadow.
        palette.keyShadowOpacity = 0
        palette.cornerRadius = CGFloat(variant.cornerRadius)

        // Callouts and alternates are a keycap of the theme's own, solid: lifted a little
        // on a dark deck so the plate stands off the key under it.
        palette.plateFill = UIColor(variant.isDark ? alpha.fill.lightened(0.1) : alpha.fill)
        palette.plateGlassTint = .clear
        palette.plateStroke = UIColor(variant.alpha.legend.opacity(variant.isDark ? 0.2 : 0.14))
        palette.plateShadowOpacity = variant.isDark ? 0.5 : 0.22
        palette.usesGlassPlates = false
        palette.selectionFill = UIColor(variant.accent)
        palette.selectionLabel = variant.accent.contrast(against: .black) >= variant.accent.contrast(against: .white)
            ? .black : .white
        if !accessibility.boldText, variant.usesMediumLegends {
            palette.fontWeight = .medium
        }
        return palette
    }

    /// The system's fills and labels for one appearance.
    private static func systemFills(
        dark: Bool,
        translucent: Bool,
        accessibility: YapKeyboardAccessibility,
        isGlassEra: Bool
    ) -> YapKeyboardSurfacePalette {
        let systemBlue = UIColor.systemBlue.resolvedColor(
            with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        )
        let stroke: UIColor? = accessibility.increaseContrast
            ? (dark ? UIColor(white: 1, alpha: 0.45) : UIColor(white: 0, alpha: 0.4))
            : nil

        if isGlassEra {
            let fill: UIColor
            let pressed: UIColor
            if translucent {
                // Over the system's glass: let through as much as the system's own keys
                // are, pressed ones included, so nothing on the deck is a solid slab.
                fill = dark ? GlassKeyFill.dark : GlassKeyFill.light
                pressed = dark ? GlassKeyFill.darkPressed : GlassKeyFill.lightPressed
            } else {
                // The sandbox, Reduce Transparency and Increase Contrast: solid fills.
                fill = dark ? gray(0x44) : .white
                pressed = dark ? gray(0x62) : rgb(0xCD, 0xCF, 0xD6)
            }
            return YapKeyboardSurfacePalette(
                isDark: dark,
                isGlassEra: true,
                accessibility: accessibility,
                sandboxBackdrop: dark ? gray(0x20) : rgb(0xE2, 0xE3, 0xE8),
                keyFill: fill,
                keyPressedFill: pressed,
                functionFill: fill,
                functionPressedFill: pressed,
                activeModifierFill: .white,
                activeModifierGlyph: gray(0x1C),
                actionFill: systemBlue,
                actionPressedFill: systemBlue.withAlphaComponent(0.72),
                actionLabel: .white,
                label: dark ? .white : .black,
                secondaryLabel: dark ? UIColor(white: 1, alpha: 0.6) : UIColor(white: 0, alpha: 0.62),
                keyStroke: stroke,
                keyShadowOpacity: 0,
                cornerRadius: glassEraKeycapCornerRadius,
                plateFill: dark ? gray(0x6B) : .white,
                plateGlassTint: dark ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 1, alpha: 0.62),
                plateStroke: dark ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 0, alpha: 0.07),
                plateShadowOpacity: dark ? 0.5 : 0.22,
                usesGlassPlates: translucent,
                selectionFill: systemBlue,
                selectionLabel: .white,
                fontWeight: accessibility.boldText ? .semibold : .regular
            )
        }

        return YapKeyboardSurfacePalette(
            isDark: dark,
            isGlassEra: false,
            accessibility: accessibility,
            sandboxBackdrop: dark ? rgb(0x1C, 0x1C, 0x1E) : rgb(0xD1, 0xD3, 0xD9),
            keyFill: dark ? rgb(0x5A, 0x5A, 0x5E) : .white,
            keyPressedFill: dark ? rgb(0x3A, 0x3A, 0x3C) : rgb(0xAE, 0xB3, 0xBE),
            functionFill: dark ? rgb(0x3A, 0x3A, 0x3C) : rgb(0xAE, 0xB3, 0xBE),
            functionPressedFill: dark ? rgb(0x5A, 0x5A, 0x5E) : .white,
            activeModifierFill: .white,
            activeModifierGlyph: gray(0x1C),
            actionFill: systemBlue,
            actionPressedFill: systemBlue.withAlphaComponent(0.72),
            actionLabel: .white,
            label: dark ? .white : .black,
            secondaryLabel: dark ? UIColor(white: 1, alpha: 0.6) : UIColor(white: 0, alpha: 0.6),
            keyStroke: stroke,
            keyShadowOpacity: 0.28,
            cornerRadius: 5,
            plateFill: dark ? rgb(0x6B, 0x6B, 0x6F) : .white,
            plateGlassTint: .clear,
            plateStroke: dark ? UIColor(white: 1, alpha: 0.12) : UIColor(white: 0, alpha: 0.1),
            plateShadowOpacity: dark ? 0.5 : 0.25,
            usesGlassPlates: false,
            selectionFill: systemBlue,
            selectionLabel: .white,
            fontWeight: accessibility.boldText ? .semibold : .regular
        )
    }
}

// MARK: - Theme colors

extension UIColor {
    /// A theme's color, as UIKit draws it.
    public convenience init(_ color: YapThemeColor) {
        self.init(
            red: CGFloat(color.red), green: CGFloat(color.green), blue: CGFloat(color.blue),
            alpha: CGFloat(color.alpha)
        )
    }
}

// MARK: - QuickType bar

/// The colors of the three QuickType slots, as the system keyboard draws them on iOS 27.
///
/// The candidate that Space or punctuation will put in sits in a neutral capsule with the
/// label color on it, not a blue one. The other candidates are a step quieter than a key's
/// label.
extension YapKeyboardSurfacePalette {
    /// The capsule behind the candidate that will be applied.
    ///
    /// - Parameter translucent: the bar sits on the system's keyboard glass and the user
    ///   has not asked for less transparency or more contrast. The capsule is then a tint
    ///   of the glass, not a flat gray laid over it.
    public static func quickTypeActiveFill(isDark: Bool, translucent: Bool = false) -> UIColor {
        if translucent {
            return isDark ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 0, alpha: 0.08)
        }
        return isDark ? rgb(115, 115, 115) : rgb(235, 237, 240)
    }

    /// The candidate that will be applied.
    public static func quickTypeActiveLabel(isDark: Bool) -> UIColor {
        isDark ? .white : .black
    }

    /// Every other candidate.
    public static func quickTypeLabel(isDark: Bool) -> UIColor {
        isDark ? rgb(162, 162, 162) : rgb(74, 74, 76)
    }
}

// MARK: - Typography

/// How one keycap's label is set. Sizes are fixed: the system keyboard does not follow
/// Dynamic Type, and a key that grew its label would clip it.
public struct YapKeycapLabelStyle: Equatable {
    public var pointSize: CGFloat
    /// Moves the label up (negative) or down so it looks centred, not just measures so.
    public var baselineOffset: CGFloat

    public init(pointSize: CGFloat, baselineOffset: CGFloat = 0) {
        self.pointSize = pointSize
        self.baselineOffset = baselineOffset
    }
}

public enum YapKeycapTypography {
    /// Lowercase letters. They sit low in their line box, so they are nudged up.
    public static let lowercase = YapKeycapLabelStyle(pointSize: 25, baselineOffset: -1.5)
    public static let uppercase = YapKeycapLabelStyle(pointSize: 23)
    public static let numeral = YapKeycapLabelStyle(pointSize: 22.5)
    /// `Go`, `Search`, `Done`, and keys that type more than one character.
    public static let function = YapKeycapLabelStyle(pointSize: 16)
    /// `123`, `ABC` and `#+=`, all one size. At 18 pt `123` is 82 by 40 px at 3x, the size
    /// the system keyboard draws it on iOS 27, and its line box centres it on the keycap.
    public static let layerToggle = YapKeycapLabelStyle(pointSize: 18)
    /// The digits of the number pads, and the letters under them.
    public static let keypadDigit = YapKeycapLabelStyle(pointSize: 25, baselineOffset: -5)
    public static let keypadLetters = YapKeycapLabelStyle(pointSize: 10, baselineOffset: 13)
    /// Landscape keys are 34 pt tall instead of 43.
    public static let landscapeScale: CGFloat = 0.88

    /// The style for a keycap that shows `label`.
    public static func style(for key: YapKeySpec, label: String, isLandscape: Bool) -> YapKeycapLabelStyle {
        var style: YapKeycapLabelStyle
        if key.role.isLayerToggle {
            style = layerToggle
        } else if key.role != .character {
            style = function
        } else if key.secondaryLabel != nil {
            style = keypadDigit
        } else if label.count != 1 {
            style = function
        } else if let character = label.first, character.isLetter {
            style = character.isLowercase ? lowercase : uppercase
        } else {
            style = numeral
        }
        if isLandscape {
            style.pointSize = (style.pointSize * landscapeScale * 2).rounded() / 2
            style.baselineOffset *= landscapeScale
        }
        return style
    }

    /// The glyph inside a callout bubble or a cell of the alternate row.
    public static func plateStyle(for label: String, pointSize: CGFloat) -> YapKeycapLabelStyle {
        guard label.count == 1, let character = label.first else {
            return YapKeycapLabelStyle(pointSize: 16)
        }
        let lowers = character.isLetter && character.isLowercase
        return YapKeycapLabelStyle(pointSize: pointSize, baselineOffset: lowers ? -pointSize * 0.06 : 0)
    }

    /// The SF Symbol a function key shows, or nil for a key that shows text.
    ///
    /// - Parameter returnKeyType: the type Return is drawn as. A plain Return shows the
    ///   system's return arrow, as it does on iOS 27; one a field has named (`Go`,
    ///   `Search`, `Send`, `Done`, `Next`, `Join`, `Route`) keeps its word. Nil for a
    ///   caller that only asks about the other keys.
    ///   - voicePhase: what the voice key is doing. The Mic keycap shows it: a microphone
    ///     when a hold dictates right here, an arrow out of the app when a tap first has to
    ///     open Yap, a waveform while it is listening (`YapKeyboardVoicePhase.micKey`).
    public static func symbolName(
        for role: YapKeyRole,
        shiftState: YapShiftState,
        isShiftHeld: Bool,
        returnKeyType: YapReturnKeyType? = nil,
        voicePhase: YapKeyboardVoicePhase = .ready
    ) -> String? {
        switch role {
        case .shift:
            if shiftState == .capsLock { return "capslock.fill" }
            return isShiftHeld || shiftState.isUppercase ? "shift.fill" : "shift"
        case .delete: return "delete.left"
        case .globe: return "globe"
        case .mic: return voicePhase.micKey.symbolName
        case .return: return returnKeyType == .default ? "return" : nil
        default: return nil
        }
    }

    /// The SF Symbol of a key that acts instead of typing, or `nil` for one that says what it
    /// is: `esc`, `tab`, `ctrl` and the marks.
    public static func symbolName(for action: YapKeyAction) -> String? {
        switch action {
        case .arrowLeft: return "arrow.left"
        case .arrowRight: return "arrow.right"
        case .arrowUp: return "arrow.up"
        case .arrowDown: return "arrow.down"
        case .emoji: return "face.smiling"
        case .undo: return "arrow.uturn.backward"
        case .snippet: return "text.badge.plus"
        case .timestamp: return "clock"
        case .escape, .tab, .control, .radialPunctuation: return nil
        }
    }

    public static func symbolPointSize(for role: YapKeyRole) -> CGFloat {
        switch role {
        case .delete: return 21
        case .mic: return 19
        case .return: return 18
        // The keys of a row over the letters are lower than the rest.
        case .blank: return 16
        default: return 20
        }
    }
}

// MARK: - Symbol masks

/// SF Symbols drawn once into small alpha masks. A keycap tints a mask with a plain
/// background color, so changing Shift from outline to filled never redraws a glyph.
/// A dozen entries or so for one look of the deck, each a few kilobytes: the symbols on
/// the keys, and the ones Shift and the microphone turn into, which the renderer draws
/// ahead of need.
@MainActor
final class YapKeycapSymbolCache {
    /// Upper bound on cached alpha masks so changing display scale, bold-text or voice
    /// phases across a long session never grows extension memory unboundedly. The mask
    /// that goes is the one asked for longest ago, so everything the renderer has just
    /// warmed for the deck that is up is still here when a key asks for it.
    static let maxEntries = 32

    private struct Key: Hashable {
        var name: String
        var pointSize: CGFloat
        var weight: UIFont.Weight
        var scale: CGFloat
    }

    /// A key that is drawn asks for its mask here, so a mask that is held costs one
    /// lookup however many are: `YapRecencyCache` searches and shifts nothing.
    private var images = YapRecencyCache<Key, CGImage>(capacity: YapKeycapSymbolCache.maxEntries)
    /// How many masks have ever been drawn. It only goes up, for a test to see that a
    /// tap on Shift drew none.
    private(set) var drawCount = 0
    /// How many masks are held. Never more than `maxEntries`.
    var count: Int { images.count }

    func mask(named name: String, pointSize: CGFloat, weight: UIFont.Weight, scale: CGFloat) -> CGImage? {
        let key = Key(name: name, pointSize: pointSize, weight: weight, scale: scale)
        // Asked for again: the last to go.
        if let cached = images.value(forKey: key) { return cached }
        let configuration = UIImage.SymbolConfiguration(pointSize: pointSize, weight: Self.symbolWeight(weight))
        guard let symbol = UIImage(systemName: name, withConfiguration: configuration) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(scale, 1)
        format.opaque = false
        // Standard 8-bit range avoids 16-bit extended-range backing stores on wide-gamut displays.
        format.preferredRange = .standard
        let rendered = UIGraphicsImageRenderer(size: symbol.size, format: format).image { _ in
            symbol.withTintColor(.black, renderingMode: .alwaysOriginal).draw(at: .zero)
        }
        guard let image = rendered.cgImage else { return nil }
        // When every place is taken, this one takes the mask asked for longest ago.
        images.insert(image, forKey: key)
        drawCount += 1
        return image
    }

    func purge() {
        images.removeAll()
    }

    private static func symbolWeight(_ weight: UIFont.Weight) -> UIImage.SymbolWeight {
        switch weight {
        case .semibold: return .semibold
        case .medium: return .medium
        default: return .regular
        }
    }
}
