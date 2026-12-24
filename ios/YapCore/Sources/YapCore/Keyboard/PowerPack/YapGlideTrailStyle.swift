import CoreGraphics
import Foundation

// What the trail behind a gliding finger looks like: its shape, its color and its width.
// Where it goes is `YapGlideTrailGeometry`.

public enum YapGlideTrailShape: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Widest under the finger and thinning to nothing: the one Yap Keyboard always had.
    case ribbon
    /// A pen's line: broad where the finger is slow, fine where it is fast.
    case ink
    /// A crisp line with a glow around it.
    case laser
    /// Dots, evenly spaced along the path.
    case bead
    /// Dashes that pulse toward the finger.
    case spark
    /// A thread of ink, a point and a quarter wide.
    case hairline
    /// Breath on glass: wide, barely there, and gone at once.
    case mist
    /// Tiny beads, far apart, that go out one after the other.
    case whisperDots
    /// Next to nothing: a soft touch of light where the finger is, and no line behind it.
    case keyWake
    /// A matte pencil stroke, never quite the same width twice.
    case graphite
    /// A broad pen held at 40°: thick across the nib, a hair along it.
    case nib
    /// Slanted thread, evenly spaced, that lies still.
    case stitch
    /// A round head, a tail that thins fast, and sparks that fall away from it.
    case comet
    /// Beads of liquid metal joined by necks, with a highlight.
    case mercury
    /// A glass tube of even width with a white-hot middle and a glow.
    case neon
    /// Squares on a grid, going out in four steps.
    case pixel
    /// A broad dry stroke with a ragged edge, and dust beside it.
    case chalk
    /// A thin line with a wave running along it toward the finger.
    case pulse

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ribbon: return "Ribbon"
        case .ink: return "Ink"
        case .laser: return "Laser"
        case .bead: return "Bead"
        case .spark: return "Spark"
        case .hairline: return "Hairline"
        case .mist: return "Mist"
        case .whisperDots: return "Whisper Dots"
        case .keyWake: return "Key Wake"
        case .graphite: return "Graphite"
        case .nib: return "Nib"
        case .stitch: return "Stitch"
        case .comet: return "Comet"
        case .mercury: return "Mercury"
        case .neon: return "Neon"
        case .pixel: return "Pixel"
        case .chalk: return "Chalk"
        case .pulse: return "Pulse"
        }
    }

    /// Drawn as one filled outline. The others are drawn mark by mark.
    public var isContinuous: Bool {
        switch self {
        case .ribbon, .ink, .laser, .hairline, .mist, .keyWake, .graphite, .nib, .comet, .mercury, .neon, .chalk, .pulse:
            return true
        case .bead, .spark, .whisperDots, .stitch, .pixel: return false
        }
    }

    /// Dots, dashes or squares are drawn as well as an outline, or instead of one.
    public var hasMarks: Bool {
        switch self {
        case .bead, .spark, .whisperDots, .stitch, .comet, .pixel, .chalk: return true
        default: return false
        }
    }

    /// What `YapGlideTrailGeometry.core` holds for a shape.
    public enum CoreKind: Sendable {
        case none
        /// The crisp line that is drawn in place of the outline, whose glow is around it.
        case line
        /// Light laid over the outline.
        case highlight
    }

    public var coreKind: CoreKind {
        switch self {
        case .laser: return .line
        case .mercury, .neon: return .highlight
        default: return .none
        }
    }

    /// Its marks are squares.
    public var marksAreSquare: Bool { self == .pixel }

    /// Its marks go out one after the other, each in a few steps of strength.
    public var fadesMarkByMark: Bool { self == .whisperDots || self == .pixel }

    /// The light laid over a trail with a highlight: white on metal, and on a tube its own
    /// color, white-hot. `nil` for a shape without one.
    ///
    /// - Parameter ink: the trail's color under the finger.
    public func highlight(over ink: YapThemeColor, onLightCaps: Bool) -> YapThemeColor? {
        switch self {
        case .mercury: return YapThemeColor.white.opacity(onLightCaps ? 0.62 : 0.50)
        case .neon: return ink.lightened(0.78).opacity(0.95)
        default: return nil
        }
    }

    /// One of the quiet ones. They never glow, not even on open glass, where the others do.
    public var isMinimal: Bool { opacityRange != nil }

    /// The faintest and the strongest a quiet shape is ever drawn. `YapGlideTrailPhysics.opacity`
    /// moves it between the two, so none of them can be turned up into a loud one. `nil` for
    /// the other shapes, which are drawn at the opacity they are given.
    public var opacityRange: ClosedRange<Double>? {
        switch self {
        case .ribbon, .ink, .laser, .bead, .spark, .nib, .stitch, .comet, .mercury, .neon, .pixel, .chalk, .pulse:
            return nil
        case .hairline: return 0.32...0.45
        case .mist: return 0.14...0.22
        case .whisperDots: return 0.30...0.48
        case .keyWake: return 0.08...0.14
        case .graphite: return 0.36...0.54
        }
    }

    /// How far its edge is softened, in points. Nothing for a shape with a crisp one.
    public var edgeSoftness: CGFloat {
        switch self {
        case .mist: return 4
        case .keyWake: return 5
        default: return 0
        }
    }

    /// How much of the trail's time a shape uses: the ones that are to be gone at once use less.
    var decayScale: Double {
        switch self {
        case .mist, .whisperDots: return 0.8
        case .keyWake: return 0.4
        default: return 1
        }
    }
}

