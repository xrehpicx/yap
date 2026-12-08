import XCTest

@testable import yap_helper

/// Timeline math behind the multitrack view: interval lookup, zoom viewport, ruler ticks,
/// minor-speaker folding, sound grouping, hover snippets and search stepping.
final class MeetingTimelineTests: XCTestCase {
    private func seg(_ id: String, _ speaker: String, _ start: Double, _ end: Double, _ text: String = "", words: [MeetingWord] = []) -> MeetingSegment {
        MeetingSegment(id: id, speakerId: speaker, start: start, end: end, text: text, words: words)
    }

    // MARK: Interval index

    func testIndexFindsOverlapsAndLongEarlierTurns() {
        let segs = [
            seg("a", "A", 0, 120),   // long monologue spanning later turns
            seg("b", "B", 10, 14),
            seg("c", "C", 30, 40),
            seg("d", "B", 130, 140),
        ]
        let index = MeetingTimelineIndex(segs)
        XCTAssertEqual(index.activeIndices(at: 12).map { index.segments[$0].id }, ["a", "b"])
        XCTAssertEqual(index.activeSegmentID(at: 35), "a", "earliest-started turn wins, like the linear scan")
        XCTAssertEqual(index.activeSegmentIDs(at: 35), ["a", "c"])
        XCTAssertNil(index.activeSegmentID(at: 125))
        XCTAssertEqual(index.segment(at: 12, preferring: ["B"])?.id, "b")
        XCTAssertEqual(index.segment(at: 12)?.id, "b", "most recently started turn under the pointer")
        XCTAssertEqual(index.segment(at: 35, preferring: ["A"])?.id, "a")
        XCTAssertEqual(index.nearestSegment(to: 125)?.id, "c", "silence reveals the latest turn that started before")
        XCTAssertEqual(index.nearestSegment(to: -5)?.id, "a")
    }

    func testIndexSortsUnsortedInputStably() {
        let index = MeetingTimelineIndex([seg("late", "A", 50, 60), seg("early", "B", 5, 9), seg("tie2", "C", 5, 7)])
        XCTAssertEqual(index.segments.map(\.id), ["early", "tie2", "late"])
        XCTAssertEqual(index.lastIndex(startingAtOrBefore: 4.9), nil)
        XCTAssertEqual(index.lastIndex(startingAtOrBefore: 51), 2)
    }

    /// Binary search must agree with the original linear scan on a long, overlapping meeting.
    func testIndexMatchesLinearScanOnLongMeeting() {
        var rng = SeededRandom(seed: 42)
        var segs: [MeetingSegment] = []
        var t = 0.0
        for i in 0..<639 {
            let dur = 1 + rng.next() * 25
            let overlapBack = rng.next() < 0.15 ? rng.next() * 0.9 : 0  // keeps starts sorted, like real transcripts
            let start = max(0, t - overlapBack)
            segs.append(seg("s\(i)", "S\(i % 21)", start, start + dur))
            t = start + dur + rng.next() * 4
        }
        let index = MeetingTimelineIndex(segs)
        var probe = 0.0
        while probe < t {
            XCTAssertEqual(index.activeSegmentID(at: probe), MeetingAudioPlayer.activeSegmentID(in: segs, at: probe), "t=\(probe)")
            XCTAssertEqual(index.activeSegmentIDs(at: probe), MeetingAudioPlayer.activeSegmentIDs(in: segs, at: probe), "t=\(probe)")
            probe += 0.73
        }
    }

    func testActiveWordIndexMatchesLinearReference() {
        var rng = SeededRandom(seed: 7)
        var words: [MeetingWord] = []
        var t = 0.0
        for i in 0..<400 {
            let d = 0.08 + rng.next() * 0.5
            words.append(MeetingWord(text: "w\(i)", start: t, end: t + d, speakerId: "A"))
            t += d + rng.next() * 0.4
        }
        func linear(_ time: Double) -> Int? {
            if let exact = words.firstIndex(where: { time >= ($0.start - 0.04) && time <= ($0.end + 0.06) }) { return exact }
            var last: Int?
            for (i, w) in words.enumerated() { if w.start <= time { last = i } else { break } }
            return last
        }
        var probe = -0.5
        while probe < t + 1 {
            XCTAssertEqual(MeetingAudioPlayer.activeWordIndex(in: words, at: probe), linear(probe), "t=\(probe)")
            probe += 0.037
        }
    }

