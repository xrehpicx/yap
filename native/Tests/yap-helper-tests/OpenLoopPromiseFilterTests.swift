import Foundation
import XCTest

@testable import yap_helper

/// What becomes an open loop on the Mac. The rules are `YapPromiseFilter`'s, which YapCore's
/// tests cover sentence by sentence. Here: that the extractor follows them.
final class OpenLoopPromiseFilterTests: XCTestCase {
    private func document(_ segments: [MeetingSegment]) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: "amb-filter", title: "Ambient", createdAt: "2026-12-20T10:00:00Z", captureMode: .singleMic,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "S1", displayName: "Alex"),
            ],
            segments: segments)
    }

    private func said(
        _ text: String, by speaker: String = "YOU", at start: Double = 10, seconds: Double = 5,
        timed: Bool = false, isOverlap: Bool = false
    ) -> MeetingSegment {
        let tokens = text.split(separator: " ").map(String.init)
        let step = seconds / Double(tokens.count)
        let words = tokens.enumerated().map {
            MeetingWord(text: $1, start: start + Double($0) * step, end: start + Double($0 + 1) * step, speakerId: speaker)
        }
        return MeetingSegment(
            speakerId: speaker, speakerLabel: speaker, start: start, end: start + seconds, text: text,
            words: timed ? words : [], isOverlap: isOverlap)
    }

    private func loops(_ segments: MeetingSegment...) -> [String] {
        AmbientOpenLoopStore.extract(from: document(segments)).map(\.text)
    }

    func testTheTwoCopiesOfTheFilterAreTheSame() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let mac = root.appendingPathComponent("native/Sources/yap-helper/PureYap/YapPromiseFilter.swift")
        let phone = root.appendingPathComponent("ios/YapCore/Sources/YapCore/PureYap/YapPromiseFilter.swift")
        XCTAssertEqual(
            try String(contentsOf: mac, encoding: .utf8), try String(contentsOf: phone, encoding: .utf8),
            "change one, copy it over the other")
    }

    func testKeepsPromisesWithAPersonADateOrADeliverable() {
        let kept = [
            ("I'll send the deck to Alex.", "Send the deck to Alex"),
            ("I will review the contract tomorrow.", "Review the contract tomorrow"),
            ("I'm going to fix the build tonight.", "Fix the build tonight"),
            ("I'm gonna call Alex after lunch.", "Call Alex after lunch"),
            ("Let me check the deploy logs before Friday.", "Check the deploy logs before Friday"),
            ("I can send you the invoice.", "Send you the invoice"),
            ("I'll get back to Alex about the pricing.", "Get back to Alex about the pricing"),
            ("Okay, I'll go ahead and merge Build 12.", "Merge Build 12"),
        ]
        for (spoken, task) in kept {
            XCTAssertEqual(loops(said(spoken)), [task], spoken)
        }
    }

    func testLeavesOutRemarksQuestionsHypotheticalsAndOtherPeople() {
        for spoken in [
            // Casual, with nothing to hold anyone to.
            "I'll check it later.", "Let me check the weather.", "I'll order lunch.", "I'll check the printer.",
            "Let me test this real quick.", "I'll send it over.", "I can check that.", "I'll get back to you.",
            // Not a promise: a duty, a wish, a reminder.
            "I need to call the bank on Monday.", "I should send the deck to Alex.", "We need to fix the build today.",
            // Asked, imagined, hedged, or called off.
            "Should I send the deck to Alex?", "If I get time I'll send the deck to Alex.",
            "Maybe I'll send the deck to Alex tomorrow.", "I'll maybe book the flight tomorrow.",
            "I'll send the deck to Alex if they ask.", "I don't think I'll finish the report tomorrow.",
            "I'll send the deck to Alex tomorrow, actually no.",
            // Somebody else's words.
            "He'll send the deck to Alex tomorrow.", "Alex will send the invoice tomorrow.",
            "She said I'll send the deck to Alex tomorrow.", "They're like I'll fix the build tonight.",
        ] {
            XCTAssertEqual(loops(said(spoken)), [], spoken)
        }
        XCTAssertEqual(loops(said("I'll send the deck to Alex tomorrow.", by: "S1")), [], "Alex's promise is not yours")
    }

    func testTwoPromisesInOneBreathAreTwoLoops() {
        XCTAssertEqual(
            loops(said("I'll send the deck to Alex and I'll book the flight tomorrow.")),
            ["Send the deck to Alex", "Book the flight tomorrow"])
    }

    func testPromisesSaidOverSomebodyElseAreLeftOut() {
        let promise = "I'll send the deck to Alex tomorrow."
        // Without word times there is only the flag on the turn.
        XCTAssertEqual(loops(said(promise, isOverlap: true)), [])
        // Alex talks over the whole promise.
        XCTAssertEqual(loops(said(promise, timed: true), said("no wait the other one", by: "S1", at: 10, seconds: 5)), [])
        // Words the recognizer flagged itself.
        var flagged = said(promise, timed: true)
        for index in 0..<3 { flagged.words[index].isOverlap = true }
        XCTAssertEqual(loops(flagged), [])
    }

    func testTalkElsewhereInTheTurnDoesNotLoseThePromise() {
        // Eighteen words over eighteen seconds: the promise is the last seven.
        let turn = said(
            "So the numbers look fine to me and nothing else is open. I'll send the deck to Alex tomorrow.",
            seconds: 18, timed: true, isOverlap: true)
        XCTAssertEqual(loops(turn, said("yeah agreed", by: "S1", at: 12, seconds: 2)), ["Send the deck to Alex tomorrow"])
        // A quick "mhm" on the last word is not cross-talk either.
        XCTAssertEqual(loops(turn, said("mhm", by: "S1", at: 27.7, seconds: 0.4)), ["Send the deck to Alex tomorrow"])
        XCTAssertEqual(loops(turn, said("no send it to Sam", by: "S1", at: 23, seconds: 3)), [])
    }

    /// Judging saved loops by the new rules would delete what people still have open.
    func testLoopsThatAreAlreadySavedStay() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yap-loops-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        func saved(_ id: String, _ text: String) -> AmbientOpenLoop {
            AmbientOpenLoop(
                id: id, text: text, withSpeaker: nil, sessionId: "old", sessionTitle: "Ambient", timestampSeconds: 5,
                createdAt: "2026-12-18T10:00:00Z", completed: false)
        }
        AmbientOpenLoopStore.save([saved("a", "Check the printer"), saved("b", "I need to call the bank")], to: url)
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url).map(\.text), ["Check the printer", "Call the bank"])
        AmbientOpenLoopStore.ingest(document: document([said("I'll order lunch.")]), in: url)
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url).map(\.id), ["a", "b"])
    }
}
