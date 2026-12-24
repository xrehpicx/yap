import Foundation

// The camera's themes: which housing the controls under the viewfinder are drawn as.
//
//   Theme    `YapCameraThemeID`, kept in `YapSettings.cameraTheme`
//   Spec     what a theme's housing carries itself, and what stays in the row at the top
//   Feel     how its keys and its shutter feel
//   Stage    where the framed camera, the caption and the rail are in the theme picker
//   Curves   how a page of the picker comes and goes as it is swiped
//   Look     the detents of the look dial
//   Tape     how much of a clip is on Reel's tape, and how much is to come
//
// A theme only changes how the camera is drawn. What it takes, keeps and sends is the same in all
// of them. Nothing here draws, so all of it can be unit tested.

// MARK: - Theme

/// What the camera is drawn as. Chosen in the camera itself, and in Settings under Camera.
public enum YapCameraThemeID: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The camera of the hardware deck: it changes as the deck does.
    case classic
    /// A black action plate, cut out round its shutter.
    case plate
    /// The same plate in bead-blasted silver, cut on the diagonal.
    case slipstream
    /// An amber display over two engraved dials.
    case lightMeter
    /// Hairline cells, and one lime disc.
    case limeGrid
    /// No housing at all: glass on the picture.
    case glass
    /// A white compact with a black data screen.
    case dataBack
    /// A matte black slab with Natural, the shape and the film on it.
    case heritage
    /// A tape deck: a clip runs past a needle under a wide white bar.
    case reel

    /// What a new install has, and one from before there were themes: nothing changes for it.
    public static let `default`: YapCameraThemeID = .classic

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .classic: return "Classic"
        case .plate: return "Plate"
        case .slipstream: return "Slipstream"
        case .lightMeter: return "Light Meter"
        case .limeGrid: return "Lime Grid"
        case .glass: return "Glass"
        case .dataBack: return "Data Back"
        case .heritage: return "Heritage"
        case .reel: return "Reel"
        }
    }

    /// One line under the name in the picker.
    public var tagline: String {
        switch self {
        case .classic: return "The housing of your hardware deck"
        case .plate: return "Black action plate, scooped shutter"
        case .slipstream: return "Blasted silver, cut on the diagonal"
        case .lightMeter: return "Amber display, two engraved dials"
        case .limeGrid: return "Hairline cells, one lime shutter"
        case .glass: return "No housing, only the picture"
        case .dataBack: return "White compact, black data screen"
        case .heritage: return "Matte black, Optics on the deck"
        case .reel: return "Black tape deck, clips on a timeline"
        }
    }

    /// A theme a newer build wrote that this one does not have is the default, not an error that
    /// costs the rest of the settings.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = YapCameraThemeID(rawValue: raw) ?? .default
    }
}

public extension YapSharedStore {
    /// The camera theme in the saved settings. Reads `.classic` until one is chosen.
    var cameraTheme: YapCameraThemeID {
        loadSettings().cameraTheme
    }

    /// Saves `theme` into the settings, leaving every other setting as it is.
    func saveCameraTheme(_ theme: YapCameraThemeID) {
        var settings = loadSettings()
        guard settings.cameraTheme != theme else { return }
        settings.cameraTheme = theme
        saveSettings(settings)
    }
}

// MARK: - Spec

/// What a theme's housing has on it, so that nothing is on the screen twice and nothing is
/// missing: the camera draws in the row at the top whatever the housing leaves there.
public struct YapCameraThemeSpec: Equatable, Sendable {
    public enum Slot: Equatable, Sendable {
        /// The row at the top of the screen, beside Close.
        case chrome
        /// The theme's own housing.
        case housing
    }

    public enum ClipClock: Equatable, Sendable {
        /// The black capsule at the top (`YapCameraIslandHUD`), which all of these share.
        case island
        /// The housing's own display.
        case housing
    }

