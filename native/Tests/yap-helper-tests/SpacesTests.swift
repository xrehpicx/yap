import AppKit
import Network
import SwiftUI
import XCTest
@testable import yap_helper

/// Spaces, Dimensions and the table on the Mac: the same code as on the iPhone, held to this Mac's own lock.
final class SpacesTwinTests: XCTestCase {
    private var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func testSpacesAreTheSameOnBothSides() throws {
        let mine = repository.appendingPathComponent("native/Sources/yap-helper/Spaces")
        let theirs = repository.appendingPathComponent("ios/YapCore/Sources/YapSpaces")
        guard FileManager.default.fileExists(atPath: theirs.path) else { throw XCTSkip("no iOS sources here") }
        func names(_ folder: URL) throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) }
        let scene = "YapSpaceScene.swift", shared = try names(mine).filter { $0.hasPrefix("Yap") && $0 != scene }
        XCTAssertEqual(shared, try names(theirs).subtracting(["YapSpaceFolder.swift", "YapTableChime.swift"]))
        XCTAssertEqual(shared.count, 12)
        for name in shared {
            XCTAssertTrue(try Data(contentsOf: mine.appendingPathComponent(name)) == Data(contentsOf: theirs.appendingPathComponent(name)), name)
        }
        XCTAssertTrue(try Data(contentsOf: mine.appendingPathComponent(scene)) == Data(contentsOf: repository.appendingPathComponent("ios/Yap/Views/\(scene)")))
    }

    /// The iPhone has a copy of the chime of the meeting rooms.
    func testTheTableSessionChimeIsTheOneOfTheRooms() throws {
        let mac = try String(contentsOf: repository.appendingPathComponent("native/Sources/yap-helper/Meeting/Collab/CollabAcousticChime.swift"), encoding: .utf8)
        let url = repository.appendingPathComponent("ios/YapCore/Sources/YapSpaces/YapTableChime.swift")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("no iOS sources here") }
        let phone = try String(contentsOf: url, encoding: .utf8)
        func modem(_ text: String, _ start: String, _ end: String) throws -> String {
            let from = try XCTUnwrap(text.range(of: start)), to = try XCTUnwrap(text[from.upperBound...].range(of: end))
            return String(text[from.upperBound..<to.lowerBound]).replacingOccurrences(of: "public ", with: "")
                .replacingOccurrences(of: "YapTableChimeDetection", with: "CollabChimeDetection")
        }
        XCTAssertEqual(
            try modem(phone, "enum YapTableChime {", "struct YapTableChimeDetection"), try modem(mac, "enum CollabChimeModem {", "struct CollabChimeDetection"))
    }
}

final class SpacesTests: XCTestCase {
    /// A Mac with somebody's ID on it, a room for the links of Chats, and nothing of the user's.
    private final class Mac {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false)
        let isMuted = PhoneSyncLiveFlag(false)
        let files = YapSpaceMemoryFiles()
        let vault: YapperVault
        let mesh: MeshDesk
        let desk: SpacesDesk
        var card: YapperCard { mesh.yapper.snapshot.card! }
        var share: YapperShare { mesh.yapper.snapshot.share! }

        init(_ name: String, _ room: YapMeshLoopbackRoom, in folder: URL) throws {
            let gate = gate, isMuted = isMuted, home = folder.appendingPathComponent(UUID().uuidString), isShut = PhoneSyncLiveFlag(false)
            gate.watch { isShut.set($0) }
            let vault = YapperVault(
                secrets: YapperMemorySecrets(), file: YapperFile(directory: home.appendingPathComponent("id")), kind: .mac, isLocked: { isShut.isOn })
            self.vault = vault
            let model = YapperModel(vault: vault)
            let defaults = UserDefaults(suiteName: "yap-spaces-\(UUID().uuidString)")!
            mesh = MeshDesk(
                gate: gate, yapper: model, folder: MeshFolder(directory: home.appendingPathComponent("mesh")), secrets: YapperMemorySecrets(),
                transport: YapMeshLoopbackTransport(room: room), defaults: defaults, ghostFile: home.appendingPathComponent("ghost.json"),
                isMuted: { isMuted.isOn })
            desk = SpacesDesk(mesh: mesh, files: files, usesPeerToPeer: false)
            model.setLocked(false)
            model.attempt { try $0.create(name: name) }
            model.reload()
            mesh.setGhost(GhostState())
            mesh.setNearby(true)
        }

