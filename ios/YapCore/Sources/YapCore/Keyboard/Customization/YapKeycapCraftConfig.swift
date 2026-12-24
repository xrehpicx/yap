import Foundation

// How the keycaps are made: their color, their shape and their legends, each chosen without
// the others. `nil` everywhere means "as the theme has it", which is how every keyboard was
// before there was a choice.

// MARK: - Shape

public enum YapKeycapProfile: String, CaseIterable, Codable, Identifiable, Sendable {
    case flatGlass
    case sculptedBevel
    case pbtDish
    case hairline
    // A glass pane is not here: one is only proven legible in the colors made for it.
    case machinedMetal
    case lacquerGloss

    public var id: String { rawValue }

    /// How the keycap renderer builds it.
    public var surface: YapKeycapSurfaceStyle {
        switch self {
        case .flatGlass: return .flatGlass
        case .sculptedBevel: return .sculptedBevel
        case .pbtDish: return .pbtDish
        case .hairline: return .hairline
        case .machinedMetal: return .machinedMetal
        case .lacquerGloss: return .lacquerGloss
        }
    }

    /// There is a front wall to print a legend on.
    public var hasFrontWall: Bool { self == .sculptedBevel || self == .pbtDish }
}

// MARK: - Legends

public enum YapLegendStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case centered
    /// On the wall that faces the user, with a bare top.
    case sidePrint
    case cherryTopLeft
    case bottomCenter
    /// In the middle, and fading from each key as it is learned: `YapGraduatedBlankCalculator`.
    case graduatedBlank

    public var id: String { rawValue }

    /// Where the middle of the legend goes on the keycap, 0 to 1 from its top left.
    public var anchor: (x: Double, y: Double) {
        switch self {
        case .centered, .graduatedBlank: return (0.5, 0.5)
        case .sidePrint: return (0.5, 0.93)
        case .cherryTopLeft: return (0.27, 0.28)
        case .bottomCenter: return (0.5, 0.76)
        }
    }

    /// The legend's size against one in the middle of the key.
    public var scale: Double {
        switch self {
        case .centered, .graduatedBlank: return 1
        case .sidePrint: return 0.42
        case .cherryTopLeft: return 0.62
        case .bottomCenter: return 0.6
        }
    }

    /// The style as this shape can have it: a keycap with no front wall is printed along its
    /// near edge instead.
    public func resolved(for profile: YapKeycapProfile) -> YapLegendStyle {
        self == .sidePrint && !profile.hasFrontWall ? .bottomCenter : self
    }
}

public enum YapLegendFontPack: String, CaseIterable, Codable, Identifiable, Sendable {
    case system
    case monospaced
    case rounded
    case serif
    case condensedDIN

    public var id: String { rawValue }

    /// A font by name, for the one that is not a design of the system's own. It is on every
    /// iPhone.
    public var fontName: String? { self == .condensedDIN ? "DINCondensed-Bold" : nil }
    /// DIN Condensed is drawn small for its size.
    public var sizeFactor: Double { self == .condensedDIN ? 1.22 : 1 }
}

/// The small number or mark over a letter.
public enum YapSubLegendDensity: String, CaseIterable, Codable, Identifiable, Sendable {
    case never
    /// While the key is held.
    case onHold
    case always

    public var id: String { rawValue }

    public func isShown(isHeld: Bool) -> Bool {
        switch self {
        case .never: return false
        case .onHold: return isHeld
        case .always: return true
        }
    }
}

public enum YapLegendCaseBehavior: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Capitals whatever Shift is doing, as on a real keyboard.
    case alwaysCapitals
    /// Small letters, and capitals while Shift is on.
    case caseReactive
    /// Small capitals, and full ones while Shift is on.
    case smallCaps

    public var id: String { rawValue }

    public static let smallCapsScale = 0.78

    /// What a letter's keycap says, and how large.
    public func legend(for letter: String, isShifted: Bool) -> (text: String, scale: Double) {
        switch self {
        case .alwaysCapitals: return (YapKeyAlternates.uppercased(letter), 1)
        case .caseReactive: return (isShifted ? YapKeyAlternates.uppercased(letter) : letter, 1)
        case .smallCaps: return (YapKeyAlternates.uppercased(letter), isShifted ? 1 : Self.smallCapsScale)
        }
    }
}

