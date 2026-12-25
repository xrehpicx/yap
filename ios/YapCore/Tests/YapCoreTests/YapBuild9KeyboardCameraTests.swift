import XCTest
@testable import YapChangelog
@testable import YapCore

/// Build 9, track 1: the keyboard that no longer falls back to the system's, its two modes,
/// the locked camera, and the names of the shortcuts and controls.
///
/// The keyboard extension, the widget extension and the app are not part of this package,
/// so what is theirs is checked the way the earlier builds' tests check it: by reading the
/// source and the project file. Everything that could be put in YapCore was, and is tested
/// for what it does.
final class YapBuild9KeyboardCameraTests: XCTestCase {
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

    /// The string literals on a line, without their quotes. Interpolations stay as written.
    private func stringLiterals(in line: String) -> [String] {
        var literals: [String] = []
        var current: String?
        var escaped = false
        for character in line {
            if var open = current {
                if escaped {
                    open.append(character)
                    escaped = false
                    current = open
                } else if character == "\\" {
                    open.append(character)
                    escaped = true
                    current = open
                } else if character == "\"" {
                    literals.append(open)
                    current = nil
                } else {
                    open.append(character)
                    current = open
                }
            } else if character == "\"" {
                current = ""
            }
        }
        return literals
    }

    // MARK: - Keyboard Mode: Native Keyboard by Default