    public let look: Slot
    public let importKey: Slot
    public let clipClock: ClipClock
    /// The housing has a dial with every look on it, and needs no strip to choose from.
    public let hasLookDial: Bool
    /// Natural, the shape and the film. In the row at the top they are behind the Optics button, which
    /// also leads to the focus and the long exposure: no housing has those, and the button stays for them.
    public let optics: Slot

    public init(look: Slot, importKey: Slot, clipClock: ClipClock, hasLookDial: Bool, optics: Slot = .chrome) {
        self.look = look
        self.importKey = importKey
        self.clipClock = clipClock
        self.hasLookDial = hasLookDial
        self.optics = optics
    }

    /// - Parameter deck: the hardware deck, which is what `.classic` is drawn as.
    public static func spec(for theme: YapCameraThemeID, deck: YapHardwareDeckStyle) -> YapCameraThemeSpec {
        switch theme {
        case .classic:
            // The sampler and the white housing have the clip's clock on the deck.
            return .init(look: .chrome, importKey: .chrome, clipClock: deck == .monolith ? .island : .housing, hasLookDial: false)
        case .plate, .slipstream:
            return .init(look: .housing, importKey: .housing, clipClock: .island, hasLookDial: false)
        case .lightMeter:
            return .init(look: .housing, importKey: .chrome, clipClock: .housing, hasLookDial: true)
        case .limeGrid, .dataBack:
            return .init(look: .housing, importKey: .chrome, clipClock: .housing, hasLookDial: false)
        case .glass:
            return .init(look: .chrome, importKey: .chrome, clipClock: .island, hasLookDial: false)
        case .heritage:
            return .init(look: .chrome, importKey: .chrome, clipClock: .housing, hasLookDial: false, optics: .housing)
        case .reel:
            return .init(look: .chrome, importKey: .chrome, clipClock: .housing, hasLookDial: false)
        }
    }
}

// MARK: - Feel

/// How a theme feels under the finger. There is nothing to set: it comes with the housing.
public struct YapCameraThemeFeel: Equatable, Sendable {
    public enum Weight: String, CaseIterable, Sendable {
        case light, medium, rigid, soft, heavy
    }

    public struct Tap: Equatable, Sendable {
        public let weight: Weight
        /// 0 to 1.
        public let intensity: Double

        public init(_ weight: Weight, _ intensity: Double = 1) {
            self.weight = weight
            self.intensity = intensity
        }
    }

    /// A lens, Flip, a surface, a clip's sound, or one of the Optics.
    public let key: Tap
    /// The camera has taken the photo.
    public let shutter: Tap
    /// A clip begins, runs on without the finger, or ends.
    public let transport: Tap
    public let texture: String

    public static func feel(for theme: YapCameraThemeID) -> YapCameraThemeFeel {
        switch theme {
        case .classic, .plate, .slipstream, .lightMeter, .limeGrid, .glass, .dataBack:
            return .init(key: Tap(.light), shutter: Tap(.light), transport: Tap(.medium), texture: "Standard")
        case .heritage:
            return .init(
                key: Tap(.rigid, 0.75), shutter: Tap(.rigid), transport: Tap(.medium),
                texture: "Matte switch snap · Dry shutter click")
        case .reel:
            return .init(
                key: Tap(.soft, 0.85), shutter: Tap(.medium, 0.9), transport: Tap(.heavy, 0.9),
                texture: "Soft transport key · Heavy record clunk")
        }
    }
}

// MARK: - Island HUD

public enum YapCameraIsland {
    /// As tall as Close beside it: the row does not change its height as a clip begins.
    public static let height = 44.0
    public static let margin = 16.0
    public static let closeWidth = 44.0
    public static let gap = 12.0

    /// The widest the capsule may be. It is centred on the screen and never reaches Close.
    public static func maximumWidth(screenWidth: Double) -> Double {
        max(0, screenWidth - 2 * (margin + closeWidth + gap))
    }
}

// MARK: - Stage

