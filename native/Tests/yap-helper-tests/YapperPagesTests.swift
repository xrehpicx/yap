import SwiftUI
import XCTest
@testable import yap_helper

/// The Mac's side of who is who and who can find it: whose voice a contact is, held to the contact book; the
/// one setting for Nearby and the say-so it never gives by itself; and how the pages look. Everybody here is
/// made up.
@MainActor
final class YapperPagesTests: XCTestCase {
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
        func keys() throws -> YapperMeshKeys {
            let device = YapperDeviceKeys()
            return try YapperMeshKeys(card: card, certificate: device.certificate(kind: .iPhone, signedBy: root), device: device, root: root)
        }
    }

    /// This Mac with a Yapper ID, its contacts, and those of them who are in the room.
    private struct Rig {
        let gate: PeoplePrivacyGate, yapper: YapperDesk, mesh: MeshDesk, chats: ChatsModel, defaults: UserDefaults, contacts: [Person]
        var model: YapperModel { yapper.model }
        var me: YapperCard { model.snapshot.card! }
    }

    private func folder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yapper-pages-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func rig(name: String? = "Raj Sharma", contacts names: [String] = ["Maya Rao"], near: Int = 0) throws -> Rig {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), room = YapMeshLoopbackRoom(), suite = "yapper-pages-\(UUID().uuidString)"
        let yapper = YapperDesk(gate: gate, vault: { YapperVault(secrets: YapperMemorySecrets(), file: MemoryFile(), kind: .mac, isLocked: $0) })
        yapper.isPrivacyMuted = { false }
        let contacts = try names.enumerated().map { try Person($1, [4, 1, 5, 2, 6][$0 % 5]) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let mesh = MeshDesk(
            gate: gate, yapper: yapper.model, folder: MeshFolder(directory: folder()), makimaFolder: MeshFolder(directory: folder()),
            secrets: YapperMemorySecrets(), transport: YapMeshLoopbackTransport(room: room), defaults: defaults,
            ghostFile: folder().appendingPathComponent("ghost.json"), isMuted: { false })
        mesh.setGhost(GhostState())
        // After the desk, which hears of who this Mac is as the app's does: when it is read.
        yapper.model.reload()
        if let name {
            yapper.model.attempt { vault in
                try vault.create(name: name)
                for person in contacts { _ = try vault.take(YapperShare(card: person.card), trust: person.card.name == "Sana" ? .verifiedInPerson : .scannedInPerson) }
            }
        }
        let chats = ChatsModel(desk: mesh)
        var engines: [YapMeshEngine] = []
        if let me = yapper.model.snapshot.card {
            for person in contacts.prefix(near) {
                let keys = try person.keys()
                let engine = YapMeshEngine(
                    gate: YapMeshGate { false }, folder: MeshFolder(directory: folder()), secrets: YapperMemorySecrets(),
                    transport: YapMeshLoopbackTransport(room: room), app: "iPhone", people: { YapMeshPeople(keys: keys, contacts: [me], met: []) },
                    conditions: { YapMeshConditions(isPrivacyLocked: false, visibility: YapperVisibility(), isGhostModeOn: false, isNearbyOn: true) })
                engine.unlock()
                engines.append(engine)
            }
        }
        addTeardownBlock { @MainActor in
            mesh.stop()
            engines.forEach { $0.lock() }
        }
        return Rig(gate: gate, yapper: yapper, mesh: mesh, chats: chats, defaults: defaults, contacts: contacts)
    }

    private func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isSo: () async throws -> Bool) async rethrows {
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            if try await isSo() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("not in time: \(what)", file: file, line: line)
    }

    private func axis(_ index: Int) -> [Float] { (0..<256).map { $0 == index ? 1 : 0 } }
    private let nothing = YapMeshEngine.Holdings(isOpen: false, hasTimer: false, isRunning: false, links: 0, strangers: 0)

    // MARK: - Who can find this Mac

    func testNobodyCanFindThisMacUntilOneOfTheThreeClicks() async throws {
        let rig = try rig()
        await eventually("chats with people") { rig.mesh.hasIdentity }
        func consent() -> Bool? { rig.defaults.object(forKey: "mesh.nearby") as? Bool }
        XCTAssertNil(consent(), "never asked")
        XCTAssertEqual(rig.mesh.reach(), .nobody, "what the setting shows, whatever is picked behind it")
        XCTAssertEqual(rig.model.snapshot.visibility.mode(), .everyone)
        // Opening the tab, looking at the card, saying "Stay Hidden" and hiding again: none of them says yes.
        rig.chats.setShown(true)
        await eventually("open") { rig.mesh.holdings.isOpen }
        rig.mesh.answerNearby()
        rig.mesh.choose(.nobody)
        XCTAssertNil(consent())
        XCTAssertFalse(rig.mesh.isNearbyOn)
        XCTAssertFalse(rig.mesh.holdings.isRunning, "nobody is told that this Mac is here")
        XCTAssertEqual(rig.model.snapshot.visibility.mode(), .ghost)
        // Picking one that can be found is the say-so.
        rig.mesh.choose(.contactsOnly)
        XCTAssertEqual(consent(), true)
        XCTAssertEqual(rig.mesh.reach(), .contactsOnly)
        await eventually("running") { rig.mesh.holdings.isRunning }

        // "Start Chatting" is another, and leaves who was picked (Everyone by default).
        let other = try self.rig()
        await eventually("chats with people") { other.mesh.hasIdentity }
        other.mesh.startChatting()
        XCTAssertEqual(other.defaults.object(forKey: "mesh.nearby") as? Bool, true)
        XCTAssertEqual(other.mesh.reach(), .everyone)
        // Everyone stays active (always public unless user switches to Contacts Only or Ghost).
        other.mesh.choose(.everyone)
        XCTAssertEqual(other.mesh.reach(), .everyone)
        XCTAssertEqual(other.mesh.reach(at: Date().addingTimeInterval(YapperVisibility.publicDuration + 1)), .everyone)
    }

    func testGoingGhostIsSilentAndBeingVisibleBringsItBack() async throws {
        let rig = try rig(near: 1)
        await eventually("chats with people") { rig.mesh.hasIdentity }
        rig.mesh.choose(.contactsOnly)
        rig.chats.setShown(true)
        await eventually("linked") { !rig.mesh.status.linked.isEmpty }
        // Go Ghost: the link goes, and nothing is said any more.
        rig.mesh.choose(.nobody)
        XCTAssertTrue(rig.mesh.isGhost)
        XCTAssertEqual(rig.mesh.reach(), .nobody)
        await eventually("silent") { !rig.mesh.holdings.isRunning && rig.mesh.status.linked.isEmpty }
        XCTAssertEqual(rig.defaults.object(forKey: "mesh.nearby") as? Bool, true, "what was said before stays said")
        // "Be Visible" is Everyone (the default) again.
        rig.mesh.beVisible()
        XCTAssertFalse(rig.mesh.isGhost)
        XCTAssertEqual(rig.mesh.reach(), .everyone)
        await eventually("linked again") { !rig.mesh.status.linked.isEmpty }
        // The lock overrides all of it: nothing is picked, and nothing is open.
        rig.gate.setScreenLocked(true)
        rig.mesh.choose(.contactsOnly)
        rig.mesh.startChatting()
        XCTAssertEqual(rig.mesh.holdings, nothing)
        rig.gate.setScreenLocked(false)
        XCTAssertEqual(rig.mesh.reach(), .everyone, "what was clicked under the lock did nothing")
    }

    // MARK: - Whose voice a contact is

    func testALinkGoesIntoTheBookAndWhatTheBookSaysComesBack() throws {
        let rig = try rig(contacts: ["Maya Rao", "Dev Patel"]), root = folder()
        SpeakerVoiceprintStore.enroll(name: "Maya", embedding: axis(1), root: root)
        SpeakerVoiceprintStore.enroll(name: "Dev", embedding: axis(2), root: root)
        func entry(_ name: String) throws -> SpeakerVoiceprintStore.Entry { try XCTUnwrap(SpeakerVoiceprintStore.load(root: root).first { $0.name == name }) }
        func contact(_ name: String) throws -> YapperContact { try XCTUnwrap(rig.model.snapshot.book.contacts.first { $0.name == name }) }
        XCTAssertFalse(YapperVoiceLinks.reconcile(rig.model, root: root), "nobody is linked, and nothing is made up")
        XCTAssertNil(try contact("Maya Rao").voice)

        // Linked here: the person and the book both say so.
        try YapperVoiceLinks.link(try entry("Maya").id, to: try contact("Maya Rao"), in: rig.model, root: root)
        XCTAssertEqual(try entry("Maya").linkedYapperID, try contact("Maya Rao").id)
        XCTAssertEqual(try contact("Maya Rao").voice?.ids, [YapperVoiceLink.id(try entry("Maya").id)])
        XCTAssertFalse(YapperVoiceLinks.reconcile(rig.model, root: root), "in step already")

        // The iPhone says she is nobody's after all.
        let maya = try contact("Maya Rao").id
        rig.model.attempt { try $0.changeBook { try $0.setVoice([], maya, now: Date().addingTimeInterval(60)) } }
        XCTAssertTrue(YapperVoiceLinks.reconcile(rig.model, root: root))
        XCTAssertNil(try entry("Maya").linkedYapperID)
        // And that Dev is Dev, by an id his voice goes by on both.
        let dev = try contact("Dev Patel").id, voice = try entry("Dev").id
        rig.model.attempt { try $0.changeBook { try $0.setVoice(["another-id", voice], dev) } }
        XCTAssertTrue(YapperVoiceLinks.reconcile(rig.model, root: root))
        XCTAssertEqual(try entry("Dev").linkedYapperID, dev)
        // Unlinked here: both again.
        try YapperVoiceLinks.unlink(try contact("Dev Patel"), from: voice, in: rig.model, root: root)
        XCTAssertNil(try entry("Dev").linkedYapperID)
        XCTAssertEqual(try contact("Dev Patel").voice?.isLinked, false)
        // Neither the voice nor its date moved, so no voice is synced because of any of it.
        XCTAssertEqual(try entry("Dev").centroid, axis(2))
    }

    func testALinkFromBeforeIsToldOnceAndALockedPageChangesNothing() throws {
        let rig = try rig(), root = folder()
        SpeakerVoiceprintStore.enroll(name: "Maya", embedding: axis(1), root: root)
        let contact = try XCTUnwrap(rig.model.snapshot.book.contacts.first), voice = try XCTUnwrap(SpeakerVoiceprintStore.load(root: root).first)
        try SpeakerVoiceprintStore.linkYapperID(contact.id, toProfile: voice.id, root: root)
        // Locked, nothing is read and nothing is told.
        rig.gate.setScreenLocked(true)
        XCTAssertFalse(YapperVoiceLinks.reconcile(rig.model, root: root))
        rig.gate.setScreenLocked(false)
        rig.model.reload()
        XCTAssertNil(rig.model.snapshot.book.contact(contact.id)?.voice)
        // Open, the book hears of it. The person stays as they are.
        XCTAssertFalse(YapperVoiceLinks.reconcile(rig.model, root: root))
        XCTAssertEqual(rig.model.snapshot.book.contact(contact.id)?.voice?.ids, [YapperVoiceLink.id(voice.id)])
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: root).first?.linkedYapperID, contact.id)
        let told = rig.model.snapshot.book
        XCTAssertFalse(YapperVoiceLinks.reconcile(rig.model, root: root))
        XCTAssertEqual(rig.model.snapshot.book, told, "and not a second time")
    }

    func testWhoMayBeWhoIsOfferedAndANoIsKeptWithoutAName() throws {
        let rig = try rig(contacts: ["Maya Rao", "Sana"])
        func person(_ name: String, voice: Bool = true, linked: String? = nil) -> QuickSortDesk.Person {
            QuickSortDesk.Person(
                entry: .init(id: "id-\(name)", name: name, centroid: voice ? axis(1) : [], linkedYapperID: linked), strength: .good, conversations: [],
                record: YapRecognitionRecord(answers: []), habits: PersonHabits())
        }
        let book = rig.model.snapshot.book, maya = try XCTUnwrap(book.contacts.first { $0.name == "Maya Rao" })
        let found = YapperVoiceLinks.suggestions([person("Maya"), person("Sana", voice: false), person("Priya")], in: book, defaults: rig.defaults)
        XCTAssertEqual(found, [.init(personID: "id-Maya", contactID: maya.id)], "a name alone is not a voice")
        YapperVoiceLinks.dismiss(found[0], defaults: rig.defaults)
        XCTAssertTrue(YapperVoiceLinks.suggestions([person("Maya")], in: book, defaults: rig.defaults).isEmpty)
        let kept = try XCTUnwrap(rig.defaults.stringArray(forKey: "people.contactSuggestions.dismissed"))
        XCTAssertEqual(kept, [found[0].dismissalKey])
        XCTAssertEqual(kept[0].count, 16)
        XCTAssertFalse(kept[0].localizedCaseInsensitiveContains("maya"))
        XCTAssertFalse(kept[0].contains(maya.id.prefix(8)))
    }

    // MARK: - Faces

    func testTheUsersFaceIsHiddenUnlessItMayBeShown() {
        XCTAssertEqual(MeAvatar.face(isLocked: false, isRead: true, hasCard: true), .card)
        XCTAssertEqual(MeAvatar.face(isLocked: false, isRead: true, hasCard: false), .nobody)
        // Locked, or a vault that could not be read: a plain symbol, and no dot that says "nobody".
        XCTAssertEqual(MeAvatar.face(isLocked: true, isRead: true, hasCard: true), .hidden)
        XCTAssertEqual(MeAvatar.face(isLocked: false, isRead: false, hasCard: false), .hidden)
        XCTAssertEqual(MeAvatar.face(isLocked: false, isRead: false, hasCard: true), .hidden)
        // Privacy Mute hides it at the top of a window, and nowhere else: names stay in People.
        XCTAssertEqual(MeAvatar.face(isLocked: false, isRead: true, hasCard: true, isChrome: true, isMuted: true), .hidden)
        XCTAssertEqual(MeAvatar.face(isLocked: false, isRead: true, hasCard: false, isChrome: true, isMuted: true), .hidden)
        XCTAssertEqual(MeAvatar.face(isLocked: false, isRead: true, hasCard: true, isChrome: false, isMuted: true), .card)
        XCTAssertEqual(MeAvatar.face(isLocked: false, isRead: true, hasCard: true, isChrome: true, isMuted: false), .card)
    }

    func testTheModelSaysWhetherTheVaultWasRead() throws {
        let rig = try rig(name: nil)
        XCTAssertTrue(rig.model.isRead)
        XCTAssertNil(rig.model.snapshot.card)
        rig.gate.setScreenLocked(true)
        XCTAssertFalse(rig.model.isRead, "locked, nobody on it does not mean that this Mac is nobody")
        rig.gate.setScreenLocked(false)
        rig.model.reload()
        XCTAssertTrue(rig.model.isRead)
    }

    // MARK: - What the pages say

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/yap-helper/\(path)"), encoding: .utf8)
    }

    func testReturnNeverAllowsAnIdentityToBeHandedOver() throws {
        let sheets = try source("People/MeAvatar.swift")
        let approval = try XCTUnwrap(sheets.components(separatedBy: "struct YapperApprovalSheet: View {").last)
        XCTAssertTrue(approval.contains(#"Button("Don’t Allow") { desk.answer(false) }.buttonStyle(MatteButtonStyle()).keyboardShortcut(.cancelAction)"#))
        XCTAssertTrue(approval.contains(#"Button("Allow") { desk.answer(true) }.buttonStyle(MatteButtonStyle(prominent: true))"#))
        XCTAssertFalse(approval.contains(".defaultAction"), "nothing on it answers to Return")
        XCTAssertTrue(approval.contains(".font(.system(size: 44, weight: .semibold, design: .monospaced))"))
        // It is a sheet, and the alert it took the place of is gone.
        let page = try source("YapperID/YapperPage.swift")
        XCTAssertTrue(page.contains("YapperApprovalSheet(desk: desk, yapper: yapper, question: question)"))
        XCTAssertFalse(page.contains("Use the Yapper ID From Your iPhone?"))
    }

    /// Nothing is read from the clipboard, taken from a file or put on the clipboard once the lock is on,
    /// and a setup that is opened locked shows nothing of anybody.
    func testTheSetupAndTheKitStayBehindTheLock() throws {
        let setup = try source("People/MeAvatar.swift")
        let sheet = try XCTUnwrap(setup.components(separatedBy: "struct YapperSetupSheet: View {").last?.components(separatedBy: "struct OnboardingYapperStage: View {").first)
        let body = try XCTUnwrap(sheet.components(separatedBy: "    var body: some View {").last)
        let locked = try XCTUnwrap(body.range(of: "if yapper.isLocked {"))
        for shown in ["case .card: card", "buttons"] { XCTAssertLessThan(locked.lowerBound, try XCTUnwrap(body.range(of: shown)).lowerBound, shown) }
        let paste = try XCTUnwrap(sheet.components(separatedBy: "Button(\"Paste Link\") {").last?.components(separatedBy: "finish(opensPage: true)").first)
        XCTAssertLessThan(
            try XCTUnwrap(paste.range(of: "guard !yapper.isLocked else { return }")).lowerBound, try XCTUnwrap(paste.range(of: "NSPasteboard.general.string")).lowerBound)
        XCTAssertTrue(sheet.contains("guard panel.runModal() == .OK, let url = panel.url, !yapper.isLocked else { return }"))
        let sheets = try source("YapperID/YapperSheets.swift")
        let copy = try XCTUnwrap(sheets.components(separatedBy: "Button(\"Copy as Text\") {").last?.components(separatedBy: "YapperRecovery.text(kit)").first)
        XCTAssertLessThan(
            try XCTUnwrap(copy.range(of: "guard !yapper.isLocked else { return }")).lowerBound, try XCTUnwrap(copy.range(of: "NSPasteboard.general.clearContents()")).lowerBound)
    }

    /// Forgetting somebody on the Mac takes the link out of the book first, so that the iPhone is told, and
    /// nothing brings it back once the voice is gone.
    func testForgettingAVoiceLeavesNoLinkInTheBook() throws {
        let rig = try rig(), root = folder()
        SpeakerVoiceprintStore.enroll(name: "Maya", embedding: axis(1), root: root)
        let voice = try XCTUnwrap(SpeakerVoiceprintStore.load(root: root).first { $0.name == "Maya" }).id
        func contact() throws -> YapperContact { try XCTUnwrap(rig.model.snapshot.book.contacts.first) }
        try YapperVoiceLinks.link(voice, to: try contact(), in: rig.model, root: root)
        XCTAssertEqual(try contact().voice?.isLinked, true)

        // What the page does, in its order.
        try YapperVoiceLinks.unlink(try contact(), from: voice, in: rig.model, root: root)
        _ = SpeakerVoiceprintStore.deleteProfile(name: "Maya", root: root)
        XCTAssertEqual(try contact().voice?.isLinked, false)
        XCTAssertTrue(SpeakerVoiceprintStore.load(root: root).isEmpty)
        XCTAssertFalse(YapperVoiceLinks.reconcile(rig.model, root: root))
        XCTAssertEqual(try contact().voice?.isLinked, false)

        let hub = try source("People/PeopleHubView.swift")
        let forget = try XCTUnwrap(hub.components(separatedBy: "Button(\"Forget \\(person.name)\", role: .destructive) {").last?.components(separatedBy: "onBack()").first)
        XCTAssertLessThan(
            try XCTUnwrap(forget.range(of: "try? YapperVoiceLinks.unlink(contact, from: person.id, in: yapper)")).lowerBound,
            try XCTUnwrap(forget.range(of: "store.onDeleteSpeakerProfile?(person.name)")).lowerBound)
    }

    func testThePagesSayWhatWasAgreed() throws {
        let page = try source("YapperID/YapperPage.swift")
        for words in [
            "Two Yapper IDs", #"numbered(1, "Open Yap on \(name)")"#, #"numbered(2, "Choose the one to keep")"#,
            #"numbered(3, "Click Allow here when both show the same four digits")"#, #"Text("Waiting for \(name)…")"#,
            #"Button("Check Again") { desk.ask() }"#, "Let them scan this with Yap on an iPhone.", ".frame(width: 148, height: 148)",
            #"Text("Share Card…")"#, #"Button("Copy Link") { copy(share.webLink) }"#, #"Text("AirDrop File…")"#, #"Menu("Add Contact")"#,
            #"Button("Open .yapper File…", action: openFile)"#, "Who Can Find You",
            "Your card has your name and your public keys. Never your photo, your voice or your contacts. Whoever gets it can pass it on.",
        ] { XCTAssertTrue(page.contains(words), words) }
        for words in ["For Yap (yap://)", "For Any Messenger", "Has a Different ID", "Public (10 min)", "YapperHubCard"] { XCTAssertFalse(page.contains(words), words) }
        XCTAssertTrue(page.contains("guard !yapper.isLocked else { return }\n        NSPasteboard.general.clearContents()"), "the lock is asked before anything is copied")
        let sheets = try source("YapperID/YapperSheets.swift")
        for words in [#"step("1 Passphrase")"#, #"step("2 Save the kit")"#, "passphrase = YapperRecovery.suggestedPassphrase()", #"Text("Suggested: \(suggested.name)")"#,
                      "This replaces the ID on this Mac. Your contacts stay."] { XCTAssertTrue(sheets.contains(words), words) }
        let hub = try source("People/PeopleHubView.swift")
        XCTAssertFalse(hub.contains("YapperHubCard"), "one card says who the user is")
        for words in [#"MeAvatar(yapper: yapper, size: 44, glyph: "person.fill")"#, "Set Up Your Yapper ID", #"Text("Link?")"#, #"Text("Yapper Contact")"#,
                      #"Text("Is this \(contact.name) from your contacts?")"#, #"Button("Not Them")"#, #"Menu("Link to a Contact…")"#, "Linked to \\($0.name)"] {
            XCTAssertTrue(hub.contains(words), words)
        }
        let setup = try source("People/MeAvatar.swift")
        for words in [
            "Your Card", "Who Can Find You", "You’re Set", "I already have one", "Everyone", "Contacts Only", "Nobody for Now", "Add Your First Contact", "Make a Recovery Kit…",
            "Yap has no server. Messages go straight between your devices and nearby Yaps. Everyone is on by default so people nearby can find you right away, with no extra battery use.",
            #""Found your Yapper ID on \($0). Your contacts and teams come with it.""#, "@State private var name = CollabNames.defaultDisplayName",
        ] { XCTAssertTrue(setup.contains(words), words) }
        XCTAssertTrue(setup.contains("if chosenReach.givesConsent { store.mesh.choose(chosenReach) } else { store.mesh.answerNearby() }"))
        let list = try source("Mesh/ChatListView.swift")
        for words in [#"Section("Who Can Find You")"#, #"Text("\(names.count) nearby").fixedSize()"#, ".help(names.joined(separator: \", \"))", "Chat with people near you",
                      #"Button("Start Chatting") { desk.startChatting() }"#, #"Button("Make My Yapper ID") { desk.onSetUpIdentity() }"#,
                      "You’re hidden. Messages wait until you’re visible."] { XCTAssertTrue(list.contains(words), words) }
        XCTAssertFalse(list.contains(".lineLimit(1)\n                    Spacer(minLength: 0)\n                    Button(\"Turn Off\")"), "no name is cut short beside a button")
    }

    // MARK: - Pictures

    /// The pages in both appearances. Into `YAP_UX_PNGS` when it is set.
    func testTheIdentityPagesRender() async throws {
        let directory = ProcessInfo.processInfo.environment["YAP_UX_PNGS"].map { URL(fileURLWithPath: $0) } ?? folder()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rig = try rig(name: "Raj Sharma", contacts: ["Maya Rao", "Dev Patel", "Sana", "Noor Aziz"], near: 3)
        await eventually("chats with people") { rig.mesh.hasIdentity }
        _ = await rig.model.edit(name: "Raj Sharma", tagline: "Building Yap", color: 0, monogram: "RS")
        rig.mesh.choose(.contactsOnly)
        rig.chats.setShown(true)
        await eventually("three near") { rig.mesh.status.linked.count == 3 }
        try await rig.mesh.engine.send("Are we still on for Saturday?", to: rig.contacts[1].card)
        try await rig.mesh.engine.send("See you there", to: rig.contacts[2].card)
        await eventually("listed") { rig.mesh.conversations.count == 2 }

        let book = rig.model.snapshot.book
        func contact(_ name: String) throws -> YapperContact { try XCTUnwrap(book.contacts.first { $0.name == name }) }
        func person(_ name: String, samples: Int, linked: String? = nil) -> QuickSortDesk.Person {
            QuickSortDesk.Person(
                entry: .init(id: "id-\(name)", name: name, centroid: axis(1), sampleCount: samples, linkedYapperID: linked), strength: YapVoiceStrength(samples: samples),
                conversations: [.init(id: "c-\(name)", title: "Trip planning", at: Date().addingTimeInterval(-86_400), isAmbient: false, speakerId: "S1", talkShare: 0.4, turnCount: 12)],
                record: YapRecognitionRecord(answers: [true, true, true]), habits: PersonHabits())
        }
        var contents = QuickSortDesk.Contents()
        contents.you = QuickSortDesk.Person(
            entry: .init(id: "id-you", name: "Raj", centroid: axis(9), sampleCount: 9, isSelf: true), strength: .strong, conversations: [],
            record: YapRecognitionRecord(answers: []), habits: PersonHabits())
        contents.people = [
            person("Maya Rao", samples: 9, linked: try contact("Maya Rao").id), person("Sana", samples: 5, linked: try contact("Sana").id),
            person("Dev", samples: 4), person("Priya", samples: 2),
        ]

        var state = DaemonState()
        (state.accessibility, state.microphone, state.modelReady) = (true, "granted", true)
        let store = AppStore(config: Config(), state: state)
        store.showOnboarding = false
        store.yapper = rig.yapper
        store.mesh = rig.mesh
        store.chats = rig.chats
        store.peopleVoices = PeopleVoicesModel.preview(contents)
        let looks = [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)]

        // Chats: the antenna menu, and who is near, at a width where the names fit and one where they do not.
        store.selectedTab = .chats
        for width in [900, 620] {
            for (name, look) in looks {
                try await save(MainWindowView(store: store), CGSize(width: width, height: 640), look, directory.appendingPathComponent("mac-chats-sidebar-\(width)-\(name).png"))
            }
        }
        for (name, look) in looks {
            try await save(
                ChatListView(model: rig.chats, desk: rig.mesh).frame(width: 300).background(Color(nsColor: .windowBackgroundColor)), CGSize(width: 300, height: 420), look,
                directory.appendingPathComponent("mac-chats-sidebar-pane-\(name).png"))
            try await save(
                ChatListView(model: rig.chats, desk: rig.mesh).frame(width: 220).background(Color(nsColor: .windowBackgroundColor)), CGSize(width: 220, height: 420), look,
                directory.appendingPathComponent("mac-chats-sidebar-narrow-\(name).png"))
        }

        // People & Voices: one You card, linked faces, and somebody who may be a contact.
        store.selectedTab = .people
        for (name, look) in looks {
            try await save(MainWindowView(store: store), CGSize(width: 900, height: 720), look, directory.appendingPathComponent("mac-people-\(name).png"))
        }
        // My Yapper ID: the card, with its code beside it.
        for (name, look) in looks {
            try await save(
                page(store, rig, people: contents.people), CGSize(width: 760, height: 900), look, directory.appendingPathComponent("mac-yapper-id-\(name).png"))
        }
        // A contact with a namesake among the voices: nobody is chosen until the user says so.
        let dev = try contact("Dev Patel")
        for (name, look) in looks {
            try await save(
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        YapperContactPage(store: store, yapper: rig.model, contact: dev, people: contents.people) {}
                    }
                    .padding(18)
                }
                .background(Color(nsColor: .windowBackgroundColor)),
                CGSize(width: 620, height: 520), look, directory.appendingPathComponent("mac-contact-suggested-\(name).png"))
        }
        // An iPhone that is somebody else: the card that says what to do, and the question it leads to.
        let other = try Person("Ada Lovelace", 3)
        store.phoneSync.snapshot.isRunning = true
        store.phoneSync.snapshot.devices = [
            PhoneSyncDevice(deviceId: "phone", deviceName: "Raj’s iPhone", tokenHash: "", pairedAt: 0, lastSyncedAt: 1, e2eeVersion: 2, publicKey: Data([1])),
        ]
        rig.yapper.host.onPhone(YapperPhone(deviceID: "phone", name: "Raj’s iPhone", card: other.card))
        await eventually("heard") { rig.yapper.other(among: store.phoneSync.snapshot.devices) != nil }
        for (name, look) in looks {
            try await save(
                page(store, rig, people: contents.people), CGSize(width: 760, height: 900), look, directory.appendingPathComponent("mac-two-yapper-ids-\(name).png"))
            for (kind, question) in [
                ("adopt", YapperHandoffQuestion(kind: .adopt(other.card), deviceName: "Raj’s iPhone", matchCode: "4821")),
                ("give", YapperHandoffQuestion(kind: .give(rig.me), deviceName: "Raj’s iPhone", matchCode: "4821")),
            ] {
                try await save(
                    YapperApprovalSheet(desk: rig.yapper, yapper: rig.model, question: question).background(Color(nsColor: .windowBackgroundColor)),
                    CGSize(width: 440, height: 400), look, directory.appendingPathComponent("mac-approval-\(kind)-\(name).png"))
            }
        }
        // The setup, and the page of somebody who has none yet.
        let nobody = try self.rig(name: nil)
        let fresh = AppStore(config: Config(), state: state)
        fresh.yapper = nobody.yapper
        fresh.mesh = nobody.mesh
        for (name, look) in looks {
            try await save(
                YapperSetupSheet(store: fresh, desk: nobody.yapper, yapper: nobody.model, phoneSync: fresh.phoneSync).background(Color(nsColor: .windowBackgroundColor)),
                CGSize(width: 440, height: 420), look, directory.appendingPathComponent("mac-setup-1-\(name).png"))
            try await save(
                page(fresh, nobody, people: []), CGSize(width: 760, height: 320), look, directory.appendingPathComponent("mac-yapper-id-empty-\(name).png"))
            // The walkthrough's step, as somebody new sees it: a name that is there already, and one click.
            try await save(
                OnboardingYapperStage(store: fresh) {}.background(Color(nsColor: .windowBackgroundColor)), CGSize(width: 288, height: 300), look,
                directory.appendingPathComponent("mac-walkthrough-yapper-step-\(name).png"))
        }
        // The setup, opened when it was locked already: a way out, and nothing else.
        nobody.gate.setScreenLocked(true)
        XCTAssertTrue(nobody.model.isLocked)
        for (name, look) in looks {
            try await save(
                YapperSetupSheet(store: fresh, desk: nobody.yapper, yapper: nobody.model, phoneSync: fresh.phoneSync)
                    .frame(maxHeight: .infinity).background(Color(nsColor: .windowBackgroundColor)),
                CGSize(width: 440, height: 120), look, directory.appendingPathComponent("mac-setup-locked-\(name).png"))
        }
    }

    private func page(_ store: AppStore, _ rig: Rig, people: [QuickSortDesk.Person]) -> some View {
        YapperPage(store: store, desk: rig.yapper, yapper: rig.model, phoneSync: store.phoneSync, people: people) {}
            .background(Color(nsColor: .windowBackgroundColor))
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
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 5_000, url.lastPathComponent)
    }
}
