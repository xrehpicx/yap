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
}
