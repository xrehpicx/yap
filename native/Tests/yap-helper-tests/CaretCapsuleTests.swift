import AppKit
import SwiftUI
import XCTest

@testable import yap_helper

/// The dictation pill at the text caret: where the caret is said to be, when that is not believed,
/// and where the pill then goes.
@MainActor
final class CaretCapsuleTests: XCTestCase {
    // MARK: A text field that answers

    private final class Field {
        var role: String? = kAXTextAreaRole
        var subrole: (AXError, String?) = (.attributeUnsupported, nil)
        var selection = CFRange(location: 5, length: 0)
        var text = "Hello world"
        var frame: CGRect? = CGRect(x: 100, y: 100, width: 600, height: 400)
        var visible: CFRange?
        /// The rectangle of a range, or nil when the app has none.
        var bounds: (CFRange) -> CGRect? = { _ in nil }
        private(set) var asked: [String] = []

        var reader: ScreenContext.SelectionReader {
            ScreenContext.SelectionReader(
                attribute: { [self] name in
                    asked.append(name)
                    switch name {
                    case kAXRoleAttribute: return role.map { (.success, $0 as CFString) } ?? (.cannotComplete, nil)
                    case kAXSubroleAttribute: return (subrole.0, subrole.1.map { $0 as CFString })
                    case kAXSelectedTextRangeAttribute: return (.success, value(selection))
                    case kAXVisibleCharacterRangeAttribute: return visible.map { (.success, value($0)) } ?? (.attributeUnsupported, nil)
                    case kAXPositionAttribute:
                        guard var origin = frame?.origin else { return (.noValue, nil) }
                        return (.success, AXValueCreate(.cgPoint, &origin))
                    case kAXSizeAttribute:
                        guard var size = frame?.size else { return (.noValue, nil) }
                        return (.success, AXValueCreate(.cgSize, &size))
                    default: return (.attributeUnsupported, nil)
                    }
                },
                parameterized: { [self] name, parameter in
                    asked.append(name)
                    var range = CFRange()
                    AXValueGetValue(parameter as! AXValue, .cfRange, &range)
                    if name == kAXBoundsForRangeParameterizedAttribute {
                        guard var rect = bounds(range) else { return (.noValue, nil) }
                        return (.success, AXValueCreate(.cgRect, &rect))
                    }
                    let whole = text as NSString
                    guard range.location + range.length <= whole.length else { return (.illegalArgument, nil) }
                    return (.success, whole.substring(with: NSRange(location: range.location, length: range.length)) as CFString)
                })
        }

        private func value(_ range: CFRange) -> CFTypeRef? {
            var range = range
            return AXValueCreate(.cfRange, &range)
        }

        func caret(window: CGRect? = nil, secureInput: Bool = false) -> CGRect? {
            answer(window: window, secureInput: { secureInput }).rect
        }

        func answer(window: CGRect? = nil, secureInput: () -> Bool = { false }) -> CaretBounds.Answer {
            CaretBounds.caret(reader, windowFrame: window, secureInput: secureInput)
        }
    }

    // MARK: Reading the caret

    func testTheCaretIsWhereTheFieldSaysItIs() {
        let field = Field()
        field.bounds = { $0.location == 5 && $0.length == 0 ? CGRect(x: 240, y: 180, width: 0, height: 18) : nil }
        XCTAssertEqual(field.caret(), CGRect(x: 240, y: 180, width: 1, height: 18))
    }

    func testTheEndOfASelectionIsUsedAndThenItsStart() {
        let field = Field()
        field.selection = CFRange(location: 2, length: 4)
        field.bounds = { CGRect(x: 200 + $0.location * 10, y: 180, width: 0, height: 18) }
        XCTAssertEqual(field.caret()?.minX, 260)
        // The end is scrolled out of sight.
        field.visible = CFRange(location: 0, length: 4)
        XCTAssertEqual(field.caret()?.minX, 220)
        field.visible = CFRange(location: 20, length: 40)
        XCTAssertNil(field.caret())
    }

