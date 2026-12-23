import XCTest
@testable import YapCore

/// The notes on the keyboard: what the card shows, what it writes in a note, and that it is shut
/// under Privacy Lock and in every field that may be a private one.
@MainActor
final class YapNoteCardTests: XCTestCase {
    private var folder: URL!
    private var suite: String!
    private var store: YapSharedStore!

    /// Holds work back until the test lets it go, as a busy disk would.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [@Sendable () -> Void] = []
        var count: Int { lock.withLock { waiting.count } }
        func add(_ job: @escaping @Sendable () -> Void) { lock.withLock { waiting.append(job) } }
        func open() {
            let jobs = lock.withLock { defer { waiting = [] }; return waiting }
            jobs.forEach { $0() }
        }
    }

    override func setUp() async throws {
        suite = "yap-note-card-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
            enableDarwinNotifications: false
        )
        setLock(false)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func setLock(_ isOn: Bool) {
        var settings = YapSettings()
        settings.privacyLockEnabled = isOn
        store.saveSettings(settings)
    }

    private func settle(until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func turn() async { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }

    private var notes: YapNotesStore { YapNotesStore(store: store) }
    private var file: URL { folder.appendingPathComponent("Notes/notes.json") }

    private func note(_ text: String, at millis: Int64 = 1, isPinned: Bool = false) -> YapNote {
        YapNote(text: text, isTitled: true, isPinned: isPinned, createdAtMillis: millis)
    }

    private func drawers(_ worker: YapKeyboardDrawerModel.Worker? = nil) -> YapKeyboardDrawerModel {
        let model = YapKeyboardDrawerModel(store: store, worker: worker)
        model.setField(.ordinary)
        return model
    }

    /// Everything the model holds that could be put on a screen.
    private func assertHoldsNothing(_ model: YapNoteCardModel, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(model.page, .closed, message, line: line)
        XCTAssertEqual(model.shelf, [], message, line: line)
        XCTAssertNil(model.card, message, line: line)
        XCTAssertNil(model.selectedLine, message, line: line)
        XCTAssertNil(model.draft, message, line: line)
        XCTAssertNil(model.message, message, line: line)
        XCTAssertNil(model.textToInsert(), message, line: line)
        XCTAssertNil(model.noteToDictateInto(), message, line: line)
    }

    // MARK: - What Is Written

    func testALineGoesWhereItBelongs() {
        func add(_ text: String, to old: String, isBox: Bool? = nil) -> String? {
            note(old).adding(text, isBox: isBox)?.text
        }
        XCTAssertEqual(add("Shopping", to: ""), "Shopping\n", "the first line is the title")
        XCTAssertEqual(add("milk", to: "", isBox: true), "\n☐ milk", "and a box never is")
        XCTAssertEqual(add("milk", to: "Shopping\n"), "Shopping\nmilk")
        XCTAssertEqual(add("eggs", to: "Shopping\nmilk"), "Shopping\nmilk\neggs")
        XCTAssertEqual(add("eggs", to: "Shopping\n☐ milk"), "Shopping\n☐ milk\n☐ eggs")
        XCTAssertEqual(add("eggs", to: "Shopping\n☑ milk\n"), "Shopping\n☑ milk\n☐ eggs", "what is new is not done")
        XCTAssertEqual(add("eggs", to: "Shopping\n☐ milk", isBox: false), "Shopping\n☐ milk\neggs")
        XCTAssertEqual(add("eggs", to: "Shopping\n☐ "), "Shopping\n☐ eggs", "the one that was begun")
        XCTAssertEqual(add("two", to: "List\n1. one"), "List\n1. one\n2. two")
        XCTAssertEqual(add("two", to: "List\n1. one\n2. "), "List\n1. one\n2. two")
        XCTAssertEqual(add("b", to: "List\n• a"), "List\n• a\n• b")
        XCTAssertEqual(add("b", to: "List\n• a\n\n"), "List\n• a\n\nb", "a gap ends a list")
        XCTAssertEqual(add("two", to: "1. One thing\n"), "1. One thing\ntwo", "a title is no list")
        XCTAssertEqual(add("[] milk", to: "Shopping\n"), "Shopping\n☐ milk", "as it is typed in Yap")
        XCTAssertEqual(add("- milk", to: "Shopping\n"), "Shopping\n• milk")
        XCTAssertEqual(add(" a \n\n b\u{2028}c", to: "T\n☐ x"), "T\n☐ x\n☐ a\n☐ b\n☐ c", "what is said can have more than one")
        for nothing in ["", "  ", "\n", "[] "] { XCTAssertNil(add(nothing, to: "a\n"), nothing) }
        XCTAssertEqual(add("👩‍👧 é", to: "a\n"), "a\n👩‍👧 é")
    }

    func testWhatIsAddedKeepsTheLooksAndTheRest() throws {
        let old = YapNote(
            text: "Trip\nbring the map", marks: [YapNoteMark(.title, 0, 4), YapNoteMark(.bold, 15, 18)], paper: 5,
            isTitled: true, isPinned: true, createdAtMillis: 7
        )
        let new = try XCTUnwrap(old.adding("and water", now: 99))
        XCTAssertEqual(new.text, "Trip\nbring the map\nand water")
        XCTAssertEqual(new.marks, old.marks)
        XCTAssertEqual([new.paper, new.isPinned ? 1 : 0], [5, 1])
        XCTAssertEqual([new.createdAtMillis, new.updatedAtMillis], [7, 99])
    }

    func testTheBoxThatWasTappedIsTickedAndNoOther() throws {
        let list = note("Shopping\n☐ milk\n☑ eggs\n☐ milk\nbread")
        let lines = YapNoteCard(list).lines
        XCTAssertEqual(lines.map(\.text), ["Shopping", "milk", "eggs", "milk", "bread"])
        XCTAssertEqual(lines.map(\.isDone), [false, false, true, false, false])
        XCTAssertEqual(list.ticking(lines[3], now: 9)?.text, "Shopping\n☐ milk\n☑ eggs\n☑ milk\nbread")
        XCTAssertEqual(list.ticking(lines[2], now: 9)?.text, "Shopping\n☐ milk\n☐ eggs\n☐ milk\nbread", "and cleared")
        XCTAssertEqual(list.ticking(lines[1], now: 9)?.updatedAtMillis, 9)
        XCTAssertNil(list.ticking(lines[0]), "the title")
        XCTAssertNil(list.ticking(lines[4]), "no box")

        // Changed in Yap since the card showed it.
        let moved = note("Shopping\nfirst\n☐ milk\n☑ eggs")
        XCTAssertEqual(moved.ticking(lines[1])?.text, "Shopping\nfirst\n☑ milk\n☑ eggs", "it is found again")
        XCTAssertNil(note("Shopping\nfirst\n☐ milk\n☐ milk").ticking(lines[1]), "which of the two?")
        XCTAssertNil(note("Shopping\n☐ oat milk").ticking(lines[1]))
    }

    func testTheCardShowsWhatThereIsAndNoMoreThanFits() {
        let card = YapNoteCard(note("\n\n☐ a\n☑ b\n\n2. c\n• d\n"))
        XCTAssertEqual(card.lines.map(\.text), ["a", "b", "c", "d"])
        XCTAssertEqual(card.lines.map(\.label), ["", "", "2.", "•"])
        XCTAssertEqual([card.done, card.boxes], [1, 2])
        XCTAssertEqual(card.text, "☐ a\n☑ b\n\n2. c\n• d")
        XCTAssertFalse(card.endsInBox)
        XCTAssertTrue(YapNoteCard(YapNote()).isBlank)
        // An item with nothing on it has its box, and can be ticked.
        XCTAssertEqual(YapNoteCard(note("T\n☐ ")).lines.count, 2)

        let long = YapNoteCard(note("Title\n" + String(repeating: "word word\n", count: 5_000)))
        XCTAssertNil(long.text)
        XCTAssertLessThan(long.lines.count, 2_100)
        XCTAssertEqual(long.lines.last?.text, "word word", "whole lines")
        XCTAssertFalse(long.isBlank)
        let oneLine = YapNoteCard(note(String(repeating: "x", count: 50_000)))
        XCTAssertNil(oneLine.text)
        XCTAssertFalse(oneLine.isBlank)

        let row = YapNoteSummary(note("\n☑ a\n☐ b\nc", isPinned: true))
        XCTAssertEqual([row.title, row.detail], ["a", "b · c"])
        XCTAssertEqual([row.done, row.boxes], [1, 2])
        XCTAssertLessThanOrEqual(YapNoteSummary(note(String(repeating: "x", count: 50_000))).title.count, 120)
    }

    // MARK: - The Store

    func testAChangeIsMadeInTheNoteAsItIsInTheFile() throws {
        let one = note("one\n", at: 1), two = note("two\n", at: 2)
        try notes.save([.put(one), .put(two)])
        let new = UUID()
        let all = try notes.change([
            (one.id, { $0.adding("a", now: 5) }), (one.id, { $0.adding("b", now: 6) }),
            (new, { $0.adding("three", now: 7) }), (UUID(), { $0 }), (two.id, { _ in nil })
        ])
        XCTAssertEqual(all, try notes.load())
        XCTAssertEqual(all.map(\.text), ["three\n", "one\na\nb", "two\n"])
        XCTAssertEqual(all.first?.id, new)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testAChangeAsksThePrivacyLockUnlikeASave() throws {
        let one = note("one\n")
        try notes.save([.put(one)])
        let before = try Data(contentsOf: file)
        setLock(true)
        XCTAssertThrowsError(try notes.change([(one.id, { $0.adding("a") })])) {
            XCTAssertEqual($0 as? YapNotesStoreError, .privacyLocked)
        }
        XCTAssertEqual(try Data(contentsOf: file), before)

        // It comes on in the middle.
        setLock(false)
        let store = try XCTUnwrap(store)
        XCTAssertThrowsError(try notes.change([(one.id, { note in
            store.saveSettings(YapSettings(privacyLockEnabled: true))
            return note.adding("a")
        })])) { XCTAssertEqual($0 as? YapNotesStoreError, .privacyLocked) }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testALinkInTheFilesPlaceIsNotFollowed() async throws {
        try notes.save([.put(note("one\n"))])
        let elsewhere = folder.appendingPathComponent("elsewhere.json")
        try FileManager.default.moveItem(at: file, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        let before = try Data(contentsOf: elsewhere)
        XCTAssertThrowsError(try notes.change([(UUID(), { $0.adding("a") })]))
        let model = drawers()
        model.show(.notes)
        await settle { model.notes.page == .unreadable }
        XCTAssertEqual(model.notes.shelf, [], "and it is not said that there are none")
        XCTAssertEqual(try Data(contentsOf: elsewhere), before)
        // Once it can be read it is.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: elsewhere, to: file)
        model.notes.tryAgain()
        await settle { model.notes.shelf.count == 1 }
    }

    // MARK: - The Card

    func testOpeningReadsAndClosingLetsGo() async throws {
        let list = note("Shopping\n☐ milk\n☐ eggs", at: 2)
        try notes.save([.put(list), .put(note("Old\n", at: 1)), .put(note("Pinned\n", at: 0, isPinned: true))])
        let model = drawers(), card = model.notes
        XCTAssertEqual(card.page, .closed, "nothing is read before it opens")
        model.show(.notes)
        XCTAssertEqual(model.open, .notes)
        await settle { card.page == .list }
        XCTAssertEqual(card.shelf.map(\.title), ["Pinned", "Shopping", "Old"])
        card.openNote(list.id)
        await settle { card.page == .note }
        XCTAssertEqual(card.card?.title, "Shopping")
        XCTAssertEqual(card.shelf, [], "one or the other")

        // The whole of it, or the line that is selected.
        XCTAssertEqual(card.textToInsert(), "Shopping\n☐ milk\n☐ eggs")
        let milk = try XCTUnwrap(card.card?.lines[1])
        card.select(milk)
        XCTAssertEqual(card.textToInsert(), "milk")
        card.select(milk)
        XCTAssertNil(card.selectedLine)

        card.tick(milk)
        await settle { card.card?.done == 1 }
        XCTAssertEqual(try notes.load()[1].text, "Shopping\n☑ milk\n☐ eggs")
        card.backToList()
        await settle { card.page == .list }

        model.show(.kaomoji)
        assertHoldsNothing(card)
        model.close()
        model.toggle()
        XCTAssertEqual(model.open, .kaomoji)
    }

    func testABoxThatIsNoLongerThereIsNotTicked() async throws {
        let list = note("Shopping\n☐ milk")
        try notes.save([.put(list)])
        let model = drawers(), card = model.notes
        model.show(.notes)
        await settle { card.page == .list }
        card.openNote(list.id)
        await settle { card.page == .note }
        let milk = try XCTUnwrap(card.card?.lines.last)
        // Yap has it otherwise by now.
        try notes.save([.put(YapNote(id: list.id, text: "Shopping\n☐ bread", isTitled: true, createdAtMillis: 1))])
        card.tick(milk)
        await settle { card.card?.lines.last?.text == "bread" }
        XCTAssertEqual(try notes.load().first?.text, "Shopping\n☐ bread")
    }

    func testWritingLineAfterLine() async throws {
        let model = drawers(), card = model.notes
        var writes = 0
        let tell = card.onWrite
        card.onWrite = { writes += 1; tell?() }
        model.show(.notes)
        await settle { card.page == .list }
        model.beginJotting()
        XCTAssertNil(card.draft, "there is no note to write in yet")
        card.openNewNote()
        XCTAssertEqual(card.page, .note)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "it is no note before there is something on it")
        model.beginJotting()
        XCTAssertNil(model.open)
        XCTAssertTrue(model.isJotting)
        card.type(before: "Shop", after: "ping")
        card.nextLine()
        XCTAssertEqual(card.draft, .init())
        card.setDraftIsBox(true)
        card.type(before: "milk", after: "")
        card.nextLine()
        XCTAssertEqual(card.draft, .init(isBox: true), "one box after another")
        card.type(before: "eggs", after: "")
        model.endJotting()
        XCTAssertFalse(model.isJotting)
        XCTAssertEqual(model.open, .notes, "back to the note")
        await settle { card.card?.lines.count == 3 }
        XCTAssertEqual(try notes.load().map(\.text), ["Shopping\n☐ milk\n☐ eggs"])
        XCTAssertGreaterThan(writes, 0)
        // The next time it goes on as a list.
        model.beginJotting()
        XCTAssertEqual(card.draft?.isBox, true)
        card.setDraftIsBox(false)
        card.type(before: "thanks", after: "")
        // The keyboard goes away in the middle of it.
        model.close()
        await settle { (try? self.notes.load().first?.text) == "Shopping\n☐ milk\n☐ eggs\nthanks" }
        assertHoldsNothing(card)
    }

    func testWhatCannotBeWrittenIsKeptAndGoesWithTheNext() async throws {
        let model = drawers(), card = model.notes
        model.show(.notes)
        await settle { card.page == .list }
        card.openNewNote()
        // A file where the folder belongs.
        let place = folder.appendingPathComponent("Notes")
        try? FileManager.default.removeItem(at: place)
        try Data().write(to: place)
        model.beginJotting()
        card.type(before: "first", after: "")
        card.nextLine()
        await settle { card.message == "Not saved yet" }
        try FileManager.default.removeItem(at: place)
        card.type(before: "second", after: "")
        card.nextLine()
        await settle { (try? self.notes.load().first?.text) == "first\nsecond" }
    }

    // MARK: - Privacy Lock

    func testPrivacyLockClearsTheCardAtOnce() async throws {
        try notes.save([.put(note("Salary numbers\n☐ ask"))])
        for page in ["list", "note", "draft"] {
            let model = drawers(), card = model.notes
            model.show(.notes)
            await settle { card.page == .list }
            if page != "list" {
                card.openNote(try XCTUnwrap(card.shelf.first).id)
                await settle { card.page == .note }
                card.select(try XCTUnwrap(card.card?.lines.first))
            }
            if page == "draft" {
                model.beginJotting()
                card.type(before: "secret plan", after: "")
            }
            let before = try Data(contentsOf: file)
            setLock(true)
            model.setPrivacyLocked(true)
            XCTAssertNil(model.open, page)
            assertHoldsNothing(card, page)
            for words in ["Salary", "secret"] {
                XCTAssertFalse(String(reflecting: Mirror(reflecting: card).children.map { "\($0.value)" }).contains(words), page)
            }
            XCTAssertFalse(model.available.contains(.notes))
            model.show(.notes)
            XCTAssertNil(model.open)
            model.beginJotting()
            card.openNewNote()
            assertHoldsNothing(card, page)
            try? await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(try Data(contentsOf: file), before, "nothing is written: \(page)")
            setLock(false)
            model.setPrivacyLocked(false)
            model.show(.notes)
            await settle { card.page == .list }
            XCTAssertEqual(try notes.load().first?.text, "Salary numbers\n☐ ask", "nor afterward")
            model.close()
        }
    }

    func testALockTheKeyboardHasNotHeardOfStillCounts() async throws {
        let one = note("Salary numbers\n☐ ask")
        try notes.save([.put(one)])
        let taps: [(String, @MainActor (YapKeyboardDrawerModel) -> Void)] = [
            ("insert", { XCTAssertNil($0.notes.textToInsert()) }),
            ("tick", { model in model.notes.card.map { model.notes.tick($0.lines[1]) } }),
            ("write", { $0.beginJotting() }),
            ("speak", { XCTAssertNil($0.notes.noteToDictateInto()) })
        ]
        for (name, tap) in taps {
            let model = drawers()
            model.show(.notes)
            await settle { model.notes.page == .list }
            model.notes.openNote(one.id)
            await settle { model.notes.page == .note }
            setLock(true)
            tap(model)
            XCTAssertNil(model.open, name)
            XCTAssertTrue(model.isPrivacyLocked, name)
            assertHoldsNothing(model.notes, name)
            setLock(false)
        }
        // And while it only reads.
        setLock(true)
        let model = drawers()
        model.show(.notes)
        await settle { model.isPrivacyLocked }
        assertHoldsNothing(model.notes)
        XCTAssertNil(model.open)
        setLock(false)
        XCTAssertEqual(try notes.load(), [one])
    }

    func testWorkFromBeforeTheLockIsDropped() async throws {
        let one = note("Salary numbers\n☐ ask")
        try notes.save([.put(one)])
        let gate = Gate()
        let model = drawers { gate.add($0) }, card = model.notes
        model.show(.notes)
        // Read while it was allowed, handed over after.
        gate.open()
        model.setPrivacyLocked(true)
        await turn()
        assertHoldsNothing(card)

        // A line that waits for the disk is not written, not even once the lock is off again.
        model.setPrivacyLocked(false)
        model.show(.notes)
        gate.open()
        await turn()
        card.openNote(one.id)
        gate.open()
        await turn()
        model.beginJotting()
        card.type(before: "secret plan", after: "")
        card.nextLine()
        XCTAssertEqual(gate.count, 1)
        model.setPrivacyLocked(true)
        model.setPrivacyLocked(false)
        model.show(.notes)
        gate.open()
        await turn()
        XCTAssertEqual(try notes.load(), [one])
    }

    // MARK: - The Field

    func testNotesAreShutInEveryFieldThatMayBeAPrivateOne() async throws {
        let one = note("Salary numbers\n☐ ask")
        try notes.save([.put(one)])
        for sensitivity in [YapFieldSensitivity.restricted, .unknown] {
            let model = drawers(), card = model.notes
            XCTAssertTrue(model.available.contains(.notes))
            model.show(.notes)
            await settle { card.page == .list }
            card.openNote(one.id)
            await settle { card.page == .note }
            model.setField(sensitivity)
            XCTAssertNil(model.open, sensitivity.rawValue)
            assertHoldsNothing(card, sensitivity.rawValue)
            XCTAssertFalse(model.available.contains(.notes))
            XCTAssertFalse(model.tabs(YapDrawerTabLayout()).contains(.notes))
            model.show(.notes)
            XCTAssertNil(model.open)
            model.toggle()
            XCTAssertEqual(model.open, .emoji, "not back to the one used last")
            model.close()
            model.setField(.ordinary)
            XCTAssertNil(model.open, "it does not come back by itself")
            XCTAssertTrue(model.available.contains(.notes))
        }
        XCTAssertFalse(YapKeyboardDrawerModel(store: store).available.contains(.notes), "shut until the field is known")
    }

    func testAPrivateFieldFoundAtTheTapGetsNothing() async throws {
        let one = note("Salary numbers\n")
        try notes.save([.put(one)])
        let model = drawers(), card = model.notes
        model.show(.notes)
        await settle { card.page == .list }
        card.openNote(one.id)
        await settle { card.page == .note }
        card.lookAgain = { [weak model] in model?.setField(.restricted) }
        XCTAssertNil(card.textToInsert())
        XCTAssertNil(model.open)
        assertHoldsNothing(card)
    }

    /// It was typed before the cursor went to the password.
    func testALineThatWasBegunWaitsForAnOrdinaryField() async throws {
        let one = note("Shopping\n")
        try notes.save([.put(one)])
        let model = drawers(), card = model.notes
        model.show(.notes)
        await settle { card.page == .list }
        card.openNote(one.id)
        await settle { card.page == .note }
        model.beginJotting()
        card.type(before: "milk", after: "")
        let before = try Data(contentsOf: file)
        model.setField(.restricted)
        assertHoldsNothing(card)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try Data(contentsOf: file), before, "nothing is written meanwhile")
        model.setField(.ordinary)
        await settle { (try? self.notes.load().first?.text) == "Shopping\nmilk" }
        XCTAssertNil(model.open)
    }

    // MARK: - Without Full Access

    func testWithoutFullAccessThereIsOneNoteInMemory() async throws {
        try notes.save([.put(note("In Yap\n"))])
        let before = try Data(contentsOf: file)
        for model in [YapKeyboardDrawerModel(store: nil), drawers { _ in XCTFail("nothing is read or written") }] {
            model.setField(.ordinary)
            model.hasStorage = false
            let card = model.notes
            model.show(.notes)
            XCTAssertTrue(card.isScratch)
            XCTAssertEqual(card.page, .note)
            XCTAssertEqual(card.card?.isBlank, true)
            XCTAssertNil(card.noteToDictateInto(), "Yap could not write it there")
            card.backToList()
            card.refresh()
            card.tryAgain()
            XCTAssertEqual(card.page, .note)
            model.beginJotting()
            card.type(before: "Shopping", after: "")
            card.nextLine()
            card.type(before: "[] milk", after: "")
            model.endJotting()
            XCTAssertEqual(card.card?.lines.map(\.text), ["Shopping", "milk"])
            card.tick(try XCTUnwrap(card.card?.lines.last))
            XCTAssertEqual(card.textToInsert(), "Shopping\n☑ milk")
            // For as long as the keyboard lives, and not a private field's to see.
            model.setField(.restricted)
            assertHoldsNothing(card)
            model.setField(.ordinary)
            model.show(.notes)
            XCTAssertEqual(card.card?.lines.count, 2)
            model.setPrivacyLocked(true)
            assertHoldsNothing(card)
            model.setPrivacyLocked(false)
            model.show(.notes)
            XCTAssertEqual(card.card?.isBlank, true, "the lock forgets it")
        }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testAStoreWithNoAppGroupIsNoPlaceForNotes() {
        let store = YapSharedStore(appGroupID: "", customDefaults: UserDefaults(suiteName: suite), enableDarwinNotifications: false)
        guard store.isUsingFallbackContainer else { return XCTAssertTrue(store.isUsingAppGroupContainer) }
        let model = YapKeyboardDrawerModel(store: store)
        XCTAssertTrue(model.notes.isScratch, "Yap would never see them")
    }

    // MARK: - Yap

    func testTheDeskTakesWhatTheKeyboardWrote() throws {
        let one = note("one\n", at: 1), two = note("two\n", at: 2), three = note("three\n", at: 3)
        var desk = YapNotesDesk { 50 }
        desk.unseal([one, two, three])
        _ = desk.editing(one.id)
        _ = desk.editing(two.id)
        // Written here, and not saved yet.
        desk.edit(two.id) { $0.append("mine") }
        desk.keep(two.id)
        let pages = desk.pages

        let new = note("new\n", at: 9)
        let changed = desk.refresh([
            try XCTUnwrap(one.adding("theirs", now: 40)), try XCTUnwrap(two.adding("theirs", now: 40)), new
        ])
        XCTAssertEqual(changed, [one.id])
        XCTAssertEqual(desk.editing(one.id)?.text, "one\ntheirs", "the open page follows")
        XCTAssertEqual(desk.editing(two.id)?.text, "two\nmine", "what is not in the file yet stays")
        XCTAssertNil(desk.find(three.id), "it was deleted")
        XCTAssertEqual(desk.pages, [pages[0], new.id] + pages.dropFirst().filter { $0 != three.id }, "nothing jumps")
        XCTAssertEqual(desk.takeChanges().map(\.id), [two.id], "and what was only read is not saved")
        desk.keep(one.id)
        XCTAssertFalse(desk.hasChanges)
        XCTAssertEqual(desk.refresh(desk.notes), [])

        _ = desk.seal()
        XCTAssertEqual(desk.refresh([one]), [])
        XCTAssertEqual(desk.notes, [], "nothing under the lock")
        XCTAssertFalse(desk.add("x", to: one.id))
    }

    func testWhatIsSaidIsAddedToAnyNote() throws {
        let one = note("Shopping\n☐ milk", at: 1), two = note("two\n", at: 2)
        var desk = YapNotesDesk { 50 }
        desk.unseal([one, two])
        XCTAssertTrue(desk.add("eggs", to: one.id))
        XCTAssertEqual(desk.find(one.id)?.text, "Shopping\n☐ milk\n☐ eggs")
        _ = desk.editing(two.id)
        XCTAssertTrue(desk.add("more", to: two.id), "one that is open")
        XCTAssertEqual(desk.editing(two.id)?.text, "two\nmore")
        let id = UUID()
        XCTAssertTrue(desk.add("Hello there.", to: id), "one that is not there yet")
        XCTAssertEqual(desk.find(id)?.text, "Hello there.\n")
        XCTAssertTrue(desk.pages.contains(id))
        XCTAssertFalse(desk.add(" ", to: UUID()))
        XCTAssertEqual(Set(desk.takeChanges().map(\.id)), [one.id, two.id, id])
    }

    func testAPageFollowsWithItsCursorAndCanGoBack() throws {
        let one = note("one\n☐ box\nend")
        var page = YapNoteEditing(one) { 5 }
        var screen = YapNoteOnScreen(page)
        page.select(YapNoteSelection(2))
        let token = { page.select(YapNoteSelection(page.units.count)); return page.beginDictation() }()
        page.select(YapNoteSelection(2))
        let theirs = try XCTUnwrap(one.ticking(YapNoteCard(one).lines[1], now: 8)?.adding("more", now: 9))
        XCTAssertTrue(page.adopt(theirs))
        XCTAssertEqual(page.text, "one\n☑ box\nend\nmore")
        XCTAssertEqual(page.selection, YapNoteSelection(2))
        XCTAssertEqual(page.current(), theirs, "and is no newer for it")
        XCTAssertTrue(page.isDictating(token))
        screen.follow(page)
        XCTAssertTrue(screen.show(page))
        XCTAssertFalse(page.adopt(theirs))
        page.undo()
        XCTAssertEqual(page.text, "one\n☐ box\nend")
        XCTAssertFalse(page.adopt(note("another")), "of another note")
    }

    func testRequestsAndCommandsFromBeforeNotesAreStillRead() throws {
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let id = UUID()
        let command = YapKeyboardCommand(action: .startDictation, noteID: id)
        XCTAssertEqual(try decoder.decode(YapKeyboardCommand.self, from: encoder.encode(command)).noteID, id)
        let request = YapKeyboardPendingRequest(noteID: id)
        XCTAssertEqual(try decoder.decode(YapKeyboardPendingRequest.self, from: encoder.encode(request)).noteID, id)
        let old = try encoder.encode(YapKeyboardPendingRequest())
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("noteID"))
        XCTAssertNil(try decoder.decode(YapKeyboardPendingRequest.self, from: old).noteID)
    }

    // MARK: - Sources

    private func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { ios.deleteLastPathComponent() }
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The part of `text` from `start` to the end of that function.
    private func function(_ start: String, in text: String) throws -> Substring {
        let from = try XCTUnwrap(text.range(of: start), start)
        let end = try XCTUnwrap(text.range(of: "\n    }\n", range: from.upperBound..<text.endIndex), start)
        return text[from.lowerBound..<end.lowerBound]
    }

    func testTheCardImportsNothingAKeyboardMayNotAndLogsNothing() throws {
        let allowed: Set<String> = ["import Foundation", "import UIKit", "import SwiftUI", "import YapCore", "import Combine"]
        for path in [
            "Shared/Keyboard/YapNoteCardView.swift", "Shared/Keyboard/YapNoteBridge.swift",
            "YapCore/Sources/YapCore/Keyboard/YapNoteCardModel.swift", "YapCore/Sources/YapCore/Notes/YapNoteCard.swift"
        ] {
            let text = try source(path)
            let imports = Set(text.components(separatedBy: "\n").filter { $0.contains("import ") && !$0.contains("//") })
            XCTAssertTrue(imports.isSubset(of: allowed), "\(path): \(imports)")
            for call in ["print(", "NSLog(", "os_log(", "Logger(", "yapLog", "UserDefaults", "UIPasteboard"] {
                XCTAssertFalse(text.contains(call), "\(path): \(call)")
            }
        }
    }

    func testWhatIsSaidOnTheCardIsInTheNoteAndNowhereElse() throws {
        let keyboard = try source("YapKeyboard/KeyboardViewController.swift")
        XCTAssertTrue(try function("private func ink(", in: keyboard).contains("request.noteID == nil"), "nothing in the field")
        let session = try function("func refreshSession()", in: keyboard)
        let note = try XCTUnwrap(session.range(of: "if request.noteID != nil {"))
        let place = try XCTUnwrap(session.range(of: "place(text, for: request"))
        XCTAssertLessThan(note.lowerBound, place.lowerBound)

        let app = try source("Yap/Services/YapDictationBridge.swift")
        let deliver = try function("private func deliverDictation(", in: app)
        let taken = try XCTUnwrap(deliver.range(of: "if let id = context.keyboardNote {"))
        for later in ["store.appendDictation(item)", "finalText: delivered", "copyAutomatically("] {
            XCTAssertLessThan(taken.lowerBound, try XCTUnwrap(deliver.range(of: later), later).lowerBound, later)
        }
        let written = try function("private func deliverToKeyboardNote(", in: app)
        for word in ["finalText", "appendDictation", "copyAutomatically", "requestAutoSync"] {
            XCTAssertFalse(written.contains(word), word)
        }
        XCTAssertTrue(app.contains("let isForNote = note != nil || keyboardNote != nil\n"))
        XCTAssertTrue(try function("private func applyPrivacyLockEffects(", in: app).contains("cancelKeyboardNoteDictation()"))
        XCTAssertTrue(app.contains("observe(.notesChanged) { $0.notes.refresh() }"))
        XCTAssertTrue(try function("func sceneDidBecomeActive()", in: app).contains("notes.refresh()"))
    }
}
