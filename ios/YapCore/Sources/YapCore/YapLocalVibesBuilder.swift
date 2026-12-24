import Foundation

// Vibes without a Mac, and Vibes with one.
//
// The iPhone tags its own Ambient and meeting turns with a mood and the sounds heard with
// them, and keeps its own dictations. `YapLocalVibesBuilder` turns those into the same days,
// meetings and trends the Mac sends, then folds them into the Mac's snapshot:
//
//   - The Mac's cover art, persona, palettes, captions and archetypes are kept as they are.
//   - Turns heard on this iPhone are never in the Mac's Vibes, so they are always added.
//   - Dictations reach the Mac with every sync and are counted there. Only the ones made
//     after the Mac's snapshot was generated are added, so nothing is counted twice.
//   - Turns and dictations that came from the Mac are left out: the Mac already counted them.
//   - A photo taken in Yap and chosen as a day's cover is that day's cover, over the Mac's.
//
// With Privacy Lock on, nothing that was said is shown: meeting summaries and highlights are
// removed, every meeting goes by when it was and not by its title, a day's cover made from a
// photo with writing in it, of an Ambient moment, or from what was overheard that day is left out
// with its caption, and every Ambient moment, heard on this iPhone or sent by the Mac, becomes a
// "Locked moment" with no moods, sounds, words, colors or cover, exactly as the Mac lists a moment
// its Ambient Vault has sealed.

public enum YapLocalVibesBuilder {
    public static let dayLimit = 30
    /// The newest meetings and the newest Ambient moments are kept each on their own: a day
    /// of Ambient Listening leaves dozens of moments, and must not push the meetings out.
    public static let meetingLimit = 200
    public static let momentLimit = 30
    /// The most samples in one meeting's mood timeline.
    public static let timelineSamples = 24
    public static let soundsPerItem = 8
    public static let soundsPerWindow = 10
    public static let highlightLimit = 5
    public static let highlightLength = 240
    /// A day or a window needs this many mood tags before it is given an archetype.
    public static let archetypeSamples = 5
    /// Turns without a session id that are this far apart belong to different moments.
    public static let sessionGap: TimeInterval = 10 * 60
    /// The iPhone does not time a turn, so speaking time is estimated at 150 words a minute.
    public static let wordsPerSecond = 2.5

