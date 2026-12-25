import AVFoundation
import Foundation
import Network
import XCTest

@testable import yap_helper

/// iPhone Remote (`/v1/remote/…`) and streamed compute offload (`/v1/compute/stream/…`).
final class PhoneSyncRemoteAndStreamTests: XCTestCase {
    private var tmp: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private static let macId = "5F1C0A7E-3B2D-5C4E-9A6F-0D1E2B3C4A5F"
    private let connection = PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391)
    private let evil = "https://evil.example"

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-remote-stream-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: - Fixtures

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ now: Date) { value = now }

        var now: Date {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock()
            value = value.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    /// Stands in for the app's config. Main thread only.
    private final class FakeApp: @unchecked Sendable {
        var config = Config()
    }

    /// Stands in for this Mac's speech model and local LLM. The engine calls it from several
    /// threads, so everything it holds is behind a lock.
    private final class FakeCompute: @unchecked Sendable {
        struct State {
            var ready = true
            /// A dictation is in progress on this Mac.
            var dictating = false
            /// How often the engine has asked whether one is.
            var dictationAsks = 0
            /// A dictation that begins on its own: from this ask on there is one.
            var dictatingFromAsk: Int?
            var jobs: [PhoneSyncTranscribeJob] = []
            /// What the recognizer hears next, one job at a time. Empty: `heard`.
            var script: [String] = []
            var heard = "um ship it on thursday"
            var formatted = "Ship it on Thursday."
            var polishApplied = true
            var error: Error?
            /// How long a job takes. One cut short while it waits counts as a cancellation.
            var delay: TimeInterval = 0
            var cancellations = 0
            /// A step that cannot be cut short, as the recognizer is halfway through a take.
            var stubborn: TimeInterval = 0
            /// How often the local LLM was started ahead of a take.
            var prewarms = 0
            /// Starting it takes until this is false again.
            var prewarmHangs = false
        }

        private let lock = NSLock()
        private var state = State()

        func with<T>(_ body: (inout State) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&state)
        }

        func host(temporaryDirectory: URL, busyWait: TimeInterval) -> PhoneSyncComputeHost {
            PhoneSyncComputeHost(
                isReady: { self.with { $0.ready } },
                status: {
                    PhoneSyncComputeStatus(
                        macModel: "Apple M4 Max", asrModel: "Parakeet v3", asrReady: true, formatterReady: true,
                        repairReady: true, llmModel: "Gemma 4 E2B (MLX)", llmRunning: true, llmInstalled: true,
                        llmEnabled: true)
                },
                isInteractiveDictationActive: {
                    self.with { state in
                        state.dictationAsks += 1
                        if let from = state.dictatingFromAsk, state.dictationAsks >= from { state.dictating = true }
                        return state.dictating
                    }
                },
                transcribe: { job in
                    let (delay, stubborn, error) = self.with { state in
                        state.jobs.append(job)
                        return (state.delay, state.stubborn, state.error)
                    }
                    if delay > 0 {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        } catch {
                            self.with { $0.cancellations += 1 }
                            throw error
                        }
                    }
                    if let error { throw error }
                    if stubborn > 0 {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            DispatchQueue.global().asyncAfter(deadline: .now() + stubborn) { continuation.resume() }
                        }
                    }
                    try await job.checkpoint()
                    return self.with { state in
                        let raw = state.script.isEmpty ? state.heard : state.script.removeFirst()
                        // The recognizer alone hands its own words back as they are.
                        if job.options.recognizeOnly {
                            return PhoneSyncTranscribeOutput(
                                rawText: raw, formattedText: raw, asrModel: "Parakeet v3", asrMs: 40)
                        }
                        return PhoneSyncTranscribeOutput(
                            rawText: raw, formattedText: state.formatted, asrModel: "Parakeet v3",
                            llmModel: "Gemma 4 E2B (MLX)", polishApplied: state.polishApplied, asrMs: 40, neuralMs: 9,
                            polishMs: 120)
                    }
                },
                prewarmPolish: {
                    self.with { $0.prewarms += 1 }
                    while self.with({ $0.prewarmHangs }) { try? await Task.sleep(nanoseconds: 2_000_000) }
                },
                busyWait: busyWait,
                temporaryDirectory: temporaryDirectory)
        }
    }

    /// Stands in for the meeting and Ambient controllers, following the rules the app follows:
    /// a meeting pauses Ambient and gives it back, a second start changes nothing, and nothing
    /// can be paused or marked while nothing is recording.
    private final class FakeSession: @unchecked Sendable {
        struct State {
            var session = PhoneSyncRemoteSession(vaultLocked: false)
            /// Always-On Ambient was on when the meeting started, so it is again afterwards.
            var ambientBehindMeeting = false
            var performed: [PhoneSyncRemoteAction] = []
            var recapsAsked: [String] = []
            var sessionReads = 0
            var live = PhoneSyncRemoteRecap(
                recentLine: "Let's ship the beta on Thursday.",
                bullets: ["Maya: Let's ship the beta on Thursday.", "Raj: I'll send the launch checklist."])
            var full = PhoneSyncRemoteRecap(
                recentLine: "Let's ship the beta on Thursday.",
                bullets: ["The beta ships Thursday.", "Raj owns the launch checklist.", "Pricing is still open."])
            /// How long the whole catch-up takes.
            var fullDelay: TimeInterval = 0
            var fullCancelled = 0
            var startFailure: String?
            /// What this Mac says when Ambient is to be turned on.
            var yapIsOff = false
            var microphoneAccess = true
            var microphone = AmbientRecordingController.Listening.Microphone.open
            /// Every flip of the Ambient switch and of Privacy Mute, in order.
            var ambientChanges: [String] = []
            /// Ambient's mute while it is not the session: switched off, or behind a meeting.
            var mutedWhileOff = false
            /// When a snoozed mute ends, and the same for the mute `startAmbient` took off.
            var muteUntil: Date?
            var liftedMuteUntil: Date?
            /// Something happens on this Mac at the nth look at what Ambient is doing.
            var listeningReads = 0
            var onListeningRead: [Int: (inout State) -> Void] = [:]
            /// The Ambient Vault is switched on while a recap is being gathered, and the recap
            /// comes back with its words all the same, as one that never looked again would.
            var vaultLocksDuringRecap = false

            mutating func setMuted(_ muted: Bool, until: Date?) {
                ambientChanges.append(muted ? "mute" : "unmute")
                muteUntil = until
                if session.mode == .ambient { session.isPaused = muted } else { mutedWhileOff = muted }
            }

            /// A meeting takes over, and Ambient waits behind it with its mute as it was.
            mutating func beginMeeting(at now: Date) {
                ambientBehindMeeting = session.mode == .ambient
                if ambientBehindMeeting { mutedWhileOff = session.isPaused }
                session.mode = .meeting
                session.isPaused = false
                session.startedAt = now
                session.markCount = 0
            }
        }

        private let lock = NSLock()
        private var state = State()

        func with<T>(_ body: (inout State) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&state)
        }

        /// The app's own decisions about `startAmbient`, over this session's switches.
        private func ambientStart(clock: Clock) -> PhoneSyncRemoteAmbientStart {
            PhoneSyncRemoteAmbientStart(
                isMeetingRecording: { self.with { $0.session.mode == .meeting } },
                isYapOff: { self.with { $0.yapIsOff } },
                hasMicrophoneAccess: { self.with { $0.microphoneAccess } },
                listening: {
                    self.with { state in
                        state.listeningReads += 1
                        state.onListeningRead[state.listeningReads]?(&state)
                        let isSession = state.session.mode == .ambient
                        let isBehind = state.session.mode == .meeting && state.ambientBehindMeeting
                        return .init(
                            isEnabled: isSession || isBehind,
                            isMuted: isSession ? state.session.isPaused : state.mutedWhileOff,
                            microphone: isBehind ? .waiting : state.microphone)
                    }
                },
                setEnabled: { enabled in
                    self.with { state in
                        state.ambientChanges.append(enabled ? "on" : "off")
                        if state.session.mode == .meeting {
                            state.ambientBehindMeeting = enabled
                            return
                        }
                        state.session.mode = enabled ? .ambient : .idle
                        state.session.isPaused = enabled && state.mutedWhileOff
                        state.session.startedAt = enabled ? clock.now : nil
                        state.session.markCount = 0
                    }
                },
                liftMute: {
                    self.with { state in
                        state.liftedMuteUntil = state.muteUntil
                        state.setMuted(false, until: nil)
                    }
                },
                restoreMute: { self.with { $0.setMuted(true, until: $0.liftedMuteUntil) } })
        }

        func host(clock: Clock) -> PhoneSyncRemoteHost {
            PhoneSyncRemoteHost(
                session: {
                    self.with { state in
                        state.sessionReads += 1
                        return state.session
                    }
                },
                perform: { action in
                    if action == .startAmbient {
                        self.with { $0.performed.append(action) }
                        return await self.ambientStart(clock: clock).run()
                    }
                    return self.with { state in
                        state.performed.append(action)
                        func done(_ message: String) -> PhoneSyncRemoteOutcome { .init(ok: true, message: message) }
                        func declined(_ message: String) -> PhoneSyncRemoteOutcome { .init(ok: false, message: message) }
                        let nothing = "Nothing is being recorded on this Mac."
                        switch action {
                        case .startMeeting:
                            if state.session.mode == .meeting { return done("Already recording a meeting.") }
                            if let failure = state.startFailure { return declined(failure) }
                            state.beginMeeting(at: clock.now)
                            return done("Meeting started.")
                        case .stopSession:
                            switch state.session.mode {
                            case .meeting:
                                state.session.mode = state.ambientBehindMeeting ? .ambient : .idle
                                state.session.isPaused = state.ambientBehindMeeting && state.mutedWhileOff
                                state.ambientBehindMeeting = false
                                state.session.startedAt = nil
                                state.session.markCount = 0
                                return done("Meeting stopped.")
                            case .ambient:
                                state.session = PhoneSyncRemoteSession(vaultLocked: state.session.vaultLocked)
                                return done("Ambient stopped.")
                            case .idle:
                                return done(nothing)
                            }
                        case .togglePause:
                            guard state.session.mode != .idle else { return declined(nothing) }
                            state.session.isPaused.toggle()
                            return done(state.session.isPaused ? "Paused." : "Resumed.")
                        case .markMoment:
                            guard state.session.mode != .idle else { return declined(nothing) }
                            state.session.markCount += 1
                            return done("Moment marked.")
                        case .startAmbient, .catchUp:
                            return declined("Not an action.")
                        }
                    }
                },
                recap: { window, depth in
                    let (delay, live, full) = self.with { state in
                        state.recapsAsked.append("\(depth == .full ? "full" : "live")-\(window.rawValue)")
                        if state.vaultLocksDuringRecap { state.session.vaultLocked = true }
                        return (state.fullDelay, state.live, state.full)
                    }
                    guard depth == .full else { return live }
                    if delay > 0 {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        } catch {
                            self.with { $0.fullCancelled += 1 }
                            return .locked
                        }
                    }
                    var answer = full
                    answer.bullets = answer.bullets.map { "\(window.rawValue)m · \($0)" }
                    return answer
                })
        }
    }

    private struct Rig {
        let engine: PhoneSyncEngine
        let app: FakeApp
        let clock: Clock
        let compute: FakeCompute
        let session: FakeSession
        let computeTmp: URL
    }

    private func makeRig(name: String = "rig", computeBusyWait: TimeInterval = 0.08, remote: Bool = true) -> Rig {
        let app = FakeApp()
        let clock = Clock(t0)
        let dir = tmp.appendingPathComponent(name, isDirectory: true)
        let compute = FakeCompute()
        let session = FakeSession()
        let computeTmp = dir.appendingPathComponent("compute-tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: computeTmp, withIntermediateDirectories: true)
        var host = PhoneSyncEngine.Host(
            readConfig: { app.config },
            applyConfig: { app.config = $0 },
            historyURL: dir.appendingPathComponent("history.jsonl"),
            macName: { "Raj’s MacBook Pro" },
            macId: { PhoneSyncRemoteAndStreamTests.macId },
            fallbackHost: { "192.168.1.20" },
            now: { clock.now },
            compute: compute.host(temporaryDirectory: computeTmp, busyWait: computeBusyWait))
        if remote { host.remote = session.host(clock: clock) }
        let engine = PhoneSyncEngine(
            host: host, devices: PhoneSyncDeviceStore(url: dir.appendingPathComponent("phone-sync-devices.json")),
            stateURL: dir.appendingPathComponent("phone-sync-state.json"),
            diagnosticLog: PhoneSyncDiagnosticLog(url: dir.appendingPathComponent("Logs/yap/iphone.log")))
        return Rig(engine: engine, app: app, clock: clock, compute: compute, session: session, computeTmp: computeTmp)
    }

    private func request(
        _ method: String, _ path: String, token: String? = nil, json: Any? = nil, query: String? = nil
    ) throws -> PhoneSyncHTTPRequest {
        var headers: [String: String] = [:]
        if let token { headers["authorization"] = "Bearer \(token)" }
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        return PhoneSyncHTTPRequest(method: method, path: path, headers: headers, body: body, query: query)
    }

    private func object(_ response: PhoneSyncHTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(
            try JSONSerialization.jsonObject(with: response.body) as? [String: Any],
            String(decoding: response.body, as: UTF8.self))
    }

    private func text(_ response: PhoneSyncHTTPResponse) -> String {
        String(decoding: response.body, as: UTF8.self)
    }

    private func pair(_ rig: Rig, deviceId: String = "IPHONE-1", name: String = "Raj’s iPhone") async throws -> String {
        let code = rig.engine.pairing.begin()
        let response = await rig.engine.respond(
            to: try request("POST", "/v1/pair", json: ["pin": code.pin, "deviceName": name, "deviceId": deviceId]),
            connection: connection)
        XCTAssertEqual(response.status, 200)
        return try XCTUnwrap(try object(response)["token"] as? String)
    }

    /// `XCTAssertEqual` for a value that has to be waited for.
    private func equal<T: Equatable>(
        _ value: @autoclosure () async throws -> T, _ expected: T, _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) async rethrows {
        let got = try await value()
        XCTAssertEqual(got, expected, message(), file: file, line: line)
    }

    private func waitFor(
        _ what: String, seconds: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("never happened: \(what)", file: file, line: line)
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // MARK: Remote helpers

    private let statusKeys: Set<String> = [
        "macId", "macName", "mode", "isPaused", "startedAt", "markCount", "vaultLocked", "recentLine",
        "catchUpWindowMinutes", "catchUpBullets", "updatedAt",
    ]
    /// Words that are only ever in what somebody said.
    private let spoken = ["beta", "Thursday", "checklist", "Pricing", "Maya", "launch"]

    private func status(_ rig: Rig, token: String?, query: String? = nil) async throws -> PhoneSyncHTTPResponse {
        await rig.engine.respond(
            to: try request("GET", PhoneSyncRemoteRoute.status, token: token, query: query), connection: connection)
    }

    private func act(
        _ rig: Rig, token: String?, _ action: String, window: Int? = nil
    ) async throws -> PhoneSyncHTTPResponse {
        var body: [String: Any] = ["action": action]
        if let window { body["windowMinutes"] = window }
        return await rig.engine.respond(
            to: try request("POST", PhoneSyncRemoteRoute.action, token: token, json: body), connection: connection)
    }

    private func assertNothingSpoken(_ response: PhoneSyncHTTPResponse, _ what: String, line: UInt = #line) {
        let body = text(response)
        for word in spoken {
            XCTAssertFalse(body.contains(word), "\(what): “\(word)” left this Mac", line: line)
        }
    }

    // MARK: Stream helpers

    /// `seconds` of a 440 Hz tone as raw little-endian Int16 samples.
    private func pcm(seconds: Double, sampleRate: Int = 16_000) -> Data {
        let count = Int((seconds * Double(sampleRate)).rounded())
        var data = Data(capacity: count * 2)
        for index in 0..<count {
            let sample = Int16((sin(2 * .pi * 440 * Double(index) / Double(sampleRate)) * 0.4 * 32767).rounded())
            withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// A 16-bit mono PCM WAV file that says it is at `claimedRate`.
    private func wav(seconds: Double, sampleRate: Int, claimedRate: Int? = nil) -> Data {
        let samples = pcm(seconds: seconds, sampleRate: sampleRate)
        let rate = claimedRate ?? sampleRate
        var data = Data(capacity: 44 + samples.count)
        func text(_ value: String) { data.append(contentsOf: Array(value.utf8)) }
        func u32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }
        text("RIFF"); u32(36 + samples.count); text("WAVE")
        text("fmt "); u32(16); u16(1); u16(1); u32(rate)
        u32(rate * 2); u16(2); u16(16)
        text("data"); u32(samples.count)
        data.append(samples)
        return data
    }

    /// A tone as AAC in an MPEG-4 file, the way an iPhone records it.
    private func m4a(seconds: Double) throws -> Data {
        let url = tmp.appendingPathComponent("fixture-\(UUID().uuidString.prefix(6)).m4a")
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ])
            let frames = AVAudioFrameCount(seconds * 44_100)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            buffer.frameLength = frames
            let samples = try XCTUnwrap(buffer.floatChannelData)[0]
            for index in 0..<Int(frames) {
                samples[index] = Float(sin(2 * .pi * 440 * Double(index) / 44_100) * 0.5)
            }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    private func chunkBody(
        session: String = "S-1", seq: Int, mode: String = "dictation", audio: Data? = nil, seconds: Double = 1,
        format: String = "pcm16", sampleRate: Int? = 16_000, isSpeech: Bool? = nil
    ) -> [String: Any] {
        var body: [String: Any] = [
            "sessionId": session, "seq": seq, "mode": mode, "format": format,
            "audioBase64": (audio ?? pcm(seconds: seconds)).base64EncodedString(),
        ]
        if let sampleRate { body["sampleRate"] = sampleRate }
        if let isSpeech { body["isSpeech"] = isSpeech }
        return body
    }

    private func chunk(
        _ rig: Rig, token: String?, session: String = "S-1", seq: Int, mode: String = "dictation", audio: Data? = nil,
        seconds: Double = 1, format: String = "pcm16", sampleRate: Int? = 16_000, isSpeech: Bool? = nil
    ) async throws -> PhoneSyncHTTPResponse {
        let body = chunkBody(
            session: session, seq: seq, mode: mode, audio: audio, seconds: seconds, format: format,
            sampleRate: sampleRate, isSpeech: isSpeech)
        return await rig.engine.respond(
            to: try request("POST", PhoneSyncComputeRoute.streamChunk, token: token, json: body), connection: connection)
    }

    private func finish(
        _ rig: Rig, token: String?, session: String = "S-1", mode: String = "dictation", _ extra: [String: Any] = [:]
    ) async throws -> PhoneSyncHTTPResponse {
        var body: [String: Any] = ["sessionId": session, "mode": mode]
        body.merge(extra) { _, new in new }
        return await rig.engine.respond(
            to: try request("POST", PhoneSyncComputeRoute.streamFinish, token: token, json: body), connection: connection)
    }

    private func cancel(_ rig: Rig, token: String?, session: String = "S-1") async throws -> PhoneSyncHTTPResponse {
        await rig.engine.respond(
            to: try request("POST", PhoneSyncComputeRoute.streamCancel, token: token, json: ["sessionId": session]),
            connection: connection)
    }

    /// `{"error": …, "code": …}`, as every refusal from a compute endpoint is shaped.
    private func code(_ response: PhoneSyncHTTPResponse) throws -> String? {
        let json = try object(response)
        XCTAssertEqual(Set(json.keys), ["error", "code"], text(response))
        return json["code"] as? String
    }

    private func key(_ session: String = "S-1", device: String = "IPHONE-1") -> PhoneSyncStreamStore.Key {
        PhoneSyncStreamStore.Key(deviceId: device.lowercased(), sessionId: session)
    }

    /// The preview of `session` has been made, and the slot let go of.
    private func previewed(
        _ rig: Rig, _ partial: String, session: String = "S-1", file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitFor("the preview “\(partial)”", file: file, line: line) {
            rig.engine.streams.state(of: self.key(session))?.partialText == partial && rig.engine.computeJobs.isIdle
        }
    }

    // MARK: Server helpers

    private func startServer(
        _ engine: PhoneSyncEngine, requestTimeout: TimeInterval = 15
    ) async throws -> (server: YapPhoneSyncServer, port: UInt16) {
        let server = YapPhoneSyncServer(
            engine: engine, preferredPort: 0, advertise: false, requestTimeout: requestTimeout,
            addresses: { PhoneSyncNetwork.Addresses(lan: ["192.168.1.20"], tailscale: nil) })
        server.start()
        for _ in 0..<400 {
            if server.status.isRunning, let port = server.status.port { return (server, port) }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTFail("server did not start: \(server.status)")
        throw CancellationError()
    }

    private func http(
        _ method: String, _ path: String, port: UInt16, token: String? = nil, json: Any? = nil
    ) async throws -> (status: Int, json: [String: Any]) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        request.timeoutInterval = 10
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        return (http.statusCode, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    /// A caller that sends what it is told to and never hangs up by itself.
    private final class Caller: @unchecked Sendable {
        private let connection: NWConnection
        private let queue = DispatchQueue(label: "yap.remote-stream.test-caller")
        private let lock = NSLock()
        private var received = Data()
        private var ended = false

        init(port: UInt16) {
            connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.read()
                case .failed, .cancelled: self?.note(nil, ended: true)
                default: break
                }
            }
            connection.start(queue: queue)
        }

        private func note(_ data: Data?, ended: Bool) {
            lock.lock()
            if let data { received.append(data) }
            if ended { self.ended = true }
            lock.unlock()
        }

        private var heard: (text: String, ended: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (String(decoding: received, as: UTF8.self), ended)
        }

        private func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
                guard let self else { return }
                let over = complete || error != nil
                self.note(data, ended: over)
                if !over { self.read() }
            }
        }

        func send(_ data: Data) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                connection.send(content: data, completion: .contentProcessed { _ in continuation.resume() })
            }
        }

        /// Everything the server said, once it has hung up (or `timeout` has passed).
        func reply(timeout: TimeInterval = 10) async -> String {
            let deadline = Date().addingTimeInterval(timeout)
            while !heard.ended, Date() < deadline {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return heard.text
        }

        func hangUp() {
            connection.cancel()
        }
    }

    private func head(_ path: String, token: String? = nil, origin: String? = nil, length: Int) -> Data {
        let authorization = token.map { "Authorization: Bearer \($0)\r\n" } ?? ""
        let from = origin.map { "Origin: \($0)\r\n" } ?? ""
        return Data("POST \(path) HTTP/1.1\r\nHost: x\r\n\(authorization)\(from)Content-Length: \(length)\r\n\r\n".utf8)
    }

    // MARK: - 1. Remote status

    func testRemoteStatusDescribesIdleAmbientMeetingAndPaused() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        XCTAssertEqual(PhoneSyncRemoteRoute.status, "/v1/remote/status")

        // Idle: nothing is being recorded, so there is no line, no bullet, and nothing was read.
        let idle = try await status(rig, token: token)
        XCTAssertEqual(idle.status, 200)
        let idleJSON = try object(idle)
        XCTAssertEqual(Set(idleJSON.keys), statusKeys)
        XCTAssertEqual(idleJSON["macId"] as? String, Self.macId)
        XCTAssertEqual(idleJSON["macName"] as? String, "Raj’s MacBook Pro")
        XCTAssertEqual(idleJSON["mode"] as? String, "idle")
        XCTAssertEqual(idleJSON["isPaused"] as? Bool, false)
        XCTAssertTrue(idleJSON["startedAt"] is NSNull, "null, never missing")
        XCTAssertEqual(idleJSON["markCount"] as? Int, 0)
        XCTAssertEqual(idleJSON["vaultLocked"] as? Bool, false)
        XCTAssertTrue(idleJSON["recentLine"] is NSNull, "null, never missing")
        XCTAssertEqual(idleJSON["catchUpWindowMinutes"] as? Int, 5, "five minutes unless asked otherwise")
        XCTAssertEqual(idleJSON["catchUpBullets"] as? [String], [])
        XCTAssertEqual(idleJSON["updatedAt"] as? Double, t0.timeIntervalSince1970)
        XCTAssertTrue(rig.session.with { $0.recapsAsked.isEmpty }, "an idle Mac is asked for no recap")
        assertNothingSpoken(idle, "idle")
        // Even asked for the whole catch-up, an idle Mac has none and does no work for one.
        let idleFull = try await status(rig, token: token, query: "includeCatchUp=1&window=15")
        XCTAssertEqual(try object(idleFull)["catchUpBullets"] as? [String], [])
        XCTAssertEqual(try object(idleFull)["catchUpWindowMinutes"] as? Int, 15)
        XCTAssertTrue(rig.session.with { $0.recapsAsked.isEmpty })
        XCTAssertTrue(rig.engine.computeJobs.isIdle)

        // The same identifier the iPhone was given when it paired, and gets when it syncs.
        let code = rig.engine.pairing.begin()
        let paired = try object(await rig.engine.respond(
            to: try request("POST", "/v1/pair", json: ["pin": code.pin, "deviceName": "iPad", "deviceId": "IPAD-1"]),
            connection: connection))
        XCTAssertEqual(paired["macId"] as? String, Self.macId)
        let synced = try object(await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: ["deviceId": "IPHONE-1", "since": 0]),
            connection: connection))
        XCTAssertEqual(synced["macId"] as? String, Self.macId)

        // Ambient: listening, an episode open since a minute ago, one moment pinned.
        let episodeStart = t0.addingTimeInterval(-60)
        rig.session.with { state in
            state.session = PhoneSyncRemoteSession(
                mode: .ambient, isPaused: false, startedAt: episodeStart, markCount: 1, vaultLocked: false)
        }
        let ambient = try object(try await status(rig, token: token))
        XCTAssertEqual(Set(ambient.keys), statusKeys)
        XCTAssertEqual(ambient["mode"] as? String, "ambient")
        XCTAssertEqual(ambient["isPaused"] as? Bool, false)
        XCTAssertEqual(ambient["startedAt"] as? Double, episodeStart.timeIntervalSince1970)
        XCTAssertEqual(ambient["markCount"] as? Int, 1)
        XCTAssertEqual(ambient["recentLine"] as? String, "Let's ship the beta on Thursday.")
        XCTAssertEqual(
            ambient["catchUpBullets"] as? [String],
            ["Maya: Let's ship the beta on Thursday.", "Raj: I'll send the launch checklist."],
            "without includeCatchUp: what the live session holds, picked out as it is")
        XCTAssertEqual(rig.session.with { $0.recapsAsked }, ["live-5"], "no recognizer and no LLM for a plain status")
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty })

        // Ambient, paused (privacy-muted).
        rig.session.with { $0.session.isPaused = true }
        let muted = try object(try await status(rig, token: token))
        XCTAssertEqual(muted["mode"] as? String, "ambient")
        XCTAssertEqual(muted["isPaused"] as? Bool, true)

        // A meeting, with the window asked for and the whole Quick Catch-Up.
        rig.session.with { state in
            state.recapsAsked = []
            state.session = PhoneSyncRemoteSession(
                mode: .meeting, isPaused: false, startedAt: self.t0.addingTimeInterval(-900), markCount: 3,
                vaultLocked: false)
        }
        let meeting = try object(try await status(rig, token: token, query: "window=10&includeCatchUp=1"))
        XCTAssertEqual(Set(meeting.keys), statusKeys)
        XCTAssertEqual(meeting["mode"] as? String, "meeting")
        XCTAssertEqual(meeting["startedAt"] as? Double, t0.timeIntervalSince1970 - 900)
        XCTAssertEqual(meeting["markCount"] as? Int, 3)
        XCTAssertEqual(meeting["catchUpWindowMinutes"] as? Int, 10)
        XCTAssertEqual(
            meeting["catchUpBullets"] as? [String],
            ["10m · The beta ships Thursday.", "10m · Raj owns the launch checklist.", "10m · Pricing is still open."])
        XCTAssertEqual(meeting["recentLine"] as? String, "Let's ship the beta on Thursday.")
        XCTAssertEqual(rig.session.with { $0.recapsAsked }, ["full-10"])
        XCTAssertTrue(rig.engine.computeJobs.isIdle, "the catch-up gave the compute slot back")

        // A paused meeting, and each window.
        rig.session.with { $0.session.isPaused = true }
        for minutes in [5, 10, 15] {
            let paused = try object(try await status(rig, token: token, query: "window=\(minutes)"))
            XCTAssertEqual(paused["mode"] as? String, "meeting")
            XCTAssertEqual(paused["isPaused"] as? Bool, true)
            XCTAssertEqual(paused["catchUpWindowMinutes"] as? Int, minutes)
        }
        // `includeCatchUp` is 1, true or yes; 0, false, no or nothing at all is a plain status.
        rig.session.with { $0.recapsAsked = [] }
        _ = try await status(rig, token: token, query: "includeCatchUp=0")
        _ = try await status(rig, token: token, query: "includeCatchUp=true&window=15")
        XCTAssertEqual(rig.session.with { $0.recapsAsked }, ["live-5", "full-15"])

        // A window this Mac does not offer is refused, not rounded to one it does.
        for bad in ["window=7", "window=0", "window=-5", "window=abc", "window=", "window=150", "window=5.0"] {
            let refused = try await status(rig, token: token, query: bad)
            XCTAssertEqual(refused.status, 400, bad)
            XCTAssertEqual(try object(refused) as? [String: String], ["error": "windowMinutes must be 5, 10 or 15"], bad)
        }

        // A session that claims a start time while idle, or a count below zero, is not repeated.
        rig.session.with { state in
            state.session = PhoneSyncRemoteSession(
                mode: .idle, isPaused: true, startedAt: self.t0, markCount: 9, vaultLocked: false)
        }
        let odd = try object(try await status(rig, token: token))
        XCTAssertTrue(odd["startedAt"] is NSNull)
        XCTAssertEqual(odd["markCount"] as? Int, 0)
        XCTAssertEqual(odd["isPaused"] as? Bool, false)
    }

    func testRemoteStatusNeverLeaksWhatTheAmbientVaultLocks() async throws {
        let rig = makeRig()
        let token = try await pair(rig)

        // The vault is on. Whatever is being recorded, and however it is asked for, no line and
        // no bullet leaves this Mac, and nothing that would read one is even asked.
        for mode in [PhoneSyncRemoteMode.ambient, .meeting, .idle] {
            rig.session.with { state in
                state.recapsAsked = []
                state.session = PhoneSyncRemoteSession(
                    mode: mode, isPaused: false, startedAt: self.t0.addingTimeInterval(-120), markCount: 2,
                    vaultLocked: true)
            }
            for query in [nil, "includeCatchUp=1", "window=15&includeCatchUp=1", "window=10"] {
                let locked = try await status(rig, token: token, query: query)
                XCTAssertEqual(locked.status, 200)
                let json = try object(locked)
                XCTAssertEqual(Set(json.keys), statusKeys, "\(mode) \(query ?? "")")
                XCTAssertEqual(json["vaultLocked"] as? Bool, true)
                XCTAssertTrue(json["recentLine"] is NSNull, "\(mode) \(query ?? "")")
                XCTAssertEqual(json["catchUpBullets"] as? [String], [], "\(mode) \(query ?? "")")
                XCTAssertEqual(json["mode"] as? String, mode.rawValue, "what is being recorded is still said")
                assertNothingSpoken(locked, "\(mode) \(query ?? "")")
            }
            // The catch-up action too: declined, with the reason, and as empty.
            for minutes in [5, 10, 15] {
                let asked = try await act(rig, token: token, "catchUp", window: minutes)
                XCTAssertEqual(asked.status, 200)
                let json = try object(asked)
                XCTAssertEqual(json["ok"] as? Bool, false)
                XCTAssertEqual(
                    json["message"] as? String, "The Ambient Vault is on, so this Mac keeps what was said to itself.")
                let inner = try XCTUnwrap(json["status"] as? [String: Any])
                XCTAssertEqual(inner["vaultLocked"] as? Bool, true)
                XCTAssertTrue(inner["recentLine"] is NSNull)
                XCTAssertEqual(inner["catchUpBullets"] as? [String], [])
                XCTAssertEqual(inner["catchUpWindowMinutes"] as? Int, minutes)
                assertNothingSpoken(asked, "catchUp \(mode) \(minutes)")
            }
            XCTAssertTrue(rig.session.with { $0.recapsAsked.isEmpty }, "\(mode): locked, so nothing was read")
            XCTAssertTrue(rig.engine.computeJobs.isIdle)
        }
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty })

        // The other actions still work while locked, and their replies are as empty.
        rig.session.with { $0.session.mode = .meeting }
        for action in ["markMoment", "togglePause", "startMeeting", "startAmbient", "stopSession", "startAmbient"] {
            let done = try await act(rig, token: token, action)
            XCTAssertEqual(done.status, 200, action)
            let inner = try XCTUnwrap(try object(done)["status"] as? [String: Any])
            XCTAssertEqual(inner["vaultLocked"] as? Bool, true, action)
            XCTAssertTrue(inner["recentLine"] is NSNull, action)
            XCTAssertEqual(inner["catchUpBullets"] as? [String], [], action)
            assertNothingSpoken(done, action)
        }
        XCTAssertTrue(rig.session.with { $0.recapsAsked.isEmpty })

        // The vault is switched on between the look at the session and the recap: the recap
        // comes back locked, and that is what the reply says.
        rig.session.with { state in
            state.recapsAsked = []
            state.session = PhoneSyncRemoteSession(mode: .ambient, vaultLocked: false)
            state.live = .locked
            state.full = .locked
        }
        for query in [nil, "includeCatchUp=1"] {
            let raced = try object(try await status(rig, token: token, query: query))
            XCTAssertEqual(raced["vaultLocked"] as? Bool, true, query ?? "")
            XCTAssertTrue(raced["recentLine"] is NSNull)
            XCTAssertEqual(raced["catchUpBullets"] as? [String], [])
        }
        let racedAction = try object(try await act(rig, token: token, "catchUp"))
        XCTAssertEqual(racedAction["ok"] as? Bool, false)

        // A recap that says it is locked and carries words anyway is not believed about the words.
        rig.session.with { state in
            let leaky = PhoneSyncRemoteRecap(
                recentLine: "Let's ship the beta on Thursday.", bullets: ["Pricing is still open."], vaultLocked: true)
            state.live = leaky
            state.full = leaky
        }
        for query in [nil, "includeCatchUp=1"] {
            let leaked = try await status(rig, token: token, query: query)
            XCTAssertEqual(try object(leaked)["vaultLocked"] as? Bool, true)
            assertNothingSpoken(leaked, "a leaky recap \(query ?? "")")
        }
        let leakyCatchUp = try await act(rig, token: token, "catchUp", window: 15)
        assertNothingSpoken(leakyCatchUp, "a leaky catch-up")

        // The one place a line is put into a reply, asked directly.
        let recap = PhoneSyncRemoteRecap(recentLine: "Let's ship the beta on Thursday.", bullets: ["Pricing is open."])
        for (session, shows) in [
            (PhoneSyncRemoteSession(mode: .meeting, vaultLocked: true), false),
            (PhoneSyncRemoteSession(mode: .ambient, vaultLocked: true), false),
            (PhoneSyncRemoteSession(mode: .idle, vaultLocked: false), false),
            (PhoneSyncRemoteSession(mode: .ambient, vaultLocked: false), true),
            (PhoneSyncRemoteSession(mode: .meeting, vaultLocked: false), true),
        ] {
            let built = PhoneSyncRemote.status(
                macId: "M", macName: "Mac", session: session, recap: recap, window: .five, now: t0)
            XCTAssertEqual(built.recentLine != nil, shows, "\(session)")
            XCTAssertEqual(!built.catchUpBullets.isEmpty, shows, "\(session)")
            XCTAssertEqual(built.vaultLocked, session.vaultLocked)
        }

        // An engine the app has not told about its session keeps everything: locked until told.
        let bare = makeRig(name: "bare", remote: false)
        let bareToken = try await pair(bare)
        let untold = try object(try await status(bare, token: bareToken, query: "includeCatchUp=1"))
        XCTAssertEqual(untold["vaultLocked"] as? Bool, true)
        XCTAssertEqual(untold["mode"] as? String, "idle")
        XCTAssertEqual(untold["catchUpBullets"] as? [String], [])
        let unable = try object(try await act(bare, token: bareToken, "startMeeting"))
        XCTAssertEqual(unable["ok"] as? Bool, false)
        XCTAssertEqual(PhoneSyncRemoteSession().vaultLocked, true)
    }

    func testRemoteNeedsAPairedIPhoneAndRefusesBrowsers() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.session.with { $0.session = PhoneSyncRemoteSession(mode: .meeting, vaultLocked: false) }
        let statusPath = PhoneSyncRemoteRoute.status
        let actionPath = PhoneSyncRemoteRoute.action
        XCTAssertEqual(actionPath, "/v1/remote/action")
        XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(statusPath))
        XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(actionPath))

        let attempts: [(what: String, method: String, path: String, json: Any?)] = [
            ("status", "GET", statusPath, nil),
            ("action", "POST", actionPath, ["action": "stopSession"]),
            ("catch-up", "POST", actionPath, ["action": "catchUp", "windowMinutes": 15]),
            ("Ambient on", "POST", actionPath, ["action": "startAmbient"]),
        ]
        for attempt in attempts {
            // Nobody: 401, and not a word about the session.
            let anonymous = await rig.engine.respond(
                to: try request(attempt.method, attempt.path, json: attempt.json, query: "includeCatchUp=1"),
                connection: connection)
            XCTAssertEqual(anonymous.status, 401, attempt.what)
            XCTAssertEqual(anonymous.headers["WWW-Authenticate"], "Bearer", attempt.what)
            XCTAssertEqual(try object(anonymous) as? [String: String], ["error": "Unauthorized"], attempt.what)
            // A token nobody was given, and one that is not a token.
            for forged in [PhoneSyncCrypto.makeToken(), "not-a-token", String(token.dropLast()) + "0"] {
                guard forged != token else { continue }
                let refused = await rig.engine.respond(
                    to: try request(attempt.method, attempt.path, token: forged, json: attempt.json), connection: connection)
                XCTAssertEqual(refused.status, 401, attempt.what)
                assertNothingSpoken(refused, attempt.what)
            }
            // A web page, even one that got hold of a good token.
            for pageToken in [token, nil] {
                var fromPage = try request(attempt.method, attempt.path, token: pageToken, json: attempt.json)
                fromPage.headers["origin"] = evil
                let page = await rig.engine.respond(to: fromPage, connection: connection)
                XCTAssertEqual(page.status, 403, attempt.what)
                XCTAssertEqual(try object(page) as? [String: String], ["error": "Forbidden"], attempt.what)
            }
        }
        // None of them reached the session: it was not read, steered, or asked what was said.
        XCTAssertEqual(rig.session.with { $0.sessionReads }, 0)
        XCTAssertTrue(rig.session.with { $0.performed.isEmpty && $0.recapsAsked.isEmpty })
        XCTAssertEqual(rig.session.with { $0.session.mode }, .meeting, "the meeting nobody was allowed to stop")

        // The wrong method is told which one it is, once it is known who is asking.
        let posted = await rig.engine.respond(to: try request("POST", statusPath, token: token, json: [:]), connection: connection)
        XCTAssertEqual(posted.status, 405)
        XCTAssertEqual(posted.headers["Allow"], "GET")
        let got = await rig.engine.respond(to: try request("GET", actionPath, token: token), connection: connection)
        XCTAssertEqual(got.status, 405)
        XCTAssertEqual(got.headers["Allow"], "POST")

        // An iPhone that was unpaired is anyone else again.
        try await equal(try await status(rig, token: token).status, 200)
        rig.engine.devices.unpair(deviceId: "IPHONE-1")
        try await equal(try await status(rig, token: token).status, 401)
        try await equal(try await act(rig, token: token, "stopSession").status, 401)
        XCTAssertEqual(rig.session.with { $0.session.mode }, .meeting)
    }

    // MARK: - 2. Remote actions

    func testRemoteActionsDriveTheSessionOnThisMac() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        XCTAssertEqual(
            PhoneSyncRemoteAction.allCases.map(\.rawValue),
            ["startMeeting", "startAmbient", "stopSession", "togglePause", "markMoment", "catchUp"])

        func run(_ action: String, window: Int? = nil) async throws -> (ok: Bool?, message: Any?, status: [String: Any]) {
            let response = try await act(rig, token: token, action, window: window)
            XCTAssertEqual(response.status, 200, "\(action): \(text(response))")
            let json = try object(response)
            XCTAssertEqual(Set(json.keys), ["ok", "message", "status"], action)
            let inner = try XCTUnwrap(json["status"] as? [String: Any])
            XCTAssertEqual(Set(inner.keys), statusKeys, action)
            XCTAssertEqual(inner["macId"] as? String, Self.macId, action)
            return (json["ok"] as? Bool, json["message"], inner)
        }

        // Nothing recording: there is nothing to pause, mark or catch up on, and stopping is done.
        for action in ["togglePause", "markMoment"] {
            let declined = try await run(action)
            XCTAssertEqual(declined.ok, false, action)
            XCTAssertEqual(declined.message as? String, "Nothing is being recorded on this Mac.", action)
            XCTAssertEqual(declined.status["mode"] as? String, "idle", action)
        }
        let nothingToStop = try await run("stopSession")
        XCTAssertEqual(nothingToStop.ok, true, "already where it was asked to be")
        let nothingSaid = try await run("catchUp")
        XCTAssertEqual(nothingSaid.ok, false)
        XCTAssertEqual(nothingSaid.message as? String, "Nothing is being recorded on this Mac.")
        XCTAssertEqual(nothingSaid.status["catchUpBullets"] as? [String], [])
        XCTAssertTrue(rig.session.with { $0.recapsAsked.isEmpty })

        // startMeeting from idle.
        let started = try await run("startMeeting")
        XCTAssertEqual(started.ok, true)
        XCTAssertEqual(started.message as? String, "Meeting started.")
        XCTAssertEqual(started.status["mode"] as? String, "meeting")
        XCTAssertEqual(started.status["isPaused"] as? Bool, false)
        XCTAssertEqual(started.status["startedAt"] as? Double, t0.timeIntervalSince1970)
        XCTAssertEqual(started.status["markCount"] as? Int, 0)
        XCTAssertEqual(started.status["recentLine"] as? String, "Let's ship the beta on Thursday.")

        // Asked again during the meeting, it changes nothing and says so.
        rig.clock.advance(30)
        let again = try await run("startMeeting")
        XCTAssertEqual(again.ok, true)
        XCTAssertEqual(again.message as? String, "Already recording a meeting.")
        XCTAssertEqual(again.status["mode"] as? String, "meeting")
        XCTAssertEqual(again.status["startedAt"] as? Double, t0.timeIntervalSince1970, "the same meeting, not a new one")
        XCTAssertEqual(again.status["updatedAt"] as? Double, t0.timeIntervalSince1970 + 30)

        // markMoment counts up.
        for expected in 1...3 {
            let marked = try await run("markMoment")
            XCTAssertEqual(marked.ok, true)
            XCTAssertEqual(marked.status["markCount"] as? Int, expected)
        }

        // togglePause pauses, then resumes.
        let paused = try await run("togglePause")
        XCTAssertEqual(paused.ok, true)
        XCTAssertEqual(paused.status["isPaused"] as? Bool, true)
        XCTAssertEqual(paused.status["mode"] as? String, "meeting")
        let resumed = try await run("togglePause")
        XCTAssertEqual(resumed.status["isPaused"] as? Bool, false)
        XCTAssertEqual(resumed.status["markCount"] as? Int, 3, "pausing keeps the moments")

        // catchUp: this Mac's whole Quick Catch-Up for the window asked for, 5 unless said.
        rig.session.with { $0.recapsAsked = [] }
        let five = try await run("catchUp")
        XCTAssertEqual(five.ok, true)
        XCTAssertTrue(five.message is NSNull, "null, never missing")
        XCTAssertEqual(five.status["catchUpWindowMinutes"] as? Int, 5)
        XCTAssertEqual(
            five.status["catchUpBullets"] as? [String],
            ["5m · The beta ships Thursday.", "5m · Raj owns the launch checklist.", "5m · Pricing is still open."])
        for minutes in [10, 15] {
            let caught = try await run("catchUp", window: minutes)
            XCTAssertEqual(caught.ok, true)
            XCTAssertEqual(caught.status["catchUpWindowMinutes"] as? Int, minutes)
            XCTAssertEqual((caught.status["catchUpBullets"] as? [String])?.first, "\(minutes)m · The beta ships Thursday.")
        }
        XCTAssertEqual(rig.session.with { $0.recapsAsked }, ["full-5", "full-10", "full-15"])
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        // A window in which nobody spoke is an answer too.
        rig.session.with { $0.full = PhoneSyncRemoteRecap() }
        let quiet = try await run("catchUp", window: 10)
        XCTAssertEqual(quiet.ok, true)
        XCTAssertEqual(quiet.message as? String, "Nothing was said in the last 10 min.")
        XCTAssertEqual(quiet.status["catchUpBullets"] as? [String], [])

        // stopSession ends the meeting.
        let stopped = try await run("stopSession")
        XCTAssertEqual(stopped.ok, true)
        XCTAssertEqual(stopped.message as? String, "Meeting stopped.")
        XCTAssertEqual(stopped.status["mode"] as? String, "idle")
        XCTAssertTrue(stopped.status["startedAt"] is NSNull)
        XCTAssertEqual(stopped.status["markCount"] as? Int, 0)
        XCTAssertTrue(stopped.status["recentLine"] is NSNull)

        // With Ambient on: a meeting takes over from it, and stopping the meeting gives it back.
        rig.session.with { state in
            state.session = PhoneSyncRemoteSession(
                mode: .ambient, isPaused: false, startedAt: self.t0, markCount: 0, vaultLocked: false)
        }
        let ambientMarked = try await run("markMoment")
        XCTAssertEqual(ambientMarked.status["mode"] as? String, "ambient")
        XCTAssertEqual(ambientMarked.status["markCount"] as? Int, 1)
        let ambientPaused = try await run("togglePause")
        XCTAssertEqual(ambientPaused.status["isPaused"] as? Bool, true)
        try await equal(try await run("togglePause").status["isPaused"] as? Bool, false)
        let promoted = try await run("startMeeting")
        XCTAssertEqual(promoted.ok, true)
        XCTAssertEqual(promoted.status["mode"] as? String, "meeting", "Ambient gave way to the meeting")
        XCTAssertEqual(promoted.status["markCount"] as? Int, 0, "a new session, with its own moments")
        let demoted = try await run("stopSession")
        XCTAssertEqual(demoted.status["mode"] as? String, "ambient", "and has the microphone back")
        let off = try await run("stopSession")
        XCTAssertEqual(off.message as? String, "Ambient stopped.")
        XCTAssertEqual(off.status["mode"] as? String, "idle")

        // A meeting that cannot start says why, and nothing changes.
        rig.session.with { $0.startFailure = "Microphone access is required before starting a meeting." }
        let failed = try await run("startMeeting")
        XCTAssertEqual(failed.ok, false)
        XCTAssertEqual(failed.message as? String, "Microphone access is required before starting a meeting.")
        XCTAssertEqual(failed.status["mode"] as? String, "idle")

        // Every action reached the session exactly once, in order, and `catchUp` never as one.
        let performed = rig.session.with { $0.performed }
        XCTAssertFalse(performed.contains(.catchUp))
        XCTAssertEqual(performed.filter { $0 == .startMeeting }.count, 4)
        XCTAssertEqual(performed.filter { $0 == .markMoment }.count, 5)
        XCTAssertEqual(performed.filter { $0 == .stopSession }.count, 4)
    }

    // MARK: Turning Ambient on

    /// `startAmbient` as an iPhone asks for it, with what came back checked for shape.
    private func startAmbient(
        _ rig: Rig, token: String, line: UInt = #line
    ) async throws -> (ok: Bool?, message: String?, status: [String: Any]) {
        let response = try await act(rig, token: token, "startAmbient")
        XCTAssertEqual(response.status, 200, text(response), line: line)
        let json = try object(response)
        XCTAssertEqual(Set(json.keys), ["ok", "message", "status"], line: line)
        let inner = try XCTUnwrap(json["status"] as? [String: Any], line: line)
        XCTAssertEqual(Set(inner.keys), statusKeys, line: line)
        return (json["ok"] as? Bool, json["message"] as? String, inner)
    }

    func testRemoteStartAmbientTurnsItOnFromIdleAndIsIdempotent() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        try await equal(try object(try await status(rig, token: token))["mode"] as? String, "idle")

        let started = try await startAmbient(rig, token: token)
        XCTAssertEqual(started.ok, true)
        XCTAssertEqual(started.message, "Ambient started.")
        XCTAssertEqual(started.status["mode"] as? String, "ambient")
        XCTAssertEqual(started.status["isPaused"] as? Bool, false)
        XCTAssertEqual(started.status["startedAt"] as? Double, t0.timeIntervalSince1970)
        XCTAssertEqual(rig.session.with { $0.ambientChanges }, ["on"])

        // Asked again it touches neither switch, and the episode and its moments go on.
        try await equal(try await act(rig, token: token, "markMoment").status, 200)
        rig.clock.advance(40)
        let again = try await startAmbient(rig, token: token)
        XCTAssertEqual(again.ok, true)
        XCTAssertEqual(again.message, "Ambient is already listening.")
        XCTAssertEqual(again.status["startedAt"] as? Double, t0.timeIntervalSince1970, "not restarted")
        XCTAssertEqual(again.status["markCount"] as? Int, 1)
        XCTAssertEqual(rig.session.with { $0.ambientChanges }, ["on"])

        // On, with its microphone given up for now: still on, and still not restarted.
        for microphone in [AmbientRecordingController.Listening.Microphone.waiting, .unavailable] {
            rig.session.with { $0.microphone = microphone }
            let waiting = try await startAmbient(rig, token: token)
            XCTAssertEqual(waiting.ok, true)
            XCTAssertEqual(waiting.message, "Ambient is already on.")
        }
        XCTAssertEqual(rig.session.with { $0.ambientChanges }, ["on"])

        let stopped = try object(try await act(rig, token: token, "stopSession"))
        XCTAssertEqual((stopped["status"] as? [String: Any])?["mode"] as? String, "idle")
    }

    func testRemoteStartAmbientResumesItWhenPaused() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.session.with { state in
            state.session = PhoneSyncRemoteSession(
                mode: .ambient, isPaused: true, startedAt: nil, markCount: 2, vaultLocked: false)
        }
        let resumed = try await startAmbient(rig, token: token)
        XCTAssertEqual(resumed.ok, true)
        XCTAssertEqual(resumed.message, "Ambient resumed.")
        XCTAssertEqual(resumed.status["mode"] as? String, "ambient")
        XCTAssertEqual(resumed.status["isPaused"] as? Bool, false)
        XCTAssertEqual(resumed.status["markCount"] as? Int, 2)
        XCTAssertEqual(rig.session.with { $0.ambientChanges }, ["unmute"], "resumed, not restarted")

        // A mute left from before it was switched off: unmuted before it comes on, never deaf.
        let left = makeRig(name: "left")
        let leftToken = try await pair(left)
        left.session.with { $0.mutedWhileOff = true }
        let started = try await startAmbient(left, token: leftToken)
        XCTAssertEqual(started.message, "Ambient started.")
        XCTAssertEqual(started.status["isPaused"] as? Bool, false)
        XCTAssertEqual(left.session.with { $0.ambientChanges }, ["unmute", "on"])

        // On, and waiting for a microphone it takes by itself (Bluetooth protection, sleep).
        let clamshell = makeRig(name: "clamshell")
        let clamshellToken = try await pair(clamshell)
        clamshell.session.with { $0.microphone = .waiting }
        let waiting = try await startAmbient(clamshell, token: clamshellToken)
        XCTAssertEqual(waiting.ok, true)
        XCTAssertEqual(waiting.message, "Ambient is on and waiting for the microphone.")
        XCTAssertEqual(clamshell.session.with { $0.ambientChanges }, ["on"])
    }

    func testRemoteStartAmbientNeverInterruptsAMeeting() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        for paused in [false, true] {
            rig.session.with { state in
                state.ambientBehindMeeting = true
                state.session = PhoneSyncRemoteSession(
                    mode: .meeting, isPaused: paused, startedAt: self.t0, markCount: 3, vaultLocked: false)
            }
            let before = rig.session.with { $0.session }
            let declined = try await startAmbient(rig, token: token)
            XCTAssertEqual(declined.ok, false)
            XCTAssertEqual(declined.message, "A meeting is already recording.")
            XCTAssertEqual(declined.status["mode"] as? String, "meeting")
            XCTAssertEqual(declined.status["isPaused"] as? Bool, paused)
            XCTAssertEqual(rig.session.with { $0.session }, before, "the meeting goes on as it was")
        }
        XCTAssertTrue(rig.session.with { $0.ambientChanges.isEmpty })

        // A meeting that starts while Ambient is still being asked what it is doing wins too.
        let raced = makeRig(name: "raced")
        let racedToken = try await pair(raced)
        raced.session.with { $0.onListeningRead[1] = { $0.session.mode = .meeting } }
        let late = try await startAmbient(raced, token: racedToken)
        XCTAssertEqual(late.ok, false)
        XCTAssertEqual(late.message, "A meeting is already recording.")
        XCTAssertTrue(raced.session.with { $0.ambientChanges.isEmpty })
    }

    /// The meeting begins once Ambient was already switched on or unmuted, while `startAmbient`
    /// waits to hear how that went.
    func testRemoteStartAmbientGivesWayToAMeetingThatBeginsWhileItStarts() async throws {
        let snooze = Date().addingTimeInterval(900)
        let trials: [(name: String, mode: PhoneSyncRemoteMode, muted: Bool, until: Date?, changes: [String])] = [
            ("off", .idle, false, nil, ["on", "off"]),
            ("off-muted", .idle, true, nil, ["unmute", "on", "off", "mute"]),
            ("off-snoozed", .idle, true, snooze, ["unmute", "on", "off", "mute"]),
            ("muted", .ambient, true, nil, ["unmute", "mute"]),
            ("snoozed", .ambient, true, snooze, ["unmute", "mute"]),
        ]
        for trial in trials {
            let rig = makeRig(name: "during-\(trial.name)")
            let token = try await pair(rig)
            let began = t0.addingTimeInterval(5)
            rig.session.with { state in
                state.session.mode = trial.mode
                if trial.mode == .ambient { state.session.isPaused = trial.muted } else { state.mutedWhileOff = trial.muted }
                state.muteUntil = trial.until
                state.onListeningRead[2] = { $0.beginMeeting(at: began) }
            }
            let declined = try await startAmbient(rig, token: token)
            XCTAssertEqual(declined.ok, false, trial.name)
            XCTAssertEqual(declined.message, "A meeting is already recording.", trial.name)
            XCTAssertEqual(declined.status["mode"] as? String, "meeting", trial.name)
            XCTAssertEqual(declined.status["startedAt"] as? Double, began.timeIntervalSince1970, trial.name)

            let after = rig.session.with { $0 }
            XCTAssertEqual(
                after.session, PhoneSyncRemoteSession(mode: .meeting, startedAt: began, vaultLocked: false),
                "\(trial.name): the meeting goes on as it began")
            XCTAssertEqual(after.ambientChanges, trial.changes, trial.name)
            XCTAssertEqual(after.ambientBehindMeeting, trial.mode == .ambient, trial.name)
            XCTAssertEqual(after.mutedWhileOff, trial.muted, trial.name)
            XCTAssertEqual(after.muteUntil, trial.until, trial.name)

            // Once the meeting ends, this Mac is back where it was before the iPhone asked.
            let stopped = try object(try await act(rig, token: token, "stopSession"))
            let ended = try XCTUnwrap(stopped["status"] as? [String: Any])
            XCTAssertEqual(ended["mode"] as? String, trial.mode.rawValue, trial.name)
            XCTAssertEqual(ended["isPaused"] as? Bool, trial.mode == .ambient, trial.name)
        }
    }

    func testRemoteStartAmbientThatCannotStartSaysWhyAndLeavesThingsAsTheyWere() async throws {
        typealias State = FakeSession.State
        // Known beforehand: neither switch is touched.
        let refusals: [(String, (inout State) -> Void)] = [
            ("Yap is switched off on this Mac.", { $0.yapIsOff = true }),
            ("Yap needs microphone access on this Mac.", { $0.microphoneAccess = false }),
        ]
        for (index, refusal) in refusals.enumerated() {
            let rig = makeRig(name: "refused-\(index)")
            let token = try await pair(rig)
            rig.session.with(refusal.1)
            let declined = try await startAmbient(rig, token: token)
            XCTAssertEqual(declined.ok, false)
            XCTAssertEqual(declined.message, refusal.0)
            XCTAssertEqual(declined.status["mode"] as? String, "idle")
            XCTAssertTrue(rig.session.with { $0.ambientChanges.isEmpty }, refusal.0)
        }

        // Found out by trying: off again, muted again, so it does not start listening later on.
        let trials: [(name: String, mode: PhoneSyncRemoteMode, muted: Bool, changes: [String])] = [
            ("off", .idle, false, ["on", "off"]),
            ("off-muted", .idle, true, ["unmute", "on", "off", "mute"]),
            ("muted", .ambient, true, ["unmute", "mute"]),
        ]
        for trial in trials {
            let rig = makeRig(name: trial.name)
            let token = try await pair(rig)
            rig.session.with { state in
                state.microphone = .unavailable
                state.session.mode = trial.mode
                if trial.mode == .ambient { state.session.isPaused = trial.muted } else { state.mutedWhileOff = trial.muted }
            }
            let declined = try await startAmbient(rig, token: token)
            XCTAssertEqual(declined.ok, false, trial.name)
            XCTAssertEqual(declined.message, "No microphone is available on this Mac.", trial.name)
            XCTAssertEqual(declined.status["mode"] as? String, trial.mode.rawValue, trial.name)
            XCTAssertEqual(declined.status["isPaused"] as? Bool, trial.mode == .ambient, trial.name)
            XCTAssertEqual(rig.session.with { $0.ambientChanges }, trial.changes, trial.name)
        }

        // Somebody at this Mac switched it off, or muted it, while it was starting: they win.
        let overruled: [(String, (inout State) -> Void)] = [
            ("switched-off", { $0.session.mode = .idle }), ("paused", { $0.session.isPaused = true }),
        ]
        for (name, change) in overruled {
            let rig = makeRig(name: name)
            let token = try await pair(rig)
            rig.session.with { $0.onListeningRead[2] = change }
            let declined = try await startAmbient(rig, token: token)
            XCTAssertEqual(declined.ok, false, name)
            XCTAssertEqual(declined.message, "Ambient was paused or turned off on this Mac.", name)
            XCTAssertEqual(rig.session.with { $0.ambientChanges }, ["on"], "\(name): not fought over")
        }
    }

    func testRemoteStartAmbientAndIdleStatusKeepTheAmbientVault() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.session.with { $0.session.vaultLocked = true }

        // Idle and locked: a whole, clean status that says so and holds nothing.
        for query in [nil, "includeCatchUp=true&windowMinutes=15"] {
            let response = try await status(rig, token: token, query: query)
            XCTAssertEqual(response.status, 200)
            let idle = try object(response)
            XCTAssertEqual(Set(idle.keys), statusKeys)
            XCTAssertEqual(idle["mode"] as? String, "idle")
            XCTAssertEqual(idle["isPaused"] as? Bool, false)
            XCTAssertTrue(idle["startedAt"] is NSNull)
            XCTAssertEqual(idle["vaultLocked"] as? Bool, true)
            XCTAssertTrue(idle["recentLine"] is NSNull)
            XCTAssertEqual(idle["catchUpBullets"] as? [String], [])
        }

        // The vault does not keep Ambient from being turned on. It keeps what Ambient hears.
        for expected in ["Ambient started.", "Ambient is already listening."] {
            let response = try await act(rig, token: token, "startAmbient")
            assertNothingSpoken(response, expected)
            let json = try object(response)
            XCTAssertEqual(json["ok"] as? Bool, true)
            XCTAssertEqual(json["message"] as? String, expected)
            let inner = try XCTUnwrap(json["status"] as? [String: Any])
            XCTAssertEqual(inner["mode"] as? String, "ambient")
            XCTAssertEqual(inner["vaultLocked"] as? Bool, true)
            XCTAssertTrue(inner["recentLine"] is NSNull)
            XCTAssertEqual(inner["catchUpBullets"] as? [String], [])
        }
        assertNothingSpoken(try await status(rig, token: token, query: "includeCatchUp=1"), "locked Ambient")
        XCTAssertTrue(rig.session.with { $0.recapsAsked.isEmpty }, "nothing was even read")
    }

    /// The same decisions over the real Ambient controller, without its microphone.
    func testRemoteStartAmbientOverTheRealController() async throws {
        let root = tmp.appendingPathComponent("ambient", isDirectory: true)
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
            storage: AmbientRecordingController.Storage(
                meetingsRoot: root, cuesURL: root.appendingPathComponent("cues.json"),
                loopsURL: root.appendingPathComponent("loops.json"),
                agentContextURL: root.appendingPathComponent("recent.md")))
        defer { controller.stop() }
        let app = FakeApp()
        app.config.ambientAgentContext = false
        app.config.ambientRoomAlerts = false
        let start = PhoneSyncRemoteAmbientStart(
            isMeetingRecording: { false }, isYapOff: { app.config.paused }, hasMicrophoneAccess: { true },
            listening: { controller.listeningNow() },
            setEnabled: { enabled in
                app.config.ambientEnabled = enabled
                controller.applyConfig(app.config)
            },
            liftMute: { controller.liftPrivacyMute() }, restoreMute: { controller.restoreLiftedPrivacyMute() })

        XCTAssertEqual(controller.listeningNow(), .init(isEnabled: false, isMuted: false, microphone: .unavailable))
        try await equal(await start.run(), .init(ok: true, message: "Ambient started."))
        XCTAssertTrue(controller.snapshot.isActivelyListening)
        try await equal(await start.run(), .init(ok: true, message: "Ambient is already listening."))

        controller.setPrivacyMuted(true, durationSeconds: 900)
        XCTAssertTrue(controller.listeningNow().isMuted)
        try await equal(await start.run(), .init(ok: true, message: "Ambient resumed."))
        XCTAssertTrue(controller.snapshot.isActivelyListening)
        XCTAssertNil(controller.snapshot.privacyMuteUntil, "the snooze is over, not waiting to fire")

        // Muted, then switched off: turned on from an iPhone, it listens.
        controller.setPrivacyMuted(true)
        app.config.ambientEnabled = false
        controller.applyConfig(app.config)
        XCTAssertFalse(controller.listeningNow().isEnabled)
        try await equal(await start.run(), .init(ok: true, message: "Ambient started."))
        XCTAssertTrue(controller.snapshot.isActivelyListening)

        // Behind a meeting it is on and waits; it does not count as having no microphone.
        controller.setPausedForManualMeeting(true)
        XCTAssertEqual(controller.listeningNow(), .init(isEnabled: true, isMuted: false, microphone: .waiting))
    }

    /// The same race over the real Ambient controller: its switch, its mute and its snooze are put
    /// back, and it stays out of the meeting's way during it and after it.
    func testRemoteStartAmbientPutsTheRealControllerBackWhenAMeetingBeginsMeanwhile() async throws {
        final class Mac: @unchecked Sendable {
            var isMeetingRecording = false
            var reads = 0
        }
        let trials: [(enabled: Bool, muted: Bool, snooze: TimeInterval?)] = [
            (false, false, nil), (false, true, nil), (false, true, 900), (true, true, nil), (true, true, 900),
        ]
        for (index, trial) in trials.enumerated() {
            // The meeting begins just before Ambient is looked at (it waits for the microphone),
            // or just after (it still had it).
            for beginsBeforeTheLook in [true, false] {
                let name = "\(trial), before the look: \(beginsBeforeTheLook)"
                let root = tmp.appendingPathComponent("race-\(index)-\(beginsBeforeTheLook)", isDirectory: true)
                let controller = AmbientRecordingController(
                    hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
                    storage: AmbientRecordingController.Storage(
                        meetingsRoot: root, cuesURL: root.appendingPathComponent("cues.json"),
                        loopsURL: root.appendingPathComponent("loops.json"),
                        agentContextURL: root.appendingPathComponent("recent.md")))
                defer { controller.stop() }
                let app = FakeApp()
                app.config.ambientAgentContext = false
                app.config.ambientRoomAlerts = false
                app.config.ambientEnabled = trial.enabled
                controller.applyConfig(app.config)
                if trial.muted { controller.setPrivacyMuted(true, durationSeconds: trial.snooze) }
                XCTAssertEqual(controller.listeningNow().isMuted, trial.muted, name)
                let snoozeEnd = controller.snapshot.privacyMuteUntil
                XCTAssertEqual(snoozeEnd == nil, trial.snooze == nil, name)

                let mac = Mac()
                func beginMeeting() {
                    controller.setPausedForManualMeeting(true)
                    mac.isMeetingRecording = true
                }
                let outcome = await PhoneSyncRemoteAmbientStart(
                    isMeetingRecording: { mac.isMeetingRecording }, isYapOff: { false },
                    hasMicrophoneAccess: { true },
                    listening: {
                        mac.reads += 1
                        if mac.reads == 2, beginsBeforeTheLook { beginMeeting() }
                        let now = controller.listeningNow()
                        if mac.reads == 2 {
                            XCTAssertTrue(now.isEnabled && !now.isMuted, "\(name): it had been turned on")
                            XCTAssertEqual(now.microphone, beginsBeforeTheLook ? .waiting : .open, name)
                            if !beginsBeforeTheLook { beginMeeting() }
                        }
                        return now
                    },
                    setEnabled: { enabled in
                        app.config.ambientEnabled = enabled
                        controller.applyConfig(app.config)
                    },
                    liftMute: { controller.liftPrivacyMute() },
                    restoreMute: { controller.restoreLiftedPrivacyMute() }
                ).run()
                XCTAssertEqual(outcome, .init(ok: false, message: "A meeting is already recording."), name)
                XCTAssertEqual(mac.reads, 2, name)

                XCTAssertEqual(app.config.ambientEnabled, trial.enabled, "\(name): the saved switch")
                let after = controller.listeningNow()
                XCTAssertEqual(after.isEnabled, trial.enabled, name)
                XCTAssertEqual(after.isMuted, trial.muted, name)
                XCTAssertEqual(after.microphone, .waiting, "\(name): still paused for the meeting")
                XCTAssertTrue(mac.isMeetingRecording, name)
                let restoredEnd = controller.snapshot.privacyMuteUntil
                XCTAssertEqual(restoredEnd == nil, snoozeEnd == nil, name)
                if let snoozeEnd, let restoredEnd {
                    XCTAssertEqual(restoredEnd.timeIntervalSince(snoozeEnd), 0, accuracy: 1, name)
                }

                controller.setPausedForManualMeeting(false)
                XCTAssertNotEqual(controller.listeningNow().microphone, .open, "\(name): it does not come on afterwards")
                XCTAssertFalse(controller.snapshot.isActivelyListening, name)
            }
        }
    }

    /// Somebody at this Mac mutes Ambient after `startAmbient` last looked at it, while it still
    /// looked unmuted, and before it puts things back: their mute stays, not the older one.
    func testRemoteStartAmbientKeepsAMuteMadeAfterItLastLooked() async throws {
        enum Choice: CaseIterable { case muted, snoozedLonger, snoozedShorter, mutedAndUnmuted }
        final class Mac: @unchecked Sendable {
            var isMeetingRecording = false
            var reads = 0
            var lastLook: AmbientRecordingController.Listening?
            var chosenEnd: Date?
        }
        var trial = 0
        for enabled in [true, false] {
            for olderSnooze: TimeInterval? in [nil, 900] {
                for meetingBegins in [true, false] {
                    for choice in Choice.allCases {
                        trial += 1
                        let name = "enabled \(enabled), older snooze \(olderSnooze ?? 0), meeting \(meetingBegins), \(choice)"
                        let root = tmp.appendingPathComponent("newer-mute-\(trial)", isDirectory: true)
                        let controller = AmbientRecordingController(
                            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
                            storage: AmbientRecordingController.Storage(
                                meetingsRoot: root, cuesURL: root.appendingPathComponent("cues.json"),
                                loopsURL: root.appendingPathComponent("loops.json"),
                                agentContextURL: root.appendingPathComponent("recent.md")))
                        defer { controller.stop() }
                        let app = FakeApp()
                        app.config.ambientAgentContext = false
                        app.config.ambientRoomAlerts = false
                        app.config.ambientEnabled = enabled
                        controller.applyConfig(app.config)
                        controller.setPrivacyMuted(true, durationSeconds: olderSnooze)

                        let mac = Mac()
                        let outcome = await PhoneSyncRemoteAmbientStart(
                            isMeetingRecording: {
                                // Asked right after the second look has been handed over, and right
                                // before anything is put back.
                                guard mac.reads == 2 else { return false }
                                if meetingBegins {
                                    controller.setPausedForManualMeeting(true)
                                    mac.isMeetingRecording = true
                                }
                                switch choice {
                                case .muted: controller.setPrivacyMuted(true)
                                case .snoozedLonger: controller.setPrivacyMuted(true, durationSeconds: 3600)
                                case .snoozedShorter: controller.setPrivacyMuted(true, durationSeconds: 300)
                                case .mutedAndUnmuted:
                                    controller.setPrivacyMuted(true)
                                    controller.setPrivacyMuted(false)
                                }
                                _ = controller.listeningNow()
                                mac.chosenEnd = controller.snapshot.privacyMuteUntil
                                return mac.isMeetingRecording
                            },
                            isYapOff: { false }, hasMicrophoneAccess: { true },
                            listening: {
                                mac.reads += 1
                                var now = controller.listeningNow()
                                // The other way to a rollback: no microphone opened.
                                if mac.reads == 2, !meetingBegins { now.microphone = .unavailable }
                                mac.lastLook = now
                                return now
                            },
                            setEnabled: { enabled in
                                app.config.ambientEnabled = enabled
                                controller.applyConfig(app.config)
                            },
                            liftMute: { controller.liftPrivacyMute() },
                            restoreMute: { controller.restoreLiftedPrivacyMute() }
                        ).run()
                        XCTAssertEqual(
                            outcome,
                            .init(
                                ok: false,
                                message: meetingBegins
                                    ? "A meeting is already recording." : "No microphone is available on this Mac."),
                            name)
                        XCTAssertEqual(mac.reads, 2, name)
                        XCTAssertEqual(mac.lastLook?.isMuted, false, "\(name): the last look came before the mute")

                        let after = controller.listeningNow()
                        XCTAssertEqual(after.isMuted, choice != .mutedAndUnmuted, name)
                        XCTAssertEqual(controller.snapshot.privacyMuteUntil, mac.chosenEnd, "\(name): the newer end, to the instant")
                        XCTAssertEqual(mac.chosenEnd != nil, choice == .snoozedLonger || choice == .snoozedShorter, name)
                        XCTAssertEqual(after.isEnabled, enabled, name)
                        XCTAssertEqual(app.config.ambientEnabled, enabled, "\(name): the saved switch")
                        XCTAssertEqual(mac.isMeetingRecording, meetingBegins, name)
                        if meetingBegins { XCTAssertEqual(after.microphone, .waiting, "\(name): still paused for the meeting") }
                    }
                }
            }
        }
    }

    /// A snooze still ends when it was to after a failed `startAmbient` switches Ambient back off:
    /// one made on this Mac meanwhile, and the older one that is put back.
    func testRemoteStartAmbientLeavesASnoozeThatStillEndsWhenItIsUndone() async throws {
        final class Mac: @unchecked Sendable {
            var isMeetingRecording = false
            var reads = 0
        }
        for meetingBegins in [true, false] {
            for newerSnooze in [true, false] {
                let name = "meeting \(meetingBegins), \(newerSnooze ? "newer" : "older") snooze"
                let (controller, app) = makeSnoozeRig()
                defer { controller.stop() }
                // 900 seconds cannot end within this test, so there only the newer one can.
                controller.setPrivacyMuted(true, durationSeconds: newerSnooze ? 900 : 1)

                let mac = Mac()
                let outcome = await PhoneSyncRemoteAmbientStart(
                    isMeetingRecording: {
                        guard mac.reads == 2 else { return false }
                        if meetingBegins {
                            controller.setPausedForManualMeeting(true)
                            mac.isMeetingRecording = true
                        }
                        if newerSnooze { controller.setPrivacyMuted(true, durationSeconds: 1) }
                        return mac.isMeetingRecording
                    },
                    isYapOff: { false }, hasMicrophoneAccess: { true },
                    listening: {
                        mac.reads += 1
                        var now = controller.listeningNow()
                        if mac.reads == 2, !meetingBegins { now.microphone = .unavailable }
                        return now
                    },
                    setEnabled: { enabled in
                        app.config.ambientEnabled = enabled
                        controller.applyConfig(app.config)
                    },
                    liftMute: { controller.liftPrivacyMute() },
                    restoreMute: { controller.restoreLiftedPrivacyMute() }
                ).run()
                XCTAssertFalse(outcome.ok, name)
                XCTAssertEqual(mac.reads, 2, name)

                try await assertSnoozeEnds(controller, name)
                XCTAssertFalse(controller.listeningNow().isEnabled, "\(name): the end of a snooze does not turn Ambient on")
                XCTAssertFalse(app.config.ambientEnabled, name)
                if meetingBegins {
                    XCTAssertEqual(controller.listeningNow().microphone, .waiting, "\(name): still paused for the meeting")
                    controller.setPausedForManualMeeting(false)
                }

                // Turned on later, it listens.
                app.config.ambientEnabled = true
                controller.applyConfig(app.config)
                XCTAssertEqual(controller.listeningNow(), .init(isEnabled: true, isMuted: false, microphone: .open), name)
            }
        }
    }

    /// The same for the switch on this Mac: off, or off and on again, a snooze keeps its end.
    func testASnoozeEndsWhenItWasToAfterAmbientIsSwitchedOff() async throws {
        for backOn in [false, true] {
            let name = backOn ? "off and on again" : "off"
            let (controller, app) = makeSnoozeRig()
            defer { controller.stop() }
            app.config.ambientEnabled = true
            controller.applyConfig(app.config)
            controller.setPrivacyMuted(true, durationSeconds: 1)
            app.config.ambientEnabled = false
            controller.applyConfig(app.config)
            if backOn {
                app.config.ambientEnabled = true
                controller.applyConfig(app.config)
            }
            try await assertSnoozeEnds(controller, name)
            XCTAssertEqual(controller.listeningNow().isEnabled, backOn, name)
            XCTAssertEqual(controller.snapshot.isActivelyListening, backOn, name)
        }
    }

    /// The real Ambient controller with its hardware off, and Ambient switched off.
    private func makeSnoozeRig() -> (AmbientRecordingController, FakeApp) {
        let root = tmp.appendingPathComponent("snooze-\(UUID().uuidString)", isDirectory: true)
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
            storage: AmbientRecordingController.Storage(
                meetingsRoot: root, cuesURL: root.appendingPathComponent("cues.json"),
                loopsURL: root.appendingPathComponent("loops.json"),
                agentContextURL: root.appendingPathComponent("recent.md")))
        let app = FakeApp()
        app.config.ambientAgentContext = false
        app.config.ambientRoomAlerts = false
        app.config.ambientEnabled = false
        controller.applyConfig(app.config)
        return (controller, app)
    }

    /// Waits for a snooze of about a second to end by itself, and not before it was to.
    private func assertSnoozeEnds(
        _ controller: AmbientRecordingController, _ name: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let began = Date()
        var end: Date?
        while controller.listeningNow().isMuted, Date().timeIntervalSince(began) < 10 {
            end = controller.snapshot.privacyMuteUntil ?? end
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let ended = Date()
        XCTAssertFalse(controller.listeningNow().isMuted, "\(name): muted for good", file: file, line: line)
        XCTAssertNil(controller.snapshot.privacyMuteUntil, name, file: file, line: line)
        let due = try XCTUnwrap(end, "\(name): it was still snoozed to begin with", file: file, line: line)
        XCTAssertGreaterThan(ended.timeIntervalSince(due), -0.1, "\(name): not early", file: file, line: line)
    }

    func testRemoteActionRefusesWhatItDoesNotKnow() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.session.with { $0.session = PhoneSyncRemoteSession(mode: .meeting, vaultLocked: false) }
        let path = PhoneSyncRemoteRoute.action

        for action in ["deleteEverything", "", "StartMeeting", "startmeeting", "catchup", " stopSession", "start Meeting"] {
            let refused = try await act(rig, token: token, action)
            XCTAssertEqual(refused.status, 400, action)
            XCTAssertEqual(try object(refused) as? [String: String], ["error": "Unknown action"], action)
        }
        for window in [0, 1, 7, 20, -5, 60] {
            let refused = try await act(rig, token: token, "catchUp", window: window)
            XCTAssertEqual(refused.status, 400, "\(window)")
            XCTAssertEqual(try object(refused) as? [String: String], ["error": "windowMinutes must be 5, 10 or 15"])
        }
        // Not JSON, not an object, no action, an action that is not text, a window that is not a number.
        let bodies = [
            "{nope", "[]", "\"startMeeting\"", "{}", "{\"action\":5}", "{\"action\":null}",
            "{\"action\":\"catchUp\",\"windowMinutes\":\"5\"}", "{\"action\":\"catchUp\",\"windowMinutes\":5.5}", "",
        ]
        for raw in bodies {
            let refused = await rig.engine.respond(
                to: PhoneSyncHTTPRequest(
                    method: "POST", path: path, headers: ["authorization": "Bearer \(token)"], body: Data(raw.utf8)),
                connection: connection)
            XCTAssertEqual(refused.status, 400, raw)
            XCTAssertEqual(try object(refused) as? [String: String], ["error": "Invalid JSON body"], raw)
        }
        // A window on an action that does not read one is checked all the same, and unknown keys are ignored.
        try await equal(try await act(rig, token: token, "markMoment", window: 7).status, 400)
        let extra = await rig.engine.respond(
            to: try request("POST", path, token: token, json: ["action": "markMoment", "note": "hello", "windowMinutes": 15]),
            connection: connection)
        XCTAssertEqual(extra.status, 200)
        XCTAssertEqual((try object(extra)["status"] as? [String: Any])?["catchUpWindowMinutes"] as? Int, 15)

        // None of the refused ones reached the session.
        XCTAssertEqual(rig.session.with { $0.performed }, [.markMoment])
        XCTAssertEqual(rig.session.with { $0.session.mode }, .meeting)
    }

    func testRemoteCatchUpWaitsItsTurnBehindADictationOnThisMac() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.session.with { $0.session = PhoneSyncRemoteSession(mode: .meeting, vaultLocked: false) }
        let liveBullets = ["Maya: Let's ship the beta on Thursday.", "Raj: I'll send the launch checklist."]

        // This Mac is dictating: the whole catch-up, which needs the recognizer and the LLM, is
        // not started. The iPhone hears why, and still gets what the session holds in memory.
        rig.compute.with { $0.dictating = true }
        let busy = try object(try await act(rig, token: token, "catchUp", window: 10))
        XCTAssertEqual(busy["ok"] as? Bool, false)
        XCTAssertEqual(busy["message"] as? String, "This Mac is busy right now. Try again in a moment.")
        XCTAssertEqual((busy["status"] as? [String: Any])?["catchUpBullets"] as? [String], liveBullets)
        let polled = try object(try await status(rig, token: token, query: "includeCatchUp=1&window=10"))
        XCTAssertEqual(polled["catchUpBullets"] as? [String], liveBullets, "a status always answers")
        XCTAssertEqual(rig.session.with { $0.recapsAsked }, ["live-10", "live-10"], "the whole catch-up was never begun")
        // Steering the session needs neither the recognizer nor the LLM, so it is not held up.
        try await equal(try object(try await act(rig, token: token, "markMoment"))["ok"] as? Bool, true)
        try await equal(try object(try await act(rig, token: token, "togglePause"))["ok"] as? Bool, true)
        rig.compute.with { $0.dictating = false }

        // A catch-up under way holds the one compute slot: an iPhone's take does not run beside it.
        rig.session.with { state in
            state.recapsAsked = []
            state.fullDelay = 5
        }
        async let slow = act(rig, token: token, "catchUp", window: 15)
        try await waitFor("the catch-up has the slot") { rig.engine.computeJobs.current == .recap }
        let beside = try await chunk(rig, token: token, session: "AMB", seq: 0, mode: "ambient")
        XCTAssertEqual(beside.status, 503)
        XCTAssertEqual(try code(beside), "busy")
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty })
        let capabilities = try object(await rig.engine.respond(
            to: try request("GET", PhoneSyncComputeRoute.capabilities, token: token), connection: connection))
        XCTAssertEqual(capabilities["busy"] as? Bool, true)

        // A dictation starts on this Mac: the catch-up stops at once and gives everything back.
        let began = Date()
        rig.engine.interactiveDictationBegan()
        let interrupted = try object(try await slow)
        XCTAssertLessThan(Date().timeIntervalSince(began), 2, "answered at once, not when the catch-up would have ended")
        XCTAssertEqual(interrupted["ok"] as? Bool, false)
        XCTAssertEqual(interrupted["message"] as? String, "This Mac is busy right now. Try again in a moment.")
        XCTAssertEqual((interrupted["status"] as? [String: Any])?["catchUpBullets"] as? [String], liveBullets)
        try await waitFor("the slot came back") { rig.engine.computeJobs.isIdle }
        try await waitFor("the catch-up was really stopped") { rig.session.with { $0.fullCancelled } == 1 }

        // And afterwards a catch-up is taken again.
        rig.session.with { $0.fullDelay = 0 }
        let after = try object(try await act(rig, token: token, "catchUp", window: 15))
        XCTAssertEqual(after["ok"] as? Bool, true)
        XCTAssertEqual(
            ((after["status"] as? [String: Any])?["catchUpBullets"] as? [String])?.first, "15m · The beta ships Thursday.")
    }

    // MARK: - 3. What Remote reads

    func testRemoteRecapReadsTheLiveSessionAndNothingWhileLocked() async throws {
        let now = t0
        let meeting = LiveMeetingRecapInput(
            sessionId: "MEETING-1", title: "Launch", startedAt: now.addingTimeInterval(-400), baseSeconds: 0,
            currentSessionSeconds: 400,
            segments: [
                MeetingSegment(id: "old", speakerId: "S1", speakerLabel: "Maya", start: 10, end: 20, text: "This was said six minutes ago and is outside five."),
                MeetingSegment(id: "a", speakerId: "S1", speakerLabel: "Maya", start: 200, end: 210, text: "We agreed the beta ships on Thursday morning. It took us most of the week to get there, because the review was slow, the "
                    + "signing broke twice, and half of the testers were on the wrong build until yesterday. Now all of them have it and nobody has found "
                    + "anything that would stop us, so I would rather not touch it again before then."),
                MeetingSegment(id: "b", speakerId: "S2", speakerLabel: "Raj", start: 380, end: 395, text: "I will send the launch checklist tonight."),
            ])
        let live = PhoneSyncRemoteRecapEngine.live(
            window: .five, now: now, activeMeeting: meeting, liveAmbient: nil, ambientVaultEnabled: false)
        XCTAssertFalse(live.vaultLocked)
        XCTAssertEqual(live.recentLine, "I will send the launch checklist tonight.", "the last thing said")
        XCTAssertFalse(live.bullets.isEmpty)
        XCTAssertTrue(live.bullets.joined(separator: " ").contains("checklist"))
        XCTAssertFalse(live.bullets.joined(separator: " ").contains("six minutes ago"), "outside the window")
        // A wider window reaches further back.
        let wide = PhoneSyncRemoteRecapEngine.live(
            window: .ten, now: now, activeMeeting: meeting, liveAmbient: nil, ambientVaultEnabled: false)
        XCTAssertGreaterThanOrEqual(wide.bullets.count, live.bullets.count)

        // The vault on, either way it can be: nothing, and not a word of the meeting either.
        let lockedAmbient = LiveAmbientRecapInput(
            isEnabled: true, isVaultLocked: true, hasActiveLockedEpisode: true, activeDocument: nil)
        for locked in [
            PhoneSyncRemoteRecapEngine.live(
                window: .fifteen, now: now, activeMeeting: meeting, liveAmbient: nil, ambientVaultEnabled: true),
            PhoneSyncRemoteRecapEngine.live(
                window: .fifteen, now: now, activeMeeting: meeting, liveAmbient: lockedAmbient, ambientVaultEnabled: false),
        ] {
            XCTAssertEqual(locked, .locked)
            XCTAssertNil(locked.recentLine)
            XCTAssertEqual(locked.bullets, [])
        }

        // Nothing recording and nothing said: an empty recap, not a locked one.
        let silent = PhoneSyncRemoteRecapEngine.live(
            window: .five, now: now, activeMeeting: nil, liveAmbient: nil, ambientVaultEnabled: false)
        XCTAssertEqual(silent, PhoneSyncRemoteRecap())

        // Live means in memory: a saved session on disk is not opened for it.
        let root = tmp.appendingPathComponent("Meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var opened = 0
        let scanned = QuickRecapCollector.collectTurns(
            windowSeconds: 300, now: now, activeMeeting: meeting, liveAmbient: nil,
            meetingsRoot: tmp.appendingPathComponent("no-such-folder"), isSessionEncrypted: { _ in opened += 1; return false },
            scansSavedSessions: false)
        XCTAssertEqual(scanned.turns.map(\.text).last, "I will send the launch checklist tonight.")
        XCTAssertEqual(opened, 0)

        // The whole catch-up: the local LLM's bullets, asked once.
        final class Asked: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func note() { lock.lock(); count += 1; lock.unlock() }
            var times: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let asked = Asked()
        let summarizer = QuickRecapSummarizer(
            llmComplete: { _, _, _ in
                asked.note()
                return #"{"gist":"The beta ships Thursday morning.","positions":[{"turn":"t2","text":"Raj will send the launch checklist tonight."}]}"#
            }, modelLabelProvider: { "Test LLM" })
        let snapshot = QuickRecapCollector.makeSnapshot(
            window: .five, now: now,
            turns: QuickRecapCollector.collectTurns(
                windowSeconds: 300, now: now, activeMeeting: meeting, scansSavedSessions: false
            ).turns,
            lockedAmbientCount: 0, ambientIsEnabled: false, activeMeetingSessionId: "MEETING-1", meetingIsRecording: true)
        let full = await PhoneSyncRemoteRecapEngine.full(snapshot, summarizer: summarizer, vaultLocked: { false })
        XCTAssertEqual(full.bullets, ["The beta ships Thursday morning.", "Raj will send the launch checklist tonight."])
        XCTAssertEqual(full.recentLine, "I will send the launch checklist tonight.")
        XCTAssertEqual(asked.times, 1)

        // The vault on before the work: the LLM is never shown a word.
        let fresh = QuickRecapSummarizer(
            llmComplete: { _, _, _ in
                asked.note()
                return "- Something."
            }, modelLabelProvider: { "Test LLM" })
        let refused = await PhoneSyncRemoteRecapEngine.full(snapshot, summarizer: fresh, vaultLocked: { true })
        XCTAssertEqual(refused, .locked)
        XCTAssertEqual(asked.times, 1, "locked, so the LLM was not asked")

        // The vault switched on while the LLM was writing: what it wrote is not sent.
        final class Flip: @unchecked Sendable {
            private let lock = NSLock()
            private var asks = 0
            func next() -> Bool { lock.lock(); defer { lock.unlock() }; asks += 1; return asks > 1 }
        }
        let flip = Flip()
        let raced = await PhoneSyncRemoteRecapEngine.full(snapshot, summarizer: fresh, vaultLocked: { flip.next() })
        XCTAssertEqual(raced, .locked)

        // An iPhone's catch-up waits behind this Mac's own requests in the LLM's queue.
        XCTAssertEqual(PhoneSyncComputePipeline.llmPriority, "low")
        XCTAssertEqual(PhoneSyncRemoteRecapEngine.llmRequestGroup, "phone-remote-recap")
    }

    func testRemoteQueriesAndWhatIsSentAreKeptInBounds() {
        // The query string of the request target.
        XCTAssertEqual(PhoneSyncRemote.query(nil), [:])
        XCTAssertEqual(PhoneSyncRemote.query(""), [:])
        XCTAssertEqual(PhoneSyncRemote.query("window=10&includeCatchUp=1"), ["window": "10", "includeCatchUp": "1"])
        XCTAssertEqual(PhoneSyncRemote.query("window=10&window=15"), ["window": "10"], "the first of a repeated name")
        XCTAssertEqual(PhoneSyncRemote.query("flag&x=a%20b&=nameless"), ["flag": "", "x": "a b"])
        XCTAssertEqual(PhoneSyncRemote.query("a=b=c"), ["a": "b=c"])
        XCTAssertEqual(PhoneSyncRemote.window(nil), .five)
        XCTAssertEqual(PhoneSyncRemote.window("5"), .five)
        XCTAssertEqual(PhoneSyncRemote.window("10"), .ten)
        XCTAssertEqual(PhoneSyncRemote.window("15"), .fifteen)
        for bad in ["", "7", "05x", "5.0", "-5", "１０", "999", " 5"] { XCTAssertNil(PhoneSyncRemote.window(bad), bad) }
        for on in ["1", "true", "TRUE", "True", "yes", "YES"] { XCTAssertEqual(PhoneSyncRemote.flag(on), true, on) }
        for off in [nil, "0", "false", "FALSE", "no", "No"] { XCTAssertEqual(PhoneSyncRemote.flag(off), false, off ?? "nil") }
        for bad in ["", "2", "on", "maybe", "truee", " true", "t"] { XCTAssertNil(PhoneSyncRemote.flag(bad), bad) }
        // `windowMinutes` is what the iPhone writes, `window` is taken for it, and the two agree.
        XCTAssertEqual(PhoneSyncRemote.window(in: [:]), .five)
        XCTAssertEqual(PhoneSyncRemote.window(in: ["windowMinutes": "15"]), .fifteen)
        XCTAssertEqual(PhoneSyncRemote.window(in: ["window": "10"]), .ten)
        XCTAssertEqual(PhoneSyncRemote.window(in: ["windowMinutes": "10", "window": "10"]), .ten)
        XCTAssertNil(PhoneSyncRemote.window(in: ["windowMinutes": "10", "window": "15"]), "they disagree")
        XCTAssertNil(PhoneSyncRemote.window(in: ["windowMinutes": "7"]))
        XCTAssertNil(PhoneSyncRemote.window(in: ["windowMinutes": "10", "window": "7"]), "one of them is no window")
        XCTAssertNil(PhoneSyncRemote.window(in: ["windowMinutes": "", "window": "10"]))
        XCTAssertNil(PhoneSyncRemote.window(in: ["windowMinutes": "120"]))

        // The parser hands the query over, and the path is still the path.
        var accumulator = PhoneSyncHTTPAccumulator()
        let parsed = accumulator.append(
            Data("GET /v1/remote/status?window=10&includeCatchUp=1#frag HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
        XCTAssertEqual(
            parsed,
            .request(PhoneSyncHTTPRequest(
                method: "GET", path: "/v1/remote/status", headers: ["host": "x"], query: "window=10&includeCatchUp=1")))
        var plain = PhoneSyncHTTPAccumulator()
        XCTAssertEqual(
            plain.append(Data("GET /v1/remote/status HTTP/1.1\r\nHost: x\r\n\r\n".utf8)),
            .request(PhoneSyncHTTPRequest(method: "GET", path: "/v1/remote/status", headers: ["host": "x"])))
        var fragment = PhoneSyncHTTPAccumulator()
        XCTAssertEqual(
            fragment.append(Data("GET /v1/ping#a?b=1 HTTP/1.1\r\nHost: x\r\n\r\n".utf8)),
            .request(PhoneSyncHTTPRequest(method: "GET", path: "/v1/ping", headers: ["host": "x"])),
            "what follows # is no query")

        // What is sent is one line each, without control characters, and bounded.
        XCTAssertEqual(PhoneSyncRemote.line("  two\nlines\u{1B}[31m here \r\n", limit: 100), "two lines[31m here")
        XCTAssertNil(PhoneSyncRemote.line("   \n ", limit: 100))
        XCTAssertNil(PhoneSyncRemote.line(nil, limit: 100))
        XCTAssertEqual(PhoneSyncRemote.line(String(repeating: "a", count: 900), limit: 500)?.count, 500)
        let many = (0..<20).map { "bullet \($0)" } + ["", "  "]
        XCTAssertEqual(PhoneSyncRemote.bullets(many).count, PhoneSyncRemote.maxBullets)
        XCTAssertEqual(PhoneSyncRemote.bullets(["", " ", "kept"]), ["kept"])
        let long = PhoneSyncRemote.status(
            macId: "M", macName: "Mac", session: PhoneSyncRemoteSession(mode: .meeting, vaultLocked: false),
            recap: PhoneSyncRemoteRecap(
                recentLine: String(repeating: "x", count: 5_000), bullets: [String(repeating: "y", count: 5_000)]),
            window: .ten, now: t0)
        XCTAssertEqual(long.recentLine?.count, PhoneSyncRemote.maxLineCharacters)
        XCTAssertEqual(long.catchUpBullets.first?.count, PhoneSyncRemote.maxBulletCharacters)

        // This Mac's own identifier is stable, and is not the hardware's.
        XCTAssertEqual(PhoneSyncNetwork.macID, PhoneSyncNetwork.macID)
        XCTAssertNotNil(UUID(uuidString: PhoneSyncNetwork.macID))
    }

    // MARK: - 4. Capabilities

    func testCapabilitiesAdvertiseStreamingAndRemoteSession() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let response = await rig.engine.respond(
            to: try request("GET", PhoneSyncComputeRoute.capabilities, token: token), connection: connection)
        XCTAssertEqual(response.status, 200)
        let json = try object(response)
        XCTAssertEqual(json["supportsStreaming"] as? Bool, true)
        XCTAssertEqual(json["supportsRemoteSession"] as? Bool, true)
        // Everything an iPhone already reads is still there, unchanged.
        for key in [
            "enabled", "macName", "macModel", "asrModel", "asrReady", "formatterReady", "repairReady", "llmModel",
            "llmRunning", "llmInstalled", "llmEnabled", "supportsAudioFormats", "busy",
        ] {
            XCTAssertNotNil(json[key], key)
        }
        XCTAssertEqual(json["supportsAudioFormats"] as? [String], ["m4a", "wav", "pcm16k"])
        XCTAssertEqual(json["maxStreamDictationSeconds"] as? Int, 600)
        // Makima's: whether this Mac can write an answer, and whether she does something here.
        XCTAssertNotNil(json["supportsChat"] as? Bool)
        XCTAssertNotNil(json["__KEEP_MAKIMA_REMOTE__"] as? [String: Any])
        XCTAssertEqual(json.count, 18)

        // `/v1/sync` carries the same object.
        let synced = try object(await rig.engine.respond(
            to: try request("POST", "/v1/sync", token: token, json: ["deviceId": "IPHONE-1", "since": 0]),
            connection: connection))
        let compute = try XCTUnwrap(synced["compute"] as? [String: Any])
        XCTAssertEqual(compute["supportsStreaming"] as? Bool, true)
        XCTAssertEqual(compute["supportsRemoteSession"] as? Bool, true)

        // Switched off, this Mac still says what it could do: the iPhone shows why it is not used.
        rig.app.config.phoneSyncComputeEnabled = false
        let off = try object(await rig.engine.respond(
            to: try request("GET", PhoneSyncComputeRoute.capabilities, token: token), connection: connection))
        XCTAssertEqual(off["enabled"] as? Bool, false)
        XCTAssertEqual(off["supportsStreaming"] as? Bool, true)

        // What a Mac from before sends still decodes, and says neither.
        let old = try JSONDecoder().decode(
            PhoneSyncComputeCapabilities.self,
            from: Data(
                #"{"enabled":true,"macName":"Old Mac","macModel":"Apple M2","asrModel":"Parakeet v3","asrReady":true,"formatterReady":true,"repairReady":true,"llmModel":null,"llmRunning":false,"llmInstalled":false,"llmEnabled":false,"supportsAudioFormats":["m4a","wav","pcm16k"],"busy":false}"#
                    .utf8))
        XCTAssertNil(old.supportsStreaming)
        XCTAssertNil(old.maxStreamDictationSeconds)
        XCTAssertNil(old.supportsRemoteSession)
        XCTAssertTrue(old.available)
        // And this Mac's reply decodes as the same type an iPhone uses.
        let mine = try JSONDecoder().decode(PhoneSyncComputeCapabilities.self, from: response.body)
        XCTAssertEqual(mine.supportsStreaming, true)
        XCTAssertEqual(mine.supportsRemoteSession, true)
        XCTAssertTrue(PhoneSyncComputeRoute.isWork(PhoneSyncComputeRoute.streamChunk))
        XCTAssertTrue(PhoneSyncComputeRoute.isWork(PhoneSyncComputeRoute.streamFinish))
        XCTAssertFalse(PhoneSyncComputeRoute.isWork(PhoneSyncComputeRoute.streamCancel))
    }

    // MARK: - 5. A dictation stream

    func testDictationStreamGathersPiecesAndFinishesThroughThePipeline() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        XCTAssertEqual(PhoneSyncComputeRoute.streamChunk, "/v1/compute/stream/chunk")
        XCTAssertEqual(PhoneSyncComputeRoute.streamFinish, "/v1/compute/stream/finish")
        XCTAssertEqual(PhoneSyncComputeRoute.streamCancel, "/v1/compute/stream/cancel")
        let session = UUID().uuidString
        rig.compute.with { $0.script = ["um ship", "um ship it on", "um ship it on thursday"] }

        // The first piece: a second of audio, added and answered at once.
        let one = pcm(seconds: 1)
        let first = try await chunk(rig, token: token, session: session, seq: 0, audio: one, isSpeech: true)
        XCTAssertEqual(first.status, 200, text(first))
        let firstJSON = try object(first)
        XCTAssertEqual(Set(firstJSON.keys), ["sessionId", "seq", "partialText", "acceptedBytes", "bufferedSeconds"])
        XCTAssertEqual(firstJSON["sessionId"] as? String, session)
        XCTAssertEqual(firstJSON["seq"] as? Int, 0)
        XCTAssertEqual(firstJSON["partialText"] as? String, "", "a preview is not waited for")
        XCTAssertEqual(firstJSON["acceptedBytes"] as? Int, one.count)
        XCTAssertEqual(firstJSON["bufferedSeconds"] as? Double, 1)
        XCTAssertEqual(rig.engine.streams.count, 1)
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 16_000)
        // It is looked at afterwards, since this Mac is idle.
        try await previewed(rig, "um ship", session: session)

        // The second: its answer has what was read by then. The preview reads the take so far,
        // with the recognizer alone.
        let second = try object(try await chunk(rig, token: token, session: session, seq: 1, seconds: 1.5))
        XCTAssertEqual(second["seq"] as? Int, 1)
        XCTAssertEqual(second["partialText"] as? String, "um ship")
        XCTAssertEqual(second["bufferedSeconds"] as? Double, 2.5)
        try await previewed(rig, "um ship it on", session: session)
        let previews = rig.compute.with { $0.jobs }
        XCTAssertEqual(previews.map(\.samples.count), [16_000, 40_000])
        XCTAssertTrue(previews.allSatisfy { $0.options.recognizeOnly && !$0.options.wantsPolish }, "no LLM for a preview")

        // A sliver too short to be worth another look is added without one.
        let sliver = try object(try await chunk(rig, token: token, session: session, seq: 2, seconds: 0.1))
        XCTAssertEqual(sliver["partialText"] as? String, "um ship it on", "the last preview stands")
        XCTAssertEqual(sliver["bufferedSeconds"] as? Double, 2.6)
        XCTAssertEqual(rig.compute.with { $0.jobs.count }, 2)
        // And a piece the iPhone's voice detector found empty is added, and not looked at either.
        let quiet = try object(try await chunk(rig, token: token, session: session, seq: 3, seconds: 0.5, isSpeech: false))
        XCTAssertEqual(quiet["partialText"] as? String, "um ship it on")
        XCTAssertEqual(quiet["bufferedSeconds"] as? Double, 3.1)
        XCTAssertEqual(rig.compute.with { $0.jobs.count }, 2)
        XCTAssertTrue(rig.engine.computeJobs.isIdle, "a preview never keeps the slot")

        // finish: the stream is taken out, the whole take goes through the dictation pipeline
        // once, and the audio is gone.
        let finished = try await finish(rig, token: token, session: session)
        XCTAssertEqual(finished.status, 200, text(finished))
        let json = try object(finished)
        XCTAssertEqual(
            Set(json.keys),
            [
                "sessionId", "rawText", "polishedText", "modelUsed", "elapsedMs", "audioSeconds", "polishApplied",
                "timingsMs",
            ])
        let timings = try XCTUnwrap(json["timingsMs"] as? [String: Int])
        XCTAssertEqual(Set(timings.keys), ["wait", "asr", "neural", "polish", "total"])
        XCTAssertEqual(timings["asr"], 40)
        XCTAssertEqual(timings["neural"], 9)
        XCTAssertEqual(timings["polish"], 120)
        XCTAssertEqual(json["sessionId"] as? String, session)
        XCTAssertEqual(json["rawText"] as? String, "um ship it on thursday")
        XCTAssertEqual(json["polishedText"] as? String, "Ship it on Thursday.")
        XCTAssertEqual(json["modelUsed"] as? String, "Parakeet v3 + Gemma 4 E2B (MLX)")
        XCTAssertEqual(json["polishApplied"] as? Bool, true)
        XCTAssertEqual(json["audioSeconds"] as? Double, 3.1)
        XCTAssertNotNil(json["elapsedMs"] as? Int)
        let job = try XCTUnwrap(rig.compute.with { $0.jobs.last })
        XCTAssertEqual(job.samples.count, 49_600, "every piece, in order, and nothing else")
        XCTAssertFalse(job.options.recognizeOnly)
        XCTAssertTrue(job.options.wantsPolish, "the whole pipeline unless asked otherwise")
        XCTAssertNil(job.language)
        XCTAssertEqual(rig.engine.streams.count, 0, "the stream is gone")
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0, "and so is its audio")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)

        // It is finished once. Asked again, or sent another piece under that name, it is a new story.
        let twice = try await finish(rig, token: token, session: session)
        XCTAssertEqual(twice.status, 404)
        XCTAssertEqual(try code(twice), "unknown_session")
        try await equal(try code(try await finish(rig, token: token, session: "never-started")), "unknown_session")

        // applyPolish false: the recognizer's words as they are, and a language tag is passed on.
        rig.compute.with { $0.script = [] }
        _ = try await chunk(rig, token: token, session: "RAW", seq: 0, isSpeech: false)
        let raw = try object(try await finish(rig, token: token, session: "RAW", ["applyPolish": false, "language": "pt-BR"]))
        XCTAssertEqual(raw["rawText"] as? String, "um ship it on thursday")
        XCTAssertTrue(raw["polishedText"] is NSNull, "never the recognizer's words again: polish did not run")
        XCTAssertEqual(raw["modelUsed"] as? String, "Parakeet v3")
        XCTAssertEqual(raw["polishApplied"] as? Bool, false)
        let rawJob = try XCTUnwrap(rig.compute.with { $0.jobs.last })
        XCTAssertTrue(rawJob.options.recognizeOnly)
        XCTAssertEqual(rawJob.language, "pt-BR")

        // A stream nobody said anything into finishes as an empty take, without the recognizer.
        let before = rig.compute.with { $0.jobs.count }
        _ = try await chunk(rig, token: token, session: "TINY", seq: 0, seconds: 0.02, isSpeech: false)
        let empty = try object(try await finish(rig, token: token, session: "TINY"))
        XCTAssertEqual(empty["rawText"] as? String, "")
        XCTAssertTrue(empty["polishedText"] is NSNull)
        XCTAssertTrue(empty["modelUsed"] is NSNull, "no model was asked")
        XCTAssertEqual(empty["polishApplied"] as? Bool, false)
        XCTAssertEqual(rig.compute.with { $0.jobs.count }, before)
        XCTAssertEqual(rig.engine.streams.count, 0)

        // A language that is not a tag is refused before the stream is touched.
        _ = try await chunk(rig, token: token, session: "LANG", seq: 0, isSpeech: false)
        for bad in ["e", "en_US", "english please", String(repeating: "a", count: 36), "en;rm"] {
            let refused = try await finish(rig, token: token, session: "LANG", ["language": bad])
            XCTAssertEqual(refused.status, 400, bad)
            XCTAssertEqual(try code(refused), "invalid_request", bad)
        }
        XCTAssertEqual(rig.engine.streams.count, 1, "refused, so the stream is still there to finish")
        try await equal(try await finish(rig, token: token, session: "LANG", ["language": "en"]).status, 200)
        XCTAssertEqual(rig.engine.streams.count, 0)
    }

    func testAPieceIsAnsweredWithoutWaitingForItsPreview() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.compute.with { $0.delay = 5 }
        let asked = Date()
        for seq in 0..<5 { try await equal(try await chunk(rig, token: token, seq: seq).status, 200) }
        XCTAssertLessThan(Date().timeIntervalSince(asked), 3, "the preview alone takes five seconds")
        try await waitFor("the preview is running") { rig.compute.with { $0.jobs.count } == 1 }
        XCTAssertEqual(rig.compute.with { $0.jobs.count }, 1, "one at a time")
        // A preview keeps nobody out, so this Mac does not say that it is busy.
        let capabilities = try object(await rig.engine.respond(
            to: try request("GET", PhoneSyncComputeRoute.capabilities, token: token), connection: connection))
        XCTAssertEqual(capabilities["busy"] as? Bool, false)
        // Nor does any other work wait for it to end.
        let id = await rig.engine.admitCompute(.polish, wait: 2)
        rig.engine.computeJobs.end(try XCTUnwrap(id))
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 1)
        _ = try await cancel(rig, token: token)
    }

    func testAPreviewIsCalledOffForTheFinishThatFollowsIt() async throws {
        // The rig's own patience is 80 ms, and the recognizer cannot be cut short: the preview
        // lets go of it well after that, and the take is still finished.
        let rig = makeRig()
        let token = try await pair(rig)
        XCTAssertEqual(PhoneSyncProtocol.streamFinishWait, 2)
        rig.compute.with { $0.stubborn = 0.7 }
        try await equal(try await chunk(rig, token: token, seq: 0).status, 200)
        try await waitFor("the preview is with the recognizer") { rig.compute.with { $0.jobs.count } == 1 }
        // What an iPhone sends once Stop was pressed: nothing is looked at for it.
        try await equal(try await chunk(rig, token: token, seq: 1, seconds: 3, isSpeech: false).status, 200)
        let finished = try await finish(rig, token: token)
        XCTAssertEqual(finished.status, 200, text(finished))
        let jobs = rig.compute.with { $0.jobs }
        XCTAssertEqual(jobs.map(\.samples.count), [16_000, 64_000], "the preview, and the take")
        XCTAssertEqual(jobs.map(\.options.recognizeOnly), [true, false])
        let waited = try XCTUnwrap((try object(finished)["timingsMs"] as? [String: Int])?["wait"])
        XCTAssertGreaterThan(waited, 100, "it says how long the preview held it up")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)

        // One that never lets go is not waited for much longer than that.
        rig.compute.with { $0.stubborn = 6 }
        try await equal(try await chunk(rig, token: token, session: "STUCK", seq: 0).status, 200)
        try await waitFor("the preview is with the recognizer") { rig.compute.with { $0.jobs.count } == 3 }
        let asked = Date()
        let declined = try await finish(rig, token: token, session: "STUCK")
        XCTAssertEqual(try code(declined), "busy")
        let took = Date().timeIntervalSince(asked)
        XCTAssertGreaterThan(took, 1.8)
        XCTAssertLessThan(took, 4)
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)
    }

    func testAStreamOfMoreThanAMinuteIsPreviewedInWindowsAndFinishedWhole() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.compute.with { $0.script = (1...40).map { "w\($0)" } }
        // A minute and a half, as an iPhone sends it while the user talks.
        for seq in 0..<9 {
            try await equal(try await chunk(rig, token: token, seq: seq, seconds: 10).status, 200, "\(seq)")
            try await waitFor("piece \(seq) was looked at") {
                rig.engine.computeJobs.isIdle && rig.compute.with { $0.jobs.count } > seq
            }
        }
        let previews = rig.compute.with { $0.jobs }
        XCTAssertTrue(previews.allSatisfy { $0.samples.count <= 15 * 16_000 }, "never more than the window")
        XCTAssertTrue(previews.allSatisfy { $0.options.recognizeOnly })
        // The iPhone shows the take so far, and not only what the last window said.
        let partial = try XCTUnwrap(rig.engine.streams.state(of: key())?.partialText)
        XCTAssertGreaterThanOrEqual(partial.split(separator: " ").count, 5, partial)

        rig.compute.with { $0.script = [] }
        let finished = try object(try await finish(rig, token: token))
        XCTAssertEqual(finished["audioSeconds"] as? Double, 90)
        XCTAssertEqual(finished["rawText"] as? String, "um ship it on thursday")
        XCTAssertEqual(rig.compute.with { $0.jobs.last?.samples.count }, 90 * 16_000, "all of it, once")
    }

    func testAPreviewWindowEndsWhereItIsQuiet() throws {
        let store = PhoneSyncStreamStore()
        let name = key("LONG")
        guard case .stream(let ticket) = store.open(name, mode: .dictation) else { return XCTFail("not opened") }
        var samples = [Float](repeating: 0.4, count: 20 * 16_000)
        // A pause at 13 seconds.
        for index in (13 * 16_000)..<(13 * 16_000 + 3_200) { samples[index] = 0 }
        guard case .added(_, true, true) = store.append(name, token: ticket.token, seq: 0, samples: samples) else {
            return XCTFail("not added")
        }
        let first = try XCTUnwrap(store.beginPreview(name, token: ticket.token))
        XCTAssertTrue(first.isFull)
        XCTAssertEqual(Double(first.end) / 16_000, 13.1, accuracy: 0.1)
        XCTAssertEqual(first.samples.count, first.end)
        store.endPreview(name, token: ticket.token, window: first, text: "one two")
        let rest = try XCTUnwrap(store.beginPreview(name, token: ticket.token))
        XCTAssertFalse(rest.isFull)
        XCTAssertEqual(rest.samples.count, samples.count - first.end, "from where the last one ended")
        store.endPreview(name, token: ticket.token, window: rest, text: "three")
        XCTAssertEqual(store.state(of: name)?.partialText, "one two three")

        // Read again with a little more in it: what was settled stays, the rest is replaced.
        _ = store.append(name, token: ticket.token, seq: 1, samples: [Float](repeating: 0.4, count: 16_000))
        let more = try XCTUnwrap(store.beginPreview(name, token: ticket.token))
        XCTAssertEqual(more.samples.count, rest.samples.count + 16_000)
        store.endPreview(name, token: ticket.token, window: more, text: "three four")
        XCTAssertEqual(store.state(of: name)?.partialText, "one two three four")

        // What is only sent on after Stop is not looked at.
        guard case .added(_, false, false) = store.append(
            name, token: ticket.token, seq: 2, samples: samples, isSpeech: false)
        else { return XCTFail("looked at") }
        XCTAssertNil(store.beginPreview(name, token: ticket.token))
    }

    func testAFinishSaysHowLongTheIPhoneStillWaits() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        _ = try await chunk(rig, token: token, seq: 0, isSpeech: false)
        let asked = Date()
        try await equal(try await finish(rig, token: token, ["budgetMs": 6_500]).status, 200)
        let answerBy = try XCTUnwrap(rig.compute.with { $0.jobs.last }?.answerBy)
        XCTAssertEqual(answerBy.timeIntervalSince(asked), 6.5, accuracy: 0.5)
        _ = try await chunk(rig, token: token, session: "OLD", seq: 0, isSpeech: false)
        try await equal(try await finish(rig, token: token, session: "OLD").status, 200)
        XCTAssertNil(rig.compute.with { $0.jobs.last }?.answerBy, "an iPhone from before it said so")
    }

    // MARK: The local LLM, ahead of a take and after it

    func testADictationStreamStartsTheLLMOnceWithoutWaitingForIt() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        // A cold engine that is not ready until the test says so: every piece, and the end of
        // the take, are answered all the same.
        rig.compute.with { $0.prewarmHangs = true }
        defer { rig.compute.with { $0.prewarmHangs = false } }
        try await equal(try await chunk(rig, token: token, seq: 0, isSpeech: false).status, 200)
        try await waitFor("the LLM is started with the first piece") { rig.compute.with { $0.prewarms == 1 } }
        try await equal(try await chunk(rig, token: token, seq: 1).status, 200)
        try await equal(try await chunk(rig, token: token, seq: 1).status, 200, "sent twice")
        try await equal(try await finish(rig, token: token).status, 200)
        XCTAssertEqual(rig.compute.with { $0.prewarms }, 1, "once a take, not once a piece")

        // The next take asks again: the engine may have gone back to sleep since.
        try await equal(try await chunk(rig, token: token, session: "S-2", seq: 0, isSpeech: false).status, 200)
        try await waitFor("started for the next take") { rig.compute.with { $0.prewarms == 2 } }
    }

    func testPiecesThatArriveTogetherStartTheLLMOnce() async throws {
        // In the store: every piece finds a stream that has taken nothing yet, and they are added
        // at once. One of those added is the first.
        let samples = [Float](repeating: 0.1, count: 160)
        for round in 0..<50 {
            let store = PhoneSyncStreamStore()
            let name = key("RACE-\(round)")
            let tickets: [PhoneSyncStreamStore.Ticket] = (0..<8).compactMap { _ in
                guard case .stream(let ticket) = store.open(name, mode: .dictation) else { return nil }
                return ticket
            }
            XCTAssertEqual(tickets.count, 8)
            XCTAssertTrue(tickets.allSatisfy { $0.state.lastSeq == nil })
            let lock = NSLock()
            var firsts = 0
            DispatchQueue.concurrentPerform(iterations: 8) { index in
                let appended = store.append(name, token: tickets[index].token, seq: index, samples: samples)
                if case .added(_, _, true) = appended { lock.withLock { firsts += 1 } }
            }
            XCTAssertEqual(firsts, 1, "round \(round)")
        }

        // Over the wire: the same pieces, sent together, start it once.
        let rig = makeRig()
        let token = try await pair(rig)
        try await withThrowingTaskGroup(of: Int.self) { group in
            for seq in 0..<6 {
                group.addTask { try await self.chunk(rig, token: token, seq: seq, isSpeech: false).status }
            }
            for try await status in group { XCTAssertEqual(status, 200) }
        }
        try await waitFor("started") { rig.compute.with { $0.prewarms > 0 } }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.compute.with { $0.prewarms }, 1)
    }

    func testTheLLMIsNotStartedForAStreamItWillNotPolishOrOverADictationHere() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        // Only a dictation is polished.
        for mode in ["ambient", "meeting"] {
            try await equal(try await chunk(rig, token: token, session: mode, seq: 0, mode: mode).status, 200, mode)
            _ = try await finish(rig, token: token, session: mode, mode: mode)
        }
        // "Local AI Polish" is off.
        rig.app.config.localPolish = false
        try await equal(try await chunk(rig, token: token, session: "OFF", seq: 0, isSpeech: false).status, 200)
        _ = try await cancel(rig, token: token, session: "OFF")
        rig.app.config.localPolish = true
        // This Mac is dictating when the piece arrives, or begins to while it is decoded.
        rig.compute.with { $0.dictating = true }
        try await equal(try await chunk(rig, token: token, session: "BUSY", seq: 0).status, 503)
        rig.compute.with { state in
            state.dictating = false
            state.dictationAsks = 0
            state.dictatingFromAsk = 3
        }
        try await equal(try await chunk(rig, token: token, session: "LATE", seq: 0).status, 503)
        rig.compute.with { state in
            state.dictating = false
            state.dictatingFromAsk = nil
        }
        // A take that may start it is the last thing to happen, so one start is all there was.
        try await equal(try await chunk(rig, token: token, session: "YES", seq: 0, isSpeech: false).status, 200)
        try await waitFor("started for the one that may") { rig.compute.with { $0.prewarms > 0 } }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.compute.with { $0.prewarms }, 1)
    }

    func testATakeTooShortToPolishNeverWaitsForTheLLM() async {
        final class Waits: @unchecked Sendable {
            private let lock = NSLock()
            private var asked: [TimeInterval] = []
            var all: [TimeInterval] { lock.withLock { asked } }
            func add(_ wait: TimeInterval) { lock.withLock { asked.append(wait) } }
        }
        let waits = Waits()
        func polish(_ text: String) async -> String {
            await PhoneSyncComputePipeline.polish(text, style: .standard, wait: 7) { wait in
                waits.add(wait)
                return false
            }
        }
        let long = Array(repeating: "word", count: DictationRewriter.maximumPolishWords + 1).joined(separator: " ")
        for text in ["", "It just works.", "Yes.", "one two three four", long] {
            await equal(await polish(text), text)
        }
        XCTAssertEqual(waits.all, [], "nothing here is polished, so nothing is waited for")
        // Five words are polished, so a cold engine is waited for, and the text survives one
        // that never comes up.
        await equal(await polish("one two three four five"), "one two three four five")
        XCTAssertEqual(waits.all, [7])
    }

    func testAPieceSentTwiceIsAcknowledgedAndIgnored() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.compute.with { $0.script = ["one", "one two"] }

        let first = try object(try await chunk(rig, token: token, seq: 4))
        XCTAssertEqual(first["partialText"] as? String, "")
        try await previewed(rig, "one")
        XCTAssertNil(first["duplicate"], "left out unless it is one")
        // The reply was lost and the iPhone sends the piece again: acknowledged as it was, and
        // not added twice, decoded twice or looked at twice.
        for _ in 0..<3 {
            let again = try await chunk(rig, token: token, seq: 4)
            XCTAssertEqual(again.status, 200)
            let json = try object(again)
            XCTAssertEqual(
                Set(json.keys), ["sessionId", "seq", "partialText", "acceptedBytes", "bufferedSeconds", "duplicate"])
            XCTAssertEqual(json["duplicate"] as? Bool, true)
            XCTAssertEqual(json["acceptedBytes"] as? Int, 0)
            XCTAssertEqual(json["bufferedSeconds"] as? Double, 1)
            XCTAssertEqual(json["partialText"] as? String, "one")
            XCTAssertEqual(json["seq"] as? Int, 4)
        }
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 16_000)
        XCTAssertEqual(rig.compute.with { $0.jobs.count }, 1)
        // One it can no longer read is acknowledged all the same: it already has that piece.
        let unreadable = try await chunk(rig, token: token, seq: 4, audio: Data([1, 2, 3]))
        XCTAssertEqual(try object(unreadable)["duplicate"] as? Bool, true)

        // The count only goes up. A gap is fine; an older number is a piece already taken.
        let next = try object(try await chunk(rig, token: token, seq: 9))
        XCTAssertEqual(next["bufferedSeconds"] as? Double, 2)
        XCTAssertEqual(next["partialText"] as? String, "one")
        try await previewed(rig, "one two")
        for old in [0, 3, 4, 8, 9] {
            let stale = try object(try await chunk(rig, token: token, seq: old))
            XCTAssertEqual(stale["duplicate"] as? Bool, true, "\(old)")
            XCTAssertEqual(stale["bufferedSeconds"] as? Double, 2, "\(old)")
        }
        XCTAssertEqual(rig.engine.streams.state(of: key())?.lastSeq, 9)
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 32_000)

        // The whole take is what was added once.
        _ = try await finish(rig, token: token)
        XCTAssertEqual(rig.compute.with { $0.jobs.last?.samples.count }, 32_000)

        // Ambient: the last piece sent again hears what it said, and is not recognized again.
        rig.compute.with { state in
            state.jobs = []
            state.script = ["good morning everyone", "let's begin"]
        }
        let said = try object(try await chunk(rig, token: token, session: "AMB", seq: 0, mode: "ambient"))
        XCTAssertEqual(said["text"] as? String, "good morning everyone")
        let resent = try object(try await chunk(rig, token: token, session: "AMB", seq: 0, mode: "ambient"))
        XCTAssertEqual(resent["text"] as? String, "good morning everyone")
        XCTAssertEqual(resent["durationSeconds"] as? Double, 1)
        XCTAssertEqual(resent["duplicate"] as? Bool, true)
        XCTAssertEqual(rig.compute.with { $0.jobs.count }, 1)
        _ = try await chunk(rig, token: token, session: "AMB", seq: 1, mode: "ambient")
        // An older one was answered long ago: acknowledged, with nothing to say.
        let older = try object(try await chunk(rig, token: token, session: "AMB", seq: 0, mode: "ambient"))
        XCTAssertEqual(older["duplicate"] as? Bool, true)
        XCTAssertEqual(older["text"] as? String, "")
        XCTAssertEqual(rig.compute.with { $0.jobs.count }, 2)
    }

    func testCancelDropsTheStreamAndStopsItsWork() async throws {
        let rig = makeRig()
        let token = try await pair(rig)

        // A dictation with three seconds in it.
        for seq in 0..<3 { _ = try await chunk(rig, token: token, seq: seq, isSpeech: false) }
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 48_000)
        let cancelled = try await cancel(rig, token: token)
        XCTAssertEqual(cancelled.status, 200)
        XCTAssertEqual(try object(cancelled) as NSDictionary, ["sessionId": "S-1", "cancelled": true])
        XCTAssertEqual(rig.engine.streams.count, 0)
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)
        // Nothing is left to finish, and cancelling again finds nothing.
        try await equal(try code(try await finish(rig, token: token)), "unknown_session")
        try await equal(try object(try await cancel(rig, token: token))["cancelled"] as? Bool, false)
        try await equal(try object(try await cancel(rig, token: token, session: "never-started"))["cancelled"] as? Bool, false)
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty }, "none of it was ever recognized")

        // The same name afterwards is a new stream, with nothing of the old one in it.
        let fresh = try object(try await chunk(rig, token: token, seq: 0, isSpeech: false))
        XCTAssertEqual(fresh["bufferedSeconds"] as? Double, 1)
        XCTAssertNil(fresh["duplicate"])
        _ = try await cancel(rig, token: token)

        // Cancelled while an Ambient piece is with the recognizer: the work is stopped, the
        // piece's request is told the stream is gone, and the slot comes back.
        rig.compute.with { $0.delay = 5 }
        async let recognizing = chunk(rig, token: token, session: "AMB", seq: 0, mode: "ambient")
        try await waitFor("the piece is with the recognizer") { rig.compute.with { $0.jobs.count } == 1 }
        XCTAssertEqual(rig.engine.computeJobs.current, .transcribe)
        let asked = Date()
        try await equal(try object(try await cancel(rig, token: token, session: "AMB"))["cancelled"] as? Bool, true)
        let dropped = try await recognizing
        XCTAssertLessThan(Date().timeIntervalSince(asked), 2, "stopped at once, not five seconds later")
        XCTAssertEqual(dropped.status, 409)
        XCTAssertEqual(try code(dropped), "cancelled")
        try await waitFor("the slot came back") { rig.engine.computeJobs.isIdle }
        try await waitFor("the recognizer was really stopped") { rig.compute.with { $0.cancellations } == 1 }
        XCTAssertEqual(rig.engine.streams.count, 0)

        // Cancelled while its preview runs: that is stopped, and the audio is gone.
        try await equal(try await chunk(rig, token: token, session: "DICT", seq: 0).status, 200)
        try await waitFor("the preview is running") { rig.compute.with { $0.jobs.count } == 2 }
        _ = try await cancel(rig, token: token, session: "DICT")
        XCTAssertEqual(rig.engine.streams.count, 0)
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)
        try await waitFor("the slot came back") { rig.engine.computeJobs.isIdle }

        // Cancelled while it is being finished: the take is dropped, and its place is free.
        rig.compute.with { $0.delay = 0 }
        _ = try await chunk(rig, token: token, session: "LATE", seq: 0, isSpeech: false)
        rig.compute.with { $0.delay = 5 }
        async let finishing = finish(rig, token: token, session: "LATE")
        try await waitFor("the take is with the recognizer") { rig.engine.computeJobs.current == .transcribe }
        XCTAssertEqual(rig.engine.streams.count, 1, "being finished, it still has its place")
        try await equal(try object(try await cancel(rig, token: token, session: "LATE"))["cancelled"] as? Bool, true)
        let abandoned = try await finishing
        XCTAssertEqual(abandoned.status, 409)
        XCTAssertEqual(try code(abandoned), "cancelled")
        try await waitFor("everything was let go of") { rig.engine.computeJobs.isIdle && rig.engine.streams.count == 0 }

        // A stream belongs to the iPhone that started it: another paired iPhone that knows its
        // name can neither add to it, finish it nor cancel it.
        rig.compute.with { $0.delay = 0 }
        let other = try await pair(rig, deviceId: "IPHONE-2", name: "Maya’s iPhone")
        _ = try await chunk(rig, token: token, session: "MINE", seq: 0, isSpeech: false)
        try await equal(try object(try await cancel(rig, token: other, session: "MINE"))["cancelled"] as? Bool, false)
        try await equal(try code(try await finish(rig, token: other, session: "MINE")), "unknown_session")
        XCTAssertEqual(rig.engine.streams.state(of: key("MINE"))?.bufferedSamples, 16_000, "untouched")
        let theirs = try object(try await chunk(rig, token: other, session: "MINE", seq: 0, isSpeech: false))
        XCTAssertEqual(theirs["bufferedSeconds"] as? Double, 1, "a stream of its own under the same name")
        XCTAssertEqual(rig.engine.streams.count, 2)
        XCTAssertEqual(rig.engine.streams.state(of: key("MINE", device: "IPHONE-2"))?.bufferedSamples, 16_000)
        try await equal(try await finish(rig, token: token, session: "MINE").status, 200)
        XCTAssertEqual(rig.compute.with { $0.jobs.last?.samples.count }, 16_000, "only what its own iPhone sent")
    }

    // MARK: - 6. Ambient and meeting streams

    func testAmbientAndMeetingPiecesAreRecognizedAsTheyComeAndNeverKept() async throws {
        let rig = makeRig()
        let token = try await pair(rig)

        for mode in ["ambient", "meeting"] {
            let session = "LONG-\(mode)"
            rig.compute.with { state in
                state.jobs = []
                state.script = (0..<40).map { "utterance number \($0)" }
            }
            // Forty stretches of speech, as an hour of a meeting sends them.
            for seq in 0..<40 {
                let piece = try await chunk(rig, token: token, session: session, seq: seq, mode: mode, seconds: 1.5, isSpeech: true)
                XCTAssertEqual(piece.status, 200, text(piece))
                let json = try object(piece)
                XCTAssertEqual(Set(json.keys), ["sessionId", "seq", "text", "durationSeconds", "elapsedMs"], mode)
                XCTAssertEqual(json["sessionId"] as? String, session)
                XCTAssertEqual(json["seq"] as? Int, seq)
                XCTAssertEqual(json["text"] as? String, "utterance number \(seq)")
                XCTAssertEqual(json["durationSeconds"] as? Double, 1.5)
                XCTAssertNotNil(json["elapsedMs"] as? Int)
                // Recognized and dropped: however long this goes on, no audio gathers here.
                XCTAssertEqual(rig.engine.streams.bufferedSamples, 0, "\(mode) \(seq)")
                XCTAssertEqual(rig.engine.streams.state(of: key(session))?.bufferedSamples, 0)
                XCTAssertEqual(rig.engine.streams.count, 1)
                XCTAssertTrue(rig.engine.computeJobs.isIdle)
            }
            let jobs = rig.compute.with { $0.jobs }
            XCTAssertEqual(jobs.count, 40)
            XCTAssertTrue(jobs.allSatisfy { $0.samples.count == 24_000 }, "each piece alone, never with the last")
            XCTAssertTrue(
                jobs.allSatisfy { $0.options.recognizeOnly && !$0.options.wantsPolish },
                "what was said, as it was said: no formatter and no LLM for a conversation")

            // A stretch nobody spoke in is not shown to the recognizer at all.
            let silence = try object(try await chunk(rig, token: token, session: session, seq: 40, mode: mode, isSpeech: false))
            XCTAssertEqual(silence["text"] as? String, "")
            XCTAssertEqual(silence["durationSeconds"] as? Double, 1)
            XCTAssertEqual(rig.compute.with { $0.jobs.count }, 40)

            // finish: nothing is left to recognize, and the stream is gone.
            let finished = try await finish(rig, token: token, session: session, mode: mode)
            XCTAssertEqual(finished.status, 200, text(finished))
            let done = try object(finished)
            XCTAssertEqual(done["rawText"] as? String, "")
            XCTAssertTrue(done["polishedText"] is NSNull)
            XCTAssertTrue(done["modelUsed"] is NSNull)
            XCTAssertEqual(done["audioSeconds"] as? Double, 0)
            XCTAssertEqual(rig.compute.with { $0.jobs.count }, 40)
            XCTAssertEqual(rig.engine.streams.count, 0)
        }

        // A piece is at most thirty seconds, and is measured before it is recognized.
        XCTAssertEqual(PhoneSyncProtocol.maxStreamChunkSeconds, 30)
        rig.compute.with { $0.jobs = [] }
        let long = try await chunk(rig, token: token, session: "LONG", seq: 0, mode: "ambient", seconds: 30.5)
        XCTAssertEqual(long.status, 400)
        XCTAssertEqual(try code(long), "audio_too_long")
        let exact = try await chunk(rig, token: token, session: "LONG", seq: 0, mode: "ambient", seconds: 30)
        XCTAssertEqual(exact.status, 200, text(exact))
        XCTAssertEqual(rig.compute.with { $0.jobs.map(\.samples.count) }, [480_000])
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)

        // The recognizer failing is this Mac's problem, said without a word of what it was given.
        struct Secret: LocalizedError {
            var errorDescription: String? { "the beta ships Thursday" }
        }
        rig.compute.with { $0.error = Secret() }
        let failed = try await chunk(rig, token: token, session: "LONG", seq: 1, mode: "ambient")
        XCTAssertEqual(failed.status, 500)
        XCTAssertEqual(try code(failed), "failed")
        XCTAssertFalse(text(failed).contains("Thursday"))
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        // The piece was not counted, so the iPhone may send it again.
        rig.compute.with { $0.error = nil }
        try await equal(try await chunk(rig, token: token, session: "LONG", seq: 1, mode: "ambient").status, 200)
    }

    // MARK: - 7. The switch, the limits, and time

    func testStreamsNeedComputeOffloadSwitchedOn() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        _ = try await chunk(rig, token: token, session: "A", seq: 0, isSpeech: false)
        _ = try await chunk(rig, token: token, session: "B", seq: 0, mode: "meeting", isSpeech: false)
        XCTAssertEqual(rig.engine.streams.count, 2)

        // "Allow iPhone compute offload" is switched off.
        rig.app.config.phoneSyncComputeEnabled = false
        let piece = try await chunk(rig, token: token, session: "A", seq: 1)
        XCTAssertEqual(piece.status, 503)
        XCTAssertEqual(
            try object(piece) as? [String: String],
            ["error": "Compute offload is disabled on this Mac", "code": "disabled"])
        // And what this Mac was holding for iPhones went with it.
        XCTAssertEqual(rig.engine.streams.count, 0)
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)
        let end = try await finish(rig, token: token, session: "A")
        XCTAssertEqual(end.status, 503)
        XCTAssertEqual(try code(end), "disabled")
        for mode in ["dictation", "ambient", "meeting"] {
            let refused = try await chunk(rig, token: token, session: "NEW-\(mode)", seq: 0, mode: mode)
            XCTAssertEqual(refused.status, 503, mode)
            XCTAssertEqual(try code(refused), "disabled", mode)
        }
        XCTAssertEqual(rig.engine.streams.count, 0)
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty })
        // Letting go of audio is never refused.
        try await equal(try await cancel(rig, token: token, session: "A").status, 200)
        // Switched off says so before it says anything about the request.
        let malformed = await rig.engine.respond(
            to: try request("POST", PhoneSyncComputeRoute.streamChunk, token: token, json: ["nope": 1]),
            connection: connection)
        XCTAssertEqual(try code(malformed), "disabled")

        // Switched off while a stream is being finished: the next request drops that too.
        rig.app.config.phoneSyncComputeEnabled = true
        _ = try await chunk(rig, token: token, session: "C", seq: 0, isSpeech: false)
        rig.compute.with { $0.delay = 5 }
        async let finishing = finish(rig, token: token, session: "C")
        try await waitFor("the take is with the recognizer") { rig.engine.computeJobs.current == .transcribe }
        rig.app.config.phoneSyncComputeEnabled = false
        try await equal(try code(try await chunk(rig, token: token, session: "D", seq: 0)), "disabled")
        let stopped = try await finishing
        XCTAssertEqual(stopped.status, 409)
        try await waitFor("everything was let go of") { rig.engine.computeJobs.isIdle && rig.engine.streams.count == 0 }
        rig.compute.with { $0.delay = 0 }
        rig.app.config.phoneSyncComputeEnabled = true

        // The speech model is not loaded: said at the first piece, so the iPhone goes elsewhere
        // before it has sent a whole take here.
        rig.compute.with { $0.ready = false }
        for mode in ["dictation", "ambient"] {
            let loading = try await chunk(rig, token: token, session: "E-\(mode)", seq: 0, mode: mode)
            XCTAssertEqual(loading.status, 503, mode)
            XCTAssertEqual(try code(loading), "unavailable", mode)
        }
        XCTAssertEqual(rig.engine.streams.count, 0)
    }

    func testOnlyTwoStreamsAreHeldAndIdleOnesAreDropped() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let other = try await pair(rig, deviceId: "IPHONE-2", name: "Maya’s iPhone")
        XCTAssertEqual(PhoneSyncProtocol.maxStreamSessions, 2)
        XCTAssertEqual(PhoneSyncProtocol.streamIdleTimeout, 45)
        XCTAssertEqual(PhoneSyncProtocol.maxStreamDictationSeconds, 600)
        XCTAssertEqual(PhoneSyncProtocol.maxStreamDictationSeconds, PhoneSyncProtocol.maxComputeAudioSeconds)
        XCTAssertEqual(PhoneSyncProtocol.maxStreamChunkBodyBytes, 2 * 1024 * 1024)
        XCTAssertLessThanOrEqual(
            PhoneSyncProtocol.maxStreamChunkBodyBytes, PhoneSyncProtocol.maxBodyBytes,
            "a piece is never a large upload, so it never needs the one place those have")

        // Two streams, from whichever iPhones. A third is turned away, and costs this Mac nothing.
        try await equal(try await chunk(rig, token: token, session: "A", seq: 0, isSpeech: false).status, 200)
        try await equal(try await chunk(rig, token: other, session: "B", seq: 0, mode: "meeting", isSpeech: false).status, 200)
        for (who, name, mode) in [(token, "C", "dictation"), (other, "C", "ambient"), (token, "D", "meeting")] {
            let third = try await chunk(rig, token: who, session: name, seq: 0, mode: mode)
            XCTAssertEqual(third.status, 503, "\(name) \(mode)")
            XCTAssertEqual(
                try object(third) as? [String: String],
                ["error": "This Mac is already taking 2 streams", "code": "busy"])
        }
        XCTAssertEqual(rig.engine.streams.count, 2)
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty }, "a third stream is not even recognized")
        // The two that are held carry on.
        try await equal(try await chunk(rig, token: token, session: "A", seq: 1, isSpeech: false).status, 200)
        // One ends, and there is room again.
        _ = try await cancel(rig, token: other, session: "B")
        try await equal(try await chunk(rig, token: token, session: "C", seq: 0, isSpeech: false).status, 200)
        XCTAssertEqual(rig.engine.streams.count, 2)

        // A stream being finished keeps its place until its audio is let go of.
        rig.compute.with { $0.delay = 5 }
        async let finishing = finish(rig, token: token, session: "C")
        try await waitFor("the take is with the recognizer") { rig.engine.computeJobs.current == .transcribe }
        XCTAssertEqual(rig.engine.streams.count, 2)
        try await equal(try code(try await chunk(rig, token: other, session: "E", seq: 0, isSpeech: false)), "busy")
        rig.engine.interactiveDictationBegan()
        let preempted = try await finishing
        XCTAssertEqual(preempted.status, 503)
        try await waitFor("its place came back") { rig.engine.streams.count == 1 }
        rig.compute.with { $0.delay = 0 }

        // A dictation holds ten minutes and no more. What does not fit is refused whole; what is
        // there stays, to be finished.
        _ = try await cancel(rig, token: token, session: "A")
        let halfMinute = pcm(seconds: 29.9)
        for seq in 0..<20 {
            try await equal(
                try await chunk(rig, token: token, session: "TEN", seq: seq, audio: halfMinute, isSpeech: false).status, 200)
        }
        let over = try await chunk(rig, token: token, session: "TEN", seq: 20, seconds: 2.5, isSpeech: false)
        XCTAssertEqual(over.status, 400)
        XCTAssertEqual(
            try object(over) as? [String: String],
            ["error": "A dictation stream holds at most 600 seconds", "code": "audio_too_long"])
        XCTAssertEqual(rig.engine.streams.state(of: key("TEN"))?.bufferedSamples, 598 * 16_000)
        XCTAssertEqual(rig.engine.streams.state(of: key("TEN"))?.lastSeq, 19, "the refused piece was not counted")
        let fits = try object(try await chunk(rig, token: token, session: "TEN", seq: 20, seconds: 2, isSpeech: false))
        XCTAssertEqual(fits["bufferedSeconds"] as? Double, 600)
        try await equal(try code(try await chunk(rig, token: token, session: "TEN", seq: 21, seconds: 0.5, isSpeech: false)), "audio_too_long")
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 600 * 16_000)
        // So one stream is never more than 38.4 MB here, and there are never more than two.
        XCTAssertLessThanOrEqual(
            Int(PhoneSyncProtocol.maxStreamDictationSeconds) * 16_000 * MemoryLayout<Float>.size, 38_400_000)
        _ = try await cancel(rig, token: token, session: "TEN")
        XCTAssertEqual(rig.engine.streams.count, 0)

        // Time. Two streams, and their iPhones walk away.
        _ = try await chunk(rig, token: token, session: "IDLE-1", seq: 0, isSpeech: false)
        rig.clock.advance(20)
        _ = try await chunk(rig, token: other, session: "IDLE-2", seq: 0, isSpeech: false)
        rig.clock.advance(24.9)
        XCTAssertEqual(rig.engine.streams.evictExpired(), 0, "44.9 seconds is not 45")
        XCTAssertEqual(rig.engine.streams.count, 2)
        rig.clock.advance(0.2)
        XCTAssertEqual(rig.engine.streams.evictExpired(), 1, "the first has been idle 45 seconds")
        XCTAssertEqual(rig.engine.streams.count, 1)
        XCTAssertNil(rig.engine.streams.state(of: key("IDLE-1")))
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 16_000, "its audio went with it")
        try await equal(try code(try await finish(rig, token: token, session: "IDLE-1")), "unknown_session")

        // A piece is what keeps a stream: each one starts the 45 seconds again.
        try await equal(try await chunk(rig, token: other, session: "IDLE-2", seq: 1, isSpeech: false).status, 200)
        for seq in 2...5 {
            rig.clock.advance(40)
            try await equal(try await chunk(rig, token: other, session: "IDLE-2", seq: seq, isSpeech: false).status, 200)
        }
        XCTAssertEqual(
            rig.engine.streams.state(of: key("IDLE-2", device: "IPHONE-2"))?.bufferedSamples, 6 * 16_000,
            "nearly three minutes old, and never 45 seconds idle")

        // An idle stream never keeps a new one out: it is dropped the moment its place is wanted.
        _ = try await chunk(rig, token: token, session: "IDLE-3", seq: 0, isSpeech: false)
        XCTAssertEqual(rig.engine.streams.count, 2)
        rig.clock.advance(46)
        let newcomer = try await chunk(rig, token: token, session: "NEW", seq: 0, isSpeech: false)
        XCTAssertEqual(newcomer.status, 200)
        XCTAssertEqual(rig.engine.streams.count, 1, "both idle ones went; only the new one is held")
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 16_000)
        // Finishing a stream that was dropped finds nothing: its audio is not coming back.
        try await equal(try code(try await finish(rig, token: other, session: "IDLE-2")), "unknown_session")
    }

    func testAnIdleStreamIsDroppedWithoutAnyoneAsking() async throws {
        // No request, no poll: one look, scheduled when the stream began.
        let store = PhoneSyncStreamStore(idleTimeout: 0.2)
        let name = key("ABANDONED")
        guard case .stream(let ticket) = store.open(name, mode: .dictation) else { return XCTFail("not opened") }
        guard case .added = store.append(name, token: ticket.token, seq: 0, samples: [Float](repeating: 0.25, count: 16_000))
        else { return XCTFail("not added") }
        store.close(name, token: ticket.token)
        XCTAssertEqual(store.count, 1)
        XCTAssertEqual(store.bufferedSamples, 16_000)
        try await waitFor("the stream was dropped by itself", seconds: 5) { store.count == 0 }
        XCTAssertEqual(store.bufferedSamples, 0)
        XCTAssertNil(store.state(of: name))
    }

    func testTheStreamStoreKeepsAudioInOnePlace() throws {
        let clock = Clock(t0)
        let store = PhoneSyncStreamStore(now: { clock.now }, maxSessions: 2, idleTimeout: 45, maxSeconds: 2)
        let a = key("A")
        let second = [Float](repeating: 0.5, count: 16_000)

        // A stream exists from the first piece it took. One whose first piece was refused is not kept.
        guard case .stream(let refused) = store.open(a, mode: .dictation) else { return XCTFail("not opened") }
        XCTAssertEqual(store.count, 1)
        store.close(a, token: refused.token)
        XCTAssertEqual(store.count, 0, "nothing accepted, nothing held")

        guard case .stream(let ticket) = store.open(a, mode: .dictation) else { return XCTFail("not opened") }
        XCTAssertNotEqual(ticket.token, refused.token, "a new stream under the old name")
        XCTAssertEqual(store.append(a, token: refused.token, seq: 0, samples: second), .gone, "the old one is gone")
        guard case .added(let state, let due, true) = store.append(a, token: ticket.token, seq: 0, samples: second) else {
            return XCTFail("not added")
        }
        XCTAssertEqual(state.bufferedSamples, 16_000)
        XCTAssertTrue(due, "a second of new audio is worth a look")
        XCTAssertEqual(store.append(a, token: ticket.token, seq: 0, samples: second), .duplicate(state))
        guard case .added(_, let dueAgain, false) = store.append(a, token: ticket.token, seq: 1, samples: second) else {
            return XCTFail("not added")
        }
        XCTAssertTrue(dueAgain)
        XCTAssertEqual(store.append(a, token: ticket.token, seq: 2, samples: [0.1]), .tooLong, "two seconds is all it holds")
        XCTAssertEqual(store.bufferedSamples, 32_000)

        // A preview reads a copy of its own, one at a time, and one that came to nothing changes
        // nothing.
        XCTAssertNil(store.beginPreview(a, token: refused.token))
        let window = try XCTUnwrap(store.beginPreview(a, token: ticket.token))
        XCTAssertEqual(window.samples.count, 32_000)
        XCTAssertFalse(window.isFull)
        XCTAssertNil(store.beginPreview(a, token: ticket.token), "one is under way")
        XCTAssertTrue(store.endPreview(a, token: ticket.token, window: window, text: nil))
        XCTAssertEqual(store.state(of: a)?.partialText, "")
        let again = try XCTUnwrap(store.beginPreview(a, token: ticket.token), "still unread")
        XCTAssertFalse(store.endPreview(a, token: refused.token, window: again, text: "stray"))
        XCTAssertTrue(store.endPreview(a, token: ticket.token, window: again, text: "newer"))
        XCTAssertEqual(store.state(of: a)?.partialText, "newer")
        XCTAssertNil(store.beginPreview(a, token: ticket.token), "nothing new was said")

        // Another kind of stream under the same name is not the same stream.
        guard case .wrongMode = store.open(a, mode: .ambient) else { return XCTFail("mode not checked") }
        guard case .wrongMode = store.take(a, mode: .meeting) else { return XCTFail("mode not checked") }
        XCTAssertEqual(store.bufferedSamples, 32_000, "and asking changed nothing")

        // A request working on a stream keeps it from being dropped as idle.
        clock.advance(100)
        XCTAssertEqual(store.evictExpired(), 0, "its request is still at work")
        store.close(a, token: ticket.token)
        XCTAssertEqual(store.evictExpired(), 0, "and it was touched when that request ended")
        clock.advance(44)
        guard case .stream(let working) = store.open(a, mode: .dictation) else { return XCTFail("not reopened") }
        XCTAssertEqual(working.token, ticket.token, "touched in time, so it is the same stream")
        XCTAssertEqual(working.state.lastSeq, 1)
        store.close(a, token: working.token)

        // take: the audio moves out whole, and the stream keeps its place until it is done.
        let job = UUID()
        XCTAssertTrue(store.beginWork(a, token: ticket.token, job: job))
        guard case .stream(let samples, let running) = store.take(a, mode: .dictation) else { return XCTFail("not taken") }
        XCTAssertEqual(samples.count, 32_000)
        XCTAssertEqual(running, job, "the work it had under way, for the caller to stop")
        XCTAssertEqual(store.bufferedSamples, 0)
        XCTAssertEqual(store.count, 1)
        XCTAssertNil(store.state(of: a))
        XCTAssertEqual(store.append(a, token: ticket.token, seq: 5, samples: second), .gone, "a late piece finds no stream")
        guard case .missing = store.take(a, mode: .dictation) else { return XCTFail("taken twice") }
        guard case .full = store.open(a, mode: .dictation) else { return XCTFail("reopened while being finished") }
        let finisher = UUID()
        XCTAssertTrue(store.setFinishJob(a, job: finisher))
        let found = store.cancel(a)
        XCTAssertTrue(found.found)
        XCTAssertEqual(found.job, finisher)
        XCTAssertTrue(store.finishWasCancelled(a))
        XCTAssertFalse(store.setFinishJob(a, job: UUID()), "cancelled, so no job is to start for it")
        store.finished(a)
        XCTAssertEqual(store.count, 0)
        XCTAssertFalse(store.finishWasCancelled(a))

        // purge drops everything and hands back the work to stop.
        let b = key("B")
        guard case .stream(let first) = store.open(a, mode: .ambient), case .stream(let other) = store.open(b, mode: .dictation)
        else { return XCTFail("not opened") }
        XCTAssertEqual(store.record(a, token: first.token, seq: 0, reply: .init(text: "hello", seconds: 1)), .kept)
        _ = store.append(b, token: other.token, seq: 0, samples: second)
        let ambientJob = UUID()
        XCTAssertTrue(store.beginWork(a, token: first.token, job: ambientJob))
        XCTAssertEqual(store.purge(), [ambientJob])
        XCTAssertEqual(store.count, 0)
        XCTAssertEqual(store.bufferedSamples, 0)
        XCTAssertEqual(store.record(a, token: first.token, seq: 1, reply: .init(text: "late", seconds: 1)), .gone)
        XCTAssertFalse(store.beginWork(b, token: other.token, job: UUID()))

        // The audio of a stream being finished is in one holder, taken once.
        let audio = PhoneSyncStreamAudio(second)
        XCTAssertEqual(audio.count, 16_000)
        XCTAssertEqual(audio.take()?.count, 16_000)
        XCTAssertNil(audio.take(), "taken, so nothing else has it")
        let unused = PhoneSyncStreamAudio(second)
        unused.discard()
        XCTAssertNil(unused.take(), "never taken, so it was let go of")
    }

    // MARK: - 8. A dictation on this Mac comes first

    func testADictationOnThisMacAlwaysComesFirst() async throws {
        let rig = makeRig()
        let token = try await pair(rig)

        // A dictation stream this Mac took three pieces of while it had nothing else to do.
        for seq in 0..<3 {
            let piece = try await chunk(rig, token: token, session: "DICT", seq: seq, isSpeech: false)
            XCTAssertEqual(piece.status, 200)
            XCTAssertEqual(try object(piece)["bufferedSeconds"] as? Double, Double(seq + 1))
        }
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty })

        // This Mac is dictating. No piece is taken, of any kind: `busy`, nothing added to the
        // stream that is there, and no stream started for one that is not.
        rig.compute.with { $0.dictating = true }
        for mode in ["dictation", "ambient", "meeting"] {
            let piece = try await chunk(rig, token: token, session: "LIVE", seq: 0, mode: mode)
            XCTAssertEqual(piece.status, 503, mode)
            XCTAssertEqual(try object(piece) as? [String: String], ["error": "Mac is busy dictating", "code": "busy"], mode)
        }
        let turnedAway = try await chunk(rig, token: token, session: "DICT", seq: 3, isSpeech: true)
        XCTAssertEqual(turnedAway.status, 503)
        XCTAssertEqual(try code(turnedAway), "busy")
        XCTAssertEqual(rig.engine.streams.count, 1, "only the dictation: a refused piece starts no stream")
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 48_000, "and adds nothing to one")
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty }, "the recognizer was never asked")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)

        // finish while this Mac still dictates: `busy`, and the take is dropped, not kept waiting.
        let declined = try await finish(rig, token: token, session: "DICT")
        XCTAssertEqual(declined.status, 503)
        XCTAssertEqual(try code(declined), "busy")
        XCTAssertEqual(rig.engine.streams.count, 0)
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty })

        // The dictation ends, and the refused piece goes through under the number it had.
        rig.compute.with { $0.dictating = false }
        let retried = try object(try await chunk(rig, token: token, session: "LIVE", seq: 0, mode: "meeting"))
        XCTAssertEqual(retried["text"] as? String, "um ship it on thursday")
        XCTAssertNil(retried["duplicate"])
        _ = try await cancel(rig, token: token, session: "LIVE")

        // A dictation starts on this Mac while an Ambient piece is with the recognizer: the
        // piece is stopped and answered at once.
        rig.compute.with { state in
            state.jobs = []
            state.delay = 5
        }
        async let recognizing = chunk(rig, token: token, session: "LIVE", seq: 0, mode: "ambient")
        try await waitFor("the piece is with the recognizer") { rig.compute.with { $0.jobs.count } == 1 }
        var began = Date()
        rig.engine.interactiveDictationBegan()
        let interrupted = try await recognizing
        XCTAssertLessThan(Date().timeIntervalSince(began), 2, "at once, not five seconds later")
        XCTAssertEqual(interrupted.status, 503)
        XCTAssertEqual(try code(interrupted), "busy")
        try await waitFor("the slot came back") { rig.engine.computeJobs.isIdle }
        XCTAssertEqual(rig.engine.streams.count, 0, "its first piece was refused, so there is no stream")

        // While a preview is running: the piece was answered before it, and the preview is stopped.
        let added = try await chunk(rig, token: token, session: "DICT", seq: 0)
        try await waitFor("the preview is running") { rig.compute.with { $0.jobs.count } == 2 }
        XCTAssertEqual(rig.engine.computeJobs.current, .preview)
        rig.engine.interactiveDictationBegan()
        XCTAssertEqual(added.status, 200)
        XCTAssertEqual(try object(added)["partialText"] as? String, "")
        XCTAssertEqual(try object(added)["bufferedSeconds"] as? Double, 1)
        try await waitFor("the slot came back") { rig.engine.computeJobs.isIdle }

        // While the take is being finished: `busy`, and nothing of it is left here.
        async let finishing = finish(rig, token: token, session: "DICT")
        try await waitFor("the take is with the recognizer") { rig.compute.with { $0.jobs.count } == 3 }
        began = Date()
        rig.engine.interactiveDictationBegan()
        let cut = try await finishing
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
        XCTAssertEqual(cut.status, 503)
        XCTAssertEqual(try code(cut), "busy")
        try await waitFor("everything was let go of") { rig.engine.computeJobs.isIdle && rig.engine.streams.count == 0 }
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 3, "all three were really stopped")

        // A recognizer that cannot be cut short does not hold up the answer, and the slot is
        // not handed on until it has really let go.
        rig.compute.with { state in
            state.delay = 0
            state.stubborn = 0.6
        }
        async let stuck = chunk(rig, token: token, session: "LIVE", seq: 0, mode: "ambient")
        try await waitFor("the piece is with the recognizer") { rig.compute.with { $0.jobs.count } == 4 }
        began = Date()
        rig.engine.interactiveDictationBegan()
        let unstuck = try await stuck
        XCTAssertEqual(unstuck.status, 503)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.4, "answered before the recognizer was done")
        XCTAssertTrue(rig.engine.computeJobs.isBusy, "and the slot is still its own")
        let waiting = try await chunk(rig, token: token, session: "LIVE", seq: 0, mode: "ambient")
        XCTAssertEqual(waiting.status, 503, "nothing runs beside it")
        try await waitFor("the recognizer let go") { rig.engine.computeJobs.isIdle }

        // Afterwards everything works as before.
        rig.compute.with { $0.stubborn = 0 }
        try await equal(try await chunk(rig, token: token, session: "LIVE", seq: 0, mode: "ambient").status, 200)
        try await equal(try await chunk(rig, token: token, session: "DICT", seq: 0).status, 200)
        try await equal(try await finish(rig, token: token, session: "DICT").status, 200)
        XCTAssertTrue(rig.engine.computeJobs.isIdle)

        // A preview never waits for the slot: taken by someone else, the piece is answered without one.
        let holder = try XCTUnwrap(rig.engine.computeJobs.begin(.polish))
        let asked = Date()
        let unseen = try object(try await chunk(rig, token: token, session: "DICT-2", seq: 0))
        XCTAssertLessThan(Date().timeIntervalSince(asked), 0.5)
        XCTAssertEqual(unseen["partialText"] as? String, "")
        XCTAssertEqual(unseen["bufferedSeconds"] as? Double, 1)
        rig.engine.computeJobs.end(holder)

        // One job of the slot can be stopped alone.
        let jobs = PhoneSyncComputeJobs()
        let id = try XCTUnwrap(jobs.begin(.transcribe))
        var stops = 0
        jobs.attach(id) { stops += 1 }
        XCTAssertFalse(jobs.cancel(UUID()), "not the job in the slot")
        XCTAssertEqual(stops, 0)
        XCTAssertTrue(jobs.cancel(id))
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(jobs.cancel(id), "told once")
        XCTAssertTrue(jobs.isStopped(id))
        XCTAssertTrue(jobs.isBusy, "the slot stays taken until the job lets go")
        XCTAssertTrue(jobs.end(id))
        XCTAssertTrue(jobs.isIdle)
    }

    // MARK: - 9. What is refused before anything is kept

    func testStreamRequestsAreCheckedBeforeAnythingIsKept() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let path = PhoneSyncComputeRoute.streamChunk

        func send(_ changes: [String: Any?]) async throws -> PhoneSyncHTTPResponse {
            var body = chunkBody(seq: 0)
            for (name, value) in changes {
                if let value { body[name] = value } else { body.removeValue(forKey: name) }
            }
            return await rig.engine.respond(to: try request("POST", path, token: token, json: body), connection: connection)
        }

        // The stream's name: a UUID, or letters, digits, - and _, at most 64 of them.
        XCTAssertEqual(PhoneSyncStream.sessionID("3F2504E0-4F89-11D3-9A0C-0305E82C3301"), "3F2504E0-4F89-11D3-9A0C-0305E82C3301")
        XCTAssertEqual(PhoneSyncStream.sessionID(String(repeating: "a", count: 64))?.count, 64)
        let names = [
            "", " ", String(repeating: "a", count: 65), "has space", "../../etc/passwd", "a/b", "a.b", "naïve", "😀",
            "a\nb", "a\u{0}b", "a;b", "a%20b", "ａｂｃ",
        ]
        for name in names {
            XCTAssertNil(PhoneSyncStream.sessionID(name), name)
            let refused = try await send(["sessionId": name])
            XCTAssertEqual(refused.status, 400, name)
            XCTAssertEqual(try code(refused), "invalid_session", name)
            try await equal(try code(try await finish(rig, token: token, session: name)), "invalid_session", name)
            try await equal(try code(try await cancel(rig, token: token, session: name)), "invalid_session", name)
        }

        let refusals: [(what: String, changes: [String: Any?], code: String)] = [
            ("a negative seq", ["seq": -1], "invalid_request"),
            ("a seq that is not a number", ["seq": "0"], "invalid_request"),
            ("no seq", ["seq": nil], "invalid_request"),
            ("no sessionId", ["sessionId": nil], "invalid_request"),
            ("no mode", ["mode": nil], "invalid_request"),
            ("a mode this Mac has not heard of", ["mode": "karaoke"], "unsupported_mode"),
            ("no format", ["format": nil], "invalid_request"),
            ("a format this Mac cannot read", ["format": "flac"], "unsupported_format"),
            ("pcm16 without a rate", ["sampleRate": nil], "invalid_request"),
            ("a rate of one", ["sampleRate": 1], "invalid_request"),
            ("a rate below any recording's", ["sampleRate": 7_999], "invalid_request"),
            ("a rate above any recording's", ["sampleRate": 192_001], "invalid_request"),
            ("a rate of nothing", ["sampleRate": 0], "invalid_request"),
            ("a rate that is not whole", ["sampleRate": 16_000.5], "invalid_request"),
            ("no audio", ["audioBase64": ""], "invalid_audio"),
            ("audio that is not base64", ["audioBase64": "!!!!"], "invalid_audio"),
            ("half a sample", ["audioBase64": Data([1, 2, 3]).base64EncodedString()], "invalid_audio"),
            ("a WAV that is not one", ["format": "wav", "audioBase64": Data("RIFFnope".utf8).base64EncodedString()], "invalid_audio"),
            ("an M4A that is not one", ["format": "m4a", "audioBase64": Data(repeating: 7, count: 4_000).base64EncodedString()], "invalid_audio"),
            // A header can say anything. One hertz would ask for a gigabyte to hold a block of it.
            ("a WAV that says 1 Hz", ["format": "wav", "audioBase64": wav(seconds: 0.5, sampleRate: 16_000, claimedRate: 1).base64EncodedString()], "invalid_audio"),
            ("a WAV that says 4 Hz", ["format": "wav", "audioBase64": wav(seconds: 0.5, sampleRate: 16_000, claimedRate: 4).base64EncodedString()], "invalid_audio"),
            ("a WAV longer than a piece may be", ["format": "wav", "audioBase64": wav(seconds: 31, sampleRate: 8_000).base64EncodedString()], "audio_too_long"),
            ("pcm16 longer than a piece may be", ["sampleRate": 8_000, "audioBase64": pcm(seconds: 31, sampleRate: 8_000).base64EncodedString()], "audio_too_long"),
        ]
        for refusal in refusals {
            let refused = try await send(refusal.changes)
            XCTAssertEqual(refused.status, 400, "\(refusal.what): \(text(refused))")
            XCTAssertEqual(try code(refused), refusal.code, refusal.what)
            // Refused, so nothing was started, nothing kept, and nothing left on disk.
            XCTAssertEqual(rig.engine.streams.count, 0, refusal.what)
            XCTAssertEqual(rig.engine.streams.bufferedSamples, 0, refusal.what)
        }
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty })
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: rig.computeTmp.path)) ?? [], [])
        for raw in ["{nope", "[]", "", "null"] {
            for route in [path, PhoneSyncComputeRoute.streamFinish, PhoneSyncComputeRoute.streamCancel] {
                let refused = await rig.engine.respond(
                    to: PhoneSyncHTTPRequest(
                        method: "POST", path: route, headers: ["authorization": "Bearer \(token)"], body: Data(raw.utf8)),
                    connection: connection)
                XCTAssertEqual(refused.status, 400, "\(route) \(raw)")
                XCTAssertEqual(try code(refused), "invalid_request", "\(route) \(raw)")
            }
        }
        try await equal(try code(try await finish(rig, token: token, mode: "karaoke")), "unsupported_mode")

        // A stream is of one kind. A piece or an end of another kind is refused and changes nothing.
        try await equal(try await send(["isSpeech": false]).status, 200)
        for mode in ["ambient", "meeting"] {
            let mixed = try await send(["seq": 1, "mode": mode])
            XCTAssertEqual(mixed.status, 409, mode)
            XCTAssertEqual(try code(mixed), "mode_mismatch", mode)
            let ended = try await finish(rig, token: token, mode: mode)
            XCTAssertEqual(ended.status, 409, mode)
            XCTAssertEqual(try code(ended), "mode_mismatch", mode)
        }
        XCTAssertEqual(rig.engine.streams.state(of: key())?.bufferedSamples, 16_000)
        XCTAssertEqual(rig.engine.streams.state(of: key())?.lastSeq, 0)
        // A piece that cannot be read does not end the stream it was for.
        try await equal(try code(try await send(["seq": 1, "audioBase64": "!!!!"])), "invalid_audio")
        XCTAssertEqual(rig.engine.streams.count, 1)
        _ = try await cancel(rig, token: token)

        // Every format a piece may come in, at the rates iPhones record at, becomes 16 kHz mono.
        let pieces: [(what: String, format: String, rate: Int?, audio: Data, samples: Int)] = [
            ("pcm16 at 16 kHz", "pcm16", 16_000, pcm(seconds: 1), 16_000),
            ("pcm16k, as a whole take names it", "pcm16k", 16_000, pcm(seconds: 1), 16_000),
            ("pcm16 at 48 kHz", "pcm16", 48_000, pcm(seconds: 1, sampleRate: 48_000), 16_000),
            ("pcm16 at 44.1 kHz", "pcm16", 44_100, pcm(seconds: 2, sampleRate: 44_100), 32_000),
            ("pcm16 at 8 kHz", "pcm16", 8_000, pcm(seconds: 1, sampleRate: 8_000), 16_000),
            ("a WAV at 48 kHz", "wav", nil, wav(seconds: 1, sampleRate: 48_000), 16_000),
            ("a WAV at 16 kHz", "WAV", 16_000, wav(seconds: 1.5, sampleRate: 16_000), 24_000),
            ("AAC", "m4a", 44_100, try m4a(seconds: 2), 32_000),
        ]
        rig.compute.with { $0.jobs = [] }
        for (index, piece) in pieces.enumerated() {
            let taken = try await chunk(
                rig, token: token, session: "FORMATS", seq: index, mode: "meeting", audio: piece.audio, format: piece.format,
                sampleRate: piece.rate)
            XCTAssertEqual(taken.status, 200, "\(piece.what): \(text(taken))")
            let heard = try XCTUnwrap(rig.compute.with { $0.jobs.last }, piece.what)
            XCTAssertEqual(Double(heard.samples.count), Double(piece.samples), accuracy: Double(piece.samples) * 0.06, piece.what)
            XCTAssertGreaterThan(heard.samples.map(abs).max() ?? 0, 0.2, "\(piece.what): a tone, not silence")
            XCTAssertLessThanOrEqual(heard.samples.map(abs).max() ?? 9, 1.0, piece.what)
        }
        XCTAssertEqual(rig.compute.with { $0.jobs.count }, pieces.count)
        XCTAssertEqual(
            (try? FileManager.default.contentsOfDirectory(atPath: rig.computeTmp.path)) ?? [], [],
            "a compressed piece is on disk only for the moment it takes to open it")
    }

    func testAStreamPieceIsBoundedBeforeItIsDecoded() throws {
        // Raw samples at another rate: the same sound, at 16 kHz, and no longer than it was.
        let fortyEight = try PhoneSyncAudioDecoder.pcm16(pcm(seconds: 1, sampleRate: 48_000), sampleRate: 48_000, maxSeconds: 30)
        XCTAssertEqual(Double(fortyEight.count), 16_000, accuracy: 200)
        let crossings = zip(fortyEight, fortyEight.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        XCTAssertEqual(Double(crossings), 880, accuracy: 30, "still a 440 Hz tone")
        let same = try PhoneSyncAudioDecoder.pcm16(pcm(seconds: 0.25), sampleRate: 16_000, maxSeconds: 30)
        XCTAssertEqual(same.count, 4_000, "16 kHz is not converted at all")
        let up = try PhoneSyncAudioDecoder.resample([Float](repeating: 0.5, count: 8_000), from: 8_000)
        XCTAssertEqual(Double(up.count), 16_000, accuracy: 200)

        // What is refused, and before anything is sized by a number the request chose.
        let refused: [(what: String, data: Data, rate: Double, failure: PhoneSyncAudioDecoder.Failure)] = [
            ("half a sample", Data([1, 2, 3]), 16_000, .invalid),
            ("one hertz", pcm(seconds: 0.1), 1, .invalid),
            ("a rate below any recording's", pcm(seconds: 0.1), 7_999, .invalid),
            ("a rate above any recording's", pcm(seconds: 0.1), 192_001, .invalid),
            ("a rate that is not a number", pcm(seconds: 0.1), .nan, .invalid),
            ("an endless rate", pcm(seconds: 0.1), .infinity, .invalid),
            ("nothing", Data(), 16_000, .tooShort),
            ("more than a piece may be", pcm(seconds: 30.1), 16_000, .tooLong),
            ("more than a piece may be, at a low rate", pcm(seconds: 31, sampleRate: 8_000), 8_000, .tooLong),
        ]
        for attempt in refused {
            XCTAssertThrowsError(
                try PhoneSyncAudioDecoder.pcm16(attempt.data, sampleRate: attempt.rate, maxSeconds: 30), attempt.what
            ) { error in
                XCTAssertEqual(error as? PhoneSyncAudioDecoder.Failure, attempt.failure, attempt.what)
            }
        }
        XCTAssertThrowsError(try PhoneSyncAudioDecoder.resample([0.1, 0.2], from: 1))
        // The limit is the caller's: a piece that fits in a stream's last second, and one that does not.
        XCTAssertNoThrow(try PhoneSyncAudioDecoder.pcm16(pcm(seconds: 1), sampleRate: 16_000, maxSeconds: 1))
        XCTAssertThrowsError(try PhoneSyncAudioDecoder.pcm16(pcm(seconds: 1.1), sampleRate: 16_000, maxSeconds: 1))

        // A file is held to the same limit from its header, and again while it is read.
        let directory = tmp.appendingPathComponent("decode", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertThrowsError(
            try PhoneSyncAudioDecoder.decodeStream(
                wav(seconds: 3, sampleRate: 16_000), format: .wav, sampleRate: nil, maxSeconds: 2,
                temporaryDirectory: directory)
        ) { XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .tooLong) }
        let short = try PhoneSyncAudioDecoder.decodeStream(
            wav(seconds: 0.02, sampleRate: 16_000), format: .wav, sampleRate: nil, maxSeconds: 30,
            temporaryDirectory: directory)
        XCTAssertEqual(short.count, 320, "a piece may be shorter than a word: it is part of a take")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [], [])
        // A whole take is still held to what it always was.
        XCTAssertThrowsError(try PhoneSyncAudioDecoder.pcm16k(pcm(seconds: 0.02))) {
            XCTAssertEqual($0 as? PhoneSyncAudioDecoder.Failure, .tooShort)
        }
        XCTAssertEqual(PhoneSyncAudioDecoder.maxSeconds, 600)

        XCTAssertEqual(PhoneSyncStreamAudioFormat(wire: "PCM16"), .pcm16)
        XCTAssertEqual(PhoneSyncStreamAudioFormat(wire: "pcm16k"), .pcm16)
        XCTAssertEqual(PhoneSyncStreamAudioFormat(wire: "m4a"), .m4a)
        XCTAssertNil(PhoneSyncStreamAudioFormat(wire: "mp3"))
        XCTAssertEqual(PhoneSyncStreamMode.allCases.map(\.rawValue), ["dictation", "ambient", "meeting"])
        XCTAssertEqual(PhoneSyncStreamMode.allCases.filter(\.gathers), [.dictation])
    }

    func testStreamsAndRemoteNeedAPairedIPhoneAndSayWhoMayAskBeforeHowMuch() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.session.with { $0.session = PhoneSyncRemoteSession(mode: .meeting, vaultLocked: false) }
        let small = PhoneSyncProtocol.maxBodyBytes
        let paths = [
            PhoneSyncComputeRoute.streamChunk, PhoneSyncComputeRoute.streamFinish, PhoneSyncComputeRoute.streamCancel,
            PhoneSyncRemoteRoute.action,
        ]

        // With a body it may send: 401 for nobody, 403 for a web page, 405 for the wrong method.
        for path in paths {
            XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(path), path)
            let body = path == PhoneSyncRemoteRoute.action ? ["action": "stopSession"] : chunkBody(seq: 0)
            let anonymous = await rig.engine.respond(to: try request("POST", path, json: body), connection: connection)
            XCTAssertEqual(anonymous.status, 401, path)
            XCTAssertEqual(anonymous.headers["WWW-Authenticate"], "Bearer", path)
            let forged = await rig.engine.respond(
                to: try request("POST", path, token: PhoneSyncCrypto.makeToken(), json: body), connection: connection)
            XCTAssertEqual(forged.status, 401, path)
            var fromPage = try request("POST", path, token: token, json: body)
            fromPage.headers["origin"] = evil
            await equal(await rig.engine.respond(to: fromPage, connection: connection).status, 403, path)
            let wrong = await rig.engine.respond(to: try request("GET", path, token: token), connection: connection)
            XCTAssertEqual(wrong.status, 405, path)
            XCTAssertEqual(wrong.headers["Allow"], "POST", path)
        }
        XCTAssertEqual(rig.engine.streams.count, 0, "none of them started a stream")
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty })
        XCTAssertTrue(rig.session.with { $0.performed.isEmpty })

        // Announcing too much: who is asking is settled first, from the headers alone. A stranger
        // hears 401 and a page 403, as with a small body, and neither learns how much this Mac
        // takes. Only the paired iPhone is told about the size.
        func announce(_ path: String, token: String?, origin: String? = nil, length: Int) -> PhoneSyncHTTPAccumulator.Result {
            var accumulator = PhoneSyncHTTPAccumulator(
                bodyLimit: { rig.engine.bodyLimit(for: $0) }, refusal: { rig.engine.refusalBeforeBody(for: $0) })
            return accumulator.append(head(path, token: token, origin: origin, length: length))
        }
        let unauthorized = PhoneSyncHTTPAccumulator.Result.refusal(
            .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"]))
        let forbidden = PhoneSyncHTTPAccumulator.Result.refusal(.error(403, "Forbidden"))
        let over2 = PhoneSyncHTTPAccumulator.Result.failure(status: 413, message: "Request body is larger than 2 MB")
        for path in paths + [PhoneSyncRemoteRoute.status] {
            for length in [small + 1, PhoneSyncProtocol.maxComputeBodyBytes, 999_999_999] {
                XCTAssertEqual(announce(path, token: nil, length: length), unauthorized, "\(path) \(length)")
                XCTAssertEqual(announce(path, token: PhoneSyncCrypto.makeToken(), length: length), unauthorized, path)
                XCTAssertEqual(announce(path, token: token, origin: evil, length: length), forbidden, "\(path) \(length)")
                XCTAssertEqual(announce(path, token: nil, origin: evil, length: length), forbidden, path)
                // A piece of a stream gets no more room than anything else, even from a paired iPhone.
                XCTAssertEqual(announce(path, token: token, length: length), over2, "\(path) \(length)")
            }
            XCTAssertEqual(rig.engine.bodyLimit(for: PhoneSyncHTTPRequest(
                method: "POST", path: path, headers: ["authorization": "Bearer \(token)"])), small, path)
            XCTAssertEqual(announce(path, token: token, length: small), .incomplete, "\(path): 2 MB exactly is waited for")
            // Within the limit a stranger and a page hear the same, and as soon: neither is
            // waited for, whatever it says it will send.
            for length in [0, 1, 1_000_000, small] {
                XCTAssertEqual(announce(path, token: nil, length: length), unauthorized, "\(path) \(length)")
                XCTAssertEqual(announce(path, token: token, origin: evil, length: length), forbidden, "\(path) \(length)")
            }
        }

        // Over the wire. None of them sends the body it announced, and none hangs up.
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }
        var callers: [Caller] = []
        let large = PhoneSyncProtocol.maxComputeBodyBytes
        let refusals: [(what: String, head: Data, reply: String)] = [
            ("a stranger's piece", head(PhoneSyncComputeRoute.streamChunk, length: large), "HTTP/1.1 401 Unauthorized\r\n"),
            ("a forged token's piece", head(PhoneSyncComputeRoute.streamChunk, token: PhoneSyncCrypto.makeToken(), length: small + 1),
             "HTTP/1.1 401 Unauthorized\r\n"),
            ("a web page's piece", head(PhoneSyncComputeRoute.streamChunk, token: token, origin: evil, length: large),
             "HTTP/1.1 403 Forbidden\r\n"),
            ("a stranger's finish", head(PhoneSyncComputeRoute.streamFinish, length: small + 1), "HTTP/1.1 401 Unauthorized\r\n"),
            ("a stranger's cancel", head(PhoneSyncComputeRoute.streamCancel, length: large), "HTTP/1.1 401 Unauthorized\r\n"),
            ("a stranger's action", head(PhoneSyncRemoteRoute.action, length: large), "HTTP/1.1 401 Unauthorized\r\n"),
            ("a web page's action", head(PhoneSyncRemoteRoute.action, token: token, origin: evil, length: small + 1),
             "HTTP/1.1 403 Forbidden\r\n"),
            ("a web page with no token", head(PhoneSyncRemoteRoute.action, origin: evil, length: small + 1), "HTTP/1.1 403 Forbidden\r\n"),
        ]
        XCTAssertEqual(refusals.count, YapPhoneSyncServer.maxConnections)
        // Three times as many as there are places, one after another. Were any still being read
        // from, the ninth would find no place left and hear nothing.
        for index in 0..<(3 * YapPhoneSyncServer.maxConnections) {
            let refusal = refusals[index % refusals.count]
            let caller = Caller(port: port)
            callers.append(caller)
            let asked = Date()
            await caller.send(refusal.head)
            let reply = await caller.reply()
            XCTAssertTrue(reply.hasPrefix(refusal.reply), "\(index) \(refusal.what): \(reply)")
            XCTAssertTrue(reply.contains("Connection: close\r\n"), "\(index) \(refusal.what)")
            XCTAssertFalse(reply.contains("larger than"), "\(refusal.what): told about the size")
            XCTAssertLessThan(Date().timeIntervalSince(asked), 3, "\(refusal.what): hung up on, not waited for")
        }
        try await waitFor("no stranger has a place") { server.openConnections == 0 }
        XCTAssertEqual(server.heldLargeBodies, 0, "none of them was given room")
        XCTAssertEqual(rig.engine.streams.count, 0)
        XCTAssertTrue(rig.session.with { $0.performed.isEmpty })

        // The paired iPhone is answered straight away, with all of them still connected.
        let streamed = try await http("POST", PhoneSyncComputeRoute.streamChunk, port: port, token: token, json: chunkBody(seq: 0))
        XCTAssertEqual(streamed.status, 200)
        let watched = try await http("GET", PhoneSyncRemoteRoute.status, port: port, token: token)
        XCTAssertEqual(watched.status, 200)

        // Only the paired iPhone hears 413, and it is read from only for a moment.
        let iPhone = Caller(port: port)
        callers.append(iPhone)
        await iPhone.send(
            head(PhoneSyncComputeRoute.streamChunk, token: token, length: small + 1) + Data(repeating: 0x41, count: 128 * 1024))
        let tooMuch = await iPhone.reply()
        XCTAssertTrue(tooMuch.hasPrefix("HTTP/1.1 413 Content Too Large\r\n"), tooMuch)
        XCTAssertTrue(tooMuch.hasSuffix("{\"error\":\"Request body is larger than 2 MB\"}"), tooMuch)
        try await waitFor("the linger ran out") { server.openConnections == 0 }
        XCTAssertEqual(server.heldLargeBodies, 0, "a piece never takes the place a large upload needs")
        XCTAssertEqual(rig.engine.streams.state(of: key())?.bufferedSamples, 16_000, "only the piece that was let in")

        // A piece as large as a piece may be goes through, and takes no large-upload place either.
        let big = pcm(seconds: 29)
        var bigBody = chunkBody(seq: 1, audio: big, isSpeech: false)
        let bytes = try JSONSerialization.data(withJSONObject: bigBody).count
        XCTAssertLessThanOrEqual(bytes, small)
        XCTAssertGreaterThan(bytes, 1024 * 1024)
        bigBody["seq"] = 1
        let whole = try await http("POST", PhoneSyncComputeRoute.streamChunk, port: port, token: token, json: bigBody)
        XCTAssertEqual(whole.status, 200)
        XCTAssertEqual(whole.json["bufferedSeconds"] as? Double, 30)
        XCTAssertEqual(server.heldLargeBodies, 0)

        // Unpaired since: anyone else again, and what it was streaming is no longer reachable.
        rig.engine.devices.unpair(deviceId: "IPHONE-1")
        let unpaired = Caller(port: port)
        callers.append(unpaired)
        await unpaired.send(head(PhoneSyncComputeRoute.streamChunk, token: token, length: small + 1))
        let reply = await unpaired.reply()
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"), reply)
        let gone = try await http("POST", PhoneSyncComputeRoute.streamFinish, port: port, token: token, json: ["sessionId": "S-1", "mode": "dictation"])
        XCTAssertEqual(gone.status, 401)
        for caller in callers { caller.hangUp() }
    }

    // MARK: - 10. Over the wire

    func testLoopbackRemoteAndStreamRoundTrip() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }
        rig.compute.with { $0.script = ["um ship", "um ship it", "um ship it on thursday", "good morning everyone"] }

        // Remote: watch, steer, catch up.
        let idle = try await http("GET", "/v1/remote/status", port: port, token: token)
        XCTAssertEqual(idle.status, 200)
        XCTAssertEqual(Set(idle.json.keys), statusKeys)
        XCTAssertEqual(idle.json["mode"] as? String, "idle")
        let started = try await http("POST", "/v1/remote/action", port: port, token: token, json: ["action": "startMeeting"])
        XCTAssertEqual(started.status, 200)
        XCTAssertEqual(started.json["ok"] as? Bool, true)
        XCTAssertEqual((started.json["status"] as? [String: Any])?["mode"] as? String, "meeting")
        let marked = try await http("POST", "/v1/remote/action", port: port, token: token, json: ["action": "markMoment"])
        XCTAssertEqual((marked.json["status"] as? [String: Any])?["markCount"] as? Int, 1)
        // The query string reaches the engine through the real parser.
        let watched = try await http("GET", "/v1/remote/status?window=15&includeCatchUp=1", port: port, token: token)
        XCTAssertEqual(watched.status, 200)
        XCTAssertEqual(watched.json["catchUpWindowMinutes"] as? Int, 15)
        XCTAssertEqual((watched.json["catchUpBullets"] as? [String])?.first, "15m · The beta ships Thursday.")
        XCTAssertEqual(watched.json["macId"] as? String, Self.macId)
        let badWindow = try await http("GET", "/v1/remote/status?window=7", port: port, token: token)
        XCTAssertEqual(badWindow.status, 400)
        let caught = try await http(
            "POST", "/v1/remote/action", port: port, token: token, json: ["action": "catchUp", "windowMinutes": 10])
        XCTAssertEqual(caught.json["ok"] as? Bool, true)
        XCTAssertEqual(((caught.json["status"] as? [String: Any])?["catchUpBullets"] as? [String])?.count, 3)
        let unknown = try await http("POST", "/v1/remote/action", port: port, token: token, json: ["action": "selfDestruct"])
        XCTAssertEqual(unknown.status, 400)
        try await equal(try await http("GET", "/v1/remote/status", port: port).status, 401)
        try await equal(try await http("POST", "/v1/remote/action", port: port, json: ["action": "stopSession"]).status, 401)
        let stopped = try await http("POST", "/v1/remote/action", port: port, token: token, json: ["action": "stopSession"])
        XCTAssertEqual((stopped.json["status"] as? [String: Any])?["mode"] as? String, "idle")

        // Capabilities say both are here.
        let capabilities = try await http("GET", "/v1/compute/capabilities", port: port, token: token)
        XCTAssertEqual(capabilities.json["supportsStreaming"] as? Bool, true)
        XCTAssertEqual(capabilities.json["supportsRemoteSession"] as? Bool, true)

        // A dictation, a piece at a time, then finished.
        let session = UUID().uuidString
        let first = try await http(
            "POST", "/v1/compute/stream/chunk", port: port, token: token, json: chunkBody(session: session, seq: 0))
        XCTAssertEqual(first.status, 200)
        XCTAssertEqual(first.json["partialText"] as? String, "")
        try await previewed(rig, "um ship", session: session)
        let second = try await http(
            "POST", "/v1/compute/stream/chunk", port: port, token: token,
            json: chunkBody(session: session, seq: 1, audio: wav(seconds: 1, sampleRate: 48_000), format: "wav", sampleRate: 48_000))
        XCTAssertEqual(second.status, 200)
        XCTAssertEqual(second.json["partialText"] as? String, "um ship")
        XCTAssertEqual(second.json["bufferedSeconds"] as? Double ?? 0, 2, accuracy: 0.05)
        try await previewed(rig, "um ship it", session: session)
        let resent = try await http(
            "POST", "/v1/compute/stream/chunk", port: port, token: token, json: chunkBody(session: session, seq: 1))
        XCTAssertEqual(resent.json["duplicate"] as? Bool, true)
        let finished = try await http(
            "POST", "/v1/compute/stream/finish", port: port, token: token,
            json: ["sessionId": session, "mode": "dictation", "applyPolish": true, "language": "en"])
        XCTAssertEqual(finished.status, 200)
        XCTAssertEqual(finished.json["rawText"] as? String, "um ship it on thursday")
        XCTAssertEqual(finished.json["polishedText"] as? String, "Ship it on Thursday.")
        XCTAssertEqual(finished.json["modelUsed"] as? String, "Parakeet v3 + Gemma 4 E2B (MLX)")
        XCTAssertEqual(finished.json["sessionId"] as? String, session)
        XCTAssertEqual(rig.engine.streams.count, 0)

        // A meeting piece, and a stream that is cancelled.
        let said = try await http(
            "POST", "/v1/compute/stream/chunk", port: port, token: token,
            json: chunkBody(session: "MEETING", seq: 0, mode: "meeting", isSpeech: true))
        XCTAssertEqual(said.status, 200)
        XCTAssertEqual(said.json["text"] as? String, "good morning everyone")
        XCTAssertEqual(said.json["durationSeconds"] as? Double, 1)
        let cancelled = try await http(
            "POST", "/v1/compute/stream/cancel", port: port, token: token, json: ["sessionId": "MEETING"])
        XCTAssertEqual(cancelled.status, 200)
        XCTAssertEqual(cancelled.json["cancelled"] as? Bool, true)
        let missing = try await http(
            "POST", "/v1/compute/stream/finish", port: port, token: token, json: ["sessionId": "MEETING", "mode": "meeting"])
        XCTAssertEqual(missing.status, 404)
        XCTAssertEqual(missing.json["code"] as? String, "unknown_session")
        XCTAssertEqual(rig.engine.streams.count, 0)
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)

        try await equal(try await http("GET", "/v1/ping", port: port).status, 200)

        // iPhone Sync is switched off while a piece is with the recognizer: the work is stopped,
        // and the slot comes back with no stream left behind.
        rig.compute.with { $0.delay = 5 }
        let body = try JSONSerialization.data(withJSONObject: chunkBody(session: "GONE", seq: 0, mode: "ambient"))
        let waiting = Caller(port: port)
        await waiting.send(
            Data("POST /v1/compute/stream/chunk HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body)
        try await waitFor("the piece is with the recognizer") { rig.engine.computeJobs.current == .transcribe }
        let switchedOff = Date()
        server.stop()
        try await waitFor("switching off stopped the work", seconds: 3) { rig.engine.computeJobs.isIdle }
        XCTAssertLessThan(Date().timeIntervalSince(switchedOff), 3, "not when the recognizer would have been done")
        try await waitFor("and left no stream") { rig.engine.streams.count == 0 }
        try await waitFor("the recognizer was really stopped") { rig.compute.with { $0.cancellations } == 1 }
        waiting.hangUp()
    }

    // MARK: - 11. The log

    /// Everything `Log.info` wrote to stderr while `body` ran.
    private func capturingLog(_ body: () async throws -> Void) async throws -> String {
        let url = tmp.appendingPathComponent("stderr-\(UUID().uuidString.prefix(6)).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        fflush(stderr)
        let saved = dup(STDERR_FILENO)
        let descriptor = open(url.path, O_WRONLY | O_APPEND)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        dup2(descriptor, STDERR_FILENO)
        close(descriptor)
        defer {
            fflush(stderr)
            dup2(saved, STDERR_FILENO)
            close(saved)
        }
        try await body()
        // The log is written in order on one queue, so once this line is there, so is the rest.
        let sentinel = "log-sentinel-\(UUID().uuidString)"
        Log.info(sentinel)
        for _ in 0..<500 {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if text.contains(sentinel) { return text }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("the log never caught up")
        return ""
    }

    func testStreamsAndRemoteLogCountsAndNeverAWord() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.session.with { $0.session = PhoneSyncRemoteSession(mode: .meeting, vaultLocked: false) }
        rig.compute.with { state in
            state.heard = "um the quarterly numbers are down eleven percent"
            state.formatted = "The quarterly numbers are down eleven percent."
        }
        let log = try await capturingLog {
            _ = try await self.chunk(rig, token: token, session: "D", seq: 0)
            try await self.equal(try await self.finish(rig, token: token, session: "D").status, 200)
            try await self.equal(try await self.chunk(rig, token: token, session: "A", seq: 0, mode: "ambient").status, 200)
            _ = try await self.cancel(rig, token: token, session: "A")
            rig.compute.with { $0.dictating = true }
            _ = try await self.chunk(rig, token: token, session: "B", seq: 0, mode: "meeting")
            _ = try await self.act(rig, token: token, "catchUp")
            rig.compute.with { $0.dictating = false }
            try await self.equal(try await self.act(rig, token: token, "catchUp", window: 15).status, 200)
            try await self.equal(try await self.act(rig, token: token, "markMoment").status, 200)
            try await self.equal(try await self.act(rig, token: token, "startAmbient").status, 200)
            _ = try await self.status(rig, token: token, query: "includeCatchUp=1")
        }
        let lines = log.split(separator: "\n").filter { $0.contains("phone sync: ") }.map(String.init)
        func has(_ pattern: String) -> Bool {
            lines.contains { $0.range(of: pattern, options: .regularExpression) != nil }
        }
        XCTAssertTrue(has(#"stream dictation finished 1\.0s audio → 7 words in \d+ms$"#), log)
        XCTAssertTrue(has(#"stream ambient piece 1\.0s audio → 8 words in \d+ms$"#), log)
        XCTAssertTrue(has(#"stream cancelled$"#), log)
        XCTAssertTrue(has(#"stream meeting piece declined \(busy\)$"#), log)
        XCTAssertTrue(has(#"remote catch-up declined \(busy\)$"#), log)
        XCTAssertTrue(has(#"remote catchUp \(declined\)$"#), log)
        XCTAssertTrue(has(#"remote catchUp \(done\)$"#), log)
        XCTAssertTrue(has(#"remote markMoment \(done\)$"#), log)
        XCTAssertTrue(has(#"remote startAmbient \(declined\)$"#), log)
        for word in ["quarterly", "numbers", "eleven", "percent"] + spoken {
            XCTAssertFalse(log.contains(word), "“\(word)” reached the log")
        }
        // The lines are built from numbers alone, so there is nowhere for a word to go.
        XCTAssertEqual(
            PhoneSyncStream.finishLogLine(mode: .dictation, audioSeconds: 18.44, words: 37, ms: 412),
            "phone sync: stream dictation finished 18.4s audio → 37 words in 412ms")
        XCTAssertEqual(
            PhoneSyncStream.chunkLogLine(mode: .meeting, audioSeconds: 4, words: 9, ms: 88),
            "phone sync: stream meeting piece 4.0s audio → 9 words in 88ms")
        XCTAssertTrue(has(#"stream dictation stages wait=\d+ms asr=40ms neural=9ms polish=120ms total=\d+ms$"#), log)
    }

    // MARK: - 12. Refused from the headers alone, whatever was announced

    private func raw(
        _ method: String, _ target: String, port: UInt16, token: String? = nil, body: Data? = nil
    ) async throws -> (status: Int, body: Data) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(target)")))
        request.httpMethod = method
        request.timeoutInterval = 10
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return (try XCTUnwrap(response as? HTTPURLResponse).statusCode, data)
    }

    /// Someone unpaired, or a web page, says a megabyte is coming and sends none of it. A
    /// megabyte is within what this Mac takes, so it used to be waited for, and eight such
    /// callers had every place iPhone Sync has for as long as the server was patient.
    func testACallerRefusedForWhoItIsIsNeverWaitedForItsBody() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.session.with { $0.session = PhoneSyncRemoteSession(mode: .meeting, vaultLocked: false) }
        try await equal(try await chunk(rig, token: token, session: "MINE", seq: 0, isSpeech: false).status, 200)
        // Fifteen seconds to send a request, as the app gives. Nothing here waits near that long.
        let (server, port) = try await startServer(rig.engine, requestTimeout: 15)
        defer { server.stop() }
        let megabyte = 1_000_000
        XCTAssertLessThan(megabyte, PhoneSyncProtocol.maxBodyBytes, "a body small enough to be waited for")

        let unauthorized = "HTTP/1.1 401 Unauthorized\r\n"
        let forbidden = "HTTP/1.1 403 Forbidden\r\n"
        var refusals: [(what: String, head: Data, reply: String)] = []
        // The two the review named first, then everything else only a paired iPhone may ask for.
        let posts = [
            PhoneSyncRemoteRoute.action, PhoneSyncComputeRoute.streamCancel, PhoneSyncComputeRoute.streamChunk,
            PhoneSyncComputeRoute.streamFinish, PhoneSyncComputeRoute.transcribe, PhoneSyncComputeRoute.polish,
            PhoneSyncComputeRoute.meetingTitle, "/v1/sync", "/v1/logs", "/v1/paste", PhoneSyncMedia.path,
        ]
        for path in posts {
            XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(path), path)
            refusals.append(("a stranger's \(path)", head(path, length: megabyte), unauthorized))
            refusals.append(("a forged token's \(path)", head(path, token: PhoneSyncCrypto.makeToken(), length: megabyte), unauthorized))
            refusals.append(("a page's \(path)", head(path, token: token, origin: evil, length: megabyte), forbidden))
            refusals.append(("a page's \(path), no token", head(path, origin: evil, length: megabyte), forbidden))
        }
        for length in [1, 2 * 1024 * 1024] {
            refusals.append(("a stranger's action of \(length)", head(PhoneSyncRemoteRoute.action, length: length), unauthorized))
            refusals.append((
                "a page's cancel of \(length)", head(PhoneSyncComputeRoute.streamCancel, token: token, origin: evil, length: length),
                forbidden))
        }
        // A request with no body to wait for is answered the same way, from the same place.
        let watch = "GET /v1/remote/status?windowMinutes=15&includeCatchUp=true HTTP/1.1\r\nHost: x\r\n"
        refusals.append(("a stranger's status", Data("\(watch)\r\n".utf8), unauthorized))
        refusals.append((
            "a page's status", Data("\(watch)Authorization: Bearer \(token)\r\nOrigin: \(evil)\r\n\r\n".utf8), forbidden))
        XCTAssertGreaterThan(refusals.count, 4 * YapPhoneSyncServer.maxConnections)

        // One after another, none sending a byte of the body it announced, and none hanging up.
        // Were any of them waited for, the ninth would find no place left and hear nothing.
        var callers: [Caller] = []
        for refusal in refusals {
            let caller = Caller(port: port)
            callers.append(caller)
            let asked = Date()
            await caller.send(refusal.head)
            let reply = await caller.reply()
            XCTAssertLessThan(Date().timeIntervalSince(asked), 2, "\(refusal.what): answered and hung up on at once")
            XCTAssertTrue(reply.hasPrefix(refusal.reply), "\(refusal.what): \(reply)")
            XCTAssertTrue(reply.contains("Connection: close\r\n"), refusal.what)
            if refusal.reply == unauthorized {
                XCTAssertTrue(reply.contains("WWW-Authenticate: Bearer\r\n"), refusal.what)
                XCTAssertTrue(reply.hasSuffix("{\"error\":\"Unauthorized\"}"), "\(refusal.what): \(reply)")
            } else {
                XCTAssertTrue(reply.hasSuffix("{\"error\":\"Forbidden\"}"), "\(refusal.what): \(reply)")
            }
        }
        try await waitFor("none of them has a place") { server.openConnections == 0 }
        XCTAssertEqual(server.heldLargeBodies, 0)

        // All at once: as many as there are places, still connected, still sending nothing.
        let crowd = (0..<YapPhoneSyncServer.maxConnections).map { _ in Caller(port: port) }
        callers += crowd
        let together = Date()
        for (index, caller) in crowd.enumerated() {
            await caller.send(head(
                index % 2 == 0 ? PhoneSyncRemoteRoute.action : PhoneSyncComputeRoute.streamCancel,
                origin: index % 4 < 2 ? nil : evil, length: megabyte))
        }
        for (index, caller) in crowd.enumerated() {
            let reply = await caller.reply()
            XCTAssertTrue(reply.hasPrefix(index % 4 < 2 ? unauthorized : forbidden), "\(index): \(reply)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(together), 3)
        try await waitFor("the crowd has no place either") { server.openConnections == 0 }
        // The paired iPhone is answered straight away, with every one of them still connected.
        let watched = try await http("GET", "/v1/remote/status?windowMinutes=5&includeCatchUp=false", port: port, token: token)
        XCTAssertEqual(watched.status, 200)

        // Nothing any of them asked for was done: no action, no stream cancelled, no work.
        XCTAssertTrue(rig.session.with { $0.performed.isEmpty })
        XCTAssertEqual(rig.engine.streams.count, 1)
        XCTAssertEqual(rig.engine.streams.state(of: key("MINE"))?.bufferedSamples, 16_000, "a stranger's cancel dropped nothing")
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty })

        // The same headers from the paired iPhone are waited for, and what follows them is read.
        var padded = Data("{\"action\":\"markMoment\",\"pad\":\"".utf8)
        padded.append(Data(repeating: 0x78, count: megabyte - padded.count - 2))
        padded.append(Data("\"}".utf8))
        XCTAssertEqual(padded.count, megabyte)
        let iPhone = Caller(port: port)
        callers.append(iPhone)
        await iPhone.send(head(PhoneSyncRemoteRoute.action, token: token, length: megabyte))
        try await waitFor("the iPhone has a place") { server.openConnections == 1 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(server.openConnections, 1, "its body is waited for")
        XCTAssertTrue(rig.session.with { $0.performed.isEmpty })
        await iPhone.send(padded)
        let done = await iPhone.reply()
        XCTAssertTrue(done.hasPrefix("HTTP/1.1 200 OK\r\n"), String(done.prefix(200)))
        XCTAssertEqual(rig.session.with { $0.performed }, [.markMoment])
        for caller in callers { caller.hangUp() }

        // The parser itself, asked with nothing but headers: refused before a byte of body is
        // looked for, and holding none. Without anyone to ask, it waits as it always did.
        for path in posts + [PhoneSyncRemoteRoute.status, "/v1/vibes", PhoneSyncComputeRoute.capabilities] {
            for length in [0, 1, megabyte, PhoneSyncProtocol.maxBodyBytes] {
                var stranger = PhoneSyncHTTPAccumulator(
                    bodyLimit: { rig.engine.bodyLimit(for: $0) }, refusal: { rig.engine.refusalBeforeBody(for: $0) },
                    admission: { rig.engine.mediaAdmission(of: $0) })
                let heard = stranger.append(head(path, length: length))
                if path == PhoneSyncMedia.path {
                    XCTAssertEqual(heard, .failure(status: 401, message: "Unauthorized"), "\(path) \(length)")
                } else {
                    XCTAssertEqual(
                        heard, .refusal(.error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])), "\(path) \(length)")
                }
                XCTAssertEqual(stranger.bufferedBytes, 0, "\(path): nothing of it is held")
                XCTAssertNil(stranger.announcedBodyBytes, "\(path): and no body is expected of it")
                // More sent afterwards changes nothing and is not kept.
                XCTAssertEqual(stranger.append(Data(repeating: 0x41, count: 4_096)), heard)
                XCTAssertEqual(stranger.bufferedBytes, 0)
            }
        }
        var unasked = PhoneSyncHTTPAccumulator()
        XCTAssertEqual(unasked.append(head(PhoneSyncRemoteRoute.action, length: megabyte)), .incomplete)
    }

    // MARK: - 13. The vault, switched on while a recap is gathered

    func testAVaultLockedWhileARecapIsGatheredLeaksNotAWord() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let lockedMessage = "The Ambient Vault is on, so this Mac keeps what was said to itself."
        func arm(_ mode: PhoneSyncRemoteMode) {
            rig.session.with { state in
                state.session = PhoneSyncRemoteSession(
                    mode: mode, isPaused: false, startedAt: self.t0.addingTimeInterval(-120), markCount: 1,
                    vaultLocked: false)
                state.recapsAsked = []
                state.sessionReads = 0
                state.vaultLocksDuringRecap = true
            }
        }

        for mode in [PhoneSyncRemoteMode.ambient, .meeting] {
            // The vault is off when the session is looked at, so the recap is gathered, words and
            // all. It is switched on while that happens. The reply is made from the session as
            // it is afterwards: locked, and empty.
            for query in [nil, "includeCatchUp=true", "windowMinutes=15&includeCatchUp=true", "window=10&includeCatchUp=1"] {
                arm(mode)
                let raced = try await status(rig, token: token, query: query)
                XCTAssertEqual(raced.status, 200)
                let json = try object(raced)
                XCTAssertEqual(Set(json.keys), statusKeys)
                XCTAssertEqual(json["vaultLocked"] as? Bool, true, "\(mode) \(query ?? "")")
                XCTAssertTrue(json["recentLine"] is NSNull, "\(mode) \(query ?? "")")
                XCTAssertEqual(json["catchUpBullets"] as? [String], [], "\(mode) \(query ?? "")")
                XCTAssertEqual(json["mode"] as? String, mode.rawValue, "what is being recorded is still said")
                assertNothingSpoken(raced, "\(mode) \(query ?? "")")
                let (asked, reads) = rig.session.with { ($0.recapsAsked, $0.sessionReads) }
                XCTAssertFalse(asked.isEmpty, "the recap was gathered: the vault was off when it began")
                XCTAssertEqual(reads, 2, "the session is asked again once the recap is in hand")
            }
            // The catch-up action: declined for the vault, not answered with what was gathered.
            for minutes in [5, 10, 15] {
                arm(mode)
                let asked = try await act(rig, token: token, "catchUp", window: minutes)
                XCTAssertEqual(asked.status, 200)
                let json = try object(asked)
                XCTAssertEqual(json["ok"] as? Bool, false)
                XCTAssertEqual(json["message"] as? String, lockedMessage)
                let inner = try XCTUnwrap(json["status"] as? [String: Any])
                XCTAssertEqual(inner["vaultLocked"] as? Bool, true)
                XCTAssertTrue(inner["recentLine"] is NSNull)
                XCTAssertEqual(inner["catchUpBullets"] as? [String], [])
                XCTAssertEqual(inner["catchUpWindowMinutes"] as? Int, minutes)
                assertNothingSpoken(asked, "catchUp \(mode) \(minutes)")
                XCTAssertEqual(rig.session.with { $0.recapsAsked }, ["full-\(minutes)"], "the whole catch-up had been written")
                XCTAssertTrue(rig.engine.computeJobs.isIdle)
            }
            // Any other action reads the live session for its reply, and is as empty.
            for action in ["markMoment", "togglePause"] {
                arm(mode)
                let done = try await act(rig, token: token, action)
                XCTAssertEqual(done.status, 200, action)
                let inner = try XCTUnwrap(try object(done)["status"] as? [String: Any])
                XCTAssertEqual(inner["vaultLocked"] as? Bool, true, action)
                XCTAssertTrue(inner["recentLine"] is NSNull, action)
                XCTAssertEqual(inner["catchUpBullets"] as? [String], [], action)
                assertNothingSpoken(done, "\(action) \(mode)")
            }
        }

        // Too busy for the whole catch-up, so the live session is read instead, and the vault
        // is switched on during that: still nothing.
        arm(.meeting)
        rig.compute.with { $0.dictating = true }
        let busy = try await act(rig, token: token, "catchUp", window: 10)
        XCTAssertEqual(try object(busy)["message"] as? String, lockedMessage)
        assertNothingSpoken(busy, "a catch-up this Mac was too busy for")
        XCTAssertEqual(rig.session.with { $0.recapsAsked }, ["live-10"])
        rig.compute.with { $0.dictating = false }

        // With the vault left alone the same requests carry the words, so the above is the lock.
        rig.session.with { state in
            state.session = PhoneSyncRemoteSession(mode: .meeting, vaultLocked: false)
            state.vaultLocksDuringRecap = false
            state.sessionReads = 0
        }
        let unlocked = try object(try await status(rig, token: token, query: "windowMinutes=15&includeCatchUp=true"))
        XCTAssertEqual(unlocked["vaultLocked"] as? Bool, false)
        XCTAssertEqual(unlocked["recentLine"] as? String, "Let's ship the beta on Thursday.")
        XCTAssertEqual((unlocked["catchUpBullets"] as? [String])?.count, 3)
        XCTAssertEqual(rig.session.with { $0.sessionReads }, 2)

        // The same rule where the app applies it, around the work itself.
        final class Vault: @unchecked Sendable {
            private let lock = NSLock()
            private var locked = false
            private var asked = 0
            func isLocked() -> Bool { lock.lock(); defer { lock.unlock() }; asked += 1; return locked }
            func switchOn() { lock.lock(); locked = true; lock.unlock() }
            var asks: Int { lock.lock(); defer { lock.unlock() }; return asked }
        }
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func add() { lock.lock(); value += 1; lock.unlock() }
            var total: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let words = PhoneSyncRemoteRecap(recentLine: "Let's ship the beta on Thursday.", bullets: ["Pricing is still open."])

        // What the app wraps every recap in. Off throughout: the work is done once and kept.
        let open = Vault()
        let ran = Count()
        let kept = await PhoneSyncRemoteRecapEngine.unlessLocked({ open.isLocked() }, locked: .locked) {
            ran.add()
            return words
        }
        XCTAssertEqual(kept, words)
        XCTAssertEqual(open.asks, 2, "asked before the work and after it")
        XCTAssertEqual(ran.total, 1)
        // Switched on during the work: what the work made is dropped.
        let closing = Vault()
        let dropped = await PhoneSyncRemoteRecapEngine.unlessLocked({ closing.isLocked() }, locked: .locked) {
            ran.add()
            closing.switchOn()
            return words
        }
        XCTAssertEqual(ran.total, 2, "the work was done, with the vault off when it began")
        XCTAssertEqual(dropped, .locked)
        XCTAssertNil(dropped.recentLine)
        XCTAssertEqual(dropped.bullets, [])
        // On before the work: the work is never begun, so nothing is read at all.
        let before = ran.total
        let never = await PhoneSyncRemoteRecapEngine.unlessLocked({ true }, locked: PhoneSyncRemoteRecap.locked) {
            ran.add()
            return words
        }
        XCTAssertEqual(never, .locked)
        XCTAssertEqual(ran.total, before)

        // The whole catch-up as the app gathers it for an iPhone: the snapshot, then the LLM.
        let meeting = LiveMeetingRecapInput(
            sessionId: "MEETING-1", title: "Launch", startedAt: t0.addingTimeInterval(-400), baseSeconds: 0,
            currentSessionSeconds: 400,
            segments: [
                MeetingSegment(id: "a", speakerId: "S1", speakerLabel: "Maya", start: 200, end: 210, text: "We agreed the beta ships on Thursday morning. It took us most of the week to get there, because the review was slow, the "
                    + "signing broke twice, and half of the testers were on the wrong build until yesterday. Now all of them have it and nobody has found "
                    + "anything that would stop us, so I would rather not touch it again before then."),
                MeetingSegment(id: "b", speakerId: "S2", speakerLabel: "Raj", start: 380, end: 395, text: "I will send the launch checklist tonight."),
            ])
        let now = t0
        let collect: @Sendable () -> QuickRecapActivitySnapshot = {
            QuickRecapCollector.makeSnapshot(
                window: .five, now: now,
                turns: QuickRecapCollector.collectTurns(
                    windowSeconds: 300, now: now, activeMeeting: meeting, scansSavedSessions: false
                ).turns,
                lockedAmbientCount: 0, ambientIsEnabled: false, activeMeetingSessionId: "MEETING-1", meetingIsRecording: true)
        }
        XCTAssertEqual(collect().turns.count, 2)
        XCTAssertEqual(PhoneSyncRemoteRecapEngine.withheld(.five, now: now).turns, [], "a withheld snapshot holds no turn")
        let llm = Count()
        func summarizer() -> QuickRecapSummarizer {
            QuickRecapSummarizer(
                llmComplete: { _, _, _ in
                    llm.add()
                    return #"{"gist":"The beta ships Thursday morning.","positions":[{"turn":"t2","text":"Raj will send the launch checklist tonight."}]}"#
                }, modelLabelProvider: { "Test LLM" })
        }
        /// `switchOn` says where the vault is switched on: 0 never, 1 while the session and the
        /// disk are read, 2 once the snapshot is whole and the LLM is next.
        func gather(switchOn: Int) async -> PhoneSyncRemoteRecap {
            let vault = Vault()
            let recap = summarizer()
            return await PhoneSyncRemoteRecapEngine.unlessLocked({ vault.isLocked() }, locked: .locked) {
                let snapshot = await PhoneSyncRemoteRecapEngine.unlessLocked(
                    { vault.isLocked() }, locked: PhoneSyncRemoteRecapEngine.withheld(.five, now: now)
                ) {
                    let read = collect()
                    if switchOn == 1 { vault.switchOn() }
                    return read
                }
                if switchOn == 1 { XCTAssertEqual(snapshot.turns, [], "read while unlocked, dropped once locked") }
                if switchOn == 2 { vault.switchOn() }
                return await PhoneSyncRemoteRecapEngine.full(snapshot, summarizer: recap, vaultLocked: { vault.isLocked() })
            }
        }
        let whole = await gather(switchOn: 0)
        XCTAssertEqual(whole.bullets, ["The beta ships Thursday morning.", "Raj will send the launch checklist tonight."])
        XCTAssertEqual(whole.recentLine, "I will send the launch checklist tonight.")
        XCTAssertEqual(llm.total, 1)
        for moment in [1, 2] {
            let locked = await gather(switchOn: moment)
            XCTAssertEqual(locked, .locked, "switched on at \(moment)")
            XCTAssertNil(locked.recentLine)
            XCTAssertEqual(locked.bullets, [])
        }
        XCTAssertEqual(llm.total, 1, "once the vault is on the LLM is never shown a word")

        // Whatever a recap holds, a status built on a locked session carries none of it.
        let built = PhoneSyncRemote.status(
            macId: "M", macName: "Mac", session: PhoneSyncRemoteSession(mode: .meeting, vaultLocked: true), recap: words,
            window: .fifteen, now: t0)
        XCTAssertTrue(built.vaultLocked)
        XCTAssertNil(built.recentLine)
        XCTAssertEqual(built.catchUpBullets, [])
    }

    // MARK: - 14. A dictation on this Mac turns every piece of a stream away

    func testADictationOnThisMacTurnsADictationStreamsPieceAway() async throws {
        // Five seconds of patience for a dictation to end: none of it is spent below.
        let rig = makeRig(computeBusyWait: 5)
        let token = try await pair(rig)
        let busy = ["error": "Mac is busy dictating", "code": "busy"]

        // A dictation stream with two pieces in it, taken while this Mac had nothing else to do.
        for seq in 0..<2 {
            try await equal(try await chunk(rig, token: token, session: "DICT", seq: seq, isSpeech: false).status, 200)
        }
        let held = try XCTUnwrap(rig.engine.streams.state(of: key("DICT")))
        XCTAssertEqual(held.lastSeq, 1)
        XCTAssertEqual(held.bufferedSamples, 32_000)

        // This Mac is dictating. The next piece of that stream, valid in every way: 503 `busy`,
        // at once, and the stream holds exactly what it held.
        rig.compute.with { $0.dictating = true }
        XCTAssertTrue(rig.compute.with { $0.dictating })
        var asked = Date()
        let refused = try await chunk(rig, token: token, session: "DICT", seq: 2, mode: "dictation", isSpeech: true)
        XCTAssertLessThan(Date().timeIntervalSince(asked), 1, "at once: the dictation is not waited for")
        XCTAssertEqual(refused.status, 503)
        XCTAssertEqual(try object(refused) as? [String: String], busy)
        XCTAssertEqual(try code(refused), "busy")
        XCTAssertEqual(rig.engine.streams.state(of: key("DICT")), held, "nothing was added, and no piece counted")
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 32_000)
        XCTAssertEqual(rig.engine.streams.count, 1)
        // The iPhone reads `busy` from the code, and takes the work back.
        XCTAssertEqual(IPhoneWire.failure(status: refused.status, body: refused.body), "busy")

        // Every other piece too: one sent again, one in another format, one for a stream that
        // is not there yet (none is started for it), and an Ambient or meeting piece.
        let others: [(String, PhoneSyncHTTPResponse)] = [
            ("sent again", try await chunk(rig, token: token, session: "DICT", seq: 1)),
            ("a wav piece", try await chunk(
                rig, token: token, session: "DICT", seq: 2, audio: wav(seconds: 1, sampleRate: 48_000), format: "wav", sampleRate: 48_000)),
            ("as the iPhone writes it", try await chunk(rig, token: token, session: "DICT", seq: 2, format: "pcm16k")),
            ("a new stream", try await chunk(rig, token: token, session: "NEW", seq: 0)),
            ("ambient", try await chunk(rig, token: token, session: "ROOM", seq: 0, mode: "ambient")),
            ("meeting", try await chunk(rig, token: token, session: "CALL", seq: 0, mode: "meeting")),
        ]
        for (what, response) in others {
            XCTAssertEqual(response.status, 503, what)
            XCTAssertEqual(try object(response) as? [String: String], busy, what)
        }
        XCTAssertEqual(rig.engine.streams.count, 1, "no stream was started for a refused piece")
        XCTAssertEqual(rig.engine.streams.state(of: key("DICT")), held)
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty }, "the recognizer was never asked")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        // A piece that is wrong is still told so, and one sent with offload off is told that.
        let wrong = try await chunk(rig, token: token, session: "DICT", seq: 2, mode: "podcast")
        XCTAssertEqual(wrong.status, 400)

        // The dictation ends: the piece that was turned away is taken under the number it had.
        rig.compute.with { $0.dictating = false }
        let retried = try await chunk(rig, token: token, session: "DICT", seq: 2, isSpeech: false)
        XCTAssertEqual(retried.status, 200)
        XCTAssertEqual(try object(retried)["bufferedSeconds"] as? Double, 3)
        XCTAssertNil(try object(retried)["duplicate"])

        // finish while this Mac dictates: `busy` at once, and the take is not kept here.
        rig.compute.with { $0.dictating = true }
        asked = Date()
        let declined = try await finish(rig, token: token, session: "DICT")
        XCTAssertLessThan(Date().timeIntervalSince(asked), 1, "not after waiting for the dictation to end")
        XCTAssertEqual(declined.status, 503)
        XCTAssertEqual(try object(declined) as? [String: String], busy)
        XCTAssertEqual(rig.engine.streams.count, 0)
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty })
        for mode in ["ambient", "meeting"] {
            try await equal(try await finish(rig, token: token, session: "NONE", mode: mode).status, 503, mode)
        }
        rig.compute.with { $0.dictating = false }

        // A dictation that begins while a piece is being decoded: asked again before the piece
        // is added, so it is turned away there too, and its stream is not left behind.
        try await equal(try await chunk(rig, token: token, session: "LATE", seq: 0, isSpeech: false).status, 200)
        rig.compute.with { state in
            state.dictationAsks = 0
            state.dictatingFromAsk = 2
        }
        let late = try await chunk(rig, token: token, session: "LATE", seq: 1, isSpeech: false)
        XCTAssertEqual(late.status, 503)
        XCTAssertEqual(try object(late) as? [String: String], busy)
        XCTAssertEqual(rig.compute.with { $0.dictationAsks }, 2, "asked when the piece arrived, and again before adding it")
        XCTAssertEqual(rig.engine.streams.state(of: key("LATE"))?.bufferedSamples, 16_000, "only the piece from before")
        XCTAssertEqual(rig.engine.streams.state(of: key("LATE"))?.lastSeq, 0)
        rig.compute.with { state in
            state.dictating = false
            state.dictationAsks = 0
            state.dictatingFromAsk = 2
        }
        let lateFirst = try await chunk(rig, token: token, session: "LATE-2", seq: 0, isSpeech: false)
        XCTAssertEqual(lateFirst.status, 503)
        XCTAssertNil(rig.engine.streams.state(of: key("LATE-2")), "a stream is not begun by a piece that was refused")
        XCTAssertEqual(rig.engine.streams.count, 1)
        rig.compute.with { state in
            state.dictating = false
            state.dictatingFromAsk = nil
        }
        _ = try await cancel(rig, token: token, session: "LATE")

        // Work under way for a stream is stopped the moment a dictation is found here, even if
        // nobody said one had begun: a preview first.
        rig.compute.with { state in
            state.jobs = []
            state.delay = 5
            state.cancellations = 0
        }
        let previewed = try await chunk(rig, token: token, session: "LIVE", seq: 0, isSpeech: true)
        try await waitFor("the preview is with the recognizer") { rig.compute.with { $0.jobs.count } == 1 }
        XCTAssertEqual(rig.engine.computeJobs.current, .preview)
        rig.compute.with { $0.dictating = true }
        var began = Date()
        let during = try await chunk(rig, token: token, session: "LIVE", seq: 1, isSpeech: true)
        XCTAssertEqual(during.status, 503)
        XCTAssertEqual(try object(during) as? [String: String], busy)
        XCTAssertEqual(previewed.status, 200, "it was added before the dictation began")
        XCTAssertEqual(try object(previewed)["partialText"] as? String, "", "and looked at no further")
        try await waitFor("the recognizer was given back") { rig.engine.computeJobs.isIdle }
        XCTAssertLessThan(Date().timeIntervalSince(began), 2, "stopped at once, not five seconds later")
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 1, "the preview was really stopped")
        XCTAssertEqual(rig.engine.streams.state(of: key("LIVE"))?.bufferedSamples, 16_000, "the refused piece added nothing")

        // And a take being finished, found by another stream's piece arriving.
        rig.compute.with { $0.dictating = false }
        async let finishing = finish(rig, token: token, session: "LIVE")
        try await waitFor("the take is with the recognizer") { rig.compute.with { $0.jobs.count } == 2 }
        rig.compute.with { $0.dictating = true }
        began = Date()
        try await equal(try await chunk(rig, token: token, session: "OTHER", seq: 0).status, 503)
        let cut = try await finishing
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
        XCTAssertEqual(cut.status, 503)
        XCTAssertEqual(try code(cut), "busy")
        try await waitFor("everything was let go of") { rig.engine.computeJobs.isIdle && rig.engine.streams.count == 0 }
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 2)

        // `interactiveDictationBegan`, which the app calls the moment a dictation starts, stops
        // a stream's work by itself, before any piece arrives to find the dictation.
        rig.compute.with { $0.dictating = false }
        async let recognizing = chunk(rig, token: token, session: "ROOM", seq: 0, mode: "ambient")
        try await waitFor("the piece is with the recognizer") { rig.compute.with { $0.jobs.count } == 3 }
        began = Date()
        rig.engine.interactiveDictationBegan()
        let interrupted = try await recognizing
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
        XCTAssertEqual(interrupted.status, 503)
        XCTAssertEqual(try code(interrupted), "busy")
        try await waitFor("the slot came back") { rig.engine.computeJobs.isIdle }
        XCTAssertEqual(rig.compute.with { $0.cancellations }, 3)

        // Afterwards everything works as before.
        rig.compute.with { $0.delay = 0 }
        try await equal(try await chunk(rig, token: token, session: "AFTER", seq: 0).status, 200)
        try await equal(try await finish(rig, token: token, session: "AFTER").status, 200)
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
    }

    // MARK: - 14b. A dictation that begins while a piece or a finish is being answered

    /// Not dictating until the engine has asked `ask` times, and dictating from then on: a
    /// dictation that begins between one look and the next.
    private func beginDictating(_ rig: Rig, atAsk ask: Int) {
        rig.compute.with { state in
            state.dictating = false
            state.dictationAsks = 0
            state.dictatingFromAsk = ask
        }
    }

    private func endDictating(_ rig: Rig) {
        rig.compute.with { state in
            state.dictating = false
            state.dictationAsks = 0
            state.dictatingFromAsk = nil
        }
    }

    func testAQuietOrShortRoomPieceIsNotCountedOnceThisMacBeginsDictating() async throws {
        // An Ambient or meeting piece nobody spoke in, or one too short for a word, never goes
        // to the recognizer, so no compute slot is there to catch a dictation beginning. It is
        // asked about in the step that counts it instead. The looks, in order: when the piece
        // arrives (1), when its stream is found or started (2), when it is counted (3).
        let rig = makeRig(computeBusyWait: 5)
        let token = try await pair(rig)
        let busy = ["error": "Mac is busy dictating", "code": "busy"]
        let pieces: [(what: String, seconds: Double, isSpeech: Bool?)] = [
            ("nobody spoke", 1, false), ("too short for a word", 0.02, true), ("too short, and not said which", 0.02, nil),
        ]

        for mode in ["ambient", "meeting"] {
            // A stream with one piece counted, taken while this Mac had nothing else to do.
            let held = "HELD-\(mode)"
            try await equal(try await chunk(rig, token: token, session: held, seq: 0, mode: mode, isSpeech: false).status, 200)
            let before = try XCTUnwrap(rig.engine.streams.state(of: key(held)))
            XCTAssertEqual(before.lastSeq, 0)
            XCTAssertEqual(before.lastReply, PhoneSyncStreamStore.Reply(text: "", seconds: 1))

            for piece in pieces {
                for ask in [2, 3] {
                    let what = "\(mode), \(piece.what), dictating from look \(ask)"
                    // The next piece of that stream: `busy`, at once, and the stream is as it was.
                    beginDictating(rig, atAsk: ask)
                    let asked = Date()
                    let refused = try await chunk(
                        rig, token: token, session: held, seq: 1, mode: mode, seconds: piece.seconds, isSpeech: piece.isSpeech)
                    XCTAssertLessThan(Date().timeIntervalSince(asked), 1, what)
                    XCTAssertEqual(refused.status, 503, what)
                    XCTAssertEqual(try object(refused) as? [String: String], busy, what)
                    XCTAssertEqual(IPhoneWire.failure(status: refused.status, body: refused.body), "busy", what)
                    XCTAssertEqual(rig.compute.with { $0.dictationAsks }, ask, "\(what): found at that look, and nothing after it")
                    XCTAssertEqual(rig.engine.streams.state(of: key(held)), before, "\(what): the piece was not counted")

                    // The first piece of a new stream: `busy`, and no stream is left behind.
                    beginDictating(rig, atAsk: ask)
                    let fresh = try await chunk(
                        rig, token: token, session: "NEW-\(mode)", seq: 0, mode: mode, seconds: piece.seconds,
                        isSpeech: piece.isSpeech)
                    XCTAssertEqual(fresh.status, 503, what)
                    XCTAssertEqual(try object(fresh) as? [String: String], busy, what)
                    XCTAssertNil(rig.engine.streams.state(of: key("NEW-\(mode)")), what)
                    XCTAssertEqual(rig.engine.streams.count, 1, "\(what): only the stream from before")
                }
            }

            // A piece this Mac already has, sent again: not acknowledged by a Mac that is dictating.
            beginDictating(rig, atAsk: 3)
            let again = try await chunk(rig, token: token, session: held, seq: 0, mode: mode, isSpeech: false)
            XCTAssertEqual(again.status, 503, mode)
            XCTAssertEqual(try object(again) as? [String: String], busy, mode)
            XCTAssertEqual(rig.engine.streams.state(of: key(held)), before, mode)

            // The dictation ends: the piece that was turned away is counted under the number it had.
            endDictating(rig)
            for (index, piece) in pieces.enumerated() {
                let retried = try await chunk(
                    rig, token: token, session: held, seq: index + 1, mode: mode, seconds: piece.seconds,
                    isSpeech: piece.isSpeech)
                XCTAssertEqual(retried.status, 200, "\(mode), \(piece.what)")
                XCTAssertEqual(try object(retried)["text"] as? String, "", "\(mode), \(piece.what)")
                XCTAssertNil(try object(retried)["duplicate"], "\(mode), \(piece.what)")
            }
            XCTAssertEqual(rig.engine.streams.state(of: key(held))?.lastSeq, pieces.count)
            try await equal(try await cancel(rig, token: token, session: held).status, 200)
        }
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty }, "none of these pieces was the recognizer's to read")
        XCTAssertTrue(rig.engine.computeJobs.isIdle)
        XCTAssertEqual(rig.engine.streams.count, 0)
    }

    func testAStreamIsNotFinishedByAMacThatBeganDictating() async throws {
        // The end of a stream with nothing to recognize (an empty take, an Ambient or meeting
        // stream) takes no compute slot either. The looks, in order: when the stream is taken
        // out (1), and before the answer (2).
        let rig = makeRig(computeBusyWait: 5)
        let token = try await pair(rig)
        let busy = ["error": "Mac is busy dictating", "code": "busy"]
        let streams: [(what: String, mode: String, seconds: Double)] = [
            ("an empty take", "dictation", 0.02), ("an Ambient stream", "ambient", 1), ("a meeting", "meeting", 1),
        ]

        for stream in streams {
            func begin(_ session: String) async throws {
                endDictating(rig)
                try await equal(
                    try await chunk(
                        rig, token: token, session: session, seq: 0, mode: stream.mode, seconds: stream.seconds,
                        isSpeech: false
                    ).status, 200, stream.what)
                XCTAssertNotNil(rig.engine.streams.state(of: key(session)), stream.what)
            }

            // With nothing else going on it ends as it always did: 200, and nothing recognized.
            try await begin("QUIET")
            try await equal(try await finish(rig, token: token, session: "QUIET", mode: stream.mode).status, 200, stream.what)
            XCTAssertEqual(rig.engine.streams.count, 0, stream.what)

            for ask in [1, 2] {
                let what = "\(stream.what), dictating from look \(ask)"
                try await begin("RACED")
                beginDictating(rig, atAsk: ask)
                let asked = Date()
                let refused = try await finish(rig, token: token, session: "RACED", mode: stream.mode)
                XCTAssertLessThan(Date().timeIntervalSince(asked), 1, what)
                XCTAssertEqual(refused.status, 503, what)
                XCTAssertEqual(try object(refused) as? [String: String], busy, what)
                XCTAssertEqual(IPhoneWire.failure(status: refused.status, body: refused.body), "busy", what)
                XCTAssertEqual(rig.compute.with { $0.dictationAsks }, ask, "\(what): found at that look, and nothing after it")
                // The stream is gone whatever a finish says, and its audio with it.
                XCTAssertEqual(rig.engine.streams.count, 0, what)
                XCTAssertEqual(rig.engine.streams.bufferedSamples, 0, what)
                XCTAssertNil(rig.engine.streams.state(of: key("RACED")), what)
                endDictating(rig)
                try await equal(
                    try code(try await finish(rig, token: token, session: "RACED", mode: stream.mode)), "unknown_session", what)
            }
        }
        XCTAssertTrue(rig.compute.with { $0.jobs.isEmpty }, "there was nothing for the recognizer in any of them")

        // A take the recognizer did read: one more look before the answer, after the slot was
        // asked for (2), the job was let in (3) and the recognizer was done (4).
        endDictating(rig)
        try await equal(try await chunk(rig, token: token, session: "READ", seq: 0, isSpeech: false).status, 200)
        beginDictating(rig, atAsk: 5)
        let read = try await finish(rig, token: token, session: "READ")
        XCTAssertEqual(read.status, 503)
        XCTAssertEqual(try object(read) as? [String: String], busy)
        XCTAssertEqual(rig.compute.with { $0.dictationAsks }, 5, "found at the last look, not by the recognizer")
        XCTAssertEqual(rig.compute.with { $0.jobs.count }, 1)
        XCTAssertFalse(text(read).contains("thursday"), "what was said is not in a refusal")
        try await waitFor("everything was let go of") { rig.engine.computeJobs.isIdle && rig.engine.streams.count == 0 }
        XCTAssertEqual(rig.engine.streams.bufferedSamples, 0)

        // Afterwards everything works as before.
        endDictating(rig)
        try await equal(try await chunk(rig, token: token, session: "AFTER", seq: 0, isSpeech: false).status, 200)
        let after = try await finish(rig, token: token, session: "AFTER")
        XCTAssertEqual(after.status, 200)
        XCTAssertEqual(try object(after)["rawText"] as? String, "um ship it on thursday")
    }

    func testTheStreamStoreTakesNothingWhileThisMacDictates() throws {
        let store = PhoneSyncStreamStore(maxSessions: 2, idleTimeout: 45)
        let second = [Float](repeating: 0.5, count: 16_000)
        let take = key("TAKE")
        let room = key("ROOM")

        // No stream is started for a Mac that is dictating.
        guard case .dictating = store.open(take, mode: .dictation, unless: { true }) else { return XCTFail("opened") }
        XCTAssertEqual(store.count, 0)

        guard case .stream(let ticket) = store.open(take, mode: .dictation) else { return XCTFail("not opened") }
        guard case .added(let held, _, _) = store.append(take, token: ticket.token, seq: 0, samples: second) else {
            return XCTFail("not added")
        }
        guard case .stream(let roomTicket) = store.open(room, mode: .ambient) else { return XCTFail("not opened") }
        let said = PhoneSyncStreamStore.Reply(text: "hello", seconds: 1)
        XCTAssertEqual(store.record(room, token: roomTicket.token, seq: 0, reply: said), .kept)
        let roomHeld = try XCTUnwrap(store.state(of: room))

        // Nothing is added, counted or touched: not a new piece, and not one sent again.
        XCTAssertEqual(store.append(take, token: ticket.token, seq: 1, samples: second, unless: { true }), .dictating)
        XCTAssertEqual(store.append(take, token: ticket.token, seq: 0, samples: second, unless: { true }), .dictating)
        XCTAssertEqual(store.state(of: take), held)
        XCTAssertEqual(store.bufferedSamples, 16_000)
        let later = PhoneSyncStreamStore.Reply(text: "later", seconds: 2)
        XCTAssertEqual(store.record(room, token: roomTicket.token, seq: 1, reply: later, unless: { true }), .dictating)
        XCTAssertEqual(store.state(of: room), roomHeld)
        guard case .dictating = store.open(take, mode: .dictation, unless: { true }) else { return XCTFail("opened") }
        XCTAssertFalse(store.mayAnswer(unless: { true }))
        XCTAssertTrue(store.mayAnswer(unless: { false }))
        // A stream that is gone is told so only by a Mac that is not dictating.
        XCTAssertEqual(store.record(room, token: UUID(), seq: 1, reply: later), .gone)
        XCTAssertEqual(store.record(room, token: UUID(), seq: 1, reply: later, unless: { true }), .dictating)

        // The look and the step are one: while this Mac is being asked, nothing else gets at a
        // stream, so no dictation is answered for after the look and before the step.
        let got = DispatchSemaphore(value: 0)
        var waitedOut = false
        let appended = store.append(take, token: ticket.token, seq: 1, samples: second, unless: {
            DispatchQueue.global().async {
                _ = store.count
                got.signal()
            }
            waitedOut = got.wait(timeout: .now() + 0.3) == .timedOut
            return false
        })
        XCTAssertTrue(waitedOut, "another caller got at the store during the look")
        XCTAssertEqual(got.wait(timeout: .now() + 5), .success, "and gets at it afterwards")
        guard case .added(let grown, _, _) = appended else { return XCTFail("not added") }
        XCTAssertEqual(grown.bufferedSamples, 32_000)

        // The end of a stream: dropped where it is, audio and all, and its job handed back.
        let job = UUID()
        XCTAssertTrue(store.beginWork(take, token: ticket.token, job: job))
        guard case .dictating(let running) = store.take(take, mode: .dictation, unless: { true }) else {
            return XCTFail("taken")
        }
        XCTAssertEqual(running, job)
        XCTAssertNil(store.state(of: take))
        XCTAssertEqual(store.bufferedSamples, 0)
        XCTAssertEqual(store.count, 1, "its place is free at once: nothing is being finished")
        // Whatever kind the finish said it was, and whether or not there was a stream.
        guard case .dictating(let none) = store.take(room, mode: .dictation, unless: { true }) else {
            return XCTFail("taken")
        }
        XCTAssertNil(none)
        XCTAssertEqual(store.count, 0)
        guard case .dictating = store.take(key("NONE"), mode: .meeting, unless: { true }) else { return XCTFail("taken") }
        guard case .missing = store.take(key("NONE"), mode: .meeting) else { return XCTFail("found") }
    }

    // MARK: - 15. The query the iPhone writes

    func testRemoteStatusTakesTheQueryTheIPhoneWrites() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        rig.session.with { $0.session = PhoneSyncRemoteSession(mode: .meeting, vaultLocked: false) }
        func asked() -> [String] {
            rig.session.with { state in
                defer { state.recapsAsked = [] }
                return state.recapsAsked
            }
        }

        // `YapRemoteMacAPI.statusRequest(windowMinutes: 15, includeCatchUp: true)`, to the letter.
        XCTAssertEqual(
            IPhoneWire.statusTarget(windowMinutes: 15, includeCatchUp: true),
            "/v1/remote/status?windowMinutes=15&includeCatchUp=true")
        let whole = try await status(rig, token: token, query: "windowMinutes=15&includeCatchUp=true")
        XCTAssertEqual(whole.status, 200)
        let json = try object(whole)
        XCTAssertEqual(json["catchUpWindowMinutes"] as? Int, 15, "fifteen minutes, not the five it used to fall back to")
        XCTAssertEqual(
            json["catchUpBullets"] as? [String],
            ["15m · The beta ships Thursday.", "15m · Raj owns the launch checklist.", "15m · Pricing is still open."],
            "the whole Catch-Up of those fifteen minutes")
        XCTAssertEqual(json["recentLine"] as? String, "Let's ship the beta on Thursday.")
        XCTAssertEqual(asked(), ["full-15"], "the whole Catch-Up ran, once, and the live session was not read instead")

        // Every window the iPhone may name, with and without Catch-Up, under either name.
        for name in ["windowMinutes", "window"] {
            for minutes in [5, 10, 15] {
                let full = try object(try await status(rig, token: token, query: "\(name)=\(minutes)&includeCatchUp=true"))
                XCTAssertEqual(full["catchUpWindowMinutes"] as? Int, minutes, name)
                XCTAssertEqual((full["catchUpBullets"] as? [String])?.first, "\(minutes)m · The beta ships Thursday.", name)
                XCTAssertEqual(asked(), ["full-\(minutes)"], name)
                let plain = try object(try await status(rig, token: token, query: "\(name)=\(minutes)&includeCatchUp=false"))
                XCTAssertEqual(plain["catchUpWindowMinutes"] as? Int, minutes, name)
                XCTAssertEqual(asked(), ["live-\(minutes)"], "\(name): false is a plain status")
            }
        }
        // Both names, saying the same: taken. In either order.
        for query in ["windowMinutes=10&window=10", "window=10&windowMinutes=10&includeCatchUp=yes"] {
            let both = try await status(rig, token: token, query: query)
            XCTAssertEqual(both.status, 200, query)
            XCTAssertEqual(try object(both)["catchUpWindowMinutes"] as? Int, 10, query)
        }
        _ = asked()
        // Neither: five minutes.
        try await equal(try object(try await status(rig, token: token, query: "includeCatchUp=true"))["catchUpWindowMinutes"] as? Int, 5)
        XCTAssertEqual(asked(), ["full-5"])
        try await equal(try object(try await status(rig, token: token))["catchUpWindowMinutes"] as? Int, 5)
        XCTAssertEqual(asked(), ["live-5"])

        // The switch, however it is spelled.
        for on in ["true", "TRUE", "True", "1", "yes", "YES"] {
            try await equal(try await status(rig, token: token, query: "windowMinutes=10&includeCatchUp=\(on)").status, 200, on)
            XCTAssertEqual(asked(), ["full-10"], on)
        }
        for off in ["false", "FALSE", "0", "no", "No"] {
            try await equal(try await status(rig, token: token, query: "windowMinutes=10&includeCatchUp=\(off)").status, 200, off)
            XCTAssertEqual(asked(), ["live-10"], off)
        }

        // The two names disagreeing, or either of them naming no window: 400, and nothing read.
        let badWindows = [
            "windowMinutes=5&window=15", "window=15&windowMinutes=5", "windowMinutes=10&window=7", "windowMinutes=7&window=10",
            "windowMinutes=7", "windowMinutes=0", "windowMinutes=-5", "windowMinutes=abc", "windowMinutes=", "windowMinutes=150",
            "windowMinutes=5.0", "windowMinutes=1", "windowMinutes=120", "window=7", "windowMinutes=15&window=",
            "windowMinutes=5&window=15&includeCatchUp=true",
        ]
        for bad in badWindows {
            let refused = try await status(rig, token: token, query: bad)
            XCTAssertEqual(refused.status, 400, bad)
            XCTAssertEqual(try object(refused) as? [String: String], ["error": "windowMinutes must be 5, 10 or 15"], bad)
        }
        for bad in ["includeCatchUp=maybe", "includeCatchUp=", "includeCatchUp=2", "windowMinutes=15&includeCatchUp=on"] {
            let refused = try await status(rig, token: token, query: bad)
            XCTAssertEqual(refused.status, 400, bad)
            XCTAssertEqual(try object(refused) as? [String: String], ["error": "includeCatchUp must be true or false"], bad)
        }
        XCTAssertEqual(asked(), [], "a request that was refused read nothing")

        // Over the wire, through the real parser, read the way the iPhone reads it.
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }
        let sent = try await raw("GET", IPhoneWire.statusTarget(windowMinutes: 15, includeCatchUp: true), port: port, token: token)
        XCTAssertEqual(sent.status, 200)
        let read = try JSONDecoder().decode(IPhoneWire.Status.self, from: sent.body)
        XCTAssertEqual(read.catchUpWindowMinutes, 15)
        XCTAssertEqual(read.catchUpBullets.count, 3)
        XCTAssertEqual(read.catchUpBullets.first, "15m · The beta ships Thursday.")
        XCTAssertEqual(read.mode, "meeting")
        XCTAssertEqual(read.macId, Self.macId)
        XCTAssertFalse(read.vaultLocked)
        XCTAssertEqual(read.recentLine, "Let's ship the beta on Thursday.")
        XCTAssertEqual(asked(), ["full-15"])
        let polled = try await raw("GET", IPhoneWire.statusTarget(), port: port, token: token)
        XCTAssertEqual(polled.status, 200)
        XCTAssertEqual(try JSONDecoder().decode(IPhoneWire.Status.self, from: polled.body).catchUpWindowMinutes, 5)
        XCTAssertEqual(asked(), ["live-5"], "includeCatchUp=false is the plain status the iPhone polls for")
        let disagreeing = try await raw("GET", "/v1/remote/status?windowMinutes=5&window=15", port: port, token: token)
        XCTAssertEqual(disagreeing.status, 400)

        // The action the iPhone sends for Catch-Up, as its encoder writes it.
        let action = try await raw(
            "POST", PhoneSyncRemoteRoute.action, port: port, token: token,
            body: try IPhoneWire.body(IPhoneWire.ActionRequest(action: "catchUp", windowMinutes: 15)))
        XCTAssertEqual(action.status, 200)
        let answer = try JSONDecoder().decode(IPhoneWire.ActionResponse.self, from: action.body)
        XCTAssertTrue(answer.ok)
        XCTAssertEqual(answer.status?.catchUpWindowMinutes, 15)
        XCTAssertEqual(answer.status?.catchUpBullets.count, 3)
        let marked = try await raw(
            "POST", PhoneSyncRemoteRoute.action, port: port, token: token,
            body: try IPhoneWire.body(IPhoneWire.ActionRequest(action: "markMoment", windowMinutes: nil)))
        XCTAssertEqual(try JSONDecoder().decode(IPhoneWire.ActionResponse.self, from: marked.body).status?.markCount, 1)
    }

    // MARK: - 16. What a finished take says about polish

    func testFinishSaysWhetherPolishRanTheWayTheIPhoneReadsIt() async throws {
        let rig = makeRig()
        let token = try await pair(rig)
        let always: Set<String> = ["sessionId", "rawText", "polishedText", "modelUsed", "elapsedMs", "audioSeconds", "polishApplied"]
        func take(_ session: String, _ extra: [String: Any] = [:], seconds: Double = 1) async throws -> PhoneSyncHTTPResponse {
            try await equal(try await chunk(rig, token: token, session: session, seq: 0, seconds: seconds, isSpeech: false).status, 200)
            let done = try await finish(rig, token: token, session: session, extra)
            XCTAssertEqual(done.status, 200, text(done))
            let keys = Set(try object(done).keys)
            XCTAssertEqual(keys.subtracting(["timingsMs"]), always, "every key is there, as a value or as null")
            return done
        }

        // applyPolish false: the recognizer's words, and no polished text at all.
        let unpolished = try await take("RAW", ["applyPolish": false])
        var json = try object(unpolished)
        XCTAssertEqual(json["rawText"] as? String, "um ship it on thursday")
        XCTAssertTrue(json["polishedText"] is NSNull, "null, never the recognizer's words over again")
        XCTAssertEqual(json["polishApplied"] as? Bool, false)
        XCTAssertEqual(json["modelUsed"] as? String, "Parakeet v3")
        XCTAssertTrue(text(unpolished).contains("\"polishedText\":null"), text(unpolished))
        XCTAssertTrue(try XCTUnwrap(rig.compute.with { $0.jobs.last }).options.recognizeOnly)
        var read = try JSONDecoder().decode(IPhoneWire.FinishResponse.self, from: unpolished.body)
        XCTAssertNil(read.polishedText)
        XCTAssertFalse(read.polishApplied, "the iPhone knows polish did not run")
        XCTAssertEqual(read.finalText, "um ship it on thursday")
        XCTAssertEqual(read.modelUsed, "Parakeet v3")
        XCTAssertNotNil(read.elapsedMs)

        // applyPolish true, and the LLM changed the text: the polished text, and both models.
        let polished = try await take("POLISHED", ["applyPolish": true])
        json = try object(polished)
        XCTAssertEqual(json["rawText"] as? String, "um ship it on thursday")
        XCTAssertEqual(json["polishedText"] as? String, "Ship it on Thursday.")
        XCTAssertEqual(json["polishApplied"] as? Bool, true)
        XCTAssertEqual(json["modelUsed"] as? String, "Parakeet v3 + Gemma 4 E2B (MLX)")
        XCTAssertTrue(try XCTUnwrap(rig.compute.with { $0.jobs.last }).options.wantsPolish)
        read = try JSONDecoder().decode(IPhoneWire.FinishResponse.self, from: polished.body)
        XCTAssertEqual(read.polishedText, "Ship it on Thursday.")
        XCTAssertTrue(read.polishApplied)
        XCTAssertEqual(read.finalText, "Ship it on Thursday.")
        XCTAssertEqual(read.sessionId, "POLISHED")
        // Left out, polish is asked for, as the iPhone's own default is.
        let byDefault = try object(try await take("DEFAULT"))
        XCTAssertEqual(byDefault["polishedText"] as? String, "Ship it on Thursday.")
        XCTAssertEqual(byDefault["polishApplied"] as? Bool, true)

        // applyPolish true, and polish did not run (it is off on this Mac, or left the text as it
        // was): no polished text, though the pipeline has a text of its own to offer.
        rig.compute.with { $0.polishApplied = false }
        let untouched = try await take("UNTOUCHED", ["applyPolish": true])
        json = try object(untouched)
        XCTAssertEqual(json["rawText"] as? String, "um ship it on thursday")
        XCTAssertTrue(json["polishedText"] is NSNull, "not the formatter's text passed off as polish")
        XCTAssertEqual(json["polishApplied"] as? Bool, false)
        XCTAssertEqual(json["modelUsed"] as? String, "Parakeet v3", "the LLM had no word in it")
        read = try JSONDecoder().decode(IPhoneWire.FinishResponse.self, from: untouched.body)
        XCTAssertFalse(read.polishApplied)
        XCTAssertEqual(read.finalText, "um ship it on thursday")
        rig.compute.with { $0.polishApplied = true }

        // A take with nothing in it: no text, no polish, and no model, which is null and not "".
        let empty = try await take("EMPTY", seconds: 0.02)
        json = try object(empty)
        XCTAssertEqual(json["rawText"] as? String, "")
        XCTAssertTrue(json["polishedText"] is NSNull)
        XCTAssertTrue(json["modelUsed"] is NSNull)
        XCTAssertFalse(text(empty).contains("\"modelUsed\":\"\""), text(empty))
        read = try JSONDecoder().decode(IPhoneWire.FinishResponse.self, from: empty.body)
        XCTAssertEqual(read.rawText, "")
        XCTAssertNil(read.modelUsed)
        XCTAssertFalse(read.polishApplied)

        // The rule in one place.
        func made(_ output: PhoneSyncTranscribeOutput?, applyPolish: Bool) -> PhoneSyncStreamFinishResponse {
            PhoneSyncStreamFinishResponse.make(
                sessionId: "S", output: output, applyPolish: applyPolish, elapsedMs: 12, audioSeconds: 1)
        }
        let ran = PhoneSyncTranscribeOutput(
            rawText: "um hi", formattedText: "Hi.", asrModel: "Parakeet v3", llmModel: "Gemma", polishApplied: true)
        var idle = ran
        idle.polishApplied = false
        XCTAssertEqual(made(ran, applyPolish: true).polishedText, "Hi.")
        XCTAssertEqual(made(ran, applyPolish: true).modelUsed, "Parakeet v3 + Gemma")
        XCTAssertTrue(made(ran, applyPolish: true).polishApplied)
        for (output, applyPolish) in [(ran, false), (idle, true), (idle, false)] {
            let reply = made(output, applyPolish: applyPolish)
            XCTAssertNil(reply.polishedText)
            XCTAssertFalse(reply.polishApplied)
            XCTAssertEqual(reply.modelUsed, "Parakeet v3")
            XCTAssertEqual(reply.rawText, "um hi")
        }
        XCTAssertNil(made(nil, applyPolish: true).modelUsed)
        XCTAssertNil(made(PhoneSyncTranscribeOutput(rawText: "hi", formattedText: "hi", asrModel: ""), applyPolish: true).modelUsed)

        // A whole dictation over the wire, every body written and every answer read as Yap on
        // iPhone does: `pcm16k`, a whole-number `sampleRate`, `isSpeech` always there.
        let (server, port) = try await startServer(rig.engine)
        defer { server.stop() }
        rig.compute.with { $0.script = ["um ship", "um ship it on thursday", "um ship it on thursday"] }
        for (name, applyPolish) in [("WIRE-POLISHED", true), ("WIRE-RAW", false)] {
            let piece = IPhoneWire.ChunkRequest(sessionId: name, seq: 0, audioBase64: pcm(seconds: 1).base64EncodedString())
            let sent = try await raw(
                "POST", PhoneSyncComputeRoute.streamChunk, port: port, token: token, body: try IPhoneWire.body(piece))
            XCTAssertEqual(sent.status, 200, String(decoding: sent.body, as: UTF8.self))
            let taken = try JSONDecoder().decode(IPhoneWire.ChunkResponse.self, from: sent.body)
            XCTAssertEqual(taken.sessionId, name)
            XCTAssertEqual(taken.seq, 0)
            XCTAssertEqual(taken.acceptedBytes, 32_000)
            XCTAssertEqual(taken.bufferedSeconds, 1)
            let ended = try await raw(
                "POST", PhoneSyncComputeRoute.streamFinish, port: port, token: token,
                body: try IPhoneWire.body(IPhoneWire.FinishRequest(sessionId: name, applyPolish: applyPolish)))
            XCTAssertEqual(ended.status, 200, String(decoding: ended.body, as: UTF8.self))
            let finished = try JSONDecoder().decode(IPhoneWire.FinishResponse.self, from: ended.body)
            XCTAssertEqual(finished.sessionId, name)
            XCTAssertEqual(finished.rawText, "um ship it on thursday")
            XCTAssertEqual(finished.polishApplied, applyPolish, name)
            XCTAssertEqual(finished.polishedText, applyPolish ? "Ship it on Thursday." : nil, name)
            XCTAssertEqual(finished.finalText, applyPolish ? "Ship it on Thursday." : "um ship it on thursday", name)
            XCTAssertEqual(finished.modelUsed, applyPolish ? "Parakeet v3 + Gemma 4 E2B (MLX)" : "Parakeet v3", name)
            rig.compute.with { $0.script = ["um ship", "um ship it on thursday"] }
        }
        // A stream it lets go of, and a Mac that is dictating, as the iPhone reads them.
        _ = try await raw(
            "POST", PhoneSyncComputeRoute.streamChunk, port: port, token: token,
            body: try IPhoneWire.body(IPhoneWire.ChunkRequest(
                sessionId: "WIRE-DROPPED", seq: 0, audioBase64: pcm(seconds: 1).base64EncodedString(), isSpeech: false)))
        let cancelled = try await raw(
            "POST", PhoneSyncComputeRoute.streamCancel, port: port, token: token,
            body: try IPhoneWire.body(IPhoneWire.CancelRequest(sessionId: "WIRE-DROPPED")))
        XCTAssertEqual(cancelled.status, 200)
        XCTAssertEqual(rig.engine.streams.count, 0)
        rig.compute.with { $0.dictating = true }
        let turnedAway = try await raw(
            "POST", PhoneSyncComputeRoute.streamChunk, port: port, token: token,
            body: try IPhoneWire.body(IPhoneWire.ChunkRequest(
                sessionId: "WIRE-BUSY", seq: 0, audioBase64: pcm(seconds: 1).base64EncodedString())))
        XCTAssertEqual(turnedAway.status, 503)
        XCTAssertEqual(IPhoneWire.failure(status: turnedAway.status, body: turnedAway.body), "busy")
        XCTAssertEqual(rig.engine.streams.count, 0)
    }

    // MARK: - 17. This Mac's identifier

    func testThisMacsIdentifierIsAlwaysAHashAndStaysTheSame() throws {
        let seedURL = tmp.appendingPathComponent("support/phone-sync-mac-id-seed")
        func isHashed(_ id: String) -> Bool {
            // `PhoneSyncText.stableID` marks what it makes as a version 5 UUID.
            guard let uuid = UUID(uuidString: id), id == id.uppercased() else { return false }
            return uuid.uuid.6 >> 4 == 5 && uuid.uuid.8 >> 6 == 2
        }

        // A Mac that says which one it is: a hash of that, and nothing is kept on disk for it.
        let hardware = "A1B2C3D4-0000-4111-8222-333344445555"
        let usual = PhoneSyncNetwork.macID(hostUUID: hardware, seedURL: seedURL)
        XCTAssertEqual(usual, PhoneSyncText.stableID("yap.mac.v1", hardware))
        XCTAssertNotEqual(usual, hardware, "not the hardware's own identifier")
        XCTAssertTrue(isHashed(usual))
        XCTAssertFalse(FileManager.default.fileExists(atPath: seedURL.path))
        XCTAssertTrue(isHashed(PhoneSyncNetwork.macID), PhoneSyncNetwork.macID)
        XCTAssertEqual(PhoneSyncNetwork.macID, PhoneSyncNetwork.macID)

        // One that cannot: a seed is made once and kept, and the identifier is a hash of it,
        // the same every time Yap runs here.
        let first = PhoneSyncNetwork.macID(hostUUID: nil, seedURL: seedURL)
        XCTAssertTrue(isHashed(first), first)
        let seed = try String(contentsOf: seedURL, encoding: .utf8)
        XCTAssertEqual(seed.count, 64)
        XCTAssertTrue(seed.allSatisfy { $0.isHexDigit })
        XCTAssertEqual(first, PhoneSyncText.stableID("yap.mac.v1", seed), "the same function, over the seed")
        XCTAssertNotEqual(first, seed)
        XCTAssertFalse(first.lowercased().contains(seed.prefix(8)), "the seed itself is not what an iPhone hears")
        for _ in 0..<3 {
            XCTAssertEqual(PhoneSyncNetwork.macID(hostUUID: nil, seedURL: seedURL), first, "the next launch")
        }
        XCTAssertEqual(try String(contentsOf: seedURL, encoding: .utf8), seed, "the seed is made once")
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: seedURL.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o077, 0, "this user's alone")
        XCTAssertNotEqual(first, usual)
        // Another Mac, with a seed of its own, is another Mac.
        let other = PhoneSyncNetwork.macID(hostUUID: nil, seedURL: tmp.appendingPathComponent("elsewhere/seed"))
        XCTAssertTrue(isHashed(other))
        XCTAssertNotEqual(other, first)

        // A seed that is not one (cut short, or something else's file) is replaced, once.
        for junk in ["", "not a seed", String(seed.prefix(40)), seed.uppercased(), String(repeating: "z", count: 64)] {
            try Data(junk.utf8).write(to: seedURL)
            let renewed = PhoneSyncNetwork.macID(hostUUID: nil, seedURL: seedURL)
            XCTAssertTrue(isHashed(renewed), junk)
            XCTAssertNotEqual(renewed, first, junk)
            XCTAssertEqual(PhoneSyncNetwork.macID(hostUUID: nil, seedURL: seedURL), renewed, "\(junk): stable again")
            XCTAssertEqual(try String(contentsOf: seedURL, encoding: .utf8).count, 64, junk)
        }
        // Kept with a newline after it, as an editor leaves a file: still the seed.
        try Data("\(seed)\n".utf8).write(to: seedURL)
        XCTAssertEqual(PhoneSyncNetwork.macID(hostUUID: nil, seedURL: seedURL), first)

        // Nowhere to keep a seed: still a hash, for as long as Yap runs.
        let blocked = tmp.appendingPathComponent("a-file")
        try Data("x".utf8).write(to: blocked)
        let unkept = PhoneSyncNetwork.macID(hostUUID: nil, seedURL: blocked.appendingPathComponent("seed"))
        XCTAssertTrue(isHashed(unkept), unkept)
        XCTAssertNotNil(PhoneSyncNetwork.hostUUID(), "this Mac says which one it is")
    }

    func testThisMacsSeedIsMadeOnceHoweverManyAskAndIsThisUsersAlone() throws {
        let manager = FileManager.default
        func mode(_ url: URL) throws -> Int {
            try XCTUnwrap(manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber).intValue
        }
        /// What `count` callers asking in the same instant are each told.
        func askedAtOnce(_ count: Int, seedURL: URL) -> [String] {
            let lock = NSLock()
            var ids: [String] = []
            DispatchQueue.concurrentPerform(iterations: count) { _ in
                let id = PhoneSyncNetwork.macID(hostUUID: nil, seedURL: seedURL)
                lock.lock()
                ids.append(id)
                lock.unlock()
            }
            return ids
        }

        // No seed yet, and many ask at once: one seed is made, and everyone is told the same.
        for round in 0..<12 {
            let seedURL = tmp.appendingPathComponent("at-once-\(round)/phone-sync-mac-id-seed")
            let ids = askedAtOnce(32, seedURL: seedURL)
            XCTAssertEqual(ids.count, 32)
            XCTAssertEqual(Set(ids).count, 1, "round \(round): this Mac was named more than once")
            let seed = try String(contentsOf: seedURL, encoding: .utf8)
            XCTAssertEqual(seed.count, 64)
            XCTAssertEqual(ids.first, PhoneSyncText.stableID("yap.mac.v1", seed), "the one that was kept")
            XCTAssertEqual(try mode(seedURL), 0o600)
            XCTAssertEqual(PhoneSyncNetwork.macID(hostUUID: nil, seedURL: seedURL), ids.first, "and the next launch")
        }

        // Nowhere to keep a seed: still one Mac, for as long as Yap runs.
        let blocked = tmp.appendingPathComponent("a-file")
        try Data("x".utf8).write(to: blocked)
        let unkeptURL = blocked.appendingPathComponent("seed")
        let unkept = askedAtOnce(32, seedURL: unkeptURL)
        XCTAssertEqual(Set(unkept).count, 1)
        XCTAssertEqual(PhoneSyncNetwork.macID(hostUUID: nil, seedURL: unkeptURL), unkept.first)
        XCTAssertFalse(manager.fileExists(atPath: unkeptURL.path))
        // Once there is somewhere to keep it, that same seed is what is kept.
        try manager.removeItem(at: blocked)
        XCTAssertEqual(PhoneSyncNetwork.macID(hostUUID: nil, seedURL: unkeptURL), unkept.first)
        let late = try String(contentsOf: unkeptURL, encoding: .utf8)
        XCTAssertEqual(PhoneSyncText.stableID("yap.mac.v1", late), unkept.first)
        XCTAssertEqual(try mode(unkeptURL), 0o600)

        // A seed kept with more allowed than this user reading it: put right, and still the seed.
        let seed = String(repeating: "0a1b2c3d", count: 8)
        for loose in [0o644, 0o664, 0o666, 0o640, 0o604, 0o400, 0o700] {
            let seedURL = tmp.appendingPathComponent("loose-\(String(loose, radix: 8))/phone-sync-mac-id-seed")
            try manager.createDirectory(at: seedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(seed.utf8).write(to: seedURL)
            try manager.setAttributes([.posixPermissions: loose], ofItemAtPath: seedURL.path)
            XCTAssertEqual(try mode(seedURL), loose, "as it was left")
            let id = PhoneSyncNetwork.macID(hostUUID: nil, seedURL: seedURL)
            let what = "0o\(String(loose, radix: 8))"
            XCTAssertEqual(id, PhoneSyncText.stableID("yap.mac.v1", seed), "\(what): the same Mac as before")
            XCTAssertEqual(try mode(seedURL), 0o600, what)
            XCTAssertEqual(try String(contentsOf: seedURL, encoding: .utf8), seed, "\(what): the seed was not made again")
            XCTAssertEqual(PhoneSyncNetwork.macID(hostUUID: nil, seedURL: seedURL), id, what)
            XCTAssertEqual(try mode(seedURL), 0o600, what)
        }
        // And many asking at once of a seed kept loosely: the same Mac, told to everyone.
        let sharedURL = tmp.appendingPathComponent("loose-at-once/phone-sync-mac-id-seed")
        try manager.createDirectory(at: sharedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(seed.utf8).write(to: sharedURL)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sharedURL.path)
        XCTAssertEqual(Set(askedAtOnce(32, seedURL: sharedURL)), [PhoneSyncText.stableID("yap.mac.v1", seed)])
        XCTAssertEqual(try mode(sharedURL), 0o600)
    }
}

// MARK: - Yap on iPhone

/// What Yap on iPhone writes and reads for these endpoints, copied from `YapRemoteMacAPI.swift`
/// and `YapRemoteMacModels.swift` in `ios/YapCore` (branch `raj/ios-build8-remote-stream-changelog`):
/// the request target, the bodies its encoder makes, and the decoders its answers go through.
/// A reply this Mac writes has to read here the way it reads there.
private enum IPhoneWire {
    /// `YapRemoteMacAPI.statusRequest(token:windowMinutes:includeCatchUp:)`.
    static func statusTarget(windowMinutes: Int = 5, includeCatchUp: Bool = false) -> String {
        let query = "windowMinutes=\(min(120, max(1, windowMinutes)))&includeCatchUp=\(includeCatchUp ? "true" : "false")"
        return "/v1/remote/status?\(query)"
    }

    /// `YapRemoteMacAPI.encodedBody(_:)`.
    static func body<Body: Encodable>(_ body: Body) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(body)
    }

    /// `YapRemoteMacActionRequest`.
    struct ActionRequest: Encodable {
        var action: String
        var windowMinutes: Int?
    }

    /// `YapComputeStreamChunkRequest`, with its defaults.
    struct ChunkRequest: Encodable {
        var sessionId: String
        var seq: Int
        var mode = "dictation"
        var format = "pcm16k"
        var sampleRate = 16_000
        var audioBase64: String
        var isSpeech = true
    }

    /// `YapComputeStreamFinishRequest`.
    struct FinishRequest: Encodable {
        var sessionId: String
        var mode = "dictation"
        var applyPolish = true
        var language: String?
    }

    /// `YapComputeStreamCancelRequest`.
    struct CancelRequest: Encodable {
        var sessionId: String
    }

    /// `YapComputeStreamWire.wholeMilliseconds`.
    static func wholeMilliseconds<Key: CodingKey>(_ c: KeyedDecodingContainer<Key>, _ key: Key) -> Int? {
        if let whole = try? c.decodeIfPresent(Int.self, forKey: key) { return whole }
        if let fraction = try? c.decodeIfPresent(Double.self, forKey: key), fraction.isFinite {
            return Int(fraction.rounded())
        }
        return nil
    }

    /// `YapComputeStreamChunkResponse`.
    struct ChunkResponse: Decodable {
        var sessionId: String
        var seq: Int
        var partialText: String?
        var text: String?
        var acceptedBytes: Int
        var bufferedSeconds: Double
        var durationSeconds: Double
        var elapsedMs: Int

        private enum CodingKeys: String, CodingKey {
            case sessionId, seq, partialText, text, acceptedBytes, bufferedSeconds, durationSeconds, elapsedMs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sessionId = try c.decode(String.self, forKey: .sessionId)
            seq = try c.decode(Int.self, forKey: .seq)
            partialText = try? c.decodeIfPresent(String.self, forKey: .partialText)
            text = try? c.decodeIfPresent(String.self, forKey: .text)
            acceptedBytes = (try? c.decodeIfPresent(Int.self, forKey: .acceptedBytes)) ?? 0
            bufferedSeconds = (try? c.decodeIfPresent(Double.self, forKey: .bufferedSeconds)) ?? 0
            durationSeconds = (try? c.decodeIfPresent(Double.self, forKey: .durationSeconds)) ?? 0
            elapsedMs = IPhoneWire.wholeMilliseconds(c, .elapsedMs) ?? 0
        }
    }

    /// `YapComputeStreamFinishResponse`: `polishedText`, `modelUsed` and `elapsedMs` may be
    /// missing or null, and whether polish ran is read from `polishedText` alone.
    struct FinishResponse: Decodable {
        var sessionId: String
        var rawText: String
        var polishedText: String?
        var modelUsed: String?
        var elapsedMs: Int?

        private enum CodingKeys: String, CodingKey {
            case sessionId, rawText, polishedText, modelUsed, elapsedMs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let raw = try c.decodeIfPresent(String.self, forKey: .rawText)
            let polished = try? c.decodeIfPresent(String.self, forKey: .polishedText)
            guard raw != nil || polished != nil else {
                throw DecodingError.keyNotFound(
                    CodingKeys.rawText,
                    DecodingError.Context(codingPath: c.codingPath, debugDescription: "no text in the answer"))
            }
            sessionId = (try? c.decodeIfPresent(String.self, forKey: .sessionId)) ?? ""
            rawText = raw ?? polished ?? ""
            polishedText = polished
            modelUsed = try? c.decodeIfPresent(String.self, forKey: .modelUsed)
            elapsedMs = IPhoneWire.wholeMilliseconds(c, .elapsedMs)
        }

        var polishApplied: Bool {
            !(polishedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }

        var finalText: String {
            polishApplied ? (polishedText ?? rawText) : rawText
        }
    }

    /// `YapRemoteMacStatus`, as it is read with Privacy Lock off: one missing or malformed
    /// field costs that field, and a locked vault's words are not read at all.
    struct Status: Decodable {
        var macId: String
        var macName: String
        var mode: String
        var isPaused: Bool
        var startedAt: Double?
        var markCount: Int
        var vaultLocked: Bool
        var recentLine: String?
        var catchUpWindowMinutes: Int?
        var catchUpBullets: [String]
        var updatedAt: Double

        private enum CodingKeys: String, CodingKey {
            case macId, macName, mode, isPaused, startedAt, markCount, vaultLocked, recentLine
            case catchUpWindowMinutes, catchUpBullets, updatedAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            vaultLocked = (try? c.decodeIfPresent(Bool.self, forKey: .vaultLocked)) ?? false
            macId = (try? c.decodeIfPresent(String.self, forKey: .macId)) ?? ""
            macName = (try? c.decodeIfPresent(String.self, forKey: .macName)) ?? ""
            mode = (try? c.decodeIfPresent(String.self, forKey: .mode)) ?? "idle"
            isPaused = (try? c.decodeIfPresent(Bool.self, forKey: .isPaused)) ?? false
            startedAt = try? c.decodeIfPresent(Double.self, forKey: .startedAt)
            markCount = (try? c.decodeIfPresent(Int.self, forKey: .markCount)) ?? 0
            recentLine = vaultLocked ? nil : (try? c.decodeIfPresent(String.self, forKey: .recentLine))
            catchUpWindowMinutes = try? c.decodeIfPresent(Int.self, forKey: .catchUpWindowMinutes)
            catchUpBullets = vaultLocked ? [] : ((try? c.decodeIfPresent([String].self, forKey: .catchUpBullets)) ?? [])
            updatedAt = (try? c.decodeIfPresent(Double.self, forKey: .updatedAt)) ?? 0
        }
    }

    /// `YapRemoteMacActionResponse`.
    struct ActionResponse: Decodable {
        var ok: Bool
        var message: String?
        var status: Status?

        private enum CodingKeys: String, CodingKey {
            case ok, message, status
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ok = try c.decode(Bool.self, forKey: .ok)
            message = try? c.decodeIfPresent(String.self, forKey: .message)
            status = try? c.decodeIfPresent(Status.self, forKey: .status)
        }
    }

    /// `YapMacComputeAPI.failure(for:)`, by the name of the failure. Nil for an answer worth reading.
    static func failure(status: Int, body: Data) -> String? {
        guard !(200..<300).contains(status) else { return nil }
        let code = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["code"] as? String
        switch (status, code?.lowercased()) {
        case (_, "disabled"): return "disabled"
        case (_, "busy"): return "busy"
        case (503, "unavailable"): return "unavailable"
        case (401, _): return "unauthorized"
        case (403, _): return "disabled"
        case (503, _), (429, _): return "busy"
        case (404, _), (405, _), (501, _): return "unsupported"
        case (408, _), (504, _): return "timeout"
        default: return "server"
        }
    }
}