/// The theme picker: the whole camera screen, made small and framed as a phone, with the theme's
/// name under it and the rail of themes at the bottom.
///
/// The picture in the frame is the camera's own, scaled, so the numbers here are what the camera
/// screen is scaled by and moved to.
public struct YapCameraStageLayout: Equatable, Sendable {
    /// What the small screen is a picture of, in points.
    public let screenWidth: Double
    public let screenHeight: Double
    public let scale: Double
    /// The middle of the small screen, in the container.
    public let centreX: Double
    public let centreY: Double
    public let captionTop: Double
    public let captionHeight: Double
    public let railTop: Double
    /// Where the caption and the rail begin. 0, but on an iPhone on its side: the phone is on the
    /// left there, and they are beside it.
    public let panelLeading: Double

    public static let railHeight = 60.0
    /// Between the phone and what is over and under it: its frame is drawn in here.
    public static let phoneGap = 16.0
    /// So that a phone is always seen, however large the text is.
    public static let minimumScale = 0.24
    public static let maximumScale = 0.72

    /// - Parameters:
    ///   - header: the row over the phone, with Done in it. 0 where a navigation bar has it.
    ///   - caption: how tall the name, its line and the key under them are, at the user's text size.
    public init(
        screenWidth: Double, screenHeight: Double, containerWidth: Double, containerHeight: Double,
        topInset: Double, bottomInset: Double, header: Double, caption: Double
    ) {
        let width = max(1, screenWidth), height = max(1, screenHeight)
        self.screenWidth = width
        self.screenHeight = height
        captionHeight = max(0, caption)
        // On a phone without a home indicator the rail is still not on the edge.
        let foot = max(bottomInset, 12)
        let rail = containerHeight - foot - Self.railHeight
        let top = topInset + header + Self.phoneGap
        let room = rail - captionHeight - Self.phoneGap - top
        railTop = rail
        captionTop = rail - captionHeight
        if containerHeight < 500, containerWidth > containerHeight {
            // The frame, and what is cut out of the screen on that side, are clear of the edge.
            let tall = containerHeight - foot - Self.phoneGap - top
            scale = min(max(min(tall / height, (containerWidth / 2 - 124) / width), Self.minimumScale / 2), Self.maximumScale)
            centreX = containerWidth * 0.27
            centreY = top + tall / 2
            panelLeading = containerWidth / 2
            return
        }
        // The frame and its keys stand out a little on both sides.
        let fitted = min(room / height, (containerWidth - 48) / width)
        scale = min(max(fitted, Self.minimumScale), Self.maximumScale)
        let used = height * scale
        centreX = containerWidth / 2
        centreY = top + max(room, used) / 2
        panelLeading = 0
    }

    public var phoneWidth: Double { screenWidth * scale }
    public var phoneHeight: Double { screenHeight * scale }

    /// How much the screen is scaled with the stage this far open: at 0 it is the camera itself.
    public func scale(openness: Double) -> Double {
        1 + (scale - 1) * openness
    }
}

// MARK: - Curves

/// How the picker's pages come and go. `distance` is how many pages one is from the middle:
/// negative before it, 0 in the middle, and not whole while a finger is swiping.
public enum YapCameraStageCurve {
    private static func near(_ distance: Double) -> Double {
        guard distance.isFinite else { return 0 }
        return 1 - min(abs(distance), 1)
    }

    /// 1 in the middle and 0 a page away, slow at both ends.
    public static func presence(_ distance: Double) -> Double {
        let t = near(distance)
        return t * t * (3 - 2 * t)
    }

    /// A housing sits back a little on its way in and out.
    public static func deckScale(_ distance: Double) -> Double {
        0.9 + 0.1 * presence(distance)
    }

    public static func deckOpacity(_ distance: Double) -> Double {
        0.35 + 0.65 * presence(distance)
    }