public enum YapGlideTrailWidth: String, CaseIterable, Codable, Identifiable, Sendable {
    case thin
    case medium
    case bold

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .thin: return "Thin"
        case .medium: return "Medium"
        case .bold: return "Bold"
        }
    }

    /// Half the trail's width under the finger, in points. Medium is what it always was.
    public var headHalfWidth: CGFloat {
        switch self {
        case .thin: return 3
        case .medium: return 4.5
        case .bold: return 6.5
        }
    }
}

public enum YapGlideTrailColor: Hashable, Sendable {
    /// The keyboard theme's own trail color.
    case themeAccent
    /// Black on light keys, white on dark ones.
    case monochrome
    case ocean
    case ember
    /// Green while the finger is slow, through blue to violet as it speeds up.
    case aurora
    /// Pale colors that change along the path, as on a soap bubble.
    case prism
    /// Deep leaf at the tail, whisked froth under the finger.
    case matcha
    /// Leaf that catches the light every 180 points.
    case goldLeaf
    /// One red, from dried lacquer to wet.
    case vermilion
    /// Deep blossom while the finger is slow, a pale petal when it is fast.
    case sakura
    /// A green tube: hot under the finger, afterglow behind.
    case phosphor
    /// Deep ice while the finger is slow, white when it is fast.
    case glacier
    /// Indigo while the finger is slow, a UV lilac when it is fast.
    case ultraviolet
    /// Iron-gall ink: blue-black where it is wet, sepia where it has dried.
    case paperInk
    /// `0xRRGGBB`.
    case custom(hex: UInt32)

    /// The ones to list. `custom` is a color well beside them.
    public static let presets: [YapGlideTrailColor] = [
        .themeAccent, .monochrome, .ocean, .ember, .aurora, .prism,
        .matcha, .goldLeaf, .vermilion, .sakura, .phosphor, .glacier, .ultraviolet, .paperInk
    ]

    public var title: String {
        switch self {
        case .themeAccent: return "Theme"
        case .monochrome: return "Mono"
        case .ocean: return "Ocean"
        case .ember: return "Ember"
        case .aurora: return "Aurora"
        case .prism: return "Prism"
        case .matcha: return "Matcha"
        case .goldLeaf: return "Gold Leaf"
        case .vermilion: return "Vermilion"
        case .sakura: return "Sakura"
        case .phosphor: return "Phosphor"
        case .glacier: return "Glacier"
        case .ultraviolet: return "Ultraviolet"
        case .paperInk: return "Paper Ink"
        case .custom: return "Custom"
        }
    }