// MARK: - Rows and special keys

/// How far each row leans toward the finger, in degrees. Positive leans back, as the top row
/// of a sculpted keyboard does.
public struct YapRowSculpt: Codable, Equatable, Hashable, Sendable {
    public static let range = -15.0...15.0
    public static let flat = YapRowSculpt()
    /// About what a Cherry set has.
    public static let cherry = YapRowSculpt(top: 9, home: 2, bottom: -5, space: -8)

    public var top: Double
    public var home: Double
    public var bottom: Double
    public var space: Double

    public init(top: Double = 0, home: Double = 0, bottom: Double = 0, space: Double = 0) {
        func held(_ angle: Double) -> Double { YapBounds.clamp(angle, to: Self.range, or: 0) }
        self.top = held(top)
        self.home = held(home)
        self.bottom = held(bottom)
        self.space = held(space)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            top: c.value(.top, or: 0), home: c.value(.home, or: 0),
            bottom: c.value(.bottom, or: 0), space: c.value(.space, or: 0)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case top, home, bottom, space
    }

    /// The lean of a row counted from the first row of letters. Rows over the letters lean as
    /// the first of them does.
    public func tiltDegrees(letterRow row: Int) -> Double {
        switch row {
        case ..<1: return top
        case 1: return home
        case 2: return bottom
        default: return space
        }
    }

    /// Where the light falls across a leaning cap: how much lighter its far edge is, and its
    /// near edge darker, from -1 to 1.
    public func shading(letterRow row: Int) -> Double {
        sin(tiltDegrees(letterRow: row) * .pi / 180) / sin(Self.range.upperBound * .pi / 180)
    }
}

public enum YapArtisanSlot: String, CaseIterable, Codable, Sendable {
    case `return`
    case space
    case mic
}

public enum YapArtisanMaterial: String, CaseIterable, Codable, Sendable {
    case none
    case knurledBrass
    case resin
    case shutterButton
}

/// The one-off keycaps.
public struct YapArtisanKeys: Codable, Equatable, Hashable, Sendable {
    public var `return`: YapArtisanMaterial
    public var space: YapArtisanMaterial
    public var mic: YapArtisanMaterial

    public init(
        return returnKey: YapArtisanMaterial = .none, space: YapArtisanMaterial = .none, mic: YapArtisanMaterial = .none
    ) {
        self.return = returnKey
        self.space = space
        self.mic = mic
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(return: c.value(.return, or: .none), space: c.value(.space, or: .none), mic: c.value(.mic, or: .none))
    }

    private enum CodingKeys: String, CodingKey {
        case `return`, space, mic
    }

    public subscript(slot: YapArtisanSlot) -> YapArtisanMaterial {
        get {
            switch slot {
            case .return: return self.return
            case .space: return space
            case .mic: return mic
            }
        }
        set {
            switch slot {
            case .return: self.return = newValue
            case .space: space = newValue
            case .mic: mic = newValue
            }
        }
    }

    /// The material of a key on the deck. `.none` for one that is never an artisan's.
    public func material(for role: YapKeyRole) -> YapArtisanMaterial {
        switch role {
        case .return: return self.return
        case .space: return space
        case .mic: return mic
        default: return .none
        }
    }
}

/// Three keys in colors of their own, whatever the colorway. What an older Yap kept: read from
/// its data and turned into `YapFunctionKeyCustomization`, and no longer written.
public struct YapEditionAccents: Codable, Equatable, Hashable, Sendable {
    public var action: YapAccentTint?
    public var space: YapAccentTint?
    public var delete: YapAccentTint?

    public init(action: YapAccentTint? = nil, space: YapAccentTint? = nil, delete: YapAccentTint? = nil) {
        self.action = action
        self.space = space
        self.delete = delete
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(action: c.value(.action, or: nil), space: c.value(.space, or: nil), delete: c.value(.delete, or: nil))
    }

    private enum CodingKeys: String, CodingKey {
        case action, space, delete
    }