    /// Gone before the next one is there, so that two names are never read over each other.
    public static func captionOpacity(_ distance: Double) -> Double {
        max(0, 1 - 2.2 * abs(distance.isFinite ? distance : 1))
    }

    public static func railScale(_ distance: Double) -> Double {
        0.74 + 0.26 * presence(distance)
    }

    public static func railOpacity(_ distance: Double) -> Double {
        0.42 + 0.58 * presence(distance)
    }

    /// The page in the middle at `progress`, out of `count`.
    public static func page(at progress: Double, count: Int) -> Int {
        guard count > 0, progress.isFinite else { return 0 }
        return min(max(Int(progress.rounded()), 0), count - 1)
    }

    /// The page has come to rest.
    public static func isSettled(_ progress: Double) -> Bool {
        progress.isFinite && abs(progress - progress.rounded()) < 0.01
    }
}

// MARK: - Lens Fan

/// Data Back's lenses, one under the other round the right side of its shutter. Each can be
/// touched on a square of its own, and none of those is over another one or over the shutter.
public enum YapCameraLensFan {
    /// The smallest a key may be to touch, both ways.
    public static let target = 44.0
    /// How far the middle of a key is from the middle of the shutter.
    public static let radius = 80.0
    /// The row the shutter is in. Four lenses reach over it by no more than `overhang`, into the
    /// space the housing keeps free over and under it.
    public static let rowHeight = 152.0
    public static let overhang = 12.0

    /// The middle of key `index` out of `count`, from the middle of the shutter.
    public static func offset(_ index: Int, of count: Int) -> (x: Double, y: Double) {
        let y = (Double(index) - Double(count - 1) / 2) * target
        return (max(0, radius * radius - y * y).squareRoot(), y)
    }
}

// MARK: - Tape

/// Reel's tape. A needle stands still in the middle of the deck: on its left is the clip so far, and
/// on its right what is left of the longest one there is.
public enum YapCameraReelTape {
    /// The tape's leader: there before anything is recorded, so that a loaded deck is seen to be loaded.
    public static let leader = 10.0

    /// How long the recorded tape is, out of `length`, with the clip `progress` of the way to its longest.
    public static func recorded(progress: Double, length: Double) -> Double {
        let length = usable(length)
        return min(length, leader + part(progress) * (length - leader))
    }

    /// How much tape is still to come, out of `length`.
    public static func remaining(progress: Double, length: Double) -> Double {
        (1 - part(progress)) * usable(length)
    }

    private static func part(_ progress: Double) -> Double {
        progress.isFinite ? min(max(progress, 0), 1) : 0
    }

    private static func usable(_ length: Double) -> Double {
        length.isFinite ? max(length, 0) : 0
    }
}

// MARK: - Look Dial

/// The dial with every look on it: Original, and then the days, newest first. It clicks from one
/// to the next and stops at both ends.
public enum YapCameraLookDial {
    /// The widest two looks are apart. More of them are closer together, and never go round twice.
    public static let widestSpacing = 40.0

    public static func spacing(count: Int) -> Double {
        guard count > 1 else { return widestSpacing }
        return min(widestSpacing, 330 / Double(count - 1))
    }

    /// The look under the index once a dial that stood at `start` has been turned by `degrees`,
    /// clockwise. Turning it clockwise brings the one before under the index.
    public static func index(from start: Int, turnedBy degrees: Double, count: Int) -> Int {
        guard count > 0 else { return 0 }
        guard degrees.isFinite else { return min(max(start, 0), count - 1) }
        let steps = (degrees / spacing(count: count)).rounded()
        return min(max(start - Int(min(max(steps, -720), 720)), 0), count - 1)
    }

    /// `TUE`: what a day is engraved as. The date itself when it cannot be read.
    public static func engraving(forDay day: String, calendar: Calendar = .current, locale: Locale = .current) -> String {
        guard YapLookRecipe.isDay(day) else { return day }
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
        else { return day }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("EEE")
        return formatter.string(from: date).uppercased(with: locale)
    }
}
