import Foundation

// Sets: a hardware deck, and the sound pack, keyboard theme and keyboard feel that go with it.
//
// Choosing a deck brings its companions along. Each of the three can be chosen separately
// instead, which detaches that one and leaves the others following the deck.

/// A deck with everything that goes with it.
public struct YapHardwareSet: Equatable, Sendable, Identifiable {
    public let deck: YapHardwareDeckStyle
    public let soundPack: YapSoundPack
    public let keyboardTheme: YapKeyboardThemeID
    public let feelPreset: YapKeyboardFeelPreset

    public var id: String { deck.rawValue }
    public var soundPackID: String { soundPack.rawValue }
    public var keyboardThemeID: String { keyboardTheme.rawValue }

    public init(
        deck: YapHardwareDeckStyle,
        soundPack: YapSoundPack,
        keyboardTheme: YapKeyboardThemeID,
        feelPreset: YapKeyboardFeelPreset
    ) {
        self.deck = deck
        self.soundPack = soundPack
        self.keyboardTheme = keyboardTheme
        self.feelPreset = feelPreset
    }

    /// The curated set of each deck.
    ///
    /// Monolith is the default deck, and its companions are what Yap already sounds, looks and
    /// feels like. So a new install is unchanged, and someone who never touched any of these is
    /// following the deck, not detached from it.
    public static func companion(for deck: YapHardwareDeckStyle) -> YapHardwareSet {
        switch deck {
        case .monolith:
            return YapHardwareSet(deck: deck, soundPack: .classic, keyboardTheme: .systemGlass, feelPreset: .balanced)
        case .teComposer:
            // Ivory and vermilion caps in a black chassis, and a dry machined click.
            return YapHardwareSet(deck: deck, soundPack: .detent, keyboardTheme: .bramsOrange, feelPreset: .crisp)
        case .alabaster:
            // White porcelain caps, and a felt hammer.
            return YapHardwareSet(deck: deck, soundPack: .feltHalo, keyboardTheme: .porcelainSculpt, feelPreset: .soft)
        }
    }

    public static let all: [YapHardwareSet] = YapHardwareDeckStyle.allCases.map(companion(for:))
}

/// One of the pieces that follow the deck.
public enum YapSetPiece: String, CaseIterable, Identifiable, Sendable {
    case soundPack
    case keyboardTheme
    case feel

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .soundPack: return "Sound Pack"
        case .keyboardTheme: return "Keyboard Theme"
        case .feel: return "Keyboard Feel"
        }
    }
}

/// What the user chose apart from the deck. `nil` is "Match Deck".
///
/// IDs are kept as they were saved. One this build does not have (a newer build wrote it) stays
/// saved, and the deck's own companion is used meanwhile.
public struct YapSetOverrides: Codable, Equatable, Sendable {
    public var soundPackOverride: String?
    public var keyboardThemeOverride: String?
    public var feelOverride: YapKeyboardFeelPreset?

    /// Everything matches the deck.
    public static let none = YapSetOverrides()

    public init(
        soundPackOverride: String? = nil,
        keyboardThemeOverride: String? = nil,
        feelOverride: YapKeyboardFeelPreset? = nil
    ) {
        self.soundPackOverride = soundPackOverride
        self.keyboardThemeOverride = keyboardThemeOverride
        self.feelOverride = feelOverride
    }

    /// One piece that cannot be read matches the deck, and does not cost the others.
    public init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
            self = .none
            return
        }
        soundPackOverride = (try? c.decodeIfPresent(String.self, forKey: .soundPackOverride)) ?? nil
        keyboardThemeOverride = (try? c.decodeIfPresent(String.self, forKey: .keyboardThemeOverride)) ?? nil
        feelOverride = (try? c.decodeIfPresent(YapKeyboardFeelPreset.self, forKey: .feelOverride)) ?? nil
    }

    // MARK: - Following

    /// Every piece matches the deck.
    public var isFollowingDeck: Bool { self == .none }

    public func isFollowingDeck(_ piece: YapSetPiece) -> Bool {
        switch piece {
        case .soundPack: return soundPackOverride == nil
        case .keyboardTheme: return keyboardThemeOverride == nil
        case .feel: return feelOverride == nil
        }
    }

    /// The pieces chosen apart from the deck, always in the same order.
    public var detachedPieces: [YapSetPiece] {
        YapSetPiece.allCases.filter { !isFollowingDeck($0) }
    }

    /// Reattaches every piece.
    public mutating func matchDeck() {
        self = .none
    }

    /// Reattaches one piece.
    public mutating func matchDeck(_ piece: YapSetPiece) {
        switch piece {
        case .soundPack: soundPackOverride = nil
        case .keyboardTheme: keyboardThemeOverride = nil
        case .feel: feelOverride = nil
        }
    }

    // MARK: - Resolving

    /// What is in effect with `deck`.
    public func resolved(for deck: YapHardwareDeckStyle) -> YapHardwareSet {
        let companion = YapHardwareSet.companion(for: deck)
        return YapHardwareSet(
            deck: deck,
            soundPack: soundPackOverride.flatMap(YapSoundPack.init(rawValue:)) ?? companion.soundPack,
            keyboardTheme: keyboardThemeOverride.flatMap(YapKeyboardThemeID.init(rawValue:)) ?? companion.keyboardTheme,
            feelPreset: feelOverride ?? companion.feelPreset
        )
    }

    // MARK: - Migration

    /// The overrides for settings saved before there were sets.
    ///
    /// Whatever differs from the deck's companion is pinned, so nothing the user sees, hears or
    /// feels changes with the update. That includes a value still at its old default: saved
    /// settings do not say whether it was chosen. Whatever already matches follows the deck.
    ///
    /// - Parameter feel: the keyboard felt like Balanced before there were presets.
    public static func migrating(
        deck: YapHardwareDeckStyle,
        soundPack: YapSoundPack,
        keyboardTheme: YapKeyboardThemeID,
        feel: YapKeyboardFeelPreset = .balanced
    ) -> YapSetOverrides {
        let companion = YapHardwareSet.companion(for: deck)
        return YapSetOverrides(
            soundPackOverride: soundPack == companion.soundPack ? nil : soundPack.rawValue,
            keyboardThemeOverride: keyboardTheme == companion.keyboardTheme ? nil : keyboardTheme.rawValue,
            feelOverride: feel == companion.feelPreset ? nil : feel
        )
    }

    /// `saved` as it is when there is one; otherwise worked out from the older settings. Safe to
    /// call on every launch: it never replaces overrides that were already saved.
    public static func migrating(
        saved: YapSetOverrides?,
        settings: YapSettings,
        keyboard: YapKeyboardPreferences
    ) -> YapSetOverrides {
        saved ?? migrating(
            deck: settings.hardwareDeckStyle,
            soundPack: settings.soundPack,
            keyboardTheme: keyboard.themeID
        )
    }
}
