import Foundation

// Day cards: a photo, or a whole day, set on paper to keep or to give to somebody.
//
//   Glimpse     one photo with its date, its place and one line of words (`YapPhotoCard`)
//   Postcard    the same photo with a front and a back (`YapPhotoCard`)
//   Day Sheet   a day on one page: its photos, its marks, one quote and what it held (`YapDaySheet`)
//   Day Chord   the colours of a day's photos, and when it was busy (`YapDayChord`)
//
// What is on a card is decided here, and drawn by `YapCardRenderer`. Nothing here reads a file, a
// setting or the network. Whoever fills a card in leaves out what is locked, sealed or was not to be
// recorded, and asks about Privacy Lock before, during and after.
//
// `YapGlimpse` is something else: the bit of motion that can be kept round a photo.
//
// This file is the same in Yap for iPhone and Yap for Mac, byte for byte, and tests on both sides
// hold it to that.

// MARK: - Words

/// The one line of words on a card: what the user wrote about it, or something that was said.
public struct YapCardWords: Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        case caption
        case quote
    }

    public static let limit = 180

    public let kind: Kind
    public let text: String
    /// Who said it, when that is known and it was not the user.
    public let speaker: String?

    /// `nil` when nothing was written.
    public init?(caption: String?) {
        guard let text = Self.clean(caption) else { return nil }
        kind = .caption
        self.text = text
        speaker = nil
    }

    /// `nil` when nothing was said.
    public init?(quote: String?, speaker: String?) {
        guard let text = Self.clean(quote) else { return nil }
        kind = .quote
        self.text = text
        self.speaker = Self.name(speaker)
    }

    /// As it is printed: a quote has its marks.
    public var printed: String { kind == .quote ? "“\(text)”" : text }

    /// On one line, without what cannot be seen, and no longer than a card has room for.
    public static func clean(_ text: String?, limit: Int = limit) -> String? {
        let hidden = CharacterSet.controlCharacters.union(.illegalCharacters)
        let words = (text ?? "").split(whereSeparator: \.isWhitespace).map { word in
            String(String.UnicodeScalarView(word.unicodeScalars.filter { scalar in
                // What holds an emoji or an Indic syllable together is a control character too.
                scalar.value == 0x200C || scalar.value == 0x200D || !hidden.contains(scalar)
            }))
        }
        let flat = words.filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "“”\"").union(.whitespaces))
        guard !flat.isEmpty else { return nil }
        guard flat.count > limit else { return flat }
        let cut = flat.prefix(max(1, limit - 1))
        // At the end of a word, when there is one not far back.
        let end = cut.lastIndex(of: " ").flatMap { cut.distance(from: $0, to: cut.endIndex) < 24 ? $0 : nil } ?? cut.endIndex
        return cut[..<end].trimmingCharacters(in: CharacterSet(charactersIn: " ,;:—–-")) + "…"
    }

    /// A name somebody gave. Not the user's own, and not `Speaker 2`, which says nothing on paper.
    static func name(_ speaker: String?) -> String? {
        guard let name = clean(speaker, limit: 40) else { return nil }
        let lower = name.lowercased()
        if ["you", "me", "speaker", "voice", "unknown", "remote", "room", "guest", "participant", "other"].contains(lower) { return nil }
        for prefix in ["speaker", "voice", "unknown", "remote", "guest", "participant", "spk"] where lower.hasPrefix(prefix) {
            let rest = lower.dropFirst(prefix.count), number = rest.drop { " _-#".contains($0) }
            // `Speaker 2` and `Speaker A`, but not `Guesta`.
            if !number.isEmpty, number.count <= 2, number != rest || number.allSatisfy(\.isNumber) { return nil }
        }
        return name
    }
}

// MARK: - Dates

/// The dates a card has on it, in the words of the user's language.
public struct YapCardDate: Equatable, Hashable, Sendable {
    /// `yyyy-MM-dd`.
    public let day: String
    /// `Tuesday`
    public let weekday: String
    /// `December 22`
    public let monthDay: String
    /// `December 22, 2026`
    public let full: String
    /// `DEC 22`, for a postmark.
    public let stamp: String
    /// `2026`
    public let year: String
    /// `2:14 PM`. `nil` for a whole day.
    public let time: String?

    public init(_ date: Date, hasTime: Bool, calendar: Calendar = .current, locale: Locale = .current) {
        func text(_ template: String) -> String {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.locale = locale
            formatter.setLocalizedDateFormatFromTemplate(template)
            return formatter.string(from: date)
        }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        day = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        weekday = text("EEEE")
        monthDay = text("MMMMd")
        full = text("yMMMMd")
        stamp = text("MMMd").uppercased(with: locale)
        year = text("y")
        time = hasTime ? text("jmm") : nil
    }