    /// The Vibes to show: the iPhone's own, merged into the Mac's when there is one.
    ///
    /// - Parameters:
    ///   - mac: the last `GET /v1/vibes` answer, or `nil` when no Mac is paired.
    ///   - sessions: meetings recorded on this iPhone, for their titles.
    ///   - visualMoments: photos taken in Yap. One chosen as a day's cover becomes that
    ///     day's album art (`applyingDayCovers`).
    ///   - privateCoverArtworkIDs: the Mac's artwork of days whose cover it made from a
    ///     photo Privacy Lock hides (`YapSharedStore.privateCoverArtworkIDs`). Left out of
    ///     Vibes while the lock is on.
    ///   - privateCoverDays: the days such a photo was sent to the Mac to be the cover of
    ///     (`YapSharedStore.privateCoverDays`). The Mac's cover of those days is left out of
    ///     Vibes while the lock is on, answered for or not.
    ///   - photoCoverVersions: the versions of the Mac's covers that are photos from this
    ///     iPhone (`YapSharedStore.photoCoverVersions`). With "Real-Photo Day Covers" off
    ///     exactly those are left out, and a cover the Mac painted for the same day since
    ///     is shown.
    ///   - useRealPhotoDayCovers: "Real-Photo Day Covers" (`YapSettings.useRealPhotoDayCovers`).
    ///     Off, no photo is a day's cover and each day keeps its painted cover or its colors.
    ///   - calendar: the device calendar. Days are counted in the Mac's time zone when a
    ///     Mac snapshot names one, so a local day lines up with the Mac's day.
    public static func snapshot(
        mac: YapVibesSnapshot?,
        turns: [YapTranscriptTurn],
        dictations: [YapDictationItem],
        sessions: [YapMeetingSession] = [],
        visualMoments: [YapVisualMoment] = [],
        privateCoverArtworkIDs: Set<String> = [],
        privateCoverDays: [YapPrivateCoverDay] = [],
        photoCoverVersions: Set<YapPhotoCoverVersion> = [],
        privacyLockEnabled: Bool,
        useRealPhotoDayCovers: Bool = true,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> YapVibesSnapshot {
        var calendar = calendar
        if let mac, let zone = TimeZone(identifier: mac.timeZone) {
            calendar.timeZone = zone
        }
        // Dictations made before the Mac's snapshot have been synced and counted there.
        let cutoff = mac.map { $0.generatedDate ?? .distantFuture }
        let local = LocalVibes(
            turns: turns.filter { $0.origin != .mac },
            dictations: dictations.filter { item in
                guard item.source != .mac else { return false }
                guard let cutoff else { return true }
                return item.createdAt > cutoff
            },
            sessions: sessions.hidingGeneratedTitles(privacyLockEnabled),
            privacyLockEnabled: privacyLockEnabled,
            now: now,
            calendar: calendar
        )
        let merged = applyingDayCovers(
            to: merge(mac: mac, local: local, now: now, calendar: calendar),
            moments: visualMoments,
            privacyLockEnabled: privacyLockEnabled,
            privateCoverArtworkIDs: privateCoverArtworkIDs,
            privateCoverDays: privateCoverDays,
            photoCoverVersions: photoCoverVersions,
            useRealPhotoDayCovers: useRealPhotoDayCovers,
            now: now,
            calendar: calendar
        )
        return privacyLockEnabled ? redacted(merged) : merged
    }

    /// Removes what was said from a snapshot: every meeting's summary, highlights, caption and
    /// title. A title is hidden whoever gave it: the Mac's meetings do not say whether it was
    /// typed or made from what was said. A meeting's moods and sounds stay; they say how it
    /// felt, not what was in it. An Ambient moment is sealed altogether, the Mac's as well, and
    /// so are the cover and the caption of a day that were made from such moments.
    public static func redacted(_ snapshot: YapVibesSnapshot) -> YapVibesSnapshot {
        var copy = snapshot
        copy.ambientLocked = true
        copy.meetings = copy.meetings.map { meeting in
            var meeting = meeting.sealedIfAmbient
            meeting.title = meeting.neutralTitle
            meeting.summary = nil
            meeting.highlights = []
            meeting.caption = nil
            return meeting
        }
        copy.days = copy.days.map(\.sealingCover)
        return copy
    }

    // MARK: - Merge

    private static func merge(
        mac: YapVibesSnapshot?,
        local: LocalVibes,
        now: Date,
        calendar: Calendar
    ) -> YapVibesSnapshot {
        // Days: the Mac's, each with what this iPhone adds to it, then the iPhone's own.
        var days: [YapVibesDay] = []
        var seenDays = Set<String>()
        for day in mac?.days ?? [] where seenDays.insert(day.date).inserted {
            days.append(local.tallies[day.date].map { fold($0, into: day) } ?? day)
        }
        for key in local.dayKeys where !seenDays.contains(key) {
            guard let tally = local.tallies[key], tally.hasActivity else { continue }
            days.append(tally.day(key: key, calendar: calendar))
            seenDays.insert(key)
        }
        days.sort { $0.date > $1.date }
        days = Array(days.prefix(dayLimit))

        let meetings = newest((mac?.meetings ?? []) + local.meetings)

        let dayByKey = Dictionary(days.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first })
        let macDaily = Dictionary(
            (mac?.trends.daily ?? []).map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first }
        )
        // Oldest first, one point a day, quiet days included.
        let daily: [YapVibesDailyPoint] = local.dayKeys.reversed().map { key in
            let tally = local.tallies[key]
            var point = macDaily[key] ?? YapVibesDailyPoint(date: key)
            guard let tally, tally.hasActivity else { return point }
            point.sampleCount += tally.conversation.total
            point.speakingMinutes = rounded(point.speakingMinutes + tally.speakingSeconds / 60, places: 1)
            if let day = dayByKey[key] {
                point.chillScore = day.chillScore ?? point.chillScore
                point.dominantMood = day.dominantMood ?? point.dominantMood
            }
            return point
        }

        let week = window(
            days: 7, mac: mac?.trends.last7Days, local: local, range: 0..<7, previous: 7..<14, merged: dayByKey
        )
        let month = window(
            days: 30, mac: mac?.trends.last30Days, local: local, range: 0..<dayLimit, previous: nil, merged: dayByKey
        )

