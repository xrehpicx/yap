import Foundation

// The cover of a meeting that has no painted one: a square piece of album art composed on
// this iPhone from what the meeting was.
//
// Nothing is drawn here. This file works out *what* to draw, as plain numbers:
//
//   fingerprint   what the cover is made from: the meeting's id, its moods and how much of
//                 it each one was, how many people spoke, how long it ran, the time of day,
//                 the sounds heard.
//   palette       five dark-grounded colors and one tone per mood.
//   recipe        a short stack of passes, each a list of shapes in a unit square with a
//                 gradient, a blur and a blend mode.
//
// `YapMeetingCoverRenderer` in the app turns a recipe into pixels with Core Graphics and
// Core Image. The same fingerprint and variant always give the same recipe, on every
// launch and every device, so a cover can be thrown away and made again.
//
// What a cover can be made of is three things: a fill, a glow and a path. There is no way
// to say "text" or "a photo of someone" in a recipe, which is the point: light, glass,
// water and architecture, nothing else.

// MARK: - Styles

public enum YapMeetingCoverStyle: String, CaseIterable, Codable, Sendable {
    /// A glass prism splitting one beam into a fan of colored light.
    case opticalPrism
    /// Ridgelines receding under a low sun or a high moon.
    case nocturneHorizon
    /// The grooves of a record, with the sheen that crosses them.
    case acousticRings
    /// Tall planes and a shaft of light falling between them.
    case architecturalLight
    /// Sunlight through moving water.
    case liquidCaustics
    /// Leaves throwing their shadow on a lit wall.
    case botanicalShadow

    public var displayName: String {
        switch self {
        case .opticalPrism: return "Optical Prism"
        case .nocturneHorizon: return "Nocturne Horizon"
        case .acousticRings: return "Acoustic Rings"
        case .architecturalLight: return "Architectural Light"
        case .liquidCaustics: return "Liquid Glass Caustics"
        case .botanicalShadow: return "Botanical Shadow"
        }
    }

    /// Every style, the ones that suit `mood` first. Regenerating walks down this list,
    /// so six taps show six different compositions.
    public static func order(for mood: YapVibeMood?) -> [YapMeetingCoverStyle] {
        switch mood {
        case .neutral?:
            return [.nocturneHorizon, .liquidCaustics, .acousticRings, .botanicalShadow, .architecturalLight, .opticalPrism]
        case .happy?:
            return [.opticalPrism, .botanicalShadow, .acousticRings, .liquidCaustics, .nocturneHorizon, .architecturalLight]
        case .surprised?:
            return [.liquidCaustics, .opticalPrism, .acousticRings, .architecturalLight, .nocturneHorizon, .botanicalShadow]
        case .angry?:
            return [.architecturalLight, .acousticRings, .opticalPrism, .nocturneHorizon, .liquidCaustics, .botanicalShadow]
        case .sad?:
            return [.botanicalShadow, .nocturneHorizon, .architecturalLight, .liquidCaustics, .acousticRings, .opticalPrism]
        case nil:
            return [.acousticRings, .architecturalLight, .nocturneHorizon, .opticalPrism, .liquidCaustics, .botanicalShadow]
        }
    }
}

// MARK: - Fingerprint

/// What a cover is made from. Everything in it is coarse on purpose: a meeting does not
/// get another cover because it ran a minute longer.
public struct YapMeetingCoverFingerprint: Equatable, Hashable, Sendable {
    public enum Daypart: String, Sendable, CaseIterable {
        case dawn, day, dusk, night

        public init(hour: Int) {
            switch hour {
            case 5..<9: self = .dawn
            case 9..<16: self = .day
            case 16..<20: self = .dusk
            default: self = .night
            }
        }
    }

    public struct MoodWeight: Equatable, Hashable, Sendable {
        public var mood: YapVibeMood
        /// Tenths of the meeting, 1 to 10.
        public var tenths: Int
    }

    public var meetingID: String
    /// Stands in for the id when there is none. A meeting keeps its cover when it is
    /// renamed.
    public var title: String
    public var dominantMood: YapVibeMood?
    /// The moods of the meeting, largest first.
    public var moods: [MoodWeight]
    /// 0 to 6.
    public var speakers: Int
    /// 0 under five minutes, 1 under twenty, 2 under forty-five, 3 beyond.
    public var length: Int
    public var daypart: Daypart
    /// The sounds heard, lowercased and in order: "applause", "laughter", "music".
    public var sounds: [String]

    public init(
        meetingID: String,
        title: String = "",
        dominantMood: YapVibeMood? = nil,
        moodShares: [(mood: YapVibeMood, fraction: Double)] = [],
        speakerCount: Int = 0,
        durationSeconds: Double = 0,
        hour: Int = 12,
        sounds: [String] = []
    ) {
        self.meetingID = meetingID
        self.title = title
        var weights: [YapVibeMood: Double] = [:]
        for share in moodShares where share.fraction > 0 { weights[share.mood, default: 0] += share.fraction }
        let total = weights.values.reduce(0, +)
        self.moods = total > 0
            ? YapVibeMood.allCases.compactMap { mood -> MoodWeight? in
                guard let weight = weights[mood] else { return nil }
                let tenths = Int((weight / total * 10).rounded())
                return tenths > 0 ? MoodWeight(mood: mood, tenths: tenths) : nil
            }.sorted { $0.tenths != $1.tenths ? $0.tenths > $1.tenths : $0.mood.rawValue < $1.mood.rawValue }
            : []
        self.dominantMood = dominantMood ?? moods.first?.mood
        self.speakers = min(6, max(0, speakerCount))
        switch durationSeconds {
        case ..<300: length = 0
        case ..<1200: length = 1
        case ..<2700: length = 2
        default: length = 3
        }
        self.daypart = Daypart(hour: hour)
        self.sounds = Array(Set(sounds.map { $0.lowercased() }.filter { !$0.isEmpty })).sorted().prefix(4).map { $0 }
    }

    /// The fingerprint of a meeting in the library.
    public init(entry: YapMeetingLibraryEntry, calendar: Calendar = .current) {
        var shares: [(mood: YapVibeMood, fraction: Double)] = []
        var sounds: [String] = []
        if let vibes = entry.vibes {
            shares = vibes.moods.compactMap { share in share.vibeMood.map { ($0, share.fraction) } }
            sounds = vibes.sounds.map(\.label)
        }
        if shares.isEmpty {
            var counts: [YapVibeMood: Double] = [:]
            for turn in entry.turns {
                if let tag = turn.moodTag { counts[YapVibeMood(tag), default: 0] += 1 }
            }
            shares = counts.map { ($0.key, $0.value) }
        }
        if sounds.isEmpty {
            let ambient: Set<YapSoundTag> = [.laughter, .applause, .music, .crowd, .typing, .birds, .weather, .water]
            sounds = entry.turns.flatMap(\.soundTags).filter(ambient.contains).map(\.rawValue)
        }
        self.init(
            meetingID: entry.id,
            title: entry.title,
            dominantMood: entry.vibeMood,
            moodShares: shares,
            speakerCount: entry.speakerCount,
            durationSeconds: entry.durationSeconds,
            hour: calendar.component(.hour, from: entry.startedAt),
            sounds: sounds
        )
    }

    /// What a day's cover is filed under: `day-2027-01-15`.
    public static func dayID(_ date: String) -> String {
        "day-\(date)"
    }

