import AppKit
import Combine
import SwiftUI
import XCTest

@testable import yap_helper

/// Holds the window to what makes it feel instant: state that changes by itself redraws only the
/// views that show it, pictures are decoded small, off the main thread and into bounded memory,
/// and nothing runs once it is hidden. Counts rather than wall-clock times wherever possible.
final class UIPerformanceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-ui-perf-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// CPU time of this thread, so a busy Mac does not fail a test.
    private func cpuSeconds(_ work: () -> Void) -> Double {
        func now() -> Double {
            var t = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
            return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
        }
        let start = now()
        work()
        return now() - start
    }

    @MainActor private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func picture(width: Int, height: Int, red: CGFloat = 0.5) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: red, green: 0.3, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func png(width: Int, height: Int, red: CGFloat = 0.5) throws -> Data {
        try XCTUnwrap(NSBitmapImageRep(cgImage: picture(width: width, height: height, red: red))
            .representation(using: .png, properties: [:]))
    }

    private func photo(_ id: String, session: String?) -> AmbientSyncedPhoto {
        AmbientSyncedPhoto(
            id: id, momentId: "", capturedAt: Date(timeIntervalSince1970: 1_760_000_000), receivedAt: Date(),
            kind: .ambientPhoto, dateKey: "2025-10-09", caption: nil, ocrText: nil, attachedTo: "", sessionId: session,
            imageURL: root.appendingPathComponent("\(id).png"), bytes: 1, meetingId: nil)
    }

    private func sessions(_ count: Int, ambient: Bool = true) -> [MeetingSessionRecord] {
        let iso = ISO8601DateFormatter()
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        return (0..<count).map { i in
            MeetingSessionRecord(
                id: "s\(i)", title: "Planning \(i)", createdAt: iso.string(from: start.addingTimeInterval(-Double(i) * 1200)),
                endedAt: iso.string(from: start.addingTimeInterval(-Double(i) * 1200 + 300)), status: .completed,
                captureMode: .singleMic, languageMode: .auto, durationSeconds: 300, speakerCount: 2, wordCount: 90,
                asrEngine: "", diarizerEngine: "", previewText: "Send the draft", directoryPath: "/nonexistent/s\(i)",
                speakerNames: ["You", "Sam"], isAmbient: ambient)
        }
    }

    // MARK: Invalidation

    @MainActor
    func testLiveUpdatesNeverInvalidateTheStoreEveryTabObserves() {
        let store = AppStore(config: Config(), state: DaemonState())
        pump(0.3)
        var storeChanges = 0, clock = 0, transcript = 0, notes = 0, ambient = 0, voice = 0, window = 0
        var tokens: [AnyCancellable] = []
        tokens.append(store.objectWillChange.sink { storeChanges += 1 })
        tokens.append(store.live.meetingClock.objectWillChange.sink { clock += 1 })
        tokens.append(store.live.transcript.objectWillChange.sink { transcript += 1 })
        tokens.append(store.live.notes.objectWillChange.sink { notes += 1 })
        tokens.append(store.live.ambient.objectWillChange.sink { ambient += 1 })
        tokens.append(store.live.voiceCheck.objectWillChange.sink { voice += 1 })
        tokens.append(store.live.window.objectWillChange.sink { window += 1 })
        for second in 1...60 {
            for _ in 0..<2 { store.meetingElapsedSeconds = Double(second) }
            store.meetingLiveSegments.append(MeetingSegment(speakerId: "YOU", start: 0, end: 1, text: "a"))
            store.activeMeetingNotes += "a"
            for _ in 0..<2 { store.ambientSnapshot.phase = second % 2 == 0 ? .idleListening : .capturingEpisode(sessionId: "x") }
            store.nearbyAmbientQuickVoiceCheckState = .recording(startedAt: .distantPast, duration: 5, level: Double(second))
            store.isMainWindowVisibleOnScreen.toggle()
            store.isMainWindowKey.toggle()
            store.modelCacheStamp += 1
        }
        XCTAssertEqual(storeChanges, 0, "a clock tick, a word or a glance away must not redraw every tab")
        XCTAssertEqual([clock, transcript, notes, ambient, voice, window], Array(repeating: 60, count: 6),
                       "each change reaches its own observers once, and setting the same value reaches nobody")
        withExtendedLifetime(tokens) {}
    }

    @MainActor
    func testTypingInSavedNotesInvalidatesTheStoreOnlyWhenNotesAppearOrGo() {
        let store = AppStore(config: Config(), state: DaemonState())
        pump(0.3)
        var changes = 0
        let token = store.objectWillChange.sink { changes += 1 }
        for character in "Send the draft by Friday" { store.selectedMeetingNotes.append(character) }
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(store.selectedMeetingHasNotesOrMoments)
        store.selectedMeetingNotes = "  \n"
        XCTAssertFalse(store.selectedMeetingHasNotesOrMoments, "blank notes are no notes, as before")
        XCTAssertEqual(changes, 2)
        withExtendedLifetime(token) {}
    }

    @MainActor
    func testReloadingAnUnchangedLibraryPublishesNothing() throws {
        let store = AppStore(config: Config(), state: DaemonState())
        for id in ["one", "two"] {
            let dir = root.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try MeetingStore.saveTranscript(
                MeetingTranscriptDocument(id: id, title: id, createdAt: "2026-12-11T07:33:00Z", endedAt: "2026-12-11T07:40:00Z"), in: dir)
        }
        store.reloadMeetings(root: root)
        let deadline = Date().addingTimeInterval(10)
        while store.homeLibrary.sessions.count < 2, Date() < deadline { pump(0.02) }
        XCTAssertEqual(store.homeLibrary.sessions.count, 2)
        pump(0.4)
        var changes = 0
        let token = store.objectWillChange.sink { changes += 1 }
        store.reloadMeetings(root: root)
        pump(0.8)
        XCTAssertEqual(changes, 0, "coming back to the window finds the same library and redraws nothing")
        withExtendedLifetime(token) {}
    }

    func testWindowCopyOfTheDaemonStateIgnoresWhatOnlyTheFileNeeds() {
        var state = DaemonState()
        state.modelReady = true
        let before = state.shownInWindow
        state.meetingElapsedSeconds = 12
        state.ambientPhase = "Capturing"
        state.ambientRoute = "Built-in mic"
        XCTAssertEqual(state.shownInWindow, before)
        state.modelReady = false
        XCTAssertNotEqual(state.shownInWindow, before)
    }

    /// Thirty seconds of playback at 30 Hz crossing three turns.
    @MainActor
    func testPlaybackRedrawsTheTranscriptPerTurnNotPerTick() {
        let clock = MeetingAudioPlayer.PlayheadClock()
        var draws = 0
        var shown: [Int] = []
        let view = ValueLeaf(playhead: clock, select: { Int($0 / 10) }) { turn -> Text in
            draws += 1
            shown.append(turn)
            return Text("\(turn)")
        }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        pump(0.1)
        draws = 0
        for tick in 1..<900 {
            clock.currentTime = Double(tick) / 30
            if tick % 30 == 0 { pump(0.005) }
        }
        pump(0.1)
        XCTAssertEqual(shown.last, 2, "the last turn is the one on screen")
        XCTAssertGreaterThanOrEqual(draws, 2)
        XCTAssertLessThanOrEqual(draws, 6, "900 ticks, two turn changes")
        window.contentView = nil
    }

    func testListHoverTracksOneRowAndIgnoresALateExit() {
        let hover = ListHover()
        hover.set("a", true)
        hover.set("b", true)
        hover.set("a", false)
        XCTAssertEqual(hover.hoveredID, "b", "the row left behind reports its exit after the next row's entry")
        hover.set("b", false)
        XCTAssertNil(hover.hoveredID)
    }

    // MARK: Timeline derivation

    func testTimelineGroupingAndSearchStayFastOverYearsOfMoments() throws {
        let calendar = Calendar.current
        let moments = AmbientTimelineStore.moments(from: sessions(6000), loops: [])
        let day = calendar.startOfDay(for: try XCTUnwrap(moments.first).start)
        let cues = (0..<2000).map { i in
            AmbientTimelineCue(id: "c\(i)", kind: "roomSound", symbol: "bell", title: "Bell", detail: "",
                               at: moments[i * 3].start.addingTimeInterval(20), sessionId: nil, confidence: 0.8)
        }
        var items: [AmbientTimelineItem] = []
        let grouping = cpuSeconds { items = AmbientTimelineStore.dayItems(for: day, moments: moments, cues: cues, calendar: calendar) }
        XCTAssertFalse(items.isEmpty)
        XCTAssertEqual(items.map(\.sortKey), items.map(\.sortKey).sorted(by: >))
        XCTAssertLessThan(grouping, 1.5)

        var found: [AmbientTimelineView.DayGroup] = []
        let search = cpuSeconds { found = AmbientTimelineView.search("planning 59", moments: moments, cues: cues, calendar: calendar) }
        XCTAssertEqual(found.flatMap(\.items).count, 219, "every title with both words: the numbers below 6000 that contain 59")
        XCTAssertEqual(found.map(\.day), found.map(\.day).sorted(by: >))
        XCTAssertLessThan(search, 3)
        print("UI-PERF timeline: grouping \(Int(grouping * 1000)) ms, search \(Int(search * 1000)) ms CPU over 6000 moments (off the main thread)")
    }

    // MARK: Pictures

    func testImageCacheKeepsTheMostRecentlyUsedWithinBothLimits() async throws {
        let image = try picture(width: 16, height: 16)
        let bytes = image.bytesPerRow * image.height
        let cache = BoundedImageCache(countLimit: 3, costLimit: bytes * 10)
        for key in ["a", "b", "c"] { _ = await cache.image(key) { image } }
        XCTAssertNotNil(cache.cached("a"))
        _ = await cache.image("d") { image }
        XCTAssertNil(cache.cached("b"), "the one not used for longest goes")
        XCTAssertNotNil(cache.cached("a"))
        XCTAssertEqual(cache.count, 3)

        let tight = BoundedImageCache(countLimit: 100, costLimit: bytes * 2)
        for key in ["a", "b", "c", "d"] { _ = await tight.image(key) { image } }
        XCTAssertEqual(tight.count, 2)
        XCTAssertLessThanOrEqual(tight.totalCost, bytes * 2)
    }

    func testMemoryPressureEmptiesImageCaches() async throws {
        let image = try picture(width: 8, height: 8)
        let cache = BoundedImageCache(countLimit: 8, costLimit: 1 << 20)
        for i in 0..<8 { _ = await cache.image("\(i)") { image } }
        ImageMemoryPressure.shared.relieve(critical: false)
        XCTAssertEqual(cache.count, 2)
        XCTAssertNotNil(cache.cached("7"))
        ImageMemoryPressure.shared.relieve(critical: true)
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.totalCost, 0)
    }

    func testManyRowsAskingForOnePictureDecodeItOnce() async throws {
        let image = try picture(width: 8, height: 8)
        let cache = BoundedImageCache(countLimit: 8, costLimit: 1 << 20)
        let gate = DispatchSemaphore(value: 0), started = expectation(description: "decoding")
        let decodes = Counter()
        let decode: @Sendable () -> CGImage? = {
            if decodes.increment() == 1 { started.fulfill() }
            gate.wait()
            return image
        }
        let first = Task { await cache.image("k", decode: decode) != nil }
        await fulfillment(of: [started], timeout: 10)
        let rest = (0..<8).map { _ in Task { await cache.image("k", decode: decode) != nil } }
        try await Task.sleep(for: .milliseconds(80))
        for _ in 0..<9 { gate.signal() }
        var got = [await first.value]
        for task in rest { got.append(await task.value) }
        XCTAssertEqual(got, Array(repeating: true, count: 9))
        XCTAssertEqual(decodes.value, 1)
    }

    /// The Ambient Vault's case: the lock lands while the picture is being decoded.
    func testAPictureEvictedWhileDecodingIsNeitherShownNorKept() async throws {
        let image = try picture(width: 8, height: 8)
        let cache = BoundedImageCache(countLimit: 8, costLimit: 1 << 20)
        for evict in [{ cache.evict(["k"]) }, { cache.removeAll() }] {
            let gate = DispatchSemaphore(value: 0), started = expectation(description: "decoding")
            let loading = Task {
                await cache.image("k") {
                    started.fulfill()
                    gate.wait()
                    return image
                } != nil
            }
            await fulfillment(of: [started], timeout: 10)
            evict()
            gate.signal()
            let shown = await loading.value
            XCTAssertFalse(shown)
            XCTAssertNil(cache.cached("k"))
            XCTAssertEqual(cache.count, 0)
        }
        let again = await cache.image("k") { image }
        XCTAssertNotNil(again, "unlocked again, it is simply decoded again")
    }

    @MainActor
    func testLockingAMomentDropsItsDecodedPhotosAndNoOthers() async throws {
        let store = AppStore(config: Config(), state: DaemonState())
        let secret = photo("SECRET-\(UUID())", session: "sealed"), other = photo("OTHER-\(UUID())", session: "open")
        for photo in [secret, other] { try png(width: 640, height: 480).write(to: photo.imageURL) }
        store.reloadAmbientSyncedMedia(unlockedSessionId: "sealed", root: root, meetingsRoot: root)
        try await Task.sleep(for: .milliseconds(200))
        store.ambientSyncedMedia = [secret, other]
        for photo in [secret, other] {
            for size in [AmbientPhotoImageCache.thumbnailPixels, AmbientPhotoImageCache.lightboxPixels] {
                let loaded = await AmbientPhotoImageCache.image(for: photo, maxPixels: size)
                XCTAssertNotNil(loaded)
            }
        }
        store.lockAmbientSyncedMedia()
        for size in [AmbientPhotoImageCache.thumbnailPixels, AmbientPhotoImageCache.lightboxPixels] {
            XCTAssertNil(AmbientPhotoImageCache.cached(secret, maxPixels: size))
            XCTAssertNotNil(AmbientPhotoImageCache.cached(other, maxPixels: size))
        }
        XCTAssertEqual(store.ambientSyncedMedia.map(\.id), [other.id])
        store.releaseWindowTransientCaches()
        XCTAssertNil(AmbientPhotoImageCache.cached(other, maxPixels: AmbientPhotoImageCache.thumbnailPixels),
                     "a closed window keeps no pictures")
    }

    @MainActor
    func testTurningTheVaultOnDropsDecodedAmbientPhotos() async throws {
        try XCTSkipUnless(AmbientVault.isHardwareAvailable, "needs a Secure Enclave")
        let store = AppStore(config: Config(), state: DaemonState())
        let ambient = photo("VAULT-\(UUID())", session: nil)
        try png(width: 320, height: 240).write(to: ambient.imageURL)
        store.ambientSyncedMedia = [ambient]
        let loaded = await AmbientPhotoImageCache.image(for: ambient, maxPixels: AmbientPhotoImageCache.thumbnailPixels)
        XCTAssertNotNil(loaded)
        store.reloadAmbientSyncedMedia(ambientVaultOn: true, root: root, meetingsRoot: root)
        XCTAssertTrue(store.ambientSyncedMedia.isEmpty)
        XCTAssertNil(AmbientPhotoImageCache.cached(ambient, maxPixels: AmbientPhotoImageCache.thumbnailPixels))
    }

    func testMeetingRowsDecodeSmallCoversAndKeepAWholeLibraryOfThem() async throws {
        let data = try png(width: LocalImageGenerator.landscapeCoverWidth, height: LocalImageGenerator.landscapeCoverHeight)
        let urls = (0..<60).map { root.appendingPathComponent("cover-\($0).png") }
        for url in urls { try data.write(to: url) }
        for url in urls {
            let asset = await CoverThumbnailCache.load(url)
            let size = try XCTUnwrap(asset).image.size
            XCTAssertLessThanOrEqual(max(size.width, size.height), CGFloat(CoverThumbnailCache.pixels))
            XCTAssertGreaterThanOrEqual(min(size.width, size.height), 92, "sharp at 46 pt on a Retina display")
        }
        XCTAssertEqual(urls.filter { CoverThumbnailCache.memory($0) != nil }.count, 60, "scrolling back decodes nothing")
        XCTAssertLessThan(CoverThumbnailCache.cache.totalCost, CoverThumbnailCache.cache.costLimit)

        NotificationCenter.default.post(name: LocalImageGenerator.coverPaletteDidChangeNotification, object: urls[0].path)
        XCTAssertNil(CoverThumbnailCache.memory(urls[0]), "a cover painted again at the same path")
        XCTAssertNotNil(CoverThumbnailCache.memory(urls[1]))
        CoverThumbnailCache.cache.removeAll()
    }

    @MainActor
    func testSealingAMomentDropsEveryDecodedDayCover() throws {
        let store = AppStore(config: Config(), state: DaemonState())
        store.homeCoverRoots = (covers: root, meetings: root)
        let url = root.appendingPathComponent("a-past-day.png")
        try png(width: 768, height: 384).write(to: url)
        XCTAssertNotNil(LocalImageGenerator.loadCachedImage(at: url))
        let stamp = try XCTUnwrap(LocalImageGenerator.imageStamp(at: url))
        XCTAssertNotNil(BlurredCoverBackdropCache.blurredBackdrop(forFileAt: url, style: .progressiveHome, isDark: true))
        store.ambientMomentsWillSeal(["moment"])
        XCTAssertNil(LocalImageGenerator.memoryImage(at: url))
        XCTAssertNil(BlurredCoverBackdropCache.cached(stamp, style: .progressiveHome, isDark: true))
        store.ambientMomentsDidSeal(["moment"])
    }

    @MainActor
    func testAMeetingsPhotoRowIsAsTallAsOneTileHoweverManyPhotos() {
        func height(_ count: Int) -> CGFloat {
            let photos = (0..<count).map { photo("P\($0)", session: nil) }
            let host = NSHostingView(rootView: MeetingSyncedPhotosBar(photos: photos).frame(width: 500))
            return host.fittingSize.height
        }
        XCTAssertGreaterThan(height(1), MeetingSyncedPhotosBar.thumbHeight)
        XCTAssertEqual(height(1), height(60), accuracy: 0.5)
    }

    // MARK: Hidden means stopped

    @MainActor
    func testOverlaysStopDrawingOnceHidden() {
        _ = NSApplication.shared
        let hud = HUD()
        var polls = 0
        hud.waveformProvider = { polls += 1; return Array(repeating: 0.4, count: 9) }
        hud.show(.listening(handsFree: false))
        pump(0.6)
        XCTAssertGreaterThan(polls, 0)
        hud.hide()
        pump(1.2)
        polls = 0
        pump(0.8)
        XCTAssertEqual(polls, 0, "the dictation pill")

        let chip = MeetingHUD()
        var levels = 0
        chip.levelProvider = { levels += 1; return 0.4 }
        chip.show(elapsed: "00:01", dualChannel: true, title: "Planning")
        pump(0.6)
        XCTAssertGreaterThan(levels, 0)
        chip.hide()
        pump(1.2)
        levels = 0
        pump(0.8)
        XCTAssertEqual(levels, 0, "the meeting chip")
    }

    @MainActor
    func testTheMeetingChipPublishesOnlyWhatChanged() throws {
        _ = NSApplication.shared
        let chip = MeetingHUD()
        let model = try XCTUnwrap(Mirror(reflecting: chip).children.compactMap { $0.value as? MeetingHUDModel }.first)
        chip.show(elapsed: "00:01", dualChannel: true, title: "Planning")
        var changes = 0
        let token = model.objectWillChange.sink { changes += 1 }
        for _ in 0..<60 { chip.show(elapsed: "00:01", dualChannel: true, title: "Planning") }
        XCTAssertEqual(changes, 0)
        chip.show(elapsed: "00:02", dualChannel: true, title: "Planning")
        XCTAssertEqual(changes, 1)
        chip.hide()
        changes = 0
        // Minimized to the menu bar, the app asks for this every second of the meeting.
        for _ in 0..<60 { chip.hide() }
        XCTAssertEqual(changes, 0)
        withExtendedLifetime(token) {}
    }

    // MARK: State file

    func testStateFileIsWrittenOffTheCallingThreadNewestLastAndGoneAfterQuit() throws {
        let url = root.appendingPathComponent("state.json")
        let writer = DaemonStateWriter(url: url)
        var state = DaemonState()
        for i in 0..<200 {
            state.phase = "phase \(i)"
            writer.write(state)
        }
        writer.flush()
        XCTAssertEqual(try JSONDecoder().decode(DaemonState.self, from: Data(contentsOf: url)).phase, "phase 199")
        writer.write(state)
        writer.removeForQuit()
        writer.write(state)
        writer.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "nothing brings the file back after quitting")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() -> Int { lock.withLock { count += 1; return count } }
}
