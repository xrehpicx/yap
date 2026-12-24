import Foundation

// The rest of what this Mac can do for a paired iPhone: voice isolation, mood ribbons, meeting
// intelligence, archive search, voiceprint sync, cover art, hooks and agent panels.
//
// `PhoneSyncParityHandler.respond(to:device:)` answers all eight endpoints. The engine hands it a
// request with the paired iPhone its token belongs to, the way it does for `/v1/media`. Every
// request goes through the same checks in the same order: no web page, a known path, POST, a
// paired iPhone, a body within its limit, then the gate. The gate is asked again once the work is
// done, so a vault switched on meanwhile still keeps the answer here. What works only on what the
// iPhone sent (`worksOnlyOnWhatWasSent`) has nothing of this Mac's for a vault to keep.
//
// `yap.log` hears a route, a status and a duration. It is never handed anything else, so nothing
// that was said, asked, named or sent can be in it.

// MARK: - Routes

enum PhoneSyncParityExtraRoute: String, CaseIterable, Sendable {
    case isolateVoice = "/v1/compute/isolate-voice"
    case moodRibbon = "/v1/compute/mood-ribbon"
    case meetingIntel = "/v1/compute/meeting-intel"
    case search = "/v1/compute/search"
    case voiceprints = "/v1/sync/voiceprints"
    case coverArt = "/v1/compute/cover-art"
    case fireHook = "/v1/remote/hooks/fire"
    case agentPanels = "/v1/remote/agent-panels"

    /// The most bytes a request's body may be. For the server's `maxBodyBytes(for:)` too, which
    /// has to know before any of the body is read.
    var maxBodyBytes: Int {
        switch self {
        case .isolateVoice, .moodRibbon:
            return PhoneSyncParityAudio.maxBase64Length + 256 * 1024
        case .meetingIntel: return 2 * 1024 * 1024
        case .voiceprints: return 4 * 1024 * 1024
        case .agentPanels: return 512 * 1024
        case .search, .coverArt, .fireHook: return 16 * 1024
        }
    }

    /// Answered only while "Let paired iPhones use this Mac" is on.
    var needsCompute: Bool {
        switch self {
        case .voiceprints, .fireHook: return false
        default: return true
        }
    }

    /// Works on what the iPhone sent and on nothing else, as `/v1/compute/transcribe` and
    /// `PhoneSyncParityPolicy.ownContent` do: no archive, vault, voiceprint or hook of this Mac's
    /// is read, so the Ambient Vault and Privacy Mute have nothing to keep back. No `default`: a
    /// new route says which it is.
    var worksOnlyOnWhatWasSent: Bool {
        switch self {
        case .isolateVoice, .moodRibbon, .meetingIntel, .coverArt: return true
        case .search, .voiceprints, .fireHook, .agentPanels: return false
        }
    }

    /// What `PhoneSyncEngine` answers. Only what an iPhone asks for today: studio compute on
    /// what the iPhone sent (`.isolateVoice`, `.coverArt`) and E2EE voiceprint sync (`.voiceprints`).
    /// The others answer 404 until there is something on the iPhone that uses them.
    static let served: Set<PhoneSyncParityExtraRoute> = [.isolateVoice, .coverArt, .voiceprints]

    static func isServed(_ path: String) -> Bool { PhoneSyncParityExtraRoute(rawValue: path).map(served.contains) ?? false }

    /// The name `yap.log` knows it by.
    var logName: String { String(rawValue.split(separator: "/").dropFirst().joined(separator: "/")) }
}

// MARK: - The gate

/// What the app says may leave this Mac right now. Closed until the app says otherwise.
struct PhoneSyncParityGate: Equatable, Sendable {
    /// "Let paired iPhones use this Mac" is on.
    var computeEnabled = false
    /// The Ambient Vault is on.
    var vaultLocked = true
    /// Whatever this Mac counts as a privacy lock (a locked screen, say).
    var privacyLocked = true
    /// Hooks are switched off or paused on this Mac.
    var hooksPaused = true