    /// The fingerprint of a day that has no painted cover and no photo: what a day only
    /// this iPhone knows about is composed from.
    ///
    /// Coarser than a meeting's. A meeting is over when it gets its cover; today is not,
    /// and must not get another one with every sentence. Moods count in quarters, only the
    /// two sounds heard most are in it, and there is no hour: a day has all of them.
    public init(day: YapVibesDay) {
        let felt = day.moods.isEmpty ? day.conversationMoods : day.moods
        self.init(
            meetingID: Self.dayID(day.date),
            dominantMood: day.vibeMood,
            moodShares: felt.compactMap { share in
                share.vibeMood.map { ($0, (share.fraction * 4).rounded() / 4) }
            },
            speakerCount: day.meetingCount,
            durationSeconds: (day.speakingMinutes + day.listeningMinutes) * 60,
            sounds: day.topSounds.prefix(2).map(\.label)
        )
    }

    /// How much of the meeting was anything but calm, with the lively sounds counted in:
    /// 0 is a quiet hour, 1 is a room that never settled.
    public var energy: Double {
        let total = moods.reduce(0) { $0 + $1.tenths }
        var value = 0.25
        if total > 0 {
            let lively = moods.reduce(0.0) { sum, weight in
                let pull: Double
                switch weight.mood {
                case .neutral: pull = 0
                case .sad: pull = 0.35
                case .happy: pull = 0.7
                case .surprised: pull = 0.9
                case .angry: pull = 1
                }
                return sum + pull * Double(weight.tenths)
            }
            value = lively / Double(total)
        }
        for sound in sounds where ["laughter", "applause", "music", "crowd"].contains(sound) { value += 0.08 }
        return min(1, max(0, value))
    }

    var seedText: String {
        meetingID.isEmpty ? title : meetingID
    }
}

// MARK: - Palette

/// The colors of one cover, darkest first.
public struct YapCoverPalette: Equatable, Sendable {
    /// Near black, with a tint.
    public var ground: YapVibesRGBColor
    public var deep: YapVibesRGBColor
    public var body: YapVibesRGBColor
    public var glow: YapVibesRGBColor
    /// The brightest highlight: an edge catching the light.
    public var spark: YapVibesRGBColor
    /// One per mood of the meeting, as many of each as its share: what repeated things
    /// (beams, ridges, grooves) are colored from, in order.
    public var tones: [YapVibesRGBColor]
    public var name: String

    /// The same colors as the three a Vibes cover has.
    public var vibesPalette: YapVibesPalette {
        YapVibesPalette(dominant: body, secondary: ground, accent: glow)
    }

    func tone(_ index: Int) -> YapVibesRGBColor {
        tones.isEmpty ? glow : tones[((index % tones.count) + tones.count) % tones.count]
    }
}

// MARK: - Recipe

public struct YapCoverPoint: Equatable, Sendable {
    /// 0 at the left edge, 1 at the right.
    public var x: Double
    /// 0 at the top edge, 1 at the bottom.
    public var y: Double

    public init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }
}

/// One stop of a gradient.
public struct YapCoverStop: Equatable, Sendable {
    public var color: YapVibesRGBColor
    public var alpha: Double
    /// 0 to 1 along the gradient.
    public var location: Double
}

public struct YapCoverLayer: Equatable, Sendable {
    public enum Shape: Equatable, Sendable {
        /// The whole square.
        case fill
        /// A soft round light: the first stop at its center, the last at its edge.
        case glow(center: YapCoverPoint, radius: Double)
        /// A run of points, filled, or drawn as a line `stroke` wide. `smooth` rounds it
        /// into one curve through the points; without it the corners stay corners.
        case path(points: [YapCoverPoint], closed: Bool, stroke: Double?, smooth: Bool)
    }

    public var shape: Shape
    public var stops: [YapCoverStop]
    /// Where a fill's or a path's gradient starts and ends.
    public var from: YapCoverPoint
    public var to: YapCoverPoint
}

/// Layers drawn over each other, then blurred together and laid over what is there.
public struct YapCoverPass: Equatable, Sendable {
    public enum Blend: String, Sendable, CaseIterable {
        case normal, screen, add, multiply, softLight, overlay, hardLight
    }

    public var blend: Blend
    /// Of the cover's side: 0.01 is ten pixels at 1024.
    public var blur: Double
    public var opacity: Double
    public var layers: [YapCoverLayer]
}

public struct YapMeetingCoverRecipe: Equatable, Sendable {
    public var style: YapMeetingCoverStyle
    public var variant: Int
    public var palette: YapCoverPalette
    public var passes: [YapCoverPass]
    /// 0 to 1: how much film grain.
    public var grain: Double
    /// 0 to 1: how far the corners fall off.
    public var vignette: Double
    /// Moves the grain, so two covers do not share one pattern.
    public var grainOffset: YapCoverPoint
    /// Names this exact cover: the file made from it is kept until this changes.
    public var signature: String

    public var layerCount: Int {
        passes.reduce(0) { $0 + $1.layers.count }
    }
}

// MARK: - Composing

public enum YapMeetingCoverArt {
    /// Goes up when what a recipe draws changes, so covers made before are made again.
    public static let version = 1
    public static let pixels = 1024

    public static func style(for fingerprint: YapMeetingCoverFingerprint, variant: Int = 0) -> YapMeetingCoverStyle {
        let order = YapMeetingCoverStyle.order(for: fingerprint.dominantMood)
        // One of the three that suit the mood best, by the meeting; then down the list.
        // Three, so that a week of calm meetings is not a week of one composition.
        let start = Int(YapSpeakerPalette.hash(fingerprint.seedText) % 3)
        let index = (start + max(0, variant)) % order.count
        return order[index]
    }

    /// Names the cover a fingerprint and a variant give, without composing it.
    public static func signature(for fingerprint: YapMeetingCoverFingerprint, variant: Int = 0) -> String {
        var text = "v\(version)|\(fingerprint.seedText)|\(max(0, variant))|\(fingerprint.dominantMood?.rawValue ?? "-")"
        text += "|" + fingerprint.moods.map { "\($0.mood.rawValue)\($0.tenths)" }.joined(separator: ",")
        text += "|\(fingerprint.speakers)|\(fingerprint.length)|\(fingerprint.daypart.rawValue)"
        text += "|" + fingerprint.sounds.joined(separator: ",")
        // And which composition that comes to, so a cover made under another rule for
        // choosing one is not mistaken for this one.
        text += "|" + style(for: fingerprint, variant: variant).rawValue
        return String(YapSpeakerPalette.hash(text), radix: 16)
    }

    // MARK: Palette

    /// Which of the ten curated grounds suit a mood.
    static func triadNames(for mood: YapVibeMood?) -> [String] {
        switch mood {
        case .happy?: return ["Solarized Heat Haze", "Obsidian Kintsugi", "Marsh Emerald", "Venetian Clay Darkroom"]
        case .surprised?: return ["Violet Cobalt", "Nocturnal Sodium Glass", "Melodic Blue Tide", "Lunar Eclipse Chrome"]
        case .angry?: return ["Velvet Crimson Lacquer", "Venetian Clay Darkroom", "Solarized Heat Haze"]
        case .sad?: return ["Lunar Eclipse Chrome", "Silver Halide Noir", "Violet Cobalt", "Melodic Blue Tide"]
        case .neutral?: return ["Marsh Emerald", "Melodic Blue Tide", "Nocturnal Sodium Glass", "Lunar Eclipse Chrome", "Obsidian Kintsugi"]
        case nil: return YapCuratedCovers.triads.map(\.name)
        }
    }

    static func moodTone(_ mood: YapVibeMood) -> YapVibesRGBColor {
        switch mood {
        case .happy: return YapVibesRGBColor(r: 0.98, g: 0.72, b: 0.28)
        case .surprised: return YapVibesRGBColor(r: 0.30, g: 0.84, b: 0.70)
        case .angry: return YapVibesRGBColor(r: 0.94, g: 0.32, b: 0.36)
        case .sad: return YapVibesRGBColor(r: 0.48, g: 0.52, b: 0.96)
        case .neutral: return YapVibesRGBColor(r: 0.62, g: 0.80, b: 0.88)
        }
    }

