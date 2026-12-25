import Foundation

// Compute parity: what this Mac's local models can do, for a paired iPhone. Of the handlers in this
// folder only Makima's is reachable (`PhoneSyncParityRoute.makima`): `PhoneSyncEngine.respond` has to route
// to the others first.
//
// What every handler here keeps to:
// - It takes a `PhoneSyncDevice`, which only `authenticate` hands out, so an unpaired caller
//   cannot reach one. It still turns away a web page's `Origin` itself.
// - Until the app says otherwise, everything is off and locked.
// - Whether it may answer is asked before the work, as it begins, and once more when it is done:
//   a vault locked meanwhile means the answer is dropped here.
// - `yap.log` hears counts and timings. An error says what went wrong in words written here,
//   never in the words of the request, a model or a system error.

// MARK: - Routes

enum PhoneSyncParityRoute {
    static let speak = "/v1/compute/speak"
    static let image = "/v1/compute/image"
    static let enrich = "/v1/compute/enrich"
    static let ask = "/v1/compute/ask"
    static let resolveOpenLoops = "/v1/compute/open-loops/resolve"
    static let makima = "/v1/remote/lyla"

    static let all = [speak, image, enrich, ask, resolveOpenLoops, makima]

    /// Every one of them keeps its caller waiting for a model or for this Mac's screen, so the
    /// server should treat them as it does `PhoneSyncComputeRoute.isWork`.
    static func isWork(_ path: String) -> Bool { all.contains(path) }

    /// The most a request may send. All are below `PhoneSyncProtocol.maxBodyBytes`.
    static func maxBodyBytes(_ path: String) -> Int {
        switch path {
        case enrich: return 512 * 1024
        case resolveOpenLoops, ask: return 256 * 1024
        case speak: return 64 * 1024
        default: return 16 * 1024
        }
    }
}

// MARK: - Whether this Mac may answer

/// What this Mac allows right now. The defaults allow nothing.
struct PhoneSyncParityState: Equatable, Sendable {
    /// "Allow iPhone compute offload" is on.
    var offloadEnabled = false
    /// MAKIMA and its computer control are both on.
    var lylaEnabled = false
    /// Yap itself is switched off.
    var paused = true
    /// Ambient's Privacy Mute, or anything else that asks Yap to keep to itself.
    var privacyLocked = true
    /// The Ambient Vault is on.
    var vaultLocked = true
    var screenLocked = true
    /// A dictation is being recorded or transcribed on this Mac.
    var dictating = false

    typealias Provider = @Sendable () async -> PhoneSyncParityState

    /// `session` is `CGSessionCopyCurrentDictionary()`. The vault counts as on when its switch is,
    /// and while the live episode is sealed, as it does for iPhone Remote.
    static func make(
        config: Config, liveVaultLocked: Bool, privacyMuted: Bool, session: [String: Any]?, dictating: Bool
    ) -> PhoneSyncParityState {
        PhoneSyncParityState(
            offloadEnabled: config.phoneSyncComputeEnabled,
            lylaEnabled: config.lylaEnabled && config.lylaComputerControlEnabled, paused: config.paused,
            privacyLocked: privacyMuted, vaultLocked: config.ambientEncryptWithSecureEnclave || liveVaultLocked,
            screenLocked: !PhoneSyncPasteTarget.sessionUnlocked(session), dictating: dictating)
    }
}

enum PhoneSyncParityRefusal: String, Codable, CaseIterable, Sendable {
    case disabled
    case paused
    case privacyLocked = "privacy_locked"
    case vaultLocked = "vault_locked"
    case screenLocked = "screen_locked"
    case busy

    var message: String {
        switch self {
        case .disabled: return "This is switched off on this Mac."
        case .paused: return "Yap is switched off on this Mac."
        case .privacyLocked: return "Privacy Mute is on, so this Mac keeps to itself."
        case .vaultLocked: return "The Ambient Vault is on, so this Mac keeps what was said to itself."
        case .screenLocked: return "This Mac is locked."
        case .busy: return "This Mac is busy right now. Try again in a moment."
        }
    }

    var response: PhoneSyncHTTPResponse {
        .computeError(self == .busy ? 503 : 403, message, code: rawValue)
    }
}

