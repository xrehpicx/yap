import Foundation

// Day Look: the gentle colour a photo or a clip is shown in, worked out from its day's Vibes.
//
//   Recipe      eight small numbers and a day (`YapLookRecipe`), kept with the photo they were
//               taken with, and sent to the Mac beside it
//   Cube        what the recipe does to every colour, as a 33 × 33 × 33 table (`YapDayLook.cube`)
//   Look Off    anything with writing on it is shown as it is (`YapLookBypass`)
//   Room Look   a clip leans cool in a calm room and warm in a lively one (`YapRoomLook`)
//
// A look is only ever drawn. The file of a photo is never graded, and its text is read from the
// file. No recipe goes past its bounds, whoever wrote it, and none has grain or a vignette.
//
// This file is the same in Yap for iPhone and Yap for Mac, byte for byte, and tests on both sides
// hold it to that. It uses nothing but adding, multiplying and dividing, so that the table comes
// out the same on both.

// MARK: - Recipe

/// What the user said about the look of one photo. Nothing said leaves it to `YapLookBypass`.
public enum YapLookChoice: String, Codable, Equatable, Hashable, Sendable {
    case on
    case off
}

/// A look, as it is kept and sent: under 200 bytes of JSON. Every number is within its bounds from
/// the moment there is a recipe.
public struct YapLookRecipe: Equatable, Hashable, Sendable {
    public static let temperatureBounds = -0.15...0.15
    public static let saturationBounds = -0.08...0.08
    public static let contrastBounds = -0.06...0.06
    public static let splitToneBounds = 0.0...0.08

    /// `yyyy-MM-dd`: the day whose Vibes it was made from.
    public let day: String
    /// Cool below zero, warm above.
    public let temperature: Double
    public let saturation: Double
    public let contrast: Double
    /// How much of the two hues there is.
    public let splitTone: Double
    /// The hue the shadows lean to, and the one the light does, `0..<1` round the wheel.
    public let shadowHue: Double
    public let lightHue: Double
    public var choice: YapLookChoice?
    /// The iPhone's word on whether the photo is of something written, for the Mac to go by. `nil`
    /// where it is kept: the photo's own record says.
    public var isDocument: Bool?

    /// `nil` for a day that is not one.
    public init?(
        day: String, temperature: Double = 0, saturation: Double = 0, contrast: Double = 0, splitTone: Double = 0,
        shadowHue: Double = 0, lightHue: Double = 0, choice: YapLookChoice? = nil, isDocument: Bool? = nil
    ) {
        guard Self.isDay(day) else { return nil }
        self.day = day
        self.temperature = Self.bounded(temperature, Self.temperatureBounds)
        self.saturation = Self.bounded(saturation, Self.saturationBounds)
        self.contrast = Self.bounded(contrast, Self.contrastBounds)
        self.splitTone = Self.bounded(splitTone, Self.splitToneBounds)
        self.shadowHue = Self.hue(shadowHue)
        self.lightHue = Self.hue(lightHue)
        self.choice = choice
        self.isDocument = isDocument
    }

    /// The same look with another temperature, still within its bounds.
    public func warmed(by amount: Double) -> YapLookRecipe {
        YapLookRecipe(
            day: day, temperature: temperature + (amount.isFinite ? amount : 0), saturation: saturation,
            contrast: contrast, splitTone: splitTone, shadowHue: shadowHue, lightHue: lightHue, choice: choice,
            isDocument: isDocument
        ) ?? self
    }

    public func choosing(_ choice: YapLookChoice?) -> YapLookRecipe {
        var next = self
        next.choice = choice
        return next
    }

    /// Two recipes with the same key draw the same picture.
    public var drawingKey: String {
        "\(temperature)|\(saturation)|\(contrast)|\(splitTone)|\(shadowHue)|\(lightHue)"
    }