    static let closed = PhoneSyncParityGate()
    static let open = PhoneSyncParityGate(
        computeEnabled: true, vaultLocked: false, privacyLocked: false, hooksPaused: false)

    func refusal(for route: PhoneSyncParityExtraRoute) -> PhoneSyncHTTPResponse? {
        if !route.worksOnlyOnWhatWasSent {
            if vaultLocked {
                return .computeError(403, "The Ambient Vault is locked on this Mac", code: "vault_locked")
            }
            if privacyLocked {
                return .computeError(403, "Privacy Lock is on", code: "privacy_locked")
            }
        }
        if route.needsCompute, !computeEnabled {
            return .computeError(403, "Compute offload is disabled on this Mac", code: "disabled")
        }
        if route == .fireHook, hooksPaused {
            return .computeError(403, "Hooks are paused on this Mac", code: "paused")
        }
        return nil
    }
}

// MARK: - Failures

enum PhoneSyncParityFailure: Error, Equatable {
    /// This Mac is dictating, or already working for an iPhone.
    case busy
    /// The model this needs is not on this Mac, or could not do it.
    case unavailable
    case invalid
    case tooLarge
    /// The recording runs longer than this Mac decodes, however few bytes it is.
    case tooLong

    init(_ error: Error) {
        switch error {
        case let failure as PhoneSyncParityFailure: self = failure
        case PhoneSyncComputeFailure.busy, is CancellationError: self = .busy
        case PhoneSyncAudioDecoder.Failure.tooLong: self = .tooLong
        case PhoneSyncAudioDecoder.Failure.invalid, PhoneSyncAudioDecoder.Failure.tooShort: self = .invalid
        case LocalImageGenerationError.busyRecording: self = .busy
        default: self = .unavailable
        }
    }

    /// Says what kind of thing went wrong and nothing about the request it went wrong with.
    var response: PhoneSyncHTTPResponse {
        switch self {
        case .busy: return .computeError(503, "Mac is busy", code: "busy")
        case .unavailable: return .computeError(503, "Not available on this Mac", code: "unavailable")
        case .invalid: return .computeError(400, "Invalid request", code: "invalid")
        case .tooLarge: return .computeError(413, "Request is too large", code: "too_large")
        // Still a 413: an iPhone that does not know the code reads it as `too_large`.
        case .tooLong: return .computeError(413, "The recording is too long", code: "too_long")
        }
    }
}

// MARK: - The app's side

/// Everything the handlers ask of the app, as closures, so a test drives them with models of its
/// own. Until the app supplies the real things the gate is closed and nothing is available. The
/// real things are in `PhoneSyncParityLive.swift`.
struct PhoneSyncParityHost {
    var gate: () async -> PhoneSyncParityGate = { .closed }
    /// A dictation is being recorded or transcribed on this Mac right now.
    var isDictating: () async -> Bool = { false }
    var now: () -> Date = Date.init
    var log: (String) -> Void = { Log.info($0) }

    var isolateVoice: (PhoneSyncParityAudio) async throws -> PhoneSyncIsolatedVoice = { _ in
        throw PhoneSyncParityFailure.unavailable
    }
    /// 16 kHz mono samples in, the recognizer's words out.
    var transcribe: ([Float]) async throws -> String = { _ in throw PhoneSyncParityFailure.unavailable }
    var analyzeMood: (PhoneSyncMoodJob) async throws -> [PhoneSyncMoodRibbonPoint] = { _ in
        throw PhoneSyncParityFailure.unavailable
    }
    var intel = PhoneSyncIntelGenerators()
    var search = PhoneSyncArchiveSearchers()
    /// Reads the voiceprints this Mac keeps, hands them to the closure, and keeps what it returns,
    /// all as one step. The string is the iPhone's name. Returns what was agreed.
    var updateVoiceprints:
        (_ from: String, _ merge: ([YapVoiceprintSyncRecord]) -> [YapVoiceprintSyncRecord]) async throws
            -> [YapVoiceprintSyncRecord] = { _, _ in throw PhoneSyncParityFailure.unavailable }
    /// Turns an already sanitized prompt into a PNG.
    var renderCover: (PhoneSyncCoverRender) async throws -> Data = { _ in throw PhoneSyncParityFailure.unavailable }
    /// The iPhone events the owner of this Mac lets run their hooks. None until they say so.
    var allowedHookEvents: () async -> Set<PhoneSyncHookEvent> = { [] }
    /// Hands an event to the hooks already set up on this Mac.
    var fireHook: (PhoneSyncHookTrigger) async throws -> PhoneSyncHookCounts = { _ in PhoneSyncHookCounts() }
    var panels = PhoneSyncAgentPanelSource()
}

