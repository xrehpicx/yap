import Foundation

// The recorder beside the bed: the chosen hardware deck as StandBy draws it at night.
//
// Eyes that are used to the dark stay that way only under dim, deep red light. So a colour
// here cannot be anything else: `YapNightTint` holds every one to a ceiling, whatever it
// was asked for, and Alabaster, white by day, has a black body like the others.

// MARK: - Colour

/// A deep red dim enough for a dark room. Channels are sRGB, 0 to 1.
public struct YapNightTint: Equatable, Sendable {
    public static let maximumRed = 0.62
    /// Green and blue are what ends dark adaptation.
    public static let maximumGreen = 0.05
    public static let maximumBlue = 0.02
    /// No tint is brighter than this, where white is 1.
    public static let maximumLuminance = 0.08

    public static let black = YapNightTint(red: 0)

    public let red: Double
    public let green: Double
    public let blue: Double

    /// Each channel is brought down to its ceiling. Green and blue never exceed red's share
    /// of theirs, so a dim tint is as red as a bright one.
    public init(red: Double, green: Double = 0, blue: Double = 0) {
        func held(_ value: Double, _ ceiling: Double) -> Double {
            value.isFinite ? min(max(value, 0), ceiling) : 0
        }
        let red = held(red, Self.maximumRed)
        let share = red / Self.maximumRed
        self.red = red
        self.green = held(green, Self.maximumGreen * share)
        self.blue = held(blue, Self.maximumBlue * share)
    }

    /// Relative luminance (WCAG): 0 for black, 1 for white.
    public var luminance: Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}

/// The five tints a deck is drawn with.
public struct YapNightPalette: Equatable, Sendable {
    /// Behind everything. Black, so an OLED screen is off there.
    public let background: YapNightTint
    /// The body of the deck.
    public let body: YapNightTint
    /// Outlines, ticks and the reels.
    public let line: YapNightTint
    /// The counter: the brightest thing on the screen.
    public let counter: YapNightTint
    /// The recording lamp.
    public let lamp: YapNightTint

    public var all: [YapNightTint] {
        [background, body, line, counter, lamp]
    }
}

// MARK: - Counter

/// The tape counter: how long the tape has run, or the time of night, in the same digits.
public enum YapTapeCounter {
    /// `00:00:00`, `07:42:05`.
    public static func elapsed(_ seconds: Double) -> String {
        let whole = Int(min(max(seconds.isFinite ? seconds : 0, 0), YapPlaybackTimeline.longest).rounded(.down))
        return text(whole / 3_600, whole / 60 % 60, whole % 60)
    }

    /// The time of day on a 24-hour clock: `23:41:08`.
    public static func clock(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        return text(parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }

    private static func text(_ hours: Int, _ minutes: Int, _ seconds: Int) -> String {
        String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    }
}

// MARK: - Deck

/// How one hardware deck is drawn in StandBy at night.
public struct YapStandByBedsideDeckSpec: Equatable, Sendable {
    public enum ReelStyle: String, Equatable, Sendable, CaseIterable {
        /// Monolith: one platter.
        case disc
        /// TE Composer: two small reels behind glass.
        case twinReels
        /// Alabaster: a ring with a mark on it.
        case halo
    }

    /// The fastest any reel turns: a third of a turn in ten seconds, seen but not watched.
    public static let maximumReelDegreesPerSecond = 12.0

    public let deck: YapHardwareDeckStyle
    public let palette: YapNightPalette
    public let reelStyle: ReelStyle
    /// Clockwise, while recording.
    public let reelDegreesPerSecond: Double
    /// Points. Thin lines light fewer pixels.
    public let lineWidth: Double

    public init(deck: YapHardwareDeckStyle) {
        self.deck = deck
        switch deck {
        case .monolith:
            palette = YapNightPalette(
                background: .black,
                body: YapNightTint(red: 0.07),
                line: YapNightTint(red: 0.28, green: 0.01),
                counter: YapNightTint(red: 0.60, green: 0.03),
                lamp: YapNightTint(red: 0.55)
            )
            reelStyle = .disc
            reelDegreesPerSecond = 9
            lineWidth = 1.5
        case .teComposer:
            palette = YapNightPalette(
                background: .black,
                body: YapNightTint(red: 0.09, green: 0.005),
                line: YapNightTint(red: 0.32, green: 0.02),
                counter: YapNightTint(red: 0.62, green: 0.05),
                lamp: YapNightTint(red: 0.58, green: 0.02)
            )
            reelStyle = .twinReels
            reelDegreesPerSecond = 12
            lineWidth = 1
        case .alabaster:
            palette = YapNightPalette(
                background: .black,
                body: YapNightTint(red: 0.05, green: 0.002, blue: 0.001),
                line: YapNightTint(red: 0.36, green: 0.02, blue: 0.01),
                counter: YapNightTint(red: 0.58, green: 0.04, blue: 0.015),
                lamp: YapNightTint(red: 0.54)
            )
            reelStyle = .halo
            reelDegreesPerSecond = 6
            lineWidth = 2
        }
    }