    /// Three decimals say all there is to see, and keep the JSON short.
    private static func bounded(_ value: Double, _ bounds: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return 0 }
        let kept = min(bounds.upperBound, max(bounds.lowerBound, value))
        return (kept * 1_000).rounded() / 1_000
    }

    private static func hue(_ value: Double) -> Double {
        guard value.isFinite, abs(value) < 1_000 else { return 0 }
        let turned = ((value - value.rounded(.down)) * 1_000).rounded() / 1_000
        return turned >= 1 ? 0 : turned
    }

    /// `2026-12-23` and nothing else: a recipe that came from elsewhere carries no other text.
    static func isDay(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 10, bytes[4] == 0x2D, bytes[7] == 0x2D else { return false }
        for (index, byte) in bytes.enumerated() where index != 4 && index != 7 {
            guard byte >= 0x30, byte <= 0x39 else { return false }
        }
        func number(_ at: Int) -> Int { Int(bytes[at] - 0x30) * 10 + Int(bytes[at + 1] - 0x30) }
        return (1...12).contains(number(5)) && (1...31).contains(number(8))
    }
}

extension YapLookRecipe: Codable {
    private enum CodingKeys: String, CodingKey {
        case day, choice
        case temperature = "temp"
        case saturation = "sat"
        case contrast = "con"
        case splitTone = "split"
        case shadowHue = "shadow"
        case lightHue = "light"
        case isDocument = "doc"
    }

    /// A number that is missing or unreadable is none of it. Without a day there is no recipe.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func number(_ key: CodingKeys) -> Double { ((try? c.decodeIfPresent(Double.self, forKey: key)) ?? nil) ?? 0 }
        guard let recipe = YapLookRecipe(
            day: try c.decode(String.self, forKey: .day), temperature: number(.temperature),
            saturation: number(.saturation), contrast: number(.contrast), splitTone: number(.splitTone),
            shadowHue: number(.shadowHue), lightHue: number(.lightHue),
            choice: (try? c.decodeIfPresent(YapLookChoice.self, forKey: .choice)) ?? nil,
            isDocument: (try? c.decodeIfPresent(Bool.self, forKey: .isDocument)) ?? nil
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .day, in: c, debugDescription: "Not a day")
        }
        self = recipe
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(day, forKey: .day)
        try c.encode(temperature, forKey: .temperature)
        try c.encode(saturation, forKey: .saturation)
        try c.encode(contrast, forKey: .contrast)
        try c.encode(splitTone, forKey: .splitTone)
        try c.encode(shadowHue, forKey: .shadowHue)
        try c.encode(lightHue, forKey: .lightHue)
        try c.encodeIfPresent(choice, forKey: .choice)
        try c.encodeIfPresent(isDocument, forKey: .isDocument)
    }
}

// MARK: - Day Look

public enum YapDayLook {
    /// What a day's Vibes say, as far as a look goes by it.
    public struct Day: Equatable, Sendable {
        public var day: String
        /// `0...100`.
        public var chillScore: Int?
        /// How much of the day was in each mood, by its name on the wire.
        public var moods: [String: Double]
        /// Red, green and blue of the day's accent, `0...1`.
        public var accent: [Double]?

        public init(day: String, chillScore: Int? = nil, moods: [String: Double] = [:], accent: [Double]? = nil) {
            self.day = day
            self.chillScore = chillScore
            self.moods = moods
            self.accent = accent
        }
    }

    /// In a fixed order, so that the sums come out the same every time.
    private static let moods: [(name: String, warmth: Double, energy: Double)] = [
        ("neutral", -0.20, -0.30), ("happy", 0.80, 0.50), ("surprised", 0.50, 1.00), ("sad", -0.70, -0.80),
        ("angry", 0.60, 0.40)
    ]

    /// The look of a day, or `nil` for one nothing is known of: there is no look without Vibes.
    public static func recipe(for day: Day) -> YapLookRecipe? {
        var total = 0.0, warmth = 0.0, energy = 0.0
        for mood in moods {
            guard let share = day.moods[mood.name], share.isFinite, share > 0 else { continue }
            total += share
            warmth += share * mood.warmth
            energy += share * mood.energy
        }
        guard total > 0 || day.chillScore != nil else { return nil }
        if total > 0 {
            warmth /= total
            energy /= total
        }
        if let chill = day.chillScore {
            // A calm day is softer, and one that was not has more to it.
            let calm = (Double(min(100, max(0, chill))) - 50) / 50
            energy = energy * 0.6 - calm * 0.4
        }
        // Most days are a little of everything, and would come out as next to nothing.
        warmth = min(1, max(-1, warmth * 2))
        energy = min(1, max(-1, energy * 2))
        let light = day.accent.flatMap(hue(of:)) ?? (warmth >= 0 ? 0.09 : 0.56)
        return YapLookRecipe(
            day: day.day, temperature: 0.15 * warmth, saturation: 0.08 * energy, contrast: 0.06 * energy,
            splitTone: 0.08 * (0.35 + 0.65 * abs(warmth)), shadowHue: light + 0.5, lightHue: light)
    }

