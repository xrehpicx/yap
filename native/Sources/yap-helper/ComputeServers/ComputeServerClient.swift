import Foundation
import Network

// This Mac as a client of a Linux compute server (`yap server`): it stands where an iPhone does in
// the sealed `/v1` protocol. It pairs, and it asks the server's language model things. There is no
// call here that could send a transcript to be kept, history, or a photo, and the server has no route
// that would take one.

/// A Linux server this Mac is paired with, as `compute-servers.json` (0600) has it.
struct ComputeServer: Codable, Equatable, Identifiable, Sendable {
    /// The server's own id, which comes from its key.
    var id: String
    var name: String
    /// Where it can be reached, the best first.
    var hosts: [String]
    var port: UInt16
    /// The server's lasting key, as the pairing proved it.
    var publicKey: Data
    /// What everything is sealed with. Never sent, never logged.
    var token: String
    var isEnabled = true
    var pairedAt: Date
}

/// What a server said about itself. Only what is shown.
struct ComputeServerStatus: Decodable, Equatable, Sendable {
    var macModel: String?
    var llmModel: String?
    var llmRunning: Bool?
}

enum ComputeServerFailure: Error, Equatable {
    case invalidAddress
    case unreachable
    /// Something answered that is not a Yap Server.
    case notAServer
    case wrongCode
    /// Nobody said yes there, or the numbers were not the same here.
    case declined
    case busy
    case unavailable
    /// It no longer knows this Mac, or somebody says so.
    case notPaired
    case badAnswer
    case server(Int)
    case notSaved

    var message: String {
        switch self {
        case .invalidAddress: return "That address doesn’t look right."
        case .unreachable: return "Couldn’t reach the server. Check the address, that yap server is running, and its firewall."
        case .notAServer: return "Yap Server isn’t running at that address."
        case .wrongCode: return "That code didn’t match or has expired. Run “yap server pair” again for a new one."
        case .declined: return "Not paired. Say yes on both, and only if both show the same number."
        case .busy: return "The server is busy."
        case .unavailable: return "The server’s language model isn’t answering."
        case .notPaired: return "The server doesn’t know this Mac. Pair it again."
        case .badAnswer: return "The server sent something Yap couldn’t read."
        case .server(let status): return "The server answered with an error (\(status))."
        case .notSaved: return "The pairing could not be saved on this Mac."
        }
    }
}

struct ComputeServerAddress: Equatable, Sendable {
    var host: String
    var port: UInt16

    /// `192.168.1.20`, `rig.local:5000`, `[fd7a::1]:48391`.
    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The host goes into a header as it is, so nothing that could end a line, or be unseen, is taken.
        guard !text.isEmpty, text.utf8.count <= 300, !text.unicodeScalars.contains(where: {
            $0.properties.isWhitespace || [.control, .format].contains($0.properties.generalCategory) || $0 == "/" || $0 == "@"
        }) else { return nil }
        var host = text, port = PhoneSyncProtocol.defaultPort
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let given = UInt16(rest.dropFirst()), given > 0 else { return nil }
                port = given
            }
        } else if text.filter({ $0 == ":" }).count == 1 {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard let given = UInt16(parts[1]), given > 0 else { return nil }
            host = String(parts[0])
            port = given
        }
        guard !host.isEmpty else { return nil }
        self.host = host
        self.port = port
    }

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    /// Where a server can be reached: the address that was typed, and those it reports for itself, each
    /// once. One it reports that is not a plain host is left out.
    static func hosts(typed: String, reported: [String?]) -> [String] {
        reported.compactMap { $0 }.reduce(into: [typed]) { hosts, host in
            if ComputeServerAddress(host)?.host == host, !hosts.contains(host) { hosts.append(host) }
        }
    }
}

/// Any thread.
final class ComputeServerClient: @unchecked Sendable {
    /// One request and its answer, as bytes. Replaced in tests.
    typealias Exchange = @Sendable (_ request: Data, _ address: ComputeServerAddress, _ timeout: TimeInterval) async throws -> Data

    struct Answer {
        var status: Int
        var headers: [String: String]
        var body: Data
    }

    /// What is known about one pairing while Yap runs: the server's run, and how far ahead its clock is.
    private struct Session {
        var instance: Data
        var offset: Int64
    }