    // MARK: Viewport

    func testViewportZoomKeepsAnchorAndClamps() {
        let fit = MeetingTimelineViewport.fit(duration: 4_849)
        XCTAssertFalse(fit.isZoomed)
        XCTAssertEqual(fit.zoom, 1, accuracy: 1e-9)

        let z = fit.zoomed(to: 10, anchor: 1_000)
        XCTAssertTrue(z.isZoomed)
        XCTAssertEqual(z.span, 484.9, accuracy: 1e-6)
        // The anchor stays at the same screen fraction (1000/4849 of the width).
        XCTAssertEqual((1_000 - z.start) / z.span, 1_000 / 4_849, accuracy: 1e-9)

        // Never tighter than 20 s, never past the ends.
        let tight = fit.zoomed(to: 10_000, anchor: 4_849)
        XCTAssertEqual(tight.span, MeetingTimelineViewport.minSpan, accuracy: 1e-9)
        XCTAssertEqual(tight.end, 4_849, accuracy: 1e-9)
        XCTAssertEqual(z.panned(by: -99_999).start, 0)
        XCTAssertEqual(z.panned(by: 99_999).end, 4_849, accuracy: 1e-9)
        XCTAssertFalse(z.zoomed(by: 0.01).isZoomed, "zooming out past Fit snaps back to Fit")

        let range = fit.showing(from: 1_900, to: 1_910)
        XCTAssertEqual(range.span, 20, accuracy: 1e-9)
        XCTAssertEqual(range.start + range.span / 2, 1_905, accuracy: 1e-9)

        // A short call has a low zoom ceiling.
        XCTAssertEqual(MeetingTimelineViewport.maxZoom(duration: 120), 6, accuracy: 1e-9)
        XCTAssertEqual(MeetingTimelineViewport.maxZoom(duration: 10), 1)
    }

    func testViewportPageTurnFollow() {
        let v = MeetingTimelineViewport(duration: 600, start: 100, span: 100)
        XCTAssertEqual(v.revealing(150), v, "inside the window: no motion")
        let paged = v.revealing(197)
        XCTAssertEqual(paged.start, 197 - 10, accuracy: 1e-9, "turns the page so the playhead sits 10% in")
        XCTAssertEqual(v.revealing(20).start, 10, accuracy: 1e-9)
        XCTAssertEqual(v.x(for: 150, width: 400), 200, accuracy: 1e-9)
        XCTAssertEqual(v.time(forX: 400, width: 400), 200, accuracy: 1e-9)
        XCTAssertEqual(v.time(forX: 9_999, width: 400), 200, accuracy: 1e-9, "clamped to the window")
    }

    // MARK: Ruler

    func testRulerPicksAdaptiveSteps() {
        // 81 minutes across 600 pt → 10-minute labels.
        XCTAssertEqual(MeetingTimelineRuler.majorStep(span: 4_849, width: 600), 600)
        // Zoomed to ~5 minutes → 30 s labels; ~1 minute → 10 s.
        XCTAssertEqual(MeetingTimelineRuler.majorStep(span: 300, width: 600), 30)
        XCTAssertEqual(MeetingTimelineRuler.majorStep(span: 60, width: 600), 10)
        XCTAssertEqual(MeetingTimelineRuler.ticks(from: 835, to: 905, step: 15), [840, 855, 870, 885, 900])
        XCTAssertEqual(MeetingTimelineRuler.label(855), "14:15")
        XCTAssertEqual(MeetingTimelineRuler.minorStep(for: 600), 120)
    }

    // MARK: Lane folding

