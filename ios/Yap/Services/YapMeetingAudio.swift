import AVFoundation
import Combine
import Foundation
import MediaPlayer
import UIKit
import YapCore

// A meeting's audio: kept as it is recorded, and played back on its page.
//
//   Recorder   `YapMeetingAudioRecorder` writes what the microphone delivers for a meeting,
//              and nothing else: not Ambient Listening before or after it, not a dictation
//              made during it, and nothing while it is paused.
//   Files      `meeting-audio/<meeting>.m4a` and `.json` in the app's own Application
//              Support, kept out of backups and encrypted until the iPhone is first
//              unlocked (`YapMeetingAudioStore`).
//   Player     `YapMeetingPlayback` plays it, and keeps the place in the meeting that a
//              scrub platter shows. Not while Privacy Lock is on
//              (`YapMeetingPlaybackGate`).
//   Lock Screen  `YapMeetingNowPlaying` puts what is playing there, and takes what is
//              pressed there and on AirPods.
//   Stem       `YapMeetingStem` makes a squeeze of an AirPods stem mute the meeting being
//              recorded, or mark the moment. Only when "AirPods Stem Pinch" is on.
//
// A meeting from the paired Mac is played by the same player, a piece at a time
// (`YapMacMeetingStream`).
//
// The audio never leaves this iPhone. Nothing here logs a title, a file name or a word.

// MARK: - Recorder

/// Writes the audio of the meeting being recorded to its file.
///
/// `append` is called on the capture's own queue with every buffer the capture takes in. It only
/// copies the samples; the file is written on a queue of its own, so the microphone never
/// waits for the disk.
///
/// While Yap looks out for Ghost Mode, what is written is `YapMeetingAudioDelay.standard` behind
/// (`setWriteDelay`), so that `dropWindow` finds what it takes away in memory. A meeting that is
/// stopped is written to its end at once.
final class YapMeetingAudioRecorder: @unchecked Sendable {
    static let shared = YapMeetingAudioRecorder()