    func testANeighbouringCharacterStandsInForAnEmptyRange() {
        let field = Field()
        // Only characters have rectangles, and there is one after the caret.
        field.bounds = { $0.length == 1 ? CGRect(x: 200 + $0.location * 10, y: 180, width: 9, height: 18) : .zero }
        XCTAssertEqual(field.caret()?.minX, 250)
        // At the end of the text there is only the one before it.
        field.selection = CFRange(location: 11, length: 0)
        field.bounds = { $0.length == 1 && $0.location < 11 ? CGRect(x: 200 + $0.location * 10, y: 180, width: 9, height: 18) : .zero }
        XCTAssertEqual(field.caret()?.minX, 309)
        // After a line break, that one is on the line above: not where the caret is.
        field.text = "Hello worl\n"
        XCTAssertNil(field.caret())
    }

    func testRectanglesThatMakeNoSenseAreNotBelieved() {
        let bogus: [(String, CGRect)] = [
            ("zero", .zero),
            ("no height", CGRect(x: 240, y: 180, width: 0, height: 0)),
            ("the corner of the screen", CGRect(x: 0, y: 0, width: 1, height: 18)),
            ("the whole field", CGRect(x: 100, y: 100, width: 600, height: 400)),
            ("the whole line", CGRect(x: 100, y: 100, width: 600, height: 18)),
            ("outside the field", CGRect(x: 2000, y: 180, width: 0, height: 18)),
            ("negative", CGRect(x: -5000, y: -5000, width: 0, height: 18)),
            ("not a number", CGRect(x: CGFloat.nan, y: 180, width: 0, height: 18)),
            ("infinite", CGRect(x: CGFloat.infinity, y: 180, width: 0, height: 18)),
        ]
        for (name, rect) in bogus {
            let field = Field()
            field.bounds = { _ in rect }
            XCTAssertNil(field.caret(), name)
        }
        let silent = Field()
        XCTAssertNil(silent.caret(), "no answer")
        // With nothing to hold it against, even a good rectangle is a guess.
        let adrift = Field()
        adrift.frame = nil
        adrift.bounds = { _ in CGRect(x: 240, y: 180, width: 0, height: 18) }
        XCTAssertNil(adrift.caret())
        XCTAssertNotNil(adrift.caret(window: CGRect(x: 0, y: 25, width: 900, height: 700)))
        XCTAssertNil(adrift.caret(window: CGRect(x: 1000, y: 25, width: 900, height: 700)), "another window")
    }

    // MARK: Password fields

    func testAPasswordFieldIsNeverAskedForItsText() {
        let good: (CFRange) -> CGRect? = { _ in CGRect(x: 240, y: 180, width: 0, height: 18) }
        let secret = Field()
        secret.bounds = good
        secret.subrole = (.success, "AXSecureTextField")
        let secretRole = Field()
        secretRole.bounds = good
        secretRole.role = "AXSecureTextField"
        // It would not say, so it may be one.
        let unsure = Field()
        unsure.bounds = good
        unsure.subrole = (.cannotComplete, nil)
        let nameless = Field()
        nameless.bounds = good
        nameless.role = nil
        for field in [secret, secretRole, unsure, nameless] {
            XCTAssertNil(field.caret())
            XCTAssertTrue(Set(field.asked).isSubset(of: [kAXRoleAttribute, kAXSubroleAttribute]), "\(field.asked)")
        }
        let typing = Field()
        typing.bounds = good
        XCTAssertNil(typing.caret(secureInput: true))
        XCTAssertEqual(typing.asked, [], "nothing is asked during secure keyboard entry")
        XCTAssertNotNil(typing.caret())
        // It is a password field, which is more than having no caret.
        XCTAssertEqual(secret.answer(), .secure)
        XCTAssertEqual(secretRole.answer(), .secure)
        XCTAssertEqual(typing.answer(secureInput: { true }), .secure)
        XCTAssertEqual(unsure.answer(), .none)
        XCTAssertEqual(nameless.answer(), .none)
        var asked = 0
        XCTAssertEqual(typing.answer(secureInput: { asked += 1; return asked > 1 }), .secure, "it began while the field answered")
    }

