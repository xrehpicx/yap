import Foundation
import Network
#if canImport(YapCore)
import YapCore
#endif

/// Bonjour over the local network and over Wi-Fi between two devices without one. While it is stopped
/// there is no record, no open port and no question on the network.
public final class YapMeshNetworkTransport: YapMeshTransport, @unchecked Sendable {
    public static let serviceType = "_yap-mesh._tcp"

    private let queue = DispatchQueue(label: "app.yap.mesh.network", qos: .utility)
    private let usesPeerToPeer: Bool
    /// All of this on `queue`.
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var advertisement: YapMeshAdvertisement?
    private var events: (@Sendable (YapMeshTransportEvent) -> Void)?
    private var endpoints: [String: NWEndpoint] = [:]
    /// Dialled, and not connected yet.
    private var pending: [ObjectIdentifier: YapMeshNetworkChannel] = [:]
    private var isListenerDown = false
    private var isBrowserDown = false

    public init(usesPeerToPeer: Bool = true) { self.usesPeerToPeer = usesPeerToPeer }

    deinit {
        listener?.cancel()
        browser?.cancel()
    }

    /// Where it listens, for a test.
    public var port: UInt16? { queue.sync { listener?.port?.rawValue } }
    var pendingCount: Int { queue.sync { pending.count } }

    private func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = usesPeerToPeer
        return parameters
    }

    public func start(advertising: YapMeshAdvertisement, events: @escaping @Sendable (YapMeshTransportEvent) -> Void) {
        queue.sync {
            advertisement = advertising
            self.events = events
            if let listener, !isListenerDown { listener.service = Self.service(advertising) } else { listen() }
            if browser == nil || isBrowserDown { browse() }
        }
    }

    public func stop() {
        queue.sync {
            // Before the listener goes, or its record may stay a moment longer.
            listener?.service = nil
            listener?.cancel()
            browser?.cancel()
            listener = nil
            browser = nil
            advertisement = nil
            events = nil
            endpoints = [:]
            pending.values.forEach { $0.close() }
            pending = [:]
        }
    }

    private static func service(_ advertisement: YapMeshAdvertisement) -> NWListener.Service {
        NWListener.Service(
            name: advertisement.token.hex, type: serviceType, txtRecord: NWTXTRecord(advertisement.record))
    }

    private func listen() {
        listener?.cancel()
        listener = nil
        isListenerDown = false
        guard let advertisement, let new = try? NWListener(using: parameters()) else { return report() }
        new.service = Self.service(advertisement)
        // This limit counts down for good and knows nothing of who has left. How many strangers there may be
        // at once is for `YapMeshEngine.answer` to say, which closes those above it.
        new.newConnectionLimit = NWListener.InfiniteConnectionLimit
        new.newConnectionHandler = { [weak self, weak new] connection in
            guard let self, let new, self.listener === new, let events = self.events else { return connection.cancel() }
            events(.incoming(YapMeshNetworkChannel(connection, on: self.queue)))
        }
        new.stateUpdateHandler = { [weak self, weak new] state in
            guard let self, let new, self.listener === new else { return }
            switch state {
            case .ready: self.isListenerDown = false
            case .waiting, .failed: self.isListenerDown = true
            default: return
            }
            self.report()
        }
        listener = new
        new.start(queue: queue)
    }

    private func browse() {
        browser?.cancel()
        isBrowserDown = false
        let new = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: parameters())
        new.browseResultsChangedHandler = { [weak self, weak new] results, _ in
            guard let self, let new, self.browser === new else { return }
            self.show(results)
        }
        new.stateUpdateHandler = { [weak self, weak new] state in
            guard let self, let new, self.browser === new else { return }
            switch state {
            case .ready: self.isBrowserDown = false
            case .waiting, .failed: self.isBrowserDown = true
            default: return
            }
            self.report()
        }
        browser = new
        new.start(queue: queue)
    }

    private func report() { events?(.available(listener != nil && !isListenerDown && !isBrowserDown)) }

    private func show(_ results: Set<NWBrowser.Result>) {
        var found: [String: NWEndpoint] = [:], sightings: [YapMeshSighting] = []
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let record) = result.metadata,
                  let seen = YapMeshAdvertisement(record: record.dictionary), seen.token != advertisement?.token,
                  found[name] == nil
            else { continue }
            found[name] = result.endpoint
            sightings.append(YapMeshSighting(id: name, advertisement: seen))
        }
        endpoints = found
        events?(.sighted(sightings))
    }

    public func dial(_ sighting: YapMeshSighting) async throws -> YapMeshChannel {
        try await dial { $0.endpoints[sighting.id] }
    }

    /// `stop()` ends it at once, and so does cancelling the task.
    func dial(_ endpoint: (YapMeshNetworkTransport) -> NWEndpoint?) async throws -> YapMeshChannel {
        let channel: YapMeshNetworkChannel = try queue.sync {
            guard listener != nil, let endpoint = endpoint(self) else { throw YapMesh.Failure.closed }
            let new = YapMeshNetworkChannel(NWConnection(to: endpoint, using: parameters()), on: queue)
            pending[ObjectIdentifier(new)] = new
            return new
        }
        let result: Result<Void, Error>
        do {
            result = .success(try await withTaskCancellationHandler { try await channel.ready() } onCancel: { channel.close() })
        } catch { result = .failure(error) }
        // Not there any more: it was stopped in the moment in which it connected.
        guard queue.sync(execute: { pending.removeValue(forKey: ObjectIdentifier(channel)) }) != nil else {
            channel.close()
            throw YapMesh.Failure.closed
        }
        try result.get()
        return channel
    }
}

/// Messages over one connection, each with its length in front, two bytes.
public final class YapMeshNetworkChannel: YapMeshChannel, @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var isReady = false
    private var isOver = false
    private var waiting: [CheckedContinuation<Void, Error>] = []

    public init(_ connection: NWConnection, on queue: DispatchQueue) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.settle(nil)
            case .failed(let error), .waiting(let error):
                // One that waits for a network would hold the other side up. It is dialled again later.
                self?.settle(error)
                self?.connection.cancel()
            case .cancelled: self?.settle(YapMesh.Failure.closed)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    deinit { connection.cancel() }

    private func settle(_ error: Error?) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            if error == nil { isReady = true } else { isOver = true }
            defer { self.waiting = [] }
            return self.waiting
        }
        for one in waiting { if let error { one.resume(throwing: error) } else { one.resume() } }
    }

    func ready() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = lock.withLock { () -> Result<Void, Error>? in
                if isOver { return .failure(YapMesh.Failure.closed) }
                if isReady { return .success(()) }
                waiting.append(continuation)
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }

    public var kind: YapMeshTransportKind {
        let names = connection.currentPath?.availableInterfaces.map(\.name) ?? []
        return names.first.map { $0.hasPrefix("awdl") || $0.hasPrefix("llw") } == true ? .peerToPeer : .lan
    }

    public func send(_ bytes: Data) async throws {
        guard bytes.count <= Int(UInt16.max) else { throw YapMesh.Failure.tooLarge }
        var writer = YapMeshWriter()
        writer.number(UInt16(bytes.count))
        writer.raw(bytes)
        let message = writer.data
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: message, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func read(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count { return continuation.resume(returning: data) }
                continuation.resume(throwing: error ?? YapMesh.Failure.closed)
            }
        }
    }

    public func receive(atMost limit: Int) async throws -> Data {
        var reader = YapMeshReader(try await read(2))
        let length: UInt16 = try reader.number()
        guard length <= limit else { throw YapMesh.Failure.tooLarge }
        return try await read(Int(length))
    }

    public func close() { connection.cancel() }
}