    private let queue = DispatchQueue(label: "com.yap-dictate.ios.meeting-audio", qos: .utility)
    private let lock = NSLock()
    private let store: @Sendable () -> YapMeetingAudioStore?
    /// The meeting whose audio is being kept. Read as audio comes in. Not one whose
    /// audio could not be: it is given up as soon as that is known.
    private var recording: UUID?
    /// The meetings that have been stopped and are still on their way to their files. Under `lock`.
    private var finishing: Set<UUID> = []
    // Everything below is only touched on `queue`.
    private var file: AVAudioFile?
    private var fileMeeting: UUID?
    private var timeline = YapMeetingAudioTimeline()
    private var unsavedSeconds: Double = 0
    private var delay: YapMeetingAudioDelay
    private var isWriteScheduled = false
    /// The meeting whose file was closed last, and when: Ghost Mode may reach back into it.
    private var closed: (meeting: UUID, at: Date)?
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: YapMeetingAudioFiles.sampleRate,
        channels: 1,
        interleaved: false
    )

    /// - Parameter store: the app's own, unless a test brings one.
    init(
        store: @escaping @Sendable () -> YapMeetingAudioStore? = { YapMeetingAudioRecorder.store },
        writeDelay: TimeInterval = 0
    ) {
        self.store = store
        delay = YapMeetingAudioDelay(seconds: writeDelay)
    }

    /// How long what is recorded stays in memory before it is written: zero unless a window can
    /// take it back.
    func setWriteDelay(_ seconds: TimeInterval) {
        queue.async { [self] in
            delay.seconds = seconds
            writeDue()
        }
    }

    /// Where the audio is kept. `nil` when the app has no Application Support directory.
    static var store: YapMeetingAudioStore? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first.map {
            YapMeetingAudioStore(directory: $0.appendingPathComponent(YapMeetingAudioFiles.directoryName, isDirectory: true))
        }
    }

    /// The audio of `meeting` and when each stretch of it was recorded, once the meeting
    /// has been stopped. `nil` when none was kept. One that was stopped a moment ago is waited
    /// for: its last seconds are being written.
    static func stored(for meeting: UUID) -> (url: URL, timeline: YapMeetingAudioTimeline)? {
        shared.waitUntilWritten(meeting)
        return store?.stored(for: meeting)
    }

    private func waitUntilWritten(_ meeting: UUID) {
        lock.lock()
        let isFinishing = finishing.contains(meeting)
        lock.unlock()
        if isFinishing { queue.sync {} }
    }

    /// The meeting whose audio is being written right now.
    var recordingMeeting: UUID? {
        lock.lock()
        defer { lock.unlock() }
        return recording
    }

    /// A meeting has started and its audio is to be kept.
    func begin(meeting: UUID) {
        lock.lock()
        recording = meeting
        lock.unlock()
        queue.async { [self] in
            for piece in delay.takeAll() { write(piece) }
            closeFile()
            open(meeting)
        }
    }

    /// The meeting has stopped: what is still on its way to the file is written, and the
    /// file is closed. Nothing delivered after this is kept.
    func end(meeting: UUID) {
        lock.lock()
        // In one step: whoever sees that it is no longer recorded sees that it is being written.
        finishing.insert(meeting)
        if recording == meeting { recording = nil }
        lock.unlock()
        queue.async { [self] in
            defer {
                lock.lock()
                finishing.remove(meeting)
                lock.unlock()
            }
            guard fileMeeting == meeting else { return }
            for piece in delay.takeAll() { write(piece) }
            closeFile()
        }
    }

    /// `meeting` is no longer being recorded. Another that has begun since still is.
    private func giveUp(_ meeting: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if recording == meeting {
            recording = nil
        }
    }

    /// One buffer of 16 kHz audio that the capture took in for `meeting`. On the capture's own queue.
    func append(_ samples: UnsafeBufferPointer<Float>, meeting: UUID?) {
        guard let meeting, !samples.isEmpty else { return }
        lock.lock()
        let wanted = recording == meeting
        lock.unlock()
        guard wanted else { return }
        let copy = Array(samples)
        let arrived = Date()
        queue.async { [self] in
            guard fileMeeting == meeting else { return }
            delay.append(.init(samples: copy, endingAt: arrived))
            writeDue()
        }
    }

    /// Everything recorded from `cutoff` on goes: somebody nearby is in Ghost Mode.
    func dropWindow(from cutoff: Date) {
        queue.async { [self] in
            delay.cut(from: cutoff)
            // A meeting that ended just before that is in its file already.
            if let ended = closed, ended.at > cutoff {
                closed = nil
                shorten(ended.meeting, to: cutoff)
            }
        }
    }

    /// Deletes the audio of one meeting.
    func remove(meeting: UUID) {
        giveUp(meeting)
        queue.async { [self] in
            if fileMeeting == meeting {
                delay.removeAll()
                closeFile()
            }
            store()?.remove(meeting: meeting)
        }
    }

    /// Deletes the audio of every meeting. The one being recorded loses what was recorded
    /// of it so far, and its audio carries on from here.
    func removeAll() {
        queue.async { [self] in
            let current = fileMeeting
            delay.removeAll()
            let isProtected = closeFile()
            store()?.prune(meetings: [], recording: nil, budget: 0)
            if let current, isProtected {
                open(current)
            }
        }
    }

    /// Waits until everything asked for so far has been done to the files. For tests.
    func waitForFiles() {
        queue.sync {}
    }

    /// Deletes the audio of meetings that are gone, and then the oldest until what is
    /// left fits (`YapMeetingAudioFiles.evictions`).
    func prune(meetings: Set<UUID>, budget: Int = YapMeetingAudioFiles.byteBudget) {
        let current = recordingMeeting
        queue.async { [self] in
            let gone = store()?.prune(meetings: meetings, recording: current, budget: budget) ?? 0
            if gone > 0 {
                yapLog(.app, "meeting.audio_pruned", ["count": gone])
            }
        }
    }

    // MARK: On the Queue

    private func writeDue() {
        for piece in delay.due(at: Date()) { write(piece) }
        // Nothing may come after this for a long while, when the meeting is paused.
        guard !delay.isEmpty, !isWriteScheduled else { return }
        isWriteScheduled = true
        queue.asyncAfter(deadline: .now() + max(0.1, delay.seconds)) { [weak self] in
            guard let self else { return }
            self.isWriteScheduled = false
            self.writeDue()
        }
    }

    private static let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: YapMeetingAudioFiles.sampleRate,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: YapMeetingAudioFiles.bitRate
    ]

    private func open(_ meeting: UUID) {
        guard let store = store(), let format else {
            giveUp(meeting)
            return
        }
        do {
            try store.prepareDirectory()
            store.remove(meeting: meeting)
            let created = try AVAudioFile(
                forWriting: store.audioURL(for: meeting),
                settings: Self.settings,
                commonFormat: format.commonFormat,
                interleaved: false
            )
            // Before a sample is written to it. Without it, nothing is kept.
            try store.protectAudio(for: meeting)
            file = created
            fileMeeting = meeting
            timeline = YapMeetingAudioTimeline()
            unsavedSeconds = 0
            delay.removeAll()
        } catch {
            store.remove(meeting: meeting)
            file = nil
            fileMeeting = nil
            giveUp(meeting)
            yapLog(.app, "meeting.audio_failed", ["stage": "open", "code": YapDiagnosticLog.code(for: error)])
        }
    }

    /// Writes a closed file again without what was recorded from `cutoff` on. When that cannot be
    /// done the meeting is left without audio, and not with audio that was not to be kept.
    private func shorten(_ meeting: UUID, to cutoff: Date) {
        guard let store = store(), let format, let stored = store.stored(for: meeting) else { return }
        var timeline = stored.timeline
        let kept = timeline.cut(from: cutoff)
        guard kept < stored.timeline.duration else { return }
        guard kept > 0 else { return store.remove(meeting: meeting) }
        let copy = store.directory.appendingPathComponent("shortened-\(UUID().uuidString).tmp.m4a")
        defer { try? FileManager.default.removeItem(at: copy) }
        do {
            let source = try AVAudioFile(forReading: stored.url, commonFormat: format.commonFormat, interleaved: false)
            var left = AVAudioFramePosition(kept * source.processingFormat.sampleRate)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 16_384) else {
                return store.remove(meeting: meeting)
            }
            try autoreleasepool {
                let target = try AVAudioFile(
                    forWriting: copy, settings: Self.settings, commonFormat: format.commonFormat, interleaved: false)
                while left > 0 {
                    try source.read(into: buffer, frameCount: AVAudioFrameCount(min(left, 16_384)))
                    guard buffer.frameLength > 0 else { break }
                    try target.write(from: buffer)
                    left -= AVAudioFramePosition(buffer.frameLength)
                }
                if #available(iOS 18.0, *) { target.close() }
            }
            _ = try FileManager.default.replaceItemAt(stored.url, withItemAt: copy)
            try store.protectAudio(for: meeting)
            try store.saveTimeline(timeline, for: meeting)
        } catch {
            store.remove(meeting: meeting)
        }
    }

    private func write(_ piece: YapMeetingAudioDelay.Piece) {
        let samples = piece.samples
        guard fileMeeting != nil, let file, let format,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                channel.update(from: base, count: samples.count)
            }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        do {
            try file.write(from: buffer)
        } catch {
            // The disk is full, say. The meeting goes on; what was written is kept.
            yapLog(.app, "meeting.audio_failed", ["stage": "write", "code": YapDiagnosticLog.code(for: error)])
            closeFile()
            return
        }
        let seconds = Double(samples.count) / YapMeetingAudioFiles.sampleRate
        timeline.append(seconds: seconds, endingAt: piece.endingAt)
        unsavedSeconds += seconds
        if unsavedSeconds >= 15 {
            saveTimeline()
        }
    }

    /// `false` when the meeting's audio could not be protected, and is gone.
    @discardableResult
    private func closeFile() -> Bool {
        guard let meeting = fileMeeting else { return true }
        closed = (meeting, Date())
        if #available(iOS 18.0, *) {
            file?.close()
        }
        // The file is only complete once the writer has let go of it.
        file = nil
        saveTimeline()
        guard fileMeeting != nil else { return false }
        let seconds = timeline.duration
        fileMeeting = nil
        timeline = YapMeetingAudioTimeline()
        if seconds <= 0 {
            // Nothing was recorded: a meeting stopped at once, or one that was all pause.
            store()?.remove(meeting: meeting)
        }
        yapLog(.app, "meeting.audio_kept", ["seconds": Int(seconds)])
        return true
    }

    private func saveTimeline() {
        unsavedSeconds = 0
        guard let meeting = fileMeeting else { return }
        do {
            try store()?.saveTimeline(timeline, for: meeting)
        } catch is YapMeetingAudioStore.ProtectionError {
            // The store has deleted the meeting's audio. Nothing more of it is written.
            file = nil
            fileMeeting = nil
            timeline = YapMeetingAudioTimeline()
            giveUp(meeting)
            yapLog(.app, "meeting.audio_failed", ["stage": "protection"])
        } catch {
            yapLog(.app, "meeting.audio_failed", ["stage": "timeline", "code": YapDiagnosticLog.code(for: error)])
        }
    }
}

// MARK: - Player

/// The iPhone's proximity sensor. A test brings its own: a Simulator has none. It is switched by
/// `YapScreenAwakeCoordinator`, which uses it too, so that neither turns it off under the other.
struct YapProximitySensor {
    var setEnabled: @MainActor (Bool) -> Void
    var isNear: @MainActor () -> Bool

    static let device = YapProximitySensor(
        setEnabled: { YapScreenAwakeCoordinator.shared.watchForEar($0) },
        isNear: { UIDevice.current.proximityState }
    )
}

