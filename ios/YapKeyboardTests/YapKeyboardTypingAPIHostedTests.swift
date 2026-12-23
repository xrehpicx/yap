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

    // MARK: - The Field, the Host and the Finger

    /// A real text view, seen the way a keyboard sees one.
    private final class Field: NSObject, UITextDocumentProxy {
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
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

        func layOut() {
            let height = controller.view.constraints.first {
                $0.firstItem === controller.view && $0.firstAttribute == .height && $0.priority == UILayoutPriority(999)
            }?.constant ?? 0
            for _ in 0..<2 {
                container.frame = CGRect(x: 0, y: 0, width: 402, height: height)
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

    private func showKeyboard(_ change: (inout YapKeyboardPreferences) -> Void = { _ in }) -> Host {
        var preferences = YapKeyboardPreferences.default
        preferences.defaultDeckMode = .abc
        change(&preferences)
        XCTAssertTrue(store.saveKeyboardPreferences(preferences))
        let host = Host(store: store)
        hosts.append(host)
        host.controller.viewWillAppear(false)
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
        hear("hunter two", host, try dictate(host))
        XCTAssertEqual(field.text, "")

        field = Field()
        let waiting = showKeyboard { $0.customization.fusion.landing = .proofStrip }
        let request = try dictate(waiting)
        hear("read this first", waiting, request)
        XCTAssertEqual(field.text, "")
        finish("Read this first.", waiting, request)
        XCTAssertEqual(field.text, "")
        XCTAssertNotEqual(waiting.session.studio.proof.state, .empty)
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
        XCTAssertEqual(field.text, "At Gate B12, seat 4")
        XCTAssertNil(host.session.incomingChip)
        XCTAssertNil(store.loadIncomingChipPayload())
        host.session.useIncomingChip(chip) { self.field.insertText($0) }
        XCTAssertEqual(field.text, "At Gate B12, seat 4")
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

    func testAWebAddressIsNotTidiedUp() {
        field.keyboardType = .URL
        let host = showKeyboard { $0.customization.fusion.tone = .polished }
        XCTAssertEqual(host.session.studio.receive("yap dot app slash keyboard now"), .insert("yap dot app slash keyboard now"))
        field = Field()
        host.controller.textDidChange(nil)
        XCTAssertNotEqual(host.session.studio.receive("this is a plain field now"), .insert("this is a plain field now"))
    }

    // MARK: - The Three Words

    func testNoHapticEngineIsKept() {
        let host = showKeyboard()
        XCTAssertFalse(host.session.feedback.holdsHapticEngine)
        for word in YapTactileWord.allCases { host.session.feedback.say(word) }
        wait("none is left") { !host.session.feedback.holdsHapticEngine }
        host.session.feedback.say(.committed)
        host.controller.viewWillDisappear(false)
        XCTAssertFalse(host.session.feedback.holdsHapticEngine)
    }
}