/// Which of those a request has to pass.
enum PhoneSyncParityPolicy: Sendable {
    /// Works only on what the iPhone sent, as transcribing and polishing do. Nothing that is
    /// this Mac's is read, so a locked screen or vault has nothing to keep.
    case ownContent
    /// Reads what this Mac has heard.
    case macMemory
    /// Acts on this Mac.
    case control

    /// Why a request may not go ahead, nil when it may. The most lasting reason comes first.
    func refusal(_ state: PhoneSyncParityState) -> PhoneSyncParityRefusal? {
        if state.paused { return .paused }
        guard self == .control ? state.lylaEnabled : state.offloadEnabled else { return .disabled }
        if self != .ownContent {
            if state.privacyLocked { return .privacyLocked }
            if state.vaultLocked { return .vaultLocked }
            if state.screenLocked { return .screenLocked }
        }
        return state.dictating ? .busy : nil
    }

    /// The same, once the work is done: a dictation that has begun since no longer matters. What
    /// was done to this Mac is done, and is always owned up to.
    func refusalOfAnswer(_ state: PhoneSyncParityState) -> PhoneSyncParityRefusal? {
        if self == .control { return nil }
        var settled = state
        settled.dictating = false
        return refusal(settled)
    }
}

// MARK: - Errors

/// A failure with a message that is safe to send. Adapters throw these. Any other error is
/// answered as a plain "failed", since its description could quote the request.
struct PhoneSyncParityError: Error, Equatable, Sendable {
    var status: Int
    var message: String
    var code: String

    var response: PhoneSyncHTTPResponse { .computeError(status, message, code: code) }

    static func invalid(_ message: String, code: String = "invalid_request") -> PhoneSyncParityError {
        PhoneSyncParityError(status: 400, message: message, code: code)
    }

    static let sensitive = invalid(
        "The text looks like it holds a password or a key, so it was not used.", code: "sensitive_text")
    static let unavailable = PhoneSyncParityError(
        status: 503, message: "The model for this is not ready on this Mac", code: "unavailable")
    static let busy = PhoneSyncParityError(
        status: 503, message: PhoneSyncParityRefusal.busy.message, code: PhoneSyncParityRefusal.busy.rawValue)
    static let timedOut = PhoneSyncParityError(
        status: 503, message: "This Mac took too long.", code: "timeout")
    static let failed = PhoneSyncParityError(status: 500, message: "That did not work on this Mac", code: "failed")
    static let unusableOutput = PhoneSyncParityError(
        status: 500, message: "The model on this Mac gave no usable answer", code: "invalid_output")
}

// MARK: - Reading a request

enum PhoneSyncParityRequest {
    /// Checks everything about a request but what its body says, then decodes that.
    static func decode<Body: Decodable>(
        _ type: Body.Type, from request: PhoneSyncHTTPRequest, path: String
    ) -> Result<Body, PhoneSyncParityRejection> {
        guard request.headers["origin"] == nil else { return .failure(.init(.error(403, "Forbidden"))) }
        guard request.path == path else { return .failure(.init(.error(404, "Not found"))) }
        guard request.method == "POST" else {
            return .failure(.init(.error(405, "Method not allowed", headers: ["Allow": "POST"])))
        }
        let mediaType = (request.headers["content-type"] ?? "").split(separator: ";").first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard mediaType == "application/json" else {
            return .failure(.init(.computeError(
                415, "Content-Type must be application/json", code: "unsupported_content_type")))
        }
        let limit = PhoneSyncParityRoute.maxBodyBytes(path)
        guard request.body.count <= limit else {
            return .failure(.init(.computeError(
                413, "Request body is larger than \(limit / 1024) KB", code: "too_large")))
        }
        // Not the decoder's own error: it can quote the body.
        guard let body = try? JSONDecoder().decode(type, from: request.body) else {
            return .failure(.init(.computeError(400, "Invalid JSON body", code: "invalid_request")))
        }
        return .success(body)
    }

    /// The caller's name for a request, given back with its answer. Nil when it is not one.
    static func requestID(_ raw: String?) -> String? { raw.flatMap(PhoneSyncStream.sessionID) }