    public static func palette(for fingerprint: YapMeetingCoverFingerprint, variant: Int = 0) -> YapCoverPalette {
        let names = triadNames(for: fingerprint.dominantMood)
        let styles = YapMeetingCoverStyle.allCases.count
        // Once round the styles, the colors move on too.
        let turn = max(0, variant) / styles
        let pick = Int((YapSpeakerPalette.hash(fingerprint.seedText) >> 8) % UInt64(names.count))
        let name = names[(pick + turn) % names.count]
        let triad = YapCuratedCovers.triads.first { $0.name == name } ?? YapCuratedCovers.triads[0]

        // The light of the hour it was recorded in.
        let light: (color: YapVibesRGBColor, amount: Double, level: Double)
        switch fingerprint.daypart {
        case .dawn: light = (YapVibesRGBColor(r: 1.0, g: 0.74, b: 0.62), 0.20, 1.04)
        case .day: light = (YapVibesRGBColor(r: 1.0, g: 0.98, b: 0.92), 0.12, 1.08)
        case .dusk: light = (YapVibesRGBColor(r: 1.0, g: 0.60, b: 0.26), 0.22, 1.0)
        case .night: light = (YapVibesRGBColor(r: 0.42, g: 0.52, b: 0.96), 0.16, 0.88)
        }
        let ground = scale(triad.ground, 0.78)
        let body = scale(mix(triad.body, light.color, light.amount * 0.4), light.level)
        let glow = scale(mix(triad.glow, light.color, light.amount), min(1.1, light.level + 0.04))
        let spark = mix(glow, YapVibesRGBColor(r: 1, g: 0.97, b: 0.92), 0.62)

        var tones: [YapVibesRGBColor] = []
        for weight in fingerprint.moods {
            let tone = mix(glow, moodTone(weight.mood), weight.mood == fingerprint.dominantMood ? 0.28 : 0.62)
            tones += Array(repeating: tone, count: max(1, weight.tenths))
        }
        if tones.isEmpty { tones = [glow, mix(glow, body, 0.45), spark] }
        // Spread, so the smaller moods sit among the larger and not at the end.
        var spread: [YapVibesRGBColor] = []
        let stride = max(1, Int((Double(tones.count) * 0.618).rounded()) | 1)
        var cursor = 0
        var used = Set<Int>()
        while spread.count < tones.count {
            while used.contains(cursor % tones.count) { cursor += 1 }
            used.insert(cursor % tones.count)
            spread.append(tones[cursor % tones.count])
            cursor += stride
        }
        return YapCoverPalette(
            ground: ground, deep: mix(ground, body, 0.5), body: body, glow: glow, spark: spark,
            tones: spread, name: triad.name
        )
    }

    static func mix(_ a: YapVibesRGBColor, _ b: YapVibesRGBColor, _ amount: Double) -> YapVibesRGBColor {
        let t = min(1, max(0, amount))
        return YapVibesRGBColor(r: a.r + (b.r - a.r) * t, g: a.g + (b.g - a.g) * t, b: a.b + (b.b - a.b) * t)
    }

    static func scale(_ color: YapVibesRGBColor, _ amount: Double) -> YapVibesRGBColor {
        YapVibesRGBColor(r: color.r * amount, g: color.g * amount, b: color.b * amount)
    }

    // MARK: Recipe

    public static func recipe(for fingerprint: YapMeetingCoverFingerprint, variant: Int = 0) -> YapMeetingCoverRecipe {
        let style = style(for: fingerprint, variant: variant)
        let palette = palette(for: fingerprint, variant: variant)
        var composer = YapCoverComposer(
            fingerprint: fingerprint,
            palette: palette,
            random: YapCoverRandom(seed: YapSpeakerPalette.hash("\(fingerprint.seedText)|\(max(0, variant))|\(style.rawValue)"))
        )
        switch style {
        case .opticalPrism: composer.opticalPrism()
        case .nocturneHorizon: composer.nocturneHorizon()
        case .acousticRings: composer.acousticRings()
        case .architecturalLight: composer.architecturalLight()
        case .liquidCaustics: composer.liquidCaustics()
        case .botanicalShadow: composer.botanicalShadow()
        }
        return YapMeetingCoverRecipe(
            style: style,
            variant: max(0, variant),
            palette: palette,
            passes: composer.passes,
            grain: 0.35 + 0.25 * composer.random.unit(),
            vignette: style == .acousticRings ? 0.5 : 0.62,
            grainOffset: YapCoverPoint(composer.random.unit(), composer.random.unit()),
            signature: signature(for: fingerprint, variant: variant)
        )
    }
}

/// Splitmix64: the same numbers from the same seed, everywhere.
struct YapCoverRandom: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &+ 0x9e37_79b9_7f4a_7c15
        var value = state
        value = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
        value = (value ^ (value >> 27)) &* 0x94d0_49bb_1331_11eb
        return value ^ (value >> 31)
    }

    /// 0 up to 1.
    mutating func unit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }

    mutating func range(_ low: Double, _ high: Double) -> Double {
        low + (high - low) * unit()
    }

    mutating func int(_ low: Int, _ high: Int) -> Int {
        guard high > low else { return low }
        return low + Int(next() % UInt64(high - low + 1))
    }

    mutating func flip() -> Bool {
        next() & 1 == 0
    }
}

// MARK: - The Six Compositions

private typealias P = YapCoverPoint

struct YapCoverComposer {
    let fingerprint: YapMeetingCoverFingerprint
    let palette: YapCoverPalette
    var random: YapCoverRandom
    var passes: [YapCoverPass] = []

    private var energy: Double { fingerprint.energy }
    /// Two to six: one of something per person who spoke.
    private var voices: Int { min(6, max(2, fingerprint.speakers)) }

    // MARK: Building Blocks

    private func stop(_ color: YapVibesRGBColor, _ alpha: Double, _ location: Double) -> YapCoverStop {
        YapCoverStop(color: color, alpha: min(1, max(0, alpha)), location: location)
    }

    private func flat(_ color: YapVibesRGBColor, _ alpha: Double) -> [YapCoverStop] {
        [stop(color, alpha, 0), stop(color, alpha, 1)]
    }

    private func wash(_ stops: [YapCoverStop], from: P, to: P) -> YapCoverLayer {
        YapCoverLayer(shape: .fill, stops: stops, from: from, to: to)
    }

    private func glow(_ center: P, _ radius: Double, _ color: YapVibesRGBColor, _ alpha: Double) -> YapCoverLayer {
        YapCoverLayer(
            shape: .glow(center: center, radius: radius),
            stops: [stop(color, alpha, 0), stop(color, alpha * 0.42, 0.42), stop(color, 0, 1)],
            from: center, to: center
        )
    }

    /// A filled shape with corners: a prism's face, a wall.
    private func shape(_ points: [P], _ stops: [YapCoverStop], from: P, to: P) -> YapCoverLayer {
        YapCoverLayer(shape: .path(points: points, closed: true, stroke: nil, smooth: false), stops: stops, from: from, to: to)
    }

    /// A filled shape with none: a disc, a ridge, a leaf.
    private func curve(_ points: [P], _ stops: [YapCoverStop], from: P, to: P) -> YapCoverLayer {
        YapCoverLayer(shape: .path(points: points, closed: true, stroke: nil, smooth: true), stops: stops, from: from, to: to)
    }

    private func line(
        _ points: [P], closed: Bool = false, smooth: Bool = false, width: Double, _ stops: [YapCoverStop], from: P, to: P
    ) -> YapCoverLayer {
        YapCoverLayer(shape: .path(points: points, closed: closed, stroke: width, smooth: smooth), stops: stops, from: from, to: to)
    }

    private mutating func pass(_ blend: YapCoverPass.Blend, blur: Double = 0, opacity: Double = 1, _ layers: [YapCoverLayer]) {
        guard !layers.isEmpty else { return }
        passes.append(YapCoverPass(blend: blend, blur: blur, opacity: opacity, layers: layers))
    }

