import AVFoundation
import AppKit
import SwiftUI
import XCTest

@testable import yap_helper

/// Text that goes into a field remembered from before: only into that field, never into a password
/// field, and onto the clipboard when it cannot go in.
@MainActor
final class ScanToCursorTests: XCTestCase {
    /// A Mac with one app in front and one field focused, as accessibility would describe them.
    private final class Mac {
        var unlocked = true
        var trusted = true
        var secureInput = false
        var front: PhoneSyncPasteApp? = PhoneSyncPasteApp(name: "Notes", bundleID: "com.apple.Notes", pid: 50_001)
        var element = Mac.field(1)
        var description = PhoneSyncPasteElement(role: kAXTextAreaRole)
        var hasFocus = true
        var selection: NSRange? = NSRange(location: 12, length: 0)
        var selectedText: String?
        /// Called as each question is asked, on whichever thread asks it.
        var onQuestion: ((String) -> Void)?

        /// Elements that differ, without any app to ask.
        static func field(_ number: pid_t) -> AXUIElement { AXUIElementCreateApplication(60_000 + number) }

        var environment: CaretTargetEnvironment {
            CaretTargetEnvironment(
                sessionUnlocked: { self.unlocked }, accessibilityTrusted: { self.trusted },
                secureInput: { self.secureInput }, frontmostApp: { self.front },
                focusedElement: { _, _ in
                    self.onQuestion?("focus")
                    return self.hasFocus ? self.element : nil
                },
                describe: { _, _ in self.description },
                selection: { _ in
                    self.onQuestion?("selection")
                    return self.selection
                },
                selectedText: { _ in
                    self.onQuestion?("text")
                    return self.selectedText
                })
        }
    }

    private func remember(_ mac: Mac) throws -> RetainedCaretTarget {
        try RetainedCaretTarget.capture(mac.environment).get()
    }

    private func refusal(_ mac: Mac) -> CaretTargetRefusal? {
        if case .failure(let refusal) = RetainedCaretTarget.capture(mac.environment) { return refusal }
        return nil
    }

    // MARK: Remembering

    func testTheFieldWithTheKeyboardIsRemembered() throws {
        let mac = Mac()
        let target = try remember(mac)
        XCTAssertEqual(target.label, "Notes · at cursor")
        XCTAssertNil(target.refusal(mac.environment))
        mac.selection = NSRange(location: 3, length: 9)
        mac.selectedText = "nine char"
        XCTAssertEqual(try remember(mac).label, "Notes · replaces selection")
        mac.front?.name = " "
        mac.selection = NSRange(location: 3, length: 0)
        XCTAssertEqual(try remember(mac).label, "Text field · at cursor")
    }

    func testAPasswordFieldIsNeverRemembered() {
        let changes: [(String, (Mac) -> Void)] = [
            ("its subrole", { $0.description.subrole = "AXSecureTextField" }),
            ("its role", { $0.description.role = "AXSecureTextField" }),
            ("its app's secure entry", { $0.description.secureInput = true }),
            ("secure entry anywhere", { $0.secureInput = true }),
            ("a password manager", { $0.front?.bundleID = "com.1password.1password" }),
            ("a password manager's floating panel", {
                $0.description.owner = PhoneSyncPasteApp(name: "1Password", bundleID: "com.1password.1password", pid: 50_009)
            }),
        ]
        for (name, change) in changes {
            let mac = Mac()
            change(mac)
            XCTAssertEqual(refusal(mac), .secure, name)
        }
    }

    func testThereIsNothingToRememberWithoutATextField() {
        let changes: [(String, CaretTargetRefusal, (Mac) -> Void)] = [
            ("a button", .notEditable, { $0.description = PhoneSyncPasteElement(role: kAXButtonRole) }),
            ("no role", .notEditable, { $0.description = PhoneSyncPasteElement() }),
            ("no focus", .notEditable, { $0.hasFocus = false }),
            ("no app", .notEditable, { $0.front = nil }),
            ("Yap itself", .notEditable, { $0.front?.pid = getpid() }),
            ("Yap's own panel", .notEditable, {
                $0.description.owner = PhoneSyncPasteApp(name: "Yap", bundleID: nil, pid: getpid())
            }),
            ("a field that will not say where its caret is", .selectionUnknown, { $0.selection = nil }),
            ("a selection that cannot be read", .selectionUnknown, { $0.selection = NSRange(location: 0, length: 5) }),
            ("a very long selection", .selectionTooLong, { $0.selection = NSRange(location: 0, length: 90_000) }),
            ("a locked Mac", .unavailable, { $0.unlocked = false }),
            ("no access", .unavailable, { $0.trusted = false }),
        ]
        for (name, expected, change) in changes {
            let mac = Mac()
            change(mac)
            XCTAssertEqual(refusal(mac), expected, name)
        }
    }

    // MARK: Coming back to it

