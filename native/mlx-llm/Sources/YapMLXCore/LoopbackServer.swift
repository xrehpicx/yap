import Foundation
import Network

/// The model behind the server. `yap-mlx` plugs in MLX; tests plug in a fake.
public protocol ChatEngine: Sendable {
    var modelID: String { get }
    func isLoaded() async -> Bool
    /// Loads (and if needed downloads) the model; returns once generation can start.
    func load() async throws
    /// Streams answer text (reasoning already removed). Cancelling the consumer stops generation.
    func generate(_ request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error>
    /// Drops the model and returns GPU memory to the system.
    func unload() async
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
    private let activity: ActivityTracker
    private let queue = DispatchQueue(label: "yap-mlx.server")
    private var listener: NWListener?

    public init(engine: any ChatEngine, activity: ActivityTracker = ActivityTracker()) {
        self.engine = engine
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
                Task {
                    await self.route(request, writer: writer)
                    self.activity.end()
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
        case ("POST", "/v1/chat/completions"):
            await chatCompletions(request, writer: writer)
        case (_, "/health"), (_, "/v1/load"), (_, "/v1/unload"), (_, "/v1/chat/completions"):
            writer.sendJSON(status: 405, body: ChatAPI.error("method not allowed"))
        default:
            writer.sendJSON(status: 404, body: ChatAPI.error("not found"))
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
        } catch {
            writer.sendJSON(status: 503, body: ChatAPI.error(error.localizedDescription, type: "model_unavailable"))
            return
        }
        if request.stream {
            writer.sendHead(status: 200, contentType: "text/event-stream", contentLength: nil)
            do {
                for try await piece in stream {
                    guard !writer.isClosed else { break }
                    writer.sendBody(ChatAPI.streamChunk(model: model, content: piece, created: created))
                }
                writer.sendBody(ChatAPI.streamEnd(model: model, created: created))
            } catch {
                writer.sendBody(ChatAPI.streamError(error.localizedDescription))
            }
            writer.finish()
        } else {
            var text = ""
            do {
                for try await piece in stream { text += piece }
                writer.sendJSON(status: 200, body: ChatAPI.completion(model: model, content: text, created: created))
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

    private func markClosed() {
        lock.lock()
        closed = true
        lock.unlock()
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

    func sendHead(status: Int, contentType: String, contentLength: Int?) {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        if let contentLength {
            head += "Content-Length: \(contentLength)\r\n"
        } else {
            head += "Cache-Control: no-cache\r\n"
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
