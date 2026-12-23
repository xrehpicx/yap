import XCTest
@testable import YapCore

/// Covers on the iPhone's Vibes: every row gets one of its own, and none outlives what it is
/// a cover of.
///
///   Room       forty meetings, twenty-four listed moments and sixteen opened pages are
///              exactly the covers that are kept hold of; days fit beside them
///   Days       a day only this iPhone knows about has a cover, and it does not change with
///              every sentence
///   Lists      a busy day of Ambient Listening does not push the meetings out of Vibes
///   Lock       Privacy Lock seals the Mac's Ambient moments like the ones heard here
///   Gone       404 and 410 say there is no such cover; a Mac out of reach says nothing
///   App        what the app does with it: the same pass for the lock, never a moment's
///              cover in the widgets' container
final class YapVibesCoverParityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_057_540) // Friday 2027-01-15 23:59:00 UTC

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The source without its comments.
    private func code(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it.
    private func block(in code: String, from opening: String, line: UInt = #line) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", line: line)
            return ""
        }
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            if depth == 0 { return String(code[start.lowerBound...index]) }
            index = code.index(after: index)
        }
        XCTFail("\(opening) is never closed", line: line)
        return ""
    }

    private func artwork(_ number: Int) -> String {
        String(format: "%032x", number)
    }

    private func meeting(
        _ id: String, minutesAgo: Double, isAmbient: Bool = false, isLocked: Bool = false, artwork: String? = nil
    ) -> YapVibesMeeting {
        let start = now.addingTimeInterval(-minutesAgo * 60)
        return YapVibesMeeting(
            id: id, title: isLocked ? YapVibesMeeting.lockedTitle : "About \(id)", createdAt: YapVibesDates.iso(start),
            date: YapVibesDates.dayKey(for: start, calendar: utc), durationSeconds: 300, isAmbient: isAmbient, isLocked: isLocked,
            dominantMood: "happy", dominantMoodLabel: "Upbeat", chillScore: 72,
            moods: [YapVibesMoodShare(mood: "happy", label: "Upbeat", count: 3, fraction: 1)],
            moodTimeline: [YapVibesMoodSample(t: 0, mood: "happy")],
            sounds: [YapVibesSoundTag(label: "Dog", category: "animal", count: 2)],
            speakerCount: 3, turnCount: 9, wordCount: 90, speakingSeconds: 60, listeningSeconds: 200,
            summary: "Said \(id)", highlights: ["Said \(id)"], caption: "Said \(id)",
            palette: YapLocalVibesBuilder.palette(for: .happy, seed: id), artworkId: artwork, artworkEtag: artwork.map { _ in "e" }
        )
    }

    private func mac(_ meetings: [YapVibesMeeting], days: [YapVibesDay] = [], persona: YapVibesPersona? = nil) -> YapVibesSnapshot {
        YapVibesSnapshot(
            generatedAt: YapVibesDates.iso(now), macName: "MacBook Pro", timeZone: "UTC", persona: persona, days: days, meetings: meetings
        )
    }

    private func snapshot(_ mac: YapVibesSnapshot?, turns: [YapTranscriptTurn] = [], locked: Bool = false) -> YapVibesSnapshot {
        YapLocalVibesBuilder.snapshot(mac: mac, turns: turns, dictations: [], privacyLockEnabled: locked, now: now, calendar: utc)
    }

    // MARK: - Room

    func testTheCoversWantedAreExactlyTheOnesKeptHoldOf() {
        XCTAssertEqual(YapMeetingCoverSchedule.newestLimit, 40)
        XCTAssertEqual(YapMeetingCoverSchedule.momentLimit, 24)
        XCTAssertEqual(YapMeetingCoverSchedule.openedLimit, 16)
        XCTAssertEqual(
            YapMeetingCoverSchedule.newestLimit + YapMeetingCoverSchedule.momentLimit + YapMeetingCoverSchedule.openedLimit,
            YapMeetingCoverFiles.maxKept
        )
        // And with a month of days there is still room.
        XCTAssertLessThan(YapMeetingCoverFiles.maxKept + YapLocalVibesBuilder.dayLimit, YapMeetingCoverFiles.maxImages)

        var schedule = YapMeetingCoverSchedule()
        for index in 0..<50 { schedule.open("page-\(index)") }
        schedule.list(moments: (0..<30).map { "moment-\($0)" })
        let wanted = schedule.wanted(newestFirst: (0..<200).map { "meeting-\($0)" }, moments: schedule.listedMoments)
        XCTAssertEqual(wanted.count, YapMeetingCoverFiles.maxKept)
        XCTAssertEqual(Set(wanted).count, wanted.count)
        // An opened page first, then the meetings, then the moments.
        XCTAssertEqual(wanted.first, "page-49")
        XCTAssertEqual(wanted[16], "meeting-0")
        XCTAssertEqual(wanted[56], "moment-0")
        XCTAssertEqual(wanted.last, "moment-23")
    }

    func testListedMomentsAreRememberedAndAskedForOnce() {
        var schedule = YapMeetingCoverSchedule()
        XCTAssertFalse(schedule.list(moments: []))
        XCTAssertTrue(schedule.list(moments: ["a", "b"]))
        XCTAssertFalse(schedule.list(moments: ["b"]), "a row scrolled back into view changes nothing")
        XCTAssertTrue(schedule.list(moments: ["c", "a"]))
        XCTAssertEqual(schedule.listedMoments, ["c", "a", "b"])
        // Without the listed moments nothing is different from before.
        XCTAssertEqual(schedule.wanted(newestFirst: ["m"]), ["m"])
        // One that is open and listed is one cover.
        schedule.open("a")
        XCTAssertEqual(schedule.wanted(newestFirst: ["m"], moments: schedule.listedMoments), ["a", "m", "c", "b"])

        // A list of thirty shown over and over settles.
        let thirty = (0..<30).map { "m\($0)" }
        XCTAssertTrue(schedule.list(moments: thirty))
        XCTAssertEqual(schedule.listedMoments, Array(thirty.prefix(24)))
        XCTAssertFalse(schedule.list(moments: thirty))
        XCTAssertEqual(schedule.listedMoments, Array(thirty.prefix(24)))
    }

    // MARK: - Days

    private func day(_ date: String, mood: YapVibeMood? = .neutral, fractions: [YapVibeMood: Double] = [.neutral: 1]) -> YapVibesDay {
        YapVibesDay(
            date: date, title: date, dominantMood: mood?.rawValue, dominantMoodLabel: mood?.label, chillScore: 80,
            moods: YapVibeMood.allCases.compactMap { mood in
                fractions[mood].map { YapVibesMoodShare(mood: mood.rawValue, label: mood.label, count: 4, fraction: $0) }
            },
            speakingMinutes: 12, turnCount: 10, dictationCount: 3, meetingCount: 1, wordCount: 400
        )
    }

    func testADayOfThisIPhoneAloneHasACoverOfItsOwn() {
        let print = YapMeetingCoverFingerprint(day: day("2027-01-15"))
        XCTAssertEqual(print.meetingID, "day-2027-01-15")
        XCTAssertEqual(YapMeetingCoverFiles.fileName(for: print.meetingID), "day-2027-01-15")
        XCTAssertEqual(print.dominantMood, .neutral)

        // Always the same for the same day, and a week of calm days is not one picture.
        XCTAssertEqual(YapMeetingCoverArt.recipe(for: print), YapMeetingCoverArt.recipe(for: YapMeetingCoverFingerprint(day: day("2027-01-15"))))
        let week = (9...15).map { YapMeetingCoverFingerprint(day: day("2027-01-\(String(format: "%02d", $0))")) }
        XCTAssertEqual(Set(week.map { YapMeetingCoverArt.signature(for: $0) }).count, 7)
        XCTAssertGreaterThan(Set(week.map { YapMeetingCoverArt.style(for: $0) }).count, 1)
        XCTAssertGreaterThan(Set(week.map { YapMeetingCoverArt.palette(for: $0).name }).count, 1)
        XCTAssertGreaterThan(YapMeetingCoverArt.recipe(for: print).layerCount, 5)
    }

    func testADaysCoverStaysWhileTheDayGoesOnMuchTheSame() {
        func signature(_ day: YapVibesDay) -> String { YapMeetingCoverArt.signature(for: YapMeetingCoverFingerprint(day: day)) }
        let morning = day("2027-01-15", fractions: [.neutral: 0.74, .happy: 0.26])
        var noon = day("2027-01-15", fractions: [.neutral: 0.68, .happy: 0.32])
        noon.turnCount = 90
        noon.dictationCount = 12
        noon.wordCount = 5_000
        XCTAssertEqual(signature(noon), signature(morning))
        // Another mood is another day.
        XCTAssertNotEqual(signature(day("2027-01-15", mood: .angry, fractions: [.angry: 1])), signature(morning))
        // A day with nothing read in it has a cover too, and what is only in the room counts.
        XCTAssertEqual(YapMeetingCoverFingerprint(day: day("2027-01-15", mood: nil, fractions: [:])).moods, [])
        var overheard = day("2027-01-15", mood: .sad, fractions: [:])
        overheard.conversationMoods = [YapVibesMoodShare(mood: "sad", label: "Reflective", count: 2, fraction: 1)]
        XCTAssertEqual(YapMeetingCoverFingerprint(day: overheard).moods.map(\.mood), [.sad])
    }

    func testADayOfNothingButLockedMomentsHasNoCover() {
        let sealed = YapVibesDay(date: "2027-01-15", title: "Friday", lockedCount: 2)
        XCTAssertTrue(sealed.isSealed)
        XCTAssertFalse(day("2027-01-15").isSealed)
        var painted = sealed
        painted.artworkId = artwork(1)
        XCTAssertFalse(painted.isSealed, "the Mac painted it from something else")
    }

    // MARK: - Lists

    func testABusyAmbientDayDoesNotPushTheMeetingsOut() {
        let moments = (0..<50).map { meeting("amb-\($0)", minutesAgo: Double($0), isAmbient: true, isLocked: $0 % 7 == 0) }
        let meetings = (0..<35).map { meeting("mtg-\($0)", minutesAgo: 1_000 + Double($0) * 60) }
        let vibes = snapshot(mac(moments + meetings))
        XCTAssertEqual(vibes.meetings.filter(\.isAmbient).map(\.id), (0..<30).map { "amb-\($0)" })
        XCTAssertEqual(vibes.meetings.filter { !$0.isAmbient }.map(\.id), (0..<30).map { "mtg-\($0)" })
        XCTAssertEqual(vibes.meetings.count, YapLocalVibesBuilder.meetingLimit + YapLocalVibesBuilder.momentLimit)
        // One list, newest first, however they are mixed.
        let mixed = snapshot(mac([
            meeting("b", minutesAgo: 20, isAmbient: true), meeting("c", minutesAgo: 30), meeting("a", minutesAgo: 10),
        ]))
        XCTAssertEqual(mixed.meetings.map(\.id), ["a", "b", "c"])
    }

    // MARK: - Privacy Lock

    func testPrivacyLockSealsTheMacsAmbientMomentsToo() throws {
        let source = mac([
            meeting("amb", minutesAgo: 10, isAmbient: true, artwork: artwork(1)), meeting("mtg", minutesAgo: 20, artwork: artwork(2)),
        ])
        let open = snapshot(source)
        XCTAssertEqual(open.meetings.map(\.artworkId), [artwork(1), artwork(2)])

        let locked = snapshot(source, locked: true)
        let moment = try XCTUnwrap(locked.meetings.first { $0.id == "amb" })
        XCTAssertEqual(moment, YapVibesMeeting(
            id: "amb", title: YapVibesMeeting.lockedTitle, createdAt: source.meetings[0].createdAt, date: "2027-01-15",
            durationSeconds: 300, isAmbient: true, isLocked: true
        ))
        XCTAssertFalse(locked.artworkToPrefetch().contains { $0.id == artwork(1) })
        // A meeting loses its words, and keeps how it felt and its cover.
        let meeting = try XCTUnwrap(locked.meetings.first { $0.id == "mtg" })
        XCTAssertFalse(meeting.isLocked)
        XCTAssertNil(meeting.summary)
        XCTAssertEqual(meeting.artworkId, artwork(2))
        XCTAssertEqual(meeting.vibeMood, .happy)

        // The library is handed the Mac's meetings as they came, and seals them as well: the
        // lock may reach it before the Vibes that were built for it.
        let entries = YapMeetingLibrary.entries(sessions: [], vibes: source.meetings, turns: [], privacyLockEnabled: true)
        let entry = try XCTUnwrap(entries.first { $0.id == "amb" })
        XCTAssertTrue(entry.isLocked)
        XCTAssertNil(entry.vibes?.palette)
        XCTAssertEqual(YapMeetingCover.resolve(entry: entry, choice: nil, photos: []), YapMeetingCover(source: .hidden))
        let said = String(decoding: try JSONEncoder().encode(locked), as: UTF8.self)
        XCTAssertFalse(said.contains("Said amb"))
        XCTAssertFalse(said.contains("About"))
    }

    // MARK: - Which Covers Are Named

    func testTheCoversASnapshotNames() {
        let days = (1...5).map { number -> YapVibesDay in
            var day = day("2027-01-\(String(format: "%02d", 16 - number))")
            day.artworkId = number == 2 ? nil : artwork(100 + number)
            return day
        }
        let vibes = mac(
            [
                meeting("a", minutesAgo: 1, artwork: artwork(1)), meeting("b", minutesAgo: 2, isAmbient: true, artwork: artwork(2)),
                meeting("c", minutesAgo: 3, isAmbient: true, isLocked: true, artwork: artwork(3)), meeting("d", minutesAgo: 4, artwork: "../etc"),
            ],
            days: days, persona: YapVibesPersona(title: "Builder", summary: "", artworkId: artwork(9))
        )
        XCTAssertEqual(
            vibes.referencedArtworkIDs(), Set([1, 2, 9, 101, 103, 104, 105].map(artwork)), "nothing of a locked moment, and no path"
        )
        // The widgets draw the persona and the three newest days. Never a meeting or a moment.
        XCTAssertEqual(vibes.widgetArtworkIDs(), Set([9, 101, 103].map(artwork)))
        XCTAssertTrue(vibes.widgetArtworkIDs().isSubset(of: vibes.referencedArtworkIDs()))
        XCTAssertEqual(mac([]).referencedArtworkIDs(), [])
    }

    // MARK: - Gone

    private struct Answering: YapSyncTransport {
        let answer: @Sendable () throws -> YapHTTPResponse
        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            try answer()
        }
    }

    func testACoverTheMacNoLongerHasIsNotAMacOutOfReach() async throws {
        func ask(_ answer: @escaping @Sendable () throws -> YapHTTPResponse) async throws -> YapArtworkResponse {
            try await YapPeerSyncClient(transport: Answering(answer: answer))
                .artwork(YapSyncEndpoint(host: "mac.local"), token: "tok", id: artwork(1), cachedEtag: "e")
        }
        for status in [404, 410] {
            let answer = try await ask { YapHTTPResponse(status: status, body: Data(#"{"error":"Not found"}"#.utf8)) }
            XCTAssertEqual(answer, .gone, "\(status)")
        }
        for status in [401, 403, 500, 503] {
            do {
                let answer = try await ask { YapHTTPResponse(status: status) }
                XCTFail("\(status) said \(answer)")
            } catch {}
        }
        for failure in [YapPeerSyncError.timedOut, .unreachable("No route")] {
            do {
                let answer = try await ask { throw failure }
                XCTFail("\(failure) said \(answer)")
            } catch {
                XCTAssertEqual(error as? YapPeerSyncError, failure)
            }
        }
    }

    // MARK: - The App

    func testTheLibraryTakesASealedCoverAwayInTheSamePass() throws {
        let library = try code("Yap/Services/YapEditorialLibraryModel.swift")
        XCTAssertTrue(block(in: library, from: "func entry(_ id: String) -> YapMeetingLibraryEntry? {").contains("entriesByID[id]"))
        let resolve = block(in: library, from: "private func resolveCovers() {")
        XCTAssertTrue(resolve.contains("where entry.cover.source == .hidden {\n            removeCover(ofSealed: entry.id)"))
        let remove = block(in: library, from: "private func removeCover(ofSealed id: String) {")
        XCTAssertTrue(remove.contains("covers.remove(meetingID: id)"))
        for later in ["Task", "await", ".debounce(", "asyncAfter"] {
            XCTAssertFalse(remove.contains(later), later)
        }
        // The generator lets go of the file and of the decoded pictures.
        let generator = block(in: try code("Yap/Services/YapMeetingArtworkGenerator.swift"), from: "func remove(meetingID: String) {")
        XCTAssertTrue(generator.contains("files.remove(meetingID: meetingID)"))
        XCTAssertTrue(generator.contains("decoded.removeImages()"))
        // A locked entry is never listed for a cover.
        XCTAssertTrue(block(in: library, from: "func showCovers(forListed ids: [String]) {").contains("entry.cover.source == .pending"))
        // Composed covers stay in Caches.
        for file in ["YapEditorialLibraryModel.swift", "YapMeetingArtworkGenerator.swift"] {
            let text = try code("Yap/Services/\(file)")
            for shared in ["containerURL", "saveWidgetArtwork", "YapWidgetArtwork"] {
                XCTAssertFalse(text.contains(shared), "\(file): \(shared)")
            }
        }
    }

    func testTheArtworkCacheIsPurgedAfterEachSnapshot() throws {
        let sync = try code("Yap/Services/YapSyncManager.swift")
        let fetch = block(in: sync, from: "private func fetchVibes(reason: VibesReason) async {")
        let saved = try XCTUnwrap(fetch.range(of: "store.saveVibesSnapshot(snapshot)"))
        let purged = try XCTUnwrap(fetch.range(of: "await artwork.purge(keeping: snapshot.referencedArtworkIDs())"))
        let fetched = try XCTUnwrap(fetch.range(of: "await prefetchArtwork(for: shown"))
        XCTAssertLessThan(saved.lowerBound, purged.lowerBound)
        XCTAssertLessThan(purged.lowerBound, fetched.lowerBound)
        XCTAssertTrue(sync.contains("artworkPrefetchPerList = 12"))

        let cache = try code("Yap/Services/YapArtworkCache.swift")
        XCTAssertTrue(cache.contains("static let thumbnailSizes = [168, 474, maxPixels]"))
        XCTAssertTrue(cache.contains("static let maxMemoryBytes = 32 * 1024 * 1024"))
        XCTAssertTrue(cache.contains("case .gone?:\n            removeFiles(id)"))
        // No copy for the widgets but of what they draw.
        let mirror = block(in: cache, from: "private func mirrorForWidgets(_ data: Data, id: String) -> Bool {")
        let drawn = try XCTUnwrap(mirror.range(of: "guard drawnByWidgets(widgetStore).contains(id) else { return false }"))
        let save = try XCTUnwrap(mirror.range(of: "saveWidgetArtwork("))
        XCTAssertLessThan(drawn.lowerBound, save.lowerBound)
        XCTAssertTrue(block(in: cache, from: "private func drawnByWidgets(_ widgetStore: YapSharedStore) -> Set<String> {")
            .contains("widgetArtworkIDs()"))
    }
}