/// Plays a saved meeting, and keeps the place in it that the scrub platter shows.
///
/// The place is counted in seconds since the meeting began, on the wall clock: that is how
/// a turn, a mark and a photo say when they were. A meeting whose audio was kept plays it,
/// and skips whatever stretch the meeting was paused for. One whose audio was not kept (it
/// was recorded before audio was, or with "Keep Meeting Audio" off) still has a playhead:
/// Play moves it through the transcript at the speed it was said.
///
/// It never takes the microphone, and never changes the audio session while Yap is
/// listening or recording: it then plays through the session that is already there.
///
/// Play picks up the thread (`YapPlaybackThread`): at the start of the sentence it was paused
/// in, and further back after a longer pause. The place is kept between launches. Held to the
/// ear, the iPhone plays through its earpiece, and headphones taken out pause it.
///
/// A meeting from the Mac comes in pieces of half a minute (`load(stream:)`). Each has a player of
/// its own, which is ready before the one before it ends. While a piece is still on its way the
/// playhead waits (`isBuffering`). When the Mac locks the meeting, it stops here too.
///
/// It plays nothing, and holds no audio, while Privacy Lock is on: the gate stops and
/// unloads it the moment the lock comes on, and is asked again before every load and play.
@MainActor
final class YapMeetingPlayback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    /// Seconds into the meeting.
    @Published private(set) var position: Double = 0
    @Published private(set) var isPlaying = false
    /// The meeting's audio is on this iPhone.
    @Published private(set) var hasAudio = false
    /// How long the meeting is: once round the platter.
    @Published private(set) var duration: Double = 0
    /// Playing, with the next piece still on its way from the Mac.
    @Published private(set) var isBuffering = false
    /// How fast: one of `YapPlaybackRate.all`.
    @Published private(set) var rate: Double = 1

    private var player: AVAudioPlayer?
    /// The Mac's meeting that is loaded. `nil` for one of this iPhone's.
    private var stream: YapMacMeetingStream?
    private var streamRevision: String?
    /// The piece `player` plays, or that is waited for.
    private var pieceIndex = 0
    private var next: (index: Int, player: AVAudioPlayer, isScheduled: Bool)?
    /// When what is saved about Privacy Lock was last read, while a Mac's meeting plays.
    private var lockCheckedAt = Date.distantPast
    /// When the playhead was last put somewhere else, or a piece last looked for.
    private var lookedAt = Date.distantPast
    /// How long the Mac may stay away with somebody waiting for a piece. The audio session is held
    /// for it, and nothing is heard.
    private static let longestWait: TimeInterval = 30
    private static let lockCheckInterval: TimeInterval = 1
    private var waitsSince: Date?
    private var isStreaming: Bool { stream != nil && hasAudio }
    /// There is something to be heard, whether or not a piece of it is here.
    private var hasSound: Bool { player != nil || isStreaming }
    private var timeline = YapMeetingAudioTimeline()
    private var startedAt = Date()
    private var loaded: UUID?
    private var ticker: Timer?
    private var lastTick = Date()
    /// This player switched the audio session on, and switches it off again.
    private var ownsSession = false {
        didSet {
            if ownsSession {
                Self.sessionOwner = self
            } else if Self.sessionOwner === self {
                Self.sessionOwner = nil
            }
        }
    }
    private static weak var sessionOwner: YapMeetingPlayback?
    /// What this player switched the audio session on as, or tried to. A clip that has begun
    /// since has a later one, and the session is not switched off under it.
    private var audioSessionClaim: YapAudioSessionClaims.Claim?
    /// Play was pressed as the audio session was being switched off. The sound begins once
    /// that is over: `sessionWasSwitchedOff`.
    private var isWaitingForSession = false
    /// A meeting is being played back, through a session of its own.
    static var isUsingAudioSession: Bool { sessionOwner != nil }
    /// Whether Yap has the microphone right now.
    var isMicrophoneInUse: () -> Bool = { false }
    /// Has the audio session switched off, unless it has been claimed since or the engine is
    /// running. Not waited for, and may be called on any thread.
    var deactivateAudioSession: @Sendable (YapAudioSessionClaims.Claim) -> Void = { _ in }
    /// Each turn's place in the meeting: where Play may pick up, and a platter settle.
    var turns: [YapPlaybackTimeline.Turn] = []
    private let gate: YapMeetingPlaybackGate
    private let store: YapSharedStore
    /// When it was paused, in this launch or an earlier one. `nil` once the user has chosen
    /// a place themselves: Play then starts exactly there.
    private var pausedAt: Date?
    /// The playhead has moved since the place was last kept.
    private var hasMoved = false
    private var lastKept = Date()
    /// The proximity sensor is on for this player.
    private var watchesProximity = false {
        didSet {
            guard watchesProximity != oldValue else { return }
            if watchesProximity {
                Self.proximityOwner = self
            } else if let owner = Self.proximityOwner, owner !== self {
                // Another player has it on by now.
                return
            } else {
                Self.proximityOwner = nil
            }
            Self.sensor.setEnabled(watchesProximity)
        }
    }
    private static weak var proximityOwner: YapMeetingPlayback?
    static var sensor = YapProximitySensor.device
    /// Where the sound goes, as `AVAudioSession.Port` spells it. A test brings its own.
    static var outputs: @MainActor () -> [String] = deviceOutputs
    static let deviceOutputs: @MainActor () -> [String] = {
        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
    }
    /// Yap is in the background, where the sensor is always off.
    private var isInBackground = false
    /// The sound goes to the earpiece, or went there when it was paused with the iPhone locked:
    /// played again on the Lock Screen, it goes there again.
    private(set) var isAtEar = false
    /// The microphone came on while this played at the ear: the session is set up for the ear
    /// again once it is off.
    private(set) var hasLostSession = false
    /// What the Lock Screen knows this player by, also once it is gone.
    fileprivate let nowPlayingID = UUID()
    private var observers: [NSObjectProtocol] = []
    /// For as long as the player is there: Play may be pressed on the Lock Screen.
    private var appObservers: [NSObjectProtocol] = []

    deinit {
        (observers + appObservers).forEach(NotificationCenter.default.removeObserver)
        // Let go of without `stop`, playing or paused.
        if let audioSessionClaim {
            YapAudioSessionClaims.shared.relinquish(audioSessionClaim)
            deactivateAudioSession(audioSessionClaim)
        }
        let (id, hadSensor) = (nowPlayingID, watchesProximity)
        if Thread.isMainThread {
            MainActor.assumeIsolated { Self.cleanUp(after: id, hadSensor: hadSensor) }
        } else {
            Task { @MainActor in YapMeetingPlayback.cleanUp(after: id, hadSensor: hadSensor) }
        }
    }

    /// - Parameters:
    ///   - gate: the app's own, unless a test brings one.
    ///   - store: where the place in each meeting is kept: the app's own, unless a test
    ///     brings one.
    init(gate: YapMeetingPlaybackGate? = nil, store: YapSharedStore = .shared) {
        let gate = gate ?? .shared
        self.gate = gate
        self.store = store
        super.init()
        gate.register(self) { [weak self] in
            self?.unload()
        }
        YapAudiblePlayback.shared.register(self) { [weak self] in self?.isPlaying == true }
        appObservers = [
            (UIApplication.didEnterBackgroundNotification, true),
            (UIApplication.didBecomeActiveNotification, false)
        ].map { name, isInBackground in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isInBackground = isInBackground
                    self?.settleOutput()
                }
            }
        }
    }

    /// Where the playhead is, 0 to 1.
    var progress: Double {
        duration > 0 ? min(max(position / duration, 0), 1) : 0
    }

    /// Gets a meeting ready: its length, and its audio when that was kept.
    ///
    /// - Parameters:
    ///   - meeting: the recording on this iPhone, or `nil` for a meeting from the Mac.
    ///   - span: how long the meeting is, from its start to the last thing in it.
    func load(meeting: UUID?, startedAt: Date, span: Double) {
        guard !gate.isLocked else {
            unload()
            return
        }
        let span = span.isFinite ? max(0, span) : 0
        guard loaded != meeting || abs(duration - span) > 0.5 || self.startedAt != startedAt || stream != nil else { return }
        let isSame = loaded == meeting && stream == nil
        if !isSame {
            stop()
            position = 0
            pausedAt = nil
            hasMoved = false
        }
        leaveStream()
        loaded = meeting
        self.startedAt = startedAt
        duration = span
        guard !isSame || player == nil else { return }
        loadAudio(of: meeting)
        if !isSame, let meeting, let place = store.playbackPlace(for: meeting), place.position < duration {
            // Where it was left. Play goes back from here to pick up the thread.
            position = place.position
            pausedAt = place.pausedAt
        }
    }

    /// Gets a meeting from the Mac ready, or takes in what has changed about it. Nothing of its sound
    /// is asked for before Play.
    func load(stream: YapMacMeetingStream) {
        guard !gate.isLocked, let recording = stream.recording else {
            unload()
            return
        }
        guard self.stream !== stream || streamRevision != recording.audioRevision || duration != recording.duration else { return }
        if self.stream !== stream || streamRevision != recording.audioRevision {
            let place = self.stream === stream ? min(position, recording.duration) : 0
            stop()
            player = nil
            loaded = nil
            position = place
            pausedAt = nil
            hasMoved = false
        }
        self.stream = stream
        streamRevision = recording.audioRevision
        duration = recording.duration
        hasAudio = recording.hasSound
    }

    private func leaveStream() {
        dropNext()
        stream?.rest()
        stream = nil
        streamRevision = nil
        pieceIndex = 0
    }

    private func loadAudio(of meeting: UUID?) {
        player = nil
        hasAudio = false
        timeline = YapMeetingAudioTimeline()
        guard let meeting, YapMeetingAudioRecorder.shared.recordingMeeting != meeting,
              let stored = YapMeetingAudioRecorder.stored(for: meeting),
              let player = makePlayer(stored.url) else { return }
        self.player = player
        timeline = stored.timeline
        hasAudio = true
        // The platter is never shorter than the audio there is to play.
        if let end = stored.timeline.date(forAudioTime: stored.timeline.duration) {
            duration = max(duration, end.timeIntervalSince(startedAt))
        }
    }

    private func makePlayer(_ url: URL) -> AVAudioPlayer? {
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return nil }
        player.delegate = self
        // Only heeded when it is said before the player is got ready.
        player.enableRate = true
        player.rate = Float(rate)
        player.prepareToPlay()
        return player
    }

    /// Changes how fast it plays, at once.
    func setRate(_ rate: Double) {
        self.rate = YapPlaybackRate.valid(rate)
        player?.rate = Float(self.rate)
        // It was to begin when the piece before it would have ended.
        dropNext()
        YapMeetingNowPlaying.shared.update(self)
    }

    func toggle() {
        isPlaying ? pause() : play()
    }

    func play() {
        guard !gate.isLocked, duration > 0, !isPlaying else { return }
        var start = position
        if position >= duration - 0.05 {
            // At the end: Play starts again from the beginning.
            start = 0
        } else if let pausedAt {
            start = YapPlaybackThread.resume(
                from: position, pausedFor: Date().timeIntervalSince(pausedAt), turns: turns, duration: duration
            )
            if !isStreaming, !turns.contains(where: { $0.start == start }) {
                start = quietPlace(near: start, notAfter: position)
            }
        }
        if isStreaming {
            // As it is saved, too: the lock may have come on somewhere else.
            guard !store.loadPrivacyLockEnabled() else {
                unload()
                return
            }
            guard activateSession(atEar: isAtEar) else { return }
        } else if let player {
            // Locked, nothing says whether the iPhone is still at the ear: a meeting that was
            // paused there goes on there, and is settled once Yap is back.
            guard activateSession(atEar: isAtEar) else { return }
            player.currentTime = audioTime(for: start)
            guard isWaitingForSession || player.play() else {
                releaseSession()
                return
            }
        }
        position = start
        pausedAt = nil
        hasMoved = true
        isPlaying = true
        lastTick = Date()
        lastKept = lastTick
        let ticker = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard self != nil else {
                // Let go of while it was playing. `deinit` has seen to the rest.
                timer.invalidate()
                return
            }
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        RunLoop.main.add(ticker, forMode: .common)
        self.ticker = ticker
        startWatchingOutputs()
        if isStreaming, !isWaitingForSession { playPiece() }
        YapMeetingNowPlaying.shared.show(self)
    }

    func pause() {
        guard isPlaying else { return }
        player?.pause()
        halt()
        pausedAt = Date()
        keepPlace()
        YapMeetingNowPlaying.shared.show(self)
    }

    /// What pausing and coming to the end have in common.
    private func halt() {
        isPlaying = false
        isBuffering = false
        waitsSince = nil
        dropNext()
        stream?.rest()
        ticker?.invalidate()
        ticker = nil
        stopWatchingOutputs()
        releaseSession()
    }

    /// The page is going away.
    func stop() {
        pause()
        keepPlace()
        player?.stop()
        isAtEar = false
        YapMeetingNowPlaying.shared.clear(self)
    }

    /// Stops, and lets go of the meeting and its audio: Privacy Lock came on, or the audio
    /// is being deleted. `load` gets it ready again.
    func unload() {
        stop()
        leaveStream()
        player = nil
        loaded = nil
        timeline = YapMeetingAudioTimeline()
        hasAudio = false
        position = 0
        duration = 0
        turns = []
        pausedAt = nil
        hasMoved = false
    }

    /// Moves the playhead to `seconds` into the meeting.
    func seek(to seconds: Double) {
        scrub(to: seconds)
        if isPlaying, isBuffering { playPiece() }
        YapMeetingNowPlaying.shared.update(self)
    }

    /// The playhead is under a finger, at `seconds`. Exactly there: nothing snaps while it
    /// is being dragged, and the Lock Screen is only told where it ends up (`release`).
    func scrub(to seconds: Double) {
        let target = min(max(seconds.isFinite ? seconds : 0, 0), duration)
        position = target
        pausedAt = nil
        hasMoved = true
        lastTick = Date()
        if isStreaming {
            movePiece(to: target)
        } else if let player {
            player.currentTime = audioTime(for: target)
        }
    }

    // MARK: Pieces

    /// Puts the playhead in another piece. Nothing is asked for while a finger goes over them:
    /// `seek` does that, or `tick` when the finger has stopped.
    private func movePiece(to seconds: Double) {
        dropNext()
        lookedAt = Date()
        guard let recording = stream?.recording else { return }
        let index = recording.piece(at: seconds)
        if index == pieceIndex, let player {
            player.currentTime = min(max(0, seconds - recording.start(ofPiece: index)), max(0, player.duration - 0.01))
            return
        }
        player?.stop()
        player = nil
        pieceIndex = index
        isBuffering = isPlaying
    }

    /// Plays the piece the playhead is in, or waits for it.
    private func playPiece() {
        guard isPlaying, !isWaitingForSession, let stream, let recording = stream.recording else { return }
        guard !gate.isLocked, !store.loadPrivacyLockEnabled() else {
            unload()
            return
        }
        // The Lock Screen counts on by itself: it is told when the sound begins, when it has to wait,
        // and when a silence is gone past. Pausing and ending tell it themselves.
        let (wasBuffering, place) = (isBuffering, position)
        defer {
            if isPlaying, isBuffering != wasBuffering || position != place { YapMeetingNowPlaying.shared.update(self) }
        }
        lookedAt = Date()
        if let end = recording.endOfSilence(at: position) {
            guard end < duration - 0.05 else { return finished() }
            position = end
        }
        pieceIndex = recording.piece(at: position)
        stream.want(from: pieceIndex)
        player = nil
        guard let url = stream.piece(pieceIndex) else {
            isBuffering = true
            return
        }
        guard let made = makePlayer(url) else {
            stream.reject(pieceIndex)
            isBuffering = true
            return
        }
        made.currentTime = min(max(0, position - recording.start(ofPiece: pieceIndex)), max(0, made.duration - 0.01))
        player = made
        guard made.play() else {
            pause()
            return
        }
        isBuffering = false
        lastTick = Date()
    }

    private func dropNext() {
        next?.player.stop()
        next = nil
    }

    /// Has the piece after this one ready, and begins it to the moment this one ends.
    private func prepareNext(after player: AVAudioPlayer, in stream: YapMacMeetingStream, _ recording: YapMacMeetingRecording) {
        let index = pieceIndex + 1
        let left = (player.duration - player.currentTime) / rate
        guard left < 6, index < recording.pieceCount else { return }
        if next == nil {
            guard Date().timeIntervalSince(lookedAt) > 0.3 else { return }
            lookedAt = Date()
            guard let url = stream.piece(index), let made = makePlayer(url) else { return }
            next = (index, made, false)
        }
        guard let next, !next.isScheduled, left < 0.6 else { return }
        // It would begin by itself.
        guard !unloadIfLocked() else { return }
        self.next?.isScheduled = next.player.play(atTime: next.player.deviceCurrentTime + max(0, left))
    }

    /// Asks the gate, and what is saved: the lock may have come on in another process, which tells
    /// nobody here.
    private func unloadIfLocked() -> Bool {
        lockCheckedAt = Date()
        guard gate.isLocked || store.loadPrivacyLockEnabled() else { return false }
        unload()
        return true
    }

    /// A piece has been heard to its end.
    private func advance() {
        guard isPlaying, let stream, let recording = stream.recording, !unloadIfLocked() else { return }
        let index = pieceIndex + 1
        guard index < recording.pieceCount else { return finished() }
        pieceIndex = index
        position = min(recording.start(ofPiece: index), duration)
        guard let next, next.index == index, next.isScheduled || next.player.play() else {
            dropNext()
            playPiece()
            return
        }
        player = next.player
        self.next = nil
        stream.want(from: index)
    }

    private func tickPiece(_ now: Date) {
        guard let stream, let recording = stream.recording, recording.audioRevision == streamRevision else {
            // Locked or deleted on the Mac, or it is another recording now.
            unload()
            return
        }
        // Not at every tick: that would read the settings file twenty times a second.
        if gate.isLocked || now.timeIntervalSince(lockCheckedAt) >= Self.lockCheckInterval, unloadIfLocked() { return }
        stream.isPlaying()
        guard !isBuffering else {
            let since = waitsSince ?? now
            waitsSince = since
            if stream.status == .unreadable || (stream.status == .offline && now.timeIntervalSince(since) > Self.longestWait) {
                pause()
            } else if now.timeIntervalSince(lookedAt) > 0.2 {
                playPiece()
            }
            return
        }
        waitsSince = nil
        guard let player else { return }
        guard player.isPlaying else {
            // As below: something else has the sound. At its end `advance` goes on.
            if player.currentTime > 0 { pause() }
            return
        }
        position = min(max(recording.start(ofPiece: pieceIndex) + player.currentTime, 0), duration)
        if let end = recording.endOfSilence(at: position) {
            if end >= duration - 0.05 { finished() } else { seek(to: end) }
            return
        }
        prepareNext(after: player, in: stream, recording)
    }

    /// The platter has been let go of at `seconds`: it settles on the start of a turn that
    /// is as good as there.
    func release(at seconds: Double) {
        seek(to: YapPlaybackThread.settle(seconds, starts: turns.map(\.start), duration: duration))
    }

    /// Moves the playhead by `seconds`: fifteen back, fifteen on.
    func skip(_ seconds: Double) {
        seek(to: position + seconds)
    }

    /// Remembers where in the meeting the playhead is, for the next time it is opened. Not
    /// for a meeting from the Mac, which has no recording here.
    private func keepPlace() {
        guard hasMoved, let loaded, duration > 0 else { return }
        hasMoved = false
        lastKept = Date()
        store.notePlaybackPlace(meeting: loaded, position: position, duration: duration, at: pausedAt ?? lastKept)
    }

    /// The quiet between two words nearest to a place that no turn begins at. A few seconds
    /// of the audio are read for it.
    private func quietPlace(near place: Double, notAfter latest: Double) -> Double {
        guard place > 0, let url = player?.url, let file = try? AVAudioFile(forReading: url) else { return place }
        let rate = file.processingFormat.sampleRate
        let reach = YapPlaybackThread.quietReach
        let centre = audioTime(for: place)
        let from = max(0, centre - reach)
        let to = min(audioTime(for: latest), centre + reach / 2)
        guard rate > 0, to > from,
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount((to - from) * rate)
              ) else { return place }
        file.framePosition = min(AVAudioFramePosition(from * rate), file.length)
        guard (try? file.read(into: buffer, frameCount: buffer.frameCapacity)) != nil,
              let channel = buffer.floatChannelData?[0],
              let quiet = YapPlaybackThread.quietPoint(
                  in: Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))), sampleRate: rate
              ),
              let date = timeline.date(forAudioTime: from + quiet) else { return place }
        return min(max(date.timeIntervalSince(startedAt), 0), latest)
    }

    private func audioTime(for position: Double) -> Double {
        min(timeline.audioTime(for: startedAt.addingTimeInterval(position)), max(0, (player?.duration ?? 0) - 0.01))
    }

    private func tick() {
        guard isPlaying else { return }
        let now = Date()
        if hasLostSession || ((watchesProximity || isAtEar) && isMicrophoneInUse()) {
            // Something started recording: the audio session is no longer this player's. Or it
            // has stopped, and it is again.
            settleOutput()
            guard isPlaying else { return }
        }
        guard !isWaitingForSession else {
            lastTick = now
            return
        }
        if isStreaming {
            tickPiece(now)
        } else if let player {
            guard player.isPlaying else {
                // A call, or another app, has taken the sound: the playhead stops with it.
                // At the end `audioPlayerDidFinishPlaying` says so instead.
                if position < duration - 0.5, player.currentTime > 0 { pause() }
                return
            }
            if let date = timeline.date(forAudioTime: player.currentTime) {
                let last = position
                position = min(max(date.timeIntervalSince(startedAt), 0), duration)
                if abs(position - last) > 1 {
                    // Over a stretch the meeting was paused for: the Lock Screen counts on
                    // by itself, and would be behind from here.
                    YapMeetingNowPlaying.shared.update(self)
                }
            }
        } else {
            position = min(duration, position + now.timeIntervalSince(lastTick) * rate)
            if position >= duration {
                finished()
            }
        }
        lastTick = now
        if isPlaying, now.timeIntervalSince(lastKept) >= 15 {
            // In case iOS ends Yap while it plays.
            keepPlace()
            hasMoved = true
        }
    }

    private func finished() {
        halt()
        position = duration
        pausedAt = nil
        // Heard to the end: there is no place to come back to.
        hasMoved = true
        keepPlace()
        YapMeetingNowPlaying.shared.show(self)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let ended = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            // Not the audio of a meeting that has been unloaded since.
            guard let self, let current = self.player, ObjectIdentifier(current) == ended else { return }
            self.isStreaming ? self.advance() : self.finished()
        }
    }

    // MARK: Lock Screen

    /// What the Lock Screen may show of it. `nil` while Privacy Lock is on, and when there
    /// is nothing to be heard.
    var nowPlaying: YapNowPlaying? {
        YapNowPlaying(
            isLocked: gate.isLocked, hasAudio: hasAudio, isPlaying: isPlaying, position: position, duration: duration
        )
    }

    /// Whether what is pressed on the Lock Screen or on AirPods is done.
    var acceptsRemoteCommands: Bool {
        YapNowPlaying.accepts(isLocked: gate.isLocked, hasAudio: hasAudio)
    }

    // MARK: Ear & Headphones

    private func startWatchingOutputs() {
        guard hasSound, observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
            ) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                MainActor.assumeIsolated {
                    self?.routeChanged(raw.flatMap(AVAudioSession.RouteChangeReason.init))
                }
            },
            center.addObserver(
                forName: UIDevice.proximityStateDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.settleOutput()
                }
            }
        ]
        settleOutput()
    }

    /// The sensor goes off with it, always. That it was at the ear is kept only while the iPhone
    /// is locked, for Play on the Lock Screen: with Yap open, the sensor is asked again.
    private func stopWatchingOutputs() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        watchesProximity = false
        hasLostSession = false
        isAtEar = isInBackground && isAtEar
    }

    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        guard isPlaying else { return }
        if reason == .oldDeviceUnavailable {
            // AirPods taken out, a cable pulled: a meeting does not go on out loud.
            pause()
            return
        }
        settleOutput()
    }

    /// Switches the proximity sensor on or off, and the sound to the earpiece or the speaker,
    /// as things are now.
    ///
    /// In the background the sensor is off, and the sound stays where it is: a meeting held to
    /// the ear as the iPhone is locked does not go on out loud. It is settled again once Yap is
    /// back.
    ///
    /// When the session is the recorder's, which prefers the speaker, a meeting at the ear only
    /// goes on for as long as nobody else hears it. Otherwise it is paused.
    private func settleOutput() {
        if isPlaying, isAtEar, hasSound, !ownsSession || isMicrophoneInUse() {
            watchesProximity = false
            hasLostSession = ownsSession
            if !YapPlaybackEar.isPrivate(outputs: Self.outputs()) {
                pause()
            }
            return
        }
        let atEar: Bool
        if isInBackground {
            watchesProximity = false
            atEar = isAtEar
        } else {
            watchesProximity = YapPlaybackEar.watchesProximity(
                isPlaying: isPlaying,
                hasAudio: hasSound,
                ownsSession: ownsSession,
                isMicrophoneInUse: isMicrophoneInUse(),
                outputs: Self.outputs()
            )
            atEar = watchesProximity && Self.sensor.isNear()
        }
        let hadLostSession = hasLostSession
        hasLostSession = false
        guard atEar != isAtEar || hadLostSession else { return }
        isAtEar = atEar
        // Never while Yap is recording: the session is the recorder's. Nor under a clip that has
        // claimed it since. One that is waited for is set up when it is switched on.
        guard ownsSession, !isMicrophoneInUse(), !isWaitingForSession,
              let audioSessionClaim, YapAudioSessionClaims.shared.isCurrent(audioSessionClaim) else { return }
        do {
            try configureSession(atEar: atEar)
        } catch {
            yapLog(.audio, "playback.route_refused", ["ear": atEar, "code": YapDiagnosticLog.code(for: error)])
            if atEar, hadLostSession {
                // What is left is the recorder's session, which prefers the speaker.
                pause()
                return
            }
        }
        // A change of route can stop a player.
        if isPlaying, let player, !player.isPlaying {
            player.play()
        }
    }

    /// A player is gone. What it had switched on goes off, and it goes from the Lock Screen,
    /// unless another has them by now.
    private static func cleanUp(after id: UUID, hadSensor: Bool) {
        if hadSensor, proximityOwner == nil {
            sensor.setEnabled(false)
        }
        YapMeetingNowPlaying.shared.clear(id)
    }

    // MARK: Audio Session

    /// Yap is listening or recording: its audio session is the recorder's, and playback
    /// goes through it as it is. Otherwise the session is set up for playing, and given
    /// back when playing stops.
    ///
    /// Returns false when a meeting that belongs at the ear cannot be played there: it is then
    /// not played at all, rather than out loud. The recorder's session prefers the speaker, and
    /// is not changed under it: that one will do only when the sound goes to headphones or the
    /// earpiece as it is.
    private func activateSession(atEar: Bool) -> Bool {
        guard !isMicrophoneInUse() else {
            guard atEar, !YapPlaybackEar.isPrivate(outputs: Self.outputs()) else { return true }
            yapLog(.audio, "playback.ear_refused_while_recording")
            return false
        }
        // A release that the camera or an earlier Pause has left on the audio queue comes to
        // nothing from here on. One that is being carried out can take seconds: it is not
        // waited for on the main thread.
        let (claim, mustWait) = YapAudioSessionClaims.shared.claim { [weak self] claim in
            Task { @MainActor [weak self] in
                self?.sessionWasSwitchedOff(before: claim)
            }
        }
        audioSessionClaim = claim
        guard !mustWait else {
            ownsSession = true
            isWaitingForSession = true
            return true
        }
        return switchSessionOn(atEar: atEar)
    }

    /// The switching off that Play was pressed in the middle of is over: the sound begins.
    private func sessionWasSwitchedOff(before claim: YapAudioSessionClaims.Claim) {
        // Paused since, and perhaps played again.
        guard isWaitingForSession, claim == audioSessionClaim, hasSound else { return }
        isWaitingForSession = false
        ownsSession = false
        guard YapAudioSessionClaims.shared.isCurrent(claim) else {
            // A clip has the session by now.
            pause()
            return
        }
        // With the microphone on by now, it goes through the recorder's session.
        let isReady = isMicrophoneInUse() ? activateSession(atEar: isAtEar) : switchSessionOn(atEar: isAtEar)
        if isReady, isStreaming {
            playPiece()
        } else {
            guard isReady, player?.play() == true else {
                pause()
                return
            }
        }
        settleOutput()
        YapMeetingNowPlaying.shared.update(self)
    }

    /// Sets the session up for playing and switches it on, as `audioSessionClaim`.
    private func switchSessionOn(atEar: Bool) -> Bool {
        do {
            try configureSession(atEar: atEar)
            try AVAudioSession.sharedInstance().setActive(true, options: [])
            ownsSession = true
            return true
        } catch {
            ownsSession = false
            yapLog(.audio, "playback.session_refused", ["ear": atEar, "code": YapDiagnosticLog.code(for: error)])
            // The claim may have called off the camera's release: this one stands in for it.
            // Out loud the player still gets its try with the session as it is. The claim then
            // goes when that is refused too, or when it stops: now, it would cut the sound off.
            guard atEar else { return true }
            releaseSession()
            return false
        }
    }

    /// The earpiece is only to be had with `.playAndRecord`, and without `.defaultToSpeaker`.
    /// Nothing is recorded. Bluetooth is let in, so that AirPods put in meanwhile are heard.
    private func configureSession(atEar: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        if atEar {
            try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.allowBluetoothA2DP])
        } else {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
        }
    }

    /// Gives the session back, whether or not it could be switched on. By claim, and on the
    /// audio queue: a clip may have it by now.
    private func releaseSession() {
        ownsSession = false
        isWaitingForSession = false
        guard let claim = audioSessionClaim else { return }
        audioSessionClaim = nil
        // Something started listening while this played: the session is theirs now.
        guard !isMicrophoneInUse() else {
            YapAudioSessionClaims.shared.relinquish(claim)
            return
        }
        deactivateAudioSession(claim)
    }
}

