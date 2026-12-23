import Foundation

// What the Meetings and Ambient tabs draw with, worked out here so it is the same wherever
// it is drawn and can be unit tested: who gets which color, which gradient stands in for a
// cover that has not been painted, the bands of a mood ribbon, and how a time is written on
// the rail.

// MARK: - Speakers

/// One speaker's color: a fill for dots and rails, and the same hue tuned for small text on
/// the warm paper canvas and on the charcoal one.
public struct YapSpeakerTint: Equatable, Hashable, Sendable {
    public var name: String
    public var fill: YapVibesRGBColor
    /// For a name set in 12 pt on the Light canvas.
    public var textOnPaper: YapVibesRGBColor
    /// For a name set in 12 pt on the Dark canvas.
    public var textOnCharcoal: YapVibesRGBColor

    public init(name: String, fill: YapVibesRGBColor) {
        self.name = name
        self.fill = fill
        self.textOnPaper = YapSpeakerPalette.readable(fill, on: YapSpeakerPalette.paper)
        self.textOnCharcoal = YapSpeakerPalette.readable(fill, on: YapSpeakerPalette.charcoal)
    }
}

/// "You" is always the caret orange. Everyone else gets one of six tints that keep well
/// away from it, so orange only ever means you.
public enum YapSpeakerPalette {
    /// `#FF5A1F`, the caret orange of the app icon.
    public static let youFill = YapVibesRGBColor(r: 1, g: 0.353, b: 0.122)
    /// `#F7F3EA`.
    public static let paper = YapVibesRGBColor(r: 0.969, g: 0.953, b: 0.918)
    /// `#131315`.
    public static let charcoal = YapVibesRGBColor(r: 0.075, g: 0.075, b: 0.082)

    /// No other speaker's hue comes closer to the orange than this, in degrees.
    public static let reservedHueDegrees = 30.0
    /// What a speaker's name has to reach against its canvas: WCAG AA for small text.
    public static let textContrast = 4.5

    public static let you = YapSpeakerTint(name: "You", fill: youFill)

    public static let others: [YapSpeakerTint] = [
        YapSpeakerTint(name: "Cobalt", fill: YapVibesRGBColor(r: 0.28, g: 0.58, b: 0.96)),
        YapSpeakerTint(name: "Emerald", fill: YapVibesRGBColor(r: 0.22, g: 0.74, b: 0.50)),
        YapSpeakerTint(name: "Violet", fill: YapVibesRGBColor(r: 0.68, g: 0.46, b: 0.94)),
        YapSpeakerTint(name: "Amber", fill: YapVibesRGBColor(r: 0.90, g: 0.74, b: 0.10)),
        YapSpeakerTint(name: "Rose", fill: YapVibesRGBColor(r: 0.88, g: 0.36, b: 0.58)),
        YapSpeakerTint(name: "Teal", fill: YapVibesRGBColor(r: 0.20, g: 0.70, b: 0.76)),
    ]

    private static let selfNames: Set<String> = ["you", "me"]

    public static func isYou(_ speaker: String) -> Bool {
        selfNames.contains(normalized(speaker))
    }

    /// The same speaker always gets the same tint, on every launch and every device.
    public static func tint(for speaker: String) -> YapSpeakerTint {
        if isYou(speaker) { return you }
        return others[Int(hash(normalized(speaker)) % UInt64(others.count))]
    }

    /// Tints for the people of one conversation, in the order they first spoke. Each keeps
    /// the tint it would get alone unless somebody earlier in the list already has it; then
    /// it takes the next free one, so two people in a room are never the same color while
    /// there are colors left.
    public static func tints(for speakers: [String]) -> [String: YapSpeakerTint] {
        var result: [String: YapSpeakerTint] = [:]
        var taken = Set<Int>()
        for speaker in speakers {
            let key = normalized(speaker)
            guard result[key] == nil else { continue }
            if isYou(speaker) {
                result[key] = you
                continue
            }
            var index = Int(hash(key) % UInt64(others.count))
            if taken.count < others.count {
                while taken.contains(index) { index = (index + 1) % others.count }
            }
            taken.insert(index)
            result[key] = others[index]
        }
        return result
    }