    /// `nil` for a grey, which has none.
    private static func hue(of rgb: [Double]) -> Double? {
        guard rgb.count == 3, rgb.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else { return nil }
        let high = max(rgb[0], rgb[1], rgb[2]), span = high - min(rgb[0], rgb[1], rgb[2])
        guard span > 0.08 else { return nil }
        let sixth: Double
        if high == rgb[0] {
            sixth = (rgb[1] - rgb[2]) / span
        } else if high == rgb[1] {
            sixth = 2 + (rgb[2] - rgb[0]) / span
        } else {
            sixth = 4 + (rgb[0] - rgb[1]) / span
        }
        return sixth / 6
    }

    // MARK: The Cube

    /// Steps along each side.
    public static let cubeSide = 33

    /// What `recipe` makes of every colour: red, green, blue and an alpha of one, red going
    /// fastest and blue slowest, as `CIColorCubeWithColorSpace` takes it.
    public static func cube(_ recipe: YapLookRecipe) -> [Float] {
        let side = cubeSide, last = Double(side - 1)
        let grade = Grade(recipe)
        var table: [Float] = []
        table.reserveCapacity(side * side * side * 4)
        for blue in 0..<side {
            for green in 0..<side {
                for red in 0..<side {
                    let out = grade.apply(Double(red) / last, Double(green) / last, Double(blue) / last)
                    table.append(Float(out.red))
                    table.append(Float(out.green))
                    table.append(Float(out.blue))
                    table.append(1)
                }
            }
        }
        return table
    }

    /// The bytes of `cube`, for the filter.
    public static func cubeData(_ recipe: YapLookRecipe) -> Data {
        cube(recipe).withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private struct Grade {
        let recipe: YapLookRecipe
        private let shadow: [Double]
        private let light: [Double]

        init(_ recipe: YapLookRecipe) {
            self.recipe = recipe
            shadow = Grade.tint(recipe.shadowHue)
            light = Grade.tint(recipe.lightHue)
        }

        private static func luma(_ red: Double, _ green: Double, _ blue: Double) -> Double {
            0.2126 * red + 0.7152 * green + 0.0722 * blue
        }

        /// A hue with its brightness taken out: added to a colour, it tints and does not lighten.
        private static func tint(_ hue: Double) -> [Double] {
            func channel(_ shift: Double) -> Double {
                var place = (hue + shift) * 6
                while place >= 6 { place -= 6 }
                return min(1, max(0, abs(place - 3) - 1))
            }
            let red = channel(0), green = channel(4.0 / 6), blue = channel(2.0 / 6)
            let bright = luma(red, green, blue)
            return [red - bright, green - bright, blue - bright]
        }

        /// Black stays black and white stays white, whatever the recipe.
        func apply(_ red: Double, _ green: Double, _ blue: Double) -> (red: Double, green: Double, blue: Double) {
            func curve(_ value: Double) -> Double {
                value + recipe.contrast * 2 * value * (1 - value) * (2 * value - 1)
            }
            var r = curve(red), g = curve(green), b = curve(blue)

            let grey = Grade.luma(r, g, b)
            r = grey + (r - grey) * (1 + recipe.saturation)
            g = grey + (g - grey) * (1 + recipe.saturation)
            b = grey + (b - grey) * (1 + recipe.saturation)

            // Most in the middle, and nothing at either end.
            let middle = 4 * grey * (1 - grey)
            let warm = recipe.temperature * 0.3 * middle
            let brighter = warm * (0.2126 - 0.0722)
            r += warm - brighter
            g -= brighter
            b -= warm + brighter

            let tone = recipe.splitTone * 0.6 * middle, low = tone * (1 - grey), high = tone * grey
            r += low * shadow[0] + high * light[0]
            g += low * shadow[1] + high * light[1]
            b += low * shadow[2] + high * light[2]
            return (min(1, max(0, r)), min(1, max(0, g)), min(1, max(0, b)))
        }
    }

    // MARK: Words

    /// `Today`, `Monday` for the six days before it, `Dec 2` before that.
    public static func label(
        forDay day: String, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current
    ) -> String {
        guard YapLookRecipe.isDay(day) else { return day }
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)),
              let days = calendar.dateComponents(
                  [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)
              ).day
        else { return day }
        if days == 0 { return "Today" }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate((1...6).contains(days) ? "EEEE" : "MMMd")
        return formatter.string(from: date)
    }
}

