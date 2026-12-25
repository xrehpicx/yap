import XCTest
@testable import YapCore
@testable import YapMesh
@testable import YapSpaces

/// Meetings with contacts: who can be asked, that nobody is in one without a yes of their own, and what the Meetings
/// tab may and may not do around it. The last is read from the sources: the app is in no test target.
final class YapMeetingsTogetherTests: XCTestCase {
    private func book(_ people: [YapMeshBench.Person]) throws -> YapperBook {
        var book = YapperBook()
        for person in people { _ = try book.take(YapperShare(card: person.card), trust: .scannedInPerson, you: nil) }
        return book
    }

    private func circle(
        _ book: YapperBook, _ linked: Set<String>, _ invitations: [YapTableInvitation] = [], isLocked: Bool = false, hasIdentity: Bool = true,
        isGhost: Bool = false, isLooking: Bool = true
    ) -> YapTableCircle {
        YapTableCircle(
            book: book, linked: linked, invitations: invitations, isLocked: isLocked, hasIdentity: hasIdentity, isGhost: isGhost, isLooking: isLooking)
    }

    // MARK: Whom

    func testOnlyContactsWhoAreHereCanBeAsked() throws {
        let ben = try YapMeshBench.Person("Ben"), cat = try YapMeshBench.Person("Cat"), eve = try YapMeshBench.Person("Eve")
        let book = try book([cat, ben]), here = circle(book, [ben.card.yapperID, eve.card.yapperID])
        XCTAssertNil(here.obstacle)
        XCTAssertEqual(here.near.map(\.name), ["Ben"], "Eve is near and no contact")
        XCTAssertEqual(here.away.map(\.name), ["Cat"])
        XCTAssertEqual(here.cards([cat.card.yapperID, eve.card.yapperID, ben.card.yapperID]).map(\.name), ["Ben"])
        // Chosen while he was here, and gone when Start is tapped.
        XCTAssertTrue(circle(book, []).cards([ben.card.yapperID]).isEmpty)
    }

    func testATeamIsThoseOfItWhoAreHere() throws {
        let ben = try YapMeshBench.Person("Ben"), cat = try YapMeshBench.Person("Cat"), dan = try YapMeshBench.Person("Dan")
        var book = try book([ben, cat, dan])
        let team = try book.saveTeam(name: "Dinner Club", members: [ben.card.yapperID, cat.card.yapperID])
        _ = try book.saveTeam(name: "Away", members: [dan.card.yapperID])
        let both = circle(book, [ben.card.yapperID, cat.card.yapperID])
        XCTAssertEqual(both.teams.map(\.name), ["Dinner Club"])
        XCTAssertEqual(both.group([cat.card.yapperID, ben.card.yapperID]), "Dinner Club")
        XCTAssertEqual(both.group([ben.card.yapperID]), "")
        XCTAssertEqual(circle(book, [ben.card.yapperID]).members(of: team).map(\.name), ["Ben"])
    }

    /// Under the lock and in Ghost Mode there is nobody, asked or asking.
    func testTheLockAndGhostModeLeaveNobody() throws {
        let table = try YapTableBench("Ada", "Ben"), ada = table.seats[0].person, id = ada.card.yapperID
        try table[0].start(title: "Planning", group: "", inviting: [table.seats[1].person.card])
        let asking = table[1].invitations, book = try book([ada])
        XCTAssertEqual(circle(book, [id], asking).invitations.map(\.title), ["Planning"])
        let shut: [(YapTableCircle.Obstacle, YapTableCircle)] = [
            (.locked, circle(book, [id], asking, isLocked: true, hasIdentity: false, isGhost: true, isLooking: false)),
            (.ghost, circle(book, [id], asking, isGhost: true)), (.noIdentity, circle(book, [id], asking, hasIdentity: false)),
        ]
        for (why, circle) in shut {
            XCTAssertEqual(circle.obstacle, why)
            XCTAssertTrue(circle.near.isEmpty && circle.away.isEmpty && circle.teams.isEmpty && circle.invitations.isEmpty, "\(why)")
            XCTAssertTrue(circle.cards([id]).isEmpty, "\(why)")
        }
        let idle = circle(book, [id], asking, isLooking: false)
        XCTAssertEqual(idle.obstacle, .notLooking)
        XCTAssertTrue(idle.near.isEmpty && idle.invitations.isEmpty && idle.cards([id]).isEmpty)
        XCTAssertEqual(circle(YapperBook(), [id], asking).obstacle, .noContacts)
    }

