import Foundation

// What each theme feels like, and what is really felt once every switch is counted.

// MARK: - A Theme's Feel

/// How a theme feels under the finger, made to go with what it looks like.
public struct YapThemeHapticSignature: Equatable, Sendable {
    public let click: ClickHapticSpec
    public let swipe: SwipeHapticSpec
    /// The key, then the swipe: "Clear glass tap · Silky glide".
    public let textureLabel: String
    /// One sentence about it.
    public let textureSummary: String

    init(_ textureLabel: String, _ textureSummary: String, click: ClickHapticSpec, swipe: SwipeHapticSpec) {
        self.textureLabel = textureLabel
        self.textureSummary = textureSummary
        self.click = click
        self.swipe = swipe
    }
}

public extension YapKeyboardTheme {
    /// The feel that comes with `themeID`. Glass is light and sharp, paper and leaves are light
    /// and round, clay is deep, and what has switches under it is felt coming back up.
    static func haptics(for themeID: YapKeyboardThemeID) -> YapThemeHapticSignature {
        switch themeID {
        case .systemGlass:
            return YapThemeHapticSignature(
                "Clear glass tap · Silky glide", "A light, clean tap, close to the system’s own.",
                click: ClickHapticSpec(
                    intensity: 0.66, sharpness: 0.55, keyUpIntensity: 0.2, modifierAccent: 1.1, spacebarWeight: 1),
                swipe: SwipeHapticSpec(style: .silky, glideIntensity: 0.3, glideSharpness: 0.55, wordCommitIntensity: 0.5)
            )
        case .glassBlank:
            return YapThemeHapticSignature(
                "Thin glass tick · Icy glide", "A thin pane: a small, bright tick, and next to nothing on the way.",
                click: ClickHapticSpec(
                    intensity: 0.54, sharpness: 0.76, keyUpEnabled: true, keyUpIntensity: 0.16, modifierAccent: 1.15,
                    spacebarWeight: 0.95),
                swipe: SwipeHapticSpec(
                    style: .silky, glideIntensity: 0.24, glideSharpness: 0.78, cadence: .sparse, wordCommitIntensity: 0.45)
            )
        case .phantomGlass:
            return YapThemeHapticSignature(
                "Phantom tick · Invisible detents", "Keys you cannot see, drawn by touch: an edge under every one of them.",
                click: ClickHapticSpec(
                    intensity: 0.44, sharpness: 0.88, keyUpEnabled: true, keyUpIntensity: 0.14, modifierAccent: 1.25,
                    spacebarWeight: 1.1),
                swipe: SwipeHapticSpec(style: .detent, glideIntensity: 0.26, glideSharpness: 0.85, wordCommitIntensity: 0.5)
            )
        case .porcelainSculpt:
            return YapThemeHapticSignature(
                "Glazed ceramic tap · Satin glide", "A hard glaze over a cushion: bright, with some weight behind it.",
                click: ClickHapticSpec(
                    intensity: 0.7, sharpness: 0.8, keyUpIntensity: 0.2, modifierAccent: 1.1, spacebarWeight: 1.1,
                    fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(style: .silky, glideIntensity: 0.36, glideSharpness: 0.68, wordCommitIntensity: 0.6)
            )
        case .bramsOrange:
            return YapThemeHapticSignature(
                "PBT switch snap · Tactile detents", "Real keycaps on real switches: a firm press, its release, and a heavy Space.",
                click: ClickHapticSpec(
                    intensity: 0.86, sharpness: 0.62, keyUpEnabled: true, keyUpIntensity: 0.4, modifierAccent: 1.15,
                    spacebarWeight: 1.3, fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(style: .detent, glideIntensity: 0.5, glideSharpness: 0.6, wordCommitIntensity: 0.75)
            )
        case .blank:
            return YapThemeHapticSignature(
                "Bare keycap thock · Key-edge detents", "No letters to look at, so each key says that it was hit, and let go.",
                click: ClickHapticSpec(
                    intensity: 0.74, sharpness: 0.36, keyUpEnabled: true, keyUpIntensity: 0.3, modifierAccent: 1.2,
                    spacebarWeight: 1.2, fallbackStyle: .medium),
                swipe: SwipeHapticSpec(style: .detent, glideIntensity: 0.42, glideSharpness: 0.4, wordCommitIntensity: 0.6)
            )
        case .atelierBraun:
            return YapThemeHapticSignature(
                "Matte button press · Fine grain", "Matte plastic on a good instrument: even, dry and exact.",
                click: ClickHapticSpec(
                    intensity: 0.6, sharpness: 0.44, keyUpIntensity: 0.2, modifierAccent: 1.2, spacebarWeight: 1.05,
                    fallbackStyle: .medium),
                swipe: SwipeHapticSpec(style: .grain, glideIntensity: 0.3, glideSharpness: 0.42, wordCommitIntensity: 0.55)
            )
        case .hhkbClassic:
            return YapThemeHapticSignature(
                "Topre thock · Cushioned grain", "A rubber dome over a spring: round going down, soft coming up.",
                click: ClickHapticSpec(
                    intensity: 0.8, sharpness: 0.2, keyUpEnabled: true, keyUpIntensity: 0.34, modifierAccent: 1.05,
                    spacebarWeight: 1.25, fallbackStyle: .soft),
                swipe: SwipeHapticSpec(
                    style: .grain, glideIntensity: 0.36, glideSharpness: 0.24, cadence: .sparse, wordCommitIntensity: 0.65)
            )
        case .leicaNoctilux:
            return YapThemeHapticSignature(
                "Shutter click · Knurled detents", "A shutter release, and a focus ring turning under the finger.",
                click: ClickHapticSpec(
                    intensity: 0.64, sharpness: 0.94, keyUpEnabled: true, keyUpIntensity: 0.26, modifierAccent: 1.3,
                    spacebarWeight: 0.9, fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(
                    style: .detent, glideIntensity: 0.36, glideSharpness: 0.92, cadence: .dense, wordCommitIntensity: 0.7)
            )
        case .editorialPaper:
            return YapThemeHapticSignature(
                "Paper press · Linen grain", "A pen set down on heavy paper, and the tooth of the sheet under a swipe.",
                click: ClickHapticSpec(
                    intensity: 0.46, sharpness: 0.3, keyUpIntensity: 0.15, modifierAccent: 1.15, spacebarWeight: 1.05,
                    fallbackStyle: .soft),
                swipe: SwipeHapticSpec(
                    style: .grain, glideIntensity: 0.24, glideSharpness: 0.34, cadence: .dense, wordCommitIntensity: 0.42)
            )
        case .matchaBotanical:
            return YapThemeHapticSignature(
                "Soft leaf press · Velvet glide", "The gentlest of them: a rounded touch that gives way.",
                click: ClickHapticSpec(
                    intensity: 0.38, sharpness: 0.14, keyUpIntensity: 0.12, modifierAccent: 1.05, spacebarWeight: 1.1,
                    fallbackStyle: .soft),
                swipe: SwipeHapticSpec(
                    style: .silky, glideIntensity: 0.2, glideSharpness: 0.14, cadence: .sparse, wordCommitIntensity: 0.36)
            )
        case .nordicSlate:
            return YapThemeHapticSignature(
                "Cold slate tap · Frosted glide", "Split stone: short, cool and even.",
                click: ClickHapticSpec(
                    intensity: 0.58, sharpness: 0.66, keyUpIntensity: 0.2, modifierAccent: 1.05, spacebarWeight: 1.15,
                    fallbackStyle: .medium),
                swipe: SwipeHapticSpec(
                    style: .grain, glideIntensity: 0.2, glideSharpness: 0.64, cadence: .sparse, wordCommitIntensity: 0.52)
            )
        case .kyotoClay:
            return YapThemeHapticSignature(
                "Fired clay thud · Stoneware grain", "Heavy and low, with a rough glaze to slide over.",
                click: ClickHapticSpec(
                    intensity: 0.76, sharpness: 0.08, keyUpIntensity: 0.2, modifierAccent: 1.1, spacebarWeight: 1.35,
                    fallbackStyle: .heavy),
                swipe: SwipeHapticSpec(style: .grain, glideIntensity: 0.4, glideSharpness: 0.12, wordCommitIntensity: 0.6)
            )
        case .draftsmanMono:
            return YapThemeHapticSignature(
                "Drafting pen tick · Ruled detents", "A hard point on vellum, and the marks of a scale rule.",
                click: ClickHapticSpec(
                    intensity: 0.5, sharpness: 1, keyUpIntensity: 0.14, modifierAccent: 1.05, spacebarWeight: 0.8,
                    fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(
                    style: .detent, glideIntensity: 0.28, glideSharpness: 1, cadence: .dense, wordCommitIntensity: 0.46)
            )
        case .graphiteBrass:
            return YapThemeHapticSignature(
                "Brass key strike · Graphite grain", "Solid metal: the strongest press here, and it rings on the way up.",
                click: ClickHapticSpec(
                    intensity: 0.92, sharpness: 0.5, keyUpEnabled: true, keyUpIntensity: 0.36, modifierAccent: 1.08,
                    spacebarWeight: 1.08, fallbackStyle: .heavy),
                swipe: SwipeHapticSpec(style: .grain, glideIntensity: 0.46, glideSharpness: 0.54, wordCommitIntensity: 0.8)
            )
        case .swissGrid:
            return YapThemeHapticSignature(
                "Exact press · Silent glide", "The same press for every key, no ornament, and a firm stop for the word.",
                click: ClickHapticSpec(
                    intensity: 0.7, sharpness: 0.7, keyUpIntensity: 0.2, modifierAccent: 1, spacebarWeight: 1,
                    fallbackStyle: .medium),
                swipe: SwipeHapticSpec(
                    style: .commitOnly, glideIntensity: 0.2, glideSharpness: 0.6, cadence: .sparse, wordCommitIntensity: 0.72)
            )
        case .fieldSynth:
            return YapThemeHapticSignature(
                "Milled key click · Encoder detents", "A short, dry click in machined aluminum, and an encoder turning under a swipe.",
                click: ClickHapticSpec(
                    intensity: 0.62, sharpness: 0.84, keyUpEnabled: true, keyUpIntensity: 0.22, modifierAccent: 1.15,
                    spacebarWeight: 0.95, fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(
                    style: .detent, glideIntensity: 0.32, glideSharpness: 0.82, cadence: .dense, wordCommitIntensity: 0.58)
            )
        case .drumMachine:
            return YapThemeHapticSignature(
                "Step button thunk · Sixteenth-note ticks", "A fat step button going down, and a sequencer counting as you slide.",
                click: ClickHapticSpec(
                    intensity: 0.88, sharpness: 0.42, keyUpEnabled: true, keyUpIntensity: 0.34, modifierAccent: 1.2,
                    spacebarWeight: 1.25, fallbackStyle: .heavy),
                swipe: SwipeHapticSpec(
                    style: .detent, glideIntensity: 0.46, glideSharpness: 0.46, wordCommitIntensity: 0.82)
            )
        case .cassetteBlue:
            return YapThemeHapticSignature(
                "Transport key clunk · Tape glide", "A sprung transport key that latches, and tape running smoothly past.",
                click: ClickHapticSpec(
                    intensity: 0.82, sharpness: 0.56, keyUpEnabled: true, keyUpIntensity: 0.44, modifierAccent: 1.25,
                    spacebarWeight: 1.15, fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(
                    style: .silky, glideIntensity: 0.28, glideSharpness: 0.5, wordCommitIntensity: 0.68)
            )
        case .instantFilm:
            return YapThemeHapticSignature(
                "Shutter button press · Leather grain", "A soft red button with a firm stop, and pebbled leather under the finger.",
                click: ClickHapticSpec(
                    intensity: 0.68, sharpness: 0.34, keyUpIntensity: 0.2, modifierAccent: 1.3,
                    spacebarWeight: 1.1, fallbackStyle: .medium),
                swipe: SwipeHapticSpec(
                    style: .grain, glideIntensity: 0.28, glideSharpness: 0.3, wordCommitIntensity: 0.62)
            )
        case .yellowBox:
            return YapThemeHapticSignature(
                "Film advance click · Sprocket ticks", "The advance lever of a film camera, and sprocket holes going by.",
                click: ClickHapticSpec(
                    intensity: 0.72, sharpness: 0.74, keyUpEnabled: true, keyUpIntensity: 0.28, modifierAccent: 1.1,
                    spacebarWeight: 1.0, fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(
                    style: .detent, glideIntensity: 0.34, glideSharpness: 0.7, cadence: .dense, wordCommitIntensity: 0.64)
            )
        case .pocketConsole:
            return YapThemeHapticSignature(
                "Rubber dome button · D-pad detents", "A button on a rubber dome: soft going down, a small pop coming back.",
                click: ClickHapticSpec(
                    intensity: 0.64, sharpness: 0.26, keyUpEnabled: true, keyUpIntensity: 0.32, modifierAccent: 1.15,
                    spacebarWeight: 1.2, fallbackStyle: .soft),
                swipe: SwipeHapticSpec(
                    style: .detent, glideIntensity: 0.38, glideSharpness: 0.3, cadence: .sparse, wordCommitIntensity: 0.56)
            )
        case .amberCRT:
            return YapThemeHapticSignature(
                "Terminal key clack · Scanline grain", "A long-travel terminal key, and the fine lines of a tube under a swipe.",
                click: ClickHapticSpec(
                    intensity: 0.84, sharpness: 0.72, keyUpEnabled: true, keyUpIntensity: 0.3, modifierAccent: 1.05,
                    spacebarWeight: 1.3, fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(
                    style: .grain, glideIntensity: 0.26, glideSharpness: 0.76, cadence: .dense, wordCommitIntensity: 0.6)
            )
        case .ePaper:
            return YapThemeHapticSignature(
                "Page-turn tap · Matte glide", "Almost nothing: a tap like a page button, and a dry, quiet slide.",
                click: ClickHapticSpec(
                    intensity: 0.4, sharpness: 0.4, keyUpIntensity: 0.12, modifierAccent: 1.05,
                    spacebarWeight: 1.0, fallbackStyle: .soft),
                swipe: SwipeHapticSpec(
                    style: .commitOnly, glideIntensity: 0.16, glideSharpness: 0.4, cadence: .sparse, wordCommitIntensity: 0.4)
            )
        case .valentine:
            return YapThemeHapticSignature(
                "Typebar strike · Carriage ticks", "A typebar hitting the platen, and the carriage stepping on.",
                click: ClickHapticSpec(
                    intensity: 0.96, sharpness: 0.88, keyUpEnabled: true, keyUpIntensity: 0.32, modifierAccent: 1.25,
                    spacebarWeight: 0.9, fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(
                    style: .detent, glideIntensity: 0.44, glideSharpness: 0.9, cadence: .sparse, wordCommitIntensity: 0.9)
            )
        case .seafoam:
            return YapThemeHapticSignature(
                "Enamel key tap · Cushioned glide", "A light portable's key: glossy on top, felt underneath.",
                click: ClickHapticSpec(
                    intensity: 0.56, sharpness: 0.5, keyUpEnabled: true, keyUpIntensity: 0.18, modifierAccent: 1.1,
                    spacebarWeight: 1.15, fallbackStyle: .medium),
                swipe: SwipeHapticSpec(
                    style: .silky, glideIntensity: 0.22, glideSharpness: 0.44, cadence: .sparse, wordCommitIntensity: 0.48)
            )
        case .titanium:
            return YapThemeHapticSignature(
                "Titanium tick · Bead-blast grain", "Hard, cold and exact, with the fine tooth of blasted metal.",
                click: ClickHapticSpec(
                    intensity: 0.78, sharpness: 0.96, keyUpEnabled: true, keyUpIntensity: 0.24, modifierAccent: 1.08,
                    spacebarWeight: 0.92, fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(
                    style: .grain, glideIntensity: 0.34, glideSharpness: 0.9, cadence: .dense, wordCommitIntensity: 0.74)
            )
        case .espressoLeather:
            return YapThemeHapticSignature(
                "Saddle leather press · Suede glide", "A press into thick leather that gives, and comes back slowly.",
                click: ClickHapticSpec(
                    intensity: 0.52, sharpness: 0.1, keyUpIntensity: 0.16, modifierAccent: 1.1,
                    spacebarWeight: 1.3, fallbackStyle: .soft),
                swipe: SwipeHapticSpec(
                    style: .silky, glideIntensity: 0.26, glideSharpness: 0.1, wordCommitIntensity: 0.44)
            )
        case .risoPrint:
            return YapThemeHapticSignature(
                "Drum stamp · Halftone grain", "A print drum coming down once, and halftone dots under the finger.",
                click: ClickHapticSpec(
                    intensity: 0.6, sharpness: 0.6, keyUpIntensity: 0.18, modifierAccent: 1.2,
                    spacebarWeight: 1.1, fallbackStyle: .medium),
                swipe: SwipeHapticSpec(
                    style: .grain, glideIntensity: 0.32, glideSharpness: 0.58, cadence: .dense, wordCommitIntensity: 0.5)
            )
        case .urushi:
            return YapThemeHapticSignature(
                "Lacquer bowl tap · Polished glide", "Thin wood under many coats of lacquer: light, warm and hollow.",
                click: ClickHapticSpec(
                    intensity: 0.48, sharpness: 0.58, keyUpEnabled: true, keyUpIntensity: 0.2, modifierAccent: 1.12,
                    spacebarWeight: 1.05, fallbackStyle: .light),
                swipe: SwipeHapticSpec(
                    style: .silky, glideIntensity: 0.18, glideSharpness: 0.6, cadence: .sparse, wordCommitIntensity: 0.46)
            )
        case .chalkboard:
            return YapThemeHapticSignature(
                "Chalk tap · Slate drag", "Chalk set down on slate, and its dry drag across the board.",
                click: ClickHapticSpec(
                    intensity: 0.5, sharpness: 0.22, keyUpIntensity: 0.14, modifierAccent: 1.1,
                    spacebarWeight: 1.0, fallbackStyle: .soft),
                swipe: SwipeHapticSpec(
                    style: .grain, glideIntensity: 0.38, glideSharpness: 0.2, cadence: .dense, wordCommitIntensity: 0.48)
            )
        case .bauhaus:
            return YapThemeHapticSignature(
                "Even press · Measured steps", "One weight for every key, and one step for every key crossed.",
                click: ClickHapticSpec(
                    intensity: 0.72, sharpness: 0.6, keyUpIntensity: 0.2, modifierAccent: 1.0,
                    spacebarWeight: 1.0, fallbackStyle: .medium),
                swipe: SwipeHapticSpec(
                    style: .detent, glideIntensity: 0.3, glideSharpness: 0.6, wordCommitIntensity: 0.7)
            )
        case .smokedSapphire:
            return YapThemeHapticSignature(
                "Heavy crystal tap · Liquid glide", "A thick pane with weight behind it, and nothing to catch a finger on.",
                click: ClickHapticSpec(
                    intensity: 0.74, sharpness: 0.9, keyUpIntensity: 0.22, modifierAccent: 1.15,
                    spacebarWeight: 1.2, fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(
                    style: .silky, glideIntensity: 0.34, glideSharpness: 0.86, wordCommitIntensity: 0.66)
            )
        case .glacier:
            return YapThemeHapticSignature(
                "Ice tick · Frictionless glide", "A small bright tick like ice cracking, then a slide over wet ice.",
                click: ClickHapticSpec(
                    intensity: 0.5, sharpness: 0.98, keyUpEnabled: true, keyUpIntensity: 0.12, modifierAccent: 1.1,
                    spacebarWeight: 0.9, fallbackStyle: .light),
                swipe: SwipeHapticSpec(
                    style: .silky, glideIntensity: 0.16, glideSharpness: 0.94, cadence: .sparse, wordCommitIntensity: 0.42)
            )
        case .atomicViolet:
            return YapThemeHapticSignature(
                "Shell button pop · Springy glide", "Hollow plastic over a membrane: a pop going down, a spring coming up.",
                click: ClickHapticSpec(
                    intensity: 0.6, sharpness: 0.38, keyUpEnabled: true, keyUpIntensity: 0.36, modifierAccent: 1.2,
                    spacebarWeight: 1.1, fallbackStyle: .medium),
                swipe: SwipeHapticSpec(
                    style: .silky, glideIntensity: 0.3, glideSharpness: 0.36, wordCommitIntensity: 0.54)
            )
        case .apothecary:
            return YapThemeHapticSignature(
                "Bottle glass clink · Ground stopper", "Two bottles touching, and a ground-glass stopper turning in its neck.",
                click: ClickHapticSpec(
                    intensity: 0.58, sharpness: 0.82, keyUpEnabled: true, keyUpIntensity: 0.26, modifierAccent: 1.05,
                    spacebarWeight: 1.25, fallbackStyle: .rigid),
                swipe: SwipeHapticSpec(
                    style: .grain, glideIntensity: 0.22, glideSharpness: 0.84, cadence: .sparse, wordCommitIntensity: 0.56)
            )
        }
    }
}

// MARK: - What Is Really Felt

/// What the iPhone can do just now.
public struct YapHapticConditions: Equatable, Sendable {
    public var supportsCoreHaptics: Bool
    public var isLowPowerMode: Bool

    public init(supportsCoreHaptics: Bool = true, isLowPowerMode: Bool = false) {
        self.supportsCoreHaptics = supportsCoreHaptics
        self.isLowPowerMode = isLowPowerMode
    }
}

/// One tap: for Core Haptics, and for UIKit's generators where that cannot play.
public struct YapHapticTap: Equatable, Hashable, Sendable {
    /// Weaker than this is nothing at all.
    public static let threshold = 0.02

    public let intensity: Double
    public let sharpness: Double
    public let fallbackStyle: YapKeyboardHapticStyle

    /// `nil` for one that nobody would feel.
    public init?(intensity: Double, sharpness: Double, fallbackStyle: YapKeyboardHapticStyle) {
        guard intensity.isFinite, sharpness.isFinite, intensity >= Self.threshold else { return nil }
        self.intensity = min(intensity, 1)
        self.sharpness = min(max(sharpness, 0), 1)
        self.fallbackStyle = fallbackStyle
    }

    /// How hard the generator is asked to hit. More than `intensity`: a generator's own style is
    /// light or soft already, and taken twice a gentle tap would not be felt.
    public var fallbackIntensity: Double { intensity.squareRoot() }

    public var note: YapTactileNote { YapTactileNote(time: 0, intensity: intensity, sharpness: sharpness) }

    public func scaled(by share: Double) -> YapHapticTap? {
        YapHapticTap(intensity: intensity * share, sharpness: sharpness, fallbackStyle: fallbackStyle)
    }
}

/// The haptics of the keyboard with everything counted: the theme or the user's own, the master
/// switch and the ones under it, Haptic Strength, and what the iPhone can play.
public struct YapResolvedKeyboardHaptics: Equatable, Sendable {
    public enum Route: Equatable, Sendable {
        /// Neither a key nor a swipe is felt.
        case silent
        /// UIKit's generators: no Core Haptics, or Low Power Mode.
        case generators
        case coreHaptics
    }

    public let route: Route
    public let click: ClickHapticSpec
    /// `enabled` only when it is really felt.
    public let swipe: SwipeHapticSpec
    public let feelsKeys: Bool
    public let feelsModifiers: Bool
    /// Taps while Space moves the cursor. They have a feel of their own, on every theme.
    public let feelsTrackpad: Bool

    public var feelsSwipe: Bool { swipe.enabled }
    public var feelsKeyUp: Bool { click.keyUpEnabled && (feelsKeys || feelsModifiers) }

    /// A key goes down.
    public func keyDown(_ kind: YapKeyFeedbackKind) -> YapHapticTap? {
        guard isFelt(kind) else { return nil }
        return tap(kind, strength: click.intensity, sharpness: click.sharpness)
    }

    /// The key comes back up: weaker, and a little crisper than it went down.
    public func keyUp(_ kind: YapKeyFeedbackKind) -> YapHapticTap? {
        guard click.keyUpEnabled, isFelt(kind) else { return nil }
        return tap(kind, strength: click.keyUpIntensity, sharpness: min(click.sharpness + 0.1, 1))
    }

    private func isFelt(_ kind: YapKeyFeedbackKind) -> Bool {
        switch kind {
        case .character, .space: return feelsKeys
        case .delete, .modifier: return feelsModifiers
        }
    }

    private func tap(_ kind: YapKeyFeedbackKind, strength: Double, sharpness: Double) -> YapHapticTap? {
        switch kind {
        case .character:
            return YapHapticTap(intensity: strength, sharpness: sharpness, fallbackStyle: click.fallbackStyle)
        case .space:
            // A long bar is deeper than a letter, and the heavier the deeper.
            return YapHapticTap(
                intensity: strength * click.spacebarWeight, sharpness: sharpness * (1 - 0.3 * click.spacebarWeight),
                fallbackStyle: click.fallbackStyle
            )
        case .delete, .modifier:
            return YapHapticTap(
                intensity: strength * click.modifierAccent, sharpness: sharpness, fallbackStyle: click.fallbackStyle)
        }
    }
}

public extension YapKeyboardTheme {
    /// What is felt on `themeID` with these preferences.
    ///
    /// - Parameters:
    ///   - profile: Haptic Strength. It turns a theme's feel up or down a little. What was set by
    ///     hand is left as it was set, and `off` is off for both.
    ///   - conditions: Low Power Mode plays on the generators, and thins a swipe out.
    static func resolvedHaptics(
        for themeID: YapKeyboardThemeID, preferences: YapKeyboardPreferences,
        profile: YapKeyboardHapticProfile = .defaultProfile, conditions: YapHapticConditions = YapHapticConditions()
    ) -> YapResolvedKeyboardHaptics {
        resolvedHaptics(
            for: themeID, settings: YapKeyboardRuntimeSettings(preferences: preferences), profile: profile, conditions: conditions
        )
    }

    /// The same for the settings a keyboard runs on.
    static func resolvedHaptics(
        for themeID: YapKeyboardThemeID, settings: YapKeyboardRuntimeSettings,
        profile: YapKeyboardHapticProfile = .defaultProfile, conditions: YapHapticConditions = YapHapticConditions()
    ) -> YapResolvedKeyboardHaptics {
        let isOn = settings.hapticFeedbackEnabled && profile != .off
        var click = settings.haptics.click(on: themeID)
        var swipe = settings.haptics.swipe(on: themeID)
        if settings.haptics.followTheme {
            let strength = profile.themeStrength
            click.intensity *= strength
            click.keyUpIntensity *= strength
            swipe.glideIntensity *= strength
            swipe.wordCommitIntensity *= strength
        }
        if conditions.isLowPowerMode { swipe.cadence = .sparse }
        swipe.enabled = isOn && swipe.enabled && swipe.style != .off
        let feelsKeys = isOn && settings.effectiveKeyPressHaptics
        let feelsModifiers = isOn && settings.effectiveModifierHaptics
        let route: YapResolvedKeyboardHaptics.Route
        if !feelsKeys, !feelsModifiers, !swipe.enabled {
            route = .silent
        } else {
            route = conditions.supportsCoreHaptics && !conditions.isLowPowerMode ? .coreHaptics : .generators
        }
        return YapResolvedKeyboardHaptics(
            route: route, click: click, swipe: swipe, feelsKeys: feelsKeys, feelsModifiers: feelsModifiers,
            feelsTrackpad: isOn && settings.effectiveTrackpadHaptics
        )
    }
}

private extension YapKeyboardHapticProfile {
    /// What a theme's feel is multiplied by. Crisp leaves it as it was made.
    var themeStrength: Double {
        switch self {
        case .off: return 0
        case .whisper: return 0.7
        case .crisp: return 1
        case .mechanical: return 1.2
        }
    }
}