    func testAButtonHasNoCaret() {
        let field = Field()
        field.role = kAXButtonRole
        field.bounds = { _ in CGRect(x: 240, y: 180, width: 0, height: 18) }
        XCTAssertNil(field.caret())
        XCTAssertTrue(CaretBounds.isKnownUnreliable(bundleID: "com.mitchellh.ghostty"))
        XCTAssertTrue(CaretBounds.isKnownUnreliable(bundleID: "com.microsoft.VSCode"))
        XCTAssertFalse(CaretBounds.isKnownUnreliable(bundleID: "com.apple.Notes"))
        XCTAssertFalse(CaretBounds.isKnownUnreliable(bundleID: nil))
    }

    // MARK: Displays

    /// The primary display, a taller one to its right, one above it and one to its left and below.
    private let primary = CaretPlacement.Display(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visibleFrame: CGRect(x: 0, y: 70, width: 1440, height: 805))
    private let right = CaretPlacement.Display(
        frame: CGRect(x: 1440, y: -180, width: 1920, height: 1080), visibleFrame: CGRect(x: 1440, y: -180, width: 1920, height: 1055))
    private let above = CaretPlacement.Display(
        frame: CGRect(x: 0, y: 900, width: 1440, height: 900), visibleFrame: CGRect(x: 0, y: 900, width: 1440, height: 875))
    private let left = CaretPlacement.Display(
        frame: CGRect(x: -1280, y: -300, width: 1280, height: 720), visibleFrame: CGRect(x: -1280, y: -300, width: 1280, height: 695))
    private var displays: [CaretPlacement.Display] { [primary, right, above, left] }
    private let size = CGSize(width: 420, height: 64)

    /// From accessibility's rectangle to the pill's, as `CaretBounds` and `CaretPlacement` do it.
    private func place(_ quartz: CGRect) -> CaretPlacement? {
        CaretPlacement.beside(
            caret: TypingCoordinateMapper.quartzToAppKit(quartz, primaryScreenHeight: 900), size: size, displays: displays)
    }

    func testTheCapsuleIsBeneathTheCaretOnEveryDisplay() throws {
        // The same spot, 200 points down each display, counted from the top of the primary one.
        let spots: [(CaretPlacement.Display, CGRect)] = [
            (primary, CGRect(x: 300, y: 200, width: 1, height: 20)),
            (right, CGRect(x: 1740, y: 200, width: 1, height: 20)),
            (above, CGRect(x: 300, y: -700, width: 1, height: 20)),
            (left, CGRect(x: -980, y: 680, width: 1, height: 20)),
        ]
        for (display, caret) in spots {
            let placement = try XCTUnwrap(place(caret))
            XCTAssertTrue(display.visibleFrame.contains(placement.frame), "\(placement.frame)")
            XCTAssertEqual(placement.side, .below)
            XCTAssertEqual(placement.edge, .leading)
            let line = TypingCoordinateMapper.quartzToAppKit(caret, primaryScreenHeight: 900)
            XCTAssertEqual(placement.frame.maxY - CaretPlacement.margin, line.minY - CaretPlacement.gap, accuracy: 1)
            XCTAssertEqual(placement.frame.minX + CaretPlacement.lead, line.midX, accuracy: 1)
        }
    }

    func testTheCapsuleGoesAboveTheCaretNearTheBottom() throws {
        // 800 down a 900-point display with a 70-point Dock.
        let caret = CGRect(x: 300, y: 800, width: 1, height: 20)
        let placement = try XCTUnwrap(place(caret))
        XCTAssertEqual(placement.side, .above)
        XCTAssertTrue(primary.visibleFrame.contains(placement.frame))
        XCTAssertGreaterThanOrEqual(placement.frame.minY + CaretPlacement.margin, 100, "over the line it is about")
    }