// MARK: - Look Off

/// How a photo with a recipe is shown.
public enum YapLookState: Equatable, Hashable, Sendable {
    /// In the look of this day.
    case look(day: String)
    /// As it is, for there is writing on it.
    case offDocument
    /// As it is, because the user said so.
    case original

    public func label(now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        switch self {
        case .look(let day): return YapDayLook.label(forDay: day, now: now, calendar: calendar, locale: locale)
        case .offDocument: return "Off · Document"
        case .original: return "Original"
        }
    }
}

/// Anything with writing on it is shown as it is, until the user turns its look on.
public enum YapLookBypass {
    /// The kinds of photo, and what Scan calls its subjects, that are there to be read.
    public static let writtenKinds: Set<String> = ["whiteboard", "slide", "document", "receipt", "label", "text"]

    public static func isDocument(kind: String, subject: String? = nil, hasPage: Bool = false, hasText: Bool = false) -> Bool {
        hasPage || hasText || writtenKinds.contains(kind) || (subject.map(writtenKinds.contains) ?? false)
    }

    /// - Parameter staysOffDocuments: "Look Off for Documents".
    public static func state(of recipe: YapLookRecipe, isDocument: Bool, staysOffDocuments: Bool = true) -> YapLookState {
        switch recipe.choice {
        case .on: return .look(day: recipe.day)
        case .off: return .original
        case nil: return isDocument && staysOffDocuments ? .offDocument : .look(day: recipe.day)
        }
    }

    /// What can be chosen for a photo that is shown as `state`: its look, and the one way of being
    /// without. What it is now is always among them.
    public static func options(for recipe: YapLookRecipe, isDocument: Bool, staysOffDocuments: Bool = true) -> [YapLookState] {
        let now = state(of: recipe, isDocument: isDocument, staysOffDocuments: staysOffDocuments)
        let off: YapLookState = now == .original || !(isDocument && staysOffDocuments) ? .original : .offDocument
        return [.look(day: recipe.day), off]
    }

    /// The choice that leads to `state`.
    public static func choice(for state: YapLookState) -> YapLookChoice? {
        switch state {
        case .look: return .on
        case .offDocument: return nil
        case .original: return .off
        }
    }
}

/// Press and hold a picture that is shown in a look to see it as it was taken, on both platforms.
public enum YapLookPeek {
    /// Shorter than what Live Text takes to select a word, and longer than a tap.
    public static let holdSeconds = 0.25
    /// A finger or a pointer that moves further than this is doing something else.
    public static let slop = 8.0
}

// MARK: - Room Look

/// The Day Look of a clip, leaning to the room it was filmed in.
public enum YapRoomLook {
    /// The furthest a room moves the temperature. The recipe's own bounds hold after it.
    public static let reach = 0.05
    /// Words a second in a room where everybody talks.
    static let livelyPace = 3.0

    /// How lively a room was, `0...1`, or `nil` when nothing was heard in it.
    ///
    /// - Parameters:
    ///   - words: how many were said in `seconds`.
    ///   - speakers: how many people said them.
    ///   - laughs: laughter, applause and cheers heard meanwhile.
    public static func liveliness(words: Int, speakers: Int, laughs: Int = 0, seconds: Double) -> Double? {
        guard words > 0 || laughs > 0, seconds.isFinite, seconds > 0 else { return nil }
        let pace = min(1, Double(max(0, words)) / seconds / livelyPace)
        let company = min(1, Double(max(0, speakers - 1)) / 3)
        let joy = min(1, Double(max(0, laughs)) / 3)
        return min(1, 0.55 * pace + 0.25 * company + 0.20 * joy)
    }

    /// `nil` liveliness leaves the look as it is.
    public static func recipe(_ recipe: YapLookRecipe, liveliness: Double?) -> YapLookRecipe {
        guard let liveliness, liveliness.isFinite else { return recipe }
        return recipe.warmed(by: (min(1, max(0, liveliness)) - 0.5) * 2 * reach)
    }
}
