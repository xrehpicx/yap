import AppKit
import CoreAudio
import CoreML
import Darwin
import FluidAudio
import Foundation

// MARK: - Circular Preview Buffer (O(1) append, zero memmove)

/// Fixed-capacity circular float buffer for live preview audio so trimming to the last 14 seconds
/// never copies ~900 KB of samples at 25 Hz.
final class PreviewFloatRing {
    private var storage: [Float]
    private var head: Int = 0
    private var count: Int = 0
    private(set) var startSessionSeconds: Double = 0
    let capacity: Int

    init(capacity: Int = 16_000 * 14) {
        self.capacity = max(1, capacity)
        self.storage = [Float](repeating: 0, count: self.capacity)
    }

    var isEmpty: Bool { count == 0 }

    func reset() {
        head = 0
        count = 0
        startSessionSeconds = 0
    }

    func append(_ samples: [Float], sessionSeconds: Double) {
        guard !samples.isEmpty else { return }
        if count == 0 {
            startSessionSeconds = max(0, sessionSeconds - Double(samples.count) / 16_000.0)
        }
        let n = samples.count
        if n >= capacity {
            let keepStart = n - capacity
            let dropped = count + keepStart
            startSessionSeconds += Double(dropped) / 16_000.0
            for i in 0..<capacity {
                storage[i] = samples[keepStart + i]
            }
            head = 0
            count = capacity
            return
        }
        let overflow = max(0, count + n - capacity)
        if overflow > 0 {
            head = (head + overflow) % capacity
            count -= overflow
            startSessionSeconds += Double(overflow) / 16_000.0
        }
        let tail = (head + count) % capacity
        let first = min(n, capacity - tail)
        for i in 0..<first {
            storage[tail + i] = samples[i]
        }
        let second = n - first
        if second > 0 {
            for i in 0..<second {
                storage[i] = samples[first + i]
            }
        }
        count += n
    }

    func drain() -> (samples: [Float], startSessionSeconds: Double) {
        guard count > 0 else { return ([], 0) }
        var out = [Float](repeating: 0, count: count)
        let first = min(count, capacity - head)
        for i in 0..<first {
            out[i] = storage[head + i]
        }
        let second = count - first
        if second > 0 {
            for i in 0..<second {
                out[first + i] = storage[i]
            }
        }
        let startSec = startSessionSeconds
        head = 0
        count = 0
        startSessionSeconds = 0
        return (out, startSec)
    }
}

// MARK: - Authenticated Local Unix Domain Socket IPC (Mode 0600 + Peer UID Check)

struct MeetingIPCRequest: Codable {
    let command: String // "start" | "stop" | "status" | "ambient-on" | "ambient-off" | "ambient-pause" | "ambient-resume" | "ambient-forget" | "ambient-status" | "reload-data"
    let title: String?
    let mode: String?
    let lang: String?
    let window: String?
    let minutes: Int?
    /// `YAP_HOOK_DEPTH` of the CLI process that sent this (set when a hook drives Yap), so events
    /// it causes carry the depth forward and the loop guard can stop runaway chains.
    let hookDepth: Int?
    /// Target of `loops-complete` / `loops-reopen` / `loops-dismiss`.
    let loopId: String?

    init(
        command: String,
        title: String? = nil,
        mode: String? = nil,
        lang: String? = nil,
        window: String? = nil,
        minutes: Int? = nil,
        hookDepth: Int? = nil,
        loopId: String? = nil
    ) {
        self.command = command
        self.title = title
        self.mode = mode
        self.lang = lang
        self.window = window
        self.minutes = minutes
        self.hookDepth = hookDepth
        self.loopId = loopId
    }
}

struct MeetingIPCResponse: Codable {
    let ok: Bool
    let sessionId: String?
    let message: String?
    let error: String?
}

enum MeetingIPC {
    static let socketURL: URL = Paths.support.appendingPathComponent("meeting.sock")

    /// True when a daemon is listening on the socket (connect succeeds). Lets the CLI tell
    /// "daemon not running" apart from "daemon slow to answer".
    static func isDaemonListening(socketURL: URL = MeetingIPC.socketURL) -> Bool {
        let path = socketURL.path
        guard FileManager.default.fileExists(atPath: path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < maxLen else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in pathBytes.enumerated() { raw[i] = b }
            raw[pathBytes.count] = 0
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, addrLen)
            }
        }
        return connRes == 0
    }

    /// Sends a synchronous authenticated request from the `yap` CLI to the running daemon.
    static func send(
        _ request: MeetingIPCRequest,
        socketURL: URL = MeetingIPC.socketURL,
        timeoutSeconds: Double = 5.0
    ) -> MeetingIPCResponse? {
        let path = socketURL.path
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var tv = timeval(tv_sec: Int(timeoutSeconds), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < maxLen else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in pathBytes.enumerated() { raw[i] = b }
            raw[pathBytes.count] = 0
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, addrLen)
            }
        }
        guard connRes == 0 else { return nil }

        guard var payload = try? JSONEncoder().encode(request) else { return nil }
        payload.append(0x0A)
        let wrote = payload.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return write(fd, base, raw.count)
        }
        guard wrote == payload.count else { return nil }
        shutdown(fd, SHUT_WR)

        var buf = [UInt8](repeating: 0, count: 4096)
        var respData = Data()
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            respData.append(contentsOf: buf[0..<n])
            if respData.count > 65_536 { break }
        }
        return try? JSONDecoder().decode(MeetingIPCResponse.self, from: respData)
    }
}

/// Per-user (`0600`) Unix domain socket server inside the Yap daemon that verifies peer UID via
/// `getpeereid` before accepting meeting start/stop commands.
final class MeetingIPCServer: @unchecked Sendable {
    private let socketURL: URL
    private let queue = DispatchQueue(label: "yap.meeting.ipc", qos: .userInitiated)
    private var serverFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let handler: (MeetingIPCRequest, @escaping (MeetingIPCResponse) -> Void) -> Void

    init(
        socketURL: URL = MeetingIPC.socketURL,
        handler: @escaping (MeetingIPCRequest, @escaping (MeetingIPCResponse) -> Void) -> Void
    ) {
        self.socketURL = socketURL
        self.handler = handler
    }

    func start() {
        let fm = FileManager.default
        try? fm.createDirectory(at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        unlink(socketURL.path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            Log.info("meeting-ipc: socket() failed errno=\(errno)")
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketURL.path.utf8)
        guard pathBytes.count < maxLen else {
            close(fd)
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in pathBytes.enumerated() { raw[i] = b }
            raw[pathBytes.count] = 0
        }

        // Restrict permissions before/immediately on bind so only the current user can connect.
        let oldMask = umask(0o177)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(oldMask)
        guard bindRes == 0 else {
            Log.info("meeting-ipc: bind() failed errno=\(errno)")
            close(fd)
            return
        }
        chmod(socketURL.path, 0o600)
        guard listen(fd, 8) == 0 else {
            Log.info("meeting-ipc: listen() failed errno=\(errno)")
            close(fd)
            unlink(socketURL.path)
            return
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        serverFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPending()
        }
        source.setCancelHandler { [weak self] in
            guard let self else { return }
            if self.serverFD >= 0 {
                close(self.serverFD)
                self.serverFD = -1
            }
            unlink(self.socketURL.path)
        }
        acceptSource = source
        source.resume()
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
    }

    deinit {
        stop()
    }

    private func acceptPending() {
        while serverFD >= 0 {
            let clientFD = accept(serverFD, nil, nil)
            if clientFD < 0 { break }
            handleClient(clientFD)
        }
    }

    private func handleClient(_ clientFD: Int32) {
        // On macOS/BSD, accepted sockets inherit O_NONBLOCK from the listening socket.
        // Clear O_NONBLOCK so read()/write() wait up to SO_RCVTIMEO instead of failing with EAGAIN.
        let cFlags = fcntl(clientFD, F_GETFL, 0)
        if cFlags >= 0 {
            _ = fcntl(clientFD, F_SETFL, cFlags & ~O_NONBLOCK)
        }

        // Authenticate peer UID using kernel-verified credentials (getpeereid).
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(clientFD, &euid, &egid) == 0, euid == geteuid() else {
            close(clientFD)
            return
        }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buf = [UInt8](repeating: 0, count: 4096)
        var reqData = Data()
        while true {
            let n = read(clientFD, &buf, buf.count)
            if n <= 0 { break }
            reqData.append(contentsOf: buf[0..<n])
            if buf[0..<n].contains(0x0A) || reqData.count > 16_384 { break }
        }
        guard let req = try? JSONDecoder().decode(MeetingIPCRequest.self, from: reqData) else {
            let errResp = MeetingIPCResponse(ok: false, sessionId: nil, message: nil, error: "Invalid request payload.")
            writeResponse(errResp, to: clientFD)
            close(clientFD)
            return
        }

        handler(req) { response in
            self.writeResponse(response, to: clientFD)
            close(clientFD)
        }
    }

    private func writeResponse(_ resp: MeetingIPCResponse, to fd: Int32) {
        guard var data = try? JSONEncoder().encode(resp) else { return }
        data.append(0x0A)
        _ = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return write(fd, base, raw.count)
        }
    }
}