// MARK: - Text that may go on the wire

enum PhoneSyncParityText {
    static let maxIDLength = 96

    /// An identifier as it was sent, or nil: letters, digits and `-_.:#`, never `..`. Nothing that
    /// could name another folder, and never cleaned up into something it was not.
    static func id(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= maxIDLength, !raw.contains(".."), raw != ".",
              raw.utf8.allSatisfy({ byte in
                  (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                      || byte == 0x2D || byte == 0x5F || byte == 0x2E || byte == 0x3A || byte == 0x23
              })
        else { return nil }
        return raw
    }

    /// One bounded line, nil when nothing is left of it.
    static func line(_ raw: String?, limit: Int) -> String? { PhoneSyncRemote.line(raw, limit: limit) }

    static func lines(_ raw: [String], count: Int, limit: Int) -> [String] {
        Array(raw.lazy.compactMap { line($0, limit: limit) }.prefix(count))
    }
}

// MARK: - The handler

final class PhoneSyncParityHandler: @unchecked Sendable {
    let host: PhoneSyncParityHost
    /// The one compute slot. Hand in the engine's own (`PhoneSyncEngine.computeJobs`) and this
    /// work never runs beside a transcription, and stops when a dictation starts on this Mac.
    let jobs: PhoneSyncComputeJobs

    private let lock = NSLock()
    private var isRenderingCover = false
    private var hookEvents = PhoneSyncRecentKeys(limit: 512)
    private var runningPanels: Set<String> = []
    private var panelOutputs: [(key: String, output: PhoneSyncAgentPanelOutput)] = []
    static let maxPanelOutputs = 16

    init(host: PhoneSyncParityHost, jobs: PhoneSyncComputeJobs = PhoneSyncComputeJobs()) {
        self.host = host
        self.jobs = jobs
    }

    static func handles(_ path: String) -> Bool { PhoneSyncParityExtraRoute(rawValue: path) != nil }

