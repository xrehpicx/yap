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
            Set(try manager.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)), ["loops.json", "loops.dismissed.json", ".loops.json.lock"])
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
        // The lock is the target's own, from when it was saved.
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: outside.path)), ["loops.json", ".loops.json.lock"])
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

// MARK: - Two Processes, One Store

/// `yap loops` changes the store while the app does. The other process here is a real one.
final class OpenLoopStoreLockTests: XCTestCase {
    private let manager = FileManager.default
    private var root: URL!
    private var url: URL { root.appendingPathComponent("loops.json") }

    override func setUpWithError() throws {
        root = manager.temporaryDirectory.appendingPathComponent("yap-loop-lock-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        AmbientOpenLoopStore.lockTimeout = YapNoFollowFolder.lockTimeout
        try? manager.removeItem(at: root)
    }

    private func loop(_ id: String, _ text: String, completed: Bool = false) -> AmbientOpenLoop {
        AmbientOpenLoop(
            id: id, text: text, withSpeaker: nil, sessionId: "s", sessionTitle: "Ambient", timestampSeconds: 5,
            createdAt: "2026-12-18T10:00:00Z", completed: completed)
    }

    private var heard: MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: "s2", title: "Ambient", createdAt: "2026-12-18T10:00:00Z", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)],
            segments: [MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 5, end: 9, text: "I'll send the invoice to Sam.")])
    }

    /// Another process that takes the store's lock and reads the store. Once told to go on it
    /// writes what it read back, with "Alex" made "Dana", and lets go. It gives up by itself after
    /// 20 seconds, so that a wait without an end fails the test and does not hang it.
    private func otherProcess(at url: URL? = nil) throws -> (process: Process, goOn: () -> Void) {
        let script = """
            use Fcntl ':flock'; $| = 1; $SIG{ALRM} = sub { exit 3 }; alarm 20;
            open(my $lock, '+>>', $ARGV[0]) or exit 1; flock($lock, LOCK_EX) or exit 1;
            open(my $in, '<', $ARGV[1]) or exit 1; local $/; my $text = <$in>; close $in;
            print "held\\n"; $/ = "\\n"; <STDIN>;
            $text =~ s/Alex/Dana/g; open(my $out, '>', "$ARGV[1].new") or exit 1; print $out $text; close $out;
            rename("$ARGV[1].new", $ARGV[1]) or exit 1;
            """
        let url = url ?? self.url
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", script, AmbientOpenLoopStore.lockURL(for: url).path, url.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        XCTAssertEqual(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self), "held\n")
        return (process, { try? input.fileHandleForWriting.write(contentsOf: Data("go\n".utf8)) })
    }

    func testNothingIsWrittenWhileAnotherProcessHoldsTheStore() throws {
        let kept = [loop("a", "Send the deck to Alex"), loop("b", "Book the flight", completed: true)]
        AmbientOpenLoopStore.save(kept, to: url)
        let before = try Data(contentsOf: url)
        AmbientOpenLoopStore.lockTimeout = 0.1
        let other = try otherProcess()
        defer { other.process.terminate() }

        AmbientOpenLoopStore.save([], to: url)
        XCTAssertEqual(AmbientOpenLoopStore.ingest(document: heard, in: url), kept)
        XCTAssertEqual(AmbientOpenLoopStore.setCompleted(id: "a", completed: true, in: url), kept)
        XCTAssertEqual(AmbientOpenLoopStore.delete(id: "a", in: url), kept)
        XCTAssertEqual(AmbientOpenLoopStore.dismissAllCompleted(in: url), kept)
        XCTAssertEqual(AmbientOpenLoopStore.prune(sessionIds: ["s"], in: url), kept)
        XCTAssertNil(AmbientOpenLoopStore.markSuggestedDone(id: "a", sessionId: "x", timestampSeconds: 1, quote: nil, in: url))
        XCTAssertNil(AmbientOpenLoopStore.applyResolvedText(
            id: "a", expectedText: "Send the deck to Alex", resolved: "Send the Q4 deck to Alex", in: url))
        XCTAssertNil(AmbientOpenLoopStore.setContextSummary(id: "a", summary: "Q4", in: url))

        XCTAssertTrue(other.process.isRunning, "it held the lock all along")
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertFalse(manager.fileExists(atPath: AmbientOpenLoopStore.dismissedURL(for: url).path))
    }

    func testAChangeWaitsForTheOtherProcessAndLosesNothing() throws {
        AmbientOpenLoopStore.save([loop("a", "Send the deck to Alex"), loop("b", "Book the flight")], to: url)
        AmbientOpenLoopStore.lockTimeout = 30
        let other = try otherProcess()
        // Without the lock the changes below are done before the other process writes over them.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1, execute: other.goOn)
        AmbientOpenLoopStore.setCompleted(id: "b", completed: true, in: url)
        AmbientOpenLoopStore.ingest(document: heard, in: url)
        other.process.waitUntilExit()
        XCTAssertEqual(other.process.terminationStatus, 0)

        let loops = AmbientOpenLoopStore.load(from: url)
        XCTAssertEqual(loops.map(\.text), ["Send the invoice to Sam", "Send the deck to Dana", "Book the flight"])
        XCTAssertEqual(loops.map(\.completed), [false, false, true])
    }

    /// The folder is renamed, and another put in its place, while a change waits for the lock. The
    /// change has the old folder's lock then, so the old folder is all it may read and write.
    func testAFolderPutInTheOldOnesPlaceIsNotWrittenThroughTheOldLock() throws {
        let folder = root.appendingPathComponent("ambient"), moved = root.appendingPathComponent("moved")
        let url = folder.appendingPathComponent("loops.json"), movedURL = moved.appendingPathComponent("loops.json")
        AmbientOpenLoopStore.save([loop("a", "Send the deck to Alex"), loop("b", "Book the flight")], to: url)
        AmbientOpenLoopStore.lockTimeout = 15
        let old = try otherProcess(at: url)
        defer { old.process.terminate() }

        let done = expectation(description: "changed")
        var result: [AmbientOpenLoop] = []
        DispatchQueue.global().async {
            result = AmbientOpenLoopStore.delete(id: "a", in: url)
            done.fulfill()
        }
        // It waits once it has the lock file open.
        let limit = Date().addingTimeInterval(10)
        while !isOpenHere(AmbientOpenLoopStore.lockURL(for: url)), Date() < limit { usleep(1000) }
        XCTAssertTrue(isOpenHere(AmbientOpenLoopStore.lockURL(for: url)))

        try manager.moveItem(at: folder, to: moved)
        AmbientOpenLoopStore.lockTimeout = YapNoFollowFolder.lockTimeout
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let theirs = try JSONEncoder().encode([loop("a", "Call Dana"), loop("c", "Pay the invoice")])
        try theirs.write(to: url)
        let new = try otherProcess(at: url)
        defer { new.process.terminate() }
        old.process.terminate()
        wait(for: [done], timeout: 60)

        XCTAssertTrue(new.process.isRunning, "it held the new folder's lock all along")
        XCTAssertEqual(try Data(contentsOf: url), theirs)
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: folder.path)), ["loops.json", ".loops.json.lock"])
        XCTAssertEqual(result.map(\.text), ["Book the flight"])
        XCTAssertEqual(AmbientOpenLoopStore.load(from: movedURL).map(\.text), ["Book the flight"])
        XCTAssertEqual(AmbientOpenLoopStore.loadDismissedKeys(for: movedURL), ["s::send the deck to alex"])
    }

    /// Whether this process, not another, has the file open.
    private func isOpenHere(_ url: URL) -> Bool {
        var file = stat()
        guard lstat(url.path, &file) == 0 else { return false }
        return (0..<getdtablesize()).contains { descriptor in
            var info = stat()
            return fstat(descriptor, &info) == 0 && info.st_dev == file.st_dev && info.st_ino == file.st_ino
        }
    }

    func testALockThatIsALinkStopsTheChange() throws {
        AmbientOpenLoopStore.save([loop("a", "Send the deck to Alex")], to: url)
        let lock = AmbientOpenLoopStore.lockURL(for: url), target = root.appendingPathComponent("elsewhere")
        try? manager.removeItem(at: lock)
        try manager.createSymbolicLink(at: lock, withDestinationURL: target)
        XCTAssertEqual(AmbientOpenLoopStore.delete(id: "a", in: url).map(\.id), ["a"])
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url).map(\.id), ["a"])
        XCTAssertFalse(manager.fileExists(atPath: target.path))
    }

    private func protectionClass(_ url: URL) -> Int32 {
        let file = open(url.path, O_RDONLY | O_CLOEXEC)
        defer { close(file) }
        return fcntl(file, F_GETPROTECTIONCLASS)
    }

    /// By a second name the lock could be the store itself, which would lose its protection.
    func testALockThatIsAnotherNameOfTheStoreStopsTheChange() throws {
        AmbientOpenLoopStore.save([loop("a", "Send the deck to Alex")], to: url)
        let file = open(url.path, O_RDWR | O_CLOEXEC)
        XCTAssertEqual(fcntl(file, F_SETPROTECTIONCLASS, YapNoFollowFolder.completeUnlessOpen), 0)
        close(file)
        let before = try Data(contentsOf: url), lock = AmbientOpenLoopStore.lockURL(for: url)
        XCTAssertEqual(protectionClass(url), YapNoFollowFolder.completeUnlessOpen, "or a change of it would not show")
        try manager.removeItem(at: lock)
        try manager.linkItem(at: url, to: lock)

        XCTAssertThrowsError(try YapNoFollowFolder(root, creating: false).holdingLock(lock.lastPathComponent) { XCTFail("ran without a lock") }) {
            XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .refused)
        }
        XCTAssertEqual(AmbientOpenLoopStore.delete(id: "a", in: url).map(\.id), ["a"])
        AmbientOpenLoopStore.save([], to: url)
        XCTAssertEqual(protectionClass(url), YapNoFollowFolder.completeUnlessOpen)
        XCTAssertEqual(try Data(contentsOf: url), before)

        try manager.removeItem(at: lock)
        XCTAssertEqual(AmbientOpenLoopStore.delete(id: "a", in: url), [])
    }

    func testALockWithSomethingInItStopsTheChange() throws {
        AmbientOpenLoopStore.save([loop("a", "Send the deck to Alex")], to: url)
        let lock = AmbientOpenLoopStore.lockURL(for: url)
        try Data("mine".utf8).write(to: lock)
        XCTAssertThrowsError(try YapNoFollowFolder(root, creating: false).holdingLock(lock.lastPathComponent) { XCTFail("ran without a lock") }) {
            XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .refused)
        }
        XCTAssertEqual(AmbientOpenLoopStore.delete(id: "a", in: url).map(\.id), ["a"])
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url).map(\.id), ["a"])
        XCTAssertEqual(try Data(contentsOf: lock), Data("mine".utf8))
    }

    func testANameThatReadsAsDotsOrNothingIsRefused() throws {
        for path in ["file:///tmp/%CC%81.", "file:///tmp/.%E2%80%8D.", "file:///tmp/%E2%80%8B.."] {
            XCTAssertNil(YapNoFollowFolder.checkedPath(try XCTUnwrap(URL(string: path))), path)
        }
        let opened = try YapNoFollowFolder(root, creating: false)
        for coded in ["%CC%81.", ".%E2%80%8D.", "%E2%80%8B..", ".%C2%AD.", "%EF%BB%BF.", "..%EF%B8%8F", "%E2%80%8B"] {
            let name = try XCTUnwrap(coded.removingPercentEncoding)
            XCTAssertThrowsError(try opened.replace(name, with: Data("1".utf8), maxBytes: 9, temporaryName: "t"), coded) {
                XCTAssertEqual($0 as? YapNoFollowFolder.Failure, .refused, coded)
            }
            for path in [coded, coded + "/loops.json"] {
                let url = try XCTUnwrap(URL(string: URL(fileURLWithPath: root.path, isDirectory: true).absoluteString + path), path)
                XCTAssertNil(YapNoFollowFolder.checkedPath(url), path)
                AmbientOpenLoopStore.save([loop("a", "Send the deck to Alex")], to: url)
            }
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), [])
    }

    /// The name is taken from the URL, so the URL has to be checked before it is taken apart.
    func testAURLThatHidesSomethingIsNotWritten() throws {
        let folder = root.absoluteString.hasSuffix("/") ? root.absoluteString : root.absoluteString + "/"
        for hidden in ["%00loops.json", "%FFloops.json", "a%2F..%2Floops.json", "a/../loops.json", "a/../%CC%81loops.json"] {
            let url = try XCTUnwrap(URL(string: folder + hidden), hidden)
            AmbientOpenLoopStore.save([loop("a", "Send the deck to Alex")], to: url)
            XCTAssertEqual(AmbientOpenLoopStore.load(from: url), [], hidden)
        }
        let above = try XCTUnwrap(URL(string: "../loops.json", relativeTo: URL(string: folder + "a/")))
        AmbientOpenLoopStore.save([loop("a", "Send the deck to Alex")], to: above)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), [])
    }
}