    /// What a place along the trail has its color from.
    public enum Variation: Sendable {
        case none
        /// From the tail to the finger.
        case progress
        /// How fast the finger was there.
        case speed
        /// How far along the whole path it is, round and round.
        case distance
    }

    public var variation: Variation {
        switch self {
        case .themeAccent, .monochrome, .custom: return .none
        case .ocean, .ember, .matcha, .vermilion, .phosphor, .paperInk: return .progress
        case .aurora, .sakura, .glacier, .ultraviolet: return .speed
        case .prism, .goldLeaf: return .distance
        }
    }

    /// The colors it goes through, evenly spaced.
    func stops(accent: YapThemeColor, isDark: Bool) -> [YapThemeColor] {
        switch self {
        case .themeAccent: return [accent.opacity(1)]
        case .monochrome: return [isDark ? .white : .black]
        case .ocean: return [YapThemeColor(0x0B5FA5), YapThemeColor(0x1496C8), YapThemeColor(0x2CC4C9)]
        case .ember: return [YapThemeColor(0xB3261E), YapThemeColor(0xF0592A), YapThemeColor(0xF7A531)]
        case .aurora: return [YapThemeColor(0x2BB58A), YapThemeColor(0x3A8DDE), YapThemeColor(0x9B5DE5)]
        case .prism:
            // The first again at the end: it goes round.
            return [
                YapThemeColor(0x7FA8E8), YapThemeColor(0xB59AE6), YapThemeColor(0xE59AC0),
                YapThemeColor(0xE8BE8A), YapThemeColor(0x8FD0B0), YapThemeColor(0x7FA8E8)
            ]
        case .matcha: return [YapThemeColor(0x2F5D34), YapThemeColor(0x6FA04B), YapThemeColor(0xB9D27A)]
        case .goldLeaf:
            // Round it goes as well, from shade to shade.
            return [
                YapThemeColor(0x8A6A1E), YapThemeColor(0xD9B25C), YapThemeColor(0xF6E3A1), YapThemeColor(0xC89B3C),
                YapThemeColor(0x8A6A1E)
            ]
        case .vermilion: return [YapThemeColor(0x7A1710), YapThemeColor(0xC4301C), YapThemeColor(0xF0553A)]
        case .sakura: return [YapThemeColor(0xC2577A), YapThemeColor(0xF08CAE), YapThemeColor(0xF9D3DF)]
        case .phosphor: return [YapThemeColor(0x0F5A2A), YapThemeColor(0x33D45B), YapThemeColor(0xB6FFC4)]
        case .glacier: return [YapThemeColor(0x1C8FB5), YapThemeColor(0x7FD6EA), YapThemeColor(0xE6FAFF)]
        case .ultraviolet: return [YapThemeColor(0x3A0CA3), YapThemeColor(0x7209B7), YapThemeColor(0xD0A6FF)]
        case .paperInk: return [YapThemeColor(0x8A6238), YapThemeColor(0x4A3F5C), YapThemeColor(0x1C2B5E)]
        case .custom(let hex): return [YapThemeColor(hex & 0xFF_FFFF)]
        }
    }
}

/// Stored as one word, or `#RRGGBB`. A word a later Yap adds is the theme's color here.
extension YapGlideTrailColor: Codable {
    public init(storageValue: String) {
        if storageValue.hasPrefix("#"), storageValue.utf8.count == 7,
           let hex = UInt32(storageValue.dropFirst(), radix: 16) {
            self = .custom(hex: hex)
        } else {
            self = Self.presets.first { $0.storageValue == storageValue } ?? .themeAccent
        }
    }

