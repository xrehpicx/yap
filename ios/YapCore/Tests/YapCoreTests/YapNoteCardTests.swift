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
        store.saveSettings(settings, explicitUnlock: !isOn)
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

    func testAChangeAsksThePrivacyLock() throws {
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
    }

    func testWhatIsSaidIsAddedToAnyNote() throws {
        let one = note("Shopping\n☐ milk", at: 1), two = note("two\n", at: 2)
        try notes.save([.put(one), .put(two)])
        let writer = YapNotesWriter(store: notes)
        XCTAssertNil(writer.add("eggs", for: writer.listen(for: one.id)))
        let id = UUID()
        XCTAssertNil(writer.add("Hello there.", for: writer.listen(for: id)), "one that is not there yet")
        let all = Dictionary(uniqueKeysWithValues: try notes.load().map { ($0.id, $0.text) })
        XCTAssertEqual(all, [one.id: "Shopping\n☐ milk\n☐ eggs", two.id: "two\n", id: "Hello there.\n"])
        XCTAssertEqual(writer.unsaved, [])
    }

    // MARK: - Privacy Lock While Yap Writes

    /// A store whose lock comes on when it has been asked `answers` times.
    private func notes(lockedAfter answers: Int) -> YapNotesStore {
        final class Count: @unchecked Sendable {
            let lock = NSLock()
            var left: Int
            init(_ left: Int) { self.left = left }
            func ask() -> Bool { lock.withLock { left -= 1; return left < 0 } }
        }
        let count = Count(answers)
        return YapNotesStore(containerURL: folder, protector: .sameAsFolder) { count.ask() }
    }

    func testWhatIsSaidIsForgottenWheneverTheLockComesOn() throws {
        let one = note("one\n")
        try notes.save([.put(one)])
        let before = try Data(contentsOf: file)
        // Before the file is touched, with it open, and after the change is made.
        for answers in 0..<3 {
            let store = notes(lockedAfter: answers)
            XCTAssertThrowsError(try store.save([.put(note("x"))]), "\(answers)") {
                XCTAssertEqual($0 as? YapNotesStoreError, .privacyLocked)
            }
            let writer = YapNotesWriter(store: notes(lockedAfter: answers))
            XCTAssertEqual(writer.add("secret", for: writer.listen(for: one.id)), .privacyLocked, "\(answers)")
            XCTAssertEqual(writer.unsaved, [], "it is not kept for later")
            // Not even with what may still be written once the desk is sealed.
            XCTAssertNil(writer.seal([]))
            XCTAssertEqual(try Data(contentsOf: file), before, "\(answers)")
        }

        // The lock Yap has not heard of, and then does. Nothing comes back when it is off.
        let writer = YapNotesWriter(store: notes)
        setLock(true)
        XCTAssertEqual(writer.add("secret", for: writer.listen(for: one.id)), .privacyLocked)
        XCTAssertNil(writer.seal([]))
        XCTAssertEqual(writer.add("secret", for: writer.listen(for: one.id)), .privacyLocked)
        setLock(false)
        XCTAssertEqual(try writer.load(), [one])
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertNil(writer.add("fine", for: writer.listen(for: one.id)), "read again, it is taken again")
        // Or with nobody having looked at the notes since.
        XCTAssertNil(writer.seal([]))
        writer.unseal()
        XCTAssertNil(writer.add("fine too", for: writer.listen(for: one.id)))
    }

    /// The first is still being cleaned up when the next is spoken, and is only done when the lock
    /// has come and gone.
    func testWhatWasBegunBeforeTheLockIsNotSavedAfterIt() async throws {
        let one = note("one\n")
        try notes.save([.put(one)])
        let before = try Data(contentsOf: file)
        for isReadAgain in [false, true] {
            let writer = YapNotesWriter(store: notes), cleanUp = Gate()
            let first = writer.listen(for: one.id), other = writer.listen(for: UUID())
            async let error = withCheckedContinuation { done in
                cleanUp.add { done.resume(returning: writer.add("secret", for: first)) }
            }
            await settle { cleanUp.count == 1 }
            let second = writer.listen(for: one.id)

            setLock(true)
            XCTAssertNil(writer.seal([]))
            // Begun under the lock, by whoever has not heard of it.
            let third = writer.listen(for: one.id)
            XCTAssertEqual(writer.add("secret", for: third), .privacyLocked)
            setLock(false)
            if isReadAgain { XCTAssertEqual(try writer.load(), [one]) } else { writer.unseal() }

            cleanUp.open()
            let answer = await error
            XCTAssertEqual(answer, .privacyLocked)
            for speech in [other, second, third] {
                XCTAssertEqual(writer.add("secret", for: speech), .privacyLocked)
            }
            XCTAssertEqual(writer.unsaved, [], "nor is it kept for later")
            XCTAssertNil(writer.saveNow([]))
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
        let writer = YapNotesWriter(store: notes)
        let first = writer.listen(for: one.id), second = writer.listen(for: one.id)
        XCTAssertNil(writer.add("b", for: second))
        XCTAssertNil(writer.add("a", for: first), "without a lock both are taken")
        XCTAssertEqual(try notes.load().map(\.text), ["one\nb\na"])
    }

    func testWhatIsSaidAndCannotBeWrittenWaitsButNotForTheLock() throws {
        let folder = file.deletingLastPathComponent(), id = UUID()
        try? FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        let writer = YapNotesWriter(store: notes)
        XCTAssertNotNil(writer.add("one", for: writer.listen(for: id)))
        XCTAssertEqual(writer.unsaved, [id])
        try FileManager.default.removeItem(at: folder)
        XCTAssertNil(writer.saveNow([]))
        XCTAssertEqual(try notes.load().map(\.text), ["one\n"])

        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        XCTAssertNotNil(writer.add("secret", for: writer.listen(for: id)))
        setLock(true)
        XCTAssertNil(writer.seal([]))
        try FileManager.default.removeItem(at: folder)
        setLock(false)
        XCTAssertEqual(try writer.load(), [])
        XCTAssertEqual(writer.unsaved, [])
    }

    func testWhatWasTypedBeforeTheLockIsSavedAsTheDeskIsSealed() throws {
        let one = note("one\n")
        try notes.save([.put(one)])
        let writer = YapNotesWriter(store: notes)
        var desk = YapNotesDesk { 50 }
        desk.unseal(try writer.load())
        _ = desk.editing(one.id)
        desk.edit(one.id) { $0.append("typed") }
        desk.keep(one.id)
        setLock(true)
        // The lock is on and Yap has not heard of it: it waits.
        XCTAssertEqual(writer.saveNow(desk.takeChanges()), .privacyLocked)
        XCTAssertEqual(writer.unsaved, [one.id])
        XCTAssertNil(writer.seal(desk.seal()))
        setLock(false)
        XCTAssertEqual(try notes.load().map(\.text), ["one\ntyped"])
    }

    // MARK: - Two Hands in One Note

    /// `base` as Yap has it after `mine`, written over what the keyboard made of it with `theirs`.
    private func merged(_ base: String, mine: String, theirs: (YapNote) -> YapNote?, line: UInt = #line) -> String? {
        let old = note(base)
        guard let stored = theirs(old) else { XCTFail("nothing was done", line: line); return nil }
        return YapNoteChange.put(
            YapNote(id: old.id, text: mine, isTitled: true, createdAtMillis: 1, updatedAtMillis: 30), base: old
        ).result(over: stored)?.text
    }

    func testWhatTheKeyboardDidIsDoneAgainInWhatYapWrites() {
        func tick(_ line: Int) -> (YapNote) -> YapNote? { { $0.ticking(YapNoteLine.lines(of: $0.text.noteUnits)[line]) } }
        func add(_ text: String) -> (YapNote) -> YapNote? { { $0.adding(text) } }
        // Lines, under those written here and into an empty one.
        XCTAssertEqual(merged("T\na", mine: "T\na, more\nb", theirs: add("c")), "T\na, more\nb\nc")
        XCTAssertEqual(merged("T\n", mine: "Title\n", theirs: add("c")), "Title\nc")
        XCTAssertEqual(merged("\n", mine: "Mine\n", theirs: add("Theirs")), "Mine\nTheirs\n")
        XCTAssertEqual(merged("T\n☐ a\n☐ ", mine: "T\n☐ a\n☐ b", theirs: add("c")), "T\n☐ a\n☐ b\n☐ c")
        XCTAssertEqual(merged("T\n1. a", mine: "T\n1. a\n2. b", theirs: add("c")), "T\n1. a\n2. b\n3. c")
        XCTAssertEqual(merged("T\na", mine: "T\na\nc", theirs: add("c")), "T\na\nc", "the same line on both sides")
        // Ticks, wherever the line is by now, and with its words changed.
        XCTAssertEqual(merged("T\n☐ a\n☐ b", mine: "T\n☐ new\n☐ a\n☐ b", theirs: tick(2)), "T\n☐ new\n☐ a\n☑ b")
        XCTAssertEqual(merged("T\n☐ milk\n☐ b", mine: "T\n☐ oat milk\n☐ b", theirs: tick(1)), "T\n☑ oat milk\n☐ b")
        XCTAssertEqual(merged("T\n☑ a", mine: "T\n☑ a\nx", theirs: tick(1)), "T\n☐ a\nx")
        XCTAssertEqual(merged("T\n☐ a\n☐ b", mine: "T\n☑ a\n☐ b", theirs: tick(2)), "T\n☑ a\n☑ b")
        XCTAssertEqual(merged("T\n☐ a\n☐ b", mine: "T\n☑ a\n☐ b", theirs: tick(1)), "T\n☑ a\n☐ b", "both ticked it")
        XCTAssertEqual(merged("T\n☐ milk\n☐ b", mine: "T\n☐ b", theirs: tick(1)), "T\n☐ b", "no other in its place")
        // Both.
        XCTAssertEqual(
            merged("T\n☐ a\nend", mine: "T!\n☐ a\nend.", theirs: { tick(1)($0)?.adding("c") }), "T!\n☑ a\nend.\nc"
        )
        XCTAssertEqual(merged("T\n☐ a", mine: "T\n☐ a", theirs: tick(1)), "T\n☑ a", "only pinned here, or dated")
    }

    func testATickFollowsItsLineWhereverItWasMoved() {
        func tick(_ line: Int) -> (YapNote) -> YapNote? { { $0.ticking(YapNoteLine.lines(of: $0.text.noteUnits)[line]) } }
        let shop = "Shop\n☐ milk\n☐ bread\n☐ tea"
        XCTAssertEqual(merged(shop, mine: "Shop\n☐ bread\n☐ tea\n☐ milk", theirs: tick(1)), "Shop\n☐ bread\n☐ tea\n☑ milk")
        XCTAssertEqual(merged(shop, mine: "Shop\n☐ tea\n☐ milk\n☐ bread", theirs: tick(3)), "Shop\n☑ tea\n☐ milk\n☐ bread")
        for line in 1...3 {
            let name = ["milk", "bread", "tea"][line - 1]
            XCTAssertEqual(
                merged(shop, mine: "Shop\n☐ tea\n☐ bread\n☐ milk", theirs: tick(line)),
                "Shop\n☐ tea\n☐ bread\n☐ milk".replacingOccurrences(of: "☐ \(name)", with: "☑ \(name)")
            )
        }
        // Cleared, with a space behind it, and with a line of the keyboard's own that says the same.
        XCTAssertEqual(merged("T\n☑ a\n☐ b\n☐ c", mine: "T\n☐ b\n☐ c\n☑ a", theirs: tick(1)), "T\n☐ b\n☐ c\n☐ a")
        XCTAssertEqual(merged("T\n☐ a\n☐ b\n☐ c", mine: "T\n☐ b\n☐ c\n☐ a ", theirs: tick(1)), "T\n☐ b\n☐ c\n☑ a ")
        XCTAssertEqual(
            merged(shop, mine: "Shop\n☐ bread\n☐ tea\n☐ milk", theirs: { tick(1)($0)?.adding("milk") }),
            "Shop\n☐ bread\n☐ tea\n☑ milk\n☐ milk"
        )
        // It is that line, and not one like it where it was, which is then free for another.
        XCTAssertEqual(
            merged(shop, mine: "Shop\n☐ oat milk\n☐ bread\n☐ tea\n☐ milk", theirs: tick(1)),
            "Shop\n☐ oat milk\n☐ bread\n☐ tea\n☑ milk"
        )
        // Ticked here already, no box any more, or gone.
        XCTAssertEqual(merged(shop, mine: "Shop\n☐ bread\n☐ tea\n☑ milk", theirs: tick(1)), "Shop\n☐ bread\n☐ tea\n☑ milk")
        XCTAssertEqual(merged(shop, mine: "Shop\n☐ bread\n☐ tea\n• milk", theirs: tick(1)), "Shop\n☐ bread\n☐ tea\n• milk")
        XCTAssertEqual(merged(shop, mine: "Shop\n☐ tea\n☐ bread", theirs: tick(1)), "Shop\n☐ tea\n☐ bread")
    }

    /// Of two lines that say the same, none is ticked on a guess, and never both.
    func testATickIsNotGivenToOneOfTwoThatWereMoved() {
        func tick(_ line: Int) -> (YapNote) -> YapNote? { { $0.ticking(YapNoteLine.lines(of: $0.text.noteUnits)[line]) } }
        let twice = "T\n☐ milk\n☐ milk\n☐ a\n☐ b\n☐ c", moved = "T\n☐ a\n☐ b\n☐ c\n☐ milk\n☐ milk"
        XCTAssertEqual(merged(twice, mine: moved, theirs: tick(1)), moved)
        XCTAssertEqual(merged(twice, mine: moved, theirs: tick(2)), moved)
        XCTAssertEqual(merged("T\n☐ milk\n☐ a\n☐ b\n☐ c", mine: moved, theirs: tick(1)), moved, "one became two")
        // The others go on being followed.
        XCTAssertEqual(merged(twice, mine: moved, theirs: tick(4)), "T\n☐ a\n☑ b\n☐ c\n☐ milk\n☐ milk")
        // Where they stayed they are told apart by their place.
        XCTAssertEqual(
            merged("T\n☐ milk\n☐ a\n☐ milk", mine: "T\n☐ milk\n☐ a\n☐ milk\n☐ b", theirs: tick(3)),
            "T\n☐ milk\n☐ a\n☑ milk\n☐ b"
        )
    }

    /// Nor is one that is only like them, where the line was.
    func testATickThatCouldBeForTwoIsNotGivenToOneThatIsLikeThem() {
        func tick(_ line: Int) -> (YapNote) -> YapNote? { { $0.ticking(YapNoteLine.lines(of: $0.text.noteUnits)[line]) } }
        let shop = "Shop\n☐ milk\n☐ bread\n☐ tea", mine = "Shop\n☐ oat milk\n☐ bread\n☐ tea\n☐ milk\n☐ milk"
        XCTAssertEqual(merged(shop, mine: mine, theirs: tick(1)), mine)
        XCTAssertEqual(merged(shop, mine: mine, theirs: tick(2)), mine.replacingOccurrences(of: "☐ bread", with: "☑ bread"))
        XCTAssertEqual(
            merged(shop, mine: mine, theirs: { tick(1)($0)?.adding("jam") }), mine + "\n☐ jam", "what was added is not lost with it"
        )
        // Two that said the same before, both gone, or one of them.
        let twice = "Shop\n☐ milk\n☐ milk\n☐ bread"
        for line in 1...2 {
            for mine in ["Shop\n☐ oat milk\n☐ bread\n☐ milk\n☐ milk", "Shop\n☐ oat milk\n☐ bread\n☐ milk", "Shop\n☐ oat milk\n☐ bread"] {
                XCTAssertEqual(merged(twice, mine: mine, theirs: tick(line))?.contains("☑ oat milk"), false, "\(line): \(mine)")
            }
            for mine in ["Shop\n☐ oat milk\n☐ milk\n☐ bread", "Shop\n☐ milk\n☐ oat milk\n☐ bread"] {
                XCTAssertEqual(merged(twice, mine: mine, theirs: tick(line))?.contains("☑ oat milk"), false, "\(line): \(mine)")
            }
        }
        // Moved, and a box no more.
        let plain = "Shop\n☐ oat milk\n☐ bread\n☐ tea\n• milk"
        XCTAssertEqual(merged(shop, mine: plain, theirs: tick(1)), plain)
        // What another line said is that line, though it is like this one.
        let two = "Shop\n☐ milk\n☐ bread\n☐ oat milk", swapped = "Shop\n☐ oat milk\n☐ oat milk\n☐ bread"
        XCTAssertEqual(merged(two, mine: swapped, theirs: tick(1)), swapped)
        // One line, changed where it stands, is still found.
        XCTAssertEqual(
            merged(shop, mine: "Shop\n☐ oat milk\n☐ bread\n☐ tea", theirs: tick(1)), "Shop\n☑ oat milk\n☐ bread\n☐ tea"
        )
    }

    /// A changed line is the one that is closest, and not the first that is like it.
    func testATickGoesToTheClosestLineAndNotToOneThatIsAnothers() {
        func tick(_ line: Int) -> (YapNote) -> YapNote? { { $0.ticking(YapNoteLine.lines(of: $0.text.noteUnits)[line]) } }
        let shop = "Shop\n☐ milk\n☐ milk\n☐ oat milk", mine = "Shop\n☐ skim milk\n☐ whole milk\n☐ oat milk (large)"
        XCTAssertEqual(merged(shop, mine: mine, theirs: tick(3)), "Shop\n☐ skim milk\n☐ whole milk\n☑ oat milk (large)")
        for line in 1...2 { XCTAssertEqual(merged(shop, mine: mine, theirs: tick(line)), mine, "either of the two") }
        let turned = "Shop\n☐ oat milk (large)\n☐ whole milk\n☐ skim milk"
        XCTAssertEqual(merged(shop, mine: turned, theirs: tick(3)), "Shop\n☑ oat milk (large)\n☐ whole milk\n☐ skim milk")

        // Oat milk was deleted, and what is like it was made of milk.
        for (base, line) in [
            ("Shop\n☐ milk\n☐ oat milk", 2), ("Shop\n☐ oat milk\n☐ milk", 1), ("Shop\n☐ milk\n☐ milk\n☐ oat milk", 3),
            ("Shop\n☐ milk \n☐ oat milk", 2), ("Shop\n• milk\n☐ oat milk", 2)
        ] {
            for mine in ["Shop\n☐ skim milk", "Shop\n☐ semi-skimmed milk", "Shop\n☐ skim milk\n☐ whole milk"] {
                XCTAssertEqual(merged(base, mine: mine, theirs: tick(line)), mine, base)
            }
        }
        let two = "Shop\n☐ milk\n☐ oat milk"
        XCTAssertEqual(merged(two, mine: "Shop\n☐ skim milk", theirs: tick(1)), "Shop\n☑ skim milk")
        // Or it has no box any more, and another one was added.
        let plain = "Shop\n☐ skim milk\n• oat milk (large)"
        XCTAssertEqual(merged("Shop\n☐ oat milk", mine: plain, theirs: tick(1)), plain)
        // Two that are as close: none on a guess.
        let both = "Shop\n☐ oat milk\n☐ almond milk"
        XCTAssertEqual(merged("Shop\n☐ milk", mine: both, theirs: tick(1)), both)

        // Each finds its own, in whatever order they are now.
        for mine in ["T\n☐ call Anne\n☐ call Rob", "T\n☐ call Rob\n☐ call Anne"] {
            for (line, name) in [(1, "Anne"), (2, "Rob")] {
                XCTAssertEqual(
                    merged("T\n☐ call Anna\n☐ call Bob", mine: mine, theirs: tick(line)),
                    mine.replacingOccurrences(of: "☐ call \(name)", with: "☑ call \(name)")
                )
            }
        }
        // The title is not one of them, though it is like them and was changed too.
        XCTAssertEqual(merged("milk\n☐ milk", mine: "milk run\n☐ oat milk", theirs: tick(1)), "milk run\n☑ oat milk")
    }

    func testWhatIsWrittenHereKeepsItsLooksAndIsNoOlder() throws {
        let old = YapNote(text: "T\nbold", marks: [YapNoteMark(.title, 0, 1), YapNoteMark(.bold, 2, 6)], isTitled: true, createdAtMillis: 1)
        let stored = try XCTUnwrap(old.adding("theirs", now: 40))
        var mine = old
        mine.text = "T\nso bold"
        mine.marks = [YapNoteMark(.title, 0, 1), YapNoteMark(.bold, 5, 9)]
        mine.isPinned = true
        mine.updatedAtMillis = 30
        let both = try XCTUnwrap(YapNoteChange.put(mine, base: old).result(over: stored))
        XCTAssertEqual(both.text, "T\nso bold\ntheirs")
        XCTAssertEqual(both.marks, mine.marks)
        XCTAssertTrue(both.isPinned)
        XCTAssertEqual(both.updatedAtMillis, 40)
    }

    func testWhateverBothDoNoLineIsLostAndNoneComesTwice() {
        var random = SystemRandomNumberGenerator()
        func plain(_ line: String) -> String { line.replacingOccurrences(of: "☑", with: "☐") }
        for round in 0..<2_000 {
            let base = ["Title"] + (0..<Int.random(in: 0...6, using: &random)).map { index in
                [["☐ ", "☑ ", "• ", ""].randomElement(using: &random)!, "\(index) word\(index) end\(index)"].joined()
            }
            let old = note(base.count == 1 ? "Title\n" : base.joined(separator: "\n"))
            var mine = base.count == 1 ? ["Title", ""] : base
            for step in 0..<Int.random(in: 1...4, using: &random) {
                let place = Int.random(in: 1..<max(mine.count, 2), using: &random)
                switch Int.random(in: 0..<5, using: &random) {
                case 4: mine.insert(mine.remove(at: place), at: Int.random(in: 1..<mine.count + 1, using: &random))
                case 0 where mine.count > 2: mine.remove(at: place)
                case 1 where mine[place].hasPrefix("☐"): mine[place] = "☑" + mine[place].dropFirst()
                case 2 where !mine[place].isEmpty: mine[place] += " more\(step)"
                default: mine.insert("☐ mine\(step)", at: place)
                }
            }
            var theirs = old, added: [String] = [], ticked: [String] = []
            for step in 0..<Int.random(in: 1...4, using: &random) {
                if Bool.random(using: &random) {
                    theirs = theirs.adding("theirs\(step)")!
                    added.append("theirs\(step)")
                } else if let box = YapNoteCard(theirs).lines.filter({ $0.list == .todo }).randomElement(using: &random) {
                    theirs = theirs.ticking(box)!
                    ticked.append(box.raw)
                }
            }
            let here = YapNote(id: old.id, text: mine.joined(separator: "\n"), isTitled: true, createdAtMillis: 1)
            let text = YapNoteChange.put(here, base: old).result(over: theirs)!.text
            let lines = text.components(separatedBy: "\n")
            let story = "\(round): \(old.text.debugDescription) | \(here.text.debugDescription) | \(theirs.text.debugDescription) > \(text.debugDescription)"
            for word in added { XCTAssertEqual(lines.filter { $0.hasSuffix(word) }.count, 1, story) }
            let rest = lines.filter { line in !added.contains { line.hasSuffix($0) } && !line.isEmpty }
            XCTAssertEqual(rest.map(plain), mine.filter { !$0.isEmpty }.map(plain), story)
            for line in ticked where mine.contains(line) { XCTAssertTrue(lines.contains("☑" + line.dropFirst()), story) }
            for line in mine where line.hasPrefix("☑") { XCTAssertTrue(lines.contains(line), story) }
        }
    }

    /// Yap has the note open, the keyboard writes in it, and Yap saves before it has read that.
    func testAnOpenPageDoesNotWriteOverTheKeyboard() throws {
        let list = note("Shop\n☐ milk\n☐ eggs")
        try notes.save([.put(list)])
        let writer = YapNotesWriter(store: notes)
        var desk = YapNotesDesk { 50 }
        desk.unseal(try writer.load())
        _ = desk.editing(list.id)
        func type(_ text: String) {
            desk.edit(list.id) { $0.append(text) }
            desk.keep(list.id)
        }
        type("bread")
        let milk = YapNoteCard(list).lines[1]
        try notes.change([(list.id, { $0.ticking(milk, now: 20)?.adding("tea", now: 21) })])
        XCTAssertNil(writer.saveNow(desk.takeChanges()))
        XCTAssertEqual(try notes.load().map(\.text), ["Shop\n☑ milk\n☐ eggs\n☐ bread\n☐ tea"])

        // Again, with the page still as it was: nothing is lost, and nothing comes twice.
        type("jam")
        XCTAssertNil(writer.saveNow(desk.takeChanges()))
        let text = try XCTUnwrap(notes.load().first?.text)
        XCTAssertEqual(text, "Shop\n☑ milk\n☐ eggs\n☐ bread\n☐ jam\n☐ tea")

        // The page follows, and from then on a line that is deleted there is deleted.
        XCTAssertEqual(desk.refresh(try writer.load()), [list.id])
        XCTAssertEqual(desk.editing(list.id)?.text, text)
        desk.edit(list.id) { $0.input(YapNoteEdit(text.utf16.count - 6, text.utf16.count, "")) }
        desk.keep(list.id)
        XCTAssertNil(writer.saveNow(desk.takeChanges()))
        XCTAssertEqual(try notes.load().map(\.text), ["Shop\n☑ milk\n☐ eggs\n☐ bread\n☐ jam"])
    }

    /// The same when Yap could not save at first.
    func testWhatWaitsIsWrittenOverNothingEither() throws {
        let one = note("one\n")
        try notes.save([.put(one)])
        let writer = YapNotesWriter(store: notes)
        var desk = YapNotesDesk { 50 }
        desk.unseal(try writer.load())
        _ = desk.editing(one.id)
        setLock(true)
        for text in ["a", "b"] {
            desk.edit(one.id) { $0.append(text) }
            desk.keep(one.id)
            XCTAssertEqual(writer.saveNow(desk.takeChanges()), .privacyLocked)
        }
        setLock(false)
        try notes.change([(one.id, { $0.adding("theirs") })])
        XCTAssertEqual(try writer.load().map(\.text), ["one\na\nb\ntheirs"])
        XCTAssertEqual(try notes.load().map(\.text), ["one\na\nb\ntheirs"])
    }

    func testANoteIsNotThrownAwayWithALineNobodySaw() throws {
        let one = note("one\n☐ a"), two = note("two\n☐ a")
        try notes.save([.put(one), .put(two)])
        let writer = YapNotesWriter(store: notes)
        var desk = YapNotesDesk { 50 }
        desk.unseal(try writer.load())
        try notes.change([
            (one.id, { $0.adding("b") }), (two.id, { $0.ticking(YapNoteCard($0).lines[1]) })
        ])
        let removed = try XCTUnwrap(desk.remove(one.id))
        desk.remove(two.id)
        XCTAssertNil(writer.saveNow(desk.takeChanges()))
        XCTAssertEqual(try notes.load().map(\.text), ["one\n☐ a\n☐ b"], "a tick alone does not keep one")
        desk.refresh(try writer.load())
        desk.putBack(removed)
        XCTAssertEqual(desk.find(one.id)?.text, "one\n☐ a\n☐ b")
        XCTAssertFalse(desk.hasChanges)
    }

    func testTheKeyboardAndYapWritingAtOnceLoseNothing() throws {
        let one = note("one\n")
        try notes.save([.put(one)])
        let writer = YapNotesWriter(store: notes), store = notes
        var desk = YapNotesDesk { 50 }
        desk.unseal(try writer.load())
        _ = desk.editing(one.id)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            for index in 0..<20 { _ = try? store.change([(one.id, { $0.adding("k\(index)") })]) }
            done.signal()
        }
        for index in 0..<20 {
            desk.edit(one.id) { $0.append("y\(index)") }
            desk.keep(one.id)
            XCTAssertNil(writer.saveNow(desk.takeChanges()))
            if index % 5 == 4 { desk.refresh(try writer.load()) }
        }
        done.wait()
        let lines = try XCTUnwrap(notes.load().first).text.components(separatedBy: "\n")
        XCTAssertEqual(lines.sorted(), (["one"] + (0..<20).flatMap { ["k\($0)", "y\($0)"] }).sorted())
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
        let taken = try XCTUnwrap(deliver.range(of: "if let speech = context.keyboardNote {"))
        for later in ["store.appendDictation(item)", "finalText: delivered", "copyAutomatically("] {
            XCTAssertLessThan(taken.lowerBound, try XCTUnwrap(deliver.range(of: later), later).lowerBound, later)
        }
        let written = try function("private func deliverToKeyboardNote(", in: app)
        for word in ["finalText", "appendDictation", "copyAutomatically", "requestAutoSync"] {
            XCTAssertFalse(written.contains(word), word)
        }
        // Into the file, which asks the lock, and never onto the desk: that is saved as it is sealed.
        let model = try source("Yap/Services/YapNotesModel.swift")
        let add = try function("func add(_ text: String", in: model)
        XCTAssertTrue(try function("func listen(for", in: model).contains("isPrivacyLocked ? nil : writer.listen(for: id, asDraft: isDraft)"))
        XCTAssertTrue(add.contains("guard !isPrivacyLocked else { return .privacyLocked }"))
        XCTAssertTrue(add.contains("writer.add(text, for: speech)"))
        XCTAssertFalse(add.contains("desk."))
        XCTAssertEqual(model.components(separatedBy: "writer.seal(").count - 1, 1)
        XCTAssertTrue(try function("func setPrivacyLocked(", in: model).contains("writer.seal(changes)"))
        XCTAssertTrue(try function("func setPrivacyLocked(", in: model).contains("writer.unseal()"))
        XCTAssertTrue(app.contains("let isForNote = note != nil || keyboardNote != nil\n"))
        XCTAssertTrue(try function("private func applyPrivacyLockEffects(", in: app).contains("cancelKeyboardNoteDictation()"))
        // Every one that is being cleaned up, and not only the last. One that gets through all the
        // same has begun before the lock, which the writer knows (`YapNoteSpeech`).
        let finish = try function("private func finishDictation(", in: app)
        XCTAssertTrue(finish.contains("if context.keyboardNote != nil { keyboardNoteTasks[id] = task }"))
        XCTAssertTrue(finish.contains("self.keyboardNoteTasks[id] = nil"))
        XCTAssertTrue(try function("private func cancelKeyboardNoteDictation()", in: app)
            .contains("keyboardNoteTasks.values.forEach { $0.cancel() }"))
        XCTAssertTrue(app.contains("let speech = command.noteID.flatMap { notes.listen(for: $0, asDraft: command.isDraft == true) }"))
        XCTAssertTrue(app.contains("keyboardNote: speech\n"))
        XCTAssertTrue(app.contains("observe(.notesChanged) { $0.notes.refresh() }"))
        XCTAssertTrue(try function("func sceneDidBecomeActive()", in: app).contains("notes.refresh()"))
    }
}