    /// A day by its key. `nil` for one that is not a day.
    public init?(day: String, calendar: Calendar = .current, locale: Locale = .current) {
        guard YapLookRecipe.isDay(day) else { return nil }
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)) else { return nil }
        self.init(date, hasTime: false, calendar: calendar, locale: locale)
    }
}

// MARK: - Glimpse and Postcard

/// One photo or clip on a card. Its picture is handed to the renderer beside this, in its look.
public struct YapPhotoCard: Equatable, Hashable, Sendable {
    public var date: YapCardDate
    /// Where it was. Only when the user has it on the card.
    public var place: String?
    public var words: YapCardWords?

    public init(date: YapCardDate, place: String? = nil, words: YapCardWords? = nil) {
        self.date = date
        self.place = YapCardWords.clean(place, limit: 40)
        self.words = words
    }

    /// `Tuesday, December 22 · 2:14 PM · Lisbon`, a part at a time.
    public var timeAndPlace: String {
        [date.time, place].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Day Sheet

/// Something that was said on a day, as far as picking a quote from it goes.
public struct YapCardLine: Equatable, Sendable {
    public var id: String
    public var text: String
    public var speaker: String?
    public var at: Date
    public var isDecision: Bool

    public init(id: String, text: String, speaker: String?, at: Date, isDecision: Bool = false) {
        self.id = id
        self.text = text
        self.speaker = speaker
        self.at = at
        self.isDecision = isDecision
    }
}

/// A photo that could go on a Day Sheet.
public struct YapCardPhoto: Equatable, Hashable, Sendable {
    public var id: String
    public var at: Date
    /// There is writing on it.
    public var isDocument: Bool
    /// Picked as the cover of its day.
    public var isCover: Bool

    public init(id: String, at: Date, isDocument: Bool = false, isCover: Bool = false) {
        self.id = id
        self.at = at
        self.isDocument = isDocument
        self.isCover = isCover
    }
}

public struct YapDaySheet: Equatable, Sendable {
    /// Something the user marked: when, and the words that were being said.
    public struct Mark: Equatable, Hashable, Sendable {
        public var time: String
        public var text: String

        public init?(time: String, text: String?) {
            guard let text = YapCardWords.clean(text, limit: 90) else { return nil }
            self.time = time
            self.text = text
        }
    }

    public static let photoLimit = 9
    public static let markLimit = 3

    public var date: YapCardDate
    public var quote: YapCardWords?
    /// Oldest first.
    public private(set) var marks: [Mark]
    public var chord: YapDayChord?
    public var momentCount: Int
    public var markCount: Int
    public var meetingCount: Int
    public var photoCount: Int

    public init(
        date: YapCardDate, quote: YapCardWords? = nil, marks: [Mark] = [], chord: YapDayChord? = nil, momentCount: Int = 0,
        markCount: Int = 0, meetingCount: Int = 0, photoCount: Int = 0
    ) {
        self.date = date
        self.quote = quote
        // What is the quote already is not said twice.
        self.marks = Array(marks.filter { mark in quote.map { !Self.isSame($0.text, mark.text) } ?? true }.prefix(Self.markLimit))
        self.chord = chord
        self.momentCount = max(0, momentCount)
        self.markCount = max(0, markCount)
        self.meetingCount = max(0, meetingCount)
        self.photoCount = max(0, photoCount)
    }

    /// There is nothing to make a page of.
    public var isEmpty: Bool { momentCount == 0 && meetingCount == 0 && photoCount == 0 && markCount == 0 }

    /// `6 moments · 2 marks · 1 meeting · 14 photos`, leaving out what there was none of.
    public var summary: String {
        func count(_ number: Int, _ word: String) -> String? {
            number > 0 ? "\(number) \(word)\(number == 1 ? "" : "s")" : nil
        }
        return [
            count(momentCount, "moment"), count(markCount, "mark"), count(meetingCount, "meeting"), count(photoCount, "photo")
        ].compactMap { $0 }.joined(separator: " · ")
    }

    private static func isSame(_ one: String, _ other: String) -> Bool {
        func key(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        let first = key(one), second = key(other)
        // Every text begins with nothing: without a letter or a number in it, only the very same is the same.
        guard !first.isEmpty, !second.isEmpty else { return one == other }
        return first.hasPrefix(second) || second.hasPrefix(first)
    }

    // MARK: Picking

    /// The photos for the page, oldest first: the cover, then pictures from all over the day. What has
    /// writing on it is only there when there is not much else.
    public static func pick(_ photos: [YapCardPhoto], limit: Int = photoLimit) -> [YapCardPhoto] {
        guard limit > 0 else { return [] }
        let all = photos.sorted { $0.at != $1.at ? $0.at < $1.at : $0.id < $1.id }
        let pictures = all.filter { !$0.isDocument || $0.isCover }, written = all.filter { $0.isDocument && !$0.isCover }
        var picked = spread(pictures, over: limit)
        if picked.count < min(limit, 4) { picked += spread(written, over: min(limit, 4) - picked.count) }
        return picked.sorted { $0.at != $1.at ? $0.at < $1.at : $0.id < $1.id }
    }

    /// `count` of them, evenly from the first to the last, with the cover always among them.
    private static func spread(_ photos: [YapCardPhoto], over count: Int) -> [YapCardPhoto] {
        guard count > 0 else { return [] }
        guard photos.count > count else { return photos }
        guard count > 1 else { return [photos.first(where: \.isCover) ?? photos[0]] }
        var places = (0..<count).map { $0 * (photos.count - 1) / (count - 1) }
        if let cover = photos.firstIndex(where: \.isCover), !places.contains(cover),
           let nearest = places.indices.min(by: { abs(places[$0] - cover) < abs(places[$1] - cover) }) {
            places[nearest] = cover
        }
        return places.map { photos[$0] }
    }

    /// How long before a mark what was marked can have begun, and how long after it can still.
    static let markReach = (before: 45.0, after: 4.0)

    /// The line a mark is on: the last one that had begun by then.
    public static func line(at mark: Date, in lines: [YapCardLine]) -> YapCardLine? {
        lines.filter { line in
            let ago = mark.timeIntervalSince(line.at)
            return ago <= markReach.before && ago >= -markReach.after && YapCardWords.clean(line.text) != nil
        }.max { $0.at != $1.at ? $0.at < $1.at : $0.id < $1.id }
    }

    /// The day's one quote: something the user marked, or else a decision. What nobody singled out is
    /// not put on paper.
    public static func keyQuote(from lines: [YapCardLine], marks: [Date]) -> YapCardWords? {
        let marked = Set(marks.compactMap { line(at: $0, in: lines)?.id })
        func score(_ line: YapCardLine) -> Int {
            let length = line.text.count
            // A sentence reads better than two words, or than a speech.
            let shape = (24...140).contains(length) ? 3 : (12...200).contains(length) ? 1 : 0
            return (marked.contains(line.id) ? 10 : 0) + (line.isDecision ? 4 : 0) + shape
        }
        let worthy = lines.filter { marked.contains($0.id) || $0.isDecision }
        let best = worthy.min { one, other in
            let first = score(one), second = score(other)
            return first != second ? first > second : one.at != other.at ? one.at < other.at : one.id < other.id
        }
        return best.flatMap { YapCardWords(quote: $0.text, speaker: $0.speaker) }
    }
}

// MARK: - Day Chord

/// The colours of a day, from its photos, and its rhythm, from when there was something. It is made on
/// this device from what is on it, is drawn and not played, and says nothing of what was said.
public struct YapDayChord: Equatable, Hashable, Sendable {
    public struct Tone: Equatable, Hashable, Sendable {
        /// `0...255`, sRGB.
        public let red: UInt8
        public let green: UInt8
        public let blue: UInt8
        /// Its share of the day, `0...1`. All of them make one.
        public let weight: Double

        public init(red: UInt8, green: UInt8, blue: UInt8, weight: Double) {
            self.red = red
            self.green = green
            self.blue = blue
            self.weight = weight
        }

        public var luminance: Double { YapDayChord.luminance(Double(red), Double(green), Double(blue)) }
    }

    /// Half an hour.
    public struct Beat: Equatable, Hashable, Sendable {
        /// `0...1`, by the busiest one of the day.
        public let level: Double
        /// By its name on the wire. `nil` when nobody knows.
        public let mood: String?

        public init(level: Double, mood: String? = nil) {
            self.level = level
            self.mood = mood
        }
    }

    /// Something that went on: a conversation, a meeting, or a photo, which takes no time.
    public struct Event: Equatable, Hashable, Sendable {
        public var start: Date
        public var end: Date
        public var mood: String?

        public init(start: Date, end: Date, mood: String? = nil) {
            self.start = start
            self.end = max(start, end)
            self.mood = mood
        }
    }

    public static let toneLimit = 5
    /// How many beats there are in a day.
    public static let beatsInDay = 48
    /// A strip is never shorter than this, so that one short talk is not a wall.
    static let shortest = 16
    /// What a photo counts for, beside what was said.
    static let photoSeconds = 120.0

    /// From dark to light.
    public let tones: [Tone]
    /// From the first half hour there was something in to the last.
    public let beats: [Beat]
    /// Which half hour of the day the first beat is.
    public let firstBeat: Int

    /// `nil` for a day without colours and without anything going on.
    public init?(tones: [Tone], beats: [Beat], firstBeat: Int = 0) {
        guard !tones.isEmpty || beats.contains(where: { $0.level > 0 }) else { return nil }
        self.tones = tones
        self.beats = beats
        self.firstBeat = min(Self.beatsInDay - 1, max(0, firstBeat))
    }

    /// The chord of a day.
    ///
    /// - Parameters:
    ///   - samples: a few pixels of each photo, red, green, blue and alpha, `0...255`. Every photo
    ///     counts the same, however many of them there are.
    ///   - day: any time on that day.
    public init?(samples: [[UInt8]], events: [Event], on day: Date, calendar: Calendar = .current) {
        let rhythm = Self.rhythm(events, on: day, calendar: calendar)
        self.init(tones: Self.tones(from: samples), beats: rhythm.beats, firstBeat: rhythm.first)
    }

    // MARK: Colours

    /// Bins of sixteen steps a channel, and then the ones that say the most and are not alike.
    public static func tones(from samples: [[UInt8]], limit: Int = toneLimit) -> [Tone] {
        struct Bin {
            var red = 0.0, green = 0.0, blue = 0.0, weight = 0.0
            var color: (Double, Double, Double) { (red / weight, green / weight, blue / weight) }
        }
        var bins: [Int: Bin] = [:]
        for pixels in samples {
            var count = 0
            for place in stride(from: 0, to: pixels.count - 3, by: 4) where pixels[place + 3] >= 128 { count += 1 }
            guard count > 0 else { continue }
            let share = 1 / Double(count)
            for place in stride(from: 0, to: pixels.count - 3, by: 4) where pixels[place + 3] >= 128 {
                let red = Int(pixels[place]), green = Int(pixels[place + 1]), blue = Int(pixels[place + 2])
                let key = (red >> 4) << 8 | (green >> 4) << 4 | blue >> 4
                bins[key, default: Bin()].red += Double(red) * share
                bins[key, default: Bin()].green += Double(green) * share
                bins[key, default: Bin()].blue += Double(blue) * share
                bins[key, default: Bin()].weight += share
            }
        }
        guard !bins.isEmpty, limit > 0 else { return [] }
        // In a fixed order, so that the same photos always make the same chord.
        let ordered = bins.sorted { $0.key < $1.key }.map { (color: $0.value.color, weight: $0.value.weight) }
        // A small patch of red says more of a day than as much of its grey.
        func say(_ color: (Double, Double, Double), _ weight: Double) -> Double {
            let high = max(color.0, color.1, color.2), low = min(color.0, color.1, color.2)
            return weight * (0.35 + (high - low) / 255)
        }
        let loudest = ordered.enumerated().sorted { one, other in
            let first = say(one.element.color, one.element.weight), second = say(other.element.color, other.element.weight)
            return first != second ? first > second : one.offset < other.offset
        }.map(\.element)

        var picked: [(Double, Double, Double)] = []
        for bin in loudest where picked.count < limit {
            if picked.allSatisfy({ distance($0, bin.color) >= 52 }) { picked.append(bin.color) }
        }
        // Everything counts for the colour it is most like, and moves it a little its way. What is like
        // none of them does not muddy one.
        var totals = Array(repeating: Bin(), count: picked.count)
        var shares = Array(repeating: 0.0, count: picked.count)
        for bin in ordered {
            let near = picked.indices.min { distance(picked[$0], bin.color) < distance(picked[$1], bin.color) } ?? 0
            shares[near] += bin.weight
            guard distance(picked[near], bin.color) < 80 else { continue }
            totals[near].red += bin.color.0 * bin.weight
            totals[near].green += bin.color.1 * bin.weight
            totals[near].blue += bin.color.2 * bin.weight
            totals[near].weight += bin.weight
        }
        let sum = shares.reduce(0, +)
        let tones = zip(totals, shares).map { total, share -> Tone in
            let color = total.color
            return Tone(red: byte(color.0), green: byte(color.1), blue: byte(color.2), weight: share / sum)
        }
        return tones.sorted { $0.luminance != $1.luminance ? $0.luminance < $1.luminance : $0.weight > $1.weight }
    }

    /// About as the eye has it: a step in green is a bigger one than a step in blue.
    private static func distance(_ one: (Double, Double, Double), _ other: (Double, Double, Double)) -> Double {
        let middle = (one.0 + other.0) / 2
        let red = one.0 - other.0, green = one.1 - other.1, blue = one.2 - other.2
        let reds = (2 + middle / 256) * red * red
        let greens = 4 * green * green
        let blues = (2 + (255 - middle) / 256) * blue * blue
        return ((reds + greens + blues) / 3).squareRoot()
    }

    static func luminance(_ red: Double, _ green: Double, _ blue: Double) -> Double {
        (0.2126 * red + 0.7152 * green + 0.0722 * blue) / 255
    }

    private static func byte(_ value: Double) -> UInt8 { UInt8(min(255, max(0, value.rounded()))) }

    // MARK: Rhythm

    static func rhythm(_ events: [Event], on day: Date, calendar: Calendar) -> (beats: [Beat], first: Int) {
        guard let span = calendar.dateInterval(of: .day, for: day) else { return ([], 0) }
        // A day the clocks change on has 46 or 50 half hours: they are laid over the usual 48.
        let length = span.duration / Double(beatsInDay)
        var seconds = Array(repeating: 0.0, count: beatsInDay)
        var moods = Array(repeating: [String: Double](), count: beatsInDay)
        func add(_ amount: Double, to beat: Int, mood: String?) {
            seconds[beat] += amount
            if let mood { moods[beat][mood, default: 0] += amount }
        }
        for event in events where event.start < span.end && event.end >= span.start {
            let from = max(event.start, span.start).timeIntervalSince(span.start)
            // What went on after midnight belongs to the next day's strip.
            let to = min(event.end, span.end).timeIntervalSince(span.start)
            let first = min(beatsInDay - 1, Int(from / length))
            guard to > from else {
                add(photoSeconds, to: first, mood: event.mood)
                continue
            }
            let last = min(beatsInDay - 1, Int(((to - 0.001) / length).rounded(.down)))
            for beat in first...max(first, last) {
                let share = min(to, Double(beat + 1) * length) - max(from, Double(beat) * length)
                if share > 0 { add(share, to: beat, mood: event.mood) }
            }
        }
        guard let begin = seconds.firstIndex(where: { $0 > 0 }), let end = seconds.lastIndex(where: { $0 > 0 }) else { return ([], 0) }
        var from = begin, to = end
        while to - from + 1 < shortest {
            if from > 0 { from -= 1 }
            if to < beatsInDay - 1, to - from + 1 < shortest { to += 1 }
        }
        // Whole hours at both ends, which are what is written under them.
        from -= from % 2
        if to % 2 == 0 { to += 1 }
        let most = seconds.max() ?? 1
        let beats = (from...to).map { beat -> Beat in
            // By its root: one long meeting does not flatten the rest of the day.
            let level = seconds[beat] > 0 ? max(0.08, (seconds[beat] / most).squareRoot()) : 0
            let mood = moods[beat].max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
            return Beat(level: level, mood: mood)
        }
        return (beats, from)
    }

    // MARK: Words

    /// The hours under the ends of the strip: `7 AM`, `11 PM`.
    public func hours(calendar: Calendar = .current, locale: Locale = .current) -> (from: String, to: String)? {
        guard !beats.isEmpty else { return nil }
        return (Self.hour(firstBeat / 2, calendar, locale), Self.hour((firstBeat + beats.count + 1) / 2 % 24, calendar, locale))
    }

    private static func hour(_ hour: Int, _ calendar: Calendar, _ locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("j")
        let date = calendar.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: hour)) ?? Date(timeIntervalSince1970: 0)
        return formatter.string(from: date)
    }

    /// For VoiceOver: `5 colors, busiest around 2 PM`.
    public func spoken(calendar: Calendar = .current, locale: Locale = .current) -> String {
        var parts: [String] = []
        if !tones.isEmpty { parts.append(tones.count == 1 ? "1 color" : "\(tones.count) colors") }
        if let busiest = beats.indices.max(by: { beats[$0].level != beats[$1].level ? beats[$0].level < beats[$1].level : $0 > $1 }) {
            parts.append("busiest around \(Self.hour((firstBeat + busiest) / 2 % 24, calendar, locale))")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Files

/// What a card is called on its way out of Yap: what it is and its day, and nothing of what is on it.
public enum YapCardFile: String, Equatable, Hashable, Sendable, CaseIterable {
    case glimpse = "Glimpse"
    case postcard = "Postcard"
    case daySheet = "Day-Sheet"

    /// `Glimpse-2026-12-22`. The day is left out when it is not one.
    public func name(day: String) -> String { YapLookRecipe.isDay(day) ? "\(rawValue)-\(day)" : rawValue }
}