    private func circle(_ center: P, _ radius: Double, from: Double = 0, to: Double = 2 * .pi, steps: Int = 128) -> [P] {
        let count = max(8, Int(Double(steps) * abs(to - from) / (2 * .pi)))
        return (0...count).map { index in
            let angle = from + (to - from) * Double(index) / Double(count)
            return P(center.x + cos(angle) * radius, center.y + sin(angle) * radius)
        }
    }

    /// A closed curve that wanders in and out of a circle.
    private func blob(_ center: P, _ radius: Double, lobes: Int, depth: Double, phase: Double, squash: Double = 1) -> [P] {
        (0..<144).map { index in
            let angle = 2 * Double.pi * Double(index) / 144
            let wobble = 0.6 * sin(Double(lobes) * angle + phase) + 0.4 * sin(Double(lobes + 2) * angle - phase * 1.7)
            let reach = radius * (1 + depth * wobble)
            return P(center.x + cos(angle) * reach, center.y + sin(angle) * reach * squash)
        }
    }

    /// Where a ridgeline is at `x`.
    private func ridge(_ x: Double, baseline: Double, amplitude: Double, cycles: Double, phase: Double, tilt: Double) -> Double {
        baseline + tilt * (x - 0.5)
            + amplitude * (0.62 * sin(2 * .pi * (cycles * x + phase)) + 0.38 * sin(2 * .pi * (cycles * 2.3 * x + phase * 1.7)))
    }

    /// The ground the darkest tone of the cover, lit from one side. Every cover starts
    /// with it, so every cover reaches its edges.
    private mutating func ground(lightFrom light: P, lift: Double = 1) {
        let far = P(1 - light.x, 1 - light.y)
        pass(.normal, [
            wash([stop(palette.deep, 1, 0), stop(palette.ground, 1, 0.55), stop(AC.scale(palette.ground, 0.55), 1, 1)], from: light, to: far),
            glow(light, 0.85, palette.body, 0.5 * lift),
        ])
    }

    /// Where the light comes from, by the hour the meeting was recorded.
    private mutating func lightPoint() -> P {
        switch fingerprint.daypart {
        case .dawn: return P(random.range(0.08, 0.3), random.range(0.22, 0.4))
        case .day: return P(random.range(0.35, 0.65), random.range(0.04, 0.16))
        case .dusk: return P(random.range(0.7, 0.92), random.range(0.3, 0.46))
        case .night: return P(random.range(0.58, 0.82), random.range(0.1, 0.24))
        }
    }

    // MARK: Optical Prism

    /// Slabs of glass standing in a beam of light, each one tinting what passes through
    /// it and throwing a narrow fan of color off its lit edge.
    mutating func opticalPrism() {
        let fromLeft = random.flip()
        let side: Double = fromLeft ? 1 : -1
        let light = P(fromLeft ? 0.06 : 0.94, random.range(0.06, 0.2))
        ground(lightFrom: light, lift: 0.5)
        let floor = random.range(0.8, 0.86)

        // The beam: one wide soft band across the square, and the line at its heart.
        let rise = random.range(0.3, 0.46)
        let start = P(fromLeft ? -0.1 : 1.1, random.range(0.12, 0.24))
        let end = P(fromLeft ? 1.1 : -0.1, start.y + rise)
        func beamY(_ x: Double) -> Double { start.y + (end.y - start.y) * (x - start.x) / (end.x - start.x) }
        let half = random.range(0.05, 0.08)
        let band = [P(start.x, start.y - half), P(end.x, end.y - half), P(end.x, end.y + half), P(start.x, start.y + half)]
        pass(.screen, blur: 0.04, opacity: 0.55, [
            shape(band, [stop(palette.spark, 0.7, 0), stop(palette.glow, 0.25, 1)], from: start, to: end),
        ])
        pass(.screen, blur: 0.002, opacity: 0.8, [
            line([start, end], width: 0.0026, [stop(palette.spark, 0.95, 0), stop(palette.spark, 0.2, 1)], from: start, to: end),
        ])

        // The slabs, back to front. They lean the same way and overlap.
        let count = voices + 1
        let lean = random.range(0.03, 0.09) * side
        var x = 0.5 - Double(count) * 0.075 + random.range(-0.04, 0.04)
        for index in 0..<count {
            let width = random.range(0.11, 0.19)
            let height = random.range(0.42, 0.74)
            let base = floor + random.range(-0.015, 0.03)
            let top = base - height
            let tone = palette.tone(index)
            let quad = [P(x + lean, top), P(x + width + lean, top), P(x + width, base), P(x, base)]
            let crossing = beamY(x + width / 2)
            // The glass: clear at the top, deepening towards its foot.
            pass(.screen, blur: 0.0012, opacity: 0.9, [
                shape(quad, [
                    stop(AC.mix(tone, palette.spark, 0.25), 0.34, 0), stop(tone, 0.2, 0.5), stop(palette.deep, 0.1, 1),
                ], from: P(x, top), to: P(x, base)),
            ])
            // Where the beam is inside it, it takes the slab's color.
            let inside = [
                P(x + lean * 0.6, crossing - half * 1.2), P(x + width + lean * 0.6, crossing - half * 0.6),
                P(x + width + lean * 0.4, crossing + half * 1.4), P(x + lean * 0.4, crossing + half * 0.8),
            ]
            pass(.add, blur: 0.012, opacity: 0.6, [
                shape(inside, [stop(tone, 0.85, 0), stop(tone, 0.25, 1)], from: inside[0], to: inside[2]),
            ])
            // Its edges: the one facing the light is bright from top to foot.
            let litX = fromLeft ? x : x + width
            let farX = fromLeft ? x + width : x
            pass(.screen, blur: 0.0012, [
                line([P(litX + lean, top), P(litX, base)], width: 0.003,
                     [stop(palette.spark, 0.95, 0), stop(tone, 0.25, 1)], from: P(litX, top), to: P(litX, base)),
                line([P(farX + lean, top), P(farX, base)], width: 0.0016,
                     [stop(tone, 0.55, 0), stop(tone, 0.05, 1)], from: P(farX, top), to: P(farX, base)),
                line([quad[0], quad[1]], width: 0.0024, flat(AC.mix(tone, palette.spark, 0.6), 0.8), from: quad[0], to: quad[1]),
            ])
            // The fan of color it throws on the floor behind it.
            var fan: [YapCoverLayer] = []
            let origin = P(farX + lean * 0.4, crossing + half * 0.4)
            for ray in 0..<3 {
                let angle = 0.5 + Double(ray) * 0.13 + 0.2 * energy
                let reach = random.range(0.34, 0.5)
                let tip = P(origin.x + side * cos(angle) * reach, origin.y + sin(angle) * reach)
                let tipB = P(origin.x + side * cos(angle + 0.1) * reach, origin.y + sin(angle + 0.1) * reach)
                let color = palette.tone(index + ray + 1)
                fan.append(shape([origin, tip, tipB], [stop(color, 0.8, 0), stop(color, 0, 1)], from: origin, to: tip))
            }
            pass(.screen, blur: 0.014, opacity: 0.7, fan)
            // What it leaves on the floor.
            let mirror = [P(x, base), P(x + width, base), P(x + width - lean, base + height * 0.3), P(x - lean, base + height * 0.3)]
            pass(.screen, blur: 0.01, opacity: 0.4, [
                shape(mirror, [stop(tone, 0.5, 0), stop(tone, 0, 1)], from: P(x, base), to: P(x, base + height * 0.3)),
            ])
            x += width * random.range(0.5, 0.86)
        }
        pass(.screen, blur: 0.09, opacity: 0.5, [glow(P(0.5, beamY(0.5)), 0.42, palette.glow, 0.6)])
    }