    /// Where the reels are after `seconds` of recording, from 0 up to 360. They stand still
    /// with Reduce Motion on.
    public func reelAngle(elapsed seconds: Double, reduceMotion: Bool = false) -> Double {
        guard !reduceMotion, seconds.isFinite, seconds > 0 else { return 0 }
        return (seconds * reelDegreesPerSecond).truncatingRemainder(dividingBy: 360)
    }

    /// The one tap: starts a capture on this deck.
    public func beginCapture(
        at date: Date = Date(),
        target: YapBedsideCaptureSession.Target = .tomorrowMorning,
        calendar: Calendar = .current
    ) -> YapBedsideCaptureSession {
        YapBedsideCaptureSession(deck: deck, startedAt: date, target: target, calendar: calendar)
    }
}

// MARK: - Capture

/// Something said in the dark, and the part of the Ambient timeline it is for.
public struct YapBedsideCaptureSession: Identifiable, Equatable, Sendable {
    public enum Target: String, Codable, CaseIterable, Sendable {
        /// Waiting at the top of the timeline in the morning.
        case tomorrowMorning
        /// Filed with the night it was said in.
        case tonight
    }

    /// The hour a night is over, and the next morning's timeline begins.
    public static let morningHour = 5

    public let id: UUID
    public let deck: YapHardwareDeckStyle
    public let startedAt: Date
    public let target: Target
    /// The day of the timeline it is shown on, `yyyy-MM-dd`.
    public let timelineDayKey: String
    /// Where on that day: the start of the morning, or when it was said.
    public let timelineAnchor: Date

    /// "Tomorrow morning" is the next one to come. Said at one at night it is a few hours
    /// away, on the date it already is. "Tonight" at that hour began on the date before.
    public init(
        id: UUID = UUID(),
        deck: YapHardwareDeckStyle,
        startedAt: Date,
        target: Target = .tomorrowMorning,
        calendar: Calendar = .current
    ) {
        self.id = id
        self.deck = deck
        self.startedAt = startedAt
        self.target = target
        let isBeforeMorning = calendar.component(.hour, from: startedAt) < Self.morningHour
        switch target {
        case .tomorrowMorning:
            let day = isBeforeMorning ? startedAt : Self.day(1, from: startedAt, calendar)
            timelineAnchor = calendar.date(bySettingHour: Self.morningHour, minute: 0, second: 0, of: day) ?? day
            timelineDayKey = YapVibesDates.dayKey(for: day, calendar: calendar)
        case .tonight:
            let day = isBeforeMorning ? Self.day(-1, from: startedAt, calendar) : startedAt
            timelineAnchor = startedAt
            timelineDayKey = YapVibesDates.dayKey(for: day, calendar: calendar)
        }
    }

    private static func day(_ days: Int, from date: Date, _ calendar: Calendar) -> Date {
        calendar.date(byAdding: .day, value: days, to: date) ?? date
    }

    /// The counter while it records.
    public func counter(at now: Date) -> String {
        YapTapeCounter.elapsed(now.timeIntervalSince(startedAt))
    }
}

// MARK: - Haptics

/// How the bedside deck says it heard the tap: by touch alone. There is no flash and no
/// sound to turn on here, so none can be.
public struct YapBedsideHaptic: Equatable, Sendable {
    public enum Moment: String, CaseIterable, Sendable {
        case started
        case saved
        case failed
    }

    /// 0 to 1.
    public let intensity: Double
    /// 0 is a soft thud, 1 a crisp click.
    public let sharpness: Double
    /// When each pulse begins, in seconds.
    public let pulses: [Double]

    /// Told apart in the dark by their count: one for started, two for saved, three for a
    /// recording that did not start.
    public init(_ moment: Moment) {
        switch moment {
        case .started: (intensity, sharpness, pulses) = (0.45, 0.2, [0])
        case .saved: (intensity, sharpness, pulses) = (0.4, 0.2, [0, 0.14])
        case .failed: (intensity, sharpness, pulses) = (0.55, 0.5, [0, 0.1, 0.2])
        }
    }
}
