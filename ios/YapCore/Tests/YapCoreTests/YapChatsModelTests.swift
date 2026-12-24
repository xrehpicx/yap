import XCTest
@testable import YapCore
@testable import YapMesh

/// What the screens show, on the iPhone and on the Mac: the same models.
@MainActor
final class YapChatsModelTests: XCTestCase {
    private final class Center: YapMeshNoticePosting {
        var shown: [String] = [], withdrewAll = 0
        func post(id: String, chat: String, title: String, body: String) { shown.append(body) }
        func withdraw(chat: String?) { if chat == nil { withdrewAll += 1; shown = [] } }
    }

    private struct Two {
        let ada, ben: YapMeshBench.Person
        let a, b: YapMeshBench.Yap
        let chats: YapMeshChats, center: Center
    }

    /// Ada's iPhone with its screens, and Ben's.
    private func two() async throws -> Two {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Yap(self, ada, [ben], YapMeshLoopbackTransport(room: room))
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room), kind: .mac)
        let chats = YapMeshChats(engine: a.engine), center = Center(), saved = a.isSavedLocked
        chats.notices = YapMeshNotices(poster: center, isLocked: { saved.isOn })
        chats.setLocked(false)
        b.engine.unlock()
        await eventually("linked") { !chats.status.linked.isEmpty }
        return Two(ada: ada, ben: ben, a: a, b: b, chats: chats, center: center)
    }

    func testAMessageComesIsCountedAndIsReadWhenTheChatIsOpened() async throws {
        let two = try await two()
        try await two.b.engine.send("Are you coming?", to: two.ada.card)
        await eventually("listed") { two.chats.conversations.first?.unreadCount == 1 }
        XCTAssertEqual(two.chats.unreadChats, 1)
        await eventually("told") { two.center.shown == ["Are you coming?"] }
        let thread = YapMeshThread(contact: two.ben.card, chats: two.chats)
        thread.setSeen(true)
        await eventually("shown") { thread.messages.count == 1 }
        XCTAssertEqual(thread.firstNew, thread.messages[0].id)
        await eventually("read") { two.chats.unreadChats == 0 && two.chats.conversations.first?.unreadCount == 0 }
        try await eventually("and Ben knows") {
            if case .read = try await two.b.messages(two.ada).last?.state { return true } else { return false }
        }
        // A second one while it is open is read at once, and nobody is told of it.
        try await two.b.engine.send("Hello?", to: two.ada.card)
        await eventually("shown too") { thread.messages.count == 2 }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(two.center.shown.count, 1)
        XCTAssertEqual(two.chats.unreadChats, 0)
    }

    func testPrivacyLockEmptiesEverythingInTheSameTurn() async throws {
        let two = try await two()
        try await two.b.engine.send("a secret", to: two.ada.card)
        let thread = YapMeshThread(contact: two.ben.card, chats: two.chats)
        thread.reload()
        await eventually("shown") { thread.messages.count == 1 && two.chats.unreadChats == 1 }
        thread.draft = "half a sentence"
        thread.answering = thread.messages[0]
        two.a.isSavedLocked.isOn = true
        two.chats.setLocked(true)
        // Without giving anything else a turn.
        XCTAssertTrue(two.chats.isLocked)
        XCTAssertEqual(two.chats.conversations, [])
        XCTAssertEqual(two.chats.unreadChats, 0)
        XCTAssertEqual(two.chats.status, YapMeshStatus())
        XCTAssertEqual(thread.messages, [])
        XCTAssertEqual(thread.draft, "")
        XCTAssertEqual(thread.devices, [])
        XCTAssertNil(thread.answering)
        XCTAssertNil(thread.firstNew)
        XCTAssertEqual(two.center.shown, [])
        XCTAssertGreaterThan(two.center.withdrewAll, 0)
        XCTAssertEqual(two.a.engine.holdings, .init(isOpen: false, hasTimer: false, isRunning: false, links: 0, strangers: 0))
        // What was asked for before it is not shown after it, and nothing can be done.
        thread.draft = "x"
        thread.send()
        thread.reload()
        two.chats.reload()
        try await two.b.engine.send("while locked", to: two.ada.card)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(two.chats.conversations, [])
        XCTAssertEqual(thread.messages, [])
        XCTAssertEqual(two.center.shown, [])
        two.a.isSavedLocked.isOn = false
        two.chats.setLocked(false)
        await eventually("back as it was, and what waited") { two.chats.conversations.first?.unreadCount == 2 }
    }

    /// The lock comes on while an answer is on its way to the screen.
    func testAnAnswerThatComesAfterTheLockIsDropped() async throws {
        let two = try await two()
        try await two.a.engine.send("mine", to: two.ben.card)
        for _ in 0..<20 {
            let thread = YapMeshThread(contact: two.ben.card, chats: two.chats)
            thread.reload()
            two.chats.reload()
            if Bool.random() { await Task.yield() }
            two.chats.setLocked(true)
            try? await Task.sleep(nanoseconds: 5_000_000)
            XCTAssertEqual(thread.messages, [])
            XCTAssertEqual(two.chats.conversations, [])
            two.chats.setLocked(false)
        }
    }

    func testADraftSurvivesTheLockAndComesBack() async throws {
        let two = try await two()
        let thread = YapMeshThread(contact: two.ben.card, chats: two.chats)
        thread.setSeen(true)
        await eventually("loaded") { thread.hasLoaded }
        thread.draft = "let's do the"
        try? await Task.sleep(nanoseconds: 500_000_000)
        two.chats.setLocked(true)
        XCTAssertEqual(thread.draft, "")
        two.chats.setLocked(false)
        thread.reload()
        await eventually("it is there again") { thread.draft == "let's do the" }
        thread.send()
        XCTAssertEqual(thread.draft, "", "gone from the field at once")
        try await eventually("sent, and the draft is gone") {
            let draft = try await two.a.engine.draft(for: two.ben.card)
            return thread.messages.map(\.words) == ["let's do the"] && draft.isEmpty
        }
    }

    func testEditingPutsTheDraftBack() async throws {
        let two = try await two()
        let thread = YapMeshThread(contact: two.ben.card, chats: two.chats)
        thread.setSeen(true)
        thread.draft = "On my wya"
        thread.send()
        await eventually("sent") { thread.messages.count == 1 }
        thread.draft = ""
        thread.editLast()
        XCTAssertEqual(thread.draft, "On my wya")
        thread.draft = "On my way"
        thread.send()
        XCTAssertEqual(thread.draft, "")
        await eventually("changed") { thread.messages.first?.words == "On my way" && thread.messages.first?.editedAt != nil }
        thread.draft = "next"
        thread.edit(thread.messages[0])
        thread.stopEditing()
        XCTAssertEqual(thread.draft, "next")
    }

    /// A photo, a file or Chat Info lies over the chat: nothing in it is read then, and a screenshot of it is told.
    func testAScreenshotIsToldFromWhateverShowsTheChatAndOnce() async throws {
        let two = try await two(), address = YapMeshAddress.person(two.ben.card)
        func told() async throws -> Int { try await two.a.engine.messages(in: address).filter { $0.body == .event(.screenshotTaken) }.count }
        func quiet(_ why: String, _ count: Int) async throws {
            try? await Task.sleep(nanoseconds: 200_000_000)
            let now = try await told()
            XCTAssertEqual(now, count, why)
        }
        try await two.b.engine.send("look", to: two.ada.card)
        let thread = YapMeshThread(contact: two.ben.card, chats: two.chats)
        thread.reload()
        await eventually("shown") { thread.messages.count == 1 }
        XCTAssertFalse(thread.isSeen)
        // The chat, a sheet and the photo in it all hear of the one screenshot.
        for _ in 0..<3 { thread.screenshotTaken(whileShowingProtectedView: true) }
        try await eventually("told") { try await told() == 1 }
        try await quiet("once", 1)
        XCTAssertFalse(thread.isSeen)
        XCTAssertEqual(two.chats.unreadChats, 1, "and nothing was read by it")
        try await eventually("Ben knows") { try await two.b.messages(two.ada).contains { $0.body == .event(.screenshotTaken) } }
        thread.screenshotTaken(whileShowingProtectedView: true)
        try await eventually("the next one too") { try await told() == 2 }
        // In another tab, or under another page.
        thread.setSeen(true)
        thread.screenshotTaken(whileShowingProtectedView: false)
        try await quiet("nothing of it was on the screen", 2)
        two.chats.setLocked(true)
        thread.screenshotTaken(whileShowingProtectedView: true)
        two.chats.setLocked(false)
        try await quiet("locked", 2)
        try await two.a.engine.allowScreenshots(true, in: address)
        try await two.b.engine.allowScreenshots(true, in: .person(two.ada.card))
        thread.reload()
        await eventually("allowed by both") { thread.allowsScreenshots }
        thread.screenshotTaken(whileShowingProtectedView: true)
        try await quiet("allowed", 2)
    }

    func testWhatIsOnlyLentCanBeWaitedFor() throws {
        func message(_ standing: YapMeshMedia.Standing, isMine: Bool = false, maySave: Bool = false) -> YapMeshMessage {
            var attachment = YapMeshAttachment(
                id: Data(count: 16), kind: .file, mime: "application/pdf", bytes: 9, digest: Data(count: 32), key: Data(count: 32), thumbnail: Data(),
                transcript: nil, attribution: .init(owner: Data(count: 32), source: .library, time: YapMeshBench.start, device: .iPhone), expires: nil)
            attachment.maySave = maySave
            var one = self.message(1, 0, isMine: isMine)
            one.body = .media(.init(attachment: attachment, caption: "", standing: standing, transcript: nil, isPlayed: true))
            return one
        }
        for maySave in [false, true] {
            for standing in [YapMeshMedia.Standing.asks, .waiting, .paused(0.5)] {
                XCTAssertTrue(message(standing, maySave: maySave).canWaitForSender(isNear: false), "\(standing) \(maySave)")
                XCTAssertFalse(message(standing, maySave: maySave).canWaitForSender(isNear: true), "the ring gets it")
            }
            XCTAssertFalse(message(.here, maySave: maySave).canWaitForSender(isNear: false))
            XCTAssertFalse(message(.asks, isMine: true, maySave: maySave).canWaitForSender(isNear: false))
        }
        XCTAssertFalse(self.message(1, 0).canWaitForSender(isNear: false))
    }

    func testTypingIsSeenAndGoesByItself() async throws {
        let two = try await two()
        two.b.engine.tell(.typing, to: two.ada.card)
        let id = two.ben.card.yapperID
        await eventually("seen") { two.chats.status.live[id] == .typing }
        let words = YapMeshWords.standing(
            of: id, name: "Ben", status: two.chats.status, isNearbyOn: true, isGhost: false, waitsOnOwnDevice: false, lastLink: nil)
        XCTAssertEqual(words.text, "typing…")
        await eventually("gone after six seconds", within: 9) { two.chats.status.live[id] == nil }
        XCTAssertTrue(two.a.engine.holdings.isOpen)
    }

    // MARK: - The tab

    func testTheTabIsShownOnceThereIsAYapperIDAndStaysUnderTheLock() throws {
        let name = "yap-chats-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let tab = YapMeshTab(defaults: defaults)
        XCTAssertFalse(tab.isShown)
        XCTAssertTrue(tab.isUnknown)
        tab.learn(hasIdentity: nil)
        XCTAssertTrue(tab.isUnknown, "nobody can tell under the lock")
        tab.learn(hasIdentity: false)
        XCTAssertFalse(tab.isShown)
        XCTAssertFalse(tab.isUnknown)
        tab.learn(hasIdentity: true)
        XCTAssertTrue(tab.isShown)
        tab.learn(hasIdentity: nil)
        XCTAssertTrue(YapMeshTab(defaults: defaults).isShown, "and it is saved")
        tab.learn(hasIdentity: false)
        XCTAssertFalse(tab.isShown)
    }

    // MARK: - Rows and words

    private func message(_ id: UInt8, _ seconds: TimeInterval, isMine: Bool = false, _ text: String = "x") -> YapMeshMessage {
        YapMeshMessage(
            id: Data([id]), conversation: Data(), author: "", authorDevice: Data(), isMine: isMine,
            time: YapMeshClock.hlc(YapMeshBench.start + seconds), body: .text(text))
    }

    func testDaysClustersAndWhereTheNewOnesBegin() {
        let messages = [
            message(1, -86_400), message(2, 0), message(3, 60), message(4, 400), message(5, 430, isMine: true), message(6, 440), message(7, 450)
        ]
        let rows = YapMeshRow.rows(messages, firstNew: Data([7]), now: YapMeshBench.start + 500)
        let shape = rows.map { row -> String in
            switch row.content {
            case .day(let day): return day
            case .new: return "new"
            case .event: return "event"
            case .message(let message, let isFirst, let isLast): return "\(message.id[0])\(isFirst ? "(" : "")\(isLast ? ")" : "")"
            }
        }
        XCTAssertEqual(shape, ["Yesterday", "1()", "Today", "2(", "3)", "4()", "5()", "6()", "new", "7()"])
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
    }

    /// The clock, the tick and the two ticks are drawn from one table of points, on the iPhone and on the Mac. All of
    /// it stays in a box of 16 by 10, also the round ends of the lines, so the time beside it never moves.
    func testTheTicksAreDrawnFromOneTableAndStayInTheirBox() {
        let states: [YapMeshDeliveryState] = [.waiting(on: .here), .waiting(on: .ownDevice), .delivered(over: .lan, at: Date()), .read(at: Date())]
        XCTAssertEqual(YapMeshTicks.width, 16)
        XCTAssertEqual(YapMeshTicks.height, 10)
        XCTAssertEqual(YapMeshTicks.stroke, 1.3)
        let half = YapMeshTicks.stroke / 2
        for state in states {
            var points = YapMeshTicks.lines(state).flatMap { $0 }
            if let face = YapMeshTicks.circle(state) {
                points += [(-1.0, 0.0), (1, 0), (0, -1), (0, 1)].map { .init(face.center.x + $0.0 * face.radius, face.center.y + $0.1 * face.radius) }
            }
            XCTAssertFalse(points.isEmpty, "\(state)")
            for point in points {
                XCTAssertGreaterThanOrEqual(point.x - half, 0, "\(state)")
                XCTAssertLessThanOrEqual(point.x + half, YapMeshTicks.width, "\(state)")
                XCTAssertGreaterThanOrEqual(point.y - half, 0, "\(state)")
                XCTAssertLessThanOrEqual(point.y + half, YapMeshTicks.height, "\(state)")
            }
        }
        // As they were drawn up.
        XCTAssertEqual(YapMeshTicks.lines(.delivered(over: .lan, at: Date())), [[.init(5.4, 5.6), .init(8.5, 8.7), .init(14.8, 1.3)]])
        XCTAssertEqual(YapMeshTicks.lines(.read(at: Date())), [
            [.init(0.8, 5.6), .init(3.9, 8.7), .init(10.2, 1.3)], [.init(7.4, 7.6), .init(8.5, 8.7), .init(14.8, 1.3)],
        ])
        XCTAssertEqual(YapMeshTicks.lines(.waiting(on: .here)), [[.init(10.8, 2.6), .init(10.8, 5), .init(12.6, 5.9)]])
        XCTAssertEqual(YapMeshTicks.circle(.waiting(on: .here))?.center, .init(10.8, 5))
        XCTAssertEqual(YapMeshTicks.circle(.waiting(on: .here))?.radius, 4.2)
        // Read is delivered with another one before it: the second tick ends where the single one does.
        XCTAssertEqual(YapMeshTicks.lines(.read(at: Date()))[1].suffix(2), YapMeshTicks.lines(.delivered(over: .lan, at: Date()))[0].suffix(2))
        XCTAssertNil(YapMeshTicks.circle(.read(at: Date())))
        // What was not sent has a sign of its own, and not a tick.
        XCTAssertEqual(YapMeshTicks.lines(.notSent(.refused)), [])
        XCTAssertNil(YapMeshTicks.circle(.notSent(.refused)))
        // Both draw from it, and neither puts two checkmarks beside each other any more.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for file in ["ios/Yap/Views/YapChatDesign.swift", "native/Sources/yap-helper/Mesh/ChatBubbleViews.swift"] {
            let source = (try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)) ?? ""
            XCTAssertTrue(source.contains("YapMeshTicks.lines(state)"), file)
            XCTAssertTrue(source.contains("YapMeshTicks.circle(state)"), file)
            XCTAssertFalse(source.contains("Image(systemName: \"checkmark\")"), file)
        }
    }

    /// The page is made when what is in it changes, and not each time it is drawn.
    func testTheLinesOfAChatAreMadeOnceForWhatIsInIt() async throws {
        let two = try await two()
        try await two.b.engine.send("one", to: two.ada.card)
        await eventually("it is here") { two.chats.unreadChats == 1 }
        let thread = YapMeshThread(contact: two.ben.card, chats: two.chats)
        XCTAssertEqual(thread.rows, [])
        XCTAssertNil(thread.arrived)
        thread.setSeen(true)
        await eventually("shown") { thread.messages.count == 1 }
        XCTAssertTrue(thread.rows.contains { $0.content == .new })
        XCTAssertEqual(thread.rows, YapMeshRow.rows(thread.messages, firstNew: thread.firstNew))
        XCTAssertNil(thread.arrived, "it was there when the chat was opened")
        let made = thread.rowsRevision
        // A key in the field, an answer that is begun, the same messages read again: the page is as it was.
        thread.draft = "half a sen"
        thread.answering = thread.messages[0]
        thread.reload()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(thread.rowsRevision, made)
        try await two.b.engine.send("two", to: two.ada.card)
        await eventually("another") { thread.messages.count == 2 }
        XCTAssertGreaterThan(thread.rowsRevision, made)
        XCTAssertEqual(thread.rows.count, 4, "the day, where the new ones begin, and the two")
        XCTAssertEqual(thread.arrived?.id, thread.messages.last?.id, "it came while the chat was open")
        // Leaving takes the line off where the new ones began.
        let withNew = thread.rowsRevision
        XCTAssertTrue(thread.rows.contains { $0.content == .new })
        thread.setSeen(false)
        XCTAssertFalse(thread.rows.contains { $0.content == .new })
        XCTAssertGreaterThan(thread.rowsRevision, withNew)
        two.chats.setLocked(true)
        XCTAssertEqual(thread.rows, [])
        XCTAssertNil(thread.arrived)
    }

    /// The field keeps its words to itself for a moment: the chat is told that somebody types, and keeps what it has.
    func testTypingIsToldWhileTheFieldKeepsItsWords() async throws {
        let two = try await two()
        let thread = YapMeshThread(contact: two.ben.card, chats: two.chats)
        thread.setSeen(true)
        await eventually("loaded") { thread.hasLoaded }
        thread.typed()
        let id = two.ada.card.yapperID, theirs = YapMeshChats(engine: two.b.engine)
        theirs.setLocked(false)
        await eventually("seen at the other end") { theirs.status.live[id] == .typing }
        XCTAssertEqual(thread.draft, "", "nothing was put into it")
        // What the field hands over is kept at once when it asks for that.
        thread.draft = "let's do the"
        thread.keepDraftNow()
        try await eventually("kept without waiting") { try await two.a.engine.draft(for: two.ben.card) == "let's do the" }
        thread.keepDraftNow()
        two.chats.setLocked(true)
        thread.typed()
        thread.keepDraftNow()
        XCTAssertEqual(thread.draft, "")
    }

    func testAMessageIsReadAloudInOneGo() {
        var one = message(1, 0, "Are you coming tonight?")
        one.reactions = [.init(author: "", isMine: true, emoji: "❤️")]
        let time = YapMeshWords.time(one.date)
        XCTAssertEqual(YapMeshWords.spoken(one, name: "Maya"), "Maya, \(time). Are you coming tonight? One reaction: ❤️ from you.")
        var mine = message(2, 0, isMine: true, "On my way")
        mine.state = .waiting(on: .here)
        mine.quote = .init(id: Data(), isMine: false, body: one.body)
        XCTAssertEqual(YapMeshWords.spoken(mine, name: "Maya"), "You, \(time). Answers Maya: Are you coming tonight? On my way. Waiting.")
    }

    func testTheLineUnderTheNameIsTheFirstThatIsSo() {
        func words(_ change: (inout YapMeshStatus) -> Void = { _ in }, near: Bool = true, ghost: Bool = false, onMac: Bool = false, last: Date? = nil) -> String {
            var status = YapMeshStatus()
            change(&status)
            return YapMeshWords.standing(
                of: "m", name: "Maya", status: status, isNearbyOn: near, isGhost: ghost, waitsOnOwnDevice: onMac, lastLink: last,
                now: YapMeshBench.start + 7_200).text
        }
        XCTAssertEqual(words({ $0.linked = ["m"] }), "nearby")
        XCTAssertEqual(words({ $0.linked = ["m"]; $0.live = ["m": .recording] }), "recording…")
        XCTAssertEqual(words({ $0.wrongIdentity = ["m"]; $0.linked = ["m"] }), "Not the Maya you added")
        XCTAssertEqual(words(ghost: true, onMac: true), "Ghost is on")
        XCTAssertEqual(words(onMac: true), "On your other device")
        XCTAssertEqual(words(near: false), "Nearby is off")
        XCTAssertEqual(words(last: YapMeshBench.start + 3_600), "Last here Today")
        XCTAssertEqual(words(), "Not here yet")
    }

    func testStubsAndNearbyNames() {
        XCTAssertEqual(YapMeshWords.stub(.takenBack, .photo, isMine: false, name: "Maya"), "Maya took this back.")
        XCTAssertEqual(YapMeshWords.stub(.takenBack, .photo, isMine: true, name: "Maya"), "You took this back.")
        XCTAssertEqual(YapMeshWords.stub(.expired, .photo, isMine: false, name: "Maya"), "This photo expired.")
        XCTAssertEqual(YapMeshWords.nearby(["Maya", "Arjun"]), "Maya and Arjun are nearby")
        XCTAssertEqual(YapMeshWords.nearby(["Maya", "Arjun", "Sana", "Dev"]), "Maya, Arjun and 2 more are nearby")
        XCTAssertEqual(YapMeshWords.clock(130), "2:10")
        XCTAssertEqual(YapMeshWords.clock(.nan), "0:00")
    }
}