    func testAFieldThatChangedIsRefused() throws {
        let changes: [(String, CaretTargetRefusal, (Mac) -> Void)] = [
            ("another field", .fieldChanged, { $0.element = Mac.field(2) }),
            ("no field", .fieldChanged, { $0.hasFocus = false }),
            ("another app", .appChanged, { $0.front?.pid = 50_002 }),
            ("a panel floating over the same app", .appChanged, {
                $0.description.owner = PhoneSyncPasteApp(name: "Spotlight", bundleID: "com.apple.Spotlight", pid: 50_003)
            }),
            ("it became a password field", .secure, { $0.description.subrole = "AXSecureTextField" }),
            ("secure entry began", .secure, { $0.secureInput = true }),
            ("it was disabled", .notEditable, { $0.description.enabled = false }),
            ("other text was selected", .selectionChanged, { $0.selection = NSRange(location: 0, length: 4) }),
            ("the selection is not known", .selectionChanged, { $0.selection = nil }),
            ("the Mac was locked", .unavailable, { $0.unlocked = false }),
        ]
        for (name, expected, change) in changes {
            let mac = Mac()
            let target = try remember(mac)
            change(mac)
            XCTAssertEqual(target.refusal(mac.environment), expected, name)
        }
    }

    func testTheSameFieldIsStillGood() throws {
        let mac = Mac()
        mac.selection = NSRange(location: 4, length: 6)
        mac.selectedText = "Friday"
        let target = try remember(mac)
        XCTAssertNil(target.refusal(mac.environment), "the selection to be replaced")
        XCTAssertNil(target.refusal(mac.environment, exactSelection: true))
        // After the first line went in, the caret is behind it.
        mac.selection = NSRange(location: 30, length: 0)
        XCTAssertNil(target.refusal(mac.environment))
        XCTAssertEqual(target.refusal(mac.environment, exactSelection: true), .selectionChanged)
    }

    func testOtherWordsInTheSamePlaceAreNotOverwritten() throws {
        let mac = Mac()
        mac.selection = NSRange(location: 4, length: 6)
        mac.selectedText = "Friday"
        let target = try remember(mac)
        for text in ["Monday", nil] {
            mac.selectedText = text
            XCTAssertEqual(target.refusal(mac.environment), .selectionChanged)
            XCTAssertEqual(target.refusal(mac.environment, exactSelection: true), .selectionChanged)
        }
        mac.selectedText = "Friday"
        XCTAssertNil(target.refusal(mac.environment))
    }

    func testAnUnknownSelectionNeverMatchesAnUnknownSelection() {
        let place = NSRange(location: 4, length: 6)
        func refusal(_ text: String?, now: NSRange?, _ current: String?) -> CaretTargetRefusal? {
            CaretTargetRules.refusal(remembered: place, rememberedText: text, now: now, exact: false, text: { current })
        }
        XCTAssertEqual(refusal(nil, now: nil, nil), .selectionChanged)
        XCTAssertEqual(refusal("Friday", now: nil, "Friday"), .selectionChanged)
        XCTAssertEqual(refusal(nil, now: place, nil), .selectionChanged)
        XCTAssertNil(refusal("Friday", now: place, "Friday"))
        XCTAssertNil(refusal("Friday", now: NSRange(location: 10, length: 0), nil), "nothing would be overwritten")
    }

    func testTheKeyboardMovingDuringTheChecksIsNoticed() throws {
        let changes: [(CaretTargetRefusal, (Mac) -> Void)] = [
            (.fieldChanged, { $0.element = Mac.field(2) }),
            (.fieldChanged, { $0.hasFocus = false }),
            (.secure, { $0.secureInput = true }),
        ]
        for (expected, change) in changes {
            let mac = Mac()
            mac.selection = NSRange(location: 4, length: 6)
            mac.selectedText = "Friday"
            let target = try remember(mac)
            // The last thing asked before the field is looked at once more.
            mac.onQuestion = { if $0 == "text" { change(mac) } }
            XCTAssertEqual(target.refusal(mac.environment), expected)
        }
    }

    // MARK: Pasting

    /// A clipboard, and the keys that would have been pressed.
    private final class Hands {
        /// What is on the clipboard. Text loaded for a paste goes again when nothing is sent.
        var clipboard = "the user's own"
        var takesText = true
        private(set) var finished = 0
        /// What was on the clipboard, and which app was told to paste it.
        var pasted: [(text: String, pid: pid_t)] = []
        var copied: [String] = []
        var attached: [String] = []
        var typed: [String] { pasted.map(\.text) }

        func paster(_ mac: Mac) -> CaretPaster {
            CaretPaster(
                environment: mac.environment,
                load: { [self] text in
                    XCTAssertTrue(Thread.isMainThread)
                    guard takesText else { return nil }
                    let before = clipboard
                    clipboard = text
                    return Inserter.LoadedClipboard(
                        isCurrent: { self.clipboard == text }, finish: { self.finished += 1 },
                        putBack: { if self.clipboard == text { self.clipboard = before } })
                },
                press: { [self] _, pid in pasted.append((clipboard, pid)) })
        }
    }

