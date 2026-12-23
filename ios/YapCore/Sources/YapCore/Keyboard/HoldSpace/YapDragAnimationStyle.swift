import Foundation

/// What is drawn while a finger drags left from Delete, and while it slides along Space.
public enum YapDragAnimationStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    /// A magnetic tape: deleted words wind on to a reel, under a playhead that stays put.
    case spool
    /// A machinist's steel rule. It has ticks and no text, ever.
    case rule
    /// Condensation wiped off a pane of glass.
    case frost
    /// Brass beads on a rail, one for each word.
    case beads

    public var id: String { rawValue }

    /// The name in Settings.
    public var title: String {
        switch self {
        case .spool: return "Spool"
        case .rule: return "Rule"
        case .frost: return "Frost"
        case .beads: return "Beads"
        }
    }

    /// What it looks like, for Settings.
    public var detail: String {
        switch self {
        case .spool: return "Deleted words wind on to a reel of tape"
        case .rule: return "Ticks on a steel ruler, and never any text"
        case .frost: return "Your thumb wipes a frosted pane clear"
        case .beads: return "Every word is a brass bead on a rail"
        }
    }

    /// Whether any of the field's own words are drawn. Never on the rule or the beads.
    public var drawsText: Bool { self == .spool || self == .frost }

    /// What a theme has until the user picks one.
    public static func themeDefault(isBlankGlass: Bool) -> YapDragAnimationStyle {
        isBlankGlass ? .frost : .spool
    }

    /// This style where it may be drawn, and `.rule` where it may not: in a private field, whose
    /// text is never shown, and with Reduce Motion on.
    public func effectiveStyle(isBlankGlass: Bool, isSensitiveField: Bool, reduceMotion: Bool) -> YapDragAnimationStyle {
        isSensitiveField || reduceMotion ? .rule : self
    }
}

public extension Optional where Wrapped == YapDragAnimationStyle {
    /// The user's own choice, or the theme's when there is none (`nil`).
    func effectiveStyle(isBlankGlass: Bool, isSensitiveField: Bool, reduceMotion: Bool) -> YapDragAnimationStyle {
        (self ?? .themeDefault(isBlankGlass: isBlankGlass))
            .effectiveStyle(isBlankGlass: isBlankGlass, isSensitiveField: isSensitiveField, reduceMotion: reduceMotion)
    }
}

public extension YapKeyboardThemeID {
    /// Clear keys on the system's glass with no letters on them.
    var isBlankGlass: Bool { self == .glassBlank || self == .phantomGlass }
}
