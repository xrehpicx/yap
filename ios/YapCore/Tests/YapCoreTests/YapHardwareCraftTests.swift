import XCTest
@testable import YapCore

/// Song stamps, head gestures, the whiteboard diff, the bedside deck and audio postcards.
final class YapHardwareCraftTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_790_000_000)

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    /// `value` as JSON with `changes` made to it, read back.
    private func reread<T: Codable>(_ value: T, changing changes: [String: Any]) throws -> T {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        changes.forEach { json[$0] = $1 }
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: json))
    }

    // MARK: - Song Stamps

    private let allowed = YapMusicStampPolicy(isOptedIn: true)
    private let song = YapSongMatch(title: "Nightcall", artist: "Kavinsky", album: "OutRun")

    private func span(_ at: TimeInterval, music: Double = 8, confidence: Double = 0.9) -> YapMusicDetectionSpan {
        YapMusicDetectionSpan(
            musicConfidence: confidence, continuousMusicSeconds: music,
            detectedAt: base.addingTimeInterval(at), offsetSeconds: at
        )
    }

    private func lookup(
        _ coordinator: inout YapMusicStampCoordinator, at: TimeInterval, line: UInt = #line
    ) throws -> YapMusicStampCoordinator.Lookup {
        guard case .lookUp(let lookup) = coordinator.consider(span(at), policy: allowed) else {
            XCTFail("No lookup at \(at)", line: line)
            throw CancellationError()
        }
        return lookup
    }

    func testSongStampsAreOffUntilTurnedOn() {
        var coordinator = YapMusicStampCoordinator()
        XCTAssertEqual(coordinator.consider(span(0), policy: YapMusicStampPolicy()), .hold(.notOptedIn))
        XCTAssertNil(coordinator.lastLookupAt)
    }

    func testPrivacyLockBlocksALookupEvenWhenOptedIn() {
        var coordinator = YapMusicStampCoordinator()
        let locked = YapMusicStampPolicy(isOptedIn: true, isPrivacyLocked: true)
        XCTAssertEqual(coordinator.consider(span(0), policy: locked), .hold(.privacyLock))
        XCTAssertNil(coordinator.lastLookupAt)
        XCTAssertNil(coordinator.pending)
    }

    func testMusicHasToLastFiveSeconds() {
        var coordinator = YapMusicStampCoordinator()
        XCTAssertEqual(coordinator.consider(span(0, music: 4.99), policy: allowed), .hold(.tooShort))
        XCTAssertEqual(coordinator.consider(span(0, music: .nan), policy: allowed), .hold(.tooShort))
        guard case .lookUp = coordinator.consider(span(1, music: 5), policy: allowed) else {
            return XCTFail("Five seconds is enough")
        }
    }

    func testUnsureMusicIsNotLookedUp() {
        var coordinator = YapMusicStampCoordinator()
        XCTAssertEqual(coordinator.consider(span(0, confidence: 0.2), policy: allowed), .hold(.notMusic))
        XCTAssertEqual(coordinator.consider(span(0, confidence: .nan), policy: allowed), .hold(.notMusic))
    }

    func testOneLookupInNinetySeconds() throws {
        var coordinator = YapMusicStampCoordinator()
        let first = try lookup(&coordinator, at: 0)
        XCTAssertEqual(coordinator.consider(span(1), policy: allowed), .hold(.lookupUnderWay))
        // One that found nothing cools down like any other.
        XCTAssertEqual(coordinator.finish(first.id, match: nil, policy: allowed), .noMatch)
        XCTAssertEqual(coordinator.consider(span(89.9), policy: allowed), .hold(.coolingDown))
        _ = try lookup(&coordinator, at: 90)
    }

    func testTheCooldownOutlivesTheCoordinatorAndACancelledLookup() throws {
        var reopened = YapMusicStampCoordinator(lastLookupAt: base)
        XCTAssertEqual(reopened.consider(span(30), policy: allowed), .hold(.coolingDown))
        let first = try lookup(&reopened, at: 100)
        reopened.cancelPending()
        XCTAssertEqual(reopened.consider(span(120), policy: allowed), .hold(.coolingDown))
        XCTAssertEqual(reopened.finish(first.id, match: song, policy: allowed), .discarded(.stale))
    }

    func testAClockSetBackDoesNotHoldLookupsUp() throws {
        var coordinator = YapMusicStampCoordinator(lastLookupAt: base.addingTimeInterval(3_600))
        _ = try lookup(&coordinator, at: 0)
    }

    func testAnAnswerUnderPrivacyLockIsThrownAway() throws {
        var coordinator = YapMusicStampCoordinator()
        let first = try lookup(&coordinator, at: 0)
        let locked = YapMusicStampPolicy(isOptedIn: true, isPrivacyLocked: true)
        XCTAssertEqual(coordinator.finish(first.id, match: song, policy: locked), .discarded(.privacyLock))
        XCTAssertTrue(coordinator.recentCards.isEmpty)
        // The lock coming on and going off again while it runs does not bring it back.
        let second = try lookup(&coordinator, at: 100)
        _ = coordinator.consider(span(101), policy: locked)
        XCTAssertEqual(coordinator.finish(second.id, match: song, policy: allowed), .discarded(.stale))
    }

    func testTheSameSongIsStampedOnceInFifteenMinutes() throws {
        var coordinator = YapMusicStampCoordinator()
        let first = try lookup(&coordinator, at: 0)
        guard case .stamped(let card) = coordinator.finish(first.id, match: song, policy: allowed) else {
            return XCTFail("Not stamped")
        }
        XCTAssertEqual(card.stampedAt, base)

        // Another song in between does not make the first one new.
        let other = try lookup(&coordinator, at: 200)
        let interlude = YapSongMatch(title: "Odd Look", artist: "Kavinsky")
        guard case .stamped = coordinator.finish(other.id, match: interlude, policy: allowed) else {
            return XCTFail("Not stamped")
        }
        let again = try lookup(&coordinator, at: 899)
        let shouted = YapSongMatch(title: "NIGHTCALL ", artist: "Kavinsky", album: "Nightcall - Single")
        XCTAssertEqual(coordinator.finish(again.id, match: shouted, policy: allowed), .duplicate(of: card))

        let later = try lookup(&coordinator, at: 1_000)
        guard case .stamped = coordinator.finish(later.id, match: song, policy: allowed) else {
            return XCTFail("Fifteen minutes on, it is stamped again")
        }
    }

    func testCardLinks() throws {
        let card = try XCTUnwrap(YapSongStampCard(
            title: "What's Up?", artist: "AC/DC & Co",
            appleMusicURL: URL(string: "https://music.apple.com/us/album/1?i=2"), stampedAt: base
        ))
        XCTAssertEqual(card.appleMusicURL?.host, "music.apple.com")
        XCTAssertEqual(
            card.spotifySearchURL?.absoluteString,
            "https://open.spotify.com/search/What%27s%20Up%3F%20AC%2FDC%20%26%20Co"
        )
        for bad in ["http://music.apple.com/1", "https://music.apple.com.evil.example/1", "javascript:alert(1)"] {
            let card = YapSongStampCard(title: "A", artist: "B", appleMusicURL: URL(string: bad), stampedAt: base)
            XCTAssertNotNil(card)
            XCTAssertNil(card?.appleMusicURL, bad)
        }
        XCTAssertNil(YapSongStampCard(title: "  ", artist: "B", stampedAt: base))
        XCTAssertEqual(try roundTrip(card), card)
        XCTAssertNil(try reread(card, changing: ["appleMusicURL": "https://evil.example"]).appleMusicURL)
    }

    func testACardIsPlacedInTheMomentItWasHeardIn() throws {
        let turn = YapTranscriptTurn(speaker: "Maya", text: "Turn this one up please", timestamp: base, source: .ambient)
        let later = YapTranscriptTurn(
            speaker: "Maya", text: "I love this song", timestamp: base.addingTimeInterval(60), source: .ambient
        )
        let episode = YapAmbientTimeline.episode(of: [turn, later])
        func card(_ at: TimeInterval) throws -> YapSongStampCard {
            try XCTUnwrap(YapSongStampCard(
                title: "Nightcall", artist: "Kavinsky", stampedAt: base.addingTimeInterval(at), offsetSeconds: 700
            ))
        }
        let cards = [try card(900), try card(30), try card(-60)]
        let placed = YapSongStampTimeline.place(cards, in: [episode])
        XCTAssertEqual(placed.map(\.episodeID), [episode.id, episode.id, nil])
        XCTAssertEqual(placed.map(\.offsetSeconds), [0, 30, 700])
        XCTAssertEqual(placed[1].id, "song-" + cards[1].id.uuidString)
        XCTAssertEqual(cards[1].dayKey(calendar: utc), YapVibesDates.dayKey(for: base, calendar: utc))
    }

    // MARK: - Head Gestures

    /// Drives a controller with 50 samples a second.
    private struct Head {
        var controller = YapHeadGestureController()
        var now: TimeInterval = 100
        var events: [YapHeadGestureEvent] = []

        mutating func move(_ seconds: Double, _ speeds: (Double) -> (pitch: Double, yaw: Double)) {
            for step in 0..<Int((seconds * 50).rounded()) {
                now += 0.02
                let speed = speeds(Double(step) * 0.02)
                let sample = YapHeadMotionSample(
                    pitchRadPerSec: speed.pitch, yawRadPerSec: speed.yaw, timestamp: now
                )
                if let event = controller.process(sample) { events.append(event) }
            }
        }

        mutating func rest(_ seconds: Double = 0.4) {
            move(seconds) { _ in (0.03, -0.02) }
        }

        /// `swings` half waves at 2 Hz.
        mutating func swing(_ swings: Int, pitch: Double, yaw: Double) {
            move(Double(swings) * 0.25) { time in
                (pitch * sin(time * 4 * .pi), yaw * sin(time * 4 * .pi))
            }
        }

        mutating func nod() { swing(4, pitch: 1.8, yaw: 0.2) }
        mutating func shake() { swing(4, pitch: 0.2, yaw: 2.2) }
    }

    func testANodIsYesToEveryPromptAndAShakeIsNo() {
        for prompt in YapHeadGesturePrompt.allCases {
            var head = Head()
            let id = head.controller.open(prompt, at: head.now)
            head.rest()
            head.nod()
            head.rest()
            XCTAssertEqual(head.events.map(\.gesture), [.nod])
            XCTAssertEqual(head.events.first?.answer, .yes)
            XCTAssertEqual(head.events.first?.prompt, prompt)
            XCTAssertEqual(head.events.first?.promptID, id)
            XCTAssertNil(head.controller.activePrompt, "One prompt gets one answer")

            head = Head()
            head.controller.open(prompt, at: head.now)
            head.rest()
            head.shake()
            head.rest()
            XCTAssertEqual(head.events.map(\.gesture), [.shake])
            XCTAssertEqual(head.events.first?.answer, .no)
        }
    }

    func testNothingIsReadWithNoPromptOpen() {
        var head = Head()
        let untouched = head.controller
        head.rest()
        head.nod()
        head.rest()
        head.shake()
        head.rest()
        XCTAssertTrue(head.events.isEmpty)
        XCTAssertEqual(head.controller, untouched, "Samples are thrown away, not kept for later")
    }

    func testNoddingToMusicWhileAPromptOpensIsNoAnswer() {
        var head = Head()
        head.swing(8, pitch: 1.8, yaw: 0.2)
        head.controller.open(.confirmMakimaAction, at: head.now)
        head.swing(24, pitch: 1.8, yaw: 0.2)
        head.rest()
        XCTAssertTrue(head.events.isEmpty)
        // Having come to rest, the same head can answer.
        head.nod()
        head.rest()
        XCTAssertEqual(head.events.map(\.gesture), [.nod])
    }

    func testALongRunOfNodsFromRestIsNoAnswer() {
        var head = Head()
        head.controller.open(.confirmMakimaAction, at: head.now)
        head.rest()
        head.swing(20, pitch: 1.8, yaw: 0.2)
        head.rest()
        XCTAssertTrue(head.events.isEmpty)
    }

    func testOtherMovementsAreNoAnswer() {
        let movements: [(String, (inout Head) -> Void)] = [
            ("a glance down and back", { $0.swing(2, pitch: 2, yaw: 0.1) }),
            ("a look to the side and back", { $0.swing(2, pitch: 0.1, yaw: 2) }),
            ("a roll", { $0.swing(4, pitch: 1.6, yaw: 1.5) }),
            ("small movements", { $0.swing(6, pitch: 0.5, yaw: 0.4) }),
            ("a knock", { $0.move(0.04) { _ in (6, 0) } }),
        ]
        for (name, move) in movements {
            var head = Head()
            head.controller.open(.confirmOpenLoopReminder, at: head.now)
            head.rest()
            move(&head)
            head.rest()
            XCTAssertTrue(head.events.isEmpty, name)
        }
    }

    func testAPromptStopsListeningWhenItRunsOutOrIsClosed() {
        var head = Head()
        head.controller.open(.dismissANCAlert, at: head.now, for: 2)
        head.rest(2.5)
        head.nod()
        head.rest()
        XCTAssertNil(head.controller.activePrompt)
        head.controller.open(.dismissANCAlert, at: head.now)
        head.rest()
        head.nod()
        head.controller.close()
        head.rest()
        XCTAssertTrue(head.events.isEmpty)
    }

    func testTheNextPromptIsNotAnsweredByTheSameNod() {
        var head = Head()
        head.controller.open(.dismissANCAlert, at: head.now)
        head.rest()
        head.nod()
        head.rest(0.26)
        XCTAssertEqual(head.events.count, 1)
        head.controller.open(.cancelDictation, at: head.now)
        head.nod()
        head.rest(0.3)
        XCTAssertEqual(head.events.count, 1, "Still cooling down")
        head.rest(1)
        head.nod()
        head.rest()
        XCTAssertEqual(head.events.map(\.prompt), [.dismissANCAlert, .cancelDictation])
    }

    func testBrokenSamplesAreSkippedAndAGapStartsOver() {
        var head = Head()
        head.controller.open(.confirmMakimaAction, at: head.now)
        head.rest()
        head.swing(2, pitch: 1.8, yaw: 0.1)
        for sample in [
            YapHeadMotionSample(pitchRadPerSec: .nan, yawRadPerSec: 0, timestamp: head.now + 0.001),
            YapHeadMotionSample(pitchRadPerSec: 9, yawRadPerSec: .infinity, timestamp: head.now + 0.002),
            YapHeadMotionSample(pitchRadPerSec: 9, yawRadPerSec: 9, timestamp: 1),
        ] {
            XCTAssertNil(head.controller.process(sample))
        }
        var unbroken = head
        unbroken.swing(2, pitch: 1.8, yaw: 0.1)
        unbroken.rest()
        XCTAssertEqual(unbroken.events.map(\.gesture), [.nod])
        // AirPods out and in again: half a nod before and half after is not one.
        head.now += 1
        head.swing(2, pitch: 1.8, yaw: 0.1)
        head.rest()
        XCTAssertTrue(head.events.isEmpty)
    }

    // MARK: - Whiteboard

    /// Ordinary English for these tests, whatever word list the system has.
    private let everyday: (String) -> Bool = { word in
        [
            "ship", "beta", "launch", "plan", "budget", "owner", "ask", "about", "stripe", "maya", "to", "the", "move",
            "review", "with", "follow", "up", "risks", "hire", "designer", "goals", "on", "use", "for", "press", "mail",
        ].contains(word.lowercased())
    }

    private func diff(_ before: [String], _ after: [String]) -> YapWhiteboardDiff {
        YapWhiteboardDiffEngine.diff(beforeLines: before, afterLines: after, isEveryday: everyday)
    }

    func testReadingJitterIsNoChange() {
        let before = ["• Launch plan:", "Ship  beta, Friday", "Road map", "Budget: $1,000", "Don’t slip", "---"]
        let after = ["- launch plan", "Ship beta Friday.", "Roadmap", "* Budget $1000", "", "Don't slip!"]
        let result = diff(before, after)
        XCTAssertEqual(result, YapWhiteboardDiff())
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(result.summary, "No changes")
    }

    func testNumbersAreNotJitter() {
        for (before, after) in [
            ("Latency 1.5 s", "Latency 15 s"), ("Growth 5%", "Growth -5%"), ("Budget $5", "Budget $6"),
            ("Room 1 2", "Room 12"), ("Load < 5", "Load > 5"),
        ] {
            XCTAssertEqual(
                diff([before], [after]).modifiedPairs, [YapWhiteboardModification(before: before, after: after)]
            )
        }
    }

    func testMinuteTenAgainstMinuteFifty() {
        let result = diff(
            ["Launch plan", "Owner: Sam", "Budget 40k", "Old idea nobody liked"],
            ["Budget 60k", "Launch plan", "Owner: Sam", "Hire designer", "Risks", "Press on Monday", "Goals"]
        )
        XCTAssertEqual(result.addedLines, ["Hire designer", "Risks", "Press on Monday", "Goals"])
        XCTAssertEqual(result.removedLines, ["Old idea nobody liked"])
        XCTAssertEqual(result.modifiedPairs, [YapWhiteboardModification(before: "Budget 40k", after: "Budget 60k")])
        XCTAssertEqual(result.summary, "+4 additions, 1 updated, 1 removed")
        XCTAssertEqual(
            diff(["Budget 40k"], ["Budget 60k", "Risks", "Goals", "Hire designer", "Press"]).summary,
            "+4 additions, 1 updated"
        )
        XCTAssertEqual(diff([], ["Risks"]).summary, "+1 addition")
    }

    func testALineThatGrewIsUpdatedAndARepeatedLineIsCounted() {
        XCTAssertEqual(diff(["Launch plan"], ["Launch plan: beta Friday, press on Monday"]).summary, "1 updated")
        XCTAssertEqual(diff(["Risks"], ["Risks", "Risks"]).addedLines, ["Risks"])
        // The nearest of two likely lines, and each used once.
        let result = diff(["Phase 1", "Phase 2"], ["Phase 1", "Phase 3", "Phase 4"])
        XCTAssertEqual(result.modifiedPairs, [YapWhiteboardModification(before: "Phase 2", after: "Phase 3")])
        XCTAssertEqual(result.addedLines, ["Phase 4"])
    }

    func testOnlyNewNamesAndTermsGoToHeard() {
        let result = diff(
            ["Move to Kubernetes", "GPT-4 for beta"],
            [
                "Move to Kubemetes", "GPT-4 for beta", "Ask Maya about Stripe", "Launch Plan", "Use gRPC, C++ and K8s",
                "GPT-5 on Friday", "Follow-Up with Postgres", "Mail sam@example.com", "Q3 budget 5pm TODO",
                "Postgres's review",
            ]
        )
        XCTAssertEqual(result.newHeardTerms, ["Maya", "Stripe", "gRPC", "C++", "K8s", "GPT-5", "Postgres"])
    }

    func testAShoutedBoardIsNotAllTerms() {
        XCTAssertEqual(diff([], ["SHIP THE BETA", "MOVE TO KAFKA"]).newHeardTerms, ["KAFKA"])
        let withoutList = YapWhiteboardDiffEngine.diff(
            beforeLines: [], afterLines: ["Launch Plan", "Try ShazamKit"], isEveryday: nil
        )
        XCTAssertEqual(withoutList.newHeardTerms, ["ShazamKit"])
    }

    /// The processor time `work` took on this thread, in seconds: a busy Mac does not add to
    /// it, as it does to the time on the clock.
    private func processorSeconds(_ work: () -> Void) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        work()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
    }

    func testAHugeLineWithoutSpacesIsNotComparedByItsLetters() {
        var result = YapWhiteboardDiff()
        let (before, after) = (String(repeating: "a", count: 20_000), String(repeating: "a", count: 19_999) + "b")
        XCTAssertLessThan(processorSeconds { result = diff([before], [after]) }, 3)
        XCTAssertEqual(result, YapWhiteboardDiff(addedLines: [after], removedLines: [before]))
    }

    func testAHugeWordIsReadOnceAndNotForEveryLine() {
        let huge = String(repeating: "a", count: 20_000)
        let lines = (0..<20_000).map { "w\($0)" }
        var result = YapWhiteboardDiff()
        let forward = processorSeconds { result = diff([huge], lines) }
        XCTAssertEqual(result.summary, "+20000 additions, 1 removed")
        let backward = processorSeconds { result = diff(lines, [huge]) }
        XCTAssertEqual(result.summary, "+1 addition, 20000 removed")
        XCTAssertLessThan(forward, 0.1)
        XCTAssertLessThan(backward, 0.1)

        // Small enough to be read as a board, and with every line compared with the word.
        let fewer = Array(lines.prefix(12_000))
        XCTAssertLessThan(huge.utf8.count + fewer.reduce(0) { $0 + $1.utf8.count }, YapWhiteboardDiffEngine.boardLimit)
        let reading = processorSeconds { _ = diff([], fewer) }
        let comparing = processorSeconds { result = diff([huge], fewer) }
        XCTAssertEqual(result.summary, "+12000 additions, 1 removed")
        XCTAssertLessThan(comparing - reading, 0.5)
    }

    func testMoreTextThanABoardHoldsIsComparedAsItWasRead() {
        let filler = String(repeating: "a", count: YapWhiteboardDiffEngine.boardLimit)
        let before = [filler, "Launch plan", "Budget 40k", "---", "Risks", "Risks"]
        let after = ["Risks", filler, "Budget 60k", "Launch plan", "Try ShazamKit", ""]
        XCTAssertEqual(diff(before, after), YapWhiteboardDiff(
            addedLines: ["Budget 60k", "Try ShazamKit"], removedLines: ["Budget 40k", "Risks"]
        ))
        XCTAssertEqual(diff(Array(before.dropFirst()), ["Budget 60k"]).modifiedPairs.count, 1)
    }

    func testHugeLinesAreComparedByTheirWords() {
        let words = (0..<4_000).map { "w\($0)" }
        let (before, after) = (words.joined(separator: " "), words.reversed().joined(separator: " "))
        XCTAssertGreaterThan(before.count, 20_000)
        var result = YapWhiteboardDiff()
        XCTAssertLessThan(processorSeconds { result = diff([before], [after]) }, 3)
        XCTAssertEqual(result, YapWhiteboardDiff(modifiedPairs: [YapWhiteboardModification(before: before, after: after)]))
        // A word counts as often as it is on both: one "go" of many is not a line in common.
        let repeated = Array(repeating: "go", count: 200).joined(separator: " ")
        let once = "go " + (0..<199).map { "x\($0)" }.joined(separator: " ")
        XCTAssertEqual(diff([repeated], [once]).summary, "+1 addition, 1 removed")
    }

    func testAManyLinedBoardOfLongLinesIsBounded() {
        // Each line is short enough to compare by its letters; all of them together are not.
        let before = (0..<100).map { line in (0..<20).map { "line\(line)word\($0)" }.joined(separator: " ") }
        let after = before.map { $0 + " changed" }.map { $0.replacingOccurrences(of: "word7 ", with: "word7 now ") }
        var result = YapWhiteboardDiff()
        XCTAssertLessThan(processorSeconds { result = diff(before, after) }, 5)
        XCTAssertEqual(result.summary, "100 updated")
        XCTAssertEqual(result.modifiedPairs.map(\.before), before)
    }

    func testTermsOfAHugeBoardAreBounded() {
        let before = (0..<3_000).map { "Known\($0)x" }.joined(separator: " ")
        let after = (0..<3_000).map { "Fresh\($0)y" }.joined(separator: " ")
        var result = YapWhiteboardDiff()
        XCTAssertLessThan(processorSeconds { result = diff([before], [after]) }, 5)
        XCTAssertEqual(result.newHeardTerms.first, "Fresh0y")
        XCTAssertLessThan(result.newHeardTerms.count, 3_000)
        // A key or a hash is not a word.
        XCTAssertEqual(diff([], ["Use K" + String(repeating: "8", count: 20_000)]).newHeardTerms, [])
    }

    func testAMillionLinesOfHistoryAreNotAllRead() throws {
        // The oldest first. Kafka was there lately, and Redis a million lines ago.
        let history = ["Use Redis"] + (0..<1_000_000).map { "Known\($0)x" } + ["Use Kafka"]
        let after = ["Goals", "Use Kafka", "Use Redis", "Use Postgres"]
        var result = YapWhiteboardDiff()
        let comparing = processorSeconds {
            result = YapWhiteboardDiffEngine.diff(
                beforeLines: ["Goals"], afterLines: after, earlierLines: history, isEveryday: everyday
            )
        }
        XCTAssertLessThan(comparing, 0.25)
        XCTAssertEqual(result.newHeardTerms, ["Redis", "Postgres"])

        // The same from the meeting's snaps, which hold the history.
        let timeline = YapWhiteboardTimeline(snaps: [history, ["Goals"], after].enumerated().map { index, lines in
            YapWhiteboardSnap(capturedAt: base.addingTimeInterval(Double(index) * 60), lines: lines)
        })
        var step: YapWhiteboardDiff?
        XCTAssertLessThan(processorSeconds { step = timeline.diff(from: 1, to: 2, isEveryday: everyday) }, 0.25)
        XCTAssertEqual(step, result)

        // And for the terms alone, whoever asks.
        let asking = processorSeconds {
            _ = YapWhiteboardDiffEngine.heardTerms(in: history, knownFrom: history, isEveryday: everyday)
        }
        XCTAssertLessThan(asking, 2)
    }

    func testAHugeLineOfHistoryIsPassedOver() {
        let huge = String(repeating: "Known ", count: 1_000_000)
        var result = YapWhiteboardDiff()
        let comparing = processorSeconds {
            result = YapWhiteboardDiffEngine.diff(
                beforeLines: [], afterLines: ["Use Kafka", "Use Postgres"], earlierLines: ["Use Kafka", huge],
                isEveryday: everyday
            )
        }
        XCTAssertLessThan(comparing, 0.25)
        XCTAssertEqual(result.newHeardTerms, ["Postgres"])
    }

    func testOneDiffGivesHeardOnlySoManyTerms() {
        let terms = diff([], (0..<5_000).map { "K\($0)x" }).newHeardTerms
        XCTAssertEqual(terms.first, "K0x")
        XCTAssertLessThanOrEqual(terms.count, 200)
        // Lines with nothing on them are counted too.
        let empty = [String](repeating: "", count: 1_000_000)
        XCTAssertEqual(diff(empty, ["Use Kafka"]).newHeardTerms, [])
    }

    func testSnapsAreNumberedInTheOrderTheyWereTaken() throws {
        func snap(_ minute: Double, _ lines: [String]) -> YapWhiteboardSnap {
            YapWhiteboardSnap(capturedAt: base.addingTimeInterval(minute * 60), lines: lines)
        }
        let timeline = YapWhiteboardTimeline(snaps: [
            snap(50, ["Launch plan", "Kafka"]), snap(10, ["Launch plan", "Use Kafka"]), snap(30, ["Launch plan"]),
        ])
        XCTAssertEqual(timeline.snaps.map(\.snapIndex), [0, 1, 2])
        XCTAssertEqual(timeline.snaps.map(\.capturedAt), timeline.snaps.map(\.capturedAt).sorted())
        XCTAssertEqual(timeline.steps(isEveryday: everyday).map(\.summary), ["1 removed", "+1 addition"])
        // Wiped and written again: Kafka was on the board at minute 10.
        XCTAssertEqual(timeline.steps(isEveryday: everyday).last?.newHeardTerms, [])
        let whole = timeline.diff(fromMinute: 10, toMinute: 50, meetingStart: base, isEveryday: everyday)
        XCTAssertEqual(whole, timeline.overall(isEveryday: everyday))
        XCTAssertNotNil(whole)
        XCTAssertNil(timeline.diff(fromMinute: 10, toMinute: 12, meetingStart: base))
        XCTAssertNil(YapWhiteboardTimeline().overall())
        XCTAssertNil(YapWhiteboardTimeline(snaps: [snap(1, [])]).overall())
    }

    // MARK: - Saving to Photos

    func testASnapIsSavedToPhotosOnlyWhenItIsShared() throws {
        var snap = YapWhiteboardSnap(capturedAt: base, lines: ["Risks"])
        XCTAssertFalse(snap.savedToPhotos)
        let share = YapCraftShareAction(itemID: snap.id)
        XCTAssertEqual(snap.markSavedToPhotos(by: nil, privacyLockEnabled: false), .notShared)
        XCTAssertEqual(
            snap.markSavedToPhotos(by: YapCraftShareAction(itemID: UUID()), privacyLockEnabled: false), .notShared
        )
        XCTAssertEqual(snap.markSavedToPhotos(by: share, privacyLockEnabled: true), .privacyLock)
        XCTAssertFalse(snap.savedToPhotos)
        XCTAssertNil(snap.markSavedToPhotos(by: share, privacyLockEnabled: false))
        XCTAssertTrue(snap.savedToPhotos)
        XCTAssertEqual(try roundTrip(snap), snap)
        XCTAssertTrue(YapVisualMoment.isValidImageFilename(snap.imageFilename))
    }

    func testAFilenameIsNeverAPath() {
        let id = UUID()
        let directory = URL(fileURLWithPath: "/tmp/exports", isDirectory: true)
        let good = YapCraftExportPolicy.filename(for: id, fileExtension: .mp4)
        XCTAssertEqual(
            YapCraftExportPolicy.fileURL(filename: good, fileExtension: .mp4, in: directory)?.path,
            "/tmp/exports/\(good)"
        )
        for bad in ["../\(good)", "/etc/passwd", "..", "", "a.mp4", "\(good).mp4", "../../../../../../../../../../../../etc/x.mp4"] {
            XCTAssertNil(YapCraftExportPolicy.fileURL(filename: bad, fileExtension: .mp4, in: directory), bad)
        }
    }

    func testAFilenameIsInSmallLetters() throws {
        let id = try XCTUnwrap(UUID(uuidString: "ABCDEF01-2345-6789-ABCD-EF0123456789"))
        let directory = URL(fileURLWithPath: "/tmp/exports", isDirectory: true)
        for kind in YapCraftExportExtension.allCases {
            let good = "abcdef01-2345-6789-abcd-ef0123456789.\(kind.rawValue)"
            XCTAssertEqual(YapCraftExportPolicy.filename(for: id, fileExtension: kind), good)
            XCTAssertTrue(YapCraftExportPolicy.isValidFilename(good, fileExtension: kind))
            for bad in [
                "\(id.uuidString).\(kind.rawValue)", "Abcdef01-2345-6789-abcd-ef0123456789.\(kind.rawValue)",
                "abcdef01-2345-6789-abcd-ef0123456789.\(kind.rawValue.uppercased())",
            ] {
                XCTAssertFalse(YapCraftExportPolicy.isValidFilename(bad, fileExtension: kind), bad)
                XCTAssertNil(YapCraftExportPolicy.fileURL(filename: bad, fileExtension: kind, in: directory), bad)
            }
        }
    }

    func testAnExportNeverGoesThroughALink() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("yap-craft-\(UUID().uuidString)", isDirectory: true)
        let exports = root.appendingPathComponent("exports", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try files.createDirectory(at: exports, withIntermediateDirectories: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        func url(_ name: String, in directory: URL) -> URL? {
            YapCraftExportPolicy.fileURL(filename: name, fileExtension: .mp4, in: directory)
        }
        func newName() -> String { YapCraftExportPolicy.filename(for: UUID(), fileExtension: .mp4) }

        // Nothing there yet, or a file from before: both are fine.
        let name = newName()
        let file = try XCTUnwrap(url(name, in: exports))
        XCTAssertEqual(file.path, exports.path + "/" + name)
        try Data("clip".utf8).write(to: file)
        XCTAssertNotNil(url(name, in: exports))
        XCTAssertNotNil(url(name, in: root.appendingPathComponent("later", isDirectory: true)))

        // A link at the name, to a file outside, to nothing, and to a file beside it.
        let secret = outside.appendingPathComponent("secret")
        try Data("secret".utf8).write(to: secret)
        for target in [secret, outside.appendingPathComponent("missing"), file] {
            let linked = newName()
            try files.createSymbolicLink(at: exports.appendingPathComponent(linked), withDestinationURL: target)
            XCTAssertNil(url(linked, in: exports), target.lastPathComponent)
        }
        // A folder at the name is no file to write to.
        let folder = newName()
        try files.createDirectory(at: exports.appendingPathComponent(folder), withIntermediateDirectories: false)
        XCTAssertNil(url(folder, in: exports))

        // The directory itself a link, however it is written, and one that leads nowhere.
        let linked = root.appendingPathComponent("linked")
        try files.createSymbolicLink(at: linked, withDestinationURL: outside)
        for path in [linked.path, linked.path + "/", linked.path + "//", linked.path + "/.", linked.path + "/./"] {
            for isDirectory in [true, false] {
                XCTAssertNil(url(newName(), in: URL(fileURLWithPath: path, isDirectory: isDirectory)), path)
            }
        }
        let dangling = root.appendingPathComponent("dangling")
        try files.createSymbolicLink(at: dangling, withDestinationURL: root.appendingPathComponent("nowhere"))
        XCTAssertNil(url(newName(), in: dangling))
        // Neither a file nor a web address is a directory.
        XCTAssertNil(url(newName(), in: secret))
        XCTAssertNil(url(newName(), in: try XCTUnwrap(URL(string: "https://example.com/exports"))))
    }

    func testAnExportNeverGoesThroughALinkFurtherUp() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("yap-craft-\(UUID().uuidString)", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try files.createDirectory(at: outside.appendingPathComponent("exports/deep"), withIntermediateDirectories: true)
        try files.createDirectory(at: root.appendingPathComponent("real/exports"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        func link(_ name: String, to target: String) throws {
            try files.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: target)
        }
        try link("live", to: outside.path)
        try link("beside", to: "outside")
        try link("dead", to: root.path + "/nonexistent")
        try link("real/inner", to: outside.path)
        try Data("file".utf8).write(to: root.appendingPathComponent("file"))
        let name = YapCraftExportPolicy.filename(for: UUID(), fileExtension: .mp4)
        func url(_ path: String) -> URL? {
            YapCraftExportPolicy.fileURL(
                filename: name, fileExtension: .mp4, in: URL(fileURLWithPath: path, isDirectory: true)
            )
        }

        for path in [
            "live/exports", "live/exports/deep", "live/missing", "live/missing/deep", "beside/exports",
            "dead/exports", "dead/exports/deep", "real/inner/exports", "real/inner/missing", "live//exports/",
            "live/../real/exports", "real/../live/exports", "missing/../live/exports", "file/exports",
        ] {
            XCTAssertNil(url(root.path + "/" + path), path)
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), ["exports"])

        // No link on the way, there already or not yet.
        for path in ["real/exports", "real/later", "later/exports/deep"] {
            XCTAssertEqual(url(root.path + "/" + path)?.path, "\(root.path)/\(path)/\(name)")
        }
        // The system's own two links are on the way to every container and temporary folder.
        for path in ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp"] {
            XCTAssertEqual(url(path)?.path, "\(path)/\(name)")
        }
    }

    func testAnExtensionIsNeverAPath() {
        for bad in [
            "mp4/../../evil", "../png", "mp4\0.txt", "mp4\0", "", ".", "..", ".mp4", "mp4.", "mp4/", "a\\b", " mp4",
            "mp4 ", "mp4\n", "MP4", "mp４", "mp4\u{301}", "exe",
        ] {
            XCTAssertNil(YapCraftExportExtension(rawValue: bad), bad.debugDescription)
        }
        let id = UUID()
        let directory = URL(fileURLWithPath: "/tmp/exports", isDirectory: true)
        for kind in YapCraftExportExtension.allCases {
            XCTAssertTrue((1...8).contains(kind.rawValue.utf8.count))
            XCTAssertTrue(kind.rawValue.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) })
            let good = YapCraftExportPolicy.filename(for: id, fileExtension: kind)
            XCTAssertEqual(good, "\(id.uuidString.lowercased()).\(kind.rawValue)")
            XCTAssertTrue(YapCraftExportPolicy.isValidFilename(good, fileExtension: kind))
            for tail in ["/../../evil", "\0.txt", "\0", "/", ".png", " "] {
                XCTAssertFalse(YapCraftExportPolicy.isValidFilename(good + tail, fileExtension: kind))
                XCTAssertNil(YapCraftExportPolicy.fileURL(filename: good + tail, fileExtension: kind, in: directory))
            }
            for bad in ["\(id.uuidString).", id.uuidString, "\(id.uuidString).mp4/../../evil", "\(id.uuidString).exe"] {
                XCTAssertNil(YapCraftExportPolicy.fileURL(filename: bad, fileExtension: kind, in: directory))
            }
        }
    }

    // MARK: - Bedside Deck

    func testEveryDeckIsDeepRedAndDimAtNight() {
        for deck in YapHardwareDeckStyle.allCases {
            let spec = YapStandByBedsideDeckSpec(deck: deck)
            XCTAssertEqual(spec.deck, deck)
            XCTAssertEqual(spec.palette.background, .black)
            for tint in spec.palette.all {
                XCTAssertLessThanOrEqual(tint.luminance, YapNightTint.maximumLuminance)
                XCTAssertLessThanOrEqual(tint.green, tint.red * 0.1)
                XCTAssertLessThanOrEqual(tint.blue, tint.red * 0.1)
            }
            XCTAssertEqual(spec.palette.all.map(\.luminance).max(), spec.palette.counter.luminance)
            XCTAssertGreaterThan(spec.palette.line.luminance, spec.palette.body.luminance)
            XCTAssertGreaterThan(spec.reelDegreesPerSecond, 0)
            XCTAssertLessThanOrEqual(
                spec.reelDegreesPerSecond, YapStandByBedsideDeckSpec.maximumReelDegreesPerSecond
            )
        }
        let styles = YapHardwareDeckStyle.allCases.map { YapStandByBedsideDeckSpec(deck: $0).reelStyle }
        XCTAssertEqual(styles, [.disc, .twinReels, .halo])
    }

    func testATintCannotBeMadeBright() {
        for tint in [
            YapNightTint(red: 1, green: 1, blue: 1), YapNightTint(red: 0, green: 1, blue: 1),
            YapNightTint(red: .infinity, green: .nan, blue: -3),
        ] {
            XCTAssertLessThanOrEqual(tint.luminance, YapNightTint.maximumLuminance)
            XCTAssertGreaterThanOrEqual(tint.red, tint.green)
            XCTAssertGreaterThanOrEqual(tint.red, tint.blue)
        }
    }

    func testTapeCounterAndReels() {
        XCTAssertEqual(YapTapeCounter.elapsed(0), "00:00:00")
        XCTAssertEqual(YapTapeCounter.elapsed(3_725.9), "01:02:05")
        XCTAssertEqual(YapTapeCounter.elapsed(-5), "00:00:00")
        XCTAssertEqual(YapTapeCounter.elapsed(.nan), "00:00:00")
        XCTAssertEqual(YapTapeCounter.clock(date(21, 23, 41, calendar: utc), calendar: utc), "23:41:00")
        let spec = YapStandByBedsideDeckSpec(deck: .monolith)
        XCTAssertEqual(spec.reelAngle(elapsed: 10), 90)
        XCTAssertEqual(spec.reelAngle(elapsed: 50), 90)
        XCTAssertEqual(spec.reelAngle(elapsed: 10, reduceMotion: true), 0)
        XCTAssertEqual(spec.reelAngle(elapsed: .nan), 0)
    }

    func testABedsideCaptureIsForTheMorningToCome() {
        let spec = YapStandByBedsideDeckSpec(deck: .alabaster)
        let evening = spec.beginCapture(at: date(21, 23, 30, calendar: utc), calendar: utc)
        XCTAssertEqual(evening.target, .tomorrowMorning)
        XCTAssertEqual(evening.deck, .alabaster)
        XCTAssertEqual(evening.timelineDayKey, "2026-12-22")
        XCTAssertEqual(evening.timelineAnchor, date(22, 5, calendar: utc))
        XCTAssertEqual(evening.counter(at: evening.startedAt.addingTimeInterval(65)), "00:01:05")
        // After midnight, the morning to come is on the same date.
        let small = spec.beginCapture(at: date(22, 1, 10, calendar: utc), calendar: utc)
        XCTAssertEqual(small.timelineDayKey, "2026-12-22")
        XCTAssertEqual(small.timelineAnchor, date(22, 5, calendar: utc))
    }

    func testTonightIsOneNightAcrossMidnight() {
        let spec = YapStandByBedsideDeckSpec(deck: .teComposer)
        for moment in [date(21, 23, 30, calendar: utc), date(22, 1, 10, calendar: utc)] {
            let session = spec.beginCapture(at: moment, target: .tonight, calendar: utc)
            XCTAssertEqual(session.timelineDayKey, "2026-12-21")
            XCTAssertEqual(session.timelineAnchor, moment)
        }
    }

    func testBedsideHapticsAreToldApartByCount() {
        XCTAssertEqual(YapBedsideHaptic.Moment.allCases.map { YapBedsideHaptic($0).pulses.count }, [1, 2, 3])
        for moment in YapBedsideHaptic.Moment.allCases {
            let haptic = YapBedsideHaptic(moment)
            XCTAssertTrue((0...1).contains(haptic.intensity) && (0...1).contains(haptic.sharpness))
        }
    }

    // MARK: - Audio Postcards

    private func range(_ start: Double, _ end: Double, of source: Double? = nil) -> YapPostcardClipRange? {
        YapPostcardClipRange(startSeconds: start, endSeconds: end, sourceDuration: source)
    }

    func testAClipIsTwoToThirtySeconds() {
        for (clip, start, end) in [
            (range(10, 20), 10.0, 20.0), (range(10, 10.5), 10, 12), (range(10, 90), 10, 40), (range(10, 4), 10, 12),
            (range(-5, 5), 0, 5), (range(.nan, .nan), 0, 2), (range(3, .infinity), 3, 33),
            (range(58, 80, of: 60), 58, 60), (range(59.5, 80, of: 60), 58, 60), (range(500, 510, of: 60), 58, 60),
        ] {
            XCTAssertEqual(clip?.startSeconds ?? -1, start, accuracy: 0.0001)
            XCTAssertEqual(clip?.endSeconds ?? -1, end, accuracy: 0.0001)
        }
        XCTAssertNil(range(0, 5, of: 1.5))
    }

    func testWaveformHasExactlyTheBarsAskedFor() {
        let samples = (0..<48_000).map { Float(sin(Double($0) * 0.1)) * Float($0) / 48_000 }
        let bars = YapPostcardWaveform.bars(from: samples)
        XCTAssertEqual(bars.count, 48)
        XCTAssertEqual(bars.max(), 1)
        XCTAssertTrue(bars.allSatisfy { (0...1).contains($0) })
        XCTAssertEqual(bars, bars.sorted(), "It gets louder all the way")
        XCTAssertEqual(YapPostcardWaveform.bars(from: samples, barCount: 31).count, 31)
        XCTAssertEqual(YapPostcardWaveform.bars(from: [0.5, 0.25], barCount: 8), [1, 1, 1, 1, 0.5, 0.5, 0.5, 0.5])
    }

    func testSilenceAndBrokenSamplesMakeFlatBars() {
        let flat = [Float](repeating: 0, count: 48)
        XCTAssertEqual(YapPostcardWaveform.bars(from: []), flat)
        XCTAssertEqual(YapPostcardWaveform.bars(from: [Float](repeating: 0, count: 5_000)), flat)
        XCTAssertEqual(YapPostcardWaveform.bars(from: [Float](repeating: 0.00001, count: 5_000)), flat, "Hiss")
        XCTAssertEqual(YapPostcardWaveform.bars(from: [Float](repeating: .nan, count: 5_000)), flat)
        let mixed = YapPostcardWaveform.bars(from: [.nan, .infinity, 0.5, -0.5, 0, 0, 0, 0], barCount: 8)
        XCTAssertEqual(mixed, [0, 0, 1, 1, 0, 0, 0, 0])
        let huge = YapPostcardWaveform.bars(from: [Float](repeating: .greatestFiniteMagnitude, count: 96))
        XCTAssertEqual(huge, [Float](repeating: 1, count: 48))
    }

    func testCaptionsAreAtMostSixWordsAndDoNotOverlap() throws {
        let clip = try XCTUnwrap(range(10, 20))
        let words = (0..<20).map {
            YapPostcardWord(text: "w\($0)", startSeconds: 9 + Double($0) * 0.5, endSeconds: 9.55 + Double($0) * 0.5)
        }
        let cues = YapPostcardCaptions.cues(for: words, in: clip)
        XCTAssertEqual(cues.map(\.words.count), [6, 6, 6])
        XCTAssertEqual(cues.first?.words.first?.text, "w2", "What was said before the clip is not in it")
        XCTAssertEqual(cues.first?.startSeconds ?? -1, 0, accuracy: 0.0001)
        for (earlier, later) in zip(cues, cues.dropFirst()) {
            XCTAssertLessThanOrEqual(earlier.endSeconds, later.startSeconds)
        }
        XCTAssertLessThanOrEqual(cues.last?.endSeconds ?? 99, clip.durationSeconds)
    }

    func testCaptionsBreakAtSentencesAndPauses() throws {
        let clip = try XCTUnwrap(range(0, 30))
        let cues = YapPostcardCaptions.cues(for: [
            YapPostcardWord(text: "We ship.", startSeconds: 0, endSeconds: 1),
            YapPostcardWord(text: "On", startSeconds: 1, endSeconds: 1.2),
            YapPostcardWord(text: "Friday", startSeconds: 1.2, endSeconds: 1.6),
            YapPostcardWord(text: "maybe", startSeconds: 4, endSeconds: 4.4),
            YapPostcardWord(text: "  ", startSeconds: 5, endSeconds: 5.2),
            YapPostcardWord(text: "broken", startSeconds: .nan, endSeconds: 6),
        ], in: clip)
        XCTAssertEqual(cues.map(\.text), ["We ship.", "On Friday", "maybe"])
        // A turn with no word timings is one long "word", spread over its time.
        let turn = YapPostcardWord(text: "one two three four five six seven eight", startSeconds: 0, endSeconds: 8)
        let spread = YapPostcardCaptions.cues(for: [turn], in: clip)
        XCTAssertEqual(spread.map(\.words.count), [6, 2])
        XCTAssertEqual(spread.last?.startSeconds ?? -1, 6, accuracy: 0.0001)
    }

    private func postcard(source: String = "episode-1f", end: Double = 90) throws -> YapAudioPostcardSpec {
        try YapAudioPostcardSpec(
            sourceMomentID: source, startSeconds: 10.3, endSeconds: end, aspectRatio: .vertical9x16,
            deckTheme: .teComposer, useMacIsolatedAudio: true,
            words: [YapPostcardWord(text: "one two three four five six seven", startSeconds: 10.4, endSeconds: 13.1)],
            samples: (0..<960).map { Float($0 % 97) / 97 }
        )
    }

    func testAPostcardIsReadBackAsItWas() throws {
        let card = try postcard()
        XCTAssertEqual(card.durationSeconds, 30, accuracy: 0.0001)
        XCTAssertEqual(card.waveformBars.count, 48)
        XCTAssertEqual(card.kineticCaptions.map(\.words.count), [6, 1])
        let back = try roundTrip(card)
        XCTAssertEqual(back.kineticCaptions, card.kineticCaptions)
        XCTAssertEqual(back.waveformBars, card.waveformBars)
        XCTAssertEqual(back.sourceMomentID, card.sourceMomentID)
        XCTAssertEqual([back.aspectRatio.rawValue, back.deckTheme.rawValue], ["9:16", "teComposer"])
        XCTAssertTrue(back.useMacIsolatedAudio)
        XCTAssertFalse(back.savedToPhotos)
        XCTAssertEqual(try reread(card, changing: ["endSeconds": 9_000]).durationSeconds, 30, accuracy: 0.0001)
        XCTAssertThrowsError(try reread(card, changing: ["sourceMomentID": "../../secrets"]))
    }

    func testAPostcardsSourceIsNeverAPath() {
        for bad in ["../episode-1", "a/b", "", "..", "a\0b", "a%2Fb", String(repeating: "a", count: 200)] {
            XCTAssertThrowsError(try postcard(source: bad), bad) { error in
                XCTAssertEqual(error as? YapAudioPostcardSpec.Invalid, .sourceMomentID)
            }
        }
        XCTAssertNoThrow(try postcard(source: "iphone-\(UUID().uuidString)"))
    }

    func testAPostcardIsSavedToPhotosOnlyWhenItIsShared() throws {
        var card = try postcard()
        XCTAssertFalse(card.savedToPhotos)
        XCTAssertTrue(YapCraftExportPolicy.isValidFilename(card.exportFilename, fileExtension: .mp4))
        let share = YapCraftShareAction(itemID: card.id)
        XCTAssertEqual(card.markSavedToPhotos(by: nil, privacyLockEnabled: false), .notShared)
        XCTAssertEqual(card.markSavedToPhotos(by: share, privacyLockEnabled: true), .privacyLock)
        XCTAssertFalse(card.savedToPhotos)
        XCTAssertNil(card.markSavedToPhotos(by: share, privacyLockEnabled: false))
        XCTAssertTrue(card.savedToPhotos)
    }

    func testAspectRatios() {
        let sizes = YapPostcardAspectRatio.allCases.map { [$0.pixelWidth, $0.pixelHeight] }
        XCTAssertEqual(sizes, [[1_080, 1_080], [1_080, 1_920], [1_920, 1_080]])
    }
}
