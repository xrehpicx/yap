import AppKit
import SwiftUI
import XCTest

@testable import yap_helper

final class PageLoadingTests: XCTestCase {
    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    @MainActor
    func testWorkerDoesNotInheritMainActorAndForwardsCancellation() async {
        let started = expectation(description: "worker started")
        let task = Task {
            await PageLoading.run {
                XCTAssertFalse(Thread.isMainThread)
                started.fulfill()
                let deadline = Date().addingTimeInterval(5)
                while !Task.isCancelled && Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
                return Task.isCancelled
            }
        }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
    }

    func testCoverMemoryReadsNeverTouchDiskAndValidateOnWorker() async throws {
        let url = try directory().appendingPathComponent("cover.png")
        let png = try XCTUnwrap(CoverImageQA.renderFallbackGradientPNG(paletteNames: ["blue", "orange"], width: 128, height: 128))
        try png.write(to: url)
        XCTAssertNil(CoverAsset.memory(url))
        XCTAssertNil(CoverColorPalette.memoryPalette(at: url))
        let cold = await PageLoading.run { CoverAsset.load(url) }
        let asset = try XCTUnwrap(cold)
        let stamp = try XCTUnwrap(LocalImageGenerator.imageStamp(at: url))
        XCTAssertNotNil(asset.palette)
        XCTAssertNil(BlurredCoverBackdropCache.cached(stamp, style: .progressiveHome, isDark: true))
        let rendered = await PageLoading.run {
            BlurredCoverBackdropCache.blurredBackdrop(forFileAt: url, style: .progressiveHome, isDark: true) != nil
        }
        XCTAssertTrue(rendered)
        try FileManager.default.removeItem(at: url)
        // The render path must still hit without stat(), decoding, sidecar reads or a CI pass.
        XCTAssertTrue(CoverAsset.memory(url)?.image === asset.image)
        XCTAssertEqual(CoverColorPalette.memoryPalette(at: url), asset.palette)
        XCTAssertNotNil(BlurredCoverBackdropCache.cached(stamp, style: .progressiveHome, isDark: true))
        XCTAssertNil(BlurredCoverBackdropCache.cached(stamp, style: .progressiveHome, isDark: false))
        let deleted = await PageLoading.run { CoverAsset.load(url) }
        XCTAssertNil(deleted)
        XCTAssertNil(CoverAsset.memory(url))
        XCTAssertNil(CoverColorPalette.memoryPalette(at: url))
    }