// MARK: - Lock Screen

/// The meeting being played on the Lock Screen, in Control Center and on AirPods: play and
/// pause, fifteen seconds either way, and the place in it.
///
/// It says "Yap Meeting", never the meeting's title. Privacy Lock takes it down at once, with
/// the player (`YapMeetingPlayback.unload`), and nothing pressed there does anything then.
@MainActor
final class YapMeetingNowPlaying {
    static let shared = YapMeetingNowPlaying()

    private weak var player: YapMeetingPlayback?
    /// The player shown. Unlike `player` it still says which one that was when it is gone.
    private var shownID: UUID?
    private var targets: [(command: MPRemoteCommand, target: Any)] = []

    private init() {
        // Whatever has become of the player, the lock takes this down.
        YapMeetingPlaybackGate.shared.register(self) { [weak self] in
            self?.clear()
        }
    }

    /// `player` is the one the Lock Screen shows from here on.
    func show(_ player: YapMeetingPlayback) {
        guard player.nowPlaying != nil else {
            clear(player)
            return
        }
        self.player = player
        shownID = player.nowPlayingID
        if targets.isEmpty {
            connect()
        }
        update(player)
    }

    /// The place in it, or whether it plays, has changed. Nothing for a player that is not
    /// the one shown.
    func update(_ player: YapMeetingPlayback) {
        guard self.player === player else { return }
        guard let card = player.nowPlaying else {
            clear(player)
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: YapNowPlaying.title,
            MPMediaItemPropertyPlaybackDuration: card.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: card.elapsed,
            // The Lock Screen counts on by itself: not at all while a piece is waited for.
            MPNowPlayingInfoPropertyPlaybackRate: player.isBuffering ? 0.0 : card.rate * player.rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: player.rate,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
    }

    /// Takes `player` off the Lock Screen. Another that is shown there stays.
    func clear(_ player: YapMeetingPlayback) {
        clear(player.nowPlayingID)
    }

    /// The same for one that may be gone already.
    func clear(_ id: UUID) {
        guard shownID == id else { return }
        clear()
    }

    private func clear() {
        player = nil
        shownID = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        for (command, target) in targets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        targets = []
    }

    private func connect() {
        let center = MPRemoteCommandCenter.shared()
        let skip = YapNowPlaying.skipSeconds
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: skip)]
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: skip)]
        on(center.playCommand) { player, _ in
            player.play()
            return player.isPlaying
        }
        on(center.pauseCommand) { player, _ in
            player.pause()
            return true
        }
        on(center.togglePlayPauseCommand) { player, _ in
            let wasPlaying = player.isPlaying
            player.toggle()
            return player.isPlaying != wasPlaying
        }
        on(center.skipBackwardCommand) { player, _ in
            player.skip(-skip)
            return true
        }
        on(center.skipForwardCommand) { player, _ in
            player.skip(skip)
            return true
        }
        on(center.changePlaybackPositionCommand) { player, seconds in
            guard let seconds, seconds.isFinite else { return false }
            player.seek(to: seconds)
            return true
        }
    }

    /// `action` is given the place asked for, when the command names one.
    private func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (YapMeetingPlayback, Double?) -> Bool) {
        command.isEnabled = true
        let target = command.addTarget { event in
            let seconds = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            let perform: @Sendable () -> MPRemoteCommandHandlerStatus = {
                MainActor.assumeIsolated {
                    guard let player = YapMeetingNowPlaying.shared.player else { return .noActionableNowPlayingItem }
                    // Asked again here: Privacy Lock may have come on since it was pressed.
                    guard player.acceptsRemoteCommands else {
                        YapMeetingNowPlaying.shared.clear(player)
                        return .commandFailed
                    }
                    return action(player, seconds) ? .success : .commandFailed
                }
            }
            return Thread.isMainThread ? perform() : DispatchQueue.main.sync(execute: perform)
        }
        targets.append((command, target))
    }
}