    /// A keycap of that color, with whichever of black and white reads better on it.
    static func finish(_ tint: YapAccentTint) -> YapKeycapFinish {
        let fill = tint.color
        return YapKeycapFinish(
            fill: fill, pressedFill: YapKeycapDishTop.isPale(fill) ? fill.darkened(0.12) : fill.lightened(0.12),
            legend: .strongest(on: fill)
        )
    }
}

// MARK: - Light and ink

/// What a legend does after its key is pressed.
public enum YapReactiveInk: String, CaseIterable, Codable, Identifiable, Sendable {
    case none
    /// Spreads into the cap, and dries.
    case inkBleed
    /// A filament: on at once, and slow to cool.
    case lampAfterglow
    /// A screen: bright at once, half gone at once, and a long faint tail.
    case phosphorDecay

    public var id: String { rawValue }

    public var duration: TimeInterval {
        switch self {
        case .none: return 0
        case .inkBleed: return 0.42
        case .lampAfterglow: return 0.65
        case .phosphorDecay: return 0.9
        }
    }

    /// How strong it is, 0 to 1, this long after the key went down.
    public func intensity(at elapsed: TimeInterval) -> Double {
        guard elapsed.isFinite, elapsed >= 0, elapsed < duration else { return 0 }
        let t = elapsed / duration
        switch self {
        case .none: return 0
        case .inkBleed: return sin(.pi * pow(t, 0.55))
        case .lampAfterglow: return pow(1 - t, 1.6)
        case .phosphorDecay: return (0.6 * exp(-9 * t) + 0.4 * exp(-2.2 * t)) * (1 - t)
        }
    }
}

/// Light from under the keys while the microphone is live. Only on a dark keyboard: on a
/// light one it would be a stain.
public struct YapUnderglow: Codable, Equatable, Hashable, Sendable {
    public var isEnabled: Bool
    /// The most of it, 0 to 1.
    public var intensity: Double

    public init(isEnabled: Bool = false, intensity: Double = 0.6) {
        self.isEnabled = isEnabled
        self.intensity = YapBounds.clamp(intensity, to: 0...1, or: 0.6)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(isEnabled: c.value(.isEnabled, or: false), intensity: c.value(.intensity, or: 0.6))
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, intensity
    }

    public struct Glow: Equatable, Sendable {
        public var color: YapThemeColor
        public var intensity: Double
    }

    /// The glow at `time`, or `nil` for none.
    ///
    /// - Parameters:
    ///   - level: how loud the voice is, 0 to 1: it lifts the glow while listening.
    ///   - reducesMotion: the glow holds still instead of breathing.
    public func glow(
        phase: YapKeyboardVoicePhase, isDark: Bool, time: TimeInterval, level: Double = 0, reducesMotion: Bool = false
    ) -> Glow? {
        guard isEnabled, isDark, intensity > 0 else { return nil }
        let color: YapThemeColor
        let period: Double
        let floor: Double
        switch phase {
        case .listening: (color, period, floor) = (YapThemeColor(0xFF5A1F), 3.2, 0.55)
        case .connecting: (color, period, floor) = (YapThemeColor(0xF7A531), 1.4, 0.25)
        case .processing: (color, period, floor) = (YapThemeColor(0x4F8DF7), 1.8, 0.35)
        case .ready, .needsWake, .needsFullAccess: return nil
        }
        let breath = reducesMotion || !time.isFinite ? 0.5 : 0.5 - 0.5 * cos(2 * .pi * time / period)
        let voice = phase.isListening ? YapBounds.clamp(level, to: 0...1, or: 0) * 0.3 : 0
        return Glow(color: color, intensity: intensity * min(floor + (1 - floor) * breath + voice, 1))
    }
}

/// The space between keycaps, how round they are and how frosted the tray is.
public struct YapSeamTuning: Codable, Equatable, Hashable, Sendable {
    public static let cornerRadiusRange = 0.0...14.0

    public var keyGap: Double?
    public var cornerRadius: Double?
    /// How much of the tray's own color is laid over the glass, 0 to 1.
    public var frostTint: Double?