    static let maxAnswerBytes = 4 * 1024 * 1024
    /// A person has to say yes at the server.
    static let approvalTimeout: TimeInterval = 75

    private let exchange: Exchange
    private let lock = NSLock()
    private var sessions: [Data: Session] = [:]
    private var sequence: UInt64 = 0

    init(exchange: @escaping Exchange = { try await ComputeServerClient.overTCP($0, to: $1, timeout: $2) }) {
        self.exchange = exchange
    }

    // MARK: Pairing

    private struct Ping: Decodable {
        var app: String
        var kind: String?
    }

    private struct Grant: Decodable {
        var token: String
        var kind: String?
        var macName: String?
        var macId: String?
        var macE2EEPubKey: Data?
        var host: String?
        var tailscaleHost: String?
    }

    static let kind = "linux-server"

    /// Pairs with the server at `address`. `confirm` is shown the match code and says whether the
    /// terminal there shows the same one.
    func pair(
        _ address: ComputeServerAddress, code: String, lasting: PhoneSyncPairV2.PrivateKey, deviceId: String, deviceName: String,
        confirm: @escaping @Sendable (_ matchCode: String) async -> Bool
    ) async throws -> ComputeServer {
        let ping = try await send("GET", "/v1/ping", to: address, timeout: 8)
        // Said by anybody. What counts comes sealed at the end.
        guard ping.status == 200, let said = try? JSONDecoder().decode(Ping.self, from: ping.body), said.app == "yap",
              said.kind == Self.kind else { throw ComputeServerFailure.notAServer }

        let phone = PhoneSyncPairV2.Phone(lasting: lasting)
        let challenged = try await send(
            "POST", PhoneSyncPairV2.challengePath, headers: ["X-Yap-Accepts": Self.kind], body: JSONEncoder().encode(phone.request),
            to: address, timeout: 10)
        guard challenged.status != 403 else { throw ComputeServerFailure.wrongCode }
        guard challenged.status == 200,
              let response = try? JSONDecoder().decode(PhoneSyncPairV2.ChallengeResponse.self, from: challenged.body)
        else { throw ComputeServerFailure.server(challenged.status) }
        let verified: PhoneSyncPairV2.VerifiedMac
        do {
            verified = try await Task.detached(priority: .userInitiated) { try phone.verify(response, pin: code) }.value
        } catch PhoneSyncPairV2.Failure.notAuthentic {
            throw ComputeServerFailure.wrongCode
        } catch {
            throw ComputeServerFailure.badAnswer
        }

        let finish = try JSONEncoder().encode(verified.finish(deviceId: deviceId, deviceName: deviceName))
        let matchCode = verified.matchCode
        // Asked here while the server asks there. A no on either end closes the connection, which ends it on both.
        let finished = try await withThrowingTaskGroup(of: Answer?.self) { group in
            group.addTask {
                guard await confirm(matchCode) else { throw ComputeServerFailure.declined }
                return nil
            }
            group.addTask { [self] in
                try await send("POST", PhoneSyncPairV2.finishPath, body: finish, to: address, timeout: Self.approvalTimeout)
            }
            defer { group.cancelAll() }
            var answer: Answer?
            for try await part in group {
                if let part, part.status != 200 { throw part.status == 403 ? ComputeServerFailure.declined : .server(part.status) }
                answer = part ?? answer
            }
            return answer
        }
        guard let finished, let sealed = try? JSONDecoder().decode(PhoneSyncPairV2.FinishResponse.self, from: finished.body),
              let plain = try? verified.open(sealed), let grant = try? JSONDecoder().decode(Grant.self, from: plain),
              !grant.token.isEmpty, grant.kind == Self.kind, grant.macId == verified.macId,
              grant.macE2EEPubKey == verified.macE2EEPubKey
        else { throw ComputeServerFailure.badAnswer }
        let hosts = ComputeServerAddress.hosts(typed: address.host, reported: [grant.host, grant.tailscaleHost])
        let name = PhoneSyncText.clean(grant.macName ?? "", limit: 64)
        return ComputeServer(
            id: verified.macId, name: name.isEmpty ? "Linux server" : name, hosts: hosts, port: address.port,
            publicKey: verified.macE2EEPubKey, token: grant.token, pairedAt: Date())
    }

    // MARK: Asking

