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
            gate: gate, yapper: yapper, folder: MeshFolder(directory: folder()),
            makimaFolder: MeshFolder(directory: folder()), secrets: YapperMemorySecrets(),
            transport: YapMeshLoopbackTransport(room: room), defaults: defaults, ghostFile: folder().appendingPathComponent("ghost.json"),
            isMuted: { mute.isOn })
        XCTAssertFalse(desk.hasIdentity, "nobody has looked yet")
        yapper.setLocked(false)
        yapper.reload()
        desk.setGhost(GhostState())
        let chats = ChatsModel(desk: desk), keys = try maya.keys(), me = yapper.snapshot.card!
        let phone = YapMeshEngine(
            gate: YapMeshGate { false }, folder: MeshFolder(directory: folder()), secrets: YapperMemorySecrets(),
            transport: YapMeshLoopbackTransport(room: room), app: "iPhone", people: { YapMeshPeople(keys: keys, contacts: [me], met: []) },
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
        await eventually("chats with people") { mac.desk.hasIdentity }
        XCTAssertEqual(mac.desk.holdings, nothing)
        XCTAssertEqual(AppStore.Tab.primary.map(\.rawValue), ["Home", "Vibes", "Chats", "People", "History", "Settings"])
        mac.chats.setShown(true)
        await eventually("open") { mac.desk.holdings.isOpen }
        XCTAssertFalse(mac.desk.holdings.isRunning, "and nobody is told that this Mac is here")
        mac.desk.setNearby(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        // Under the lock the tab stays.
        mac.gate.setScreenLocked(true)
        XCTAssertTrue(mac.desk.hasIdentity)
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

    /// Makima is held to the same three locks, is there without a Yapper ID, and nothing said to her is on the mesh.
    func testMakimaIsAChatHeldToTheSameLocks() async throws {
        let mac = try await mac(), makima = mac.desk.makima
        let line = YapMakimaSource(kind: .ambient, session: "s", item: "1", speaker: "Maya", text: "The van is booked for Friday.", at: Date())
        makima.means = YapMakimaMeans(known: { ["Maya"] }, gather: { _ in ([line], [:]) }, writers: [])
        mac.chats.setShown(true)
        await eventually("read") { makima.hasLoaded }
        mac.chats.showMakima()
        let thread = try XCTUnwrap(mac.chats.thread)
        thread.draft = "What did Maya say about the van?"
        thread.sendText()
        await eventually("answered") { thread.messages.count == 2 }
        XCTAssertEqual(makima.turns.last?.sources, [line])
        let theirs = try await mac.desk.engine.conversations()
        XCTAssertEqual(theirs, [])
        for way in 0..<3 {
            switch way {
            case 0:
                mac.mute.set(true)
                mac.desk.privacyChanged()
            case 1: mac.gate.setVaultOn(true)
            default: mac.gate.setScreenLocked(true)
            }
            XCTAssertEqual(makima.turns, [], "way \(way)")
            XCTAssertEqual(thread.messages, [])
            XCTAssertNil(mac.chats.thread)
            makima.ask("Anything?")
            XCTAssertEqual(makima.turns, [])
            switch way {
            case 0:
                mac.mute.set(false)
                mac.desk.privacyChanged()
            case 1: mac.gate.setVaultOn(false)
            default: mac.gate.setScreenLocked(false)
            }
            await eventually("back") { makima.turns.count == 2 }
        }
    }

    /// Sealed by the Ambient Vault, deleted, or a picture that was deleted, covered or locked: an answer is not a way
    /// to go on reading it.
    func testWhatWasSealedOrDeletedLeavesHerAnswers() async throws {
        let mac = try await mac(), makima = mac.desk.makima, index = MeetingSearchIndex(databaseURL: folder().appendingPathComponent("search.sqlite"))
        defer { index.close() }
        let tag = UUID().uuidString
        func line(_ name: String, _ kind: YapMakimaSource.Kind = .ambient) -> YapMakimaSource {
            YapMakimaSource(
                kind: kind, session: kind == .visual ? nil : name + tag, item: (kind == .visual ? "p-" : "") + name + tag, speaker: "Maya",
                text: "The van is booked for Friday.", at: Date())
        }
        let lines = [line("sealed"), line("alsoSealed"), line("deleted"), line("photo", .visual), line("kept")]
        var next = 0
        makima.means = YapMakimaMeans(known: { ["Maya"] }, gather: { _ in ([lines[next]], [:]) }, writers: [])
        mac.chats.setShown(true)
        await eventually("read") { makima.hasLoaded }
        for place in lines.indices {
            next = place
            makima.ask("What did Maya say about the van?")
            await eventually("answered") { !makima.isAnswering && makima.turns.count == 2 * place + 2 }
        }
        func left() -> [YapMakimaSource] { makima.turns.flatMap(\.sources) }
        XCTAssertEqual(left(), lines)

        var told: [String] = []
        let watch = NotificationCenter.default.addObserver(forName: MeetingSearchIndex.didDelete, object: nil, queue: nil) { note in
            if let id = note.object as? String, id.hasSuffix(tag) { told.append(id) }
        }
        defer { NotificationCenter.default.removeObserver(watch) }
        // As the vault does it, and as deleting does.
        index.remove(ids: ["sealed" + tag, "alsoSealed" + tag])
        XCTAssertEqual(told.sorted(), ["alsoSealed" + tag, "sealed" + tag])
        await eventually("both sealed ones") { left() == Array(lines[2...]) }
        index.remove(id: "deleted" + tag)
        XCTAssertEqual(told.count, 3, "said once")
        await eventually("the deleted one") { left() == Array(lines[3...]) }
        index.index.removeVisualsSync(ids: ["photo" + tag])
        await eventually("the picture") { left() == [lines[4]] }
        XCTAssertEqual(makima.turns.filter { $0.text == "What this was about can’t be shown any more." }.count, 4)

        // The vault seals while the page is shut. What she said is gone when it opens.
        mac.gate.setVaultOn(true)
        index.remove(ids: ["kept" + tag])
        mac.gate.setVaultOn(false)
        await eventually("the last one") { makima.turns.count == 10 && left().isEmpty }
    }

    /// The same code as on the iPhone reads a question here: a word of asking with a letter wrong is no subject, and
    /// her chat is never kept out of screenshots.
    func testAQuestionTypedInAHurryIsUnderstoodAndHerChatCanBePhotographed() async throws {
        let now = Date(timeIntervalSince1970: 1_798_113_600), day = Calendar.current.startOfDay(for: now)
        let lines = [
            YapMakimaSource(kind: .meeting, session: "m", item: "1", title: "Launch Review", speaker: "Maya Rao", text: "The budget is fourteen thousand.", at: day.addingTimeInterval(-50_000)),
            YapMakimaSource(kind: .ambient, session: "a", item: "2", speaker: "Maya Rao", text: "The lens hood fits the old mount.", at: day.addingTimeInterval(-40_000)),
        ]
        for text in ["summerize yesterday", "sumarize what happened yesterday", "Summarize yesterday", "what hapened yestrday"] {
            let question = YapMakimaQuestion(text, known: ["Maya Rao"], now: now)
            XCTAssertFalse(question.namesASubject, text)
            XCTAssertEqual(question.when?.phrase, "yesterday", text)
            XCTAssertEqual(YapMakimaSearch.find(question, in: lines, limit: 20), lines, text)
        }
        XCTAssertTrue(YapMakimaQuestion("What about the summer yesterday?", known: [], now: now).namesASubject)
        let mac = try await mac()
        mac.chats.setShown(true)
        mac.chats.showMakima()
        let hers = try XCTUnwrap(mac.chats.thread)
        XCTAssertTrue(hers.allowsScreenshots)
        await eventually("read") { mac.desk.makima.hasLoaded }
        XCTAssertTrue(hers.allowsScreenshots)
        mac.chats.open(mac.maya.card.yapperID)
        let theirs = try XCTUnwrap(mac.chats.thread)
        XCTAssertFalse(theirs.allowsScreenshots, "with somebody else in it, a chat is kept out of them until both say otherwise")
        // What her chat offers is what there is to answer from.
        mac.desk.makima.means = YapMakimaMeans(known: { ["Maya Rao"] }, gather: { _ in ([lines[1]], [:]) }, writers: [])
        let offered = await mac.desk.makima.suggestions()
        XCTAssertNil(offered.note)
        mac.desk.makima.means = YapMakimaMeans(known: { [] }, gather: { _ in ([], [:]) }, writers: [])
        let nothing = await mac.desk.makima.suggestions()
        XCTAssertEqual(nothing.asks, [])
        XCTAssertEqual(nothing.note, YapMakimaSuggestions.nothingYet)
        let older = await mac.desk.makima.suggestions(hasMore: true)
        XCTAssertNil(older.note, "there is something, only not of this week")
        mac.gate.setScreenLocked(true)
        let locked = await mac.desk.makima.suggestions()
        XCTAssertEqual(locked.asks, [])
        XCTAssertNil(locked.note)
    }

    func testWhatSheMayDoOnThisMacIsWhatWasApproved() throws {
        let hook = try MakimaTrigger(phrase: "morning focus", action: .app, value: "Calendar").hook(id: "focus")
        var ran: [String] = []
        let actions = MakimaChatActions(commands: { [hook] }, run: { one, _ in ran.append(one.id) }, engine: { nil })
        XCTAssertNotNil(actions.command("morning focus"))
        XCTAssertNil(actions.command("what about the morning focus group"))
        XCTAssertNotNil(actions.act("morning focus"))
        XCTAssertEqual(ran, ["focus"])
        XCTAssertEqual(actions.act("open Safari")?.text, "Turn on Makima’s computer control in Settings and I can do that.")
        // Anything with a consequence waits for a yes.
        let gate = MakimaControlEngine(mode: { .assist }, sessionUnlocked: { true }, snapshotProvider: { nil }, executor: { _, _, _ in
            XCTFail("nothing is done here")
            return .init(ok: false, message: "", usedBackgroundAX: false, dispatchMs: 0)
        })
        XCTAssertEqual(MakimaChatActions(commands: { [] }, run: { _, _ in }, engine: { gate }).confirm(true).text, "That is no longer waiting. Ask again.")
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

    // MARK: - What is read, and what is played

    func testOnlyWhatIsInFrontOfSomebodyIsRead() async throws {
        let mac = try await mac()
        mac.desk.setNearby(true)
        mac.chats.setShown(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        try await mac.phone.send("one", to: mac.me)
        await eventually("one") { mac.desk.unreadChats == 1 }
        mac.chats.open(mac.maya.card.yapperID)
        let thread = try XCTUnwrap(mac.chats.thread)
        await eventually("shown") { thread.messages.count == 1 }
        XCTAssertFalse(thread.isSeen, "no page has said that it is there")
        let page = UUID()
        // The page is there, and something lies over it: a photo, a sheet or Chat Info.
        mac.chats.setInFront(thread, page: page, true)
        await eventually("read") { mac.desk.unreadChats == 0 }
        mac.chats.setInFront(thread, page: page, false)
        try await mac.phone.send("two", to: mac.me)
        await eventually("two") { thread.messages.count == 2 && mac.desk.unreadChats == 1 }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(mac.desk.unreadChats, 1)
        mac.chats.setInFront(thread, page: page, true)
        await eventually("read as well") { mac.desk.unreadChats == 0 }
        // Drawn on another page, and the one before is gone only after that.
        let next = UUID()
        mac.chats.setInFront(thread, page: next, true)
        mac.chats.setInFront(thread, page: page, false)
        XCTAssertTrue(thread.isSeen)
        // Another tab.
        mac.chats.setShown(false)
        XCTAssertFalse(thread.isSeen)
        mac.chats.setShown(true)
        XCTAssertTrue(thread.isSeen)
        // The page of a chat that is not the open one any more says nothing for the one that is.
        mac.chats.open(nil)
        mac.chats.setInFront(thread, page: page, true)
        XCTAssertFalse(thread.isSeen)
    }

    /// Drawn in a window, with Chat Info beside the chat, over it, and instead of it.
    func testChatInfoOverTheChatHidesIt() async throws {
        let mac = try await mac()
        mac.desk.setNearby(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        try await mac.phone.send("one", to: mac.me)
        await eventually("one") { mac.desk.unreadChats == 1 }
        mac.chats.open(mac.maya.card.yapperID)
        let thread = try XCTUnwrap(mac.chats.thread), store = AppStore(config: Config(), state: DaemonState())
        store.mesh = mac.desk
        store.chats = mac.chats
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: ChatsView(store: store))
        host.sizingOptions = []
        window.contentView = host
        for (width, showsInfo, isSeen) in [(900, false, true), (900, true, true), (700, true, false), (700, false, true), (620, true, false), (620, false, true), (900, false, true), (620, false, true)] {
            mac.chats.showsInfo = showsInfo
            window.setContentSize(NSSize(width: width, height: 600))
            // Long enough for a page that goes to say so.
            for _ in 0..<15 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            await eventually("\(width), info \(showsInfo)") {
                host.layoutSubtreeIfNeeded()
                return thread.isSeen == isSeen
            }
        }
    }

    func testThePlayerStopsUnderTheLockAndItsClockWithThePause() async throws {
        let lock = PhoneSyncLiveFlag(false), player = ChatPlayer(isLocked: { lock.isOn }), id = Data([1])
        // Nobody has to hear a test.
        let file = try XCTUnwrap(YapMeshVoiceCodec.encode(Array(repeating: 0, count: 16_000 * 20)))
        func press() { player.toggle(id, duration: 20, file: { file }, failed: { XCTFail($0) }) }
        press()
        for _ in 0..<100 where player.current != nil && !player.isPlaying { try await Task.sleep(nanoseconds: 20_000_000) }
        try XCTSkipUnless(player.isPlaying, "this Mac has nothing to play through")
        XCTAssertNotNil(player.clock)
        press()
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.clock)
        XCTAssertEqual(player.current, id)
        press()
        XCTAssertTrue(player.isPlaying)
        XCTAssertNotNil(player.clock)
        // Nobody tells it about the lock.
        lock.set(true)
        await eventually("stopped") { player.current == nil && !player.isPlaying && player.clock == nil }
        press()
        XCTAssertNil(player.current)
        // It comes on while the file is on its way.
        lock.set(false)
        player.toggle(id, duration: 20, file: {
            lock.set(true)
            return file
        }, failed: { XCTFail($0) })
        XCTAssertEqual(player.current, id)
        await eventually("nothing left") { player.current == nil }
        XCTAssertFalse(player.isPlaying)
    }

    // MARK: - Dropped on a chat

    func testAFileFromTheFinderIsTakenAndNothingUnderTheLock() async throws {
        final class Taken: @unchecked Sendable { var drafts: [ChatDraft?] = [] }
        let folder = folder(), lock = PhoneSyncLiveFlag(false), taken = Taken()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let photo = folder.appendingPathComponent("ridge.png"), words = folder.appendingPathComponent("notes.txt")
        try picture().write(to: photo)
        try Data("no picture".utf8).write(to: words)
        func drop(_ item: NSItemProvider) -> Bool { ChatMedia.take([item], isLocked: { lock.isOn }, done: { taken.drafts.append($0) }) }
        // As the Finder says it: where the file is, and not what is in it.
        let finder = NSItemProvider(object: photo as NSURL)
        XCTAssertFalse(finder.hasItemConformingToTypeIdentifier("public.image"))
        XCTAssertTrue(drop(finder))
        await eventually("the photo") { taken.drafts.count == 1 }
        XCTAssertEqual(taken.drafts[0]?.outgoing.width, 1_200)
        XCTAssertTrue(drop(NSItemProvider(object: words as NSURL)))
        await eventually("a file") { taken.drafts.count == 2 }
        XCTAssertEqual(taken.drafts[1]?.outgoing.kind, .file)
        XCTAssertEqual(taken.drafts[1]?.outgoing.name, "notes.txt")
        ChatMedia.removeWaiting()
        let data = try picture(), browser = NSItemProvider()
        browser.registerDataRepresentation(forTypeIdentifier: "public.png", visibility: .all) { $0(data, nil); return nil }
        XCTAssertTrue(drop(browser))
        await eventually("the picture itself") { taken.drafts.count == 3 }
        XCTAssertNotNil(taken.drafts[2])
        lock.set(true)
        XCTAssertFalse(drop(NSItemProvider(object: photo as NSURL)))
        // On while it is read.
        lock.set(false)
        let late = NSItemProvider()
        late.registerDataRepresentation(forTypeIdentifier: "public.png", visibility: .all) {
            lock.set(true)
            $0(data, nil)
            return nil
        }
        XCTAssertTrue(drop(late))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(taken.drafts.count, 3)
    }

    /// Copied to be sent, and then the lock, Cancel, or a second one in its place.
    func testNothingThatWasNotSentStaysOnTheDisk() async throws {
        ChatMedia.removeWaiting()
        let folder = folder(), words = folder.appendingPathComponent("notes.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("a secret".utf8).write(to: words)
        func waiting() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: ChatMedia.waitingFolder().path) }
        func draft() throws -> ChatDraft { try XCTUnwrap(ChatMedia.file(at: words)) }
        // Dropped, and locked while it was copied: asked for the third time, on the main thread, the lock is on.
        final class Asked: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var isLocked: Bool { lock.withLock { count += 1; return count > 2 } }
            var times: Int { lock.withLock { count } }
        }
        let asked = Asked()
        XCTAssertTrue(ChatMedia.take([NSItemProvider(object: words as NSURL)], isLocked: { asked.isLocked }, done: { _ in XCTFail("given under the lock") }))
        try await eventually("dropped again") { try asked.times >= 3 && waiting().isEmpty }

        let mac = try await mac()
        mac.desk.setNearby(true)
        mac.chats.setShown(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        mac.chats.open(mac.maya.card.yapperID)
        let thread = try XCTUnwrap(mac.chats.thread)
        // Cancel, as the sheet does it.
        thread.preview(try draft())
        XCTAssertEqual(try waiting().count, 1)
        thread.sending = nil
        XCTAssertEqual(try waiting(), [])
        // Another one in its place.
        thread.preview(try draft())
        thread.preview(try draft())
        XCTAssertEqual(try waiting().count, 1)
        // Sent: it is there until it has gone, and arrives.
        thread.confirm(try XCTUnwrap(thread.sending).outgoing)
        try await eventually("on the iPhone") {
            guard case .media(let media)? = try await mac.phone.messages(with: mac.me).last?.body else { return false }
            return media.attachment.name == "notes.txt" && media.standing == .here
        }
        try await eventually("and gone from here") { try waiting().isEmpty }
        // Privacy Mute goes on while the file is made, before anybody has been told.
        let late = try draft(), sent = try draft()
        mac.mute.set(true)
        XCTAssertFalse(mac.desk.isLocked, "not told yet")
        thread.preview(late)
        XCTAssertNil(thread.sending)
        thread.confirm(sent.outgoing)
        XCTAssertEqual(try waiting(), [])
        // And with one in front of the person.
        mac.mute.set(false)
        thread.preview(try draft())
        mac.mute.set(true)
        mac.desk.privacyChanged()
        XCTAssertNil(thread.sending)
        XCTAssertEqual(try waiting(), [])
    }

    func testAChosenFileIsOnlyReadWhenItIsAPictureOfASensibleSize() throws {
        let folder = folder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let huge = folder.appendingPathComponent("huge.png")
        XCTAssertTrue(FileManager.default.createFile(atPath: huge.path, contents: try picture()))
        XCTAssertNotNil(ChatMedia.photo(at: huge))
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(ChatMedia.maxFile) + 1)
        try handle.close()
        XCTAssertNil(ChatMedia.photo(at: huge))
        XCTAssertNil(ChatMedia.photo(at: folder))
        XCTAssertNil(ChatMedia.photo(at: folder.appendingPathComponent("missing.png")))
    }

    // MARK: - Groups, files and meetings

    private func meeting() -> YapMeshMeeting {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        return YapMeshMeeting(
            title: "Trip Planning", startedAt: start, duration: 1_480, notes: "Lake road, not the highway. Leave at six.",
            lines: [
                .init(speaker: "You", text: "Shall we take the lake road?", time: start + 2, isMe: true),
                .init(speaker: "Dev", text: "Only if we stop for the view.", time: start + 9, isMe: false)
            ], stretches: [.init(start: start, offset: 0, duration: 1_480)])
    }

    func testAMeetingThatIsSharedIsKeptAsOneOfThisMacWithWhoItIsFrom() async throws {
        let mac = try await mac(), root = folder(), scratch = folder()
        mac.desk.setNearby(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sound = scratch.appendingPathComponent("sound.m4a"), heard = Data((0..<7_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try heard.write(to: sound)
        let id = try await mac.phone.send(meeting().named("Maya").outgoing(audio: sound, in: scratch), to: mac.me)
        try await eventually("its words") { (try? await mac.desk.engine.head(of: id)) != nil }
        func message() async throws -> YapMeshMessage {
            let all = try await mac.desk.engine.messages(with: mac.maya.card)
            return try XCTUnwrap(all.first { $0.id == id })
        }
        let keeper = MeshKeeper(desk: mac.desk, meetings: root)
        // Before its sound is asked for: the words are enough.
        let saved = try await keeper.saveMeeting(message(), from: "Maya Rao"), kept = root.appendingPathComponent(saved)
        let doc = try XCTUnwrap(MeetingStore.loadTranscript(in: kept))
        XCTAssertEqual(doc.sharedBy, "Maya Rao")
        XCTAssertEqual(doc.title, "Trip Planning")
        XCTAssertEqual(doc.segments.map(\.speakerLabel), ["Maya", "Dev"])
        XCTAssertFalse(doc.speakers.contains(where: \.isYou), "this Mac's person was not there")
        XCTAssertEqual(MeetingStore.loadNotes(in: kept), "Lake road, not the highway. Leave at six.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.appendingPathComponent("audio.m4a").path))
        XCTAssertEqual(MeetingStore.listSessions(root: root).map(\.id), [saved])
        try await mac.desk.engine.fetch(id)
        try await eventually("its sound") {
            if case .media(let media) = try await message().body { return media.standing == .here } else { return false }
        }
        let again = try await keeper.saveMeeting(message(), from: "Maya Rao")
        XCTAssertEqual(again, saved)
        XCTAssertEqual(try Data(contentsOf: kept.appendingPathComponent("audio.m4a")), heard)
        // Not under the lock, and not what the sender does not let go of.
        let last = try await message()
        mac.gate.setScreenLocked(true)
        do {
            try await keeper.saveMeeting(last, from: "Maya Rao")
            XCTFail("kept under the lock")
        } catch { XCTAssertEqual(error as? YapMesh.Failure, .locked) }
        mac.gate.setScreenLocked(false)
        var lent = try meeting().outgoing(audio: nil, in: scratch)
        lent.maySave = false
        let other = try await mac.phone.send(lent, to: mac.me)
        try await eventually("the other one") { try await mac.desk.engine.messages(with: mac.maya.card).contains { $0.id == other } }
        let all = try await mac.desk.engine.messages(with: mac.maya.card), borrowed = try XCTUnwrap(all.first { $0.id == other })
        XCTAssertNil(MeshKeeper.mayKeep(borrowed))
        do {
            try await keeper.saveMeeting(borrowed, from: "Maya Rao")
            XCTFail("kept what was only lent")
        } catch { XCTAssertTrue(error is MeshKeeper.Problem) }
    }

    /// The bubbles of a chat are drawn again for nothing but their messages. What was kept since is not in a message:
    /// the card of a meeting listens for it, and says "In My Meetings" once it is.
    func testTheCardOfAMeetingSaysThatItWasKept() async throws {
        let mac = try await mac(), root = folder(), scratch = folder()
        mac.chats.meetings = root
        mac.desk.setNearby(true)
        mac.chats.setShown(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = try await mac.phone.send(meeting().named("Maya").outgoing(audio: nil, in: scratch), to: mac.me)
        try await eventually("its words") { (try? await mac.desk.engine.head(of: id)) != nil }
        mac.chats.open(mac.maya.card.yapperID)
        let thread = try XCTUnwrap(mac.chats.thread)
        await eventually("shown") { thread.messages.contains { $0.id == id } }
        let message = try XCTUnwrap(thread.messages.first { $0.id == id })
        XCTAssertNotNil(MeshKeeper.mayKeep(message))
        // One bubble, as the list has it: the same for as long as its message is.
        let size = CGSize(width: 420, height: 160)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: ChatBubble(
            message: message, name: "Maya Rao", isFirst: true, isLast: true, maxWidth: 380, tint: .orange,
            doing: ChatBubbleDoing(thread: thread, model: mac.chats, player: mac.chats.player)).equatable().frame(width: size.width, height: size.height))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        func picture() async throws -> Data {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 700_000_000)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.tiffRepresentation)
        }
        let before = try await picture(), kept = mac.chats.keptRevision
        let same = try await picture()
        XCTAssertEqual(before, same, "it stands still while nothing is kept")
        mac.chats.saveMeeting(message, from: "Maya Rao")
        await eventually("kept") { mac.chats.keptRevision > kept }
        XCTAssertEqual(MeetingStore.listSessions(root: root).count, 1)
        XCTAssertEqual(thread.messages.first { $0.id == id }, message, "the message is what it was: nothing else draws the bubble again")
        let after = try await picture()
        XCTAssertNotEqual(after, before, "Save to My Meetings has become In My Meetings")
        window.contentView = NSView()
    }

    // MARK: - The lock, before the chats have heard of it

    /// Privacy Mute is asked where it is kept, on any thread, and the chats hear of it a turn later. In between,
    /// nothing that was in the field goes, and nothing is put into it.
    func testNothingIsSentOrPutBackUnderALockTheChatsHaveNotHeardOf() async throws {
        let mac = try await mac()
        mac.desk.setNearby(true)
        mac.chats.setShown(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        try await mac.phone.send("Are you coming tonight?", to: mac.me)
        await eventually("listed") { mac.desk.conversations.count == 1 }
        mac.chats.open(mac.maya.card.yapperID)
        let thread = try XCTUnwrap(mac.chats.thread)
        await eventually("shown") { thread.messages.count == 1 }
        thread.draft = "Not under the lock"
        mac.mute.set(true)
        XCTAssertTrue(thread.isLockedNow)
        XCTAssertFalse(mac.desk.isLocked, "nobody has told the desk yet")
        thread.sendText()
        XCTAssertEqual(thread.draft, "Not under the lock", "not taken out of the field to go")
        XCTAssertNil(thread.problem)
        // One that was not sent keeps its words to itself as well.
        var failed = try XCTUnwrap(thread.messages.first)
        failed.state = .notSent(.refused)
        thread.draft = ""
        thread.again(failed, name: "Maya Rao")
        XCTAssertEqual(thread.draft, "")
        XCTAssertNil(thread.toast)
        try? await Task.sleep(nanoseconds: 300_000_000)
        let got = try await mac.phone.messages(with: mac.me)
        XCTAssertEqual(got.count, 1, "nothing left this Mac")
        XCTAssertEqual(thread.messages.count, 1)
        // With the lock off again, both do what they are for.
        mac.mute.set(false)
        thread.again(failed, name: "Maya Rao")
        XCTAssertEqual(thread.draft, "Are you coming tonight?", "back in the field, to go again")
        XCTAssertEqual(thread.toast, YapMeshWords.detail(.notSent(.refused), name: "Maya Rao"))
        // Not over words that somebody has begun to write, and nothing for one that went.
        thread.draft = "Half a"
        thread.again(failed, name: "Maya Rao")
        XCTAssertEqual(thread.draft, "Half a")
        failed.state = .read(at: Date())
        thread.draft = ""
        thread.again(failed, name: "Maya Rao")
        XCTAssertEqual(thread.draft, "")
        thread.draft = "On my way"
        thread.sendText()
        XCTAssertEqual(thread.draft, "")
        await eventually("sent") { thread.messages.count == 2 }
        try await eventually("there") { try await mac.phone.messages(with: mac.me).count == 2 }
    }

    func testAPhotoGoesIntoAmbientWithWhoItIsFrom() async throws {
        let mac = try await mac()
        mac.desk.setNearby(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        var photo = try XCTUnwrap(ChatMedia.photo(picture())).outgoing
        (photo.caption, photo.maySave) = ("Our spot", true)
        let id = try await mac.phone.send(photo, to: mac.me)
        try await eventually("here") {
            if case .media(let media)? = try await mac.desk.engine.messages(with: mac.maya.card).first?.body { return media.standing == .here } else { return false }
        }
        let all = try await mac.desk.engine.messages(with: mac.maya.card), message = try XCTUnwrap(all.first { $0.id == id })
        // As a photo of a paired iPhone comes in, into a folder of the test's own.
        let store = PhoneSyncMediaStore(), root = folder()
        store.environment = {
            var environment = PhoneSyncMediaEnvironment()
            environment.root = root
            environment.ambientVaultLocked = false
            return environment
        }
        let device = PhoneSyncDevice(deviceId: "chats", deviceName: "Chats", tokenHash: "", pairedAt: 0)
        let keeper = MeshKeeper(desk: mac.desk, meetings: folder(), takePhoto: { body in
            let answer = await store.respond(to: PhoneSyncHTTPRequest(method: "POST", path: "/v1/media", body: body), device: device, now: Date())
            return (try? JSONDecoder().decode(PhoneSyncMediaResponse.self, from: answer.body))?.saved == true
        })
        try await keeper.addToAmbient(message, from: "Maya Rao")
        try await keeper.addToAmbient(message, from: "Maya Rao")
        let records = PhoneSyncMediaFiles.dayFolders(in: root).flatMap { day -> [PhoneSyncMediaRecord] in
            let directory = root.appendingPathComponent(day)
            return ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasSuffix(".json") }
                .compactMap { PhoneSyncMediaFiles.record(inSidecar: $0, of: directory) }
        }
        XCTAssertEqual(records.map(\.caption), ["From Maya Rao · Our spot"], "twice is once")
    }

    func testTheWindowOfAChatIsLeftOutOfScreenshotsUntilTheyAreAllowed() async throws {
        let mac = try await mac()
        mac.desk.setNearby(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        try await mac.phone.send("one", to: mac.me)
        await eventually("listed") { mac.desk.conversations.count == 1 }
        let store = AppStore(config: Config(), state: DaemonState())
        store.showOnboarding = false
        store.mesh = mac.desk
        store.chats = mac.chats
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        XCTAssertNotEqual(window.sharingType, .none)
        // Next to invisible, and there: what the window server makes of it is what counts.
        window.alphaValue = 0.01
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func isLeftOut() -> Bool? {
            let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber)) as? [[String: Any]]
            return (list?.first?[kCGWindowSharingState as String] as? Int).map { $0 == 0 }
        }
        let host = NSHostingView(rootView: ChatsView(store: store))
        host.sizingOptions = []
        window.contentView = host
        func settles(_ isOut: Bool, _ what: String) async {
            await eventually(what) {
                host.layoutSubtreeIfNeeded()
                return ChatShield.Windows.shared.isProtected(window) == isOut
                    && isLeftOut() ?? isOut == (isOut || !ChatShield.Windows.canProtectAgain)
            }
        }
        await settles(true, "the list")
        mac.chats.open(mac.maya.card.yapperID)
        mac.chats.showsInfo = true
        await settles(true, "the chat")
        let thread = try XCTUnwrap(mac.chats.thread)
        thread.allowScreenshots(true)
        await eventually("said") { thread.iAllowScreenshots }
        XCTAssertFalse(thread.allowsScreenshots)
        XCTAssertTrue(ChatShield.Windows.shared.isProtected(window), "one of the two is not enough")
        try await mac.phone.allowScreenshots(true, in: .person(mac.me))
        await settles(false, "allowed by both")
        thread.allowScreenshots(false)
        await settles(true, "off again")
        window.contentView = NSView()
        await settles(false, "another tab")
    }

    func testLeavingChatsTabRestoresScreenshotsOnMainWindowEvenOnMacOS27() async throws {
        let mac = try await mac()
        mac.desk.setNearby(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        try await mac.phone.send("secret", to: mac.me)
        await eventually("listed") { mac.desk.conversations.count == 1 }

        let store = AppStore(config: Config(), state: DaemonState())
        store.showOnboarding = false
        store.mesh = mac.desk
        store.chats = mac.chats

        let controller = SettingsWindowController(store: store) { _ in }
        controller.show(tab: .chats)
        let firstWindow = try XCTUnwrap(controller.window)
        firstWindow.alphaValue = 0.01
        defer { controller.window?.close() }

        await eventually("chats tab shields main window") {
            guard let w = controller.window else { return false }
            w.contentView?.layoutSubtreeIfNeeded()
            return ChatShield.Windows.shared.isProtected(w) && w.sharingType == .none
        }

        // Switching to Settings must release the shield and (on macOS 27 where sharingType is sticky)
        // swap in a fresh screenshottable window without requiring a manual layout flush.
        store.selectedTab = .settings
        await eventually("settings tab restores screenshottable window") {
            guard let w = controller.window else { return false }
            return !ChatShield.Windows.shared.isProtected(w) && w.sharingType != .none
        }
        let settingsWindow = try XCTUnwrap(controller.window)
        settingsWindow.alphaValue = 0.01

        // Returning to Chats must shield the refreshed window again.
        store.selectedTab = .chats
        await eventually("returning to chats re-shields window") {
            guard let w = controller.window else { return false }
            return ChatShield.Windows.shared.isProtected(w) && w.sharingType == .none
        }
    }

    /// With `YAP_MESH_PNGS`: a group with a meeting, a file on its way and somebody's screenshot.
    func testAGroupRenders() async throws {
        let directory = ProcessInfo.processInfo.environment["YAP_MESH_PNGS"].map { URL(fileURLWithPath: $0) } ?? folder(), scratch = folder()
        for one in [directory, scratch] { try FileManager.default.createDirectory(at: one, withIntermediateDirectories: true) }
        let dev = try Person("Dev Patel", 1), mac = try await mac(others: [dev]), engine = mac.desk.engine
        mac.desk.setNearby(true)
        mac.chats.setShown(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        let id = try await engine.makeGroup("Lake Trip", with: [mac.maya.card, dev.card]), group = YapMeshAddress.group(id)
        try await eventually("in it") { try await mac.phone.conversations().contains { $0.id == id } }
        try await mac.phone.joinGroup(id)
        let question = try await engine.send("Who can bring the big tent?", to: group)
        try await eventually("asked") { try await mac.phone.messages(in: group).contains { $0.id == question } }
        try await mac.phone.send("Me. Here is how we split it all.", to: group, replyTo: question)
        try await mac.phone.send(meeting().named("Maya").outgoing(audio: nil, in: scratch), to: group)
        let map = scratch.appendingPathComponent("map.pdf")
        try Data(repeating: 7, count: 48_000_000).write(to: map)
        var file = YapMeshOutgoing(kind: .file, file: Data(), mime: "application/pdf", source: .library, time: Date())
        (file.url, file.name, file.maySave) = (map, "Lake District Map.pdf", true)
        let large = try await mac.phone.send(file, to: group)
        try await eventually("the file") { try await engine.messages(in: group).contains { $0.id == large } }
        try await engine.fetch(large)
        try await eventually("stopped half way") {
            guard case .media(let media)? = try await engine.messages(in: group).first(where: { $0.id == large })?.body else { return false }
            if case .coming(let part) = media.standing, part > 0.2 { try await engine.pause(large) }
            if case .paused = media.standing { return true } else { return media.standing == .here }
        }
        try await mac.phone.tellOfScreenshot(in: group)
        await eventually("listed") { mac.desk.conversations.first?.group != nil }
        mac.chats.open(YapMeshGroup.key(id))
        let thread = try XCTUnwrap(mac.chats.thread)
        await eventually("told") { thread.messages.last?.body == .event(.screenshotTaken) }
        XCTAssertEqual(thread.messages.filter { $0.id == large }.map(\.authorName), ["Maya Rao"])
        var state = DaemonState()
        (state.accessibility, state.microphone, state.modelReady) = (true, "granted", true)
        let store = AppStore(config: Config(), state: state)
        store.showOnboarding = false
        store.mesh = mac.desk
        store.chats = mac.chats
        store.selectedTab = .chats
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for showsInfo in [false, true] {
                mac.chats.showsInfo = showsInfo
                try await save(MainWindowView(store: store), CGSize(width: 1_000, height: 760), appearance,
                    directory.appendingPathComponent("mac-group-\(showsInfo ? "info" : "thread")-\(name).png"))
            }
        }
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
        if ProcessInfo.processInfo.environment["YAP_MESH_PNGS"] != nil { try await makimaPictures(mac, store, directory) }
        mac.chats.open(nil)
        try await save(MainWindowView(store: store), CGSize(width: 620, height: 640), .aqua, directory.appendingPathComponent("yap-mesh-pack2-mac-list-620-light.png"))
        mac.gate.setScreenLocked(true)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try await save(MainWindowView(store: store), CGSize(width: 900, height: 640), appearance, directory.appendingPathComponent("yap-mesh-pack2-mac-locked-900-\(name).png"))
        }
    }

    /// What a short message looks like on the Mac: as wide as its words, the two buttons right beside it, and the
    /// clock, the tick and the two ticks of the table. With `YAP_MESH_PNGS` the pictures are kept.
    func testAShortBubbleIsAsWideAsItsWordsAndItsButtonsAreBesideIt() async throws {
        let directory = ProcessInfo.processInfo.environment["YAP_MESH_PNGS"].map { URL(fileURLWithPath: $0) } ?? folder()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let mac = try await mac(), engine = mac.desk.engine, maya = mac.maya.card, me = mac.me
        mac.desk.setNearby(true)
        mac.chats.setShown(true)
        await eventually("linked") { !mac.desk.status.linked.isEmpty }
        let asked = try await mac.phone.send("Are you coming tonight?", to: me)
        await eventually("here") { mac.desk.conversation(maya.yapperID) != nil }
        mac.chats.open(maya.yapperID)
        let thread = try XCTUnwrap(mac.chats.thread)
        var state = DaemonState()
        (state.accessibility, state.microphone, state.modelReady) = (true, "granted", true)
        let store = AppStore(config: Config(), state: state)
        store.showOnboarding = false
        store.mesh = mac.desk
        store.chats = mac.chats
        store.selectedTab = .chats
        // Read by her while this Mac looks at the chat, then delivered and not read, then not gone at all.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: MainWindowView(store: store))
        try await engine.send("ok", to: maya, replyTo: asked)
        try await eventually("read") {
            try await mac.phone.markRead(.person(me))
            if case .read? = thread.messages.last?.state { return true } else { return false }
        }
        try await engine.send("helo", to: maya)
        await eventually("delivered") { if case .delivered? = thread.messages.last?.state { return true } else { return false } }
        mac.phone.lock()
        await eventually("alone") { mac.desk.status.linked.isEmpty }
        try await engine.send("Leaving at six, so be ready by then", to: maya)
        await eventually("waiting") { if case .waiting? = thread.messages.last?.state { return true } else { return false } }
        XCTAssertEqual(thread.messages.count, 4)
        XCTAssertEqual(thread.rows.count, 6, "the day, where the new ones begin, and the four")
        window.contentView = NSView()
        // The size a bubble takes is that of its words.
        func width(_ text: String) -> CGFloat {
            let message = thread.messages.first { $0.body == .text(text) } ?? thread.messages[0]
            let bubble = ChatBubble(
                message: message, name: "Maya Rao", isFirst: true, isLast: true, maxWidth: 520, tint: .orange,
                doing: ChatBubbleDoing(thread: thread, model: mac.chats, player: mac.chats.player))
            return NSHostingView(rootView: bubble).fittingSize.width
        }
        XCTAssertLessThan(width("helo"), 130, "and not as wide as it may be")
        XCTAssertLessThan(width("helo"), width("Leaving at six, so be ready by then"))
        XCTAssertLessThanOrEqual(width("Leaving at six, so be ready by then"), 520.5)
        #if DEBUG
        ChatHover.isShownForPictures = true
        defer { ChatHover.isShownForPictures = false }
        #endif
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try await save(MainWindowView(store: store), CGSize(width: 900, height: 520), appearance, directory.appendingPathComponent("mac-thread-ticks-\(name).png"))
        }
    }

    /// Her chat, with an answer a model wrote, the lines alone when none did, and something that wants a yes.
    private func makimaPictures(_ mac: Mac, _ store: AppStore, _ directory: URL) async throws {
        let day = Calendar.current.startOfDay(for: Date()).addingTimeInterval(-86_400)
        func line(_ item: String, _ speaker: String, _ text: String, _ hour: Double, _ kind: YapMakimaSource.Kind = .ambient, _ title: String = "") -> YapMakimaSource {
            YapMakimaSource(kind: kind, session: kind == .visual ? nil : "s-\(title)", item: item, title: title, speaker: speaker, text: text, at: day.addingTimeInterval(hour * 3_600))
        }
        let lines = [
            line("1", "Maya Rao", "The lens hood arrived this morning and it fits the old mount.", 10.2),
            line("2", "Maya Rao", "Let’s rent the van on Friday and drive up before the light goes.", 15.7, .meeting, "Shoot Planning"),
            line("3", "", "Harbour timetable: last ferry 18:40", 12, .visual),
        ]
        let makima = mac.desk.makima
        mac.chats.setShown(true)
        await eventually("read") { makima.hasLoaded }
        makima.means = YapMakimaMeans(
            known: { ["Maya Rao"] }, gather: { _ in (lines, [:]) },
            writers: [.init(.mac, room: .computer) { toolbox, _ in
                let asked = toolbox.prompt.question.text
                if asked.contains("second") { return .init("Maya wants to rent the van on Friday, and drive up before the light goes [T2].") }
                guard asked.contains("Maya") else { return nil }
                return .init("Maya said the lens hood fits the old mount [T1]. She also wants to rent the van on Friday and drive up before the light goes [T2].")
            }])
        makima.means?.mac = { "this Mac" }
        mac.chats.showMakima()
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] where makima.turns.isEmpty {
            try await save(MainWindowView(store: store), CGSize(width: 900, height: 640), appearance, directory.appendingPathComponent("mac-makima-empty-\(name).png"))
        }
        for text in ["What did Maya say yesterday?", "Tell me more about the second one", "When is the last ferry?", "Run shortcut Packing List"] {
            makima.ask(text)
            await eventually("answered") { !makima.isAnswering }
        }
        XCTAssertNil(makima.stage, "nothing is being answered")
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try await save(
                Form { MakimaSettingsSection(store: store) }.formStyle(.grouped), CGSize(width: 640, height: 620), appearance,
                directory.appendingPathComponent("mac-makima-settings-\(name).png"))
        }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for width in [900, 620] {
                try await save(MainWindowView(store: store), CGSize(width: width, height: 900), appearance, directory.appendingPathComponent("mac-makima-thread-\(width)-\(name).png"))
            }
            try await saveMenu(ChatMakimaMenu(makima: makima, isClearing: .constant(false)), appearance, directory.appendingPathComponent("mac-makima-menu-open-\(name).png"))
        }
        // In the middle of an answer, and stopped there.
        makima.means?.writers = [.init(.mac, room: .computer) { _, show in
            while show("Maya said the lens hood fits the old mount [T1]. She also wants to rent the van on Friday and"), !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return nil
        }]
        makima.ask("What did Maya say yesterday?")
        await eventually("writing") { makima.partial != nil }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try await save(MainWindowView(store: store), CGSize(width: 900, height: 640), appearance, directory.appendingPathComponent("mac-makima-writing-\(name).png"))
        }
        // The next question is typed meanwhile: Stop stays, beside Send.
        mac.chats.thread?.draft = "And the van?"
        try await save(MainWindowView(store: store), CGSize(width: 900, height: 640), .darkAqua, directory.appendingPathComponent("mac-makima-writing-draft-dark.png"))
        mac.chats.thread?.draft = ""
        makima.stop()
        XCTAssertEqual(makima.turns.last?.isStopped, true)
        try await save(MainWindowView(store: store), CGSize(width: 900, height: 640), .aqua, directory.appendingPathComponent("mac-makima-stopped-light.png"))
    }

    /// A menu as it is when it is open: in a window of its own, which is there only as long as somebody is in it.
    private func saveMenu<V: View>(_ view: V, _ appearance: NSAppearance.Name, _ url: URL) async throws {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 400, width: 330, height: 190), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(nanoseconds: 300_000_000)
        func button(_ view: NSView) -> NSPopUpButton? { view as? NSPopUpButton ?? view.subviews.lazy.compactMap(button).first }
        let opener = try XCTUnwrap(window.contentView.flatMap(button))
        let menu = try XCTUnwrap(opener.menu)
        menu.appearance = window.appearance
        // Its glass is drawn by the window server, so it is asked for the picture: of the windows of this test alone.
        typealias Draw = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
        let draw = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray")), to: Draw.self)
        var picture: Data?
        let timer = Timer(timeInterval: 0.8, repeats: false) { _ in
            // From the front to the back.
            func rank(_ one: NSWindow) -> Int? {
                let kind = String(describing: type(of: one))
                return one === window ? 2 : !one.isVisible ? nil : kind.contains("Menu") ? 0 : kind.contains("Glass") ? 1 : nil
            }
            var numbers = NSApp.windows.filter { rank($0) != nil }.sorted { rank($0)! < rank($1)! }.map { UnsafeRawPointer(bitPattern: $0.windowNumber) }
            if let list = CFArrayCreate(nil, &numbers, numbers.count, nil), let image = draw(.null, list, 0)?.takeRetainedValue() {
                picture = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            }
            menu.cancelTracking()
        }
        RunLoop.main.add(timer, forMode: .common)
        opener.performClick(nil)
        try XCTUnwrap(picture).write(to: url)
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