    public init(keyGap: Double? = nil, cornerRadius: Double? = nil, frostTint: Double? = nil) {
        self.keyGap = keyGap.map { YapBounds.clamp($0, to: YapKeyLayoutOptions.keyGapRange, or: 6) }
        self.cornerRadius = cornerRadius.map { YapBounds.clamp($0, to: Self.cornerRadiusRange, or: 8) }
        self.frostTint = frostTint.map { YapBounds.clamp($0, to: 0...1, or: 0.5) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            keyGap: c.number(.keyGap, in: YapKeyLayoutOptions.keyGapRange),
            cornerRadius: c.number(.cornerRadius, in: Self.cornerRadiusRange),
            frostTint: c.number(.frostTint, in: 0...1)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case keyGap, cornerRadius, frostTint
    }
}

// MARK: - Space, callouts and the bar

public struct YapEngravedSpacebar: Codable, Equatable, Hashable, Sendable {
    public enum Mode: String, CaseIterable, Codable, Sendable {
        case blank
        case customText
        case language
        /// A hairline that moves with the voice while the microphone is live.
        case liveVUHairline
    }

    public static let maximumTextLength = 24

    public var mode: Mode
    public private(set) var text: String

    public init(mode: Mode = .blank, text: String = "") {
        self.mode = mode
        self.text = Self.engravable(text)
    }

    public mutating func setText(_ text: String) {
        self.text = Self.engravable(text)
    }

    private static func engravable(_ text: String) -> String {
        String(text.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(maximumTextLength))
    }

    /// What is engraved. `nil` for a bare key.
    ///
    /// - Parameter language: the keyboard's, as `en-US`.
    public func legend(language: String, locale: Locale = .current) -> String? {
        switch mode {
        case .blank, .liveVUHairline: return nil
        case .customText: return text.isEmpty ? nil : text
        case .language:
            let code = Locale(identifier: language).language.languageCode?.identifier ?? language
            return Locale(identifier: language).localizedString(forLanguageCode: code)
                ?? locale.localizedString(forLanguageCode: code)
        }
    }

    /// How much of the key's width the hairline takes, 0 to 1. `nil` when there is none.
    public func hairline(level: Double, phase: YapKeyboardVoicePhase) -> Double? {
        guard mode == .liveVUHairline else { return nil }
        guard phase.isListening else { return 0.12 }
        return 0.12 + 0.76 * YapBounds.clamp(level, to: 0...1, or: 0).squareRoot()
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(mode: c.value(.mode, or: .blank), text: c.value(.text, or: ""))
    }

    private enum CodingKeys: String, CodingKey {
        case mode, text
    }
}

/// What rises over a pressed key.
public enum YapKeyCalloutStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case balloon
    case roundLoupe
    case splitFlap
    case nixie
    /// Nothing: the key goes down further instead.
    case noneDeepTravel

    public var id: String { rawValue }
    public var showsCallout: Bool { self != .noneDeepTravel }
    /// How far a pressed keycap goes down, in points.
    public var keyTravel: Double { self == .noneDeepTravel ? 3.5 : 1 }
}

public enum YapSuggestionBarDress: String, CaseIterable, Codable, Identifiable, Sendable {
    case pills
    case underlines
    case embossedLabelMaker

    public var id: String { rawValue }

    /// The words as this dress sets them: a label maker has capitals only.
    public func display(_ text: String) -> String {
        self == .embossedLabelMaker ? text.uppercased() : text
    }
}

/// A tick as a finger that is not typing passes over the two home keys, so it knows where it
/// is without looking.
public struct YapHapticHoming: Equatable, Sendable {
    public static let minimumInterval: TimeInterval = 0.09

    public let keys: Set<String>
    private var lastKey: String?
    private var lastTick: TimeInterval?

    public init(layout: YapKeyboardAlphaLayout = .qwerty) {
        keys = Set(layout.homingKeys)
    }

    /// The finger is over `key`, gliding or moving the cursor. Returns whether to tick: once
    /// as it comes on to a home key, and not again until it has been off it.
    public mutating func moved(over key: String?, at now: TimeInterval) -> Bool {
        let key = key?.lowercased()
        defer { lastKey = key }
        guard let key, key != lastKey, keys.contains(key) else { return false }
        if let lastTick, now - lastTick < Self.minimumInterval { return false }
        lastTick = now
        return true
    }

