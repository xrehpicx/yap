import Foundation

// A look of its own for each key that does something other than type: which keys there are,
// where a key's color comes from, how its cap is made from that color, and how all of it is
// kept. What comes out on the deck is worked out in `YapKeycapInk`.

// MARK: - Which Key

/// The seven keys that do something other than type a character.
public enum YapFunctionKey: String, CaseIterable, Codable, Identifiable, Sendable {
    case shift, mode, globe, mic, space, returnKey, delete

    public var id: String { rawValue }

    /// The kind of cap it wears when nothing says otherwise.
    public var role: YapKeycapRoleStyle {
        switch self {
        case .shift, .mode, .globe, .mic: return .modifier
        case .space: return .space
        case .returnKey: return .action
        case .delete: return .delete
        }
    }

    public var title: String {
        switch self {
        case .shift: return "Shift"
        case .mode: return "123"
        case .globe: return "Globe"
        case .mic: return "Microphone"
        case .space: return "Space"
        case .returnKey: return "Return"
        case .delete: return "Delete"
        }
    }

    /// The SF Symbol for it in Settings. `nil` for the one that says its name: 123.
    public var symbolName: String? {
        switch self {
        case .shift: return "shift"
        case .mode: return nil
        case .globe: return "globe"
        case .mic: return "mic"
        case .space: return "space"
        case .returnKey: return "return"
        case .delete: return "delete.left"
        }
    }

    /// `nil` for a key that types, and for the keys of a row over the letters. An emoji key
    /// stands where Globe would, and follows it.
    public init?(role: YapKeyRole, action: YapKeyAction? = nil) {
        if action == .emoji {
            self = .globe
            return
        }
        guard action == nil else { return nil }
        switch role {
        case .shift: self = .shift
        case .layerToggle: self = .mode
        case .globe: self = .globe
        case .mic: self = .mic
        case .space: self = .space
        case .return: self = .returnKey
        case .delete: self = .delete
        case .character, .blank: return nil
        }
    }
}

// MARK: - Which Color

/// Colors to pick for a key without a color well. Each has a Light and a Dark, so it sits
/// right on either.
public enum YapKeycapSwatch: String, CaseIterable, Codable, Identifiable, Sendable {
    case vermilion, cobalt, matcha, brass, signalYellow, rose, obsidian, chalk, smokedGlass, terracotta, mint, violet

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .vermilion: return "Vermilion"
        case .cobalt: return "Cobalt"
        case .matcha: return "Matcha"
        case .brass: return "Brass"
        case .signalYellow: return "Signal Yellow"
        case .rose: return "Rose"
        case .obsidian: return "Obsidian"
        case .chalk: return "Chalk"
        case .smokedGlass: return "Smoked Glass"
        case .terracotta: return "Terracotta"
        case .mint: return "Mint"
        case .violet: return "Violet"
        }
    }

    public func color(isDark: Bool) -> YapThemeColor {
        let pair: (light: UInt32, dark: UInt32)
        switch self {
        case .vermilion: pair = (0xE2432A, 0xD9401F)
        case .cobalt: pair = (0x1F5FD6, 0x3B7BF0)
        case .matcha: pair = (0x6F8F3F, 0x8FAE55)
        case .brass: pair = (0xB08D3C, 0xC9A35E)
        case .signalYellow: pair = (0xF2C200, 0xE8B800)
        case .rose: pair = (0xE86A8E, 0xE77A9A)
        case .obsidian: pair = (0x1B1B1E, 0x0E0E10)
        case .chalk: pair = (0xF2EFE8, 0xE6E2D8)
        case .smokedGlass: pair = (0x5B5F66, 0x3A3D43)
        case .terracotta: pair = (0xB5532F, 0xC8623A)
        case .mint: pair = (0x8FD9B6, 0x7CCBA6)
        case .violet: pair = (0x7A4DE0, 0x8C63F0)
        }
        return YapThemeColor(isDark ? pair.dark : pair.light)
    }
}

/// Where a key's color comes from.
///
/// Stored as one word: `theme`, `theme:leicaNoctilux`, `swatch:brass` or `#RRGGBB`. A theme or
/// a swatch this build does not know reads as `theme`.
public enum YapFunctionKeyColor: Hashable, Sendable {
    /// The keyboard's theme. The default.
    case theme
    /// Another theme's cap for the same key.
    case borrowed(YapKeyboardThemeID)
    case swatch(YapKeycapSwatch)
    /// `0xRRGGBB`.
    case custom(hex: UInt32)
}

extension YapFunctionKeyColor: Codable {
    private static let themePrefix = "theme:"
    private static let swatchPrefix = "swatch:"

