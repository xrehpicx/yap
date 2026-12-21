import Foundation
import Network

/// Thread-safe cooperative cancellation flag checked between GPU forward passes.
public final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// Priority, group-superseding GPU scheduler.
///
/// - Higher `RequestPriority` waiters (`.final` > `.normal` > `.speculative` > `.background`) jump ahead of
///   queued lower-priority requests.
/// - Within the same `group`, a newer `seq` immediately cancels older queued waiters (without
///   letting them touch the GPU) and signals the older running request's `CancellationFlag` so it
///   exits at the next forward-pass boundary (~5–15 ms).
public actor GPUScheduler {
    public struct Lease: Sendable {
        public let id: UInt64
        public let cancelFlag: CancellationFlag
    }

    private struct Waiter {
        let id: UInt64
        let priority: RequestPriority
        let group: String?
        let seq: Int?
        let cancelFlag: CancellationFlag
        let continuation: CheckedContinuation<Lease, Error>
    }

    private struct Active {
        let id: UInt64
        let group: String?
        let seq: Int?
        let cancelFlag: CancellationFlag
    }

    private var nextID: UInt64 = 0
    private var active: Active?
    private var waiters: [Waiter] = []
    /// Latest sequence number seen per group so out-of-order stale arrivals abort immediately.
    private var latestGroupSeq: [String: Int] = [:]

    public init() {}

    public func acquire(
        priority: RequestPriority = .normal,
        group: String? = nil,
        seq: Int? = nil,
        externalCancel: CancellationFlag? = nil
    ) async throws -> Lease {
        let flag = externalCancel ?? CancellationFlag()
        if flag.isCancelled || Task.isCancelled {
            flag.cancel()
            throw CancellationError()
        }

        if let group, let seq {
            if let existing = latestGroupSeq[group], seq < existing {
                flag.cancel()
                throw CancellationError()
            }
            if seq > (latestGroupSeq[group] ?? Int.min) {
                latestGroupSeq[group] = seq
                supersede(group: group, belowSeq: seq)
            }
        }

        nextID &+= 1
        let id = nextID

        if active == nil {
            active = Active(id: id, group: group, seq: seq, cancelFlag: flag)
            return Lease(id: id, cancelFlag: flag)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if flag.isCancelled || Task.isCancelled {
                    flag.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(
                    Waiter(
                        id: id, priority: priority, group: group, seq: seq,
                        cancelFlag: flag, continuation: continuation))
            }
        } onCancel: {
            flag.cancel()
            Task { await self.cancelWaiter(id: id) }
        }
    }

    public func release(_ lease: Lease) {
        guard active?.id == lease.id else { return }
        active = nil
        dispatchNext()
    }

    /// Cancels any active or queued request belonging to `group` with `seq < threshold`.
    private func supersede(group: String, belowSeq threshold: Int) {
        if let running = active, running.group == group, let runningSeq = running.seq, runningSeq < threshold {
            running.cancelFlag.cancel()
        }
        var kept: [Waiter] = []
        kept.reserveCapacity(waiters.count)
        for waiter in waiters {
            if waiter.group == group, let wSeq = waiter.seq, wSeq < threshold {
                waiter.cancelFlag.cancel()
                waiter.continuation.resume(throwing: CancellationError())
            } else {
                kept.append(waiter)
            }
        }
        waiters = kept
    }

    private func cancelWaiter(id: UInt64) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let w = waiters.remove(at: idx)
            w.cancelFlag.cancel()
            w.continuation.resume(throwing: CancellationError())
        } else if active?.id == id {
            active?.cancelFlag.cancel()
        }
    }

    private func dispatchNext() {
        while active == nil && !waiters.isEmpty {
            // Pick highest-priority waiter (FIFO tie-breaking by insertion order).
            var bestIdx = 0
            for i in 1..<waiters.count where waiters[i].priority > waiters[bestIdx].priority {
                bestIdx = i
            }
            let next = waiters.remove(at: bestIdx)
            if next.cancelFlag.isCancelled {
                next.continuation.resume(throwing: CancellationError())
                continue
            }
            active = Active(id: next.id, group: next.group, seq: next.seq, cancelFlag: next.cancelFlag)
            next.continuation.resume(returning: Lease(id: next.id, cancelFlag: next.cancelFlag))
            return
        }
    }
}

