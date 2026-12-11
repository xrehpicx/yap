import Foundation

// MARK: - Raj's 5 Approved Home Cover Aesthetics (Fable 5.2 Horizon Spec)

/// The 5 curated dark-grounded Home aesthetics selected by Raj from `/tmp/yap-fable-home-mocks/home_aesthetics.md`.
/// Each motif holds for the whole day while `wordsToday` drives density, `lastHourWords` drives motion,
/// and the local clock drives the shared dawn/daylight/dusk/night palette & light.
enum HomeCoverAesthetic: String, Codable, CaseIterable, Identifiable, Sendable {
    case thermalGlass
    case obsidianContours
    case neonRain
    case mossAndDew
    case grooveLight

    static let `default`: HomeCoverAesthetic = .thermalGlass

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .thermalGlass: return "Thermal Glass"
        case .obsidianContours: return "Obsidian Contours"
        case .neonRain: return "Neon Rain"
        case .mossAndDew: return "Moss & Dew"
        case .grooveLight: return "Groove Light"
        }
    }

    var tagline: String {
        switch self {
        case .thermalGlass: return "The heatmap, seen through fluted glass."
        case .obsidianContours: return "A dark map of the day that lights up line by line."
        case .neonRain: return "City light through a wet window — The Ambient cover’s sibling."
        case .mossAndDew: return "A dark garden that collects a drop for every thought."
        case .grooveLight: return "Voice as a record. Light runs along the grooves."
        }
    }

    /// QA chroma minimum: `Obsidian Contours` uses thin luminous contour lines that legitimately
    /// measure 4–6% chromatic pixels, so its chroma floor is lowered to 3% (0.03) instead of 8%.
    var qaMinimumChromaFraction: Double {
        switch self {
        case .obsidianContours:
            return CoverImageQA.thinLineMinimumChromaFraction // 0.03
        case .thermalGlass, .neonRain, .mossAndDew, .grooveLight:
            return CoverImageQA.defaultMinimumChromaFraction // 0.08
        }
    }

    /// Cycles forward or backward through the 5 aesthetics cleanly.
    func stepped(by delta: Int) -> HomeCoverAesthetic {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self), !all.isEmpty else { return .default }
        let next = ((idx + delta) % all.count + all.count) % all.count
        return all[next]
    }

    /// 4-tier density subject clauses verbatim from `/tmp/yap-fable-home-mocks/home_aesthetics.md`.
    func subjectClause(for tier: HomeDensityTier, pace: HomePaceLevel) -> String {
        let motionSuffix: String = {
            switch pace {
            case .still: return ""
            case .drifting: return ", gentle drifting motion"
            case .fast: return ", kinetic energetic motion"
            }
        }()

        switch (self, tier) {
        case (.thermalGlass, .sparse):
            return "Abstract photograph of one small soft glowing colour bloom behind thick vertical fluted ribbed glass, mostly cold dark glass, the glow refracted into fine vertical bands\(motionSuffix)"
        case (.thermalGlass, .steady):
            return "Abstract photograph of three soft glowing heat-map colour blooms behind thick vertical fluted ribbed glass, smooth gradients refracted into fine vertical bands\(motionSuffix)"
        case (.thermalGlass, .flow):
            return "Abstract photograph of many bright overlapping heat-map colour blooms streaking sideways behind thick vertical fluted ribbed glass, gradients refracted into fine vertical bands\(motionSuffix)"
        case (.thermalGlass, .packed):
            return "Abstract photograph of a dense wall of intense glowing heat-map colour behind thick vertical fluted ribbed glass, deep gradients refracted into fine vertical bands\(motionSuffix)"

        case (.obsidianContours, .sparse):
            return "Macro photograph of smoked black obsidian terrain carved with topographic contour ridges, a single thin glowing contour line\(motionSuffix)"
        case (.obsidianContours, .steady):
            return "Macro photograph of smoked black obsidian terrain carved with topographic contour ridges, a handful of glowing contour lines tracing the ridges\(motionSuffix)"
        case (.obsidianContours, .flow):
            return "Macro photograph of smoked black obsidian terrain carved with topographic contour ridges, many bright glowing contour lines flowing along the ridges like molten current\(motionSuffix)"
        case (.obsidianContours, .packed):
            return "Macro photograph of smoked black obsidian terrain carved with topographic contour ridges, every ridge glowing, a dense field of luminous lines pooling in the valleys\(motionSuffix)"

        case (.neonRain, .sparse):
            return "Close-up photograph of a rain-covered dark glass pane before sunrise, the glass mostly dark, two small glowing out-of-focus bokeh orbs far apart, fine droplets on the glass\(motionSuffix)"
        case (.neonRain, .steady):
            return "Close-up photograph of a rain-covered dark glass pane, a loose row of glowing out-of-focus bokeh orbs, droplets catching the light\(motionSuffix)"
        case (.neonRain, .flow):
            return "Close-up photograph of a rain-covered dark glass pane, many large glowing out-of-focus bokeh orbs, streaking water droplets\(motionSuffix)"
        case (.neonRain, .packed):
            return "Close-up photograph of a rain-covered dark glass pane, densely packed overlapping glowing bokeh orbs, heavy water streaks\(motionSuffix)"

        case (.mossAndDew, .sparse):
            return "Dark macro photograph of deep green moss and fern fronds, a soft shaft of light across the middle, a single large dewdrop catching the light\(motionSuffix)"
        case (.mossAndDew, .steady):
            return "Dark macro photograph of deep green moss and fern fronds in shadow, a scatter of dewdrops along the fronds each catching the light\(motionSuffix)"
        case (.mossAndDew, .flow):
            return "Dark macro photograph of deep green moss and fern fronds covered in hundreds of glittering dewdrops, strong coloured backlight glowing through the fronds\(motionSuffix)"
        case (.mossAndDew, .packed):
            return "Dark macro photograph of deep green moss and fern fronds drenched in dew, the drops glowing like tiny lanterns in near darkness\(motionSuffix)"

        case (.grooveLight, .sparse):
            return "Extreme macro photograph of black vinyl grooves, one thin line of light catching a single groove\(motionSuffix)"
        case (.grooveLight, .steady):
            return "Extreme macro photograph of black vinyl grooves, a soft fan of light glinting across the grooves\(motionSuffix)"
        case (.grooveLight, .flow):
            return "Extreme macro photograph of black vinyl grooves, bright streaks of refracted light racing across the grooves, motion blur\(motionSuffix)"
        case (.grooveLight, .packed):
            return "Extreme macro photograph of black vinyl grooves, the whole surface shimmering with dense bright refracted light arcs from edge to edge\(motionSuffix)"
        }
    }
}

