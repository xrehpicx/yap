import Foundation

// Vibes: what the paired Mac says about the moods, sounds and rhythm of the last 30 days
// (`GET /v1/vibes`), in the exact shape Yap for Mac sends it. The same models hold what the
// iPhone works out on its own (`YapLocalVibesBuilder`), so the Vibes tab draws one thing
// whether or not a Mac is paired.
//
// Decoding is forgiving throughout: a field this build does not know, or one that is missing
// or malformed, costs that field and never the page.

// MARK: - Moods

/// The five moods of the Vibes wire format, in the order the Mac breaks ties.
public enum YapVibeMood: String, CaseIterable, Codable, Sendable {
    case neutral
    case happy
    case surprised
    case sad
    case angry

    /// What Yap calls it.
    public var label: String {
        switch self {
        case .neutral: return "Calm"
        case .happy: return "Upbeat"
        case .surprised: return "Excited"
        case .sad: return "Reflective"
        case .angry: return "Heated"
        }
    }

    /// How much a moment in this mood counts towards the chill score, as on the Mac.
    public var chillWeight: Double {
        switch self {
        case .neutral: return 1.0
        case .happy: return 0.72
        case .sad: return 0.65
        case .surprised: return 0.45
        case .angry: return 0.0
        }
    }

    public var symbolName: String {
        switch self {
        case .neutral: return "leaf"
        case .happy: return "sun.max"
        case .surprised: return "bolt"
        case .sad: return "moon"
        case .angry: return "flame"
        }
    }

    public init?(wire: String?) {
        guard let wire, let mood = YapVibeMood(rawValue: wire.lowercased()) else { return nil }
        self = mood
    }

    /// The iPhone's mood analyzer has seven moods; Vibes has the Mac's five.
    public init(_ tag: YapMoodTag) {
        switch tag {
        case .upbeat: self = .happy
        case .energetic: self = .surprised
        case .tense, .urgent: self = .angry
        case .reflective: self = .sad
        case .calm, .focused: self = .neutral
        }
    }
}

// MARK: - Wire Models

public struct YapVibesRGBColor: Codable, Equatable, Hashable, Sendable {
    /// `#RRGGBB`.
    public var hex: String
    /// sRGB, 0 to 1.
    public var r: Double
    public var g: Double
    public var b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = Self.unit(r)
        self.g = Self.unit(g)
        self.b = Self.unit(b)
        self.hex = Self.hex(r: self.r, g: self.g, b: self.b)
    }

    /// From `#RRGGBB` or `RRGGBB`. `nil` for anything else.
    public init?(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.utf8.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        self.init(
            r: Double((value >> 16) & 0xFF) / 255,
            g: Double((value >> 8) & 0xFF) / 255,
            b: Double(value & 0xFF) / 255
        )
    }

    /// Either the three channels or the hex string is enough.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let hex = c.yapString(.hex)
        if let r = c.yapDouble(.r), let g = c.yapDouble(.g), let b = c.yapDouble(.b) {
            self.init(r: r, g: g, b: b)
        } else if let hex, let parsed = YapVibesRGBColor(hex: hex) {
            self = parsed
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "No color")
            )
        }
    }

    /// 0 (black) to 1 (white), as the eye weighs the channels.
    public var luminance: Double {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private static func unit(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    private static func hex(r: Double, g: Double, b: Double) -> String {
        String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }
}

public struct YapVibesPalette: Codable, Equatable, Hashable, Sendable {
    public var dominant: YapVibesRGBColor
    public var secondary: YapVibesRGBColor
    public var accent: YapVibesRGBColor

    public init(dominant: YapVibesRGBColor, secondary: YapVibesRGBColor, accent: YapVibesRGBColor) {
        self.dominant = dominant
        self.secondary = secondary
        self.accent = accent
    }

    /// A palette needs its dominant color; the other two fall back to it.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dominant = try c.decode(YapVibesRGBColor.self, forKey: .dominant)
        secondary = (try? c.decodeIfPresent(YapVibesRGBColor.self, forKey: .secondary)) ?? dominant
        accent = (try? c.decodeIfPresent(YapVibesRGBColor.self, forKey: .accent)) ?? secondary
    }
}

