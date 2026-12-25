import AppKit
import XCTest

@testable import yap_helper

/// Yap's chips and panels stay in front of the user on every Desktop and over full-screen apps,
/// also while Yap's own window is open on another Desktop, and never bring Yap to the front.
@MainActor
final class FloatingPanelSpacesTests: XCTestCase {
    private final class Panel: NSPanel {
        var fronted = 0
        var showing = true
        override var isVisible: Bool { showing }
        override func orderFrontRegardless() { fronted += 1 }
        override func makeKeyAndOrderFront(_ sender: Any?) { XCTFail("took the keyboard") }
    }

    private let workspace = NotificationCenter()
    private let app = NotificationCenter()

    private func panel(at origin: NSPoint = NSPoint(x: 60, y: 60)) -> Panel {
        let panel = Panel(
            contentRect: NSRect(origin: origin, size: NSSize(width: 80, height: 40)),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        return panel
    }

    private func switchSpace() {
        workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    // MARK: Every panel

    func testEveryFloatingPanelJoinsEverySpaceWithoutActivatingYap() {
        let hud = HUD(), meeting = MeetingHUD(), shimmer = TypingShimmerOverlay()
        let speakImage = SpeakImageOverlay(), recap = QuickRecapController(), capture = QuickCaptureController()
        let approval = CollabApprovalPanel(), nearby = NearbyAmbientToastController()
        let store = AppStore(config: Config(), state: DaemonState())
        let rewrite = SelectionRewriteCapsule(), scan = ScanToCursorController()
        let panels: [(String, NSPanel, FloatingOverlaySpaces.Role)] = [
            ("dictation pill", hud.panel, .chip),
            ("meeting chip", meeting.panel, .chip),
            ("search chip", AmbientSearchChip.makePanel(), .chip),
            ("nearby toast", nearby.makePanel(), .chip),
            ("connect prompt", approval.makePanel(store: store), .chip),
            ("typing shimmer", shimmer.panel, .card),
            ("speak an image", speakImage.ensurePanel(), .card),
            ("quick catch-up", recap.ensurePanel(), .card),
            ("quick capture", capture.ensurePanel(store: store), .card),
            ("rewrite", rewrite.panel, .chip),
            ("scan to cursor", scan.ensurePanel(), .card),
        ]
        for (name, panel, role) in panels {
            let behavior = panel.collectionBehavior
            XCTAssertTrue(behavior.contains(.canJoinAllSpaces), name)
            XCTAssertTrue(behavior.contains(.fullScreenAuxiliary), name)
            XCTAssertTrue(behavior.contains(.canJoinAllApplications), name)
            XCTAssertFalse(behavior.contains(.moveToActiveSpace), name)
            XCTAssertEqual(behavior.contains(.stationary), role == .chip, name)
            XCTAssertEqual(behavior.contains(.transient), role == .card, name)
            XCTAssertFalse(panel.hidesOnDeactivate, name)
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel), name)
            XCTAssertFalse(panel.canBecomeMain, name)
            XCTAssertEqual(panel.level, role == .chip ? .statusBar : .floating, name)
            XCTAssertEqual(panel.canHide, role == .card, name)
        }
        // A click on these leaves the keyboard where it was.
        for panel in [hud.panel, meeting.panel, shimmer.panel, nearby.makePanel(), rewrite.panel, scan.ensurePanel()] {
            XCTAssertFalse(panel.canBecomeKey)
        }
    }

    /// A new floating panel has to go through `adopt`, or it is left behind on one Desktop.
    func testNoPanelSetsItsOwnSpaceBehavior() throws {
        for (path, source) in try sources() where path != "FloatingOverlaySpaces.swift" {
            for rule in [".canJoinAllSpaces", ".fullScreenAuxiliary", ".hidesOnDeactivate"] {
                XCTAssertFalse(source.contains(rule), "\(path) sets \(rule) itself")
            }
        }
    }

    // MARK: Switching Spaces