    public init(storageValue: String) {
        if storageValue.hasPrefix(Self.themePrefix),
           let theme = YapKeyboardThemeID(rawValue: String(storageValue.dropFirst(Self.themePrefix.count))) {
            self = .borrowed(theme)
        } else if storageValue.hasPrefix(Self.swatchPrefix),
                  let swatch = YapKeycapSwatch(rawValue: String(storageValue.dropFirst(Self.swatchPrefix.count))) {
            self = .swatch(swatch)
        } else if storageValue.hasPrefix("#"), storageValue.utf8.count == 7,
                  let hex = UInt32(storageValue.dropFirst(), radix: 16) {
            self = .custom(hex: hex)
        } else {
            self = .theme
        }
    }

    public var storageValue: String {
        switch self {
        case .theme: return "theme"
        case .borrowed(let theme): return Self.themePrefix + theme.rawValue
        case .swatch(let swatch): return Self.swatchPrefix + swatch.rawValue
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

// MARK: - Which Finish

/// How the cap is made from that color.
public enum YapFunctionKeyFinish: String, CaseIterable, Codable, Identifiable, Sendable {
    /// The color as the cap, on the theme's own kind of keycap.
    case themeDefault
    /// The color as a solid cap. With no color chosen, the theme's accent.
    case accentFill
    /// The theme's function cap with the color let into it.
    case tintedGlass
    /// The tray's color with a line of the color round it, and the legend in the color.
    case outline
    /// A near-black cap that keeps a little of the color, with a light legend.
    case contrastDark
    /// A near-white cap that keeps a little of the color, with a dark legend.
    case contrastLight

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .themeDefault: return "Theme"
        case .accentFill: return "Fill"
        case .tintedGlass: return "Glass"
        case .outline: return "Outline"
        case .contrastDark: return "Dark"
        case .contrastLight: return "Light"
        }
    }
}

// MARK: - One Key, and All of Them

public struct YapFunctionKeyStyle: Codable, Hashable, Sendable {
    public var color: YapFunctionKeyColor
    public var finish: YapFunctionKeyFinish

    public static let matchTheme = YapFunctionKeyStyle()

    public var isMatchTheme: Bool { self == .matchTheme }

    public init(color: YapFunctionKeyColor = .theme, finish: YapFunctionKeyFinish = .themeDefault) {
        self.color = color
        self.finish = finish
    }

    /// The style with `swatch` as its color. Smoked Glass is there to be seen through, so it
    /// brings the glass along where no finish was chosen.
    public func picking(_ swatch: YapKeycapSwatch) -> YapFunctionKeyStyle {
        YapFunctionKeyStyle(
            color: .swatch(swatch), finish: swatch == .smokedGlass && finish == .themeDefault ? .tintedGlass : finish
        )
    }

    /// What cannot be read is the theme's, without costing the other half.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(color: c.value(.color, or: .theme), finish: c.value(.finish, or: .themeDefault))
    }

    private enum CodingKeys: String, CodingKey {
        case color, finish
    }
}

/// The seven keys' looks. Kept with the keyboard and not with a theme: a vermilion Delete is
/// still vermilion when the theme changes.
public struct YapFunctionKeyCustomization: Codable, Equatable, Hashable, Sendable {
    public static let `default` = YapFunctionKeyCustomization()

    /// Only the keys that are not the theme's.
    private var styles: [YapFunctionKey: YapFunctionKeyStyle] = [:]

    public init(_ styles: [YapFunctionKey: YapFunctionKeyStyle] = [:]) {
        self.styles = styles.filter { !$0.value.isMatchTheme }
    }

    public subscript(key: YapFunctionKey) -> YapFunctionKeyStyle {
        get { styles[key] ?? .matchTheme }
        set { styles[key] = newValue.isMatchTheme ? nil : newValue }
    }

    public var isDefault: Bool { styles.isEmpty }

    /// In the order of `YapFunctionKey.allCases`.
    public var customizedKeys: [YapFunctionKey] { YapFunctionKey.allCases.filter { styles[$0] != nil } }

    /// "Reset Key".
    public mutating func reset(_ key: YapFunctionKey) { styles[key] = nil }

    /// "Reset", for all seven.
    public mutating func resetAll() { styles.removeAll() }

    // MARK: Storage

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    /// A key this build does not know is skipped, and one that cannot be read is the theme's.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        for key in YapFunctionKey.allCases {
            self[key] = c.value(Key(stringValue: key.rawValue), or: .matchTheme)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        for key in customizedKeys { try c.encode(self[key], forKey: Key(stringValue: key.rawValue)) }
    }
}