// MARK: - Out-of-Process Off-ANE Live Preview Worker Client

/// Spawns `yap-helper meeting-preview` at `.utility` QoS with ALL sub-models strictly off the
/// Neural Engine (`.cpuAndGPU` / `.cpuOnly`), keeping zero preview model memory in the menu bar
/// daemon and freeing 100% of preview RAM immediately on `stop()`.
final class MeetingPreviewWorkerClient: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var isClosed = false
    private var isSuspended = false
    private var sessionInitialized = false
    /// Test seam: overrides the worker executable/arguments (production launches
    /// `yap-helper meeting-preview`).
    var launchOverrideForTesting: (executable: String, arguments: [String])?
    private var sessionCaptureMode: MeetingCaptureMode = .dualChannel
    private var sessionLocalDisplayName: String = "You"

    func configureSession(captureMode: MeetingCaptureMode, localDisplayName: String) {
        lock.lock()
        sessionCaptureMode = captureMode
        sessionLocalDisplayName = localDisplayName
        sessionInitialized = false
        lock.unlock()
    }

    /// Immediately pauses (`SIGSTOP`) the off-ANE preview worker while hold-to-talk dictation is
    /// active so GPU/CPU work never competes with key-up -> paste latency.
    func setSuspended(_ suspend: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let proc = process, proc.isRunning else {
            isSuspended = false
            return
        }
        guard isSuspended != suspend else { return }
        let sig: Int32 = suspend ? SIGSTOP : SIGCONT
        _ = kill(proc.processIdentifier, sig)
        isSuspended = suspend
    }

    func ingestDiarizedAudio(
        channel: MeetingChannel,
        samples16k: [Float],
        startSeconds: Double,
        systemSamplesForBleed: [Float]? = nil
    ) -> LiveMeetingPreviewEngine.ProcessReply? {
        guard !samples16k.isEmpty else { return nil }
        let tmpWav = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-preview-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }
        do {
            let wav = try PCM16WAVFile(creating: tmpWav, sampleRate: 16_000)
            try wav.append(floats: samples16k)
            wav.close(sync: false)
        } catch {
            return nil
        }

        var bleedWav: URL? = nil
        if let bleed = systemSamplesForBleed, !bleed.isEmpty {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("yap-preview-bleed-\(UUID().uuidString).wav")
            if let wav = try? PCM16WAVFile(creating: url, sampleRate: 16_000) {
                try? wav.append(floats: bleed)
                wav.close(sync: false)
                bleedWav = url
            }
        }
        defer { if let bleedWav { try? FileManager.default.removeItem(at: bleedWav) } }

        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, !isSuspended else { return nil }

        if process == nil || process?.isRunning == false {
            guard launchLocked() else { return nil }
            sessionInitialized = false
        }
        if !sessionInitialized {
            guard sendInitLocked() else { return nil }
            sessionInitialized = true
        }

        struct AudioReq: Encodable {
            let op: String
            let channel: String
            let wavPath: String
            let startSeconds: Double
            let bleedWavPath: String?
        }
        struct StreamResp: Decodable {
            let ok: Bool
            let upserted: [MeetingSegment]
            let removedIds: [String]
            let diarizerActive: Bool
        }
        let req = AudioReq(
            op: "audio",
            channel: channel.rawValue,
            wavPath: tmpWav.path,
            startSeconds: startSeconds,
            bleedWavPath: bleedWav?.path
        )
        guard let lineData = sendJSONLocked(req),
              let resp = try? JSONDecoder().decode(StreamResp.self, from: lineData),
              resp.ok
        else { return nil }

        return LiveMeetingPreviewEngine.ProcessReply(
            upserted: resp.upserted,
            removedIds: resp.removedIds,
            diarizerActive: resp.diarizerActive
        )
    }

    func transcribe(samples16k: [Float]) -> String? {
        transcribeWithWordTimes(samples16k: samples16k)?.text
    }

    /// The words, and when each was said where the model tells.
    func transcribeWithWordTimes(samples16k: [Float]) -> QuickRecapLiveASRResult? {
        guard !samples16k.isEmpty else { return nil }
        let tmpWav = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-preview-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }
        do {
            let wav = try PCM16WAVFile(creating: tmpWav, sampleRate: 16_000)
            try wav.append(floats: samples16k)
            wav.close(sync: false)
        } catch {
            return nil
        }

        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, !isSuspended else { return nil }

        if process == nil || process?.isRunning == false {
            guard launchLocked() else { return nil }
            sessionInitialized = false
        }

        struct PreviewReq: Encodable { let wavPath: String }
        struct PreviewResp: Decodable {
            let text: String?
            let words: [QuickRecapLiveASRWord]?
        }
        guard let lineData = sendJSONLocked(PreviewReq(wavPath: tmpWav.path)),
              let resp = try? JSONDecoder().decode(PreviewResp.self, from: lineData)
        else { return nil }
        guard let text = resp.text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return QuickRecapLiveASRResult(text: text, words: resp.words ?? [])
    }

    func stop() {
        lock.lock()
        isClosed = true
        terminateLocked()
        lock.unlock()
    }

    func resetForNewSession() {
        lock.lock()
        terminateLocked()
        isClosed = false
        sessionInitialized = false
        lock.unlock()
    }

    /// Test seam: launches the worker without sending any request.
    func launchForTesting() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return launchLocked()
    }

    /// Test seam: the live stderr handle (nil once terminated).
    var stderrHandleForTesting: FileHandle? {
        lock.lock(); defer { lock.unlock() }
        return stderrHandle
    }

    private func sendInitLocked() -> Bool {
        struct InitReq: Encodable {
            let op: String
            let captureMode: String
            let localDisplayName: String
        }
        struct InitResp: Decodable { let ok: Bool }
        guard let data = sendJSONLocked(InitReq(
            op: "init",
            captureMode: sessionCaptureMode.rawValue,
            localDisplayName: sessionLocalDisplayName
        )),
              let resp = try? JSONDecoder().decode(InitResp.self, from: data)
        else { return false }
        return resp.ok
    }

    private func sendJSONLocked<T: Encodable>(_ payload: T) -> Data? {
        guard let stdinHandle, let stdoutHandle else { return nil }
        guard var line = try? JSONEncoder().encode(payload) else { return nil }
        line.append(0x0A)
        do {
            try stdinHandle.write(contentsOf: line)
        } catch {
            terminateLocked()
            return nil
        }
        var lineData = Data()
        while true {
            let byte = (try? stdoutHandle.read(upToCount: 1)) ?? Data()
            if byte.isEmpty {
                terminateLocked()
                return nil
            }
            if byte[0] == 0x0A { break }
            lineData.append(byte)
            if lineData.count > 2_097_152 {
                terminateLocked()
                return nil
            }
        }
        return lineData
    }

    private func launchLocked() -> Bool {
        let executable = launchOverrideForTesting?.executable
            ?? Bundle.main.executablePath ?? CommandLine.arguments[0]
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = launchOverrideForTesting?.arguments ?? ["meeting-preview"]
        proc.qualityOfService = .utility

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Drain stderr so the worker can never block on pipe backpressure. The drain
        // self-detaches on EOF; previously it re-fired forever on the closed pipe and pinned
        // an fd_monitoring thread at 100% CPU after every meeting.
        PipeDrain.install(on: errPipe.fileHandleForReading)

        do {
            try proc.run()
            self.process = proc
            self.stdinHandle = inPipe.fileHandleForWriting
            self.stdoutHandle = outPipe.fileHandleForReading
            self.stderrHandle = errPipe.fileHandleForReading
            self.isSuspended = false
            return true
        } catch {
            PipeDrain.detach(errPipe.fileHandleForReading)
            Log.info("meeting-preview: failed to launch worker: \(error.localizedDescription)")
            return false
        }
    }

    private func terminateLocked() {
        try? stdinHandle?.close()
        stdinHandle = nil
        PipeDrain.detach(stdoutHandle)
        stdoutHandle = nil
        PipeDrain.detach(stderrHandle)
        stderrHandle = nil
        if let proc = process {
            if isSuspended && proc.isRunning {
                _ = kill(proc.processIdentifier, SIGCONT)
            }
            if proc.isRunning { proc.terminate() }
            process = nil
        }
        isSuspended = false
        sessionInitialized = false
    }
}

// MARK: - Main-Thread Meeting Controller

/// Main-thread coordinator for Meeting Recording, isolated off-ANE live preview, crash recovery,
/// and serialized FIFO child-process finalization (`yap-helper meeting-finalize`).
///
/// Guarantees ZERO latency regression on hold-to-talk dictation & TTS:
/// - Capture uses its own `MeetingRecorder` with lock-free SPSC ring buffers and disk chunking.
/// - Live preview runs in an isolated `.utility` child process (`yap-helper meeting-preview`)
///   with ALL Core ML sub-models strictly off the Neural Engine (`.cpuAndGPU`/`.cpuOnly`),
///   yielding immediately when `isDictationActive()` returns true, and exiting on `stop()`.
/// - Heavy diarization + ASR finalization runs one session at a time via a FIFO queue in a
///   `.utility` child process, keeping model memory out of the menu bar daemon.
final class MeetingController: @unchecked Sendable {
    private let recorder = MeetingRecorder()
    private let previewWorker = MeetingPreviewWorkerClient()
    private var tickTimer: Timer?
    private var previewTimer: Timer?
    private var activePreviewTask: Task<Void, Never>?

