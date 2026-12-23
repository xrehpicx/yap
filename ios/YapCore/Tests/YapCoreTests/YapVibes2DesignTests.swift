import XCTest
@testable import YapCore

/// The redesigned Vibes tab.
///
///   Words      the day is said once, in the header; a row says when, how long and how many;
///              each sound is named once
///   Today      an eyebrow, a score against the last day that had one, one line of counts
///   Status     where the page came from, in one line
///   App        one kind of cover everywhere, nothing at all behind a locked row, five hues
///              for five moods, every page clear of the floating tab bar, and the new files
///              in the app and only there
final class YapVibes2DesignTests: XCTestCase {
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

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The source without its comments.
    private func code(_ path: String) throws -> String {
        try source(path).components(separatedBy: .newlines)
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

    private func sound(_ label: String, _ count: Int = 1) -> YapVibesSoundTag {
        YapVibesSoundTag(label: label, category: "animal", count: count)
    }

    private func meeting(
        _ id: String, at iso: String, isAmbient: Bool = false, isLocked: Bool = false, sounds: [YapVibesSoundTag] = []
    ) -> YapVibesMeeting {
        YapVibesMeeting(
            id: id, title: isLocked ? YapVibesMeeting.lockedTitle : "Title \(id)", createdAt: iso, date: "1999-01-01",
            durationSeconds: 300, isAmbient: isAmbient, isLocked: isLocked, dominantMoodLabel: isLocked ? nil : "Calm",
            chillScore: isLocked ? nil : 82, sounds: sounds, speakerCount: 3
        )
    }

    // MARK: - Words

    func testRowsAreUnderTheDayTheirTimeIsReadIn() {
        let days = YapVibesPresentation.days([
            meeting("a", at: "2027-01-15T20:02:00Z"), meeting("b", at: "2027-01-15T00:30:00Z"),
            meeting("c", at: "2027-01-14T23:30:00Z"), meeting("d", at: "2027-01-12T09:00:00Z"),
        ], now: now, calendar: utc)
        XCTAssertEqual(days.map(\.label), ["Today", "Yesterday", "Tue, Jan 12"])
        XCTAssertEqual(days.map { $0.meetings.map(\.id) }, [["a", "b"], ["c"], ["d"]])
        // No row says which day it is again.
        for row in days.flatMap(\.meetings) {
            let meta = YapVibesPresentation.meta(row, calendar: utc, locale: Locale(identifier: "en_US"))
            XCTAssertFalse(meta.contains("Today") || meta.contains("Yesterday") || meta.contains("Jan"), meta)
        }
        // In another time zone the same moment is on another day.
        var india = utc
        india.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        XCTAssertEqual(YapVibesPresentation.days([meeting("c", at: "2027-01-14T23:30:00Z")], now: now, calendar: india).map(\.key), ["2027-01-15"])
        XCTAssertEqual(YapVibesPresentation.days([meeting("x", at: "nonsense")], now: now, calendar: utc).map(\.key), ["1999-01-01"])
        XCTAssertEqual(YapVibesPresentation.days([]), [])
    }

    func testTheLineOfFacts() {
        func meta(_ meeting: YapVibesMeeting) -> String {
            // The system puts a narrow space before "PM".
            YapVibesPresentation.meta(meeting, calendar: utc, locale: Locale(identifier: "en_US"))
                .replacingOccurrences(of: "\u{202F}", with: " ")
        }
        XCTAssertEqual(meta(meeting("a", at: "2027-01-15T20:02:00Z")), "8:02 PM · 5 min · 3 speakers")
        XCTAssertEqual(meta(meeting("a", at: "2027-01-15T20:02:00Z", isAmbient: true, isLocked: true)), "8:02 PM · 5 min")
        var short = meeting("a", at: "2027-01-15T20:02:00Z")
        short.speakerCount = 1
        short.durationSeconds = 0
        XCTAssertEqual(meta(short), "8:02 PM · 1 speaker")
        XCTAssertEqual(YapVibesPresentation.mood("Calm", chillScore: 82), "Calm 82")
        XCTAssertEqual(YapVibesPresentation.mood("Calm", chillScore: nil), "Calm")
        XCTAssertNil(YapVibesPresentation.mood(nil, chillScore: 82))
        XCTAssertEqual([48, 720, 3_900, 7_200, .nan].map(YapEditorialFormat.duration), ["48 sec", "12 min", "1 hr 5 min", "2 hr", "0 sec"])
    }

    func testEachSoundIsNamedOnce() throws {
        let heard = [sound("Dog", 2), sound("Music", 4), sound("dog", 3), sound(" "), sound("Rain")]
        let distinct = YapVibesPresentation.sounds(heard)
        XCTAssertEqual(distinct.map(\.label), ["Dog", "Music", "Rain"])
        XCTAssertEqual(distinct.map(\.count), [5, 4, 1])
        XCTAssertEqual(try XCTUnwrap(YapVibesPresentation.soundChip(heard)).text, "Dog +2")
        XCTAssertEqual(try XCTUnwrap(YapVibesPresentation.soundChip([sound("Dog"), sound("DOG")])).text, "Dog")
        XCTAssertNil(YapVibesPresentation.soundChip([]))
    }

    func testFilterAndSearch() {
        let all = [
            meeting("a", at: "2027-01-15T20:00:00Z", sounds: [sound("Dog")]), meeting("b", at: "2027-01-15T19:00:00Z", isAmbient: true),
            meeting("c", at: "2027-01-15T18:00:00Z", isAmbient: true, isLocked: true),
        ]
        func ids(_ filter: YapVibesFilter = .all, _ query: String = "") -> [String] {
            YapVibesPresentation.listed(all, filter: filter, query: query).map(\.id)
        }
        XCTAssertEqual(YapVibesFilter.allCases.map(\.rawValue), ["All", "Meetings", "Moments"])
        XCTAssertEqual(ids(), ["a", "b", "c"])
        XCTAssertEqual(ids(.meetings), ["a"])
        XCTAssertEqual(ids(.moments), ["b", "c"])
        XCTAssertEqual(ids(.all, "dog"), ["a"])
        XCTAssertEqual(ids(.all, " calm "), ["a", "b"])
        XCTAssertEqual(ids(.moments, "title"), ["b"])
        XCTAssertEqual(ids(.all, "locked"), [], "a locked moment is found by nothing")
        // By the name it was given here.
        XCTAssertEqual(YapVibesPresentation.listed(all, query: "budget") { $0.id == "b" ? "Budget" : $0.title }.map(\.id), ["b"])
    }

    // MARK: - Today

    func testTodaysLines() throws {
        XCTAssertEqual(YapVibesPresentation.eyebrow("2027-01-15", now: now, calendar: utc), "TODAY · FRI JAN 15")
        XCTAssertEqual(YapVibesPresentation.eyebrow("2027-01-14", now: now, calendar: utc), "THU JAN 14")
        var day = YapVibesDay(date: "2027-01-15", title: "")
        XCTAssertEqual(YapVibesPresentation.counts(of: day), "Nothing heard yet")
        XCTAssertEqual(YapVibesPresentation.moods(of: day), [])
        day.dictationCount = 12
        day.meetingCount = 1
        day.ambientCount = 5
        day.lockedCount = 2
        day.wordCount = 3_120
        XCTAssertEqual(YapVibesPresentation.counts(of: day), "12 dictations · 1 meeting · 5 moments · 2 locked · 3,120 words")

        // Against the last day before it that has a score, which is not always yesterday.
        let daily = [
            YapVibesDailyPoint(date: "2027-01-10", chillScore: 40), YapVibesDailyPoint(date: "2027-01-12", chillScore: 70),
            YapVibesDailyPoint(date: "2027-01-14"), YapVibesDailyPoint(date: "2027-01-15", chillScore: 82),
        ]
        XCTAssertNil(YapVibesPresentation.chillChange(of: day, daily: daily))
        day.chillScore = 82
        let change = try XCTUnwrap(YapVibesPresentation.chillChange(of: day, daily: daily))
        XCTAssertEqual(change.change, 12)
        XCTAssertEqual(change.since, "2027-01-12")
        XCTAssertNil(YapVibesPresentation.chillChange(of: day, daily: [daily[3]]))

        // The user's own voice, else the room, else the one mood known.
        day.dominantMood = "sad"
        XCTAssertEqual(YapVibesPresentation.moods(of: day).map(\.mood), ["sad"])
        day.conversationMoods = [YapVibesMoodShare(mood: "angry", label: "Heated", count: 1, fraction: 1)]
        XCTAssertEqual(YapVibesPresentation.moods(of: day).map(\.mood), ["angry"])
        day.moods = [YapVibesMoodShare(mood: "happy", label: "Upbeat", count: 1, fraction: 1)]
        XCTAssertEqual(YapVibesPresentation.moods(of: day).map(\.mood), ["happy"])
    }

    func testStatus() {
        let synced = now.timeIntervalSince1970 - 125
        func status(_ link: YapVibesPresentation.Link, _ name: String = "MacBook Pro", _ at: Double? = nil) -> String {
            YapVibesPresentation.status(link, macName: name, lastSyncedAt: at, now: now)
        }
        XCTAssertEqual(status(.idle, "MacBook Pro", synced), "MacBook Pro · Synced 2 min ago")
        XCTAssertEqual(status(.idle), "MacBook Pro · Not synced yet")
        XCTAssertEqual(status(.unreachable, "MacBook Pro", synced), "Not reachable · showing saved Vibes")
        XCTAssertEqual(status(.unpaired, ""), "This iPhone only")
        XCTAssertEqual(status(.syncing, ""), "Your Mac · Syncing…")
    }

    // MARK: - The App

    private let vibesFiles = ["VibesTabView", "VibesHero", "VibesMomentRows", "VibesComponents", "VibeDetailViews"].map { "Yap/Views/\($0).swift" }

    func testThereIsOneKindOfCover() throws {
        for path in vibesFiles {
            let view = try code(path)
            XCTAssertFalse(view.contains("VibeCover("), path)
            XCTAssertFalse(view.contains("struct VibeCover:"), path)
            XCTAssertFalse(view.contains("YapTheme.surface"), path)
            XCTAssertFalse(view.contains("YapTheme.background"), path)
        }
        let rows = try code("Yap/Views/VibesMomentRows.swift")
        XCTAssertTrue(rows.contains("YapEditorialCoverSleeve(meeting: entry, style: .vibesRow)"))
        let hero = try code("Yap/Views/VibesHero.swift")
        XCTAssertTrue(hero.contains("VibeDaySleeve(day: day, style: .vibesHero)"))
        XCTAssertTrue(try code("Yap/Views/VibesTabView.swift").contains("VibeDaySleeve(day: day, style: .vibesCard)"))
        // The day's photo or painted cover first: one composed here only without either.
        XCTAssertTrue(hero.contains("artwork == nil && localCoverFilename == nil && !hidesCover ? library.dayCovers[date] : nil"))
        let design = try code("Yap/Views/YapEditorialDesign.swift")
        let side = block(in: design, from: "var side: CGFloat {")
        XCTAssertTrue(side.contains("case .vibesRow: return 56"))
        XCTAssertTrue(side.contains("case .vibesHero: return 132"))
        XCTAssertTrue(side.contains("case .vibesCard: return 148"))
        // Decoded at the size it is drawn at.
        XCTAssertTrue(design.contains("localCoverFilename: localCoverFilename, maxPixel: pixels"))
    }

    func testACoverTheMacTakesBackComesDown() throws {
        let gone = block(in: try code("Yap/Services/YapArtworkCache.swift") + "\n}", from: "case .gone?:")
        let removed = try XCTUnwrap(gone.range(of: "removeFiles(id)"))
        let said = try XCTUnwrap(gone.range(of: "post(name: Self.artworkGone, object: id)"))
        XCTAssertLessThan(removed.lowerBound, said.lowerBound)
        let view = block(in: try code("Yap/Views/VibesComponents.swift"), from: "struct YapArtworkView: View {")
        XCTAssertTrue(view.contains("publisher(for: YapArtworkCache.artworkGone)"))
        XCTAssertTrue(view.contains("note.object as? String == reference.id"))
        // Nor is another version of a day's cover: the picture that is up is the one named.
        XCTAssertTrue(view.contains("if let image, isShowingItsOwn {"))
        XCTAssertTrue(view.contains(#""\(reference.id)@\(reference.etag ?? "")""#))
    }

    func testNothingIsBehindALockedRow() throws {
        let rows = try code("Yap/Views/VibesMomentRows.swift")
        let locked = block(in: rows, from: "struct VibeLockedRow: View {")
        XCTAssertTrue(locked.contains("VibeLockedTile("))
        for given in [
            "YapEditorialCoverSleeve(", "YapArtworkView", "YapCoverPicture", "Palette", "palette", "reference", ".task", "onAppear",
            "NavigationLink", "Button", "meeting.title", "sounds", "ood", "library",
        ] {
            XCTAssertFalse(locked.contains(given), given)
        }
        let row = block(in: rows, from: "private func row(_ meeting: YapVibesMeeting) -> some View {")
        XCTAssertTrue(row.contains("if meeting.isLocked {\n            VibeLockedRow(meeting: meeting)"))
        XCTAssertEqual(rows.components(separatedBy: "VibeMeetingRow(").count - 1, 1, "drawn in the one place that asks first")
        XCTAssertTrue(rows.contains("meetings.filter { !$0.isLocked }.map(\\.id)"), "and no cover is asked for")
        let day = block(in: try code("Yap/Views/VibesHero.swift"), from: "struct VibeDaySleeve: View {")
        XCTAssertTrue(day.contains("if day.hidesCover {\n            VibeLockedTile("))
        // With Privacy Lock on, a meeting's row wears the lock as well, in the list and on its page.
        let sleeve = block(in: rows, from: "private var sleeve: some View {")
        XCTAssertTrue(sleeve.contains("if isPrivacyLocked {\n            VibeLockedTile("))
        XCTAssertTrue(try code("Yap/Views/YapEditorialDesign.swift").contains("isLocked: entry.isLocked || entry.cover.source == .hidden"))
        XCTAssertTrue(try code("Yap/Views/AmbientTabView.swift").contains("isLocked: vibesDay?.hidesCover == true"))
    }

    func testFiveMoodsAreFiveHues() throws {
        // The colors as they are written, read back.
        let palette = block(in: try code("Yap/Views/YapEditorialDesign.swift"), from: "static func paperMood(_ mood: YapVibeMood, _ scheme: ColorScheme) -> Color {")
        for isDark in [true, false] {
            var hues: [Double] = []
            for mood in YapVibeMood.allCases {
                let start = try XCTUnwrap(palette.range(of: "case (.\(mood.rawValue), \(isDark)): hex = 0x"))
                let color = try XCTUnwrap(YapVibesRGBColor(hex: String(palette[start.upperBound...].prefix(6))))
                hues.append(YapSpeakerPalette.hueDegrees(color))
            }
            for a in hues.indices {
                for b in hues.indices where b > a {
                    let apart = abs(hues[a] - hues[b])
                    XCTAssertGreaterThan(min(apart, 360 - apart), 20, "\(YapVibeMood.allCases[a]) and \(YapVibeMood.allCases[b]), dark: \(isDark)")
                }
            }
        }
        XCTAssertTrue(block(in: try code("Yap/Views/VibesComponents.swift"), from: "var scaleColor: Color {").contains("YapEditorialPalette.paperMood("))
    }

    func testThePagesEndClearOfTheTabBar() throws {
        let design = try code("Yap/Views/YapEditorialDesign.swift")
        let clearance = block(in: design, from: "private struct YapFloatingBarClearance: ViewModifier {")
        XCTAssertTrue(clearance.contains(".contentMargins(.bottom, 24, for: .scrollContent)"))
        XCTAssertTrue(clearance.contains("if #available(iOS 26.0, *) {\n            clear.scrollEdgeEffectStyle(.soft, for: .bottom)"))
        for (path, pages) in [
            ("Yap/Views/MeetingsTabView.swift", 1), ("Yap/Views/AmbientTabView.swift", 1), ("Yap/Views/MeetingDetailView.swift", 1),
            ("Yap/Views/VibesTabView.swift", 2), ("Yap/Views/VibeDetailViews.swift", 2), ("Yap/Views/VibesMomentRows.swift", 1),
        ] {
            let view = try code(path)
            XCTAssertEqual(view.components(separatedBy: ".yapFloatingBarClearance()").count - 1, pages, path)
            XCTAssertFalse(view.contains("tabBarMinimizeBehavior"), path)
        }
        XCTAssertFalse(try code("Yap/Views/YapRootView.swift").contains("tabBarMinimizeBehavior"))
    }

    func testTheTabOpensOnTodayAndSeeAllIsLazy() throws {
        let tab = try code("Yap/Views/VibesTabView.swift")
        let content = block(in: tab, from: "private var content: some View {")
        var last = content.startIndex
        for part in ["VibeStatusPill(", "hero(today)", "VibePersonaCard(", ".id(VibeAnchor.persona)", "VibePairMacRow()", "VibeAlmanac(", ".id(VibeAnchor.trends)", "daysSection", "meetingsSection", "rhythmSection"] {
            let place = try XCTUnwrap(content.range(of: part), part).lowerBound
            XCTAssertLessThanOrEqual(last, place, part)
            last = place
        }
        XCTAssertTrue(tab.contains("listedMeetings = 6"))
        XCTAssertTrue(tab.contains("VibeDayCrown(day: today"))
        let all = block(in: try code("Yap/Views/VibesMomentRows.swift"), from: "struct VibeAllMeetingsView: View {")
        for part in ["LazyVStack(", ".searchable(", "VibeFilterBar(", ".yapFloatingBarClearance()", ".vibeCovers(for: shown)"] {
            XCTAssertTrue(all.contains(part), part)
        }
    }

    func testTheNewFilesAreInTheAppAndOnlyThere() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        func sources(of name: String) throws -> String {
            let target = block(in: project, from: "/* \(name) */ = {\n\t\t\tisa = PBXNativeTarget;")
            let phase = try XCTUnwrap(target.range(of: #"[0-9A-F]{24} /\* Sources \*/"#, options: .regularExpression))
            return block(in: project, from: "\(target[phase].prefix(24)) /* Sources */ = {\n\t\t\tisa = PBXSourcesBuildPhase;")
        }
        for file in ["VibesHero.swift", "VibesMomentRows.swift"] {
            XCTAssertEqual(project.components(separatedBy: "/* \(file)").count - 1, 5, file)
            XCTAssertTrue(try sources(of: "Yap").contains("/* \(file) in Sources */"), file)
            for other in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"] {
                XCTAssertFalse(try sources(of: other).contains(file), "\(file) in \(other)")
            }
        }
    }
}