/// The model behind the server. `yap-mlx` plugs in MLX; tests plug in a fake.
public protocol ChatEngine: Sendable {
    var modelID: String { get }
    func isLoaded() async -> Bool
    /// Loads (and if needed downloads) the model; returns once generation can start.
    func load() async throws
    /// Streams answer text (reasoning already removed). Cancelling the consumer stops generation.
    func generate(_ request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error>
    /// Pre-computes and caches the KV prefix for `request`'s static prompt header.
    /// Returns the number of tokens cached.
    func warmPrefix(_ request: ChatCompletionRequest) async throws -> Int
    /// Drops the model and returns GPU memory to the system.
    func unload() async
}

extension ChatEngine {
    public func warmPrefix(_ request: ChatCompletionRequest) async throws -> Int { 0 }
}

/// A parsed HTTP/1.1 request.
public struct HTTPRequest: Equatable, Sendable {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data

    public enum ParseResult: Equatable {
        case incomplete
        case complete(HTTPRequest)
        case invalid(Int, String)
    }

    public static let maxHeaderBytes = 32 * 1024
    public static let maxBodyBytes = 4 * 1024 * 1024

    /// Parses a request from the bytes received so far.
    public static func parse(_ data: Data) -> ParseResult {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: separator) else {
            return data.count > maxHeaderBytes ? .invalid(431, "headers too large") : .incomplete
        }
        guard let head = String(data: data[data.startIndex..<headerEnd.lowerBound], encoding: .utf8) else {
            return .invalid(400, "malformed headers")
        }
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ", omittingEmptySubsequences: true) ?? []
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else {
            return .invalid(400, "malformed request line")
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return .invalid(400, "malformed header") }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            return .invalid(411, "chunked request bodies are not supported")
        }
        let length: Int
        if let raw = headers["content-length"] {
            guard let n = Int(raw), n >= 0 else { return .invalid(400, "invalid content-length") }
            length = n
        } else {
            length = 0
        }
        guard length <= maxBodyBytes else { return .invalid(413, "request body too large") }
        let bodyStart = headerEnd.upperBound
        guard data.endIndex - bodyStart >= length else { return .incomplete }
        let body = Data(data[bodyStart..<(bodyStart + length)])
        var path = String(requestLine[1])
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        return .complete(HTTPRequest(method: String(requestLine[0]).uppercased(), path: path, headers: headers, body: body))
    }
}

/// Tracks in-flight requests and the last time any request finished, for the idle timeout.
public final class ActivityTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = 0
    private var lastActivity = Date()

    public init() {}

    public func begin() {
        lock.lock()
        inFlight += 1
        lastActivity = Date()
        lock.unlock()
    }

    public func end() {
        lock.lock()
        inFlight = max(0, inFlight - 1)
        lastActivity = Date()
        lock.unlock()
    }

    /// True when nothing is running and nothing has happened for `timeout` seconds.
    public func isIdle(for timeout: TimeInterval, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlight == 0 && now.timeIntervalSince(lastActivity) >= timeout
    }
}

/// Minimal loopback-only HTTP/1.1 server (one request per connection) built on `NWListener`.
public final class LoopbackServer: @unchecked Sendable {
    private let engine: any ChatEngine
    private let musicEngine: (any MusicEngine)?
    private let imageEngine: (any ImageEngine)?
    private let activity: ActivityTracker
    private let queue = DispatchQueue(label: "yap-mlx.server")
    private var listener: NWListener?

    public init(
        engine: any ChatEngine,
        musicEngine: (any MusicEngine)? = nil,
        imageEngine: (any ImageEngine)? = nil,
        activity: ActivityTracker = ActivityTracker()
    ) {
        self.engine = engine
        self.musicEngine = musicEngine
        self.imageEngine = imageEngine
        self.activity = activity
    }

