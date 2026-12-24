import Foundation
import Network
#if canImport(YapCore)
import YapCore
#endif

// How a Space gets from one device to others nearby. Whoever hosts answers anybody, without asking who it is: a
// Space is open, what is public is public, and everything else is sealed for those it is for. No name of a person
// or a device is on the network.
//
//   every message   what it is (1) ‖ its length (4) ‖ it
//   ask             a catalog, or nothing        → a catalog and the tickets the host has no file for
//   file            a ticket                     → the file, or nothing
//   put             ticket length (1) ‖ ticket ‖ the file    → nothing

enum YapSpaceWord: UInt8 {
    case ask = 1
    case file = 2
    case put = 3
    case answer = 0x81
    case content = 0x82
    case done = 0x83

    /// A message says how long it is before it comes, and nothing longer than this is waited for.
    var maxBytes: Int {
        switch self {
        case .ask, .answer: return YapSpaceCatalog.maxBytes + 64 * 1_024
        case .file: return 128
        case .put, .content: return YapSpaceAsset.Format.splat.maxBytes + 1_024
        case .done: return 0
        }
    }
}

struct YapSpaceAnswer: Codable, Equatable, Sendable {
    let catalog: Data
    let wants: [String]
}

/// Messages over one connection.
final class YapSpaceLine: @unchecked Sendable {
    static let serviceType = "_yap-space._tcp"
    private static let patience: TimeInterval = 30
    private let connection: NWConnection
    private let queue: DispatchQueue

    init(_ connection: NWConnection, on queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
        connection.start(queue: queue)
    }

    deinit { connection.cancel() }

    static func parameters(usesPeerToPeer: Bool) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = usesPeerToPeer
        return parameters
    }

    func close() { connection.cancel() }

    /// Ends the connection when it takes too long, which ends whoever waits for it.
    private func limited<T>(_ body: () async throws -> T) async throws -> T {
        let end = DispatchWorkItem { [weak connection] in connection?.cancel() }
        queue.asyncAfter(deadline: .now() + Self.patience, execute: end)
        defer { end.cancel() }
        return try await body()
    }

    func send(_ word: YapSpaceWord, _ data: Data = Data()) async throws {
        let head = Data([word.rawValue]) + withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) }
        try await push(head)
        var place = data.startIndex
        while place < data.endIndex {
            let next = min(place + 512 * 1_024, data.endIndex)
            try await push(data[place..<next])
            place = next
        }
    }

    private func push(_ data: Data) async throws {
        try await limited {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
            }
        }
    }

    private func read(_ count: Int) async throws -> Data {
        var data = Data()
        while data.count < count {
            let part = min(count - data.count, 512 * 1_024)
            data += try await limited {
                try await withCheckedThrowingContinuation { continuation in
                    connection.receive(minimumIncompleteLength: part, maximumLength: part) { data, _, _, error in
                        if let data, data.count == part { return continuation.resume(returning: data) }
                        continuation.resume(throwing: error ?? YapSpaces.Failure.closed)
                    }
                }
            }
        }
        return data
    }

    func receive(_ allowed: Set<YapSpaceWord>) async throws -> (word: YapSpaceWord, data: Data) {
        let head = try await read(5)
        guard let word = YapSpaceWord(rawValue: head[0]), allowed.contains(word) else { throw YapSpaces.Failure.malformed }
        let count = head.dropFirst().reduce(0) { $0 << 8 | Int($1) }
        guard count <= word.maxBytes else { throw YapSpaces.Failure.tooLarge }
        return (word, count == 0 ? Data() : try await read(count))
    }
}

/// Shows the Spaces of this device to whoever is near. While it is stopped there is no record and no open port.
public final class YapSpaceHost: @unchecked Sendable {
    private static let maxVisitors = 12
    /// What one visitor may ask for before the connection ends.
    private static let maxAsks = 400
    /// Files a visitor may bring, all together.
    private static let maxBrought = 400 * 1_024 * 1_024

    private let engine: YapSpaceEngine
    private let isAllowed: @Sendable () -> Bool
    private let usesPeerToPeer: Bool
    private let queue = DispatchQueue(label: "app.yap.spaces.host", qos: .utility)
    // On `queue`.
    private var listener: NWListener?
    private var visitors: [ObjectIdentifier: YapSpaceLine] = [:]