        return YapVibesSnapshot(
            version: mac?.version ?? 1,
            generatedAt: mac?.generatedAt ?? YapVibesDates.iso(now),
            macName: mac?.macName ?? "",
            timeZone: mac?.timeZone ?? calendar.timeZone.identifier,
            ambientLocked: (mac?.ambientLocked ?? false) || local.privacyLockEnabled,
            isPartial: mac?.isPartial ?? false,
            persona: mac?.persona,
            days: days,
            meetings: meetings,
            trends: YapVibesTrends(last7Days: week, last30Days: month, daily: daily)
        )
    }

    /// The newest `meetingLimit` meetings and the newest `momentLimit` Ambient moments, in
    /// one list, newest first.
    static func newest(_ all: [YapVibesMeeting]) -> [YapVibesMeeting] {
        let dated: [(date: Date, meeting: YapVibesMeeting)] = all.map { ($0.createdDate ?? .distantPast, $0) }
        let sorted = dated.sorted { $0.date != $1.date ? $0.date > $1.date : $0.meeting.id < $1.meeting.id }
        var meetings = 0
        var moments = 0
        return sorted.map(\.meeting).filter { meeting in
            if meeting.isAmbient {
                moments += 1
                return moments <= momentLimit
            }
            meetings += 1
            return meetings <= meetingLimit
        }
    }

    /// What this iPhone heard on a day the Mac also has, added to the Mac's day. The Mac's
    /// title, caption, cover, palette and archetype stay.
    private static func fold(_ tally: DayTally, into macDay: YapVibesDay) -> YapVibesDay {
        guard tally.hasActivity else { return macDay }
        var day = macDay
        day.turnCount += tally.turnCount
        day.dictationCount += tally.dictationCount
        day.meetingCount += tally.meetingCount
        day.ambientCount += tally.ambientCount
        day.lockedCount += tally.lockedCount
        day.wordCount += tally.wordCount
        day.speakingMinutes = rounded(day.speakingMinutes + tally.speakingSeconds / 60, places: 1)
        day.listeningMinutes = rounded(day.listeningMinutes + tally.listeningSeconds / 60, places: 1)

        if !tally.sounds.isEmpty {
            var sounds = SoundTally(macDay.topSounds)
            sounds.add(tally.sounds)
            day.topSounds = sounds.top(soundsPerItem)
        }
        if tally.conversation.total > 0 {
            var conversation = MoodTally(macDay.conversationMoods)
            conversation.add(tally.conversation)
            day.conversationMoods = conversation.shares
        }
        if tally.yours.total > 0 {
            let macYours = MoodTally(macDay.moods)
            var yours = macYours
            yours.add(tally.yours)
            day.moods = yours.shares
            day.chillScore = macYours.chillScore(anchoredTo: macDay.chillScore, adding: tally.yours)
            day.dominantMood = yours.dominant?.rawValue
            day.dominantMoodLabel = yours.dominant?.label
        } else if macDay.dominantMood == nil, tally.conversation.total > 0 {
            // The Mac had no mood for the day; what was heard here is all there is.
            day.chillScore = tally.conversation.chillScore
            day.dominantMood = tally.conversation.dominant?.rawValue
            day.dominantMoodLabel = tally.conversation.dominant?.label
        }
        return day
    }

    private static func window(
        days: Int,
        mac: YapVibesWindowSummary?,
        local: LocalVibes,
        range: Range<Int>,
        previous: Range<Int>?,
        merged: [String: YapVibesDay]
    ) -> YapVibesWindowSummary {
        let tally = local.total(range)
        let keys = range.compactMap { $0 < local.dayKeys.count ? local.dayKeys[$0] : nil }
        let activeDays = keys.filter { merged[$0] != nil }.count

        guard let mac, !mac.isEmpty || mac.chillScore != nil else {
            // The iPhone on its own.
            var summary = YapVibesWindowSummary(days: days)
            summary.activeDays = activeDays
            let mood = tally.voice
            summary.chillScore = mood.chillScore
            summary.dominantMood = mood.dominant?.rawValue
            summary.dominantMoodLabel = mood.dominant?.label
            summary.moods = mood.shares
            summary.topSounds = tally.sounds.top(soundsPerWindow)
            summary.speakingMinutes = rounded(tally.speakingSeconds / 60, places: 1)
            summary.listeningMinutes = rounded(tally.listeningSeconds / 60, places: 1)
            summary.turnCount = tally.turnCount
            summary.dictationCount = tally.dictationCount
            summary.meetingCount = tally.meetingCount
            summary.ambientCount = tally.ambientCount
            summary.wordCount = tally.wordCount
            summary.archetype = archetype(for: mood)
            if let previous, let chill = mood.chillScore, let before = local.total(previous).voice.chillScore {
                summary.chillChange = chill - before
            }
            return summary
        }

        var summary = mac
        summary.days = days
        summary.activeDays = max(mac.activeDays, activeDays)
        guard tally.hasActivity else { return summary }
        summary.turnCount += tally.turnCount
        summary.dictationCount += tally.dictationCount
        summary.meetingCount += tally.meetingCount
        summary.ambientCount += tally.ambientCount
        summary.wordCount += tally.wordCount
        summary.speakingMinutes = rounded(summary.speakingMinutes + tally.speakingSeconds / 60, places: 1)
        summary.listeningMinutes = rounded(summary.listeningMinutes + tally.listeningSeconds / 60, places: 1)
        if !tally.sounds.isEmpty {
            var sounds = SoundTally(mac.topSounds)
            sounds.add(tally.sounds)
            summary.topSounds = sounds.top(soundsPerWindow)
        }
        let added = tally.voice
        if added.total > 0 {
            let macMood = MoodTally(mac.moods)
            var mood = macMood
            mood.add(added)
            summary.moods = mood.shares
            summary.dominantMood = mood.dominant?.rawValue
            summary.dominantMoodLabel = mood.dominant?.label
            if let chill = macMood.chillScore(anchoredTo: mac.chillScore, adding: added) {
                // The change is measured against the same earlier days the Mac measured against.
                if let macChill = mac.chillScore, let macChange = mac.chillChange {
                    summary.chillChange = chill - (macChill - macChange)
                }
                summary.chillScore = chill
            }
            if summary.archetype == nil {
                summary.archetype = archetype(for: mood)
            }
        }
        return summary
    }

    // MARK: - Archetypes & Palettes

    /// The Mac's mood archetypes, as far as moods alone decide them. `nil` until there is
    /// enough to go on.
    static func archetype(for mood: MoodTally) -> YapVibesArchetype? {
        guard mood.total >= archetypeSamples, let chill = mood.chillScore else { return nil }
        let upbeat = mood.fraction(.happy) + mood.fraction(.surprised)
        if mood.fraction(.angry) >= 0.28 {
            return YapVibesArchetype(
                title: "Passionate Driver", summary: "Fired-up conviction — you push things across the line."
            )
        }
        if upbeat >= 0.38 {
            return YapVibesArchetype(
                title: "Upbeat Catalyst", summary: "Warm, high-momentum energy — you lift every take and call."
            )
        }
        if mood.fraction(.sad) >= 0.28 {
            return YapVibesArchetype(title: "Deep Thinker", summary: "Measured cadence — you weigh ideas out loud.")
        }
        if chill >= 74 {
            return YapVibesArchetype(
                title: "Steady Strategist", summary: "Grounded, calm delivery — deliberate and hard to rattle."
            )
        }
        return YapVibesArchetype(
            title: "Dynamic Communicator", summary: "A live mix of calm focus and expressive moments."
        )
    }

    /// Colors for a day or a moment that has no cover: one family per mood, shifted a little
    /// by `seed` so a week of calm days is not seven identical tiles.
    public static func palette(for mood: YapVibeMood?, seed: String) -> YapVibesPalette {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in seed.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        // -0.03 to 0.03 of the color wheel.
        let shift = (Double(hash % 1000) / 1000 - 0.5) * 0.06
        let base: (hue: Double, spread: Double, saturation: Double, brightness: Double)
        switch mood {
        case .neutral?: base = (0.53, 0.09, 0.62, 0.72)
        case .happy?: base = (0.93, 0.13, 0.60, 0.86)
        case .surprised?: base = (0.76, 0.10, 0.62, 0.80)
        case .sad?: base = (0.63, 0.07, 0.58, 0.62)
        case .angry?: base = (0.99, 0.05, 0.72, 0.78)
        case nil: base = (0.60, 0.04, 0.16, 0.56)
        }
        func color(_ hueOffset: Double, _ saturation: Double, _ brightness: Double) -> YapVibesRGBColor {
            var hue = (base.hue + shift + hueOffset).truncatingRemainder(dividingBy: 1)
            if hue < 0 { hue += 1 }
            return rgb(hue: hue, saturation: saturation, brightness: brightness)
        }
        return YapVibesPalette(
            dominant: color(0, base.saturation, base.brightness),
            secondary: color(base.spread, base.saturation * 0.85, base.brightness * 0.62),
            accent: color(-base.spread, min(1, base.saturation * 0.7), min(1, base.brightness * 1.14))
        )
    }

    private static func rgb(hue: Double, saturation: Double, brightness: Double) -> YapVibesRGBColor {
        let h = hue * 6
        let sector = Int(h) % 6
        let f = h - Double(Int(h))
        let p = brightness * (1 - saturation)
        let q = brightness * (1 - saturation * f)
        let t = brightness * (1 - saturation * (1 - f))
        switch sector {
        case 0: return YapVibesRGBColor(r: brightness, g: t, b: p)
        case 1: return YapVibesRGBColor(r: q, g: brightness, b: p)
        case 2: return YapVibesRGBColor(r: p, g: brightness, b: t)
        case 3: return YapVibesRGBColor(r: p, g: q, b: brightness)
        case 4: return YapVibesRGBColor(r: t, g: p, b: brightness)
        default: return YapVibesRGBColor(r: brightness, g: p, b: q)
        }
    }

    static func rounded(_ value: Double, places: Int) -> Double {
        guard value.isFinite else { return 0 }
        let scale = pow(10, Double(places))
        return (value * scale).rounded() / scale
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    /// One line, at most `limit` characters.
    static func line(_ text: String, limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
    }
}