public struct YapVibesMoodShare: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// `happy`, `surprised`, `angry`, `sad` or `neutral`.
    public var mood: String
    /// Upbeat, Excited, Heated, Reflective, Calm.
    public var label: String
    public var count: Int
    /// Share of the breakdown, 0 to 1.
    public var fraction: Double

    public var id: String { mood }

    public init(mood: String, label: String, count: Int, fraction: Double) {
        self.mood = mood
        self.label = label
        self.count = count
        self.fraction = fraction
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mood = try c.decode(String.self, forKey: .mood)
        label = c.yapString(.label) ?? YapVibeMood(wire: mood)?.label ?? mood.capitalized
        count = max(0, c.yapInt(.count) ?? 0)
        fraction = min(1, max(0, c.yapDouble(.fraction) ?? 0))
    }

    public var vibeMood: YapVibeMood? {
        YapVibeMood(wire: mood)
    }
}

public struct YapVibesSoundTag: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var label: String
    public var category: String
    public var count: Int

    public var id: String { label.lowercased() }

    public init(label: String, category: String, count: Int) {
        self.label = label
        self.category = category
        self.count = count
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decode(String.self, forKey: .label)
        category = c.yapString(.category) ?? ""
        count = max(0, c.yapInt(.count) ?? 1)
    }
}

public struct YapVibesArchetype: Codable, Equatable, Hashable, Sendable {
    public var title: String
    public var summary: String

    public init(title: String, summary: String) {
        self.title = title
        self.summary = summary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title)
        summary = c.yapString(.summary) ?? ""
    }
}

/// One point of a meeting's mood timeline.
public struct YapVibesMoodSample: Codable, Equatable, Hashable, Sendable {
    /// Seconds from the start of the meeting.
    public var t: Double
    public var mood: String

    public init(t: Double, mood: String) {
        self.t = t
        self.mood = mood
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        t = max(0, c.yapDouble(.t) ?? 0)
        mood = try c.decode(String.self, forKey: .mood)
    }
}

/// The Voice Vibe persona the Mac last wrote, and the cover painted for it.
public struct YapVibesPersona: Codable, Equatable, Sendable {
    public var title: String
    public var summary: String
    public var generatedAt: String?
    public var caption: String?
    public var palette: YapVibesPalette?
    public var artworkId: String?
    public var artworkEtag: String?

    public init(
        title: String,
        summary: String,
        generatedAt: String? = nil,
        caption: String? = nil,
        palette: YapVibesPalette? = nil,
        artworkId: String? = nil,
        artworkEtag: String? = nil
    ) {
        self.title = title
        self.summary = summary
        self.generatedAt = generatedAt
        self.caption = caption
        self.palette = palette
        self.artworkId = artworkId
        self.artworkEtag = artworkEtag
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title)
        summary = c.yapString(.summary) ?? ""
        generatedAt = c.yapString(.generatedAt)
        caption = c.yapString(.caption)
        palette = try? c.decodeIfPresent(YapVibesPalette.self, forKey: .palette)
        artworkId = c.yapArtworkID(.artworkId)
        artworkEtag = c.yapString(.artworkEtag)
    }
}

public struct YapVibesDay: Codable, Equatable, Sendable, Identifiable {
    /// `yyyy-MM-dd` in the Mac's time zone.
    public var date: String
    public var title: String
    /// The line under the day's cover.
    public var caption: String?
    public var dominantMood: String?
    public var dominantMoodLabel: String?
    public var chillScore: Int?
    /// Your own voice that day: dictations and your turns in meetings.
    public var moods: [YapVibesMoodShare]
    /// Everyone heard in that day's meetings and Ambient moments.
    public var conversationMoods: [YapVibesMoodShare]
    public var topSounds: [YapVibesSoundTag]
    public var speakingMinutes: Double
    public var listeningMinutes: Double
    public var turnCount: Int
    public var dictationCount: Int
    public var meetingCount: Int
    public var ambientCount: Int
    /// Ambient moments kept private. Nothing else is said about them.
    public var lockedCount: Int
    public var wordCount: Int
    public var archetype: YapVibesArchetype?
    public var palette: YapVibesPalette?
    public var artworkId: String?
    public var artworkEtag: String?
    /// `ambient` when the artwork was made from what was overheard, `home` when it was not.
    public var artworkSource: String?
    /// A photo taken on this iPhone and chosen as the day's cover: its file in
    /// `visual-moments/`. Set by `YapLocalVibesBuilder` and never read from the Mac.
    public var localCoverFilename: String?
    /// Privacy Lock leaves this day no cover to show: a lock is drawn where one would be. Set
    /// by `sealingCover`.
    public var isCoverSealed = false

