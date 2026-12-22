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

    func testTheTwoCopiesOfEachSharedFileAreTheSame() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for name in ["YapPromiseFilter.swift", "YapNoFollowFolder.swift"] {
            let mac = root.appendingPathComponent("native/Sources/yap-helper/PureYap/\(name)")
            let phone = root.appendingPathComponent("ios/YapCore/Sources/YapCore/PureYap/\(name)")
            XCTAssertEqual(
                try String(contentsOf: mac, encoding: .utf8), try String(contentsOf: phone, encoding: .utf8),
                "\(name): change one, copy it over the other")
        }
    }

    /// The extractor turns what the filter kept into a task. It must know every verb the filter does.
    func testEveryVerbOfTheFilterBecomesALoop() {
        XCTAssertEqual(loops(said("I'll forward the invoice to Alex.")), ["Forward the invoice to Alex"])
        XCTAssertGreaterThan(YapPromiseFilter.verbs.count, 40)
        for verb in YapPromiseFilter.verbs.sorted() {
            let task = verb.prefix(1).uppercased() + verb.dropFirst() + " the invoice to Alex"
            XCTAssertEqual(loops(said("I'll \(verb) the invoice to Alex.")), [task], verb)
        }
        for verb in YapPromiseFilter.sendingVerbs.sorted() {
            let task = verb.prefix(1).uppercased() + verb.dropFirst() + " the invoice to Alex"
            XCTAssertEqual(loops(said("I can \(verb) the invoice to Alex.")), [task], verb)
        }
        XCTAssertEqual(loops(said("I'll ask Alex if the deck is ready.")), ["Ask Alex if the deck is ready"])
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
            "I'll send the deck to Alex tomorrow, actually no.", "Maybe, I'll send the deck to Alex.",
            "I'll send the deck to Alex, maybe.", "I'll send the deck to Alex, but I won't.",
            "I'll send the deck to Alex, actually never mind.", "I'll send the deck to Alex, cancel that.",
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

// MARK: - The Saved Loops

/// No link is followed and nothing oversized is read, to the loops or the dismissed keys.
final class OpenLoopStoreSafetyTests: XCTestCase {
    private let manager = FileManager.default
    private var root: URL!
    private var folder: URL { root.appendingPathComponent("ambient") }
    private var outside: URL { root.appendingPathComponent("outside") }
    private var loop: AmbientOpenLoop {
        AmbientOpenLoop(
            id: "a", text: "Send the deck to Alex", withSpeaker: nil, sessionId: "s", sessionTitle: "Ambient", timestampSeconds: 5,
            createdAt: "2026-12-18T10:00:00Z", completed: false)
    }

    override func setUpWithError() throws {
        root = manager.temporaryDirectory.appendingPathComponent("yap-loop-links-\(UUID().uuidString)")
        for url in [folder, outside] { try manager.createDirectory(at: url, withIntermediateDirectories: true) }
    }

    override func tearDown() {
        try? manager.removeItem(at: root)
    }

    func testSavesInAFolderThatIsStillToBeMadeAndLeavesNothingElse() throws {
        let url = root.appendingPathComponent("new/deeper/loops.json")
        AmbientOpenLoopStore.save([loop], to: url)
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url), [loop])
        AmbientOpenLoopStore.delete(id: "a", in: url)
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url), [])
        XCTAssertEqual(AmbientOpenLoopStore.loadDismissedKeys(for: url), ["s::send the deck to alex"])
        XCTAssertEqual(
            Set(try manager.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)), ["loops.json", "loops.dismissed.json"])
        AmbientOpenLoopStore.prune(sessionIds: ["s"], in: url)
        XCTAssertFalse(manager.fileExists(atPath: AmbientOpenLoopStore.dismissedURL(for: url).path))
    }

    func testLoopsBehindALinkAreNeitherReadNorWritten() throws {
        let target = outside.appendingPathComponent("loops.json"), url = folder.appendingPathComponent("loops.json")
        AmbientOpenLoopStore.save([loop], to: target)
        let before = try Data(contentsOf: target)
        try manager.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url), [])
        AmbientOpenLoopStore.save([], to: url)
        XCTAssertEqual(try Data(contentsOf: target), before)
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: url.path), target.path)

        // Through a folder that is a link.
        let linked = root.appendingPathComponent("linked")
        try manager.createSymbolicLink(at: linked, withDestinationURL: outside)
        let through = linked.appendingPathComponent("loops.json")
        XCTAssertEqual(AmbientOpenLoopStore.load(from: through), [])
        AmbientOpenLoopStore.save([], to: through)
        AmbientOpenLoopStore.save([loop], to: linked.appendingPathComponent("new/loops.json"))
        XCTAssertEqual(try Data(contentsOf: target), before)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: outside.path), ["loops.json"])
    }

    func testADanglingLinkIsNotWrittenThrough() throws {
        let target = outside.appendingPathComponent("new.json"), url = folder.appendingPathComponent("loops.json")
        try manager.createSymbolicLink(at: url, withDestinationURL: target)
        AmbientOpenLoopStore.save([loop], to: url)
        XCTAssertFalse(manager.fileExists(atPath: target.path))
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: url.path), target.path)
    }

    func testDismissedKeysBehindALinkAreLeftAlone() throws {
        let url = folder.appendingPathComponent("loops.json"), target = outside.appendingPathComponent("keys.json")
        let before = Data(#"["s::send the deck to alex"]"#.utf8)
        try before.write(to: target)
        AmbientOpenLoopStore.save([loop], to: url)
        try manager.createSymbolicLink(at: AmbientOpenLoopStore.dismissedURL(for: url), withDestinationURL: target)
        XCTAssertEqual(AmbientOpenLoopStore.loadDismissedKeys(for: url), [])
        AmbientOpenLoopStore.delete(id: "a", in: url)
        // Heard again, it could be one that was dismissed: nobody can tell, so it is not added.
        let heard = MeetingTranscriptDocument(
            id: "s", title: "Ambient", createdAt: "2026-12-18T10:00:00Z", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)],
            segments: [MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 5, end: 9, text: "I'll send the deck to Alex.")])
        XCTAssertEqual(AmbientOpenLoopStore.ingest(document: heard, in: url), [])
        AmbientOpenLoopStore.prune(sessionIds: ["s"], in: url)
        XCTAssertEqual(try Data(contentsOf: target), before)
        try manager.removeItem(at: AmbientOpenLoopStore.dismissedURL(for: url))
        XCTAssertEqual(AmbientOpenLoopStore.ingest(document: heard, in: url).map(\.text), ["Send the deck to Alex"])
    }

    func testAFileThatIsTooLargeIsNeitherReadNorWrittenOver() throws {
        let url = folder.appendingPathComponent("loops.json")
        // Good JSON, so only its size can be what stops it.
        let large = try JSONEncoder().encode([loop]) + Data(repeating: 0x20, count: AmbientOpenLoopStore.maxFileBytes)
        try large.write(to: url)
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url), [])
        AmbientOpenLoopStore.save([loop], to: url)
        XCTAssertEqual(try Data(contentsOf: url).count, large.count)

        let keys = AmbientOpenLoopStore.dismissedURL(for: url)
        try (Data(#"["a::b"]"#.utf8) + Data(repeating: 0x20, count: AmbientOpenLoopStore.maxFileBytes)).write(to: keys)
        XCTAssertEqual(AmbientOpenLoopStore.loadDismissedKeys(for: url), [])
    }

    func testAPipeInItsPlaceHoldsNothingUp() {
        let url = folder.appendingPathComponent("loops.json")
        XCTAssertEqual(mkfifo(url.path, 0o600), 0)
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url), [])
        AmbientOpenLoopStore.save([loop], to: url)
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url), [])
    }
}