// MARK: - Tallies

/// A mood breakdown that can take in the Mac's shares and the iPhone's counts alike.
struct MoodTally: Equatable {
    /// How many moments were tagged with each mood.
    private(set) var counts: [YapVibeMood: Int] = [:]
    /// What each mood weighs. The Mac weighs a calm dictation less than a calm turn in a
    /// meeting, so its shares are not simply its counts.
    private(set) var weights: [YapVibeMood: Double] = [:]

    init() {}

    /// The Mac's shares, with their own weighting kept: each mood weighs its fraction of
    /// the total count.
    init(_ shares: [YapVibesMoodShare]) {
        let total = Double(shares.reduce(0) { $0 + $1.count })
        let fractions = shares.reduce(0) { $0 + $1.fraction }
        for share in shares {
            guard let mood = share.vibeMood else { continue }
            counts[mood, default: 0] += share.count
            let weight = fractions > 0 ? share.fraction / fractions * total : Double(share.count)
            weights[mood, default: 0] += weight
        }
    }

    mutating func add(_ mood: YapVibeMood, count: Int = 1) {
        counts[mood, default: 0] += count
        weights[mood, default: 0] += Double(count)
    }

    mutating func add(_ other: MoodTally) {
        for (mood, count) in other.counts { counts[mood, default: 0] += count }
        for (mood, weight) in other.weights { weights[mood, default: 0] += weight }
    }