    public var id: String { date }

    public init(
        date: String,
        title: String,
        caption: String? = nil,
        dominantMood: String? = nil,
        dominantMoodLabel: String? = nil,
        chillScore: Int? = nil,
        moods: [YapVibesMoodShare] = [],
        conversationMoods: [YapVibesMoodShare] = [],
        topSounds: [YapVibesSoundTag] = [],
        speakingMinutes: Double = 0,
        listeningMinutes: Double = 0,
        turnCount: Int = 0,
        dictationCount: Int = 0,
        meetingCount: Int = 0,
        ambientCount: Int = 0,
        lockedCount: Int = 0,
        wordCount: Int = 0,
        archetype: YapVibesArchetype? = nil,
        palette: YapVibesPalette? = nil,
        artworkId: String? = nil,
        artworkEtag: String? = nil,
        artworkSource: String? = nil,
        localCoverFilename: String? = nil
    ) {
        self.date = date
        self.title = title
        self.caption = caption
        self.dominantMood = dominantMood
        self.dominantMoodLabel = dominantMoodLabel
        self.chillScore = chillScore
        self.moods = moods
        self.conversationMoods = conversationMoods
        self.topSounds = topSounds
        self.speakingMinutes = speakingMinutes
        self.listeningMinutes = listeningMinutes
        self.turnCount = turnCount
        self.dictationCount = dictationCount
        self.meetingCount = meetingCount
        self.ambientCount = ambientCount
        self.lockedCount = lockedCount
        self.wordCount = wordCount
        self.archetype = archetype
        self.palette = palette
        self.artworkId = artworkId
        self.artworkEtag = artworkEtag
        self.artworkSource = artworkSource
        self.localCoverFilename = localCoverFilename
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decode(String.self, forKey: .date)
        title = c.yapString(.title) ?? date
        caption = c.yapString(.caption)
        dominantMood = c.yapString(.dominantMood)
        dominantMoodLabel = c.yapString(.dominantMoodLabel)
        chillScore = c.yapInt(.chillScore).map { min(100, max(0, $0)) }
        moods = c.yapList(.moods)
        conversationMoods = c.yapList(.conversationMoods)
        topSounds = c.yapList(.topSounds)
        speakingMinutes = max(0, c.yapDouble(.speakingMinutes) ?? 0)
        listeningMinutes = max(0, c.yapDouble(.listeningMinutes) ?? 0)
        turnCount = max(0, c.yapInt(.turnCount) ?? 0)
        dictationCount = max(0, c.yapInt(.dictationCount) ?? 0)
        meetingCount = max(0, c.yapInt(.meetingCount) ?? 0)
        ambientCount = max(0, c.yapInt(.ambientCount) ?? 0)
        lockedCount = max(0, c.yapInt(.lockedCount) ?? 0)
        wordCount = max(0, c.yapInt(.wordCount) ?? 0)
        archetype = try? c.decodeIfPresent(YapVibesArchetype.self, forKey: .archetype)
        palette = try? c.decodeIfPresent(YapVibesPalette.self, forKey: .palette)
        artworkId = c.yapArtworkID(.artworkId)
        artworkEtag = c.yapString(.artworkEtag)
        artworkSource = c.yapString(.artworkSource)
        // Only ever the name of a photo in `visual-moments/`, whoever wrote the JSON.
        localCoverFilename = c.yapString(.localCoverFilename).flatMap {
            YapVisualMoment.isValidImageFilename($0) ? $0 : nil
        }
        isCoverSealed = c.yapBool(.isCoverSealed) ?? false
    }

    public var vibeMood: YapVibeMood? {
        YapVibeMood(wire: dominantMood)
    }

    /// All there was that day is locked moments: there is nothing to make a cover from, and
    /// none is shown.
    public var isSealed: Bool {
        lockedCount > 0 && turnCount == 0 && dictationCount == 0 && meetingCount == 0 && ambientCount == 0
            && artworkId == nil && localCoverFilename == nil
    }

    /// No cover is drawn for this day, only the lock.
    public var hidesCover: Bool {
        isSealed || isCoverSealed
    }

    /// The Mac made this day's cover, and the line under it, from what was overheard: from the
    /// day's Ambient moments, or a photo taken in one. One it says nothing about is taken for
    /// one of those on a day that had any.
    public var hasAmbientCover: Bool {
        guard artworkId != nil || caption != nil || artworkSource != nil else { return false }
        switch artworkSource {
        case "home": return false
        case "ambient": return true
        default: return ambientCount > 0 || lockedCount > 0
        }
    }