// MARK: - Home Day Density, Pace & Shared Clock Daypart

enum HomeDensityTier: Int, Codable, CaseIterable, Sendable {
    case sparse = 0  // < 1,000 words
    case steady = 1  // 1,000..<2,000 words
    case flow = 2    // 2,000..<4,000 words
    case packed = 3  // >= 4,000 words

    static func from(wordsToday: Int) -> HomeDensityTier {
        switch wordsToday {
        case ..<1_000: return .sparse
        case 1_000..<2_000: return .steady
        case 2_000..<4_000: return .flow
        default: return .packed
        }
    }
}

enum HomePaceLevel: String, Codable, Sendable {
    case still     // < 150 words in last hour
    case drifting  // 150..<600 words in last hour
    case fast      // >= 600 words in last hour

    static func from(lastHourWords: Int) -> HomePaceLevel {
        switch lastHourWords {
        case ..<150: return .still
        case 150..<600: return .drifting
        default: return .fast
        }
    }
}

/// Four dayparts per Fable 5.2 spec: morning (5–12), afternoon (12–17), evening (17–22), night (22–5).
enum HomeDaypart: Int, Codable, CaseIterable, Sendable {
    case morning = 0    // 05:00..<12:00
    case afternoon = 1  // 12:00..<17:00
    case evening = 2    // 17:00..<22:00
    case night = 3      // 22:00..<05:00