    func testASpaceSwitchPutsAShowingPanelBackInFront() {
        let spaces = FloatingOverlaySpaces(workspaceCenter: workspace, appCenter: app)
        let chip = panel()
        var repositioned = 0
        spaces.adopt(chip, as: .chip) { repositioned += 1 }
        XCTAssertEqual(chip.fronted, 0, "adopting shows nothing")

        chip.level = .normal
        chip.collectionBehavior = []
        switchSpace()
        XCTAssertEqual(chip.fronted, 1)
        XCTAssertEqual(repositioned, 1)
        XCTAssertEqual(chip.level, .statusBar)
        XCTAssertTrue(chip.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]))

        app.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(chip.fronted, 2)
        XCTAssertEqual(repositioned, 2)
        XCTAssertFalse(NSApp?.isActive ?? false)
    }

    func testAHiddenPanelStaysHiddenOnASpaceSwitch() {
        let spaces = FloatingOverlaySpaces(workspaceCenter: workspace, appCenter: app)
        let chip = panel()
        chip.showing = false
        spaces.adopt(chip, as: .chip) { XCTFail("moved while hidden") }
        switchSpace()
        app.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(chip.fronted, 0)
        chip.showing = true
        spaces.adopt(chip, as: .chip)
        switchSpace()
        XCTAssertEqual(chip.fronted, 1, "adopted twice, raised once")
    }

    func testPanelsAreNotKeptAliveAndObserversGoAway() {
        weak var gone: Panel?
        let chip = panel()
        autoreleasepool {
            let spaces = FloatingOverlaySpaces(workspaceCenter: workspace, appCenter: app)
            spaces.adopt(chip, as: .chip)
            autoreleasepool {
                let other = panel()
                gone = other
                spaces.adopt(other, as: .card)
            }
            XCTAssertNil(gone)
            switchSpace()
            XCTAssertEqual(chip.fronted, 1)
        }
        switchSpace()
        XCTAssertEqual(chip.fronted, 1)
    }

    // MARK: Displays

    private let left = NSRect(x: 0, y: 0, width: 1440, height: 900)
    private let right = NSRect(x: 1440, y: 0, width: 1920, height: 1080)

    func testTheDisplayInUseIsTheOneUnderThePointer() {
        func pick(_ x: CGFloat, _ y: CGFloat, main: NSRect?) -> NSRect? {
            FloatingOverlaySpaces.pick(at: NSPoint(x: x, y: y), from: [left, right], main: main) { $0 }
        }
        XCTAssertEqual(pick(2000, 500, main: left), right, "not the display of the key window")
        XCTAssertEqual(pick(100, 500, main: right), left)
        XCTAssertEqual(pick(700, 900, main: right), left, "the pointer at the very top")
        XCTAssertEqual(pick(-500, 5000, main: right), right)
        XCTAssertEqual(pick(-500, 5000, main: nil), left)
        XCTAssertNil(FloatingOverlaySpaces.pick(at: .zero, from: [NSRect](), main: nil) { $0 })
    }

    func testOnlyAPanelWhoseDisplayIsGoneIsMoved() throws {
        let size = NSSize(width: 400, height: 300)
        func rescue(_ x: CGFloat, _ y: CGFloat, on screens: [NSRect]) -> NSPoint? {
            FloatingOverlaySpaces.rescuedOrigin(
                NSRect(origin: NSPoint(x: x, y: y), size: size), screenFrames: screens, visibleFrames: screens)
        }
        XCTAssertNil(rescue(2000, 300, on: [left, right]))
        XCTAssertNil(rescue(-150, 300, on: [left]), "dragged partly off the edge on purpose")
        XCTAssertEqual(rescue(2000, 300, on: [left]), NSPoint(x: 1040, y: 300))
        XCTAssertNil(rescue(2000, 300, on: []))
    }

    // MARK: Yap's window

    /// Yap launches as an accessory app (`LSUIElement`) and only switches to `.regular` while its
    /// main window is open (so it shows up in Cmd+Tab), returning to `.accessory` when closed.
    func testYapStartsAsAccessoryAndBecomesRegularOnlyForItsWindow() throws {
        let calls = try sources().flatMap { path, source in
            source.components(separatedBy: "\n").filter { $0.contains("setActivationPolicy(") }
                .map { "\(path): \($0.trimmingCharacters(in: .whitespaces))" }
        }
        XCTAssertEqual(
            calls.sorted(),
            [
                "App.swift: NSApp.setActivationPolicy(isOpen ? .regular : .accessory)",
                "main.swift: app.setActivationPolicy(.accessory)",
            ]
        )
        let build = try String(
            contentsOf: root.deletingLastPathComponent().appendingPathComponent("scripts/build-native.mjs"), encoding: .utf8)
        XCTAssertTrue(build.contains("<key>LSUIElement</key><true/>"))
    }

    func testYapsWindowComesToTheDesktopInUse() {
        let window = SettingsWindowController.makeWindow()
        XCTAssertTrue(window.collectionBehavior.contains([.moveToActiveSpace, .fullScreenNone]))
        XCTAssertFalse(window.collectionBehavior.contains(.canJoinAllSpaces))
    }

    /// With no menu bar on screen these still have to work in Yap's window.
    func testTheMenuKeepsTheStandardShortcuts() {
        let items = AppDelegate.makeMainMenu(target: nil).items.flatMap { $0.submenu?.items ?? [] }
        let expected: [(String, String)] = [
            ("x", "cut:"), ("c", "copy:"), ("v", "paste:"), ("a", "selectAll:"), ("z", "undo:"), ("Z", "redo:"),
            ("w", "performClose:"), ("m", "performMiniaturize:"), ("q", "quit"), (",", "openSettingsTab"),
        ]
        for (key, action) in expected {
            let item = items.first { $0.keyEquivalent == key }
            XCTAssertEqual(item?.action.map(NSStringFromSelector), action, key)
            XCTAssertEqual(item?.keyEquivalentModifierMask, .command, key)
        }
    }

    // MARK: Sources

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func sources() throws -> [(String, String)] {
        let folder = root.appendingPathComponent("Sources/yap-helper")
        let paths = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThan(paths.count, 100)
        return try paths.map { ($0, try String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8)) }
    }
}