    func testNativeKeyboardIsTheDefaultAndOutOfBeta() throws {
        XCTAssertEqual(YapKeyboardDeckMode.defaultMode, .abc)
        XCTAssertEqual(YapKeyboardPreferences.default.defaultDeckMode, .abc)
        XCTAssertEqual(YapKeyboardPreferences().defaultDeckMode, .abc)
        XCTAssertTrue(YapKeyboardRuntimeSettings.default.defaultToABC)
        XCTAssertTrue(YapKeyboardRuntimeSettings(preferences: .default).defaultToABC)

        XCTAssertEqual(YapKeyboardDeckMode.voice.displayTitle, "Voice-Only")
        XCTAssertEqual(YapKeyboardDeckMode.abc.displayTitle, "Native Keyboard")
        XCTAssertFalse(YapKeyboardDeckMode.voice.isBeta)
        XCTAssertFalse(YapKeyboardDeckMode.abc.isBeta)
        XCTAssertEqual(YapKeyboardDeckMode.abc.baseTitle, "Native Keyboard")
        XCTAssertEqual(YapKeyboardDeckMode.allCases.map(\.shortTitle), ["Native", "Voice"])
        // Native Keyboard is listed first, so it is the first thing a picker offers.
        XCTAssertEqual(YapKeyboardDeckMode.allCases.first, .abc)

        // What was saved before this build still reads: the raw values did not move.
        XCTAssertEqual(YapKeyboardDeckMode(rawValue: "voice"), .voice)
        XCTAssertEqual(YapKeyboardDeckMode(rawValue: "abc"), .abc)
        let saved = try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data(#"{"defaultDeckMode":"voice"}"#.utf8))
        XCTAssertEqual(saved.defaultDeckMode, .voice)
        // A mode this build does not know, or none at all, is Native Keyboard.
        let unknown = try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data(#"{"defaultDeckMode":"swipe"}"#.utf8))
        XCTAssertEqual(unknown.defaultDeckMode, .abc)
        XCTAssertEqual(try JSONDecoder().decode(YapKeyboardPreferences.self, from: Data("{}".utf8)).defaultDeckMode, .abc)
        // "Reset Keyboard Settings" goes back to Native Keyboard.
        var voice = YapKeyboardPreferences.default
        voice.defaultDeckMode = .voice
        XCTAssertEqual(voice.resettingSettings().defaultDeckMode, .abc)
    }

    func testSettingsOffersTheTwoModesByTheirNames() throws {
        let settings = code(try source("Yap/Views/KeyboardSettingsView.swift"))
        let section = block(in: settings, from: "private var modeSection: some View {")
        XCTAssertTrue(section.contains("Picker(selection: model.keyboardBinding(\\.defaultDeckMode))"))
        XCTAssertTrue(section.contains("ForEach(YapKeyboardDeckMode.allCases) { mode in"))
        XCTAssertTrue(section.contains("Text(mode.displayTitle)"))
        XCTAssertTrue(section.contains("Text(\"Keyboard Mode\")"))
        XCTAssertTrue(section.contains("Native Keyboard is the default:"))
        XCTAssertTrue(section.contains("Voice-Only"))
        // One picker for it on the page, and it is in the page's list.
        XCTAssertEqual(count(of: "keyboardBinding(\\.defaultDeckMode)", in: settings), 1)
        let body = block(in: settings, from: "var body: some View {")
        XCTAssertTrue(body.contains("modeSection"))
    }

    func testNeitherKeyboardHasAKeyThatSwitchesToTheOther() throws {
        XCTAssertFalse(YapKeyboardDeckMode.hasInKeyboardModeToggle)

        let view = code(try source("Shared/YapKeyboardView.swift"))
        // The old toggle, by its identifier, its two labels and what it did.
        XCTAssertFalse(view.contains("yap_keyboard_mode"))
        XCTAssertFalse(view.contains("\"ABC\""))
        XCTAssertFalse(view.contains("isQwerty ? \"Voice\" : \"ABC\""))
        XCTAssertFalse(view.contains("accessibilityLabel(\"Voice\")"))
        XCTAssertFalse(view.contains("typing.isDeckActive.toggle()"))
        XCTAssertFalse(view.contains("typing.isDeckActive = "), "the bar never changes which keyboard this is")

        // The Mic key on the letters no longer sends the keyboard to the voice deck, and
        // listening no longer takes the letters away.
        let session = code(try source("Shared/Keyboard/YapKeyboardTypingSession.swift"))
        let micTapped = block(in: session, from: "func micTapped() {")
        XCTAssertFalse(micTapped.contains("isDeckActive"))
        XCTAssertTrue(micTapped.contains("onMicTap?()"))
        // Only Settings moves it: the one assignment is in `apply(_:replacing:)`.
        XCTAssertEqual(count(of: "isDeckActive = ", in: session), 2)
        XCTAssertTrue(session.contains("self.isDeckActive = settings.defaultToABC"))
        let apply = block(in: session, from: "public func apply(_ preferences: YapKeyboardPreferences, replacing previous: YapKeyboardPreferences?) {")
        XCTAssertTrue(apply.contains("isDeckActive = showsLetters"))

        // The extension has none either.
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        XCTAssertFalse(keyboard.contains("isDeckActive = "))
        XCTAssertFalse(keyboard.contains("isDeckActive.toggle()"))
    }

    // MARK: - Root Cause 2: A nil documentIdentifier Is Not Fatal

    /// A text document proxy as iOS hands it over before the app in front has connected:
    /// it answers the selector, with nil.
    private final class EarlyProxy: NSObject {
        @objc var documentIdentifier: NSUUID? { nil }
    }

    private final class ConnectedProxy: NSObject {
        let stored: NSUUID
        init(_ uuid: UUID) { stored = uuid as NSUUID }
        @objc var documentIdentifier: NSUUID? { stored }
    }

    /// Something that answers the selector with an object that is not a UUID.
    private final class OddProxy: NSObject {
        @objc var documentIdentifier: NSString? { "not-a-uuid" }
    }

    private final class SwiftOnly {}

    func testANilDocumentIdentifierReadsAsNoDocument() {
        // The case that ended the keyboard: Objective-C returns nil for a property Swift
        // imports as non-optional.
        XCTAssertNil(YapSafeDocumentIdentifier.read(from: EarlyProxy()))
        XCTAssertNil(YapSafeDocumentIdentifier.readString(from: EarlyProxy()))

        let uuid = UUID()
        XCTAssertEqual(YapSafeDocumentIdentifier.read(from: ConnectedProxy(uuid)), uuid)
        XCTAssertEqual(YapSafeDocumentIdentifier.readString(from: ConnectedProxy(uuid)), uuid.uuidString)

        // No proxy, one that has no such property, one that is no Objective-C object, and
        // one that answers with something else: none of them is a document, none traps.
        XCTAssertNil(YapSafeDocumentIdentifier.read(from: nil))
        XCTAssertNil(YapSafeDocumentIdentifier.read(from: NSObject()))
        XCTAssertNil(YapSafeDocumentIdentifier.read(from: SwiftOnly()))
        XCTAssertNil(YapSafeDocumentIdentifier.read(from: OddProxy()))
        XCTAssertEqual(YapSafeDocumentIdentifier.selectorName, "documentIdentifier")

        // An anchor made from "no document" is an anchor with no document, as before.
        let anchor = YapDocumentAnchor(
            documentID: YapSafeDocumentIdentifier.read(from: EarlyProxy()), contextBeforeInput: "Hello"
        )
        XCTAssertNil(anchor.documentID)
    }

    func testTheKeyboardNeverReadsTheIdentifierThroughTheSwiftProperty() throws {
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        // Both places that need it go through the checked reader.
        XCTAssertTrue(keyboard.contains("var documentIdentifier: String? { YapSafeDocumentIdentifier.readString(from: proxy) }"))
        XCTAssertTrue(keyboard.contains("documentID: YapSafeDocumentIdentifier.read(from: proxy),"))
        // And nothing reaches for the imported property: every `.documentIdentifier` left
        // is the bridge's own optional string.
        XCTAssertFalse(keyboard.contains("proxy.documentIdentifier"))
        XCTAssertFalse(keyboard.contains("textDocumentProxy.documentIdentifier"))
        XCTAssertFalse(keyboard.contains(".documentIdentifier.uuidString"))
        for file in try sharedKeyboardFiles() {
            let text = code(try source(file))
            XCTAssertFalse(text.contains("textDocumentProxy"), "\(file) reads the proxy itself")
        }
    }

    func testNothingIsAskedOfTheTextFieldBeforeTheKeyboardIsAboutToAppear() throws {
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        let didLoad = block(in: keyboard, from: "override func viewDidLoad() {")

        // `viewDidLoad` builds closures that read the proxy later; it calls none of them.
        // What it runs itself asks for no field and no input-mode key.
        XCTAssertFalse(didLoad.contains("currentField()"))
        XCTAssertFalse(didLoad.contains("viewModel.needsInputModeSwitchKey = needsInputModeSwitchKey"))
        XCTAssertTrue(didLoad.contains("field: YapKeyboardFieldContext(showsGlobe: true),"))
        XCTAssertTrue(didLoad.contains("deferInitialSessionSync: true"))
        XCTAssertTrue(didLoad.contains("let documentBridge = YapDocumentProxyBridge(controller: self)"))

        // The bridge answers "no field" until it is attached, and it is attached as the
        // keyboard is about to appear, before the session starts on the field.
        let bridge = block(in: keyboard, from: "final class YapDocumentProxyBridge: YapTextInputBridge {")
        XCTAssertTrue(bridge.contains("private(set) var isAttached = false"))
        let proxy = block(in: bridge, from: "private var proxy: UITextDocumentProxy? {")
        XCTAssertTrue(proxy.contains("guard isAttached else { return nil }"))
        let willAppear = block(in: keyboard, from: "override func viewWillAppear(_ animated: Bool) {")
        let attach = try XCTUnwrap(willAppear.range(of: "documentBridge?.attach()"))
        let begin = try XCTUnwrap(willAppear.range(of: "typing?.begin(field: currentField())"))
        XCTAssertLessThan(attach.lowerBound, begin.lowerBound)

        // Timing a send asks the field how much is in it and what it is for. It is connected
        // here, before the view model can start timing one, and nowhere earlier.
        let connect = try XCTUnwrap(willAppear.range(of: "connectSendTiming()"))
        let appear = try XCTUnwrap(willAppear.range(of: "viewModel.keyboardWillAppear()"))
        XCTAssertLessThan(connect.lowerBound, appear.lowerBound)
        XCTAssertEqual(keyboard.components(separatedBy: "connectSendTiming()").count - 1, 2)
        let timing = block(in: keyboard, from: "private func connectSendTiming() {")
        for closure in ["currentFieldExtent", "isSensitiveField", "fieldSensitivity"] {
            XCTAssertTrue(timing.contains("viewModel.\(closure) = { [weak self] in"), closure)
            XCTAssertFalse(didLoad.contains("viewModel.\(closure) ="), closure)
        }
        XCTAssertTrue(willAppear.contains("viewModel.needsInputModeSwitchKey = needsInputModeSwitchKey"))

        // The session takes the flag and skips its one read of the field.
        let session = code(try source("Shared/Keyboard/YapKeyboardTypingSession.swift"))
        XCTAssertTrue(session.contains("deferInitialSessionSync: Bool = false"))
        XCTAssertTrue(session.contains("self.lastDocumentID = deferInitialSessionSync ? nil : bridge.documentIdentifier"))
    }

    // MARK: - Root Cause 1: loadView

    func testTheKeyboardsRootIsMadeInLoadViewAfterSuper() throws {
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        let controller = block(in: keyboard, from: "final class KeyboardViewController: UIInputViewController {")

        // Not in a property initializer, which runs before UIKit has set the controller up.
        XCTAssertTrue(controller.contains("private var rootInputView: YapAudibleInputView?"))
        XCTAssertFalse(controller.contains("private let rootInputView"))
        XCTAssertFalse(controller.contains("rootInputView: YapAudibleInputView = {"))
        XCTAssertEqual(count(of: "YapAudibleInputView(frame:", in: keyboard), 1)

        let loadView = block(in: controller, from: "override func loadView() {")
        let callsSuper = try XCTUnwrap(loadView.range(of: "super.loadView()"))
        let makesRoot = try XCTUnwrap(loadView.range(of: "YapAudibleInputView(frame: .zero, inputViewStyle: .keyboard)"))
        let assigns = try XCTUnwrap(loadView.range(of: "inputView = root"))
        XCTAssertLessThan(callsSuper.lowerBound, makesRoot.lowerBound)
        XCTAssertLessThan(makesRoot.lowerBound, assigns.lowerBound)
        // It sizes itself, and its width is its host's: the frame the host gives it, which
        // Auto Layout reads only while the root's autoresizing mask is still translated
        // into constraints. Build 9 turned that off here and shipped a keyboard zero wide
        // (`YapBuild10KeyboardLayoutTests`, and `ios/YapKeyboardTests` for the real thing).
        XCTAssertFalse(loadView.contains("translatesAutoresizingMaskIntoConstraints"))
        XCTAssertFalse(controller.contains("root.translatesAutoresizingMaskIntoConstraints = false"))
        XCTAssertFalse(controller.contains("rootInputView.translatesAutoresizingMaskIntoConstraints = false"))
        XCTAssertTrue(loadView.contains("root.autoresizingMask = [.flexibleWidth, .flexibleHeight]"))
        XCTAssertTrue(loadView.contains("root.allowsSelfSizing = true"))
        // `view` is not assigned by hand: `inputView` moves it.
        XCTAssertFalse(loadView.contains("view = rootInputView"))
        XCTAssertFalse(loadView.contains("\n        view = "))

        // The height is still one constraint just under required, on that root.
        let didLoad = block(in: controller, from: "override func viewDidLoad() {")
        XCTAssertTrue(didLoad.contains("guard let rootInputView else { return }"))
        XCTAssertTrue(didLoad.contains("let height = rootInputView.heightAnchor.constraint(equalToConstant: currentHeight)"))
        XCTAssertTrue(didLoad.contains("height.priority = UILayoutPriority(999)"))
        XCTAssertTrue(didLoad.contains("surface.view.translatesAutoresizingMaskIntoConstraints = false"))
    }

    // MARK: - Root Cause 3: Nothing Is Published From Inside a Layout Pass

    func testMeasurementsTakenDuringLayoutArePublishedOnTheNextTurn() throws {
        let session = code(try source("Shared/Keyboard/YapKeyboardTypingSession.swift"))
        let measured = block(in: session, from: "func surfaceDidLayout(barHeight: CGFloat, width: CGFloat) {")
        // Unchanged: nothing is scheduled at all.
        XCTAssertTrue(measured.contains("guard self.barHeight != barHeight || surfaceWidth != width else {"))
        XCTAssertTrue(measured.contains("DispatchQueue.main.async { [weak self] in"))
        // The assignments are inside the async block, not before it.
        let async = try XCTUnwrap(measured.range(of: "DispatchQueue.main.async"))
        let direct = String(measured[..<async.lowerBound])
        XCTAssertFalse(direct.contains("self.barHeight = "))
        XCTAssertFalse(direct.contains("surfaceWidth = "))
        let later = String(measured[async.upperBound...])
        XCTAssertTrue(later.contains("if self.barHeight != measured.barHeight { self.barHeight = measured.barHeight }"))
        XCTAssertTrue(later.contains("if self.surfaceWidth != measured.width { self.surfaceWidth = measured.width }"))
        // One hop per burst of layouts.
        XCTAssertTrue(measured.contains("guard !surfacePublishScheduled else { return }"))

        // The deck still reports from `layoutSubviews`, through that one door.
        let deck = code(try source("Shared/Keyboard/YapKeyDeckSurfaceView.swift"))
        let sync = block(in: deck, from: "private func syncLayout() {")
        XCTAssertTrue(sync.contains("session.surfaceDidLayout(barHeight: snapshot.accessoryBarFrame.height, width: snapshot.size.width)"))

        // And the controller's own layout callback publishes nothing in line.
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        let updateHeight = block(in: keyboard, from: "private func updateHeight(animated: Bool) {")
        XCTAssertFalse(updateHeight.contains("viewModel.isCompact = "))
        XCTAssertTrue(updateHeight.contains("publishCompact(isCompactHeight)"))
        let publish = block(in: keyboard, from: "private func publishCompact(_ compact: Bool) {")
        XCTAssertTrue(publish.contains("guard viewModel.isCompact != compact || pendingCompact != nil else { return }"))
        let hop = try XCTUnwrap(publish.range(of: "DispatchQueue.main.async"))
        XCTAssertFalse(String(publish[..<hop.lowerBound]).contains("viewModel.isCompact = "))
        XCTAssertTrue(String(publish[hop.upperBound...]).contains("self.viewModel.isCompact = compact"))
        let layout = block(in: keyboard, from: "override func viewWillLayoutSubviews() {")
        XCTAssertTrue(layout.contains("updateHeight(animated: false)"))
    }

    // MARK: - Root Cause 4: A Light Start

    /// On a fresh install no keyboard preferences are saved, and "Auto-Listen on Keyboard
    /// Open" is taken from `YapSettings`. The keyboard has just decoded those: it hands
    /// them over, and they are not decoded from disk a second time.
    func testAFreshInstallTakesAutoListenFromTheSettingsItWasHanded() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild9Keyboard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = "com.yap.tests.build9.keyboard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        }
        let store = YapSharedStore(customContainerURL: directory, customDefaults: defaults, enableDarwinNotifications: false)

        // On disk it is off. What is handed over says on, and is what is used: the disk
        // was not read for it.
        var onDisk = YapSettings()
        onDisk.autoListenOnKeyboardAppear = false
        store.saveSettings(onDisk)
        var handed = YapSettings()
        handed.autoListenOnKeyboardAppear = true
        XCTAssertTrue(store.loadKeyboardPreferences(fallbackSettings: handed).autoListenOnKeyboardOpen)
        // The other way round as well.
        onDisk.autoListenOnKeyboardAppear = true
        store.saveSettings(onDisk)
        handed.autoListenOnKeyboardAppear = false
        XCTAssertFalse(store.loadKeyboardPreferences(fallbackSettings: handed).autoListenOnKeyboardOpen)
        // Everything else is the defaults, as without the settings.
        var expected = YapKeyboardPreferences.default
        expected.autoListenOnKeyboardOpen = false
        XCTAssertEqual(store.loadKeyboardPreferences(fallbackSettings: handed), expected)

        // With nothing handed over the settings are read, as before.
        XCTAssertTrue(store.loadKeyboardPreferences().autoListenOnKeyboardOpen)
        XCTAssertTrue(store.loadKeyboardPreferences(fallbackSettings: nil).autoListenOnKeyboardOpen)

        // Once preferences are saved they are the answer, whatever is handed over.
        var saved = YapKeyboardPreferences.default
        saved.autoListenOnKeyboardOpen = true
        saved.keyboardClicks = false
        XCTAssertTrue(store.saveKeyboardPreferences(saved))
        XCTAssertEqual(store.loadKeyboardPreferences(fallbackSettings: handed), saved)

        // One read of the settings in the fallback, and only when none were handed over.
        let store_ = code(try source("YapCore/Sources/YapCore/YapSharedStore+KeyboardPreferences.swift"))
        let load = block(
            in: store_, from: "func loadKeyboardPreferences(fallbackSettings: YapSettings? = nil) -> YapKeyboardPreferences {"
        )
        XCTAssertEqual(count(of: "loadSettings()", in: load), 1)
        XCTAssertTrue(load.contains("(fallbackSettings ?? loadSettings()).autoListenOnKeyboardAppear"))
        let stored = try XCTUnwrap(load.range(of: "if let stored { return stored }"))
        let fallback = try XCTUnwrap(load.range(of: "fallbackSettings ?? loadSettings()"))
        XCTAssertLessThan(stored.lowerBound, fallback.lowerBound)
    }

    func testTheKeyboardReadsItsStoreOnceAndTheTranscriptOnlyForCatchUp() throws {
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        let model = block(in: keyboard, from: "final class KeyboardExtensionViewModel: ObservableObject {")

        // The view model is built without the transcript.
        let initializer = block(in: model, from: "init(store: YapSharedStore, diagnostics: YapDiagnosticLog?) {")
        XCTAssertFalse(initializer.contains("loadTurns"))
        // The settings are decoded once, and handed on to the preferences, which need one
        // of them when none of their own were saved yet.
        XCTAssertEqual(count(of: "store.loadSettings()", in: initializer), 1)
        XCTAssertTrue(initializer.contains("let loadedSettings = store.loadSettings()\n        self.settings = loadedSettings"))
        XCTAssertTrue(initializer.contains(
            "self.keyboardPreferences = store.loadKeyboardPreferences(fallbackSettings: loadedSettings)"
        ))
        XCTAssertTrue(model.contains("@Published private(set) var turns: [YapTranscriptTurn] = []"))

        // Appearing does not decode again what was decoded a moment ago, and never the turns.
        let appear = block(in: model, from: "func keyboardWillAppear() {")
        XCTAssertFalse(appear.contains("loadTurns"))
        XCTAssertFalse(appear.contains("store.loadSettings()"))
        XCTAssertTrue(appear.contains("reloadSettings(minimumInterval: Self.launchFreshness)"))
        XCTAssertTrue(appear.contains("reloadKeyboardPreferences(minimumInterval: Self.launchFreshness)"))

        // The transcript is read on a utility queue, when Catch-Up is opened.
        XCTAssertEqual(count(of: "store.loadTurns()", in: model), 1)
        let reload = block(in: model, from: "private func reloadTurns() {")
        XCTAssertTrue(reload.contains("guard wantsTurns, hasFullAccess, knowsPrivacyLock else { return }"))
        XCTAssertTrue(reload.contains("DispatchQueue.global(qos: .utility).async"))
        let wanted = block(in: model, from: "func loadTurnsIfNeeded() {")
        XCTAssertTrue(wanted.contains("wantsTurns = true"))
        XCTAssertTrue(keyboard.contains("onCatchUpOpen: { [weak self] in self?.viewModel.loadTurnsIfNeeded() },"))
        let view = code(try source("Shared/YapKeyboardView.swift"))
        let toggle = block(in: view, from: "private func toggleDrawer(_ target: Drawer) {")
        XCTAssertTrue(toggle.contains("actions.onCatchUpOpen?()"))
        // It goes again with the keyboard, and on a memory warning.
        XCTAssertTrue(block(in: model, from: "func keyboardDidDisappear() {").contains("if !turns.isEmpty { turns = [] }"))
        XCTAssertTrue(block(in: model, from: "func releaseMemory() {").contains("if !turns.isEmpty { turns = [] }"))
        XCTAssertTrue(block(in: keyboard, from: "override func didReceiveMemoryWarning() {").contains("viewModel.releaseMemory()"))
    }

    func testTheSpellCheckerAndLexiconAreOnlyForTheLetterKeys() throws {
        // The system's lexicon is asked for on Native Keyboard only.
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        let lexicons = block(in: keyboard, from: "private func loadLexicons() {")
        let guardLine = try XCTUnwrap(lexicons.range(of: "guard typing?.isDeckActive == true, !lexiconsLoaded else { return }"))
        let request = try XCTUnwrap(lexicons.range(of: "requestSupplementaryLexicon"))
        XCTAssertLessThan(guardLine.lowerBound, request.lowerBound)
        XCTAssertEqual(count(of: "requestSupplementaryLexicon", in: keyboard), 1)

        // The spell checker is switched off for the voice-only keyboard before a word is
        // ever asked of it, and let go when the letters are put away.
        let session = code(try source("Shared/Keyboard/YapKeyboardTypingSession.swift"))
        XCTAssertTrue(session.contains("checker.isEnabled = settings.defaultToABC"))
        let sync = block(in: session, from: "private func syncSpellChecker() {")
        XCTAssertTrue(sync.contains("checker.isEnabled = isDeckActive"))
        XCTAssertTrue(sync.contains("checker.releaseChecker()"))
        let adapter = code(try source("Shared/Keyboard/YapUITextCheckerAdapter.swift"))
        // One place makes a `UITextChecker`, and it is behind the switch.
        XCTAssertEqual(count(of: "UITextChecker()", in: adapter), 1)
        let withChecker = block(in: adapter, from: "private func withChecker<T>(")
        let enabled = try XCTUnwrap(withChecker.range(of: "guard isEnabled else { return nil }"))
        let made = try XCTUnwrap(withChecker.range(of: "UITextChecker()"))
        XCTAssertLessThan(enabled.lowerBound, made.lowerBound)
    }

    func testCalloutsAreNeverGlassInsideTheKeyboardExtension() throws {
        let overlay = code(try source("Shared/Keyboard/YapCalloutOverlayView.swift"))
        XCTAssertTrue(overlay.contains("static let allowsGlass = !YapKeyboardHost.isAppExtension"))
        let apply = block(in: overlay, from: "func apply(_ palette: YapKeyboardSurfacePalette, cornerRadius: CGFloat, displayScale: CGFloat) {")
        XCTAssertTrue(apply.contains("let wantsGlass = palette.usesGlassPlates && Self.allowsGlass"))
        XCTAssertTrue(apply.contains("if wantsGlass, #available(iOS 26.0, *) {"))
        // The effect is made in that one place, under that one condition.
        XCTAssertEqual(count(of: "UIGlassEffect()", in: overlay), 1)
        for file in try sharedKeyboardFiles() where !file.hasSuffix("YapCalloutOverlayView.swift") {
            XCTAssertFalse(code(try source(file)).contains("UIGlassEffect"), file)
        }
        XCTAssertFalse(code(try source("YapKeyboard/KeyboardViewController.swift")).contains("UIGlassEffect"))
        XCTAssertFalse(code(try source("Shared/YapKeyboardView.swift")).contains("UIGlassEffect"))
        let palette = code(try source("Shared/Keyboard/YapKeyboardSurfacePalette.swift"))
        XCTAssertTrue(palette.contains("public static let isAppExtension: Bool = Bundle.main.bundleURL.pathExtension == \"appex\""))
    }

    // MARK: - The Mic Key: Warm, Cold, Live

    func testTheMicKeyLooksDifferentWarmColdAndLive() {
        let warm = YapKeyboardVoicePhase.ready.micKey
        let cold = YapKeyboardVoicePhase.needsWake.micKey
        let live = YapKeyboardVoicePhase.listening(hold: true).micKey

        // Warm: a plain microphone. Hold it and talk.
        XCTAssertEqual(warm.symbolName, "mic.fill")
        XCTAssertEqual(warm.emphasis, .plain)
        XCTAssertFalse(warm.isAccentFilled)
        XCTAssertFalse(warm.showsAttentionDot)

        // Cold: not a microphone at all. An arrow out of the app, with a dot: one tap
        // opens Yap.
        XCTAssertEqual(cold.symbolName, "arrow.up.forward.app.fill")
        XCTAssertEqual(cold.emphasis, .attention)
        XCTAssertTrue(cold.showsAttentionDot)
        XCTAssertFalse(cold.isAccentFilled)
        XCTAssertNotEqual(cold.symbolName, warm.symbolName)
        XCTAssertEqual(cold.accessibilityLabel, "Open Yap to wake the microphone")

        // Live: on the accent, whichever way it was started. Hands-free it is the one thing that
        // finishes, and says so. Held, letting go does.
        let handsFree = YapKeyboardVoicePhase.listening(hold: false).micKey
        XCTAssertEqual(YapKeyboardVoicePhase.listening(hold: true).micKey.symbolName, "waveform")
        XCTAssertEqual(handsFree.symbolName, "stop.fill")
        XCTAssertTrue(live.isAccentFilled)
        XCTAssertTrue(handsFree.isAccentFilled)
        XCTAssertEqual(handsFree.accessibilityLabel, live.accessibilityLabel)

        // The three are told apart by the symbol alone, and only one is ever filled.
        XCTAssertEqual(Set([warm.symbolName, cold.symbolName, live.symbolName]).count, 3)
        let all: [YapKeyboardVoicePhase] = [
            .ready, .needsWake, .connecting, .listening(hold: true), .listening(hold: false), .processing, .needsFullAccess
        ]
        XCTAssertEqual(all.filter { $0.micKey.isAccentFilled }, [.listening(hold: true), .listening(hold: false)])
        // Busy states fade and do nothing.
        XCTAssertEqual(YapKeyboardVoicePhase.connecting.micKey.emphasis, .dimmed)
        XCTAssertEqual(YapKeyboardVoicePhase.processing.micKey.emphasis, .dimmed)
        XCTAssertEqual(YapKeyboardVoicePhase.needsFullAccess.micKey.symbolName, "lock.fill")
        for phase in all {
            XCTAssertFalse(phase.micKey.accessibilityLabel.isEmpty)
            XCTAssertFalse(phase.micKey.symbolName.isEmpty)
        }
    }

    func testTheStatusPillNamesEveryState() {
        XCTAssertEqual(YapKeyboardVoicePhase.ready.statusTitle, "Bridge Ready")
        XCTAssertEqual(YapKeyboardVoicePhase.needsWake.statusTitle, "Tap to Wake")
        XCTAssertEqual(YapKeyboardVoicePhase.listening(hold: true).statusTitle, "Listening")
        XCTAssertEqual(YapKeyboardVoicePhase.listening(hold: false).statusTitle, "Listening")
        XCTAssertEqual(YapKeyboardVoicePhase.processing.statusTitle, "Processing")
        XCTAssertEqual(YapKeyboardVoicePhase.needsFullAccess.statusTitle, "Full Access")
        XCTAssertEqual(YapKeyboardVoicePhase.connecting.statusTitle, "Starting")
        // The accent is for the live microphone and nothing else.
        XCTAssertTrue(YapKeyboardVoicePhase.listening(hold: true).statusIsLive)
        XCTAssertFalse(YapKeyboardVoicePhase.ready.statusIsLive)
        XCTAssertFalse(YapKeyboardVoicePhase.needsWake.statusIsLive)
        XCTAssertFalse(YapKeyboardVoicePhase.processing.statusIsLive)
        XCTAssertTrue(YapKeyboardVoicePhase.connecting.isCapturing)
        XCTAssertTrue(YapKeyboardVoicePhase.listening(hold: false).isCapturing)
        XCTAssertFalse(YapKeyboardVoicePhase.processing.isCapturing)
    }

    func testThePhaseReachesTheMicKeycapAndThePad() throws {
        // The renderer is told the phase and draws the Mic key for it.
        let renderer = code(try source("Shared/Keyboard/YapKeycapRenderer.swift"))
        let state = block(in: renderer, from: "struct YapKeycapRenderState {")
        XCTAssertTrue(state.contains("var voicePhase: YapKeyboardVoicePhase = .ready"))
        let configure = block(in: renderer, from: "private func configure(")
        XCTAssertTrue(configure.contains("let mic: YapMicKeyAppearance? = key.role == .mic ? state.voicePhase.micKey : nil"))
        XCTAssertTrue(configure.contains("case .mic where mic?.isAccentFilled == true:"))
        XCTAssertTrue(configure.contains("slot.fill = YapKeyboardVoiceAccent.fill"))
        XCTAssertTrue(configure.contains("if let mic, mic.showsAttentionDot {"))
        XCTAssertTrue(configure.contains("returnKeyType: snapshot.returnKey.type, voicePhase: state.voicePhase"))
        let palette = code(try source("Shared/Keyboard/YapKeyboardSurfacePalette.swift"))
        XCTAssertTrue(palette.contains("case .mic: return voicePhase.micKey.symbolName"))
        XCTAssertFalse(palette.contains("case .mic: return \"mic.fill\""))

        // The deck redraws when the phase changes, and hands it to the renderer.
        let deck = code(try source("Shared/Keyboard/YapKeyDeckSurfaceView.swift"))
        XCTAssertTrue(deck.contains("session.onVoicePhaseChange = { [weak self] in self?.voicePhaseDidChange() }"))
        XCTAssertEqual(count(of: "voicePhase: session.voicePhase", in: deck), 2)
        XCTAssertTrue(block(in: deck, from: "private struct DrawnState: Equatable {").contains("var voicePhase: YapKeyboardVoicePhase"))
        XCTAssertTrue(deck.contains("? session.voicePhase.micKey.accessibilityLabel"))

        // The extension feeds it from its view model; the bar feeds it for the sandbox.
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        XCTAssertTrue(keyboard.contains("typing.voicePhase = viewModel.phase"))
        XCTAssertTrue(keyboard.contains(".sink { [weak typing] phase in typing?.voicePhase = phase }"))
        let view = code(try source("Shared/YapKeyboardView.swift"))
        XCTAssertTrue(view.contains("typing.voicePhase = newPhase"))

        // The voice-only pad shows the same symbol and the same dot.
        let pad = block(in: view, from: "private var padContent: some View {")
        XCTAssertEqual(count(of: "symbol: phase.micKey.symbolName,", in: pad), 3)
        XCTAssertTrue(pad.contains("title: \"Open Yap to Wake Mic\","))
        XCTAssertTrue(pad.contains("caption: \"Hold to Talk  ·  Tap for Hands-Free\""))
    }

    // MARK: - Push-to-Talk on the Letter Keyboard

    func testWhatATapAHoldAndALiftDoInEachPhase() {
        typealias Gesture = YapMicKeyGesture
        // Warm: a tap is hands-free, a hold is push-to-talk.
        XCTAssertEqual(Gesture.tap(in: .ready), .startHandsFree)
        XCTAssertEqual(Gesture.holdBegan(in: .ready), .startHold)
        // Cold: either one opens Yap. There is nothing to hold for yet.
        XCTAssertEqual(Gesture.tap(in: .needsWake), .wakeHost)
        XCTAssertEqual(Gesture.holdBegan(in: .needsWake), .wakeHost)
        // Listening: a tap, or a press on a hands-free dictation, finishes it.
        XCTAssertEqual(Gesture.tap(in: .listening(hold: false)), .finish)
        XCTAssertEqual(Gesture.holdBegan(in: .listening(hold: false)), .finish)
        XCTAssertEqual(Gesture.tap(in: .connecting), .cancel)
        XCTAssertEqual(Gesture.tap(in: .processing), .none)
        XCTAssertEqual(Gesture.holdBegan(in: .processing), .none)
        XCTAssertEqual(Gesture.holdBegan(in: .connecting), .none)
        XCTAssertEqual(Gesture.tap(in: .needsFullAccess), .openSettings)
        XCTAssertEqual(Gesture.holdBegan(in: .needsFullAccess), .openSettings)

        // Letting go inserts what a hold started: listening, or still starting.
        XCTAssertEqual(Gesture.holdEnded(in: .listening(hold: true), startedByHold: true), .finish)
        XCTAssertEqual(Gesture.holdEnded(in: .connecting, startedByHold: true), .finish)
        // A hands-free dictation is not ended by a finger that happens to lift.
        XCTAssertEqual(Gesture.holdEnded(in: .listening(hold: false), startedByHold: false), .none)
        // Nor is anything started by a lift.
        XCTAssertEqual(Gesture.holdEnded(in: .ready, startedByHold: true), .none)
        XCTAssertEqual(Gesture.holdEnded(in: .needsWake, startedByHold: false), .none)
        XCTAssertEqual(Gesture.holdEnded(in: .processing, startedByHold: true), .none)

        // The whole of a push-to-talk, start to finish.
        var phase = YapKeyboardVoicePhase.ready
        XCTAssertEqual(Gesture.holdBegan(in: phase), .startHold)
        phase = .connecting
        phase = .listening(hold: true)
        XCTAssertEqual(Gesture.holdEnded(in: phase, startedByHold: true), .finish)
        phase = .processing
        XCTAssertEqual(Gesture.tap(in: phase), .none)
    }

    private func micScript() -> YapTouchScript {
        YapTouchScript(YapKeyLayoutRequest(availableWidth: 390, showsMic: true))
    }

    func testHoldingMicStartsPushToTalkAndLiftingEndsIt() {
        var script = micScript()
        XCTAssertNotNil(script.snapshot.key(.mic), "the letter keyboard carries a Mic key")
        XCTAssertEqual(YapTouchArbiter.micHoldDelay, YapBridgeTiming.holdThreshold)

        let landed = script.down(1, key: .mic, time: 10)
        XCTAssertTrue(landed.contains(.highlight(touchID: 1, key: .mic)))
        XCTAssertFalse(landed.contains(.micHoldBegan(touchID: 1)))
        // The arbiter asks to be woken when the hold is due.
        XCTAssertEqual(script.arbiter.nextDeadline, 10 + YapTouchArbiter.micHoldDelay)

        // Not yet.
        XCTAssertEqual(script.tick(10 + YapTouchArbiter.micHoldDelay - 0.01), [])
        // Now: push-to-talk begins, once, and the key stays pressed.
        let began = script.tick(10 + YapTouchArbiter.micHoldDelay)
        XCTAssertEqual(began, [.micHoldBegan(touchID: 1)])
        XCTAssertEqual(script.tick(11), [])
        XCTAssertNil(script.arbiter.nextDeadline)

        // The letters are still the letters: nothing changed layer, nothing was typed.
        XCTAssertEqual(script.snapshot.layer, .letters)
        XCTAssertEqual(script.text, "")

        // Letting go ends it. No tap follows from the same finger.
        let lifted = script.up(1, time: 12.4)
        XCTAssertTrue(lifted.contains(.micHoldEnded(touchID: 1)))
        XCTAssertFalse(lifted.contains(.micTap(touchID: 1)))
        XCTAssertTrue(lifted.contains(.highlight(touchID: 1, key: nil)))
        XCTAssertTrue(script.arbiter.touches.isEmpty)
        XCTAssertEqual(script.log.filter { $0 == .micHoldBegan(touchID: 1) }.count, 1)
        XCTAssertEqual(script.log.filter { $0 == .micHoldEnded(touchID: 1) }.count, 1)
    }

    func testAQuickTapOnMicIsStillATap() {
        var script = micScript()
        let effects = script.tap(1, key: .mic, time: 5)
        XCTAssertEqual(effects.filter { $0 == .micTap(touchID: 1) }.count, 1)
        XCTAssertFalse(effects.contains(.micHoldBegan(touchID: 1)))
        XCTAssertFalse(effects.contains(.micHoldEnded(touchID: 1)))
        // A lift a hair before the threshold is a tap too: the hold never fired.
        let late = script.down(2, key: .mic, time: 6) + script.up(2, time: 6 + YapTouchArbiter.micHoldDelay - 0.005)
        XCTAssertEqual(late.filter { $0 == .micTap(touchID: 2) }.count, 1)
        XCTAssertFalse(late.contains(.micHoldBegan(touchID: 2)))
    }

    func testTheKeysKeepWorkingWhileMicIsHeld() {
        var script = micScript()
        script.down(1, key: .mic, time: 1)
        script.tick(1 + YapTouchArbiter.micHoldDelay)
        XCTAssertTrue(script.log.contains(.micHoldBegan(touchID: 1)))

        // Another finger types while the first holds Mic: the letters are up and live.
        script.tap(2, "h", time: 2)
        script.tap(3, "i", time: 2.2)
        XCTAssertEqual(script.text, "hi")
        // The hold is untouched by it.
        XCTAssertFalse(script.log.contains(.micHoldEnded(touchID: 1)))
        XCTAssertFalse(script.log.contains(.micHoldCancelled(touchID: 1)))
        XCTAssertTrue(script.up(1, time: 3).contains(.micHoldEnded(touchID: 1)))
    }

    func testAHeldMicThatSlidesAwayStillEndsOnTheLift() {
        var script = micScript()
        script.down(1, key: .mic, time: 1)
        script.tick(1 + YapTouchArbiter.micHoldDelay)
        // Once it is push-to-talk the finger may wander: only the lift ends it.
        let moved = script.move(1, toKey: "q", time: 1.6)
        XCTAssertFalse(moved.contains(.micHoldEnded(touchID: 1)))
        XCTAssertFalse(moved.contains(.micHoldCancelled(touchID: 1)))
        let lifted = script.up(1, time: 2)
        XCTAssertTrue(lifted.contains(.micHoldEnded(touchID: 1)))
        XCTAssertEqual(script.text, "", "it types nothing where it lifts")
    }

    func testAFingerThatLeavesMicBeforeTheThresholdNeverStartsAHold() {
        var script = micScript()
        script.down(1, key: .mic, time: 1)
        script.move(1, toKey: "q", time: 1.05)
        XCTAssertEqual(script.tick(1 + YapTouchArbiter.micHoldDelay + 0.1), [])
        let lifted = script.up(1, time: 2)
        XCTAssertFalse(lifted.contains(.micTap(touchID: 1)))
        XCTAssertFalse(lifted.contains(.micHoldEnded(touchID: 1)))
        XCTAssertFalse(script.log.contains(.micHoldBegan(touchID: 1)))
    }

    func testAHoldThatIsTakenAwayIsReportedAsCancelledNotAsALift() {
        var script = micScript()
        script.down(1, key: .mic, time: 1)
        script.tick(1 + YapTouchArbiter.micHoldDelay)
        // The keyboard leaves, or the field changes.
        let cancelled = script.cancelAll()
        XCTAssertEqual(cancelled.filter { $0 == .micHoldCancelled(touchID: 1) }.count, 1)
        XCTAssertFalse(cancelled.contains(.micHoldEnded(touchID: 1)))
        XCTAssertFalse(cancelled.contains(.micTap(touchID: 1)))
        XCTAssertTrue(script.arbiter.touches.isEmpty)

        // A Mic press that never became a hold cancels silently.
        var quiet = micScript()
        quiet.down(1, key: .mic, time: 1)
        let dropped = quiet.cancelAll()
        XCTAssertFalse(dropped.contains(.micHoldCancelled(touchID: 1)))
        XCTAssertFalse(dropped.contains(.micTap(touchID: 1)))

        // One finger taken away by the system, as opposed to all of them.
        var single = micScript()
        single.down(4, key: .mic, time: 1)
        single.tick(1 + YapTouchArbiter.micHoldDelay)
        let point = single.snapshot.center(of: .mic)
        let effects = single.arbiter.touchCancelled(YapTouchEvent(touchID: 4, point: point, timestamp: 1.5))
        XCTAssertTrue(effects.contains(.micHoldCancelled(touchID: 4)))
        XCTAssertFalse(effects.contains(.micHoldEnded(touchID: 4)))
    }

    func testGlobeStillOpensItsListAndMicDoesNot() {
        var script = YapTouchScript(YapKeyLayoutRequest(availableWidth: 390, showsGlobe: true, showsMic: true))
        script.down(1, key: .globe, time: 1)
        let globe = script.tick(1 + YapTouchArbiter.globeLongPressDelay)
        XCTAssertTrue(globe.contains { if case .globeLongPress = $0 { return true } else { return false } })
        XCTAssertFalse(globe.contains(.micHoldBegan(touchID: 1)))
        script.up(1, time: 3)

        script.down(2, key: .mic, time: 4)
        let mic = script.tick(4 + YapTouchArbiter.globeLongPressDelay)
        XCTAssertEqual(mic, [.micHoldBegan(touchID: 2)])
    }

    func testTheHoldIsWiredFromTheDeckToTheBridge() throws {
        // The deck passes the arbiter's three effects to the session.
        let deck = code(try source("Shared/Keyboard/YapKeyDeckSurfaceView.swift"))
        let apply = block(in: deck, from: "private func apply(_ effects: [YapTouchEffect], now: TimeInterval, prior: [YapActiveTouch]) {")
        XCTAssertTrue(apply.contains("case .micHoldBegan:\n                session.micHoldBegan()"))
        XCTAssertTrue(apply.contains("case .micHoldEnded:\n                session.micHoldEnded()"))
        XCTAssertTrue(apply.contains("case .micHoldCancelled:\n                session.micHoldCancelled()"))

        // The extension turns them into the voice key's own three calls.
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        XCTAssertTrue(keyboard.contains("typing.onMicTap = { [weak self] in self?.viewModel.voiceTapped() }"))
        XCTAssertTrue(keyboard.contains("typing.onMicHoldBegan = { [weak self] in self?.viewModel.voiceHoldBegan() }"))
        XCTAssertTrue(keyboard.contains("typing.onMicHoldEnded = { [weak self] in self?.viewModel.voiceHoldEnded() }"))
        XCTAssertTrue(keyboard.contains("typing.onMicHoldCancelled = { [weak self] in self?.viewModel.voiceHoldInterrupted() }"))
        // Which decide by the same table the tests above walk through.
        let model = block(in: keyboard, from: "final class KeyboardExtensionViewModel: ObservableObject {")
        XCTAssertTrue(block(in: model, from: "func voiceTapped() {").contains("perform(YapMicKeyGesture.tap(in: phase))"))
        XCTAssertTrue(block(in: model, from: "func voiceHoldBegan() {").contains("perform(YapMicKeyGesture.holdBegan(in: phase))"))
        XCTAssertTrue(block(in: model, from: "func voiceHoldEnded() {")
            .contains("YapMicKeyGesture.holdEnded(in: phase, startedByHold: activeRequest?.trigger == .hold)"))
        // A hold that is taken away ends like a lift: the microphone is not left open.
        XCTAssertTrue(block(in: model, from: "func voiceHoldInterrupted() {").contains("voiceHoldEnded()"))

        // And so does the microphone on the bar, by the pad's own two calls. It stands
        // beside what the bar shows, not in it: the bar changes under a finger that holds it.
        let view = code(try source("Shared/YapKeyboardView.swift"))
        let mic = block(in: view, from: "private var barMicKey: some View {")
        XCTAssertTrue(mic.contains("voicePressBegan()"))
        XCTAssertTrue(mic.contains("voicePressEnded()"))
        XCTAssertTrue(mic.contains("mic.isAccentFilled ? YapTheme.accent"))
        XCTAssertTrue(mic.contains("accessibilityLabel(mic.accessibilityLabel)"))
        let accessory = block(in: view, from: "private var accessoryBar: some View {")
        XCTAssertEqual(count(of: "barMicKey", in: accessory), 1)
        // After the suggestions or the way to look for an emoji, and outside of either.
        XCTAssertTrue(accessory.contains(
            "suggestionArea\n                        .frame(maxWidth: .infinity)\n                }\n                barMicKey"
        ))
        let suggestions = block(in: view, from: "private var suggestionArea: some View {")
        XCTAssertTrue(suggestions.contains("quickTypeBar(state)\n            } else {\n                yapControlsBar\n            }"))
        XCTAssertFalse(suggestions.contains("barMicKey"))
        XCTAssertFalse(block(in: view, from: "private var yapControlsBar: some View {").contains("barMicKey"))
        // The keyboard leaving ends a hold on it, as it ends one on a key.
        XCTAssertTrue(block(in: keyboard, from: "override func viewWillDisappear(_ animated: Bool) {")
            .contains("viewModel.voiceHoldInterrupted()"))

        // While it records, the letters stay and the bar is the recording strip.
        let bar = block(in: view, from: "private var yapControlsBar: some View {")
        XCTAssertTrue(bar.contains("case .capture:\n                if isQwerty {\n                    recordingStrip"))
        let strip = block(in: view, from: "private var recordingStrip: some View {")
        XCTAssertTrue(strip.contains("YapLiveDot(size: 8)"))
        XCTAssertTrue(strip.contains("stripWaveform"))
        XCTAssertTrue(block(in: view, from: "private var stripWaveform: some View {").contains("YapWaveformView("))
        XCTAssertTrue(strip.contains("Text(releaseHint)"))
        XCTAssertTrue(block(in: view, from: "private var releaseHint: String {")
            .contains("throwsAway ? \"Release to discard\" : \"Release to insert\""))
        // The microphone key finishes, and there is no second button for it.
        XCTAssertFalse(view.contains("yap_keyboard_done"))
        XCTAssertFalse(strip.contains("onVoiceTap"))
        XCTAssertTrue(block(in: view, from: "private func control(_ control: YapDictationBar.Control) -> some View {")
            .contains("case .cancel: cancelButton"))
        XCTAssertTrue(block(in: view, from: "private var captureBar: YapDictationBar {").contains("words: liveText"))
        // Nothing in the view hides the letters when listening starts.
        let phaseChanged = block(in: view, from: ".onChange(of: phase, initial: true) { _, newPhase in")
        XCTAssertFalse(phaseChanged.contains("isDeckActive"))
        // And the surface shows the key deck for as long as this is the letter keyboard.
        let surface = code(try source("Shared/Keyboard/YapKeyboardSurfaceController.swift"))
        XCTAssertTrue(surface.contains("deck.isHidden = !session.isDeckActive"))
    }

    // MARK: - The Voice-Only Keyboard

    func testTheVoiceOnlyKeyboardHasItsPillItsPadAndItsRowOfKeys() throws {
        let view = code(try source("Shared/YapKeyboardView.swift"))

        // Top bar: status pill, Catch-Up and Snippets, and the result actions.
        let pill = block(in: view, from: "private var statusPill: some View {")
        XCTAssertTrue(pill.contains("Text(phase.statusTitle)"))
        XCTAssertTrue(pill.contains("accessibilityIdentifier(\"yap_keyboard_status_pill\")"))
        let toggles = block(in: view, from: "private func drawerToggles(compact: Bool) -> some View {")
        XCTAssertTrue(toggles.contains("if !isQwerty, typing.settings.showToolbarExtras {"))
        XCTAssertTrue(toggles.contains("\"Catch-Up\","))
        XCTAssertTrue(toggles.contains("\"Snippets\","))
        let result = block(in: view, from: "private func resultActionRow(compact: Bool) -> some View {")
        let undo = try XCTUnwrap(result.range(of: "\"Undo\","))
        let copy = try XCTUnwrap(result.range(of: "barButton(\"Copy\","))
        let again = try XCTUnwrap(result.range(of: "\"Insert Again\","))
        XCTAssertLessThan(undo.lowerBound, copy.lowerBound)
        XCTAssertLessThan(copy.lowerBound, again.lowerBound)

        // Bottom row: Globe when asked for, `,` `.` `?`, Space, Delete, Return.
        let strip = block(in: view, from: "private var utilityStrip: some View {")
        let order = [
            "if needsInputModeSwitchKey, let onNextKeyboard = actions.onNextKeyboard {",
            "ForEach(YapQuickPunctuation.marks, id: \\.self) { mark in",
            "accessibilityIdentifier(\"yap_keyboard_space\")",
            "accessibilityIdentifier(\"yap_keyboard_backspace\")",
            "accessibilityIdentifier(\"yap_keyboard_return\")"
        ]
        let positions = try order.map { try XCTUnwrap(strip.range(of: $0), $0).lowerBound }
        XCTAssertEqual(positions, positions.sorted())
        // Delete: a character on a tap, whole words once it has been held.
        XCTAssertTrue(strip.contains("action: actions.onDeleteBackward,"))
        XCTAssertTrue(strip.contains("acceleratedAction: actions.onDeleteWord,"))
        // Each key clicks and is felt as the finger lands.
        XCTAssertTrue(strip.contains("onDown: { typing.feedback.keyDown(.character) },"))
        XCTAssertTrue(strip.contains("onDown: { typing.feedback.keyDown(.space) },"))
        XCTAssertTrue(strip.contains("haptic: { typing.feedback.keyDown(.delete) }"))
        XCTAssertEqual(YapQuickPunctuation.marks, [",", ".", "?"])
        // There is no Undo key in the row any more; it is in the bar.
        XCTAssertFalse(strip.contains("Undo"))

        // The pad: live level and words while listening.
        let listening = block(in: view, from: "private func padListening(hold: Bool) -> some View {")
        XCTAssertTrue(listening.contains("YapWaveformView("))
        XCTAssertTrue(listening.contains("tint: YapTheme.accent,"))
        XCTAssertTrue(listening.contains("Text(liveText.isEmpty ? \"Listening…\" : YapLiveTranscriptTail.tail(of: liveText))"))
        XCTAssertTrue(listening.contains("hold ? releaseHint : \"Tap to finish\""))
    }

    func testThePadShowsTheEndOfALongDictationFromAWholeWord() {
        // Short enough to fit: as it is.
        XCTAssertEqual(YapLiveTranscriptTail.tail(of: ""), "")
        XCTAssertEqual(YapLiveTranscriptTail.tail(of: "Let's ship it"), "Let's ship it")
        let exact = String(repeating: "a", count: YapLiveTranscriptTail.padLength)
        XCTAssertEqual(YapLiveTranscriptTail.tail(of: exact), exact)

        // Longer: the newest words, from a word boundary, behind an ellipsis.
        XCTAssertEqual(YapLiveTranscriptTail.tail(of: "one two three four five", limit: 12), "…four five")
        // The cut lands on the space before "four": both words are whole.
        XCTAssertEqual(YapLiveTranscriptTail.tail(of: "one two three four five", limit: 10), "…four five")
        // One character shorter it cannot tell that "four" is whole, and starts after it.
        XCTAssertEqual(YapLiveTranscriptTail.tail(of: "one two three four five", limit: 9), "…five")
        let long = "can i test tail scale sync with mac studio scratch that can i verify the 10 minute catch up in the keyboard"
        let shown = YapLiveTranscriptTail.tail(of: long)
        XCTAssertTrue(shown.hasPrefix("…"))
        XCTAssertTrue(shown.hasSuffix("catch up in the keyboard"))
        XCTAssertLessThanOrEqual(shown.count, YapLiveTranscriptTail.padLength + 1)
        // It starts on a word of the original, not part-way through one.
        let first = try? XCTUnwrap(shown.dropFirst().split(separator: " ").first)
        XCTAssertTrue(long.split(separator: " ").contains { $0 == first })

        // One unbroken run has no word to start on: its end is shown as it is.
        XCTAssertEqual(YapLiveTranscriptTail.tail(of: "abcdefghij", limit: 4), "…ghij")
        XCTAssertEqual(YapLiveTranscriptTail.tail(of: "abcdef ", limit: 3), "…ef ")
        // A limit of nothing changes nothing.
        XCTAssertEqual(YapLiveTranscriptTail.tail(of: "abc", limit: 0), "abc")
    }

    func testAMarkTypedAfterADictationClosesUpToTheWord() {
        typealias Edit = YapQuickPunctuation.Edit
        // A dictation leaves "done " behind: the period belongs against "done".
        XCTAssertEqual(YapQuickPunctuation.edit(for: ".", contextBefore: "All done "), Edit(deleteCount: 1, insert: ". "))
        XCTAssertEqual(YapQuickPunctuation.edit(for: ",", contextBefore: "First "), Edit(deleteCount: 1, insert: ", "))
        XCTAssertEqual(YapQuickPunctuation.edit(for: "?", contextBefore: "Room 12 "), Edit(deleteCount: 1, insert: "? "))
        XCTAssertEqual(YapQuickPunctuation.edit(for: ".", contextBefore: "she said “yes” "), Edit(deleteCount: 1, insert: ". "))
        // Straight after a word it is typed as it is.
        XCTAssertEqual(YapQuickPunctuation.edit(for: ".", contextBefore: "done"), Edit(deleteCount: 0, insert: "."))
        // Nothing before the cursor, or nothing known.
        XCTAssertEqual(YapQuickPunctuation.edit(for: ".", contextBefore: ""), Edit(deleteCount: 0, insert: "."))
        XCTAssertEqual(YapQuickPunctuation.edit(for: ".", contextBefore: nil), Edit(deleteCount: 0, insert: "."))
        XCTAssertEqual(YapQuickPunctuation.edit(for: ".", contextBefore: " "), Edit(deleteCount: 0, insert: "."))
        // Two spaces, a new line or another mark: the user is spacing by hand.
        XCTAssertEqual(YapQuickPunctuation.edit(for: ".", contextBefore: "done  "), Edit(deleteCount: 0, insert: "."))
        XCTAssertEqual(YapQuickPunctuation.edit(for: ".", contextBefore: "done\n"), Edit(deleteCount: 0, insert: "."))
        XCTAssertEqual(YapQuickPunctuation.edit(for: "?", contextBefore: "done. "), Edit(deleteCount: 0, insert: "?"))
    }

    // MARK: - Waking Yap and Coming Back

    func testTheKeyboardsWakeLinkAsksForTheMicrophoneOnly() {
        XCTAssertEqual(YapKeyboardWakeLink.wakeOnlyURL.absoluteString, "yap://dictate?source=keyboard&wake=1")
        XCTAssertEqual(YapKeyboardWakeLink.request(from: YapKeyboardWakeLink.wakeOnlyURL), .wakeOnly)

        // The older link, with a request to record in Yap, still means that.
        let id = UUID()
        let dictate = URL(string: "yap://dictate?source=keyboard&request=\(id.uuidString)")!
        XCTAssertEqual(YapKeyboardWakeLink.request(from: dictate), .dictate(requestId: id))
        XCTAssertEqual(
            YapKeyboardWakeLink.request(from: URL(string: "yap://dictate?source=keyboard")!), .dictate(requestId: nil)
        )
        // `wake=0`, or anything but 1, is not a wake.
        XCTAssertEqual(
            YapKeyboardWakeLink.request(from: URL(string: "yap://dictate?source=keyboard&wake=0")!), .dictate(requestId: nil)
        )
        // Not the keyboard's, or not a dictation link at all.
        XCTAssertNil(YapKeyboardWakeLink.request(from: URL(string: "yap://dictate")!))
        XCTAssertNil(YapKeyboardWakeLink.request(from: URL(string: "yap://dictate?wake=1")!))
        XCTAssertNil(YapKeyboardWakeLink.request(from: URL(string: "yap://catchup?source=keyboard&wake=1")!))
        XCTAssertNil(YapKeyboardWakeLink.request(from: URL(string: "https://dictate?source=keyboard&wake=1")!))
        // Scheme and host are matched without regard to case, as the app does.
        XCTAssertEqual(YapKeyboardWakeLink.request(from: URL(string: "YAP://Dictate?source=keyboard&wake=1")!), .wakeOnly)
    }

    func testTheBannerSaysWhereTheWakeStandsAndHowToGetBack() {
        typealias Stage = YapKeyboardWakeStage
        XCTAssertEqual(Stage.resolve(isWarm: true, isStarting: false, isBridgeOn: true, failureMessage: nil), .ready)
        // Warm wins: the microphone is live whatever else is said.
        XCTAssertEqual(Stage.resolve(isWarm: true, isStarting: true, isBridgeOn: true, failureMessage: "old"), .ready)
        XCTAssertEqual(Stage.resolve(isWarm: false, isStarting: true, isBridgeOn: true, failureMessage: nil), .waking)
        // Asked for, not refused, not hot yet.
        XCTAssertEqual(Stage.resolve(isWarm: false, isStarting: false, isBridgeOn: true, failureMessage: nil), .waking)
        XCTAssertEqual(
            Stage.resolve(isWarm: false, isStarting: false, isBridgeOn: false, failureMessage: "Yap needs microphone access."),
            .failed("Yap needs microphone access.")
        )
        XCTAssertEqual(
            Stage.resolve(isWarm: false, isStarting: false, isBridgeOn: false, failureMessage: nil),
            .failed("Yap couldn’t turn on the microphone.")
        )

        XCTAssertEqual(Stage.ready.title, "Mic Ready")
        XCTAssertEqual(Stage.ready.detail, "Tap ↖ Back in the top-left to return to your app")
        XCTAssertEqual(Stage.ready.footnote, "Or swipe right along the Home bar")
        XCTAssertTrue(Stage.ready.spokenText.contains("Mic Ready"))
        XCTAssertTrue(Stage.ready.spokenText.contains("return to your app"))
        // Only "ready" tells the user to go: before that there is nothing to go back to.
        XCTAssertNil(Stage.waking.footnote)
        XCTAssertNil(Stage.failed("x").footnote)
        XCTAssertFalse(Stage.waking.detail.contains("Tap ↖"))
        XCTAssertEqual(Stage.failed("No microphone.").detail, "No microphone.")
        XCTAssertGreaterThan(Stage.readyLifetime, 10)
    }

    func testAWakeWarmsTheBridgeAndStartsNoDictation() throws {
        // The keyboard opens the wake link and carries no request across the app switch.
        let keyboard = code(try source("YapKeyboard/KeyboardViewController.swift"))
        let wake = block(in: keyboard, from: "private func wakeHost() {")
        XCTAssertTrue(wake.contains("openHostApp(YapKeyboardWakeLink.wakeOnlyURL)"))
        XCTAssertFalse(wake.contains("YapKeyboardPendingRequest("))
        XCTAssertFalse(wake.contains("begin("))
        XCTAssertFalse(wake.contains("armWatchdog"))

        // The app model gains one call, in the one place links arrive.
        let model = code(try source("Yap/Services/YapDictationBridge.swift"))
        let incoming = block(in: model, from: "func handleIncomingURL(_ url: URL) {")
        let wakeCheck = try XCTUnwrap(incoming.range(of: "if YapKeyboardWakeLink.request(from: url) == .wakeOnly {"))
        // Dictation is the second half of the Meetings tab since the two Build 9 branches
        // were put together.
        let tabSwitch = try XCTUnwrap(incoming.range(of: "showMeetingsTab(.dictation)"))
        // Before the tab is switched: a wake leaves the user where they were, on the
        // page they were on.
        XCTAssertLessThan(wakeCheck.lowerBound, tabSwitch.lowerBound)
        XCTAssertTrue(incoming.contains(
            "handleKeyboardWake()\n                break\n            }\n            showMeetingsTab(.dictation)"
        ))
        XCTAssertTrue(incoming.contains("handleKeyboardWake()\n                break"))
        XCTAssertEqual(count(of: "handleKeyboardWake", in: model), 1)
        // The older link still records in Yap.
        XCTAssertTrue(incoming.contains("startDictation(source: .keyboard, requestId: requestId, trigger: .tap)"))

        // Everything else about it is in its own file.
        let wakeReturn = code(try source("Yap/Services/YapKeyboardWakeReturn.swift"))
        let handle = block(in: wakeReturn, from: "func handleKeyboardWake() {")
        XCTAssertTrue(handle.contains("startVoiceBridge()"))
        XCTAssertTrue(handle.contains("YapKeyboardWakeReturn.shared.present()"))
        XCTAssertFalse(handle.contains("startDictation"))
        XCTAssertFalse(handle.contains("selectedTab"))
        XCTAssertTrue(wakeReturn.contains("var keyboardWakeReturnReady: Bool {"))
        XCTAssertTrue(wakeReturn.contains("YapKeyboardWakeStage.resolve("))

        // The banner is laid over the app where its root goes on screen, not in the root.
        let app = code(try source("Yap/YapApp.swift"))
        let root = try XCTUnwrap(app.range(of: "YapRootView()"))
        let banner = try XCTUnwrap(app.range(of: ".yapKeyboardWakeBanner()"))
        let environment = try XCTUnwrap(app.range(of: ".environmentObject(model)"))
        XCTAssertLessThan(root.lowerBound, banner.lowerBound)
        // Inside the environment the banner reads the model from.
        XCTAssertLessThan(banner.lowerBound, environment.lowerBound)
        XCTAssertFalse(code(try source("Yap/Views/YapRootView.swift")).contains("yapKeyboardWakeBanner"))
        XCTAssertFalse(code(try source("Yap/Views/YapRootView.swift")).contains("YapKeyboardWake"))

        let bannerView = code(try source("Yap/Views/YapKeyboardWakeBannerView.swift"))
        XCTAssertTrue(bannerView.contains("Text(stage.title)"))
        XCTAssertTrue(bannerView.contains("Text(stage.detail)"))
        XCTAssertTrue(bannerView.contains("Image(systemName: \"arrow.up.left\")"))
        XCTAssertTrue(bannerView.contains(".overlay(alignment: .top) {"))
        // Gone once the user has: back in the app they were typing in.
        XCTAssertTrue(bannerView.contains("if phase == .background {\n                    model.dismissKeyboardWakeReturn(reason: \"left\")"))
    }

    // MARK: - The Sandbox: Live Keyboard and Preview

    func testTheSandboxSwitchesBetweenTheRealKeyboardAndThePreview() throws {
        let sandbox = code(try source("Yap/Views/KeyboardSandboxView.swift"))
        let modes = block(in: sandbox, from: "enum KeyboardSandboxMode: String, CaseIterable, Identifiable {")
        XCTAssertTrue(modes.contains("case live = \"Live Keyboard\""))
        XCTAssertTrue(modes.contains("case preview = \"Preview\""))

        let view = block(in: sandbox, from: "struct KeyboardSandboxView: View {")
        let picker = block(in: view, from: "private var modeSection: some View {")
        XCTAssertTrue(picker.contains("Picker(\"Sandbox Mode\", selection: $sandbox.mode) {"))
        XCTAssertTrue(picker.contains(".pickerStyle(.segmented)"))

        // Live Keyboard: a real text view, the status chip, the way to Settings.
        let pad = block(in: sandbox, from: "struct KeyboardSandboxLivePad: UIViewRepresentable {")
        XCTAssertTrue(pad.contains("func makeUIView(context: Context) -> UITextView {"))
        XCTAssertTrue(pad.contains("view.becomeFirstResponder()"))
        XCTAssertTrue(pad.contains("view.keyboardType = field.uiKeyboardType"))
        XCTAssertTrue(pad.contains("view.keyboardAppearance = appearance.uiKeyboardAppearance"))
        XCTAssertTrue(pad.contains("view.reloadInputViews()"))
        let chip = block(in: view, from: "private var liveStatusChip: some View {")
        XCTAssertTrue(chip.contains("let setup = model.keyboardSetup"))
        XCTAssertTrue(chip.contains("Self.keyboardStatus(setup)"))
        XCTAssertTrue(chip.contains("Self.fullAccessStatus(setup)"))
        XCTAssertTrue(chip.contains("UIApplication.openSettingsURLString"))
        let live = block(in: view, from: "private var liveSection: some View {")
        XCTAssertTrue(live.contains("Button(\"Copy\") {"))
        XCTAssertTrue(live.contains("Button(\"Reset\") {"))
        XCTAssertTrue(live.contains("sandbox.isLiveFocused.toggle()"))
        // "Show Keyboard" is drawn in the label color with the background color on it,
        // like `YapPrimaryButtonStyle`: dark on light, light on dark. A prominent bordered
        // button takes the tab's tint, which is the label color, and its white text with it.
        XCTAssertFalse(sandbox.contains(".borderedProminent"))
        let focus = try XCTUnwrap(live.range(of: "sandbox.isLiveFocused.toggle()"))
        let focusButton = String(live[focus.upperBound...].prefix(700))
        XCTAssertTrue(focusButton.contains("Text(sandbox.isLiveFocused ? \"Hide Keyboard\" : \"Show Keyboard\")"))
        XCTAssertTrue(focusButton.contains(".font(.subheadline.weight(.semibold))"))
        XCTAssertTrue(focusButton.contains(".foregroundStyle(Color(uiColor: .systemBackground))"))
        XCTAssertTrue(focusButton.contains(".background(Color(uiColor: .label), in: Capsule())"))
        XCTAssertTrue(focusButton.contains(".buttonStyle(.plain)\n                .accessibilityIdentifier(\"keyboard_sandbox_live_focus\")"))
        let primary = block(in: code(try source("Yap/Views/YapRootView.swift")), from: "struct YapPrimaryButtonStyle: ButtonStyle {")
        XCTAssertTrue(primary.contains(".foregroundStyle(Color(uiColor: .systemBackground))"))
        XCTAssertTrue(primary.contains(".background(Color(uiColor: .label), in: Capsule())"))
        // The five field types that change what a keyboard is asked for.
        XCTAssertTrue(sandbox.contains("static let liveFields: [KeyboardSandboxField] = [.standard, .search, .email, .url, .numbers]"))
        XCTAssertTrue(view.contains("fieldSwitcher(KeyboardSandboxField.liveFields)"))
        let types = block(in: sandbox, from: "var uiKeyboardType: UIKeyboardType {")
        for mapping in [
            "case .standard: return .default", "case .url: return .URL", "case .email: return .emailAddress",
            "case .search: return .webSearch", "case .numbers: return .numberPad"
        ] {
            XCTAssertTrue(types.contains(mapping), mapping)
        }

        // Preview: the drawn keyboard, and a picker for either of the two.
        XCTAssertTrue(view.contains("YapKeyboardSurfaceRepresentable(session: sandbox.session) {"))
        let options = block(in: view, from: "private var previewOptionsSection: some View {")
        XCTAssertTrue(options.contains("Picker(\"Keyboard\", selection: $sandbox.previewMode) {"))
        XCTAssertTrue(options.contains("ForEach(YapKeyboardDeckMode.allCases) { mode in"))
        XCTAssertTrue(options.contains("Text(mode.shortTitle).tag(mode)"))
        // The drawn keyboard is only under the page in Preview: in Live Keyboard the
        // bottom of the screen is the real one's.
        XCTAssertTrue(view.contains("if sandbox.mode == .preview {\n                keyboardPanel"))
        // Looking at the other keyboard in the preview changes no setting.
        let model = block(in: sandbox, from: "final class KeyboardSandboxModel: ObservableObject {")
        let preview = block(in: model, from: "@Published var previewMode: YapKeyboardDeckMode {")
        XCTAssertTrue(preview.contains("session.isDeckActive = showsLetters"))
        XCTAssertFalse(preview.contains("saveKeyboardPreferences"))
        XCTAssertFalse(model.contains("saveKeyboardPreferences"))
        XCTAssertTrue(model.contains("previewMode = preferences.defaultDeckMode"))
    }

    // MARK: - The Locked Camera Extension

    private func plist(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: ios.appendingPathComponent(path))
        let value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try XCTUnwrap(value as? [String: Any], path)
    }