    func testSmallMeetingsKeepStableOrderAndNeverFold() {
        let speakers = [
            MeetingSpeaker(id: "A", displayName: "A"),
            MeetingSpeaker(id: "B", displayName: "B"),
            MeetingSpeaker(id: "YOU", displayName: "Me", isYou: true),
        ]
        let plan = MeetingSpeakerLanePlan.make(
            speakers: speakers, segments: [seg("1", "A", 0, 2), seg("2", "B", 2, 90), seg("3", "YOU", 90, 91)])
        XCTAssertEqual(plan.primary.map(\.speakerId), ["A", "B", "YOU"])
        XCTAssertFalse(plan.isFolding)
        XCTAssertEqual(plan.primary[1].share, 88.0 / 91.0, accuracy: 1e-9)
    }

    func testTwentyOneSpeakersFoldMinorOnes() {
        var speakers = [MeetingSpeaker(id: "YOU", displayName: "Raj", isYou: true)]
        var segments = [seg("y", "YOU", 0, 10)]   // You keeps a lane even with 10 s
        let mains: [(String, Double)] = [("P", 1_400), ("H", 900), ("M", 600), ("K", 45)]
        var t = 20.0
        for (id, secs) in mains {
            speakers.append(MeetingSpeaker(id: id, displayName: id))
            segments.append(seg("seg-\(id)", id, t, t + secs))
            t += secs + 1
        }
        for i in 0..<16 {
            let id = "minor\(i)"
            speakers.append(MeetingSpeaker(id: id, displayName: "Speaker \(i + 5)"))
            segments.append(seg("seg-\(id)", id, t, t + 4))
            t += 5
        }
        let plan = MeetingSpeakerLanePlan.make(speakers: speakers, segments: segments)
        XCTAssertEqual(plan.primary.map(\.speakerId), ["YOU", "P", "H", "M", "K"])
        XCTAssertEqual(plan.minor.count, 16)
        XCTAssertTrue(plan.isFolding)
        XCTAssertEqual(plan.primary[1].originalIndex, 1, "colour slots follow doc order, not display order")

        // A soloed minor speaker gets its own lane.
        let pinned = MeetingSpeakerLanePlan.make(speakers: speakers, segments: segments, pinned: ["minor3"])
        XCTAssertTrue(pinned.primary.contains { $0.speakerId == "minor3" })
        XCTAssertEqual(pinned.minor.count, 15)
    }

    func testFoldingASingleSpeakerIsSkipped() {
        let speakers = (0..<6).map { MeetingSpeaker(id: "S\($0)", displayName: "S\($0)") }
        let segments = (0..<6).map { i in seg("x\(i)", "S\(i)", Double(i) * 100, Double(i) * 100 + (i == 5 ? 5 : 60)) }
        let plan = MeetingSpeakerLanePlan.make(speakers: speakers, segments: segments)
        XCTAssertFalse(plan.isFolding)
        XCTAssertEqual(plan.primary.count, 6)
        XCTAssertEqual(plan.primary.last?.speakerId, "S5", "ranked by speaking time")
    }

    // MARK: Sounds

