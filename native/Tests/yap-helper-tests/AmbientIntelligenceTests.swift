import Foundation
import XCTest

@testable import yap_helper

final class AmbientIntelligenceTests: XCTestCase {
    func testNameCallDetectionMatchesWholeWordIgnoresSelfAndRespectsCooldown() {
        let awareness = AmbientRoomAwareness()
        let iso = ISO8601DateFormatter().string(from: Date())
        let doc = MeetingTranscriptDocument(
            id: "amb-1",
            title: "Ambient",
            createdAt: iso,
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S1", displayName: "Mayank", isYou: false),
            ],
            segments: [
                MeetingSegment(id: "seg-1", speakerId: "YOU", speakerLabel: "You", start: 0, end: 3, text: "Hey Raj, testing my own name", channel: .mic),
                MeetingSegment(id: "seg-2", speakerId: "S1", speakerLabel: "Mayank", start: 4, end: 7, text: "Hey Raj, can you check the build?", channel: .system),
            ]
        )

        let t0 = Date()
        let alert = awareness.checkNameCalls(in: doc, targetNames: ["Raj"], now: t0)
        XCTAssertEqual(alert?.kind, .nameCall)
        XCTAssertEqual(alert?.title, "Mayank called your name")

        // Same segment should not alert twice
        XCTAssertNil(awareness.checkNameCalls(in: doc, targetNames: ["Raj"], now: t0.addingTimeInterval(30)))

        // Partial substring ("garage") should NOT match "raj"
        XCTAssertFalse(AmbientRoomAwareness.textCallsName("Parked in the garage today", names: ["raj"]))
        XCTAssertTrue(AmbientRoomAwareness.textCallsName("Yo Raj! Quick question", names: ["raj"]))
    }

    func testOpenLoopExtractionPersistenceAndPrivacyPrune() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-open-loops-\(UUID().uuidString.prefix(8)).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let now = Date()
        let iso = ISO8601DateFormatter().string(from: now)
        let doc = MeetingTranscriptDocument(
            id: "amb-2",
            title: "Hallway Chat",
            createdAt: iso,
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S1", displayName: "Mayank", isYou: false),
            ],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 12, end: 18, text: "Yeah, I'll send you the benchmark link after lunch.", channel: .mic),
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 20, end: 24, text: "Sounds good, nice weather today.", channel: .mic),
                MeetingSegment(speakerId: "S1", speakerLabel: "Mayank", start: 26, end: 30, text: "I'll send you the Figma file too.", channel: .system),
            ]
        )

        let loops = AmbientOpenLoopStore.ingest(document: doc, youAliases: ["raj"], in: url)
        XCTAssertEqual(loops.count, 1)
        XCTAssertEqual(loops[0].withSpeaker, "Mayank")
        XCTAssertTrue(loops[0].text.contains("send you the benchmark link"))
        XCTAssertFalse(loops[0].completed)

        // Idempotent re-ingest
        let loops2 = AmbientOpenLoopStore.ingest(document: doc, youAliases: ["raj"], in: url)
        XCTAssertEqual(loops2.count, 1)

        // Privacy prune removes forgotten session immediately
        let pruned = AmbientOpenLoopStore.prune(sessionIds: ["amb-2"], in: url)
        XCTAssertTrue(pruned.isEmpty)
    }

    func testAgentContextBridgeWritesRollingWindowAndClearsOnPrivacyMute() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-agent-recent-\(UUID().uuidString.prefix(8)).md")
        defer { try? FileManager.default.removeItem(at: url) }

        let now = Date()
        let createdAt = now.addingTimeInterval(-30 * 60) // 30 minutes ago
        let iso = ISO8601DateFormatter().string(from: createdAt)
        let doc = MeetingTranscriptDocument(
            id: "amb-3",
            title: "Desk Brainstorm",
            createdAt: iso,
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 10, end: 20, text: "Old discussion 30 minutes ago.", channel: .mic),
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 25 * 60, end: 26 * 60, text: "Let's add knock detection on AirPods.", channel: .mic),
            ]
        )

        AmbientAgentContextBridge.updateRecentContext(from: doc, windowMinutes: 15, now: now, to: url)
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(content.contains("Old discussion"))
        XCTAssertTrue(content.contains("knock detection on AirPods"))

        AmbientAgentContextBridge.clear(at: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