    public mutating func lifted() {
        lastKey = nil
    }
}

// MARK: - All of it

/// Colorway × shape × legends, and everything else about how the keys look.
public struct YapKeycapCraftConfig: Codable, Equatable, Sendable {
    public static let `default` = YapKeycapCraftConfig()

    /// The colors of this theme, on whatever shape is chosen. `nil` is the keyboard's theme.
    public var colorway: YapKeyboardThemeID?
    public var profile: YapKeycapProfile?
    public var legendStyle: YapLegendStyle?
    public var legendFont: YapLegendFontPack?
    public var subLegends: YapSubLegendDensity?
    public var caseBehavior: YapLegendCaseBehavior?
    public var rowSculpt: YapRowSculpt
    public var artisans: YapArtisanKeys
    public var accents: YapEditionAccents
    /// A look of its own for each of the seven function keys. Goes before `accents`.
    public var functionKeys: YapFunctionKeyCustomization
    public var reactiveInk: YapReactiveInk
    public var underglow: YapUnderglow
    public var seams: YapSeamTuning
    public var spacebar: YapEngravedSpacebar
    public var callout: YapKeyCalloutStyle
    public var suggestionDress: YapSuggestionBarDress
    /// Keys take on a shine where they are pressed most: `YapKeycapPatinaTracker`.
    public var patinaEnabled: Bool
    /// `YapHapticHoming` while gliding or moving the cursor.
    public var hapticHoming: Bool
    /// Nodes bloom on the glide trail at the letters: `YapGlideCandidate.anchors`.
    public var glideTrailNodes: Bool

    public init(
        colorway: YapKeyboardThemeID? = nil,
        profile: YapKeycapProfile? = nil,
        legendStyle: YapLegendStyle? = nil,
        legendFont: YapLegendFontPack? = nil,
        subLegends: YapSubLegendDensity? = nil,
        caseBehavior: YapLegendCaseBehavior? = nil,
        rowSculpt: YapRowSculpt = .flat,
        artisans: YapArtisanKeys = YapArtisanKeys(),
        accents: YapEditionAccents = YapEditionAccents(),
        functionKeys: YapFunctionKeyCustomization = .default,
        reactiveInk: YapReactiveInk = .none,
        underglow: YapUnderglow = YapUnderglow(),
        seams: YapSeamTuning = YapSeamTuning(),
        spacebar: YapEngravedSpacebar = YapEngravedSpacebar(),
        callout: YapKeyCalloutStyle = .balloon,
        suggestionDress: YapSuggestionBarDress = .pills,
        patinaEnabled: Bool = false,
        hapticHoming: Bool = false,
        glideTrailNodes: Bool = false
    ) {
        self.colorway = colorway
        self.profile = profile
        self.legendStyle = legendStyle
        self.legendFont = legendFont
        self.subLegends = subLegends
        self.caseBehavior = caseBehavior
        self.rowSculpt = rowSculpt
        self.artisans = artisans
        self.accents = accents
        self.functionKeys = functionKeys
        self.reactiveInk = reactiveInk
        self.underglow = underglow
        self.seams = seams
        self.spacebar = spacebar
        self.callout = callout
        self.suggestionDress = suggestionDress
        self.patinaEnabled = patinaEnabled
        self.hapticHoming = hapticHoming
        self.glideTrailNodes = glideTrailNodes
    }