    // MARK: Nocturne Horizon

    mutating func nocturneHorizon() {
        let light = lightPoint()
        let horizon = random.range(0.5, 0.6)
        let far = P(light.x, 1)
        // The sky: deepest overhead, lit along the horizon.
        pass(.normal, [
            wash([
                stop(AC.scale(palette.ground, 0.8), 1, 0), stop(palette.deep, 1, 0.38),
                stop(AC.mix(palette.body, palette.glow, 0.25), 1, horizon), stop(palette.deep, 1, 1),
            ], from: P(0.5, 0), to: P(0.5, 1)),
            glow(P(light.x, horizon), 0.75, palette.glow, 0.5),
        ])

        // The sun or the moon, and the haze around it.
        let low = fingerprint.daypart == .dawn || fingerprint.daypart == .dusk
        let disc = P(light.x, low ? horizon - random.range(0.03, 0.1) : light.y + 0.06)
        let radius = low ? random.range(0.085, 0.12) : random.range(0.05, 0.075)
        pass(.screen, blur: 0.07, [glow(disc, radius * 4.4, palette.glow, 0.75)])
        pass(.screen, blur: 0.004, [
            curve(circle(disc, radius), [stop(palette.spark, 1, 0), stop(palette.glow, 0.92, 1)],
                  from: P(disc.x, disc.y - radius), to: P(disc.x, disc.y + radius)),
        ])

        // Ridgelines, the far ones pale and soft, the near ones dark and sharp.
        let ridges = 3 + fingerprint.length + (voices > 3 ? 1 : 0)
        for index in 0..<ridges {
            let depth = Double(index) / Double(max(1, ridges - 1))
            let baseline = horizon + 0.02 + depth * (0.36 - 0.02)
            let amplitude = (0.018 + 0.05 * depth) * (0.7 + 0.9 * energy)
            let cycles = random.range(0.7, 1.5) * (1.6 - depth * 0.7)
            let phase = random.unit()
            let tilt = random.range(-0.05, 0.05)
            var points = (0...96).map { step -> P in
                let x = -0.02 + 1.04 * Double(step) / 96
                return P(x, ridge(x, baseline: baseline, amplitude: amplitude, cycles: cycles, phase: phase, tilt: tilt))
            }
            let crest = points
            points += [P(1.02, 1.05), P(-0.02, 1.05)]
            let tone = palette.tone(index)
            let top = AC.mix(AC.mix(palette.body, tone, 0.3), palette.ground, depth * 0.72)
            let bottom = AC.mix(palette.deep, palette.ground, 0.3 + depth * 0.7)
            pass(.normal, blur: 0.004 * (1 - depth) + 0.0006, [
                curve(points, [stop(top, 0.96, 0), stop(bottom, 1, 1)], from: P(0.5, baseline - amplitude), to: P(0.5, min(1, baseline + 0.3))),
            ])
            // The light along each crest, strongest under the sun.
            pass(.screen, blur: 0.002 + 0.004 * (1 - depth), opacity: 0.9 - depth * 0.35, [
                line(crest, smooth: true, width: 0.0022, [
                    stop(tone, 0, 0), stop(palette.spark, 0.85, 0.5), stop(tone, 0, 1),
                ], from: P(disc.x - 0.42, baseline), to: P(disc.x + 0.42, baseline)),
            ])
        }

        // The light laid down across everything in front of it.
        let column = [
            P(disc.x - radius * 0.5, horizon), P(disc.x + radius * 0.5, horizon),
            P(far.x + radius * 2.4, 1.05), P(far.x - radius * 2.4, 1.05),
        ]
        pass(.screen, blur: 0.045, opacity: 0.55, [
            shape(column, [stop(palette.glow, 0.7, 0), stop(palette.glow, 0, 1)], from: P(disc.x, horizon), to: P(disc.x, 1)),
        ])
        // Mist in the valleys.
        pass(.screen, blur: 0.09, opacity: 0.4, [
            glow(P(random.range(0.15, 0.85), horizon + 0.14), 0.45, AC.mix(palette.body, palette.spark, 0.3), 0.6),
        ])
    }

    // MARK: Acoustic Rings

    mutating func acousticRings() {
        let light = lightPoint()
        ground(lightFrom: light, lift: 0.5)
        let center = P(random.range(0.3, 0.7), random.range(0.36, 0.7))
        let outer = random.range(0.62, 0.78)
        let label = random.range(0.11, 0.15)

        // The disc: black, a little lighter than the ground it lies on.
        pass(.normal, blur: 0.002, [
            curve(circle(center, outer), [stop(AC.scale(palette.ground, 0.5), 1, 0), stop(AC.scale(palette.deep, 0.7), 1, 1)],
                  from: P(center.x - outer, center.y - outer), to: P(center.x + outer, center.y + outer)),
        ])

        // Grooves, in bands: one band of color per person who spoke.
        let bands = voices
        var grooves: [YapCoverLayer] = []
        var tinted: [YapCoverLayer] = []
        let count = 34 + fingerprint.length * 6
        for index in 0..<count {
            let t = Double(index) / Double(count - 1)
            let radius = label + 0.03 + t * (outer - label - 0.045) + random.range(-0.0015, 0.0015)
            let band = min(bands - 1, Int(t * Double(bands)))
            let tone = palette.tone(band)
            // A gap between tracks: a few grooves in a row left out.
            let gap = (index % max(5, count / bands)) == 0
            if gap { continue }
            let width = random.range(0.0011, 0.0026)
            grooves.append(line(circle(center, radius), closed: true, smooth: true, width: width,
                                flat(AC.mix(palette.deep, tone, 0.26), random.range(0.4, 0.85)),
                                from: center, to: center))
            if index % 3 == 0 {
                tinted.append(line(circle(center, radius), closed: true, smooth: true, width: width * 1.6, flat(tone, random.range(0.2, 0.42)), from: center, to: center))
            }
        }
        pass(.normal, blur: 0.0006, grooves)
        pass(.screen, blur: 0.004, opacity: 0.8, tinted)

        // The sheen: two wedges of light across the grooves, opposite each other.
        let sheen = atan2(light.y - center.y, light.x - center.x)
        var wedges: [YapCoverLayer] = []
        for turn in [0.0, Double.pi] {
            let width = random.range(0.2, 0.34) * (turn == 0 ? 1 : 0.7)
            for step in 0..<22 {
                let t = Double(step) / 21
                let radius = label + 0.035 + t * (outer - label - 0.05)
                let tone = AC.mix(palette.tone(min(bands - 1, Int(t * Double(bands)))), palette.spark, 0.5)
                let middle = sheen + turn
                wedges.append(line(circle(center, radius, from: middle - width, to: middle + width, steps: 128), smooth: true, width: 0.008,
                                   [stop(tone, 0, 0), stop(tone, turn == 0 ? 0.6 : 0.34, 0.5), stop(tone, 0, 1)],
                                   from: P(center.x + cos(middle - width) * radius, center.y + sin(middle - width) * radius),
                                   to: P(center.x + cos(middle + width) * radius, center.y + sin(middle + width) * radius)))
            }
        }
        pass(.screen, blur: 0.012, opacity: 0.9, wedges)
        pass(.add, blur: 0.003, opacity: 0.35, wedges)

        // The label, and the hole in the middle of it.
        let labelTone = palette.tone(0)
        pass(.normal, blur: 0.0012, [
            curve(circle(center, label), [stop(AC.mix(labelTone, palette.spark, 0.25), 1, 0), stop(AC.mix(palette.body, labelTone, 0.4), 1, 1)],
                  from: P(center.x - label, center.y - label), to: P(center.x + label, center.y + label)),
            line(circle(center, label * 0.72), closed: true, smooth: true, width: 0.0014, flat(palette.ground, 0.35), from: center, to: center),
            line(circle(center, label * 0.36), closed: true, smooth: true, width: 0.0012, flat(palette.ground, 0.3), from: center, to: center),
            curve(circle(center, label * 0.13), flat(AC.scale(palette.ground, 0.4), 1), from: center, to: center),
        ])
        pass(.screen, blur: 0.0015, [
            line(circle(center, label, from: sheen - 1.2, to: sheen + 1.2), smooth: true, width: 0.0022,
                 [stop(palette.spark, 0, 0), stop(palette.spark, 0.9, 0.5), stop(palette.spark, 0, 1)],
                 from: P(center.x + cos(sheen - 1.2) * label, center.y + sin(sheen - 1.2) * label),
                 to: P(center.x + cos(sheen + 1.2) * label, center.y + sin(sheen + 1.2) * label)),
            line(circle(center, outer, from: sheen - 0.8, to: sheen + 0.8), smooth: true, width: 0.0026,
                 [stop(palette.spark, 0, 0), stop(palette.spark, 0.7, 0.5), stop(palette.spark, 0, 1)],
                 from: P(center.x + cos(sheen - 0.8) * outer, center.y + sin(sheen - 0.8) * outer),
                 to: P(center.x + cos(sheen + 0.8) * outer, center.y + sin(sheen + 0.8) * outer)),
        ])
        pass(.screen, blur: 0.08, opacity: 0.6, [glow(center, label * 3.2, labelTone, 0.5)])
    }