    /// Looks a speaker up in what `tints(for:)` returned.
    public static func tint(for speaker: String, in tints: [String: YapSpeakerTint]) -> YapSpeakerTint {
        tints[normalized(speaker)] ?? tint(for: speaker)
    }

    public static func normalized(_ speaker: String) -> String {
        speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 0 to 360.
    public static func hueDegrees(_ color: YapVibesRGBColor) -> Double {
        let high = max(color.r, color.g, color.b)
        let low = min(color.r, color.g, color.b)
        let delta = high - low
        guard delta > 0 else { return 0 }
        var hue: Double
        if high == color.r {
            hue = (color.g - color.b) / delta
        } else if high == color.g {
            hue = 2 + (color.b - color.r) / delta
        } else {
            hue = 4 + (color.r - color.g) / delta
        }
        hue *= 60
        return hue < 0 ? hue + 360 : hue
    }

    /// The shorter way round the color wheel between two hues, in degrees.
    public static func hueDistance(_ a: YapVibesRGBColor, _ b: YapVibesRGBColor) -> Double {
        let difference = abs(hueDegrees(a) - hueDegrees(b)).truncatingRemainder(dividingBy: 360)
        return min(difference, 360 - difference)
    }

    /// WCAG contrast ratio, 1 to 21.
    public static func contrast(_ a: YapVibesRGBColor, _ b: YapVibesRGBColor) -> Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        func luminance(_ color: YapVibesRGBColor) -> Double {
            0.2126 * linear(color.r) + 0.7152 * linear(color.g) + 0.0722 * linear(color.b)
        }
        let first = luminance(a)
        let second = luminance(b)
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    /// `color` pulled towards ink on a light canvas, or towards white on a dark one, just
    /// far enough to be read as small text. The hue is kept.
    public static func readable(_ color: YapVibesRGBColor, on canvas: YapVibesRGBColor) -> YapVibesRGBColor {
        let target = canvas.luminance > 0.5 ? 0.0 : 1.0
        var result = color
        var step = 0
        while contrast(result, canvas) < textContrast, step < 40 {
            step += 1
            let mix = Double(step) * 0.025
            result = YapVibesRGBColor(
                r: color.r + (target - color.r) * mix,
                g: color.g + (target - color.g) * mix,
                b: color.b + (target - color.b) * mix
            )
        }
        return result
    }

    /// FNV-1a with a splitmix64 finish, so "Speaker 1" and "Speaker 2" land apart.
    static func hash(_ text: String) -> UInt64 {
        var value: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value = value &* 1_099_511_628_211
        }
        value ^= value >> 30
        value = value &* 0xbf58_476d_1ce4_e5b9
        value ^= value >> 27
        value = value &* 0x94d0_49bb_1331_11eb
        value ^= value >> 31
        return value
    }
}

// MARK: - Covers

/// Three stops of a dark-grounded gradient: what a meeting or a day wears until it has a
/// painted cover or a photo.
public struct YapCoverTriad: Equatable, Hashable, Sendable {
    public var name: String
    public var ground: YapVibesRGBColor
    public var body: YapVibesRGBColor
    public var glow: YapVibesRGBColor

    /// The same three colors as a Vibes palette, for anything that tints itself from one.
    public var palette: YapVibesPalette {
        YapVibesPalette(dominant: body, secondary: ground, accent: glow)
    }
}

