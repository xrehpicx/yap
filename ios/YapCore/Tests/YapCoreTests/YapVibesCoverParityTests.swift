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
        // The days have the rest of the room, which is the room the Mac's covers have.
        XCTAssertEqual(YapMeetingCoverFiles.maxKept + YapMeetingCoverSchedule.dayLimit, YapMeetingCoverFiles.maxImages)
        XCTAssertEqual(YapMeetingCoverFiles.maxImages, 96)
        XCTAssertEqual(YapMeetingCoverFiles.maxBytes, 48 * 1024 * 1024)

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

    func testTheDaysOnScreenAreTheLastToLoseTheirCovers() {
        var schedule = YapMeetingCoverSchedule()
        let month = (0..<30).map { "day-\($0)" }
        XCTAssertTrue(schedule.show(days: Array(month.prefix(10))))
        XCTAssertFalse(schedule.show(days: Array(month.prefix(10))))
        // Down the whole month, a row at a time, and back up: every row on screen has a place.
        for index in Array(0..<30) + Array((0..<30).reversed()) {
            schedule.show(days: [month[index]])
            XCTAssertEqual(schedule.shownDays.first, month[index])
            XCTAssertLessThanOrEqual(schedule.shownDays.count, YapMeetingCoverSchedule.dayLimit)
        }
        XCTAssertEqual(schedule.shownDays, Array(month.prefix(16)))
        // More at once than there is room for settles.
        schedule.show(days: month)
        XCTAssertFalse(schedule.show(days: month))
    }

    // MARK: - Files

    private func files() -> YapMeetingCoverFiles {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-covers-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return YapMeetingCoverFiles(directory: folder)
    }

    private func make(_ id: String, in files: YapMeetingCoverFiles) async -> URL? {
        await files.make(meetingID: id, signature: "s", record: "0:s:#000000:#111111:#222222") { Data(id.utf8) }
    }

    func testMeetingsAndDaysTogetherAreAllKeptAndNothingIsComposedTwice() async throws {
        let files = files()
        let meetings = (0..<80).map { "m\($0)" }, days = (0..<16).map { "day-\($0)" }
        files.keep(meetings)
        files.keep(days: days)
        for id in ["old-1"] + days + meetings {
            let made = await make(id, in: files)
            XCTAssertNotNil(made, id)
        }
        for id in days + meetings { XCTAssertNotNil(files.record(for: id), id) }
        XCTAssertNil(files.record(for: "old-1"))
        // Naming the meetings again does not let go of the days, nor the other way round.
        files.keep(meetings)
        // One nobody named, as when what is wanted changed while it was drawn, takes the place
        // of the least wanted until that one is composed again. Then it is as before.
        _ = await make("old-2", in: files)
        XCTAssertEqual((days + meetings).filter { files.record(for: $0) == nil }, ["day-15"])
        _ = await make("day-15", in: files)
        XCTAssertNil(files.record(for: "old-2"))
        for id in days + meetings { XCTAssertNotNil(files.record(for: id), id) }
    }

    func testPrivacyLockLeavesNoComposedCoverOnDiskAndNoneArrivesLate() async throws {
        let files = files()
        for id in ["iphone-meeting", "amb-moment", "day-2027-01-15"] {
            let made = await make(id, in: files)
            XCTAssertNotNil(made)
        }
        XCTAssertEqual(files.count(), 3)
        // One is decided on, and one is being drawn, when the lock comes on.
        let decided = files.token(for: "late")
        let (started, start) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let drawing = Task {
            await files.make(meetingID: "slow", signature: "s", record: "0:s:#000000:#111111:#222222") {
                start.yield()
                for await _ in released { break }
                return Data("slow".utf8)
            }
        }
        for await _ in started { break }

        files.removeAll()
        // In the same turn, with nothing awaited.
        XCTAssertEqual(files.count(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.path))
        for id in ["iphone-meeting", "amb-moment", "day-2027-01-15"] { XCTAssertNil(files.record(for: id), id) }

        release.yield()
        release.finish()
        let slow = await drawing.value
        XCTAssertNil(slow)
        let late = await files.make(meetingID: "late", signature: "s", record: "r", token: decided) { Data("late".utf8) }
        XCTAssertNil(late)
        XCTAssertEqual(files.count(), 0)

        // Unlocked, a cover is made like any other.
        let again = await make("iphone-meeting", in: files)
        XCTAssertNotNil(again)
        XCTAssertEqual(files.count(), 1)
    }

    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func get() -> Value { lock.withLock { value } }
        func set(_ change: (inout Value) -> Void) { lock.withLock { change(&value) } }
    }

    private func coverDirectory() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-covers-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private let line = "0:s:#000000:#111111:#222222"

    /// The writer has its picture and is about to write it when the lock comes on, all of it:
    /// what it does after that is nothing. Not a directory, not a picture under another name.
    func testNothingIsStagedOnceEveryCoverIsRemoved() async {
        let directory = coverDirectory()
        let staged = Box(0), placed = Box(0), files = Box<YapMeetingCoverFiles?>(nil)
        let covers = YapMeetingCoverFiles(
            directory: directory,
            willWrite: { files.get()?.removeAll() },
            stage: { data, url in
                staged.set { $0 += 1 }
                try data.write(to: url)
            },
            place: { from, to in
                placed.set { $0 += 1 }
                return rename(from, to)
            }
        )
        files.set { $0 = covers }
        let made = await covers.make(meetingID: "private", signature: "s", record: line) { Data("private".utf8) }
        XCTAssertNil(made)
        XCTAssertEqual(staged.get(), 0, "bytes reached the disk after the removal")
        XCTAssertEqual(placed.get(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "the directory was made again")
        // One meeting removed is the same.
        files.set { $0 = nil }
        let one = Box<YapMeetingCoverFiles?>(nil)
        let single = YapMeetingCoverFiles(
            directory: directory, willWrite: { one.get()?.remove(meetingID: "private") }, stage: { _, _ in staged.set { $0 += 1 } }
        )
        one.set { $0 = single }
        let none = await single.make(meetingID: "private", signature: "s", record: line) { Data("private".utf8) }
        XCTAssertNil(none)
        XCTAssertEqual(staged.get(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    /// The other way round: bytes are on their way to the disk when the lock comes on. The
    /// removal waits for them, and takes them with it.
    func testRemovingEveryCoverWaitsForTheOneBeingWrittenAndTakesIt() async {
        let directory = coverDirectory()
        let writing = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        let removed = expectation(description: "removed")
        let isBack = Box(false), wasBack = Box(true), after = Box<Bool?>(nil)
        let covers = YapMeetingCoverFiles(directory: directory, stage: { data, url in
            try data.write(to: url)
            writing.signal()
            _ = goOn.wait(timeout: .now() + 20)
            wasBack.set { $0 = isBack.get() }
        })
        Thread {
            _ = writing.wait(timeout: .now() + 20)
            Thread {
                covers.removeAll()
                isBack.set { $0 = true }
                after.set { $0 = FileManager.default.fileExists(atPath: directory.path) }
                removed.fulfill()
            }.start()
            // Time for a removal that does not wait to come back.
            Thread.sleep(forTimeInterval: 0.2)
            goOn.signal()
        }.start()
        _ = await covers.make(meetingID: "private", signature: "s", record: line) { Data("private".utf8) }
        await fulfillment(of: [removed], timeout: 30)
        XCTAssertFalse(wasBack.get(), "the removal came back with a picture half written")
        XCTAssertEqual(after.get(), false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(covers.count(), 0)
    }

    /// Many times over with nothing arranged: from the moment `removeAll` is back there is
    /// never a file of a cover that was asked for before it.
    func testNoFileOfACoverAppearsAfterEveryCoverIsRemoved() async {
        for round in 0..<60 {
            let directory = coverDirectory()
            let covers = YapMeetingCoverFiles(directory: directory)
            let tokens = (0..<6).map { covers.token(for: "m\($0)") }
            let seen = Box<[String]>([])
            await withTaskGroup(of: Void.self) { group in
                for (index, token) in tokens.enumerated() {
                    group.addTask {
                        _ = await covers.make(meetingID: "m\(index)", signature: "s", record: self.line, token: token) {
                            Data(repeating: 7, count: 40_000)
                        }
                    }
                }
                group.addTask {
                    try? await Task.sleep(for: .microseconds(round * 40))
                    covers.removeAll()
                    for _ in 0..<40 {
                        let found = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
                        if !found.isEmpty { seen.set { $0 += found } }
                        await Task.yield()
                    }
                }
            }
            XCTAssertEqual(seen.get(), [], "round \(round)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "round \(round)")
        }
    }

    /// The pictures and their lines, all of them.
    private func bytes(_ directory: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }

    func testTheDirectoryIsNeverOverItsBoundsWhateverIsKeptHoldOf() async throws {
        // Every place kept hold of and taken, and one more cover that nobody named.
        let files = files()
        let meetings = (0..<80).map { "m\($0)" }, days = (0..<16).map { "day-\($0)" }
        files.keep(meetings)
        files.keep(days: days)
        for id in days + meetings {
            _ = await make(id, in: files)
            XCTAssertLessThanOrEqual(files.count(), 96)
        }
        XCTAssertEqual(files.count(), 96)
        let extra = await make("extra", in: files)
        XCTAssertNotNil(extra)
        XCTAssertNotNil(files.record(for: "extra"), "the one just made stays")
        XCTAssertEqual(files.count(), 96)
        XCTAssertNil(files.record(for: "day-15"), "the least wanted of them made room")
        for id in meetings + days.dropLast() { XCTAssertNotNil(files.record(for: id), id) }

        // 48 MB, with pictures a build before this one let take 800 KB each: 96 would be 75 MB.
        let directory = coverDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let big = Data(repeating: 1, count: 800 * 1024)
        let full = YapMeetingCoverFiles(directory: directory)
        full.keep(meetings)
        full.keep(days: days)
        for id in (meetings + days).dropLast() {
            try big.write(to: full.coverURL(for: id))
            try Data(line.utf8).write(to: full.recordURL(for: id))
        }
        XCTAssertGreaterThan(bytes(directory), YapMeetingCoverFiles.maxBytes)
        let small = Data(repeating: 2, count: YapMeetingCoverFiles.maxPictureBytes)
        // Each one that went is composed again, within its share: that settles, and is never
        // over either bound on the way.
        var composed: [String] = []
        for _ in 0..<3 {
            for id in meetings + days where full.record(for: id) == nil {
                _ = await full.make(meetingID: id, signature: "s", record: line) { small }
                composed.append(id)
                XCTAssertNotNil(full.record(for: id), id)
                XCTAssertLessThanOrEqual(full.count(), YapMeetingCoverFiles.maxImages)
                XCTAssertLessThanOrEqual(bytes(directory), YapMeetingCoverFiles.maxBytes)
            }
        }
        XCTAssertEqual(composed.count, Set(composed).count, "none was composed twice")
        for id in meetings + days { XCTAssertNotNil(full.record(for: id), id) }

        // One that is over all by itself is not kept at all.
        let tiny = YapMeetingCoverFiles(directory: coverDirectory(), maxBytes: 100)
        let refused = await tiny.make(meetingID: "a", signature: "s", record: line) { Data(count: 101) }
        XCTAssertNil(refused)
        XCTAssertEqual(tiny.count(), 0)
        // The app encodes a cover to fit its share.
        XCTAssertTrue(try code("Yap/Services/YapMeetingCoverRenderer.swift")
            .contains("maxBytes: Int = YapMeetingCoverFiles.maxPictureBytes"))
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
        let meetingCap = YapLocalVibesBuilder.meetingLimit
        let momentCap = YapLocalVibesBuilder.momentLimit
        let moments = (0..<(momentCap + 20)).map { meeting("amb-\($0)", minutesAgo: Double($0), isAmbient: true, isLocked: $0 % 7 == 0) }
        let meetings = (0..<(meetingCap + 5)).map { meeting("mtg-\($0)", minutesAgo: 1_000 + Double($0) * 60) }
        let vibes = snapshot(mac(moments + meetings))
        XCTAssertEqual(vibes.meetings.filter(\.isAmbient).map(\.id), (0..<momentCap).map { "amb-\($0)" })
        XCTAssertEqual(vibes.meetings.filter { !$0.isAmbient }.map(\.id), (0..<meetingCap).map { "mtg-\($0)" })
        XCTAssertEqual(vibes.meetings.count, meetingCap + momentCap)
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
        XCTAssertEqual(
            YapMeetingCover.resolve(entry: entry, choice: nil, photos: [], privacyLockEnabled: true), YapMeetingCover(source: .hidden)
        )
        let said = String(decoding: try JSONEncoder().encode(locked), as: UTF8.self)
        XCTAssertFalse(said.contains("Said amb"))
        XCTAssertFalse(said.contains("About"))
    }

    /// A day as the Mac sends it, with a cover made from `source`.
    private func painted(_ date: String, _ source: String?, _ number: Int, ambient: Int = 0) -> YapVibesDay {
        var day = day(date)
        day.artworkId = artwork(number)
        day.artworkEtag = "e\(number)"
        day.artworkSource = source
        day.caption = "Line \(number)"
        day.palette = YapLocalVibesBuilder.palette(for: .happy, seed: "art")
        day.ambientCount = ambient
        return day
    }

    func testPrivacyLockSealsTheCoverAndTheCaptionOfADayMadeFromAmbient() throws {
        let source = mac([], days: [
            painted("2027-01-15", "ambient", 1, ambient: 2), painted("2027-01-14", "home", 2, ambient: 2),
            painted("2027-01-13", nil, 3, ambient: 1), painted("2027-01-12", nil, 4), day("2027-01-11"),
        ])
        let open = snapshot(source)
        XCTAssertEqual(open.days.map(\.artworkId), [artwork(1), artwork(2), artwork(3), artwork(4), nil])
        XCTAssertEqual(open.days.compactMap(\.caption).count, 4)
        XCTAssertFalse(open.days.contains(where: \.hidesCover))

        let locked = snapshot(source, locked: true)
        for index in [0, 2] {
            let day = locked.days[index]
            XCTAssertNil(day.artworkId, day.date)
            XCTAssertNil(day.artworkEtag, day.date)
            XCTAssertNil(day.artworkSource, day.date)
            XCTAssertNil(day.caption, day.date)
            XCTAssertNil(day.palette, "the colors are the cover's")
            XCTAssertTrue(day.hidesCover, day.date)
            // The day itself is still there.
            XCTAssertEqual(day.chillScore, 80)
        }
        // Drawn from how much was dictated, or on a day with nothing of Ambient in it.
        XCTAssertEqual(locked.days[1].artworkId, artwork(2))
        XCTAssertEqual(locked.days[1].caption, "Line 2")
        XCTAssertEqual(locked.days[3].artworkId, artwork(4))
        XCTAssertFalse(locked.days[1].hidesCover)
        // One that would be composed here gets the lock as well.
        XCTAssertTrue(locked.days[4].hidesCover)
        let said = String(decoding: try JSONEncoder().encode(locked), as: UTF8.self)
        for secret in ["Line 1", "Line 3", artwork(1), artwork(3)] { XCTAssertFalse(said.contains(secret), secret) }
        XCTAssertEqual(Set(locked.artworkToPrefetch().map(\.id)), Set([2, 4].map(artwork)))
    }

    func testAPhotoThatMayBeShownStaysOnASealedDay() throws {
        let photo = YapVisualMoment(capturedAt: now, kind: .dayCover, imageFilename: "a.jpg", dateKey: "2027-01-15", useAsDayCover: true)
        XCTAssertFalse(photo.isHiddenByPrivacyLock)
        let locked = YapLocalVibesBuilder.snapshot(
            mac: mac([], days: [painted("2027-01-15", "ambient", 1, ambient: 2)]), turns: [], dictations: [], visualMoments: [photo],
            privacyLockEnabled: true, now: now, calendar: utc
        )
        let day = try XCTUnwrap(locked.days.first)
        XCTAssertEqual(day.localCoverFilename, "a.jpg")
        XCTAssertFalse(day.hidesCover)
        XCTAssertNil(day.artworkId)
        XCTAssertNil(day.caption)
    }

    func testTheCoversPrivacyLockTakesAway() {
        let source = mac(
            [meeting("amb", minutesAgo: 10, isAmbient: true, artwork: artwork(10)), meeting("mtg", minutesAgo: 20, artwork: artwork(11))],
            days: [painted("2027-01-15", "ambient", 1, ambient: 1), painted("2027-01-14", "home", 2), painted("2027-01-13", "home", 3)],
            persona: YapVibesPersona(title: "Builder", summary: "", artworkId: artwork(9))
        )
        func left(_ versions: [Int: String?]) -> Set<YapArtworkReference> {
            Set(versions.map { YapArtworkReference(id: artwork($0.key), etag: $0.value) })
        }
        XCTAssertEqual(source.artworkAllowedUnderPrivacyLock(), left([2: "e2", 3: "e3", 9: nil, 11: "e"]))
        // And the ones made from a photo the lock hides, answered for or not.
        let sent = YapPrivateCoverDay(dateKey: "2027-01-13", earliest: now.addingTimeInterval(-2 * 86_400), latest: now.addingTimeInterval(-2 * 86_400))
        XCTAssertEqual(
            source.artworkAllowedUnderPrivacyLock(privateCoverArtworkIDs: [artwork(2)], privateCoverDays: [sent]),
            left([9: nil, 11: "e"])
        )
        XCTAssertEqual(mac([]).artworkAllowedUnderPrivacyLock(), [])

        // The same day, called the same: only the version says which cover it is. With none, a
        // day's cover could be either, and is not shown.
        var unnamed = painted("2027-01-14", "home", 2)
        unnamed.artworkEtag = nil
        XCTAssertEqual(mac([], days: [unnamed]).artworkAllowedUnderPrivacyLock(), [])
        XCTAssertTrue(snapshot(mac([], days: [unnamed]), locked: true).days[0].hidesCover)
        XCTAssertEqual(snapshot(mac([], days: [unnamed])).days[0].artworkId, artwork(2))
    }

    /// A missing version is no wildcard, on either side, and not even for another missing one.
    func testOnlyTheVersionThatIsNamedIsAMatch() throws {
        func names(_ named: String?, _ version: String?) -> Bool {
            YapArtworkReference(id: artwork(1), etag: named).names(version: version)
        }
        XCTAssertTrue(names("v1", "v1"))
        for (named, version) in [
            ("v1", "v2"), ("v1", nil), ("v1", ""), (nil, "v1"), ("", "v1"), (nil, nil), ("", ""), (nil, ""), ("", nil),
        ] as [(String?, String?)] {
            XCTAssertFalse(names(named, version), "\(named ?? "nil") / \(version ?? "nil")")
        }
        XCTAssertFalse(YapArtworkReference(id: artwork(1)).namesAVersion)

        // The cache goes by that alone: what is here, what Privacy Lock leaves, what is downloaded.
        let cache = try code("Yap/Services/YapArtworkCache.swift")
        XCTAssertTrue(cache.contains("return reference.namesAVersion && allowed.contains(reference)"))
        XCTAssertTrue(cache.contains("return reference.names(version: storedEtag(reference.id))"))
        XCTAssertTrue(cache.contains("guard reference.names(version: newEtag), let image"))
        XCTAssertFalse(cache.contains("etag == nil"))
        XCTAssertFalse(cache.contains("YapArtworkReference(id: reference.id)"))
    }

    /// A photo that may be shown, on a day whose cover the Mac made from Ambient: the day has the
    /// photo's colors, or none. The hero and the day's page wash themselves in what is there.
    func testNoColorOfAnAmbientCoverIsLeftUnderAPhoto() throws {
        let ambient = painted("2027-01-15", "ambient", 1, ambient: 2)
        let ofCover = try XCTUnwrap(ambient.palette)
        let ofPhoto = YapLocalVibesBuilder.palette(for: .sad, seed: "photo")
        XCTAssertNotEqual(ofCover, ofPhoto)
        func locked(
            _ day: YapVibesDay, kind: YapVisualMomentKind = .dayCover, colors: YapVibesPalette?, lock: Bool = true
        ) throws -> YapVibesDay {
            let photo = YapVisualMoment(
                capturedAt: now, kind: kind, imageFilename: "a.jpg", dateKey: "2027-01-15", useAsDayCover: true, dominantPalette: colors
            )
            return try XCTUnwrap(YapLocalVibesBuilder.snapshot(
                mac: mac([], days: [day]), turns: [], dictations: [], visualMoments: [photo], privacyLockEnabled: lock, now: now, calendar: utc
            ).days.first)
        }
        let plain = try locked(ambient, colors: nil)
        XCTAssertEqual(plain.localCoverFilename, "a.jpg")
        XCTAssertFalse(plain.hidesCover, "its colors are drawn")
        XCTAssertNil(plain.palette, "the photo has none, and the ones of the Ambient cover do not stand in")
        XCTAssertEqual(try locked(ambient, colors: ofPhoto).palette, ofPhoto)

        // The colors of a photo taken while listening are Ambient's too.
        let overheard = try locked(ambient, kind: .ambientPhoto, colors: ofPhoto)
        XCTAssertNil(overheard.localCoverFilename)
        XCTAssertNil(overheard.palette)
        XCTAssertTrue(overheard.hidesCover)

        // A cover made from what was dictated leaves its colors, and so does the lock when off.
        XCTAssertEqual(try locked(painted("2027-01-15", "home", 1, ambient: 2), colors: nil).palette, ofCover)
        XCTAssertEqual(try locked(ambient, colors: nil, lock: false).palette, ofCover)

        // Sealed as it stands, with a photo on it already, the day keeps none either; nor when
        // all that is left of the cover is its colors.
        var dressed = ambient
        dressed.localCoverFilename = "a.jpg"
        XCTAssertNil(dressed.sealingCover.palette)
        XCTAssertEqual(dressed.sealingCover.localCoverFilename, "a.jpg")
        var faded = ambient
        (faded.artworkId, faded.artworkEtag, faded.caption) = (nil, nil, nil)
        XCTAssertNil(faded.sealingCover.palette)
    }

    // MARK: - Which Cover

    /// User photo, then the Mac's, then the one composed here, then a gradient. A lock over all.
    func testTheOrderOfCovers() throws {
        let photo = YapVisualMoment(capturedAt: now, kind: .slide, imageFilename: "a.jpg", dateKey: "2027-01-15")
        let choice = YapMeetingCoverChoice(variant: 3, photoID: photo.id)
        func entry(_ artwork: String?) throws -> YapMeetingLibraryEntry {
            try XCTUnwrap(YapMeetingLibrary.entries(
                sessions: [], vibes: [meeting("mtg", minutesAgo: 20, artwork: artwork)], turns: [], privacyLockEnabled: false
            ).first)
        }
        let painted = try entry(artwork(1)), plain = try entry(nil)

        XCTAssertEqual(YapMeetingCover.resolve(entry: painted, choice: choice, photos: [photo]).source, .photo)
        // The photo is gone: the Mac's, though a cover composed here was asked for once.
        let mac = YapMeetingCover.resolve(entry: painted, choice: choice, photos: [])
        XCTAssertEqual(mac.source, .mac)
        XCTAssertEqual(mac.reference?.id, artwork(1))
        XCTAssertEqual(YapMeetingCover.resolve(entry: painted, choice: nil, photos: []), mac)
        // None from the Mac: the one asked for here. Its file is not made yet, which is the gradient.
        let composed = YapMeetingCover.resolve(entry: plain, choice: choice, photos: [])
        XCTAssertEqual(composed.source, .generated)
        XCTAssertEqual(composed.variant, 3)
        XCTAssertNil(composed.localCoverURL)
        // The lock over every one of them.
        for entry in [painted, plain] {
            for photos in [[photo], []] {
                XCTAssertEqual(
                    YapMeetingCover.resolve(entry: entry, choice: choice, photos: photos, privacyLockEnabled: true), YapMeetingCover(source: .hidden)
                )
            }
        }

        // "New Cover" is only there where it changes something.
        XCTAssertTrue(plain.canComposeCover)
        XCTAssertFalse(painted.canComposeCover)
        var hidden = plain
        hidden.cover = YapMeetingCover(source: .hidden)
        XCTAssertFalse(hidden.canComposeCover)
        let page = try code("Yap/Views/MeetingDetailView.swift")
        XCTAssertEqual(page.components(separatedBy: "if entry.canComposeCover {").count - 1, 3)
        XCTAssertEqual(page.components(separatedBy: "regenerateMeetingCover(").count - 1, 3)

        // A day: its photo, the Mac's, the one composed here, the lock over all.
        let sleeve = block(in: try code("Yap/Views/VibesHero.swift"), from: "struct VibeDaySleeve: View {")
        XCTAssertTrue(sleeve.contains("if day.hidesCover {\n            VibeLockedTile("))
        let picture = block(in: try code("Yap/Views/VibesComponents.swift"), from: "private func load() async {")
        let first = try XCTUnwrap(picture.range(of: "if let localCoverFilename {"))
        let second = try XCTUnwrap(picture.range(of: "guard let reference else {"))
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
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
        // Privacy Lock: everything composed, in the turn the lock comes on, and nothing after.
        let lock = block(in: library, from: "private func setPrivacyLocked(_ isLocked: Bool) {")
        XCTAssertTrue(lock.contains("composing.removeAll()\n        covers.removeAll()"))
        for later in ["Task", "await", ".debounce(", "asyncAfter"] {
            XCTAssertFalse(lock.contains(later), later)
        }
        for call in ["self.setPrivacyLocked(local.3)", "self.setPrivacyLocked(isLocked)\n                self.resolveDayCovers()"] {
            XCTAssertTrue(library.contains(call), call)
        }
        XCTAssertEqual(library.components(separatedBy: "isPrivacyLocked = ").count - 1, 2, "set in the one place that clears")
        XCTAssertTrue(block(in: library, from: "private func resolveDayCovers() {").contains("let composable = isPrivacyLocked ? [] :"))
        let all = block(in: try code("Yap/Services/YapMeetingArtworkGenerator.swift"), from: "    func removeAll() {")
        XCTAssertTrue(all.contains("files.removeAll()\n        decoded.removeImages()"))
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
        let sealed = try XCTUnwrap(fetch.range(of: "let sealing = sealArtwork(of: snapshot)"))
        let purged = try XCTUnwrap(fetch.range(of: "await sealing.value\n        await artwork.purge(keeping: snapshot.referencedArtworkIDs())"))
        let shown = try XCTUnwrap(fetch.range(of: "macVibes = snapshot\n"))
        XCTAssertLessThan(sealed.lowerBound, shown.lowerBound, "known to the cache before anything asks for a cover")
        let fetched = try XCTUnwrap(fetch.range(of: "await prefetchArtwork(for: shown"))
        XCTAssertLessThan(saved.lowerBound, sealed.lowerBound)
        XCTAssertLessThan(sealed.lowerBound, purged.lowerBound)
        // The switch itself, whoever flipped it, and a launch with the lock on.
        let app = try code("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(block(in: app, from: "private func applyPrivacyLockEffects(_ effects: YapPrivacyLockEffects) {")
            .contains("sync.setPrivacyLocked(settings.privacyLockEnabled)"))
        XCTAssertTrue(app.contains("sync.setPrivacyLocked(loadedSettings.privacyLockEnabled)"))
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