    static func from(hour: Int) -> HomeDaypart {
        let h = ((hour % 24) + 24) % 24
        switch h {
        case 5..<12: return .morning
        case 12..<17: return .afternoon
        case 17..<22: return .evening
        default: return .night
        }
    }

    /// Forward daypart steps within the same calendar day (`0..<4`).
    static func elapsedSteps(from earlier: HomeDaypart, to current: HomeDaypart) -> Int {
        ((current.rawValue - earlier.rawValue) % 4 + 4) % 4
    }

    /// Shared clock palette phrase from `/tmp/yap-fable-home-mocks/home_aesthetics.md`.
    var palettePhrase: String {
        switch self {
        case .morning: return "pale peach and ice blue on deep teal-navy"
        case .afternoon: return "aqua cyan and soft gold on deep blue"
        case .evening: return "molten amber-orange and cobalt blue on indigo-black"
        case .night: return "deep violet and ultramarine with ember-red glow on black"
        }
    }

    /// Palette color names for deterministic fallback gradient tiles.
    var paletteNames: [String] {
        switch self {
        case .morning: return ["teal", "cerulean", "amber"]
        case .afternoon: return ["cyan", "sapphire", "gold"]
        case .evening: return ["amber", "cobalt", "indigo"]
        case .night: return ["violet", "indigo", "crimson"]
        }
    }

    var dominantHueDegrees: Double {
        CoverArtDirector.hueDegrees(forColorName: paletteNames[0])
    }

    /// Shared clock lighting clause from `/tmp/yap-fable-home-mocks/home_aesthetics.md`.
    var lightClause: String {
        switch self {
        case .morning: return "low cool dawn light with one soft warm source"
        case .afternoon: return "clear daylight, sharp clean highlights"
        case .evening: return "dusk light, gold and neon glow"
        case .night: return "one warm tungsten source in haze, deep shadows"
        }
    }
}

// MARK: - Home Day Cover Manifest & Evolution Engine

struct HomeDayCoverVersion: Codable, Equatable, Identifiable, Sendable {
    var id: Int { version }
    let version: Int
    let fileName: String
    let aesthetic: HomeCoverAesthetic
    let wordsThen: Int
    let daypart: HomeDaypart
    let reason: String
    let captionLine: String
    let updatedAt: Date

    var asCoverVersionEntry: CoverVersionEntry {
        CoverVersionEntry(
            version: version,
            fileName: fileName,
            line: captionLine,
            motifKey: aesthetic.rawValue,
            dominantHue: daypart.dominantHueDegrees,
            momentCount: wordsThen,
            updatedAt: updatedAt
        )
    }
}

struct HomeDayCoverManifest: Codable, Equatable, Sendable {
    let dayKey: String
    var aesthetic: HomeCoverAesthetic = .default
    var lastWordCount: Int = 0
    var lastMilestoneReached: Int = 0
    var lastDaypart: HomeDaypart? = nil
    var lastRunAt: Date? = nil
    var automaticRendersToday: Int = 0
    var versions: [HomeDayCoverVersion] = []
    var activeVersion: Int? = nil

    var currentEntry: HomeDayCoverVersion? {
        if let active = activeVersion, let match = versions.first(where: { $0.version == active }) {
            return match
        }
        return versions.last
    }
}

/// Non-intrusive, dictation-first daily Home cover scheduler (`B. Horizon`).
/// Works for dictation-only users (Ambient OFF, 0 meetings), checked only after a dictation lands,
/// and never adds latency to live typing (hotkey press kills any in-flight background render).
enum HomeDayCoverEvolution {
    /// Word milestones that earn a new daily cover version.
    static let wordMilestones: [Int] = [150, 1_000, 2_000, 4_000, 8_000]
    /// Stale-light trigger: >= 2 dayparts ago AND >= 300 new words since last cover.
    static let staleDaypartThreshold = 2
    static let staleLightMinimumNewWords = 300
    /// Minimum spacing between automatic daily renders (45 minutes).
    static let minRunIntervalSeconds: TimeInterval = 45 * 60
    /// Maximum automatic daily renders per calendar day.
    static let maxAutomaticRendersPerDay = 6
    /// Maximum stored daily versions shown in the popover evolution strip.
    static let maxVersionsPerDay = maxAutomaticRendersPerDay
    /// Quiet window after dictation hotkey before starting background generation.
    static let hotkeyIdleSeconds: TimeInterval = 10.0

