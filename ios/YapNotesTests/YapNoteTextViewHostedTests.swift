import SwiftUI
import UIKit
import XCTest
import YapCore

/// The text view a note is written in, in a window, with a real input method's marked text and
/// real scrolling. What it works out from them is tested in `YapNotesTests`. Run by
/// `run-on-simulator.sh`.
@MainActor
final class YapNoteTextViewHostedTests: XCTestCase {
    private final class Page: ObservableObject {
        @Published var editing: YapNoteEditing
        init(_ text: String) { editing = YapNoteEditing(YapNote(text: text, isTitled: true)) }
    }

    private struct Host: View {
        @ObservedObject var page: Page
        var body: some View {
            YapNoteTextView(editing: page.editing, paper: .paper(0, isDark: false)) { work in
                work(&page.editing)
                return page.editing
            }
        }
    }

    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    private func show(_ text: String) throws -> (Page, YapNoteUITextView) {
        let page = Page(text)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        window.rootViewController = UIHostingController(rootView: Host(page: page))
        window.isHidden = false
        self.window = window
        settle()
        func find(in view: UIView) -> YapNoteUITextView? {
            view as? YapNoteUITextView ?? view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        let view = try XCTUnwrap(find(in: window))
        XCTAssertEqual(view.text, page.editing.text)
        return (page, view)
    }

    /// SwiftUI gets round to it, and so does what UIKit puts off.
    private func settle(_ seconds: TimeInterval = 0.15) {
        window?.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func isCursorOnScreen(_ view: UITextView) throws -> Bool {
        let caret = view.caretRect(for: try XCTUnwrap(view.selectedTextRange).end)
        return view.bounds.insetBy(dx: 0, dy: -1).contains(caret)
    }

    private func compose(_ steps: [String], in view: UITextView) {
        for step in steps {
            view.setMarkedText(step, selectedRange: NSRange(location: step.utf16.count, length: 0))
            settle(0.03)
        }
        XCTAssertNotNil(view.markedTextRange)
    }

    func testWordsHeardWhileComposingAreKept() throws {
        let (page, view) = try show("T\nab\ncd")
        let token = page.editing.beginDictation()
        settle()
        view.selectedRange = NSRange(location: 4, length: 0)
        settle()
        compose(["に", "にほ", "日本"], in: view)
        for heard in ["one", "one two", "One two."] {
            XCTAssertTrue(page.editing.hear(heard, token: token))
            settle(0.05)
        }
        XCTAssertNotNil(view.markedTextRange, "it was left alone")
        XCTAssertEqual(view.text, "T\nab日本\ncd")
        view.unmarkText()
        settle()
        XCTAssertEqual(page.editing.text, "T\nab日本\ncd One two.")
        XCTAssertEqual(view.text, page.editing.text)
        XCTAssertTrue(page.editing.hear("One two. Three", token: token))
        settle()
        XCTAssertEqual(view.text, "T\nab日本\ncd One two. Three")
    }

    func testWordsHeardThatAreThereAlreadyDoNotMoveWhatIsComposed() throws {
        let (page, view) = try show("T\nab")
        let token = page.editing.beginDictation()
        settle()
        // Over the "b" that was there, while another "ab" is spoken behind it.
        view.selectedRange = NSRange(location: 3, length: 1)
        settle()
        compose(["に", "にほ", "日本"], in: view)
        XCTAssertEqual(view.text, "T\na日本")
        XCTAssertTrue(page.editing.hear("ab", token: token))
        settle()
        XCTAssertNotNil(view.markedTextRange, "it was left alone")
        XCTAssertEqual(page.editing.text, "T\nab ab")
        view.unmarkText()
        settle()
        XCTAssertEqual(page.editing.text, "T\na日本 ab")
        XCTAssertEqual(view.text, page.editing.text)
        XCTAssertTrue(page.editing.hear("ab ab", token: token))
        settle()
        XCTAssertEqual(view.text, "T\na日本 ab ab")
    }

    func testWordsHeardThatSwiftUIHasNotShownYetAreKept() throws {
        for isPicked in [false, true] {
            let (page, view) = try show("T\nab")
            page.editing.select(YapNoteSelection(2))
            let token = page.editing.beginDictation()
            settle()
            view.selectedRange = NSRange(location: 3, length: 1)
            settle()
            compose(["に", "にほ", "日本"], in: view)
            // In front of it, and the input method is done in the same turn: `updateUIView` has
            // had no chance to run.
            XCTAssertTrue(page.editing.hear("ab", token: token))
            XCTAssertEqual(page.editing.text, "T\nab ab")
            if isPicked {
                view.insertText("日本")
            } else {
                view.unmarkText()
                view.delegate?.textViewDidChange?(view)
            }
            XCTAssertEqual(page.editing.text, "T\nab a日本", "taken in before anything else ran")
            XCTAssertEqual(view.text, page.editing.text)
            settle()
            XCTAssertEqual(page.editing.text, "T\nab a日本")
            XCTAssertEqual(view.text, page.editing.text)
            XCTAssertTrue(page.editing.hear("ab ab", token: token), "and it goes on")
            settle()
            XCTAssertEqual(view.text, "T\nab ab a日本")
        }
    }

    func testATapAndABoxAreWhereTheyWereOnScreen() throws {
        let (page, view) = try show("T\nab\n☐ c")
        page.editing.select(YapNoteSelection(2))
        let token = page.editing.beginDictation()
        settle()
        // Heard, and not on screen yet.
        page.editing.hear("one", token: token)
        view.selectedRange = NSRange(location: 3, length: 1)
        XCTAssertEqual(page.editing.text, "T\none ab\n☐ c")
        XCTAssertEqual(page.editing.selection, YapNoteSelection(7, 8), "the b")
        settle()
        page.editing.hear("one two", token: token)
        view.onTick?(9)
        XCTAssertEqual(page.editing.text, "T\none two ab\n☑ c")
        settle()
        XCTAssertEqual(view.text, page.editing.text)
    }

    func testWordsPickedFromAnInputMethodDoNotUndoAButton() throws {
        let (page, view) = try show("T\nab")
        compose(["に", "にほん"], in: view)
        page.editing.setList(.todo)
        settle()
        // As a candidate is picked: over the marked text, and not by letting go of it.
        view.insertText("日本")
        settle()
        XCTAssertNil(view.markedTextRange)
        XCTAssertEqual(page.editing.text, "T\n☐ ab日本")
        XCTAssertEqual(view.text, page.editing.text)
    }

    func testAnInputMethodThatGivesUpShowsWhatHappenedMeanwhile() throws {
        let (page, view) = try show("T\nab")
        compose(["に"], in: view)
        page.editing.setList(.bullet)
        settle()
        view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
        view.unmarkText()
        settle()
        XCTAssertEqual(page.editing.text, "T\n• ab")
        XCTAssertEqual(view.text, "T\n• ab")
    }

    func testThePageFollowsWordsFromOutsideAndStaysForABox() throws {
        let (page, view) = try show("T\n☐ first\n" + (1...60).map { "line \($0)" }.joined(separator: "\n"))
        let far = view.contentSize.height - view.bounds.height
        XCTAssertGreaterThan(far, 400)
        view.contentOffset = .zero
        settle()

        // Spoken at the end, which is not on screen.
        let token = page.editing.beginDictation()
        page.editing.hear("and more", token: token)
        settle(0.8)
        XCTAssertGreaterThan(view.contentOffset.y, far * 0.8, "to where it is spoken")
        XCTAssertTrue(try isCursorOnScreen(view))

        view.setContentOffset(.zero, animated: false)
        settle()
        page.editing.undo()
        settle(0.8)
        XCTAssertGreaterThan(view.contentOffset.y, far * 0.8, "to what was undone")
        XCTAssertTrue(try isCursorOnScreen(view))

        view.setContentOffset(.zero, animated: false)
        settle()
        page.editing.tick(at: 2)
        settle(0.8)
        XCTAssertTrue(view.text.hasPrefix("T\n☑ first"))
        XCTAssertLessThan(view.contentOffset.y, 40, "nobody asked to go anywhere")
    }

    func testTypingIsTakenAsItComes() throws {
        let (page, view) = try show("T\n")
        for letter in "- milk\neggs" { view.insertText(String(letter)) }
        settle()
        XCTAssertEqual(page.editing.text, "T\n• milk\n• eggs")
        XCTAssertEqual(view.text, page.editing.text)
        XCTAssertEqual(view.selectedRange, NSRange(location: 15, length: 0))
    }
}
