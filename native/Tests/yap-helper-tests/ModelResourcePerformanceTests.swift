import FluidAudio
import Foundation
import XCTest

@testable import yap_helper

/// Dictation-first scheduling, bounded Ambient audio, silence gating, idle model reclamation and
/// tail-only history edits.
final class ModelResourcePerformanceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-perf-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        @discardableResult func increment() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("timed out waiting for \(what)")
    }

    // MARK: - Dictation priority

    func testWaiterRunsOnlyAfterTheTakeEndsAndTheMacSettles() async {
        let priority = DictationPriority()
        priority.setActive(true)
        let done = Counter()
        let waiter = Task { () -> TimeInterval in
            await priority.waitUntilIdle(settle: 0.2)
            done.increment()
            return ProcessInfo.processInfo.systemUptime
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(done.count, 0, "a take is in flight")
        let ended = ProcessInfo.processInfo.systemUptime
        priority.setActive(false)
        let ran = await waiter.value
        XCTAssertGreaterThanOrEqual(ran - ended, 0.19)
    }

    func testANewTakeWithinTheSettleTimeKeepsTheWaiterWaiting() async {
        let priority = DictationPriority()
        priority.setActive(true)
        let done = Counter()
        let waiter = Task { await priority.waitUntilIdle(settle: 0.4); done.increment() }
        priority.setActive(false)
        try? await Task.sleep(nanoseconds: 50_000_000)
        priority.setActive(true)
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(done.count, 0)
        priority.setActive(false)
        await waiter.value
        XCTAssertEqual(done.count, 1)
    }

    func testWaitEndsOnTimeoutAndOnCancellation() async {
        let priority = DictationPriority()
        priority.setActive(true)
        let timedOut = await priority.waitUntilIdle(settle: 0, maxWait: 0.05)
        XCTAssertFalse(timedOut)
        let cancelled = Task { await priority.waitUntilIdle(settle: 0) }
        try? await Task.sleep(nanoseconds: 30_000_000)
        cancelled.cancel()
        let value = await cancelled.value
        XCTAssertFalse(value)
    }

    func testATakeCancelsBackgroundWorkWhichRunsAgainAfterwards() async {
        let priority = DictationPriority()
        let starts = Counter()
        let cancellations = Counter()
        let work = Task {
            await priority.runWhenIdle(settle: 0.02) { () -> String? in
                guard starts.increment() == 1 else { return "answer" }
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { cancellations.increment() }
                return nil
            }
        }
        while starts.count == 0 { try? await Task.sleep(nanoseconds: 2_000_000) }
        priority.setActive(true)
        while cancellations.count == 0 { try? await Task.sleep(nanoseconds: 2_000_000) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(starts.count, 1, "not asked again while the take is in flight")
        priority.setActive(false)
        let answer = await work.value
        XCTAssertEqual(answer, "answer")
        XCTAssertEqual(starts.count, 2)
    }

    func testBackgroundWorkThatFailsOnItsOwnIsNotRepeated() async {
        let starts = Counter()
        let answer = await DictationPriority().runWhenIdle(settle: 0) { () -> String? in
            starts.increment()
            return nil
        }
        XCTAssertNil(answer)
        XCTAssertEqual(starts.count, 1)
    }

    func testBackgroundWorkGivesUpWhenItMayNotWaitAnyLonger() async {
        let priority = DictationPriority()
        priority.setActive(true)
        let starts = Counter()
        let answer = await priority.runWhenIdle(settle: 0, maxWait: 0.05) { () -> String? in
            starts.increment()
            return "late"
        }
        XCTAssertNil(answer)
        XCTAssertEqual(starts.count, 0)
    }

    private func isStopped(_ process: Process) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process.processIdentifier, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status == UInt32(SSTOP)
    }

    private func launchSleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        return process
    }

    func testHeldProcessStopsForTheTakeAndRunsAgainAfterIt() throws {
        let priority = DictationPriority()
        let process = try launchSleeper()
        defer { process.terminate() }
        let hold = priority.hold(process)
        XCTAssertFalse(isStopped(process))
        priority.setActive(true)
        waitUntil("stopped") { isStopped(process) }
        priority.setActive(false)
        waitUntil("continued") { !isStopped(process) }

        // One adopted mid-take starts out stopped, and releasing it lets it go.
        priority.release(hold)
        priority.setActive(true)
        XCTAssertFalse(isStopped(process), "released: takes no longer touch it")
        let second = priority.hold(process)
        waitUntil("stopped mid-take") { isStopped(process) }
        priority.release(second)
        waitUntil("released") { !isStopped(process) }
    }

    func testALongTakeCannotHoldAProcessForever() throws {
        let priority = DictationPriority(holdLimitSeconds: 0.3)
        let process = try launchSleeper()
        defer { process.terminate() }
        let hold = priority.hold(process)
        priority.setActive(true)
        waitUntil("stopped") { isStopped(process) }
        waitUntil("watchdog", timeout: 5) { !isStopped(process) }
        XCTAssertTrue(priority.isActive)
        priority.release(hold)
    }

    func testAHeldProcessCanBeTerminatedAtQuit() throws {
        let priority = DictationPriority()
        let process = try launchSleeper()
        _ = priority.hold(process)
        priority.setActive(true)
        waitUntil("stopped") { isStopped(process) }
        priority.continueHeldProcesses()
        process.terminate()
        waitUntil("exit", timeout: 5) { !process.isRunning }
    }

    func testMoodScanYieldsToATakeButNotToARecording() {
        XCTAssertEqual(MoodScanScheduler.decide(
            imageGenerating: false, ambientFinalizing: false, recordingOrDictating: true, takeInFlight: true), .yield)
        XCTAssertEqual(MoodScanScheduler.decide(
            imageGenerating: false, ambientFinalizing: false, recordingOrDictating: true, takeInFlight: false), .offANE)
    }

    // MARK: - Live caption worker

    func testHotkeyNeverWaitsForACaptionPassInProgress() {
        let client = MeetingPreviewWorkerClient()
        client.launchOverrideForTesting = (
            "/bin/sh", ["-c", "while read -r line; do sleep 1; echo '{\"text\":\"ok\"}'; done"])
        let replied = expectation(description: "reply")
        let answer = Counter()
        DispatchQueue.global().async {
            if client.transcribe(samples16k: [Float](repeating: 0.1, count: 16_000)) == "ok" { answer.increment() }
            replied.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.4)
        let started = Date()
        client.setSuspended(true)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2, "was the rest of the pass, over a second")
        client.setSuspended(false)
        wait(for: [replied], timeout: 10)
        XCTAssertEqual(answer.count, 1, "the interrupted pass still completes")
        client.stop()
    }

    func testNoCaptionPassStartsDuringATake() {
        let client = MeetingPreviewWorkerClient()
        client.launchOverrideForTesting = ("/bin/sh", ["-c", "while read -r line; do echo '{\"text\":\"ok\"}'; done"])
        defer { client.stop() }
        let audio = [Float](repeating: 0.1, count: 16_000)
        client.setSuspended(true)
        XCTAssertNil(client.transcribe(samples16k: audio))
        client.setSuspended(false)
        XCTAssertEqual(client.transcribe(samples16k: audio), "ok")
    }

    func testStoppingMidPassReturnsPromptlyAndEndsTheRequest() {
        let client = MeetingPreviewWorkerClient()
        client.launchOverrideForTesting = ("/bin/sh", ["-c", "read -r line; exec sleep 30"])
        let ended = expectation(description: "request ended")
        DispatchQueue.global().async {
            XCTAssertNil(client.transcribe(samples16k: [Float](repeating: 0.1, count: 16_000)))
            ended.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.4)
        let started = Date()
        client.stop()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2)
        wait(for: [ended], timeout: 5)
    }

    func testReplyReaderJoinsBlocksAndStopsAtEOF() {
        let pipe = Pipe()
        let long = String(repeating: "x", count: 200_000)
        DispatchQueue.global().async {
            pipe.fileHandleForWriting.write(Data((long + "\n").utf8))
            pipe.fileHandleForWriting.closeFile()
        }
        let fd = pipe.fileHandleForReading.fileDescriptor
        XCTAssertEqual(MeetingPreviewWorkerClient.readLine(from: fd)?.count, 200_000)
        XCTAssertNil(MeetingPreviewWorkerClient.readLine(from: fd))
    }

    // MARK: - Silence

    func testSilenceGateDecodesUntilTheFlushThenOnlyWhenSoundReturns() {
        var gate = LiveSilenceGate()
        let silent = [Float](repeating: 0.0005, count: 24_000)
        let quietSpeech = [Float](repeating: 0.004, count: 24_000)
        XCTAssertTrue(gate.shouldDecode(chunk: quietSpeech, trailingSilence: 0, flushSeconds: 0.6))
        XCTAssertTrue(gate.shouldDecode(chunk: silent, trailingSilence: 0.4, flushSeconds: 0.6), "too soon to flush")
        XCTAssertTrue(gate.shouldDecode(chunk: silent, trailingSilence: 1.2, flushSeconds: 0.6), "the flushing pass")
        XCTAssertFalse(gate.shouldDecode(chunk: silent, trailingSilence: 1.2, flushSeconds: 0.6))
        XCTAssertTrue(gate.shouldDecode(chunk: quietSpeech, trailingSilence: 1.2, flushSeconds: 0.6),
                      "below the speech threshold, but not silence")
        XCTAssertTrue(gate.shouldDecode(chunk: silent, trailingSilence: 1.2, flushSeconds: 0.6), "flushes again")
        XCTAssertFalse(gate.shouldDecode(chunk: silent, trailingSilence: 1.2, flushSeconds: 0.6))
    }

    /// Five silent minutes at one 1.5 s chunk each: 200 ASR passes per channel before, 1 now.
    func testSilentMeetingRunsOneASRPassPerChannel() async {
        for mode in [MeetingCaptureMode.singleMic, .dualChannel] {
            let engine = LiveMeetingPreviewEngine(
                config: .init(captureMode: mode, enableDiarization: false, enableVoiceID: false),
                asrManager: AsrManager(config: .default), nemotronModels: nil, embedManager: nil)
            var passes = 0
            for i in 0..<200 {
                let reply = await engine.ingest(
                    channel: .mic, samples16k: [Float](repeating: 0.0005, count: 24_000),
                    chunkStartSeconds: Double(i) * 1.5)
                if reply.asrMs > 0 { passes += 1 }
            }
            XCTAssertEqual(passes, 1, "\(mode)")
        }
    }

    func testSkippingSilenceOnlyMovesTheCommitFrontierForward() {
        let tracker = LiveASRCommitTracker()
        tracker.skipSilence(to: 160_000)
        XCTAssertEqual(tracker.commitFrontierSample, 160_000)
        tracker.skipSilence(to: 80_000)
        XCTAssertEqual(tracker.commitFrontierSample, 160_000)
        XCTAssertEqual(tracker.decodeWindowRange(currentEndSample: 184_000).start, 120_000)
    }

    // MARK: - Ambient queue

    private func controller(
        inputs: @escaping () -> AmbientResourceGovernor.Inputs = { AmbientResourceGovernor.Inputs() }
    ) -> AmbientRecordingController {
        var storage = AmbientRecordingController.Storage(
            meetingsRoot: root.appendingPathComponent("Meetings", isDirectory: true),
            cuesURL: root.appendingPathComponent("cues.json"),
            loopsURL: root.appendingPathComponent("loops.json"),
            mediaRoot: root.appendingPathComponent("media", isDirectory: true),
            homeCoversDir: root.appendingPathComponent("covers", isDirectory: true),
            agentContextURL: root.appendingPathComponent("recent.md"))
        storage.parkingRoot = root
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage)
        controller.resourceInputsProvider = inputs
        var config = Config()
        config.ambientEnabled = true
        config.paused = false
        config.ambientRoomAlerts = false
        config.ambientExtractOpenLoops = false
        config.ambientAgentContext = false
        config.meetingEmotionHeatmap = false
        config.ambientEncryptWithSecureEnclave = false
        controller.applyConfig(config)
        waitUntil("enabled") { controller.snapshot.isEnabled }
        return controller
    }

    private func slice(_ index: Int, seconds: Int, secondary: Bool = false) -> SealedAudioSlice {
        let samples = (0..<(seconds * 16_000)).map { 0.2 * sinf(Float($0 % 16_000) * 0.05 + Float(index)) }
        return SealedAudioSlice(
            index: index, episodeIndex: 0, startSeconds: Double(index * seconds),
            endSeconds: Double((index + 1) * seconds), overlapPrefixSeconds: 0, trigger: .silence,
            confirmedSpeechSeconds: Double(seconds), primarySamples: samples,
            secondaryMicSamples: secondary ? samples.map { -$0 } : nil,
            startSample: Int64(index * seconds * 16_000), endSample: Int64((index + 1) * seconds * 16_000))
    }

    private func pcm16(_ samples: [Float]) -> [Int16] {
        samples.map { Int16((max(-1, min(1, $0)) * 32767).rounded()) }
    }

    private func parkedFiles() -> [String] {
        (try? FileManager.default.contentsOfDirectory(
            atPath: AmbientParkedAudio.directory(in: root).path)) ?? []
    }

    func testDeferredAmbientAudioStaysBoundedInRAMAndComesBackExact() {
        nonisolated(unsafe) var inputs = AmbientResourceGovernor.Inputs(lowPowerMode: true)
        let controller = controller { inputs }
        defer { controller.stop() }
        let heard = NSLock()
        nonisolated(unsafe) var finalized: [Int: [Int16]] = [:]
        controller.sliceFinalizerOverride = { slice in
            heard.lock(); finalized[slice.index] = self.pcm16(slice.primarySamples); heard.unlock()
            return .discarded(words: 0)
        }
        // 40 minutes of queued speech.
        let slices = (0..<8).map { slice($0, seconds: 300) }
        for s in slices { controller.ingestSealedSliceForTesting(s) }
        waitUntil("parked", timeout: 60) { controller.queuedAudioForTesting().parked == 6 }
        let queued = controller.queuedAudioForTesting()
        XCTAssertLessThanOrEqual(queued.secondsInRAM, AmbientRecordingController.maxQueuedAudioSecondsInRAM)
        XCTAssertEqual(parkedFiles().count, 6)

        inputs.lowPowerMode = false
        _ = controller.evaluateResourceTierForTesting(now: Date())
        _ = controller.evaluateResourceTierForTesting(now: Date().addingTimeInterval(61))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting(timeout: 60))
        heard.lock()
        for s in slices { XCTAssertEqual(finalized[s.index], pcm16(s.primarySamples), "slice \(s.index)") }
        heard.unlock()
        waitUntil("files removed") { parkedFiles().isEmpty }
    }

    func testForgettingErasesParkedAudio() {
        let controller = controller { AmbientResourceGovernor.Inputs(lowPowerMode: true) }
        defer { controller.stop() }
        for i in 0..<4 { controller.ingestSealedSliceForTesting(slice(i, seconds: 300)) }
        waitUntil("parked", timeout: 60) { controller.queuedAudioForTesting().parked == 2 }
        let forgotten = expectation(description: "forgotten")
        controller.forget(.currentEpisode) { _ in forgotten.fulfill() }
        wait(for: [forgotten], timeout: 10)
        waitUntil("files removed") { parkedFiles().isEmpty }
        XCTAssertEqual(controller.snapshot.pendingSlicesCount, 0)
    }

    func testCatchUpStillHearsParkedAudio() {
        let controller = controller { AmbientResourceGovernor.Inputs(lowPowerMode: true) }
        defer { controller.stop() }
        for i in 0..<4 { controller.ingestSealedSliceForTesting(slice(i, seconds: 300)) }
        waitUntil("parked", timeout: 60) { controller.queuedAudioForTesting().parked == 2 }
        // Far enough back to need the third and fourth slices, both parked.
        let tail = controller.liveAudioTailForCatchUp(maxTailSeconds: 3600)
        XCTAssertEqual(tail?.totalSeconds ?? 0, 1200, accuracy: 1)
    }

    func testSealedSliceWaitsForTheTakeToEnd() {
        let controller = controller()
        defer { controller.stop() }
        let finalized = Counter()
        controller.sliceFinalizerOverride = { _ in finalized.increment(); return .discarded(words: 0) }
        controller.setDictationOrTTSActive(true)
        controller.ingestSealedSliceForTesting(slice(0, seconds: 3))
        waitUntil("queued") { controller.snapshot.pendingSlicesCount == 1 }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(finalized.count, 0, "no finalizer starts during a take")
        controller.setDictationOrTTSActive(false)
        waitUntil("finalized") { finalized.count == 1 }
    }

    // MARK: - Parked audio

    func testParkedAudioIsSealedPrivateAndExact() throws {
        let primary = slice(1, seconds: 2).primarySamples
        let secondary = primary.map { $0 * -0.5 }
        var parked = AmbientParkedAudio(primary: primary, secondary: secondary, root: root)
        let url = try XCTUnwrap(parked?.url)
        let onDisk = try Data(contentsOf: url)
        let plain = pcm16(primary).prefix(64).withUnsafeBytes { Data($0) }
        XCTAssertNil(onDisk.range(of: plain), "no readable audio on disk")
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.int16Value, 0o600)
        let loaded = try XCTUnwrap(parked?.load())
        XCTAssertEqual(pcm16(loaded.primary), pcm16(primary))
        XCTAssertEqual(loaded.secondary.map(pcm16), pcm16(secondary))

        var tampered = onDisk
        tampered[tampered.count / 2] ^= 1
        try tampered.write(to: url)
        XCTAssertNil(parked?.load(), "changed audio is refused, not played back")
        parked = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testQueuedAudioIsKeptWhereMacOSDoesNotCleanUpButNeverThereUnderTest() {
        let storage = AmbientRecordingController.Storage()
        XCTAssertEqual(storage.parkingRoot, Paths.support)
        let safe = AmbientRecordingController.testSafeStorage(storage, underTest: true)
        XCTAssertNotEqual(safe.parkingRoot, Paths.support)
    }

    func testSweepRemovesOnlyWhatDeadProcessesLeft() throws {
        let process = try launchSleeper()
        let dead = AmbientParkedAudio.directory(in: root, pid: process.processIdentifier)
        try FileManager.default.createDirectory(at: dead, withIntermediateDirectories: true)
        AmbientParkedAudio.sweepLeftovers(in: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dead.path), "its owner is alive")
        process.terminate()
        process.waitUntilExit()
        let mine = AmbientParkedAudio(primary: [0.1], secondary: nil, root: root)
        AmbientParkedAudio.sweepLeftovers(in: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dead.path))
        XCTAssertNotNil(mine?.load())
    }

    func testFreeSpaceIsBelievedWhenThePurgeServiceReportsNothing() {
        XCTAssertEqual(AmbientEpisodeSpool.usableCapacity(important: 0, free: 70_000), 70_000)
        XCTAssertEqual(AmbientEpisodeSpool.usableCapacity(important: 90_000, free: 70_000), 90_000)
        XCTAssertEqual(AmbientEpisodeSpool.usableCapacity(important: 0, free: 0), 0)
        XCTAssertEqual(AmbientEpisodeSpool.usableCapacity(important: 5, free: nil), 5)
        XCTAssertNil(AmbientEpisodeSpool.usableCapacity(important: nil, free: nil))
    }

    // MARK: - Idle models

    func testMemoryPressureReclaimsIdleModelsAfterTheTake() async {
        let priority = DictationPriority()
        let evicted = Counter()
        let reclaimer = IdleModelReclaimer(
            evictions: [{ evicted.increment() }, { evicted.increment() }], priority: priority)
        priority.setActive(true)
        let reclaim = Task { await reclaimer.reclaim() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(evicted.count, 0)
        priority.setActive(false)
        await reclaim.value
        XCTAssertEqual(evicted.count, 2)
    }

    // MARK: - Retention and history

    func testRetentionDecodesNoTranscriptWhenNothingCanBeEvicted() throws {
        for i in 0..<3 {
            let dir = root.appendingPathComponent("s\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var doc = MeetingTranscriptDocument(
                id: "s\(i)", title: "t", createdAt: "2026-12-0\(i + 1)T10:00:00Z", captureMode: .singleMic,
                speakers: [], segments: [])
            doc.status = .completed
            doc.isPinned = i == 0
            try MeetingStore.saveTranscript(doc, in: dir)
            try Data(count: 200_000).write(to: dir.appendingPathComponent("audio.m4a"))
        }
        func hasAudio(_ i: Int) -> Bool {
            FileManager.default.fileExists(atPath: root.appendingPathComponent("s\(i)/audio.m4a").path)
        }
        XCTAssertEqual(MeetingRetentionManager.enforcePolicy(budgetBytes: 10_000_000, root: root), 0)
        // Over budget: the oldest is pinned, so the next oldest goes, and only that one.
        XCTAssertEqual(MeetingRetentionManager.enforcePolicy(budgetBytes: 500_000, root: root), 1)
        XCTAssertEqual([hasAudio(0), hasAudio(1), hasAudio(2)], [true, false, true])
    }

    private func historyFile(lines: Int) throws -> URL {
        let url = root.appendingPathComponent("history.jsonl")
        let body = (0..<lines).map { i in
            #"{"at":"2026-01-01T00:00:00Z","delivery":"pasted","text":"entry \#(i) \#(String(repeating: "x", count: 300))"}"#
        }
        try Data((body.joined(separator: "\n") + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    func testTaggingATakeChangesOnlyItsLine() throws {
        let url = try historyFile(lines: 2_000)
        let at = History.append(text: "tagged", raw: nil, audioSeconds: 1, transcribeMs: 1, delivery: "pasted", to: url)
        _ = History.append(text: "newer é", raw: nil, audioSeconds: 1, transcribeMs: 1, delivery: "pasted", to: url)
        let before = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        History.updateTags(at: at, text: "tagged", emotion: "happy", score: 0.5, isYou: true, in: url)
        let after = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(after.count, 2_002)
        XCTAssertEqual(Array(after[..<2_000]), Array(before[..<2_000]))
        XCTAssertEqual(after[2_001], before[2_001])
        XCTAssertTrue(after[2_000].contains(#""emotion":"happy""#))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.int16Value, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["history.jsonl"])
    }

    func testAnOldLineBeyondTheTailIsStillFound() throws {
        let url = try historyFile(lines: 3_000)
        let text = "entry 0 " + String(repeating: "x", count: 300)
        History.updateTags(at: "2026-01-01T00:00:00Z", text: text, emotion: "sad", in: url)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 3_000)
        XCTAssertTrue(lines[0].contains(#""emotion":"sad""#))
        XCTAssertFalse(lines[1].contains("emotion"))
    }

    func testASymlinkedHistoryIsReplacedAtomicallyWhereItLives() throws {
        let real = try historyFile(lines: 3)
        let link = root.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let at = History.append(text: "linked", raw: nil, audioSeconds: 1, transcribeMs: 1, delivery: "pasted", to: link)
        let reader = try FileHandle(forReadingFrom: real)
        defer { try? reader.close() }
        let before = try Data(contentsOf: real)
        History.updateTags(at: at, text: "linked", emotion: "happy", in: link)
        XCTAssertEqual(try reader.readToEnd(), before, "the file a reader has open is never edited in place")
        XCTAssertEqual(History.entries(from: real).first?.emotion, "happy")
        XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: link.path))
    }

    func testRemovingAClipShortensTheLine() throws {
        let url = try historyFile(lines: 3)
        let at = History.append(
            text: "clip", raw: nil, audioSeconds: 1, transcribeMs: 1, delivery: "pasted",
            audioFile: DictationAudioStore.newFilename(), to: url)
        History.setAudioFile(nil, at: at, text: "clip", in: url)
        let entries = History.entries(from: url)
        XCTAssertEqual(entries.count, 4)
        XCTAssertNil(entries.first?.audioFile)
    }
}
