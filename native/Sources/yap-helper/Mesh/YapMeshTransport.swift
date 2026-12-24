import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// What anybody in reach can see of this device.
public struct YapMeshAdvertisement: Equatable, Sendable {
    /// Another one every ten minutes. It is also the name of the service, never that of the device.
    public var token: Data
    public var ownTag: Data
    public var tags: [Data]
    /// Only for Public.
    public var name: String?

    private static let tagsInOneKey = 45

    /// As a Bonjour record.
    public var record: [String: String] {
        var record = ["v": "1", "id": token.hex, "o": ownTag.hex]
        if let name { record["n"] = String(name.prefix(48)) }
        for (index, start) in stride(from: 0, to: tags.count, by: Self.tagsInOneKey).enumerated() {
            record["t\(index)"] = tags[start..<min(start + Self.tagsInOneKey, tags.count)].reduce(Data(), +).base64EncodedString()
        }
        return record
    }

    public init(token: Data, ownTag: Data, tags: [Data], name: String? = nil) {
        self.token = token
        self.ownTag = ownTag
        self.tags = tags
        self.name = name
    }

    /// Nil when it is not one of these.
    public init?(record: [String: String]) {
        func hex(_ key: String, _ count: Int) -> Data? {
            guard let digits = record[key].map({ Array($0.utf8) }), digits.count == count * 2 else { return nil }
            var bytes = Data()
            for index in stride(from: 0, to: digits.count, by: 2) {
                guard let byte = UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16) else { return nil }
                bytes.append(byte)
            }
            return bytes
        }
        guard let token = hex("id", YapMeshHello.tokenBytes), let own = hex("o", YapperTag.bytes) else { return nil }
        self.token = token
        ownTag = own
        tags = []
        for index in 0..<3 {
            guard let packed = record["t\(index)"].flatMap({ $0.utf8.count <= 255 ? Data(base64Encoded: $0) : nil }) else { break }
            for start in stride(from: 0, to: packed.count - packed.count % YapperTag.bytes, by: YapperTag.bytes) {
                tags.append(packed.subdata(in: start..<start + YapperTag.bytes))
            }
        }
        name = record["n"].map(YapperName.name)
    }
}

/// Something that looks like a Yap nearby. A hint and no more.
public struct YapMeshSighting: Sendable, Identifiable {
    /// The transport's own name for it.
    public let id: String
    public let advertisement: YapMeshAdvertisement

    public init(id: String, advertisement: YapMeshAdvertisement) {
        self.id = id
        self.advertisement = advertisement
    }
}

/// Whole messages, one way and the other. Knows nothing of what is in them.
public protocol YapMeshChannel: AnyObject, Sendable {
    var kind: YapMeshTransportKind { get }
    func send(_ bytes: Data) async throws
    /// Throws when the message says that it is longer than this, without waiting for it.
    func receive(atMost limit: Int) async throws -> Data
    /// At once, from any thread. Whoever waits for a message gets an error.
    func close()
}

public enum YapMeshTransportEvent: Sendable {
    /// All there are now.
    case sighted([YapMeshSighting])
    case incoming(YapMeshChannel)
    /// Whether it can be used at all.
    case available(Bool)
}

public protocol YapMeshTransport: AnyObject, Sendable {
    /// Shows `advertising` and looks for others, in place of what it did before. What was dialled or
    /// taken in already goes on.
    func start(advertising: YapMeshAdvertisement, events: @escaping @Sendable (YapMeshTransportEvent) -> Void)
    func dial(_ sighting: YapMeshSighting) async throws -> YapMeshChannel
    /// No record, no listener and no looking, when this returns.
    func stop()
}

// MARK: - Inside one process

/// A pipe with two ends.
public final class YapMeshLoopbackChannel: YapMeshChannel, @unchecked Sendable {
    public let kind = YapMeshTransportKind.loopback
    private let lock = NSLock()
    private var waiting: [Data] = []
    private var receiver: CheckedContinuation<Data, Error>?
    private var isClosed = false
    /// Until it is closed.
    private var other: YapMeshLoopbackChannel?
    /// For a test: what this end has sent, but for what comes after the first megabytes.
    private var log: [Data] = []
    private var logged = 0
    private static let mostLogged = 8 * 1_024 * 1_024

    public init() {}

    public static func pair() -> (YapMeshLoopbackChannel, YapMeshLoopbackChannel) {
        let a = YapMeshLoopbackChannel(), b = YapMeshLoopbackChannel()
        a.other = b
        b.other = a
        return (a, b)
    }