    func testSoundGroupingAndRuns() {
        var events: [MeetingSoundEvent] = []
        // Two music sections: 12 hits 7 s apart, then 5 hits much later.
        for i in 0..<12 { events.append(MeetingSoundEvent(label: "Music", category: "music", start: 1_895 + Double(i) * 7, end: 1_897 + Double(i) * 7, confidence: 0.8)) }
        for i in 0..<5 { events.append(MeetingSoundEvent(label: "Music", category: "music", start: 4_000 + Double(i) * 6, end: 4_002 + Double(i) * 6, confidence: 0.8)) }
        events.append(MeetingSoundEvent(label: "Laughter", category: "reaction", start: 862, end: 864, confidence: 0.9))
        events.append(MeetingSoundEvent(label: "Applause", category: "reaction", start: 863, end: 866, confidence: 0.9))
        events.append(MeetingSoundEvent(label: "Keyboard typing", category: "workspace", start: 100, end: 104, confidence: 0.7))

        let groups = MeetingSoundTimeline.groups(events)
        XCTAssertEqual(groups.map(\.title), ["Music", "Reactions", "Workspace"])
        XCTAssertEqual(groups.map(\.count), [17, 2, 1])

        let runs = MeetingSoundTimeline.runs(events)
        XCTAssertEqual(runs.count, 5, "17 music hits collapse to 2 runs; laughter and applause stay separate")
        let music = runs.filter { $0.category == "music" }
        XCTAssertEqual(music.map(\.count), [12, 5])
        XCTAssertEqual(music[0].start, 1_895)
        XCTAssertEqual(music[0].end, 1_897 + 77)

        XCTAssertEqual(MeetingSoundTimeline.current(in: music, at: 1_900)?.count, 12)
        XCTAssertEqual(MeetingSoundTimeline.current(in: music, at: 3_000)?.count, 12, "nearest previous run")
        XCTAssertEqual(MeetingSoundTimeline.current(in: music, at: 10)?.count, 12, "falls back to the first run")
        XCTAssertEqual(MeetingSoundTimeline.step(in: music, from: 1_900, forward: true)?.start, 4_000)
        XCTAssertNil(MeetingSoundTimeline.step(in: music, from: 4_000, forward: true), "no wrap: stepper disables at the end")
        XCTAssertEqual(MeetingSoundTimeline.step(in: music, from: 4_000, forward: false)?.start, 1_895)
    }

    // MARK: Snippet + search

    func testHoverSnippetWindowsAroundTheSpokenWord() {
        let words = (0..<30).map { MeetingWord(text: "w\($0)", start: Double($0), end: Double($0) + 0.8, speakerId: "A") }
        let s = seg("w", "A", 0, 30, words: words)
        let snippet = MeetingTimelineSnippet.snippet(for: s, at: 15.2, maxWords: 6)
        XCTAssertEqual(snippet, "…w13 w14 w15 w16 w17 w18…")
        XCTAssertEqual(MeetingTimelineSnippet.snippet(for: s, at: 0, maxWords: 6), "w0 w1 w2 w3 w4 w5…")

        let plain = seg("p", "A", 100, 110, "one two three four five six seven eight nine ten eleven twelve")
        XCTAssertTrue(MeetingTimelineSnippet.snippet(for: plain, at: 109.9, maxWords: 4).hasSuffix("eleven twelve"))
        XCTAssertEqual(MeetingTimelineSnippet.snippet(for: seg("s", "A", 0, 1, "Short turn."), at: 0.5), "Short turn.")
    }

    func testSearchSteppingWrapsAndCounts() {
        let starts: [Double] = [10, 200, 900]
        XCTAssertEqual(MeetingTimelineSearch.step(starts: starts, from: 0, forward: true), 0)
        XCTAssertEqual(MeetingTimelineSearch.step(starts: starts, from: 10, forward: true), 1)
        XCTAssertEqual(MeetingTimelineSearch.step(starts: starts, from: 900, forward: true), 0, "wraps to the first hit")
        XCTAssertEqual(MeetingTimelineSearch.step(starts: starts, from: 10, forward: false), 2, "wraps to the last hit")
        XCTAssertNil(MeetingTimelineSearch.step(starts: [], from: 0, forward: true))
        XCTAssertNil(MeetingTimelineSearch.ordinal(starts: starts, at: 5))
        XCTAssertEqual(MeetingTimelineSearch.ordinal(starts: starts, at: 200), 2)
        XCTAssertEqual(MeetingTimelineSearch.ordinal(starts: starts, at: 5_000), 3)
    }
}

/// Small deterministic generator so the long-meeting fixtures are identical on every run.
struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed &* 6_364_136_223_846_793_005 &+ 1 }

    /// Uniform in `0..<1`.
    mutating func next() -> Double {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(state >> 11) / Double(1 << 53)
    }
}