    /// Binds `127.0.0.1:<port>` (`0` = ephemeral) and returns the bound port.
    public func start(port: UInt16) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.acceptLocalOnly = true
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let resumed = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.claim() { continuation.resume(returning: listener.port?.rawValue ?? port) }
                case .failed(let error):
                    if resumed.claim() { continuation.resume(throwing: error) }
                case .cancelled:
                    if resumed.claim() { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] content, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let content { buffer.append(content) }
            switch HTTPRequest.parse(buffer) {
            case .complete(let request):
                let writer = ResponseWriter(connection: connection)
                self.activity.begin()
                let task = Task {
                    await self.route(request, writer: writer)
                    self.activity.end()
                }
                writer.onDisconnect {
                    task.cancel()
                }
                // Arm an EOF read so a client closing its socket mid-generation cancels the GPU task
                // even on non-streaming requests where no SSE chunks are being written.
                if request.path == "/v1/chat/completions"
                    || request.path == "/v1/audio/music"
                    || request.path == "/v1/images/generations"
                {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isDone, err in
                        if isDone || err != nil {
                            writer.markClosed()
                            task.cancel()
                        }
                    }
                }
            case .invalid(let status, let message):
                ResponseWriter(connection: connection).sendJSON(status: status, body: ChatAPI.error(message))
            case .incomplete:
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.receive(on: connection, buffer: buffer)
                }
            }
        }
    }

    private func route(_ request: HTTPRequest, writer: ResponseWriter) async {
        switch (request.method, request.path) {
        case ("GET", "/health"), ("GET", "/"):
            let loaded = await engine.isLoaded()
            writer.sendJSON(status: 200, body: ChatAPI.health(model: engine.modelID, loaded: loaded))
        case ("GET", "/v1/models"):
            writer.sendJSON(
                status: 200,
                body: ChatAPI.json(["object": "list", "data": [["id": engine.modelID, "object": "model"]]]))
        case ("POST", "/v1/load"):
            do {
                try await engine.load()
                writer.sendJSON(status: 200, body: ChatAPI.health(model: engine.modelID, loaded: true))
            } catch {
                writer.sendJSON(status: 503, body: ChatAPI.error(error.localizedDescription, type: "model_unavailable"))
            }
        case ("POST", "/v1/unload"):
            await engine.unload()
            writer.sendJSON(status: 200, body: ChatAPI.health(model: engine.modelID, loaded: false))
        case ("POST", "/v1/warm-prefix"):
            await warmPrefix(request, writer: writer)
        case ("POST", "/v1/chat/completions"):
            await chatCompletions(request, writer: writer)
        case ("GET", "/v1/audio/music"):
            await musicStatus(writer: writer)
        case ("POST", "/v1/audio/music"):
            await audioMusic(request, writer: writer)
        case ("GET", "/v1/images/status"):
            await imageStatus(writer: writer)
        case ("POST", "/v1/images/generations"):
            await imageGenerations(request, writer: writer)
        case (_, "/health"), (_, "/v1/load"), (_, "/v1/unload"), (_, "/v1/warm-prefix"), (_, "/v1/chat/completions"),
            (_, "/v1/audio/music"), (_, "/v1/images/status"), (_, "/v1/images/generations"):
            writer.sendJSON(status: 405, body: ChatAPI.error("method not allowed"))
        default:
            writer.sendJSON(status: 404, body: ChatAPI.error("not found"))
        }
    }

    private func musicStatus(writer: ResponseWriter) async {
        guard let musicEngine else {
            writer.sendJSON(status: 503, body: ChatAPI.error("music generation is not configured", type: "music_unavailable"))
            return
        }
        let status = await musicEngine.status()
        writer.sendJSON(status: 200, body: status.jsonData)
    }

    private func audioMusic(_ http: HTTPRequest, writer: ResponseWriter) async {
        guard let musicEngine else {
            writer.sendJSON(status: 503, body: ChatAPI.error("music generation is not configured", type: "music_unavailable"))
            return
        }
        let request: MusicGenerationRequest
        do {
            request = try MusicGenerationRequest.decode(http.body)
        } catch {
            writer.sendJSON(status: 400, body: ChatAPI.error(String(describing: error)))
            return
        }
        if request.statusOnly {
            let status = await musicEngine.status()
            writer.sendJSON(status: 200, body: status.jsonData)
            return
        }
        do {
            let result = try await musicEngine.generate(request)
            if writer.isClosed || Task.isCancelled {
                writer.finish()
                return
            }
            let headers: [(String, String)] = [
                ("X-Audio-Duration", String(format: "%.3f", result.durationSeconds)),
                ("X-Audio-RMS-DB", String(format: "%.2f", result.rmsDB)),
                ("X-Gen-Seconds", String(format: "%.3f", result.generationSeconds)),
                ("X-Audio-Seed", "\(result.seed)"),
            ]
            writer.sendBinary(status: 200, contentType: "audio/wav", headers: headers, body: result.wavData)
        } catch is CancellationError {
            writer.finish()
        } catch {
            writer.sendJSON(status: 503, body: ChatAPI.error(error.localizedDescription, type: "music_generation_failed"))
        }
    }

    private func imageStatus(writer: ResponseWriter) async {
        guard let imageEngine else {
            writer.sendJSON(status: 503, body: ChatAPI.error("image generation is not configured", type: "image_unavailable"))
            return
        }
        let status = await imageEngine.status()
        writer.sendJSON(status: 200, body: status.jsonData)
    }

    private func imageGenerations(_ http: HTTPRequest, writer: ResponseWriter) async {
        guard let imageEngine else {
            writer.sendJSON(status: 503, body: ChatAPI.error("image generation is not configured", type: "image_unavailable"))
            return
        }
        let request: ImageGenerationRequest
        do {
            request = try ImageGenerationRequest.decode(http.body)
        } catch {
            writer.sendJSON(status: 400, body: ChatAPI.error(String(describing: error)))
            return
        }
        if request.statusOnly {
            let status = await imageEngine.status()
            writer.sendJSON(status: 200, body: status.jsonData)
            return
        }
        do {
            let result = try await imageEngine.generate(request)
            if writer.isClosed || Task.isCancelled {
                writer.finish()
                return
            }
            if request.responseFormat == "path" {
                var payload: [String: Any] = [
                    "status": "ok",
                    "width": result.width,
                    "height": result.height,
                    "steps": result.steps,
                    "seed": result.seed,
                    "gen_seconds": (result.generationSeconds * 1000.0).rounded() / 1000.0,
                    "peak_mem_gb": (result.peakMemoryGB * 100.0).rounded() / 100.0,
                    "bytes": result.pngData.count,
                    "sanitized_prompt": result.sanitizedPrompt,
                ]
                if let savedPath = result.savedPath {
                    payload["path"] = savedPath
                }
                writer.sendJSON(status: 200, body: ChatAPI.json(payload))
            } else {
                var headers: [(String, String)] = [
                    ("X-Image-Width", "\(result.width)"),
                    ("X-Image-Height", "\(result.height)"),
                    ("X-Image-Steps", "\(result.steps)"),
                    ("X-Image-Seed", "\(result.seed)"),
                    ("X-Gen-Seconds", String(format: "%.3f", result.generationSeconds)),
                    ("X-Peak-Mem-GB", String(format: "%.2f", result.peakMemoryGB)),
                ]
                if let savedPath = result.savedPath {
                    headers.append(("X-Image-Path", savedPath))
                }
                writer.sendBinary(status: 200, contentType: "image/png", headers: headers, body: result.pngData)
            }
        } catch is CancellationError {
            writer.finish()
        } catch {
            writer.sendJSON(status: 503, body: ChatAPI.error(error.localizedDescription, type: "image_generation_failed"))
        }
    }

    private func warmPrefix(_ http: HTTPRequest, writer: ResponseWriter) async {
        let request: ChatCompletionRequest
        do {
            request = try ChatCompletionRequest.decode(http.body)
        } catch {
            writer.sendJSON(status: 400, body: ChatAPI.error(String(describing: error)))
            return
        }
        do {
            let cached = try await engine.warmPrefix(request)
            writer.sendJSON(
                status: 200,
                body: ChatAPI.json(["status": "ok", "model": engine.modelID, "cached_tokens": cached]))
        } catch is CancellationError {
            writer.finish()
        } catch {
            writer.sendJSON(status: 503, body: ChatAPI.error(error.localizedDescription, type: "model_unavailable"))
        }
    }

    private func chatCompletions(_ http: HTTPRequest, writer: ResponseWriter) async {
        let request: ChatCompletionRequest
        do {
            request = try ChatCompletionRequest.decode(http.body)
        } catch {
            writer.sendJSON(status: 400, body: ChatAPI.error(String(describing: error)))
            return
        }
        let created = Int(Date().timeIntervalSince1970)
        let model = engine.modelID
        let stream: AsyncThrowingStream<String, Error>
        do {
            stream = try await engine.generate(request)
        } catch is CancellationError {
            writer.finish()
            return
        } catch {
            writer.sendJSON(status: 503, body: ChatAPI.error(error.localizedDescription, type: "model_unavailable"))
            return
        }
        if request.stream {
            writer.sendHead(status: 200, contentType: "text/event-stream", contentLength: nil)
            do {
                for try await piece in stream {
                    guard !writer.isClosed, !Task.isCancelled else { break }
                    writer.sendBody(ChatAPI.streamChunk(model: model, content: piece, created: created))
                }
                if !writer.isClosed && !Task.isCancelled {
                    writer.sendBody(ChatAPI.streamEnd(model: model, created: created))
                }
            } catch is CancellationError {
                // Superseded or disconnected; close quietly.
            } catch {
                writer.sendBody(ChatAPI.streamError(error.localizedDescription))
            }
            writer.finish()
        } else {
            var text = ""
            do {
                for try await piece in stream {
                    if writer.isClosed || Task.isCancelled { break }
                    text += piece
                }
                if writer.isClosed || Task.isCancelled {
                    writer.finish()
                } else {
                    writer.sendJSON(status: 200, body: ChatAPI.completion(model: model, content: text, created: created))
                }
            } catch is CancellationError {
                writer.finish()
            } catch {
                writer.sendJSON(status: 500, body: ChatAPI.error(error.localizedDescription, type: "server_error"))
            }
        }
    }
}