    /// The day without the cover the Mac made from Ambient Listening: nothing of its caption or
    /// of its colors either, whatever else is on the day. A photo is put on it after this, with
    /// its own colors or with none (`YapLocalVibesBuilder.applyingDayCovers`).
    public var withoutAmbientCover: YapVibesDay {
        guard hasAmbientCover else { return self }
        var day = self
        day.artworkId = nil
        day.artworkEtag = nil
        day.artworkSource = nil
        day.caption = nil
        day.palette = nil
        return day
    }

    /// The day as Privacy Lock lists it: with no cover made from Ambient Listening, and the
    /// lock in place of any cover that would be composed.
    ///
    /// The Mac calls a day's cover the same whatever it was made from, and only its version
    /// tells one from the other. A cover with no version could be either, and is not shown.
    public var sealingCover: YapVibesDay {
        var day = withoutAmbientCover
        if day.artworkEtag == nil {
            day.artworkId = nil
            day.artworkSource = nil
        }
        day.isCoverSealed = day.artworkId == nil && day.localCoverFilename == nil
        return day
    }
}

public struct YapVibesMeeting: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    /// ISO 8601.
    public var createdAt: String
    /// `yyyy-MM-dd` in the Mac's time zone.
    public var date: String?
    public var durationSeconds: Double
    public var isAmbient: Bool
    /// Kept private: no title, moods, sounds or artwork.
    public var isLocked: Bool
    public var dominantMood: String?
    public var dominantMoodLabel: String?
    public var chillScore: Int?
    public var moods: [YapVibesMoodShare]
    public var moodTimeline: [YapVibesMoodSample]
    public var sounds: [YapVibesSoundTag]
    public var speakerCount: Int
    public var turnCount: Int
    public var wordCount: Int
    public var speakingSeconds: Double
    public var listeningSeconds: Double
    public var summary: String?
    public var highlights: [String]
    public var caption: String?
    public var palette: YapVibesPalette?
    public var artworkId: String?
    public var artworkEtag: String?

    public static let lockedTitle = "Locked moment"

    /// What it is called while Privacy Lock is on: "Meeting · 6:35 AM". Nothing in it is taken
    /// from `title`.
    public var neutralTitle: String {
        if isLocked { return Self.lockedTitle }
        if isAmbient { return "Ambient Moment" }
        return createdDate.map { YapMeetingTitle.placeholder(for: $0) } ?? "Meeting"
    }

    /// An Ambient moment as it is listed while Privacy Lock is on: when it was and how long,
    /// and nothing else. A meeting is itself.
    public var sealedIfAmbient: YapVibesMeeting {
        guard isAmbient else { return self }
        return YapVibesMeeting(
            id: id, title: Self.lockedTitle, createdAt: createdAt, date: date,
            durationSeconds: durationSeconds, isAmbient: true, isLocked: true
        )
    }

    public init(
        id: String,
        title: String,
        createdAt: String,
        date: String? = nil,
        durationSeconds: Double = 0,
        isAmbient: Bool = false,
        isLocked: Bool = false,
        dominantMood: String? = nil,
        dominantMoodLabel: String? = nil,
        chillScore: Int? = nil,
        moods: [YapVibesMoodShare] = [],
        moodTimeline: [YapVibesMoodSample] = [],
        sounds: [YapVibesSoundTag] = [],
        speakerCount: Int = 0,
        turnCount: Int = 0,
        wordCount: Int = 0,
        speakingSeconds: Double = 0,
        listeningSeconds: Double = 0,
        summary: String? = nil,
        highlights: [String] = [],
        caption: String? = nil,
        palette: YapVibesPalette? = nil,
        artworkId: String? = nil,
        artworkEtag: String? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.date = date
        self.durationSeconds = durationSeconds
        self.isAmbient = isAmbient
        self.isLocked = isLocked
        self.dominantMood = dominantMood
        self.dominantMoodLabel = dominantMoodLabel
        self.chillScore = chillScore
        self.moods = moods
        self.moodTimeline = moodTimeline
        self.sounds = sounds
        self.speakerCount = speakerCount
        self.turnCount = turnCount
        self.wordCount = wordCount
        self.speakingSeconds = speakingSeconds
        self.listeningSeconds = listeningSeconds
        self.summary = summary
        self.highlights = highlights
        self.caption = caption
        self.palette = palette
        self.artworkId = artworkId
        self.artworkEtag = artworkEtag
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        isLocked = c.yapBool(.isLocked) ?? false
        isAmbient = c.yapBool(.isAmbient) ?? false
        title = c.yapString(.title) ?? (isLocked ? Self.lockedTitle : "Untitled")
        createdAt = c.yapString(.createdAt) ?? ""
        date = c.yapString(.date)
        durationSeconds = max(0, c.yapDouble(.durationSeconds) ?? 0)
        dominantMood = c.yapString(.dominantMood)
        dominantMoodLabel = c.yapString(.dominantMoodLabel)
        chillScore = c.yapInt(.chillScore).map { min(100, max(0, $0)) }
        moods = c.yapList(.moods)
        moodTimeline = c.yapList(.moodTimeline)
        sounds = c.yapList(.sounds)
        speakerCount = max(0, c.yapInt(.speakerCount) ?? 0)
        turnCount = max(0, c.yapInt(.turnCount) ?? 0)
        wordCount = max(0, c.yapInt(.wordCount) ?? 0)
        speakingSeconds = max(0, c.yapDouble(.speakingSeconds) ?? 0)
        listeningSeconds = max(0, c.yapDouble(.listeningSeconds) ?? 0)
        summary = c.yapString(.summary)
        highlights = c.yapList(.highlights)
        caption = c.yapString(.caption)
        palette = try? c.decodeIfPresent(YapVibesPalette.self, forKey: .palette)
        artworkId = c.yapArtworkID(.artworkId)
        artworkEtag = c.yapString(.artworkEtag)
    }

    public var vibeMood: YapVibeMood? {
        YapVibeMood(wire: dominantMood)
    }

    public var createdDate: Date? {
        YapVibesDates.date(fromISO: createdAt)
    }
}