    // MARK: Architectural Light

    /// An arcade: a dark wall with arched openings, the light behind them, and the shape
    /// of each arch laid out across the floor.
    mutating func architecturalLight() {
        let fromLeft = random.flip()
        let side: Double = fromLeft ? 1 : -1
        let floor = random.range(0.62, 0.7)
        // The wall, darkest at the top, and the floor running towards us.
        pass(.normal, [
            wash([stop(AC.scale(palette.ground, 0.55), 1, 0), stop(AC.mix(palette.ground, palette.deep, 0.6), 1, floor), stop(palette.deep, 1, 1)],
                 from: P(0.5, 0), to: P(0.5, 1)),
            shape([P(-0.05, floor), P(1.05, floor), P(1.05, 1.05), P(-0.05, 1.05)],
                  [stop(AC.mix(palette.deep, palette.body, 0.3), 1, 0), stop(AC.scale(palette.ground, 0.5), 1, 1)],
                  from: P(0.5, floor), to: P(0.5, 1)),
        ])

        let count = min(5, voices)
        let margin = random.range(0.07, 0.11)
        let pitch = (1 - margin * 2) / Double(count)
        let width = pitch * random.range(0.56, 0.68)
        let top = random.range(0.14, 0.22)
        let lean = side * random.range(0.5, 0.85)
        let stretch = random.range(0.9, 1.2)
        let depth = width * 0.13

        func arch(_ center: Double, inset: Double = 0) -> [P] {
            let radius = width / 2 - inset
            var points = [P(center - radius, floor)]
            for step in 0...40 {
                let angle = Double.pi + Double.pi * Double(step) / 40
                points.append(P(center + cos(angle) * radius, top + width / 2 + sin(angle) * radius))
            }
            points.append(P(center + radius, floor))
            return points
        }

        var openings: [YapCoverLayer] = []
        var reveals: [YapCoverLayer] = []
        var rims: [YapCoverLayer] = []
        var patches: [YapCoverLayer] = []
        for index in 0..<count {
            let center = margin + pitch * (Double(index) + 0.5)
            let tone = palette.tone(index)
            let shape = arch(center)
            // What is beyond the wall: sky at the top of the arch, haze at its foot.
            openings.append(self.shape(shape, [
                stop(AC.mix(tone, palette.spark, 0.5), 1, 0), stop(AC.mix(palette.glow, tone, 0.4), 1, 0.55), stop(AC.mix(palette.body, palette.glow, 0.5), 1, 1),
            ], from: P(center, top), to: P(center, floor)))
            // The thickness of the wall, on the side away from the light.
            let wallX = fromLeft ? center + width / 2 : center - width / 2
            reveals.append(self.shape([
                P(wallX, top + width / 2), P(wallX - side * depth, top + width / 2 + depth * 0.6),
                P(wallX - side * depth, floor), P(wallX, floor),
            ], [stop(AC.mix(palette.deep, tone, 0.2), 0.95, 0), stop(AC.scale(palette.ground, 0.7), 0.95, 1)],
               from: P(wallX, top), to: P(wallX, floor)))
            rims.append(line(shape, width: 0.0026, [stop(palette.spark, 0.9, 0), stop(tone, 0.2, 1)], from: P(center, top), to: P(center, floor)))
            // The arch again, on the floor: sheared away from the light and fading out.
            let thrown = shape.map { P($0.x + lean * (floor - $0.y) * 0.55, floor + (floor - $0.y) * stretch * 0.62) }
            patches.append(self.shape(thrown, [
                stop(AC.mix(palette.glow, tone, 0.35), 0.82, 0), stop(tone, 0.28, 0.6), stop(tone, 0, 1),
            ], from: P(center, floor), to: P(center + lean * 0.3, 1.02)))
        }
        pass(.normal, blur: 0.0012, openings)
        pass(.normal, blur: 0.0014, reveals)
        pass(.screen, blur: 0.0014, opacity: 0.8, rims)
        pass(.screen, blur: 0.008, opacity: 0.9, patches)
        pass(.screen, blur: 0.05, opacity: 0.4, patches)

        // The air in front of the openings, and a little of the light on the wall above.
        pass(.screen, blur: 0.08, opacity: 0.55, [
            glow(P(0.5 - side * 0.1, floor - 0.12), 0.55, palette.glow, 0.6),
            glow(P(0.5 + side * 0.2, floor + 0.16), 0.4, palette.tone(1), 0.4),
        ])
        // The line where wall meets floor.
        pass(.multiply, blur: 0.006, opacity: 0.5, [
            line([P(-0.05, floor), P(1.05, floor)], width: 0.006, flat(AC.scale(palette.ground, 0.3), 0.9), from: P(0, floor), to: P(1, floor)),
        ])
    }

    // MARK: Liquid Glass Caustics