    /// - Parameter isAllowed: `YapSpaceHosting.isAllowed`, asked before every answer and not only at the start.
    public init(engine: YapSpaceEngine, usesPeerToPeer: Bool = true, isAllowed: @escaping @Sendable () -> Bool) {
        self.engine = engine
        self.usesPeerToPeer = usesPeerToPeer
        self.isAllowed = isAllowed
    }

    deinit { listener?.cancel() }

    public var isRunning: Bool { queue.sync { listener != nil } }
    /// Where it listens, for a test.
    var port: NWEndpoint.Port? { queue.sync { listener?.port } }

    /// Starts or stops, whichever is right now. Stopped means stopped when this returns.
    public func settle() { queue.sync { isAllowed() ? start() : end() } }
    public func stop() { queue.sync { end() } }

    private func end() {
        listener?.service = nil
        listener?.cancel()
        listener = nil
        visitors.values.forEach { $0.close() }
        visitors = [:]
    }

    private func start() {
        guard listener == nil, let new = try? NWListener(using: YapSpaceLine.parameters(usesPeerToPeer: usesPeerToPeer)) else { return }
        // Another name every time, and never that of the Mac.
        new.service = NWListener.Service(name: YapSpaces.hex(YapSpaces.bytes(UUID()).prefix(8)), type: YapSpaceLine.serviceType)
        new.newConnectionHandler = { [weak self, weak new] connection in
            guard let self, let new, self.listener === new, self.visitors.count < Self.maxVisitors, self.isAllowed()
            else { return connection.cancel() }
            self.serve(YapSpaceLine(connection, on: self.queue))
        }
        new.stateUpdateHandler = { [weak self, weak new] state in
            guard let self, let new, self.listener === new, case .failed = state else { return }
            self.end()
        }
        listener = new
        new.start(queue: queue)
    }

    private func serve(_ line: YapSpaceLine) {
        visitors[ObjectIdentifier(line)] = line
        Task.detached(priority: .utility) { [weak self] in
            try? await self?.answer(line)
            line.close()
            self?.queue.async { [weak self] in self?.visitors[ObjectIdentifier(line)] = nil }
        }
    }

    private func answer(_ line: YapSpaceLine) async throws {
        var brought = 0
        for _ in 0..<Self.maxAsks {
            let (word, data) = try await line.receive([.ask, .file, .put])
            guard isAllowed() else { throw YapSpaces.Failure.locked }
            switch word {
            case .ask:
                if !data.isEmpty { try engine.take(YapSpaceCatalog(data: data)) }
                let wants = data.isEmpty ? [] : try engine.missing(onlyShared: true).map(\.ticket)
                try await line.send(.answer, YapSpaces.encode(YapSpaceAnswer(catalog: engine.catalog().data, wants: Array(wants.prefix(200)))))
            case .file:
                let file = String(data: data, encoding: .ascii).flatMap { try? engine.file(for: $0) }
                if let file { try await line.send(.content, file) } else { try await line.send(.done) }
            case .put:
                brought += data.count
                guard brought <= Self.maxBrought, let count = data.first.map({ Int($0) }), data.count > 1 + count,
                      let ticket = String(data: data.dropFirst().prefix(count), encoding: .ascii) else { throw YapSpaces.Failure.malformed }
                try? engine.take(Data(data.dropFirst(1 + count)), for: ticket)
                try await line.send(.done)
            default: throw YapSpaces.Failure.malformed
            }
            guard isAllowed() else { throw YapSpaces.Failure.locked }
        }
    }
}

/// Looks for hosts nearby, and goes to each of them now and then. Only while somebody looks at Spaces.
public final class YapSpaceVisitor: @unchecked Sendable {
    private static let pace: TimeInterval = 12
    /// Without anybody asking for them. Anything larger is fetched when it is opened.
    public static let autoBytes = 12 * 1_024 * 1_024

    private let engine: YapSpaceEngine
    private let isAllowed: @Sendable () -> Bool
    private let usesPeerToPeer: Bool
    private let queue = DispatchQueue(label: "app.yap.spaces.visitor", qos: .utility)
    // On `queue`.
    private var browser: NWBrowser?
    private var hosts: Set<NWEndpoint> = []
    private var visits: [NWEndpoint: Task<Void, Never>] = [:]
    private var timer: DispatchSourceTimer?
    /// Files somebody opened, whatever their size.
    private var asked: Set<String> = []