    public var storageValue: String {
        switch self {
        case .themeAccent: return "themeAccent"
        case .monochrome: return "monochrome"
        case .ocean: return "ocean"
        case .ember: return "ember"
        case .aurora: return "aurora"
        case .prism: return "prism"
        case .matcha: return "matcha"
        case .goldLeaf: return "goldLeaf"
        case .vermilion: return "vermilion"
        case .sakura: return "sakura"
        case .phosphor: return "phosphor"
        case .glacier: return "glacier"
        case .ultraviolet: return "ultraviolet"
        case .paperInk: return "paperInk"
        case .custom(let hex): return "#" + String(format: "%06X", hex & 0xFF_FFFF)
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(storageValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storageValue)
    }
}

/// How present a trail is, how long it stays and how it thins out. Every value is kept inside
/// its range, whatever it is set to.
public struct YapGlideTrailPhysics: Codable, Hashable, Sendable {
    public static let opacityRange: ClosedRange<Double> = 0.15...1
    public static let decayRange: ClosedRange<Double> = 0.12...0.70
    public static let taperRange: ClosedRange<Double> = 0...1

    /// 1 is all a shape has to give.
    public var opacity: Double {
        didSet { opacity = Self.kept(opacity, in: Self.opacityRange, or: oldValue) }
    }
    /// How long a point stays part of the trail.
    public var decaySeconds: Double {
        didSet { decaySeconds = Self.kept(decaySeconds, in: Self.decayRange, or: oldValue) }
    }
    /// 0 keeps the trail as wide at its tail as under the finger, and 1 thins it evenly to nothing.
    public var taper: Double {
        didSet { taper = Self.kept(taper, in: Self.taperRange, or: oldValue) }
    }

    /// The trail Yap Keyboard always had.
    public static let `default` = YapGlideTrailPhysics()
    /// Fainter, sooner gone, and finer at the tail.
    public static let subtle = YapGlideTrailPhysics(opacity: 0.4, decaySeconds: 0.14, taper: 0.8)

    public init(
        opacity: Double = 1, decaySeconds: Double = YapGlideTrailGeometry.defaultLifetime, taper: Double = 0.5
    ) {
        self.opacity = Self.kept(opacity, in: Self.opacityRange, or: 1)
        self.decaySeconds = Self.kept(decaySeconds, in: Self.decayRange, or: YapGlideTrailGeometry.defaultLifetime)
        self.taper = Self.kept(taper, in: Self.taperRange, or: 0.5)
    }

    /// What cannot be read is its default, without costing the others.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            opacity: (try? c.decodeIfPresent(Double.self, forKey: .opacity)) ?? 1,
            decaySeconds: (try? c.decodeIfPresent(Double.self, forKey: .decaySeconds)) ?? YapGlideTrailGeometry.defaultLifetime,
            taper: (try? c.decodeIfPresent(Double.self, forKey: .taper)) ?? 0.5
        )
    }

    private static func kept(_ value: Double, in range: ClosedRange<Double>, or fallback: Double) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
    }
}

public struct YapGlideTrailStyle: Codable, Hashable, Sendable {
    public var shape: YapGlideTrailShape
    public var color: YapGlideTrailColor
    public var width: YapGlideTrailWidth
    public var physics: YapGlideTrailPhysics

    /// The trail Yap Keyboard always had.
    public static let `default` = YapGlideTrailStyle()
    /// The quiet one to start from.
    public static let subtle = YapGlideTrailStyle(shape: .hairline, physics: .subtle)

    public init(
        shape: YapGlideTrailShape = .ribbon, color: YapGlideTrailColor = .themeAccent,
        width: YapGlideTrailWidth = .medium, physics: YapGlideTrailPhysics = .default
    ) {
        self.shape = shape
        self.color = color
        self.width = width
        self.physics = physics
    }

    /// How strongly the whole trail is drawn, 0 to 1.
    public var renderedOpacity: Double {
        guard let range = shape.opacityRange else { return physics.opacity }
        let full = YapGlideTrailPhysics.opacityRange
        let place = (physics.opacity - full.lowerBound) / (full.upperBound - full.lowerBound)
        return range.lowerBound + place * (range.upperBound - range.lowerBound)
    }