    func testTheLockedCameraIsAnExtensionKitExtensionOnTheSecureCapturePoint() throws {
        let info = try plist("YapLockedCameraCapture/Info.plist")
        let attributes = try XCTUnwrap(info["EXAppExtensionAttributes"] as? [String: Any])
        XCTAssertEqual(attributes["EXExtensionPointIdentifier"] as? String, "com.apple.securecapture")
        // ExtensionKit, not a Foundation extension: no `NSExtension` dictionary.
        XCTAssertNil(info["NSExtension"])
        XCTAssertEqual(info["CFBundlePackageType"] as? String, "XPC!")
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "$(PRODUCT_BUNDLE_IDENTIFIER)")
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "$(MARKETING_VERSION)")
        XCTAssertEqual(info["CFBundleVersion"] as? String, "$(CURRENT_PROJECT_VERSION)")
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Yap")
        XCTAssertFalse((info["NSCameraUsageDescription"] as? String ?? "").isEmpty)

        // A locked-camera extension runs while the device is locked and cannot access the
        // shared App Group container: it writes only to `session.sessionContentURL` and reads
        // `CameraCaptureIntent.appContext`, so its entitlements stay free of App Groups.
        let entitlements = try plist("YapLockedCameraCapture/YapLockedCameraCapture.entitlements")
        XCTAssertNil(entitlements["com.apple.security.application-groups"])
        for other in [
            "Yap/Yap.entitlements", "YapKeyboard/YapKeyboard.entitlements", "YapLiveActivity/YapLiveActivity.entitlements",
            "YapShareExtension/YapShareExtension.entitlements"
        ] {
            let groups = try plist(other)["com.apple.security.application-groups"] as? [String]
            XCTAssertEqual(groups, ["group.com.yap-dictate.app"], other)
        }

        // Its entry point.
        let main = code(try source("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift"))
        XCTAssertTrue(main.contains("@main\nstruct YapLockedCameraCapture: LockedCameraCaptureExtension {"))
        XCTAssertTrue(main.contains("LockedCameraCaptureUIScene { session in"))
        XCTAssertTrue(main.contains("import LockedCameraCapture"))
        XCTAssertTrue(main.contains("import AVFoundation"))
        // A viewfinder, the hardware button as a shutter, and photos into the session folder.
        XCTAssertTrue(main.contains("AVCaptureVideoPreviewLayer"))
        XCTAssertTrue(main.contains("AVCaptureEventInteraction { [weak self] event in"))
        XCTAssertTrue(main.contains("YapLockedCamera(contentURL: session.sessionContentURL)"))
        XCTAssertTrue(main.contains("contentURL.appendingPathComponent(file.fileName), options: .atomic"))
        // And over to Yap.
        XCTAssertTrue(main.contains("NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture)"))
        XCTAssertTrue(main.contains("try? await session.openApplication(for: activity)"))
        XCTAssertTrue(main.contains("try? await YapCaptureVisualNoteIntent.appContext"))
    }

    /// The text of one object in the project file, from where it is defined (`<id> /* name
    /// */ = {`, at the start of a line) to its closing brace. Not one of the places it is
    /// only referred to.
    private func object(_ id: String, in project: String) throws -> String {
        let start = try XCTUnwrap(
            project.range(of: "\n\t\t\(id) /\\* [^\n]*? \\*/ = \\{", options: .regularExpression), id
        )
        let end = try XCTUnwrap(project[start.upperBound...].range(of: "\n\t\t};"), id)
        return String(project[start.lowerBound..<end.upperBound])
    }

    func testTheLockedCameraIsATargetOfTheProjectEmbeddedWhereExtensionKitLooks() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")

        // The target.
        let target = try object("D9A100000000000000000020", in: project)
        XCTAssertTrue(target.contains("isa = PBXNativeTarget;"))
        XCTAssertTrue(target.contains("name = YapLockedCameraCapture;"))
        XCTAssertTrue(target.contains("productType = \"com.apple.product-type.extensionkit-extension\";"))
        XCTAssertTrue(target.contains("productReference = D9A100000000000000000008 /* YapLockedCameraCapture.appex */;"))
        XCTAssertEqual(count(of: "com.apple.product-type.extensionkit-extension", in: project), 1)
        XCTAssertTrue(project.contains(
            "D9A100000000000000000008 /* YapLockedCameraCapture.appex */ = {isa = PBXFileReference; explicitFileType = \"wrapper.extensionkit-extension\";"
        ))
        XCTAssertTrue(project.contains("D9A100000000000000000020 /* YapLockedCameraCapture */,\n\t\t\t\tF0131422AB164531F4830CB8 /* YapCoreTests */,"))

        // Its settings, Debug and Release.
        for id in ["D9A100000000000000000028", "D9A100000000000000000029"] {
            let settings = try object(id, in: project)
            XCTAssertTrue(settings.contains("PRODUCT_BUNDLE_IDENTIFIER = \"com.yap-dictate.ios.locked-camera\";"), id)
            XCTAssertTrue(settings.contains("DEVELOPMENT_TEAM = R9QFK9NM3Y;"), id)
            XCTAssertTrue(settings.contains("IPHONEOS_DEPLOYMENT_TARGET = 18.0;"), id)
            XCTAssertTrue(settings.contains("MARKETING_VERSION = \(YapChangelog.entries.first?.version ?? "0.1.88");"), id)
            XCTAssertTrue(settings.contains("CURRENT_PROJECT_VERSION = \(YapChangelog.entries.first?.build ?? 18);"), id)
            XCTAssertTrue(settings.contains("INFOPLIST_FILE = YapLockedCameraCapture/Info.plist;"), id)
            XCTAssertTrue(settings.contains("CODE_SIGN_ENTITLEMENTS = YapLockedCameraCapture/YapLockedCameraCapture.entitlements;"), id)
            XCTAssertTrue(settings.contains("APPLICATION_EXTENSION_API_ONLY = YES;"), id)
            XCTAssertTrue(settings.contains("SKIP_INSTALL = YES;"), id)
        }
        // The bundle ID is the app's with a suffix, as an embedded extension's has to be.
        XCTAssertTrue("com.yap-dictate.ios.locked-camera".hasPrefix("com.yap-dictate.ios."))
        XCTAssertEqual(count(of: "\"com.yap-dictate.ios.locked-camera\"", in: project), 2)

        // Embedded in the app, in the folder ExtensionKit extensions are looked for in
        // (`Yap.app/Extensions`), and not in `PlugIns` with the Foundation extensions.
        let embed = try object("D9A100000000000000000024", in: project)
        XCTAssertTrue(embed.contains("isa = PBXCopyFilesBuildPhase;"))
        XCTAssertTrue(embed.contains("name = \"Embed ExtensionKit Extensions\";"))
        XCTAssertTrue(embed.contains("dstPath = \"$(EXTENSIONS_FOLDER_PATH)\";"))
        XCTAssertTrue(embed.contains("dstSubfolderSpec = 16;"))
        XCTAssertTrue(embed.contains("YapLockedCameraCapture.appex in Embed ExtensionKit Extensions */,"))
        let foundation = try object("354DE1AFDDAA7FBB961D5290", in: project)
        XCTAssertTrue(foundation.contains("dstSubfolderSpec = 13;"))
        XCTAssertFalse(foundation.contains("YapLockedCameraCapture"))
        XCTAssertTrue(foundation.contains("YapKeyboard.appex in Embed Foundation Extensions */,"))
        XCTAssertTrue(foundation.contains("YapLiveActivity.appex in Embed Foundation Extensions */,"))
        XCTAssertTrue(foundation.contains("YapShareExtension.appex in Embed Foundation Extensions */,"))

        // The app builds it first, and runs the embed phase.
        let app = try object("AEFD8B6EF12386DC42A3A4E5", in: project)
        XCTAssertTrue(app.contains("D9A100000000000000000024 /* Embed ExtensionKit Extensions */,"))
        XCTAssertTrue(app.contains("D9A100000000000000000026 /* PBXTargetDependency */,"))
        let dependency = try object("D9A100000000000000000026", in: project)
        XCTAssertTrue(dependency.contains("target = D9A100000000000000000020 /* YapLockedCameraCapture */;"))
        let proxy = try object("D9A100000000000000000025", in: project)
        XCTAssertTrue(proxy.contains("remoteGlobalIDString = D9A100000000000000000020;"))

        // What it compiles and links: its own two files, the capture intent, what the user's camera is
        // drawn with, which names nothing of the app's (`YapLockedCameraTests`), and YapCore alone.
        let sources = try object("D9A100000000000000000021", in: project)
        XCTAssertTrue(sources.contains("isa = PBXSourcesBuildPhase;"))
        XCTAssertTrue(sources.contains("YapLockedCameraCaptureExtension.swift in Sources */,"))
        XCTAssertTrue(sources.contains("YapCameraCaptureIntent.swift in Sources */,"))
        XCTAssertEqual(count(of: " in Sources */,", in: sources), 16)
        let frameworks = try object("D9A100000000000000000022", in: project)
        XCTAssertTrue(frameworks.contains("YapCore in Frameworks */,"))
        XCTAssertEqual(count(of: " in Frameworks */,", in: frameworks), 1)
        // Its file is compiled into nothing else.
        XCTAssertEqual(count(of: "YapLockedCameraCaptureExtension.swift in Sources */,", in: project), 1)
    }

    func testEverythingBuild9AddsToTheProjectHasAnIDOfItsOwn() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        // Every object this build adds starts D9A1, so it cannot collide with what the
        // other track adds to the same file.
        var ids = Set<String>()
        for line in project.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("D9A1") else { continue }
            let id = String(trimmed.prefix(24))
            XCTAssertEqual(id.count, 24)
            XCTAssertTrue(id.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isUppercase) }, id)
            ids.insert(id)
        }
        XCTAssertEqual(ids.count, 28)

        for (file, folder) in [
            ("YapKeyboardWakeReturn.swift", "Yap/Services"),
            ("YapLockedCaptureImporter.swift", "Yap/Services"),
            ("YapKeyboardWakeBannerView.swift", "Yap/Views"),
            ("YapBuild9KeyboardCameraTests.swift", "YapCore/Tests/YapCoreTests"),
            ("YapLockedCameraCaptureExtension.swift", "YapLockedCameraCapture")
        ] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: ios.appendingPathComponent("\(folder)/\(file)").path), file)
            XCTAssertEqual(count(of: "/* \(file) in Sources */,", in: project), 1, file)
            XCTAssertTrue(project.contains("path = \"\(folder)/\(file)\";"), file)
            let reference = try XCTUnwrap(project.range(of: " /* \(file) */ = {isa = PBXFileReference;"), file)
            XCTAssertTrue(project[..<reference.lowerBound].suffix(24).hasPrefix("D9A1"), file)
        }
    }

    // MARK: - What the Extensions May Link

    private func sharedKeyboardFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent("Shared/Keyboard").path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
            .map { "Shared/Keyboard/\($0)" }
    }

    /// The source files a target compiles, as paths under `ios`.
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

    func testTheKeyboardAndTheWidgetsLinkNoAudioCameraOrModelFramework() throws {
        let forbidden = [
            "FluidAudio", "CoreML", "Vision", "VisionKit", "AVFoundation", "AVFAudio", "AVKit", "YapVision", "LockedCameraCapture",
            "SoundAnalysis", "CoreMotion"
        ]
        let project = try source("Yap.xcodeproj/project.pbxproj")

        for (target, fewest) in [("YapKeyboard", 9), ("YapLiveActivity", 9), ("YapShareExtension", 2)] {
            let files = try sourcePaths(ofTarget: target)
            XCTAssertGreaterThanOrEqual(files.count, fewest, target)
            for file in files {
                let text = code(try source(file))
                for framework in forbidden {
                    XCTAssertFalse(text.contains("import \(framework)\n"), "\(target): \(file) imports \(framework)")
                    XCTAssertFalse(text.hasSuffix("import \(framework)"), "\(target): \(file) imports \(framework)")
                }
                XCTAssertFalse(text.contains("MLModel"), "\(target): \(file)")
                XCTAssertFalse(text.contains(".mlmodelc"), "\(target): \(file)")
            }
            // The locked camera's code is in neither.
            XCTAssertFalse(files.contains("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift"), target)
        }

        // Each links YapCore and nothing else: not YapVision, not FluidAudio.
        for (target, phase) in [
            ("YapKeyboard", "3355F9DDF4C213E17EBE00C3"), ("YapLiveActivity", "B4715F1FE4B53A14A19FF17F"),
            ("YapShareExtension", "E024A0000000000000000003")
        ] {
            let frameworks = try object(phase, in: project)
            XCTAssertEqual(count(of: " in Frameworks */,", in: frameworks), 1, target)
            XCTAssertTrue(frameworks.contains("YapCore in Frameworks */,"), target)
        }
        // And neither folder holds a compiled model.
        for folder in ["YapKeyboard", "YapLiveActivity", "Shared", "YapShareExtension", "YapLockedCameraCapture"] {
            let enumerator = FileManager.default.enumerator(atPath: ios.appendingPathComponent(folder).path)
            while let item = enumerator?.nextObject() as? String {
                XCTAssertFalse(item.hasSuffix(".mlmodelc"), "\(folder)/\(item)")
                XCTAssertFalse(item.hasSuffix(".mlmodel"), "\(folder)/\(item)")
                XCTAssertFalse(item.hasSuffix(".mlpackage"), "\(folder)/\(item)")
            }
        }
        // YapCore itself, which all four extensions link, imports none of them either.
        let core = ios.appendingPathComponent("YapCore/Sources/YapCore")
        let enumerator = FileManager.default.enumerator(atPath: core.path)
        var coreFiles = 0
        while let item = enumerator?.nextObject() as? String {
            guard item.hasSuffix(".swift") else { continue }
            coreFiles += 1
            let text = code(try String(contentsOf: core.appendingPathComponent(item), encoding: .utf8))
            for framework in forbidden {
                XCTAssertFalse(text.contains("import \(framework)\n"), "YapCore/\(item) imports \(framework)")
            }
        }
        XCTAssertGreaterThan(coreFiles, 40)

        // The camera's frameworks are the locked camera extension's alone among the four.
        let locked = try sourcePaths(ofTarget: "YapLockedCameraCapture")
        XCTAssertEqual(Set(locked), [
            "YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift", "YapLockedCameraCapture/YapLockedCameraPieces.swift",
            "Shared/YapCameraCaptureIntent.swift", "Shared/YapTheme.swift", "Yap/Views/YapDeckKit.swift", "Yap/Views/YapCameraDecks.swift",
            "Yap/Views/YapCameraThemeKit.swift", "Yap/Views/YapCameraPlateDeck.swift", "Yap/Views/YapCameraLightMeterDeck.swift",
            "Yap/Views/YapCameraGridDeck.swift", "Yap/Views/YapCameraGlassDeck.swift", "Yap/Views/YapCameraDataBackDeck.swift",
            "Yap/Views/YapCameraHeritageDeck.swift", "Yap/Views/YapCameraReelDeck.swift",
            "Yap/Views/YapFramelineMatte.swift", "Yap/Views/YapCameraCraftStrip.swift"
        ])
        // The intent it shares with the widget extension brings none of them along.
        let intent = code(try source("Shared/YapCameraCaptureIntent.swift"))
        XCTAssertEqual(
            intent.components(separatedBy: .newlines).filter { $0.hasPrefix("import ") },
            ["import AppIntents", "import Foundation", "import YapCore"]
        )
    }

    // MARK: - Photos From the Locked Camera

    /// The share sheet: a Foundation extension of its own that takes four kinds of thing, sees the
    /// App Group and nothing else, and never what was said.
    func testTheShareExtensionLinksYapCoreAloneAndReadsNothingThatWasSaid() throws {
        let project = try source("Yap.xcodeproj/project.pbxproj")
        let target = try object("E024A0000000000000000001", in: project)
        XCTAssertTrue(target.contains("name = YapShareExtension;"))
        XCTAssertTrue(target.contains("productType = \"com.apple.product-type.app-extension\";"))
        XCTAssertEqual(count(of: "/* YapCore */,", in: target), 1)
        XCTAssertTrue(project.contains(
            "E024A0000000000000000001 /* YapShareExtension */,\n\t\t\t\tD9A100000000000000000020 /* YapLockedCameraCapture */,"
        ))
        XCTAssertTrue(try object("AEFD8B6EF12386DC42A3A4E5", in: project).contains("E024A0000000000000000006 /* PBXTargetDependency */,"))
        XCTAssertTrue(try object("E024A0000000000000000006", in: project).contains("target = E024A0000000000000000001 /* YapShareExtension */;"))
        for id in ["E024A0000000000000000008", "E024A0000000000000000009"] {
            let settings = try object(id, in: project)
            for setting in [
                "APPLICATION_EXTENSION_API_ONLY = YES;", "CODE_SIGN_ENTITLEMENTS = YapShareExtension/YapShareExtension.entitlements;",
                "CODE_SIGN_STYLE = Automatic;", "DEVELOPMENT_TEAM = R9QFK9NM3Y;", "GENERATE_INFOPLIST_FILE = NO;",
                "INFOPLIST_FILE = YapShareExtension/Info.plist;", "IPHONEOS_DEPLOYMENT_TARGET = 17.0;", "MARKETING_VERSION = \(YapChangelog.entries.first?.version ?? "0.1.88");",
                "CURRENT_PROJECT_VERSION = \(YapChangelog.entries.first?.build ?? 19);",
                "PRODUCT_BUNDLE_IDENTIFIER = \"com.yap-dictate.ios.share\";", "SKIP_INSTALL = YES;", "SWIFT_VERSION = 5.0;",
                "TARGETED_DEVICE_FAMILY = \"1,2\";"
            ] {
                XCTAssertTrue(settings.contains(setting), "\(id): \(setting)")
            }
        }

        let entitlements = try plist("YapShareExtension/YapShareExtension.entitlements")
        XCTAssertEqual(Array(entitlements.keys), ["com.apple.security.application-groups"])
        let info = try plist("YapShareExtension/Info.plist")
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Yap")
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "$(MARKETING_VERSION)")
        XCTAssertEqual(info["CFBundleVersion"] as? String, "$(CURRENT_PROJECT_VERSION)")
        let point = try XCTUnwrap(info["NSExtension"] as? [String: Any])
        XCTAssertEqual(point["NSExtensionPointIdentifier"] as? String, "com.apple.share-services")
        XCTAssertEqual(point["NSExtensionPrincipalClass"] as? String, "$(PRODUCT_MODULE_NAME).YapShareViewController")

        let files = try sourcePaths(ofTarget: "YapShareExtension")
        XCTAssertEqual(Set(files), ["YapShareExtension/YapShareViewController.swift", "YapShareExtension/YapShareIntake.swift"])
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent("YapShareExtension").path)
        XCTAssertEqual(onDisk.filter { $0.hasSuffix(".swift") }.count, files.count, "every file there is compiled, and looked at here")
        let allowed: Set<String> = ["Foundation", "UIKit", "UniformTypeIdentifiers", "ImageIO", "YapCore"]
        for file in files {
            let text = try source(file)
            for line in text.components(separatedBy: .newlines) where line.range(of: #"^\s*(@\w+ )*import "#, options: .regularExpression) != nil {
                XCTAssertTrue(allowed.contains(line.components(separatedBy: "import ")[1]), "\(file): \(line)")
            }
            // Not even in a comment.
            for said in [
                "loadTurns", "loadMeetings", "loadHistory", "YapTranscriptTurn", "YapMeetingSession", "YapSavedItemRationaleAttacher",
                "YapShareRationaleSource", "YapShareRationaleSettler", "YapSpokenMoment"
            ] {
                XCTAssertFalse(text.contains(said), "\(file): \(said)")
            }
            // No picture is loaded whole, and nothing is logged.
            for call in ["loadObject", "loadDataRepresentation", "yapLog", "YapDiagnosticLog", "print", "NSLog", "os_log", "Logger"] {
                XCTAssertNil(text.range(of: "\\b\(call)\\b", options: .regularExpression), "\(file): \(call)")
            }
        }
    }

    func testALockedCameraPhotoIsNamedForWhatItIs() throws {
        let id = try XCTUnwrap(UUID(uuidString: "3F2504E0-4F89-11D3-9A0C-0305E82C3301"))
        let taken = Date(timeIntervalSince1970: 1_766_000_000.25)
        let file = YapLockedCaptureFile(kind: .slide, capturedAt: taken, id: id)
        XCTAssertEqual(file.fileName, "yap-snap_slide_1766000000250_3F2504E0-4F89-11D3-9A0C-0305E82C3301.jpg")

        // The name alone gives everything back.
        let read = try XCTUnwrap(YapLockedCaptureFile(fileName: file.fileName))
        XCTAssertEqual(read.kind, .slide)
        XCTAssertEqual(read.id, id)
        XCTAssertEqual(read.capturedAt.timeIntervalSince1970, 1_766_000_000.25, accuracy: 0.001)
        // With a folder in front of it, too.
        XCTAssertEqual(YapLockedCaptureFile(fileName: "/private/var/session/\(file.fileName)")?.id, id)
        for kind in YapVisualMomentKind.allCases {
            let name = YapLockedCaptureFile(kind: kind, capturedAt: taken, id: id).fileName
            XCTAssertEqual(YapLockedCaptureFile(fileName: name)?.kind, kind)
        }

        // Anything else in the folder is not a photo of Yap's.
        for name in [
            "", ".DS_Store", "IMG_0001.jpg", "yap-snap_slide_1766000000250_3F2504E0-4F89-11D3-9A0C-0305E82C3301.png",
            "yap-snap_poster_1766000000250_3F2504E0-4F89-11D3-9A0C-0305E82C3301.jpg",
            "yap-snap_slide_soon_3F2504E0-4F89-11D3-9A0C-0305E82C3301.jpg",
            "yap-snap_slide_0_3F2504E0-4F89-11D3-9A0C-0305E82C3301.jpg",
            "yap-snap_slide_1766000000250_not-a-uuid.jpg", "yap-snap_slide_1766000000250.jpg",
            "other_slide_1766000000250_3F2504E0-4F89-11D3-9A0C-0305E82C3301.jpg"
        ] {
            XCTAssertNil(YapLockedCaptureFile(fileName: name), name)
        }
    }

    func testASessionFolderIsReadOldestFirstAndEachPhotoOnce() {
        let early = YapLockedCaptureFile(kind: .whiteboard, capturedAt: Date(timeIntervalSince1970: 1_766_000_000))
        let later = YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: Date(timeIntervalSince1970: 1_766_000_030))
        let last = YapLockedCaptureFile(kind: .slide, capturedAt: Date(timeIntervalSince1970: 1_766_000_090))
        let listing = [last.fileName, ".DS_Store", early.fileName, "notes.txt", later.fileName]
        XCTAssertEqual(YapLockedCaptureFile.photos(inDirectoryListing: listing).map(\.id), [early.id, later.id, last.id])
        XCTAssertEqual(YapLockedCaptureFile.photos(inDirectoryListing: []), [])
        XCTAssertEqual(YapLockedCaptureFile.photos(inDirectoryListing: ["IMG_1.jpg"]), [])

        // The folder is announced when Yap starts and again when it is asked to carry on:
        // the second pass finds nothing new.
        var ledger = YapLockedCaptureLedger()
        XCTAssertTrue(ledger.claim(early))
        XCTAssertFalse(ledger.claim(early))
        XCTAssertTrue(ledger.claim(later))
        XCTAssertEqual(ledger.claimed, [early.id, later.id])
        // One that would not import may be tried again.
        ledger.release(early)
        XCTAssertTrue(ledger.claim(early))
    }

    func testTheCameraContextSurvivesBeingSharedWithAnOlderOrNewerBuild() throws {
        let context = YapCameraCaptureContext(preferredKind: .slide, isMeetingActive: true)
        let data = try JSONEncoder().encode(context)
        XCTAssertEqual(try JSONDecoder().decode(YapCameraCaptureContext.self, from: data), context)

        // Nothing at all: a whiteboard, no meeting.
        let empty = try JSONDecoder().decode(YapCameraCaptureContext.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, YapCameraCaptureContext())
        XCTAssertEqual(empty.preferredKind, .whiteboard)
        // A kind from a newer build is still a photo, as it is everywhere else a kind is
        // read, and a flag of the wrong type is off. Neither costs the other.
        let odd = try JSONDecoder().decode(
            YapCameraCaptureContext.self, from: Data(#"{"preferredKind":"hologram","isMeetingActive":"yes"}"#.utf8)
        )
        XCTAssertEqual(odd, YapCameraCaptureContext(preferredKind: .ambientPhoto, isMeetingActive: false))
        XCTAssertEqual(odd.lockedKind, .ambientPhoto)
        let wrongType = try JSONDecoder().decode(
            YapCameraCaptureContext.self, from: Data(#"{"preferredKind":7,"isMeetingActive":true}"#.utf8)
        )
        XCTAssertEqual(wrongType, YapCameraCaptureContext(preferredKind: .whiteboard, isMeetingActive: true))

        // The locked camera offers three kinds; a day's cover is chosen in Yap.
        XCTAssertEqual(YapCameraCaptureContext.lockedKinds, [.whiteboard, .slide, .ambientPhoto])
        XCTAssertEqual(YapCameraCaptureContext(preferredKind: .ambientPhoto).lockedKind, .ambientPhoto)
        XCTAssertEqual(YapCameraCaptureContext(preferredKind: .dayCover).lockedKind, .whiteboard)
    }

    func testYapTakesInWhatTheLockedCameraLeft() throws {
        // The intent names the context the app and the extension share.
        let intent = code(try source("Shared/YapCameraCaptureIntent.swift"))
        let conformance = block(in: intent, from: "extension YapCaptureVisualNoteIntent: CameraCaptureIntent {")
        XCTAssertTrue(conformance.contains("typealias AppContext = YapCameraCaptureContext"))
        XCTAssertTrue(intent.contains("@available(iOS 18.0, *)\nextension YapCaptureVisualNoteIntent: CameraCaptureIntent {"))

        // The app follows the system's list of session folders from launch.
        let app = code(try source("Yap/YapApp.swift"))
        XCTAssertTrue(block(in: app, from: "init() {").contains("YapLockedCaptureImporter.shared.start()"))
        XCTAssertTrue(app.contains(".onContinueUserActivity(YapLockedCameraHandoff.activityType) { _ in"))
        XCTAssertTrue(app.contains("YapLockedCameraHandoffActivity.type"))
        let handoff = block(in: app, from: "static func continueInApp() {")
        XCTAssertTrue(handoff.contains("YapVisualCaptureService.shared.openCamera(from: .lockedCamera)"))
        XCTAssertTrue(handoff.contains("importPending()"))
        XCTAssertTrue(block(in: app, from: "static func importPending() {").contains("await YapLockedCaptureImporter.shared.importPending()"))

        let importer = code(try source("Yap/Services/YapLockedCaptureImporter.swift"))
        XCTAssertTrue(importer.contains("for await update in LockedCameraCaptureManager.shared.sessionContentUpdates {"))
        XCTAssertTrue(importer.contains("case .initial(let urls):"))
        XCTAssertTrue(importer.contains("case .added(let url):"))
        // Every folder, however it was announced, goes through the one intake, which
        // imports a folder once at a time (`YapLockedCaptureIntake`, tested below).
        let session = block(in: importer, from: "private func importSession(at directory: URL) async {")
        XCTAssertTrue(session.contains("await intake.importSession(at: directory)"))
        XCTAssertEqual(count(of: "YapLockedCaptureIntake(", in: importer), 1)
        XCTAssertEqual(count(of: "invalidateSessionContent(at:", in: importer), 1)
        XCTAssertFalse(importer.contains("YapLockedCaptureLedger"), "the intake keeps the ledger")
        let intake = block(in: importer, from: "private lazy var intake = YapLockedCaptureIntake(")
        XCTAssertTrue(intake.contains("FileManager.default.contentsOfDirectory(atPath: directory.path)"))
        // Through the same door as a photo from Yap's own camera, at the time it was taken
        // and for the meeting it was taken in.
        XCTAssertTrue(intake.contains("await YapVisualCaptureService.shared.capture("))
        XCTAssertTrue(intake.contains(
            "photoData: data, kind: file.kind, capturedAt: file.capturedAt, meetingId: file.meetingId"
        ))
        // The folder is handed back by the intake alone, when it says everything is in.
        let handBack = block(in: intake, from: "handBack: { directory in")
        XCTAssertTrue(handBack.contains("LockedCameraCaptureManager.shared.invalidateSessionContent(at: directory)"))
        let core = code(try source("YapCore/Sources/YapCore/YapLockedCameraCapture.swift"))
        let run = block(in: core, from: "public func importSession(at directory: URL) async {")
        XCTAssertTrue(run.contains("guard gate.begin(key) else { return }"))
        let failedCheck = try XCTUnwrap(run.range(of: "if found, pass.failed == 0 {"))
        let handedBack = try XCTUnwrap(run.range(of: "await handBack(directory)"))
        XCTAssertLessThan(failedCheck.lowerBound, handedBack.lowerBound)
        XCTAssertEqual(count(of: "handBack(directory)", in: core), 1)
        let pass = block(in: core, from: "private func importOnce(at directory: URL) async -> Pass {")
        XCTAssertTrue(pass.contains("YapLockedCaptureFile.photos(inDirectoryListing: names)"))
        XCTAssertTrue(pass.contains("guard ledger.claim(file) else { continue }"))

        let service = code(try source("Yap/Services/YapVisualCaptureService.swift"))
        XCTAssertTrue(service.contains("capturedAt: Date? = nil"))
        XCTAssertTrue(service.contains("capturedAt: capturedAt ?? startedAt,"))
        XCTAssertTrue(service.contains("case lockedCamera = \"locked_camera\""))
    }

    // MARK: - A Locked-Camera Photo Keeps Its Meeting

    func testALockedCameraPhotoNamesTheMeetingItWasTakenIn() throws {
        let id = try XCTUnwrap(UUID(uuidString: "3F2504E0-4F89-11D3-9A0C-0305E82C3301"))
        let meeting = try XCTUnwrap(UUID(uuidString: "9B1DEB4D-3B7D-4BAD-9BDD-2B0D7B3DCB6D"))
        let taken = Date(timeIntervalSince1970: 1_766_000_000.25)
        let file = YapLockedCaptureFile(kind: .whiteboard, capturedAt: taken, id: id, meetingId: meeting)
        XCTAssertEqual(
            file.fileName,
            "yap-snap_whiteboard_1766000000250_3F2504E0-4F89-11D3-9A0C-0305E82C3301_9B1DEB4D-3B7D-4BAD-9BDD-2B0D7B3DCB6D.jpg"
        )

        // The name gives the meeting back with the rest, in one piece: there is no second
        // file that could be missing.
        let read = try XCTUnwrap(YapLockedCaptureFile(fileName: file.fileName))
        XCTAssertEqual(read.meetingId, meeting)
        XCTAssertEqual(read.kind, .whiteboard)
        XCTAssertEqual(read.id, id)
        XCTAssertEqual(read.capturedAt.timeIntervalSince1970, 1_766_000_000.25, accuracy: 0.001)
        XCTAssertEqual(YapLockedCaptureFile(fileName: "/private/var/session/\(file.fileName)")?.meetingId, meeting)
        for kind in YapVisualMomentKind.allCases {
            let name = YapLockedCaptureFile(kind: kind, capturedAt: taken, id: id, meetingId: meeting).fileName
            XCTAssertEqual(YapLockedCaptureFile(fileName: name)?.meetingId, meeting, kind.rawValue)
            XCTAssertEqual(YapLockedCaptureFile(fileName: name)?.kind, kind)
        }

        // Taken with no meeting, or by a build that did not say: no meeting, same name as before.
        let plain = YapLockedCaptureFile(kind: .slide, capturedAt: taken, id: id)
        XCTAssertNil(plain.meetingId)
        XCTAssertEqual(plain.fileName, "yap-snap_slide_1766000000250_3F2504E0-4F89-11D3-9A0C-0305E82C3301.jpg")
        XCTAssertNil(try XCTUnwrap(YapLockedCaptureFile(fileName: plain.fileName)).meetingId)

        // A fifth part that is not a meeting, or a sixth part, is not one of Yap's names.
        for name in [
            "yap-snap_slide_1766000000250_3F2504E0-4F89-11D3-9A0C-0305E82C3301_not-a-meeting.jpg",
            "yap-snap_slide_1766000000250_3F2504E0-4F89-11D3-9A0C-0305E82C3301_.jpg",
            "yap-snap_slide_1766000000250_3F2504E0-4F89-11D3-9A0C-0305E82C3301_9B1DEB4D-3B7D-4BAD-9BDD-2B0D7B3DCB6D_x.jpg"
        ] {
            XCTAssertNil(YapLockedCaptureFile(fileName: name), name)
        }

        // A folder's listing keeps each photo's meeting, in the order they were taken.
        let before = YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: taken.addingTimeInterval(-60))
        let after = YapLockedCaptureFile(kind: .slide, capturedAt: taken.addingTimeInterval(60), meetingId: meeting)
        let photos = YapLockedCaptureFile.photos(inDirectoryListing: [after.fileName, file.fileName, before.fileName])
        XCTAssertEqual(photos.map(\.id), [before.id, id, after.id])
        XCTAssertEqual(photos.map(\.meetingId), [nil, meeting, meeting])
    }

    func testTheLockedCameraIsToldWhichMeetingIsBeingRecorded() throws {
        let meeting = try XCTUnwrap(UUID(uuidString: "9B1DEB4D-3B7D-4BAD-9BDD-2B0D7B3DCB6D"))
        let recording = YapCameraCaptureContext(activeMeetingId: meeting)
        XCTAssertEqual(recording, YapCameraCaptureContext(preferredKind: .whiteboard, isMeetingActive: true, meetingId: meeting))
        let idle = YapCameraCaptureContext(activeMeetingId: nil)
        XCTAssertEqual(idle, YapCameraCaptureContext(preferredKind: .ambientPhoto, isMeetingActive: false, meetingId: nil))

        // It survives the trip through the capture intent's app context.
        let data = try JSONEncoder().encode(recording)
        XCTAssertEqual(try JSONDecoder().decode(YapCameraCaptureContext.self, from: data), recording)
        XCTAssertEqual(try JSONDecoder().decode(YapCameraCaptureContext.self, from: data).meetingId, meeting)
        XCTAssertEqual(
            try JSONDecoder().decode(YapCameraCaptureContext.self, from: try JSONEncoder().encode(idle)), idle
        )
        // A context from a build that named no meeting, or one that is not a UUID: no
        // meeting, and the rest of the context is still read.
        let older = try JSONDecoder().decode(
            YapCameraCaptureContext.self, from: Data(#"{"preferredKind":"slide","isMeetingActive":true}"#.utf8)
        )
        XCTAssertEqual(older, YapCameraCaptureContext(preferredKind: .slide, isMeetingActive: true))
        XCTAssertNil(older.meetingId)
        let odd = try JSONDecoder().decode(
            YapCameraCaptureContext.self,
            from: Data(#"{"preferredKind":"slide","isMeetingActive":true,"meetingId":"the standup"}"#.utf8)
        )
        XCTAssertEqual(odd, YapCameraCaptureContext(preferredKind: .slide, isMeetingActive: true))

        // The app writes it whenever the meeting changes, Yap on screen or not, and once
        // more as it leaves the screen; the writes land in the order they were made.
        let app = code(try source("Yap/YapApp.swift"))
        XCTAssertTrue(app.contains("YapLockedCameraHandoff.publishContext(meetingId: model.activeMeeting?.id)"))
        let service = code(try source("Yap/Services/YapVisualCaptureService.swift"))
        let attach = block(in: service, from: "func attach(to app: YapAppModel) {")
        XCTAssertTrue(attach.contains(
            "app.$activeMeeting\n            .map { $0?.id }\n            .removeDuplicates()\n            .sink { meetingId in\n"
                + "                YapLockedCameraHandoff.publishContext(meetingId: meetingId)"
        ))
        let importer = code(try source("Yap/Services/YapLockedCaptureImporter.swift"))
        let publish = block(in: importer, from: "func publishContext(meetingId: UUID?) {")
        XCTAssertTrue(publish.contains("YapCameraCaptureContext(activeMeetingId: meetingId)"))
        XCTAssertTrue(publish.contains("publishing = Task { [previous = publishing] in\n            await previous?.value"))
        XCTAssertTrue(publish.contains("try? await YapCaptureVisualNoteIntent.updateAppContext(context)"))

        // The locked camera reads it and puts it in the name of every photo it writes.
        let locked = code(try source("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift"))
        let adopt = block(in: locked, from: "private func adoptAppContext() async {")
        XCTAssertTrue(adopt.contains("meetingId = context.meetingId"))
        XCTAssertTrue(locked.contains("camera.capture(kind: kind, meetingId: meetingId, setup: setup)"))
        XCTAssertTrue(locked.contains("self.remember(Shot(kind: kind, meetingId: meetingId, setup: setup), for: settings.uniqueID)"))
        let save = block(in: locked, from: "private func save(_ data: Data, shot: Shot) -> Bool {")
        XCTAssertTrue(save.contains("YapLockedCaptureFile(kind: shot.kind, meetingId: shot.meetingId, setup: shot.setup)"))
        XCTAssertTrue(save.contains("contentURL.appendingPathComponent(file.fileName), options: .atomic"))
        XCTAssertFalse(locked.contains("YapLockedCaptureFile(kind: kind)"))
    }

    func testAPhotoIsFiledUnderTheMeetingItNamesWhateverIsBeingRecordedNow() throws {
        let original = UUID()
        let next = UUID()
        // The meeting it was taken in has ended; nothing is being recorded.
        XCTAssertEqual(YapCaptureAttribution.meetingId(recorded: original, active: nil), original)
        // Another meeting is being recorded by the time Yap brings the photo in.
        XCTAssertEqual(YapCaptureAttribution.meetingId(recorded: original, active: next), original)
        // A photo that names no meeting goes to the one being recorded, as before.
        XCTAssertEqual(YapCaptureAttribution.meetingId(recorded: nil, active: next), next)
        XCTAssertNil(YapCaptureAttribution.meetingId(recorded: nil, active: nil))

        // That rule is the one the photo store goes by, for every photo it is given.
        let service = code(try source("Yap/Services/YapVisualCaptureService.swift"))
        XCTAssertTrue(service.contains("meetingId recordedMeetingId: UUID? = nil"))
        XCTAssertTrue(service.contains(
            "let meetingId = YapCaptureAttribution.meetingId(recorded: recordedMeetingId, active: app?.activeMeeting?.id)"
        ))
        XCTAssertFalse(service.contains("let meetingId = app?.activeMeeting?.id"))
        XCTAssertTrue(service.contains("meetingId: meetingId,\n            useAsDayCover:"))
    }

    /// A session folder, a photo store and a system for `YapLockedCaptureIntake`, with a
    /// read that waits until the test lets it go.
    @MainActor
    private final class LockedCameraRig {
        var onDisk: [String]
        /// What happened, in order.
        var events: [String] = []
        /// The meeting being recorded as photos are brought in.
        var activeMeeting: UUID?
        /// Photo id to the meeting it was filed under.
        var filed: [UUID: UUID?] = [:]
        /// Photos whose read fails.
        var unreadable: Set<UUID> = []
        /// Reads wait here when set, until `releaseRead` is called.
        var holdsReads = false
        var waiting: [CheckedContinuation<Void, Never>] = []
        /// Runs once as the first read begins: a photo that arrives mid-import, for one.
        var onFirstRead: (() -> Void)?
        var passes: [YapLockedCaptureIntake.Pass] = []
        private(set) var intake: YapLockedCaptureIntake!

        init(_ photos: [YapLockedCaptureFile], extra: [String] = []) {
            onDisk = photos.map(\.fileName) + extra
            intake = YapLockedCaptureIntake(
                mayImport: { true },
                listing: { [unowned self] _ in self.onDisk },
                take: { [unowned self] url, file in
                    self.events.append("read began")
                    self.onFirstRead?()
                    self.onFirstRead = nil
                    if self.holdsReads {
                        await withCheckedContinuation { self.waiting.append($0) }
                    }
                    self.events.append("read ended")
                    guard !self.unreadable.contains(file.id), self.onDisk.contains(url.lastPathComponent) else {
                        return false
                    }
                    self.filed[file.id] = YapCaptureAttribution.meetingId(
                        recorded: file.meetingId, active: self.activeMeeting
                    )
                    return true
                },
                remove: { [unowned self] url in
                    self.onDisk.removeAll { $0 == url.lastPathComponent }
                },
                handBack: { [unowned self] _ in
                    // The system deletes what is left in the folder.
                    self.events.append("handed back")
                    self.onDisk = []
                },
                report: { [unowned self] pass in
                    self.passes.append(pass)
                }
            )
        }

        func releaseRead() {
            waiting.removeFirst().resume()
        }

        func waitForRead(_ count: Int = 1, file: StaticString = #filePath, line: UInt = #line) async {
            let deadline = Date().addingTimeInterval(5)
            while waiting.count < count, Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertEqual(waiting.count, count, "the read never began", file: file, line: line)
        }
    }

    @MainActor
    func testAPhotoTakenInAMeetingJoinsItAfterTheMeetingHasEnded() async {
        let meeting = UUID()
        let inMeeting = YapLockedCaptureFile(kind: .whiteboard, capturedAt: Date(timeIntervalSince1970: 1_766_000_000), meetingId: meeting)
        let later = YapLockedCaptureFile(kind: .ambientPhoto, capturedAt: Date(timeIntervalSince1970: 1_766_000_900))
        // What the extension wrote, read back from the names alone.
        let rig = LockedCameraRig([inMeeting, later])
        // The meeting was stopped before Yap ran again: nothing is being recorded.
        rig.activeMeeting = nil
        await rig.intake.importSession(at: URL(fileURLWithPath: "/private/var/sessions/A"))

        XCTAssertEqual(rig.filed[inMeeting.id], .some(meeting), "the photo is the meeting's it was taken in")
        XCTAssertEqual(rig.filed[later.id], .some(nil), "a photo taken outside a meeting joins none")
        XCTAssertEqual(rig.passes, [YapLockedCaptureIntake.Pass(files: 2, imported: 2, failed: 0)])
        XCTAssertEqual(rig.events.last, "handed back")

        // And while another meeting is being recorded: still its own.
        let next = UUID()
        let second = LockedCameraRig([inMeeting, later])
        second.activeMeeting = next
        await second.intake.importSession(at: URL(fileURLWithPath: "/private/var/sessions/B"))
        XCTAssertEqual(second.filed[inMeeting.id], .some(meeting))
        XCTAssertEqual(second.filed[later.id], .some(next))
    }

    // MARK: - One Import of a Folder at a Time

    func testASessionFolderIsImportedByOneImportAtATime() {
        let folder = YapLockedCaptureSessionGate.key(for: URL(fileURLWithPath: "/private/var/sessions/A"))
        // However its URL is spelled, it is one folder.
        for spelling in [
            URL(fileURLWithPath: "/private/var/sessions/A/"),
            URL(fileURLWithPath: "/private/var/sessions/A", isDirectory: true),
            URL(fileURLWithPath: "/private/var/sessions/B/../A"),
            URL(fileURLWithPath: "/private/var/sessions/./A/")
        ] {
            XCTAssertEqual(YapLockedCaptureSessionGate.key(for: spelling), folder, spelling.absoluteString)
        }
        let other = YapLockedCaptureSessionGate.key(for: URL(fileURLWithPath: "/private/var/sessions/B"))
        XCTAssertNotEqual(other, folder)

        var gate = YapLockedCaptureSessionGate()
        XCTAssertFalse(gate.isImporting(folder))
        XCTAssertTrue(gate.begin(folder))
        XCTAssertTrue(gate.isImporting(folder))
        XCTAssertFalse(gate.takeRequest(folder), "nobody has asked again")
        // Announced again, twice, while it is being read: neither gets to import it.
        XCTAssertFalse(gate.begin(folder))
        XCTAssertFalse(gate.begin(folder))
        // Another folder is nobody's yet.
        XCTAssertTrue(gate.begin(other))
        XCTAssertFalse(gate.takeRequest(other))
        // The import under way is told once, and goes round once for both.
        XCTAssertTrue(gate.takeRequest(folder))
        XCTAssertFalse(gate.takeRequest(folder))
        XCTAssertTrue(gate.isImporting(folder))
        gate.end(folder)
        XCTAssertFalse(gate.isImporting(folder))
        XCTAssertTrue(gate.isImporting(other))
        // Done with: the next announcement imports it again.
        XCTAssertTrue(gate.begin(folder))
        XCTAssertFalse(gate.takeRequest(folder), "a request from before is not carried over")
    }

    @MainActor
    func testTwoImportsOfOneFolderNeverHandItBackWhileAPhotoIsBeingRead() async {
        let photo = YapLockedCaptureFile(kind: .slide, meetingId: UUID())
        let rig = LockedCameraRig([photo])
        rig.holdsReads = true
        let folder = URL(fileURLWithPath: "/private/var/sessions/A")

        let first = Task { @MainActor in await rig.intake.importSession(at: folder) }
        await rig.waitForRead()
        XCTAssertEqual(rig.events, ["read began"])
        XCTAssertTrue(rig.intake.isImporting(folder))

        // The folder is announced again and "Open Yap" asks for it too, under other
        // spellings of its path, while the first import is still reading the photo. Each
        // comes back at once, having read nothing and handed nothing back.
        await rig.intake.importSession(at: URL(fileURLWithPath: "/private/var/sessions/A/"))
        await rig.intake.importSession(at: URL(fileURLWithPath: "/private/var/sessions/B/../A"))
        XCTAssertEqual(rig.events, ["read began"], "the folder was touched under an import that is still reading it")
        XCTAssertEqual(rig.onDisk, [photo.fileName])
        XCTAssertEqual(rig.filed, [:])
        XCTAssertTrue(rig.intake.isImporting(folder))

        // The read finishes: the photo is in, and only then does the folder go back, once.
        rig.releaseRead()
        await first.value
        XCTAssertEqual(rig.events, ["read began", "read ended", "handed back"])
        XCTAssertEqual(rig.filed[photo.id], .some(photo.meetingId))
        XCTAssertEqual(rig.onDisk, [])
        XCTAssertFalse(rig.intake.isImporting(folder))
        // The second look, for the ones that asked, found the folder empty of new work.
        XCTAssertEqual(rig.passes, [YapLockedCaptureIntake.Pass(files: 1, imported: 1, failed: 0)])

        // Nothing is left to do for the next announcement, and nothing is handed back twice.
        await rig.intake.importSession(at: folder)
        XCTAssertEqual(rig.events, ["read began", "read ended", "handed back"])
    }

    @MainActor
    func testSymlinkAndRealPathShareOneSessionGateDuringConcurrentImport() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-locked-symlink-\(UUID().uuidString)", isDirectory: true)
        let realFolder = base.appendingPathComponent("real-session", isDirectory: true)
        let symlinkFolder = base.appendingPathComponent("symlink-session", isDirectory: true)
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createSymbolicLink(at: symlinkFolder, withDestinationURL: realFolder)

        XCTAssertEqual(
            YapLockedCaptureSessionGate.key(for: realFolder),
            YapLockedCaptureSessionGate.key(for: symlinkFolder)
        )

        let photo = YapLockedCaptureFile(kind: .whiteboard, meetingId: UUID())
        let rig = LockedCameraRig([photo])
        rig.holdsReads = true

        let first = Task { @MainActor in await rig.intake.importSession(at: realFolder) }
        await rig.waitForRead()
        XCTAssertTrue(rig.intake.isImporting(symlinkFolder))

        // A concurrent import via the symlink sees the same gate and does not hand the folder back early.
        await rig.intake.importSession(at: symlinkFolder)
        XCTAssertEqual(rig.events, ["read began"])

        rig.releaseRead()
        await first.value
        XCTAssertEqual(rig.events, ["read began", "read ended", "handed back"])
        XCTAssertEqual(rig.filed[photo.id], .some(photo.meetingId))
        XCTAssertFalse(rig.intake.isImporting(realFolder))
        XCTAssertFalse(rig.intake.isImporting(symlinkFolder))
    }

    @MainActor
    func testAPhotoThatArrivesDuringAnImportGoesInBeforeTheFolderIsHandedBack() async {
        let first = YapLockedCaptureFile(kind: .whiteboard, capturedAt: Date(timeIntervalSince1970: 1_766_000_000))
        let second = YapLockedCaptureFile(kind: .slide, capturedAt: Date(timeIntervalSince1970: 1_766_000_030))
        let third = YapLockedCaptureFile(kind: .slide, capturedAt: Date(timeIntervalSince1970: 1_766_000_060))
        let folder = URL(fileURLWithPath: "/private/var/sessions/A")

        // Announced again because a photo was added, while the first is being read.
        let rig = LockedCameraRig([first])
        rig.holdsReads = true
        let running = Task { @MainActor in await rig.intake.importSession(at: folder) }
        await rig.waitForRead()
        rig.onDisk.append(second.fileName)
        await rig.intake.importSession(at: folder)
        XCTAssertEqual(rig.events, ["read began"])
        rig.holdsReads = false
        rig.releaseRead()
        await running.value
        XCTAssertEqual(rig.events, ["read began", "read ended", "read began", "read ended", "handed back"])
        XCTAssertEqual(Set(rig.filed.keys), [first.id, second.id])
        XCTAssertEqual(rig.passes.map(\.imported), [1, 1])

        // Written with no announcement at all, after the folder was listed: it is seen in
        // the look the intake takes before it hands anything back.
        let quiet = LockedCameraRig([first])
        quiet.onFirstRead = { quiet.onDisk.append(third.fileName) }
        await quiet.intake.importSession(at: folder)
        XCTAssertEqual(quiet.events, ["read began", "read ended", "read began", "read ended", "handed back"])
        XCTAssertEqual(Set(quiet.filed.keys), [first.id, third.id])
    }

    @MainActor
    func testAFolderWithAPhotoThatWouldNotImportIsKeptAndTriedAgain() async {
        let good = YapLockedCaptureFile(kind: .whiteboard, capturedAt: Date(timeIntervalSince1970: 1_766_000_000))
        let bad = YapLockedCaptureFile(kind: .slide, capturedAt: Date(timeIntervalSince1970: 1_766_000_030))
        let folder = URL(fileURLWithPath: "/private/var/sessions/A")
        let rig = LockedCameraRig([good, bad], extra: [".DS_Store"])
        rig.unreadable = [bad.id]

        await rig.intake.importSession(at: folder)
        XCTAssertEqual(rig.passes, [YapLockedCaptureIntake.Pass(files: 3, imported: 1, failed: 1)])
        XCTAssertFalse(rig.events.contains("handed back"), "a folder with a photo still in it was handed back")
        XCTAssertEqual(rig.onDisk, [bad.fileName, ".DS_Store"])
        XCTAssertFalse(rig.intake.isImporting(folder))

        // Asked for again while the retry is failing: still kept, and it ends.
        rig.holdsReads = true
        let retry = Task { @MainActor in await rig.intake.importSession(at: folder) }
        await rig.waitForRead()
        await rig.intake.importSession(at: folder)
        rig.holdsReads = false
        rig.releaseRead()
        await retry.value
        XCTAssertFalse(rig.events.contains("handed back"))
        XCTAssertEqual(rig.onDisk, [bad.fileName, ".DS_Store"])
        XCTAssertEqual(rig.filed.count, 1, "the photo that is in is not taken in twice")

        // Readable at last: it goes in, and the folder goes back with what is not Yap's.
        rig.unreadable = []
        await rig.intake.importSession(at: folder)
        XCTAssertEqual(Set(rig.filed.keys), [good.id, bad.id])
        XCTAssertEqual(rig.events.filter { $0 == "handed back" }.count, 1)
        XCTAssertEqual(rig.events.last, "handed back")
        XCTAssertEqual(rig.onDisk, [])

        // A folder with nothing in it is left alone.
        let empty = LockedCameraRig([])
        await empty.intake.importSession(at: folder)
        XCTAssertEqual(empty.events, [])
        XCTAssertEqual(empty.passes, [])
    }

    func testTheAppNeverLoadsTheLockedCameraFrameworkUnconditionally() throws {
        // Yap still runs on iOS 17, which has no LockedCameraCapture framework. Swift
        // links it weakly as long as everything used from it is marked iOS 18. The one
        // thing that is not is the Objective-C constant for the hand-off activity: its
        // header carries no availability, so naming it anywhere in the app would make the
        // whole framework a hard requirement and stop Yap launching on iOS 17.
        XCTAssertEqual(YapLockedCameraHandoffActivity.type, "NSUserActivityTypeLockedCameraCapture")

        var appFiles = ["Yap/YapApp.swift"]
        for folder in ["Yap/Services", "Yap/Views", "Yap/Intents"] {
            appFiles += try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent(folder).path)
                .filter { $0.hasSuffix(".swift") }
                .map { "\(folder)/\($0)" }
        }
        XCTAssertGreaterThan(appFiles.count, 40)
        var importers: [String] = []
        for file in appFiles {
            let text = code(try source(file))
            // The constant, as opposed to the string that spells its value.
            let named = text.components(separatedBy: .newlines).contains { line in
                line.contains("NSUserActivityTypeLockedCameraCapture") && !line.contains("\"NSUserActivityTypeLockedCameraCapture\"")
            }
            XCTAssertFalse(named, "\(file) names NSUserActivityTypeLockedCameraCapture")
            if text.contains("import LockedCameraCapture") {
                importers.append(file)
                // Whatever uses the framework is fenced to the systems that have it.
                XCTAssertTrue(text.contains("@available(iOS 18.0, *)"), file)
            }
        }
        // One file in the app uses the framework at all.
        XCTAssertEqual(importers, ["Yap/Services/YapLockedCaptureImporter.swift"])
        // And every call into it from the app's entry point is behind an availability check.
        let app = code(try source("Yap/YapApp.swift"))
        XCTAssertEqual(count(of: "YapLockedCaptureImporter.shared", in: app), 3)
        XCTAssertEqual(count(of: "#available(iOS 18.0, *)", in: app), 3)
        // The app's deployment target is what makes this matter.
        let project = try source("Yap.xcodeproj/project.pbxproj")
        for id in ["DED2D4553F0E58A9E9D9EA7E", "04A1DAD1C4B2D4C6E2B5FE1D"] where project.contains("\t\t\(id) /* ") {
            XCTAssertTrue(try object(id, in: project).contains("IPHONEOS_DEPLOYMENT_TARGET = 17.0;"), id)
        }
        XCTAssertEqual(count(of: "IPHONEOS_DEPLOYMENT_TARGET = 18.0;", in: project), 2, "only the locked camera needs iOS 18")

        // The extension only ever runs on iOS 18 and may use the constant.
        let locked = code(try source("YapLockedCameraCapture/YapLockedCameraCaptureExtension.swift"))
        XCTAssertTrue(locked.contains("NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture)"))
    }

    // MARK: - The Names of the Shortcuts and Controls

    func testEveryShortcutAndControlHasItsNewName() throws {
        let shared = code(try source("Shared/YapLiveActivityAttributes.swift"))
        let app = code(try source("Yap/Intents/YapActionButtonIntents.swift"))
        let camera = code(try source("Shared/YapCameraCaptureIntent.swift"))

        func title(of intent: String, in file: String) -> String? {
            guard let start = file.range(of: "struct \(intent): ") else { return nil }
            let rest = file[start.upperBound...]
            guard let line = rest.range(of: "static let title: LocalizedStringResource = \"") else { return nil }
            let tail = rest[line.upperBound...]
            return tail.range(of: "\"").map { String(tail[..<$0.lowerBound]) }
        }
        XCTAssertEqual(title(of: "YapQuickDictateIntent", in: shared), "Quick Dictate")
        XCTAssertEqual(title(of: "YapOpenDictationScreenIntent", in: app), "Dictate in App")
        XCTAssertEqual(title(of: "YapQuickCatchUpIntent", in: app), "Catch Up")
        XCTAssertEqual(title(of: "YapToggleAmbientIntent", in: shared), "Ambient Listening")
        XCTAssertEqual(title(of: "YapToggleMeetingIntent", in: shared), "Record Meeting")
        XCTAssertEqual(title(of: "YapCaptureVisualNoteIntent", in: camera), "Snap Whiteboard")

        // The App Shortcuts, in order, by intent and short title.
        let provider = block(in: app, from: "static var appShortcuts: [AppShortcut] {")
        let entries = provider.components(separatedBy: "AppShortcut(\n").dropFirst().map { entry -> (String, String) in
            let intent = entry.components(separatedBy: "intent: ").dropFirst().first?
                .components(separatedBy: "(").first ?? ""
            let short = entry.components(separatedBy: "shortTitle: \"").dropFirst().first?
                .components(separatedBy: "\"").first ?? ""
            return (intent, short)
        }
        let profileIntents = code(try source("Yap/Intents/SetYapKeyboardProfileIntent.swift"))
        XCTAssertEqual(entries.map(\.0), [
            "YapQuickDictateIntent", "YapOpenDictationScreenIntent", "YapQuickCatchUpIntent",
            "YapToggleAmbientIntent", "YapToggleMeetingIntent", "YapCaptureVisualNoteIntent",
            "SetYapKeyboardProfileIntent", "ClearYapKeyboardProfileIntent"
        ])
        XCTAssertEqual(entries.map(\.1), [
            "Quick Dictate", "Dictate in App", "Catch Up", "Ambient Listening", "Record Meeting", "Snap Whiteboard",
            "Set Keyboard Profile", "Reset Keyboard Profile"
        ])
        // Each short title is its intent's title, so the two places a shortcut is named agree.
        for (intent, short) in entries {
            XCTAssertEqual(
                title(of: intent, in: shared)
                    ?? title(of: intent, in: app)
                    ?? title(of: intent, in: camera)
                    ?? title(of: intent, in: profileIntents),
                short, intent)
        }

        // The four controls.
        for (file, name) in [
            ("YapDictateControl", "Dictate"), ("YapMeetingControl", "Record Meeting"),
            ("YapAmbientControl", "Ambient"), ("YapCameraControl", "Snap Whiteboard")
        ] {
            let control = code(try source("YapLiveActivity/\(file).swift"))
            XCTAssertEqual(count(of: ".displayName(\"\(name)\")", in: control), 1, file)
            XCTAssertEqual(count(of: ".displayName(", in: control), 1, file)
        }
        // A toggle's own title is the control's name.
        XCTAssertTrue(code(try source("YapLiveActivity/YapDictateControl.swift")).contains("\"Dictate\",\n                isOn: isDictating,"))
        XCTAssertTrue(code(try source("YapLiveActivity/YapMeetingControl.swift")).contains("\"Record Meeting\",\n                isOn: isRecording,"))
        XCTAssertTrue(code(try source("YapLiveActivity/YapAmbientControl.swift")).contains("\"Ambient\",\n                isOn: isListening,"))
        XCTAssertTrue(code(try source("YapLiveActivity/YapCameraControl.swift")).contains("Label(\"Snap Whiteboard\", systemImage: \"camera.viewfinder\")"))

        // And the guide in Settings lists them by those names.
        let guide = code(try source("Yap/Views/ShortcutsWidgetsGuideView.swift"))
        func names(_ list: String) -> [String] {
            guard let start = guide.range(of: "static let \(list): [Entry] = ["),
                  let end = guide[start.upperBound...].range(of: "\n    ]") else { return [] }
            return guide[start.upperBound..<end.lowerBound].components(separatedBy: "Entry(name: \"").dropFirst().compactMap {
                $0.components(separatedBy: "\"").first
            }
        }
        XCTAssertEqual(names("controls"), ["Dictate", "Record Meeting", "Ambient", "Snap Whiteboard"])
        XCTAssertEqual(names("shortcuts"), entries.map(\.1))
    }

    /// The names of the platform's products and features that may not appear in what an
    /// intent, a shortcut, a control or a widget exports (ITMS-90626).
    private static let trademarks = [
        "iPhone", "iPad", "Apple", "Siri", "iOS", "Spotlight", "Control Center", "Lock Screen",
        "Dynamic Island", "Action Button", "Camera Control"
    ]

    private func trademarks(in text: String) -> [String] {
        Self.trademarks.filter { text.range(of: $0, options: .caseInsensitive) != nil }
    }

    /// What App Intents and WidgetKit export about a declaration: the literals on its
    /// title, description, parameters, summaries, phrases, display names and labels.
    private func exportedLiterals(in code: String) -> [String] {
        let markers = [
            "static let title", "static let description", "IntentDescription(", "categoryName:", "@Parameter(",
            "Summary(", "typeDisplayRepresentation", "DisplayRepresentation", ".displayName(", ".description(",
            ".configurationDisplayName(", "shortTitle:", "Label(", "ControlWidgetToggle(", "ControlWidgetButton("
        ]
        var literals: [String] = []
        let lines = code.components(separatedBy: .newlines)
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.contains("phrases: [") {
                // Every line of the array, to its closing bracket.
                var cursor = index
                while cursor < lines.count {
                    literals += stringLiterals(in: lines[cursor])
                    if lines[cursor].contains("]") && cursor > index { break }
                    cursor += 1
                }
                index = cursor + 1
                continue
            }
            if markers.contains(where: line.contains) {
                let found = stringLiterals(in: line)
                literals += found
                // A description or a toggle's title is often on the line after the bracket.
                if found.isEmpty, index + 1 < lines.count {
                    literals += stringLiterals(in: lines[index + 1])
                }
            }
            index += 1
        }
        return literals
    }

    func testTheTrademarkCheckFindsEveryWordOnTheList() {
        XCTAssertEqual(trademarks(in: "Runs on your iPhone and your iPad"), ["iPhone", "iPad"])
        XCTAssertEqual(trademarks(in: "ask siri, or search in spotlight on ios"), ["Siri", "iOS", "Spotlight"])
        XCTAssertEqual(
            trademarks(in: "From Control Center, the Lock Screen, the Dynamic Island, the Action Button or the Camera Control"),
            ["Control Center", "Lock Screen", "Dynamic Island", "Action Button", "Camera Control"]
        )
        XCTAssertEqual(trademarks(in: "An Apple a day"), ["Apple"])
        XCTAssertEqual(trademarks(in: "Listens in a Live Activity and pastes on your paired computer"), [])
        XCTAssertEqual(Self.trademarks.count, 11)
        // The reader finds what is exported, a phrase list and a two-line description included.
        let sample = """
        static let title: LocalizedStringResource = "Quick Dictate"
        static let description = IntentDescription(
            "Listens in a Live Activity.",
            categoryName: "Dictation"
        )
        phrases: [
            "Quick Dictate with \\(.applicationName)",
            "Dictate with \\(.applicationName)"
        ],
        shortTitle: "Quick Dictate",
        ControlWidgetToggle(
            "Dictate",
        .displayName("Dictate")
        """
        XCTAssertEqual(exportedLiterals(in: sample), [
            "Quick Dictate", "Listens in a Live Activity.", "Dictation",
            "Quick Dictate with \\(.applicationName)", "Dictate with \\(.applicationName)",
            "Quick Dictate", "Dictate", "Dictate"
        ])
    }

    func testNoIntentShortcutControlOrWidgetNamesAProductOfThePlatform() throws {
        var files = [
            "Shared/YapLiveActivityAttributes.swift",
            "Shared/YapCameraCaptureIntent.swift",
            "Yap/Intents/YapActionButtonIntents.swift",
            "YapLiveActivity/YapLiveActivityWidget.swift",
            "YapLiveActivity/YapAmbientControl.swift",
            "YapLiveActivity/YapCameraControl.swift",
            "YapLiveActivity/YapDictateControl.swift",
            "YapLiveActivity/YapMeetingControl.swift"
        ]
        files += try FileManager.default.contentsOfDirectory(atPath: ios.appendingPathComponent("YapLiveActivity/Widgets").path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
            .map { "YapLiveActivity/Widgets/\($0)" }

        var checked = 0
        for file in files {
            for literal in exportedLiterals(in: code(try source(file))) {
                XCTAssertEqual(trademarks(in: literal), [], "\(file): \"\(literal)\"")
                checked += 1
            }
        }
        // Enough to know the reader is finding them: six shortcuts with their phrases,
        // every intent's title and description, four controls and seven widgets.
        XCTAssertGreaterThan(checked, 110)

        // The ones this build renamed, word for word.
        let renamed = [
            "Quick Dictate", "Dictate in App", "Catch Up", "Ambient Listening", "Record Meeting",
            "Snap Whiteboard", "Dictate", "Ambient", "Set Dictation", "Set Meeting Recording",
            "Set Ambient Listening", "Stop Session"
        ]
        for name in renamed {
            XCTAssertEqual(trademarks(in: name), [], name)
            // The system lists them under Yap: none says Yap again.
            XCTAssertFalse(name.localizedCaseInsensitiveContains("Yap"), name)
        }
        // No title and no control name repeats the app's name any more.
        for file in files.prefix(8) where file != "YapLiveActivity/YapLiveActivityWidget.swift" {
            let text = code(try source(file))
            for line in text.components(separatedBy: .newlines) {
                guard line.contains("static let title: LocalizedStringResource") || line.contains(".displayName(")
                        || line.contains("shortTitle:") else { continue }
                for literal in stringLiterals(in: line) {
                    XCTAssertFalse(literal.contains("Yap"), "\(file): \"\(literal)\"")
                }
            }
        }
        // A phrase names the app only through the placeholder the system fills in.
        let shortcuts = block(
            in: code(try source("Yap/Intents/YapActionButtonIntents.swift")), from: "static var appShortcuts: [AppShortcut] {"
        )
        let phrases = exportedLiterals(in: shortcuts).filter { $0.contains("applicationName") }
        // Three for Quick Dictate, two each for Dictate in App and Catch Up, three each
        // for Ambient Listening, Record Meeting, Snap Whiteboard and Set Keyboard Profile,
        // and two for Reset Keyboard Profile.
        XCTAssertEqual(phrases.count, 21)
        for phrase in phrases {
            XCTAssertFalse(phrase.replacingOccurrences(of: "\\(.applicationName)", with: "").contains("Yap"), phrase)
        }
    }
}