// MARK: - Stem

/// iOS's input mute, which is the whole app's. A test brings its own.
struct YapInputMute {
    var isMuted: @MainActor () -> Bool
    var setMuted: @MainActor (Bool) throws -> Void

    static let application = YapInputMute(
        isMuted: {
            guard #available(iOS 17.0, *) else { return false }
            return AVAudioApplication.shared.isInputMuted
        },
        setMuted: { muted in
            guard #available(iOS 17.0, *) else { return }
            try AVAudioApplication.shared.setInputMuted(muted)
        }
    )
}

/// Makes a squeeze of an AirPods stem mute the meeting being recorded, which is its Pause, and
/// Pause in Yap the same as that squeeze: AirPods, the deck and the Lock Screen all agree. Or
/// makes it mark the moment. `YapStemMute` says what follows from what.
///
/// Off until `setMode` says otherwise. While it is off nothing is listened for, and iOS's input
/// mute is neither read nor set: a squeeze is whatever iOS makes of it. Switched off, it tries
/// once to lift the mute that is its own, and leaves alone one that is not.
///
/// While Privacy Lock is on, a squeeze changes nothing: the input mute is put back to what the
/// meeting has, so a paused meeting stays muted.
///
/// iOS may refuse to mute or unmute, as while the audio session changes hands. That is tried
/// again a few times, and then whenever the audio session or the meeting changes, until it is
/// done: also after the meeting, or the next dictation would hear nothing. Switching this off
/// ends that too.
@MainActor
final class YapMeetingStem {
    /// The stem was squeezed: the meeting is to be paused, or to go on.
    var onPauseChange: (Bool) -> Void = { _ in }
    /// The stem was squeezed to mark the moment.
    var onMark: () -> Void = {}