    /// Answers one request. `device` is the paired iPhone its bearer token belongs to, nil when
    /// it belongs to none.
    func respond(to request: PhoneSyncHTTPRequest, device: PhoneSyncDevice?) async -> PhoneSyncHTTPResponse {
        guard request.headers["origin"] == nil else { return .error(403, "Forbidden") }
        guard let route = PhoneSyncParityExtraRoute(rawValue: request.path) else { return .error(404, "Not found") }
        guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
        guard let device else { return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"]) }
        guard request.body.count <= route.maxBodyBytes else { return PhoneSyncParityFailure.tooLarge.response }

        let started = Date()
        var response = await gated(route) { await self.answer(route, request.body, device: device) }
        // Asked again: whatever was locked while this was being worked out stays on this Mac.
        if response.status == 200, let refusal = await host.gate().refusal(for: route) {
            forgetPanelOutputs()
            response = refusal
        }
        host.log(
            "phone sync: \(route.logName) \(response.status) in \(PhoneSyncComputePipeline.milliseconds(since: started))ms")
        return response
    }

    private func gated(
        _ route: PhoneSyncParityExtraRoute, _ work: () async -> PhoneSyncHTTPResponse
    ) async -> PhoneSyncHTTPResponse {
        if let refusal = await host.gate().refusal(for: route) {
            forgetPanelOutputs()
            return refusal
        }
        return await work()
    }

    private func answer(
        _ route: PhoneSyncParityExtraRoute, _ body: Data, device: PhoneSyncDevice
    ) async -> PhoneSyncHTTPResponse {
        do {
            switch route {
            case .isolateVoice: return .json(200, try await isolateVoice(try decode(body)))
            case .moodRibbon: return .json(200, try await moodRibbon(try decode(body)))
            case .meetingIntel: return .json(200, try await meetingIntel(try decode(body)))
            case .search: return .json(200, try await search(try decode(body)))
            case .voiceprints: return .json(200, try await syncVoiceprints(try decode(body), device: device))
            case .coverArt: return .json(200, try await coverArt(try decode(body)))
            case .fireHook: return try await fireHook(body, device: device)
            case .agentPanels: return try await agentPanels(try decode(body), device: device)
            }
        } catch {
            return PhoneSyncParityFailure(error).response
        }
    }

    private func decode<Value: Decodable>(_ body: Data) throws -> Value {
        guard let value = try? JSONDecoder().decode(Value.self, from: body) else { throw PhoneSyncParityFailure.invalid }
        return value
    }

    // MARK: The one slot

    /// Runs `work` in the compute slot. Busy when this Mac is dictating, when another job holds
    /// the slot, and when a dictation stopped the work halfway.
    func inComputeSlot<Output>(
        _ kind: PhoneSyncComputeJobs.Kind, _ work: @escaping () async throws -> Output
    ) async throws -> Output {
        guard let id = await jobs.beginPastPreview(kind) else { throw PhoneSyncParityFailure.busy }
        // Asked with the slot taken: a dictation that starts from here on finds the job and stops it.
        if await host.isDictating() {
            jobs.end(id)
            throw PhoneSyncParityFailure.busy
        }
        let task = Task { try await work() }
        jobs.attach(id) { task.cancel() }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        guard !jobs.end(id) else { throw PhoneSyncParityFailure.busy }
        return try result.get()
    }

    // MARK: State

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// One cover at a time. False when one is being rendered.
    func beginCover() -> Bool {
        locked {
            guard !isRenderingCover else { return false }
            isRenderingCover = true
            return true
        }
    }

    func endCover() { locked { isRenderingCover = false } }

    /// Whether this is the first anybody heard of `key`. It is remembered from here on.
    func claimHookEvent(_ key: String) -> Bool { locked { hookEvents.insert(key) } }
    func releaseHookEvent(_ key: String) { locked { hookEvents.remove(key) } }

    func beginPanel(_ key: String) -> Bool { locked { runningPanels.insert(key).inserted } }
    func endPanel(_ key: String) { locked { _ = runningPanels.remove(key) } }
    func isPanelRunning(_ key: String) -> Bool { locked { runningPanels.contains(key) } }

    func keepPanelOutput(_ output: PhoneSyncAgentPanelOutput, for key: String) {
        locked {
            panelOutputs.removeAll { $0.key == key }
            panelOutputs.append((key, output))
            if panelOutputs.count > Self.maxPanelOutputs { panelOutputs.removeFirst() }
        }
    }

    func panelOutput(for key: String) -> PhoneSyncAgentPanelOutput? {
        locked { panelOutputs.last { $0.key == key }?.output }
    }

    private func forgetPanelOutputs() { locked { panelOutputs.removeAll() } }
}

/// The last few keys seen, oldest forgotten first.
struct PhoneSyncRecentKeys {
    let limit: Int
    private var order: [String] = []
    private var known: Set<String> = []

    init(limit: Int) { self.limit = max(1, limit) }

    /// False when `key` is already there.
    mutating func insert(_ key: String) -> Bool {
        guard known.insert(key).inserted else { return false }
        order.append(key)
        if order.count > limit { known.remove(order.removeFirst()) }
        return true
    }

    mutating func remove(_ key: String) {
        guard known.remove(key) != nil else { return }
        order.removeAll { $0 == key }
    }
}