    var total: Int {
        counts.values.reduce(0, +)
    }

    private var weight: Double {
        weights.values.reduce(0, +)
    }

    func fraction(_ mood: YapVibeMood) -> Double {
        let all = weight
        return all > 0 ? (weights[mood] ?? 0) / all : 0
    }

    /// 0 to 100, the Mac's weighting: Calm 1, Upbeat 0.72, Reflective 0.65, Excited 0.45, Heated 0.
    var chillScore: Int? {
        let all = weight
        guard all > 0 else { return nil }
        let weighted = YapVibeMood.allCases.reduce(0.0) { $0 + (weights[$1] ?? 0) * $1.chillWeight }
        return Int((weighted / all * 100).rounded())
    }

    /// The chill score after `added` joins this breakdown, when this breakdown is the Mac's
    /// and the Mac gave its own score for it. The Mac's score is kept as the starting point
    /// and moved only by what is added, so a day the iPhone adds nothing to keeps exactly
    /// the number the Mac shows, whatever rounding its shares went through.
    func chillScore(anchoredTo macScore: Int?, adding added: MoodTally) -> Int? {
        guard let macScore, total > 0 else {
            var all = self
            all.add(added)
            return all.chillScore
        }
        let addedWeight = added.weight
        guard addedWeight > 0 else { return macScore }
        let addedChill = YapVibeMood.allCases.reduce(0.0) { $0 + (added.weights[$1] ?? 0) * $1.chillWeight }
        let base = Double(total)
        return Int(((Double(macScore) * base + addedChill * 100) / (base + addedWeight)).rounded())
    }

    /// The heaviest mood; the Mac's order decides a tie.
    var dominant: YapVibeMood? {
        var best: YapVibeMood?
        var bestWeight = 0.0
        for mood in YapVibeMood.allCases {
            let value = weights[mood] ?? 0
            if value > bestWeight {
                best = mood
                bestWeight = value
            }
        }
        return best
    }

    /// Largest share first.
    var shares: [YapVibesMoodShare] {
        // In steps with their types spelled out: as one chain it took the type checker a
        // second and a half, and Xcode 26.3 gives up on less in a Release build.
        var ranked: [(index: Int, share: YapVibesMoodShare)] = []
        for (index, mood) in YapVibeMood.allCases.enumerated() {
            let count: Int = counts[mood] ?? 0
            let weight: Double = weights[mood] ?? 0
            guard count > 0 || weight > 0 else { continue }
            let share = YapVibesMoodShare(
                mood: mood.rawValue,
                label: mood.label,
                count: count,
                fraction: YapLocalVibesBuilder.rounded(fraction(mood), places: 3)
            )
            ranked.append((index, share))
        }
        ranked.sort { a, b in
            if a.share.fraction != b.share.fraction { return a.share.fraction > b.share.fraction }
            return a.index < b.index
        }
        return ranked.map { $0.share }
    }
}

