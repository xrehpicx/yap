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

    @MainActor
    func testPageOpenLatencyBreakdown() throws {
        struct Measurement {
            var mutateMs: Double
            var layoutMs: Double
            var displayMs: Double
            var nextTurnMs: Double
            var settleMs: Double
            var firstFrameMs: Double { mutateMs + layoutMs + displayMs }
        }

        func ms(_ d: Duration) -> Double {
            Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
        }

        func makeStore(withCovers: Bool, coverURL: URL?) -> (AppStore, MeetingTranscriptDocument, MeetingTranscriptDocument) {
            var config = Config()
            config.meetingAlbumArtEnabled = withCovers
            config.vibeAlbumArtEnabled = withCovers
            config.ambientAlbumArtEnabled = withCovers
            var state = DaemonState()
            state.phase = "ready"
            state.modelReady = true
            state.accessibility = true
            state.microphone = "granted"
            let store = AppStore(config: config, state: state)
            store.fnKeyFree = true
            store.showOnboarding = false
            store.skipDiskAgentSkillRefresh = true
            store.skipDiskMeetingReload = true

            let cal = Calendar.current
            let now = Date()
            let iso = ISO8601DateFormatter()
            let nowStr = iso.string(from: now)

            // 1,000-turn primary meeting & ambient episode (2 chapters)
            let turns: [MeetingSegment] = (0..<1000).map { i in
                let start = Double(i * 3 + (i >= 500 ? 300 : 0))
                return MeetingSegment(
                    id: String(i),
                    speakerId: i % 3 == 0 ? "YOU" : "SPK_\(i % 3)",
                    start: start,
                    end: start + 2.2,
                    text: "one two three four five six seven eight"
                )
            }
            let speakers = [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true, totalSpeakingSeconds: 1100),
                MeetingSpeaker(id: "SPK_1", displayName: "Alex", isYou: false, totalSpeakingSeconds: 950),
                MeetingSpeaker(id: "SPK_2", displayName: "Sam", isYou: false, totalSpeakingSeconds: 950),
            ]
            let longMeeting = MeetingTranscriptDocument(
                id: "bench-long-meeting",
                title: "Quarterly Architecture Review",
                createdAt: nowStr,
                endedAt: iso.string(from: now.addingTimeInterval(3300)),
                status: .completed,
                speakers: speakers,
                segments: turns,
                metrics: MeetingQualityMetadata(durationSeconds: 3300, wordCount: 8000)
            )
            var longEpisode = longMeeting
            longEpisode.id = "bench-long-episode"
            longEpisode.title = "Ambient — Long Episode"
            longEpisode.isAmbient = true

            // Realistic Home library: 30 formal meetings + 16 ambient moments across 3 days
            var allSessions: [MeetingSessionRecord] = [
                MeetingStore.summaryRecord(for: longEpisode, directoryPath: ""),
                MeetingStore.summaryRecord(for: longMeeting, directoryPath: ""),
            ]
            var ambientDocs: [String: MeetingTranscriptDocument] = [longEpisode.id: longEpisode]
            for i in 0..<29 {
                let d = now.addingTimeInterval(-Double((i + 1) * 7200))
                let doc = MeetingTranscriptDocument(
                    id: "bench-mtg-\(i)",
                    title: "Project Sync #\(i + 1)",
                    createdAt: iso.string(from: d),
                    endedAt: iso.string(from: d.addingTimeInterval(1800)),
                    status: .completed,
                    speakers: speakers,
                    segments: Array(turns.prefix(12)),
                    metrics: MeetingQualityMetadata(durationSeconds: 1800, wordCount: 96)
                )
                allSessions.append(MeetingStore.summaryRecord(for: doc, directoryPath: ""))
            }
            for i in 0..<15 {
                let d = now.addingTimeInterval(-Double((i + 1) * 1800))
                let ep = MeetingTranscriptDocument(
                    id: "bench-amb-\(i)",
                    title: "Hallway chat #\(i + 1)",
                    createdAt: iso.string(from: d),
                    endedAt: iso.string(from: d.addingTimeInterval(240)),
                    status: .completed,
                    speakers: speakers,
                    segments: Array(turns.prefix(20)),
                    metrics: MeetingQualityMetadata(durationSeconds: 240, wordCount: 160),
                    isAmbient: true
                )
                allSessions.append(MeetingStore.summaryRecord(for: ep, directoryPath: ""))
                if cal.isDateInToday(d) {
                    ambientDocs[ep.id] = ep
                }
            }

            let cues = (0..<6).map { i in
                AmbientTimelineCue(
                    id: "cue-\(i)",
                    kind: "door_knock",
                    symbol: "bell",
                    title: "Door knock",
                    detail: "Hallway",
                    at: now.addingTimeInterval(-Double((i + 1) * 1200)),
                    sessionId: nil,
                    confidence: 0.9
                )
            }
            let loops = (0..<4).map { i in
                AmbientOpenLoop(
                    id: "loop-\(i)",
                    text: "Follow up on item \(i + 1) before Friday",
                    withSpeaker: "Alex",
                    sessionId: longEpisode.id,
                    sessionTitle: "Long Episode",
                    timestampSeconds: Double(60 + i * 30),
                    createdAt: nowStr,
                    completed: false
                )
            }

            var preview = AmbientTimelinePreview(docs: ambientDocs)
            if withCovers, let coverURL {
                preview.coverImageURL = coverURL
                store.previewHomeCoverURL = coverURL
                store.previewMeetingCoverURL = coverURL
                store.previewVibesCoverURL = coverURL
            }
            store.setPreviewAmbient(sessions: allSessions, cues: cues, loops: loops, snapshot: .init(), timeline: preview)

            // 200 history entries spread across 5 days
            let history: [HistoryEntry] = (0..<200).map { i in
                let d = now.addingTimeInterval(-Double(i) * 1800)
                return HistoryEntry(
                    at: iso.string(from: d),
                    text: "Dictation \(i): shipping instant macOS tab switching without burning idle CPU.",
                    raw: nil,
                    audioSeconds: 2.5,
                    transcribeMs: 42 + Double(i % 25),
                    delivery: "typed",
                    emotion: i % 4 == 0 ? "happy" : (i % 4 == 1 ? "neutral" : "calm")
                )
            }
            store.setHistory(history, now: now)
            store.previewVibesReport = VibeAnalytics.buildReport(history: history, meetings: [longMeeting])
            store.previewAudioState = (3300, 120, [], [])

            if withCovers, let coverURL, let asset = CoverAsset.load(coverURL) {
                _ = BlurredCoverBackdropCache.blurredBackdrop(forFileAt: coverURL, style: .progressiveHome, isDark: true)
                _ = BlurredCoverBackdropCache.blurredBackdrop(forFileAt: coverURL, style: .progressiveCrown, isDark: true)
                _ = BlurredCoverBackdropCache.blurredBackdrop(forFileAt: coverURL, style: .uniform, isDark: true)
                store.homeCoverImage = asset.image
                store.homeCoverBackdrop = WindowCoverBackdrop(
                    imagePath: coverURL.path, palette: asset.palette, height: 224,
                    opacity: 0.56, revision: 1, maskOpaqueStop: 0.44, scrimStyle: .horizon, blurStyle: .progressiveHome
                )
            }
            return (store, longMeeting, longEpisode)
        }

        let coverDir = try directory()
        let coverURL = coverDir.appendingPathComponent("bench-cover.png")
        let png = try XCTUnwrap(CoverImageQA.renderFallbackGradientPNG(paletteNames: ["cobalt", "amber"], width: 768, height: 384))
        try png.write(to: coverURL)

        let (store, doc, episode) = makeStore(withCovers: true, coverURL: coverURL)
        let frame = NSRect(x: -10000, y: -10000, width: 840, height: 560)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)

        let tCreate = ContinuousClock.now
        let host = NSHostingView(rootView: MainWindowView(store: store))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: frame.size)
        window.contentView = host
        let constructMs = ms(tCreate.duration(to: .now))

        let tInitLayout = ContinuousClock.now
        host.layoutSubtreeIfNeeded()
        let initLayoutMs = ms(tInitLayout.duration(to: .now))

        let tInitDisplay = ContinuousClock.now
        window.displayIfNeeded()
        CATransaction.flush()
        let initDisplayMs = ms(tInitDisplay.duration(to: .now))
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()

        print(String(format: "BENCH Initial Home: construct=%.2fms layout=%.2fms display=%.2fms total=%.2fms",
                     constructMs, initLayoutMs, initDisplayMs, constructMs + initLayoutMs + initDisplayMs))

        func measure(_ label: String, settleWindow: TimeInterval = 0.10, _ change: () -> Void) -> Measurement {
            let t0 = ContinuousClock.now
            change()
            let t1 = ContinuousClock.now
            host.layoutSubtreeIfNeeded()
            let t2 = ContinuousClock.now
            window.displayIfNeeded()
            CATransaction.flush()
            let t3 = ContinuousClock.now

            var nextTurn = Duration.zero
            var turnFired = false
            let turnStart = ContinuousClock.now
            DispatchQueue.main.async {
                nextTurn = turnStart.duration(to: .now)
                turnFired = true
            }
            let turnDeadline = Date().addingTimeInterval(0.05)
            while !turnFired && Date() < turnDeadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
            }

            if settleWindow > 0 {
                RunLoop.main.run(until: Date().addingTimeInterval(settleWindow))
            }
            let tSettle = ContinuousClock.now
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            let settleMs = ms(tSettle.duration(to: .now))

            let m = Measurement(
                mutateMs: ms(t0.duration(to: t1)),
                layoutMs: ms(t1.duration(to: t2)),
                displayMs: ms(t2.duration(to: t3)),
                nextTurnMs: ms(nextTurn),
                settleMs: settleMs
            )
            print(String(format: "BENCH %-24s firstFrame=%6.2fms (mutate=%5.2f layout=%6.2f display=%5.2f) nextTurn=%5.2fms settle=%6.2fms",
                         (label as NSString).utf8String!,
                         m.firstFrameMs, m.mutateMs, m.layoutMs, m.displayMs, m.nextTurnMs, m.settleMs))
            return m
        }

        // Cold visits
        _ = measure("Cold History") { store.selectedTab = .history }
        _ = measure("Cold Settings") { store.selectedTab = .settings }
        _ = measure("Settings -> Models") { store.selectedSettingsCategory = .models }
        _ = measure("Settings -> Meetings") { store.selectedSettingsCategory = .meetings }
        _ = measure("Settings -> Shortcuts") { store.selectedSettingsCategory = .shortcuts }
        _ = measure("Cold Vibes") { store.selectedTab = .vibes }
        _ = measure("Cold Ambient") { store.selectedTab = .ambient }
        _ = measure("Cold Conversation") {
            store.pendingAmbientJump = AmbientJumpTarget(sessionId: episode.id, timestampSeconds: nil, openFocusedView: true)
        }
        _ = measure("Home (from Ambient)") { store.selectedTab = .home }
        _ = measure("Open Meeting (1k)") {
            store.setPreviewMeeting(doc: doc, notes: "- Launch checklist\n- [02:00] Key decision", moments: [
                MeetingMoment(id: "m1", timestampSeconds: 120, windowStart: 115, windowEnd: 125, userNote: "Key decision", sourceQuote: nil, speakerNames: ["You"])
            ])
        }
        _ = measure("Back to Library") { store.selectMeeting(id: nil) }

        // Warm tab switches (5 passes, report median & max)
        let warmTabs: [AppStore.Tab] = [.history, .settings, .vibes, .ambient, .home]
        var samples: [AppStore.Tab: [Measurement]] = [:]
        for pass in 0..<5 {
            for tab in warmTabs {
                let m = measure("Warm[\(pass)] \(tab.rawValue)", settleWindow: 0.02) {
                    store.selectedTab = tab
                }
                samples[tab, default: []].append(m)
            }
        }

        for tab in warmTabs {
            let list = samples[tab] ?? []
            let firstFrames = list.map(\.firstFrameMs).sorted()
            let layouts = list.map(\.layoutMs).sorted()
            let displays = list.map(\.displayMs).sorted()
            let settles = list.map(\.settleMs).sorted()
            let mid = firstFrames.count / 2
            print(String(format: "SUMMARY Warm %-10s medianFirst=%6.2fms (layout=%5.2f display=%5.2f) maxFirst=%6.2fms medianSettle=%5.2fms",
                         (tab.rawValue as NSString).utf8String!,
                         firstFrames[mid], layouts[mid], displays[mid], firstFrames.last ?? 0, settles[mid]))
        }

        if ProcessInfo.processInfo.environment["YAP_PROFILE_LOOP"] == "1" {
            for _ in 0..<60 {
                for tab in warmTabs {
                    store.selectedTab = tab
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    CATransaction.flush()
                }
            }
        }

        window.contentView = nil
    }

    @MainActor
    func testNavigationAndBackdropModelsDoNotTriggerAppStoreObjectWillChange() {
        let store = AppStore(config: Config(), state: DaemonState())
        var rootInvalidations = 0
        var tabInvalidations = 0
        var settingsNavInvalidations = 0
        var backdropInvalidations = 0
        var ambientNavInvalidations = 0

        let c1 = store.objectWillChange.sink { rootInvalidations += 1 }
        let c2 = store.tabSelection.objectWillChange.sink { tabInvalidations += 1 }
        let c3 = store.settingsNavigation.objectWillChange.sink { settingsNavInvalidations += 1 }
        let c4 = store.coverBackdrops.objectWillChange.sink { backdropInvalidations += 1 }
        let c5 = store.ambientNavigation.objectWillChange.sink { ambientNavInvalidations += 1 }
        defer { _ = (c1, c2, c3, c4, c5) }

        store.selectedTab = .history
        store.selectedTab = .settings
        store.selectedTab = .settings // idempotent no-op
        XCTAssertEqual(tabInvalidations, 2)

        store.selectedSettingsCategory = .models
        store.selectedSettingsCategory = .models // idempotent no-op
        store.focusUpdatesPending = true
        store.focusSettingsAnchor = "shortcuts"
        XCTAssertEqual(settingsNavInvalidations, 3)

        let backdrop = WindowCoverBackdrop(
            imagePath: "/tmp/synthetic-cover.png",
            palette: nil,
            height: 224,
            opacity: 0.5,
            revision: 1,
            maskOpaqueStop: 0.44,
            scrimStyle: .horizon,
            blurStyle: .progressiveHome
        )
        store.homeCoverBackdrop = backdrop
        store.ambientCoverBackdrop = backdrop
        store.vibesCoverBackdrop = backdrop
        store.meetingDetailCoverBackdrop = backdrop
        store.meetingDetailCoverId = "m-1"
        store.meetingDetailGeneratingCoverId = "m-1"
        XCTAssertEqual(backdropInvalidations, 6)

        store.pendingAmbientJump = AmbientJumpTarget(sessionId: "a-1", timestampSeconds: 12, openFocusedView: true)
        XCTAssertEqual(ambientNavInvalidations, 1)

        XCTAssertEqual(rootInvalidations, 0, "Navigation and cover backdrop mutations must stay off AppStore.objectWillChange")
    }

    @MainActor
    func testMeetingAudioPlayerStopIsNoOpWhenIdle() {
        let player = MeetingAudioPlayer()
        var invalidations = 0
        let cancellable = player.objectWillChange.sink { invalidations += 1 }
        defer { _ = cancellable }

        player.stop()
        player.reset()
        XCTAssertEqual(invalidations, 0, "Stopping or resetting an already-idle audio player must not invalidate observing views")
    }

    func testPageLoadingISO8601CacheParsesAndMatchesFormatter() {
        let formatter = ISO8601DateFormatter()
        let raw = "2026-12-12T09:15:30Z"
        let expected = formatter.date(from: raw)
        XCTAssertNotNil(expected)
        XCTAssertEqual(PageLoading.parseISO8601Date(raw), expected)
        XCTAssertEqual(PageLoading.parseISO8601Date(raw), expected)
        XCTAssertNil(PageLoading.parseISO8601Date(""))
        XCTAssertNil(PageLoading.parseISO8601Date("not-a-date"))
    }
}