    public var sent: [Data] { lock.withLock { log } }

    public func send(_ bytes: Data) async throws {
        let other = try lock.withLock { () -> YapMeshLoopbackChannel in
            guard !isClosed, let other = self.other else { throw YapMesh.Failure.closed }
            if logged < Self.mostLogged {
                log.append(bytes)
                logged += bytes.count
            }
            return other
        }
        other.take(bytes)
    }

    private func take(_ bytes: Data) {
        let receiver = lock.withLock { () -> CheckedContinuation<Data, Error>? in
            guard !isClosed else { return nil }
            guard let receiver = self.receiver else {
                waiting.append(bytes)
                return nil
            }
            self.receiver = nil
            return receiver
        }
        receiver?.resume(returning: bytes)
    }

    public func receive(atMost limit: Int) async throws -> Data {
        let message = try await next()
        guard message.count <= limit else { throw YapMesh.Failure.tooLarge }
        return message
    }

    private func next() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let result = lock.withLock { () -> Result<Data, Error>? in
                if !waiting.isEmpty { return .success(waiting.removeFirst()) }
                guard !isClosed, receiver == nil else { return .failure(YapMesh.Failure.closed) }
                receiver = continuation
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }

    public func close() { shut()?.shut() }

    @discardableResult
    private func shut() -> YapMeshLoopbackChannel? {
        let (receiver, other) = lock.withLock { () -> (CheckedContinuation<Data, Error>?, YapMeshLoopbackChannel?) in
            isClosed = true
            defer {
                self.receiver = nil
                self.other = nil
            }
            return (self.receiver, self.other)
        }
        receiver?.resume(throwing: YapMesh.Failure.closed)
        return other
    }
}

/// The room that loopback transports are in.
public final class YapMeshLoopbackRoom: @unchecked Sendable {
    private let lock = NSLock()
    private var present: [ObjectIdentifier: YapMeshLoopbackTransport] = [:]

    public init() {}

    fileprivate func update(_ transport: YapMeshLoopbackTransport, isHere: Bool) {
        let all = lock.withLock { () -> [YapMeshLoopbackTransport] in
            present[ObjectIdentifier(transport)] = isHere ? transport : nil
            return Array(present.values)
        }
        for one in all {
            one.see(all.filter { $0 !== one }.compactMap { other in
                other.shown.map { YapMeshSighting(id: other.name, advertisement: $0) }
            })
        }
    }

    fileprivate func transport(_ name: String) -> YapMeshLoopbackTransport? {
        lock.withLock { present.values.first { $0.name == name } }
    }

    /// What everybody here shows, for a test.
    public var advertisements: [YapMeshAdvertisement] { lock.withLock { present.values.compactMap(\.shown) } }
}

public final class YapMeshLoopbackTransport: YapMeshTransport, @unchecked Sendable {
    fileprivate let name = UUID().uuidString
    private let room: YapMeshLoopbackRoom
    private let lock = NSLock()
    private var advertisement: YapMeshAdvertisement?
    private var events: (@Sendable (YapMeshTransportEvent) -> Void)?

    public init(room: YapMeshLoopbackRoom) { self.room = room }

    public var shown: YapMeshAdvertisement? { lock.withLock { advertisement } }
    public var isRunning: Bool { shown != nil }

    public func start(advertising: YapMeshAdvertisement, events: @escaping @Sendable (YapMeshTransportEvent) -> Void) {
        lock.withLock {
            advertisement = advertising
            self.events = events
        }
        events(.available(true))
        room.update(self, isHere: true)
    }

    public func stop() {
        lock.withLock {
            advertisement = nil
            events = nil
        }
        room.update(self, isHere: false)
    }

    fileprivate func see(_ sightings: [YapMeshSighting]) { lock.withLock { events }?(.sighted(sightings)) }

    /// Somebody connects, whoever it is.
    public func connect() throws -> YapMeshChannel {
        guard let events = lock.withLock({ events }) else { throw YapMesh.Failure.closed }
        let (mine, theirs) = YapMeshLoopbackChannel.pair()
        events(.incoming(mine))
        return theirs
    }

    public func dial(_ sighting: YapMeshSighting) async throws -> YapMeshChannel {
        guard isRunning, let other = room.transport(sighting.id) else { throw YapMesh.Failure.closed }
        return try other.connect()
    }
}
