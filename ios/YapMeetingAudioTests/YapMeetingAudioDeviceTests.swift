import AVFoundation
import MediaPlayer
import XCTest
@testable import YapCore

/// The real recorder and the real player, on a Simulator: a meeting's audio written with
/// `AVAudioFile`, how the files are protected, played with `AVAudioPlayer`, stopped by
/// Privacy Lock and deleted. `YapCoreTests` has the rules; this has what carries them out.
///
/// Run with `run-on-simulator.sh`, which gives the process a home folder of its own.
@MainActor
final class YapMeetingAudioDeviceTests: XCTestCase {
    private let recorder = YapMeetingAudioRecorder.shared

    override func setUp() async throws {
        // Never on the files of a Yap that is installed.
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["YAP_MEETING_AUDIO_TESTS_HOME"])
        let directory = try XCTUnwrap(YapMeetingAudioRecorder.store?.directory.path)
        guard directory.hasPrefix(home) else {
            XCTFail("the audio would be kept in \(directory)")
            throw XCTSkip("not in the test's own home folder")
        }
    }

    override func tearDown() async throws {
        recorder.removeAll()
        recorder.waitForFiles()
    }

    /// A tone, handed over in buffers as the microphone's audio is.
    private func feed(_ meeting: UUID, seconds: Double, to other: YapMeetingAudioRecorder? = nil) {
        let recorder = other ?? recorder
        let samples = (0..<Int(YapMeetingAudioFiles.sampleRate / 10)).map { index in
            Float(sin(2 * .pi * 220 * Double(index) / YapMeetingAudioFiles.sampleRate) * 0.1)
        }
        for _ in 0..<Int(seconds * 10) {
            samples.withUnsafeBufferPointer { recorder.append($0, meeting: meeting) }
        }
    }

    private func keepAudio(seconds: Double) throws -> (meeting: UUID, startedAt: Date) {
        let meeting = UUID()
        recorder.begin(meeting: meeting)
        feed(meeting, seconds: seconds)
        recorder.end(meeting: meeting)
        recorder.waitForFiles()
        let stored = try XCTUnwrap(YapMeetingAudioRecorder.stored(for: meeting))
        return (meeting, try XCTUnwrap(stored.timeline.segments.first?.startedAt))
    }

    /// A store of the test's own: `.shared` would be that of a Yap that is installed.
    private func makeStore() throws -> YapSharedStore {
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["YAP_MEETING_AUDIO_TESTS_HOME"])
        let directory = URL(fileURLWithPath: home).appendingPathComponent(UUID().uuidString, isDirectory: true)
        let name = "yap-meeting-audio-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        return YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)
    }

    private func exists(_ meeting: UUID) throws -> (audio: Bool, timeline: Bool) {
        let store = try XCTUnwrap(YapMeetingAudioRecorder.store)
        return (
            FileManager.default.fileExists(atPath: store.audioURL(for: meeting).path),
            FileManager.default.fileExists(atPath: store.timelineURL(for: meeting).path)
        )
    }

    func testARecordedMeetingsFilesAreProtected() throws {
        let meeting = UUID()
        recorder.begin(meeting: meeting)
        recorder.waitForFiles()
        let store = try XCTUnwrap(YapMeetingAudioRecorder.store)
        func protection(_ url: URL) throws -> URLFileProtection? {
            // A fresh URL: one that has been asked keeps its answer.
            try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileProtectionKey]).fileProtection
        }
        // As soon as the file is there, with nothing in it yet. A Simulator tells no
        // protection of a folder: `YapHardwareDeckTests` looks at that, on a Mac.
        XCTAssertEqual(try protection(store.audioURL(for: meeting)), .completeUntilFirstUserAuthentication)
        feed(meeting, seconds: 2)
        recorder.end(meeting: meeting)
        recorder.waitForFiles()
        XCTAssertEqual(try protection(store.audioURL(for: meeting)), .completeUntilFirstUserAuthentication)
        XCTAssertEqual(try protection(store.timelineURL(for: meeting)), .completeUntilFirstUserAuthentication)
    }

    func testPrivacyLockStopsTheMeetingThatIsPlayingAndNothingPlaysUntilItIsOff() async throws {
        let kept = try keepAudio(seconds: 6)
        let gate = YapMeetingPlaybackGate(isLocked: false)
        let player = YapMeetingPlayback(gate: gate, store: try makeStore())
        player.load(meeting: kept.meeting, startedAt: kept.startedAt, span: 6)
        XCTAssertTrue(player.hasAudio)
        player.play()
        XCTAssertTrue(player.isPlaying)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(player.position, 0.2, "the audio is really being played")

        gate.setLocked(true)
        // At once: nothing is waited for.
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.hasAudio)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(player.duration, 0)

        // Neither Play, nor loading it again and then Play.
        player.play()
        XCTAssertFalse(player.isPlaying)
        player.load(meeting: kept.meeting, startedAt: kept.startedAt, span: 6)
        XCTAssertFalse(player.hasAudio)
        player.toggle()
        XCTAssertFalse(player.isPlaying)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(player.position, 0)
        // The lock hides. It does not delete.
        XCTAssertTrue(try exists(kept.meeting) == (true, true))

        gate.setLocked(false)
        XCTAssertFalse(player.isPlaying)
        player.load(meeting: kept.meeting, startedAt: kept.startedAt, span: 6)
        XCTAssertTrue(player.hasAudio)
        player.play()
        XCTAssertTrue(player.isPlaying)
        player.stop()
    }

    func testTheLockScreenShowsAMeetingWithoutItsTitleAndNothingOnceLocked() async throws {
        let kept = try keepAudio(seconds: 6)
        let gate = YapMeetingPlaybackGate(isLocked: false)
        let player = YapMeetingPlayback(gate: gate, store: try makeStore())
        player.load(meeting: kept.meeting, startedAt: kept.startedAt, span: 6)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        player.play()
        let info = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Yap Meeting")
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
        XCTAssertTrue(player.acceptsRemoteCommands)
        player.pause()
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        player.play()

        gate.setLocked(true)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertFalse(player.acceptsRemoteCommands)
        XCTAssertFalse(UIDevice.current.isProximityMonitoringEnabled)
    }

    func testAMeetingIsPickedUpWhereItWasLeft() async throws {
        let kept = try keepAudio(seconds: 12)
        let gate = YapMeetingPlaybackGate(isLocked: false)
        let store = try makeStore()
        let turns = YapPlaybackTimeline(duration: 12, turns: [(0, 8), (4, 8), (8, 8)]).turns
        let first = YapMeetingPlayback(gate: gate, store: store)
        first.load(meeting: kept.meeting, startedAt: kept.startedAt, span: 12)
        first.turns = turns
        first.seek(to: 9.5)
        first.play()
        XCTAssertEqual(first.position, 9.5, accuracy: 0.01, "a place the user chose is played from exactly")
        first.pause()
        first.play()
        XCTAssertEqual(first.position, 8, accuracy: 0.01, "and a pause goes back to the start of the sentence")
        first.seek(to: 9.5)
        first.stop()

        let second = YapMeetingPlayback(gate: gate, store: store)
        second.load(meeting: kept.meeting, startedAt: kept.startedAt, span: 12)
        second.turns = turns
        XCTAssertEqual(second.position, 9.5, accuracy: 0.05)
        second.play()
        XCTAssertEqual(second.position, 8, accuracy: 0.01)
        // Under the finger it is exactly where the finger is, and settles when let go of.
        second.scrub(to: 4.4)
        XCTAssertEqual(second.position, 4.4)
        second.release(at: 4.4)
        XCTAssertEqual(second.position, 4)
        second.release(at: 5)
        XCTAssertEqual(second.position, 5)
        second.stop()
        XCTAssertFalse(YapMeetingPlayback.isUsingAudioSession)
    }

    func testHeadphonesTakenOutPauseIt() async throws {
        let kept = try keepAudio(seconds: 6)
        let player = YapMeetingPlayback(gate: YapMeetingPlaybackGate(isLocked: false), store: try makeStore())
        player.load(meeting: kept.meeting, startedAt: kept.startedAt, span: 6)
        player.play()
        func post(_ reason: AVAudioSession.RouteChangeReason) {
            NotificationCenter.default.post(
                name: AVAudioSession.routeChangeNotification, object: nil,
                userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue]
            )
        }
        post(.newDeviceAvailable)
        XCTAssertTrue(player.isPlaying)
        post(.oldDeviceUnavailable)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(UIDevice.current.isProximityMonitoringEnabled)
    }

    func testTheEarpieceSessionIsOneIOSTakes() throws {
        let session = AVAudioSession.sharedInstance()
        XCTAssertNoThrow(try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.allowBluetoothA2DP]))
        XCTAssertNoThrow(try session.setCategory(.playback, mode: .spokenAudio, options: []))
    }

    func testDeletingAMeetingDeletesItsAudioAndItsTimeline() throws {
        let one = try keepAudio(seconds: 1).meeting
        let other = try keepAudio(seconds: 1).meeting
        XCTAssertTrue(try exists(one) == (true, true))
        recorder.remove(meeting: one)
        recorder.waitForFiles()
        XCTAssertTrue(try exists(one) == (false, false))
        XCTAssertTrue(try exists(other) == (true, true))
    }

    func testClearingEverythingDeletesWhatIsBeingRecordedAsWell() throws {
        let saved = try keepAudio(seconds: 1).meeting
        let live = UUID()
        recorder.begin(meeting: live)
        feed(live, seconds: 5)
        recorder.removeAll()
        recorder.waitForFiles()
        XCTAssertTrue(try exists(saved) == (false, false))
        // The recording goes on, with nothing in it of what was cleared.
        feed(live, seconds: 1)
        recorder.end(meeting: live)
        recorder.waitForFiles()
        let stored = try XCTUnwrap(YapMeetingAudioRecorder.stored(for: live))
        XCTAssertEqual(stored.timeline.duration, 1, accuracy: 0.05)
        XCTAssertEqual(try AVAudioPlayer(contentsOf: stored.url).duration, 1, accuracy: 0.2)
    }

    // MARK: A Disk That Refuses

    /// A recorder whose disk keeps no protection on the files `refuses` says, in a folder
    /// of its own.
    private func recorder(
        refusing refuses: @escaping @Sendable (URL) -> Bool
    ) throws -> (recorder: YapMeetingAudioRecorder, store: YapMeetingAudioStore) {
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["YAP_MEETING_AUDIO_TESTS_HOME"])
        let directory = URL(fileURLWithPath: home).appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = YapMeetingAudioStore(
            directory: directory,
            protector: YapFileProtector(protect: { _ in }, isProtected: { !refuses($0) })
        )
        return (YapMeetingAudioRecorder(store: { store }), store)
    }

    /// `meeting` is not being recorded: nothing says so, nothing more of it is written, and
    /// a file of it that turns up is pruned as any other.
    private func assertGivenUp(
        _ meeting: UUID, by recorder: YapMeetingAudioRecorder, _ store: YapMeetingAudioStore, line: UInt = #line
    ) throws {
        XCTAssertNil(recorder.recordingMeeting, line: line)
        feed(meeting, seconds: 16, to: recorder)
        recorder.waitForFiles()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), [], line: line)
        try Data([1]).write(to: store.audioURL(for: meeting))
        recorder.prune(meetings: [])
        recorder.waitForFiles()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(for: meeting).path), line: line)
    }

    func testAMeetingWhoseAudioFileCannotBeProtectedIsNoLongerRecorded() throws {
        let (recorder, store) = try recorder(refusing: { $0.pathExtension == "m4a" })
        let meeting = UUID()
        recorder.begin(meeting: meeting)
        recorder.waitForFiles()
        try assertGivenUp(meeting, by: recorder, store)
    }

    func testAMeetingWhoseTimelineCannotBeProtectedIsNoLongerRecorded() throws {
        let (recorder, store) = try recorder(refusing: { $0.pathExtension == "json" })
        let meeting = UUID()
        recorder.begin(meeting: meeting)
        feed(meeting, seconds: 14, to: recorder)
        recorder.waitForFiles()
        XCTAssertEqual(recorder.recordingMeeting, meeting, "no timeline has been written yet")
        // The first is after fifteen seconds.
        feed(meeting, seconds: 2, to: recorder)
        recorder.waitForFiles()
        try assertGivenUp(meeting, by: recorder, store)
    }

    func testClearingDoesNotTakeUpAgainAMeetingThatCannotBeProtected() throws {
        let (recorder, store) = try recorder(refusing: { $0.pathExtension == "json" })
        let meeting = UUID()
        recorder.begin(meeting: meeting)
        feed(meeting, seconds: 2, to: recorder)
        recorder.removeAll()
        recorder.waitForFiles()
        try assertGivenUp(meeting, by: recorder, store)
    }

    func testAMeetingThatHasBegunSinceIsStillRecorded() throws {
        let first = UUID()
        let second = UUID()
        let refusing = DispatchSemaphore(value: 0)
        let begun = DispatchSemaphore(value: 0)
        let (recorder, store) = try recorder(refusing: { url in
            guard url.lastPathComponent == YapMeetingAudioFiles.audioFilename(for: first) else { return false }
            // The second meeting begins while the first is being refused.
            refusing.signal()
            begun.wait()
            return true
        })
        recorder.begin(meeting: first)
        refusing.wait()
        recorder.begin(meeting: second)
        begun.signal()
        recorder.waitForFiles()
        XCTAssertEqual(recorder.recordingMeeting, second)
        feed(second, seconds: 1, to: recorder)
        recorder.end(meeting: second)
        recorder.waitForFiles()
        XCTAssertNil(recorder.recordingMeeting)
        XCTAssertNil(store.stored(for: first))
        XCTAssertEqual(try XCTUnwrap(store.stored(for: second)).timeline.duration, 1, accuracy: 0.05)
    }
}