    func testAStrangerWhoAsksIsNotShown() throws {
        let table = try YapTableBench("Eve", "Ben")
        try table[0].start(title: "Come in", group: "", inviting: [table.seats[1].person.card])
        XCTAssertEqual(table[1].invitations.count, 1)
        let known = try book([YapMeshBench.Person("Ada")])
        XCTAssertTrue(circle(known, [table.seats[0].id], table[1].invitations).invitations.isEmpty)
    }

    // MARK: A yes of their own

    /// To be asked starts nothing: no seat, no microphone and no word, until they join and their device was in the room.
    func testBeingAskedRecordsNobody() throws {
        let table = try YapTableBench("Ada", "Ben", "Cat")
        try table[0].start(title: "Planning", group: "", inviting: table.seats.dropFirst().map(\.person.card))
        table.say("Can you hear me?", by: 0)
        for index in 1...2 {
            XCTAssertEqual(table[index].phase, .idle)
            XCTAssertNil(table[index].add(.init(text: "said nearby", start: table.clock.now - 2, end: table.clock.now, voice: .mine)))
            XCTAssertTrue(table[index].turns.isEmpty)
        }
        XCTAssertEqual(table[0].present.map(\.name), ["Ada"])
        XCTAssertEqual(table.texts(0), ["Ada: Can you hear me?"])
        table[2].decline(try XCTUnwrap(table[2].invitations.first))
        try table[1].knock(XCTUnwrap(table[1].invitations.first))
        table[1].heard(YapTableChime.synthesize(token: try XCTUnwrap(table.seats[0].chimes.last), sampleRate: 16_000))
        XCTAssertEqual(Set(table[0].present.map(\.name)), ["Ada", "Ben"])
        XCTAssertFalse(table[2].isSeated)
    }

    func testTheLockTakesAskingAndSittingAway() throws {
        let table = try YapTableBench("Ada", "Ben")
        try table[0].start(title: "Planning", group: "", inviting: [table.seats[1].person.card])
        table.seats[1].isSavedLocked.isOn = true
        XCTAssertThrowsError(try table[1].knock(XCTUnwrap(table[1].invitations.first)))
        table[1].lock()
        XCTAssertTrue(table[1].invitations.isEmpty)
        table.seats[0].isSavedLocked.isOn = true
        table[0].tick()
        XCTAssertFalse(table[0].isSeated)
        XCTAssertTrue(table[0].seats.isEmpty)
        XCTAssertThrowsError(try table[0].start(title: "Again", group: "", inviting: []))
    }