    // Serialized FIFO finalization queue (main-thread owned).
    private var finalizationQueue: [(dir: URL, config: Config, reason: MeetingFinalizedReason)] = []
    private var activeFinalizeProcess: Process?
    private(set) var activeFinalizingSessionId: String?

    // Fixed-capacity circular preview buffers (protected by previewLock).
    private let previewLock = NSLock()
    private let previewSysRing = PreviewFloatRing()
    private let previewMicRing = PreviewFloatRing()
    /// Ephemeral in-RAM Accessibility screen terms sampled sparsely while recording a meeting
    /// (zero screenshots, zero disk persistence, cleared as soon as the meeting finalizes).
    private let screenCollector = MeetingScreenContextCollector()
    private var sessionScreenTerms: [String: EphemeralScreenTerms] = [:]
    /// Read from current config so Manual Meetings honor the Screen Context setting dynamically.
    var isScreenContextEnabled: () -> Bool = { Config.load().screenContext }

    private(set) var isRecording = false {
        didSet { mirrorLiveMeeting() }
    }
    private(set) var isPaused = false
    /// Somebody nearby is in Ghost Mode, and nothing is recorded because of it.
    private(set) var isGhostPaused = false
    /// What Pause was left at, for when that is over.
    private var resumesAfterGhost = false
    private var activeSoloPauseEvent: MeetingPauseEvent?
    var localDisplayName: String = "You"
    private var isResumedSession = false
    private(set) var isFinalizing = false
    private(set) var isSettingUpModels = false
    private(set) var setupStatusMessage: String?
    private(set) var statusMessage: String?
    private(set) var elapsedSeconds: Double = 0
    private(set) var systemAudioWarning = false
    private(set) var liveSegments: [MeetingSegment] = []
    private(set) var liveSessionStartedAt: Date? {
        didSet { mirrorLiveMeeting() }
    }
    private(set) var liveSessionBaseSeconds: Double = 0
    /// When each second of the recording was. The meeting's own clock leaves out pauses and sleep.
    private var sessionClock: MeetingSessionClock?
    /// The same for what was recorded before it was resumed.
    private var earlierSessionClock: MeetingSessionClock?
    private(set) var activeSessionID: String? {
        didSet { mirrorLiveMeeting() }
    }
    private(set) var activeTitle: String = ""
    private(set) var activeCaptureMode: MeetingCaptureMode = .dualChannel
    private var activeSetupProcess: Process?

    /// IDs of sessions currently finalizing or waiting in the FIFO queue.
    var pendingFinalizingSessionIds: Set<String> {
        var ids = Set(finalizationQueue.map { $0.dir.lastPathComponent })
        if let active = activeFinalizingSessionId { ids.insert(active) }
        return ids
    }

    /// Checked before any live preview inference so dictation always gets full priority.
    var isDictationActive: () -> Bool = { false }
    /// Called on meaningful state transitions (start, stop, finalize, warning, new preview text).
    var onStateChange: (() -> Void)?
    /// Called at 1 Hz while recording to refresh UI timers without rewriting `state.json`.
    var onTick: (() -> Void)?
    /// Called on main with the finalized transcript and why this finalization happened.
    var onSessionFinalized: ((MeetingTranscriptDocument, MeetingFinalizedReason) -> Void)?
    /// Q6: Called on main as soon as `transcript.json` is written (before CED-Tiny, SenseVoice,
    /// and AAC archival finish), so the UI renders the full speaker-labeled transcript immediately.
    var onTranscriptReady: ((String, MeetingTranscriptDocument) -> Void)?
    /// M2: Called on main as ASR batches finish during finalization so the UI streams partial turns
    /// into `selectedMeetingLiveSegments` instead of showing a blank spinner.
    var onFinalizationPartialSegments: ((String, [MeetingSegment]) -> Void)?
    var onError: ((String) -> Void)?

    /// Precise meeting clock (paused time excluded) for pinning moments; not the 1 Hz UI value.
    var currentSessionSeconds: Double { isRecording ? recorder.elapsedSeconds : elapsedSeconds }

    /// Which meeting is being recorded, for threads that cannot ask the main one: `POST /v1/media`
    /// reads it on its own queue when it files a photo. Kept in step by the three properties that
    /// say a meeting is live, at the moment each changes, so it is never a start or a stop behind.
    let liveMeeting = PhoneSyncLiveMeetingSnapshot()

    private func mirrorLiveMeeting() {
        liveMeeting.update(isRecording: isRecording, sessionID: activeSessionID, startedAt: liveSessionStartedAt)
    }

    /// Snapshot of the actively recording meeting for Quick Catch-Up (5 / 10 / 15 min summary).
    func liveRecapInput() -> LiveMeetingRecapInput? {
        guard isRecording, let sessionId = activeSessionID else { return nil }
        return LiveMeetingRecapInput(
            sessionId: sessionId,
            title: activeTitle,
            startedAt: liveSessionStartedAt ?? Date().addingTimeInterval(-currentSessionSeconds),
            baseSeconds: liveSessionBaseSeconds,
            currentSessionSeconds: currentSessionSeconds,
            segments: liveSegments,
            clock: sessionClock,
            earlierClock: earlierSessionClock
        )
    }

    // MARK: Collaborative rooms

    /// The app-lifetime room engine (nil when Nearby is off). Set by `AppDelegate`.
    var collabManager: CollabSessionManager? {
        didSet { oldValue?.isSessionBusy = nil; collabManager?.isSessionBusy = { [weak self] id in self?.isBusy(id) ?? false } }
    }
    /// Latest room state, mirrored from the engine on the main thread.
    private(set) var collabSnapshot = CollabRoomSnapshot.idle
    /// The user's own microphone is muted, in a room or alone. Call audio is still recorded.
    var isCollabMuted: Bool { mute.isMuted }
    private var mute = MeetingMuteState()
    private let stemMute: MeetingStemMute
    private let busyLock = NSLock()
    private var busyIds: Set<String> = []

    var isInCollabRoom: Bool { collabSnapshot.isInLiveRoom }

    private func isBusy(_ id: String) -> Bool {
        busyLock.lock()
        defer { busyLock.unlock() }
        return busyIds.contains(id)
    }

    private func refreshBusyIds() {
        var ids = pendingFinalizingSessionIds
        if let active = activeSessionID { ids.insert(active) }
        busyLock.lock()
        busyIds = ids
        busyLock.unlock()
    }

    var level: Float { recorder.combinedLevel }
    var micLevel: Float { recorder.micLevel }
    var systemLevel: Float { recorder.systemLevel }

    /// The AirPods stem was squeezed to mark the moment. On the main thread.
    var onStemMark: (() -> Void)?

    /// "AirPods Stem Pinch" in Settings: what a squeeze does, or `nil` for nothing at all, which is
    /// how it begins. Takes effect at once, also while a meeting is recorded.
    func setStemPinchMode(_ mode: AirPodsStemPinchMode?) {
        stemMute.setMode(mode)
    }

    /// The microphone of the recording, for the picker on its deck.
    var openMicID: AudioDeviceID? { recorder.openMicID }
    var pickedMicID: AudioDeviceID? { recorder.pickedMicID }
    var onMicOpened: (() -> Void)? {
        get { recorder.onMicOpened }
        set { recorder.onMicOpened = newValue }
    }

    func selectMicrophone(_ id: AudioDeviceID?) {
        recorder.selectMicrophone(id)
    }

    init(stemMute: MeetingStemMute = MeetingStemMute()) {
        self.stemMute = stemMute
        stemMute.onMark = { [weak self] in
            guard let self, self.isRecording else { return }
            self.onStemMark?()
        }
        recorder.onSystemAudioPermissionWarning = { [weak self] warned in
            guard let self else { return }
            self.systemAudioWarning = warned
            self.onStateChange?()
        }
        recorder.onDiskError = { [weak self] message in
            guard let self else { return }
            self.isPaused = self.recorder.isPaused
            self.statusMessage = message
            self.onError?(message)
            self.onStateChange?()
        }
        recorder.onLiveAudio = { [weak self] channel, samples, sessionSec in
            self?.ingestLivePreviewAudio(channel: channel, samples: samples, sessionSeconds: sessionSec)
            self?.pairingAudioTap?(channel, samples, sessionSec)
        }
    }

