import Foundation

// MARK: - Mood & Vibe Analytics (Dictations + Meetings)

/// Aggregates SenseVoice mood tags from both the user's dictations (across every ASR model)
/// and their finalized meetings to build personal chill stats, a 14-day mood graph,
/// "You vs. everyone you talk to" comparisons, and a meeting speaker vibe leaderboard.
enum VibeAnalytics {
    struct MoodDistribution: Equatable, Sendable {
        var counts: [MeetingEmotion: Int] = [:]

        var total: Int { counts.values.reduce(0, +) }

        func count(for mood: MeetingEmotion) -> Int { counts[mood] ?? 0 }

        func fraction(for mood: MeetingEmotion) -> Double {
            guard total > 0 else { return 0 }
            return Double(count(for: mood)) / Double(total)
        }

        /// Weighted calmness/chill score (0–100):
        /// Calm = 1.0, Upbeat = 0.85, Reflective = 0.65, Excited = 0.55, Heated = 0.0.
        var chillScore: Int {
            guard total > 0 else { return 0 }
            let weighted =
                Double(count(for: .neutral)) * 1.0
                + Double(count(for: .happy)) * 0.85
                + Double(count(for: .sad)) * 0.65
                + Double(count(for: .surprised)) * 0.55
                + Double(count(for: .angry)) * 0.0
            return Int(((weighted / Double(total)) * 100.0).rounded())
        }

        var upbeatEnergyScore: Int {
            guard total > 0 else { return 0 }
            let n = count(for: .happy) + count(for: .surprised)
            return Int(((Double(n) / Double(total)) * 100.0).rounded())
        }

        var intensityScore: Int {
            guard total > 0 else { return 0 }
            let weighted =
                Double(count(for: .angry)) * 1.0
                + Double(count(for: .surprised)) * 0.45
                + Double(count(for: .sad)) * 0.35
            return Int(((weighted / Double(total)) * 100.0).rounded())
        }

        var dominantMood: MeetingEmotion {
            let order: [MeetingEmotion] = [.neutral, .happy, .surprised, .sad, .angry]
            return order.max { a, b in
                let ca = count(for: a)
                let cb = count(for: b)
                return ca == cb ? false : ca < cb
            } ?? .neutral
        }

        mutating func add(_ mood: MeetingEmotion) {
            counts[mood, default: 0] += 1
        }
    }

    struct SpeakerVibe: Identifiable, Equatable, Sendable {
        let id: String
        let displayName: String
        let isYou: Bool
        let meetingCount: Int
        let turnCount: Int
        let dictationCount: Int
        let distribution: MoodDistribution

        var totalSamples: Int { distribution.total }
        var chillScore: Int { distribution.chillScore }
        var upbeatPercent: Int { distribution.upbeatEnergyScore }
        var heatedPercent: Int { Int((distribution.fraction(for: .angry) * 100).rounded()) }
        var reflectivePercent: Int { Int((distribution.fraction(for: .sad) * 100).rounded()) }
        var dominantMood: MeetingEmotion { distribution.dominantMood }
    }

