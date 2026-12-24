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

    /// The proximity sensor, which a Simulator does not have.
    private final class FakeSensor {
        var isEnabled = false
        var isNear = false
    }
    private let sensor = FakeSensor()

    override func setUp() async throws {
        let sensor = sensor
        YapMeetingPlayback.sensor = YapProximitySensor(
            setEnabled: { sensor.isEnabled = $0 }, isNear: { sensor.isNear && sensor.isEnabled }
        )
        // Never on the files of a Yap that is installed.
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["YAP_MEETING_AUDIO_TESTS_HOME"])
        let directory = try XCTUnwrap(YapMeetingAudioRecorder.store?.directory.path)
        guard directory.hasPrefix(home) else {
            XCTFail("the audio would be kept in \(directory)")
            throw XCTSkip("not in the test's own home folder")
        }
    }

    override func tearDown() async throws {
        YapMeetingPlayback.sensor = .device
        YapMeetingPlayback.outputs = YapMeetingPlayback.deviceOutputs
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

    // MARK: - A meeting from the Mac

    /// A Mac with one meeting: a tone in pieces of five seconds.
    private final class MacWithATone: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var isAway = false, isLocked = false
        private var sent: [Int] = []
        let recording: YapMacMeetingRecording
        private let pieces: [Data]

        init(pieces count: Int, silences: [[Double]] = [], in folder: URL) throws {
            let id = UUID().uuidString.lowercased(), revision = String(repeating: "a", count: 32)
            let json: [String: Any] = [
                "id": id, "revision": revision, "audioRevision": revision, "duration": Double(count) * 5, "pieceSeconds": 5,
                "pieceCount": count, "silences": silences, "turns": []
            ]
            recording = try JSONDecoder().decode(YapMacMeetingRecording.self, from: JSONSerialization.data(withJSONObject: json))
            pieces = try (0..<count).map { try Self.tone(startingAt: $0 * 80_000, in: folder) }
        }

        private static func tone(startingAt first: Int, in folder: URL) throws -> Data {
            let url = folder.appendingPathComponent("\(UUID().uuidString).m4a")
            try autoreleasepool {
                let file = try AVAudioFile(
                    forWriting: url,
                    settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000],
                    commonFormat: .pcmFormatFloat32, interleaved: false)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 80_000))
                buffer.frameLength = 80_000
                for index in 0..<80_000 { buffer.floatChannelData![0][index] = Float(sin(2 * .pi * 220 * Double(first + index) / 16_000) * 0.1) }
                try file.write(from: buffer)
            }
            return try Data(contentsOf: url)
        }

        var asked: [Int] { lock.withLock { sent } }
        func goAway(_ away: Bool = true) { lock.withLock { isAway = away } }
        func lockMeetings() { lock.withLock { isLocked = true } }

        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            let question = try JSONSerialization.jsonObject(with: request.body) as? [String: Any] ?? [:]
            let (away, locked) = lock.withLock { (isAway, isLocked) }
            if away { throw YapPeerSyncError.unreachable("away") }
            if locked { return YapHTTPResponse(status: 403, body: Data(#"{"code":"vault_locked"}"#.utf8)) }
            guard request.path == YapMacMeetingAPI.audioPath else {
                return question["revision"] == nil
                    ? YapHTTPResponse(status: 200, body: try JSONEncoder().encode(recording)) : YapHTTPResponse(status: 304)
            }
            let index = question["piece"] as? Int ?? 0
            lock.withLock { sent.append(index) }
            return YapHTTPResponse(status: 200, body: pieces[index])
        }
    }

    private func makeStream(_ wire: MacWithATone, _ store: YapSharedStore) async throws -> YapMacMeetingStream {
        let mac = YapPairedMac(macName: "Mac Studio", token: "secret", lastHost: "192.168.1.2")
        let locked: @Sendable () -> Bool = { store.loadPrivacyLockEnabled() }
        let stream = YapMacMeetingStream(
            api: YapMacMeetingAPI(transport: wire, versions: YapMacVersionCheck(gate: .lenient), isPrivacyLocked: locked),
            cache: YapMacMeetingCache(root: store.containerURL.appendingPathComponent("mac"), isPrivacyLocked: locked),
            isPrivacyLocked: locked, mac: { mac })
        stream.open(wire.recording.id)
        try await until("opened") { stream.recording != nil }
        return stream
    }

    private func until(_ what: String, within seconds: Double = 8, _ condition: () -> Bool, line: UInt = #line) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what, line: line)
    }

    func testAMacsMeetingPlaysOnFromOnePieceToTheNext() async throws {
        let store = try makeStore()
        try FileManager.default.createDirectory(at: store.containerURL, withIntermediateDirectories: true)
        let wire = try MacWithATone(pieces: 4, in: store.containerURL)
        let stream = try await makeStream(wire, store)
        let player = YapMeetingPlayback(gate: YapMeetingPlaybackGate(isLocked: false), store: store)
        player.load(stream: stream)
        XCTAssertTrue(player.hasAudio)
        XCTAssertEqual(player.duration, 20)
        XCTAssertEqual(wire.asked, [], "nothing before Play")

        player.seek(to: 3.5)
        player.play()
        XCTAssertTrue(player.isPlaying)
        try await until("the first piece plays") { player.position > 3.7 }
        XCTAssertFalse(player.isBuffering)
        // Over the seam, with the playhead never standing still or going back.
        var last = player.position, longest = 0.0, moved = Date()
        let began = Date(), from = last
        while player.position < 6.5, Date().timeIntervalSince(began) < 8 {
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertGreaterThanOrEqual(player.position, last - 0.05)
            if player.position > last {
                last = player.position
                moved = Date()
            }
            longest = max(longest, Date().timeIntervalSince(moved))
        }
        XCTAssertGreaterThan(player.position, 6.4)
        XCTAssertLessThan(longest, 0.4, "it was heard without a pause")
        XCTAssertEqual(Date().timeIntervalSince(began), last - from, accuracy: 0.5)

        // Twice as fast, over the next seam.
        player.seek(to: 9)
        player.setRate(2)
        let fast = Date()
        try await until("into the third piece") { player.position > 12 }
        XCTAssertEqual(Date().timeIntervalSince(fast), 1.5, accuracy: 0.7)

        // To its end, and no further.
        player.seek(to: 19)
        try await until("the end") { !player.isPlaying }
        XCTAssertEqual(player.position, 20, accuracy: 0.01)
    }

    func testAMacsMeetingWaitsForAPieceAndGoesPastASilence() async throws {
        let store = try makeStore()
        try FileManager.default.createDirectory(at: store.containerURL, withIntermediateDirectories: true)
        let wire = try MacWithATone(pieces: 4, silences: [[2, 11]], in: store.containerURL)
        let stream = try await makeStream(wire, store)
        let player = YapMeetingPlayback(gate: YapMeetingPlaybackGate(isLocked: false), store: store)
        player.load(stream: stream)
        wire.goAway()
        player.play()
        try await until("waiting") { player.isBuffering && stream.status == .offline }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, 0)
        wire.goAway(false)
        stream.retry()
        try await until("back") { !player.isBuffering && player.position > 0.2 }
        try await until("past the silence") { player.position > 11 }
        XCTAssertLessThan(player.position, 12.5)
        try await until("and on") { player.position > 11.5 && !player.isBuffering }
        player.pause()
        XCTAssertFalse(player.isPlaying)
    }

    /// The Lock Screen counts on by itself, so it has to be told of every wait and every jump.
    func testTheLockScreenFollowsAMacsMeetingThroughWaitsAndSilences() async throws {
        let store = try makeStore()
        try FileManager.default.createDirectory(at: store.containerURL, withIntermediateDirectories: true)
        // A silence within the first piece, and one over the seam after the second.
        let wire = try MacWithATone(pieces: 5, silences: [[2, 3.5], [9, 11]], in: store.containerURL)
        let stream = try await makeStream(wire, store)
        let player = YapMeetingPlayback(gate: YapMeetingPlaybackGate(isLocked: false), store: store)
        player.load(stream: stream)
        func shown(_ key: String) -> Double? { MPNowPlayingInfoCenter.default().nowPlayingInfo?[key] as? Double }
        func rate() -> Double? { shown(MPNowPlayingInfoPropertyPlaybackRate) }
        func elapsed() -> Double { shown(MPNowPlayingInfoPropertyElapsedPlaybackTime) ?? -1 }

        // Play, with nothing of it here yet.
        wire.goAway()
        player.play()
        try await until("waiting") { player.isBuffering && stream.status == .offline }
        XCTAssertEqual(rate(), 0)
        XCTAssertEqual(elapsed(), 0)
        wire.goAway(false)
        stream.retry()
        try await until("begun") { !player.isBuffering }
        XCTAssertEqual(rate(), 1, "at once, with nothing pressed")
        XCTAssertEqual(elapsed(), 0, accuracy: 0.3)

        try await until("past the first silence") { player.position > 3.4 }
        XCTAssertEqual(elapsed(), 3.5, accuracy: 0.1)
        XCTAssertEqual(rate(), 1)

        // Put into a silence whose end is in another piece: told where it really goes on.
        player.seek(to: 9.5)
        try await until("past the second") { player.position >= 11 && !player.isBuffering }
        XCTAssertEqual(elapsed(), 11, accuracy: 0.1)
        XCTAssertEqual(rate(), 1)

        // A wait in the middle, for a piece that is not here.
        try await until("all here") { stream.status == .saved }
        player.pause()
        XCTAssertEqual(rate(), 0)
        wire.goAway()
        let cache = YapMacMeetingCache(root: store.containerURL.appendingPathComponent("mac"), isPrivacyLocked: { false })
        cache.removePiece(3, of: wire.recording)
        player.seek(to: 14.6)
        player.play()
        XCTAssertEqual(rate(), 1)
        try await until("waiting at the seam") { player.isBuffering }
        XCTAssertEqual(rate(), 0)
        XCTAssertEqual(elapsed(), 15, accuracy: 0.05)
        wire.goAway(false)
        stream.retry()
        try await until("on again") { !player.isBuffering }
        XCTAssertEqual(rate(), 1)
        XCTAssertEqual(elapsed(), 15, accuracy: 0.3)
        player.stop()
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
    }

    /// Privacy Lock came on in another process: only what is saved says so.
    func testALockThatIsOnlySavedStopsAMacsMeetingThatPlays() async throws {
        let store = try makeStore()
        try FileManager.default.createDirectory(at: store.containerURL, withIntermediateDirectories: true)
        let wire = try MacWithATone(pieces: 4, in: store.containerURL)
        let stream = try await makeStream(wire, store)
        let player = YapMeetingPlayback(gate: YapMeetingPlaybackGate(isLocked: false), store: store)
        player.load(stream: stream)
        player.seek(to: 3)
        player.play()
        try await until("the next piece is ready") { player.position > 3.8 }
        var settings = store.loadSettings()
        settings.privacyLockEnabled = true
        store.saveSettings(settings)
        try await until("stopped", within: 1.6) { !player.isPlaying }
        XCTAssertFalse(player.hasAudio)
        XCTAssertEqual(player.duration, 0)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.position, 0, "the piece after it did not begin")
    }

    func testEitherLockStopsAMacsMeeting() async throws {
        for macLocks in [true, false] {
            let store = try makeStore()
            try FileManager.default.createDirectory(at: store.containerURL, withIntermediateDirectories: true)
            let wire = try MacWithATone(pieces: 4, in: store.containerURL)
            let stream = try await makeStream(wire, store)
            let gate = YapMeetingPlaybackGate(isLocked: false)
            let player = YapMeetingPlayback(gate: gate, store: store)
            player.load(stream: stream)
            player.play()
            try await until("playing") { player.position > 0.3 }
            if macLocks {
                wire.lockMeetings()
                stream.retry()
                try await until("stopped") { !player.isPlaying }
                XCTAssertEqual(stream.status, .macLocked)
            } else {
                gate.setLocked(true)
                XCTAssertFalse(player.isPlaying, "at once")
                stream.close()
            }
            XCTAssertFalse(player.hasAudio)
            XCTAssertEqual(player.duration, 0)
            player.play()
            XCTAssertFalse(player.isPlaying)
        }
        // Locked by what is saved, with the gate not told yet.
        let store = try makeStore()
        try FileManager.default.createDirectory(at: store.containerURL, withIntermediateDirectories: true)
        let wire = try MacWithATone(pieces: 2, in: store.containerURL)
        let stream = try await makeStream(wire, store)
        let player = YapMeetingPlayback(gate: YapMeetingPlaybackGate(isLocked: false), store: store)
        player.load(stream: stream)
        var settings = store.loadSettings()
        settings.privacyLockEnabled = true
        store.saveSettings(settings)
        player.play()
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.hasAudio)
        XCTAssertEqual(wire.asked, [])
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
        XCTAssertFalse(sensor.isEnabled)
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
        XCTAssertFalse(sensor.isEnabled)
    }

    private func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: nil)
    }

    private func playing() throws -> YapMeetingPlayback {
        let kept = try keepAudio(seconds: 6)
        let player = YapMeetingPlayback(gate: YapMeetingPlaybackGate(isLocked: false), store: try makeStore())
        player.load(meeting: kept.meeting, startedAt: kept.startedAt, span: 6)
        player.play()
        XCTAssertTrue(player.isPlaying)
        return player
    }

    /// The audio queue, with the app's own claims, and what became of the session on it.
    private final class AudioQueue: @unchecked Sendable {
        let lane = YapEngineLane(label: "yap-meeting-audio-tests.lane")
        // Only touched on the lane.
        private var switchedOff = 0

        func release(_ claim: YapAudioSessionClaims.Claim, _ work: @escaping () -> Void = {}) {
            YapAudioSessionClaims.shared.release(claim, on: lane, isEngineRunning: { false }) {
                work()
                self.switchedOff += 1
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }

        func timesSwitchedOff() async -> Int {
            await lane.value { self.switchedOff }
        }
    }

    func testPauseLeavesTheSessionToAClipThatHasClaimedItSince() async throws {
        let queue = AudioQueue()
        let player = try playing()
        player.deactivateAudioSession = { queue.release($0) }
        player.pause()
        var count = await queue.timesSwitchedOff()
        XCTAssertEqual(count, 1, "nobody else has it")

        player.play()
        XCTAssertTrue(player.isPlaying)
        let clip = YapAudioSessionClaims.shared.claim()
        player.pause()
        count = await queue.timesSwitchedOff()
        XCTAssertEqual(count, 1, "it is the clip's")
        queue.release(clip)
        count = await queue.timesSwitchedOff()
        XCTAssertEqual(count, 2)
    }

    /// The camera's release is being carried out as Play is pressed. The main thread is not held
    /// up, and the sound begins once it is over.
    func testPlayDuringASwitchingOffBeginsOnceThatIsOver() async throws {
        let kept = try keepAudio(seconds: 6)
        let queue = AudioQueue()
        let player = YapMeetingPlayback(gate: YapMeetingPlaybackGate(isLocked: false), store: try makeStore())
        player.deactivateAudioSession = { queue.release($0) }
        player.load(meeting: kept.meeting, startedAt: kept.startedAt, span: 6)

        for isPausedMeanwhile in [false, true] {
            let isSwitchingOff = expectation(description: "past the check")
            let goOn = DispatchSemaphore(value: 0)
            queue.release(YapAudioSessionClaims.shared.claim()) {
                isSwitchingOff.fulfill()
                goOn.wait()
            }
            await fulfillment(of: [isSwitchingOff], timeout: 10)

            player.seek(to: 1)
            player.play()
            XCTAssertTrue(player.isPlaying)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(player.isPlaying, "it waits")
            XCTAssertEqual(player.position, 1, accuracy: 0.01)
            if isPausedMeanwhile { player.pause() }
            goOn.signal()
            try await Task.sleep(for: .milliseconds(1_500))
            XCTAssertEqual(player.isPlaying, !isPausedMeanwhile)
            if isPausedMeanwhile {
                XCTAssertEqual(player.position, 1, accuracy: 0.01)
            } else {
                XCTAssertGreaterThan(player.position, 1.2, "the audio is really being played")
            }
            player.stop()
            _ = await queue.timesSwitchedOff()
        }
        XCTAssertFalse(YapMeetingPlayback.isUsingAudioSession)
    }

    func testTheSensorIsOffInTheBackgroundAndOnAgainAfterwards() throws {
        let player = try playing()
        XCTAssertTrue(sensor.isEnabled)

        post(UIApplication.didEnterBackgroundNotification)
        XCTAssertTrue(player.isPlaying, "it is still to be heard")
        XCTAssertFalse(sensor.isEnabled)
        // Nor does anything there switch it on.
        post(AVAudioSession.routeChangeNotification)
        XCTAssertFalse(sensor.isEnabled)
        player.pause()
        player.play()
        XCTAssertTrue(player.isPlaying, "Play on the Lock Screen")
        XCTAssertFalse(sensor.isEnabled)

        post(UIApplication.didBecomeActiveNotification)
        XCTAssertTrue(sensor.isEnabled)

        post(UIApplication.didEnterBackgroundNotification)
        player.pause()
        post(UIApplication.didBecomeActiveNotification)
        XCTAssertFalse(sensor.isEnabled, "nothing is playing any more")
    }

    func testAMeetingAtTheEarDoesNotGoOnOutLoudWhenTheIPhoneIsLocked() throws {
        let player = try playing()
        sensor.isNear = true
        post(UIDevice.proximityStateDidChangeNotification)
        XCTAssertTrue(player.isAtEar)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playAndRecord)

        post(UIApplication.didEnterBackgroundNotification)
        XCTAssertFalse(sensor.isEnabled)
        XCTAssertTrue(player.isAtEar)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playAndRecord)

        sensor.isNear = false
        post(UIApplication.didBecomeActiveNotification)
        XCTAssertTrue(sensor.isEnabled)
        XCTAssertFalse(player.isAtEar)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
        player.stop()
        XCTAssertFalse(sensor.isEnabled)
    }

    /// Playing at the ear, then locked.
    private func lockedAtEar() throws -> YapMeetingPlayback {
        let player = try playing()
        sensor.isNear = true
        post(UIDevice.proximityStateDidChangeNotification)
        post(UIApplication.didEnterBackgroundNotification)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.isAtEar)
        return player
    }

    /// The recorder's session prefers the speaker, and is not the player's to change.
    func testAMeetingAtTheEarIsNotResumedOutLoudWhileTheMicrophoneIsInUse() throws {
        let session = AVAudioSession.sharedInstance()
        let player = try lockedAtEar()
        player.pause()
        let place = player.position
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        player.isMicrophoneInUse = { true }

        for outputs in [["Speaker"], ["Receiver", "Speaker"], ["AirPlay"], []] {
            YapMeetingPlayback.outputs = { outputs }
            player.play()
            XCTAssertFalse(player.isPlaying, "\(outputs)")
            XCTAssertTrue(player.isAtEar, "it still belongs there")
            XCTAssertEqual(player.position, place)
            XCTAssertTrue(session.categoryOptions.contains(.defaultToSpeaker), "the recorder's session is left alone")
        }
        for outputs in [["Receiver"], ["Headphones"], ["BluetoothHFP"]] {
            YapMeetingPlayback.outputs = { outputs }
            player.play()
            XCTAssertTrue(player.isPlaying, "\(outputs)")
            XCTAssertTrue(session.categoryOptions.contains(.defaultToSpeaker))
            player.pause()
        }

        // The microphone is off again: the earpiece can be had.
        YapMeetingPlayback.outputs = { ["Speaker"] }
        player.isMicrophoneInUse = { false }
        player.play()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(session.category, .playAndRecord)
        XCTAssertFalse(session.categoryOptions.contains(.defaultToSpeaker))
        player.stop()
    }

    /// The microphone comes on while a meeting is playing at the ear, locked or not.
    func testAMeetingAtTheEarIsPausedWhenTheMicrophoneTakesItToTheSpeaker() throws {
        for isLocked in [true, false] {
            let player = try lockedAtEar()
            if !isLocked { post(UIApplication.didBecomeActiveNotification) }
            XCTAssertTrue(player.isAtEar)
            YapMeetingPlayback.outputs = { ["Receiver"] }
            player.isMicrophoneInUse = { true }
            post(AVAudioSession.routeChangeNotification)
            XCTAssertTrue(player.isPlaying, "nobody else hears it")
            XCTAssertTrue(player.isAtEar)
            XCTAssertFalse(sensor.isEnabled)

            YapMeetingPlayback.outputs = { ["Speaker"] }
            post(AVAudioSession.routeChangeNotification)
            XCTAssertFalse(player.isPlaying)
            player.stop()
            YapMeetingPlayback.outputs = YapMeetingPlayback.deviceOutputs
            post(UIApplication.didBecomeActiveNotification)
        }
    }

    /// The microphone comes and goes without the sound leaving the ear: the session it leaves
    /// behind is set up for the ear again.
    func testTheEarpieceIsTakenBackOnceTheMicrophoneIsOff() async throws {
        let session = AVAudioSession.sharedInstance()
        let player = try lockedAtEar()
        YapMeetingPlayback.outputs = { ["Receiver"] }
        player.isMicrophoneInUse = { true }
        try await waitUntil { player.hasLostSession }
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        player.isMicrophoneInUse = { false }
        try await waitUntil { !session.categoryOptions.contains(.defaultToSpeaker) }
        XCTAssertEqual(session.category, .playAndRecord)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.isAtEar)
        player.stop()
    }

    func testAMeetingAtTheEarIsResumedAtTheEarFromTheLockScreen() throws {
        let player = try playing()
        sensor.isNear = true
        post(UIDevice.proximityStateDidChangeNotification)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playAndRecord)
        post(UIApplication.didEnterBackgroundNotification)
        for _ in 0..<2 {
            player.pause()
            player.play()
            XCTAssertTrue(player.isPlaying)
            XCTAssertEqual(AVAudioSession.sharedInstance().category, .playAndRecord, "not out loud")
            XCTAssertFalse(AVAudioSession.sharedInstance().categoryOptions.contains(.defaultToSpeaker))
            XCTAssertTrue(player.isAtEar)
            XCTAssertFalse(sensor.isEnabled)
        }

        // Back in Yap, and away from the ear: the speaker again.
        sensor.isNear = false
        post(UIApplication.didBecomeActiveNotification)
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(player.isAtEar)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)

        // Paused at the ear with Yap open, and then locked: the ear is not remembered.
        sensor.isNear = true
        post(UIDevice.proximityStateDidChangeNotification)
        XCTAssertTrue(player.isAtEar)
        player.pause()
        post(UIApplication.didEnterBackgroundNotification)
        player.play()
        XCTAssertFalse(player.isAtEar)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
        post(UIApplication.didBecomeActiveNotification)
        XCTAssertTrue(player.isAtEar)

        // Paused at the ear and looked at since: the Lock Screen plays it out loud, as any.
        post(UIApplication.didEnterBackgroundNotification)
        player.pause()
        post(UIApplication.didBecomeActiveNotification)
        post(UIApplication.didEnterBackgroundNotification)
        player.play()
        XCTAssertFalse(player.isAtEar)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
        player.stop()
    }

    private var remoteCommands: [MPRemoteCommand] {
        let center = MPRemoteCommandCenter.shared()
        return [
            center.playCommand, center.pauseCommand, center.togglePlayPauseCommand,
            center.skipBackwardCommand, center.skipForwardCommand, center.changePlaybackPositionCommand
        ]
    }

    func testAPausedPlayerThatIsLetGoOfLeavesTheLockScreen() async throws {
        var player: YapMeetingPlayback? = try playing()
        player?.pause()
        let stillThere = { [weak player] in player != nil }
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertTrue(remoteCommands.allSatisfy(\.isEnabled))
        player = nil
        XCTAssertFalse(stillThere())
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        // They are switched off as their targets are taken away.
        XCTAssertFalse(remoteCommands.contains(where: \.isEnabled))

        // Another that is shown there by now stays.
        var first: YapMeetingPlayback? = try playing()
        first?.pause()
        let second = try playing()
        first = nil
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertTrue(remoteCommands.allSatisfy(\.isEnabled))
        second.stop()
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)

        // Let go of on another thread.
        final class Box: @unchecked Sendable {
            var player: YapMeetingPlayback?
        }
        let box = Box()
        box.player = try playing()
        box.player?.pause()
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        DispatchQueue.global().async { box.player = nil }
        try await waitUntil { MPNowPlayingInfoCenter.default().nowPlayingInfo == nil }
        XCTAssertFalse(remoteCommands.contains(where: \.isEnabled))
    }

    func testAPlayerThatIsLetGoOfLeavesTheSensorOff() throws {
        var player: YapMeetingPlayback? = try playing()
        let stillThere = { [weak player] in player != nil }
        XCTAssertTrue(sensor.isEnabled)
        player = nil
        XCTAssertFalse(stillThere())
        XCTAssertFalse(sensor.isEnabled, "at once")

        // Unless another has it by now.
        var first: YapMeetingPlayback? = try playing()
        let second = try playing()
        XCTAssertNotNil(first)
        first = nil
        XCTAssertTrue(sensor.isEnabled)
        second.stop()
        XCTAssertFalse(sensor.isEnabled)
    }

    // MARK: Stem

    /// iOS's input mute, which refuses as often as it is told to.
    private final class FakeInput {
        var isMuted = false
        var refusals = 0
        private(set) var tries = 0
        private(set) var reads = 0

        var mute: YapInputMute {
            YapInputMute(isMuted: {
                self.reads += 1
                return self.isMuted
            }, setMuted: { muted in
                self.tries += 1
                if self.refusals > 0 {
                    self.refusals -= 1
                    throw NSError(domain: NSOSStatusErrorDomain, code: -50)
                }
                self.isMuted = muted
                self.notify()
            })
        }

        func notify() {
            NotificationCenter.default.post(name: AVAudioApplication.inputMuteStateChangeNotification, object: nil)
        }

        func squeeze() {
            isMuted.toggle()
            notify()
        }
    }

    /// A stem as `YapAppModel` has it: what it asks for comes back with `setPaused`.
    private func makeStem(
        _ input: FakeInput, retryDelays: [TimeInterval], mode: YapAirPodsStemPinchMode? = .privacyMute,
        heldUnmuteDelay: TimeInterval = 0.05, uptime: @escaping () -> TimeInterval = { 0 }
    ) -> (stem: YapMeetingStem, asked: () -> [Bool]) {
        let stem = YapMeetingStem(
            input: input.mute, retryDelays: retryDelays, heldUnmuteDelay: heldUnmuteDelay, uptime: uptime)
        stem.setMode(mode)
        var asked: [Bool] = []
        stem.onPauseChange = { [weak stem] paused in
            asked.append(paused)
            stem?.setPaused(paused)
        }
        return (stem, { asked })
    }

    private func waitUntil(_ isTrue: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<1000 where !isTrue() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(isTrue(), line: line)
    }

    func testAMuteThatIOSRefusesIsTriedAgainUntilItIsDone() async throws {
        let input = FakeInput()
        let (stem, asked) = makeStem(input, retryDelays: [0.01, 0.01, 0.01])
        stem.begin()
        input.refusals = 2
        stem.setPaused(true)
        XCTAssertFalse(input.isMuted)
        XCTAssertEqual(stem.appliedMuted, false)
        XCTAssertTrue(stem.desiredMuted)
        try await waitUntil { input.isMuted }
        XCTAssertEqual(stem.appliedMuted, true)
        XCTAssertEqual(input.tries, 3)

        // A dictation in the paused meeting is heard, if a moment late.
        input.refusals = 1
        stem.setDictating(true)
        XCTAssertTrue(input.isMuted)
        try await waitUntil { !input.isMuted }
        XCTAssertEqual(stem.appliedMuted, false)
        stem.setDictating(false)
        XCTAssertTrue(input.isMuted)
        XCTAssertEqual(asked(), [], "Pause was never touched")
    }

    func testTriesAreBoundedAndTakenUpAgainWhenTheAudioSessionChanges() async throws {
        let input = FakeInput()
        let (stem, asked) = makeStem(input, retryDelays: [0.01, 0.01])
        stem.begin()
        input.refusals = .max
        stem.setPaused(true)
        try await waitUntil { input.tries == 3 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(input.tries, 3, "one, and two more")
        XCTAssertEqual(stem.appliedMuted, false)

        input.refusals = 0
        post(AVAudioSession.routeChangeNotification)
        XCTAssertTrue(input.isMuted)
        XCTAssertEqual(stem.appliedMuted, true)
        XCTAssertEqual(input.tries, 4)
        post(AVAudioSession.routeChangeNotification)
        XCTAssertEqual(input.tries, 4, "nothing is left to do")
        XCTAssertEqual(asked(), [])
    }

    func testAMuteLeftByARefusalIsNotTakenForASqueeze() {
        let input = FakeInput()
        let (stem, asked) = makeStem(input, retryDelays: [])
        stem.begin()
        stem.setPaused(true)
        XCTAssertTrue(input.isMuted)
        input.refusals = 2
        stem.setPaused(false)
        XCTAssertTrue(input.isMuted)
        // A late notice of the mute before, and then a dictation that ends still muted.
        input.notify()
        XCTAssertEqual(asked(), [], "the user has pressed Resume")
        input.refusals = 2
        stem.setDictating(true)
        stem.setDictating(false)
        XCTAssertEqual(asked(), [])
        post(AVAudioSession.interruptionNotification)
        XCTAssertFalse(input.isMuted)
        // A real one still pauses it, and one during a dictation is not undone.
        input.squeeze()
        XCTAssertEqual(asked(), [true])
        input.squeeze()
        XCTAssertEqual(asked(), [true, false])
        stem.setDictating(true)
        input.squeeze()
        post(AVAudioSession.routeChangeNotification)
        XCTAssertTrue(input.isMuted)
        stem.setDictating(false)
        XCTAssertEqual(asked(), [true, false, true])
    }

    func testAMeetingThatEndsMutedIsUnmutedEvenIfIOSRefusesAtFirst() async throws {
        let input = FakeInput()
        let (stem, asked) = makeStem(input, retryDelays: [0.01])
        stem.begin()
        stem.setPaused(true)
        input.refusals = 2
        stem.end()
        try await waitUntil { input.refusals == 0 }
        XCTAssertTrue(input.isMuted)
        // The next dictation is heard.
        stem.setDictating(true)
        XCTAssertFalse(input.isMuted)
        XCTAssertEqual(stem.appliedMuted, false)

        // And from here on the app's input is nobody's business of the stem's.
        let tries = input.tries
        stem.setDictating(false)
        input.squeeze()
        stem.setDictating(true)
        post(AVAudioSession.routeChangeNotification)
        XCTAssertEqual(input.tries, tries)
        XCTAssertTrue(input.isMuted)
        XCTAssertEqual(asked(), [])
    }

    /// Off, which is the default: iOS's input mute is neither read nor set, whatever happens.
    func testWhileItIsOffTheInputMuteIsNeverTouched() {
        let input = FakeInput()
        let untold = YapMeetingStem(input: input.mute, retryDelays: [])
        let (stem, asked) = makeStem(input, retryDelays: [], mode: nil)
        var marks = 0
        for stem in [untold, stem] {
            stem.onMark = { marks += 1 }
            stem.begin()
            stem.setPaused(true)
            stem.setDictating(true)
            input.squeeze()
            stem.setDictating(false)
            stem.setPaused(false)
            input.squeeze()
            post(AVAudioSession.routeChangeNotification)
            stem.end()
        }
        XCTAssertEqual(input.tries, 0)
        XCTAssertEqual(input.reads, 0)
        XCTAssertEqual(marks, 0)
        XCTAssertEqual(asked(), [])
        XCTAssertNil(stem.appliedMuted)
    }

    func testSwitchingItOffInAMeetingUnmutesTheInputAndStopsListening() async throws {
        let input = FakeInput()
        let (stem, asked) = makeStem(input, retryDelays: [0.01])
        stem.begin()
        input.squeeze()
        XCTAssertEqual(asked(), [true])
        XCTAssertTrue(input.isMuted)
        let (tries, reads) = (input.tries, input.reads)
        stem.setMode(nil)
        XCTAssertFalse(input.isMuted)
        XCTAssertNil(stem.appliedMuted)
        input.squeeze()
        input.squeeze()
        stem.setPaused(false)
        stem.end()
        XCTAssertEqual(asked(), [true], "and the meeting stays paused until somebody resumes it")
        XCTAssertEqual(input.tries, tries + 1)
        XCTAssertEqual(input.reads, reads)
    }

    /// iOS refuses the one try there is when it is switched off, or has refused before and is
    /// about to be asked again: off is off, and the input mute is not touched any more.
    func testSwitchingItOffTriesOnceAndThenNeverTouchesTheInputAgain() async throws {
        for wasRefusedBefore in [false, true] {
            let input = FakeInput()
            let (stem, asked) = makeStem(input, retryDelays: [0.01, 0.01, 0.01])
            stem.begin()
            input.squeeze()
            XCTAssertTrue(stem.ownsInputMute)
            input.refusals = .max
            if wasRefusedBefore { stem.setPaused(false) }
            let (tries, reads) = (input.tries, input.reads)
            stem.setMode(nil)
            XCTAssertEqual(input.tries, tries + 1)
            XCTAssertFalse(stem.ownsInputMute)
            XCTAssertNil(stem.appliedMuted)

            input.refusals = 0
            input.notify()
            for name in [
                AVAudioSession.routeChangeNotification, AVAudioSession.interruptionNotification,
                AVAudioSession.mediaServicesWereResetNotification, UIApplication.didBecomeActiveNotification
            ] {
                post(name)
            }
            stem.setDictating(true)
            stem.setDictating(false)
            stem.setPaused(true)
            stem.setPaused(false)
            stem.end()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(input.tries, tries + 1, "no retry and no observer is left")
            XCTAssertEqual(input.reads, reads, "and iOS is not asked either")
            XCTAssertTrue(input.isMuted)
            XCTAssertEqual(asked(), [true])

            // Switched on again, the next meeting puts it right.
            stem.setMode(.privacyMute)
            stem.begin()
            XCTAssertFalse(input.isMuted)
            stem.end()
        }
    }

    /// Muted by something other than Yap, which was not told of it: Yap neither asks nor unmutes.
    func testSwitchingItOffLeavesAMuteThatIsNotYapsAlone() {
        for mode in YapAirPodsStemPinchMode.allCases {
            for isPaused in [false, true] {
                let input = FakeInput()
                let (stem, asked) = makeStem(input, retryDelays: [0.01], mode: mode)
                stem.begin()
                input.isMuted = true
                if isPaused, mode.mutes { stem.setPaused(true) }
                XCTAssertFalse(stem.ownsInputMute)
                let (tries, reads) = (input.tries, input.reads)
                stem.setMode(nil)
                stem.setPaused(!isPaused)
                stem.setDictating(true)
                stem.setDictating(false)
                input.notify()
                post(AVAudioSession.routeChangeNotification)
                stem.end()
                stem.begin()
                stem.end()
                XCTAssertTrue(input.isMuted)
                XCTAssertEqual(input.tries, tries)
                XCTAssertEqual(input.reads, reads)
                XCTAssertNil(stem.appliedMuted)
                XCTAssertEqual(asked(), [])
            }
        }
    }

    /// Muted by Yap's Pause, or by a squeeze that Yap took: lifted once, and never touched again.
    func testSwitchingItOffLiftsYapsOwnMuteOnce() {
        for isSqueezed in [false, true] {
            let input = FakeInput()
            let (stem, asked) = makeStem(input, retryDelays: [0.01])
            stem.begin()
            if isSqueezed { input.squeeze() } else { stem.setPaused(true) }
            XCTAssertTrue(input.isMuted)
            XCTAssertTrue(stem.ownsInputMute)
            let before = input.tries
            stem.setMode(nil)
            XCTAssertFalse(input.isMuted)
            XCTAssertFalse(stem.ownsInputMute)
            XCTAssertEqual(input.tries, before + 1)

            let reads = input.reads
            input.squeeze()
            stem.setPaused(false)
            stem.setPaused(true)
            stem.setDictating(true)
            stem.setDictating(false)
            post(AVAudioSession.routeChangeNotification)
            stem.end()
            XCTAssertTrue(input.isMuted, "a squeeze is iOS's now")
            XCTAssertEqual(input.tries, before + 1)
            XCTAssertEqual(input.reads, reads)
            XCTAssertEqual(asked(), isSqueezed ? [true] : [])
        }
    }

    /// While Privacy Lock is on a squeeze neither pauses, resumes nor marks, in any mode, and the
    /// input mute goes back to what the meeting has.
    func testWhilePrivacyLockIsOnASqueezeChangesNothing() async throws {
        for mode in YapAirPodsStemPinchMode.allCases {
            for isPaused in [false, true] {
                let input = FakeInput()
                let (stem, asked) = makeStem(input, retryDelays: [], mode: mode)
                var marks = 0
                stem.onMark = { marks += 1 }
                stem.begin()
                if isPaused { stem.setPaused(true) }
                let isMuted = input.isMuted
                XCTAssertEqual(isMuted, isPaused && mode.mutes)
                stem.setPrivacyLocked(true)
                // Twice quickly as well: the clock of `makeStem` stands still.
                for _ in 0..<3 {
                    input.squeeze()
                    XCTAssertEqual(input.isMuted, isMuted, "a paused meeting stays muted")
                }
                // Nor is one during a dictation made up for afterwards.
                stem.setDictating(true)
                input.squeeze()
                stem.setDictating(false)
                XCTAssertEqual(input.isMuted, isMuted)
                XCTAssertEqual(asked(), [])
                XCTAssertEqual(marks, 0)

                // Off again, the next one counts, and is not the second of a pair.
                stem.setPrivacyLocked(false)
                XCTAssertEqual(asked(), [], "nothing is caught up on")
                input.squeeze()
                if mode.marksOnDoublePinch, isPaused {
                    XCTAssertEqual(asked(), [], "it waits for a second one")
                    try await waitUntil { !asked().isEmpty }
                }
                XCTAssertEqual(asked(), mode.mutes ? [!isPaused] : [])
                XCTAssertEqual(marks, mode.mutes ? 0 : 1)
                stem.end()
            }
        }
    }

    /// iOS refuses to mute a paused meeting again after a squeeze: tried again, never resumed.
    func testAPausedMeetingIsMutedAgainAfterASqueezeUnderPrivacyLockEvenIfIOSRefuses() async throws {
        let input = FakeInput()
        let (stem, asked) = makeStem(input, retryDelays: [0.01])
        stem.begin()
        stem.setPaused(true)
        stem.setPrivacyLocked(true)
        input.refusals = 1
        input.squeeze()
        XCTAssertFalse(input.isMuted)
        try await waitUntil { input.isMuted }
        XCTAssertEqual(asked(), [])
        stem.end()
    }

    func testSwitchingItOnInAMeetingTakesEffectInThatMeeting() {
        let input = FakeInput()
        let (stem, asked) = makeStem(input, retryDelays: [], mode: nil)
        stem.begin()
        input.squeeze()
        input.squeeze()
        stem.setMode(.privacyMute)
        input.squeeze()
        XCTAssertEqual(asked(), [true])
        stem.end()
        XCTAssertFalse(input.isMuted)
    }

    func testASqueezeThatMarksLeavesTheInputOpen() {
        let input = FakeInput()
        let (stem, asked) = makeStem(input, retryDelays: [], mode: .markMoment)
        var marks = 0
        stem.onMark = { marks += 1 }
        stem.begin()
        for count in 1...3 {
            input.squeeze()
            XCTAssertEqual(marks, count)
            XCTAssertFalse(input.isMuted, "the recording goes on")
        }
        // Not while it is paused either, and a dictation is heard after one.
        stem.setPaused(true)
        XCTAssertFalse(input.isMuted)
        stem.setDictating(true)
        input.squeeze()
        XCTAssertFalse(input.isMuted)
        stem.setDictating(false)
        XCTAssertEqual(marks, 4)
        XCTAssertEqual(asked(), [])
        stem.end()
    }

    func testTwoQuickSqueezesMarkAndGoOnRecording() async throws {
        let input = FakeInput()
        var now: TimeInterval = 100
        let (stem, asked) = makeStem(input, retryDelays: [], mode: .privacyMuteAndDoublePinchMark, uptime: { now })
        var marks = 0
        stem.onMark = { marks += 1 }
        stem.begin()
        input.squeeze()
        XCTAssertTrue(input.isMuted, "at once")
        now += 0.4
        input.squeeze()
        XCTAssertFalse(input.isMuted)
        XCTAssertEqual(asked(), [true, false])
        XCTAssertEqual(marks, 1)
        now += 5
        input.squeeze()
        now += 5
        input.squeeze()
        XCTAssertEqual(asked(), [true, false, true], "it waits for a second one")
        XCTAssertTrue(input.isMuted)
        try await waitUntil { !input.isMuted }
        XCTAssertEqual(asked(), [true, false, true, false])
        XCTAssertEqual(marks, 1)
        stem.end()
    }

    /// Two quick squeezes while the meeting is muted: it is never resumed, and iOS is told after
    /// each that the input is still muted. Also when iOS refuses that after the first.
    func testTwoQuickSqueezesWhileMutedNeverResumeTheMeeting() async throws {
        for refusals in [0, 1] {
            let input = FakeInput()
            var now: TimeInterval = 100
            let (stem, asked) = makeStem(
                input, retryDelays: [], mode: .privacyMuteAndDoublePinchMark, uptime: { now })
            var marks = 0
            stem.onMark = { marks += 1 }
            stem.begin()
            stem.setPaused(true)
            input.refusals = refusals
            input.squeeze()
            XCTAssertEqual(input.isMuted, refusals == 0)
            now += 0.4
            input.squeeze()
            XCTAssertTrue(input.isMuted)
            XCTAssertTrue(stem.ownsInputMute)
            XCTAssertEqual(marks, 1)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(asked(), [], "not once the wait is over either")
            XCTAssertTrue(input.isMuted)
            stem.end()
            XCTAssertFalse(input.isMuted)
        }
    }

    /// Whatever comes while a squeeze waits to unmute, the meeting stays muted.
    func testAHeldUnmuteIsDroppedByWhateverComesInBetween() async throws {
        let changes: [(YapMeetingStem) -> Void] = [
            { $0.setPrivacyLocked(true) },
            { $0.setMode(nil) },
            { $0.setMode(.privacyMute) },
            { $0.setDictating(true); $0.setDictating(false) },
            { $0.end() }
        ]
        for change in changes {
            let input = FakeInput()
            let (stem, asked) = makeStem(input, retryDelays: [], mode: .privacyMuteAndDoublePinchMark)
            stem.begin()
            stem.setPaused(true)
            input.squeeze()
            change(stem)
            let (tries, reads) = (input.tries, input.reads)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(asked(), [])
            XCTAssertEqual(input.tries, tries)
            XCTAssertEqual(input.reads, reads)
            stem.end()
        }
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

    // MARK: Ghost Mode

    /// The files of `meeting`, as they are.
    private func bytes(_ meeting: UUID) throws -> Int {
        let url = try XCTUnwrap(YapMeetingAudioRecorder.store).audioURL(for: meeting)
        return try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
    }

    /// Nobody can be noticed, so nothing waits.
    func testWithoutARadioAMeetingIsWrittenAsItComes() throws {
        let meeting = UUID()
        recorder.begin(meeting: meeting)
        recorder.waitForFiles()
        let empty = try bytes(meeting)
        feed(meeting, seconds: 6)
        recorder.waitForFiles()
        XCTAssertGreaterThan(try bytes(meeting), empty)
        recorder.end(meeting: meeting)
    }

    /// Its page is opened the moment it is stopped, with half a minute of it still to be written.
    func testAMeetingThatWasJustStoppedHasItsAudio() throws {
        recorder.setWriteDelay(YapMeetingAudioDelay.standard)
        addTeardownBlock { [recorder] in recorder.setWriteDelay(0) }
        for _ in 0..<5 {
            let meeting = UUID()
            recorder.begin(meeting: meeting)
            feed(meeting, seconds: 25)
            recorder.end(meeting: meeting)
            XCTAssertNil(recorder.recordingMeeting)
            XCTAssertEqual(try XCTUnwrap(YapMeetingAudioRecorder.stored(for: meeting)).timeline.duration, 25, accuracy: 0.05)
        }
    }

    func testTheLastMomentsOfAMeetingAreNotOnDiskYetAndCanGo() throws {
        recorder.setWriteDelay(YapMeetingAudioDelay.standard)
        addTeardownBlock { [recorder] in recorder.setWriteDelay(0) }
        let meeting = UUID()
        recorder.begin(meeting: meeting)
        recorder.waitForFiles()
        let empty = try bytes(meeting)
        feed(meeting, seconds: 6)
        recorder.waitForFiles()
        XCTAssertEqual(try bytes(meeting), empty)
        recorder.dropWindow(from: Date().addingTimeInterval(-60))
        feed(meeting, seconds: 1)
        recorder.end(meeting: meeting)
        recorder.waitForFiles()
        let stored = try XCTUnwrap(YapMeetingAudioRecorder.stored(for: meeting))
        XCTAssertEqual(stored.timeline.duration, 1, accuracy: 0.05)
        XCTAssertEqual(try AVAudioPlayer(contentsOf: stored.url).duration, 1, accuracy: 0.2)
    }

    /// The meeting is over and saved, and Ambient Listening goes on.
    func testAMeetingThatHasJustEndedIsShortened() throws {
        let kept = try keepAudio(seconds: 1).meeting
        let meeting = UUID()
        recorder.begin(meeting: meeting)
        feed(meeting, seconds: 4)
        // It was fed at once, and has to have taken that long.
        Thread.sleep(forTimeInterval: 3.5)
        recorder.end(meeting: meeting)
        recorder.waitForFiles()
        let whole = try XCTUnwrap(YapMeetingAudioRecorder.stored(for: meeting))
        let cutoff = try XCTUnwrap(whole.timeline.date(forAudioTime: whole.timeline.duration - 1))
        recorder.dropWindow(from: cutoff)
        recorder.waitForFiles()
        let short = try XCTUnwrap(YapMeetingAudioRecorder.stored(for: meeting))
        XCTAssertEqual(short.timeline.duration, whole.timeline.duration - 1, accuracy: 0.01)
        XCTAssertEqual(try AVAudioPlayer(contentsOf: short.url).duration, whole.timeline.duration - 1, accuracy: 0.2)
        XCTAssertTrue(try exists(kept) == (true, true))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: short.url.deletingLastPathComponent().path).count, 4)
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
        // Written as it comes, so that the disk refuses while the meeting is being recorded.
        return (YapMeetingAudioRecorder(store: { store }, writeDelay: 0), store)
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