    public init(engine: YapSpaceEngine, usesPeerToPeer: Bool = true, isAllowed: @escaping @Sendable () -> Bool) {
        self.engine = engine
        self.usesPeerToPeer = usesPeerToPeer
        self.isAllowed = isAllowed
    }

    deinit {
        browser?.cancel()
        timer?.cancel()
        visits.values.forEach { $0.cancel() }
    }

    public var isRunning: Bool { queue.sync { browser != nil } }

    public func start() {
        queue.sync {
            guard browser == nil, isAllowed() else { return }
            let new = NWBrowser(
                for: .bonjour(type: YapSpaceLine.serviceType, domain: nil), using: YapSpaceLine.parameters(usesPeerToPeer: usesPeerToPeer))
            new.browseResultsChangedHandler = { [weak self, weak new] results, _ in
                guard let self, let new, self.browser === new else { return }
                self.hosts = Set(results.map(\.endpoint))
                self.goRound()
            }
            browser = new
            new.start(queue: queue)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.pace, repeating: Self.pace, leeway: .seconds(1))
            timer.setEventHandler { [weak self] in self?.goRound() }
            self.timer = timer
            timer.resume()
        }
    }

    public func stop() {
        queue.sync {
            browser?.cancel()
            browser = nil
            timer?.cancel()
            timer = nil
            visits.values.forEach { $0.cancel() }
            visits = [:]
            hosts = []
            asked = []
        }
    }

    /// Somebody opened something whose file is not here yet.
    public func fetch(_ asset: YapSpaceAsset) {
        queue.async { [weak self] in
            self?.asked.insert(asset.hash)
            self?.goRound()
        }
    }

    public func goRoundNow() { queue.async { [weak self] in self?.goRound() } }

    private func goRound() {
        engine.settle()
        guard browser != nil, isAllowed() else { return }
        for host in hosts where visits[host] == nil {
            visits[host] = Task.detached(priority: .utility) { [weak self] in
                try? await self?.visit(host)
                self?.queue.async { [weak self] in self?.visits[host] = nil }
            }
        }
    }

    /// One visit: what the host shows, then what this device has of the same Spaces, and then the files.
    func visit(_ host: NWEndpoint) async throws {
        let line = YapSpaceLine(NWConnection(to: host, using: YapSpaceLine.parameters(usesPeerToPeer: usesPeerToPeer)), on: queue)
        defer { line.close() }
        try await withTaskCancellationHandler {
            let first = try await ask(line, Data())
            try engine.take(first)
            guard isAllowed() else { throw YapSpaces.Failure.locked }
            let mine = try engine.catalog(only: first.spaceIDs)
            var wants: [String] = []
            if !mine.spaces.isEmpty {
                try await line.send(.ask, mine.data)
                let answer = try YapSpaces.decode(YapSpaceAnswer.self, await line.receive([.answer]).data)
                try engine.take(YapSpaceCatalog(data: answer.catalog))
                wants = answer.wants
            }
            for ticket in wants.prefix(200) {
                guard isAllowed() else { throw YapSpaces.Failure.locked }
                guard ticket.utf8.count <= 100, let file = try? engine.file(for: ticket) else { continue }
                try await line.send(.put, Data([UInt8(ticket.utf8.count)]) + Data(ticket.utf8) + file)
                _ = try await line.receive([.done])
            }
            let asked = queue.sync { self.asked }
            for (ticket, asset, space) in try engine.missing() where first.spaceIDs.contains(space) {
                guard asset.bytes <= Self.autoBytes || asked.contains(asset.hash) else { continue }
                guard isAllowed() else { throw YapSpaces.Failure.locked }
                try await line.send(.file, Data(ticket.utf8))
                let answer = try await line.receive([.content, .done])
                if answer.word == .content { try? engine.take(answer.data, for: ticket) }
            }
        } onCancel: { line.close() }
    }

    private func ask(_ line: YapSpaceLine, _ data: Data) async throws -> YapSpaceCatalog {
        try await line.send(.ask, data)
        return try YapSpaceCatalog(data: YapSpaces.decode(YapSpaceAnswer.self, await line.receive([.answer]).data).catalog)
    }
}