public struct YapVibesWindowSummary: Codable, Equatable, Sendable {
    public var days: Int
    public var activeDays: Int
    public var chillScore: Int?
    /// Chill score against the same number of days before. Only the seven-day window has one.
    public var chillChange: Int?
    public var dominantMood: String?
    public var dominantMoodLabel: String?
    public var moods: [YapVibesMoodShare]
    public var topSounds: [YapVibesSoundTag]
    public var speakingMinutes: Double
    public var listeningMinutes: Double
    public var turnCount: Int
    public var dictationCount: Int
    public var meetingCount: Int
    public var ambientCount: Int
    public var wordCount: Int
    public var archetype: YapVibesArchetype?

    public init(
        days: Int,
        activeDays: Int = 0,
        chillScore: Int? = nil,
        chillChange: Int? = nil,
        dominantMood: String? = nil,
        dominantMoodLabel: String? = nil,
        moods: [YapVibesMoodShare] = [],
        topSounds: [YapVibesSoundTag] = [],
        speakingMinutes: Double = 0,
        listeningMinutes: Double = 0,
        turnCount: Int = 0,
        dictationCount: Int = 0,
        meetingCount: Int = 0,
        ambientCount: Int = 0,
        wordCount: Int = 0,
        archetype: YapVibesArchetype? = nil
    ) {
        self.days = days
        self.activeDays = activeDays
        self.chillScore = chillScore
        self.chillChange = chillChange
        self.dominantMood = dominantMood
        self.dominantMoodLabel = dominantMoodLabel
        self.moods = moods
        self.topSounds = topSounds
        self.speakingMinutes = speakingMinutes
        self.listeningMinutes = listeningMinutes
        self.turnCount = turnCount
        self.dictationCount = dictationCount
        self.meetingCount = meetingCount
        self.ambientCount = ambientCount
        self.wordCount = wordCount
        self.archetype = archetype
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        days = max(0, c.yapInt(.days) ?? 0)
        activeDays = max(0, c.yapInt(.activeDays) ?? 0)
        chillScore = c.yapInt(.chillScore).map { min(100, max(0, $0)) }
        chillChange = c.yapInt(.chillChange)
        dominantMood = c.yapString(.dominantMood)
        dominantMoodLabel = c.yapString(.dominantMoodLabel)
        moods = c.yapList(.moods)
        topSounds = c.yapList(.topSounds)
        speakingMinutes = max(0, c.yapDouble(.speakingMinutes) ?? 0)
        listeningMinutes = max(0, c.yapDouble(.listeningMinutes) ?? 0)
        turnCount = max(0, c.yapInt(.turnCount) ?? 0)
        dictationCount = max(0, c.yapInt(.dictationCount) ?? 0)
        meetingCount = max(0, c.yapInt(.meetingCount) ?? 0)
        ambientCount = max(0, c.yapInt(.ambientCount) ?? 0)
        wordCount = max(0, c.yapInt(.wordCount) ?? 0)
        archetype = try? c.decodeIfPresent(YapVibesArchetype.self, forKey: .archetype)
    }

