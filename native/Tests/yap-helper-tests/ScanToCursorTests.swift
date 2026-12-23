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

        /// Elements that differ, without any app to ask.
        static func field(_ number: pid_t) -> AXUIElement { AXUIElementCreateApplication(60_000 + number) }

        var environment: CaretTargetEnvironment {
            CaretTargetEnvironment(
                sessionUnlocked: { self.unlocked }, accessibilityTrusted: { self.trusted },
                secureInput: { self.secureInput }, frontmostApp: { self.front },
                focus: { _ in self.hasFocus ? (self.element, self.description) : nil },
                selection: { _ in self.selection }, selectedText: { _ in self.selectedText })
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
        XCTAssertEqual(try remember(mac).label, "Notes · replaces selection")
        mac.front?.name = " "
        mac.selection = nil
        XCTAssertEqual(try remember(mac).label, "Text field · at cursor")
    }

    func testAPasswordFieldIsNeverRemembered() {
        let changes: [(String, (Mac) -> Void)] = [
            ("its subrole", { $0.description.subrole = "AXSecureTextField" }),
            ("its role", { $0.description.role = "AXSecureTextField" }),
            ("its app's secure entry", { $0.description.secureInput = true }),
            ("secure entry anywhere", { $0.secureInput = true }),
            ("a password manager", { $0.front?.bundleID = "com.1password.1password" }),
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
        let target = try remember(mac)
        XCTAssertNil(target.refusal(mac.environment), "the selection to be replaced")
        XCTAssertNil(target.refusal(mac.environment, exactSelection: true))
        // After the first line went in, the caret is behind it.
        mac.selection = NSRange(location: 30, length: 0)
        XCTAssertNil(target.refusal(mac.environment))
        XCTAssertEqual(target.refusal(mac.environment, exactSelection: true), .selectionChanged)
    }

    // MARK: Picking a line

    private final class Hands {
        var typed: [String] = []
        var copied: [String] = []
        var attached: [String] = []
        var canType = true
    }

    private func scan(_ mac: Mac, _ hands: Hands) -> ScanToCursorController {
        ScanToCursorController(
            environment: mac.environment,
            insert: { if hands.canType { hands.typed.append($0) }; return hands.canType },
            copy: { hands.copied.append($0) })
    }

    func testALineGoesInAtTheCursor() throws {
        let mac = Mac(), hands = Hands(), scan = scan(mac, hands)
        scan.aim(at: scan.currentTarget(), live: ("Ambient", { hands.attached.append($0) }))
        XCTAssertEqual(scan.model.destination, .field("Notes · at cursor"))
        scan.model.read(["Invoice 4411", "Total 92.10"])
        let line = try XCTUnwrap(scan.model.lines.last)
        scan.pick(line)
        XCTAssertEqual(hands.typed, ["Total 92.10"])
        XCTAssertEqual(scan.model.marks[line.id], .inserted)
        XCTAssertNil(scan.model.notice)
        XCTAssertTrue(hands.copied.isEmpty && hands.attached.isEmpty)
    }

    func testALineIsCopiedWhenTheFieldIsNoLongerTheOne() throws {
        let changes: [(CaretTargetRefusal, (Mac, Hands) -> Void)] = [
            (.fieldChanged, { mac, _ in mac.element = Mac.field(2) }),
            (.appChanged, { mac, _ in mac.front?.pid = 50_002 }),
            (.secure, { mac, _ in mac.description.subrole = "AXSecureTextField" }),
            (.secure, { mac, _ in mac.secureInput = true }),
            (.unavailable, { _, hands in hands.canType = false }),
        ]
        for (refusal, change) in changes {
            let mac = Mac(), hands = Hands(), scan = scan(mac, hands)
            scan.aim(at: scan.currentTarget(), live: nil)
            scan.model.read(["A line"])
            change(mac, hands)
            scan.pick(try XCTUnwrap(scan.model.lines.first))
            XCTAssertEqual(hands.typed, [], refusal.reason)
            XCTAssertEqual(hands.copied, ["A line"], refusal.reason)
            XCTAssertEqual(scan.model.marks.values.first, .copied)
            XCTAssertEqual(scan.model.notice, "\(refusal.reason). Copied instead.")
        }
    }

    func testWithoutAFieldALineGoesToAmbientOrTheClipboard() throws {
        let mac = Mac(), hands = Hands(), scan = scan(mac, hands)
        mac.hasFocus = false
        scan.aim(at: scan.currentTarget(), live: ("Ambient", { hands.attached.append($0) }))
        XCTAssertEqual(scan.model.destination.label, "Ambient")
        scan.model.read(["A line"])
        scan.pick(try XCTUnwrap(scan.model.lines.first))
        XCTAssertEqual(hands.attached, ["A line"])
        scan.aim(at: scan.currentTarget(), live: nil)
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

    // MARK: Rewrite

    private func rewrite(
        _ mac: Mac, _ hands: Hands, answer: String?, outcome: @escaping (SelectionRewriteCapsule.Outcome) -> Void
    ) -> SelectionRewriteCapsule {
        let capsule = SelectionRewriteCapsule(
            environment: mac.environment, rewrite: { _, _ in answer }, caret: { _ in nil },
            insert: { if hands.canType { hands.typed.append($0) }; return hands.canType },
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
        settle()
        XCTAssertEqual(capsule.model.phase, .ready(" The meeting.\n"))
        XCTAssertTrue(capsule.isReady)
        XCTAssertEqual(hands.typed, [])
        XCTAssertFalse(capsule.panel.isKeyWindow)
        capsule.accept()
        XCTAssertEqual(hands.typed, [" The meeting.\n"])
        XCTAssertEqual(outcomes, [.replaced])
        XCTAssertFalse(capsule.isActive)

        capsule.begin(atCaret: true)
        settle()
        capsule.dismiss()
        capsule.accept()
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
            settle()
            change(mac)
            capsule.accept()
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
            settle()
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
