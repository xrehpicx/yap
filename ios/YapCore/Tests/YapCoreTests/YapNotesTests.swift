import Foundation
import XCTest
@testable import YapCore

// Yap Notes. The first two parts are Android's `NoteTextTest.kt` and `NoteEditingTest.kt`, test
// for test, so that a note behaves the same on both phones. After them: Privacy Lock, the desk,
// the file, dictation, the papers, and what the app may do with any of it.

final class YapNotesTests: XCTestCase {
    private func bold(_ start: Int, _ end: Int) -> [YapNoteMark] { [YapNoteMark(.bold, start, end)] }

    // "one TWO three", with TWO in bold
    private var two: [YapNoteMark] { bold(4, 7) }

    private func make(_ text: String, _ edits: [YapNoteEdit]) -> String {
        var units = Array(text.utf16)
        for edit in edits { units.replaceSubrange(edit.start..<edit.end, with: Array(edit.text.utf16)) }
        return String(decoding: units, as: UTF16.self)
    }

    // MARK: - Text (NoteTextTest.kt)

    func testFormattingStaysOnItsWords() {
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(0, 0, "a ")), bold(6, 9), "typed before")
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(9, 9, "xx")), two, "typed after")
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(5, 5, "xx")), bold(4, 9), "typed inside")
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(7, 7, "x")), bold(4, 8), "carries on at its end")
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(4, 4, "x")), bold(5, 8), "doesn't creep in from the front")
    }

    func testDeletingShrinksIt() {
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(6, 7, "")), bold(4, 6))
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(2, 5, "")), bold(2, 4), "its start and what's before it")
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(5, 10, "")), bold(4, 5), "its end and what's after it")
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(3, 8, "")), [])
    }

    func testAutocorrectKeepsTheLook() {
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(4, 7, "tooth")), bold(4, 9))
        XCTAssertEqual(YapNoteText.after(bold(2, 4), YapNoteEdit(4, 8, "x"), typing: []), bold(2, 4), "only part was bold")
    }

    func testWhatYouSwitchOnIsWhatYouType() {
        XCTAssertEqual(YapNoteText.after([], YapNoteEdit(3, 3, "hi"), typing: [.italic]), [YapNoteMark(.italic, 3, 5)])
        XCTAssertEqual(
            YapNoteText.after([], YapNoteEdit(3, 3, " hi"), typing: [.italic]), [YapNoteMark(.italic, 4, 6)],
            "not the space a swipe puts first"
        )
        XCTAssertEqual(YapNoteText.after(two, YapNoteEdit(7, 7, "x"), typing: []), two, "switched off at the end of bold")
        XCTAssertEqual(
            YapNoteText.after(two, YapNoteEdit(5, 5, "x"), typing: []), bold(4, 5) + bold(6, 8),
            "switched off in the middle"
        )
    }

    func testTogglingFillsGapsAndThenClears() {
        XCTAssertEqual(YapNoteText.toggle(bold(0, 3) + bold(5, 8), .bold, 0, 8), bold(0, 8))
        XCTAssertEqual(YapNoteText.toggle(bold(0, 8), .bold, 0, 8), [])
        XCTAssertEqual(YapNoteText.toggle(bold(0, 8), .bold, 2, 4), bold(0, 2) + bold(4, 8))
        XCTAssertEqual(
            YapNoteText.toggle(two + [YapNoteMark(.highlight, 4, 7)], .bold, 4, 7), [YapNoteMark(.highlight, 4, 7)],
            "other styles are left alone"
        )
    }

    func testKnowsWhatIsOnAtTheCursor() {
        let text = "Plan\nbuy milk"
        let marks = [YapNoteMark(.title, 0, 4), YapNoteMark(.bold, 9, 13)]
        XCTAssertEqual(YapNoteText.styles(in: text, marks, 2, 2), [.title])
        XCTAssertEqual(YapNoteText.styles(in: text, marks, 0, 0), [.title])
        XCTAssertEqual(YapNoteText.styles(in: text, marks, 9, 9), [])
        XCTAssertEqual(YapNoteText.styles(in: text, marks, 13, 13), [.bold])
        XCTAssertEqual(YapNoteText.styles(in: text, marks, 5, 13), [])
        XCTAssertEqual(YapNoteText.styles(in: text, marks, 10, 12), [.bold])
    }

    func testATitleIsOneLine() {
        let title = [YapNoteMark(.title, 0, 4)]
        // Return at the end of a title: what follows is ordinary.
        let typed = YapNoteText.after(title, YapNoteEdit(4, 4, "\nnext"))
        XCTAssertEqual(YapNoteText.settle("Plan\nnext", typed), title)
        // Typing on a title, or joining a line to it, takes all of the line.
        XCTAssertEqual(YapNoteText.settle("Plan next", title), [YapNoteMark(.title, 0, 9)])
        // Two heading lines are two marks, not one over the break.
        XCTAssertEqual(YapNoteText.settle("a\nb", [YapNoteMark(.heading, 0, 3)]).count, 2)
        XCTAssertEqual(
            YapNoteText.settle("abc", [YapNoteMark(.title, 0, 1), YapNoteMark(.heading, 1, 3)]),
            [YapNoteMark(.title, 0, 3)], "one look for a line"
        )
    }

    func testListsGoOnAndLetYouOut() {
        func enter(_ before: String) -> String {
            let text = before + "\n"
            return make(text, [YapNoteText.afterBreak(text, before.utf16.count)].compactMap { $0 })
        }
        XCTAssertEqual(enter("• milk"), "• milk\n• ")
        XCTAssertEqual(enter("☑ done\n☐ "), "☑ done\n")
        XCTAssertEqual(enter("☑ done"), "☑ done\n☐ ")
        XCTAssertEqual(enter("1. a\n2. b"), "1. a\n2. b\n3. ")
        XCTAssertEqual(enter("• milk\n• "), "• milk\n", "nothing in it: out of the list")
        XCTAssertNil(YapNoteText.afterBreak("plain\n", 5))
        XCTAssertNil(YapNoteText.afterBreak("\n• milk", 0), "before the item")
    }

    func testNumbersStayInOrder() {
        let text = "1. a\n2. new\n2. b\n3. c\nend\n7. other"
        XCTAssertEqual(make(text, YapNoteText.renumber(text, 6)), "1. a\n2. new\n3. b\n4. c\nend\n7. other")
        XCTAssertEqual(YapNoteText.renumber("plain\n1. a", 0), [])
    }

    func testLinesBecomeListsAndBack() {
        let text = "milk\neggs\nbread"
        func list(_ from: String, _ kind: YapNoteList, _ start: Int = 0, _ end: Int? = nil) -> String {
            make(from, YapNoteText.setList(from, start, end ?? from.utf16.count, kind))
        }
        let bullets = list(text, .bullet)
        XCTAssertEqual(bullets, "• milk\n• eggs\n• bread")
        XCTAssertEqual(list(bullets, .number), "1. milk\n2. eggs\n3. bread")
        XCTAssertEqual(list(bullets, .bullet), text, "off again")
        XCTAssertEqual(list(text, .todo, 6, 6), "milk\n☐ eggs\nbread", "only the line the cursor's on")
        XCTAssertEqual(list("☑ milk\neggs", .todo), "☑ milk\n☐ eggs", "ticks survive")
        XCTAssertEqual(list("☑ milk", .todo), "milk")
        XCTAssertEqual(list("", .bullet), "• ", "an empty note")
    }

    func testShortcutsWork() {
        func type(_ text: String) -> (String, YapNoteStyle?)? {
            YapNoteText.shortcut(text, text.utf16.count).map { (make(text, [$0.edit]), $0.style) }
        }
        for (typed, text, style) in [
            ("- ", "• ", nil), ("* ", "• ", nil), ("a\n[] ", "a\n☐ ", nil), ("[ ] ", "☐ ", nil),
            ("# ", "", .title), ("a\n## ", "a\n", .heading),
        ] as [(String, String, YapNoteStyle?)] {
            XCTAssertEqual(type(typed)?.0, text, typed)
            XCTAssertEqual(type(typed)?.1, style, typed)
        }
        XCTAssertNil(type("a - "))
        XCTAssertNil(type("-"))
    }

    func testSaysWhatANoteIsAbout() {
        XCTAssertEqual(YapNoteText.title("\n  \n☐ milk\n☐ eggs"), "milk")
        XCTAssertEqual(YapNoteText.title("• \n"), "")
        let progress = YapNoteText.progress("☑ a\n☐ b\ntext\n☐ c")
        XCTAssertEqual(progress?.done, 1)
        XCTAssertEqual(progress?.all, 3)
        XCTAssertNil(YapNoteText.progress("• a"))
    }

    func testAPrefixIsOnlyAtItsOwnPlace() {
        XCTAssertEqual(YapNoteText.prefix("123. a", 0), YapNotePrefix(kind: .number, length: 5, number: 123))
        for text in ["1234. a", "1.a", "1", "•milk", "☐", "", ". a", "٣. a"] {
            XCTAssertNil(YapNoteText.prefix(text, 0), text)
        }
        // Past the end, and in an emoji.
        XCTAssertNil(YapNoteText.prefix("• ", 5))
        XCTAssertNil(YapNoteText.prefix("👩‍👧 a", 1))
    }

    func testRunsCoverAllOfItOnce() {
        let text = "Trip\n☑ pack bags\n1. go"
        let marks = [YapNoteMark(.title, 0, 4), YapNoteMark(.bold, 7, 11), YapNoteMark(.underline, 9, 16)]
        let runs = YapNoteText.runs(text, marks, isTitled: true)
        XCTAssertEqual(runs.first?.start, 0)
        XCTAssertEqual(runs.last?.end, text.utf16.count)
        for (one, next) in zip(runs, runs.dropFirst()) { XCTAssertEqual(one.end, next.start) }
        func run(_ place: Int) -> YapNoteRun? { runs.first { $0.start <= place && place < $0.end } }
        XCTAssertEqual(run(4)?.styles, [.title], "its line is as tall before there is a title on it")
        XCTAssertEqual(run(5)?.part, .box(done: true))
        XCTAssertEqual(run(7)?.part, .doneText)
        XCTAssertEqual(run(7)?.styles, [.bold])
        XCTAssertEqual(run(9)?.styles, [.bold, .underline])
        XCTAssertEqual(run(16)?.part, .text, "the line break")
        XCTAssertEqual(run(17)?.part, .marker)
        XCTAssertEqual(run(20)?.part, .text)
        XCTAssertEqual(YapNoteText.runs("", []), [])
    }

    // MARK: - Editing (NoteEditingTest.kt)

    /// A clock that stands still unless it is moved.
    private final class Clock: @unchecked Sendable {
        var now: Int64 = 1_000_000
    }

    /// A note under the fingers. Most of these are about the words under the title, so places
    /// are counted from where those start.
    private struct Pad {
        var editing: YapNoteEditing
        let clock: Clock

        var body: Int { (editing.units.firstIndex(of: 0x0A) ?? 0) + 1 }
        var cursor: Int { editing.selection.start - body }
        var title: String { String(decoding: editing.units[..<(body - 1)], as: UTF16.self) }
        var written: String { String(decoding: editing.units[body...], as: UTF16.self) }

        func looks(_ style: YapNoteStyle) -> [String] {
            editing.marks.filter { $0.style == style }
                .map { String(decoding: editing.units[$0.start..<$0.end], as: UTF16.self) }
        }

        mutating func type(_ what: String) {
            for letter in what {
                clock.now += 50
                editing.input(YapNoteEdit(editing.selection.start, editing.selection.end, String(letter)))
            }
        }

        mutating func backspace(_ times: Int = 1) {
            for _ in 0..<times {
                let at = editing.selection.start
                editing.input(YapNoteEdit(at - 1, at, ""))
            }
        }

        mutating func select(_ start: Int, _ end: Int? = nil) {
            editing.select(YapNoteSelection(body + start, body + (end ?? start)))
        }

        mutating func swap(_ start: Int, _ end: Int, _ with: String) {
            let from = body
            editing.input(YapNoteEdit(from + start, from + end, with))
        }
    }

    private func pad(_ note: YapNote) -> Pad {
        let clock = Clock()
        return Pad(editing: YapNoteEditing(note) { clock.now }, clock: clock)
    }

    private func pad(_ text: String = "", _ marks: YapNoteMark...) -> Pad { pad(YapNote(text: text, marks: marks)) }

    func testAShoppingListTypesItself() {
        var note = pad()
        note.type("# Shopping\n[] milk\neggs\n\nbye")
        XCTAssertEqual(note.written, "Shopping\n☐ milk\n☐ eggs\nbye")
        XCTAssertEqual(note.looks(.title), ["Shopping"])
        XCTAssertNil(note.editing.list)
    }

    func testNumbersCountThemselves() {
        var note = pad()
        note.type("1. one\nthree")
        note.select(6)
        note.type("\ntwo")
        XCTAssertEqual(note.written, "1. one\n2. two\n3. three")
        XCTAssertEqual(note.cursor, 13, "the cursor stays where you were typing")
    }

    func testBoldIsForWhatYouTypeNext() {
        var note = pad()
        note.type("so ")
        note.editing.toggle(.bold)
        XCTAssertTrue(note.editing.styles.contains(.bold))
        note.type("very")
        note.editing.toggle(.bold)
        XCTAssertFalse(note.editing.styles.contains(.bold))
        note.type(" good")
        XCTAssertEqual(note.written, "so very good")
        XCTAssertEqual(note.looks(.bold), ["very"])
    }

    /// Not on Android, where a space typed by itself used the choice up.
    func testAStyleChosenAfterAWordWaitsForTheNextOne() {
        var note = pad("so")
        note.editing.toggle(.bold)
        note.type(" ")
        XCTAssertTrue(note.editing.styles.contains(.bold))
        note.type("very good")
        XCTAssertEqual(note.looks(.bold), ["very good"])
        note.editing.toggle(.bold)
        note.type(" indeed")
        XCTAssertEqual(note.looks(.bold), ["very good"])
        // A new line is a new start.
        note.editing.toggle(.italic)
        note.type("\nplain")
        XCTAssertEqual(note.looks(.italic), [])
        XCTAssertEqual(note.written, "so very good indeed\nplain")
    }

    func testChoosingAStyleIsForgottenWhenYouGoElsewhere() {
        var note = pad("one two")
        note.editing.toggle(.bold)
        note.select(3)
        note.type("x")
        XCTAssertEqual(note.looks(.bold), [])
    }

    func testAutocorrectKeepsBold() {
        // The keyboard takes the word out and puts the right one in, as one edit.
        var note = pad("say teh ", YapNoteMark(.bold, 4, 7))
        note.swap(4, 7, "the")
        XCTAssertEqual(note.written, "say the ")
        XCTAssertEqual(note.looks(.bold), ["the"])
    }

    func testSelectedWordsChangeTogether() {
        var note = pad("one two three")
        note.select(4, 7)
        note.editing.toggle(.highlight)
        note.editing.toggle(.italic)
        XCTAssertEqual(note.editing.styles, [.italic, .highlight])
        XCTAssertEqual(note.looks(.highlight), ["two"])
        XCTAssertEqual(note.editing.swept, YapNoteMark(.highlight, 5, 8), "for the editor to sweep in")
        XCTAssertEqual(note.editing.sweepCount, 1)
        note.editing.toggle(.highlight)
        XCTAssertEqual(note.looks(.highlight), [])
        XCTAssertEqual(note.looks(.italic), ["two"])
        XCTAssertEqual(note.editing.sweepCount, 1)
    }

    func testATitleBeforeAnythingIsWritten() {
        var note = pad()
        note.editing.setLine(.title)
        XCTAssertTrue(note.editing.styles.contains(.title))
        note.type("Plan\nthen this")
        XCTAssertEqual(note.looks(.title), ["Plan"])
        note.select(2)
        note.editing.setLine(nil)
        XCTAssertEqual(note.looks(.title), [])
    }

    func testTickingLeavesTheCursorAlone() {
        var note = pad("☐ milk\n☐ eggs")
        note.select(6)
        XCTAssertTrue(note.editing.tick(at: note.body + 9))
        XCTAssertEqual(note.written, "☐ milk\n☑ eggs")
        XCTAssertEqual(note.cursor, 6)
        XCTAssertFalse(note.editing.tick(at: note.body + 7))
        XCTAssertEqual(note.written, "☐ milk\n☐ eggs")
        // A line with no box on it has nothing to tick.
        var plain = pad("milk")
        XCTAssertFalse(plain.editing.tick(at: plain.body))
        XCTAssertEqual(plain.written, "milk")
        XCTAssertFalse(plain.editing.canUndo)
    }

    func testListsMoveTheCursorWithTheWords() {
        var note = pad("milk\neggs")
        note.select(2)
        note.editing.setList(.bullet)
        XCTAssertEqual(note.written, "• milk\neggs")
        XCTAssertEqual(note.cursor, 4)
        note.editing.setList(.todo)
        XCTAssertEqual(note.written, "☐ milk\neggs")
        note.editing.setList(.todo)
        XCTAssertEqual(note.written, "milk\neggs")
        XCTAssertEqual(note.cursor, 2)
    }

    func testUndoTakesBackTextAndLooksTogether() {
        var note = pad("one two")
        note.select(0, 3)
        note.editing.toggle(.bold)
        note.editing.setList(.bullet)
        note.editing.undo()
        XCTAssertEqual(note.written, "one two")
        XCTAssertEqual(note.looks(.bold), ["one"])
        note.editing.undo()
        XCTAssertEqual(note.editing.marks, [])
        XCTAssertFalse(note.editing.canUndo)
        note.editing.redo()
        note.editing.redo()
        XCTAssertEqual(note.written, "• one two")
        XCTAssertEqual(note.looks(.bold), ["one"])
        XCTAssertFalse(note.editing.canRedo)
    }

    func testUndoGoesByWordsNotLetters() {
        var note = pad()
        note.type("hello world")
        note.editing.undo()
        XCTAssertEqual(note.written, "hello")
        note.editing.undo()
        XCTAssertEqual(note.written, "")
        // A pause in the middle of a word is a place to come back to as well.
        note.type("hel")
        note.clock.now += 2_000
        note.type("lo")
        note.editing.undo()
        XCTAssertEqual(note.written, "hel")
    }

    func testUndoRemembersAHundredSteps() {
        var note = pad()
        for _ in 0..<130 { note.type(" ") }
        var steps = 0
        while note.editing.canUndo {
            note.editing.undo()
            steps += 1
        }
        XCTAssertEqual(steps, 100)
    }

    func testWhatYouSayIsOneThingToUndo() {
        var note = pad("list ")
        note.select(5)
        note.editing.toggle(.bold)
        let token = note.editing.beginDictation()
        for guess in ["call", "call the", "called a", "call the printer"] {
            XCTAssertTrue(note.editing.hear(guess, token: token))
        }
        note.editing.endDictation(token)
        XCTAssertEqual(note.written, "list call the printer")
        XCTAssertEqual(note.looks(.bold), ["call the printer"])
        note.type("s")
        note.editing.undo()
        XCTAssertEqual(note.written, "list call the printer")
        note.editing.undo()
        XCTAssertEqual(note.written, "list ")
        XCTAssertFalse(note.editing.canUndo)
    }

    func testWordsThatComeBackAreNotLeftSelected() {
        var note = pad("one two three")
        note.select(3, 7)
        note.swap(3, 7, "")
        note.editing.undo()
        XCTAssertEqual(note.written, "one two three")
        XCTAssertEqual(note.cursor, 7)
        XCTAssertTrue(note.editing.selection.isCursor)
        note.type("!")
        XCTAssertEqual(note.written, "one two! three")
    }

    func testDeletingAcrossLinesKeepsMarksInside() {
        var note = pad("Plan\nmilk\neggs", YapNoteMark(.title, 0, 4), YapNoteMark(.bold, 5, 9))
        note.select(9)
        note.backspace(6)
        XCTAssertEqual(note.written, "mil")
        XCTAssertEqual(note.looks(.bold), ["mil"])
        note.backspace(3)
        XCTAssertEqual(note.editing.marks, [YapNoteMark(.title, 0, 4)])
    }

    func testOnlyWritingMakesANoteNewer() {
        var note = pad(YapNote(text: "a", createdAtMillis: 1))
        note.editing.paper = 2
        note.editing.isPinned = true
        XCTAssertEqual(note.editing.current(now: 50).updatedAtMillis, 1)
        note.select(1)
        note.type("b")
        XCTAssertEqual(note.editing.current(now: 60).updatedAtMillis, 60)
        XCTAssertEqual(note.editing.current(now: 70).updatedAtMillis, 60, "nothing changed since")
    }

    func testTheSpaceBarMovesTheCursor() {
        var note = pad("abc")
        note.editing.moveCursor(-2)
        XCTAssertEqual(note.cursor, 1)
        note.editing.moveCursor(-9)
        XCTAssertEqual(note.editing.selection.start, 0, "up into the title and no further")
        note.editing.moveCursor(9)
        XCTAssertEqual(note.cursor, 3)
    }

    // MARK: The title

    func testEveryNoteHasALineForItsTitle() {
        var clean = pad()
        XCTAssertEqual(clean.editing.text, "\n")
        XCTAssertEqual(clean.editing.selection, YapNoteSelection(1), "you write under it")
        XCTAssertTrue(clean.editing.titleIsEmpty && clean.editing.bodyIsEmpty)
        XCTAssertTrue(clean.editing.current().isBlank, "still nothing worth keeping")

        let old = pad("milk\neggs", YapNoteMark(.bold, 5, 9))
        XCTAssertEqual(old.title, "")
        XCTAssertEqual(old.written, "milk\neggs")
        XCTAssertEqual(old.looks(.bold), ["eggs"])
        XCTAssertEqual(pad("Plan\nmilk", YapNoteMark(.title, 0, 4)).title, "Plan", "one that already looked like a title is it")
        XCTAssertEqual(pad("Plan", YapNoteMark(.title, 0, 4)).title, "Plan")
    }

    func testOpeningAnOldNoteDoesNotMakeItNewer() {
        var note = pad(YapNote(text: "milk", createdAtMillis: 1))
        let opened = note.editing.current(now: 99)
        XCTAssertEqual(opened.updatedAtMillis, 1)
        var again = pad(opened)
        XCTAssertEqual(again.editing.current(), opened)
    }

    func testReturnGoesFromTheTitleToTheNote() {
        var note = pad()
        note.editing.startWithTitle()
        XCTAssertTrue(note.editing.styles.contains(.title))
        note.type("Trip\npack")
        XCTAssertEqual(note.title, "Trip")
        XCTAssertEqual(note.written, "pack")
        XCTAssertEqual(note.looks(.title), ["Trip"])
        XCTAssertFalse(note.editing.styles.contains(.title))
        note.editing.select(YapNoteSelection(4))
        note.type("\n")
        XCTAssertEqual(note.written, "pack", "no empty line for coming back to it")
        XCTAssertEqual(note.cursor, 0)
    }

    func testDeletingBackFromTheNoteGoesUpToTheTitle() {
        var note = pad("Trip\npack", YapNoteMark(.title, 0, 4))
        note.select(0)
        note.backspace()
        XCTAssertEqual(note.title, "Trip")
        XCTAssertEqual(note.written, "pack")
        XCTAssertEqual(note.editing.selection, YapNoteSelection(4), "at the end of it")
        note.backspace()
        XCTAssertEqual(note.title, "Tri")
    }

    func testTheTitleSurvivesLosingItsLine() {
        var note = pad("Trip\npack bags", YapNoteMark(.title, 0, 4))
        note.editing.input(YapNoteEdit(2, 9, ""), after: YapNoteSelection(2))
        XCTAssertEqual(note.title, "Tr")
        XCTAssertEqual(note.written, " bags")
        XCTAssertEqual(note.editing.selection, YapNoteSelection(2))
        XCTAssertEqual(note.looks(.title), ["Tr"])
        note.editing.input(YapNoteEdit(0, note.editing.units.count, "x"))
        XCTAssertEqual(note.editing.text, "x\n")
        note.editing.input(YapNoteEdit(0, 2, ""))
        XCTAssertEqual(note.editing.text, "\n")
        note.editing.undo()
        XCTAssertEqual(note.title, "x")
    }

    func testATitleBrokenInTwoGivesItsEndToTheNote() {
        var note = pad("Trip north\npack", YapNoteMark(.title, 0, 10))
        note.editing.select(YapNoteSelection(4))
        note.type("\n")
        XCTAssertEqual(note.title, "Trip")
        XCTAssertEqual(note.written, " north\npack")
        XCTAssertEqual(note.looks(.title), ["Trip"])
    }

    func testATitleIsNeverAList() {
        var note = pad()
        note.editing.startWithTitle()
        note.type("- Trip")
        XCTAssertEqual(note.title, "- Trip")
        note.editing.setList(.todo)
        note.type("bags")
        XCTAssertEqual(note.title, "- Trip")
        XCTAssertEqual(note.written, "☐ bags", "the list starts under it")
    }

    func testANoteToLookAtHasNoGaps() {
        XCTAssertEqual(YapNote(text: "\nmilk\n", isTitled: true).forShow().text, "milk")
        XCTAssertEqual(
            YapNote(text: "\nmilk", marks: [YapNoteMark(.bold, 1, 5)], isTitled: true).forShow().marks, bold(0, 4)
        )
        XCTAssertEqual(YapNote(text: "Trip\n", isTitled: true).forShow().text, "Trip")
        XCTAssertEqual(YapNote(text: "\n", isTitled: true).forShow().text, "")
        XCTAssertEqual(YapNote(text: "").forShow().text, "")
    }

    // MARK: - What A Text View Hands Over

    func testAnEditIsFoundByWhatChanged() {
        // The second of two equal letters, and the first.
        XCTAssertEqual(YapNoteEdit.between("helo", "hello", cursor: 3), YapNoteEdit(2, 2, "l"))
        XCTAssertEqual(YapNoteEdit.between("helo", "hello", cursor: 4), YapNoteEdit(3, 3, "l"))
        XCTAssertEqual(YapNoteEdit.between("say teh", "say the ", cursor: 8), YapNoteEdit(5, 7, "he "))
        XCTAssertEqual(YapNoteEdit.between("aaa", "aa", cursor: 1), YapNoteEdit(1, 2, ""))
        XCTAssertNil(YapNoteEdit.between("same", "same", cursor: 2))
        // What the keyboard said it would do, where that is what it did, and only there.
        let word = YapNoteEdit(4, 7, "the")
        XCTAssertEqual(YapNoteEdit.between("say teh", "say the", proposed: word), word)
        XCTAssertEqual(YapNoteEdit.between("say teh", "say it", proposed: word), YapNoteEdit(4, 7, "it"))
        XCTAssertEqual(YapNoteEdit.between("a", "ab", proposed: YapNoteEdit(5, 9, "b")), YapNoteEdit(1, 1, "b"))
        // Two emoji with the same first half: neither is cut in two.
        XCTAssertEqual(YapNoteEdit.between("😀", "😁"), YapNoteEdit(0, 2, "😁"))
    }

    func testEditsFoundThisWayMakeTheNewText() {
        let words = ["", "a", "ab", "ba", "aab", "abab", "bbb", "a😀b", "😁", "ab\nab"]
        for old in words {
            for new in words where old != new {
                for cursor in [nil] + (0...new.utf16.count).map(Optional.some) {
                    let edit = YapNoteEdit.between(old, new, cursor: cursor)
                    XCTAssertEqual(edit.map { make(old, [$0]) }, new, "\(old) → \(new) at \(cursor ?? -1)")
                }
            }
        }
    }

    func testPastedLinesEndTheWayANotesDo() {
        var note = pad()
        note.swap(0, 0, "a\r\nb\rc\u{2028}d\u{2029}e")
        XCTAssertEqual(note.written, "a\nb\nc\nd\ne")
        XCTAssertEqual(note.cursor, 9)
        // Nonsense from a keyboard is brought inside the text.
        note.editing.input(YapNoteEdit(-4, 900, "x"), after: YapNoteSelection(-1, 900))
        XCTAssertEqual(note.editing.text, "x\n")
    }

    // MARK: - Dictation

    func testADictationLandsOnlyInTheSessionItWasStartedFor() {
        var note = pad("one")
        let first = note.editing.beginDictation()
        XCTAssertTrue(note.editing.hear("two", token: first))
        XCTAssertEqual(note.written, "one two", "apart from the word before it")

        // Spoken into again: what the first still had to say is not this one's.
        let second = note.editing.beginDictation()
        XCTAssertFalse(note.editing.hear("two and a half", token: first))
        note.editing.endDictation(first)
        XCTAssertTrue(note.editing.isDictating(second), "an old one cannot end it either")
        XCTAssertTrue(note.editing.hear("three", token: second))
        XCTAssertEqual(note.written, "one two three")

        // The same note opened anew, and another note.
        note.editing.endDictation(second)
        XCTAssertFalse(note.editing.hear("late", token: second))
        var reopened = pad(note.editing.current())
        XCTAssertFalse(reopened.editing.hear("late", token: second))
        XCTAssertEqual(reopened.written, "one two three")
    }

    func testADictationKeepsItsPlaceWhileYouWrite() {
        var note = pad("ab cd")
        note.select(3)
        let token = note.editing.beginDictation()
        note.editing.hear("well", token: token)
        XCTAssertEqual(note.written, "ab well cd")
        // Before it, it moves along.
        note.swap(0, 2, "abc")
        note.editing.hear("well then", token: token)
        XCTAssertEqual(note.written, "abc well then cd")
        // Behind it, it stays.
        note.swap(14, 16, "e")
        note.editing.hear("well then so", token: token)
        XCTAssertEqual(note.written, "abc well then so e")
        // In the middle of it, it is over: the next guess would undo what was put right.
        note.swap(4, 8, "Well")
        XCTAssertFalse(note.editing.hear("well then so what", token: token))
        XCTAssertEqual(note.written, "abc Well then so e")
    }

    func testUndoWhileTalkingEndsTheDictation() {
        var note = pad("one")
        let token = note.editing.beginDictation()
        note.editing.hear("two", token: token)
        note.editing.undo()
        XCTAssertEqual(note.written, "one")
        XCTAssertFalse(note.editing.hear("two three", token: token))
        XCTAssertFalse(note.editing.isSpeaking)
    }

    func testADictationOverSelectedWordsAndInTheTitle() {
        var note = pad("call Ann now")
        note.select(5, 8)
        var token = note.editing.beginDictation()
        note.editing.hear("Bo", token: token)
        note.editing.hear("Bob", token: token)
        XCTAssertEqual(note.written, "call Bob now")
        // Nothing after all: what was guessed goes, and what was spoken over is back.
        note.editing.hear("", token: token)
        XCTAssertEqual(note.written, "call Ann now")

        var trip = pad()
        trip.editing.startWithTitle()
        token = trip.editing.beginDictation()
        trip.editing.hear("Trip", token: token)
        trip.editing.hear("Trip\nto Rome", token: token)
        trip.editing.hear("Trip\nto Rome.\n- a list", token: token)
        XCTAssertEqual(trip.title, "Trip")
        XCTAssertEqual(trip.looks(.title), ["Trip"])
        XCTAssertEqual(trip.written, "to Rome.\n- a list\n")
    }

    func testWhatANoteDoesByItselfMovesTheDictationAlong() {
        // "# " turns into a title and is gone, in front of a dictation that has heard nothing yet.
        var note = YapNoteEditing(YapNote(text: "\n#\nX", isTitled: true))
        var token = note.beginDictation()
        note.input(YapNoteEdit(2, 2, " "))
        XCTAssertEqual(note.text, "\n\nX")
        XCTAssertTrue(note.hear("hello", token: token))
        XCTAssertEqual(note.text, "\n\nX hello")
        XCTAssertTrue(note.hear("hello there", token: token))
        XCTAssertEqual(note.text, "\n\nX hello there")

        // And every other thing it does, with the words in the line under it.
        for (before, typed, after) in [
            ("-", " ", "• "), ("[]", " ", "☐ "), ("##", " ", ""), ("• a", "\n", "• a\n• "), ("• ", "\n", ""),
            ("9. a", "\n", "9. a\n10. "),
        ] {
            note = YapNoteEditing(YapNote(text: "\n\(before)\nX", isTitled: true))
            token = note.beginDictation()
            XCTAssertTrue(note.hear("one", token: token))
            let at = 1 + before.utf16.count
            note.input(YapNoteEdit(at, at, typed))
            XCTAssertTrue(note.hear("one two", token: token), before)
            XCTAssertEqual(note.text, "\n\(after)\nX one two", before)
        }

        // Numbers behind it that are counted on, and one it is in the middle of.
        note = YapNoteEditing(YapNote(text: "\n9. a\n10. b\nX", isTitled: true))
        token = note.beginDictation()
        note.input(YapNoteEdit(5, 5, "\n"))
        XCTAssertTrue(note.hear("one", token: token))
        XCTAssertEqual(note.text, "\n9. a\n10. \n11. b\nX one")

        // At the very place it is to write.
        note = YapNoteEditing(YapNote(text: "\n", isTitled: true))
        token = note.beginDictation()
        for letter in ["-", " "] { note.input(YapNoteEdit(note.selection.start, note.selection.start, letter)) }
        XCTAssertTrue(note.hear("milk", token: token))
        XCTAssertEqual(note.text, "\n• milk")
    }

    func testADictationNeverWritesPastTheEndWhateverIsTyped() {
        var random = SystemRandomNumberGenerator()
        let pieces = ["", "", "a", " ", "\n", "- ", "# ", "[] ", "1. ", "👩‍👧", "x\ny"]
        for _ in 0..<400 {
            var note = YapNoteEditing(YapNote(text: "T\n1. a\n2. b\n#\n- c\n☐ d", isTitled: true))
            var token = UUID()
            for _ in 0..<30 {
                let end = Int.random(in: 0...note.units.count, using: &random)
                switch Int.random(in: 0..<8, using: &random) {
                case 0: note.select(YapNoteSelection(Int.random(in: 0...end, using: &random), end))
                case 1: token = note.beginDictation()
                case 2, 3: note.hear(["", "one", "one two", "One.\nTwo"].randomElement(using: &random)!, token: token)
                case 4: note.setList([.bullet, .number, .todo].randomElement(using: &random)!)
                case 5: Bool.random(using: &random) ? note.undo() : note.redo()
                default:
                    note.input(YapNoteEdit(max(end - Int.random(in: 0...3, using: &random), 0), end, pieces.randomElement(using: &random)!))
                }
                XCTAssertTrue(note.units.contains(0x0A))
                XCTAssertLessThanOrEqual(note.selection.end, note.units.count)
                XCTAssertTrue(note.marks.allSatisfy { 0 <= $0.start && $0.start < $0.end && $0.end <= note.units.count })
            }
        }
    }

    func testNothingHeardLeavesWhatWasSelected() {
        var note = pad("call Ann now", YapNoteMark(.bold, 5, 8))
        note.select(5, 8)
        let before = note.editing.current()
        let isNew = !note.editing.canUndo
        var token = note.editing.beginDictation()
        XCTAssertTrue(note.editing.hear("", token: token))
        XCTAssertTrue(note.editing.hear("  \n", token: token))
        note.editing.endDictation(token)
        XCTAssertEqual(note.editing.current(), before, "nothing to save, either")
        XCTAssertEqual(note.editing.canUndo, !isNew)

        // Something was guessed at first. The words are back, looking as they did.
        token = note.editing.beginDictation()
        note.editing.hear("Bob", token: token)
        note.editing.hear("", token: token)
        XCTAssertEqual(note.editing.text, before.text)
        XCTAssertEqual(note.editing.marks, before.marks)
        // And again, now that it is there.
        XCTAssertTrue(note.editing.hear("Bobby", token: token))
        XCTAssertEqual(note.written, "call Bobby now")

        // With the end of the title in it.
        var titled = pad(YapNote(text: "ab\ncd\n", marks: [YapNoteMark(.title, 0, 2), YapNoteMark(.heading, 3, 5)], isTitled: true))
        titled.editing.select(YapNoteSelection(1, 4))
        let whole = titled.editing.current()
        token = titled.editing.beginDictation()
        titled.editing.hear("x", token: token)
        titled.editing.hear("x y", token: token)
        XCTAssertNotEqual(titled.editing.text, whole.text)
        titled.editing.hear("", token: token)
        XCTAssertEqual(titled.editing.text, whole.text)
        XCTAssertEqual(titled.editing.marks, whole.marks)
    }

    func testNothingHeardGivesTheTitleBackToTheLetter() {
        // Words with a line break of their own, over the title.
        var note = YapNoteEditing(YapNote(text: "T\nbody", isTitled: true))
        note.select(YapNoteSelection(0, 1))
        let whole = note.current()
        var token = note.beginDictation()
        XCTAssertTrue(note.hear("A\nB", token: token))
        XCTAssertEqual(note.text, "A\nB\nbody")
        XCTAssertTrue(note.hear("", token: token))
        XCTAssertEqual(note.text, "T\nbody")
        XCTAssertEqual(note.marks, whole.marks)

        // Over the end of the title: guesses with a line break and without, in any order.
        for guesses in [["A\nB"], ["A"], ["A", "A\nB"], ["A\nB", "A"], ["A", "A\nB", "A B", "A\nB\nC"]] {
            for (start, end) in [(0, 2), (0, 6), (1, 2), (1, 3), (0, 1), (2, 6), (1, 1)] {
                note = YapNoteEditing(YapNote(text: "T\nbody", marks: [YapNoteMark(.bold, 0, 1)], isTitled: true))
                note.select(YapNoteSelection(start, end))
                let whole = note.current()
                token = note.beginDictation()
                for guess in guesses { XCTAssertTrue(note.hear(guess, token: token)) }
                XCTAssertTrue(note.hear("", token: token))
                XCTAssertEqual(note.text, "T\nbody", "\(guesses) over \(start)..<\(end)")
                XCTAssertEqual(note.marks, whole.marks, "\(guesses) over \(start)..<\(end)")
            }
        }

        // Somebody wrote behind it meanwhile: that stays, and the title is as it was.
        for (start, end) in [(0, 1), (0, 2), (0, 4), (1, 4)] {
            for guess in ["A", "A\nB"] {
                note = YapNoteEditing(YapNote(text: "T\nbody", isTitled: true))
                note.select(YapNoteSelection(start, end))
                token = note.beginDictation()
                note.hear(guess, token: token)
                note.input(YapNoteEdit(note.units.count, note.units.count, "!"))
                XCTAssertTrue(note.hear("", token: token))
                XCTAssertEqual(note.text, "T\nbody!", "\(guess) over \(start)..<\(end)")
            }
        }
    }

    func testANoteThatOnlyLooksUntouchedIsNotPutBack() {
        // The same words again, by way of two edits that moved the dictation to the second "Y".
        var note = YapNoteEditing(YapNote(text: "X Y\nbody", isTitled: true))
        note.select(YapNoteSelection(0, 1))
        var token = note.beginDictation()
        XCTAssertTrue(note.hear("Y", token: token))
        XCTAssertEqual(note.text, "Y Y\nbody")
        let (text, marks) = (note.text, note.marks)
        note.input(YapNoteEdit(1, 3, ""))
        note.input(YapNoteEdit(0, 0, "Y "))
        XCTAssertEqual(note.text, text)
        XCTAssertEqual(note.marks, marks)
        XCTAssertTrue(note.hear("", token: token))
        XCTAssertEqual(note.text, "Y X\nbody")

        // Another guess after them does not make it untouched again.
        note = YapNoteEditing(YapNote(text: "X Y\nbody", isTitled: true))
        note.select(YapNoteSelection(0, 1))
        token = note.beginDictation()
        note.hear("Y", token: token)
        note.input(YapNoteEdit(1, 3, ""))
        note.input(YapNoteEdit(0, 0, "Y "))
        for guess in ["Y", "Z", "Y"] { XCTAssertTrue(note.hear(guess, token: token)) }
        XCTAssertTrue(note.hear("", token: token))
        XCTAssertEqual(note.text, "Y X\nbody")
    }

    func testTheTitlesLineBreakComesAndGoesWithTheGuesses() {
        var note = YapNoteEditing(YapNote(text: "ab\ncd\nef", isTitled: true))
        note.select(YapNoteSelection(1, 4))
        let token = note.beginDictation()
        for (guess, text) in [
            ("x", "a x\nd\nef"), ("x y", "a x y\nd\nef"), ("x\ny", "a x\ny d\nef"), ("x", "a x\nd\nef"),
        ] {
            XCTAssertTrue(note.hear(guess, token: token))
            XCTAssertEqual(note.text, text)
        }
        XCTAssertTrue(note.hear("", token: token))
        XCTAssertEqual(note.text, "ab\ncd\nef")
    }

    // MARK: - On Screen

    /// What a text view does: `screen` is left as it is while an input method is at it.
    private func commit(_ text: String, cursor: Int, on screen: inout YapNoteOnScreen, _ note: inout YapNoteEditing) {
        screen.take(text, selection: YapNoteSelection(cursor), into: &note)
        screen.show(note)
    }

    func testWordsHeardWhileAnInputMethodIsAtItAreKept() {
        // "にほん" is being put together at the end of the first line. It says "日本" when it is done.
        var note = YapNoteEditing(YapNote(text: "T\nab\ncd", isTitled: true))
        let token = note.beginDictation()
        var screen = YapNoteOnScreen(note)
        for heard in ["one", "one two", "One two."] {
            note.hear(heard, token: token)
            screen.follow(note)
        }
        XCTAssertTrue(screen.isBehind)
        XCTAssertEqual(YapNoteText.string(screen.units), "T\nab\ncd", "still what is there to compare with")
        commit("T\nab日本\ncd", cursor: 6, on: &screen, &note)
        XCTAssertEqual(note.text, "T\nab日本\ncd One two.")
        XCTAssertFalse(screen.isBehind)
        XCTAssertTrue(note.hear("One two. Three", token: token), "and it goes on")
        XCTAssertEqual(note.text, "T\nab日本\ncd One two. Three")

        // In the very place that is spoken into, and none of either is lost.
        note = YapNoteEditing(YapNote(text: "T\nab ", isTitled: true))
        let here = note.beginDictation()
        screen = YapNoteOnScreen(note)
        note.hear("one", token: here)
        screen.follow(note)
        commit("T\nab 日本", cursor: 7, on: &screen, &note)
        XCTAssertEqual(note.text, "T\nab one日本")
        XCTAssertTrue(note.hear("one two", token: here))
        XCTAssertEqual(note.text, "T\nab one two 日本")
    }

    func testWordsHeardThatAreThereAlreadyDoNotMoveWhatIsTyped() {
        // "b" is being typed over with "日本" while another "ab" is spoken behind it.
        var note = YapNoteEditing(YapNote(text: "T\nab", isTitled: true))
        let token = note.beginDictation()
        note.select(YapNoteSelection(3, 4))
        var screen = YapNoteOnScreen(note)
        note.hear("ab", token: token)
        XCTAssertEqual(note.text, "T\nab ab")
        screen.follow(note)
        commit("T\na日本", cursor: 5, on: &screen, &note)
        XCTAssertEqual(note.text, "T\na日本 ab")
        XCTAssertTrue(note.hear("ab ab", token: token))
        XCTAssertEqual(note.text, "T\na日本 ab ab")

        // Spoken in front of it. Several guesses at once, too: the screen need not see each.
        note = YapNoteEditing(YapNote(text: "T\nab ab", isTitled: true))
        note.select(YapNoteSelection(2))
        let front = note.beginDictation()
        screen = YapNoteOnScreen(note)
        for heard in ["ab", "ab ab", "ab"] { note.hear(heard, token: front) }
        screen.follow(note)
        XCTAssertEqual(note.text, "T\nab ab ab")
        commit("T\n日本 ab", cursor: 4, on: &screen, &note)
        XCTAssertEqual(note.text, "T\nab 日本 ab")
    }

    func testWordsTheScreenWasNotToldOfAreKept() {
        // Heard, and the input method is done before SwiftUI says so: nobody called `follow`.
        var note = YapNoteEditing(YapNote(text: "T\nab", isTitled: true))
        note.select(YapNoteSelection(2))
        let token = note.beginDictation()
        note.select(YapNoteSelection(3, 4))
        var screen = YapNoteOnScreen(note)
        note.hear("ab", token: token)
        XCTAssertEqual(note.text, "T\nab ab")
        XCTAssertFalse(screen.isBehind, "as far as it knows")
        commit("T\na日本", cursor: 5, on: &screen, &note)
        XCTAssertEqual(note.text, "T\nab a日本")
        XCTAssertEqual(note.selection, YapNoteSelection(8))
        XCTAssertTrue(note.hear("ab ab", token: token), "and it goes on")
        XCTAssertEqual(note.text, "T\nab ab a日本")
    }

    func testEveryLetterIsFoundAgainWhateverHappens() {
        var random = SystemRandomNumberGenerator()
        // Letters there is one of each of, so that each can be looked for.
        let letters = (0..<24).map { UInt16(0xE000 + $0) }
        let text = "T\n1. \(YapNoteText.string(letters[..<8]))\n2. \(YapNoteText.string(letters[8..<16]))\n☐ \(YapNoteText.string(letters[16...]))"
        for _ in 0..<300 {
            var note = YapNoteEditing(YapNote(text: text, isTitled: true))
            var token = UUID()
            func change() {
                let end = Int.random(in: 0...note.units.count, using: &random)
                switch Int.random(in: 0..<9, using: &random) {
                case 0: note.select(YapNoteSelection(max(end - Int.random(in: 0...4, using: &random), 0), end))
                case 1: token = note.beginDictation()
                case 2, 3: note.hear(["a", "a a", "a a a", "a\na"].randomElement(using: &random)!, token: token)
                case 4: note.setList([.bullet, .number, .todo].randomElement(using: &random)!)
                case 5: note.undo()
                case 6: note.redo()
                default:
                    let start = max(end - Int.random(in: 0...2, using: &random), 0)
                    note.input(YapNoteEdit(start, end, ["", "a", " ", "\n", "a a"].randomElement(using: &random)!))
                }
            }
            for _ in 0..<6 { change() }
            var screen = YapNoteOnScreen(note)
            let shown = note.units
            for _ in 0..<12 {
                change()
                if Bool.random(using: &random) { screen.follow(note) }
            }
            screen.follow(note)
            for (place, letter) in shown.enumerated() where letter >= 0xE000 {
                guard let now = note.units.firstIndex(of: letter) else { continue }
                XCTAssertEqual(screen.place(place, in: note), now)
            }
        }
    }

    func testMoreEditsThanAreRememberedLoseNothing() {
        var note = YapNoteEditing(YapNote(text: "T\nab", isTitled: true))
        let screen = YapNoteOnScreen(note)
        for _ in 0..<(YapNoteLog.most + 10) {
            note.input(YapNoteEdit(4, 4, "x"))
            note.input(YapNoteEdit(4, 5, ""))
        }
        note.input(YapNoteEdit(2, 2, "so "))
        var late = screen
        late.follow(note)
        commit("T\nab日本", cursor: 6, on: &late, &note)
        XCTAssertEqual(note.text, "T\nso ab日本")
        while note.canUndo { note.undo() }
        while note.canRedo { note.redo() }
        XCTAssertEqual(note.text, "T\nso ab日本")
    }

    func testButtonsPressedWhileAnInputMethodIsAtItAreKept() {
        var note = YapNoteEditing(YapNote(text: "T\nab", isTitled: true))
        var screen = YapNoteOnScreen(note)
        note.setList(.todo)
        screen.follow(note)
        commit("T\nab日本", cursor: 6, on: &screen, &note)
        XCTAssertEqual(note.text, "T\n☐ ab日本")
        XCTAssertEqual(note.selection, YapNoteSelection(8))

        // On an empty line the box comes first.
        note = YapNoteEditing(YapNote(text: "T\n", isTitled: true))
        screen = YapNoteOnScreen(note)
        note.setList(.bullet)
        screen.follow(note)
        commit("T\n日本", cursor: 4, on: &screen, &note)
        XCTAssertEqual(note.text, "T\n• 日本")

        // Undone, with the words that were being typed over gone.
        note = YapNoteEditing(YapNote(text: "T\n", isTitled: true))
        note.input(YapNoteEdit(2, 2, "abc"))
        screen = YapNoteOnScreen(note)
        note.undo()
        screen.follow(note)
        commit("T\na日本", cursor: 5, on: &screen, &note)
        XCTAssertEqual(note.text, "T\n日本")

        // Given up: nothing was typed, and what the button did stays.
        note.setList(.todo)
        screen = YapNoteOnScreen(note)
        note.setList(.bullet)
        screen.follow(note)
        commit(YapNoteText.string(screen.units), cursor: 4, on: &screen, &note)
        XCTAssertEqual(note.text, "T\n• 日本")
        XCTAssertFalse(screen.isBehind)
    }

    func testABoxIsTickedWhereItIsByNow() {
        var note = YapNoteEditing(YapNote(text: "T\nab\n☐ c", isTitled: true))
        var screen = YapNoteOnScreen(note)
        note.input(YapNoteEdit(2, 2, "longer "))
        // Nobody told the screen of it.
        XCTAssertEqual(screen.place(5, in: note), 12)
        screen.take("T\nab日\n☐ c", selection: YapNoteSelection(5), into: &note)
        XCTAssertEqual(note.text, "T\nlonger ab日\n☐ c")
        XCTAssertEqual(screen.place(5, in: note), 13)
        XCTAssertEqual(screen.place(1, in: note), 1)
    }

    func testThePageFollowsACursorThatMovedAndNoOther() {
        var note = YapNoteEditing(YapNote(text: "T\n☐ a\nb", isTitled: true))
        var screen = YapNoteOnScreen(note)
        XCTAssertFalse(screen.show(note), "nothing happened")
        // From outside the text view, as a dictation and the undo button are.
        let token = note.beginDictation()
        note.hear("words", token: token)
        screen.follow(note)
        XCTAssertTrue(screen.show(note))
        XCTAssertFalse(screen.show(note), "shown already")
        note.undo()
        screen.follow(note)
        XCTAssertTrue(screen.show(note))
        // A box far from the cursor.
        note.tick(at: 2)
        screen.follow(note)
        XCTAssertFalse(screen.show(note))
    }

    // MARK: - Privacy Lock

    private func desk(_ notes: [YapNote] = []) -> (YapNotesDesk, Clock) {
        let clock = Clock()
        var desk = YapNotesDesk { clock.now }
        desk.unseal(notes)
        return (desk, clock)
    }

    private func note(_ text: String, at millis: Int64 = 1, paper: Int = 0, isPinned: Bool = false) -> YapNote {
        YapNote(text: "\(text)\n", paper: paper, isTitled: true, isPinned: isPinned, createdAtMillis: millis)
    }

    func testASealedDeskShowsNothingTakesNothingAndSavesNothing() {
        let salary = note("Salary numbers")
        var (desk, clock) = desk([salary])
        XCTAssertNotNil(desk.editing(salary.id))
        clock.now += 10
        desk.edit(salary.id) { $0.input(YapNoteEdit(0, 0, "My ")) }

        // What was typed in the moment before the lock is handed over, to be saved first.
        let unsaved = desk.seal()
        guard case .put(let saved, let base)? = unsaved.first else { return XCTFail("nothing was handed over") }
        XCTAssertEqual(unsaved.count, 1)
        XCTAssertEqual(saved.id, salary.id)
        XCTAssertEqual(saved.text, "My Salary numbers\n")
        XCTAssertEqual(base, salary)

        XCTAssertTrue(desk.isSealed)
        XCTAssertEqual(desk.notes, [])
        XCTAssertEqual(desk.pages, [])
        XCTAssertNil(desk.find(salary.id))
        XCTAssertFalse(String(describing: desk).contains("Salary"), "nothing of it stays in memory here")

        // Nothing it is asked for has an effect, and nothing comes out of it to be saved.
        XCTAssertNil(desk.editing(salary.id))
        XCTAssertNil(desk.editing(desk.clean.id))
        XCTAssertNil(desk.edit(salary.id) { $0.input(YapNoteEdit(0, 0, "x")) })
        desk.keep(salary.id)
        desk.putAway(salary.id)
        desk.pin(salary.id)
        XCTAssertNil(desk.remove(salary.id))
        desk.putBack(salary)
        desk.clear()
        desk.lay()
        XCTAssertEqual(desk.notes, [])
        XCTAssertFalse(desk.hasChanges)
        XCTAssertEqual(desk.takeChanges(), [])
        XCTAssertEqual(desk.seal(), [], "sealed already")

        desk.unseal([saved])
        XCTAssertEqual(desk.notes, [saved])
        XCTAssertEqual(desk.editing(salary.id)?.text, "My Salary numbers\n")
    }

    func testADeskStartsSealed() {
        var desk = YapNotesDesk()
        XCTAssertTrue(desk.isSealed)
        XCTAssertNil(desk.editing(desk.clean.id))
    }

    func testANoteThatIsNotThereIsNotAnEmptyOne() {
        var (desk, _) = desk([note("a")])
        // An editor opened on nothing would be saved over a note of that id.
        XCTAssertNil(desk.editing(UUID()))
        XCTAssertEqual(desk.takeChanges(), [])
    }

    func testADictationDoesNotSurviveTheLock() throws {
        let plan = note("Plan")
        var (desk, _) = desk([plan])
        _ = desk.editing(plan.id)
        let token = try XCTUnwrap(desk.edit(plan.id) { $0.beginDictation() })
        XCTAssertEqual(desk.edit(plan.id) { $0.hear("secret", token: token) }, true)
        guard case .put(let saved, _)? = desk.seal().first else { return XCTFail() }
        XCTAssertNil(desk.edit(plan.id) { $0.hear("secret words", token: token) })
        desk.unseal([saved])
        _ = desk.editing(plan.id)
        XCTAssertEqual(desk.edit(plan.id) { $0.hear("secret words", token: token) }, false)
        XCTAssertEqual(desk.find(plan.id), saved)
    }

    // MARK: - The Desk

    func testACleanSheetComesFirstAndPagesKeepTheirPlaces() throws {
        let old = note("old", at: 1), pinned = note("pinned", at: 2, isPinned: true), last = note("last", at: 3)
        var (desk, clock) = desk([old, last, pinned])
        XCTAssertEqual(desk.notes.map(\.title), ["pinned", "last", "old"])
        XCTAssertEqual(desk.pages, [desk.clean.id, pinned.id, last.id, old.id])
        XCTAssertEqual(desk.lay(), 2, "the last note touched")

        // Writing in one brings it to the front of the list, and leaves its page where it was.
        let pages = desk.pages
        clock.now += 10
        _ = desk.editing(old.id)
        desk.edit(old.id) { $0.input(YapNoteEdit(0, 3, "new")) }
        desk.keep(old.id)
        XCTAssertEqual(desk.notes.map(\.title), ["pinned", "new", "last"])
        XCTAssertEqual(desk.pages, pages)

        // The clean sheet becomes a note, and another takes its place.
        let sheet = desk.clean.id
        _ = desk.editing(sheet)
        desk.keep(sheet)
        XCTAssertEqual(desk.clean.id, sheet, "with nothing on it, it is not kept")
        XCTAssertEqual(desk.notes.count, 3)
        desk.edit(sheet) { $0.input(YapNoteEdit(1, 1, "hello")) }
        desk.keep(sheet)
        XCTAssertNotEqual(desk.clean.id, sheet)
        XCTAssertEqual(desk.pages, [desk.clean.id] + pages)
        XCTAssertEqual(desk.find(sheet)?.title, "hello")
        desk.keep(sheet)
        XCTAssertEqual(desk.pages.count, 5, "once")
    }

    func testPinningAndTheNextPaper() {
        let one = note("one", at: 1, paper: 3), two = note("two", at: 2, paper: 1)
        var (desk, _) = desk([one, two])
        XCTAssertEqual(desk.clean.paper, 2, "not the same as the last one's")
        desk.pin(one.id)
        XCTAssertEqual(desk.notes.map(\.title), ["one", "two"])
        XCTAssertEqual(desk.find(one.id)?.updatedAtMillis, 1)
        // The same while it is open.
        _ = desk.editing(one.id)
        desk.pin(one.id)
        XCTAssertEqual(desk.notes.map(\.title), ["two", "one"])
        XCTAssertEqual(desk.takeChanges(), desk.find(one.id).map { [.put($0, base: one)] })
        // From one of the fixed papers back to the theme's.
        XCTAssertEqual(self.desk([note("x", paper: 9)]).0.clean.paper, 2)
        XCTAssertEqual(self.desk().0.clean.paper, 0)
    }

    func testRemovingCanBeUndone() throws {
        let one = note("one", at: 1), two = note("two", at: 2)
        var (desk, _) = desk([one, two])
        _ = desk.editing(one.id)
        desk.edit(one.id) { $0.input(YapNoteEdit(3, 3, "!")) }
        let removed = try XCTUnwrap(desk.remove(one.id))
        XCTAssertEqual(removed.title, "one!", "with the last of what was written on it")
        XCTAssertEqual(desk.notes, [two])
        XCTAssertFalse(desk.pages.contains(one.id))
        XCTAssertEqual(desk.takeChanges(), [.remove(one.id, base: one)])
        XCTAssertNil(desk.remove(one.id))
        XCTAssertNil(desk.editing(one.id))

        desk.putBack(removed)
        XCTAssertEqual(desk.find(one.id), removed)
        XCTAssertEqual(desk.pages, [desk.clean.id, one.id, two.id])
        XCTAssertEqual(desk.takeChanges(), [.put(removed, base: one)])
    }

    func testAnEmptiedNoteGoesWhenItIsPutAway() {
        let one = note("one")
        var (desk, _) = desk([one])
        _ = desk.editing(one.id)
        desk.edit(one.id) { $0.input(YapNoteEdit(0, 3, "")) }
        desk.keep(one.id)
        XCTAssertNotNil(desk.find(one.id), "not while it is being written")
        desk.putAway(one.id)
        XCTAssertEqual(desk.notes, [])
        XCTAssertEqual(desk.takeChanges(), [.remove(one.id, base: one)])
    }

    // MARK: - The File

    private final class Lock: @unchecked Sendable {
        var isOn = false
    }

    private func store() throws -> (YapNotesStore, Lock, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-notes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let lock = Lock()
        // As its folder is protected: what is tested here is not the disk.
        let store = YapNotesStore(containerURL: root, protector: .sameAsFolder) { lock.isOn }
        return (store, lock, root)
    }

    private func files(_ store: YapNotesStore) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.file.folder.url.path)) ?? [])
            .filter { !$0.hasPrefix(".") }.sorted()
    }

    func testNotesComeBackAsTheyWere() throws {
        let (store, _, _) = try store()
        XCTAssertEqual(try store.load(), [])
        XCTAssertEqual(files(store), [], "reading makes no file")

        let one = YapNote(
            text: "Trip\n☑ pack 👩‍👧\n", marks: [YapNoteMark(.title, 0, 4), YapNoteMark(.highlight, 7, 11)], paper: 9,
            isTitled: true, isPinned: true, createdAtMillis: 1_766_000_000_123, updatedAtMillis: 1_766_000_000_456
        )
        let two = note("two", at: 1_766_000_000_789)
        try store.save([.put(two), .put(one)])
        XCTAssertEqual(try store.load(), [one, two])

        // Only what changed is changed.
        var longer = two
        longer.text = "two and more\n"
        try store.save([.remove(one.id), .put(longer)])
        XCTAssertEqual(try store.load(), [longer])
        XCTAssertEqual(files(store), ["notes.json"])
    }

    func testTheFileIsProtectedAndInItsOwnFolder() throws {
        let (store, _, root) = try store()
        XCTAssertEqual(store.file.url, root.appendingPathComponent("Notes/notes.json"))
        // The one the app has asks the disk for protection.
        let app = YapNotesStore(containerURL: root) { false }
        XCTAssertNoThrow(try YapDrawerFolder.names(of: app.file.url))
        let refused = YapNotesStore(containerURL: root, protector: YapDrawerProtector { _ in false }) { false }
        XCTAssertThrowsError(try refused.save([.put(note("a"))])) {
            XCTAssertEqual($0 as? YapNotesStoreError, .storage(.notSaved), "protected, or not there at all")
        }
        XCTAssertEqual(files(store), [])
    }

    func testUnderPrivacyLockTheFileIsNotRead() throws {
        let (store, lock, _) = try store()
        let one = note("Salary numbers")
        try store.save([.put(one)])
        lock.isOn = true
        XCTAssertThrowsError(try store.load()) { XCTAssertEqual($0 as? YapNotesStoreError, .privacyLocked) }
        var typed = one
        typed.text = "Salary numbers, more\n"
        XCTAssertThrowsError(try store.save([.put(typed)])) { XCTAssertEqual($0 as? YapNotesStoreError, .privacyLocked) }
        // What was typed just before the lock came on still gets there.
        try store.save([.put(typed)], isFromBeforeLock: true)
        lock.isOn = false
        XCTAssertEqual(try store.load(), [typed])
    }

    func testTheSharedStoresLockIsTheOneThatCounts() throws {
        let (_, _, root) = try store()
        let suite = "com.yap.tests.notes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shared = YapSharedStore(customContainerURL: root, customDefaults: defaults, enableDarwinNotifications: false)
        var settings = shared.loadSettings()
        settings.privacyLockEnabled = true
        XCTAssertTrue(shared.saveSettings(settings))
        let notes = YapNotesStore(store: shared)
        XCTAssertThrowsError(try notes.load()) { XCTAssertEqual($0 as? YapNotesStoreError, .privacyLocked) }
        settings.privacyLockEnabled = false
        XCTAssertTrue(shared.saveSettings(settings, explicitUnlock: true))
        XCTAssertEqual(try notes.load(), [])
    }

    func testNotesThatMakeNoSenseAreSetAsideAndNeverWrittenOver() throws {
        let (store, _, _) = try store()
        try store.save([.put(note("a"))])
        let broken = Data("[{\"id\": \"half a no".utf8)
        try broken.write(to: store.file.url)
        let new = note("b")
        try store.save([.put(new)])
        XCTAssertEqual(try store.load(), [new])
        let aside = try XCTUnwrap(files(store).first { $0.hasPrefix("notes-unreadable-") })
        XCTAssertEqual(try Data(contentsOf: store.file.folder.url.appendingPathComponent(aside)), broken)
        XCTAssertEqual(files(store).count, 2)
    }

    func testNotesThatCannotBeReadNowAreAnErrorAndStay() throws {
        let (store, _, root) = try store()
        // A link where the file belongs, as good as any reason not to read it.
        try store.save([])
        let folder = store.file.folder.url
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let elsewhere = root.appendingPathComponent("elsewhere.json")
        try Data("[]".utf8).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: store.file.url, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try store.load()) { XCTAssertEqual($0 as? YapNotesStoreError, .storage(.unreadable)) }
        XCTAssertThrowsError(try store.save([.put(note("a"))]))
        XCTAssertEqual(try Data(contentsOf: elsewhere), Data("[]".utf8))
    }

    func testANoteFromBeforeSomethingWasAddedIsStillRead() throws {
        let id = UUID()
        let old = try JSONDecoder().decode(YapNote.self, from: Data(#"{"id":"\#(id.uuidString)","text":"a","new":1}"#.utf8))
        XCTAssertEqual(old, YapNote(id: id, text: "a", createdAtMillis: 0))
    }

    func testWhatCouldNotBeSavedGoesWithTheNext() throws {
        let (store, _, root) = try store()
        let writer = YapNotesWriter(store: store)
        // Something in the way of the folder.
        let folder = root.appendingPathComponent("Notes")
        try Data().write(to: folder)
        let one = note("one", at: 1), two = note("two", at: 2)
        XCTAssertNotNil(writer.saveNow([.put(one)]))
        XCTAssertThrowsError(try writer.load(), "older notes are not shown as if they were all")
        try FileManager.default.removeItem(at: folder)
        XCTAssertNil(writer.saveNow([.put(two)]))
        XCTAssertEqual(try store.load(), [two, one])

        // In the order they were handed over.
        var newer = one
        for index in 1...20 {
            newer.text = "one \(index)\n"
            writer.save([.put(newer)])
        }
        XCTAssertEqual(try writer.load().map(\.title), ["two", "one 20"])
    }

    func testANoteThereIsNoRoomForKeepsNoOtherFromBeingSavedOrRead() throws {
        let (store, lock, _) = try store()
        let old = note("old", at: 1)
        try store.save([.put(old)])
        let writer = YapNotesWriter(store: store)
        let huge = note(String(repeating: "x", count: YapNotesStore.maximumBytes), at: 5), small = note("small", at: 4)

        // Too much, and Privacy Lock comes on: what fits is in the file.
        var desk = YapNotesDesk()
        desk.unseal(try writer.load())
        desk.putBack(huge)
        desk.putBack(small)
        XCTAssertEqual(writer.seal(desk.seal()), .storage(.oversized))
        lock.isOn = true
        XCTAssertThrowsError(try writer.load()) { XCTAssertEqual($0 as? YapNotesStoreError, .privacyLocked) }

        // The lock is off, as often as you like. All are there, the one that is not saved too.
        lock.isOn = false
        for _ in 0..<2 {
            desk = YapNotesDesk()
            desk.unseal(try writer.load())
            XCTAssertEqual(desk.notes.map(\.id), [huge.id, small.id, old.id])
            XCTAssertEqual(desk.find(huge.id)?.text, huge.text)
            XCTAssertEqual(desk.seal(), [])
        }
        XCTAssertEqual(try store.load(), [small, old])
        XCTAssertEqual(writer.unsaved, [huge.id], "the one to say it of")

        // The others are still saved, and deleted.
        var newer = small
        newer.text = "smaller\n"
        XCTAssertEqual(writer.saveNow([.put(newer), .remove(old.id)]), .storage(.oversized))
        XCTAssertEqual(try store.load(), [newer])

        // Made shorter, it is saved like any other.
        var shorter = huge
        shorter.text = "short\n"
        XCTAssertNil(writer.saveNow([.put(shorter)]))
        XCTAssertEqual(try store.load(), [shorter, newer])
        XCTAssertEqual(try writer.load(), [shorter, newer])
        XCTAssertEqual(writer.unsaved, [])
    }

    func testANoteThatDidNotFitIsSavedOnceThereIsRoom() throws {
        let (store, _, _) = try store()
        let writer = YapNotesWriter(store: store)
        let half = String(repeating: "x", count: YapNotesStore.maximumBytes * 3 / 5)
        let first = note(half, at: 1), second = note(half, at: 2)
        XCTAssertNil(writer.saveNow([.put(first)]))
        XCTAssertEqual(writer.saveNow([.put(second)]), .storage(.oversized))
        XCTAssertEqual(try store.load().map(\.id), [first.id])
        XCTAssertEqual(try writer.load().map(\.id), [second.id, first.id])
        XCTAssertNil(writer.saveNow([.remove(first.id)]))
        XCTAssertEqual(try store.load().map(\.id), [second.id])
    }

    // MARK: - Papers

    func testEveryPaperCanBeReadByDayAndInTheDark() {
        XCTAssertEqual(YapNotePaper.themeCount, 4)
        XCTAssertEqual(YapNotePaper.count, 15)
        for isDark in [false, true] {
            var names: Set<String> = []
            var sheets: Set<YapNoteColor> = []
            for index in 0..<YapNotePaper.count {
                let paper = YapNotePaper.paper(index, isDark: isDark)
                let name = "\(paper.name), dark: \(isDark)"
                names.insert(paper.name)
                sheets.insert(paper.sheet)
                XCTAssertGreaterThan(paper.text.contrast(with: paper.sheet), 4.5, name)
                // The fixed papers are Android's colours. In the dark their marker is a strong one.
                let isOurs = index < YapNotePaper.themeCount || !isDark
                XCTAssertGreaterThan(paper.text.contrast(with: paper.highlight), isOurs ? 4.5 : 3, "\(name), highlighted")
                XCTAssertGreaterThan(paper.accent.contrast(with: paper.sheet), isOurs ? 3 : 2.3, name)
                XCTAssertGreaterThan(paper.accent.ink.contrast(with: paper.accent), 4.5, name)
                XCTAssertEqual(paper.sheet.luminance < 0.25, isDark, name)
                for colour in [paper.sheet, paper.text, paper.accent, paper.swatch] {
                    for part in [colour.red, colour.green, colour.blue] { XCTAssertTrue((0...1).contains(part), name) }
                }
            }
            XCTAssertEqual(names.count, YapNotePaper.count)
            XCTAssertEqual(sheets.count, YapNotePaper.count)
        }
        // The same names by day and in the dark, and any number is a paper.
        for index in -20..<40 {
            let paper = YapNotePaper.paper(index, isDark: false)
            XCTAssertEqual(paper.name, YapNotePaper.paper(index, isDark: true).name)
            XCTAssertEqual(paper, YapNotePaper.paper(index + YapNotePaper.count, isDark: false))
        }
    }

    func testSlidingAlongThePapersReachesEveryOne() {
        XCTAssertEqual((0..<15).map { YapNotePaper.index(atX: Double($0) * 20 + 10, width: 300) }, Array(0..<15))
        XCTAssertEqual(YapNotePaper.index(atX: -40, width: 300), 0)
        XCTAssertEqual(YapNotePaper.index(atX: 300, width: 300), 14)
        XCTAssertEqual(YapNotePaper.index(atX: 9_999, width: 300), 14)
        XCTAssertEqual(YapNotePaper.index(atX: 5, width: 0), 0)
        XCTAssertEqual(YapNotePaper.index(atX: .nan, width: 300), 0)
    }

    // MARK: - The App

    private var ios: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        return url
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    private static let appFiles = [
        "Yap/Services/YapNotesModel.swift", "Yap/Views/NotesWallView.swift", "Yap/Views/NotePageView.swift",
        "Yap/Views/YapNoteTextView.swift", "Yap/Views/NoteToolsBar.swift", "Yap/Views/NotePaperPicker.swift",
        "Yap/Views/YapContinuedDraftView.swift",
    ]

    func testTheCoreIsFoundationOnly() throws {
        let folder = "YapCore/Sources/YapCore/Notes"
        let files = try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent(folder).path)
            .filter { $0.hasSuffix(".swift") }.sorted()
        XCTAssertEqual(files, [
            "YapNote.swift", "YapNoteCard.swift", "YapNoteDraft.swift", "YapNoteEditing.swift", "YapNoteMerge.swift", "YapNotePaper.swift", "YapNoteText.swift",
            "YapNotesDesk.swift", "YapNotesStore.swift",
        ])
        for file in files {
            let imports = try source("\(folder)/\(file)").components(separatedBy: "\n").filter { $0.contains("import ") && !$0.contains("//") }
            XCTAssertEqual(imports, ["import Foundation"], file)
        }
    }

    func testTheNotesScreensAreInTheAppAndInNoExtension() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        func sources(of target: String) throws -> String {
            let start = try XCTUnwrap(project.range(of: "/* \(target) */ = {\n\t\t\tisa = PBXNativeTarget;"))
            let line = try XCTUnwrap(project[start.upperBound...].range(of: " /* Sources */,"))
            let phase = try XCTUnwrap(project.range(of: "\(project[..<line.lowerBound].suffix(24)) /* Sources */ = {"))
            let end = try XCTUnwrap(project[phase.upperBound...].range(of: ");"))
            return String(project[phase.upperBound..<end.lowerBound])
        }
        for path in Self.appFiles {
            let name = "/* \(try XCTUnwrap(path.split(separator: "/").last)) in Sources */"
            XCTAssertTrue(try sources(of: "Yap").contains(name), name)
            for target in ["YapKeyboard", "YapLiveActivity", "YapShareExtension", "YapLockedCameraCapture"] {
                XCTAssertFalse(try sources(of: target).contains(name), "\(target): \(name)")
            }
        }
    }

    /// Notes are in no widget, not in Spotlight and not in what a Mac is sent.
    func testNotesStayOnThisIPhone() throws {
        for path in Self.appFiles {
            let text = try source(path)
            for word in ["CoreSpotlight", "CSSearchable", "NSUserActivity", "WidgetKit", "WidgetCenter",
                         "YapWidgetReloader", "YapSyncManager", "requestAutoSync", "appendDictation"] {
                XCTAssertFalse(text.contains(word), "\(path): \(word)")
            }
        }
        for folder in ["YapLiveActivity", "YapCore/Sources/YapCore/PhoneSync", "YapCore/Sources/YapCore/Ecosystem"] {
            let all = try XCTUnwrap(FileManager.default.enumerator(atPath: ios.appendingPathComponent(folder).path))
            for case let file as String in all where file.hasSuffix(".swift") {
                let text = try source("\(folder)/\(file)")
                for word in ["YapNotesStore", "YapNotesDesk", "YapNote("] {
                    XCTAssertFalse(text.contains(word), "\(folder)/\(file): \(word)")
                }
            }
        }
        XCTAssertFalse(try source("Yap/Services/YapSyncManager.swift").contains("YapNote"))

        // A dictation into a note goes into the note, before anything else could take it.
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        let deliver = try XCTUnwrap(bridge.range(of: "private func deliverDictation("))
        let note = try XCTUnwrap(bridge[deliver.upperBound...].range(of: "if let note = context.note {"))
        let back = try XCTUnwrap(bridge[note.upperBound...].range(of: "return\n"))
        for later in ["currentRawText = rawText", "store.appendDictation(item)", "YapWidgetReloader.shared.note(.dictationsChanged)"] {
            let place = try XCTUnwrap(bridge[deliver.upperBound...].range(of: later), later)
            XCTAssertLessThan(back.lowerBound, place.lowerBound, later)
        }
    }

    /// Audio on its way to a paired Mac would still get there after Privacy Lock came on.
    func testWhatIsSaidIntoANoteIsNeverOfferedToAPairedMac() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        let start = try XCTUnwrap(bridge.range(of: "        speechService.startDictation(\n"))
        let end = try XCTUnwrap(bridge[start.upperBound...].range(of: "onCaptureStarted:"))
        XCTAssertTrue(bridge[start.upperBound..<end.lowerBound].contains("            usesPairedMac: !isForNote && onMurmur == nil,\n"))
        XCTAssertEqual(bridge.components(separatedBy: "speechService.startDictation(").count - 1, 1, "there is no other way in")

        // And with that off, the speech service opens no stream to one, and sends it nothing.
        let speech = try source("Yap/Services/YapSpeechService.swift")
        XCTAssertEqual(speech.components(separatedBy: "openStream(.dictation)").count - 1, 2)
        XCTAssertTrue(speech.contains("if usesPairedMac, let stream = pairedMacCompute?.openStream(.dictation) {"))
        XCTAssertTrue(speech.contains("let stream = usesPairedMac ? self.pairedMacCompute?.openStream(.dictation) : nil"))
        let offer = try XCTUnwrap(speech.range(of: "private func offerToPairedMac("))
        let first = try XCTUnwrap(speech[offer.upperBound...].range(of: "guard "))
        XCTAssertTrue(speech[first.upperBound...].hasPrefix("active?.usesPairedMac != false,"))
    }

    /// Closed now, such a note would be gone: it is said on the page, sideways too, and on the wall.
    func testANoteThatIsNotSavedSaysSo() throws {
        let page = try source("Yap/Views/NotePageView.swift")
        let row = try XCTUnwrap(page.range(of: "if heightClass != .compact || page.dictation != nil {"))
        let otherwise = try XCTUnwrap(page[row.upperBound...].range(of: "} else if notes.unsaved.contains(noteID) {"))
        let tools = try XCTUnwrap(page[otherwise.upperBound...].range(of: "NoteToolsBar("))
        XCTAssertTrue(page[otherwise.upperBound..<tools.lowerBound].contains("status(editing, paper: paper)"))
        let wall = try source("Yap/Views/NotesWallView.swift")
        XCTAssertTrue(wall.contains("NoteTile(note: note, isUnsaved: notes.unsaved.contains(note.id))"))
    }

    func testTheLockSealsTheNotesInTheSameTurn() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        let start = try XCTUnwrap(bridge.range(of: "private func applyPrivacyLockEffects("))
        let effects = bridge[start.upperBound...].prefix(1_600)
        XCTAssertTrue(effects.contains("notes.setPrivacyLocked(settings.privacyLockEnabled)"))
        XCTAssertTrue(effects.contains("cancelNoteDictation()"))
        XCTAssertTrue(bridge.contains("YapNotesModel(store: store, isPrivacyLocked: loadedSettings.privacyLockEnabled)"))
        // Words that lost their place in a note close the microphone, and not only at the next one.
        XCTAssertTrue(bridge.contains("notes.onDictationLost = { [weak self] in\n            self?.cancelNoteDictation()"))
    }

    func testNotesAreInTheDictationHalfAndHaveALink() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(bridge.contains("case \"notes\":\n"))
        XCTAssertTrue(bridge.contains("func openNotes() {"))
        XCTAssertTrue(try source("Yap/Views/DictateTabView.swift").contains("\"dictate_notes_row\""))
        // Four tabs, and Chats for whoever has a Yapper ID.
        let root = try source("Yap/Views/YapRootView.swift")
        XCTAssertEqual(root.components(separatedBy: ".tabItem {").count - 1, 5)
        XCTAssertFalse(root.contains("Notes"))
        let wall = try source("Yap/Views/NotesWallView.swift")
        XCTAssertTrue(wall.contains("matchedTransitionSource(id:"))
        XCTAssertTrue(wall.contains("navigationTransition(.zoom(sourceID:"))
    }
}
