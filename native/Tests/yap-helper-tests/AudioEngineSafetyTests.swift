import AVFoundation
import XCTest
import YapObjCBridge

@testable import yap_helper

/// What ended Yap when a headset changed route: an exception from AVFAudio that Swift cannot catch,
/// and an engine let go of while AVFAudio still had a call on its way to it. No microphone is used.
final class AudioEngineSafetyTests: XCTestCase {
    // MARK: Exceptions

    func testAnExceptionBecomesAnError() throws {
        var error: NSError?
        let ran = YapTryObjC(
            { NSException(name: .invalidArgumentException, reason: "format mismatch", userInfo: nil).raise() }, &error)
        XCTAssertFalse(ran)
        XCTAssertEqual(error?.domain, YapObjCExceptionDomain)
        XCTAssertEqual(error?.localizedDescription, "format mismatch")
        XCTAssertEqual(error?.userInfo[YapObjCExceptionNameKey] as? String, "NSInvalidArgumentException")

        XCTAssertThrowsError(
            try catchingAudioException { NSException(name: .genericException, reason: nil, userInfo: nil).raise() }
        ) { XCTAssertEqual($0 as? AudioTapError, .refused("NSGenericException")) }
    }

    func testABlockThatRaisesNothingRunsOnceAndLeavesNoError() throws {
        var runs = 0
        var error: NSError?
        XCTAssertTrue(YapTryObjC({ runs += 1 }, &error))
        XCTAssertNil(error)
        try catchingAudioException { runs += 1 }
        XCTAssertEqual(runs, 2)
    }

    // MARK: Taps