    func start(
        title: String? = nil,
        captureMode: MeetingCaptureMode,
        excludeMediaApps: Bool = false,
        languageMode: MeetingLanguageMode,
        initialMicSamples: [Float] = []
    ) throws {
        guard !isRecording else {
            throw NSError(domain: "Yap", code: 10, userInfo: [NSLocalizedDescriptionKey: "A meeting is already being recorded."])
        }
        recorder.isAutoMicSwitchEnabled = Config.load().meetingAutoMicSwitch
        let started = try recorder.start(
            title: title,
            captureMode: captureMode,
            excludeMediaApps: excludeMediaApps,
            languageMode: languageMode,
            initialMicSamples: initialMicSamples
        )
        let preRollSec = Double(initialMicSamples.count) / MeetingRecorder.targetSampleRate
        isRecording = true
        isPaused = false
        activeSoloPauseEvent = nil
        isResumedSession = false
        liveSessionStartedAt = Date().addingTimeInterval(-preRollSec)
        liveSessionBaseSeconds = 0
        sessionClock = liveSessionStartedAt.map { MeetingSessionClock(startedAt: $0) }
        earlierSessionClock = nil
        activeSessionID = started.id
        activeTitle = started.title
        activeCaptureMode = recorder.activeCaptureMode
        elapsedSeconds = preRollSec
        systemAudioWarning = false
        liveSegments = []
        statusMessage = "Recording (\(activeCaptureMode == .dualChannel ? "Mic + System" : "Mic Only"))"
        screenCollector.clear()

        previewWorker.resetForNewSession()
        previewWorker.configureSession(captureMode: activeCaptureMode, localDisplayName: localDisplayName)
        previewLock.lock()
        previewSysRing.reset()
        previewMicRing.reset()
        if !initialMicSamples.isEmpty {
            previewMicRing.append(initialMicSamples, sessionSeconds: preRollSec)
        }
        previewLock.unlock()

        startTimers()
        attachCollab(sessionId: started.id)
        if initialMicSamples.count >= 16_000 {
            scheduleLivePreviewPass()
        }
        if !MeetingModelsSetup.isReady {
            ensureModelsReadyInBackground()
        }
        onStateChange?()
    }

    /// Resumes recording into an existing meeting folder, preserving its title, notes, and prior
    /// transcript turns while appending newly captured audio chunks seamlessly.
    @discardableResult
    func resume(
        sessionDirectory: URL,
        captureModeOverride: MeetingCaptureMode? = nil,
        excludeMediaApps: Bool = false,
        languageModeOverride: MeetingLanguageMode? = nil
    ) throws -> (id: String, title: String, existingNotes: String) {
        guard !isRecording else {
            throw NSError(domain: "Yap", code: 10, userInfo: [NSLocalizedDescriptionKey: "A meeting is already being recorded."])
        }
        let targetId = sessionDirectory.lastPathComponent
        guard !pendingFinalizingSessionIds.contains(targetId) else {
            throw NSError(domain: "Yap", code: 15, userInfo: [NSLocalizedDescriptionKey: "Wait for this meeting to finish finalizing before resuming."])
        }

        recorder.isAutoMicSwitchEnabled = Config.load().meetingAutoMicSwitch
        // Read before the folder is written to again.
        let earlierClock = MeetingStore.loadTranscript(in: sessionDirectory).flatMap(MeetingSessionClock.init(saved:))
        let resumed = try recorder.resume(
            sessionDirectory: sessionDirectory,
            captureModeOverride: captureModeOverride,
            excludeMediaApps: excludeMediaApps,
            languageModeOverride: languageModeOverride
        )
        isRecording = true
        isPaused = false
        activeSoloPauseEvent = nil
        isResumedSession = true
        liveSessionStartedAt = Date()
        liveSessionBaseSeconds = resumed.baseSeconds
        sessionClock = liveSessionStartedAt.map { MeetingSessionClock(baseSeconds: resumed.baseSeconds, startedAt: $0) }
        earlierSessionClock = earlierClock
        activeSessionID = resumed.id
        activeTitle = resumed.title
        activeCaptureMode = recorder.activeCaptureMode
        elapsedSeconds = resumed.baseSeconds
        systemAudioWarning = false
        liveSegments = resumed.existingSegments
        statusMessage = "Recording (\(activeCaptureMode == .dualChannel ? "Mic + System" : "Mic Only"))"
        screenCollector.clear()

        previewWorker.resetForNewSession()
        previewWorker.configureSession(captureMode: activeCaptureMode, localDisplayName: localDisplayName)
        previewLock.lock()
        previewSysRing.reset()
        previewMicRing.reset()
        previewLock.unlock()

        startTimers()
        attachCollab(sessionId: resumed.id)
        if !MeetingModelsSetup.isReady {
            ensureModelsReadyInBackground()
        }
        onStateChange?()
        return (resumed.id, resumed.title, resumed.existingNotes)
    }

    /// Downloads & compiles meeting diarization/ASR models in an isolated child process so
    /// stopping a meeting doesn't stall on first-time model downloads.
    func ensureModelsReadyInBackground() {
        guard !isSettingUpModels, !MeetingModelsSetup.isReady else { return }
        guard let exe = Bundle.main.executableURL ?? URL(string: "file://\(CommandLine.arguments[0])") else {
            return
        }
        isSettingUpModels = true
        setupStatusMessage = "Downloading diarization & voiceprint models…"
        onStateChange?()

        let proc = Process()
        proc.executableURL = exe
        proc.arguments = ["meeting-setup"]
        let errPipe = Pipe()
        proc.standardOutput = Pipe()
        proc.standardError = errPipe
        activeSetupProcess = proc

        PipeDrain.install(on: errPipe.fileHandleForReading) { [weak self] data in
            guard let line = String(data: data, encoding: .utf8) else { return }
            let trimmed = line.split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let range = trimmed.range(of: "meeting-setup: ") else { return }
            let msg = String(trimmed[range.upperBound...])
            DispatchQueue.main.async {
                guard let self, self.isSettingUpModels else { return }
                self.setupStatusMessage = msg
                self.onStateChange?()
            }
        }

        proc.terminationHandler = { [weak self] p in
            errPipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.activeSetupProcess = nil
                self.isSettingUpModels = false
                self.setupStatusMessage = p.terminationStatus == 0 ? nil : "Setup failed (try again)"
                self.onStateChange?()
            }
        }