    private func wait(_ what: String = "", until done: () -> Bool) {
        for _ in 0..<150 where !done() { settle(0.02) }
        XCTAssertTrue(done(), "never happened: \(what)")
    }

    private func paste(_ text: String, _ mac: Mac, _ hands: Hands, into target: RetainedCaretTarget) -> CaretTargetRefusal? {
        var answer: CaretTargetRefusal??
        hands.paster(mac).paste(text, into: target, exactSelection: false) { answer = .some($0) }
        wait { answer != nil }
        return answer ?? nil
    }

    func testAPasteGoesOnlyToTheAppOfTheField() throws {
        let mac = Mac(), hands = Hands()
        // A floating panel has the keyboard while another app is in front.
        mac.description.owner = PhoneSyncPasteApp(name: "Spotlight", bundleID: "com.apple.Spotlight", pid: 50_003)
        let target = try remember(mac)
        XCTAssertEqual(target.label, "Spotlight · at cursor")
        XCTAssertNil(paste("words", mac, hands, into: target))
        XCTAssertEqual(hands.pasted.map(\.pid), [50_003])
        XCTAssertEqual(hands.typed, ["words"])
        XCTAssertEqual(hands.finished, 1, "the earlier clipboard comes back once the app has read this one")
        // A helper process of the app in front: the keys go to the app.
        mac.description.owner = PhoneSyncPasteApp(name: nil, bundleID: "com.apple.WebKit.WebContent", pid: 50_004)
        XCTAssertEqual(try remember(mac).app.pid, 50_001)
    }

    func testNothingIsPressedWhenFocusMovesAfterTheClipboardIsReady() throws {
        let changes: [(CaretTargetRefusal, (Mac) -> Void)] = [
            (.fieldChanged, { $0.element = Mac.field(2) }),
            (.secure, { $0.secureInput = true }),
            (.secure, { $0.description.subrole = "AXSecureTextField" }),
            (.appChanged, { $0.front?.pid = 50_002 }),
        ]
        for (expected, change) in changes {
            let mac = Mac(), hands = Hands()
            let target = try remember(mac)
            var answer: CaretTargetRefusal??
            // The check waits until the clipboard is ready, and then finds things changed.
            let ready = DispatchSemaphore(value: 0)
            var held = false
            mac.onQuestion = { _ in
                guard !held else { return }
                held = true
                ready.wait()
            }
            hands.paster(mac).paste("words", into: target, exactSelection: false) { answer = .some($0) }
            XCTAssertEqual(hands.clipboard, "words")
            change(mac)
            ready.signal()
            wait { answer != nil }
            XCTAssertEqual(answer, .some(expected))
            XCTAssertTrue(hands.pasted.isEmpty)
            XCTAssertEqual(hands.clipboard, "the user's own")
        }
    }

    func testAClipboardChangedMeanwhileIsNotPasted() throws {
        let mac = Mac(), hands = Hands(), target = try remember(mac)
        mac.onQuestion = { question in
            guard question == "selection" else { return }
            hands.clipboard = "copied just now"
        }
        XCTAssertEqual(paste("words", mac, hands, into: target), .clipboardChanged)
        XCTAssertTrue(hands.pasted.isEmpty)
        XCTAssertEqual(hands.clipboard, "copied just now")
    }

    /// Copied by the user while a line or a rewrite was on its way: the text is not copied over it,
    /// also when the field changed as well or never answered.
    func testWhatTheUserJustCopiedIsNeverOverwritten() throws {
        let meanwhile: [(String, (Mac) -> Void)] = [
            ("only the clipboard", { _ in }),
            ("the field too", { $0.element = Mac.field(2) }),
            ("a password field too", { $0.secureInput = true }),
            ("no answer in time", { _ in Thread.sleep(forTimeInterval: CaretTargetQueue.limit + 0.2) }),
        ]
        let message = "Clipboard changed — insertion cancelled"
        for (name, change) in meanwhile {
            func copyMeanwhile(_ mac: Mac, _ hands: Hands) {
                var copied = false
                mac.onQuestion = { question in
                    guard question == "selection", !copied else { return }
                    copied = true
                    hands.clipboard = "copied just now"
                    change(mac)
                }
            }
            let mac = Mac(), hands = Hands(), scan = scan(mac, hands)
            scan.aim(at: target(scan), live: nil)
            scan.model.read(["A line"])
            copyMeanwhile(mac, hands)
            scan.pick(try XCTUnwrap(scan.model.lines.first))
            wait(name) { scan.model.notice != nil }
            XCTAssertEqual(scan.model.notice, message, name)
            XCTAssertTrue(scan.model.marks.isEmpty, "\(name): it is neither inserted nor copied")

            let other = selected(), more = Hands()
            var outcomes: [SelectionRewriteCapsule.Outcome] = []
            let capsule = rewrite(other, more, answer: "The meeting.") { outcomes.append($0) }
            capsule.begin(atCaret: false)
            wait(name) { capsule.isReady }
            copyMeanwhile(other, more)
            capsule.accept()
            wait(name) { !capsule.isActive }
            XCTAssertEqual(outcomes, [.failed(message)], name)
            capsule.panel.orderOut(nil)

            // Long enough for a late answer to do harm.
            settle(0.3)
            for hands in [hands, more] {
                XCTAssertEqual(hands.clipboard, "copied just now", name)
                XCTAssertTrue(hands.copied.isEmpty && hands.pasted.isEmpty, name)
            }
        }
    }