        func knows(_ other: Mac) { mesh.yapper.attempt { _ = try $0.take(other.share, trust: .scannedInPerson) } }
    }

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-spaces-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func eventually(_ what: String, within seconds: TimeInterval = 30, _ isSo: () throws -> Bool) async rethrows {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if try isSo() { return }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTFail("not in time: \(what)")
    }

    // MARK: Host

    @MainActor
    func testHostIsOffUntilSomebodyTurnsItOn() throws {
        let mac = try Mac("Ada", YapMeshLoopbackRoom(), in: folder)
        defer { mac.desk.stop() }
        XCTAssertFalse(mac.desk.isLocked)
        XCTAssertFalse(mac.desk.contents.isHostOn)
        XCTAssertFalse(mac.desk.isHosting)
        mac.desk.setHost(true)
        XCTAssertTrue(mac.desk.isHosting)
        mac.desk.setHost(false)
        XCTAssertFalse(mac.desk.isHosting)
    }

    /// When any of these returns there is no port, no record, and nothing in memory.
    @MainActor
    func testTheHostGoesWithEveryLockOfThisMac() throws {
        let mac = try Mac("Ada", YapMeshLoopbackRoom(), in: folder)
        defer { mac.desk.stop() }
        mac.desk.attempt { try $0.addSpace(name: "Studio") }
        mac.desk.setHost(true)
        func gone(_ why: String) {
            XCTAssertFalse(mac.desk.isHosting, why)
            XCTAssertTrue(mac.desk.isLocked, why)
            XCTAssertTrue(mac.desk.contents.rooms.isEmpty, why)
            XCTAssertThrowsError(try mac.desk.engine.catalog(), why)
            XCTAssertNil(mac.desk.engine.isHostOn, why)
        }
        mac.gate.setScreenLocked(true)
        gone("the screen is locked")
        mac.gate.setScreenLocked(false)
        XCTAssertTrue(mac.desk.isHosting, "and it is back")
        XCTAssertEqual(mac.desk.contents.rooms.map(\.space.name), ["Studio"])
        mac.isMuted.set(true)
        XCTAssertThrowsError(try mac.desk.engine.catalog(), "before anybody has said so")
        mac.mesh.privacyChanged()
        gone("Privacy Mute")
        mac.isMuted.set(false)
        mac.mesh.privacyChanged()
        XCTAssertTrue(mac.desk.isHosting)
    }

    @MainActor
    func testAGhostDoesNotHost() throws {
        let mac = try Mac("Ada", YapMeshLoopbackRoom(), in: folder)
        defer { mac.desk.stop() }
        mac.desk.setHost(true)
        mac.mesh.setGhost(GhostState(active: true))
        XCTAssertFalse(mac.desk.isHosting)
        XCTAssertTrue(mac.desk.contents.isHostOn, "the switch stays")
        mac.mesh.setGhost(GhostState())
        XCTAssertTrue(mac.desk.isHosting)
    }

    @MainActor
    func testNothingOfASpaceIsOnTheDiskInTheClear() throws {
        let mac = try Mac("Ada", YapMeshLoopbackRoom(), in: folder), files = SpaceFolder(directory: folder.appendingPathComponent("Spaces"))
        defer { mac.desk.stop() }
        try files.write(Data([1, 2, 3]), "a-test")
        XCTAssertEqual(try files.read("a-test"), Data([1, 2, 3]))
        XCTAssertEqual(try files.names(), ["a-test"])
        XCTAssertThrowsError(try SpaceFolder().write(Data(), "x"), "never the user's own")
        mac.desk.attempt { try $0.addSpace(name: "Secret Lair") }
        XCTAssertNil(mac.files.bytes.range(of: Data("Secret Lair".utf8)))
    }

    // MARK: The table

    /// Two Macs over the real links of Chats: the chime, the words, and a ghost who takes nobody along.
    @MainActor
    func testATableSessionOverTheLinksOfChats() async throws {
        let room = YapMeshLoopbackRoom(), ada = try Mac("Ada", room, in: folder), ben = try Mac("Ben", room, in: folder), cat = try Mac("Cat", room, in: folder)
        let all = [ada, ben, cat]
        defer { for mac in all { mac.desk.stop(); mac.mesh.stop() } }
        for (one, other) in [(ada, ben), (ben, ada), (ada, cat), (cat, ada)] { one.knows(other) }
        await eventually("linked") { ada.mesh.status.near.count == 2 }
        let sessions = all.map(\.desk.table.session)
        for mac in all { mac.desk.voice.obstacle = { "no microphone in a test" } }
        var chimes: [UInt32] = []
        sessions[0].playChime = { chimes.append($0) }
        ada.desk.table.start(title: "Planning", group: "", inviting: [ben.card, cat.card])
        XCTAssertEqual(sessions[0].group, "Ben and Cat")
        for other in sessions.dropFirst() {
            await eventually("asked") { !other.invitations.isEmpty }
            let before = chimes.count
            try other.knock(XCTUnwrap(other.invitations.first))
            await eventually("chimed") { chimes.count > before }
            other.heard(CollabChimeModem.synthesize(token: try XCTUnwrap(chimes.last), sampleRate: 16_000))
            await eventually("sits") { other.isSeated }
        }
        // Ben and Cat do not know each other, and are linked for as long as they sit here.
        await eventually("guests", within: 60) { ben.mesh.status.near.contains { $0.isGuest } }
        XCTAssertFalse(ben.mesh.status.linked.contains(cat.card.yapperID))
        let now = Date()
        XCTAssertNotNil(sessions[1].add(.init(text: "from Ben", start: now - 2, end: now, voice: .mine)))
        await eventually("heard by all") { sessions.allSatisfy { $0.turns.map(\.text) == ["from Ben"] } }
        // Ada, who began it, goes into Ghost Mode: her Mac is gone from the network at once.
        ada.mesh.setGhost(GhostState(active: true))
        XCTAssertTrue(sessions[0].isOut)
        XCTAssertNotNil(sessions[2].add(.init(text: "from Cat", start: now, end: Date(), voice: .mine)))
        await eventually("the others go on") { sessions[1].turns.map(\.text) == ["from Ben", "from Cat"] }
        XCTAssertTrue(sessions[1].isSeated && sessions[2].isSeated)
        XCTAssertFalse(sessions[0].turns.contains { $0.text == "from Cat" })
        // And the lock leaves nothing.
        ben.gate.setScreenLocked(true)
        XCTAssertFalse(sessions[1].isSeated)
        XCTAssertTrue(sessions[1].turns.isEmpty)
        XCTAssertTrue(sessions[2].isSeated)
    }

    // MARK: Splats

    @MainActor
    func testASplatIsMadeWhereTheSystemHasThem() throws {
        var data = Data("ply\nformat binary_little_endian 1.0\nelement vertex 2\n".utf8)
        for name in ["x", "y", "z", "f_dc_0", "f_dc_1", "f_dc_2", "opacity", "scale_0", "scale_1", "scale_2", "rot_0", "rot_1", "rot_2", "rot_3"] {
            data += Data("property float \(name)\n".utf8)
        }
        data += Data("end_header\n".utf8)
        for value in [0, 1, 0, 0.5, 0.5, 0.5, 2, -4, -4, -4, 1, 0, 0, 0, 1, 1, 0, 0.5, 0.5, 0.5, 2, -4, -4, -4, 1, 0, 0, 0] as [Float] {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        let cloud = try YapSplatCloud(ply: data)
        XCTAssertEqual(cloud.count, 2)
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no GPU here") }
        #if compiler(>=6.3)
        if #available(macOS 27.0, *) { XCTAssertNoThrow(try YapSpaceScene.resource(cloud)) }
        #endif
        XCTAssertEqual(YapSpaceScene().show(splat: cloud), YapSpaceScene.supportsSplats)
    }

    // MARK: Pictures

    /// Set YAP_SPACES_SHOTS to a folder to have pictures of the Mac's pages.
    @MainActor
    func testSpacesHostSettingsRender() async throws {
        guard let path = ProcessInfo.processInfo.environment["YAP_SPACES_SHOTS"] else { throw XCTSkip("only for pictures") }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let mac = try Mac("Ada", YapMeshLoopbackRoom(), in: folder), maya = try Mac("Maya Rao", YapMeshLoopbackRoom(), in: folder)
        defer { mac.desk.stop() }
        mac.knows(maya)
        // A turn later in the app.
        mac.desk.reloadPeople()
        let space = try XCTUnwrap(mac.desk.attempt { try $0.addSpace(name: "Living Room") })
        let group = try XCTUnwrap(mac.desk.attempt { try $0.addDimension("Movie Night", access: .group, members: [maya.card], in: space.id) })
        mac.desk.attempt { try $0.addDimension("House Rules", access: .public, in: space.id) }
        let wifi = YapSpacePin.Content.note("sofa-so-good-24")
        mac.desk.attempt {
            try $0.addPin(wifi, title: "Wi-Fi", surface: .wall, place: YapSpacePlacement.next(wifi, on: .wall, in: space.planes, beside: 0), in: group.id) { $0.keepsInGroup = true }
            try $0.addPin(.preset(.gift), title: "For later", surface: .table, place: YapSpacePlacement.next(.preset(.gift), on: .table, in: space.planes, beside: 0), in: group.id)
            try $0.setSplatPhotos(.keepEncrypted)
        }
        mac.desk.setHost(true)
        var state = DaemonState()
        (state.accessibility, state.microphone, state.modelReady) = (true, "granted", true)
        let store = AppStore(config: Config(), state: state)
        store.showOnboarding = false
        store.mesh = mac.mesh
        store.spaces = mac.desk
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try await save(Form { SpacesSettingsSection(store: store) }.formStyle(.grouped), CGSize(width: 620, height: 380), appearance, directory.appendingPathComponent("mac-host-settings-\(name).png"))
        }
        try await save(SplatPhotosQuestion { _ in }, CGSize(width: 480, height: 210), .aqua, directory.appendingPathComponent("mac-splat-photos-question.png"))
        try await saveRoom(space, mac.desk, isSnapshot: false, directory.appendingPathComponent("mac-space-3d.png"))
        try await saveRoom(space, mac.desk, isSnapshot: true, directory.appendingPathComponent("mac-space-3d-snapshot-outlines.png"))
        try await save(SpacesSheet(desk: mac.desk, mesh: mac.mesh) {}, CGSize(width: 860, height: 600), .aqua, directory.appendingPathComponent("mac-spaces-preview.png"))
        mac.gate.setScreenLocked(true)
        try await save(Form { SpacesSettingsSection(store: store) }.formStyle(.grouped), CGSize(width: 620, height: 380), .aqua, directory.appendingPathComponent("mac-host-settings-locked.png"))
    }

    /// The room as RealityKit draws it: `cacheDisplay` has no part in what Metal does.
    @MainActor
    private func saveRoom(_ space: YapSpace, _ desk: SpacesDesk, isSnapshot: Bool, _ url: URL) async throws {
        let stage = YapSpaceStage()
        stage.view.frame = NSRect(x: 0, y: 0, width: 800, height: 520)
        let window = NSWindow(contentRect: stage.view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = stage.view
        stage.setDark(false)
        stage.scene.data = { desk.data(of: $0) }
        stage.scene.show(planes: space.planes, isDark: false)
        stage.scene.show(try desk.engine.pins(in: XCTUnwrap(desk.contents.rooms.first?.dimensions.first { $0.access == .group }?.id)))
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let image: NSImage? = await withCheckedContinuation { done in
            if isSnapshot { stage.view.yapSnapshot(of: stage.scene) { done.resume(returning: $0) } } else {
                stage.view.snapshot(saveToHDR: false) { done.resume(returning: $0) }
            }
        }
        let data = try XCTUnwrap(image?.tiffRepresentation), png = try XCTUnwrap(NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]))
        try png.write(to: url)
    }

    @MainActor
    private func save<V: View>(_ view: V, _ size: CGSize, _ appearance: NSAppearance.Name, _ url: URL) async throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}