    public var vibeMood: YapVibeMood? {
        YapVibeMood(wire: dominantMood)
    }

    /// Nothing happened in this window.
    public var isEmpty: Bool {
        turnCount == 0 && dictationCount == 0 && meetingCount == 0 && ambientCount == 0
            && moods.isEmpty && speakingMinutes == 0 && listeningMinutes == 0
    }
}

public struct YapVibesDailyPoint: Codable, Equatable, Sendable, Identifiable {
    public var date: String
    public var chillScore: Int?
    public var dominantMood: String?
    public var sampleCount: Int
    public var speakingMinutes: Double

    public var id: String { date }

    public init(
        date: String,
        chillScore: Int? = nil,
        dominantMood: String? = nil,
        sampleCount: Int = 0,
        speakingMinutes: Double = 0
    ) {
        self.date = date
        self.chillScore = chillScore
        self.dominantMood = dominantMood
        self.sampleCount = sampleCount
        self.speakingMinutes = speakingMinutes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decode(String.self, forKey: .date)
        chillScore = c.yapInt(.chillScore).map { min(100, max(0, $0)) }
        dominantMood = c.yapString(.dominantMood)
        sampleCount = max(0, c.yapInt(.sampleCount) ?? 0)
        speakingMinutes = max(0, c.yapDouble(.speakingMinutes) ?? 0)
    }

    public var vibeMood: YapVibeMood? {
        YapVibeMood(wire: dominantMood)
    }
}

public struct YapVibesTrends: Codable, Equatable, Sendable {
    public var last7Days: YapVibesWindowSummary
    public var last30Days: YapVibesWindowSummary
    /// One point for each of the last 30 days, oldest first, quiet days included.
    public var daily: [YapVibesDailyPoint]

    public init(
        last7Days: YapVibesWindowSummary = YapVibesWindowSummary(days: 7),
        last30Days: YapVibesWindowSummary = YapVibesWindowSummary(days: 30),
        daily: [YapVibesDailyPoint] = []
    ) {
        self.last7Days = last7Days
        self.last30Days = last30Days
        self.daily = daily
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var week = (try? c.decodeIfPresent(YapVibesWindowSummary.self, forKey: .last7Days)) ?? YapVibesWindowSummary(days: 7)
        var month = (try? c.decodeIfPresent(YapVibesWindowSummary.self, forKey: .last30Days)) ?? YapVibesWindowSummary(days: 30)
        if week.days == 0 { week.days = 7 }
        if month.days == 0 { month.days = 30 }
        last7Days = week
        last30Days = month
        daily = c.yapList(.daily)
    }
}

/// `GET /v1/vibes`.
public struct YapVibesSnapshot: Codable, Equatable, Sendable {
    public var version: Int
    /// ISO 8601.
    public var generatedAt: String
    /// Empty for Vibes worked out on this iPhone alone.
    public var macName: String
    public var timeZone: String
    /// Every Ambient moment is withheld.
    public var ambientLocked: Bool
    /// Some transcripts were not read in time; asking again fills in their moods and sounds.
    public var isPartial: Bool
    public var persona: YapVibesPersona?
    /// Newest first, at most 30, days with nothing in them left out.
    public var days: [YapVibesDay]
    /// Newest first: at most 30 meetings, and at most 30 Ambient moments among them.
    public var meetings: [YapVibesMeeting]
    public var trends: YapVibesTrends

