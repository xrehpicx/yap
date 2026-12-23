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

    /// Every engine that listens goes through the helpers, and none is dropped where it stands.
    func testNoTapIsInstalledOrRemovedAnyOtherWay() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/yap-helper")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var looked = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            looked += 1
            guard file.lastPathComponent != "AudioEngineSafety.swift" else { continue }
            let code = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(code.contains(".installTap("), file.lastPathComponent)
            XCTAssertFalse(code.contains(".removeTap("), file.lastPathComponent)
        }
        XCTAssertGreaterThan(looked, 100)
    }
}
