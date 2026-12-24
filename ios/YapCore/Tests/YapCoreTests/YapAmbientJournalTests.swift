import Foundation
import XCTest
@testable import YapCore

/// The Ambient timeline as a journal: photos together, silence as space, transcripts by who spoke, and
/// every jump to a photo landing on the group it is in.
final class YapAmbientJournalTests: XCTestCase {
    /// 2027-01-15 08:00 UTC, a Friday.
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let day = "2027-01-15"
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        return calendar
    }

    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    private func turn(_ minutes: Double, _ speaker: String = "Maya", _ text: String = "Okay then.") -> YapTranscriptTurn {
        YapTranscriptTurn(speaker: speaker, text: text, timestamp: at(minutes), source: .ambient)
    }

    private func photo(_ minutes: Double, cover: Bool = false) -> YapVisualMoment {
        YapVisualMoment(capturedAt: at(minutes), kind: .ambientPhoto, useAsDayCover: cover, calendar: utc)
    }

    private func meetingTurn(_ minutes: Double, _ session: UUID) -> YapTranscriptTurn {
        YapTranscriptTurn(speaker: "Maya", text: "Hello.", timestamp: at(minutes), source: .meeting, sessionId: session)
    }

    private func calendar(_ zone: String, firstWeekday: Int = 2) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        calendar.firstWeekday = firstWeekday
        return calendar
    }

    private func gap(_ from: Double, _ to: Double, _ reason: YapRecordingPauseReason = .interruption) -> YapTimelineGapSpan {
        YapTimelineGapSpan(startDate: at(from), endDate: at(to), reason: reason)
    }

    private func snapshot(
        turns: [YapTranscriptTurn] = [], photos: [YapVisualMoment] = [], bookmarks: [YapMomentBookmark] = [],
        gaps: [YapTimelineGapSpan] = [], trace: [YapTraceEvent] = [], locked: Bool = false
    ) -> YapAmbientTimelineSnapshot {
        var snapshot = YapAmbientTimelineSnapshot()
        snapshot.update(days: YapAmbientTimeline.days(turns: turns, bookmarks: bookmarks, visualMoments: photos, calendar: utc))
        snapshot.update(gaps: YapAmbientTimeline.gapsByDay(gaps, isPrivacyLocked: locked, calendar: utc))
        snapshot.update(trace: YapAmbientTimeline.traceByDay(trace, isPrivacyLocked: locked, now: at(600), calendar: utc))
        return snapshot
    }

    private func groups(_ blocks: [YapAmbientJournalBlock]) -> [[UUID]] {
        blocks.compactMap { if case .photos(let moments) = $0 { return moments.map(\.id) } else { return nil } }
    }

    private func interludes(_ blocks: [YapAmbientJournalBlock]) -> [String] {
        blocks.compactMap { if case .interlude(let interlude) = $0 { return interlude.text { _ in "T" } } else { return nil } }
    }

    // MARK: - Photos Together

    func testPhotosTenMinutesApartAreOneGroupAndElevenAreTwo() {
        let near = [photo(0), photo(10), photo(20)]
        XCTAssertEqual(groups(snapshot(photos: near).blocks(on: day)), [near.map(\.id)], "oldest first, whatever they add up to")
        let far = [photo(0), photo(11)]
        XCTAssertEqual(groups(snapshot(photos: far).blocks(on: day)), [[far[1].id], [far[0].id]], "newest group first")
    }

    func testSomethingKeptBetweenTwoPhotosSplitsThem() {
        let photos = [photo(0), photo(8)]
        let mark = YapMomentBookmark(timestamp: at(4))
        XCTAssertEqual(groups(snapshot(photos: photos, bookmarks: [mark]).blocks(on: day)).count, 2)
        // A reason nothing was recorded is not something that was kept. It comes after the group.
        let blocks = snapshot(photos: photos, gaps: [gap(2, 6)]).blocks(on: day)
        XCTAssertEqual(groups(blocks), [photos.map(\.id)])
        XCTAssertEqual(interludes(blocks), ["On a call · 4 min"])
        XCTAssertTrue(blocks.last?.isAside == true)
    }

    func testAGroupKeepsItsIDWhileNewerPhotosJoinIt() {
        let photos = [photo(0), photo(3), photo(6)]
        let before = snapshot(photos: Array(photos.prefix(2))).blocks(on: day)
        let after = snapshot(photos: photos).blocks(on: day)
        XCTAssertEqual(before.map(\.id), after.map(\.id))
        XCTAssertEqual(after.map(\.id), ["photos-\(photos[0].id.uuidString)"])
    }

    func testTheTilesFillTheGroupWithoutOverlapping() {
        XCTAssertEqual((0...6).map(YapPhotoCollage.shown(of:)), [0, 1, 2, 3, 4, 4, 4])
        for count in 1...7 {
            for width in [288.0, 350, 700] {
                for height in [width / YapPhotoCollage.aspect(count: count), 460] {
                    let size = CGSize(width: width, height: height)
                    let tiles = YapPhotoCollage.tiles(count: count, in: size)
                    XCTAssertEqual(tiles.count, YapPhotoCollage.shown(of: count))
                    let bounds = CGRect(origin: .zero, size: size).insetBy(dx: -0.01, dy: -0.01)
                    for (index, tile) in tiles.enumerated() {
                        XCTAssertGreaterThanOrEqual(min(tile.width, tile.height), 44, "\(count) at \(width)")
                        XCTAssertTrue(bounds.contains(tile), "\(count) at \(width)")
                        for other in tiles[(index + 1)...] { XCTAssertFalse(tile.intersects(other), "\(count) at \(width)") }
                    }
                }
            }
        }
        XCTAssertEqual(YapPhotoCollage.tiles(count: 3, in: .zero), [])
    }

    func testPhotosOutOfOrderAreStillOneGroupOldestFirst() {
        // The clock was set back between two of them.
        let photos = [photo(6), photo(0), photo(3)]
        XCTAssertEqual(
            groups(YapAmbientJournal.blocks(photos.map { .item(.visual($0)) })), [[photos[1].id, photos[2].id, photos[0].id]])
        // Far apart is far apart whichever comes first.
        let far = [photo(0), photo(60)]
        XCTAssertEqual(groups(YapAmbientJournal.blocks(far.map { .item(.visual($0)) })), [[far[0].id], [far[1].id]])
    }

    // MARK: - Silence

    func testUnderAnHourOfQuietIsOnlySpace() {
        XCTAssertEqual(interludes(snapshot(photos: [photo(0), photo(59)]).blocks(on: day)), [])
        let hour = snapshot(photos: [photo(0), photo(60)]).blocks(on: day)
        XCTAssertEqual(interludes(hour), ["1 hr quiet"])
        guard case .interlude(let interlude) = hour[1] else { return XCTFail("it is between them") }
        XCTAssertTrue(interlude.isQuiet)
        XCTAssertEqual(interlude.accessibilityText { _ in "" }, "1 hour quiet, nothing saved")
    }

    func testAReasonBeatsQuietAndThereAreTwoPartsAtMost() {
        let photos = [photo(0), photo(200)]
        XCTAssertEqual(interludes(snapshot(photos: photos, gaps: [gap(10, 22)]).blocks(on: day)), ["On a call · 12 min"])
        // Both of a kind count together, the longest reason first, and a third is one too many.
        let many = [gap(10, 20), gap(30, 40), gap(50, 55, .user), gap(60, 61, .dictation)]
        XCTAssertEqual(interludes(snapshot(photos: photos, gaps: many).blocks(on: day)), ["On a call · 20 min · Paused · 5 min"])
        // Minutes two of them share are not counted twice.
        XCTAssertEqual(interludes(snapshot(photos: photos, gaps: [gap(10, 30), gap(20, 30)]).blocks(on: day)), ["On a call · 20 min"])
    }

    func testAPlaceComesBeforeTheReasonAndQuietIsLeftOut() {
        func stay(_ from: Double, _ to: Double) -> YapTraceStay {
            YapTraceStay(
                id: "office", label: "Office", precision: .named, start: at(from).timeIntervalSince1970,
                end: at(to).timeIntervalSince1970, devices: [], eventIds: [])
        }
        let quiet = YapAmbientTimelineRow.item(.quiet(YapAmbientQuietGap(start: at(0), end: at(200))))
        let arrived = YapAmbientTimelineRow.trace(.arrived(stay(20, 100)))
        let left = YapAmbientTimelineRow.trace(.left(stay(20, 100), at: at(100).timeIntervalSince1970))
        func text(_ rows: [YapAmbientTimelineRow]) -> String? { YapAmbientInterlude(rows)?.text { _ in "T" } }
        XCTAssertEqual(text([.gap(gap(30, 42)), arrived, quiet]), "Arrived at Office · T · On a call · 12 min")
        XCTAssertEqual(text([arrived, quiet]), "Arrived at Office · T · 3 hr 20 min quiet")
        XCTAssertEqual(text([left, .gap(gap(30, 42)), arrived]), "Arrived at Office · T · Left Office · T", "two parts at most")
        XCTAssertNil(YapAmbientInterlude([]))
    }

    func testAGapThatEndsBeforeItBeginsSaysNothing() {
        var backwards = gap(20, 30)
        backwards.endDate = at(5)
        XCTAssertNil(YapAmbientInterlude([.gap(backwards)]))
        XCTAssertNil(YapAmbientInterlude([.gap(gap(20, 20))]))
        // It takes nothing from the ones beside it, and does not hide that it was quiet.
        XCTAssertEqual(YapAmbientInterlude([.gap(backwards), .gap(gap(0, 12))])?.text { _ in "" }, "On a call · 12 min")
        let quiet = YapAmbientTimelineRow.item(.quiet(YapAmbientQuietGap(start: at(0), end: at(60))))
        XCTAssertEqual(YapAmbientInterlude([.gap(backwards), quiet])?.text { _ in "" }, "1 hr quiet")
    }

    func testALengthThatIsNoLengthIsNone() {
        XCTAssertEqual(YapAmbientJournal.spokenDuration(3 * 3_600 + 60), "3 hours 1 minute")
        for wrong in [Double.nan, .infinity, -.infinity, -90, 0] {
            XCTAssertEqual(YapAmbientJournal.spokenDuration(wrong), "0 minutes", "\(wrong)")
            XCTAssertEqual(YapEditorialFormat.duration(wrong), "0 sec", "\(wrong)")
        }
    }

    func testThereAreNoGapsUnderPrivacyLockAndOnlyMeetingsAreShown() {
        let photos = [photo(0), photo(200)]
        XCTAssertEqual(interludes(snapshot(photos: photos, gaps: [gap(10, 22)], locked: true).blocks(on: day)), ["3 hr 20 min quiet"])
        var turns = [turn(0)]
        turns += [30.0, 31].map { YapTranscriptTurn(speaker: "Maya", text: "Hello.", timestamp: at($0), source: .meeting, sessionId: UUID(uuidString: "00000000-0000-0000-0000-000000000001")) }
        let locked = snapshot(turns: turns, photos: photos, bookmarks: [YapMomentBookmark(timestamp: at(100))]).blocks(on: day)
            .filter(\.isShownUnderPrivacyLock)
        XCTAssertEqual(locked.count, 1)
        guard case .meeting? = locked.first else { return XCTFail("everything else is hidden, with when it was") }
    }

    // MARK: - Jumps

    func testEveryItemLeadsToTheBlockItIsIn() throws {
        let photos = [photo(0), photo(3), photo(6), photo(100)]
        let snapshot = snapshot(
            turns: [turn(40), turn(41)], photos: photos, bookmarks: [YapMomentBookmark(timestamp: at(70))], gaps: [gap(50, 60)])
        let ids = Set(snapshot.blocks(on: day).map(\.id))
        for item in snapshot.day(day).items where !item.isQuiet {
            let block = try XCTUnwrap(snapshot.blockID(ofItem: item.id, on: day), item.id)
            XCTAssertTrue(ids.contains(block), item.id)
            if case .visual = item { continue }
            XCTAssertEqual(block, item.id, "one thing keeps the id it has everywhere else")
        }
        // The one in the middle, as a link or a search asks for it.
        XCTAssertEqual(snapshot.blockID(ofItem: "visual-\(photos[1].id.uuidString)", on: day), "photos-\(photos[0].id.uuidString)")
        XCTAssertEqual(snapshot.blockID(ofItem: "visual-\(photos[3].id.uuidString)", on: day), "photos-\(photos[3].id.uuidString)")
        XCTAssertNil(snapshot.blockID(ofItem: "visual-gone", on: day))
        XCTAssertNil(snapshot.blockID(ofItem: "visual-\(photos[1].id.uuidString)", on: "2027-01-14"))
    }

    func testTheFiltersHaveBlocksOfTheirOwn() {
        let photos = [photo(0), photo(3)]
        let snapshot = snapshot(turns: [turn(40), turn(41)], photos: photos, bookmarks: [YapMomentBookmark(timestamp: at(40.5))])
        XCTAssertEqual(groups(snapshot.blocks(on: day, filter: .visuals)), [photos.map(\.id)])
        XCTAssertTrue(snapshot.blocks(on: day, filter: .visuals).allSatisfy(\.isTakenInYap))
        XCTAssertEqual(snapshot.blocks(on: day, filter: .bookmarked).count, 1)
        XCTAssertEqual(snapshot.blocks(on: day, filter: .activity), [])
        XCTAssertEqual(snapshot.blocks(on: "2027-01-14"), [])
    }

    // MARK: - Transcript

    func testTheTranscriptIsGroupedByWhoSpeaks() {
        let turns = [
            turn(0, "Maya"), turn(1, " maya "), turn(2.9, "Maya"), turn(3, "Arun"), turn(5, "Arun"), turn(8, "Maya"), turn(8.5, "Arun"),
        ]
        let runs = YapAmbientJournal.speakerRuns(of: turns)
        XCTAssertEqual(runs.map(\.speaker), ["Maya", "Arun", "Arun", "Maya", "Arun"], "two minutes later the name is said again")
        XCTAssertEqual(runs.map(\.turns.count), [3, 1, 1, 1, 1])
        XCTAssertEqual(runs.flatMap(\.turns), turns, "none is lost and none moves")
        XCTAssertEqual(runs.map(\.time), [at(0), nil, at(5), nil, nil], "the time on the first, and again five minutes on")
        XCTAssertEqual(YapAmbientJournal.speakerRuns(of: []), [])
    }

    func testSomebodyWhoGoesOnIsSeveralRuns() {
        // Forty minutes of one person, a turn every half a minute.
        let talk = (0..<80).map { turn(Double($0) / 2) }
        let runs = YapAmbientJournal.speakerRuns(of: talk)
        XCTAssertEqual(runs.flatMap(\.turns), talk)
        XCTAssertEqual(runs.map(\.turns.count), Array(repeating: 10, count: 8))
        XCTAssertEqual(runs.map(\.time), (0..<8).map { at(Double($0) * 5) }, "the time every five minutes")
        XCTAssertEqual(runs.map(\.goesOn), [false] + Array(repeating: true, count: 7))
        XCTAssertEqual(Set(runs.map(\.id)).count, 8)
        // Many short turns are cut by how many they are, and are new paragraphs without a time.
        let quick = YapAmbientJournal.speakerRuns(of: (0..<25).map { turn(Double($0) / 20) })
        XCTAssertEqual(quick.map(\.turns.count), [10, 10, 5])
        XCTAssertEqual(quick.map(\.time), [at(0), nil, nil])
        XCTAssertEqual(quick.map(\.goesOn), [false, true, true])
        // Few long ones by how long they take.
        XCTAssertEqual(YapAmbientJournal.speakerRuns(of: [turn(0), turn(1.9), turn(3.8), turn(5.6)]).map(\.turns.count), [3, 1])
        // After a pause it is not going on, it is a new start.
        XCTAssertEqual(YapAmbientJournal.speakerRuns(of: [turn(0), turn(3)]).map(\.goesOn), [false, false])
    }

    func testTheMetaLineNamesPeopleOrCountsAFewVoices() {
        func meta(_ speakers: [String]) -> String {
            YapAmbientTimeline.episode(of: speakers.enumerated().map { turn(Double($0) * 0.1, $1) }).journalMeta
        }
        XCTAssertTrue(meta(["Shyam", "Speaker 2", "Maya"]).hasPrefix("Shyam, Maya · "))
        XCTAssertTrue(meta(["Speaker 1"]).hasPrefix("1 voice · "))
        XCTAssertTrue(meta((1...4).map { "Speaker \($0)" }).hasPrefix("4 voices · "))
        XCTAssertTrue(meta((1...5).map { "Speaker \($0)" }).hasPrefix("Several voices · "))
    }

    // MARK: - The Day in a Line

    func testTheSummaryNamesTwoPeopleAndNeverCountsVoices() {
        func summary(_ speakers: [String], photos: Int = 0) -> YapAmbientDay {
            YapAmbientTimeline.days(
                turns: speakers.enumerated().map { turn(Double($0), $1) }, visualMoments: (0..<photos).map { photo(Double($0) + 100) },
                calendar: utc)[0]
        }
        XCTAssertEqual(summary(["You", "Speaker 12", "Remote"]).journalSummaryText, "1 moment")
        XCTAssertEqual(summary(["You", "Shyam"], photos: 4).journalSummaryText, "1 moment with Shyam and 4 photos")
        XCTAssertEqual(summary(["Shyam", "Maya"]).journalSummaryText, "1 moment with Shyam and Maya")
        XCTAssertEqual(summary(["Shyam", "Maya", "Arun"]).journalSummaryText, "1 moment with Shyam, Maya and others")
        XCTAssertEqual(summary(["Shyam", "Maya", "Arun"], photos: 2).journalSummaryText, "1 moment with Shyam, Maya and others, and 2 photos")
        XCTAssertEqual(summary(["Shyam"], photos: 1).journalSummary.filter(\.isStrong).map(\.text), ["1 moment", "Shyam", "1 photo"])
        XCTAssertEqual(YapAmbientDay(key: day, items: []).journalSummary, [])
    }

    func testTheSummaryPutsEveryKindInOneLine() {
        let session = UUID()
        func line(_ turns: [YapTranscriptTurn], photos: Int = 0, marks: Int = 0) -> String {
            YapAmbientTimeline.days(
                turns: turns, bookmarks: (0..<marks).map { YapMomentBookmark(timestamp: at(Double($0) * 20 + 300)) },
                visualMoments: (0..<photos).map { photo(Double($0) + 100) }, calendar: utc)[0].journalSummaryText
        }
        let meeting = [meetingTurn(30, session), meetingTurn(31, session)]
        XCTAssertEqual(line(meeting), "1 meeting")
        XCTAssertEqual(line(meeting, photos: 1), "1 meeting and 1 photo")
        XCTAssertEqual(line([turn(0, "Shyam")] + meeting, photos: 4), "1 moment with Shyam, 1 meeting and 4 photos")
        XCTAssertEqual(line([turn(0, "Shyam"), turn(0.5, "Maya")] + meeting), "1 moment with Shyam and Maya, and 1 meeting")
        // Marks are only worth saying when there is nothing else.
        XCTAssertEqual(line([], marks: 2), "2 marks")
        XCTAssertEqual(line([], photos: 1, marks: 2), "1 photo")
    }

    // MARK: - Weeks & Months

    func testTheWeeksGoFromTheFirstDayToToday() {
        let snapshot = snapshot(photos: [photo(0)])
        let weeks = snapshot.weeks(today: "2027-01-26", calendar: utc)
        XCTAssertEqual(weeks.map(\.id), ["2027-01-11", "2027-01-18", "2027-01-25"])
        XCTAssertEqual(weeks[0].days, (11...17).map { "2027-01-\($0)" })
        XCTAssertEqual(YapAmbientWeek.id(holding: "2027-01-17", calendar: utc), "2027-01-11")
        var sunday = utc
        sunday.firstWeekday = 1
        XCTAssertEqual(YapAmbientWeek.id(holding: "2027-01-17", calendar: sunday), "2027-01-17")
        XCTAssertEqual(YapAmbientTimelineSnapshot().weeks(today: day, calendar: utc).count, 1, "today's is always there")
        XCTAssertTrue(snapshot.hasSomething(on: day))
        XCTAssertFalse(snapshot.hasSomething(on: "2027-01-26"))
        XCTAssertTrue(snapshot.canShow("2027-01-26", today: "2027-01-26"))
        XCTAssertFalse(snapshot.canShow("2027-01-20", today: "2027-01-26"))
    }

    func testWeeksAreSevenDaysAcrossClockChangesAndNewYear() {
        // Clocks go forward or back at two, at three, and at midnight itself, west and east of UTC.
        for (zone, today) in [
            ("America/Los_Angeles", "2027-03-14"), ("America/Los_Angeles", "2027-11-07"), ("America/New_York", "2027-03-14"),
            ("America/St_Johns", "2027-11-07"), ("Europe/London", "2027-03-28"), ("Africa/Cairo", "2027-04-30"),
            ("America/Santiago", "2027-09-05"), ("Pacific/Kiritimati", "2027-01-01"), ("Pacific/Pago_Pago", "2027-01-01"),
        ] {
            for firstWeekday in [1, 2, 7] {
                let calendar = calendar(zone, firstWeekday: firstWeekday)
                var snapshot = YapAmbientTimelineSnapshot()
                let first = calendar.date(byAdding: .day, value: -30, to: YapVibesDates.date(fromDayKey: today, calendar: calendar)!)!
                snapshot.update(days: YapAmbientTimeline.days(
                    turns: [YapTranscriptTurn(speaker: "Maya", text: "Hi.", timestamp: first, source: .ambient)], calendar: calendar))
                let weeks = snapshot.weeks(today: today, calendar: calendar)
                let days = weeks.flatMap(\.days)
                XCTAssertEqual(days.count, weeks.count * 7, zone)
                XCTAssertEqual(days, Set(days).sorted(), "\(zone): each day once, in order")
                for (day, next) in zip(days, days.dropFirst()) {
                    let date = YapVibesDates.date(fromDayKey: day, calendar: calendar)!
                    XCTAssertEqual(YapVibesDates.dayKey(for: calendar.date(byAdding: .day, value: 1, to: date)!, calendar: calendar), next, zone)
                }
                XCTAssertTrue(days.contains(today) && days.contains(YapVibesDates.dayKey(for: first, calendar: calendar)), zone)
                XCTAssertTrue(weeks.allSatisfy { $0.days.first == $0.id }, zone)
                XCTAssertTrue(weeks.contains { $0.id == YapAmbientWeek.id(holding: today, calendar: calendar) }, zone)
            }
        }
        XCTAssertEqual(YapAmbientWeek.id(holding: "2027-01-01", calendar: utc), "2026-12-28", "a week in two years")
    }

    func testAWrongClockOrAWrongKeyDoesNotMakeTheYearsLong() {
        let today = "2027-01-15"
        func snapshot(_ keys: [String]) -> YapAmbientTimelineSnapshot {
            var snapshot = YapAmbientTimelineSnapshot()
            snapshot.update(days: keys.map { YapAmbientDay(key: $0, items: [.bookmark(YapMomentBookmark(timestamp: start))]) })
            return snapshot
        }
        let wrong = snapshot(["", "not-a-date", "1970-01-01", "2027-01-04", "2099-12-31", "10000-01-01"])
        XCTAssertEqual(wrong.span(today: today, calendar: utc), YapAmbientDaySpan(first: "2027-01-04", last: today))
        XCTAssertEqual(wrong.weeks(today: today, calendar: utc).map(\.id), ["2027-01-04", "2027-01-11"])
        XCTAssertEqual(wrong.months(today: today, calendar: utc).map(\.id), ["2027-01"])
        // It can still be shown, over today's week.
        XCTAssertTrue(wrong.canShow("1970-01-01", today: today))
        let span = wrong.span(today: today, calendar: utc)
        XCTAssertEqual(span.week(showing: "1970-01-01", today: today, calendar: utc), "2027-01-11")
        XCTAssertEqual(span.week(showing: "2027-01-05", today: today, calendar: utc), "2027-01-04")
        // Ten years back and one ahead are real.
        let long = snapshot(["2017-01-15", "2028-01-15"])
        XCTAssertEqual(long.span(today: today, calendar: utc), YapAmbientDaySpan(first: "2017-01-15", last: "2028-01-15"))
        XCTAssertEqual(long.months(today: today, calendar: utc).count, 133)
        XCTAssertLessThan(long.weeks(today: today, calendar: utc).count, 580)
        // No day, no weeks, and nothing to trip over.
        for key in ["", "not-a-date", "2027-01"] {
            XCTAssertNil(YapAmbientWeek.id(holding: key, calendar: utc), key)
            XCTAssertEqual(snapshot([]).weeks(today: key, calendar: utc), [], key)
        }
        XCTAssertEqual(snapshot([]).months(today: "", calendar: utc), [])
        XCTAssertEqual(snapshot([]).months(today: "not-a-date", calendar: utc), [])
        // The last before the first.
        let backwards = YapAmbientDaySpan(first: "2027-02-01", last: "2027-01-01")
        XCTAssertEqual(YapAmbientWeek.weeks(in: backwards, calendar: utc).count, 1)
        XCTAssertEqual(YapAmbientMonth.months(in: backwards, calendar: utc), [])
    }

    // MARK: - Days Under the Lock

    /// Words on the 10th, a meeting on the 12th, a photo on the 14th, and today, the 15th, with words.
    private func week() -> YapAmbientTimelineSnapshot {
        let session = UUID()
        return snapshot(
            turns: [turn(-5 * 1_440), meetingTurn(-3 * 1_440, session), meetingTurn(-3 * 1_440 + 1, session), turn(0)], photos: [photo(-1_440)])
    }

    func testUnderTheLockOnlyTodayAndDaysWithAMeetingAreThere() {
        var snapshot = week()
        XCTAssertEqual(snapshot.dayKeys, ["2027-01-10", "2027-01-12", "2027-01-14", day])
        XCTAssertEqual(snapshot.weeks(today: day, calendar: utc).map(\.id), ["2027-01-04", "2027-01-11"])

        XCTAssertTrue(snapshot.update(isPrivacyLocked: true))
        XCTAssertFalse(snapshot.update(isPrivacyLocked: true), "nothing different, nothing drawn again")
        let shown = (1...31).map { String(format: "2027-01-%02d", $0) }.filter { snapshot.canShow($0, today: day) }
        XCTAssertEqual(shown, ["2027-01-12", day])
        XCTAssertEqual(snapshot.weeks(today: day, calendar: utc).map(\.id), ["2027-01-11"], "nor how far back the rest goes")
        XCTAssertEqual(snapshot.months(today: day, calendar: utc).map(\.id), ["2027-01"])
        XCTAssertEqual(snapshot.day(before: day, today: day), "2027-01-12")
        XCTAssertNil(snapshot.day(before: "2027-01-12", today: day))
        XCTAssertEqual(snapshot.day(after: "2027-01-12", today: day), day)
        XCTAssertFalse(snapshot.dayKeys.contains { snapshot.hasSomething(on: $0) })

        // Nothing but private days looks the same as nothing at all.
        var quiet = self.snapshot(turns: [turn(-400 * 1_440)], photos: [photo(-1_440)])
        var empty = YapAmbientTimelineSnapshot()
        quiet.update(isPrivacyLocked: true)
        empty.update(isPrivacyLocked: true)
        XCTAssertEqual(quiet.weeks(today: day, calendar: utc), empty.weeks(today: day, calendar: utc))
        XCTAssertNil(quiet.day(before: day, today: day))
        XCTAssertEqual(quiet.dayKeys, empty.dayKeys)

        snapshot.update(isPrivacyLocked: false)
        XCTAssertEqual(snapshot, neverLocked(snapshot), "off again, it is all back")
        XCTAssertEqual(snapshot.dayKeys.count, 4)
    }

    /// The same days in a timeline that was never locked.
    private func neverLocked(_ snapshot: YapAmbientTimelineSnapshot) -> YapAmbientTimelineSnapshot {
        var fresh = YapAmbientTimelineSnapshot()
        fresh.update(days: snapshot.days)
        return fresh
    }

    func testTheLockLetsGoOfAPickedDayUnlessItHasAMeeting() {
        var snapshot = week()
        snapshot.select("2027-01-14")
        snapshot.update(isPrivacyLocked: true)
        XCTAssertNil(snapshot.selectedDay, "back to today")
        snapshot.select("2027-01-10")
        XCTAssertNil(snapshot.selectedDay, "and it cannot be picked")
        snapshot.update(isPrivacyLocked: false)
        XCTAssertNil(snapshot.selectedDay, "nor does it come back by itself")

        snapshot.select("2027-01-12")
        snapshot.update(isPrivacyLocked: true)
        XCTAssertEqual(snapshot.selectedDay, "2027-01-12", "the page has its meeting")
        // The meeting is deleted while the lock is on, and the words of that day are not.
        snapshot.update(days: YapAmbientTimeline.days(turns: [turn(-3 * 1_440), turn(0)], calendar: utc))
        XCTAssertNil(snapshot.selectedDay)
        XCTAssertEqual(snapshot.dayKeys, [])
    }

    func testWhatComesInUnderTheLockStaysHidden() {
        var snapshot = YapAmbientTimelineSnapshot(isPrivacyLocked: true)
        snapshot.update(days: YapAmbientTimeline.days(turns: [turn(-1_440), turn(0)], calendar: utc))
        XCTAssertEqual(snapshot.dayKeys, [])
        XCTAssertNil(snapshot.day(before: day, today: day))
        let session = UUID()
        snapshot.update(days: YapAmbientTimeline.days(
            turns: [turn(-1_440), meetingTurn(-1_000, session), meetingTurn(-999, session), turn(0)], calendar: utc))
        XCTAssertEqual(snapshot.dayKeys, ["2027-01-14"], "a meeting that ends then is there")
    }

    func testAMonthHasEveryDayUnderItsWeekday() throws {
        let months = snapshot(photos: [photo(0)]).months(today: "2027-02-03", calendar: utc)
        XCTAssertEqual(months.map(\.id), ["2027-01", "2027-02"])
        let january = try XCTUnwrap(months.first)
        XCTAssertTrue(january.weeks.allSatisfy { $0.count == 7 })
        XCTAssertEqual(january.weeks.flatMap { $0 }.compactMap { $0 }.count, 31)
        XCTAssertEqual(january.weeks[0].firstIndex(of: "2027-01-01"), 4, "a Friday, in a week from Monday")
        XCTAssertEqual(YapAmbientMonth.id(holding: day), "2027-01")
    }

    func testADayIsKnownByItsCoverOrElseItsFirstPhoto() {
        let photos = [photo(5), photo(0), photo(20, cover: true), photo(-24 * 60 + 9), photo(-24 * 60)]
        let known = YapAmbientJournal.dayPhotos(photos, calendar: utc)
        XCTAssertEqual(known[day]?.id, photos[2].id)
        XCTAssertEqual(known["2027-01-14"]?.id, photos[4].id)
    }

    func testAClipOrALockedMomentIsNeverTheCoverOfItsDay() {
        var clip = photo(0, cover: true)
        clip.video = YapVisualVideo(filename: "clip.mov", durationSeconds: 4)
        var locked = photo(1, cover: true)
        locked.protection = YapVisualProtection(isLocked: true)
        let plain = photo(9)
        func known(_ moments: [YapVisualMoment]) -> UUID? { YapAmbientJournal.dayPhotos(moments, calendar: utc)[day]?.id }
        XCTAssertEqual(known([clip, locked, plain]), plain.id)
        XCTAssertEqual(known([plain, locked, clip]), plain.id)
        XCTAssertEqual(known([locked, clip]), clip.id)
        XCTAssertEqual(known([locked]), locked.id, "its colors and a lock")
        let chosen = photo(20, cover: true)
        XCTAssertEqual(known([clip, locked, plain, chosen]), chosen.id)
    }

    // MARK: - Sharp, and Gone With the Lock

    func testAPhotoAsWideAsThePageHasEnoughPixels() {
        XCTAssertEqual(YapThumbnailBucket.journalPixels(points: 118, scale: 3), 480)
        XCTAssertEqual(YapThumbnailBucket.journalPixels(points: 176, scale: 3), 960)
        XCTAssertEqual(YapThumbnailBucket.journalPixels(points: 358, scale: 3), 1_440)
        XCTAssertEqual(YapThumbnailBucket.journalPixels(points: 4_000, scale: 3), 1_440)
        XCTAssertEqual(YapThumbnailBucket.journalPixels(points: .nan, scale: 3), 160)
        XCTAssertTrue(YapThumbnailBucket.journalSizes.allSatisfy { $0 > YapThumbnailBucket.sizes.last! && $0 < YapVisualImageProcessor.maxLongEdge })
    }

    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// From `opening` to the brace that closes it.
    private func block(_ code: String, _ opening: String) throws -> String {
        let start = try XCTUnwrap(code.range(of: opening), opening)
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex, depth > 0 {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            index = code.index(after: index)
        }
        return String(code[start.lowerBound..<index])
    }

    func testTheLargePhotosGoWithTheLockADeletionAndLowMemory() throws {
        let loader = try block(source("Yap/Services/YapVisualCaptureService.swift"), "final class YapVisualImageLoader: @unchecked Sendable {")
        XCTAssertTrue(try block(loader, "func forgetAll() {").contains("journal.removeAllObjects()"))
        XCTAssertTrue(try block(loader, "func forget(filename: String) {").contains("journal.removeObject(forKey: key as NSString)"))
        XCTAssertTrue(try block(loader, "private init() {").contains("journal.removeAllObjects()"))
        XCTAssertTrue(try block(loader, "func anyMemoryImage(").contains("YapThumbnailBucket.journalSizes.reversed()"))
    }

    func testThePageShowsNothingPrivateUnderTheLock() throws {
        let tab = try source("Yap/Views/AmbientTabView.swift")
        XCTAssertTrue(tab.contains("library.ambient.blocks(on: dayKey).filter(\\.isShownUnderPrivacyLock)"))
        XCTAssertTrue(tab.contains("if locked { isShowingMonth = false }"))
        XCTAssertTrue(try block(tab, "private func openMonth() {").contains("guard !visual.isLockedNow() else {"))
        // The rows refuse by themselves as well.
        let row = try block(source("Yap/Views/AmbientTimelineRows.swift"), "struct AmbientRailRow: View {")
        for opening in ["case .episode(let episode):", "case .visual(let moment):", "case .saved(let card):", "case .bookmark(let bookmark):"] {
            let after = try XCTUnwrap(row.range(of: opening), opening)
            XCTAssertTrue(row[after.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("if isPrivacyLocked"), opening)
        }
        let month = try block(source("Yap/Views/AmbientDayNavigator.swift"), "struct AmbientMonthSheet: View {")
        XCTAssertTrue(month.contains("guard !visual.isLockedNow() else {"))
        XCTAssertTrue(month.contains(".onReceive(visual.$isPrivacyLocked)"))
    }

    func testWhatLeavesThePageAsksTheSavedLockFirst() throws {
        let tab = try source("Yap/Views/AmbientTabView.swift")
        XCTAssertTrue(tab.contains("onOpenVibes: isPrivacyLocked || vibesDay == nil ? nil : { openVibes(dayKey) }"))
        XCTAssertTrue(tab.contains("vibesDay: isPrivacyLocked ? nil : vibesDay,"))
        XCTAssertTrue(try block(tab, "private func openVibes(_ day: String) {").contains("guard !visual.isLockedNow() else { return visual.refreshPrivacyLock() }"))
        XCTAssertTrue(tab.contains("isLive: dayKey == todayKey && model.isAmbientListening && !model.isAmbientPaused,"))
        for path in ["Yap/Views/AmbientTimelineRows.swift", "Yap/Views/YapSavedMomentViews.swift"] {
            let code = try source(path)
            XCTAssertFalse(code.contains("copyToClipboard("), path)
            XCTAssertTrue(code.contains("copyUnlessLocked("), path)
        }
        let copy = try block(source("Yap/Services/YapDictationBridge.swift"), "func copyUnlessLocked(_ text: String) -> Bool {")
        XCTAssertTrue(copy.contains("guard !isPrivacyLockOnOrUnknown else {"))
        let service = try source("Yap/Services/YapVisualCaptureService.swift")
        XCTAssertTrue(try block(service, "func setDayCover(_ moment: YapVisualMoment, _ isCover: Bool) {")
            .contains("guard !isCover || (!current.isLocked && !current.isVideo) else { return }"))
        // The timeline is told of the lock by both the app and the saved settings, and starts locked.
        let library = try source("Yap/Services/YapEditorialLibraryModel.swift")
        XCTAssertTrue(library.contains("YapAmbientTimelineSnapshot(isPrivacyLocked: true)"))
        XCTAssertTrue(library.contains("next.update(isPrivacyLocked: locks.app || locks.saved)"))
        // A photo that gets a larger place is decoded again for it.
        for path in ["Yap/Views/YapDeckMedia.swift", "Yap/Views/YapVisualMomentViews.swift"] {
            XCTAssertTrue(try source(path).contains(".task(id: YapDecodedPicture.key(of: moment, maxPixel: maxPixel, looks.rules))"), path)
        }
    }

    /// A photo in a group is no child of the lazy stack: scrolled to by its own id, the page stays put.
    func testEveryJumpAsksForTheBlock() throws {
        let tab = try source("Yap/Views/AmbientTabView.swift")
        for wrong in ["scrollTo(itemID", "scrollTo(YapAmbientTimelineItem", "scrollTo(id,", "scrollTo(item,"] {
            XCTAssertFalse(tab.contains(wrong), wrong)
        }
        XCTAssertTrue(tab.contains("library.ambient.blockID(ofItem: item, on: day) ?? item"))
        // A link to a photo has the page on its group by the time the viewer closes.
        let link = try block(tab, "private func open(photo id: UUID?, scroller: ScrollViewProxy) {")
        XCTAssertEqual(link.components(separatedBy: "land(on: ").count - 1, 2)
        let landing = try block(tab, "private func land(on moment: YapVisualMoment, isUnderViewer: Bool, scroller: ScrollViewProxy) {")
        for code in [link, landing] {
            XCTAssertTrue(code.contains("guard !visual.isLockedNow() else {"), "the saved lock, before anything is shown")
        }
        XCTAssertTrue(landing.contains("block(of: YapAmbientTimelineItem.visual(moment).id, on: day)"))
    }

    func testTheNavigatorIsTheAppsAlone() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        XCTAssertEqual(project.components(separatedBy: "/* AmbientDayNavigator.swift in Sources */").count - 1, 2)
    }
}