    public init(
        version: Int = 1,
        generatedAt: String,
        macName: String = "",
        timeZone: String = TimeZone.current.identifier,
        ambientLocked: Bool = false,
        isPartial: Bool = false,
        persona: YapVibesPersona? = nil,
        days: [YapVibesDay] = [],
        meetings: [YapVibesMeeting] = [],
        trends: YapVibesTrends = YapVibesTrends()
    ) {
        self.version = version
        self.generatedAt = generatedAt
        self.macName = macName
        self.timeZone = timeZone
        self.ambientLocked = ambientLocked
        self.isPartial = isPartial
        self.persona = persona
        self.days = days
        self.meetings = meetings
        self.trends = trends
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = c.yapInt(.version) ?? 1
        generatedAt = c.yapString(.generatedAt) ?? ""
        macName = c.yapString(.macName) ?? "Mac"
        timeZone = c.yapString(.timeZone) ?? TimeZone.current.identifier
        ambientLocked = c.yapBool(.ambientLocked) ?? false
        isPartial = c.yapBool(.isPartial) ?? false
        persona = try? c.decodeIfPresent(YapVibesPersona.self, forKey: .persona)
        days = c.yapList(.days)
        meetings = c.yapList(.meetings)
        trends = (try? c.decodeIfPresent(YapVibesTrends.self, forKey: .trends)) ?? YapVibesTrends()
    }

    public var generatedDate: Date? {
        YapVibesDates.date(fromISO: generatedAt)
    }

    /// Whether any of this came from a paired Mac.
    public var hasMacData: Bool {
        !macName.isEmpty
    }

    /// Nothing to show: no persona, no day, no meeting.
    public var isEmpty: Bool {
        persona == nil && days.isEmpty && meetings.isEmpty
    }

    public func meetings(onDay date: String) -> [YapVibesMeeting] {
        meetings.filter { $0.date == date }
    }

    /// Every cover this snapshot names, and the version of it. A locked moment has none,
    /// whatever it says.
    public func referencedArtwork() -> Set<YapArtworkReference> {
        var named = days.map { ($0.artworkId, $0.artworkEtag) }
            + meetings.filter { !$0.isLocked }.map { ($0.artworkId, $0.artworkEtag) }
        named.append((persona?.artworkId, persona?.artworkEtag))
        return Set(named.compactMap { id, etag in
            id.flatMap { YapArtwork.isValidID($0) ? YapArtworkReference(id: $0, etag: etag) : nil }
        })
    }

    /// The ids of those. A cover the last snapshot of the Mac does not name is not kept on
    /// this iPhone.
    public func referencedArtworkIDs() -> Set<String> {
        Set(referencedArtwork().map(\.id))
    }

    /// The covers of this snapshot that Privacy Lock leaves, by version. Everything else is
    /// hidden: the covers of Ambient moments, those of days that were made from Ambient
    /// Listening, and those the Mac made, or may have made, from a photo the lock hides
    /// (`YapSharedStore.privateCoverArtworkIDs`, `privateCoverDays`). Said this way round, a
    /// cover nothing is known about is one that is hidden.
    public func artworkAllowedUnderPrivacyLock(
        privateCoverArtworkIDs: Set<String> = [], privateCoverDays: [YapPrivateCoverDay] = []
    ) -> Set<YapArtworkReference> {
        var calendar = Calendar.current
        if let zone = TimeZone(identifier: timeZone) { calendar.timeZone = zone }
        let left = YapLocalVibesBuilder.redacted(YapLocalVibesBuilder.applyingDayCovers(
            to: self, moments: [], privacyLockEnabled: true, privateCoverArtworkIDs: privateCoverArtworkIDs,
            privateCoverDays: privateCoverDays, calendar: calendar
        ))
        return left.referencedArtwork().filter { !privateCoverArtworkIDs.contains($0.id) }
    }

    /// The covers Today's Vibe draws, and the only ones the widgets get a copy of: the
    /// persona's and the newest days'. Never a meeting's or a moment's.
    public func widgetArtworkIDs() -> Set<String> {
        let ids = [persona?.artworkId] + days.prefix(YapVibesWidgetSnapshot.recentDayLimit).map(\.artworkId)
        return Set(ids.compactMap { $0 }.filter(YapArtwork.isValidID))
    }

    /// The covers worth having before they are asked for: the persona's, then the newest
    /// days' and meetings', each id once.
    public func artworkToPrefetch(perList limit: Int = 6) -> [YapArtworkReference] {
        var seen = Set<String>()
        var references: [YapArtworkReference] = []
        func add(_ id: String?, _ etag: String?) {
            guard let id, YapArtwork.isValidID(id), seen.insert(id).inserted else { return }
            references.append(YapArtworkReference(id: id, etag: etag))
        }
        add(persona?.artworkId, persona?.artworkEtag)
        for day in days.prefix(limit) { add(day.artworkId, day.artworkEtag) }
        for meeting in meetings.filter({ !$0.isLocked }).prefix(limit) { add(meeting.artworkId, meeting.artworkEtag) }
        return references
    }
}

