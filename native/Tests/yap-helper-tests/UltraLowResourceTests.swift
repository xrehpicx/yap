import CoreML
import FluidAudio
import Foundation
import XCTest

@testable import yap_helper

final class UltraLowResourceTests: XCTestCase {
    // MARK: - Bug 1: Zero IOAccelerator (graphics) CoreML leaks in main process

    func testMeetingSpeakerEmbedderUsesCPUOnlyAndBoundedQuantization() {
        XCTAssertEqual(MeetingSpeakerEmbedder.computeUnits, .cpuOnly)
        XCTAssertEqual(MeetingSpeakerEmbedder.idleEvictSeconds, 60)
        XCTAssertEqual(MeetingSpeakerEmbedder.clipQuantizeStepSamples, 8_000)

        // Quantizes arbitrary dynamic clip lengths (>= 2.0 s) down to 0.5 s (8,000-sample) increments
        // so BNNS/CoreML graph caches stay bounded to at most 37 shapes across 2.0 s ... 20.0 s.
        let clip3_7s = [Float](repeating: 0.25, count: 59_123) // ~3.695 s
        let q3_7s = MeetingSpeakerEmbedder.quantizedClip(clip3_7s)
        XCTAssertEqual(q3_7s.count, 56_000, "59,123 samples snaps cleanly to 3.5 s (56,000)")

        let clip2_1s = [Float](repeating: 0.25, count: 33_777) // ~2.11 s
        let q2_1s = MeetingSpeakerEmbedder.quantizedClip(clip2_1s)
        XCTAssertEqual(q2_1s.count, 32_000, "clips just above 2.0 s stay >= 2.0 s (32,000)")

        let clip20s = [Float](repeating: 0.25, count: 320_000)
        let q20s = MeetingSpeakerEmbedder.quantizedClip(clip20s)
        XCTAssertEqual(q20s.count, 320_000, "exact 20.0 s cap is preserved unchanged")
    }

    func testMeetingSpeakerEmbedderLoadsCPUOnlyAndEvictsCleanly() async throws {
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-missing-campplus-\(UUID().uuidString)", isDirectory: true)
        XCTAssertThrowsError(try MeetingSpeakerEmbedder.loadModels(from: missingDir))

        let embedder = MeetingSpeakerEmbedder(idleEvictSeconds: 60)
        let initiallyLoaded = await embedder.isLoaded
        XCTAssertFalse(initiallyLoaded)
        await embedder.evictNow()
        let stillUnloaded = await embedder.isLoaded
        XCTAssertFalse(stillUnloaded)

        // When CAM++ is downloaded locally on the test machine, verify both stages actually load
        // with `.cpuOnly` (never `.cpuAndGPU`) and evict cleanly back to `isLoaded == false`.
        if MeetingSpeakerEmbedder.isCampPlusCached {
            let models = try MeetingSpeakerEmbedder.loadModels(from: MeetingEnhancementModel.campPlus.directory)
            XCTAssertEqual(models.preprocessor.configuration.computeUnits, .cpuOnly)
            XCTAssertEqual(models.model.configuration.computeUnits, .cpuOnly)

            await embedder.installForTesting(CampPlusEmbedder(models: models))
            let loadedNow = await embedder.isLoaded
            XCTAssertTrue(loadedNow)

            await embedder.evictNow()
            let loadedAfterEvict = await embedder.isLoaded
            XCTAssertFalse(loadedAfterEvict)
        }
    }

    func testMeetingEmotionAnalyzerOffANEUsesCPUOnly() {
        XCTAssertEqual(
            MeetingEmotionAnalyzer.offANE.encoderComputeUnits,
            .cpuOnly,
            "Main-process & Ambient off-ANE mood analysis must use .cpuOnly so MPSGraph never leaks IOAccelerator heaps"
        )
        XCTAssertEqual(MeetingEmotionAnalyzer.idleEvictSeconds, 60)
    }

    // MARK: - Bug 2: Window occlusion & inactive-tab animation gating

    func testWindowAnimationGatePausesWhenOccludedUnfocusedOrInactiveTab() {
        // Active, on screen, key, motion allowed -> animates.
        XCTAssertTrue(
            WindowAnimationGate.shouldAnimate(
                isActiveTab: true,
                isWindowOnScreen: true,
                isWindowKey: true,
                reduceMotion: false
            )
        )
        // Hidden tab -> MUST NOT animate.
        XCTAssertFalse(
            WindowAnimationGate.shouldAnimate(
                isActiveTab: false,
                isWindowOnScreen: true,
                isWindowKey: true,
                reduceMotion: false
            )
        )
        // Window behind another app (occluded) -> MUST NOT animate.
        XCTAssertFalse(
            WindowAnimationGate.shouldAnimate(
                isActiveTab: true,
                isWindowOnScreen: false,
                isWindowKey: true,
                reduceMotion: false
            )
        )
        // Window visible but unfocused (resigned key) -> MUST NOT animate when key required.
        XCTAssertFalse(
            WindowAnimationGate.shouldAnimate(
                isActiveTab: true,
                isWindowOnScreen: true,
                isWindowKey: false,
                reduceMotion: false,
                requiresKeyWindow: true
            )
        )
        // Non-key-gated indicators (e.g. live elapsed clock) may tick while visible & unoccluded,
        // but still stop when occluded or on an inactive tab.
        XCTAssertTrue(
            WindowAnimationGate.shouldAnimate(
                isActiveTab: true,
                isWindowOnScreen: true,
                isWindowKey: false,
                reduceMotion: false,
                requiresKeyWindow: false
            )
        )
        XCTAssertFalse(
            WindowAnimationGate.shouldAnimate(
                isActiveTab: true,
                isWindowOnScreen: false,
                isWindowKey: false,
                reduceMotion: false,
                requiresKeyWindow: false
            )
        )
        // Reduce Motion -> MUST NOT animate.
        XCTAssertFalse(
            WindowAnimationGate.shouldAnimate(
                isActiveTab: true,
                isWindowOnScreen: true,
                isWindowKey: true,
                reduceMotion: true
            )
        )
    }

