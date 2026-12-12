import Combine
import SwiftUI
import XCTest

@testable import yap_helper

final class WindowStateSweepTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-window-state-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func doc(_ id: String, ambient: Bool = false) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(id: id, title: "Conversation \(id)", createdAt: "2026-12-11T07:33:00Z",
                                  endedAt: "2026-12-11T07:40:00Z", isAmbient: ambient)
    }

    private func loop(_ id: String, date: Date, offset: Double = 0) -> AmbientOpenLoop {
        AmbientOpenLoop(id: id, text: "Send the schedule", sessionId: id, sessionTitle: "Schedule",
                        timestampSeconds: offset, createdAt: ISO8601DateFormatter().string(from: date), completed: false)
    }

    func testLoopHeadersCompareSpokenDayAndRetainUndismissedWork() throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        let previous = try XCTUnwrap(calendar.date(byAdding: .day, value: -3, to: today))
        let old = try XCTUnwrap(calendar.date(byAdding: .year, value: -1, to: today))
        let meeting = loop("a", date: yesterday, offset: 13 * 3600 + 180)
        let crossing = loop("b", date: today.addingTimeInterval(-30), offset: 90)
        let groups = AmbientOpenLoopStore.grouped(loops: [meeting, crossing, loop("c", date: previous)])
        XCTAssertEqual(groups.map(\.sessionId), ["b", "a", "c"])
        XCTAssertEqual(groups[0].timeLabel, AmbientFormat.time.string(from: today.addingTimeInterval(60)))
        XCTAssertEqual(groups[1].timeLabel, "Yesterday, " + AmbientFormat.time.string(from: try XCTUnwrap(meeting.spokenAt)))
        XCTAssertTrue(groups[2].timeLabel.contains(AmbientFormat.monthDay.string(from: previous))
                      || groups[2].timeLabel.contains(String(calendar.component(.year, from: previous))))
        XCTAssertTrue(loop("d", date: old).spokenTimeLabel.contains(String(calendar.component(.year, from: old))))
        XCTAssertTrue(meeting.isVisibleOnStrip)
        XCTAssertEqual(AmbientOpenLoop.dateTimeLabel(yesterday, now: yesterday), AmbientFormat.time.string(from: yesterday))
        XCTAssertTrue(AmbientOpenLoop.dateTimeLabel(yesterday, now: today).hasPrefix("Yesterday"))
    }

    @MainActor
    func testDeletedMeetingDropsOnlyItsOwnOpenAndDoneLoopsOnDiskAndHome() {
        let url = root.appendingPathComponent("loops.json")
        let store = AppStore(config: Config(), state: DaemonState())
        var done = loop("a", date: Date())
        done.completed = true
        done.completionSource = .manual
        AmbientOpenLoopStore.save([done, loop("b", date: Date())], to: url)
        store.openLoops = AmbientOpenLoopStore.load(from: url)
        store.removeMeetingLoops(id: "a", from: url)
        XCTAssertEqual(store.openLoops.map(\.sessionId), ["b"])
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url), store.openLoops)
    }

    @MainActor
    func testLibraryRefreshSurvivesDetailChangeAndSameCountRename() throws {
        let store = AppStore(config: Config(), state: DaemonState())
        let dir = root.appendingPathComponent("one")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var record = doc("one")
        for title in ["First", "Renamed"] {
            record.title = title
            try MeetingStore.saveTranscript(record, in: dir)
            let revision = store.meetingsRevision
            let changed = expectation(description: title)
            let token = store.$meetingsRevision.dropFirst().sink { _ in changed.fulfill() }
            store.reloadMeetings(root: root)
            store.selectMeeting(id: nil)
            wait(for: [changed], timeout: 3)
            token.cancel()
            XCTAssertEqual(store.meetingSessions.map(\.title), [title])
            XCTAssertEqual(store.meetingsRevision, revision + 1)
        }
    }

    @MainActor
    func testSwitchClearsPreviousTranscriptAndCloseInvalidatesQueuedDetails() {
        let store = AppStore(config: Config(), state: DaemonState())
        store.setPreviewMeeting(doc: doc("a"), notes: "old")
        store.selectedMeetingRoomVoiceIDs = [
            VoiceprintSyncCard(id: "a", name: "A", role: nil, colorHex: nil, centroid: [1], modelVersion: "1", updatedAt: "")
        ]
        store.selectMeeting(id: UUID().uuidString)
        XCTAssertTrue(store.loadingMeetingDetail)
        XCTAssertNil(store.selectedMeetingDocument)
        XCTAssertTrue(store.selectedMeetingRoomVoiceIDs.isEmpty)
        XCTAssertTrue(store.selectedMeetingNotes.isEmpty)
        store.meetingDetailCoverId = "a"
        store.meetingDetailGeneratingCoverId = "a"
        store.companionRailTab = .agent
        store.hasUnseenAgentPanelsUpdate = true
        var cancellations = 0
        store.onCancelQuickVoiceCheck = { cancellations += 1 }
        store.nearbyAmbientVoiceCheckTarget = .init(peerIds: ["a"], primaryDisplayName: "A", scope: .session)
        store.nearbyAmbientQuickVoiceCheckState = .processing
        store.releaseWindowTransientCaches()
        XCTAssertNil(store.nearbyAmbientVoiceCheckTarget)
        XCTAssertEqual(cancellations, 1)
        XCTAssertEqual(store.nearbyAmbientQuickVoiceCheckState, .choose)
        XCTAssertNil(store.meetingDetailCoverId)
        XCTAssertNil(store.meetingDetailGeneratingCoverId)
        XCTAssertEqual(store.companionRailTab, .notes)
        XCTAssertFalse(store.hasUnseenAgentPanelsUpdate)
        XCTAssertFalse(store.loadingMeetingDetail)
    }

    @MainActor
    func testClearingHistoryInvalidatesVibesAndEmptyReportLosesCover() throws {
        let store = AppStore(config: Config(), state: DaemonState())
        let url = root.appendingPathComponent("history.jsonl")
        let entry = HistoryEntry(at: "2026-12-11T07:33:00Z", text: "a", raw: nil, audioSeconds: 1,
                                 transcribeMs: 42, delivery: "copied")
        try JSONEncoder().encode(entry).write(to: url)
        store.setHistory([entry])
        let revision = store.historyRevision
        store.clearHistory(at: url)
        XCTAssertEqual(store.historyRevision, revision + 1)
        XCTAssertTrue(store.historyDays.isEmpty)
        XCTAssertTrue(store.historyEntries.isEmpty)
        XCTAssertFalse(VibeInsightsView.showsCover(enabled: true, samples: 0, speakerID: nil))
        XCTAssertFalse(VibeInsightsView.showsCover(enabled: true, samples: 8, speakerID: "other"))
        XCTAssertTrue(VibeInsightsView.showsCover(enabled: true, samples: 8, speakerID: nil))
    }

    @MainActor
    func testSettingsDeepLinkClearsOnlyAnObstructingSearch() {
        let store = AppStore(config: Config(), state: DaemonState())
        var search = "microphone"
        XCTAssertNil(store.prepareSettingsNavigation(search: &search))
        XCTAssertEqual(search, "microphone")
        store.focusSettingsAnchor = "imggen"
        XCTAssertEqual(store.prepareSettingsNavigation(search: &search), "imggen")
        XCTAssertEqual(store.selectedSettingsCategory, .models)
        XCTAssertEqual(search, "")
        search = "record"
        store.revealUpdates()
        XCTAssertEqual(store.prepareSettingsNavigation(search: &search), "updates")
        XCTAssertEqual(store.selectedSettingsCategory, .general)
        XCTAssertEqual(search, "")
    }

    @MainActor
    func testRecordComposerFitsNarrowestSplitRailInEveryLanguage() {
        for language in MeetingLanguageMode.allCases {
            var config = Config()
            config.meetingLanguage = language
            let store = AppStore(config: config, state: DaemonState())
            for width: CGFloat in [248, 288] {
                let controller = NSHostingController(rootView: HomeRecordComposerCard(store: store, railWidth: width))
                let size = controller.sizeThatFits(in: CGSize(width: width, height: 100))
                XCTAssertLessThanOrEqual(size.width, width, "\(language) composer overflows Home")
            }
        }
    }

    @MainActor
    func testHomeAmbientStatusRespectsActualListeningPhase() {
        var snap = AmbientRecordingController.Snapshot(isEnabled: true, phase: .idleListening)
        XCTAssertEqual(HomeCompactAmbientBar.subtitle(snap, count: 0), "Listening")
        XCTAssertEqual(HomeCompactAmbientBar.subtitle(snap, count: 2), "2 moments")
        for phase in [AmbientRecordingController.Phase.pausedForManualMeeting, .pausedClamshell] {
            snap.phase = phase
            XCTAssertEqual(HomeCompactAmbientBar.subtitle(snap, count: 0), "Paused")
            XCTAssertEqual(HomeCompactAmbientBar.subtitle(snap, count: 2), "Paused")
        }
        snap.phase = .sleeping
        XCTAssertEqual(HomeCompactAmbientBar.subtitle(snap, count: 0), "Sleeping")
        snap.phase = .finalizing(remainingSlices: 3)
        XCTAssertEqual(HomeCompactAmbientBar.subtitle(snap, count: 0), "3 left")
    }

    @MainActor
    func testAmbientSearchLoadsExpandedResultBeyondFirstForty() {
        let records = (0..<45).map { MeetingStore.summaryRecord(for: doc(String($0), ambient: true), directoryPath: root.path) }
        let matches = AmbientTimelineStore.moments(from: records)
        let selected = AmbientTimelineView.searchDocuments(matches, expandedID: "44")
        XCTAssertEqual(selected.count, 41)
        XCTAssertEqual(selected.last?.id, "44")
        XCTAssertEqual(AmbientTimelineView.searchDocuments(matches, expandedID: "2").count, 40)
    }

    func testLateUnlockDoesNotCrossTabsOrANewPromptForSameMoment() {
        let first = AmbientUnlockRequest(sessionID: "a")
        let second = AmbientUnlockRequest(sessionID: "a")
        XCTAssertFalse(first.accepts(first.id, tab: .home))
        XCTAssertFalse(second.accepts(first.id, tab: .ambient))
        XCTAssertTrue(second.accepts(second.id, tab: .ambient))
    }

    @MainActor
    func testAmbientJumpWaitsForLibraryAndClearsDayCoverInReader() {
        let store = AppStore(config: Config(), state: DaemonState())
        store.showOnboarding = false
        store.setPreviewAmbient(sessions: [], cues: [], loops: [], snapshot: .init(), timeline: .init())
        store.openAmbientMoment(id: "a", at: 12, focused: true)
        let host = NSHostingView(rootView: MainWindowView(store: store))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(store.pendingAmbientJump?.sessionId, "a")
        store.ambientCoverBackdrop = WindowCoverBackdrop(imagePath: nil, palette: nil, height: 200, opacity: 0.5)
        let document = doc("a", ambient: true)
        let rec = MeetingStore.summaryRecord(for: document, directoryPath: root.path)
        store.setPreviewAmbient(sessions: [rec], cues: [], loops: [], snapshot: .init(),
                                timeline: .init(docs: ["a": document]))
        store.meetingsRevision += 1
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertNil(store.pendingAmbientJump)
        XCTAssertNil(store.ambientCoverBackdrop)
    }
}
