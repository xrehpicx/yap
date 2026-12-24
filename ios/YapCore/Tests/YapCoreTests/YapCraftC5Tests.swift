import Foundation
import XCTest
@testable import YapCore

/// Marks that land where the thought began, automatic copies that stay on the iPhone, and
/// timeline gaps that say why nothing was recorded.
final class YapCraftC5Tests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    private func makeStore(defaults: UserDefaults? = nil) -> YapSharedStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yap-craft-c5-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return YapSharedStore(appGroupID: "test.yap.craft-c5.\(UUID().uuidString)", customContainerURL: directory, customDefaults: defaults)
    }

    // MARK: - Snapping

    func testMarkGoesToTheStartOfWhatIsBeingSaid() {
        let mark = YapMarkSnapper.snap(tapOffsetSeconds: 42, utteranceWindows: [
            YapUtteranceWindow(startSeconds: 20, endSeconds: 28),
            YapUtteranceWindow(startSeconds: 31, startedAt: start),
        ])
        XCTAssertEqual(mark, YapSnappedMark(offsetSeconds: 31, rawTapOffsetSeconds: 42, startedAt: start))
        // However long it has run: the lookback is about silence after it.
        XCTAssertEqual(YapMarkSnapper.snap(tapOffsetSeconds: 49, utteranceWindows: [.init(startSeconds: 31)]).offsetSeconds, 31)
    }

    func testMarkGoesToTheLastThoughtWhenItHasJustEnded() {
        let windows = [
            YapUtteranceWindow(startSeconds: 20, endSeconds: 26),
            YapUtteranceWindow(startSeconds: 28, endSeconds: 33),
        ]
        XCTAssertEqual(YapMarkSnapper.snap(tapOffsetSeconds: 35, utteranceWindows: windows).offsetSeconds, 28)
        XCTAssertEqual(YapMarkSnapper.snap(tapOffsetSeconds: 35, utteranceWindows: windows.reversed()).offsetSeconds, 28)
        // Ten seconds is still recent, and the tap itself is kept.
        let edge = YapMarkSnapper.snap(tapOffsetSeconds: 43, utteranceWindows: windows)
        XCTAssertEqual(edge.offsetSeconds, 28)
        XCTAssertEqual(edge.rawTapOffsetSeconds, 43)
    }

    func testMarkStaysPutWhenTheLastThoughtIsStale() {
        let windows = [YapUtteranceWindow(startSeconds: 28, endSeconds: 33, startedAt: start)]
        let mark = YapMarkSnapper.snap(tapOffsetSeconds: 43.1, utteranceWindows: windows)
        XCTAssertEqual(mark, YapSnappedMark(offsetSeconds: 43.1, rawTapOffsetSeconds: 43.1))
        XCTAssertEqual(YapMarkSnapper.snap(tapOffsetSeconds: 38, utteranceWindows: windows, maxLookbackSeconds: 4).offsetSeconds, 38)
        XCTAssertEqual(YapMarkSnapper.snap(tapOffsetSeconds: 7, utteranceWindows: []).offsetSeconds, 7)
    }

    func testMarkIgnoresWhatHasNotBegunAndNeverGoesBelowZero() {
        XCTAssertEqual(YapMarkSnapper.snap(tapOffsetSeconds: 5, utteranceWindows: [.init(startSeconds: 6)]).offsetSeconds, 5)
        XCTAssertEqual(YapMarkSnapper.snap(tapOffsetSeconds: 1, utteranceWindows: [.init(startSeconds: -0.3)]).offsetSeconds, 0)
        XCTAssertEqual(YapMarkSnapper.snap(tapOffsetSeconds: .nan, utteranceWindows: []).offsetSeconds, 0)
    }

    func testMarkStaysInsideTheSession() {
        func snap(_ tap: Double, _ windows: [YapUtteranceWindow] = [], duration: Double?) -> YapSnappedMark {
            YapMarkSnapper.snap(tapOffsetSeconds: tap, utteranceWindows: windows, sessionDurationSeconds: duration)
        }
        XCTAssertEqual(snap(95, duration: 90), YapSnappedMark(offsetSeconds: 90, rawTapOffsetSeconds: 90))
        // The thought is inside, only the tap is past the end.
        XCTAssertEqual(
            snap(95, [.init(startSeconds: 84, endSeconds: 91)], duration: 90),
            YapSnappedMark(offsetSeconds: 84, rawTapOffsetSeconds: 90))
        // Both are past it.
        XCTAssertEqual(
            snap(95, [.init(startSeconds: 92)], duration: 90),
            YapSnappedMark(offsetSeconds: 90, rawTapOffsetSeconds: 90))
        // Inside, or with no length known, nothing is moved.
        XCTAssertEqual(snap(42, [.init(startSeconds: 31)], duration: 90).offsetSeconds, 31)
        XCTAssertEqual(snap(95, duration: nil).offsetSeconds, 95)
        XCTAssertEqual(snap(5, duration: 0).offsetSeconds, 0)
        XCTAssertEqual(snap(5, duration: -3).offsetSeconds, 0)
    }

    func testMarkIsAlwaysANumber() {
        let odd: [Double] = [.nan, .infinity, -.infinity]
        for value in odd {
            let atTap = YapMarkSnapper.snap(tapOffsetSeconds: value, utteranceWindows: [], sessionDurationSeconds: 90)
            XCTAssertEqual(atTap, YapSnappedMark(offsetSeconds: 0, rawTapOffsetSeconds: 0), "\(value)")
            let ofLength = YapMarkSnapper.snap(tapOffsetSeconds: 42, utteranceWindows: [], sessionDurationSeconds: value)
            XCTAssertEqual(ofLength, YapSnappedMark(offsetSeconds: 42, rawTapOffsetSeconds: 42), "\(value)")
            let inWindow = YapMarkSnapper.snap(
                tapOffsetSeconds: 42, utteranceWindows: [.init(startSeconds: value, endSeconds: value)], sessionDurationSeconds: 90)
            XCTAssertEqual(inWindow.offsetSeconds, 42, "\(value)")
        }
    }

    // MARK: - What Was Just Said

    /// Loud enough to be speech, for `seconds`.
    private func speech(_ seconds: Double) -> [Float] {
        (0..<Int(seconds * 16_000)).map { Float(sin(Double($0) * 0.2)) * 0.3 }
    }

    private func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    func testTrailFindsTheUtteranceInFlightBeforeItIsTranscribed() throws {
        let meeting = UUID()
        var core = YapAmbientCaptureCore()
        _ = core.setMeeting(meeting)
        core.begin()
        XCTAssertNil(core.currentUtteranceStart)
        XCTAssertTrue(core.append(silence(5) + speech(4)).isEmpty)

        let now = start.addingTimeInterval(100)
        let recent = YapUtteranceTrail().recent(at: now, in: core)
        XCTAssertEqual(recent.count, 1)
        let current = try XCTUnwrap(recent.first)
        XCTAssertNil(current.endedAt)
        XCTAssertEqual(current.meetingId, meeting)
        // Four seconds of it, and the pre-roll kept in front of its first syllable.
        XCTAssertEqual(current.recordedSecondsSinceStart, 4.3, accuracy: 0.05)
        XCTAssertEqual(now.timeIntervalSince(current.startedAt), 4.3, accuracy: 0.05)

        let mark = YapMarkSnapper.snap(
            tapOffsetSeconds: 60,
            utteranceWindows: YapMarkSnapper.windows(recent, inMeeting: meeting, tapOffsetSeconds: 60)
        )
        XCTAssertEqual(mark.offsetSeconds, 55.7, accuracy: 0.05)
        XCTAssertEqual(mark.startedAt, current.startedAt)
        // It is that meeting's and nobody else's.
        XCTAssertTrue(YapMarkSnapper.windows(recent, inMeeting: UUID(), tapOffsetSeconds: 60).isEmpty)
        XCTAssertTrue(YapMarkSnapper.windows(recent, inAmbientSince: start).isEmpty)
    }

    func testTheTapItselfIsNotAThought() throws {
        var core = YapAmbientCaptureCore()
        var trail = YapUtteranceTrail()
        core.begin()
        // Three seconds of speech, a pause, and the knock of a thumb on the screen.
        let said = try XCTUnwrap(core.append(silence(1) + speech(3) + silence(2)).first)
        trail.note(said.utterance, meetingId: nil, startedAt: start.addingTimeInterval(0.7))
        _ = core.append(speech(0.1))
        XCTAssertNil(core.currentUtteranceStart)
        let mark = YapMarkSnapper.snap(
            tapOffsetSeconds: 6.1,
            utteranceWindows: YapMarkSnapper.windows(trail.recent(at: start.addingTimeInterval(6.1), in: core), inAmbientSince: start)
        )
        XCTAssertEqual(mark.offsetSeconds, 0.7, accuracy: 0.001)
    }

    func testAPauseDoesNotMoveWhereTheThoughtWasInTheRecording() throws {
        let meeting = UUID()
        var core = YapAmbientCaptureCore()
        var trail = YapUtteranceTrail()
        _ = core.setMeeting(meeting)
        core.begin()
        _ = core.append(silence(2) + speech(3))
        // Paused mid-sentence for five minutes, then a second of quiet, then Mark.
        let captured = try XCTUnwrap(core.setPaused(true, reason: .user))
        trail.note(captured.utterance, meetingId: captured.meetingId, startedAt: start.addingTimeInterval(1.7))
        _ = core.append(speech(30))
        _ = core.setPaused(false, reason: .user)
        _ = core.append(silence(1))

        let recent = trail.recent(at: start.addingTimeInterval(306), in: core)
        // The meeting's clock says six seconds: it stood still for the pause.
        let mark = YapMarkSnapper.snap(
            tapOffsetSeconds: 6,
            utteranceWindows: YapMarkSnapper.windows(recent, inMeeting: meeting, tapOffsetSeconds: 6)
        )
        XCTAssertEqual(mark.offsetSeconds, 1.7, accuracy: 0.05)
        XCTAssertEqual(mark.startedAt, start.addingTimeInterval(1.7))
    }

    func testAmbientMarksCountTimeOnTheWall() {
        let said = YapRecentUtterance(
            meetingId: nil, startedAt: start.addingTimeInterval(50), endedAt: start.addingTimeInterval(55),
            recordedSecondsSinceStart: 7, recordedSecondsSinceEnd: 2)
        let windows = YapMarkSnapper.windows([said], inAmbientSince: start)
        XCTAssertEqual(windows, [YapUtteranceWindow(startSeconds: 50, endSeconds: 55, startedAt: said.startedAt)])
        // Said before this session was switched on.
        XCTAssertTrue(YapMarkSnapper.windows([said], inAmbientSince: start.addingTimeInterval(51)).isEmpty)
        // A call of twelve minutes came in between: what was said before it is long ago.
        XCTAssertEqual(YapMarkSnapper.snap(tapOffsetSeconds: 777, utteranceWindows: windows).offsetSeconds, 777)
    }

    func testTrailKeepsOnlyTheLastFewAndStartsClean() {
        var trail = YapUtteranceTrail()
        var core = YapAmbientCaptureCore()
        core.begin()
        for index in 0..<20 {
            trail.note(
                YapUtterance(samples: [0], startOffset: Double(index)), meetingId: nil,
                startedAt: start.addingTimeInterval(Double(index)))
        }
        let recent = trail.recent(at: start, in: core)
        XCTAssertEqual(recent.count, YapUtteranceTrail.limit)
        XCTAssertEqual(recent.last?.startedAt, start.addingTimeInterval(19))
        trail.reset()
        XCTAssertTrue(trail.recent(at: start, in: core).isEmpty)
    }

    // MARK: - Audio That Waited

    /// What `YapAmbientCaptureBox` does with a backlog, on a clock of the test's own: buffers of
    /// a tenth of a second go through the queue, each said from `saidAt` and there `delay` after
    /// its end, and nobody looks at any of it before `now`.
    private struct Backlog {
        var core = YapAmbientCaptureCore()
        var timeline = YapCaptureTimeline()
        var trail = YapUtteranceTrail()
        let queue = YapAudioTapQueue()

        init() {
            core.begin()
            queue.open()
        }

        func write(_ samples: [Float], saidAt: TimeInterval, delay: TimeInterval = 0, isTimed: Bool = true) {
            for index in 0..<(samples.count / 1600) {
                let piece = Array(samples[(index * 1600)..<((index + 1) * 1600)])
                let said = saidAt + Double(index) * 0.1
                XCTAssertTrue(queue.write(
                    piece, count: piece.count, uptime: isTimed ? said : nil, arrivedAt: said + 0.1 + delay))
            }
        }

        /// `zero` of the test's clock is `start` on the wall.
        mutating func drain(zero start: Date) -> [YapUtterance] {
            var finished: [YapAmbientCaptureCore.Captured] = []
            queue.take { samples, packet in
                let latest = packet.arrivedAt - Double(packet.count) / 16_000
                timeline.note(at: core.nextSampleTime, saidAt: packet.uptime, noLaterThan: latest)
                finished += core.append(samples)
            }
            for captured in finished {
                let uptime = timeline.uptime(at: captured.utterance.startOffset) ?? .nan
                trail.note(captured.utterance, meetingId: nil, startedAt: start.addingTimeInterval(uptime))
            }
            return finished.map(\.utterance)
        }
    }

    func testAMarkFindsTheStartOfSpeechThatWaitedInABacklog() throws {
        // The timer is held up. A second of speech and two and a half of quiet wait for Mark,
        // which puts the thought at 0 s: counted from when it is cut, it began at 1.3 s.
        for (isTimed, delay) in [(true, 0.0), (false, 0.0), (true, 0.2)] {
            var backlog = Backlog()
            backlog.write(speech(1) + silence(2.5), saidAt: 0, delay: delay, isTimed: isTimed)
            XCTAssertEqual(backlog.drain(zero: start).count, 1)

            let now = start.addingTimeInterval(3.5 + delay)
            let recent = backlog.trail.recent(at: now, in: backlog.core)
            XCTAssertEqual(recent.count, 1)
            XCTAssertEqual(try XCTUnwrap(recent.first).startedAt.timeIntervalSince(start), 0, accuracy: 0.01)
            let mark = YapMarkSnapper.snap(
                tapOffsetSeconds: 4.5 + delay,
                utteranceWindows: YapMarkSnapper.windows(recent, inAmbientSince: start.addingTimeInterval(-1))
            )
            XCTAssertEqual(mark.offsetSeconds, 1, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(mark.startedAt).timeIntervalSince(start), 0, accuracy: 0.01)
        }
    }

    func testEverySentenceOfABacklogKeepsItsOwnTime() {
        var backlog = Backlog()
        backlog.write(speech(1) + silence(2), saidAt: 0)
        // A pause of five minutes: the audio runs on, the time does not.
        backlog.write(speech(1) + silence(2), saidAt: 303)
        let said = backlog.drain(zero: start)
        XCTAssertEqual(said.map(\.startOffset), [0, 2.7])
        let starts = backlog.trail.recent(at: start, in: backlog.core).map { $0.startedAt.timeIntervalSince(start) }
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(starts[0], 0, accuracy: 0.01)
        // The quiet kept in front of it is from before the pause.
        XCTAssertEqual(starts[1], 2.7, accuracy: 0.01)
        XCTAssertEqual(backlog.timeline.uptime(at: 3) ?? 0, 303, accuracy: 0.01)
    }

    func testTimelineTakesTheTimeTheAudioWasSaidAt() {
        var timeline = YapCaptureTimeline()
        XCTAssertNil(timeline.uptime(at: 0))
        // No time stamps, and all of it handed over at 3: the last of it was said at 3 at the
        // latest, and so the first of it at 0.
        for index in 0..<30 {
            timeline.note(at: Double(index) * 0.1, saidAt: nil, noLaterThan: 2.9)
        }
        XCTAssertEqual(timeline.uptime(at: 0) ?? -1, 0, accuracy: 0.001)

        // Later than it can have been, or from another age: not what the time stamp says.
        for stamp in [50.0, 3.0] {
            timeline.reset()
            timeline.note(at: 0, saidAt: stamp, noLaterThan: 10)
            XCTAssertEqual(timeline.uptime(at: 1), 11)
        }

        // A microphone whose clock is off by a ten-thousandth, for three hours.
        for rate in [0.9999, 1.0001] {
            timeline.reset()
            for second in 0..<10_800 {
                timeline.note(at: Double(second), saidAt: Double(second) * rate, noLaterThan: Double(second) * rate)
            }
            XCTAssertEqual(timeline.uptime(at: 10_799) ?? 0, 10_799 * rate, accuracy: 0.06)
        }
        timeline.reset()
        XCTAssertNil(timeline.uptime(at: 0))
    }

    func testTimelineKeepsNoTimeThatIsNotANumber() {
        let bad: [TimeInterval] = [.nan, .infinity, -.infinity]
        for value in bad {
            // Nothing to go by: as if it had not been noted.
            for (position, said, latest) in [(0, value, value), (0, 100, value), (0, nil, value), (value, 100, 100)]
                as [(TimeInterval, TimeInterval?, TimeInterval)] {
                var timeline = YapCaptureTimeline()
                timeline.note(at: position, saidAt: said, noLaterThan: latest)
                XCTAssertEqual(timeline, YapCaptureTimeline(), "\(position) \(String(describing: said)) \(latest)")
                XCTAssertNil(timeline.uptime(at: 0))

                // Nor does it change what is known, or what comes next.
                timeline.note(at: 0, saidAt: 100, noLaterThan: 100)
                let known = timeline
                timeline.note(at: position.isFinite ? 1 : position, saidAt: said, noLaterThan: latest)
                XCTAssertEqual(timeline, known)
                timeline.note(at: 2, saidAt: 102, noLaterThan: 102)
                XCTAssertEqual(timeline.uptime(at: 1), 101)
                XCTAssertEqual(timeline.uptime(at: 2), 102)
            }

            // Only the time stamp is no good: then it is the latest it can have been.
            var timeline = YapCaptureTimeline()
            timeline.note(at: 0, saidAt: value, noLaterThan: 100)
            XCTAssertEqual(timeline.uptime(at: 1), 101)
            XCTAssertNil(timeline.uptime(at: value))
        }

        // Finite numbers whose sum is not.
        let huge = TimeInterval.greatestFiniteMagnitude
        var timeline = YapCaptureTimeline()
        timeline.note(at: 0, saidAt: huge, noLaterThan: huge)
        XCTAssertNil(timeline.uptime(at: huge))
        timeline.note(at: huge, saidAt: huge, noLaterThan: huge)
        XCTAssertEqual(timeline.uptime(at: 0), huge)
        XCTAssertEqual(timeline.uptime(at: huge), huge)
        timeline.reset()
        timeline.note(at: -huge, saidAt: nil, noLaterThan: 100)
        timeline.note(at: huge, saidAt: nil, noLaterThan: 100)
        XCTAssertEqual(timeline.uptime(at: -huge), 100)
        XCTAssertEqual(timeline.uptime(at: huge), 100)
    }

    func testMovingATimeBackNeverMakesItInfinite() {
        // Both are finite, but the first one moved back by the difference is not.
        var timeline = YapCaptureTimeline()
        timeline.note(at: 0, saidAt: nil, noLaterThan: -1e308)
        timeline.note(at: 1e308, saidAt: nil, noLaterThan: -1e308)
        XCTAssertEqual(timeline.uptime(at: 0), -1e308)
        XCTAssertEqual(timeline.uptime(at: 1e308), -1e308)

        // Whatever two finite notes say, both places keep a time.
        let huge = TimeInterval.greatestFiniteMagnitude
        let values = [-huge, -1e308, -1, 0, 0.01, 1, 1e308, huge]
        for first in values {
            for second in values where second >= first {
                for earlier in values {
                    for later in values {
                        for (isFirstTimed, isSecondTimed) in [(false, false), (false, true), (true, false), (true, true)] {
                            var timeline = YapCaptureTimeline()
                            timeline.note(at: first, saidAt: isFirstTimed ? earlier : nil, noLaterThan: earlier)
                            timeline.note(at: second, saidAt: isSecondTimed ? later : nil, noLaterThan: later)
                            let notes = "\(first): \(earlier), \(second): \(later)"
                            XCTAssertNotNil(timeline.uptime(at: first), notes)
                            XCTAssertNotNil(timeline.uptime(at: second), notes)
                        }
                    }
                }
            }
        }
    }

    func testAClockSetBackLeavesTheTimesBeforeItAlone() {
        // With time stamps, and without.
        for isTimed in [true, false] {
            func note(_ timeline: inout YapCaptureTimeline, at position: TimeInterval, _ time: TimeInterval) {
                timeline.note(at: position, saidAt: isTimed ? time : nil, noLaterThan: time)
            }
            var timeline = YapCaptureTimeline()
            note(&timeline, at: 0, 100)
            note(&timeline, at: 1, 90)
            for _ in 0..<2 {
                XCTAssertEqual(timeline.uptime(at: 0), 100)
                XCTAssertEqual(timeline.uptime(at: 0.5), 100.5)
                XCTAssertEqual(timeline.uptime(at: 1), 90)
                XCTAssertEqual(timeline.uptime(at: 2), 91)
                // The audio runs on from there.
                note(&timeline, at: 2, 91)
            }

            // Set back to a time that is still later than where the audio began.
            timeline.reset()
            for second in 0...10 {
                note(&timeline, at: Double(second), 100 + Double(second))
            }
            note(&timeline, at: 11, 105)
            XCTAssertEqual(timeline.uptime(at: 0), 100)
            XCTAssertEqual(timeline.uptime(at: 10), 110)
            XCTAssertEqual(timeline.uptime(at: 11), 105)

            // Set back over and over: the last ones are kept, each as it was.
            timeline.reset()
            for second in 0..<100 {
                note(&timeline, at: Double(second), 1000 - 10 * Double(second))
            }
            for second in (100 - YapCaptureTimeline.limit)..<100 {
                XCTAssertEqual(timeline.uptime(at: Double(second)), 1000 - 10 * Double(second))
            }
            // What came before those is worked out from the first that is left.
            let first = Double(100 - YapCaptureTimeline.limit)
            XCTAssertEqual(timeline.uptime(at: first - 1), 1000 - 10 * first - 1)
        }

        // By less than the audio lasts: with time stamps that shows as well.
        var timeline = YapCaptureTimeline()
        timeline.note(at: 0, saidAt: 100, noLaterThan: 100)
        timeline.note(at: 1, saidAt: 100.5, noLaterThan: 100.5)
        XCTAssertEqual(timeline.uptime(at: 0), 100)
        XCTAssertEqual(timeline.uptime(at: 1), 100.5)
    }

    func testAudioWithoutTimeStampsThatWaitedIsNotAClockSetBack() {
        // Three seconds, all handed over at 3 and taken in half a second at a time, each half
        // in tenths. Where a half begins, the latest it can have been said is before that of
        // the tenth ahead of it.
        for isLastTimed in [false, true] {
            var timeline = YapCaptureTimeline()
            for tenth in 0..<30 {
                timeline.note(
                    at: Double(tenth) / 10,
                    saidAt: isLastTimed && tenth == 29 ? 2.9 : nil,
                    noLaterThan: 2.5 + Double(tenth % 5) / 10
                )
            }
            // The first of it was said before what came after it.
            XCTAssertEqual(timeline.uptime(at: 0) ?? -1, 0, accuracy: 0.001)
            XCTAssertEqual(timeline.uptime(at: 2.9) ?? -1, 2.9, accuracy: 0.001)
        }
    }

    func testTimelineTakesPlacesInOrder() {
        var timeline = YapCaptureTimeline()
        timeline.note(at: 0, saidAt: 100, noLaterThan: 100)
        timeline.note(at: 5, saidAt: 105, noLaterThan: 105)
        // A place that has been passed says nothing any more, whatever its time.
        let known = timeline
        for time in [50.0, 103, 500] {
            timeline.note(at: 3, saidAt: time, noLaterThan: time)
            XCTAssertEqual(timeline, known)
        }
        // The same place again: the later note counts from there on, and only from there on.
        for time in [95.0, 300, 80] {
            timeline.note(at: 5, saidAt: time, noLaterThan: time)
            XCTAssertEqual(timeline.uptime(at: 0), 100)
            XCTAssertEqual(timeline.uptime(at: 4), 104)
            XCTAssertEqual(timeline.uptime(at: 5), time)
            XCTAssertEqual(timeline.uptime(at: 6), time + 1)
        }
    }

    func testTheCaptureDatesUtterancesByTheirAudio() throws {
        let box = try source("Yap/Services/YapAmbientCapture.swift")
        let drain = try XCTUnwrap(box.components(separatedBy: "    private func drain() {").last?
            .components(separatedBy: "\n    }\n").first)
        let noted = try XCTUnwrap(drain.range(of: "timeline.note("))
        let appended = try XCTUnwrap(drain.range(of: "core.append("))
        let delivered = try XCTUnwrap(drain.range(of: "deliver(captured, to: continuation)"))
        XCTAssertLessThan(noted.lowerBound, appended.lowerBound)
        XCTAssertLessThan(appended.lowerBound, delivered.lowerBound)
        XCTAssertTrue(box.contains("startedAt: date(at: captured.utterance.startOffset)"))
        XCTAssertTrue(box.contains("currentStartedAt: core.currentUtteranceStart.flatMap(date(at:))"))
        XCTAssertFalse(box.contains("silenceToFlush"), "how long the quiet ran is in the audio")
    }

    // MARK: - The Bookmark

    func testBookmarkKeepsTheRawTap() throws {
        let store = makeStore()
        let mark = YapMomentBookmark(timestamp: start, source: .meeting, sessionId: UUID(), offsetSeconds: 31, rawTapOffsetSeconds: 42)
        store.appendBookmark(mark)
        XCTAssertEqual(store.loadBookmarks(), [mark])
        XCTAssertEqual(mark.offsetLabel, "0:31")
        XCTAssertTrue(mark.isSnapped)
        XCTAssertFalse(YapMomentBookmark(offsetSeconds: 31, rawTapOffsetSeconds: 31).isSnapped)
    }

    func testBookmarksFromBeforeTheRawTapStillLoad() throws {
        let json = #"{"id":"6F1E8C1E-1111-4222-8333-944455556666","timestamp":0,"source":"ambient","offsetSeconds":12.5}"#
        let old = try JSONDecoder().decode(YapMomentBookmark.self, from: Data(json.utf8))
        XCTAssertEqual(old.offsetSeconds, 12.5)
        XCTAssertNil(old.rawTapOffsetSeconds)
        XCTAssertFalse(old.isSnapped)
        // And one without it is written as it always was.
        let written = try XCTUnwrap(String(data: JSONEncoder().encode(old), encoding: .utf8))
        XCTAssertFalse(written.contains("rawTapOffsetSeconds"))
    }

    func testSnappedMarkPointsAtItsOwnTurn() {
        func turn(_ offset: Double) -> YapTranscriptTurn {
            YapTranscriptTurn(speaker: "Speaker 1", text: "\(offset)", timestamp: start.addingTimeInterval(offset), source: .meeting)
        }
        let turns = [turn(10), turn(20), turn(22)]
        func text(_ offset: Double, snapped: Bool) -> String? {
            YapMeetingLibrary.turn(for: YapMomentBookmark(
                timestamp: start.addingTimeInterval(offset), offsetSeconds: offset,
                rawTapOffsetSeconds: snapped ? offset + 5 : nil
            ), in: turns)?.text
        }
        // The turn was written down a moment later than the mark worked out.
        XCTAssertEqual(text(19.2, snapped: true), "20.0")
        XCTAssertEqual(text(20.8, snapped: true), "20.0")
        XCTAssertEqual(text(15, snapped: true), "10.0")
        XCTAssertEqual(text(19.2, snapped: false), "10.0")
    }

    /// `NSLock` cannot be taken twice. `drain` has it when it delivers an utterance, so a
    /// `deliver` that took it as well would hang the capture at the end of the first sentence.
    func testAnUtteranceIsNotedUnderTheLockThatIsAlreadyHeld() throws {
        let box = try source("Yap/Services/YapAmbientCapture.swift")
        func body(from start: String, to end: String) throws -> String {
            let rest = box.components(separatedBy: start)
            XCTAssertEqual(rest.count, 2, start)
            return try XCTUnwrap(rest.last?.components(separatedBy: end).first)
        }
        for held in [
            try body(from: "    private func drain() {", to: "\n    }\n"),
            try body(from: "    private func deliver(", to: "\n    }\n"),
        ] {
            XCTAssertFalse(held.contains("lock()"), held)
        }
        // So everybody else hands over before letting go of it.
        let callers = box.components(separatedBy: "        deliver(last, to: continuation)\n")
        XCTAssertEqual(callers.count - 1, 4)
        for after in callers.dropFirst() {
            XCTAssertTrue(after.hasPrefix("        lock.unlock()\n"))
        }
        // A mark counts what the microphone has delivered and nobody has taken in yet.
        let recent = try body(from: "    private func recentUtterances(at now: Date)", to: "\n    }\n")
        let drained = try XCTUnwrap(recent.range(of: "drain()"))
        XCTAssertNotNil(recent.range(of: "trail.recent(", range: drained.upperBound..<recent.endIndex))
    }

    func testMarkMomentMovesTheTimeWithTheOffset() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        let body = try XCTUnwrap(bridge.components(separatedBy: "func markMoment() -> YapMomentBookmark? {").last?
            .components(separatedBy: "var canMarkMoment").first)
        XCTAssertTrue(body.contains("timestamp: max(meeting.startedAt, mark.startedAt ?? now)"))
        XCTAssertTrue(body.contains("timestamp: mark.startedAt ?? now"))
        XCTAssertEqual(body.components(separatedBy: "offsetSeconds: mark.offsetSeconds").count - 1, 2)
        XCTAssertEqual(body.components(separatedBy: "rawTapOffsetSeconds: mark.rawTapOffsetSeconds").count - 1, 2)
    }

    // MARK: - Copies

    func testOnlyCopyButtonsWriteTheUniversalClipboard() throws {
        let local = "UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])"
        for (path, button) in [
            ("Yap/Services/YapDictationBridge.swift", "func copyToClipboard(_ text: String) {\n        UIPasteboard.general.string = text"),
            ("YapKeyboard/KeyboardViewController.swift", "private func copyByHand(_ text: String) {\n        UIPasteboard.general.string = text"),
        ] {
            let code = try source(path)
            XCTAssertEqual(code.components(separatedBy: "UIPasteboard.general.string =").count - 1, 1, path)
            XCTAssertTrue(code.contains(button), path)
            XCTAssertEqual(code.components(separatedBy: local).count - 1, 1, path)
            // The type a Copy button writes. Some apps paste that one and not its parent.
            XCTAssertFalse(code.contains("UTType.plainText"), path)
        }
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        // All five copy the text with its days resolved, and none what was only said.
        XCTAssertEqual(bridge.components(separatedBy: "copyAutomatically(delivered)").count - 1, 5)
        XCTAssertEqual(bridge.components(separatedBy: "copyAutomatically(").count - 1, 6, "those and the function")
        XCTAssertFalse(try source("YapKeyboard/KeyboardViewController.swift").contains("import AVF"))
    }

    // MARK: - Gaps

    private func gap(
        _ from: Double, _ to: Double, _ reason: YapRecordingPauseReason = .user, session: UUID? = nil
    ) -> YapTimelineGapSpan {
        YapTimelineGapSpan(startDate: start.addingTimeInterval(from), endDate: start.addingTimeInterval(to), reason: reason, sessionId: session)
    }

    func testGapsSayWhatHappened() {
        XCTAssertEqual(gap(0, 720, .interruption).label, "On a call · 12 min")
        XCTAssertEqual(gap(0, 2700, .lidClosed).label, "Lid closed · 45 min")
        XCTAssertEqual(gap(0, 480, .user).label, "Paused · 8 min")
        XCTAssertEqual(gap(0, 120, .dictation).label, "Dictating · 2 min")
        XCTAssertEqual(gap(0, 480, .user).accessibilityLabel, "Not recorded. Paused, 8 min")
    }

    func testGapDurations() {
        for (seconds, label) in [
            (0.0, "0 sec"), (45, "45 sec"), (59.7, "1 min"), (89, "1 min"), (90, "2 min"),
            (3599, "1 hr"), (3600, "1 hr"), (3900, "1 hr 5 min"), (-5, "0 sec"), (.nan, "0 sec"),
        ] {
            XCTAssertEqual(YapTimelineGapSpan.durationLabel(seconds), label, "\(seconds)")
        }
    }

    func testTinyGapsAreLeftOut() {
        let kept = gap(100, 115)
        XCTAssertEqual(YapTimelineGapSpan.coalesced([gap(0, 14.9), kept]), [kept])
    }

    func testAdjacentGapsForOneReasonAreJoined() {
        let first = gap(100, 400, .interruption)
        let joined = YapTimelineGapSpan.coalesced([gap(403, 820, .interruption), first])
        XCTAssertEqual(joined.map(\.label), ["On a call · 12 min"])
        XCTAssertEqual(joined.first?.id, first.id)
        // Short ones that add up are worth a line; one inside another changes nothing.
        XCTAssertEqual(YapTimelineGapSpan.coalesced([gap(0, 10), gap(12, 22)]).map(\.duration), [22])
        XCTAssertEqual(YapTimelineGapSpan.coalesced([gap(0, 100), gap(20, 50)]).map(\.duration), [100])
        // Another reason, another meeting, or something recorded in between keeps them apart.
        XCTAssertEqual(YapTimelineGapSpan.coalesced([gap(0, 60), gap(60, 120, .interruption)]).count, 2)
        XCTAssertEqual(YapTimelineGapSpan.coalesced([gap(0, 60, session: UUID()), gap(60, 120, session: UUID())]).count, 2)
        XCTAssertEqual(YapTimelineGapSpan.coalesced([gap(0, 60), gap(66, 120)]).count, 2)
    }

    func testRecorderPutsEachStretchDownToItsReason() {
        let meeting = UUID()
        var recorder = YapTimelineGapRecorder()
        func at(_ offset: Double, _ reasons: Set<YapRecordingPauseReason>, on: Bool = true, in session: UUID? = nil) -> YapTimelineGapSpan? {
            recorder.update(isCapturing: on, sessionId: session, reasons: reasons, at: start.addingTimeInterval(offset))
        }
        // Nothing is on: a dictation by itself is no gap.
        XCTAssertNil(at(0, [.dictation], on: false))
        XCTAssertNil(recorder.currentReason)

        XCTAssertNil(at(10, [], in: meeting))
        XCTAssertNil(at(20, [.interruption], in: meeting))
        // Pause pressed during the call: it is still the call's gap until the call ends.
        XCTAssertNil(at(30, [.interruption, .user], in: meeting))
        let call = at(740, [.user], in: meeting)
        XCTAssertEqual(call?.label, "On a call · 12 min")
        XCTAssertEqual(call?.sessionId, meeting)
        XCTAssertEqual(recorder.currentReason, .user)
        // Stopped while paused: the pause ends with the meeting.
        XCTAssertEqual(at(1220, [], on: false)?.label, "Paused · 8 min")
        XCTAssertNil(at(1230, [], on: false))
    }

    func testRecorderKeepsAmbientAndMeetingGapsApart() {
        let meeting = UUID()
        var recorder = YapTimelineGapRecorder()
        XCTAssertNil(recorder.update(isCapturing: true, sessionId: nil, reasons: [.interruption], at: start))
        let ambient = recorder.update(isCapturing: true, sessionId: meeting, reasons: [.interruption], at: start.addingTimeInterval(60))
        XCTAssertNotNil(ambient)
        XCTAssertNil(ambient?.sessionId)
        XCTAssertEqual(ambient?.duration, 60)
        let inMeeting = recorder.update(isCapturing: true, sessionId: meeting, reasons: [], at: start.addingTimeInterval(90))
        XCTAssertEqual(inMeeting?.sessionId, meeting)
        XCTAssertEqual(inMeeting?.duration, 30)
    }

    func testRecorderSurvivesAClockThatIsSetBack() {
        var recorder = YapTimelineGapRecorder()
        func at(_ offset: Double, _ reasons: Set<YapRecordingPauseReason>) -> YapTimelineGapSpan? {
            recorder.update(isCapturing: true, sessionId: nil, reasons: reasons, at: start.addingTimeInterval(offset))
        }
        // Set back an hour before anything else was heard of it: there is no telling.
        XCTAssertNil(at(4000, [.user]))
        XCTAssertNil(at(400, []))
        XCTAssertNil(recorder.currentReason)
        // The next one is a gap like any other.
        XCTAssertNil(at(500, [.user]))
        XCTAssertEqual(at(980, [])?.label, "Paused · 8 min")

        // Seen to hold for five minutes before the clock moved: that much is certain.
        XCTAssertNil(at(4000, [.interruption]))
        XCTAssertNil(at(4300, [.interruption, .user]))
        XCTAssertNil(at(700, [.interruption, .user]))
        let call = at(720, [.user])
        XCTAssertEqual(call?.startDate, start.addingTimeInterval(4000))
        XCTAssertEqual(call?.endDate, start.addingTimeInterval(4300))
        // What comes after it counts from the new time.
        let after = at(840, [])
        XCTAssertEqual(after?.startDate, start.addingTimeInterval(720))
        XCTAssertEqual(after?.label, "Paused · 2 min")

        // Set back and put right again while it holds: its beginning has not moved.
        XCTAssertNil(at(2000, [.user]))
        XCTAssertNil(at(1000, [.user]))
        let paused = at(2480, [])
        XCTAssertEqual(paused?.startDate, start.addingTimeInterval(2000))
        XCTAssertEqual(paused?.label, "Paused · 8 min")
    }

    func testAClockSetBackPartOfTheWayKeepsWhatWasSeen() {
        var recorder = YapTimelineGapRecorder()
        func at(_ offset: Double, _ reasons: Set<YapRecordingPauseReason>) -> YapTimelineGapSpan? {
            recorder.update(isCapturing: true, sessionId: nil, reasons: reasons, at: start.addingTimeInterval(offset))
        }
        // Seen until 400, and over at 110 by a clock that was set back, though not to before 100.
        XCTAssertNil(at(100, [.interruption]))
        XCTAssertNil(at(400, [.interruption]))
        let call = at(110, [])
        XCTAssertEqual(call?.startDate, start.addingTimeInterval(100))
        XCTAssertEqual(call?.endDate, start.addingTimeInterval(400))
        XCTAssertEqual(call?.duration, 300)
        // Long enough to be shown, which ten seconds were not.
        XCTAssertEqual(YapTimelineGapSpan.coalesced([call].compactMap { $0 }).map(\.label), ["On a call · 5 min"])
    }

    func testClearingTheTimelineForgetsAPauseThatStillHolds() {
        // For what is left of the pause after the clear, and how long a gap that leaves.
        for (rest, shown) in [(1.0, [TimeInterval]()), (30, [30])] {
            let store = makeStore()
            let meeting = UUID()
            var recorder = YapTimelineGapRecorder()
            func at(_ offset: Double, _ reasons: Set<YapRecordingPauseReason>) {
                let ended = recorder.update(
                    isCapturing: true, sessionId: meeting, reasons: reasons, at: start.addingTimeInterval(offset))
                if let ended { store.appendTimelineGap(ended) }
            }
            at(0, [.user])
            // Still seen to hold, by whatever else changed in the meantime.
            at(15, [.user, .interruption])
            store.clearTimelineGaps()
            recorder.restart(at: start.addingTimeInterval(20))
            XCTAssertEqual(recorder.currentReason, .user)
            at(20 + rest, [])

            let gaps = store.loadTimelineGaps()
            XCTAssertEqual(gaps.map(\.duration), shown)
            for gap in gaps {
                XCTAssertEqual(gap.startDate, start.addingTimeInterval(20))
                XCTAssertEqual(gap.sessionId, meeting)
            }
        }
    }

    func testClearingTheTimelineWithNothingPausedBeginsNoGap() {
        var recorder = YapTimelineGapRecorder()
        recorder.restart(at: start)
        XCTAssertEqual(recorder, YapTimelineGapRecorder())
        XCTAssertNil(recorder.update(isCapturing: true, sessionId: nil, reasons: [], at: start.addingTimeInterval(60)))

        // The clock was set back since the pause began: nothing of it is left either.
        XCTAssertNil(recorder.update(isCapturing: true, sessionId: nil, reasons: [.user], at: start.addingTimeInterval(4000)))
        recorder.restart(at: start.addingTimeInterval(100))
        let ended = recorder.update(isCapturing: true, sessionId: nil, reasons: [], at: start.addingTimeInterval(101))
        XCTAssertEqual(ended?.startDate, start.addingTimeInterval(100))
        XCTAssertEqual(ended?.duration, 1)
    }

    func testEveryWayToClearTheGapsForgetsTheOneThatHolds() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        func body(_ function: String) throws -> String {
            try XCTUnwrap(bridge.components(separatedBy: function).last?.components(separatedBy: "\n    }\n").first)
        }
        let forget = try body("private func forgetTimelineGaps() {")
        XCTAssertTrue(forget.contains("store.clearTimelineGaps()"))
        XCTAssertTrue(forget.contains("gapRecorder.restart(at: Date())"))
        // Nobody clears them past it.
        XCTAssertEqual(bridge.components(separatedBy: "clearTimelineGaps()").count - 1, 1)
        XCTAssertTrue(try body("    func clearAmbientTurns() {").contains("forgetTimelineGaps()"))
        XCTAssertTrue(try body("    func seedSampleConversation() {").contains("forgetTimelineGaps()"))
    }

    func testShortGapsInARowAddUpInTheStore() {
        let store = makeStore()
        let first = gap(0, 10)
        XCTAssertTrue(store.appendTimelineGap(first).isEmpty, "too short to show by itself")
        XCTAssertTrue(store.loadTimelineGaps().isEmpty)
        let joined = store.appendTimelineGap(gap(12, 22))
        XCTAssertEqual(joined.map(\.duration), [22])
        XCTAssertEqual(joined.first?.id, first.id)
        XCTAssertEqual(store.loadTimelineGaps(), joined)

        // Too far apart, for another reason, or in another meeting, they stay too short.
        store.clearTimelineGaps()
        store.appendTimelineGap(gap(100, 110))
        store.appendTimelineGap(gap(116, 126))
        store.appendTimelineGap(gap(127, 137, .interruption))
        store.appendTimelineGap(gap(138, 148, .interruption, session: UUID()))
        XCTAssertTrue(store.loadTimelineGaps().isEmpty)
        XCTAssertTrue(store.deleteTimelineGaps(sessionId: UUID()).isEmpty)
    }

    func testShortGapsThatLeadNowhereAreNotKept() {
        // What is kept is what is worth a line, and what the next gap may still carry on from.
        let shown = gap(0, 60)
        let old = gap(100, 108)
        let latest = gap(200, 206)
        XCTAssertEqual(YapTimelineGapSpan.kept([shown, old], adding: latest), [shown, latest])
    }

    func testStoreKeepsGapsTidy() {
        let store = makeStore()
        let meeting = UUID()
        let call = gap(0, 300, .interruption, session: meeting)
        XCTAssertEqual(store.appendTimelineGap(call), [call])
        XCTAssertEqual(store.appendTimelineGap(gap(400, 408, .dictation)).count, 1, "too short to show")
        // It carries on from the call before it.
        XCTAssertEqual(store.appendTimelineGap(gap(303, 310, .interruption, session: meeting)).map(\.duration), [310])
        store.appendTimelineGap(gap(1000, 1480))
        XCTAssertEqual(store.loadTimelineGaps().map(\.label), ["On a call · 5 min", "Paused · 8 min"])
        XCTAssertEqual(store.deleteTimelineGaps(sessionId: meeting).map(\.label), ["Paused · 8 min"])
        XCTAssertEqual(store.loadTimelineGaps().count, 1)
        store.clearTimelineGaps()
        XCTAssertTrue(store.loadTimelineGaps().isEmpty)
    }

    func testStoreKeepsALimitedNumberOfGaps() {
        let store = makeStore()
        for index in 0..<(YapSharedStore.timelineGapLimit + 5) {
            store.appendTimelineGap(gap(Double(index) * 100, Double(index) * 100 + 30))
        }
        let gaps = store.loadTimelineGaps()
        XCTAssertEqual(gaps.count, YapSharedStore.timelineGapLimit)
        XCTAssertEqual(gaps.first?.startDate, start.addingTimeInterval(500))
    }

    // MARK: - Gaps On The Rail

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// Said `seconds` after `start`, 08:00 UTC. Over ten minutes apart, each is a moment.
    private func turn(_ seconds: Double) -> YapTranscriptTurn {
        YapTranscriptTurn(speaker: "You", text: "The plan is ready for Friday.", timestamp: start.addingTimeInterval(seconds))
    }

    /// "moment", "quiet" or the gap's own words, from the top of the rail down.
    private func lines(_ rows: [YapAmbientTimelineRow]) -> [String] {
        rows.map { row in
            switch row {
            case .gap(let gap): return gap.label
            case .trace(let row): return row.id
            case .item(let item): return item.isQuiet ? "quiet" : "moment"
            }
        }
    }

    func testGapsSitBetweenTheDaysItemsWhereTheyBegan() throws {
        let day = try XCTUnwrap(YapAmbientTimeline.days(turns: [turn(0), turn(3600), turn(7200)], calendar: utc).first)
        XCTAssertEqual(lines(YapAmbientTimeline.rows(day.items, gaps: [])), ["moment", "quiet", "moment", "quiet", "moment"])

        // In no order, and with some before the first moment and after the last.
        let gaps = [gap(7300, 7780), gap(-600, -300), gap(60, 3540, .interruption), gap(4000, 4060, .dictation)]
        let rows = YapAmbientTimeline.rows(day.items, gaps: gaps)
        XCTAssertEqual(lines(rows), [
            "Paused · 8 min", "moment",
            // A minute of dictation does not account for an hour.
            "Dictating · 1 min", "quiet", "moment",
            // The call does, so the hour is not called quiet as well.
            "On a call · 58 min", "moment",
            "Paused · 5 min",
        ])
        let starts = rows.map { row -> Date in
            switch row {
            case .gap(let gap): return gap.startDate
            case .trace(let row): return row.start
            case .item(let item): return item.start
            }
        }
        XCTAssertEqual(starts, starts.sorted(by: >), "newest first")
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
        let ids = Set(rows.map(\.id))
        XCTAssertTrue(day.items.filter { !$0.isQuiet }.allSatisfy { ids.contains($0.id) }, "the scrubber scrolls to an item by its id")
    }

    func testSeveralGapsCanAccountForOneQuietStretch() throws {
        let day = try XCTUnwrap(YapAmbientTimeline.days(turns: [turn(0), turn(3600)], calendar: utc).first)
        let two = [gap(100, 1600, .interruption), gap(1600, 3300)]
        XCTAssertEqual(
            lines(YapAmbientTimeline.rows(day.items, gaps: two)),
            ["moment", "Paused · 28 min", "On a call · 25 min", "moment"]
        )
    }

    func testGapsAreForTheWholeDayOnly() throws {
        let day = try XCTUnwrap(YapAmbientTimeline.days(turns: [turn(0)], calendar: utc).first)
        for filter in [YapAmbientFilter.bookmarked, .visuals] {
            XCTAssertTrue(YapAmbientTimeline.rows(day.items, gaps: [gap(60, 600)], filter: filter).isEmpty)
        }
        // A day with nothing in it but gaps, and one with nothing at all.
        XCTAssertEqual(lines(YapAmbientTimeline.rows([], gaps: [gap(0, 60), gap(100, 220)])), ["Paused · 2 min", "Paused · 1 min"])
        XCTAssertTrue(YapAmbientTimeline.rows([], gaps: []).isEmpty)
    }

    func testEachGapIsOnTheDayItBeganOn() {
        let morning = gap(0, 60)
        let evening = gap(600, 720, .interruption)
        // Begins at 23:00 and ends the next day.
        let overnight = gap(15 * 3600, 25 * 3600)
        let next = gap(30 * 3600, 30 * 3600 + 60)
        let days = YapAmbientTimeline.gapsByDay([morning, evening, overnight, next], isPrivacyLocked: false, calendar: utc)
        XCTAssertEqual(days, ["2027-01-15": [morning, evening, overnight], "2027-01-16": [next]])
        XCTAssertTrue(YapAmbientTimeline.gapsByDay([], isPrivacyLocked: false, calendar: utc).isEmpty)
    }

    func testPrivacyLockHidesEveryGap() throws {
        let gaps = [gap(60, 3540, .interruption), gap(4000, 4300)]
        let locked = YapAmbientTimeline.gapsByDay(gaps, isPrivacyLocked: true, calendar: utc)
        XCTAssertTrue(locked.isEmpty, "not even the days they were on")
        // The rail is then what it was before there were gaps, its quiet row included.
        let day = try XCTUnwrap(YapAmbientTimeline.days(turns: [turn(0), turn(3600)], calendar: utc).first)
        XCTAssertEqual(
            YapAmbientTimeline.rows(day.items, gaps: locked[day.key] ?? []),
            day.items.map(YapAmbientTimelineRow.item)
        )

        // Settings that cannot be read count as locked, so gaps stay hidden then too.
        let suite = "test.yap.craft-c5.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set("not settings", forKey: "yap.shared.settings.v1")
        let store = makeStore(defaults: defaults)
        XCTAssertTrue(YapAmbientTimeline.gapsByDay(gaps, isPrivacyLocked: store.loadSettings().privacyLockEnabled).isEmpty)
    }

    func testTheAmbientTabGetsItsGapsFromTheLockedSource() throws {
        let tab = try source("Yap/Views/AmbientTabView.swift")
        XCTAssertTrue(tab.contains("library.ambient.rows(on: dayKey, filter: filter)"))
        XCTAssertTrue(tab.contains("AmbientRailGapRow(gap: gap)"))
        XCTAssertFalse(tab.contains("model.timelineGaps"), "those are there with Privacy Lock on as well")
        let library = try source("Yap/Services/YapEditorialLibraryModel.swift")
        XCTAssertTrue(library.contains("app.$timelineGaps.combineLatest(privacyLock)"))
        XCTAssertTrue(library.contains("YapAmbientTimeline.gapsByDay($0, isPrivacyLocked: $1)"))
        XCTAssertTrue(try source("Yap/Views/AmbientTimelineRows.swift").contains("YapTimelineGapHairlineView(gap: gap)"))
    }

    // MARK: - Rows Worked Out Ahead

    /// Two gaps over the same minutes account for those minutes once.
    func testOverlappingGapsAreNotCountedTwice() throws {
        let day = try XCTUnwrap(YapAmbientTimeline.days(turns: [turn(0), turn(3600)], calendar: utc).first)
        let overlapping = [gap(600, 2160, .interruption), gap(600, 2160)]
        XCTAssertEqual(lines(YapAmbientTimeline.rows(day.items, gaps: overlapping)).filter { $0 == "quiet" }.count, 1,
                       "26 of 60 minutes are explained, not 52")
        // One that reaches over two others that are apart: 42 minutes, not 62.
        let over = [gap(600, 3120), gap(900, 1500, .interruption), gap(2000, 2600, .interruption)]
        XCTAssertEqual(lines(YapAmbientTimeline.rows(day.items, gaps: over)).filter { $0 == "quiet" }.count, 1)
    }

    /// The one walk down both lists says what going over every gap for every row would.
    func testRowsMatchAPlainMergeOnManyDays() {
        var seed: UInt64 = 5
        func random(_ limit: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(limit))
        }
        var quietKept = 0
        var quietLeftOut = 0
        for _ in 0..<300 {
            // Marks are points in time, so every minute here is a whole one.
            let marks = Set((0..<(1 + random(8))).map { _ in random(600) }).map { minute in
                YapAmbientTimelineItem.bookmark(YapMomentBookmark(timestamp: start.addingTimeInterval(Double(minute) * 60)))
            }
            let items = YapAmbientTimeline.withQuietGaps(marks)
            let gaps = (0..<random(14)).map { _ -> YapTimelineGapSpan in
                let from = random(600)
                return gap(Double(from) * 60, Double(from + 1 + random(90)) * 60)
            }
            let minutes = Set(gaps.flatMap { gap -> [Int] in
                Array(Int(gap.startDate.timeIntervalSince(start)) / 60 ..< Int(gap.endDate.timeIntervalSince(start)) / 60)
            })
            let kept = items.filter { item in
                guard case .quiet(let quiet) = item else { return true }
                let all = Int(quiet.start.timeIntervalSince(start)) / 60 ..< Int(quiet.end.timeIntervalSince(start)) / 60
                let explained = all.filter(minutes.contains).count
                let isLeftOut = explained > 0 && all.count - explained < 10
                if isLeftOut { quietLeftOut += 1 } else { quietKept += 1 }
                return !isLeftOut
            }
            let rows = YapAmbientTimeline.rows(items, gaps: gaps)
            XCTAssertEqual(rows.compactMap { row -> YapAmbientTimelineItem? in
                if case .item(let item) = row { return item }
                return nil
            }, kept)
            XCTAssertEqual(Set(rows.filter(\.isGap).map(\.id)), Set(gaps.map { "gap-" + $0.id.uuidString }))
            let starts = rows.map { row -> Date in
                switch row {
                case .gap(let gap): return gap.startDate
                case .trace(let row): return row.start
                case .item(let item): return item.start
                }
            }
            XCTAssertEqual(starts, starts.sorted(by: >))
        }
        XCTAssertGreaterThan(quietKept, 50)
        XCTAssertGreaterThan(quietLeftOut, 50)
    }

    func testTheMergeWalksEachListOnce() throws {
        let timeline = try source("YapCore/Sources/YapCore/YapAmbientTimeline.swift")
        let from = try XCTUnwrap(timeline.range(of: "public static func rows("))
        let until = try XCTUnwrap(timeline.range(of: "public static func search("))
        let merge = timeline[from.lowerBound..<until.lowerBound]
        XCTAssertFalse(merge.contains("removeFirst"))
        XCTAssertFalse(merge.contains("gaps.reduce"), "not every gap again for every quiet row")
        XCTAssertTrue(merge.contains("gapIndex += 1"))
        XCTAssertEqual(merge.components(separatedBy: ".sorted").count - 1, 1)
    }

    /// 08:00 on the 14th, with nothing but a call, and two moments on the 15th.
    private func snapshot(isPrivacyLocked: Bool = false) -> YapAmbientTimelineSnapshot {
        var snapshot = YapAmbientTimelineSnapshot()
        snapshot.update(days: YapAmbientTimeline.days(turns: [turn(0), turn(3600)], calendar: utc))
        snapshot.update(gaps: snapshotGaps(isPrivacyLocked: isPrivacyLocked))
        return snapshot
    }

    private let gapOnlyDay = "2027-01-14"
    private let spokenDay = "2027-01-15"
    private lazy var dayBefore = gap(-86_400, -86_400 + 720, .interruption)
    private lazy var betweenMoments = gap(60, 3540, .interruption)

    private func snapshotGaps(isPrivacyLocked: Bool) -> [String: [YapTimelineGapSpan]] {
        YapAmbientTimeline.gapsByDay([dayBefore, betweenMoments], isPrivacyLocked: isPrivacyLocked, calendar: utc)
    }

    func testSnapshotHasTheRowsOfEveryDayAndFilterReady() {
        let snapshot = snapshot()
        XCTAssertEqual(snapshot.dayKeys, [gapOnlyDay, spokenDay])
        XCTAssertEqual(lines(snapshot.rows(on: gapOnlyDay)), ["On a call · 12 min"])
        XCTAssertEqual(lines(snapshot.rows(on: spokenDay)), ["moment", "On a call · 58 min", "moment"])
        for filter in YapAmbientFilter.allCases {
            XCTAssertEqual(
                snapshot.rows(on: spokenDay, filter: filter),
                YapAmbientTimeline.rows(snapshot.day(spokenDay).items, gaps: [betweenMoments], filter: filter)
            )
        }
        XCTAssertTrue(snapshot.day(gapOnlyDay).isEmpty)
        XCTAssertTrue(snapshot.rows(on: "2027-01-01").isEmpty)
    }

    func testSnapshotWorksOutOnlyTheDaysThatChanged() {
        var snapshot = snapshot()
        let before = snapshot
        // The same again, as when something else about the app has changed.
        XCTAssertEqual(snapshot.update(days: before.days), [])
        XCTAssertEqual(snapshot.update(gaps: snapshotGaps(isPrivacyLocked: false)), [])
        XCTAssertEqual(snapshot, before)

        // Something new is said: that day, and not the one before it.
        let longer = YapAmbientTimeline.days(turns: [turn(0), turn(3600), turn(7200)], calendar: utc)
        XCTAssertEqual(snapshot.update(days: longer), [spokenDay])
        XCTAssertEqual(lines(snapshot.rows(on: spokenDay)), ["moment", "quiet", "moment", "On a call · 58 min", "moment"])
        XCTAssertEqual(lines(snapshot.rows(on: gapOnlyDay)), ["On a call · 12 min"])

        // One day's gap goes: that day is worked out again, and with nothing left it is gone.
        XCTAssertEqual(snapshot.update(gaps: [spokenDay: [betweenMoments]]), [gapOnlyDay])
        XCTAssertEqual(snapshot.dayKeys, [spokenDay])

        // Privacy Lock is a change of the gaps.
        XCTAssertEqual(snapshot.update(gaps: snapshotGaps(isPrivacyLocked: true)), [spokenDay])
        XCTAssertFalse(snapshot.hasGaps)
        XCTAssertEqual(lines(snapshot.rows(on: spokenDay)), ["moment", "quiet", "moment", "quiet", "moment"])

        // And the timeline can be cleared.
        XCTAssertEqual(snapshot.update(days: []), [spokenDay])
        XCTAssertEqual(snapshot, YapAmbientTimelineSnapshot())
    }

    func testPrivacyLockLetsGoOfAPickedDayThatHadOnlyGaps() {
        let today = "2027-01-16"
        var snapshot = snapshot()
        snapshot.select(gapOnlyDay)
        XCTAssertEqual(snapshot.selectedDay, gapOnlyDay)
        XCTAssertEqual(snapshot.day(before: spokenDay, today: today), gapOnlyDay)

        snapshot.update(gaps: snapshotGaps(isPrivacyLocked: true))
        XCTAssertNil(snapshot.selectedDay, "back to today")
        XCTAssertTrue(snapshot.rows(on: gapOnlyDay).isEmpty)
        XCTAssertFalse(snapshot.dayKeys.contains(gapOnlyDay))
        XCTAssertNil(snapshot.day(before: spokenDay, today: today), "and no stepping back to it")
        snapshot.select(gapOnlyDay)
        XCTAssertNil(snapshot.selectedDay, "and it cannot be picked")
    }

    /// Lock and unlock, one straight after the other, with nothing drawn in between: nobody
    /// reads the snapshot until both are done, and what they read is all there is to go by.
    func testALockAndUnlockInOneGoStillLetsGoOfThePickedDay() {
        var snapshot = snapshot()
        let before = snapshot
        snapshot.select(gapOnlyDay)
        snapshot.update(gaps: snapshotGaps(isPrivacyLocked: true))
        snapshot.update(gaps: snapshotGaps(isPrivacyLocked: false))
        XCTAssertEqual(snapshot.dayKeys, before.dayKeys, "nothing a redraw could tell apart")
        XCTAssertNil(snapshot.selectedDay)
        XCTAssertEqual(snapshot, before)

        // It is a day like any other again, and can be picked again.
        snapshot.select(gapOnlyDay)
        XCTAssertEqual(snapshot.selectedDay, gapOnlyDay)

        // A day with something else in it was never away.
        snapshot.select(spokenDay)
        snapshot.update(gaps: snapshotGaps(isPrivacyLocked: true))
        XCTAssertEqual(snapshot.selectedDay, spokenDay)
        snapshot.update(gaps: snapshotGaps(isPrivacyLocked: false))
        XCTAssertEqual(snapshot.selectedDay, spokenDay)

        // The same for a timeline that is cleared and filled again.
        let days = snapshot.days
        snapshot.update(gaps: [:])
        snapshot.update(days: [])
        snapshot.update(days: days)
        XCTAssertNil(snapshot.selectedDay)
    }

    /// 5,000 days, and a thousand of each question from the end that is furthest from where a
    /// scan would begin. In processor time, so a busy Mac does not make it slow.
    func testFindingADayDoesNotTakeLongerWithMoreDays() {
        let dates = (0..<5_000).map { start.addingTimeInterval(Double($0 - 4_999) * 86_400) }
        let keys = dates.map { YapVibesDates.dayKey(for: $0, calendar: utc) }
        var snapshot = YapAmbientTimelineSnapshot()
        snapshot.update(days: zip(keys, dates).reversed().map { key, date in
            YapAmbientDay(key: key, items: [.bookmark(YapMomentBookmark(timestamp: date))])
        })
        XCTAssertEqual(snapshot.dayKeys, keys)
        let newest = keys[4_999]

        var wrong = 0
        let began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for step in 0..<1_000 {
            let late = 4_998 - step
            if snapshot.day(after: keys[late], today: newest) != keys[late + 1] { wrong += 1 }
            if snapshot.day(before: keys[step + 1], today: newest) != keys[step] { wrong += 1 }
            if snapshot.day(keys[step]).isEmpty { wrong += 1 }
            snapshot.select(keys[late])
            if snapshot.selectedDay != keys[late] { wrong += 1 }
        }
        let milliseconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began) / 1_000_000
        XCTAssertEqual(wrong, 0)
        XCTAssertLessThan(milliseconds, 100, "a scan of the days takes over a second")
    }

    /// Every key next to, between and beyond the days, against a plain scan.
    func testSteppingMatchesAPlainScan() {
        let days = ["2027-01-03", "2027-01-04", "2027-01-08", "2027-01-15"]
        var snapshot = YapAmbientTimelineSnapshot()
        snapshot.update(gaps: Dictionary(uniqueKeysWithValues: days.map { ($0, [gap(0, 720)]) }))
        let all = (1...17).map { String(format: "2027-01-%02d", $0) }
        for today in all {
            let stops = Set(days + [today]).sorted()
            for key in all {
                XCTAssertEqual(snapshot.day(before: key, today: today), stops.last { $0 < key }, "\(key), today \(today)")
                XCTAssertEqual(snapshot.day(after: key, today: today), stops.first { $0 > key }, "\(key), today \(today)")
            }
        }
    }

    func testTheSearchIsKeptAndFollowsTheTimeline() throws {
        var snapshot = snapshot()
        XCTAssertNil(snapshot.found, "nothing to search for")
        snapshot.search(for: "  ")
        XCTAssertNil(snapshot.found)
        XCTAssertEqual(snapshot.query, "  ", "the field keeps what was typed")

        snapshot.search(for: "friday ")
        let found = try XCTUnwrap(snapshot.found)
        XCTAssertEqual(found.map(\.key), [spokenDay])
        XCTAssertEqual(lines(found[0].rows), ["moment", "moment"], "no quiet rows and no gaps")
        snapshot.search(for: "nowhere")
        XCTAssertEqual(snapshot.found, [], "searched, and nothing found")

        // Something new is said while the search is open, on a new day and on one there was.
        snapshot.search(for: "friday")
        snapshot.update(days: YapAmbientTimeline.days(turns: [turn(0), turn(3600), turn(7200), turn(86_400)], calendar: utc))
        XCTAssertEqual(snapshot.found?.map(\.key), ["2027-01-16", spokenDay])
        XCTAssertEqual(snapshot.found?.map(\.rows.count), [1, 3])
        var fresh = YapAmbientTimelineSnapshot()
        fresh.update(days: snapshot.days)
        fresh.search(for: "friday")
        XCTAssertEqual(snapshot.found, fresh.found, "as if it was searched for now")

        snapshot.update(days: [])
        XCTAssertEqual(snapshot.found, [])
        snapshot.search(for: "")
        XCTAssertNil(snapshot.found)
    }

    func testTodayCanAlwaysBeSteppedTo() {
        let snapshot = snapshot()
        XCTAssertEqual(snapshot.day(before: "2027-01-20", today: "2027-01-20"), spokenDay)
        XCTAssertNil(snapshot.day(after: "2027-01-20", today: "2027-01-20"))
        XCTAssertEqual(snapshot.day(after: spokenDay, today: "2027-01-20"), "2027-01-20")
        XCTAssertEqual(snapshot.day(after: gapOnlyDay, today: "2027-01-20"), spokenDay)
        // The iPhone's clock was set back: days after today, with today between them.
        XCTAssertEqual(snapshot.day(before: spokenDay, today: "2027-01-10"), gapOnlyDay)
        XCTAssertEqual(snapshot.day(before: gapOnlyDay, today: "2027-01-10"), "2027-01-10")
        XCTAssertNil(YapAmbientTimelineSnapshot().day(before: "2027-01-20", today: "2027-01-20"))
    }

    func testTheAmbientTabOnlyReadsItsRows() throws {
        let tab = try source("Yap/Views/AmbientTabView.swift")
        for work in [
            "YapAmbientTimeline.rows(", "YapAmbientTimeline.gapsByDay(", "YapAmbientTimeline.search(",
            "library.ambient.days", ".sorted", "Dictionary(grouping",
        ] {
            XCTAssertFalse(tab.contains(work), "\(work) while the page is being drawn")
        }
        let library = try source("Yap/Services/YapEditorialLibraryModel.swift")
        XCTAssertTrue(library.contains("self?.updateAmbient { $0.update(days: next) }"))
        XCTAssertTrue(library.contains("self?.updateAmbient { $0.update(gaps: next) }"))
    }

    func testTheAmbientTabShowsOnlyDaysTheTimelineHas() throws {
        let tab = try source("Yap/Views/AmbientTabView.swift")
        XCTAssertTrue(tab.contains("library.ambient.selectedDay ?? todayKey"))
        XCTAssertFalse(tab.contains("var selectedDay"), "the timeline has the only copy of what was picked")
        XCTAssertFalse(tab.contains("library.ambient.dayKeys"), "and does not wait for a redraw to let go of it")
        // Privacy Lock gets to the timeline as it is switched, not some time after.
        let library = try source("Yap/Services/YapEditorialLibraryModel.swift")
        for wait in [".receive(on:", ".debounce(", ".throttle("] {
            XCTAssertFalse(library.contains(wait), wait)
        }
    }

    func testGapsSurviveCoding() throws {
        let span = gap(0, 720, .lidClosed, session: UUID())
        XCTAssertEqual(try JSONDecoder().decode(YapTimelineGapSpan.self, from: JSONEncoder().encode(span)), span)
        XCTAssertEqual(gap(10, 5).duration, 0, "never ends before it starts")
    }
}