    // MARK: What the tab does

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }

    private func body(_ start: String, in source: String, end: String = "\n    }\n") throws -> String {
        try XCTUnwrap(source.components(separatedBy: start).dropFirst().first?.components(separatedBy: end).first, start)
    }

    /// One tap, as ever: the recorder knows nothing of contacts, so nothing about them can come before it.
    func testRecordingAloneIsStillOneTap() throws {
        let deck = try text("ios/Yap/Views/YapMeetingsRecorderDeckView.swift")
        let start = try body("    private func start() {", in: deck)
        XCTAssertEqual(
            start.trimmingCharacters(in: .whitespacesAndNewlines),
            "titleFocused = false\n        YapHaptics.medium()\n        if model.startMeeting(titled: title) {\n            title = \"\"\n        }")
        XCTAssertTrue(deck.contains("YapRecorderRecordKey(deck: deck, action: start)"))
        for word in ["YapSpaces", "model.spaces", "model.chats", "circle", "isPresented:"] { XCTAssertFalse(deck.contains(word), word) }
        let tab = try text("ios/Yap/Views/MeetingsTabView.swift")
        let recorder = try XCTUnwrap(tab.range(of: "YapMeetingsRecorderDeckView(path: $path")), card = try XCTUnwrap(tab.range(of: "YapMeetingsTogetherCard("))
        XCTAssertLessThan(recorder.lowerBound, card.lowerBound, "with contacts is under it")
    }

    func testTheLockIsAskedAsItIsSavedBeforeAnythingOpens() throws {
        let tab = try text("ios/Yap/Views/MeetingsTabView.swift"), model = try text("ios/Yap/Services/YapSpacesModel.swift")
        XCTAssertTrue(try body("    private func choose() {", in: tab).contains("guard !model.yapperLock.isLocked else { return }\n        isChoosing = true"))
        XCTAssertTrue(tab.contains("if isLocked { (isChoosing, way, removing) = (false, nil, nil) }"))
        XCTAssertTrue(try body("    func circle() -> YapTableCircle {", in: model).contains("isLocked: isLocked || lock.isLocked"))
        let mac = try text("native/Sources/yap-helper/Meeting/MeetingWithContacts.swift")
        for circle in [try body("    func circle() -> YapTableCircle {", in: model), try body("    func circle() -> YapTableCircle {", in: mac)] {
            XCTAssertTrue(circle.contains("isGhost: !isOutOfGhostMode"), "as it is saved, and not as it was heard last")
        }
        for name in ["    func meet(title: String, with chosen: [String]) -> Bool {", "    func join(_ invitation: YapTableInvitation) {"] {
            let body = try body(name, in: model)
            for word in ["isOutOfGhostMode", "app.activeMeeting == nil", "circle()"] { XCTAssertTrue(body.contains(word), "\(name) \(word)") }
        }
        XCTAssertTrue(model.contains("!app.chats.isGhost && app.store.ghostModeIfKnown() == false"), "what cannot be read is a ghost")
        XCTAssertTrue(try body("    override func letGo() {", in: model).contains("app.meetingsNavigation.path.removeAll(where: \\.isTogether)"))
        let saved = try text("ios/Yap/Services/YapYapperID.swift")
        XCTAssertTrue(saved.contains("said } || store.loadPrivacyLockEnabled() || store.isPrivacyLockOnOrUnknown"))
        // Nothing goes round the two that ask.
        for file in ["ios/Yap/Views/YapMeetingsTogetherView.swift", "ios/Yap/Views/YapTableView.swift", "ios/Yap/Views/MeetingsTabView.swift"] {
            let source = try text(file)
            for word in ["table.start(", "table.join(", "session.start(", "session.knock(", "session.invite(", "setNearby("] {
                XCTAssertFalse(source.contains(word), "\(file): \(word)")
            }
        }
    }

    // MARK: One microphone

    func testOnlyAMeetingWithContactsThatGoesOnOrBeginsStopsARecording() {
        XCTAssertNil(YapSpaceWords.recordingObstacle(.idle))
        XCTAssertNil(YapSpaceWords.recordingObstacle(.unheard), "that one is given up instead")
        XCTAssertNotNil(YapSpaceWords.recordingObstacle(.knocking))
        XCTAssertNotNil(YapSpaceWords.recordingObstacle(.seated))
    }

    /// What a recording does to a knock that was not heard: nobody can let this person in after it, and they can knock again.
    func testAKnockThatWasGivenUpSeatsNobody() throws {
        let table = try YapTableBench("Ada", "Ben")
        try table[0].start(title: "Planning", group: "", inviting: [table.seats[1].person.card])
        try table[1].knock(XCTUnwrap(table[1].invitations.first))
        table[1].heard([])
        XCTAssertEqual(table[1].phase, .unheard)
        table[1].leave()
        table[0].letIn(try XCTUnwrap(table[0].guests.first))
        XCTAssertFalse(table[1].isSeated)
        XCTAssertEqual(table[1].phase, .idle)
        XCTAssertNoThrow(try table[1].knock(XCTUnwrap(table[1].invitations.first)))
    }

    /// Those who joined were told that only words are taken down.
    func testNobodysVoiceIsRecordedUnderAMeetingWithContacts() throws {
        let begin = try body("    private func beginMeetingRecording() -> Bool {", in: text("ios/Yap/Services/YapDictationBridge.swift"))
        let asked = try XCTUnwrap(begin.range(of: "if let obstacle = spaces.recordingObstacle {")), begun = try XCTUnwrap(begin.range(of: "let meeting = YapMeetingSession("))
        XCTAssertLessThan(asked.lowerBound, begun.lowerBound)
        let left = try XCTUnwrap(begin.range(of: "if spaces.table.session.phase == .unheard { spaces.table.session.leave() }"))
        XCTAssertTrue(asked.lowerBound < left.lowerBound && left.lowerBound < begun.lowerBound)
        XCTAssertTrue(try text("ios/Yap/Services/YapSpacesModel.swift").contains("self.app.ambientStatusMessage == YapSpaceWords.recordingObstacle(was)"))
        let mac = try body("    private func startMeetingRecording(\n", in: text("native/Sources/yap-helper/App.swift"))
        let refused = try XCTUnwrap(mac.range(of: "let obstacle = YapSpaceWords.recordingObstacle(session.phase) {")), started = try XCTUnwrap(mac.range(of: "try meetingController.start("))
        let gone = try XCTUnwrap(mac.range(of: "session.phase == .unheard { session.leave() }"))
        XCTAssertTrue(refused.lowerBound < gone.lowerBound && gone.lowerBound < started.lowerBound)
        XCTAssertTrue(try text("native/Sources/yap-helper/App.swift").contains("store.spaces.isRecordingAlone = { [weak self] in self?.meetingController.isRecording ?? false }"))
    }

    /// It is made after the lock was read at launch. Without this it said that Privacy Lock was on until the lock was
    /// switched on and off again.
    func testWithTheLockOffItIsOpenFromTheStart() throws {
        let made = try body("    init(app: YapAppModel) {", in: text("ios/Yap/Services/YapSpacesModel.swift"))
        let wired = try XCTUnwrap(made.range(of: "wire(chats, session)")), opened = try XCTUnwrap(made.range(of: "if !lock.isLocked { setLocked(false) }"))
        XCTAssertLessThan(wired.lowerBound, opened.lowerBound)
    }

    func testThePickerGoesWithTheLock() throws {
        let view = try text("ios/Yap/Views/YapMeetingsTogetherView.swift")
        let picker = try body("struct YapMeetingContactsPicker: View {", in: view, end: "\n}\n")
        XCTAssertTrue(picker.contains("guard !spaces.gate.isLocked else { return dismiss() }"))
        XCTAssertTrue(picker.contains(".onChange(of: isLocked, initial: true) { _, isLocked in\n            guard isLocked else { return }\n            (title, search, chosen) = (\"\", \"\", [])\n            dismiss()"))
        let lock = "private var isLocked: Bool { spaces.isLocked || spaces.gate.isLocked || model.settings.privacyLockEnabled }"
        for page in [picker, try body("struct YapMeetingsTogetherCard: View {", in: view, end: "\n}\n")] {
            XCTAssertTrue(page.contains(lock))
        }
        let table = try text("ios/Yap/Views/YapTableView.swift")
        XCTAssertEqual(table.components(separatedBy: lock).count - 1, 2)
        let tab = try text("ios/Yap/Views/MeetingsTabView.swift")
        XCTAssertTrue(tab.contains("model.settings.privacyLockEnabled || model.yapperLock.isLocked || model.spaces.isLocked || model.spaces.gate.isLocked"))
        XCTAssertTrue(tab.contains("let together: [YapTableRecord] = isLocked ? [] : self.together"), "no row, and not in the number either")
        let mac = try text("native/Sources/yap-helper/Meeting/MeetingWithContacts.swift")
        XCTAssertEqual(mac.components(separatedBy: "private var isLocked: Bool { desk.isLocked || desk.gate.isLocked }").count - 1, 2)
        XCTAssertEqual(mac.components(separatedBy: "desk.isLocked").count - 1, 2, "asked nowhere without the saved one")
        XCTAssertEqual(table.components(separatedBy: "if isLocked { YapMeetingsLockedView() }").count - 1, 2, "the one that goes on, and one that is over")
        let locked = try body("struct YapMeetingsLockedView: View {", in: view, end: "\n}\n")
        XCTAssertFalse(locked.contains("\\("), "no name, and no number")
    }

    /// One way in, on both apps.
    func testChatsHasNoTableAnyMore() throws {
        for file in ["Views/YapChatListView", "Views/YapChatsTabView", "Services/YapChatsModel", "Views/YapSpacesView"] {
            let source = try text("ios/Yap/\(file).swift")
            for word in ["case table", ".append(.table)", "YapTableView(", "\"Table\"", "\"Tables\"", "chats_table"] { XCTAssertFalse(source.contains(word), "\(file): \(word)") }
        }
        XCTAssertTrue(try text("ios/Yap/Views/YapChatListView.swift").contains("YapSpacesCard(spaces: model.spaces)"))
        for file in ["Mesh/ChatListView", "Spaces/SpacesViews", "SettingsCore/MacSettingsCatalog"] {
            let source = try text("native/Sources/yap-helper/\(file).swift")
            for word in ["TableSheet", "\"Table\"", "spaces-table"] { XCTAssertFalse(source.contains(word), "\(file): \(word)") }
        }
        XCTAssertTrue(try text("native/Sources/yap-helper/SettingsWindow.swift").contains("MeetingWithContactsBar(store: store)"))
    }

    /// No line over the first chat, under the last one, or next to Makima.
    func testALineIsOnlyBetweenTwoChats() throws {
        let list = try text("ios/Yap/Views/YapChatListView.swift")
        let makima = try body("YapChatMakimaRow(makima:", in: list, end: "            Group {")
        XCTAssertTrue(makima.contains(".listRowSeparator(.hidden)"))
        XCTAssertFalse(makima.contains("listRowSeparatorTint"))
        let row = try body("    private func row(_ chat: YapMeshConversation, isLast: Bool) -> some View {", in: list)
        XCTAssertTrue(row.contains(".listRowSeparator(.hidden, edges: isLast ? .all : .top)"))
        XCTAssertTrue(row.contains(".alignmentGuide(.listRowSeparatorLeading) { _ in 64 }"))
        XCTAssertFalse(row.contains("listRowSeparatorTrailing"), "it stops at the margin")
    }

    /// Joining from another page: the card that says how it goes is scrolled to.
    func testJoiningShowsTheCard() throws {
        let host = try body("struct YapMeetingInvitationHost: ViewModifier {", in: text("ios/Yap/Views/YapMeetingsTogetherView.swift"), end: "\n}\n")
        XCTAssertTrue(host.contains("spaces.join(invitation)\n                // How it goes is said on the card, which may be scrolled away.\n                spaces.cardIsWanted.send()"))
        XCTAssertTrue(try text("ios/Yap/Views/MeetingsTabView.swift").contains("scroller.scrollTo(Self.top, anchor: .top)"))
    }

    func testTheEndSaysWhoGetsItAndWhatLeavingMeans() throws {
        for file in ["ios/Yap/Views/YapTableView.swift", "native/Sources/yap-helper/Meeting/MeetingWithContacts.swift"] {
            let source = try text(file)
            XCTAssertTrue(source.contains("let label = table.shareLabel {"), file)
            XCTAssertTrue(source.contains("Text(YapSpaceWords.shareNote)"), file)
            XCTAssertTrue(source.contains("\"Leave Without Keeping\""), file)
            for word in ["Just Leave", "session.group"] { XCTAssertFalse(source.contains(word), "\(file): \(word)") }
        }
        // The card goes to those the switch names.
        for file in ["ios/Yap/Services/YapSpacesModel.swift", "native/Sources/yap-helper/Spaces/SpacesDesk.swift"] {
            XCTAssertTrue(try text(file).contains("for seat in table.recipients {"), file)
        }
    }

    func testTheTableIsNeverNarrowerThanNothingAndKeepsStillWhenAsked() throws {
        let table = try text("ios/Yap/Views/YapTableView.swift")
        XCTAssertTrue(table.contains("max(0, across * 2 - seat - 40)"))
        XCTAssertTrue(table.contains(".animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: people.map(\\.level))"))
        XCTAssertFalse(table.contains(".animation(."), "every one asks")
    }

    func testTheNewPageIsTheAppsOwn() throws {
        let project = try text("ios/Yap.xcodeproj/project.pbxproj")
        for file in ["YapMeetingsTogetherView.swift", "YapMeetingsTogetherTests.swift"] {
            XCTAssertEqual(project.components(separatedBy: "/* \(file) in Sources */,").count - 1, 1, file)
        }
        let source = try XCTUnwrap(project.components(separatedBy: "isa = PBXSourcesBuildPhase;").first { $0.contains("/* YapMeetingsTogetherView.swift in Sources */,") })
        XCTAssertTrue(source.contains("/* YapApp.swift in Sources */"))
    }
}