    func testAClipboardThatTakesNoTextIsNotPasted() throws {
        let mac = Mac(), hands = Hands(), target = try remember(mac)
        hands.takesText = false
        XCTAssertEqual(paste("words", mac, hands, into: target), .unavailable)
        XCTAssertTrue(hands.pasted.isEmpty)
    }

    func testTheClipboardIsPutBackWhenNothingWasSent() throws {
        let board = NSPasteboard(name: .init("yap-tests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("the user's own", forType: .string)
        guard board.string(forType: .string) == "the user's own" else {
            XCTAssertNil(Inserter.loadClipboard("words", board: board), "a clipboard that keeps nothing is never pasted")
            throw XCTSkip("There is no pasteboard server here")
        }
        let loaded = try XCTUnwrap(Inserter.loadClipboard("words", board: board))
        XCTAssertEqual(board.string(forType: .string), "words")
        XCTAssertTrue(loaded.isCurrent())
        loaded.putBack()
        XCTAssertEqual(board.string(forType: .string), "the user's own")
        XCTAssertFalse(loaded.isCurrent())
    }

    // MARK: Not holding up the keyboard

    func testAnAppThatHangsHoldsUpNothing() throws {
        let mac = Mac(), hands = Hands(), target = try remember(mac), hang = DispatchSemaphore(value: 0)
        let onMain = NSLock()
        var askedOnMain = false
        mac.onQuestion = { _ in
            if Thread.isMainThread { onMain.withLock { askedOnMain = true } }
            hang.wait()
        }
        var answers: [CaretTargetRefusal?] = [], captured: [Result<RetainedCaretTarget, CaretTargetRefusal>] = []
        let started = CACurrentMediaTime()
        hands.paster(mac).paste("words", into: target, exactSelection: false) { answers.append($0) }
        hands.paster(mac).capture { captured.append($0) }
        XCTAssertLessThan(CACurrentMediaTime() - started, 0.2, "the main thread waited")
        var turns = 0
        while answers.isEmpty || captured.isEmpty, CACurrentMediaTime() - started < 3 {
            settle(0.01)
            turns += 1
        }
        XCTAssertGreaterThan(turns, 5, "the main thread kept running")
        XCTAssertEqual(answers, [.unavailable])
        if case .failure(.unavailable) = try XCTUnwrap(captured.first) {} else { XCTFail("\(captured)") }
        // The app comes back to life: the user was told it did not work, so nothing is typed.
        for _ in 0..<20 { hang.signal() }
        settle(0.3)
        XCTAssertTrue(hands.pasted.isEmpty)
        XCTAssertEqual(answers.count, 1)
        XCTAssertEqual(captured.count, 1)
        XCTAssertFalse(onMain.withLock { askedOnMain })
    }

    // MARK: Picking a line

    private func scan(_ mac: Mac, _ hands: Hands, trailing: String = "") -> ScanToCursorController {
        ScanToCursorController(
            paster: hands.paster(mac), trailing: { trailing }, copy: { hands.copied.append($0) })
    }

    private func target(_ scan: ScanToCursorController) -> RetainedCaretTarget? {
        var answer: RetainedCaretTarget??
        scan.currentTarget { answer = .some($0) }
        wait { answer != nil }
        return answer ?? nil
    }

    func testALineGoesInAtTheCursor() throws {
        let mac = Mac(), hands = Hands(), scan = scan(mac, hands, trailing: " ")
        scan.aim(at: target(scan), live: ("Ambient", { hands.attached.append($0) }))
        XCTAssertEqual(scan.model.destination, .field("Notes · at cursor"))
        scan.model.read(["Invoice 4411", "Total 92.10"])
        let line = try XCTUnwrap(scan.model.lines.last)
        scan.pick(line)
        scan.pick(line)
        wait { scan.model.marks[line.id] == .inserted }
        XCTAssertEqual(hands.typed, ["Total 92.10 "], "a double-click is one line")
        XCTAssertNil(scan.model.notice)
        XCTAssertTrue(hands.copied.isEmpty && hands.attached.isEmpty)
    }

    func testALineIsCopiedWhenTheFieldIsNoLongerTheOne() throws {
        let changes: [(CaretTargetRefusal, (Mac) -> Void)] = [
            (.fieldChanged, { $0.element = Mac.field(2) }),
            (.appChanged, { $0.front?.pid = 50_002 }),
            (.secure, { $0.description.subrole = "AXSecureTextField" }),
            (.secure, { $0.secureInput = true }),
            (.selectionChanged, { $0.selectedText = "Monday" }),
            (.selectionChanged, { $0.selection = nil }),
        ]
        for (refusal, change) in changes {
            let mac = Mac(), hands = Hands(), scan = scan(mac, hands, trailing: " ")
            mac.selection = NSRange(location: 4, length: 6)
            mac.selectedText = "Friday"
            scan.aim(at: target(scan), live: nil)
            XCTAssertEqual(scan.model.destination, .field("Notes · replaces selection"))
            scan.model.read(["A line"])
            change(mac)
            scan.pick(try XCTUnwrap(scan.model.lines.first))
            wait(refusal.reason) { scan.model.notice != nil }
            XCTAssertEqual(hands.typed, [], refusal.reason)
            XCTAssertEqual(hands.copied, ["A line"], refusal.reason)
            XCTAssertEqual(scan.model.marks.values.first, .copied)
            XCTAssertEqual(scan.model.notice, "\(refusal.reason). Copied instead.")
        }
    }

    func testClosingWhileTheFieldIsBeingRememberedOpensNothing() {
        let mac = Mac(), hands = Hands(), scan = scan(mac, hands)
        scan.open(fallback: nil, live: nil)
        XCTAssertTrue(scan.isActive)
        XCTAssertFalse(scan.isVisible)
        scan.hide()
        XCTAssertFalse(scan.isActive)
        settle(0.3)
        XCTAssertFalse(scan.isVisible)
        XCTAssertEqual(scan.model.destination, .clipboard)
    }

    func testWithoutAFieldALineGoesToAmbientOrTheClipboard() throws {
        let mac = Mac(), hands = Hands(), scan = scan(mac, hands)
        mac.hasFocus = false
        scan.aim(at: target(scan), live: ("Ambient", { hands.attached.append($0) }))
        XCTAssertEqual(scan.model.destination.label, "Ambient")
        scan.model.read(["A line"])
        scan.pick(try XCTUnwrap(scan.model.lines.first))
        XCTAssertEqual(hands.attached, ["A line"])
        scan.aim(at: target(scan), live: nil)
        XCTAssertEqual(scan.model.destination, .clipboard)
        scan.model.read(["A line"])
        scan.pick(try XCTUnwrap(scan.model.lines.first))
        XCTAssertEqual(hands.copied, ["A line"])
        XCTAssertEqual(hands.typed, [])
    }

    // MARK: Lines

    func testLinesHoldStillUnderThePointerAndThroughABlur() {
        let model = ScanToCursorModel()
        model.read(["One", "Two", "One"])
        XCTAssertEqual(model.lines.map(\.text), ["One", "Two", "One"])
        XCTAssertEqual(Set(model.lines.map(\.id)).count, 3)
        model.isPointing = true
        model.read(["Something else"])
        XCTAssertEqual(model.lines.count, 3)
        model.isPointing = false
        model.read([])
        model.read([])
        XCTAssertEqual(model.lines.count, 3)
        model.read([])
        XCTAssertTrue(model.lines.isEmpty)
    }

    func testLinesReadDownThePage() {
        func found(_ text: String, _ x: CGFloat, _ y: CGFloat, _ confidence: Float = 0.9) -> ScanText.Found {
            .init(text: text, confidence: confidence, box: CGRect(x: x, y: y, width: 0.3, height: 0.05))
        }
        XCTAssertEqual(
            ScanText.lines([
                found("Total", 0.1, 0.2), found("92.10", 0.6, 0.21), found("  Invoice \n 4411 ", 0.1, 0.8),
                found("smudge", 0.1, 0.5, 0.2), found("—·—", 0.1, 0.6),
            ]), ["Invoice 4411", "Total", "92.10"])
        XCTAssertEqual(ScanText.lines((0..<90).map { found("Line \($0)", 0.1, CGFloat($0) / 10) }).count, ScanText.maxLines)
    }

    func testPrintedTextIsRead() throws {
        let image = try Self.page(["Meeting moved to Thursday", "Room 204"])
        let lines: [String]
        do { lines = try ScanText.recognize(image) } catch { throw XCTSkip("Vision can’t run here: \(error.localizedDescription)") }
        XCTAssertEqual(lines, ["Meeting moved to Thursday", "Room 204"])
    }

    private static func page(_ lines: [String]) throws -> CGImage {
        let size = NSSize(width: 900, height: 360)
        let image = NSImage(size: size, flipped: true) { rect in
            NSColor.white.setFill()
            rect.fill()
            for (row, line) in lines.enumerated() {
                (line as NSString).draw(
                    at: NSPoint(x: 60, y: 60 + row * 110),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 52), .foregroundColor: NSColor.black])
            }
            return true
        }
        return try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    // MARK: Camera

    func testReadingAPagePrefersTheIPhone() {
        let mac = QuickCaptureDevice(id: "mac", name: "FaceTime HD Camera", isContinuity: false)
        let phone = QuickCaptureDevice(id: "phone", name: "iPhone Camera", isContinuity: true)
        XCTAssertEqual(QuickCaptureCamera.preferred([mac, phone], remembered: nil, continuityFirst: true), phone)
        XCTAssertEqual(QuickCaptureCamera.preferred([mac], remembered: nil, continuityFirst: true), mac)
        XCTAssertEqual(QuickCaptureCamera.preferred([mac, phone], remembered: "mac", continuityFirst: true), mac)
        XCTAssertEqual(QuickCaptureCamera.preferred([mac, phone], remembered: nil), mac)
    }

    private func frame() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer)
        return try XCTUnwrap(buffer)
    }

    /// A tap that reads into `model`, as the scan panel's does. `read` stands in for Vision.
    private func tap(_ model: ScanToCursorModel, read: @escaping () -> [String]?) -> CameraFrameTap {
        CameraFrameTap(
            every: 0, read: { _ in read() }, deliver: { model.read($0) }, onRenew: { model.clearLines() })
    }

    func testTextReadBeforeTheCameraClosedIsDropped() throws {
        let model = ScanToCursorModel(), frame = try frame()
        let reading = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        let tap = tap(model) {
            reading.signal()
            finish.wait()
            return ["From the last scan"]
        }
        // Closed; closed and opened again; lost and another opened.
        for reopens in [false, true] {
            tap.begin(tap.renew())
            tap.queue.async { tap.receive(frame) }
            XCTAssertEqual(reading.wait(timeout: .now() + 5), .success)
            let next = tap.renew()
            if reopens { tap.begin(next) }
            finish.signal()
            tap.queue.sync {}
            settle(0.1)
            XCTAssertTrue(model.lines.isEmpty, "reopens: \(reopens)")
        }
        // The one now open is read.
        tap.queue.async { tap.receive(frame) }
        finish.signal()
        wait { model.lines.map(\.text) == ["From the last scan"] }
    }

    func testAnAnswerAlreadyOnItsWayIsDropped() throws {
        let model = ScanToCursorModel(), frame = try frame()
        let tap = tap(model) { ["From the last scan"] }
        tap.begin(tap.renew())
        // Read, and handed to the main thread, which has not come to it.
        tap.queue.sync { tap.receive(frame) }
        tap.renew()
        settle(0.1)
        XCTAssertTrue(model.lines.isEmpty)
    }

    func testAFrameLeftFromTheLastCameraIsNotRead() throws {
        let model = ScanToCursorModel(), frame = try frame()
        var reads = 0
        let tap = tap(model) { reads += 1; return ["Old"] }
        tap.queue.sync { tap.receive(frame) }
        let first = tap.renew()
        tap.begin(first)
        // The next is asked for but not open yet, and a late answer about the first changes nothing.
        let second = tap.renew()
        XCTAssertGreaterThan(second, first)
        tap.begin(first)
        tap.queue.sync { tap.receive(frame) }
        settle(0.05)
        XCTAssertTrue(model.lines.isEmpty)
        XCTAssertEqual(reads, 1, "nothing is read before a camera was open")
        tap.begin(second)
        tap.queue.sync { tap.receive(frame) }
        settle(0.05)
        XCTAssertEqual(model.lines.map(\.text), ["Old"])
    }

    func testLosingTheCameraClearsItsLinesEvenUnderThePointer() {
        let model = ScanToCursorModel()
        let tap = tap(model) { nil }
        model.read(["A line"])
        model.isPointing = true
        tap.renew()
        XCTAssertTrue(model.lines.isEmpty)
        model.read(["Another"])
        XCTAssertEqual(model.lines.map(\.text), ["Another"])
    }

    func testClosingTheCameraRenewsTheReading() {
        var renewed = 0
        let tap = CameraFrameTap(every: 0, read: { _ in nil }, deliver: { _ in }, onRenew: { renewed += 1 })
        var system = QuickCaptureCameraSystem()
        system.isSupported = { true }
        system.authorization = { .authorized }
        system.discover = { [] }
        let camera = QuickCaptureCamera(system: system, frames: tap)
        camera.start()
        XCTAssertGreaterThan(renewed, 0)
        let opened = renewed
        camera.stop()
        XCTAssertGreaterThan(renewed, opened)
        let closed = renewed
        camera.start()
        XCTAssertGreaterThan(renewed, closed)
        camera.stop()
    }

    // MARK: Rewrite

    private func rewrite(
        _ mac: Mac, _ hands: Hands, answer: String?, outcome: @escaping (SelectionRewriteCapsule.Outcome) -> Void
    ) -> SelectionRewriteCapsule {
        let capsule = SelectionRewriteCapsule(
            paster: hands.paster(mac), rewrite: { _, _ in answer },
            caret: { _, _ in
                XCTAssertFalse(Thread.isMainThread)
                return nil
            },
            copy: { hands.copied.append($0) })
        capsule.panel.alphaValue = 0.01
        capsule.onOutcome = outcome
        return capsule
    }

    private func settle(_ seconds: TimeInterval = 0.1) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func selected() -> Mac {
        let mac = Mac()
        mac.selection = NSRange(location: 4, length: 12)
        mac.selectedText = " teh meeting\n"
        return mac
    }

    func testARewriteReplacesTheSelectionOnlyWhenAccepted() {
        let mac = selected(), hands = Hands()
        var outcomes: [SelectionRewriteCapsule.Outcome] = []
        let capsule = rewrite(mac, hands, answer: "The meeting.") { outcomes.append($0) }
        capsule.begin(atCaret: true)
        XCTAssertTrue(capsule.isActive)
        XCTAssertFalse(capsule.isReady, "Return still belongs to the app")
        wait { capsule.isReady }
        XCTAssertEqual(capsule.model.phase, .ready(" The meeting.\n"))
        XCTAssertTrue(capsule.isReady)
        XCTAssertEqual(hands.typed, [])
        XCTAssertFalse(capsule.panel.isKeyWindow)
        capsule.accept()
        capsule.accept()
        capsule.dismiss()
        XCTAssertTrue(capsule.isActive, "it was accepted, and is on its way")
        wait { !capsule.isActive }
        XCTAssertEqual(hands.typed, [" The meeting.\n"])
        XCTAssertEqual(outcomes, [.replaced])

        capsule.begin(atCaret: true)
        wait { capsule.isReady }
        capsule.dismiss()
        capsule.accept()
        // Dismissed before the selection was even read.
        capsule.begin(atCaret: true)
        capsule.dismiss()
        XCTAssertFalse(capsule.isActive)
        settle()
        XCTAssertNil(capsule.model.phase)
        XCTAssertEqual(hands.typed.count, 1)
        XCTAssertEqual(outcomes, [.replaced], "dismissing says nothing")
        settle(0.5)
        XCTAssertFalse(capsule.panel.isVisible)
    }

    func testARewriteIsCopiedWhenTheSelectionIsNoLongerTheSame() {
        let changes: [(CaretTargetRefusal, (Mac) -> Void)] = [
            (.selectionChanged, { $0.selection = NSRange(location: 4, length: 0) }),
            (.selectionChanged, { $0.selectedText = "other words!" }),
            (.fieldChanged, { $0.element = Mac.field(3) }),
            (.secure, { $0.secureInput = true }),
        ]
        for (refusal, change) in changes {
            let mac = selected(), hands = Hands()
            var outcomes: [SelectionRewriteCapsule.Outcome] = []
            let capsule = rewrite(mac, hands, answer: "The meeting.") { outcomes.append($0) }
            capsule.begin(atCaret: false)
            wait { capsule.isReady }
            change(mac)
            capsule.accept()
            wait { !capsule.isActive }
            XCTAssertEqual(outcomes, [.copied(refusal)])
            XCTAssertEqual(hands.typed, [])
            XCTAssertEqual(hands.copied, [" The meeting.\n"])
            capsule.panel.orderOut(nil)
        }
    }

    func testARewriteThatCannotBeMadeChangesNothing() {
        let hands = Hands()
        func outcome(_ mac: Mac, answer: String?) -> SelectionRewriteCapsule.Outcome? {
            var last: SelectionRewriteCapsule.Outcome?
            let capsule = rewrite(mac, hands, answer: answer) { last = $0 }
            capsule.begin(atCaret: true)
            wait { last != nil }
            XCTAssertFalse(capsule.isActive)
            capsule.panel.orderOut(nil)
            return last
        }
        XCTAssertEqual(outcome(Mac(), answer: "x"), .failed("Select some text to rewrite"))
        XCTAssertEqual(outcome(selected(), answer: nil), .failed("The local AI model didn’t answer"))
        XCTAssertEqual(outcome(selected(), answer: "teh meeting"), .unchanged)
        let secret = selected()
        secret.description.subrole = "AXSecureTextField"
        XCTAssertEqual(outcome(secret, answer: "x"), .failed(CaretTargetRefusal.secure.reason))
        let long = selected()
        long.selection = NSRange(location: 0, length: 90_000)
        XCTAssertEqual(outcome(long, answer: "x"), .failed("That’s too much text to rewrite"))
        XCTAssertTrue(hands.typed.isEmpty && hands.copied.isEmpty)
    }

    // MARK: Keys

    func testReturnIsTakenOnlyWhileThereIsARewrite() throws {
        let monitor = HotkeyMonitor(specs: [try HotkeySpec.parse("fn")])
        var ready = false, taken = 0, passed = 0
        monitor.onReturn = { if ready { taken += 1 }; return ready }
        monitor.onReturnPassedThrough = { passed += 1 }
        func press(_ type: CGEventType, flags: CGEventFlags = [], repeats: Bool = false) -> Bool {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: type == .keyDown)!
            event.flags = flags
            event.setIntegerValueField(.keyboardEventAutorepeat, value: repeats ? 1 : 0)
            return monitor.handle(type: type, event: event)
        }
        XCTAssertFalse(press(.keyDown))
        XCTAssertFalse(press(.keyUp))
        ready = true
        XCTAssertFalse(press(.keyDown, flags: .maskShift), "a line break in the field")
        XCTAssertFalse(press(.keyUp))
        XCTAssertTrue(press(.keyDown))
        ready = false
        XCTAssertTrue(press(.keyDown, repeats: true), "the same press must not send a message")
        XCTAssertTrue(press(.keyUp))
        XCTAssertFalse(press(.keyDown))
        XCTAssertEqual(taken, 1)
        XCTAssertEqual(passed, 3)
    }

    func testTheShortcutsAreOffUntilSetAndClashWithNothing() throws {
        XCTAssertNil(Config().rewriteSelectionHotkey)
        XCTAssertNil(Config().scanToCursorHotkey)
        let store = AppStore(config: Config(), state: DaemonState())
        store.setActionHotkey("cmd+opt+r", \.rewriteSelectionHotkey)
        store.setActionHotkey("cmd+opt+r", \.scanToCursorHotkey)
        XCTAssertNotNil(store.config.rewriteSelectionHotkey)
        XCTAssertNil(store.config.scanToCursorHotkey)
        XCTAssertTrue(store.hotkeyError?.contains("Rewrite Selection") == true)

        let monitor = HotkeyMonitor(
            specs: [try HotkeySpec.parse("fn")], rewriteSelectionSpec: try HotkeySpec.parse("cmd+opt+r"),
            scanToCursorSpec: try HotkeySpec.parse("cmd+opt+s"))
        var fired: [String] = []
        monitor.onRewriteSelection = { fired.append("rewrite") }
        monitor.onScanToCursor = { fired.append("scan") }
        for key: CGKeyCode in [15, 1] {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true))
            event.flags = [.maskCommand, .maskAlternate]
            XCTAssertTrue(monitor.handle(type: .keyDown, event: event))
        }
        XCTAssertEqual(fired, ["rewrite", "scan"])
    }

    // MARK: Pictures

    /// PNGs in $TMPDIR/yap-caret-previews.
    func testThePanelsRender() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-caret-previews")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let page = NSImage(cgImage: try Self.page(["Meeting moved to Thursday", "Room 204"]), size: NSSize(width: 900, height: 360))
        func write<V: View>(_ view: V, _ size: CGSize, _ name: String) throws {
            for dark in [false, true] {
                let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light)
                    .background(dark ? Color(white: 0.16) : Color(white: 0.95)))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                settle(0.4)
                host.layoutSubtreeIfNeeded()
                let picture = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: picture)
                try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                    .write(to: folder.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
                window.close()
            }
        }
        let model = ScanToCursorModel()
        model.destination = .field("Notes · at cursor")
        model.read(["Meeting moved to Thursday", "Room 204", "Bring the signed copies and the badge you were given at the front desk last week"])
        model.marks[model.lines[0].id] = .inserted
        let camera = QuickCaptureCamera()
        let scan = ScanToCursorView(model: model, camera: camera, onPick: { _ in }, onClose: {}, previewFrame: page)
        try write(scan, ScanToCursorController.panelSize, "scan")
        model.notice = "The text field changed. Copied instead."
        try write(scan, ScanToCursorController.panelSize, "scan-copied")

        for (name, phase) in [
            ("working", SelectionRewriteModel.Phase.working),
            ("ready", .ready("Can we move the review to Thursday? I’d like to have the numbers in hand before we decide.")),
            ("long", .ready(Array(repeating: "This sentence is here to make the rewrite long.", count: 20).joined(separator: " "))),
        ] {
            let rewrite = SelectionRewriteModel()
            rewrite.phase = phase
            let height = SelectionRewriteCapsule.height(for: phase) + CaretPlacement.margin * 2 + 6
            rewrite.placement = CaretPlacement(
                frame: CGRect(x: 0, y: 0, width: SelectionRewriteCapsule.width, height: height), side: .below, edge: .leading)
            try write(
                SelectionRewriteView(model: rewrite), CGSize(width: SelectionRewriteCapsule.width, height: height), "rewrite-\(name)")
        }
    }
}