    func testWindowStateMappingHandlesOcclusionAndMiniaturization() {
        let front = WindowAnimationGate.windowState(
            isVisible: true, isMiniaturized: false, isOccluded: false, isKeyWindow: true)
        XCTAssertTrue(front.isOnScreen)
        XCTAssertTrue(front.isKey)

        let behind = WindowAnimationGate.windowState(
            isVisible: true, isMiniaturized: false, isOccluded: true, isKeyWindow: false)
        XCTAssertFalse(behind.isOnScreen)
        XCTAssertFalse(behind.isKey)

        let minimized = WindowAnimationGate.windowState(
            isVisible: true, isMiniaturized: true, isOccluded: false, isKeyWindow: true)
        XCTAssertFalse(minimized.isOnScreen)
        XCTAssertFalse(minimized.isKey)

        let closed = WindowAnimationGate.windowState(
            isVisible: false, isMiniaturized: false, isOccluded: false, isKeyWindow: false)
        XCTAssertFalse(closed.isOnScreen)
        XCTAssertFalse(closed.isKey)
    }

    @MainActor
    func testAppStoreWindowAnimatingAndTransientCacheRelease() {
        let store = AppStore(config: Config(), state: DaemonState())
        store.isMainWindowVisibleOnScreen = true
        store.isMainWindowKey = true
        XCTAssertTrue(store.isWindowAnimating)

        store.isMainWindowKey = false
        XCTAssertFalse(store.isWindowAnimating)

        store.isMainWindowKey = true
        store.isMainWindowVisibleOnScreen = false
        XCTAssertFalse(store.isWindowAnimating)

        let doc = MeetingTranscriptDocument(
            id: "m-cache-test",
            title: "Sync",
            createdAt: "2026-12-12T00:00:00Z",
            endedAt: "2026-12-12T00:05:00Z",
            status: .completed,
            captureMode: .dualChannel,
            languageMode: .auto,
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", totalSpeakingSeconds: 2)],
            segments: [MeetingSegment(speakerId: "YOU", start: 0, end: 2, text: "hello")],
            metrics: MeetingQualityMetadata(durationSeconds: 300)
        )
        store.setPreviewMeeting(doc: doc, notes: "notes")
        XCTAssertNotNil(store.selectedMeetingDocument)
        XCTAssertFalse(store.selectedMeetingNotes.isEmpty)

        store.releaseWindowTransientCaches()
        XCTAssertNil(store.selectedMeetingDocument)
        XCTAssertTrue(store.selectedMeetingLiveSegments.isEmpty)
        XCTAssertTrue(store.selectedMeetingNotes.isEmpty)
        XCTAssertTrue(store.selectedMeetingMoments.isEmpty)
        XCTAssertNil(store.homeCoverBackdrop)
        XCTAssertNil(store.ambientCoverBackdrop)
        XCTAssertNil(store.vibesCoverBackdrop)
        XCTAssertNil(store.meetingDetailCoverBackdrop)
    }

    // MARK: - Bug 3: Tighter worker TTLs, bounded image caches & gated telemetry UI updates

    func testWorkerIdleTTLsAndImageCacheLimitsAreBounded() {
        XCTAssertEqual(SpeechRewriter.mlxIdleTimeoutSeconds, 180)
        XCTAssertEqual(AmbientFinalizeWorker.defaultIdleTTLSeconds, 60.0)
        XCTAssertEqual(AmbientCadence.forTier(.fast, onACPower: true).workerIdleTTLSeconds, 60)
        XCTAssertEqual(AmbientCadence.forTier(.balanced, onACPower: false).workerIdleTTLSeconds, 30)

        let decodedLimits = LocalImageGenerator.decodedImageCacheLimits
        XCTAssertEqual(decodedLimits.countLimit, 40)
        XCTAssertEqual(decodedLimits.totalCostLimit, 24 * 1024 * 1024)

        let backdropLimits = BlurredCoverBackdropCache.cacheLimits
        XCTAssertEqual(backdropLimits.countLimit, 12)
        XCTAssertEqual(backdropLimits.totalCostLimit, 24 * 1024 * 1024)
    }

    func testResourceUsageMonitorSkipsMainThreadPublishUntilUIObserved() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-res-gate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let monitor = ResourceUsageMonitor(store: ResourceUsageStore(directory: dir))
        monitor.sampleNow(persist: true)

        // Drain background + main queues briefly: with 0 UI observers, `@Published samples` stays empty
        // (zero SwiftUI redraws while Settings → Resources is closed).
        let quietExp = expectation(description: "quiet background sample")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { quietExp.fulfill() }
        wait(for: [quietExp], timeout: 2.0)
        XCTAssertTrue(monitor.samples.isEmpty, "must not publish @Published samples when no Resources UI is visible")

        // Opening Settings → Resources calls `beginUIObserving()`, immediately publishing cached samples.
        monitor.beginUIObserving()
        let visibleExp = expectation(description: "published once observed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { visibleExp.fulfill() }
        wait(for: [visibleExp], timeout: 2.0)
        XCTAssertFalse(monitor.samples.isEmpty)
        monitor.endUIObserving()
    }
}