/// Writes an HTTP response onto one `NWConnection`, then closes it.
final class ResponseWriter: @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var closed = false
    private var disconnectHandler: (@Sendable () -> Void)?

    init(connection: NWConnection) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.markClosed()
            default: break
            }
        }
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
        let alreadyClosed: Bool
        lock.lock()
        alreadyClosed = closed
        if !alreadyClosed { disconnectHandler = handler }
        lock.unlock()
        if alreadyClosed { handler() }
    }

    func markClosed() {
        let handler: (@Sendable () -> Void)?
        lock.lock()
        let wasClosed = closed
        closed = true
        handler = wasClosed ? nil : disconnectHandler
        disconnectHandler = nil
        lock.unlock()
        handler?()
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 411: return "Length Required"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    func sendHead(status: Int, contentType: String, contentLength: Int?, extraHeaders: [(String, String)] = []) {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        if let contentLength {
            head += "Content-Length: \(contentLength)\r\n"
        } else {
            head += "Cache-Control: no-cache\r\n"
        }
        for (name, value) in extraHeaders {
            head += "\(name): \(value)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        sendBody(Data(head.utf8))
    }

    func sendBody(_ data: Data) {
        guard !isClosed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.markClosed() }
        })
    }

    func sendJSON(status: Int, body: Data) {
        sendHead(status: status, contentType: "application/json", contentLength: body.count)
        sendBody(body)
        finish()
    }

    func sendBinary(status: Int, contentType: String, headers: [(String, String)] = [], body: Data) {
        sendHead(status: status, contentType: contentType, contentLength: body.count, extraHeaders: headers)
        sendBody(body)
        finish()
    }

    func finish() {
        let connection = self.connection
        guard !isClosed else {
            connection.cancel()
            return
        }
        // Capture the connection strongly: one-shot writers are often released before this fires.
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [self] _ in
            markClosed()
            connection.cancel()
        })
    }
}

/// Thread-safe one-shot flag.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// FIFO async mutex so only one generation uses the GPU at a time.
public actor AsyncSemaphore {
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(permits: Int = 1) {
        self.permits = permits
    }

    public func wait() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    public func signal() {
        if waiters.isEmpty {
            permits += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}