        do {
            try proc.run()
        } catch {
            activeSetupProcess = nil
            isSettingUpModels = false
            setupStatusMessage = nil
            onStateChange?()
        }
    }

    func setPaused(_ paused: Bool) {
        guard isRecording else { return }
        if isInCollabRoom {
            // In a collaborative room, any participant can pause or resume recording for everyone.
            // Audio capture keeps its hardware clock running while sourceZeroGate silences mic & sys.
            collabManager?.setRoomPaused(paused)
            return
        }
        guard !isGhostPaused else {
            resumesAfterGhost = !paused
            return
        }
        applyPaused(paused)
    }

    private func applyPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        let atSec = recorder.elapsedSeconds
        sessionClock?.note(seconds: atSec, at: Date())
        let wallNow = ISO8601DateFormatter().string(from: Date())
        let actor = localDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "You" : localDisplayName
        recorder.setPaused(paused)
        isPaused = paused
        elapsedSeconds = recorder.elapsedSeconds
        if paused {
            activePreviewTask?.cancel()
            activePreviewTask = nil
            previewLock.lock()
            previewSysRing.reset()
            previewMicRing.reset()
            previewLock.unlock()
            let ev = MeetingPauseEvent(
                pausedBy: actor,
                pausedAtSessionSeconds: atSec,
                pausedAt: wallNow)
            activeSoloPauseEvent = ev
            if let dir = recorder.activeSessionDirectory {
                try? MeetingStore.appendManifestEvent(.pauseEvent(ev), in: dir)
            }
            statusMessage = "Paused"
        } else {
            if var ev = activeSoloPauseEvent {
                ev.resumedBy = actor
                ev.resumedAtSessionSeconds = max(ev.pausedAtSessionSeconds, atSec)
                ev.resumedAt = wallNow
                activeSoloPauseEvent = nil
                if let dir = recorder.activeSessionDirectory {
                    try? MeetingStore.appendManifestEvent(.pauseEvent(ev), in: dir)
                }
            }
            statusMessage = "Recording (\(activeCaptureMode == .dualChannel ? "Mic + System" : "Mic Only"))"
        }
        onStateChange?()
    }

    // MARK: - Ghost Mode Nearby

    /// Somebody's beacon is being read.
    func holdWindow() { recorder.setHeld(isRecording) }
    func releaseWindow() { recorder.setHeld(false) }

    /// Takes back what was recorded from `cutoff` on, whoever said it, and pauses. The pause is
    /// saved like any other. In a room only this Mac's part of it is silent: what the others have
    /// been sent, and what they record themselves, is theirs.
    func dropWindow(from cutoff: Date) {
        guard isRecording, !isGhostPaused else { return }
        resumesAfterGhost = !isPaused
        if isInCollabRoom { recorder.sourceZeroGate.setRoomPaused(true) } else { applyPaused(true) }
        isGhostPaused = true
        if let from = recorder.dropWindow(from: cutoff) { liveSegments.removeAll { $0.end > from } }
        activePreviewTask?.cancel()
        activePreviewTask = nil
        previewLock.lock()
        previewSysRing.reset()
        previewMicRing.reset()
        previewLock.unlock()
        statusMessage = GhostCopy.meetingPaused
        onStateChange?()
    }

    func endWindow() {
        guard isGhostPaused else { return }
        isGhostPaused = false
        guard isRecording else { return }
        if isInCollabRoom {
            recorder.sourceZeroGate.setRoomPaused(collabSnapshot.isRoomPaused)
            statusMessage = collabSnapshot.isRoomPaused ? "Paused" : "Recording room"
        } else if resumesAfterGhost {
            applyPaused(false)
        } else {
            statusMessage = "Paused"
        }
        onStateChange?()
    }

    func togglePause() {
        setPaused(!isPaused)
    }

    // MARK: - Collaborative Room Controls

    private func attachCollab(sessionId: String) {
        refreshBusyIds()
        recorder.sourceZeroGate.setMuted(false)
        collabManager?.setMuted(false)
        mute.begin(at: stemMute.begin(gate: recorder.sourceZeroGate, onChange: { [weak self] muted, stamp in
            self?.applyMute(muted, at: stamp)
        }))
        recorder.sourceZeroGate.setRoomPaused(false)
        recorder.sourceZeroGate.setArmed(false)
        guard let manager = collabManager, let dir = recorder.activeSessionDirectory else {
            recorder.onCapturedPCM = nil
            return
        }
        recorder.onCapturedPCM = { [weak manager] channel, samples, start, ns in
            manager?.ingestLocal(channel: channel, samples: samples, startSampleIndex: start, monotonicNanos: ns)
        }
        manager.beginLocalSession(
            sessionId: sessionId, directory: dir, originNanos: recorder.sessionOriginMonotonicNanos, startedAt: Date())
    }

    /// Engine → controller (main thread): arms source-zeroing and mirrors shared room pause state.
    func collabSnapshotChanged(_ snapshot: CollabRoomSnapshot) {
        let wasLive = collabSnapshot.isInLiveRoom
        let wasRoomPaused = collabSnapshot.isRoomPaused
        collabSnapshot = snapshot
        recorder.sourceZeroGate.setArmed(isRecording && snapshot.isInLiveRoom)
        recorder.sourceZeroGate.setRoomPaused(isRecording && snapshot.isInLiveRoom && (snapshot.isRoomPaused || isGhostPaused))
        if snapshot.isInLiveRoom {
            if !wasLive && recorder.isPaused {
                recorder.setPaused(false)
                activeSoloPauseEvent = nil
            }
            isPaused = snapshot.isRoomPaused
            if snapshot.isRoomPaused {
                activePreviewTask?.cancel()
                activePreviewTask = nil
                previewLock.lock()
                previewSysRing.reset()
                previewMicRing.reset()
                previewLock.unlock()
                let who = snapshot.pausedByName ?? "Someone"
                statusMessage = isRecording ? "Paused by \(who)" : statusMessage
            } else if wasRoomPaused || !wasLive {
                statusMessage = isRecording ? "Recording room" : statusMessage
            }
            if wasLive != snapshot.isInLiveRoom || wasRoomPaused != snapshot.isRoomPaused {
                onStateChange?()
            }
        } else if wasLive {
            if isGhostPaused { recorder.setPaused(true) }
            isPaused = recorder.isPaused
            statusMessage = isRecording
                ? "Recording (\(activeCaptureMode == .dualChannel ? "Mic + System" : "Mic Only"))"
                : statusMessage
            onStateChange?()
        }
    }

    /// The participant bar's and the live header's Mute chip: zeroes this Mac's mic at the source
    /// (disk and network), and tells the AirPods.
    func setCollabMuted(_ muted: Bool) {
        guard isRecording, isCollabMuted != muted, let stamp = stemMute.setMuted(muted) else { return }
        applyMute(muted, at: stamp)
    }

    /// Mute as the chip or a squeeze of an AirPods stem left it. `stemMute` has closed or opened
    /// the source gate already. News that is older than what is shown changes nothing.
    private func applyMute(_ muted: Bool, at stamp: MeetingMuteStamp) {
        guard isRecording, mute.apply(muted, at: stamp) else { return }
        collabManager?.setMuted(muted)
        onStateChange?()
    }

    /// The recording is over: nothing stays muted for the next one.
    private func endMute() {
        stemMute.end()
        mute.end()
        recorder.sourceZeroGate.setMuted(false)
        collabManager?.setMuted(false)
    }

    /// Hold-to-talk dictation started/ended. Immediately yields (`SIGSTOP`/`SIGCONT`) the off-ANE
    /// live preview worker so dictation & MLX post-processing never contend on GPU/CPU. In a room
    /// the mic is also zeroed at the source for the span.
    /// Cheap enough for the hotkey path: one uncontended lock and one async enqueue.
    func setDictationActive(_ active: Bool) {
        previewWorker.setSuspended(active)
        guard isRecording, isInCollabRoom || !active else { return }
        recorder.sourceZeroGate.setDictating(active)
        collabManager?.setDictationActive(active)
    }

    /// Yap speaks in the user's own voice: the microphone track is silent until it is done.
    /// Holds for a meeting that starts meanwhile, too.
    func setReadBackActive(_ active: Bool) {
        recorder.sourceZeroGate.setReadBack(active)
    }

    /// A caption broadcast by the room's host (peers only).
    func appendRoomCaption(_ segment: MeetingSegment) {
        guard isRecording else { return }
        if let idx = liveSegments.firstIndex(where: { $0.id == segment.id }) {
            liveSegments[idx] = segment
        } else if let ins = liveSegments.firstIndex(where: { $0.start > segment.start }) {
            liveSegments.insert(segment, at: ins)
        } else {
            liveSegments.append(segment)
        }
        onTick?()
    }

    /// M1: Bulk catch-up segments sent by the room host right after joining an active room.
    /// Merges into `liveSegments` in chronological order without duplicates so the joiner sees
    /// full conversation context in < 0.5 s.
    func mergeRoomCatchUpSegments(_ segments: [MeetingSegment]) {
        guard !segments.isEmpty else { return }
        var byId = Dictionary(liveSegments.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for seg in segments {
            byId[seg.id] = seg
        }
        liveSegments = byId.values.sorted { a, b in
            if abs(a.start - b.start) > 1e-4 { return a.start < b.start }
            return a.id < b.id
        }
        onTick?()
    }

    /// Lid closing: leave the room gracefully (a host hands off to its standby) and flush every
    /// WAV. The caller then stops the local recording, which finalizes a local snapshot and
    /// leaves the session awaiting the room's final package.
    func prepareForSleep() {
        if isInCollabRoom {
            collabManager?.prepareForSleep()
        } else if isRecording {
            recorder.handleSystemSleep()
            isPaused = recorder.isPaused
            statusMessage = "Paused for system sleep"
            onStateChange?()
        }
    }

    func handleSystemWake() {
        guard isRecording, !isInCollabRoom else { return }
        recorder.handleSystemWake()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            guard let self, self.isRecording, !self.isInCollabRoom else { return }
            self.isPaused = self.recorder.isPaused
            if !self.isPaused {
                self.statusMessage = "Recording (\(self.activeCaptureMode == .dualChannel ? "Mic + System" : "Mic Only"))"
            }
            self.onStateChange?()
        }
    }

    /// Stops recording and queues finalization. Returns `false` if the recording was discarded
    /// immediately because it was too short (< 0.8 s) and had no notes.
    @discardableResult
    func stop(
        config: Config,
        pendingExcludedSpanStart: TimeInterval? = nil,
        hasNotes: Bool = false,
        endRoomForAll: Bool = false
    ) -> Bool {
        guard isRecording else { return false }
        isGhostPaused = false
        stopTimers()
        activePreviewTask?.cancel()
        activePreviewTask = nil
        previewWorker.stop()

        // Stop capture first: its final drain reaches the room engine before we leave/end, so
        // the last words still stream to the host and standby.
        let stoppedResult = recorder.stop(pendingExcludedSpanStart: pendingExcludedSpanStart)
        recorder.sourceZeroGate.setRoomPaused(false)
        recorder.sourceZeroGate.setArmed(false)
        activeSoloPauseEvent = nil
        // Capture collab catch-up state before leaving/ending the room (M5 fast early-leave path).
        let leavingSnapshot = collabSnapshot
        let wasLeavingPeer = (leavingSnapshot.phase == .peer || leavingSnapshot.phase == .standbyHost)
        let hadHostLiveCatchUp = collabManager?.hasReceivedHostLiveCatchUp ?? false
        let currentLiveSegments = liveSegments
        let currentTitle = activeTitle

        if let manager = collabManager {
            switch collabSnapshot.phase {
            case .hosting:
                // Default for a host with other participants is to leave and hand off host to the
                // standby so everyone else can keep recording; endRoomForAll ends for everyone.
                if !endRoomForAll && collabSnapshot.participants.count >= 2 {
                    manager.leaveRoom(reason: "left")
                } else {
                    manager.endRoom()
                }
            case .standbyHost, .peer:
                manager.leaveRoom()
            default: break
            }
        }
        guard let stopped = stoppedResult else {
            recorder.onCapturedPCM = nil
            collabManager?.endLocalSession()
            endMute()
            isRecording = false
            isPaused = false
            onStateChange?()
            return false
        }
        let wasResumed = isResumedSession
        isRecording = false
        isPaused = false
        isResumedSession = false
        liveSessionStartedAt = nil
        liveSessionBaseSeconds = 0
        sessionClock = nil
        earlierSessionClock = nil
        activeSessionID = nil
        systemAudioWarning = false
        elapsedSeconds = stopped.durationSeconds
        recorder.onCapturedPCM = nil
        collabManager?.endLocalSession()
        endMute()
        refreshBusyIds()

        if !wasResumed && stopped.durationSeconds < 0.8 && !hasNotes
            && CollabSessionState.load(in: stopped.directory) == nil
        {
            screenCollector.clear()
            MeetingStore.discardSessionDirectory(stopped.directory)
            statusMessage = nil
            Log.info(String(format: "meeting: discarded empty short session %@ (%.2f s)", stopped.id, stopped.durationSeconds))
            onStateChange?()
            return false
        }

        // M5: Fast early-leave path ("join & leave for full context"):
        // When a peer leaves early with `awaitingFinalPackage` and already received fresh host
        // live-transcript catch-up (M1) with no substantial local speech requiring re-transcription,
        // publish the catch-up transcript immediately (< 50 ms) instead of freezing on a redundant
        // stale-PCM full finalization. The host's `FinalPackageOffer` still upgrades it cleanly.
        let diskState = CollabSessionState.load(in: stopped.directory)
        let hasCatchUp = hadHostLiveCatchUp || (diskState?.hasHostLiveCatchUp == true)
        if wasLeavingPeer && hasCatchUp {
            let diskLive = MeetingStore.readLiveSegments(in: stopped.directory)
            let catchUpSegments = !diskLive.isEmpty ? diskLive : currentLiveSegments
            if !catchUpSegments.isEmpty && !Self.localMicNeedsFullTranscription(in: stopped.directory, durationSeconds: stopped.durationSeconds) {
                screenCollector.clear()
                let fastDoc = Self.buildFastCatchUpDocument(
                    sessionId: stopped.id,
                    title: MeetingStore.loadTitleOverride(in: stopped.directory) ?? (currentTitle.isEmpty ? MeetingFormatting.defaultTitle() : currentTitle),
                    segments: catchUpSegments,
                    collabSnapshot: leavingSnapshot,
                    localDeviceId: leavingSnapshot.localDeviceId
                )
                try? MeetingStore.saveTranscript(fastDoc, in: stopped.directory)
                statusMessage = nil
                Log.info("collab room: fast early-leave published \(fastDoc.segments.count) host catch-up segment(s) for \(stopped.id.prefix(8)) (awaiting final room package)")
                onStateChange?()
                onSessionFinalized?(fastDoc, wasResumed ? .resumed : .initial)
                return true
            }
        }

        let capturedScreen = screenCollector.drain()
        if !capturedScreen.isEmpty {
            sessionScreenTerms[stopped.id] = capturedScreen
        }
        statusMessage = "Queued for diarization & transcription…"
        onStateChange?()

        enqueueFinalization(sessionDir: stopped.directory, config: config, reason: wasResumed ? .resumed : .initial)
        return true
    }

    /// M5: Returns `true` if this Mac's local mic captured enough active speech to warrant running
    /// full local ASR instead of publishing the host's live catch-up transcript immediately.
    static func localMicNeedsFullTranscription(in sessionDir: URL, durationSeconds: Double) -> Bool {
        let mic = MeetingStorageTier.loadChannelSamples(channel: .mic, in: sessionDir)
        guard !mic.isEmpty else { return false }
        let threshold: Float = durationSeconds < 15.0 ? 0.015 : 0.012
        let minActiveSeconds: Double = durationSeconds < 15.0 ? 1.2 : 1.5
        return MeetingASRRunner.activeAudioSpans(mic, thresholdRMS: threshold).activeSeconds >= minActiveSeconds
    }

    /// M5: Builds an immediate provisional `MeetingTranscriptDocument` from host live-transcript
    /// catch-up segments (`M1`) so a peer who joins & leaves for context sees full text in < 0.5 s.
    /// When the host finishes and sends `FinalPackageOffer`, `CollabFinalPackage.importPackage`
    /// atomically upgrades this transcript to the complete multi-mic version.
    static func buildFastCatchUpDocument(
        sessionId: String,
        title: String,
        segments: [MeetingSegment],
        collabSnapshot: CollabRoomSnapshot,
        localDeviceId: String
    ) -> MeetingTranscriptDocument {
        let now = ISO8601DateFormatter().string(from: Date())
        let localLower = localDeviceId.lowercased()
        let localSpeakerId = localLower.isEmpty ? nil : MeetingMultiMicFusion.speakerId(forDevice: localLower)

        var speakerOrder: [String] = []
        var speakerLabels: [String: String] = [:]
        var speakerSeconds: [String: Double] = [:]
        var speakerTurns: [String: Int] = [:]
        var speakerWords: [String: Int] = [:]

        let cleanedSegments: [MeetingSegment] = segments
            .sorted { a, b in
                if abs(a.start - b.start) > 1e-4 { return a.start < b.start }
                return a.id < b.id
            }
            .map { seg in
                var c = seg
                let label = seg.speakerLabel
                    .replacingOccurrences(of: " (live)", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                c.speakerLabel = label.isEmpty ? seg.speakerLabel : label
                if speakerLabels[c.speakerId] == nil {
                    speakerOrder.append(c.speakerId)
                    speakerLabels[c.speakerId] = c.speakerLabel
                }
                speakerSeconds[c.speakerId, default: 0] += max(0, c.end - c.start)
                speakerTurns[c.speakerId, default: 0] += 1
                speakerWords[c.speakerId, default: 0] += c.text.split(whereSeparator: \.isWhitespace).count
                return c
            }

        let speakers: [MeetingSpeaker] = speakerOrder.map { sid in
            let isYou = (localSpeakerId != nil && sid == localSpeakerId) || speakerLabels[sid] == "You"
            let deviceId: String? = sid.hasPrefix("ROOM_") ? String(sid.dropFirst("ROOM_".count)).lowercased() : nil
            return MeetingSpeaker(
                id: sid,
                displayName: speakerLabels[sid] ?? sid,
                isYou: isYou,
                totalSpeakingSeconds: speakerSeconds[sid] ?? 0,
                turnCount: speakerTurns[sid] ?? 0,
                wordCount: speakerWords[sid] ?? 0,
                deviceId: deviceId,
                participantId: deviceId
            )
        }

        let totalWords = speakerWords.values.reduce(0, +)
        let duration = cleanedSegments.map(\.end).max() ?? 0
        var metrics = MeetingQualityMetadata()
        metrics.durationSeconds = duration
        metrics.wordCount = totalWords
        metrics.speakerCount = speakers.count
        metrics.captureMode = .singleMic

        let collabInfo: MeetingCollabInfo? = collabSnapshot.roomId.map { roomId in
            MeetingCollabInfo(
                roomId: roomId,
                hostDeviceId: collabSnapshot.hostDeviceId ?? "",
                hostEpoch: collabSnapshot.hostEpoch,
                participants: collabSnapshot.participants.map {
                    CollabParticipantInfo(deviceId: $0.deviceId, displayName: $0.displayName, role: $0.role, joinedAtSessionSeconds: nil)
                },
                localDeviceId: localLower,
                role: collabSnapshot.phase == .standbyHost ? .standbyHost : .peer,
                roomOffsetSeconds: nil
            )
        }

        return MeetingTranscriptDocument(
            id: sessionId,
            title: title,
            createdAt: now,
            endedAt: now,
            status: .completed,
            captureMode: .singleMic,
            languageMode: .auto,
            speakers: speakers,
            segments: cleanedSegments,
            metrics: metrics,
            collab: collabInfo
        )
    }

    /// Cleanly flushes and closes an active meeting on daemon quit (`SIGTERM` / `applicationWillTerminate`).
    func stopForShutdown(pendingExcludedSpanStart: TimeInterval? = nil) {
        stopTimers()
        activePreviewTask?.cancel()
        activePreviewTask = nil
        previewWorker.stop()
        if isRecording {
            collabManager?.prepareForSleep()
            _ = recorder.stop(pendingExcludedSpanStart: pendingExcludedSpanStart)
            endMute()
            recorder.onCapturedPCM = nil
            isRecording = false
            isPaused = false
            activeSessionID = nil
        }
        collabManager?.shutdown()
        finalizationQueue.removeAll()
        if let proc = activeFinalizeProcess, proc.isRunning {
            proc.terminate()
        }
        if let setup = activeSetupProcess, setup.isRunning {
            setup.terminate()
        }
    }

    func recordExcludedSpan(startUptime: TimeInterval, endUptime: TimeInterval) {
        guard isRecording else { return }
        recorder.recordExcludedSpan(startUptime: startUptime, endUptime: endUptime)
    }

    /// Nearby room check: the recorder's 16 kHz batches `(channel, samples, sessionSeconds)` on the
    /// writer queue. Must return at once.
    var pairingAudioTap: ((MeetingChannel, [Float], Double) -> Void)?
    /// Nearby room check: returns true when a live mic caption was a pairing phrase (the joining
    /// Mac's two words); it is then kept out of the live transcript. Any thread.
    var pairingSpeechFilter: ((MeetingSegment) -> Bool)?

    /// Any thread. Pairing audio (Yap Chime, spoken words) never reaches the transcript or Voice ID.
    func recordExcludedSessionSpan(startSessionSeconds: Double, endSessionSeconds: Double) {
        recorder.recordExcludedSessionSpan(startSessionSeconds: startSessionSeconds, endSessionSeconds: endSessionSeconds)
    }

    func renameActiveTitle(_ newTitle: String) {
        let clean = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRecording, !clean.isEmpty, let dir = recorder.activeSessionDirectory else { return }
        activeTitle = clean
        MeetingStore.saveTitleOverride(clean, in: dir)
        onStateChange?()
    }

    /// Enqueues a session directory for isolated child-process finalization (deduplicated, FIFO).
    /// Refuses to finalize a session that is currently recording.
    func finalizeSessionDirectory(_ dir: URL, config: Config) {
        let id = dir.lastPathComponent
        if id == activeSessionID || MeetingStore.isSessionLocked(dir) {
            onError?("Cannot finalize a meeting while it is actively recording.")
            return
        }
        if CollabSessionState.blocksLocalFinalize(dir) {
            onError?("This room meeting already has the host’s full transcript; re-transcribing this Mac’s partial audio would replace it.")
            return
        }
        enqueueFinalization(sessionDir: dir, config: config, reason: .recovered)
    }

    /// Scans on startup for unfinished sessions, repairs truncated WAV headers, and automatically
    /// re-queues sessions that were cleanly stopped (`.sessionEnd` present) before a daemon shutdown.
    @discardableResult
    func scanRecoverableSessions(autoQueueConfig: Config? = nil) -> [URL] {
        var excluding = pendingFinalizingSessionIds
        if let active = activeSessionID { excluding.insert(active) }
        let recoverable = MeetingStore.recoverInterruptedSessions(excludingIds: excluding)
        if !recoverable.isEmpty {
            Log.info("meeting: found \(recoverable.count) unfinished session(s)")
        }
        if let cfg = autoQueueConfig {
            for dir in recoverable {
                let events = MeetingStore.readManifest(in: dir)
                let hasCleanEnd = events.contains {
                    if case .sessionEnd = $0 { return true }
                    return false
                }
                if hasCleanEnd {
                    Log.info("meeting: auto-resuming finalization for cleanly-stopped session \(dir.lastPathComponent)")
                    enqueueFinalization(sessionDir: dir, config: cfg, reason: .recovered)
                }
            }
        }
        return recoverable
    }

    // MARK: - Serialized FIFO Child-Process Finalization

    private func enqueueFinalization(sessionDir: URL, config: Config, reason: MeetingFinalizedReason) {
        let id = sessionDir.lastPathComponent
        if activeFinalizingSessionId == id || finalizationQueue.contains(where: { $0.dir.lastPathComponent == id }) {
            return
        }
        // Never clobber a room package that already replaced this Mac's partial recording.
        if CollabSessionState.blocksLocalFinalize(sessionDir) { return }
        finalizationQueue.append((sessionDir, config, reason))
        refreshBusyIds()
        drainFinalizationQueue()
    }

    /// After a local finalize: a room this Mac hosted (or took over) is packaged and delivered.
    private func publishRoomPackageIfHost(_ sessionDir: URL) {
        guard let manager = collabManager, let state = CollabSessionState.load(in: sessionDir),
              state.role == .host, state.phase == .live || state.phase == .hostFinal
        else { return }
        guard CollabFinalPackage.isSafeToPublish(sessionDir: sessionDir) else {
            Log.info("collab room: refusing to publish empty transcript package for session \(sessionDir.lastPathComponent) while audio.m4a has substantial duration")
            return
        }
        manager.publishFinalPackage(sessionId: sessionDir.lastPathComponent)
    }

    private func drainFinalizationQueue() {
        guard activeFinalizeProcess == nil else {
            if !finalizationQueue.isEmpty {
                statusMessage = "Diarizing & transcribing… (\(finalizationQueue.count) queued)"
                onStateChange?()
            }
            return
        }
        guard !finalizationQueue.isEmpty else {
            isFinalizing = false
            activeFinalizingSessionId = nil
            statusMessage = nil
            refreshBusyIds()
            onStateChange?()
            return
        }

        let next = finalizationQueue.removeFirst()
        let sessionDir = next.dir
        let config = next.config
        let reason = next.reason
        let sessionId = sessionDir.lastPathComponent

        isFinalizing = true
        activeFinalizingSessionId = sessionId
        statusMessage = finalizationQueue.isEmpty
            ? "Diarizing & transcribing meeting…"
            : "Diarizing & transcribing meeting… (\(finalizationQueue.count) queued)"
        onStateChange?()

        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let asrModel: String = config.meetingLanguage == .multilingual
            ? MeetingASREngineID.mlxQwen3ASR.rawValue
            : config.meetingASRModel
        let diarizer = config.meetingDiarizer
        let excludeFlag = config.meetingExcludeDictation

        let isInteractive = (reason == .initial || reason == .resumed)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        var args = [
            "meeting-finalize",
            "--session", sessionDir.path,
            "--asr", asrModel,
            "--diarizer", diarizer,
            "--lang", config.meetingLanguage.rawValue,
        ]
        if !excludeFlag {
            args.append("--include-dictation")
        }
        proc.arguments = args
        // Q1: Interactive user-waited finalizations run at `.userInitiated` QoS instead of `.utility`.
        proc.qualityOfService = isInteractive ? .userInitiated : .utility

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Line-buffered stderr parser so structured `[TranscriptReady]` (Q6) and `[PartialSegments]`
        // (M2) markers are never torn across pipe read boundaries.
        final class StderrLineAccumulator: @unchecked Sendable {
            private let lock = NSLock()
            private var buffer = Data()

            func append(_ data: Data) -> [String] {
                lock.lock()
                defer { lock.unlock() }
                buffer.append(data)
                var lines: [String] = []
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    lines.append(String(decoding: lineData, as: UTF8.self))
                }
                return lines
            }

            func flushRemainder() -> String? {
                lock.lock()
                defer { lock.unlock() }
                guard !buffer.isEmpty else { return nil }
                let s = String(decoding: buffer, as: UTF8.self)
                buffer.removeAll()
                return s
            }
        }
        let lineAcc = StderrLineAccumulator()

        let handleStderrLine: @Sendable (String) -> Void = { [weak self] line in
            let cleaned = line.count > 24 && line[line.index(line.startIndex, offsetBy: 4)] == "-"
                ? String(line.dropFirst(24))
                : line
            guard !cleaned.isEmpty, !cleaned.hasPrefix("[Profiling]") else { return }

            if cleaned == MeetingFinalizeProgressProtocol.transcriptReadyMarker {
                // Q6: `transcript.json` is already on disk — publish it to the UI immediately
                // while CED-Tiny, SenseVoice, and AAC archival finish in the background.
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let earlyDoc = MeetingStore.loadTranscript(in: sessionDir) else { return }
                    DispatchQueue.main.async {
                        guard let self, self.activeFinalizingSessionId == sessionId else { return }
                        var updated = earlyDoc
                        if let ephemeralScreen = self.sessionScreenTerms[sessionId], !ephemeralScreen.isEmpty {
                            let vocabCtx = MeetingVocabularyContext.from(
                                config: config,
                                learned: LearnedStore.load(),
                                enrolledSpeakers: SpeakerVoiceprintStore.load(),
                                ephemeralScreen: ephemeralScreen)
                            MeetingVocabularyCorrector.apply(to: &updated, context: vocabCtx)
                        }
                        self.onTranscriptReady?(sessionId, updated)
                    }
                }
                return
            }

            if let partialSegs = MeetingFinalizeProgressProtocol.decodePartialSegments(from: cleaned) {
                // M2: Stream progressive partial turns into `selectedMeetingLiveSegments`.
                DispatchQueue.main.async {
                    guard let self, self.activeFinalizingSessionId == sessionId else { return }
                    self.onFinalizationPartialSegments?(sessionId, partialSegs)
                }
                return
            }

            DispatchQueue.main.async {
                guard let self, self.activeFinalizingSessionId == sessionId else { return }
                self.statusMessage = cleaned
                self.onTick?()
            }
        }

        // Stream progress lines from stderr into statusMessage (also prevents stderr pipe deadlock).
        PipeDrain.install(on: errPipe.fileHandleForReading) { data in
            for line in lineAcc.append(data) {
                handleStderrLine(line)
            }
        }

        activeFinalizeProcess = proc

        let waitQoS: DispatchQoS.QoSClass = isInteractive ? .userInitiated : .utility
        DispatchQueue.global(qos: waitQoS).async { [weak self] in
            guard let self else { return }
            let activityToken = ResourceUsageMonitor.shared.beginActivity(.meeting)
            let peakProbe = DispatchWorkItem {
                guard proc.isRunning else { return }
                ResourceUsageMonitor.shared.recordBurst(.meeting)
            }
            defer {
                peakProbe.cancel()
                ResourceUsageMonitor.shared.endActivity(activityToken, capturePeak: true)
            }
            do {
                try proc.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5, execute: peakProbe)
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                errPipe.fileHandleForReading.readabilityHandler = nil
                if let tail = lineAcc.flushRemainder() {
                    handleStderrLine(tail)
                }

                DispatchQueue.main.async {
                    self.activeFinalizeProcess = nil
                    self.activeFinalizingSessionId = nil
                    self.refreshBusyIds()
                    let enforceRetention = {
                        let activeId = self.activeSessionID
                        let budgetBytes = Int64(max(0.5, config.meetingStorageBudgetGB) * 1_073_741_824.0)
                        let maxAgeDays = config.meetingAudioRetentionDays > 0 ? config.meetingAudioRetentionDays : nil
                        DispatchQueue.global(qos: .utility).async {
                            _ = MeetingRetentionManager.enforcePolicy(
                                budgetBytes: budgetBytes,
                                maxAudioAgeDays: maxAgeDays,
                                activeSessionId: activeId)
                        }
                    }
                    let ephemeralScreen = self.sessionScreenTerms.removeValue(forKey: sessionId)
                    func applyEphemeralScreenIfNeeded(_ input: MeetingTranscriptDocument) -> MeetingTranscriptDocument {
                        guard let ephemeralScreen, !ephemeralScreen.isEmpty else { return input }
                        var updated = input
                        let vocabCtx = MeetingVocabularyContext.from(
                            config: config,
                            learned: LearnedStore.load(),
                            enrolledSpeakers: SpeakerVoiceprintStore.load(),
                            ephemeralScreen: ephemeralScreen)
                        MeetingVocabularyCorrector.apply(to: &updated, context: vocabCtx)
                        if updated.segments != input.segments {
                            try? MeetingStore.saveTranscript(updated, in: sessionDir)
                        }
                        return updated
                    }
                    if proc.terminationStatus == 0,
                       let doc = try? JSONDecoder().decode(MeetingTranscriptDocument.self, from: outData)
                    {
                        let finalDoc = applyEphemeralScreenIfNeeded(doc)
                        MeetingSpeakerCollapseMigrator.stampFinalized(sessionId: finalDoc.id)
                        self.publishRoomPackageIfHost(sessionDir)
                        self.onSessionFinalized?(finalDoc, reason)
                        enforceRetention()
                    } else if let saved = MeetingStore.loadTranscript(in: sessionDir) {
                        let finalDoc = applyEphemeralScreenIfNeeded(saved)
                        MeetingSpeakerCollapseMigrator.stampFinalized(sessionId: finalDoc.id)
                        self.publishRoomPackageIfHost(sessionDir)
                        self.onSessionFinalized?(finalDoc, reason)
                        enforceRetention()
                    } else {
                        self.onError?("Meeting finalization failed (exit \(proc.terminationStatus)). Audio is safely saved on disk; click Recover to retry.")
                    }
                    self.drainFinalizationQueue()
                }
            } catch {
                errPipe.fileHandleForReading.readabilityHandler = nil
                DispatchQueue.main.async {
                    self.sessionScreenTerms.removeValue(forKey: sessionId)
                    self.activeFinalizeProcess = nil
                    self.activeFinalizingSessionId = nil
                    self.onError?(error.localizedDescription)
                    self.drainFinalizationQueue()
                }
            }
        }
    }

    // MARK: - Live Elapsed Timer & Isolated Off-ANE Preview

    private func startTimers() {
        stopTimers()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, self.isRecording else { return }
            self.elapsedSeconds = self.recorder.elapsedSeconds
            self.sessionClock?.note(seconds: self.elapsedSeconds, at: Date())
            if !self.isPaused && self.isScreenContextEnabled() {
                self.screenCollector.sampleIfDue()
            }
            self.onTick?()
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer

        // Stream live diarized preview chunks every 1.5 s (or 7 s for collaborative rooms) when
        // recording is active and dictation is idle.
        let pTimer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, self.isRecording, !self.isPaused else { return }
            if self.collabSnapshot.phase == .hosting {
                if Int(self.elapsedSeconds) > 0 && Int(self.elapsedSeconds) % 7 == 0 {
                    self.scheduleLivePreviewPass()
                }
            } else {
                self.scheduleLivePreviewPass()
            }
        }
        pTimer.tolerance = 0.15
        RunLoop.main.add(pTimer, forMode: .common)
        previewTimer = pTimer
    }

    private func stopTimers() {
        tickTimer?.invalidate()
        tickTimer = nil
        previewTimer?.invalidate()
        previewTimer = nil
    }

    /// Host: transcribes the cleanest active room mic (1.5 s hysteresis) with the same isolated
    /// off-ANE worker and broadcasts the caption to every peer.
    private func scheduleRoomCaptionPass(sessionId: String) {
        guard let manager = collabManager else { return }
        previewLock.lock()
        previewSysRing.reset()
        previewMicRing.reset()
        previewLock.unlock()
        let worker = previewWorker
        activePreviewTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { DispatchQueue.main.async { self.activePreviewTask = nil } }
            guard !Task.isCancelled, !self.isDictationActive() else { return }
            let segment = manager.runCaptionPass { samples in
                self.isDictationActive() ? nil : worker.transcribe(samples16k: samples)
            }
            guard let segment, !Task.isCancelled else { return }
            if segment.channel != .system, self.pairingSpeechFilter?(segment) == true { return }
            await MainActor.run {
                guard self.isRecording, self.activeSessionID == sessionId else { return }
                self.liveSegments.append(segment)
                self.onTick?()
            }
        }
    }

    private func ingestLivePreviewAudio(channel: MeetingChannel, samples: [Float], sessionSeconds: Double) {
        previewLock.lock()
        defer { previewLock.unlock() }
        switch channel {
        case .system:
            previewSysRing.append(samples, sessionSeconds: sessionSeconds)
        case .mic:
            previewMicRing.append(samples, sessionSeconds: sessionSeconds)
        case .mixed:
            break
        }
    }

    private func scheduleLivePreviewPass() {
        guard isRecording, !isPaused, !isGhostPaused, activePreviewTask == nil, !isDictationActive() else { return }
        guard let sessionDir = recorder.activeSessionDirectory,
              let sessionId = activeSessionID
        else { return }
        switch collabSnapshot.phase {
        case .standbyHost, .peer:
            // Peers show the host's shared captions instead of running their own preview.
            previewLock.lock()
            previewSysRing.reset()
            previewMicRing.reset()
            previewLock.unlock()
            return
        case .hosting:
            scheduleRoomCaptionPass(sessionId: sessionId)
            return
        default:
            break
        }

        previewLock.lock()
        let (sysBuf, sysStart) = previewSysRing.drain()
        let (micBuf, micStart) = previewMicRing.drain()
        previewLock.unlock()

        let dual = activeCaptureMode == .dualChannel
        let hasSys = dual && sysBuf.count >= 4_800
        let hasMic = micBuf.count >= 4_800
        guard hasSys || hasMic else { return }

        let worker = self.previewWorker
        activePreviewTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                DispatchQueue.main.async { self.activePreviewTask = nil }
            }
            guard !Task.isCancelled, !self.isDictationActive() else { return }

            var allUpserts: [MeetingSegment] = []
            var allRemovals: [String] = []

            if hasSys, !Task.isCancelled, !self.isDictationActive() {
                if let reply = worker.ingestDiarizedAudio(
                    channel: .system, samples16k: sysBuf, startSeconds: sysStart
                ) {
                    allUpserts.append(contentsOf: reply.upserted)
                    allRemovals.append(contentsOf: reply.removedIds)
                    for seg in reply.upserted where !seg.isProvisional {
                        try? MeetingStore.appendLiveSegment(seg, in: sessionDir)
                    }
                }
            }
            if hasMic, !Task.isCancelled, !self.isDictationActive() {
                if let reply = worker.ingestDiarizedAudio(
                    channel: .mic,
                    samples16k: micBuf,
                    startSeconds: micStart,
                    systemSamplesForBleed: dual && !sysBuf.isEmpty ? sysBuf : nil
                ) {
                    let filtered = reply.upserted.filter { self.pairingSpeechFilter?($0) != true }
                    allUpserts.append(contentsOf: filtered)
                    allRemovals.append(contentsOf: reply.removedIds)
                    for seg in filtered where !seg.isProvisional {
                        try? MeetingStore.appendLiveSegment(seg, in: sessionDir)
                    }
                }
            }

            guard (!allUpserts.isEmpty || !allRemovals.isEmpty), !Task.isCancelled else { return }
            let upserts = allUpserts
            let removals = Set(allRemovals)
            await MainActor.run {
                guard self.isRecording, self.activeSessionID == sessionId else { return }
                self.applyLivePreviewDelta(upserts: upserts, removedIds: removals)
                self.onTick?()
            }
        }
    }

    /// Applies incremental live diarization upserts & tentative-tail replacements in-place using
    /// stable segment IDs so SwiftUI never flickers or jumps scroll position on label upgrades.
    private func applyLivePreviewDelta(upserts: [MeetingSegment], removedIds: Set<String>) {
        if !removedIds.isEmpty {
            liveSegments.removeAll { removedIds.contains($0.id) }
        }
        for seg in upserts {
            if let idx = liveSegments.firstIndex(where: { $0.id == seg.id }) {
                liveSegments[idx] = seg
            } else if let ins = liveSegments.firstIndex(where: { $0.start > seg.start }) {
                liveSegments.insert(seg, at: ins)
            } else {
                liveSegments.append(seg)
            }
        }
    }
}