    /// Trimmed text of 1 to `limit` characters. A character can be any number of bytes, so
    /// those are counted too.
    static func text(_ raw: String, field: String, limit: Int) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else {
            throw PhoneSyncParityError.invalid("\(field) is empty", code: "empty_text")
        }
        guard text.utf8.count <= limit * 4, text.count <= limit else {
            throw PhoneSyncParityError(
                status: 413, message: "\(field) is at most \(limit) characters", code: "text_too_long")
        }
        return text
    }
}

/// An answer that ends a request early.
struct PhoneSyncParityRejection: Error {
    var response: PhoneSyncHTTPResponse
    init(_ response: PhoneSyncHTTPResponse) { self.response = response }
}

// MARK: - Secrets

enum PhoneSyncParitySecrets {
    /// Few and exact: text wrongly taken for a secret is text an iPhone cannot have read aloud.
    private static let patterns: [NSRegularExpression] = [
        #"-----BEGIN [A-Z ]*PRIVATE KEY"#,
        #"\bsk-[A-Za-z0-9_-]{20,}"#,
        #"\b[srp]k_(?:live|test)_[A-Za-z0-9]{16,}"#,
        #"\bgh[pousr]_[A-Za-z0-9]{30,}"#,
        #"\bgithub_pat_[A-Za-z0-9_]{30,}"#,
        #"\bAKIA[0-9A-Z]{16}\b"#,
        #"\bAIza[0-9A-Za-z_-]{35}"#,
        #"\bxox[abeprs]-[A-Za-z0-9-]{10,}"#,
        #"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{5,}"#,
        #"(?i)\b(?:password|passcode|passphrase|api[ _-]?key|secret[ _-]?key|access[ _-]?token)\s*(?:is|:|=)\s*(?=\S*\d)\S{6,}"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    static func contains(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return patterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }
}

// MARK: - Doing the work

/// Runs one piece of work in a slot, for as long as it may take and no longer.
struct PhoneSyncParityWorker: Sendable {
    /// The slot. Hand every compute handler the engine's own `computeJobs`: then none of this
    /// runs beside a transcription, and a dictation on this Mac stops it as it stops those.
    var jobs: PhoneSyncComputeJobs
    var state: PhoneSyncParityState.Provider
    var policy: PhoneSyncParityPolicy
    var timeout: TimeInterval

    private enum Outcome<Output> {
        case finished(Output)
        case interrupted
        case timedOut
        case failed(Error)
    }

    private struct Refused: Error { var refusal: PhoneSyncParityRefusal }

    /// The answer to one job, from whichever comes first.
    private final class Reply<Output>: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: Outcome<Output>?
        private var waiter: CheckedContinuation<Outcome<Output>, Never>?

        func resolve(_ next: Outcome<Output>) {
            lock.lock()
            guard outcome == nil else {
                lock.unlock()
                return
            }
            outcome = next
            let waiting = waiter
            waiter = nil
            lock.unlock()
            waiting?.resume(returning: next)
        }

        func wait() async -> Outcome<Output> {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let outcome {
                    lock.unlock()
                    continuation.resume(returning: outcome)
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        }
    }

