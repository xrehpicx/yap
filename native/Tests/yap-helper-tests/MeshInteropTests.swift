import CryptoKit
import XCTest
@testable import yap_helper

/// The Mac's side of Chats, with its own folder and its own lock, and a device that speaks what the iPhone
/// speaks. That the iPhone's code is this code is what `MeshTwinTests` holds.
final class MeshInteropTests: XCTestCase {
    private final class Conditions: @unchecked Sendable {
        private let lock = NSLock()
        private var value = YapMeshConditions(isPrivacyLocked: false, visibility: YapperVisibility(), isGhostModeOn: false, isNearbyOn: true)
        var now: YapMeshConditions { lock.withLock { value } }
    }

    private struct Person {
        let root = YapperRoot()
        let card: YapperCard
        init(_ name: String) throws { card = try YapperCard(root: root, name: name, revision: 1) }

        func keys(_ kind: YapperDeviceKind) throws -> YapperMeshKeys {
            let device = YapperDeviceKeys()
            return try YapperMeshKeys(card: card, certificate: device.certificate(kind: kind, signedBy: root), device: device, root: root)
        }
    }

    private func folder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mesh-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private final class MemoryFile: YapperFileStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: Data?
        func read() throws -> Data? { lock.withLock { kept } }
        func write(_ data: Data) throws { lock.withLock { kept = data } }
        func remove() throws { lock.withLock { kept = nil } }
    }

    private struct Mac {
        let gate: PeoplePrivacyGate
        let yapper: YapperModel
        let desk: MeshDesk
        let folder: URL
        var card: YapperCard { yapper.snapshot.card! }
    }

    /// The Mac's own desk, on a vault of its own.
    private func mac(_ contacts: [Person], _ transport: YapMeshTransport, ghost: URL? = nil) throws -> Mac {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), shut = PhoneSyncLiveFlag(false)
        gate.watch { shut.set($0) }
        let vault = YapperVault(secrets: YapperMemorySecrets(), file: MemoryFile(), kind: .mac, isLocked: { shut.isOn })
        try vault.create(name: "Ben")
        for contact in contacts { try vault.take(YapperShare(card: contact.card), trust: .scannedInPerson) }
        let yapper = YapperModel(vault: vault), folder = folder(), name = "mesh-\(UUID().uuidString)"
        gate.watch { [weak yapper] in yapper?.setLocked($0) }
        yapper.setLocked(false)
        yapper.reload()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let desk = MeshDesk(
            gate: gate, yapper: yapper, folder: MeshFolder(directory: folder), secrets: YapperMemorySecrets(), transport: transport,
            defaults: defaults, ghostFile: ghost ?? folder.appendingPathComponent("ghost.json"), isMuted: { false })
        desk.wake()
        addTeardownBlock { desk.stop() }
        return Mac(gate: gate, yapper: yapper, desk: desk, folder: folder)
    }

    private func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isSo: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            if try await isSo() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("not in time: \(what)", file: file, line: line)
    }

    private func texts(_ messages: [YapMeshMessage]) -> [String] {
        messages.map { if case .text(let text) = $0.body { return text } else { return "?" } }
    }

    private func isDelivered(_ message: YapMeshMessage?) -> Bool {
        if case .delivered(over: .loopback, _) = message?.state { return true } else { return false }
    }

    @MainActor
    func testAPhoneAndTheMacShakeHandsWriteEachWayAndKnowThatItArrived() async throws {
        let room = YapMeshLoopbackRoom(), ada = try Person("Ada")
        let mac = try mac([ada], YapMeshLoopbackTransport(room: room))
        XCTAssertTrue(room.advertisements.isEmpty, "silent until somebody turns it on")
        mac.desk.setGhost(GhostState())
        XCTAssertTrue(room.advertisements.isEmpty)
        mac.desk.setNearby(true)
        XCTAssertEqual(room.advertisements.count, 1)

        let ben = mac.card
        let transport = YapMeshLoopbackTransport(room: room), keys = try ada.keys(.iPhone), conditions = Conditions()
        let phone = YapMeshEngine(
            gate: YapMeshGate { false }, folder: MeshFolder(directory: folder()), secrets: YapperMemorySecrets(), transport: transport,
            app: "iPhone", people: { YapMeshPeople(keys: keys, contacts: [ben], met: []) }, conditions: { conditions.now })
        addTeardownBlock { phone.lock() }
        phone.unlock()
        try await phone.send("Are you coming tonight?", to: ben)
        try await eventually("on the Mac") { self.texts(try await mac.desk.messages(with: ada.card)) == ["Are you coming tonight?"] }
        try await mac.desk.send("On my way", to: ada.card)
        try await eventually("on the iPhone") { self.texts(try await phone.messages(with: ben)) == ["Are you coming tonight?", "On my way"] }
        try await eventually("both know") {
            let mine = try await phone.messages(with: ben).first, theirs = try await mac.desk.messages(with: ada.card).last
            return self.isDelivered(mine) && self.isDelivered(theirs)
        }
        try await eventually("the page is told") { mac.desk.status.linked == [ada.card.yapperID] && mac.desk.revision > 0 }

        // The gate of People shuts, and the Mac is gone in the same turn.
        mac.gate.setScreenLocked(true)
        XCTAssertEqual(mac.desk.holdings, .init(isOpen: false, hasTimer: false, isRunning: false, links: 0, strangers: 0))
        XCTAssertEqual(room.advertisements.count, 1, "only the iPhone's")
        do {
            _ = try await mac.desk.messages(with: ada.card)
            XCTFail("read while shut")
        } catch { XCTAssertEqual(error as? YapMesh.Failure, .locked) }
        try await phone.send("Still there?", to: ben)
        mac.gate.setScreenLocked(false)
        try await eventually("it arrives after that") { self.texts(try await mac.desk.messages(with: ada.card)).last == "Still there?" }
    }

    @MainActor
    func testGhostModeAndVisibilitySilenceTheMac() throws {
        let room = YapMeshLoopbackRoom(), mac = try mac([], YapMeshLoopbackTransport(room: room))
        mac.desk.setNearby(true)
        XCTAssertTrue(room.advertisements.isEmpty, "Ghost Mode has not said anything yet")
        mac.desk.setGhost(GhostState())
        XCTAssertEqual(room.advertisements.count, 1)
        mac.desk.setGhost(GhostState(active: true))
        XCTAssertTrue(room.advertisements.isEmpty)
        mac.desk.setGhost(GhostState(active: true, expiresAt: Date() - 1))
        XCTAssertEqual(room.advertisements.count, 1)
        mac.yapper.attempt { try $0.setVisibility(.ghost) }
        RunLoop.main.run(until: Date() + 0.2)
        XCTAssertTrue(room.advertisements.isEmpty)
        mac.yapper.attempt { try $0.setVisibility(.contactsOnly) }
        RunLoop.main.run(until: Date() + 0.2)
        XCTAssertEqual(room.advertisements.count, 1)
        mac.desk.setNearby(false)
        XCTAssertTrue(room.advertisements.isEmpty)
    }

    func testWhatIsSavedOfGhostModeAndCannotBeReadIsUnknown() throws {
        let folder = folder(), file = folder.appendingPathComponent("ghost.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(MeshDesk.savedGhostMode(file), false)
        try JSONEncoder().encode(GhostState(active: true)).write(to: file)
        XCTAssertEqual(MeshDesk.savedGhostMode(file), true)
        try Data("?".utf8).write(to: file)
        XCTAssertNil(MeshDesk.savedGhostMode(file))
    }

    func testTheFolderIsPrivateAndNotInABackup() throws {
        let folder = folder(), mesh = MeshFolder(directory: folder)
        XCTAssertFalse(try mesh.exists())
        let person = try Person("Ada"), secrets = YapperMemorySecrets()
        let store = try YapMeshStore(folder: mesh, secrets: secrets, owner: person.card.identityKey, now: Date())
        defer { store.close() }
        func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        XCTAssertEqual(try mode(folder), 0o700)
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            XCTAssertEqual(try mode(folder.appendingPathComponent(name)), 0o600, name)
        }
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertThrowsError(try MeshFolder().prepare(), "a test does not touch the chats of the user of this Mac")
    }
}