    /// Canonical local calendar day key (`YYYY-MM-DD`) shared by Home covers and History day chapters.
    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    struct TriggerContext: Sendable {
        let now: Date
        let hour: Int
        let wordsToday: Int
        let lastHourWords: Int
        let secondsSinceLastDictationHotkey: TimeInterval
        let isDictationHotkeyHeld: Bool
        let isLiveSpeechActive: Bool
        let isRecordingMeeting: Bool
        let pendingTranscriptions: Int
    }

    enum TriggerReason: Equatable, Sendable {
        case passedMilestone(Int)
        case staleLight(daypartsElapsed: Int, addedWords: Int)

        var label: String {
            switch self {
            case .passedMilestone(let m):
                return "Passed \(m.formatted()) words"
            case .staleLight:
                return "Daylight shifted"
            }
        }
    }

    enum Decision: Equatable, Sendable {
        case eligible(TriggerReason)
        case belowFirstMilestone
        case noNewTrigger
        case dailyCapReached
        case deferredRateLimit(remaining: TimeInterval)
        case deferredBusy
        case deferredHotkeyCooldown(remaining: TimeInterval)
    }

    /// Evaluates whether a dictation landing should trigger a background Home cover render.
    static func evaluateTrigger(
        manifest: HomeDayCoverManifest,
        context: TriggerContext
    ) -> Decision {
        guard context.wordsToday >= (wordMilestones.first ?? 150) else {
            return .belowFirstMilestone
        }
        guard manifest.automaticRendersToday < maxAutomaticRendersPerDay else {
            return .dailyCapReached
        }

        // Check milestone or stale-light eligibility first.
        let highestCrossedMilestone = wordMilestones.last { context.wordsToday >= $0 } ?? 0
        let crossedNewMilestone = highestCrossedMilestone > manifest.lastMilestoneReached
            || (manifest.versions.isEmpty && highestCrossedMilestone >= 150)

        let currentDaypart = HomeDaypart.from(hour: context.hour)
        let addedWords = max(0, context.wordsToday - manifest.lastWordCount)
        let staleTrigger: TriggerReason? = {
            guard let prevPart = manifest.lastDaypart else { return nil }
            let elapsed = HomeDaypart.elapsedSteps(from: prevPart, to: currentDaypart)
            if elapsed >= staleDaypartThreshold && addedWords >= staleLightMinimumNewWords {
                return .staleLight(daypartsElapsed: elapsed, addedWords: addedWords)
            }
            return nil
        }()

        let reason: TriggerReason
        if crossedNewMilestone {
            reason = .passedMilestone(highestCrossedMilestone)
        } else if let staleTrigger {
            reason = staleTrigger
        } else {
            return .noNewTrigger
        }

        // Enforce 45-minute rate limit between automatic renders (first cover of the day is immediate once idle).
        if let lastRun = manifest.lastRunAt {
            let elapsed = context.now.timeIntervalSince(lastRun)
            if elapsed < minRunIntervalSeconds {
                return .deferredRateLimit(remaining: minRunIntervalSeconds - elapsed)
            }
        }

        // Idle & zero-latency dictation guards.
        if context.isDictationHotkeyHeld
            || context.isLiveSpeechActive
            || context.isRecordingMeeting
            || context.pendingTranscriptions > 0
        {
            return .deferredBusy
        }
        if context.secondsSinceLastDictationHotkey < hotkeyIdleSeconds {
            return .deferredHotkeyCooldown(remaining: hotkeyIdleSeconds - context.secondsSinceLastDictationHotkey)
        }

        return .eligible(reason)
    }

