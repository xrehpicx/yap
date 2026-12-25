import AppKit
import Network
import RealityKit
import simd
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
        let ghostFile: URL
        let vault: YapperVault
        let mesh: MeshDesk
        let desk: SpacesDesk
        var card: YapperCard { mesh.yapper.snapshot.card! }
        var share: YapperShare { mesh.yapper.snapshot.share! }

        init(_ name: String, _ room: YapMeshLoopbackRoom, in folder: URL) throws {
            let gate = gate, isMuted = isMuted, home = folder.appendingPathComponent(UUID().uuidString), isShut = PhoneSyncLiveFlag(false)
            gate.watch { isShut.set($0) }
            ghostFile = home.appendingPathComponent("ghost.json")
            let vault = YapperVault(
                secrets: YapperMemorySecrets(), file: YapperFile(directory: home.appendingPathComponent("id")), kind: .mac, isLocked: { isShut.isOn })
            self.vault = vault
            let model = YapperModel(vault: vault)
            let defaults = UserDefaults(suiteName: "yap-spaces-\(UUID().uuidString)")!
            mesh = MeshDesk(
                gate: gate, yapper: model, folder: MeshFolder(directory: home.appendingPathComponent("mesh")), secrets: YapperMemorySecrets(),
                transport: YapMeshLoopbackTransport(room: room), defaults: defaults, ghostFile: ghostFile,
                isMuted: { isMuted.isOn })
            desk = SpacesDesk(mesh: mesh, files: files, usesPeerToPeer: false)
            model.setLocked(false)
            model.attempt { try $0.create(name: name) }
            model.reload()
            mesh.setGhost(GhostState())
            mesh.setNearby(true)
        }

        /// As the app does it: saved first, and said to everybody then.
        func setGhost(_ isOn: Bool) throws {
            let state = GhostState(active: isOn)
            try JSONEncoder().encode(state).write(to: ghostFile)
            mesh.setGhost(state)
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

    // MARK: A meeting with contacts

    /// Only somebody who is a contact and here is asked, and nobody by a ghost or a locked Mac.
    @MainActor
    func testAMeetingWithContactsAsksOnlyWhoIsHere() async throws {
        let room = YapMeshLoopbackRoom(), ada = try Mac("Ada", room, in: folder), ben = try Mac("Ben", room, in: folder), cat = try Mac("Cat", YapMeshLoopbackRoom(), in: folder)
        let all = [ada, ben, cat]
        defer { for mac in all { mac.desk.stop(); mac.mesh.stop() } }
        for (one, other) in [(ada, ben), (ben, ada), (ada, cat)] { one.knows(other) }
        for mac in all { mac.desk.voice.obstacle = { "no microphone in a test" } }
        await eventually("linked") { ada.desk.circle().near.map(\.name) == ["Ben"] }
        XCTAssertEqual(ada.desk.circle().away.map(\.name), ["Cat"])
        let ids = [ben, cat].map(\.card.yapperID), session = ada.desk.table.session
        ada.isMuted.set(true)
        XCTAssertEqual(ada.desk.circle().obstacle, .locked, "before anybody has said so")
        ada.desk.meet(title: "", with: ids)
        XCTAssertFalse(session.isSeated)
        ada.isMuted.set(false)
        try ada.setGhost(true)
        XCTAssertEqual(ada.desk.circle().obstacle, .ghost)
        ada.desk.meet(title: "", with: ids)
        XCTAssertFalse(session.isSeated)
        await eventually("nobody is linked with a ghost") { ada.mesh.status.linked.isEmpty }
        try ada.setGhost(false)
        await eventually("linked again") { ada.desk.circle().near.map(\.name) == ["Ben"] }
        ada.desk.meet(title: " ", with: [cat.card.yapperID])
        XCTAssertFalse(session.isSeated, "Cat is not here")
        // This Mac records on its own: one microphone, and nobody said yes to that.
        ada.desk.isRecordingAlone = { true }
        ada.desk.meet(title: " ", with: ids)
        XCTAssertFalse(session.isSeated)
        ada.desk.isRecordingAlone = { false }
        // Saved as on, or damaged, and not yet said to anybody.
        for saved in [try JSONEncoder().encode(GhostState(active: true)), Data("{".utf8)] {
            try saved.write(to: ada.ghostFile)
            XCTAssertFalse(ada.mesh.isGhost)
            XCTAssertEqual(ada.desk.circle().obstacle, .ghost)
            XCTAssertTrue(ada.desk.circle().near.isEmpty)
        }
        try JSONEncoder().encode(GhostState()).write(to: ada.ghostFile)
        ada.desk.meet(title: " ", with: ids)
        XCTAssertTrue(session.isSeated)
        XCTAssertEqual(session.title, "Meeting")
        XCTAssertEqual(session.group, "", "no team")
        await eventually("asked") { ben.desk.circle().invitations.map(\.from.name) == ["Ada"] }
        XCTAssertFalse(ben.desk.table.session.isSeated, "and in it only once he says so")
        let asked = try XCTUnwrap(ben.desk.circle().invitations.first)
        ben.desk.isRecordingAlone = { true }
        ben.desk.join(asked)
        XCTAssertEqual(ben.desk.table.session.phase, .idle)
        ben.desk.isRecordingAlone = { false }
        ben.desk.join(asked)
        XCTAssertEqual(ben.desk.table.session.phase, .knocking)
        // Privacy Mute ends it here, and hides who asked.
        for mac in [ada, ben] {
            mac.isMuted.set(true)
            mac.mesh.privacyChanged()
            XCTAssertFalse(mac.desk.table.session.isSeated)
            XCTAssertTrue(mac.desk.table.session.invitations.isEmpty)
        }
    }

    private final class Recording: ObservableObject { @Published var isOn = false }
    private struct Row: View {
        let mac: Mac
        @ObservedObject var recording: Recording
        var body: some View { VStack { MeetingWithContactsRow(desk: mac.desk, mesh: mac.mesh, isRecording: recording.isOn, isOpen: true); Text("Below") } }
    }

    /// It is open when a recording is begun with the hotkey, and does not come back by itself after it.
    @MainActor
    func testThePickerGoesWhenARecordingBegins() async throws {
        let mac = try Mac("Ada", YapMeshLoopbackRoom(), in: folder), recording = Recording()
        defer { mac.desk.stop() }
        let window = NSWindow(contentRect: .init(x: -3_000, y: -3_000, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Row(mac: mac, recording: recording))
        window.orderBack(nil)
        defer { window.close() }
        await eventually("open") { window.attachedSheet != nil }
        recording.isOn = true
        await eventually("gone") { window.attachedSheet == nil }
        recording.isOn = false
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertNil(window.attachedSheet)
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
        XCTAssertEqual(sessions[0].group, "", "no team")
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
        XCTAssertNotNil(sessions[0].add(.init(text: "from Ada", start: now, end: Date(), voice: .mine)))
        await eventually("Ada too") { sessions.allSatisfy { $0.turns.count == 2 } }
        // Ada, who began it, goes into Ghost Mode: her Mac is gone from the network at once, and what she said with it.
        try ada.setGhost(true)
        XCTAssertTrue(sessions[0].isOut)
        XCTAssertFalse(ada.mesh.holdings.isRunning)
        let left = Date()
        await eventually("taken back") { sessions.dropFirst().allSatisfy { $0.turns.map(\.text) == ["from Ben"] && $0.absent == 1 } }
        XCTAssertLessThan(Date().timeIntervalSince(left), YapTableSession.patience, "and not because nobody heard from her")
        XCTAssertNotNil(sessions[2].add(.init(text: "from Cat", start: now, end: Date(), voice: .mine)))
        await eventually("the others go on") { sessions[1].turns.map(\.text) == ["from Ben", "from Cat"] }
        XCTAssertTrue(sessions[1].isSeated && sessions[2].isSeated)
        XCTAssertFalse(sessions[0].turns.contains { $0.text == "from Cat" })
        // A ghost in My Yapper ID as well is still one when Ghost Mode goes off.
        ada.mesh.yapper.attempt { try $0.setVisibility(.ghost) }
        await eventually("a ghost twice") { ada.mesh.yapper.snapshot.visibility.mode(at: Date()) == .ghost }
        try ada.setGhost(false)
        XCTAssertTrue(sessions[0].isOut)
        ada.mesh.yapper.attempt { try $0.setVisibility(.contactsOnly) }
        await eventually("back", within: 60) { sessions[1].present.count == 3 && sessions[2].present.count == 3 }
        for session in sessions { XCTAssertFalse(session.turns.contains { $0.text == "from Ada" }) }
        // And the lock leaves nothing.
        ben.gate.setScreenLocked(true)
        XCTAssertFalse(sessions[1].isSeated)
        XCTAssertTrue(sessions[1].turns.isEmpty)
        XCTAssertTrue(sessions[2].isSeated)
    }

    // MARK: Videos

    @MainActor
    func testOneVideoIsHeardAtATimeAndNoneUnderTheLock() throws {
        let mac = try Mac("Ada", YapMeshLoopbackRoom(), in: folder), url = folder.appendingPathComponent("tone.aac")
        defer { mac.desk.stop() }
        try XCTUnwrap(YapMeshVoiceCodec.encode([Float](repeating: 0, count: 80_000))).write(to: url)
        let first = try XCTUnwrap(mac.desk.makePlayer(url, false)), second = try XCTUnwrap(mac.desk.makePlayer(url, false))
        let loop = try XCTUnwrap(mac.desk.makePlayer(url, true))
        for player in [loop, first] {
            XCTAssertTrue(mac.desk.willPlay(player))
            player.play()
        }
        XCTAssertTrue(mac.desk.willPlay(second))
        XCTAssertEqual(first.rate, 0)
        XCTAssertEqual(loop.rate, 1, "a loop is silent, and goes on")
        second.play()
        // Before anybody has said so.
        mac.isMuted.set(true)
        XCTAssertFalse(mac.desk.willPlay(first))
        XCTAssertEqual([first.rate, second.rate, loop.rate], [0, 0, 0])
        XCTAssertNil(mac.desk.makePlayer(url, false))
    }

    /// Whatever a Yap that was ended from outside had open.
    @MainActor
    func testFilesThatWereLeftOpenAreGoneAtTheNextLaunch() throws {
        let data = Data("ply\n".utf8), url = try YapSpaceTemporary.url(YapSpaceAsset(data, .splat), data)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let mac = try Mac("Ada", YapMeshLoopbackRoom(), in: folder)
        defer { mac.desk.stop() }
        XCTAssertFalse(mac.desk.isLocked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Splats

    private static func ply() -> Data {
        var data = Data("ply\nformat binary_little_endian 1.0\nelement vertex 1\n".utf8)
        for name in ["x", "y", "z", "f_dc_0", "f_dc_1", "f_dc_2", "opacity", "scale_0", "scale_1", "scale_2", "rot_0", "rot_1", "rot_2", "rot_3"] {
            data += Data("property float \(name)\n".utf8)
        }
        data += Data("end_header\n".utf8)
        for value in [0, 1, 0, 0.5, 0.5, 0.5, 2, -4, -4, -4, 1, 0, 0, 0] as [Float] { withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    func testOnlyARealFileOfAReasonableSizeIsRead() throws {
        let file = folder.appendingPathComponent("a.ply"), link = folder.appendingPathComponent("b.ply"), pipe = folder.appendingPathComponent("c.ply")
        try Data(count: 100).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertEqual(SpacesDesk.contents(of: file, upTo: 100)?.count, 100)
        XCTAssertNil(SpacesDesk.contents(of: file, upTo: 99))
        for url in [link, pipe, folder!, folder.appendingPathComponent("none.ply")] { XCTAssertNil(SpacesDesk.contents(of: url, upTo: 1_000), url.lastPathComponent) }
    }

    @MainActor
    func testThePhotosOfAScanAreOnlyTakenWhenTheyAreKept() async throws {
        let ply = folder.appendingPathComponent("room.ply"), photo = folder.appendingPathComponent("room.png")
        try Self.ply().write(to: ply)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: photo)
        for (choice, count) in [(nil, 0), (.discard, 0), (.keepEncrypted, 1)] as [(YapSplatPhotoChoice?, Int)] {
            let mac = try Mac("Ada", YapMeshLoopbackRoom(), in: folder)
            defer { mac.desk.stop() }
            mac.desk.reloadPeople()
            let space = try XCTUnwrap(mac.desk.attempt { try $0.addSpace(name: "Room") })
            let mine = try XCTUnwrap(mac.desk.attempt { try $0.addDimension("Mine", access: .personal, in: space.id) })
            if let choice { mac.desk.attempt { try $0.setSplatPhotos(choice) } }
            await mac.desk.addScan([ply, photo], to: mine.id)?.value
            XCTAssertNil(mac.desk.problem)
            let look = try XCTUnwrap(mac.desk.dimension(mine.id)?.look)
            XCTAssertNotNil(look.splat)
            XCTAssertEqual(look.photos.count, count)
            XCTAssertEqual(try mac.desk.engine.sources(of: mine.id).count, count)
        }
    }

    /// Nothing is begun, and what was begun says nothing any more: not that it failed either.
    @MainActor
    func testAScanUnderTheLockSaysNothing() async throws {
        let bad = folder.appendingPathComponent("bad.ply")
        try Data("no scan".utf8).write(to: bad)
        let mac = try Mac("Ada", YapMeshLoopbackRoom(), in: folder)
        defer { mac.desk.stop() }
        let begun = try XCTUnwrap(mac.desk.addScan([bad], to: UUID()))
        mac.gate.setScreenLocked(true)
        await begun.value
        XCTAssertNil(mac.desk.problem)
        XCTAssertNil(mac.desk.addScan([], to: UUID()))
        XCTAssertNil(mac.desk.problem)
        mac.gate.setScreenLocked(false)
        await mac.desk.addScan([bad], to: UUID())?.value
        XCTAssertNotNil(mac.desk.problem)
    }

    /// Every kind is drawn inside of the box that was measured, however odd that box is.
    @MainActor
    func testFurnitureFillsWhatWasMeasured() {
        for kind in YapSpaceObject.Kind.allCases {
            for size: SIMD3<Float> in [[1.2, 0.8, 0.6], [0.3, 2.2, 0.3], [3, 0.1, 2], [0.02, 0.02, 0.02], [20, 20, 20]] {
                let object = YapSpaceObject(kind, .init(), width: size.x, height: size.y, depth: size.z)
                let bounds = YapSpaceFurniture.entity(object, isDark: false).visualBounds(relativeTo: nil)
                XCTAssertFalse(bounds.isEmpty, kind.rawValue)
                XCTAssertTrue(bounds.extents.x <= size.x + 0.2 && bounds.extents.y <= size.y + 0.35 && bounds.extents.z <= size.z + 0.2, "\(kind) \(size) \(bounds.extents)")
            }
        }
    }

    /// A page is held by what its stage calls. One left behind for every visit is what a camera cannot have.
    @MainActor
    func testNothingIsLeftOfAStageThatWasLeft() {
        weak var gone: YapSpaceStage?
        weak var view: NSView?
        autoreleasepool {
            let stage = YapSpaceStage()
            (gone, view) = (stage, stage.view)
            stage.onTap = { stage.scene.select($0) }
            stage.onSpot = { _ in stage.scene.select(nil) }
            stage.show(planes: YapSpacePlane.room(), isDark: false)
            stage.leave()
        }
        XCTAssertNil(gone)
        XCTAssertNil(view)
    }

    /// One made right after another was given back stays empty, so the next one comes a moment later, and only to
    /// whoever still wants it.
    @MainActor
    func testTheNextViewComesAMomentAfterTheLast() async throws {
        let stage = YapSpaceStage()
        _ = stage.view
        stage.rest()
        XCTAssertGreaterThan(YapSpaceGap.left, 0)
        let early = YapSpaceStageHost(stage)
        XCTAssertTrue(early.subviews.isEmpty)
        stage.rest()
        let host = YapSpaceStageHost(stage)
        for _ in 0..<100 where host.subviews.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(YapSpaceGap.left, 0)
        XCTAssertTrue(host.subviews.first === stage.view)
        XCTAssertTrue(early.subviews.isEmpty, "it was given back once more after that one")
        XCTAssertFalse(YapSpaceStageHost(YapSpaceStage()).subviews.isEmpty, "and with nothing given back there is no wait")
    }

    /// Whatever was measured from wherever, all of it is in sight; and the view goes when a camera needs its place.
    @MainActor
    func testAStageGivesItsViewBack() {
        let stage = YapSpaceStage(), scan = Self.livingRoom()
        weak var first: NSView?
        autoreleasepool {
            first = stage.view
            XCTAssertTrue(first === stage.view)
            stage.show(planes: scan.planes, objects: scan.objects, isDark: true)
            stage.rest()
        }
        XCTAssertEqual(stage.scene.root.children.count, 1, "the room is still there")
        XCTAssertEqual(stage.view.scene.anchors.count, 1, "and comes back with the next view")
        XCTAssertFalse(first === stage.view)
        // Drawn once more, as for another appearance or a new scan: nothing of the last time is left.
        let room = stage.scene.root.children[0]
        XCTAssertEqual(room.children.count, scan.planes.count + scan.objects.count)
        stage.show(planes: scan.planes, objects: scan.objects, isDark: false)
        XCTAssertEqual(room.children.count, scan.planes.count + scan.objects.count)
        stage.show(planes: scan.planes, isDark: false)
        XCTAssertEqual(room.children.count, scan.planes.count)
        stage.show(planes: scan.planes, objects: scan.objects, isDark: true)
        // A wall with its back to whoever looks is away.
        XCTAssertEqual(room.children.filter { !$0.isEnabled }.count, 2)
        for _ in 0..<8 {
            stage.turn(by: .pi / 4, 0)
            XCTAssertGreaterThanOrEqual(room.children.filter { !$0.isEnabled }.count, 1)
        }
    }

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
        let scan = Self.livingRoom()
        let space = try XCTUnwrap(mac.desk.add(scan, name: "Living Room", map: nil))
        for isDark in [false, true] {
            let name = "mac-space-scanned-room-\(isDark ? "dark" : "light")"
            try await saveRoom(space, mac.desk, isSnapshot: false, isDark: isDark, directory.appendingPathComponent("\(name).png"))
        }
        try await saveFurniture(directory.appendingPathComponent("mac-every-kind-of-furniture.png"))
        let group = try XCTUnwrap(mac.desk.attempt { try $0.addDimension("Movie Night", access: .group, members: [maya.card], in: space.id) })
        mac.desk.attempt { try $0.addDimension("House Rules", access: .public, in: space.id) }
        let wifi = YapSpacePin.Content.note("sofa-so-good-24")
        mac.desk.attempt {
            try $0.addPin(wifi, title: "Wi-Fi", surface: .wall, place: YapSpacePlacement.next(wifi, on: .wall, in: space.surfaces, beside: 0, around: space.objects), in: group.id) { $0.keepsInGroup = true }
            try $0.addPin(.preset(.gift), title: "For later", surface: .table, place: YapSpacePlacement.next(.preset(.gift), on: .table, in: space.surfaces, beside: 0, around: space.objects), in: group.id)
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
        mac.mesh.setGhost(GhostState())
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            func shoot(_ state: String) async throws {
                let row = MeetingWithContactsRow(desk: mac.desk, mesh: mac.mesh, isRecording: false).frame(width: 276).padding(12)
                try await save(row, CGSize(width: 300, height: 56), appearance, directory.appendingPathComponent("mac-with-contacts-row-\(state)-\(name).png"))
                let sheet = MeetingWithContactsSheet(desk: mac.desk, table: mac.desk.table, session: mac.desk.table.session, mesh: mac.mesh, isRecording: false) {}
                try await save(sheet, CGSize(width: 560, height: 560), appearance, directory.appendingPathComponent("mac-with-contacts-sheet-\(state)-\(name).png"))
            }
            try await shoot("idle")
            mac.mesh.setGhost(GhostState(active: true))
            try await shoot("ghost")
            mac.mesh.setGhost(GhostState())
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
    private func saveRoom(_ space: YapSpace, _ desk: SpacesDesk, isSnapshot: Bool, isDark: Bool = false, _ url: URL) async throws {
        let stage = YapSpaceStage()
        stage.scene.data = { desk.data(of: $0) }
        if let group = desk.contents.rooms.first?.dimensions.first(where: { $0.access == .group }) { stage.scene.show(try desk.engine.pins(in: group.id)) }
        try await save(stage, space.planes, space.objects, isSnapshot: isSnapshot, isDark: isDark, url)
    }

    /// One of each, in a row of rows.
    @MainActor
    private func saveFurniture(_ url: URL) async throws {
        let sizes: [YapSpaceObject.Kind: SIMD3<Float>] = [
            .table: [1.5, 0.74, 0.9], .chair: [0.5, 0.9, 0.5], .sofa: [2, 0.82, 0.92], .bed: [1.6, 1.05, 2.05], .storage: [1.6, 1.9, 0.45],
            .television: [1.3, 0.75, 0.07], .fireplace: [1.4, 1.1, 0.4], .bathtub: [1.7, 0.55, 0.75], .toilet: [0.4, 0.8, 0.68], .sink: [0.8, 0.86, 0.5],
            .refrigerator: [0.7, 1.85, 0.68], .stove: [0.6, 0.9, 0.6], .dishwasher: [0.6, 0.85, 0.6], .washerDryer: [0.6, 0.85, 0.6], .oven: [0.6, 0.6, 0.56],
            .stairs: [1, 1.8, 2.4], .other: [0.6, 0.7, 0.5]
        ]
        let objects = YapSpaceObject.Kind.allCases.enumerated().map { index, kind -> YapSpaceObject in
            let size = sizes[kind] ?? [1, 1, 1]
            return .init(kind, .init(position: [Float(index % 6) * 2.4, size.y / 2, Float(index / 6) * 2.8]), width: size.x, height: size.y, depth: size.z)
        }
        try await save(YapSpaceStage(), [.init(.floor, .init(position: [6, 0, 2.8], rotation: .init(angle: -.pi / 2, axis: [1, 0, 0])), width: 15, height: 9)], objects, isSnapshot: false, isDark: false, url)
    }

    /// As RoomPlan would have it: a living room with a dining corner, measured from the hand that held the iPhone.
    private static func livingRoom() -> YapSpaceScan {
        let turn = simd_quatf(angle: 0.5, axis: [0, 1, 0]), away: SIMD3<Float> = [0.8, -1.35, -1.6]
        func at(_ x: Float, _ y: Float, _ z: Float, _ degrees: Float = 0) -> simd_float4x4 {
            YapSpaceTransform(position: away + turn.act([x, y, z]), rotation: turn * simd_quatf(angle: degrees * .pi / 180, axis: [0, 1, 0])).matrix
        }
        func piece(_ kind: YapSpaceObject.Kind, _ x: Float, _ z: Float, _ size: SIMD3<Float>, _ degrees: Float = 0, up: Float = 0) -> YapSpaceObject {
            .init(kind, .init(at(x, up + size.y / 2, z, degrees)), width: size.x, height: size.y, depth: size.z)
        }
        return YapSpaceScan([
            .init(.wall, at(0, 1.3, -2.3), size: [6.2, 2.6, 0]), .init(.wall, at(0, 1.3, 2.3), size: [6.2, 2.6, 0]),
            .init(.wall, at(-3.1, 1.3, 0, 90), size: [4.6, 2.6, 0]), .init(.wall, at(3.1, 1.3, 0, 90), size: [4.6, 2.6, 0]),
            .init(.wall, at(2.3, 1.02, -2.3), size: [0.9, 2.04, 0], part: .door), .init(.wall, at(-3.1, 1.5, 0.2, 90), size: [1.8, 1.2, 0], part: .window)
        ], objects: [
            piece(.television, -1.2, -2.24, [1.45, 0.82, 0.06], up: 0.72), piece(.storage, -1.2, -2.06, [2, 0.5, 0.42]), piece(.table, -1.2, -0.35, [1.1, 0.4, 0.6]),
            piece(.sofa, -1.2, 1.15, [2.2, 0.82, 0.95], 180), piece(.storage, 2.88, 0.9, [1.3, 1.9, 0.38], -90), piece(.table, 1.35, 0.35, [1.5, 0.74, 0.85]),
            piece(.chair, 0.98, -0.32, [0.46, 0.88, 0.5]), piece(.chair, 1.72, -0.32, [0.46, 0.88, 0.5]), piece(.chair, 0.98, 1.02, [0.46, 0.88, 0.5], 180),
            piece(.chair, 1.72, 1.02, [0.46, 0.88, 0.5], 180)
        ])
    }

    @MainActor
    private func save(
        _ stage: YapSpaceStage, _ planes: [YapSpacePlane], _ objects: [YapSpaceObject], isSnapshot: Bool, isDark: Bool, _ url: URL
    ) async throws {
        stage.view.frame = NSRect(x: 0, y: 0, width: 800, height: 520)
        let window = NSWindow(contentRect: stage.view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = stage.view
        stage.show(planes: planes, objects: objects, isDark: isDark)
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
