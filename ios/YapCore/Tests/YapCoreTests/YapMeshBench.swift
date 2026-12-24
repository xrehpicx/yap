import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import YapCore
@testable import YapMesh

/// Devices of made-up people for the tests of Chats. Every one has a store on the disk, in a folder of the
/// test's own, and keys that are gone with it.
enum YapMeshBench {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date = YapMeshBench.start) { self.value = value }
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    struct Person {
        let root: YapperRoot
        let card: YapperCard

        init(_ name: String, root: YapperRoot = YapperRoot()) throws {
            self.root = root
            card = try YapperCard(root: root, name: name, revision: 1)
        }

        func keys(
            _ kind: YapperDeviceKind = .iPhone, device: YapperDeviceKeys = YapperDeviceKeys(), now: Date = YapMeshBench.start,
            lifetime: TimeInterval = YapperDeviceCert.lifetime
        ) throws -> YapperMeshKeys {
            try YapperMeshKeys(
                card: card, certificate: device.certificate(kind: kind, signedBy: root, now: now, lifetime: lifetime),
                device: device, root: root)
        }
    }

    /// Without a test whoever asked for it removes it.
    static func folder(_ test: XCTestCase?) -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-mesh-\(UUID().uuidString)", isDirectory: true)
        test?.addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// One device without links: what is exchanged is handed over by the test.
    final class Device {
        let person: Person
        let keys: YapperMeshKeys
        let clock: Clock
        let folder: URL
        let secrets = YapperMemorySecrets()
        private(set) var room: YapMeshMailroom
        private let contacts: [Person]
        var others: [Person] { contacts }

        init(
            _ test: XCTestCase?, _ person: Person, _ contacts: [Person], clock: Clock = Clock(), kind: YapperDeviceKind = .iPhone,
            keys: YapperMeshKeys? = nil
        ) throws {
            self.person = person
            self.contacts = contacts
            self.clock = clock
            self.keys = try keys ?? person.keys(kind)
            folder = YapMeshBench.folder(test)
            room = try Self.open(folder, secrets, self.keys, contacts, clock)
        }

        private static func open(
            _ folder: URL, _ secrets: YapperMemorySecrets, _ keys: YapperMeshKeys, _ contacts: [Person], _ clock: Clock
        ) throws -> YapMeshMailroom {
            try YapMeshMailroom(
                store: YapMeshStore(
                    folder: YapMeshFolder(directory: folder), secrets: secrets, owner: keys.card.identityKey, now: clock.now),
                keys: keys, contacts: contacts.map(\.card), met: Set(contacts.map(\.card.identityKey)), now: { clock.now })
        }

        /// As after Yap was started again.
        func reopen() throws {
            room.store.close()
            room = try Self.open(folder, secrets, keys, contacts, clock)
        }

        /// As after Yap was deleted and installed again: the keys are there, and the chats are not.
        func loseChats() throws {
            room.store.close()
            try YapMeshFolder(directory: folder).remove()
            room = try Self.open(folder, secrets, keys, contacts, clock)
        }

        func peer(_ app: String = "test") -> YapMeshPeer {
            YapMeshPeer(
                identityKey: person.card.identityKey,
                hello: YapMeshHello(
                    certificate: keys.certificate, roster: room.roster, cardRevision: 1, token: Data(count: 8), app: app))
        }

        @discardableResult
        func say(_ text: String, to other: Person) throws -> Data { try room.send(text, to: other.card.identityKey) }

        /// A file of `bytes` bytes, sealed and sent like the engine does it.
        @discardableResult
        func share(
            _ file: Data, to other: Person, kind: YapMeshAttachment.Kind = .photo, caption: String = "", expires: Date? = nil,
            thumbnail: Data = Data("a small picture".utf8), transcript: YapMeshAttachment.Transcript? = nil
        ) throws -> Data {
            let id = YapMesh.randomBytes(16), key = YapMesh.randomBytes(32), sealed = try YapMeshBlob.seal(file, id: id, key: key)
            let attachment = YapMeshAttachment(
                id: id, kind: kind, mime: "image/jpeg", bytes: file.count, digest: sealed.digest, key: key, thumbnail: thumbnail,
                transcript: transcript,
                attribution: .init(owner: person.card.identityKey, source: .camera, time: clock.now, device: keys.certificate.kind),
                expires: expires)
            return try room.send(attachment, sealed.pieces, caption: caption, to: other.card.identityKey, replyTo: nil)
        }

        func file(_ id: Data) throws -> Data { try room.file(of: id) }
        /// What is on the disk beside the store.
        var files: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("Blobs").path)) ?? []).sorted()
        }

        func chat(_ other: Person) -> Data { YapMesh.conversation(person.card.identityKey, other.card.identityKey) }
        func messages(_ other: Person, limit: Int = 100_000) throws -> [YapMeshMessage] {
            try room.store.messages(chat(other), me: person.card.identityKey, limit: limit)
        }
        func texts(_ other: Person) throws -> [String] { try messages(other).map(\.words) }
        func order(_ other: Person) throws -> [YapMeshPlace] { try room.store.order(chat(other)) }
        func count(_ sql: String) throws -> Int64 { try room.store.db.int(sql) }
    }

    struct Endless: Error {}

    /// Two devices are in reach until neither has anything more to say. `loses` drops a frame on its way, and
    /// `limit` ends it after so many.
    @discardableResult
    static func meet(
        _ a: Device, _ b: Device, kind: YapMeshTransportKind = .lan, limit: Int = .max, loses: (YapMeshFrame) -> Bool = { _ in false }
    ) throws -> [YapMeshFrame] {
        let devices = [a, b]
        let exchanges = [try a.room.begin(b.peer(), over: kind), try b.room.begin(a.peer(), over: kind)]
        var said: [YapMeshFrame] = []
        var toward: [[YapMeshFrame]] = [[], []]
        func pump() throws { for side in 0...1 { toward[1 - side] += try devices[side].room.pump(exchanges[side]) } }
        try pump()
        while said.count < limit {
            guard let side = [0, 1].first(where: { !toward[$0].isEmpty }) else {
                try pump()
                if toward.allSatisfy(\.isEmpty) { return said }
                continue
            }
            // Two devices that never come to an end would talk for as long as they are near.
            guard said.count < 50_000 else { throw Endless() }
            // Through its bytes, as over a link.
            let frame = try YapMeshFrame(data: toward[side].removeFirst().data)
            said.append(frame)
            if loses(frame) { continue }
            toward[1 - side] += try devices[side].room.handle(frame, exchanges[side]).frames
        }
        return said
    }

    // MARK: Whole engines

    final class Conditions: @unchecked Sendable {
        private let lock = NSLock()
        private var value = YapMeshConditions(
            isPrivacyLocked: false, visibility: YapperVisibility(), isGhostModeOn: false, isNearbyOn: true)
        var now: YapMeshConditions { lock.withLock { value } }
        func set(_ change: (inout YapMeshConditions) -> Void) { lock.withLock { change(&value) } }
    }

    final class Yap: @unchecked Sendable {
        let person: Person
        let keys: YapperMeshKeys
        let conditions = Conditions()
        /// What is saved of Privacy Lock.
        let isSavedLocked = Flag(false)
        let folder: URL
        let secrets = YapperMemorySecrets()
        let transport: YapMeshTransport
        let engine: YapMeshEngine
        private let lock = NSLock()
        private var seen = YapMeshStatus()
        private var known: [YapperCard]
        private var inPerson: Set<Data>

        var status: YapMeshStatus { lock.withLock { seen } }
        var contacts: [YapperCard] {
            get { lock.withLock { known } }
            set { lock.withLock { known = newValue } }
        }
        /// Those of them who were met in person: all, until a test says otherwise.
        var met: Set<Data> {
            get { lock.withLock { inPerson } }
            set { lock.withLock { inPerson = newValue } }
        }

        init(
            _ test: XCTestCase, _ person: Person, _ contacts: [Person], _ transport: YapMeshTransport, kind: YapperDeviceKind = .iPhone,
            keys: YapperMeshKeys? = nil, folder: URL? = nil
        ) throws {
            self.person = person
            self.transport = transport
            self.keys = try keys ?? person.keys(kind, now: Date())
            self.folder = folder ?? YapMeshBench.folder(test)
            known = contacts.map(\.card)
            inPerson = Set(contacts.map(\.card.identityKey))
            let conditions = conditions, saved = isSavedLocked, mine = self.keys
            let box = Box()
            engine = YapMeshEngine(
                gate: YapMeshGate { saved.isOn }, folder: YapMeshFolder(directory: self.folder), secrets: secrets, transport: transport,
                app: "test", people: { YapMeshPeople(keys: mine, contacts: box.yap?.contacts ?? [], met: box.yap?.met ?? []) }, conditions: { conditions.now })
            box.yap = self
            engine.observe(changed: {}, status: { status in box.yap?.saw(status) })
            let engine = engine
            test.addTeardownBlock { engine.lock() }
        }

        private final class Box: @unchecked Sendable { weak var yap: Yap? }
        private func saw(_ status: YapMeshStatus) { lock.withLock { seen = status } }

        func messages(_ other: Person) async throws -> [YapMeshMessage] { try await engine.messages(with: other.card, limit: 1_000) }
        func texts(_ other: Person) async throws -> [String] { try await messages(other).map(\.words) }
    }
}

extension YapMeshMessage {
    var words: String { if case .text(let text) = body { return text } else { return "?" } }
    var isDelivered: Bool {
        switch state {
        case .delivered, .read: return true
        default: return false
        }
    }
    var media: YapMeshMedia? { if case .media(let media) = body { return media } else { return nil } }
    var removal: YapMeshRemoval? { if case .removed(let why, _) = body { return why } else { return nil } }
}

extension XCTestCase {
    /// Waits for something that happens on another thread.
    func eventually(
        _ what: String, within seconds: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line,
        _ isSo: () async throws -> Bool
    ) async rethrows {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if try await isSo() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("not in time: \(what)", file: file, line: line)
    }
}

func XCTAssertMeshFailure<T>(
    _ expected: YapMesh.Failure, _ body: @autoclosure () throws -> T, _ message: String = "", file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertThrowsError(try body(), message, file: file, line: line) {
        XCTAssertEqual($0 as? YapMesh.Failure, expected, message, file: file, line: line)
    }
}