    // MARK: - Deterministic Prompt & Caption Builders (Zero LLM Wait)

    /// Builds a guaranteed non-human, banned-word-free FLUX.2-Klein prompt for one of Raj's 5 Home aesthetics.
    static func buildPrompt(
        aesthetic: HomeCoverAesthetic,
        wordsToday: Int,
        lastHourWords: Int,
        hour: Int,
        correctiveClause: String? = nil,
        isLandscape: Bool = true
    ) -> String {
        let tier = HomeDensityTier.from(wordsToday: wordsToday)
        let pace = HomePaceLevel.from(lastHourWords: lastHourWords)
        let daypart = HomeDaypart.from(hour: hour)

        let subject = aesthetic.subjectClause(for: tier, pace: pace)
        let frameDesc = isLandscape ? "wide 2:1 panoramic landscape frame" : "square frame"
        var prompt =
            "\(subject), colours are \(daypart.palettePhrase), \(daypart.lightClause), "
            + "the subject spreads across the whole image, deep dark ground, rich saturated colour, high detail. "
            + "The scene fills the entire \(frameDesc) edge to edge with no border, no frame, no vignette, no text, no lettering, no people."
        if let correctiveClause, !correctiveClause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            prompt += " \(correctiveClause.trimmingCharacters(in: .whitespacesAndNewlines))."
        }
        return Flux2PromptSanitizer.sanitize(prompt)
    }

    /// Deterministic 1-line day summary caption built from today's word count, peak hour, and cadence.
    /// Zero LLM wait when opening Home or inspecting the popover.
    static func captionLine(
        wordsToday: Int,
        peakHour: Int?,
        lastHourWords: Int,
        hour: Int
    ) -> String {
        let wordText = "\(wordsToday.formatted()) \(wordsToday == 1 ? "word" : "words")"
        let peakClause: String = {
            guard let peakHour else { return "" }
            return ", peaking around \(hourLabel(peakHour))"
        }()
        let cadenceNote: String = {
            if lastHourWords >= 600 {
                return " In full stride right now."
            } else if wordsToday >= 4_000 {
                return " A packed, high-output day."
            } else if wordsToday >= 2_000 {
                return " Steady momentum across the day."
            } else if wordsToday >= 1_000 {
                return " Finding a clean rhythm."
            } else {
                let daypart = HomeDaypart.from(hour: hour)
                return daypart == .morning ? " A quiet start." : " Calm, unhurried pace."
            }
        }()
        return "\(wordText) today\(peakClause).\(cadenceNote)"
    }

    static func buildBrief(
        aesthetic: HomeCoverAesthetic,
        wordsToday: Int,
        lastHourWords: Int,
        hour: Int,
        peakHour: Int?
    ) -> CoverArtBrief {
        let daypart = HomeDaypart.from(hour: hour)
        let tier = HomeDensityTier.from(wordsToday: wordsToday)
        let pace = HomePaceLevel.from(lastHourWords: lastHourWords)
        return CoverArtBrief(
            change: .repaint,
            subject: aesthetic.subjectClause(for: tier, pace: pace),
            light: daypart.lightClause,
            palette: daypart.paletteNames,
            texture: "Tactile 35mm macro",
            line: captionLine(wordsToday: wordsToday, peakHour: peakHour, lastHourWords: lastHourWords, hour: hour),
            motifKey: aesthetic.rawValue,
            dominantHue: daypart.dominantHueDegrees
        )
    }

    private static func hourLabel(_ hour: Int) -> String {
        let h = ((hour % 24) + 24) % 24
        if h == 0 { return "midnight" }
        if h == 12 { return "noon" }
        return h < 12 ? "\(h) AM" : "\(h - 12) PM"
    }

    // MARK: - Manifest Recording & Disk Cache (Shared Read-Only by History Day Chapters)

    static func recordVersion(
        version: Int,
        fileName: String,
        aesthetic: HomeCoverAesthetic,
        wordsToday: Int,
        hour: Int,
        reason: String,
        captionLine: String,
        automatic: Bool,
        now: Date,
        in manifest: inout HomeDayCoverManifest
    ) {
        let daypart = HomeDaypart.from(hour: hour)
        let entry = HomeDayCoverVersion(
            version: version,
            fileName: fileName,
            aesthetic: aesthetic,
            wordsThen: wordsToday,
            daypart: daypart,
            reason: reason,
            captionLine: captionLine,
            updatedAt: now
        )
        manifest.aesthetic = aesthetic
        manifest.versions.append(entry)
        manifest.activeVersion = version
        manifest.lastWordCount = max(manifest.lastWordCount, wordsToday)
        let crossed = wordMilestones.last { wordsToday >= $0 } ?? manifest.lastMilestoneReached
        manifest.lastMilestoneReached = max(manifest.lastMilestoneReached, crossed)
        manifest.lastDaypart = daypart
        manifest.lastRunAt = now
        if automatic {
            manifest.automaticRendersToday += 1
        }
    }

    static func manifestURL(
        dayKey: String,
        versionTag: String = LocalImageGenerator.landscapeCoverCacheVersion,
        directory: URL = LocalImageGenerator.homeCoversDirectory
    ) -> URL {
        directory.appendingPathComponent("home-\(dayKey)-\(versionTag)-manifest.json")
    }

    static func versionImageURL(
        dayKey: String,
        version: Int,
        versionTag: String = LocalImageGenerator.landscapeCoverCacheVersion,
        directory: URL = LocalImageGenerator.homeCoversDirectory
    ) -> URL {
        directory.appendingPathComponent("home-\(dayKey)-\(versionTag)-v\(version).png")
    }

    /// Loads `v3` (`768×384` landscape) manifest first, falling back cleanly to `v2` so existing covers stay instant.
    static func loadManifest(dayKey: String, directory: URL = LocalImageGenerator.homeCoversDirectory) -> HomeDayCoverManifest? {
        let v3URL = manifestURL(dayKey: dayKey, versionTag: LocalImageGenerator.landscapeCoverCacheVersion, directory: directory)
        if let data = try? Data(contentsOf: v3URL),
           let decoded = try? JSONDecoder().decode(HomeDayCoverManifest.self, from: data)
        {
            return decoded
        }
        let v2URL = manifestURL(dayKey: dayKey, versionTag: LocalImageGenerator.coverCacheVersion, directory: directory)
        guard let data = try? Data(contentsOf: v2URL) else { return nil }
        return try? JSONDecoder().decode(HomeDayCoverManifest.self, from: data)
    }

    static func saveManifest(_ manifest: HomeDayCoverManifest, directory: URL = LocalImageGenerator.homeCoversDirectory) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = manifestURL(dayKey: manifest.dayKey, versionTag: LocalImageGenerator.landscapeCoverCacheVersion, directory: directory)
        if let data = try? JSONEncoder().encode(manifest) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Read-only lookup for Home & History day chapters: checks `v3` landscape first, then `v2` instant fallback.
    /// Zero GPU work, ever.
    static func cachedCover(
        forDayKey dayKey: String,
        directory: URL = LocalImageGenerator.homeCoversDirectory
    ) -> (url: URL, manifest: HomeDayCoverManifest, entry: HomeDayCoverVersion)? {
        for tag in [LocalImageGenerator.landscapeCoverCacheVersion, LocalImageGenerator.coverCacheVersion] {
            let mURL = manifestURL(dayKey: dayKey, versionTag: tag, directory: directory)
            guard let data = try? Data(contentsOf: mURL),
                  let manifest = try? JSONDecoder().decode(HomeDayCoverManifest.self, from: data),
                  let entry = manifest.currentEntry
            else { continue }
            let url = directory.appendingPathComponent(entry.fileName)
            if FileManager.default.fileExists(atPath: url.path) {
                return (url, manifest, entry)
            }
        }
        return nil
    }
}