/// The ten gradients Yap for Mac gives a meeting with no cover yet, picked by the
/// meeting's id so a meeting looks the same on both.
public enum YapCuratedCovers {
    public static let triads: [YapCoverTriad] = [
        triad("Obsidian Kintsugi", (0.08, 0.08, 0.10), (0.30, 0.21, 0.12), (0.78, 0.55, 0.23)),
        triad("Solarized Heat Haze", (0.11, 0.06, 0.08), (0.49, 0.18, 0.12), (0.84, 0.48, 0.18)),
        triad("Violet Cobalt", (0.08, 0.07, 0.16), (0.31, 0.17, 0.53), (0.17, 0.38, 0.78)),
        triad("Nocturnal Sodium Glass", (0.05, 0.11, 0.13), (0.10, 0.29, 0.35), (0.77, 0.51, 0.19)),
        triad("Marsh Emerald", (0.05, 0.12, 0.10), (0.11, 0.37, 0.29), (0.31, 0.63, 0.49)),
        triad("Lunar Eclipse Chrome", (0.05, 0.09, 0.14), (0.09, 0.32, 0.45), (0.30, 0.66, 0.79)),
        triad("Venetian Clay Darkroom", (0.13, 0.07, 0.07), (0.48, 0.20, 0.15), (0.79, 0.46, 0.27)),
        triad("Velvet Crimson Lacquer", (0.12, 0.04, 0.08), (0.49, 0.11, 0.23), (0.76, 0.51, 0.24)),
        triad("Melodic Blue Tide", (0.04, 0.09, 0.16), (0.11, 0.31, 0.54), (0.18, 0.58, 0.66)),
        triad("Silver Halide Noir", (0.07, 0.09, 0.11), (0.20, 0.25, 0.33), (0.45, 0.52, 0.62)),
    ]

    /// Which of the ten `id` gets. The title is used only when there is no id.
    public static func index(forID id: String, title: String = "") -> Int {
        Int(YapSpeakerPalette.hash(id.isEmpty ? title : id) % UInt64(triads.count))
    }

    public static func triad(forID id: String, title: String = "") -> YapCoverTriad {
        triads[index(forID: id, title: title)]
    }

    private static func triad(
        _ name: String,
        _ ground: (Double, Double, Double),
        _ body: (Double, Double, Double),
        _ glow: (Double, Double, Double)
    ) -> YapCoverTriad {
        YapCoverTriad(
            name: name,
            ground: YapVibesRGBColor(r: ground.0, g: ground.1, b: ground.2),
            body: YapVibesRGBColor(r: body.0, g: body.1, b: body.2),
            glow: YapVibesRGBColor(r: glow.0, g: glow.1, b: glow.2)
        )
    }
}

// MARK: - Mood Ribbon

/// One stretch of a mood ribbon, as fractions of its width.
public struct YapMoodBand: Equatable, Sendable {
    /// 0 to 1.
    public var start: Double
    /// 0 to 1, after `start`.
    public var end: Double
    /// `nil` where nothing was read.
    public var mood: YapVibeMood?

    public init(start: Double, end: Double, mood: YapVibeMood?) {
        self.start = start
        self.end = end
        self.mood = mood
    }
}

public enum YapMoodRibbon {
    /// A meeting's moods in the order they happened. Neighbours in the same mood are one
    /// band, so a calm quarter of an hour is one stretch and not fifteen seams.
    public static func bands(samples: [YapVibesMoodSample], duration: Double) -> [YapMoodBand] {
        let sorted = samples.sorted { $0.t < $1.t }
        guard let first = sorted.first, let last = sorted.last else { return [] }
        // The last mood lasts to the end; when the end is unknown, as long as the average.
        let step = sorted.count > 1 ? (last.t - first.t) / Double(sorted.count - 1) : 1
        let end = max(duration, last.t + max(step, 0.001))
        guard end > 0 else { return [] }
        var bands: [YapMoodBand] = []
        for (index, sample) in sorted.enumerated() {
            let next = index + 1 < sorted.count ? sorted[index + 1].t : end
            // The first mood is read back to the start: a ribbon never opens on a blank.
            let from = index == 0 ? 0 : sample.t
            append(YapMoodBand(start: from / end, end: next / end, mood: YapVibeMood(wire: sample.mood)), to: &bands)
        }
        return bands
    }

    /// A breakdown with no timeline: each mood as wide as its share, calm first.
    public static func bands(shares: [YapVibesMoodShare]) -> [YapMoodBand] {
        let order: [YapVibeMood] = [.neutral, .happy, .sad, .surprised, .angry]
        let present = order.compactMap { mood -> (YapVibeMood, Double)? in
            guard let share = shares.first(where: { $0.vibeMood == mood }), share.fraction > 0 else { return nil }
            return (mood, share.fraction)
        }
        let total = present.reduce(0) { $0 + $1.1 }
        guard total > 0 else { return [] }
        var bands: [YapMoodBand] = []
        var cursor = 0.0
        for (mood, fraction) in present {
            let width = fraction / total
            bands.append(YapMoodBand(start: cursor, end: min(1, cursor + width), mood: mood))
            cursor += width
        }
        return bands
    }