    private enum CodingKeys: String, CodingKey {
        case colorway, profile, legendStyle, legendFont, subLegends, caseBehavior, rowSculpt, artisans, accents
        case reactiveInk, underglow, seams, spacebar, callout, suggestionDress, patinaEnabled, hapticHoming
        case glideTrailNodes, functionKeys
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        var accents = c.value(.accents, or: d.accents)
        var functionKeys = c.value(.functionKeys, or: d.functionKeys)
        if !c.contains(.functionKeys) {
            // Saved before there were seven of them: the three accents move over.
            for (key, tint) in [(YapFunctionKey.returnKey, accents.action), (.space, accents.space), (.delete, accents.delete)] {
                if let tint { functionKeys[key] = YapFunctionKeyStyle(color: .custom(hex: tint.hex)) }
            }
            accents = YapEditionAccents()
        }
        self.init(
            colorway: c.value(.colorway, or: d.colorway),
            profile: c.value(.profile, or: d.profile),
            legendStyle: c.value(.legendStyle, or: d.legendStyle),
            legendFont: c.value(.legendFont, or: d.legendFont),
            subLegends: c.value(.subLegends, or: d.subLegends),
            caseBehavior: c.value(.caseBehavior, or: d.caseBehavior),
            rowSculpt: c.value(.rowSculpt, or: d.rowSculpt),
            artisans: c.value(.artisans, or: d.artisans),
            accents: accents,
            functionKeys: functionKeys,
            reactiveInk: c.value(.reactiveInk, or: d.reactiveInk),
            underglow: c.value(.underglow, or: d.underglow),
            seams: c.value(.seams, or: d.seams),
            spacebar: c.value(.spacebar, or: d.spacebar),
            callout: c.value(.callout, or: d.callout),
            suggestionDress: c.value(.suggestionDress, or: d.suggestionDress),
            patinaEnabled: c.value(.patinaEnabled, or: d.patinaEnabled),
            hapticHoming: c.value(.hapticHoming, or: d.hapticHoming),
            glideTrailNodes: c.value(.glideTrailNodes, or: d.glideTrailNodes)
        )
    }

    /// As it always was, but that the function keys are only there where one is styled: a
    /// keyboard nobody touched saves what it always did.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(colorway, forKey: .colorway)
        try c.encodeIfPresent(profile, forKey: .profile)
        try c.encodeIfPresent(legendStyle, forKey: .legendStyle)
        try c.encodeIfPresent(legendFont, forKey: .legendFont)
        try c.encodeIfPresent(subLegends, forKey: .subLegends)
        try c.encodeIfPresent(caseBehavior, forKey: .caseBehavior)
        try c.encode(rowSculpt, forKey: .rowSculpt)
        try c.encode(artisans, forKey: .artisans)
        try c.encode(accents, forKey: .accents)
        try c.encode(reactiveInk, forKey: .reactiveInk)
        try c.encode(underglow, forKey: .underglow)
        try c.encode(seams, forKey: .seams)
        try c.encode(spacebar, forKey: .spacebar)
        try c.encode(callout, forKey: .callout)
        try c.encode(suggestionDress, forKey: .suggestionDress)
        try c.encode(patinaEnabled, forKey: .patinaEnabled)
        try c.encode(hapticHoming, forKey: .hapticHoming)
        try c.encode(glideTrailNodes, forKey: .glideTrailNodes)
        if !functionKeys.isDefault { try c.encode(functionKeys, forKey: .functionKeys) }
    }

    /// The theme as the keyboard draws it with these choices.
    ///
    /// - Parameter theme: the keyboard's own theme, for whatever is not chosen here.
    public func variant(theme: YapKeyboardThemeID, isDark: Bool) -> YapKeyboardThemeVariant {
        applied(to: YapKeyboardTheme.variant(colorway ?? theme, isDark: isDark))
    }

    /// `variant` with the shape, legends, accents and corners chosen here.
    public func applied(to variant: YapKeyboardThemeVariant) -> YapKeyboardThemeVariant {
        var variant = variant
        if let profile { variant.surface = profile.surface }
        if let radius = seams.cornerRadius { variant.cornerRadius = radius }
        if let legendFont { variant.legendDesign = legendFont == .monospaced ? .monospaced : .system }
        if let caseBehavior { variant.printsCapitals = caseBehavior != .caseReactive }
        if let subLegends { variant.showsTopRowNumerals = subLegends == .always }
        // Legends asked for by name are drawn, on a theme that prints none as well.
        if legendStyle != nil { variant.hidesLetterLegends = false }
        if let tint = accents.action {
            variant.action = YapEditionAccents.finish(tint)
            variant.accentsPlainReturn = true
        }
        if let tint = accents.space { variant.space = YapEditionAccents.finish(tint) }
        if let tint = accents.delete { variant.delete = YapEditionAccents.finish(tint) }
        return variant
    }
}
