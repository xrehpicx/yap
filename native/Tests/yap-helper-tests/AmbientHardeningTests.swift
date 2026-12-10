import Foundation
import XCTest

@testable import yap_helper

/// v0.1.34 hardening: resource governor, progressive cadence, privacy fixes, titles.
final class AmbientHardeningTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-amb-hard-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpRoot)
    }

    // MARK: Helpers

    private let chunkN = TwoStageSpeechGate.chunkSamples
    private var chunkSeconds: Double { Double(chunkN) / 16_000 }

    private func chunk(_ value: Float = 0.1) -> [Float] { [Float](repeating: value, count: chunkN) }

    private func chunks(seconds: Double) -> Int { Int((seconds / chunkSeconds).rounded(.up)) }

    private func storage() -> AmbientRecordingController.Storage {
        AmbientRecordingController.Storage(
            meetingsRoot: tmpRoot,
            cuesURL: tmpRoot.appendingPathComponent("cues.json"),
            loopsURL: tmpRoot.appendingPathComponent("loops.json"))
    }

    private func ambientConfig() -> Config {
        var c = Config()
        c.ambientEnabled = true
        c.paused = false
        c.ambientDeferOnBatteryThermal = true
        c.ambientRoomAlerts = false
        c.ambientExtractOpenLoops = false
        c.ambientAgentContext = false
        c.meetingEmotionHeatmap = false
        c.meetingStorageBudgetGB = 50
        c.meetingAudioRetentionDays = 0
        return c
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ what: String, _ cond: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func sessionDirs() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(
            at: tmpRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    private func segment(_ speaker: String, _ start: Double, _ end: Double, _ text: String) -> MeetingSegment {
        MeetingSegment(speakerId: speaker, speakerLabel: speaker, start: start, end: end, text: text, channel: .mic)
    }

    private func sliceDoc(_ segments: [MeetingSegment]) -> MeetingTranscriptDocument {
        let ids = Array(Set(segments.map(\.speakerId))).sorted()
        return MeetingTranscriptDocument(
            id: "slice", title: "Slice", createdAt: "", captureMode: .singleMic,
            speakers: ids.map { MeetingSpeaker(id: $0, displayName: $0) }, segments: segments)
    }

    private func makeSlice(index: Int, startSec: Double, seconds: Double) -> SealedAudioSlice {
        let samples = [Float](repeating: 0.05, count: Int(seconds * 16_000))
        let rel = Int64((startSec * 16_000).rounded())
        return SealedAudioSlice(
            index: index, episodeIndex: 0,
            startSeconds: 100 + startSec, endSeconds: 100 + startSec + seconds,
            overlapPrefixSeconds: 0, trigger: .silence, confirmedSpeechSeconds: seconds,
            primarySamples: samples, secondaryMicSamples: nil,
            episodeStartSeconds: 100, startSample: rel, endSample: rel + Int64(samples.count),
            overlapPrefixSamples: 0)
    }

    private func words(_ n: Int, prefix: String = "word") -> String {
        (0..<n).map { "\(prefix)\($0)" }.joined(separator: " ")
    }

    // MARK: 1. Resource governor decision table + hysteresis

    func testGovernorDecisionTable() {
        typealias I = AmbientResourceGovernor.Inputs
        func d(_ i: I) -> AmbientResourceTier { AmbientResourceGovernor.decide(i) }

        XCTAssertEqual(d(I()), .fast, "AC, nominal, idle, empty backlog")
        XCTAssertEqual(d(I(normalizedLoad: 0.7)), .balanced, "busy CPU")
        XCTAssertEqual(d(I(backlog: 1)), .balanced, "backlog pending")
        XCTAssertEqual(d(I(jobRTF: 0.2)), .balanced, "slow jobs")
        XCTAssertEqual(d(I(thermal: .fair)), .balanced, "fair thermal on AC")
        XCTAssertEqual(d(I(onACPower: false, batteryPercent: 80)), .balanced, "battery >= 30 %")
        XCTAssertEqual(d(I(onACPower: false, batteryPercent: 30)), .balanced)
        XCTAssertEqual(d(I(onACPower: false, batteryPercent: 29)), .saver)
        XCTAssertEqual(d(I(onACPower: false, batteryPercent: 20)), .saver)
        XCTAssertEqual(d(I(onACPower: false, batteryPercent: 19)), .deferred)
        XCTAssertEqual(d(I(lowPowerMode: true)), .deferred)
        XCTAssertEqual(d(I(thermal: .serious)), .deferred)
        XCTAssertEqual(d(I(thermal: .critical)), .deferred)
        XCTAssertEqual(d(I(thermal: .serious, allowDeferral: false)), .saver, "defer toggle off never defers")
        XCTAssertEqual(d(I(onACPower: false, batteryPercent: nil)), .balanced, "battery-less on DC")
    }

    func testCadencePerTier() {
        let fast = AmbientCadence.forTier(.fast)
        XCTAssertEqual(fast.firstSliceSoftMaxSeconds, 40)
        XCTAssertEqual(fast.firstSliceHardMaxSeconds, 60)
        XCTAssertEqual(fast.softMaxSliceSeconds, 90)
        XCTAssertEqual(fast.hardMaxSliceSeconds, 120)
        XCTAssertEqual(fast.overlapSeconds, 10)
        XCTAssertEqual(fast.silenceSliceSeconds, 12)
        XCTAssertEqual(fast.minSpeechForShortSilenceSealSeconds, 8)
        XCTAssertEqual(fast.longSilenceSealSeconds, 35)
        XCTAssertEqual(fast.qos, .utility)
        let balanced = AmbientCadence.forTier(.balanced, onACPower: false)
        XCTAssertEqual(balanced.firstSliceSoftMaxSeconds, 60)
        XCTAssertEqual(balanced.hardMaxSliceSeconds, 240)
        XCTAssertEqual(balanced.overlapSeconds, 12)
        XCTAssertEqual(balanced.silenceSliceSeconds, 20)
        XCTAssertEqual(balanced.qos, .background)
        XCTAssertEqual(balanced.workerIdleTTLSeconds, 60, "battery: shorter worker TTL")
        XCTAssertEqual(AmbientCadence.forTier(.fast, onACPower: true).workerIdleTTLSeconds, 120)
        let saver = AmbientCadence.forTier(.saver)
        XCTAssertEqual(saver.firstSliceSoftMaxSeconds, 120)
        XCTAssertEqual(saver.softMaxSliceSeconds, 600)
        XCTAssertEqual(saver.hardMaxSliceSeconds, 720)
        XCTAssertEqual(saver.overlapSeconds, 20)
        XCTAssertEqual(saver.silenceSliceSeconds, 35)
        XCTAssertEqual(AmbientCadence.forTier(.deferred), saver, "Deferred captures on the Saver cadence")
    }

    func testTierHysteresisDowngradesInstantlyAndUpgradesAfter60s() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var h = AmbientTierHysteresis(initial: .fast)
        XCTAssertEqual(h.update(decided: .deferred, now: t0), .deferred, "instant downgrade")
        XCTAssertEqual(h.update(decided: .fast, now: t0.addingTimeInterval(1)), .deferred)
        XCTAssertEqual(h.update(decided: .fast, now: t0.addingTimeInterval(30)), .deferred)
        // A dip resets the upgrade clock.
        XCTAssertEqual(h.update(decided: .deferred, now: t0.addingTimeInterval(40)), .deferred)
        XCTAssertEqual(h.update(decided: .balanced, now: t0.addingTimeInterval(50)), .deferred)
        XCTAssertEqual(h.update(decided: .balanced, now: t0.addingTimeInterval(109)), .deferred)
        XCTAssertEqual(h.update(decided: .balanced, now: t0.addingTimeInterval(110)), .balanced, "upgrade after 60 s")
        XCTAssertEqual(h.update(decided: .saver, now: t0.addingTimeInterval(111)), .saver)
    }

    func testControllerTierFollowsInputsWithHysteresis() {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        var inputs = AmbientResourceGovernor.Inputs()
        controller.resourceInputsProvider = { inputs }
        let t0 = Date()
        XCTAssertEqual(controller.evaluateResourceTierForTesting(now: t0), .fast)
        inputs.lowPowerMode = true
        XCTAssertEqual(controller.evaluateResourceTierForTesting(now: t0.addingTimeInterval(1)), .deferred)
        inputs.lowPowerMode = false
        XCTAssertEqual(controller.evaluateResourceTierForTesting(now: t0.addingTimeInterval(2)), .deferred)
        XCTAssertEqual(controller.evaluateResourceTierForTesting(now: t0.addingTimeInterval(63)), .fast)
    }

    func testDeferredTierQueuesSlicesUntilRecovered() {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        var inputs = AmbientResourceGovernor.Inputs(thermal: .serious)
        controller.resourceInputsProvider = { inputs }
        let processed = NSLock()
        var count = 0
        controller.sliceFinalizerOverride = { _ in
            processed.lock(); count += 1; processed.unlock()
            return .discarded(words: 0)
        }
        controller.applyConfig(ambientConfig())
        waitUntil(10, "enabled") { controller.snapshot.isEnabled }
        controller.ingestSealedSliceForTesting(makeSlice(index: 0, startSec: 0, seconds: 3))
        waitUntil(10, "queued") { controller.snapshot.pendingSlicesCount == 1 }
        XCTAssertTrue(controller.snapshot.isDeferredByThermalOrBattery)
        XCTAssertEqual(controller.snapshot.resourceTier, .deferred)
        processed.lock(); XCTAssertEqual(count, 0, "nothing finalizes while Deferred"); processed.unlock()

        // Recovery is an upgrade, so it waits out the 60 s hysteresis.
        inputs.thermal = .nominal
        _ = controller.evaluateResourceTierForTesting(now: Date())
        // The queued slice is backlog, so recovery lands on Balanced (Fast needs an empty queue).
        XCTAssertEqual(controller.evaluateResourceTierForTesting(now: Date().addingTimeInterval(61)), .balanced)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        processed.lock(); XCTAssertEqual(count, 1, "drained after recovery"); processed.unlock()
    }

    // MARK: 2. Progressive cadence in the slice state machine

    private func feed(_ m: AmbientSliceStateMachine, speech: Bool, seconds: Double) -> [SealedAudioSlice] {
        var out: [SealedAudioSlice] = []
        for _ in 0..<chunks(seconds: seconds) {
            if let s = m.ingest(primary: chunk(speech ? 0.1 : 0), stage1Awake: speech, isSpeech: speech) {
                out.append(s)
            }
        }
        return out
    }

    func testShortSliceSilenceGuardWaitsFor35sUnlessEnoughSpeech() {
        let m = AmbientSliceStateMachine(config: AmbientSliceConfig.default.applying(.forTier(.fast)))
        XCTAssertTrue(feed(m, speech: true, seconds: 3).isEmpty)
        XCTAssertTrue(feed(m, speech: false, seconds: 13).isEmpty, "3 s of speech: 12 s silence is not enough")
        XCTAssertEqual(m.state, .active)
        let sealed = feed(m, speech: false, seconds: 23)
        XCTAssertEqual(sealed.count, 1, "35 s of silence always seals")
        XCTAssertEqual(sealed.first?.trigger, .silence)

        let m2 = AmbientSliceStateMachine(config: AmbientSliceConfig.default.applying(.forTier(.fast)))
        XCTAssertTrue(feed(m2, speech: true, seconds: 9).isEmpty)
        let quick = feed(m2, speech: false, seconds: 12.5)
        XCTAssertEqual(quick.count, 1, ">= 8 s of speech seals after 12 s of silence")
        XCTAssertEqual(quick.first?.trigger, .silence)
    }

    func testFirstSliceIsShortAndLaterSlicesUseLaterCaps() {
        let m = AmbientSliceStateMachine(config: AmbientSliceConfig.default.applying(.forTier(.fast)))
        XCTAssertTrue(m.isFirstSliceOfEpisode)
        let first = feed(m, speech: true, seconds: 61)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].trigger, .rollingHard)
        XCTAssertEqual(first[0].endSeconds - first[0].startSeconds, 60, accuracy: 0.6, "first slice hard cap 60 s")
        XCTAssertFalse(m.isFirstSliceOfEpisode)

        // Second slice carries a 10 s overlap and cuts at the later 120 s hard cap.
        let second = feed(m, speech: true, seconds: 115)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second[0].overlapPrefixSeconds, 10, accuracy: 0.3)
        XCTAssertEqual(second[0].endSeconds - second[0].startSeconds, 120, accuracy: 0.6)
    }

    func testFirstSliceSoftCutOnPause() {
        let m = AmbientSliceStateMachine(config: AmbientSliceConfig.default.applying(.forTier(.fast)))
        XCTAssertTrue(feed(m, speech: true, seconds: 41).isEmpty)
        let cut = feed(m, speech: false, seconds: 2)
        XCTAssertEqual(cut.count, 1)
        XCTAssertEqual(cut.first?.trigger, .rollingPause, "first-slice soft cap 40 s + 1.5 s pause")
    }

    func testOverlapIsResolvedPerSealAfterCadenceChange() {
        let m = AmbientSliceStateMachine(config: AmbientSliceConfig.default.applying(.forTier(.saver)))
        XCTAssertTrue(feed(m, speech: true, seconds: 50).isEmpty, "Saver: first slice runs to 180 s")
        m.applyCadence(.forTier(.fast))
        let sealed = feed(m, speech: true, seconds: 12)
        XCTAssertEqual(sealed.count, 1, "the new 60 s first-slice cap applies to the open slice")
        let next = feed(m, speech: true, seconds: 125)
        XCTAssertEqual(next.first?.overlapPrefixSeconds ?? 0, 10, accuracy: 0.3, "overlap from the cadence at seal time")

        let m2 = AmbientSliceStateMachine(config: AmbientSliceConfig.default.applying(.forTier(.fast)))
        _ = feed(m2, speech: true, seconds: 50)
        m2.applyCadence(.forTier(.saver))
        let s2 = feed(m2, speech: true, seconds: 140)
        XCTAssertEqual(s2.count, 1)
        let n2 = feed(m2, speech: true, seconds: 700)
        XCTAssertEqual(n2.first?.overlapPrefixSeconds ?? 0, 20, accuracy: 0.3, "Saver overlap = 20 s")
    }

    func testDefaultConfigBehaviourUnchanged() {
        let d = AmbientSliceConfig.default
        XCTAssertEqual(d.firstSliceSoftMaxSeconds, d.softMaxSliceSeconds)
        XCTAssertEqual(d.firstSliceHardMaxSeconds, d.hardMaxSliceSeconds)
        XCTAssertEqual(d.minSpeechForShortSilenceSealSeconds, 0)
        let m = AmbientSliceStateMachine()
        _ = feed(m, speech: true, seconds: 2)
        XCTAssertEqual(feed(m, speech: false, seconds: 36).count, 1, "35 s silence seal as before")
    }

    // MARK: 3. Pre-roll is cleared while dictating

    func testPreRollClearedDuringDictation() {
        let m = AmbientSliceStateMachine()
        for _ in 0..<6 { _ = m.ingest(primary: chunk(0.9), stage1Awake: false, isSpeech: false) }
        m.clearPreRoll()
        _ = feed(m, speech: true, seconds: 2)
        let sealed = feed(m, speech: false, seconds: 36)
        XCTAssertEqual(sealed.count, 1)
        XCTAssertFalse(sealed[0].primarySamples.contains(0.9), "pre-roll from before clearPreRoll never leaks")
    }

    func testDictatedAudioNeverLeaksIntoAmbientPreRoll() {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        let lock = NSLock()
        var slices: [SealedAudioSlice] = []
        controller.sliceFinalizerOverride = { slice in
            lock.lock(); slices.append(slice); lock.unlock()
            return .discarded(words: 0)
        }
        // Dictation: loud speech that must neither wake Ambient nor sit in the pre-roll.
        controller.ingestLiveChunksForTesting(
            Array(repeating: (samples: chunk(0.9), speech: true), count: 10), dictationActive: true)
        controller.ingestLiveChunksForTesting(
            Array(repeating: (samples: chunk(0.1), speech: true), count: chunks(seconds: 2.5)))
        controller.ingestLiveChunksForTesting(
            Array(repeating: (samples: chunk(0), speech: false), count: chunks(seconds: 36)))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        lock.lock()
        defer { lock.unlock() }
        XCTAssertEqual(slices.count, 1)
        XCTAssertFalse(slices.first?.primarySamples.contains(0.9) ?? true, "no dictated samples in the slice")
        XCTAssertTrue(slices.first?.primarySamples.contains(0.1) ?? false)
    }

    // MARK: 4. Forget current episode right after Mute

    func testForgetCurrentEpisodeRightAfterMute() throws {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        controller.sliceTranscriberOverride = { _, _ in
            self.sliceDoc([self.segment("S0", 0.5, 3.0, "this was a private conversation")])
        }
        controller.applyConfig(ambientConfig())
        waitUntil(10, "enabled") { controller.snapshot.isEnabled }
        controller.ingestSealedSliceForTesting(makeSlice(index: 0, startSec: 0, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertEqual(sessionDirs().count, 1)

        // Mute closes the episode; "Forget current episode" must still reach it.
        controller.setPrivacyMuted(true)
        waitUntil(10, "muted") { controller.snapshot.isPrivacyMuted }
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())

        let forgot = expectation(description: "forgot")
        controller.forget(.currentEpisode) { count in
            XCTAssertEqual(count, 1)
            forgot.fulfill()
        }
        wait(for: [forgot], timeout: 10)
        XCTAssertTrue(sessionDirs().isEmpty, "muted episode permanently removed")
    }

    func testForgetMuteWhilePendingSliceDropsIt() throws {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        let gate = DispatchSemaphore(value: 0)
        controller.sliceTranscriberOverride = { _, _ in
            gate.wait()
            return self.sliceDoc([self.segment("S0", 0.5, 3.0, "still being transcribed now")])
        }
        controller.applyConfig(ambientConfig())
        waitUntil(10, "enabled") { controller.snapshot.isEnabled }
        controller.ingestSealedSliceForTesting(makeSlice(index: 0, startSec: 0, seconds: 4))
        controller.setPrivacyMuted(true)
        waitUntil(10, "muted") { controller.snapshot.isPrivacyMuted }
        let forgot = expectation(description: "forgot")
        controller.forget(.currentEpisode) { _ in forgot.fulfill() }
        wait(for: [forgot], timeout: 10)
        gate.signal()
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertTrue(sessionDirs().isEmpty, "the in-flight slice of the muted episode never lands")
    }

    func testRecentEpisodeTargetRules() {
        let now = Date()
        let a = UUID(), b = UUID()
        typealias P = (token: UUID, createdAt: Date, closedAt: Date?, sessionId: String?)
        let pending: [P] = [
            (a, now.addingTimeInterval(-600), now.addingTimeInterval(-500), "old"),
            (b, now.addingTimeInterval(-120), now.addingTimeInterval(-10), "new"),
        ]
        let t = AmbientRecordingController.recentEpisodeTarget(
            pending: pending, lastSealedSessionId: "x", lastSealedAt: now, now: now)
        XCTAssertEqual(t.token, b)
        XCTAssertEqual(t.sessionId, "new")

        let sealedOnly = AmbientRecordingController.recentEpisodeTarget(
            pending: [], lastSealedSessionId: "s", lastSealedAt: now.addingTimeInterval(-60), now: now)
        XCTAssertNil(sealedOnly.token)
        XCTAssertEqual(sealedOnly.sessionId, "s")

        let stale = AmbientRecordingController.recentEpisodeTarget(
            pending: [], lastSealedSessionId: "s", lastSealedAt: now.addingTimeInterval(-600), now: now)
        XCTAssertNil(stale.sessionId, "older than 5 min is not the current episode")
    }

    func testOfflineForgetUsesSpanOverlap() throws {
        let iso = ISO8601DateFormatter()
        func ambient(_ id: String, startAgo: TimeInterval, endAgo: TimeInterval) throws {
            let d = MeetingStore.sessionDirectory(id: id, root: tmpRoot)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            var doc = MeetingTranscriptDocument(
                id: id, title: "Ambient — x", createdAt: iso.string(from: Date().addingTimeInterval(-startAgo)),
                endedAt: iso.string(from: Date().addingTimeInterval(-endAgo)), captureMode: .singleMic,
                segments: [segment("S0", 0.5, 2, "some words here")])
            doc.isAmbient = true
            try MeetingStore.saveTranscript(doc, in: d)
        }
        try ambient("overlap", startAgo: 20 * 60, endAgo: 10 * 60)
        try ambient("old", startAgo: 50 * 60, endAgo: 40 * 60)
        let loops = tmpRoot.appendingPathComponent("loops.json")
        AmbientOpenLoopStore.save([
            AmbientOpenLoop(id: "l1", text: "I'll send it", withSpeaker: nil, sessionId: "overlap",
                            sessionTitle: "", timestampSeconds: 1, createdAt: iso.string(from: Date().addingTimeInterval(-3600)),
                            completed: false),
        ], to: loops)
        let ctx = tmpRoot.appendingPathComponent("recent.md")
        try "context".write(to: ctx, atomically: true, encoding: .utf8)
        let count = AmbientOfflineForget.run(
            window: .last15Minutes, root: tmpRoot, loopsURL: loops,
            cuesURL: tmpRoot.appendingPathComponent("cues.json"), agentContextURL: ctx)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(sessionDirs().map(\.lastPathComponent), ["old"])
        XCTAssertTrue(AmbientOpenLoopStore.load(from: loops).isEmpty, "loops of the forgotten session pruned")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ctx.path), "recent.md cleared")
    }

    // MARK: 5. Open loops stay dismissed

    func testDismissedOpenLoopsStayDismissedAcrossCommits() {
        let url = tmpRoot.appendingPathComponent("loops.json")
        var doc = MeetingTranscriptDocument(
            id: "amb-1", title: "Ambient", createdAt: "2026-12-09T10:00:00Z", captureMode: .singleMic,
            speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)],
            segments: [segment("YOU", 1, 4, "I'll send the revised pricing sheet tonight.")])
        let first = AmbientOpenLoopStore.ingest(document: doc, in: url)
        XCTAssertEqual(first.count, 1)
        let afterDismiss = AmbientOpenLoopStore.delete(id: first[0].id, in: url)
        XCTAssertTrue(afterDismiss.isEmpty)

        // The next slice commit re-extracts from the whole episode transcript.
        doc.segments.append(segment("YOU", 6, 9, "Let me check the deploy logs after lunch."))
        let second = AmbientOpenLoopStore.ingest(document: doc, in: url)
        XCTAssertEqual(second.map(\.text), ["Check the deploy logs after lunch"])
        XCTAssertFalse(second.contains { $0.text.lowercased().contains("pricing") }, "dismissed loop stays dismissed")

        // Forgetting the session clears its dismissed keys too.
        _ = AmbientOpenLoopStore.prune(sessionIds: ["amb-1"], in: url)
        XCTAssertTrue(AmbientOpenLoopStore.loadDismissedKeys(for: url).isEmpty)
    }

    func testOpenLoopStoreSerializesConcurrentWriters() {
        let url = tmpRoot.appendingPathComponent("loops.json")
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            let doc = MeetingTranscriptDocument(
                id: "amb-\(i)", title: "A", createdAt: "2026-12-09T10:00:00Z", captureMode: .singleMic,
                speakers: [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)],
                segments: [segment("YOU", 1, 4, "I'll send the invoice number \(i) today.")])
            AmbientOpenLoopStore.ingest(document: doc, in: url)
        }
        XCTAssertEqual(AmbientOpenLoopStore.load(from: url).count, 40, "no lost updates")
    }

    // MARK: 6. Agent context bridge

    func testAgentContextRespectsForgetAndExpires() throws {
        let url = tmpRoot.appendingPathComponent("recent.md")
        let now = Date()
        let iso = ISO8601DateFormatter()
        let doc = MeetingTranscriptDocument(
            id: "amb", title: "Ambient", createdAt: iso.string(from: now.addingTimeInterval(-30)),
            captureMode: .singleMic, segments: [segment("S0", 1, 5, "talking about the release")])
        AmbientAgentContextBridge.updateRecentContext(from: doc, now: now, to: url, shouldWrite: { false })
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "forgotten episode never rewrites recent.md")
        AmbientAgentContextBridge.updateRecentContext(from: doc, now: now, to: url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(AmbientAgentContextBridge.expireIfStale(now: now, at: url))
        XCTAssertTrue(AmbientAgentContextBridge.expireIfStale(now: now.addingTimeInterval(16 * 60), at: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: 7. Titles: precedence + early / final policy

    func testTitleSourcePrecedence() {
        let early = MeetingGeneratedTitle(title: "Release Planning", source: .early, wordCount: 50)
        var r = AmbientTitlePolicy.resolve(user: nil, generated: nil, current: "Ambient — Dec 9, 3:04 PM")
        XCTAssertEqual(r.source, .default)
        r = AmbientTitlePolicy.resolve(user: nil, generated: early, current: "Ambient — Dec 9, 3:04 PM")
        XCTAssertEqual(r.title, "Release Planning")
        XCTAssertEqual(r.source, .early)
        r = AmbientTitlePolicy.resolve(user: "My Title", generated: early, current: "Release Planning")
        XCTAssertEqual(r.title, "My Title")
        XCTAssertEqual(r.source, .user, "user > generated")
        r = AmbientTitlePolicy.resolve(user: "  ", generated: nil, current: "Kept Legacy Title")
        XCTAssertEqual(r.title, "Kept Legacy Title")
    }

    func testEarlyAndCloseTitlePolicy() {
        XCTAssertTrue(AmbientTitlePolicy.shouldRequestEarlyTitle(alreadyRequested: false, wordCount: 40, tier: .fast, dictating: false))
        XCTAssertTrue(AmbientTitlePolicy.shouldRequestEarlyTitle(alreadyRequested: false, wordCount: 90, tier: .balanced, dictating: false))
        XCTAssertFalse(AmbientTitlePolicy.shouldRequestEarlyTitle(alreadyRequested: false, wordCount: 39, tier: .fast, dictating: false))
        XCTAssertFalse(AmbientTitlePolicy.shouldRequestEarlyTitle(alreadyRequested: true, wordCount: 90, tier: .fast, dictating: false))
        XCTAssertFalse(AmbientTitlePolicy.shouldRequestEarlyTitle(alreadyRequested: false, wordCount: 90, tier: .saver, dictating: false))
        XCTAssertFalse(AmbientTitlePolicy.shouldRequestEarlyTitle(alreadyRequested: false, wordCount: 90, tier: .fast, dictating: true))

        let early = MeetingGeneratedTitle(title: "Release Planning", source: .early, wordCount: 50)
        let fin = MeetingGeneratedTitle(title: "Release Planning", source: .final, wordCount: 50)
        let placeholder = "Ambient — Dec 9, 3:04 PM"
        XCTAssertTrue(AmbientTitlePolicy.shouldGenerateAtClose(userTitle: nil, generated: nil, currentTitle: placeholder, wordCount: 20))
        XCTAssertFalse(AmbientTitlePolicy.shouldGenerateAtClose(userTitle: "Mine", generated: nil, currentTitle: placeholder, wordCount: 500))
        XCTAssertFalse(AmbientTitlePolicy.shouldGenerateAtClose(userTitle: nil, generated: early, currentTitle: "Release Planning", wordCount: 149))
        XCTAssertTrue(AmbientTitlePolicy.shouldGenerateAtClose(userTitle: nil, generated: early, currentTitle: "Release Planning", wordCount: 150), "refine when grown >= 3×")
        XCTAssertFalse(AmbientTitlePolicy.shouldGenerateAtClose(userTitle: nil, generated: fin, currentTitle: "Release Planning", wordCount: 5_000), "final titles are not refined")
    }

    func testGeneratedTitleNeverOverridesUserTitleOnDisk() throws {
        let id = "sess-1"
        let dir = MeetingStore.sessionDirectory(id: id, root: tmpRoot)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var doc = MeetingTranscriptDocument(id: id, title: "Ambient — Dec 9, 3:04 PM", createdAt: "2026-12-09T10:00:00Z")
        doc.isAmbient = true
        try MeetingStore.saveTranscript(doc, in: dir)

        let g = MeetingGeneratedTitle(title: "Pricing Sheet Review", source: .final, wordCount: 80)
        var out = try XCTUnwrap(MeetingStore.applyGeneratedTitle(g, id: id, root: tmpRoot))
        XCTAssertEqual(out.title, "Pricing Sheet Review")
        XCTAssertEqual(out.titleSource, .final)
        XCTAssertNil(MeetingStore.loadTitleOverride(in: dir), "generated titles never write title.txt")

        _ = try MeetingStore.renameTitle(id: id, title: "Dinner Plans", root: tmpRoot)
        out = try XCTUnwrap(MeetingStore.applyGeneratedTitle(
            MeetingGeneratedTitle(title: "Something Else", source: .final, wordCount: 200), id: id, root: tmpRoot))
        XCTAssertEqual(out.title, "Dinner Plans")
        XCTAssertEqual(out.titleSource, .user)
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.titleSource, .user)
    }

    func testEarlyTitleFiresOncePerEpisodeAndSidecarWinsOnCommit() throws {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        controller.sliceTranscriberOverride = { _, slice in
            self.sliceDoc([self.segment("S0", 0.2, 3.8, self.words(25, prefix: "s\(slice.index)w"))])
        }
        var earlyDocs: [MeetingTranscriptDocument] = []
        controller.onEpisodeEarlyTitle = { doc in earlyDocs.append(doc) }
        controller.applyConfig(ambientConfig())
        waitUntil(10, "enabled") { controller.snapshot.isEnabled }

        controller.ingestSealedSliceForTesting(makeSlice(index: 0, startSec: 0, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(earlyDocs.isEmpty, "25 words < 40")

        controller.ingestSealedSliceForTesting(makeSlice(index: 1, startSec: 5, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        waitUntil(10, "early title") { earlyDocs.count == 1 }

        controller.ingestSealedSliceForTesting(makeSlice(index: 2, startSec: 10, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(earlyDocs.count, 1, "once per episode")

        let dir = try XCTUnwrap(sessionDirs().first)
        let sid = dir.lastPathComponent
        let applied = expectation(description: "title applied")
        controller.applyGeneratedTitle(sessionId: sid, title: "Deploy Logs Follow-Up", source: .early, wordCount: 50) { doc in
            XCTAssertEqual(doc?.title, "Deploy Logs Follow-Up")
            XCTAssertEqual(doc?.titleSource, .early)
            applied.fulfill()
        }
        wait(for: [applied], timeout: 10)

        // A later commit keeps the generated title; a user title then wins.
        controller.ingestSealedSliceForTesting(makeSlice(index: 3, startSec: 15, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.title, "Deploy Logs Follow-Up")
        MeetingStore.saveTitleOverride("Dinner Chat", in: dir)
        controller.ingestSealedSliceForTesting(makeSlice(index: 4, startSec: 20, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        let final = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(final.title, "Dinner Chat")
        XCTAssertEqual(final.titleSource, .user)
    }

    // MARK: 8. Misc pure pieces

    func testSystemTapBackoff() {
        XCTAssertEqual(AmbientRecordingController.nextTapBackoff(previous: 0, openSeconds: 40), 10)
        XCTAssertEqual(AmbientRecordingController.nextTapBackoff(previous: 10, openSeconds: 40), 20)
        XCTAssertEqual(AmbientRecordingController.nextTapBackoff(previous: 160, openSeconds: 40), 160)
        XCTAssertEqual(AmbientRecordingController.nextTapBackoff(previous: 80, openSeconds: 300), 0, "a long-lived tap resets backoff")
        XCTAssertEqual(AmbientRecordingController.systemTapIdleSeconds, 35)
    }

    func testSpeakerSummaryShowsExplicitCount() {
        func info(_ id: String, _ name: String, unnamed: Bool = false) -> AmbientSpeakerInfo {
            AmbientSpeakerInfo(id: id, name: name, isUnnamed: unnamed, isYou: false, seconds: 5, index: 0, hasEmbedding: false)
        }
        let one = AmbientSpeakerSummary.plan([info("a", "Pooja")])
        XCTAssertNil(one.countLabel)
        XCTAssertEqual(one.shown.count, 1)
        let oneUnnamed = AmbientSpeakerSummary.plan([info("a", "Speaker 1", unnamed: true)])
        XCTAssertEqual(oneUnnamed.countLabel, "1 speaker")
        let three = AmbientSpeakerSummary.plan([info("a", "Pooja"), info("b", "Speaker 3", unnamed: true), info("c", "You")])
        XCTAssertEqual(three.countLabel, "3 speakers")
        XCTAssertEqual(three.shown.map(\.name), ["Pooja", "Speaker 3", "You"])
        XCTAssertEqual(three.overflow, 0)
        let four = AmbientSpeakerSummary.plan([info("a", "Raj"), info("b", "Bishal"), info("c", "Speaker 3", unnamed: true), info("d", "You")])
        XCTAssertEqual(four.countLabel, "4 speakers")
        XCTAssertEqual(four.shown.map(\.name), ["Raj", "Bishal"])
        XCTAssertEqual(four.overflow, 2)
    }

    func testIdleTimeoutLineReader() throws {
        let pipe = Pipe()
        var reader = IdleTimeoutLineReader(fd: pipe.fileHandleForReading.fileDescriptor)
        XCTAssertEqual(reader.nextLine(timeoutSeconds: 0.05), .timeout, "idle stdin returns instead of blocking")
        try pipe.fileHandleForWriting.write(contentsOf: Data("one\ntwo\npartial".utf8))
        XCTAssertEqual(reader.nextLine(timeoutSeconds: 1), .line("one"))
        XCTAssertEqual(reader.nextLine(timeoutSeconds: 1), .line("two"))
        try pipe.fileHandleForWriting.close()
        XCTAssertEqual(reader.nextLine(timeoutSeconds: 1), .line("partial"))
        XCTAssertEqual(reader.nextLine(timeoutSeconds: 1), .eof)
    }

    func testMoodMergeTouchesOnlyMoodFields() {
        var latest = MeetingTranscriptDocument(
            id: "m", title: "Renamed While Scanning", createdAt: "", captureMode: .singleMic,
            segments: [segment("S0", 0, 2, "hello"), segment("S1", 2, 4, "there")])
        latest.speakerRenames = ["S0": "Pooja"]
        latest.isPinned = true
        var annotated = latest.segments
        annotated[0].emotion = "happy"
        annotated[0].emotionScore = 0.9
        annotated[1].text = "stale text from the old copy"
        let merged = MeetingEmotionMerge.mergeMood(from: annotated, into: latest)
        XCTAssertEqual(merged.segments[0].emotion, "happy")
        XCTAssertEqual(merged.segments[0].emotionScore, 0.9)
        XCTAssertEqual(merged.segments[1].text, "there", "non-mood fields come from the latest transcript")
        XCTAssertEqual(merged.title, "Renamed While Scanning")
        XCTAssertEqual(merged.speakerRenames, ["S0": "Pooja"])
        XCTAssertTrue(merged.isPinned)
    }

    func testShortSpeakerAttachesOnClearMatchButNeedsStrongerMatchWhenAmbiguous() {
        // A 2 s far-field clip at cosine ~0.59 (>= 0.56) with one clear candidate joins that
        // speaker instead of minting an orphan; an ambiguous one (runner-up within 0.08) still
        // needs the stronger 0.62 bar.
        func unit(_ a: Float, _ b: Float, _ c: Float = 0) -> [Float] {
            var v = [Float](repeating: 0, count: 8); v[0] = a; v[1] = b; v[2] = c
            return SpeakerVoiceprintStore.normalize(v)
        }
        func doc(_ spks: [(String, [Float], Double)]) -> MeetingTranscriptDocument {
            var t = 0.0
            var speakers: [MeetingSpeaker] = []
            var segs: [MeetingSegment] = []
            for (id, emb, seconds) in spks {
                var spk = MeetingSpeaker(id: id, displayName: id)
                spk.embedding = emb
                spk.totalSpeakingSeconds = seconds
                speakers.append(spk)
                segs.append(segment(id, t, t + seconds, "some words spoken here"))
                t += seconds + 1
            }
            return MeetingTranscriptDocument(
                id: "s", title: "s", createdAt: "", captureMode: .singleMic, speakers: speakers, segments: segs)
        }
        let base = unit(1, 0)
        let near = unit(0.59, Float((1 - 0.59 * 0.59).squareRoot()))

        let clear = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        clear.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 20, overlapPrefixSeconds: 0,
                          doc: doc([("A", base, 15)]))
        let short = clear.ingestSlice(sliceIndex: 1, sliceStartSeconds: 60, sliceEndSeconds: 62, overlapPrefixSeconds: 0,
                                      doc: doc([("B", near, 2)]))
        XCTAssertEqual(short["B"], "SPEAKER_00", "clear short match attaches at the normal 0.56 bar")
        XCTAssertEqual(clear.canonical.count, 1)

        // Two existing speakers the short clip resembles almost equally: stays separate.
        let other = unit(0.0, 0.0, 1.0)
        let ambiguousNear = unit(0.59, Float((1 - 0.59 * 0.59 - 0.55 * 0.55).squareRoot()), 0.55)
        let amb = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        amb.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 40, overlapPrefixSeconds: 0,
                        doc: doc([("A", base, 15), ("C", other, 15)]))
        let ambMap = amb.ingestSlice(sliceIndex: 1, sliceStartSeconds: 60, sliceEndSeconds: 62, overlapPrefixSeconds: 0,
                                     doc: doc([("B", ambiguousNear, 2)]))
        XCTAssertEqual(amb.canonical.count, 3, "an ambiguous short clip below 0.62 mints a new speaker")
        XCTAssertNotEqual(ambMap["B"], "SPEAKER_00")
        XCTAssertNotEqual(ambMap["B"], "SPEAKER_01")

        let long = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        long.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 20, overlapPrefixSeconds: 0,
                         doc: doc([("A", base, 15)]))
        let merged = long.ingestSlice(sliceIndex: 1, sliceStartSeconds: 60, sliceEndSeconds: 70, overlapPrefixSeconds: 0,
                                      doc: doc([("B", near, 10)]))
        XCTAssertEqual(long.canonical.count, 1, "a 10 s speaker at 0.59 still matches (>= 0.56)")
        XCTAssertEqual(merged["B"], "SPEAKER_00")
    }
}
