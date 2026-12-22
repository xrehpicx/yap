import Foundation

// MARK: - Mood & Vibe Analytics (Dictations + Meetings)

/// Aggregates SenseVoice mood tags from both the user's dictations (across every ASR model)
/// and their finalized meetings to build personal chill stats, a 14-day mood graph,
/// "You vs. everyone you talk to" comparisons, and a meeting speaker vibe leaderboard.
enum VibeAnalytics {
    /// Solo dictation carries a strong calm baseline (people speak flatter to a text cursor than
    /// in live conversation). Calm dictations are weighted at 0.20× while expressive dictations
    /// keep full 1.0× weight so genuine vocal energy isn't drowned out by routine calm takes.
    static let dictationCalmWeight: Double = 0.20
    /// When you also have meeting turns, solo dictations contribute at most this multiple of your
    /// meeting turn weight (with a floor of 5.0 while meetings are sparse) so high dictation volume
    /// never overwhelms live human conversations.
    static let maxDictationToMeetingWeightRatio: Double = 0.5
    /// Minimum SenseVoice neutral confidence to count as Calm; ignores legacy low-confidence
    /// neutral fallthrough tags (`emotionScore < 0.35`) written before tagger calibration.
    static let minNeutralConfidence: Double = 0.35

    struct MoodDistribution: Equatable, Sendable {
        var counts: [MeetingEmotion: Int] = [:]
        /// Statistical weights per mood; when empty, falls back to exact raw `counts`.
        var weights: [MeetingEmotion: Double] = [:]

        var total: Int { counts.values.reduce(0, +) }
        var effectiveTotal: Double {
            weights.isEmpty ? Double(total) : weights.values.reduce(0, +)
        }

        func count(for mood: MeetingEmotion) -> Int { counts[mood] ?? 0 }

        func effectiveWeight(for mood: MeetingEmotion) -> Double {
            weights.isEmpty ? Double(count(for: mood)) : (weights[mood] ?? 0)
        }

        func fraction(for mood: MeetingEmotion) -> Double {
            let denom = effectiveTotal
            guard denom > 0 else { return 0 }
            return effectiveWeight(for: mood) / denom
        }

        /// Weighted calmness/chill score (0–100):
        /// Calm = 1.00, Upbeat = 0.72, Reflective = 0.65, Excited = 0.45, Heated = 0.00.
        var chillScore: Int {
            let denom = effectiveTotal
            guard denom > 0 else { return 0 }
            let weighted =
                effectiveWeight(for: .neutral) * 1.0
                + effectiveWeight(for: .happy) * 0.72
                + effectiveWeight(for: .sad) * 0.65
                + effectiveWeight(for: .surprised) * 0.45
                + effectiveWeight(for: .angry) * 0.0
            return Int(((weighted / denom) * 100.0).rounded())
        }

        var upbeatEnergyScore: Int {
            let denom = effectiveTotal
            guard denom > 0 else { return 0 }
            let n = effectiveWeight(for: .happy) + effectiveWeight(for: .surprised)
            return Int(((n / denom) * 100.0).rounded())
        }

        var intensityScore: Int {
            let denom = effectiveTotal
            guard denom > 0 else { return 0 }
            let weighted =
                effectiveWeight(for: .angry) * 1.0
                + effectiveWeight(for: .surprised) * 0.45
                + effectiveWeight(for: .sad) * 0.35
            return Int(((weighted / denom) * 100.0).rounded())
        }

        var dominantMood: MeetingEmotion {
            let order: [MeetingEmotion] = [.neutral, .happy, .surprised, .sad, .angry]
            return order.max { a, b in
                let wa = effectiveWeight(for: a)
                let wb = effectiveWeight(for: b)
                return wa == wb ? false : wa < wb
            } ?? .neutral
        }

        mutating func add(_ mood: MeetingEmotion, weight: Double = 1.0) {
            let w = max(0, weight)
            let useWeights = !weights.isEmpty || w != 1.0
            if useWeights && weights.isEmpty {
                for (k, v) in counts { weights[k] = Double(v) }
            }
            counts[mood, default: 0] += 1
            if useWeights {
                weights[mood, default: 0] += w
            }
        }

        /// Merges raw moment counts and scaled statistical weights from `other`.
        mutating func merge(_ other: MoodDistribution, weightScale: Double = 1.0) {
            let scale = max(0, weightScale)
            let needsWeights = !weights.isEmpty || !other.weights.isEmpty || scale != 1.0
            if needsWeights && weights.isEmpty {
                for (k, v) in counts { weights[k] = Double(v) }
            }
            for (k, v) in other.counts {
                counts[k, default: 0] += v
            }
            if needsWeights {
                for mood in MeetingEmotion.allCases {
                    let w = other.effectiveWeight(for: mood) * scale
                    if w > 0 { weights[mood, default: 0] += w }
                }
            }
        }
    }

    /// A display policy, not a significance test. One long call cannot establish a recurring pattern.
    /// The cap affects eligibility only. Descriptive scores always use all valid observations.
    static let minimumRankTurns = 20
    static let maxRankTurnsPerCall = 15
    static var rankingRule: String {
        "Ranking needs \(minimumRankTurns) mood-tagged turns, counting up to \(maxRankTurnsPerCall) per call."
    }

    struct SpeakerVibe: Identifiable, Equatable, Sendable {
        let id: String
        let displayName: String
        let isYou: Bool
        let meetingCount: Int
        let turnCount: Int
        let dictationCount: Int
        let distribution: MoodDistribution
        var wordsPerMinute: Int? = nil
        var speakingSeconds = 0.0
        var talkSharePercent: Int?
        var airtimeCallCount = 0
        var equalSharePercent: Int?
        var eligibleForRanking = false
        var rank: Int?

        var totalSamples: Int { distribution.total }
        var chillScore: Int { distribution.chillScore }
        var upbeatPercent: Int { distribution.upbeatEnergyScore }
        var heatedPercent: Int { Int((distribution.fraction(for: .angry) * 100).rounded()) }
        var reflectivePercent: Int { Int((distribution.fraction(for: .sad) * 100).rounded()) }
        var dominantMood: MeetingEmotion { distribution.dominantMood }
    }

    /// One meeting in which a circle speaker had tagged turns (raw, unadjusted meeting audio).
    struct SpeakerCallSummary: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let date: Date?
        let turnCount: Int
        let distribution: MoodDistribution