    /// How long a point stays part of this trail.
    public var lifetime: TimeInterval { physics.decaySeconds * shape.decayScale }

    /// Half the trail's width under the finger, in points. The quiet shapes have widths of
    /// their own: a hairline is one at every width.
    public var headHalfWidth: CGFloat {
        func pick(_ thin: CGFloat, _ medium: CGFloat, _ bold: CGFloat) -> CGFloat {
            switch width {
            case .thin: return thin
            case .medium: return medium
            case .bold: return bold
            }
        }
        switch shape {
        case .ribbon, .ink, .laser, .bead, .spark: return width.headHalfWidth
        case .hairline: return pick(0.5, 0.625, 0.8)
        case .mist: return pick(6, 8, 11)
        case .whisperDots: return pick(1, 1.25, 1.5)
        case .keyWake: return pick(8, 9.5, 11)
        case .graphite: return pick(1, 1.4, 2)
        case .nib: return pick(3.2, 4.6, 6.4)
        case .stitch: return pick(0.9, 1.15, 1.5)
        case .comet: return pick(3.4, 4.8, 6.6)
        case .mercury: return pick(3.6, 5.2, 7)
        case .neon: return pick(2.6, 3.6, 5)
        case .pixel: return pick(2.5, 3.5, 4.5)
        case .chalk: return pick(4.2, 5.6, 7.4)
        case .pulse: return pick(0.9, 1.2, 1.6)
        }
    }

    /// What cannot be read is its default, without costing the others.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shape = (try? c.decodeIfPresent(YapGlideTrailShape.self, forKey: .shape)) ?? .ribbon
        color = (try? c.decodeIfPresent(YapGlideTrailColor.self, forKey: .color)) ?? .themeAccent
        width = (try? c.decodeIfPresent(YapGlideTrailWidth.self, forKey: .width)) ?? .medium
        physics = (try? c.decodeIfPresent(YapGlideTrailPhysics.self, forKey: .physics)) ?? .default
    }
}

/// A trail color worked out for the keyboard it is drawn on. Made once for a theme and an
/// appearance; asking it for a color while a finger moves is a look into a table.
public struct YapGlideTrailPalette: Equatable, Sendable {
    /// How many steps a gradient is drawn in. Turn each into a `CGColor` once.
    public static let steps = 32

    /// One color, or `steps` of them.
    public let ramp: [YapThemeColor]
    public let variation: YapGlideTrailColor.Variation

    /// - Parameters:
    ///   - accent: the theme's trail color, from `YapKeyboardThemeVariant.glideTrail`.
    ///   - cap: the letter keys' color as it is drawn. Every color is moved toward black or
    ///     white as far as it takes to be seen on it, 3 to 1, and no further.
    public init(color: YapGlideTrailColor, accent: YapThemeColor, cap: YapThemeColor, isDark: Bool) {
        let ground = cap.opacity(1)
        let stops = color.stops(accent: accent, isDark: isDark)
        variation = color.variation
        let count = stops.count > 1 ? Self.steps : 1
        ramp = (0..<count).map { step in
            let place = count > 1 ? Double(step) / Double(count - 1) * Double(stops.count - 1) : 0
            let lower = min(Int(place), stops.count - 1)
            let upper = min(lower + 1, stops.count - 1)
            return YapKeycapInk.legible(
                stops[lower].mixed(with: stops[upper], place - Double(lower)), on: ground, ratio: YapKeyboardLegibility.symbol
            )
        }
    }

    /// Which color of `ramp` a node has.
    public func index(for node: YapGlideTrailNode) -> Int {
        index(progress: node.progress, speed: node.speed, distance: node.distance)
    }