    private struct ChatRequest: Encodable {
        struct Message: Encodable {
            var role: String
            var content: String
        }
        var messages: [Message]
        var maxTokens: Int
        var temperature: Double
    }

    private struct ChatResponse: Decodable { var content: String }

    /// The server's language model's answer. `maySend` is asked before each address is tried, right before
    /// the messages go out, and again before the answer is handed back.
    func chat(
        _ messages: [[String: String]], maxTokens: Int, temperature: Double, on server: ComputeServer, timeout: TimeInterval,
        maySend: @Sendable () -> Bool
    ) async throws -> String {
        let body = try JSONEncoder().encode(ChatRequest(
            messages: messages.map { .init(role: $0["role"] ?? "user", content: $0["content"] ?? "") },
            maxTokens: maxTokens, temperature: temperature))
        let answer = try await sealed("POST", "/v1/compute/chat", body: body, to: server, timeout: timeout, maySend: maySend)
        guard maySend() else { throw CancellationError() }
        guard let said = try? JSONDecoder().decode(ChatResponse.self, from: answer) else { throw ComputeServerFailure.badAnswer }
        return said.content
    }

    func status(of server: ComputeServer, timeout: TimeInterval = 4) async throws -> ComputeServerStatus {
        let answer = try await sealed("GET", "/v1/compute/capabilities", body: Data(), to: server, timeout: timeout, maySend: { true })
        guard let status = try? JSONDecoder().decode(ComputeServerStatus.self, from: answer) else { throw ComputeServerFailure.badAnswer }
        return status
    }

    /// Has the server forget this Mac. Best effort: one that is off is told nothing.
    func unpair(_ server: ComputeServer) async {
        _ = try? await sealed("POST", "/v1/unpair", body: Data("{}".utf8), to: server, timeout: 4, maySend: { true })
    }

    // MARK: The Seal

    /// Tries each address until one takes a hello, and sends the request there once.
    private func sealed(
        _ method: String, _ path: String, body: Data, to server: ComputeServer, timeout: TimeInterval, maySend: @Sendable () -> Bool
    ) async throws -> Data {
        let keys = PhoneSyncE2EE.Keys(token: server.token)
        let end = ContinuousClock.now.advanced(by: .seconds(timeout))
        func left() throws -> TimeInterval {
            let parts = ContinuousClock.now.duration(to: end).components
            let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            guard seconds > 0 else { throw ComputeServerFailure.unreachable }
            return seconds
        }
        var last: Error = ComputeServerFailure.unreachable
        for host in server.hosts {
            guard maySend() else { throw CancellationError() }
            let address = ComputeServerAddress(host: host, port: server.port)
            do {
                // Nothing of the user's is in this. It shows that the server holds the key, and says its time.
                _ = try await sealedOnce("POST", PhoneSyncE2EE.helloPath, body: Data(), keys: keys, to: address, timeout: min(4, left()))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                last = error
                continue
            }
            for _ in 0..<2 {
                guard maySend() else { throw CancellationError() }
                guard let frame = try await sealedOnce(method, path, body: body, keys: keys, to: address, timeout: left()) else { continue }
                switch frame.status {
                case 200: return frame.body
                case 401: throw ComputeServerFailure.notPaired
                case 503: throw frame.body.range(of: Data("\"busy\"".utf8)) == nil ? ComputeServerFailure.unavailable : .busy
                default: throw ComputeServerFailure.server(frame.status)
                }
            }
            throw ComputeServerFailure.badAnswer
        }
        throw last
    }