    private var state = YapStemMute() {
        didSet {
            // Here, so that nothing that ends the wait can leave its clock running.
            guard state.isUnmuteHeld != oldValue.isUnmuteHeld else { return }
            heldUnmute?.cancel()
            heldUnmute = state.isUnmuteHeld ? unmuteLater() : nil
        }
    }
    /// Resumes the meeting once no second squeeze can make a mark of the first.
    private var heldUnmute: Task<Void, Never>?
    private let input: YapInputMute
    private let retryDelays: [TimeInterval]
    private let heldUnmuteDelay: TimeInterval
    private let uptime: () -> TimeInterval
    private var observers: [NSObjectProtocol] = []
    /// What the input mute is known to be as far as Yap set it, or found it as it wanted it.
    /// `nil` before the first meeting, and while this is off. A squeeze that is not the meeting's
    /// to answer, during a dictation, does not change it: Yap does not undo that one.
    private(set) var appliedMuted: Bool?
    /// The input is muted because of Yap: it said so, or took the squeeze that did it for its own.
    /// Only such a mute is lifted when this is switched off.
    private(set) var ownsInputMute = false
    var desiredMuted: Bool { state.wantsInputMuted }
    /// iOS has refused, and the input mute is not what it is to be.
    private var isOutOfStep: Bool { appliedMuted != nil && appliedMuted != desiredMuted }
    private var isApplying = false
    private var retry: Task<Void, Never>?