    /// The net of light the sun draws on the bottom of a pool: cells of calm with bright
    /// seams between them, bent by the water.
    mutating func liquidCaustics() {
        let light = lightPoint()
        ground(lightFrom: light, lift: 0.55)
        // The depth of the water: color pooling in a few places.
        var pools: [YapCoverLayer] = []
        for index in 0..<(voices + 1) {
            let center = P(random.range(0.05, 0.95), random.range(0.05, 0.95))
            let tone = AC.mix(palette.body, palette.tone(index), 0.5)
            pools.append(curve(blob(center, random.range(0.2, 0.36), lobes: random.int(2, 4), depth: 0.22, phase: random.range(0, 6)),
                               [stop(tone, 0.5, 0), stop(palette.deep, 0.08, 1)],
                               from: P(center.x - 0.3, center.y - 0.3), to: P(center.x + 0.3, center.y + 0.3)))
        }
        pass(.screen, blur: 0.075, opacity: 0.7, pools)

        // One point per cell, scattered off a grid. A livelier meeting ripples finer.
        let grid = 5 + Int((2.4 * energy).rounded()) + (fingerprint.length > 1 ? 1 : 0)
        let cell = 1.5 / Double(grid)
        var sites: [P] = []
        for row in 0..<grid {
            for column in 0..<grid {
                sites.append(P(
                    -0.25 + (Double(column) + 0.5 + random.range(-0.38, 0.38)) * cell,
                    -0.25 + (Double(row) + 0.5 + random.range(-0.38, 0.38)) * cell
                ))
            }
        }
        // The water bends every seam the same way, so neighbours still meet.
        let swell = (random.range(0.012, 0.022), random.range(1.2, 2.2), random.range(0, 1), random.range(1.4, 2.6), random.range(0, 1))
        func bent(_ point: P) -> P {
            P(point.x + swell.0 * sin(2 * .pi * (swell.1 * point.y + swell.2)),
              point.y + swell.0 * sin(2 * .pi * (swell.3 * point.x + swell.4)))
        }

        var soft: [YapCoverLayer] = []
        var seams: [YapCoverLayer] = []
        var cores: [YapCoverLayer] = []
        for (index, site) in sites.enumerated() {
            var polygon = Self.cell(of: index, in: sites)
            guard polygon.count >= 3 else { continue }
            // Drawn a little inside its edge, so two cells leave two lines with dark between.
            let pull = random.range(0.86, 0.95)
            polygon = polygon.map { P(site.x + ($0.x - site.x) * pull, site.y + ($0.y - site.y) * pull) }
            var outline: [P] = []
            for corner in polygon.indices {
                let from = polygon[corner]
                let to = polygon[(corner + 1) % polygon.count]
                for step in 0..<5 {
                    let t = Double(step) / 5
                    outline.append(bent(P(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t)))
                }
            }
            guard outline.contains(where: { $0.x > -0.05 && $0.x < 1.05 && $0.y > -0.05 && $0.y < 1.05 }) else { continue }
            let tone = AC.mix(palette.tone(index), palette.spark, 0.4)
            // Brightest towards the light.
            let near = max(0, 1 - hypot(site.x - light.x, site.y - light.y) / 1.15)
            soft.append(line(outline, closed: true, smooth: true, width: 0.011, flat(tone, 0.22 + 0.4 * near), from: site, to: site))
            seams.append(line(outline, closed: true, smooth: true, width: 0.0042, flat(tone, 0.4 + 0.5 * near), from: site, to: site))
            cores.append(line(outline, closed: true, smooth: true, width: 0.0016, flat(palette.spark, 0.35 + 0.6 * near), from: site, to: site))
        }
        pass(.screen, blur: 0.016, opacity: 0.8, soft)
        pass(.add, blur: 0.003, opacity: 0.7, seams)
        pass(.screen, blur: 0.0009, opacity: 0.9, cores)

        // Glass lying in it: lenses that gather the light.
        for index in 0..<random.int(1, 2) {
            let center = P(random.range(0.22, 0.78), random.range(0.22, 0.78))
            let radius = random.range(0.14, 0.22)
            let tone = palette.tone(index + 1)
            let points = blob(center, radius, lobes: 2, depth: 0.05, phase: random.range(0, 6))
            pass(.softLight, blur: 0.004, opacity: 0.9, [
                curve(points, [stop(palette.spark, 0.55, 0), stop(tone, 0.12, 0.6), stop(palette.ground, 0.45, 1)],
                      from: P(center.x - radius, center.y - radius), to: P(center.x + radius, center.y + radius)),
            ])
            pass(.screen, blur: 0.0018, opacity: 0.9, [
                line(points, closed: true, smooth: true, width: 0.003, [stop(palette.spark, 0.95, 0), stop(tone, 0.08, 0.55), stop(palette.spark, 0.45, 1)],
                     from: P(center.x - radius, center.y - radius), to: P(center.x + radius, center.y + radius)),
            ])
            pass(.screen, blur: 0.03, opacity: 0.6, [
                glow(P(center.x + radius * 0.35, center.y + radius * 0.4), radius * 0.6, AC.mix(tone, palette.spark, 0.5), 0.8),
            ])
        }
        pass(.screen, blur: 0.1, opacity: 0.4, [glow(light, 0.6, palette.spark, 0.5)])
    }

    /// Everything nearer to one site than to any other: a square, cut down by the line
    /// halfway to each of the others.
    static func cell(of index: Int, in sites: [YapCoverPoint]) -> [YapCoverPoint] {
        let site = sites[index]
        var polygon = [P(-0.6, -0.6), P(1.6, -0.6), P(1.6, 1.6), P(-0.6, 1.6)]
        for (other, point) in sites.enumerated() where other != index {
            let middle = P((site.x + point.x) / 2, (site.y + point.y) / 2)
            let normal = P(point.x - site.x, point.y - site.y)
            func outside(_ p: P) -> Double { (p.x - middle.x) * normal.x + (p.y - middle.y) * normal.y }
            var kept: [P] = []
            for corner in polygon.indices {
                let a = polygon[corner]
                let b = polygon[(corner + 1) % polygon.count]
                let da = outside(a)
                let db = outside(b)
                if da <= 0 { kept.append(a) }
                if (da < 0 && db > 0) || (da > 0 && db < 0) {
                    let t = da / (da - db)
                    kept.append(P(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t))
                }
            }
            polygon = kept
            if polygon.count < 3 { return [] }
        }
        return polygon
    }

    // MARK: Botanical Shadow

    /// A window's light on a wall, and the shadow of palm fronds across it.
    mutating func botanicalShadow() {
        let fromLeft = random.flip()
        let light = P(fromLeft ? 0.1 : 0.9, random.range(0.1, 0.3))
        // The wall: warm where the window's light falls, dark towards the corners.
        pass(.normal, [
            wash([stop(AC.mix(palette.deep, palette.body, 0.6), 1, 0), stop(palette.deep, 1, 0.5), stop(AC.scale(palette.ground, 0.7), 1, 1)],
                 from: light, to: P(1 - light.x, 1)),
        ])
        // The window, thrown across it at a slant: two or three panes.
        let lean = (fromLeft ? 1 : -1) * random.range(0.1, 0.2)
        let panes = random.int(2, 3)
        let paneWidth = panes == 2 ? random.range(0.3, 0.36) : random.range(0.2, 0.25)
        let gap = 0.03
        let span = Double(panes) * paneWidth + Double(panes - 1) * gap
        let left = (1 - span) / 2 - lean / 2 + random.range(-0.03, 0.03)
        let top = random.range(0.07, 0.12)
        let bottom = random.range(0.86, 0.93)
        var window: [YapCoverLayer] = []
        for pane in 0..<panes {
            let x = left + Double(pane) * (paneWidth + gap)
            let tone = AC.mix(palette.glow, palette.tone(pane), 0.3)
            window.append(shape(
                [P(x, top), P(x + paneWidth, top), P(x + paneWidth + lean, bottom), P(x + lean, bottom)],
                [stop(AC.mix(tone, palette.spark, 0.45), 0.95, 0), stop(tone, 0.7, 0.55), stop(AC.mix(palette.body, tone, 0.4), 0.45, 1)],
                from: P(x, top), to: P(x + lean, bottom)
            ))
        }
        pass(.screen, blur: 0.012, opacity: 0.95, window)
        pass(.screen, blur: 0.09, opacity: 0.35, window)

        // Fronds between the window and the wall: a curved stem, and slender leaflets
        // each side of it, longest a third of the way along.
        let fronds = 2 + (voices > 3 ? 1 : 0)
        let shade = AC.scale(palette.ground, 0.32)
        for index in 0..<fronds {
            let near = Double(index) / Double(max(1, fronds - 1))
            let fromTop = index % 2 == 0
            let start = fromTop
                ? P(random.range(0.55, 0.95) - (fromLeft ? 0 : 0.5), -0.08)
                : P(fromLeft ? 1.08 : -0.08, random.range(0.35, 0.75))
            let target = P(random.range(0.3, 0.7), random.range(0.4, 0.7))
            let length = random.range(0.8, 1.05)
            let heading = atan2(target.y - start.y, target.x - start.x)
            let bend = random.range(0.5, 0.9) * (random.flip() ? 1 : -1)
            let joints = 26
            var stem: [P] = []
            var leaves: [YapCoverLayer] = []
            var point = start
            for joint in 0...joints {
                let t = Double(joint) / Double(joints)
                let angle = heading + bend * (t - 0.3)
                stem.append(point)
                if joint > 1 {
                    // Short at the base, longest a third along, a point at the tip.
                    let envelope = pow(sin(.pi * pow(t, 0.62)), 0.8)
                    let size = (0.07 + 0.2 * envelope) * (0.9 + 0.25 * near)
                    for sign in [-1.0, 1.0] {
                        let out = angle + sign * (1.02 - 0.5 * t) + random.range(-0.05, 0.05)
                        // Each leaflet droops a little towards its end.
                        let tip = P(point.x + cos(out) * size, point.y + sin(out) * size + size * 0.12)
                        leaves.append(curve(leaf(from: point, to: tip, width: size * 0.07), flat(shade, 0.95), from: point, to: tip))
                    }
                }
                let step = length / Double(joints)
                point = P(point.x + cos(angle) * step, point.y + sin(angle) * step)
            }
            leaves.append(line(stem, smooth: true, width: 0.0045, flat(shade, 0.95), from: start, to: target))
            pass(.multiply, blur: 0.0025 + 0.007 * near, opacity: 0.82 - 0.16 * near, leaves)
        }

        // The warmth of the light in the room.
        pass(.screen, blur: 0.11, opacity: 0.35, [glow(P(left + span / 2, 0.42), 0.55, palette.glow, 0.5)])
    }