    /// The moods of a run of turns between `start` and `end`, each lasting until the next
    /// turn that has one.
    public static func bands(turns: [YapTranscriptTurn], start: Date, end: Date) -> [YapMoodBand] {
        let duration = end.timeIntervalSince(start)
        let samples = turns.compactMap { turn -> YapVibesMoodSample? in
            guard let tag = turn.moodTag else { return nil }
            return YapVibesMoodSample(t: max(0, turn.timestamp.timeIntervalSince(start)), mood: YapVibeMood(tag).rawValue)
        }
        return bands(samples: samples, duration: max(0, duration))
    }

    private static func append(_ band: YapMoodBand, to bands: inout [YapMoodBand]) {
        let clamped = YapMoodBand(start: min(1, max(0, band.start)), end: min(1, max(0, band.end)), mood: band.mood)
        guard clamped.end > clamped.start else { return }
        if let last = bands.last, last.mood == clamped.mood {
            bands[bands.count - 1].end = clamped.end
        } else {
            bands.append(clamped)
        }
    }
}

// MARK: - How Times Are Written

public enum YapEditorialFormat {
    /// "10:14a" in the rail's time gutter.
    public static func railTime(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let hour = parts.hour ?? 0
        let minute = parts.minute ?? 0
        let twelve = hour % 12 == 0 ? 12 : hour % 12
        return String(format: "%d:%02d%@", twelve, minute, hour < 12 ? "a" : "p")
    }

    /// "8a", "12p", "4p" under the day scrubber. Midnight at the end of a day is "12a".
    public static func hourLabel(_ date: Date, calendar: Calendar = .current) -> String {
        let hour = calendar.component(.hour, from: date)
        let twelve = hour % 12 == 0 ? 12 : hour % 12
        return "\(twelve)\(hour < 12 ? "a" : "p")"
    }

    /// "42s", "4m", "1h 5m": how long something lasted, as short as it can be said.
    public static func compactDuration(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds).rounded())
        if whole < 60 { return "\(whole)s" }
        let minutes = Int((Double(whole) / 60).rounded())
        if minutes < 60 { return "\(minutes)m" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(rest)m"
    }

    /// "48 sec", "12 min", "1 hr 5 min".
    public static func duration(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds.isFinite ? seconds : 0).rounded())
        if whole < 60 { return "\(whole) sec" }
        let minutes = Int((Double(whole) / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60) hr" : "\(minutes / 60) hr \(rest) min"
    }

    /// "0:50", "24:10", "1:02:30".
    public static func clock(_ seconds: Double) -> String {
        let whole = Int(min(max(seconds.isFinite ? seconds : 0, 0), YapPlaybackTimeline.longest).rounded(.down))
        let hours = whole / 3600
        let minutes = (whole % 3600) / 60
        let rest = whole % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    /// "3,120 words", "1 word".
    public static func words(_ count: Int) -> String {
        "\(grouped(count)) \(count == 1 ? "word" : "words")"
    }

    /// "3,120".
    public static func grouped(_ value: Int) -> String {
        let digits = String(abs(value))
        var out = ""
        for (index, character) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(character)
        }
        return value < 0 ? "-" + out : out
    }

    /// "3 speakers", "1 speaker".
    public static func count(_ value: Int, _ singular: String, _ plural: String? = nil) -> String {
        "\(value) \(value == 1 ? singular : (plural ?? singular + "s"))"
    }

    /// "Maya, You" for the people of a moment. Names nobody gave ("Speaker", "Speaker 2",
    /// "Remote") are left out: they say how many, not who.
    public static func namedSpeakers(_ speakers: [String], limit: Int = 3) -> String? {
        let named = speakers.filter { !isGenericSpeaker($0) }
        guard !named.isEmpty else { return nil }
        return named.prefix(limit).joined(separator: ", ")
    }

    public static func isGenericSpeaker(_ speaker: String) -> Bool {
        let name = YapSpeakerPalette.normalized(speaker)
        return name.isEmpty || name == "speaker" || name.hasPrefix("speaker ") || name == "remote" || name == "room"
    }
}
