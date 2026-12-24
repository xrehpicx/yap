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
        XCTAssertTrue(landing.contains("guard !isPrivacyLocked else { return }"))
        XCTAssertTrue(landing.contains("block(of: YapAmbientTimelineItem.visual(moment).id, on: day)"))
    }

    func testTheNavigatorIsTheAppsAlone() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        XCTAssertEqual(project.components(separatedBy: "/* AmbientDayNavigator.swift in Sources */").count - 1, 2)
    }
}
