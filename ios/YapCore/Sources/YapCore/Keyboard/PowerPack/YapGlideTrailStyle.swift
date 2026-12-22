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

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ribbon: return "Ribbon"
        case .ink: return "Ink"
        case .laser: return "Laser"
        case .bead: return "Bead"
        case .spark: return "Spark"
        }
    }

    /// Drawn as one filled outline. The others are drawn mark by mark.
    public var isContinuous: Bool {
        switch self {
        case .ribbon, .ink, .laser: return true
        case .bead, .spark: return false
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
    /// `0xRRGGBB`.
    case custom(hex: UInt32)

    /// The ones to list. `custom` is a color well beside them.
    public static let presets: [YapGlideTrailColor] = [.themeAccent, .monochrome, .ocean, .ember, .aurora, .prism]

    public var title: String {
        switch self {
        case .themeAccent: return "Theme"
        case .monochrome: return "Mono"
        case .ocean: return "Ocean"
        case .ember: return "Ember"
        case .aurora: return "Aurora"
        case .prism: return "Prism"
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
        case .ocean, .ember: return .progress
        case .aurora: return .speed
        case .prism: return .distance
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

public struct YapGlideTrailStyle: Codable, Hashable, Sendable {
    public var shape: YapGlideTrailShape
    public var color: YapGlideTrailColor
    public var width: YapGlideTrailWidth

    /// The trail Yap Keyboard always had.
    public static let `default` = YapGlideTrailStyle()

    public init(
        shape: YapGlideTrailShape = .ribbon, color: YapGlideTrailColor = .themeAccent, width: YapGlideTrailWidth = .medium
    ) {
        self.shape = shape
        self.color = color
        self.width = width
    }

    /// What cannot be read is its default, without costing the others.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shape = (try? c.decodeIfPresent(YapGlideTrailShape.self, forKey: .shape)) ?? .ribbon
        color = (try? c.decodeIfPresent(YapGlideTrailColor.self, forKey: .color)) ?? .themeAccent
        width = (try? c.decodeIfPresent(YapGlideTrailWidth.self, forKey: .width)) ?? .medium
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
            return Self.legible(stops[lower].mixed(with: stops[upper], place - Double(lower)), on: ground)
        }
    }

    private static func legible(_ color: YapThemeColor, on cap: YapThemeColor) -> YapThemeColor {
        let away = YapThemeColor.strongest(on: cap)
        var step = 0
        var ink = color
        while ink.contrast(against: cap) < YapKeyboardLegibility.symbol, step < 50 {
            step += 1
            ink = color.mixed(with: away, Double(step) / 50)
        }
        return ink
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