/// How often each sound was heard.
struct SoundTally: Equatable {
    private var counts: [String: (label: String, category: String, count: Int)] = [:]

    init() {}

    init(_ sounds: [YapVibesSoundTag]) {
        add(sounds)
    }

    static func == (lhs: SoundTally, rhs: SoundTally) -> Bool {
        lhs.top(.max) == rhs.top(.max)
    }

    var isEmpty: Bool {
        counts.isEmpty
    }

    mutating func add(label: String, category: String, count: Int = 1) {
        let key = label.lowercased()
        guard !key.isEmpty, count > 0 else { return }
        if var existing = counts[key] {
            existing.count += count
            if existing.category.isEmpty { existing.category = category }
            counts[key] = existing
        } else {
            counts[key] = (label, category, count)
        }
    }

    mutating func add(_ sounds: [YapVibesSoundTag]) {
        for sound in sounds { add(label: sound.label, category: sound.category, count: sound.count) }
    }

    mutating func add(_ other: SoundTally) {
        for value in other.counts.values { add(label: value.label, category: value.category, count: value.count) }
    }

    mutating func add(_ tag: YapSoundTag) {
        guard tag.isAcoustic else { return }
        add(label: tag.displayLabel, category: tag.vibesCategory)
    }

    /// Most heard first; the name decides a tie.
    func top(_ limit: Int) -> [YapVibesSoundTag] {
        let sorted = counts.values.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.label < $1.label
        }
        return sorted.prefix(limit).map { YapVibesSoundTag(label: $0.label, category: $0.category, count: $0.count) }
    }
}

extension YapSoundTag {
    /// The category the Mac files a sound under.
    var vibesCategory: String {
        switch self {
        case .laughter, .applause, .cough, .sneeze, .sigh, .crying:
            return "reaction"
        case .music:
            return "music"
        case .phoneRing, .alarm, .doorbell, .chime, .knock:
            return "alert"
        case .dogBark, .cat, .birds:
            return "animal"
        case .weather, .traffic, .water, .crowd:
            return "ambient"
        case .typing, .door, .footsteps, .appliance:
            return "activity"
        case .decision, .actionItem, .question, .focus:
            return "speech"
        }
    }
}

/// What this iPhone heard on one day.
struct DayTally: Equatable {
    /// Turns the user spoke ("You"). The iPhone cannot tell voices apart yet, so a turn heard
    /// by the microphone counts as conversation.
    var yours = MoodTally()
    /// Every turn with a mood.
    var conversation = MoodTally()
    var sounds = SoundTally()
    var turnCount = 0
    var dictationCount = 0
    var meetingCount = 0
    var ambientCount = 0
    var lockedCount = 0
    var wordCount = 0
    var speakingSeconds = 0.0
    var listeningSeconds = 0.0

    var hasActivity: Bool {
        turnCount > 0 || dictationCount > 0 || meetingCount > 0 || ambientCount > 0 || lockedCount > 0
    }

    /// The breakdown that speaks for the day: the user's own voice when there is any of it.
    var voice: MoodTally {
        yours.total > 0 ? yours : conversation
    }

    mutating func add(_ other: DayTally) {
        yours.add(other.yours)
        conversation.add(other.conversation)
        sounds.add(other.sounds)
        turnCount += other.turnCount
        dictationCount += other.dictationCount
        meetingCount += other.meetingCount
        ambientCount += other.ambientCount
        lockedCount += other.lockedCount
        wordCount += other.wordCount
        speakingSeconds += other.speakingSeconds
        listeningSeconds += other.listeningSeconds
    }

    /// A day only this iPhone knows about.
    func day(key: String, calendar: Calendar) -> YapVibesDay {
        let mood = voice
        let date = YapVibesDates.date(fromDayKey: key, calendar: calendar)
        return YapVibesDay(
            date: key,
            title: date.map { YapVibesDates.dayTitle(for: $0, calendar: calendar) } ?? key,
            dominantMood: mood.dominant?.rawValue,
            dominantMoodLabel: mood.dominant?.label,
            chillScore: mood.chillScore,
            moods: yours.shares,
            conversationMoods: conversation.shares,
            topSounds: sounds.top(YapLocalVibesBuilder.soundsPerItem),
            speakingMinutes: YapLocalVibesBuilder.rounded(speakingSeconds / 60, places: 1),
            listeningMinutes: YapLocalVibesBuilder.rounded(listeningSeconds / 60, places: 1),
            turnCount: turnCount,
            dictationCount: dictationCount,
            meetingCount: meetingCount,
            ambientCount: ambientCount,
            lockedCount: lockedCount,
            wordCount: wordCount,
            archetype: YapLocalVibesBuilder.archetype(for: mood),
            palette: YapLocalVibesBuilder.palette(for: mood.dominant, seed: key)
        )
    }
}

