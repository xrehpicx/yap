import SwiftUI
import UIKit
import XCTest
import YapCore

/// The note card on Yap Keyboard's real controller, typing into a real `UITextView`: what the keys
/// write goes in the note and not in the field, and neither Privacy Lock nor a password field lets
/// anything of it be seen.
///
/// `run-on-simulator.sh` compiles these with the keyboard's sources. The field, the host and the
/// finger are those of `YapKeyboardTypingAPIHostedTests`.
@MainActor
final class YapKeyboardNoteHostedTests: XCTestCase {
    private var store: YapSharedStore!
    private var storeFolder: URL!
    private var defaultsSuite: String!
    private var field: Field!
    private var originalProxy: IMP?
    private var originalAccess: IMP?
    private var hosts: [Host] = []

    override func setUp() async throws {
        try await super.setUp()
        let id = UUID().uuidString
        let parent = ProcessInfo.processInfo.environment["YAP_KEYBOARD_TESTS_STORES"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        storeFolder = parent.appendingPathComponent("yap-keyboard-note-store-\(id)", isDirectory: true)
        defaultsSuite = "com.yap-dictate.ios.keyboard-tests.\(id)"
        store = YapSharedStore(
            customContainerURL: storeFolder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)),
            enableDarwinNotifications: false
        )
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false)))
        store.writeBridgeHeartbeat(warmUntil: Date().addingTimeInterval(600))
        field = Field()
        let answer: @convention(block) (AnyObject) -> AnyObject = { [unowned self] _ in self.field }
        originalProxy = method_setImplementation(try proxyGetter(), imp_implementationWithBlock(answer))
    }

    override func tearDown() async throws {
        for host in hosts { host.controller.viewWillDisappear(false) }
        hosts = []
        if let originalProxy { method_setImplementation(try proxyGetter(), originalProxy) }
        if let originalAccess { method_setImplementation(try accessGetter(), originalAccess) }
        originalAccess = nil
        UserDefaults.standard.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: storeFolder)
        store = nil
        field = nil
        try await super.tearDown()
    }

    private func proxyGetter() throws -> Method {
        try XCTUnwrap(class_getInstanceMethod(
            UIInputViewController.self, #selector(getter: UIInputViewController.textDocumentProxy)
        ))
    }

    private func accessGetter() throws -> Method {
        try XCTUnwrap(class_getInstanceMethod(
            UIInputViewController.self, #selector(getter: UIInputViewController.hasFullAccess)
        ))
    }

    /// Every keyboard from here on has Full Access from its first moment on, as one that a user has
    /// given it. The test process has none.
    private func giveFullAccess() throws {
        let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
        originalAccess = method_setImplementation(try accessGetter(), imp_implementationWithBlock(yes))
    }

    // MARK: - The Field, the Host and the Finger

    /// A real text view, seen the way a keyboard sees one.
    private final class Field: NSObject, UITextDocumentProxy {
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        /// The app leaves out what would tell whether it is a password's.
        var saysWhatItIs = true
        override func responds(to selector: Selector!) -> Bool {
            (saysWhatItIs || NSStringFromSelector(selector) != "isSecureTextEntry") && super.responds(to: selector)
        }
        @objc var isSecureTextEntry = false
        @objc var keyboardType = UIKeyboardType.default
        @objc var textContentType: UITextContentType!
        @objc var returnKeyType = UIReturnKeyType.default
        @objc var autocapitalizationType = UITextAutocapitalizationType.sentences
        let identifier = UUID()

        var text: String { view.text }
        /// What UIKit has as marked, and would underline.
        var marked: String? { view.markedTextRange.flatMap(view.text(in:)) }
        var documentContextBeforeInput: String? {
            view.selectedTextRange.flatMap { view.textRange(from: view.beginningOfDocument, to: $0.start) }.flatMap(view.text(in:))
        }
        var documentContextAfterInput: String? {
            view.selectedTextRange.flatMap { view.textRange(from: $0.end, to: view.endOfDocument) }.flatMap(view.text(in:))
        }
        var selectedText: String? {
            view.selectedTextRange.flatMap(view.text(in:)).flatMap { $0.isEmpty ? nil : $0 }
        }
        var documentInputMode: UITextInputMode? { nil }
        @objc var documentIdentifier: UUID { identifier }
        var hasText: Bool { view.hasText }

        func adjustTextPosition(byCharacterOffset offset: Int) {
            guard let start = view.selectedTextRange?.start, let place = view.position(from: start, offset: offset) else { return }
            view.selectedTextRange = view.textRange(from: place, to: place)
        }
        func insertText(_ text: String) { view.insertText(text) }
        func deleteBackward() { view.deleteBackward() }
        func setMarkedText(_ markedText: String, selectedRange: NSRange) {
            view.setMarkedText(markedText, selectedRange: selectedRange)
        }
        func unmarkText() { view.unmarkText() }
    }

    @MainActor
    private final class Host {
        let controller: KeyboardViewController
        let container = UIView(frame: .zero)
        private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 900))

        init(store: YapSharedStore) {
            controller = KeyboardViewController(store: store)
            window.addSubview(container)
            window.isHidden = false
            let root: UIView = controller.view
            container.addSubview(root)
            root.frame = container.bounds
            root.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }

        func layOut(width: CGFloat = 402) {
            let height = controller.view.constraints.first {
                $0.firstItem === controller.view && $0.firstAttribute == .height && $0.priority == UILayoutPriority(999)
            }?.constant ?? 0
            for _ in 0..<2 {
                container.frame = CGRect(x: 0, y: 0, width: width, height: height)
                container.setNeedsLayout()
                container.layoutIfNeeded()
            }
        }

        var surface: YapKeyboardSurfaceController { controller.children.compactMap { $0 as? YapKeyboardSurfaceController }[0] }
        var session: YapKeyboardTypingSession { surface.session }
        var viewModel: KeyboardExtensionViewModel {
            Mirror(reflecting: controller).children.first { $0.label == "viewModel" }!.value as! KeyboardExtensionViewModel
        }
    }

    private final class Finger: UITouch {
        var point = CGPoint.zero
        var time: TimeInterval = 0
        override var timestamp: TimeInterval { time }
        override var majorRadius: CGFloat { 12 }
        override func location(in view: UIView?) -> CGPoint { point }
    }

    private func showKeyboard(_ mode: YapKeyboardDeckMode = .abc) -> Host {
        var preferences = YapKeyboardPreferences.default
        preferences.defaultDeckMode = mode
        XCTAssertTrue(store.saveKeyboardPreferences(preferences))
        let host = Host(store: store)
        hosts.append(host)
        host.controller.viewWillAppear(false)
        // At once, but on a Mac that is so busy that the settings are old by now.
        wait("the settings are read") { host.viewModel.knowsPrivacyLock }
        // What Full Access would have given it: the test process has none to say so.
        host.viewModel.hasFullAccess = true
        host.controller.viewDidAppear(false)
        host.layOut()
        return host
    }

    private func pump(_ seconds: TimeInterval = 0.02) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func wait(_ message: String, until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(4)
        while !condition(), Date() < deadline { pump(0.01) }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    private var clock: TimeInterval = YapKeyboardTypingSession.now()

    private func tap(_ host: Host, typing text: String) throws {
        let deck = host.surface.deck
        for character in text {
            let key = try XCTUnwrap(
                character == " " ? deck.snapshot.key(.space) : deck.snapshot.key(typing: String(character)), "\(character)"
            )
            clock = max(clock + 0.6, YapKeyboardTypingSession.now())
            let finger = Finger()
            finger.point = CGPoint(x: key.visualFrame.midX, y: key.visualFrame.midY)
            finger.time = clock
            deck.touchesBegan([finger], with: nil)
            finger.time = clock + 0.06
            deck.touchesEnded([finger], with: nil)
        }
    }

    private func save(picture host: Host, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["YAP_KEYBOARD_TESTS_PICTURES"], !folder.isEmpty else { return }
        pump(0.1)
        host.container.layoutIfNeeded()
        let size = host.container.bounds.size
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor(YapKeyboardThemeVariant.systemBackdrop(isDark: host.surface.deck.palette.isDark)).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            host.container.layer.render(in: context.cgContext)
        }
        try image.pngData()?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    // MARK: - The Card

    private var notes: YapNotesStore { YapNotesStore(store: store) }
    private var written: [String] { ((try? notes.load()) ?? []).map(\.text) }

    private func shopping() throws -> YapNote {
        let note = YapNote(
            text: "Shopping\n☐ milk\n☑ eggs\n☐ a very long line about bread that does not fit on one line of any iPhone",
            isTitled: true, createdAtMillis: 1
        )
        try notes.save([.put(note), .put(YapNote(text: "Ideas\nfor the trip", isTitled: true, isPinned: true, createdAtMillis: 2))])
        return note
    }

    /// The card, open on a note.
    private func open(_ note: YapNote, in host: Host) -> YapNoteCardModel {
        let drawers = host.session.drawers
        drawers.show(.notes)
        XCTAssertEqual(drawers.open, .notes)
        wait("the notes are read") { drawers.notes.page == .list }
        host.layOut()
        drawers.notes.openNote(note.id)
        wait("the note is open") { drawers.notes.page == .note }
        host.layOut()
        return drawers.notes
    }

    /// Everything on screen that can be read out, or touched.
    private func spoken(_ host: Host) -> String {
        func all(_ element: NSObject, _ depth: Int = 0) -> [String] {
            guard depth < 60 else { return [] }
            var words = [element.accessibilityLabel, element.accessibilityValue].compactMap { $0 }
            let children = (element.accessibilityElements as? [NSObject]) ?? []
            words += children.flatMap { all($0, depth + 1) }
            if let view = element as? UIView { words += view.subviews.flatMap { all($0, depth + 1) } }
            return words
        }
        return all(host.container).joined(separator: "|")
    }

    private func insert(_ host: Host) {
        guard let text = host.session.drawers.notes.textToInsert() else { return }
        host.surface.session.studio.insert(text)
    }

    func testANoteIsReadTickedAndTypedIntoTheField() throws {
        try giveFullAccess()
        let note = try shopping(), host = showKeyboard(), height = host.container.bounds.height
        host.session.drawers.show(.notes)
        wait("the notes are read") { host.session.drawers.notes.page == .list }
        host.layOut()
        pump(0.1)
        XCTAssertEqual(host.session.drawers.notes.shelf.map(\.title), ["Ideas", "Shopping"])
        XCTAssertEqual(host.container.bounds.height, height, "no taller than the keys")
        XCTAssertTrue(host.surface.deck.isHidden)
        try save(picture: host, "note-list")
        host.session.drawers.notes.openNote(note.id)
        let card = host.session.drawers.notes
        wait("the note is open") { card.page == .note }
        host.layOut()
        try save(picture: host, "note-open")

        card.tick(try XCTUnwrap(card.card?.lines[1]))
        wait("it is ticked") { card.card?.done == 2 }
        XCTAssertTrue(written.contains { $0.hasPrefix("Shopping\n☑ milk\n☑ eggs") })
        XCTAssertEqual(field.text, "", "and nothing is typed for that")

        card.select(try XCTUnwrap(card.card?.lines[2]))
        try save(picture: host, "note-line")
        insert(host)
        XCTAssertEqual(field.text, "eggs")
        card.select(try XCTUnwrap(card.card?.lines[2]))
        field.view.text = ""
        insert(host)
        XCTAssertTrue(field.text.hasPrefix("Shopping\n☑ milk"))
        host.session.drawers.close()
        XCTAssertFalse(host.surface.deck.isHidden)
    }

    func testTheKeysWriteInTheNoteAndNotInTheField() throws {
        try giveFullAccess()
        let note = try shopping()
        field.view.insertText("Hi ")
        let host = showKeyboard(), session = host.session
        let card = open(note, in: host)
        session.beginJotting()
        XCTAssertTrue(session.isJotting)
        XCTAssertTrue(session.silent.gate.isSensitiveField, "Silent & Fast Typing is for the text in the field")
        XCTAssertFalse(host.surface.deck.isHidden, "the letters are back")
        XCTAssertNil(session.drawers.open)
        XCTAssertEqual(card.draft?.isBox, true, "it goes on with the list")
        host.layOut()
        // The deck's own keys, the way a finger presses them.
        try tap(host, typing: "tea")
        XCTAssertEqual(card.draft?.before.lowercased(), "tea")
        try save(picture: host, "note-writing")
        XCTAssertEqual(field.text, "Hi ")
        // What the app says of its own field is no reason to stop.
        host.controller.textDidChange(nil)
        host.controller.selectionDidChange(nil)
        XCTAssertTrue(session.isJotting)
        session.returnKey(now: YapKeyboardTypingSession.now())
        XCTAssertEqual(card.draft?.text, "")
        // Delete at the start of the line takes nothing out of the field.
        for _ in 0..<3 {
            session.backspaceDown(now: YapKeyboardTypingSession.now())
            session.backspaceUp(now: YapKeyboardTypingSession.now())
        }
        XCTAssertEqual(field.text, "Hi ")
        try tap(host, typing: "jam")
        session.endJotting()
        XCTAssertEqual(session.drawers.open, .notes)
        XCTAssertFalse(session.isJotting)
        wait("both are written down") {
            self.written.contains { $0.lowercased().hasSuffix("\n☐ tea\n☐ jam") }
        }
        // And back in the field the keys type there.
        session.drawers.close()
        try tap(host, typing: "ok")
        XCTAssertEqual(field.text.lowercased(), "hi ok")
    }

    /// The names, the words and the sentences typed in a note are nobody's to learn.
    func testNothingIsLearnedOfWhatIsWrittenInANote() throws {
        try giveFullAccess()
        let note = try shopping(), host = showKeyboard(), session = host.session
        _ = open(note, in: host)
        session.beginJotting()
        XCTAssertNil(session.coordinator.personalModel)
        XCTAssertNil(session.coordinator.sentenceEngine)
        for _ in 0..<3 {
            for character in "zorblatt" { session.character(String(character), isShiftChord: false, now: YapKeyboardTypingSession.now()) }
            session.space(now: YapKeyboardTypingSession.now())
        }
        session.returnKey(now: YapKeyboardTypingSession.now())
        session.endJotting()
        XCTAssertNotNil(session.coordinator.personalModel)
        XCTAssertNotNil(session.coordinator.sentenceEngine)
        XCTAssertFalse(session.recentWriting.frequentWords(limit: 100).contains { $0.lowercased().contains("zorblatt") })
    }

    // MARK: - Shut

    func testPrivacyLockClearsTheCardAndTheScreen() throws {
        try giveFullAccess()
        let note = try shopping(), host = showKeyboard(), session = host.session
        for isWriting in [false, true] {
            let card = open(note, in: host)
            if isWriting {
                session.beginJotting()
                session.character("q", isShiftChord: false, now: YapKeyboardTypingSession.now())
            }
            pump(0.1)
            let before = written
            XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
            host.viewModel.reloadSettings()
            XCTAssertNil(session.drawers.open)
            XCTAssertEqual(card.page, .closed)
            XCTAssertNil(card.card)
            XCTAssertNil(card.draft)
            XCTAssertEqual(card.shelf, [])
            XCTAssertFalse(session.isJotting)
            XCTAssertFalse(host.surface.deck.isHidden)
            insert(host)
            XCTAssertEqual(field.text, "")
            host.layOut()
            pump(0.1)
            XCTAssertFalse(spoken(host).contains("milk"))
            session.drawers.show(.notes)
            XCTAssertNil(session.drawers.open)
            // The keys are the field's again.
            session.character("a", isShiftChord: false, now: YapKeyboardTypingSession.now())
            XCTAssertEqual(field.text.lowercased(), "a")
            field.view.text = ""
            host.controller.textDidChange(nil)
            XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
            host.viewModel.reloadSettings()
            XCTAssertEqual(written, before, "nothing was written")
        }
    }

    func testAPasswordFieldShutsTheNotes() throws {
        try giveFullAccess()
        let note = try shopping(), host = showKeyboard(), session = host.session
        let changes: [(String, () -> Void, () -> Void)] = [
            ("secure", { self.field.isSecureTextEntry = true }, { self.field.isSecureTextEntry = false }),
            ("code", { self.field.textContentType = .oneTimeCode }, { self.field.textContentType = nil }),
            ("keypad", { self.field.keyboardType = .numberPad }, { self.field.keyboardType = .default }),
            ("says nothing", { self.field.saysWhatItIs = false }, { self.field.saysWhatItIs = true })
        ]
        for (name, enter, leave) in changes {
            var card = open(note, in: host)
            enter()
            host.controller.textDidChange(nil)
            XCTAssertNil(session.drawers.open, name)
            XCTAssertNil(card.card, name)
            XCTAssertFalse(session.drawers.available.contains(.notes), name)
            session.drawers.show(.notes)
            XCTAssertNil(session.drawers.open, name)
            leave()
            host.controller.textDidChange(nil)

            // The app has not said that the field is another: it is asked at the tap.
            card = open(note, in: host)
            enter()
            insert(host)
            XCTAssertEqual(field.text, "", name)
            XCTAssertNil(card.card, name)
            leave()
            host.controller.textDidChange(nil)
            card = open(note, in: host)
            enter()
            session.beginJotting()
            XCTAssertFalse(session.isJotting, name)
            XCTAssertNil(card.draft, name)
            leave()
            host.controller.textDidChange(nil)
        }
    }

    func testALineIsNotTypedIntoAPasswordFieldThatComesUpUnderIt() throws {
        try giveFullAccess()
        let note = try shopping(), host = showKeyboard(), session = host.session
        _ = open(note, in: host)
        session.beginJotting()
        for character in "tea" { session.character(String(character), isShiftChord: false, now: YapKeyboardTypingSession.now()) }
        let before = written
        field.isSecureTextEntry = true
        host.controller.textDidChange(nil)
        XCTAssertFalse(session.isJotting)
        XCTAssertNil(session.drawers.notes.draft)
        XCTAssertEqual(field.text, "")
        XCTAssertTrue(session.policy.isRestricted, "the keys go by the field's rules again")
        pump(0.1)
        XCTAssertEqual(written, before)
        field.isSecureTextEntry = false
        host.controller.textDidChange(nil)
        wait("it waited") { self.written.contains { $0.lowercased().hasSuffix("\n☐ tea") } }
    }

    // MARK: - Speaking

    func testWhatIsSaidIntoANoteIsYapsToWriteAndNeverTyped() throws {
        try giveFullAccess()
        let note = try shopping()
        for mode in [YapKeyboardDeckMode.abc, .voice] {
            let host = showKeyboard(mode), session = host.session
            let card = open(note, in: host)
            host.viewModel.refreshSession()
            host.viewModel.dictateNote(try XCTUnwrap(card.noteToDictateInto()))
            let request = try XCTUnwrap(store.loadPendingKeyboardRequest())
            XCTAssertEqual(request.noteID, note.id)
            let command = try XCTUnwrap(store.consumePendingKeyboardCommand())
            XCTAssertEqual(command.noteID, note.id)
            XCTAssertEqual(command.action, .startDictation)
            XCTAssertEqual(card.dictating, note.id)
            store.saveKeyboardSession(YapKeyboardSessionState(status: .listening, partialText: "buy tea", requestId: request.id))
            host.viewModel.refreshSession()
            pump(0.1)
            XCTAssertEqual(session.drawers.open, .notes, "the card stays: \(mode)")
            XCTAssertEqual(field.text, "", "no ink: \(mode)")
            host.layOut()
            try save(picture: host, "note-dictating-\(mode)")
            host.viewModel.dictateNote(note.id)
            XCTAssertEqual(store.consumePendingKeyboardCommand()?.action, .stopDictation)
            // Yap has written it, and says no more than that.
            let longer = try XCTUnwrap(try notes.load().first { $0.id == note.id }?.adding("Buy tea"))
            try notes.save([.put(longer)])
            store.saveKeyboardSession(YapKeyboardSessionState(status: .completed, requestId: request.id))
            host.viewModel.refreshSession()
            XCTAssertNil(card.dictating)
            XCTAssertNil(host.viewModel.pendingText)
            XCTAssertNil(host.viewModel.lastResult)
            wait("the card has it") { card.card?.lines.last?.text == "Buy tea" }
            XCTAssertEqual(field.text, "")
            host.controller.viewWillDisappear(false)
            hosts.removeAll { $0 === host }
        }
    }

    func testAPasswordFieldEndsADictationIntoANote() throws {
        try giveFullAccess()
        let note = try shopping(), host = showKeyboard()
        _ = open(note, in: host)
        host.viewModel.refreshSession()
        host.viewModel.dictateNote(note.id)
        let request = try XCTUnwrap(store.loadPendingKeyboardRequest())
        store.saveKeyboardSession(YapKeyboardSessionState(status: .listening, partialText: "buy tea", requestId: request.id))
        host.viewModel.refreshSession()
        _ = store.consumePendingKeyboardCommand()
        field.isSecureTextEntry = true
        host.controller.textDidChange(nil)
        XCTAssertEqual(store.consumePendingKeyboardCommand()?.action, .stopDictation, "the microphone closes")
        XCTAssertEqual(host.viewModel.liveText, "", "and none of it is on the bar")
        XCTAssertEqual(field.text, "")
        // Nor can one be started there.
        store.saveKeyboardSession(YapKeyboardSessionState(status: .completed, requestId: request.id))
        host.viewModel.refreshSession()
        host.viewModel.dictateNote(note.id)
        XCTAssertNil(store.consumePendingKeyboardCommand())
    }

    // MARK: - Without Full Access

    func testWithoutFullAccessTheCardWorksAndTouchesNoFile() throws {
        let note = try shopping(), before = written
        let host = showKeyboard(), session = host.session, card = session.drawers.notes
        XCTAssertFalse(session.drawers.hasStorage, "the test process has none")
        session.drawers.show(.notes)
        XCTAssertEqual(card.page, .note)
        XCTAssertTrue(card.isScratch)
        XCTAssertNotEqual(card.card?.id, note.id)
        XCTAssertNil(card.noteToDictateInto())
        session.beginJotting()
        for character in "tea" { session.character(String(character), isShiftChord: false, now: YapKeyboardTypingSession.now()) }
        session.endJotting()
        host.layOut()
        try save(picture: host, "note-scratch")
        XCTAssertEqual(card.card?.title.lowercased(), "tea")
        insert(host)
        XCTAssertEqual(field.text.lowercased(), "tea")
        host.controller.didReceiveMemoryWarning()
        XCTAssertNil(session.drawers.open)
        XCTAssertNil(card.card)
        pump(0.1)
        XCTAssertEqual(written, before)
    }
}