// MARK: - Cover Art

/// A cover the Mac can be asked for, and the version of it the Vibes named.
public struct YapArtworkReference: Equatable, Hashable, Sendable {
    public var id: String
    public var etag: String?

    public init(id: String, etag: String? = nil) {
        self.id = id
        self.etag = etag
    }

    /// Whether this says which version of the cover it means. One that does not could mean any,
    /// a cover made from Ambient Listening among them, and so stands for none.
    public var namesAVersion: Bool {
        etag.map(YapArtwork.isValidEtag) ?? false
    }

    /// Whether a picture of this version is the very one named here. Never when either side has
    /// no version: a missing one is not a match for anything, another missing one included.
    public func names(version: String?) -> Bool {
        namesAVersion && version == etag
    }
}

/// What `GET /v1/artwork/<id>` answered.
public enum YapArtworkResponse: Equatable, Sendable {
    /// `304`: the cached copy is still the cover.
    case notModified
    /// `200`: the image, and the validator to send next time.
    case image(Data, etag: String?)
    /// `404` or `410`: the Mac was asked and has no such cover any more. It was deleted, or
    /// what it was painted from has been locked since. Not the same as a Mac out of reach.
    case gone
}

public enum YapArtwork {
    /// Nothing larger than this is accepted as a cover. The Mac sends at most 512 KB.
    public static let maxBytes = 8 * 1024 * 1024

    /// 32 lowercase hex characters and nothing else: no dot, no slash, no escape. Anything
    /// else never becomes part of a request path or a file name.
    public static func isValidID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    /// A validator that is safe to put inside a quoted header value and a file.
    public static func isValidEtag(_ etag: String) -> Bool {
        !etag.isEmpty && etag.utf8.count <= 128
            && etag.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F && $0 != 0x22 && $0 != 0x5C }
    }

    /// The validator inside an `ETag` header: quotes and a weak marker removed.
    public static func etag(fromHeader header: String?) -> String? {
        guard var value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.hasPrefix("W/") { value.removeFirst(2) }
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        return isValidEtag(value) ? value : nil
    }
}

// MARK: - Dates

public enum YapVibesDates {
    /// `yyyy-MM-dd` for `date` in `calendar`'s time zone.
    public static func dayKey(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Noon of the day `key` names, so a time zone change never moves it to its neighbour.
    public static func date(fromDayKey key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }

    // `ISO8601DateFormatter` is safe to share between threads, and costly to make.
    private static let wholeSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let fractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    public static func date(fromISO text: String) -> Date? {
        guard !text.isEmpty else { return nil }
        return wholeSeconds.date(from: text) ?? fractionalSeconds.date(from: text)
    }

    public static func iso(_ date: Date) -> String {
        wholeSeconds.string(from: date)
    }

    /// "Friday, Jan 15", as the Mac titles a day.
    public static func dayTitle(for date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEEE, MMM d"
        return formatter.string(from: date)
    }
}

// MARK: - Forgiving Decoding

extension KeyedDecodingContainer {
    func yapString(_ key: Key) -> String? {
        guard let value = try? decodeIfPresent(String.self, forKey: key) else { return nil }
        return value.isEmpty ? nil : value
    }

    func yapBool(_ key: Key) -> Bool? {
        try? decodeIfPresent(Bool.self, forKey: key)
    }

    func yapDouble(_ key: Key) -> Double? {
        guard let value = try? decodeIfPresent(Double.self, forKey: key), value.isFinite else { return nil }
        return value
    }

    /// A whole number, also when it was written with a decimal point.
    func yapInt(_ key: Key) -> Int? {
        if let value = try? decodeIfPresent(Int.self, forKey: key) { return value }
        guard let value = yapDouble(key), abs(value) < 1e12 else { return nil }
        return Int(value.rounded())
    }

    /// An artwork id that is not 32 lowercase hex characters is no artwork at all.
    func yapArtworkID(_ key: Key) -> String? {
        guard let id = yapString(key), YapArtwork.isValidID(id) else { return nil }
        return id
    }

    /// A list in which one entry that cannot be read is dropped on its own.
    func yapList<Element: Decodable>(_ key: Key) -> [Element] {
        YapSyncLossy.list(self, key) ?? []
    }
}