    /// Nil when the server did not look at it: it was sealed for another run, or at another time.
    private func sealedOnce(
        _ method: String, _ path: String, body: Data, keys: PhoneSyncE2EE.Keys, to address: ComputeServerAddress, timeout: TimeInterval
    ) async throws -> PhoneSyncE2EE.Frame? {
        var context = PhoneSyncE2EE.Context(method: method, target: path)
        let here = Int64(PhoneSyncE2EE.milliseconds(Date()))
        let header = lock.withLock { () -> PhoneSyncE2EE.Header in
            sequence += 1
            let session = sessions[keys.id]
            return PhoneSyncE2EE.Header(
                direction: .toMac, keys: keys, instance: session?.instance ?? PhoneSyncE2EE.Header.unknownInstance,
                sequence: sequence, timestamp: UInt64(max(0, here + (session?.offset ?? 0))))
        }
        let sealed = try PhoneSyncE2EE.seal(
            PhoneSyncE2EE.Frame(headers: ["content-type": "application/json"], body: body), header: header, context: context, keys: keys)
        let answer = try await send(
            method, path, headers: ["Authorization": PhoneSyncE2EE.Header.authorization(sealed.header)], body: sealed.body,
            to: address, timeout: timeout)
        context.requestSalt = header.salt
        guard answer.status == 200, let envelope = try? PhoneSyncE2EE.envelope(inAnswer: answer.body),
              let opened = try? PhoneSyncE2EE.open(envelope, direction: .toPhone, context: context, keys: keys)
        else {
            // In the clear, so it could be anybody: nothing is concluded from it but that it did not work.
            switch answer.status {
            case 401: throw ComputeServerFailure.notPaired
            case 503: throw ComputeServerFailure.busy
            default: throw ComputeServerFailure.badAnswer
            }
        }
        let there = Int64(clamping: opened.header.timestamp)
        lock.withLock { sessions[keys.id] = Session(instance: opened.header.instance, offset: there - here) }
        return opened.header.kind == .resync ? nil : opened.frame
    }

    // MARK: HTTP

    private func send(
        _ method: String, _ path: String, headers: [String: String] = [:], body: Data = Data(), to address: ComputeServerAddress,
        timeout: TimeInterval
    ) async throws -> Answer {
        let host = address.host.contains(":") ? "[\(address.host)]" : address.host
        var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host):\(address.port)\r\nConnection: close\r\n"
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        guard let answer = Self.parse(try await exchange(Data(head.utf8) + body, address, timeout)) else {
            throw ComputeServerFailure.badAnswer
        }
        return answer
    }

    static func parse(_ data: Data) -> Answer? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)), let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2, first[0].hasPrefix("HTTP/1."), let status = Int(first[1]), (100...599).contains(status) else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = Data(data[end.upperBound...])
        guard headers["content-length"].flatMap(Int.init) == body.count else { return nil }
        return Answer(status: status, headers: headers, body: body)
    }

    /// Plain TCP, as iPhone Sync itself: App Transport Security has no say in it, and what is sent is sealed.
    static func overTCP(_ request: Data, to address: ComputeServerAddress, timeout: TimeInterval) async throws -> Data {
        guard let port = NWEndpoint.Port(rawValue: address.port) else { throw ComputeServerFailure.invalidAddress }
        let one = Connection(NWConnection(host: NWEndpoint.Host(address.host), port: port, using: .tcp), request: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { one.start($0, timeout: timeout) }
        } onCancel: {
            one.finish(.failure(CancellationError()))
        }
    }

    /// One request over one connection. Everything runs on `queue`.
    private final class Connection: @unchecked Sendable {
        private let connection: NWConnection
        private let request: Data
        private let queue = DispatchQueue(label: "yap.compute-server.exchange")
        private var received = Data()
        private var continuation: CheckedContinuation<Data, Error>?
        private var isFinished = false

        init(_ connection: NWConnection, request: Data) {
            self.connection = connection
            self.request = request
        }

        func start(_ continuation: CheckedContinuation<Data, Error>, timeout: TimeInterval) {
            queue.async { [self] in
                guard !isFinished else { return continuation.resume(throwing: CancellationError()) }
                self.continuation = continuation
                connection.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        connection.send(content: request, completion: .contentProcessed { [weak self] error in
                            if error != nil { self?.complete(.failure(ComputeServerFailure.unreachable)) } else { self?.receive() }
                        })
                    case .failed: complete(.failure(ComputeServerFailure.unreachable))
                    default: break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.complete(.failure(ComputeServerFailure.unreachable)) }
            }
        }

        func finish(_ result: Result<Data, Error>) {
            queue.async { self.complete(result) }
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
                guard let self, !isFinished else { return }
                received.append(data ?? Data())
                if received.count > ComputeServerClient.maxAnswerBytes { return complete(.failure(ComputeServerFailure.badAnswer)) }
                if isComplete || error != nil { return complete(received.isEmpty ? .failure(ComputeServerFailure.unreachable) : .success(received)) }
                receive()
            }
        }

        private func complete(_ result: Result<Data, Error>) {
            guard !isFinished else { return }
            isFinished = true
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation?.resume(with: result)
            continuation = nil
        }
    }
}