        var chillScore: Int { distribution.chillScore }
        var dominantMood: MeetingEmotion { distribution.dominantMood }
    }

    /// Full Voice Vibe & Voice DNA profile for a single person from your circle,
    /// built exclusively from their meeting audio without dictation-bias adjustment.
    struct SpeakerProfile: Identifiable, Equatable, Sendable {
        let id: String
        let displayName: String
        let meetingCount: Int
        /// Total finalized spoken turns across shared calls (matches Voice DNA pace & questions).
        let turnCount: Int
        /// Strictly raw, unadjusted meeting-audio mood counts (`weights` is always empty).
        let distribution: MoodDistribution
        let voiceDNA: VoiceDNA
        let timeline: [DailyPoint]
        let meetings: [SpeakerCallSummary]
        let eligibleForRanking: Bool
        /// Only compare when both speakers have enough tagged meeting speech.
        let yourMeetingChillScore: Int?

        var moodTurnCount: Int { distribution.total }
        var chillScore: Int { distribution.chillScore }
        var upbeatPercent: Int { distribution.upbeatEnergyScore }
        var heatedPercent: Int { Int((distribution.fraction(for: .angry) * 100).rounded()) }
        var reflectivePercent: Int { Int((distribution.fraction(for: .sad) * 100).rounded()) }
        var dominantMood: MeetingEmotion { distribution.dominantMood }

        var archetype: (title: String, tagline: String) {
            guard distribution.total > 0 else {
                return ("No vibes yet", "Tag a meeting with \(displayName) to build their voice profile.")
            }
            return VibeAnalytics.archetype(for: distribution, dna: voiceDNA)
        }

        /// Comparison of this speaker against your meeting voice.
        var comparisonToYou: (delta: Int, summary: String)? {
            guard let yours = yourMeetingChillScore else { return nil }
            let diff = chillScore - yours
            if diff == 0 {
                return (0, "Same composure as you in meetings (\(yours)%).")
            } else if diff > 0 {
                return (diff, "+\(diff) pts calmer than you in meetings (\(yours)%).")
            } else {
                return (diff, "\(abs(diff)) pts more animated than you in meetings (\(yours)%).")
            }
        }

        /// Converts this person's unadjusted meeting-audio profile into a `Report` for sharing
        /// (`VibeExportSnapshot`) and on-device LLM persona generation (`VibePersonaGenerator`).
        func asReport(persona: VibePersona? = nil) -> Report {
            Report(
                yourOverall: distribution,
                yourDictations: MoodDistribution(),
                yourMeetings: distribution,
                modelsObserved: [],
                speakers: [],
                awards: [],
                timeline: timeline,
                taggedMeetingCount: meetingCount,
                untaggedMeetingCount: 0,
                voiceDNA: voiceDNA,
                persona: persona,
                subjectName: displayName,
                subjectIsEarlySample: !eligibleForRanking,
                subjectVsYouDelta: yourMeetingChillScore.map { chillScore - $0 }
            )
        }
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

        var circleChillScore: Int { yourMeetings.chillScore }

        /// One vote per eligible speaker. Never substitute solo dictations for meeting speech.
        var comparisonPeers: [SpeakerVibe] {
            guard speakers.contains(where: { $0.isYou && $0.eligibleForRanking }) else { return [] }
            return speakers.filter { !$0.isYou && $0.eligibleForRanking }
        }

        var circleAverage: Int? {
            let peers = comparisonPeers
            guard !peers.isEmpty else { return nil }
            return Int((Double(peers.map(\.chillScore).reduce(0, +)) / Double(peers.count)).rounded())
        }

        /// Your local speech fingerprint (pace, turn length, talk share, questions, peak hour, phrases).
        var voiceDNA: VoiceDNA = .empty
        /// Cached on-device LLM persona; when set it replaces the deterministic archetype on screen.
        var persona: VibePersona? = nil
        /// Non-nil when this report represents a single circle speaker built purely from meeting audio.
        var subjectName: String? = nil
        var subjectIsEarlySample = false
        /// For a person profile (`subjectName != nil`), their chill score minus your meeting chill score.
        var subjectVsYouDelta: Int? = nil
        /// Full unadjusted meeting-audio profiles keyed by `SpeakerVibe.id` for every named circle speaker.
        var speakerProfiles: [String: SpeakerProfile] = [:]
        var trends = Trends()
        /// How long your dictations take from start to send. Filled in by whoever loads the report.
        var sendLatency = DictationSendLatencySummary()

        var isPersonProfile: Bool { subjectName != nil }

        func speakerProfile(for id: String) -> SpeakerProfile? {
            speakerProfiles[id]
        }

        /// The persona when one is cached, otherwise the deterministic Voice DNA archetype.
        var displayArchetype: (title: String, tagline: String) {
            if let persona { return (persona.title, persona.tagline) }
            return archetype
        }

        func applying(persona: VibePersona?) -> Report {
            var copy = self
            copy.persona = persona
            return copy
        }

        /// Deterministic Voice DNA archetype (Mood × pace × turn style × talk share × questions × peak hour),
        /// used until an on-device LLM persona is cached.
        var archetype: (title: String, tagline: String) {
            guard yourOverall.total > 0 else {
                return ("No vibes yet", "Dictate or scan your meetings to unlock your mood profile.")
            }
            return VibeAnalytics.archetype(for: yourOverall, dna: voiceDNA)
        }

        var chillComparison: (headline: String, detail: String)? {
            guard let avgOthers = circleAverage else { return nil }
            let others = comparisonPeers
            let myChill = circleChillScore
            let calmerThan = others.filter { myChill > $0.chillScore }.count
            let diff = myChill - avgOthers
            let headline: String
            if calmerThan == others.count {
                headline = "Chillest voice in your circle"
            } else if calmerThan > 0 {
                headline = "Calmer than \(calmerThan) of \(others.count) ranked speakers"
            } else if myChill == avgOthers {
                headline = "Level with your circle’s average"
            } else {
                headline = "Below your circle’s average chill score"
            }
            let deltaText = diff == 0
                ? "same chill score as the \(avgOthers)% group average"
                : (diff > 0 ? "+\(diff) pts calmer than the \(avgOthers)% group average" : "\(diff) pts vs. the \(avgOthers)% group average")
            return (headline, "In meetings, you're \(myChill)% chill (\(deltaText)).")
        }

        /// Plain-text shareable summary for clipboard/social posts.
        var shareText: String {
            var lines: [String] = []
            lines.append("My Yap Vibe Check — \(displayArchetype.title) (\(yourChillScore)% chill)")
            let dnaLine = voiceDNA.stripItems(compact: false).joined(separator: " · ")
            if !dnaLine.isEmpty { lines.append("• Voice DNA: \(dnaLine)") }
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
        var dna = VoiceDNABuilder(calendar: calendar)
        var trends = Trends()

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

        // 1) Dictations across all ASR models (exclude takes Voice ID flagged as someone else).
        //    Voice DNA reads every take of yours, tagged with a mood or not.
        //    Calm solo dictations are discounted (dictationCalmWeight) to account for the baseline
        //    bias of speaking calmly to a text cursor.
        for (index, entry) in history.enumerated() {
            guard entry.isByMe else { continue }
            let dictSession = entry.date.map { "dict:\(dayFmt.string(from: $0))" } ?? "dict:unknown"
            dna.addTurn(text: entry.text, seconds: entry.audioSeconds, at: entry.date, sessionId: dictSession)
            let day = entry.date.map { calendar.startOfDay(for: $0) }
            let mood = entry.parsedEmotion.flatMap { value in
                value == .neutral && (entry.emotionScore ?? 1) < minNeutralConfidence ? nil : value
            }
            let weight = (mood == .neutral) ? dictationCalmWeight : 1.0
            if let date = entry.date, let day {
                var sample = Trends.Sample()
                sample.add(text: entry.text, count: VoiceDNABuilder.wordCount(entry.text), duration: entry.audioSeconds)
                if let mood { sample.moods.add(mood, weight: weight) }
                if sample.turns > 0 || mood != nil {
                    sample.records = 1
                    sample.toneEvidence = sample.moods.total
                    trends.days[.dictations, default: [:]][day, default: .init()].merge(sample)
                    trends.records.append(.init(id: "take-\(index)", date: date, title: "Dictation", ambient: false,
                                                voices: 1, samples: [.dictations: sample]))
                }
            }
            guard let mood else { continue }
            yourDictations.add(mood, weight: weight)
            if let m = entry.model, !m.isEmpty { modelSet.insert(m) }
            if let d = entry.date {
                let key = dayFmt.string(from: d)
                if dailyMap[key] != nil {
                    dailyMap[key]?.add(mood, weight: weight)
                }
            }
        }

        // 2) Meetings — aggregate per canonical speaker name
        struct SpeakerAccum {
            var displayName: String
            var tagsByCall: [String: Int] = [:]
            var eligibleForRanking: Bool {
                let evidence = tagsByCall.values.reduce(0) { $0 + min($1, VibeAnalytics.maxRankTurnsPerCall) }
                return evidence >= VibeAnalytics.minimumRankTurns
            }
            var dist = MoodDistribution()
        }

        var accum: [String: SpeakerAccum] = [:]
        var paceBySpeaker: [String: PaceAccumulator] = [:]
        var spokenTurnsBySpeaker: [String: Int] = [:]
        var spokenTurnsByCall: [String: [String: Int]] = [:]
        var dnaBySpeaker: [String: VoiceDNABuilder] = [:]
        var dailyBySpeaker: [String: [String: MoodDistribution]] = [:]
        var callsBySpeaker: [String: [String: (title: String, date: Date?, turns: Int, dist: MoodDistribution)]] = [:]
        var taggedMeetingCount = 0
        var untaggedMeetingCount = 0
        let iso = ISO8601DateFormatter()

        for doc in meetings {
            let finalSegments = doc.segments.filter { !$0.isProvisional && !$0.isPeerMuted }
            let meetingDate = iso.date(from: doc.createdAt)
            let day = meetingDate.map { calendar.startOfDay(for: $0) }
            var call: [String: Trends.Sample] = [:]
            let youSpeakerIDs = Set(doc.speakers.filter(\.isYou).map(\.id))

            func identity(_ seg: MeetingSegment) -> (key: String, name: String, isYou: Bool) {
                let rawResolved = doc.resolvedLabel(for: seg.speakerId).trimmingCharacters(in: .whitespacesAndNewlines)
                let matchesSelfProfile = !normalizedYouAliases.isEmpty && normalizedYouAliases.contains(rawResolved.lowercased())
                let isYou = seg.speakerId == "YOU"
                    || (doc.captureMode == .dualChannel && seg.channel == .mic)
                    || youSpeakerIDs.contains(seg.speakerId)
                    || matchesSelfProfile
                let resolved = isYou ? "You" : rawResolved
                let cleanName = resolved.isEmpty ? "Speaker" : resolved
                return (isYou ? "__you__" : cleanName.lowercased(), cleanName, isYou)
            }

            // Voice DNA + per-speaker pace + spoken turn counts read every finalized turn, mood-tagged or not.
            var intervalsBySpeaker: [String: [Range<Double>]] = [:]
            var namedSpeakersInMeeting: Set<String> = []
            for seg in finalSegments {
                let who = identity(seg)
                let duration = (seg.end - seg.start).isFinite ? max(0, seg.end - seg.start) : 0
                let wc = VoiceDNABuilder.wordCount(seg.text)
                if wc > 0, duration > 0 {
                    let key = isUnlabeledSpeakerName(who.name) ? "id:\(seg.speakerId)" : who.key
                    intervalsBySpeaker[key, default: []].append(seg.start..<seg.end)
                }
                if day != nil, wc > 0, who.isYou || !isUnlabeledSpeakerName(who.name) {
                    trends.names[who.key] = who.name
                    call[who.key, default: .init()].add(text: seg.text, count: wc, duration: duration)
                }
                paceBySpeaker[who.key, default: PaceAccumulator()].add(words: wc, seconds: duration)
                if wc > 0 {
                    spokenTurnsBySpeaker[who.key, default: 0] += 1
                    spokenTurnsByCall[who.key, default: [:]][doc.id, default: 0] += 1
                }
                if who.isYou {
                    dna.addTurn(
                        text: seg.text,
                        seconds: duration,
                        at: meetingDate.map { $0.addingTimeInterval(seg.start) },
                        includeInPace: false,
                        sessionId: "meet:\(doc.id)"
                    )
                } else if !isUnlabeledSpeakerName(who.name) {
                    namedSpeakersInMeeting.insert(who.key)
                    var spDNA = dnaBySpeaker[who.key] ?? VoiceDNABuilder(calendar: calendar)
                    spDNA.addTurn(
                        text: seg.text,
                        seconds: duration,
                        at: meetingDate.map { $0.addingTimeInterval(seg.start) },
                        includeInPace: false,
                        sessionId: "meet:\(doc.id)"
                    )
                    dnaBySpeaker[who.key] = spDNA
                }
            }
            // Transcript boundaries can overlap. Count each speaker's time once, even across aliases.
            let durationBySpeaker = intervalsBySpeaker.mapValues { spans in
                var end = -Double.infinity
                var seconds = 0.0
                for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                    seconds += max(0, span.upperBound - max(end, span.lowerBound))
                    end = max(end, span.upperBound)
                }
                return seconds
            }
            let cleanTitle = doc.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled meeting" : doc.title
            // Commit once, after mood filtering, including calls with no tags.
            defer {
                if let day, let meetingDate, !call.isEmpty {
                    let total = durationBySpeaker.values.reduce(0, +)
                    var samples: [Trends.Source: Trends.Sample] = [:]
                    for (id, var sample) in call {
                        sample.records = 1
                        sample.toneEvidence = min(sample.moods.total, maxRankTurnsPerCall)
                        sample.speakingSeconds = durationBySpeaker[id] ?? 0
                        if durationBySpeaker.count >= 2, total >= 15, let seconds = durationBySpeaker[id] {
                            sample.seconds = seconds
                            sample.totalSeconds = total
                            sample.equalSeconds = total / Double(durationBySpeaker.count)
                            sample.calls = 1
                        }
                        samples[.conversations(id)] = sample
                        trends.days[.conversations(id), default: [:]][day, default: .init()].merge(sample)
                    }
                    trends.records.append(.init(id: doc.id, date: meetingDate, title: cleanTitle, ambient: doc.isAmbient,
                                                voices: durationBySpeaker.count, samples: samples))
                }
            }
            dna.addMeeting(durationBySpeaker: durationBySpeaker, subjectKey: "__you__")
            for spKey in namedSpeakersInMeeting {
                dnaBySpeaker[spKey]?.addMeeting(durationBySpeaker: durationBySpeaker, subjectKey: spKey)
            }

            let taggedSegments = finalSegments.filter { $0.parsedEmotion != nil }
            let audioOffset = doc.audioStartOffsetSeconds ?? 0
            let needsMoodScan = (doc.moodScanVersion ?? 0) < MeetingTranscriptDocument.currentMoodScanVersion
            let untaggedScannableCount = finalSegments.filter {
                $0.parsedEmotion == nil && ($0.end - max($0.start, audioOffset)) >= 0.8
            }.count
            if taggedSegments.isEmpty {
                if needsMoodScan && untaggedScannableCount > 0 { untaggedMeetingCount += 1 }
                continue
            }
            taggedMeetingCount += 1
            if needsMoodScan && untaggedScannableCount >= 5 { untaggedMeetingCount += 1 }
            let dayKey = meetingDate.map { dayFmt.string(from: $0) }
            for seg in taggedSegments {
                guard let mood = seg.parsedEmotion else { continue }
                if mood == .neutral, let score = seg.emotionScore, Double(score) < minNeutralConfidence { continue }
                let who = identity(seg)

                if who.isYou {
                    yourMeetings.add(mood)
                    if let dayKey, dailyMap[dayKey] != nil {
                        dailyMap[dayKey]?.add(mood)
                    }
                } else if isUnlabeledSpeakerName(who.name) {
                    continue
                } else {
                    if let dayKey, dayDates[dayKey] != nil {
                        var spDaily = dailyBySpeaker[who.key] ?? [:]
                        var dayDist = spDaily[dayKey] ?? MoodDistribution()
                        dayDist.add(mood)
                        spDaily[dayKey] = dayDist
                        dailyBySpeaker[who.key] = spDaily
                    }
                    var spCalls = callsBySpeaker[who.key] ?? [:]
                    var callEntry = spCalls[doc.id] ?? (title: cleanTitle, date: meetingDate, turns: 0, dist: MoodDistribution())
                    callEntry.turns += 1
                    callEntry.dist.add(mood)
                    spCalls[doc.id] = callEntry
                    callsBySpeaker[who.key] = spCalls
                }

                if day != nil {
                    trends.names[who.key] = who.name
                    call[who.key, default: .init()].moods.add(mood)
                }
                var entry = accum[who.key] ?? SpeakerAccum(displayName: who.name)
                if !who.isYou, let first = who.name.first, first.isUppercase,
                   let existingFirst = entry.displayName.first, !existingFirst.isUppercase
                {
                    entry.displayName = who.name
                }
                entry.tagsByCall[doc.id, default: 0] += 1
                entry.dist.add(mood)
                accum[who.key] = entry
            }
        }

        trends.records.sort { $0.date > $1.date }

        // Blend dictations and meetings into `yourOverall` with dictation-volume capping so
        // hundreds of calm solo takes never overwhelm your live conversational voice.
        if yourMeetings.total == 0 {
            yourOverall = yourDictations
        } else if yourDictations.total == 0 {
            yourOverall = yourMeetings
        } else {
            yourOverall = yourMeetings
            let dictCap = max(5.0, Double(yourMeetings.total) * maxDictationToMeetingWeightRatio)
            let dictEff = yourDictations.effectiveTotal
            let dictScale = dictEff > dictCap ? (dictCap / dictEff) : 1.0
            yourOverall.merge(yourDictations, weightScale: dictScale)
        }

        // Your pace blends dictations with your meeting turns.
        if let youPace = paceBySpeaker["__you__"] { dna.mergeMeetingPace(youPace) }
        let voiceDNA = dna.build()

        var rows: [SpeakerVibe] = []
        let you = accum.removeValue(forKey: "__you__")
        let solo = accum.isEmpty
        if yourOverall.total > 0 {
            rows.append(SpeakerVibe(
                id: "__you__", displayName: "You", isYou: true,
                meetingCount: you?.tagsByCall.count ?? 0,
                turnCount: max(yourMeetings.total, spokenTurnsBySpeaker["__you__"] ?? 0),
                dictationCount: solo || yourMeetings.total == 0 ? yourDictations.total : 0,
                distribution: solo || yourMeetings.total == 0 ? yourOverall : yourMeetings,
                wordsPerMinute: solo ? voiceDNA.wordsPerMinute : paceBySpeaker["__you__"]?.wordsPerMinute,
                speakingSeconds: voiceDNA.speakingSeconds,
                talkSharePercent: voiceDNA.meetingTalkSharePercent,
                airtimeCallCount: voiceDNA.airtimeCallCount,
                equalSharePercent: voiceDNA.equalSharePercent,
                eligibleForRanking: you?.eligibleForRanking == true
            ))
        }
        var profiles: [String: SpeakerProfile] = [:]
        let yourMeetingBaseline = you?.eligibleForRanking == true ? yourMeetings.chillScore : nil
        for (k, v) in accum where v.dist.total > 0 {
            let totalSpoken = max(v.dist.total, spokenTurnsBySpeaker[k] ?? 0)
            var spDNA = dnaBySpeaker[k] ?? VoiceDNABuilder(calendar: calendar)
            if let pace = paceBySpeaker[k] { spDNA.mergeMeetingPace(pace) }
            let builtDNA = spDNA.build()
            rows.append(SpeakerVibe(
                id: k,
                displayName: v.displayName,
                isYou: false,
                meetingCount: v.tagsByCall.count,
                turnCount: totalSpoken,
                dictationCount: 0,
                distribution: v.dist,
                wordsPerMinute: builtDNA.wordsPerMinute,
                speakingSeconds: builtDNA.speakingSeconds,
                talkSharePercent: builtDNA.meetingTalkSharePercent,
                airtimeCallCount: builtDNA.airtimeCallCount,
                equalSharePercent: builtDNA.equalSharePercent,
                eligibleForRanking: v.eligibleForRanking
            ))
            let spTimeline = dayKeys.compactMap { key -> DailyPoint? in
                guard let d = dayDates[key] else { return nil }
                let dist = dailyBySpeaker[k]?[key] ?? MoodDistribution()
                return DailyPoint(id: key, date: d, shortLabel: shortFmt.string(from: d), distribution: dist)
            }
            let spCalls = (callsBySpeaker[k] ?? [:]).map { (callId, info) in
                let callSpoken = max(info.turns, spokenTurnsByCall[k]?[callId] ?? info.turns)
                return SpeakerCallSummary(
                    id: callId,
                    title: info.title,
                    date: info.date,
                    turnCount: callSpoken,
                    distribution: info.dist
                )
            }.sorted { a, b in
                switch (a.date, b.date) {
                case let (da?, db?) where da != db: return da > db
                case (_?, nil): return true
                case (nil, _?): return false
                default: return a.turnCount > b.turnCount
                }
            }
            profiles[k] = SpeakerProfile(
                id: k,
                displayName: v.displayName,
                meetingCount: v.tagsByCall.count,
                turnCount: totalSpoken,
                distribution: v.dist,
                voiceDNA: builtDNA,
                timeline: spTimeline,
                meetings: spCalls,
                eligibleForRanking: v.eligibleForRanking,
                yourMeetingChillScore: v.eligibleForRanking ? yourMeetingBaseline : nil
            )
        }
        rows.sort { a, b in
            if a.eligibleForRanking != b.eligibleForRanking { return a.eligibleForRanking }
            if a.eligibleForRanking && a.chillScore != b.chillScore { return a.chillScore > b.chillScore }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
        if rows.count >= 2 && rows[1].eligibleForRanking {
            for i in rows.indices where rows[i].eligibleForRanking {
                rows[i].rank = i > 0 && rows[i - 1].chillScore == rows[i].chillScore ? rows[i - 1].rank : i + 1
            }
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
            untaggedMeetingCount: untaggedMeetingCount,
            voiceDNA: voiceDNA,
            speakerProfiles: profiles,
            trends: trends
        )
    }

    private static func computeAwards(from rows: [SpeakerVibe]) -> [Award] {
        let eligible = rows.filter(\.eligibleForRanking)
        guard eligible.count >= 2 else { return [] }
        var out: [Award] = []

        // A tie at the precision shown in the UI is not a win for the louder speaker.
        func winner(_ score: (SpeakerVibe) -> Int) -> SpeakerVibe? {
            guard let best = eligible.max(by: { score($0) < score($1) }),
                  eligible.filter({ score($0) == score(best) }).count == 1 else { return nil }
            return best
        }

        if let chillest = winner(\.chillScore) {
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

        if let upbeat = winner(\.upbeatPercent), upbeat.upbeatPercent > 0 {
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

        if let serious = winner(\.distribution.intensityScore), serious.distribution.intensityScore > 0 {
            out.append(Award(
                id: "serious",
                title: "Most Intense",
                symbol: "flame.fill",
                winnerName: serious.displayName,
                isYou: serious.isYou,
                metricLabel: "\(serious.distribution.intensityScore)% intense",
                subtitle: "Most serious & high-stakes delivery",
                mood: .angry
            ))
        }

        if let reflective = winner(\.reflectivePercent), reflective.reflectivePercent > 0 {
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

// MARK: - Voice DNA (pace, turn style, talk share, questions, peak hour, signature phrases)

extension VibeAnalytics {
    static func speakingTime(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0, seconds < Double(Int.max) else { return nil }
        return seconds < 1 ? "<1s" : AmbientFormat.preciseDuration(seconds)
    }

    /// A local, text-and-timing fingerprint of how you speak. SenseVoice tags almost all calm speech
    /// as neutral, so this is what actually tells two "99% chill" people apart.
    struct VoiceDNA: Equatable, Sendable {
        var wordsPerMinute: Int?
        var avgWordsPerTurn: Int?
        /// Union of finalized speech intervals per conversation, including short and solo calls.
        var speakingSeconds = 0.0
        var meetingTalkSharePercent: Int?
        /// Speech-duration-weighted equal split across the speakers actually heard in each call.
        var equalSharePercent: Int?
        var airtimeCallCount = 0
        var questionRatePercent: Int?
        var peakHour: Int?
        /// Typical start time inside your peak hour, e.g. "7:30 AM".
        var peakTimeLabel: String?
        /// "Early Bird", "Midday Sprinter", "Afternoon Closer", or "Night Owl".
        var peakWindowLabel: String?
        var signaturePhrases: [String] = []
        /// Short clean sentences from your recent speech (only ever sent to the on-device LLM).
        var sampleSnippets: [String] = []
        var turnCount: Int = 0

        static let empty = VoiceDNA()

        var isEmpty: Bool {
            speakingSeconds == 0 && wordsPerMinute == nil && avgWordsPerTurn == nil && meetingTalkSharePercent == nil
                && questionRatePercent == nil && peakHour == nil && signaturePhrases.isEmpty
        }

        /// "Snappy bursts" (< 14 words), "Conversational" (14–27), or "Storyteller" (≥ 28).
        var turnStyleLabel: String? {
            guard let n = avgWordsPerTurn else { return nil }
            if n < 14 { return "Snappy bursts" }
            if n < 28 { return "Conversational" }
            return "Storyteller"
        }

        /// Use a broad descriptive band around the group-size baseline. Airtime never changes mood.
        enum Participation: String {
            case less = "Less airtime"
            case even = "Near equal share"
            case more = "More airtime"
        }

        var participation: Participation? {
            guard let share = meetingTalkSharePercent, let equal = equalSharePercent, equal > 0 else { return nil }
            if share * 4 < equal * 3 { return .less }
            if share * 4 > equal * 5 { return .more }
            return .even
        }

        var talkShareLabel: String? { participation?.rawValue }

        /// Only the metrics we actually have, e.g. `158 wpm · 14 words/turn · 38% talk share · Peak 7:30 AM · “actually”`.
        func stripItems(compact: Bool) -> [String] {
            var items: [String] = []
            if let wpm = wordsPerMinute { items.append("\(wpm) wpm") }
            if let n = avgWordsPerTurn { items.append(compact ? "\(n) w/turn" : "\(n) words/turn") }
            if let share = meetingTalkSharePercent { items.append(compact ? "\(share)% talk" : "\(share)% talk share") }
            if let q = questionRatePercent, q >= 10 { items.append(compact ? "\(q)% Qs" : "\(q)% questions") }
            if let hour = peakHour {
                let label = compact ? VibeAnalytics.compactClockLabel(hour: hour, from: peakTimeLabel) : (peakTimeLabel ?? VibeAnalytics.clockLabel(hour: hour, minute: 0))
                items.append("Peak \(label)")
            }
            if let phrase = signaturePhrases.first { items.append("\u{201C}\(phrase)\u{201D}") }
            return items
        }
    }

    /// Duration-weighted pace accumulator for timed turns (≥ 0.8 s and ≥ 3 words; per-turn WPM clamped to 40…280).
    struct PaceAccumulator: Equatable, Sendable {
        var weightedWPM: Double = 0
        var seconds: Double = 0

        mutating func add(words: Int, seconds duration: Double?) {
            guard let duration, duration >= 0.8, words >= 3 else { return }
            let wpm = min(280, max(40, Double(words) / (duration / 60.0)))
            weightedWPM += wpm * duration
            seconds += duration
        }

        mutating func merge(_ other: PaceAccumulator) {
            weightedWPM += other.weightedWPM
            seconds += other.seconds
        }

        var wordsPerMinute: Int? {
            guard seconds > 0 else { return nil }
            return Int((weightedWPM / seconds).rounded())
        }
    }

    struct VoiceDNABuilder {
        let calendar: Calendar
        private var pace = PaceAccumulator()
        private var turns = 0
        private var words = 0
        private var questionEligible = 0
        private var questions = 0
        private var speakingSeconds = 0.0
        private var yourMeetingSeconds: Double = 0
        private var allMeetingSeconds: Double = 0
        private var equalSeconds = 0.0
        private var airtimeCalls = 0
        private var hourCounts: [Int: Int] = [:]
        private var minutesByHour: [Int: [Int]] = [:]
        private var corpus: [[String]] = []
        private var corpusSessions: [String] = []
        private var snippetCandidates: [(date: Date?, text: String)] = []

        init(calendar: Calendar) { self.calendar = calendar }

        mutating func addTurn(
            text: String,
            seconds: Double?,
            at date: Date?,
            includeInPace: Bool = true,
            sessionId: String? = nil
        ) {
            let tokens = Self.tokens(text)
            let count = Self.wordCount(text)
            guard count > 0 else { return }
            turns += 1
            words += count
            if includeInPace { pace.add(words: count, seconds: seconds) }
            if count >= 3 {
                questionEligible += 1
                if Self.isQuestion(text) { questions += 1 }
            }
            if let date {
                let comps = calendar.dateComponents([.hour, .minute], from: date)
                if let h = comps.hour {
                    hourCounts[h, default: 0] += 1
                    minutesByHour[h, default: []].append(comps.minute ?? 0)
                }
            }
            corpus.append(tokens)
            corpusSessions.append(sessionId ?? "turn:\(turns)")
            for sentence in Self.sentences(text) {
                snippetCandidates.append((date, sentence))
            }
        }

        mutating func mergeMeetingPace(_ meetingPace: PaceAccumulator) {
            pace.merge(meetingPace)
        }

        /// Counts a meeting toward talk share when ≥ 2 speakers (including `subjectKey`) spoke ≥ 15 s in total.
        mutating func addMeeting(durationBySpeaker: [String: Double], subjectKey: String = "__you__") {
            let spoken = durationBySpeaker.filter { $0.value.isFinite && $0.value > 0 }
            guard let yours = spoken[subjectKey] else { return }
            speakingSeconds += yours
            guard spoken.count >= 2 else { return }
            let total = spoken.values.reduce(0, +)
            guard total >= 15 else { return }
            yourMeetingSeconds += yours
            allMeetingSeconds += total
            equalSeconds += total / Double(spoken.count)
            airtimeCalls += 1
        }

        func build() -> VoiceDNA {
            var dna = VoiceDNA()
            dna.speakingSeconds = speakingSeconds
            dna.turnCount = turns
            dna.wordsPerMinute = pace.wordsPerMinute
            if turns >= 3 {
                dna.avgWordsPerTurn = Int((Double(words) / Double(turns)).rounded())
            }
            if allMeetingSeconds > 0 {
                dna.equalSharePercent = Int((equalSeconds / allMeetingSeconds * 100).rounded())
                dna.airtimeCallCount = airtimeCalls
                dna.meetingTalkSharePercent = Int((yourMeetingSeconds / allMeetingSeconds * 100).rounded())
            }
            if questionEligible >= 3 {
                dna.questionRatePercent = Int((Double(questions) / Double(questionEligible) * 100).rounded())
            }
            let timed = hourCounts.values.reduce(0, +)
            if timed >= 3, let peak = hourCounts.max(by: { a, b in a.value == b.value ? a.key > b.key : a.value < b.value })?.key {
                dna.peakHour = peak
                let minutes = minutesByHour[peak] ?? [0]
                let avg = Double(minutes.reduce(0, +)) / Double(max(1, minutes.count))
                let quarter = min(45, Int((avg / 15).rounded()) * 15)
                dna.peakTimeLabel = VibeAnalytics.clockLabel(hour: peak, minute: quarter)
                dna.peakWindowLabel = VibeAnalytics.peakWindowLabel(hour: peak)
            }
            dna.signaturePhrases = VibeAnalytics.signaturePhrases(in: corpus, sessions: corpusSessions)
            dna.sampleSnippets = Self.pickSnippets(snippetCandidates)
            return dna
        }

        // MARK: Text helpers

        static func normalized(_ text: String) -> String {
            text.lowercased()
                .replacingOccurrences(of: "\u{2019}", with: "'")
                .replacingOccurrences(of: "\u{2018}", with: "'")
        }

        static func tokens(_ text: String) -> [String] {
            normalized(text)
                .split { !($0.isLetter || $0.isNumber || $0 == "'") }
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
                .filter { !$0.isEmpty }
        }

        static func wordCount(_ text: String) -> Int {
            text.split(whereSeparator: \.isWhitespace).filter { $0.contains { $0.isLetter || $0.isNumber } }.count
        }

        private static let questionOpeners = [
            "how ", "why ", "what ", "can we", "should we", "do you", "is it", "could we",
        ]

        static func isQuestion(_ text: String) -> Bool {
            let t = normalized(text).trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasSuffix("?") { return true }
            return questionOpeners.contains { t.hasPrefix($0) }
        }

        static func sentences(_ text: String) -> [String] {
            var out: [String] = []
            var current = ""
            for ch in text {
                current.append(ch)
                if ".!?".contains(ch) {
                    out.append(current)
                    current = ""
                }
            }
            out.append(current)
            return out.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
                .filter { s in
                    (35...110).contains(s.count) && wordCount(s) >= 5 && s.first.map { $0.isLetter || $0.isNumber } == true
                }
        }

        static func pickSnippets(_ candidates: [(date: Date?, text: String)], limit: Int = 6) -> [String] {
            let ordered = candidates.enumerated().sorted { a, b in
                switch (a.element.date, b.element.date) {
                case let (da?, db?) where da != db: return da > db
                case (_?, nil): return true
                case (nil, _?): return false
                default: return a.offset < b.offset
                }
            }
            var seen: Set<String> = []
            var out: [String] = []
            for item in ordered {
                let key = item.element.text.lowercased()
                guard seen.insert(key).inserted else { continue }
                out.append(item.element.text)
                if out.count == limit { break }
            }
            return out
        }
    }

    // MARK: Signature phrases

    static let signatureBigrams: [String] = [
        "makes sense", "right now", "let's see", "i think", "kind of", "for sure", "fair enough",
        "by the way", "sort of", "i mean", "you know what", "to be honest", "at the end of the day",
        "let's go", "sounds good", "no worries", "the thing is", "at this point", "in terms of",
        "that said", "game changer", "low key", "high level", "real quick", "let's do it", "end to end",
    ]

    /// Conversational verbal tics that are characteristic when frequent.
    static let signatureTics: Set<String> = [
        "actually", "basically", "literally", "honestly", "probably", "definitely", "totally",
        "seriously", "obviously", "essentially", "super", "awesome", "perfect", "exactly",
        "absolutely", "anyway", "alright", "interesting", "amazing", "crazy", "insane", "solid",
        "bro", "dude", "wait", "wild", "fair", "valid", "meanwhile",
    ]

    /// Meta/app words that should never masquerade as a person's personal catchphrases.
    static let signatureMetaExcluded: Set<String> = [
        "ambient", "transcript", "recording", "meeting", "meetings", "audio", "speaker", "speakers",
        "microphone", "dictation", "voiceprint",
    ]

    static let signatureStopWords: Set<String> = [
        "the", "and", "that", "this", "have", "with", "from", "just", "like", "yeah", "okay", "you", "your",
        "are", "was", "were", "for", "not", "but", "what", "can", "will", "get", "got", "one", "all", "out",
        "some", "would", "there", "their", "about", "into", "more", "very", "also", "then", "than", "when",
        "where", "which", "they", "them", "been", "being", "here", "still", "going", "know", "want", "need",
        "make", "take", "good", "well", "really", "thing", "things", "something", "anything", "because",
        // pronouns, articles, prepositions, auxiliaries, fillers
        "a", "an", "i", "me", "my", "mine", "we", "us", "our", "ours", "he", "him", "his", "she", "her", "hers",
        "it", "its", "it's", "they're", "we're", "you're", "i'm", "i've", "i'll", "i'd", "don't", "didn't",
        "doesn't", "isn't", "aren't", "wasn't", "can't", "won't", "that's", "there's", "let's", "what's",
        "is", "am", "be", "do", "does", "did", "done", "has", "had", "having", "should", "could", "might",
        "must", "shall", "may", "of", "to", "in", "on", "at", "by", "as", "or", "if", "so", "no", "yes",
        "up", "down", "over", "under", "after", "before", "again", "once", "only", "own", "same", "such",
        "too", "these", "those", "who", "whom", "whose", "why", "how", "each", "every", "both", "few",
        "most", "other", "any", "many", "much", "even", "now", "just", "back", "through", "while",
        "during", "without", "within", "between", "against", "around", "across", "along", "upon",
        "said", "says", "say", "see", "look", "come", "came", "goes", "went", "gonna", "wanna", "gotta",
        "think", "mean", "right", "sure", "kind", "sort", "lot", "lots", "um", "uh", "hmm", "oh", "ah",
        "hey", "okay", "ok", "yep", "nope", "maybe", "like", "already", "always", "never", "ever", "else",
        "able", "made", "makes", "making", "doing", "done", "using", "use", "used", "put", "let", "able",
        "first", "next", "last", "new", "old", "way", "time", "times", "today", "tomorrow", "yesterday",
        "someone", "everyone", "anyone", "everything", "nothing", "somewhere", "stuff", "bit", "little",
        "please", "thanks", "thank", "yeah", "yea", "basically_", "whatever", "though", "although",
    ]

    /// Top 1–3 phrases/words you lean on (in ≥ 3 separate turns). Curated conversational bigrams and tics
    /// qualify from ≥ 3 turns; non-curated content words must also recur across ≥ 2 distinct sessions/days
    /// so one-off meeting topics (like "ambient" or "plug") never masquerade as a personal catchphrase.
    static func signaturePhrases(in corpus: [[String]], sessions: [String]? = nil, limit: Int = 3) -> [String] {
        var counts: [String: Double] = [:]
        var raw: [String: Int] = [:]
        var distinctSessions: [String: Set<String>] = [:]
        let phraseTokens = signatureBigrams.map { $0.split(separator: " ").map(String.init) }

        // Counted once per turn, so one rambling take can't masquerade as a habit.
        for (idx, tokens) in corpus.enumerated() where !tokens.isEmpty {
            let sid = (sessions != nil && idx < sessions!.count) ? sessions![idx] : "turn:\(idx)"
            var seen: Set<String> = []
            for (phrase, parts) in zip(signatureBigrams, phraseTokens) where tokens.count >= parts.count {
                for i in 0...(tokens.count - parts.count) where Array(tokens[i..<(i + parts.count)]) == parts {
                    seen.insert(phrase)
                    break
                }
            }
            for t in tokens {
                if signatureTics.contains(t) {
                    seen.insert(t)
                } else if t.count >= 4, !t.contains("'"), t.allSatisfy(\.isLetter),
                          !signatureStopWords.contains(t), !signatureMetaExcluded.contains(t) {
                    seen.insert(t)
                }
            }
            for key in seen {
                raw[key, default: 0] += 1
                distinctSessions[key, default: []].insert(sid)
            }
        }

        for (key, n) in raw where n >= 3 {
            let isCurated = key.contains(" ") || signatureTics.contains(key)
            if !isCurated && (distinctSessions[key]?.count ?? 0) < 2 {
                continue
            }
            let weight: Double
            if key.contains(" ") { weight = 1.6 } else if signatureTics.contains(key) { weight = 1.4 } else { weight = 1.0 }
            counts[key] = Double(n) * weight
        }

        var out: [String] = []
        for (key, _) in counts.sorted(by: { a, b in a.value == b.value ? a.key < b.key : a.value > b.value }) {
            // Skip words already covered by a chosen phrase ("sense" after "makes sense").
            if out.contains(where: { $0.split(separator: " ").contains(Substring(key)) || key.split(separator: " ").contains(Substring($0)) }) {
                continue
            }
            out.append(key)
            if out.count == limit { break }
        }
        return out
    }

    // MARK: Peak hour labels

    static func peakWindowLabel(hour: Int) -> String {
        switch hour {
        case 5..<10: return "Early Bird"
        case 10..<14: return "Midday Sprinter"
        case 14..<19: return "Afternoon Closer"
        default: return "Night Owl"
        }
    }

    /// "7:30 AM", "12 PM", "9:15 PM".
    static func clockLabel(hour: Int, minute: Int) -> String {
        let h12 = hour % 12 == 0 ? 12 : hour % 12
        let suffix = hour < 12 ? "AM" : "PM"
        return minute == 0 ? "\(h12) \(suffix)" : "\(h12):\(String(format: "%02d", minute)) \(suffix)"
    }

    /// "7:30a" from "7:30 AM" (falls back to the hour).
    static func compactClockLabel(hour: Int, from label: String?) -> String {
        let full = label ?? clockLabel(hour: hour, minute: 0)
        return full.replacingOccurrences(of: " AM", with: "a").replacingOccurrences(of: " PM", with: "p")
    }

    // MARK: Archetypes (Mood × Voice DNA)

    /// 14 deterministic archetypes. Taglines quote your real numbers so the fallback still feels yours.
    static func archetype(for mood: MoodDistribution, dna: VoiceDNA) -> (title: String, tagline: String) {
        let chill = mood.chillScore
        let upbeat = mood.fraction(for: .happy) + mood.fraction(for: .surprised)
        let heated = mood.fraction(for: .angry)
        let reflective = mood.fraction(for: .sad)
        let wpm = dna.wordsPerMinute
        let turn = dna.avgWordsPerTurn
        let share = dna.meetingTalkSharePercent
        let qRate = dna.questionRatePercent
        let peak = dna.peakHour
        let peakLabel = dna.peakTimeLabel ?? peak.map { clockLabel(hour: $0, minute: 0) }

        if heated >= 0.28 {
            let pace = wpm.map { "\($0) wpm of " } ?? ""
            return ("Passionate Driver", "\(pace)fired-up conviction — you push things across the line.".capitalizedFirst)
        }
        if upbeat >= 0.38 {
            let pace = wpm.map { " at \($0) wpm" } ?? ""
            return ("Upbeat Catalyst", "Warm, high-momentum energy\(pace) — you lift every take and call.")
        }
        if reflective >= 0.28 {
            let len = turn.map { "\($0)-word turns, " } ?? ""
            return ("Deep Thinker", "\(len)measured cadence — you weigh ideas out loud.".capitalizedFirst)
        }
        if let wpm, wpm >= 155, (turn ?? 0) <= 22, chill >= 80 {
            return ("Rapid-Fire Builder", "\(wpm) wpm crisp bursts with zero panic — sharp, concise, and unflappable.")
        }
        if let qRate, qRate >= 22 {
            return ("Socratic Explorer", "\(qRate)% of your turns are questions — you steer the room by asking.")
        }
        if let share, let equal = dna.equalSharePercent, dna.airtimeCallCount >= 2 {
            if dna.participation == .more, chill >= 82 {
                return ("Room Anchor", "You took \(share)% of speaking time across calls where an equal split was \(equal)%.")
            }
            if dna.participation == .less, chill >= 85 {
                return ("Quiet Closer", "You took \(share)% of speaking time across calls where an equal split was \(equal)%.")
            }
        }
        if let turn, turn >= 28 {
            return ("Deep Storyteller", "\(turn)-word turns that build a whole arc — you think in stories.")
        }
        if let turn, turn <= 12, chill >= 85 {
            return ("Crisp Minimalist", "\(turn) words a turn, zero filler — you say it once and move on.")
        }
        if let peak, peak >= 20 || peak < 5 {
            return ("Night-Owl Architect", "Sharpest around \(peakLabel ?? "late") — you build while the world winds down.")
        }
        if let peak, (5..<10).contains(peak), (turn ?? 0) <= 20 {
            return ("Dawn Sprinter", "Peak voice at \(peakLabel ?? "dawn") — crisp, early, and already moving.")
        }
        if let wpm, wpm <= 115, chill >= 85 {
            return ("Measured Narrator", "Unhurried \(wpm) wpm with calm control — every word lands on purpose.")
        }
        if chill >= 74 {
            var bits: [String] = []
            if let wpm { bits.append("\(wpm) wpm") }
            if let turn { bits.append("\(turn)-word turns") }
            let lead = bits.isEmpty ? "Grounded, calm delivery" : "Calm " + bits.joined(separator: ", ")
            return ("Steady Strategist", "\(lead) — deliberate and hard to rattle.")
        }
        let pace = wpm.map { "\($0) wpm, " } ?? ""
        return ("Dynamic Communicator", "\(pace)a live mix of calm focus and expressive moments.".capitalizedFirst)
    }
}

private extension String {
    var capitalizedFirst: String {
        guard let first else { return self }
        return first.uppercased() + dropFirst()
    }
}
