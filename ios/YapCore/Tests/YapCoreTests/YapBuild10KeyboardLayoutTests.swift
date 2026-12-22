import CoreGraphics
import XCTest
@testable import YapCore

/// Build 10: the keyboard that was zero wide.
///
/// In Build 9 the keyboard's root was laid out by constraints alone and had none for its
/// width. In the real extension that left it at its full height and no width: Voice-Only
/// showed its right half at the screen's left edge, and Native Keyboard, laid out for no
/// width, had no keys.
///
/// Two kinds of test are here. What the deck does with a width, from none to the host's,
/// is YapCore's and is run. What the controller and its views do is UIKit, which this
/// package's tests do not have: `ios/YapKeyboardTests` runs the real controller on a
/// simulator, and this file reads the sources for what that depends on.
final class YapBuild10KeyboardLayoutTests: XCTestCase {
    // MARK: - Reading the Sources

    private var ios: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // YapCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // YapCore
            .deletingLastPathComponent() // ios
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The source without its comments.
    private func code(_ source: String) -> String {
        source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// From `opening` to the brace that closes it.
    private func block(
        in code: String,
        from opening: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        guard let start = code.range(of: opening) else {
            XCTFail("\(opening) is missing", file: file, line: line)
            return ""
        }
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex {
            switch code[index] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return String(code[start.lowerBound...index]) }
            default: break
            }
            index = code.index(after: index)
        }
        XCTFail("\(opening) is never closed", file: file, line: line)
        return ""
    }

    private func count(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    /// The source files of an Xcode target, as paths under `ios`.
    private func sourcePaths(ofTarget name: String) throws -> [String] {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        let target = try XCTUnwrap(project.range(of: "/* \(name) */ = {\n\t\t\tisa = PBXNativeTarget;"), name)
        let phases = project[target.upperBound...]
        let phaseLine = try XCTUnwrap(phases.range(of: " /* Sources */,"))
        let phaseID = phases[..<phaseLine.lowerBound].suffix(24)
        let phase = try XCTUnwrap(project.range(of: "\(phaseID) /* Sources */ = {"))
        let end = try XCTUnwrap(project[phase.upperBound...].range(of: ");"))
        let names = project[phase.upperBound..<end.lowerBound].components(separatedBy: .newlines).compactMap { line -> String? in
            guard let open = line.range(of: "/* "), let close = line.range(of: " in Sources */") else { return nil }
            return String(line[open.upperBound..<close.lowerBound])
        }
        return try names.map { name in
            let marker = "name = \"\(name)\"; path = \""
            let start = try XCTUnwrap(project.range(of: marker), name)
            let rest = project[start.upperBound...]
            return String(rest[..<(try XCTUnwrap(rest.range(of: "\""))).lowerBound])
        }
    }

    // MARK: - The Deck, From No Width to the Host's

    /// The widths a keyboard is given in portrait: iPhone 16, 16 Pro and 18 Pro.
    private let hostWidths: [CGFloat] = [390, 393, 402]

    private func assertHasEveryKey(
        _ snapshot: YapKeyLayoutSnapshot, width: CGFloat, height: CGFloat,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(snapshot.isCollapsed, file: file, line: line)
        XCTAssertEqual(snapshot.size, CGSize(width: width, height: height), file: file, line: line)
        XCTAssertEqual(snapshot.accessoryBarFrame.width, width, file: file, line: line)
        XCTAssertEqual(snapshot.deckFrame.width, width, file: file, line: line)
        // Three rows of letters and the row under them.
        XCTAssertEqual(snapshot.rows.count, 4, file: file, line: line)
        XCTAssertEqual(snapshot.rows.prefix(3).map(\.count), [10, 9, 9], file: file, line: line)
        for letter in "qwertyuiopasdfghjklzxcvbnm" {
            XCTAssertNotNil(snapshot.key(typing: String(letter)), "\(letter)", file: file, line: line)
        }
        XCTAssertNotNil(snapshot.key(role: .space), file: file, line: line)
        // Edge to edge, and every keycap inside the keyboard.
        XCTAssertEqual(snapshot.keys.map(\.hitFrame.minX).min(), 0, file: file, line: line)
        XCTAssertEqual(snapshot.keys.map(\.hitFrame.maxX).max() ?? 0, width, accuracy: 0.01, file: file, line: line)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        for key in snapshot.keys {
            XCTAssertTrue(bounds.contains(key.visualFrame), "\(key.id)", file: file, line: line)
            XCTAssertGreaterThan(key.visualFrame.width, 20, "\(key.id)", file: file, line: line)
        }
    }

    func testADeckWithNoWidthHasNoKeys() {
        // What `YapKeyDeckSurfaceView` starts with, before it has been laid out.
        let unmeasured = YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: 0))
        XCTAssertTrue(unmeasured.snapshot.isCollapsed)
        XCTAssertTrue(unmeasured.snapshot.keys.isEmpty)

        // What Build 9's deck was laid out with: the keyboard's whole height and no width.
        for height: CGFloat in [257, 268] {
            let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 0, availableHeight: height))
            XCTAssertTrue(snapshot.isCollapsed, "\(height)")
            XCTAssertTrue(snapshot.keys.isEmpty, "\(height)")
            XCTAssertTrue(snapshot.rows.isEmpty, "\(height)")
            XCTAssertEqual(snapshot.size.width, 0, "\(height)")
        }
    }

    func testADeckGivenItsWidthAfterHavingNoneHasEveryKey() {
        for width in hostWidths {
            let height = YapKeyLayoutEngine.preferredHeight(availableWidth: width, isCompactLandscape: false)
            // The one arbiter the deck keeps for its whole life, as its `layoutSubviews`
            // feeds it: no width, then no width at full height, then the host's.
            var arbiter = YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: 0))
            _ = arbiter.updateLayout(YapKeyLayoutRequest(availableWidth: 0, availableHeight: height))
            XCTAssertTrue(arbiter.snapshot.isCollapsed, "\(width)")
            _ = arbiter.updateLayout(YapKeyLayoutRequest(availableWidth: width, availableHeight: height))
            assertHasEveryKey(arbiter.snapshot, width: width, height: height)
            XCTAssertEqual(arbiter.layer, .letters, "\(width)")
        }
    }

    func testADeckFollowsEveryWidthItIsGivenAfterThat() {
        var arbiter = YapTouchArbiter(layout: YapKeyLayoutRequest(availableWidth: 0))
        // A turn to landscape and back, and a narrow floating keyboard: none leaves
        // anything behind for the next.
        for width: CGFloat in [402, 320, 430, 390, 402] {
            let height = YapKeyLayoutEngine.preferredHeight(availableWidth: width, isCompactLandscape: false)
            _ = arbiter.updateLayout(YapKeyLayoutRequest(availableWidth: width, availableHeight: height))
            assertHasEveryKey(arbiter.snapshot, width: width, height: height)
        }
        // And losing its width again is losing its keys again, not keeping stale ones.
        _ = arbiter.updateLayout(YapKeyLayoutRequest(availableWidth: 0, availableHeight: 257))
        XCTAssertTrue(arbiter.snapshot.keys.isEmpty)
    }

    func testTheLettersAskForAHeightAtEveryHostWidth() {
        for width in hostWidths {
            let height = YapKeyLayoutEngine.preferredHeight(availableWidth: width, isCompactLandscape: false)
            XCTAssertGreaterThan(height, YapKeyLayoutEngine.minimumDeckHeight, "\(width)")
            // At the height asked for nothing is squeezed: the layout is the natural one.
            let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: width, availableHeight: height))
            XCTAssertEqual(snapshot.metrics.naturalHeight, height, "\(width)")
        }
    }

    func testTheKeyboardNeverAsksForTheHeightOfNoWidth() throws {
        // Before the host has laid the keyboard out its width is zero. The height asked
        // for then is that of an assumed width, and of the real one from the first layout.
        let metrics = block(in: code(try source("Shared/YapKeyboardView.swift")), from: "public enum YapKeyboardMetrics {")
        XCTAssertTrue(metrics.contains("public static let assumedWidth: CGFloat = 390"))
        XCTAssertTrue(metrics.contains("availableWidth: width > 0 ? width : assumedWidth, isCompactLandscape: compact"))

        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        let controller = block(in: keyboard, from: "final class KeyboardViewController: UIInputViewController {")
        let height = block(in: controller, from: "private var currentHeight: CGFloat {")
        XCTAssertTrue(height.contains("width: rootInputView?.bounds.width ?? 0"))
        let willLayout = block(in: controller, from: "override func viewWillLayoutSubviews() {")
        XCTAssertTrue(willLayout.contains("updateHeight(animated: false)"))
    }

    // MARK: - The Root

    func testTheRootTakesItsWidthFromTheFrameItsHostGivesIt() throws {
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        let controller = block(in: keyboard, from: "final class KeyboardViewController: UIInputViewController {")
        let loadView = block(in: controller, from: "override func loadView() {")

        // The host gives the root a frame and adds no constraints. Auto Layout reads that
        // frame only while this is on, which it is unless someone turns it off: Build 9
        // did, and the root had its height and no width.
        XCTAssertFalse(loadView.contains("translatesAutoresizingMaskIntoConstraints"))
        // Nor anywhere else, under any of the root's names: the one view in the controller
        // that is laid out by constraints is the surface, pinned to the root's four edges.
        XCTAssertEqual(count(of: "translatesAutoresizingMaskIntoConstraints", in: controller), 1)
        XCTAssertTrue(controller.contains("surface.view.translatesAutoresizingMaskIntoConstraints = false"))
        for edge in ["leading", "trailing", "top", "bottom"] {
            XCTAssertTrue(
                controller.contains("surface.view.\(edge)Anchor.constraint(equalTo: rootInputView.\(edge)Anchor)"), edge
            )
        }

        XCTAssertTrue(loadView.contains("root.autoresizingMask = [.flexibleWidth, .flexibleHeight]"))
        XCTAssertTrue(loadView.contains("root.allowsSelfSizing = true"))
        XCTAssertTrue(loadView.contains("inputView = root"))

        // Its height is the keyboard's own, one constraint just under required. It has no
        // width of its own to disagree with the host's.
        XCTAssertEqual(count(of: "rootInputView.heightAnchor.constraint(", in: controller), 1)
        XCTAssertTrue(controller.contains("height.priority = UILayoutPriority(999)"))
        XCTAssertFalse(controller.contains("rootInputView.widthAnchor"))
        XCTAssertFalse(controller.contains("root.widthAnchor"))
        XCTAssertFalse(controller.contains("view.widthAnchor.constraint(equalToConstant"))
    }

    // MARK: - The Surface

    func testTheSurfacesLayersAreItsBoundsAfterEveryLayout() throws {
        let surface = code(try source("Shared/Keyboard/YapKeyboardSurfaceController.swift"))
        let layers = block(in: surface, from: "private var layers: [UIView] {")
        XCTAssertTrue(layers.contains("[tray, hosting.view, deck, overlay]"))

        let didLoad = block(in: surface, from: "public override func viewDidLoad() {")
        let each = block(in: didLoad, from: "for layer in layers {")
        XCTAssertTrue(each.contains("fit(layer, to: view.bounds)"))
        XCTAssertTrue(each.contains("layer.autoresizingMask = [.flexibleWidth, .flexibleHeight]"))

        // And once more after each pass, whatever size the view was when they were added.
        let didLayout = block(in: surface, from: "public override func viewDidLayoutSubviews() {")
        XCTAssertTrue(didLayout.contains("super.viewDidLayoutSubviews()"))
        XCTAssertTrue(didLayout.contains("let bounds = view.bounds"))
        XCTAssertTrue(block(in: didLayout, from: "for layer in layers {").contains("fit(layer, to: bounds)"))

        // By size and center, which mean the same under any transform. A frame does not:
        // set on a layer that is scaled, it gives the layer bounds of another size, and
        // the keys are laid out for a width the keyboard does not have.
        let fit = block(in: surface, from: "private func fit(_ layer: UIView, to bounds: CGRect) {")
        XCTAssertTrue(fit.contains("layer.bounds.size = bounds.size"))
        XCTAssertTrue(fit.contains("let center = CGPoint(x: bounds.midX, y: bounds.midY)"))
        XCTAssertTrue(fit.contains("layer.center = center"))
        XCTAssertFalse(surface.contains(".frame"))
        // No constraints either: they would be more for the keyboard's height to fight.
        XCTAssertFalse(surface.contains("NSLayoutConstraint"))
        XCTAssertFalse(surface.contains("translatesAutoresizingMaskIntoConstraints"))
    }

    func testTheDeckIsLaidOutAndDrawnFromItsOwnBounds() throws {
        let deck = code(try source("Shared/Keyboard/YapKeyDeckSurfaceView.swift"))
        let request = block(in: deck, from: "private func makeRequest() -> YapKeyLayoutRequest {")
        XCTAssertTrue(request.contains("availableWidth: bounds.width,"))
        XCTAssertTrue(request.contains("availableHeight: bounds.height,"))
        let layout = block(in: deck, from: "public override func layoutSubviews() {")
        XCTAssertTrue(layout.contains("syncLayout()"))
        // Every layout is drawn, so the pass that brings the width brings the keys.
        let sync = block(in: deck, from: "private func syncLayout() {")
        XCTAssertTrue(sync.contains("arbiter.updateLayout(makeRequest())"))
        XCTAssertTrue(sync.contains("needsRender = true"))
    }

    // MARK: - Native Keyboard

    func testNativeKeyboardIsUpFromTheFirstFrameAndOnASwitch() throws {
        // Chosen in Settings → Keyboard: the session starts on the letters.
        XCTAssertTrue(YapKeyboardRuntimeSettings(preferences: YapKeyboardPreferences(defaultDeckMode: .abc)).defaultToABC)
        XCTAssertFalse(YapKeyboardRuntimeSettings(preferences: YapKeyboardPreferences(defaultDeckMode: .voice)).defaultToABC)
        let session = code(try source("Shared/Keyboard/YapKeyboardTypingSession.swift"))
        XCTAssertTrue(session.contains("self.isDeckActive = settings.defaultToABC"))

        // Chosen while the keyboard is up: only a change of mode moves the deck.
        var voice = YapKeyboardPreferences.default
        voice.defaultDeckMode = .voice
        var native = voice
        native.defaultDeckMode = .abc
        XCTAssertEqual(YapKeyboardPreferenceUpdate.resolve(from: voice, to: native).switchesToABC, true)
        XCTAssertEqual(YapKeyboardPreferenceUpdate.resolve(from: native, to: voice).switchesToABC, false)
        XCTAssertNil(YapKeyboardPreferenceUpdate.resolve(from: native, to: native).switchesToABC)

        // The deck is shown for whichever it is, and started when it is switched to.
        let surface = code(try source("Shared/Keyboard/YapKeyboardSurfaceController.swift"))
        XCTAssertTrue(block(in: surface, from: "public override func viewDidLoad() {").contains("deck.isHidden = !session.isDeckActive"))
        let activate = block(in: surface, from: "private func setDeckActive(_ isActive: Bool) {")
        let shown = try XCTUnwrap(activate.range(of: "deck.isHidden = false"))
        let started = try XCTUnwrap(activate.range(of: "deck.activate()"))
        XCTAssertLessThan(shown.lowerBound, started.lowerBound)
        XCTAssertTrue(block(in: code(try source("Shared/Keyboard/YapKeyDeckSurfaceView.swift")), from: "public func activate() {").contains("setNeedsLayout()"))
    }

    func testTheHeightFollowsTheModeWithoutWaitingForTheBar() throws {
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        let didLoad = block(in: keyboard, from: "override func viewDidLoad() {")
        XCTAssertTrue(didLoad.contains("isQwerty = typing.isDeckActive"))
        // The bar's `onLayoutChange` reports a switch only while SwiftUI is on screen.
        // The controller hears of it from the session itself as well.
        let sink = block(in: didLoad, from: "deckSink = typing.$isDeckActive")
        XCTAssertTrue(sink.contains(".receive(on: DispatchQueue.main)"))
        let follows = block(in: sink, from: "if self.isQwerty != isActive {")
        XCTAssertTrue(follows.contains("self.isQwerty = isActive"))
        XCTAssertTrue(follows.contains("self.updateHeight(animated: self.viewModel.isVisible)"))
    }

    // MARK: - The Tests That Run the Real Controller

    func testTheHostedTestsCompileTheKeyboardsOwnSources() throws {
        let script = try source("YapKeyboardTests/run-on-simulator.sh")
        let list = try XCTUnwrap(script.range(of: "sources=(\n"))
        let end = try XCTUnwrap(script[list.upperBound...].range(of: "\n)"))
        let compiled = script[list.upperBound..<end.lowerBound]
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // Exactly what the extension is built from: a source added to the keyboard and
        // not to the script would have the tests run something else.
        XCTAssertEqual(compiled.sorted(), try sourcePaths(ofTarget: "YapKeyboard").sorted())

        let tests = try source("YapKeyboardTests/YapKeyboardHostedLayoutTests.swift")
        XCTAssertTrue(script.contains("YapKeyboardTests/YapKeyboardHostedLayoutTests.swift"))
        for name in [
            "testTheRootIsTheOneInputViewAndTakesItsWidthFromTheHost",
            "testTheVoiceKeyboardFillsTheHostFromNoWidthAtAll",
            "testNativeKeyboardHasEveryKeyOnceTheHostGivesItsWidth",
            "testSwitchingModeWhileUpChangesTheKeysAndTheHeight",
            "testTheKeyboardReadsAndWritesTheStoreItIsMadeOn",
            "testALayerWithATransformIsStillTheHostsSize",
            // The control: Build 9's root, which those must be able to tell from today's.
            "testARootLaidOutByConstraintsAloneIsZeroWide"
        ] {
            XCTAssertTrue(tests.contains("func \(name)() throws {"), name)
        }
        // They are in no Xcode target, the keyboard's or the app's, and ship in neither.
        let project = try source("Yap.xcodeproj/project.pbxproj")
        XCTAssertFalse(project.contains("YapKeyboardHostedLayoutTests"))
        XCTAssertFalse(project.contains("YapKeyboardTests"))
    }

    func testTheHostedTestsKeepToAStoreOfTheirOwn() throws {
        // A process started on a simulator is given the simulator's real App Group, so
        // Yap's shared store there is the installed Yap's. The hosted tests never name it.
        let tests = code(try source("YapKeyboardTests/YapKeyboardHostedLayoutTests.swift"))
        XCTAssertFalse(tests.contains("YapSharedStore.shared"))
        XCTAssertFalse(tests.contains("KeyboardViewController()"))
        XCTAssertFalse(tests.contains("yapLog("))
        XCTAssertTrue(tests.contains("customContainerURL: folder,"))
        XCTAssertTrue(tests.contains("controller = KeyboardViewController(store: store)"))

        // The keyboard keeps to the store it is made on. Yap's is named where iOS makes
        // the keyboard, and nowhere else in the file.
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        XCTAssertFalse(keyboard.contains("YapSharedStore.shared"))
        XCTAssertFalse(keyboard.contains("yapLog("))
        XCTAssertEqual(count(of: "store = .shared", in: keyboard), 2)
        XCTAssertEqual(count(of: "KeyboardExtensionViewModel(store: .shared, diagnostics: nil)", in: keyboard), 2)
        let controller = block(in: keyboard, from: "final class KeyboardViewController: UIInputViewController {")
        for made in [
            "override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {",
            "required init?(coder: NSCoder) {"
        ] {
            let initializer = block(in: controller, from: made)
            XCTAssertTrue(initializer.contains("store = .shared"), made)
            XCTAssertTrue(initializer.contains("KeyboardExtensionViewModel(store: .shared, diagnostics: nil)"), made)
        }
        let injected = block(in: controller, from: "init(store: YapSharedStore) {")
        XCTAssertTrue(injected.contains("self.store = store"))
        XCTAssertTrue(injected.contains("diagnostics: YapDiagnosticLog(directory: store.containerURL)"))
        XCTAssertFalse(injected.contains(".shared"))
        // The photos for a recap and the learned corrections come from that store too.
        XCTAssertTrue(keyboard.contains("visualMoments: viewModel.visualMoments,"))
        XCTAssertTrue(controller.contains("let learned = store.loadLearnedCorrections()"))
        let model = block(in: keyboard, from: "final class KeyboardExtensionViewModel: ObservableObject {")
        XCTAssertTrue(block(in: model, from: "func log(_ event: String, _ fields: KeyValuePairs<String, Any?> = [:]) {").contains("(diagnostics ?? .shared).log(.keyboard, event, fields)"))

        // The script hands the tests a folder of the run's own and compares Yap's settings
        // in the App Group before the tests with after.
        let script = try source("YapKeyboardTests/run-on-simulator.sh")
        XCTAssertTrue(script.contains("SIMCTL_CHILD_YAP_KEYBOARD_TESTS_STORES=\"$work/stores\""))
        XCTAssertTrue(tests.contains("environment[\"YAP_KEYBOARD_TESTS_STORES\"]"))
        let ran = try XCTUnwrap(script.range(of: "xcrun simctl spawn \"$udid\""))
        let before = try XCTUnwrap(script.range(of: "before=\"$(app_group_settings)\""))
        let after = try XCTUnwrap(script.range(of: "after=\"$(app_group_settings)\""))
        XCTAssertLessThan(before.lowerBound, ran.lowerBound)
        XCTAssertLessThan(ran.lowerBound, after.lowerBound)
        XCTAssertTrue(script[after.upperBound...].contains("if [[ \"$after\" != \"$before\" ]]; then"))
    }

    func testThisFileIsInTheProjectsTestTarget() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        let file = "YapBuild10KeyboardLayoutTests.swift"
        XCTAssertEqual(count(of: "/* \(file) in Sources */,", in: project), 1)
        XCTAssertTrue(project.contains("path = \"YapCore/Tests/YapCoreTests/\(file)\";"))
        let reference = try XCTUnwrap(project.range(of: " /* \(file) */ = {isa = PBXFileReference;"))
        XCTAssertTrue(project[..<reference.lowerBound].suffix(24).hasPrefix("DAA1"))
        let sources = try sourcePaths(ofTarget: "YapCoreTests")
        XCTAssertTrue(sources.contains("YapCore/Tests/YapCoreTests/\(file)"))
        // The tests that need a simulator are not in it: they have a script of their own.
        XCTAssertFalse(sources.contains { $0.hasPrefix("YapKeyboardTests/") })
    }

    // MARK: - Sandbox: Show Keyboard and Hide Keyboard

    func testShowKeyboardAndHideKeyboardStayOnOneLine() throws {
        let view = block(in: code(try source("Yap/Views/KeyboardSandboxView.swift")), from: "struct KeyboardSandboxView: View {")
        let live = block(in: view, from: "private var liveSection: some View {")
        let row = block(in: live, from: "HStack(spacing: 6) {")

        // The button is as wide as its words, whatever the row offers it.
        let label = try XCTUnwrap(row.range(of: "Text(sandbox.isLiveFocused ? \"Hide Keyboard\" : \"Show Keyboard\")"))
        let styled = String(row[label.upperBound...].prefix(160))
        XCTAssertTrue(styled.contains(".fixedSize(horizontal: true, vertical: false)"))
        XCTAssertTrue(live.contains(".lineLimit(1)"))

        // The three buttons are measured before the word count, which is what gives way:
        // the words, then smaller, then the number alone. Never a button cut short.
        for identifier in ["keyboard_sandbox_live_copy", "keyboard_sandbox_live_reset", "keyboard_sandbox_live_focus"] {
            XCTAssertTrue(row.contains(".accessibilityIdentifier(\"\(identifier)\")\n                .layoutPriority(1)"), identifier)
        }
        let count = block(in: row, from: "ViewThatFits(in: .horizontal) {")
        let full = try XCTUnwrap(count.range(of: "Text(sandbox.wordCountLabel)\n"))
        let small = try XCTUnwrap(count.range(of: "Text(sandbox.wordCountLabel).font(.caption2)"))
        let bare = try XCTUnwrap(count.range(of: "Text(verbatim: \"\\(sandbox.wordCount)\")"))
        XCTAssertLessThan(full.lowerBound, small.lowerBound)
        XCTAssertLessThan(small.lowerBound, bare.lowerBound)
        // Read out in full whichever is showing.
        XCTAssertTrue(row.contains(".accessibilityLabel(sandbox.wordCountLabel)"))
        XCTAssertTrue(row.contains("Spacer(minLength: 0)\n                    .layoutPriority(-1)"))
    }
}