    /// `label` is what `yap.log` calls the work. Throws a `PhoneSyncParityRejection`, ready to
    /// send. Whoever asked is answered at the timeout, but the slot is given back only when the
    /// work has really stopped, so what comes next never runs beside it.
    func run<Output: Sendable>(
        _ label: String, _ work: @escaping @Sendable () async throws -> Output
    ) async throws -> Output {
        func declined(_ why: String, _ response: PhoneSyncHTTPResponse) -> PhoneSyncParityRejection {
            Log.info("phone sync: \(label) declined (\(why))")
            return PhoneSyncParityRejection(response)
        }
        if let refusal = policy.refusal(await state()) { throw declined(refusal.rawValue, refusal.response) }
        // The kinds only name what is in the slot, and an LLM pass is the closest there is.
        guard let id = await jobs.beginPastPreview(.polish) else { throw declined("busy", PhoneSyncParityError.busy.response) }

        let reply = Reply<Output>()
        let task = Task.detached(priority: .userInitiated) { [jobs, state, policy] in
            let result: Result<Output, Error>
            do {
                // With the slot taken: a dictation that starts from here on finds this job.
                if let refusal = policy.refusal(await state()) { throw Refused(refusal: refusal) }
                try Task.checkCancellation()
                result = .success(try await work())
            } catch {
                result = .failure(error)
            }
            let stopped = jobs.end(id)
            switch result {
            case .success(let output): reply.resolve(.finished(output))
            case .failure(let error):
                reply.resolve(stopped || error is CancellationError ? .interrupted : .failed(error))
            }
        }
        let stop = {
            task.cancel()
            reply.resolve(.interrupted)
        }
        jobs.attach(id, cancel: stop)
        let timer = Task.detached { [timeout] in
            guard (try? await Task.sleep(for: .seconds(timeout))) != nil else { return }
            reply.resolve(.timedOut)
            task.cancel()
        }
        defer { timer.cancel() }
        let outcome = await withTaskCancellationHandler { await reply.wait() } onCancel: { stop() }

        switch outcome {
        case .finished(let output):
            if let refusal = policy.refusalOfAnswer(await state()) {
                throw declined("\(refusal.rawValue), answer dropped", refusal.response)
            }
            return output
        case .interrupted:
            throw declined("interrupted", PhoneSyncParityError.busy.response)
        case .timedOut:
            throw declined("timeout", PhoneSyncParityError.timedOut.response)
        case .failed(let refused as Refused):
            throw declined(refused.refusal.rawValue, refused.refusal.response)
        case .failed(let error as PhoneSyncParityError):
            throw declined(error.code, error.response)
        case .failed(let error):
            // The kind of error and no more: its description could hold what was asked.
            throw declined("failed, \(type(of: error))", PhoneSyncParityError.failed.response)
        }
    }

    /// Turns whatever a handler threw into its answer.
    static func answer(_ body: () async throws -> PhoneSyncHTTPResponse) async -> PhoneSyncHTTPResponse {
        do {
            return try await body()
        } catch let rejection as PhoneSyncParityRejection {
            return rejection.response
        } catch let error as PhoneSyncParityError {
            return error.response
        } catch {
            return PhoneSyncParityError.failed.response
        }
    }
}

// MARK: - The local LLM

struct PhoneSyncLLMJob: Equatable, Sendable {
    var system: String
    var user: String
    var maxTokens: Int
    var timeout: TimeInterval
}

struct PhoneSyncLLMOutput: Equatable, Sendable {
    var text: String
    /// The model's name, for the iPhone to show.
    var model: String?
}

typealias PhoneSyncLLMRunner = @Sendable (PhoneSyncLLMJob) async throws -> PhoneSyncLLMOutput

enum PhoneSyncParityLLM {
    /// The engine this Mac polishes with, behind everything this Mac asks of it itself. Never
    /// downloads a model. `isEnabled` is "Local AI Polish": off, this Mac's LLM works for nobody.
    static func live(isEnabled: @escaping @Sendable () async -> Bool) -> PhoneSyncLLMRunner {
        { job in
            let engine = SpeechRewriter.shared
            guard await isEnabled() else { throw PhoneSyncParityError.unavailable }
            if !(await engine.isRunning) {
                guard SpeechRewriter.isModelCachedOnDisk, await engine.ensureReady(maxWaitSeconds: 8) else {
                    throw PhoneSyncParityError.unavailable
                }
            }
            try Task.checkCancellation()
            let text = await engine.complete(
                messages: [["role": "system", "content": job.system], ["role": "user", "content": job.user]],
                maxTokens: job.maxTokens, timeoutSeconds: job.timeout,
                priority: PhoneSyncComputePipeline.llmPriority)
            try Task.checkCancellation()
            guard let text else { throw PhoneSyncParityError.unavailable }
            return PhoneSyncLLMOutput(text: text, model: await PhoneSyncComputePipeline.llmLabel())
        }
    }

    /// The JSON object in what a model wrote, with whatever it put around it left off.
    static func object<Value: Decodable>(_ type: Value.Type, in raw: String) -> Value? {
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end else { return nil }
        return try? JSONDecoder().decode(type, from: Data(raw[start...end].utf8))
    }
}