    func testTheCapsuleStaysOnItsDisplay() throws {
        for x in stride(from: 1441.0, through: 3359.0, by: 137) {
            for y in stride(from: 26.0, through: 1060.0, by: 47) {
                guard let placement = place(CGRect(x: x, y: y, width: 1, height: 18)) else { return XCTFail("\(x), \(y)") }
                XCTAssertTrue(right.visibleFrame.contains(placement.frame), "\(x), \(y): \(placement.frame)")
            }
        }
        let far = try XCTUnwrap(place(CGRect(x: 1400, y: 200, width: 1, height: 20)))
        XCTAssertEqual(far.edge, .trailing)
        XCTAssertLessThanOrEqual(far.frame.maxX, 1440)
    }

    func testWithNoRoomOrNoDisplayThereIsNoPlace() {
        XCTAssertNil(place(CGRect(x: 9000, y: 200, width: 1, height: 20)))
        let slit = CaretPlacement.Display(
            frame: CGRect(x: 0, y: 0, width: 800, height: 90), visibleFrame: CGRect(x: 0, y: 0, width: 800, height: 90))
        XCTAssertNil(CaretPlacement.beside(caret: CGRect(x: 90, y: 35, width: 1, height: 20), size: size, displays: [slit]))
        XCTAssertNil(CaretPlacement.beside(caret: CGRect(x: 90, y: 35, width: 1, height: 20), size: size, displays: []))
    }

    // MARK: The pill

