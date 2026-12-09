import Foundation
import XCTest

@testable import yap_helper

final class VibeAnalyticsTests: XCTestCase {
    func testHistoryUpdateEmotionPersistsMoodOntoExistingEntry() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-vibe-history-\(UUID().uuidString.prefix(8)).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        let ts = History.append(
            text: "Let's ship the release today.",
            raw: nil,
            audioSeconds: 2.1,
            transcribeMs: 48,
            delivery: "pasted",
            telemetry: HistoryTelemetry(model: "fluid-speech-pro"),
            to: url
        )
        History.updateEmotion(at: ts, text: "Let's ship the release today.", emotion: "happy", score: 0.8734, in: url)

        let entries = History.entries(limit: 10, from: url)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].parsedEmotion, .happy)
        XCTAssertEqual(entries[0].emotionScore ?? 0, 0.873, accuracy: 0.001)
    }

    func testBuildReportCombinesDictationsAndMeetingsComputesComparisonAndAwards() {
        let iso = ISO8601DateFormatter()
        let now = iso.date(from: "2026-12-09T08:00:00Z")!
        let todayStr = iso.string(from: now)

        let history: [HistoryEntry] = [
            HistoryEntry(at: todayStr, text: "Take 1", raw: nil, audioSeconds: 2, transcribeMs: 45, delivery: "pasted", model: "fluid-speech-pro", emotion: "neutral", emotionScore: 0.91),
            HistoryEntry(at: todayStr, text: "Take 2", raw: nil, audioSeconds: 3, transcribeMs: 55, delivery: "pasted", model: "canary-1b-v2", emotion: "happy", emotionScore: 0.82),
            HistoryEntry(at: todayStr, text: "Take 3", raw: nil, audioSeconds: 2, transcribeMs: 40, delivery: "pasted", model: "fluid-speech-pro", emotion: "neutral", emotionScore: 0.88),
        ]

        let meeting = MeetingTranscriptDocument(
            id: "m1",
            title: "Sprint Sync",
            createdAt: todayStr,
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "SPEAKER_00", displayName: "Mayank", isYou: false),
                MeetingSpeaker(id: "SPEAKER_01", displayName: "Pooja", isYou: false),
            ],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: 4, text: "All good", channel: .mic, emotion: "neutral", emotionScore: 0.9),
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 5, end: 9, text: "Looks clean", channel: .mic, emotion: "neutral", emotionScore: 0.85),
                MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Mayank", start: 10, end: 15, text: "Fix this bug!", channel: .system, emotion: "angry", emotionScore: 0.81),
                MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Mayank", start: 16, end: 20, text: "Still broken", channel: .system, emotion: "angry", emotionScore: 0.78),
                MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Pooja", start: 21, end: 26, text: "Awesome launch!", channel: .system, emotion: "happy", emotionScore: 0.92),
                MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Pooja", start: 27, end: 32, text: "Love this design!", channel: .system, emotion: "happy", emotionScore: 0.89),
            ]
        )

        let report = VibeAnalytics.buildReport(history: history, meetings: [meeting], now: now)
        XCTAssertEqual(report.totalYourSamples, 5)
        XCTAssertEqual(report.yourDictations.total, 3)
        XCTAssertEqual(report.yourMeetings.total, 2)
        XCTAssertEqual(report.modelsObserved, ["canary-1b-v2", "fluid-speech-pro"])
        XCTAssertGreaterThan(report.yourChillScore, 90) // 4 calm + 1 upbeat = 97%
        XCTAssertEqual(report.taggedMeetingCount, 1)
        XCTAssertEqual(report.untaggedMeetingCount, 0)
        XCTAssertEqual(report.timeline.count, 14)
        XCTAssertEqual(report.timeline.last?.total, 5)

        // You are chillest (97%), Pooja is most upbeat (100%), Mayank is most intense (100% heated).
        XCTAssertEqual(report.speakers.first?.displayName, "You")
        XCTAssertEqual(report.chillComparison?.headline, "Chillest voice in your circle")
        XCTAssertEqual(report.awards.first(where: { $0.id == "chillest" })?.winnerName, "You")
        XCTAssertEqual(report.awards.first(where: { $0.id == "upbeat" })?.winnerName, "Pooja")
        XCTAssertEqual(report.awards.first(where: { $0.id == "serious" })?.winnerName, "Mayank")
        XCTAssertTrue(report.shareText.contains("My Yap Vibe Check"))
    }

    func testBuildReportExcludesUnlabeledSpeakers() {
        let iso = ISO8601DateFormatter()
        let now = iso.date(from: "2026-12-09T08:00:00Z")!
        let todayStr = iso.string(from: now)

        let meeting = MeetingTranscriptDocument(
            id: "m2",
            title: "Mixed Call",
            createdAt: todayStr,
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1", isYou: false),
                MeetingSpeaker(id: "SPEAKER_01", displayName: "Speaker 7", isYou: false),
                MeetingSpeaker(id: "SPEAKER_02", displayName: "mkbhd", isYou: false),
            ],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: 3, text: "Hey", channel: .mic, emotion: "neutral", emotionScore: 0.9),
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 4, end: 7, text: "Nice", channel: .mic, emotion: "neutral", emotionScore: 0.9),
                MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 8, end: 11, text: "Yo", channel: .system, emotion: "happy", emotionScore: 0.9),
                MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 12, end: 15, text: "Cool", channel: .system, emotion: "happy", emotionScore: 0.9),
                MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 16, end: 19, text: "Yeah", channel: .system, emotion: "happy", emotionScore: 0.9),
                MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Speaker 7", start: 20, end: 23, text: "Calm", channel: .system, emotion: "neutral", emotionScore: 0.95),
                MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Speaker 7", start: 24, end: 27, text: "Calm", channel: .system, emotion: "neutral", emotionScore: 0.95),
                MeetingSegment(speakerId: "SPEAKER_02", speakerLabel: "mkbhd", start: 28, end: 31, text: "Interesting", channel: .system, emotion: "sad", emotionScore: 0.8),
                MeetingSegment(speakerId: "SPEAKER_02", speakerLabel: "mkbhd", start: 32, end: 35, text: "Deep point", channel: .system, emotion: "sad", emotionScore: 0.8),
            ]
        )

        let report = VibeAnalytics.buildReport(history: [], meetings: [meeting], now: now)
        let names = report.speakers.map(\.displayName)
        XCTAssertEqual(Set(names), Set(["You", "mkbhd"]))
        XCTAssertFalse(report.awards.contains(where: { $0.winnerName.hasPrefix("Speaker") }))
        XCTAssertTrue(VibeAnalytics.isUnlabeledSpeakerName("Speaker 7"))
        XCTAssertTrue(VibeAnalytics.isUnlabeledSpeakerName("SPEAKER_00"))
        XCTAssertTrue(VibeAnalytics.isUnlabeledSpeakerName("S2"))
        XCTAssertFalse(VibeAnalytics.isUnlabeledSpeakerName("Mayank"))
        XCTAssertFalse(VibeAnalytics.isUnlabeledSpeakerName("mkbhd"))
        XCTAssertFalse(VibeAnalytics.isUnlabeledSpeakerName("Sam"))
    }

    func testBuildReportMergesSelfVoiceProfileAliasIntoYou() {
        let iso = ISO8601DateFormatter()
        let now = iso.date(from: "2026-12-09T08:00:00Z")!
        let todayStr = iso.string(from: now)

        let meeting = MeetingTranscriptDocument(
            id: "m3",
            title: "Room Sync",
            createdAt: todayStr,
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "SPEAKER_01", displayName: "Raj", isYou: false),
                MeetingSpeaker(id: "SPEAKER_02", displayName: "Mayank", isYou: false),
            ],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: 3, text: "Hi", channel: .mic, emotion: "neutral", emotionScore: 0.9),
                MeetingSegment(speakerId: "SPEAKER_01", speakerLabel: "Raj", start: 4, end: 8, text: "Same person", channel: .mixed, emotion: "happy", emotionScore: 0.9),
                MeetingSegment(speakerId: "SPEAKER_02", speakerLabel: "Mayank", start: 9, end: 13, text: "Hey", channel: .mixed, emotion: "neutral", emotionScore: 0.9),
            ]
        )

        let report = VibeAnalytics.buildReport(history: [], meetings: [meeting], youAliases: ["raj"], now: now)
        let names = report.speakers.map(\.displayName)
        XCTAssertEqual(Set(names), Set(["You", "Mayank"]))
        XCTAssertEqual(report.totalYourSamples, 2)
        XCTAssertEqual(report.speakers.first(where: { $0.isYou })?.turnCount, 2)
    }

    func testHistoryUpdateTagsAndNotMeDictationExcludedFromPersonalVibe() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-vibe-tags-\(UUID().uuidString.prefix(8)).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        let ts = History.append(
            text: "Hey can you check this?",
            raw: nil,
            audioSeconds: 2.4,
            transcribeMs: 52,
            delivery: "pasted",
            telemetry: HistoryTelemetry(model: "fluid-speech-pro"),
            to: url
        )
        History.updateTags(
            at: ts,
            text: "Hey can you check this?",
            emotion: "angry",
            score: 0.91,
            speaker: "Mayank",
            isYou: false,
            in: url
        )
        let entries = History.entries(limit: 10, from: url)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].speaker, "Mayank")
        XCTAssertEqual(entries[0].isYou, false)
        XCTAssertFalse(entries[0].isByMe)

        let report = VibeAnalytics.buildReport(history: entries, meetings: [])
        XCTAssertEqual(report.yourDictations.total, 0)
        XCTAssertEqual(report.totalYourSamples, 0)
    }

    // MARK: - Voice DNA

    private let iso = ISO8601DateFormatter()
    private var dnaNow: Date { iso.date(from: "2026-12-09T20:00:00Z")! }
    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func take(_ text: String, seconds: Double?, at: String = "2026-12-09T08:00:00Z", mood: String? = "neutral", isYou: Bool? = nil) -> HistoryEntry {
        HistoryEntry(at: at, text: text, raw: nil, audioSeconds: seconds, transcribeMs: 40, delivery: "pasted",
                     model: "fluid-speech-pro", emotion: mood, emotionScore: mood == nil ? nil : 0.9, isYou: isYou)
    }

    private func words(_ n: Int, _ word: String = "word") -> String {
        Array(repeating: word, count: n).joined(separator: " ")
    }

    func testVoiceDNAWordsPerMinuteIsDurationWeightedAndClampsOutliers() {
        // 30 words / 12 s = 150 wpm; 20 words / 10 s = 120 wpm; 50 words / 2 s = 1500 → clamped 280.
        let history = [
            take(words(30), seconds: 12),
            take(words(20), seconds: 10),
            take(words(50), seconds: 2),
            take(words(2), seconds: 5),        // < 3 words: ignored for pace
            take(words(10), seconds: 0.5),     // < 0.8 s: ignored for pace
            take(words(10), seconds: nil, mood: nil), // untagged and untimed still count as a turn
        ]
        let report = VibeAnalytics.buildReport(history: history, meetings: [], now: dnaNow, calendar: utc)
        // (150*12 + 120*10 + 280*2) / 24 = 148.3
        XCTAssertEqual(report.voiceDNA.wordsPerMinute, 148)
        XCTAssertEqual(report.voiceDNA.turnCount, 6)
        XCTAssertEqual(report.voiceDNA.avgWordsPerTurn, 20) // 122 / 6
        XCTAssertEqual(report.speakers.first { $0.isYou }?.wordsPerMinute, 148)
    }

    func testVoiceDNAIgnoresDictationsVoiceIDFlaggedAsSomeoneElse() {
        let history = [
            take(words(30), seconds: 12),
            take(words(30), seconds: 6, isYou: false),
        ]
        let report = VibeAnalytics.buildReport(history: history, meetings: [], now: dnaNow, calendar: utc)
        XCTAssertEqual(report.voiceDNA.wordsPerMinute, 150)
        XCTAssertEqual(report.voiceDNA.turnCount, 1)
    }

    func testVoiceDNATurnStyleBuckets() {
        var dna = VibeAnalytics.VoiceDNA()
        dna.avgWordsPerTurn = 9
        XCTAssertEqual(dna.turnStyleLabel, "Snappy bursts")
        dna.avgWordsPerTurn = 20
        XCTAssertEqual(dna.turnStyleLabel, "Conversational")
        dna.avgWordsPerTurn = 31
        XCTAssertEqual(dna.turnStyleLabel, "Storyteller")
        dna.meetingTalkSharePercent = 22
        XCTAssertEqual(dna.talkShareLabel, "Quiet anchor")
        dna.meetingTalkSharePercent = 40
        XCTAssertEqual(dna.talkShareLabel, "Balanced")
        dna.meetingTalkSharePercent = 61
        XCTAssertEqual(dna.talkShareLabel, "Room driver")
    }

    private func dnaMeeting(id: String, you: Double, mayank: Double, hitesh: Double = 0, createdAt: String = "2026-12-09T15:00:00Z") -> MeetingTranscriptDocument {
        var speakers = [
            MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
            MeetingSpeaker(id: "S0", displayName: "Mayank", isYou: false),
        ]
        // You: 24 words in `you` seconds; Mayank: 30 words in `mayank` seconds.
        var segments = [
            MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: you, text: words(24), channel: .mic, emotion: "neutral", emotionScore: 0.9),
            MeetingSegment(speakerId: "S0", speakerLabel: "Mayank", start: you, end: you + mayank, text: words(30), channel: .system, emotion: "neutral", emotionScore: 0.9),
        ]
        if hitesh > 0 {
            speakers.append(MeetingSpeaker(id: "S1", displayName: "Hitesh", isYou: false))
            segments.append(MeetingSegment(speakerId: "S1", speakerLabel: "Hitesh", start: you + mayank, end: you + mayank + hitesh, text: words(30), channel: .system, emotion: "neutral", emotionScore: 0.9))
        }
        var provisional = MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 100, end: 400, text: words(5), channel: .mic)
        provisional.isProvisional = true
        segments.append(provisional)
        return MeetingTranscriptDocument(
            id: id, title: "Sync", createdAt: createdAt, status: .completed,
            captureMode: .dualChannel, languageMode: .auto, speakers: speakers, segments: segments
        )
    }

    func testVoiceDNAMeetingTalkShareAndPerSpeakerPace() {
        // You 10 s of 40 s total = 25%; second meeting you 20 of 30 = 66%. Combined 30 / 70 = 43%.
        let a = dnaMeeting(id: "a", you: 10, mayank: 12.5, hitesh: 17.5)
        let b = dnaMeeting(id: "b", you: 20, mayank: 10)
        // Solo / too-short meetings never count toward talk share.
        let tiny = dnaMeeting(id: "tiny", you: 3, mayank: 3)
        let report = VibeAnalytics.buildReport(history: [], meetings: [a, b, tiny], now: dnaNow, calendar: utc)
        XCTAssertEqual(report.voiceDNA.meetingTalkSharePercent, 43)

        let mayank = report.speakers.first { $0.displayName == "Mayank" }
        let hitesh = report.speakers.first { $0.displayName == "Hitesh" }
        // Mayank: 30w/12.5s=144 ×12.5, 30w/10s=180 ×10, 30w/3s=280 (clamped from 600) ×3 → 4440 / 25.5 = 174.
        XCTAssertEqual(mayank?.wordsPerMinute, 174)
        XCTAssertEqual(hitesh?.wordsPerMinute, 103) // 30 / 17.5 s
        XCTAssertNotEqual(mayank?.chillScore, nil)
        XCTAssertEqual(mayank?.chillScore, hitesh?.chillScore) // both 100% calm …
        XCTAssertNotEqual(mayank?.wordsPerMinute, hitesh?.wordsPerMinute) // … but no longer tied.
    }

    func testVoiceDNAQuestionRate() {
        let history = [
            take("How do we ship this faster", seconds: 3),
            take("Should we bump the version first?", seconds: 3),
            take("Can we run the benchmark again", seconds: 3),
            take("This looks great to me", seconds: 3),
            take("Let us merge it today", seconds: 3),
            take("Okay?", seconds: 1), // < 3 words: not eligible
        ]
        let report = VibeAnalytics.buildReport(history: history, meetings: [], now: dnaNow, calendar: utc)
        XCTAssertEqual(report.voiceDNA.questionRatePercent, 60)
        XCTAssertTrue(VibeAnalytics.VoiceDNABuilder.isQuestion("why does this break"))
        XCTAssertTrue(VibeAnalytics.VoiceDNABuilder.isQuestion("Is it ready?"))
        XCTAssertFalse(VibeAnalytics.VoiceDNABuilder.isQuestion("Whatever works for me"))
    }

    func testVoiceDNAPeakHourAndWindow() {
        let history = [
            take(words(5), seconds: 2, at: "2026-12-08T07:20:00Z"),
            take(words(5), seconds: 2, at: "2026-12-07T07:40:00Z"),
            take(words(5), seconds: 2, at: "2026-12-06T07:30:00Z"),
            take(words(5), seconds: 2, at: "2026-12-06T15:30:00Z"),
        ]
        let report = VibeAnalytics.buildReport(history: history, meetings: [], now: dnaNow, calendar: utc)
        XCTAssertEqual(report.voiceDNA.peakHour, 7)
        XCTAssertEqual(report.voiceDNA.peakTimeLabel, "7:30 AM")
        XCTAssertEqual(report.voiceDNA.peakWindowLabel, "Early Bird")
        XCTAssertEqual(VibeAnalytics.peakWindowLabel(hour: 11), "Midday Sprinter")
        XCTAssertEqual(VibeAnalytics.peakWindowLabel(hour: 16), "Afternoon Closer")
        XCTAssertEqual(VibeAnalytics.peakWindowLabel(hour: 22), "Night Owl")
        XCTAssertEqual(VibeAnalytics.peakWindowLabel(hour: 2), "Night Owl")
        XCTAssertEqual(VibeAnalytics.clockLabel(hour: 0, minute: 0), "12 AM")
        XCTAssertEqual(VibeAnalytics.clockLabel(hour: 21, minute: 15), "9:15 PM")
    }

    func testVoiceDNASignaturePhrasesAndSnippets() {
        let lines = [
            "Actually that makes sense, let's ship the benchmark tonight.",
            "Honestly the benchmark looks good, actually better than I expected.",
            "That makes sense to me, actually let's run the benchmark again.",
            "We should ship it, makes sense?",
            "The the the and and that that just just like like yeah yeah.",
            "Short one.",
        ]
        let history = lines.enumerated().map { i, t in take(t, seconds: 4, at: "2026-12-0\(i + 1)T10:00:00Z") }
        let report = VibeAnalytics.buildReport(history: history, meetings: [], now: dnaNow, calendar: utc)
        let phrases = report.voiceDNA.signaturePhrases
        XCTAssertEqual(phrases.first, "makes sense", "\(phrases)")
        XCTAssertTrue(phrases.contains("actually"), "\(phrases)")
        XCTAssertTrue(phrases.contains("benchmark"), "\(phrases)")
        XCTAssertFalse(phrases.contains("sense"), "covered by “makes sense”")
        for stop in ["the", "and", "that", "just", "like", "yeah", "honestly", "ship"] {
            XCTAssertFalse(phrases.contains(stop), "\(stop) should not qualify: \(phrases)")
        }

        let snippets = report.voiceDNA.sampleSnippets
        XCTAssertFalse(snippets.isEmpty)
        XCTAssertLessThanOrEqual(snippets.count, 6)
        XCTAssertTrue(snippets.allSatisfy { (35...110).contains($0.count) }, "\(snippets)")
        XCTAssertFalse(snippets.contains("Short one."))
        XCTAssertEqual(snippets, [lines[4], lines[2], lines[1], lines[0]]) // newest first; too-short lines dropped
    }

    func testVoiceDNASignaturePhrasesNeedThreeOccurrences() {
        let corpus = [VibeAnalytics.VoiceDNABuilder.tokens("Basically we benchmark it, basically.")]
        XCTAssertEqual(VibeAnalytics.signaturePhrases(in: corpus), [])
    }

    func testVoiceDNAStripShowsOnlyAvailableMetrics() {
        var dna = VibeAnalytics.VoiceDNA()
        XCTAssertEqual(dna.stripItems(compact: false), [])
        dna.wordsPerMinute = 158
        dna.avgWordsPerTurn = 14
        dna.meetingTalkSharePercent = 38
        dna.peakHour = 7
        dna.peakTimeLabel = "7:30 AM"
        dna.signaturePhrases = ["actually"]
        XCTAssertEqual(dna.stripItems(compact: false).joined(separator: " · "),
                       "158 wpm · 14 words/turn · 38% talk share · Peak 7:30 AM · \u{201C}actually\u{201D}")
        XCTAssertEqual(dna.stripItems(compact: true).joined(separator: " · "),
                       "158 wpm · 14 w/turn · 38% talk · Peak 7:30a · \u{201C}actually\u{201D}")
    }

    // MARK: Archetypes

    private func calmMood(_ n: Int = 100) -> VibeAnalytics.MoodDistribution {
        var d = VibeAnalytics.MoodDistribution()
        for _ in 0..<n { d.add(.neutral) }
        return d
    }

    func testArchetypesCoverTwelvePlusDistinctVoiceDNAProfiles() {
        typealias DNA = VibeAnalytics.VoiceDNA
        func dna(_ build: (inout DNA) -> Void) -> DNA { var d = DNA(); build(&d); return d }
        var heated = VibeAnalytics.MoodDistribution()
        for i in 0..<10 { heated.add(i < 4 ? .angry : .neutral) }
        var upbeat = VibeAnalytics.MoodDistribution()
        for i in 0..<10 { upbeat.add(i < 5 ? .happy : .neutral) }
        var reflective = VibeAnalytics.MoodDistribution()
        for i in 0..<10 { reflective.add(i < 3 ? .sad : .neutral) }
        var mixed = VibeAnalytics.MoodDistribution()
        for i in 0..<10 { mixed.add(i < 2 ? .angry : (i < 5 ? .surprised : .neutral)) }

        let cases: [(VibeAnalytics.MoodDistribution, DNA, String)] = [
            (heated, dna { $0.wordsPerMinute = 170 }, "Passionate Driver"),
            (upbeat, DNA(), "Upbeat Catalyst"),
            (reflective, DNA(), "Deep Thinker"),
            (calmMood(), dna { $0.wordsPerMinute = 158; $0.avgWordsPerTurn = 14 }, "Rapid-Fire Builder"),
            (calmMood(), dna { $0.wordsPerMinute = 130; $0.questionRatePercent = 30 }, "Socratic Explorer"),
            (calmMood(), dna { $0.wordsPerMinute = 130; $0.meetingTalkSharePercent = 55 }, "Room Anchor"),
            (calmMood(), dna { $0.wordsPerMinute = 130; $0.meetingTalkSharePercent = 20 }, "Quiet Closer"),
            (calmMood(), dna { $0.wordsPerMinute = 130; $0.avgWordsPerTurn = 34 }, "Deep Storyteller"),
            (calmMood(), dna { $0.wordsPerMinute = 130; $0.avgWordsPerTurn = 9 }, "Crisp Minimalist"),
            (calmMood(), dna { $0.wordsPerMinute = 130; $0.avgWordsPerTurn = 18; $0.peakHour = 23 }, "Night-Owl Architect"),
            (calmMood(), dna { $0.wordsPerMinute = 130; $0.avgWordsPerTurn = 18; $0.peakHour = 7 }, "Dawn Sprinter"),
            (calmMood(), dna { $0.wordsPerMinute = 104; $0.avgWordsPerTurn = 18 }, "Measured Narrator"),
            (calmMood(), dna { $0.wordsPerMinute = 132; $0.avgWordsPerTurn = 18; $0.peakHour = 15 }, "Steady Strategist"),
            (mixed, DNA(), "Dynamic Communicator"),
        ]
        var titles: Set<String> = []
        for (mood, d, expected) in cases {
            let a = VibeAnalytics.archetype(for: mood, dna: d)
            XCTAssertEqual(a.title, expected, a.tagline)
            XCTAssertFalse(a.tagline.isEmpty)
            titles.insert(a.title)
        }
        XCTAssertGreaterThanOrEqual(titles.count, 12)
        XCTAssertFalse(titles.contains("Zen Operator"))

        let rapid = VibeAnalytics.archetype(for: calmMood(), dna: dna { $0.wordsPerMinute = 158; $0.avgWordsPerTurn = 14 })
        XCTAssertEqual(rapid.tagline, "158 wpm crisp bursts with zero panic — sharp, concise, and unflappable.")
    }

    func testTwoNinetyNinePercentCalmUsersGetDifferentArchetypes() {
        // Fast, terse morning dictator vs. slow, long-winded late-night one — both ~100% calm.
        let fast = (0..<8).map { i in take(words(10, "ship"), seconds: 3.6, at: "2026-12-0\(i % 7 + 1)T07:30:00Z") }
        let slow = (0..<8).map { i in take(words(40, "story"), seconds: 24, at: "2026-12-0\(i % 7 + 1)T23:10:00Z") }
        let a = VibeAnalytics.buildReport(history: fast, meetings: [], now: dnaNow, calendar: utc)
        let b = VibeAnalytics.buildReport(history: slow, meetings: [], now: dnaNow, calendar: utc)
        XCTAssertEqual(a.yourChillScore, 100)
        XCTAssertEqual(b.yourChillScore, 100)
        XCTAssertEqual(a.voiceDNA.wordsPerMinute, 167)
        XCTAssertEqual(b.voiceDNA.wordsPerMinute, 100)
        XCTAssertNotEqual(a.archetype.title, b.archetype.title)
        XCTAssertTrue(a.archetype.tagline.contains("167"), a.archetype.tagline)
        XCTAssertTrue(b.archetype.tagline.contains("40"), b.archetype.tagline)
    }

    func testDisplayArchetypePrefersPersona() {
        let report = VibeAnalytics.buildReport(history: [take(words(10), seconds: 4)], meetings: [], now: dnaNow, calendar: utc)
        let persona = VibePersona(title: "Signal Smith", tagline: "Ten words, four seconds, zero wasted motion.", fingerprint: "x", generatedAt: "now")
        XCTAssertEqual(report.displayArchetype.title, report.archetype.title)
        let withPersona = report.applying(persona: persona)
        XCTAssertEqual(withPersona.displayArchetype.title, "Signal Smith")
        XCTAssertEqual(withPersona.archetype.title, report.archetype.title)
        XCTAssertTrue(withPersona.shareText.contains("Signal Smith"))
    }

    // MARK: - Dictation Calm-Bias Accounting

    func testCalmDictationsAreDiscountedSoExpressiveTakesSurface() {
        // 20 calm solo dictations + 4 heated dictations:
        // Unadjusted would be 20/24 = 83% chill; discounting calm solo dictations (0.20×)
        // yields 4 calm vs 4 heated = 50% chill while keeping raw count at 24.
        let calm = (0..<20).map { _ in take("Routine note", seconds: 2, mood: "neutral") }
        let heated = (0..<4).map { _ in take("This broke again!", seconds: 2, mood: "angry") }
        let report = VibeAnalytics.buildReport(history: calm + heated, meetings: [], now: dnaNow, calendar: utc)

        XCTAssertEqual(report.yourDictations.total, 24)
        XCTAssertEqual(report.yourDictations.count(for: .neutral), 20)
        XCTAssertEqual(report.yourDictations.chillScore, 50)
        XCTAssertEqual(report.yourChillScore, 50)
    }

    func testHeavyCalmDictationVolumeDoesNotSwampMeetingsOrBiasCircleComparison() {
        // 200 calm solo dictations should NOT mask an animated meeting voice (50% chill)
        // or unfairly beat a genuinely calmer teammate (90% chill) in Your Circle.
        let dictations = (0..<200).map { _ in take("Just typing calmly", seconds: 2, mood: "neutral") }
        let meeting = MeetingTranscriptDocument(
            id: "m-bias",
            title: "Design Critique",
            createdAt: "2026-12-09T12:00:00Z",
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S0", displayName: "Mayank", isYou: false),
            ],
            segments: (0..<10).flatMap { i -> [MeetingSegment] in
                let t = Double(i * 10)
                return [
                    MeetingSegment(
                        speakerId: "YOU", speakerLabel: "You", start: t, end: t + 4,
                        text: "Push back on this", channel: .mic,
                        emotion: i < 5 ? "angry" : "neutral", emotionScore: 0.9
                    ),
                    MeetingSegment(
                        speakerId: "S0", speakerLabel: "Mayank", start: t + 5, end: t + 9,
                        text: "Steady response", channel: .system,
                        emotion: i == 0 ? "angry" : "neutral", emotionScore: 0.9
                    ),
                ]
            }
        )

        let report = VibeAnalytics.buildReport(history: dictations, meetings: [meeting], now: dnaNow, calendar: utc)
        // Raw counts stay honest.
        XCTAssertEqual(report.yourDictations.total, 200)
        XCTAssertEqual(report.yourMeetings.total, 10)
        XCTAssertEqual(report.yourMeetings.chillScore, 50)
        // Overall chill is capped so 200 calm dictations don't push a 50% meeting voice to 98%.
        XCTAssertLessThan(report.yourChillScore, 75)
        // Circle & awards compare meetings apples-to-apples: Mayank (90%) beats You (50%).
        XCTAssertEqual(report.circleChillScore, 50)
        XCTAssertEqual(report.speakers.first?.displayName, "Mayank")
        XCTAssertEqual(report.awards.first(where: { $0.id == "chillest" })?.winnerName, "Mayank")
        XCTAssertEqual(report.awards.first(where: { $0.id == "serious" })?.winnerName, "You")
        XCTAssertTrue(report.chillComparison?.detail.hasPrefix("In meetings, you're 50% chill") == true)
    }

    func testLegacyLowConfidenceNeutralTagsAreIgnored() {
        let history = [
            HistoryEntry(at: "2026-12-09T08:00:00Z", text: "Ambiguous take", raw: nil, audioSeconds: 2, transcribeMs: 40, delivery: "pasted", model: "fluid-speech-pro", emotion: "neutral", emotionScore: 0.16),
            HistoryEntry(at: "2026-12-09T08:01:00Z", text: "Excited take", raw: nil, audioSeconds: 2, transcribeMs: 40, delivery: "pasted", model: "fluid-speech-pro", emotion: "happy", emotionScore: 0.85),
        ]
        let report = VibeAnalytics.buildReport(history: history, meetings: [], now: dnaNow, calendar: utc)
        XCTAssertEqual(report.yourDictations.total, 1)
        XCTAssertEqual(report.yourDictations.dominantMood, .happy)
    }

    // MARK: - Clickable Circle Speaker Profiles (Unadjusted Meeting Audio)

    func testSpeakerProfileUsesUnadjustedMeetingAudioAndBuildsFullVoiceDNA() throws {
        let m1 = MeetingTranscriptDocument(
            id: "call-1",
            title: "Launch Review",
            createdAt: "2026-12-08T11:30:00Z",
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S0", displayName: "Mayank", isYou: false),
            ],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: 10, text: "Let's check launch readiness.", channel: .mic, emotion: "neutral", emotionScore: 0.9),
                MeetingSegment(speakerId: "S0", speakerLabel: "Mayank", start: 10, end: 20, text: "Actually that makes sense, should we ship the benchmark?", channel: .system, emotion: "neutral", emotionScore: 0.92),
                MeetingSegment(speakerId: "S0", speakerLabel: "Mayank", start: 20, end: 30, text: "Actually that makes sense to me, can we test it now?", channel: .system, emotion: "happy", emotionScore: 0.88),
            ]
        )
        let m2 = MeetingTranscriptDocument(
            id: "call-2",
            title: "Design Sync",
            createdAt: "2026-12-09T11:30:00Z",
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S0", displayName: "Mayank", isYou: false),
            ],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: 10, text: "Looks solid on my end.", channel: .mic, emotion: "neutral", emotionScore: 0.91),
                MeetingSegment(speakerId: "S0", speakerLabel: "Mayank", start: 10, end: 20, text: "Actually that makes sense, let's roll it out today.", channel: .system, emotion: "neutral", emotionScore: 0.95),
            ]
        )

        let report = VibeAnalytics.buildReport(history: [], meetings: [m1, m2], now: dnaNow, calendar: utc)
        let profile = try XCTUnwrap(report.speakerProfile(for: "mayank"))

        // Strictly raw, unadjusted meeting audio (weights empty: 2 calm + 1 happy = (2 + 0.72)/3 = 91%).
        XCTAssertTrue(profile.distribution.weights.isEmpty)
        XCTAssertEqual(profile.turnCount, 3)
        XCTAssertEqual(profile.meetingCount, 2)
        XCTAssertEqual(profile.chillScore, 91)

        // Full Voice DNA built from Mayank's meeting turns (30 s / 50 s total = 60% airtime).
        XCTAssertEqual(profile.voiceDNA.meetingTalkSharePercent, 60)
        XCTAssertEqual(profile.voiceDNA.questionRatePercent, 67)
        XCTAssertEqual(profile.voiceDNA.peakHour, 11)
        XCTAssertTrue(profile.voiceDNA.signaturePhrases.contains("makes sense"))
        XCTAssertNotNil(profile.voiceDNA.wordsPerMinute)

        // Calls list ordered newest first.
        XCTAssertEqual(profile.meetings.map(\.id), ["call-2", "call-1"])
        XCTAssertEqual(profile.yourMeetingChillScore, 100)
        XCTAssertEqual(profile.comparisonToYou?.delta, -9)

        // Converts cleanly to a person-scoped Report for share cards & local LLM personas.
        let asReport = profile.asReport()
        XCTAssertTrue(asReport.isPersonProfile)
        XCTAssertEqual(asReport.subjectName, "Mayank")
        XCTAssertEqual(asReport.yourChillScore, 91)
        XCTAssertEqual(asReport.yourDictations.total, 0)
        XCTAssertEqual(asReport.subjectVsYouDelta, -9)
    }

    func testSignaturePhrasesBlockSingleMeetingTopicsAndMetaWordsWhileKeepingVerbalTics() {
        let singleSessionLines = [
            "Bro check the ambient plug right now",
            "Wait bro the ambient plug works great",
            "Bro unplug the ambient plug again",
            "The ambient recording transcript looks clean",
        ]
        let corpus = singleSessionLines.map { VibeAnalytics.VoiceDNABuilder.tokens($0) }
        let sameSession = Array(repeating: "meet:1", count: corpus.count)

        let phrases = VibeAnalytics.signaturePhrases(in: corpus, sessions: sameSession)
        XCTAssertTrue(phrases.contains("bro"), "curated verbal tic should qualify within one session: \(phrases)")
        XCTAssertFalse(phrases.contains("ambient"), "meta word must never appear: \(phrases)")
        XCTAssertFalse(phrases.contains("plug"), "single-session topic word must not masquerade as catchphrase: \(phrases)")

        // Same content word across >= 2 distinct sessions DOES qualify.
        let crossSessions = ["meet:1", "meet:1", "meet:2", "meet:2"]
        let multi = VibeAnalytics.signaturePhrases(in: corpus, sessions: crossSessions)
        XCTAssertTrue(multi.contains("plug"), "word recurring across distinct sessions qualifies: \(multi)")
        XCTAssertFalse(multi.contains("ambient"), "meta-excluded word still blocked across sessions: \(multi)")
    }

    func testSpeakerProfileTurnCountMatchesSpokenTurnsAndDetectsPartiallyTaggedMeetings() throws {
        // 10 spoken turns by Pooja in one Ambient session, only 2 have mood tags ->
        // turnCount must be 10 (consistent with Voice DNA), moodTurnCount must be 2,
        // and the session must be flagged as needing mood backfill (>= 5 untagged >= 0.8s turns).
        var segments: [MeetingSegment] = []
        for i in 0..<10 {
            let t = Double(i * 4)
            segments.append(MeetingSegment(
                speakerId: "S0",
                speakerLabel: "Pooja",
                start: t,
                end: t + 2.5,
                text: i < 3 ? "Did we check this already?" : "Looks good to me right now",
                channel: .mic,
                emotion: i < 2 ? "neutral" : nil,
                emotionScore: i < 2 ? 0.9 : nil
            ))
        }
        let meeting = MeetingTranscriptDocument(
            id: "partial-ambient",
            title: "Ambient — Today, 12:12 PM",
            createdAt: "2026-12-09T12:12:00Z",
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            speakers: [MeetingSpeaker(id: "S0", displayName: "Pooja", isYou: false)],
            segments: segments,
            isAmbient: true
        )
        let report = VibeAnalytics.buildReport(history: [], meetings: [meeting], now: dnaNow, calendar: utc)
        XCTAssertEqual(report.untaggedMeetingCount, 1, "partially tagged session with 8 untagged >=0.8s turns needs scan")

        let pooja = try XCTUnwrap(report.speakerProfile(for: "pooja"))
        XCTAssertEqual(pooja.turnCount, 10)
        XCTAssertEqual(pooja.moodTurnCount, 2)
        XCTAssertEqual(pooja.voiceDNA.questionRatePercent, 30)
        XCTAssertEqual(report.speakers.first { $0.displayName == "Pooja" }?.turnCount, 10)

        // Once moodScanVersion is stamped, the session never stays stuck in "hasn't been read yet"
        // even if SenseVoice left ambiguous/quiet turns untagged.
        var scanned = meeting
        scanned.moodScanVersion = MeetingTranscriptDocument.currentMoodScanVersion
        let scannedReport = VibeAnalytics.buildReport(history: [], meetings: [scanned], now: dnaNow, calendar: utc)
        XCTAssertEqual(scannedReport.untaggedMeetingCount, 0)

        // Offset Ambient sessions ignore turns before audioStartOffsetSeconds and slice audio at seg - offset.
        var offsetDoc = meeting
        offsetDoc.audioStartOffsetSeconds = 100.0
        let offsetReport = VibeAnalytics.buildReport(history: [], meetings: [offsetDoc], now: dnaNow, calendar: utc)
        XCTAssertEqual(offsetReport.untaggedMeetingCount, 0, "turns before audioStartOffsetSeconds have no audio to scan")

        let tailAudio = [Float](repeating: 0.2, count: 16_000 * 10) // 10s starting at t = 100s
        let lateSeg = MeetingSegment(speakerId: "S0", speakerLabel: "Pooja", start: 102, end: 105, text: "Late turn", channel: .mic)
        let window = MeetingEmotionTagger.audioWindow(for: lateSeg, mic: tailAudio, sys: [], audioStartOffset: 100)
        XCTAssertEqual(window?.count, 16_000 * 3)
        let earlySeg = MeetingSegment(speakerId: "S0", speakerLabel: "Pooja", start: 10, end: 14, text: "Pruned turn", channel: .mic)
        XCTAssertNil(MeetingEmotionTagger.audioWindow(for: earlySeg, mic: tailAudio, sys: [], audioStartOffset: 100))
    }
}