// MARK: - The iPhone's Own Vibes

/// Days and moments worked out from what is on this iPhone.
struct LocalVibes {
    /// Index 0 is today.
    let dayKeys: [String]
    private(set) var tallies: [String: DayTally] = [:]
    private(set) var meetings: [YapVibesMeeting] = []
    let privacyLockEnabled: Bool

    private static let selfNames: Set<String> = ["you", "me"]

    init(
        turns: [YapTranscriptTurn],
        dictations: [YapDictationItem],
        sessions: [YapMeetingSession],
        privacyLockEnabled: Bool,
        now: Date,
        calendar: Calendar
    ) {
        self.privacyLockEnabled = privacyLockEnabled
        let today = calendar.startOfDay(for: now)
        dayKeys = (0..<YapLocalVibesBuilder.dayLimit).compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: today).map {
                YapVibesDates.dayKey(for: $0, calendar: calendar)
            }
        }
        let window = Set(dayKeys)

        for item in dictations {
            let key = YapVibesDates.dayKey(for: item.createdAt, calendar: calendar)
            guard window.contains(key) else { continue }
            let words = item.wordCount
            var tally = tallies[key] ?? DayTally()
            tally.dictationCount += 1
            tally.wordCount += words
            tally.speakingSeconds += item.durationSeconds > 0
                ? item.durationSeconds
                : Double(words) / YapLocalVibesBuilder.wordsPerSecond
            tallies[key] = tally
        }

        let titles = Dictionary(sessions.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        for moment in Self.moments(in: turns) {
            guard let first = moment.turns.first else { continue }
            let key = YapVibesDates.dayKey(for: first.timestamp, calendar: calendar)
            guard window.contains(key) else { continue }
            // Privacy Lock seals what the microphone overheard. A meeting the user chose to
            // record keeps its moods, and loses only its words (`redacted`).
            let isLocked = privacyLockEnabled && moment.isAmbient
            var tally = tallies[key] ?? DayTally()
            if isLocked {
                tally.lockedCount += 1
            } else {
                tally.add(Self.tally(of: moment))
            }
            tallies[key] = tally
            meetings.append(Self.meeting(
                moment, title: moment.sessionId.flatMap { titles[$0] }, key: key, isLocked: isLocked
            ))
        }
    }

    /// The days in `range` (0 is today) as one.
    func total(_ range: Range<Int>) -> DayTally {
        var sum = DayTally()
        for index in range where index < dayKeys.count {
            if let tally = tallies[dayKeys[index]] { sum.add(tally) }
        }
        return sum
    }

    // MARK: Moments

    /// A run of turns that belong together: one recorded meeting, or one stretch of Ambient
    /// Listening.
    struct Moment {
        var sessionId: UUID?
        var isAmbient: Bool
        var turns: [YapTranscriptTurn]
    }

    /// Turns with a session id are grouped by it. The rest are split wherever the source
    /// changes or more than `sessionGap` passes without a word.
    static func moments(in turns: [YapTranscriptTurn]) -> [Moment] {
        let sorted = turns.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            return $0.id.uuidString < $1.id.uuidString
        }
        var bySession: [UUID: Int] = [:]
        var moments: [Moment] = []
        var open: Int?
        for turn in sorted {
            if let session = turn.sessionId {
                if let index = bySession[session] {
                    moments[index].turns.append(turn)
                    // A sample conversation mixes sources under one id: one moment, and a
                    // meeting as soon as any of it was recorded as one.
                    if turn.source == .meeting { moments[index].isAmbient = false }
                } else {
                    bySession[session] = moments.count
                    moments.append(Moment(sessionId: session, isAmbient: turn.source == .ambient, turns: [turn]))
                }
                continue
            }
            if let index = open, let last = moments[index].turns.last,
               moments[index].isAmbient == (turn.source == .ambient),
               turn.timestamp.timeIntervalSince(last.timestamp) <= YapLocalVibesBuilder.sessionGap {
                moments[index].turns.append(turn)
            } else {
                open = moments.count
                moments.append(Moment(sessionId: nil, isAmbient: turn.source == .ambient, turns: [turn]))
            }
        }
        return moments
    }

    private static func isSelf(_ speaker: String) -> Bool {
        selfNames.contains(speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private static func tally(of moment: Moment) -> DayTally {
        var tally = DayTally()
        if moment.isAmbient {
            tally.ambientCount = 1
        } else {
            tally.meetingCount = 1
        }
        for turn in moment.turns {
            let words = YapLocalVibesBuilder.wordCount(turn.text)
            let seconds = Double(words) / YapLocalVibesBuilder.wordsPerSecond
            let mine = isSelf(turn.speaker)
            tally.turnCount += 1
            tally.wordCount += words
            if mine {
                tally.speakingSeconds += seconds
            } else {
                tally.listeningSeconds += seconds
            }
            if let tag = turn.moodTag {
                let mood = YapVibeMood(tag)
                tally.conversation.add(mood)
                if mine { tally.yours.add(mood) }
            }
            for tag in turn.soundTags { tally.sounds.add(tag) }
        }
        return tally
    }

    private static func meeting(_ moment: Moment, title: String?, key: String, isLocked: Bool) -> YapVibesMeeting {
        let turns = moment.turns
        let first = turns.first?.timestamp ?? Date(timeIntervalSince1970: 0)
        let last = turns.last?.timestamp ?? first
        let lastWords = turns.last.map { YapLocalVibesBuilder.wordCount($0.text) } ?? 0
        let duration = last.timeIntervalSince(first) + Double(lastWords) / YapLocalVibesBuilder.wordsPerSecond
        let id = "iphone-" + (moment.sessionId ?? turns.first?.id ?? UUID()).uuidString.lowercased()

        if isLocked {
            return YapVibesMeeting(
                id: id,
                title: YapVibesMeeting.lockedTitle,
                createdAt: YapVibesDates.iso(first),
                date: key,
                durationSeconds: YapLocalVibesBuilder.rounded(duration, places: 0),
                isAmbient: true,
                isLocked: true
            )
        }

        let tally = tally(of: moment)
        let mood = tally.conversation
        let tagged = turns.compactMap { turn -> YapVibesMoodSample? in
            guard let tag = turn.moodTag else { return nil }
            return YapVibesMoodSample(
                t: YapLocalVibesBuilder.rounded(turn.timestamp.timeIntervalSince(first), places: 1),
                mood: YapVibeMood(tag).rawValue
            )
        }
        // The turns Yap tagged as a decision, an action or a key point are the highlights.
        let highlights = turns
            .filter { turn in turn.soundTags.contains { $0 == .decision || $0 == .actionItem || $0 == .focus } }
            .prefix(YapLocalVibesBuilder.highlightLimit)
            .map { YapLocalVibesBuilder.line($0.text, limit: YapLocalVibesBuilder.highlightLength) }

        let fallback = moment.isAmbient ? "Ambient Moment" : "Meeting"
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return YapVibesMeeting(
            id: id,
            title: name.isEmpty ? fallback : name,
            createdAt: YapVibesDates.iso(first),
            date: key,
            durationSeconds: YapLocalVibesBuilder.rounded(duration, places: 0),
            isAmbient: moment.isAmbient,
            isLocked: false,
            dominantMood: mood.dominant?.rawValue,
            dominantMoodLabel: mood.dominant?.label,
            chillScore: mood.chillScore,
            moods: mood.shares,
            moodTimeline: Self.thinned(tagged, to: YapLocalVibesBuilder.timelineSamples),
            sounds: tally.sounds.top(YapLocalVibesBuilder.soundsPerItem),
            speakerCount: Set(turns.map { $0.speaker.lowercased() }).count,
            turnCount: tally.turnCount,
            wordCount: tally.wordCount,
            speakingSeconds: YapLocalVibesBuilder.rounded(tally.speakingSeconds, places: 0),
            listeningSeconds: YapLocalVibesBuilder.rounded(tally.listeningSeconds, places: 0),
            highlights: Array(highlights),
            palette: YapLocalVibesBuilder.palette(for: mood.dominant, seed: id)
        )
    }

    /// At most `limit` samples, evenly picked, first and last kept.
    private static func thinned(_ samples: [YapVibesMoodSample], to limit: Int) -> [YapVibesMoodSample] {
        guard samples.count > limit, limit > 1 else { return samples }
        let step = Double(samples.count - 1) / Double(limit - 1)
        return (0..<limit).map { samples[Int((Double($0) * step).rounded())] }
    }
}