    private func settle(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func isAtBottom(_ hud: HUD) -> Bool {
        NSScreen.screens.contains {
            hud.panel.frame.minY == $0.visibleFrame.minY + 6 && abs(hud.panel.frame.midX - $0.visibleFrame.midX) < 1
        } && hud.panel.frame.size == HUD.bottomSize
    }

    /// A caret in the middle of the first display, and a pill that is never on screen for long.
    private func capsule(
        _ hud: HUD, trusted: Bool = true, secure: @escaping () -> Bool = { false }, delay: TimeInterval = 0,
        caret: @escaping () -> CGRect?
    ) -> CaretCapsule {
        capsule(hud, trusted: trusted, secure: secure, delay: delay) { caret().map { .at($0) } ?? CaretBounds.Answer.none }
    }

    private func capsule(
        _ hud: HUD, trusted: Bool = true, secure: @escaping () -> Bool = { false }, delay: TimeInterval = 0,
        answer: @escaping () -> CaretBounds.Answer
    ) -> CaretCapsule {
        CaretCapsule(hud: hud, system: .init(
            trusted: { trusted }, secureInput: secure,
            caret: { _, _ in
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                return answer()
            },
            ownCaret: { .none }))
    }

    private func middle() throws -> CGRect {
        let screen = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        return CGRect(x: screen.midX, y: screen.midY, width: 1, height: 18)
    }

    func testThePillAppearsAtTheCaretOnlyOnceATakeBegins() throws {
        let hud = HUD(), caret = try middle()
        hud.panel.alphaValue = 0.01
        let capsule = capsule(hud) { caret }
        capsule.appActivated(pid: 1)
        settle(0.05)
        XCTAssertFalse(hud.panel.isVisible, "changing apps shows nothing")

        capsule.begin(pid: 1, bundleID: "com.apple.Notes", words: { "some words" })
        hud.show(.listening(handsFree: false))
        XCTAssertFalse(hud.panel.isVisible, "it waits rather than jump")
        settle(0.15)
        XCTAssertTrue(hud.isAtCaret)
        XCTAssertTrue(hud.panel.isVisible)
        XCTAssertLessThan(hud.panel.frame.maxY, caret.minY + CaretPlacement.margin)
        XCTAssertFalse(hud.panel.canBecomeKey)
        XCTAssertFalse(hud.panel.isKeyWindow)

        capsule.end()
        hud.show(.transcribing)
        XCTAssertTrue(hud.isAtCaret, "it stays until the text lands")
        hud.show(.message(symbol: "doc", title: "Copied"))
        XCTAssertFalse(hud.isAtCaret)
        XCTAssertTrue(isAtBottom(hud))
        hud.hide()
        settle(0.6)
        XCTAssertFalse(hud.panel.isVisible)
    }

    func testWithoutACaretThePillIsAtTheBottom() throws {
        let caret = try middle()
        let cases: [(String, (HUD) -> CaretCapsule, String?)] = [
            ("no bounds", { self.capsule($0) { nil } }, "com.apple.Notes"),
            ("too slow", { self.capsule($0, delay: 0.3) { caret } }, "com.apple.Notes"),
            ("no access", { self.capsule($0, trusted: false) { caret } }, "com.apple.Notes"),
            ("a password", { self.capsule($0, secure: { true }) { caret } }, "com.apple.Notes"),
            ("a terminal", { self.capsule($0) { caret } }, "com.mitchellh.ghostty"),
            ("a password manager", { self.capsule($0) { caret } }, "com.1password.1password"),
            ("off every display", { self.capsule($0) { CGRect(x: 90_000, y: 0, width: 1, height: 18) } }, "com.apple.Notes"),
        ]
        for (name, make, app) in cases {
            let hud = HUD()
            hud.panel.alphaValue = 0.01
            let capsule = make(hud)
            capsule.begin(pid: 1, bundleID: app, words: { "secret" })
            hud.show(.listening(handsFree: false))
            settle(0.4)
            XCTAssertFalse(hud.isAtCaret, name)
            XCTAssertTrue(hud.panel.isVisible, name)
            XCTAssertTrue(isAtBottom(hud), name)
            capsule.end()
            hud.panel.orderOut(nil)
        }
    }

    func testAPasswordMidTakeSendsThePillAway() throws {
        let hud = HUD(), caret = try middle()
        hud.panel.alphaValue = 0.01
        var secure = false
        let capsule = capsule(hud, secure: { secure }) { caret }
        capsule.begin(pid: 1, bundleID: nil, words: nil)
        hud.show(.listening(handsFree: true))
        settle(0.15)
        XCTAssertTrue(hud.isAtCaret)
        secure = true
        settle(0.6)
        XCTAssertFalse(hud.isAtCaret)
        XCTAssertTrue(isAtBottom(hud))
        capsule.end()
        hud.panel.orderOut(nil)
    }

    /// Waits for the words to be on screen beside the caret.
    private func waitForWords(_ hud: HUD, _ words: String) {
        for _ in 0..<60 where hud.model.words != words { settle(0.05) }
        XCTAssertEqual(hud.model.words, words)
        XCTAssertTrue(hud.isAtCaret)
    }

    func testAPasswordFieldTakesTheWordsAwayAtOnce() throws {
        let hud = HUD(), caret = try middle()
        hud.panel.alphaValue = 0.01
        let lock = NSLock()
        var answer = CaretBounds.Answer.at(caret), asked = 0, askedSecure = 0
        let capsule = capsule(hud, answer: {
            lock.withLock {
                asked += 1
                if answer == .secure { askedSecure += 1 }
                return answer
            }
        })
        capsule.begin(pid: 1, bundleID: nil, words: { "my secret plan" })
        hud.show(.listening(handsFree: true))
        waitForWords(hud, "my secret plan")
        lock.withLock { answer = .secure }
        for _ in 0..<60 where hud.isAtCaret { settle(0.02) }
        XCTAssertFalse(hud.isAtCaret)
        XCTAssertEqual(hud.model.words, "")
        settle(0.5)
        XCTAssertEqual(lock.withLock { askedSecure }, 1, "one such answer is enough")
        XCTAssertTrue(isAtBottom(hud))
        XCTAssertEqual(hud.model.words, "")
        hud.panel.orderOut(nil)
    }

    func testSecureEntryTakesTheWordsAwayWhileTheAppOrTheModelIsSlow() throws {
        let hud = HUD(), caret = try middle()
        hud.panel.alphaValue = 0.01
        var secure = false
        let lock = NSLock()
        var slow = false
        let capsule = capsule(hud, secure: { secure }, answer: {
            if lock.withLock({ slow }) { Thread.sleep(forTimeInterval: 1.5) }
            return .at(caret)
        })
        capsule.begin(pid: 1, bundleID: nil, words: { "my secret plan" })
        hud.show(.listening(handsFree: true))
        waitForWords(hud, "my secret plan")
        lock.withLock { slow = true }
        settle(0.45)
        XCTAssertTrue(hud.isAtCaret, "the field has not answered yet")
        secure = true
        settle(0.2)
        XCTAssertFalse(hud.isAtCaret)
        XCTAssertEqual(hud.model.words, "")
        settle(1.6)
        XCTAssertFalse(hud.isAtCaret, "a late answer brings nothing back")
        XCTAssertEqual(hud.model.words, "")
        hud.panel.orderOut(nil)
    }

    /// The field is not looked at once the take is over, so nothing would notice a password field.
    func testTheWordsGoWhenTheTakeEnds() throws {
        let hud = HUD(), caret = try middle()
        hud.panel.alphaValue = 0.01
        let lock = NSLock()
        var answer = CaretBounds.Answer.at(caret), slow = false
        let capsule = capsule(hud, answer: {
            // An answer about the field as it was is on its way when the take ends.
            if lock.withLock({ slow }) { Thread.sleep(forTimeInterval: 0.4) }
            return lock.withLock { answer }
        })
        capsule.begin(pid: 1, bundleID: nil, words: { "my secret plan" })
        hud.show(.listening(handsFree: false))
        waitForWords(hud, "my secret plan")
        lock.withLock { slow = true }
        settle(0.45)
        XCTAssertEqual(hud.model.words, "my secret plan")
        capsule.end()
        XCTAssertEqual(hud.model.words, "", "at once")
        hud.show(.transcribing)
        XCTAssertTrue(hud.isAtCaret, "the pill itself stays until the text lands")
        lock.withLock { answer = .secure }
        for _ in 0..<50 {
            settle(0.02)
            XCTAssertEqual(hud.model.words, "")
        }
        hud.panel.orderOut(nil)
    }

    func testSecureEntryAfterTheTakeStillSendsThePillAway() throws {
        let hud = HUD(), caret = try middle()
        hud.panel.alphaValue = 0.01
        var secure = false
        let capsule = capsule(hud, secure: { secure }, caret: { caret })
        capsule.begin(pid: 1, bundleID: nil, words: { "my secret plan" })
        hud.show(.listening(handsFree: false))
        waitForWords(hud, "my secret plan")
        capsule.end()
        hud.show(.transcribing)
        settle(0.1)
        XCTAssertTrue(hud.isAtCaret)
        secure = true
        settle(0.2)
        XCTAssertFalse(hud.isAtCaret)
        XCTAssertEqual(hud.model.words, "")
        hud.panel.orderOut(nil)
    }

    func testNoWordsAreShownForAFieldThatCannotBeLookedAt() throws {
        let hud = HUD(), caret = try middle()
        hud.panel.alphaValue = 0.01
        let lock = NSLock()
        var asked = 0
        let capsule = capsule(hud, answer: {
            lock.withLock {
                asked += 1
                return asked == 1 ? .at(caret) : .none
            }
        })
        capsule.begin(pid: 1, bundleID: nil, words: { "my secret plan" })
        hud.show(.listening(handsFree: true))
        for _ in 0..<60 {
            settle(0.02)
            XCTAssertEqual(hud.model.words, "")
        }
        XCTAssertFalse(hud.isAtCaret)
        hud.panel.orderOut(nil)
    }

    func testAnotherAppInFrontReleasesThePill() throws {
        let hud = HUD(), caret = try middle()
        hud.panel.alphaValue = 0.01
        let capsule = capsule(hud) { caret }
        capsule.begin(pid: 1, bundleID: nil, words: nil)
        hud.show(.listening(handsFree: true))
        settle(0.15)
        capsule.appActivated(pid: 1)
        XCTAssertTrue(hud.isAtCaret)
        capsule.appActivated(pid: 2)
        XCTAssertFalse(hud.isAtCaret)
        hud.panel.orderOut(nil)
    }

    func testATakeCancelledBeforeTheAnswerShowsNothing() throws {
        let hud = HUD(), caret = try middle()
        hud.panel.alphaValue = 0.01
        let capsule = capsule(hud, delay: 0.03) { caret }
        capsule.begin(pid: 1, bundleID: nil, words: nil)
        hud.show(.listening(handsFree: false))
        capsule.end()
        hud.hide()
        settle(0.2)
        XCTAssertFalse(hud.panel.isVisible)
        XCTAssertFalse(hud.isAtCaret)
    }

    // MARK: Words

    func testOnlyTheLastWordsAreShown() {
        XCTAssertEqual(CapsuleWords.tail(" short \n text "), "short text")
        XCTAssertEqual(CapsuleWords.tail("one two three four", limit: 9), "…four")
        XCTAssertEqual(CapsuleWords.tail("one two three four", limit: 10), "…three four")
        XCTAssertEqual(CapsuleWords.tail("abcdefghij", limit: 4), "…ghij")
        XCTAssertEqual(CapsuleWords.tail(""), "")
    }

    func testOnlyTheEndOfALongTakeIsHeardAgain() {
        let segments: [(samples: [Float], sampleRate: Double)] = [
            (Array(repeating: 1, count: 1000), 100), (Array(repeating: 2, count: 300), 100), (Array(repeating: 3, count: 200), 100),
        ]
        let tail = CapsuleWords.tail(of: segments, seconds: 8)
        XCTAssertEqual(tail.map(\.samples.count), [300, 300, 200])
        XCTAssertEqual(tail.map(\.samples.first), [1, 2, 3])
        XCTAssertEqual(CapsuleWords.tail(of: segments, seconds: 1).map(\.samples.count), [100])
        XCTAssertTrue(CapsuleWords.tail(of: []).isEmpty)
    }

    // MARK: Settings

    func testTheSettingIsOnUntilItIsTurnedOff() throws {
        XCTAssertTrue(try JSONDecoder().decode(Config.self, from: Data("{}".utf8)).anchorPillAtCaret)
        XCTAssertFalse(try JSONDecoder().decode(Config.self, from: Data(#"{"anchorPillAtCaret": false}"#.utf8)).anchorPillAtCaret)
        XCTAssertTrue(try JSONDecoder().decode(Config.self, from: Data(#"{"anchorPillAtCaret": "no"}"#.utf8)).anchorPillAtCaret)
        XCTAssertEqual(MacSettingsCatalog.search("Anchor Pill at Text Caret").first?.id, "dictation-caret-pill")
        XCTAssertEqual(MacSettingsCatalog.search("caret").first?.id, "dictation-caret-pill")
    }

    // MARK: Pictures

    /// PNGs in $TMPDIR/yap-caret-previews.
    func testThePillAtTheCaretRenders() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-caret-previews")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let caret = CGRect(x: 300, y: 500, width: 1, height: 18)
        let below = try XCTUnwrap(CaretPlacement.beside(caret: caret, size: HUD.caretSize, displays: [primary]))
        let above = try XCTUnwrap(CaretPlacement.beside(
            caret: CGRect(x: 1400, y: 90, width: 1, height: 18), size: HUD.caretSize, displays: [primary]))
        XCTAssertEqual(above.edge, .trailing)
        let states: [(String, HUD.Content, CaretPlacement, String)] = [
            ("recording", .listening(handsFree: false), below, "…move the review to Thursday and"),
            ("hands-free", .listening(handsFree: true, canSwitchToMeeting: true), below, "…WWWWWWWWWWW MMMMMMMMMMM WWWWWWWWWWW"),
            ("above", .listening(handsFree: false), above, "…move the review to Thursday and"),
            ("transcribing", .transcribing, below, ""),
            ("no-words", .listening(handsFree: false), below, ""),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, content, placement, words) in states {
                let model = HUDModel()
                model.content = content
                model.placement = placement
                model.words = words
                model.waveformProvider = { [0.12, 0.28, 0.58, 0.42, 0.18, 0.72, 0.88, 0.54, 0.30] }
                let renderer = ImageRenderer(
                    content: HUDView(model: model).environment(\.colorScheme, scheme)
                        .frame(width: HUD.caretSize.width, height: HUD.caretSize.height)
                        .background(scheme == .dark ? Color(white: 0.16) : Color(white: 0.95)))
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.cgImage, name)
                XCTAssertEqual(image.width, 840)
                try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    .write(to: folder.appendingPathComponent("pill-\(name)-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }
}
