import XCTest
@testable import YapCore

/// Build 9, the Meetings and Ambient tabs.
///
///   Tabs        Ambient, Meetings, Vibes, Settings; Dictation is the second half of
///               Meetings, and every link lands on the right half
///   Speakers    "You" is the caret orange and nobody else comes near it
///   Covers      a meeting with no cover gets one of ten gradients, the same one every time
///   Ribbon      neighbouring moods are one band
///   Timeline    Ambient turns become moments, with quiet said out loud between them
///   Library     a meeting recorded here is joined to its Vibes; one from the Mac has no
///               transcript; Privacy Lock leaves nothing that was said
///   Notes       a title, notes and a ticked action item are still there after a relaunch
///   Review      a link to a tab clears what was pushed there; Privacy Lock seals the live
///               notes; notes typed just before Stop are kept; ten minutes of quiet is said
final class YapBuild9MeetingsAmbientTests: XCTestCase {

    // MARK: - Helpers

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The source without its comments.
    private func code(_ source: String) -> String {
        source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it.
    private func block(in code: String, from opening: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", file: file, line: line)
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
        XCTFail("\(opening) is never closed", file: file, line: line)
        return ""
    }

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild9-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = "com.yap.tests.build9.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)
        return (store, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    /// The same files, as a second launch would open them.
    private func reopened(_ store: YapSharedStore) -> YapSharedStore {
        YapSharedStore(
            customContainerURL: store.containerURL,
            customDefaults: UserDefaults(suiteName: "com.yap.tests.build9.reopen.\(UUID().uuidString)")!,
            enableDarwinNotifications: false
        )
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }

    /// 2:00 PM on a Monday.
    private var afternoon: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 14))!
    }

    private func turn(
        _ speaker: String, _ text: String, at date: Date,
        source: YapTurnSource = .ambient, session: UUID? = nil,
        tags: [YapSoundTag] = [], mood: YapMoodTag? = nil, origin: YapTurnOrigin? = nil
    ) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: speaker, text: text, timestamp: date, source: source, sessionId: session,
            soundTags: tags, moodTag: mood, origin: origin
        )
    }

    // MARK: - Tabs & Links

    func testTheTabBarIsMeetingsAmbientVibesSettings() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        let tabs = block(in: model, from: "enum YapTab: Int, Hashable, CaseIterable {")
        // The cases are in tab bar order, and Yap opens on the first.
        XCTAssertTrue(tabs.contains("case meetings = 0\n    case ambient = 1\n    case chats = 5\n    case vibes = 4\n    case settings = 3"))
        XCTAssertTrue(model.contains("@Published var selectedTab: YapTab = .meetings"))
        XCTAssertFalse(tabs.contains("case dictate"))
        XCTAssertTrue(model.contains(
            "enum YapMeetingsSegment: String, Hashable, CaseIterable {\n    case meetings = \"Meetings\"\n    case dictation = \"Dictation\""
        ))
        XCTAssertTrue(model.contains("@Published var meetingsSegment: YapMeetingsSegment = .meetings"))

        let root = code(try source("Yap/Views/YapRootView.swift"))
        let order = ["MeetingsTabView()", "AmbientTabView()", "YapChatsTabView(chats: chats)", "VibesTabView()", "SettingsTabView()"]
        let positions = try order.map { try XCTUnwrap(root.range(of: $0), $0).lowerBound }
        XCTAssertEqual(positions, positions.sorted())
        XCTAssertTrue(root.contains("Label(\"Meetings\", systemImage: \"person.2.wave.2\")"))
        XCTAssertFalse(root.contains("DictateTabView"))
        // Both tabs draw from one library, built once.
        XCTAssertTrue(root.contains(".environmentObject(model.library)"))
    }

    func testEveryLinkLandsOnTheRightHalfOfTheMeetingsTab() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        let show = block(in: model, from: "func showMeetingsTab(_ segment: YapMeetingsSegment, route: YapMeetingsRoute? = nil) {")
        XCTAssertTrue(show.contains("selectedTab = .meetings\n        meetingsSegment = segment"))

        let links = block(in: model, from: "func handleIncomingURL(_ url: URL) {")
        // `yap://dictate` lands on Dictation. Yap Keyboard's wake (`wake=1`), from the
        // other Build 9 branch, is turned away first and switches nothing.
        let dictate = block(in: links, from: "case \"dictate\":")
        XCTAssertTrue(links.contains(
            "case \"dictate\":\n            if YapKeyboardWakeLink.request(from: url) == .wakeOnly {\n                handleKeyboardWake()\n                break\n            }\n            showMeetingsTab(.dictation)"
        ), dictate)
        XCTAssertTrue(links.contains("case \"meeting\", \"meetings\":"))
        XCTAssertTrue(links.contains("showMeetingsTab(.meetings, route: page == \"live\" && activeMeeting != nil ? .live : nil)"))
        XCTAssertTrue(links.contains("case \"keyboard\":\n            openSettings(.keyboard)"))

        // The Live Activity's own tap: a dictation to Dictation, a meeting to Meetings,
        // Ambient Listening to Ambient.
        let live = block(in: links, from: "case \"live-session\":")
        let dictation = try XCTUnwrap(live.range(of: "} else if islandDictation != nil {\n                showMeetingsTab(.dictation)"))
        let meeting = try XCTUnwrap(live.range(of: "} else if activeMeeting != nil {\n                showMeetingsTab(.meetings, route: .live)"))
        let ambient = try XCTUnwrap(live.range(of: "} else if isAmbientListening {\n                showAmbientTab()"))
        XCTAssertLessThan(dictation.lowerBound, meeting.lowerBound)
        XCTAssertLessThan(meeting.lowerBound, ambient.lowerBound)
        XCTAssertFalse(model.contains("selectedTab = .dictate"))

        // A meeting iOS brought Yap forward for is started on the Meetings tab.
        let foreground = block(in: model, from: "func startMeetingInForeground() {")
        XCTAssertTrue(foreground.contains("showMeetingsTab(.meetings)"))

        // The Recent Dictations widget.
        let open = block(in: model, from: "func open(_ destination: YapWidgetLink.Destination) {")
        XCTAssertTrue(open.contains("case .history:\n            showMeetingsTab(.dictation)"))
    }

    // MARK: - Review: A Link Clears What Was Pushed

    func testALinkToATabReplacesWhatWasPushedThere() {
        var meetings = YapTabNavigation<String>()
        XCTAssertEqual(meetings.path, [])
        XCTAssertEqual(meetings.rootResetToken, 0)

        // A meeting's page is open, pushed by a tap in the list.
        meetings.path = ["meeting-a"]
        // `yap://meeting/live`: the live workspace, with nothing of before under it.
        meetings.show("live")
        XCTAssertEqual(meetings.path, ["live"])
        XCTAssertEqual(meetings.rootResetToken, 0)
        // Deeper still, then `yap://meetings`: the tab from its top.
        meetings.path = ["live", "meeting-b"]
        meetings.show()
        XCTAssertEqual(meetings.path, [])
        XCTAssertEqual(meetings.rootResetToken, 1)
        // Asked for again with nothing pushed: the count still moves, for what the tab's
        // view keeps over its first page (a dictation that was opened, a photo's sheet).
        meetings.show(nil)
        XCTAssertEqual(meetings.path, [])
        XCTAssertEqual(meetings.rootResetToken, 2)
        // The same page asked for twice is one page.
        meetings.show("live")
        meetings.show("live")
        XCTAssertEqual(meetings.path, ["live"])
        XCTAssertEqual(meetings.rootResetToken, 2)
    }

    func testRootLinksClearStaleNavigationPaths() throws {
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        // The pushed pages are the model's, so a link can replace them.
        XCTAssertTrue(model.contains("@Published var meetingsNavigation = YapTabNavigation<YapMeetingsRoute>()"))
        XCTAssertTrue(model.contains("@Published var ambientNavigation = YapTabNavigation<VibeRoute>()"))
        XCTAssertFalse(model.contains("meetingsRoute"))

        // Every way to the Meetings tab goes through one place, which replaces the path:
        // `route: nil` is the tab from its top.
        let show = block(in: model, from: "func showMeetingsTab(_ segment: YapMeetingsSegment, route: YapMeetingsRoute? = nil) {")
        XCTAssertTrue(show.contains("meetingsNavigation.show(route)"))
        let ambient = block(in: model, from: "func showAmbientTab() {")
        XCTAssertTrue(ambient.contains("selectedTab = .ambient\n        ambientNavigation.show()"))

        let links = block(in: model, from: "func handleIncomingURL(_ url: URL) {")
        // `yap://meetings` to the list, `yap://meeting/live` to the workspace.
        XCTAssertTrue(links.contains("showMeetingsTab(.meetings, route: page == \"live\" && activeMeeting != nil ? .live : nil)"))
        // `yap://dictate`, and the Live Activity's tap in each of its cases.
        XCTAssertTrue(links.contains("showMeetingsTab(.dictation)\n            if value(\"source\") == \"keyboard\" {"))
        let live = block(in: links, from: "case \"live-session\":")
        XCTAssertEqual(live.components(separatedBy: "showMeetingsTab(").count - 1, 4)
        XCTAssertTrue(live.contains("showAmbientTab()"))
        XCTAssertFalse(live.contains("selectedTab ="))
        // A mark keeps the live workspace it is counted in, and no other meeting's page.
        let mark = block(in: links, from: "case YapLiveActivityAction.markMoment.rawValue:")
        XCTAssertTrue(mark.contains("showMeetingsTab(.meetings, route: meetingsNavigation.path == [.live] ? .live : nil)"))
        // With no meeting the mark is Ambient Listening's: the Ambient tab from its top,
        // not with the day's or the meeting's page that was last pushed there still on it.
        XCTAssertTrue(mark.contains("} else {\n                showAmbientTab()\n            }\n            markMoment()"))
        XCTAssertFalse(mark.contains("selectedTab ="))
        // What that does to a page left open there: gone, and the tab's own sheets told.
        var ambientPages = YapTabNavigation<String>(path: ["day-2026-12-19", "meeting"])
        let token = ambientPages.rootResetToken
        ambientPages.show()
        XCTAssertEqual(ambientPages.path, [])
        XCTAssertNotEqual(ambientPages.rootResetToken, token)

        // A widget's link: Dictation and Ambient from their tops, before what the link
        // names (a dictation, a photo) is opened there.
        let open = block(in: model, from: "func open(_ destination: YapWidgetLink.Destination) {")
        XCTAssertTrue(open.contains("case .history:\n            showMeetingsTab(.dictation)"))
        XCTAssertTrue(open.contains("case .ambient, .visualNotes:\n            showAmbientTab()"))
        let cleared = try XCTUnwrap(open.range(of: "showAmbientTab()"))
        let handed = try XCTUnwrap(open.range(of: "widgetDestination = destination == .ambient ? nil : destination"))
        XCTAssertLessThan(cleared.lowerBound, handed.lowerBound)
        XCTAssertTrue(block(in: model, from: "func startAmbientInForeground() {").contains("showAmbientTab()"))

        // The tabs draw the model's paths, and keep none of their own.
        let meetings = code(try source("Yap/Views/MeetingsTabView.swift"))
        let meetingsTab = block(in: meetings, from: "struct MeetingsTabView: View {")
        XCTAssertTrue(meetingsTab.contains("NavigationStack(path: $model.meetingsNavigation.path) {"))
        XCTAssertFalse(meetingsTab.contains("@State"))
        XCTAssertTrue(meetingsTab.contains("LiveMeetingView(path: $model.meetingsNavigation.path)"))
        let ambientTab = code(try source("Yap/Views/AmbientTabView.swift"))
        XCTAssertTrue(ambientTab.contains("NavigationStack(path: $model.ambientNavigation.path) {"))
        XCTAssertFalse(ambientTab.contains("NavigationPath()"))
        XCTAssertTrue(ambientTab.contains("model.ambientNavigation.path.append(.meeting(meeting.id))"))

        // What a tab's view keeps for itself is taken down when the tab is asked for from
        // its top: the photo's sheet on Ambient, the opened dictation on Dictation. The
        // link that names a photo or a dictation still opens it, in the same handler.
        XCTAssertTrue(ambientTab.contains(
            "destination: model.widgetDestination, reset: model.ambientNavigation.rootResetToken"
        ))
        let photo = block(in: ambientTab, from: "guard case .visualNotes(let id) = request.destination else {")
        XCTAssertTrue(photo.contains("if request.reset != before.reset {\n                                openedPhoto = nil"))
        let dictate = code(try source("Yap/Views/DictateTabView.swift"))
        XCTAssertTrue(dictate.contains(
            "destination: model.widgetDestination, reset: model.meetingsNavigation.rootResetToken"
        ))
        let dictation = block(in: dictate, from: "guard case .history(let id) = request.destination else {")
        XCTAssertTrue(dictation.contains("if request.reset != before.reset {\n                    openedDictationID = nil"))
    }

    func testTheMeetingsTabIsOneStackWithDictationInsideIt() throws {
        let tab = code(try source("Yap/Views/MeetingsTabView.swift"))
        XCTAssertEqual(tab.components(separatedBy: "NavigationStack").count - 1, 1)
        let body = block(in: tab, from: "struct MeetingsTabView: View {")
        XCTAssertTrue(body.contains("case .meetings:\n                    MeetingsLibraryView(path: $model.meetingsNavigation.path)"))
        XCTAssertTrue(body.contains("case .dictation:\n                    DictateContentView()"))
        XCTAssertTrue(body.contains("Picker(\"Show\", selection: $model.meetingsSegment) {"))
        XCTAssertTrue(body.contains(".pickerStyle(.segmented)"))
        // A page asked for from outside is on the model's path before the tab is drawn,
        // so nothing has to be taken when it is.
        XCTAssertTrue(body.contains("NavigationStack(path: $model.meetingsNavigation.path) {"))
        XCTAssertFalse(body.contains("meetingsRoute"))
        // The library is not a grouped settings list.
        XCTAssertFalse(tab.contains(".insetGrouped"))
        XCTAssertFalse(tab.contains("List {"))

        // Dictation brings no stack of its own, and still takes the widget's link.
        let dictate = code(try source("Yap/Views/DictateTabView.swift"))
        let content = block(in: dictate, from: "struct DictateContentView: View {")
        XCTAssertFalse(content.contains("NavigationStack"))
        XCTAssertTrue(content.contains("YapDictateOrb(isListening: isAppDictation)"))
        XCTAssertTrue(content.contains("guard case .history(let id) = request.destination else {"))
        XCTAssertTrue(content.contains(".navigationDestination(item: $openedDictationID) { id in"))
        XCTAssertTrue(content.contains(".accessibilityIdentifier(\"dictate_snippets_button\")"))

        // The Ambient tab is not a grouped list any more either.
        let ambient = code(try source("Yap/Views/AmbientTabView.swift"))
        XCTAssertFalse(ambient.contains(".insetGrouped"))
        XCTAssertFalse(ambient.contains("List {"))
        XCTAssertTrue(ambient.contains("AmbientDayScrubber("))
        XCTAssertTrue(ambient.contains("YapCoverCrownBackdrop("))

        // A meeting opens the same page from the Meetings list, from Vibes and from the rail.
        XCTAssertTrue(tab.contains("case .meeting(let id):\n                    MeetingDetailView(meetingID: id)"))
        XCTAssertTrue(code(try source("Yap/Views/VibesTabView.swift")).contains("case .meeting(let id):\n            MeetingDetailView(meetingID: id)"))
        XCTAssertTrue(ambient.contains("case .meeting(let id):\n                    MeetingDetailView(meetingID: id)"))

        // The guide says where the microphone is now.
        let onboarding = try source("Yap/Views/OnboardingFlowView.swift")
        XCTAssertFalse(onboarding.contains("Dictate tab"))
        XCTAssertTrue(onboarding.contains("open the Meetings tab and switch to Dictation at the top"))
    }

    func testTheNewFilesAreInTheAppAndCarryTheirOwnIDs() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        for file in [
            "YapEditorialDesign.swift", "MeetingsTabView.swift", "MeetingDetailView.swift", "LiveMeetingView.swift",
            "AmbientTimelineRows.swift", "QuickCatchUpSheetView.swift", "YapEditorialLibraryModel.swift",
            "YapBuild9MeetingsAmbientTests.swift",
        ] {
            let lines = project.components(separatedBy: .newlines).filter { $0.contains("/* \(file)") }
            XCTAssertEqual(lines.count, 4, file)
            // Ids of this branch's own, so the project file merges with the other track's.
            for line in lines {
                XCTAssertTrue(line.trimmingCharacters(in: .whitespaces).hasPrefix("D9B1"), line)
            }
        }
    }

    // MARK: - Speakers

    func testYouAreAlwaysTheCaretOrangeAndNobodyElseIsNearIt() {
        XCTAssertEqual(YapSpeakerPalette.youFill.hex, "#FF5A1F")
        for name in ["You", "you", " YOU ", "Me"] {
            XCTAssertEqual(YapSpeakerPalette.tint(for: name), YapSpeakerPalette.you, name)
        }
        XCTAssertEqual(YapSpeakerPalette.others.map(\.name), ["Cobalt", "Emerald", "Violet", "Amber", "Rose", "Teal"])
        for tint in YapSpeakerPalette.others {
            XCTAssertGreaterThan(
                YapSpeakerPalette.hueDistance(tint.fill, YapSpeakerPalette.youFill),
                YapSpeakerPalette.reservedHueDegrees, tint.name
            )
            // A name set small is readable on both canvases.
            XCTAssertGreaterThanOrEqual(YapSpeakerPalette.contrast(tint.textOnPaper, YapSpeakerPalette.paper), 4.5, tint.name)
            XCTAssertGreaterThanOrEqual(YapSpeakerPalette.contrast(tint.textOnCharcoal, YapSpeakerPalette.charcoal), 4.5, tint.name)
        }
        for name in ["Maya", "Alex", "Priya", "Speaker", "Speaker 2", "Remote", ""] {
            XCTAssertNotEqual(YapSpeakerPalette.tint(for: name), YapSpeakerPalette.you, name)
        }
    }

    func testASpeakerKeepsTheirColorAndARoomSharesNone() {
        XCTAssertEqual(YapSpeakerPalette.tint(for: "Maya"), YapSpeakerPalette.tint(for: " maya "))
        // The same on every launch: no hash that is seeded per process.
        XCTAssertEqual(YapSpeakerPalette.hash("maya"), 0x1b13_fbe2_b7c8_e8d0)
        XCTAssertEqual(YapSpeakerPalette.tint(for: "Maya").name, "Violet")
        XCTAssertEqual(YapSpeakerPalette.tint(for: "Priya").name, "Rose")

        let room = ["Maya", "You", "Alex", "Priya", "Sam", "Jo", "Lee"]
        let tints = YapSpeakerPalette.tints(for: room)
        XCTAssertEqual(YapSpeakerPalette.tint(for: "you", in: tints), YapSpeakerPalette.you)
        let others = room.filter { !YapSpeakerPalette.isYou($0) }.map { YapSpeakerPalette.tint(for: $0, in: tints).name }
        // Six people, six colors, each once.
        XCTAssertEqual(Set(others).count, 6)
        // The first to speak keeps the color they have everywhere else.
        XCTAssertEqual(YapSpeakerPalette.tint(for: "Maya", in: tints), YapSpeakerPalette.tint(for: "Maya"))
        // A seventh shares one; nobody gets the orange.
        let crowd = YapSpeakerPalette.tints(for: room + ["Kim"])
        XCTAssertNotEqual(YapSpeakerPalette.tint(for: "Kim", in: crowd), YapSpeakerPalette.you)
    }

    // MARK: - Covers

    func testAMeetingWithNoCoverGetsOneOfTenGradientsAndKeepsIt() {
        XCTAssertEqual(YapCuratedCovers.triads.count, 10)
        XCTAssertEqual(Set(YapCuratedCovers.triads.map(\.name)).count, 10)
        for triad in YapCuratedCovers.triads {
            // Dark-grounded: the ground is the darkest stop, and dark.
            XCTAssertLessThan(triad.ground.luminance, 0.16, triad.name)
            XCTAssertLessThan(triad.ground.luminance, triad.glow.luminance, triad.name)
        }
        let id = "iphone-0f2c1d6e-5b1a-4c57-9a43-2a7d0c1e9b10"
        XCTAssertEqual(YapCuratedCovers.triad(forID: id), YapCuratedCovers.triad(forID: id))
        // The title only decides when there is no id.
        XCTAssertEqual(YapCuratedCovers.index(forID: id, title: "A"), YapCuratedCovers.index(forID: id, title: "B"))
        XCTAssertEqual(YapCuratedCovers.index(forID: "", title: "Weekly Sync"), YapCuratedCovers.index(forID: "Weekly Sync"))
        // A week of days does not come out as seven of the same.
        let week = (14...20).map { YapCuratedCovers.index(forID: "2026-12-\($0)") }
        XCTAssertGreaterThanOrEqual(Set(week).count, 4)
        // Every one of the ten is reachable.
        let reached = Set((0..<400).map { YapCuratedCovers.index(forID: "meeting-\($0)") })
        XCTAssertEqual(reached.count, 10)
    }

    // MARK: - Mood Ribbon

    func testNeighbouringMoodsAreOneBand() {
        let samples = [
            YapVibesMoodSample(t: 0, mood: "neutral"), YapVibesMoodSample(t: 60, mood: "neutral"),
            YapVibesMoodSample(t: 120, mood: "happy"), YapVibesMoodSample(t: 180, mood: "happy"),
            YapVibesMoodSample(t: 240, mood: "angry"),
        ]
        let bands = YapMoodRibbon.bands(samples: samples, duration: 300)
        XCTAssertEqual(bands.map(\.mood), [.neutral, .happy, .angry])
        XCTAssertEqual(bands.first?.start, 0)
        XCTAssertEqual(try XCTUnwrap(bands.last?.end), 1, accuracy: 0.0001)
        XCTAssertEqual(bands[0].end, 0.4, accuracy: 0.0001)
        XCTAssertEqual(bands[1].end, 0.8, accuracy: 0.0001)
        for (earlier, later) in zip(bands, bands.dropFirst()) {
            XCTAssertEqual(earlier.end, later.start, accuracy: 0.0001)
        }

        // A first sample that comes late is read back to the start: no blank opening.
        let late = YapMoodRibbon.bands(samples: [YapVibesMoodSample(t: 90, mood: "sad")], duration: 180)
        XCTAssertEqual(late, [YapMoodBand(start: 0, end: 1, mood: .sad)])
        // A mood this build does not know is a gap, not a crash and not a guess.
        let unknown = YapMoodRibbon.bands(samples: [YapVibesMoodSample(t: 0, mood: "serene")], duration: 60)
        XCTAssertEqual(unknown.map(\.mood), [nil])
        XCTAssertTrue(YapMoodRibbon.bands(samples: [], duration: 60).isEmpty)
        // Samples past the stated length still fit the ribbon.
        let over = YapMoodRibbon.bands(samples: [YapVibesMoodSample(t: 0, mood: "happy"), YapVibesMoodSample(t: 500, mood: "sad")], duration: 60)
        XCTAssertTrue(over.allSatisfy { $0.start >= 0 && $0.end <= 1 && $0.end > $0.start })

        // Without a timeline: the shares, calm first, filling the ribbon.
        let shares = [
            YapVibesMoodShare(mood: "angry", label: "Heated", count: 1, fraction: 0.25),
            YapVibesMoodShare(mood: "neutral", label: "Calm", count: 3, fraction: 0.75),
        ]
        let split = YapMoodRibbon.bands(shares: shares)
        XCTAssertEqual(split.map(\.mood), [.neutral, .angry])
        XCTAssertEqual(split[0].end, 0.75, accuracy: 0.0001)
        XCTAssertEqual(split[1].end, 1, accuracy: 0.0001)
    }

    // MARK: - Formats

    func testTimesAreWrittenTheWayTheRailNeedsThem() {
        func at(_ hour: Int, _ minute: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: hour, minute: minute))!
        }
        XCTAssertEqual(YapEditorialFormat.railTime(at(10, 14), calendar: calendar), "10:14a")
        XCTAssertEqual(YapEditorialFormat.railTime(at(0, 5), calendar: calendar), "12:05a")
        XCTAssertEqual(YapEditorialFormat.railTime(at(12, 0), calendar: calendar), "12:00p")
        XCTAssertEqual(YapEditorialFormat.railTime(at(23, 59), calendar: calendar), "11:59p")
        XCTAssertEqual(YapEditorialFormat.hourLabel(at(8, 0), calendar: calendar), "8a")
        XCTAssertEqual(YapEditorialFormat.hourLabel(at(12, 0), calendar: calendar), "12p")
        XCTAssertEqual(YapEditorialFormat.hourLabel(at(16, 0), calendar: calendar), "4p")
        XCTAssertEqual(YapEditorialFormat.compactDuration(42), "42s")
        XCTAssertEqual(YapEditorialFormat.compactDuration(42 * 60), "42m")
        XCTAssertEqual(YapEditorialFormat.compactDuration(65 * 60), "1h 5m")
        XCTAssertEqual(YapEditorialFormat.compactDuration(120 * 60), "2h")
        XCTAssertEqual(YapEditorialFormat.clock(24 * 60 + 10), "24:10")
        XCTAssertEqual(YapEditorialFormat.clock(3750), "1:02:30")
        XCTAssertEqual(YapEditorialFormat.clock(-4), "0:00")
        XCTAssertEqual(YapEditorialFormat.words(3120), "3,120 words")
        XCTAssertEqual(YapEditorialFormat.words(1), "1 word")
        XCTAssertEqual(YapEditorialFormat.grouped(1_234_567), "1,234,567")
        XCTAssertEqual(YapEditorialFormat.grouped(999), "999")
        // Names nobody gave say how many, not who.
        XCTAssertEqual(YapEditorialFormat.namedSpeakers(["Speaker", "Maya", "Speaker 2", "You"]), "Maya, You")
        XCTAssertNil(YapEditorialFormat.namedSpeakers(["Speaker", "Remote"]))
    }

    // MARK: - What Was Meant

    func testADecisionAnActionAndAQuestionAreReadOffATurn() {
        XCTAssertEqual(YapTurnIntentReader.intents(text: "I'll send the Q4 deck by Friday."), [.action])
        XCTAssertEqual(YapTurnIntentReader.intents(text: "We decided to drop the beta label."), [.decision])
        XCTAssertEqual(YapTurnIntentReader.intents(text: "Who signs off the video?"), [.question])
        // A question is not also a promise.
        XCTAssertEqual(YapTurnIntentReader.intents(text: "Can you send it by Friday?"), [.question])
        XCTAssertEqual(YapTurnIntentReader.intents(text: "The noodle place has a line."), [])
        // The tags Yap gave the turn count, whatever the words.
        XCTAssertEqual(YapTurnIntentReader.intents(text: "Fine.", tags: [.decision, .actionItem]), [.decision, .action])
        // "will" inside a word is not a promise.
        XCTAssertEqual(YapTurnIntentReader.intents(text: "Goodwill is across the street."), [])

        XCTAssertEqual(YapTurnIntentReader.line("Next step: send the deck  to Maya."), "Send the deck to Maya.")
        XCTAssertEqual(YapTurnIntentReader.line("Plain sentence."), "Plain sentence.")
        let long = YapTurnIntentReader.line(String(repeating: "word ", count: 60), limit: 40)
        XCTAssertLessThanOrEqual(long.count, 40)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    // MARK: - Ambient Timeline

    func testAmbientTurnsBecomeMomentsWithQuietBetweenThem() throws {
        let start = afternoon
        let meetingID = UUID()
        let turns = [
            turn("Maya", "Let's lock the launch date for the fourteenth.", at: start, tags: [.decision], mood: .focused),
            turn("You", "I'll send the Q4 deck by Friday.", at: start.addingTimeInterval(60), mood: .focused),
            turn("Maya", "Who signs off the video?", at: start.addingTimeInterval(120), mood: .tense),
            // Nine minutes on: the same moment. Ten minutes is the limit.
            turn("You", "Good question, nobody yet.", at: start.addingTimeInterval(120 + 9 * 60), mood: .calm),
            // 42 minutes of nothing, then another moment.
            turn("Alex", "The noodle place has a line around the block.", at: start.addingTimeInterval(11 * 60 + 42 * 60 + 10), mood: .upbeat),
            // A meeting in between is not a moment.
            turn("Priya", "Press kit is half done.", at: start.addingTimeInterval(20 * 60), source: .meeting, session: meetingID),
            turn("You", "I'll take the screenshots.", at: start.addingTimeInterval(21 * 60), source: .meeting, session: meetingID),
        ]
        let session = YapMeetingSession(
            id: meetingID, title: "Weekly Sync", startedAt: start.addingTimeInterval(19 * 60),
            endedAt: start.addingTimeInterval(24 * 60), isActive: false
        )
        let days = YapAmbientTimeline.days(turns: turns, sessions: [session], calendar: calendar)
        XCTAssertEqual(days.map(\.key), ["2026-12-14"])
        let day = try XCTUnwrap(days.first)
        XCTAssertEqual(day.momentCount, 2)

        // Newest first.
        let episodes = day.episodes
        XCTAssertEqual(episodes.map(\.speakers), [["Alex"], ["Maya", "You"]])
        let first = try XCTUnwrap(episodes.last)
        XCTAssertEqual(first.turns.count, 4)
        // Named after the decision in it, not after whatever was said first.
        XCTAssertEqual(first.headline, "Let's lock the launch date for the fourteenth.")
        XCTAssertFalse(first.preview.contains(first.headline))
        XCTAssertTrue(first.preview.hasPrefix("I'll send the Q4 deck by Friday."))
        XCTAssertEqual(first.decisions, ["Let's lock the launch date for the fourteenth."])
        // The promise is open; the question was answered by the turn after it.
        XCTAssertEqual(first.openLoops, ["I'll send the Q4 deck by Friday."])
        XCTAssertEqual(first.dominantMood, .neutral)
        XCTAssertEqual(first.wordCount, 8 + 7 + 5 + 4)
        XCTAssertTrue(first.metaLine.hasSuffix("2 speakers · Maya, You"), first.metaLine)
        XCTAssertEqual(first.id, "episode-" + turns[0].id.uuidString.lowercased())

        // The meeting is one row that leads to the meeting.
        let meeting = try XCTUnwrap(day.items.compactMap { item -> YapAmbientMeetingMarker? in
            if case .meeting(let marker) = item { return marker }
            return nil
        }.first)
        XCTAssertEqual(meeting.id, YapMeetingLibrary.localID(meetingID))
        XCTAssertEqual(meeting.title, "Weekly Sync")
        XCTAssertEqual(meeting.durationSeconds, 5 * 60)
        XCTAssertFalse(meeting.isRecording)
        XCTAssertEqual(day.statsLine.components(separatedBy: " · ").first, "2 moments")
        XCTAssertTrue(day.statsLine.hasSuffix("3 people · 1 meeting"), day.statsLine)

        // Quiet is said out loud, once it is long enough to be worth saying.
        let quiet = day.items.compactMap { item -> YapAmbientQuietGap? in
            if case .quiet(let gap) = item { return gap }
            return nil
        }
        XCTAssertEqual(quiet.count, 1)
        XCTAssertTrue(try XCTUnwrap(quiet.first).label.hasSuffix("quiet · nothing saved"))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(quiet.first).durationSeconds, YapAmbientTimeline.quietGap)
        XCTAssertEqual(YapAmbientTimeline.quietGap, 10 * 60)
        // And sits between the two things it separates.
        let order = day.items.map { item -> String in
            switch item {
            case .episode: return "episode"
            case .meeting: return "meeting"
            case .quiet: return "quiet"
            default: return "other"
            }
        }
        XCTAssertEqual(order, ["episode", "quiet", "meeting", "episode"])

        // The meeting being recorded says so.
        let live = YapAmbientTimeline.days(turns: turns, sessions: [session], recordingMeeting: meetingID, calendar: calendar)
        XCTAssertTrue(live[0].items.contains { item in
            if case .meeting(let marker) = item { return marker.isRecording }
            return false
        })
    }

    /// The quiet that ends an Ambient moment is the quiet that is said: ten minutes. At
    /// fifteen, a gap of ten to fourteen minutes split the moment and left no row for it.
    func testTenMinutesOfQuietIsSaidAndLessIsNot() throws {
        XCTAssertEqual(YapAmbientTimeline.quietGap, 600)
        XCTAssertEqual(YapAmbientTimeline.quietGap, YapLocalVibesBuilder.sessionGap)

        /// The rows of a day with two things said, `minutes` after one another.
        func rows(apart minutes: Double) throws -> [String] {
            // One word, so the first moment ends where it starts but for that word.
            let turns = [
                turn("Maya", "Okay.", at: afternoon),
                turn("You", "Back now.", at: afternoon.addingTimeInterval(minutes * 60)),
            ]
            let day = try XCTUnwrap(YapAmbientTimeline.days(turns: turns, calendar: calendar).first)
            return day.items.map { item in
                switch item {
                case .episode: return "episode"
                case .quiet(let gap): return "quiet \(Int((gap.durationSeconds / 60).rounded()))m"
                default: return "other"
                }
            }
        }

        // Under ten minutes: one moment, and nothing said about the pause in it.
        XCTAssertEqual(try rows(apart: 4), ["episode"])
        XCTAssertEqual(try rows(apart: 9.5), ["episode"])
        // Ten to fourteen minutes: two moments, and the quiet between them. These are
        // the gaps that had no row.
        for minutes in [11.0, 12, 13, 14] {
            XCTAssertEqual(try rows(apart: minutes), ["episode", "quiet \(Int(minutes))m", "episode"], "\(minutes)")
        }
        // And on from there, as before.
        XCTAssertEqual(try rows(apart: 15), ["episode", "quiet 15m", "episode"])
        XCTAssertEqual(try rows(apart: 42), ["episode", "quiet 42m", "episode"])

        // On the threshold itself, measured the way the rail measures it: from the end
        // of one thing to the start of the next.
        func gaps(seconds: TimeInterval) -> Int {
            let older = YapAmbientTimeline.episode(of: [turn("Maya", "Okay.", at: afternoon)])
            let newer = YapAmbientTimeline.episode(of: [
                turn("You", "Back now.", at: older.end.addingTimeInterval(seconds)),
            ])
            return YapAmbientTimeline.withQuietGaps([.episode(older), .episode(newer)]).filter { item in
                if case .quiet = item { return true }
                return false
            }.count
        }
        XCTAssertEqual(gaps(seconds: 599), 0)
        XCTAssertEqual(gaps(seconds: 600), 1)
        XCTAssertEqual(gaps(seconds: 14 * 60), 1)
    }

    func testAQuestionAskedLastIsLeftOpen() {
        let episode = YapAmbientTimeline.episode(of: [
            turn("Priya", "Legal came back and the footnote is fine.", at: afternoon),
            turn("You", "Who is signing off the final video, though?", at: afternoon.addingTimeInterval(40)),
        ])
        XCTAssertEqual(episode.openLoops, ["Who is signing off the final video, though?"])
        XCTAssertTrue(episode.decisions.isEmpty)
        // One sentence is not a moment of no length.
        let single = YapAmbientTimeline.episode(of: [turn("You", "Remind me to water the plants before we go.", at: afternoon)])
        XCTAssertGreaterThan(single.durationSeconds, 0)
        XCTAssertEqual(single.preview, "")
        XCTAssertEqual(single.openLoops.count, 1)
    }

    func testMarksAndPhotosSitOnTheDayAndTheFiltersFindThem() throws {
        let start = afternoon
        let turns = [
            turn("You", "The swipe typing demo is the part I'm least sure about.", at: start),
            turn("Maya", "Then let's put it second.", at: start.addingTimeInterval(50)),
            turn("Alex", "Tacos it is, I am not standing in the cold.", at: start.addingTimeInterval(3 * 3600)),
        ]
        let inside = YapMomentBookmark(timestamp: start.addingTimeInterval(30), source: .ambient)
        let loose = YapMomentBookmark(timestamp: start.addingTimeInterval(90 * 60), source: .ambient)
        let inMeeting = YapMomentBookmark(timestamp: start.addingTimeInterval(40), source: .meeting, sessionId: UUID())
        let photo = YapVisualMoment(
            capturedAt: start.addingTimeInterval(3 * 3600 + 20), kind: .whiteboard,
            caption: "Launch plan", ocrText: "Fourteenth: newsletter"
        )
        let yesterday = turn("You", "Leaving the laptop closed tonight.", at: start.addingTimeInterval(-20 * 3600))

        let days = YapAmbientTimeline.days(
            turns: turns + [yesterday], bookmarks: [inside, loose, inMeeting], visualMoments: [photo], calendar: calendar
        )
        XCTAssertEqual(days.map(\.key), ["2026-12-14", "2026-12-13"])
        let day = days[0]
        let marked = try XCTUnwrap(day.episodes.first { !$0.bookmarks.isEmpty })
        XCTAssertEqual(marked.bookmarks, [inside])
        XCTAssertEqual(marked.speakers, ["You", "Maya"])
        // A meeting's mark is the meeting's, not the day's.
        XCTAssertFalse(day.items.contains { $0.id == "mark-" + inMeeting.id.uuidString })
        XCTAssertTrue(day.items.contains { $0.id == "mark-" + loose.id.uuidString })
        XCTAssertEqual(day.bookmarkedCount, 2)
        XCTAssertEqual(day.visualCount, 1)

        let bookmarked = YapAmbientTimeline.filtered(day.items, by: .bookmarked)
        XCTAssertEqual(bookmarked.count, 2)
        XCTAssertFalse(bookmarked.contains(where: \.isQuiet))
        let visuals = YapAmbientTimeline.filtered(day.items, by: .visuals)
        XCTAssertEqual(visuals.map(\.id), ["visual-" + photo.id.uuidString])
        XCTAssertEqual(YapAmbientTimeline.filtered(day.items, by: .all), day.items)

        // Search reads what was said and what was written on a whiteboard.
        XCTAssertEqual(YapAmbientTimeline.search(day.items, for: "TACOS").count, 1)
        XCTAssertEqual(YapAmbientTimeline.search(day.items, for: "newsletter").map(\.id), ["visual-" + photo.id.uuidString])
        XCTAssertEqual(YapAmbientTimeline.search(day.items, for: "maya").count, 1)
        XCTAssertTrue(YapAmbientTimeline.search(day.items, for: "kubernetes").isEmpty)
        XCTAssertEqual(YapAmbientTimeline.search(day.items, for: "  "), day.items)
    }

    // MARK: - Meeting Library

    func testAMeetingRecordedHereIsJoinedToItsVibesAndListedOnce() throws {
        let start = afternoon
        let id = UUID()
        let session = YapMeetingSession(
            id: id, title: "Design Review", startedAt: start, endedAt: start.addingTimeInterval(24 * 60 + 10),
            isActive: false, notes: "[03:12] Darker rim in Light."
        )
        let turns = [
            turn("Maya", "The rim disappears on the paper background.", at: start.addingTimeInterval(10), source: .meeting, session: id, tags: [.focus], mood: .focused),
            turn("You", "We decided to keep one callout shape.", at: start.addingTimeInterval(90), source: .meeting, session: id, mood: .focused),
            turn("Alex", "I need to measure popup latency on the oldest phone.", at: start.addingTimeInterval(200), source: .meeting, session: id, tags: [.actionItem], mood: .calm),
            turn("Alex", "Do we ship the number row on by default?", at: start.addingTimeInterval(300), source: .meeting, session: id, mood: .calm),
            // Something overheard afterwards belongs to no meeting.
            turn("You", "Tacos, then.", at: start.addingTimeInterval(3600)),
        ]
        let vibes = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: turns, dictations: [], sessions: [session], privacyLockEnabled: false,
            now: start.addingTimeInterval(7200), calendar: calendar
        )
        let localID = YapMeetingLibrary.localID(id)
        XCTAssertTrue(vibes.meetings.contains { $0.id == localID })

        let entries = YapMeetingLibrary.entries(sessions: [session], vibes: vibes.meetings, turns: turns)
        // Once, not once as a recording and once as a Vibes meeting.
        XCTAssertEqual(entries.filter { $0.id == localID }.count, 1)
        let entry = try XCTUnwrap(entries.first { $0.id == localID })
        XCTAssertEqual(entry.source, .iphone)
        XCTAssertEqual(entry.title, "Design Review")
        // Both halves: the recording's notes and transcript, and Vibes' moods and colors.
        XCTAssertEqual(entry.notes, "[03:12] Darker rim in Light.")
        XCTAssertEqual(entry.turns.count, 4)
        XCTAssertNotNil(entry.vibes?.palette)
        XCTAssertFalse(try XCTUnwrap(entry.vibes).moodTimeline.isEmpty)
        XCTAssertEqual(entry.uuid, id)
        XCTAssertEqual(entry.speakers, ["Maya", "You", "Alex"])
        // As long as it was recorded, not only from its first word to its last.
        XCTAssertEqual(entry.durationSeconds, 24 * 60 + 10)
        XCTAssertEqual(entry.wordCount, 7 + 7 + 10 + 9)

        XCTAssertEqual(entry.brief.decisions.map(\.text), ["We decided to keep one callout shape."])
        XCTAssertEqual(entry.brief.actions.map(\.text), ["I need to measure popup latency on the oldest phone."])
        XCTAssertEqual(entry.brief.questions.map(\.text), ["Do we ship the number row on by default?"])
        XCTAssertEqual(entry.brief.keyPoints, ["The rim disappears on the paper background."])
        XCTAssertEqual(entry.brief.actions.first?.turnID, turns[2].id)
        XCTAssertEqual(entry.brief.actions.first?.speaker, "Alex")
        XCTAssertEqual(entry.briefBadge, "1 action · 1 decision · 1 question")
        // It counts; it does not paraphrase what anybody said.
        XCTAssertEqual(entry.brief.summary, "Maya, You, Alex · 24m · 4 turns. It left 1 decision, 1 action item and 1 open question.")
        XCTAssertTrue(entry.shareableBrief.contains("Action Items\n• I need to measure popup latency on the oldest phone."))

        // The Ambient moment is in the library for Vibes to open, and not in the Meetings list.
        XCTAssertTrue(entries.contains { $0.isAmbient })
        XCTAssertEqual(YapMeetingLibrary.filtered(entries).map(\.id), [localID])
        XCTAssertEqual(YapMeetingLibrary.sessionID(fromLocalID: localID), id)
        XCTAssertNil(YapMeetingLibrary.sessionID(fromLocalID: "sample-mac-investor-update"))
    }

    func testAMeetingFromTheMacHasItsSummaryAndNoTranscript() throws {
        let mac = YapSampleLibrary.make(now: afternoon).macMeetings
        let entries = YapMeetingLibrary.entries(sessions: [], vibes: mac, turns: [])
        XCTAssertEqual(entries.count, 2)
        let entry = try XCTUnwrap(entries.first { $0.id == "sample-mac-investor-update" })
        XCTAssertEqual(entry.source, .mac)
        XCTAssertFalse(entry.hasTranscript)
        XCTAssertNil(entry.session)
        XCTAssertEqual(entry.speakerCount, 4)
        XCTAssertEqual(entry.speakerLine, "4 speakers")
        XCTAssertEqual(entry.wordCount, 3120)
        XCTAssertTrue(try XCTUnwrap(entry.brief.summary).hasPrefix("A full run of the quarterly update."))
        // The highlights are sorted into what they are, by the tag the Mac wrote on them.
        XCTAssertEqual(entry.brief.decisions.map(\.text), [
            "Open with the customer story, then the numbers.", "Cut the roadmap to one page.",
        ])
        XCTAssertEqual(entry.brief.decisions.map(\.speaker), [nil, "Maya"])
        XCTAssertEqual(entry.brief.actions.map(\.speaker), ["You", "Priya"])
        XCTAssertEqual(entry.brief.actions.first?.text, "Rebuild the retention slide around the 90-day number.")
        XCTAssertEqual(entry.brief.questions.map(\.text), ["Do we share the hiring plan or hold it for the next update?"])
        XCTAssertEqual(entry.brief.keyPoints, ["The growth chart read clearly from the back of the room."])
        XCTAssertNil(entry.brief.actions.first?.turnID)

        // The page says so, in these words.
        let detail = try source("Yap/Views/MeetingDetailView.swift")
        XCTAssertTrue(detail.contains("Full transcript lives on your Mac — showing synced summary, highlights & mood timeline."))
    }

    func testTheLibraryIsFilteredSearchedAndGroupedByDay() throws {
        let now = afternoon
        let sample = YapSampleLibrary.make(now: now)
        let entries = YapMeetingLibrary.entries(sessions: sample.sessions, vibes: sample.macMeetings, turns: sample.turns, now: now)
        let meetings = YapMeetingLibrary.filtered(entries)
        // Four recorded here (the stand-up among them) and two from the Mac.
        XCTAssertEqual(meetings.count, 6)
        XCTAssertEqual(YapMeetingLibrary.filtered(entries, filter: .recordedHere).count, 4)
        XCTAssertEqual(Set(YapMeetingLibrary.filtered(entries, filter: .fromMac).map(\.source)), [.mac])
        XCTAssertTrue(YapMeetingLibrary.filtered(entries, filter: .hasActions).allSatisfy { !$0.brief.actions.isEmpty })

        // Title, summary, highlights, speakers and what was said in a transcript.
        XCTAssertEqual(YapMeetingLibrary.filtered(entries, query: "design review").map(\.title), ["Design Review · Keyboard Deck"])
        XCTAssertEqual(YapMeetingLibrary.filtered(entries, query: "quarterly update").map(\.id), ["sample-mac-investor-update"])
        XCTAssertEqual(YapMeetingLibrary.filtered(entries, query: "shared snippets").map(\.id), ["sample-mac-customer-call"])
        XCTAssertEqual(YapMeetingLibrary.filtered(entries, query: "popup latency").map(\.title), ["Design Review · Keyboard Deck"])
        // A speaker of one, and a name in the highlights of another.
        XCTAssertEqual(
            Set(YapMeetingLibrary.filtered(entries, query: "priya").map(\.title)),
            ["Weekly Sync · Launch Plan", "Investor Update Rehearsal"]
        )
        XCTAssertTrue(YapMeetingLibrary.filtered(entries, query: "kubernetes").isEmpty)
        XCTAssertEqual(YapMeetingLibrary.filtered(entries, filter: .fromMac, query: "design review"), [])

        // What matched is shown under the row, unless it was the title.
        let review = try XCTUnwrap(entries.first { $0.title.hasPrefix("Design Review") })
        XCTAssertNil(YapMeetingLibrary.snippet(review, for: "design"))
        XCTAssertTrue(try XCTUnwrap(YapMeetingLibrary.snippet(review, for: "popup latency")).hasPrefix("Alex: "))
        XCTAssertNil(YapMeetingLibrary.snippet(review, for: ""))

        let days = YapMeetingLibrary.days(meetings, now: now, calendar: calendar)
        XCTAssertEqual(days.map(\.label), ["Today", "Yesterday", "Sat, Dec 12", "Fri, Dec 11"])
        XCTAssertEqual(days.reduce(0) { $0 + $1.entries.count }, meetings.count)
        for day in days {
            XCTAssertEqual(day.entries.map(\.startedAt), day.entries.map(\.startedAt).sorted(by: >))
        }
    }

    func testPrivacyLockLeavesNothingThatWasSaidInTheLibrary() throws {
        let now = afternoon
        let sample = YapSampleLibrary.make(now: now)
        let vibes = YapLocalVibesBuilder.snapshot(
            mac: nil, turns: sample.turns, dictations: [], sessions: sample.sessions, privacyLockEnabled: true,
            now: now, calendar: calendar
        )
        let entries = YapMeetingLibrary.entries(
            sessions: sample.sessions, vibes: vibes.meetings + sample.macMeetings, turns: sample.turns,
            annotations: YapMeetingAnnotations(notes: ["sample-mac-customer-call": "Call them back"]),
            privacyLockEnabled: true, now: now
        )
        XCTAssertFalse(entries.isEmpty)
        for entry in entries {
            XCTAssertTrue(entry.turns.isEmpty, entry.title)
            XCTAssertTrue(entry.brief.isEmpty, entry.title)
            XCTAssertEqual(entry.notes, "", entry.title)
            XCTAssertEqual(entry.transcriptText, "", entry.title)
        }
        // An Ambient moment is sealed altogether, as Vibes seals it.
        XCTAssertTrue(entries.filter(\.isAmbient).allSatisfy(\.isLocked))
        // A locked moment is found by nothing that was said in it.
        XCTAssertTrue(entries.filter(\.isLocked).allSatisfy { !YapMeetingLibrary.matches($0, "tacos") })
        // A meeting keeps its title, its length and how it felt.
        let review = try XCTUnwrap(entries.first { $0.title.hasPrefix("Design Review") })
        XCTAssertFalse(review.isLocked)
        XCTAssertGreaterThan(review.durationSeconds, 0)
        XCTAssertNotNil(review.vibes?.dominantMood)

        // The page does not save an empty editor over notes it was not allowed to read.
        let detail = code(try source("Yap/Views/MeetingDetailView.swift"))
        let load = block(in: detail, from: "private func loadNotes(_ entry: YapMeetingLibraryEntry) {")
        XCTAssertTrue(load.contains("guard !isPrivacyLocked else { return }"))
        let save = block(in: detail, from: "private func saveNotes(_ id: String) {")
        XCTAssertTrue(save.contains("guard notesLoaded, !isPrivacyLocked else { return }"))
    }

    // MARK: - Review: The Live Workspace's Notes

    func testPrivacyLockSealsTheNotesOfTheMeetingBeingRecorded() throws {
        // Opened with the lock off: the meeting's notes are in the editor.
        var draft = YapLiveMeetingNotesDraft(stored: "Ask Priya about the press kit.", isLocked: false)
        XCTAssertFalse(draft.isSealed)
        XCTAssertEqual(draft.text, "Ask Priya about the press kit.")
        draft.text += "\nBudget is 40k."
        XCTAssertEqual(draft.textToSave, "Ask Priya about the press kit.\nBudget is 40k.")

        // The lock comes on: what was typed is handed back to be saved, and none of it
        // is left in the editor.
        XCTAssertEqual(draft.seal(), "Ask Priya about the press kit.\nBudget is 40k.")
        XCTAssertTrue(draft.isSealed)
        XCTAssertEqual(draft.text, "")
        // Nothing to save: an empty editor is not what the notes are.
        XCTAssertNil(draft.textToSave)
        // Sealed twice hands back nothing the second time.
        XCTAssertNil(draft.seal())
        // Nothing is written into it, by typing or by a timestamp from the action bar.
        draft.text = "typed under the lock"
        XCTAssertEqual(draft.text, "")
        draft.adopt(stored: "Ask Priya about the press kit.\nBudget is 40k.\n[12:34] ", isEditing: false)
        XCTAssertEqual(draft.text, "")
        XCTAssertNil(draft.textToSave)

        // The lock goes off: the notes are read from the meeting again, the timestamp
        // that was added meanwhile with them.
        draft.unseal(stored: "Ask Priya about the press kit.\nBudget is 40k.\n[12:34] ")
        XCTAssertFalse(draft.isSealed)
        XCTAssertEqual(draft.text, "Ask Priya about the press kit.\nBudget is 40k.\n[12:34] ")
        XCTAssertEqual(draft.textToSave, draft.text)

        // Opened with the lock already on: the notes are never read into the editor.
        let locked = YapLiveMeetingNotesDraft(stored: "Salary numbers.", isLocked: true)
        XCTAssertTrue(locked.isSealed)
        XCTAssertEqual(locked.text, "")
        XCTAssertNil(locked.textToSave)

        // Unlocked, a change from outside never lands on what is being typed.
        var typing = YapLiveMeetingNotesDraft(stored: "One")
        typing.text = "One two"
        typing.adopt(stored: "One", isEditing: true)
        XCTAssertEqual(typing.text, "One two")
        typing.adopt(stored: "One\n[00:42] ", isEditing: false)
        XCTAssertEqual(typing.text, "One\n[00:42] ")

        // The page: under the lock the Notes half is the same placeholder as the
        // transcript, and the editor is not in the view at all.
        let live = code(try source("Yap/Views/LiveMeetingView.swift"))
        XCTAssertTrue(live.contains("@State private var notesDraft = YapLiveMeetingNotesDraft()"))
        let notes = block(in: live, from: "private var notes: some View {")
        XCTAssertTrue(notes.contains("if isPrivacyLocked || notesDraft.isSealed {\n            lockedPlaceholder("))
        XCTAssertTrue(notes.contains("identifier: \"live_meeting_notes_locked\""))
        XCTAssertTrue(notes.contains("} else {\n            notesEditor"))
        XCTAssertFalse(notes.contains("TextEditor"))
        XCTAssertEqual(live.components(separatedBy: "TextEditor(").count - 1, 1)
        XCTAssertTrue(block(in: live, from: "private var notesEditor: some View {").contains("TextEditor(text: $notesDraft.text)"))
        let transcript = block(in: live, from: "private func transcript(_ turns: [YapTranscriptTurn], start: Date) -> some View {")
        XCTAssertTrue(transcript.contains("if isPrivacyLocked {\n            lockedPlaceholder("))
        XCTAssertTrue(live.contains("Text(\"Hidden by Privacy Lock\")"))

        // The lock is watched. Coming on: save, then empty the editor, in that order.
        XCTAssertTrue(live.contains(".onChange(of: isPrivacyLocked) { _, _ in\n            syncPrivacyLock()"))
        let sync = block(in: live, from: "private func syncPrivacyLock() {")
        let flush = try XCTUnwrap(sync.range(of: "flushNotes()"))
        let seal = try XCTUnwrap(sync.range(of: "notesDraft.seal()"))
        XCTAssertLessThan(flush.lowerBound, seal.lowerBound)
        // Going off: read again, for the meeting this page is for and no other.
        XCTAssertTrue(sync.contains(
            "} else if notesDraft.isSealed, let meeting = model.activeMeeting, meeting.id == meetingID {\n            notesDraft.unseal(stored: meeting.notes)"
        ))
        // Looked at again when the page comes back on screen.
        XCTAssertTrue(block(in: live, from: ".onAppear {").contains("syncPrivacyLock()"))
        // A timestamp from the action bar does not open the editor under the lock.
        XCTAssertTrue(live.contains("guard !isPrivacyLocked, !notesDraft.isSealed, let stamped else { return }"))
        // Saving goes through the one place that refuses a sealed editor.
        let save = block(in: live, from: "private func flushNotes() {")
        XCTAssertTrue(save.contains("guard let meetingID, let text = notesDraft.textToSave else { return }"))
        XCTAssertFalse(live.contains("model.setMeetingNotes("))
    }

    func testNotesTypedRightBeforeStoppingAMeetingAreNotLost() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let id = UUID()
        let other = UUID()
        let recording = YapMeetingSession(id: id, title: "Weekly Sync", startedAt: afternoon, notes: "Agenda")
        var active: YapMeetingSession? = recording
        var meetings = [
            recording,
            YapMeetingSession(id: other, title: "Earlier", startedAt: afternoon.addingTimeInterval(-3600), isActive: false, notes: "Kept"),
        ]
        store.saveMeetings(meetings)

        // While it is recorded: on the meeting being recorded and in the list.
        XCTAssertTrue(YapMeetingNotesSave.apply("Agenda\nShip Friday", toSessionID: id, active: &active, meetings: &meetings))
        XCTAssertEqual(active?.notes, "Agenda\nShip Friday")
        XCTAssertEqual(meetings[0].notes, "Agenda\nShip Friday")
        // The same notes again change nothing, so nothing is written.
        XCTAssertFalse(YapMeetingNotesSave.apply("Agenda\nShip Friday", toSessionID: id, active: &active, meetings: &meetings))

        // Stop: the recording ends at once, as `stopMeetingRecording` ends it. The last
        // line was typed within the editor's half second and is not saved yet.
        var stopped = try XCTUnwrap(active)
        stopped.isActive = false
        stopped.endedAt = afternoon.addingTimeInterval(1800)
        meetings[0] = stopped
        active = nil
        store.saveMeetings(meetings)
        XCTAssertEqual(store.loadMeetings().first?.notes, "Agenda\nShip Friday")

        // The editor saves by the meeting's id, and the meeting is found in the list.
        let last = "Agenda\nShip Friday\nOwner: Maya"
        XCTAssertTrue(YapMeetingNotesSave.apply(last, toSessionID: id, active: &active, meetings: &meetings))
        XCTAssertNil(active)
        store.saveMeetings(meetings)
        let saved = try XCTUnwrap(reopened(store).loadMeetings().first { $0.id == id })
        XCTAssertEqual(saved.notes, last)
        XCTAssertFalse(saved.isActive)
        XCTAssertEqual(saved.endedAt, afternoon.addingTimeInterval(1800))
        // Nobody else's notes are touched, a later recording's included.
        XCTAssertEqual(reopened(store).loadMeetings().first { $0.id == other }?.notes, "Kept")
        var next: YapMeetingSession? = YapMeetingSession(title: "Next", startedAt: afternoon.addingTimeInterval(2000))
        XCTAssertFalse(YapMeetingNotesSave.apply(last, toSessionID: id, active: &next, meetings: &meetings))
        XCTAssertEqual(next?.notes, "")
        // A meeting that was deleted is not brought back by its notes.
        meetings.removeAll { $0.id == id }
        XCTAssertFalse(YapMeetingNotesSave.apply("Too late", toSessionID: id, active: &active, meetings: &meetings))
        XCTAssertEqual(meetings.map(\.id), [other])

        // The model saves by session id, to the list and the store, whether or not the
        // meeting is still the one being recorded.
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        let saveNotes = block(in: model, from: "func saveMeetingNotes(_ notes: String, forSessionID id: UUID) {")
        XCTAssertTrue(saveNotes.contains("YapMeetingNotesSave.apply(notes, toSessionID: id, active: &active, meetings: &all)"))
        XCTAssertTrue(saveNotes.contains("store.saveMeetings(all)"))
        XCTAssertFalse(saveNotes.contains("guard activeMeeting"))

        // The page keeps the id of the meeting it was opened for, and saves to that.
        let live = code(try source("Yap/Views/LiveMeetingView.swift"))
        XCTAssertTrue(live.contains("@State private var meetingID: UUID?"))
        XCTAssertTrue(block(in: live, from: ".onAppear {").contains("meetingID = meeting.id"))
        let flush = block(in: live, from: "private func flushNotes() {")
        XCTAssertTrue(flush.contains("saveNotesTask?.cancel()"))
        XCTAssertTrue(flush.contains("model.saveMeetingNotes(text, forSessionID: meetingID)"))

        // Stop: the notes before the meeting is stopped.
        let stop = block(in: live, from: "YapHaptics.medium()")
        let flushed = try XCTUnwrap(stop.range(of: "flushNotes()"))
        let toggled = try XCTUnwrap(stop.range(of: "model.toggleMeetingRecording()"))
        XCTAssertLessThan(flushed.lowerBound, toggled.lowerBound)
        XCTAssertEqual(live.components(separatedBy: "model.toggleMeetingRecording()").count - 1, 1)
        // Stopped from somewhere else (the Live Activity), and when the page goes away:
        // saved all the same, with no condition on the meeting still being recorded.
        let stoppedElsewhere = block(in: live, from: ".onChange(of: model.activeMeeting?.id) { _, active in")
        XCTAssertTrue(stoppedElsewhere.contains("flushNotes()\n            path = [.meeting(YapMeetingLibrary.localID(meetingID))]"))
        let gone = block(in: live, from: ".onDisappear {")
        XCTAssertTrue(gone.contains("flushNotes()"))
        XCTAssertFalse(gone.contains("activeMeeting"))
        // The editor's own delayed save goes the same way.
        XCTAssertTrue(block(in: live, from: ".onChange(of: notesDraft.text) { _, _ in").contains("flushNotes()"))

        // A saved meeting's page saves what was typed before the lock takes it away.
        let detail = code(try source("Yap/Views/MeetingDetailView.swift"))
        let locking = block(in: detail, from: ".onChange(of: isPrivacyLocked) { _, locked in")
        let kept = try XCTUnwrap(locking.range(of: "model.setMeetingNotes(id: entry.id, notesDraft)"))
        let emptied = try XCTUnwrap(locking.range(of: "notesDraft = \"\""))
        XCTAssertLessThan(kept.lowerBound, emptied.lowerBound)
    }

    func testTurnsFromTheMacAreNotAMeetingOfThisIPhone() {
        let id = UUID()
        let turns = [
            turn("Maya", "Heard on the Mac.", at: afternoon, source: .meeting, session: id, origin: .mac),
            turn("You", "Heard on the Mac too.", at: afternoon.addingTimeInterval(30), source: .meeting, session: id, origin: .mac),
        ]
        let session = YapMeetingSession(id: id, title: "From elsewhere", startedAt: afternoon, endedAt: afternoon.addingTimeInterval(60), isActive: false)
        let entry = YapMeetingLibrary.entries(sessions: [session], vibes: [], turns: turns).first
        XCTAssertEqual(entry?.turns.count, 0)
        XCTAssertEqual(entry?.hasTranscript, false)
    }

    func testAMarkPointsAtTheTurnThatWasBeingSaid() {
        let turns = [
            turn("Maya", "First.", at: afternoon),
            turn("You", "Second.", at: afternoon.addingTimeInterval(60)),
            turn("Alex", "Third.", at: afternoon.addingTimeInterval(120)),
        ]
        func pointed(_ offset: TimeInterval) -> String? {
            YapMeetingLibrary.turn(for: YapMomentBookmark(timestamp: afternoon.addingTimeInterval(offset)), in: turns)?.text
        }
        XCTAssertEqual(pointed(75), "Second.")
        XCTAssertEqual(pointed(120), "Third.")
        XCTAssertEqual(pointed(900), "Third.")
        // Marked before anything was said: the first thing that was.
        XCTAssertEqual(pointed(-5), "First.")
        XCTAssertNil(YapMeetingLibrary.turn(for: YapMomentBookmark(timestamp: afternoon), in: []))
    }

    // MARK: - Kept After A Relaunch

    func testATitleNotesAndATickedActionSurviveARelaunch() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let id = UUID()
        store.saveMeetings([YapMeetingSession(id: id, title: "Meeting · 2:00 PM", startedAt: afternoon, endedAt: afternoon.addingTimeInterval(600), isActive: false)])
        let localID = YapMeetingLibrary.localID(id)
        let macID = "sample-mac-customer-call"

        // A meeting recorded here is renamed itself, and keeps its own notes.
        store.renameMeeting(id: localID, to: "  Design Review  ")
        store.setMeetingNotes(id: localID, "Darker rim in Light.")
        // One from the Mac gets a title and notes here; the Mac's stay the Mac's.
        store.renameMeeting(id: macID, to: "Northwind")
        store.setMeetingNotes(id: macID, "Call them back")
        let key = YapMeetingLibrary.actionKey(meetingID: localID, text: "Measure popup latency.")
        store.setActionCompleted(key, true)
        store.setActionCompleted("other#1", true)
        store.setActionCompleted("other#1", false)

        let again = reopened(store)
        XCTAssertEqual(again.loadMeetings().first?.title, "Design Review")
        XCTAssertEqual(again.loadMeetings().first?.notes, "Darker rim in Light.")
        let annotations = again.loadMeetingAnnotations()
        XCTAssertEqual(annotations.titles, [macID: "Northwind"])
        XCTAssertEqual(annotations.notes, [macID: "Call them back"])
        XCTAssertEqual(again.completedActionKeys(), [key])
        // Nothing of a meeting recorded here is kept in a second place.
        XCTAssertNil(annotations.titles[localID])
        XCTAssertNil(annotations.notes[localID])

        // The library shows the title given here.
        let mac = YapSampleLibrary.make(now: afternoon).macMeetings
        let entries = YapMeetingLibrary.entries(sessions: again.loadMeetings(), vibes: mac, turns: [], annotations: annotations)
        XCTAssertEqual(entries.first { $0.id == macID }?.title, "Northwind")
        XCTAssertEqual(entries.first { $0.id == macID }?.notes, "Call them back")
        XCTAssertEqual(entries.first { $0.id == localID }?.title, "Design Review")

        // An empty title is not a title: the recording keeps its own, the Mac's comes back.
        again.renameMeeting(id: localID, to: "   ")
        again.renameMeeting(id: macID, to: "")
        again.setMeetingNotes(id: macID, "  \n")
        XCTAssertEqual(again.loadMeetings().first?.title, "Design Review")
        XCTAssertEqual(again.loadMeetingAnnotations().titles, [:])
        XCTAssertEqual(again.loadMeetingAnnotations().notes, [:])
    }

    func testAnActionIsRememberedByItsMeetingAndItsWords() {
        let a = YapMeetingLibrary.actionKey(meetingID: "iphone-a", text: "Send the Q4 deck by Friday.")
        XCTAssertEqual(a, YapMeetingLibrary.actionKey(meetingID: "iphone-a", text: "send the q4 deck — by friday"))
        XCTAssertNotEqual(a, YapMeetingLibrary.actionKey(meetingID: "iphone-b", text: "Send the Q4 deck by Friday."))
        XCTAssertNotEqual(a, YapMeetingLibrary.actionKey(meetingID: "iphone-a", text: "Send the Q3 deck by Friday."))
        XCTAssertTrue(a.hasPrefix("iphone-a#"))

        var annotations = YapMeetingAnnotations()
        annotations.setCompleted(a, true)
        annotations.setCompleted(a, true)
        XCTAssertEqual(annotations.completedActions, [a])
        annotations.setCompleted(a, false)
        XCTAssertTrue(annotations.completedActionKeys.isEmpty)
        // The list cannot grow without end: the oldest ticks go first.
        for index in 0..<(YapMeetingAnnotations.completedActionLimit + 5) {
            annotations.setCompleted("m#\(index)", true)
        }
        XCTAssertEqual(annotations.completedActions.count, YapMeetingAnnotations.completedActionLimit)
        XCTAssertEqual(annotations.completedActions.first, "m#5")

        // A file from a build that knew less still opens.
        let old = try? JSONDecoder().decode(YapMeetingAnnotations.self, from: Data("{\"completedActions\":[\"x#1\"]}".utf8))
        XCTAssertEqual(old?.completedActions, ["x#1"])
        XCTAssertEqual(old?.titles, [:])
    }

    func testDeletingAMeetingsTurnsKeepsThemFromComingBack() {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let id = UUID()
        let kept = turn("You", "Overheard.", at: afternoon)
        let gone = [
            turn("Maya", "In the meeting.", at: afternoon.addingTimeInterval(60), source: .meeting, session: id),
            turn("You", "Also in it.", at: afternoon.addingTimeInterval(90), source: .meeting, session: id),
        ]
        store.saveTurns([kept] + gone)
        store.deleteTurns(ids: gone.map(\.id))
        XCTAssertEqual(store.loadTurns().map(\.id), [kept.id])
        // Remembered, so a later sync with the Mac does not bring them back.
        let state = store.loadSyncState()
        XCTAssertTrue(gone.allSatisfy { (state.deletedTurnIds ?? []).contains($0.id) })
        store.deleteTurns(ids: [])
        XCTAssertEqual(store.loadTurns().count, 1)
    }

    // MARK: - The Sample

    func testTheSampleShowsEveryKindOfRow() throws {
        let now = afternoon
        let sample = YapSampleLibrary.make(now: now)
        // Three with everybody named, and a stand-up whose speakers were told apart by
        // their voices and are still "Speaker 2" and "Speaker 3".
        XCTAssertEqual(sample.sessions.count, 4)
        XCTAssertEqual(sample.macMeetings.count, 2)
        XCTAssertLessThanOrEqual(sample.turns.count, 500)
        XCTAssertTrue(sample.turns.allSatisfy { $0.timestamp <= now })
        XCTAssertEqual(sample.turns.map(\.timestamp), sample.turns.map(\.timestamp).sorted())
        for session in sample.sessions {
            XCTAssertFalse(session.isActive)
            XCTAssertNotNil(session.endedAt)
            XCTAssertFalse(sample.turns.filter { $0.sessionId == session.id }.isEmpty, session.title)
            XCTAssertFalse(sample.bookmarks.filter { $0.sessionId == session.id }.isEmpty, session.title)
        }

        let days = YapAmbientTimeline.days(
            turns: sample.turns, bookmarks: sample.bookmarks, sessions: sample.sessions, calendar: calendar
        )
        XCTAssertEqual(days.count, 3)
        let today = try XCTUnwrap(days.first)
        XCTAssertEqual(today.momentCount, 4)
        XCTAssertTrue(today.items.contains(where: \.isQuiet))
        XCTAssertTrue(today.items.contains { item in
            if case .meeting = item { return true }
            return false
        })
        XCTAssertGreaterThanOrEqual(today.bookmarkedCount, 2)
        XCTAssertTrue(today.episodes.contains { !$0.openLoops.isEmpty })
        XCTAssertTrue(today.episodes.contains { !$0.decisions.isEmpty })
        XCTAssertGreaterThanOrEqual(today.people.count, 4)

        let entries = YapMeetingLibrary.entries(sessions: sample.sessions, vibes: sample.macMeetings, turns: sample.turns, now: now)
        for entry in YapMeetingLibrary.filtered(entries, filter: .recordedHere) {
            XCTAssertFalse(entry.brief.decisions.isEmpty, entry.title)
            XCTAssertFalse(entry.brief.actions.isEmpty, entry.title)
            XCTAssertTrue(entry.speakers.contains("You"), entry.title)
        }

        // Loaded from a Debug build's menu, and from nowhere else.
        let model = try source("Yap/Services/YapDictationBridge.swift")
        let seeding = try XCTUnwrap(model.range(of: "func seedSampleConversation() {"))
        let before = model[..<seeding.lowerBound]
        let opened = try XCTUnwrap(before.range(of: "#if DEBUG", options: .backwards))
        XCTAssertNil(before[opened.upperBound...].range(of: "#endif"))
        XCTAssertTrue(model.contains("let sample = YapSampleLibrary.make(now: Date())"))
        for file in ["Yap/Views/AmbientTabView.swift", "Yap/Views/MeetingsTabView.swift"] {
            let view = try source(file)
            for call in view.ranges(of: "model.seedSampleConversation()") {
                let above = view[..<call.lowerBound]
                let debug = try XCTUnwrap(above.range(of: "#if DEBUG", options: .backwards), file)
                XCTAssertNil(above[debug.upperBound...].range(of: "#endif"), file)
            }
        }
    }
}