    /// - Parameters:
    ///   - retryDelays: how long to wait before each further try, in seconds.
    ///   - heldUnmuteDelay: how long a squeeze that is to unmute waits for a second one.
    init(
        input: YapInputMute = .application, retryDelays: [TimeInterval] = [0.1, 0.3, 1, 3],
        heldUnmuteDelay: TimeInterval = YapStemPinchDetector.doublePinchWindow,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.input = input
        self.retryDelays = retryDelays
        self.heldUnmuteDelay = heldUnmuteDelay
        self.uptime = uptime
    }

    deinit {
        retry?.cancel()
        heldUnmute?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// "AirPods Stem Pinch" in Settings: what a squeeze does, or `nil` for nothing at all. Takes
    /// effect at once, also in the middle of a meeting. A meeting that a squeeze has paused stays
    /// paused when it is switched off: that is not a reason to start recording.
    func setMode(_ mode: YapAirPodsStemPinchMode?) {
        guard mode != state.mode else { return }
        state.mode = mode
        guard mode != nil else { return switchOff() }
        guard state.isRecording || isOutOfStep else { return }
        startObserving()
        sync()
    }

    /// Nothing is listened for, waited for or tried again from here on. A mute of Yap's own is
    /// lifted, in one try: if iOS refuses that, it stays. One that is not Yap's stays as well,
    /// and iOS is not even asked about it.
    private func switchOff() {
        retry?.cancel()
        retry = nil
        stopObserving()
        appliedMuted = nil
        guard ownsInputMute else { return }
        ownsInputMute = false
        do {
            try input.setMuted(false)
        } catch {
            yapLog(.audio, "stem.mute_refused", ["muted": false, "code": YapDiagnosticLog.code(for: error)])
        }
    }

    private func unmuteLater() -> Task<Void, Never> {
        Task { [weak self, heldUnmuteDelay] in
            try? await Task.sleep(nanoseconds: UInt64(heldUnmuteDelay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.state.releaseHeldUnmute() else { return }
            // Which comes back here with `setPaused`, and only that opens the input.
            self.onPauseChange(false)
        }
    }

    /// Privacy Lock was switched. While it is on, no squeeze pauses, resumes or marks a meeting.
    func setPrivacyLocked(_ locked: Bool) {
        state.isPrivacyLocked = locked
    }

    /// A meeting is being recorded, and is not paused.
    func begin() {
        state.isRecording = true
        state.isPaused = false
        guard state.mode != nil || isOutOfStep else { return }
        startObserving()
        sync()
    }

    /// The meeting has stopped. Whatever else listens is heard again.
    func end() {
        guard state.isRecording else { return }
        state.isRecording = false
        state.isPaused = false
        guard state.mode != nil || isOutOfStep else { return }
        sync()
    }

    /// The meeting's Pause was switched, here or by the stem.
    func setPaused(_ paused: Bool) {
        state.isPaused = paused
        guard state.isRecording, state.mode != nil || isOutOfStep else { return }
        sync()
    }

    /// A dictation has the microphone, or has given it back.
    func setDictating(_ dictating: Bool) {
        // A mute that iOS has refused to lift is not a squeeze.
        let wasOutOfStep = isOutOfStep
        state.isDictating = dictating
        guard (state.isRecording && state.mode != nil) || wasOutOfStep else { return }
        if !dictating, !wasOutOfStep, state.pause(afterDictationWithInputMuted: input.isMuted()) {
            ownsInputMute = true
            // Which comes back here with `setPaused`.
            onPauseChange(true)
            return
        }
        sync()
    }

    private func startObserving() {
        guard state.mode != nil, observers.isEmpty else { return }
        func on(_ name: Notification.Name, _ action: @escaping @MainActor (YapMeetingStem) -> Void) {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self { action(self) }
                }
            })
        }
        if #available(iOS 17.0, *) {
            on(AVAudioApplication.inputMuteStateChangeNotification) { $0.inputMuteChanged() }
        }
        for name in [
            AVAudioSession.routeChangeNotification,
            AVAudioSession.interruptionNotification,
            AVAudioSession.mediaServicesWereResetNotification,
            UIApplication.didBecomeActiveNotification
        ] {
            on(name) { $0.audioSessionChanged() }
        }
    }

    private func inputMuteChanged() {
        // Yap's own change: `apply` knows how that went.
        guard !isApplying else { return }
        guard !isOutOfStep else {
            if state.isUnmuteHeld, input.isMuted() {
                // iOS refused to mute again after the first squeeze. The second one has done it.
                ownsInputMute = true
                if state.squeezeAgain(at: uptime()).marks { onMark() }
            }
            // Either this has put it right, or it is a late notice of what was there before
            // iOS refused. The meeting's Pause is as the user left it in both cases.
            sync()
            return
        }
        // As it is now, and not as the notice says: one that was on its way while Pause was
        // pressed again is out of date.
        let muted = input.isMuted()
        let answer = state.squeeze(inputMuted: muted, at: uptime())
        // Privacy Lock is on, or the meeting stays muted: for a mark, or until it is known whether
        // there will be one.
        let isUndone = answer.pause == nil && !state.isDictating && muted != desiredMuted
        if answer.pause != nil || answer.marks || isUndone {
            // Taken for Yap's, to act on or to undo.
            ownsInputMute = muted
        }
        if state.mode?.mutes == false || isUndone {
            // iOS has switched the mute for the squeeze. The meeting is as it was, and so is the
            // mute.
            sync()
        }
        if let paused = answer.pause {
            onPauseChange(paused)
        }
        if answer.marks {
            onMark()
        }
    }

    /// What iOS refused before, it may do now.
    private func audioSessionChanged() {
        guard isOutOfStep, !isApplying else { return }
        sync()
    }

    /// Makes the input mute what it is to be, with all the tries there are.
    private func sync() {
        retry?.cancel()
        retry = nil
        apply(triesLeft: retryDelays[...])
    }

    private func apply(triesLeft delays: ArraySlice<TimeInterval>) {
        // Off: iOS is neither asked nor told.
        guard state.mode != nil else { return }
        let wanted = desiredMuted
        if input.isMuted() != wanted {
            isApplying = true
            defer { isApplying = false }
            do {
                try input.setMuted(wanted)
            } catch {
                // Pause works without it: the capture itself is held.
                yapLog(.audio, "stem.mute_refused", ["muted": wanted, "code": YapDiagnosticLog.code(for: error)])
                appliedMuted = !wanted
                guard let delay = delays.first else { return }
                retry = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    self?.apply(triesLeft: delays.dropFirst())
                }
                return
            }
            ownsInputMute = wanted
        } else if !wanted {
            ownsInputMute = false
        }
        appliedMuted = wanted
        if !state.isRecording {
            // Nothing is muted any more, and no meeting is there to be paused.
            stopObserving()
        }
    }

    private func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }
}
