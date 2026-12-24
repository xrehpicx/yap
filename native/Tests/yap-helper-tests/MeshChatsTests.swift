import SwiftUI
import XCTest
@testable import yap_helper

/// The Chats tab of the Mac: what shuts it, what it shows, and how it looks. Everybody here is made up.
@MainActor
final class MeshChatsTests: XCTestCase {
    private final class MemoryFile: YapperFileStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: Data?
        func read() throws -> Data? { lock.withLock { kept } }
        func write(_ data: Data) throws { lock.withLock { kept = data } }
        func remove() throws { lock.withLock { kept = nil } }
    }

    private struct Person {
        let root = YapperRoot(), card: YapperCard
        init(_ name: String, _ color: Int = 4) throws { card = try YapperCard(root: root, name: name, color: color, revision: 1) }
        func keys(_ kind: YapperDeviceKind = .iPhone) throws -> YapperMeshKeys {
            let device = YapperDeviceKeys()
            return try YapperMeshKeys(card: card, certificate: device.certificate(kind: kind, signedBy: root), device: device, root: root)
        }
    }

    private struct Mac {
        let gate: PeoplePrivacyGate, mute: PhoneSyncLiveFlag, desk: MeshDesk, chats: ChatsModel, phone: YapMeshEngine, maya: Person, me: YapperCard
    }

    private func folder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mesh-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// This Mac, and the iPhone of somebody it knows in the same room.
    private func mac(others: [Person] = [], isMutedAtFirst: Bool = false) async throws -> Mac {
        let room = YapMeshLoopbackRoom(), maya = try Person("Maya Rao"), name = "mesh-\(UUID().uuidString)"
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), shut = PhoneSyncLiveFlag(false), mute = PhoneSyncLiveFlag(isMutedAtFirst)
        gate.watch { shut.set($0) }
        let vault = YapperVault(secrets: YapperMemorySecrets(), file: MemoryFile(), kind: .mac, isLocked: { shut.isOn })
        try vault.create(name: "Ben")
        for person in [maya] + others { try vault.take(YapperShare(card: person.card), trust: .scannedInPerson) }
        let yapper = YapperModel(vault: vault), defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        gate.watch { [weak yapper] in yapper?.setLocked($0) }
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let desk = MeshDesk(
            gate: gate, yapper: yapper, folder: MeshFolder(directory: folder()), secrets: YapperMemorySecrets(),
            transport: YapMeshLoopbackTransport(room: room), defaults: defaults, ghostFile: folder().appendingPathComponent("ghost.json"),
            isMuted: { mute.isOn })
        XCTAssertFalse(desk.isTabShown, "nobody has looked yet")
        yapper.setLocked(false)
        yapper.reload()
        desk.setGhost(GhostState())
        let chats = ChatsModel(desk: desk), keys = try maya.keys(), me = yapper.snapshot.card!
        let phone = YapMeshEngine(
            gate: YapMeshGate { false }, folder: MeshFolder(directory: folder()), secrets: YapperMemorySecrets(),
            transport: YapMeshLoopbackTransport(room: room), app: "iPhone", people: { YapMeshPeople(keys: keys, contacts: [me]) },
            conditions: { YapMeshConditions(isPrivacyLocked: false, visibility: YapperVisibility(), isGhostModeOn: false, isNearbyOn: true) })
        addTeardownBlock { @MainActor in
            desk.stop()
            phone.lock()
        }
        phone.unlock()
        return Mac(gate: gate, mute: mute, desk: desk, chats: chats, phone: phone, maya: maya, me: me)
    }

    private func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isSo: () async throws -> Bool) async rethrows {
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            if try await isSo() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("not in time: \(what)", file: file, line: line)
    }

    private let nothing = YapMeshEngine.Holdings(isOpen: false, hasTimer: false, isRunning: false, links: 0, strangers: 0)

    // MARK: - The tab and what shuts it

    func testTheTabIsThereOnceThereIsAYapperIDAndNothingIsOpenedBeforeSomebodyComes() async throws {
        let mac = try await mac()
        await eventually("the tab") { mac.desk.isTabShown }
        XCTAssertEqual(mac.desk.holdings, nothing)
        XCTAssertEqual(AppStore.Tab.primary(hasChats: true).map(\.rawValue), ["Home", "Vibes", "Chats", "People", "History", "Settings"])
        XCTAssertFalse(AppStore.Tab.primary(hasChats: false).contains(.chats))
        mac.chats.setShown(true)
        await eventually("open") { mac.desk.holdings.isOpen }
        XCTAssertFalse(mac.desk.holdings.isRunning, "and nobody is told that this Mac is here")
        mac.desk.setNearby(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        // Under the lock the tab stays.
        mac.gate.setScreenLocked(true)
        XCTAssertTrue(mac.desk.isTabShown)
    }

    func testPrivacyMuteTheVaultAndTheScreenLockEachEmptyItInTheSameTurn() async throws {
        for way in 0..<3 {
            let mac = try await mac()
            mac.desk.setNearby(true)
            mac.chats.setShown(true)
            await eventually("linked") { !mac.desk.status.linked.isEmpty }
            try await mac.phone.send("a secret", to: mac.me)
            await eventually("listed") { mac.desk.conversations.count == 1 }
            mac.chats.open(mac.maya.card.yapperID)
            let thread = try XCTUnwrap(mac.chats.thread)
            await eventually("shown") { thread.messages.count == 1 }
            thread.draft = "half a"
            mac.chats.showsInfo = true
            switch way {
            case 0:
                mac.mute.set(true)
                mac.desk.privacyChanged()
            case 1: mac.gate.setVaultOn(true)
            default: mac.gate.setScreenLocked(true)
            }
            XCTAssertTrue(mac.desk.isLocked, "way \(way)")
            XCTAssertEqual(mac.desk.conversations, [])
            XCTAssertEqual(mac.desk.unreadChats, 0)
            XCTAssertNil(mac.chats.thread)
            XCTAssertNil(mac.chats.selected)
            XCTAssertFalse(mac.chats.showsInfo)
            XCTAssertEqual(thread.messages, [])
            XCTAssertEqual(thread.draft, "")
            XCTAssertEqual(mac.desk.holdings, nothing, "way \(way)")
            mac.chats.open(mac.maya.card.yapperID)
            XCTAssertNil(mac.chats.thread)
            try await mac.phone.send("while shut", to: mac.me)
            try? await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(mac.desk.holdings, nothing)
            switch way {
            case 0:
                mac.mute.set(false)
                mac.desk.privacyChanged()
            case 1: mac.gate.setVaultOn(false)
            default: mac.gate.setScreenLocked(false)
            }
            await eventually("what waited") { mac.desk.conversations.first?.lastMessage?.body == .text("while shut") }
        }
    }

    func testWithoutKnowingPrivacyMuteItIsShut() async throws {
        let mac = try await mac(isMutedAtFirst: true)
        mac.desk.wake()
        mac.desk.setNearby(true)
        XCTAssertTrue(mac.desk.isLocked)
        XCTAssertEqual(mac.desk.holdings, nothing)
        let blind = MeshDesk(
            gate: PeoplePrivacyGate(isScreenLocked: false, observing: false), yapper: mac.desk.yapper, folder: MeshFolder(directory: folder()),
            secrets: YapperMemorySecrets(), transport: YapMeshLoopbackTransport(room: .init()),
            defaults: try XCTUnwrap(UserDefaults(suiteName: "mesh-\(UUID().uuidString)")))
        blind.wake()
        XCTAssertTrue(blind.isLockedNow)
        XCTAssertEqual(blind.holdings, nothing)
    }

    // MARK: - Everything that can be sent

    private func picture() throws -> Data {
        let size = NSSize(width: 1_200, height: 800), image = NSImage(size: size, flipped: false) { rect in
            NSGradient(colors: [NSColor(red: 0.96, green: 0.65, blue: 0.36, alpha: 1), NSColor(red: 0.24, green: 0.29, blue: 0.5, alpha: 1)])?.draw(in: rect, angle: -90)
            NSColor(white: 1, alpha: 0.9).setFill()
            NSBezierPath(ovalIn: NSRect(x: 820, y: 460, width: 150, height: 150)).fill()
            NSColor(red: 0.1, green: 0.13, blue: 0.22, alpha: 1).setFill()
            let hills = NSBezierPath()
            hills.move(to: .zero)
            for (x, y) in [(0, 220), (300, 380), (560, 210), (860, 340), (1_200, 180), (1_200, 0)] { hills.line(to: NSPoint(x: x, y: y)) }
            hills.fill()
            return true
        }
        return try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
    }

    private func voice(_ words: String, _ seconds: Double = 12) throws -> YapMeshOutgoing {
        let samples = (0..<Int(seconds * 16_000)).map { index -> Float in
            let time = Double(index) / 16_000
            return Float(sin(time * 1_400) * abs(sin(time * 2.1) * sin(time * 5.3 + 1)) * 0.4)
        }
        var note = YapMeshOutgoing(
            kind: .voice, file: try XCTUnwrap(YapMeshVoiceCodec.encode(samples)), mime: YapMeshVoiceCodec.mime, source: .microphone, time: Date())
        note.duration = seconds
        note.waveform = YapMeshWaveform.make(samples)
        note.transcript = .init(words, language: "en", engine: "Parakeet")
        note.voices = 1
        return note
    }

    private func moment(_ kind: YapMeshAttachment.Kind) throws -> YapMeshOutgoing {
        let start = Date().addingTimeInterval(-7_200)
        let lines = [
            YapMeshSpoken(speaker: "You", text: "Shall we take the lake road?", time: start, isMe: true, isUnnamed: false),
            YapMeshSpoken(speaker: "Arjun", text: "Only if we stop for the view.", time: start + 6, isMe: false, isUnnamed: false),
            YapMeshSpoken(speaker: "Speaker 2", text: "And for lunch.", time: start + 11, isMe: false, isUnnamed: true)
        ]
        var one = try XCTUnwrap(YapMeshShare.moment(lines, end: start + 90))
        if kind == .clip {
            one = try voice("")
            (one.kind, one.source, one.title, one.start, one.end) = (.clip, .meeting, "Trip planning", 40, 52)
        }
        YapMeshShare.fill(&one, with: lines, myName: "Maya", givesNames: true)
        return one
    }

    func testAPhotoLosesWhereItWasTakenAndArrivesWhole() async throws {
        let draft = try XCTUnwrap(ChatMedia.photo(picture()))
        XCTAssertLessThanOrEqual(draft.outgoing.thumbnail.count, YapMeshAttachment.maxThumbnail)
        XCTAssertGreaterThan(draft.outgoing.thumbnail.count, 500)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(draft.outgoing.file as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        let mac = try await mac()
        mac.desk.setNearby(true)
        mac.chats.setShown(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        mac.chats.open(mac.maya.card.yapperID)
        let thread = try XCTUnwrap(mac.chats.thread)
        thread.confirm(draft.finished(caption: "Look", expires: nil, myName: "Ben", givesNames: false))
        try await eventually("on the iPhone") {
            guard case .media(let media)? = try await mac.phone.messages(with: mac.me).last?.body else { return false }
            return media.standing == .here && media.caption == "Look"
        }
        let id = try await mac.phone.messages(with: mac.me)[0].id
        let file = try await mac.phone.file(of: id)
        XCTAssertEqual(file, draft.outgoing.file)
        // Taken back here, gone there.
        thread.attempt { try await $0.delete(id) }
        try await eventually("a stub there") {
            if case .removed(.takenBack, .photo)? = try await mac.phone.messages(with: mac.me).last?.body { return true } else { return false }
        }
    }

    func testAMeetingTurnThatWasMutedIsNotShared() throws {
        var doc = MeetingTranscriptDocument(
            id: "m", title: "Trip", createdAt: "2026-12-24T10:00:00Z", captureMode: .singleMic, languageMode: .auto,
            speakers: [], segments: [
                MeetingSegment(speakerId: "a", speakerLabel: "You", start: 1, end: 2, text: "Hello"),
                MeetingSegment(speakerId: "b", speakerLabel: "Arjun", start: 3, end: 4, text: "Arjun spoke · muted themselves"),
                MeetingSegment(speakerId: "b", speakerLabel: "Arjun", start: 5, end: 6, text: "Hi")
            ])
        doc.segments[1].isPeerMutedRedaction = true
        let spoken = try XCTUnwrap(ChatMedia.spoken(doc))
        XCTAssertEqual(spoken.lines.map(\.text), ["Hello", "Hi"])
        XCTAssertEqual(spoken.lines.map(\.isMe), [true, false])
        let draft = try XCTUnwrap(ChatMedia.clip(doc, in: folder(), from: 0, to: 1))
        XCTAssertEqual(draft.outgoing.kind, .clip)
        XCTAssertEqual(draft.outgoing.title, "Trip")
        XCTAssertTrue(draft.outgoing.file.isEmpty)
        XCTAssertEqual(draft.finished(caption: "", expires: nil, myName: "Ben", givesNames: false).names, ["Ben", ""])
    }

    // MARK: - No way out

    func testNothingOnTheMacSavesOrSharesWhatOthersSent() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/yap-helper/Mesh")
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name.hasPrefix("Chat") {
            let source = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            for word in ["ShareLink", "NSSharingService", "NSSavePanel", "fileExporter", ".onDrag", ".draggable", "writeObjects", "NSPasteboard.general.setData"] {
                XCTAssertFalse(source.contains(word), "\(name): \(word)")
            }
            for word in ["print(", "NSLog(", "Log.info", "Logger("] { XCTAssertFalse(source.contains(word), "\(name): \(word)") }
            XCTAssertEqual(
                source.components(separatedBy: "glassEffect(").count, source.components(separatedBy: "#available(macOS 26.0, *)").count, name)
        }
    }

    // MARK: - Pictures

    /// The panes at 900 and 620 points, in both appearances. Into `YAP_MESH_PNGS` when it is set.
    func testThePanesRender() async throws {
        let directory = ProcessInfo.processInfo.environment["YAP_MESH_PNGS"].map { URL(fileURLWithPath: $0) } ?? folder()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let others = [try Person("Dev Patel", 1), try Person("Sana", 5)], mac = try await mac(others: others)
        mac.desk.setNearby(true)
        mac.chats.setShown(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        let engine = mac.desk.engine, maya = mac.maya.card, me = mac.me
        try await engine.send("Are we still on for Saturday?", to: others[0].card)
        try await engine.send("See you there", to: others[1].card)
        try await mac.phone.send("Are you coming tonight?", to: me)
        await eventually("one") { mac.desk.conversation(maya.yapperID) != nil }
        let first = try await engine.messages(with: maya)[0].id
        try await engine.react(first, "❤️")
        try await mac.phone.send(voice("Bring the tripod if you can find it, and the good jacket. It gets cold up there."), to: me)
        await eventually("two") { mac.desk.conversation(maya.yapperID)?.unreadCount == 2 }
        try await engine.send("On my way", to: maya, replyTo: first)
        var photo = try XCTUnwrap(ChatMedia.photo(picture())).outgoing
        photo.caption = "From the ridge"
        photo.expires = Date().addingTimeInterval(6 * 86_400)
        try await mac.phone.send(photo, to: me)
        try await mac.phone.send(moment(.moment), to: me)
        try await engine.send(moment(.clip), to: maya)
        let gone = try await engine.send(photo, to: maya)
        try await engine.delete(gone)
        mac.chats.open(maya.yapperID)
        let thread = try XCTUnwrap(mac.chats.thread)
        await eventually("all of it") {
            thread.messages.count == 7 && thread.messages.allSatisfy { if case .media(let media) = $0.body { return media.standing == .here } else { return true } }
        }
        var state = DaemonState()
        (state.accessibility, state.microphone, state.modelReady) = (true, "granted", true)
        let store = AppStore(config: Config(), state: state)
        store.showOnboarding = false
        store.mesh = mac.desk
        store.chats = mac.chats
        store.selectedTab = .chats
        XCTAssertFalse(store.showOnboarding, "or these are pictures of something else")
        for (width, showsInfo) in [(900, false), (900, true), (620, false), (620, true)] {
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                mac.chats.showsInfo = showsInfo
                try await save(MainWindowView(store: store), CGSize(width: width, height: 640), appearance,
                    directory.appendingPathComponent("yap-mesh-pack2-mac-\(showsInfo ? "info" : "thread")-\(width)-\(name).png"))
            }
        }
        mac.chats.open(nil)
        try await save(MainWindowView(store: store), CGSize(width: 620, height: 640), .aqua, directory.appendingPathComponent("yap-mesh-pack2-mac-list-620-light.png"))
        mac.gate.setScreenLocked(true)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try await save(MainWindowView(store: store), CGSize(width: 900, height: 640), appearance, directory.appendingPathComponent("yap-mesh-pack2-mac-locked-900-\(name).png"))
        }
    }

    private func save<V: View>(_ view: V, _ size: CGSize, _ appearance: NSAppearance.Name, _ url: URL) async throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 10_000, url.lastPathComponent)
    }
}
