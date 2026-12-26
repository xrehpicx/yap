import SwiftUI
import UIKit
import XCTest
import YapCore

/// Live ink, the chip from elsewhere and the words for a field, on Yap Keyboard's real
/// controller. It types into a real `UITextView`, so what is marked is what UIKit marks, and
/// into one whose app makes a mess of that.
///
/// `run-on-simulator.sh` compiles these with the keyboard's sources, next to
/// `YapKeyboardHostedLayoutTests`, which says how the host was read off the real one.
@MainActor
final class YapKeyboardTypingAPIHostedTests: XCTestCase {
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
        storeFolder = parent.appendingPathComponent("yap-keyboard-typing-store-\(id)", isDirectory: true)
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

    /// A clipboard that counts what it is asked.
    @MainActor
    private final class Clipboard: YapIncomingClipboard {
        var count = 1
        private(set) var looks = 0
        private(set) var detections = 0
        private(set) var reads = 0
        var changeCount: Int { looks += 1; return count }
        func detect(_ answer: @escaping @MainActor (Set<YapClipboardPattern>) -> Void) { detections += 1; answer([.webURL]) }
        func read(_ answer: @escaping @MainActor (String?) -> Void) { reads += 1; answer("https://yap.app") }
    }

    /// A real text view, seen the way a keyboard sees one.
    private final class Field: NSObject, UITextDocumentProxy {
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        /// The app leaves out what would tell whether it is a password's.
        var saysWhatItIs = true
        private(set) var unmarks = 0
        override func responds(to selector: Selector!) -> Bool {
            (saysWhatItIs || NSStringFromSelector(selector) != "isSecureTextEntry") && super.responds(to: selector)
        }
        /// The app types each version of marked text after the one before.
        var pilesUp = false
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
            if pilesUp { view.insertText(markedText) } else { view.setMarkedText(markedText, selectedRange: selectedRange) }
        }
        func unmarkText() { unmarks += 1; view.unmarkText() }
    }

    @MainActor
    private final class Host {
        let controller: KeyboardViewController
        let container = UIView(frame: .zero)
        private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 900))

        init(store: YapSharedStore, clipboard: Clipboard? = nil) {
            controller = KeyboardViewController(store: store)
            controller.incomingClipboard = clipboard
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

    private func showKeyboard(
        clipboard: Clipboard? = nil, _ change: (inout YapKeyboardPreferences) -> Void = { _ in }
    ) -> Host {
        var preferences = YapKeyboardPreferences.default
        preferences.defaultDeckMode = .abc
        change(&preferences)
        XCTAssertTrue(store.saveKeyboardPreferences(preferences))
        let host = Host(store: store, clipboard: clipboard)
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

    /// The microphone is held, and Yap answers.
    private func dictate(_ host: Host) throws -> UUID {
        host.viewModel.refreshSession()
        host.viewModel.voiceHoldBegan()
        return try XCTUnwrap(store.loadPendingKeyboardRequest(), "it did not start").id
    }

    private func hear(_ words: String, _ host: Host, _ request: UUID) {
        store.saveKeyboardSession(YapKeyboardSessionState(status: .listening, partialText: words, requestId: request))
        host.viewModel.refreshSession()
        host.controller.textDidChange(nil)
    }

    private func finish(_ words: String, _ host: Host, _ request: UUID) {
        host.viewModel.voiceHoldEnded()
        store.saveKeyboardSession(YapKeyboardSessionState(
            status: .completed, finalText: words, finalTextId: UUID(), requestId: request
        ))
        host.viewModel.refreshSession()
        host.controller.textDidChange(nil)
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

    // MARK: - Follow-Ups

    /// Types with the deck's own keys, with the app calling back for each as a real one does.
    private func write(_ text: String, _ host: Host) throws {
        for letter in text {
            try tap(host, typing: String(letter))
            host.controller.textDidChange(nil)
        }
        XCTAssertEqual(field.text.lowercased(), text)
    }

    /// The app's own Send button: the field is empty, and the keyboard is only told that it changed.
    private func send(_ host: Host) {
        field.view.text = ""
        host.controller.textDidChange(nil)
    }

    private func followUps(_ host: Host) -> [String] { host.session.followUps.chips.map(\.text) }

    func testASentMessageBringsFollowUpsUntilTheNextLetter() throws {
        try giveFullAccess()
        let host = showKeyboard(), session = host.session
        try write("on my way", host)
        XCTAssertEqual(followUps(host), [])
        send(host)
        XCTAssertEqual(followUps(host), [], "not before the field has settled")
        wait("the follow-ups are there") { !self.followUps(host).isEmpty }
        XCTAssertEqual(followUps(host), ["See you soon!", "Need anything?", "Text me if anything changes"])
        pump(0.15)
        host.layOut()
        try save(picture: host, "follow-ups-light")
        host.container.overrideUserInterfaceStyle = .dark
        pump(0.15)
        host.layOut()
        try save(picture: host, "follow-ups-dark")

        session.followUpTapped(slot: 0)
        XCTAssertEqual(field.text, "See you soon! ")
        XCTAssertEqual(followUps(host), [])
        host.controller.textDidChange(nil)
        session.backspaceDown(now: YapKeyboardTypingSession.now())
        session.backspaceUp(now: YapKeyboardTypingSession.now())
        XCTAssertEqual(field.text, "", "one Backspace takes all of it out")
        host.controller.textDidChange(nil)
        pump(0.5)
        XCTAssertEqual(followUps(host), [], "that was no send")

        try write("on my way", host)
        send(host)
        wait("they are there again") { !self.followUps(host).isEmpty }
        XCTAssertFalse(followUps(host).contains("See you soon!"), "it was taken back out")
        try tap(host, typing: "h")
        XCTAssertEqual(followUps(host), [], "in the same turn")
    }

    func testDictatedMessagesAreLearnedFromAndKept() throws {
        try giveFullAccess()
        let host = showKeyboard()
        func say(_ words: String) throws {
            let request = try dictate(host)
            finish(words, host, request)
            XCTAssertEqual(field.text, words + " ")
            pump(0.4)
            host.controller.textDidChange(nil)
            send(host)
            pump(0.5)
        }
        for _ in 0..<2 {
            try say("The blue one.")
            try say("In a medium please.")
            host.session.followUps.forget()
            host.controller.textDidChange(nil)
        }
        try say("The blue one.")
        wait("what was said twice before") { self.followUps(host) == ["In a medium please."] }
        XCTAssertFalse(host.viewModel.showsResultActions, "Undo makes room: the dictation is gone from the field")
        host.controller.viewWillDisappear(false)
        let file = YapFollowUpStore.storageURL(inContainer: store.containerURL)
        wait("it is saved") { ((try? String(contentsOf: file, encoding: .utf8)) ?? "").contains("In a medium please.") }
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("blue one"))
    }

    func testNoFollowUpsUnderPrivacyLockOrInAPrivateField() throws {
        try giveFullAccess()
        let host = showKeyboard()
        try write("on my way", host)
        send(host)
        wait("they are there") { !self.followUps(host).isEmpty }
        pump(0.15)
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        // The keyboard has not heard yet.
        host.session.followUpTapped(slot: 0)
        XCTAssertEqual(field.text, "")
        XCTAssertEqual(followUps(host), [])
        host.session.isPrivacyLocked = true
        try write("on my way", host)
        send(host)
        pump(0.6)
        XCTAssertEqual(followUps(host), [])

        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        host.session.isPrivacyLocked = false
        host.controller.textDidChange(nil)
        try write("on my way", host)
        send(host)
        wait("they are back") { !self.followUps(host).isEmpty }
        field.isSecureTextEntry = true
        host.controller.textDidChange(nil)
        XCTAssertEqual(followUps(host), [])
        XCTAssertFalse(host.session.followUps.isOpen)
        field.isSecureTextEntry = false
        field.returnKeyType = .search
        host.controller.textDidChange(nil)
        XCTAssertFalse(host.session.followUps.isOpen)
        field.returnKeyType = .send
        host.controller.textDidChange(nil)
        XCTAssertTrue(host.session.followUps.isOpen)
        XCTAssertTrue(host.session.followUps.returnSends)
        store.updateKeyboardPreferences { $0.suggestsFollowUps = false }
        host.viewModel.reloadKeyboardPreferences()
        wait("the switch is off") { !host.session.followUps.isOpen }
    }

    // MARK: - Live Ink

    func testADictationIsInTheFieldWhileItIsTakenAndUndoTakesItOut() throws {
        field.view.insertText("Note: ")
        let host = showKeyboard()
        let request = try dictate(host)
        for words in ["hello", "hello wor", "hello world"] {
            hear(words, host, request)
            XCTAssertEqual(field.text, "Note: " + words)
            XCTAssertEqual(field.marked, words)
            XCTAssertEqual(host.session.coordinator.shadowEngine.shadow.tail, field.text)
        }
        XCTAssertEqual(host.viewModel.liveText, "hello world", "the bar goes on saying what is going on")
        try save(picture: host, "ink-listening")
        finish("Hello, world.", host, request)
        XCTAssertEqual(field.text, "Note: Hello, world. ")
        XCTAssertNil(field.marked)
        XCTAssertEqual(host.viewModel.lastResult, "Hello, world.")
        XCTAssertTrue(host.viewModel.showsResultActions)
        pump(0.5)
        XCTAssertEqual(field.text, "Note: Hello, world. ", "nothing is put right that was right")
        XCTAssertTrue(host.viewModel.canUndo)
        host.session.studio.onUndo?()
        XCTAssertEqual(field.text, "Note: ")
    }

    func testAFlickOrTheCrossLeavesTheFieldAsItWas() throws {
        field.view.insertText("Note: ")
        let host = showKeyboard()
        hear("never mind", host, try dictate(host))
        XCTAssertEqual(field.marked, "never mind")
        host.viewModel.voiceCancelled()
        XCTAssertEqual(field.text, "Note: ")
        XCTAssertNil(field.marked)
        XCTAssertNil(store.loadPendingKeyboardRequest())
        try tap(host, typing: "ok")
        XCTAssertEqual(field.text, "Note: ok")
    }

    func testTypingKeepsTheWordsAndTheRestOfTheDictationFollows() throws {
        let host = showKeyboard()
        let request = try dictate(host)
        hear("Hello world", host, request)
        try tap(host, typing: "x")
        XCTAssertEqual(field.text, "Hello world x")
        XCTAssertNil(field.marked)
        // What is heard from here on is on the bar alone.
        hear("Hello world and more", host, request)
        XCTAssertEqual(field.text, "Hello world x")
        finish("Hello, world. And more.", host, request)
        XCTAssertEqual(field.text, "Hello world x And more. ")
        XCTAssertNil(host.viewModel.pendingText)
    }

    func testWordsHeardDifferentlyInTheEndAreAskedAbout() throws {
        let host = showKeyboard()
        let request = try dictate(host)
        hear("Ice cream", host, request)
        try tap(host, typing: "x")
        finish("I scream. Loudly.", host, request)
        XCTAssertEqual(field.text, "Ice cream x")
        XCTAssertEqual(host.viewModel.pendingText, "I scream. Loudly.")
    }

    func testTheWordsStayWhenTheKeyboardGoesAwayOrYapFails() throws {
        let host = showKeyboard()
        var request = try dictate(host)
        hear("Do not lose this", host, request)
        store.saveKeyboardSession(YapKeyboardSessionState(status: .error, errorMessage: "No", requestId: request))
        host.viewModel.refreshSession()
        XCTAssertEqual(field.text, "Do not lose this")
        XCTAssertNil(field.marked)

        host.controller.textDidChange(nil)
        field.view.insertText(" ")
        host.controller.textDidChange(nil)
        request = try dictate(host)
        hear("nor this", host, request)
        XCTAssertEqual(field.marked, "nor this")
        host.controller.viewWillDisappear(false)
        XCTAssertEqual(field.text, "Do not lose this nor this")
        XCTAssertNil(field.marked)
        XCTAssertNil(store.loadPendingKeyboardRequest()?.anchor, "another keyboard has to ask before it types it again")
    }

    /// Listening that began by itself and heard nothing in the end leaves nothing behind.
    func testNoiseIsNotLeftInTheFieldByListeningNobodyAskedFor() throws {
        let host = showKeyboard { $0.autoListenOnKeyboardOpen = true }
        host.viewModel.refreshSession()
        host.viewModel.autoListenIfReady(isQwerty: false)
        let request = try XCTUnwrap(store.loadPendingKeyboardRequest()).id
        hear("mm", host, request)
        XCTAssertEqual(field.marked, "mm")
        store.saveKeyboardSession(YapKeyboardSessionState(status: .idle, requestId: request))
        host.viewModel.refreshSession()
        XCTAssertEqual(field.text, "")
        XCTAssertNil(field.marked)
    }

    func testAnAppThatPilesItUpIsTidiedAndGetsItTheOldWay() throws {
        field.view.insertText("Note: ")
        field.pilesUp = true
        let host = showKeyboard()
        let request = try dictate(host)
        hear("hello", host, request)
        hear("hello world", host, request)
        wait("the mess is gone") { self.field.text == "Note: " }
        hear("hello world again", host, request)
        XCTAssertEqual(field.text, "Note: ", "it gets no more of it")
        finish("Hello world, again.", host, request)
        pump(0.5)
        XCTAssertEqual(field.text, "Note: Hello world, again. ")
        host.session.studio.onUndo?()
        XCTAssertEqual(field.text, "Note: ")
    }

    func testNoInkInAPasswordNorWhereTheDictationWaitsOnTheBar() throws {
        field.isSecureTextEntry = true
        let host = showKeyboard()
        host.viewModel.refreshSession()
        host.viewModel.voiceHoldBegan()
        XCTAssertNil(store.loadPendingKeyboardRequest(), "it does not even start")

        field = Field()
        let waiting = showKeyboard { $0.customization.fusion.landing = .proofStrip }
        let request = try dictate(waiting)
        hear("read this first", waiting, request)
        XCTAssertEqual(field.text, "")
        finish("Read this first.", waiting, request)
        XCTAssertEqual(field.text, "")
        XCTAssertNotEqual(waiting.session.studio.proof.state, .empty)
    }

    // MARK: - Fields That Take No Dictation

    /// A password, a code, a keypad, and a field that does not say what it is.
    private static let closed: [(String, (Field) -> Void)] = [
        ("password", { $0.isSecureTextEntry = true }),
        ("one-time code", { $0.textContentType = .oneTimeCode }),
        ("user name", { $0.textContentType = .username }),
        ("keypad", { $0.keyboardType = .numberPad }),
        ("unknown", { $0.saysWhatItIs = false })
    ]

    /// The keyboard with "Copy Dictations to Clipboard" on, and how often it copied.
    private func showCopyingKeyboard() -> (Host, () -> Int) {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false, autoCopyDictations: true), explicitUnlock: true))
        let host = showKeyboard()
        var copies = 0
        host.viewModel.onOwnCopy = { copies += 1 }
        return (host, { copies })
    }

    func testNoDictationStartsWhereItMayNotGo() {
        for (name, close) in Self.closed {
            field = Field()
            close(field)
            let host = showKeyboard { $0.autoListenOnKeyboardOpen = true }
            var opened = 0
            host.viewModel.openHostApp = { _, _ in opened += 1 }
            host.viewModel.refreshSession()
            host.viewModel.autoListenIfReady(isQwerty: false)
            XCTAssertNil(host.viewModel.note, name)
            host.viewModel.voiceTapped()
            host.viewModel.voiceHoldBegan()
            host.viewModel.openLipReading()
            XCTAssertNil(store.loadPendingKeyboardRequest(), name)
            XCTAssertFalse(host.viewModel.phase.isBusy, name)
            XCTAssertEqual(host.viewModel.note, "Can't dictate in this field", name)
            XCTAssertEqual(opened, 0, name)
        }
    }

    /// The field turns into a closed one while the words are on their way: the same document, as
    /// where a password is hidden again, or another. With words in it, and without.
    func testTheFinalWordsAreNeitherTypedNorCopiedWhereTheyMayNotGo() throws {
        for (name, close) in Self.closed {
            for (staysThere, hasInk) in [(true, true), (true, false), (false, true), (false, false)] {
                let about = "\(name), same field \(staysThere), ink \(hasInk)"
                field = Field()
                field.view.insertText("Note: ")
                let (host, copies) = showCopyingKeyboard()
                let request = try dictate(host)
                if hasInk {
                    hear("hunter two", host, request)
                    XCTAssertEqual(field.marked, "hunter two", about)
                }
                if !staysThere { field = Field() }
                close(field)
                let before = staysThere ? "Note: " : ""
                finish("Hunter two.", host, request)
                pump(0.05)
                XCTAssertNil(field.marked, about)
                // What a field that says nothing is cannot be known: seen words are not taken out.
                if name != "unknown" || !hasInk || !staysThere { XCTAssertEqual(field.text, before, about) }
                XCTAssertFalse(field.text.contains("Hunter"), about)
                XCTAssertEqual(copies(), 0, about)
                XCTAssertFalse(host.viewModel.showsResultActions, about)
                // Nor when it is asked for.
                let typed = field.text
                host.viewModel.lastResult = "Hunter two."
                host.viewModel.insertPending()
                host.viewModel.insertLastResultAgain()
                host.viewModel.insertProofed("Hunter two.")
                XCTAssertEqual(field.text, typed, about)
                XCTAssertEqual(copies(), 0, about)
                XCTAssertEqual(host.viewModel.pendingText, name == "unknown" ? "Hunter two." : nil, about)
            }
        }
        // In a plain field it is both.
        field = Field()
        let (host, copies) = showCopyingKeyboard()
        finish("On my way.", host, try dictate(host))
        XCTAssertEqual(field.text, "On my way. ")
        XCTAssertEqual(copies(), 1)
    }

    /// It waits for Insert or Discard, and the cursor goes into a password field.
    func testWhatWaitsOnTheBarGoesWhenTheFieldIsAPassword() throws {
        let host = showKeyboard()
        let request = try dictate(host)
        // Finished by Yap, not from the keyboard, which would say that it is wanted here.
        field = Field()
        store.saveKeyboardSession(YapKeyboardSessionState(
            status: .completed, finalText: "See you at six.", finalTextId: UUID(), requestId: request
        ))
        host.viewModel.refreshSession()
        XCTAssertEqual(host.viewModel.pendingText, "See you at six.")
        field.textContentType = .oneTimeCode
        host.controller.textDidChange(nil)
        XCTAssertNil(host.viewModel.pendingText)
        XCTAssertEqual(host.viewModel.note, "Not Typed Here · Still in Yap")
        XCTAssertEqual(field.text, "")
    }

    /// The finger lifts when the cursor is in another field than the one it was asked for in. The
    /// app may say so, or not, or have been back already, and the other one may look just the same.
    func testLettingGoOfTheMicrophoneInAnotherFieldTypesNothingThere() throws {
        let draft = "Thanks, I will have a look at it "
        for hasInk in [true, false] {
            for (name, before) in [("told", ""), ("untold", ""), ("same words", draft), ("there and back", ""), ("same page", ""), ("same page, for an address", "")] {
                let about = "\(name), ink \(hasInk)"
                field = Field()
                field.view.insertText(before)
                let first: Field = field
                let (host, copies) = showCopyingKeyboard()
                let request = try dictate(host)
                if hasInk { hear("Dear Ana", host, request) }
                XCTAssertEqual(first.marked, hasInk ? "Dear Ana" : nil, about)

                if name == "same page" {
                    field.returnKeyType = .search
                } else if name == "same page, for an address" {
                    field.textContentType = .emailAddress
                } else {
                    // As a text view does itself when the cursor leaves it. The keyboard cannot
                    // reach it any more.
                    first.view.unmarkText()
                    field = Field()
                    field.view.insertText(before)
                }
                if name != "untold" { host.controller.textDidChange(nil) }
                if name == "there and back" {
                    field = first
                    host.controller.textDidChange(nil)
                }
                let there = field.text
                finish("Dear Ana, how are you?", host, request)
                pump(0.05)
                XCTAssertEqual(field.text, there, about)
                XCTAssertFalse(first.text.contains("how are you"), about)
                XCTAssertNil(field.marked, about)
                XCTAssertEqual(copies(), 0, about)
                XCTAssertFalse(host.viewModel.showsResultActions, about)
                let pending = try XCTUnwrap(host.viewModel.pendingText, about)
                XCTAssertTrue(pending.hasSuffix("how are you?"), about)
                // It goes in when the user says so.
                host.viewModel.insertPending()
                XCTAssertTrue(field.text.contains("how are you?"), about)
                XCTAssertEqual(copies(), 1, about)
                host.controller.viewWillDisappear(false)
            }
        }
    }

    /// A keyboard that is started again before the text is there has to ask as well.
    func testTheFieldTheDictationWasAskedForInIsTheOneThatIsKept() throws {
        let host = showKeyboard()
        _ = try dictate(host)
        let asked = try XCTUnwrap(store.loadPendingKeyboardRequest()?.anchor)
        XCTAssertEqual(asked.documentID, field.identifier.uuidString)
        host.viewModel.voiceHoldEnded()
        XCTAssertEqual(store.loadPendingKeyboardRequest()?.anchor, asked, "nor is it moved in its own field")
        host.viewModel.voiceCancelled()
        store.clearPendingKeyboardRequest()

        let other = showKeyboard()
        _ = try dictate(other)
        field = Field()
        other.viewModel.voiceHoldEnded()
        XCTAssertNotNil(store.loadPendingKeyboardRequest())
        XCTAssertNil(store.loadPendingKeyboardRequest()?.anchor)
    }

    /// A dictation that goes in a word at a time stops at the edge of its field.
    func testWordsThatAreStillLandingDoNotFollowTheCursor() throws {
        for (name, close) in [("another field", { (_: Field) in })] + Self.closed {
            field = Field()
            let first: Field = field
            let host = showKeyboard { $0.customization.fusion.landing = .wordByWordTick }
            XCTAssertEqual(host.viewModel.insertText?("one two three four five six seven eight "), true)
            pump(0.03)
            XCTAssertTrue(first.text.hasPrefix("one"), name)
            field = Field()
            close(field)
            host.controller.textDidChange(nil)
            pump(0.6)
            XCTAssertEqual(field.text, "", name)
            XCTAssertFalse(first.text.contains("eight"), name)
        }
    }

    /// The same document, and all that differs is what the field is for.
    func testWordsThatAreStillLandingStopInAnotherFieldOfThePage() throws {
        let host = showKeyboard { $0.customization.fusion.landing = .wordByWordTick }
        for saysSo in [true, false] {
            field = Field()
            host.controller.textDidChange(nil)
            XCTAssertEqual(host.viewModel.insertText?("one two three four five six seven eight "), true)
            pump(0.03)
            XCTAssertTrue(field.text.hasPrefix("one"))
            field.textContentType = .emailAddress
            let there = field.text
            if saysSo { host.controller.textDidChange(nil) }
            pump(0.6)
            XCTAssertEqual(field.text, there, "\(saysSo)")
            XCTAssertFalse(there.contains("eight"))
        }
    }

    /// An Action Button dictation is for the field Yap saw the keyboard in. It names the document,
    /// and a page has one for all of its fields.
    func testTheActionButtonDoesNotTypeInAnotherFieldOfThePage() throws {
        for moves in [false, true] {
            field = Field()
            let host = showKeyboard()
            // As the heartbeat does, with Full Access.
            host.viewModel.keyboardDidAppear()
            if moves { field.textContentType = .emailAddress }
            store.postKeyboardDelivery(YapKeyboardDirectDelivery(
                id: UUID(), text: "On my way", documentID: field.identifier.uuidString
            ))
            host.viewModel.handleDirectDelivery()
            XCTAssertEqual(field.text, moves ? "" : "On my way ")
            XCTAssertEqual(host.viewModel.pendingText, moves ? "On my way" : nil)
            host.controller.viewWillDisappear(false)
        }
    }

    /// The keyboard is started again in the middle of a dictation. One that an older build began
    /// names the document, which is this one, and does not say what kind of field it was.
    func testADictationOfAnUnknownFieldIsNeverInkNorTypedByItself() throws {
        try giveFullAccess()
        for knowsTheField in [true, false] {
            field = Field()
            let first = showKeyboard()
            var request = try XCTUnwrap({ _ = try dictate(first); return store.loadPendingKeyboardRequest() }())
            first.controller.viewWillDisappear(false)
            if !knowsTheField { request.anchor?.traits = nil }
            store.savePendingKeyboardRequest(request)

            let host = showKeyboard()
            hear("Dear Ana", host, request.id)
            XCTAssertEqual(host.viewModel.liveText, "Dear Ana", "it is on the bar either way")
            XCTAssertEqual(field.marked, knowsTheField ? "Dear Ana" : nil)
            finish("Dear Ana, how are you?", host, request.id)
            XCTAssertEqual(field.text, knowsTheField ? "Dear Ana, how are you? " : "")
            XCTAssertEqual(host.viewModel.pendingText, knowsTheField ? nil : "Dear Ana, how are you?")
            host.controller.viewWillDisappear(false)
            store.clearPendingKeyboardRequest()
        }
    }

    // MARK: - No Mark Is Left Behind

    /// The app says so before it changes anything, and the keyboard does not wait for after.
    func testTheMarkComesOffAsTheFieldIsAboutToBeAPassword() throws {
        field.view.insertText("Note: ")
        let host = showKeyboard()
        let request = try dictate(host)
        hear("hunter", host, request)
        host.controller.textWillChange(nil)
        XCTAssertEqual(field.marked, "hunter", "its own edits are announced as well")
        field.isSecureTextEntry = true
        host.controller.textWillChange(nil)
        XCTAssertNil(field.marked)
        XCTAssertEqual(field.text, "Note: ")
        XCTAssertFalse(host.session.isInkLive)
        hear("hunter two", host, request)
        XCTAssertEqual(field.text, "Note: ")
    }

    func testTheMarkComesOffForTheLockShortMemoryAndTheKeyboardGoing() throws {
        let ends: [(String, (Host) -> Void)] = [
            ("lock", { $0.viewModel.settings.privacyLockEnabled = true }),
            ("memory", { $0.controller.didReceiveMemoryWarning() }),
            ("gone", { $0.controller.viewWillDisappear(false) })
        ]
        for (name, end) in ends {
            for isSecure in [false, true] {
                field = Field()
                let host = showKeyboard()
                hear("Keep this", host, try dictate(host))
                XCTAssertEqual(field.marked, "Keep this", name)
                field.isSecureTextEntry = isSecure && name != "lock"
                end(host)
                XCTAssertNil(field.marked, name)
                XCTAssertGreaterThan(field.unmarks, 0, name)
                XCTAssertEqual(field.text, field.isSecureTextEntry ? "" : "Keep this", name)
                XCTAssertFalse(host.session.isInkLive, name)
                host.controller.viewWillDisappear(false)
                store.clearPendingKeyboardRequest()
            }
        }
    }

    /// A reply never goes on in another conversation, whichever call the app makes first.
    func testInkDoesNotFollowTheCursorIntoAnotherField() throws {
        for callsBefore in [true, false] {
            field = Field()
            let first: Field = field
            let host = showKeyboard()
            let request = try dictate(host)
            hear("Dear Ana", host, request)
            field = Field()
            if callsBefore { host.controller.textWillChange(nil) }
            host.controller.textDidChange(nil)
            XCTAssertGreaterThan(field.unmarks, 0)
            hear("Dear Ana how are you", host, request)
            XCTAssertEqual(field.text, "")
            store.saveKeyboardSession(YapKeyboardSessionState(
                status: .completed, finalText: "Dear Ana, how are you?", finalTextId: UUID(), requestId: request
            ))
            host.viewModel.refreshSession()
            XCTAssertEqual(field.text, "")
            XCTAssertEqual(host.viewModel.pendingText, "Dear Ana, how are you?", "all of it, to be asked about")
            XCTAssertEqual(first.text, "Dear Ana")
        }
    }

    // MARK: - The Chip

    func testTextFromYapHasTheStartOfTheBarAndGoesInOnce() throws {
        let host = showKeyboard()
        XCTAssertTrue(try store.offerToKeyboard(
            // Newer than whatever this simulator has on its clipboard.
            YapIncomingChipPayload(text: "Gate B12, seat 4", origin: .scanText, createdAt: Date().addingTimeInterval(10))
        ))
        host.session.incoming.hasFullAccess = true
        host.viewModel.onStoreUpdated?()
        wait("it is offered") { host.session.incomingChip?.title == "Gate B12, seat 4" }
        try save(picture: host, "chip")

        try tap(host, typing: "at ")
        XCTAssertTrue(host.session.incoming.isTucked, "the suggestions have the bar again")
        XCTAssertNotNil(host.session.incomingChip)
        try save(picture: host, "chip-tucked")

        let chip = try XCTUnwrap(host.session.incomingChip)
        host.session.useIncomingChip(chip) { self.field.insertText($0) }
        XCTAssertNil(host.session.incomingChip)
        wait("it is typed") { self.field.text == "At Gate B12, seat 4" }
        XCTAssertNil(store.loadIncomingChipPayload())
        host.session.useIncomingChip(chip) { self.field.insertText($0) }
        pump(0.1)
        XCTAssertEqual(field.text, "At Gate B12, seat 4")
    }

    /// The app makes a code field of it while the text is fetched, and says nothing.
    func testTextFromYapIsNotTypedInAFieldThatBecameACodesMeanwhile() throws {
        let host = showKeyboard()
        XCTAssertTrue(try store.offerToKeyboard(
            YapIncomingChipPayload(text: "Gate", origin: .scanText, createdAt: Date().addingTimeInterval(10))
        ))
        host.session.incoming.hasFullAccess = true
        host.viewModel.onStoreUpdated?()
        wait("it is offered") { host.session.incomingChip?.title == "Gate" }
        host.session.useIncomingChip(try XCTUnwrap(host.session.incomingChip)) { self.field.insertText($0) }
        field.textContentType = .oneTimeCode
        wait("it was fetched") { self.store.loadIncomingChipPayload() == nil }
        pump(0.2)
        XCTAssertEqual(field.text, "")
        XCTAssertEqual(host.session.field.contentType, UITextContentType.oneTimeCode.rawValue, "it looked for itself")
    }

    /// On a pasteboard of the test's own: this simulator's is the user's.
    func testWhatAPasswordManagerCopiedIsRefusedWhenItIsTapped() {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let clipboard = YapSystemIncomingClipboard(pasteboard)
        func read() -> String?? {
            var answer: String??
            clipboard.read { answer = .some($0) }
            wait("it is answered") { answer != nil }
            return answer
        }
        pasteboard.string = "https://yap.app"
        XCTAssertEqual(read(), .some("https://yap.app"))
        for mark in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"] {
            pasteboard.items = [["public.utf8-plain-text": "5550199", mark: Data()]]
            XCTAssertEqual(read(), .some(nil), mark)
        }
    }

    func testNoChipInAPasswordOrUnderPrivacyLock() throws {
        let payload = YapIncomingChipPayload(text: "Gate B12", origin: .sendToKeyboard, createdAt: Date().addingTimeInterval(10))
        let host = showKeyboard()
        XCTAssertTrue(try store.offerToKeyboard(payload))
        host.session.incoming.hasFullAccess = true
        host.viewModel.onStoreUpdated?()
        wait("it is offered") { host.session.incomingChip != nil }
        field = Field()
        field.isSecureTextEntry = true
        host.controller.textDidChange(nil)
        XCTAssertNil(host.session.incomingChip)
        field = Field()
        host.controller.textDidChange(nil)
        XCTAssertNotNil(host.session.incomingChip)
        host.viewModel.settings.privacyLockEnabled = true
        XCTAssertNil(host.session.incomingChip)
    }

    /// Privacy Lock goes on in Yap while the keyboard is away. When it is back it asks iOS nothing
    /// about the clipboard, and looks for nothing from Yap or the Mac, on the strength of what it
    /// knew before: not until it has read that the lock is off.
    func testAKeyboardThatComesBackOffersNothingUntilItKnowsOfTheLock() throws {
        try giveFullAccess()
        store.saveSyncState(YapSyncState(macName: "Studio", isPaired: true))
        store.appendDictation(YapDictationItem(
            rawText: "Look at the build before lunch", formattedText: "Look at the build before lunch", source: .mac
        ))
        func leave() throws -> UUID {
            let payload = YapIncomingChipPayload(text: "Gate B12", origin: .sendToKeyboard)
            XCTAssertTrue(try store.offerToKeyboard(payload))
            return payload.id
        }
        let clipboard = Clipboard()
        let host = showKeyboard(clipboard: clipboard)
        let session = host.session
        wait("the Mac's is offered") { session.macDraft.chip != nil }
        wait("the clipboard's is") { session.incoming.chip?.title == "Paste link" }
        /// Everything that has the keyboard look, but for the settings being read.
        func poke() {
            host.controller.viewDidAppear(false)
            host.controller.textDidChange(nil)
            host.controller.selectionDidChange(nil)
            host.viewModel.onHeartbeat?()
            host.viewModel.onStoreUpdated?()
            // Something else of the settings is changed on the keyboard itself.
            host.viewModel.settings.defaultCatchUpWindow = host.viewModel.settings.defaultCatchUpWindow
        }

        for isOn in [true, false, true] {
            host.controller.viewWillDisappear(false)
            XCTAssertTrue(session.isPrivacyLocked, "it counts as on while the keyboard is away")
            XCTAssertNil(session.incomingChip)
            XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
            let left = try leave()
            XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: isOn), explicitUnlock: !isOn))
            clipboard.count += 1
            let (looks, detections) = (clipboard.looks, clipboard.detections)

            host.controller.viewWillAppear(false)
            poke()
            XCTAssertFalse(host.viewModel.knowsPrivacyLock)
            XCTAssertTrue(session.isPrivacyLocked)
            // What was on its way comes in before the settings do, or not at all.
            XCTAssertEqual(clipboard.looks, looks, "not even counted")
            XCTAssertEqual(clipboard.detections, detections)
            XCTAssertNil(session.macDraft.chip)
            XCTAssertNil(session.incoming.chip)

            var shown = false
            wait("the settings are read") {
                if !host.viewModel.knowsPrivacyLock { shown = shown || session.incomingChip != nil }
                return host.viewModel.knowsPrivacyLock
            }
            XCTAssertFalse(shown)
            XCTAssertEqual(session.isPrivacyLocked, isOn)
            if isOn {
                poke()
                pump(0.3)
                XCTAssertEqual(clipboard.looks, looks)
                XCTAssertEqual(clipboard.detections, detections)
                XCTAssertNil(session.incomingChip)
                XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
                XCTAssertNil(store.loadIncomingChipPayload(), "what Yap left goes with the lock")
            } else {
                XCTAssertGreaterThan(clipboard.detections, detections)
                wait("the Mac's is offered again") { session.macDraft.chip != nil }
                wait("and the others") { session.incoming.chip != nil }
                XCTAssertEqual(store.loadIncomingChipPayload()?.id, left, "nothing is lost for the wait")
            }
            XCTAssertEqual(clipboard.reads, 0)
        }
    }

    /// Nor is what was learned lost: it is still being saved as the keyboard goes.
    func testTheSentencesOutliveTheWaitAndNotTheLock() throws {
        let host = showKeyboard()
        XCTAssertTrue(host.session.sentenceEngine.recordSentence("See you at the station"))
        host.controller.viewWillDisappear(false)
        XCTAssertFalse(host.session.sentenceEngine.isPrivacyLocked)
        let file = YapSentencePredictionEngine.storageURL(inContainer: store.containerURL)
        wait("it was saved") { (try? String(contentsOf: file, encoding: .utf8))?.contains("station") == true }
        host.controller.viewWillAppear(false)
        XCTAssertFalse(host.session.sentenceEngine.isPrivacyLocked)
        XCTAssertFalse(host.session.allowsSentenceMode, "none is offered meanwhile")
        host.controller.viewWillDisappear(false)
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        host.controller.viewWillAppear(false)
        wait("the settings are read") { host.viewModel.knowsPrivacyLock }
        XCTAssertTrue(host.session.sentenceEngine.isPrivacyLocked)
    }

    /// The dictation was finished while the keyboard was away. What is done with it is up to the
    /// settings, as they are now: it waits for them, and is typed then, whether the lock is on or not.
    func testADictationWaitsForTheSettingsWhenTheKeyboardComesBack() throws {
        for isOn in [true, false] {
            for isDirect in [true, false] {
                let about = "lock \(isOn), Action Button \(isDirect)"
                field = Field()
                let (host, copies) = showCopyingKeyboard()
                let request = try isDirect ? nil : dictate(host)
                host.controller.viewWillDisappear(false)
                XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: isOn, autoCopyDictations: false), explicitUnlock: !isOn))
                if let request {
                    store.saveKeyboardSession(YapKeyboardSessionState(
                        status: .completed, finalText: "On my way", finalTextId: UUID(), requestId: request
                    ))
                } else {
                    store.postKeyboardDelivery(YapKeyboardDirectDelivery(
                        id: UUID(), text: "On my way", documentID: field.identifier.uuidString
                    ))
                }
                try giveFullAccess()
                host.controller.viewWillAppear(false)
                host.controller.viewDidAppear(false)
                host.viewModel.refreshSession()
                host.viewModel.handleDirectDelivery()
                XCTAssertFalse(host.viewModel.knowsPrivacyLock, about)
                XCTAssertEqual(field.text, "", about)
                wait("\(about): it is typed") { self.field.text == "On my way " }
                XCTAssertTrue(host.viewModel.knowsPrivacyLock, about)
                XCTAssertEqual(copies(), 0, "\(about): it is not to be copied any more")
                pump(0.1)
                XCTAssertEqual(field.text, "On my way ", "\(about): once")
                host.controller.viewWillDisappear(false)
                method_setImplementation(try accessGetter(), try XCTUnwrap(originalAccess))
                originalAccess = nil
            }
        }
    }

    // MARK: - Words for the Field

    func testAnAddressFieldOffersNamesAndASearchHasNoCapitals() throws {
        let host = showKeyboard()
        try tap(host, typing: "hi")
        XCTAssertEqual(field.text, "Hi")

        field = Field()
        field.returnKeyType = .search
        host.controller.textDidChange(nil)
        host.layOut()
        try tap(host, typing: "hi")
        XCTAssertEqual(field.text, "hi")

        field = Field()
        field.keyboardType = .emailAddress
        host.controller.textDidChange(nil)
        host.layOut()
        try tap(host, typing: "pr")
        // The system hands over its own names, of which a test has none, whenever it likes.
        func offersNames() -> Bool {
            host.session.updateSupplementaryLexicon([
                YapSupplementaryLexiconEntry(userInput: "Priya", documentText: "Priya"),
                YapSupplementaryLexiconEntry(userInput: "Prakash", documentText: "Prakash")
            ])
            return host.session.quickType.slots.map { $0?.text } == [nil, "Priya", "Prakash"]
        }
        XCTAssertTrue(offersNames())
        try save(picture: host, "email")
        XCTAssertTrue(offersNames())
        host.session.suggestionTapped(slot: 1)
        XCTAssertEqual(field.text, "Priya")
        XCTAssertFalse(host.session.policy.allowsPredictions, "and still no words are predicted there")
    }

    /// A lexicon with one name in it, as the system would hand one over.
    private final class Names: UILexicon {
        final class Entry: UILexiconEntry {
            override var userInput: String { "Priya" }
            override var documentText: String { "Priya" }
        }
        override var entries: [UILexiconEntry] { [Entry()] }
    }

    /// Privacy Lock goes on in Yap while the keyboard is away. When it is back it does not go by
    /// what it knew: it has no names, and asks for none, until it has read how the lock stands.
    func testAKeyboardThatComesBackHasNoNamesUntilItKnowsOfTheLock() throws {
        typealias Answer = @convention(block) (UILexicon) -> Void
        var waiting: [Answer] = []
        let method = try XCTUnwrap(class_getInstanceMethod(
            UIInputViewController.self, #selector(UIInputViewController.requestSupplementaryLexicon(completion:))
        ))
        let block: @convention(block) (AnyObject, @escaping Answer) -> Void = { _, answer in waiting.append(answer) }
        let original = method_setImplementation(method, imp_implementationWithBlock(block))
        defer { method_setImplementation(method, original) }
        func answerAll() {
            for answer in waiting { answer(Names()) }
            waiting = []
            pump(0.1)
        }
        let host = showKeyboard()
        func names() -> Set<String> { Set(host.session.coordinator.corrector.vocabularyTerms) }
        wait("they are asked for") { waiting.count == 1 }
        answerAll()
        XCTAssertEqual(names(), ["Priya"])

        host.controller.viewWillDisappear(false)
        XCTAssertFalse(host.session.holdsLexicons, "it holds none while it is away")
        XCTAssertEqual(names(), [])
        // Back with the lock off, and gone again before that was read: it counts for nothing.
        host.controller.viewWillAppear(false)
        host.controller.viewWillDisappear(false)
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        host.controller.viewWillAppear(false)
        host.controller.textDidChange(nil)
        XCTAssertFalse(host.viewModel.knowsPrivacyLock)
        XCTAssertFalse(host.viewModel.settings.privacyLockEnabled, "the race: it is still what it was")
        XCTAssertEqual(waiting.count, 0, "nothing is asked for on the strength of that")
        wait("it is read") { host.viewModel.knowsPrivacyLock }
        pump(0.1)
        XCTAssertTrue(host.session.isPrivacyLocked)
        XCTAssertEqual(waiting.count, 0)
        XCTAssertEqual(names(), [])

        host.controller.viewWillDisappear(false)
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        host.controller.viewWillAppear(false)
        XCTAssertEqual(waiting.count, 0)
        wait("the lock is known to be off") { waiting.count == 1 }
        answerAll()
        XCTAssertEqual(names(), ["Priya"])
        // Changed from the keyboard itself while it is read: it is read once more.
        host.controller.viewWillDisappear(false)
        host.controller.viewWillAppear(false)
        host.viewModel.settings.autoCopyDictations.toggle()
        wait("it is read again") { host.viewModel.knowsPrivacyLock && waiting.count == 1 }
    }

    /// The names of the user's contacts are asked for and held only in a field that is known to be
    /// an ordinary one, with Privacy Lock off. An answer for another field is an answer to nobody.
    func testNamesAreNeitherAskedForNorHeldWhereTheyMayNotBeUsed() throws {
        typealias Answer = @convention(block) (UILexicon) -> Void
        var waiting: [Answer] = []
        let method = try XCTUnwrap(class_getInstanceMethod(
            UIInputViewController.self, #selector(UIInputViewController.requestSupplementaryLexicon(completion:))
        ))
        let block: @convention(block) (AnyObject, @escaping Answer) -> Void = { _, answer in waiting.append(answer) }
        let original = method_setImplementation(method, imp_implementationWithBlock(block))
        defer { method_setImplementation(method, original) }
        store.saveLearnedCorrections([
            YapLearnedCorrection(heard: "clawd", intended: "Claude", count: 3)
        ])
        func names(_ host: Host) -> Set<String> { Set(host.session.coordinator.corrector.vocabularyTerms) }
        func answerAll() {
            for answer in waiting { answer(Names()) }
            waiting = []
            pump(0.1)
        }

        for (name, close) in Self.closed {
            field = Field()
            close(field)
            waiting = []
            let host = showKeyboard()
            host.controller.textDidChange(nil)
            pump(0.05)
            XCTAssertEqual(waiting.count, 0, "\(name): not asked for")
            XCTAssertEqual(names(host), [], name)

            // A plain field asks. The answer comes when the cursor is in the closed one.
            field = Field()
            host.controller.textDidChange(nil)
            wait("\(name): asked for") { waiting.count == 1 }
            close(field)
            host.controller.selectionDidChange(nil)
            answerAll()
            XCTAssertEqual(names(host), [], "\(name): too late")

            // The same field is plain again: asked for anew, and held.
            field = Field()
            host.controller.textDidChange(nil)
            XCTAssertEqual(waiting.count, 1, name)
            answerAll()
            wait("\(name): they are there") { names(host) == ["Priya", "Claude"] }
            // Another plain field needs no other answer.
            field = Field()
            host.controller.textDidChange(nil)
            XCTAssertEqual(waiting.count, 0, name)
            XCTAssertEqual(names(host), ["Priya", "Claude"], name)
            // And the closed one has them let go of at once.
            close(field)
            host.controller.textDidChange(nil)
            XCTAssertEqual(names(host), [], name)
            XCTAssertFalse(host.session.holdsLexicons, name)
            host.controller.viewWillDisappear(false)
        }

        field = Field()
        waiting = []
        let host = showKeyboard()
        wait("they are asked for") { waiting.count == 1 }
        host.viewModel.settings.privacyLockEnabled = true
        answerAll()
        XCTAssertEqual(names(host), [], "the lock went on while it was on its way")
        host.controller.textDidChange(nil)
        XCTAssertEqual(waiting.count, 0)
        host.viewModel.settings.privacyLockEnabled = false
        XCTAssertEqual(waiting.count, 1)
        answerAll()
        wait("they are there") { names(host) == ["Priya", "Claude"] }
        host.viewModel.settings.privacyLockEnabled = true
        XCTAssertEqual(names(host), [])
    }

    func testAWebAddressIsNotTidiedUp() {
        field.keyboardType = .URL
        let host = showKeyboard { $0.customization.fusion.tone = .polished }
        XCTAssertEqual(host.session.studio.receive("yap dot app slash keyboard now"), .insert("yap dot app slash keyboard now"))
        field = Field()
        host.controller.textDidChange(nil)
        XCTAssertNotEqual(host.session.studio.receive("this is a plain field now"), .insert("this is a plain field now"))
    }

    // MARK: - Delete by the Letter, Emoji, and the Main Guess

    private func key(_ host: Host, _ id: YapKeyID) throws -> CGPoint {
        let frame = try XCTUnwrap(host.surface.deck.snapshot.key(id)).visualFrame
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private func press(_ host: Host, _ id: YapKeyID) throws {
        clock = max(clock + 0.6, YapKeyboardTypingSession.now())
        let finger = Finger()
        finger.point = try key(host, id)
        finger.time = clock
        host.surface.deck.touchesBegan([finger], with: nil)
        finger.time += 0.05
        host.surface.deck.touchesEnded([finger], with: nil)
    }

    func testDeleteIsDraggedByTheLetterAndByTheWord() throws {
        field.view.insertText("the quick brown fox")
        let host = showKeyboard()
        let finger = Finger(), deck = host.surface.deck
        clock = max(clock + 1, YapKeyboardTypingSession.now())
        finger.point = try key(host, .delete)
        finger.time = clock
        deck.touchesBegan([finger], with: nil)
        XCTAssertEqual(field.text, "the quick brown fo")
        func drag(_ points: CGFloat, over duration: TimeInterval) {
            let pieces = max(Int(duration / 0.008), 1)
            for _ in 0..<pieces {
                finger.point.x += points / CGFloat(pieces)
                finger.time += duration / Double(pieces)
                deck.touchesMoved([finger], with: nil)
            }
        }
        // Slowly: past the threshold, and a letter for every 9 points.
        drag(-30, over: 0.35)
        XCTAssertEqual(field.text, "the quick brown ")
        drag(9, over: 0.1)
        XCTAssertEqual(field.text, "the quick brown f")
        // Fast it is words, and slowly again letters.
        drag(-70, over: 0.07)
        let swept = field.text
        XCTAssertTrue(["the quick ", "the ", ""].contains(swept), swept)
        finger.time += 0.3
        deck.touchesMoved([finger], with: nil)
        drag(10, over: 0.12)
        XCTAssertEqual(field.text.count, swept.count + 1, "one letter back")
        finger.time += 0.2
        deck.touchesEnded([finger], with: nil)
        host.controller.textDidChange(nil)
        let undo = try XCTUnwrap(host.session.quickType.slots.firstIndex { $0?.kind == .restoreDeleted })
        host.session.suggestionTapped(slot: undo)
        XCTAssertEqual(field.text, "the quick brown fox")
        // In a password it is Delete and nothing more.
        field.view.text = "hunter two"
        field.isSecureTextEntry = true
        host.controller.textDidChange(nil)
        finger.point = try key(host, .delete)
        finger.time += 1
        deck.touchesBegan([finger], with: nil)
        drag(-120, over: 0.1)
        deck.touchesEnded([finger], with: nil)
        XCTAssertEqual(field.text, "hunter tw")
        XCTAssertEqual(host.session.coordinator.sweptText, [])
    }

    func testAnEmojiIsLookedForOnTheKeysAndTheFieldHearsNothingOfIt() throws {
        field.view.insertText("Lunch ")
        let host = showKeyboard()
        host.session.beginEmojiSearch()
        XCTAssertFalse(host.session.isSearchingEmoji, "from the emoji drawer, and from nowhere else")
        host.session.drawers.show(.emoji)
        XCTAssertTrue(host.surface.deck.isHidden)
        pump()
        try save(picture: host, "hands-drawer")
        host.session.beginEmojiSearch()
        pump()
        host.layOut()
        XCTAssertFalse(host.surface.deck.isHidden, "the letters are back")
        XCTAssertTrue(host.session.coordinator.policy.isRestricted)
        XCTAssertFalse(host.session.drawers.searchResults.isEmpty)

        try tap(host, typing: "pizzq")
        try press(host, .delete)
        try tap(host, typing: "a")
        XCTAssertEqual(field.text, "Lunch ")
        XCTAssertEqual(host.session.drawers.searchQuery, "pizza")
        XCTAssertEqual(host.session.drawers.searchResults.first?.character, "🍕")
        // The app calls back about something else. The search goes on.
        host.controller.textDidChange(nil)
        XCTAssertEqual(host.session.drawers.searchQuery, "pizza")
        XCTAssertEqual(host.session.coordinator.shadowEngine.shadow.tail, "", "nor is it remembered")
        XCTAssertNil(host.session.quickType.primary, "nothing is predicted from it")
        try save(picture: host, "hands-search")

        // One that is tapped goes in, and the next is looked for.
        host.session.typeEmoji(try XCTUnwrap(host.session.drawers.searchResults.first))
        host.controller.textDidChange(nil)
        XCTAssertEqual(field.text, "Lunch 🍕")
        XCTAssertEqual(host.session.drawers.searchQuery, "pizza")
        // The system may answer for its names only now, with none. They are the field's, and wait.
        let names = [YapSupplementaryLexiconEntry(userInput: "priya", documentText: "Priya")]
        host.session.updateSupplementaryLexicon(names)
        XCTAssertFalse(host.session.coordinator.corrector.vocabularyTerms.contains("Priya"))
        // Return takes the best, and it is straight back to typing.
        try press(host, .return)
        XCTAssertEqual(field.text, "Lunch 🍕🍕")
        XCTAssertNil(host.session.drawers.searchQuery)
        XCTAssertFalse(host.session.isSearchingEmoji)
        XCTAssertTrue(host.session.coordinator.corrector.vocabularyTerms.contains("Priya"), "the names are there again")
        host.controller.textDidChange(nil)
        try tap(host, typing: " ok")
        XCTAssertEqual(field.text, "Lunch 🍕🍕 ok")
        XCTAssertFalse(host.session.recentWriting.frequentWords(limit: 200).contains("pizza"), "it was never learned")
        XCTAssertFalse(host.session.coordinator.shadowEngine.shadow.tail.contains("pizza"))
    }

    func testDeleteEmptiesTheSearchAndAHeldOneStopsThere() throws {
        field.view.insertText("keep")
        let host = showKeyboard()
        host.session.drawers.show(.emoji)
        host.session.beginEmojiSearch()
        pump()
        host.layOut()
        try tap(host, typing: "ab")
        let session = host.session
        session.backspaceDown(now: clock + 1)
        for tick in 1...6 { session.backspaceRepeat(now: clock + 1 + 0.4 * Double(tick)) }
        session.backspaceUp(now: clock + 5)
        XCTAssertEqual(session.drawers.searchQuery, "")
        XCTAssertEqual(field.text, "keep", "it did not run on into the text")
        session.backspaceDown(now: clock + 6)
        session.backspaceUp(now: clock + 6.1)
        XCTAssertEqual(field.text, "kee", "a new one is for the text again")
    }

    func testTheSearchEndsWithTheFieldTheDrawerAndTheKeyboard() throws {
        let host = showKeyboard()
        func search() throws {
            host.session.drawers.show(.emoji)
            host.session.beginEmojiSearch()
            pump()
            host.layOut()
            try tap(host, typing: "cat")
            XCTAssertEqual(host.session.drawers.searchQuery, "cat")
        }
        try search()
        host.session.drawers.show(.emoji)
        XCTAssertFalse(host.session.isSearchingEmoji)
        try search()
        field = Field()
        field.isSecureTextEntry = true
        host.controller.textDidChange(nil)
        XCTAssertFalse(host.session.isSearchingEmoji)
        XCTAssertNil(host.session.drawers.searchQuery)
        try tap(host, typing: "x")
        XCTAssertEqual(field.text, "x")
        field = Field()
        host.controller.textDidChange(nil)
        try search()
        host.controller.viewWillDisappear(false)
        XCTAssertFalse(host.session.isSearchingEmoji)
        XCTAssertNil(host.session.drawers.searchQuery)
        XCTAssertEqual(field.text, "")
    }

    func testTheRibbonTypesPinsAndShowsNothingOfTheUsersUnderPrivacyLock() throws {
        try YapEmojiFavouritesStore(store: store).setPinned(true, "🎈")
        let host = showKeyboard(), session = host.session
        session.drawers.hasStorage = true
        pump()
        let ribbon = try XCTUnwrap(host.surface.ribbon), emojiKey = session.barEmojiFrame
        XCTAssertFalse(emojiKey.isNull)
        let start = CGPoint(x: emojiKey.midX, y: emojiKey.midY)
        func roll(_ time: TimeInterval) throws -> YapEmojiRibbon {
            ribbon.landed(at: time)
            pump(0.1)
            ribbon.began(at: start, time: time + 0.26)
            return try XCTUnwrap(ribbon.view?.ribbon)
        }
        func place(_ row: YapEmojiRibbon, of emoji: String) throws -> CGPoint {
            let slot = try XCTUnwrap(row.emoji.firstIndex { $0?.character == emoji })
            return CGPoint(x: row.row.minX + row.row.width * (CGFloat(slot) + 0.5) / CGFloat(row.emoji.count), y: start.y)
        }
        let time = YapKeyboardTypingSession.now()
        let mine = try roll(time)
        XCTAssertEqual(mine.emoji[mine.anchor + 1]?.character, "🎈", "beside the finger")
        ribbon.moved(to: try place(mine, of: "🎈"), time: time + 0.5)
        pump(0.6)
        try save(picture: host, "hands-ribbon")
        ribbon.lifted(time: time + 0.6)
        XCTAssertEqual(field.text, "🎈")
        XCTAssertNil(session.drawers.open)
        pump(0.4)

        // Staying on one pins it and types nothing.
        let again = try roll(time + 10)
        let view = try XCTUnwrap(ribbon.view), fire = try place(again, of: "🔥")
        ribbon.moved(to: fire, time: time + 10.5)
        view.tick(at: time + 12)
        ribbon.lifted(time: time + 12.1)
        XCTAssertEqual(field.text, "🎈")
        wait("it is kept") { YapEmojiFavouritesStore(store: self.store).load().pinned == ["🎈", "🔥"] }
        pump(0.4)

        // A short hold in one place opens the drawer, and a long one is about the field.
        _ = try roll(time + 20)
        ribbon.lifted(time: time + 20.3)
        XCTAssertEqual(session.drawers.open, .emoji)
        XCTAssertFalse(ribbon.takes(start), "with a drawer open the key is another")
        session.drawers.close()
        pump(0.4)
        _ = try roll(time + 30)
        ribbon.lifted(time: time + 31)
        XCTAssertEqual(session.studio.panel, .fieldProfile)
        session.studio.panel = nil
        pump(0.4)

        // Under Privacy Lock there is what everyone gets, and nothing is written.
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        let file = storeFolder.appendingPathComponent("KeyboardDrawers/emoji-favourites.json")
        let written = try Data(contentsOf: file)
        let locked = try roll(time + 40)
        XCTAssertEqual(locked.emoji.compactMap { $0?.character }, Array(YapEmojiFavourites.starters.prefix(locked.emoji.count - 1)))
        ribbon.moved(to: try place(locked, of: "👍"), time: time + 40.5)
        ribbon.view?.tick(at: time + 44)
        ribbon.lifted(time: time + 44.1)
        XCTAssertEqual(field.text, "🎈👍")
        pump(0.1)
        XCTAssertEqual(try Data(contentsOf: file), written)
    }

    // MARK: - The Emoji Drawer

    private func views<View: UIView>(_ type: View.Type, in view: UIView) -> [View] {
        (view as? View).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    private func openEmoji(_ host: Host, storage: Bool = true) throws -> YapEmojiPickerView {
        host.session.drawers.hasStorage = storage
        host.session.drawers.show(.emoji)
        pump(0.1)
        host.layOut()
        pump(0.1)
        return try XCTUnwrap(views(YapEmojiPickerView.self, in: host.container).last)
    }

    /// The middle of an emoji, in the picker's points.
    private func place(_ picker: YapEmojiPickerView, _ section: Int, _ item: Int) throws -> CGPoint {
        let cell = try XCTUnwrap(picker.grid.cellForItem(at: IndexPath(item: item, section: section)), "\(section) \(item)")
        return picker.grid.convert(CGPoint(x: cell.frame.midX, y: cell.frame.midY), to: picker)
    }

    private func go(_ picker: YapEmojiPickerView, to section: Int) {
        let count = CGFloat(picker.bar.showsStickersTab ? 11 : 10)
        let tabIndex = CGFloat(picker.bar.showsStickersTab ? section + 1 : section)
        let finger = Finger()
        finger.point = CGPoint(x: picker.bar.bounds.width - 1, y: 15)
        _ = picker.bar.beginTracking(finger, with: nil)
        finger.point.x = picker.bar.bounds.width * (tabIndex + 0.5) / count
        _ = picker.bar.continueTracking(finger, with: nil)
        picker.bar.endTracking(finger, with: nil)
        pump(0.1)
        picker.grid.layoutIfNeeded()
        XCTAssertEqual(
            picker.grid.contentOffset.x,
            picker.grid.metrics.offset(of: section, viewport: picker.grid.bounds.width),
            accuracy: 0.5
        )
    }

    private func pick(_ picker: YapEmojiPickerView, _ section: Int, _ item: Int) {
        picker.landed(at: .zero)
        picker.grid.collectionView(picker.grid, didSelectItemAt: IndexPath(item: item, section: section))
    }

    func testTheEmojiDrawerIsOnePageThatOpensOnTheUsersOwn() throws {
        for text in ["🍕", "🐙", "👍🏿"] { try YapEmojiRecentsStore(store: store).record(text) }
        try YapEmojiFavouritesStore(store: store).setPinned(true, "🎈")
        let host = showKeyboard(), drawers = host.session.drawers
        let height = host.container.bounds.height
        let picker = try openEmoji(host), grid = picker.grid
        XCTAssertEqual(host.container.bounds.height, height, "no taller than the keys")
        wait("they are read") { grid.shelf.emoji.count == 4 }
        XCTAssertEqual(grid.shelf.emoji.map(\.character), ["🎈", "👍", "🐙", "🍕"])
        XCTAssertEqual(picker.bar.category, .recents)
        XCTAssertEqual(grid.contentOffset.x, 0)
        XCTAssertEqual(grid.numberOfSections, 10)
        XCTAssertEqual((0..<10).reduce(0) { $0 + grid.numberOfItems(inSection: $1) }, YapEmojiCatalog.shared.all.count + 4)
        XCTAssertFalse(grid.isPrefetchingEnabled)
        XCTAssertLessThan(grid.visibleCells.count, 60, "only what is on screen has a cell")
        try save(picture: host, "emoji-recent")

        // What is picked goes in, and nothing moves.
        pick(picker, 0, 3)
        pump(0.1)
        XCTAssertEqual(field.text, "🍕")
        XCTAssertEqual(grid.shelf.emoji.map(\.character), ["🎈", "👍", "🐙", "🍕"])
        XCTAssertEqual(drawers.recents.recent.first, "🍕")

        // Scrolled horizontally on, the tabs follow; and with the pizza in its new place nothing jumped.
        let smileys = grid.metrics.offset(of: 1, viewport: grid.bounds.width)
        grid.contentOffset.x = smileys + 60
        XCTAssertEqual(picker.bar.category, .smileys)
        XCTAssertEqual(drawers.emojiCategory, .smileys)
        pump(0.1)
        XCTAssertEqual(grid.shelf.emoji.map(\.character), ["🎈", "🍕", "👍", "🐙"])
        XCTAssertEqual(grid.contentOffset.x, smileys + 60)
        // Enough of them for a third column before Smileys (1–8 items fit within the 2-column
        // minimum width reserved for the "RECENT" header): what is looked at stays in its place.
        let shown = try place(picker, 1, 16)
        for item in 0..<8 { pick(picker, 1, item) }
        pump(0.1)
        XCTAssertEqual(grid.shelf.emoji.count, 12)
        XCTAssertEqual(try place(picker, 1, 16), shown)
        XCTAssertEqual(grid.contentOffset.x, smileys + 60 + grid.metrics.columnWidth)
        XCTAssertEqual(picker.bar.category, .smileys)
        // To the very end.
        grid.contentOffset.x = grid.contentSize.width - grid.bounds.width
        XCTAssertEqual(picker.bar.category, .flags)
    }

    func testTheTabsGoToTheirSectionsAndAFingerGoesThroughThem() throws {
        let host = showKeyboard(), picker = try openEmoji(host), grid = picker.grid, bar = picker.bar
        pump(0.1)
        XCTAssertEqual(bar.category, .smileys, "there is nothing of the user's yet")
        let tabCount = CGFloat(bar.showsStickersTab ? 11 : 10)
        let offset = bar.showsStickersTab ? 1 : 0
        XCTAssertGreaterThanOrEqual(bar.bounds.width / tabCount, 26, "room for tabs between ABC and Delete")
        func finger(on section: Int) -> Finger {
            let finger = Finger()
            finger.point = CGPoint(x: bar.bounds.width * (CGFloat(section + offset) + 0.5) / tabCount, y: 15)
            return finger
        }
        // A tap goes there, all the way in the end.
        let food = finger(on: 4)
        XCTAssertTrue(bar.beginTracking(food, with: nil))
        bar.endTracking(food, with: nil)
        XCTAssertEqual(bar.category, .food)
        XCTAssertEqual(host.session.drawers.emojiCategory, .food)
        // Nothing animates in a process without an app: it has come to a screen before it, and
        // the rest is done by hand.
        let goal = grid.metrics.offset(of: 4, viewport: grid.bounds.width)
        XCTAssertLessThanOrEqual(abs(grid.contentOffset.x - goal), grid.bounds.width)
        grid.contentOffset.x = goal - 30
        XCTAssertEqual(bar.category, .food, "what it passes does not count")
        grid.contentOffset.x = goal
        grid.scrollViewDidEndScrollingAnimation(grid)
        pump(0.1)
        XCTAssertEqual(bar.category, .food)
        try save(picture: host, "emoji-food")
        // A finger that slides goes through them, at once.
        let sliding = finger(on: 4)
        XCTAssertTrue(bar.beginTracking(sliding, with: nil))
        for section in 5..<10 {
            sliding.point = finger(on: section).point
            XCTAssertTrue(bar.continueTracking(sliding, with: nil))
            XCTAssertEqual(bar.category, YapEmojiCategory.allCases[section])
            XCTAssertEqual(grid.contentOffset.x, grid.metrics.offset(of: section, viewport: grid.bounds.width), accuracy: 0.5)
            grid.layoutIfNeeded()
            XCTAssertNotNil(grid.cellForItem(at: IndexPath(item: 0, section: section)))
        }
        sliding.point = finger(on: 0).point
        XCTAssertTrue(bar.continueTracking(sliding, with: nil))
        XCTAssertEqual(bar.category, .recents)
        XCTAssertEqual(grid.contentOffset.x, 0)
        bar.endTracking(sliding, with: nil)
        // Every tab says what it is.
        let labels = bar.subviews.filter(\.isAccessibilityElement).compactMap(\.accessibilityLabel)
        let expectedLabels = (bar.showsStickersTab ? ["Stickers"] : []) + YapEmojiCategory.allCases.map(\.title)
        XCTAssertEqual(labels, expectedLabels)
        // From the pill on the bar to the letters.
        host.session.beginEmojiSearch()
        XCTAssertTrue(host.session.isSearchingEmoji)
        XCTAssertNil(host.session.drawers.open)
    }

    /// Four whole rows of emoji over the letters, the first of them under its name and not under
    /// anything else. Nothing stands over the grid but the one bar the keyboard always has.
    func testTheEmojiHaveFourWholeRowsUnderOneBar() throws {
        for text in YapEmojiFavourites.starters + ["🍕", "🐙", "🎈"] { try YapEmojiRecentsStore(store: store).record(text) }
        for (width, rows) in [(CGFloat(402), 4), (390, 4), (375, 4), (440, 4)] {
            let host = showKeyboard()
            host.layOut(width: width)
            let height = host.container.bounds.height
            let picker = try openEmoji(host), grid = picker.grid
            host.layOut(width: width)
            pump(0.1)
            wait("they are read") { grid.shelf.isOwn && !grid.shelf.emoji.isEmpty }
            grid.layoutIfNeeded()
            let frame = grid.convert(grid.bounds, to: host.container)
            XCTAssertEqual(host.container.bounds.height, height, "no taller than the keys")
            XCTAssertGreaterThanOrEqual(frame.height, 170, "\(width)")
            XCTAssertLessThanOrEqual(frame.minY, 40, "\(width): one bar over it")
            XCTAssertLessThanOrEqual(height - frame.maxY, 36, "\(width): one bar under it")
            XCTAssertEqual(grid.contentOffset.x, 0)
            XCTAssertEqual(grid.metrics.stickyHeader(of: 0, scrolledTo: 0, viewportWidth: grid.bounds.width).minY, 0)
            let whole = (0..<rows).allSatisfy { row in
                grid.bounds.contains(grid.metrics.frame(of: row, in: 0))
            }
            XCTAssertTrue(whole, "\(width): \(rows) rows in \(frame.height)")
            for cell in grid.visibleCells {
                XCTAssertGreaterThanOrEqual(cell.frame.minY, YapEmojiGrid.headerHeight, "never under the top")
                XCTAssertEqual(cell.frame, cell.frame.integral, "on whole points, or it is not sharp")
            }
            if width == 402 { try save(picture: host, "emoji-rows") }
            host.session.drawers.close()
            pump(0.3)
        }
    }

    /// From iOS 26 on the system blurs what is near the edges of a scroll view. On a strip as low
    /// as the search's that is every emoji in it.
    func testNothingThatScrollsInTheKeyboardIsBlurredAtItsEdges() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("There is no such blur before iOS 26") }
        let host = showKeyboard()
        func assertSharp(_ what: String) {
            pump(0.1)
            host.layOut()
            pump(0.1)
            let scrolls = views(UIScrollView.self, in: host.container)
            XCTAssertFalse(scrolls.isEmpty, what)
            for scroll in scrolls {
                for effect in [scroll.topEdgeEffect, scroll.bottomEdgeEffect, scroll.leftEdgeEffect, scroll.rightEdgeEffect] {
                    XCTAssertTrue(effect.isHidden, "\(what): \(type(of: scroll)) \(scroll.frame)")
                }
            }
        }
        host.session.drawers.hasStorage = true
        for drawer in [YapKeyboardDrawer.emoji, .kaomoji] {
            host.session.drawers.show(drawer)
            assertSharp(drawer.rawValue)
        }
        host.session.drawers.show(.emoji)
        host.session.beginEmojiSearch()
        assertSharp("search")
        // And the letters it is typed on are there, every one of them.
        let deck = host.surface.deck
        XCTAssertFalse(deck.isHidden)
        for letter in "qwertyuiopasdfghjklzxcvbnm" { XCTAssertNotNil(deck.snapshot.key(typing: String(letter)), "\(letter)") }
    }

    func testALongPressOffersTonesAndAPinAndTheFingerMaySlideToThem() throws {
        let host = showKeyboard(), picker = try openEmoji(host), grid = picker.grid, drawers = host.session.drawers
        pump(0.1)
        go(picker, to: 2)
        let wave = try place(picker, 2, 0)
        picker.landed(at: wave)
        picker.holdBegan(at: wave)
        picker.holdEnded(at: wave)
        var popover = try XCTUnwrap(picker.popover, "it stays, to be tapped")
        XCTAssertTrue(picker.bounds.contains(popover.frame))
        XCTAssertEqual(popover.emoji.character, "👋")
        pump(0.3)
        try save(picture: host, "emoji-popover")
        func button(_ label: String) -> UIButton? {
            views(UIButton.self, in: popover).first { $0.accessibilityLabel == label }
        }
        XCTAssertEqual(views(UIButton.self, in: popover).count, 7)
        // A tone that is tapped goes in, and stays with that emoji.
        button("Waving hand, Medium")?.sendActions(for: .touchUpInside)
        XCTAssertEqual(field.text, "👋🏽")
        XCTAssertNil(picker.popover)
        wait("it is kept") { YapEmojiRecentsStore(store: self.store).load().emojiSkinTones == ["👋": .medium] }
        pump(0.1)
        XCTAssertEqual((grid.cellForItem(at: IndexPath(item: 0, section: 2)) as? YapEmojiCell)?.label.text, "👋🏽")

        // The finger that opened it slides to another and lets go.
        func hold(_ point: CGPoint) throws {
            picker.landed(at: point)
            picker.holdBegan(at: point)
            popover = try XCTUnwrap(picker.popover)
        }
        func middle(_ view: UIView) -> CGPoint { view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: picker) }
        let other = try place(picker, 2, 1)
        try hold(other)
        let dark = middle(try XCTUnwrap(button("Raised back of hand, Dark")))
        picker.holdMoved(to: dark)
        XCTAssertEqual(popover.target, .tone(.dark))
        picker.holdEnded(at: dark)
        XCTAssertEqual(field.text, "👋🏽🤚🏿")
        XCTAssertEqual(drawers.text(for: try XCTUnwrap(YapEmojiCatalog.shared.emoji(for: "👋"))), "👋🏽", "it kept its own")
        // One that slides away means neither.
        try hold(other)
        picker.holdMoved(to: CGPoint(x: other.x, y: picker.bounds.maxY + 60))
        picker.holdEnded(at: CGPoint(x: other.x, y: picker.bounds.maxY + 60))
        XCTAssertNil(picker.popover)

        // The pin.
        try hold(wave)
        picker.holdEnded(at: wave)
        button("Pin")?.sendActions(for: .touchUpInside)
        XCTAssertEqual(drawers.favourites.pinned, ["👋"])
        wait("it goes by itself") { picker.popover == nil }
        wait("the ribbon has it too") { YapEmojiFavouritesStore(store: self.store).load().pinned == ["👋"] }
        XCTAssertEqual(field.text, "👋🏽🤚🏿", "nothing was typed")

        // A finger beside it puts it away and picks nothing; the next one picks again.
        try hold(wave)
        XCTAssertNotNil(button("Unpin"))
        picker.holdEnded(at: wave)
        picker.landed(at: CGPoint(x: 4, y: grid.frame.maxY - 4))
        XCTAssertNil(picker.popover)
        XCTAssertFalse(grid.collectionView(grid, shouldHighlightItemAt: IndexPath(item: 3, section: 2)))
        picker.landed(at: other)
        XCTAssertTrue(grid.collectionView(grid, shouldHighlightItemAt: IndexPath(item: 3, section: 2)))
        // So does scrolling, and so does Privacy Lock.
        try hold(wave)
        grid.scrollViewWillBeginDragging(grid)
        XCTAssertNil(picker.popover)
        try hold(wave)
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        host.session.isPrivacyLocked = true
        pump(0.1)
        XCTAssertNil(picker.popover)
        XCTAssertEqual(grid.shelf.emoji.map(\.character), YapEmojiFavourites.starters)
        XCTAssertFalse(grid.shelf.isOwn)
        go(picker, to: 2)
        try hold(try place(picker, 2, 0))
        XCTAssertNil(button("Pin"), "there is nothing to pin under it")
        XCTAssertEqual(views(UIButton.self, in: popover).count, 6)
        // And with the drawer it goes.
        drawers.close()
        pump(0.5)
        XCTAssertNil(picker.popover)
    }

    func testAnEmojiOnTheEdgesOfferIsAllInsideTheDrawer() throws {
        let host = showKeyboard(), picker = try openEmoji(host)
        go(picker, to: 2)
        for path in picker.grid.indexPathsForVisibleItems {
            let point = try place(picker, path.section, path.item)
            guard picker.grid.frame.contains(point) else { continue }
            picker.landed(at: point)
            picker.holdBegan(at: point)
            let popover = try XCTUnwrap(picker.popover)
            XCTAssertTrue(picker.bounds.contains(popover.frame), "\(path): \(popover.frame)")
            // ABC and Delete are in front of the drawer.
            for x in [0, picker.bar.frame.maxX] {
                let key = CGRect(x: x, y: picker.bar.frame.minY, width: picker.bar.frame.minX, height: picker.bar.frame.height)
                XCTAssertFalse(popover.frame.intersects(key), "\(path): \(popover.frame)")
            }
            picker.dismiss(isAnimated: false)
        }
    }

    func testTheEmojiDrawerFitsAnIPhoneOnItsSideAndNoFullAccess() throws {
        // On a view of its own: the host has no size class of an iPhone on its side.
        let picker = YapEmojiPickerView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 760, height: 300))
        window.isHidden = false
        window.addSubview(picker)
        let look = YapEmojiPickerLook(
            label: .black, secondaryLabel: .darkGray, plate: .white, plateLabel: .black,
            panel: .white, accent: .systemOrange
        )
        let model = YapKeyboardDrawerModel(store: nil)
        model.show(.emoji)
        let shelf = model.emojiShelf
        // Over the letters, and over the voice-only keyboard's own keys.
        for (coversLetters, isCompact, size) in [
            (true, true, CGSize(width: 750, height: 165)), (true, true, CGSize(width: 480, height: 165)),
            (false, true, CGSize(width: 750, height: 128)), (true, false, CGSize(width: 320, height: 211)),
            (true, false, CGSize(width: 375, height: 211)), (false, false, CGSize(width: 402, height: 180))
        ] {
            picker.frame = CGRect(origin: .zero, size: size)
            picker.show(YapEmojiPickerView.Content(
                shelf: shelf, tones: YapEmojiSkinTones(), pinned: [], canPin: true, isPrivacyLocked: false, category: .people,
                jump: Int(size.width + size.height), isJumpAnimated: false, isCompact: isCompact, barEnds: coversLetters ? 49 : nil, look: look
            ))
            picker.layoutIfNeeded()
            picker.grid.layoutIfNeeded()
            let label = "\(coversLetters) \(isCompact) \(size)"
            for part in [picker.bar.frame, picker.grid.frame] { XCTAssertTrue(picker.bounds.contains(part), "\(label): \(part)") }
            XCTAssertFalse(picker.bar.frame.intersects(picker.grid.frame), label)
            XCTAssertGreaterThanOrEqual(picker.grid.frame.height, coversLetters ? (isCompact ? 132 : 175) : 96, label)
            XCTAssertGreaterThanOrEqual(picker.bar.bounds.width / 10, size.width < 375 ? 22 : 27, label)
            XCTAssertEqual(
                picker.grid.contentOffset.x,
                picker.grid.metrics.offset(of: 2, viewport: picker.grid.bounds.width),
                accuracy: 0.5, label
            )
            let point = try place(picker, 2, 0)
            picker.landed(at: point)
            picker.holdBegan(at: point)
            XCTAssertTrue(picker.bounds.contains(try XCTUnwrap(picker.popover).frame), label)
            if let folder = ProcessInfo.processInfo.environment["YAP_KEYBOARD_TESTS_PICTURES"], !folder.isEmpty {
                pump(0.2)
                let image = UIGraphicsImageRenderer(size: size).image { context in
                    UIColor(white: 0.85, alpha: 1).setFill()
                    context.fill(picker.bounds)
                    picker.layer.render(in: context.cgContext)
                }
                try image.pngData()?.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("emoji-fit-\(coversLetters)-\(Int(size.width)).png")
                )
            }
            picker.dismiss(isAnimated: false)
        }
        // It is turned, and turned back: the same section is at the leading edge.
        for size in [CGSize(width: 750, height: 165), CGSize(width: 402, height: 211)] {
            picker.frame = CGRect(origin: .zero, size: size)
            picker.layoutIfNeeded()
            picker.grid.layoutIfNeeded()
            XCTAssertEqual(picker.bar.category, .people)
            XCTAssertEqual(
                picker.grid.contentOffset.x,
                picker.grid.metrics.offset(of: 2, viewport: picker.grid.bounds.width),
                accuracy: 0.5, "\(size)"
            )
        }

        // Without Full Access what is picked is there for as long as the keyboard is.
        let host = showKeyboard(), open = try openEmoji(host, storage: false)
        XCTAssertEqual(open.bar.category, .smileys)
        pick(open, 1, 0)
        host.session.drawers.close()
        pump(0.5)
        let again = try openEmoji(host, storage: false)
        XCTAssertEqual(again.bar.category, .recents)
        XCTAssertEqual(again.grid.shelf.emoji.map(\.character), ["😀"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeFolder.appendingPathComponent("KeyboardDrawers/emoji-recents.json").path))
    }

    /// "Reset Keyboard Dictionary", on a keyboard that is up and on one that was not.
    func testResettingTheDictionaryForgetsPinnedAndUsedEmoji() throws {
        let kept = YapEmojiFavouritesStore(store: store), recents = YapEmojiRecentsStore(store: store)
        var isForgotten: Bool {
            kept.load() == YapEmojiFavourites() && recents.load().entries.isEmpty && recents.load().emojiSkinTones.isEmpty
        }
        func keepSome() throws {
            try kept.record("🍕")
            try kept.setPinned(true, "🎈")
            try recents.record("👍🏿", tone: .dark)
            XCTAssertEqual(kept.load().pinned, ["🎈"])
        }
        let session = showKeyboard().session
        session.drawers.hasStorage = true
        pump()
        try keepSome()
        session.drawers.show(.emoji)
        wait("they are read") { session.drawers.favourites.pinned == ["🎈"] }
        session.forgetLearning()
        XCTAssertEqual(session.drawers.favourites, YapEmojiFavourites())
        XCTAssertTrue(session.drawers.recents.entries.isEmpty)
        wait("they are off the disk") { isForgotten }

        try keepSome()
        let missed = store.loadKeyboardPreferences().dictionaryResetGeneration + 1_000
        session.honorReset(generation: missed)
        wait("and for a reset it had missed") { isForgotten }
        // Which it acts on once.
        try keepSome()
        session.honorReset(generation: missed)
        pump(0.2)
        XCTAssertEqual(kept.load().pinned, ["🎈"])
    }

    func testTheMainGuessIsWrittenByItsOwnViewAndSaysWhatTheBarSays() throws {
        let host = showKeyboard()
        func words(in view: UIView) -> [YapMorphingWordView] {
            (view as? YapMorphingWordView).map { [$0] } ?? view.subviews.flatMap(words)
        }
        try tap(host, typing: "tomor")
        wait("there is a guess") { host.session.quickType.primary != nil }
        pump(0.1)
        let shown = try XCTUnwrap(words(in: host.container).first)
        XCTAssertEqual(shown.text, host.session.quickType.primary?.displayText)
        try save(picture: host, "hands-guess-moving")
        pump(0.6)
        XCTAssertFalse(shown.isMoving, "it is only drawn while its letters move")
        try save(picture: host, "hands-guess")
        // It shows no more than the bar does: in a password there is none.
        field.isSecureTextEntry = true
        host.controller.textDidChange(nil)
        pump(0.1)
        XCTAssertTrue(words(in: host.container).isEmpty)
    }

    // MARK: - The Three Words

    func testNoHapticEngineIsKept() {
        let host = showKeyboard()
        XCTAssertFalse(host.session.feedback.holdsHapticEngine)
        // As an iPhone with motion turned down: there is not even one made.
        host.session.feedback.reducesMotion = { true }
        for word in YapTactileWord.allCases { host.session.feedback.say(word) }
        XCTAssertFalse(host.session.feedback.holdsHapticEngine)
        host.session.feedback.reducesMotion = { false }
        host.session.feedback.settings.modifierHaptics = false
        host.session.feedback.say(.committed)
        XCTAssertFalse(host.session.feedback.holdsHapticEngine)
        host.session.feedback.settings.modifierHaptics = true
        for word in YapTactileWord.allCases { host.session.feedback.say(word) }
        wait("none is left") { !host.session.feedback.holdsHapticEngine }
        host.session.feedback.say(.committed)
        host.controller.viewWillDisappear(false)
        XCTAssertFalse(host.session.feedback.holdsHapticEngine)
        // Turned down in the middle of a word, one way or the other.
        // On a keyboard of its own each: one that has asked knows that a simulator has no engine.
        let ends: [(YapKeyboardFeedbackController) -> Void] = [
            { $0.settings.modifierHaptics = false },
            {
                $0.reducesMotion = { true }
                NotificationCenter.default.post(name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
            }
        ]
        for end in ends {
            let feedback = showKeyboard().session.feedback
            feedback.say(.committed)
            XCTAssertTrue(feedback.holdsHapticEngine)
            end(feedback)
            XCTAssertFalse(feedback.holdsHapticEngine)
        }
    }

    // MARK: - How Keys and Swipes Feel

    /// A finger on the way through `word`, at the pace of one that swipes, some 500 points a
    /// second. Ends still down.
    private func swipe(_ host: Host, _ word: String) throws -> Finger {
        let deck = host.surface.deck
        let geometry = try XCTUnwrap(YapGlideKeyboardGeometry(snapshot: deck.snapshot))
        let finger = Finger()
        let letters = geometry.idealPath(for: word)
        var path = Array(letters.prefix(1))
        for (from, to) in zip(letters, letters.dropFirst()) {
            let steps = max(1, Int(hypot(to.x - from.x, to.y - from.y) / 6))
            path += (1...steps).map { step in
                let share = CGFloat(step) / CGFloat(steps)
                return CGPoint(x: from.x + (to.x - from.x) * share, y: from.y + (to.y - from.y) * share)
            }
        }
        for (index, point) in path.enumerated() {
            finger.point = point
            finger.time = YapKeyboardTypingSession.now()
            if index == 0 { deck.touchesBegan([finger], with: nil) } else { deck.touchesMoved([finger], with: nil) }
            pump(0.012)
        }
        finger.time = YapKeyboardTypingSession.now()
        return finger
    }

    private func feel(_ host: Host) -> () -> [YapHapticTap] {
        final class Log { var taps: [YapHapticTap] = [] }
        let log = Log()
        host.session.feedback.onFeel = { log.taps.append($0) }
        return {
            defer { log.taps = [] }
            return log.taps
        }
    }

    func testAKeyIsFeltAsItsThemeGoingDownAndComingUp() throws {
        let host = showKeyboard { $0.themeID = .bramsOrange }
        let felt = feel(host), deck = host.surface.deck, theme = host.session.feedback.felt
        XCTAssertEqual(theme.click, YapKeyboardTheme.haptics(for: .bramsOrange).click)
        for (id, kind) in [(YapKeyID.space, YapKeyFeedbackKind.space), (.delete, .delete), (.shift, .modifier)] {
            let key = try XCTUnwrap(deck.snapshot.key(id))
            let finger = Finger()
            finger.point = CGPoint(x: key.visualFrame.midX, y: key.visualFrame.midY)
            finger.time = YapKeyboardTypingSession.now()
            deck.touchesBegan([finger], with: nil)
            XCTAssertEqual(felt(), [try XCTUnwrap(theme.keyDown(kind))], "\(kind)")
            pump(0.06)
            finger.time = YapKeyboardTypingSession.now()
            deck.touchesEnded([finger], with: nil)
            XCTAssertEqual(felt(), [try XCTUnwrap(theme.keyUp(kind))], "\(kind)")
        }
        // Another theme, and it is another key.
        host.session.settings.themeID = .matchaBotanical
        try tap(host, typing: "a")
        XCTAssertEqual(felt(), [try XCTUnwrap(host.session.feedback.felt.keyDown(.character))])
        XCTAssertNotEqual(host.session.feedback.felt.click, theme.click)
        host.session.settings.hapticFeedbackEnabled = false
        try tap(host, typing: "a ")
        XCTAssertEqual(felt(), [])
        XCTAssertFalse(host.session.feedback.holdsTypingEngine)
    }

    func testASwipeIsFeltOnTheWayAndOnceAsItsWordGoesIn() throws {
        let host = showKeyboard { $0.themeID = .bramsOrange }
        let felt = feel(host), deck = host.surface.deck, feedback = host.session.feedback
        var finger = try swipe(host, "hello")
        XCTAssertTrue(feedback.followsGlide)
        let way = felt()
        XCTAssertGreaterThan(way.count, 2, "the key it landed on, and some on the way")
        deck.touchesEnded([finger], with: nil)
        XCTAssertEqual(felt().map(\.intensity), [feedback.felt.swipe.wordCommitIntensity])
        XCTAssertFalse(feedback.followsGlide)
        XCTAssertTrue(field.text.lowercased().contains("hello"), field.text)

        // Cancelled, or the keyboard goes away: no word, and nothing more is felt.
        finger = try swipe(host, "world")
        _ = felt()
        deck.touchesCancelled([finger], with: nil)
        XCTAssertFalse(feedback.followsGlide)
        XCTAssertEqual(felt(), [])

        // Its own switch, and the keys are felt all the same.
        host.session.settings.haptics.swipe.enabled = false
        finger = try swipe(host, "world")
        XCTAssertFalse(feedback.followsGlide)
        deck.touchesEnded([finger], with: nil)
        XCTAssertEqual(felt(), [try XCTUnwrap(feedback.felt.keyDown(.character))], "the key it landed on")

        // Turned off under a moving finger.
        host.session.settings.haptics.swipe.enabled = true
        finger = try swipe(host, "world")
        XCTAssertTrue(feedback.followsGlide)
        feedback.settings.hapticFeedbackEnabled = false
        XCTAssertFalse(feedback.followsGlide)
        feedback.settings.hapticFeedbackEnabled = true
        _ = felt()
        deck.touchesEnded([finger], with: nil)
        XCTAssertEqual(felt(), [])

        finger = try swipe(host, "hello")
        XCTAssertTrue(feedback.followsGlide)
        host.controller.viewWillDisappear(false)
        XCTAssertFalse(feedback.followsGlide)
        XCTAssertFalse(feedback.holdsTypingEngine)
    }

    /// Haptic Strength is saved with the settings' tuning. The keyboard goes by it as it comes up,
    /// and when it is changed while the keyboard is up.
    func testHapticStrengthReachesTheKeyboard() throws {
        var state = YapSettingsState(settings: store.loadSettings(), keyboard: .default, tuning: nil)
        state.hapticStrength = .whisper
        XCTAssertTrue(store.saveSettingsTuning(state.tuning))
        let host = showKeyboard { $0.themeID = .bramsOrange }
        let theme = YapKeyboardTheme.haptics(for: .bramsOrange).click.intensity
        wait("the theme is turned down") { host.session.feedback.felt.click.intensity < theme }
        let felt = feel(host)
        try tap(host, typing: "a")
        let tap = try XCTUnwrap(felt().first)
        XCTAssertEqual(tap.intensity, theme * 0.7, accuracy: 0.001)

        state.hapticStrength = .off
        XCTAssertTrue(store.saveSettingsTuning(state.tuning))
        host.session.studio.reload()
        wait("and off") { host.session.feedback.felt.route == .silent }
        try self.tap(host, typing: "a")
        XCTAssertEqual(felt(), [])
    }

    // MARK: - The Pad in Keyboard Haptics

    /// A swipe over the pad is the pad's: the way back to the last page waits for its finger to
    /// lift, and for none that landed beside it.
    func testTheWayBackWaitsForTheSwipesOfThePad() throws {
        let page = UIViewController(), list = UIScrollView(), pad = YapSwipeKeepingView(), beside = UIView()
        let navigation = UINavigationController(rootViewController: UIViewController())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = navigation
        window.isHidden = false
        defer { window.isHidden = true }
        navigation.pushViewController(page, animated: false)
        list.frame = page.view.bounds
        pad.frame = CGRect(x: 60, y: 120, width: 258, height: 172)
        beside.frame = CGRect(x: 60, y: 400, width: 258, height: 172)
        page.view.addSubview(list)
        list.addSubview(pad)
        list.addSubview(beside)
        window.layoutIfNeeded()

        var ways = [try XCTUnwrap(navigation.interactivePopGestureRecognizer), list.panGestureRecognizer]
        if #available(iOS 26.0, *) { ways.append(try XCTUnwrap(navigation.interactiveContentPopGestureRecognizer)) }
        let keeper = pad.keeper
        XCTAssertTrue(pad.gestureRecognizers?.contains(keeper) == true)
        XCTAssertTrue(keeper.delegate === pad)
        for way in ways {
            XCTAssertEqual(keeper.delegate?.gestureRecognizer?(keeper, shouldBeRequiredToFailBy: way), true, "\(way)")
            XCTAssertFalse(pad.gestureRecognizerShouldBegin(way))
            XCTAssertFalse(keeper.canBePrevented(by: way))
            XCTAssertTrue(way.isEnabled, "it goes on working beside the pad")
        }
        // Neither a pan beside the pad nor a tap around it is held up.
        let other = UIPanGestureRecognizer(), press = UITapGestureRecognizer()
        beside.addGestureRecognizer(other)
        page.view.addGestureRecognizer(press)
        for one in [other, press] {
            XCTAssertEqual(keeper.delegate?.gestureRecognizer?(keeper, shouldBeRequiredToFailBy: one), false)
        }
        // The pad still gets every touch, and at once.
        XCTAssertFalse(keeper.cancelsTouchesInView || keeper.delaysTouchesBegan || keeper.delaysTouchesEnded)
        XCTAssertTrue(pad.gestureRecognizerShouldBegin(keeper))
        // It has the finger as it lands. One that only began to follow it later would be too late.
        let finger = Finger()
        keeper.touchesBegan([finger], with: UIEvent())
        XCTAssertTrue(keeper.finger === finger)
        keeper.reset()
        XCTAssertNil(keeper.finger, "ready for the next one")
    }
}