    /// The same for a place given by what a node would say of it.
    public func index(progress: CGFloat, speed: CGFloat, distance: CGFloat) -> Int {
        guard ramp.count > 1 else { return 0 }
        let place: CGFloat
        switch variation {
        case .none: return 0
        case .progress: place = progress
        case .speed: place = speed
        case .distance:
            // Once round every 180 points: about five keys.
            let turns = distance / 180
            place = turns - turns.rounded(.down)
        }
        guard place.isFinite else { return 0 }
        return Int((min(max(place, 0), 1) * CGFloat(ramp.count - 1)).rounded())
    }

    public func color(for node: YapGlideTrailNode) -> YapThemeColor {
        ramp[index(for: node)]
    }
}

// MARK: - A Theme's Own Trail

public extension YapKeyboardTheme {
    /// The trail that goes with `themeID`. The sixteen older themes have `.default`.
    static func signatureTrail(for themeID: YapKeyboardThemeID) -> YapGlideTrailStyle {
        func trail(
            _ shape: YapGlideTrailShape, _ color: YapGlideTrailColor, _ width: YapGlideTrailWidth = .medium,
            decay: Double = YapGlideTrailGeometry.defaultLifetime, taper: Double = 0.5
        ) -> YapGlideTrailStyle {
            YapGlideTrailStyle(
                shape: shape, color: color, width: width, physics: YapGlideTrailPhysics(decaySeconds: decay, taper: taper)
            )
        }
        switch themeID {
        case .systemGlass, .glassBlank, .phantomGlass, .porcelainSculpt, .bramsOrange, .blank, .atelierBraun, .hhkbClassic,
             .leicaNoctilux, .editorialPaper, .matchaBotanical, .nordicSlate, .kyotoClay, .draftsmanMono, .graphiteBrass,
             .swissGrid:
            return .default
        case .fieldSynth: return trail(.pulse, .themeAccent, decay: 0.22)
        case .drumMachine: return trail(.pixel, .ember, decay: 0.28)
        case .cassetteBlue: return trail(.ribbon, .ocean)
        case .instantFilm: return trail(.ribbon, .prism)
        case .yellowBox: return trail(.comet, .ember, decay: 0.22, taper: 0.7)
        case .pocketConsole: return trail(.pixel, .phosphor, decay: 0.28)
        case .amberCRT: return trail(.neon, .themeAccent, .thin, decay: 0.20)
        case .ePaper: return trail(.nib, .paperInk, .thin, decay: 0.26)
        case .valentine: return trail(.spark, .vermilion)
        case .seafoam: return trail(.ink, .themeAccent)
        case .titanium: return trail(.mercury, .monochrome, decay: 0.24)
        case .espressoLeather: return trail(.stitch, .themeAccent, decay: 0.30)
        case .risoPrint: return trail(.chalk, .sakura, decay: 0.24)
        case .urushi: return trail(.nib, .goldLeaf, decay: 0.26)
        case .chalkboard: return trail(.chalk, .themeAccent, .bold, decay: 0.30, taper: 0.4)
        case .bauhaus: return trail(.bead, .themeAccent)
        case .smokedSapphire: return trail(.mercury, .ocean, decay: 0.24)
        case .glacier: return trail(.comet, .glacier, decay: 0.22, taper: 0.7)
        case .atomicViolet: return trail(.neon, .ultraviolet, decay: 0.20)
        case .apothecary: return trail(.hairline, .goldLeaf)
        }
    }

    /// The trail as it is drawn on `theme`: its shape, width and physics, and its color.
    ///
    /// - Parameters:
    ///   - chosen: the user's own trail.
    ///   - followsTheme: the user has never changed it, or has put it back.
    ///   - color: "Swipe Trail Color". Its "Theme" means the theme's trail color, and any other
    ///     pick stands on whatever shape is drawn.
    static func trail(
        chosen: YapGlideTrailStyle, followsTheme: Bool, on theme: YapKeyboardThemeID, color: YapGlideTrailColor
    ) -> (style: YapGlideTrailStyle, color: YapGlideTrailColor) {
        guard followsTheme else { return (chosen, color) }
        let signature = signatureTrail(for: theme)
        return (signature, color == .themeAccent ? signature.color : color)
    }
}