    struct Award: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let symbol: String
        let winnerName: String
        let isYou: Bool
        let metricLabel: String
        let subtitle: String
        let mood: MeetingEmotion
    }

    struct DailyPoint: Identifiable, Equatable, Sendable {
        let id: String // yyyy-MM-dd
        let date: Date
        let shortLabel: String
        let distribution: MoodDistribution

        var total: Int { distribution.total }
        var chillScore: Int { distribution.chillScore }
    }

    struct Report: Equatable, Sendable {
        let yourOverall: MoodDistribution
        let yourDictations: MoodDistribution
        let yourMeetings: MoodDistribution
        let modelsObserved: [String]
        let speakers: [SpeakerVibe]
        let awards: [Award]
        let timeline: [DailyPoint]
        let taggedMeetingCount: Int
        let untaggedMeetingCount: Int

        var totalYourSamples: Int { yourOverall.total }
        var yourChillScore: Int { yourOverall.chillScore }

        var archetype: (title: String, tagline: String) {
            guard yourOverall.total > 0 else {
                return ("No vibes yet", "Dictate or scan your meetings to unlock your mood profile.")
            }
            let chill = yourOverall.chillScore
            let upbeat = yourOverall.fraction(for: .happy) + yourOverall.fraction(for: .surprised)
            let heated = yourOverall.fraction(for: .angry)
            let reflective = yourOverall.fraction(for: .sad)
            if heated >= 0.28 {
                return ("Passionate Driver", "Direct, fired-up energy when pushing things across the line.")
            }
            if upbeat >= 0.38 {
                return ("Upbeat Builder", "Warm, high-momentum energy across your takes and calls.")
            }
            if reflective >= 0.28 {
                return ("Deep Thinker", "Measured, thoughtful cadence—you weigh ideas out loud.")
            }
            if chill >= 88 {
                return ("Zen Operator", "Ice-cold composure. Almost nothing rattles your cadence.")
            }
            if chill >= 74 {
                return ("Steady & Chill", "Grounded, calm delivery with bursts of energy when it counts.")
            }
            return ("Dynamic Communicator", "Balanced mix of calm focus and expressive moments.")
        }

        /// Comparison of your chill score against other recurring speakers you meet with.
        var chillComparison: (headline: String, detail: String)? {
            guard yourOverall.total > 0 else { return nil }
            let others = speakers.filter { !$0.isYou && $0.totalSamples >= 2 }
            guard !others.isEmpty else { return nil }
            let myChill = yourOverall.chillScore
            let calmerThan = others.filter { myChill > $0.chillScore }.count
            let avgOthers = Int((Double(others.map(\.chillScore).reduce(0, +)) / Double(others.count)).rounded())
            let diff = myChill - avgOthers
            let headline: String
            if calmerThan == others.count {
                headline = "Chillest voice in your circle"
            } else if calmerThan > 0 {
                headline = "Calmer than \(calmerThan) of \(others.count) people you talk to"
            } else if myChill == avgOthers {
                headline = "Right on par with your meeting crowd"
            } else {
                headline = "More animated than most of your calls"
            }
            let deltaText = diff == 0
                ? "same chill score as the \(avgOthers)% group average"
                : (diff > 0 ? "+\(diff) pts calmer than the \(avgOthers)% group average" : "\(diff) pts vs. the \(avgOthers)% group average")
            return (headline, "You're \(myChill)% chill (\(deltaText)).")
        }

        /// Plain-text shareable summary for clipboard/social posts.
        var shareText: String {
            var lines: [String] = []
            lines.append("My Yap Vibe Check — \(archetype.title) (\(yourChillScore)% chill)")
            if let comp = chillComparison {
                lines.append("• \(comp.headline) (\(comp.detail))")
            }
            if yourDictations.total > 0 && yourMeetings.total > 0 {
                lines.append("• Solo dictations: \(yourDictations.chillScore)% chill (\(yourDictations.total) takes) · Meetings: \(yourMeetings.chillScore)% chill (\(yourMeetings.total) turns)")
            }
            if let chillest = awards.first(where: { $0.id == "chillest" }) {
                lines.append("• Chillest in meetings: \(chillest.winnerName) (\(chillest.metricLabel))")
            }
            if let serious = awards.first(where: { $0.id == "serious" }) {
                lines.append("• Most intense: \(serious.winnerName) (\(serious.metricLabel))")
            }
            lines.append("100% local on-device via Yap (yap.raj.how)")
            return lines.joined(separator: "\n")
        }
    }

    /// Computes a full `Report` from dictation history entries and finalized meeting documents.
    /// Pass `youAliases` (lowercased names of Voice ID profiles marked `isSelf == true`) so meetings
    /// where the user's voice was labeled by their own name (e.g. "Raj") merge into "You".
    static func buildReport(
        history: [HistoryEntry],
        meetings: [MeetingTranscriptDocument],
        youAliases: Set<String> = [],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Report {
        let normalizedYouAliases = Set(
            youAliases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        var yourOverall = MoodDistribution()
        var yourDictations = MoodDistribution()
        var yourMeetings = MoodDistribution()
        var modelSet: Set<String> = []

        // Daily 14-day buckets (oldest -> newest)
        let dayFmt = DateFormatter()
        dayFmt.locale = Locale(identifier: "en_US_POSIX")
        dayFmt.timeZone = calendar.timeZone
        dayFmt.dateFormat = "yyyy-MM-dd"

        let shortFmt = DateFormatter()
        shortFmt.locale = Locale(identifier: "en_US_POSIX")
        shortFmt.timeZone = calendar.timeZone
        shortFmt.dateFormat = "MMM d"

        let startOfToday = calendar.startOfDay(for: now)
        var dayKeys: [String] = []
        var dayDates: [String: Date] = [:]
        var dailyMap: [String: MoodDistribution] = [:]
        for offset in stride(from: -13, through: 0, by: 1) {
            if let d = calendar.date(byAdding: .day, value: offset, to: startOfToday) {
                let key = dayFmt.string(from: d)
                dayKeys.append(key)
                dayDates[key] = d
                dailyMap[key] = MoodDistribution()
            }
        }

        // 1) Dictations across all ASR models (exclude takes Voice ID flagged as someone else)
        for entry in history {
            guard entry.isByMe, let mood = entry.parsedEmotion else { continue }
            yourOverall.add(mood)
            yourDictations.add(mood)
            if let m = entry.model, !m.isEmpty { modelSet.insert(m) }
            if let d = entry.date {
                let key = dayFmt.string(from: d)
                if dailyMap[key] != nil {
                    dailyMap[key]?.add(mood)
                }
            }
        }

        // 2) Meetings — aggregate per canonical speaker name
        struct SpeakerAccum {
            var displayName: String
            var isYou: Bool
            var meetingIDs: Set<String> = []
            var turnCount: Int = 0
            var dist = MoodDistribution()
        }

        var accum: [String: SpeakerAccum] = [:]
        var taggedMeetingCount = 0
        var untaggedMeetingCount = 0
        let iso = ISO8601DateFormatter()

        for doc in meetings {
            let taggedSegments = doc.segments.filter { !$0.isProvisional && $0.parsedEmotion != nil }
            if taggedSegments.isEmpty {
                let hasScannableTurn = doc.segments.contains { !$0.isProvisional && ($0.end - $0.start) >= 0.8 }
                if hasScannableTurn { untaggedMeetingCount += 1 }
                continue
            }
            taggedMeetingCount += 1
            let meetingDate = iso.date(from: doc.createdAt)
            let dayKey = meetingDate.map { dayFmt.string(from: $0) }

            let youSpeakerIDs = Set(doc.speakers.filter(\.isYou).map(\.id))

            for seg in taggedSegments {
                guard let mood = seg.parsedEmotion else { continue }
                let rawResolved = doc.resolvedLabel(for: seg.speakerId).trimmingCharacters(in: .whitespacesAndNewlines)
                let matchesSelfProfile = !normalizedYouAliases.isEmpty && normalizedYouAliases.contains(rawResolved.lowercased())
                let isYou = seg.speakerId == "YOU" || seg.channel == .mic || youSpeakerIDs.contains(seg.speakerId) || matchesSelfProfile
                let resolved = isYou ? "You" : rawResolved
                let cleanName = resolved.isEmpty ? "Speaker" : resolved
                let key = isYou ? "__you__" : cleanName.lowercased()

                if isYou {
                    yourOverall.add(mood)
                    yourMeetings.add(mood)
                    if let dayKey, dailyMap[dayKey] != nil {
                        dailyMap[dayKey]?.add(mood)
                    }
                } else if isUnlabeledSpeakerName(resolved) {
                    continue
                }

                var entry = accum[key] ?? SpeakerAccum(displayName: cleanName, isYou: isYou)
                if !isYou, let first = cleanName.first, first.isUppercase,
                   let existingFirst = entry.displayName.first, !existingFirst.isUppercase
                {
                    entry.displayName = cleanName
                }
                entry.meetingIDs.insert(doc.id)
                entry.turnCount += 1
                entry.dist.add(mood)
                accum[key] = entry
            }
        }

        // Include "You" in the speaker leaderboard with combined dictation + meeting samples.
        if yourOverall.total > 0 {
            let youMeetings = accum["__you__"]
            let youRow = SpeakerVibe(
                id: "__you__",
                displayName: "You",
                isYou: true,
                meetingCount: youMeetings?.meetingIDs.count ?? 0,
                turnCount: youMeetings?.turnCount ?? 0,
                dictationCount: yourDictations.total,
                distribution: yourOverall
            )
            accum.removeValue(forKey: "__you__")

            var rows: [SpeakerVibe] = [youRow]
            for (k, v) in accum where v.dist.total > 0 {
                rows.append(
                    SpeakerVibe(
                        id: k,
                        displayName: v.displayName,
                        isYou: false,
                        meetingCount: v.meetingIDs.count,
                        turnCount: v.turnCount,
                        dictationCount: 0,
                        distribution: v.dist
                    )
                )
            }
            rows.sort { a, b in
                if a.chillScore != b.chillScore { return a.chillScore > b.chillScore }
                if a.totalSamples != b.totalSamples { return a.totalSamples > b.totalSamples }
                return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
            }

            let awards = computeAwards(from: rows)
            let timeline = dayKeys.compactMap { key -> DailyPoint? in
                guard let d = dayDates[key], let dist = dailyMap[key] else { return nil }
                return DailyPoint(id: key, date: d, shortLabel: shortFmt.string(from: d), distribution: dist)
            }

            return Report(
                yourOverall: yourOverall,
                yourDictations: yourDictations,
                yourMeetings: yourMeetings,
                modelsObserved: modelSet.sorted(),
                speakers: rows,
                awards: awards,
                timeline: timeline,
                taggedMeetingCount: taggedMeetingCount,
                untaggedMeetingCount: untaggedMeetingCount
            )
        } else {
            var rows: [SpeakerVibe] = []
            for (k, v) in accum where v.dist.total > 0 {
                rows.append(
                    SpeakerVibe(
                        id: k,
                        displayName: v.displayName,
                        isYou: false,
                        meetingCount: v.meetingIDs.count,
                        turnCount: v.turnCount,
                        dictationCount: 0,
                        distribution: v.dist
                    )
                )
            }
            rows.sort { a, b in
                if a.chillScore != b.chillScore { return a.chillScore > b.chillScore }
                return a.totalSamples > b.totalSamples
            }
            let awards = computeAwards(from: rows)
            let timeline = dayKeys.compactMap { key -> DailyPoint? in
                guard let d = dayDates[key], let dist = dailyMap[key] else { return nil }
                return DailyPoint(id: key, date: d, shortLabel: shortFmt.string(from: d), distribution: dist)
            }
            return Report(
                yourOverall: yourOverall,
                yourDictations: yourDictations,
                yourMeetings: yourMeetings,
                modelsObserved: modelSet.sorted(),
                speakers: rows,
                awards: awards,
                timeline: timeline,
                taggedMeetingCount: taggedMeetingCount,
                untaggedMeetingCount: untaggedMeetingCount
            )
        }
    }

    private static func computeAwards(from rows: [SpeakerVibe]) -> [Award] {
        let eligible = rows.filter { $0.totalSamples >= 2 }
        guard !eligible.isEmpty else { return [] }
        var out: [Award] = []

        if let chillest = eligible.max(by: { a, b in
            a.chillScore == b.chillScore ? a.totalSamples < b.totalSamples : a.chillScore < b.chillScore
        }) {
            out.append(Award(
                id: "chillest",
                title: "Chillest",
                symbol: "leaf.fill",
                winnerName: chillest.displayName,
                isYou: chillest.isYou,
                metricLabel: "\(chillest.chillScore)% chill",
                subtitle: "Calmest voice across \(chillest.totalSamples) tagged moments",
                mood: .neutral
            ))
        }

        if let upbeat = eligible.max(by: { a, b in
            a.upbeatPercent == b.upbeatPercent ? a.totalSamples < b.totalSamples : a.upbeatPercent < b.upbeatPercent
        }), upbeat.upbeatPercent > 0 {
            out.append(Award(
                id: "upbeat",
                title: "Most Upbeat",
                symbol: "sun.max.fill",
                winnerName: upbeat.displayName,
                isYou: upbeat.isYou,
                metricLabel: "\(upbeat.upbeatPercent)% upbeat",
                subtitle: "Brings the highest upbeat & excited energy",
                mood: .happy
            ))
        }

        if let serious = eligible.max(by: { a, b in
            let ia = a.distribution.intensityScore
            let ib = b.distribution.intensityScore
            return ia == ib ? a.chillScore > b.chillScore : ia < ib
        }), serious.distribution.intensityScore > 0 {
            out.append(Award(
                id: "serious",
                title: "Most Intense",
                symbol: "flame.fill",
                winnerName: serious.displayName,
                isYou: serious.isYou,
                metricLabel: serious.heatedPercent > 0 ? "\(serious.heatedPercent)% heated" : "\(100 - serious.chillScore)% intense",
                subtitle: "Most serious & high-stakes delivery",
                mood: .angry
            ))
        }

        if let reflective = eligible.max(by: { a, b in
            a.reflectivePercent == b.reflectivePercent ? a.totalSamples < b.totalSamples : a.reflectivePercent < b.reflectivePercent
        }), reflective.reflectivePercent > 0 {
            out.append(Award(
                id: "reflective",
                title: "Most Reflective",
                symbol: "moon.stars.fill",
                winnerName: reflective.displayName,
                isYou: reflective.isYou,
                metricLabel: "\(reflective.reflectivePercent)% reflective",
                subtitle: "Most thoughtful, measured pacing",
                mood: .sad
            ))
        }

        return out
    }

    /// Returns true for generic diarization placeholders ("Speaker 1", "SPEAKER_00", "S2", "Unknown", etc.)
    /// so only explicitly labeled/named people appear in Vibes comparisons, superlatives, and leaderboards.
    static func isUnlabeledSpeakerName(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty { return true }
        let genericExact: Set<String> = [
            "speaker", "unknown", "unidentified", "remote", "system", "other", "guest", "participant",
        ]
        if genericExact.contains(trimmed) { return true }
        let pattern = #"^(?:(?:speaker|spk|participant|guest|remote|unknown)[\s_\-#]*[a-z0-9]+|s\d+)$"#
        return trimmed.range(of: pattern, options: .regularExpression) != nil
    }
}