    func testVibeCacheSkipsUnchangedReadsAndDropsEncryptedAndDeletedDocuments() throws {
        let dir = try directory()
        let url = dir.appendingPathComponent("transcript.json")
        let cache = VibeTranscriptCache()
        var doc = MeetingTranscriptDocument(id: "test", title: "first", createdAt: "2026-12-10T10:00:00Z")
        var reads = 0
        func lookup(_ encrypted: Bool = false) -> String? {
            cache.document(in: dir, encrypted: encrypted) { folder in
                reads += 1
                return MeetingStore.loadTranscript(in: folder)
            }?.title
        }
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)
        XCTAssertEqual(lookup(), "first")
        XCTAssertEqual(lookup(), "first")
        XCTAssertEqual(reads, 1)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        doc.title = "other"
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(attrs[.modificationDate])], ofItemAtPath: url.path)
        XCTAssertEqual(lookup(), "other")
        XCTAssertEqual(reads, 2)
        XCTAssertNil(lookup(true))
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(lookup(), "other")
        XCTAssertEqual(reads, 3)
        try FileManager.default.removeItem(at: url)
        XCTAssertNil(lookup())
    }

    func testHistorySnapshotLoadsTailAndComputesWordCounts() async throws {
        let url = try directory().appendingPathComponent("history.jsonl")
        let now = Date()
        let entry = HistoryEntry(at: ISO8601DateFormatter().string(from: now), text: "two words",
                                 raw: nil, audioSeconds: 1, transcribeMs: 42, delivery: "typed")
        let line = try JSONEncoder().encode(entry) + Data([10])
        try (line + line + line).write(to: url)
        let snapshot = await PageLoading.run { HistorySnapshot(History.entries(limit: 2, from: url), now: now) }
        XCTAssertEqual(snapshot.days.count, 1)
        XCTAssertEqual(snapshot.days.first?.items.map(\.wordCount), [2, 2])
        XCTAssertEqual(snapshot.stats.words, 4)
        XCTAssertEqual(snapshot.stats.averageMs, 42)
    }

    @MainActor
    func testLongEpisodePreparesIndexedChapterPagesOffMain() async throws {
        let segments: [MeetingSegment] = (0..<1000).map { i in
            let start = Double(i * 3 + (i >= 500 ? 300 : 0))
            return MeetingSegment(id: String(i), speakerId: "YOU", start: start, end: start + 2,
                                  text: "one two three four five six seven eight")
        }
        let doc = MeetingTranscriptDocument(id: "long", title: "Long episode", createdAt: "2026-12-10T10:00:00Z",
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)], segments: segments, isAmbient: true)
        let record = MeetingStore.summaryRecord(for: doc, directoryPath: "")
        let moment = try XCTUnwrap(AmbientTimelineStore.moments(from: [record]).first)
        let start = ContinuousClock.now
        let result = await PageLoading.run {
            AmbientConversationView.makeDerived(doc: doc, key: "test", moment: moment, cues: [], allCues: [], quotes: [], revision: 1)
        }
        let cold = start.duration(to: .now)
        XCTAssertEqual(result.pages[0]?.rows.count, 500)
        XCTAssertEqual(result.pages[1]?.rows.count, 500)
        XCTAssertEqual(result.pages[-1]?.rows.count, 1002)
        XCTAssertEqual(result.index.activeSegmentID(at: 1801), "500")
        let warm = ContinuousClock.now
        var rows = 0
        for index in 0..<1000 { rows += result.pages[index % 2]?.rows.count ?? 0 }
        let elapsed = warm.duration(to: .now)
        print("8,000 words, chapter preparation on worker \(cold), 1,000 main-thread page lookups \(elapsed)")
        XCTAssertEqual(rows, 500_000)
        XCTAssertLessThan(elapsed, .milliseconds(16))
    }

    func testHomeLibraryGroupsOnceAndExcludesActiveAndAmbientMeetings() async {
        let now = ISO8601DateFormatter().string(from: Date())
        let library = await PageLoading.run {
            let records = (0..<1000).map { i in
                let doc = MeetingTranscriptDocument(id: String(i), title: "Test", createdAt: now, isAmbient: i == 1)
                return MeetingStore.summaryRecord(for: doc, directoryPath: "")
            }
            return HomeLibrarySnapshot(records, excluding: "0")
        }
        XCTAssertEqual(library.todayCount, 1)
        XCTAssertEqual(library.sessions.count, 998)
        XCTAssertEqual(library.groups.count, 1)
        XCTAssertEqual(library.groups.first?.sessions.map(\.id), library.sessions.map(\.id))
        XCTAssertEqual(library.stamps.count, 998)
        XCTAssertNil(library.stamps["0"])
        XCTAssertNil(library.stamps["1"])
    }

    @MainActor
    func testDecryptedAudioIsPreparedOffMainAndCannotReviveResetPlayer() async {
        let player = MeetingAudioPlayer()
        player.applyPreviewState(sessionId: "previous", duration: 10, currentTime: 0, micBins: [], sysBins: [])
        let read = expectation(description: "decrypt")
        player.loadDecrypted(sessionId: "private", audioData: {
            XCTAssertFalse(Thread.isMainThread)
            read.fulfill()
            return nil
        }, waveform: nil, fallbackDuration: 20)
        XCTAssertTrue(player.isLoading)
        XCTAssertFalse(player.isAvailable)
        player.reset()
        await fulfillment(of: [read], timeout: 5)
        XCTAssertNil(player.sessionId)
        XCTAssertFalse(player.isAvailable)
        XCTAssertFalse(player.isLoading)
    }

    /// Exercise the real isolated AppKit hosts. Record layout separately from worker completion.
    /// Wall time varies with the OS, compiler and load, so only gate the deterministic lookup above.
    @MainActor
    func testWindowNavigationLayoutProfile() {
        var config = Config()
        config.meetingAlbumArtEnabled = false
        config.vibeAlbumArtEnabled = false
        config.ambientAlbumArtEnabled = false
        var state = DaemonState()
        state.phase = "ready"
        state.modelReady = true
        state.accessibility = true
        state.microphone = "granted"
        let store = AppStore(config: config, state: state)
        store.fnKeyFree = true
        store.showOnboarding = false
        store.skipDiskAgentSkillRefresh = true
        let now = ISO8601DateFormatter().string(from: Date())
        let turns = (0..<1000).map { i in
            MeetingSegment(id: String(i), speakerId: "YOU", start: Double(i * 3), end: Double(i * 3 + 2),
                           text: "one two three four five six seven eight")
        }
        let doc = MeetingTranscriptDocument(id: "preview-long", title: "Long meeting", createdAt: now,
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)], segments: turns)
        var episode = doc
        episode.id = "preview-episode"
        episode.isAmbient = true
        let sessions = [episode, doc].map { MeetingStore.summaryRecord(for: $0, directoryPath: "") }
        store.setPreviewAmbient(sessions: sessions, cues: [], loops: [], snapshot: .init(),
                                timeline: AmbientTimelinePreview(docs: [episode.id: episode]))
        store.setHistory((0..<200).map { i in
            HistoryEntry(at: now, text: "Dictation \(i)", raw: nil,
                         audioSeconds: 2, transcribeMs: 42, delivery: "typed")
        })
        store.previewVibesReport = VibeAnalytics.buildReport(history: store.historyEntries, meetings: [doc])
        store.previewAudioState = (3300, 0, [], [])
        let frame = NSRect(x: 0, y: 0, width: 840, height: 560)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: MainWindowView(store: store))
        host.sizingOptions = []
        host.frame = frame
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        func profile(_ name: String, _ change: () -> Void) {
            let start = ContinuousClock.now
            change()
            host.layoutSubtreeIfNeeded()
            let elapsed = start.duration(to: .now)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            host.layoutSubtreeIfNeeded()
            print("Page layout (offscreen, synchronous) \(name) \(elapsed)")
            XCTAssertEqual(host.bounds.size, frame.size)
        }
        for tab in [AppStore.Tab.history, .settings, .vibes, .ambient] {
            profile(tab.rawValue) { store.selectedTab = tab }
        }
        profile("Conversation") {
            store.pendingAmbientJump = AmbientJumpTarget(sessionId: episode.id, timestampSeconds: nil, openFocusedView: true)
        }
        XCTAssertNil(store.pendingAmbientJump)
        profile("Home") { store.selectedTab = .home }
        profile("Meeting") { store.setPreviewMeeting(doc: doc, notes: "") }
        XCTAssertEqual(store.selectedMeetingDocument?.segments.count, 1000)
        profile("Back to library") { store.selectMeeting(id: nil) }
        XCTAssertNil(store.selectedMeetingDocument)
        for tab in [AppStore.Tab.history, .settings, .vibes, .ambient, .home] {
            profile("Warm " + tab.rawValue) { store.selectedTab = tab }
        }
        window.contentView = nil
    }
}
