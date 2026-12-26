import SwiftUI
import UIKit
import XCTest
import YapCore

/// Reed, the Customization Studio and the profiles a Shortcut sets, on Yap Keyboard's real
/// controller: laid out as the keyboard's host lays it out, typed on with touches, and typing
/// into a text field of the test's own.
///
/// `run-on-simulator.sh` compiles these with the keyboard's sources, next to
/// `YapKeyboardHostedLayoutTests`, which says how the host was read off the real one.
@MainActor
final class YapKeyboardStudioHostedTests: XCTestCase {
    private static let width: CGFloat = 402
    /// What Yap Keyboard asks for with nothing changed.
    private static let usualHeight: CGFloat = 255

    private var store: YapSharedStore!
    private var storeFolder: URL!
    private var defaultsSuite: String!
    private var field: TextField!
    private var originalProxy: IMP?

    override func setUp() async throws {
        try await super.setUp()
        let id = UUID().uuidString
        let parent = ProcessInfo.processInfo.environment["YAP_KEYBOARD_TESTS_STORES"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        storeFolder = parent.appendingPathComponent("yap-keyboard-studio-store-\(id)", isDirectory: true)
        defaultsSuite = "com.yap-dictate.ios.keyboard-tests.\(id)"
        store = YapSharedStore(
            customContainerURL: storeFolder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        )
        field = TextField()
        // The controller's proxy is the system's to give. Here it is the test's field.
        let answer: @convention(block) (AnyObject) -> AnyObject = { [unowned self] _ in self.field }
        originalProxy = method_setImplementation(try proxyGetter(), imp_implementationWithBlock(answer))
    }

    override func tearDown() async throws {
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

    /// A text field with a cursor in it, as an app would show it to a keyboard.
    private final class TextField: NSObject, UITextDocumentProxy {
        var before = ""
        var after = ""
        var selected = ""
        @objc var isSecureTextEntry = false
        @objc var keyboardType = UIKeyboardType.default
        @objc var textContentType: UITextContentType!
        @objc var returnKeyType = UIReturnKeyType.default
        @objc var autocapitalizationType = UITextAutocapitalizationType.none
        @objc var autocorrectionType = UITextAutocorrectionType.default
        @objc var spellCheckingType = UITextSpellCheckingType.default
        var identifier = UUID()
        /// It does not say whether it is a password's.
        var saysNothing = false

        override func responds(to selector: Selector!) -> Bool {
            !(saysNothing && selector == #selector(getter: isSecureTextEntry)) && super.responds(to: selector)
        }

        var text: String { before + selected + after }
        var documentContextBeforeInput: String? { before }
        var documentContextAfterInput: String? { after }
        var selectedText: String? { selected.isEmpty ? nil : selected }
        var documentInputMode: UITextInputMode? { nil }
        @objc var documentIdentifier: UUID { identifier }
        var hasText: Bool { !text.isEmpty }

        func adjustTextPosition(byCharacterOffset offset: Int) {
            let whole = Array((before + after).utf16), place = min(max(before.utf16.count + offset, 0), whole.count)
            before = String(decoding: whole[..<place], as: UTF16.self)
            after = String(decoding: whole[place...], as: UTF16.self)
        }

        func insertText(_ text: String) {
            selected = ""
            before += text
        }

        func deleteBackward() {
            if selected.isEmpty { _ = before.popLast() } else { selected = "" }
        }

        func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
        func unmarkText() {}
    }

    @MainActor
    private final class Host {
        let controller: KeyboardViewController
        let container = UIView(frame: .zero)
        /// SwiftUI only lays its views out, and says where they are, in a window.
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

        var askedHeight: CGFloat {
            controller.view.constraints.first {
                $0.firstItem === controller.view && $0.firstAttribute == .height && $0.priority == UILayoutPriority(999)
            }?.constant ?? 0
        }

        func layOut(width: CGFloat = YapKeyboardStudioHostedTests.width) {
            for _ in 0..<2 {
                container.frame = CGRect(x: 0, y: 0, width: width, height: askedHeight)
                container.setNeedsLayout()
                container.layoutIfNeeded()
            }
        }

        var surface: YapKeyboardSurfaceController {
            controller.children.compactMap { $0 as? YapKeyboardSurfaceController }[0]
        }
        var deck: YapKeyDeckSurfaceView { surface.deck }
        var session: YapKeyboardTypingSession { surface.session }
        var viewModel: KeyboardExtensionViewModel {
            Mirror(reflecting: controller).children.first { $0.label == "viewModel" }!.value as! KeyboardExtensionViewModel
        }
    }

    /// A finger on the glass, as UIKit reports one.
    private final class Finger: UITouch {
        var point = CGPoint.zero
        var time: TimeInterval = 0
        override var timestamp: TimeInterval { time }
        override var majorRadius: CGFloat { 12 }
        override func location(in view: UIView?) -> CGPoint { point }
    }

    /// The keyboard, up in the test's field.
    private func showKeyboard(_ change: (inout YapKeyboardPreferences) -> Void = { _ in }) -> Host {
        var preferences = YapKeyboardPreferences.default
        preferences.defaultDeckMode = .abc
        change(&preferences)
        XCTAssertTrue(store.saveKeyboardPreferences(preferences))
        let host = Host(store: store)
        host.controller.viewWillAppear(false)
        host.layOut()
        return host
    }

    private func pump(_ seconds: TimeInterval = 0.02) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func wait(_ message: String, until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(4)
        while !condition(), Date() < deadline { pump(0.01) }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    /// The cursor goes to another field.
    private func moveTo(_ host: Host, _ change: (TextField) -> Void) {
        field = TextField()
        change(field)
        host.controller.textDidChange(nil)
        host.layOut()
    }

    private var clock: TimeInterval = YapKeyboardTypingSession.now()

    /// Puts a finger down, moves it through `path` and lifts it, `duration` later.
    private func drag(_ deck: YapKeyDeckSurfaceView, through path: [CGPoint], duration: TimeInterval = 0.06) {
        clock = max(clock + 0.6, YapKeyboardTypingSession.now())
        let finger = Finger()
        finger.point = path[0]
        finger.time = clock
        deck.touchesBegan([finger], with: nil)
        for (index, point) in path.enumerated().dropFirst() {
            finger.point = point
            finger.time = clock + duration * Double(index) / Double(path.count)
            deck.touchesMoved([finger], with: nil)
        }
        finger.time = clock + duration
        deck.touchesEnded([finger], with: nil)
    }

    private func tap(_ deck: YapKeyDeckSurfaceView, _ key: YapKeySpec) {
        drag(deck, through: [CGPoint(x: key.visualFrame.midX, y: key.visualFrame.midY)])
    }

    private func tap(_ deck: YapKeyDeckSurfaceView, typing text: String) throws {
        for character in text {
            let key = try XCTUnwrap(
                character == " " ? deck.snapshot.key(.space) : deck.snapshot.key(typing: String(character)), "\(character)"
            )
            tap(deck, key)
        }
    }

    private func key(_ deck: YapKeyDeckSurfaceView, _ action: YapKeyAction) throws -> YapKeySpec {
        try XCTUnwrap(deck.snapshot.keys.first { $0.action == action }, action.rawValue)
    }

    private func flick(_ deck: YapKeyDeckSurfaceView, from point: CGPoint, dx: CGFloat = 0, dy: CGFloat = 0) {
        drag(deck, through: (0...4).map { CGPoint(x: point.x + dx * CGFloat($0) / 4, y: point.y + dy * CGFloat($0) / 4) })
    }

    // MARK: - Nothing Changed

    func testAKeyboardNobodyHasChangedIsTheOneItAlwaysWas() throws {
        let host = showKeyboard()
        XCTAssertEqual(host.askedHeight, Self.usualHeight)
        XCTAssertFalse(host.session.isReed)
        XCTAssertFalse(host.deck.isShowingReed)
        XCTAssertNil(host.deck.reedView)
        // The caps and the glyphs, and not one layer more.
        XCTAssertEqual(host.deck.layer.sublayers?.filter { !($0.delegate is UIView) }.count, 2)
        XCTAssertEqual(host.deck.palette.craft, .default)
        XCTAssertEqual(host.deck.palette, YapKeyboardSurfacePalette.resolve(
            appearance: .default, fallbackIsDark: host.deck.palette.isDark, overSystemBackdrop: true, accessibility: .current
        ))
        XCTAssertEqual(host.session.coordinator.letterKeys, .qwerty)
        XCTAssertEqual(host.deck.snapshot.request.options, .default)
        XCTAssertEqual(host.deck.alpha, 1)
        try tap(host.deck, typing: "yap ")
        XCTAssertEqual(field.text, "yap ")
        XCTAssertEqual(store.loadKeycapWear(), YapKeycapWear(), "nothing is counted")
    }

    // MARK: - Reed

    func testReedIsOneRowTallAndAsWideAsTheKeyboard() throws {
        for width in [390, 393, 402, 440] as [CGFloat] {
            let host = showKeyboard { $0.customization.fusion.blend = 0.5 }
            host.layOut(width: width)
            XCTAssertEqual(host.askedHeight, 108, "\(width)")
            let bounds = CGRect(x: 0, y: 0, width: width, height: 108)
            XCTAssertEqual(host.controller.view.frame, bounds)
            XCTAssertEqual(host.deck.frame, bounds)
            XCTAssertTrue(host.deck.isShowingReed)
            let reed = try XCTUnwrap(host.deck.reedView)
            XCTAssertEqual(reed.frame, bounds)
            XCTAssertFalse(reed.isHidden)

            // Every letter is over the place it has on the whole deck, and inside the strip.
            let layout = try XCTUnwrap(host.session.reed.layout)
            let whole = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: width))
            for (index, letter) in "abcdefghijklmnopqrstuvwxyz".enumerated() {
                let key = try XCTUnwrap(whole.key(typing: String(letter)))
                XCTAssertEqual(layout.letterFrames[index].midX, key.visualFrame.midX, accuracy: 0.01, "\(letter) \(width)")
                XCTAssertGreaterThan(layout.letterFrames[index].width, 20)
                XCTAssertTrue(layout.stripFrame.contains(layout.letterFrames[index].insetBy(dx: 0.01, dy: 0.01)), "\(letter)")
            }
            // Nothing on the bar is over anything else, the microphone among it.
            let bar = [layout.lampFrame] + layout.candidateFrames + [host.session.reed.micFrame, layout.deleteFrame]
            for (left, right) in zip(bar, bar.dropFirst()) { XCTAssertEqual(left.maxX, right.minX, accuracy: 0.01) }
            XCTAssertEqual(bar.last?.maxX ?? 0, width, accuracy: 0.01)
            // The strip is Reed's to touch and the microphone is not.
            XCTAssertTrue(host.deck.point(inside: CGPoint(x: 100, y: 70), with: nil))
            XCTAssertTrue(host.deck.point(inside: CGPoint(x: layout.deleteFrame.midX, y: 20), with: nil))
            XCTAssertFalse(host.deck.point(inside: CGPoint(x: host.session.reed.micFrame.midX, y: 20), with: nil))
        }
    }

    /// Pulls the bar as the pan recognizer does.
    private func pull(_ host: Host, by dy: CGFloat) {
        clock = max(clock + 1, YapKeyboardTypingSession.now())
        let reed = host.session.reed
        let id = UInt64(clock * 1_000)
        reed.touch(id, .began, at: CGPoint(x: 150, y: 20), time: clock)
        for step in 1...6 {
            reed.touch(id, .moved, at: CGPoint(x: 150, y: 20 + dy * CGFloat(step) / 6), time: clock + 0.02 * Double(step))
        }
        reed.touch(id, .ended, at: CGPoint(x: 150, y: 20 + dy), time: clock + 0.14)
        host.layOut()
    }

    func testPullingTheBarGoesDownToReedAndBackUp() throws {
        let host = showKeyboard()
        XCTAssertEqual(host.askedHeight, Self.usualHeight)
        // Not far enough: it springs back.
        pull(host, by: 20)
        XCTAssertEqual(host.askedHeight, Self.usualHeight)
        XCTAssertFalse(host.session.isReed)
        XCTAssertTrue(CATransform3DIsIdentity(host.deck.layer.sublayerTransform), "nothing of the preview is left")

        pull(host, by: 60)
        XCTAssertEqual(host.askedHeight, 108)
        XCTAssertTrue(host.session.isReed)
        XCTAssertTrue(host.deck.isShowingReed)
        XCTAssertEqual(host.deck.bounds.size, CGSize(width: Self.width, height: 108))
        XCTAssertTrue(CATransform3DIsIdentity(host.deck.layer.sublayerTransform))
        XCTAssertEqual(host.surface.view.alpha, 1)

        pull(host, by: -40)
        XCTAssertEqual(host.askedHeight, Self.usualHeight)
        XCTAssertFalse(host.deck.isShowingReed)
        XCTAssertEqual(host.deck.snapshot.size, CGSize(width: Self.width, height: Self.usualHeight))
        XCTAssertEqual(host.deck.snapshot.rows.map(\.count), [10, 9, 9, 3])
        try tap(host.deck, typing: "ok")
        XCTAssertEqual(field.text, "ok")
    }

    /// The Studio's switch and the bar are one setting. Where nothing can be saved the keyboard
    /// remembers by itself.
    func testAPullIsSavedWithTheStudiosSwitch() {
        for (mode, whole) in [(YapKeyboardDeckMode.abc, nil), (.voice, 1.0)] as [(YapKeyboardDeckMode, Double?)] {
            let host = showKeyboard {
                $0.defaultDeckMode = mode
                $0.customization.fusion.blend = mode == .abc ? nil : 1
            }
            host.viewModel.hasFullAccess = true
            pull(host, by: 60)
            XCTAssertEqual(host.askedHeight, 108)
            wait("Reed is on in the Studio") { self.store.loadKeyboardPreferences().customization.fusion.blend == 0.5 }
            pull(host, by: -40)
            XCTAssertEqual(host.askedHeight, Self.usualHeight)
            wait("and off again") { self.store.loadKeyboardPreferences().customization.fusion.blend == whole }
            XCTAssertTrue(host.session.isDeckActive, "the letters stay, whichever keyboard is the usual one")
        }
        let host = showKeyboard()
        pull(host, by: 60)
        XCTAssertNil(store.loadKeyboardPreferences().customization.fusion.blend)
        let next = Host(store: store)
        next.controller.viewWillAppear(false)
        next.layOut()
        XCTAssertEqual(next.askedHeight, 108)
        // Switched on and off in the Studio since: that is the last word.
        store.updateKeyboardPreferences { $0.customization.fusion.blend = 0.5 }
        pump(0.2)
        store.updateKeyboardPreferences { $0.customization.fusion.blend = nil }
        wait("the whole keyboard is back") { next.askedHeight == Self.usualHeight }
    }

    func testAPullDownFromReedPutsTheKeyboardAway() {
        let host = showKeyboard { $0.customization.fusion.blend = 0.5 }
        var asked: [YapReedPosture] = []
        host.session.reed.onTransition = { asked.append($0) }
        pull(host, by: 50)
        XCTAssertEqual(asked, [.dismissed])
        // It comes back as it was.
        host.controller.viewWillAppear(false)
        XCTAssertEqual(host.session.reed.posture, .reed)
    }

    /// Where every character counts the whole keyboard comes up, Reed cannot be pulled back
    /// down, and the next ordinary field has Reed again.
    func testReedMakesWayWhereEveryCharacterCounts() {
        let host = showKeyboard { $0.customization.fusion.blend = 0.5 }
        XCTAssertEqual(host.askedHeight, 108)
        let restricted: [(String, (TextField) -> Void)] = [
            ("password", { $0.isSecureTextEntry = true }),
            ("web address", { $0.keyboardType = .URL }),
            ("email", { $0.keyboardType = .emailAddress }),
            ("one-time code", { $0.textContentType = .oneTimeCode }),
            ("number pad", { $0.keyboardType = .numberPad })
        ]
        for (name, change) in restricted {
            moveTo(host, change)
            XCTAssertEqual(host.askedHeight, Self.usualHeight, name)
            XCTAssertFalse(host.deck.isShowingReed, name)
            XCTAssertTrue(host.session.showsExactLamp, name)
            pull(host, by: 60)
            XCTAssertEqual(host.askedHeight, Self.usualHeight, "\(name): Reed is no way down from here")

            moveTo(host) { _ in }
            XCTAssertEqual(host.askedHeight, 108, "after \(name)")
            XCTAssertTrue(host.deck.isShowingReed, "after \(name)")
            XCTAssertFalse(host.session.showsExactLamp, "after \(name)")
        }
        // Someone who has never had Reed is told of no lamp.
        let plain = showKeyboard { $0.customization.fusion.blend = nil }
        moveTo(plain) { $0.isSecureTextEntry = true }
        XCTAssertFalse(plain.session.showsExactLamp)
    }

    private func reedTap(_ host: Host, _ word: String) throws {
        let layout = try XCTUnwrap(host.session.reed.layout)
        for letter in word {
            let frame = layout.letterFrames[Int(letter.asciiValue! - 97)]
            drag(host.deck, through: [CGPoint(x: frame.midX, y: frame.midY)])
        }
    }

    func testReedTypesWordsFlicksAndMarks() throws {
        let host = showKeyboard { $0.customization.fusion.blend = 0.5 }
        let strip = try XCTUnwrap(host.session.reed.layout).stripFrame
        let middle = CGPoint(x: strip.midX, y: strip.midY)

        try reedTap(host, "hello")
        XCTAssertEqual(field.text, "", "a word is not in the text until it is finished")
        XCTAssertEqual(host.session.reed.candidates.first, "hello")
        try save(picture: host, "state-reed-typing", when: true)
        flick(host.deck, from: middle, dx: 40)
        XCTAssertEqual(field.text, "hello")
        // The next word brings its own space.
        try reedTap(host, "there")
        flick(host.deck, from: middle, dx: 40)
        XCTAssertEqual(field.text, "hello there")
        // A comma goes against the word, off the strip of numbers and marks.
        flick(host.deck, from: middle, dy: 28)
        XCTAssertEqual(host.session.reed.state?.layer, .numbers)
        try save(picture: host, "state-reed-numbers", when: true)
        let comma = try XCTUnwrap(host.session.reed.layout?.symbolKeys.first { $0.output == "," })
        drag(host.deck, through: [CGPoint(x: comma.frame.midX, y: comma.frame.midY)])
        XCTAssertEqual(field.text, "hello there,")
        XCTAssertEqual(host.session.reed.state?.layer, .letters)
        // A flick to the right with no word under way is a space, and one to the left a word out.
        flick(host.deck, from: middle, dx: 40)
        XCTAssertEqual(field.text, "hello there, ")
        flick(host.deck, from: middle, dx: -34)
        XCTAssertEqual(field.text, "hello there")
        flick(host.deck, from: middle, dx: -34)
        XCTAssertEqual(field.text, "hello ")
        // Up is Shift.
        flick(host.deck, from: middle, dy: -28)
        try reedTap(host, "yes")
        flick(host.deck, from: middle, dx: 40)
        XCTAssertEqual(field.text, "hello Yes")

        // The bar: Delete takes back a tap, and a word on it goes in when it is tapped.
        try reedTap(host, "the")
        let layout = try XCTUnwrap(host.session.reed.layout)
        drag(host.deck, through: [CGPoint(x: layout.deleteFrame.midX, y: 20)])
        XCTAssertEqual(host.session.reed.state?.tapCount, 2)
        XCTAssertEqual(field.text, "hello Yes")
        let offered = try XCTUnwrap(host.session.reed.candidates.dropFirst().first)
        drag(host.deck, through: [CGPoint(x: layout.candidateFrames[1].midX, y: 20)])
        XCTAssertEqual(field.text, "hello Yes " + offered)
        XCTAssertFalse(host.session.reed.isComposing)
    }

    func testHoldingReedOpensTheLoupeAndTheLampMakesEveryTouchExact() throws {
        let host = showKeyboard { $0.customization.fusion.blend = 0.5 }
        let layout = try XCTUnwrap(host.session.reed.layout)
        let point = CGPoint(x: layout.letterFrames[3].midX, y: layout.letterFrames[3].midY)
        clock = YapKeyboardTypingSession.now()
        let finger = Finger()
        finger.point = point
        finger.time = clock
        host.deck.touchesBegan([finger], with: nil)
        XCTAssertNil(host.session.reed.loupe)
        wait("a finger that rests opens it with no other event") { host.session.reed.loupe != nil }
        XCTAssertEqual(host.session.reed.loupe?.selected, "d")
        try save(picture: host, "state-reed-loupe", when: true)
        finger.point.x += 24
        finger.time = clock + 0.6
        host.deck.touchesMoved([finger], with: nil)
        let next = try XCTUnwrap(host.session.reed.loupe?.selected)
        XCTAssertNotEqual(next, "d")
        finger.time = clock + 0.7
        host.deck.touchesEnded([finger], with: nil)
        XCTAssertNil(host.session.reed.loupe)
        XCTAssertEqual(host.session.reed.state?.tapCount, 1)
        XCTAssertEqual(host.session.reed.candidates.first?.lowercased().first, next, "the pinned letter is certain")

        XCTAssertFalse(host.session.showsExactLamp)
        drag(host.deck, through: [CGPoint(x: layout.lampFrame.midX, y: 20)])
        XCTAssertTrue(host.session.showsExactLamp)
        XCTAssertEqual(host.session.reed.state?.isExactMode, true)
    }

    func testResettingTheDictionaryForgetsWhereReedsTapsLand() throws {
        let reeds = YapReedTouchModelStore(containerURL: store.containerURL)
        try reeds.record(
            (0..<30).map { _ in YapReedTouch(letter: "e", offset: YapThumbDrift(dx: 0.2, dy: 0.1)) }, profile: .thumb
        )
        XCTAssertFalse(try reeds.load().isNeutral)
        let host = showKeyboard { $0.customization.fusion.blend = 0.5 }
        wait("it reads what it learned") { !host.session.reed.touchModel.isNeutral }
        // With the keyboard up.
        store.updateKeyboardPreferences { $0 = $0.resettingDictionary() }
        wait("the model in memory goes") { host.session.reed.touchModel.isNeutral }
        wait("and the one on disk") { (try? reeds.load().isNeutral) == true }

        // And while none was up to hear of it.
        try reeds.record([YapReedTouch(letter: "e", offset: YapThumbDrift(dx: 0.2, dy: 0.1))], profile: .thumb)
        host.controller.viewWillDisappear(false)
        store.updateKeyboardPreferences { $0 = $0.resettingDictionary() }
        let next = Host(store: store)
        withExtendedLifetime(next) { wait("the next keyboard sees to it") { (try? reeds.load().isNeutral) == true } }
    }

    func testReedWearsEveryThemeAndHardware() throws {
        for theme in YapKeyboardThemeID.allCases {
            for deck in YapHardwareDeckStyle.allCases {
                let host = showKeyboard {
                    $0.customization.fusion.blend = 0.5
                    $0.themeID = theme
                }
                host.deck.hardwareStyle = deck
                let reed = try XCTUnwrap(host.deck.reedView, theme.rawValue)
                XCTAssertEqual(reed.palette.theme.themeID, theme)
                XCTAssertEqual(reed.bounds.size, CGSize(width: Self.width, height: 108))
                try save(picture: host, "reed-\(theme.rawValue)-\(deck.rawValue)", when: deck == .teComposer || theme.isGlass)
            }
        }
    }

    // MARK: - Layouts, Rows and Keys That Act

    func testAnotherLayoutIsDrawnTypedAndCorrectedOn() throws {
        for alpha in YapKeyboardAlphaLayout.allCases where alpha != .qwerty {
            let host = showKeyboard {
                $0.customization.layout.alphaLayout = alpha
                $0.customization.layout.extraRows = [.programmer]
                $0.autoCorrection = false
            }
            let deck = host.deck
            let taller = YapKeyLayoutEngine.preferredHeight(
                availableWidth: Self.width, isCompactLandscape: false, options: YapKeyLayoutOptions(extraRows: [.programmer])
            )
            XCTAssertEqual(host.askedHeight, taller, alpha.title)
            XCTAssertGreaterThan(taller, Self.usualHeight)
            XCTAssertEqual(deck.snapshot.rows.count, 5, alpha.title)
            XCTAssertEqual(deck.snapshot.rows[1].map(\.rawValue), alpha.rows[0].map { "key:" + $0 }, alpha.title)
            for key in deck.snapshot.keys {
                XCTAssertGreaterThan(key.visualFrame.width, 10, "\(alpha.title) \(key.id)")
                XCTAssertTrue(deck.bounds.contains(key.visualFrame), "\(alpha.title) \(key.id)")
            }
            // Autocorrect goes by these letters, where they are.
            XCTAssertEqual(host.session.coordinator.letterKeys, YapLetterKeyMap(snapshot: deck.snapshot), alpha.title)
            XCTAssertNotEqual(host.session.coordinator.letterKeys, .qwerty, alpha.title)
            field.before = ""
            try tap(deck, typing: "arst{")
            XCTAssertEqual(field.text, "arst{", alpha.title)
            try save(picture: host, "layout-\(alpha.rawValue)", when: true)
        }
        // Back on QWERTY it goes by what it always has.
        let host = showKeyboard()
        XCTAssertEqual(host.session.coordinator.letterKeys, .qwerty)
    }

    func testASplitDeckAndOneBentToTheThumbAreTypedOn() throws {
        // A Pro Max: anything narrower keeps its deck whole.
        let split = showKeyboard {
            $0.customization.layout.splitsDeck = true
            $0.autoCorrection = false
        }
        XCTAssertNil(split.deck.snapshot.key(.mic))
        split.layOut(width: 440)
        XCTAssertNotNil(split.deck.snapshot.key(.mic), "the dictation pad between the halves")
        try tap(split.deck, typing: "qp")
        XCTAssertEqual(field.text, "qp")
        try save(picture: split, "state-split", when: true)

        // A right thumb, swept once across the deck.
        var sweep: [CGPoint] = []
        for degrees in stride(from: 200.0, through: 260.0, by: 5) {
            let angle: Double = degrees * Double.pi / 180
            sweep.append(CGPoint(x: 380 + 300 * cos(angle), y: 420 + 300 * sin(angle)))
        }
        let arc = try XCTUnwrap(YapThumbArcGeometry(samples: sweep, deckWidth: Self.width))
        field = TextField()
        let bent = showKeyboard {
            $0.customization.layout.thumbArc = arc
            $0.autoCorrection = false
        }
        XCTAssertGreaterThan(bent.askedHeight, Self.usualHeight, "room for the letters to bend")
        let q = try XCTUnwrap(bent.deck.snapshot.key(typing: "q")), p = try XCTUnwrap(bent.deck.snapshot.key(typing: "p"))
        XCTAssertGreaterThan(q.visualFrame.minY, p.visualFrame.minY + 4)
        for key in bent.deck.snapshot.keys { XCTAssertTrue(bent.deck.bounds.contains(key.visualFrame), "\(key.id)") }
        try tap(bent.deck, typing: "qp")
        XCTAssertEqual(field.text, "qp")
        try save(picture: bent, "state-arc", when: true)
    }

    func testChangingTheLayoutWhileUpMovesTheLettersAutocorrectGoesBy() {
        let host = showKeyboard()
        store.updateKeyboardPreferences { $0.customization.layout.alphaLayout = .colemakDH }
        wait("the setting arrives") { host.session.settings.customization.layout.alphaLayout == .colemakDH }
        host.layOut()
        XCTAssertEqual(host.session.coordinator.letterKeys, YapLetterKeyMap(snapshot: host.deck.snapshot))
        XCTAssertEqual(host.deck.snapshot.rows.map(\.count), [10, 10, 9, 3])
    }

    func testKeysThatActMoveTheCursorIndentAndUndo() throws {
        let host = showKeyboard {
            $0.customization.layout.extraRows = [.terminal]
            $0.customization.layout.rightOfSpace = .undo
            $0.autoCorrection = false
        }
        let deck = host.deck
        for action in [YapKeyAction.escape, .tab, .control, .arrowLeft, .arrowRight, .arrowUp, .arrowDown, .undo] {
            let spec = try key(deck, action)
            XCTAssertEqual(spec.role, .blank)
            XCTAssertTrue(deck.bounds.contains(spec.visualFrame), action.rawValue)
        }
        try save(picture: host, "state-terminal", when: true)
        // Each has a keycap, and VoiceOver finds it.
        XCTAssertEqual(deck.accessibilityElements?.count, deck.snapshot.keys.count)

        try tap(deck, typing: "ab")
        tap(deck, try key(deck, .arrowLeft))
        XCTAssertEqual([field.before, field.after], ["a", "b"])
        try tap(deck, typing: "x")
        XCTAssertEqual(field.text, "axb")
        tap(deck, try key(deck, .arrowRight))
        XCTAssertEqual(field.after, "")
        tap(deck, try key(deck, .tab))
        XCTAssertEqual(field.text, "axb\t")

        field.before = "one\nthree"
        field.after = "\nfour"
        host.controller.selectionDidChange(nil)
        tap(deck, try key(deck, .arrowUp))
        XCTAssertEqual(field.before, "one")
        tap(deck, try key(deck, .arrowDown))
        XCTAssertEqual(field.before, "one\nthr")

        // Undo takes back what was typed.
        moveTo(host) { _ in }
        try tap(deck, typing: "hi")
        XCTAssertEqual(field.text, "hi")
        XCTAssertTrue(host.session.studio.canUndo)
        tap(deck, try key(deck, .undo))
        XCTAssertEqual(field.text, "")
        host.session.studio.redo()
        XCTAssertEqual(field.text, "hi")

        // A terminal is sent the keys themselves.
        moveTo(host) {
            $0.keyboardType = .asciiCapable
            $0.autocorrectionType = .no
            $0.spellCheckingType = .no
        }
        tap(deck, try key(deck, .arrowUp))
        tap(deck, try key(deck, .escape))
        tap(deck, try key(deck, .control))
        XCTAssertEqual(host.session.studio.control.state, .once)
        try tap(deck, typing: "c")
        XCTAssertEqual(field.text, "\u{1B}[A\u{1B}\u{3}")
        XCTAssertEqual(host.session.studio.control.state, .off)
    }

    func testTheRadialKeyTypesWhatTheFingerSlidesTo() throws {
        let host = showKeyboard { $0.customization.layout.leftOfSpace = .radialPunctuation }
        let spec = try key(host.deck, .radialPunctuation)
        let point = CGPoint(x: spec.visualFrame.midX, y: spec.visualFrame.midY)
        host.deck.overlay?.showWheel(YapRadialWheel(keyFrame: spec.visualFrame, key: .default, selection: .sector(1)))
        try save(picture: host, "state-wheel", when: true)
        host.deck.overlay?.showWheel(nil)
        try tap(host.deck, typing: "yes")
        tap(host.deck, spec)
        XCTAssertEqual(field.text, "yes.")
        flick(host.deck, from: point, dy: -40)
        XCTAssertEqual(field.text, "yes.?")
        // As far as this it is not wanted.
        flick(host.deck, from: point, dy: -140)
        XCTAssertEqual(field.text, "yes.?")
    }

    /// The number row is saved apart from the Studio's layout, with the keyboard's ergonomics.
    func testTheNumberRowIsOnTheFirstFrame() throws {
        try store.updateKeyboardPowerPackPreferences { $0.ergonomics.showsNumberRow = true }
        let host = showKeyboard()
        XCTAssertGreaterThan(host.askedHeight, Self.usualHeight)
        XCTAssertEqual(host.deck.snapshot.rows.first?.count, 10)
        try tap(host.deck, typing: "a1")
        XCTAssertEqual(field.text, "a1")
        // Not over a keypad, and gone when it is switched off.
        moveTo(host) { $0.keyboardType = .numberPad }
        XCTAssertEqual(host.askedHeight, Self.usualHeight)
        moveTo(host) { _ in }
        try store.updateKeyboardPowerPackPreferences { $0.ergonomics.showsNumberRow = false }
        wait("the row goes") { host.askedHeight == Self.usualHeight }
    }

    // MARK: - Keycap Craft

    func testEveryKeycapOfTheStudioIsDrawnWhole() throws {
        var crafts: [(String, YapKeycapCraftConfig)] = []
        for profile in YapKeycapProfile.allCases {
            for legend in YapLegendStyle.allCases {
                crafts.append(("\(profile.rawValue)-\(legend.rawValue)", YapKeycapCraftConfig(profile: profile, legendStyle: legend)))
            }
        }
        for font in YapLegendFontPack.allCases { crafts.append((font.rawValue, YapKeycapCraftConfig(legendFont: font))) }
        crafts.append(("everything", YapKeycapCraftConfig(
            legendFont: .rounded, subLegends: .always, caseBehavior: .smallCaps, rowSculpt: .cherry,
            artisans: YapArtisanKeys(return: .knurledBrass, space: .resin, mic: .shutterButton),
            functionKeys: YapFunctionKeyCustomization([
                .returnKey: YapFunctionKeyStyle(color: .custom(hex: 0xE5342B)),
                .delete: YapFunctionKeyStyle(color: .custom(hex: 0x1F82F2))
            ]),
            reactiveInk: .lampAfterglow, underglow: YapUnderglow(isEnabled: true), seams: YapSeamTuning(keyGap: 3, cornerRadius: 12),
            spacebar: YapEngravedSpacebar(mode: .customText, text: "yap"), callout: .nixie, patinaEnabled: true
        )))
        for theme in [YapKeyboardThemeID.systemGlass, .phantomGlass, .bramsOrange] {
            for (name, craft) in crafts {
                let host = showKeyboard {
                    $0.themeID = theme
                    $0.customization.craft = craft
                }
                let deck = host.deck, label = "\(theme.rawValue) \(name)"
                XCTAssertEqual(deck.palette.craft, craft, label)
                XCTAssertEqual(deck.palette.theme.themeID, theme, "\(label): the theme is what it says without a colorway")
                if let profile = craft.profile { XCTAssertEqual(deck.palette.surfaceStyle, profile.surface, label) }
                let caps = (deck.layer.sublayers ?? []).first { ($0.sublayers?.count ?? 0) >= deck.snapshot.keys.count }
                for cap in try XCTUnwrap(caps?.sublayers, label) where !cap.isHidden {
                    XCTAssertGreaterThan(cap.frame.width, 5, label)
                    XCTAssertGreaterThan(cap.frame.height, 5, label)
                }
                field.before = ""
                try tap(deck, typing: "a ")
                XCTAssertEqual(field.text.lowercased(), "a ", label)
                try save(picture: host, "craft-\(theme.rawValue)-\(name)", when: name == "everything" || name.hasSuffix("sidePrint"))
            }
        }
    }

    func testWearIsCountedKeptAndForgotten() throws {
        let host = showKeyboard { $0.customization.craft.patinaEnabled = true }
        host.session.drawers.hasStorage = true
        try tap(host.deck, typing: "see")
        host.controller.viewWillDisappear(false)
        wait("it is saved as the keyboard goes") { self.store.loadKeycapWear().patina.counts["e"] == 2 }
        XCTAssertEqual(store.loadKeycapWear().patina.counts["s"], 1)
        // Nothing of a password's.
        host.controller.viewWillAppear(false)
        host.session.drawers.hasStorage = true
        moveTo(host) { $0.isSecureTextEntry = true }
        try tap(host.deck, typing: "zz")
        XCTAssertNil(host.session.studio.wear.patina.counts["z"])
        store.updateKeyboardPreferences { $0 = $0.resettingDictionary() }
        wait("a reset puts new keycaps on") { self.store.loadKeycapWear().patina.counts.isEmpty }
    }

    // MARK: - The Bar

    func testTheBarAsTheUserArrangedItFitsAndKeepsTheMicrophone() throws {
        var everything = YapCommandBarLayout()
        for module in YapCommandBarModule.allCases { everything.set(module, isOn: true) }
        everything.move(.mic, to: 8)
        var few = YapCommandBarLayout()
        few.set(.toneDial, isOn: true)
        few.set(.catchUp, isOn: false)
        for (name, bar) in [("everything", everything), ("few", few)] {
            for width in [320, 390, 402, 440] as [CGFloat] {
                let host = showKeyboard { $0.customization.commandBar = bar }
                host.layOut(width: width)
                pump(0.1)
                host.layOut(width: width)
                pump(0.05)
                let barSize = CGSize(width: width - 40, height: 44)
                let places = bar.placements(in: .init(canUndo: true, hasMathResult: true, hasClipboard: true), size: barSize)
                XCTAssertTrue(places.contains { $0.module == .mic }, "\(name) \(width)")
                for (left, right) in zip(places, places.dropFirst()) {
                    XCTAssertLessThanOrEqual(left.frame.maxX, right.frame.minX, "\(name) \(width)")
                }
                for place in places {
                    XCTAssertGreaterThan(place.frame.width, 30, "\(name) \(width) \(place.module)")
                    XCTAssertLessThanOrEqual(place.frame.maxX, barSize.width + 0.5, "\(name) \(width) \(place.module)")
                }
                let mic = host.session.barMicFrame
                XCTAssertFalse(mic.isNull, "\(name) \(width): the microphone is up")
                XCTAssertGreaterThan(mic.width, 30, "\(name) \(width)")
                XCTAssertTrue(CGRect(x: -6, y: 0, width: width + 12, height: 46).contains(mic), "\(name) \(width) \(mic)")
                try save(picture: host, "bar-\(name)-\(Int(width))", when: width == 402 || width == 320)
            }
        }
    }

    func testAnArrangedBarOffersPillsAnswersAndUndo() throws {
        var bar = YapCommandBarLayout()
        bar.set(.mathResult, isOn: true)
        bar.set(.tapeUndo, isOn: true)
        let host = showKeyboard { $0.customization.commandBar = bar }
        let studio = host.session.studio
        try tap(host.deck, typing: "a")
        XCTAssertNil(studio.mathResult)
        moveTo(host) { $0.before = "12*3=" }
        XCTAssertEqual(studio.mathResult, "36")
        studio.insertMathResult()
        XCTAssertEqual(field.text, "12*3=36")

        field.selected = "loud"
        host.controller.selectionDidChange(nil)
        XCTAssertEqual(studio.selection, "loud")
        XCTAssertFalse(studio.isShowingSelectionTools, "word suggestions show by default; edit pills stay collapsed")
        studio.isShowingSelectionTools = true
        try save(picture: host, "state-pills", when: true)
        studio.perform(.bold)
        XCTAssertFalse(studio.isShowingSelectionTools, "performing an edit collapses the pills again")
        XCTAssertEqual(field.text, "12*3=36**loud**")
        host.controller.selectionDidChange(nil)
        XCTAssertNil(studio.selection)
        // A bar nobody arranged asks the app for no selection.
        let plain = showKeyboard()
        field.selected = "loud"
        plain.controller.selectionDidChange(nil)
        XCTAssertNil(plain.session.studio.selection)
        XCTAssertEqual(plain.session.selectedText, "loud", "typing session tracks selected word for replacement suggestions")
    }

    // MARK: - Gestures

    func testMappedGesturesDoWhatTheyAreMappedTo() throws {
        let host = showKeyboard {
            $0.customization.gestures = .suggested
            $0.autoCorrection = false
        }
        let deck = host.deck
        func middle(_ id: YapKeyID) throws -> CGPoint {
            let frame = try XCTUnwrap(deck.snapshot.key(id)).visualFrame
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        field.before = "First one. Second one"
        host.controller.textDidChange(nil)
        flick(deck, from: try middle(.delete), dy: -40)
        XCTAssertEqual(field.text, "First one. ", "a flick up on Delete takes out the sentence and no letter besides")
        flick(deck, from: try middle(.delete), dy: 30)
        XCTAssertEqual(field.text, "First one. Second one", "and one down brings it back")

        moveTo(host) { $0.returnKeyType = .send }
        try tap(deck, typing: "a")
        flick(deck, from: try middle(.return), dy: -40)
        XCTAssertEqual(field.text, "a\u{2028}", "a new line where Return sends")

        // Without a map the same flicks are what they always were.
        let plain = showKeyboard()
        field = TextField()
        field.before = "One. Two"
        plain.controller.textDidChange(nil)
        drag(plain.deck, through: [try middle(.delete), CGPoint(x: try middle(.delete).x, y: try middle(.delete).y - 40)])
        XCTAssertEqual(field.text, "One. Tw")
    }

    func testTwoFingersTapToUndoAndTwoQuickLettersAreStillLetters() throws {
        let host = showKeyboard {
            $0.customization.gestures[.twoFingerTap] = .undo
            $0.autoCorrection = false
        }
        let deck = host.deck
        func fingers(_ keys: [String], apart: TimeInterval, held: TimeInterval) throws {
            clock = max(clock + 1, YapKeyboardTypingSession.now())
            let pair = try keys.enumerated().map { index, output -> Finger in
                let finger = Finger(), frame = try XCTUnwrap(deck.snapshot.key(typing: output)).visualFrame
                finger.point = CGPoint(x: frame.midX, y: frame.midY)
                finger.time = clock + apart * Double(index)
                deck.touchesBegan([finger], with: nil)
                return finger
            }
            for (index, finger) in pair.enumerated() {
                finger.time = clock + held + 0.01 * Double(index)
                deck.touchesEnded([finger], with: nil)
            }
        }
        try tap(deck, typing: "cat")
        // Landed as one, but held too long for a tap: two letters, in the order they came down.
        try fingers(["o", "k"], apart: 0.03, held: 0.4)
        XCTAssertEqual(field.text, "catok")
        // Ordinary quick typing.
        try fingers(["g", "h"], apart: 0.09, held: 0.15)
        XCTAssertEqual(field.text, "catokgh")
        try fingers(["d", "l"], apart: 0.02, held: 0.1)
        XCTAssertEqual(field.text, "", "Undo takes back what was typed")
    }

    // MARK: - Silent & Fast Typing

    /// Stands in for all three lanes.
    private final class Lane: YapSilentLane {
        var actions: Set<YapGestureAction> = [.expand, .gist, .burst, .pocket, .replyPad]
        /// What is written out, by what was typed.
        var expansions: [String: String] = [:]
        var asked: [YapGestureAction] = []
        var started: [YapGestureAction] = []
        var seen: [String] = []
        var undone: [YapSilentEdit] = []
        var forgets = 0
        var capturesKeys = false
        var ignoresTouches = false
        var strokes: [YapSilentKeystroke.Key] = []
        var touches: [YapSilentTouch.Phase] = []
        var keepsTouches = false

        func offers(_ action: YapGestureAction, gate: YapSilentGate) -> Bool { true }
        func answer(to action: YapGestureAction, in context: YapSilentContext) -> YapSilentAnswer {
            asked.append(action)
            seen.append(context.before)
            guard action == .expand else { return .start }
            let typed = context.openSentence
            return expansions[typed].map { .edit(YapSilentEdit(source: .expand, replacing: typed, with: $0)) } ?? .pass
        }
        func start(_ action: YapGestureAction, in context: YapSilentContext) { started.append(action) }
        func keyTyped(_ stroke: YapSilentKeystroke) -> Bool {
            strokes.append(stroke.key)
            return true
        }
        func reedTouched(_ touch: YapSilentTouch) -> Bool {
            touches.append(touch.phase)
            return keepsTouches
        }
        func editWasUndone(_ edit: YapSilentEdit) { undone.append(edit) }
        func forget() { forgets += 1 }
        /// How often it had been told to forget when it last read again.
        var forgetsAtReload: Int?
        func reload() { forgetsAtReload = forgets }
    }

    private func middle(_ deck: YapKeyDeckSurfaceView, _ id: YapKeyID) throws -> CGPoint {
        let frame = try XCTUnwrap(deck.snapshot.key(id)).visualFrame
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    /// Until a lane answers, a default keyboard is asked nothing and types as it always did.
    func testWithNoLaneTheKeysAreTheirOwn() throws {
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.silent = YapSilentTypingConfig().switched(on: true)
        }
        host.session.silent.lanes = []
        XCTAssertTrue(host.session.silent.gestureOwners(map: .default).isEmpty)
        try tap(host.deck, typing: "cn")
        flick(host.deck, from: try middle(host.deck, .space), dy: -40)
        XCTAssertEqual(field.text, "cn ")
        XCTAssertTrue(host.session.silent.offered.isEmpty)
        XCTAssertNil(host.session.coordinator.tokenGuard)
    }

    // MARK: Shorthand

    /// Yap's own lanes, with Full Access and Privacy Lock saved as off.
    private func showShorthand(_ change: (inout YapKeyboardPreferences) -> Void = { _ in }) -> Host {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let host = showKeyboard {
            $0.autoCorrection = false
            change(&$0)
        }
        host.session.drawers.hasStorage = true
        moveTo(host) { _ in }
        host.session.silent.reload()
        return host
    }

    func testShorthandIsWrittenOutAndOneDeleteBringsItBack() throws {
        let host = showShorthand(), deck = host.deck, silent = host.session.silent
        try tap(deck, typing: "i cnt mk it tm")
        flick(deck, from: try middle(deck, .space), dy: -40)
        XCTAssertEqual(field.text, "I can’t make it tomorrow")
        XCTAssertEqual(silent.receipt?.chips.map(\.word), ["can’t", "tomorrow"])
        XCTAssertEqual(host.session.coordinator.faultLines.candidates.map(\.reason), [.shorthand, .shorthand])
        host.layOut()
        tap(deck, try XCTUnwrap(deck.snapshot.key(.delete)))
        XCTAssertEqual(field.text, "i cnt mk it tm")
        XCTAssertNil(silent.receipt)

        moveTo(host) { _ in }
        try tap(deck, typing: "hello")
        flick(deck, from: try middle(deck, .space), dy: -40)
        XCTAssertEqual(field.text, "hello ", "nothing short in it")
        try tap(deck, typing: "cn ")
        XCTAssertEqual(field.text, "hello cn ", "a tap is a space, and nothing is put right")
    }

    func testASafetyChipPutsInAnotherWordAndDeleteStillBringsBackWhatWasTyped() throws {
        let host = showShorthand(), deck = host.deck, silent = host.session.silent
        try tap(deck, typing: "i cnt mk it tm")
        silent.perform(.expand)
        var seen: [String] = []
        for _ in 0..<4 {
            silent.chooseNext(for: try XCTUnwrap(silent.receipt?.chips.last))
            seen.append(field.text)
        }
        XCTAssertEqual(Set(seen).count, 4)
        XCTAssertTrue(seen.allSatisfy { $0.hasPrefix("I can’t make it ") })
        XCTAssertEqual(seen.last, "I can’t make it tm", "as it was typed")
        tap(deck, try XCTUnwrap(deck.snapshot.key(.delete)))
        XCTAssertEqual(field.text, "i cnt mk it tm")

        // The text is another by now: a chip that is still there takes nothing out of it.
        silent.perform(.expand)
        let chip = try XCTUnwrap(silent.receipt?.chips.last)
        field.before += "x"
        host.controller.textDidChange(nil)
        let text = field.text
        silent.chooseNext(for: chip)
        XCTAssertEqual(field.text, text)
    }

    func testStubsAreLearnedOnlyWhereTheyMayBe() throws {
        let host = showShorthand(), deck = host.deck, silent = host.session.silent
        let lane = try XCTUnwrap(silent.lanes.compactMap { $0 as? YapShorthandLane }.first)
        let file = storeFolder.appendingPathComponent("Shorthand/stubs.json")
        func writeOut(_ goesOn: Bool = true) throws {
            moveTo(host) { _ in }
            try tap(deck, typing: "prsnt it")
            silent.perform(.expand)
            XCTAssertEqual(field.text, "Present it")
            if goesOn { try tap(deck, typing: " ") } else { tap(deck, try XCTUnwrap(deck.snapshot.key(.delete))) }
            pump(0.3)
        }
        try writeOut()
        try writeOut()
        wait("learned") { lane.book?.text(for: "prsnt") == "present" }
        try writeOut(false)
        wait("taken back") { lane.book?.text(for: "prsnt") == nil }

        // The lock went on in Yap, and the keyboard has not heard.
        let kept = try Data(contentsOf: file)
        let yap = YapSharedStore(
            customContainerURL: storeFolder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)),
            enableDarwinNotifications: false
        )
        XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: true)))
        moveTo(host) { _ in }
        try tap(deck, typing: "prsnt it")
        silent.perform(.expand)
        XCTAssertEqual(field.text, "prsnt it", "nothing is written out either")
        try tap(deck, typing: " ")
        pump(0.3)
        XCTAssertNil(lane.book)
        XCTAssertEqual(try Data(contentsOf: file), kept)

        XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        moveTo(host) { $0.isSecureTextEntry = true }
        try tap(deck, typing: "prsnt it")
        flick(deck, from: try middle(deck, .space), dy: -40)
        try tap(deck, typing: "a")
        pump(0.3)
        XCTAssertEqual(field.text, "prsnt it a")
        XCTAssertNil(silent.receipt)
        XCTAssertEqual(try Data(contentsOf: file), kept)
    }

    /// The lock is only saved: the keyboard itself has not heard of it.
    func testUnderPrivacyLockShorthandAndGistArePutAwayAtOnce() throws {
        let yap = YapSharedStore(
            customContainerURL: storeFolder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)),
            enableDarwinNotifications: false
        )
        let shorthand: (inout YapKeyboardPreferences) -> Void = {
            $0.customization.silent.gist = true
            $0.customization.silent.initials = true
        }
        for short in ["i cnt mk it tm", "q z b", "late; cnt cm"] {
            let host = showShorthand(shorthand), deck = host.deck, silent = host.session.silent
            let lane = try XCTUnwrap(silent.lanes.compactMap { $0 as? YapShorthandLane }.first)
            let action: YapGestureAction = short.contains(";") ? .gist : .expand
            wait("the stubs") { lane.book != nil }
            XCTAssertNotNil(host.session.coordinator.tokenGuard)
            moveTo(host) { $0.before = short }
            silent.perform(action)
            XCTAssertNotEqual(field.text, short)
            XCTAssertNotNil(silent.receipt)
            let written = field.text

            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: true)))
            silent.gateMayHaveChanged()
            XCTAssertNil(silent.receipt, short)
            XCTAssertNil(lane.book)
            XCTAssertNil(host.session.coordinator.tokenGuard)
            XCTAssertEqual(field.text, written, "what is in the app is the app's")

            moveTo(host) { $0.before = short }
            silent.perform(action)
            XCTAssertEqual(field.text, short)
            flick(deck, from: try middle(deck, .space), dy: -40)
            XCTAssertEqual(field.text, short + " ", "Space is a space")
            XCTAssertNil(silent.receipt)
            XCTAssertNil(host.session.coordinator.tokenGuard)

            // Off, it is all back.
            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
            moveTo(host) { $0.before = short }
            silent.reload()
            silent.perform(action)
            XCTAssertNotEqual(field.text, short)
            XCTAssertNotNil(host.session.coordinator.tokenGuard)
        }
    }

    func testASafetyChipOfBeforeTheLockChangesNothing() throws {
        let host = showShorthand(), silent = host.session.silent
        try tap(host.deck, typing: "i cnt mk it tm")
        silent.perform(.expand)
        let chip = try XCTUnwrap(silent.receipt?.chips.last), text = field.text
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        silent.chooseNext(for: chip)
        XCTAssertEqual(field.text, text)
        XCTAssertNil(silent.receipt)
    }

    func testTheGistChipGoesWithTheLock() throws {
        let host = showShorthand {
            $0.customization.silent.gist = true
            $0.customization.gestures[.returnSlideUp] = .insertNewline
            $0.customization.gestures[.returnHold] = .paste
        }
        let silent = host.session.silent
        moveTo(host) { $0.before = "late; back by " }
        try tap(host.deck, typing: "ten")
        XCTAssertEqual(silent.chips.map(\.title), ["Gist"])
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        silent.gateMayHaveChanged()
        XCTAssertTrue(silent.chips.isEmpty)
        try tap(host.deck, typing: "s")
        XCTAssertTrue(silent.chips.isEmpty)
        XCTAssertEqual(field.text, "late; back by tens")
    }

    func testWithNothingSavedShorthandAnswersNothing() throws {
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.silent.gist = true
        }
        host.session.drawers.hasStorage = true
        moveTo(host) { $0.before = "cn u; cm" }
        for action in [YapGestureAction.expand, .gist] {
            host.session.silent.perform(action)
            XCTAssertEqual(field.text, "cn u; cm")
        }
        XCTAssertNil(host.session.coordinator.tokenGuard)
    }

    func testAGistGoesInAndIsNotSent() throws {
        let host = showShorthand { $0.customization.silent.gist = true }, deck = host.deck
        moveTo(host) {
            $0.returnKeyType = .send
            $0.before = "running late; cn u ordr"
        }
        flick(deck, from: try middle(deck, .return), dy: -40)
        XCTAssertEqual(field.text, "I’m running late. Can you order?")
        host.layOut()
        tap(deck, try XCTUnwrap(deck.snapshot.key(.delete)))
        XCTAssertEqual(field.text, "running late; cn u ordr")
        XCTAssertFalse(host.session.silent.lanes.contains { $0.watchesText }, "it has a gesture")
    }

    func testAGistIsAChipWhereBothOfReturnsGesturesAreTaken() throws {
        let host = showShorthand {
            $0.customization.silent.gist = true
            $0.customization.gestures[.returnSlideUp] = .insertNewline
            $0.customization.gestures[.returnHold] = .paste
        }
        let silent = host.session.silent
        try tap(host.deck, typing: "late")
        XCTAssertTrue(silent.chips.isEmpty, "one fragment")
        moveTo(host) { $0.before = "late; back by " }
        try tap(host.deck, typing: "ten")
        XCTAssertEqual(silent.chips.map(\.title), ["Gist"])
        silent.tap(try XCTUnwrap(silent.chips.first))
        XCTAssertEqual(field.text, "Late. Back by ten.")
        moveTo(host) { _ in }
        XCTAssertTrue(silent.chips.isEmpty)
    }

    /// The keyboard drawn in Yap, as `KeyboardSandboxModel` makes it: it writes out what the real one
    /// does, goes by the same lock, and learns nothing of what is tried there.
    func testTheSandboxWritesOutAndLearnsNothing() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        func session(_ sandbox: YapSharedStore?) -> (YapInMemoryTextBridge, YapKeyboardTypingSession) {
            var preferences = YapKeyboardPreferences.default
            preferences.defaultDeckMode = .abc
            preferences.autoCorrection = false
            let bridge = YapInMemoryTextBridge(text: "")
            let session = YapKeyboardTypingSession(
                bridge: bridge, settings: YapKeyboardRuntimeSettings(preferences: preferences),
                drawers: YapKeyboardDrawerModel(store: store), sandboxStore: sandbox
            )
            session.begin(field: YapKeyboardFieldContext(traits: YapTextFieldTraits(autocapitalizationKind: YapAutocapitalizationKind.none), hasTraits: true))
            return (bridge, session)
        }
        func type(_ text: String, _ session: YapKeyboardTypingSession) {
            for letter in text {
                let now = YapKeyboardTypingSession.now()
                if letter == " " { session.space(now: now) } else { session.character(String(letter), isShiftChord: false, now: now) }
            }
        }
        for _ in 0..<3 {
            let (bridge, sandbox) = session(store)
            type("prsnt it", sandbox)
            sandbox.silent.perform(.expand)
            XCTAssertEqual(bridge.textBeforeCursor, "Present it")
            type(" ", sandbox)
            pump(0.2)
            sandbox.silent.forget()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeFolder.appendingPathComponent("Shorthand/stubs.json").path))

        let (bridge, sandbox) = session(store)
        type("prsnt it", sandbox)
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        sandbox.silent.perform(.expand)
        XCTAssertEqual(bridge.textBeforeCursor, "prsnt it")
    }

    // MARK: Blind Burst

    /// Yap's own lanes, with Burst and the Reply Pad on, Full Access and Privacy Lock saved as off.
    private func showBurst(reed: Bool = false) -> Host {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.silent.burst = true
            $0.customization.silent.replyPad = true
            if reed { $0.customization.fusion.blend = 0.5 }
        }
        host.session.drawers.hasStorage = true
        moveTo(host) { _ in }
        host.session.silent.reload()
        wait("the keyboard has heard that the lock is off") { !host.session.silent.gate.isPrivacyLocked }
        return host
    }

    private func letters(_ host: Host, _ text: String) throws -> [CGPoint] {
        try text.map { letter in
            let frame = host.deck.isShowingReed
                ? try XCTUnwrap(host.session.reed.layout).letterFrames[Int(letter.asciiValue! - 97)]
                : try XCTUnwrap(host.deck.snapshot.key(typing: String(letter))).visualFrame
            return CGPoint(x: frame.midX, y: frame.midY)
        }
    }

    private func press(_ host: Host, at points: [CGPoint]) -> [Finger] {
        clock = YapKeyboardTypingSession.now()
        return points.enumerated().map { index, point in
            let finger = Finger()
            finger.point = point
            finger.time = clock + 0.02 * Double(index)
            host.deck.touchesBegan([finger], with: nil)
            return finger
        }
    }

    private func lift(_ host: Host, _ fingers: [Finger]) {
        for finger in fingers {
            finger.time = YapKeyboardTypingSession.now()
            host.deck.touchesEnded([finger], with: nil)
        }
    }

    /// The gesture that begins Burst, and ends it.
    private func holdTwo(_ host: Host) throws {
        let fingers = press(host, at: try letters(host, "dl"))
        pump(0.6)
        lift(host, fingers)
    }

    /// A drawer or a panel takes the deck away from under the fingers, which then lift over nothing.
    /// None of them is still down for the next ones, neither to Burst nor to Reed or the deck.
    func testNoFingerIsLeftBehindWhenADrawerOrAPanelOpens() throws {
        for reed in [true, false] {
            let host = showBurst(reed: reed), deck = host.deck, session = host.session, silent = session.silent
            XCTAssertEqual(deck.isShowingReed, reed)
            let ways: [(String, () -> Void, () -> Void)] = [
                ("a drawer", { session.drawers.show(.emoji) }, { session.drawers.close() }),
                ("a panel", { silent.show(.replyPad) }, { silent.show(nil) })
            ]
            for (way, open, close) in ways {
                for (down, isBursting) in [("h", false), ("hk", false), ("h", true), ("hk", true)] {
                    let name = "\(reed ? "Reed" : "the deck"), \(way), \(down), \(isBursting)"
                    moveTo(host) { _ in }
                    wait(name) { !silent.gate.isPrivacyLocked && deck.isShowingReed == reed }
                    if isBursting {
                        try holdTwo(host)
                        XCTAssertEqual(silent.mode, .burst, name)
                    }
                    let fingers = press(host, at: try letters(host, down))
                    open()
                    XCTAssertTrue(deck.isHidden, name)
                    XCTAssertTrue(session.drawers.open != nil || silent.panel != nil, "\(name): it stays open")
                    pump(0.6)
                    XCTAssertNil(session.reed.loupe, name)
                    XCTAssertEqual(silent.mode, isBursting ? .burst : nil, "\(name): what was begun goes on, and nothing begins")
                    lift(host, fingers)
                    close()
                    host.layOut()
                    XCTAssertFalse(deck.isHidden, name)
                    XCTAssertEqual(field.text, "", name)
                    XCTAssertFalse(session.reed.isComposing, name)

                    // The next two are the gesture, at the first try, and type nothing.
                    if !isBursting {
                        try holdTwo(host)
                        XCTAssertEqual(silent.mode, .burst, name)
                    }
                    try holdTwo(host)
                    XCTAssertNil(silent.mode, name)
                    XCTAssertEqual(field.text, "", name)
                    XCTAssertFalse(session.reed.isComposing, name)

                    // And what is typed is what is typed.
                    if reed {
                        try reedTap(host, "hello")
                        XCTAssertEqual(session.reed.state?.tapCount, 5, name)
                        let strip = try XCTUnwrap(session.reed.layout).stripFrame
                        flick(deck, from: CGPoint(x: strip.midX, y: strip.midY), dx: 40)
                    } else {
                        try tap(deck, typing: "hello")
                    }
                    XCTAssertEqual(field.text, "hello", name)
                }
            }
        }
    }

    /// A password's field takes over while two fingers are down, in the same document. The deck asks
    /// nobody about fingers there, and so nobody hears that these lift.
    func testNoFingerIsLeftBehindInAFieldThatTurnsPrivate() throws {
        let host = showBurst(), silent = host.session.silent
        for down in ["d", "dl"] {
            let fingers = press(host, at: try letters(host, down))
            field.isSecureTextEntry = true
            host.controller.textDidChange(nil)
            pump(0.6)
            lift(host, fingers)
            XCTAssertNil(silent.mode)
            field.isSecureTextEntry = false
            field.before = ""
            host.controller.textDidChange(nil)
            wait("it is a field like any other") { !silent.gate.isSensitiveField && !silent.gate.isPrivacyLocked }
            try holdTwo(host)
            XCTAssertEqual(silent.mode, .burst, down)
            try holdTwo(host)
            XCTAssertNil(silent.mode, down)
            XCTAssertEqual(field.text, "", down)
        }
    }

    /// With Shorthand's decoder, which reads nothing while its gate has the lock on: the keys' own
    /// gate always has.
    func testABurstSentenceIsPutRightWithShorthandsDecoder() throws {
        let host = showBurst(), deck = host.deck, silent = host.session.silent
        XCTAssertTrue(silent.eyesFree?.decoder is YapShorthandDecoder)
        try holdTwo(host)
        XCTAssertEqual(silent.mode, .burst)
        try tap(deck, typing: "thr station")
        XCTAssertEqual(field.text, "thr station")
        try holdTwo(host)
        XCTAssertNil(silent.mode)
        XCTAssertEqual(field.text, "The station")
        XCTAssertEqual(silent.receipt?.source, .burst)
        host.layOut()
        tap(deck, try XCTUnwrap(deck.snapshot.key(.delete)))
        XCTAssertEqual(field.text, "thr station")
    }

    /// The lock is on where it is saved, or nobody can tell, and the keyboard has not heard: Burst
    /// changes nothing, whoever asks for it, and the two fingers that end it type nothing.
    func testBurstChangesNothingUnlessTheLockIsSavedAsOff() throws {
        let yap = YapSharedStore(
            customContainerURL: storeFolder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)),
            enableDarwinNotifications: false
        )
        let file = storeFolder.appendingPathComponent("yap.shared.settings.v1.json")
        let changes: [(String, () throws -> Void)] = [
            ("on", { XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: true))) }),
            ("damaged", { try Data("{".utf8).write(to: file) }),
            ("gone", { try FileManager.default.removeItem(at: file) })
        ]
        let host = showBurst(), deck = host.deck, silent = host.session.silent
        let edit = YapSilentEdit(source: .burst, replacing: "thr station", with: "the station")
        for (name, change) in changes {
            func unlock() {
                XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true), name)
                moveTo(host) { _ in }
                silent.reload()
                wait(name) { !silent.gate.isPrivacyLocked }
            }
            // By the gesture that ends it.
            unlock()
            try holdTwo(host)
            XCTAssertEqual(silent.mode, .burst, "\(name): it starts with the lock off")
            try tap(deck, typing: "thr station")
            try change()
            XCTAssertFalse(host.session.isPrivacyLocked, "\(name): the keyboard has not heard")
            try holdTwo(host)
            XCTAssertNil(silent.mode, name)
            XCTAssertEqual(field.text, "thr station", "\(name): as it was typed, and not a letter more")
            XCTAssertNil(silent.receipt, name)
            try holdTwo(host)
            XCTAssertNil(silent.mode, "\(name): and it does not begin")

            // An edit that is there already, as the lock goes on.
            unlock()
            field.before = "thr station"
            host.controller.textDidChange(nil)
            try change()
            XCTAssertFalse(silent.apply(edit), name)
            XCTAssertEqual(field.text, "thr station", name)
            XCTAssertTrue(silent.gate.allows(YapSilentFeature.burst), "\(name): its gesture is still its own")
            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true), name)
            XCTAssertTrue(silent.apply(edit), name)
            XCTAssertEqual(field.text, "the station", name)
        }
    }

    // MARK: The Reply Pad

    private final class Clipboard: YapIncomingClipboard {
        var changeCount = 7
        func detect(_ answer: @escaping @MainActor (Set<YapClipboardPattern>) -> Void) { MainActor.assumeIsolated { answer([]) } }
        func read(_ answer: @escaping @MainActor (String?) -> Void) { MainActor.assumeIsolated { answer("Dinner on Friday?") } }
    }

    private final class Model: YapOnDeviceTextModel, @unchecked Sendable {
        var asked: [YapOnDevicePrompt] = []
        var isAvailable: Bool { true }
        func respond(to prompt: YapOnDevicePrompt) async throws -> String {
            asked.append(prompt)
            return "Yes, Friday it is!"
        }
    }

    func testTheReplyPadIsWrittenByTheComposerWhereThereIsAModel() throws {
        let host = showBurst(), silent = host.session.silent, model = Model(), store = store!
        let lane = try XCTUnwrap(silent.eyesFree)
        lane.clipboard = Clipboard()
        let own = YapStanceReplies.reply(to: "Dinner on Friday?", at: .center)

        // The keyboard has no model: the pad's own words, and they stay.
        silent.perform(.replyPad)
        XCTAssertEqual(silent.panel, .replyPad)
        XCTAssertEqual(lane.reply.text, own)
        pump(0.6)
        XCTAssertEqual(lane.reply.text, own)
        silent.show(nil)
        XCTAssertEqual(lane.reply.source, "")

        // As Yap hands it one.
        silent.composer = { request, heard in
            await YapSilentComposer(model: model, prompts: YapStancePromptBuilder(heard: heard), store: store).compose(request)
        }
        silent.perform(.replyPad)
        XCTAssertEqual(lane.reply.text, own, "there at once")
        lane.reply.move(answer: 1)
        wait("the model's") { lane.reply.text == "Yes, Friday it is!" }
        XCTAssertEqual(model.asked.count, 1, "not for a place the finger only passed")
        XCTAssertTrue(model.asked[0].instructions.contains("The answer is yes."))
        lane.reply.move(answer: -1)
        XCTAssertEqual(lane.reply.text, own, "another place has other words")
        lane.reply.move(answer: 1)
        lane.insertReply()
        XCTAssertEqual(field.text, "Yes, Friday it is!")
        XCTAssertNil(silent.panel)
        XCTAssertNil(lane.reply.text)

        // The lock is only saved. Nothing is asked, nothing goes in, and the message goes.
        let asked = model.asked.count, yap = YapSharedStore(
            customContainerURL: storeFolder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)),
            enableDarwinNotifications: false
        )
        for hasModel in [true, false] {
            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
            moveTo(host) { _ in }
            silent.reload()
            if !hasModel { silent.composer = nil }
            silent.perform(.replyPad)
            XCTAssertEqual(silent.panel, .replyPad)
            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: true)))
            wait("the pad closes by itself") { silent.panel == nil }
            XCTAssertEqual(lane.reply.source, "")
            XCTAssertEqual(lane.reply.message, "")
            lane.insertReply()
            XCTAssertEqual(field.text, "")
        }
        XCTAssertEqual(model.asked.count, asked)
    }

    /// Answers when the test says so, as iOS does while it asks the user.
    private final class SlowClipboard: YapIncomingClipboard {
        var changeCount = 7
        var answer: (@MainActor (String?) -> Void)?
        func detect(_ answer: @escaping @MainActor (Set<YapClipboardPattern>) -> Void) { MainActor.assumeIsolated { answer([]) } }
        func read(_ answer: @escaping @MainActor (String?) -> Void) { self.answer = answer }
    }

    /// The lock is saved while iOS asks whether the clipboard may be read, and the keyboard has not
    /// heard: the pad goes, and does not stay as it was, reading.
    func testTheReplyPadGoesWhenTheClipboardAnswersUnderASavedLock() throws {
        let host = showBurst(), silent = host.session.silent, clipboard = SlowClipboard(), yap = try quietStore()
        let lane = try XCTUnwrap(silent.eyesFree)
        lane.clipboard = clipboard
        for text in ["Dinner on Friday?", nil] {
            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
            silent.perform(.replyPad)
            XCTAssertEqual(silent.panel, .replyPad)
            XCTAssertTrue(host.deck.isHidden)
            let round = lane.reply.round
            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: true)))
            XCTAssertFalse(host.session.isPrivacyLocked, "the keyboard has not heard")
            XCTAssertEqual(silent.panel, .replyPad)
            try XCTUnwrap(clipboard.answer)(text)
            XCTAssertNil(silent.panel)
            XCTAssertFalse(host.deck.isHidden, "the letters are back")
            XCTAssertGreaterThan(lane.reply.round, round)
            XCTAssertEqual(lane.reply.source, "")
            XCTAssertNil(lane.reply.text)
            XCTAssertNil(lane.reply.copy)
        }
        // With the lock off again it is as it was.
        XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        silent.perform(.replyPad)
        try XCTUnwrap(clipboard.answer)("Dinner on Friday?")
        XCTAssertEqual(silent.panel, .replyPad)
        XCTAssertEqual(lane.reply.source, "Dinner on Friday?")
    }

    // MARK: One Lane and Another

    /// Yap's, which tells nobody of what it saves.
    private func quietStore() throws -> YapSharedStore {
        YapSharedStore(
            customContainerURL: storeFolder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)),
            enableDarwinNotifications: false
        )
    }

    /// What the keyboard asks Yap to listen for now.
    private var lease: YapSensorLease? { YapSensorLease(YapSensorChannel(.lease).value, now: YapKeyboardTypingSession.now()) }

    /// Yap's own lanes, with Burst and both sensors on, and Yap asked to listen for a Murmur.
    private func showSensors(_ change: (TextField) -> Void = { _ in }) throws -> (host: Host, field: UInt32) {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.silent.burst = true
            $0.customization.silent.gist = true
            $0.customization.silent.murmur = true
            $0.customization.silent.backbeat = true
        }
        host.session.drawers.hasStorage = true
        YapSensorChannel(.lease).post(0)
        moveTo(host, change)
        host.session.silent.reload()
        wait("Yap is asked for a Murmur") { !host.session.silent.gate.isPrivacyLocked && self.lease?.wants.contains(.murmur) == true }
        return (host, try XCTUnwrap(lease).field)
    }

    /// Yap says how a Murmur stands, and what it says has come.
    private func say(_ phase: YapMurmurSignal.Phase, for field: UInt32) {
        let until = YapKeyboardTypingSession.now() + YapMurmurSignal.duration
        YapSensorChannel(.murmur).post(YapMurmurSignal(field: field, phase: phase, until: until).rawValue)
        pump(0.2)
    }

    private var whisper: URL { storeFolder.appendingPathComponent("yap.shared.murmurWords.v1.json") }

    private func leave(_ words: String, for field: UInt32) {
        XCTAssertTrue(YapMurmurHandoff(directory: storeFolder).leave(words, for: field) { true })
    }

    /// The lock is saved after the words were left, and nobody told the keyboard: they do not get to
    /// the strip, and what was whispered before goes from it.
    func testAWhisperThatArrivesAfterASavedLockIsNotStaged() throws {
        let (host, field) = try showSensors(), silent = host.session.silent, studio = host.session.studio, yap = try quietStore()
        leave("see you at eight", for: field)
        say(.ready, for: field)
        XCTAssertEqual(studio.proof.text, "see you at eight", "with the lock off it waits there")

        leave("bring the keys", for: field)
        XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertFalse(host.session.isPrivacyLocked, "the keyboard has not heard")
        say(.ready, for: field)
        XCTAssertEqual(studio.proof, YapProofStrip())
        XCTAssertFalse(FileManager.default.fileExists(atPath: whisper.path))
        XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        silent.gateMayHaveChanged()
        studio.restoreProof()
        studio.insertProof()
        XCTAssertEqual(self.field.text, "", "nor does any of it come back with the lock off")
    }

    /// The copy of the settings in the defaults, where the lock goes on as soon as `isDue` says so.
    private final class LockingDefaults: UserDefaults {
        var isDue: () -> Bool = { false }
        var locked: Data?
        override func object(forKey key: String) -> Any? {
            key == "yap.shared.settings.v1" && isDue() ? locked : super.object(forKey: key)
        }
    }

    /// The lock is off as the keyboard looks, and on once it has the words: they are read in between.
    func testALockThatGoesOnWhileAWhisperIsReadKeepsItOffTheStrip() throws {
        let defaults = try XCTUnwrap(LockingDefaults(suiteName: defaultsSuite))
        defaults.locked = try JSONEncoder().encode(YapSettings(privacyLockEnabled: true))
        store = YapSharedStore(customContainerURL: storeFolder, customDefaults: defaults)
        let (host, field) = try showSensors(), studio = host.session.studio
        leave("see you at eight", for: field)
        say(.ready, for: field)
        XCTAssertEqual(studio.proof.text, "see you at eight")

        leave("bring the keys", for: field)
        let path = whisper.path
        var looksBefore = 0, looksAfter = 0
        defaults.isDue = {
            let isTaken = !FileManager.default.fileExists(atPath: path)
            if isTaken { looksAfter += 1 } else { looksBefore += 1 }
            return isTaken
        }
        say(.ready, for: field)
        XCTAssertGreaterThan(looksBefore, 0, "it was off, and the words were read")
        XCTAssertGreaterThan(looksAfter, 0)
        XCTAssertFalse(host.session.isPrivacyLocked, "the keyboard has not heard")
        XCTAssertEqual(studio.proof, YapProofStrip(), "neither these words nor the ones before")
        defaults.isDue = { false }
        host.session.silent.gateMayHaveChanged()
        studio.restoreProof()
        studio.insertProof()
        XCTAssertEqual(self.field.text, "")
    }

    /// Whatever wrote it, and whether it goes in or waits: a lock that is only saved, or that nobody can
    /// tell of, comes before it. That is asked as it goes in, so one that went on while a whisper was
    /// read counts.
    func testNoLanesEditGoesInUnderASavedLock() throws {
        let (host, _) = try showSensors(), silent = host.session.silent, studio = host.session.studio, yap = try quietStore()
        let file = storeFolder.appendingPathComponent("yap.shared.settings.v1.json")
        let locks: [(String, () throws -> Void)] = [
            ("on", { XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: true))) }),
            ("damaged", { try Data("{".utf8).write(to: file) })
        ]
        func whisper() -> YapSilentEdit { YapSilentEdit(source: .murmur, with: "see you at eight", commit: .staged) }
        for (lock, turnOn) in locks {
            for source in [YapSilentFeature.murmur, .expand, .gist, .burst] {
                let name = "\(lock), \(source)"
                XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true), name)
                moveTo(host) { $0.before = "cn u" }
                silent.gateMayHaveChanged()
                XCTAssertTrue(silent.apply(whisper()), name)
                XCTAssertFalse(studio.proof.text.isEmpty, name)
                let edit = source == .murmur ? whisper() : YapSilentEdit(source: source, replacing: "cn u", with: "can you")

                try turnOn()
                XCTAssertFalse(host.session.isPrivacyLocked, "\(name): the keyboard has not heard")
                XCTAssertFalse(silent.apply(edit), name)
                XCTAssertEqual(field.text, "cn u", name)
                XCTAssertNil(silent.receipt, name)
                XCTAssertEqual(studio.proof, YapProofStrip(), "\(name): nor does the whisper of before stay")
                studio.insertProof()
                XCTAssertEqual(field.text, "cn u", name)
                XCTAssertTrue(silent.gate.allows(YapSilentFeature.burst), "\(name): the gesture that ends Burst still gets there")
            }
        }
        // With it off they go in.
        XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        moveTo(host) { $0.before = "cn u" }
        XCTAssertTrue(silent.apply(YapSilentEdit(source: .expand, replacing: "cn u", with: "can you")))
        XCTAssertEqual(field.text, "can you")
    }

    /// A tap on the back is a Space like the one on the deck: Burst has it in its sentence, and Send
    /// finds that sentence before the cursor.
    func testATapOnTheBackIsInBurstsSentence() throws {
        for ending in ["", "station"] {
            let (host, _) = try showSensors { $0.returnKeyType = .send }, silent = host.session.silent, deck = host.deck
            try holdTwo(host)
            XCTAssertEqual(silent.mode, .burst)
            try tap(deck, typing: "thr")
            wait("Yap is asked for taps on the back") { self.lease?.wants.contains(.backbeat) == true }
            pump(0.1)
            YapSensorChannel(.backbeat).post(YapKeyboardTypingSession.now().bitPattern)
            wait("the space") { self.field.text == "thr " }
            try tap(deck, typing: ending)
            XCTAssertEqual(field.text, "thr " + ending)
            tap(deck, try XCTUnwrap(deck.snapshot.key(.return)))
            XCTAssertEqual(field.text, "The " + ending, "put right, and not sent yet")
            XCTAssertEqual(silent.receipt?.source, .burst)
            silent.forget()
            host.controller.viewWillDisappear(false)
        }
    }

    /// Burst keeps the keys and what says so, or neither. A Murmur waits until it is over.
    func testAMurmurNeverHidesABurstThatGoesOn() throws {
        let (host, field) = try showSensors(), silent = host.session.silent, studio = host.session.studio
        try holdTwo(host)
        XCTAssertEqual(silent.mode, .burst)
        XCTAssertNotEqual(lease?.wants.contains(.murmur), true, "Burst withdraws Murmur lease immediately before any signal")
        try tap(host.deck, typing: "thr station")
        // Long enough after the last key for the iPhone to be at the ear, and before the lease is renewed.
        pump(0.7)
        leave("see you at eight", for: field)
        say(.listening, for: field)
        XCTAssertEqual(silent.mode, .burst, "it is still shown")
        XCTAssertTrue(silent.capturesKeys)
        XCTAssertFalse(silent.ignoresTouches, "and the keys are not dead")
        XCTAssertNotEqual(lease?.wants.contains(.murmur), true, "Yap is not asked to listen")
        XCTAssertFalse(FileManager.default.fileExists(atPath: whisper.path))
        say(.ready, for: field)
        XCTAssertEqual(silent.mode, .burst)
        XCTAssertEqual(studio.proof, YapProofStrip())

        // It ends as it does without one, and leaves nothing behind.
        try holdTwo(host)
        XCTAssertNil(silent.mode)
        XCTAssertFalse(silent.capturesKeys)
        XCTAssertEqual(self.field.text, "The station")

        // Then it is the Murmur's turn, and no Burst begins under it.
        wait("Yap is asked again") { self.lease?.wants.contains(.murmur) == true }
        pump(0.7)
        say(.listening, for: field)
        XCTAssertEqual(silent.mode, .murmur)
        silent.latch(.burst)
        XCTAssertEqual(silent.mode, .murmur)
        silent.perform(.burst)
        XCTAssertEqual(silent.mode, .murmur)
        XCTAssertFalse(silent.capturesKeys, "it did not begin out of sight")
        say(.none, for: field)
        XCTAssertNil(silent.mode)
        try holdTwo(host)
        XCTAssertEqual(silent.mode, .burst)
    }

    func testAFlickOnSpaceWritesOutAndIsASpaceWhenThereIsNothingTo() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let host = showKeyboard { $0.autoCorrection = false }
        let lane = Lane(), deck = host.deck
        lane.expansions["cn u"] = "can you"
        host.session.silent.lanes = [lane]
        try tap(deck, typing: "cn u")
        flick(deck, from: try middle(deck, .space), dy: -40)
        XCTAssertEqual(field.text, "can you")
        XCTAssertEqual(host.session.silent.receipt?.inserted, "can you")
        host.layOut()
        tap(deck, try XCTUnwrap(deck.snapshot.key(.delete)))
        XCTAssertEqual(field.text, "cn u", "one Delete, exactly as typed")
        XCTAssertEqual(lane.undone.count, 1)
        XCTAssertNil(host.session.silent.receipt)

        try tap(deck, typing: "x")
        lane.asked = []
        flick(deck, from: try middle(deck, .space), dy: -40)
        XCTAssertEqual(field.text, "cn ux ")
        XCTAssertEqual(lane.asked, [.expand], "asked once, however far the finger goes")
        try tap(deck, typing: "a b")
        XCTAssertEqual(field.text, "cn ux a b", "a tap on Space is still a space")

        // The user's own mapping comes first.
        var own = store.loadKeyboardPreferences()
        own.customization.gestures[.spaceUp] = .deleteSentence
        host.session.apply(own, replacing: nil)
        host.layOut()
        flick(deck, from: try middle(deck, .space), dy: -40)
        XCTAssertEqual(field.text, "")
    }

    func testReturnSlidUpIsGistAndNeverSendsTheFragments() throws {
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.silent.gist = true
        }
        let lane = Lane()
        host.session.silent.lanes = [lane]
        moveTo(host) { $0.returnKeyType = .send }
        let deck = host.deck
        try tap(deck, typing: "ok")
        let start = try middle(deck, .return)
        drag(deck, through: [start, CGPoint(x: start.x, y: start.y - 14)])
        XCTAssertEqual(field.text, "ok", "too short for Gist, and not sent")
        XCTAssertEqual(lane.started, [])
        flick(deck, from: start, dy: -40)
        XCTAssertEqual(lane.started, [.gist])
        XCTAssertEqual(field.text, "ok")
        drag(deck, through: [start])
        XCTAssertEqual(field.text, "ok\n", "a tap sends")
    }

    func testTwoFingersHeldAreBurstAndTwoQuickLettersAreLetters() throws {
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.silent.burst = true
        }
        let lane = Lane(), deck = host.deck
        host.session.silent.lanes = [lane]
        func press(_ keys: [String], held: TimeInterval) throws -> [Finger] {
            clock = YapKeyboardTypingSession.now()
            let pair = try keys.enumerated().map { index, output -> Finger in
                let finger = Finger(), frame = try XCTUnwrap(deck.snapshot.key(typing: output)).visualFrame
                finger.point = CGPoint(x: frame.midX, y: frame.midY)
                finger.time = clock + 0.02 * Double(index)
                deck.touchesBegan([finger], with: nil)
                return finger
            }
            pump(held)
            for finger in pair {
                finger.time = YapKeyboardTypingSession.now()
                deck.touchesEnded([finger], with: nil)
            }
            return pair
        }
        _ = try press(["o", "k"], held: 0.05)
        XCTAssertEqual(field.text, "ok")
        XCTAssertEqual(lane.started, [])
        _ = try press(["d", "l"], held: 0.6)
        XCTAssertEqual(lane.started, [.burst])
        XCTAssertEqual(field.text, "ok", "neither finger types")

        // Latched, the keys are the lane's.
        lane.capturesKeys = true
        host.session.silent.latch(.burst)
        XCTAssertFalse(host.session.allowsGlide)
        try tap(deck, typing: "a ")
        tap(deck, try XCTUnwrap(deck.snapshot.key(.delete)))
        XCTAssertEqual(lane.strokes, [.text("a"), .space, .delete])
        XCTAssertEqual(field.text, "ok")
        let forgets = lane.forgets
        moveTo(host) { _ in }
        XCTAssertNil(host.session.silent.mode, "another field ends it")
        XCTAssertGreaterThan(lane.forgets, forgets)
        lane.capturesKeys = false
        lane.ignoresTouches = true
        try tap(deck, typing: "zz")
        XCTAssertEqual(field.text, "")
    }

    /// The lock went on in Yap, and the keyboard has not heard: what is saved counts.
    func testALockThatIsOnlySavedClosesWhatItHides() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.silent = YapSilentTypingConfig().switched(on: true)
        }
        let lane = Lane(), silent = host.session.silent
        silent.lanes = [lane]
        host.session.drawers.hasStorage = true
        moveTo(host) { _ in }
        // Yap's, which tells nobody.
        let yap = YapSharedStore(
            customContainerURL: storeFolder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)),
            enableDarwinNotifications: false
        )
        var taps = 0
        func chip() -> YapSilentTypingCoordinator.Chip {
            .init(id: "pocket.1", title: "Draft", symbol: "tray", action: .pocket) { taps += 1 }
        }
        let uses: [(String, () -> Void)] = [
            ("a gesture", { silent.perform(.pocket) }),
            ("an answer from before", { silent.carryOut(.replyPad, .start) }),
            ("a chip", { silent.tap(chip()) }),
            ("an edit", { XCTAssertFalse(silent.apply(YapSilentEdit(source: .pocket, with: "a draft"))) }),
            ("a panel", { silent.show(.pocket) })
        ]
        for (name, use) in uses {
            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
            silent.gateMayHaveChanged()
            XCTAssertTrue(silent.offers(.pocket), name)
            silent.show(.replyPad)
            silent.setChips([chip()], of: "pocket")
            XCTAssertEqual(silent.panel, .replyPad, name)
            XCTAssertEqual(silent.chips.count, 1, name)
            let forgets = lane.forgets

            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: true)))
            XCTAssertFalse(host.session.isPrivacyLocked, "\(name): the keyboard has not heard")
            use()
            XCTAssertNil(silent.panel, name)
            XCTAssertTrue(silent.chips.isEmpty, name)
            XCTAssertEqual(silent.offered, [.expand, .gist, .burst], name)
            XCTAssertEqual(lane.forgets, forgets + 1, name)
        }
        XCTAssertEqual(lane.started, [])
        XCTAssertEqual(taps, 0)
        XCTAssertEqual(field.text, "")
        silent.perform(.gist)
        XCTAssertEqual(lane.started, [.gist], "the lock hides nothing of that")
    }

    /// The lock is on in the copy in the defaults only, and `loadSettings()` goes by the file, which
    /// says that it is off. What is on the screen goes with the next word of the store, a file or a
    /// lane, and not only once somebody does something.
    func testALockThatIsInOneCopyOnlyClosesWhatIsAlreadyOpen() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.silent = YapSilentTypingConfig().switched(on: true)
        }
        let lane = Lane(), silent = host.session.silent, studio = host.session.studio
        silent.lanes = [lane]
        host.session.drawers.hasStorage = true
        moveTo(host) { _ in }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)), files = FileManager.default
        let yap = YapSharedStore(customContainerURL: storeFolder, customDefaults: defaults, enableDarwinNotifications: false)
        let telling = YapSharedStore(customContainerURL: storeFolder, customDefaults: defaults)
        let locked = try JSONEncoder().encode(YapSettings(privacyLockEnabled: true))
        let away = storeFolder.appendingPathExtension("away")

        func open(_ name: String) {
            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true), name)
            silent.gateMayHaveChanged()
            silent.show(.replyPad)
            silent.setChips([.init(id: "pocket.1", title: "Draft", symbol: "tray", action: .pocket) {}], of: "pocket")
            XCTAssertTrue(silent.apply(YapSilentEdit(source: .replyPad, with: "see you there", commit: .staged)), name)
            // Whatever is still on its way from before has come, and changes nothing.
            pump(0.1)
            XCTAssertEqual(silent.panel, .replyPad, name)
            XCTAssertEqual(silent.chips.count, 1, name)
            XCTAssertTrue(silent.offers(.pocket), name)
            XCTAssertEqual(studio.proof.text, "see you there", name)
        }
        func assertClosed(_ name: String, forgets: Int) {
            XCTAssertNil(silent.panel, name)
            XCTAssertTrue(silent.chips.isEmpty, name)
            XCTAssertEqual(silent.offered, [.expand, .gist, .burst], name)
            XCTAssertEqual(lane.forgets, forgets + 1, name)
            XCTAssertEqual(studio.proof, YapProofStrip(), "\(name): nor does anything wait on the bar")
            studio.insertProof()
            studio.restoreProof()
            XCTAssertEqual(studio.proof, YapProofStrip(), name)
            XCTAssertEqual(field.text, "", name)
        }

        let words: [(String, () -> Void)] = [
            ("the store", {
                YapDarwinNotifier.shared.post(.storeUpdated)
                self.wait("the store") { silent.panel == nil }
            }),
            ("a file", { silent.reload() }),
            ("what a lane offers", { silent.syncOffers() }),
            ("the words of a lane", { silent.syncTokenGuard() }),
            ("the chips of another lane", { silent.setChips([], of: "reply") })
        ]
        for (name, word) in words {
            open(name)
            let forgets = lane.forgets
            lane.forgetsAtReload = nil
            defaults.set(locked, forKey: "yap.shared.settings.v1")
            XCTAssertFalse(store.loadSettings().privacyLockEnabled, "\(name): the file still says that it is off")
            XCTAssertFalse(store.isPrivacyLockConfirmedOff(), name)
            word()
            XCTAssertFalse(host.session.isPrivacyLocked, "\(name): the session cannot tell")
            assertClosed(name, forgets: forgets)
            if name == "a file" { XCTAssertEqual(lane.forgetsAtReload, forgets + 1, "forgotten before it is read again") }
        }

        // How it comes to that: Yap could not get at the file, and put the lock on where it could.
        let name = "a save that did not reach the file"
        open(name)
        let forgets = lane.forgets
        try files.moveItem(at: storeFolder, to: away)
        try files.createSymbolicLink(at: storeFolder, withDestinationURL: away)
        XCTAssertFalse(telling.saveSettings(YapSettings(privacyLockEnabled: true)))
        try files.removeItem(at: storeFolder)
        try files.moveItem(at: away, to: storeFolder)
        XCTAssertFalse(store.loadSettings().privacyLockEnabled, name)
        wait(name) { silent.panel == nil }
        assertClosed(name, forgets: forgets)
    }

    /// Words of the suite that wait on the strip are only there, and only go in, while they may. What
    /// was dictated is none of its own, and stays.
    func testWhatTheSuiteHasWaitingOnTheStripGoesWhenItMayNoLongerBeThere() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.fusion.landing = .proofStrip
            $0.customization.silent = YapSilentTypingConfig().switched(on: true)
            $0.customization.silent.murmur = true
        }
        let silent = host.session.silent, studio = host.session.studio
        silent.lanes = [Lane()]
        host.session.drawers.hasStorage = true
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        let yap = YapSharedStore(customContainerURL: storeFolder, customDefaults: defaults, enableDarwinNotifications: false)
        let locked = try JSONEncoder().encode(YapSettings(privacyLockEnabled: true))
        func open(_ name: String) {
            XCTAssertTrue(yap.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true), name)
            moveTo(host) { _ in }
            silent.gateMayHaveChanged()
        }
        func stage(_ source: YapSilentFeature = .pocket, _ text: String = "a draft") {
            XCTAssertTrue(silent.apply(YapSilentEdit(source: source, with: text, commit: .staged)))
        }

        // The lock is on in one copy, and nothing was said of it: the tap itself finds out.
        let uses: [(String, () -> Void)] = [
            ("insert", { studio.insertProof() }),
            ("a flick", { studio.flickProof(dx: 0, dy: 40) }),
            ("a word", { studio.tapProofWord(0) }),
            ("what was thrown away", {
                studio.discardProof()
                studio.restoreProof()
            })
        ]
        for (name, use) in uses {
            open(name)
            stage()
            defaults.set(locked, forKey: "yap.shared.settings.v1")
            use()
            XCTAssertEqual(studio.proof, YapProofStrip(), name)
            XCTAssertEqual(field.text, "", name)
        }

        // A dictation behind a draft goes with it. One alone does not, and neither does one that
        // came after the draft had gone in.
        open("behind a draft")
        stage()
        _ = studio.receive("and more")
        XCTAssertEqual(studio.proof.text, "a draft and more")
        defaults.set(locked, forKey: "yap.shared.settings.v1")
        silent.reload()
        XCTAssertEqual(studio.proof, YapProofStrip())
        open("alone")
        stage()
        studio.insertProof()
        XCTAssertEqual(field.text, "a draft ")
        _ = studio.receive("on my way")
        defaults.set(locked, forKey: "yap.shared.settings.v1")
        silent.reload()
        XCTAssertEqual(studio.proof.text, "on my way")

        // Into a field where a password may be typed, with the app's word of it and without: not
        // there, and not in the one after it.
        let closed: [(String, (TextField) -> Void)] = [
            ("unknown", { $0.saysNothing = true }), ("secure", { $0.isSecureTextEntry = true }),
            ("a code", { $0.textContentType = .oneTimeCode })
        ]
        for (name, close) in closed {
            for source in [YapSilentFeature.pocket, .replyPad, .murmur] {
                open(name)
                stage(source)
                close(field)
                host.controller.textDidChange(nil)
                XCTAssertEqual(studio.proof, YapProofStrip(), "\(name), \(source)")
                studio.insertProof()
                XCTAssertEqual(field.text, "", name)

                open(name)
                stage(source)
                close(field)
                studio.insertProof()
                XCTAssertEqual(studio.proof, YapProofStrip(), "\(name), \(source), untold")
                XCTAssertEqual(field.text, "", name)
                XCTAssertNil(host.viewModel.pendingText, "\(name): nor is it asked about later")
            }
        }
    }

    /// Two fingers with one of them on Space are a tap or two keys, and never a hold: Space held is
    /// the cursor.
    func testSpaceInAPairIsNeverHeldForBurst() throws {
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.gestures[.twoFingerTap] = .undo
            $0.customization.silent.burst = true
        }
        let lane = Lane(), deck = host.deck
        host.session.silent.lanes = [lane]
        func hold(_ points: [CGPoint]) {
            clock = YapKeyboardTypingSession.now()
            let pair = points.map { point -> Finger in
                let finger = Finger()
                finger.point = point
                finger.time = clock
                deck.touchesBegan([finger], with: nil)
                return finger
            }
            pump(0.6)
            for finger in pair {
                finger.time = YapKeyboardTypingSession.now()
                deck.touchesEnded([finger], with: nil)
            }
        }
        func letter(_ output: String) throws -> CGPoint {
            let frame = try XCTUnwrap(deck.snapshot.key(typing: output)).visualFrame
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        let space = try middle(deck, .space)
        hold([try letter("d"), space])
        hold([space, try letter("d")])
        XCTAssertEqual(lane.started, [])
        hold([try letter("d"), try letter("l")])
        XCTAssertEqual(lane.started, [.burst], "two letters still are")
    }

    /// No lane sees a finger, or takes one away, where a password may be typed: not on the keys,
    /// and not on Reed, which is also up in a field that does not say what it is.
    func testNoLaneSeesOrStopsAFingerInAPrivateField() throws {
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.fusion.blend = 0.5
        }
        let lane = Lane(), silent = host.session.silent, deck = host.deck
        silent.lanes = [lane]
        moveTo(host) { _ in }
        XCTAssertTrue(deck.isShowingReed)
        func letter() throws -> CGPoint {
            let frame = try XCTUnwrap(host.session.reed.layout).letterFrames[7]
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        drag(deck, through: [try letter()])
        XCTAssertEqual(lane.touches, [.began, .ended])
        XCTAssertTrue(host.session.reed.isComposing)
        lane.ignoresTouches = true
        XCTAssertTrue(silent.ignoresTouches)

        // A field that does not say, with a lane that would keep every finger.
        lane.touches = []
        lane.keepsTouches = true
        lane.capturesKeys = true
        moveTo(host) { $0.saysNothing = true }
        XCTAssertEqual(host.session.field.sensitivity, .unknown)
        XCTAssertTrue(deck.isShowingReed)
        XCTAssertFalse(host.session.reed.isComposing)
        XCTAssertFalse(silent.ignoresTouches)
        XCTAssertFalse(silent.capturesKeys)
        drag(deck, through: [try letter()])
        XCTAssertEqual(lane.touches, [])
        XCTAssertTrue(host.session.reed.isComposing, "the finger was Reed's")

        // A password's, on the keys.
        moveTo(host) { $0.isSecureTextEntry = true }
        XCTAssertFalse(deck.isShowingReed)
        try tap(deck, typing: "ab")
        XCTAssertEqual(field.text, "ab")
        XCTAssertEqual(lane.strokes, [])
        XCTAssertEqual(lane.touches, [])

        // One finger over a change of field: shown to a lane only when it landed in an open one.
        lane.ignoresTouches = false
        moveTo(host) { $0.saysNothing = true }
        let finger = Finger()
        finger.point = try letter()
        finger.time = YapKeyboardTypingSession.now()
        deck.touchesBegan([finger], with: nil)
        moveTo(host) { _ in }
        deck.touchesMoved([finger], with: nil)
        deck.touchesEnded([finger], with: nil)
        XCTAssertEqual(lane.touches, [])
        deck.touchesBegan([finger], with: nil)
        XCTAssertEqual(lane.touches, [.began])
        moveTo(host) { $0.saysNothing = true }
        deck.touchesMoved([finger], with: nil)
        deck.touchesEnded([finger], with: nil)
        XCTAssertEqual(lane.touches, [.began])
        XCTAssertFalse(host.session.reed.isComposing, "nor is it half a tap for Reed")
    }

    func testAPrivateFieldAndPrivacyLockCloseTheSuite() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        let host = showKeyboard {
            $0.autoCorrection = false
            $0.customization.silent = YapSilentTypingConfig().switched(on: true)
        }
        let lane = Lane(), silent = host.session.silent, deck = host.deck
        host.session.silent.lanes = [lane]
        host.session.drawers.hasStorage = true
        moveTo(host) { _ in }
        XCTAssertEqual(silent.offered, [.expand, .gist, .burst, .pocket, .replyPad])
        silent.show(.replyPad)
        XCTAssertTrue(deck.isHidden)
        host.session.isPrivacyLocked = true
        XCTAssertNil(silent.panel)
        XCTAssertFalse(deck.isHidden)
        XCTAssertEqual(silent.offered, [.expand, .gist, .burst])
        silent.show(.pocket)
        XCTAssertNil(silent.panel)
        XCTAssertFalse(silent.apply(YapSilentEdit(source: .pocket, with: "a draft")))
        host.session.isPrivacyLocked = false

        let secrets: [(TextField) -> Void] = [
            { $0.isSecureTextEntry = true }, { $0.textContentType = .oneTimeCode }, { $0.textContentType = .creditCardNumber },
            { $0.keyboardType = .numberPad }
        ]
        for change in secrets {
            moveTo(host) { _ in }
            lane.asked = []
            lane.seen = []
            moveTo(host) {
                change($0)
                $0.before = "hunter2"
            }
            XCTAssertTrue(silent.gestureOwners(map: .default).isEmpty)
            XCTAssertTrue(silent.offered.isEmpty)
            for action in [YapGestureAction.expand, .gist, .burst, .pocket, .replyPad] {
                XCTAssertEqual(silent.answer(to: action), .pass)
                silent.perform(action)
            }
            XCTAssertFalse(silent.apply(YapSilentEdit(source: .expand, replacing: "hunter2", with: "x")))
            XCTAssertEqual(field.text, "hunter2")
            XCTAssertEqual(lane.asked, [], "no lane is asked, or shown the text")
            XCTAssertEqual(lane.seen, [])
        }
    }

    func testSpaceLeadsToWhatALetterStandsFor() throws {
        let host = showKeyboard {
            $0.customization.spaceLeader = YapSpaceLeaderConfig(isEnabled: true, bindings: ["a": .address], address: "1 Yap Street")
        }
        let deck = host.deck
        let space = try XCTUnwrap(deck.snapshot.key(.space)).visualFrame, a = try XCTUnwrap(deck.snapshot.key(typing: "a")).visualFrame
        let start = CGPoint(x: space.midX, y: space.midY)
        clock = max(clock + 1, YapKeyboardTypingSession.now())
        let finger = Finger()
        finger.point = start
        finger.time = clock
        deck.touchesBegan([finger], with: nil)
        for (step, point) in [CGPoint(x: space.midX, y: space.minY - 14), CGPoint(x: a.midX, y: a.midY)].enumerated() {
            finger.point = point
            finger.time = clock + 0.25 + 0.05 * Double(step)
            deck.touchesMoved([finger], with: nil)
        }
        finger.time = clock + 0.4
        deck.touchesEnded([finger], with: nil)
        XCTAssertEqual(field.text, "1 Yap Street")
        try tap(deck, typing: " ")
        XCTAssertEqual(field.text, "1 Yap Street ", "a tap on Space is still a space")
    }

    // MARK: - Fields

    func testAFieldTakesTheProfileOfItsKindAndRemembersOne() throws {
        let host = showKeyboard { $0.customization.fields.returnKeyProfiles = true }
        XCTAssertTrue(host.session.settings.autoCapitalization)
        moveTo(host) { $0.returnKeyType = .send }
        XCTAssertFalse(host.session.settings.autoCapitalization, "a chat is relaxed")
        XCTAssertFalse(host.session.settings.doubleSpacePeriod)
        XCTAssertTrue(store.loadKeyboardPreferences().autoCapitalization, "and the user's own setting stands")
        moveTo(host) { _ in }
        XCTAssertTrue(host.session.settings.autoCapitalization)

        // "Remember for fields like this": the brackets come with it, and the height with those.
        host.session.drawers.hasStorage = true
        moveTo(host) { $0.keyboardType = .asciiCapable }
        XCTAssertEqual(host.askedHeight, Self.usualHeight)
        host.session.studio.toggle(.fieldProfile)
        try save(picture: host, "state-field-profile", when: true)
        XCTAssertTrue(host.session.studio.remember(.code))
        host.controller.viewWillLayoutSubviews()
        XCTAssertGreaterThan(host.askedHeight, Self.usualHeight)
        XCTAssertFalse(host.session.settings.autoCorrection)
        XCTAssertEqual(host.session.studio.rememberedChoice, .code)
        wait("it is saved") { self.store.loadFieldProfiles().count == 1 }
        moveTo(host) { _ in }
        XCTAssertEqual(host.askedHeight, Self.usualHeight)
        // Another keyboard, another day.
        field = TextField()
        field.keyboardType = .asciiCapable
        let next = Host(store: store)
        next.controller.viewWillAppear(false)
        wait("the next keyboard knows it") { next.session.settings.autoCorrection == false }

        // Learning, and never anything of a password.
        XCTAssertEqual(next.session.studio.profile?.learning, .active)
        next.session.studio.toggleLearning()
        XCTAssertEqual(next.session.studio.profile?.learning, .paused)
        XCTAssertFalse(next.session.recentWriting.isLearningEnabled)
        moveTo(next) { $0.isSecureTextEntry = true }
        XCTAssertEqual(next.session.studio.profile?.learning, .off)
        XCTAssertFalse(next.session.studio.remember(.code))
    }

    func testNotesInAMeetingAreAList() throws {
        store.setMeetingActive(true, now: Date().addingTimeInterval(-754))
        let host = showKeyboard {
            $0.customization.fields.meetingNotesProfile = true
            $0.autoCorrection = false
        }
        wait("it hears of the meeting") { host.session.studio.profile?.isTakingMeetingNotes == true }
        host.layOut()
        try tap(host.deck, typing: "hi")
        XCTAssertEqual(field.text, "• hi")
        tap(host.deck, try XCTUnwrap(host.deck.snapshot.key(.return)))
        XCTAssertEqual(field.text, "• hi\n• ")
        tap(host.deck, try key(host.deck, .timestamp))
        XCTAssertTrue(field.text.hasPrefix("• hi\n• [12:3"), field.text)
    }

    func testTheSafelightTurnsEverythingRed() throws {
        let host = showKeyboard {
            $0.customization.fields.darkroom = YapDarkroomSchedule(isEnabled: true, startMinute: 0, endMinute: 0, requiresDarkAppearance: false)
        }
        let palette = host.deck.palette
        for color in [palette.keyFill, palette.functionFill, palette.label, palette.actionFill, palette.spaceFill] {
            let color = YapThemeColor(color)
            XCTAssertLessThanOrEqual(color.green, 0.07)
            XCTAssertEqual(color.blue, 0)
        }
        let label = YapThemeColor(palette.label), key = YapThemeColor(palette.keyFill)
        XCTAssertGreaterThan(
            label.contrast(against: key.composited(over: YapKeyboardSurfacePalette.safelightTray)), 3, "and it can be read"
        )
        try save(picture: host, "safelight", when: true)
    }

    // MARK: - Voice

    func testADictationIsTidiedChosenFromAndHeldAsTheUserSet() throws {
        let host = showKeyboard {
            $0.customization.fusion.tone = .bullets
            $0.customization.fusion.modifiers.isEnabled = true
            $0.customization.fusion.speakToPick = true
        }
        let studio = host.session.studio
        XCTAssertEqual(studio.receive("Buy milk. Call Sam."), .insert("• Buy milk.\n• Call Sam."))
        studio.dial(.verbatim)
        XCTAssertEqual(studio.receive("um buy milk"), .insert("um buy milk"))
        studio.voiceKeyHeld(.shift)
        XCTAssertEqual(studio.receive("the quick fox"), .insert("The Quick Fox"))
        XCTAssertEqual(studio.receive("the quick fox"), .insert("the quick fox"), "it was for that one alone")

        // A word that is taken back has the others it could have been on the bar: said, one of
        // those goes in.
        host.session.reedWord(["their", "there", "theme", "then"], now: YapKeyboardTypingSession.now())
        XCTAssertEqual(field.text.lowercased(), "their")
        try tapDelete(host)
        // The likeliest in the middle.
        XCTAssertEqual(host.session.quickType.slots.compactMap { $0?.text }, ["then", "there", "theme"])
        XCTAssertEqual(studio.receive("the third one"), .taken)
        XCTAssertEqual(field.text.lowercased(), "theme")
    }

    func testAProofStripHoldsADictationUntilItIsFlickedIn() {
        let host = showKeyboard { $0.customization.fusion.landing = .proofStrip }
        let studio = host.session.studio
        XCTAssertEqual(studio.receive("see you their"), .taken)
        XCTAssertEqual(field.text, "")
        try? save(picture: host, "state-proof", when: true)
        studio.tapProofWord(2)
        studio.replaceProofWord(with: "there")
        XCTAssertEqual(studio.proof.text, "see you there")
        studio.flickProof(dx: -40, dy: 0)
        XCTAssertEqual(studio.proof.state, .empty)
        studio.restoreProof()
        studio.flickProof(dx: 0, dy: 40)
        XCTAssertEqual(field.text, "see you there ")
        // It belongs to the field it was asked for in.
        _ = studio.receive("another")
        moveTo(host) { _ in }
        XCTAssertEqual(studio.proof.state, .empty)
    }

    func testADictationLandsAWordAtATimeAndIsOneToUndo() {
        let host = showKeyboard { $0.customization.fusion.landing = .wordByWordTick }
        XCTAssertEqual(host.viewModel.insertText?("one two three four "), true)
        XCTAssertNotEqual(field.text, "one two three four ")
        wait("all of it lands") { self.field.text == "one two three four " }
        pump(0.1)
        XCTAssertTrue(host.viewModel.canUndo)
        // Half way there, the keyboard leaves: nothing is lost.
        _ = host.viewModel.insertText?("five six seven ")
        host.controller.viewWillDisappear(false)
        XCTAssertEqual(field.text, "one two three four five six seven ")
    }

    func testSwitchVoicesAreHushedAndHeardWhereTheKeyIs() throws {
        let conditions = YapKeySoundGate.Conditions(isRecordingMeeting: true)
        let host = showKeyboard { $0.customization.switchVoice.isEnabled = true }
        let feedback = host.session.feedback
        XCTAssertTrue(YapKeySoundGate.isAudible(feedback.settings.customization.switchVoice, in: feedback.conditions))
        host.session.voicePhase = .listening(hold: false)
        XCTAssertFalse(YapKeySoundGate.isAudible(feedback.settings.customization.switchVoice, in: feedback.conditions))
        host.session.voicePhase = .ready
        feedback.conditions = conditions
        XCTAssertFalse(YapKeySoundGate.isAudible(feedback.settings.customization.switchVoice, in: feedback.conditions))

        // The file a stroke is played from: stereo, as long as the stroke, and louder on the
        // side its key is.
        let engine = YapKeySwitchAudioEngine()
        let sound = try XCTUnwrap(engine.sound(
            zone: .alphas, stroke: .down, pack: .classic, config: YapKeySwitchVoiceConfig(isEnabled: true), x: -1
        ))
        let wav = [UInt8](YapKeySwitchPlayer.wav(sound))
        XCTAssertEqual(wav.count, 44 + sound.left.count * 4)
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(wav[22], 2)
        func loudest(_ channel: Int) -> Int {
            stride(from: 44 + channel * 2, to: wav.count, by: 4).map { abs(Int(Int16(bitPattern: UInt16(wav[$0]) | UInt16(wav[$0 + 1]) << 8))) }.max() ?? 0
        }
        XCTAssertGreaterThan(loudest(0), loudest(1))
        XCTAssertGreaterThan(loudest(1), 0)
    }

    // MARK: - A Shortcut's or a Focus's Profile

    func testAProfileIsLaidOverTheUsersSettingsAndRunsOut() throws {
        let host = showKeyboard { $0.themeID = .nordicSlate }
        let saved = store.loadKeyboardPreferences()
        let overrides = YapKeyboardProfileOverrideStore(store: store)
        XCTAssertEqual(host.askedHeight, Self.usualHeight)

        // Set while the keyboard was away: it is on the first frame of the next time it is up.
        host.controller.viewWillDisappear(false)
        try overrides.set(YapKeyboardProfileOverride(presetID: .programmer), from: .shortcuts)
        host.controller.viewWillAppear(false)
        host.layOut()
        XCTAssertGreaterThan(host.askedHeight, Self.usualHeight)
        XCTAssertNotNil(host.deck.snapshot.key(typing: "{"))
        XCTAssertFalse(host.session.settings.autoCorrection)
        XCTAssertEqual(host.deck.palette.theme.themeID, .nordicSlate, "what it says nothing of stays")
        XCTAssertEqual(store.loadKeyboardPreferences(), saved, "nothing of it is saved with the user's own")

        // Another, heard of while it is up, for a second.
        try overrides.set(
            YapKeyboardProfileOverride(presetID: .reedCompact, expiresAt: Date().addingTimeInterval(1), hushKeySounds: true),
            from: .shortcuts
        )
        wait("it is told of") { host.askedHeight == 108 }
        host.layOut()
        XCTAssertTrue(host.deck.isShowingReed)
        XCTAssertFalse(host.session.settings.keyboardClicks)
        XCTAssertEqual(store.loadKeyboardPreferences(), saved)
        // Nobody posts anything when it runs out.
        wait("it ends by itself") { host.askedHeight == Self.usualHeight }
        host.layOut()
        XCTAssertFalse(host.deck.isShowingReed)
        XCTAssertTrue(host.session.settings.keyboardClicks)
        XCTAssertTrue(host.session.settings.autoCorrection)
        XCTAssertNil(host.viewModel.profileOverride)
    }

    func testAProfileThatRanOutWhileTheKeyboardWasAwayIsNotOnItsFirstFrame() throws {
        let overrides = YapKeyboardProfileOverrideStore(store: store)
        try overrides.set(
            YapKeyboardProfileOverride(presetID: .reedCompact, expiresAt: Date().addingTimeInterval(0.6)), from: .focusFilter
        )
        let host = showKeyboard()
        XCTAssertEqual(host.askedHeight, 108)
        host.controller.viewWillDisappear(false)
        pump(0.8)
        host.controller.viewWillAppear(false)
        XCTAssertEqual(host.askedHeight, Self.usualHeight, "at once, with no layout in between")
        XCTAssertEqual(host.viewModel.keyboardPreferences, store.loadKeyboardPreferences())
    }

    func testEachPresetDoesWhatItIsCalled() {
        var user = YapKeyboardPreferences.default
        user.defaultDeckMode = .abc
        user.customization.switchVoice.isEnabled = true
        func under(_ preset: YapKeyboardProfilePresetID) -> YapKeyboardPreferences {
            YapKeyboardProfileOverride(presetID: preset).applied(to: user).followingBlend
        }
        XCTAssertEqual(under(.default), user)
        XCTAssertTrue(under(.reedCompact).startsInReed)
        XCTAssertEqual(under(.voiceFirst).defaultDeckMode, .voice)
        XCTAssertFalse(under(.focusSilent).keyboardClicks)
        XCTAssertFalse(under(.focusSilent).customization.switchVoice.isEnabled)
        XCTAssertTrue(under(.darkroomNight).customization.fields.darkroom.isActive(at: Date(), isDark: false))
        XCTAssertTrue(under(.meetingNotes).customization.fields.meetingNotesProfile)
        XCTAssertFalse(under(.meetingNotes).keyboardClicks)
        XCTAssertEqual(under(.programmer).customization.layout.extraRows, [.programmer])
        // What the override says for itself goes before its preset.
        let loud = YapKeyboardProfileOverride(presetID: .focusSilent, hushKeySounds: false, darkroomEnabled: true, preferReed: true)
            .applied(to: user)
        XCTAssertTrue(loud.keyboardClicks)
        XCTAssertTrue(loud.customization.fields.darkroom.isEnabled)
        XCTAssertTrue(loud.startsInReed)
    }

    // MARK: - Build 15: After a Swipe

    /// A finger swipes `word` over the real deck.
    private func swipe(_ host: Host, _ word: String) throws {
        let geometry = try XCTUnwrap(YapGlideKeyboardGeometry(snapshot: host.deck.snapshot))
        drag(host.deck, through: geometry.idealPath(for: word), duration: 0.4)
    }

    /// The bar has the suggestions to itself: nothing to say of Full Access or the bridge.
    private func clearTheBar(_ host: Host) {
        host.viewModel.hasFullAccess = true
        host.viewModel.phase = .ready
        pump(0.05)
    }

    private func tapDelete(_ host: Host) throws {
        tap(host.deck, try XCTUnwrap(host.deck.snapshot.key(.delete)))
    }

    func testTheNextWordIsOfferedRightAfterASwipeAndATapBringsItsSpace() throws {
        let host = showKeyboard()
        try swipe(host, "thank")
        XCTAssertEqual(field.text.lowercased(), "thank")
        let swiped = field.text
        wait("the bar has gone on to the next word") {
            host.session.quickType.slots.contains { $0?.kind == .nextWord }
        }
        XCTAssertNil(host.session.coordinator.pinnedQuickType)
        clearTheBar(host)
        host.surface.overlay.dismissAll()
        try save(picture: host, "b15-next-word", when: true)
        let slot = try XCTUnwrap(host.session.quickType.slots.firstIndex { $0?.kind == .nextWord })
        let next = try XCTUnwrap(host.session.quickType.slots[slot]).text
        // Nobody has pressed Space.
        host.session.suggestionTapped(slot: slot)
        XCTAssertEqual(field.text, "\(swiped) \(next) ")
    }

    func testDeleteAfterASwipeOffersTheOtherWordsItCouldHaveBeen() throws {
        let host = showKeyboard()
        try tap(host.deck, typing: "so ")
        try swipe(host, "hello")
        XCTAssertEqual(field.text, "so hello")
        try tapDelete(host)
        XCTAssertEqual(field.text, "so ", "one tap takes the word out whole")
        let offered = host.session.quickType.slots.compactMap { $0 }
        XCTAssertFalse(offered.isEmpty)
        XCTAssertTrue(offered.allSatisfy { $0.kind == .glide })
        XCTAssertFalse(offered.contains { $0.text == "hello" }, "not the one that was just taken back")
        clearTheBar(host)
        host.surface.overlay.dismissAll()
        try save(picture: host, "b15-glide-alternates", when: true)
        let slot = try XCTUnwrap(host.session.quickType.slots.firstIndex { $0 != nil })
        let other = try XCTUnwrap(host.session.quickType.slots[slot]).text
        host.session.suggestionTapped(slot: slot)
        XCTAssertEqual(field.text, "so " + other)
    }

    // MARK: - Build 15: Holding a Key

    /// The row of alternates as the overlay shows it, or `nil` while there is none.
    private func openRow(_ host: Host, for key: YapKeySpec) throws -> (plate: UIView, geometry: YapAlternateRibbonGeometry)? {
        let geometry = try XCTUnwrap(YapKeyLayoutEngine.alternateRibbonGeometry(for: key, in: host.deck.snapshot, shifted: false))
        let plate = host.surface.overlay.subviews.last { !$0.isHidden && $0.frame == geometry.frame }
        return plate.map { ($0, geometry) }
    }

    /// A thumb held on a key in real time, rolling about under itself, with the keyboard's own
    /// timer to open the row: on the system's glass, and where there are no letters to see.
    func testHoldingALetterOpensItsAlternatesOnEveryGlass() throws {
        for (theme, appearance) in [
            (YapKeyboardThemeID.systemGlass, YapKeyboardThemeAppearance.dark), (.phantomGlass, .dark), (.glassBlank, .dark),
            (.phantomGlass, .light)
        ] {
            let host = showKeyboard {
                $0.themeID = theme
                $0.themeAppearance = appearance
            }
            XCTAssertTrue(host.session.settings.glideTyping, "with swiping on, as it is by default")
            for letter in ["q", "t", "e"] {
                let name = "\(theme.rawValue) \(appearance.rawValue) \(letter)"
                let key = try XCTUnwrap(host.deck.snapshot.key(typing: letter), name)
                let middle = CGPoint(x: key.visualFrame.midX, y: key.visualFrame.midY)
                let before = field.text
                let finger = Finger()
                let began = YapKeyboardTypingSession.now()
                finger.point = middle
                finger.time = began
                host.deck.touchesBegan([finger], with: nil)
                XCTAssertNil(try openRow(host, for: key), name)
                var step: CGFloat = 0
                while YapKeyboardTypingSession.now() - began < 0.3 {
                    pump(0.016)
                    step += 1
                    finger.point = CGPoint(x: middle.x + 3 * sin(step), y: middle.y + 3 * cos(step))
                    finger.time = YapKeyboardTypingSession.now()
                    host.deck.touchesMoved([finger], with: nil)
                }
                // Still from here on: nothing but the timer can open it.
                wait("\(name): the row is up") { (try? self.openRow(host, for: key)) != nil }
                XCTAssertLessThan(YapKeyboardTypingSession.now() - began, 0.8, name)
                let row = try XCTUnwrap(try openRow(host, for: key), name)
                XCTAssertGreaterThan(row.geometry.items.count, 1, name)
                if letter == "e" { try save(picture: host, "b15-alternates-\(theme.rawValue)-\(appearance.rawValue)", when: true) }

                let picked = try XCTUnwrap(row.geometry.items.indices.first { $0 != row.geometry.defaultIndex }, name)
                let cell = row.geometry.cellFrames[picked]
                finger.point = CGPoint(x: cell.midX, y: cell.midY)
                finger.time = YapKeyboardTypingSession.now()
                host.deck.touchesMoved([finger], with: nil)
                host.deck.touchesEnded([finger], with: nil)
                XCTAssertEqual(field.text, before + row.geometry.items[picked], name)
                XCTAssertNil(try openRow(host, for: key), "\(name): gone with the finger")
            }
        }
    }

    /// The row reads on its plate, and the plate stands off the glass, on every glass theme.
    func testTheRowOfAlternatesIsSeenOnBlankGlass() {
        for theme in YapKeyboardThemeID.allCases where theme.isGlass {
            for isDark in [true, false] {
                let palette = YapKeyboardSurfacePalette.resolve(
                    appearance: isDark ? .dark : .light, fallbackIsDark: isDark, overSystemBackdrop: true,
                    accessibility: YapKeyboardAccessibility(), theme: theme
                )
                let name = "\(theme.rawValue) \(isDark ? "dark" : "light")"
                let plate = YapThemeColor(palette.plateFill)
                XCTAssertEqual(plate.alpha, 1, name)
                XCTAssertGreaterThanOrEqual(YapThemeColor(palette.label).contrast(against: plate), 4.5, name)
                XCTAssertGreaterThanOrEqual(
                    YapThemeColor(palette.selectionLabel).contrast(against: YapThemeColor(palette.selectionFill)), 3, name
                )
                XCTAssertGreaterThan(palette.plateShadowOpacity, 0, name)
                if isDark {
                    let glass = YapKeyboardThemeVariant.systemBackdrop(isDark: true)
                    XCTAssertGreaterThanOrEqual(plate.contrast(against: glass), 3, name)
                }
            }
        }
    }

    // MARK: - Build 15: Sentences

    func testTheBarGoesFromWordsToSentencesAndPutsOneIn() throws {
        let host = showKeyboard()
        let session = host.session
        XCTAssertFalse(session.isSentenceMode)
        XCTAssertEqual(session.sentenceCandidates, [], "nothing is worked out while the bar is on words")

        session.toggleSentenceMode()
        XCTAssertTrue(session.isSentenceMode)
        XCTAssertEqual(session.sentenceCandidates.count, 3)
        XCTAssertEqual(session.sentenceIndex, 0)
        clearTheBar(host)
        host.surface.overlay.dismissAll()
        try save(picture: host, "b15-sentences", when: true)
        session.cycleSentenceCandidate()
        XCTAssertEqual(session.sentenceIndex, 1)
        session.cycleSentenceCandidate()
        session.cycleSentenceCandidate()
        XCTAssertEqual(session.sentenceIndex, 0, "round to the first again")
        session.cycleSentenceCandidate()

        let first = try XCTUnwrap(session.currentSentence)
        session.acceptCurrentSentence()
        XCTAssertEqual(field.text, first.text + " ")
        XCTAssertTrue(session.isSentenceMode, "ready for the next one")
        XCTAssertEqual(session.sentenceIndex, 0)
        // Straight back out with Delete.
        try tapDelete(host)
        XCTAssertEqual(field.text, "")

        // It keeps up with what is typed, and has the rest of what was begun.
        try tap(host.deck, typing: "thank ")
        let rest = try XCTUnwrap(session.currentSentence, "\(session.sentenceCandidates)")
        session.acceptCurrentSentence()
        XCTAssertEqual(field.text, "thank \(rest.text) ")

        try tap(host.deck, typing: "zxq ")
        XCTAssertEqual(session.sentenceCandidates, [])
        XCTAssertTrue(session.isSentenceMode, "the bar says to keep typing")
        clearTheBar(host)
        host.surface.overlay.dismissAll()
        try save(picture: host, "b15-sentences-none", when: true)
        let text = field.text
        session.acceptCurrentSentence()
        XCTAssertEqual(field.text, text)
        session.toggleSentenceMode()
        XCTAssertFalse(session.isSentenceMode)
    }

    func testSentencesAreOnlyOfferedWhereWordsAre() throws {
        let host = showKeyboard()
        let session = host.session
        session.toggleSentenceMode()
        XCTAssertTrue(session.isSentenceMode)
        moveTo(host) { $0.isSecureTextEntry = true }
        XCTAssertFalse(session.isSentenceMode, "a password")
        XCTAssertEqual(session.sentenceCandidates, [])
        session.toggleSentenceMode()
        XCTAssertFalse(session.isSentenceMode, "nor can it be turned on there")

        moveTo(host) { _ in }
        session.toggleSentenceMode()
        XCTAssertFalse(session.sentenceCandidates.isEmpty)
        session.isPrivacyLocked = true
        XCTAssertTrue(session.sentenceEngine.isPrivacyLocked)
        XCTAssertFalse(session.isSentenceMode, "at once")
        XCTAssertEqual(session.sentenceCandidates, [])
        session.toggleSentenceMode()
        XCTAssertFalse(session.isSentenceMode)
        session.isPrivacyLocked = false
        XCTAssertFalse(session.sentenceEngine.isPrivacyLocked)
        session.toggleSentenceMode()
        XCTAssertTrue(session.isSentenceMode)

        // The predictive bar is what they are on.
        store.updateKeyboardPreferences { $0.predictiveTextBar = false }
        wait("the bar is off") { !session.settings.predictiveBar }
        XCTAssertFalse(session.isSentenceMode)
    }

    func testAFingerAlongTheBarIsForSentencesAndOneDownItForReed() {
        for across in [-60, 60] as [CGFloat] {
            XCTAssertTrue(YapKeyboardView.isSentenceSwipe(CGSize(width: across, height: 12)))
            XCTAssertFalse(YapKeyboardView.isSentenceSwipe(CGSize(width: across, height: 60)), "aslant is neither")
            XCTAssertFalse(YapKeyboardSurfaceController.isPull(
                moved: CGPoint(x: across / 4, y: 3), speed: CGPoint(x: across * 10, y: 90)
            ))
            // It set off along the bar, and only then turned.
            XCTAssertFalse(YapKeyboardSurfaceController.isPull(
                moved: CGPoint(x: across / 4, y: 3), speed: CGPoint(x: 0, y: 300)
            ))
        }
        XCTAssertFalse(YapKeyboardView.isSentenceSwipe(CGSize(width: 26, height: 0)), "a tap that slips")
        XCTAssertFalse(YapKeyboardView.isSentenceSwipe(CGSize(width: 0, height: 60)))
        XCTAssertTrue(YapKeyboardSurfaceController.isPull(moved: CGPoint(x: 1, y: 10), speed: CGPoint(x: 20, y: 400)))
        XCTAssertTrue(YapKeyboardSurfaceController.isPull(moved: CGPoint(x: 0, y: -10), speed: CGPoint(x: 0, y: -400)))
    }

    /// What was written is there for the next keyboard, and not after the dictionary is reset.
    func testSentencesAreKeptForTheNextKeyboardUntilTheDictionaryIsReset() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        func write(_ session: YapKeyboardTypingSession) {
            for letter in "the kiln opens at noon." {
                let now = YapKeyboardTypingSession.now()
                if letter == " " { session.space(now: now) } else { session.character(String(letter), isShiftChord: false, now: now) }
            }
        }
        let host = showKeyboard { $0.autoCorrection = false }
        pump(0.2)
        write(host.session)
        XCTAssertEqual(host.session.sentenceEngine.learnedCount, 1)
        host.controller.viewWillDisappear(false)
        XCTAssertFalse(host.session.isSentenceMode)
        wait("it is saved as the keyboard goes") {
            ((try? String(contentsOf: self.store.sentenceModelURL, encoding: .utf8)) ?? "").contains("kiln")
        }

        field = TextField()
        let next = showKeyboard { $0.autoCorrection = false }
        wait("the next keyboard has it") { next.session.sentenceEngine.learnedCount == 1 }
        try tap(next.deck, typing: "the kiln ")
        next.session.toggleSentenceMode()
        XCTAssertEqual(next.session.currentSentence?.text, "opens at noon")
        XCTAssertEqual(next.session.currentSentence?.source, .personal)

        next.session.forgetLearning()
        wait("it is forgotten") { next.session.sentenceEngine.learnedCount == 0 }
        wait("on disk as well") {
            (try? String(contentsOf: self.store.sentenceModelURL, encoding: .utf8))?.contains("kiln") == false
        }
    }

    func testAmbientFinishesSentencesOnlyWhileItsSwitchIsOn() throws {
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        store.appendDictation(YapDictationItem(rawText: "", formattedText: "Order the cake for Saturday"))
        let host = showKeyboard()
        let session = host.session
        wait("Ambient's phrases are read") { session.sentenceEngine.ambientCount > 0 }
        try tap(host.deck, typing: "we should ")
        session.toggleSentenceMode()
        let heard = try XCTUnwrap(session.sentenceCandidates.first { $0.source == .ambient })
        XCTAssertEqual(heard.text, "order the cake for Saturday")
        clearTheBar(host)
        host.surface.overlay.dismissAll()
        try save(picture: host, "b15-sentences-ambient", when: true)

        store.updateKeyboardPreferences { $0.useAmbientContextForPredictions = false }
        wait("the switch is off") { !session.sentenceEngine.useAmbientContextForPredictions }
        XCTAssertEqual(session.sentenceEngine.ambientCount, 0)
        XCTAssertFalse(session.sentenceCandidates.contains { $0.source == .ambient }, "off the bar as well")
        store.updateKeyboardPreferences { $0.useAmbientContextForPredictions = true }
        wait("and on again") { session.sentenceEngine.ambientCount > 0 }

        var settings = store.loadSettings()
        settings.privacyLockEnabled = true
        XCTAssertTrue(store.saveSettings(settings))
        session.isPrivacyLocked = true
        XCTAssertEqual(session.sentenceEngine.ambientCount, 0)
        session.begin(field: session.field)
        pump(0.3)
        XCTAssertEqual(session.sentenceEngine.ambientCount, 0, "nothing is read under the lock")
    }

    // MARK: - Build 15: Delete Swipe Sensitivity

    func testDeleteSwipeSensitivitySetsHowFarEachWordIs() throws {
        let words = "one two three four five six seven eight nine ten"
        func left(at sensitivity: Double, pulling distance: CGFloat) throws -> Int {
            field = TextField()
            field.before = words
            let host = showKeyboard { $0.backspaceSwipeSensitivity = sensitivity }
            let key = try XCTUnwrap(host.deck.snapshot.key(.delete)).visualFrame
            flick(host.deck, from: CGPoint(x: key.midX, y: key.midY), dx: -distance)
            return field.text.split(separator: " ").count
        }
        // As fast as this it is words: one every 30 points, every 15 at 2 and every 54 at 0.4.
        XCTAssertEqual(try left(at: 1, pulling: 100), 7)
        XCTAssertEqual(try left(at: 2, pulling: 100), 4)
        XCTAssertEqual(try left(at: 0.4, pulling: 100), 8)
        XCTAssertEqual(try left(at: 0.4, pulling: 20), 10, "not far enough for a word")

        // Moved in Settings with the keyboard up.
        field = TextField()
        field.before = words
        let host = showKeyboard()
        store.updateKeyboardPreferences { $0.backspaceSwipeSensitivity = 2 }
        wait("it is heard of") { host.session.settings.backspaceSwipeSensitivity == 2 }
        host.layOut()
        let key = try XCTUnwrap(host.deck.snapshot.key(.delete)).visualFrame
        flick(host.deck, from: CGPoint(x: key.midX, y: key.midY), dx: -100)
        XCTAssertEqual(field.text.split(separator: " ").count, 4)
    }

    func testReedGoesByTheSameSensitivity() throws {
        func left(at sensitivity: Double, live: Bool) throws -> Int {
            field = TextField()
            field.before = "one two three four five six seven eight nine ten"
            let host = showKeyboard {
                $0.customization.fusion.blend = 0.5
                if !live { $0.backspaceSwipeSensitivity = sensitivity }
            }
            if live {
                store.updateKeyboardPreferences { $0.backspaceSwipeSensitivity = sensitivity }
                wait("it is heard of") { host.session.settings.backspaceSwipeSensitivity == sensitivity }
            }
            let strip = try XCTUnwrap(host.session.reed.layout).stripFrame
            flick(host.deck, from: CGPoint(x: strip.maxX - 40, y: strip.midY), dx: -160)
            return field.text.split(separator: " ").count
        }
        let usual = try left(at: 1, live: false)
        XCTAssertLessThan(try left(at: 2, live: false), usual)
        XCTAssertGreaterThan(try left(at: 0.4, live: false), usual)
        XCTAssertLessThan(try left(at: 2, live: true), usual)
    }

    // MARK: - Build 15: The Learning Indicator

    func testTheLearningIndicatorSaysWhatItIsAndCanBeHidden() throws {
        XCTAssertNotNil(UIImage(systemName: YapLearningLampView.symbolName))
        let host = showKeyboard { $0.customization.fields.showsLearningLamp = true }
        clearTheBar(host)
        let studio = host.session.studio
        try save(picture: host, "b15-indicator-on", when: true)
        XCTAssertEqual(studio.learningHeading, "Learning On · Writing")
        moveTo(host) { $0.returnKeyType = .send }
        XCTAssertEqual(studio.learningHeading, "Learning On · Chat")
        studio.toggle(.fieldProfile)
        try save(picture: host, "b15-indicator-panel", when: true)
        studio.toggleLearning()
        XCTAssertEqual(studio.learningHeading, "Learning Paused · Chat")
        XCTAssertFalse(host.session.sentenceEngine.isLearningEnabled, "no sentence is learned here either")
        studio.panel = nil
        try save(picture: host, "b15-indicator-paused", when: true)
        moveTo(host) { $0.isSecureTextEntry = true }
        XCTAssertEqual(studio.learningHeading, "Learning Off · Private field")
        try save(picture: host, "b15-indicator-off", when: true)

        moveTo(host) { _ in }
        studio.toggle(.fieldProfile)
        studio.hideLearningIndicator()
        XCTAssertNil(studio.panel)
        XCTAssertFalse(host.session.settings.customization.fields.showsLearningLamp, "at once")
        wait("and for good") { !self.store.loadKeyboardPreferences().customization.fields.showsLearningLamp }
        pump(0.2)
        XCTAssertFalse(host.session.settings.customization.fields.showsLearningLamp)
        XCTAssertEqual(studio.profile?.learning, .active, "only the indicator went")
    }

    // MARK: - Build 16: Hold-Space Lens and Drag Animations

    /// A finger that stays down, on the test's clock.
    @MainActor
    private final class Hold {
        let host: Host
        let finger = Finger()

        init(_ host: Host, on id: YapKeyID, at time: TimeInterval) throws {
            self.host = host
            let key = try XCTUnwrap(host.deck.snapshot.key(id)).visualFrame
            finger.point = CGPoint(x: key.midX, y: key.midY)
            finger.time = time
            host.deck.touchesBegan([finger], with: nil)
        }

        /// Still, for this long.
        func rest(_ duration: TimeInterval) {
            finger.time += duration
            host.deck.touchesMoved([finger], with: nil)
        }

        func slide(_ dx: CGFloat, _ dy: CGFloat = 0, over duration: TimeInterval = 0.4) {
            let from = finger.point, pieces = 12
            for piece in 1...pieces {
                let share = CGFloat(piece) / CGFloat(pieces)
                finger.point = CGPoint(x: from.x + dx * share, y: from.y + dy * share)
                finger.time += duration / Double(pieces)
                host.deck.touchesMoved([finger], with: nil)
            }
        }

        func lift(after pause: TimeInterval = 0.1) {
            finger.time += pause
            host.deck.touchesEnded([finger], with: nil)
        }

        var lens: YapHoldSpaceLens? {
            host.surface.overlay.subviews.compactMap { $0 as? YapHoldSpaceCanvasView }.first { !$0.isHidden }?.lens
        }
        var strip: YapDragAnimationState? {
            host.surface.overlay.subviews.compactMap { $0 as? YapDragAnimationOverlayView }.first { !$0.isHidden }?.state
        }
    }

    private func hold(_ host: Host, _ id: YapKeyID = .space) throws -> Hold {
        clock = max(clock + 1, YapKeyboardTypingSession.now())
        return try Hold(host, on: id, at: clock)
    }

    private var marked: String { field.before + "|" + field.after }

    func testHoldingSpaceOpensTheLensAndEachRowIsAGear() throws {
        field.before = "It rained. We stayed in, and we read"
        field.after = " a book"
        let host = showKeyboard()
        let rows = host.deck.snapshot.deckFrame.height / 4
        let space = try hold(host)
        XCTAssertNil(space.lens)
        space.rest(0.31)
        XCTAssertEqual(space.lens?.isTextHidden, false)
        XCTAssertEqual(space.strip?.mode, .spaceSlide)
        space.slide(-27)
        XCTAssertEqual(marked, "It rained. We stayed in, and we r|ead a book")
        try save(picture: host, "b16-lens-char", when: true)
        space.slide(0, -rows)
        XCTAssertEqual(space.lens?.gear, .word)
        space.slide(-25)
        XCTAssertEqual(marked, "It rained. We stayed in, and we| read a book")
        try save(picture: host, "b16-lens-word", when: true)
        space.slide(0, -rows)
        space.slide(-41)
        XCTAssertEqual(space.lens?.gear, .clause)
        XCTAssertEqual(marked, "It rained. We stayed in,| and we read a book")
        space.slide(0, -rows)
        space.slide(-57)
        XCTAssertEqual(space.lens?.gear, .sentence)
        XCTAssertEqual(marked, "It rained.| We stayed in, and we read a book")
        space.lift()
        XCTAssertEqual(space.lens ?? YapHoldSpaceLens(), YapHoldSpaceLens(), "nothing of the text is kept while it fades")
        XCTAssertEqual(field.text, "It rained. We stayed in, and we read a book", "and no space is typed")
        try tap(host.deck, typing: "x")
        XCTAssertEqual(marked, "It rained.x| We stayed in, and we read a book")
        try tap(host.deck, typing: " ")
        XCTAssertEqual(marked, "It rained.x | We stayed in, and we read a book", "a tap on Space is a space")
    }

    func testAWordIsCarriedAlongAndOffTheTop() throws {
        field.before = "the quick brown fox"
        field.after = " jumps"
        let host = showKeyboard()
        let rows = host.deck.snapshot.deckFrame.height / 4
        let space = try hold(host)
        space.rest(0.31)
        space.slide(0, -rows)
        space.slide(-25)
        XCTAssertEqual(marked, "the quick brown| fox jumps")
        space.rest(0.4)
        XCTAssertEqual(space.lens?.tile?.text, "brown")
        try save(picture: host, "b16-grip", when: true)
        space.slide(-31)
        try save(picture: host, "b16-grip-moved", when: true)
        XCTAssertEqual(field.text, "the quick brown fox jumps", "nothing is done until it is let go of")
        space.lift()
        XCTAssertEqual(marked, "the brown| quick fox jumps")

        let again = try hold(host)
        again.rest(0.31)
        again.slide(0, -rows)
        again.slide(-25)
        again.slide(27)
        again.rest(0.4)
        XCTAssertEqual(again.lens?.tile?.text, "brown")
        again.slide(0, -rows * 3)
        XCTAssertEqual(again.lens?.tile?.isDiscarding, true)
        try save(picture: host, "b16-grip-discard", when: true)
        again.lift()
        XCTAssertEqual(marked, "the |quick fox jumps")
        host.controller.textDidChange(nil)
        let undo = try XCTUnwrap(host.session.quickType.slots.firstIndex { $0?.kind == .restoreDeleted })
        host.session.suggestionTapped(slot: undo)
        XCTAssertEqual(marked, "the brown |quick fox jumps")

        // The keyboard goes away with a word in the air.
        let taken = try hold(host)
        taken.rest(0.31)
        taken.slide(0, -rows)
        taken.slide(-25)
        taken.rest(0.4)
        taken.slide(31)
        host.surface.cancelInteraction()
        XCTAssertNil(taken.lens)
        XCTAssertEqual(field.text, "the brown quick fox jumps")
    }

    func testADoubtfulWordIsFlickedToAndPutRight() throws {
        let host = showKeyboard()
        host.session.coordinator.handleGlide(candidates: ["for", "far", "fur", "four"], now: clock)
        try tap(host.deck, typing: " me now")
        XCTAssertEqual(field.text, "for me now")
        let space = try hold(host)
        space.slide(-80, over: 0.06)
        XCTAssertEqual(marked, "for| me now")
        XCTAssertEqual(space.lens?.alternates, ["far", "fur", "four"])
        space.rest(0.1)
        space.slide(0, -26)
        space.slide(60)
        XCTAssertEqual(space.lens?.selectedAlternate, 2)
        try save(picture: host, "b16-fault-fan", when: true)
        space.lift()
        XCTAssertEqual(marked, "four| me now")
    }

    func testAPrivateFieldIsAPlainTrackpadWithARule() throws {
        field.isSecureTextEntry = true
        field.before = "hunter2"
        let host = showKeyboard { $0.dragAnimationStyle = .spool }
        let space = try hold(host)
        space.rest(0.31)
        space.slide(-40)
        XCTAssertEqual(space.lens, YapHoldSpaceLens())
        XCTAssertEqual(space.strip?.style, .rule)
        XCTAssertEqual(space.strip?.nearby.count, 0)
        XCTAssertLessThan(field.before.count, 7, "the cursor still moves")
        try save(picture: host, "b16-private", when: true)
        space.lift()
        XCTAssertEqual(field.text, "hunter2")
    }

    func testWithTheLensOffSpaceIsTheTrackpadItWas() throws {
        field.before = "one two three"
        let host = showKeyboard {
            $0.holdSpaceLens = false
            $0.customization.spaceLeader = YapSpaceLeaderConfig(isEnabled: true, bindings: ["a": .text("led")])
        }
        let space = try hold(host)
        space.rest(0.31)
        XCTAssertNil(space.strip, "not for 0.38 seconds")
        space.rest(0.1)
        XCTAssertNotNil(space.strip)
        XCTAssertNil(space.lens)
        space.slide(-40)
        XCTAssertLessThan(field.before.count, 13)
        space.lift()
        XCTAssertEqual(field.text, "one two three")
        XCTAssertFalse(host.session.coordinator.tracksFaultLines)
    }

    func testAChordStillLeadsFromAHeldSpaceAndNotFromTheLens() throws {
        field.before = "say "
        let host = showKeyboard {
            $0.customization.spaceLeader = YapSpaceLeaderConfig(isEnabled: true, bindings: ["a": .text("led")])
        }
        let a = try XCTUnwrap(host.deck.snapshot.key(typing: "a")).visualFrame
        let chord = try hold(host)
        chord.finger.time += 0.2
        chord.slide(0, -40, over: 0.05)
        chord.slide(a.midX - chord.finger.point.x, a.midY - chord.finger.point.y)
        XCTAssertNil(chord.lens)
        chord.lift()
        XCTAssertEqual(field.text, "say led")
        // Held into the Lens, the same way up is a gear, and neither the chord nor a flick.
        let mapped = showKeyboard {
            $0.customization.spaceLeader = YapSpaceLeaderConfig(isEnabled: true, bindings: ["a": .text("led")])
            $0.customization.gestures = YapGestureMapConfig([.spaceUp: .insertNewline])
        }
        let space = try hold(mapped)
        space.rest(0.31)
        space.slide(0, -60)
        space.slide(a.midX - space.finger.point.x, a.midY - space.finger.point.y)
        XCTAssertNotNil(space.lens)
        space.lift(after: 0.2)
        XCTAssertEqual(field.text, "say led")
    }

    func testADeleteDragIsDrawnInEveryStyle() throws {
        let sentence = "It rained. We stayed in and we read a book"
        for style in YapDragAnimationStyle.allCases {
            for theme in [YapKeyboardThemeID.systemGlass, .glassBlank] {
                field = TextField()
                field.before = sentence
                field.after = " by the fire. Then we slept"
                let host = showKeyboard {
                    $0.dragAnimationStyle = style
                    $0.themeID = theme
                }
                let delete = try hold(host, .delete)
                delete.slide(-190, over: 0.15)
                XCTAssertEqual(delete.strip?.mode, .deleteSweep)
                XCTAssertEqual(delete.strip?.style, style)
                XCTAssertGreaterThan(delete.strip?.deleted.count ?? 0, 3)
                XCTAssertEqual(delete.strip?.deleted.contains { $0.text != nil }, style.drawsText)
                pump(0.35)
                try save(picture: host, "b16-delete-\(style.rawValue)-\(theme.rawValue)", when: true)
                // Further back than it came: with everything there again that changes nothing.
                delete.slide(300, over: 0.25)
                XCTAssertEqual(delete.strip?.deleted.count, 0)
                delete.lift()
                XCTAssertEqual(field.before, sentence)

                field.before = sentence
                let space = try hold(host)
                space.slide(-60)
                pump(0.35)
                try save(picture: host, "b16-space-\(style.rawValue)-\(theme.rawValue)", when: true)
                space.lift()
            }
        }
        let host = showKeyboard { $0.themeID = .glassBlank }
        field.before = sentence
        let delete = try hold(host, .delete)
        delete.slide(-60)
        XCTAssertEqual(delete.strip?.style, .frost, "the theme's own")
        delete.lift()
    }

    // MARK: - Pictures

    /// Saves the keyboard as it is drawn to the folder `YAP_KEYBOARD_TESTS_PICTURES` names, for
    /// someone to look at. Without one it does nothing.
    private func save(picture host: Host, _ name: String, when wanted: Bool) throws {
        guard wanted, let folder = ProcessInfo.processInfo.environment["YAP_KEYBOARD_TESTS_PICTURES"], !folder.isEmpty else { return }
        pump(0.05)
        host.container.layoutIfNeeded()
        let size = host.container.bounds.size
        let isDark = host.deck.palette.isDark
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor(YapKeyboardThemeVariant.systemBackdrop(isDark: isDark)).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            host.container.layer.render(in: context.cgContext)
        }
        try image.pngData()?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
}