    private func format(_ rate: Double, _ channels: AVAudioChannelCount = 1) throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
    }

    /// An engine that renders into memory, with a player in it.
    private func offlineEngine() throws -> (engine: AVAudioEngine, player: AVAudioPlayerNode) {
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format(48_000), maximumFrameCount: 1024)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: try format(48_000))
        return (engine, player)
    }

    func testATapWithTheWrongFormatIsAnErrorAndNotTheEndOfYap() throws {
        let (engine, player) = try offlineEngine()
        // While it runs, as when the route changes under it: AVFAudio raises for this one.
        try safeStart(engine)
        XCTAssertThrowsError(
            try safeInstallTap(on: player, bufferSize: 1024, format: try format(16_000)) { _, _ in }
        ) { error in
            guard case .refused(let reason)? = error as? AudioTapError else { return XCTFail("\(error)") }
            XCTAssertFalse(reason.isEmpty)
        }
        // Nothing is left behind that the next one would trip over.
        try safeInstallTap(on: player, bufferSize: 1024, format: try format(48_000)) { _, _ in }
        engine.stop()
    }

    func testATapReplacesOneThatIsThere() throws {
        let (engine, player) = try offlineEngine()
        let right = try format(48_000)
        player.installTap(onBus: 0, bufferSize: 1024, format: right) { _, _ in }
        // What AVFAudio makes of a second one.
        XCTAssertThrowsError(
            try catchingAudioException { player.installTap(onBus: 0, bufferSize: 1024, format: right) { _, _ in } })
        try safeInstallTap(on: player, bufferSize: 1024, format: right) { _, _ in }
        safeRemoveTap(on: player)
        safeRemoveTap(on: player)
        withExtendedLifetime(engine) {}
    }

    /// The device went away, or has not settled: 0 Hz, no channels.
    func testAFormatThatIsNoneIsTurnedAwayBeforeAVFAudioSeesIt() throws {
        var none = AudioStreamBasicDescription()
        none.mFormatID = kAudioFormatLinearPCM
        none.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved
        none.mBitsPerChannel = 32
        none.mFramesPerPacket = 1
        none.mBytesPerFrame = 4
        none.mBytesPerPacket = 4
        none.mChannelsPerFrame = 1
        let broken = try XCTUnwrap(AVAudioFormat(streamDescription: &none))
        XCTAssertEqual(broken.sampleRate, 0)
        let good = try format(48_000)
        let (engine, player) = try offlineEngine()
        XCTAssertThrowsError(try safeInstallTap(on: player, bufferSize: 1024, format: broken) { _, _ in }) {
            XCTAssertEqual($0 as? AudioTapError, .invalidFormat(sampleRate: 0, channels: 1))
        }
        XCTAssertThrowsError(try tapFormat(requested: good, hardware: broken))
        withExtendedLifetime(engine) {}
    }

    /// AirPods on their way from A2DP to HFP: the node still says 48 kHz and the hardware is at 24.
    func testAnInputTapFollowsTheHardware() throws {
        let stale = try format(48_000), now = try format(24_000)
        XCTAssertEqual(try tapFormat(requested: stale, hardware: now), now)
        XCTAssertEqual(try tapFormat(requested: now, hardware: now), now)
        XCTAssertEqual(try tapFormat(requested: try format(48_000, 2), hardware: stale), stale)
        XCTAssertEqual(try tapFormat(requested: stale, hardware: nil), stale)
        XCTAssertNil(try tapFormat(requested: nil, hardware: nil))
    }

    /// The audio before and after such a change keeps the rate each was recorded at.
    func testDictationKeepsEachPieceAtItsOwnRate() {
        let recorder = Recorder(attachToAudioSystem: false, learnsVoice: false)
        recorder.resetTakeState()
        recorder.noteRate(48_000)
        recorder.ingestMono([Float](repeating: 0.1, count: 480), sampleRate: 48_000)
        recorder.noteRate(24_000)
        recorder.noteRate(24_000)
        recorder.noteRate(0)
        recorder.ingestMono([Float](repeating: 0.1, count: 240), sampleRate: 24_000)
        let take = recorder.finishTake()
        XCTAssertEqual(take.map(\.sampleRate), [48_000, 24_000])
        XCTAssertEqual(take.map(\.samples.count), [480, 240])
    }

    // MARK: Retirement

    func testARetiredEngineIsStoppedAtOnceAndLetGoOfLater() throws {
        let drain = AudioEngineRetirementDrain(label: "com.yap-dictate.test-retire", grace: 0.6)
        weak var retired: AVAudioEngine?
        try autoreleasepool {
            let (engine, _) = try offlineEngine()
            try safeStart(engine)
            XCTAssertTrue(engine.isRunning)
            retired = engine
            drain.schedule(engine)
        }
        let waiting = Date()
        drain.waitForScheduledReleasesSync()
        XCTAssertLessThan(Date().timeIntervalSince(waiting), 0.5, "the next engine does not wait for the grace")
        XCTAssertEqual(retired?.isRunning, false, "stopped, and still there for a call on its way")

        let gone = expectation(for: NSPredicate { _, _ in retired == nil }, evaluatedWith: nil)
        wait(for: [gone], timeout: 10)
    }

    func testManyEnginesRetireWithoutADeadlock() throws {
        let drain = AudioEngineRetirementDrain(label: "com.yap-dictate.test-many", grace: 0.05)
        let done = expectation(description: "every caller is through")
        done.expectedFulfillmentCount = 4
        for _ in 0..<4 {
            DispatchQueue.global().async {
                for _ in 0..<10 {
                    autoreleasepool { drain.schedule(AVAudioEngine()) }
                    drain.waitForScheduledReleasesSync()
                }
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 30)
    }

    /// A route that changes faster than the grace ends: never more than so many, and the oldest goes.
    func testARapidlyChangingRouteKeepsNoMoreThanSoManyEngines() throws {
        let cap = 4
        let drain = AudioEngineRetirementDrain(label: "com.yap-dictate.test-churn", grace: 60, maxRetained: cap)
        final class Weak { weak var engine: AVAudioEngine? }
        var seen: [Weak] = []
        for count in 1...20 {
            try autoreleasepool {
                let (engine, _) = try offlineEngine()
                try safeStart(engine)
                let one = Weak()
                one.engine = engine
                seen.append(one)
                drain.schedule(engine)
            }
            XCTAssertEqual(drain.retainedCount, min(count, cap))
        }
        drain.waitForScheduledReleasesSync()
        XCTAssertEqual(drain.retainedCount, cap, "the grace is a minute: none left by itself")
        XCTAssertEqual(seen.map { $0.engine != nil }, (0..<20).map { $0 >= 20 - cap }, "the last ones, and only those")
        XCTAssertTrue(seen.suffix(cap).allSatisfy { $0.engine?.isRunning == false })
    }

    /// With the queue busy none has been stopped yet, and one that runs is not let go of. It is stopped
    /// on the queue, where it was in line, so a barrier from before it had to go still waits for that.
    func testAnEngineThatHasToGoEarlyIsStoppedFirstAndInItsTurn() throws {
        let drain = AudioEngineRetirementDrain(label: "com.yap-dictate.test-busy", grace: 60, maxRetained: 1)
        let gate = DispatchSemaphore(value: 0)
        drain.scheduleCleanup { gate.wait() }
        weak var retired: AVAudioEngine?
        var wasRunningAtTheBarrier: Bool?
        try autoreleasepool {
            let (first, _) = try offlineEngine()
            try safeStart(first)
            retired = first
            drain.schedule(first)
            // Where the queue is when a barrier that was asked for now lets go.
            drain.scheduleCleanup { wasRunningAtTheBarrier = retired?.isRunning ?? false }
            drain.schedule(AVAudioEngine())
            XCTAssertTrue(first.isRunning, "not stopped by whoever retires the next one")
        }
        XCTAssertEqual(retired?.isRunning, true, "kept until it is stopped")
        XCTAssertEqual(drain.retainedCount, 1)
        gate.signal()
        drain.waitForScheduledReleasesSync()
        XCTAssertEqual(wasRunningAtTheBarrier, false)
        XCTAssertNil(retired, "and then let go of, without a grace")
        XCTAssertEqual(drain.retainedCount, 1)
    }

    /// What `yap speak` plays through, whether it was waited for or given up on.
    func testTheStreamPlayerRetiresItsEngine() async throws {
        for isWaitedFor in [true, false] {
            let drain = AudioEngineRetirementDrain(label: "com.yap-dictate.test-player", grace: 0.6)
            weak var retired: AVAudioEngine?
            var player: PCMStreamPlayer?
            try autoreleasepool {
                let engine = AVAudioEngine()
                try engine.enableManualRenderingMode(.offline, format: format(24_000), maximumFrameCount: 1024)
                retired = engine
                player = try PCMStreamPlayer(sampleRate: 24_000, engine: engine, drain: drain)
                XCTAssertTrue(engine.isRunning)
            }
            XCTAssertEqual(drain.retainedCount, 0)
            if isWaitedFor { await player?.waitUntilDone() }
            player = nil
            drain.waitForScheduledReleasesSync()
            XCTAssertEqual(drain.retainedCount, 1, "once")
            XCTAssertEqual(retired?.isRunning, false, "stopped, and still there")
            let gone = expectation(for: NSPredicate { _, _ in retired == nil }, evaluatedWith: nil)
            await fulfillment(of: [gone], timeout: 10)
            XCTAssertEqual(drain.retainedCount, 0)
        }
    }

    /// Without a format there is nothing to play, and so no engine that somebody has to retire.
    func testTheStreamPlayerMakesNoEngineForAFormatThatIsNone() throws {
        let drain = AudioEngineRetirementDrain(label: "com.yap-dictate.test-no-format", grace: 60)
        var made = 0
        func make() throws -> AVAudioEngine {
            made += 1
            let engine = AVAudioEngine()
            try engine.enableManualRenderingMode(.offline, format: format(24_000), maximumFrameCount: 1024)
            return engine
        }
        for rate in [0, -24_000, Int.max] {
            XCTAssertThrowsError(try PCMStreamPlayer(sampleRate: rate, engine: try! make(), drain: drain), "\(rate)") {
                XCTAssertEqual(($0 as NSError).domain, "Speaker")
            }
        }
        XCTAssertEqual(made, 0)
        drain.waitForScheduledReleasesSync()
        XCTAssertEqual(drain.retainedCount, 0)
        // With one there is one engine, and it is retired.
        _ = try PCMStreamPlayer(sampleRate: 24_000, engine: try! make(), drain: drain)
        drain.waitForScheduledReleasesSync()
        XCTAssertEqual(made, 1)
        XCTAssertEqual(drain.retainedCount, 1)
    }

    /// Whoever makes an engine also retires it.
    func testNoEngineIsMadeWhereNoneIsRetired() throws {
        var makers: Set<String> = []
        for file in try sourceFiles() where file.lastPathComponent != "AudioEngineSafety.swift" {
            let code = try String(contentsOf: file, encoding: .utf8)
            guard code.contains("AVAudioEngine()") else { continue }
            makers.insert(file.lastPathComponent)
            let retires = ["AudioEngineRetirementDrain.shared.schedule(", "retirementDrain.schedule(", "drain.schedule("]
            XCTAssertTrue(retires.contains { code.contains($0) }, file.lastPathComponent)
        }
        XCTAssertTrue(makers.isSuperset(of: ["ExpressiveTTS.swift", "Recorder.swift", "MeetingRecorder.swift"]))
    }

    private func sourceFiles() throws -> [URL] {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/yap-helper")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        return files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    /// Every engine that listens goes through the helpers, and none is dropped where it stands.
    func testNoTapIsInstalledOrRemovedAnyOtherWay() throws {
        var looked = 0
        for file in try sourceFiles() {
            looked += 1
            guard file.lastPathComponent != "AudioEngineSafety.swift" else { continue }
            let code = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(code.contains(".installTap("), file.lastPathComponent)
            XCTAssertFalse(code.contains(".removeTap("), file.lastPathComponent)
        }
        XCTAssertGreaterThan(looked, 100)
    }
}