    /// A leaf: two curves from its base to its tip.
    private func leaf(from base: P, to tip: P, width: Double) -> [P] {
        let dx = tip.x - base.x
        let dy = tip.y - base.y
        let length = max(0.0001, hypot(dx, dy))
        let nx = -dy / length
        let ny = dx / length
        var points: [P] = []
        let steps = 14
        for step in 0...steps {
            let t = Double(step) / Double(steps)
            // Widest a little before the middle, pointed at the tip.
            let bulge = width * sin(.pi * pow(t, 0.8))
            points.append(P(base.x + dx * t + nx * bulge, base.y + dy * t + ny * bulge))
        }
        for step in stride(from: steps - 1, through: 1, by: -1) {
            let t = Double(step) / Double(steps)
            let bulge = width * sin(.pi * pow(t, 0.8))
            points.append(P(base.x + dx * t - nx * bulge, base.y + dy * t - ny * bulge))
        }
        return points
    }
}

private typealias AC = YapMeetingCoverArt

// MARK: - Which Cover A Meeting Shows

/// What the user chose for a meeting's cover. Empty: whatever the meeting would have by
/// itself.
public struct YapMeetingCoverChoice: Codable, Equatable, Sendable {
    /// Which of the generated covers: 0 is the first, each "New Cover" is one more.
    public var variant: Int?
    /// A photo taken during the meeting, shown as its cover.
    public var photoID: UUID?

    public init(variant: Int? = nil, photoID: UUID? = nil) {
        self.variant = variant
        self.photoID = photoID
    }

    public var isEmpty: Bool {
        variant == nil && photoID == nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        variant = (try? c.decodeIfPresent(Int.self, forKey: .variant)).map { max(0, $0) }
        photoID = try? c.decodeIfPresent(UUID.self, forKey: .photoID)
    }
}

/// The cover a meeting shows, and where it comes from.
public struct YapMeetingCover: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// No cover is shown, only the lock: the meeting is locked, or Privacy Lock is on.
        case hidden
        /// Still being recorded: it has no cover until it is over.
        case pending
        /// The cover the paired Mac painted.
        case mac
        /// A photo taken during the meeting.
        case photo
        /// Composed here.
        case generated
    }

    public var source: Source
    /// The generated cover's number.
    public var variant: Int
    public var style: YapMeetingCoverStyle?
    /// Names the generated cover: the file made for it is this one's until it changes.
    public var signature: String?
    /// `<id>.jpg` in `visual-moments/`.
    public var photoFilename: String?
    public var photoID: UUID?
    /// The Mac's cover.
    public var reference: YapArtworkReference?
    /// Where the generated cover is on this iPhone, once it has been made.
    public var localCoverURL: URL?
    /// The cover's own colors: the glow under the sleeve, the wash on the cards.
    public var palette: YapVibesPalette?
    /// The user picked this cover themselves.
    public var isChosen: Bool

    public init(
        source: Source = .pending,
        variant: Int = 0,
        style: YapMeetingCoverStyle? = nil,
        signature: String? = nil,
        photoFilename: String? = nil,
        photoID: UUID? = nil,
        reference: YapArtworkReference? = nil,
        localCoverURL: URL? = nil,
        palette: YapVibesPalette? = nil,
        isChosen: Bool = false
    ) {
        self.source = source
        self.variant = variant
        self.style = style
        self.signature = signature
        self.photoFilename = photoFilename
        self.photoID = photoID
        self.reference = reference
        self.localCoverURL = localCoverURL
        self.palette = palette
        self.isChosen = isChosen
    }

    /// Which cover a meeting shows, the first of these there is:
    ///
    ///   - the lock, for a meeting that is locked and for every one while Privacy Lock is on;
    ///   - a photo the user picked, while that photo is still here and may be shown;
    ///   - the cover the Mac painted, when it sent one, whatever was asked for here before;
    ///   - the cover composed here, the first one or the one the user asked for. Until its file
    ///     has been made (`localCoverURL`) the sleeve wears a gradient.
    ///
    /// - Parameters:
    ///   - photos: the photos taken during this meeting that may be shown now.
    public static func resolve(
        entry: YapMeetingLibraryEntry,
        choice: YapMeetingCoverChoice?,
        photos: [YapVisualMoment],
        privacyLockEnabled: Bool = false,
        calendar: Calendar = .current
    ) -> YapMeetingCover {
        guard !entry.isLocked, !privacyLockEnabled else { return YapMeetingCover(source: .hidden) }
        if let id = choice?.photoID, let photo = photos.first(where: { $0.id == id }) {
            return YapMeetingCover(
                source: .photo, photoFilename: photo.imageFilename, photoID: id,
                palette: photo.dominantPalette, isChosen: true
            )
        }
        if let vibes = entry.vibes, let artworkID = vibes.artworkId {
            let reference = YapArtworkReference(id: artworkID, etag: vibes.artworkEtag)
            return YapMeetingCover(source: .mac, reference: reference, palette: vibes.palette)
        }
        // A cover is made from how the meeting went, which is not known until it is over.
        guard !entry.isRecording else { return YapMeetingCover(source: .pending) }
        let chosen = choice?.variant
        let fingerprint = YapMeetingCoverFingerprint(entry: entry, calendar: calendar)
        let variant = max(0, chosen ?? 0)
        return YapMeetingCover(
            source: .generated,
            variant: variant,
            style: YapMeetingCoverArt.style(for: fingerprint, variant: variant),
            signature: YapMeetingCoverArt.signature(for: fingerprint, variant: variant),
            palette: YapMeetingCoverArt.palette(for: fingerprint, variant: variant).vibesPalette,
            isChosen: chosen != nil
        )
    }
}

public extension YapMeetingLibraryEntry {
    /// Whether another cover can be composed for it ("New Cover"). Not while it is recorded,
    /// not behind a lock, and not over a cover the Mac painted, which comes first.
    var canComposeCover: Bool {
        !isRecording && !isLocked && cover.source != .hidden && vibes?.artworkId == nil
    }
}

public extension YapSharedStore {
    /// Remembers which cover the user picked for a meeting. An empty choice forgets it.
    @discardableResult
    func setMeetingCover(id: String, _ choice: YapMeetingCoverChoice?) -> YapMeetingAnnotations {
        var annotations = loadMeetingAnnotations()
        let next = choice?.isEmpty == false ? choice : nil
        guard annotations.covers[id] != next else { return annotations }
        annotations.covers[id] = next
        saveMeetingAnnotationRecord(annotations)
        return annotations
    }
}
